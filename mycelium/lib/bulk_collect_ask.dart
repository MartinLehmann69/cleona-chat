/// The `0x54` of a lane-3 collection round as a request under the one rule
/// of silence (V4.2 §11.3a, §9.4).
///
/// Until S407 a holder that did not answer a round's `0x54` left the round
/// open until the next edge, and the one thing that brought a restarted
/// holder back within the collection was the shell re-sending what went
/// out under the old key (`smoke_bulk_lane` case 4, "the ask plus one
/// edge"). That second repeat path is gone (S407-STILLE F-6): every holder's
/// `0x54` is now repeated by the transport until that holder answers — any
/// piece, "nothing here" or end of pass of that collection is its answer —
/// or its address has failed.
///
/// OLDER 4.2 HOLDERS (S407-KOMPAT #2, S407-INTEGRATION). A 4.2.3 holder
/// drops the "wanted" form without a word. The transport's first repeat of
/// an unanswered wanted form is therefore the from-stripe form, and that
/// holder gets only that form from then on ([WantedSpeakers]) — the repeat
/// is the one clock, no wait of its own.
///
/// MEASUREMENT (S436 D-1-A, local log only, no packet): a round closes only
/// when every named holder ended it or its address failed (§9.4); until then
/// a collection makes no progress and does not fail. Three lines name which holder kept it open:
/// a holder silent to the round after its repeats, an answer from an
/// address that is no named holder (it never closes the round), and — when
/// the next round starts, at an edge — the round left open, holder by
/// holder.
library;

import 'dart:async';
import 'dart:io' show InternetAddress;
import 'dart:typed_data';

import 'package:mycelium/bulk_collection.dart';
import 'package:mycelium/bulk_want.dart' show WantedSpeakers;
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/silence.dart';

/// The answers a round waits for, per collection and holder (`$holder`),
/// the speakers that learn from them, and for the measurement: who
/// answered at all, which non-holder addresses answered, the log.
typedef _Round = ({
  Map<String, Completer<void>> waits,
  WantedSpeakers speakers,
  Set<String> answered,
  Set<String> ended,
  Set<String> strangers,
  void Function(String)? report,
});
final Expando<_Round> _heard = Expando('bulkHeard');

/// Sends [ask] to every holder of [c], each as a request with repeats;
/// [old] is the from-stripe form of the same round for an older holder.
/// [report]: the collector's log (measurement lines, see the header).
/// [onSilent]: a holder's address failed in this round (§11.3a) — not called
/// where nothing is declared failed (D-68, a dead uplink of this node).
void bulkAskRound(Silence silence, BulkCollection c, Uint8List ask,
    Uint8List old, WantedSpeakers speakers,
    void Function(Uint8List packet, CardAddress to) send,
    [void Function(String)? report,
    void Function(CardAddress holder)? onSilent]) {
  _roundLeftOpen(c);
  bulkAskEnd(c); // a new round: the waits of the old one end
  final heard = <String, Completer<void>>{};
  _heard[c] = (
    waits: heard,
    speakers: speakers,
    answered: <String>{},
    ended: <String>{},
    strangers: <String>{},
    report: report,
  );
  for (final h in c.asking) {
    final w = heard['$h'] = Completer<void>();
    var sending = 0, failed = false;
    unawaited(silence
        .ask(w.future,
            to: InternetAddress.fromRawAddress(Uint8List.fromList(h.address)),
            port: h.port,
            send: (_, __) =>
                send(speakers.packet(ask, old, '$h', sending++), h),
            others: false,
            // A round that ended or was replaced ([bulkAskEnd]) completes
            // its waits without an answer: that is no answer and stamps
            // nothing (§11.8.4, S407-LB-P1 O-1).
            cancelled: () => !identical(_heard[c]?.waits, heard),
            onFailed: () => failed = true,
            what: 'media collect 0x54')
        .then((a) {
      // Still this round and no answer after the repeats: the collection
      // stays open and asks this holder again at the next edge; where its
      // address failed the rounds go on without it (§9.4).
      if (a != null || !identical(_heard[c]?.waits, heard)) return;
      report?.call('Bulk: collection ${c.short}: holder $h silent to this '
          "round's 0x54 after its repeats — ${c.complete} of ${c.stripes} "
          'stripes; ${failed ? 'its address failed, the rounds go on with '
              'the others' : 'the round stays open'} until the next edge');
      if (failed) onSilent?.call(h);
    }));
  }
}

/// [from] answered [c] in this round — also one given up as silent before:
/// it is back, and the round waits for its end like for any other.
void bulkHeard(BulkCollection c, CardAddress from) {
  final back = c.silent.remove('$from');
  final r = _heard[c];
  if (r == null) return;
  final w = r.waits['$from'];
  if (w == null && (back || c.holders.any((h) => h.equal(from)))) {
    r.answered.add('$from'); // not asked in this round, a late answer
    return;
  }
  if (w == null) {
    // Not a named holder: its answer never closes the round (`ended` is
    // compared with the named addresses). Once per address and round.
    if (r.strangers.add('$from')) {
      r.report?.call('Bulk: collection ${c.short}: answer from $from, which '
          'is no named holder (${c.holders.join(', ')}) — it does not close '
          'the round');
    }
    return;
  }
  r.answered.add('$from');
  if (w.isCompleted) return;
  r.speakers.heard('$from');
  w.complete();
}

/// [from] ended [c]'s round — end of pass or "nothing here". The round
/// keeps its own copy: the collector clears [BulkCollection.ended] before
/// it starts the next round, the measurement reads the old one.
void bulkEnded(BulkCollection c, CardAddress from) {
  c.ended.add('$from');
  _heard[c]?.ended.add('$from');
}

/// Measurement: the round [c] had before a new one starts, when not every
/// named holder ended it — holder by holder: ended, answered without an end
/// of pass, or silent. Not where the round went on without the silent ones.
void _roundLeftOpen(BulkCollection c) {
  final r = _heard[c];
  if (r == null ||
      c.holders.every(
          (h) => r.ended.contains('$h') || c.silent.contains('$h'))) {
    return;
  }
  String state(CardAddress h) => r.ended.contains('$h')
      ? 'ended'
      : r.answered.contains('$h')
          ? 'pieces, no end of pass'
          : 'silent';
  r.report?.call('Bulk: collection ${c.short}: the last round was left open '
      'at ${c.complete} of ${c.stripes} stripes — '
      '${[for (final h in c.holders) '$h ${state(h)}'].join(', ')}');
}

/// [c] is done, failed or asks anew: nothing is repeated for it any more.
void bulkAskEnd(BulkCollection c) {
  for (final w in _heard[c]?.waits.values ?? const <Completer<void>>[]) {
    if (!w.isCompleted) w.complete();
  }
  _heard[c] = null;
}
