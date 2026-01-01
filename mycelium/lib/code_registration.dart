/// The registration of the own codes with the fixed neighbour (V4.2 §8.1, §5.5;
/// proposal M, S391).
///
/// ── WHAT TRAVELS ────────────────────────────────────────────────────────────
///
/// The codes under which the contacts of this device reach it — for
/// TODAY and TOMORROW (UTC). One list per day, padded with random codes
/// to a multiple of [kCodesPerPiece] (at least one), so that its
/// length says little about the number of contacts. A piece carries exactly
/// [kCodesPerPiece] codes and travels in ONE packet of its own, `0x24`,
/// which the fixed neighbour answers with `0x25` (§8.1 table):
///
/// ```
/// 0x24 | day u32 BE | piece u8 | pieces u8 | count u8 | device code 16 B
///                                                     | count × 16 B
/// 0x25 | day u32 BE | piece u8 [| record key 32 B] [| evidence u8]
/// ```
///
/// Two bits of the pieces byte say what the device reads in the `0x25`:
/// 0x80 the record key (S407 a'), 0x40 the evidence byte (D-113, S417) —
/// `1` when the neighbour's own reachability is evidenced (§11.8a), else
/// `0`. A neighbour sends each part only to a `0x24` with its bit, so a
/// 4.2.3 device (no bit; reads only 6 B) and a 4.2.4–4.2.6 device (bit 0x80;
/// reads only 6 or 38 B) never get a length they refuse. Both read the pieces
/// byte only into their log (4.2.3's refusal `p[4] >= p[5]` stays false).
///
/// A third bit, 0x20, says the device reads list stamps (F10, §9.2, S440
/// E-3 1a). The count runs 1..32, and 32 IS 0x20: with 32 pieces the bit is
/// not set and the low six bits are the count; a reader takes 0x20 as the
/// bit only when the low five bits are not all zero. 4.2.8 and 4.2.9 mask
/// only 0x80|0x40 — the bit raises their count, `p[4] >= pieces` stays
/// false, and the count goes only into their log.
///
/// The keeper bit (R-1 a, owner S447 E-10): to a `0x24` with 0x40 AND 0x20
/// the evidence byte is `3` when the neighbour is a keeper (§16.2.5
/// "Keepers": an always-on desktop with evidenced reachability that builds
/// that section) — the fixed neighbour shows the capability here, the third
/// stage of the owner's keeper list. 4.2.8 and 4.2.9 never set 0x20 (their
/// pieces byte is `pieces | 0xC0`, and 32 pieces read as the count) and
/// read the byte as `== 1`: they get `0`/`1` only, as before. A device
/// with 32 pieces cannot show 0x20 and learns no keeper bit.
///
/// Every piece stands for itself: the neighbour registers what arrives, and
/// needs no order (`code_table.dart`). The piece counter only says
/// how many belong to a list.
///
/// ── THE DEVICE CODE (S392, option B) ─────────────────────────────────────
///
/// The DEVICE's own code: 16 B, randomly drawn on first start, afterwards
/// restart-proof (`host_memory.dart`, like the fixed port). The neighbour
/// keeps its table by it instead of by `address:port`.
///
/// Why it has to exist: until S392 the neighbour recognised a device by the
/// source address of the registration — exactly the quantity that changes on a move
/// (NAT rebinding, Wi-Fi → cellular, new port mapping). "Whoever registers
/// first keeps the code" (§8.1) then rejected the registration of the OWN
/// device, and step 3 failed for 24–48 h for ALL contacts
/// (`berichte/S392-M2-ADRESSWECHSEL.md`, finding B-1). With the device code
/// the sentence stays literally in force — "whoever" now means the device.
///
/// It reveals nothing: it travels exclusively in the pairwise shell to the
/// fixed neighbour, which holds the table anyway. And it is a **code**,
/// not a new noun of the delivery layer (§3.6).
///
/// ── WHEN ─────────────────────────────────────────────────────────────────
///
/// At the edges of §8.1 only — the list changed, the UTC day changed, a
/// fixed neighbour is new — never on a timer of its own and never inside
/// cover (§5.5; F-B, owner 06.10.2026: until then the pieces rode cover and
/// keep-alive packets without an answer, so a lost one was never sent again
/// and an answered one confirmed nothing). A rebuild happens when one of the
/// lists, the UTC day or the fixed neighbour has changed — measured by a
/// fingerprint. Sending, answer deadline and the one re-send:
/// `code_registration_send.dart`.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/code_table.dart' show kCodesPerDevice;
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/pair.dart' show kCodeLength;

