// The CONTENT of the recovery bundle (§13.3.2, "Content — Minimal Bundle
// (normative)").
//
// ── WHY AN OWN, SMALL ENCODING AND NO PROTOBUF ────────────
//
// The bundle has EXACTLY ONE reader: the same user, later, after a
// total loss. It does not travel to a peer, it knows no
// forward/backward compatibility between two parties, and §13.0
// weighs every byte hard: "an extra kilobyte in the recovery bundle
// weighs heavily, because every user pays it on every renewal."
//
// Protobuf would have three prices, all three of which would be uncovered here: a
// new `.proto` file including regeneration in the tree, field number overhead per
// entry (noticeable at ~196 B per contact), and a second place where
// the cut of the bundle is written. This encoding is instead
// length-prefixed, versioned and described in ONE place.
//
// ── THE CONTENT ON 4.2 (format 4; B-1, owner approval S398, E4) ────────
//
// The bundle lies in the post box (§8.2, `mycelium/lib/mailbox_recovery_
// bundle.dart`). What a device after a total loss needs from it:
//
//   * the own current keys and the rotation chain — after an Emergency Key
//     Rotation the words alone give only the founding keys (§4.5.4, D-33);
//   * per contact: UserID, founding Ed25519 pk (`K_AB`, §4.3), `s_AB` (the
//     pair random of D-5 — without it neither `K_AB` nor a code, §8.1), its
//     fixed neighbours (step 3 at once, §8.1), name, level, the two marks;
//   * the own fixed neighbours — where the own post still lies (§8.2);
//   * the time of the deposit — of several copies the newest wins;
//   * `g_inv`/highwater (§15.3.3) and the group rosters;
//   * since format 6 (D-150): per group and channel the state it is set up
//     again with, and the co-members who are not contacts (§13.2.1).
//
// ── THE LAYOUT OF FORMAT 6 (behind the contacts) ──────────────────────
//
//   groups: u16 count | per entry: id blob | name str | kind u8 (0 group,
//           1 channel) | owner blob (32 B) | created u64 ms
//           | epoch u64 (group and channel; S445 E-23 for a channel)
//           | channel: own role u8 | flags u8 (1 public, 2 adult)
//                      | language str | category str
//                      | channel key blob (32-B seed of `CreatorPubKey` of an
//                        own public channel, else empty; E-23/E-24)
//           | members: u16 count | per member: UserID blob | role u8
//   co-members: u16 count | per co-member: UserID blob | founding Ed25519
//           blob | seeds: u8 count | per seed: group id blob | s_AB blob
//           | fixed neighbours (as the contacts')
//
// A format-5 group entry is `id | name | kind | members`, and no co-member
// list follows.
//
// ── THE RENEWAL SECTION (format 6, behind the co-members; D-161) ──────────
//
//   only where the identity holds a renewal root or a pair holds a renewal
//   (§4.3 "Renewal of the pair secret", §13.3.2 rows "per contact and group
//   pair" and "renewal root"):
//   root number u8 | root 32 B (only with number > 0)
//   | u16 count | per pair: index u16 (into the contacts, then the
//     co-members) | flags u8 (0x01 own part follows, 0x02 peer part,
//     0x04 switch running, 0x08 previous own part follows)
//     | own number u8 (in effect; 0 none) | own part 32 B (flag 0x01: only
//     where it does not follow from the root) | peer number u8 + part 32 B
//     (flag 0x02) | previous own number u8 + part 32 B (flag 0x08)
//
// A bundle without it is byte for byte the format-6 bundle of before, and a
// format-5 bundle (4.2.8/4.2.9) has none: no pair of theirs renewed.
//
// ── THE PREKEY ROUND (format 7, behind the co-members; D-155) ─────────────
//
//   prekey round u64 — the round of the own one-time prekeys (§4.6, §13.3.2
//   row "prekey round"); the restored identity issues above it (§13.5.1).
//   Written always (0 before any round was raised), BEFORE the renewal
//   section, which stays the optional tail. Formats 5 and 6 carry none and
//   read as round 0 — the restored identity then issues above the current
//   time, which is above every round raised before (`prekey_round.dart`).
//
// NOT in it any more (format 3 → 4): the "Shared Key" and the contacts'
// `inbox_key` (§13.3.2 of v4.1) — mycelium has no mailbox line and no
// consumer for either; and the prekey issuance counter — it was 0 on every
// 4.2 device; since format 7 the prekey round stands in its place. The full address of a
// contact (~3.2 KB) is not in it either: it comes with the contact's first
// envelope that proves its UserID (E7-b).
//
// ── WHAT THIS FILE DOES NOT DO ────────────────────────────────────────
//
// It seals nothing (that is done by `sealBundle` in `recovery_keys.dart`), it
// reads no contact list (the service does that) and it restores
// nothing. It is an encoding and its inverse, nothing else.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/identity/rotation_chain.dart'
    show kRotationChainMaxLinks;

/// Identifier at the start of every bundle. It is the first check after
/// opening: a bundle whose AEAD carries but whose identifier does not
/// match is an error in the derivation and not a content problem.
const List<int> kBundleMagic = <int>[0x43, 0x52, 0x42, 0x00]; // "CRB\0"

