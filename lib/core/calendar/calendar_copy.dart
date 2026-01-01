// §18.1.5 — the calendar copy at contacts: entry format, keys, values,
// and the holder's view of one full copy.
//
// Two copies exist (§18.1.5): the Free/Busy copy at every contact the user
// released Free/Busy for, and the full copy at three contacts. Both consist
// of entries of one size, and every change appends — a holder cannot tell a
// new event from a changed one or from a deletion. This file holds what
// both sides need and what is fixed on the wire; the service that writes
// and receives copies is `lib/core/service/calendar_copy_service.dart`.
//
// ── WIRE-RELEVANT STIPULATIONS ──────────────────────────────────────────
//
// `‖` means literals as UTF-8 and integers as 8 bytes big-endian, as in
// `lib/core/recovery/recovery_keys.dart`. The salt is [_salt], separate from
// the recovery salt, so that a calendar value can never collide with a
// recovery value. Changing either makes every full copy held in the network
// unreachable for its owner.
import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/calendar/recurrence_engine.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/service/service_types.dart';

/// Payload of one entry before sealing (§18.1.5: "1,024 B of payload").
const int kCalendarEntryBytes = 1024;

/// Header of an entry: record id (16), part index (1), part count (1),
/// data length (2, big-endian).
const int kCalendarEntryHeader = 20;

/// Data bytes one entry carries.
const int kCalendarEntryData = kCalendarEntryBytes - kCalendarEntryHeader;

/// A sealed entry of the full copy: nonce (24) + MAC (16) + entry.
const int kCalendarSealedEntryBytes =
    cryptoSecretBoxNonceBytes + cryptoSecretBoxMacBytes + kCalendarEntryBytes;

/// Entries a holder keeps per value (§18.1.5 "Bounds", §20).
const int kCalendarCopyMaxEntries = 4096;

/// A value not written for this long is dropped (§18.1.5 "Bounds", §20).
const Duration kCalendarCopyOrphanAfter = Duration(days: 365);

/// Holders of the full copy (§18.1.5 item 2).
const int kCalendarCopyHolders = 3;

/// The most parts one record may take: a record that needs more is refused
/// by the writer, never split across a compaction.
const int kCalendarRecordMaxParts = 255;

const String _salt = 'cleona-calendar';

Uint8List _be64(int v) {
  final out = Uint8List(8);
  var x = v;
  for (var i = 7; i >= 0; i--) {
    out[i] = x & 0xff;
    x >>= 8;
  }
  return out;
}

Uint8List _hkdf(Uint8List key, List<Object> parts) {
  final info = <int>[];
  for (final p in parts) {
    if (p is String) {
      info.addAll(utf8.encode(p));
    } else if (p is int) {
      info.addAll(_be64(p));
    } else {
      throw ArgumentError('only String and int: ${p.runtimeType}');
    }
  }
  return SodiumFFI().hkdfSha256(key,
      salt: Uint8List.fromList(utf8.encode(_salt)),
      info: Uint8List.fromList(info),
      length: 32);
}

/// `calendar_key(i) = HKDF(seed, "calendar" ‖ i)` — seals the full copy.
Uint8List calendarKey(Uint8List seed, int identityIndex) {
  if (seed.length < 32) throw ArgumentError('seed too short');
  if (identityIndex < 0) throw ArgumentError('identity index negative');
  return _hkdf(seed, ['calendar', identityIndex]);
}

/// `calendar_box(i, h)` — the Ed25519 pair of holder slot [slot].
({Uint8List pk, Uint8List sk}) calendarBoxKey(Uint8List calKey, int slot) {
  if (slot < 0 || slot >= kCalendarCopyHolders) {
    throw ArgumentError('holder slot out of range: $slot');
  }
  final seed = _hkdf(calKey, ['calendar-box', slot]);
  final p = SodiumFFI().generateEd25519KeyPairFromSeed(seed);
  return (pk: p.publicKey, sk: p.secretKey);
}

/// `value_C(i, h)` — first 16 B of SHA-256 of the box public key.
Uint8List calendarValue(Uint8List boxPk) =>
    Uint8List.fromList(SodiumFFI().sha256(boxPk).sublist(0, 16));

// ── Entries ─────────────────────────────────────────────────────────────

