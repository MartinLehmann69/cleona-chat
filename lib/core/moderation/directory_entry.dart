/// The directory entry of a public channel (v4_2 §16.3 "Directory", §16.0,
/// §16.2.5, §16.5; S443 building block B3; owner decisions S442 E-7 "7a 8a
/// 9a" (N-9 a), E-18 O-18 a, E-24 Q-4 b, E-25 Q-6 a / Q-7 a).
///
/// ── WHAT IT IS ────────────────────────────────────────────────────────────
///
/// One object of the moderation channel per public channel, kind
/// [ModerationKind.directoryEntry]. It carries the channel key
/// `CreatorPubKey` (an Ed25519 key the owner draws for this one channel,
/// O-18 a), a counter that starts at 0, the owner's publisher pseudonym, the
/// publisher pseudonyms of the admins, name, language, rating, description
/// and the reading material of the channel on the shared key (§16.2.5).
/// `channelId = SHA-256(CreatorPubKey)` (N-9 a: only channels created from
/// this version on have one; an older channel keeps its random identifier
/// and has no entry).
///
/// NO BADGE STATE, NO TOMBSTONE REFERENCE (owner S444 E-13 F-31 a): the
/// entry is signed by the owner, and a field the owner signs is a field the
/// owner sets. Badge stage and deletion follow only from verdicts
/// (`consequences.dart`, `ConsequenceView.badgeOfAt` / `tombstonedAt`), which
/// `DirectoryService` takes as functions. Version 1 carried both fields; it
/// is refused, never read under the new meaning.
///
/// Two signatures (§16.3): the owner's publisher pseudonym signs the content
/// ("signed under the owner's publisher registration"), and the channel key
/// signs the whole entry including the owner's pseudonym and the owner's
/// signature. A holder takes an entry only if both hold
/// ([checkDirectoryEntryBody], the check of the moderation store). A holder
/// that holds the registrations of the channel's language also refuses an
/// entry whose owner's publisher registration there was not effective at
/// the entry's age, and does not hold (not held, §16.0) one whose owner's
/// registration it does not hold — it fetches it again once that
/// registration arrives ([directoryEntryCheck] with a registry view; owner
/// S444 E-13 F-30 a, gap 30a F-5).
///
/// ── THE FORMAT (version 2) ────────────────────────────────────────────────
///
/// ```
/// version (1) = 2 | channel key (32) | counter (4, BE) | owner (32) |
/// admin count (1, 0..16) | admins (32 each, strictly ascending, none equal
/// to the owner) | language (2, a-z) | rating (1: 0 general, 1 NSFW) |
/// name length (1, 1..100) | name (UTF-8) |
/// description length (2, BE, 0..1000) | description (UTF-8) |
/// generation (4, BE) | generation identifier (8) | day (4, BE, UTC day) |
/// day key D_g(d) (32) | keeper key A_g (32) | generation public key (32) |
/// keeper count (1, 1..5) | keepers (length (1, 1..32) | packed address) |
/// owner signature (64) | channel signature (64)
///
/// owner signature:   Ed25519 of the owner pseudonym over
///                    "cleona-directory-owner-v1" ‖ bytes before it
/// channel signature: Ed25519 of the channel key over
///                    "cleona-directory-channel-v1" ‖ bytes before it
/// ```
///
/// The encoding is canonical: one set of fields has exactly one byte string
/// (admins sorted and unique, UTF-8 checked by re-encoding, no surrounding
/// white space in the name, unknown values refused, Ed25519 deterministic).
/// The entry asserts no date: its age, and the age of its name, come from
/// attestations (§16.0, building block B11).
///
/// Version 1 (S443 B3) was never in a published version: 4.2.8 (`bfedf270`)
/// and 4.2.9 (`ea993eeb2`) have no directory entry and hold only the
/// moderation channels 1 and 2 (`SystemObjectStore.channels`), so they never
/// hold or read an entry of channel 3.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart';
import 'package:cleona/core/moderation/registration.dart';
import 'package:cleona/core/moderation/role_pseudonym.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex;
import 'package:mycelium/durable_attestation.dart'
    show
        DurableAttestation,
        attestationEnvelope,
        attestationEnvelopeRead,
        attestationsKept,
        attestedMinute;

