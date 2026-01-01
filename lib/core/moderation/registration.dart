/// The registration object of a role pseudonym (v4_2 §16.5 "Juror Registry
/// and Role Pseudonyms", §16.3 "Publisher registration", §4.4.3).
/// Moderation block B2, S442.
///
/// Norm (§16.5): per role pseudonym ONE registration object
/// `{ pseudonym_pubkey, sprache(n), flags (ü18, opt-in-jury), sig_pseudonym,
/// erstannahme_quittungen[k] }`. "There is **no** self-asserted registration
/// date; age is the day of the earliest acknowledgment." The object
/// therefore carries no time: the age and the validity are computed from the
/// days of acknowledgment that the caller hands in ([RegistrationStatus]).
/// The acknowledgments themselves (`erstannahme_quittungen`, §16.5 "Age from
/// relay attestations", "Anchor against backdating") are block B11; they are
/// not signed by the pseudonym and are not part of this encoding.
///
/// ── THE FORMAT (version 1) ────────────────────────────────────────────────
///
/// ```
/// version (1) = 1 | pseudonym (32) | generation (2, BE) | flags (1) |
/// language count (1, 1..8) | languages (2 each, ASCII a-z, strictly
/// ascending) | signature (64)
///
/// flags: bit 0 over 18 (self-declaration), bit 1 opt-in "evaluate channel
///        reports", bit 2 registered anew (only with a generation above 0);
///        every other bit 0
/// signature: Ed25519 of the pseudonym over
///            "cleona-role-registration-v1" ‖ bytes 0 up to the signature
/// ```
///
/// **Registered anew** (§16.5 "Age from attestations": "a pseudonym whose
/// registration lapsed registers anew from age zero"; S444 K5b, P39-4): the
/// pseudonym's lapsed generation + 1 with bit 2 set. It is a first
/// generation like generation 0 ([isFirst]): it carries no first generation,
/// its age counts from its own attestations, and the renewals after it
/// carry it as their first generation. Its generation is above the lapsed
/// one's, so a holder replaces the lapsed object by it ([supersedes]), and
/// its bytes differ from every earlier generation, so it is attested anew.
/// A reader without bit 2 (a build before K5b; 4.2.8 and 4.2.9 hold no
/// moderation channel at all) refuses it as malformed — it never takes it
/// for a renewal that keeps the old age.
///
/// The encoding is canonical: one set of fields has exactly one byte string
/// (languages normalized, sorted and unique; unknown flag bits refused;
/// Ed25519 signatures are deterministic). Two own devices that derive the same
/// pseudonym from the same seed and register the same fields produce the SAME
/// bytes, hence the same object hash, and the class keeps one object.
///
/// The generation distinguishes a renewal (§16.5 "annual renewal") from the
/// object it renews: without a field that changes, a renewal would be
/// byte-identical and could not be acknowledged anew. A holder keeps one
/// object per pseudonym, the one with the highest generation
/// ([supersedes]).
///
/// Renewal is an EVENT, not a timer (owner decision S442 E-7, N-8 a,
/// verbatim: "Die Erneuerung erfolgt an der nächsten Kante (§16.0) nach Tag
/// 365. Das ist ein Ereignis, keine Uhr."): [RegistrationAges.renewalAtEdge]
/// is asked at an edge and never schedules anything (CLAUDE.md rule 5).
library;

import 'dart:typed_data';

import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/role_pseudonym.dart';
import 'package:mycelium/durable_attestation.dart';

/// Result of checking a registration object (§16.5 "Key validity").
enum RegistrationCheck {
  valid,

  /// Not a canonical version-1 encoding.
  malformed,

  /// `pseudonym_pubkey` is not a valid Ed25519 point of the main subgroup
  /// (small order, mixed order, off curve or non-canonical).
  invalidPoint,

  /// The self-signature does not verify.
  badSignature,
}

class Registration {
  static const int kVersion = 1;

  /// Domain label of the self-signature. Never reused for anything else.
  static const String kSignLabel = 'cleona-role-registration-v1';

  static const int kFlagOver18 = 0x01;
  static const int kFlagJuryOptIn = 0x02;

