/// The private WebRTC door (D-176 (1) and (2) together; build plan
/// `berichte/S461-BAUPLAN-WEBRTC-TUER-TARNUNG.md` 1.5 "Private WebRTC-Tür")
/// — the WebRTC entries of a door whose user made it private.
///
/// ── WHY A TYPE AND A BIT OF THEIR OWN ───────────────────────────────────
///
/// A 4.2.11 receiver of message type 218 reads the whole payload with
/// `doorsFrom` (`door_for_contacts.dart`); WebRTC entries appended to it would
/// make it unreadable, and the TLS doors would go with them. So the WebRTC
/// entries travel as type 219, and only to a contact that showed capability
/// bit 1024 (`kCapPrivateWebrtcDoor`, `lib/core/service/shared_key_state.dart`).
/// The door is private or public as one: the device value of the door setting
/// counts for both kinds, and so does the identity's choice of contacts.
///
/// ── CONTENT ─────────────────────────────────────────────────────────────
///
/// ```
/// count (1 B, 0–3) | per door: type + address + port | fingerprint 32 | key 16
/// ```
/// The list of `webrtc_door_entry.dart`; count 0 is the revocation, as for
/// 218. `.w` and `0x08` keep reading 1–3.
library;

import 'dart:typed_data';

import 'package:mycelium/webrtc_door_entry.dart';

/// The revocation as bytes: count 0.
final Uint8List kPrivateWebrtcDoorsNone = Uint8List.fromList(const [0]);

/// [l] (0 to [kWebrtcDoorsAtMost] entries) as bytes — count 0 revokes.
Uint8List privateWebrtcDoorsBytes(List<WebrtcDoorEntry> l) =>
    l.isEmpty ? Uint8List.fromList(kPrivateWebrtcDoorsNone) : webrtcDoorsBytes(l);

/// What [privateWebrtcDoorsBytes] wrote: the doors, an empty list for the
/// revocation, `null` when [raw] is neither. Never throws.
List<WebrtcDoorEntry>? privateWebrtcDoorsFrom(Uint8List raw) {
  if (raw.length == 1 && raw[0] == 0) return const [];
  return webrtcDoorsFrom(raw);
}

/// What a sender hands a contact NOW (the rule of `privateDoorDue`): [own]
/// when the contact is [chosen], the revocation when not, `null` when the
/// contact did not show the bit ([capable]) or holds exactly that ([last]).
List<WebrtcDoorEntry>? privateWebrtcDoorDue(
    {required bool capable,
    required bool chosen,
    required List<WebrtcDoorEntry> own,
    required String last}) {
  if (!capable) return null;
  final want = chosen ? own : const <WebrtcDoorEntry>[];
  return webrtcDoorsPrint(want) == last ? null : want;
}

/// The private WebRTC doors a node received, per source, newest first.
class PrivateWebrtcDoors {
  final Map<String, ({List<WebrtcDoorEntry> doors, DateTime at})> _by = {};

  /// Takes [doors] from [source] as received at [at]: they replace what
  /// [source] named before; an empty list removes it. Entries with [ownKey]
  /// are this node's own door. `true` when something changed.
  bool take(String source, List<WebrtcDoorEntry> doors,
      {DateTime? at, Uint8List? ownKey}) {
    final keep = [
      for (final d in doors.take(kWebrtcDoorsAtMost))
        if (ownKey == null || !webrtcSameBytes(d.key, ownKey)) d
    ];
    final before = _by[source];
    if (keep.isEmpty) return _by.remove(source) != null;
    if (before != null &&
        webrtcDoorsPrint(before.doors) == webrtcDoorsPrint(keep)) {
      return false;
    }
    _by[source] = (doors: List.unmodifiable(keep), at: at ?? DateTime.now());
    return true;
  }

  /// The doors of [source], or none.
  List<WebrtcDoorEntry> of(String source) => _by[source]?.doors ?? const [];

  /// Every private WebRTC door, newest source first, one per address.
  List<WebrtcDoorEntry> get newestFirst {
    final order = _by.values.toList()..sort((a, b) => b.at.compareTo(a.at));
    final out = <WebrtcDoorEntry>[];
    for (final e in order) {
      for (final d in e.doors) {
        if (!out.any((o) => o.sameAddress(d))) out.add(d);
      }
    }
    return out;
  }
}
