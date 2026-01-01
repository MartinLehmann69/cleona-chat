/// First contact — five packets, and each is complete in itself.
///
/// This file knows no network. It gets a function for sending and
/// is fed with incoming packets; how the bytes fly is the
/// business of wire.dart and split.dart. This makes the sequence checkable without
/// a network.
///
/// ```
/// ALICE                                   BOB
///  (0) bundle please   ---------------->  unsealed, 17/40/52 B, no identity
///      random value                       <---- (1) signed bundle + random value
///      checks signature, then identifier against the card's fingerprint
///  (2) request         ---------------->  proof header (visible) + sealed
///                                         code + introduction in the seal;
///                                         Bob checks proof BEFORE unsealing,
///                                         then code, GUI asks, Bob accepts
///                      <----------------  (3) answer, sealed:
///                                         decision byte + introduction
///  (4) receipt         ---------------->  sealed
/// ```
///
/// With a `cleona:2:` line (proposal E, `card_text.dart`) the bundle stands in
/// the line: (0) and (1) fall away, and the request goes out at once — also
/// into Bob's invitation post box while he is off (`node_join.dart`).
///
/// Packet (2) carries a visible proof of work before the envelope
/// (`first_contact_wire.dart`). Bob checks this header BEFORE he unseals —
/// without it every junk request costs him opening a hybrid envelope.
///
/// [Join] — Alice's side — stands here. Bob's side ([Invitation]) stands
/// in `first_contact_invitation.dart` and is re-exported from here;
/// the reasoning for the cut stands in its header.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/bundle.dart';
import 'package:mycelium/first_contact_pair.dart';
import 'package:mycelium/first_contact_plea.dart';
import 'package:mycelium/card.dart';
import 'package:mycelium/card_expiry.dart';
import 'package:mycelium/first_contact_wire.dart';
import 'package:mycelium/proof_of_work.dart';
import 'package:mycelium/pair.dart' show firstContactCode;
import 'package:mycelium/envelope.dart';
import 'package:mycelium/introduction.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/stores_durable.dart' show afterStoresDurable;

/// Re-exported: Bob's side ([Invitation]), the introduction, the
/// [ExpiryState] of [Join.cardsExpiry] and the request's wire codec — every
/// caller still imports only `package:mycelium/first_contact.dart`.
export 'package:mycelium/first_contact_invitation.dart';
export 'package:mycelium/introduction.dart';
export 'package:mycelium/card_expiry.dart';
export 'package:mycelium/first_contact_wire.dart';

/// The five packets of first contact.
enum PacketKind {
  bundlePlea(kinds.kBundlePlea),
  bundle(kinds.kBundle),
  request(kinds.kRequest),
  answer(kinds.kAnswer),
  receipt(kinds.kReceiptFirstContact);

  const PacketKind(this.code);
  final int code;

  static PacketKind? fromCode(int c) {
    for (final s in PacketKind.values) {
      if (s.code == c) return s;
    }
    return null;
  }
}

/// Where a packet goes. The delivery itself is done by the caller.
///
/// Applies to [Invitation] — the WAITING side. It always answers to the
/// address from which the request just came, and thus selects nothing.
typedef Send = void Function(Uint8List packet, CardAddress target);

/// How a packet of the JOIN goes out — **without [Join] choosing an
/// address** (since S390: a card carries addresses for several steps, §7.1,
/// §15.2; `node_join.dart` puts the packet on the ladder).
///
/// [proof] is the address from which the packet just answered came in —
/// EVIDENCE, beats every card address in the LAN role, and proves the peer
/// is ON (the post box, §8.2, then does not apply). `null`: there is none —
/// the first packet, or the answered one was passed on or collected.
typedef JoinSend = void Function(Uint8List packet, CardAddress? proof);

/// What the caller learns when something worth reporting happens.
typedef Report = void Function(String what);

class FirstContactError implements Exception {
  final String reason;
  FirstContactError(this.reason);
  @override
  String toString() => 'first contact failed: $reason';
}

/// Alice's side: she has scanned or pasted the card.
class Join {
  final PostBox me;
  final Card card;
  final JoinSend send;
  final Report? report;