  /// Registered anew after a lapse (§16.5); never on generation 0.
  static const int kFlagAnew = 0x04;
  static const int _kKnownFlags = kFlagOver18 | kFlagJuryOptIn | kFlagAnew;

  static const int kMaxLanguages = 8;
  static const int kMaxGeneration = 0xFFFF;

  static const int _kHeader = 1 + 32 + 2 + 1 + 1;
  static const int _kSignature = 64;

  /// The exact bytes as carried; the object hash is taken over them.
  final Uint8List bytes;
  final Uint8List pseudonym;
  final int generation;
  final bool over18;
  final bool juryOptIn;

  /// Registered anew after a lapse (bit 2, §16.5).
  final bool anew;

  /// ISO 639-1 codes, lower case, strictly ascending.
  final List<String> languages;
  final Uint8List signature;

  Registration._(this.bytes, this.pseudonym, this.generation, this.over18,
      this.juryOptIn, this.anew, this.languages, this.signature);

  /// A first generation: generation 0, or a registration anew — the age of
  /// the pseudonym counts from it (§16.5).
  bool get isFirst => generation == 0 || anew;

  /// Builds and signs the registration of [pseudonym]. [languages] are
  /// normalized (lower case, sorted, unique). The first registration has
  /// generation 0; a renewal takes the previous generation + 1, and so does
  /// a registration [anew] after a lapse ([registerAnew]).
  factory Registration.create({
    required RolePseudonym pseudonym,
    required List<String> languages,
    required bool over18,
    required bool juryOptIn,
    int generation = 0,
    bool anew = false,
  }) {
    if (generation < 0 || generation > kMaxGeneration) {
      throw ArgumentError.value(generation, 'generation', 'out of range');
    }
    if (anew && generation == 0) {
      throw ArgumentError('generation 0 is never registered anew');
    }
    final langs = languages.map((l) => l.toLowerCase()).toSet().toList()
      ..sort();
    if (langs.isEmpty || langs.length > kMaxLanguages) {
      throw ArgumentError('1..$kMaxLanguages languages required');
    }
    for (final l in langs) {
      if (!_validLanguage(l)) {
        throw ArgumentError.value(l, 'languages', 'not an ISO 639-1 code');
      }
    }
    final b = BytesBuilder(copy: false)
      ..addByte(kVersion)
      ..add(pseudonym.publicKey)
      ..addByte(generation >> 8)
      ..addByte(generation & 0xFF)
      ..addByte((over18 ? kFlagOver18 : 0) |
          (juryOptIn ? kFlagJuryOptIn : 0) |
          (anew ? kFlagAnew : 0))
      ..addByte(langs.length);
    for (final l in langs) {
      b.add(l.codeUnits);
    }
    final body = b.toBytes();
    final sig = pseudonym.sign(_signedMessage(body));
    final all = Uint8List(body.length + _kSignature)
      ..setRange(0, body.length, body)
      ..setRange(body.length, body.length + _kSignature, sig);
    return parse(all)!;
  }

  /// Reads [bytes] structurally (no cryptography). Returns null for anything
  /// that is not a canonical version-1 encoding.
  static Registration? parse(Uint8List bytes) {
    if (bytes.length < _kHeader + 2 + _kSignature) return null;
    if (bytes[0] != kVersion) return null;
    final flags = bytes[35];
    if (flags & ~_kKnownFlags != 0) return null;
    final generation = (bytes[33] << 8) | bytes[34];
    // Canonical: generation 0 is a first generation without the bit.
    if (flags & kFlagAnew != 0 && generation == 0) return null;
    final count = bytes[36];
    if (count < 1 || count > kMaxLanguages) return null;
    if (bytes.length != _kHeader + 2 * count + _kSignature) return null;
    final langs = <String>[];
    for (var i = 0; i < count; i++) {
      final o = _kHeader + 2 * i;
      final l = String.fromCharCodes(bytes, o, o + 2);
      if (!_validLanguage(l)) return null;
      if (langs.isNotEmpty && langs.last.compareTo(l) >= 0) return null;
      langs.add(l);
    }
    final copy = Uint8List.fromList(bytes);
    final sigStart = copy.length - _kSignature;
    return Registration._(
      copy,
      Uint8List.sublistView(copy, 1, 33),
      generation,
      flags & kFlagOver18 != 0,
      flags & kFlagJuryOptIn != 0,
      flags & kFlagAnew != 0,
      List.unmodifiable(langs),
      Uint8List.sublistView(copy, sigStart),
    );
  }

