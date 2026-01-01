/// The WebRTC door's gate before the stack — ICE credentials from the door
/// key, and a STUN check that lets nothing through from a stranger (build
/// plan `berichte/S461-BAUPLAN-WEBRTC-TUER-TARNUNG.md` 1.4).
///
/// ── WHY ───────────────────────────────────────────────────────────────────
///
/// Before DTLS a browser sends an ICE connectivity check (STUN Binding,
/// RFC 8445). A stack that answers every Binding tells a blind prober "here
/// listens WebRTC" — weaker than the door on 443, which closes "without a
/// byte" (§11.6a). So the door answers only a check keyed under a password
/// derived from its door key: whoever lacks the entry gets nothing back,
/// and RL-12 holds here as far as it can.
///
/// ── THE CREDENTIALS ───────────────────────────────────────────────────────
///
/// The caller draws its ufrag (4 ICE characters, as libwebrtc does). From
/// the door key and that ufrag both sides derive the rest:
///
/// ```
/// h1 = HMAC-SHA256(door key, "cleona-door-webrtc-ice-1" ‖ 0x01 ‖ caller ufrag)
/// h2 = HMAC-SHA256(door key, "cleona-door-webrtc-ice-1" ‖ 0x02 ‖ caller ufrag)
/// door ufrag = base64(h1[0..3])   (4 characters)
/// door pwd   = base64(h1[3..21])  (24 characters)
/// caller pwd = base64(h2[0..18])  (24 characters)
/// ```
/// Standard base64 uses exactly the ICE characters (ALPHA, DIGIT, "+",
/// "/"). Every session has other credentials, as with a browser; nothing is
/// imitated — it is ICE with credentials agreed in advance instead of SDP.
///
/// ── THE GATE ──────────────────────────────────────────────────────────────
///
/// A source (`ip:port`) not yet admitted gets nothing through but a STUN
/// Binding request (RFC 8489: cookie, length, FINGERPRINT) whose USERNAME is
/// `<door ufrag>:<caller ufrag>` with the door ufrag derived as above and
/// whose MESSAGE-INTEGRITY holds under the derived door pwd. Its
/// transaction ID is kept 5 minutes; the same ID from another source is a
/// replay and is dropped (a retransmit from the same source passes). Once
/// admitted, a source's datagrams go to its session until it is forgotten.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart' show SodiumFFI;
import 'package:mycelium/door_entry.dart' show kDoorKeyLength;
import 'package:mycelium/door_listener.dart' show sha1Digest;

const String _iceDomain = 'cleona-door-webrtc-ice-1';

/// STUN header length, magic cookie (RFC 8489 §5).
const int kStunHeader = 20;
const int kStunCookie = 0x2112A442;

/// Message and attribute types used here (RFC 8489 §18.2, §18.3).
const int kStunBindingRequest = 0x0001;
const int kStunUsername = 0x0006;
const int kStunIntegrity = 0x0008;
const int kStunFingerprint = 0x8028;

/// Transaction IDs kept this long (as the nonces of the proof on 443).
const Duration kStunReplayMemory = Duration(minutes: 5);
const int _transactionsAtMost = 4096;

/// The credentials of one session.
typedef WebrtcIceCredentials = ({
  String doorUfrag,
  String doorPwd,
  String callerUfrag,
  String callerPwd,
});

Uint8List _hmac256(Uint8List key, List<int> data) =>
    SodiumFFI().hmacSha256(key, Uint8List.fromList(data));

/// The credentials for [callerUfrag] under [doorKey].
WebrtcIceCredentials webrtcIceCredentials(Uint8List doorKey, String callerUfrag) {
  if (doorKey.length != kDoorKeyLength) {
    throw ArgumentError('door key must be $kDoorKeyLength bytes');
  }
  final u = ascii.encode(callerUfrag);
  final d = ascii.encode(_iceDomain);
  final h1 = _hmac256(doorKey, [...d, 1, ...u]);
  final h2 = _hmac256(doorKey, [...d, 2, ...u]);
  return (
    doorUfrag: base64.encode(h1.sublist(0, 3)),
    doorPwd: base64.encode(h1.sublist(3, 21)),
    callerUfrag: callerUfrag,
    callerPwd: base64.encode(h2.sublist(0, 18)),
  );
}

/// A fresh caller ufrag: 4 ICE characters.
String webrtcCallerUfragDraw([Random? random]) {
  final r = random ?? Random.secure();
  return base64.encode(List.generate(3, (_) => r.nextInt(256)));
}

/// HMAC-SHA1 (RFC 2104) — STUN's MESSAGE-INTEGRITY.
Uint8List hmacSha1(List<int> key, List<int> data) {
  var k = key.length > 64 ? sha1Digest(key) : Uint8List.fromList(key);
  k = Uint8List(64)..setRange(0, k.length, k);
  final inner = [for (final b in k) b ^ 0x36, ...data];
  final outer = [for (final b in k) b ^ 0x5c, ...sha1Digest(inner)];
  return sha1Digest(outer);
}

