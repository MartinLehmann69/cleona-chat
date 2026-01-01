import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/acknowledgement_mark.dart' show acknowledgementMark;
import 'package:mycelium/first_contact.dart' show Report;
import 'package:mycelium/card.dart';
import 'package:mycelium/envelope.dart';
import 'package:mycelium/envelope_prekey.dart' show EnvelopeForm;
import 'package:mycelium/envelope_key_signature.dart' show envelopeShipped;
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/message_plaintext.dart';
import 'package:mycelium/message_receipt.dart';
import 'package:mycelium/neighbour_list.dart' show PairPart;
import 'package:mycelium/prekey_rider.dart' show messagePrekeysOf, prekeyKeyFields;

export 'package:mycelium/message_plaintext.dart' show messagePlaintext;

/// A message via an existing contact — two packets.
///
/// ```
/// ALICE                                   BOB
///  (0x10) message     ---------------->   unseals, displays
///                     <----------------   (0x11) delivery receipt
///  tick at the sender
/// ```
///
/// This file knows no network. It gets a function for sending and
/// is fed with incoming packets.
///
/// ── IT CARRIES BYTES, IT DOES NOT INTERPRET THEM ───────────────────────────
/// The content is a [Uint8List] and nothing else (until S385 a [String], which broke the
/// application's protobuf frames). Text is encoded ABOVE, at exactly one place
/// (`MailboxOutbound.sendText`); the application brings its own typing.
///
/// ── THE SEALED PLAINTEXT ───────────────────────────────────────────────────
/// ```
/// message, pair notice:     identifier 8 ‖ fixed neighbours ‖ content
/// acknowledgement (0x11):   identifier 8 ‖ fixed neighbours
/// ```
/// "Fixed neighbours" is the list of `neighbour_list.dart` (count 0..3 +
/// addresses, ≤ 58 B; keyed and stamped only to a contact that reads it,
/// S407, F10): the
/// sender's fixed neighbours as its identity names them (D3) — a contact
/// learns them only here, so a change costs no packet (§9.2). BEHIND the
/// identifier (every kind keeps its first 8 bytes), IN FRONT of the content
/// (the application's bytes have no end marker a list could hang on).
enum DeliveryState {
  /// rests at the sender, not yet out
  resting,
  /// gone out, no receipt yet
  inTransit,
  /// the recipient has receipted
  delivered,
  /// given up — no route has carried
  failed,
}

const int kKindMessage = kinds.kMessage;
const int kKindReceipt = kinds.kDeliveryReceipt;

/// Identifier of a message: 8 bytes, drawn randomly by the sender.
const int kIdentifierLength = 8;

class MessageError implements Exception {
  final String reason;
  MessageError(this.reason);
  @override
  String toString() => 'NachrichtFehler: $reason';
}

/// An outgoing message as the sender sees it.
class Outbound {
  final Uint8List identifier;

  /// The payload, unchanged. See file header: this layer does not interpret
  /// it.
  final Uint8List content;
  final Address to;
  DeliveryState state;
  DateTime? acknowledgedAt;
  CardAddress? acknowledgedFrom; // where its receipt arrived; null: a post box (O-2)
  bool? acknowledgedWithheld; // the display mark of that receipt (§21.5.5); null: it carried none
  /// The envelope carried the sender's rotation chain (§4.5.4) — its
  /// receipt then tells the book the chain arrived (`anchor_book.dart`).
  bool carriedChain = false;

  Outbound({
    required this.identifier,
    required this.content,
    required this.to,
    this.state = DeliveryState.resting,
  });
}

/// How an ANSWER goes to the sender — the delivery receipt.
///
/// Separate from [Out] because it answers a different question. [Out] names only the packet
/// and an address suggestion; here the IDENTITY of the recipient stands in front, and
/// [origin] is only a suggestion for the first route.
///
/// [origin] is `null` if the packet was fetched from a post box: then the
/// sender address is the HOLDER's, who cannot unseal a receipt (measured
/// 14.09.2026, `berichte/S384-QUITTUNG-BRIEFKASTEN.md`).
typedef Back = void Function(Uint8List packet, Address to, CardAddress? origin);

/// The way out for an OWN message.
///
/// [destination] is the SUGGESTION for the first ladder step and may be `null` (§8.2: the post
/// box depends on the OWN neighbours, not on an address of the recipient; until S390 step 4
/// was unreachable without one — `berichte/S390-EVAL-NACHRICHT.md`, finding B-2).
typedef Out = void Function(Uint8List packet, CardAddress? destination);

/// A received message as the recipient sees it.
class Inbound {
  final Uint8List identifier;

