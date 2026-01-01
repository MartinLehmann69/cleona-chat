/// The door's TLS certificate — self-signed, drawn once and kept
/// (S457 E-17 A-F3 a: a real TLS 1.3 library at the door, the deviation from
/// E-75 at this one place; the library is the platform's TLS stack behind
/// `dart:io`).
///
/// ── WHY RSA, AND WHY HERE ─────────────────────────────────────────────────
///
/// `SecurityContext` takes a PEM certificate and key; nothing in the tree
/// makes one, and `mycelium` declares no package that could (`card.dart`
/// "OPEN SEAM"). Ed25519 keys are at hand (libsodium), but a TLS client
/// accepts an Ed25519 server certificate only where it offers that signature
/// algorithm, and the client stacks of the platforms do not all do so by
/// default. RSA-2048 with SHA-256 every TLS 1.3 client takes. The key is drawn
/// once per door (a few seconds, off the event loop) and kept with the door
/// key (`door_store.dart`), so the certificate a caller sees does not change
/// with every start.
///
/// The common name is random per door: a fixed name would mark every door to
/// a scanner. The caller does not check the chain — what proves the door is
/// the shell handshake inside the tunnel (§4.2), not a certificate authority.
///
/// ── WHAT IS BUILT ─────────────────────────────────────────────────────────
///
/// X.509 v3, serial 8 random bytes, validity from yesterday to 2049-12-31
/// (the last UTCTime), issuer = subject, `sha256WithRSAEncryption`
/// (PKCS #1 v1.5 signature); the key as PKCS #1 `RSA PRIVATE KEY`.
library;

import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

/// The certificate and its key, both PEM.
typedef DoorCertificate = ({String certificate, String key});

// DER tags (decimal: kind bytes stand in `kinds.dart` only, and these are none).
const int _tInteger = 2, _tBitString = 3, _tNull = 5, _tOid = 6;
const int _tUtf8 = 12, _tUtcTime = 23, _tSequence = 48, _tSet = 49;
const int _tExplicit0 = 160;

// OIDs, body bytes.
const List<int> _oidRsa = [42, 134, 72, 134, 247, 13, 1, 1, 1];
const List<int> _oidSha256Rsa = [42, 134, 72, 134, 247, 13, 1, 1, 11];
const List<int> _oidCommonName = [85, 4, 3];

/// DigestInfo prefix for SHA-256 (RFC 8017 §9.2 note 1).
const List<int> _sha256Prefix = [
  48, 49, 48, 13, 6, 9, 96, 134, 72, 1, 101, 3, 4, 2, 1, 5, 0, 4, 32 //
];

final BigInt _e = BigInt.from(65537);

/// Draws a key and builds the certificate. [sha256] is the platform hash
/// (libsodium in operation); [random] only for probes.
Future<DoorCertificate> doorCertificateMake(
    Uint8List Function(Uint8List) sha256,
    {Random? random}) async {
  final k = await Isolate.run(() => _rsaKey(Random.secure()));
  final r = random ?? Random.secure();
  final n = k[0], d = k[1];
  final name = _seq([
    _tlv(_tSet, _seq([_tlv(_tOid, _oidCommonName), _tlv(_tUtf8, utf8.encode(_hex(r, 6)))]))
  ]);
  final alg = _seq([_tlv(_tOid, _oidSha256Rsa), _tlv(_tNull, const [])]);
  final spki = _seq([
    _seq([_tlv(_tOid, _oidRsa), _tlv(_tNull, const [])]),
    _tlv(_tBitString, [0, ..._seq([_int(n), _int(_e)])]),
  ]);
  final from = DateTime.now().toUtc().subtract(const Duration(days: 1));
  final tbs = _seq([
    _tlv(_tExplicit0, _int(BigInt.two)),
    _int(BigInt.parse(_hex(r, 8), radix: 16) | BigInt.one),
    alg,
    name,
    _seq([_tlv(_tUtcTime, ascii.encode(_utc(from))), _tlv(_tUtcTime, ascii.encode('491231235959Z'))]),
    name,
    spki,
  ]);
  final digest = sha256(Uint8List.fromList(tbs));
  final size = (n.bitLength + 7) ~/ 8;
  final t = [..._sha256Prefix, ...digest];
  final em = [0, 1, for (var i = 0; i < size - t.length - 3; i++) 255, 0, ...t];
  final s = _big(em).modPow(d, n);
  final cert = _seq([tbs, alg, _tlv(_tBitString, [0, ..._fixed(s, size)])]);
  final p = k[2], q = k[3];
  final key = _seq([
    _int(BigInt.zero), _int(n), _int(_e), _int(d), _int(p), _int(q),
    _int(d % (p - BigInt.one)), _int(d % (q - BigInt.one)), _int(q.modInverse(p)),
  ]);
  return (
    certificate: _pem('CERTIFICATE', cert),
    key: _pem('RSA PRIVATE KEY', key),
  );
}

