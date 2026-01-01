/// The list stamp (V4.2 §9.2 step 2 of "B", owner 14.11.2026; build S440,
/// owner decision E-3 "1a 2a 3a 4a").
///
/// A contact keeps the latest list of fixed neighbours it heard. Step 1
/// (`ed3872063`) lets only the FIRST copy of a message or acknowledgement
/// set it, so a late copy never turns the list back — but a message sent
/// again after the sender moved (§9.3) is a duplicate too and brought its
/// new fixed neighbours nowhere. The stamp says which list is later:
///
///  * **sender** — per READER (E-3 2a): the list named to a reader depends on
///    the reader (D-92 B, segment address or open address), so the stamp is
///    the time, in Unix seconds, at which this device last changed the list
///    it names to THIS reader ([namedStamp]); `max(now, last + 1)`, so two
///    changes in one second stay apart. In memory only: after a restart the
///    first list to a reader gets "now", which is later than any before.
///  * **receiver** ([neighboursHeard]) — a list with a stamp replaces the
///    kept one only when its stamp is later, also from a copy already
///    received; one with a stamp no later never; one without a stamp counts
///    only from the first copy (step 1, `message.dart`). A stamp more than a
///    day ahead of the own clock is kept as "now".
///
/// ── ONLY TO WHOM READS IT (E-3 1a) ──────────────────────────────────────
/// 4.2.8 and 4.2.9 reject a stamped list — the whole message or
/// acknowledgement (`neighbour_list.dart`). A list to a contact carries a
/// stamp only once the contact SHOWED it reads one ([Contact.readsStamps]):
/// a stamped list from it, `.s` behind the key suffix of its invitation line
/// (`card_text_key.dart`), or one of its devices that set bit 0x20 in its
/// `0x24` to this node ([NeighbourStamp.readsStampsAt]). The same holds for
/// the list in a `0x23` (E-3 3a, `mailbox_pair.dart`).
library;

import 'dart:math' show max;

import 'package:mycelium/card_address.dart';
import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_group_pair.dart' show MailboxGroupPair;
import 'package:mycelium/mailbox_recovery_pairs.dart' show MailboxRecoveryPairs;
import 'package:mycelium/neighbour_keys.dart';
import 'package:mycelium/neighbour_list.dart';
import 'package:mycelium/node.dart';

/// A stamp further ahead of the own clock than this is kept as "now".
const int kStampAheadAtMost = 24 * 3600;

final Expando<Set<String>> _readsAt = Expando('devices reading list stamps');
final Expando<Map<String, ({String shown, int stamp})>> _named =
    Expando('neighbour lists named');
final Expando<Set<String>> _originTold = Expando('stamp origin traced');

int _nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

extension NeighbourStamp on Node {
  /// The device at [at] set bit 0x20 in its `0x24` — in memory only, like
  /// [NeighbourKeys.readsKeysAt]; a contact it belongs to keeps the mark.
  void readsStampsAt(CardAddress at) =>
      (_readsAt[this] ??= {}).add(neighbourAt(at));

  /// Whether any of [list] showed it.
  bool readsStampsAtAny(Iterable<CardAddress> list) =>
      list.any((a) => _readsAt[this]?.contains(neighbourAt(a)) ?? false);
}

extension NeighbourStampContact on Mailbox {
  /// Whether lists to [to] may carry a stamp: a contact that showed it, or
  /// one whose device did at this node (then the mark is kept from now on).
  ///
  /// S452 N-3: where `true` comes from is traced once per contact and node
  /// run — kept on the contact, or the device address that showed bit 0x20.
  bool readsStampsOf(Address to) {
    final id = identifierFrom(to);
    final k = contactOrNull(id);
    if (k == null) return false;
    if (k.readsStamps) {
      if ((_originTold[this] ??= {}).add(id)) {
        report?.call('TRACE contact ${id.substring(0, 8)} reads list stamps: '
            'kept on the contact');
      }
      return true;
    }
    final seen = [if (k.lastSeen case final s?) s, ...k.cardsAddresses];
    final at = seen.where((a) => node.readsStampsAtAny([a])).firstOrNull;
    if (at == null) return false;
    (_originTold[this] ??= {}).add(id);
    report?.call('TRACE contact ${id.substring(0, 8)} reads list stamps: '
        'its device at $at showed bit 0x20');
    readsStampsShown(to);
    return true;
  }