  /// Parses and verifies [bytes]: the check a holder runs before replicating
  /// (§16.5 "A registration object is only replicated if …").
  static RegistrationCheck check(Uint8List bytes) {
    final r = parse(bytes);
    return r == null ? RegistrationCheck.malformed : r.verify();
  }

  /// §16.5 "Key validity (normative)": the pseudonym must be a valid Ed25519
  /// point not lying in a small subgroup, AND the self-signature verifies.
  /// The point check comes first and is explicit: libsodium's signature
  /// verification refuses small-order keys but not mixed-order ones, and a
  /// mixed-order member makes `LinkableRingSignature.verify` reject a whole
  /// jury's ring (§16.5).
  RegistrationCheck verify() {
    final sodium = SodiumFFI();
    if (!sodium.ed25519IsValidPoint(pseudonym)) {
      return RegistrationCheck.invalidPoint;
    }
    final body = Uint8List.sublistView(bytes, 0, bytes.length - _kSignature);
    try {
      return sodium.verifyEd25519(_signedMessage(body), signature, pseudonym)
          ? RegistrationCheck.valid
          : RegistrationCheck.badSignature;
    } catch (_) {
      return RegistrationCheck.badSignature;
    }
  }

  /// SHA-256 over [bytes] — what acknowledgments name (§16.5 "object hash").
  Uint8List get hash => SodiumFFI().sha256(bytes);

  /// Juror qualification by the object's flags (§16.4 parameter table
  /// "Juror qualification": over-18 flag and opt-in). The age is separate
  /// ([RegistrationStatus]).
  bool get qualifiesAsJurorByFlags => over18 && juryOptIn;

  /// True if this object replaces [other] in the holdings: same pseudonym,
  /// higher generation. One object per pseudonym (§16.5).
  bool supersedes(Registration other) =>
      _equal(pseudonym, other.pseudonym) && generation > other.generation;

  /// The renewal or change of [current] (§16.5 "Renewal is an event",
  /// "A change is a new generation as well"): the next generation of
  /// [pseudonym] with the given fields, and the first generation it carries
  /// — [firstFrame] (the framed generation 0 of this pseudonym) with
  /// [firstAttestations]. `null` when [current] is not this pseudonym's,
  /// its generation is the last one, or [firstFrame] is no generation 0 of
  /// this pseudonym ([CarriedFirstGeneration.of]).
  static ({Registration registration, CarriedFirstGeneration first})? renewal({
    required RolePseudonym pseudonym,
    required Registration current,
    required Uint8List firstFrame,
    required Iterable<DurableAttestation> firstAttestations,
    required List<String> languages,
    required bool over18,
    required bool juryOptIn,
  }) {
    if (!_equal(current.pseudonym, pseudonym.publicKey) ||
        current.generation >= kMaxGeneration) {
      return null;
    }
    final next = Registration.create(
        pseudonym: pseudonym,
        languages: languages,
        over18: over18,
        juryOptIn: juryOptIn,
        generation: current.generation + 1);
    final first = CarriedFirstGeneration.of(next, firstFrame, firstAttestations);
    return first == null ? null : (registration: next, first: first);
  }

  /// The registration anew of [pseudonym] after [lapsed] lapsed (§16.5 "a
  /// pseudonym whose registration lapsed registers anew from age zero"):
  /// generation `lapsed.generation + 1` with [kFlagAnew], carrying no first
  /// generation — its own attestations start the age at zero. `null` when
  /// [lapsed] is not this pseudonym's or its generation is the last one.
  static Registration? registerAnew({
    required RolePseudonym pseudonym,
    required Registration lapsed,
    required List<String> languages,
    required bool over18,
    required bool juryOptIn,
  }) {
    if (!_equal(lapsed.pseudonym, pseudonym.publicKey) ||
        lapsed.generation >= kMaxGeneration) {
      return null;
    }
    return Registration.create(
        pseudonym: pseudonym,
        languages: languages,
        over18: over18,
        juryOptIn: juryOptIn,
        generation: lapsed.generation + 1,
        anew: true);
  }

