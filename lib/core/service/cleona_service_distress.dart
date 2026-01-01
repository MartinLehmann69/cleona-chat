// The distress call at its issuer (v4_2 §13.2.2 point 3, §13.4.2, §13.4.3;
// D-160, S448 P3).
//
//   * WHEN: the user chose recovery WITHOUT a bundle (§13.2.2) and the
//     Emergency Key Rotation took place — the enrolment phase is
//     `recovering` with no bundle found. Then the call of this identity is
//     issued "once the device has a fixed neighbour" (§13.4.3): at the
//     choice and at every collection edge of §8.2 after it, until it is
//     issued. With a bundle no call is issued (§13.3: the bundle brings the
//     contacts back). Each identity of the device decides for itself — one
//     restored from the derivation run of §13.7 too (§13.2.2 point 3: "the
//     distress call of each identity it restores").
//   * ONCE: one call per identity in its life on this device, never renewed
//     (§13.4.3 "Once"): the issue is noted in the device store
//     (`DeviceStore.areaDistressIssued`) before anything else can ask again.
//   * WHAT: the record of the call (mycelium `invitation_box_values.dart`:
//     code, its own key pair, seven box pairs, 31 days, any number of
//     redemptions, the holders = the fixed neighbours at issue) and the
//     call itself (`distress_call.dart`), signed hybrid with the founding
//     keys derived from the seed (§13.4.5).
//   * HOW IT LEAVES: as a system-channel report does (§16.7) — with nodes
//     that showed channel 4, kept until two acknowledged, resting and
//     deposited again at every edge of §16.0 while the call lives
//     (`SystemChannelHub.submitDistress`).
//   * THE WAY BACK: the seven values are asked in one question at every
//     post-box edge while the call lives (`node_first_contact_box.dart`);
//     what answers it is P4/P5.
//
// Nothing here runs on a clock (working rule 5): every step hangs on an
// edge that already exists.

part of 'cleona_service.dart';

/// The node whose collection edges a service listens on for its call.
final Expando<Object> _distressEdgeOn = Expando('distressEdge');

/// The recovery store a service is hung on (`_distressHubAttach`).
final Expando<Object> _distressHubOn = Expando('distressHub');

/// The state of an issued call, for the interface (§13.4.3: "The interface
/// says that it was sent and until when it is valid").
typedef DistressCallState = ({
  DateTime issuedAt,
  DateTime validUntil,
  int acknowledgements,
});

extension DistressIssue on CleonaService {
  /// Whether this identity owes a distress call: recovery chosen, no
  /// bundle found (§13.2.2).
  bool get _distressOwed =>
      _enrol.phase == EnrolmentPhase.recovering && _enrol.found == null;

  /// The issued call of this identity, `null` if none was issued here.
  DistressCallState? get distressCallState {
    final row = identity
        .deviceStoreForWrite()
        ?.entry(DeviceStore.areaDistressIssued, bytesToHex(identity.userId));
    final minute = (row?['m'] as num?)?.toInt();
    if (row == null || minute == null) return null;
    final at = DateTime.fromMillisecondsSinceEpoch(
        minute * Duration.millisecondsPerMinute,
        isUtc: true);
    return (
      issuedAt: at,
      validUntil: at.add(const Duration(minutes: kDistressLifetimeMinutes)),
      acknowledgements:
          systemChannelHub.statusOf(row['h'] as String? ?? '')
                  ?.acknowledgements ??
              0,
    );
  }

  /// Hangs the issue on [p]'s collection edges while a call is owed, and
  /// tries at once. Called whenever the enrolment phase is put into effect.
  void _distressAttach(mycelium.Mailbox p) {
    _distressHubAttach();
    _distressReturnAttach(p); // P5: the receipts of the contacts taken back
    if (!_distressOwed) return;
    final node = p.node;
    if (!identical(_distressEdgeOn[this], node)) {
      _distressEdgeOn[this] = node;
      node.addCollectEdge((_, _) {
        if (identical(myceliumMailbox?.node, node)) _distressTry();
      });
    }
    _distressTry();
  }

