import 'dart:typed_data';

import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/envelope_key_signature.dart'
    show envelopeStateArrived, keyProofAddress;
import 'package:mycelium/message.dart' show Inbound, Outbound;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_envelope_tag.dart' show MailboxEnvelopeTag;
import 'package:mycelium/mailbox_pair.dart' show MailboxPair;
import 'package:mycelium/mailbox_pair_renewal.dart' show MailboxPairRenewal;
import 'package:mycelium/mailbox_group_pair.dart' show MailboxGroupPair;
import 'package:mycelium/day_key_notice.dart' show DayKeyNotice;
import 'package:mycelium/node_first_contact_box.dart' show NodeFirstContactBox;
import 'package:mycelium/placed_again_direct.dart' show PlacedAgainDirect;

/// The inbound of the mailbox: what arrives for THIS identity, and what
/// of it goes upwards.
///
/// A separate file for the same reason as `mailbox_outbound.dart` and
/// `mailbox_amendment.dart` — the line budget of `mailbox.dart` knows
/// no exception. Until S390 the inbound was the only one of the four sides
/// (inbound, outbound, amendment, group) still in the core file; the check
/// against the second copy pushed it over the limit, and the
/// limit was right.
///
/// ── THE SECOND COPY AND ITS RECEIPT ────────────────────────────────
///
/// The two halves are DIFFERENT, and whoever lumps them together builds in
/// a new error:
///
///  * **Upwards exactly once.** §7.1 starts all applicable steps
///    simultaneously — the same message arrives several times in normal operation
///    (directly, via a neighbour, from the post box). Measured on
///    16.09.2026 before this change: the same packet fed in three times
///    yielded 3 inbounds, 3 history entries, 3 receipts.
///  * **Every copy is receipted.** §9.2 says "exactly one packet" about
///    the FORM of the receipt, not about an upper bound in time;
///    the same table lists "duplicate acknowledgement | ignored" on the
///    SENDER SIDE. If the receipt of the first copy gets lost, the
///    second copy is the second chance — whoever suppresses it here too leaves the
///    sender standing in `in transit` although it was delivered.
///
/// This falls apart because `message.dart` sends the receipt AFTER the
/// callback `onInbound` (`_messageCame`): a `return` here
/// does not reach it. This order is thus a precondition
/// of this file, not a coincidence — `smoke_double_inbound.dart` counts both
/// numbers.
///
/// ── WHERE THE MEMORY COMES FROM ───────────────────────────────────────
///
/// From the identity's received memory and from nowhere else
/// ([HistoryStore.incomingKnown]): every delivery the layer below
/// accepts is checked against it, and every sender that is kept gets its
/// identifier put into it ([HistoryStore.incomingKeep]). The memory is
/// the IDENTITY's, not a peer's (§20.2, owner decision 02.10.2026, V-1 =
/// B, V-3 = a): no per-peer record, no arrival time (V-4), no cap and no
/// deadline — its span is the statement "as long as the identity
/// exists", not a number. The application serves it from the
/// `received_ids` table of the message store (schema 4), so it survives
/// the restart; a lab tool gets [HistoryStoreMemory].
///
/// THE IDENTIFIER, NOT THE CONTENT (S401): of a received delivery only
/// the identifier is kept — the content goes upwards, into the
/// application's message store, and has no second place here (V4.2
/// §21.4.2; `history.dart`, "WHAT AN ENTRY KEEPS").
///
/// **Two named limits, both changed by the same decision:**
///
///  1. The user deletes a CONTACT: its records leave the store with it
///     (`MailboxForget.forget` names entries, `mailbox.dart` ends the
///     history), but the identifiers it once delivered STAY in the
///     identity's memory (V-3 = a) — a late copy from a post box is
///     still refused, still acknowledged. Until S403 the memory fell
///     with the contact's history and the copy went up a second time
///     (`mycelium/test/smoke_received_ids.dart`, statement 2).
///  2. An UNKNOWN sender is not admitted by its packets alone (§12.5:
///     mycelium makes nobody a contact): its copies ALL go upwards until
///     the application has decided and called [MailboxInbound.inboundMark];
///     from then on the check applies to it too. The check itself runs
///     for every sender — checking is not keeping, and creating a
///     storage a stranger could fill is the other thing §15.7 forbids:
///     nothing of an undecided sender is ever KEPT here.
extension MailboxInbound on Mailbox {
  /// An inbound with `to` = this identity.
  ///
  /// A KNOWN sender: address via the adoption rule, identifier into the
  /// identity's received memory. An UNKNOWN one does NOT become a
  /// contact here (§12.5, product rule 15.09.2026: mycelium makes
  /// nobody a contact) and is not kept either — the inbound only goes
  /// upwards, and there the decision is made: if the application keeps
  /// it as a contact, it marks it with [inboundMark], otherwise it
  /// discards it (§15.7). Until S388 every proven sender made itself a
  /// contact here (S388-BAU-NAHT B-2).
  ///
  /// SECOND COPY (S390, B2-3 variant A; §20.2): §7.1 starts all steps
  /// SIMULTANEOUSLY, the same message therefore arrives several times in
  /// normal operation. It goes upwards EXACTLY ONCE — checked against
  /// the identity's received memory, which survives the restart and the
  /// end of a contact; there is no second storage with its own deadline
  /// for this. The check stands BEFORE the branches on the sender: it
  /// applies to EVERY delivery, the deleted contact's late copy just as
  /// much as the stranger's — being checked costs a stranger nothing,
  /// nothing is kept for it. EVERY copy is RECEIPTED: `message.dart`
  /// does that AFTER this callback, and §9.2 means by "exactly one
  /// packet" the FORM of the receipt, not an upper bound over time — if
  /// the first gets lost, the second copy is the second chance.
  void inboundAccept(Inbound e) {
    if (e.kind != null) return pairNoticeAccept(e);
    if (histories.store.incomingKnown(e.identifier)) return;
    if (contactOrNull(identifierFrom(e.from)) != null) {
      inboundMark(e);
    } else if (groupPairOrNull(identifierFrom(e.from)) != null) {
      // A group pair (§4.3) has a history but never becomes a contact: what
      // it may carry into the application is decided there (§15.7).
      if (!groupPairInbound(e)) return;
    }
    onMessage?.call(e);
  }