/// Result of checking a directory entry.
enum DirectoryEntryCheck {
  valid,

  /// Not a canonical version-2 encoding.
  malformed,

  /// Channel key, owner or an admin is no valid Ed25519 point of the main
  /// subgroup (the check of `registration.dart`, §16.5 "Key validity").
  invalidPoint,

  /// The owner's publisher pseudonym did not sign this content.
  badOwnerSignature,

  /// The channel key did not sign this entry.
  badChannelSignature,

  /// The holder holds the registrations of the channel's language, and
  /// the owner's publisher registration among them was not effective at the
  /// entry's age (§16.3 "Channel creation requires a publisher registration
  /// ≥ 7 days old"; owner S444 E-13 F-30 a, gap 30a F-5) — rejected.
  ownerNotRegistered,

  /// The holder holds the registrations of the channel's language but not
  /// the owner's publisher registration in it (or that one has no age yet):
  /// NOT HELD, not rejected (owner S444 E-13, gap 30a F-5, §16.0 "Not
  /// held") — fetched again once the registration arrives.
  ownerNotHeld,
}

/// Where the owner's publisher registration stands for one entry.
enum DirectoryOwnerStanding {
  /// Effective at the entry's age (or, before the entry has an attested
  /// age, old enough now).
  effective,

  /// Held, but not effective at the entry's age: too young, or lapsed.
  notEffective,

  /// Not held among the registrations of the channel's language, or
  /// without an age yet.
  notHeld,
}

/// What a holder that holds the registrations of one language knows of a
/// publisher pseudonym: the registration it holds of it and that
/// registration's state (§16.5, `RegistrationStatus.attested`) at
/// [atMinute] — the minute the directory entry's age counts from (§16.0,
/// owner S444 E-13, gap 30a F-5: "wirksam zum Alter des Eintrags") — or,
/// with `null` (the entry has no attested age yet), at the asking event;
/// `null` when it holds none or the registration has no age yet.
typedef DirectoryOwnerLookup = ({
  Registration registration,
  RegistrationStatus status,
})?
    Function(Uint8List publisherPseudonym, int? atMinute);

/// The registry view of a holder (owner S444 E-13 F-30 a): for a language,
/// the lookup over the registrations it holds of that language, or `null`
/// when it does not hold that language's registrations — then the entry is
/// taken on its signatures alone, as a holder without the candidate set
/// skips the tolerance check of a case (`case_assembly.dart` `caseCheck`).
typedef DirectoryRegistryView = DirectoryOwnerLookup? Function(String language);

/// The content rating of a channel (§16.3 "rating", §16.4 "Content-Rating").
enum DirectoryRating {
  general(0),

  /// Not safe for minors: hidden in search for identities without an
  /// activated over-18 self-declaration (§16.3, §16.8).
  nsfw(1);

  final int code;
  const DirectoryRating(this.code);

  static DirectoryRating? of(int code) => switch (code) {
        0 => general,
        1 => nsfw,
        _ => null,
      };
}

/// The reading material of a public channel on the shared key (§16.2.5 "The
/// key chain", §16.3): what a reader needs to collect and to check posts.
class DirectoryReadingMaterial {
  /// Generation number `g`.
  final int generation;

  /// The 8-byte generation identifier — it enters the author certificates
  /// (`ChannelKeyChain.certificateHolds`), so a reader needs it to check them.
  final Uint8List generationId;

  /// UTC day `d` (days since 1970-01-01) of [dayKey].
  final int day;

  /// `D_g(d)`; a reader derives later days forward.
  final Uint8List dayKey;

