/// The new device's side of an enrolment (V4.2 §14.6.1 steps 1 and 3,
/// S449 K-1 b): it lays its request in the identity's own post box, calls
/// it on the LAN under `value_E(i, d)`, and waits for the answer under
/// values of its own.
///
///  * **The request** is one post-box deposit under TODAY's day value of
///    the identity — the day key from the signing key the bundle carries
///    (§8.2, [enrolRequestValue]) — named first at the existing devices' own
///    fixed neighbours (the bundle names them, §13.3.2), the holders a
///    living device asks anyway: it collects the request with its own post
///    (`node_post_box.dart`, `Mailbox.enrolRequestPiece`), no question of
///    its own. And one `0x80` under `value_E` to each node of the own
///    segment ([EnrolWait.call]).
///  * **The answer** — handover pieces or a rejection — comes under the
///    values of the reply day keys the request carried: directly (`0x82`,
///    acknowledged with `0x83`) while both devices are present, else from
///    the post box, asked at every collection edge while waiting. No timer
///    (§5.4); the wait ends when the application detaches it.
///
/// Before the handover nothing is done in the identity's name (§14.6.1):
/// the reply keys are random, not the identity's day keys, and the identity
/// itself stays held (`node_enrolment.dart`, D-40).
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_collect_edge.dart';
import 'package:mycelium/node_enrolment.dart';
import 'package:mycelium/node_first_contact_box.dart';
import 'package:mycelium/node_helpers.dart' show outTheSegment;
import 'package:mycelium/node_post_box.dart';
import 'package:mycelium/pair.dart' show dayKeyFrom, dayValue, utcDay;
import 'package:mycelium/post_box_deposit.dart'
    show DayPair, Neighbour, Question, kAtMostValues;

/// How long a LAN call waits for its `0x81`.
const Duration kEnrolCallDeadline = Duration(seconds: 2);

class EnrolWait {
  final Node node;

  /// The reply key pairs the request named (at most seven: one question).
  final List<DayPair> pairs;
  final DateTime Function() now;
  final void Function(String)? report;

  /// What arrived under the reply values — sealed pieces, opened by the
  /// application. A piece may come twice (direct and post box).
  final void Function(List<Uint8List> pieces) onPieces;

  /// A device of the user heard the LAN call.
  bool heard = false;

  /// Diagnostics: questions asked while waiting.
  int asks = 0;

  bool _attached = false;
  late final EnrolReceiver _receiver = _receive;

  EnrolWait(
    this.node, {
    required List<DayPair> pairs,
    required this.onPieces,
    this.report,
    this.now = DateTime.now,
  }) : pairs = List.unmodifiable(pairs) {
    if (pairs.isEmpty || pairs.length > kAtMostValues) {
      throw ArgumentError('1 to $kAtMostValues reply pairs');
    }
  }

  /// The reply values, in the order of [pairs].
  List<Uint8List> get values => [for (final p in pairs) dayValue(p.pk)];

  /// From now on at every collection edge and for every direct piece. Once.
  void attach() {
    if (_attached) return;
    _attached = true;
    node.addCollectEdge(_edge);
    node.enrolReceiverAdd(_receiver);
  }

  void detach() {
    _attached = false;
    node.enrolReceiverRemove(_receiver);
  }

  /// Lays [sealed] under today's day value of the identity whose current
  /// signing seed [daySeed] is (from the bundle, [enrolRequestValue]), named
  /// first at [named] (the existing devices' fixed neighbours), and calls it
  /// on the LAN under [valueE] — at [lan], else at the nodes of the own
  /// segment. Without [daySeed] only the call goes out (nobody asks under
  /// `value_E` any more, §14.6.1). Returns the acknowledgements of the
  /// deposit. Does not throw.
  Future<int> request(Uint8List sealed, Uint8List valueE,
      {Uint8List? daySeed,
      List<CardAddress> named = const [],
      List<CardAddress>? lan}) async {
    final to = lan ?? segmentNodes();
    // §14.6.1 step 2 "on the LAN it also sends it as an enrolment call":
    // a segment node that becomes known only after this moment is called at
    // the next collection edge ([_callLate]). An explicit [lan] is the whole
    // list (the smoke's choice).
    if (lan == null) {
      _laid = (sealed: sealed, valueE: valueE);
      for (final t in to) {
        _called.add(_key(t));
      }
    }
    unawaited(call(sealed, valueE, to));
    if (daySeed == null) {
      _say('request ${sealed.length} B only called — no day key to lay it');
      return 0;
    }
    final value = enrolRequestValue(daySeed, now());
    for (final c in named) {
      _laidAt.add(_at(value, c));
    }
    final (done, n) = await node.depositNamed(sealed, value, named,
        way: const BoxWay.own('enrolment request'));
    // S451 LG-2 measurement: the holders named first, to hold against the
    // living device's `collect: asks …` lines.
    _say('request ${sealed.length} B under the own day value '
        '${_hex4(value)} ${done ? "placed" : "NOT placed"} with $n '
        'receipt(s); named first: '
        '${named.isEmpty ? "none" : named.join(', ')}');
    return n;
  }

