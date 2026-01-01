/// The two questions of the durable-object class (v4_2 §16.0 "The stock at
/// an edge", §16.7 "Before a deposit the device asks"; `0x95`–`0x98`).
/// S407 SK-1.
///
/// **The stock at an edge.** At start, on a network change, when a new
/// neighbour is found ([DurableNode.edge], called by the application at
/// exactly these three edges) and when the user opens a channel
/// ([DurableNode.channelOpened]), a node asks each OPEN neighbour (at most
/// four, §11.8.8) that has shown the capability — never a remembered
/// capable node outside the open set (S429 G-3); an opening also asks, within
/// the four, the open neighbours not yet asked about the channel in this run
/// (`durable_opening.dart`, S469 BL-1): "identifiers of channel K since T"
/// with its own state root. Agreeing roots give one packet, "same"; otherwise
/// the list, and the node fetches what it lacks from the answerer. At an edge
/// the node asks for every channel it holds and fetches; for every channel
/// it only reads (a phone) it learns the identifiers and hands them to the
/// application as new without fetching (§16.7); on opening it fetches that
/// channel. A node that knows no capable neighbour keeps the edge pending
/// and asks when the first one shows itself; the capable nodes are kept by
/// the application across a restart (`DurableStock.rememberedCapable`).
///
/// **The fingerprint question:** `durable_fingerprint.dart`.
///
/// Each question is a request of the transport ([DurableAsk] →
/// `Silence.ask`): it is repeated on silence and its address fails there
/// (§11.3a, S427 RF-3), nothing here repeats or times. A question the node
/// took and left unanswered marks it as failed only if it never showed the
/// capability (§16.0 "Older 4.2 versions", `DurableNode.failed`, S424 F-9);
/// a capable node that stayed silent, and one the question never reached
/// (handshake unanswered), is skipped only until the next edge or opening
/// (S420, BL-2). Either way the question goes to the next capable open
/// neighbour.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/durable_ask.dart';
import 'package:mycelium/durable_attestation.dart' show durableCarriesAttestations;
import 'package:mycelium/durable_channel_capability.dart'
    show DurableNodeChannels;
import 'package:mycelium/durable_deposit.dart' show kStockAskOpenAtMost;
import 'package:mycelium/durable_fetch.dart' show nodeKey;
import 'package:mycelium/durable_fingerprint.dart';
import 'package:mycelium/durable_node.dart';
import 'package:mycelium/durable_opening.dart';
import 'package:mycelium/durable_packets.dart';
import 'package:mycelium/durable_serve.dart' show stateRootOf;
import 'package:mycelium/durable_stock.dart';
import 'package:mycelium/durable_trace.dart';
import 'package:mycelium/durable_verification.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/node_silence.dart' show NodeSilence;

/// The stock question as the transport's line names it (`Silence: …`).
const String _stockWhat = 'durable stock question 0x95';

/// What the edge needs of a stock whose channel carries attestations (§16.0
/// "From the cover stream", S459 AW-1 a). Optional, like `DurableAttesting`.
abstract interface class DurableOwnLacking {
  /// The objects of [channel] this device built (a registration, a report or
  /// a case; never its vote), known only from the cover stream and still
  /// without an attestation under another witness key.
  List<DurableId> ownLacking(int channel);
}

class DurableQuestions {
  final DurableNode d;

  /// Running stock questions by channel: the node asked, the request, and
  /// whether the answer is fetched (held channel, or the user opened it) or
  /// only learned (a read channel at an edge, §16.7).
  final Map<int, (CardAddress, DurableAsk, bool)> _stock = {};

  /// When a read channel last learned its list — the next edge asks only
  /// since then. Memory only; after a restart it asks from the beginning.
  final Map<int, DateTime> _learnedAt = {};
  final DurableFingerprints _prints;
  bool _edgePending = false;

  /// The nodes the running questions went to (D73B-2, `durable_node.dart`).
  Iterable<CardAddress> get askedAt => [
        for (final s in _stock.values) s.$1,
        for (final s in _spread.values) s.$1,
        ..._prints.askedAt,
      ];

  /// Capable nodes a stock question did not reach since the last edge or
  /// opening: skipped by [ask] until then, so a failed question does not
  /// go to the same node again at once, and the capability memory stays.
  final Set<String> _unreached = {};
  bool unreached(String k) => _unreached.contains(k); // [oneAddressEach]

