// The rescue bundle (§13.3) on mycelium, application side: WHAT goes into
// it, what is done with it when found, and its state (finding B-1, owner
// approval S398: stage 0, E1-b … E7-a+b).
//
// ── THE DIVISION OF LABOUR ────────────────────────────────────────────
//
//   * `recovery/recovery_keys.dart`   — the derivations from the seed:
//     `recovery_key(i)`, the box key per UTC day (E3-a), `bundle_key`.
//   * `mycelium/lib/mailbox_recovery_bundle.dart` — WHERE it lies (own
//     fixed neighbours first, E1-b), WHEN it is renewed (at a collection
//     edge from 3 d on, E2-a), HOW it is looked for (seven day values in one
//     question). No timer, nothing idle.
//   * `cleona_service_recovery_groups.dart` — the groups, channels and
//     co-members of the content (format 6, D-150) and their takeover.
//   * THIS file — the CONTENT (§13.3.2, format 6), the seal (§13.3.3), the
//     recovery case (§13.0), taking a found bundle over (E7-a: own keys and
//     chain; E7-b: contacts held until their first envelope proves them), the
//     state in the store of the identity (area `recovery_bundle`) and the
//     one status line (§13.3.4).
//
// The content needs the contact list, the identity and the master seed —
// exactly for that reason it lives here and not in the delivery layer,
// which knows no contacts and shall know none.
//
// Until S398 the bundle line hung on `attachV41` (V4.1, no caller since the
// mycelium rebuild): on mycelium the bundle was neither laid nor looked for,
// and the status line said "no line (no V4.1 node)" — B-1.

part of 'cleona_service.dart';

// §13.0 — IS THIS THE RECOVERY CASE? Since B-4b (D-39, D-40) the fresh
// install decides it from the bundle and the user's choice, not from a
// question asked up front: `enrolmentStartPhase` and `enrolmentAfterBundle`
// (`cleona_service_enrolment.dart`) are the pure functions that replace
// `isRecoveryCase`.

/// Area of the bundle state in the store of the identity.
///
/// S401 (02.10.2026): until then the state lay in a file of its own next to
/// the store (`recovery_bundle.json.enc`, under the same key as the store).
/// It names the contacts restored from a bundle — WHO this identity is in
/// contact with — together with each pair's `s_AB`: conversation metadata,
/// which lives in the store and nowhere else (v4_2 §21.4.2; owner
/// 02.10.2026).
///
/// **One row per waiting contact**, keyed by its UserID in hex and written
/// when it is restored ([RecoveryBundleOps.applyRecoveryBundle]) and
/// removed when its first envelope anchors it
/// ([RecoveryBundleOps._recoveryAnchor]). The file was rewritten as a whole
/// on every deposit and every anchoring; a restore of 200 contacts followed
/// by their first envelopes rewrote 200 entries 200 times.
const String kRecoveryBundleArea = 'recovery_bundle';

/// The ONE row of [kRecoveryBundleArea] that is not a waiting contact: when
/// the bundle was last laid and with how many holders. A UserID in hex has
/// 64 characters, so this key meets none.
const String kRecoveryBundleHeadKey = '_';

/// The row of [kRecoveryBundleArea] with the former fixed neighbours of a
/// taken-over bundle ([CleonaService._recoveryFormer]); one character, so it
/// meets neither a UserID nor [kRecoveryBundleHeadKey].
const String kRecoveryFormerKey = '~';

/// How long after a takeover the former fixed neighbours are still asked:
/// what a contact laid there lies at most that long (§8.2, `kAtMostAge`).
const Duration kRecoveryFormerAskFor = kAtMostAge;

/// Whether a collection edge still asks the former fixed neighbours: some
/// restored contact is not anchored yet ([waiting] > 0) — it may still lay
/// post where the old device told it to (§13.2.1) — and [at] lies less than
/// [kRecoveryFormerAskFor] before [now].
bool recoveryFormerAsks(
        {required DateTime at, required DateTime now, required int waiting}) =>
    waiting > 0 && now.difference(at) < kRecoveryFormerAskFor;

/// The name the state had as a file. No writer is left; the name is only
/// asked for by [RecoveryBundleOps._stateFileIntoStore], which empties a
/// file an earlier build of this line left in the profile.
const String _kRecoveryStateFile = 'recovery_bundle.json';

/// One waiting contact as a row: `s_AB` and the fixed neighbours the bundle
/// named for it.
Map<String, dynamic> _recoveryAnchorRow(
        ({Uint8List? pairRandom, List<BundleNeighbour> neighbours}) a) =>
    {
      's': a.pairRandom == null ? null : base64Encode(a.pairRandom!),
      'n': [
        for (final n in a.neighbours) [base64Encode(n.ip), n.port]
      ],
    };

/// Reads [_recoveryAnchorRow] back. Throws on a row of another shape.
({Uint8List? pairRandom, List<BundleNeighbour> neighbours})
    _recoveryAnchorOf(Map<dynamic, dynamic> row) {
  final s = row['s'] as String?;
  return (
    pairRandom: s == null ? null : base64Decode(s),
    neighbours: <BundleNeighbour>[
      for (final n in (row['n'] as List? ?? const []))
        (ip: base64Decode(n[0] as String), port: n[1] as int)
    ],
  );
}

/// D-161 (§4.3, §13.3.2): the renewal of every restored pair (contact or
/// co-member) that waits for its anchor, per service — kept in the pair's
/// waiting row under `r` ([_bundleRenewalJson]) and hung on the pair when it
/// is anchored ([RecoveryBundleOps._renewalRestore]).
final Expando<Map<String, BundleRenewal>> _waitingRenewals =
    Expando('renewals of restored pairs');

/// A [BundleRenewal] as the waiting row keeps it, or `null`.
Map<String, dynamic>? _bundleRenewalJson(BundleRenewal? r) {
  if (r == null) return null;
  List<Object> part(BundlePart p) => [p.number, base64Encode(p.value)];
  return {
    'o': r.ownNumber,
    if (r.ownPart != null) 'op': base64Encode(r.ownPart!),
    if (r.peer != null) 'p': part(r.peer!),
    if (r.switching) 's': true,
    if (r.previousOwn != null) 'v': part(r.previousOwn!),
  };
}

/// Reads [_bundleRenewalJson] back; `null` for a row without one.
BundleRenewal? _bundleRenewalOf(Object? j) {
  if (j is! Map) return null;
  BundlePart? part(Object? v) => v is List
      ? (number: v[0] as int, value: base64Decode(v[1] as String))
      : null;
  final op = j['op'];
  return BundleRenewal(
    ownNumber: j['o'] as int? ?? 0,
    ownPart: op is String ? base64Decode(op) : null,
    peer: part(j['p']),
    switching: j['s'] == true,
    previousOwn: part(j['v']),
  );
}

/// The X25519 base point (RFC 7748 §4.1: u = 9) — the public key of a secret
/// scalar is X25519(scalar, 9) (RFC 7748 §6.1).
final Uint8List _kX25519Base = Uint8List(32)..[0] = 9;

/// ML-KEM-768: the decapsulation key is `dk_PKE ‖ ek ‖ H(ek) ‖ z` (FIPS 203
/// §7.1, ML-KEM.KeyGen_internal), `dk_PKE` being 384·k = 1152 B for k = 3;
/// `ek` is the 1184-B public key. liboqs stores the secret key in exactly
/// this layout (2400 B).
const int _kMlKemEkOffset = 1152;

