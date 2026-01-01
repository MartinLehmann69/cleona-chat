/// Where the one-time prekeys of a mailbox are kept — the port to the
/// identity's store (V4.2 §4.5.3: "the one-time prekeys — the own batches
/// with their secrets, the batches held of peers, the round and the
/// envelopes opened against them (§4.6) — lie in its area `prekeys`, one
/// record per pair, so that opening an envelope touches one record").
///
/// ── WHY A PORT AND NOT THE DATABASE ITSELF ─────────────────────────────
/// The same reason as for the histories (`history_store.dart`): the store
/// belongs to the application, which opens it once per identity (§21.4.1)
/// and sits above the seam (§22.4.5); this layer sits below it (§22.4.1).
/// The caller that registers a mailbox hands its store in
/// ([prekeyStoreGive]); a lab tool or a probe that has none gets
/// [PrekeyStoreMemory] — and is told so ([prekeyStoreFor]).
///
/// ── ONE RECORD PER PAIR ────────────────────────────────────────────────
/// Every opening deletes a secret key `sk_i` (§4.6 item 3) and leaves the
/// mark against a second copy of that envelope. Both belong to the pair
/// the envelope came from, so ONE [PrekeyStore.put] of that pair's
/// [PrekeyRecord] carries both. A sealed file per identity
/// (`FileEncryption`) would be rewritten whole on every opening — up to
/// ≈ 1.4 MB at 200 contacts (U-0 plan, U-10).
///
/// ── WHAT THIS FILE DOES NOT DECIDE ─────────────────────────────────────
/// The layout of a batch (`prekey_batch.dart`) and of the secrets the pool
/// keeps with an own batch are not this file's: it keeps the bytes it is
/// handed ([PrekeyRecord.own], [PrekeyRecord.held]) and gives them back
/// unchanged. When a batch is used, kept or discarded (7 and 15 days, two
/// batches per pair, the round change) is the pool's (§4.6, §20.2). This
/// file only keeps.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/mailbox_start.dart' show MailboxDetails;

/// The length of the mark against a second copy: `SHA-256(envelope)`.
const int kOpenedHashLength = 32;

/// The length of a message identifier (`message.dart`,
/// `kIdentifierLength`) — repeated here so that the port does not pull the
/// message module in.
const int kOpenedIdentifierLength = 8;

/// One envelope opened against a one-time prekey of the pair (§4.6 "A
/// second copy of an opened envelope"): its hash, the message identifier
/// and the moment it was opened. The sender is the pair the record
/// belongs to. 48 B when stored.
final class PrekeyOpened {
  /// `SHA-256(envelope)`, [kOpenedHashLength] bytes.
  final Uint8List hash;

  /// The message identifier, [kOpenedIdentifierLength] bytes.
  final Uint8List identifier;

  /// When the envelope was opened — the 15 days run from here.
  final DateTime at;

  /// The display mark of the acknowledgement that went for it (§21.5.5;
  /// `true`: withheld, `null`: none) — a second copy is acknowledged with the
  /// same. Not in the 48 B: [PrekeyRecord.openedSaid].
  final bool? withheld;

  PrekeyOpened(this.hash, this.identifier, this.at, [this.withheld]) {
    if (hash.length != kOpenedHashLength) {
      throw ArgumentError.value(hash.length, 'hash', 'must be 32 bytes');
    }
    if (identifier.length != kOpenedIdentifierLength) {
      throw ArgumentError.value(
          identifier.length, 'identifier', 'must be 8 bytes');
    }
  }

  /// The stored form: hash ‖ identifier ‖ milliseconds (8 B, big-endian).
  Uint8List toBytes() {
    final out = Uint8List(kOpenedStoredLength);
    out.setRange(0, kOpenedHashLength, hash);
    out.setRange(kOpenedHashLength,
        kOpenedHashLength + kOpenedIdentifierLength, identifier);
    ByteData.sublistView(out)
        .setInt64(kOpenedHashLength + kOpenedIdentifierLength,
            at.millisecondsSinceEpoch);
    return out;
  }