  /// Diagnostics.
  int stockAsked = 0;
  int sameAnswers = 0;

  /// §25.8 class state and verification state, from the answers below.
  final DurableVerification verification = DurableVerification();

  /// Whom an opening asks beside the capable ones (§16.0, S469 BL-1).
  final DurableOpenings openings;

  DurableQuestions(this.d)
      : openings = DurableOpenings(d),
        _prints = DurableFingerprints(d);

  /// An edge of §16.0 (start, network change; D-205), called by the
  /// application: held channels are asked and fetched, read channels (a
  /// phone) only learned. [answered]: the channel whose answer released this
  /// edge ([capableKnown]) — its question is answered and counted already.
  void edge([int? answered]) {
    _unreached.clear();
    if (answered == null) verification.edge();
    if (d.capableNodes.isEmpty) {
      _edgePending = true;
      durableTraceEdge(d.report, 'kept back — no capable node known');
      return;
    }
    final held = d.stock.heldChannels();
    durableTraceEdge(d.report, '— ${d.capableNodes.length} capable node(s), '
        'held ch=${held.join(',')}, read ch=${d.stock.readChannels().join(',')}');
    for (final c in held) {
      if (c == answered) continue;
      openings.end(c);
      ask(c, fetch: true);
      _spreadAsk(c);
    }
    for (final c in d.stock.readChannels()) {
      if (held.contains(c) || c == answered) continue;
      openings.end(c);
      ask(c, fetch: false);
    }
  }

  /// The first capable node ([who]) became known.
  void capableKnown([CardAddress? who]) {
    // Only when it releases something — otherwise it is idle (§16.7).
    if (_edgePending || _openPending.isNotEmpty) {
      durableTraceEdge(d.report, 'first capable node ${who == null ? '-' : nodeKey(who)} — '
          'edge kept back: $_edgePending, opened channels waiting: ${_openPending.length}');
    }
    final opened = List.of(_openPending);
    _openPending.clear();
    for (final c in opened) {
      openings.end(c);
      scheduleMicrotask(() => ask(c, fetch: true));
    }
    if (!_edgePending) return;
    _edgePending = false;
    final answered = _answering;
    scheduleMicrotask(() => edge(answered));
  }

  /// The channel of the stock answer being taken in ([receive]).
  int? _answering;

  /// Channels the user opened while no capable node was known.
  final Set<int> _openPending = {};

  /// The user opened [channel] — an edge for every capable node, and for the
  /// open neighbours not yet asked about it in this run (§16.0).
  void opened(int channel) {
    _unreached.clear();
    openings.begin(channel);
    ask(channel, fetch: true);
    _spreadAsk(channel);
  }

  /// D-207 (§16.0 "The stock at an edge"): open neighbour [to] showed [channel] first in the run —
  /// asked about it then as well, unless it is answering such a question or one runs to it.
  void firstShown(int channel, CardAddress to) {
    final k = nodeKey(to), held = d.stock.heldChannels().contains(channel);
    final skip = _answering == channel || _askedNow(channel).contains(k) ||
        !d.openNodeKeys().contains(k) || !held && !d.stock.readChannels().contains(channel);
    if (skip) return;
    durableTraceEdge(d.report, 'first shown ch=$channel by $k');
    _askFurther(channel, to, fetch: held);
  }

  /// S426 V3 (§16.0 "each of its open neighbours"): further stock questions —
  /// channel and node → the running question, and whether it is fetched.
  final Map<String, (CardAddress, DurableAsk, bool)> _spread = {};

