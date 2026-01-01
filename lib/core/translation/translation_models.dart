/// The translation models of this device (v4_2 §21.7a, §23.8, D-64).
///
/// WHERE. `<dataDir>/models/translation/<from>-<to>/<Mozilla's file name>` —
/// program data of the installation beside the transcription models
/// (§21.7), shared by every identity of the device, counted toward none of
/// the budgets of §21.3, never distributed over the network.
///
/// WHEN. Only on the user's click, one direction at a time, directly from
/// Mozilla's distribution (`model_catalog.dart`). Nothing is fetched by
/// itself — not at start, not after a rejected file.
///
/// CHECKED BEFORE USE. Every file goes to `<name>.tmp`, its length and its
/// SHA-256 are compared with the catalog, and only then is it renamed into
/// place; a file that does not match is deleted and never used (§23.8).
/// When all files of a direction passed, a mark `.checked` beside them names
/// the digests they were checked against — the same rule as the "checked"
/// mark of the transcription models (owner decision 20.10.2026,
/// `whisper_ffi.dart`): a checked file is not hashed again at every load.
/// A direction without a valid mark is hashed once before its first load.
///
/// One download at a time for the whole process (one daemon per device on
/// the desktop, the app itself on Android/iOS).
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:cleona/core/crypto/file_sha256.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/platform/app_paths.dart';
import 'package:cleona/core/translation/model_catalog.dart';
import 'package:cleona/core/translation/translation_engine.dart';
import 'package:cleona/core/translation/translation_types.dart';
import 'package:cleona/core/util/hex.dart';

class TranslationModels {
  /// [rootDirOverride] replaces `<dataDir>/models/translation` (smokes only).
  TranslationModels({this.rootDirOverride});

  /// The one instance of the process.
  static final TranslationModels instance = TranslationModels();

  final String? rootDirOverride;

  /// Test hook ONLY: where a smoke serves a catalog file from a local HTTP
  /// server. Never set in the app — the app fetches [ModelFile.url].
  static Uri Function(ModelFile file)? urlForTesting;

  late final CLogger _log =
      CLogger.get('translation', profileDir: AppPaths.dataDir);

  String get rootDir {
    final sep = Platform.pathSeparator;
    return rootDirOverride ?? '${AppPaths.dataDir}${sep}models${sep}translation';
  }

  static String keyOf(ModelDirection d) => '${d.from}-${d.to}';

  String dirOf(ModelDirection d) =>
      '$rootDir${Platform.pathSeparator}${keyOf(d)}';

  String pathOf(ModelDirection d, ModelFile f) =>
      '${dirOf(d)}${Platform.pathSeparator}${f.fileName}';

  String _markPath(ModelDirection d) =>
      '${dirOf(d)}${Platform.pathSeparator}.checked';

  static String _markText(ModelDirection d) => [
        for (final f in d.files) '${f.sha256.toLowerCase()} ${f.size} ${f.fileName}'
      ].join('\n');

  /// The four paths the engine loads for [d].
  ModelFilePaths pathsOf(ModelDirection d) => ModelFilePaths(
        model: pathOf(d, d.model),
        lex: pathOf(d, d.lex),
        srcVocab: pathOf(d, d.srcVocab),
        trgVocab: pathOf(d, d.trgVocab),
      );

  /// Whether every file of [d] is present with its length (no hash).
  bool isPresent(ModelDirection d) {
    for (final f in d.files) {
      final file = File(pathOf(d, f));
      if (!file.existsSync() || file.lengthSync() != f.size) return false;
    }
    return true;
  }

  /// Whether [d] is present and carries a valid mark — usable without a
  /// hash. Reads lengths and the mark, never hashes.
  bool isChecked(ModelDirection d) {
    try {
      final mark = File(_markPath(d));
      return isPresent(d) &&
          mark.existsSync() &&
          mark.readAsStringSync() == _markText(d);
    } catch (_) {
      return false;
    }
  }

  // ── State of the download ──────────────────────────────────────────────

  final Set<void Function()> _listeners = {};
  void listen(void Function() l) => _listeners.add(l);
  void unlisten(void Function() l) => _listeners.remove(l);
  void _notify() {
    for (final l in List.of(_listeners)) {
      l();
    }
  }

  TranslationDownloadState _state = TranslationDownloadState.idle;
  TranslationDownloadState get state => _state;
  double _progress = 0.0;
  double get progress => _progress;
  String? _error;
  String? get error => _error;
  String? _downloading;
  String? get downloading => _downloading;

  /// How many SHA-256 runs over a model file this process made (smoke).
  static int fileHashRuns = 0;

  /// The directions of [catalog] that are checked on this device.
  List<TranslationDirectionInfo> installed(
      [List<ModelDirection> catalog = kModelCatalog]) => [
        for (final d in catalog)
          if (isChecked(d)) TranslationDirectionInfo(d.from, d.to, d.totalSize)
      ];

  /// Makes sure [d] may be loaded: a valid mark, or a one-time hash of
  /// every file. A direction that fails is deleted and reported rejected;
  /// it is NOT downloaded again by itself.
  Future<bool> ensureChecked(ModelDirection d) {
    if (isChecked(d)) return Future.value(true);
    if (!isPresent(d)) return Future.value(false);
    final key = keyOf(d);
    return _checking[key] ??= _checkOnce(d).whenComplete(() {
      _checking.remove(key);
    });
  }

  final Map<String, Future<bool>> _checking = {};

