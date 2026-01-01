// The distress call on the home screen (v4_2 §13.4.3, §13.4.4; D-160, owner
// S447 E-13 Q8.1 a, S448 E-2). S448 Notruf P5.
//
// Below the enrolment banner — the recovery assistant of a device restored
// without a bundle (§13.2.2) — it shows:
//   * that the call was sent and until when it is valid (§13.4.3 "Once");
//   * the contacts whose request carries the pair secret, each with "Add
//     back" and once "Add all back" (§13.4.3 "Taking a contact back");
// and on any device:
//   * the warning that the own 24 words were entered elsewhere (F-3 a);
//   * a contact's call with the warning of §15.8, answered only on the user's
//     explicit act (§13.4.4 step 5);
//   * "Add [Name] back to [group]" for a contact the recovering device took
//     back (F-4 b) — one tap sends an ordinary invite, nothing without it.
//
// Only existing texts (S448 I18N); not a screen of its own, so no SafeArea:
// it sits inside the home screen's body column.

import 'package:flutter/material.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/ui/date_format.dart' as df;

class DistressPanel extends StatelessWidget {
  final ICleonaService service;
  const DistressPanel({super.key, required this.service});

  @override
  Widget build(BuildContext context) {
    final view = service.distressView;
    if (view.isEmpty) return const SizedBox.shrink();
    final locale = AppLocale.read(context);
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final material = MaterialLocalizations.of(context);
    final onBanner =
        theme.textTheme.bodyMedium?.copyWith(color: cs.onSecondaryContainer);
    final heading = onBanner?.copyWith(fontWeight: FontWeight.bold);
    final warn = theme.textTheme.bodyMedium?.copyWith(color: cs.onErrorContainer);
    final sent = view.sentValidUntil;
    final own = view.ownWordsAt;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 320),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (own != null)
              Material(
                key: const Key('distress_own_words'),
                color: cs.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 4, 6),
                  child: Row(children: [
                    Icon(Icons.gpp_bad, size: 18, color: cs.onErrorContainer),
                    const SizedBox(width: 8),
                    Expanded(
                        child: Text(locale.get('distress_own_words_warning'),
                            style: warn)),
                    IconButton(
                      key: const Key('distress_own_words_seen'),
                      icon: Icon(Icons.close, size: 18, color: cs.onErrorContainer),
                      tooltip: material.closeButtonTooltip,
                      onPressed: () => service.distressOwnWarningSeen(),
                    ),
                  ]),
                ),
              ),
            for (final a in view.asking)
              Material(
                key: Key('distress_asking_${a.callHex}'),
                color: cs.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(locale.get('contact_identity_rotated_title'),
                          style: warn?.copyWith(fontWeight: FontWeight.bold)),
                      Text(locale.tr('distress_contact_restoring', {'name': a.name}),
                          style: warn),
                      Text(
                          locale.tr(
                              a.wasVerified
                                  ? 'contact_identity_rotated_body_verified'
                                  : 'contact_identity_rotated_body',
                              {'name': a.name}),
                          style: warn),
                      Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 8,
                        children: [
                          TextButton(
                            key: Key('distress_decline_${a.callHex}'),
                            onPressed: () => service.distressAnswer(a.callHex, false),
                            child: Text(locale.get('reject')),
                          ),
                          FilledButton(
                            key: Key('distress_confirm_${a.callHex}'),
                            onPressed: () => service.distressAnswer(a.callHex, true),
                            child: Text(locale.get('accept')),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            if (sent != null || view.returning.isNotEmpty)
              Material(
                key: const Key('distress_recovering'),
                color: cs.secondaryContainer,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (sent != null)
                        Text(
                            locale.tr('distress_sent_valid_until',
                                {'date': df.formatDateNumeric(sent, locale)}),
                            key: const Key('distress_sent'),
                            style: onBanner),
                      if (view.returning.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(locale.get('distress_returning_contacts'),
                            style: heading),
                        for (final r in view.returning)
                          Row(children: [
                            Expanded(child: Text(r.name, style: onBanner)),
                            TextButton(
                              key: Key('distress_add_back_${r.contactHex}'),
                              onPressed: () =>
                                  service.distressTakeBack([r.contactHex]),
                              child: Text(locale.get('distress_add_back')),
                            ),
                          ]),
                        if (view.returning.length > 1)
                          Align(
                            alignment: Alignment.centerRight,
                            child: FilledButton(
                              key: const Key('distress_add_all_back'),
                              onPressed: () => service.distressTakeBack(null),
                              child: Text(locale.get('distress_add_all_back')),
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
              ),
            for (final s in view.addBack)
              Material(
                key: Key('distress_group_${s.groupHex}_${s.contactHex}'),
                color: cs.secondaryContainer,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 2, 4, 2),
                  child: Row(children: [
                    Expanded(
                      child: TextButton(
                        style: TextButton.styleFrom(
                            alignment: Alignment.centerLeft),
                        onPressed: () => service.distressAddBack(
                            s.groupHex, s.contactHex, true),
                        child: Text(locale.tr('distress_group_add_back',
                            {'name': s.name, 'group': s.groupName})),
                      ),
                    ),
                    IconButton(
                      icon: Icon(Icons.close,
                          size: 18, color: cs.onSecondaryContainer),
                      tooltip: material.closeButtonTooltip,
                      onPressed: () => service.distressAddBack(
                          s.groupHex, s.contactHex, false),
                    ),
                  ]),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