  /// `A_g`, from which the collect key of a day is derived.
  final Uint8List keeperKey;

  /// The generation public key; author certificates are checked against it.
  final Uint8List generationPk;

  /// The keeper list in order, packed addresses as the shared-key code packs
  /// them (`kind | address | port`), 1..5.
  final List<Uint8List> keepers;

  DirectoryReadingMaterial({
    required this.generation,
    required Uint8List generationId,
    required this.day,
    required Uint8List dayKey,
    required Uint8List keeperKey,
    required Uint8List generationPk,
    required List<Uint8List> keepers,
  })  : generationId = Uint8List.fromList(generationId),
        dayKey = Uint8List.fromList(dayKey),
        keeperKey = Uint8List.fromList(keeperKey),
        generationPk = Uint8List.fromList(generationPk),
        keepers = List.unmodifiable([for (final k in keepers) Uint8List.fromList(k)]);
}

/// The Ed25519 key a channel owner draws for one public channel (O-18 a).
/// Every device of the owner holds it; a new owner receives it with the
/// channel (§16.3). Keeping it is the caller's (not built here).
class DirectoryChannelKey {
  final Uint8List publicKey;
  final Uint8List _secretKey;

  DirectoryChannelKey._(this.publicKey, this._secretKey);

  factory DirectoryChannelKey.generate() {
    final kp = SodiumFFI().generateEd25519KeyPair();
    return DirectoryChannelKey._(kp.publicKey, kp.secretKey);
  }

  /// From the 64-byte libsodium secret key (seed ‖ public key).
  factory DirectoryChannelKey.fromSecretKey(Uint8List secretKey) {
    if (secretKey.length != 64) throw ArgumentError('secret key must be 64 B');
    final sk = Uint8List.fromList(secretKey);
    return DirectoryChannelKey._(Uint8List.sublistView(sk, 32), sk);
  }

  Uint8List get secretKey => Uint8List.fromList(_secretKey);

  /// `channelId = Hash(CreatorPubKey)` (§16.3, N-9 a).
  Uint8List get channelId => directoryChannelIdOf(publicKey);

  Uint8List sign(Uint8List message) => SodiumFFI().signEd25519(message, _secretKey);
}

/// `channelId = SHA-256(CreatorPubKey)`, 32 B like the random identifiers of
/// channels created before.
Uint8List directoryChannelIdOf(Uint8List channelKey) => SodiumFFI().sha256(channelKey);

/// Name and description of [e] as one comparable key — what §16.4 "Bad-badge
/// probation" compares.
String entryTextKey(DirectoryEntry e) => bytesToHex(SodiumFFI().sha256(
    Uint8List.fromList(
        [...utf8.encode(e.name), 0, ...utf8.encode(e.description)])));

class DirectoryEntry {
  /// Version 2: without badge state and tombstone reference (F-31 a). The
  /// signature labels stay — the version byte is inside both signatures.
  static const int kVersion = 2;
  static const String kOwnerLabel = 'cleona-directory-owner-v1';
  static const String kChannelLabel = 'cleona-directory-channel-v1';

  static const int kMaxAdmins = 16;
  static const int kMaxNameBytes = 100;
  static const int kMaxDescriptionBytes = 1000;
  static const int kMaxKeepers = 5;
  static const int kMaxKeeperBytes = 32;
  static const int kMaxCounter = 0xFFFFFFFF;
  static const int _kSig = 64;

  /// The exact bytes as carried — the body of the moderation frame.
  final Uint8List bytes;
  final Uint8List channelKey;
  final int counter;
  final Uint8List owner;
  final List<Uint8List> admins;
  final String language;
  final DirectoryRating rating;
  final String name;
  final String description;
  final DirectoryReadingMaterial reading;
  final Uint8List ownerSignature;
  final Uint8List channelSignature;