/// Codes per piece — and the multiple to which padding happens.
const int kCodesPerPiece = 64;

/// Codes per day: two days fit together within the limit per device.
const int kCodesPerDay = kCodesPerDevice ~/ 2;

/// Day, piece counter and count — the device code stands before them.
const int _kBeforeCode = 4 + 1 + 1 + 1;
const int _kHeader = _kBeforeCode + kCodeLength;

/// Length of a piece: 23 + 64 × 16 = 1047 B; behind its kind byte one
/// `0x24` of 1048 B, one part of the splitter (`kMaxPayload`, 1158 B).
const int kPieceLength = _kHeader + kCodesPerPiece * kCodeLength;

/// Length of a `0x25`: kind, day, piece — and, from a neighbour that writes
/// an address record (§11.9), its record key (S407 a'): the registering
/// device names it with the neighbour's address to its contacts. The
/// evidence byte (D-113) adds one: 6, 7, 38 or 39 B, each length one form.
const int kRegisteredLength = 1 + 4 + 1;
const int kRegisteredKeyedLength = kRegisteredLength + 32;

/// The `0x24` that carries [piece] (`registrationBuild`).
Uint8List registrationPacket(Uint8List piece) =>
    Uint8List(1 + piece.length)
      ..[0] = kinds.kRegistration
      ..setRange(1, 1 + piece.length, piece);

/// The `0x25` answering the piece [piece] of day [day], with [recordKey]
/// when this node writes an address record, and with the evidence byte when
/// [evidenced] is not `null` — only for a `0x24` that set bit 0x40 (D-113).
/// [keeper] adds the keeper bit to an evidenced byte — only for a `0x24`
/// that set 0x20 as well (R-1 a, see the header).
Uint8List registeredPacket(int day, int piece,
    [Uint8List? recordKey, bool? evidenced, bool keeper = false]) {
  final head = recordKey == null ? kRegisteredLength : kRegisteredKeyedLength;
  final p = Uint8List(head + (evidenced == null ? 0 : 1))..[0] = kinds.kRegistered;
  ByteData.sublistView(p).setUint32(1, day);
  p[5] = piece;
  if (recordKey != null) p.setRange(kRegisteredLength, head, recordKey);
  if (evidenced != null) {
    p[head] = evidenced ? (keeper ? _kEvidencedKeeper : _kEvidenced) : 0;
  }
  return p;
}

/// The values of the evidence byte (§8.1): `1` evidenced, `3` evidenced and
/// a keeper (R-1 a); `0` neither. Values, like the `1` of D-113, not kinds.
const int _kEvidenced = 1;
const int _kEvidencedKeeper = 3;

/// Reads a `0x25`; `null` if it is none. Never throws. [evidenced] is `null`
/// when the `0x25` carries no evidence byte — a neighbour of an earlier 4.2
/// version says nothing about its reachability (§5.2). [keeper]: the byte
/// is `3`, the neighbour showed the keeper capability (R-1 a).
({int day, int piece, Uint8List? recordKey, bool? evidenced, bool keeper})?
    registeredRead(Uint8List p) {
  final keyed = p.length == kRegisteredKeyedLength || p.length == kRegisteredKeyedLength + 1;
  final plain = p.length == kRegisteredLength || p.length == kRegisteredLength + 1;
  if (!(keyed || plain) || p[0] != kinds.kRegistered) return null;
  final head = keyed ? kRegisteredKeyedLength : kRegisteredLength;
  return (
    day: ByteData.sublistView(p).getUint32(1),
    piece: p[5],
    recordKey: keyed
        ? Uint8List.fromList(Uint8List.sublistView(p, kRegisteredLength, head))
        : null,
    evidenced: p.length == head
        ? null
        : p[head] == _kEvidenced || p[head] == _kEvidencedKeeper,
    keeper: p.length != head && p[head] == _kEvidencedKeeper,
  );
}

