/// What crosses between the translation service and a surface (v4_2 §21.7a,
/// D-64): the answer to "translate this post", the translation shown at a
/// post, and the state of the translation models.
///
/// These types travel over IPC as JSON (desktop: daemon -> window) and are
/// used in process on Android/iOS. They carry the translated text only where
/// the surface shows it; no path, no URL and no secret crosses.
library;

/// The outcome of one "translate" request.
enum TranslationOutcome {
  /// The text is translated; [MessageTranslationResult.text] carries it.
  translated,

  /// One or more model directions are missing on this device; the surface
  /// offers their download with [MessageTranslationResult.missingBytes].
  modelMissing,

  /// The post is already in the app language.
  sameLanguage,

  /// The language of the post was not recognised.
  unknownLanguage,

  /// No model chain exists between the two languages.
  unsupported,

  /// The translation library is not present in this build.
  notAvailable,

  /// The post is not an incoming text (own post, media, missed call, gone).
  notIncoming,

  /// The engine refused or did not answer in time.
  failed;

  static TranslationOutcome fromWire(Object? name) => TranslationOutcome.values
      .firstWhere((o) => o.name == name, orElse: () => TranslationOutcome.failed);
}

/// One language direction of the model catalog, as the surface sees it.
class TranslationDirectionInfo {
  final String from;
  final String to;
  final int bytes;

  const TranslationDirectionInfo(this.from, this.to, this.bytes);

  Map<String, dynamic> toJson() => {'from': from, 'to': to, 'bytes': bytes};

  static TranslationDirectionInfo fromJson(Map<String, dynamic> j) =>
      TranslationDirectionInfo(j['from'] as String? ?? '',
          j['to'] as String? ?? '', (j['bytes'] as num?)?.toInt() ?? 0);
}

/// The answer to "translate post X into the app language".
class MessageTranslationResult {
  final TranslationOutcome outcome;

  /// The translated text ([TranslationOutcome.translated] only).
  final String? text;

  /// Catalog code of the recognised language of the post, when known.
  final String? sourceLanguage;

  /// Catalog code of the app language.
  final String? targetLanguage;

  /// The directions to download ([TranslationOutcome.modelMissing] only).
  final List<TranslationDirectionInfo> missing;

  const MessageTranslationResult(
    this.outcome, {
    this.text,
    this.sourceLanguage,
    this.targetLanguage,
    this.missing = const [],
  });

  /// Total size of [missing] in bytes.
  int get missingBytes => missing.fold(0, (sum, d) => sum + d.bytes);

  Map<String, dynamic> toJson() => {
        'outcome': outcome.name,
        if (text != null) 'text': text,
        if (sourceLanguage != null) 'sourceLanguage': sourceLanguage,
        if (targetLanguage != null) 'targetLanguage': targetLanguage,
        if (missing.isNotEmpty) 'missing': [for (final d in missing) d.toJson()],
      };

  static MessageTranslationResult fromJson(Map<String, dynamic> j) =>
      MessageTranslationResult(
        TranslationOutcome.fromWire(j['outcome']),
        text: j['text'] as String?,
        sourceLanguage: j['sourceLanguage'] as String?,
        targetLanguage: j['targetLanguage'] as String?,
        missing: [
          for (final m in (j['missing'] as List? ?? const []))
            if (m is Map)
              TranslationDirectionInfo.fromJson(m.cast<String, dynamic>()),
        ],
      );
}

/// A translation that is switched on at a post (the switch "original -
/// translated", owner S457 E-17).
class MessageTranslationView {
  final String messageId;
  final String text;
  final String sourceLanguage;
  final String targetLanguage;

  const MessageTranslationView({
    required this.messageId,
    required this.text,
    required this.sourceLanguage,
    required this.targetLanguage,
  });

  Map<String, dynamic> toJson() => {
        'messageId': messageId,
        'text': text,
        'sourceLanguage': sourceLanguage,
        'targetLanguage': targetLanguage,
      };

  static MessageTranslationView fromJson(Map<String, dynamic> j) =>
      MessageTranslationView(
        messageId: j['messageId'] as String? ?? '',
        text: j['text'] as String? ?? '',
        sourceLanguage: j['sourceLanguage'] as String? ?? '',
        targetLanguage: j['targetLanguage'] as String? ?? '',
      );
}

/// State of a model download.
enum TranslationDownloadState {
  idle,
  downloading,
  completed,
  failed,

  /// A file did not match the SHA-256 fixed in the program (§23.8) and was
  /// deleted.
  rejected;

  static TranslationDownloadState fromWire(Object? name) =>
      TranslationDownloadState.values.firstWhere((s) => s.name == name,
          orElse: () => TranslationDownloadState.idle);
}

/// The models of this device and the running download.
class TranslationModelStatus {
  /// Whether libcleona_translate could be loaded. `null` = not probed yet
  /// (it is probed at the first translation, not at start).
  final bool? libraryAvailable;
  final TranslationDownloadState downloadState;
  final double downloadProgress;

  /// Why the last download failed — never a URL.
  final String? downloadError;

  /// The direction being downloaded, `from-to`.
  final String? downloading;

  /// The directions present and checked on this device.
  final List<TranslationDirectionInfo> installed;

  const TranslationModelStatus({
    this.libraryAvailable,
    this.downloadState = TranslationDownloadState.idle,
    this.downloadProgress = 0.0,
    this.downloadError,
    this.downloading,
    this.installed = const [],
  });

  int get installedBytes => installed.fold(0, (sum, d) => sum + d.bytes);

  Map<String, dynamic> toJson() => {
        if (libraryAvailable != null) 'libraryAvailable': libraryAvailable,
        'downloadState': downloadState.name,
        'downloadProgress': downloadProgress,
        if (downloadError != null) 'downloadError': downloadError,
        if (downloading != null) 'downloading': downloading,
        'installed': [for (final d in installed) d.toJson()],
      };

  static TranslationModelStatus fromJson(Map<String, dynamic> j) =>
      TranslationModelStatus(
        libraryAvailable: j['libraryAvailable'] as bool?,
        downloadState: TranslationDownloadState.fromWire(j['downloadState']),
        downloadProgress: (j['downloadProgress'] as num?)?.toDouble() ?? 0.0,
        downloadError: j['downloadError'] as String?,
        downloading: j['downloading'] as String?,
        installed: [
          for (final m in (j['installed'] as List? ?? const []))
            if (m is Map)
              TranslationDirectionInfo.fromJson(m.cast<String, dynamic>()),
        ],
      );
}