  /// Remembers the sender of [e] and puts the identifier of its delivery
  /// into the identity's received memory — for a known contact, or if it
  /// has been DECIDED above that the sender is a contact. The IDENTIFIER
  /// only, no content and no time (file header): the content is the
  /// application's, the time is not stored at all (V-2 = b, V-4).
  ///
  /// LAST SEEN (§6.3, S407 P11): a delivery that came DIRECTLY sets the
  /// contact's `lastSeen` to [Inbound.origin] — "from the most recent received
  /// packet". One forwarded or collected carries no origin (its address is the
  /// forwarder's or holder's) and leaves it. A second copy never gets here
  /// ([inboundAccept] returns first): a replayed packet from a stranger's
  /// address cannot move the route.
  ///
  /// THE TAG PROVES THE MESSAGE, NEVER A KEY (V4.2 §4.4.3, §4.5.4, D-161): a
  /// TAGGED delivery leaves the held address as it is — its KEM part and
  /// `state` are covered by no signature, and whoever holds `K_AB` could name
  /// keys of its own (RCA S447 N-2). What a tagged envelope may still change
  /// has already happened or happens by name: a chain from a peer without the
  /// bit, adopted when the envelope opened (`anchor_book.dart`, exception b),
  /// and a routine rotation the application vouches for ([keyChangeVouched],
  /// exception a). A tagged delivery with a key signature that held
  /// ([Inbound.keySigned], G-B) is covered: its address goes to the adoption rule.
  void inboundMark(Inbound e) {
    final o = e.origin;
    final held = e.tagged && !e.keySigned
        ? contactOrNull(identifierFrom(e.from))?.address
        : null;
    contactRemember(held ?? e.from, ip: o?.address, port: o?.port);
    histories.store.incomingKeep(e.identifier);
  }

  /// Whether [identifier] (hex; a contact or a group pair) has shown the bit
  /// for signed key changes in a signed capability notice (§16.2.5).
  bool keyChangesSigned(String identifier) =>
      keyChangesSignedBy.contains(identifier);

  /// [identifier] showed the bit for signed key changes in a SIGNED
  /// capability notice (§16.2.5) — the application's word, after it read the
  /// notice of a delivery with [Inbound.tagged] false — or the recovery
  /// bundle's word: a renewal part held for [identifier] proves the bit (§4.3,
  /// `pairRenewalRestore`). Never cleared: from now
  /// on the exceptions of §4.5.4 "Within 4.2" no longer apply to it.
  void keyChangesSignedShown(String identifier) {
    if (!keyChangesSignedBy.add(identifier)) return;
    memorySave();
    report?.call('${identifier.substring(0, 8)} signs its key changes '
        '(§16.2.5) — keys only under a signature from now on');
    pairBitShown(identifier); // §4.3 "Within 4.2": a waiting own part takes effect
    dayKeysSignedAgain(identifier); // D-161: a notice under the tag alone was passed over
  }

  /// A tagged delivery without a key signature that held, from a sender that
  /// has shown the bit: the keys it carries are passed over (§4.4.3). A peer
  /// without the bit keeps the exceptions of §4.5.4 "Within 4.2".
  bool keysPassedOver(Inbound e) =>
      e.tagged && !e.keySigned && keyChangesSigned(identifierFrom(e.from));

