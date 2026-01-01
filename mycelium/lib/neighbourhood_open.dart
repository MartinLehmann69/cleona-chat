import 'dart:math' as math;

import 'package:mycelium/neighbourhood.dart';
import 'package:mycelium/trace.dart' show traceNote;

/// Size of the open set (V4.2 §5.2: "The draw picks from an open set
/// of four").
const int kOpenSet = 4;

/// The open set: the four neighbours among which the cover stream's clock
/// chooses (§5.2). At `R_cover` each thus gets a packet about every 32 s —
/// within the two minutes that RFC 4787 prescribes to an address translation as
/// minimum lifetime. The other neighbours are known
/// addresses, not open paths.
///
/// ── FIXED SEATS FIRST, THE REST LOOSE (W7, S391; contact seats 2026-09) ─
///
/// The card's seat holds the neighbour that the own cards name
/// ([Neighbour.fixed]) — only via it is a node behind NAT reachable for the
/// reader of its card, so exactly this path must stay open. Up to three
/// contact seats ([Neighbour.contactSeat], `neighbourhood_contacts.dart`)
/// hold devices of own contacts; the four seats are the card's and up to
/// three contacts, and seats no contact holds are loose.
/// The fixed seats stand in the list, not here: this class only remembers
/// the loose seats, by [Neighbour.id] — a neighbour is a node, its
/// addresses and their order can change (S394 V4).
///
/// Drawing happens at the edges from §11.8 (start, network change, new
/// neighbour, its first answer, removal) — never on a clock. Neighbours that
/// answered in this run take precedence (§11.8.8 "among the answering
/// neighbours", S469 T-3), then those of the last run (stamp younger than
/// [Neighbourhood.staleAfter]): cover should go to addresses the node deals
/// with anyway (§5.2), not to a mere hint from foreign hands. If there are
/// too few, the others fill up — otherwise a freshly started node that knows
/// only hints would open no path at all.
///
/// Silent neighbours come last (S469 T-2): each cover packet to one without
/// a link is a whole handshake with its repeats, 9600 B instead of 1200 B.
/// They still fill a place nobody else takes: the set keeps its size, and
/// after an outage without a network change cover is what finds the way back
/// (lab, 19.12.2026). Falling silent is no edge, so the set stands until one.
class OpenSet {
  final math.Random _random;
  List<int> _loose = const [];

  OpenSet(this._random);

  /// Whether a request to this address stayed without an answer and it was
  /// not declared failed (§11.3a, D-68); set by `Readiness`.
  bool Function(NeighbourAddress a) silentAt = (_) => false;

  /// The address cover to [n] goes to: its newest one that is not silent
  /// (§11.3a "until then the packet goes to its other addresses"); the
  /// newest when all are.
  NeighbourAddress target(Neighbour n) =>
      n.addresses.where((a) => !silentAt(a)).firstOrNull ?? n.first;

  /// The order in which loose places are given: 0 answering, 1 confirmed by
  /// the last run, 2 stale or a hint, 3 silent under every address.
  int _rank(Neighbour n, DateTime now) {
    final usable = n.addresses.where((a) => !silentAt(a));
    if (usable.isEmpty) return 3;
    if (usable.any((a) => a.answering)) return 0;
    return now.difference(usable.first.last) < Neighbourhood.staleAfter ? 1 : 2;
  }

  /// The seated ones first (card's seat, then the contact seats, in the
  /// order of [list]), then the loose ones that still stand in [list] —
  /// at most [kOpenSet]. A loose seat whose neighbour is gone
  /// stays empty until the next edge (the removal IS one and draws
  /// anew).
  List<Neighbour> read(List<Neighbour> list) {
    final afterKey = {for (final n in list) n.id: n};
    return [
      ...list.where((n) => n.seated),
      for (final s in _loose)
        if (afterKey[s] case final n? when !n.seated) n,
    ].take(kOpenSet).toList();
  }

  /// Redraws the loose seats from [list]. [why]: the edge that draws — for
  /// the S469 O-1 line only (`S469-RCA-TARNVERKEHR.md`), it decides nothing.
  void draw(List<Neighbour> list, DateTime now,
      [math.Random? random, String why = '?']) {
    final z = random ?? _random;
    final ranks = [for (var r = 0; r < 4; r++) <Neighbour>[]];
    for (final n in list) {
      if (!n.seated) ranks[_rank(n, now)].add(n);
    }
    for (final r in ranks) {
      r.shuffle(z);
    }
    final places = kOpenSet - list.where((n) => n.seated).length;
    _loose = [
      for (final n in ranks.expand((r) => r).take(places)) n.id
    ];
    // O-1: one line per draw, and a draw happens only at an edge (§11.8.8).
    traceNote('open draw ($why): $places loose place(s) from ${ranks[0].length} '
        'answering, ${ranks[1].length} confirmed, ${ranks[2].length} stale and '
        '${ranks[3].length} silent candidate(s), ${list.length} in the list');
  }
}