  /// The mark stored at [offset] of [b], or `null` if it does not read.
  static PrekeyOpened? fromBytes(Uint8List b, int offset) {
    if (offset < 0 || b.length < offset + kOpenedStoredLength) return null;
    final ms = ByteData.sublistView(b)
        .getInt64(offset + kOpenedHashLength + kOpenedIdentifierLength);
    if (ms < 0) return null;
    return PrekeyOpened(
      Uint8List.fromList(b.sublist(offset, offset + kOpenedHashLength)),
      Uint8List.fromList(b.sublist(offset + kOpenedHashLength,
          offset + kOpenedHashLength + kOpenedIdentifierLength)),
      DateTime.fromMillisecondsSinceEpoch(ms),
    );
  }
}

/// Whether a mark carries no message identifier (zeros): the acceptance of a
/// first contact, or an envelope another own device opened (§14.3
/// "Consumption") — a copy of it is discarded without an acknowledgement.
bool openedWithoutIdentifier(Uint8List identifier) =>
    identifier.every((b) => b == 0);

/// The stored length of one [PrekeyOpened].
const int kOpenedStoredLength =
    kOpenedHashLength + kOpenedIdentifierLength + 8;

/// Everything kept of ONE pair (a contact or a group pair): the own
/// batches issued to it with their secrets, the batches held of it, and
/// the envelopes opened against own keys.
final class PrekeyRecord {
  /// The own batches issued to this pair, each with its secrets — bytes
  /// as the pool lays them out.
  final List<Uint8List> own;

  /// The pair's batches this side holds — bytes as the pool lays them
  /// out (the batch itself in the form of `prekey_batch.dart`).
  final List<Uint8List> held;

  /// The envelopes opened against own keys, by nothing but their order.
  final List<PrekeyOpened> opened;

  PrekeyRecord(
      {List<Uint8List> own = const [],
      List<Uint8List> held = const [],
      List<PrekeyOpened> opened = const []})
      : own = List.unmodifiable(own),
        held = List.unmodifiable(held),
        opened = List.unmodifiable(opened);

  /// Nothing kept: a record like this is not written but removed
  /// ([PrekeyStore.put]).
  bool get isEmpty => own.isEmpty && held.isEmpty && opened.isEmpty;

  /// The marks as ONE byte string, [kOpenedStoredLength] per mark.
  Uint8List openedBytes() {
    final out = Uint8List(opened.length * kOpenedStoredLength);
    for (var i = 0; i < opened.length; i++) {
      out.setRange(i * kOpenedStoredLength, (i + 1) * kOpenedStoredLength,
          opened[i].toBytes());
    }
    return out;
  }

  /// The display marks beside [openedBytes], one character per mark in the
  /// same order (`s` shown, `w` withheld, `-` none); `null` if none has one.
  /// A field of its own, because 4.2.10 refuses marks that are not 48 B each
  /// and then drops the whole record; a field it does not know it passes over.
  String? openedSaid() => opened.every((m) => m.withheld == null)
      ? null
      : [for (final m in opened) _said[m.withheld]].join();

  static const Map<bool?, String> _said = {null: '-', false: 's', true: 'w'};

  /// The marks out of [openedBytes], or `null` if they do not read. [said]:
  /// [openedSaid]; one that does not fit the marks says nothing.
  static List<PrekeyOpened>? openedFrom(Uint8List b, [String? said]) {
    if (b.length % kOpenedStoredLength != 0) return null;
    final fits = said != null && said.length * kOpenedStoredLength == b.length;
    final out = <PrekeyOpened>[];
    for (var o = 0; o < b.length; o += kOpenedStoredLength) {
      final m = PrekeyOpened.fromBytes(b, o);
      if (m == null) return null;
      final w = switch (fits ? said[o ~/ kOpenedStoredLength] : '-') {
        's' => false,
        'w' => true,
        _ => null,
      };
      out.add(w == null ? m : PrekeyOpened(m.hash, m.identifier, m.at, w));
    }
    return out;
  }
}

