/// The relaying side of `0x26`/`0x27`: a node hands a packet on as its own and
/// brings the answer back — one per node, for two uses (V4.2 §11.5, §11.6):
///
/// * §8.1 "Collecting through the own fixed neighbour": a device's question
///   (`0x62`) or fetch (`0x65`) to a keeper;
/// * §8.2 "A holder does not learn the sender": a post-box packet to a holder
///   (`hop_packet.dart`).
///
/// This node:
///
/// * says that it relays: a `0x26` with nothing inside is answered at once
///   with a `0x27` naming the address it came from, whoever asks (§8.2);
/// * takes everything else only from a device that has registered codes here
///   ([registered], §11.6) — but a `0x30` whose proof of work holds from
///   anyone; anything else is dropped without an answer;
/// * sends the inner packet on as its own ([toKeeper], [toHolder]) and
///   repeats it as §11.3a says (through [silence]); for a device not
///   registered here it is sent once (§20.2);
/// * keeps, for [kRelayKeep] after the last packet of a request, its
///   identifier with the device it came from, and hands every answer that
///   names it back as `0x27` ([toDevice]);
/// * sends a `0x27` without an answer — "did not answer" — when the asked
///   node stays silent, and at once when this node cannot reach it;
/// * relays a repeated `0x26` again — a repeat is not a loop;
/// * answers directly when it is itself the keeper ([answerHere]); as a
///   holder it is asked like any other ([toHolder]).
///
/// The keeper or holder sees this node's address, never the device's; a
/// question's signature covers the keeper's address, not the asker's, so the
/// keeper checks it as before (§16.2.5). This node sees the device, the asked
/// address, the value and the times — no content.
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
import 'package:mycelium/hop_packet.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/own_segment.dart' show namedTargetAllowed;
import 'package:mycelium/silence.dart';
import 'package:mycelium/split.dart' show endedAfter, kMaxPayload, kRestPeriod;
import 'package:mycelium/split_flow.dart' show SendEnd;
import 'package:mycelium/wire_target.dart' show impossibleTarget;

/// How long the request identifier stays with its device after the last
/// packet of the request (§8.1).
const Duration kRelayKeep = Duration(seconds: 60);

/// Requests kept at once (§20.2: every table of others' state is bounded);
/// the one of the same kind with the oldest last packet gives way.
const int kRelayRequestsAtMost = 256;

/// Of them for devices that have no codes registered here (§20.2).
const int kRelayStrangersAtMost = 16;

/// One relayed packet that waits for its answer; [value] (hex) is the day
/// value a proof is about, empty for every other packet.
typedef _Wait = ({String value, Completer<void> answered});

class _Request {
  /// The identifier (hex) every answer to it names.
  final String id;
  final CardAddress device;
  final CardAddress keeper;

  /// The device has no codes registered here.
  final bool stranger;
  DateTime last;
  final List<_Wait> waiting = [];

  /// The random values (hex) of the holder's tasks (`0x35`): a proof (`0x36`)
  /// names its question by nothing else.
  final Set<String> tasks = {};

  /// A `0x27` of two or more parts to the device has not ended yet; the
  /// answers behind it wait here, in the order they came.
  bool handing = false;
  final List<Uint8List> behind = [];
  _Request(this.id, this.device, this.keeper, this.stranger, this.last);

  bool isOf(CardAddress d, CardAddress k) => device.equal(d) && keeper.equal(k);
}

class ChannelRelay {
  /// The inner packet to the keeper, as this node's own.
  final ChannelSend toKeeper;

  /// A post-box packet to its holder (§8.2) — others' transmission, bounded
  /// per target (§20.2); to this node itself without the wire.
  final ChannelSend toHolder;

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

  /// Whether [from] is the holder asked at [asked]: the same address or
  /// another under the same link (§11.8.4).
  final bool Function(CardAddress asked, CardAddress from) sameNode;

  /// Whether parts of a transmission from [holder] are arriving right now —
  /// then it is not asked again (§8.2).
  final bool Function(CardAddress holder) arriving;