  DirectoryEntry._(
    this.bytes,
    this.channelKey,
    this.counter,
    this.owner,
    this.admins,
    this.language,
    this.rating,
    this.name,
    this.description,
    this.reading,
    this.ownerSignature,
    this.channelSignature,
  );

  /// Builds and signs an entry. [admins] are sorted and made unique; the
  /// owner is no admin of its own entry. A renewal takes the previous
  /// [counter] + 1 (§16.3 "renews it, with a higher counter").
  factory DirectoryEntry.create({
    required DirectoryChannelKey channelKey,
    required RolePseudonym owner,
    required int counter,
    List<Uint8List> admins = const [],
    required String language,
    required DirectoryRating rating,
    required String name,
    String description = '',
    required DirectoryReadingMaterial reading,
  }) {
    if (counter < 0 || counter > kMaxCounter) {
      throw ArgumentError.value(counter, 'counter', 'out of range');
    }
    final ownerHex = bytesToHex(owner.publicKey);
    final byHex = <String, Uint8List>{
      for (final a in admins)
        if (bytesToHex(a) != ownerHex) bytesToHex(a): a,
    };
    final adminHexes = byHex.keys.toList()..sort();
    final b = BytesBuilder(copy: false)
      ..addByte(kVersion)
      ..add(channelKey.publicKey)
      ..add(_u32(counter))
      ..add(owner.publicKey)
      ..addByte(adminHexes.length);
    for (final h in adminHexes) {
      b.add(byHex[h]!);
    }
    final nameBytes = utf8.encode(name);
    final descBytes = utf8.encode(description);
    // Fields that would not survive the byte layout are refused here rather
    // than truncated into another, still parseable entry.
    if (nameBytes.length > kMaxNameBytes ||
        descBytes.length > kMaxDescriptionBytes ||
        adminHexes.length > kMaxAdmins ||
        reading.generation < 0 ||
        reading.generation > kMaxCounter ||
        reading.day < 0 ||
        reading.day > kMaxCounter ||
        reading.generationId.length != 8 ||
        reading.dayKey.length != 32 ||
        reading.keeperKey.length != 32 ||
        reading.generationPk.length != 32 ||
        reading.keepers.length > kMaxKeepers ||
        reading.keepers.any((k) => k.isEmpty || k.length > kMaxKeeperBytes) ||
        admins.any((a) => a.length != 32)) {
      throw ArgumentError('fields out of the directory entry layout');
    }
    b
      ..add(utf8.encode(language.toLowerCase()))
      ..addByte(rating.code)
      ..addByte(nameBytes.length)
      ..add(nameBytes)
      ..addByte(descBytes.length >> 8)
      ..addByte(descBytes.length & 0xFF)
      ..add(descBytes)
      ..add(_u32(reading.generation))
      ..add(reading.generationId)
      ..add(_u32(reading.day))
      ..add(reading.dayKey)
      ..add(reading.keeperKey)
      ..add(reading.generationPk)
      ..addByte(reading.keepers.length);
    for (final k in reading.keepers) {
      b
        ..addByte(k.length)
        ..add(k);
    }
    final content = b.toBytes();
    final ownerSig = owner.sign(_labelled(kOwnerLabel, content));
    final signed = Uint8List(content.length + _kSig)
      ..setRange(0, content.length, content)
      ..setRange(content.length, content.length + _kSig, ownerSig);
    final channelSig = channelKey.sign(_labelled(kChannelLabel, signed));
    final all = Uint8List(signed.length + _kSig)
      ..setRange(0, signed.length, signed)
      ..setRange(signed.length, signed.length + _kSig, channelSig);
    final parsed = parse(all);
    if (parsed == null) {
      throw ArgumentError('fields do not form a canonical directory entry');
    }
    return parsed;
  }

