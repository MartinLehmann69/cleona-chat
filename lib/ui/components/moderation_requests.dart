/// Jury requests in the "Requests" tab and the CSAM appeal of a channel
/// operator (moderation building block B13, part 2; v4_2 §16.4 "Pull
/// instead of push", "The jury sees exactly …", §16.6 "Admin appeal",
/// §28.8 "jury request clickable in the 'Requests' tab").
///
/// Data, all over existing paths:
///   * [JuryRequest] from `pendingJuryRequests` (B6: the locally computed
///     template, no directed delivery); the vote over `castJuryVote` (S444
///     K5, §16.4 "Vote via Linkable Ring Signature");
///   * the `csam` map of `getChannelModerationInfo` and `contestCsamHide`
///     (B9);
///   * `objectionUntil` and `ownReports` of `getChannelModerationInfo` and
///     `fileObjection` (S444 K5, §16.4 "The objection", "Feedback to the
///     reporter").
library;

import 'package:flutter/material.dart';

import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/moderation/moderation_config.dart'
    show ReportCategory;
import 'package:cleona/core/service/service_types.dart'
    show
        JuryEvidencePost,
        JuryRequest,
        JuryVoteOutcome,
        JuryVoteResult,
        ObjectionOutcome;

// ── Jury request ──────────────────────────────────────────────────────

/// The label key of a report category (the keys of the report dialog).
String reportCategoryKey(ReportCategory c) => switch (c) {
      ReportCategory.notSafeForWork => 'report_cat_nsfw',
      ReportCategory.falseContent => 'report_cat_false',
      ReportCategory.illegalDrugs => 'report_cat_drugs',
      ReportCategory.illegalWeapons => 'report_cat_weapons',
      ReportCategory.illegalCSAM => 'report_cat_csam',
      ReportCategory.illegalOther => 'report_cat_other',
    };

/// The label key of a content rating (`DirectoryRating.name`); `null` when
/// the request carries none.
String? contentRatingKey(String? rating) => switch (rating) {
      'nsfw' => 'channel_rating_badge_nsfw',
      'general' => 'channel_rating_badge_sfw',
      _ => null,
    };

/// Whether voting (B7) is attached. While it was not, a jury request could
/// not be worked off, so the badge of the "Requests" tab did not count it
/// (owner S444 E-9, F-19 b). Attached with S444 K5 (`castJuryVote`).
const bool kJuryVotingAttached = true;

/// The label key of a vote choice (the existing button texts).
String juryVoteKey(JuryVoteResult v) => switch (v) {
      JuryVoteResult.approve => 'jury_vote_approve',
      JuryVoteResult.reject => 'jury_vote_reject',
      JuryVoteResult.abstain => 'jury_vote_abstain',
    };

/// The label key of a vote choice of the plausibility jury (§16.6). Its
/// approvals carry the verdict "fabricated" (`plausibilityVerdictOf`:
/// `CaseOutcome.approved` → `PlausibilityVerdict.fabricated`;
/// `PlausibilityVerdictObject` wants `VoteChoice.approve` for "fabricated"),
/// so "approve" is labelled "fabricated" and "reject" "plausible".
String plausibilityVoteKey(JuryVoteResult v) => switch (v) {
      JuryVoteResult.approve => 'jury_vote_fabricated',
      JuryVoteResult.reject => 'jury_vote_plausible',
      JuryVoteResult.abstain => 'jury_vote_abstain',
    };

/// The order of the vote buttons of the plausibility jury: plausible,
/// fabricated, abstain.
const List<JuryVoteResult> kPlausibilityVoteOrder = [
  JuryVoteResult.reject,
  JuryVoteResult.approve,
  JuryVoteResult.abstain,
];

/// The report category of a wire name of `getChannelModerationInfo`
/// (`ownReports[].category`); `null` for an unknown one.
ReportCategory? reportCategoryOfWire(Object? name) => switch (name) {
      'not_safe_for_work' => ReportCategory.notSafeForWork,
      'false_content' => ReportCategory.falseContent,
      'illegal_drugs' => ReportCategory.illegalDrugs,
      'illegal_weapons' => ReportCategory.illegalWeapons,
      'illegal_csam' => ReportCategory.illegalCSAM,
      'illegal_other' => ReportCategory.illegalOther,
      _ => null,
    };