/// Day and piece of a piece (`registrationBuild`) — the key its `0x25` names.
({int day, int piece}) pieceKey(Uint8List piece) =>
    (day: ByteData.sublistView(piece).getUint32(0), piece: piece[4]);

/// Bit in the pieces byte of a `0x24`: the registering device reads a `0x25`
/// that carries the neighbour's record key (S407 a'). A device of 4.2.3 sets
/// it not and reads only the six-byte `0x25` — it gets that; it uses the
/// pieces byte for nothing but its log, so the bit costs it nothing either.
const int kReadsKeyedRegistered = kinds.kBitReadsKeyedRegistered;

/// Bit in the pieces byte of a `0x24`: the registering device reads a `0x25`
/// that ends in the evidence byte (D-113, §8.1). Older 4.2 devices neither
/// set it nor answer it — their `0x25` says nothing (§5.2: address rule).
const int kReadsEvidenceRegistered = kinds.kBitReadsEvidenceRegistered;

/// Bit in the pieces byte of a `0x24`: the registering device reads list
/// stamps (F10) — never with 32 pieces, see the file header.
const int kReadsStampsRegistered = kinds.kBitReadsStampsRegistered;

/// A read piece.
typedef RegisterPiece = ({
  int day,
  Uint8List device,
  int piece,
  int pieces,
  bool readsKey,
  bool readsEvidence,
  bool readsStamps,
  List<Uint8List> codes
});

/// A fresh device code. Only the first start of a device draws one
/// (`HostMemory.devicesCodeSet`); a node without memory
/// gets one per run so that it does not stand there without one.
Uint8List newDevicesCode([Random? random]) {
  final z = random ?? Random.secure();
  return Uint8List.fromList(List.generate(kCodeLength, (_) => z.nextInt(256)));
}

/// Splits the codes of a day into pieces.
List<Uint8List> registrationBuild(
    int day, Uint8List device, List<Uint8List> codes, Random random) {
  if (device.length != kCodeLength) {
    throw ArgumentError('device code ${device.length} B, $kCodeLength expected');
  }
  final list = codes.length > kCodesPerDay ? codes.sublist(0, kCodesPerDay) : codes;
  final target = max(kCodesPerPiece,
      (list.length + kCodesPerPiece - 1) ~/ kCodesPerPiece * kCodesPerPiece);
  final all = [
    ...list,
    for (var i = list.length; i < target; i++)
      Uint8List.fromList(List.generate(kCodeLength, (_) => random.nextInt(256))),
  ]..shuffle(random);
  final pieces = target ~/ kCodesPerPiece;
  // F10: 32 pieces are 0x20 themselves — then the bit stays off.
  final stamps = pieces < kReadsStampsRegistered ? kReadsStampsRegistered : 0;
  return [
    for (var s = 0; s < pieces; s++)
      (() {
        final b = BytesBuilder(copy: false)
          ..add((ByteData(4)..setUint32(0, day)).buffer.asUint8List())
          ..addByte(s)
          ..addByte(pieces | kReadsKeyedRegistered | kReadsEvidenceRegistered | stamps) // S407 a', D-113, F10
          ..addByte(kCodesPerPiece)
          ..add(device);
        for (var i = 0; i < kCodesPerPiece; i++) {
          b.add(all[s * kCodesPerPiece + i]);
        }
        return b.toBytes();
      })(),
  ];
}