  static Uint8List _signedMessage(Uint8List body) {
    final label = kSignLabel.codeUnits;
    return Uint8List(label.length + body.length)
      ..setRange(0, label.length, label)
      ..setRange(label.length, label.length + body.length, body);
  }

  static bool _validLanguage(String l) =>
      l.length == 2 &&
      l.codeUnits.every((c) => c >= 0x61 && c <= 0x7A);

  static bool _equal(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a[i] ^ b[i];
    }
    return d == 0;
  }
}

/// The first generation a renewal carries (§16.5 box "registration":
/// "+ first generation // in a renewal only: generation 0 whole, with its
/// attestations, outside the signature"; "Age from attestations": "A renewal
/// carries the first generation whole with its attestations, so it keeps the
/// pseudonym's age and every holder can check that this age belongs to this
/// pseudonym"). S444 K2b.
///
/// As the appendix of the renewal (`mycelium/lib/durable_appendix.dart`) it
/// is an attestation envelope without an appendix of its own —
/// `count (1) | count (1) | attestations (132 B each) | framed generation 0`
/// ([attestationEnvelope]), the form the attestations of a deposit have, so
/// no new layout. Of the attestations only those of the framed generation 0
/// that verify are kept, and of them what §16.0 keeps ([attestationsKept]).
///
/// After a registration anew ([Registration.registerAnew], S444 K5b) the
/// first generation a renewal carries is that registration anew, not
/// generation 0: the age counts from the newest first generation, and of two
/// first generations of one pseudonym a holder keeps the later one
/// (`ModerationStore._takeCarried`).
class CarriedFirstGeneration {
  /// The framed first generation (kind [ModerationKind.registration]); the
  /// attestations name the SHA-256 of these bytes.
  final ModerationObject frame;
  final Registration registration;
  final List<DurableAttestation> attestations;

  CarriedFirstGeneration._(this.frame, this.registration, this.attestations);

  /// [frame] as the first generation [renewal] carries, with those of
  /// [attestations] that are its own. `null` unless [renewal] is no first
  /// generation itself and [frame] is a first generation ([Registration
  /// .isFirst]) of the same pseudonym below [renewal]'s generation whose
  /// self-signature and key hold (§16.5 "Key validity") — "every holder can
  /// check that this age belongs to this pseudonym".
  static CarriedFirstGeneration? of(Registration renewal, Uint8List frame,
      Iterable<DurableAttestation> attestations) {
    if (renewal.isFirst) return null;
    final o = ModerationObject.parse(frame);
    if (o == null || o.kind != ModerationKind.registration) return null;
    final first = Registration.parse(o.body);
    if (first == null ||
        !first.isFirst ||
        first.generation >= renewal.generation ||
        !Registration._equal(first.pseudonym, renewal.pseudonym) ||
        first.verify() != RegistrationCheck.valid) {
      return null;
    }
    final sha = SodiumFFI().sha256(o.bytes);
    final own = [
      for (final a in attestations)
        if (a.root == null && a.isFor(sha) && a.verify()) a,
    ];
    return CarriedFirstGeneration._(
        o, first, List.unmodifiable(attestationsKept(own)));
  }

  /// The first generation an [appendix] of [renewal] carries, or `null`
  /// (malformed, or not [renewal]'s — [of]).
  static CarriedFirstGeneration? read(Registration renewal, Uint8List appendix) {
    final e = attestationEnvelopeRead(appendix);
    if (e == null || e.appendix != null) return null;
    return of(renewal, e.object, e.attestations);
  }

  /// The minute the pseudonym's age counts from, or `null` (fewer than two
  /// witness keys).
  int? get sinceMinute => attestedMinute(attestations);