/// Requests still waiting for this juror's vote — what the tab badge counts.
int openJuryRequests(Iterable<JuryRequest> requests) =>
    requests.where((r) => r.vote == null).length;

/// Casts this juror's vote on a request — `castJuryVote(juryId, round, …)`.
typedef JuryVoteCaster = Future<JuryVoteOutcome> Function(JuryVoteResult);

/// Collects the evidence posts of a request — `juryEvidence(juryId, round)`
/// (S446 K8c), called once when the request opens.
typedef JuryEvidenceLoader = Future<List<JuryEvidencePost>> Function();

/// Reads the posting frequency of the request's channel —
/// `channelPostingFrequency(channelIdHex)` (S446 K8c): post entries per UTC
/// day of the last 7 days, oldest first; `null` when no keeper answered.
/// Called once when a request of the plausibility jury opens.
typedef JuryFrequencyLoader = Future<List<int>?> Function();

/// One request as a card; a tap opens [showJuryRequestDetails].
class JuryRequestCard extends StatelessWidget {
  final JuryRequest request;

  /// The vote of this request; `null` shows the request without buttons.
  final JuryVoteCaster? onVote;

  /// The evidence posts of this request; `null` shows the references.
  /// Never called for a request of the plausibility jury.
  final JuryEvidenceLoader? onEvidence;

  /// The posting frequency of the channel; called only for a request of the
  /// plausibility jury (§16.6).
  final JuryFrequencyLoader? onFrequency;

  const JuryRequestCard(
      {super.key,
      required this.request,
      this.onVote,
      this.onEvidence,
      this.onFrequency});

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final r = request;
    final channel = r.channelName ?? r.channelIdHex.substring(0, 16);
    return Card(
      key: Key('jury_request_${r.juryId}_${r.juryRound}'),
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: ListTile(
        leading: const Icon(Icons.gavel),
        title: Text(locale.get('jury_request_title')),
        // §16.6 "Content blindness": the plausibility jury sees no category.
        subtitle: Text(
          r.plausibility
              ? channel
              : '$channel · ${locale.get(reportCategoryKey(r.category))}',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: r.vote != null
            ? Tooltip(
                message: locale.get('jury_vote_submitted'),
                child: const Icon(Icons.check, color: Colors.green))
            : const Icon(Icons.chevron_right),
        onTap: () => showJuryRequestDetails(context, r,
            onVote: onVote, onEvidence: onEvidence, onFrequency: onFrequency),
      ),
    );
  }
}

