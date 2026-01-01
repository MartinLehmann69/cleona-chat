/// The attestation of the moderation channel and the witness key (v4_2
/// §16.0 "The attestation", "The witness key"; §16.5 "Age from
/// attestations", "Anchor against backdating"). S443 B11, owner S442 E-14
/// "O-2 a O-3 a", E-24 "Q-1 a … Q-3 c".
///
/// **The attestation.** "An attestation carries the SHA-256 of the object
/// (32 B), the UTC minute of acceptance (minutes since 1970-01-01, 4 B), for
/// a case the holder's Merkle root of the candidate registrations of the
/// case's language and selection period (32 B), the holder's witness public
/// key (32 B) and the witness signature over all of it (64 B); it names no
/// address and no state root." On the wire and in the device database:
///
/// ```
/// object SHA-256 (32) | minute (4, BE) | [root (32)] | witness key (32) |
/// signature (64): Ed25519 of the witness key over
///                 "cleona-moderation-attestation-v1" ‖ every byte before it
/// ```
///
/// 132 B, for a case 164 B — the two forms are told apart by their length
/// alone (owner S443 E-2 follow-up F-1: no byte the norm does not list).
/// Where several stand in a row (the envelope below) the envelope counts
/// the two forms apart.
///
/// **What an object carries** ([attestationsKept]): "the earliest two under
/// different witness keys, and for a case also two under different witness
/// keys that name the root it carries … Two attestations under one witness
/// key count as one." The choice is a function of the attestations alone, so
/// two holders that met the same ones keep the same ones.
///
/// **The age** ([attestedMinute], [attestedAge]): "from the minute of the
/// earliest of k = 2 attestations under different witness keys — in whole
/// UTC days in the live network, in minutes in the beta network". Fewer than
/// two witness keys: no age yet.
///
/// **How it travels** ([attestationEnvelope]): outside the signed object —
/// identifier and hash stay those of the signed object. In the moderation
/// channel ([durableCarriesAttestations]) a deposit (`0x90`) and the object
/// a holder hands out on a fetch (`0x92`/`0x93`) are `count (1) | count
/// attestations | [appendix] | signed object` (`durable_appendix.dart`); in a
/// cover packet (`0x06`) it travels without them. Channels 1, 2 are untouched — 4.2.8 and 4.2.9
/// never fetch from or deposit in channel 3 (§16.0 "Older 4.2 versions").
///
/// **The witness key.** One Ed25519 key pair per device that holds the
/// moderation channel, drawn once at random, kept in the device database,
/// never changed, signing nothing but attestations — not derived from the
/// master seed ([drawWitnessSecretKey], `DeviceStore.witnessSecretKey`).
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/durable_appendix.dart';
import 'package:mycelium/durable_id.dart';
import 'package:mycelium/durable_stock.dart';

/// `k` of §16.0: attestations under different witness keys an age needs.
const int kAttestationsNeeded = 2;

/// The most an object carries: two, and for a case two more naming its root.
const int kAttestationsCarriedAtMost = 2 * kAttestationsNeeded;

/// The label of the witness signature (a fixed identifier, CLAUDE.md
/// rule 12: renaming it would break every counterpart).
const String kAttestationLabel = 'cleona-moderation-attestation-v1';

const int kAttestationShaBytes = 32;
const int kAttestationRootBytes = 32;
const int kWitnessKeyBytes = 32;
const int kWitnessSecretBytes = 64;
const int kWitnessSignatureBytes = 64;

/// Without a root: SHA-256, minute, witness key, signature — 132 B.
const int kAttestationBytes =
    kAttestationShaBytes + 4 + kWitnessKeyBytes + kWitnessSignatureBytes;

/// With a root (a case) — 164 B.
const int kAttestationWithRootBytes = kAttestationBytes + kAttestationRootBytes;

/// What an envelope adds to an object at most: two counts, four
/// attestations with a root and an appendix with its length.
const int kAttestationEnvelopeAtMost = 2 +
    kAttestationsCarriedAtMost * kAttestationWithRootBytes +
    2 +
    kDurableAppendixAtMost;

/// The channels whose objects carry attestations: the moderation channel.
bool durableCarriesAttestations(int channel) => channel == kChannelModeration;

/// The UTC minute of [t] (minutes since 1970-01-01).
int attestationMinuteOf(DateTime t) =>
    t.toUtc().millisecondsSinceEpoch ~/ Duration.millisecondsPerMinute;

