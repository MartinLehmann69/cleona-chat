// §13.0, §14.6.1 (S449 E-10 way a, E-12 K-1 b / K-2 a): the 24 words on a
// new device make it a further device — without a window and without the
// user's approval on the other device.
//
// On the new device the banner says where it stands: no recovery bundle
// found yet (the search goes on), waiting for the other device, the other
// device runs an earlier version and must be updated first, or the user has
// five devices already. Except in the last case it offers "Lock out other
// devices" — with a bundle the takeover and the immediate rotation (K-2 a),
// without one the recovery case of §13.2.2.
//
// On every own device it shows "New device ‹name› (platform) has joined"
// with "Lock out" until the user dismisses it (§14.6.1 step 4, §14.9.2).
//
// §13.3.4: identities this device removed (dismissable, marked as read
// locally), and copies of the bundle whose chains fork. D-107 (§14.6.3): a
// device whose keys another own device changed, and which found no key
// package for it, says it was offline too long and must be enrolled again.

import 'package:flutter/material.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/ui/date_format.dart' as df;

class EnrolmentBanner extends StatefulWidget {
  final ICleonaService service;
  const EnrolmentBanner({super.key, required this.service});

  @override
  State<EnrolmentBanner> createState() => _EnrolmentBannerState();
}

class _EnrolmentBannerState extends State<EnrolmentBanner> {
  ICleonaService get service => widget.service;

