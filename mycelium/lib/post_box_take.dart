/// Taking over one collected piece (V4.2 §8.2 "every piece is taken over …
/// when it arrives"). Split off `post_box_collect.dart` for its line budget.
library;

import 'dart:typed_data';

import 'package:mycelium/post_box_holder.dart' show Neighbour;
import 'package:mycelium/post_box_proof.dart';
import 'package:mycelium/post_box_runs.dart';
import 'package:mycelium/update_manifest_compartment.dart' show isManifestValue;

/// The task of [t]'s holder has come: one proof for each asked value, then
/// the deletion of what this run has already taken over — of what was taken
/// BEFORE the task; a piece handed out in answer to these proofs gets its
/// deletion at its takeover.
void answerTask(Conversation t, void Function(Conversation t, Uint8List packet) send) {
  final a = t.of, random = t.random!;
  final before = {for (final e in a.taken.entries) e.key: List.of(e.value)};
  for (final f in a.ask.values) {
    send(t, proofPacket(f, random));
  }
  for (final MapEntry(key: v, value: ids) in before.entries) {
    final q = a.ask[v]!;
    for (final id in ids) {
      send(t, deletePacket(q.pair!, q.value, random, id));
    }
  }
}

/// The piece [id] with [content], handed out under [value] to the
/// conversation [t] by [from]. [send]: a delete receipt to the holder of a
/// conversation.
///
/// Taken over once per run, and at once: to its consumer, then the deletion
/// to every holder asked whose task is answered (M-2). What the consumer does
/// not take is not acknowledged: it stays with its holder (§8.2 "deletion
/// only after the collector acknowledges receipt").
void takeOver(Conversation t, Uint8List value, Uint8List id, Uint8List content,
    Neighbour from, void Function(Conversation t, Uint8List packet) send,
    void Function(String)? report) {
  final a = t.of, valueHex = asHex(value);
  final question = a.ask[valueHex]!;
  final deletes = question.pair != null && !isManifestValue(value) && !a.keep;
  if (a.seen.contains(asHex(id))) {
    // A copy of what is already taken: its deletion was lost or crossed
    // this hand-out — acknowledge once more, to this holder.
    if (deletes) send(t, deletePacket(question.pair!, value, t.random!, id));
    return;
  }
  if (!(a.onPiece?.call(content, from) ?? true)) {
    report?.call('collect: a piece from ${neighbourKey(from)} was not '
        'taken by its consumer — not acknowledged for deletion');
    return;
  }
  a.seen.add(asHex(id));
  a.found.add(content);
  t.pieces++;
  if (!deletes) return;
  a.taken.putIfAbsent(valueHex, () => []).add(id);
  for (final u in a.talks.values) {
    final r = u.random;
    if (r != null) send(u, deletePacket(question.pair!, value, r, id));
  }
}