/// Exactly what §16.4 lets the jury see: channel name, description,
/// language, content rating, the evidence posts and the report category —
/// never more. With [onVote] and no vote yet, the juror answers the
/// question with approve / reject / abstain, each after a confirmation.
/// With [onEvidence] the evidence posts are collected once, now (opening the
/// request is the event, S446 K8c): while they load a loading line, then a
/// post handed out shows its content, one no keeper holds any more says so
/// with its reference small below.
///
/// A request of the plausibility jury ([JuryRequest.plausibility], §16.6
/// "Content blindness") shows exclusively channel name, description, the
/// posting frequency ([onFrequency], read once, now) and the reporters'
/// text descriptions — no evidence, no reference, no category, no language,
/// no rating. Its question ("is the channel thematically plausible in
/// relation to the allegations?") is answered with "plausible" / "fabricated"
/// / abstain ([plausibilityVoteKey]: "fabricated" is the approval), each
/// after the same confirmation; the vote goes over `castJuryVote` like any
/// other.
Future<void> showJuryRequestDetails(BuildContext context, JuryRequest r,
    {JuryVoteCaster? onVote,
    JuryEvidenceLoader? onEvidence,
    JuryFrequencyLoader? onFrequency}) {
  final locale = AppLocale.read(context);
  final theme = Theme.of(context);
  final blind = r.plausibility;
  final evidence = blind ? null : onEvidence?.call();
  final frequency = blind ? onFrequency?.call() : null;
  final ratingKey = contentRatingKey(r.contentRating);
  final category = locale.get(reportCategoryKey(r.category));
  final canVote = r.vote == null && onVote != null;
  String voteKey(JuryVoteResult v) =>
      blind ? plausibilityVoteKey(v) : juryVoteKey(v);
  Future<void> vote(BuildContext ctx, JuryVoteResult choice) async {
    final confirmed = await showDialog<bool>(
      context: ctx,
      builder: (c) => AlertDialog(
        content: Text(locale.tr('jury_vote_confirm',
            {'choice': locale.get(voteKey(choice))})),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: Text(locale.get('cancel'))),
          FilledButton(
              key: const Key('jury_vote_confirm'),
              onPressed: () => Navigator.pop(c, true),
              child: Text(locale.get(voteKey(choice)))),
        ],
      ),
    );
    if (confirmed != true || !ctx.mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(ctx);
    final outcome = await onVote!(choice);
    final cast = outcome == JuryVoteOutcome.cast;
    if (cast && ctx.mounted) Navigator.pop(ctx);
    messenger?.showSnackBar(SnackBar(
        content: Text(
            locale.get(cast ? 'jury_vote_submitted' : 'jury_vote_failed'))));
  }
  Widget evidenceReference(String reference) => SelectableText(reference,
      style: const TextStyle(fontFamily: 'monospace', fontSize: 11));
  // A post no keeper holds any more: the notice, its reference small below.
  Widget evidenceUnavailable(String reference) => Padding(
        key: Key('jury_evidence_unavailable_$reference'),
        padding: const EdgeInsets.only(bottom: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(locale.get('jury_evidence_unavailable'),
                style: theme.textTheme.bodySmall),
            evidenceReference(reference),
          ],
        ),
      );
  // The images shown, decoded in memory only (D-151 (4)); evicted from the
  // in-memory image cache when the dialog closes.
  final shownImages = <MemoryImage>[];
  // A collected post: its image as posted (D-151 (4)), and its text, or the
  // file name of a post with an object whose image did not come.
  Widget evidencePost(JuryEvidencePost p) {
    final image = p.image == null ? null : MemoryImage(p.image!);
    if (image != null) shownImages.add(image);
    final caption =
        p.text?.isNotEmpty == true ? p.text! : (p.filename ?? p.mimeType ?? '');
    return Container(
      key: Key('jury_evidence_${p.reference}'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (image != null)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 240),
              child: Image(
                key: Key('jury_evidence_image_${p.reference}'),
                image: image,
                fit: BoxFit.contain,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
          if (caption.isNotEmpty) SelectableText(caption),
        ],
      ),
    );
  }
  Widget row(String labelKey, String value) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(locale.get(labelKey), style: theme.textTheme.labelSmall),
            Text(value),
          ],
        ),
      );
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(locale.get('jury_request_title')),
      content: SizedBox(
        width: 340,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              row('jury_channel_name', r.channelName ?? r.channelIdHex),
              if (r.channelDescription?.isNotEmpty ?? false)
                row('channel_description', r.channelDescription!),
              if (blind) ...[
                // §16.6: the posting frequency, per day, oldest first.
                FutureBuilder<List<int>?>(
                  future: frequency,
                  builder: (_, snap) {
                    final days = snap.data;
                    if (snap.connectionState != ConnectionState.done &&
                        frequency != null) {
                      return const SizedBox.shrink();
                    }
                    return KeyedSubtree(
                      key: const Key('jury_posting_frequency'),
                      child: days == null
                          ? Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Text(
                                  locale.get('jury_posting_frequency_unknown'),
                                  style: theme.textTheme.labelSmall),
                            )
                          : row('jury_posting_frequency', days.join(' · ')),
                    );
                  },
                ),
                // §16.6: the reporters' text descriptions.
                if (r.reporterDescriptions.isNotEmpty)
                  Text(locale.get('jury_reporter_descriptions'),
                      key: const Key('jury_reporter_descriptions'),
                      style: theme.textTheme.labelSmall),
                for (var i = 0; i < r.reporterDescriptions.length; i++)
                  Container(
                    key: Key('jury_reporter_description_$i'),
                    width: double.infinity,
                    margin: const EdgeInsets.only(bottom: 6),
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: SelectableText(r.reporterDescriptions[i]),
                  ),
              ],
              if (!blind && r.channelLanguage != null)
                row('channel_language', r.channelLanguage!.toUpperCase()),
              if (!blind && ratingKey != null)
                row('channel_content_rating', locale.get(ratingKey)),
              if (!blind) row('report_category', category),
              if (!blind)
                Text(
                    locale.tr('jury_evidence_count',
                        {'count': '${r.evidencePostIds.length}'}),
                    style: theme.textTheme.labelSmall),
              if (blind)
                const SizedBox.shrink()
              else if (evidence == null)
                for (final e in r.evidencePostIds) evidenceReference(e)
              else
                FutureBuilder<List<JuryEvidencePost>>(
                  future: evidence,
                  builder: (_, snap) {
                    if (snap.connectionState != ConnectionState.done) {
                      return Padding(
                        key: const Key('jury_evidence_loading'),
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Text(locale.get('jury_evidence_loading'),
                            style: theme.textTheme.bodySmall),
                      );
                    }
                    final posts = snap.data;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (posts == null)
                          for (final e in r.evidencePostIds) evidenceReference(e)
                        else
                          for (final p in posts)
                            p.available
                                ? evidencePost(p)
                                : evidenceUnavailable(p.reference),
                      ],
                    );
                  },
                ),
              const SizedBox(height: 12),
              if (r.vote != null)
                Text(locale.get('jury_vote_submitted'),
                    style: theme.textTheme.bodySmall)
              else if (canVote)
                Text(
                    blind
                        ? locale.get('jury_plausibility_question')
                        : locale.tr('jury_vote_question', {'category': category}),
                    key: const Key('jury_vote_question'),
                    style: theme.textTheme.bodyMedium),
            ],
          ),
        ),
      ),
      actions: [
        if (canVote)
          for (final choice
              in blind ? kPlausibilityVoteOrder : JuryVoteResult.values)
            TextButton(
              key: Key(blind
                  ? plausibilityVoteKey(choice)
                  : 'jury_vote_${choice.name}'),
              onPressed: () => vote(ctx, choice),
              child: Text(locale.get(voteKey(choice))),
            ),
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(locale.get('close')),
        ),
      ],
    ),
  ).whenComplete(() {
    for (final image in shownImages) {
      image.evict();
    }
  });
}