/// Splits one record into entries of [kCalendarEntryBytes] each. All parts
/// carry one fresh random record id; the rest of an entry is zero padding.
List<Uint8List> encodeRecord(Map<String, dynamic> record) {
  final data = Uint8List.fromList(utf8.encode(jsonEncode(record)));
  final count = data.isEmpty ? 1 : (data.length + kCalendarEntryData - 1) ~/ kCalendarEntryData;
  if (count > kCalendarRecordMaxParts) {
    throw ArgumentError('record too long: ${data.length} B');
  }
  final id = SodiumFFI().randomBytes(16);
  final out = <Uint8List>[];
  for (var i = 0; i < count; i++) {
    final from = i * kCalendarEntryData;
    final to = (from + kCalendarEntryData).clamp(0, data.length);
    final len = to - from;
    final e = Uint8List(kCalendarEntryBytes);
    e.setRange(0, 16, id);
    e[16] = i;
    e[17] = count;
    e[18] = (len >> 8) & 0xff;
    e[19] = len & 0xff;
    e.setRange(kCalendarEntryHeader, kCalendarEntryHeader + len, data, from);
    out.add(e);
  }
  return out;
}

/// Reassembles records from entries in order. A record appears at the
/// position of its last part; incomplete or malformed records are skipped.
List<Map<String, dynamic>> decodeEntries(Iterable<Uint8List> entries) {
  final parts = <String, List<Uint8List?>>{};
  final out = <Map<String, dynamic>>[];
  for (final e in entries) {
    if (e.length != kCalendarEntryBytes) continue;
    final idx = e[16];
    final count = e[17];
    final len = (e[18] << 8) | e[19];
    if (count == 0 || idx >= count || len > kCalendarEntryData) continue;
    final key = base64.encode(e.sublist(0, 16));
    final slots = parts.putIfAbsent(key, () => List<Uint8List?>.filled(count, null));
    if (slots.length != count) continue;
    slots[idx] = e.sublist(kCalendarEntryHeader, kCalendarEntryHeader + len);
    if (slots.every((s) => s != null)) {
      parts.remove(key);
      final b = BytesBuilder(copy: false);
      for (final s in slots) {
        b.add(s!);
      }
      try {
        final r = jsonDecode(utf8.decode(b.toBytes()));
        if (r is Map<String, dynamic> && r['id'] is String) out.add(r);
      } catch (_) {}
    }
  }
  return out;
}

/// Seals one entry of the full copy under `calendar_key(i)`.
Uint8List sealEntry(Uint8List entry, Uint8List calKey) {
  final s = SodiumFFI();
  final nonce = s.randomBytes(cryptoSecretBoxNonceBytes);
  final c = s.secretBoxEncrypt(entry, calKey, nonce);
  return Uint8List.fromList([...nonce, ...c]);
}

/// Opens a sealed entry, or null when it is not one of [calKey].
Uint8List? openEntry(Uint8List sealed, Uint8List calKey) {
  if (sealed.length != kCalendarSealedEntryBytes) return null;
  try {
    return SodiumFFI().secretBoxDecrypt(
        sealed.sublist(cryptoSecretBoxNonceBytes),
        calKey,
        sealed.sublist(0, cryptoSecretBoxNonceBytes));
  } catch (_) {
    return null;
  }
}

/// Operation codes of the signed input.
const int kCalendarOpWrite = 1;
const int kCalendarOpDelete = 2;

/// §13.5.2 (D-147): the owner asks a holder for the copy back after a
/// recovery. Signed with seq 0 over the request identifier as the one
/// "entry", so that the proof is bound to that request.
const int kCalendarOpHandout = 3;

/// What the box key signs: domain ‖ op ‖ value ‖ seq ‖ rewrite ‖
/// SHA-256 over the entries in order.
Uint8List calendarSignatureInput({
  required int op,
  required Uint8List value,
  required int seq,
  bool rewrite = false,
  List<Uint8List> entries = const [],
}) {
  final h = BytesBuilder(copy: false);
  for (final e in entries) {
    h.add(e);
  }
  final b = BytesBuilder(copy: false)
    ..add(utf8.encode('cleona-calendar-copy'))
    ..addByte(op)
    ..add(value)
    ..add(_be64(seq))
    ..addByte(rewrite ? 1 : 0)
    ..add(SodiumFFI().sha256(h.toBytes()));
  return b.toBytes();
}