  final DateTime Function() now;
  final void Function(String)? report;

  final List<_Request> _requests = [];

  /// Counters for probes and the network statistics (§25) — read only.
  int relayed = 0, refused = 0, keeperSilent = 0, answers = 0;

  ChannelRelay({
    required this.toKeeper,
    required this.toHolder,
    required this.toDevice,
    required this.silence,
    required this.registered,
    required this.isSelf,
    required this.speaks,
    required this.answerHere,
    required this.sameNode,
    required this.arriving,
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
    final r = collectRelayRead(p);
    if (r != null && r.inner.isEmpty) {
      // §8.2 "A hop is a neighbour that says it relays": to anyone.
      toDevice(relayedAnswerBuild(from, null), from);
      return;
    }
    final box = r == null ? null : hopAskOf(r.inner);
    final stranger =
        !registered(InternetAddress.fromRawAddress(from.address), from.port);
    if (stranger && box?.kind != HopKind.deposit) {
      return _refuse('0x26 from $from, which has no codes registered here');
    }
    if (r == null) return; // unparseable: no answer (§11.6)
    if (stranger && !hopDepositCarries(r.inner)) {
      return _refuse('0x30 of $from, which has no codes registered here, '
          'without a valid proof of work');
    }
    if (box == null && isSelf(r.keeper)) {
      answerHere(r.inner, from);
      return;
    }
    if (_unreachable(r.keeper, from, box != null) case final why?) {
      keeperSilent++;
      report?.call('channel relay: $why — 0x27 without an answer to $from');
      toDevice(relayedAnswerBuild(r.keeper, null), from);
      return;
    }
    if (box?.kind == HopKind.deletion) {
      relayed++;
      toHolder(r.inner, r.keeper); // no holder answers it (§8.2)
      return;
    }
    _clear();
    final _Request? q;
    if (box?.kind == HopKind.proof) {
      final task = hexOf(box!.random!);
      q = _requests
          .where((q) => q.tasks.contains(task) && q.isOf(from, r.keeper))
          .firstOrNull;
      if (q == null) return _refuse('proof of $from for a task not relayed here');
    } else {
      q = _request(hexOf(box?.id ?? requestOfAsked(r.inner)!), from, r.keeper, stranger);
      if (q == null) return _refuse('0x26 from $from — every place is taken');
    }
    q.last = now();
    relayed++;
    unawaited(_relay(q, r, box));
  }

  void _refuse(String why) {
    refused++;
    report?.call('channel relay: $why — dropped (§11.6)');
  }

  /// Why nothing can be sent to [keeper] on the order of [from], or `null`.
  String? _unreachable(CardAddress keeper, CardAddress from, bool box) {
    final to = InternetAddress.fromRawAddress(keeper.address);
    if (!namedTargetAllowed(to, InternetAddress.fromRawAddress(from.address))) {
      return '$from names a loopback address as keeper';
    }
    if (!speaks(keeper)) return 'no socket for the family of $keeper';
    return box ? impossibleTarget(to, keeper.port, 0) : null;
  }

  /// The request [id] of [device] to [keeper], a new one where none is kept;
  /// `null` when every place is taken by the other kind (§20.2).
  _Request? _request(String id, CardAddress device, CardAddress keeper, bool stranger) {
    for (final q in _requests) {
      if (q.id == id && q.isOf(device, keeper)) return q;
    }
    final same = _requests.where((q) => q.stranger == stranger).toList();
    if (_requests.length >= kRelayRequestsAtMost ||
        (stranger && same.length >= kRelayStrangersAtMost)) {
      if (same.isEmpty) return null;
      _requests.remove(same.reduce((a, b) => b.last.isBefore(a.last) ? b : a));
    }
    final q = _Request(id, device, keeper, stranger, now());
    _requests.add(q);
    return q;
  }

  /// The inner packet to the keeper or holder, repeated as §11.3a says — for
  /// a stranger sent once; silence ends in a `0x27` without an answer.
  Future<void> _relay(_Request q, Relayed r, HopAsk? box) async {
    final answered = Completer<void>();
    final wait = (
      value: box?.value == null ? '' : hexOf(box!.value!),
      answered: answered
    );
    q.waiting.add(wait);
    var coming = false; // the holder is handing out right now
    if (q.stranger) {
      await _once(r, answered.future);
    } else {
      final send = box == null ? toKeeper : toHolder;
      await silence.ask(answered.future,
          to: InternetAddress.fromRawAddress(r.keeper.address),
          port: r.keeper.port,
          send: (a, port) =>
              send(r.inner, CardAddress(Uint8List.fromList(a.rawAddress), port)),
          others: false,
          // A deposit and a hand-out may have several parts.
          wait: box == null || box.kind == HopKind.question
              ? kAnswerWait
              : endedAfter(kRestPeriod),
          cancelled: box == null
              ? null
              : () => !answered.isCompleted && (coming = arriving(r.keeper)),
          what: box != null
              ? 'relayed post-box ${box.kind.name}'
              : r.inner[0] == kinds.kChannelQuestion
                  ? 'relayed channel question'
                  : 'relayed channel fetch');
    }
    q.waiting.remove(wait);
    if (answered.isCompleted || coming) return;
    keeperSilent++;
    q.last = now();
    report?.call('channel relay: ${box == null ? 'keeper' : 'holder'} '
        '${r.keeper} did not answer — 0x27 without an answer to ${q.device}');
    _toDevice(q, relayedAnswerBuild(r.keeper, null));
  }

  /// One sending and one answer wait (§20.2): a stranger repeats itself.
  Future<void> _once(Relayed r, Future<void> answer) async {
    Object? end;
    try {
      end = await toHolder(r.inner, r.keeper);
    } on Object {
      end = SendEnd.unreachable;
    }
    if (end is SendEnd && end != SendEnd.sent && end != SendEnd.delivered) return;
    final over = Completer<void>();
    final t = Timer(endedAfter(kRestPeriod), over.complete);
    await Future.any([answer, over.future]);
    t.cancel();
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
    final hex = hexOf(id);
    return _hand(p, '', (q) => q.id == hex && q.keeper.equal(from));
  }

  /// An answer of a holder (`0x31`, `0x33`, `0x34`, `0x35`, `0x37`), as
  /// [onAnswer]; `false` leaves it to this node's own post box. A refusal
  /// that names no question (§8.2) belongs to whoever waits for its value.
  bool onBoxAnswer(Uint8List p, CardAddress from) {
    if (_requests.isEmpty) return false;
    final a = hopAnswerOf(p);
    if (a == null) return false;
    final hex = hexOf(a.id), value = a.value == null ? '' : hexOf(a.value!);
    final nameless = p[0] == kinds.kRefused && a.id.every((b) => b == 0);
    return _hand(
        p,
        value,
        (q) =>
            (nameless ? q.waiting.any((x) => x.value == value) : q.id == hex) &&
            sameNode(q.keeper, from),
        task: a.random);
  }

  /// Hands [p] to every device whose request is [mine]: two devices may have
  /// left the same packet with the same holder.
  bool _hand(Uint8List p, String value, bool Function(_Request) mine,
      {Uint8List? task}) {
    _clear();
    final hit = _requests.where(mine).toList();
    for (final q in hit) {
      q.last = now();
      answers++;
      if (task != null) {
        q.tasks.add(hexOf(task));
        while (q.tasks.length > kSendingsAtMost) {
          q.tasks.remove(q.tasks.first);
        }
      }
      // Answered waits for nothing any more, from this moment on.
      q.waiting.removeWhere((x) {
        final its = x.value.isEmpty || x.value == value;
        if (its && !x.answered.isCompleted) x.answered.complete();
        return its;
      });
      _toDevice(q, relayedAnswerBuild(q.keeper, p));
    }
    return hit.isNotEmpty;
  }

  void _clear() {
    final limit = now().subtract(kRelayKeep);
    _requests.removeWhere((q) => q.waiting.isEmpty && q.last.isBefore(limit));
  }
}