/// Version of the bundle format.
///
/// 2 since S388 (`3f9d3b83`): every chain link carries `oldMlDsaPk`
/// (founding ML-DSA, v4.2 §4.1). A bundle of version 1 is discarded with
/// [BundleReadError.wrongVersion] — no conversion, there are
/// no legacy bundles.
///
/// 3 since S392: every chain link additionally carries `oldSignatureMlDsa`.
/// §4.5.4 lists the chain as a hybrid-signed proof; a chain that
/// only brings back the Ed25519 signature is no longer verifiable after recovery.
/// The same rule: version 2 is discarded.
///
/// 4 since S398 (B-1, E4): time of deposit, own fixed neighbours, per contact
/// `s_AB` and its fixed neighbours; the prekey counter is gone. Version 3 is
/// discarded — and reported by the caller (`wrongVersion`), never read.
///
/// 5 since S398 (B-4b, D-39): the end of an open enrolment window
/// (8 B, 0 = none) behind the deposit time — since S449 F-KC3 the
/// "lock-out link" ([RecoveryBundleContent.lockOutLink], §13.3.2).
/// Version 4 is discarded the same way.
///
/// 6 since S445 (D-150, owner E-14…E-20): per group its owner, creation time
/// and membership epoch; per channel its owner, creation time, own role,
/// public/private, adult flag, language and category (members only where
/// the device is owner or admin of a private channel); and the list of
/// co-members of groups and private channels who are not contacts (founding
/// Ed25519 key, the `s_AB` of each shared group or channel, fixed
/// neighbours). The writer writes 6 only (E-16 „2 b“); the reader takes 5
/// and 6 — a format-5 bundle reads as before (groups without the new
/// fields, no co-members). Every other version stays `wrongVersion`.
/// Extended before its release (S445 E-23/E-24, no format 7): every channel
/// also carries its membership epoch, and an own public channel the 32-B
/// seed of its channel key `CreatorPubKey` (§13.3.2 row "per channel").
///
/// 7 since S448 (D-155, U-0 P8): the round of the own one-time prekeys
/// (8 B, §13.3.2 row "prekey round") behind the co-members, before the
/// renewal section. The writer writes 7 only; the reader takes 5, 6 and 7
/// ([kBundleFormatsRead]) — a format-5 or format-6 bundle reads as before,
/// with round 0.
///
/// 8 since S449 (owner E-18/E-19, §13.3.2 row "locked-out devices"): the
/// devices locked out within the last year (per entry DeviceID 16 B and
/// day 4 B, a 2-B count first) behind the prekey round, before the renewal
/// section. The writer writes 8 only; the reader takes 5, 6, 7 and 8 — a
/// bundle of format 5 to 7 reads as before, with an empty list. 4.2.8/4.2.9
/// discard format 8 (`wrongVersion`, D-150).
const int kBundleFormatVersion = 8;

/// The oldest format the reader still takes (D-150: "the new version reads 5
/// and 6"). A device of 4.2.8/4.2.9 placed it.
const int kBundleFormatPrevious = 5;

/// Every format the reader takes (CLAUDE.md "Linien": the three versions
/// before this one stay readable). 6 is the format of the builds between
/// D-150 and D-155, 7 the format of the builds between D-155 and S449 E-19.
const Set<int> kBundleFormatsRead = {
  kBundleFormatPrevious,
  6,
  7,
  kBundleFormatVersion
};

/// Why [RecoveryBundleContent.read] delivers no bundle — named, so that
/// "not mine" and "mine, but unusable" do not collapse into one `null`.
enum BundleReadError {
  /// No bundle identifier at the start — the bytes are not a bundle.
  noBundle,

  /// Bundle identifier matches, the version is none of [kBundleFormatsRead].
  wrongVersion,

  /// Identifier and version match, the body does not fit (too short, remainder
  /// left over, unreadable text) — e.g. a chain link without `oldMlDsaPk`.
  broken,
}

/// The four verification levels from §15.7, as one byte.
///
/// The order is FROZEN — it is on the wire. The name-to-number
/// mapping lies here and not with the service, so that there is only one table.
const List<String> kVerificationLevels = <String>[
  'unverified',
  'seen',
  'verified',
  'trusted',
];

/// The three roles from §16 (Owner/Admin/Member), as one byte.
const List<String> kGroupRoles = <String>['owner', 'admin', 'member'];

/// The three roles of a channel (§16.2.2: owner, admin, subscriber), as one
/// byte — the same numbers as [kGroupRoles], the third named as a channel
/// names it.
const List<String> kChannelRoles = <String>['owner', 'admin', 'subscriber'];

/// A neighbour as the bundle carries it: 4 (IPv4) or 16 (IPv6) bytes and a
/// port — the fields of a card address (§15.2), without mycelium's type.
typedef BundleNeighbour = ({Uint8List ip, int port});

/// At most this many fixed neighbours per list (§5.2, D-26: three seats).
const int kBundleNeighboursAtMost = 3;