  /// Reads [bytes] structurally (no cryptography). `null` for anything that
  /// is not a canonical version-2 encoding — a version-1 entry (with badge
  /// state and tombstone reference) included.
  static DirectoryEntry? parse(Uint8List bytes) {
    final r = _Reader(Uint8List.fromList(bytes));
    try {
      if (r.u8() != kVersion) return null;
      final channelKey = r.take(32);
      final counter = r.u32();
      final owner = r.take(32);
      final ownerHex = bytesToHex(owner);
      final adminCount = r.u8();
      if (adminCount > kMaxAdmins) return null;
      final admins = <Uint8List>[];
      String? last;
      for (var i = 0; i < adminCount; i++) {
        final a = r.take(32);
        final h = bytesToHex(a);
        if (h == ownerHex || (last != null && last.compareTo(h) >= 0)) {
          return null;
        }
        last = h;
        admins.add(a);
      }
      final language = String.fromCharCodes(r.take(2));
      if (!_validLanguage(language)) return null;
      final rating = DirectoryRating.of(r.u8());
      if (rating == null) return null;
      final nameLen = r.u8();
      if (nameLen < 1 || nameLen > kMaxNameBytes) return null;
      final name = _utf8(r.take(nameLen));
      if (name == null || name.trim() != name || name.isEmpty) return null;
      final descLen = (r.u8() << 8) | r.u8();
      if (descLen > kMaxDescriptionBytes) return null;
      final description = _utf8(r.take(descLen));
      if (description == null) return null;
      final generation = r.u32();
      final generationId = r.take(8);
      final day = r.u32();
      final dayKey = r.take(32);
      final keeperKey = r.take(32);
      final generationPk = r.take(32);
      final keeperCount = r.u8();
      if (keeperCount < 1 || keeperCount > kMaxKeepers) return null;
      final keepers = <Uint8List>[];
      for (var i = 0; i < keeperCount; i++) {
        final len = r.u8();
        if (len < 1 || len > kMaxKeeperBytes) return null;
        keepers.add(r.take(len));
      }
      final ownerSig = r.take(_kSig);
      final channelSig = r.take(_kSig);
      if (!r.done) return null;
      return DirectoryEntry._(
        r.bytes,
        channelKey,
        counter,
        owner,
        List.unmodifiable(admins),
        language,
        rating,
        name,
        description,
        DirectoryReadingMaterial(
          generation: generation,
          generationId: generationId,
          day: day,
          dayKey: dayKey,
          keeperKey: keeperKey,
          generationPk: generationPk,
          keepers: keepers,
        ),
        ownerSig,
        channelSig,
      );
    } on RangeError {
      return null;
    }
  }

  /// Parses and verifies [bytes]; with [registry] (the lookup over the
  /// registrations the holder holds of the entry's language) also the
  /// owner's publisher registration ([ownerRegistered]).
  static DirectoryEntryCheck check(Uint8List bytes,
      {DirectoryOwnerLookup? registry, int? atMinute}) {
    final e = parse(bytes);
    if (e == null) return DirectoryEntryCheck.malformed;
    final c = e.verify();
    if (c != DirectoryEntryCheck.valid || registry == null) return c;
    return switch (e.ownerStanding(registry, atMinute: atMinute)) {
      DirectoryOwnerStanding.effective => DirectoryEntryCheck.valid,
      DirectoryOwnerStanding.notEffective =>
        DirectoryEntryCheck.ownerNotRegistered,
      DirectoryOwnerStanding.notHeld => DirectoryEntryCheck.ownerNotHeld,
    };
  }

