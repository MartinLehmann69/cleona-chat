/// The envelope forms with a selector (V4.2 §4.3 "Wire format", "PQ
/// cadence"; §4.6 items 2 and 3, "Within 4.2"; S447 U-0, package P5).
///
/// ```
/// form 2  header 4 | version 1 | ephemeral 32 | capsule 1088 | nonce 12 |            sealed part
/// form 3  header 4 | version 1 | ephemeral 32 | capsule 1088 | nonce 12 | selector 4 | sealed part
/// form 4  header 4 | version 1 | ephemeral 32 |                nonce 12 | selector 4 | sealed part
/// ```
///
/// The selector stands at the head of the sealed part and is bound into the
/// AEAD as associated data (`prekey_kem.dart`). Form 3 is 4 B longer than
/// form 2, form 4 is 1,084 B shorter (§4.3 "Implementation"). What is sealed
/// inside — sender address, chain, pair tag or signatures, plaintext — is the
/// same in all three forms (`envelope.dart`).
///
/// ── WHICH FORM ──────────────────────────────────────────────────────────
/// [envelopeFormFor]: a peer that has not shown it reads one-time prekeys
/// gets form 2, exactly as before — every 4.2.8 and 4.2.9 device among them
/// (§4.6 "Within 4.2"). A peer that has shown it gets form 3 or 4 against a
/// key of a batch it issued itself, and form 3 against its identity keys
/// where no usable key is at hand (stage 3). WHICH key is usable, and whether
/// a peer has shown it, is the stock's (P4) and the capability's (P6): they
/// answer through [EnvelopePrekeys]. Unwired, everything stays form 2.
///
/// ── WHICH CANDIDATES ────────────────────────────────────────────────────
/// An envelope that arrived under a code names its pair: only that pair's
/// stock is tried; otherwise every pair's (§4.6 item 2). The selector is
/// computed over the public keys first — one SHA-256 each — and only the
/// keys it names are asked for their secret parts. The identity keys
/// (current and previous generation, §4.5.4) are candidates, too.
///
/// ── NOTHING OPENS ───────────────────────────────────────────────────────
/// A known copy (`envelope_copy.dart`) is said as such and never parked;
/// anything else fails as [EnvelopeBroken.kemClosed] — the one failure that
/// may be parked until the generation or the batch arrives (§4.5.4, F-2 a).
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/crypto/prekey_kem.dart';
import 'package:cleona/core/crypto/secure_memory.dart';
import 'package:mycelium/envelope.dart';
import 'package:mycelium/envelope_copy.dart';
import 'package:mycelium/prekey_batch.dart';

/// The versions the envelope reads (§4.3 "Wire format", §4.6 "Within 4.2"):
/// identity form, selector with capsule, selector without capsule.
const List<int> kEnvelopeVersionsRead = [2, PrekeyForm.withCapsule, PrekeyForm.withoutCapsule];

/// Whether [version] is a form with a selector (3 or 4).
bool envelopeSelectorForm(int version) =>
    version == PrekeyForm.withCapsule || version == PrekeyForm.withoutCapsule;

/// One usable one-time prekey of the recipient, as the stock hands it to a
/// sealing: its public part, `ss_n` (zeroed by the sealing, P-1) and the
/// batch's capsule while the peer has not acknowledged it (§4.3).
typedef EnvelopePrekeyKey = ({Uint8List publicKey, Uint8List keySecret, Uint8List? capsule});

/// How an envelope is sealed.
sealed class EnvelopeForm {
  const EnvelopeForm();
}

/// Form 2: the identity keys, no selector — every peer that has not shown it
/// reads one-time prekeys.
final class EnvelopeFormIdentity extends EnvelopeForm {
  const EnvelopeFormIdentity();
}

/// Form 3 against the identity keys (stage 3, §4.6) — a peer that reads the
/// selector, without a usable one-time prekey.
final class EnvelopeFormSelector extends EnvelopeForm {
  const EnvelopeFormSelector();
}

/// Form 3 (with [key]'s capsule) or 4 (without) against a one-time prekey.
final class EnvelopeFormPrekey extends EnvelopeForm {
  final EnvelopePrekeyKey key;
  const EnvelopeFormPrekey(this.key);
}

/// An envelope with a selector that opened and whose sender held.
/// [candidate] null: it opened under the identity keys (stage 3) — it still
/// shows the sender reads the selector (§4.6 "Within 4.2"). Otherwise the
/// one-time prekey of [pair] it opened under, `SHA-256(envelope)` for the
/// mark against a second copy (§4.6 item 3) and, for form 3, the carried
/// [capsule] with its 16 `ss_n` — returned only after the AEAD and the
/// sender held. The receiver of this record owns [capsuleKeySecrets] and
/// zeroes them (`prekey_envelope.dart`). [timing]: for the log only (P11).
typedef EnvelopePrekeyOpened = ({
  Address sender,
  String? pair,
  PrekeyCandidate? candidate,
  Uint8List? envelopeHash,
  Uint8List? capsule,
  Map<int, Uint8List>? capsuleKeySecrets,
  EnvelopeSelectorTiming timing,
});

