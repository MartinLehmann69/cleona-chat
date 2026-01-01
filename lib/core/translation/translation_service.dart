/// Translation of incoming posts for ONE identity (v4_2 §21.7a, D-64).
///
/// The owner's form (S457 E-17): every post is shown in its original
/// language; its menu offers "translate", which shows it in the app language,
/// and "show original" switches back — a switch per post. The language is
/// recognised per post (CLD2), not per chat, because people of different
/// countries write in one conversation.
///
/// What this service does, and only this:
///   * reads the post from the identity's store; only an incoming text post
///     is translated — what the user writes is never translated (D-64);
///   * recognises its language and the route to the app language — direct,
///     or through English ([kPivotLanguage]);
///   * names the missing model directions with their size instead of
///     fetching them: a download happens only on the user's click
///     ([download]);
///   * translates in the worker isolate and stores the result beside the
///     message in the same store (`message_translations`, §21.4.2).
///
/// Fully local: nothing here sends a packet; logs carry no content.
library;

import 'dart:async';

import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/service/service_types.dart' show UiMessageType;
import 'package:cleona/core/storage/message_store.dart';
import 'package:cleona/core/translation/model_catalog.dart';
import 'package:cleona/core/translation/translation_models.dart';
import 'package:cleona/core/translation/translation_types.dart';
import 'package:cleona/core/translation/translation_worker.dart';
import 'package:cleona/core/util/hex.dart';

/// The model chain between two catalog languages (`routeFor` in the app; a
/// smoke passes its own catalog).
typedef TranslationRouteResolver = List<ModelDirection> Function(
    String from, String to);

class TranslationService {
  TranslationService({
    required this.store,
    required String profileDir,
    TranslationWorker? worker,
    TranslationModels? models,
    this.routeOf = routeFor,
    this.catalog = kModelCatalog,
  })  : _worker = worker ?? TranslationWorker.shared,
        _models = models ?? TranslationModels.instance,
        _log = CLogger.get('translation', profileDir: profileDir);

  /// The identity's store; it throws while the store cannot be opened.
  final MessageStore Function() store;
  final TranslationRouteResolver routeOf;
  final List<ModelDirection> catalog;
  final TranslationWorker _worker;
  final TranslationModels _models;
  final CLogger _log;

  /// The device's model state changed (download progress, end, deletion).
  void Function(TranslationModelStatus status)? onStatusChanged;

  // A method tear-off: equal on every evaluation, so `unlisten` finds it.
  void _onModels() => onStatusChanged?.call(status());

  bool _listening = false;

  void start() {
    if (_listening) return;
    _listening = true;
    _models.listen(_onModels);
  }

  void stop() {
    if (!_listening) return;
    _listening = false;
    _models.unlisten(_onModels);
  }

