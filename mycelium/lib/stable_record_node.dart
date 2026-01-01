/// Stages 2a and 2b at the node (S457 E-17, B-F4 b): the own address record
/// left with up to three stable neighbours, looked up there FIRST, and the
/// slice directory asked before the relays (`stable_record.dart` for the
/// wire, `stable_record_holder.dart` for what a holder keeps).
///
/// ── ONLY TO WHO SHOWED IT ──────────────────────────────────────────────────
///
/// 4.2.8–4.2.10 drop the kinds 0xA0–0xA5 without an answer (`node_helpers.dart`
/// "unknown kind … discarded"). A hold `0xA0` is the one packet sent to a
/// peer that has not shown the kind — once per record and holder, its
/// silence decides nothing (§11.3a: only a peer that has the answer side is
/// asked under the transport's rule, as the board does, S407-STILLE F-12).
/// A lookup `0xA2` and a slice question `0xA4` go only to a peer that
/// answered one of these kinds ([showed]) or that an invitation line names
/// with its "holds" bit (`card_stable.dart`).
///
/// ── NO CLOCK OF ITS OWN ────────────────────────────────────────────────────
///
/// A hold goes out when the outside source has a record to publish and at
/// its refresh check (§11.9, `host_outside.dart`) — and there only to a
/// stable neighbour that does not hold the current record yet, or holds one
/// more than 80 % of whose day is gone. A lookup runs where §15.2/§8.1 look a
/// key up; a slice round at the edges where the relays used to be read.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/address_entries.dart';
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_call.dart' show NodeCall;
import 'package:mycelium/node_helpers.dart' show cardChannel, hexFrom;
import 'package:mycelium/node_silence.dart';
import 'package:mycelium/outside_check.dart';
import 'package:mycelium/outside_entry.dart';
import 'package:mycelium/proof_of_work.dart';
import 'package:mycelium/stable_record.dart';
import 'package:mycelium/stable_record_holder.dart';

/// One round trip, as for the board (§11.8a).
const Duration kStableAnswerDeadline = Duration(seconds: 2);

/// At most this many lookups or slice questions per occasion — the board's
/// limit (`kAnswerAskPerEdge`).
const int kStableAskAtMost = 3;

/// Peers remembered as showing the kinds — as many as links (§11.8.7).
const int kShowedAtMost = 64;

final Expando<StableRecords> _of = Expando('stable records');

class StableRecords {
  final Node _k;
  final void Function(String)? _report;
  final RecordShelf shelf = RecordShelf();
  final Set<String> _showed = {};
  final Map<String, Completer<Uint8List>> _open = {};
  final Map<String, (String, int)> _deposited = {};
  final Random _random = Random.secure();
  Map<String, dynamic>? _last;
  ({int day, Uint8List asker, int basket, Uint8List random, int counter})? _proof;

  /// Whether this node holds records for others: only with its own
  /// reachability evidenced (§11.8a, set by the host network); otherwise it
  /// answers that it holds nothing — and shows the kind all the same.
  bool Function() holding = () => false;

  /// Leading zero bits of the slice proof — lower only in smokes.
  int difficulty = kSliceDifficulty;

  StableRecords._(this._k, this._report);

  static StableRecords? of(Node k) => _of[k];

  /// Attaches the records to [k]; a second call returns the first.
  static StableRecords attach(Node k) =>
      _of[k] ??= StableRecords._(k, k.report);

  String _who(CardAddress a) =>
      '${InternetAddress.fromRawAddress(a.address).address}:${a.port}';

  /// Whether [a] has answered one of the kinds 0xA0–0xA5.
  bool showed(CardAddress a) => _showed.contains(_who(a));

  void _note(InternetAddress from, int port) {
    final w = '${from.address}:$port';
    _showed
      ..remove(w)
      ..add(w);
    while (_showed.length > kShowedAtMost) {
      _showed.remove(_showed.first);
    }
  }

  // ── Receiving ─────────────────────────────────────────────────────────────