  /// Where, among the registrations [registry] reaches (those of this
  /// entry's language), the owner's publisher registration stands: one of
  /// this pseudonym that names the channel language, ≥ 7 days old (beta:
  /// §16.4 "Beta network") and not lapsed (`RegistrationStatus.effective`;
  /// §16.3 "Channel creation requires a publisher registration ≥ 7 days
  /// old", §16.4 "Limit of enforcement" (3) "must be kept 7 days old") AT
  /// THE ENTRY'S AGE [atMinute] (owner S444 E-13, gap 30a F-5). A
  /// registration of another language is not in the view, whatever else the
  /// holder holds — so every holder of the language's registrations decides
  /// alike; one it does not hold makes the entry not held, not rejected.
  ///
  /// [atMinute] `null` — the entry has no attested age yet (on admission):
  /// the registration's state now, and only "too young now" decides against
  /// the entry (too young now is too young at any earlier age); a lapse is
  /// decided once the entry's age is known (`ModerationStore.setAgedCheck`).
  DirectoryOwnerStanding ownerStanding(DirectoryOwnerLookup registry,
      {int? atMinute}) {
    final found = registry(owner, atMinute);
    if (found == null ||
        bytesToHex(found.registration.pseudonym) != bytesToHex(owner) ||
        !found.registration.languages.contains(language)) {
      return DirectoryOwnerStanding.notHeld;
    }
    final s = found.status;
    final ok = atMinute == null ? s.age >= s.ages.minAge : s.effective;
    return ok
        ? DirectoryOwnerStanding.effective
        : DirectoryOwnerStanding.notEffective;
  }

  /// [ownerStanding] is [DirectoryOwnerStanding.effective].
  bool ownerRegistered(DirectoryOwnerLookup registry, {int? atMinute}) =>
      ownerStanding(registry, atMinute: atMinute) ==
      DirectoryOwnerStanding.effective;

  /// §16.3 "A holder takes an entry only if both signatures hold". The keys
  /// are checked as points first (§16.5 "Key validity"): libsodium's verify
  /// refuses small-order keys but not mixed-order ones, and an admin
  /// pseudonym later enters a jury's ring.
  DirectoryEntryCheck verify() {
    final sodium = SodiumFFI();
    for (final k in [channelKey, owner, ...admins]) {
      if (!sodium.ed25519IsValidPoint(k)) return DirectoryEntryCheck.invalidPoint;
    }
    final channelSigStart = bytes.length - _kSig;
    final ownerSigStart = channelSigStart - _kSig;
    final content = Uint8List.sublistView(bytes, 0, ownerSigStart);
    final signed = Uint8List.sublistView(bytes, 0, channelSigStart);
    try {
      if (!sodium.verifyEd25519(
          _labelled(kOwnerLabel, content), ownerSignature, owner)) {
        return DirectoryEntryCheck.badOwnerSignature;
      }
      if (!sodium.verifyEd25519(
          _labelled(kChannelLabel, signed), channelSignature, channelKey)) {
        return DirectoryEntryCheck.badChannelSignature;
      }
    } catch (_) {
      return DirectoryEntryCheck.malformed;
    }
    return DirectoryEntryCheck.valid;
  }

  /// `channelId = Hash(CreatorPubKey)` (§16.3).
  Uint8List get channelId => directoryChannelIdOf(channelKey);
  String get channelIdHex => bytesToHex(channelId);

  /// The name as names are compared (§16.3 "normalized to lowercase").
  String get normalizedName => normalizeDirectoryName(name);

  bool get nsfw => rating == DirectoryRating.nsfw;

  /// The object of the moderation channel that carries this entry.
  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.directoryEntry, bytes);

  static Uint8List _labelled(String label, Uint8List body) {
    final l = label.codeUnits;
    return Uint8List(l.length + body.length)
      ..setRange(0, l.length, l)
      ..setRange(l.length, l.length + body.length, body);
  }

  static Uint8List _u32(int v) =>
      Uint8List(4)..buffer.asByteData().setUint32(0, v, Endian.big);

  static bool _validLanguage(String l) =>
      l.length == 2 && l.codeUnits.every((c) => c >= 0x61 && c <= 0x7A);

  /// Strict UTF-8 that re-encodes to the same bytes, else `null`.
  static String? _utf8(Uint8List b) {
    try {
      final s = utf8.decode(b);
      final back = utf8.encode(s);
      if (back.length != b.length) return null;
      for (var i = 0; i < b.length; i++) {
        if (back[i] != b[i]) return null;
      }
      return s;
    } on FormatException {
      return null;
    }
  }
}