  /// The payload, unchanged — byte by byte what the sender passed.
  final Uint8List content;
  final Address from;

  /// The RECEIVING identity — the one whose key opened the seal. A node carries
  /// several: it says which mailbox the inbound belongs to (S385, W1.c).
  final Address to;
  final DateTime at;
  /// `null` for a message. For a PAIR NOTICE (`kinds.isPairNotice`) the kind,
  /// [content] its payload — no display, no history entry (`mailbox_pair.dart`).
  final int? kind;
  final CardAddress? origin; // came DIRECTLY from there; null: forwarded or collected (§6.3)

  /// [tagged]: the envelope was the tagged form; then only with [keySigned] (a
  /// key signature that held) does a signature cover [from]'s keys (§4.4.3, D-161).
  final bool tagged, keySigned;

  /// Only with [keySigned]: that signature in a form another own device can
  /// check itself (`keyProofOf`, §14.2).
  final Uint8List? keyProof;

  /// The display mark its acknowledgement carries (§21.5.5; `true`: withheld,
  /// `null`: none) — [Messages.display] says it before [Messages.onInbound].
  bool? ackWithheld;

  Inbound({
    required this.identifier,
    required this.content,
    required this.from,
    required this.to,
    required this.at,
    this.kind, this.origin, this.tagged = false, this.keySigned = false, this.keyProof,
  });
}

/// The message path. Holds the open outbounds so that a receipt
/// can be assigned — there is no more state here.
class Messages {
  final PostBox me;
  final Out send;

  /// The way back for the delivery receipt. See [Back].
  final Back back;
  final Report? report;
  final Random _dice;

  /// Called when a message has arrived.
  final void Function(Inbound) onInbound;

  /// Called when an own message has been receipted.
  final void Function(Outbound)? onReceipt;

  /// The same for the mailbox of this identity: a day-key notice to a group
  /// pair counts as sent only with its receipt (§9.2, §8.2; S398 N-1a).
  void Function(Outbound)? onReceiptToMailbox;

  /// A receipt for no open outbound — after a restart the one the history still holds (§9.2,
  /// OP-30). [from] is the proven sender; the application decides, without it the receipt is
  /// discarded. `true`: it took this receipt as the FIRST for its message — only then is its list heard.
  /// [withheld]: its display mark.
  bool Function(Uint8List identifier, Address from, bool? withheld)? onReceiptUnknown;
  DisplayMark? display; // what an acknowledgement says of the display (§21.5.5, `message_receipt.dart`)

  /// `true`: this identity already took a message under [identifier] — this
  /// copy is a duplicate and its list is not heard (§9.2, owner 14.11.2026).
  bool Function(Uint8List identifier)? known;

  /// An acknowledgement under eight zero bytes from [from]: the answer to an
  /// own `0x23` (§8.1, `where_are_you_answer.dart`) — D-76 sends again.
  void Function(Address from)? onWhereAreYouAnswer;

  /// The fixed neighbours this identity names to [to] (D3, `host_codes.dart`)
  /// — sealed into every message and acknowledgement; [keys]: keyed (S407);
  /// [stamp]: the list stamp, only to a reader of it (§9.2, F10).
  ({List<CardAddress> list, bool keys, int? stamp}) Function(Address to)
      ownNeighbours = (_) => (list: const [], keys: false, stamp: null);

  /// A peer's fixed neighbours came in the FIRST copy of a message or
  /// acknowledgement, or in any copy with a list stamp — an unstamped
  /// duplicate's list is ignored (§9.2, owner 14.11.2026 "B", S423; step 2
  /// S440 E-3: the receiver's rule compares the stamp); [from] is the
  /// sender inside the seal; [keyed]: the list carried the S407 bit.
  /// An empty list is reported only with the bit or a stamp.
  void Function(Address from, List<CardAddress> neighbours, bool keyed, int? stamp)?
      onNeighbours;

  /// D-161 (§4.3, §9.2): [ownPart] names the own renewal part behind the list of a
  /// sealing to [to] under [identifier], or `null`; [onPart]: a peer's part came, [signed] its form.
  PairPart? Function(Address to, Uint8List identifier)? ownPart;
  void Function(Address from, PairPart part, bool signed)? onPart;

  /// Q1: the node keeps the way of a held-back copy ([onHeld], [origin] as
  /// fed) and sends its receipt that way ([heldBack]; `node_receipt.dart`).
  void Function(Uint8List identifier, CardAddress? origin)? onHeld;
  void Function(Uint8List identifier, void Function(CardAddress? origin) send)? heldBack;

  /// Q1 (§9.4, D-29): `true` holds the receipt of this copy back (asked
  /// before [onInbound]); the application sends it with [receiptSend].
  bool Function(Inbound)? receiptLater;

