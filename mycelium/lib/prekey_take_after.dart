/// The day up to which this device takes no batch of a peer (V4.2 §4.6 "How
/// a batch travels", §14.3 "The set must be settled", "At lock-out",
/// "Consequence for chapter 13"; §13.5.1 "One-time prekeys"; D-215).
///
/// ── WHY ────────────────────────────────────────────────────────────────
/// A batch that a peer issued before this device's set was settled, or
/// before the own round was raised, may have been sealed against by a device
/// that is gone or that held another set; only its issuer knows which keys
/// are left. Discarding what is held does not reach a batch this device
/// never held: a late copy brings it (§8.2, up to 7 days).
///
/// ── THE DAY ([PrekeyStore.takeAfter]) ──────────────────────────────────
/// [PrekeyStock.take] takes a batch only where its day of issue is LATER
/// than the day kept. Kept is
/// - [kPrekeyTakeNone] from a change of the set, or a handover to this
///   device, until the set is settled ([PrekeyTakeAfter.takeAfterBegin]);
/// - the day after the one on which the set was settled
///   ([PrekeyTakeAfter.takeAfterSettled]) or the own round was raised or
///   taken ([PrekeyTakeAfter.takeAfterRound]) — the one day is the tolerance
///   for the issuer's clock that a batch from the future is given as well.
///
/// The day never falls and is never removed: a week later `tooOld` refuses
/// the same batches. No clock. The callers keep it BEFORE the set name or
/// the round it belongs to, so that a crash in between leaves the stricter
/// state.
library;

import 'package:mycelium/prekey_pool.dart';

/// No batch of a peer is taken at all: the device set is not settled.
const int kPrekeyTakeNone = 0xFFFFFFFF;

extension PrekeyTakeAfter on PrekeyPool {
  /// Whether no batch of a peer is taken until the set is settled.
  bool get takeAfterOpen => store.takeAfter() == kPrekeyTakeNone;

  /// The device set changed, or this device was just handed the own stock.
  void takeAfterBegin() {
    if (takeAfterOpen) return;
    store.takeAfterKeep(kPrekeyTakeNone);
    report?.call('prekeys: no batch of a peer is taken until the device set '
        'is settled (§14.3)');
  }

  /// The changed set is settled at [now].
  void takeAfterSettled(DateTime now) => _keep(now, settled: true);

  /// The own round is raised or taken at [now]. While the set is not
  /// settled nothing is taken anyway, and that stays.
  void takeAfterRound(DateTime now) => _keep(now, settled: false);

  void _keep(DateTime now, {required bool settled}) {
    final before = store.takeAfter(), day = prekeyDay(now) + 1;
    if (before == kPrekeyTakeNone ? !settled : before >= day) return;
    store.takeAfterKeep(day);
    report?.call('prekeys: batches of peers issued up to day $day are not '
        'taken (§4.6, §14.3)');
  }
}
