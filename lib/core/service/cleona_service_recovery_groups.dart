// The groups and channels of the recovery bundle (v4_2 §13.2.1 paragraph
// "Each group and channel of the bundle …", §13.3.2 rows "per group", "per
// co-member of a group or private channel who is not a contact", "per
// channel"; D-150 with its supplement, owner S445 E-14…E-22).
//
// ── WHAT THIS FILE DOES ───────────────────────────────────────────────
//
//   * WRITING (format 6): per group its owner, creation time, membership
//     epoch and members; per channel its owner, creation time, own role,
//     public/private, adult flag, language, category — members only where
//     the device is owner or admin of a private channel; per co-member of a
//     group or private channel who is not a contact its founding Ed25519 key,
//     the `s_AB` of each shared group or channel and its fixed neighbours
//     (from the group-pair store of mycelium, `memory_group_pair.dart`).
//   * THE TAKEOVER: each group and private channel is set up again as it
//     stood, only supplementing. Each co-member becomes a pair again: its
//     `K_AB` and codes are formed from its founding key and the `s_AB` the
//     bundle names (§4.3) and registered like a restored contact's
//     (`mailbox_recovery_pairs.dart`); its address comes from its first
//     envelope that proves its UserID or from its key bundle answering the
//     signed bundle request (§15.1, N-FD-1; [RecoveryBundleOps.
//     _recoveryBundleAskOnce]) ([RecoveryGroupOps.
//     _recoveryCoMemberAnchor]); then it is asked with the restore request
//     (§13.5.1) on the group pair. A third member's posts come only from
//     that member (§13.5.2, E-14).
//   * A PUBLIC CHANNEL is subscribed again by its identifier from the
//     directory (§16.3, E-20) — at the takeover and at every answered
//     collection after it until it succeeds.
//   * AN OWN PUBLIC CHANNEL comes back with its channel key; its next
//     generation and the renewed directory entry wait for the held entry of
//     the channel (generation, counter, keepers; §13.2.1, §16.3) — asked when
//     a directory entry is held here and at every edge of §16.0.
//   * §13.3.4 (E-19): the format of the last placement; a newer format places
//     at once, outside the 3-day cadence.
//
// NOT HERE: the re-admission to a group or channel on the shared key — the
// restore request to the owner brings its keys back (§16.2.5 "Catching up
// and restoring", E-22, `_skCatchUp`); nothing new is asked for it.

part of 'cleona_service.dart';

/// Area of the restored co-members (rows keyed by UserID hex) and of the
/// public channels still to subscribe again (row [kRecoveryPublicKey]) in
/// the identity's store. Conversation metadata, kept in the store and nowhere
/// else (§21.4.2), as [kRecoveryBundleArea].
const String kRecoveryGroupsArea = 'recovery_groups';

/// The row of [kRecoveryGroupsArea] with the public channels to subscribe
/// again (`{'ids': {<channel hex>: <category>}}`); one character, so it meets
/// no UserID.
const String kRecoveryPublicKey = '+';

/// The row of [kRecoveryGroupsArea] with the own public channels whose key
/// came back from the bundle and that wait for their held directory entry
/// before the next generation is drawn (`{'ids': [<channel hex>, …]}`); one
/// character, so it meets no UserID.
const String kRecoveryOwnPublicKey = '#';

/// Area of the format of the last placement (§13.3.4, E-19), one row
/// [kRecoveryBundleFormatKey] = `{'format': n}`. Its own area: the rows of
/// [kRecoveryBundleArea] are compared row for row with the file form of an
/// earlier build (`_stateFileIntoStore`), which never carried a format.
const String kRecoveryBundleFormatArea = 'recovery_bundle_format';

/// The one row of [kRecoveryBundleFormatArea].
const String kRecoveryBundleFormatKey = '_';

/// A co-member restored from the bundle that waits for its first envelope:
/// its founding Ed25519 key, the `s_AB` per shared group or channel (hex
/// identifier → 32 B), its fixed neighbours.
typedef RecoveryCoMember = ({
  Uint8List founding,
  Map<String, Uint8List> seeds,
  List<BundleNeighbour> neighbours,
});