  void receive(Uint8List p, InternetAddress from, int port) {
    if (p.length < 1 + kStableRandom) return;
    final random = Uint8List.fromList(p.sublist(1, 1 + kStableRandom));
    final to = CardAddress(Uint8List.fromList(from.rawAddress), port);
    final s = p[0];
    if (s == kinds.kRecordHeld || s == kinds.kRecordFound || s == kinds.kSlice) {
      final open = _open.remove(hexFrom(random));
      if (open == null) return; // never asked, or answered already
      _note(from, port);
      _k.silence.answeredBy(from, port); // §11.8.4: an answer stamps
      open.complete(Uint8List.sublistView(p, 1 + kStableRandom));
    } else if (s == kinds.kRecordHold) {
      unawaited(_onHold(Uint8List.sublistView(p, 1 + kStableRandom), random, to));
    } else if (s == kinds.kRecordLookup && p.length == 1 + kStableRandom + kRecordKeyBytes) {
      final found = holding()
          ? shelf.find(Uint8List.sublistView(p, 1 + kStableRandom), nowSeconds())
          : null;
      _k.rawSend(
          holdPacket(kinds.kRecordFound, random,
              found == null ? Uint8List(1) : Uint8List.fromList([1, ...found])),
          to);
    } else if (s == kinds.kSliceAsk) {
      final q = sliceAskRead(p);
      if (q == null || !sliceProofHolds(q, dayNow(), d: difficulty)) return; // silent
      final now = nowSeconds();
      final entries = holding() ? shelf.slice(q.basket, q.day, now, from) : <AddressEntry>[];
      _k.rawSend(
          slicePacket(kinds.kSlice, random, holding() ? shelf.baskets(now) : 0, entries),
          to);
    }
  }

  Future<void> _onHold(Uint8List compact, Uint8List random, CardAddress to) async {
    var held = false;
    final ev = eventFrom(Uint8List.fromList(compact));
    if (holding() && ev != null) {
      final r = (await eventsCheck([ev], cardChannel)).single;
      if (r != null) {
        held = true;
        shelf.keep(Uint8List.fromList(compact), r, nowSeconds());
      }
    }
    _k.rawSend(holdPacket(kinds.kRecordHeld, random, Uint8List.fromList([held ? 1 : 0])), to);
  }

  // ── Asking ────────────────────────────────────────────────────────────────

  Uint8List _fresh() =>
      Uint8List.fromList([for (var i = 0; i < kStableRandom; i++) _random.nextInt(256)]);

  /// Sends [build] with a fresh random to [to]; the answer's body behind the
  /// random, or `null` after [kStableAnswerDeadline].
  Future<Uint8List?> _ask(CardAddress to, Uint8List Function(Uint8List random) build) async {
    final random = _fresh();
    final key = hexFrom(random);
    final done = _open[key] = Completer<Uint8List>();
    _k.rawSend(build(random), to);
    try {
      return await done.future.timeout(kStableAnswerDeadline);
    } on TimeoutException {
      return null;
    } finally {
      _open.remove(key);
    }
  }

  /// Stage 2a: [event] (`null`: the record already published) at [holders]
  /// that lack it. Returns how many hold it now. Does not throw.
  Future<int> deposit(Map<String, dynamic>? event, List<CardAddress> holders) async {
    if (event != null) _last = event;
    final ev = _last;
    final compact = ev == null ? null : compactFrom(ev);
    if (ev == null || compact == null) return 0;
    final now = nowSeconds();
    final created = ev['created_at'] as int;
    if (now - created > kEntryLifetime * 4 ~/ 5) return 0; // the next record comes
    final what = ev['content'] as String;
    var held = 0;
    for (final h in holders.take(kStableAskAtMost)) {
      final was = _deposited[_who(h)];
      if (was != null && was.$1 == what && now - was.$2 < kEntryLifetime * 4 ~/ 5) {
        held++;
        continue;
      }
      try {
        final a = await _ask(h, (r) => holdPacket(kinds.kRecordHold, r, compact));
        if (a != null && a.isNotEmpty && a[0] == 1) {
          _deposited[_who(h)] = (what, created);
          held++;
        }
      } on Object catch (e) {
        _report?.call('Stable records: hold at $h aborted: $e');
      }
    }
    _report?.call('Stable records: own record held at $held of '
        '${holders.length.clamp(0, kStableAskAtMost)} stable neighbour(s)');
    return held;
  }

