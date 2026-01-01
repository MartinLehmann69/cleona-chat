/// Bob's side of first contact: he has invited and is waiting.
/// A separate file (line budget): over there [Join] — who APPROACHES; here
/// [Invitation] — who WAITS; shared only the wire format, no state.
/// `first_contact.dart` re-exports this file, this one [ContactRequest].
library;

export 'package:mycelium/first_contact_request.dart';

import 'dart:typed_data';

import 'package:mycelium/invitation.dart' as inv;
import 'package:mycelium/first_contact.dart';
import 'package:mycelium/first_contact_direct_copy.dart';
import 'package:mycelium/first_contact_pair.dart';
import 'package:mycelium/first_contact_plea.dart';
import 'package:mycelium/card.dart';
import 'package:mycelium/proof_of_work.dart';
import 'package:mycelium/pair.dart' show newPairRandom, dayValue, utcDay;
import 'package:mycelium/bundle.dart' show invitationPostBox;
import 'package:mycelium/envelope.dart';

/// Bob's side: he has invited and is waiting.
class Invitation {
  final PostBox me;
  final Uint8List code;
  final int expiryUnixSeconds;
  final Send send;
  final Report? report;

  /// Is asked before the contact comes about — where the GUI asks the user.
  /// [origin] is the network address from which the request arrived (for a
  /// request collected from a post box: the holder's). `null` means "later"
  /// (V4.2 §12.5): the request waits in the buffer ([waiting]), [onBuffered]
  /// reports it, and the decision is made with [decide]. `true`/`false`
  /// decide immediately (probes).
  final bool? Function(Address who, CardAddress origin) ask;

  /// The same question with the asker's introduction (name, greeting); if set, IT
  /// is asked — not a third argument to [ask], whose callers stand outside.
  final bool? Function(Address who, CardAddress origin, Introduction? self)?
      askWithIntroduction;

  /// What Bob writes about himself into the answer (3) — set at the decision
  /// (S394-11); without it the answer is still the bare decision byte.
  Introduction? introduction;

  /// How an ACCEPTANCE (3) goes out (ES-6 (a), S388): via ladder including
  /// post box; without specification directly to `origin`. `origin` is
  /// `null` for a request collected from a post box: the address it "came
  /// from" is the holder's and no evidence (proposal E).
  final void Function(Uint8List packet, CardAddress? origin, Address who)?
      acceptanceSend;

  /// A request is ACCEPTED — immediately or after [decide], no matter.
  /// The one place for the consequences (consume invitation, remember route
  /// — none for a collected request, `origin` is then `null`).
  final void Function(Address who, CardAddress? origin)? onAccepted;

  /// A request is NEWLY waiting for the decision (§12.5) — the question to
  /// the user. A repeated request from the same peer replaces
  /// the waiting one and is not reported again ([onRenewed]).
  final void Function(ContactRequest a)? onBuffered;

  /// A repeated request REPLACED the waiting one (§15.4): no question, but
  /// what waits has changed and must be saved (BF-S389-1).
  final void Function(ContactRequest a)? onRenewed;

  /// Kind, counter, revocation, expiry (`invitation.dart`) — until S388 a separate
  /// flag here (B2, B4). Without specification (probes): single-use with [code].
  final inv.Invitation? entry;
  late final inv.Invitation _entry = entry ??
      inv.Invitation.outSplit(
          code: code,
          kind: inv.Kind.singleUse,
          expiryUnixSeconds: expiryUnixSeconds,
          difficulty: difficulty,
          atMost: 1,
          accepted: 0,
          revoke: false);

  /// Already a contact with the same keys (§15.5)? Answer without a question and
  /// WITHOUT consumption (ES-11).
  final bool Function(Address who, CardAddress origin)? recontact;

  /// The waiting requests, oldest first (§15.4); revoked: none. They
  /// lie in the buffer of the [entry] — only there do they go to disk with the invitation
  /// (E-1). The constructor binds every loaded request to
  /// this invitation; an unbound one stands out here as a type error.
  List<ContactRequest> get waiting => _entry.revoke
      ? const []
      : List.unmodifiable(_entry.requests.all.cast<ContactRequest>());

  /// Leading zero bits the proof must have — the card's difficulty
  /// (default: [Card.difficultyDefault]).
  final int difficulty;