// ── Records ─────────────────────────────────────────────────────────────

/// A deletion of [eventId] — the same size on the wire as any other record.
Map<String, dynamic> tombstoneRecord(String eventId) =>
    {'id': eventId, 'del': true};

/// The Free/Busy record of [event] at [level] (§18.1.5 item 1): start, end
/// and recurrence; title and location only at FULL. `null` at HIDDEN.
Map<String, dynamic>? freeBusyRecord(CalendarEvent event, FreeBusyLevel level) {
  if (level == FreeBusyLevel.hidden || event.cancelled) return null;
  return {
    'id': event.eventId,
    's': event.startTime,
    'e': event.endTime,
    if (event.allDay) 'ad': true,
    'tz': event.timeZone,
    if (event.recurrenceRule != null) 'rr': event.recurrenceRule,
    if (event.recurrenceExceptions.isNotEmpty) 'ex': event.recurrenceExceptions,
    'lv': level.index,
    if (level == FreeBusyLevel.full) 't': event.title,
    if (level == FreeBusyLevel.full && event.location != null)
      'l': event.location,
  };
}

/// The full record of [event] (§18.1.5 item 2): the event complete.
Map<String, dynamic> fullRecord(CalendarEvent event) =>
    {'id': event.eventId, 'ev': event.toJson()};

/// Whether [event] still lies ahead of [now] — the initial placement takes
/// only these (§18.1.5 "all future events — not past ones"). A recurring
/// event counts while one of its occurrences still ends after [now] —
/// `UNTIL`, `COUNT` and exceptions are honoured by the expansion itself.
bool isFutureEvent(CalendarEvent event, DateTime now) {
  final nowMs = now.millisecondsSinceEpoch;
  if (event.endTime > nowMs) return true;
  final rule = event.recurrenceRule;
  if (rule == null || rule.isEmpty) return false;
  final duration = event.endTime - event.startTime;
  return RecurrenceEngine.expandOccurrences(
    eventStart: event.startTime,
    eventDurationMs: duration,
    rrule: rule,
    windowStart: nowMs,
    windowEnd: now.add(const Duration(days: 3660)).millisecondsSinceEpoch,
    exceptions: event.recurrenceExceptions,
  ).any((s) => s + duration > nowMs);
}

// ── The Free/Busy copy as its reader sees it ────────────────────────────

/// One busy block of a contact's Free/Busy copy within a range.
class PeerFreeBusyBlock {
  final int start; // Unix ms
  final int end; // Unix ms
  final FreeBusyLevel level;
  final String? title; // FULL only
  final String? location; // FULL only

  const PeerFreeBusyBlock({
    required this.start,
    required this.end,
    required this.level,
    this.title,
    this.location,
  });

  Map<String, dynamic> toJson() => {
        'start': start,
        'end': end,
        'level': level.index,
        if (title != null) 'title': title,
        if (location != null) 'location': location,
      };

  static PeerFreeBusyBlock fromJson(Map<String, dynamic> j) => PeerFreeBusyBlock(
        start: j['start'] as int,
        end: j['end'] as int,
        level: FreeBusyLevel.values[(j['level'] as int? ?? 1)
            .clamp(0, FreeBusyLevel.values.length - 1)],
        title: j['title'] as String?,
        location: j['location'] as String?,
      );
}

/// A contact's Free/Busy copy in a range, with the time of its last change
/// ("as of …", §18.1.5 item 1).
class PeerFreeBusy {
  final int asOfMs;
  final List<PeerFreeBusyBlock> blocks;

  const PeerFreeBusy({required this.asOfMs, required this.blocks});

  Map<String, dynamic> toJson() => {
        'asOf': asOfMs,
        'blocks': [for (final b in blocks) b.toJson()],
      };

  static PeerFreeBusy fromJson(Map<String, dynamic> j) => PeerFreeBusy(
        asOfMs: j['asOf'] as int? ?? 0,
        blocks: [
          for (final b in (j['blocks'] as List? ?? const []))
            PeerFreeBusyBlock.fromJson(Map<String, dynamic>.from(b as Map)),
        ],
      );
}

