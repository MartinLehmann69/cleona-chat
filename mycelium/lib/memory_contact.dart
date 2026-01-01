/// The remembered contact and its section in the file layout of the memory.
///
/// ── WHY THIS FILE EXISTS ─────────────────────────────────────────
///
/// Proposal M (S391) gives the contact three more fields — `s_AB`, the
/// day keys of the contact and the point in time of the last own
/// shipment of them —, and `memory.dart` stood at 392 lines. The
/// cut is the same as with `memory_invitation.dart`: over there
/// stands WHAT is remembered and how it is handled, here ONE section
/// of the file layout including the type it carries. `memory.dart` re-exports
/// this file.
///
/// ── FILE LAYOUT PER CONTACT (version 17) ───────────────────────────────
/// ```
/// name: u16 length + UTF-8
/// | address (Address.length, 3240 B since version 17: with the identifier)
/// | its rotation chain (1 + 5357·n B)        — version 17
/// | since (u64 ms)
/// | lastSeen (flag + address)                — version 12
/// | card addresses (count byte + addresses)  — version 13
/// | neighbours (`neighbour_list.dart`, with record keys S407) — version 16
/// | s_AB: flag (1 B) + 32 B                  — version 14
/// | day keys: count (1 B), per day (u32) + key 32 B
/// | own day keys last sent (u64 ms, 0 = never)
/// | never a fixed neighbour (1 B, 0x00/0x01) — version 16;
///   bit 0x02: reads keyed neighbour lists (S407, still version 17);
///   bit 0x04: `lastSuccess` follows (S407 P11, still version 17);
///   bit 0x08: reads list stamps (F10, still version 17);
///   bit 0x10: the kept list stamp follows (F10, still version 17);
///   bit 0x20: the renewal of the pair secret follows (D-161, still 17);
///   bit 0x40: the acknowledged own KEM generation follows (D-161, still 17)
/// | own chain acknowledged (1 B, 0x00/0x01)  — version 17
/// | lastSuccess (u64 ms) — only with bit 0x04 (§6.3)
/// | neighboursStamp (u32, Unix seconds) — only with bit 0x10 (§9.2)
/// | renewal (`pair_renewal.dart`) — only with bit 0x20 (§4.3)
/// | keyStateAcked (u64) — only with bit 0x40 (§4.5.4)
/// ```
///
/// Bit 0x04 and its eight bytes stand only once a delivery to the contact was
/// acknowledged: a contact without one is written byte for byte as before, and
/// a file without the bit reads as before (D-21, within 4.2). The same holds
/// for 0x08 and 0x10 (S440 E-3): a contact that never showed stamps is written
/// as before; a 4.2.9 file reads with `readsStamps` false and stamp 0. And for
/// 0x20 and 0x40 (D-161): without a renewal and without an acknowledged own
/// KEM generation the contact is written as before; a 4.2.8/4.2.9 file reads
/// as "no renewal, nothing acknowledged".
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/identity/rotation_chain.dart';
import 'package:mycelium/memory_invitation.dart' show MemoryError, Reader;
import 'package:mycelium/card_address.dart';
import 'package:mycelium/neighbour_list.dart';
import 'package:mycelium/pair.dart' show kPairRandomLength;
import 'package:mycelium/pair_renewal.dart';
import 'package:mycelium/envelope.dart';

export 'package:mycelium/pair_renewal.dart' show PairRenewal;

/// At most this many day keys of a contact lie at the contact:
/// the 31 of the last shipment and one each as tolerance for the clock of both
/// sides at both ends (proposal M §5.4: "the next 31 days").
const int kDayKeyAtMost = 31 + 2;

/// At most this many fixed neighbours of a contact are kept — as many as
/// a device holds contact seats (§5.2, proposal "contacts as fixed
/// neighbours", D1).
const int kContactNeighboursAtMost = 3;

/// A remembered contact: [Address], display name, point in time of
/// coming about, the most recently OBSERVED address including port, the
/// addresses of its card, its fixed neighbours and — since proposal M —
/// the pair data.
///
/// ── TWO ORIGINS, AND THE DIFFERENCE IS NORMATIVE (§6.2) ──────────
///
/// §6.2 lists what a node knows about another, and separates
/// the sources in doing so: "the card", "received packets" and "own attempts".
/// §6.3 lists them as separate fields — `lastSeenAddress` next to
/// `cardAddresses`.
///
///  * [lastSeen] is **evidence**: a packet came from there.
///  * [cardsAddresses] and [neighbours] are the **claim** of the
///    peer. A card address never overrides an observed route.
///
/// Until S390 a contact had only the field pair of the observed address
/// (finding B-1, `berichte/S390-EVAL-NACHRICHT.md`); since version 12 the
/// evidence is typed like the claim, since version 13 the card carries
/// no roles any more (classification on every access, `address_class.dart`).
class Contact {
  final Address address;
  final String displayName;
  final DateTime since;