  /// Translates the post [messageIdHex] into [targetAppLocale] (the app
  /// language, e.g. `de`, `no`, `zh`) and switches its translation on.
  Future<MessageTranslationResult> translate(
      String messageIdHex, String targetAppLocale) async {
    final target = catalogLanguageForAppLocale(targetAppLocale);
    final Map<String, Object?>? row;
    final MessageStore store;
    try {
      store = this.store();
      row = store.messageById(hexToBytes(messageIdHex));
    } catch (e) {
      _log.warn('Translate: message not readable (${e.runtimeType})');
      return MessageTranslationResult(TranslationOutcome.failed,
          targetLanguage: target);
    }
    final text = row?['text'] as String? ?? '';
    if (row == null ||
        row['isOutgoing'] == true ||
        // Text and channel posts only: a medium's text may be its file name,
        // a missed call's text is an i18n key — neither is something a
        // person wrote.
        (row['type'] != UiMessageType.text.wireValue &&
            row['type'] != UiMessageType.channelPost.wireValue) ||
        text.trim().isEmpty) {
      return MessageTranslationResult(TranslationOutcome.notIncoming,
          targetLanguage: target);
    }
    final id = hexToBytes(messageIdHex);

    // Translated before into this language: switch it on again — the
    // switch, not a second run of the engine.
    final held = store.translationOf(id);
    if (held != null && held.targetLanguage == target) {
      store.setTranslationShown(id, true);
      return MessageTranslationResult(TranslationOutcome.translated,
          text: held.text,
          sourceLanguage: held.sourceLanguage,
          targetLanguage: target);
    }

    final String? source;
    try {
      final d = await _worker.detect(text);
      source = catalogLanguageForDetected(d.code);
    } on TranslationWorkerException catch (e) {
      return _failure(e, target);
    }
    if (source == null) {
      return MessageTranslationResult(TranslationOutcome.unknownLanguage,
          targetLanguage: target);
    }
    if (source == target) {
      return MessageTranslationResult(TranslationOutcome.sameLanguage,
          sourceLanguage: source, targetLanguage: target);
    }
    final route = routeOf(source, target);
    if (route.isEmpty) {
      return MessageTranslationResult(TranslationOutcome.unsupported,
          sourceLanguage: source, targetLanguage: target);
    }

    final missing = <TranslationDirectionInfo>[];
    for (final d in route) {
      if (!await _models.ensureChecked(d)) {
        missing.add(TranslationDirectionInfo(d.from, d.to, d.totalSize));
      }
    }
    if (missing.isNotEmpty) {
      return MessageTranslationResult(TranslationOutcome.modelMissing,
          sourceLanguage: source, targetLanguage: target, missing: missing);
    }

    final String out;
    try {
      out = await _worker.translate(text, [
        for (final d in route)
          WorkerDirection(TranslationModels.keyOf(d), _models.pathsOf(d))
      ]);
    } on TranslationWorkerException catch (e) {
      return _failure(e, target, source: source);
    }
    if (!store.putTranslation(
        messageId: id,
        sourceLanguage: source,
        targetLanguage: target,
        text: out)) {
      // The message went while the engine ran.
      return MessageTranslationResult(TranslationOutcome.notIncoming,
          targetLanguage: target);
    }
    // Languages and route only — never the text.
    _log.info('Post translated $source -> $target '
        '(${route.length == 1 ? 'direct' : 'through $kPivotLanguage'})');
    return MessageTranslationResult(TranslationOutcome.translated,
        text: out, sourceLanguage: source, targetLanguage: target);
  }

  MessageTranslationResult _failure(TranslationWorkerException e, String target,
      {String? source}) {
    _log.warn('Translation failed: ${e.message}');
    return MessageTranslationResult(
        e.notAvailable
            ? TranslationOutcome.notAvailable
            : TranslationOutcome.failed,
        sourceLanguage: source,
        targetLanguage: target);
  }

  /// The switch of a post: `false` shows the original again. The stored
  /// translation stays, so switching back on needs no engine run.
  bool setShown(String messageIdHex, bool shown) {
    try {
      return store().setTranslationShown(hexToBytes(messageIdHex), shown);
    } catch (e) {
      _log.warn('Translation switch not stored (${e.runtimeType})');
      return false;
    }
  }

  /// Every post of [conversationIdHex] whose translation into
  /// [targetAppLocale] is switched on.
  List<MessageTranslationView> shownIn(
      String conversationIdHex, String targetAppLocale) {
    final target = catalogLanguageForAppLocale(targetAppLocale);
    try {
      return [
        for (final r in store()
            .shownTranslationsOf(hexToBytes(conversationIdHex), target))
          MessageTranslationView(
            messageId: bytesToHex(r.messageId),
            text: r.text,
            sourceLanguage: r.sourceLanguage,
            targetLanguage: target,
          )
      ];
    } catch (e) {
      _log.warn('Translations not readable (${e.runtimeType})');
      return const [];
    }
  }

  TranslationModelStatus status() => TranslationModelStatus(
        libraryAvailable: _worker.libraryAvailable,
        downloadState: _models.state,
        downloadProgress: _models.progress,
        downloadError: _models.error,
        downloading: _models.downloading,
        installed: _models.installed(catalog),
      );

  /// Starts the download of every missing direction between [from] and [to]
  /// (catalog codes, the route of [translate]). `false` when another
  /// download runs or no route exists. Not awaited by the caller: progress
  /// and end come through [onStatusChanged].
  bool download(String from, String to) {
    if (_models.state == TranslationDownloadState.downloading) return false;
    final route = routeOf(from, to);
    if (route.isEmpty) return false;
    unawaited(_models.download(route));
    return true;
  }

  /// Deletes one direction from the device; the worker frees it first.
  Future<bool> deleteModel(String from, String to) async {
    ModelDirection? d;
    for (final c in catalog) {
      if (c.from == from && c.to == to) d = c;
    }
    if (d == null) return false;
    await _worker.drop(TranslationModels.keyOf(d));
    return _models.delete(d);
  }
}