// ── Own reports and the objection (§16.4) ─────────────────────────────

/// The key of the line for an own report's state (`ownReports[].state` of
/// `getChannelModerationInfo`: running / action / noAction; §16.4
/// "Feedback to the reporter"); `null` for an unknown state.
String? ownReportStateKey(Object? state) => switch (state) {
      'running' => 'own_report_running',
      'action' => 'own_report_action',
      'noAction' => 'own_report_no_action',
      _ => null,
    };

/// What the channel info shows of the moderation state beyond the CSAM
/// procedure: the own reports with their state, and — for owner and admins —
/// the end of the objection period of a first tombstone verdict.
class ChannelModerationView {
  final List<({ReportCategory? category, String stateKey})> ownReports;
  final DateTime? objectionUntil;

  const ChannelModerationView(
      {this.ownReports = const [], this.objectionUntil});

  static ChannelModerationView fromInfo(Map<String, dynamic> info) {
    final until = info['objectionUntil'];
    return ChannelModerationView(
      ownReports: [
        for (final r in (info['ownReports'] as List? ?? const []))
          if (r is Map)
            if (ownReportStateKey(r['state']) case final k?)
              (category: reportCategoryOfWire(r['category']), stateKey: k),
      ],
      objectionUntil: until is int
          ? DateTime.fromMillisecondsSinceEpoch(until, isUtc: true)
          : null,
    );
  }