  /// What Alice writes about herself into the request (2) — name and
  /// greeting; optional. Too long throws when building the [Introduction]
  /// and once more at the recipient, because only its check is a limit.
  final Introduction? introduction;

  final Uint8List _random;

  /// The one-time answer code of this join (proposal M): sealed in the
  /// request, registered with the own fixed neighbour (part M2).
  final Uint8List answerCode;
  Uint8List? _pairRandom;
  Address? _counterpart;
  int? _window;
  RequestProof? _proven; Future<RequestProof>? _proving; // proof of (2) off the event loop ([joinStartProven], S427)
  Map<int, Uint8List> _counterpartDayKeys = const {};
  List<CardAddress> _counterpartNeighbours = const [];
  CardAddress? _proof;
  Introduction? _counterpartIntroduction;
  bool _done = false;
  bool _declined = false;

  /// Does the contact stand on my side?
  bool get done => _done;

  /// Has the other side explicitly declined (answer with `0x00`)?
  bool get declined => _declined;

  /// Fires when the answer (3) is there — accepted ([done]) or
  /// declined ([declined]). The decision can fall hours after the request
  /// (§12.5): whoever waits for the join hooks in HERE, not
  /// on a deadline.
  void Function(Join b)? onCompletion;

  /// Bob's complete address — known only after packet (1).
  Address? get counterpart => _counterpart;

  /// The network address from which a packet of THIS join last came —
  /// the only EVIDENCE about the route to the peer (§6.2); `null` if none
  /// came or the last was passed on or collected. The caller keeps it with
  /// the new contact as a proven route.
  CardAddress? get provenRoute => _proof;

  /// What Bob wrote about himself into the answer (3). Null as long as
  /// no answer is there or Bob sent nothing along.
  Introduction? get counterpartIntroduction => _counterpartIntroduction;

  /// `s_AB` from the acceptance (proposal M) — set only with [done].
  Uint8List? get pairRandom => _pairRandom;

  /// The issuer's day keys and fixed neighbours from the acceptance
  /// (proposal E) — set only with [done]; the caller keeps them with the
  /// contact.
  Map<int, Uint8List> get counterpartDayKeys => _counterpartDayKeys;
  List<CardAddress> get counterpartNeighbours => _counterpartNeighbours;

  /// When the request (2) went out: its time window (proposal E) — the
  /// caller keeps it as the moment its own day keys were handed over.
  int? get requestWindow => _window;

  /// The bundle from a `cleona:2:` line, checked against the card in the
  /// constructor; `null` for a card alone.
  final Address? lineBundle;

  /// What the clock says about the scanned card — information, not a
  /// decision. This class does NOT reject an expired card:
  /// the grace period lies with the issuer (`invitation.dart`
  /// `kGracePeriodDays`), and only it knows whether it still listens. The caller
  /// can warn, ask or abort with this information.
  ExpiryState get cardsExpiry =>
      card.expiryStateAt(DateTime.now().millisecondsSinceEpoch ~/ 1000);

  /// [lineBundle]: the address a `cleona:2:` line carries (`bundle.dart`
  /// `lineBundleAddress`). It must match the card's fingerprint — the same
  /// check as for the bundle (1); otherwise [FirstContactError].
  /// [answerCode]: only for a join restored from disk ([resume]).
  Join({
    required this.me,
    required this.card,
    required this.send,
    this.report,
    this.introduction,
    this.lineBundle,
    Uint8List? answerCode,
    Random? random,
  })  : _random = _randomBytes(16, random),
        answerCode = answerCode ?? _randomBytes(16, random) {
    final l = lineBundle;
    if (l != null && !card.matchesIdentifier(l.identifier)) {
      throw FirstContactError(
          'Bundle of the line does not match the fingerprint of the card');
    }
  }

  /// A join restored after a restart (proposal E): its request (2) went out
  /// in [window] to [counterpart]; it now waits only for the answer (3).
  /// Sends nothing. [counterpart] must match the card like any bundle.
  void resume(Address counterpart, int window) {
    if (!card.matchesIdentifier(counterpart.identifier)) {
      throw FirstContactError('restored join: address does not match the card');
    }
    _counterpart = counterpart;
    _window = window;
  }

