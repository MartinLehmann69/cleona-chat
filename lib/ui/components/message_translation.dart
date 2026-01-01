// The surface of the post translation (v4_2 §21.7a, D-64, owner S457 E-17):
// which post offers the switch, how a language and a size are named, the
// words for each outcome, and the dialog that offers a missing model.
//
// The dialog downloads ONLY on the user's click — the model comes from
// Mozilla, and Mozilla learns the IP address and the languages (§23.8); the
// dialog says so before the click.

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/core/service/service_types.dart';

/// Whether [m] offers "translate": an incoming text or channel post with
/// text. What the user writes is never translated (D-64).
bool canTranslateMessage(UiMessage m) =>
    !m.isOutgoing &&
    !m.isMedia &&
    (m.type == UiMessageType.text || m.type == UiMessageType.channelPost) &&
    m.pollId == null &&
    m.calendarEventId == null &&
    m.senderNodeIdHex.isNotEmpty &&
    m.text.trim().isNotEmpty;

/// A catalog language code as shown to the user: the native name of the
/// app language where one exists (`nb` → Norsk, `zh-Hans` → 中文), the code
/// otherwise.
String translationLanguageLabel(String catalogCode) {
  final app = switch (catalogCode) {
    'nb' => 'no',
    'zh-Hans' => 'zh',
    _ => catalogCode,
  };
  for (final l in supportedLocales) {
    if (l.code == app) return l.nativeName;
  }
  return catalogCode.toUpperCase();
}

/// A model size in whole megabytes ("37 MB").
String formatModelSize(int bytes) {
  final mb = bytes / (1024 * 1024);
  return '${mb < 10 ? mb.toStringAsFixed(1) : mb.round()} MB';
}

/// The words for an outcome that is not a translation; `null` for
/// [TranslationOutcome.translated] and [TranslationOutcome.modelMissing]
/// (those draw the translation or the dialog).
String? translationOutcomeText(AppLocale locale, MessageTranslationResult r) =>
    switch (r.outcome) {
      TranslationOutcome.sameLanguage => locale.get('translate_same_language'),
      TranslationOutcome.unknownLanguage =>
        locale.get('translate_unknown_language'),
      TranslationOutcome.unsupported => locale.get('translate_unsupported'),
      TranslationOutcome.notAvailable => locale.get('translate_not_available'),
      TranslationOutcome.notIncoming || TranslationOutcome.failed =>
        locale.get('translate_failed'),
      TranslationOutcome.translated || TranslationOutcome.modelMissing => null,
    };

/// Offers the missing models of [result]. Answers `true` when they were
/// downloaded and checked (the caller translates again), `false` otherwise.
Future<bool> showTranslationModelDialog(BuildContext context,
    ICleonaService service, MessageTranslationResult result) async {
  final ok = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => TranslationModelDialog(service: service, result: result),
  );
  return ok ?? false;
}

class TranslationModelDialog extends StatefulWidget {
  final ICleonaService service;
  final MessageTranslationResult result;

  const TranslationModelDialog(
      {super.key, required this.service, required this.result});

  @override
  State<TranslationModelDialog> createState() => _TranslationModelDialogState();
}

class _TranslationModelDialogState extends State<TranslationModelDialog> {
  void Function(TranslationModelStatus)? _previous;
  TranslationModelStatus? _status;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    // One callback slot on the interface: the one held before is called on
    // and restored when the dialog closes (the settings page uses it too).
    _previous = widget.service.onTranslationStatusChanged;
    widget.service.onTranslationStatusChanged = _onStatus;
  }

  @override
  void dispose() {
    if (widget.service.onTranslationStatusChanged == _onStatus) {
      widget.service.onTranslationStatusChanged = _previous;
    }
    super.dispose();
  }

  void _onStatus(TranslationModelStatus s) {
    _previous?.call(s);
    if (!mounted || !_started) return;
    setState(() => _status = s);
    if (s.downloadState == TranslationDownloadState.completed) {
      Navigator.of(context).pop(true);
    }
  }

  Future<void> _download() async {
    final r = widget.result;
    // Listen before asking: the first status (or, with the files already in
    // place, the end) can arrive before the answer does.
    _started = true;
    setState(() => _status = null);
    final started = await widget.service.downloadTranslationModels(
        r.sourceLanguage ?? '', r.targetLanguage ?? '');
    if (!mounted) return;
    if (!started) {
      _started = false;
      setState(() => _status = const TranslationModelStatus(
          downloadState: TranslationDownloadState.failed, downloadError: '—'));
    } else if (_status == null) {
      setState(() => _status = const TranslationModelStatus(
          downloadState: TranslationDownloadState.downloading));
    }
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.of(context);
    final r = widget.result;
    final state = _status?.downloadState;
    final downloading = state == TranslationDownloadState.downloading;
    final String? problem = switch (state) {
      TranslationDownloadState.rejected =>
        locale.get('translate_model_rejected'),
      TranslationDownloadState.failed => locale.tr('translate_download_failed',
          {'reason': _status?.downloadError ?? '—'}),
      _ => null,
    };
    return AlertDialog(
      key: const Key('translation_model_dialog'),
      title: Text(locale.get('translate_model_missing_title')),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(locale.tr('translate_model_missing_body', {
              'from': translationLanguageLabel(r.sourceLanguage ?? ''),
              'to': translationLanguageLabel(r.targetLanguage ?? ''),
              'size': formatModelSize(r.missingBytes),
            })),
            if (downloading) ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(value: _status?.downloadProgress),
              const SizedBox(height: 8),
              Text(locale.tr('translate_downloading', {
                'percent':
                    ((_status?.downloadProgress ?? 0) * 100).floor().toString(),
              })),
            ],
            if (problem != null) ...[
              const SizedBox(height: 16),
              Text(problem,
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(locale.get('cancel')),
        ),
        if (!downloading)
          FilledButton.icon(
            key: const Key('translation_model_download'),
            onPressed: () => unawaited(_download()),
            icon: const Icon(Icons.download),
            label: Text(locale.get('translate_download')),
          ),
      ],
    );
  }
}
