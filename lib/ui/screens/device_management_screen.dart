import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:collection/collection.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/main.dart' show CleonaAppState;
import 'package:cleona/ui/components/app_screenshot_button.dart';
import 'package:cleona/ui/screens/settings_screen.dart' show recoveryBundleText;
import 'package:cleona/ui/date_format.dart' as df;

/// Device Management Screen (§26) — list, rename, revoke twin devices.
/// §7.1 LD-9/LD-10/LD-11: Cert-Status, Renewal, Kopplung.
class DeviceManagementScreen extends StatefulWidget {
  final ICleonaService service;
  const DeviceManagementScreen({super.key, required this.service});

  @override
  State<DeviceManagementScreen> createState() => _DeviceManagementScreenState();
}

class _DeviceManagementScreenState extends State<DeviceManagementScreen> {
  List<DeviceRecord> _devices = [];
  String _localDeviceId = '';

  /// The answer to "Re-key identity" is still owed (S472-N29): the button is
  /// locked, so that a second press does not start a second request.
  bool _rotating = false;

  /// The answer to "Lock out" is still owed (S472-NEU-14): no second
  /// request, and the buttons say that one is running.
  bool _lockingOut = false;

  /// §7.5: redraws the "time remaining" text on any pending rotation-approval
  /// card every second. Purely a display tick — [CleonaAppState] owns the
  /// actual pending-request state (see [_ticker]'s doc for why this screen
  /// does not also subscribe to the raw service callbacks).
  Timer? _ticker;

  /// The holder of the service's single `onStateChanged` slot before this
  /// screen opened — on the desktop the app's `notifyListeners`
  /// (`main.dart`). Chained while the screen is open and given back in
  /// [dispose]; without that the home screen stops redrawing after one
  /// visit here (S398, lab B-4b, finding B-1). Same pattern as
  /// `connection_sheet.dart`.
  void Function()? _previousOnStateChanged;

