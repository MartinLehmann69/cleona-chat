/// The pair secret and the codes (V4.2 §4.3, §8.1, §8.2, §15.2 —
/// proposal M, owner approval 17.09.2026, D2 = a).
///
/// ── WHAT FOR ─────────────────────────────────────────────────────────────────
///
/// A packet names neither person nor device. Instead of the identifier it carries
/// a **code** that changes per pair, direction and UTC day and without
/// `K_AB` looks like randomness. The fixed neighbour of the recipient knows only
/// the codes that the recipient device has registered with him (§8.1).
///
/// ```
/// dh_AB = X25519(ed2x(founding_sk_A), ed2x(founding_pk_B))
/// K_AB  = HKDF-SHA-256(dh_AB ‖ s_AB [‖ r_1 ‖ r_2], salt = SHA-256("cleona-pair/v1"),
///                      info = sorted(founding_pk_A, founding_pk_B))
/// r_X→Y = HKDF-SHA-256(R_X, "cleona-pair-renewal/v1" ‖ founding_pk_X ‖ founding_pk_Y)
/// code(A→B, d) = first 16 B of HKDF(K_AB, "code" ‖ pk_A ‖ pk_B ‖ d)
/// ```
///
/// **Renewal (D-161, §4.3 "Renewal of the pair secret"):** `r_1`, `r_2` are
/// the renewal parts of the two sides, `r_1` that of the side whose founding
/// key sorts first, 32 zero bytes for a side that has not renewed; while
/// neither has, both are left out and the formula is byte for byte that of
/// every earlier 4.2 version ([pairSecretWith], [renewalPart]). What a pair
/// holds of them and when they take effect: `mailbox_pair_renewal.dart`.
///
/// `s_AB` (32 random bytes) is produced by the accepting side at first contact
/// and returned sealed in the bundle; both keep it with the contact.
/// `dh_AB` binds to the founding keys, `s_AB` holds against a
/// future quantum computer that knows both public keys from cards.
///
/// **Founding key** is the identity's FOUNDING Ed25519 key on both sides,
/// also after an Emergency Key Rotation (§4.3, §4.5.4, D-33):
/// [Address.foundingEd25519Pk] — the current key before any rotation, the
/// first key of the chain after one — and [PostBox.secretParts]'
/// `foundingEd25519Sk` on the own side. `K_AB`, and with it every code,
/// survives the routine KEM rotation; an Emergency Key Rotation and a
/// lock-out renew it (D-161, replacing D-33 E-A1). **The price, named
/// (§4.3):** toward a peer of an earlier 4.2 version the pair secret is not
/// renewed, and whoever holds a founding secret key AND that pair's `s_AB`
/// keeps its codes and its tag.
///
/// **Day keys** (§8.2): per identity and UTC day an Ed25519 pair,
/// derived from the CURRENT signing key — never from the founding key, so
/// that an Emergency Key Rotation takes the post box away from whoever holds
/// the old keys. Contacts get the public parts; deposits are made under
/// [dayValue].
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/address.dart';
import 'package:mycelium/envelope.dart' show PostBox;

/// Length of a code and of a day value.
const int kCodeLength = 16;

/// Length of `s_AB`.
const int kPairRandomLength = 32;

/// How many days one shipment of the own day keys covers (§8.2) — the day-key
/// message and, since proposal E, the request (2) and the answer (3).
const int kDayKeyDays = 31;

final SodiumFFI _na = SodiumFFI();
final Uint8List _salt = _na.sha256(utf8.encode('cleona-pair/v1'));

/// The UTC day as an integer (days since 1970).
int utcDay(DateTime t) =>
    t.toUtc().millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;

Uint8List _dayBytes(int day) =>
    Uint8List(4)..buffer.asByteData().setUint32(0, day, Endian.big);

int _comparison(Uint8List a, Uint8List b) {
  for (var i = 0; i < a.length && i < b.length; i++) {
    if (a[i] != b[i]) return a[i] - b[i];
  }
  return a.length - b.length;
}

/// The founding Ed25519 key of [a] — or [StateError] for a rotated address
/// whose chain this copy does not carry (no pair can be formed then).
Uint8List foundingPk(Address a) =>
    a.foundingEd25519Pk ??
    (throw StateError('rotated address without its chain — founding key '
        'unknown, no pair secret'));