/// A fresh witness key: the 64 B Ed25519 secret key (seed ‖ public key).
Uint8List drawWitnessSecretKey() =>
    SodiumFFI().generateEd25519KeyPair().secretKey;

/// The public half of a witness secret key.
Uint8List witnessPublicOf(Uint8List secretKey) =>
    Uint8List.fromList(secretKey.sublist(kWitnessSecretBytes - kWitnessKeyBytes));

class DurableAttestation {
  /// SHA-256 of the signed object.
  final Uint8List objectSha256;

  /// UTC minute of acceptance.
  final int minute;

  /// For a case: the holder's Merkle root of the candidate registrations.
  final Uint8List? root;
  final Uint8List witness;
  final Uint8List signature;

  /// The encoding above.
  final Uint8List bytes;

  DurableAttestation._(this.objectSha256, this.minute, this.root, this.witness,
      this.signature, this.bytes);

  static Uint8List _signed(Uint8List sha, int minute, Uint8List? root,
      Uint8List witness) {
    final b = BytesBuilder(copy: false)
      ..add(sha)
      ..add([minute >> 24 & 0xFF, minute >> 16 & 0xFF, minute >> 8 & 0xFF,
          minute & 0xFF]);
    if (root != null) b.add(root);
    b.add(witness);
    return b.takeBytes();
  }

  static Uint8List _message(Uint8List signed) =>
      Uint8List.fromList([...kAttestationLabel.codeUnits, ...signed]);

  /// Signs an attestation of the object with SHA-256 [objectSha256].
  factory DurableAttestation.sign(
      {required Uint8List objectSha256,
      required int minute,
      Uint8List? root,
      required Uint8List witnessSecretKey}) {
    if (objectSha256.length != kAttestationShaBytes ||
        (root != null && root.length != kAttestationRootBytes) ||
        witnessSecretKey.length != kWitnessSecretBytes ||
        minute < 0 ||
        minute > 0xFFFFFFFF) {
      throw ArgumentError('attestation fields out of range');
    }
    final witness = witnessPublicOf(witnessSecretKey);
    final signed = _signed(objectSha256, minute, root, witness);
    final sig = SodiumFFI().signEd25519(_message(signed), witnessSecretKey);
    return DurableAttestation._(Uint8List.fromList(objectSha256), minute,
        root == null ? null : Uint8List.fromList(root), witness, sig,
        Uint8List.fromList([...signed, ...sig]));
  }

  /// Reads ONE attestation at [offset] of the form [withRoot] says; `null`
  /// when [b] is too short. Does not check the signature ([verify]).
  static DurableAttestation? read(Uint8List b, int offset,
      {required bool withRoot}) {
    final n = withRoot ? kAttestationWithRootBytes : kAttestationBytes;
    if (offset < 0 || b.length < offset + n) return null;
    final a = Uint8List.fromList(b.sublist(offset, offset + n));
    var p = 0;
    Uint8List take(int k) => Uint8List.fromList(a.sublist(p, p += k));
    final sha = take(kAttestationShaBytes);
    final m = take(4);
    final minute = (m[0] << 24) | (m[1] << 16) | (m[2] << 8) | m[3];
    final root = withRoot ? take(kAttestationRootBytes) : null;
    final witness = take(kWitnessKeyBytes);
    final sig = take(kWitnessSignatureBytes);
    return DurableAttestation._(sha, minute, root, witness, sig, a);
  }

  /// One attestation, its form told by its length (132 / 164 B), or `null`.
  static DurableAttestation? parse(Uint8List b) => switch (b.length) {
        kAttestationBytes => read(b, 0, withRoot: false),
        kAttestationWithRootBytes => read(b, 0, withRoot: true),
        _ => null,
      };

  /// The witness signature holds. Checking needs nothing else (§16.0).
  bool verify() => SodiumFFI().verifyEd25519(
      _message(_signed(objectSha256, minute, root, witness)), signature, witness);

  /// Whether it attests the object with SHA-256 [sha].
  bool isFor(Uint8List sha) => _same(objectSha256, sha);

  /// The 16 B the identifier carries (§16.0 "Identifier").
  Uint8List get identifierHash =>
      Uint8List.fromList(objectSha256.sublist(0, kIdentifierHashBytes));

  bool namesRoot(Uint8List r) => root != null && _same(root!, r);

  String get witnessKey => _hex(witness);