/// The directory entry a case carries (§16.4 "channel metadata", §16.6):
/// the framed entry, both signatures holding, of [channelId] and in
/// [language] (§16.3 "exactly one language"). `null`: holds. Reads the
/// carried bytes alone — no registry, no age, no held entry — so every
/// holder decides alike and a refusal may be final (§16.0 "Rejected
/// identifiers").
String? carriedDirectoryEntryRefusal(Uint8List carried,
    {required Uint8List channelId, required String language}) {
  final o = ModerationObject.parse(carried);
  final e = o == null || o.kind != ModerationKind.directoryEntry
      ? null
      : DirectoryEntry.parse(o.body);
  if (e == null || e.verify() != DirectoryEntryCheck.valid) {
    return 'no valid directory entry';
  }
  if (e.channelIdHex != bytesToHex(channelId)) {
    return 'directory entry of another channel';
  }
  if (e.language != language) return 'not the language of the channel';
  return null;
}

/// Name equality of the directory (§16.3 "Name equality is checked normalized
/// to lowercase"; §16.4 "the name comparison is done normalized to
/// lowercase").
String normalizeDirectoryName(String name) => name.toLowerCase();

/// Whether [origin] can be the first entry of [entry]'s name (§16.3 "Name
/// FCFS"): a valid entry of the same channel key, the same name (normalized)
/// and a counter not above the entry's.
bool isDirectoryNameOrigin(DirectoryEntry entry, DirectoryEntry origin) {
  if (origin.verify() != DirectoryEntryCheck.valid) return false;
  if (origin.channelIdHex != entry.channelIdHex) return false;
  if (origin.normalizedName != entry.normalizedName) return false;
  return origin.counter <= entry.counter;
}

/// The first entry of a name that a renewed entry carries (§16.3 "Name
/// FCFS": "a renewed entry carries that entry whole with its attestations,
/// outside its signed part — a renewal that changes the name carries none,
/// and the name's age begins with it"). S444 K2b.
///
/// As the appendix of the renewed entry (`mycelium/lib/durable_appendix.dart`)
/// it is an attestation envelope without an appendix of its own —
/// `count (1) | count (1) | attestations (132 B each) | framed first entry`
/// ([attestationEnvelope]), the layout of `CarriedFirstGeneration`
/// (`registration.dart`). Of the attestations only those of the framed
/// first entry that verify are kept ([attestationsKept]).
class CarriedNameOrigin {
  /// The framed first entry (kind [ModerationKind.directoryEntry]).
  final ModerationObject frame;
  final DirectoryEntry entry;
  final List<DurableAttestation> attestations;

  CarriedNameOrigin._(this.frame, this.entry, this.attestations);

  /// [frame] as the first entry of [renewed]'s name, with those of
  /// [attestations] that are its own: `null` unless it is an earlier entry
  /// (a lower counter) of the same channel under the same name whose two
  /// signatures hold ([isDirectoryNameOrigin]).
  static CarriedNameOrigin? of(DirectoryEntry renewed, Uint8List frame,
      Iterable<DurableAttestation> attestations) {
    final o = ModerationObject.parse(frame);
    if (o == null || o.kind != ModerationKind.directoryEntry) return null;
    final origin = DirectoryEntry.parse(o.body);
    if (origin == null ||
        origin.counter >= renewed.counter ||
        !isDirectoryNameOrigin(renewed, origin)) {
      return null;
    }
    final sha = SodiumFFI().sha256(o.bytes);
    final own = [
      for (final a in attestations)
        if (a.root == null && a.isFor(sha) && a.verify()) a,
    ];
    return CarriedNameOrigin._(
        o, origin, List.unmodifiable(attestationsKept(own)));
  }

