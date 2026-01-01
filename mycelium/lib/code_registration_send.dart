/// Sending the code registration to a fixed neighbour and its answer
/// (V4.2 §8.1 "How a node learns codes", §11.3a, §11.6; F-B, owner decision
/// 06.10.2026).
///
/// ── WHY ─────────────────────────────────────────────────────────────────
///
/// Field test 06.10.2026, phone WLAN -> LTE: the first-contact reply code
/// went to the fixed neighbour only under its first remembered address —
/// the old private WLAN address — inside a cover packet nobody answered. It
/// arrived 11 s later with a later cover packet, and the issuer's answer
/// reached the neighbour 1 s before the code ("code … not registered here —
/// 0x21"). The norm has the registration in packets of its own, each
/// answered; this file is that.
///
/// ── WHAT HAPPENS ────────────────────────────────────────────────────────
///
/// * At an edge every piece goes as one `0x24` to the fixed neighbour's
///   first address in a family this node speaks (§11.1).
/// * The neighbour answers each with `0x25` (day, piece). That answer
///   confirms the address it came from (§11.8 "every packet that expects an
///   answer confirms the entry"); the confirmation puts that address first,
///   so later sendings go there.
/// * A piece without `0x25` is a packet without an answer like any other:
///   the transport repeats it and, when it and its repeats stay silent,
///   declares that address failed and sends it to the next address of the
///   same neighbour the same way (§11.3a, `silence.dart` — the WLAN -> LTE
///   case). Nothing is repeated, counted or timed here; until S407 this file
///   had its own "one second attempt".
///
/// No clock runs between edges. The UTC day change is an edge of §8.1;
/// [UtcDayEdge] fires once at the day's end and arms itself for the next one.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/code_registration.dart';
import 'package:mycelium/code_registration_order.dart';
import 'package:mycelium/neighbour.dart';
import 'package:mycelium/spoken_address.dart';
import 'package:mycelium/trace.dart' show traceOn;
import 'package:mycelium/card_address.dart';
import 'package:mycelium/outside_address.dart' show fromOutsideReachable;
import 'package:mycelium/silence.dart';

/// The pieces of one edge to one fixed neighbour that wait for `0x25`.
class _Round {
  /// `day/piece` -> the piece, while it waits for its `0x25`.
  final Map<String, Uint8List> open;

  /// `day/piece` -> the answer its request waits for (`silence.dart`).
  final Map<String, Completer<void>> answers = {};

  /// Who waits for the piece carrying a code ([RegistrationSend.whenRegistered]).
  final List<_Waiter> waiters = [];

  /// Who waits for the end of this round ([RegistrationSend.whenAnswered]).
  final List<void Function(bool registered)> ended = [];

  /// A `0x25` answered a piece of this round.
  bool anyAnswered = false;
  _Round(this.open);

  bool carries(Uint8List code) => open.values.any((p) => _holds(p, code));
}

typedef _Waiter = (Uint8List code, void Function(CardAddress? answered) then);

bool _holds(Uint8List piece, Uint8List code) =>
    registrationRead(piece)?.codes.any((c) => _same(c, code)) ?? false;

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

String _keyOf(int day, int piece) => '$day/$piece';

class RegistrationSend {
  /// Sends one packet; its future says how the sending ended (`SendEnd`).
  final FutureOr<Object?> Function(Uint8List packet, CardAddress destination) _out;

  /// The fixed neighbour with this [Neighbour.id] as it stands NOW — `null`
  /// if it is gone.
  final Neighbour? Function(int id) _neighbour;
  final bool Function(InternetAddress a) _speaks;
  final bool Function(int id) _stands; // still a neighbour, seated or not

  /// Where a piece is repeated and given up (§11.3a).
  final Silence _silence;

  /// The confirmation of an address that answered (`Neighbourhood.confirm`).
  final void Function(InternetAddress a, int port) _confirm;
  final void Function(String) _report;

  /// A fixed neighbour named its record key in its `0x25` (S407 a').
  void Function(CardAddress by, Uint8List key)? onRecordKey;