final Expando<Map<String, RecoveryCoMember>> _coMembersOf =
    Expando('restored co-members waiting for their first envelope');
final Expando<Map<String, String>> _publicPendingOf =
    Expando('public channels to subscribe again');
final Expando<bool> _publicJoinRuns = Expando('public subscription runs');
final Expando<Set<String>> _ownPublicPendingOf =
    Expando('own public channels waiting for their held directory entry');
final Expando<bool> _ownPublicRuns = Expando('own public renewal runs');

extension RecoveryGroupOps on CleonaService {
  /// Restored co-members waiting for their anchor, by UserID hex.
  Map<String, RecoveryCoMember> get _recoveryCoMembers =>
      _coMembersOf[this] ??= {};

  /// Public channels of a taken-over bundle not subscribed yet: channel hex →
  /// the category the bundle named (the directory entry names none, §16.3).
  Map<String, String> get _recoveryPublicPending =>
      _publicPendingOf[this] ??= {};

  /// Own public channels of a taken-over bundle whose next generation waits
  /// for the held directory entry (§13.2.1, §16.3), by channel hex.
  Set<String> get _recoveryOwnPublicPending => _ownPublicPendingOf[this] ??= {};

  // ── Writing (format 6) ────────────────────────────────────────────────

  /// The groups and channels of the bundle (§13.3.2). A group the identity
  /// has not joined, or that does not name it, is no membership and is not
  /// carried; a system channel neither (§16.7, ownerless).
  List<BundleGroup> _recoveryBundleGroups() {
    final me = identity.userIdHex;
    Uint8List? owner(String hex) {
      final b = hex.length == 64 ? hexToBytes(hex) : null;
      return b != null && b.length == 32 ? b : null;
    }

    final out = <BundleGroup>[];
    for (final g in _groups.values) {
      if (!g.joined || !g.members.containsKey(me)) continue;
      out.add(BundleGroup(
        groupId: hexToBytes(g.groupIdHex),
        name: g.name,
        channel: false,
        members: <BundleGroupMember>[
          for (final m in g.members.values)
            BundleGroupMember(userId: hexToBytes(m.nodeIdHex), role: m.role)
        ],
        ownerUserId: owner(g.ownerNodeIdHex),
        createdAtMs: g.createdAt.millisecondsSinceEpoch,
        membershipEpoch: g.membershipEpoch,
      ));
    }
    for (final c in _channels.values) {
      if (SystemChannels.isSystemChannel(c.channelIdHex)) continue;
      final mine = c.members[me];
      if (mine == null) continue;
      final role = c.ownerNodeIdHex == me ? 'owner' : mine.role;
      // §13.3.2: "for a private channel where the device is owner or admin
      // its members (UserID + role)".
      final holds = !c.isPublic && (role == 'owner' || role == 'admin');
      out.add(BundleGroup(
        groupId: hexToBytes(c.channelIdHex),
        name: c.name,
        channel: true,
        members: <BundleGroupMember>[
          if (holds)
            for (final m in c.members.values)
              BundleGroupMember(userId: hexToBytes(m.nodeIdHex), role: m.role)
        ],
        ownerUserId: owner(c.ownerNodeIdHex),
        createdAtMs: c.createdAt.millisecondsSinceEpoch,
        // S445 E-23: the membership epoch of a channel too.
        membershipEpoch: c.membershipEpoch,
        // S445 E-23/E-24: an own public channel carries the seed of its
        // channel key (`CreatorPubKey`, §16.3), read through the directory's
        // own-device record.
        channelKeySeed: c.isPublic && role == 'owner'
            ? _recoveryChannelKeySeed(c.channelIdHex)
            : null,
        ownRole: role,
        isPublic: c.isPublic,
        isAdult: c.isAdult,
        language: c.language,
        category: c.category,
      ));
    }
    return out;
  }

