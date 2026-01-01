/// The recipient of lane 3 (§9.4 "Lane 3, collection"): asks the holders
/// the announcement names, opens what comes back and assembles the object.
///
/// `0x54` goes to each named holder when [BulkCollector.collect] is called
/// and at the edges of §8.2 (start, network change, the application opened; a
/// new neighbour only where it is a named holder; `node_collect_edge.dart`),
/// repeated to a silent holder by the transport (§11.3a, `bulk_collect_ask.dart`).
/// ROUNDS (S398-W1, §11.3 pattern): a holder ends every pass with a `0x55` ("end of pass", `bulk_piece.dart`).
/// When EVERY named holder has ended the round (end of pass or "nothing here") and the object is still open,
/// the collector asks again at once for the open stripes (`bulk_want.dart`, S407
/// M-3). After [kCollectRoundsAtMost] rounds without a new stripe it fails
/// "incomplete (x of y stripes)". A holder that answered without an end of pass leaves the round open — the next
/// edge asks again. One whose address FAILED (§11.3a) holds up nobody: the rounds go on with the others, and where
/// they bring no new stripe the layer above learns it once (`onStalled`, §9.3: it asks the sender) while the
/// collection stays open; the next edge asks every holder ([BulkCollection.roundNext]).
/// Packets, never a clock of its own. RATE (S457 F-6 stage 2): marks to a holder that sent a head (`bulk_rate.dart`).
/// A piece opens under `HKDF(K_T, "bulk/seal")` or is discarded; seven per
/// stripe assemble the object, checked against the announced SHA-256.
/// ONE COLLECTOR PER IDENTITY (S401; §4.5.3, §21.4.1): callbacks and opened
/// blocks in THAT identity's folder; two identities collect a `K_T` each.
/// RESTART (S398-W1, S401): complete stripes survive — encrypted chunks
/// ([BulkDisk.openedAppend]), at least [kOpenedChunkStripes] stripes or
/// 1/32 of the object, and at every end of a pass. WHICH collections are
/// open does NOT stand here: the layer above keeps them in the store of
/// the identity — the one source — and hands each over again with
/// [collect]; only then is it open here, takes what its chunks hold and
/// asks for its open stripes. [stash] keeps the pieces of a fallen-back
/// stream (§17.6) or says it cannot (S407-N4, `stream_receive.dart`).
///
/// BOUNDS (§20.2): [kCollectionsAtMost] open collections per identity (one
/// more evicts the oldest, "displaced"); older than `TTL_media` fails at
/// the next edge; every named holder "nothing here" fails at once; opened
/// blocks on disk at most [kOpenedOnDiskAtMost] (256 MiB) per device;
/// beyond it stripes stay in memory till a restart, a stash is refused.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/bulk_collect_ask.dart';
import 'package:mycelium/bulk_collection.dart';
import 'package:mycelium/bulk_disk.dart';
import 'package:mycelium/bulk_piece.dart';
import 'package:mycelium/bulk_rate.dart' show bulkPieceHeard, bulkRateHeard;
import 'package:mycelium/bulk_want.dart' show WantedSpeakers, collectWantedPacket;
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/silence.dart' show Silence;
import 'package:mycelium/media.dart'
    show kBlock, kPiecesPerStripe, kStripeWidth, objectFromPieces;

/// The callback types live in `bulk_collection.dart`; callers import this.
export 'package:mycelium/bulk_collection.dart'
    show OnBulkObject, OnBulkFailure, OnBulkProgress;

const int kCollectionsAtMost = 32; // open at once
const int kCollectRoundsAtMost = 3; // without a new stripe: "incomplete"
const int kOpenedOnDiskAtMost = 256 << 20; // opened blocks, per device
const int kOpenedChunkStripes = 64; // complete stripes per chunk, at least

class BulkCollector {
  final void Function(Uint8List packet, CardAddress to) _send;
  final BulkDisk? _disk;
  final void Function(String)? report;

  /// Opened blocks the other identities of this device have on disk — the
  /// bound [kOpenedOnDiskAtMost] holds for the device.
  final int Function()? _others;

  /// Pieces that arrived over the wire, all collections (statistics).
  int piecesReceived = 0;

  final Map<String, BulkCollection> _open = {};
  final WantedSpeakers _speakers = WantedSpeakers(); // older 4.2 holders
  int _onDisk = 0;

  /// [disk]: the folder of THIS identity under its key. Nothing is open
  /// after construction — see RESTART in the header.
  final Silence silence; // §11.3a for the round's `0x54` — the node's

