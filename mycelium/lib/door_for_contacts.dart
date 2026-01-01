/// The private door (S458 D-176 part (1), template
/// `berichte/S458-VORLAGE-TUER-PRIVAT-WEBRTC.md` part A; built in 4.2.11 by
/// owner decision S457 E-34) — a door whose entry only the contacts its user
/// chose learn.
///
/// ── WHERE ITS ENTRY TRAVELS ─────────────────────────────────────────────
///
/// Never in the invitation line (`.d`), never in cover (`0x07`), never on a
/// board or in a relay record: `HostDoor.forLine` leaves the own entries out
/// while the door is private. The entry travels as an ordinary delivery,
/// sealed end to end like a message, to each chosen contact that has shown
/// that it reads it (the app: `cleona_service_door_for_contacts.dart`, message
/// type `MT_PRIVATE_DOOR`, capability bit `kCapPrivateDoor`).
///
/// ── CONTENT ─────────────────────────────────────────────────────────────
///
/// ```
/// count (1 B, 0–3) | per door: type + address + port | door key (16 B)
/// ```
/// The door list of `door_entry.dart`, with one addition: count 0 is the
/// revocation — the door closed, or the contact was deselected. Only this
/// way accepts count 0; `.d` and `0x07` keep reading 1–3 (`doorsRead`).
///
/// ── AT THE RECEIVER ─────────────────────────────────────────────────────
///
/// [PrivateDoors] holds the private doors per source (an identity and the
/// contact that sent them), beside the doors learned from `.d` and `0x07`
/// (`door_store.dart`), never inside them: what lies in the store goes out
/// again in `.d` and `0x07`, a private entry must not. A revocation removes
/// the source's doors. The app keeps what it received in the identity's
/// store and hands it over again at every attach — this memory lives as long
/// as the process.
library;

import 'dart:typed_data';

import 'package:mycelium/door_entry.dart';

/// The revocation as bytes: count 0.
final Uint8List kPrivateDoorsNone = Uint8List.fromList(const [0]);

/// [l] (0 to [kDoorsAtMost] entries) as bytes — count 0 is the revocation.
Uint8List privateDoorsBytes(List<DoorEntry> l) =>
    l.isEmpty ? Uint8List.fromList(kPrivateDoorsNone) : doorsBytes(l);

/// What [privateDoorsBytes] wrote: the doors, an empty list for the
/// revocation, `null` when [raw] is neither. Never throws.
List<DoorEntry>? privateDoorsFrom(Uint8List raw) {
  if (raw.length == 1 && raw[0] == 0) return const [];
  return doorsFrom(raw);
}

/// A print of [l] that changes when an address or the key changes — `''`
/// for none. What a sender compares with what it handed over last.
String privateDoorsPrint(List<DoorEntry> l) {
  if (l.isEmpty) return '';
  final b = StringBuffer();
  for (final x in doorsBytes(l)) {
    b.write(x.toRadixString(16).padLeft(2, '0'));
  }
  return b.toString();
}

/// What a sender hands a contact NOW: the door list it should hold — [own]
/// when the contact is [chosen], none (the revocation) when not — or `null`
/// when nothing is to be sent: the contact has not shown that it reads the
/// type ([capable]; not even a revocation goes to it), or it holds exactly
/// that already ([last], the print of what it got last, `''` for nothing).
List<DoorEntry>? privateDoorDue(
    {required bool capable,
    required bool chosen,
    required List<DoorEntry> own,
    required String last}) {
  if (!capable) return null;
  final want = chosen ? own : const <DoorEntry>[];
  return privateDoorsPrint(want) == last ? null : want;
}

/// The doors for `.d` and `0x07`: the [own] entries first — none while the
/// door is [private] —, then the [known] ones learned from `.d` and `0x07`,
/// one per address, at most [kDoorsAtMost]. Private doors received never
/// stand here.
List<DoorEntry> doorsForLine(List<DoorEntry> own, List<DoorEntry> known,
    {required bool private}) {
  final out = <DoorEntry>[if (!private) ...own.take(kDoorsAtMost)];
  for (final d in known) {
    if (out.length >= kDoorsAtMost) break;
    if (!out.any((o) => o.sameAddress(d))) out.add(d);
  }
  return out;
}

/// The order a caller knocks in (§11.6a "Who knocks", newest first): the
/// private doors ([PrivateDoors.newestFirst] — each confirmed by its own door
/// and revoked when it closes), then the [known] ones, one per address.
List<DoorEntry> doorsKnockOrder(List<DoorEntry> private, List<DoorEntry> known) {
  final out = <DoorEntry>[];
  for (final d in [...private, ...known]) {
    if (!out.any((o) => o.sameAddress(d))) out.add(d);
  }
  return out;
}

/// The private doors a node received, per source, newest first.
class PrivateDoors {
  final Map<String, ({List<DoorEntry> doors, DateTime at})> _by = {};

  /// Takes [doors] from [source] as received at [at] (default now): they
  /// replace what [source] named before; an empty list removes it. Entries
  /// with [ownKey] are this node's own door and are not kept. `true` when
  /// something changed.
  bool take(String source, List<DoorEntry> doors,
      {DateTime? at, Uint8List? ownKey}) {
    final keep = [
      for (final d in doors.take(kDoorsAtMost))
        if (ownKey == null || !_sameKey(d.key, ownKey)) d
    ];
    final before = _by[source];
    if (keep.isEmpty) return _by.remove(source) != null;
    if (before != null && _sameList(before.doors, keep)) return false;
    _by[source] = (doors: List.unmodifiable(keep), at: at ?? DateTime.now());
    return true;
  }

  /// The sources that named doors.
  Iterable<String> get sources => _by.keys;

  /// The doors of [source], or none.
  List<DoorEntry> of(String source) => _by[source]?.doors ?? const [];

  /// Every private door, newest source first, one per address.
  List<DoorEntry> get newestFirst {
    final order = _by.values.toList()..sort((a, b) => b.at.compareTo(a.at));
    final out = <DoorEntry>[];
    for (final e in order) {
      for (final d in e.doors) {
        if (!out.any((o) => o.sameAddress(d))) out.add(d);
      }
    }
    return out;
  }
}

bool _sameList(List<DoorEntry> a, List<DoorEntry> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!a[i].same(b[i])) return false;
  }
  return true;
}

bool _sameKey(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}