  /// The co-members who are not contacts (§13.3.2): every group pair of the
  /// mailbox with the seeds of the groups and private channels in [carried]
  /// (hex), and every co-member restored from a bundle that is not anchored
  /// yet — so that a second loss before its first envelope does not lose it.
  List<BundleCoMember> _recoveryBundleCoMembers(Set<String> carried) {
    final out = <BundleCoMember>[];
    final seen = <String>{};
    var withoutFounding = 0;
    bool isContact(String hex) =>
        _contacts[hex] != null && !_contacts[hex]!.isDeleted;
    List<({Uint8List groupId, Uint8List pairRandom})> seedsOf(
            Map<String, Uint8List> seeds) =>
        [
          for (final e in seeds.entries)
            if (carried.contains(e.key))
              (groupId: hexToBytes(e.key), pairRandom: e.value)
        ];

    final p = myceliumMailbox;
    if (p != null) {
      for (final pair in p.groupPairs) {
        final hex = bytesToHex(pair.address.identifier);
        if (isContact(hex) || !seen.add(hex)) continue;
        final founding = pair.address.foundingEd25519Pk;
        if (founding == null) {
          // A rotated address whose chain this copy does not carry: no
          // `K_AB` can be formed from it after a loss (§4.3).
          withoutFounding++;
          _log.warn('Rescue bundle: co-member ${_short8(hex)} not carried — '
              'its address has no founding key (rotated, chain not held)');
          continue;
        }
        final seeds = seedsOf(pair.groupSeeds);
        if (seeds.isEmpty) continue;
        out.add(BundleCoMember(
          userId: hexToBytes(hex),
          foundingEd25519Pk: founding,
          pairRandoms: seeds,
          neighbours: [
            for (final n in pair.neighbours) (ip: n.address, port: n.port)
          ],
          renewal: _renewalOut(p, hex), // §13.3.2, D-161
        ));
      }
    }
    for (final MapEntry(key: hex, value: w) in _recoveryCoMembers.entries) {
      if (isContact(hex) || !seen.add(hex)) continue;
      final seeds = seedsOf(w.seeds);
      if (seeds.isEmpty) continue;
      out.add(BundleCoMember(
        userId: hexToBytes(hex),
        foundingEd25519Pk: w.founding,
        pairRandoms: seeds,
        neighbours: w.neighbours,
        renewal: _renewalsWaiting[hex], // §13.3.2, D-161
      ));
    }
    if (withoutFounding > 0) {
      _log.warn('Rescue bundle: $withoutFounding co-member(s) without a '
          'founding key left out');
    }
    return out;
  }

  // ── The state in the store ────────────────────────────────────────────

  /// Reads the waiting co-members and the public channels still to subscribe
  /// again. Called with the bundle state ([RecoveryBundleOps.
  /// _recoveryStateLoad]); nothing there: both empty.
  void _recoveryGroupsLoad() {
    _recoveryCoMembers.clear();
    _recoveryPublicPending.clear();
    _recoveryOwnPublicPending.clear();
    // §13.2.1: an own public channel of a taken-over bundle waits for its
    // held directory entry — asked when one is held and at every edge.
    _moderation.ownEntryAwaited = () {
      if (_recoveryOwnPublicPending.isNotEmpty) {
        unawaited(_recoveryOwnPublicDue());
      }
    };
    final Map<String, Map<String, dynamic>> rows;
    try {
      rows = store.loadArea(kRecoveryGroupsArea);
    } catch (e) {
      _log.warn('Rescue bundle: restored co-members not readable ($e) — '
          'start empty');
      return;
    }
    final pub = rows.remove(kRecoveryPublicKey)?['ids'];
    if (pub is Map) {
      for (final MapEntry(:key, :value) in pub.entries) {
        if (key is String) _recoveryPublicPending[key] = value is String ? value : '';
      }
    }
    final own = rows.remove(kRecoveryOwnPublicKey)?['ids'];
    if (own is List) {
      _recoveryOwnPublicPending.addAll(own.whereType<String>());
    }
    for (final MapEntry(:key, :value) in rows.entries) {
      try {
        _recoveryCoMembers[key] = (
          founding: base64Decode(value['f'] as String),
          seeds: {
            for (final MapEntry(key: g, value: s)
                in (value['s'] as Map).entries)
              g as String: base64Decode(s as String)
          },
          neighbours: _recoveryAnchorOf(value).neighbours,
        );
        _renewalWait(key, _bundleRenewalOf(value['r'])); // D-161
      } catch (e) {
        _log.warn('Rescue bundle: restored co-member ${_short8(key)} not '
            'readable ($e) — skipped');
      }
    }
  }