/// The one-time prekeys of ONE identity. [pair] is always the identifier
/// of the contact or group pair, hex-encoded (`identifierFrom`).
abstract interface class PrekeyStore {
  /// The record of [pair], or `null` if nothing is kept for it.
  PrekeyRecord? load(String pair);

  /// Writes the ONE record of [pair], replacing what stood there. An empty
  /// record ([PrekeyRecord.isEmpty]) removes it.
  void put(String pair, PrekeyRecord record);

  /// Removes the record of [pair] — the pair has ended, or the keys held
  /// of it are discarded. Nothing happens if it is not there.
  void drop(String pair);

  /// The pairs a record is kept for.
  Set<String> pairs();

  /// The identity's own round (§4.6, §13.5.1), 0 if none was kept.
  int round();

  /// Keeps the identity's own round.
  void roundKeep(int round);

  /// The day of issue up to which no batch of a peer is taken (§4.6, §14.3;
  /// `prekey_take_after.dart`), 0 if none was kept.
  int takeAfter();

  /// Keeps that day.
  void takeAfterKeep(int day);
}

/// The records in memory — for a caller without a store: the lab daemon
/// (`bin/myceliumd.dart`), the probes, the smokes of this package.
///
/// It does NOT survive the process. Within one process it survives the
/// mailbox: [at] returns the same store for the same directory, as
/// `HistoryStoreMemory.at` does.
class PrekeyStoreMemory implements PrekeyStore {
  final Map<String, PrekeyRecord> _byPair = {};
  int _round = 0;
  int _takeAfter = 0;

  PrekeyStoreMemory();

  static final Map<String, PrekeyStoreMemory> _perDirectory = {};

  /// The store of the mailbox whose files lie in [directory] — one per
  /// directory and process.
  static PrekeyStoreMemory at(Directory directory) =>
      _perDirectory.putIfAbsent(
          directory.absolute.path, PrekeyStoreMemory.new);

  @override
  PrekeyRecord? load(String pair) => _byPair[pair];

  @override
  void put(String pair, PrekeyRecord record) {
    if (record.isEmpty) {
      _byPair.remove(pair);
    } else {
      _byPair[pair] = record;
    }
  }

  @override
  void drop(String pair) => _byPair.remove(pair);

  @override
  Set<String> pairs() => _byPair.keys.toSet();

  @override
  int round() => _round;

  @override
  void roundKeep(int round) => _round = round;

  @override
  int takeAfter() => _takeAfter;

  @override
  void takeAfterKeep(int day) => _takeAfter = day;
}

/// Per registration ([MailboxDetails]) — given before the mailbox exists,
/// like the history store (`historyStoreGive`).
final Expando<PrekeyStore> _given = Expando('prekeyStoreGiven');

/// Hands the store of the identity that registers with [a] to its mailbox.
/// The application calls this with its message store behind [store]
/// (`mailboxDetailsFor`); it returns [a] so that it can stand in the
/// expression that builds the registration.
MailboxDetails prekeyStoreGive(MailboxDetails a, PrekeyStore store) {
  _given[a] = store;
  return a;
}

/// The store the caller gave for [a], or `null`.
PrekeyStore? prekeyStoreGiven(MailboxDetails a) => _given[a];

/// The store for the mailbox that registers with [a]: the one its caller
/// gave, else one in memory — and that is SAID through [report], not done
/// silently: those keys do not survive the process.
PrekeyStore prekeyStoreFor(MailboxDetails a, void Function(String)? report) {
  final given = prekeyStoreGiven(a);
  if (given != null) return given;
  report?.call('one-time prekeys kept in memory only — the caller gave no '
      'store (lab tool or probe); they do not survive this process');
  return PrekeyStoreMemory.at(a.directory);
}
