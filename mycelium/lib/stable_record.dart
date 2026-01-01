/// The address record held at stable neighbours, and the slice directory —
/// the wire side (S457 E-17, B-F4 b; stages 2a and 2b of
/// `berichte/S457-VORLAGE-443-NOSTR.md`; V4.2 §11.9, normative text open).
///
/// ── THE RECORD, BYTE FOR BYTE THE ONE OF §11.9 ─────────────────────────────
///
/// A node that publishes its address record (§11.9) leaves the SAME signed
/// event — kind 30078, its stable key, the same `content` — with up to three
/// stable neighbours (`stable_node.dart`). On the wire it travels compact,
/// without anything the reader can derive:
/// ```
/// pubkey 32 | id 32 | created_at u32 LE | sig 64 | content length 1 | content
/// ```
/// The tags follow from the content (keyword of its channel, its expiry); the
/// reader rebuilds the event and checks it with [eventCheck] — id, Schnorr
/// signature, channel, a lifetime of one day. A record is a hint (§11.9
/// "It is a hint, not an authority"), and nothing here trusts it further.
///
/// ── PACKETS (kinds 0xA0–0xA5, `kinds.dart`) ────────────────────────────────
/// ```
/// 0xA0 hold       | random 16 | compact record                 ≤ 230 B
/// 0xA1 held       | random 16 | held 1 (0: shows the kind, holds nothing) 18 B
/// 0xA2 lookup     | random 16 | record key 32                     49 B
/// 0xA3 found      | random 16 | flag 1 | [compact record]   18 / ≤ 231 B
/// 0xA4 slice ask  | random 16 | asker 16 | basket 1 | day u32 LE
///                 | proof random 8 | proof counter u64 LE         54 B
/// 0xA5 slice      | random 16 | baskets 1 | address entries (§5.5) ≤ 355 B
/// ```
/// Every one travels sealed in ONE packet of 1200 B like the board (§11.8a):
/// an answer is never larger on the wire than its question.
///
/// ── THE SLICE DIRECTORY (stage 2b) ─────────────────────────────────────────
///
/// A holder sorts the records it holds into `n = ⌈held / 8⌉` baskets (about
/// [kBasketAbout] each) by SHA-256 over key and day; a question names a
/// basket, the holder answers basket `b mod n` with at most [kSliceAtMost]
/// entries (the lid). The question carries a proof of work
/// (`proof_of_work.dart`) for exactly (asker, basket, day) — walking a
/// holder's whole directory costs one proof per basket and day (§23.9.2
/// K23-7: it raises the price of enumeration, it does not forbid it).
/// Entries live one day, as the records do.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:mycelium/address_entries.dart';
import 'package:mycelium/node_helpers.dart' show hashFrom, hexFrom;
import 'package:mycelium/outside_entry.dart';
import 'package:mycelium/proof_of_work.dart';

const int kStableRandom = 16;
const int kRecordKeyBytes = 32;
const int kAskerLength = 16;

/// About this many records per basket, and the lid of one answer.
const int kBasketAbout = 8;
const int kSliceAtMost = 16;

/// Leading zero bits of the slice proof. B-M2 (the weakest phone) is not
/// measured yet; 18 bits are ≈ 262 000 SHA-256, well under a second on a
/// desktop and one proof per day and start (`stable_record_node.dart`).
const int kSliceDifficulty = 18;

/// The compact record before its content: pubkey, id, created_at, sig, length.
const int kCompactHeader = 32 + 32 + 4 + 64 + 1;

int dayNow() => nowSeconds() ~/ 86400;

/// The compact form of a signed record event (see the head); `null` when
/// [ev] is not a record event of this format.
Uint8List? compactFrom(Map<String, dynamic> ev) {
  try {
    final content = base64Url.decode(base64Url.normalize(ev['content'] as String));
    if (content.length > 255) return null;
    final b = BytesBuilder()
      ..add(_hex(ev['pubkey'] as String, 32))
      ..add(_hex(ev['id'] as String, 32))
      ..add((ByteData(4)..setUint32(0, ev['created_at'] as int, Endian.little))
          .buffer
          .asUint8List())
      ..add(_hex(ev['sig'] as String, 64))
      ..addByte(content.length)
      ..add(content);
    return b.toBytes();
  } on Object {
    return null;
  }
}