  /// Asks every OTHER open neighbour that has shown the capability (at most
  /// [kStockAskOpenAtMost] together with the question of [ask]) — the
  /// anti-entropy half of epidemic dissemination: with one neighbour per
  /// edge, an object that neighbour lacks stays hidden from this node. One
  /// packet each, and one back when the roots agree. A silent one is simply
  /// not asked again before the next edge; [ask] keeps its own fallback.
  /// At an opening the neighbours not yet asked in this run follow.
  void _spreadAsk(int channel) {
    final primary = _stock[channel]?.$1;
    final open = d.openNodeKeys();
    final before = _askedNow(channel);
    final opening = openings.runs(channel);
    final taken = openings.taken(channel, before);
    var asked = opening ? taken.length : (primary == null ? 0 : 1);
    void further(CardAddress to) {
      if (asked >= kStockAskOpenAtMost) return;
      asked++;
      _askFurther(channel, to);
    }

    for (final to in d.caps.askable(channel, d.capableNodes)) {
      final k = nodeKey(to);
      if (primary != null && nodeKey(primary) == k) continue;
      if (!open.contains(k) || _unreached.contains(k)) continue;
      if (taken.contains(k) || _spread.containsKey('$channel|$k')) continue;
      further(to);
    }
    if (opening) {
      openings.untried(channel, {..._unreached, ...taken, ..._askedNow(channel)})
          .forEach(further);
    }
    durableTraceOpenSkip(d.report, channel, 'spread', open, d.caps.askable(channel, d.capableNodes),
        _unreached, runs: before, now: _askedNow(channel).difference(before),
        silent: openings.silent(channel));
  }

  void _askFurther(int channel, CardAddress to, {bool fetch = true}) {
    final k = nodeKey(to), key = '$channel|$k';
    final since = _since(channel, fetch);
    final p = stockAskPacket(channel, since, stateRootOf(d.stock, channel));
    final a = DurableAsk(d.node.silence, to, () => d.send(p, to),
        (why, reached) {
      _spread.remove(key);
      _unreached.add(k);
      // S442 B1: reached and silent about a channel it never showed — an
      // older 4.2 version, not asked about the channel again (§16.0).
      if (reached) d.caps.failed(channel, k);
      d.report('Durable: stock question to $k failed — $why');
      if (openings.unanswered(channel, k, reached: reached)) {
        ask(channel, fetch: true);
        _spreadAsk(channel);
      }
    }, evidence: d.isCapableFor(channel, k), what: _stockWhat);
    _spread[key] = (to, a, fetch);
    openings.asked(channel, to);
    stockAsked++;
    a.start();
    durableTraceStockAsk(d.report, channel, to, since: since, fetch: fetch);
  }

  /// T: newest held identifier, else from the beginning — a read channel at an edge since it last learned.
  int _since(int channel, bool fetch) {
    final held = d.stock.held(channel), learned = _learnedAt[channel];
    if (held.isNotEmpty) return held.first.ageHours;
    return fetch || learned == null
        ? kSinceBeginning
        : DateTime.now().difference(learned).inHours + 1;
  }

  /// The nodes a stock question of [channel] runs to.
  Set<String> _askedNow(int channel) => {
        if (_stock[channel] case final s?) nodeKey(s.$1),
        for (final e in _spread.entries) if (e.key.startsWith('$channel|')) nodeKey(e.value.$1),
      };

  /// "Identifiers of channel [channel] since T" to the most recent capable
  /// OPEN neighbour — unless such a question for [channel] is already
  /// running. §16.0 "asks each of its open neighbours (§11.8.8, at most
  /// four) that has named an identifier or answered such a question
  /// before" (D-126 V3): never a remembered capable node outside the open
  /// set, so never an address the neighbourhood removed, and the fallback
  /// after a failure stays inside the open set too (S429 G-3).
  void ask(int channel, {required bool fetch}) {
    final running = _stock[channel];
    if (running != null) {
      // An opening during a learning question: its answer is fetched.
      if (fetch && !running.$3) _stock[channel] = (running.$1, running.$2, true);
      return;
    }
    // S442 B1: for a channel with its own capability the nodes that showed
    // it first, then the untried ones, never one locked out for it.
    final capable = d.caps.askable(channel, d.capableNodes);
    final open = d.openNodeKeys();
    // Never a node a question runs to already; at an opening nobody is asked
    // twice, and four at most (S469 BL-1).
    final runs = _askedNow(channel), taken = openings.taken(channel, runs);
    final to = taken.length >= kStockAskOpenAtMost ? null : capable.where((c) {
      final k = nodeKey(c);
      return open.contains(k) &&
          !_unreached.contains(k) && !runs.contains(k) && !taken.contains(k);
    }).firstOrNull;
    durableTraceOpenSkip(d.report, channel, 'ask', open, capable, _unreached,
        runs: _askedNow(channel), now: {if (to != null) nodeKey(to)}); // S469 BL-1 M-1
    // Capable nodes exist, but none is an open neighbour reached since the
    // last edge (or, for a channel of its own, none is left that has not
    // refused it): the next edge or opening asks again (§16.0, no clock).
    if (to == null && d.capableNodes.isNotEmpty) return;
    if (to == null) {
      durableTraceStockAsk(d.report, channel, null);
      if (fetch && !d.stock.heldChannels().contains(channel)) {
        _openPending.add(channel);
      } else {
        _edgePending = true;
      }
      return;
    }
    final since = _since(channel, fetch);
    final p = stockAskPacket(channel, since, stateRootOf(d.stock, channel));
    final a = DurableAsk(d.node.silence, to, () => d.send(p, to),
        (why, reached) {
      final f = _stock.remove(channel)?.$3 ?? fetch;
      d.report('Durable: stock question to ${nodeKey(to)} failed — $why');
      // Locked out only a node that never showed the capability; a capable
      // one, reached or not, is skipped until the next edge (S424 F-9). For
      // a channel of its own the lockout covers that channel (S442 B1).
      if (!(reached && d.failedFor(channel, to))) {
        _unreached.add(nodeKey(to));
      }
      final more = openings.unanswered(channel, nodeKey(to), reached: reached);
      ask(channel, fetch: f); // the next capable open neighbour, if any
      if (more) _spreadAsk(channel);
    }, evidence: d.isCapableFor(channel, nodeKey(to)), what: _stockWhat);
    _stock[channel] = (to, a, fetch);
    openings.asked(channel, to);
    stockAsked++;
    a.start();
    durableTraceStockAsk(d.report, channel, to, since: since, fetch: fetch);
  }

