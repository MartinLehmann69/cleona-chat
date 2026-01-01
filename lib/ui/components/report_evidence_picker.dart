// lib/ui/components/report_evidence_picker.dart
//
// The evidence part of the channel report dialog (§16.4: "A channel report
// names 3–10 concrete posts as evidence"). A tick list of the channel's
// posts, newest first; the reporter ticks 3 to 10. The limits and the
// question whether a category needs evidence at all live in ONE place,
// `channel_moderation_service.dart` (`kChannelReportMinEvidence`,
// `kChannelReportMaxEvidence`, `channelReportNeedsEvidence`).
//
// No `SafeArea` is needed: this sits inside a dialog, not a Scaffold body.

import 'package:flutter/material.dart';

import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/service/channel_moderation_service.dart'
    show kChannelReportMaxEvidence, kChannelReportMinEvidence;
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/ui/date_format.dart' as df;

/// Message types that are a post of the channel. Everything else in a
/// channel conversation (invite, leave, role change, calendar, poll,
/// missed call, identity deleted) is a system line, not evidence.
const Set<UiMessageType> _postTypes = {
  UiMessageType.channelPost,
  UiMessageType.text,
  UiMessageType.image,
  UiMessageType.video,
  UiMessageType.gif,
  UiMessageType.voiceMessage,
  UiMessageType.file,
};

/// The posts of a channel conversation that may be named as evidence,
/// newest first: posts by a sender (a system line carries none), not
/// deleted. Only owner and admins can post in a channel (§16.3), so these
/// are their posts. The id is the message id the report carries
/// (`UiMessage.id`, hex).
///
/// [withReference]: the ids (lower case) of the posts this device can name in
/// a report (`evidencePostIds` of `getChannelModerationInfo`) — the service
/// refuses a report with any other. `null`: not known, nothing is left out
/// and the service decides.
List<UiMessage> reportEvidenceCandidates(List<UiMessage> messages,
    {Set<String>? withReference}) {
  final posts = messages
      .where((m) =>
          !m.isDeleted &&
          m.senderNodeIdHex.isNotEmpty &&
          m.id.isNotEmpty &&
          _postTypes.contains(m.type) &&
          (withReference == null ||
              withReference.contains(m.id.toLowerCase())))
      .toList()
    ..sort((a, b) => b.timestamp.compareTo(a.timestamp));
  return posts;
}

/// Tick list of [candidates]. [selected] holds the ticked ids; a tap calls
/// [onToggle]. An unticked post cannot be ticked once
/// [kChannelReportMaxEvidence] are ticked.
class ReportEvidencePicker extends StatelessWidget {
  final List<UiMessage> candidates;
  final Set<String> selected;
  final void Function(String id, bool ticked) onToggle;

  const ReportEvidencePicker({
    super.key,
    required this.candidates,
    required this.selected,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final theme = Theme.of(context);
    final full = selected.length >= kChannelReportMaxEvidence;
    final enough = selected.length >= kChannelReportMinEvidence;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(locale.get('report_evidence_hint'),
                  style: theme.textTheme.titleSmall),
            ),
            Text(
              '${selected.length}/$kChannelReportMaxEvidence',
              key: const ValueKey('report_evidence_count'),
              style: theme.textTheme.labelMedium?.copyWith(
                color: enough
                    ? theme.colorScheme.primary
                    : theme.colorScheme.error,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        if (candidates.length < kChannelReportMinEvidence)
          // No report can come of fewer; say so instead of offering them.
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(locale.get('report_evidence_too_few'),
                style: theme.textTheme.bodySmall),
          )
        else
          SizedBox(
            height: 220,
            child: ListView.builder(
              itemCount: candidates.length,
              itemBuilder: (_, i) {
                final m = candidates[i];
                final ticked = selected.contains(m.id);
                return CheckboxListTile(
                  key: ValueKey('report_evidence_${m.id}'),
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  contentPadding: EdgeInsets.zero,
                  value: ticked,
                  onChanged: (!ticked && full)
                      ? null
                      : (v) => onToggle(m.id, v ?? false),
                  title: Text(
                    _label(m),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                  subtitle: Text(
                    df.formatConversationTime(m.timestamp, locale),
                    style: theme.textTheme.bodySmall,
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  /// What the reporter recognises the post by: its text, else the file
  /// name of its attachment; a bare attachment without either shows only
  /// its time (subtitle).
  static String _label(UiMessage m) {
    final text = m.text.trim();
    if (text.isNotEmpty) return text;
    return m.filename ?? '';
  }
}
