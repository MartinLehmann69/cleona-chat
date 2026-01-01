/// The reading question of the recovery bundle (§13.3.4): before a renewal,
/// before an admission (§14.6.1 step 2) and at the start or a network change
/// (§13.6, owner S449 E-14) — the values of [renewAsk], asked of the holders
/// a collection asks, read only: what is found stays with its holders. The
/// application judges it (`BundleBox.retiredBy`). One question, no packet of
/// its own; a holder without anything answers `0x34` (§13.7). Also the search
/// of the recovery case (§13.3.2, [bundleSeek]).
library;

import 'dart:typed_data';

import 'package:mycelium/collect_trace.dart' show seekTraced;
import 'package:mycelium/mailbox_recovery_bundle.dart';
import 'package:mycelium/node.dart';
import 'package:mycelium/node_post_box.dart';
import 'package:mycelium/post_box_deposit.dart' show Neighbour;

/// Reads the days since [last] — [ownDay]: its own day too. `null`: not
/// asked (no holder, or failed); empty: nothing found, or no day to ask.
/// [at] names the moment in the log line. Does not throw.
Future<List<Uint8List>?> bundleRead(Node node, BoxKeyFor keyFor,
    DateTime last, DateTime now,
    {required String at,
    required bool ownDay,
    void Function(String)? report}) async {
  final ask = renewAsk(keyFor, last, now, ownDay: ownDay);
  if (ask.isEmpty) return const [];
  final found = await node.compartmentCollect(ask,
      way: const BoxWay.own('recovery bundle'), // §13
      withWhom: node.collectNeighbours, keep: true);
  report?.call('recovery bundle: $at ${ask.length} day value(s) '
      '${ownDay ? "(the own day included) " : ""}read — '
      '${found == null ? "not asked" : "${found.length} piece(s)"}');
  return found;
}

/// The search of [box] ([BundleBox.seek], described there).
Future<int> bundleSeek(BundleBox box,
    {List<Neighbour>? withWhom, String? why}) async {
  box.seeks++;
  final to = withWhom ?? box.node.collectNeighbours;
  final t = seekTraced(box.node, to,
      why ?? (withWhom == null ? 'called without holders' : 'called with holders'),
      named: withWhom != null);
  if (t != null) box.report?.call(t);
  // What a holder hands out after it was done for the edge (§8.2) comes
  // alone. A search of the recovery case whose case is settled meanwhile
  // ([BundleBox.seeking] went off: a bundle was taken over) takes none any
  // more: such a piece is not acknowledged and stays with its holder.
  var ended = false;
  final recovery = box.seeking;
  final found = await box.node.compartmentCollect(
      bundleAsk(box.keyFor, box.now()),
      way: const BoxWay.own('recovery bundle'), // §13
      withWhom: to, keep: box.readOnly, onPiece: (p) {
    if (!ended) return true;
    if (recovery && !box.seeking) return false;
    box.onFound?.call([p]);
    return true;
  });
  ended = true;
  if (found != null && found.isNotEmpty) box.onFound?.call(List.of(found));
  box.report?.call('recovery bundle: looked for at ${to.length} holder(s) — '
      '${found == null ? "not asked" : "${found.length} piece(s)"}');
  return found?.length ?? 0;
}

/// The application's check of [found]; a check that throws finds `none`.
BundleFinding bundleJudged(
    BundleFinding Function(List<Uint8List>, bool) check,
    List<Uint8List> found,
    bool afterRound,
    void Function(String)? report) {
  try {
    return check(List.of(found), afterRound);
  } on Object catch (e) {
    report?.call('recovery bundle: the check before the renewal failed — $e');
    return BundleFinding.none;
  }
}

/// The reading of [box] [before] an admission (§14.6.1 step 2, S449 K-C2),
/// or (`null`) at the start or a network change ([BundleBox.lockReadDue]).
/// Both read the own day as well: a request can arrive on the day its
/// device locked this one out (§13.6) — its bundle lies under that day.
/// Nothing laid. Only `retired` counts — a device outside the set rotated
/// these keys, this one is locked out (D-107 note; `behind` is the
/// renewal's). Then the box is retired and `true` comes back. Nothing asked
/// (no last deposit, no check): `false`. Does not throw.
Future<bool> bundleLockedOutRead(BundleBox box, String? before) async {
  final check = box.retiredBy;
  final last = box.lastDeposit;
  if (box.retired) return true;
  final atStart = before == null;
  if (atStart) box.lockReadDue = false;
  if (check == null || last == null) return false;
  final found = await bundleRead(box.node, box.keyFor, last, box.now(),
      at: atStart ? 'at the start or a network change' : 'before $before',
      ownDay: true,
      report: box.report);
  if (found == null && atStart) box.lockReadDue = true;
  // Another reading of this box (the start's, an admission's) may have found
  // it meanwhile: judged once — the application deletes at its judgement.
  if (box.retired) return true;
  if (!box.attached || found == null || found.isEmpty) return false;
  if (bundleJudged(check, found, false, box.report) != BundleFinding.retired) {
    return false;
  }
  box.retired = true;
  box.report?.call('recovery bundle: a newer bundle continues these keys — '
      'this device is locked out${atStart ? "" : ", no device is admitted"} '
      '(§13.3.4)');
  return true;
}
