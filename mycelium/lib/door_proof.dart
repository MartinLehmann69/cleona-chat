/// The door proof — the first WebSocket message a caller sends through the
/// tunnel (S457 E-17 A-F1 a; draft `berichte/S457-VORLAGE-443-VOLL.md` part A
/// §3 "Nachweis des Schlüssels").
///
/// ```
/// nonce (16 B) | HMAC-SHA256(k_door, "cleona-door-1" ‖ nonce ‖ minute)[0..16]
/// ```
/// `minute` is the Unix time in whole minutes, 4 B big endian. The door
/// accepts the minutes from two before to two after its own (±2 min) and
/// keeps every accepted nonce for 5 minutes, so a recorded proof cannot be
/// sent a second time. A caller without the key of a door entry
/// (`door_entry.dart`) cannot build one; the door then closes without a byte
/// (`door_listener.dart`).
///
/// No clock: the nonce memory is pruned when a proof is checked.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart' show SodiumFFI;
import 'package:mycelium/door_entry.dart' show kDoorKeyLength;

const int kDoorNonceLength = 16;
const int kDoorMacLength = 16;

/// The length of the first message.
const int kDoorProofLength = kDoorNonceLength + kDoorMacLength;

/// ±2 minutes of clock difference between caller and door.
const int kDoorMinutesTolerance = 2;

/// How long an accepted nonce is kept — longer than the tolerance window.
const Duration kDoorNonceMemory = Duration(minutes: 5);

/// More remembered nonces than this would mean thousands of proofs within
/// five minutes, which only key holders can build; the oldest give way.
const int _noncesAtMost = 4096;

/// The domain label of the proof on 443.
const String kDoorProofDomain = 'cleona-door-1';

/// The domain label of the proof in a WebRTC door's data channel (S461,
/// `webrtc_door_listener.dart`) — a proof for one kind is none for the other.
const String kWebrtcDoorProofDomain = 'cleona-door-webrtc-1';

int _minute(DateTime t) => t.millisecondsSinceEpoch ~/ 60000;

Uint8List _mac(Uint8List key, Uint8List nonce, int minute, String domain) {
  final data = BytesBuilder()
    ..add(utf8.encode(domain))
    ..add(nonce)
    ..add([
      (minute >> 24) & 0xFF,
      (minute >> 16) & 0xFF,
      (minute >> 8) & 0xFF,
      minute & 0xFF,
    ]);
  return Uint8List.sublistView(
      SodiumFFI().hmacSha256(key, data.toBytes()), 0, kDoorMacLength);
}

/// The proof for [key] at [now] (the caller's side), under [domain].
Uint8List doorProofBuild(Uint8List key,
    {DateTime? now, Random? random, String domain = kDoorProofDomain}) {
  if (key.length != kDoorKeyLength) {
    throw ArgumentError('door key must be $kDoorKeyLength bytes');
  }
  final r = random ?? Random.secure();
  final nonce =
      Uint8List.fromList(List.generate(kDoorNonceLength, (_) => r.nextInt(256)));
  return Uint8List.fromList(
      [...nonce, ..._mac(key, nonce, _minute(now ?? DateTime.now()), domain)]);
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

/// The door's side: checks proofs under its one key.
class DoorProofCheck {
  final Uint8List _key;
  final String _domain;
  final Map<String, DateTime> _seen = {};

  DoorProofCheck(Uint8List key, {String domain = kDoorProofDomain})
      : _key = Uint8List.fromList(key),
        _domain = domain {
    if (key.length != kDoorKeyLength) {
      throw ArgumentError('door key must be $kDoorKeyLength bytes');
    }
  }

  /// How many nonces are held right now — for probes.
  int get remembered => _seen.length;

  /// Whether [proof] is a fresh, valid proof under this door's key. A
  /// nonce is remembered only once its MAC held, so a stranger cannot fill
  /// the memory.
  bool check(List<int> proof, {DateTime? now}) {
    if (proof.length != kDoorProofLength) return false;
    final t = now ?? DateTime.now();
    _seen.removeWhere((_, at) => t.difference(at) > kDoorNonceMemory);
    final p = Uint8List.fromList(proof);
    final nonce = Uint8List.sublistView(p, 0, kDoorNonceLength);
    final mac = Uint8List.sublistView(p, kDoorNonceLength);
    final m = _minute(t);
    var ok = false;
    for (var d = -kDoorMinutesTolerance; d <= kDoorMinutesTolerance; d++) {
      // Every window is computed: the time taken says nothing about which held.
      if (_same(_mac(_key, nonce, m + d, _domain), mac)) ok = true;
    }
    if (!ok) return false;
    final id = base64Url.encode(nonce);
    if (_seen.containsKey(id)) return false;
    if (_seen.length >= _noncesAtMost) _seen.remove(_seen.keys.first);
    _seen[id] = t;
    return true;
  }
}
