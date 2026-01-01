/// The resolution object that settles an individual-post report (v4_2 §16.4
/// "Reports": "The owner settles it with a resolution object signed with the
/// channel key, an admin with one signed under the publisher registration
/// of an admin the directory entry names (§16.3); the one who settles
/// deposits it (§16.0)"; §16.0 kind list; §21.3.1 rolling part "reports and
/// resolution objects"). Plan S444 package K2 (owner decision S444 E-19:
/// plan the hookup and build it right after).
///
/// This file is a checked library only: the object, its signature, who may
/// sign it, which report it settles. It sends nothing, starts no timer and
/// reads no clock (CLAUDE.md rule 5); depositing it is the wiring (K3/K5).
/// What a settled report does — it no longer escalates to the channel report
/// counter — is `channel_report_ledger.dart` (`ReportLedger.of(resolved:)`,
/// fed by [resolvedBy]).
///
/// ── THE RESOLUTION OBJECT (format version 1, the body of kind 13) ─────────
///
/// ```
/// version (1) = 1
/// channelId (32)     the channel the settled report names
/// report (32)        SHA-256 of the framed individual-post report (kind 3)
/// signer (32)        the channel key, or the owner's or an admin's publisher
///                    pseudonym a directory entry of the channel names
/// signature (64)     Ed25519 over "cleona-moderation-resolution-v1" ‖
///                    everything before it
/// ```
///
/// The same shape as the objection (`objection.dart`), which the norm
/// describes as signed "as a resolution object is" (§16.4 "The objection",
/// §16.6 "Admin appeal"); 161 B body, 163 B framed. Owner and admins sign
/// under their publisher pseudonym, as the objection and the appeal do.
/// No language: a phone holds only its own resolution objects (§16.0
/// "Holders"), so the kind is not language-bound. No date: its age is the
/// age of the object (§16.0 "The attestation").
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/channel_report.dart'
    show ChannelReport, ReportType;
import 'package:cleona/core/moderation/directory_entry.dart'
    show DirectoryEntry, directoryChannelIdOf;
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart'
    show ModerationCheck, ModerationCheckResult;
import 'package:cleona/core/util/hex.dart' show bytesToHex;

class Resolution {
  static const int kVersion = 1;
  static const String kSignLabel = 'cleona-moderation-resolution-v1';
  static const int _kSigned = 1 + 32 + 32 + 32;

  /// Every resolution object has exactly this length.
  static const int kLength = _kSigned + 64;

  /// The body as carried in the frame.
  final Uint8List bytes;
  final Uint8List channelId;

  /// SHA-256 of the framed individual-post report it settles.
  final Uint8List report;
  final Uint8List signer;
  final Uint8List signature;

  Resolution._(
      this.bytes, this.channelId, this.report, this.signer, this.signature);