  /// Writes EXACTLY ONE waiting co-member — or removes its row.
  void _recoveryCoMemberSave(String hex) {
    try {
      final w = _recoveryCoMembers[hex];
      if (w == null) {
        store.removeEntry(kRecoveryGroupsArea, hex);
        return;
      }
      store.putEntry(kRecoveryGroupsArea, hex, {
        ..._recoveryAnchorRow((pairRandom: null, neighbours: w.neighbours)),
        'f': base64Encode(w.founding),
        's': {
          for (final MapEntry(key: g, value: s) in w.seeds.entries)
            g: base64Encode(s)
        },
        'r': ?_bundleRenewalJson(_renewalsWaiting[hex]), // D-161
      });
    } catch (e) {
      _log.warn('Rescue bundle: restored co-member ${_short8(hex)} not '
          'written ($e)');
    }
  }

  void _recoveryPublicSave() {
    try {
      if (_recoveryPublicPending.isEmpty) {
        store.removeEntry(kRecoveryGroupsArea, kRecoveryPublicKey);
      } else {
        store.putEntry(kRecoveryGroupsArea, kRecoveryPublicKey,
            {'ids': Map<String, String>.of(_recoveryPublicPending)});
      }
    } catch (e) {
      _log.warn('Rescue bundle: public channels to subscribe again not '
          'written ($e)');
    }
  }

  void _recoveryOwnPublicSave() {
    try {
      if (_recoveryOwnPublicPending.isEmpty) {
        store.removeEntry(kRecoveryGroupsArea, kRecoveryOwnPublicKey);
      } else {
        store.putEntry(kRecoveryGroupsArea, kRecoveryOwnPublicKey,
            {'ids': _recoveryOwnPublicPending.toList()..sort()});
      }
    } catch (e) {
      _log.warn('Rescue bundle: own public channels waiting for their '
          'directory entry not written ($e)');
    }
  }

  /// §13.3.4 (E-19): the bundle format of the last placement. No row: the
  /// last placement was made by a build before format 6 — every placement
  /// from format 6 on writes it ([_recoveryBundleFormatSave]).
  int _recoveryBundleFormatPlaced() {
    try {
      final f = store.loadArea(kRecoveryBundleFormatArea)[
          kRecoveryBundleFormatKey]?['format'];
      return f is int ? f : kBundleFormatPrevious;
    } catch (e) {
      // Not readable: nothing is placed outside the cadence for it.
      _log.warn('Rescue bundle: format of the last placement not readable '
          '($e)');
      return kBundleFormatVersion;
    }
  }

  void _recoveryBundleFormatSave() {
    try {
      store.putEntry(kRecoveryBundleFormatArea, kRecoveryBundleFormatKey,
          {'format': kBundleFormatVersion});
    } catch (e) {
      _log.warn('Rescue bundle: format of the placement not written ($e)');
    }
  }

  // ── The takeover (§13.2.1) ────────────────────────────────────────────