  Future<FingerprintAnswer> fingerprint(int channel, Uint8List fingerprint) =>
      _prints.ask(channel, fingerprint);

  /// `0x96` and `0x98`.
  void receive(Uint8List p, CardAddress from) {
    if (p[0] == kinds.kDurableStockAnswer) {
      final a = stockAnswerRead(p);
      if (a == null) return;
      final run = _stock[a.channel];
      final bool fetch;
      if (run != null && nodeKey(run.$1) == nodeKey(from)) {
        run.$2.answered();
        _stock.remove(a.channel);
        fetch = run.$3;
      } else {
        // S426 V3: the answer of a further open neighbour asked at the edge.
        final s = _spread.remove('${a.channel}|${nodeKey(from)}');
        if (s == null) return;
        s.$2.answered();
        fetch = s.$3;
      }
      // The first capable node may be one an opening asked: what waited for
      // it on this channel is answered, no second question (S469 BL-1).
      openings.answered(a.channel, nodeKey(from));
      _openPending.remove(a.channel);
      _answering = a.channel;
      d.capableFor(a.channel, from);
      _answering = null;
      durableTraceStockAnswer(d.report, a.channel, from,
          same: a.same, ids: a.ids.length, named: a.ids, stock: d.stock);
      verification.answer(a.channel, from, same: a.same);
      if (a.same) {
        sameAnswers++;
        // §16.0 "From the cover stream" (S459 AW-1 a, E-23): equal roots — the
        // neighbour holds or knows every own object. A builder whose own
        // object still lacks an attestation under another witness key fetches
        // it once more there, once per answer; no clock, it ends with the
        // first foreign attestation. Its 0x94 writes nobody off.
        final s = d.stock;
        if (fetch && durableCarriesAttestations(a.channel) && s is DurableOwnLacking) {
          for (final id in (s as DurableOwnLacking).ownLacking(a.channel)) {
            d.want(id, from, atEdge: true);
          }
        }
        return;
      }
      if (!fetch) {
        // A read channel at an edge: handed over as new, not fetched (§16.7).
        _learnedAt[a.channel] = DateTime.now();
        final fresh = [
          for (final id in a.ids)
            if (id.channel == a.channel && !d.stock.isHeldOrRejected(id)) id
        ];
        if (fresh.isNotEmpty) d.stock.learned(a.channel, fresh);
        return;
      }
      for (final id in a.ids) {
        if (id.channel == a.channel) d.want(id, from);
      }
      return;
    }
    _prints.receive(p, from);
  }

  void stop() {
    for (final r in _stock.values) {
      r.$2.cancel();
    }
    _stock.clear();
    for (final s in _spread.values) {
      s.$2.cancel();
    }
    _spread.clear();
    _prints.stop();
  }
}