/// Applies [records] in order to [byEvent] (event id → record): a tombstone
/// removes, any other record replaces. The last record of an event wins.
void applyRecords(
    Map<String, Map<String, dynamic>> byEvent, List<Map<String, dynamic>> records) {
  for (final r in records) {
    final id = r['id'] as String;
    if (r['del'] == true) {
      byEvent.remove(id);
    } else {
      byEvent[id] = r;
    }
  }
}

/// The busy blocks of Free/Busy [records] (event id → record) that overlap
/// [rangeStart]..[rangeEnd], recurring events expanded, sorted by start.
List<PeerFreeBusyBlock> freeBusyBlocksInRange(
    Map<String, Map<String, dynamic>> records, int rangeStart, int rangeEnd) {
  final out = <PeerFreeBusyBlock>[];
  for (final r in records.values) {
    final s = r['s'] as int?;
    final e = r['e'] as int?;
    if (s == null || e == null) continue;
    final level = FreeBusyLevel.values[(r['lv'] as int? ?? 1)
        .clamp(0, FreeBusyLevel.values.length - 1)];
    final rr = r['rr'] as String?;
    final starts = <int>[];
    if (rr != null && rr.isNotEmpty) {
      starts.addAll(RecurrenceEngine.expandOccurrences(
        eventStart: s,
        eventDurationMs: e - s,
        rrule: rr,
        windowStart: rangeStart,
        windowEnd: rangeEnd,
        exceptions: [for (final x in (r['ex'] as List? ?? const [])) x as int],
      ));
    } else if (e >= rangeStart && s <= rangeEnd) {
      starts.add(s);
    }
    for (final st in starts) {
      out.add(PeerFreeBusyBlock(
        start: st,
        end: st + (e - s),
        level: level,
        title: r['t'] as String?,
        location: r['l'] as String?,
      ));
    }
  }
  out.sort((a, b) => a.start.compareTo(b.start));
  return out;
}

// ── The holder's view of one full copy ──────────────────────────────────

/// Outcome of a write or delete at a holder.
enum CalendarCopyOutcome { stored, deleted, refusedFull, badProof, staleSeq, unknown }

/// One full copy as a holder keeps it: the box public key that proves the
/// owner, the last sequence number, the time of the last write and the
/// number of entries. The entries themselves are rows of their own.
class CalendarCopyHolding {
  final Uint8List boxPk;
  int seq;
  int lastWriteMs;
  int count;

  CalendarCopyHolding({
    required this.boxPk,
    required this.seq,
    required this.lastWriteMs,
    required this.count,
  });

  Map<String, dynamic> toJson() => {
        'pk': base64.encode(boxPk),
        'seq': seq,
        'at': lastWriteMs,
        'n': count,
      };

  static CalendarCopyHolding fromJson(Map<String, dynamic> j) =>
      CalendarCopyHolding(
        boxPk: base64.decode(j['pk'] as String),
        seq: j['seq'] as int? ?? 0,
        lastWriteMs: j['at'] as int? ?? 0,
        count: j['n'] as int? ?? 0,
      );

  bool orphanedAt(DateTime now) =>
      now.millisecondsSinceEpoch - lastWriteMs >
      kCalendarCopyOrphanAfter.inMilliseconds;
}

/// Checks a write or delete against the value and, when held, against the
/// holding: the box key must hash to the value, the signature must verify,
/// and the sequence must rise. Returns null when it passes.
CalendarCopyOutcome? checkCalendarProof({
  required int op,
  required Uint8List value,
  required Uint8List boxPk,
  required int seq,
  required Uint8List signature,
  bool rewrite = false,
  List<Uint8List> entries = const [],
  CalendarCopyHolding? held,
}) {
  if (value.length != 16 || boxPk.length != 32 || signature.length != 64) {
    return CalendarCopyOutcome.badProof;
  }
  final v = calendarValue(boxPk);
  for (var i = 0; i < 16; i++) {
    if (v[i] != value[i]) return CalendarCopyOutcome.badProof;
  }
  final input = calendarSignatureInput(
      op: op, value: value, seq: seq, rewrite: rewrite, entries: entries);
  if (!SodiumFFI().verifyEd25519(input, signature, boxPk)) {
    return CalendarCopyOutcome.badProof;
  }
  if (held != null && seq <= held.seq) return CalendarCopyOutcome.staleSeq;
  return null;
}
