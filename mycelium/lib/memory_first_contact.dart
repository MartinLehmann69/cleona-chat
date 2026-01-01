/// What first contact through the post box (proposal E) remembers across a
/// restart — in a store file of its OWN, next to the mailbox memory.
///
/// ── WHY A SEPARATE FILE ─────────────────────────────────────────────────
///
/// The mailbox memory (`memory.dart`, version 16) is the layout 4.2.0-beta
/// wrote. A new version would make `memory_enforcer.dart` delete it on every
/// installed device — contacts, `s_AB`, day keys, routes, invitations
/// (owner decision 28.09.2026: no version change, no reading of an old
/// format). A device that ran 4.2.0-beta simply has no such file yet, and
/// an empty store is the correct state for it.
///
/// ── WHAT IT HOLDS ───────────────────────────────────────────────────────
///
///  * per WAITING request (issuer side): the requester's 31 day keys and
///    whether it came out of a post box — the decision can fall days later
///    (§12.5), and without them the answer has no way to its sender;
///  * per OPEN join (requester side): the card, the issuer's address, the
///    one-time answer code and the request's time window — the requester is
///    typically a phone whose process is killed; without them the answer it
///    collects later belongs to no join and is discarded;
///  * per invitation that still accepts (issuer side): its own sealing key
///    pair, drawn at random when issued (owner decision R-b) — written only
///    while the record accepts, so a revocation or expiry + 7 d takes the
///    secret out of this file at the next save.
///
/// ```
/// version (1 B) = 3
/// requests: count (u16) | per request: key length (1) + key (UTF-8)
///                       | collected (1 B) | first UTC day (u32)
///                       | 31 × 32 B day keys
/// joins:    count (u16) | per join: card length (u16) + card
///                       | issuer address (Address.length) + its chain
///                       | answer code 16 B | time window (u32)
///                       | pk_inv: flag (1) [+ 32 B]
///                       | request not yet placed: flag (1) [+ length (u32) + bytes]
/// keys:     count (u16) | per invitation: code 16 B | X25519 pk 32 | sk 32
///                       | ML-KEM-768 pk 1184 | sk 2400
///                       | box pk_inv 32 | sk_inv 64
/// S407, only when some join has one (may be missing — a 4.2.3 file):
/// card keys: count (u16) | per entry: join index (u16) | bits (1) — 0x01 the
///                       card neighbour's record key follows (32 B), 0x02 the
///                       issuer reads keyed lists (`card_text_key.dart`),
///                       0x04 it reads list stamps (F10)
/// S447, only when some doubling is open (then the card-key section stands,
/// with count 0 if no join has card keys):
/// crossings: count (u16) | per entry: key length (1) + identifier (hex)
///                       | own s_AB 32 B | bits (1) — 0x01 the answer's s_AB
///                       follows (32 B), 0x02 the other side's mark (16 B),
///                       0x04 the other side has completed its request
/// ```
///
/// Version 2 (S398, proposal A): the address carries the identifier and its
/// rotation chain (§4.5.4), and every invitation its random box key pair
/// (§15.1, E-A4) — until then `pk_inv` was derived from the signing key.
///
/// Version 3 (S405 F-1, owner decision 06.10.2026): an out-of-band join keeps
/// its invitation box key `pk_inv` and, until the post box took it, the
/// request (2) itself — so it goes out again, unchanged, at the next edge
/// after a restart (D-44, §9.3); a join without them is a QR/NFC one.
///
/// STILL version 3 (S407 a'): the card keys go in a trailing section, so a
/// 4.2.3 file reads unchanged. A new version would make the enforcer remove
/// the store of every updating device — its open joins — and fire the S405
/// one-shot (`memory_last_seen_clear.dart`) a second time (owner 09.10.2026:
/// 4.2.x stays compatible).
///
/// STILL version 3 (S447, D-154): the doublings of §15.5 ("Simultaneous
/// mutual requests") go in a second trailing section for the same reason; a
/// 4.2.8/4.2.9 file has none and reads as no doubling.
///
/// STILL version 3 (S448 P3, D-160): the distress records of §13.4.3 go in a
/// third trailing section (then the two before it stand, with count 0 where
/// empty); a file without it reads as no distress record:
/// ```
/// distress: count (u16) | per record: code 16 B | issue minute (u32)
///                       | 7 × (box pk 32 | box sk 64)
///                       | holders: count (1) + per holder an address
///                       | salt 16 B | waiting requests: pieces (1) + per
///                         piece the `memory_request.dart` layout (≤ 20)
/// ```
/// A distress record's waiting requests (up to 700) stand only here, never
/// in the memory a 4.2.8/4.2.9 reader decodes (≤ 20 per invitation there).
/// The record itself stays an invitation of the open kind in the memory
/// (`memory_invitation.dart`), so no reader meets an unknown kind byte.
///
/// Encrypted and written atomically like the memory ([FileEncryption]).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cleona/core/crypto/file_encryption.dart';
import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart'
    show cryptoSignSecretKeyBytes;