  Future<bool> _checkOnce(ModelDirection d) async {
    _log.info('Translation model ${keyOf(d)} has no "checked" mark — '
        'checking it once');
    for (final f in d.files) {
      if (!await _fileMatches(pathOf(d, f), f)) {
        _log.warn('Translation model ${keyOf(d)}: ${f.fileName} does not '
            'match its fixed SHA-256 — direction deleted');
        _deleteDir(d);
        _state = TranslationDownloadState.rejected;
        _notify();
        return false;
      }
    }
    _writeMark(d);
    return true;
  }

  static Future<bool> _fileMatches(String path, ModelFile f) async {
    final file = File(path);
    if (!file.existsSync() || file.lengthSync() != f.size) return false;
    fileHashRuns++;
    final digest = await Isolate.run(() => sha256OfFile(path));
    return bytesToHex(digest) == f.sha256.toLowerCase();
  }

  void _writeMark(ModelDirection d) {
    final path = _markPath(d);
    final tmp = File('$path.tmp')..writeAsStringSync(_markText(d));
    tmp.renameSync(path);
  }

  void _deleteDir(ModelDirection d) {
    try {
      final dir = Directory(dirOf(d));
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } catch (e) {
      _log.warn('Translation model ${keyOf(d)} not deletable: '
          '${e.runtimeType}');
    }
  }

  /// Deletes [d] from the device. `false` while it is being downloaded.
  bool delete(ModelDirection d) {
    if (_downloading == keyOf(d)) return false;
    _deleteDir(d);
    _log.info('Translation model ${keyOf(d)} deleted');
    _notify();
    return true;
  }

  /// What an exception says without the URL it may carry (a redirect names
  /// a signed address).
  static String _errorWithoutUrl(Object e) => switch (e) {
        HttpException(:final message) => 'HttpException: $message',
        SocketException(:final message) => 'SocketException: $message',
        _ => e.runtimeType.toString(),
      };

  /// Downloads every direction of [directions] that is not checked yet, one
  /// after the other. `false` when another download runs, or when one file
  /// fails or is rejected (the directions done before it stay).
  Future<bool> download(List<ModelDirection> directions) async {
    if (_state == TranslationDownloadState.downloading) return false;
    final todo = [for (final d in directions) if (!isChecked(d)) d];
    if (todo.isEmpty) {
      // Already in place (another identity fetched it meanwhile): the
      // surface waiting for the end hears it.
      _progress = 1.0;
      _state = TranslationDownloadState.completed;
      _notify();
      return true;
    }
    final total = todo.fold<int>(0, (s, d) => s + d.totalSize);
    var done = 0;
    _error = null;
    _progress = 0.0;
    _state = TranslationDownloadState.downloading;
    _notify();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
    try {
      for (final d in todo) {
        _downloading = keyOf(d);
        _notify();
        Directory(dirOf(d)).createSync(recursive: true);
        // A direction being replaced must not keep its old mark for a moment.
        final mark = File(_markPath(d));
        if (mark.existsSync()) mark.deleteSync();
        for (final f in d.files) {
          final target = pathOf(d, f);
          if (File(target).existsSync() &&
              File(target).lengthSync() == f.size &&
              await _fileMatches(target, f)) {
            done += f.size;
            continue;
          }
          final uri = urlForTesting?.call(f) ?? Uri.parse(f.url);
          // Direction and host only — never the address of the file.
          _log.info('Downloading translation model ${keyOf(d)} '
              '(${f.kind.name}) from ${uri.host}');
          final ok = await _fetch(client, uri, '$target.tmp', (n) {
            _progress = total > 0 ? (done + n) / total : 0.0;
            _notify();
          });
          if (!ok) {
            _deleteTmp(target);
            _state = TranslationDownloadState.failed;
            return false;
          }
          if (!await _fileMatches('$target.tmp', f)) {
            _log.warn('Translation model ${keyOf(d)}: ${f.fileName} does '
                'not match its fixed SHA-256 — discarded, not used');
            _deleteTmp(target);
            _state = TranslationDownloadState.rejected;
            return false;
          }
          File('$target.tmp').renameSync(target);
          done += f.size;
        }
        _writeMark(d);
        _log.info('Translation model ${keyOf(d)} checked and in place');
      }
      _progress = 1.0;
      _state = TranslationDownloadState.completed;
      return true;
    } catch (e) {
      _error = _errorWithoutUrl(e);
      _log.warn('Translation model download failed: $_error');
      if (_downloading != null) {
        for (final d in todo) {
          if (keyOf(d) == _downloading) {
            for (final f in d.files) {
              _deleteTmp(pathOf(d, f));
            }
          }
        }
      }
      _state = TranslationDownloadState.failed;
      return false;
    } finally {
      client.close(force: true);
      _downloading = null;
      _notify();
    }
  }

  Future<bool> _fetch(HttpClient client, Uri uri, String tmpPath,
      void Function(int received) onBytes) async {
    final request = await client.getUrl(uri);
    final response = await request.close();
    if (response.statusCode != 200) {
      _error = 'HTTP ${response.statusCode}';
      _log.warn('Translation model download HTTP ${response.statusCode}');
      await response.drain<void>();
      return false;
    }
    final sink = File(tmpPath).openWrite();
    var received = 0;
    try {
      await for (final chunk in response) {
        sink.add(chunk);
        received += chunk.length;
        onBytes(received);
      }
    } finally {
      await sink.close();
    }
    return true;
  }

  void _deleteTmp(String target) {
    try {
      final tmp = File('$target.tmp');
      if (tmp.existsSync()) tmp.deleteSync();
    } catch (_) {}
  }
}