  /// §14.6.1 step 1, §13.3.2 (S457 LG-2): the request lies "with the holders
  /// the bundle names" — the copy that counts. A copy found later that counts
  /// more may name other holders (the first copy found may be that of a
  /// device locked out since, whose fixed neighbours no living device asks)
  /// or carry newer keys (another day value). Lays the same sealed request
  /// under today's day value of the keys that copy carries ([daySeed]),
  /// named first at its holders ([named]) — only where it does not lie yet
  /// under that value. No LAN call: the segment was called with the request
  /// already. Only on such a find, never on a clock (§5.4). Returns the
  /// acknowledgements; 0 when nothing was new. Does not throw.
  Future<int> requestAgain(Uint8List sealed,
      {required Uint8List daySeed, required List<CardAddress> named}) async {
    final value = enrolRequestValue(daySeed, now());
    final fresh = [
      for (final c in named)
        if (_laidAt.add(_at(value, c))) c,
    ];
    if (fresh.isEmpty) return 0;
    final (done, n) = await node.depositNamed(sealed, value, fresh,
        way: const BoxWay.own('enrolment request'));
    _say('request ${sealed.length} B laid again for a later copy under the '
        'own day value ${_hex4(value)} ${done ? "placed" : "NOT placed"} '
        'with $n receipt(s); named first: ${fresh.join(', ')}');
    return n;
  }

  /// "value@holder" of every deposit of the request so far ([request],
  /// [requestAgain]): a later copy lays only where the request does not lie
  /// yet under that value.
  final Set<String> _laidAt = {};

  static String _at(Uint8List value, CardAddress c) =>
      '${value.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}@${_key(c)}';

  /// The enrolment call: `0x80` once to each of [to]; [heard] turns `true`
  /// when a device of the user answers.
  Future<void> call(Uint8List sealed, Uint8List valueE, List<CardAddress> to) async {
    if (to.isEmpty) return;
    final answered = node.enrolCallHeard(valueE, kEnrolCallDeadline);
    for (final t in to) {
      node.enrolSend(kinds.kEnrolCall, valueE, sealed, t);
    }
    _say('call sent to ${to.length} node(s) of the segment');
    if (await answered) heard = true;
  }

  /// The nodes the own segment holds, each once, at an address in the
  /// segment: its first one, or else its newest CONFIRMED one there — a LAN
  /// device that also answers under the router's public address keeps its
  /// call (S453 00W-1: the public one had the newer stamp).
  List<CardAddress> segmentNodes() => [
        for (final n in node.neighbourhood.all)
          for (final a in n.addresses
              .where((a) =>
                  outTheSegment(a.address) &&
                  (identical(a, n.first) || a.confirmedEver))
              .take(1))
            a.asCardAddress,
      ];

  void _edge(List<Neighbour>? only, Future<int>? _) {
    if (!_attached) return;
    unawaited(collect(withWhom: only));
    _callLate();
  }

  /// The request as laid (segment mode) and the segment nodes already called
  /// — S425-E1: the existing device was admitted as a neighbour 10 s after
  /// the request and never heard the call. Each node is called once; no
  /// clock (§5.4): only at a collection edge, and only until a device of
  /// the user answered ([heard]).
  ({Uint8List sealed, Uint8List valueE})? _laid;
  final Set<String> _called = {};

  static String _key(CardAddress a) =>
      '${a.address.join('.')}:${a.port}';

  void _callLate() {
    final laid = _laid;
    if (laid == null || heard) return;
    final fresh = [
      for (final t in segmentNodes())
        if (_called.add(_key(t))) t,
    ];
    if (fresh.isEmpty) return;
    _say('call to ${fresh.length} segment node(s) known since the request');
    unawaited(call(laid.sealed, laid.valueE, fresh));
  }

  /// Asks for the answer under the reply values; every piece goes to
  /// [onPieces] when it arrives. Returns how many came, once every asked
  /// holder is done (§8.2). Does not throw.
  Future<int> collect({List<Neighbour>? withWhom}) async {
    asks++;
    final List<Question> q = [
      for (final p in pairs) (value: dayValue(p.pk), pair: p),
    ];
    final to = withWhom ?? node.collectNeighbours;
    final found = await node.compartmentCollect(q,
        way: const BoxWay.own('enrolment'), withWhom: to, onPiece: (p) { // §14.6
      onPieces([p]);
      return true;
    });
    _say('waiting: asked ${to.length} holder(s) — '
        '${found == null ? "not asked" : "${found.length} piece(s)"}');
    return found?.length ?? 0;
  }

  bool _receive(int kind, Uint8List value, Uint8List rest, CardAddress from) {
    if (kind != kinds.kEnrolPiece || rest.isEmpty) return false;
    if (!values.any((v) => enrolSame(v, value))) return false;
    node.enrolSend(kinds.kEnrolPieceHeard, value, enrolDigest(rest), from);
    onPieces([rest]);
    return true;
  }

  void _say(String s) => report?.call('enrolment: $s');
}

/// The value under which a new device lays its request at [at]: today's
/// (UTC) day value of the identity whose current signing seed [daySeed] is
/// (`PostBox.daySeed`; the bundle carries the keys, §13.3.2, §8.2) — the
/// first value a living device of the identity asks (`ownAsk`).
Uint8List enrolRequestValue(Uint8List daySeed, DateTime at) =>
    dayValue(dayKeyFrom(daySeed, utcDay(at)).pk);

String _hex4(Uint8List v) =>
    v.sublist(0, 4).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
