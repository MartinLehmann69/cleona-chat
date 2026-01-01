/// The report of the moderation channel: the channel report and the
/// individual-post report (v4_2 §16.4 "Reports", "Numeric parameters of the
/// procedure", "Beta network"; §16.6; §16.8; §16.0 kind "report"; D-143;
/// owner S442 E-14 "O-17 a"). Moderation block B4, S443.
///
/// This file is the FORMAT and the check of one object. Which reports
/// count — registry age, the rate of 5 a day (beta: per 2-minute period),
/// the CSAM reporting bond, the
/// escalation of an individual-post report — is `channel_report_ledger.dart`;
/// the CSAM consumption object is `csam_consumption.dart`.
///
/// ── WHO SIGNS ─────────────────────────────────────────────────────────────
///
/// Both report types are signed by the REGISTERED role pseudonym of the
/// reporter (`role_pseudonym.dart`; §16.4 "signed by the registered reporter
/// pseudonym (≥ 7 days …) — never by the report pseudonym of §16.7, which is
/// unregistered", O-17 a). The report pseudonym of §16.7
/// (`report_pseudonym.dart`, D-57) signs only system-channel reports.
///
/// ── THE FORMAT (version 1) ────────────────────────────────────────────────
///
/// ```
/// version (1) = 1
/// type (1)            1 channel report, 2 individual-post report
/// pseudonym (32)      Ed25519 role pseudonym of the reporter
/// channelId (32)      SHA-256(CreatorPubKey), §16.3
/// category (1)        ReportCategory index
/// sequence (2, BE)    the reporter's n-th report of this type on this
///                     channel and category (0 first): a report anew after a
///                     closed case is a new object even with the same posts
/// type 1, channel report:
///   evidence: count (1) | 32 each   SHA-256 of the evidence posts, strictly
///                                   ascending; 3..10, CSAM 0..10 (D-143)
///   description: len (2, BE) | UTF-8   CSAM only, at most
///                                   [ReportRules.descriptionAtMost] bytes;
///                                   every other category 0
/// type 2, individual-post report:
///   post (32)                       SHA-256 of the reported post; never CSAM
/// signature (64)      Ed25519 of the pseudonym over
///                     "cleona-moderation-report-v1" ‖ every byte before it
/// ```
///
/// The encoding is canonical: one set of fields has exactly one byte string
/// ([ChannelReport.parse] refuses any other), and Ed25519 is deterministic,
/// so two own devices that report the same fields produce the same object.
/// The largest report (CSAM, 10 posts, full description) is 736 B, framed
/// 738 B — it rides whole in a cover packet (§16.5 "Feed-in", ≤ 1156 B).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/case_assembly.dart'
    show CaseReportFacts;
import 'package:cleona/core/moderation/case_file.dart' show CaseFile;
import 'package:cleona/core/moderation/merkle.dart' show compareBytes;
import 'package:cleona/core/moderation/moderation_config.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart'
    show ModerationCheck, ModerationCheckResult;
import 'package:cleona/core/moderation/registration.dart'
    show SelectionPeriods;
import 'package:cleona/core/moderation/role_pseudonym.dart';

/// The two report types of the kind "report".
enum ReportType {
  /// Channel report: channel, category, 3–10 evidence posts (§16.4).
  channel(1),

  /// Individual-post report: channel and post (§16.4, O-17 a).
  post(2);

  final int code;
  const ReportType(this.code);

  static ReportType? of(int code) => switch (code) {
        1 => channel,
        2 => post,
        _ => null,
      };
}

/// The numbers of reporting (§16.4 table and "Beta network", §16.6).
/// The registry ages (7 days / 30 days, beta 2 / 6 minutes) are
/// [RegistrationAges]; they are not repeated here.
class ReportRules {
  /// "A channel report names 3–10 concrete posts as evidence" — the same
  /// band as the case's (one source: [CaseFile]).
  static const int evidenceAtLeast = CaseFile.evidenceAtLeast;
  static const int evidenceAtMost = CaseFile.evidenceAtMost;

  /// "Report rate limit: 5 reports per pseudonym and day" — per [ratePeriods]:
  /// a UTC day live, a selection period of 2 minutes beta (§16.4 "Beta
  /// network"; owner S444 E-12 F-26 b).
  static const int perDay = 5;

  /// The periods the rate of [perDay] counts in: [SelectionPeriods.live]
  /// (UTC day) or [SelectionPeriods.beta] (2 minutes).
  final SelectionPeriods ratePeriods;

  /// The text description of a CSAM report (§16.6: the plausibility jury
  /// sees "the reporters' text descriptions"). The norm gives no length;
  /// this one keeps the report inside a cover packet.
  static const int descriptionAtMost = 280;