  BulkCollector({
    required void Function(Uint8List packet, CardAddress to) send,
    BulkDisk? disk,
    int Function()? othersOnDisk,
    this.report,
    Silence? silence,
  })  : _send = send,
        silence = silence ?? Silence(),
        _disk = disk,
        _others = othersOnDisk {
    _disk?.openedOrphansDrop(const [], kTtlMedia);
    _onDisk = _disk?.openedBytes() ?? 0;
  }

  int get openCollections => _open.length;

  int get openedOnDisk => _onDisk; // bytes of opened blocks, this identity

  bool _full(int stripes) =>
      (_others?.call() ?? 0) + _onDisk + stripes * kPiecesPerStripe * (kBlock + 1) >
      kOpenedOnDiskAtMost;

  /// The layer above names every transfer its store still knows ([tags]);
  /// opened blocks of any other go NOW. The store is the one source for
  /// what is open (S401): a block without an entry there belongs to nothing.
  void keepOnly(Iterable<Uint8List> tags) {
    _disk?.openedOrphansDrop(
        [...tags, for (final c in _open.values) c.tag], Duration.zero);
    _onDisk = _disk?.openedBytes() ?? 0;
  }

  /// The identity left the host (deregistered): nothing is asked, taken or
  /// reported for it any more. Its chunks stay where they are — they go
  /// with its folder, or serve it when it registers again.
  void close() => _open.clear();

  /// Starts collecting the object of [transferKey] from [holders] (at most
  /// eleven) and asks every holder NOW; again for the same transfer it
  /// replaces the callbacks and asks again. Returns the identifier.
  /// [seed]: blocks a fallen-back lane 2 attempt opened (§17.6), taken with
  /// what [stash] kept on disk; complete — assembled after this returned.
  /// [started]: when the announcement came — `TTL_media` runs from there,
  /// also across a restart (default: now). [onStalled]: see ROUNDS.
  Uint8List collect({
    required Uint8List transferKey,
    required int length,
    required Uint8List sha256,
    required List<CardAddress> holders,
    OnBulkObject? onObject,
    OnBulkFailure? onFailure,
    OnBulkProgress? progress,
    OnBulkFailure? onStalled,
    Map<int, Map<int, Uint8List>>? seed,
    DateTime? started,
  }) {
    if (transferKey.length != kTransferKeyLength || sha256.length != 32 ||
        length <= 0 || holders.isEmpty) {
      throw ArgumentError('collect: K_T 32 B, SHA-256 32 B, length > 0, '
          'at least one holder');
    }
    final tag = bulkTag(transferKey);
    final k = tagHex(tag);
    final fresh = !_open.containsKey(k);
    final c = _open[k] ??
        BulkCollection(
          transferKey: transferKey,
          length: length,
          sha256: Uint8List.fromList(sha256),
          started: started ?? DateTime.now(),
          holders: holders.take(kHoldersAtMost).toList(),
        );
    c
      ..onObject = onObject ?? c.onObject
      ..onFailure = onFailure ?? c.onFailure
      ..onStalled = onStalled ?? c.onStalled
      ..progress = progress ?? c.progress
      ..holdersNow(holders.take(kHoldersAtMost).toList());
    if (fresh) {
      if (_open.length >= kCollectionsAtMost) {
        _fail(_open.values.first, 'displaced — more than $kCollectionsAtMost '
            'open collections (§20.2)');
      }
      _open[k] = c;
      final kept = _disk?.openedLoad(tag);
      if (kept != null) c.take(kept, save: false);
      if (c.complete > 0) {
        report?.call('Bulk: collection ${c.short} resumed from disk with '
            '${c.complete} of ${c.stripes} stripes');
      }
    }
    if (seed != null) c.take(seed, save: true);
    _persist(c, force: true);
    if (c.complete == c.stripes) {
      scheduleMicrotask(() => _open[k] == c ? _finish(c) : null);
      return tag;
    }
    _ask(c);
    return tag;
  }

  /// Keeps [pieces] of a fallen-back stream (§17.6) on disk: into the open
  /// collection, or for the one to come (survives a restart). `false` where
  /// they cannot stay — no disk, or the bound: the stream then names all.
  bool stash(Uint8List tag, Map<int, Map<int, Uint8List>> pieces) {
    final c = _open[tagHex(tag)], disk = _disk;
    if (disk == null || _full(pieces.length + (c?.unsaved.length ?? 0))) {
      report?.call('Bulk: stash ${tagHex(tag).substring(0, 8)} not kept — '
          'no disk, or opened blocks on disk at the bound');
      return false;
    }
    if (c == null) {
      _onDisk += disk.openedAppend(tag, pieces);
      return true;
    }
    if (c.take(pieces, save: true)) {
      scheduleMicrotask(() => _open[tagHex(tag)] == c ? _finish(c) : null);
    }
    _persist(c, force: true);
    return true;
  }

