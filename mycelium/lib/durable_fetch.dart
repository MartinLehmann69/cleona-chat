/// Fetching a durable object from the node that named it (v4_2 §16.0
/// "Fetching is an event, never a clock", §11.5 `0x92`–`0x94`). S407 SK-1.
///
/// **The procedure is the update's (§26.6.1), reused, not invented.** The
/// object comes in fountain blocks (`lib/core/fountain/`), one request
/// names the object and never a block, the next request follows the end
/// of the previous answer, and the bookkeeping of one run — the quiet gap
/// that ends an answer (§11.3), the count of answers without a new block,
/// the upper bound per holder — is [UpdateRun] of `update_run.dart`. What
/// differs from the update is named:
/// * the request names the identifier (20 B) and, after the first answer,
///   the number of blocks already taken in (the "fountain state" of §11.5);
/// * a request that stays without an answer has failed ([DurableAsk]; the
///   repeats on silence belong to the transport alone, §11.3a); then, after
///   three answers without a new block, or at `0x94` the run fails and the
///   namer is written off for the day (§16.0) — the caller does that, this
///   file reports it;
/// * there is ONE namer per run: an object is fetched only from the node
///   that named it (§16.0).
///
/// One run per namer at a time; what that namer named further waits in its
/// queue. An identifier already being fetched from one namer is not fetched
/// from a second.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:cleona/core/fountain/fountain_block.dart';
import 'package:cleona/core/fountain/fountain_decoder.dart';
import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/durable_ask.dart';
import 'package:mycelium/durable_attestation.dart';
import 'package:mycelium/durable_id.dart';
import 'package:mycelium/durable_packets.dart';
import 'package:mycelium/durable_stock.dart' show DurableOpenPart;
import 'package:mycelium/durable_trace.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/silence.dart' show Silence;
import 'package:mycelium/split.dart' show SendEnd;
import 'package:mycelium/update_run.dart';

typedef DurableSend = Future<SendEnd> Function(Uint8List packet, CardAddress to);

/// The most source blocks an object of [kDurableObjectAtMost] has.
final int kDurableBlocksAtMost =
    FountainBlock.sourceBlockCount(kDurableObjectAtMost);

String nodeKey(CardAddress a) =>
    '${InternetAddress.fromRawAddress(a.address).address}:${a.port}';

/// [nodeKey] back to an address, or `null` for a malformed entry (the
/// capable nodes the application kept across a restart, `durable_node.dart`).
CardAddress? nodeKeyParse(String k) {
  final i = k.lastIndexOf(':');
  final ip = i <= 0 ? null : InternetAddress.tryParse(k.substring(0, i));
  final port = i <= 0 ? null : int.tryParse(k.substring(i + 1));
  if (ip == null || port == null || port < 1 || port > 0xFFFF) return null;
  return CardAddress(Uint8List.fromList(ip.rawAddress), port);
}

class _Run {
  final DurableId id;
  final CardAddress namer;

  /// Only the open part (`0x9A` → `0x9B`, [DurableOpenPart]).
  final bool open;

  /// Fetched at an edge from a node that named nothing (S459 AW-1 a): its
  /// `0x94` writes nobody off ([DurableFetcher.want]).
  final bool atEdge;
  final UpdateRun run = UpdateRun(const [], kDurableBlocksAtMost);
  FountainDecoder? decoder;
  DurableAsk? ask;
  Timer? quiet;
  _Run(this.id, this.namer, {this.open = false, this.atEdge = false});

  bool matches(FountainBlock b) =>
      FountainBlock.sameObject(b.objectId, id.hash.sublist(0, kFountainObjectIdBytes));

  void stop() {
    ask?.cancel();
    quiet?.cancel();
  }
}

class DurableFetcher {
  final DurableSend send;

  /// The node's silence rule (§11.3a, `node_silence.dart`).
  final Silence silence;
  final void Function(String) report;