  /// The last OBSERVED address (§6.2 „received packets").
  final CardAddress? lastSeen;

  /// The last acknowledged delivery to the contact (§6.3 `lastSuccess`) —
  /// `null`: none yet. Local, travels nowhere (§6.3 "never exchanged").
  final DateTime? lastSuccess;

  /// The addresses that the peer has named for itself in its card
  /// — in ITS order of preference, at most four (§15.2),
  /// without classification.
  final List<CardAddress> cardsAddresses;

  /// The peer's fixed neighbours — step 3 (§8.1), at most
  /// [kContactNeighboursAtMost], in the peer's order. They belong to third
  /// parties. Origin: the card (joiner), the request (inviter, proposal M
  /// §5.7), a `0x23` or a notice of the contact about a change ("only
  /// contacts get the new address", §8.1). ONE list for all of them — the
  /// most recent statement replaces the whole list.
  final List<CardAddress> neighbours;

  /// The user excluded this contact from the fixed seats (§5.2; proposal
  /// "contacts as fixed neighbours", D2 = a): its devices never take one.
  /// Local, travels nowhere.
  final bool neverFixedNeighbour;

  /// `s_AB` (proposal M §5.2) — 32 B, or `null` without a pair.
  final Uint8List? pairRandom;

  /// The public day keys of the contact (§8.2 of the proposal),
  /// UTC day → 32 B.
  final Map<int, Uint8List> dayKey;

  /// When THIS identity last sent the contact its own
  /// day keys — `null`: never.
  final DateTime? dayKeySent;

  /// The contact has acknowledged an envelope that carried THIS identity's
  /// rotation chain (§4.5.4, E-A7): from then on envelopes to it leave the
  /// chain out. Set back for every contact at the next rotation
  /// (`mailbox_rotation.dart`).
  final bool chainAcked;

  /// The contact showed it reads keyed neighbour lists (S407, owner
  /// 09.10.2026 "B"): only then do lists to it carry record keys.
  final bool readsKeys;

  /// The contact showed it reads list stamps (§9.2, F10): only then do lists
  /// to it carry one (`neighbour_stamp.dart`).
  final bool readsStamps;

  /// The list stamp of [neighbours] (Unix seconds; 0: none kept) — a list
  /// with a stamp replaces them only when its stamp is later (§9.2).
  final int neighboursStamp;

  /// The renewal of the pair secret with this contact (D-161, §4.3) —
  /// `null`: none. Changed in place (`mailbox_pair_renewal.dart`).
  PairRenewal? renewal;

  /// The own KEM generation (`state`) the contact acknowledged an envelope
  /// carrying (§4.5.4, key signature G-B) — -1: none. Survives the restart.
  int keyStateAcked;

  Contact({
    required this.address,
    required this.displayName,
    required this.since,
    this.lastSeen,
    this.lastSuccess,
    List<CardAddress> cardsAddresses = const [],
    List<CardAddress> neighbours = const [],
    this.neverFixedNeighbour = false,
    this.pairRandom,
    Map<int, Uint8List> dayKey = const {},
    this.dayKeySent,
    this.chainAcked = false,
    this.readsKeys = false,
    this.readsStamps = false,
    this.neighboursStamp = 0,
    this.renewal,
    this.keyStateAcked = -1,
  })  : cardsAddresses = List.unmodifiable(cardsAddresses),
        neighbours = List.unmodifiable(neighbours),
        dayKey = Map.unmodifiable(dayKey) {
    if (neighbours.length > kContactNeighboursAtMost) {
      throw ArgumentError('at most $kContactNeighboursAtMost neighbours, '
          'were ${neighbours.length}');
    }
    final s = pairRandom;
    if (s != null && s.length != kPairRandomLength) {
      throw ArgumentError('s_AB must have $kPairRandomLength B');
    }
    if (dayKey.length > kDayKeyAtMost ||
        dayKey.values.any((pk) => pk.length != 32)) {
      throw ArgumentError('Day keys: at most '
          '$kDayKeyAtMost, 32 B each');
    }
  }