  /// Hangs this identity on the device's recovery store once (P4, P2b): the
  /// contact side hears every call the store keeps
  /// ([DistressAnswerOps.distressAnswerAttach]); a phone fetches the sealed
  /// part of a call whose tag is this identity's or one of its contacts'
  /// ([DistressStore.tagMatches], chained over the identities of the
  /// device); the own call issued in an earlier run is no warning
  /// ([DistressAnswerOps.distressIssued]).
  void _distressHubAttach() {
    final store = systemChannelHub.recovery;
    if (store == null || identical(_distressHubOn[this], store)) return;
    _distressHubOn[this] = store;
    distressAnswerAttach(store);
    final before = store.tagMatches;
    store.tagMatches = (open) =>
        (before?.call(open) ?? false) || _distressTagIsOurs(open);
    final hash = identity
        .deviceStoreForWrite()
        ?.entry(DeviceStore.areaDistressIssued, bytesToHex(identity.userId))?['h'];
    final own = hash is String ? store.callOf(hexToBytes(hash)) : null;
    if (own != null) distressIssued(own);
  }

  /// Whether [open]'s tag is this identity's or one of its contacts'
  /// (§13.4.4: one hash per contact, nothing sent).
  bool _distressTagIsOurs(DistressOpen open) {
    if (open.matches(identity.foundingEd25519Pk)) return true;
    for (final k in myceliumMailbox?.contacts ?? const <mycelium.Contact>[]) {
      final founding = _distressFounding(k.address);
      if (founding != null && open.matches(founding.ed25519Pk)) return true;
    }
    return false;
  }

  /// Issues the call when it is owed, not yet issued and a fixed neighbour
  /// is there; otherwise nothing (it rests until the next edge). Returns
  /// whether a call was issued now. Does not throw.
  bool _distressTry() {
    if (!_distressOwed) return false;
    final p = myceliumMailbox;
    final seed = identity.masterSeed;
    final index = identity.hdIndex;
    if (p == null || seed == null || index == null) return false;
    final db = identity.deviceStoreForWrite();
    final key = bytesToHex(identity.userId);
    if (db?.entry(DeviceStore.areaDistressIssued, key) != null ||
        p.distressRecords.isNotEmpty) {
      return false; // §13.4.3 "Once"
    }
    final holders = [
      for (final n in p.node.neighbourhood.fixedNeighbours) ?n.cardAddress(),
    ].take(kDistressHoldersAtMost).toList();
    if (holders.isEmpty) {
      _log.info('Distress call (§13.4.3): rests — no fixed neighbour yet');
      return false;
    }
    try {
      final edSk = identity.foundingEd25519SecretKeyDerived;
      final dsa = HdWallet.deriveMlDsa(seed, index);
      if (edSk == null ||
          bytesToHex(dsa.publicKey) != bytesToHex(identity.foundingMlDsaPk)) {
        _log.warn('Distress call (§13.4.5): NOT issued — the founding keys '
            'cannot be derived from the seed here');
        return false;
      }
      final minute = distressMinuteOf(DateTime.now());
      // One salt for call and record: the record bounds its waiting
      // requests per box key `j`, which the salt decides (§13.4.3).
      final salt = SodiumFFI().randomBytes(kDistressSaltBytes);
      final e = p.distressIssue(
          issueMinute: minute, holders: holders, salt: salt);
      final r = distressOf(e)!, kem = e.kem!;
      final call = distressCallWrite(
          body: DistressBody(
              letterX25519Pk: kem.x25519Pk,
              letterMlKemPk: kem.mlKemPk,
              code: e.code,
              difficulty: e.difficulty,
              holders: holders,
              boxKeys: [for (final b in r.boxes) b.pk]),
          foundingEd25519Pk: identity.foundingEd25519Pk,
          foundingEd25519Sk: edSk,
          foundingMlDsaSk: dsa.secretKey,
          issueMinute: minute,
          salt: salt);
      db?.putEntry(DeviceStore.areaDistressIssued, key, {'m': minute});
      distressIssued(call); // kept by the own store next: no warning (P4)
      final hash = systemChannelHub.submitDistress(call);
      db?.putEntry(
          DeviceStore.areaDistressIssued, key, {'m': minute, 'h': hash});
      _log.event('Distress call (§13.4.3): issued — ${call.length} B, '
          '${holders.length} holder(s) named, valid 31 days, call '
          '${hash.substring(0, 8)}');
      onStateChanged?.call();
      return true;
    } on Object catch (e) {
      _log.warn('Distress call (§13.4.3): not issued — $e');
      return false;
    }
  }
}
