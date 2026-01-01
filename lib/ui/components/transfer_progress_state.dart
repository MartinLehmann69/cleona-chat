// The running media transfers of this surface (§22.5.1, S398-W4).
//
// §22.5.1: "The running transfer itself is a parallel `TransferPhase`
// (`negotiating` → `streaming n %` | `seeding n %` → `available`), shown as
// progress and never folded into the delivery state." The service reports
// it (`ICleonaService.onMediaTransferProgress`, over IPC the event
// `media_transfer_progress`); until S398 nothing in `lib/ui` listened, and a
// lane 2/3 transfer showed no progress at all.
//
// This holder is the listening, and nothing else: a map from message id to
// the last phase and percent. It does not decide the delivery state — the
// bubble keeps drawing its status icon from `UiMessage.status` beside it.
//
// A singleton for the same reason as `ArchiveRetrievalState`: the bubble is
// rebuilt per message inside a list, and the callback that feeds it is set
// where the service is created (`main.dart`).

import 'package:flutter/material.dart';

import 'package:cleona/core/service/service_types.dart'
    show
        MediaDownloadState,
        MessageStatus,
        TransferPhase,
        TransferProgress,
        UiMessage;

/// Whether [m] is a file shown as failed with its reason (§9.4 "Reasons",
/// §12.2): the sender's delivery state or the recipient's media state is
/// `failed` and the reason is set. The same rule the bubble uses for the
/// reason text.
///
/// S436 D-1-A: `_mediaFail` ends the transfer in the service without an
/// event, so on Android/iOS (service in process, no state snapshot) the last
/// percent stayed in [TransferProgressState] and the line kept showing
/// beside the failure. A failed file runs no transfer; its line is not
/// drawn. A group file shown `failed` only because ONE member had no way
/// (§16.2.3) carries no reason and keeps its line — it is still placed for
/// the others.
bool mediaFileFailed(UiMessage m) {
  if (m.failureReason == null) return false;
  return m.isOutgoing
      ? m.status == MessageStatus.failed
      : m.mediaState == MediaDownloadState.failed;
}

/// Whether the bubble of [m] draws no transfer line ([TransferProgressLine]
/// `ended`): a failed file ([mediaFileFailed], S436 D-1-A), or a file the
/// recipient holds complete (S437 N-10, owner S436 E-9 on D-1-A question
/// 3). The holder may still remember a percent for it — from before a
/// failure the file later recovered from (request again, own-device
/// reconciliation) — and the line would show it beside the finished file.
bool transferLineEnded(UiMessage m) =>
    mediaFileFailed(m) ||
    (!m.isOutgoing && m.mediaState == MediaDownloadState.completed);

/// Per-message transfer progress for the chat view.
class TransferProgressState extends ChangeNotifier {
  /// The one instance the chat view reads.
  static final TransferProgressState instance = TransferProgressState.forTest();

  /// A fresh, unshared holder — for probes.
  TransferProgressState.forTest();

  /// Bounded like the IPC client's own buffer: a surface that is open for
  /// days must not collect every transfer it ever saw.
  static const int atMost = 256;

  final Map<String, TransferProgress> _running = {};

  /// The last progress of [messageId], or `null` when no transfer runs.
  TransferProgress? of(String messageId) => _running[messageId];

  /// Fed from `onMediaTransferProgress`.
  ///
  /// A transfer that has ENDED leaves the map: `available` (the sender is
  /// done) and `collecting 100` (the recipient has every stripe). `seeding
  /// 100` / `streaming 100` stay — `available` follows them.
  ///
  /// [done] of [total] parts (S436 F2): `total == 0` when the service gave
  /// no count — the line then shows the percent.
  void report(String messageId, TransferPhase phase, int percent,
      {int done = 0, int total = 0}) {
    if (messageId.isEmpty) return;
    final p = percent.clamp(0, 100);
    final ended = phase == TransferPhase.available ||
        (phase == TransferPhase.collecting && p >= 100);
    if (ended) {
      if (_running.remove(messageId) != null) notifyListeners();
      return;
    }
    final t = total < 0 ? 0 : total;
    final d = done.clamp(0, t);
    final before = _running[messageId];
    if (before != null &&
        before.phase == phase &&
        before.percent == p &&
        before.done == d &&
        before.total == t) {
      return;
    }
    _running.remove(messageId); // re-insert: newest last, oldest gives way
    _running[messageId] = (phase: phase, percent: p, done: d, total: t);
    while (_running.length > atMost) {
      _running.remove(_running.keys.first);
    }
    notifyListeners();
  }