  /// [to] showed it reads list stamps; kept for a contact, ignored otherwise.
  void readsStampsShown(Address to) {
    final k = contactOrNull(identifierFrom(to));
    if (k == null || k.readsStamps) return;
    contactRemember(k.address, readsStamps: true);
    report?.call('contact ${identifierFrom(to).substring(0, 8)} reads list '
        'stamps');
  }

  /// The stamp of [list] as named to [to]: unchanged while the list named to
  /// [to] stays the same, else `max(now, last + 1)`. S420 (71.A1,
  /// `S420-RCA-NACHTEST3-71.md`): a change is logged — one line per change,
  /// not per message.
  int namedStamp(Address to, List<CardAddress> list, {int? nowSeconds}) {
    final id = identifierFrom(to);
    final shown = list.join(', ');
    final all = _named[this] ??= {};
    final last = all[id];
    if (last != null && last.shown == shown) return last.stamp;
    final stamp = max(nowSeconds ?? _nowSeconds(), (last?.stamp ?? 0) + 1);
    all[id] = (shown: shown, stamp: stamp);
    report?.call('TRACE neighbours named to ${id.substring(0, 8)}: '
        '${shown.isEmpty ? 'none' : shown} (stamp $stamp)');
    return stamp;
  }

  /// A peer's fixed neighbours arrived sealed in a message or an
  /// acknowledgement (§9.2), with its list [stamp] or without. Only for a
  /// KNOWN contact, and only when they differ — every remembering writes the
  /// memory. `true` if adopted.
  ///
  /// An empty list never arrives here (`message.dart`): a peer that names
  /// none has just not found one yet; its old ones stay as a hint — a stale
  /// hint costs a `0x21`, no error (§15.2).
  ///
  /// With a stamp no later than the kept one nothing changes (a late copy);
  /// a later one is kept even when the list is the same, so that an older
  /// copy of a list between them cannot come back.
  bool neighboursHeard(Address from, List<CardAddress> list,
      {int? stamp, int? nowSeconds}) {
    final k = contactOrNull(identifierFrom(from));
    if (k == null) return recoveryNeighboursHeard(from, list) || groupPairNeighbours(from, list);
    if (list.isEmpty) return false;
    int? kept;
    if (stamp != null) {
      if (stamp <= k.neighboursStamp) return false;
      final now = nowSeconds ?? _nowSeconds();
      kept = stamp > now + kStampAheadAtMost ? max(now, k.neighboursStamp) : stamp;
    }
    if (neighbourListEqual(k.neighbours, list)) {
      if (kept != null && kept != k.neighboursStamp) {
        contactRemember(k.address, neighboursStamp: kept);
      }
      return false;
    }
    contactRemember(k.address,
        neighbours: neighbourListClean(list), neighboursStamp: kept);
    return true;
  }

  /// The fixed neighbours a `0x23` from the contact [from] named (§8.1):
  /// taken as before (D-76) — unless it carries a stamp no later than the
  /// kept one (E-3 3a). The bits it carried mark the contact.
  void whereAreYouHeard(
      Address from, ({List<CardAddress> list, bool keyed, int? stamp}) o) {
    if (o.keyed) readsKeysShown(from);
    if (o.stamp != null) readsStampsShown(from);
    if (o.stamp != null) {
      neighboursHeard(from, o.list, stamp: o.stamp);
    } else {
      contactRemember(from, neighbours: o.list);
    }
  }
}