  @override
  void initState() {
    super.initState();
    _refresh();
    _previousOnStateChanged = widget.service.onStateChanged;
    widget.service.onStateChanged = () {
      _previousOnStateChanged?.call();
      if (mounted) _refresh();
    };
    // §7.1 LD-2 / §7.5: this screen reads the pending-pairing /
    // pending-rotation-approval lists from [CleonaAppState] (via
    // `context.watch` in build()) rather than subscribing to
    // `widget.service.onDevicePairRequest` / `onRotationApprovalRequest`
    // directly — those are single-slot callback fields already claimed by
    // [CleonaAppState] in main.dart (so the live global dialog keeps working
    // whether or not this screen happens to be open); a second assignment
    // here would silently steal the slot back while this screen is mounted.
    // A refresh on open still catches up in case this screen is opened long
    // after the last event fired, with no live event to trigger a redraw.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) context.read<CleonaAppState>().refreshPendingSecurityRequests();
    });
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    widget.service.onStateChanged = _previousOnStateChanged;
    _ticker?.cancel();
    super.dispose();
  }

  /// D-99 (§14.9.2): the devices of the user over all identities.
  UserDevicesView get _userDevices => widget.service.userDevices;

  UserDeviceView? _viewOf(DeviceRecord d) => _userDevices.devices
      .firstWhereOrNull((v) => v.deviceIds.contains(d.deviceId));

  /// Which identities [v] does not carry yet, and why (§14.9.2): waiting for
  /// its identity list, or an earlier version (§14.7 Type 23).
  Widget? _lacksHint(BuildContext context, UserDeviceView? v) {
    if (v == null || v.lacks.isEmpty) return null;
    final locale = AppLocale.read(context);
    final theme = Theme.of(context);
    final why = locale.get(
        v.sentList ? 'device_lacks_waiting' : 'device_lacks_older_version');
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Text(
        '${locale.tr('device_lacks_identities', {'names': v.lacks.join(', ')})} — $why',
        style: theme.textTheme.bodySmall
            ?.copyWith(color: theme.colorScheme.error),
      ),
    );
  }

  void _refresh() {
    setState(() {
      _devices = widget.service.devices;
      _localDeviceId = widget.service.localDeviceId;
      _devices.sort((a, b) {
        if (a.deviceId == _localDeviceId) return -1;
        if (b.deviceId == _localDeviceId) return 1;
        return b.lastSeen.compareTo(a.lastSeen);
      });
    });
  }

  IconData _platformIcon(String platform) {
    switch (platform) {
      case 'android': return Icons.phone_android;
      case 'ios': return Icons.phone_iphone;
      case 'linux': return Icons.computer;
      case 'windows': return Icons.desktop_windows;
      case 'macos': return Icons.laptop_mac;
      default: return Icons.devices;
    }
  }

  String _formatLastSeen(BuildContext context, DeviceRecord device) {
    final locale = AppLocale.read(context);
    if (device.deviceId == _localDeviceId) {
      return locale.get('device_online');
    }
    final diff = DateTime.now().difference(device.lastSeen);
    if (diff.inMinutes < 2) return locale.get('device_online');
    if (diff.inMinutes < 60) {
      return locale.tr('device_last_seen_minutes', {'minutes': '${diff.inMinutes}'});
    }
    if (diff.inHours < 24) {
      return locale.tr('device_last_seen_hours', {'hours': '${diff.inHours}'});
    }
    return locale.tr('device_last_seen_days', {'days': '${diff.inDays}'});
  }

  String _formatSince(BuildContext context, DateTime date) {
    final locale = AppLocale.read(context);
    return locale.tr('device_since', {'date': df.formatDateNumeric(date, locale)});
  }

  void _showRenameDialog(DeviceRecord device) {
    final locale = AppLocale.read(context);
    final controller = TextEditingController(text: device.deviceName);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('device_rename_title')),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(
            labelText: locale.get('device_name_label'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(locale.get('cancel')),
          ),
          FilledButton(
            onPressed: () {
              final newName = controller.text.trim();
              if (newName.isNotEmpty && newName != device.deviceName) {
                widget.service.renameDevice(device.deviceId, newName);
              }
              Navigator.of(ctx).pop();
              _refresh();
            },
            child: Text(locale.get('save')),
          ),
        ],
      ),
    );
  }

  void _showRevokeDialog(DeviceRecord device) {
    if (_rotating || _lockingOut) return;
    final locale = AppLocale.read(context);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('device_revoke_title')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(locale.tr('device_revoke_confirm', {
              'name': device.deviceName,
            })),
            const SizedBox(height: 12),
            // Names the limit of the lock-out: the 24 words stay valid
            // (§14.10, §14.4, D-158, Q6).
            Text(locale.get('device_revoke_words_limit')),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(locale.get('cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () async {
              final messenger = ScaffoldMessenger.of(context);
              Navigator.of(ctx).pop();
              setState(() => _lockingOut = true);
              final bool started;
              try {
                started = await widget.service.revokeDevice(device.deviceId);
              } finally {
                if (mounted) setState(() => _lockingOut = false);
              }
              if (!mounted) return;
              // R-6: the lock-out did not begin — a device of the set names
              // no signing key, so no co-signing round can be opened. Said
              // plainly instead of a silent no-op.
              if (!started) {
                messenger.showSnackBar(SnackBar(
                    content:
                        Text(locale.get('device_revoke_not_started'))));
              }
              _refresh();
            },
            child: Text(locale.get('device_revoke_button')),
          ),
        ],
      ),
    );
  }

  void _showKeyRotationDialog() {
    final locale = AppLocale.read(context);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(Icons.warning_amber_rounded,
            color: Theme.of(ctx).colorScheme.error, size: 48),
        title: Text(locale.get('device_key_rotation_title')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(locale.get('device_key_rotation_warning')),
            const SizedBox(height: 16),
            Text(locale.get('device_key_rotation_irreversible'),
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: Theme.of(ctx).colorScheme.error,
                )),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(locale.get('cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () {
              Navigator.of(ctx).pop();
              _showKeyRotationConfirmDialog();
            },
            child: Text(locale.get('device_key_rotation_continue')),
          ),
        ],
      ),
    );
  }

  void _showKeyRotationConfirmDialog() {
    final locale = AppLocale.read(context);
    final controller = TextEditingController();
    final confirmWord = locale.get('device_key_rotation_confirm_word');
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(locale.get('device_key_rotation_confirm_title')),
          content: SingleChildScrollView(
           child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // §4.5.4 (E-A12, E-A3): after the rotation the 24 words alone
              // restore superseded keys — the recovery bundle is required;
              // standing invitations are revoked.
              Text(locale.get('device_key_rotation_bundle_required')),
              const SizedBox(height: 12),
              Text(locale.tr('device_key_rotation_type_confirm', {
                'word': confirmWord,
              })),
              const SizedBox(height: 16),
              TextField(
                controller: controller,
                autofocus: true,
                onChanged: (_) => setDialogState(() {}),
                decoration: InputDecoration(
                  hintText: confirmWord,
                ),
              ),
            ],
           ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(locale.get('cancel')),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(ctx).colorScheme.error,
              ),
              onPressed: controller.text.trim().toUpperCase() == confirmWord.toUpperCase()
                  ? () async {
                      final messenger = ScaffoldMessenger.of(context);
                      Navigator.of(ctx).pop();
                      setState(() => _rotating = true);
                      final KeyRotationResult r;
                      try {
                        r = await widget.service.rotateIdentityKeys();
                      } finally {
                        if (mounted) setState(() => _rotating = false);
                      }
                      if (!mounted) return;
                      final text = switch (r.outcome) {
                        KeyRotationOutcome.rotated =>
                          locale.get('device_key_rotation_started'),
                        KeyRotationOutcome.waitsForDevices => locale.tr(
                            'device_lockout_quorum',
                            {'need': '${r.need}', 'have': '${r.have}'}),
                        KeyRotationOutcome.notStarted =>
                          locale.get('sys_action_failed'),
                        KeyRotationOutcome.unknown => null,
                      };
                      if (text != null) {
                        messenger.showSnackBar(SnackBar(content: Text(text)));
                      }
                      _refresh();
                    }
                  : null,
              child: Text(locale.get('device_key_rotation_execute')),
            ),
          ],
        ),
      ),
    );
  }

  /// §14.6.1, §14.9.2 (S449 E-10 way a): "Add another device" — nothing is
  /// opened or approved here: the user enters the 24 words on the new
  /// device, and a device of the set adds it by itself. The section only
  /// says so. There is no primary device (§14.4).
  Widget _buildEnrolmentSection(BuildContext context) {
    final locale = AppLocale.read(context);
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.devices_other, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(locale.get('join_add_device_title'),
                    style: theme.textTheme.titleSmall),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            locale.get('join_add_device_hint'),
            key: const Key('join_add_device_hint'),
            style: theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  /// §7.5: persistent list of rotation-approval requests still waiting for a
  /// decision — the catch-up counterpart to the live dialog in
  /// [showRotationApprovalDialog].
  Widget _buildPendingRotationSection(BuildContext context, CleonaAppState appState) {
    final pending = appState.pendingRotationApprovals;
    if (pending.isEmpty) return const SizedBox.shrink();
    final locale = AppLocale.read(context);
    final theme = Theme.of(context);
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(locale.get('device_rotation_approval_section_title'),
              style: theme.textTheme.titleSmall),
          const SizedBox(height: 8),
          for (final entry in pending)
            Builder(builder: (context) {
              final hashHex = entry['rotationHashHex'] as String;
              final requesterHex = entry['requestingDeviceIdHex'] as String;
              // S422: no clock — a daemon of this version sends no
              // `expiresAtMs`; the request waits for the decision.
              final expiresAtMs = entry['expiresAtMs'] as int?;
              final remainingMs =
                  expiresAtMs == null ? 1 : expiresAtMs - nowMs;
              final expired = remainingMs <= 0;
              final totalSeconds = remainingMs > 0 ? remainingMs ~/ 1000 : 0;
              final timeLabel = '${totalSeconds ~/ 60}:'
                  '${(totalSeconds % 60).toString().padLeft(2, '0')}';
              final requesterName = _devices
                  .where((d) =>
                      d.deviceId == requesterHex ||
                      d.deviceNodeIdHex == requesterHex)
                  .map((d) => d.deviceName)
                  .firstOrNull;

              return Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(locale.get('device_rotation_approval_requester_label'),
                          style: theme.textTheme.labelSmall),
                      Text(
                        requesterName != null
                            ? '$requesterName (${requesterHex.substring(0, 12)}…)'
                            : requesterHex,
                        style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                      ),
                      const SizedBox(height: 4),
                      if (expiresAtMs != null)
                      Text(
                        expired
                            ? locale.get('device_rotation_approval_expired')
                            : locale.tr('device_rotation_approval_remaining',
                                {'time': timeLabel}),
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: expired
                              ? theme.colorScheme.error
                              : theme.colorScheme.onSurface,
                        ),
                      ),
                      if (!expired) ...[
                        const SizedBox(height: 8),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            TextButton(
                              onPressed: () async {
                                final ok = await widget.service.rejectRotation(hashHex);
                                if (!context.mounted) return;
                                await context.read<CleonaAppState>().refreshPendingSecurityRequests();
                                if (!context.mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                                  content: Text(locale.get(ok
                                      ? 'device_rotation_approval_rejected_snack'
                                      : 'device_rotation_approval_failed_snack')),
                                ));
                              },
                              child: Text(locale.get('reject')),
                            ),
                            const SizedBox(width: 8),
                            FilledButton(
                              onPressed: () async {
                                final ok = await widget.service.approveRotation(hashHex);
                                if (!context.mounted) return;
                                await context.read<CleonaAppState>().refreshPendingSecurityRequests();
                                if (!context.mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                                  content: Text(locale.get(ok
                                      ? 'device_rotation_approval_approved_snack'
                                      : 'device_rotation_approval_failed_snack')),
                                ));
                              },
                              child: Text(locale.get('accept')),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              );
            }),
        ],
      ),
    );
  }

  /// §24.4.3 — transitional state of running and just-finished lockouts.
  ///
  /// The cards stand BEFORE the device list and not in it: the locked-out
  /// device has already disappeared from `devices` — exactly why
  /// `LockoutTransition` records its name itself
  /// (cleona_service_lockout.dart:80-82). A row in the list would have
  /// no anchor any more.
  ///
  /// It is read on every `build` directly from the service, not
  /// cached in [_refresh]: [_ticker] (1 s) and `onStateChanged`
  /// trigger the rebuild anyway, and a second copy in the state could
  /// diverge from [_devices].
  Widget _buildLockoutSection(BuildContext context) {
    final locale = AppLocale.read(context);
    final theme = Theme.of(context);
    final lockouts = widget.service.deviceLockouts;
    // §14.9.2 "Quorum" (S422): a lock-out waiting for the other devices.
    final round = widget.service.coSignRoundView;
    if (lockouts.isEmpty && round == null) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (round != null)
          Card(
            key: const Key('co_sign_round'),
            margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [
                    Icon(Icons.how_to_reg, size: 24, color: theme.colorScheme.error),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        (round['deviceName'] as String?) ?? '',
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                  ]),
                  const SizedBox(height: 8),
                  Text(
                    locale.tr('device_lockout_quorum', {
                      'need': '${round['need']}',
                      'have': '${round['have']}',
                    }),
                    key: const Key('co_sign_quorum'),
                  ),
                  if (round['lockOut'] == true &&
                      (round['missing'] as List?)?.isNotEmpty == true) ...[
                    const SizedBox(height: 8),
                    Text(
                      locale.tr('device_lockout_no_quorum', {
                        'device': (round['missing'] as List).join(', '),
                      }),
                      key: const Key('co_sign_missing'),
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      key: const Key('co_sign_cancel'),
                      onPressed: () => widget.service.cancelCoSign(),
                      child: Text(locale.get('cancel')),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ...lockouts.map((l) {
          final name = (l['deviceName'] as String?) ?? '';
          final total = (l['total'] as int?) ?? 0;
          final open = (l['stillOpen'] as int?) ?? 0;
          final notSent = (l['notSent'] as int?) ?? 0;
          final closed = (l['closed'] as bool?) ?? false;
          final startedAtMs = (l['startedAtMs'] as int?) ?? 0;
          final deadlineMs = (l['deadlineMs'] as int?) ?? 0;
          // §14.4: the deadline stands as a point in time in the record, not as a number
          // of days. Computing it back here keeps the display on the
          // SAME quantity with which the daemon closes; a hard-coded
          // 14 would silently diverge as soon as
          // `_lockoutDeadlineDays` changes.
          final days = deadlineMs > startedAtMs
              ? ((deadlineMs - startedAtMs) / 86400000).round()
              : 0;
          final String status;
          if (!closed) {
            status = locale.tr('device_lockout_transition',
                {'open': '$open', 'total': '$total'});
          } else if (l['closeReason'] == 'allInformed') {
            status = locale
                .tr('device_lockout_closed_informed', {'total': '$total'});
          } else {
            status = locale.tr('device_lockout_closed_deadline',
                {'days': '$days', 'open': '$open'});
          }
          return Card(
            margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(closed ? Icons.lock : Icons.lock_clock,
                          size: 24, color: theme.colorScheme.error),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(name,
                            style: theme.textTheme.titleMedium,
                            overflow: TextOverflow.ellipsis),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(status, style: theme.textTheme.bodyMedium),
                  if (!closed && total > 0) ...[
                    const SizedBox(height: 8),
                    LinearProgressIndicator(
                      value: (total - open) / total,
                    ),
                  ],
                  // Shown separately, because "open" and "not sent"
                  // are not the same — the data side keeps them
                  // explicitly separate, so that "3 of 47 open" is not read as
                  // "3 of 47 failed"
                  // (cleona_service_lockout.dart:94-98).
                  if (!closed && notSent > 0) ...[
                    const SizedBox(height: 6),
                    Text(
                      locale
                          .tr('device_lockout_not_sent', {'count': '$notSent'}),
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  const SizedBox(height: 8),
                  // §24.4.3: without this sentence the case reads like silent
                  // loss — whoever then writes to the old address waits
                  // for a receipt that never comes.
                  Text(
                    locale.get('device_lockout_old_address_hint'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.textTheme.bodySmall?.color?.withValues(
                          alpha: 0.75),
                    ),
                  ),
                ],
              ),
            ),
          );
        }),
        const Divider(height: 24),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final theme = Theme.of(context);
    final appState = context.watch<CleonaAppState>();

    return Scaffold(
      appBar: AppBar(
          title: Text(locale.get('device_management_title')),
          actions: const [AppScreenshotButton()]),
      // Working rule #6 (Android edge-to-edge): `top: false`, because the
      // AppBar at the top is already safe; at the bottom the gesture/nav bar
      // otherwise eats the last list entry.
      body: SafeArea(
        top: false,
        child: ListView(
          children: [
            const SizedBox(height: 8),

            _buildPendingRotationSection(context, appState),
            _buildLockoutSection(context),
            if (appState.pendingRotationApprovals.isNotEmpty)
              const Divider(height: 24),

            // Device list
            ..._devices.map((device) {
              final isThis = device.deviceId == _localDeviceId;
              return Card(
                margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(_platformIcon(device.platform), size: 32),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        device.deviceName,
                                        style: theme.textTheme.titleMedium,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    if (isThis) ...[
                                      const SizedBox(width: 8),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 8, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: theme.colorScheme.primaryContainer,
                                          borderRadius: BorderRadius.circular(12),
                                        ),
                                        child: Text(
                                          locale.get('device_this_device'),
                                          style: theme.textTheme.labelSmall?.copyWith(
                                            color: theme.colorScheme.onPrimaryContainer,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  _formatLastSeen(context, device),
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: isThis || DateTime.now().difference(device.lastSeen).inMinutes < 2
                                        ? Colors.green
                                        : theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _formatSince(context, device.firstSeen),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      Text(
                        'ID: ${device.deviceId.substring(0, 16)}...',
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          fontSize: 13,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      ?_lacksHint(context, _viewOf(device)),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          TextButton.icon(
                            onPressed: () => _showRenameDialog(device),
                            icon: const Icon(Icons.edit, size: 16),
                            label: Text(locale.get('device_rename_button')),
                          ),
                          if (!isThis) ...[
                            const SizedBox(width: 8),
                            TextButton.icon(
                              onPressed: _rotating || _lockingOut
                                  ? null
                                  : () => _showRevokeDialog(device),
                              icon: _lockingOut
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2))
                                  : Icon(Icons.logout, size: 16,
                                      color: theme.colorScheme.error),
                              label: Text(
                                locale.get('device_revoke_button'),
                                style: TextStyle(color: theme.colorScheme.error),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              );
            }),

            // D-99 (§14.9.2): a device of the user that this identity's set
            // does not name yet.
            for (final v in _userDevices.devices)
              if (!_devices.any((d) => v.deviceIds.contains(d.deviceId)))
                Card(
                  margin:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  child: ListTile(
                    leading: Icon(_platformIcon(v.platform), size: 32),
                    title: Text(v.deviceName),
                    subtitle: _lacksHint(context, v),
                  ),
                ),

            if (_devices.isEmpty)
              Padding(
                padding: const EdgeInsets.all(32),
                child: Center(
                  child: Text(locale.get('device_no_devices'),
                      style: theme.textTheme.bodyLarge),
                ),
              ),

            // §14.6.1 (S449 way a): add another device over the 24 words
            const Divider(height: 32),
            _buildEnrolmentSection(context),

            // D-99 (§14.9.2, §13.3.4): the backup in the network, one line
            // per identity.
            const Divider(height: 32),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(locale.get('recovery_bundle_title'),
                  style: theme.textTheme.titleSmall),
            ),
            for (final b in _userDevices.backups)
              Builder(builder: (context) {
                final t = recoveryBundleText(locale, b.validUntil);
                return ListTile(
                  dense: true,
                  leading: Icon(Icons.cloud_done_outlined,
                      color: t.warn
                          ? theme.colorScheme.error
                          : theme.colorScheme.onSurfaceVariant),
                  title: Text('${b.name}: ${t.text}',
                      style: t.warn
                          ? TextStyle(color: theme.colorScheme.error)
                          : null),
                );
              }),

            // Key Rotation section
            const Divider(height: 32),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.warning_amber_rounded,
                          color: theme.colorScheme.error),
                      const SizedBox(width: 8),
                      Text(
                        locale.get('device_lost_stolen'),
                        style: theme.textTheme.titleSmall,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: _rotating || _lockingOut
                        ? null
                        : _showKeyRotationDialog,
                    icon: _rotating
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : Icon(Icons.vpn_key, color: theme.colorScheme.error),
                    label: Text(
                      locale.get('device_key_rotation_button'),
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                    style: OutlinedButton.styleFrom(
                      side: BorderSide(color: theme.colorScheme.error),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    locale.get('device_key_rotation_hint'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 32),
          ],
        ),
      ),
    );
  }
}