  /// Whether [packet] is the bundle (1) for THIS join — recognised by the 16
  /// random bytes that only this join has drawn. Changes nothing.
  ///
  /// A node with several identities possibly runs several
  /// joins at once; until S385 the FIRST unfinished one got every bundle,
  /// threw at the random value, and the second one's bundle was lost.
  bool expectedBundle(Uint8List packet) =>
      !_done &&
      _counterpart == null &&
      packet.length >= 1 + 16 + kBundleMinLength &&
      packet[0] == PacketKind.bundle.code &&
      bytesEqual(Uint8List.sublistView(packet, 1, 17), _random);

  /// Whether [packet] is the answer (3) to THIS join: sealed to [me]
  /// and signed by the counterpart from the bundle. Unseals
  /// once as a probe for that and changes nothing — the answer names neither
  /// code nor random value, the seal is the only feature.
  bool answerFits(Uint8List packet) {
    final g = _counterpart;
    if (_done || g == null || packet.isEmpty) return false;
    if (packet[0] != PacketKind.answer.code) return false;
    try {
      final (_, sender) = Envelope.unseal(
          envelope: Uint8List.sublistView(packet, 1), recipient: me);
      return sender.sameIdentity(g);
    } on Object {
      return false;
    }
  }

  /// Packet (0): request bundle. Contains NO identity. With a line the
  /// bundle is already here: straight to the request (2) (proposal E).
  void start([RequestProof? proven, Future<RequestProof>? proving]) {
    _proven = proven;
    _proving = proving;
    if (lineBundle case final l?) {
      _counterpart = l;
      report?.call('Bundle from the line — it is the right one');
      _request();
      return;
    }
    final neighbour = pairHook[me]?.ownNeighbour();
    final p = BytesBuilder()
      ..addByte(PacketKind.bundlePlea.code)
      ..add(_random);
    // §15.5 "The way back for the bundle": the reply code is registered
    // with the own fixed neighbour before this goes out (`node_join.dart`).
    bundlePleaWayBackWrite(p, answerCode, neighbour);
    report?.call('bundle requested${neighbour == null ? "" : " (way back via the own fixed neighbour)"}');
    send(p.toBytes(), null);
  }

  /// Feeds in an incoming packet. [origin] is the address from which
  /// it came — and only if it belongs to the PEER:
  /// for a passed-on (§8.1) or collected (§8.2) packet it belongs
  /// to the third party, and the caller then passes `null`.
  void receive(Uint8List packet, [CardAddress? origin]) {
    if (packet.isEmpty) throw FirstContactError('empty packet');
    final kind = PacketKind.fromCode(packet[0]);
    switch (kind) {
      case PacketKind.bundle:
        _bundleCame(packet, origin);
      case PacketKind.answer:
        _answerCame(packet, origin);
      default:
        throw FirstContactError('unexpected kind ${packet[0]}');
    }
  }

  void _bundleCame(Uint8List packet, CardAddress? origin) {
    if (packet.length < 1 + 16 + kBundleMinLength) {
      throw FirstContactError('bundle has ${packet.length} B, '
          'expected at least ${1 + 16 + kBundleMinLength}');
    }
    final randomBack = Uint8List.sublistView(packet, 1, 17);
    if (!bytesEqual(randomBack, _random)) {
      throw FirstContactError('Random value does not match — foreign answer');
    }
    // FIRST the signature (over THIS random value), THEN the identifier. The
    // identifier binds only the signing part; without a signature
    // a foreign KEM part could be slipped in (`bundle.dart`).
    final Address bob;
    try {
      bob = bundleCheck(_random, Uint8List.sublistView(packet, 17));
    } on EnvelopeBroken catch (e) {
      throw FirstContactError('Bundle without a carrying signature: ${e.reason}');
    }
    if (!card.matchesIdentifier(bob.identifier)) {
      throw FirstContactError(
          'Bundle does not match the fingerprint of the card');
    }
    _counterpart = bob;
    // Only NOW is the sender address evidence: the bundle carries
    // a signature over [_random] and matches the card's fingerprint.
    // Before, it would be the claim of an arbitrary sender.
    _proof = origin;
    report?.call('Bundle checked — it is the right one');
    _request();
  }

