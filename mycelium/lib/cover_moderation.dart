/// Whole moderation objects in the cover stream — feed-in and bundling
/// (v4_2 §5.5 content byte `0x06` and rule 2, §5.1 "Reducing the empty
/// packets", §16.5 "Feed-in" (1) and (3); S443 B10).
///
/// ── WHAT RIDES WHOLE ──────────────────────────────────────────────────────
///
/// A registration, a vote, a report and a consumption object ride whole,
/// without attestations. An own vote, report or consumption object leaves
/// the device only this way (§16.5 (1)); an own registration is deposited
/// (D-212) and rides like any held one. The
/// application decides which objects this node carries ([carried]): what it
/// holds or carries as a passage (§16.0 "Holders"), younger than 24 hours,
/// fitting the payload ([kWholeAtMost]). Together they count as ONE more
/// object in the draw of §5.5 rule 2, and only while there is one; within
/// it the objects are carried in turn, each round in a fresh random order.
///
/// ── ONLY TO A CAPABLE TARGET (D-206) ─────────────────────────────────────
///
/// A whole object goes only to an open neighbour that has shown the
/// moderation channel (§16.5 (1), §16.0 "Older 4.2 versions"): 4.2.8 and
/// 4.2.9 read `0x06` as fill, and nothing comes back (§5.5 rule 4). For any
/// other drawn target ([capable] says no) the whole objects take no part in
/// the draw — the packet carries its other content; target, time and size
/// stay as the clock drew them (§5.5 rule 1), the round and a waiting vote
/// are not spent. The release of own objects does not depend on the target.
///
/// ── OWN OBJECTS: BUNDLING (§16.5 (3)) ────────────────────────────────────
///
/// An own object is handed in with [feedIn] and stays OUTSIDE the holdings
/// until it is released — so it is neither named (`0x05`) nor handed out
/// (`0x93`) before. It is released when the node carries at least
/// [kBundleThirdParty] third-party objects of its kind, or when it has
/// waited [longestWait] (3 days, beta network 2 minutes, §16.4 "Beta
/// network"); then [release] puts it into the holdings and it joins the
/// current round at a random place. No clock is started: the condition is
/// evaluated when the Poisson clock draws a packet (§5.5 rule 1), so a
/// stopped stream holds every own object back.
///
/// A vote is not bundled: released at once, it goes first in the next
/// packet that draws the whole objects, then in turn (§16.5 (3), §5.5
/// rule 2).
///
/// ── REDUCED EMPTY PACKETS (§5.1) ─────────────────────────────────────────
///
/// On a link with reduced empty packets the node carries only its own
/// objects whole; an own one is content, so its draw is not skipped.
///
/// ── RECEIVING ─────────────────────────────────────────────────────────────
///
/// A received object goes to [take] (check and hold, as if fetched). When
/// the application keeps it, [onTakenFromCover] is called — the place where
/// the holder writes its own attestation into its copy (§16.0 "From the
/// cover stream", building block B11). Nothing goes back (§5.5 rule 4).
///
/// ── TRAFFIC ───────────────────────────────────────────────────────────────
///
/// No packet of its own, no clock, no change of rate, size or target
/// (§5.5 rule 1, CLAUDE.md rule 5): an object replaces the content of a
/// packet the clock has drawn anyway.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/cover_stream.dart' show CoverStream, Neighbour;
import 'package:mycelium/cover_stream_content.dart';
import 'package:mycelium/cover_trace.dart'; // HR-2 M-3b/c (S457)
import 'package:mycelium/durable_id.dart' show kCoverAgeHours, objectHash;

/// §16.5 (3): "together with at least `k = 2` third-party objects of the
/// same kind that it carries".
const int kBundleThirdParty = 2;

/// One object the node carries whole: the framed object and its kind (the
/// application's number; only equality counts here).
typedef WholeObject = ({Uint8List object, int kind});

/// An own object handed in for feed-in — kept by the application across a
/// restart ([CoverModeration.persist]).
class FeedInEntry {
  final Uint8List object;
  final int kind;

  /// Not bundled (a vote).
  final bool unbundled;

  /// When it was handed in — the longest wait counts from here.
  final DateTime since;

  /// When it was released into the holdings; `null` while it waits.
  final DateTime? released;

  FeedInEntry(this.object, this.kind,
      {required this.unbundled, required this.since, this.released});

