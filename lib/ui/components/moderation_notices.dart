/// Moderation notices of the UI (moderation building block B13, part 1;
/// v4_2 §16.3 "Publisher registration", §16.4 "Bad-badge escalation",
/// "Verdict", "Limit of enforcement", §16.5 "Age from attestations").
///
/// Three pieces, each showing only what the service delivers today:
///   * [ModerationRegistrationTile] — "registered since …, effective from
///     …" under the over-18 toggle (the identity screen);
///   * [ChannelBadgeNotice] — the bad badge of a channel, stages 1–3
///     ("never hidden": stages 1–2 a warning, stage 3 a clearly visible
///     notice);
///   * [ChannelTombstoneNotice] — the channel was deleted by a moderation
///     procedure.
///
/// The texts come from pure functions ([registrationStatusKey],
/// [badgeLabelKey]) so that a smoke checks the mapping without a widget.
library;

import 'package:flutter/material.dart';

import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/service/moderation_registration_info.dart';
import 'package:cleona/ui/date_format.dart' as df;

/// Whether the role registration is attached to the network. While it was
/// not (owner S443 E-2), switching on "over 18" created no registration and
/// the tile could only ever say "not registered" — so the identity screen
/// hid it (owner S444 E-9, F-16 b). Attached with S444 K5
/// (`registrationAtEvent`).
const bool kModerationRegistrationAttached = true;

/// The i18n key of the registration line for [state].
String registrationStatusKey(ModerationRegistrationState state) =>
    switch (state) {
      ModerationRegistrationState.none => 'mod_registration_none',
      ModerationRegistrationState.unconfirmed => 'mod_registration_unconfirmed',
      ModerationRegistrationState.aging => 'mod_registration_aging',
      ModerationRegistrationState.effective => 'mod_registration_effective',
      ModerationRegistrationState.lapsed => 'mod_registration_lapsed',
    };

/// The registration line with its dates filled in; [formatInstant] renders
/// an instant in the user's local time and language.
String registrationStatusText(ModerationRegistrationInfo info,
    AppLocale locale, String Function(DateTime) formatInstant) {
  final key = registrationStatusKey(info.state);
  final since = info.since;
  final effective = info.effectiveFrom;
  if (since == null || effective == null) return locale.get(key);
  return locale.tr(key, {
    'since': formatInstant(since),
    'effective': formatInstant(effective),
  });
}

/// Date and time of [at] in local time, in the app's language — the live
/// network counts days, the beta network minutes (§16.4 "Beta network"),
/// so the time is shown too.
String formatModerationInstant(DateTime at, AppLocale locale) =>
    df.formatDateTimeNumeric(at.toLocal(), locale);

/// The registration state of this identity's role pseudonym, read once per
/// [refreshToken] change from the service.
class ModerationRegistrationTile extends StatefulWidget {
  final Future<ModerationRegistrationInfo> Function() load;

  /// Changes whenever the over-18 toggle changes — the tile reads anew.
  final Object? refreshToken;

  const ModerationRegistrationTile(
      {super.key, required this.load, this.refreshToken});

  @override
  State<ModerationRegistrationTile> createState() =>
      _ModerationRegistrationTileState();
}

class _ModerationRegistrationTileState
    extends State<ModerationRegistrationTile> {
  late Future<ModerationRegistrationInfo> _info = widget.load();

  @override
  void didUpdateWidget(ModerationRegistrationTile old) {
    super.didUpdateWidget(old);
    if (old.refreshToken != widget.refreshToken) _info = widget.load();
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    return FutureBuilder<ModerationRegistrationInfo>(
      future: _info,
      builder: (context, snap) {
        final info = snap.data;
        return ListTile(
          leading: Icon(_iconOf(info?.state)),
          title: Text(locale.get('mod_registration_title')),
          subtitle: info == null
              ? null
              : Text(registrationStatusText(info, locale,
                  (at) => formatModerationInstant(at, locale))),
        );
      },
    );
  }

  static IconData _iconOf(ModerationRegistrationState? s) => switch (s) {
        ModerationRegistrationState.effective => Icons.verified_user,
        ModerationRegistrationState.aging ||
        ModerationRegistrationState.unconfirmed =>
          Icons.hourglass_bottom,
        ModerationRegistrationState.lapsed => Icons.event_busy,
        _ => Icons.how_to_reg,
      };
}

/// The label key of bad-badge stage [level] (§16.4 table: 1 "content
/// questionable", 2 "repeatedly misleading", 3 permanent); `null` for 0.
String? badgeLabelKey(int level) => switch (level) {
      <= 0 => null,
      1 => 'bad_badge_questionable',
      2 => 'bad_badge_misleading',
      _ => 'bad_badge_permanent',
    };

/// The badge stage a `getChannelModerationInfo` answer names; 0 for none.
int badgeStageOfInfo(Map<String, dynamic> info) =>
    switch (info['badBadgeLevel']) {
      'questionable' => 1,
      'repeatedly_misleading' => 2,
      'permanent' => 3,
      _ => 0,
    };

/// The bad badge of a channel; nothing for stage 0.
class ChannelBadgeNotice extends StatelessWidget {
  final int level;

  const ChannelBadgeNotice({super.key, required this.level});

  @override
  Widget build(BuildContext context) {
    final key = badgeLabelKey(level);
    if (key == null) return const SizedBox.shrink();
    final locale = AppLocale.read(context);
    final severe = level >= 3;
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: severe ? Colors.red.shade50 : Colors.orange.shade50,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
            color: severe ? Colors.red.shade200 : Colors.orange.shade200),
      ),
      child: Row(
        children: [
          Icon(Icons.warning_amber,
              color: severe ? Colors.red : Colors.orange, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '${locale.get('moderation_badge_level')}: ${locale.get(key)}',
              style: TextStyle(
                fontSize: 12,
                color: severe ? Colors.red.shade800 : Colors.orange.shade800,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The channel was deleted by a moderation procedure (tombstone, §16.4
/// "Verdict", §16.6).
class ChannelTombstoneNotice extends StatelessWidget {
  const ChannelTombstoneNotice({super.key});

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Icon(Icons.block, color: scheme.onErrorContainer, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              locale.get('channel_tombstoned_notice'),
              style: TextStyle(fontSize: 12, color: scheme.onErrorContainer),
            ),
          ),
        ],
      ),
    );
  }
}
