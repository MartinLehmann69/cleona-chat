/// S457 HR-2 measurement M-2 (`S457-RCA-HR2.md` section 4): the open set of
/// §5.2 as the cover stream draws from it, written ONE line each time it
/// changed — which node holds the card's seat, which a contact seat, which a
/// loose one, and which came in or went out. Until now the open set showed
/// only in `Step 3` notes and indirectly at edges, so the log could not say
/// when a contact seat was lost (07b.00, 21a.00: a test node and a test node not in each
/// other's open set).
///
/// Only the beta network writes ([traceOn]); nothing is sent and nothing is
/// decided here — the list goes back unchanged. The open set changes only at
/// the edges of §11.8 (start, network change, new neighbour, removal), so an
/// unchanged set writes nothing in idle (CLAUDE.md rule 5). The memory is the
/// last set per neighbourhood, nothing more.
library;

import 'package:mycelium/neighbour.dart' show Neighbour;
import 'package:mycelium/neighbourhood_open.dart' show kOpenSet;
import 'package:mycelium/trace.dart' show kTraceLinePrefix, traceOn;

/// Last written open set per owner: neighbour id → (address:port, seat).
final Expando<Map<int, (String, String)>> _last =
    Expando<Map<int, (String, String)>>('open-set-trace');

String _seat(Neighbour x) =>
    x.fixed ? 'card seat' : (x.contactSeat > 0 ? 'contact seat ${x.contactSeat}' : 'loose');

/// [open] as read for the cover stream of [owner] (the neighbourhood);
/// writes `TRACE cover open set: …` to [report] when the nodes in it or their
/// seats changed. A neighbour is told apart by its id (§11.8 "a neighbour is a
/// node"), so a new stamp on another of its addresses writes nothing.
/// Returns [open].
List<Neighbour> openSetTraced(Object owner, List<Neighbour> open,
    void Function(String)? report) {
  if (!traceOn || report == null) return open;
  final now = {for (final x in open) x.id: (x.key, _seat(x))};
  final before = _last[owner] ?? const <int, (String, String)>{};
  if (now.length == before.length &&
      now.entries.every((e) => before[e.key]?.$2 == e.value.$2)) {
    return open;
  }
  _last[owner] = now;
  final cameIn = [for (final e in now.entries) if (!before.containsKey(e.key)) e.value.$1];
  final wentOut = [for (final e in before.entries) if (!now.containsKey(e.key)) e.value.$1];
  report('${kTraceLinePrefix}cover open set: ${now.length} of $kOpenSet'
      '${now.isEmpty ? '' : ': ${[for (final v in now.values) '${v.$1} ${v.$2}'].join(', ')}'}'
      ' (in: ${cameIn.isEmpty ? 'none' : cameIn.join(' ')};'
      ' out: ${wentOut.isEmpty ? 'none' : wentOut.join(' ')})');
  return open;
}