/// The event [compact] stands for, rebuilt; `null` on any format error.
Map<String, dynamic>? eventFrom(Uint8List compact) {
  try {
    if (compact.length < kCompactHeader) return null;
    final n = compact[kCompactHeader - 1];
    if (compact.length != kCompactHeader + n) return null;
    final content = Uint8List.sublistView(compact, kCompactHeader);
    final r = AddressRecord.read(Uint8List.fromList(content));
    if (r == null) return null;
    return {
      'id': hexFrom(Uint8List.sublistView(compact, 32, 64)),
      'pubkey': hexFrom(Uint8List.sublistView(compact, 0, 32)),
      'created_at':
          ByteData.sublistView(compact, 64, 68).getUint32(0, Endian.little),
      'kind': kEntryKind,
      'tags': [
        ['d', entryKeyword(r.channel)],
        ['expiration', '${r.expiry}'],
      ],
      'content': base64Url.encode(content).replaceAll('=', ''),
      'sig': hexFrom(Uint8List.sublistView(compact, 68, 132)),
    };
  } on Object {
    return null;
  }
}

/// The record key (x-only pubkey) of [compact].
Uint8List compactKey(Uint8List compact) =>
    Uint8List.fromList(compact.sublist(0, kRecordKeyBytes));

/// The basket of record key [key] on [day] among [n].
int basketOf(Uint8List key, int day, int n) {
  final h = hashFrom(Uint8List.fromList(
      [...utf8.encode('mycelium-basket-v1'), ...key, ..._u32(day)]));
  return ((h[0] << 8) | h[1]) % (n < 1 ? 1 : n);
}

/// The 16 B the slice proof is computed over (`ProofOfWork`, window = day).
Uint8List sliceCode(Uint8List asker, int basket, int day) => Uint8List.fromList(
    hashFrom(Uint8List.fromList([
      ...utf8.encode('mycelium-slice-v1'),
      ...asker,
      basket & 0xFF,
      ..._u32(day)
    ])).sublist(0, ProofOfWork.codeLength));

/// Whether the proof of a slice question holds; [today] the holder's day —
/// the asker's may lie one day either side.
bool sliceProofHolds(SliceAsk q, int today, {int d = kSliceDifficulty}) {
  if (q.day < today - 1 || q.day > today + 1) return false;
  return ProofOfWork.check(sliceCode(q.asker, q.basket, q.day), q.proofRandom,
      q.proofCounter, d,
      timeWindow: q.day);
}

typedef SliceAsk = ({
  Uint8List random,
  Uint8List asker,
  int basket,
  int day,
  Uint8List proofRandom,
  int proofCounter,
});

Uint8List holdPacket(int kind, Uint8List random, Uint8List body) =>
    (BytesBuilder()
          ..addByte(kind)
          ..add(random)
          ..add(body))
        .toBytes();

Uint8List sliceAskPacket(int kind, SliceAsk q) => (BytesBuilder()
      ..addByte(kind)
      ..add(q.random)
      ..add(q.asker)
      ..addByte(q.basket & 0xFF)
      ..add(_u32(q.day))
      ..add(q.proofRandom)
      ..add((ByteData(8)..setUint64(0, q.proofCounter, Endian.little))
          .buffer
          .asUint8List()))
    .toBytes();

/// Length of a slice question.
const int kSliceAskLength =
    1 + kStableRandom + kAskerLength + 1 + 4 + ProofOfWork.randomValueLength + 8;

SliceAsk? sliceAskRead(Uint8List p) {
  if (p.length != kSliceAskLength) return null;
  var i = 1;
  Uint8List cut(int n) => Uint8List.fromList(p.sublist(i, i += n));
  final random = cut(kStableRandom);
  final asker = cut(kAskerLength);
  final basket = cut(1)[0];
  final day = ByteData.sublistView(cut(4)).getUint32(0, Endian.little);
  final proofRandom = cut(ProofOfWork.randomValueLength);
  final counter = ByteData.sublistView(cut(8)).getUint64(0, Endian.little);
  return (
    random: random,
    asker: asker,
    basket: basket,
    day: day,
    proofRandom: proofRandom,
    proofCounter: counter
  );
}

/// The slice answer: basket count, then the entries (§5.5 codec).
Uint8List slicePacket(
    int kind, Uint8List random, int baskets, List<AddressEntry> entries) {
  final b = BytesBuilder()
    ..addByte(kind)
    ..add(random)
    ..addByte(baskets.clamp(0, 255));
  addressEntriesWrite(b, entries.take(kSliceAtMost).toList());
  return b.toBytes();
}

/// Largest slice answer.
const int kSliceAnswerAtMost = 1 + kStableRandom + 1 + 1 + kSliceAtMost * 21;

Uint8List _u32(int v) =>
    (ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List();

Uint8List _hex(String s, int n) {
  if (s.length != 2 * n) throw FormatException('hex of $n B expected');
  return Uint8List.fromList([
    for (var i = 0; i < s.length; i += 2)
      int.parse(s.substring(i, i + 2), radix: 16)
  ]);
}