  /// Sets each group and private channel of [content] up again as it stood,
  /// holds each co-member who is not a contact until its first envelope, and
  /// subscribes each public channel again. ONLY SUPPLEMENTING: a group or
  /// channel the device holds stays as it is. A format-5 record carries no
  /// state and sets nothing up (named).
  ({int groups, int channels, int coMembers, int public}) _recoveryGroupsApply(
      RecoveryBundleContent content) {
    final me = identity.userIdHex;
    String nameOf(String hex) =>
        hex == me ? displayName : (_contacts[hex]?.displayName ?? '');
    var groups = 0, channels = 0, stateless = 0, public = 0;
    // §13.2.1 (S445 E-23/E-24): own public channels whose key came back.
    final ownPublic = <String>[];
    for (final b in content.groups) {
      final id = bytesToHex(b.groupId);
      // §13.2.1: "The owner of a public channel takes its channel key back
      // from the bundle" — it is set up as it stood, as the owner.
      final ownedPublic = b.channel &&
          b.isPublic &&
          b.hasState &&
          b.channelKeySeed.length == 32 &&
          bytesToHex(b.ownerUserId) == me;
      if (b.channel && b.isPublic && !ownedPublic) {
        // §13.2.1: "A public channel is subscribed again by its identifier
        // from the directory (§16.3)."
        if (!_channels.containsKey(id)) {
          _recoveryPublicPending[id] = b.category;
          public++;
        }
        continue;
      }
      if (!b.hasState) {
        stateless++;
        continue;
      }
      if (_groups.containsKey(id) || _channels.containsKey(id)) continue;
      final ownerHex = bytesToHex(b.ownerUserId);
      if (!_groupMayBeHeld(id, epoch: b.membershipEpoch, namesMe: true)) {
        continue;
      }
      final created = DateTime.fromMillisecondsSinceEpoch(b.createdAtMs);
      if (b.channel) {
        final own = b.ownRole.isEmpty ? 'subscriber' : b.ownRole;
        final members = <String, ChannelMemberInfo>{
          for (final m in b.members)
            bytesToHex(m.userId): ChannelMemberInfo(
                nodeIdHex: bytesToHex(m.userId),
                displayName: nameOf(bytesToHex(m.userId)),
                role: m.role),
        };
        // A subscriber's bundle names no members: it holds the short list —
        // the owner and itself (§16.2.2) — until the owner gives it more.
        members.putIfAbsent(
            ownerHex,
            () => ChannelMemberInfo(
                nodeIdHex: ownerHex,
                displayName: nameOf(ownerHex),
                role: 'owner'));
        members[me] = ChannelMemberInfo(
          nodeIdHex: me,
          displayName: displayName,
          role: ownerHex == me ? 'owner' : own,
          ed25519Pk: identity.ed25519PublicKey,
          x25519Pk: identity.x25519PublicKey,
          mlKemPk: identity.mlKemPublicKey,
        );
        _channels[id] = ChannelInfo(
          channelIdHex: id,
          name: b.name,
          ownerNodeIdHex: ownerHex,
          createdAt: created,
          isPublic: ownedPublic,
          isAdult: b.isAdult,
          language: b.language.isEmpty ? 'de' : b.language,
          category: b.category.isEmpty ? 'general' : b.category,
          members: members,
          // S445 E-23: the epoch as it stood, so that the next change of a
          // restored owner or admin is newer than what the members hold.
          membershipEpoch: b.membershipEpoch,
          roleView: own == 'subscriber' && ownerHex != me,
        );
        if (ownedPublic) {
          // The key through the directory's own-device record — the one
          // public way in (`twinKeyTake`, kept only for a matching channel).
          _moderation.directory.twinKeyTake(id, {
            'k': base64Encode(SodiumFFI()
                .generateEd25519KeyPairFromSeed(b.channelKeySeed)
                .secretKey),
          });
          ownPublic.add(id);
        }
        conversations.putIfAbsent(
            id,
            () => Conversation(
                  id: id,
                  displayName: b.name,
                  isChannel: true,
                  notificationsEnabled:
                      notificationSound.settings.defaultChannelNotify,
                ));
        channels++;
      } else {
        final members = <String, GroupMemberInfo>{
          for (final m in b.members)
            bytesToHex(m.userId): GroupMemberInfo(
                nodeIdHex: bytesToHex(m.userId),
                displayName: nameOf(bytesToHex(m.userId)),
                role: m.role),
        };
        final mine = members[me];
        members[me] = GroupMemberInfo(
          nodeIdHex: me,
          displayName: displayName,
          role: mine?.role ?? (ownerHex == me ? 'owner' : 'member'),
          ed25519Pk: identity.ed25519PublicKey,
          x25519Pk: identity.x25519PublicKey,
          mlKemPk: identity.mlKemPublicKey,
        );
        _groups[id] = GroupInfo(
          groupIdHex: id,
          name: b.name,
          ownerNodeIdHex: ownerHex,
          createdAt: created,
          membershipEpoch: b.membershipEpoch,
          members: members,
          joined: true,
        );
        conversations.putIfAbsent(
            id,
            () => Conversation(
                  id: id,
                  displayName: b.name,
                  isGroup: true,
                  notificationsEnabled:
                      notificationSound.settings.defaultGroupNotify,
                ));
        groups++;
      }
      // What waited here for the group (§16.2.2) — as at a joining.
      _groupWaitingApply(id);
    }
    if (groups > 0) _saveGroups();
    if (channels > 0) _saveChannels();
    if (groups > 0 || channels > 0) _saveConversations();

    // The co-members who are not contacts: held until their first envelope.
    var held = 0;
    final p = myceliumMailbox;
    for (final c in content.coMembers) {
      final hex = bytesToHex(c.userId);
      if (hex == me || _contacts.containsKey(hex)) continue;
      if (p?.groupPairOrNull(hex) != null) continue;
      final seeds = <String, Uint8List>{
        for (final s in c.pairRandoms)
          if (_groups.containsKey(bytesToHex(s.groupId)) ||
              _channels.containsKey(bytesToHex(s.groupId)))
            bytesToHex(s.groupId): s.pairRandom
      };
      if (seeds.isEmpty) continue;
      _recoveryCoMembers[hex] = (
        founding: c.foundingEd25519Pk,
        seeds: seeds,
        neighbours: c.neighbours,
      );
      _renewalWait(hex, c.renewal); // §13.3.2, D-161: hung on at the anchor
      _recoveryCoMemberSave(hex);
      held++;
    }
    if (public > 0) _recoveryPublicSave();
    if (stateless > 0) {
      _log.warn('Rescue bundle: $stateless group(s)/channel(s) of a format-'
          '${content.formatRead} bundle carry no owner, creation time or '
          'epoch — not set up (§13.3.2)');
    }
    _log.info('Rescue bundle: $groups group(s) and $channels private '
        'channel(s) set up again, $held co-member(s) waiting for their first '
        'envelope, $public public channel(s) to subscribe again (§13.2.1)');
    if (_recoveryPublicPending.isNotEmpty) unawaited(_recoveryPublicJoin());
    if (ownPublic.isNotEmpty) {
      _recoveryOwnPublicPending.addAll(ownPublic);
      _recoveryOwnPublicSave();
      unawaited(_recoveryOwnPublicDue());
    }
    return (groups: groups, channels: channels, coMembers: held, public: public);
  }