  String get key => wholeKey(object);

  FeedInEntry releasedAt(DateTime t) =>
      FeedInEntry(object, kind, unbundled: unbundled, since: since, released: t);

  Map<String, Object> toMap() => {
        'b': base64Encode(object),
        'k': kind,
        'u': unbundled,
        's': since.millisecondsSinceEpoch,
        if (released != null) 'r': released!.millisecondsSinceEpoch,
      };

  /// `null` for a damaged row.
  static FeedInEntry? fromMap(Map<String, dynamic> m) {
    try {
      final r = m['r'] as num?;
      return FeedInEntry(base64Decode(m['b'] as String), (m['k'] as num).toInt(),
          unbundled: m['u'] as bool,
          since: DateTime.fromMillisecondsSinceEpoch((m['s'] as num).toInt(),
              isUtc: true),
          released: r == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(r.toInt(), isUtc: true));
    } on Object {
      return null;
    }
  }
}

/// The key of an object in this file: its 16 B hash, base64.
String wholeKey(Uint8List object) => base64Encode(objectHash(object));

class CoverModeration {
  final CoverStream _stream;
  final Random _random;
  final DateTime Function() _now;

  /// §16.5 (3) "Longest wait" — set by the application per network.
  Duration longestWait;

  /// The objects this node carries whole now (see the file header).
  final List<WholeObject> Function() carried;

  /// A received object: check and hold it as if fetched; `true` when the
  /// application keeps it (held, or carried as a passage).
  final bool Function(Uint8List object) take;

  /// An own object is released: the application puts it into its holdings.
  final void Function(Uint8List object) release;

  /// Keep / drop an own entry across a restart (the application's device
  /// database); unset: memory only.
  void Function(FeedInEntry entry)? persist;
  void Function(String key)? forget;

  /// Building block B11 hooks in here: an object taken from the cover
  /// stream and kept — the holder writes its own attestation into its copy
  /// (§16.0 "From the cover stream").
  void Function(Uint8List object)? onTakenFromCover;

  void Function(String)? report;

  /// Whether [target] has shown the moderation channel (D-206) — set by the
  /// node (`node_cover.dart`); unset: every target (a probe of the stream).
  bool Function(Neighbour target)? capable;

  /// The bytes that name an object, whatever it rides as — set by the
  /// application before [load]. A registration that rides with its first
  /// generation is named by the registration alone: other attestations of
  /// that first generation met later change the bytes it rides as, never
  /// whose object it is (S447). Unset: the whole bytes.
  Uint8List Function(Uint8List object)? identity;

  /// The key an object is known by here; [FeedInEntry.key] stays the key
  /// of the row the application keeps ([persist], [forget]).
  String _key(Uint8List object) => wholeKey(identity?.call(object) ?? object);

  /// Own objects by [_key]: waiting, and released ones younger than 24
  /// hours (so they never count as third-party and ride on a reduced link).
  final Map<String, FeedInEntry> _own = {};

  /// Own votes released and not yet carried — they go first.
  final List<String> _first = [];

  /// What is left of the current round.
  final List<String> _round = [];

  CoverModeration(this._stream,
      {required this.carried,
      required this.take,
      required this.release,
      required this.longestWait,
      Random? random,
      DateTime Function()? clock})
      : _random = random ?? Random.secure(),
        _now = clock ?? (() => DateTime.now().toUtc());

  /// Hooks this carrier into the stream: content and receiving.
  void attach() {
    _stream
      ..wholeContent = content
      ..onWhole = received;
  }

  int get waiting => _own.values.where((e) => e.released == null).length;
  bool isOwn(Uint8List object) => _own.containsKey(_key(object));

  /// Restores the own entries kept across a restart.
  void load(Iterable<FeedInEntry> entries) {
    for (final e in entries) {
      _own[_key(e.object)] = e;
    }
    _expire(_now());
  }

  /// Hands an own object in (§16.5 (1)). `false` when it does not fit a
  /// cover packet ("only an object that fits the payload", §5.5) — it does
  /// not ride whole then. [unbundled]: a vote.
  bool feedIn(Uint8List object, {required int kind, bool unbundled = false}) {
    if (object.isEmpty || object.length > kWholeAtMost) return false;
    final key = _key(object);
    if (_own.containsKey(key)) return true;
    final e = FeedInEntry(Uint8List.fromList(object), kind,
        unbundled: unbundled, since: _now());
    if (unbundled) {
      _release(e);
    } else {
      _own[key] = e;
      persist?.call(e);
    }
    return true;
  }

