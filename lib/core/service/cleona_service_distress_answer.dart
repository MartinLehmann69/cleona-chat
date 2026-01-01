// The contact side of a distress call (V4.2 §13.4.4, §13.4.3 "The way back
// is a first-contact request", §15.5 "pair secret", §15.8, §4.6; D-160,
// owner S447 E-13 "Q8 Ja bauen"). S448 Notruf P4.
//
// ── WHAT HAPPENS ──────────────────────────────────────────────────────────
//
// A device that keeps a new object of the recovery channel
// (`DistressStore.onKept`, attached by [DistressAnswerOps.distressAnswerAttach])
// compares its tag with the founding keys of this identity's contacts — one
// hash per contact, nothing sent. On a match it
//
//   1. checks both signatures against the founding keys it holds (the
//      contact's keys where it never rotated, else the first keys of its
//      rotation chain), the issue minute and that it has not answered the
//      call before (hash kept 31 days); a call that fails is discarded;
//   2. does nothing further for a blocked contact;
//   3. makes the recovery visible ([DistressNotice], never adopted silently);
//   4. discards the one-time prekeys it holds of that identity;
//   5. answers without asking — a request (2) as from a `cleona:2:` line,
//      sealed against the call's own key pair, carrying the pair secret it
//      holds, left under `dayValue(box key j)` — except where it holds keys
//      later in the rotation chain than the founding keys or received an
//      envelope of that identity within the last 7 days: then it asks its
//      user ([DistressSeen.askUser]) and answers only on the user's act
//      ([DistressAnswerOps.distressAnswerConfirm]) — without renewal parts,
//      and where it holds later keys with a NEW pair secret instead of the
//      one held (§13.5.5, §15.5 "Re-contact"; D-161, S448 FE-1).
//
// A device of the identity itself that sees a call of its own identity
// reports it as a warning ([DistressSeen.ownIdentity], F-3 a) — not the call
// this device issued itself ([DistressAnswerOps.distressIssued]).
//
// ── WHAT REACHES THE INTERFACE ────────────────────────────────────────────
//
// Every outcome is a [DistressNotice] in [DistressAnswerOps.distressNotices],
// announced by `onStateChanged`; step 3 is a system line in the contact's
// conversation (`distress_contact_restoring`). The view the interface reads
// (questions, own-words warning, add-back suggestions) is built in
// `cleona_service_distress_return.dart` (P5).
//
// ── MEMORY ────────────────────────────────────────────────────────────────
//
// The answered hashes live in memory, 31 days from the issue minute. A call
// reaches this side once per device: the store keeps the hashes it holds and
// refused across a restart and offers neither again (`DistressStore.offer`).
// Nothing runs on a clock (rule 5): a hash older than 31 days leaves at the
// next call.

part of 'cleona_service.dart';

/// What a kept distress call became at this identity.
enum DistressSeen {
  /// Step 5 without a question: the request (2) is on its way.
  answered,

  /// Step 5 with the warning of §15.8: the user decides.
  askUser,

  /// F-3 a: a call of this identity itself, issued elsewhere.
  ownIdentity,
}

/// One outcome for the interface. [contactHex]: the contact the call is of
/// (for [DistressSeen.ownIdentity] this identity); [callHex]: the hash of the
/// call, the handle of [DistressAnswerOps.distressAnswerConfirm].
typedef DistressNotice = ({
  DistressSeen kind,
  String contactHex,
  String callHex,
  int issueMinute,
  DateTime at,
});

/// How long the box key's index ranges (§13.4.3: seven values).
const int _distressBoxes = kDistressBoxKeys;

class _DistressState {
  /// Call hash → issue minute: answered, asked or refused once.
  final Map<String, int> seen = {};

  /// Call hash → the call and its contact, while the user has not decided;
  /// [wasVerified]: the contact's level before the warning reset it (§15.8);
  /// [later]: the contact holds keys later in the rotation chain than the
  /// call's founding keys (§13.5.5: the pair starts with a new `s_AB`).
  final Map<String,
          ({Uint8List call, String contactHex, bool wasVerified, bool later})>
      asking = {};

  /// Hashes of calls this device issued for its own identity.
  final Set<String> ownIssued = {};

  /// F-3 a: the newest own-identity warning the user has read (P5).
  DateTime? ownSeen;

  final List<DistressNotice> notices = [];
}

final Expando<_DistressState> _distressStates = Expando('distress answer');

extension DistressAnswerOps on CleonaService {
  _DistressState get _distress => _distressStates[this] ??= _DistressState();

  /// Every outcome so far, oldest first.
  List<DistressNotice> get distressNotices =>
      List.unmodifiable(_distress.notices);

  /// Listens to [store]: every call it keeps from now on reaches
  /// [distressCallKept]. Each identity of the device attaches once.
  void distressAnswerAttach(DistressStore store) {
    final before = store.onKept;
    store.onKept = (call) {
      before?.call(call);
      distressCallKept(call);
    };
  }

  /// [call] was issued by this device for its own identity (P3): it is no
  /// warning when this device keeps it.
  void distressIssued(Uint8List call) =>
      _distress.ownIssued.add(bytesToHex(objectHash(call)));