extension RecoveryBundleOps on CleonaService {
  // ── The renewal of the pair secret (§13.3.2, D-161) ────────────────────

  /// The renewals of the restored pairs that wait for their anchor.
  Map<String, BundleRenewal> get _renewalsWaiting =>
      _waitingRenewals[this] ??= {};

  /// What the bundle carries of the renewal of pair [hex] — from the mailbox
  /// (`pairRenewalExport`), or for a pair still waiting, from its row.
  BundleRenewal? _renewalOut(mycelium.Mailbox? p, String hex) {
    final waiting = _renewalsWaiting[hex];
    if (waiting != null) return waiting;
    final r = p?.pairRenewalExport(hex,
        root: identity.renewalRoot, rootNumber: identity.renewalRootNumber);
    if (r == null) return null;
    return BundleRenewal(
      ownNumber: r.ownNumber,
      ownPart: r.ownPart,
      peer: r.peer,
      switching: r.switching,
      previousOwn: r.previousOwn,
    );
  }

  /// A restored pair [hex] waits with [r] for its anchor (kept in its row).
  void _renewalWait(String hex, BundleRenewal? r) {
    if (r == null) {
      _renewalsWaiting.remove(hex);
    } else {
      _renewalsWaiting[hex] = r;
    }
  }

  /// The parts the `K_AB` of a waiting pair [hex] with founding key
  /// [founding] is formed with — its codes and its tag (§4.3); `null`
  /// without a renewal.
  ({Uint8List? own, Uint8List? peer})? _renewalPartsWaiting(
      String hex, Uint8List founding) {
    final r = _renewalsWaiting[hex];
    if (r == null) return null;
    final root = identity.renewalRoot;
    final own = r.ownNumber == 0
        ? null
        : r.ownPart ??
            (root != null && r.ownNumber == identity.renewalRootNumber
                ? renewalPart(root, identity.foundingEd25519Pk, founding)
                : null);
    return (own: own, peer: r.peer?.value);
  }

  /// The pair [hex] is anchored: its renewal from the bundle hangs on it
  /// (`pairRenewalRestore`) — `K_AB` is the one the contact forms.
  void _renewalRestore(mycelium.Mailbox p, String hex) {
    final r = _renewalsWaiting.remove(hex);
    if (r == null) return;
    final ok = p.pairRenewalRestore(
        hex,
        (
          ownNumber: r.ownNumber,
          ownPart: r.ownPart,
          peer: r.peer,
          switching: r.switching,
          previousOwn: r.previousOwn,
        ),
        root: identity.renewalRoot,
        rootNumber: identity.renewalRootNumber);
    _log.info('Rescue bundle: renewal of ${_short8(hex)} '
        '${ok ? "restored (own ${r.ownNumber}, peer ${r.peer?.number ?? 0})" : "NOT restored"} '
        '(§4.3, §13.3.2)');
  }

  // ── The content (§13.3.2, format 4) ────────────────────────────────────

  /// Builds the rescue bundle of this identity — unsealed.
  ///
  /// Returns `null` if this identity CANNOT have one: without a master
  /// seed and without an HD index there is neither `recovery_key(i)` nor
  /// `bundle_key`, and a bundle that nobody can find again would be the
  /// dummy that §13 precisely does not need.
  RecoveryBundleContent? buildRecoveryBundle({DateTime? at}) {
    if (identity.masterSeed == null) return null;
    final index = identity.hdIndex;
    if (index == null) return null;
    final p = myceliumMailbox;

    List<BundleNeighbour> held(List<CardAddress> l) =>
        [for (final c in l) (ip: c.address, port: c.port)];

    // ── WHICH CONTACTS, AND WHY THE DELETED ONES TOO ───────────────
    //
    // §13.3.2 lists the deletion marker as its own line — "prevents deleted
    // contacts from resurrecting via recovery (§15.9)". That only works if
    // the deletion TRAVELS ALONG. From an identifier without a record no
    // founding key can be formed any more — such identifiers go into the
    // bundle as a tombstone: 32 B UserID, empty anchor, `deleted = true`.
    //
    // `s_AB` and the contact's fixed neighbours come from the mailbox (the
    // pair lives there, D-5); for a contact restored from a bundle that has
    // not yet sent its first envelope (E7-b), from what that bundle brought.
    final contacts = <BundleContact>[];
    for (final c in _contacts.values) {
      final hex = bytesToHex(c.nodeId);
      final anchor = peerFoundingPk(c);
      final waiting = _recoveryAnchors[hex];
      final k = p?.contactOrNull(hex);
      contacts.add(BundleContact(
        userId: c.nodeId,
        foundingEd25519Pk: anchor ?? Uint8List(0),
        displayName: c.displayName,
        verificationLevel: c.verificationLevel,
        deleted: c.isDeleted,
        blocked: c.status == 'blocked',
        pairRandom: k?.pairRandom ?? waiting?.pairRandom,
        neighbours: k != null ? held(k.neighbours) : waiting?.neighbours ?? const [],
        renewal: _renewalOut(p, hex), // §13.3.2, D-161
      ));
    }
    for (final hex in _deletedContacts) {
      if (_contacts.containsKey(hex)) continue;
      final id = hexToBytes(hex);
      if (id.length != 32) continue;
      contacts.add(BundleContact(
        userId: id,
        foundingEd25519Pk: Uint8List(0),
        displayName: '',
        verificationLevel: kVerificationLevels[0],
        deleted: true,
        blocked: false,
      ));
    }

    // §13.3.2 (format 6, D-150): groups and channels with the state they are
    // set up again with, and the co-members who are not contacts
    // (`cleona_service_recovery_groups.dart`).
    final groups = _recoveryBundleGroups();
    final coMembers = _recoveryBundleCoMembers({
      for (final g in groups)
        if (!g.isPublic) bytesToHex(g.groupId)
    });

    // THE INVITATION LINE (§13.3.3 "closes K-7", §15.3.3).
    final book = inviteLedger;
    final own = p == null
        ? const <BundleNeighbour>[]
        : held([
            for (final f in p.node.neighbourhood.fixedNeighbours)
              f.asCardAddress
          ]);

    return RecoveryBundleContent(
      identityIndex: index,
      displayName: identity.displayName,
      active: true,
      ed25519SecretKey: identity.ed25519SecretKey,
      mlDsaSecretKey: identity.mlDsaSecretKey,
      x25519SecretKey: identity.x25519SecretKey,
      mlKemSecretKey: identity.mlKemSecretKey,
      rotationChain: <BundleRotationLink>[
        for (final l in identity.rotationChain)
          BundleRotationLink(
            oldEd25519Pk: l.oldEd25519Pk,
            oldMlDsaPk: l.oldMlDsaPk,
            newEd25519Pk: l.newEd25519Pk,
            newMlDsaPk: l.newMlDsaPk,
            oldSignatureEd25519: l.oldSignatureEd25519,
            oldSignatureMlDsa: l.oldSignatureMlDsa,
          )
      ],
      inviteGeneration: book.generation,
      inviteHighwater: book.highwater,
      depositedAtMs: (at ?? recoveryBundleClock()).millisecondsSinceEpoch,
      // §13.3.2 row "lock-out link" (S449 F-KC3): kept in every bundle laid
      // after a lock-out from the waiting device (§13.6).
      lockOutLink: _enrol.lockOutLink,
      // §13.3.2 row "locked-out devices" (S449 E-18/E-19): each for 1 year.
      lockedOutDevices: _recoveryLockedOutNamed(),
      ownNeighbours: own,
      contacts: contacts,
      groups: groups,
      coMembers: coMembers,
      // §13.3.2 row "renewal root with the number of its rotation" (D-161).
      renewalRoot: identity.renewalRoot,
      renewalRootNumber: identity.renewalRootNumber,
      // §13.3.2 row "prekey round (current state)" (format 7, D-155).
      prekeyRound: p?.prekeyRound ?? 0,
    );
  }