  /// `true`: the application still holds back the receipt of [identifier]
  /// ([receiptLater]) — a known copy, which cannot be opened again, is then
  /// not acknowledged "again" (§4.6 item 3, §9.4; `envelope_copy.dart`).
  bool Function(Uint8List identifier)? receiptHeld;

  /// `false`: this copy gets no receipt — one went for this message at this
  /// edge ([NodeReceipt.receiptWays], §9.2, S411).
  bool Function(Uint8List identifier, Address sender)? receiptDue;

  final Map<String, Outbound> _open = {};

  Messages({
    required this.me,
    required this.send,
    required this.back,
    required this.onInbound,
    this.onReceipt,
    this.report,
    Random? dice,
  }) : _dice = dice ?? Random.secure();

  /// Open outbounds — those whose receipt is still awaited.
  Iterable<Outbound> get open => _open.values;

  /// Sends [content] to [to]. [destination] is the suggestion for the first
  /// ladder step and may be `null` — see [Out].
  ///
  /// [content] goes out unchanged — arbitrary bytes, including ones that
  /// are not valid UTF-8.
  ///
  /// With [kind] (a kind from `kinds.isPairNotice`) it is
  /// a pair notice: [content] goes out under this kind. An [identifier] still
  /// open is sent AGAIN (§9.3), sealed anew, on the [Outbound] its caller holds.
  /// [once]: an ephemeral message stays open nowhere; a receipt finds none (§9.2).
  Outbound ship(Uint8List content, Address to, CardAddress? destination,
      {Uint8List? identifier, int? kind, bool once = false}) {
    if (kind != null && !kinds.isPairNotice(kind)) {
      throw MessageError('not a pair notification: $kind');
    }
    final k = identifier ?? identifierRoll(kIdentifierLength, _dice);
    final outbound = (_open[identifierKey(k)] ?? Outbound(identifier: k, content: content, to: to))
      ..carriedChain = me.carriesChainTo(to);
    final pk = messagePrekeysOf(me), batch = pk?.batchTo(to, outbound); // §4.6 rider
    final envelope = Envelope.seal(
      plaintext: _head(k, content, to, batch),
      recipient: to,
      sender: me, pairTag: !envelopeShipped(me, outbound), // §4.4.3; §16.2.5 signed
      keyFields: prekeyKeyFields(batch, kind == kinds.kDayKey ? content : null), // key signature
    );
    pk?.sealed(outbound); // which capsule rode along (§4.3)

    if (!once) _open[identifierKey(k)] = outbound;
    // §9.1 (V11, S403): `in transit` begins only once a way demonstrably
    // carried the packet or a post box took it — until then it rests.
    report?.call('message ${identifierShort(k)} on the ladder (${envelope.length} B)');
    // S451 OL-1 measurement (§14.3): names the message the "leaves" line of
    // `prekey_rider.dart` (just before) belongs to. Log only.
    if (batch != null) report?.call('message ${identifierShort(k)} carries an own batch (§14.3)');
    send(withKind(kind ?? kKindMessage, envelope), destination);
    return outbound;
  }

  /// Feeds in an incoming packet. [origin] is the address from which
  /// it came — `null` if it was fetched from a post box and the
  /// address thus belongs to the holder (see [Back]). [arrivedAt]: when it
  /// arrived on this device, if that was earlier than now — a parked cell
  /// (§4.5.4) keeps its arrival (§22.5.3, `mailbox_parked.dart`).
  void receive(Uint8List packet, CardAddress? origin, {DateTime? arrivedAt}) {
    if (packet.isEmpty) throw MessageError('empty packet');
    switch (packet[0]) {
      case kKindMessage:
        _messageCame(packet, origin, arrivedAt);
      case kKindReceipt:
        receiptCame(packet, origin); // `message_receipt.dart`
      case final s when kinds.isPairNotice(s):
        _messageCame(packet, origin, arrivedAt, kind: s);
      default:
        throw MessageError('unexpected kind ${packet[0]}');
    }
  }