  /// The appendix bytes ([read] reads them back).
  Uint8List get appendix => attestationEnvelope(attestations, frame.bytes);
}

/// A held registration with the first generation of its pseudonym — what the
/// ages of §16.5 "Age from attestations" are read from. S444 K2b.
///
///   * the pseudonym's age counts from generation 0 ([ageStartMinute]): the
///     held object itself when it is generation 0, else the generation 0 it
///     carries ([CarriedFirstGeneration]); a renewal that carries none has
///     no age yet;
///   * the validity year counts from the current generation
///     ([renewedAtMinute]);
///   * a renewal attested later than validity + grace after the start of
///     its predecessor's validity year finds the registration lapsed and
///     inherits no age, nor does any renewal after it ([lapsedFromMinute];
///     §16.5 "the registration lapses only when no renewal is attested
///     within the 90-day grace period after day 365");
///   * owner S444 E-22 "a", §16.5: "What a change takes away — a language
///     dropped, the opt-in or the over-18 flag switched off — takes effect
///     from that generation on. What it adds counts only from the age of the
///     newest generation: a language or the opt-in the first generation did
///     not carry makes the pseudonym a candidate for it, or entitles it to
///     it, only once that newest generation has the minimum age"
///     ([languageSinceMinute], [jurySinceMinute], [candidateMinutes]; for
///     the over-18 flag of a CSAM reporter [over18SinceAt]).
///
/// All minutes are attested minutes (`attestedMinute`, §16.0); the caller
/// turns them into a state with [RegistrationStatus.attested].
class RegistrationLineage {
  /// The held registration — the highest generation (§16.5).
  final Registration current;

  /// Generation 0 of the pseudonym: [current] itself, or the one it carries;
  /// `null` when a renewal carries none (yet).
  final Registration? first;

  /// The attested minute of [first], or `null`.
  final int? firstMinute;

  /// The attested minute of [current], or `null`.
  final int? currentMinute;

  /// §16.5 "the registration lapses only when no renewal is attested within
  /// the 90-day grace period after day 365": when a generation of this
  /// lineage since its first generation came too late
  /// ([RegistrationAges.renewedTooLate]), the minute the validity year that
  /// lapsed counted from; `null` while the lineage has not lapsed. Never set
  /// for a first generation — a registration anew starts a lineage of its
  /// own.
  final int? lapsedFromMinute;

  RegistrationLineage._(this.current, this.first, this.firstMinute,
      this.currentMinute, this.lapsedFromMinute);

  /// [current] with the attested minute of its own attestations
  /// ([currentMinute]) and, for a renewal, the first generation it carries
  /// ([carriedFirst], checked when it was taken — [CarriedFirstGeneration])
  /// with the attested minute of the attestations carried with it. A
  /// carried registration that is no generation 0 of the same pseudonym is
  /// ignored. [lapsedFromMinute]: the lineage lapsed before [current]
  /// (the holder judged it, `ModerationStore.registrationLineageOf`) — the
  /// renewal then inherits no age: "a pseudonym whose registration lapsed
  /// registers anew from age zero" (§16.5), and the validity year counts
  /// from the year that lapsed, so the owner's device registers anew at its
  /// next edge ([RegistrationAges.renewalAtEdge]).
  factory RegistrationLineage(Registration current,
      {int? currentMinute,
      Registration? carriedFirst,
      int? carriedFirstMinute,
      int? lapsedFromMinute}) {
    // Generation 0, or a registration anew: its own age, from zero (§16.5).
    if (current.isFirst) {
      return RegistrationLineage._(
          current, current, currentMinute, currentMinute, null);
    }
    if (lapsedFromMinute != null) {
      return RegistrationLineage._(
          current, null, null, currentMinute, lapsedFromMinute);
    }
    final fits = carriedFirst != null &&
        carriedFirst.isFirst &&
        carriedFirst.generation < current.generation &&
        Registration._equal(carriedFirst.pseudonym, current.pseudonym);
    return RegistrationLineage._(current, fits ? carriedFirst : null,
        fits ? carriedFirstMinute : null, currentMinute, null);
  }