  /// The bundle as it is laid: built now and sealed (§13.3.3). `null`: this
  /// identity has none.
  Uint8List? recoveryBundleSealed() {
    final seed = identity.masterSeed;
    if (seed == null) return null;
    // D-40: an undecided install never lays a bundle — it would lay an
    // emptier, newer one over the living device's (the "newest wins" rule
    // of §13.3.2 would make the near-empty one the backup).
    if (enrolmentHolds(_enrol.phase)) return null;
    final content = buildRecoveryBundle();
    if (content == null) return null;
    final clear = content.encode();
    // THE NONCE IS RANDOM: `sealBundle` requires it from the caller; a
    // counter would need a state that is lost after exactly the event the
    // bundle protects against.
    final sealed = sealBundle(
        bundleKey(seed), SodiumFFI().randomBytes(kBundleNonceBytes), clear);
    _log.info('Recovery bundle (§13.3, format $kBundleFormatVersion): '
        '${content.contacts.length} contact(s), '
        '${content.groups.where((g) => !g.channel).length} group(s), '
        '${content.groups.where((g) => g.channel).length} channel(s), '
        '${content.coMembers.length} co-member(s) who are not contacts, '
        '${content.ownNeighbours.length} own fixed neighbour(s), '
        '${clear.length} B content, ${sealed.length} B sealed');
    return sealed;
  }

  /// Opens a found bundle (§13.3.3).
  ///
  /// Returns `null` if the AEAD does not hold or the bytes are not a
  /// bundle. **`null` does NOT mean "no bundle found"** (§13.2.3).
  RecoveryBundleContent? openRecoveryBundle(Uint8List sealed) {
    final seed = identity.masterSeed;
    if (seed == null) return null;
    final clear = openBundle(bundleKey(seed), sealed);
    if (clear == null) return null;
    // S388 (K-4): opened means "mine" — if the content is still not
    // readable, the reason is named instead of silently returning `null`.
    final read = RecoveryBundleContent.read(clear);
    final error = read.error;
    if (error != null) {
      _log.warn('Rescue bundle (§13.3.3): opened, but discarded — '
          '${error.name} (format ${kBundleFormatsRead.join('/')} expected)');
    }
    return read.content;
  }

  // ── The state (§13.3.4) ─────────────────────────────────────────────────

  /// The state of the rescue bundle in one line (§13.3.4: "An expired bundle
  /// must not lapse silently"). The interface shows [CleonaService.
  /// recoveryBundleValidUntil]; this is the same in the log.
  String get recoveryBundleStatus {
    final box = recoveryBox;
    if (box == null) {
      return 'Rescue bundle: none — no mailbox attached, or an identity '
          'without seed/HD index (§13.3.1)';
    }
    if (box.seeking) {
      return 'Rescue bundle: SEARCH — recovery case (§13.0), asked at every '
          'collection edge and at every card read (${box.seeks} so far)';
    }
    final last = box.lastDeposit;
    final taken = _recoveryTaken;
    final head = taken == null
        ? ''
        : 'taken over at ${taken.toUtc().toIso8601String()}; ';
    if (last == null) {
      return 'Rescue bundle: ${head}not placed yet — laid at the next '
          'collection edge (§13.3.4)';
    }
    return 'Rescue bundle: ${head}placed ${last.toUtc().toIso8601String()} '
        'with ${box.lastHolders} holder(s), valid until '
        '${box.validUntil!.toUtc().toIso8601String()}, renewed at an edge '
        'from ${mycelium.kBundleRenewAfter.inDays} d on';
  }

