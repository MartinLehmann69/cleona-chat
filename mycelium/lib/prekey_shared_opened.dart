/// The envelopes behind the consumed keys of a Type 15 (V4.2 §14.3
/// "Consumption"; §4.6 item 3 "A second copy of an opened envelope"; §14.7
/// Type 15; §20.2). The device that opens an envelope against an own key
/// names the key AND `SHA-256(envelope)`; the device that receives the
/// notice deletes the key and keeps the hash in the same write. A copy of
/// that envelope is then a known copy there, too: discarded, not parked, not
/// counted as lost, and not acknowledged — the acknowledgement is the
/// opening device's, which may still hold it back (§9.4).
///
/// ── ON THE WIRE ─────────────────────────────────────────────────────────
/// A section of its own beside `x` (`prekey_shared.dart`):
/// ```
/// {"e": {"<pair>": [[round, first index, "<hashes, 32 B each, joined, base64>"], …]}}
/// ```
/// `x` keeps its three numbers: 4.2.10 refuses an `x` entry of any other
/// length and passes over a section it does not know, so it skips `e`.
///
/// ── KEPT UNTIL PLACED ───────────────────────────────────────────────────
/// The entry `used:<pair>:<round>:<first>` of the shared stock holds
/// `<positions>`, as 4.2.10 wrote it, or `<positions> <hash, base64> …` —
/// one write per opened envelope, as before.
///
/// ── THE MARK ON THE RECEIVING DEVICE ────────────────────────────────────
/// A [PrekeyOpened] whose identifier is zeros (`openedWithoutIdentifier`):
/// the stored form stays 48 B.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:mycelium/prekey_batch.dart';
import 'package:mycelium/prekey_pool.dart' show PrekeyPool;
import 'package:mycelium/prekey_store.dart'
    show PrekeyOpened, PrekeyRecord, kOpenedHashLength, kOpenedIdentifierLength;

/// A capsule taken in for an own batch (§4.3): the pair, the batch, the
/// capsule's bytes.
typedef PrekeyStockCapsule = ({String pair, PrekeyBatchId batch, Uint8List capsule});

/// Own keys consumed: the positions (bit j) of one batch of one pair.
typedef PrekeyStockConsumed = ({String pair, PrekeyBatchId batch, int positions});

/// The envelopes opened against the consumed keys of one batch of one pair.
typedef PrekeyStockOpened = ({String pair, PrekeyBatchId batch, List<Uint8List> hashes});

/// The entry [value] with [position] and the envelope's [hash] added.
String prekeyUsedAdd(String? value, int position, Uint8List hash) {
  final parts = (value ?? '').split(' ');
  final bits = (int.tryParse(parts.first) ?? 0) | (1 << position);
  final h = base64Encode(hash);
  return [bits, ...parts.skip(1).where((x) => x.isNotEmpty && x != h), h].join(' ');
}

/// The positions (bit j) of the entry [value].
int prekeyUsedBits(String value) => int.parse(value.split(' ').first);

/// The hashes of the entry [value]; none in an entry 4.2.10 wrote.
List<Uint8List> prekeyUsedHashes(String? value) => [
      for (final x in (value ?? '').split(' ').skip(1))
        if (x.isNotEmpty) base64Decode(x)
    ];

/// The mark of an envelope another own device opened, kept from [at].
PrekeyOpened prekeyMarkOfOwnDevice(Uint8List hash, DateTime at) =>
    PrekeyOpened(hash, Uint8List(kOpenedIdentifierLength), at);

/// Puts the display mark [withheld] (§21.5.5) on the mark of [pair]'s message
/// [identifier] — its acknowledgement was held back and goes now (§9.4).
/// Nothing is written where no mark stands (the envelope opened against no
/// one-time prekey) or where it says so already.
void prekeyDisplayKeep(
    PrekeyPool pool, String pair, Uint8List identifier, bool withheld) {
  final r = pool.store.load(pair);
  if (r == null) return;
  final id = base64Encode(identifier);
  var changed = false;
  final opened = [
    for (final m in r.opened)
      if (m.withheld != withheld && base64Encode(m.identifier) == id)
        () {
          changed = true;
          return PrekeyOpened(m.hash, m.identifier, m.at, withheld);
        }()
      else
        m
  ];
  if (changed) {
    pool.store.put(pair, PrekeyRecord(own: r.own, held: r.held, opened: opened));
  }
}

/// The section `e` of [opened].
Map<String, Object> prekeyOpenedWrite(List<PrekeyStockOpened> opened) => {
      for (final p in {for (final o in opened) o.pair})
        p: [
          for (final o in opened)
            if (o.pair == p)
              [o.batch.round, o.batch.first, base64Encode([for (final h in o.hashes) ...h])]
        ]
    };

/// The section `e` as read; throws [FormatException] where it is not one. A
/// row longer than three is read by its first three (a later 4.2 version may
/// add); a batch has [kPrekeyBatchKeys] keys, so no row names more hashes.
List<PrekeyStockOpened> prekeyOpenedRead(Object? e) {
  if (e == null) return const [];
  if (e is! Map) throw const FormatException('Type 15: section is not an object');
  final out = <PrekeyStockOpened>[];
  for (final p in e.entries) {
    final pair = p.key, rows = p.value;
    if (pair is! String || rows is! List) {
      throw const FormatException('Type 15: opened envelopes');
    }
    for (final x in rows) {
      if (x is! List || x.length < 3) {
        throw const FormatException('Type 15: opened envelopes');
      }
      final round = x[0], first = x[1], joined = x[2];
      if (round is! int || first is! int || joined is! String) {
        throw const FormatException('Type 15: opened envelopes');
      }
      final Uint8List b;
      try {
        b = base64Decode(joined);
      } on FormatException {
        throw const FormatException('Type 15: base64 expected');
      }
      if (b.length % kOpenedHashLength != 0 ||
          b.length > kPrekeyBatchKeys * kOpenedHashLength) {
        throw const FormatException('Type 15: opened envelopes');
      }
      out.add((
        pair: pair,
        batch: (round: round, first: first),
        hashes: [
          for (var i = 0; i < b.length; i += kOpenedHashLength)
            Uint8List.sublistView(b, i, i + kOpenedHashLength)
        ]
      ));
    }
  }
  return out;
}
