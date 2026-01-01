/// The fixed neighbours as a list on the wire (proposal "contacts as fixed
/// neighbours", version 3, 6.2 and 6.9; V4.2 §8.1, §9.2).
///
/// ONE codec for the three places the list travels:
///
///  * **sealed, in every message and every acknowledgement** a node sends
///    to a contact (`message.dart`) — count 0..3; a contact learns its
///    peer's fixed neighbours only this way, so a change costs no packet of
///    its own (rule 5 of the proposal; the former notice `0x17` is gone);
///  * **sealed, in a `0x23`** where are you (`mailbox_pair.dart`) — the
///    same list, under `K_AB`;
///  * **in the clear, in a `0x22`** (`forward.dart`) — the next addresses,
///    count 1..3.
///
/// Layout: count (1 B) + per address type (1) + address (4/16) + port (2),
/// the address codec of the card (`card_address.dart`). At most
/// 1 + 3 × 19 = 58 B. With [withKeys] (S407 a') the count byte carries
/// [kKeysFollow] and every address is followed by a flag and, with flag 1,
/// its node's record key (32 B, §11.9): at most 1 + 3 × 52 B. A 4.2.3 reader
/// rejects that count byte (`398a6e40` `neighbour_list.dart`: count 0..3),
/// so the keyed form goes only where it is read: the memory, and a contact
/// that showed it reads it (owner 09.10.2026, mixed operation "B";
/// `neighbour_keys.dart`) — the bit then stands even without a key, which is
/// how the contact learns the same of this side. Never the clear `0x22`,
/// never a group entry (every member reads it). This reader takes both.
///
/// With a stamp (F10, §9.2 step 2, S440 E-3) the count byte carries
/// [kStampFollows] and 4 B follow the last address (or its key field): the
/// list stamp in Unix seconds, big endian. 4.2.8 and 4.2.9 reject that count
/// byte the same way, so a stamp goes only to a contact that showed it reads
/// one (`neighbour_stamp.dart`) and only [neighbourListReadStamped] takes it;
/// [neighbourListRead] rejects it like 4.2.9.
///
/// With a renewal part (D-161, §4.3, §9.2) the count byte carries
/// [kPartFollows] and 1 + 32 B follow the stamp (or the last address): the
/// number of links of the sender's rotation chain and the part. 4.2.8 and
/// 4.2.9 reject that count byte as they reject a stamp (count 16 and more),
/// so a part goes only in a message or acknowledgement in the signed form to
/// a peer that showed the bit for signed key changes (`mailbox_pair_renewal.dart`),
/// and only [neighbourListReadPart] takes it.
///
/// With a prekey batch (U-0, §4.6, §9.2) the count byte carries
/// [kBatchFollows] and the batch (1,712 B, `prekey_batch.dart`) stands between
/// the stamp and the part. 4.2.8 and 4.2.9 reject that count byte the same way,
/// so a batch goes only to a peer that showed it reads one-time prekeys
/// (`prekey_capability.dart`), and only [neighbourListReadPart] takes it.
///
/// In an acknowledgement the count byte also carries the display mark (§9.2,
/// §21.5.5): [kDisplayFollows] "this acknowledgement speaks for the display",
/// with [kDisplayWithheld] "the display is withheld" — no byte more. 4.2.8 to
/// 4.2.10 take only 0x80, 0x40, 0x20 and 0x10 out of the count and refuse the
/// list, so the mark goes only to a peer that showed the bit for it (§16.2.5),
/// and only [neighbourListReadPart] takes it. [kDisplayWithheld] alone is no
/// form: it stays in the count, which is then too large.
library;

import 'dart:typed_data';

import 'package:mycelium/card_address.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/prekey_batch.dart' show kPrekeyBatchLength;

/// At most this many fixed neighbours travel in a list (D1: up to three
/// contact seats).
const int kNeighbourListAtMost = 3;

/// Bit in the count byte: record keys follow the addresses (S407 a').
const int kKeysFollow = kinds.kBitNeighbourKeysFollow;

/// Bit in the count byte: a list stamp follows the list (F10).
const int kStampFollows = kinds.kBitNeighbourStampFollows;

/// Bit in the count byte: a renewal part follows (D-161, §4.3).
const int kPartFollows = kinds.kBitNeighbourPartFollows;

/// Bit in the count byte: a prekey batch follows (U-0, §4.6, §9.2).
const int kBatchFollows = kinds.kBitNeighbourBatchFollows;

/// Bits in the count byte of an acknowledgement: the display mark, and "the
/// display is withheld" (§9.2, §21.5.5).
const int kDisplayFollows = kinds.kBitNeighbourDisplayFollows;
const int kDisplayWithheld = kinds.kBitNeighbourDisplayWithheld;

/// Length of a renewal part (§4.3).
const int kRenewalPartLength = 32;

/// A renewal part on the wire: the number of links of the sender's rotation
/// chain and the part itself (§4.3 "Handing over", §9.2).
typedef PairPart = ({int number, Uint8List value});