  /// Complete stripes, all stripes, pieces opened, pieces over the wire in
  /// this run; `null` if not open.
  ({int complete, int stripes, int pieces, int received})? status(
      Uint8List tag) {
    final c = _open[tagHex(tag)];
    if (c == null) return null;
    return (
      complete: c.complete,
      stripes: c.stripes,
      pieces: c.per.values.fold(0, (a, m) => a + m.length),
      received: c.received,
    );
  }

  /// Gives a transfer up (user, or the layer above: it ends for good) —
  /// [onFailure] naming what was missing if it is open — and drops what
  /// lies on disk for it: a stash, chunks of a run, what a failure left.
  void abandon(Uint8List tag) {
    final c = _open[tagHex(tag)];
    if (c != null) {
      _fail(c, 'abandoned — ${c.stripes - c.complete} of ${c.stripes} stripes '
          'below $kStripeWidth pieces');
    }
    _disk?.openedDrop(tag);
    _onDisk = _disk?.openedBytes() ?? 0;
  }

  /// Stripes complete on disk for [tag] — what a collection would take.
  Set<int> held(Uint8List tag) => {
        for (final e in (_disk?.openedLoad(tag) ?? const {}).entries)
          if (e.value.length >= kStripeWidth) e.key,
      };

  /// The edge (§8.2): every open collection asks its holders once. [fresh]: the edge "a new neighbour" — only
  /// the collections one of these is a holder of; the rounds of every other one go on undisturbed (§9.4).
  void ask([List<CardAddress>? fresh]) {
    final limit = DateTime.now().subtract(kTtlMedia);
    for (final c in _open.values.toList()) {
      if (c.started.isBefore(limit)) {
        _fail(c, 'expired — older than TTL_media');
      } else if (fresh == null || c.names(fresh)) {
        c.rounds = 0; // an edge is a fresh start of the rounds
        _ask(c);
      }
    }
  }

  /// A round, from the first open stripe on: every named holder, or, [again]
  /// within an edge, every one whose address has not failed since it.
  void _ask(BulkCollection c, {bool again = false}) {
    if (!again) c.silent.clear();
    c
      ..nothing.clear()
      ..ended.clear()
      ..roundStart = c.complete;
    final open = [ // by name, not "from the first open one on" (S407 M-3)
      for (var s = 0; s < c.stripes; s++) if ((c.per[s]?.length ?? 0) < kStripeWidth) s
    ];
    final from = open.isEmpty ? c.stripes : open.first;
    report?.call('Bulk: collection ${c.short} asks ${c.asking.length} '
        'holder(s) from stripe $from (${c.complete} of ${c.stripes} complete, '
        '${open.length} open, round ${c.rounds + 1})');
    // §11.3a repeats; an older 4.2 holder: from-stripe form (`bulk_want.dart`); the sign: marks (`bulk_rate.dart`).
    bulkAskRound(silence, c, collectWantedPacket(c.tag, open, c.stripes, marks: true),
        collectPacket(c.tag, from), _speakers, _send, report, (h) {
      if (_open[tagHex(c.tag)] != c) return; // closed meanwhile ([close])
      c.silent.add('$h');
      _roundEnd(c);
    });
  }

  void receive(Uint8List p, CardAddress from) {
    if (p.isEmpty || bulkRateHeard(p, from, (t) => _open[tagHex(t)], _send)) return;
    final n = readNothingHere(p);
    if (n != null) return _nothingOrEnd(n, from);
    final x = readPiece(p);
    final c = x == null ? null : _open[tagHex(x.tag)];
    if (x == null || c == null) return;
    if (x.stripe >= c.stripes || x.no >= kPiecesPerStripe) return;
    bulkPieceHeard(c, from); // the round's answer; a mark every 64 after a head
    c.received++;
    piecesReceived++;
    final there = c.per[x.stripe] ??= {};
    if (there.length >= kStripeWidth || there.containsKey(x.no)) return;
    final block = pieceOpen(c.seal, c.tag, x.stripe, x.no, x.sealed);
    if (block == null) {
      report?.call('Bulk: piece ${x.stripe}/${x.no} of ${c.short} '
          'does not open — discarded');
      return;
    }
    there[x.no] = block;
    c.fromHolder['$from'] = (c.fromHolder['$from'] ?? 0) + 1;
    // S437 N-05: every seventh piece that counts is one stripe more held.
    if (++c.usable % kStripeWidth == 0) c.progress?.call(c.tag, c.usable ~/ kStripeWidth, c.stripes);
    if (there.length < kStripeWidth) return;
    c.complete++;
    c.unsaved.add(x.stripe);
    _persist(c);
    final d = c.complete * 10 ~/ c.stripes;
    if (d > c.decile && c.complete < c.stripes) {
      c.decile = d;
      report?.call('Bulk: collection ${c.short}: ${c.complete} of ${c.stripes} '
          'stripes, pieces per holder ${c.fromHolder}');
    }
    if (c.complete == c.stripes) _finish(c);
  }