/// A renewal part with the number of its rotation (§4.3).
typedef BundlePart = ({int number, Uint8List value});

/// §13.3.2 row "locked-out devices" (format 8, S449 E-18/E-19): a device
/// locked out of the set (§14.4) — its DeviceID (16 B) and the UTC day of
/// the lock-out (days since 1970, 4 B).
typedef BundleLockedOut = ({Uint8List deviceId, int day});

/// How long an entry of [RecoveryBundleContent.lockedOutDevices] is kept
/// (§13.3.2: "each kept 1 year").
const int kBundleLockedOutDays = 365;

/// Length of a DeviceID in the list of locked-out devices.
const int kBundleDeviceIdBytes = 16;

/// The UTC day of [t] as the list of locked-out devices counts it.
int bundleDayOf(DateTime t) =>
    t.toUtc().millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;

/// What a pair holds of the renewal of its pair secret, as the bundle
/// carries it (§13.3.2 row "per contact and group pair", D-161): the number
/// of the own part in effect, the peer's part, and during a switch the
/// previous own part — the PART, not the pair secret it formed (the
/// recovering device forms that again, §4.3).
final class BundleRenewal {
  const BundleRenewal({
    this.ownNumber = 0,
    this.ownPart,
    this.peer,
    this.switching = false,
    this.previousOwn,
  });

  /// The number of the own part in effect; 0: none.
  final int ownNumber;

  /// The own part in effect where it does not follow from the bundle's root
  /// (a part a re-contact handed back, §13.5.5); else `null`.
  final Uint8List? ownPart;
  final BundlePart? peer;

  /// The peer has not shown the own part in effect yet (§4.3 "The switch").
  final bool switching;

  /// During a switch: the own part the peer still holds; `null`: none.
  final BundlePart? previousOwn;
}

/// A contact as the bundle carries it (§13.3.2).
final class BundleContact {
  const BundleContact({
    required this.userId,
    required this.foundingEd25519Pk,
    required this.displayName,
    required this.verificationLevel,
    required this.deleted,
    required this.blocked,
    this.pairRandom,
    this.neighbours = const [],
    this.renewal,
  });

  /// D-161: the renewal of its pair secret, or `null`.
  final BundleRenewal? renewal;

  /// The UserID (32 B). It is the identifier under which the service
  /// recreates the contact.
  final Uint8List userId;

  /// §13.3.2: "per contact: founding Ed25519 pubkey — `K_AB` derivation".
  /// Without it no `K_AB` can be formed (§4.3, §15.2).
  final Uint8List foundingEd25519Pk;

  final String displayName;

  /// One of [kVerificationLevels].
  final String verificationLevel;

  /// §13.3.2: "deletion marker / block state — prevents deleted contacts
  /// from resurrecting via recovery (§15.9)". TWO bits, not one: in the
  /// build these are two different states (`_deletedContacts` versus
  /// `status == 'blocked'`), and merging them into one would mean
  /// guessing on recovery.
  final bool deleted;
  final bool blocked;

  /// `s_AB` (32 B, D-5) — `null` for a contact without a pair (a tombstone,
  /// a contact whose first contact never completed).
  final Uint8List? pairRandom;

  /// The contact's fixed neighbours as it last named them (§9.2) — step 3
  /// at once after the recovery (§8.1). At most [kBundleNeighboursAtMost].
  final List<BundleNeighbour> neighbours;
}

/// A member of a group, as the bundle carries it.
final class BundleGroupMember {
  const BundleGroupMember({required this.userId, required this.role});

  final Uint8List userId;

  /// One of [kGroupRoles].
  final String role;
}

/// A group or a channel (§13.3.2, rows "per group" and "per channel").
///
/// Format 6 (D-150) carries the state the group or channel is set up again
/// with (§13.2.1 "as it stood"): owner, creation time, and for a group the
/// membership epoch, for a channel the own role and its settings. A format-5
/// bundle names none of it — [ownerUserId] is empty then, and the service
/// sets nothing up from such a record ([hasState]).
final class BundleGroup {
  BundleGroup({
    required this.groupId,
    required this.name,
    required this.channel,
    required this.members,
    Uint8List? ownerUserId,
    this.createdAtMs = 0,
    this.membershipEpoch = 0,
    this.ownRole = '',
    this.isPublic = false,
    this.isAdult = false,
    this.language = '',
    this.category = '',
    Uint8List? channelKeySeed,
  })  : ownerUserId = ownerUserId ?? _kNone,
        channelKeySeed = channelKeySeed ?? _kNone;

  /// Channel only (S445 E-23/E-24, §13.3.2 "for a public channel the device
  /// owns, the secret key of `CreatorPubKey`"): the 32-B Ed25519 seed of the
  /// channel key; empty for every other channel and for a group.
  final Uint8List channelKeySeed;

  static final Uint8List _kNone = Uint8List(0);

  final Uint8List groupId;
  final String name;

  /// `true` for a channel, `false` for a group. One bit instead of two
  /// lists — the way back is the same.
  final bool channel;

  /// Group: every member. Channel: only where the device is owner or admin of
  /// a private channel (§13.3.2), else empty.
  final List<BundleGroupMember> members;