  /// Reads the state from the store: last deposit, holders, and the
  /// contacts still waiting for their first envelope (E7-b). Nothing there:
  /// all empty.
  ///
  /// THE ONE READER. Everything that shows or uses the state gets it from
  /// here: the box's `lastDeposit` (status line, `recoveryBundleValidUntil`,
  /// the `recoveryBundleUntil` of the state snapshot the interface reads)
  /// and [CleonaService._recoveryAnchors]. No place asks for a file.
  ({DateTime? last, int holders}) _recoveryStateLoad() {
    _stateFileIntoStore('$profileDir/$_kRecoveryStateFile',
        kRecoveryBundleArea, _recoveryRowsOfFile);
    final Map<String, Map<String, dynamic>> rows;
    try {
      rows = store.loadArea(kRecoveryBundleArea);
    } catch (e) {
      _log.warn('Rescue bundle: state not readable ($e) — starts empty');
      return (last: null, holders: 0);
    }
    // §13.2.1 (D-150): the restored co-members and the public channels to
    // subscribe again lie in an area of their own.
    _recoveryGroupsLoad();
    final head = rows.remove(kRecoveryBundleHeadKey);
    final former = rows.remove(kRecoveryFormerKey);
    _recoveryFormer = null;
    if (former != null) {
      try {
        _recoveryFormer = (
          at: DateTime.fromMillisecondsSinceEpoch(former['at'] as int),
          neighbours: _recoveryAnchorOf(former).neighbours,
        );
      } catch (e) {
        _log.warn('Rescue bundle: former fixed neighbours not readable ($e) '
            '— not asked');
      }
    }
    _recoveryAnchors.clear();
    for (final MapEntry(:key, :value) in rows.entries) {
      try {
        _recoveryAnchors[key] = _recoveryAnchorOf(value);
        _renewalWait(key, _bundleRenewalOf(value['r'])); // D-161
      } catch (e) {
        _log.warn('Rescue bundle: waiting contact ${_short8(key)} not '
            'readable ($e) — skipped');
      }
    }
    final ms = head?['last'] as int?;
    return (
      last: ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms),
      holders: head?['holders'] as int? ?? 0,
    );
  }

  /// Writes the head: when the bundle was last laid, with how many holders.
  /// It changes at a deposit and at nothing else.
  void _recoveryHeadSave() {
    final box = recoveryBox;
    try {
      store.putEntry(kRecoveryBundleArea, kRecoveryBundleHeadKey, {
        'last': box?.lastDeposit?.millisecondsSinceEpoch,
        'holders': box?.lastHolders ?? 0,
      });
    } catch (e) {
      _log.warn('Rescue bundle: state not written ($e)');
    }
  }

  /// Writes EXACTLY ONE waiting contact — or removes its row if it no
  /// longer waits. Nothing here writes the whole set from memory, so a
  /// failed load can never empty the area.
  void _recoveryAnchorSave(String hex) {
    try {
      final waiting = _recoveryAnchors[hex];
      if (waiting == null) {
        store.removeEntry(kRecoveryBundleArea, hex);
      } else {
        store.putEntry(kRecoveryBundleArea, hex, {
          ..._recoveryAnchorRow(waiting),
          'r': ?_bundleRenewalJson(_renewalsWaiting[hex]), // D-161
        });
      }
    } catch (e) {
      _log.warn('Rescue bundle: waiting contact ${_short8(hex)} not '
          'written ($e)');
    }
  }

  /// Writes [CleonaService._recoveryFormer] as its row, or removes the row.
  void _recoveryFormerSave() {
    try {
      final f = _recoveryFormer;
      if (f == null) {
        store.removeEntry(kRecoveryBundleArea, kRecoveryFormerKey);
      } else {
        store.putEntry(kRecoveryBundleArea, kRecoveryFormerKey, {
          ..._recoveryAnchorRow((pairRandom: null, neighbours: f.neighbours)),
          'at': f.at.millisecondsSinceEpoch,
        });
      }
    } catch (e) {
      _log.warn('Rescue bundle: former fixed neighbours not written ($e)');
    }
  }

  /// What every collection edge asks besides the own neighbours (§13.2.1,
  /// V-RB): the former fixed neighbours of the taken-over bundle while
  /// [recoveryFormerAsks] holds. When it no longer holds, the row goes and
  /// the list stays empty — decided at the edge, no clock.
  List<(InternetAddress, int)> _recoveryFormerAsked() {
    final f = _recoveryFormer;
    if (f == null) return const [];
    if (!recoveryFormerAsks(
        at: f.at,
        now: recoveryBundleClock(),
        // A restored co-member (§13.2.1, D-150) lays post where the old
        // device told it to, as a restored contact does.
        waiting: _recoveryAnchors.length + _recoveryCoMembers.length)) {
      _recoveryFormer = null;
      _recoveryFormerSave();
      _log.info('Rescue bundle: former fixed neighbours no longer asked — '
          '${_recoveryAnchors.isEmpty ? "every restored contact is anchored" : "${kRecoveryFormerAskFor.inDays} d since the takeover"}');
      return const [];
    }
    return [
      for (final n in f.neighbours)
        (InternetAddress.fromRawAddress(n.ip), n.port)
    ];
  }

  String _short8(String s) => s.length > 8 ? s.substring(0, 8) : s;

  /// The rows of the area from the content of the former state file
  /// (`{last, holders, anchors: {<UserID hex>: {s, n}}}`).
  Map<String, Map<String, dynamic>> _recoveryRowsOfFile(
      Map<String, dynamic> j) {
    final rows = <String, Map<String, dynamic>>{};
    final last = j['last'] as int?;
    // Without a deposit the head says nothing; the reader treats a missing
    // head the same.
    if (last != null) {
      rows[kRecoveryBundleHeadKey] = {
        'last': last,
        'holders': j['holders'] as int? ?? 0,
      };
    }
    final anchors = j['anchors'];
    if (anchors is Map) {
      for (final MapEntry(:key, :value) in anchors.entries) {
        if (key is! String || value is! Map) continue;
        try {
          rows[key] = _recoveryAnchorRow(_recoveryAnchorOf(value));
        } catch (e) {
          _log.warn('Rescue bundle: waiting contact ${_short8(key)} of the '
              'left-over file not readable ($e) — skipped');
        }
      }
    }
    return rows;
  }

  /// Enforcer for a state file an earlier build of THIS line left in the
  /// profile: its content goes into [area] of the store, then every form
  /// of the file is removed.
  ///
  /// ── WHY IT TAKES OVER INSTEAD OF ONLY REMOVING ──────────────────────
  ///
  /// The two files it is called for (`recovery_bundle.json`,
  /// `enrolment.json`) were written by builds of this line between
  /// 29.09.2026 and S401, under this identity's own key — not foreign
  /// stock. No released build wrote them (v4.2.0-beta, `2a3d1947`, has
  /// neither writer), so only lab profiles carry them. What a loss would
  /// mean decided it:
  ///   * the head of the bundle state heals by itself (the bundle is laid
  ///     once more at the next edge);
  ///   * a contact restored from a bundle and still waiting for its first
  ///     envelope does NOT: without its row [_recoveryAnchor] refuses the
  ///     envelope that would anchor it, and `s_AB` is gone for good;
  ///   * a settled enrolment without contacts does NOT either: without
  ///     `settled` an install made from the words searches again and holds
  ///     its own post (D-40) until the user chooses recovery a second time.
  /// The takeover is one read and one transaction.
  ///
  /// ── THE RULES ───────────────────────────────────────────────────────
  ///
  ///   * Nothing of the name in the profile: nothing happens (four
  ///     `existsSync`).
  ///   * The area already carries rows: THE STORE LEADS. The file is the
  ///     older state (or one whose takeover completed and whose removal
  ///     did not) and is removed without being read into the area.
  ///   * The file does not open under this identity's key: nothing is
  ///     taken, it is removed and named in the log — a file nobody can
  ///     read has no reader to wait for.
  ///   * Otherwise: written in ONE transaction, READ BACK and compared;
  ///     only an identical read-back removes the file. If it differs, the
  ///     area is emptied again and the file stays for the next start.
  ///   * The store itself fails: the file stays, the next start repeats.
  void _stateFileIntoStore(String path, String area,
      Map<String, Map<String, dynamic>> Function(Map<String, dynamic>) rowsOf) {
    try {
      if (!PlaintextSweep.forms.any((s) => File('$path$s').existsSync())) {
        return;
      }
    } on FileSystemException {
      return;
    }
    final name = path.split(Platform.pathSeparator).last;
    try {
      if (store.countArea(area) > 0) {
        _log.info('State file $name found although the store already '
            'carries the area `$area` — the store leads, the file is removed');
      } else {
        Map<String, dynamic>? j;
        try {
          j = _fileEnc.readJsonFile(path);
        } catch (e) {
          _log.warn('State file $name: reading failed ($e)');
        }
        if (j == null) {
          _log.warn('State file $name does not open under the key of this '
              'identity — nothing taken over, the file is removed');
        } else {
          final rows = rowsOf(j);
          String canon(Map<String, Map<String, dynamic>> m) => jsonEncode(
              [for (final k in m.keys.toList()..sort()) [k, m[k]]]);
          store.replaceArea(area, rows);
          if (canon(store.loadArea(area)) != canon(rows)) {
            store.replaceArea(area, const {});
            _log.error('State file $name: the area `$area` does not read '
                'back what was written — the file STAYS, the next start '
                'tries again');
            return;
          }
          _log.info('State file $name taken over into the area `$area` '
              '(${rows.length} row(s)) — the file is removed');
        }
      }
    } catch (e) {
      _log.warn('State file $name: the store is not usable ($e) — the file '
          'stays, the next start tries again');
      return;
    }
    PlaintextSweep.removeAllForms(path, log: _log);
  }

  // ── At the mailbox (§13.3.1, E1-b/E2-a) ────────────────────────────────

  /// Hangs the bundle of this identity on the collection edges of [p]'s
  /// node. Called by `myceliumAttach` AFTER the format reset (W-a): a
  /// contact ended there stands as `deleted` in the next bundle.
  ///
  /// In the recovery case (§13.0) the box LOOKS instead of laying: at every
  /// collection edge, and at every card the user reads
  /// ([_recoverySeekAtCard]). Otherwise it lays at the first edge and renews
  /// at an edge from 3 d on. No timer, nothing idle (§5.4).
  void _recoveryBundleAttach(mycelium.Mailbox p) {
    recoveryBox?.detach();
    recoveryBox = null;
    final seed = identity.masterSeed;
    final index = identity.hdIndex;
    if (seed == null || index == null) {
      _log.warn('Rescue bundle: none — identity without seed or HD index, '
          'there is no recovery_key(i) (§13.3.1)');
      return;
    }
    final rk = recoveryKey(seed, index);
    var state = _recoveryStateLoad();
    // §13.3.4 (E-19): "A device whose bundle format is newer than that of its
    // last placement places the bundle at once, outside the 3-day cadence."
    // Only for a placement this identity made itself (the head names one) —
    // not for the due time counted from another own device below (D-99).
    var formatBehind = state.last != null &&
        _recoveryBundleFormatPlaced() < kBundleFormatVersion;
    if (formatBehind) {
      _log.info('Rescue bundle: the last placement has an older format than '
          '$kBundleFormatVersion — placed at the next edge, outside the '
          'cadence (§13.3.4)');
    }
    // §13.3.4 (D-99): an identity created here from another own device's
    // identity list lays its first bundle when the cadence makes it due,
    // counted from the creation time the list named — not at once, which
    // would lay a bundle emptier than the one already lying.
    final createdThere = identitySetFirstBundleTake(identity.baseDir, index);
    if (state.last == null && createdThere != null) {
      state = (
        last: DateTime.fromMillisecondsSinceEpoch(createdThere),
        holders: state.holders,
      );
      _log.info('Rescue bundle: identity taken from another own device — '
          'first placement due 3 days after its creation (§13.3.4)');
    }
    // §13.2.1 (D-70) × §4.4.3: the pair of every restored contact from the
    // bundle (its `s_AB`, the founding key the bundle named) until its first
    // envelope anchors it ([_recoveryAnchor]) — the mailbox forms `K_AB`
    // and the codes from it, registers and recognises them, and checks the
    // tag of a contact that wrote tagged before the loss. Read live from
    // [_recoveryAnchors] — an anchored contact is no longer there.
    p.recoveryPairs = () => {
          for (final MapEntry(key: hex, value: w) in _recoveryAnchors.entries)
            if ((w.pairRandom, _contacts[hex]) case (final s?, final c?))
              if (peerFoundingPk(c) case final founding?)
                hex: (sAB: s, foundingPk: founding),
          // §13.2.1 (D-150): a co-member who is not a contact, "registered
          // like a restored contact's" until its first envelope.
          ..._recoveryCoMemberPairs(),
        };
    // §13.3.2 (D-161): a waiting pair's K_AB is formed with the renewal parts
    // the bundle carried — else its codes and its tag would not hold.
    p.recoveryParts = () => {
          for (final MapEntry(key: hex, value: w) in p.recoveryPairsWaiting.entries)
            hex: ?_renewalPartsWaiting(hex, w.foundingPk),
        };
    // §8.1, §9.2 (S407-R): a waiting contact's fixed neighbours as they come
    // — in its `0x23` or with its first envelope, before that envelope
    // anchors it — replace the bundle's; the anchor hands them on.
    p.recoveryNeighbours = (hex, list) {
      if (_recoveryCoMemberNeighbours(hex, list)) return;
      final w = _recoveryAnchors[hex];
      if (w == null) return;
      _recoveryAnchors[hex] = (
        pairRandom: w.pairRandom,
        neighbours: [for (final n in list) (ip: n.address, port: n.port)],
      );
      _recoveryAnchorSave(hex);
    };
    // §13.2.1, V-RB: after a takeover every edge asks the former fixed
    // neighbours too, until the contacts know the new ones.
    p.node.collectAlso(this, _recoveryFormerAsked);
    // §13.2.1 (D-70): the same former fixed neighbours get the codes of the
    // restored contacts at every registration edge (§8.1) — until each is
    // anchored, at most 7 d ([recoveryFormerAsks]); a contact still sending
    // step 3 to them then reaches this device as after a move (§11.8.9).
    p.node.codeRoute.registerAlso(this, _recoveryFormerAsked);
    // EDGE (§8.1): the host admitted the mailbox before this attach — its
    // codes had no restored pair yet. Only while one waits.
    if (_recoveryAnchors.isNotEmpty || _recoveryCoMembers.isNotEmpty) {
      p.node.codeRoute.codesChanged();
    }
    // §13.5.1 (FE-P8-1): after a restart the request is still owed to every
    // contact that waits — once per run, after its codes are registered.
    _recoveryBundleAskWaiting();
    final box = mycelium.BundleBox(p.node,
        keyFor: (d) => recoveryBoxKey(rk, d),
        sealed: recoveryBundleSealed,
        now: () => recoveryBundleClock(),
        report: _log.info,
        lastDeposit: state.last,
        lastHolders: state.holders,
        onDeposited: (_, _) {
          _recoveryHeadSave();
          // §13.3.4 (E-19): this placement carries the current format.
          _recoveryBundleFormatSave();
          formatBehind = false;
          // §13.7: with the highest living identity's bundle, the minimal
          // bundles of the deleted indices below it.
          unawaited(recoveryDeletedLay());
          onStateChanged?.call();
        },
        onFound: _recoveryBundleFound,
        // §13.3.4 (D-103): before a renewal, retired by a recovery? And for
        // 7 days after a takeover the former fixed neighbours first.
        retiredBy: _recoveryRetiredBy,
        alsoNamed: _recoveryAlsoNamed,
        renewNow: () => formatBehind);
    // §13.0, D-40: the phase decides whether the box seeks, reads only, or
    // lays (`cleona_service_enrolment.dart`).
    recoveryBox = box;
    // Kept across a restart: the due time of the first placement.
    if (createdThere != null && state.holders == 0) _recoveryHeadSave();
    _enrolmentAttach(p, box, rk);
    box.attach();
    box.firstDeposit();
    // §13.7: the run for the other identities of the words, at the same
    // edges (it asks only while open).
    _identityRunAttach(p);
    _log.info(recoveryBundleStatus);
  }

  /// A card was read (QR, NFC, text — §15.2) while this identity looks for
  /// its bundle: its addresses are asked at once (E1-b) — a contact's device
  /// that was a fixed neighbour holds the bundle. Outside the recovery case:
  /// nothing. Does not throw.
  ///
  /// Undecided (D-40) the search is not waited for: the redeem answers
  /// "searched only" whatever it brings, and a bundle is taken when it
  /// arrives. In the recovery case the future ends once every asked address
  /// is done (§8.2) — the redeem then knows whether the bundle brought this
  /// contact back.
  Future<void> _recoverySeekAtCard(mycelium.Card card) async {
    final box = recoveryBox;
    if (box == null || !box.seeking) return;
    final holders =
        mycelium.cardHolders(card.ownAddresses, card.neighbourAddress);
    if (holders.isEmpty) return;
    _log.info('Rescue bundle: card read in the recovery case — asking its '
        '${holders.length} address(es)');
    final search = box.seek(withWhom: holders);
    if (enrolmentHolds(_enrol.phase)) return unawaited(search);
    await search;
  }

  // ── Taking a found bundle over (E7) ────────────────────────────────────

  /// What a search brought: the bundle that counts (§13.3.2: furthest along
  /// the rotation chain, among the same keys the newest) is taken over; the
  /// search ends. Copies whose chains fork: shown, none taken, the search
  /// goes on. Found, but none opens: named and ended too — a bundle that
  /// the own seed does not open now does not open later (§13.2.3: that is
  /// not an error, and §13.2.2 applies).
  void _recoveryBundleFound(List<Uint8List> pieces) {
    final box = recoveryBox;
    if (box == null || !box.seeking) return;
    final active = <RecoveryBundleContent>[];
    var deletionMarks = 0;
    for (final s in pieces) {
      final c = openRecoveryBundle(s);
      if (c == null) continue;
      // §13.7: a minimal bundle with `active = false` keeps a deleted index
      // in the run — it carries nothing to take over.
      if (!c.active) {
        deletionMarks++;
        continue;
      }
      active.add(c);
    }
    final choice = recoveryBundleChoose(active);
    if (choice.fork) {
      _recoveryForkSeen('${active.length} copies found in one search');
      return;
    }
    final best = choice.best;
    if (best == null && deletionMarks > 0) {
      _log.warn('Rescue bundle (§13.7): only a deletion mark (active = false) '
          'found for index ${identity.hdIndex} — not taken over, the search '
          'goes on');
      return;
    }
    if (best == null) {
      // While undecided (D-40) the search goes on: a bundle that does not
      // open is not the living device's (§13.2.3 — not an error).
      if (enrolmentHolds(_enrol.phase)) return;
      box.seeking = false;
      _log.warn('Rescue bundle (§13.3): ${pieces.length} piece(s) found, none '
          'opens with this seed — search ended (§13.2.2)');
      return;
    }
    // §13.0: undecided, the bundle decides between adding and the question;
    // it is taken over only in the recovery case the user chose.
    if (enrolmentHolds(_enrol.phase)) {
      final sealedBest = pieces.firstWhere(
          (s) => openRecoveryBundle(s)?.depositedAtMs == best.depositedAtMs);
      // §13.0 "searches and waits": while waiting, a copy that counts more
      // is kept for a lock-out, and the request is laid at the holders it
      // names too (§14.6.1 step 1, S457 LG-2).
      if (_enrol.phase == EnrolmentPhase.waiting) {
        _enrolWaitingCopy(best, sealedBest);
        return;
      }
      _enrolBundleFound(best, sealedBest);
      return;
    }
    box.seeking = false;
    final n = applyRecoveryBundle(best);
    // §13.5.1: the moment the bundle was placed is the named moment of each
    // restore request — asked when the contact is anchored again.
    _catchUpRestoreMomentSet(best.depositedAtMs);
    _enrolRecoverySettled();
    // THE CASE IS SETTLED, SO THE MARKER EXPIRES (S382) — only the runtime
    // mirror; across a restart the third probe (contacts present) carries.
    identity.restoredFromPhrase = false;
    _recoveryTaken = recoveryBundleClock();
    _log.info('Recovery bundle (§13.3): bundle of '
        '${DateTime.fromMillisecondsSinceEpoch(best.depositedAtMs).toUtc().toIso8601String()} '
        'taken over — $n contact(s) of ${best.contacts.length}');
    // The post still waiting lies with the former fixed neighbours (§8.2),
    // and the restored contacts keep laying it there until their first
    // envelope tells them the new ones (§13.2.1): from now on every
    // collection edge asks them ([_recoveryFormerAsked], V-RB).
    _recoveryFormer = (at: _recoveryTaken!, neighbours: best.ownNeighbours);
    _recoveryFormerSave();
    final p = myceliumMailbox;
    if (p != null) {
      // EDGE (§8.1, §13.2.1 D-70): the restored contacts' codes are new —
      // registered now, and recognised from now on.
      p.node.codeRoute.codesChanged();
      // The edge of the takeover itself: ask them at once.
      unawaited(p.node.collect());
      // §13.5.1 "Who is asked": "with a bundle at the takeover" — every
      // waiting contact gets the signed bundle request now that its codes are
      // registered; its bundle anchors it, and the restore request follows
      // (FE-P8-1). Without it a contact sealing against lost one-time
      // prekeys is never anchored and never asked.
      _recoveryBundleAskWaiting();
    }
    // §13.6 (S449 K-2 a): the takeover is a lock-out — the Emergency Key
    // Rotation follows at once and places the fresh bundle (§13.3.4 "At a
    // rotation"; E5-a: the holder deleted the old one on our receipt).
    unawaited(_recoveryLockOutRotate(box, n, best.ownNeighbours));
    onStateChanged?.call();
  }

  /// Takes an opened bundle content over (§13.3.2, E7).
  ///
  /// **Taken over:** the own keys and the rotation chain (E7-a, §4.5.4,
  /// D-33 — after an Emergency Key Rotation the words alone give the
  /// replaced keys); the contacts with founding anchor, name, level, the
  /// deletion and block marks; `s_AB` and each contact's fixed neighbours
  /// are HELD until the contact's first envelope proves its UserID (E7-b,
  /// [_recoveryAnchor]) — the bundle carries no full address (E4); and the
  /// invitation line (only upwards); since format 6 (D-150) the groups and
  /// channels as they stood, the co-members who are not contacts (held until
  /// their first envelope) and the public channels by their identifier
  /// (`cleona_service_recovery_groups.dart`). A format-5 bundle carries no
  /// state of a group, and none is set up from it.
  ///
  /// **ONLY SUPPLEMENTING, NEVER OVERWRITING.** An existing contact stays
  /// as it is. Returns how many contacts were newly created.
  int applyRecoveryBundle(RecoveryBundleContent content) {
    final keys = _recoveryKeysAdopt(content);
    // §13.3.2 (D-161): the renewal root in force — the own parts of the
    // restored pairs follow from it (§4.3).
    final root = content.renewalRoot;
    if (root != null && identity.renewalRoot == null) {
      identity.renewalRootKeep(root, number: content.renewalRootNumber);
    }
    // §13.5.1 "One-time prekeys": the restored identity issues its batches
    // under a round above the one in its bundle (format 5/6: above the time).
    myceliumMailbox?.prekeyRoundRaise(above: content.prekeyRound);
    var fresh = 0;
    var deleted = 0;
    for (final c in content.contacts) {
      final hex = bytesToHex(c.userId);
      if (c.deleted) {
        // §15.9: a deleted contact must NOT resurrect via the recovery.
        _deletedContacts.add(hex);
        deleted++;
        continue;
      }
      if (_contacts.containsKey(hex)) continue;
      if (c.foundingEd25519Pk.length != 32) {
        _log.warn('Rescue bundle: contact ${hex.substring(0, 8)} without '
            'founding anchor in the bundle — not created.');
        continue;
      }
      final info = ContactInfo(
        nodeId: c.userId,
        displayName: c.displayName,
        status: c.blocked ? 'blocked' : 'accepted',
        verificationLevel: c.verificationLevel,
        // THE ANCHOR BELONGS IN `seedEpB64` (`peerFoundingPk` looks for
        // it there), URL-safe and without padding like every writer.
        seedEpB64: base64Url.encode(c.foundingEd25519Pk).replaceAll('=', ''),
      );
      info.rememberFoundingAnchor(c.foundingEd25519Pk);
      _contacts[hex] = info;
      _recoveryAnchors[hex] =
          (pairRandom: c.pairRandom, neighbours: c.neighbours);
      _renewalWait(hex, c.renewal); // §13.3.2, D-161: hung on at the anchor
      // The row BEFORE the contact list: a contact that is stored without
      // its waiting row could never be anchored ([_recoveryAnchor] refuses
      // it); a row without its contact is used by nobody.
      _recoveryAnchorSave(hex);
      fresh++;
    }
    if (fresh > 0 || deleted > 0) _saveContacts();

    // THE INVITATION LINE (§15.3.3, K-7). Only UPWARDS.
    final book = inviteLedger;
    var bookChanged = false;
    if (content.inviteGeneration > book.generation) {
      book.generation = content.inviteGeneration;
      bookChanged = true;
    }
    if (content.inviteHighwater > book.highwater) {
      book.highwater = content.inviteHighwater;
      bookChanged = true;
    }
    if (bookChanged) inviteStore.persistHead(book);

    // §13.2.1 (D-150): the groups and channels as they stood, the co-members
    // who are not contacts, the public channels by their identifier.
    _recoveryGroupsApply(content);
    _log.info('Rescue bundle: taken over — own keys '
        '${keys ? "and chain (${content.rotationChain.length} link(s))" : "unchanged (the keys of the words)"}, '
        '$fresh contact(s) waiting for their first envelope, $deleted '
        'deletion mark(s)');
    return fresh;
  }

  /// E7-a: the own current keys and chain from the bundle, when they differ
  /// from the words' keys — an Emergency Key Rotation happened (§4.5.4,
  /// D-33). The chain must lead from this UserID to the bundle's signing
  /// keys (checked hybrid, `RotationChain.holds`); the running mailbox takes
  /// the keys over in the same step (`MailboxRotation.identityRotate`).
  /// `false`: nothing to adopt, or refused (named).
  ///
  /// Without a chain — or with the words' signing keys — the KEM generation
  /// of the bundle is taken all the same ([_recoveryKemAdopt]): a routine
  /// rotation (§4.5.4) lays no chain link, and its keys are random.
  bool _recoveryKeysAdopt(RecoveryBundleContent c) {
    if (c.rotationChain.isEmpty) {
      _recoveryKemAdopt(c);
      return false;
    }
    if (c.ed25519SecretKey.length != 64) return false;
    final ed = Uint8List.fromList(Uint8List.sublistView(c.ed25519SecretKey, 32));
    if (constantTimeEquals(ed, identity.ed25519PublicKey)) {
      _recoveryKemAdopt(c);
      return false;
    }
    if (identity.hasRotated) {
      _log.warn('Rescue bundle: this device already carries a rotation chain '
          '— the bundle\'s keys are NOT written over it');
      return false;
    }
    final chain = [
      for (final l in c.rotationChain)
        StoredRotationLink(
          oldEd25519Pk: l.oldEd25519Pk,
          oldMlDsaPk: l.oldMlDsaPk,
          newEd25519Pk: l.newEd25519Pk,
          newMlDsaPk: l.newMlDsaPk,
          oldSignatureEd25519: l.oldSignatureEd25519,
          oldSignatureMlDsa: l.oldSignatureMlDsa,
        )
    ];
    final dsa = c.rotationChain.last.newMlDsaPk;
    try {
      if (!RotationChain.fromStored(chain)
          .holds(identity.userId, ChainKeys(ed, dsa))) {
        _log.warn('Rescue bundle: the chain does not lead from this UserID to '
            'the bundle\'s keys (§4.5.4) — keys NOT adopted');
        return false;
      }
      if (c.mlKemSecretKey.length != OqsFFI.mlKemSecretKeyLength) {
        throw ArgumentError('ML-KEM secret key of ${c.mlKemSecretKey.length} B');
      }
      identity.adoptRecoveredKeys(
        chain: chain,
        ed25519Pk: ed,
        ed25519Sk: c.ed25519SecretKey,
        mlDsaPk: dsa,
        mlDsaSk: c.mlDsaSecretKey,
        x25519Pk: SodiumFFI().x25519ScalarMult(c.x25519SecretKey, _kX25519Base),
        x25519Sk: c.x25519SecretKey,
        mlKemPk: Uint8List.fromList(c.mlKemSecretKey.sublist(_kMlKemEkOffset,
            _kMlKemEkOffset + OqsFFI.mlKemPublicKeyLength)),
        mlKemSk: c.mlKemSecretKey,
      );
    } on Object catch (e) {
      _log.warn('Rescue bundle: keys NOT adopted — $e');
      return false;
    }
    final p = myceliumMailbox;
    if (p != null) {
      try {
        mycelium.MailboxRotation(p).identityRotate(postBoxFrom(identity));
      } catch (e) {
        _log.error('Rescue bundle: the running mailbox did not take the '
            'recovered keys over ($e) — it takes them at the next start');
      }
    }
    return true;
  }

  /// E7-b: the first envelope of a restored contact that proves its UserID
  /// (mycelium checked the signature and, for a rotated one, the chain). Its
  /// founding key must be the one the bundle named; then its address becomes
  /// the contact's, and the mailbox learns it with the `s_AB` and fixed
  /// neighbours from the bundle — `K_AB`, the codes and step 3 are back
  /// (§4.3, §8.1). `false`: not a waiting contact, or refused (named).
  ///
  /// [by]: what proved the address — the first envelope, or the contact's
  /// signed bundle answering the signed bundle request (§15.1, S436 E-9,
  /// [_recoveryBundleAskOnce]).
  bool _recoveryAnchor(ContactInfo c, mycelium.Address from,
      {String by = 'first envelope'}) {
    final hex = bytesToHex(c.nodeId);
    final waiting = _recoveryAnchors[hex];
    if (waiting == null) return false;
    final founding = from.chain.founding?.ed25519Pk ?? from.ed25519Pk;
    final held = peerFoundingPk(c);
    if (held == null || !constantTimeEquals(held, founding)) {
      _log.warn('Rescue bundle: $by of ${hex.substring(0, 8)} does not '
          'carry the founding key the bundle named — not anchored');
      return false;
    }
    if (!_setContactTrustAnchor(c, hex, from.ed25519Pk, from.mlDsaPk,
        source: 'recovery bundle, $by')) {
      return false;
    }
    c.x25519Pk = from.x25519Pk;
    c.mlKemPk = from.mlKemPk;
    c.kemRotationAt = DateTime.fromMillisecondsSinceEpoch(from.state);
    c.acceptedAt ??= DateTime.now();
    _recoveryAnchors.remove(hex);
    final p = myceliumMailbox;
    if (p != null) {
      p.contactRemember(from,
          pairRandom: waiting.pairRandom,
          neighbours: [
            for (final n in waiting.neighbours) CardAddress(n.ip, n.port)
          ],
          displayName: c.displayName);
      _renewalRestore(p, hex); // §4.3, §13.3.2 (D-161): the same K_AB
      p.node.codeRoute.codesChanged(); // EDGE (§8.1): the pair's codes
      p.host.contactSeatsEdge(); // §5.2: it may take a fixed seat again
    }
    // The contact first, then its row goes: a row left over after a crash
    // in between names a contact that is anchored already and is harmless.
    _saveContacts();
    _recoveryAnchorSave(hex);
    // §9.3 (S449): what was written to it while it waited rested in the
    // parking compartment ([_recoveryRestsForAnchor]); with its address it
    // goes to the mailbox now, whose history sends it again at the edges —
    // after the capability notice owed before the first delivery (§16.2.5),
    // which was not parked. Not in the stack of the envelope that anchored
    // it.
    if (localOutbox.entries.any((e) => e.recipientUserId.hex == hex)) {
      unawaited(Future(() async {
        await _capabilityNoticeFirst(c.nodeId, proto.MessageType.MT_TEXT, null);
        if (myceliumMailbox != null) _myceliumParkedHandedOver(only: hex);
      }));
    }
    _log.event('Rescue bundle: contact ${hex.substring(0, 8)} anchored by its '
        '$by (E7-b) — s_AB ${waiting.pairRandom == null ? "none" : "from the bundle"}, '
        '${waiting.neighbours.length} fixed neighbour(s)');
    // §13.5.1 "with a bundle": the pair is back — the history is asked.
    _catchUpRestoreAfterAnchor(hex);
    return true;
  }

  /// §13.3.2 "current User-KEM-SK": "rotated KEM keys are random and not
  /// seed-derivable (§4.5, E-44) — without this entry, ciphertexts from the
  /// offline period would be unreadable." The KEM generation of the bundle
  /// becomes the current one when it differs from the one held; the held one
  /// (the words' keys) becomes the ONE previous generation — what a routine
  /// rotation does (`adoptKemGeneration`, §4.5.4). The running mailbox takes
  /// it in the same step, as at a rotation (`keyChange`), so that every
  /// envelope from now on carries it. Measured S445 E-7:
  /// `smoke_recovery_bundle_kem_rotation.dart` 5a/5a' red before this.
  void _recoveryKemAdopt(RecoveryBundleContent c) {
    if (c.mlKemSecretKey.length != OqsFFI.mlKemSecretKeyLength ||
        c.x25519SecretKey.length != 32) {
      return;
    }
    if (constantTimeEquals(c.mlKemSecretKey, identity.mlKemSecretKey)) return;
    try {
      identity.adoptKemGeneration(
        x25519Pk: SodiumFFI().x25519ScalarMult(c.x25519SecretKey, _kX25519Base),
        x25519Sk: c.x25519SecretKey,
        mlKemPk: Uint8List.fromList(c.mlKemSecretKey.sublist(_kMlKemEkOffset,
            _kMlKemEkOffset + OqsFFI.mlKemPublicKeyLength)),
        mlKemSk: c.mlKemSecretKey,
        at: DateTime.fromMillisecondsSinceEpoch(c.depositedAtMs),
      );
    } on Object catch (e) {
      _log.warn('Rescue bundle: KEM generation NOT adopted — $e');
      return;
    }
    myceliumMailbox?.keyChange((
      x25519Pk: identity.x25519PublicKey,
      x25519Sk: identity.x25519SecretKey,
      mlKemPk: identity.mlKemPublicKey,
      mlKemSk: identity.mlKemSecretKey,
    ), now: identity.keyRotatedAt);
    _log.info('Rescue bundle: KEM generation of the bundle adopted (§13.3.2) '
        '— the words\' keys are the previous generation');
  }

  /// §15.1 "Two forms of the bundle request" (owner S436 E-9): a restored
  /// contact that waits for its anchor has no KEM key, so nothing can be
  /// sealed to it (§13.3.2). At the first sending attempt to it the device
  /// asks it once for its bundle with the signed request; the signed bundle
  /// that comes back anchors it as its first envelope would ([_recoveryAnchor]).
  /// Once per contact and run: no timer, no repeat (§5.4, D-44) — a lost
  /// request leaves the anchor to the contact's first envelope (§13.2.1).
  /// The moment is the norm's: §13.5.1 asks every restored contact "with a
  /// bundle at the takeover" ([_recoveryBundleAskWaiting], and again after a
  /// restart while it waits); a sending attempt asks too, should that one
  /// not have gone out.
  ///
  /// A restored co-member who is no contact is asked the same way (§13.2.1
  /// N-FD-1, S450 E-1: "or from its key bundle answering the signed bundle
  /// request (§15.1), asked as for a contact"): under its pair's code to its
  /// fixed neighbours from the bundle; its signed bundle anchors it as its
  /// first envelope would ([RecoveryGroupOps._recoveryCoMemberAnchor]). Without
  /// it a co-member that held one-time prekeys of the lost device seals every
  /// new envelope against them and is never anchored (F-DAVE, D-155).
  void _recoveryBundleAskOnce(String hex) {
    final waiting = _recoveryAnchors[hex];
    final c = _contacts[hex];
    final co = waiting == null ? _recoveryCoMembers[hex] : null;
    final p = myceliumMailbox;
    if (p == null || ((waiting == null || c == null) && co == null)) return;
    if (!(_bundleAsked[this] ??= <String>{}).add(hex)) return;
    final neighbours = [
      for (final n in waiting?.neighbours ?? co!.neighbours)
        CardAddress(n.ip, n.port)
    ];
    final sent = p.recoveryBundleAsk(hex, neighbours, (from) {
      final anchored = c != null && waiting != null
          ? _recoveryAnchor(c, from, by: 'signed bundle')
          : _recoveryCoMemberAnchor(hex, from, by: 'signed bundle');
      if (anchored) onStateChanged?.call();
    });
    _log.info('Rescue bundle: signed bundle request to '
        '${co == null ? "" : "co-member "}${_short8(hex)} '
        '${sent ? "asked (sent, or held until the first own fixed neighbour)" : "not sent (no waiting pair or no fixed neighbour)"}');
  }

  /// §13.5.1 "with a bundle at the takeover" (FE-P8-1): every restored
  /// contact and every restored co-member who is no contact (§13.2.1
  /// N-FD-1) still waiting for its anchor is asked once — no timer, no
  /// repeat ([_recoveryBundleAskOnce] keeps the once per run).
  void _recoveryBundleAskWaiting() {
    for (final hex in [
      ..._recoveryAnchors.keys,
      ..._recoveryCoMembers.keys,
    ]) {
      _recoveryBundleAskOnce(hex);
    }
  }

  /// §9.3 × §13.2.1 (S449): does a message of [type] to [hex] rest until the
  /// contact is anchored, instead of failing for lack of its keys? Only for a
  /// restored contact that waits for its anchor: it holds no address yet, so
  /// "the recipient holds no address" — the message "rests in the sender's
  /// history". Not a file ("A file keeps its own rule (§9.4)"), not a call
  /// signal (§17.2), not an ephemeral message (§9.2), not V3 infrastructure,
  /// and not the capability notice: it goes in the signed form before the
  /// first delivery (§16.2.5, D-161) — at the anchor, ahead of what rested
  /// ([_recoveryAnchor]); parked it would count as sent and leave unsigned.
  bool _recoveryRestsForAnchor(String hex, proto.MessageType type) =>
      _recoveryAnchors.containsKey(hex) &&
      type != proto.MessageType.MT_CAPABILITY_NOTICE &&
      !_kFileTypes.contains(type) &&
      !_kCallSignalTypes.contains(type) &&
      !CleonaService.kEphemeralTypes.contains(type) &&
      !kOffDeliveryTypes.contains(type);
}

/// The restored contacts asked for their bundle in this run (identifier hex)
/// — [RecoveryBundleOps._recoveryBundleAskOnce].
final Expando<Set<String>> _bundleAsked = Expando('signed bundle requests');