  /// Random values of valid requests within the span a request may be old
  /// (proposal E) — at most 1000, the oldest first out.
  final RetryStore _retryStore =
      RetryStore(span: ProofOfWork.windowsBack + 1);
  int _unsealAttempts = 0;
  Introduction? _requestIntroduction;

  bool _done = false;

  /// Whom this invitation has accepted — to assign a receipt (4).
  final List<Address> _accepted = [];

  /// What a request's direct copy changes after another copy came first (§15.5).
  final DirectCopy _direct = DirectCopy();

  bool get done => _done;

  /// All admissible acceptances are given out (single-use: one, open: `n`).
  bool get consumed => _entry.accepted >= _entry.atMost;

  bool get revoke => _entry.revoke;

  /// Does it still accept — not revoked, not consumed, grace period open?
  bool get accepts => _entry
      .acceptanceWindowOpenAt(DateTime.now().millisecondsSinceEpoch ~/ 1000);

  /// What the last request that came through said about its sender (`null`: none).
  Introduction? get requestIntroduction => _requestIntroduction;

  /// Unsealing attempts for requests — junk NEVER gets that far (`berichte/P13-*`).
  int get unsealAttempts => _unsealAttempts;

  Invitation({
    required this.me,
    required this.code,
    required this.expiryUnixSeconds,
    required this.send,
    required this.ask,
    this.askWithIntroduction,
    this.introduction,
    this.report,
    this.difficulty = Card.difficultyDefault,
    this.onAccepted,
    this.onBuffered,
    this.onRenewed,
    this.entry,
    this.recontact,
    this.acceptanceSend,
  }) {
    // E-1: loaded requests get THIS invitation — only then are
    // they answerable and the question to the user is there again (§12.5).
    _entry.requests.bind((a) => ContactRequest.buffered(this, a.who, a.origin,
        a.introduction, a.at, a.neighbour, a.answerCode, a.dayKeys, a.collected));
  }

  /// Whether the request (2) in [packet] goes to THIS invitation: header long
  /// enough and the proof of work bound to [code] (steps 1 and 3 from
  /// [_requestCame]). Changes nothing — not the retry store either,
  /// otherwise a foreign invitation would remember a random value that it never
  /// checked. NO unsealing happens here.
  ///
  /// Until S385 the first open invitation of any identity got every
  /// request and silently discarded the foreign one at step 3.
  bool fitsProofOfWork(Uint8List packet) {
    if (packet.isEmpty || packet[0] != PacketKind.request.code) return false;
    final h = requestHeaderRead(packet);
    return h != null &&
        ProofOfWork.windowAccepted(h.window, ProofOfWork.windowNow()) &&
        ProofOfWork.codeFind([code], h.randomValue, h.counter, difficulty,
                timeWindow: h.window) !=
            null;
  }

  /// Who receipts with [packet] — someone accepted by THIS invitation, or one
  /// whose receipt a doubling awaits (§15.5, also after a restart) — or
  /// `null`. Sealed to [me] and signed by such a sender; unseals as a probe
  /// for that and changes nothing. [receiptRead] adds the payload.
  Address? receiptFrom(Uint8List packet) => receiptRead(packet)?.who;
  ({Address who, Uint8List content})? receiptRead(Uint8List packet) {
    final waits = pairHook[me]?.crossingWaits;
    if ((_accepted.isEmpty && waits == null) || packet.isEmpty) return null;
    if (packet[0] != PacketKind.receipt.code) return null;
    try {
      final (content, sender) = Envelope.unseal(
          envelope: Uint8List.sublistView(packet, 1), recipient: me);
      return _accepted.any((a) => a.sameIdentity(sender)) || (waits?.call(sender) ?? false)
          ? (who: sender, content: content) : null;
    } on Object {
      return null;
    }
  }

  /// [collected]: the packet came out of a post box (proposal E) — [from] is
  /// the holder's address and never a way back.
  void receive(Uint8List packet, CardAddress from,
      {bool forwarded = false, bool collected = false}) {
    if (packet.isEmpty) throw FirstContactError('empty packet');
    switch (PacketKind.fromCode(packet[0])) {
      case PacketKind.bundlePlea:
        bundlePleaCame(packet, from, forwarded, me, send, report);
      case PacketKind.request:
        _requestCame(packet, from, collected);
      case PacketKind.receipt:
        _done = true; // proposal M: the edge "new contact"; §15.5 its mark
        final r = receiptRead(packet), h = pairHook[me];
        if (r != null) h?.crossingReceipt?.call(r.who, r.content);
        if (r != null) h?.onContactStands(r.who);
        if (r != null) receiptHeard[me]?.call(r.who); // §13.5.1 after a distress call
        report?.call('receipt arrived — contact established on both sides');
      default:
        throw FirstContactError('unexpected kind ${packet[0]}');
    }
  }