  /// A complete object whose hash matches its identifier, with the
  /// attestations and the appendix it came with (moderation channel, §16.0,
  /// §16.5; unchecked; `durable_appendix.dart`).
  final void Function(DurableId id, Uint8List object, CardAddress namer,
      List<DurableAttestation> attestations, Uint8List? appendix) onObject;

  /// A run failed: the namer is written off for the day (§16.0).
  final void Function(CardAddress namer, String why) onFailed;

  /// The stock's open parts (recovery channel, S448 P2b), or `null`.
  final DurableOpenPart? openPart;

  final Map<String, _Run> _runs = {};
  final Map<String, Queue<DurableId>> _queues = {};
  final Set<String> _wanted = {};

  /// Identifiers wanted at an edge, not on a naming (S459 AW-1 a).
  final Set<String> _atEdge = {};

  /// Diagnostics.
  int fetched = 0;
  int failed = 0;
  int requests = 0;

  DurableFetcher(
      {required this.send,
      required this.silence,
      required this.report,
      required this.onObject,
      required this.onFailed,
      this.openPart});

  /// Whether [id] is being fetched or waits to be.
  bool wanted(DurableId id) => _wanted.contains(id.key);

  /// Fetch [id] from [namer] — at once if no run with it is going.
  /// [atEdge]: [namer] named nothing, it answered "same" at an edge (§16.0,
  /// S459 AW-1 a); its `0x94` then ends the run without writing it off.
  void want(DurableId id, CardAddress namer, {bool atEdge = false}) {
    if (!_wanted.add(id.key)) return;
    if (atEdge) _atEdge.add(id.key);
    final k = nodeKey(namer);
    (_queues[k] ??= Queue()).add(id);
    if (!_runs.containsKey(k)) _next(namer);
  }

  void _next(CardAddress namer) {
    final k = nodeKey(namer);
    final q = _queues[k];
    if (q == null || q.isEmpty) {
      _queues.remove(k);
      return;
    }
    final id = q.removeFirst();
    final r = _Run(id, namer,
        open: openPart?.fetchOpenPart(id) ?? false,
        atEdge: _atEdge.remove(id.key));
    _runs[k] = r;
    _request(r);
  }

  void _request(_Run r) {
    r.run.roundStart();
    requests++;
    final received = r.decoder?.blocksAccepted;
    // The namer named the identifier: it showed the capability (§16.0), so
    // its silence counts against its address (§11.3a). `0x9A` therefore goes
    // only to a node that showed the identifier's channel.
    r.ask = DurableAsk(
        silence,
        r.namer,
        () => send(
            r.open
                ? openFetchPacket(r.id)
                : fetchPacket(r.id, received: received),
            r.namer),
        // Fetching writes a namer off for the day either way (§16.0).
        (why, _) => _fail(r, why),
        what: r.open ? 'durable open-part fetch 0x9A' : 'durable fetch 0x92')
      ..start();
  }

  /// `0x93`, `0x94` and `0x9B` from [from].
  void receive(Uint8List p, CardAddress from) {
    final r = _runs[nodeKey(from)];
    if (r == null) return;
    if (p[0] == kinds.kDurableNotHeld) {
      final id = notHeldRead(p);
      if (id == null || id != r.id) return;
      if (r.atEdge) return _notHeldAtEdge(r);
      _fail(r, 'not held there (0x94)');
      return;
    }
    if (p[0] == kinds.kDurableOpenPart) return _openPart(r, p);
    final block = r.open ? null : durablePieceRead(p);
    if (block == null || !r.matches(block)) return;
    r.ask?.answered();
    if (block.objectLength > durableCarriedAtMost(r.id.channel)) {
      _fail(r, 'object of ${block.objectLength} B');
      return;
    }
    final d = r.decoder ??= FountainDecoder(
        objectId: block.objectId, objectLength: block.objectLength);
    final o = d.offer(block);
    r.run.piece(
        fresh: o != FountainOffer.duplicate && o != FountainOffer.foreign);
    if (d.isComplete) return _complete(r);
    if (r.run.piecesFromHolder > r.run.upperLimitPerHolder) {
      _fail(r, 'no object after ${r.run.piecesFromHolder} blocks');
      return;
    }
    r.quiet?.cancel();
    r.quiet = Timer(r.run.gap(), () => _answerEnded(r));
  }