  /// The same contact with a different [Address] — everything else stays.
  Contact withAddress(Address a) => Contact(
      address: a,
      displayName: displayName,
      since: since,
      lastSeen: lastSeen,
      lastSuccess: lastSuccess,
      cardsAddresses: cardsAddresses,
      neighbours: neighbours,
      neverFixedNeighbour: neverFixedNeighbour,
      pairRandom: pairRandom,
      dayKey: dayKey,
      dayKeySent: dayKeySent,
      chainAcked: chainAcked,
      readsKeys: readsKeys,
      readsStamps: readsStamps,
      neighboursStamp: neighboursStamp,
      renewal: renewal,
      keyStateAcked: keyStateAcked);
}

/// The same contact with the chain acknowledgement [acked] and — with
/// [dayKeysDue] — no record of the last day-key shipment: what an Emergency
/// Key Rotation sets back for every contact (§4.5.4, §8.2).
Contact contactWithChainState(Contact k,
        {required bool acked, bool dayKeysDue = false}) =>
    Contact(
        address: k.address,
        displayName: k.displayName,
        since: k.since,
        lastSeen: k.lastSeen,
        lastSuccess: k.lastSuccess,
        cardsAddresses: k.cardsAddresses,
        neighbours: k.neighbours,
        neverFixedNeighbour: k.neverFixedNeighbour,
        pairRandom: k.pairRandom,
        dayKey: k.dayKey,
        dayKeySent: dayKeysDue ? null : k.dayKeySent,
        chainAcked: acked,
        readsKeys: k.readsKeys,
        readsStamps: k.readsStamps,
        neighboursStamp: k.neighboursStamp,
        renewal: k.renewal,
        keyStateAcked: k.keyStateAcked);

/// An address as memory keeps it: its bytes, then its rotation chain in the
/// wire form (`rotation_chain.dart`, 1 B for none). Every place that keeps
/// an address keeps its proof — without it a rotated contact would lose its
/// founding key and with it `K_AB` (§4.3) at the next restart.
void addressChainWrite(BytesBuilder b, Address a) {
  b.add(a.toBytes());
  b.add(a.chain.toWire());
}

/// Counterpart to [addressChainWrite]. The chain was checked when the
/// address was accepted; memory is this device's own encrypted file, so it
/// is not checked again (`proven`) — only its form.
Address addressChainRead(Reader l) {
  final raw = l.bytes(Address.length);
  final n = l.byte();
  if (n > kRotationChainMaxLinks) {
    throw MemoryError('chain of $n links, at most $kRotationChainMaxLinks');
  }
  final wire = (BytesBuilder()
        ..addByte(n)
        ..add(l.bytes(kChainLinkWireLength * n)))
      .toBytes();
  final keys = ChainKeys(Uint8List.sublistView(raw, 32, 64),
      Uint8List.sublistView(raw, 64, 64 + OqsFFI.mlDsaPublicKeyLength));
  try {
    return Address.outBytes(raw,
        chain: RotationChain.fromWire(wire, keys), proven: true);
  } on RotationChainError catch (e) {
    throw MemoryError('$e');
  }
}

/// Writes [k] in the layout from the header of this file.
void contactWrite(BytesBuilder b, Contact k) {
  final name = utf8.encode(k.displayName);
  b.add(_u16(name.length));
  b.add(name);
  addressChainWrite(b, k.address);
  b.add(_u64(k.since.millisecondsSinceEpoch));
  optionalAddressWrite(b, k.lastSeen);
  addressesWrite(b, k.cardsAddresses);
  // With record keys when known (S407 a'); without, byte for byte as before.
  neighbourListWrite(b, k.neighbours, withKeys: true);
  final s = k.pairRandom;
  b.addByte(s == null ? 0 : 1);
  if (s != null) b.add(s);
  final days = k.dayKey.keys.toList()..sort();
  b.addByte(days.length);
  for (final t in days) {
    b.add(_u32(t));
    b.add(k.dayKey[t]!);
  }
  b.add(_u64(k.dayKeySent?.millisecondsSinceEpoch ?? 0));
  final success = k.lastSuccess;
  final stamp = k.neighboursStamp;
  final r = k.renewal, acked = k.keyStateAcked;
  final renewed = r != null && !r.isEmpty;
  b.addByte((k.neverFixedNeighbour ? 1 : 0) |
      (k.readsKeys ? 2 : 0) |
      (success != null ? 4 : 0) |
      (k.readsStamps ? 8 : 0) |
      (stamp != 0 ? 16 : 0) |
      (renewed ? 32 : 0) |
      (acked >= 0 ? 64 : 0));
  b.addByte(k.chainAcked ? 1 : 0);
  if (success != null) b.add(_u64(success.millisecondsSinceEpoch));
  if (stamp != 0) b.add(_u32(stamp));
  if (renewed) pairRenewalWrite(b, r);
  if (acked >= 0) b.add(_u64(acked));
}

