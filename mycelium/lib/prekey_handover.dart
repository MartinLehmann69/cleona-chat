/// The own one-time prekeys at an enrolment and at a lock-out (V4.2 §14.3
/// "At enrolment", "At lock-out"; §14.6.2 row "the own one-time prekeys
/// that are still unexpired, with the round"; §14.7 Type 16; D-155; S447
/// U-0, package P9a, U-37 and U-39).
///
/// ── THE HANDOVER ([PrekeyHandover.prekeyHandoverOut], [prekeyHandoverIn]) ─
/// The handover to a new own device carries the own batches still kept —
/// each with its secrets and the capsules taken in for it, exactly as the
/// pool keeps them (`prekey_own_batch.dart`) — and the identity's round, so
/// that what peers sealed before they learned of the new device opens on
/// either device. Only the own stock travels: no batch of a peer (§14.3
/// "no secret of a peer's batch travels between own devices"; those are
/// discarded when a device learns of the new set, package P9b) and no mark
/// against a second copy (each device keeps its own).
///
/// ```
/// {"r": <round>, "o": {"<pair identifier, hex>": ["<own batch, base64>", …]}}
/// ```
/// A key of its own in the handover document (`_enrolHandoverBuild`); a
/// 4.2.8/4.2.9 device reads only `v`, `areas`, `memory` and `shared` and
/// passes over it, and a handover from such a device carries none — then
/// the new device keeps round 0 and an empty stock (stage 3, §4.6).
///
/// ── THE ROUND OF A LOCK-OUT ([PrekeyHandover.prekeyRoundTake]) ─────────
/// At a lock-out every remaining device discards the own stock and raises
/// the round (§14.3, `prekey_round.dart`). The raised round travels with the
/// key packet (Type 16) to a device that has sent a Type 15; that device
/// takes exactly this round, so that every remaining device holds the same
/// one and an own batch one of them issues is not discarded by the other
/// (`prekey_pool.dart` drops an own batch of a round other than the
/// current one). The locked-out device gets no packet and keeps the old
/// round: it opens nothing sealed against a batch of the new one.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:mycelium/prekey_pool.dart'; // exports prekey_own_batch.dart
import 'package:mycelium/prekey_store.dart';
import 'package:mycelium/prekey_take_after.dart';

/// The key of the round in the handover document.
const String kPrekeyHandoverRound = 'r';

/// The key of the own batches, per pair, in the handover document.
const String kPrekeyHandoverOwn = 'o';

extension PrekeyHandover on PrekeyPool {
  /// The own stock for the handover (file head): every own batch the pool
  /// still keeps — of the current round, less than 15 days old, with a key
  /// left ([recordOf] removes the rest first) — and the round.
  Map<String, Object> prekeyHandoverOut({DateTime? now}) {
    now ??= DateTime.now();
    final own = <String, List<String>>{};
    var batches = 0;
    for (final pair in store.pairs().toList()..sort()) {
      final r = recordOf(pair, now);
      if (r == null || r.own.isEmpty) continue;
      own[pair] = [for (final b in r.own) base64Encode(b)];
      batches += r.own.length;
    }
    report?.call('prekeys: handover carries $batches own batch(es) of '
        '${own.length} pair(s), round ${store.round()} (§14.6.2)');
    return {kPrekeyHandoverRound: store.round(), kPrekeyHandoverOwn: own};
  }

  /// Takes the own stock of a handover [document] (the value
  /// [prekeyHandoverOut] gave on the handing device) — on the new device,
  /// before its mailbox opens anew. The round is taken as it stands; an own
  /// batch of another round, or one that does not read, is passed over.
  /// What this device holds of a pair besides its own batches — the batches
  /// held of the peer, the marks against a second copy — stays. Returns the
  /// own batches taken; `null` if [document] is absent or not one (a
  /// handover of 4.2.8/4.2.9): then nothing changes.
  int? prekeyHandoverIn(Object? document, {DateTime? now}) {
    if (document is! Map) return null;
    final round = document[kPrekeyHandoverRound];
    final own = document[kPrekeyHandoverOwn];
    if (round is! int || round < 0 || own is! Map) {
      report?.call('prekeys: the handover\'s own stock does not read — '
          'passed over (stage 3 until new batches, §4.6)');
      return null;
    }
    final taken = <String, List<Uint8List>>{};
    var passed = 0;
    for (final e in own.entries) {
      final pair = e.key, list = e.value;
      if (pair is! String || list is! List) {
        passed++;
        continue;
      }
      for (final x in list) {
        final b = _ownBatch(x, round);
        if (b == null) {
          passed++;
        } else {
          (taken[pair] ??= []).add(b);
        }
      }
    }
    takeAfterBegin(); // §14.3: the set this device joins is not settled yet
    store.roundKeep(round);
    var count = 0;
    for (final e in taken.entries) {
      final r = store.load(e.key);
      final ids = {for (final b in e.value) _idOf(b)};
      store.put(
          e.key,
          PrekeyRecord(
              own: [
                ...?r?.own.where((b) => !ids.contains(_idOf(b))),
                ...e.value
              ],
              held: r?.held ?? const [],
              opened: r?.opened ?? const []));
      count += e.value.length;
    }
    sweep(now: now); // own batches of another round go (`recordOf`)
    report?.call('prekeys: handover taken — $count own batch(es) of '
        '${taken.length} pair(s), round $round'
        '${passed == 0 ? '' : ', $passed entr(ies) passed over'} (§14.6.2)');
    return count;
  }

  /// Takes [round], the round a lock-out raised on the rotating device and
  /// its key packet carried (file head): the own stock of every other round
  /// goes at once. A round not above the current one changes nothing — a
  /// packet seen twice, or one older than a round raised since. Returns
  /// whether it was taken.
  bool prekeyRoundTake(int round, {DateTime? now}) {
    final before = store.round();
    if (round <= before) return false;
    takeAfterRound(now ?? DateTime.now()); // BEFORE the round is kept (§4.6)
    store.roundKeep(round);
    sweep(now: now); // §14.3: the own stock of the old round goes at once
    report?.call('prekeys: round $before → $round taken from the key packet, '
        'the own stock discarded (§14.3, §14.7 Type 16)');
    return true;
  }
}

/// The round a lock-out or an Emergency Key Rotation raises to, drawn BEFORE
/// the key packets go (§14.3 "the raised round travels with the key package",
/// §14.7 Type 16): the current time in milliseconds, or one above [before]
/// where that is higher — the rule of `prekey_round.dart`, without keeping
/// it. The rotating device takes it with `identityRotate(prekeyRound:)`, each
/// device that has sent a Type 15 from its packet ([prekeyRoundTake]).
int prekeyRoundNext(int before, {DateTime? now}) {
  final ms = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
  return ms > before + 1 ? ms : before + 1;
}

/// The stored form of an own batch out of the handover entry [x], or `null`
/// if it does not read or belongs to a round other than [round].
Uint8List? _ownBatch(Object? x, int round) {
  if (x is! String) return null;
  final Uint8List b;
  try {
    b = base64Decode(x);
  } on FormatException {
    return null;
  }
  final o = PrekeyOwnBatch.fromBytes(b);
  if (o == null) return null;
  final ok = o.batch.round == round;
  o.erase();
  return ok ? b : null;
}

/// Round and first index of the own batch stored in [b] — its identity.
String _idOf(Uint8List b) {
  final o = PrekeyOwnBatch.fromBytes(b);
  if (o == null) return '';
  final id = '${o.batch.round}/${o.batch.first}';
  o.erase();
  return id;
}