  /// The waiting co-members for the mailbox (`recoveryPairs`): `K_AB` and the
  /// codes are formed from the founding key and the `s_AB` of the smallest
  /// shared group — the seed a pair sends under once both sides carry the
  /// same groups (`GroupPair.pairRandom`, §4.3, D-131).
  Map<String, ({Uint8List sAB, Uint8List foundingPk})>
      _recoveryCoMemberPairs() => {
            for (final MapEntry(key: hex, value: w)
                in _recoveryCoMembers.entries)
              if (w.seeds.isNotEmpty && !_contacts.containsKey(hex))
                hex: (
                  sAB: w.seeds[(w.seeds.keys.toList()..sort()).first]!,
                  foundingPk: w.founding,
                ),
          };

  /// A waiting co-member's fixed neighbours as they come (§8.1, §9.2) — they
  /// replace the bundle's. `false`: not a waiting co-member.
  bool _recoveryCoMemberNeighbours(String hex, List<CardAddress> list) {
    final w = _recoveryCoMembers[hex];
    if (w == null) return false;
    _recoveryCoMembers[hex] = (
      founding: w.founding,
      seeds: w.seeds,
      neighbours: [for (final n in list) (ip: n.address, port: n.port)],
    );
    _recoveryCoMemberSave(hex);
    return true;
  }