/// Reads a piece; `null` if it is none. Never throws.
RegisterPiece? registrationRead(Uint8List p) {
  if (p.length < _kHeader) return null;
  final d = ByteData.sublistView(p);
  final count = p[6];
  final low = p[5] & ~(kReadsKeyedRegistered | kReadsEvidenceRegistered);
  // F10: 0x20 alone is the count 32; with more low bits it is the bit.
  final stamps = low != kReadsStampsRegistered && low & kReadsStampsRegistered != 0;
  final pieces = stamps ? low & ~kReadsStampsRegistered : low;
  if (p.length != _kHeader + count * kCodeLength || p[4] >= pieces) return null;
  return (
    day: d.getUint32(0),
    device: Uint8List.fromList(Uint8List.sublistView(p, _kBeforeCode, _kHeader)),
    piece: p[4],
    pieces: pieces,
    readsKey: p[5] & kReadsKeyedRegistered != 0,
    readsEvidence: p[5] & kReadsEvidenceRegistered != 0,
    readsStamps: stamps,
    codes: [
      for (var i = 0; i < count; i++)
        Uint8List.fromList(Uint8List.sublistView(
            p, _kHeader + i * kCodeLength, _kHeader + (i + 1) * kCodeLength)),
    ],
  );
}

/// The state of the own registration: what is still to be sent.
class Registrant {
  /// The codes of a day (all mailboxes together).
  final Iterable<Uint8List> Function(int day) codes;

  /// The own code of this device — in EVERY piece.
  final Uint8List device;
  final Random _random;

  String? _sent;
  String? _planned;
  final List<Uint8List> _pieces = [];

  /// Counters — read only.
  int piecesSent = 0;
  int listenBuilt = 0;

  Registrant(this.codes, {required this.device, Random? random})
      : _random = random ?? Random.secure();

  /// How many pieces are still outstanding (after the last [next]).
  int get pending => _pieces.length;

  /// The next piece for the fixed neighbour [fixed] on day [today] —
  /// `null` if everything has been sent.
  Uint8List? next(String fixed, int today) {
    final todayCodes = codes(today).toList();
    final tomorrowCodes = codes(today + 1).toList();
    final fingerprint = _fingerprint(fixed, today, todayCodes, tomorrowCodes);
    if (fingerprint == _sent) return null;
    if (fingerprint != _planned) {
      _planned = fingerprint;
      _unheard = false; // what stayed unanswered is replaced by this list
      listenBuilt++;
      _pieces
        ..clear()
        ..addAll(registrationBuild(today, device, todayCodes, _random))
        ..addAll(registrationBuild(today + 1, device, tomorrowCodes, _random));
    }
    return _pieces.isEmpty ? null : _pieces.first;
  }

  /// The last delivered piece has gone out.
  void sent() {
    if (_pieces.isEmpty) return;
    _pieces.removeAt(0);
    piecesSent++;
    if (_pieces.isEmpty) _sent = _planned;
  }

  /// Forgets the state — the next opportunity sends everything anew.
  void forget() {
    _sent = null;
    _planned = null;
    _pieces.clear();
  }

  /// A piece of the list that went out last stayed without its `0x25`: the
  /// list does not count as delivered (§8.1, D-198). Nothing is sent here.
  bool _unheard = false;
  void unheard() => _unheard = true;

  /// The neighbour answered: a list left [unheard] is due once more — once,
  /// because building it anew ([next]) clears the mark.
  void heard() {
    if (_unheard) forget();
  }

  static String _fingerprint(
      String fixed, int today, List<Uint8List> a, List<Uint8List> b) {
    String list(List<Uint8List> l) =>
        (l.map(_hex).toList()..sort()).join();
    final h = SodiumFFI()
        .sha256(utf8.encode('$fixed|$today|${list(a)}|${list(b)}'));
    return _hex(h);
  }
}

String _hex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