  /// Whether the lineage lapsed before [current] ([lapsedFromMinute]).
  bool get lapsed => lapsedFromMinute != null;

  /// The minute the pseudonym's age counts from (generation 0), or `null`.
  int? get ageStartMinute => first == null ? null : firstMinute;

  /// The minute the current validity year counts from: the current
  /// generation's; for a first generation the same as [ageStartMinute];
  /// for a lapsed lineage the start of the year that lapsed.
  int? get renewedAtMinute =>
      current.isFirst ? firstMinute : lapsedFromMinute ?? currentMinute;

  /// The minute from which the pseudonym counts for [language] (E-22): the
  /// age of generation 0 when generation 0 carried the language, else the
  /// age of the current generation; `null` when the current generation does
  /// not name it (dropped: from that generation on) or the age is missing.
  int? languageSinceMinute(String language) {
    final l = language.toLowerCase();
    if (!current.languages.contains(l)) return null;
    final f = first;
    return f == null ? null : _since(f.languages.contains(l));
  }

  /// The age start when generation 0 [carried] it, else the later of the
  /// age start and the current generation's minute; `null` without an age
  /// of the pseudonym (no generation 0 known, §16.5: a renewal without its
  /// first generation has no age) or without the needed minute.
  int? _since(bool carried) {
    final start = ageStartMinute;
    if (start == null) return null;
    if (carried) return start;
    final m = currentMinute;
    if (m == null) return null;
    return m > start ? m : start;
  }

  /// The minute from which the jury opt-in counts (E-22), the same way:
  /// `null` when the current generation does not opt in.
  int? get jurySinceMinute {
    if (!current.juryOptIn) return null;
    final f = first;
    return f == null ? null : _since(f.juryOptIn);
  }

  /// The minute from which the over-18 declaration counts for an object of
  /// age [minute] (§16.5): taken away "from that generation on", added "only
  /// from the age of the newest generation". `null`: it does not count, or
  /// the minute that decides is not known here yet. Generations between the
  /// first and the current one are not known to a holder.
  int? over18SinceAt(int minute, RegistrationAges ages) {
    final f = first;
    if (f == null) return null;
    if (current.over18) return _since(f.over18);
    if (!f.over18) return null;
    final off = currentMinute;
    if (off == null) return null;
    DateTime unit(int m) => attestedStart(m, inMinutes: ages.ageInMinutes);
    return unit(minute).isBefore(unit(off)) ? ageStartMinute : null;
  }

  /// The two minutes a jury candidate of [language] is judged by (the
  /// pair `CandidateRegistration` takes, `case_candidates.dart`): the age —
  /// the later of [languageSinceMinute] and [jurySinceMinute] — and the
  /// start of the validity year. `null` when the current generation does
  /// not qualify by its flags (over 18 and opt-in, §16.4) or a minute is
  /// missing.
  ({int since, int renewedAt})? candidateMinutes(String language) {
    if (!current.qualifiesAsJurorByFlags) return null;
    final l = languageSinceMinute(language), j = jurySinceMinute;
    final r = renewedAtMinute;
    if (l == null || j == null || r == null) return null;
    final since = l > j ? l : j;
    return (since: since, renewedAt: r < since ? since : r);
  }
}

/// What to do about one's own registration at an edge (§16.0) — asked there,
/// never scheduled (N-8 a).
enum RenewalAction {
  /// Still inside the validity year.
  none,

  /// The year is over and the grace period runs: deposit the renewal
  /// (generation + 1). The age is kept (§16.5 "lapses only when the annual
  /// renewal is missed").
  renew,

  /// Year and grace period are over: the registration has lapsed; a new one
  /// starts at age 0.
  registerAnew,
}

/// The ages of the registry (§16.5, §16.4 parameter table, §16.3). Live
/// carries the norm values; beta shortens them for EVERY beta device over the
/// network channel (owner decision S442 E-4, N-6 "3b": like D-57, lab and
/// field the same, live checks the real aging). The beta values are a
/// proposal for the norm draft (block B0), not yet norm text.
class RegistrationAges {
  /// "registration ≥ 7 days" (report, juror, channel creation).
  final Duration minAge;

