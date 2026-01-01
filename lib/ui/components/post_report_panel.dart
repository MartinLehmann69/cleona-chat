/// The individual-post reports of a public channel for its owner and admins,
/// each with the button that settles it (v4_2 §16.4 "Reports": "The owner
/// settles it with a resolution object signed with the channel key, an
/// admin with one signed under the publisher registration of an admin the
/// directory entry names"; plan S444 K7 `post_report_resolve`, S446 P3).
///
/// Data over existing paths: `postReports` of `getChannelModerationInfo`
/// (only for owner and admins, only reports no valid resolution object
/// settles yet) and `dismissPostReport` (the resolution object).
library;

import 'package:flutter/material.dart';

import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/moderation/moderation_config.dart'
    show ReportCategory;
import 'package:cleona/ui/components/moderation_requests.dart'
    show reportCategoryKey, reportCategoryOfWire;

/// One open individual-post report: its identifier (the first 16 hex of
/// its SHA-256, what `dismissPostReport` takes), its category and — when
/// this device holds the post — the message it names.
typedef OpenPostReport = ({
  String reportId,
  ReportCategory? category,
  String? postId,
});

/// The `postReports` part of `getChannelModerationInfo`.
List<OpenPostReport> openPostReportsOf(Map<String, dynamic> info) => [
      for (final r in (info['postReports'] as List? ?? const []))
        if (r is Map && r['reportId'] is String)
          (
            reportId: r['reportId'] as String,
            category: reportCategoryOfWire(r['category']),
            postId: r['postId'] is String ? r['postId'] as String : null,
          ),
    ];

/// The open individual-post reports, one line each with the settle button.
class PostReportPanel extends StatefulWidget {
  final List<OpenPostReport> reports;

  /// `dismissPostReport(channel, reportId)` of this channel.
  final Future<bool> Function(String reportId) onResolve;

  /// The text of the post [postId] in this channel, `null` when unknown.
  final String? Function(String postId)? postText;

  /// Called after a settled report so the caller reads the state anew.
  final VoidCallback? onChanged;

  const PostReportPanel({
    super.key,
    required this.reports,
    required this.onResolve,
    this.postText,
    this.onChanged,
  });

  @override
  State<PostReportPanel> createState() => _PostReportPanelState();
}

class _PostReportPanelState extends State<PostReportPanel> {
  final Set<String> _busy = {};

  Future<void> _resolve(String reportId) async {
    final locale = AppLocale.read(context);
    // Settling cannot be taken back (the resolution object is final).
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(locale.get('post_report_resolve_confirm')),
        actions: [
          TextButton(
              key: const Key('post_report_resolve_cancel'),
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(locale.get('cancel'))),
          FilledButton(
              key: const Key('post_report_resolve_ok'),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(locale.get('ok'))),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy.add(reportId));
    final ok = await widget.onResolve(reportId);
    if (!mounted) return;
    setState(() => _busy.remove(reportId));
    if (!ok) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text(locale.get('sys_action_failed'))));
    }
    widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    return Column(
      key: const Key('post_report_panel'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final r in widget.reports)
          Row(
            children: [
              const Icon(Icons.flag, size: 16, color: Colors.orange),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _line(locale, r),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12),
                ),
              ),
              TextButton(
                key: Key('post_report_resolve_${r.reportId}'),
                onPressed:
                    _busy.contains(r.reportId) ? null : () => _resolve(r.reportId),
                child: Text(locale.get('post_report_resolve')),
              ),
            ],
          ),
      ],
    );
  }

  String _line(AppLocale locale, OpenPostReport r) {
    final parts = <String>[
      if (r.category != null) locale.get(reportCategoryKey(r.category!)),
      if (r.postId != null)
        if (widget.postText?.call(r.postId!) case final t?)
          if (t.isNotEmpty) '"$t"',
    ];
    return parts.join(' · ');
  }
}
