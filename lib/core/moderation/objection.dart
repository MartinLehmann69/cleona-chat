/// The channel operator's objection against a first tombstone verdict
/// (v4_2 §16.4 "Consequence classes", table "Numeric parameters" row
/// "Objection period (irreversible class)", "Every period … counts from the
/// age"; §16.0 kind "objection"; §16.5 "Feed-in": "An objection … deposited
/// like a verdict"). Owner S444 E-14, verbatim: "F33 a F34 a F35 a" — F-35 a:
/// an object of its own after the pattern of the resolution object (§16.4
/// "Reports": signed with the channel key, or under the publisher
/// registration of an admin the directory entry names), naming the verdict
/// by its hash, valid only within 7 days (beta network 3 minutes) of the
/// first tombstone verdict.
///
/// This file is a checked library only: the object, its signature, who may
/// sign it, when it counts. It sends nothing, starts no timer and reads no
/// clock (CLAUDE.md rule 5); nothing here is attached (S443 E-2). What a
/// valid objection does — it forces the second, disjoint procedure — is
/// `consequences.dart` ([tombstoneBasis], [objectedAgainst]).
///
/// ── THE OBJECTION (format version 1, the body inside the frame of kind 12) ─
///
/// ```
/// version (1) = 1
/// channelId (32)     the channel the tombstone verdict names
/// verdict (32)       SHA-256 of the framed verdict objected to (kind 7)
/// signer (32)        the channel key, or the owner's or an admin's publisher
///                    pseudonym a directory entry of the channel names
/// signature (64)     Ed25519 over "cleona-moderation-objection-v1" ‖
///                    everything before it
/// ```
///
/// No language: a phone holds only its own objections (§16.0 "Holders"), so
/// the kind is not language-bound. No date: its age is the age of the object
/// (§16.0 "The attestation"), "No object asserts a date of its own" (§16.4).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/consequences.dart';
import 'package:cleona/core/moderation/directory_entry.dart'
    show DirectoryEntry, directoryChannelIdOf;
import 'package:cleona/core/moderation/moderation_config.dart'
    show JuryConsequence;
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart'
    show ModerationCheck, ModerationCheckResult;
import 'package:cleona/core/util/hex.dart' show bytesToHex;

class Objection {
  static const int kVersion = 1;
  static const String kSignLabel = 'cleona-moderation-objection-v1';
  static const int _kSigned = 1 + 32 + 32 + 32;

  /// Every objection has exactly this length.
  static const int kLength = _kSigned + 64;

  /// The body as carried in the frame.
  final Uint8List bytes;
  final Uint8List channelId;

  /// SHA-256 of the framed verdict objected to.
  final Uint8List verdict;
  final Uint8List signer;
  final Uint8List signature;

  Objection._(
      this.bytes, this.channelId, this.verdict, this.signer, this.signature);

  /// The framed object — what is held, named and hashed (§16.0).
  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.objection, bytes);

  /// SHA-256 of the framed objection.
  late final Uint8List hash = SodiumFFI().sha256(object.bytes);

  String get channelIdHex => bytesToHex(channelId);

  /// The objection of [signerPk] against the verdict [verdictHash] (SHA-256
  /// of the framed verdict) on [channelId], signed with [sign] (the channel
  /// key's or a publisher pseudonym's Ed25519 signature over the message).
  factory Objection.against({
    required Uint8List channelId,
    required Uint8List verdictHash,
    required Uint8List signerPk,
    required Uint8List Function(Uint8List message) sign,
  }) {
    if (channelId.length != 32 ||
        verdictHash.length != 32 ||
        signerPk.length != 32) {
      throw ArgumentError('channelId, verdict and signer must be 32 B');
    }
    final signed = Uint8List.fromList(
        [kVersion, ...channelId, ...verdictHash, ...signerPk]);
    final o = parse(Uint8List.fromList([...signed, ...sign(_message(signed))]));
    if (o == null) throw ArgumentError('the signature is not 64 B');
    return o;
  }

  /// Reads [body] structurally (no signature); `null` for anything that is
  /// not a version-1 objection.
  static Objection? parse(Uint8List body) {
    if (body.length != kLength || body[0] != kVersion) return null;
    final copy = Uint8List.fromList(body);
    return Objection._(
        copy,
        Uint8List.sublistView(copy, 1, 33),
        Uint8List.sublistView(copy, 33, 65),
        Uint8List.sublistView(copy, 65, 97),
        Uint8List.sublistView(copy, 97));
  }

  /// Point check and signature (§16.5 "Key validity" for every Ed25519 key
  /// of the class).
  bool verify() {
    final sodium = SodiumFFI();
    if (!sodium.ed25519IsValidPoint(signer)) return false;
    return sodium.verifyEd25519(
        _message(Uint8List.sublistView(bytes, 0, _kSigned)), signature, signer);
  }

  /// Signed with the channel key: `channelId = SHA-256(channel key)` (§16.3).
  /// Decidable from the object alone.
  bool get signedByChannelKey =>
      bytesToHex(directoryChannelIdOf(signer)) == channelIdHex;

  static Uint8List _message(Uint8List signed) =>
      Uint8List.fromList([...utf8.encode(kSignLabel), ...signed]);
}