  /// "CSAM reporter qualification: registration ≥ 30 days".
  final Duration csamReporterMinAge;

  /// "annual renewal".
  final Duration validity;

  /// "(90-day grace period)".
  final Duration grace;

  /// An age counts "in whole UTC days in the live network, in minutes in
  /// the beta network" (§16.0 "The attestation"; S443 B11).
  final bool ageInMinutes;

  const RegistrationAges._({
    required this.minAge,
    required this.csamReporterMinAge,
    required this.validity,
    required this.grace,
    this.ageInMinutes = false,
  });

  static const RegistrationAges live = RegistrationAges._(
    minAge: Duration(days: 7),
    csamReporterMinAge: Duration(days: 30),
    validity: Duration(days: 365),
    grace: Duration(days: 90),
  );

  static const RegistrationAges beta = RegistrationAges._(
    ageInMinutes: true,
    // Owner S442 E-19 "b": the ages divided by 5 to speed up tests.
    minAge: Duration(minutes: 2),
    csamReporterMinAge: Duration(minutes: 6),
    // Owner S442 E-11 F-1 b: a week of validity keeps renewals rare; the
    // lapse is proven by the smoke, not by an E2E run.
    validity: Duration(days: 7),
    grace: Duration(days: 1),
  );

  static RegistrationAges forNetwork(NetworkChannel network) =>
      network == NetworkChannel.live ? live : beta;

  /// The ages of the network this build runs on ([activeNetworkChannel]).
  static RegistrationAges get active => forNetwork(activeNetworkChannel);

  /// "Renewal due?" — called at an edge with the day of the earliest
  /// acknowledgment of the CURRENT object ([renewedAt]) and the edge's own
  /// time ([now]).
  RenewalAction renewalAtEdge(
      {required DateTime renewedAt, required DateTime now}) {
    final elapsed = now.difference(renewedAt);
    if (elapsed >= validity + grace) return RenewalAction.registerAnew;
    if (elapsed >= validity) return RenewalAction.renew;
    return RenewalAction.none;
  }

  /// §16.5 "the registration lapses only when no renewal is attested within
  /// the 90-day grace period after day 365": whether the next generation,
  /// attested at [renewalMinute], came too late for the generation whose
  /// validity year counts from [priorMinute] — then that registration had
  /// lapsed and the next generation inherits no age. Both are attested
  /// minutes (§16.0; whole UTC days in the live network, minutes in beta).
  bool renewedTooLate({required int priorMinute, required int renewalMinute}) =>
      renewalAtEdge(
          renewedAt: attestedStart(priorMinute, inMinutes: ageInMinutes),
          now: attestedStart(renewalMinute, inMinutes: ageInMinutes)) ==
      RenewalAction.registerAnew;
}

/// The state of a registration at [now], from the days of acknowledgment.
///
/// [registeredSince]: earliest acknowledgment of the pseudonym's first
/// registration (its age, §16.5). [renewedAt]: earliest acknowledgment of
/// the current object (the start of its validity year); equal to
/// [registeredSince] before the first renewal.
class RegistrationStatus {
  final Duration age;
  final bool lapsed;
  final RegistrationAges ages;

  RegistrationStatus._(this.age, this.lapsed, this.ages);

  factory RegistrationStatus.evaluate({
    required DateTime registeredSince,
    required DateTime renewedAt,
    required DateTime now,
    RegistrationAges? ages,
  }) {
    if (renewedAt.isBefore(registeredSince)) {
      throw ArgumentError('renewedAt lies before registeredSince');
    }
    final a = ages ?? RegistrationAges.active;
    final lapsed =
        a.renewalAtEdge(renewedAt: renewedAt, now: now) ==
            RenewalAction.registerAnew;
    return RegistrationStatus._(now.difference(registeredSince), lapsed, a);
  }