  bool get isEmpty => ownReports.isEmpty && objectionUntil == null;
}

/// The own reports of a channel, one line each ("Your report: …" with the
/// category).
class OwnReportLines extends StatelessWidget {
  final ChannelModerationView view;

  const OwnReportLines({super.key, required this.view});

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    return Column(
      key: const Key('own_report_lines'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final r in view.ownReports)
          Text(
            r.category == null
                ? locale.get(r.stateKey)
                : '${locale.get(r.stateKey)} · '
                    '${locale.get(reportCategoryKey(r.category!))}',
            style: const TextStyle(fontSize: 12),
          ),
      ],
    );
  }
}

/// The objection of owner or admin against a first tombstone verdict
/// (§16.4 "The objection"): the period's end and the button, which files
/// after a confirmation.
class ObjectionPanel extends StatefulWidget {
  final DateTime until;

  /// `fileObjection` of this channel.
  final Future<ObjectionOutcome> Function() onObject;

  /// Called after an objection so the caller reads the state anew.
  final VoidCallback? onChanged;

  /// Renders an instant in local time.
  final String Function(DateTime) formatInstant;

  const ObjectionPanel({
    super.key,
    required this.until,
    required this.onObject,
    required this.formatInstant,
    this.onChanged,
  });

  @override
  State<ObjectionPanel> createState() => _ObjectionPanelState();
}

class _ObjectionPanelState extends State<ObjectionPanel> {
  bool _busy = false;

  Future<void> _object() async {
    final locale = AppLocale.read(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('objection_button')),
        content: Text(locale.get('objection_confirm')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(locale.get('cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(locale.get('objection_button'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    final outcome = await widget.onObject();
    if (!mounted) return;
    setState(() => _busy = false);
    // An objection held already counts as filed — the period is taken.
    final filed = outcome == ObjectionOutcome.filed ||
        outcome == ObjectionOutcome.alreadyFiled;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        content:
            Text(locale.get(filed ? 'objection_filed' : 'objection_failed'))));
    widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const Key('objection_panel'),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
              locale.tr('objection_until',
                  {'date': widget.formatInstant(widget.until)}),
              style: const TextStyle(fontSize: 12)),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton.icon(
              key: const Key('objection_button'),
              icon: const Icon(Icons.gavel, size: 16),
              label: Text(locale.get('objection_button')),
              onPressed: _busy ? null : _object,
            ),
          ),
        ],
      ),
    );
  }
}

// ── CSAM appeal of the operator (§16.6) ───────────────────────────────

/// The `csam` part of `getChannelModerationInfo` (B9 `CsamState.toJson`).
class CsamAdminView {
  final String stage;
  final bool appealable;
  final DateTime? hiddenUntil;
  final DateTime? appealOpenUntil;
  final bool appealFiled;
  final List<({int stage, String verdict})> appeals;

  const CsamAdminView({
    required this.stage,
    this.appealable = false,
    this.hiddenUntil,
    this.appealOpenUntil,
    this.appealFiled = false,
    this.appeals = const [],
  });

  /// `null` when the info carries no procedure (not attached, or stage
  /// `none`).
  static CsamAdminView? fromInfo(Map<String, dynamic> info) {
    final c = info['csam'];
    if (c is! Map) return null;
    final stage = c['stage'];
    if (stage is! String || stage == 'none') return null;
    DateTime? at(String k) => c[k] is int
        ? DateTime.fromMillisecondsSinceEpoch(c[k] as int, isUtc: true)
        : null;
    final appeals = <({int stage, String verdict})>[
      for (final a in (c['appeals'] as List? ?? const []))
        if (a is Map && a['stage'] is int && a['verdict'] is String)
          (stage: a['stage'] as int, verdict: a['verdict'] as String),
    ];
    return CsamAdminView(
      stage: stage,
      appealable: c['appealable'] == true,
      hiddenUntil: at('hiddenUntilMs'),
      appealOpenUntil: at('appealOpenUntilMs'),
      appealFiled: c['appealFiled'] == true,
      appeals: appeals,
    );
  }