import 'package:mycelium/envelope.dart' show Address, KemParts;
import 'package:mycelium/card.dart';
import 'package:mycelium/invitation.dart' as inv show kGracePeriodSeconds;
import 'package:mycelium/invitation_box_values.dart'
    show DistressRecord, distressSectionRead, distressSectionWrite;
import 'package:mycelium/memory_contact.dart'
    show addressChainRead, addressChainWrite;
import 'package:mycelium/memory_invitation.dart' show MemoryError, Reader;
import 'package:mycelium/card_text_key.dart' show cardWithNeighbour;
import 'package:mycelium/pair.dart'
    show kCodeLength, kDayKeyDays, kPairRandomLength;
import 'package:mycelium/first_contact_pair.dart' show kCrossingMarkLength;

/// The file name — [FileEncryption] appends `.enc`.
const String kFileFirstContact = 'first-contact';

/// The layout version of this store — its own, independent of the memory.
const int kVersionFirstContact = 3;

/// An invitation's own secrets: its sealing keys (R-b) and its box key pair
/// (E-A4) — both random, kept together, dropped together.
typedef InvitationSecrets = ({
  KemParts kem,
  ({Uint8List pk, Uint8List sk}) box,
});

/// What a waiting request carries beyond the memory (proposal E).
typedef RequestExtras = ({bool collected, Map<int, Uint8List> dayKeys});

/// An open join as it goes to disk.
typedef RememberedJoin = ({
  Card card,
  Address counterpart,
  Uint8List answerCode,
  int window,
  Uint8List? pkInv,
  Uint8List? request,
});

/// A doubling of §15.5 ("Simultaneous mutual requests") with one party: the
/// `s_AB` this side gave it while its own request to it was open ([own]),
/// the `s_AB` of the answer to that request ([answer], `null` until it came),
/// the doubling mark of the other side's receipt ([mark]) and whether the
/// other side has shown that its own request is complete ([otherDone]).
class Crossing {
  Uint8List own;
  Uint8List? answer;
  Uint8List? mark;
  bool otherDone;
  Crossing(this.own, {this.answer, this.mark, this.otherDone = false});
}

class FirstContactStore {
  final FileEncryption _enc;
  final String _path;

  /// Key: [requestKey] of invitation code and requester.
  final Map<String, RequestExtras> requests = {};
  final List<RememberedJoin> joins = [];

  /// Key: invitation code (hex) — the invitation's own secrets.
  final Map<String, InvitationSecrets> invitationKeys = {};

  /// Key: the other party's identifier (hex) — its open doubling (§15.5).
  final Map<String, Crossing> crossings = {};

  /// Key: invitation code (hex) — the distress record of that invitation
  /// (§13.4.3, `invitation_box_values.dart`). Written while its call lives
  /// plus the grace period of §15.3, then it leaves the file.
  final Map<String, ({Uint8List code, DistressRecord record})> distress = {};

  FirstContactStore._(this._enc, this._path);

  /// The key of an invitation's sealing keys.
  static String codeKey(Uint8List code) => _hex(code);

  /// The key of a waiting request: its invitation's code and its requester.
  static String requestKey(Uint8List code, Address who) =>
      '${_hex(code)}:${_hex(who.identifier)}';

