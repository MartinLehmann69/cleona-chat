/// Lane 3 of §9.4, the hand-out rate (S457 F-6 stage 2; owner E-13 "f10 b",
/// E-17 "r2-1 a r2-2 a"): a holder hands out to a collector at a rate of its
/// own, ruled by the collector's marks — the same rule as placing
/// (`rate_control.dart`).
///
/// | Kind | Form | Layout | Length |
/// |---|---|---|---|
/// | 0x54 | wanted with sign | see `bulk_want.dart`: the wanted form and one zero byte | 23 to 1158 |
/// | 0x5B | head (holder → collector) | kind, 0, tag 16, pieces in the pass u32 BE | 22 |
/// | 0x5B | mark (collector → holder) | kind, 1, tag 16, received u32 BE, share u16 BE | 24 |
///
/// THE HANDSHAKE, each step only after the other side's step:
/// 1. the collector shows the sign in its `0x54` (it reads a head);
/// 2. a holder that reads the sign sends the head before the first piece of
///    the pass (`bulk_hand_out.dart`);
/// 3. after the head, the collector sends a mark every [kMarkPieces] pieces
///    it received from that holder for that collection: the pieces since
///    the head (cumulative) and its share, `R_max` divided by the holders
///    it asked, at least `R_bulk`.
/// Without the sign no head, without the head no mark: a 4.2.8–4.2.10
/// collector never shows the sign and gets its pieces at `R_bulk` as
/// before; a 4.2.8–4.2.10 holder never sends a head and gets no mark
/// (D-21: an older peer gets only what it reads).
///
/// Rule 5: no standing traffic — one head per pass, one mark per 64 pieces
/// (24 B against 64 × 1060 B, 0.035 %), only while pieces flow. No clock.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/bulk_collect_ask.dart' show bulkHeard;
import 'package:mycelium/bulk_collection.dart';
import 'package:mycelium/bulk_piece.dart' show kRBulk, kTagLength;
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/rate_control.dart' show kRMax;

/// The head: kind, form, tag, pieces in the pass.
const int kBulkRateHeadLength = 2 + kTagLength + 4; // 22

/// The mark: kind, form, tag, received, share.
const int kBulkRateMarkLength = 2 + kTagLength + 4 + 2; // 24

/// The collector marks every this many pieces from one holder.
const int kMarkPieces = 64;

const int _formHead = 0, _formMark = 1;

/// A `0x5B` as read: [mark] false = head ([count] pieces in the pass), true
/// = mark ([count] pieces received since the head, [share] per second).
typedef BulkRate = ({bool mark, Uint8List tag, int count, int share});

Uint8List _packet(int length, int form, Uint8List tag) => Uint8List(length)
  ..[0] = kinds.kBulkRate
  ..[1] = form
  ..setRange(2, 2 + kTagLength, tag);

/// The holder's head before the first piece of a pass of [pieces].
Uint8List bulkRateHead(Uint8List tag, int pieces) {
  final p = _packet(kBulkRateHeadLength, _formHead, tag);
  ByteData.sublistView(p).setUint32(2 + kTagLength, pieces, Endian.big);
  return p;
}

/// The collector's mark: [received] pieces since the head, [share] pieces
/// per second (at most 65 535).
Uint8List bulkRateMark(Uint8List tag, int received, int share) {
  final p = _packet(kBulkRateMarkLength, _formMark, tag);
  ByteData.sublistView(p)
    ..setUint32(2 + kTagLength, received, Endian.big)
    ..setUint16(2 + kTagLength + 4, min(share, 0xFFFF), Endian.big);
  return p;
}

/// A head of exactly 22 B or a mark of exactly 24 B; `null` for anything
/// else — another kind, another length, another form byte.
BulkRate? readBulkRate(Uint8List p) {
  if (p.length < 2 || p[0] != kinds.kBulkRate) return null;
  final mark = p[1] == _formMark;
  if (p.length != (mark ? kBulkRateMarkLength : kBulkRateHeadLength) ||
      (!mark && p[1] != _formHead)) {
    return null;
  }
  final d = ByteData.sublistView(p);
  return (
    mark: mark,
    tag: Uint8List.fromList(p.sublist(2, 2 + kTagLength)),
    count: d.getUint32(2 + kTagLength, Endian.big),
    share: mark ? d.getUint16(2 + kTagLength + 4, Endian.big) : 0,
  );
}

/// Whether [p] is a mark — the host gives it to the holder, every other
/// `0x5B` to the collectors (`host_media.dart`).
bool bulkRateIsMark(Uint8List p) => readBulkRate(p)?.mark ?? false;

// ── The collector's side ─────────────────────────────────────────────────

/// Per collection: the holders whose head came, with the pieces received
/// from each since its head, and where the marks go.
typedef _Marks = ({
  Map<String, int> since,
  void Function(Uint8List packet, CardAddress to) send,
});
final Expando<_Marks> _marks = Expando('bulkMarks');

/// The collector's share for each holder of [c]: `R_max` over the holders
/// it asks, at least `R_bulk`.
int bulkRateShare(BulkCollection c) =>
    max(kRBulk, kRMax ~/ max(1, c.asking.length));

/// A `0x5B` at the collector. A head from a named holder of an open
/// collection ([open] by tag) starts its count anew; every other `0x5B` is
/// dropped. `true` if [p] was a `0x5B` at all.
bool bulkRateHeard(Uint8List p, CardAddress from,
    BulkCollection? Function(Uint8List tag) open,
    void Function(Uint8List packet, CardAddress to) send) {
  if (p.isEmpty || p[0] != kinds.kBulkRate) return false;
  final r = readBulkRate(p);
  final c = r == null || r.mark ? null : open(r.tag);
  if (c == null || !c.holders.any((h) => h.equal(from))) return true;
  final m = _marks[c] ??= (since: <String, int>{}, send: send);
  m.since['$from'] = 0;
  return true;
}

/// A piece of [c] from [from] arrived: the answer for the round
/// ([bulkHeard]), and after that holder's head one mark every
/// [kMarkPieces] pieces.
void bulkPieceHeard(BulkCollection c, CardAddress from) {
  bulkHeard(c, from);
  final m = _marks[c];
  final n = m?.since['$from'];
  if (m == null || n == null) return;
  m.since['$from'] = n + 1;
  if ((n + 1) % kMarkPieces == 0) {
    m.send(bulkRateMark(c.tag, n + 1, bulkRateShare(c)), from);
  }
}