  /// What the `0x25` of the neighbour with [Neighbour.id] [id] said about its
  /// own reachability (D-113, §5.2): `true`/`false` by its evidence byte,
  /// `null` without one (an earlier 4.2 version). Every `0x25` that answers a
  /// piece reports it, before the confirmation of its address. [keeper]:
  /// the byte showed the keeper capability (§16.2.5, R-1 a).
  void Function(int id, CardAddress by, bool? evidenced, bool keeper)? onEvidence;

  /// A piece to the neighbour with [Neighbour.id] [id] ended without `0x25`
  /// at every address: that neighbour's next answer is the edge for the list
  /// once more (§8.1, D-198; `Registrants.unheard`).
  void Function(int id)? onUnanswered;

  /// By [Neighbour.id].
  final Map<int, _Round> _rounds = {};
  final AnswerOrder _order = AnswerOrder(); // which sending a `0x25` answers

  /// The one address this device speaks to each neighbour under (S448 FE-P2-3):
  /// `0x24`, keep-alive and `0x48` go there (`spoken_address.dart`).
  final SpokenAddress spoken = SpokenAddress();

  /// The address that last answered a `0x25`, by [Neighbour.id].
  final Map<int, CardAddress> _answeredBy = {};

  /// When the neighbour with [Neighbour.id] last answered a `0x25` — from
  /// then on it answers this device's `0x48` (§8.1, `open_check.dart`).
  final Map<int, DateTime> _answeredAt = {};
  DateTime? answeredAt(Neighbour n) => _answeredAt[n.id];

  /// The address that answered the last `0x25` of [n], as text — for the
  /// measurement line of the open check only (S448 FE-P2-1).
  String answeredByText(int id) {
    final a = _answeredBy[id];
    return a == null
        ? 'none'
        : '${InternetAddress.fromRawAddress(Uint8List.fromList(a.address)).address}:${a.port}';
  }

  /// The codes a `0x25` confirmed, by [Neighbour.id]: code -> its day. The
  /// neighbour keeps a code until the end of the day after its day (§8.1).
  final Map<int, Map<String, int>> _held = {};

  /// Counters for probes and the network statistics — read only. The repeats
  /// are counted where they happen ([Silence.repeated]).
  int sent = 0;
  int answered = 0;
  int unanswered = 0;

  RegistrationSend(this._out,
      {required Neighbour? Function(int id) neighbour,
      required bool Function(InternetAddress a) speaks,
      required bool Function(int id) stands,
      required Silence silence,
      required void Function(InternetAddress a, int port) confirm,
      required void Function(String) report})
      : _neighbour = neighbour,
        _speaks = speaks, _stands = stands,
        _silence = silence,
        _confirm = confirm,
        _report = report;

  /// The pieces of an edge for [n]. A round still open for [n] is
  /// superseded: its pieces belong to a list that has changed.
  void send(Neighbour n, List<Uint8List> pieces) {
    if (pieces.isEmpty) return;
    final to = spoken.registrationTarget(
        n, n.addresses.where((a) => _speaks(a.address)));
    if (to == null) {
      _report('0x24 registration: ${n.key} has no address in a family this '
          'node speaks — not sent (§11.1)');
      return;
    }
    final old = _rounds.remove(n.id);
    old?.answers.values.where((a) => !a.isCompleted).forEach((a) => a.complete());
    final r = _Round({
      for (final p in pieces)
        _keyOf(pieceKey(p).day, pieceKey(p).piece): p
    });
    _rounds[n.id] = r;
    sent += r.open.length;
    for (final MapEntry(:key, value: p) in r.open.entries) {
      _ask(r, n.id, key, p, to);
    }
    for (final w in old?.waiters ?? const <_Waiter>[]) {
      r.carries(w.$1) ? r.waiters.add(w) : w.$2(_answeredBy[n.id]);
    }
    r.ended.addAll(old?.ended ?? const []); // they wait for the list in force
  }

