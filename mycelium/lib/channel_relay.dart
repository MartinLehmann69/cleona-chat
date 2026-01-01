/// The fixed neighbour's side of collecting through the own fixed neighbour
/// (V4.2 §8.1 "Collecting through the own fixed neighbour", §11.6).
///
/// A device that collects from a keeper (§16.2.5 step 4) does not ask the
/// keeper itself: it hands its question (`0x62`) or fetch (`0x65`) unchanged
/// to one of its own fixed neighbours as `0x26`. This node, that fixed
/// neighbour:
///
/// * takes a `0x26` only from a device that has registered codes here
///   ([registered], §11.6); anything else is dropped without an answer;
/// * sends the inner packet to the keeper as its own ([toKeeper]) and
///   repeats it as §11.3a says (through [silence]);
/// * keeps, for [kRelayKeep] after the last packet of a request, the request
///   identifier (8 B) of the inner packet with the device it came from, and
///   hands every answer of that keeper carrying it back as `0x27`
///   ([toDevice]);
/// * sends a `0x27` without an answer — "keeper did not answer" — when the
///   keeper stays silent, and at once when this node has no socket for the
///   keeper's address family ([speaks]);
/// * relays a repeated `0x26` again — a repeat is not a loop;
/// * answers directly when it is itself the keeper ([answerHere]).
///
/// The keeper sees this node's address, never the device's; the signature
/// of the question covers the keeper's address, not the asker's, so the
/// keeper checks it as before (§16.2.5). This node sees its own device, the
/// keeper's address, the channel value and the times — no content.
///
/// Nothing here runs on a clock: what is older than [kRelayKeep] goes at the
/// next packet (§1.2).
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart';
import 'package:mycelium/channel_chain.dart' show hexOf;
import 'package:mycelium/channel_keeper.dart' show ChannelSend;
import 'package:mycelium/channel_relay_wire.dart';
import 'package:mycelium/channel_wire.dart' as w;
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/silence.dart';
import 'package:mycelium/split.dart' show kMaxPayload;

/// How long the request identifier stays with its device after the last
/// packet of the request (§8.1).
const Duration kRelayKeep = Duration(seconds: 60);

/// Requests kept at once (§20.2: every table of others' state is bounded);
/// the one with the oldest last packet gives way.
const int kRelayRequestsAtMost = 256;

class _Request {
  CardAddress device;
  CardAddress keeper;
  DateTime last;
  final List<Completer<void>> waiting = [];

  /// A `0x27` of two or more parts to the device has not ended yet; the
  /// answers behind it wait here, in the order they came.
  bool handing = false;
  final List<Uint8List> behind = [];
  _Request(this.device, this.keeper, this.last);
}

class ChannelRelay {
  /// The inner packet to the keeper, as this node's own.
  final ChannelSend toKeeper;

  /// A `0x27` to the device — others' transmission, bounded per target (§20.2).
  final ChannelSend toDevice;

  final Silence silence;

  /// Has the device at this address registered codes here (`code_table.dart`)?
  final bool Function(InternetAddress a, int port) registered;

  /// Is [keeper] this node itself?
  final bool Function(CardAddress keeper) isSelf;

  /// Has this node a socket for the address family of [keeper]?
  final bool Function(CardAddress keeper) speaks;

  /// This node is the keeper: its keeper takes [inner] from [device].
  final void Function(Uint8List inner, CardAddress device) answerHere;

  final DateTime Function() now;
  final void Function(String)? report;

  final Map<String, _Request> _requests = {};

  /// Counters for probes and the network statistics (§25) — read only.
  int relayed = 0, refused = 0, keeperSilent = 0, answers = 0;

  ChannelRelay({
    required this.toKeeper,
    required this.toDevice,
    required this.silence,
    required this.registered,
    required this.isSelf,
    required this.speaks,
    required this.answerHere,
    this.now = DateTime.now,
    this.report,
  });

  /// Requests whose identifier is kept right now — for probes.
  int get kept {
    _clear();
    return _requests.length;
  }