/// CRC-32 (ISO 3309, as STUN's FINGERPRINT uses it).
int crc32(List<int> data) {
  var c = 0xFFFFFFFF;
  for (final b in data) {
    c ^= b;
    for (var i = 0; i < 8; i++) {
      c = c & 1 != 0 ? (c >> 1) ^ 0xEDB88320 : c >> 1;
    }
  }
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

int _u16(Uint8List d, int at) => (d[at] << 8) | d[at + 1];
int _u32(Uint8List d, int at) =>
    (d[at] << 24) | (d[at + 1] << 16) | (d[at + 2] << 8) | d[at + 3];

/// Whether [d] is a well-formed STUN message: top two bits zero, cookie,
/// length matching the datagram and a multiple of 4.
bool stunIs(Uint8List d) =>
    d.length >= kStunHeader &&
    d[0] < 4 &&
    _u32(d, 4) == kStunCookie &&
    _u16(d, 2) + kStunHeader == d.length &&
    _u16(d, 2) % 4 == 0;

/// The attributes of [d] as (type, offset of the attribute header, value),
/// in order; `null` when they do not tile the body.
List<(int, int, Uint8List)>? stunAttributes(Uint8List d) {
  final out = <(int, int, Uint8List)>[];
  var i = kStunHeader;
  while (i < d.length) {
    if (i + 4 > d.length) return null;
    final t = _u16(d, i), n = _u16(d, i + 2);
    if (i + 4 + n > d.length) return null;
    out.add((t, i, Uint8List.sublistView(d, i + 4, i + 4 + n)));
    i += 4 + ((n + 3) & ~3);
  }
  return i == d.length ? out : null;
}

/// Whether MESSAGE-INTEGRITY at attribute offset [at] holds under [pwd]
/// (RFC 8489 §14.5: the length field counts up to the end of this attribute).
bool stunIntegrityHolds(Uint8List d, int at, Uint8List mac, String pwd) {
  if (mac.length != 20) return false;
  final head = Uint8List.fromList(d.sublist(0, at));
  final len = at + 24 - kStunHeader;
  head[2] = len >> 8;
  head[3] = len & 255;
  final want = hmacSha1(utf8.encode(pwd), head);
  var x = 0;
  for (var i = 0; i < 20; i++) {
    x |= want[i] ^ mac[i];
  }
  return x == 0;
}

/// Whether FINGERPRINT at attribute offset [at] holds (RFC 8489 §14.7).
bool stunFingerprintHolds(Uint8List d, int at, Uint8List value) =>
    value.length == 4 &&
    _u32(value, 0) == ((crc32(d.sublist(0, at)) ^ 0x5354554E) & 0xFFFFFFFF);

/// What the gate does with one datagram.
enum WebrtcGateVerdict { drop, admit, pass }

/// The door's gate (file header).
class WebrtcIceGate {
  final Uint8List _key;
  final Set<String> _admitted = {};
  final Map<String, ({String from, DateTime at})> _seen = {};

  WebrtcIceGate(Uint8List key) : _key = Uint8List.fromList(key);

  /// How many sources are admitted now — for probes and the cap.
  int get admitted => _admitted.length;

  /// The verdict on [d] from [from]; with [WebrtcGateVerdict.admit] the
  /// credentials of the new session.
  ({WebrtcGateVerdict verdict, WebrtcIceCredentials? credentials}) check(
      Uint8List d, String from,
      {DateTime? now}) {
    const drop = (verdict: WebrtcGateVerdict.drop, credentials: null);
    if (_admitted.contains(from)) {
      return (verdict: WebrtcGateVerdict.pass, credentials: null);
    }
    if (!stunIs(d) || _u16(d, 0) != kStunBindingRequest) return drop;
    final attrs = stunAttributes(d);
    if (attrs == null || attrs.isEmpty) return drop;
    final last = attrs.last;
    if (last.$1 != kStunFingerprint || !stunFingerprintHolds(d, last.$2, last.$3)) {
      return drop;
    }
    Uint8List? user;
    (int, int, Uint8List)? mi;
    for (final a in attrs) {
      if (a.$1 == kStunUsername && mi == null) user = a.$3;
      if (a.$1 == kStunIntegrity) mi = a;
    }
    if (user == null || mi == null) return drop;
    final String name;
    try {
      name = ascii.decode(user);
    } on FormatException {
      return drop;
    }
    final colon = name.indexOf(':');
    if (colon < 0) return drop;
    final caller = name.substring(colon + 1);
    if (caller.length < 4 || caller.length > 256) return drop;
    final c = webrtcIceCredentials(_key, caller);
    if (name.substring(0, colon) != c.doorUfrag) return drop;
    if (!stunIntegrityHolds(d, mi.$2, mi.$3, c.doorPwd)) return drop;
    final t = now ?? DateTime.now();
    _seen.removeWhere((_, v) => t.difference(v.at) > kStunReplayMemory);
    final tx = base64.encode(d.sublist(8, kStunHeader));
    final before = _seen[tx];
    if (before != null && before.from != from) return drop;
    if (_seen.length >= _transactionsAtMost) _seen.remove(_seen.keys.first);
    _seen[tx] = (from: from, at: t);
    return (verdict: WebrtcGateVerdict.admit, credentials: c);
  }

  /// [from] has a session now: its datagrams pass.
  void admit(String from) => _admitted.add(from);

  /// [from]'s session ended: nothing passes any more without a new check.
  void forget(String from) => _admitted.remove(from);
}
