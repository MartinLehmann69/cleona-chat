// V4.2 §14.4, §14.6.3, §24.4.5 (S422) — what the interface shows of the
// initial reconciliation of own devices and of a lock-out:
//
//   * [LockedOutNotice] — this device was locked out by the user's other
//     devices and removed every identity on itself ("the interface says why");
//   * [ReconcileRunningBar] — "reconciling state" while a fetch is open;
//   * [OlderHistoryNotice] — the box at the top of a chat that names the
//     older history held elsewhere (count, size, way of transfer) with the
//     button "Fetch full history": held by an own device (§14.6.3), by a
//     contact or by the members of a group after a recovery (§13.5.2); also
//     the attachments as one transfer and records that were too large;
//   * [showReconcileAttachmentsConsent] — the consent for this one transfer
//     (number of files and size, §24.4.5) before the attachments are asked.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:cleona/core/i18n/app_locale.dart';

/// A size as the chat shows file sizes (B, KB, MB).
String reconcileSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// §14.4: the notice on a locked-out device, with a dismiss button.
class LockedOutNotice extends StatelessWidget {
  final VoidCallback onDismiss;
  const LockedOutNotice({super.key, required this.onDismiss});

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Text(locale.get('device_locked_out_self'),
                key: const Key('device_locked_out_self')),
          ),
          IconButton(
            key: const Key('device_locked_out_self_dismiss'),
            icon: const Icon(Icons.close),
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            onPressed: onDismiss,
          ),
        ],
      ),
    );
  }
}

/// §14.6.3 "reconciling state": a bar above the conversation list.
class ReconcileRunningBar extends StatelessWidget {
  const ReconcileRunningBar({super.key});

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const Key('reconcile_running'),
      width: double.infinity,
      color: scheme.secondaryContainer,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(children: [
        const SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2)),
        const SizedBox(width: 12),
        Expanded(
          child: Text(locale.get('reconcile_running'),
              style: TextStyle(color: scheme.onSecondaryContainer)),
        ),
      ]),
    );
  }
}

/// The remaining time [left] as `m:ss`.
String olderHistoryWait(Duration left) {
  final s = left.inSeconds < 0 ? 0 : left.inSeconds;
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

/// The box at the top of one chat that names its older history held
/// elsewhere, as `reconcileView['olderHistory']` names it per conversation:
/// `holder` (`own_device` §14.6.3, `contact` or `group` §13.5.2), `name`
/// (the own device or the contact), `members` (group), `count`, `bytes`,
/// `held`, `way`, `availableAtMs` (wall clock; the button is greyed out with
/// the remaining time until then, §13.5.4), `tooLarge`, `files`, `fileBytes`,
/// `filesHeld`, `filesWay`.
class OlderHistoryNotice extends StatefulWidget {
  final Map<String, dynamic> entry;
  final VoidCallback onFetchHistory;
  final VoidCallback onFetchAttachments;

  const OlderHistoryNotice({
    super.key,
    required this.entry,
    required this.onFetchHistory,
    required this.onFetchAttachments,
  });

  @override
  State<OlderHistoryNotice> createState() => _OlderHistoryNoticeState();
}

class _OlderHistoryNoticeState extends State<OlderHistoryNotice> {
  Timer? _tick;

  int get _availableAtMs => (widget.entry['availableAtMs'] as int?) ?? 0;

  Duration get _left => Duration(
      milliseconds: _availableAtMs - DateTime.now().millisecondsSinceEpoch);

  /// While the button is barred, the remaining time is redrawn each second;
  /// the timer ends when it is free. Only the screen — nothing is sent.
  void _arm() {
    _tick?.cancel();
    _tick = null;
    if (_left <= Duration.zero) return;
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() {});
      if (_left <= Duration.zero) {
        _tick?.cancel();
        _tick = null;
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _arm();
  }

  @override
  void didUpdateWidget(OlderHistoryNotice old) {
    super.didUpdateWidget(old);
    if (old.entry['availableAtMs'] != widget.entry['availableAtMs']) _arm();
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  String _historyText(AppLocale locale) {
    final e = widget.entry;
    final count = '${(e['count'] as int?) ?? 0}';
    final size = reconcileSize((e['bytes'] as int?) ?? 0);
    final name = '${e['name'] ?? ''}';
    return switch (e['holder']) {
      'contact' => locale.tr('older_history_contact',
          {'name': name, 'count': count, 'size': size}),
      'group' => locale.tr('older_history_group',
          {'members': '${e['members'] ?? 0}', 'count': count, 'size': size}),
      _ => locale.tr('older_history_own_device',
          {'device': name, 'count': count, 'size': size}),
    };
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final theme = Theme.of(context);
    final e = widget.entry;
    final count = (e['count'] as int?) ?? 0;
    final held = (e['held'] as int?) ?? 0;
    final files = (e['files'] as int?) ?? 0;
    final filesHeld = (e['filesHeld'] as int?) ?? 0;
    final tooLarge = (e['tooLarge'] as int?) ?? 0;
    final direct = e['way'] == 'direct';
    final history = count > held;
    final attachments = files > filesHeld;
    final left = _left;
    final barred = left > Duration.zero;
    return Card(
      key: const Key('older_history_notice'),
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (history) ...[
              Text(
                _historyText(locale),
                key: const Key('older_history_text'),
              ),
              const SizedBox(height: 4),
              Text(
                locale.get(direct
                    ? 'reconcile_way_direct'
                    : 'reconcile_way_post_box'),
                key: const Key('older_history_way'),
                style: theme.textTheme.bodySmall,
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const Key('older_history_fetch'),
                  // Greyed out with the remaining time while §13.5.4 bars a
                  // new request to that contact (S445 E-13).
                  onPressed: barred ? null : widget.onFetchHistory,
                  child: Text(barred
                      ? locale.tr('older_history_fetch_in',
                          {'time': olderHistoryWait(left)})
                      : locale.get('reconcile_history_fetch')),
                ),
              ),
            ],
            if (attachments) ...[
              Text(
                locale.tr('reconcile_attachments_count', {
                  'count': '$files',
                  'size': reconcileSize((e['fileBytes'] as int?) ?? 0),
                }),
                key: const Key('attachments_text'),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const Key('reconcile_attachments_fetch'),
                  onPressed: widget.onFetchAttachments,
                  child: Text(locale.get('reconcile_attachments_fetch')),
                ),
              ),
            ],
            if (tooLarge > 0)
              Text(
                locale.tr('reconcile_too_large', {'count': '$tooLarge'}),
                key: const Key('too_large_text'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
          ],
        ),
      ),
    );
  }
}

/// §24.4.5: the consent for this one transfer — `true` when the user agreed.
Future<bool> showReconcileAttachmentsConsent(
    BuildContext context, Map<String, dynamic> entry) async {
  final locale = AppLocale.read(context);
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      key: const Key('reconcile_attachments_consent'),
      content: Text(locale.tr('reconcile_attachments_consent', {
        'count': '${entry['files'] ?? 0}',
        'size': reconcileSize((entry['fileBytes'] as int?) ?? 0),
        'device': '${entry['name'] ?? ''}',
      })),
      actions: [
        TextButton(
          key: const Key('reconcile_attachments_consent_no'),
          onPressed: () => Navigator.of(ctx).pop(false),
          child: Text(locale.get('cancel')),
        ),
        FilledButton(
          key: const Key('reconcile_attachments_consent_yes'),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text(locale.get('reconcile_attachments_fetch')),
        ),
      ],
    ),
  );
  return ok == true;
}