  /// §13.2.1: the first envelope of a restored co-member [hex] that proves
  /// its UserID (mycelium checked signature and chain). Its founding key must
  /// be the one the bundle named; then the group pair is formed again for
  /// every shared group or channel the device holds, with the `s_AB` of the
  /// bundle (`groupPairSeed` + `groupPairRemember`, the path of a joining,
  /// §16.2.2), and the co-member is asked with the restore request on the
  /// group pair (§13.5.1). `false`: not a waiting co-member, or refused.
  ///
  /// [by]: what proved the address — the first envelope, or the co-member's
  /// signed bundle answering the signed bundle request (§15.1, §13.2.1
  /// N-FD-1, [RecoveryBundleOps._recoveryBundleAskOnce]).
  bool _recoveryCoMemberAnchor(String hex, mycelium.Address from,
      {String by = 'first envelope'}) {
    final w = _recoveryCoMembers[hex];
    final p = myceliumMailbox;
    if (w == null || p == null) return false;
    final founding = from.chain.founding?.ed25519Pk ?? from.ed25519Pk;
    if (!constantTimeEquals(founding, w.founding)) {
      _log.warn('Rescue bundle: $by of co-member ${_short8(hex)} does not '
          'carry the founding key the bundle named — not anchored');
      return false;
    }
    final neighbours = [
      for (final n in w.neighbours) CardAddress(n.ip, n.port)
    ];
    final id = hexToBytes(hex);
    final formed = <String>[];
    for (final gid in w.seeds.keys.toList()..sort()) {
      if (!_groups.containsKey(gid) && !_channels.containsKey(gid)) continue;
      final g = hexToBytes(gid);
      p.groupPairSeed(g, id, w.seeds[gid]!);
      if (p.groupPairRemember(from, g, neighbours: neighbours)) formed.add(gid);
    }
    // §4.3, §13.3.2 (D-161): the parts belong to the pair, not to a group.
    if (formed.isNotEmpty) _renewalRestore(p, hex);
    // The pair or nothing: the row goes either way — a group the device no
    // longer holds carries no pair (§4.3 "ends when no shared group carries
    // it").
    _recoveryCoMembers.remove(hex);
    _recoveryCoMemberSave(hex);
    if (formed.isEmpty) {
      _log.warn('Rescue bundle: co-member ${_short8(hex)} proved itself, but '
          'no group or channel this device holds carries it any more — no '
          'pair');
      return false;
    }
    _log.event('Rescue bundle: co-member ${_short8(hex)} anchored by its '
        '$by — group pair formed again for ${formed.length} '
        'group(s)/channel(s) (§13.2.1)');
    // §13.5.1 "Who is asked: every restored contact and every group pair":
    // on the group pair, naming a group both belong to.
    _catchUpRestoreAfterAnchor(hex, groupHex: formed.first);
    return true;
  }

  /// The 32-B seed of the channel key (`CreatorPubKey`, §16.3) of the own
  /// public channel [channelIdHex], read through the directory's own-device
  /// record (`twinKeyOf`, JSON `k` = the 64-B libsodium secret key, seed ‖
  /// public key), or `null` when this device holds none (a channel created
  /// before S444 K6 has none, N-9 a).
  Uint8List? _recoveryChannelKeySeed(String channelIdHex) {
    final k = _moderation.directory.twinKeyOf(channelIdHex)?['k'];
    if (k is! String) return null;
    try {
      final sk = base64Decode(k);
      return sk.length == 64 ? Uint8List.sublistView(sk, 0, 32) : null;
    } catch (_) {
      return null;
    }
  }

  /// The own public channels of a taken-over bundle whose held directory
  /// entry is here now get their next generation and their renewed entry
  /// ([_recoveryOwnPublicRenew]); the others wait. Called at the takeover,
  /// when a directory entry is held here and at every edge of §16.0
  /// (`ChannelModerationService.ownEntryAwaited`). No clock.
  Future<void> _recoveryOwnPublicDue() async {
    final pending = _recoveryOwnPublicPending;
    if (pending.isEmpty || (_ownPublicRuns[this] ?? false)) return;
    _ownPublicRuns[this] = true;
    var done = 0;
    try {
      for (final id in pending.toList()) {
        if (await _recoveryOwnPublicRenew(id)) {
          pending.remove(id);
          done++;
        }
      }
    } finally {
      _ownPublicRuns[this] = false;
    }
    if (done > 0) _recoveryOwnPublicSave();
  }

