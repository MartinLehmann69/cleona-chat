/// The holder's passes of lane 3 (§9.4 "Lane 3, collection"; S457 F-6
/// stage 2, owner E-13 "f10 b", E-17 "r2-1 a r2-2 a"): every piece of a pass
/// for one collector, then the end of the pass (`0x55` with the count).
///
/// A collector that showed the sign in its `0x54` (`bulk_want.dart`) gets a
/// pass at a rate of its own: the head first (`bulk_rate.dart`), then the
/// pieces on an own clock, ruled from mark to mark by the rule of placing
/// (`rate_control.dart`): start at the node's rate (`R_bulk`), each window
/// at most the collector's share and `R_max`, and all passes of this
/// holder together at most `R_max` (R2-2 a: a phone as a desktop; a phone
/// under data-saving mode hands out nothing, `bulk_hold.dart`).
/// [kMarkFallBack] pieces without a mark — the marks are lost, or the
/// collector is gone — set the pass back to `R_bulk`: counted, no clock.
///
/// ASKED AGAIN (S469 RCA26-4). A collector that restarted never heard the
/// head of the pass that runs for it and can send no mark; the rest of the
/// object would come at `R_bulk`. A pass that has fallen back and whose
/// collector asked again since its last mark therefore gives way to the pass
/// that `0x54` asks for, with a head of its own ([HandOutAgain]). As long as
/// marks come, a further `0x54` changes nothing: the pass runs on.
///
/// A collector without the sign (4.2.8–4.2.10) gets no head and its pieces
/// on the node's one clock at `R_bulk`, as before.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/bulk_disk.dart' show StoredPiece;
import 'package:mycelium/bulk_piece.dart';
import 'package:mycelium/bulk_rate.dart';
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/rate_control.dart';

/// Pieces of a pass with marks after which, without a mark, the pass goes
/// back to `R_bulk`.
const int kMarkFallBack = 256;

/// What a `0x54` asks for while a pass for the same collector runs: the
/// stripes it [wants], the words for the log, and [had] — the pieces the
/// running pass sent after it, `stripe << 8 | no`.
typedef HandOutAgain = ({
  bool Function(int stripe) wants,
  String says,
  Set<int> had,
});

/// One pass with marks: its clock and its rule.
class HandOutPass {
  final RateControl rule;
  final BulkPace pace;
  int sent = 0;
  int _sentAtMark = 0, _gotAtMark = 0, _sinceMark = 0;

  HandOutPass(int start, {void Function(int was, int now, String why)? onChange})
      : rule = RateControl(start, onChange: onChange),
        pace = BulkPace() {
    pace.rate = rule.rate; // the start, held between R_bulk and R_max
  }

  int get rate => rule.rate;

  /// The latest `0x54` since the last mark.
  HandOutAgain? _again;
  void askedAgain(bool Function(int stripe) wants, String says) =>
      _again = (wants: wants, says: says, had: <int>{});

  /// That `0x54`, once the pass has fallen back for want of marks.
  HandOutAgain? get givesWay => _sinceMark >= kMarkFallBack ? _again : null;

  /// One piece went out. The [kMarkFallBack]-th without a mark: back to
  /// `R_bulk`.
  void piece() {
    sent++;
    if (++_sinceMark == kMarkFallBack) {
      rule.fallBack('no mark for $kMarkFallBack pieces');
      pace.rate = rule.rate;
    }
  }

  /// A mark: [received] pieces since the head, the collector's [share];
  /// [room] what the other passes of this holder leave of `R_max`. A mark
  /// that counts no more than the last one (late, repeated) judges nothing.
  void mark(int received, int share, int room) {
    if (received <= _gotAtMark) return;
    _sinceMark = 0;
    _again = null;
    rule.window(sent - _sentAtMark, received - _gotAtMark,
        room: min(min(share, kRMax), room), what: 'mark: ');
    _sentAtMark = sent;
    _gotAtMark = received;
    pace.rate = rule.rate;
  }
}