  /// One piece as a request that expects its `0x25` (§11.3a).
  void _ask(_Round r, int id, String key, Uint8List p, NeighbourAddress to) {
    final answer = r.answers[key] = Completer<void>();
    final a = registrationRead(p);
    final what = 'piece ${a == null ? "?" : "${a.piece + 1}/${a.pieces}"}';
    unawaited(_silence
        .ask(answer.future,
            to: to.address,
            port: to.port,
            send: (ip, port) {
              final at = '${ip.address}:$port';
              _order.sent(at, key, r);
              spoken.asked(id, ip, port); // S469 RCA25-1
              if (traceOn) {
                _report('TRACE open 0x24 to $at (neighbour id $id, last '
                    '0x25 from ${answeredByText(id)})');
              }
              _report('0x24 registration: $what out to $at — day '
                  '${a?.day ?? "?"}, ${a?.codes.length ?? 0} code(s), first '
                  '${a == null || a.codes.isEmpty ? "-" : _short(a.codes.first)}');
              return _out(registrationPacket(p),
                  CardAddress(Uint8List.fromList(ip.rawAddress), port));
            },
            // Not repeated for an entry that is gone or joined into another:
            // the node would move the device to this old address (RCA25-5).
            cancelled: () => !identical(_rounds[id], r) || !_stands(id) || _order.spared(key, r),
            what: '0x24 registration $what')
        .then((_) => _askEnded(r, id, key)));
  }

  /// The request for [key] has ended — answered ([answer] took the piece out
  /// of [_Round.open]) or silent at every address of the neighbour.
  void _askEnded(_Round r, int id, String key) {
    if (!identical(_rounds[id], r)) return; // superseded: its waiters moved on
    final piece = r.open.remove(key);
    if (piece != null) {
      unanswered++;
      onUnanswered?.call(id); // before the waiters: one may start a new list
      final n = _neighbour(id);
      if (n == null) _held.remove(id);
      _report('0x24 registration: a piece without 0x25 at every address'
          '${n == null ? " — the neighbour is gone" : ""}; no more until the '
          'next edge (§8.1)');
      final done = [for (final w in r.waiters) if (_holds(piece, w.$1)) w];
      r.waiters.removeWhere(done.contains);
      for (final w in done) {
        w.$2(null);
      }
    }
    if (r.open.isEmpty) {
      _rounds.remove(id);
      _order.forgetUnless((x) => _rounds.values.any((r) => identical(r, x)));
      spoken.ended(id);
      for (final then in r.ended) {
        then(r.anyAnswered);
      }
    }
  }

  /// §8.1 "Collecting through the own fixed neighbour" (S448 FE-14): the
  /// neighbour takes a `0x26` only from a device that has registered codes
  /// there. [then] runs with `true` once [n] has confirmed this device's
  /// registration with `0x25` — at once when no round to [n] is open and an
  /// earlier one was answered; otherwise at the end of the open round (an
  /// event, no clock): `true` if a `0x25` answered it, `false` if every piece
  /// stayed silent. A neighbour never registered at gives `false` at once.
  void whenAnswered(Neighbour n, void Function(bool registered) then) {
    final r = _rounds[n.id];
    if (r == null) {
      then(_answeredBy[n.id] != null);
      return;
    }
    r.ended.add(then);
  }

  /// §15.5 "The way back for the bundle": [then] runs once the piece to [n]
  /// that carries [code] is answered by `0x25` — with the address that
  /// answered —, or once that piece and its repeats stayed unanswered at
  /// every address (`null`). At once if no piece carrying [code] waits for [n].
  void whenRegistered(Neighbour n, Uint8List code,
      void Function(CardAddress? answered) then) {
    final r = _rounds[n.id];
    if (r == null || !r.carries(code)) {
      then(_answeredBy[n.id]);
      return;
    }
    r.waiters.add((code, then));
  }

  /// Whether [n] confirmed holding [code] with a `0x25` (§8.1) — what §15.2
  /// asks of an invitation's code before its invitation data leave the device
  /// (§12.4, `invitation_way_in.dart`).
  bool holds(Neighbour n, Uint8List code) =>
      _held[n.id]?.containsKey(_codeKey(code)) ?? false;

  static String _codeKey(Uint8List c) => String.fromCharCodes(c);