  /// §11.3: the quiet gap ended the answer. Three answers without a new
  /// block end the run (§16.0), otherwise the next request follows.
  void _answerEnded(_Run r) {
    if (_runs[nodeKey(r.namer)] != r) return;
    if (r.run.newInRound == 0 && ++r.run.emptyAnswers >= kEmptyAnswersPerHolder) {
      _fail(r, '$kEmptyAnswersPerHolder answers without a new block');
      return;
    }
    _request(r);
  }

  void _complete(_Run r) {
    r.stop();
    final data = r.decoder!.takeObject()!;
    // The moderation channel hands the object out in its attestation
    // envelope (§16.0); the hash is that of the signed object inside.
    final env = durableCarriesAttestations(r.id.channel)
        ? attestationEnvelopeRead(data)
        : (attestations: const <DurableAttestation>[], object: data, appendix: null);
    if (env == null || !_same(objectHash(env.object), r.id.hash)) {
      _fail(r, 'object does not match its identifier');
      return;
    }
    final object = env.object;
    _end(r);
    fetched++;
    durableTraceFetched(report, r.id, r.namer, object.length);
    onObject(r.id, object, r.namer, env.attestations, env.appendix);
    _next(r.namer);
  }

  /// `0x9B` for an open-part run: one packet is the whole answer. When the
  /// stock then wants the whole object (a tag that matches, §13.4.6), it is
  /// fetched from the same namer next; otherwise the namer's queue goes on.
  void _openPart(_Run r, Uint8List p) {
    final a = openPartRead(p);
    if (!r.open || a == null || a.id != r.id) return;
    r.ask?.answered();
    r.stop();
    _end(r);
    fetched++;
    report('Durable: open part of ${r.id} from ${nodeKey(r.namer)}, '
        '${a.open.length} B');
    final whole =
        openPart?.offerOpenPart(r.id, a.open, fromNode: nodeKey(r.namer)) ??
            false;
    if (whole) {
      want(r.id, r.namer);
    } else {
      _next(r.namer);
    }
  }

  void _fail(_Run r, String why) {
    r.stop();
    if (_runs[nodeKey(r.namer)] != r) return;
    _end(r);
    failed++;
    report('Durable: fetch of ${r.id} from ${nodeKey(r.namer)} failed — $why');
    // Written off for the day: what it named further counts for nothing.
    for (final id in _queues.remove(nodeKey(r.namer)) ?? Queue<DurableId>()) {
      _wanted.remove(id.key);
      _atEdge.remove(id.key);
    }
    onFailed(r.namer, why);
  }

  /// S459 AW-1 a: `0x94` to a fetch at an edge. The node named nothing — it
  /// answered "same", and equal roots cover what it rejected or does not
  /// hold — so it is not written off; what waits for it goes on.
  void _notHeldAtEdge(_Run r) {
    r.stop();
    if (_runs[nodeKey(r.namer)] != r) return;
    _end(r);
    failed++;
    report('Durable: fetch at an edge of ${r.id} from ${nodeKey(r.namer)} '
        '— not held there (0x94), not written off');
    _next(r.namer);
  }

  void _end(_Run r) {
    _runs.remove(nodeKey(r.namer));
    _wanted.remove(r.id.key);
  }

  void stop() {
    for (final r in _runs.values) {
      r.stop();
    }
    _runs.clear();
    _queues.clear();
    _wanted.clear();
    _atEdge.clear();
  }
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}