/// The passes of one holder.
class HandOuts {
  /// The node's one clock for passes without marks — `R_bulk` in the
  /// product; a smoke may raise it to shorten its run. A pass with marks
  /// starts at its rate.
  final BulkPace pace;
  final void Function(Uint8List packet, CardAddress to) _send;
  final void Function(String)? report;

  /// Running passes with marks, by `<tag hex>@<collector>`.
  final Map<String, HandOutPass> _paced = {};
  int _plain = 0; // running passes without marks

  HandOuts(this.pace, this._send, this.report);

  /// What the passes other than [key] leave of `R_max`.
  int _room(String key) =>
      kRMax -
      _paced.entries.fold<int>(0, (n, e) => e.key == key ? n : n + e.value.rate) -
      (_plain > 0 ? pace.rate : 0);

  /// The rate of the pass [key] with marks; `null` if none runs.
  int? rateOf(String key) => _paced[key]?.rate;

  /// The collector of the running pass [key] asked again, with the sign.
  void askedAgain(String key, bool Function(int stripe) wants, String says) =>
      _paced[key]?.askedAgain(wants, says);

  /// One pass of [pieces] (of [all] held) under [tag] for [to]; [marks]:
  /// the collector showed the sign. [key] is `<tag hex>@<collector>`.
  /// Completes with the `0x54` the pass gave way to — then without an end of
  /// pass, which the next one sends — or with `null`.
  Future<HandOutAgain?> pass(String key, Uint8List tag, CardAddress to,
      List<StoredPiece> pieces, int all, String says,
      {required bool marks}) async {
    final short = key.substring(0, 8);
    final began = DateTime.now();
    final p = marks
        ? HandOutPass(max(kRBulk, min(pace.rate, _room(key))),
            onChange: (was, now, why) => report?.call(
                'Bulk: holder $short to $to: rate $was -> $now/s ($why)'))
        : null;
    if (p != null) {
      _paced[key] = p;
    } else {
      _plain++;
    }
    report?.call('Bulk: holder answers $short to $to $says: '
        '${pieces.length} of $all piece(s)'
        '${p != null ? ', rate from ${p.rate}/s by marks' : ''}');
    var sent = 0;
    try {
      if (p != null && pieces.isNotEmpty) _send(bulkRateHead(tag, pieces.length), to);
      final step = max(1, pieces.length ~/ 10);
      for (final s in pieces) {
        await (p?.pace ?? pace).turn();
        final again = p?.givesWay;
        if (again != null) {
          report?.call('Bulk: holder $short to $to: $sent of ${pieces.length} '
              'piece(s) sent, asked again and no mark since — a new pass');
          return again;
        }
        _send(piecePacket((tag: tag, stripe: s.stripe, no: s.no, sealed: s.sealed)),
            to);
        p?.piece();
        p?._again?.had.add(s.stripe << 8 | s.no);
        if (++sent % step == 0 && sent < pieces.length) {
          report?.call('Bulk: holder $short to $to: $sent of ${pieces.length} '
              'piece(s) sent');
        }
      }
      _send(passEndPacket(tag, sent), to);
      report?.call('Bulk: holder answered $short to $to: $sent piece(s) in '
          '${DateTime.now().difference(began).inMilliseconds} ms, end of pass '
          'sent${p != null ? ', rate at the end ${p.rate}/s' : ''}');
      return null;
    } finally {
      if (p != null) {
        _paced.remove(key);
      } else {
        _plain--;
      }
    }
  }

  /// A mark from [from] (`host_media.dart` gives only marks here). One for
  /// no running pass with marks — late, or a stranger's — is dropped.
  void mark(Uint8List packet, CardAddress from) {
    final m = readBulkRate(packet);
    if (m == null || !m.mark) return;
    final key = '${tagHex(m.tag)}@$from';
    _paced[key]?.mark(m.count, m.share, _room(key));
  }
}