  void _requestCame(Uint8List packet, CardAddress from, bool collected) {
    // Steps 1–3 discard SILENTLY — no answer, no unsealing, on the same step
    // as a failed code check. 1: header long enough, its time window within
    // the retention of the post box (proposal E). 2: the proof matches the
    // code in THAT window — one hash, read not searched. 3: its random value
    // not seen before; checked AFTER the proof, so that junk without work
    // cannot flush the memory of the valid ones.
    final h = requestHeaderRead(packet);
    final now = ProofOfWork.windowNow();
    if (h == null || !ProofOfWork.windowAccepted(h.window, now)) return;
    if (ProofOfWork.codeFind([code], h.randomValue, h.counter, difficulty,
            timeWindow: h.window) ==
        null) {
      return;
    }
    if (!_retryStore.fresh(h.randomValue, now)) {
      // A repeat, never unsealed; its DIRECT copy still shows an address (S411).
      if (!collected) _direct.repeatCame(h.randomValue, from, send, report);
      return;
    }

    // Step 4: only now unseal — with the invitation's own keys (a request
    // from a `cleona:2:` line, R-b) while its record holds them, else with
    // the identity's (a request after the bundle (1)).
    _unsealAttempts++;
    final sealed = Uint8List.sublistView(packet, 1 + proofOfWorkHeaderLength);
    final t = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final kem = t > expiryUnixSeconds + inv.kGracePeriodSeconds ? null : _entry.kem;
    final (content, sender) = (kem == null
            ? null
            : _tryUnseal(sealed, invitationPostBox(me, kem))) ??
        firstContactUnseal(sealed, me); // signed or not: U-0 P7 (`first_contact_prekey.dart`)
    _direct.opened(h.randomValue, sender);

    // Expiry PLUS grace period, revocation, consumption (`inv.Invitation.check`).
    // Revoked/expired stay silent immediately (§15.3), consumed only after
    // the recontact.
    final state = _entry.check(code);
    if (state == inv.Rejection.revoke) {
      report?.call('rejected: invitation revoked');
      return;
    }
    if (state == inv.Rejection.expired) {
      report?.call('rejected: code expired (the grace period of '
          '${inv.kGracePeriodDays} days is over as well)');
      return;
    }
    if (content.length < code.length ||
        !bytesEqual(Uint8List.sublistView(content, 0, code.length), code)) {
      report?.call('rejected: wrong code');
      return;
    }
    // Behind the code stands the introduction — or nothing, then it is
    // a request without one, and that still applies. A field that is too long is
    // REJECTED, not truncated, and here at the recipient: the
    // sender's check is no limit, it is the other side.
    // Before [ask], so that the user never gets to see a greeting
    // that exceeds the promised length.
    // Proposal M: before it answer code and neighbour of the requester.
    final RequestExtra z;
    try {
      z = firstContactRequestRead(me, sender, content, code.length, dayOfWindow(h.window));
    } on IntroductionError catch (e) {
      report?.call('rejected: ${e.reason}');
      return;
    }
    final self = z.self;
    _requestIntroduction = self;
    // Recontact (§15.5, ES-11): answer without a question, BEFORE the consumed
    // check. If [recontact] asks along, ITS answer applies (§15.9).
    final a = ContactRequest.buffered(this, sender, from, self, DateTime.now(),
        z.neighbour, z.answerCode, z.dayKeys, collected);
    if (_entry.distress) givenNote(_entry, sender, z.pairSecret, z.parts); // §13.4.3, D-161
    final already = _accepted.any((x) => x.sameIdentity(sender));
    if (recontact?.call(sender, from) ?? already) {
      report?.call('Re-contact — answer again, unconsumed (ES-11)');
      if (!already) _accepted.add(sender);
      onAccepted?.call(sender, collected ? null : from);
      _answer(a, true);
      return;
    }
    if (state == inv.Rejection.consumed) {
      report?.call('rejected: code already used');
      return;
    }
    final yes = askWithIntroduction == null
        ? ask(sender, from)
        : askWithIntroduction!(sender, from, self);
    if (yes == null) {
      _buffer(a);
      return;
    }
    _decided(a, yes);
  }

