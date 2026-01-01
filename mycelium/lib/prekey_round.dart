/// The round of the own one-time prekeys, and what a contact does when the
/// keys it holds of a peer are gone (V4.2 §4.6 table "round", "How a batch
/// travels"; §9.3 "A placed message that is not collected"; §13.3.2 row
/// "prekey round"; §13.5.1 "One-time prekeys"; §14.3 "At lock-out"; S447
/// U-0, package P8).
///
/// ── THE OWN ROUND ──────────────────────────────────────────────────────
/// Every own batch names the round it was issued under (`prekey_batch.dart`),
/// and a batch of a round other than the current one goes when the stock is
/// read (`prekey_pool.dart`). [MailboxPrekeyRound.prekeyRoundRaise] raises
/// the round and discards the whole own stock at once:
/// - at an Emergency Key Rotation, a lock-out and the end of a recovery —
///   all three take the new keys over through `identityRotate`
///   (`mailbox_rotation.dart`), which raises before the day keys go out, so
///   that the day-key message carries a batch of the new round to every peer
///   that reads one (§8.2, §4.6 "after a round change");
/// - when a recovery takes its bundle over: above the round the bundle
///   carries (§13.3.2), or above the current time without one (§13.5.1).
/// A raised round is the current time in milliseconds, or one above the
/// round it replaces and above [above] where that is higher — it never
/// falls back, so a peer always sees the new round as the higher one
/// (`prekey_stock.dart` takes a higher round and drops the lower ones).
///
/// ── THE PEER'S SIDE ────────────────────────────────────────────────────
/// What a contact sealed against keys that are gone is sealed again, placed
/// messages included (§9.3), with the keys it holds then:
/// - [MailboxPrekeyRound.prekeyRoundChanged]: a batch of a higher round
///   came from that peer — the lower rounds are already dropped;
/// - [MailboxPrekeyRound.prekeyRestoreHeard]: a restore request came from
///   that peer — every key held of it is discarded first, and it counts as
///   not having shown the bit until its next notice or envelope with a
///   selector (§13.5.1: "has sent no capability notice yet"), so the open
///   messages go in the identity form, which every 4.2 version opens.
library;

import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_group_pair.dart' show MailboxGroupPair;
import 'package:mycelium/mailbox_outbound.dart' show MailboxOutbound;
import 'package:mycelium/prekey_capability.dart' show MailboxPrekeys;
import 'package:mycelium/prekey_take_after.dart' show PrekeyTakeAfter;

extension MailboxPrekeyRound on Mailbox {
  /// The identity's current round (§4.6), 0 before any was raised — the
  /// value the recovery bundle carries (§13.3.2).
  int get prekeyRound => prekeys.store.round();

  /// Raises the round and discards every own batch of a lower one (header).
  /// [above]: the round of a recovery bundle taken over (§13.5.1). Returns
  /// the new round.
  int prekeyRoundRaise({int above = 0, DateTime? now}) {
    now ??= DateTime.now();
    final before = prekeys.store.round();
    final floor = (before > above ? before : above) + 1;
    final ms = now.toUtc().millisecondsSinceEpoch;
    final round = ms > floor ? ms : floor;
    prekeys.takeAfterRound(now); // BEFORE the round is kept (§4.6, §13.5.1)
    prekeys.store.roundKeep(round);
    prekeys.sweep(now: now); // §14.3: the own stock is discarded at once
    report?.call('prekeys: round raised $before → $round, the own stock '
        'discarded (§4.6, §13.5.1, §14.3)');
    return round;
  }

  /// Before a higher round of [pair] is kept (§9.3): see [MailboxOutbound.placingsGo].
  void prekeyRoundGoes(String pair) {
    final a = contactOrNull(pair)?.address ?? groupPairOrNull(pair)?.address;
    if (a != null) placingsGo(only: a);
  }

  /// A batch of a higher round came from [from] (§4.6, §9.3): what is open
  /// to it was sealed against keys of a lower round and goes again.
  void prekeyRoundChanged(Address from) {
    report?.call('prekeys: ${identifierFrom(from).substring(0, 8)}… changed '
        'its round — what is open to it is sealed again (§9.3)');
    giveUpAgain(only: from, reseal: true);
  }

  /// A restore request came from [from] (§13.5.1): the keys held of it are
  /// discarded BEFORE the answer, and what is open to it goes again.
  void prekeyRestoreHeard(Address from) {
    final id = identifierFrom(from);
    placingsGo(only: from); // §9.3: before the keys go
    final held = prekeys.held.batches(id).length;
    prekeysNotice(id, false); // discards the batches, no longer "shown"
    report?.call('prekeys: restore request of ${id.substring(0, 8)}… — '
        '$held batch(es) discarded, what is open to it is sealed again '
        '(§13.5.1, §9.3)');
    giveUpAgain(only: from, reseal: true);
  }
}