  /// §4.5.4 "Within 4.2", exception (a): the application checked that the
  /// routine-rotation notice of a tagged delivery verifies under the Ed25519
  /// key it holds for the contact and names [x25519Pk] and [mlKemPk] (4.2.8
  /// and 4.2.9 sign that body with Ed25519 alone). [from] is that delivery's
  /// sender address; it is taken only from a contact that has NOT shown the
  /// bit, with the held signing part and exactly that KEM part — then by the
  /// adoption rule ([Address.adoptStored]). `true` if the address changed.
  bool keyChangeVouched(Address from, Uint8List x25519Pk, Uint8List mlKemPk) {
    final id = identifierFrom(from);
    final k = contactOrNull(id);
    if (k == null ||
        keyChangesSigned(id) ||
        !k.address.sameKeys(from) ||
        !_same(from.x25519Pk, x25519Pk) ||
        !_same(from.mlKemPk, mlKemPk)) {
      return false;
    }
    return contactRemember(from);
  }

  /// A KEM part of the contact [id] another own device passed on with the key
  /// signature that came with it ([Inbound.keyProof], §14.2): this device
  /// checks both signatures itself, against the signing keys it holds
  /// (§4.4.3), and takes the address by the adoption rule — never an older
  /// `state`. `null`: they do not hold; otherwise whether the address changed.
  bool? keyProofTake(
      String id, Uint8List x25519Pk, Uint8List mlKemPk, Uint8List proof) {
    final held = contactOrNull(id)?.address;
    if (held == null) return null;
    final fresh = keyProofAddress(held, x25519Pk, mlKemPk,
        identity.postBox.address.identifier, proof);
    return fresh == null ? null : contactRemember(fresh);
  }

  /// A receipt of THIS identity (`Messages.onReceiptToMailbox`; only for an
  /// open sending — a duplicate is ignored before, §9.2). For a contact it
  /// is the record's second edge (§6.3 "and on every acknowledgement"):
  /// `lastSuccess` becomes the time of the receipt, and a receipt that came
  /// DIRECTLY ([Outbound.acknowledgedFrom]) also sets `lastSeen`. Then the
  /// day-key count of contacts and group pairs (`day_key_notice.dart`), and
  /// the own KEM generation the peer now holds (§4.5.4, key signature G-B).
  ///
  /// The application first ([onAcknowledged]): the history closes the entry
  /// after it, so an end of the process in between sends the message again
  /// and its acknowledgement comes again — nothing shown is lost.
  void receiptArrived(Outbound out) {
    _applications[this]?.acknowledged?.call(out);
    envelopeStateArrived(identity.postBox, out, out.to);
    keyStateKeep(out.to); // kept across a start (G-B point 2)
    pairReceiptArrived(out); // §4.3: an envelope with the own part is acknowledged
    node.answerSettled(out.to); // §8.2: its join has ended
    final k = contactOrNull(identifierFrom(out.to));
    if (k != null) {
      final o = out.acknowledgedFrom;
      // D-66: `lastSuccess` alone is held in memory and written with the
      // next save due anyway or at the orderly stop ([Mailbox.memorySave]);
      // a moved `lastSeen` is written now, as from a message.
      final moved = o != null && !(k.lastSeen?.equal(o) ?? false);
      contactRemember(k.address,
          ip: o?.address,
          port: o?.port,
          lastSuccess: out.acknowledgedAt ?? DateTime.now(),
          save: moved);
    }
    dayKeyNoticeAcked(out);
    // §9.3, S470 F-9 a: came it directly, what is placed for the same
    // recipient goes once more on steps 1 and 3 (`placed_again_direct.dart`).
    placedAgainOnDirectReceipt(out);
  }

  /// The application learns that a sending of this run was acknowledged and
  /// what its acknowledgement says of the display
  /// ([Outbound.acknowledgedWithheld], §21.5.5). It must not throw. `null`
  /// takes it away.
  set onAcknowledged(void Function(Outbound)? sink) =>
      (_applications[this] ??= _Application()).acknowledged = sink;

  /// How the application names the message in a content — asked when the copy
  /// kept for sending again is dropped (`History.copyDrop`), because an
  /// acknowledgement may still come after that (§9.2, §9.3).
  set contentName(Uint8List? Function(Uint8List content)? name) =>
      (_applications[this] ??= _Application()).name = name;

  /// [contentName] of [content]; `null` where the application gives none.
  Uint8List? nameOfContent(Uint8List content) =>
      _applications[this]?.name?.call(content);
}

/// What the application set on a mailbox, in this run.
class _Application {
  void Function(Outbound)? acknowledged;
  Uint8List? Function(Uint8List content)? name;
}

final Expando<_Application> _applications = Expando('mailboxApplication');

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}