  @override
  bool operator ==(Object other) =>
      other is DurableAttestation && _same(bytes, other.bytes);

  @override
  int get hashCode => Object.hashAll(signature.take(8));
}

/// Earlier first: minute, then witness key, then the bytes — a total order,
/// so every holder chooses alike.
int attestationOrder(DurableAttestation a, DurableAttestation b) {
  var c = a.minute.compareTo(b.minute);
  if (c != 0) return c;
  c = _compare(a.witness, b.witness);
  return c != 0 ? c : _compare(a.bytes, b.bytes);
}

/// The attestations an object keeps of [all] (§16.0): the earliest
/// [kAttestationsNeeded] under different witness keys, and for a case
/// ([root]: the root it carries) also the earliest ones under different
/// witness keys that name [root]. Earliest first, no duplicates.
List<DurableAttestation> attestationsKept(Iterable<DurableAttestation> all,
    {Uint8List? root}) {
  final sorted = {...all}.toList()..sort(attestationOrder);
  final kept = <DurableAttestation>[];
  void pick(bool Function(DurableAttestation) when) {
    final keys = <String>{};
    for (final a in sorted) {
      if (keys.length >= kAttestationsNeeded) return;
      if (!when(a) || !keys.add(a.witnessKey)) continue;
      if (!kept.contains(a)) kept.add(a);
    }
  }

  pick((_) => true);
  if (root != null) pick((a) => a.namesRoot(root));
  return kept..sort(attestationOrder);
}

int _witnessCount(Iterable<DurableAttestation> all,
        [bool Function(DurableAttestation)? when]) =>
    {for (final a in all) if (when == null || when(a)) a.witnessKey}.length;

/// "A holder adds its own only while one of these is missing."
bool attestationMissing(Iterable<DurableAttestation> kept, {Uint8List? root}) =>
    _witnessCount(kept) < kAttestationsNeeded ||
    (root != null &&
        _witnessCount(kept, (a) => a.namesRoot(root)) < kAttestationsNeeded);

/// Whether [root] is named by at least two different witness keys — a case
/// counts as verifiable then (§16.4 "Verifiability of the selection").
bool attestationsNameRoot(Iterable<DurableAttestation> all, Uint8List root) =>
    _witnessCount(all, (a) => a.namesRoot(root)) >= kAttestationsNeeded;

/// The minute an object's age counts from — the earliest of
/// [kAttestationsNeeded] attestations under different witness keys — or
/// `null` while fewer witness keys attested it.
int? attestedMinute(Iterable<DurableAttestation> all) {
  if (_witnessCount(all) < kAttestationsNeeded) return null;
  var m = all.first.minute;
  for (final a in all) {
    if (a.minute < m) m = a.minute;
  }
  return m;
}

/// The age at [nowMinute] of an object attested since [sinceMinute]: whole
/// UTC days (live network) or minutes (beta network, [inMinutes]).
int attestedAge(int sinceMinute, int nowMinute, {required bool inMinutes}) =>
    inMinutes
        ? nowMinute - sinceMinute
        : nowMinute ~/ Duration.minutesPerDay -
            sinceMinute ~/ Duration.minutesPerDay;

/// The instant an age of whole UTC days or of minutes starts: the minute
/// itself, or in the live network the start of its UTC day — so that
/// `now - start ≥ n days` holds exactly when n whole UTC days have passed.
DateTime attestedStart(int sinceMinute, {required bool inMinutes}) =>
    DateTime.fromMillisecondsSinceEpoch(
        (inMinutes
                ? sinceMinute
                : sinceMinute - sinceMinute % Duration.minutesPerDay) *
            Duration.millisecondsPerMinute,
        isUtc: true);

/// `count without root (1) | count with root (1) | those without a root
/// (132 B each) | those with a root (164 B each) | object` — at most
/// [kAttestationsCarriedAtMost] attestations, the first ones of
/// [attestations]. Two counts, because the length of an attestation alone
/// tells its form, and the reader of a deposit (`0x90` carries no
/// identifier) cannot learn the kind before the object behind the list. An
/// [appendix] (1 to [kDurableAppendixAtMost] B, else left out; S444 K1) sets
/// [kAppendixFlag] in the first count: `length (2, BE) | appendix` precedes
/// the object.
Uint8List attestationEnvelope(List<DurableAttestation> attestations, Uint8List object,
    {Uint8List? appendix}) {
  final carried = attestations.take(kAttestationsCarriedAtMost).toList();
  final plain = [for (final a in carried) if (a.root == null) a];
  final rooted = [for (final a in carried) if (a.root != null) a];
  final fits = (appendix?.length ?? 0) > 0 && appendix!.length <= kDurableAppendixAtMost;
  final x = fits ? appendix : null;
  final b = BytesBuilder(copy: false)
    ..addByte(plain.length | (x == null ? 0 : kAppendixFlag))
    ..addByte(rooted.length);
  for (final a in [...plain, ...rooted]) {
    b.add(a.bytes);
  }
  if (x != null) b..add([x.length >> 8, x.length & 0xFF])..add(x);
  b.add(object);
  return b.takeBytes();
}

