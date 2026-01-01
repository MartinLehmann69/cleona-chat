/// The CSAM consumption object (v4_2 §16.6 "Abuse protection without
/// person state", §16.4 table "CSAM reporting bond" and "Beta network",
/// §16.0 kind "consumption object", §16.5 "Feed-in"). Moderation block B4,
/// S443.
///
/// §16.6: "every CSAM report carries along an object 'pseudonym P submitted
/// a CSAM report', whose day t is its age (§16.0) — not a date it states;
/// the counter credits a report only if no further such object exists for
/// the same pseudonym within the last 7 days. Every CSAM report thus costs
/// 7 days of a reporting lock in all categories". The lock itself is
/// computed by the ledger (`channel_report_ledger.dart`); this file is the
/// object.
///
/// ── THE FORMAT (version 1) ────────────────────────────────────────────────
///
/// ```
/// version (1) = 1
/// pseudonym (32)   the reporter's role pseudonym (the signer of the report)
/// report (32)      SHA-256 of the framed CSAM report it accompanies
/// signature (64)   Ed25519 of the pseudonym over
///                  "cleona-moderation-consumption-v1" ‖ every byte before it
/// ```
///
/// 129 B, framed 131 B. The report hash binds the object to its report, so
/// that the ledger can tell the report's OWN consumption object (which must
/// exist for a CSAM report to count) from a "further such object" (which
/// locks). It states no date: its age is that of its attestations (§16.0).
/// Both objects are public and signed by the same pseudonym, so the binding
/// reveals nothing the report does not.
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/channel_report.dart';
import 'package:cleona/core/moderation/moderation_config.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart'
    show ModerationCheck, ModerationCheckResult;
import 'package:cleona/core/moderation/role_pseudonym.dart';

class CsamConsumption {
  static const int kVersion = 1;

  /// Domain label of the signature (a fixed identifier).
  static const String kSignLabel = 'cleona-moderation-consumption-v1';

  static const int kLength = 1 + 32 + 32 + 64;

  final Uint8List bytes;
  final Uint8List pseudonym;

  /// SHA-256 of the framed CSAM report.
  final Uint8List report;
  final Uint8List signature;

  CsamConsumption._(this.bytes, this.pseudonym, this.report, this.signature);

  /// The consumption object that accompanies [csamReport], signed by the
  /// same pseudonym. Throws if [csamReport] is no CSAM channel report of
  /// [pseudonym].
  factory CsamConsumption.of(RolePseudonym pseudonym, ChannelReport csamReport) {
    if (csamReport.type != ReportType.channel ||
        csamReport.category != ReportCategory.illegalCSAM ||
        String.fromCharCodes(csamReport.pseudonym) !=
            String.fromCharCodes(pseudonym.publicKey)) {
      throw ArgumentError('not a CSAM channel report of this pseudonym');
    }
    final body = Uint8List.fromList(
        [kVersion, ...pseudonym.publicKey, ...csamReport.hash]);
    return parse(Uint8List.fromList([...body, ...pseudonym.sign(_message(body))]))!;
  }

  /// Reads the body structurally; `null` for anything else.
  static CsamConsumption? parse(Uint8List bytes) {
    if (bytes.length != kLength || bytes[0] != kVersion) return null;
    final copy = Uint8List.fromList(bytes);
    return CsamConsumption._(copy, Uint8List.sublistView(copy, 1, 33),
        Uint8List.sublistView(copy, 33, 65), Uint8List.sublistView(copy, 65));
  }

  /// A valid Ed25519 point of the main subgroup, and the signature verifies.
  bool verify() {
    final sodium = SodiumFFI();
    if (!sodium.ed25519IsValidPoint(pseudonym)) return false;
    try {
      return sodium.verifyEd25519(
          _message(Uint8List.sublistView(bytes, 0, 65)), signature, pseudonym);
    } catch (_) {
      return false;
    }
  }

  /// Parses and verifies a FRAMED consumption object; `null` if none.
  static CsamConsumption? read(Uint8List frame) {
    final o = ModerationObject.parse(frame);
    if (o == null || o.kind != ModerationKind.consumption) return null;
    final c = parse(o.body);
    return c != null && c.verify() ? c : null;
  }

  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.consumption, bytes);

  /// SHA-256 of the framed object (what its attestations name).
  late final Uint8List hash = SodiumFFI().sha256(object.bytes);

  static Uint8List _message(Uint8List body) =>
      Uint8List.fromList([...kSignLabel.codeUnits, ...body]);
}

/// The check of the kind "consumption object" for the moderation store
/// (`ModerationStore.setCheck(ModerationKind.consumption, …)`); not
/// language-bound.
ModerationCheck consumptionCheck() => (Uint8List body) {
      final c = CsamConsumption.parse(body);
      if (c == null) return const ModerationCheckResult.refused('malformed');
      return c.verify()
          ? ModerationCheckResult.valid()
          : const ModerationCheckResult.refused('bad signature');
    };