/// `K_AB` from the view of [me] towards [counterpart] — both sides
/// compute the same value, from the FOUNDING keys (§4.3). Without renewal
/// parts; a pair that holds some forms it with them (`mailbox_pair_renewal.dart`).
Uint8List pairSecret(PostBox me, Address counterpart, Uint8List sAB) =>
    pairSecretWith(me, foundingPk(counterpart), sAB);

/// [pairSecret] from the counterpart's FOUNDING Ed25519 key [otherPk] alone:
/// a contact restored from the bundle has no address before its first
/// envelope, only the founding key and `s_AB` the bundle names (§13.2.1,
/// §13.3.2) — and that is all `K_AB` hangs on (§4.3). [ownPart], [peerPart]:
/// the renewal parts of this side and of the counterpart in effect (D-161);
/// with neither the input is `dh_AB ‖ s_AB` as in every earlier 4.2 version.
Uint8List pairSecretWith(PostBox me, Uint8List otherPk, Uint8List sAB,
    {Uint8List? ownPart, Uint8List? peerPart}) {
  if (sAB.length != kPairRandomLength) {
    throw ArgumentError('s_AB must have $kPairRandomLength B, has ${sAB.length}');
  }
  for (final r in [ownPart, peerPart]) {
    if (r != null && r.length != kRenewalPartBytes) {
      throw ArgumentError('a renewal part has $kRenewalPartBytes B, has ${r.length}');
    }
  }
  final ownPk = foundingPk(me.address);
  final sk = me.secretParts().foundingEd25519Sk;
  final f = _formed[sAB];
  // Own secrets and public keys only: no foreign input is compared here.
  if (f != null &&
      _same(f.sk, sk) &&
      _same(f.ownPk, ownPk) &&
      _same(f.otherPk, otherPk) &&
      _same(f.ownPart, ownPart) &&
      _same(f.peerPart, peerPart)) {
    return f.kAB;
  }
  final dh = _na.x25519ScalarMult(
      _na.ed25519SkToX25519(sk), _na.ed25519PkToX25519(otherPk));
  final first = _comparison(ownPk, otherPk) <= 0;
  final info = (BytesBuilder()
        ..add(first ? ownPk : otherPk)
        ..add(first ? otherPk : ownPk))
      .toBytes();
  final input = BytesBuilder()..add(dh)..add(sAB);
  if (ownPart != null || peerPart != null) {
    final zero = Uint8List(kRenewalPartBytes);
    input
      ..add((first ? ownPart : peerPart) ?? zero) // r_1: the side sorting first
      ..add((first ? peerPart : ownPart) ?? zero);
  }
  final kAB =
      _na.hkdfSha256(input.toBytes(), salt: _salt, info: info, length: 32);
  pairSecretsFormed++;
  _formed[sAB] = (
    sk: sk,
    ownPk: ownPk,
    otherPk: otherPk,
    ownPart: ownPart,
    peerPart: peerPart,
    kAB: kAB,
  );
  return kAB;
}

/// What [pairSecretWith] formed last under one seed object. `K_AB` follows
/// from its inputs alone (§4.3), so it is kept AT THE SEED OBJECT together
/// with them, and every use compares all of them: no caller has to report a
/// change, and a renewal part that took effect gives another `K_AB` at the
/// next use. It lives as long as the seed it follows from — a contact or
/// group pair that ended takes it along — and in memory only. Callers must
/// not change the bytes they are given (S477: every confirming answer of a
/// neighbour asks for the codes of all pairs, `node_codes.dart`).
typedef _Formed = ({
  Uint8List sk,
  Uint8List ownPk,
  Uint8List otherPk,
  Uint8List? ownPart,
  Uint8List? peerPart,
  Uint8List kAB,
});
final Expando<_Formed> _formed = Expando('pair secret formed');

/// The codes formed under one `K_AB` object, the latest [_kCodesKept]
/// (yesterday, today and tomorrow in both directions are six).
final Expando<
        List<({int day, Uint8List fromPk, Uint8List toPk, Uint8List code})>>
    _codes = Expando('pair codes formed');
const int _kCodesKept = 8;

/// The first-contact code formed from one invitation code object.
final Expando<Uint8List> _firstContact = Expando('first-contact code formed');

/// Derivations since the process started — for probes, read only.
int pairSecretsFormed = 0, pairCodesFormed = 0, firstContactCodesFormed = 0;

bool _same(Uint8List? a, Uint8List? b) =>
    identical(a, b) ||
    a != null && b != null && a.length == b.length && _comparison(a, b) == 0;

/// Length of a renewal part and of a renewal root (§4.3).
const int kRenewalPartBytes = 32;