  /// §13.4.4 for one kept [call]. Returns what it became, `null` for
  /// nothing (no match, failed check, blocked, answered before).
  DistressSeen? distressCallKept(Uint8List call, {DateTime? now}) {
    if (_disposed) return null;
    final t = now ?? DateTime.now();
    final minute = distressMinuteOf(t);
    final s = _distress;
    s.seen.removeWhere((_, m) => minute - m > kDistressLifetimeMinutes);
    final open = DistressOpen.read(call);
    if (open == null) return null;
    final hex = bytesToHex(objectHash(call));
    if (s.seen.containsKey(hex)) return null;
    final short = hex.substring(0, 8);
    // F-3 a: a call of this identity itself.
    if (open.matches(identity.foundingEd25519Pk)) {
      if (s.ownIssued.contains(hex)) return null;
      final r = distressCallRead(call,
          foundingEd25519Pk: identity.foundingEd25519Pk,
          foundingMlDsaPk: identity.foundingMlDsaPk,
          nowMinute: minute);
      if (!r.ok) {
        _log.warn('Distress call $short of the own identity discarded: '
            '${r.fault} (§13.4.4 1)');
        return null;
      }
      s.seen[hex] = open.issueMinute;
      _log.event('Distress call $short of the OWN identity — the 24 words '
          'were entered on another device (§13.4.4, F-3 a)');
      return _distressNote(DistressSeen.ownIdentity,
          bytesToHex(identity.userId), hex, open, t);
    }
    final p = myceliumMailbox;
    if (p == null) return null;
    for (final k in p.contacts) {
      final founding = _distressFounding(k.address);
      if (founding == null || !open.matches(founding.ed25519Pk)) continue;
      final contactHex = mycelium.identifierFrom(k.address);
      final c = _contacts[contactHex];
      final status = c?.status;
      if (c == null || (status != 'accepted' && status != 'blocked')) continue;
      final cShort = contactHex.substring(0, 8);
      // Step 1.
      final r = distressCallRead(call,
          foundingEd25519Pk: founding.ed25519Pk,
          foundingMlDsaPk: founding.mlDsaPk,
          nowMinute: minute);
      if (!r.ok) {
        _log.warn('Distress call $short of $cShort discarded: ${r.fault} '
            '(§13.4.4 1)');
        return null;
      }
      s.seen[hex] = open.issueMinute;
      // Step 2.
      if (status == 'blocked') {
        _log.info('Distress call $short of $cShort — blocked contact, '
            'nothing further (§13.4.4 2)');
        return null;
      }
      // Step 3: "[Name] is restoring on a new device" in that conversation —
      // a recovery is made visible, never adopted silently (P5).
      _addSystemMessage(
          contactHex, noticeWithName(kNoticeDistressRestoring, c.displayName),
          type: UiMessageType.identityDeleted); // system message type
      _saveConversations();
      // Step 4.
      p.prekeys.held.discard(contactHex);
      // Step 5: keys later in the chain, or an envelope within 7 days.
      final later = k.address.rotated;
      final seenAt = c.lastAckedAt;
      final recent =
          seenAt != null && t.difference(seenAt) < const Duration(days: 7);
      if (later || recent) {
        // The warning of §15.8: the contact's verification level falls to
        // `unverified`; adoption is the user's explicit act (P5).
        final change = onIdentityRotation(c.verificationLevel);
        c.applyKeyChange(change);
        _saveContacts();
        s.asking[hex] = (
          call: Uint8List.fromList(call),
          contactHex: contactHex,
          wasVerified: change.wasVerified,
          later: later,
        );
        _log.event('Distress call $short of $cShort — '
            '${later ? "keys later in its rotation chain held" : "an envelope of it within 7 days"}: '
            'the user decides, nothing sent (§13.4.4 5, §15.8)');
        return _distressNote(DistressSeen.askUser, contactHex, hex, open, t);
      }
      if (!_distressAnswer(p, k, r.open!, r.body!)) return null;
      return _distressNote(DistressSeen.answered, contactHex, hex, open, t);
    }
    return null;
  }

  /// The user's act on a [DistressSeen.askUser] (§13.4.4 5): the request
  /// (2) goes out now. `false`: nothing asked under [callHex], or the call
  /// no longer holds (older than 31 days, contact gone, no pair).
  bool distressAnswerConfirm(String callHex, {DateTime? now}) {
    final a = _distress.asking.remove(callHex);
    final p = myceliumMailbox;
    if (a == null || p == null) return false;
    final k = p.contactOrNull(a.contactHex);
    final founding = k == null ? null : _distressFounding(k.address);
    if (k == null || founding == null) return false;
    final t = now ?? DateTime.now();
    final r = distressCallRead(a.call,
        foundingEd25519Pk: founding.ed25519Pk,
        foundingMlDsaPk: founding.mlDsaPk,
        nowMinute: distressMinuteOf(t));
    // D-161: after the warning of step 5 no renewal parts go along. Where
    // the contact holds keys the caller has seen superseded, not even the
    // pair secret held does (§15.5 "never receives the pair secret held —
    // keys the issuer has seen superseded included"; §13.5.5 "the pair
    // starts with a new s_AB and no renewal parts"): a new one goes out.
    if (!r.ok ||
        !_distressAnswer(p, k, r.open!, r.body!,
            parts: false, freshPair: a.later)) {
      onStateChanged?.call();
      return false;
    }
    _distressNote(DistressSeen.answered, a.contactHex, callHex, r.open!, t);
    return true;
  }