  /// Loads the store in [directory], or an empty one if there is none.
  /// Throws [MemoryError] if one lies there that cannot be read.
  static FirstContactStore open(Directory directory, Uint8List key) {
    directory.createSync(recursive: true);
    final path = '${directory.path}/$kFileFirstContact';
    final enc = FileEncryption(baseDir: directory.path, key: key);
    final s = FirstContactStore._(enc, path);
    if (File('$path.enc').existsSync()) {
      final bytes = enc.readBinaryFile(path);
      if (bytes == null) {
        throw MemoryError('$path.enc exists, but cannot be read');
      }
      s._decode(bytes);
    }
    return s;
  }

  /// An empty store in [directory] — it replaces an unreadable one at the
  /// next [save].
  static FirstContactStore empty(Directory directory, Uint8List key) =>
      FirstContactStore._(FileEncryption(baseDir: directory.path, key: key),
          '${directory.path}/$kFileFirstContact');

  void save() => _enc.writeBinaryFile(_path, _encode());

  Uint8List _encode() {
    final b = BytesBuilder()..addByte(kVersionFirstContact);
    b.add(_u16(requests.length));
    for (final e in requests.entries) {
      final k = utf8.encode(e.key);
      final days = e.value.dayKeys.keys.toList()..sort();
      if (days.length != kDayKeyDays ||
          days.last - days.first != kDayKeyDays - 1) {
        throw ArgumentError('${days.length} day keys, expected $kDayKeyDays '
            'consecutive ones');
      }
      b
        ..addByte(k.length)
        ..add(k)
        ..addByte(e.value.collected ? 1 : 0)
        ..add(_u32(days.first));
      for (final d in days) {
        b.add(e.value.dayKeys[d]!);
      }
    }
    b.add(_u16(joins.length));
    for (final j in joins) {
      final c = j.card.pack();
      b
        ..add(_u16(c.length))
        ..add(c);
      addressChainWrite(b, j.counterpart);
      b
        ..add(j.answerCode)
        ..add(_u32(j.window));
      final pk = j.pkInv, r = j.request;
      pk == null ? b.addByte(0) : (b..addByte(1)..add(pk));
      r == null ? b.addByte(0) : (b..addByte(1)..add(_u32(r.length))..add(r));
    }
    b.add(_u16(invitationKeys.length));
    for (final e in invitationKeys.entries) {
      final k = utf8.encode(e.key);
      final kem = e.value.kem;
      b
        ..addByte(k.length)
        ..add(k)
        ..add(kem.x25519Pk)
        ..add(kem.x25519Sk)
        ..add(kem.mlKemPk)
        ..add(kem.mlKemSk)
        ..add(e.value.box.pk)
        ..add(e.value.box.sk);
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    distress.removeWhere((_, d) =>
        now > d.record.expiryUnixSeconds + inv.kGracePeriodSeconds);
    _cardKeysWrite(b, joins,
        always: crossings.isNotEmpty || distress.isNotEmpty);
    _crossingsWrite(b, crossings, always: distress.isNotEmpty);
    distressSectionWrite(b, distress); // `invitation_box_values.dart`
    return b.toBytes();
  }

  void _decode(Uint8List bytes) {
    try {
      final l = Reader(bytes);
      final version = l.byte();
      if (version != kVersionFirstContact) {
        throw MemoryError('first-contact store: unknown version $version');
      }
      for (var n = l.u16(); n > 0; n--) {
        final key = utf8.decode(l.bytes(l.byte()));
        final collected = switch (l.byte()) {
          0 => false,
          1 => true,
          final f => throw MemoryError('invalid collected flag $f'),
        };
        final first = l.u32();
        requests[key] = (
          collected: collected,
          dayKeys: {
            for (var d = first; d < first + kDayKeyDays; d++) d: l.bytes(32),
          },
        );
      }
      for (var n = l.u16(); n > 0; n--) {
        final c = l.bytes(l.u16());
        joins.add((
          card: Card.unpack(c, expectedChannel: c.length > 1 ? c[1] : 0),
          counterpart: addressChainRead(l),
          answerCode: l.bytes(kCodeLength),
          window: l.u32(),
          pkInv: _flag(l) ? l.bytes(32) : null,
          request: _flag(l) ? l.bytes(l.u32()) : null,
        ));
      }
      for (var n = l.u16(); n > 0; n--) {
        invitationKeys[utf8.decode(l.bytes(l.byte()))] = (
          kem: (
            x25519Pk: l.bytes(32),
            x25519Sk: l.bytes(32),
            mlKemPk: l.bytes(OqsFFI.mlKemPublicKeyLength),
            mlKemSk: l.bytes(OqsFFI.mlKemSecretKeyLength),
          ),
          box: (pk: l.bytes(32), sk: l.bytes(cryptoSignSecretKeyBytes)),
        );
      }
      if (!l.atEnd) _cardKeysRead(l, joins);
      if (!l.atEnd) _crossingsRead(l, crossings);
      if (!l.atEnd) distressSectionRead(l, distress, requests);
      l.done();
    } on MemoryError {
      rethrow;
    } catch (e) {
      throw MemoryError('first-contact store damaged: $e');
    }
  }
}

/// The S407 trailing section (file header): per join whose card carries a
/// neighbour record key or the "reads keys" mark.
void _cardKeysWrite(BytesBuilder b, List<RememberedJoin> joins,
    {bool always = false}) {
  final at = [
    for (var i = 0; i < joins.length; i++)
      if (joins[i].card.readsKeys ||
          joins[i].card.neighbourAddress?.recordKey != null)
        i,
  ];
  if (at.isEmpty && !always) return;
  b.add(_u16(at.length));
  for (final i in at) {
    final c = joins[i].card, nk = c.neighbourAddress?.recordKey;
    b
      ..add(_u16(i))
      ..addByte((nk == null ? 0 : 1) | (c.readsKeys ? 2 : 0) | (c.readsStamps ? 4 : 0));
    if (nk != null) b.add(nk);
  }
}

void _cardKeysRead(Reader l, List<RememberedJoin> joins) {
  for (var n = l.u16(); n > 0; n--) {
    final i = l.u16(), bits = l.byte();
    if (i >= joins.length || bits > 7) {
      throw MemoryError('card keys: join $i, bits $bits');
    }
    final nk = bits & 1 != 0 ? l.bytes(32) : null;
    final j = joins[i];
    joins[i] = (
      card: cardWithNeighbour(j.card, j.card.neighbourAddress?.withRecordKey(nk),
          readsKeys: bits & 2 != 0, readsStamps: bits & 4 != 0),
      counterpart: j.counterpart,
      answerCode: j.answerCode,
      window: j.window,
      pkInv: j.pkInv,
      request: j.request,
    );
  }
}

/// The S447 trailing section (file header): the open doublings (§15.5).
void _crossingsWrite(BytesBuilder b, Map<String, Crossing> crossings,
    {bool always = false}) {
  if (crossings.isEmpty && !always) return;
  b.add(_u16(crossings.length));
  for (final e in crossings.entries) {
    final k = utf8.encode(e.key), c = e.value, a = c.answer, m = c.mark;
    b
      ..addByte(k.length)
      ..add(k)
      ..add(c.own)
      ..addByte((a == null ? 0 : 1) | (m == null ? 0 : 2) | (c.otherDone ? 4 : 0));
    if (a != null) b.add(a);
    if (m != null) b.add(m);
  }
}

void _crossingsRead(Reader l, Map<String, Crossing> crossings) {
  for (var n = l.u16(); n > 0; n--) {
    final key = utf8.decode(l.bytes(l.byte()));
    final own = l.bytes(kPairRandomLength), bits = l.byte();
    if (bits > 7) throw MemoryError('crossing $key: bits $bits');
    crossings[key] = Crossing(own,
        answer: bits & 1 != 0 ? l.bytes(kPairRandomLength) : null,
        mark: bits & 2 != 0 ? l.bytes(kCrossingMarkLength) : null,
        otherDone: bits & 4 != 0);
  }
}

bool _flag(Reader l) => switch (l.byte()) {
      0 => false,
      1 => true,
      final f => throw MemoryError('invalid flag $f'),
    };

String _hex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
Uint8List _u16(int v) =>
    (ByteData(2)..setUint16(0, v, Endian.big)).buffer.asUint8List();
Uint8List _u32(int v) =>
    (ByteData(4)..setUint32(0, v, Endian.big)).buffer.asUint8List();