  /// A `0x26` from [from].
  void onRelay(Uint8List p, CardAddress from) {
    if (!registered(InternetAddress.fromRawAddress(from.address), from.port)) {
      refused++;
      report?.call('channel relay: 0x26 from $from, which has no codes '
          'registered here — dropped (§11.6)');
      return;
    }
    final r = collectRelayRead(p);
    if (r == null) return; // unparseable: no answer (§11.6)
    if (isSelf(r.keeper)) {
      answerHere(r.inner, from);
      return;
    }
    if (!speaks(r.keeper)) {
      keeperSilent++;
      report?.call('channel relay: no socket for the family of ${r.keeper} — '
          '0x27 without an answer to $from');
      toDevice(relayedAnswerBuild(r.keeper, null), from);
      return;
    }
    final key = hexOf(requestOfAsked(r.inner)!);
    _clear();
    final q = _requests[key] ??= _Request(from, r.keeper, now());
    q
      ..device = from
      ..keeper = r.keeper
      ..last = now();
    while (_requests.length > kRelayRequestsAtMost) {
      _requests.remove(_oldest());
    }
    relayed++;
    unawaited(_relay(q, r));
  }

  /// The inner packet to the keeper, repeated as §11.3a says; silence ends
  /// in a `0x27` without an answer.
  Future<void> _relay(_Request q, Relayed r) async {
    final answered = Completer<void>();
    q.waiting.add(answered);
    final at = await silence.ask(answered.future,
        to: InternetAddress.fromRawAddress(r.keeper.address),
        port: r.keeper.port,
        send: (a, port) =>
            toKeeper(r.inner, CardAddress(Uint8List.fromList(a.rawAddress), port)),
        others: false,
        what: r.inner[0] == kinds.kChannelQuestion
            ? 'relayed channel question'
            : 'relayed channel fetch');
    q.waiting.remove(answered);
    if (at != null || answered.isCompleted) return;
    keeperSilent++;
    q.last = now();
    report?.call('channel relay: keeper ${r.keeper} did not answer — 0x27 '
        'without an answer to ${q.device}');
    _toDevice(q, relayedAnswerBuild(r.keeper, null));
  }

  /// One `0x27` of request [q] to its device. The answers of one request
  /// leave in the order they came: one behind a `0x27` of two or more parts
  /// that has not ended yet waits for that end — as the keeper itself sends
  /// its closing `0x67` only after its hand-out has ended
  /// (`channel_keeper.dart` onFetch). Otherwise the one-part `0x67` overtakes
  /// the entry on this hop, the device ends its pass on it and the entry
  /// arriving after it belongs to no pass any more (S446 RCA K8a).
  void _toDevice(_Request q, Uint8List out) {
    if (q.handing) {
      q.behind.add(out);
      return;
    }
    final end = toDevice(out, q.device);
    if (out.length <= kMaxPayload || end is! Future) return;
    q.handing = true;
    void next(Object? _) {
      q.handing = false;
      while (!q.handing && q.behind.isNotEmpty) {
        _toDevice(q, q.behind.removeAt(0));
      }
    }

    unawaited(end.then(next, onError: next));
  }

  /// An answer of a keeper (`0x63`, `0x64`, `0x66`, `0x67`) from [from]:
  /// `true` when it belongs to a relayed request — it then goes to the
  /// device as `0x27`, unchanged.
  bool onAnswer(Uint8List p, CardAddress from) {
    final id = w.requestOf(p);
    if (id == null) return false;
    _clear();
    final q = _requests[hexOf(id)];
    if (q == null || !q.keeper.equal(from)) return false;
    q.last = now();
    answers++;
    for (final c in q.waiting) {
      if (!c.isCompleted) c.complete();
    }
    q.waiting.clear();
    _toDevice(q, relayedAnswerBuild(q.keeper, p));
    return true;
  }

  void _clear() {
    final limit = now().subtract(kRelayKeep);
    _requests.removeWhere((_, q) => q.waiting.isEmpty && q.last.isBefore(limit));
  }

  String _oldest() => _requests.entries
      .reduce((a, b) => b.value.last.isBefore(a.value.last) ? b : a)
      .key;
}