  void _nothingOrEnd(({Uint8List tag, bool ended, int sent}) n, CardAddress from) {
    final c = _open[tagHex(n.tag)];
    if (c == null) return;
    bulkHeard(c, from);
    bulkEnded(c, from); // this round: done (end of pass or nothing here)
    if (!n.ended) {
      c.nothing.add('$from');
      if (c.holders.every((h) => c.nothing.contains('$h'))) {
        return _fail(c, 'none of the ${c.holders.length} named '
            'holders holds anything');
      }
    } else {
      report?.call('Bulk: collection ${c.short}: $from ended its pass with '
          '${n.sent} piece(s); ${c.complete} of ${c.stripes} stripes');
      _persist(c, force: true);
    }
    _roundEnd(c);
  }

  /// Goes on where the round of [c] is over and stripes are still open.
  void _roundEnd(BulkCollection c) {
    final next = c.roundNext(kCollectRoundsAtMost);
    if (next == RoundNext.wait) return;
    if (next == RoundNext.again) return _ask(c, again: true);
    final why = 'incomplete (${c.complete} of ${c.stripes} stripes) — '
        '${c.rounds} rounds without a new stripe';
    if (next == RoundNext.incomplete) return _fail(c, why);
    c.stalled = true;
    _persist(c, force: true); // the layer above asks for what is not on disk
    report?.call('Bulk: collection ${c.short} stands still — $why, no answer '
        'from ${c.silent.join(', ')}; it stays open');
    c.onStalled?.call(c.tag, '$why, ${c.silent.length} holder(s) do not answer');
  }

  /// Complete stripes to disk: in chunks, or everything with [force].
  void _persist(BulkCollection c, {bool force = false}) {
    final disk = _disk;
    if (disk == null || c.unsaved.isEmpty) return;
    if (!force && c.unsaved.length < max(kOpenedChunkStripes, c.stripes ~/ 32)) {
      return;
    }
    if (_full(c.unsaved.length)) {
      report?.call('Bulk: collection ${c.short}: ${c.unsaved.length} stripe(s) '
          'stay in memory — opened blocks on disk at the bound');
      c.unsaved.clear();
      return;
    }
    _onDisk += disk.openedAppend(c.tag, {for (final s in c.unsaved) s: c.per[s]!});
    c.unsaved.clear();
  }

  void _finish(BulkCollection c) {
    _remove(c);
    final Uint8List object;
    try {
      object = objectFromPieces(c.per, c.length);
    } on Object catch (e) {
      return c.onFailure?.call(c.tag, 'assembly failed: $e');
    }
    final sum = SodiumFFI().sha256(object);
    for (var i = 0; i < 32; i++) {
      if (sum[i] != c.sha256[i]) {
        return c.onFailure
            ?.call(c.tag, 'SHA-256 does not match the announcement');
      }
    }
    report?.call('Bulk: collected ${c.short}: ${c.stripes} stripes, '
        '${c.received} piece(s) over the wire in this run, per holder '
        '${c.fromHolder}, ${DateTime.now().difference(c.began).inMilliseconds} ms');
    c.onObject?.call(c.tag, object);
  }

  /// [c] ends without its object; what it opened STAYS on disk — the
  /// layer above ends the transfer ([abandon]) or goes on (S407-N4, D-34).
  void _fail(BulkCollection c, String why) {
    _persist(c, force: true);
    _remove(c, drop: false);
    report?.call('Bulk: collection ${c.short} failed — $why');
    c.onFailure?.call(c.tag, why);
  }

  void _remove(BulkCollection c, {bool drop = true}) {
    if (_open.remove(tagHex(c.tag)) == null) return;
    bulkAskEnd(c);
    if (!drop) return;
    _disk?.openedDrop(c.tag);
    _onDisk = _disk?.openedBytes() ?? 0;
  }
}