  /// §13.2.1 (S445 E-23/E-24): the owner of a public channel "draws the next
  /// generation (§16.2.5) — the keys of the previous one never left the lost
  /// device — and renews its directory entry with it (§16.3)". The bundle
  /// names neither the generation in force nor the counter nor the keepers;
  /// the held directory entry of the channel names all three (§16.3, fetched
  /// as every object of the moderation channel, §16.0). So the device waits
  /// for it: the next generation follows the entry's (§16.2.5), the renewal
  /// counts on from the entry's counter — a holder "replaces a held entry …
  /// only by one with a higher counter" (§16.3) —, and the entry's keepers
  /// stay on the list until the own members and desktops form one again
  /// (§16.2.5 "Keepers"). Without a role pseudonym (no over-18
  /// self-declaration) the directory refuses and logs it; `renewOwn` renews
  /// at a later edge. Returns `true` when nothing waits any more.
  Future<bool> _recoveryOwnPublicRenew(String channelIdHex) async {
    final dir = _moderation.directory;
    final key = dir.twinKeyOf(channelIdHex)?['k'];
    final c = _channels[channelIdHex];
    if (key is! String ||
        c == null ||
        !c.isPublic ||
        c.ownerNodeIdHex != identity.userIdHex) {
      _log.warn('Rescue bundle: own public channel ${_short8(channelIdHex)} '
          'is not held with its key any more — no new generation');
      return true;
    }
    if (_sk(channelIdHex)?.current != null) return true;
    final held = dir.entryOf(channelIdHex);
    if (held == null) {
      _log.info('Rescue bundle: own public channel ${_short8(channelIdHex)} '
          'taken back with its key — the next generation waits for its held '
          'directory entry (§13.2.1, §16.3)');
      return false;
    }
    try {
      // The held entry becomes the last own one: the renewal counts on from
      // its counter (`PublicChannelDirectory.publish`).
      dir.twinKeyTake(
          channelIdHex, {'k': key, 'e': base64Encode(held.object.bytes)});
      final m = held.reading;
      if (!sharedKeyOff) {
        final s = _skOrNew(channelIdHex);
        if (s.keepers.isEmpty) {
          s.keepers = [for (final k in m.keepers) Uint8List.fromList(k)];
        }
        await _skNewGeneration(channelIdHex, after: m.generation);
      }
      final renewed = await publishChannelToIndex(channelIdHex);
      _log.event('Rescue bundle: own public channel ${_short8(channelIdHex)} '
          'taken back with its key — generation ${m.generation + 1} drawn '
          'after the held directory entry (counter ${held.counter}), entry '
          '${renewed ? "renewed" : "not renewed yet (renewed at a later edge)"} '
          '(§13.2.1)');
    } catch (e) {
      _log.warn('Rescue bundle: own public channel ${_short8(channelIdHex)} '
          'not renewed ($e)');
    }
    return true;
  }

  /// §13.2.1, §16.3 (E-20): subscribes each public channel of the taken-over
  /// bundle again by its identifier from the held directory entry
  /// ([ChannelModerationService.joinPublicChannel]). Called at the takeover
  /// and at every answered collection after it ([CleonaServiceCatchUp.
  /// collectionAnswered]); a channel whose entry is not held yet stays for
  /// the next one. No clock.
  Future<void> _recoveryPublicJoin() async {
    if (_recoveryPublicPending.isEmpty || (_publicJoinRuns[this] ?? false)) {
      return;
    }
    _publicJoinRuns[this] = true;
    var joined = 0;
    try {
      for (final MapEntry(key: id, value: category)
          in Map<String, String>.of(_recoveryPublicPending).entries) {
        bool ok;
        try {
          ok = await _moderation.joinPublicChannel(id);
        } catch (e) {
          _log.warn('Rescue bundle: public channel ${_short8(id)} not '
              'subscribed again ($e)');
          ok = false;
        }
        if (!ok) continue;
        _recoveryPublicPending.remove(id);
        joined++;
        // The directory entry names no category (§16.3); the bundle does.
        final c = _channels[id];
        if (c != null && category.isNotEmpty && c.category != category) {
          c.category = category;
          _saveChannels();
        }
        _log.event('Rescue bundle: public channel ${_short8(id)} subscribed '
            'again by its identifier (§13.2.1, §16.3)');
      }
    } finally {
      _publicJoinRuns[this] = false;
    }
    if (joined > 0) {
      _recoveryPublicSave();
      onStateChanged?.call();
    } else {
      _log.info('Rescue bundle: ${_recoveryPublicPending.length} public '
          'channel(s) not subscribed yet — no directory entry held, asked '
          'again at the next collection');
    }
  }
}