  /// The first entry an [appendix] of [renewed] carries, or `null`.
  static CarriedNameOrigin? read(DirectoryEntry renewed, Uint8List appendix) {
    final e = attestationEnvelopeRead(appendix);
    if (e == null || e.appendix != null) return null;
    return of(renewed, e.object, e.attestations);
  }

  /// The minute the name's age counts from, or `null` (fewer than two
  /// witness keys).
  int? get sinceMinute => attestedMinute(attestations);

  /// The appendix bytes ([read] reads them back).
  Uint8List get appendix => attestationEnvelope(attestations, frame.bytes);
}

/// The check of the kind [ModerationKind.directoryEntry] for the moderation
/// store (`ModerationStore.setCheck`) of a holder WITHOUT a registry view:
/// both signatures, and the channel's language as the object's language
/// (owner E-15 O-11 a: a phone holds the directory entries of its
/// languages).
ModerationCheckResult checkDirectoryEntryBody(Uint8List body) =>
    directoryEntryCheck()(body, null);

/// The check of the kind [ModerationKind.directoryEntry] with an optional
/// [registryView] (owner S444 E-13 F-30 a, gap 30a F-5), at the entry's age
/// `ageMinute` (`null`: none attested yet, [DirectoryEntry.ownerStanding]):
/// where the holder holds the registrations of the entry's language, an
/// entry whose owner's publisher registration was not effective at the
/// entry's age is refused, and one whose owner's registration it does not
/// hold is NOT HELD — it waits for that registration
/// ([ModerationCheckResult.awaiting] = the owner's publisher pseudonym,
/// `ModerationStore.releaseAwaiting`); where it does not hold them (no
/// view, or `null` for that language), the entry is taken on its
/// signatures alone.
ModerationAgedCheck directoryEntryCheck(
        {DirectoryRegistryView? registryView}) =>
    (Uint8List body, int? ageMinute) {
      final e = DirectoryEntry.parse(body);
      if (e == null) {
        return const ModerationCheckResult.refused('malformed directory entry');
      }
      var c = e.verify();
      if (c == DirectoryEntryCheck.valid) {
        final registry = registryView?.call(e.language);
        if (registry != null) {
          switch (e.ownerStanding(registry, atMinute: ageMinute)) {
            case DirectoryOwnerStanding.effective:
              break;
            case DirectoryOwnerStanding.notEffective:
              c = DirectoryEntryCheck.ownerNotRegistered;
            case DirectoryOwnerStanding.notHeld:
              return ModerationCheckResult.notHeld(
                  'directory entry: ${DirectoryEntryCheck.ownerNotHeld.name}',
                  languages: [e.language],
                  awaiting: e.owner);
          }
        }
      }
      if (c != DirectoryEntryCheck.valid) {
        return ModerationCheckResult.refused('directory entry: ${c.name}');
      }
      return ModerationCheckResult.valid(languages: [e.language]);
    };

/// Hooks the directory check into [store] as a check that depends on the
/// entry's age ([ModerationStore.setAgedCheck]), with the holder's
/// [registryView] if it has one. Its construction site calls this (not
/// wired, S443 E-2); so does the trigger that, when the owner's
/// registration arrives, calls `releaseAwaiting(ownerPseudonym)`.
void hookDirectoryCheck(ModerationStore store,
        {DirectoryRegistryView? registryView}) =>
    store.setAgedCheck(ModerationKind.directoryEntry,
        directoryEntryCheck(registryView: registryView));

class _Reader {
  final Uint8List bytes;
  int _o = 0;
  _Reader(this.bytes);

  int u8() {
    if (_o >= bytes.length) throw RangeError('end');
    return bytes[_o++];
  }

  int u32() => (take(4).buffer.asByteData().getUint32(0, Endian.big));

  Uint8List take(int n) {
    if (_o + n > bytes.length) throw RangeError('end');
    final out = Uint8List.fromList(Uint8List.sublistView(bytes, _o, _o + n));
    _o += n;
    return out;
  }

  bool get done => _o == bytes.length;
}