  @override
  Widget build(BuildContext context) {
    final view = service.enrolmentView;
    final locale = AppLocale.read(context);
    final theme = Theme.of(context);
    final String? text;
    // S398, lab B-4b note H-2: the new device notices that the other device
    // added it only at its next edge — one of them is the user opening the
    // app (§8.2, never on a timer). The banner says so: no clock, no
    // traffic, a text only.
    String? reopenHint;
    var offerLockOut = true;
    switch (view.phase) {
      case EnrolmentPhase.searching:
        text = locale.get('join_searching');
      case EnrolmentPhase.waiting:
        text = locale.get('join_waiting');
        reopenHint = locale.get('join_reopen_hint_waiting');
      case EnrolmentPhase.noWindow:
        // S449: the bundle is of an earlier 4.2 version (4.2.8/4.2.9).
        text = locale.get('join_update_other_first');
      case EnrolmentPhase.rejected:
        // S449: the living device refused — five devices already (§14.8).
        // Locking every other device out is no answer to that.
        text = locale.get('join_refused_at_cap_here');
        offerLockOut = false;
      case EnrolmentPhase.none:
      case EnrolmentPhase.recovering:
        text = null;
        offerLockOut = false;
    }
    final joined = view.joined;
    // §13.7: the search for the other identities of the words runs on after
    // the first bundle is decided — never ended automatically.
    final run = view.identityRunOpen;
    final fork = view.forkSeenAt != null;
    final retired = view.retired;
    // §14.6.3 (D-107): the keys changed on another own device, and this one
    // found no key package for it — it says so plainly instead of running
    // on silently. Nothing was deleted.
    final tooLong = view.offlineTooLong;
    if (text == null &&
        joined.isEmpty &&
        !run &&
        !fork &&
        retired.isEmpty &&
        !tooLong) {
      return const SizedBox.shrink();
    }
    final onBanner = theme.textTheme.bodyMedium
        ?.copyWith(color: theme.colorScheme.onSecondaryContainer);
    final small = theme.textTheme.bodySmall
        ?.copyWith(color: theme.colorScheme.onSecondaryContainer);
    final material = MaterialLocalizations.of(context);
    return Material(
      key: const Key('enrolment_banner'),
      color: theme.colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // §14.6.1 step 4: one line per joined device, each with its own
            // "Lock out" and its own dismiss.
            for (final j in joined)
              Row(
                key: Key('enrol_joined_${j.deviceIdHex}'),
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Text(
                        locale.tr('join_joined_notice', {
                          'name': j.deviceName,
                          'platform': j.platform,
                        }),
                        style: onBanner),
                  ),
                  TextButton(
                    key: Key('enrol_joined_lock_out_${j.deviceIdHex}'),
                    onPressed: () => _lockOutJoined(context, locale, j),
                    child: Text(locale.get('join_lock_out'),
                        style: TextStyle(color: theme.colorScheme.error)),
                  ),
                  IconButton(
                    key: Key('enrol_joined_seen_${j.deviceIdHex}'),
                    icon: const Icon(Icons.close),
                    tooltip: material.closeButtonTooltip,
                    onPressed: () =>
                        service.enrolmentJoinedSeen(j.deviceIdHex),
                  ),
                ],
              ),
            for (var i = 0; i < retired.length; i++)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                        locale.tr('identity_retired', {
                          'name': retired[i].name,
                          'date': df.formatDateNumeric(retired[i].at, locale),
                        }),
                        key: Key('identity_retired_$i'),
                        style: onBanner),
                  ),
                  if (i == 0)
                    IconButton(
                      key: const Key('identity_retired_dismiss'),
                      icon: const Icon(Icons.close),
                      tooltip: material.closeButtonTooltip,
                      onPressed: () => service.enrolmentRetiredSeen(),
                    ),
                ],
              ),
            if (tooLong)
              Text(locale.get('device_offline_too_long'),
                  key: const Key('device_offline_too_long'), style: onBanner),
            if (fork)
              Text(locale.get('bundle_fork_seen'),
                  key: const Key('bundle_fork_seen'), style: onBanner),
            if (text != null)
              Text(text, key: const Key('enrol_phase_text'), style: onBanner),
            if (run) ...[
              if (text != null) const SizedBox(height: 6),
              Text(
                  locale.tr('identity_run_found',
                      {'count': '${view.identityRunFound}'}),
                  key: const Key('identity_run_found'),
                  style: onBanner),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                children: [
                  TextButton(
                    key: const Key('identity_run_name_index'),
                    onPressed: () => _nameIndex(context, locale),
                    child: Text(locale.get('identity_run_name_index')),
                  ),
                  TextButton(
                    key: const Key('identity_run_end'),
                    onPressed: () => service.identityRunEnd(),
                    child: Text(locale.get('identity_run_end')),
                  ),
                ],
              ),
            ],
            if (reopenHint != null) ...[
              const SizedBox(height: 4),
              Text(reopenHint,
                  key: const Key('enrol_reopen_hint'), style: small),
            ],
            if (offerLockOut)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const Key('enrol_recover_now'),
                  onPressed: () => _confirmLockOutOthers(context, locale),
                  child: Text(locale.get('join_lock_out_others')),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// K-2 a: "Lock out other devices" from the new device — with a bundle the
  /// takeover and the immediate rotation, without one §13.2.2.
  Future<void> _confirmLockOutOthers(
      BuildContext context, AppLocale locale) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('join_lock_out_others')),
        content: SingleChildScrollView(
          child: Text(locale.get('join_lock_out_others_warning')),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(locale.get('cancel'))),
          FilledButton(
              key: const Key('enrol_recover_confirm'),
              style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(locale.get('join_lock_out_others'))),
        ],
      ),
    );
    if (ok == true) await service.enrolmentRecoverNow();
  }

  /// §14.9.2: "Lock out" on the joined-device notice — the same lock-out as
  /// in the device list (§14.4); the notice ends with it.
  Future<void> _lockOutJoined(
      BuildContext context, AppLocale locale, EnrolmentJoinedView j) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('join_lock_out')),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(locale.tr('device_revoke_confirm', {'name': j.deviceName})),
              const SizedBox(height: 12),
              // The limit of the lock-out: the 24 words stay valid (§14.10,
              // §14.4, D-158).
              Text(locale.get('device_revoke_words_limit')),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(locale.get('cancel'))),
          FilledButton(
              key: const Key('enrol_joined_lock_out_confirm'),
              style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(locale.get('join_lock_out'))),
        ],
      ),
    );
    if (ok != true) return;
    final started = await service.revokeDevice(j.deviceIdHex);
    if (!mounted) return;
    // R-6: the lock-out did not begin — a device of the set names no signing
    // key. Said plainly instead of a silent no-op (as in the device list).
    if (!started) {
      ScaffoldMessenger.of(this.context).showSnackBar(SnackBar(
          content: Text(locale.get('device_revoke_not_started'))));
    }
  }

  /// §13.7, §13.2.2: the user names the index of an identity they had.
  Future<void> _nameIndex(BuildContext context, AppLocale locale) async {
    final controller = TextEditingController();
    final index = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('identity_run_name_index')),
        content: TextField(
          key: const Key('identity_run_index_field'),
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
              helperText: locale.get('identity_run_name_index_hint'),
              helperMaxLines: 3),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(locale.get('cancel'))),
          FilledButton(
              key: const Key('identity_run_index_confirm'),
              onPressed: () =>
                  Navigator.pop(ctx, int.tryParse(controller.text.trim())),
              child: Text(locale.get('ok'))),
        ],
      ),
    );
    controller.dispose();
    if (index != null) await service.identityRunNameIndex(index);
  }
}