/// The renewal part of the side with founding key [fromPk] toward the side
/// with [toPk], from its renewal root [root] (§4.3, D-161):
/// `HKDF-SHA-256(R_X, "cleona-pair-renewal/v1" ‖ founding_pk_X ‖ founding_pk_Y)`.
Uint8List renewalPart(Uint8List root, Uint8List fromPk, Uint8List toPk) {
  if (root.length != kRenewalPartBytes) {
    throw ArgumentError('a renewal root has $kRenewalPartBytes B, has ${root.length}');
  }
  return _na.hkdfSha256(root,
      info: (BytesBuilder()
            ..add(utf8.encode('cleona-pair-renewal/v1'))
            ..add(fromPk)
            ..add(toPk))
          .toBytes(),
      length: kRenewalPartBytes);
}

/// A fresh renewal root: 32 random bytes, never derived from the seed or a key (§4.3).
Uint8List newRenewalRoot() => _na.randomBytes(kRenewalPartBytes);

/// The code of direction [fromPk] → [toPk] on UTC day [day] — both the
/// FOUNDING Ed25519 keys ([foundingPk], §4.3 "Codes").
Uint8List pairCode(Uint8List kAB,
    {required Uint8List fromPk, required Uint8List toPk, required int day}) {
  final kept = _codes[kAB] ??= [];
  for (final c in kept) {
    if (c.day == day && _same(c.fromPk, fromPk) && _same(c.toPk, toPk)) {
      return c.code;
    }
  }
  final info = (BytesBuilder()
        ..add(utf8.encode('code'))
        ..add(fromPk)
        ..add(toPk)
        ..add(_dayBytes(day)))
      .toBytes();
  final code = _na.hkdfSha256(kAB, info: info, length: kCodeLength);
  pairCodesFormed++;
  if (kept.length >= _kCodesKept) kept.removeAt(0);
  kept.add((day: day, fromPk: fromPk, toPk: toPk, code: code));
  return code;
}

/// The first-contact code of a card (§15.2): from its 16-B invitation code.
Uint8List firstContactCode(Uint8List invitationCode) =>
    _firstContact[invitationCode] ??= _firstContactForm(invitationCode);

Uint8List _firstContactForm(Uint8List invitationCode) {
  firstContactCodesFormed++;
  return _na.hkdfSha256(invitationCode,
      info: Uint8List.fromList(utf8.encode('first-contact')),
      length: kCodeLength);
}

/// The key under which the content of a `0x23` is sealed (§8.1:
/// „one part, no message inside, only its own fixed neighbour sealed to the
/// recipient"). Used in `mailbox_pair.dart`.
///
/// Own context word next to `code` and `first-contact`: the same `K_AB`
/// carries several purposes, and one derived key per purpose
/// keeps them apart. A code must never at the same time be a seal key
/// — codes travel openly in the packet (`forward.dart`).
Uint8List suchSealKey(Uint8List kAB) => _na.hkdfSha256(kAB,
    info: Uint8List.fromList(utf8.encode('where-are-you')),
    length: cryptoSecretBoxKeyBytes);

/// Fresh 32 random bytes for `s_AB`.
Uint8List newPairRandom() => _na.randomBytes(kPairRandomLength);

/// The day key of [me] on the UTC day [day] (§8.2).
({Uint8List pk, Uint8List sk}) deriveDayKey(PostBox me, int day) =>
    dayKeyFrom(me.daySeed, day);

/// The day key on [day] from [daySeed] — the current one ([PostBox.daySeed])
/// or, for 7 days after an Emergency Key Rotation, the previous one
/// ([PostBox.previousDaySeed], §8.2).
({Uint8List pk, Uint8List sk}) dayKeyFrom(Uint8List daySeed, int day) {
  final seed = _na.hkdfSha256(
      daySeed,
      info: (BytesBuilder()
            ..add(utf8.encode('day-key'))
            ..add(_dayBytes(day)))
          .toBytes(),
      length: 32);
  final p = _na.generateEd25519KeyPairFromSeed(seed);
  return (pk: p.publicKey, sk: p.secretKey);
}

/// The value under which a post box deposits for this day key — and, in the
/// same form, for an invitation box key `pk_inv` (§15.1; random per
/// invitation, `bundle.dart` `invitationBoxFresh`), so a holder cannot tell
/// the two apart.
Uint8List dayValue(Uint8List dayPk) =>
    Uint8List.sublistView(_na.sha256(dayPk), 0, kCodeLength);