/// Whether [o]'s signer may object for its channel: the channel key, or the
/// owner or an admin of one of [entries] — the directory entries of the
/// channel this device holds (§16.3; as the resolution object of §16.4
/// "Reports" and the appeal of §16.6). Entries of other channels are
/// skipped.
bool objectionAuthorized(Objection o, Iterable<DirectoryEntry> entries) {
  if (o.signedByChannelKey) return true;
  final signer = bytesToHex(o.signer);
  for (final e in entries) {
    if (e.channelIdHex != o.channelIdHex) continue;
    if (bytesToHex(e.owner) == signer) return true;
    if (e.admins.any((a) => bytesToHex(a) == signer)) return true;
  }
  return false;
}

/// What the consequences read of [o] aged [ageMinute]: the verdict it names
/// and its age — `null` unless the signature holds and the signer may
/// object ([objectionAuthorized]). Whether it is timely and names the FIRST
/// tombstone verdict is decided by `consequences.dart` at the asking minute
/// ([objectedAgainst]), because that changes with the verdicts held.
HeldObjection? heldObjectionOf(Objection o,
    {required int ageMinute, required Iterable<DirectoryEntry> entries}) {
  if (!o.verify() || !objectionAuthorized(o, entries)) return null;
  return (verdictHash: o.verdict, ageMinute: ageMinute);
}

/// Why an objection does not count.
enum ObjectionCheck {
  /// It forces the second procedure against the first tombstone verdict.
  valid,

  /// Not a version-1 objection.
  malformed,

  /// The signer is no valid point or the signature fails.
  badSignature,

  /// Neither the channel key nor the owner or an admin of a held directory
  /// entry of the channel.
  notAuthorized,

  /// The verdict it names is not held here as a tombstone verdict of its
  /// channel by [atMinute] — it may still arrive; not a refusal.
  verdictNotHeld,

  /// It names a tombstone verdict of its channel that is not the first.
  notFirstVerdict,

  /// Its age does not begin within the objection period of the first
  /// tombstone verdict (7 days, beta network 3 minutes).
  outsidePeriod,
}

/// The whole check of the objection [body] aged [ageMinute] at [atMinute]:
/// signature, authority, and — against the action verdicts [verdicts] this
/// device holds — that it names the channel's first tombstone verdict and
/// that its age begins within that verdict's objection period (owner S444
/// E-14 F-35 a; §16.4 "Consequence classes").
ObjectionCheck checkObjection({
  required Uint8List body,
  required int ageMinute,
  required Iterable<ActionVerdict> verdicts,
  required Iterable<DirectoryEntry> entries,
  required int atMinute,
  ConsequencePeriods? periods,
}) {
  final p = periods ?? ConsequencePeriods.active;
  final o = Objection.parse(body);
  if (o == null) return ObjectionCheck.malformed;
  if (!o.verify()) return ObjectionCheck.badSignature;
  if (!objectionAuthorized(o, entries)) return ObjectionCheck.notAuthorized;
  final tombstoneVerdicts = verdictsOf(
      verdicts, o.channelIdHex, JuryConsequence.deleteChannel, atMinute);
  final named = bytesToHex(o.verdict);
  if (!tombstoneVerdicts.any((v) => bytesToHex(v.verdictHash) == named)) {
    return ObjectionCheck.verdictNotHeld;
  }
  final first = tombstoneVerdicts.first;
  if (bytesToHex(first.verdictHash) != named) {
    return ObjectionCheck.notFirstVerdict;
  }
  final held = (verdictHash: o.verdict, ageMinute: ageMinute);
  if (!objectedAgainst(first, [held], atMinute, p)) {
    return ObjectionCheck.outsidePeriod;
  }
  return ObjectionCheck.valid;
}

/// The check of kind "objection" for the holdings (`ModerationStore
/// .setCheck`; not attached, S443 E-2): structure and signature. Not
/// language-bound, so the result names no language. Authority and period
/// are NOT refused here: whether an owner or admin may sign depends on the
/// directory entries held, which change (an admin named by a renewal the
/// holder has not seen yet), and the period depends on the verdicts held —
/// refusing a possibly valid objection would put it into the rejected set
/// for good (§16.0 "Rejected identifiers"), as the verdict check decides for
/// a verdict without its case. Both are evaluated where the objection is
/// used ([heldObjectionOf], [checkObjection]).
ModerationCheck objectionCheck() => (Uint8List body) {
      final o = Objection.parse(body);
      if (o == null) {
        return const ModerationCheckResult.refused('malformed objection');
      }
      if (!o.verify()) {
        return const ModerationCheckResult.refused('objection: bad signature');
      }
      return ModerationCheckResult.valid();
    };