  /// The owner's UserID (32 B); empty in a format-5 record.
  final Uint8List ownerUserId;

  /// Creation time, ms since 1970 (UTC).
  final int createdAtMs;

  /// The membership epoch (§16.2.2) — of a group, and since S445 E-23 of a
  /// channel too (§13.3.2 row "per channel").
  final int membershipEpoch;

  /// Channel only: the own role (one of [kChannelRoles]); empty for a group.
  final String ownRole;

  /// Channel only: public or private, the adult flag, language, category.
  final bool isPublic;
  final bool isAdult;
  final String language;
  final String category;

  /// Whether this record carries the state of format 6 — a format-5 record
  /// does not, and a group cannot be set up without owner, creation time and
  /// epoch (§13.3.2: "without owner, creation time and epoch it cannot be").
  bool get hasState => ownerUserId.length == 32;
}

/// A co-member of a group or private channel who is not a contact (§13.3.2,
/// format 6, D-150): what forms its group pair again (§4.3).
final class BundleCoMember {
  const BundleCoMember({
    required this.userId,
    required this.foundingEd25519Pk,
    required this.pairRandoms,
    this.neighbours = const [],
    this.renewal,
  });

  /// D-161: the renewal of its group pair, or `null` (the parts belong to the
  /// pair, whichever group's `s_AB` it sends under, §4.3).
  final BundleRenewal? renewal;

  final Uint8List userId;

  /// Its founding Ed25519 key — `K_AB` hangs on it (§4.3).
  final Uint8List foundingEd25519Pk;

  /// Per shared group or channel the `s_AB` its inviter drew (§4.3,
  /// `memory_group_pair.dart`), sorted by group identifier.
  final List<({Uint8List groupId, Uint8List pairRandom})> pairRandoms;

  /// Its fixed neighbours as the pair last knew them (§9.2). At most
  /// [kBundleNeighboursAtMost].
  final List<BundleNeighbour> neighbours;
}

/// A link of the rotation chain (§13.3.2: "+ continuity chain … the chain
/// evidences founding -> current key").
final class BundleRotationLink {
  const BundleRotationLink({
    required this.oldEd25519Pk,
    required this.oldMlDsaPk,
    required this.newEd25519Pk,
    required this.newMlDsaPk,
    required this.oldSignatureEd25519,
    required this.oldSignatureMlDsa,
  });

  final Uint8List oldEd25519Pk;

  /// ML-DSA-65 before the rotation — carries in the first link the
  /// founding ML-DSA, without which the UserID (v4.2 §4.1) could not be
  /// recomputed after recovery (S388).
  final Uint8List oldMlDsaPk;
  final Uint8List newEd25519Pk;
  final Uint8List newMlDsaPk;
  final Uint8List oldSignatureEd25519;

  /// The ML-DSA-65 signature of the old pair over the same bytes (S392).
  /// §4.5.4 demands the chain hybrid-signed; if only the classic
  /// signature travelled in the bundle, the recovered chain would no longer be a
  /// hybrid proof and the author would not get back into the system channels
  /// (§16.7).
  final Uint8List oldSignatureMlDsa;
}

/// The recovery bundle of an identity, unsealed.
final class RecoveryBundleContent {
  const RecoveryBundleContent({
    required this.identityIndex,
    required this.displayName,
    required this.active,
    required this.ed25519SecretKey,
    required this.mlDsaSecretKey,
    required this.x25519SecretKey,
    required this.mlKemSecretKey,
    required this.rotationChain,
    required this.inviteGeneration,
    required this.inviteHighwater,
    required this.depositedAtMs,
    required this.contacts,
    required this.groups,
    this.ownNeighbours = const [],
    this.lockOutLink = 0,
    this.coMembers = const [],
    this.formatRead = kBundleFormatVersion,
    this.renewalRoot,
    this.renewalRootNumber = 0,
    this.prekeyRound = 0,
    this.lockedOutDevices = const [],
  });

  /// §13.3.2 row "locked-out devices" (format 8, S449 E-18/E-19): every
  /// device locked out of the set (§14.4) within the last year. A device
  /// that finds its own DeviceID here was locked out and deletes, however
  /// long it was off and whatever other own devices it holds (§13.3.4).
  /// Empty in a bundle of format 5 to 7.
  final List<BundleLockedOut> lockedOutDevices;

  /// §13.3.2 row "prekey round (current state)" (format 7, D-155): the
  /// round of the own one-time prekeys; the restored identity issues its
  /// batches above it (§4.6, §13.5.1). 0 in a format-5 or format-6 bundle.
  final int prekeyRound;

  /// §13.3.2 (format 6, D-150): the co-members of groups and private
  /// channels who are not contacts. Empty in a format-5 bundle.
  final List<BundleCoMember> coMembers;

  /// §13.3.2 row "renewal root with the number of its rotation" (D-161):
  /// every own part follows from it (§4.3); `null` before any renewal.
  final Uint8List? renewalRoot;
  final int renewalRootNumber;

  /// The format the bytes were read in ([read]); [kBundleFormatVersion] for
  /// a bundle built here. [encode] always writes [kBundleFormatVersion].
  final int formatRead;