/// What an opening with a selector cost (S447 P11, O-14 "selector time on
/// the phone"): the one-time prekeys tried, the time to find the named ones
/// among them ([selector]) and the time of the KEM and AEAD ([open]).
typedef EnvelopeSelectorTiming = ({int candidates, Duration selector, Duration open});

/// Hears an envelope with a selector that no key of the post box opened
/// (not a known copy) — for the log only (P11); wired per post box.
typedef EnvelopeUnopened = void Function(Uint8List envelopeHash, EnvelopeSelectorTiming timing);

final Expando<EnvelopeUnopened> _unopened = Expando('envelope unopened');

/// Wires [f] to the post box [me] (`prekey_capability.dart`).
void envelopeUnopenedWire(PostBox me, EnvelopeUnopened f) => _unopened[me] = f;

/// What the envelope asks of the one-time prekeys of an identity. The pool
/// implements it (`prekey_envelope.dart`), with the capability (P6); wired
/// per post box ([envelopePrekeysWire]).
abstract interface class EnvelopePrekeys implements PrekeyCandidates {
  /// Whether [to] has shown it reads one-time prekeys (§4.6 "Within 4.2").
  bool prekeysReadBy(Address to);

  /// A usable key of a batch [to] issued itself, or null (stage 3). Asked
  /// only where [prekeysReadBy] holds; the key counts as used from here.
  EnvelopePrekeyKey? prekeySealKey(Address to);

  /// COPIES of the secret parts of [c] and the pair whose stock it is, or
  /// null when its secret key is gone. The opening zeroes the copies.
  ({OneTimeCandidate secret, String pair})? prekeySecret(PrekeyCandidate c);

  /// An envelope with a selector opened — see [EnvelopePrekeyOpened].
  void prekeyOpened(EnvelopePrekeyOpened opened);

  /// The pair and message identifier of the envelope with [envelopeHash]
  /// if it was opened against a one-time prekey in the last 15 days (§4.6
  /// "A second copy"), else null. [pair]: only that pair's record.
  ({String pair, Uint8List identifier})? prekeyCopyOf(Uint8List envelopeHash, {String? pair});
}

final Expando<EnvelopePrekeys> _prekeys = Expando('envelope prekeys');

/// Wires [prekeys] to the post box [me].
void envelopePrekeysWire(PostBox me, EnvelopePrekeys prekeys) => _prekeys[me] = prekeys;

/// The one-time prekeys wired to [me], or null.
EnvelopePrekeys? envelopePrekeysOf(PostBox me) => _prekeys[me];

/// The form of the next envelope from [sender] to [to] (§4.3, §4.6).
EnvelopeForm envelopeFormFor(PostBox sender, Address to) {
  final p = _prekeys[sender];
  if (p == null || !p.prekeysReadBy(to)) return const EnvelopeFormIdentity();
  final key = p.prekeySealKey(to);
  return key == null ? const EnvelopeFormSelector() : EnvelopeFormPrekey(key);
}

/// The form of a request (2), a decline (3) or a receipt (4) from [sender]
/// to [to]: stage 3, never a one-time prekey (§4.3, §4.6 stage 3, §15.5).
/// First contact reaches a side that may have ended the pair — deleted
/// (§15.9), or a contact only its application kept — and with it dropped its
/// stock (§4.6, `mailbox.dart` `peerEnd`); an envelope against a key of that
/// stock would not open there. The identity keys open it whatever that side
/// still holds of the pair.
EnvelopeForm envelopeFormStage3(PostBox sender, Address to) =>
    _prekeys[sender]?.prekeysReadBy(to) ?? false
        ? const EnvelopeFormSelector()
        : const EnvelopeFormIdentity();

const int _head = 4 + 1 + 32;
const int _sel = PrekeyKem.selectorBytes;

/// Seals [inside] for [recipient] in form 3 or 4 and packs it behind [code].
Uint8List envelopeSelectorSeal(
    Uint8List code, Uint8List inside, Address recipient, EnvelopeForm form) {
  final s = switch (form) {
    EnvelopeFormPrekey(:final key) => PrekeyKem.sealToPrekey(
        plaintext: inside,
        prekeyPublic: key.publicKey,
        keySecret: key.keySecret,
        capsule: key.capsule),
    _ => PrekeyKem.sealToIdentity(
        plaintext: inside,
        identityX25519Pk: recipient.x25519Pk,
        identityMlKemPk: recipient.mlKemPk),
  };
  final b = BytesBuilder(copy: false)
    ..add(code)
    ..addByte(s.version)
    ..add(s.ephemeralPk);
  if (s.capsule case final c?) b.add(c);
  b
    ..add(s.nonce)
    ..add(s.selector)
    ..add(s.ciphertext);
  return b.toBytes();
}