  /// Takes a waiting own object back: the application sends it another way
  /// (D-212). `false`: not waiting here — unknown, or released already.
  bool withdraw(Uint8List object) {
    final key = _key(object);
    final e = _own[key];
    if (e == null || e.released != null) return false;
    _own.remove(key);
    forget?.call(e.key);
    return true;
  }

  void _release(FeedInEntry waiting) {
    final e = waiting.releasedAt(_now());
    final key = _key(e.object);
    _own[key] = e;
    persist?.call(e);
    release(e.object);
    if (e.unbundled) {
      _first.add(key);
    } else {
      _round.insert(_random.nextInt(_round.length + 1), key);
    }
    report?.call('Cover: own moderation object released '
        '(kind ${e.kind}${e.unbundled ? ', unbundled' : ''})');
  }

  /// Released own entries leave at 24 hours (§5.5 rule 2).
  void _expire(DateTime now) {
    final out = [
      for (final o in _own.entries)
        if (o.value.released != null &&
            now.difference(o.value.released!).inHours >= kCoverAgeHours)
          o,
    ];
    for (final o in out) {
      _own.remove(o.key);
      forget?.call(o.value.key);
    }
  }

  /// Releases every waiting own object whose bundle is complete or whose
  /// longest wait is over; `true` if one was released.
  bool _releaseDue(List<WholeObject> list) {
    final now = _now();
    _expire(now);
    final due = <FeedInEntry>[];
    for (final e in _own.values) {
      if (e.released != null) continue;
      final third = list
          .where((w) => w.kind == e.kind && !_own.containsKey(_key(w.object)))
          .length;
      if (third >= kBundleThirdParty || now.difference(e.since) >= longestWait) {
        due.add(e);
      }
    }
    for (final e in due) {
      _release(e);
    }
    return due.isNotEmpty;
  }

  /// [CoverStream.wholeContent]: the whole objects count as one more object
  /// in the draw of §5.5 rule 2 — only while there is one to carry; the
  /// other content fills in when the drawn one has nothing. For a [target]
  /// that is not [capable] there is none to carry (D-206); without a target
  /// (a direct probe) no target is checked.
  Uint8List? content(Uint8List? Function() other, bool reduced,
      [Neighbour? target]) {
    var list = carried();
    if (_releaseDue(list)) list = carried();
    if (target != null && !(capable?.call(target) ?? true)) return other();
    final available = <String, Uint8List>{};
    for (final w in list) {
      if (w.object.isEmpty || w.object.length > kWholeAtMost) continue;
      final key = _key(w.object);
      final own = _own[key];
      if (own != null && own.released == null) continue; // still waiting
      if (reduced && own == null) continue; // §5.1: only its own
      available[key] = w.object;
    }
    if (available.isEmpty) return other();
    final pieces = _stream.pieceObjects?.call() ?? 1;
    final objects = (pieces < 0 ? 0 : pieces) +
        (_stream.nextIdentifiers != null ? 1 : 0) +
        1;
    if (_random.nextInt(objects) == 0) return _whole(available);
    return other() ?? _whole(available);
  }

  Uint8List _whole(Map<String, Uint8List> available) {
    String? pick;
    while (_first.isNotEmpty && pick == null) {
      final k = _first.removeAt(0);
      if (available.containsKey(k)) pick = k;
    }
    for (var refill = 0; pick == null && refill < 2; refill++) {
      while (_round.isNotEmpty && pick == null) {
        final k = _round.removeLast();
        if (available.containsKey(k)) pick = k;
      }
      if (pick == null) {
        _round
          ..clear()
          ..addAll(available.keys.toList()..shuffle(_random));
      }
    }
    final key = pick ?? available.keys.first;
    coverTracePicked(_stream, key, _round.length, available.length);
    _stream.sentWhole++;
    return coverPayloadBuild(kContentModeration, _random, whole: available[key]);
  }

  /// [CoverStream.onWhole]: an object from a neighbour's cover packet.
  void received(Uint8List object, InternetAddress from, int fromPort) {
    final kept = take(object);
    coverTraceWholeIn(() => _key(object), from, fromPort, kept, report);
    if (kept) onTakenFromCover?.call(object);
  }
}