  /// Stage 2a: the addresses the newest valid record of [key] names, asked at
  /// [near] and the peers that showed the kinds — first answer wins; empty
  /// when none holds it.
  Future<List<CardAddress>> lookup(Uint8List key, List<CardAddress> near) async {
    final hex = hexFrom(key);
    final at = <CardAddress>[
      ...near,
      for (final w in _showed.toList().reversed)
        if (_parse(w) case final c?) c,
    ];
    final seen = <String>{};
    var asked = 0;
    for (final a in at) {
      if (asked >= kStableAskAtMost) break;
      if (!seen.add(_who(a))) continue;
      asked++;
      final body = await _ask(a, (r) => holdPacket(kinds.kRecordLookup, r, key));
      if (body == null || body.isEmpty || body[0] != 1) continue;
      final ev = eventFrom(Uint8List.fromList(body.sublist(1)));
      if (ev == null || ev['pubkey'] != hex) continue;
      final r = (await eventsCheck([ev], cardChannel)).single;
      if (r == null) continue;
      _report?.call('Stable records: record ${hex.substring(0, 8)} found at $a');
      return r.addresses;
    }
    return const [];
  }

  /// Stage 2b: one slice question to each of [at] (at most
  /// [kStableAskAtMost]); the entries learned. Computes the day's proof once.
  Future<List<AddressEntry>> sliceRound(List<CardAddress> at) async {
    if (at.isEmpty) return const [];
    final p = await _dayProof();
    final out = <AddressEntry>[];
    for (final a in at.take(kStableAskAtMost)) {
      final body = await _ask(
          a,
          (r) => sliceAskPacket(kinds.kSliceAsk, (
                random: r,
                asker: p.asker,
                basket: p.basket,
                day: p.day,
                proofRandom: p.random,
                proofCounter: p.counter
              )));
      if (body == null || body.length < 2) continue;
      var i = 1;
      Uint8List read(int n) {
        if (i + n > body.length) throw const FormatException('slice too short');
        return Uint8List.sublistView(body, i, i += n);
      }
      try {
        out.addAll(addressEntriesRead(read));
      } on Object {
        continue;
      }
    }
    _report?.call('Stable records: slice of ${at.length.clamp(0, kStableAskAtMost)} '
        'holder(s), ${out.length} entry/entries');
    return out;
  }

  Future<({int day, Uint8List asker, int basket, Uint8List random, int counter})>
      _dayProof() async {
    final day = dayNow();
    final asker = Uint8List.fromList(_k.nodeIdentifier);
    final old = _proof;
    if (old != null && old.day == day && _same(old.asker, asker)) return old;
    final basket = _random.nextInt(256);
    final code = sliceCode(asker, basket, day);
    final d = difficulty;
    (Uint8List, int) found;
    try {
      found = await Isolate.run(() {
        SodiumFFI();
        return ProofOfWork.generate(code, d, timeWindow: day);
      });
    } on Object {
      found = ProofOfWork.generate(code, d, timeWindow: day);
    }
    return _proof =
        (day: day, asker: asker, basket: basket, random: found.$1, counter: found.$2);
  }

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static CardAddress? _parse(String w) {
    final i = w.lastIndexOf(':');
    final ip = InternetAddress.tryParse(w.substring(0, i));
    final port = int.tryParse(w.substring(i + 1));
    return ip == null || port == null
        ? null
        : CardAddress(Uint8List.fromList(ip.rawAddress), port);
  }
}

/// The one line of the kind dispatch (`node_helpers.dart`): without attached
/// records the packet is dropped, as 4.2.10 does.
void stableRecordDispatch(Node k, Uint8List p, InternetAddress from, int port) =>
    StableRecords.of(k)?.receive(p, from, port);