/// The ephemeral key and the selector of the form 3 or 4 [envelope], or null
/// where it has none or is too short — read for the log only (S451
/// measurement 6b, `prekey_envelope.dart` [PrekeyEnvelopePort.parkView]).
({Uint8List eph, Uint8List selector})? envelopeSelectorOf(Uint8List envelope) {
  if (envelope.length <= 4 || !envelopeSelectorForm(envelope[4])) return null;
  final capsuleLength =
      envelope[4] == PrekeyForm.withCapsule ? OqsFFI.mlKemCiphertextLength : 0;
  final at = _head + capsuleLength + 12;
  if (envelope.length <= at + _sel) return null;
  return (
    eph: Uint8List.sublistView(envelope, 5, _head),
    selector: Uint8List.sublistView(envelope, at, at + _sel)
  );
}

/// Opens the form 3 or 4 [envelope] for [recipient]. [pair]: the pair whose
/// code it arrived under, null for every pair. Returns the sealed inside,
/// [held] — to be called with the sender once its pair tag or signature
/// held — and [refused], to be called when the inside is refused before
/// that: it zeroes the `ss_n` derived from a carried capsule (P-1 hygiene,
/// as `per_message_kem.dart:142`). Throws [EnvelopeCopy] for a known copy,
/// [EnvelopeBroken] otherwise.
({Uint8List inside, void Function(Address sender) held, void Function() refused})
    envelopeSelectorOpen(Uint8List envelope, PostBox recipient, String? pair) {
  final version = envelope[4];
  final capsuleLength = version == PrekeyForm.withCapsule ? OqsFFI.mlKemCiphertextLength : 0;
  final at = _head + capsuleLength + 12 + _sel;
  if (envelope.length <= at) throw EnvelopeBroken('too short: ${envelope.length} B');
  Uint8List cut(int from, int n) => Uint8List.fromList(envelope.sublist(from, from + n));
  final eph = cut(5, 32);
  final sealed = PrekeySealed(
    version: version,
    ephemeralPk: eph,
    capsule: capsuleLength == 0 ? null : cut(_head, capsuleLength),
    nonce: cut(_head + capsuleLength, 12),
    selector: cut(_head + capsuleLength + 12, _sel),
    ciphertext: cut(at, envelope.length - at),
  );

  final port = _prekeys[recipient];
  final named = <OneTimeCandidate, ({PrekeyCandidate c, String pair})>{};
  final watch = Stopwatch()..start(); // P11: the selector time, log only
  var candidates = 0;
  for (final c in port?.prekeyCandidates(pair: pair) ?? const <PrekeyCandidate>[]) {
    candidates++;
    if (!_equal(PrekeyKem.selector(c.publicKey, eph), sealed.selector)) continue;
    final s = port!.prekeySecret(c);
    if (s != null) named[s.secret] = (c: c, pair: s.pair);
  }
  final selectorTime = watch.elapsed;
  watch.reset();
  final PrekeyOpened? o;
  try {
    o = PrekeyKem.open(sealed: sealed, oneTime: named.keys.toList(), identity: [
      for (final g in recipient.kemOpeners)
        IdentityCandidate.fromSecrets(x25519Sk: g.x25519Sk, mlKemSk: g.mlKemSk),
    ]);
  } finally {
    // The port hands out copies (EnvelopePrekeys.prekeySecret); nothing of
    // them is needed once the AEAD has decided.
    for (final k in named.keys) {
      SecureMemory.zeroAll([
        k.secretKey,
        if (k.batchMlKemSecretKey case final m?) m,
        ...k.keySecrets,
      ]);
    }
  }
  final EnvelopeSelectorTiming timing =
      (candidates: candidates, selector: selectorTime, open: watch.elapsed);
  if (o == null) {
    if (port != null) {
      final hash = envelopeHash(envelope);
      if (port.prekeyCopyOf(hash, pair: pair) case final copy?) {
        throw EnvelopeCopy(copy.identifier, copy.pair);
      }
      _unopened[recipient]?.call(hash, timing); // P11, log only
    }
    throw EnvelopeBroken(EnvelopeBroken.kemClosed);
  }
  final opened = o;
  final by = opened.oneTime == null ? null : named[opened.oneTime];
  var handed = false;
  void refused() {
    if (handed) return;
    SecureMemory.zeroAll(opened.capsuleKeySecrets?.values.toList() ?? const []);
  }

  return (
    inside: opened.plaintext,
    held: (sender) {
      // §4.6 "Within 4.2": a one-time prekey only of a batch issued to that peer.
      if (by != null && _hex(sender.identifier) != by.pair) {
        refused();
        throw EnvelopeBroken('one-time prekey of another pair');
      }
      if (port == null) return refused();
      handed = true; // the port owns the capsule's ss_n from here
      port.prekeyOpened((
        sender: sender,
        pair: by?.pair,
        candidate: by?.c,
        envelopeHash: by == null ? null : envelopeHash(envelope),
        capsule: sealed.capsule,
        capsuleKeySecrets: opened.capsuleKeySecrets,
        timing: timing,
      ));
    },
    refused: refused,
  );
}

/// The identifier of a pair as the stock names it (`mailbox.dart`,
/// `identifierFrom`): lowercase hex.
String _hex(Uint8List b) =>b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

bool _equal(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
