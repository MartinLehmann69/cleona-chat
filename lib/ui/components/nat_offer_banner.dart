// v4_2 §25.9 "When it appears" (D-164, owner S451 E-6 "f2 b"): "The offer is
// a notice on the start screen, not a dialog: it takes no focus and blocks no
// input elsewhere; the user opens the assistant from it, postpones it or
// declines it there."
//
// Before (S440 F13, `2cb73522c`) the offer opened the assistant's dialog by
// itself ~25 s after a start; the barrier swallowed a click into the message
// field and the keystrokes after it (full run 20261203-150011, gui-71 71.03).
// This bar sits at the top of the home screen like the other notices there
// (`ReducedModeBanner`, `WindowsFirewallBanner`): no route, no barrier, no
// focus request. When it is shown stays as in D-144 (the service decides).

import 'package:flutter/material.dart';
import 'package:cleona/core/i18n/app_locale.dart';

class NatOfferBanner extends StatelessWidget {
  /// Opens the assistant (the same dialog as "Set up router" in the network
  /// statistics).
  final VoidCallback onOpen;

  /// "Later": 7 days (§25.9).
  final VoidCallback onLater;

  /// "Do not show again" (§25.9).
  final VoidCallback onNeverAgain;

  const NatOfferBanner({
    super.key,
    required this.onOpen,
    required this.onLater,
    required this.onNeverAgain,
  });

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.of(context);
    final theme = Theme.of(context);
    final onColor = theme.colorScheme.onTertiaryContainer;
    return Material(
      key: const Key('nat_offer_banner'),
      color: theme.colorScheme.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(Icons.router, size: 20, color: onColor),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    locale.get('nat_wizard_title'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: onColor,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: 4,
                children: [
                  TextButton(
                    key: const Key('nat_offer_never'),
                    onPressed: onNeverAgain,
                    child: Text(locale.get('nat_wizard_never_again')),
                  ),
                  TextButton(
                    key: const Key('nat_offer_later'),
                    onPressed: onLater,
                    child: Text(locale.get('nat_wizard_later')),
                  ),
                  TextButton(
                    key: const Key('nat_offer_open'),
                    onPressed: onOpen,
                    child: Text(locale.get('nat_wizard_open')),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
