/// Diagnosis of whom a collection asks (S469 measurements: PB-48C04 in
/// `S469-RCA-PAARB.md`, SM-3 M-SM3-1/-2 in `S469-RCA-SMOKE.md`): which
/// neighbours a round of `NodePostBox` or the recovery-bundle search asks,
/// where each comes from, which of the node's neighbours it leaves out and
/// why, what started it, and which packet a collected piece is.
///
/// Log only: nothing is sent, nothing is chosen, no clock — every line
/// follows a round or a search that runs anyway (§8.2 edges, D-9). Only the
/// beta network writes ([traceOn]). Addresses go into the report as
/// `address:port`; the app's log sink redacts them like every other address
/// (`lib/core/log/log_redaction.dart`).
library;

import 'dart:typed_data';

import 'package:mycelium/node.dart';
import 'package:mycelium/node_collect_queue.dart' show NodeCollectQueue;
import 'package:mycelium/post_box_holder.dart' show Neighbour;
import 'package:mycelium/post_box_runs.dart' show neighbourKey;
import 'package:mycelium/trace.dart' show kTraceLinePrefix, packetDescribe, traceOn;

/// `a:p (fixed), b:p (last heard), …` — each asked holder with where it
/// comes from: a fixed neighbour, one of the three nodes [NodeCollectQueue.lastHeard]
/// takes, or `other` (named by the caller, or registered with `collectAlso`).
String collectAskedNamed(Node node, List<Neighbour> asked) {
  final fixed = {
    for (final f in node.neighbourhood.fixedNeighbours) '${f.address.address}:${f.port}'
  };
  final heard = {for (final h in node.lastHeard) neighbourKey(h)};
  return [
    for (final a in asked)
      '${neighbourKey(a)} (${fixed.contains(neighbourKey(a)) ? 'fixed' : heard.contains(neighbourKey(a)) ? 'last heard' : 'other'})'
  ].join(', ');
}

/// The node's neighbours (its list, one entry per neighbour) [asked] leaves
/// out, each with its reason and whether one of its addresses answers:
/// `not named` when the caller named the holders ([named]); otherwise
/// `same node as an asked one` (one node, several addresses — `Readiness.different`)
/// or `beyond the three last heard` (`lastHeard` takes three nodes, list order).
String collectLeftOut(Node node, List<Neighbour> asked, {required bool named}) {
  final keys = {for (final a in asked) neighbourKey(a)};
  final nodes = {for (final a in asked) node.readiness.nodeOf(a.$1, a.$2)};
  final out = <String>[];
  for (final f in node.foundNeighbours) {
    final k = '${f.address.address}:${f.port}';
    if (keys.contains(k)) continue;
    final why = named
        ? 'not named'
        : nodes.contains(node.readiness.nodeOf(f.address, f.port))
            ? 'same node as an asked one'
            : 'beyond the three last heard';
    final answers = node.neighbourhood
            .holding(f.address, f.port)
            ?.addresses
            .any((a) => a.answering) ??
        false;
    out.add('$k ($why, ${answers ? 'answering' : 'not answering'})');
  }
  return out.isEmpty ? 'none' : out.join(', ');
}

/// The first frame of the current stack outside this file and
/// `node_post_box.dart` — who started a round. Best effort: a stack without
/// a readable frame gives `?`.
String collectCaller() {
  for (final l in StackTrace.current.toString().split('\n')) {
    if (l.trim().isEmpty ||
        l.contains('collect_trace.dart') ||
        l.contains('node_post_box.dart')) {
      continue;
    }
    return l.replaceFirst(RegExp(r'^#\d+\s+'), '').trim();
  }
  return '?';
}

/// M-SM3-1: ONE line per round of `NodePostBox._round` — whether it is an
/// edge (`collect`) or a round without one (`collectFrom`), who called,
/// every neighbour it got with its origin, the holders at which a question
/// still stands ([standing]), and whom it leaves out.
void collectRoundTraced(Node node, List<Neighbour> neighbours,
    List<Neighbour> standing,
    {required bool edge, required bool named}) {
  if (!traceOn) return;
  node.report(_safe(() => '${kTraceLinePrefix}collect round '
      '(${edge ? 'edge' : 'no edge'}${named ? ', holders named by the caller' : ''}; '
      'from ${collectCaller()}) — ${neighbours.length} neighbour(s): '
      '${collectAskedNamed(node, neighbours)}; question still standing at: '
      '${standing.isEmpty ? 'none' : [for (final s in standing) neighbourKey(s)].join(', ')}; '
      'not asked: ${collectLeftOut(node, neighbours, named: named)}'));
}

/// M-SM3-2: a collected [piece] from [holder] — its packet id (the same
/// bytes the sender's `TRACE ladder` line names), and whether it was taken.
void collectPieceTraced(Node node, Uint8List piece, Neighbour holder, bool taken) {
  if (!traceOn) return;
  node.report(_safe(() => '${kTraceLinePrefix}collect piece ${packetDescribe(piece)} from '
      '${neighbourKey(holder)} — ${taken ? 'taken' : 'left with the holder'}'));
}

/// PB-48C04: the line of the recovery-bundle search (`BundleBox.seek`) —
/// what started it ([why]), the holders asked with their origin, and whom it
/// leaves out. `null` outside the beta network.
String? seekTraced(Node node, List<Neighbour> asked, String why,
    {required bool named}) {
  if (!traceOn) return null;
  return _safe(() => 'recovery bundle: search ($why) asks ${asked.length}: '
      '${asked.isEmpty ? 'none' : collectAskedNamed(node, asked)}; not asked: '
      '${collectLeftOut(node, asked, named: named)}');
}

/// A diagnosis line never stops the path it describes: what fails while it
/// is built is said instead of thrown.
String _safe(String Function() line) {
  try {
    return line();
  } on Object catch (e) {
    return '${kTraceLinePrefix}collect trace failed: $e';
  }
}