  /// Packet (2): proof of work for Bob's code with the difficulty from his
  /// card (Bob checks it BEFORE he unseals), then sealed: code, answer code
  /// and own fixed neighbour (proposal M), own day keys (proposal E), the
  /// introduction — without it Bob would decide without knowing who asks.
  void _request() {
    final p = _proving; _proving = null; // still computing: (2) waits for it, the plea (0) did not (S427 V-3)
    if (p != null) return p.then((v) => _proven = v, onError: (Object _) => null).whenComplete(_request).ignore();
    report?.call('computing the proof of work…');
    final w = _window = _proven?.window ?? ProofOfWork.windowNow();
    final request = requestBuild(
        card: card,
        me: me,
        counterpart: _counterpart!,
        answerCode: answerCode,
        neighbour: pairHook[me]?.ownNeighbour(),
        introduction: introduction,
        window: w, proof: _proven);
    report?.call('request sent (${request.length} B)');
    send(request, _proof);
    _underCode(request);
  }

  /// Proposal M: also under the first-contact code to the card's neighbour (behind NAT, part M2).
  void _underCode(Uint8List packet) {
    final n = card.neighbourAddress;
    if (n != null) pairHook[me]?.underCodeSend(firstContactCode(card.code), n, packet, firstContact: true);
  }

  void _answerCame(Uint8List packet, CardAddress? origin) {
    final (content, sender) = firstContactUnseal(Uint8List.sublistView(packet, 1), me);
    if (_counterpart == null || !sender.sameIdentity(_counterpart!)) {
      throw FirstContactError('Answer comes from someone else');
    }
    // The signed answer is the best source for Bob's address — if
    // he rotated between bundle and answer, the newer one applies.
    if (Address.adopt(_counterpart!, sender)) _counterpart = sender;
    // Seal checked, sender is the peer: the address the answer came from is
    // evidence (§6.2) and replaces the bundle's (Bob may have moved).
    if (origin != null) _proof = origin;
    if (content.isEmpty || content[0] != 1) {
      report?.call('declined');
      _declined = true;
      onCompletion?.call(this);
      return;
    }
    // Behind the decision byte stands Bob's introduction — the same
    // fields and the same limits as in the request. A field that is too long
    // throws and does NOT let the contact come about: the limit applies
    // even when the other side is the inviting one.
    // Proposal M: without s_AB it is no acceptance — throws, no contact.
    // U-0 P7: a batch in it is taken, an own key it was sealed against goes.
    final acceptance = firstContactAcceptanceRead(
        me, Uint8List.sublistView(packet, 1), sender, content, dayOfWindow(_window!));
    _counterpartIntroduction = acceptance.self;
    _pairRandom = acceptance.sAB;
    acceptanceParts[this] = acceptance.parts; // D-161: a re-contact's parts
    _counterpartDayKeys = acceptance.dayKeys;
    _counterpartNeighbours = acceptance.neighbours;
    _done = true;
    final receipt = Envelope.seal(
      plaintext: receiptContentBuild(pairHook[me]?.crossingMark?.call(_counterpart!, acceptance.sAB)), // §15.5
      recipient: _counterpart!,
      sender: me,
      form: envelopeFormStage3(me, _counterpart!), // S449 RC-3: the issuer may have dropped its stock
    );
    report?.call('contact established');
    // S468 ST-1: leaves once what [onCompletion] stores is on disk (`stores_durable.dart`).
    afterStoresDurable(withKind(PacketKind.receipt, receipt), (q) { send(q, _proof); _underCode(q); }, report);
    onCompletion?.call(this);
  }
}

/// Puts the kind byte in front of a finished payload. Needed by both sides,
/// therefore not private.
Uint8List withKind(PacketKind s, Uint8List rest) {
  final b = Uint8List(1 + rest.length);
  b[0] = s.code;
  b.setRange(1, b.length, rest);
  return b;
}

Uint8List _randomBytes(int n, Random? r) {
  final q = r ?? Random.secure();
  return Uint8List.fromList([for (var i = 0; i < n; i++) q.nextInt(256)]);
}