  /// Hidden from search right now — the operator's notice without the
  /// category ("temporarily hidden due to multiple content reports").
  bool get hidden => const {'tempHidden', 'extendedHidden', 'stayed', 'tombstoneDue'}
      .contains(stage);

  /// The appeal button: only while appealable and none filed yet.
  bool get showAppealButton => appealable && !appealFiled;

  /// The key of the stage line; `null` for an unknown stage.
  String? get stageKey => switch (stage) {
        'tempHidden' => 'csam_stage_temp_hidden',
        'extendedHidden' => 'csam_stage_extended',
        'stayed' => 'csam_stage_stayed',
        'unhidden' => 'csam_stage_unhidden',
        'restored' => 'csam_stage_restored',
        'tombstoneDue' => 'csam_stage_tombstone_due',
        _ => null,
      };

  /// The instant the stage line names: the end of the temp-hide window
  /// (stage 2) or of the appeal window (stage 3).
  DateTime? get stageDate => switch (stage) {
        'tempHidden' => hiddenUntil,
        'extendedHidden' => appealOpenUntil,
        _ => null,
      };
}

/// The key of an appeal's result line (`PlausibilityVerdict.name`).
String? appealVerdictKey(String verdict) => switch (verdict) {
      'running' => 'csam_appeal_running',
      'fabricated' => 'csam_appeal_fabricated',
      'plausible' => 'csam_appeal_plausible',
      _ => null,
    };

/// The operator's panel in the channel info: notice, stage with its
/// deadline, the appeal button, the results.
class CsamAppealPanel extends StatefulWidget {
  final CsamAdminView view;

  /// `contestCsamHide` of this channel.
  final Future<bool> Function() onAppeal;

  /// Called after an appeal so the caller reads the state anew.
  final VoidCallback? onChanged;

  /// Renders an instant in local time.
  final String Function(DateTime) formatInstant;

  const CsamAppealPanel({
    super.key,
    required this.view,
    required this.onAppeal,
    required this.formatInstant,
    this.onChanged,
  });

  @override
  State<CsamAppealPanel> createState() => _CsamAppealPanelState();
}

class _CsamAppealPanelState extends State<CsamAppealPanel> {
  bool _busy = false;

  Future<void> _appeal() async {
    final locale = AppLocale.read(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('csam_appeal_button')),
        content: Text(locale.get('csam_appeal_confirm')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(locale.get('cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(locale.get('csam_appeal_button'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    final filed = await widget.onAppeal();
    if (!mounted) return;
    setState(() => _busy = false);
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        content: Text(locale.get(
            filed ? 'csam_appeal_filed' : 'csam_appeal_failed'))));
    widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final v = widget.view;
    final scheme = Theme.of(context).colorScheme;
    final stageKey = v.stageKey;
    final date = v.stageDate;
    return Container(
      key: const Key('csam_appeal_panel'),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: v.hidden ? scheme.errorContainer : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (v.hidden)
            Text(locale.get('csam_admin_hidden_notice'),
                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12)),
          if (stageKey != null)
            Text(
              date == null
                  ? locale.get(stageKey)
                  : locale.tr(stageKey, {'date': widget.formatInstant(date)}),
              style: const TextStyle(fontSize: 12),
            ),
          for (final a in v.appeals)
            if (appealVerdictKey(a.verdict) case final k?)
              Text(locale.tr(k, {'stage': '${a.stage}'}),
                  style: const TextStyle(fontSize: 12)),
          if (v.showAppealButton)
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton.icon(
                key: const Key('csam_appeal_button'),
                icon: const Icon(Icons.gavel, size: 16),
                label: Text(locale.get('csam_appeal_button')),
                onPressed: _busy ? null : _appeal,
              ),
            ),
        ],
      ),
    );
  }
}
