/// The role pseudonym of an identity (v4_2 §16.5 "Pseudonyms", §16.3
/// "Publisher registration", §4.4.3). Moderation block B2, S442.
///
/// Owner decision S442 E-7, N-7 a (verbatim): "Ein Schlüssel, abgeleitet
/// unter eigenem Label wie das Melde-Pseudonym. Keine Identität, kein
/// Postfach, unsichtbar." The role pseudonym is therefore NOT a secondary
/// identity: it has no UserID, no post box, no cover stream and no traffic of
/// its own. It is one Ed25519 key that
///
///   * signs the registration object (§16.5, `registration.dart`) and, later,
///     enters juries as a ring member of the vote (§16.4 "Vote via LRS") —
///     the ring signature needs an Ed25519 point, so the key is Ed25519 only
///     (§4.4.3, §16.5 "Signature variant"),
///   * is derived from the master seed under its OWN label and the identity's
///     index — the same on every device of the identity (they share the
///     seed), so all own devices hold one pseudonym and the registry holds one
///     registration for it (dedup over the key, S442 bauplan B2),
///   * is never derived under the label of the report pseudonym (§16.7,
///     D-57, `report_pseudonym.dart`): §16.5 "the two are derived from
///     different labels, so a report and a juror cannot be linked by key",
///   * is never published together with the identity: the registry lists only
///     the pseudonym key (§16.5 "The link to the main identity is never
///     published anywhere").
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/jury_vote.dart';

class RolePseudonym {
  /// The label of the derivation. A NEW label beside the existing ones of
  /// `hd_wallet.dart` (`cleona-ed25519-`, `cleona-mldsa-`, `cleona-mlkem-`,
  /// `cleona-file-enc-`, `cleona-shared-file-enc-v1`, `cleona-invite-root-v1`,
  /// `cleona-invite-v1`) and of the report pseudonym
  /// (`cleona-report-pseudonym-v1`); it must never be reused for anything
  /// else. Changing it changes every role pseudonym and orphans every
  /// registration in the network.
  static const String kLabel = 'cleona-role-pseudonym-v1';

  final Uint8List publicKey;
  final Uint8List _secretKey;

  RolePseudonym._(this.publicKey, this._secretKey);

  /// The role pseudonym of the identity at [identityIndex].
  ///
  /// `info` = [kLabel] ‖ 8 B big-endian index — the same unambiguous number
  /// encoding as the report pseudonym and `HdWallet.deriveInviteRoot`. No
  /// salt, as with every derivation of the master seed: it is 256 bit
  /// uniformly distributed already.
  factory RolePseudonym.derive(Uint8List masterSeed, int identityIndex) {
    if (identityIndex < 0) {
      throw ArgumentError.value(identityIndex, 'identityIndex', 'must be >= 0');
    }
    if (masterSeed.length != 32) {
      throw ArgumentError('master seed must be 32 B');
    }
    final index = Uint8List(8);
    ByteData.view(index.buffer).setUint64(0, identityIndex, Endian.big);
    final info = BytesBuilder(copy: false)
      ..add(Uint8List.fromList(kLabel.codeUnits))
      ..add(index);
    final sodium = SodiumFFI();
    final seed = sodium.hkdfSha256(masterSeed, info: info.toBytes(), length: 32);
    final kp = sodium.generateEd25519KeyPairFromSeed(seed);
    return RolePseudonym._(kp.publicKey, kp.secretKey);
  }

  /// A pseudonym from a random key — for tests and for the declared fact that
  /// registrations are parallelizable (§16.5 "The Sybil picture").
  factory RolePseudonym.random() {
    final kp = SodiumFFI().generateEd25519KeyPair();
    return RolePseudonym._(kp.publicKey, kp.secretKey);
  }

  /// Ed25519 signature (64 B) over [message]. Deterministic (RFC 8032), so
  /// two own devices sign the same registration to the same bytes.
  Uint8List sign(Uint8List message) =>
      SodiumFFI().signEd25519(message, _secretKey);

  /// The vote of this pseudonym in [juryRound] of the case [c] (§16.4 "Vote
  /// via Linkable Ring Signature"; S443 B7 O-1): the ring signature needs
  /// the secret key, which never leaves this class. Throws as
  /// [JuryVote.cast] does when the round does not exist or this pseudonym
  /// is not in its draw.
  JuryVote castVote(
          {required JuryCaseRef c,
          required int juryRound,
          required VoteChoice choice}) =>
      JuryVote.cast(
          c: c,
          juryRound: juryRound,
          choice: choice,
          signerSk: _secretKey,
          signerPk: publicKey);

  /// The key image a vote of this pseudonym in [caseId] carries — to tell
  /// whether its own vote is already held (§16.4 "Double vote").
  Uint8List keyImageFor(Uint8List caseId) => JuryVote.keyImageFor(
      signerSk: _secretKey, signerPk: publicKey, caseId: caseId);
}
