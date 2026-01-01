// The translation models of this device (v4_2 §21.7a, D-64): which
// directions are downloaded, how much they take, and deleting one.
//
// The models are program data of the installation, shared by every identity
// (like the transcription models, D-94) — so this page stands under the
// general settings. A model is downloaded from the chat, at the moment a post
// needs it (owner S457 E-17), not from here.

import 'package:flutter/material.dart';

import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/ui/components/app_bar_scaffold.dart';
import 'package:cleona/ui/components/form_group.dart';
import 'package:cleona/ui/components/message_translation.dart';

class TranslationSettingsScreen extends StatefulWidget {
  final ICleonaService service;
  const TranslationSettingsScreen({super.key, required this.service});

  @override
  State<TranslationSettingsScreen> createState() =>
      _TranslationSettingsScreenState();
}

class _TranslationSettingsScreenState extends State<TranslationSettingsScreen> {
  TranslationModelStatus? _status;
  void Function(TranslationModelStatus)? _previous;

  @override
  void initState() {
    super.initState();
    _previous = widget.service.onTranslationStatusChanged;
    widget.service.onTranslationStatusChanged = _onStatus;
    _load();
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
    if (mounted) setState(() => _status = s);
  }

  Future<void> _load() async {
    final s = await widget.service.getTranslationModelStatus();
    if (!mounted || s == null) return;
    setState(() => _status = s);
  }

  Future<void> _delete(TranslationDirectionInfo d) async {
    final locale = AppLocale.read(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(locale.tr('translation_model_delete_confirm', {
          'from': translationLanguageLabel(d.from),
          'to': translationLanguageLabel(d.to),
        })),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(locale.get('cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(locale.get('delete'))),
        ],
      ),
    );
    if (ok != true) return;
    await widget.service.deleteTranslationModel(d.from, d.to);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.of(context);
    final status = _status;
    final installed = status?.installed ?? const <TranslationDirectionInfo>[];
    final downloading =
        status?.downloadState == TranslationDownloadState.downloading;
    return AppBarScaffold(
      title: locale.get('translation_settings_title'),
      opaqueBody: true,
      leading: Navigator.canPop(context)
          ? IconButton(
              icon: const Icon(Icons.arrow_back),
              onPressed: () => Navigator.pop(context),
            )
          : null,
      // Working rule #6: the AppBar is top-safe, the body is not at the
      // bottom (Android edge-to-edge).
      body: SafeArea(
        top: false,
        child: ListView(
          children: [
            const SizedBox(height: 8),
            ListTile(
              leading: const Icon(Icons.lock_outline),
              title: Text(locale.get('translation_local_hint')),
            ),
            if (status?.libraryAvailable == false)
              ListTile(
                leading: Icon(Icons.warning_amber,
                    color: Theme.of(context).colorScheme.error),
                title: Text(locale.get('translate_not_available')),
              ),
            if (downloading)
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LinearProgressIndicator(value: status?.downloadProgress),
                    const SizedBox(height: 8),
                    Text(locale.tr('translate_downloading', {
                      'percent': ((status?.downloadProgress ?? 0) * 100)
                          .floor()
                          .toString(),
                    })),
                  ],
                ),
              ),
            FormGroup(
              title: locale.get('translation_models_installed'),
              children: [
                if (installed.isEmpty)
                  ListTile(title: Text(locale.get('translation_models_none')))
                else ...[
                  for (final d in installed)
                    ListTile(
                      key: Key('translation_model_${d.from}_${d.to}'),
                      leading: const Icon(Icons.translate),
                      title: Text('${translationLanguageLabel(d.from)} → '
                          '${translationLanguageLabel(d.to)}'),
                      subtitle: Text(formatModelSize(d.bytes)),
                      trailing: IconButton(
                        icon: const Icon(Icons.delete_outline),
                        tooltip: locale.get('delete'),
                        onPressed: downloading ? null : () => _delete(d),
                      ),
                    ),
                  ListTile(
                    leading: const Icon(Icons.storage),
                    title: Text(locale.tr('translation_storage_used', {
                      'size': formatModelSize(status?.installedBytes ?? 0),
                    })),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}