  /// §13.3.2 row "lock-out link" (S449 F-KC3, owner E-17): the number of the
  /// rotation-chain link from which the keys come from a device outside the
  /// previous set (a lock-out from the waiting device, §13.6); 0 when there
  /// is none. A previous device whose own keys lie before it was locked out
  /// and deletes, however long it was off (§13.3.4). The 8 bytes formerly
  /// held the end of an enrolment window (D-39, lifted by S449 E-10); a
  /// value no chain can reach (above [kRotationChainMaxLinks]) reads as 0.
  final int lockOutLink;

  /// §13.3.2: „own `identity_index`, name + `active` flag".
  final int identityIndex;
  final String displayName;
  final bool active;

  /// §13.3.2: "current identity sig SKs (Ed25519 + ML-DSA-65)".
  ///
  /// WHY THEY TRAVEL ALONG AT ALL, although §13.1.1 says the 24 words
  /// yield "**all** key pairs deterministically": because after a
  /// ROTATION they are no longer the derived ones (§4.5.4, D-33). Without
  /// these lines the recovered identity is that of day 1, not that of
  /// today — and every peer that has seen the rotation would
  /// no longer recognise it.
  final Uint8List ed25519SecretKey;
  final Uint8List mlDsaSecretKey;

  /// §13.3.2: „current User-KEM-SK (X25519 + ML-KEM-768)".
  final Uint8List x25519SecretKey;
  final Uint8List mlKemSecretKey;

  final List<BundleRotationLink> rotationChain;

  /// §13.3.2: „`g_inv`, `Highwater` of the invite line — closes K-7".
  final int inviteGeneration;
  final int inviteHighwater;

  /// When this bundle was laid (ms since 1970, UTC) — of several copies a
  /// search brings, the newest wins (E4).
  final int depositedAtMs;

  /// The own fixed neighbours at the deposit (§5.2) — where the post still
  /// lies that contacts left for this identity (§8.2).
  final List<BundleNeighbour> ownNeighbours;

  final List<BundleContact> contacts;
  final List<BundleGroup> groups;

  /// Encodes the bundle. Deterministic: the same inputs yield
  /// the same bytes.
  Uint8List encode() {
    final w = _Writer();
    w.raw(kBundleMagic);
    w.u8(kBundleFormatVersion);
    w.u32(identityIndex);
    w.str(displayName);
    w.u8(active ? 1 : 0);
    w.blob(ed25519SecretKey);
    w.blob(mlDsaSecretKey);
    w.blob(x25519SecretKey);
    w.blob(mlKemSecretKey);
    w.u16(rotationChain.length);
    for (final l in rotationChain) {
      w.blob(l.oldEd25519Pk);
      w.blob(l.oldMlDsaPk);
      w.blob(l.newEd25519Pk);
      w.blob(l.newMlDsaPk);
      w.blob(l.oldSignatureEd25519);
      w.blob(l.oldSignatureMlDsa);
    }
    w.u32(inviteGeneration);
    // Highwater is -1 as long as no invitation has ever been issued
    // (`invite_ledger.dart`). Transmitted as unsigned 32 bits and
    // converted back on reading — an own sign byte would be one
    // byte for a single value.
    w.u32(inviteHighwater + 1);
    w.u64(depositedAtMs);
    // §13.3.2 "lock-out link" (S449 F-KC3); 0 = none.
    w.u64(lockOutLink);
    w.neighbours(ownNeighbours);
    w.u16(contacts.length);
    for (final c in contacts) {
      w.blob(c.userId);
      w.blob(c.foundingEd25519Pk);
      w.str(c.displayName);
      final step = kVerificationLevels.indexOf(c.verificationLevel);
      // An unknown level becomes `unverified`, not a throw:
      // a bundle that fails on a single odd contact
      // would be worse than one that classifies it cautiously.
      w.u8(step < 0 ? 0 : step);
      w.u8((c.deleted ? 1 : 0) | (c.blocked ? 2 : 0));
      w.blob(c.pairRandom ?? Uint8List(0));
      w.neighbours(c.neighbours);
    }
    w.u16(groups.length);
    for (final g in groups) {
      w.blob(g.groupId);
      w.str(g.name);
      w.u8(g.channel ? 1 : 0);
      // Format 6 (D-150): the state the group or channel is set up with.
      w.blob(g.ownerUserId);
      w.u64(g.createdAtMs < 0 ? 0 : g.createdAtMs);
      final roles = g.channel ? kChannelRoles : kGroupRoles;
      // The epoch for a group and, since S445 E-23, for a channel.
      w.u64(g.membershipEpoch < 0 ? 0 : g.membershipEpoch);
      if (g.channel) {
        final own = kChannelRoles.indexOf(g.ownRole);
        w.u8(own < 0 ? 2 : own);
        w.u8((g.isPublic ? 1 : 0) | (g.isAdult ? 2 : 0));
        w.str(g.language);
        w.str(g.category);
        // E-23/E-24: the seed of an own public channel's key, else empty.
        w.blob(g.channelKeySeed.length == 32 ? g.channelKeySeed : Uint8List(0));
      }
      w.u16(g.members.length);
      for (final m in g.members) {
        w.blob(m.userId);
        final role = roles.indexOf(m.role);
        w.u8(role < 0 ? 2 : role);
      }
    }
    // Format 6 (D-150): the co-members who are not contacts.
    w.u16(coMembers.length);
    for (final c in coMembers) {
      w.blob(c.userId);
      w.blob(c.foundingEd25519Pk);
      final seeds = [...c.pairRandoms]
        ..sort((a, b) => _order(a.groupId, b.groupId));
      final n = seeds.length > 255 ? 255 : seeds.length;
      w.u8(n);
      for (final s in seeds.take(n)) {
        w.blob(s.groupId);
        w.blob(s.pairRandom);
      }
      w.neighbours(c.neighbours);
    }
    // Format 7 (D-155): the prekey round, before the optional renewal tail.
    w.u64(prekeyRound < 0 ? 0 : prekeyRound);
    // Format 8 (S449 E-18/E-19): the locked-out devices, before the
    // optional renewal tail.
    final locked = [
      for (final e in lockedOutDevices)
        if (e.deviceId.length == kBundleDeviceIdBytes) e
    ];
    final n = locked.length > 0xFFFF ? 0xFFFF : locked.length;
    w.u16(n);
    for (final e in locked.take(n)) {
      w.raw(e.deviceId);
      w.u32(e.day < 0 ? 0 : e.day);
    }
    _renewalWrite(w);
    return w.take();
  }