  /// "Individual-post escalation": live 7 days, beta 3 minutes.
  final Duration escalation;

  /// "CSAM reporting bond": live 7 days, beta 2 minutes.
  final Duration bond;

  const ReportRules._(
      {required this.escalation,
      required this.bond,
      required this.ratePeriods});

  static const ReportRules live = ReportRules._(
      escalation: Duration(days: 7),
      bond: Duration(days: 7),
      ratePeriods: SelectionPeriods.live);
  static const ReportRules beta = ReportRules._(
      escalation: Duration(minutes: 3),
      bond: Duration(minutes: 2),
      ratePeriods: SelectionPeriods.beta);

  static ReportRules forNetwork(NetworkChannel network) =>
      network == NetworkChannel.live ? live : beta;

  /// The rules of the network this build runs on.
  static ReportRules get active => forNetwork(activeNetworkChannel);

  /// Whether [count] evidence posts are allowed for [category]: 3–10 ticked
  /// posts, CSAM at most 10 attached ones (a channel may hold fewer, D-143).
  static bool evidenceCountValid(ReportCategory category, int count) =>
      category == ReportCategory.illegalCSAM
          ? count >= 0 && count <= evidenceAtMost
          : count >= evidenceAtLeast && count <= evidenceAtMost;
}

class ChannelReport {
  static const int kVersion = 1;

  /// Domain label of the signature. Never reused for anything else; a
  /// fixed identifier (changing it orphans every report in the network).
  static const String kSignLabel = 'cleona-moderation-report-v1';

  static const int _kHeader = 1 + 1 + 32 + 32 + 1 + 2;
  static const int _kSignature = 64;

  /// The body as carried in the frame (signed part + signature).
  final Uint8List bytes;
  final ReportType type;
  final Uint8List pseudonym;
  final Uint8List channelId;
  final ReportCategory category;
  final int sequence;

  /// Channel report: the evidence posts, strictly ascending. Individual-post
  /// report: empty.
  final List<Uint8List> evidence;

  /// Channel report of the category CSAM: the reporter's description; else
  /// empty.
  final String description;

  /// Individual-post report: the reported post; else `null`.
  final Uint8List? post;
  final Uint8List signature;

  ChannelReport._(this.bytes, this.type, this.pseudonym, this.channelId,
      this.category, this.sequence, this.evidence, this.description,
      this.post, this.signature);

  /// Builds and signs a channel report. [evidence] is sorted and made
  /// unique here; for CSAM the device passes the newest posts it holds
  /// (D-143), for every other category the posts the reporter ticked.
  factory ChannelReport.channel({
    required RolePseudonym pseudonym,
    required Uint8List channelId,
    required ReportCategory category,
    required Iterable<Uint8List> evidence,
    String description = '',
    int sequence = 0,
  }) {
    final posts = <String, Uint8List>{
      for (final e in evidence) String.fromCharCodes(e): Uint8List.fromList(e),
    }.values.toList()
      ..sort(compareBytes);
    final text = utf8.encode(description);
    final b = _head(ReportType.channel, pseudonym, channelId, category, sequence)
      ..addByte(posts.length);
    for (final p in posts) {
      if (p.length != 32) throw ArgumentError('an evidence post is 32 B');
      b.add(p);
    }
    b
      ..addByte(text.length >> 8 & 0xFF)
      ..addByte(text.length & 0xFF)
      ..add(text);
    return _signed(b.toBytes(), pseudonym);
  }

  /// Builds and signs an individual-post report of [post] (O-17 a).
  factory ChannelReport.post({
    required RolePseudonym pseudonym,
    required Uint8List channelId,
    required ReportCategory category,
    required Uint8List post,
    int sequence = 0,
  }) {
    if (post.length != 32) throw ArgumentError('a post reference is 32 B');
    final b = _head(ReportType.post, pseudonym, channelId, category, sequence)
      ..add(post);
    return _signed(b.toBytes(), pseudonym);
  }

  static BytesBuilder _head(ReportType type, RolePseudonym p,
      Uint8List channelId, ReportCategory category, int sequence) {
    if (channelId.length != 32) throw ArgumentError('channelId is 32 B');
    if (sequence < 0 || sequence > 0xFFFF) {
      throw ArgumentError.value(sequence, 'sequence', 'out of range');
    }
    return BytesBuilder(copy: false)
      ..addByte(kVersion)
      ..addByte(type.code)
      ..add(p.publicKey)
      ..add(channelId)
      ..addByte(category.index)
      ..addByte(sequence >> 8)
      ..addByte(sequence & 0xFF);
  }

  static ChannelReport _signed(Uint8List body, RolePseudonym p) {
    final all = Uint8List.fromList([...body, ...p.sign(_message(body))]);
    final r = parse(all);
    if (r == null) throw ArgumentError('fields outside the report format');
    return r;
  }