  /// The user declined a [DistressSeen.askUser]: nothing is sent.
  bool distressAnswerDecline(String callHex) {
    if (_distress.asking.remove(callHex) == null) return false;
    _log.info('Distress call ${callHex.substring(0, 8)} declined by the user');
    onStateChanged?.call();
    return true;
  }

  /// The founding keys this side holds of [a] (§13.4.4 1): its keys where
  /// it never rotated, else the first keys of its chain — `null` for a
  /// rotated copy without its chain.
  ChainKeys? _distressFounding(mycelium.Address a) =>
      a.rotated ? a.chain.founding : ChainKeys(a.ed25519Pk, a.mlDsaPk);

  DistressSeen _distressNote(DistressSeen kind, String contactHex,
      String callHex, DistressOpen open, DateTime at) {
    _distress.notices.add((
      kind: kind,
      contactHex: contactHex,
      callHex: callHex,
      issueMinute: open.issueMinute,
      at: at,
    ));
    onStateChanged?.call();
    return kind;
  }

  /// The request (2) to the call of [k] (§13.4.3): a join as from a
  /// `cleona:2:` line — the card formed from the call (code, difficulty, the
  /// first holder as its neighbour, no address of the device, §13.4.2), the
  /// call's own key pair as the counterpart's sealing keys, the pair secret
  /// held, left under `dayValue(box key j)` with
  /// `j = SHA-256(own identifier ‖ salt)[0] mod 7`.
  ///
  /// [freshPair]: the contact holds keys the caller has seen superseded —
  /// the request carries a NEW pair secret instead of the one held, and no
  /// renewal parts (§13.5.5, §15.5 "Re-contact"; D-161). The pair held stays
  /// as it is until the answer (3) brings the new value back; without an
  /// answer nothing of it is lost.
  bool _distressAnswer(mycelium.Mailbox p, mycelium.Contact k,
      DistressOpen open, DistressBody body,
      {bool parts = true, bool freshPair = false}) {
    final contactHex = mycelium.identifierFrom(k.address);
    final held = k.pairRandom;
    if (held == null) {
      _log.warn('Distress call of ${contactHex.substring(0, 8)}: no pair '
          'secret held — no answer (§13.4.3)');
      return false;
    }
    // A new value of the same length as the one held (§4.3: 32 B).
    final sAB = freshPair ? SodiumFFI().randomBytes(held.length) : held;
    final card = mycelium.Card(
      channel: mycelium.cardChannel,
      letterKeyX25519: body.letterX25519Pk,
      fingerprint: k.address.identifier,
      neighbourAddress: body.holders.first,
      difficulty: body.difficulty,
      code: body.code,
      expiryUnixSeconds: (open.issueMinute + kDistressLifetimeMinutes) * 60,
    );
    requestPairSecret[card] = sAB;
    // D-161 (§4.3 "hands s_AB and the renewal parts back during a restore"):
    // the parts held go behind s_AB, so the recovering side forms our K_AB.
    if (parts && !freshPair) {
      requestParts[card] = p.pairPartsForDistress(k.address);
    }
    final counterpart = k.address
        .withKem(body.letterX25519Pk, body.letterMlKemPk, k.address.state);
    final j = SodiumFFI().sha256(
            Uint8List.fromList([...identity.userId, ...open.salt]))[0] %
        _distressBoxes;
    final pkInv = body.boxKeys[j];
    final result = Completer<mycelium.Contact>()..future.ignore();
    late final mycelium.Join joining;
    joining = p.node.join(card,
        forField: p.identity,
        introduction: _myceliumIntroduction(),
        lineBundle: counterpart,
        pkInv: pkInv,
        onRequest: (_) =>
            scheduleMicrotask(() => p.joinRemember(joining, pkInv: pkInv)),
        onPlaced: () =>
            scheduleMicrotask(() => p.joinRemember(joining, pkInv: pkInv)))
      ..onCompletion = (b) => unawaited(
          mycelium.MailboxInvitation(p).joinComplete(b, card, result));
    // P5: the answer (3) of the recovering device is the take-back (F-4 b);
    // after a restart it comes through `takeMyceliumJoinCompleted`.
    _distressAnsweredNote(contactHex, open.issueMinute);
    result.future.then((_) => _distressJoinDone(contactHex), onError: (_) {});
    final which = freshPair
        ? 'a NEW pair secret (keys later in its rotation chain held, §13.5.5)'
        : 'the pair secret held';
    _log.event('Distress call of ${contactHex.substring(0, 8)} answered — '
        'request (2) with $which under box value ${j + 1} of '
        '$_distressBoxes, holder ${body.holders.first} (§13.4.3)');
    return true;
  }
}