  /// The renewal section (D-161, layout in the file header) — written only
  /// where there is a root or a pair renewal.
  void _renewalWrite(_Writer w) {
    final pairs = [
      for (final c in contacts) c.renewal,
      for (final c in coMembers) c.renewal,
    ];
    final root = renewalRoot;
    if (root == null && pairs.every((r) => r == null)) return;
    w.u8(root == null ? 0 : renewalRootNumber);
    if (root != null) w.raw(root);
    w.u16(pairs.whereType<BundleRenewal>().length);
    for (var i = 0; i < pairs.length; i++) {
      final r = pairs[i];
      if (r == null) continue;
      final own = r.ownPart, peer = r.peer, prev = r.previousOwn;
      w.u16(i);
      w.u8((own != null ? 1 : 0) |
          (peer != null ? 2 : 0) |
          (r.switching ? 4 : 0) |
          (prev != null ? 8 : 0));
      w.u8(r.ownNumber);
      if (own != null) w.raw(own);
      for (final p in [peer, prev]) {
        if (p == null) continue;
        w.u8(p.number);
        w.raw(p.value);
      }
    }
  }

  /// Reads the renewal section into ([root], [number], per index).
  static (Uint8List?, int, Map<int, BundleRenewal>) _renewalRead(_Reader r) {
    final number = r.u8();
    final root = number == 0 ? null : r.raw(32);
    final out = <int, BundleRenewal>{};
    for (var n = r.u16(); n > 0; n--) {
      final index = r.u16();
      final flags = r.u8();
      if (flags > 15) throw StateError('renewal flags $flags');
      final own = r.u8();
      BundlePart? part() => (number: r.u8(), value: r.raw(32));
      final ownPart = flags & 1 != 0 ? r.raw(32) : null;
      final peer = flags & 2 != 0 ? part() : null;
      final prev = flags & 8 != 0 ? part() : null;
      out[index] = BundleRenewal(
          ownNumber: own,
          ownPart: ownPart,
          peer: peer,
          switching: flags & 4 != 0,
          previousOwn: prev);
    }
    return (root, number, out);
  }

  /// Byte order of two identifiers — the co-member seeds are written sorted,
  /// so that the same inputs yield the same bytes.
  static int _order(Uint8List a, Uint8List b) {
    for (var i = 0; i < a.length && i < b.length; i++) {
      if (a[i] != b[i]) return a[i] - b[i];
    }
    return a.length - b.length;
  }

  /// Reads a bundle. Returns `null` if the bytes are not one —
  /// the reason is delivered by [read].
  static RecoveryBundleContent? decode(Uint8List bytes) => read(bytes).content;

