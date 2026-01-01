/// Which keys of a peer's batch this device seals against, and whether the
/// device set is settled (V4.2 §14.3 "Batches of peers", "The set must be
/// settled"; D-155; S447 U-0, package P9b).
///
/// ── THE SHARE ──────────────────────────────────────────────────────────
/// With the `N` devices of the set ordered by DeviceID, the device of rank
/// `r` (from 0) seals only against the positions `j` (0 to 15) of a batch
/// with `j mod N = r` ([PrekeyShare], `prekey_stock.dart` applies it). Two
/// devices of one settled set have different ranks, so no key is used twice.
///
/// ── SETTLED ────────────────────────────────────────────────────────────
/// A device seals against a batch of a peer only while every other device of
/// the set it holds has sent it a Type 15 naming that same set. The set is
/// named by [prekeySetName]: its DeviceIDs in hex, lower case, sorted —
/// every device forms the same name from the same set, whatever order its
/// list has. One device alone: rank 0 of 1, always settled.
library;

import 'package:mycelium/prekey_stock.dart' show PrekeyShare, kPrekeyShareAlone;

/// The name of the device set [devices] (DeviceIDs in hex).
String prekeySetName(Iterable<String> devices) =>
    ([for (final d in devices) d.toLowerCase()]..sort()).join(',');

/// The DeviceIDs of a set [name] — the inverse of [prekeySetName].
List<String> prekeySetOf(String name) => name.isEmpty ? const [] : name.split(',');

/// The share of device [me] in [set], given [heard]: per other device of the
/// set, the name of the set its last Type 15 named (absent: none yet).
PrekeyShare prekeyShareOf(
    {required String me, required List<String> set, required Map<String, String> heard}) {
  final name = prekeySetName(set);
  final ordered = prekeySetOf(name);
  final mine = me.toLowerCase();
  final rank = ordered.indexOf(mine);
  if (ordered.length <= 1) return kPrekeyShareAlone;
  if (rank < 0) return (rank: 0, devices: ordered.length, settled: false);
  final settled = ordered.every((d) => d == mine || heard[d] == name);
  return (rank: rank, devices: ordered.length, settled: settled);
}

/// The positions (bit j) of a batch that rank [rank] of [devices] seals
/// against — for the log and the smoke.
int prekeySharePositions(int rank, int devices) {
  var mask = 0;
  for (var j = rank; j < 16; j += devices) {
    mask |= 1 << j;
  }
  return mask;
}
