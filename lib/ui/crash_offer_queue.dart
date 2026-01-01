import 'package:flutter/widgets.dart';

import 'package:cleona/core/channels/system_channels.dart' show CrashReport;

/// The crash reports of the window on their way to the opt-in popup (§16.7):
/// one popup at a time, and no report is lost because it cannot be shown now.
///
/// A report waits while another popup is open, while the service is not
/// `ready` (§22.7.2: posting to the system channels only from `ready` on)
/// and while there is no navigator. Each crash fingerprint waits at most
/// once, and the one the open popup shows does not wait again — §16.7 groups
/// reports with the same fingerprint, and an error that recurs with every
/// frame would otherwise open popups without end.
///
/// The queue has no upper bound: a cut would lose reports, and its length is
/// the number of different fingerprints. It lives in memory only; every crash
/// also stands in crash.log. No clock: the next report is offered when the
/// popup closes and when the app calls [offerNext].
///
/// [A] is the way the report is sent (`SystemChannelApi` in the app).
class CrashOfferQueue<A> {
  CrashOfferQueue({
    required this.api,
    required this.isReady,
    required this.canOpen,
    required this.open,
  });

  /// Where a waiting report goes; null while there is no place.
  final A? Function() api;

  /// The gate of §22.7.2.
  final bool Function() isReady;

  /// Whether there is a navigator to open the popup in.
  final bool Function() canOpen;

  /// Opens the popup; completes when it is closed.
  final Future<void> Function(A api, CrashReport report) open;

  final List<(CrashReport, void Function()?)> _waiting = [];
  bool _showing = false;

  /// The fingerprint of the report the popup shows or is about to show; set
  /// and cleared together with [_showing].
  String? _shownFingerprint;

  /// Whether a popup is open or about to open.
  bool get showing => _showing;

  /// Opens the popup for [report] after the next frame, or keeps the report
  /// until that is possible. [onShown] runs when the popup shows the report;
  /// it never runs for a report whose fingerprint already waits or is shown.
  void offer(A api, CrashReport report, {void Function()? onShown}) {
    if (!isReady() || _showing) {
      _keep(report, onShown);
      return;
    }
    _showing = true;
    _shownFingerprint = report.fingerprint;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      // No navigator, or the state fell below `ready` before the frame.
      // Release first: otherwise the report counts as the one being shown,
      // and [_keep] drops it.
      if (!canOpen() || !isReady()) {
        _release();
        _keep(report, onShown);
        return;
      }
      onShown?.call();
      open(api, report).whenComplete(() {
        _release();
        offerNext();
      });
    });
  }

  /// Offers the first waiting report if it can be shown now.
  void offerNext() {
    if (_waiting.isEmpty || _showing) return;
    final target = api();
    if (target == null || !isReady()) return;
    final (report, onShown) = _waiting.removeAt(0);
    offer(target, report, onShown: onShown);
  }

  void _release() {
    _showing = false;
    _shownFingerprint = null;
  }

  /// Keeps [report] for later, by fingerprint alone: two reports of the same
  /// crash at different times are one offer, below `ready` as behind an open
  /// popup (§16.7).
  void _keep(CrashReport report, void Function()? onShown) {
    final fingerprint = report.fingerprint;
    if (fingerprint == _shownFingerprint) return;
    if (_waiting.any((w) => w.$1.fingerprint == fingerprint)) return;
    debugPrint('Crash report popup waits: '
        '${isReady() ? 'another popup is open or there is no navigator' : 'readiness is not "ready" (§22.7.2)'}');
    _waiting.add((report, onShown));
  }
}