  /// Reads a bundle: either `content` or a named `error`.
  ///
  /// NO THROW (§13.2.3): a recovery that crashes on a
  /// malformed bundle is worse than one that
  /// keeps searching. The caller distinguishes "nothing found" from
  /// "found, but unusable" — since S388 (K-4) with the reason from
  /// [BundleReadError] instead of from a bare `null`.
  static ({RecoveryBundleContent? content, BundleReadError? error}) read(
      Uint8List bytes) {
    if (bytes.length < kBundleMagic.length) {
      return (content: null, error: BundleReadError.noBundle);
    }
    try {
      final r = _Reader(bytes);
      final magic = r.raw(kBundleMagic.length);
      for (var i = 0; i < kBundleMagic.length; i++) {
        if (magic[i] != kBundleMagic[i]) {
          return (content: null, error: BundleReadError.noBundle);
        }
      }
      final version = r.u8();
      if (!kBundleFormatsRead.contains(version)) { // V3-TOUCH-OK: 5 to 8 are 4.2 formats (5 of 4.2.8/4.2.9, D-150; 7 D-155; 8 S449 E-19), CLAUDE.md "Linien": 4.2.x stay compatible
        return (content: null, error: BundleReadError.wrongVersion);
      }
      final six = version >= 6; // the state of D-150 and the co-members
      final seven = version >= 7; // the prekey round of D-155
      final index = r.u32();
      final name = r.str();
      final isActive = r.u8() != 0;
      final edSk = r.blob();
      final dsaSk = r.blob();
      final xSk = r.blob();
      final kemSk = r.blob();
      final chain = <BundleRotationLink>[];
      final chainLength = r.u16();
      for (var i = 0; i < chainLength; i++) {
        chain.add(BundleRotationLink(
          oldEd25519Pk: r.blob(),
          oldMlDsaPk: r.blob(),
          newEd25519Pk: r.blob(),
          newMlDsaPk: r.blob(),
          oldSignatureEd25519: r.blob(),
          oldSignatureMlDsa: r.blob(),
        ));
      }
      final gen = r.u32();
      final high = r.u32() - 1;
      final at = r.u64();
      final window = r.u64();
      final own = r.neighbours();
      final contactList = <BundleContact>[];
      final contactNumber = r.u16();
      for (var i = 0; i < contactNumber; i++) {
        final userId = r.blob();
        final founding = r.blob();
        final display = r.str();
        final step = r.u8();
        final flags = r.u8();
        final s = r.blob();
        if (s.isNotEmpty && s.length != 32) {
          return (content: null, error: BundleReadError.broken);
        }
        contactList.add(BundleContact(
          userId: userId,
          foundingEd25519Pk: founding,
          displayName: display,
          verificationLevel: step < kVerificationLevels.length
              ? kVerificationLevels[step]
              : kVerificationLevels[0],
          deleted: (flags & 1) != 0,
          blocked: (flags & 2) != 0,
          pairRandom: s.isEmpty ? null : s,
          neighbours: r.neighbours(),
        ));
      }
      final groupList = <BundleGroup>[];
      final groupsNumber = r.u16();
      for (var i = 0; i < groupsNumber; i++) {
        final id = r.blob();
        final gname = r.str();
        final channel = r.u8() != 0;
        // Format 6 (D-150): the state; a format-5 record has none.
        Uint8List? owner, keySeed;
        var created = 0, epoch = 0, flags = 0;
        var ownRole = '', language = '', category = '';
        if (six) {
          owner = r.blob();
          if (owner.isNotEmpty && owner.length != 32) {
            return (content: null, error: BundleReadError.broken);
          }
          created = r.u64();
          epoch = r.u64();
          if (channel) {
            final own = r.u8();
            ownRole = own < kChannelRoles.length
                ? kChannelRoles[own]
                : kChannelRoles[2];
            flags = r.u8();
            language = r.str();
            category = r.str();
            keySeed = r.blob();
            if (keySeed.isNotEmpty && keySeed.length != 32) {
              return (content: null, error: BundleReadError.broken);
            }
          }
        }
        final roles = channel && six ? kChannelRoles : kGroupRoles;
        final members = <BundleGroupMember>[];
        final mNumber = r.u16();
        for (var j = 0; j < mNumber; j++) {
          final mid = r.blob();
          final role = r.u8();
          members.add(BundleGroupMember(
              userId: mid,
              role: role < roles.length ? roles[role] : roles[2]));
        }
        groupList.add(BundleGroup(
          groupId: id,
          name: gname,
          channel: channel,
          members: members,
          ownerUserId: owner,
          createdAtMs: created,
          membershipEpoch: epoch,
          ownRole: ownRole,
          isPublic: (flags & 1) != 0,
          isAdult: (flags & 2) != 0,
          language: language,
          category: category,
          channelKeySeed: keySeed,
        ));
      }
      final coList = <BundleCoMember>[];
      if (six) {
        final coNumber = r.u16();
        for (var i = 0; i < coNumber; i++) {
          final userId = r.blob();
          final founding = r.blob();
          if (userId.length != 32 || founding.length != 32) {
            return (content: null, error: BundleReadError.broken);
          }
          final seeds = <({Uint8List groupId, Uint8List pairRandom})>[];
          for (var n = r.u8(); n > 0; n--) {
            final gid = r.blob();
            final s = r.blob();
            if (gid.isEmpty || s.length != 32) {
              return (content: null, error: BundleReadError.broken);
            }
            seeds.add((groupId: gid, pairRandom: s));
          }
          coList.add(BundleCoMember(
            userId: userId,
            foundingEd25519Pk: founding,
            pairRandoms: seeds,
            neighbours: r.neighbours(),
          ));
        }
      }
      // D-155: the prekey round, in format 7 always.
      final round = seven ? r.u64() : 0;
      // S449 E-18/E-19: the locked-out devices, in format 8 always.
      final locked = <BundleLockedOut>[
        if (version >= 8) // V3-TOUCH-OK: 8 is a 4.2 format (S449 E-19); 5 to 7 stay readable, CLAUDE.md "Linien"
          for (var n = r.u16(); n > 0; n--)
            (deviceId: r.raw(kBundleDeviceIdBytes), day: r.u32())
      ];
      // D-161: the renewal section, from format 6 on and only where written.
      final (root, rootNumber, renewals) = six && !r.atEnd
          ? _renewalRead(r)
          : (null, 0, const <int, BundleRenewal>{});
      if (!r.atEnd ||
          renewals.keys.any((i) => i >= contactList.length + coList.length)) {
        return (content: null, error: BundleReadError.broken);
      }
      for (final e in renewals.entries) {
        final i = e.key;
        if (i < contactList.length) {
          final c = contactList[i];
          contactList[i] = BundleContact(
              userId: c.userId,
              foundingEd25519Pk: c.foundingEd25519Pk,
              displayName: c.displayName,
              verificationLevel: c.verificationLevel,
              deleted: c.deleted,
              blocked: c.blocked,
              pairRandom: c.pairRandom,
              neighbours: c.neighbours,
              renewal: e.value);
        } else {
          final c = coList[i - contactList.length];
          coList[i - contactList.length] = BundleCoMember(
              userId: c.userId,
              foundingEd25519Pk: c.foundingEd25519Pk,
              pairRandoms: c.pairRandoms,
              neighbours: c.neighbours,
              renewal: e.value);
        }
      }
      final content = RecoveryBundleContent(
        identityIndex: index,
        displayName: name,
        active: isActive,
        ed25519SecretKey: edSk,
        mlDsaSecretKey: dsaSk,
        x25519SecretKey: xSk,
        mlKemSecretKey: kemSk,
        rotationChain: chain,
        inviteGeneration: gen,
        inviteHighwater: high,
        depositedAtMs: at,
        // §13.3.2 "lock-out link": only a link number a chain can name;
        // the window end a build before S449 wrote here reads as none.
        lockOutLink: version >= 7 &&
                window > 0 &&
                window <= kRotationChainMaxLinks
            ? window
            : 0,
        ownNeighbours: own,
        contacts: contactList,
        groups: groupList,
        coMembers: coList,
        formatRead: version,
        renewalRoot: root,
        renewalRootNumber: rootNumber,
        prekeyRound: round,
        lockedOutDevices: locked,
      );
      return (content: content, error: null);
    } catch (_) {
      return (content: null, error: BundleReadError.broken);
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────

final class _Writer {
  final BytesBuilder _b = BytesBuilder(copy: false);

  void raw(List<int> v) => _b.add(v);

  void u8(int v) => _b.addByte(v & 0xff);

  void u16(int v) {
    if (v < 0 || v > 0xffff) throw ArgumentError('u16 out of range: $v');
    _b
      ..addByte((v >> 8) & 0xff)
      ..addByte(v & 0xff);
  }

  void u32(int v) {
    if (v < 0 || v > 0xffffffff) throw ArgumentError('u32 out of range: $v');
    _b
      ..addByte((v >> 24) & 0xff)
      ..addByte((v >> 16) & 0xff)
      ..addByte((v >> 8) & 0xff)
      ..addByte(v & 0xff);
  }

  void u64(int v) {
    if (v < 0) throw ArgumentError('u64 out of range: $v');
    u32(v ~/ 0x100000000);
    u32(v % 0x100000000);
  }

  void blob(Uint8List v) {
    u16(v.length);
    _b.add(v);
  }

  void str(String s) => blob(Uint8List.fromList(utf8.encode(s)));

  /// Count byte, then per neighbour its address bytes and port.
  void neighbours(List<BundleNeighbour> list) {
    final n = list.length > kBundleNeighboursAtMost
        ? kBundleNeighboursAtMost
        : list.length;
    u8(n);
    for (final a in list.take(n)) {
      blob(a.ip);
      u16(a.port);
    }
  }

  Uint8List take() => _b.takeBytes();
}

final class _Reader {
  _Reader(this._b);

  final Uint8List _b;
  int _o = 0;

  bool get atEnd => _o == _b.length;

  Uint8List raw(int n) {
    if (_o + n > _b.length) throw StateError('too short');
    final out = Uint8List.fromList(Uint8List.sublistView(_b, _o, _o + n));
    _o += n;
    return out;
  }

  int u8() {
    if (_o >= _b.length) throw StateError('too short');
    return _b[_o++];
  }

  int u16() => (u8() << 8) | u8();

  int u32() => (u16() << 16) | u16();

  int u64() => u32() * 0x100000000 + u32();

  Uint8List blob() => raw(u16());

  String str() => utf8.decode(blob());

  List<BundleNeighbour> neighbours() {
    final n = u8();
    if (n > kBundleNeighboursAtMost) throw StateError('$n neighbours');
    final out = <BundleNeighbour>[];
    for (var i = 0; i < n; i++) {
      final ip = blob();
      final port = u16();
      if (ip.length != 4 && ip.length != 16) {
        throw StateError('neighbour address of ${ip.length} B');
      }
      out.add((ip: ip, port: port));
    }
    return out;
  }
}