/// Reads a contact. Throws [MemoryError] (via [Reader]) or
/// a format exception that the caller reports as damaged.
Contact contactRead(Reader l) {
  final name = utf8.decode(l.bytes(l.u16()));
  final address = addressChainRead(l);
  final since = DateTime.fromMillisecondsSinceEpoch(l.u64());
  final seen = optionalAddressRead(l.bytes, 'zuletztGesehen');
  final card = addressesRead(l.bytes);
  final neighbours = neighbourListRead(l.bytes, 'neighbours', withKeys: true);
  final Uint8List? s = switch (l.byte()) {
    0 => null,
    1 => l.bytes(kPairRandomLength),
    final f => throw MemoryError('invalid s_AB flag $f'),
  };
  final count = l.byte();
  if (count > kDayKeyAtMost) {
    throw MemoryError('$count day keys, at most '
        '$kDayKeyAtMost');
  }
  final days = <int, Uint8List>{};
  for (var i = 0; i < count; i++) {
    days[l.u32()] = l.bytes(32);
  }
  final sent = l.u64();
  final flags = l.byte();
  if (flags > 127) throw MemoryError('invalid never-fixed flag $flags');
  final never = flags & 1 != 0;
  final acked = switch (l.byte()) {
    0 => false,
    1 => true,
    final f => throw MemoryError('invalid chain-acknowledged flag $f'),
  };
  // Bit 0x04 (S407 P11): without it, the layout before `lastSuccess` (D-21).
  final success = flags & 4 != 0 ? l.u64() : null;
  // Bits 0x08/0x10 (F10): without them, the layout of 4.2.9 (D-21).
  final stamp = flags & 16 != 0 ? l.u32() : 0;
  // Bits 0x20/0x40 (D-161): without them, the layout of 4.2.8/4.2.9.
  final renewal = flags & 32 != 0 ? pairRenewalRead(l) : null;
  final stateAcked = flags & 64 != 0 ? l.u64() : -1;
  return Contact(
    renewal: renewal,
    keyStateAcked: stateAcked,
    chainAcked: acked,
    readsKeys: flags & 2 != 0,
    readsStamps: flags & 8 != 0,
    neighboursStamp: stamp,
    address: address,
    displayName: name,
    since: since,
    lastSeen: seen,
    lastSuccess: success == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(success),
    cardsAddresses: card,
    neighbours: neighbours,
    neverFixedNeighbour: never,
    pairRandom: s,
    dayKey: days,
    dayKeySent:
        sent == 0 ? null : DateTime.fromMillisecondsSinceEpoch(sent),
  );
}

Uint8List _u16(int v) =>
    (ByteData(2)..setUint16(0, v, Endian.big)).buffer.asUint8List();
Uint8List _u32(int v) =>
    (ByteData(4)..setUint32(0, v, Endian.big)).buffer.asUint8List();
Uint8List _u64(int v) =>
    (ByteData(8)..setUint64(0, v, Endian.big)).buffer.asUint8List();

/// The same contact without its last observed address (S405 V2,
/// `memory_last_seen_clear.dart`).
Contact contactWithoutLastSeen(Contact k) => Contact(
    address: k.address,
    displayName: k.displayName,
    since: k.since,
    lastSuccess: k.lastSuccess,
    cardsAddresses: k.cardsAddresses,
    neighbours: k.neighbours,
    neverFixedNeighbour: k.neverFixedNeighbour,
    pairRandom: k.pairRandom,
    dayKey: k.dayKey,
    dayKeySent: k.dayKeySent,
    chainAcked: k.chainAcked,
    readsKeys: k.readsKeys,
    readsStamps: k.readsStamps,
    neighboursStamp: k.neighboursStamp,
    renewal: k.renewal,
    keyStateAcked: k.keyStateAcked);