/// n, d, p, q of a 2048-bit key with e = 65537.
List<BigInt> _rsaKey(Random r) {
  while (true) {
    final p = _prime(r, 1024), q = _prime(r, 1024);
    if (p == q) continue;
    final phi = (p - BigInt.one) * (q - BigInt.one);
    if (phi.gcd(_e) != BigInt.one) continue;
    final n = p * q;
    if (n.bitLength != 2048) continue;
    return [n, _e.modInverse(phi), p, q];
  }
}

final List<int> _small = () {
  const limit = 2000;
  final sieve = List.filled(limit, true);
  final out = <int>[];
  for (var i = 2; i < limit; i++) {
    if (!sieve[i]) continue;
    out.add(i);
    for (var j = i * i; j < limit; j += i) {
      sieve[j] = false;
    }
  }
  return out;
}();

BigInt _prime(Random r, int bits) {
  while (true) {
    final bytes = List.generate(bits ~/ 8, (_) => r.nextInt(256));
    bytes[0] |= 192; // the top two bits: p × q has exactly 2 × bits bits
    bytes[bytes.length - 1] |= 1;
    final c = _big(bytes);
    if (_small.any((s) => c % BigInt.from(s) == BigInt.zero)) continue;
    if (_probablyPrime(c, r, 24)) return c;
  }
}

bool _probablyPrime(BigInt n, Random r, int rounds) {
  final m = n - BigInt.one;
  var d = m;
  var s = 0;
  while (d.isEven) {
    d >>= 1;
    s++;
  }
  for (var i = 0; i < rounds; i++) {
    final a = _big(List.generate(32, (_) => r.nextInt(256))) % (n - BigInt.from(3)) +
        BigInt.two;
    var x = a.modPow(d, n);
    if (x == BigInt.one || x == m) continue;
    var composite = true;
    for (var j = 1; j < s; j++) {
      x = x.modPow(BigInt.two, n);
      if (x == m) {
        composite = false;
        break;
      }
    }
    if (composite) return false;
  }
  return true;
}

BigInt _big(List<int> bytes) {
  var v = BigInt.zero;
  for (final b in bytes) {
    v = (v << 8) | BigInt.from(b);
  }
  return v;
}

List<int> _fixed(BigInt v, int size) {
  final out = List.filled(size, 0);
  for (var i = size - 1; i >= 0; i--) {
    out[i] = (v & BigInt.from(255)).toInt();
    v >>= 8;
  }
  return out;
}

List<int> _int(BigInt v) {
  final body = <int>[];
  var x = v;
  do {
    body.insert(0, (x & BigInt.from(255)).toInt());
    x >>= 8;
  } while (x > BigInt.zero);
  if (body[0] >= 128) body.insert(0, 0);
  return _tlv(_tInteger, body);
}

List<int> _tlv(int tag, List<int> body) {
  final n = body.length;
  final len = <int>[];
  if (n < 128) {
    len.add(n);
  } else {
    final b = <int>[];
    for (var x = n; x > 0; x >>= 8) {
      b.insert(0, x & 255);
    }
    len..add(128 | b.length)..addAll(b);
  }
  return [tag, ...len, ...body];
}

List<int> _seq(List<List<int>> parts) =>
    _tlv(_tSequence, [for (final p in parts) ...p]);

String _hex(Random r, int bytes) => List.generate(
    bytes, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();

String _utc(DateTime t) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(t.year % 100)}${two(t.month)}${two(t.day)}'
      '${two(t.hour)}${two(t.minute)}${two(t.second)}Z';
}

String _pem(String label, List<int> der) {
  final b = base64.encode(der);
  final lines = [
    for (var i = 0; i < b.length; i += 64) b.substring(i, min(i + 64, b.length))
  ];
  return '-----BEGIN $label-----\n${lines.join('\n')}\n-----END $label-----\n';
}