  void _hold(int id, Uint8List piece) {
    final a = registrationRead(piece);
    if (a == null) return;
    final held = _held[id] ??= {};
    held.removeWhere((_, day) => day < a.day - 1);
    for (final c in a.codes) {
      held[_codeKey(c)] = a.day;
    }
  }

  /// The address of [n] a first-contact request names (§15.5): the one that
  /// answered this node's last `0x25` — the address under which [n] surely
  /// holds this device's codes —, unless that is not reachable from outside
  /// while [n]'s card address is: a stranger cannot reach a private address.
  CardAddress namedAddress(Neighbour n) {
    final card = n.asCardAddress;
    final a = _answeredBy[n.id];
    if (a == null || !n.has(_ip(a), a.port)) return card;
    final outside = fromOutsideReachable(_ip(card));
    // The issuer reads this address from elsewhere: a private one it cannot reach.
    return outside && !fromOutsideReachable(_ip(a)) ? card : a;
  }

  static InternetAddress _ip(CardAddress c) =>
      InternetAddress.fromRawAddress(Uint8List.fromList(c.address));

  /// A `0x25` from [from]:[port]. Only the answer to a piece this node sent
  /// to exactly that address counts — and confirms it (W8); anything else
  /// is discarded. `true` if it answered a piece.
  bool answer(Uint8List packet, InternetAddress from, int port) {
    final a = registeredRead(packet);
    final at = '${from.address}:$port';
    if (a == null) {
      _report('0x25 from $at unreadable — discarded');
      return false;
    }
    final key = _keyOf(a.day, a.piece);
    final first = _order.answered(at, key);
    final e = _rounds.entries.where((x) => identical(x.value, first)).firstOrNull;
    final piece = e?.value.open.remove(key);
    if (e == null || piece == null) {
      _report('0x25 from $at for day ${a.day} piece ${a.piece + 1} answers '
          '${first == null ? "no open piece" : "an earlier sending"} — discarded');
      return false;
    }
    final r = e.value;
    answered++;
    r.anyAnswered = true;
    final by = CardAddress(Uint8List.fromList(from.rawAddress), port);
    _answeredBy[e.key] = by;
    spoken.answered(e.key, from, port);
    _answeredAt[e.key] = DateTime.now();
    _hold(e.key, piece); // before [_confirm]: its listeners read [holds]
    final done = [for (final w in r.waiters) if (_holds(piece, w.$1)) w];
    r.waiters.removeWhere(done.contains);
    final wait = r.answers[key];
    if (wait != null && !wait.isCompleted) wait.complete();
    _report('0x25 registered from $at: day ${a.day} piece ${a.piece + 1}, '
        '${r.open.length} piece(s) still open');
    // D-113: before [_confirm], so a seat edge it starts sees the statement.
    onEvidence?.call(e.key, by, a.evidenced, a.keeper);
    _confirm(from, port); // its listeners may start the next edge
    final rk = a.recordKey;
    if (rk != null) onRecordKey?.call(by, rk);
    for (final w in done) {
      w.$2(by);
    }
    return true;
  }

  void stop() {
    for (final r in _rounds.values) {
      r.answers.values.where((a) => !a.isCompleted).forEach((a) => a.complete());
    }
    final ended = [for (final r in _rounds.values) ...r.ended];
    _rounds.clear();
    _order.forgetUnless((_) => false);
    for (final then in ended) {
      then(false);
    }
  }
}

/// The edge "the UTC day changes" (§8.1): fires once just after the day's
/// end and arms itself for the next. One timer, one firing per day — the
/// registration of today and tomorrow is then rebuilt and sent.
class UtcDayEdge {
  final void Function() _onDay;
  final DateTime Function() _now;
  Timer? _clock;

  UtcDayEdge(this._onDay, this._now);

  /// Arms the timer if it does not run.
  void arm() {
    if (_clock != null) return;
    final u = _now().toUtc();
    final end = DateTime.utc(u.year, u.month, u.day + 1);
    _clock = Timer(end.difference(u) + const Duration(seconds: 1), () {
      _clock = null;
      _onDay();
      arm();
    });
  }

  void stop() {
    _clock?.cancel();
    _clock = null;
  }
}

String _short(Uint8List b) =>
    b.take(4).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