  void _messageCame(Uint8List packet, CardAddress? origin, DateTime? arrivedAt,
      {int? kind}) {
    final env = Uint8List.sublistView(packet, 1);
    final o = Envelope.open(
        envelope: env, recipient: me, keyFields: (t) => messageKeyFields(t, kind));
    final sender = o.sender;
    final p = messagePlaintextRead(o.plaintext);
    final identifier = p.identifier, content = p.rest;
    if (p.part case final r?) onPart?.call(sender, r, !o.tagged); // before the receipt
    batchHeard(sender, p, o); // §4.6: before the receipt, which may already use it
    // Asked BEFORE [onInbound], which keeps the identifier as taken. A
    // stamped list counts from any copy (§9.2, F10): the stamp decides.
    if (p.stamp != null || !(known?.call(identifier) ?? false)) heard(sender, p);
    report?.call('Message ${identifierShort(identifier)} arrived');
    final inbound = Inbound(
      identifier: identifier,
      content: content,
      from: sender,
      to: me.address,
      at: arrivedAt ?? DateTime.now(),
      kind: kind,
      origin: origin,
      tagged: o.tagged,
      keySigned: o.keySigned,
      keyProof: o.keyProof,
    );
    final later = receiptLater?.call(inbound) ?? false;
    if (later) onHeld?.call(identifier, origin);
    inbound.ackWithheld = display?.says(inbound);
    try {
      onInbound(inbound);
    } catch (_) {
      messagePrekeysOf(me)?.dropped(env); // not handed over: the key stays (§4.6 item 3)
      rethrow;
    }
    final withheld = later ? null : inbound.ackWithheld; // held back: said when it goes
    messagePrekeysOf(me)?.stored(env, identifier, withheld); // §4.6 item 3: before the receipt
    // Twin sync from an own device carries no acknowledgement (§9.2, D-37).
    if (!later &&
        !sender.sameIdentity(me.address) &&
        (receiptDue?.call(identifier, sender) ?? true)) {
      receiptSend(identifier, sender, origin, null, withheld);
    }
  }

  /// The receipt (0x11) for [identifier] to [sender]; see [receiptLater]. [form]: `null` the ordinary one (§4.6);
  /// the answer to a `0x23` passes stage 3 (§4.6, §8.1, D-203: `where_are_you_answer.dart`).
  /// [withheld]: the display mark (§21.5.5) — never to a peer that has not shown it reads one (§9.2).
  void receiptSend(Uint8List identifier, Address sender,
      [CardAddress? origin, EnvelopeForm? form, bool? withheld]) {
    if (!(display?.readBy(sender) ?? false)) withheld = null;
    // The receipt is sealed: otherwise a third party could forge it
    // and fake a tick to the sender that does not exist.
    final pk = messagePrekeysOf(me), batch = pk?.batchTo(sender, null); // §4.6, §9.2
    final receipt = Envelope.seal(
      plaintext: _head(identifier, const [], sender, batch, withheld),
      recipient: sender,
      sender: me, pairTag: true, keyFields: batch, form: form,
    );
    pk?.sealed(null);
    // Via the LADDER to the sender's IDENTITY, not to `origin` — for collected
    // post `origin` is the holder, who cannot unseal it. A held-back one
    // takes the way its message came ([heldBack], §9.2).
    // §20.2: a message may go before it, and one per message waits. One of a
    // [form] of its own is read elsewhere, one with another display mark says
    // something else: none of them speaks for another.
    final p = receiptNoted(acknowledgementMark(withKind(kKindReceipt, receipt),
        answers: form != null
            ? null
            : '${[me.address.identifier, sender.identifier, identifier].map(identifierKey).join('|')}|$withheld'), display, identifier, sender, withheld);
    final held = heldBack;
    if (held == null) return back(p, sender, origin);
    held(identifier, (o) => back(p, sender, o ?? origin));
  }

  /// The open outbound under [identifier], or null; [openEnd] closes it — for
  /// the receipt path (`message_receipt.dart`).
  Outbound? openOf(Uint8List identifier) => _open[identifierKey(identifier)];
  void openEnd(Uint8List identifier) => _open.remove(identifierKey(identifier));

  /// identifier ‖ own fixed neighbours [‖ [batch]] ‖ [rest] — see the file header.
  Uint8List _head(Uint8List identifier, List<int> rest, Address to, [Uint8List? batch, bool? withheld]) {
    final n = ownNeighbours(to);
    return messagePlaintext(identifier, n.list, rest, keys: n.keys, stamp: n.stamp,
        batch: batch, part: ownPart?.call(to, identifier), withheld: withheld);
  }

  /// The list read by [messagePlaintextRead] goes to [onNeighbours] (only
  /// for the first copy or with a stamp, see there).
  void heard(Address sender, MessagePlaintext p) {
    if (p.neighbours.isNotEmpty || p.keyed || p.stamp != null) {
      onNeighbours?.call(sender, p.neighbours, p.keyed, p.stamp);
    }
  }

  /// No route has carried — the caller gives up.
  void giveUp(Uint8List identifier) {
    final a = _open.remove(identifierKey(identifier));
    if (a == null) return;
    a.state = DeliveryState.failed;
    report?.call('message ${identifierShort(identifier)} failed');
  }
}