/// The parts of an envelope, or `null` when it is malformed or carries no
/// object; [appendix] `null` when it carries none.
({List<DurableAttestation> attestations, Uint8List object, Uint8List? appendix})?
    attestationEnvelopeRead(Uint8List b) {
  if (b.length < 2) return null;
  final plain = b[0] & ~kAppendixFlag, n = plain + b[1];
  if (n > kAttestationsCarriedAtMost) return null;
  final atts = <DurableAttestation>[];
  var p = 2;
  for (var i = 0; i < n; i++) {
    final a = DurableAttestation.read(b, p, withRoot: i >= plain);
    if (a == null) return null;
    atts.add(a);
    p += a.bytes.length;
  }
  Uint8List? appendix;
  if (b[0] & kAppendixFlag != 0) {
    if (b.length < p + 2) return null;
    final len = b[p] << 8 | b[p + 1];
    p += 2;
    if (len == 0 || len > kDurableAppendixAtMost || b.length < p + len) return null;
    appendix = Uint8List.fromList(b.sublist(p, p += len));
  }
  if (p >= b.length) return null;
  return (
    attestations: atts,
    object: Uint8List.fromList(b.sublist(p)),
    appendix: appendix,
  );
}

/// mycelium: what the transport needs of a stock whose channel carries
/// attestations (the application's moderation holdings). Optional, like
/// [DurableKindFilter]; a stock without it hands out and deposits objects
/// with no attestations and answers a deposit with `0x91`.
abstract interface class DurableAttesting {
  /// The attestations kept for [id] — handed out with the object.
  List<DurableAttestation> attestationsOf(DurableId id);

  /// Attestations met with [id] on a fetch, a deposit or in a `0x99`: the
  /// stock checks each, adds what it lacks and keeps those [attestationsKept]
  /// asks for. Known only from the cover stream, it stays so unless one of
  /// them is under another witness key (D-149).
  void meet(DurableId id, List<DurableAttestation> attestations);

  /// This holder accepted [id] — a deposit, or [fromCover] taken from the
  /// cover stream: its own attestation goes into its copy while one is
  /// missing. Returns it (for the `0x99` of a deposit), or `null` when [id]
  /// is not held here.
  DurableAttestation? attest(DurableId id, {bool fromCover = false});

  /// Known only from the cover stream (taken from it, or built here and
  /// released into it: nothing comes back, S452 HR-1), with fewer than
  /// [kAttestationsNeeded] witness keys, and [namer] (`address:port`) not
  /// asked for it yet unless this device built [id] (§16.0, D-149).
  bool lacksAttestations(DurableId id, {String? namer});

  /// A further fetch of [id] from [namer] begins — on a naming, never on a
  /// clock; spent only once [meet] brings a witness key not kept yet (D-149, D-204).
  void refetching(DurableId id, {String? namer});
}

DurableAttesting? durableAttestingOf(DurableStock stock) =>
    stock is DurableAttesting ? stock as DurableAttesting : null;

/// An object of [channel] taken whole from the cover stream and kept (held,
/// or carried as a passage) — the holder writes its own attestation into its
/// copy; nothing goes back (§16.0 "From the cover stream", §16.5 "Feed-in"
/// (1)). For the hook `CoverModeration.onTakenFromCover` (building block
/// B10): `(o) => durableAttestFromCover(stock, kChannelModeration, o)`.
void durableAttestFromCover(DurableStock stock, int channel, Uint8List object) {
  if (!durableCarriesAttestations(channel)) return;
  durableAttestingOf(stock)
      ?.attest(DurableId.of(channel, object), fromCover: true);
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

int _compare(Uint8List a, Uint8List b) {
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    if (a[i] != b[i]) return a[i] - b[i];
  }
  return a.length - b.length;
}

String _hex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
