/// A group pair becomes a contact (V4.2 §9.3 "A placed message that is not
/// collected", §15.5, §4.3; D-221, owner S477 E-9): what is not acknowledged
/// — placed messages included — is sealed anew and sent again, ONCE.
///
/// Why: a contact's envelopes are checked under the contact's own `s_AB`
/// alone (`mailbox_envelope_tag.dart`). What was sealed under a group's seed
/// and is collected after the recipient took the sender as a contact does not
/// open any more, and nobody says so.
///
/// ── WHEN ────────────────────────────────────────────────────────────────
///
/// On each side once the OTHER side holds the contact's `s_AB`. What shows it:
///
///  * the requesting side: the answer (3) that brought the value
///    (`mailbox_invitation.dart`, `joinComplete`);
///  * the accepting side: the receipt (4) (`mailbox_pair.dart`);
///  * either side, and another own device that learned of the contact over
///    the own line (§14.7 Type 0): the first envelope from the other side
///    whose tag holds under that value — also where the receipt was lost.
///
/// After simultaneous mutual requests (§15.5) none of them counts before the
/// value the pair keeps is fixed ([MailboxCrossing.crossingSettled]).
///
/// ── ONCE, AND WITHOUT A STORE OF ITS OWN ────────────────────────────────
///
/// In the running process a note says that the sending is due; the first of
/// the events above takes it. After a restart the histories say it: a
/// placing OLDER than the contact is one of the group pair. The sending
/// undoes that placing, and the new one is younger than the contact — so a
/// second receipt, or a re-contact months later, finds nothing due. For this
/// a sending sealed before the contact and placed after it is remembered with
/// the moment it was sealed ([pairPlacedAt]).
///
/// Events only: no clock, and nothing where everything is acknowledged.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/history.dart' show kPlacedCopyKept;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_crossing.dart' show MailboxCrossing;
import 'package:mycelium/mailbox_ended.dart' show MailboxEnded;
import 'package:mycelium/mailbox_group_pair.dart' show MailboxGroupPair;
import 'package:mycelium/mailbox_outbound.dart' show MailboxOutbound;
import 'package:mycelium/mailbox_pair_renewal.dart' show MailboxPairRenewal;

/// Per mailbox: the group pairs (identifier, hex) that became contacts in
/// this process and whose open messages have not gone again yet.
final Expando<Set<String>> _due = Expando('pairs that became contacts');

/// Per mailbox: the contacts (identifier, hex) for which it went in this
/// process, with their [Contact.since]. The histories compare two moments of
/// the wall clock; set back behind `since`, it would make what was just placed
/// look older than the contact, and every tagged envelope would send it again.
final Expando<Map<String, DateTime>> _went = Expando('pair contacts sent to');

extension MailboxPairContact on Mailbox {
  /// BEFORE the contact [who] is stored with its `s_AB`: a group pair becomes
  /// a contact now. [held]: the other side holds the value already (the
  /// answer (3) brought it) — then the placings go here, before the contact
  /// is stored, as at every change of keys ([MailboxOutbound.placingsGo]).
  void pairBecomesContact(Address who, {bool held = false}) {
    final id = identifierFrom(who);
    final becomes = groupPairOrNull(id) != null &&
        contactOrNull(id)?.pairRandom == null;
    if (becomes) (_due[this] ??= {}).add(id);
    if (held && crossingSettled(who) && (becomes || pairContactDue(who))) {
      placingsGo(only: who);
    }
  }

  /// Whether open messages to the contact [who] still wait to go again
  /// because it was a group pair when they were sealed. `false` for every
  /// contact that never was one.
  bool pairContactDue(Address who) {
    final id = identifierFrom(who);
    final k = contactOrNull(id);
    if (k?.pairRandom == null) return false;
    if (_due[this]?.contains(id) ?? false) return true;
    if (groupPairOrNull(id) == null || _went[this]?[id] == k!.since) return false;
    final now = DateTime.now();
    return historyFor(who).openOutbounds.any((e) {
      final at = e.placedAt;
      return at != null &&
          at.isBefore(k.since) &&
          e.content.isNotEmpty &&
          now.difference(at) <= kPlacedCopyKept;
    });
  }

  /// The other side holds the `s_AB` of the contact [who]: what is not
  /// acknowledged goes again, if it is due. Says whether it went.
  bool pairContactStands(Address who) {
    if (ended || !pairContactDue(who) || !crossingSettled(who)) return false;
    final id = identifierFrom(who);
    _due[this]?.remove(id);
    (_went[this] ??= {})[id] = contact(id).since;
    report?.call('group pair ${id.substring(0, 8)} is a contact and holds its '
        's_AB — open messages sealed and sent again (§9.3)');
    giveUpAgain(only: who, reseal: true);
    return true;
  }

  /// A tagged envelope from the contact [from] held under [kAB]. Under the
  /// value the contact sends under it shows that [from] holds it. The sending
  /// follows in a microtask, after the envelope is done: it may be the
  /// acknowledgement of one of the messages that would go again.
  void pairContactHeard(Address from, Uint8List kAB) {
    if (!pairContactDue(from)) return;
    final k = pairCurrent(from);
    if (k == null || !_same(k, kAB)) return;
    scheduleMicrotask(() {
      try {
        pairContactStands(from);
      } on Object catch (e) {
        report?.call('Sending again to a group pair that became a contact '
            'failed: $e');
      }
    });
  }

  /// The moment a message to [to], sealed at [sealed] and placed just now,
  /// counts as placed: now — but for one sealed before the group pair [to]
  /// became a contact the moment it was sealed, so that it stays due across a
  /// restart. `null`: such a one, [superseded] by a newer sending — the
  /// newer one decides, its placing counts no longer.
  DateTime? pairPlacedAt(Address to, DateTime sealed,
      {required bool superseded}) {
    final id = identifierFrom(to), since = contactOrNull(id)?.since;
    if (since == null ||
        !sealed.isBefore(since) ||
        groupPairOrNull(id) == null) {
      return DateTime.now();
    }
    return superseded ? null : sealed;
  }
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}