  /// The state from the attestations (§16.0 "The attestation", §16.5 "Age
  /// from attestations"; S443 B11). [registeredSinceMinute]: the minute the
  /// pseudonym's age counts from — the earliest of two attestations under
  /// different witness keys of its first generation (`attestedMinute`,
  /// `ModerationStore.attestedMinuteOf`; a renewal carries that generation
  /// whole with its attestations). [renewedAtMinute]: the same of the
  /// current generation; absent before the first renewal. `null` while the
  /// first generation has fewer than two witness keys — no age yet. Live
  /// counts whole UTC days, beta minutes ([RegistrationAges.ageInMinutes]).
  static RegistrationStatus? attested({
    required int? registeredSinceMinute,
    int? renewedAtMinute,
    required DateTime now,
    RegistrationAges? ages,
  }) {
    if (registeredSinceMinute == null) return null;
    final a = ages ?? RegistrationAges.active;
    DateTime start(int m) => attestedStart(m, inMinutes: a.ageInMinutes);
    final since = start(registeredSinceMinute);
    final renewed = start(renewedAtMinute ?? registeredSinceMinute);
    return RegistrationStatus.evaluate(
        registeredSince: since,
        renewedAt: renewed.isBefore(since) ? since : renewed,
        now: now,
        ages: a);
  }

  /// Not lapsed and at least [minimum] old.
  bool reached(Duration minimum) => !lapsed && age >= minimum;

  /// Counts for reports, juries and channel creation ("≥ 7 days").
  bool get effective => reached(ages.minAge);

  /// Age qualification of a CSAM reporter ("≥ 30 days"; the over-18 flag is
  /// checked on the object).
  bool get qualifiesForCsamReport => reached(ages.csamReporterMinAge);
}

/// The selection period (owner S442 E-26 "Q-9 b"; v4_2 §16.4 "Beta
/// network", table row "Selection period: jury selection and candidate root
/// (§16.4), one own registration per device (§16.5)": live 1 UTC day, beta
/// network 2 minutes, "numbered from 1970-01-01 00:00 UTC").
///
/// Wherever §16.4–§16.6 speak of the selection day or `day`, this is the
/// number: the `day` of the selection point H (`jury_selection.dart`), the
/// period of the candidate root (`case_candidates.dart`) and the pace of
/// one's own registrations ([mayFeedOwnRegistration], §16.5 "Feed-in" (2)).
///
/// A period starts no clock (CLAUDE.md rule 5): it is a number computed
/// from a minute that something else hands in — an attestation, or the
/// moment of an edge.
class SelectionPeriods {
  /// Minutes per selection period.
  final int periodMinutes;

  const SelectionPeriods._(this.periodMinutes);

  static const SelectionPeriods live =
      SelectionPeriods._(Duration.minutesPerDay);
  static const SelectionPeriods beta = SelectionPeriods._(2);

  static SelectionPeriods forNetwork(NetworkChannel network) =>
      network == NetworkChannel.live ? live : beta;

  /// The periods of the network this build runs on.
  static SelectionPeriods get active => forNetwork(activeNetworkChannel);

  /// The number of the period [minute] lies in (4 B in H, §16.4).
  int periodOf(int minute) {
    if (minute < 0) throw ArgumentError.value(minute, 'minute', 'before 1970');
    return minute ~/ periodMinutes;
  }

  /// The first minute of [period].
  int startMinute(int period) => period * periodMinutes;

  /// The start of [period] as an instant (what an age is measured at,
  /// §16.4 "the registrations that at the start of that period have the
  /// minimum age").
  DateTime startOf(int period) => DateTime.fromMillisecondsSinceEpoch(
      startMinute(period) * Duration.millisecondsPerMinute,
      isUtc: true);

  /// §16.5 "Feed-in" (2): "A device deposits at most one registration or
  /// renewal of its own per selection period …; a further one waits for the
  /// first edge of §16.0 in a later period." Asked at an edge with the
  /// period of the device's last own registration ([lastFedPeriod], `null`
  /// if it never sent one) and the edge's minute — for every identity of the
  /// device alike, so that two identities of one device never register in
  /// the same period (Q-9 problem (2): same witness, same minute, publicly
  /// linkable).
  bool mayFeedOwnRegistration(
          {required int? lastFedPeriod, required int nowMinute}) =>
      lastFedPeriod == null || periodOf(nowMinute) > lastFedPeriod;
}