  /// Reads [bytes] (the body, without the frame) structurally — no
  /// signature check ([verify]). `null` for anything that is not the one
  /// canonical version-1 encoding.
  static ChannelReport? parse(Uint8List bytes) {
    // Shortest: a CSAM channel report without posts and description.
    if (bytes.length < _kHeader + 1 + 2 + _kSignature) return null;
    if (bytes[0] != kVersion) return null;
    final type = ReportType.of(bytes[1]);
    if (type == null) return null;
    if (bytes[66] >= ReportCategory.values.length) return null;
    final category = ReportCategory.values[bytes[66]];
    final csam = category == ReportCategory.illegalCSAM;
    final copy = Uint8List.fromList(bytes);
    final sigAt = copy.length - _kSignature;
    final evidence = <Uint8List>[];
    var description = '';
    Uint8List? post;
    var o = _kHeader;
    if (type == ReportType.post) {
      if (csam) return null;
      if (sigAt != o + 32) return null;
      post = Uint8List.sublistView(copy, o, o + 32);
    } else {
      final n = copy[o++];
      if (!ReportRules.evidenceCountValid(category, n)) return null;
      if (sigAt < o + 32 * n + 2) return null; // posts and length

      for (var i = 0; i < n; i++, o += 32) {
        final e = Uint8List.sublistView(copy, o, o + 32);
        if (evidence.isNotEmpty && compareBytes(evidence.last, e) >= 0) {
          return null;
        }
        evidence.add(e);
      }
      final len = copy[o] << 8 | copy[o + 1];
      o += 2;
      if (o + len != sigAt) return null;
      if (len > 0 && (!csam || len > ReportRules.descriptionAtMost)) {
        return null;
      }
      try {
        description = utf8.decode(Uint8List.sublistView(copy, o, sigAt));
      } on FormatException {
        return null;
      }
    }
    return ChannelReport._(
      copy,
      type,
      Uint8List.sublistView(copy, 2, 34),
      Uint8List.sublistView(copy, 34, 66),
      category,
      copy[67] << 8 | copy[68],
      List.unmodifiable(evidence),
      description,
      post,
      Uint8List.sublistView(copy, sigAt),
    );
  }

  /// The pseudonym is a valid Ed25519 point of the main subgroup (as a
  /// registration's, §16.5 "Key validity") and the signature verifies.
  bool verify() {
    final sodium = SodiumFFI();
    if (!sodium.ed25519IsValidPoint(pseudonym)) return false;
    try {
      return sodium.verifyEd25519(
          _message(Uint8List.sublistView(bytes, 0, bytes.length - _kSignature)),
          signature,
          pseudonym);
    } catch (_) {
      return false;
    }
  }

  /// Parses and verifies a FRAMED report (the object as held, hashed and
  /// carried in a case). `null` if it is no valid report.
  static ChannelReport? read(Uint8List frame) {
    final o = ModerationObject.parse(frame);
    if (o == null || o.kind != ModerationKind.report) return null;
    final r = parse(o.body);
    return r != null && r.verify() ? r : null;
  }

  /// The framed object — what is held, named, hashed and attested.
  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.report, bytes);

  /// SHA-256 of the framed object: the "object hash" of the case order and
  /// of the spent set (Q-10 a), and what the consumption object names.
  late final Uint8List hash = SodiumFFI().sha256(object.bytes);

  /// What the case (B5) reads from a report: the evidence of an
  /// individual-post report is its one post.
  CaseReportFacts get facts => (
        channelId: Uint8List.fromList(channelId),
        category: category.index,
        pseudonym: Uint8List.fromList(pseudonym),
        evidence: type == ReportType.post
            ? [Uint8List.fromList(post!)]
            : [for (final e in evidence) Uint8List.fromList(e)],
        individualPost: type == ReportType.post,
      );

  static Uint8List _message(Uint8List body) =>
      Uint8List.fromList([...kSignLabel.codeUnits, ...body]);
}

/// The check of the kind "report" for the moderation store
/// (`ModerationStore.setCheck(ModerationKind.report, …)`): the canonical
/// format and the signature. A report is not language-bound
/// (`ModerationKind.languageBound`), so it names no language. Whether it
/// COUNTS (registry age, rate, bond, escalation) is not a holding question:
/// that is the ledger (`channel_report_ledger.dart`), so a holder keeps a
/// report even before the reporter's registration reaches it.
ModerationCheck reportCheck() => (Uint8List body) {
      final r = ChannelReport.parse(body);
      if (r == null) return const ModerationCheckResult.refused('malformed');
      return r.verify()
          ? ModerationCheckResult.valid()
          : const ModerationCheckResult.refused('bad signature');
    };