  /// The ONE decision about a waiting request (§12.5, §15.5).
  /// `false` if [a] is not (any longer) waiting or the invitation is consumed
  /// ([a] then stays); after a revocation nothing (§15.3, B2).
  /// [recontact]: already a contact (§15.5) — no consumption (ES-11).
  bool decide(ContactRequest a,
      {required bool accept, bool recontact = false}) {
    if (!_entry.requests.leads(a) || _entry.revoke) return false;
    if (accept && !recontact && _entry.check(code) != null) {
      return false;
    }
    if (accept && _entry.distress && givenSecrets[_entry]?[givenKey(a.who)] == null) return false; // §13.4.3
    _entry.requests.drop(a);
    _decided(a, accept, count: !recontact);
    return true;
  }

  (Uint8List, Address)? _tryUnseal(Uint8List sealed, PostBox box) {
    try {
      return firstContactUnseal(sealed, box);
    } on EnvelopeBroken {
      return null;
    }
  }

  /// Takes [a] out of the buffer without an answer — the displacement from §15.4.
  bool drop(ContactRequest a) => _entry.requests.drop(a);

  void _buffer(ContactRequest a) {
    // Replacing, displacing and the cap of 20 lie in the buffer (§15.4).
    final fresh = _entry.requests.admit(a);
    report?.call('Request waits for the decision of the user');
    fresh ? onBuffered?.call(a) : onRenewed?.call(a);
  }

  void _decided(ContactRequest a, bool yes, {bool count = true}) {
    if (yes) {
      if (count) _entry.acceptedThroughUser();
      _accepted.add(a.who);
      onAccepted?.call(a.who, a.collected ? _direct.originOf(a.who) : a.origin);
    }
    _answer(a, yes);
  }

  /// The answer (3). A request collected from a post box is no evidence of
  /// an address (proposal E): nothing goes to [ContactRequest.origin] — the
  /// answer takes step 3 under the reply code through the neighbour the
  /// request names, and step 4 under the requester's day value.
  void _answer(ContactRequest a, bool yes) {
    final sender = a.who, from = a.collected ? _direct.originOf(sender) : a.origin;
    final h = pairHook[me];
    final Uint8List answer;
    if (!yes) {
      answer = withKind(PacketKind.answer, Envelope.seal(plaintext: Uint8List.fromList([0]), // S449 RC-3
          recipient: sender, sender: me, form: envelopeFormStage3(me, sender))); // requester may lack its stock
      report?.call('declined by the user');
      if (from != null) {
        send(answer, from);
        return;
      }
      // No contact, so no ladder: step 4 directly under its day value.
      final day = a.dayKeys[utcDay(DateTime.now())];
      if (day != null) {
        h?.boxSend?.call(answer, dayValue(day),
            [if (a.neighbour != null) a.neighbour!]);
      }
    } else {
      // On acceptance also the own introduction (NOT on a rejection); s_AB —
      // on recontact the remembered one with the renewal parts (proposal M,
      // D-161; none to a differing key bundle, §15.5); the own day keys from
      // the request's day on and the own fixed neighbours (proposal E, §9.2).
      final s = givenSecrets[_entry]?[givenKey(sender)] ?? h?.knownRandom(sender) ?? newPairRandom(); // §13.4.3
      h?.onPair(sender, s, a.neighbour, a.dayKeys);
      // A request without day keys (from before proposal E): from today on.
      final fromDay = a.dayKeys.keys.fold<int?>(
              null, (m, d) => m == null || d < m ? d : m) ??
          utcDay(DateTime.now());
      answer = withKind(
          PacketKind.answer,
          firstContactAnswerSeal( // U-0 P7: against the request's batch, with one (§15.5.1)
              plaintext: acceptanceContentBuild(s, dayKeysBuild(me, fromDay),
                  h?.namedNeighbours?.call() ?? const [], introduction, h?.heldParts?.call(sender)),
              recipient: sender,
              sender: me));
      report?.call('accepted — answer sent');
      final ladder = acceptanceSend;
      ladder == null
          ? (from == null ? null : send(answer, from))
          : ladder(answer, from, sender);
    }
    if (from == null) _direct.answeredWithout(sender, answer); // its direct copy
    if (a.neighbour != null && a.answerCode != null) {
      h?.underCodeSend(a.answerCode!, a.neighbour!, answer);
    }
  }
}