  /// The framed object — what is held, named and hashed (§16.0).
  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.resolution, bytes);

  /// SHA-256 of the framed resolution object.
  late final Uint8List hash = SodiumFFI().sha256(object.bytes);

  String get channelIdHex => bytesToHex(channelId);

  /// The resolution object of [signerPk] for the report [reportHash]
  /// (SHA-256 of the framed report) on [channelId], signed with [sign] (the
  /// channel key's or a publisher pseudonym's Ed25519 signature over the
  /// message).
  factory Resolution.settle({
    required Uint8List channelId,
    required Uint8List reportHash,
    required Uint8List signerPk,
    required Uint8List Function(Uint8List message) sign,
  }) {
    if (channelId.length != 32 ||
        reportHash.length != 32 ||
        signerPk.length != 32) {
      throw ArgumentError('channelId, report and signer must be 32 B');
    }
    final signed = Uint8List.fromList(
        [kVersion, ...channelId, ...reportHash, ...signerPk]);
    final r = parse(Uint8List.fromList([...signed, ...sign(_message(signed))]));
    if (r == null) throw ArgumentError('the signature is not 64 B');
    return r;
  }

  /// Reads [body] structurally (no signature); `null` for anything that is
  /// not a version-1 resolution object.
  static Resolution? parse(Uint8List body) {
    if (body.length != kLength || body[0] != kVersion) return null;
    final copy = Uint8List.fromList(body);
    return Resolution._(
        copy,
        Uint8List.sublistView(copy, 1, 33),
        Uint8List.sublistView(copy, 33, 65),
        Uint8List.sublistView(copy, 65, 97),
        Uint8List.sublistView(copy, 97));
  }

  /// Parses a FRAMED object; `null` unless it is a resolution object.
  static Resolution? read(Uint8List frame) {
    final o = ModerationObject.parse(frame);
    if (o == null || o.kind != ModerationKind.resolution) return null;
    return parse(o.body);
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

/// Whether [r]'s signer may settle for its channel: the channel key, or the
/// owner or an admin of one of [entries] — the directory entries of the
/// channel this device holds (§16.3, §16.4 "Reports"). Entries of other
/// channels are skipped. Every held entry counts, not only the newest, as
/// for the objection (`objectionAuthorized`): a holder may not have seen
/// the renewal that names an admin yet.
bool resolutionAuthorized(Resolution r, Iterable<DirectoryEntry> entries) {
  if (r.signedByChannelKey) return true;
  final signer = bytesToHex(r.signer);
  for (final e in entries) {
    if (e.channelIdHex != r.channelIdHex) continue;
    if (bytesToHex(e.owner) == signer) return true;
    if (e.admins.any((a) => bytesToHex(a) == signer)) return true;
  }
  return false;
}

/// Whether [r] settles the framed report [reportFrame]: it names the
/// report's SHA-256, the report is an individual-post report (a channel
/// report has no resolution, §16.4 "Reports") of the same channel, and the
/// signature holds and the signer may settle ([resolutionAuthorized]).
bool resolutionSettles(Resolution r, Uint8List reportFrame,
    Iterable<DirectoryEntry> entries) {
  final report = ChannelReport.read(reportFrame);
  if (report == null || report.type != ReportType.post) return false;
  if (bytesToHex(report.channelId) != r.channelIdHex) return false;
  if (bytesToHex(report.hash) != bytesToHex(r.report)) return false;
  return r.verify() && resolutionAuthorized(r, entries);
}

/// The `resolved` question of `ReportLedger.of` over the holdings: whether
/// a valid resolution object of [resolutions] settles the report whose
/// SHA-256 is asked. [reportOf] gives the framed report of a SHA-256 (the
/// holdings), [entries] the directory entries held. A report this device
/// does not hold is not settled (nothing to check it against).
bool Function(Uint8List reportHash) resolvedBy({
  required Iterable<Resolution> resolutions,
  required Uint8List? Function(Uint8List reportHash) reportOf,
  required Iterable<DirectoryEntry> entries,
}) {
  final byReport = <String, List<Resolution>>{};
  for (final r in resolutions) {
    (byReport[bytesToHex(r.report)] ??= []).add(r);
  }
  final held = entries.toList(growable: false);
  return (Uint8List reportHash) {
    final candidates = byReport[bytesToHex(reportHash)];
    if (candidates == null) return false;
    final frame = reportOf(reportHash);
    if (frame == null) return false;
    return candidates.any((r) => resolutionSettles(r, frame, held));
  };
}

/// The check of kind "resolution object" for the holdings (`ModerationStore
/// .setCheck`; set by the wiring, K3): structure and signature. Not
/// language-bound, so the result names no language. Authority and the
/// report it names are NOT refused here, as for the objection
/// (`objectionCheck`): whether an owner or admin may sign depends on the
/// directory entries held, and the report may arrive later — refusing a
/// possibly valid object would put it into the rejected set for good (§16.0
/// "Rejected identifiers"). Both are evaluated where it is used
/// ([resolutionSettles], [resolvedBy]).
ModerationCheck resolutionCheck() => (Uint8List body) {
      final r = Resolution.parse(body);
      if (r == null) {
        return const ModerationCheckResult.refused('malformed resolution object');
      }
      if (!r.verify()) {
        return const ModerationCheckResult.refused(
            'resolution object: bad signature');
      }
      return ModerationCheckResult.valid();
    };
