/// A door entry — where a quiet door listens on TCP 443 and the key a caller
/// proves to it (S428 "Ja, leise Tür auf 443"; S457 E-17 A-F1 a, A-F4 b;
/// draft `berichte/S457-VORLAGE-443-VOLL.md` part A §3).
///
/// ── LAYOUT ──────────────────────────────────────────────────────────────────
///
/// ```
/// count (1 B, 1–3)
/// per entry: type (1) + address (4/16) + port (2)  — the card's codec
///            | door key (16 B)
/// ```
///
/// At most 1 + 3 × (19 + 16) = 106 B. The same bytes travel in two places
/// only (A-F4 b): behind the invitation line as `.d` (`card_door.dart`) and
/// in cover as content `0x07` (`cover_stream_content.dart`). There is no
/// relay event for doors.
///
/// The door key is drawn once per door and kept (`door_store.dart`): an
/// invitation that names the door stays usable as long as the door lives.
/// Whoever holds an entry may knock; whoever does not gets no byte back
/// (`door_proof.dart`).
library;

import 'dart:typed_data';

import 'package:mycelium/card.dart'
    show CardAddress, CardFormatError, addressRead, addressWrite;

/// The port a door listens on: the one port a port allowlist lets out.
const int kDoorPort = 443;

/// The length of a door key.
const int kDoorKeyLength = 16;

/// At most this many doors stand in one line or one cover packet, and a
/// caller opens at most this many tunnels at once (draft §3 "Höchstens 3").
const int kDoorsAtMost = 3;

class DoorEntry {
  /// Where the door listens — type, address and port [kDoorPort].
  final CardAddress address;

  /// The door key ([kDoorKeyLength] B).
  final Uint8List key;

  DoorEntry(this.address, Uint8List key) : key = Uint8List.fromList(key) {
    if (key.length != kDoorKeyLength) {
      throw ArgumentError('door key must be $kDoorKeyLength bytes, '
          'was ${key.length}');
    }
  }

  /// Same address (key not compared): one door, one place in a list.
  bool sameAddress(DoorEntry o) => address.equal(o.address);

  /// Same address and same key.
  bool same(DoorEntry o) {
    if (!sameAddress(o) || o.key.length != key.length) return false;
    var d = 0;
    for (var i = 0; i < key.length; i++) {
      d |= key[i] ^ o.key[i];
    }
    return d == 0;
  }

  @override
  String toString() => 'door $address';
}

/// Writes [l] (1 to [kDoorsAtMost] entries) — a longer list is a programming
/// error of the caller.
void doorsWrite(BytesBuilder b, List<DoorEntry> l) {
  if (l.isEmpty || l.length > kDoorsAtMost) {
    throw ArgumentError('${l.length} doors, 1 to $kDoorsAtMost');
  }
  b.addByte(l.length);
  for (final e in l) {
    addressWrite(b, e.address);
    b.add(e.key);
  }
}

/// Reads what [doorsWrite] wrote; throws [CardFormatError] on anything else.
List<DoorEntry> doorsRead(Uint8List Function(int length) read) {
  final n = read(1)[0];
  if (n == 0 || n > kDoorsAtMost) {
    throw CardFormatError('door count $n, 1 to $kDoorsAtMost');
  }
  return [
    for (var i = 0; i < n; i++)
      DoorEntry(addressRead(read, 'door ${i + 1}'),
          Uint8List.fromList(read(kDoorKeyLength))),
  ];
}

/// [doorsWrite] as bytes.
Uint8List doorsBytes(List<DoorEntry> l) {
  final b = BytesBuilder();
  doorsWrite(b, l);
  return b.toBytes();
}

/// [doorsRead] over the whole of [raw]; `null` when it is not exactly a door
/// list. Never throws — what comes from outside is nothing to fail on.
List<DoorEntry>? doorsFrom(Uint8List raw) {
  var i = 0;
  Uint8List read(int n) {
    if (i + n > raw.length) throw CardFormatError('door list too short');
    return Uint8List.sublistView(raw, i, i += n);
  }

  try {
    final l = doorsRead(read);
    return i == raw.length ? l : null;
  } on Object {
    return null;
  }
}