  /// Forgets every transfer — the connection to the service dropped, no
  /// further report will arrive for them.
  void reset() {
    if (_running.isEmpty) return;
    _running.clear();
    notifyListeners();
  }
}

/// The i18n key naming [phase] (all five exist in 34 languages).
String transferPhaseKey(TransferPhase phase) => switch (phase) {
      TransferPhase.negotiating => 'transfer_phase_negotiating',
      TransferPhase.streaming => 'transfer_phase_streaming',
      TransferPhase.seeding => 'transfer_phase_seeding',
      TransferPhase.available => 'transfer_phase_available',
      TransferPhase.collecting => 'transfer_phase_collecting',
    };

/// The words of a running transfer's line (S436 F2, owner S436 E-9 "b A"):
/// the phase, then the parts — "Receiving 120 of 419 parts" at the
/// recipient, "Distributing · 120 of 419 parts sent" at the sender. The
/// percent only when no parts count is known (a daemon of an older build,
/// or a report before the first count); `negotiating` shows the phase
/// alone. [translate] gives the text of a key, with `{done}`/`{total}` in
/// the parts keys (all in 34 languages).
String transferProgressLabel(
    TransferProgress p, String Function(String key) translate) {
  final phase = translate(transferPhaseKey(p.phase));
  if (p.phase == TransferPhase.negotiating) return phase;
  if (p.total <= 0) return '$phase ${p.percent} %';
  String parts(String key) => translate(key)
      .replaceAll('{done}', '${p.done}')
      .replaceAll('{total}', '${p.total}');
  return p.phase == TransferPhase.collecting
      ? '$phase ${parts('transfer_parts_received')}'
      : '$phase · ${parts('transfer_parts_sent')}';
}

/// One line under a media bubble: the phase in words, the parts count (or
/// the percent), a bar.
///
/// `negotiating` has no meaningful fraction yet (waiting for a request, a
/// volunteer or holders) — the bar is then indeterminate instead of a
/// made-up 0 %.
class TransferProgressLine extends StatelessWidget {
  const TransferProgressLine({
    super.key,
    required this.messageId,
    required this.translate,
    this.holder,
    this.ended = false,
  });

  final String messageId;

  /// No transfer runs for the message any more ([transferLineEnded]: a
  /// failed file, S436 D-1-A, or a complete one at the recipient, S437
  /// N-10): nothing is drawn, whatever the holder still remembers for it.
  final bool ended;

  /// The wording — `AppLocale.get` satisfies this.
  final String Function(String key) translate;

  /// Defaults to [TransferProgressState.instance].
  final TransferProgressState? holder;

  @override
  Widget build(BuildContext context) {
    if (ended) return const SizedBox.shrink();
    final h = holder ?? TransferProgressState.instance;
    return AnimatedBuilder(
      animation: h,
      builder: (context, _) {
        final p = h.of(messageId);
        if (p == null) return const SizedBox.shrink();
        final determinate = p.phase != TransferPhase.negotiating;
        final label = transferProgressLabel(p, translate);
        return Padding(
          key: ValueKey('transfer-progress-$messageId'),
          padding: const EdgeInsets.only(top: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: const TextStyle(fontSize: 11)),
              const SizedBox(height: 2),
              SizedBox(
                width: 160,
                child: LinearProgressIndicator(
                  value: determinate ? p.percent / 100 : null,
                  minHeight: 3,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