/// Writes [list] as count + addresses. [least] is the smallest count the
/// place allows (`0x22`: 1). [stamp]: the list stamp behind the list;
/// [batch]: a prekey batch behind that; [part]: the renewal part behind that
/// (only in the signed form); [withheld]: the display mark of an
/// acknowledgement, `null` — none.
void neighbourListWrite(BytesBuilder b, List<CardAddress> list,
    {int least = 0,
    bool withKeys = false,
    int? stamp,
    Uint8List? batch,
    PairPart? part,
    bool? withheld}) {
  if (list.length < least || list.length > kNeighbourListAtMost) {
    throw ArgumentError('${list.length} neighbour(s), allowed '
        '$least..$kNeighbourListAtMost');
  }
  if (part != null &&
      (part.number < 1 || part.number > 255 || part.value.length != kRenewalPartLength)) {
    throw ArgumentError('renewal part: number 1..255 and $kRenewalPartLength B');
  }
  if (batch != null && batch.length != kPrekeyBatchLength) {
    throw ArgumentError('prekey batch: $kPrekeyBatchLength B, not ${batch.length}');
  }
  final keys = withKeys;
  b.addByte(list.length |
      (keys ? kKeysFollow : 0) |
      (stamp != null ? kStampFollows : 0) |
      (batch != null ? kBatchFollows : 0) |
      (part != null ? kPartFollows : 0) |
      (withheld != null ? kDisplayFollows : 0) |
      (withheld ?? false ? kDisplayWithheld : 0));
  for (final a in list) {
    addressWrite(b, a);
    if (!keys) continue;
    final k = a.recordKey;
    b.addByte(k == null ? 0 : 1);
    if (k != null) b.add(k);
  }
  if (stamp != null) {
    b.add((ByteData(4)..setUint32(0, stamp, Endian.big)).buffer.asUint8List());
  }
  if (batch != null) b.add(batch);
  if (part != null) {
    b
      ..addByte(part.number)
      ..add(part.value);
  }
}

/// [neighbourListReadStamped] that also takes a prekey batch and a renewal
/// part behind the list, and the display mark (`withheld`; `null`: none) —
/// the sealed plaintext of a message or acknowledgement,
/// `message_plaintext.dart`.
({
  List<CardAddress> list,
  bool keyed,
  int? stamp,
  Uint8List? batch,
  PairPart? part,
  bool? withheld
}) neighbourListReadPart(Uint8List Function(int length) read, String fieldName) {
  var withPart = false, withBatch = false;
  bool? withheld;
  var first = true;
  Uint8List masked(int n) {
    final b = read(n);
    if (!first) return b;
    first = false;
    withPart = b[0] & kPartFollows != 0;
    withBatch = b[0] & kBatchFollows != 0;
    var rest = b[0] & ~kPartFollows & ~kBatchFollows;
    if (rest & kDisplayFollows != 0) {
      withheld = rest & kDisplayWithheld != 0;
      rest &= ~kDisplayFollows & ~kDisplayWithheld;
    }
    return Uint8List.fromList([rest, ...b.skip(1)]);
  }

  final l = neighbourListReadStamped(masked, fieldName,
      withKeys: true, withStamp: true);
  final batch = withBatch ? Uint8List.fromList(read(kPrekeyBatchLength)) : null;
  PairPart? part;
  if (withPart) {
    final number = read(1)[0];
    if (number == 0) throw CardFormatError('$fieldName: renewal part with number 0');
    part = (number: number, value: Uint8List.fromList(read(kRenewalPartLength)));
  }
  return (
    list: l.list,
    keyed: l.keyed,
    stamp: l.stamp,
    batch: batch,
    part: part,
    withheld: withheld
  );
}

/// Counterpart to [neighbourListWrite] without a stamp; throws
/// [CardFormatError] on a count outside [least]..[kNeighbourListAtMost], a
/// stamp bit or a broken address.
List<CardAddress> neighbourListRead(
        Uint8List Function(int length) read, String fieldName,
        {int least = 0, bool withKeys = false}) =>
    neighbourListReadStamped(read, fieldName, least: least, withKeys: withKeys)
        .list;

/// Counterpart to [neighbourListWrite]: the list, whether it carried the
/// S407 key bit, and — only with [withStamp] — its list stamp (`null`:
/// none). Without [withStamp] a stamp bit makes the count too large.
({List<CardAddress> list, bool keyed, int? stamp}) neighbourListReadStamped(
    Uint8List Function(int length) read, String fieldName,
    {int least = 0, bool withKeys = false, bool withStamp = false}) {
  final byte = read(1)[0];
  final keys = withKeys && byte & kKeysFollow != 0;
  final stamped = withStamp && byte & kStampFollows != 0;
  final n = byte &
      ~(withKeys ? kKeysFollow : 0) &
      ~(withStamp ? kStampFollows : 0);
  if (n < least || n > kNeighbourListAtMost) {
    throw CardFormatError('$fieldName: $n address(es), allowed '
        '$least..$kNeighbourListAtMost');
  }
  final list = [
    for (var i = 0; i < n; i++)
      () {
        final a = addressRead(read, fieldName);
        if (!keys) return a;
        final flag = read(1)[0];
        if (flag > 1) throw CardFormatError('$fieldName: key flag $flag');
        return flag == 1 ? a.withRecordKey(read(32)) : a;
      }(),
  ];
  final stamp = stamped ? ByteData.sublistView(read(4)).getUint32(0) : null;
  return (list: list, keyed: neighbourListShowsKeys(byte), stamp: stamp);
}

/// Whether the list starting with [countByte] carries the bit: its writer
/// reads keyed lists (S407).
bool neighbourListShowsKeys(int countByte) => countByte & kKeysFollow != 0;

/// [list] without duplicates, in its order, at most [kNeighbourListAtMost].
List<CardAddress> neighbourListClean(Iterable<CardAddress> list) {
  final out = <CardAddress>[];
  for (final a in list) {
    if (out.length == kNeighbourListAtMost) break;
    if (!out.any((x) => x.equal(a))) out.add(a);
  }
  return out;
}

/// Whether [a] and [b] name the same addresses in the same order.
bool neighbourListEqual(List<CardAddress> a, List<CardAddress> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!a[i].equal(b[i])) return false;
  }
  return true;
}
