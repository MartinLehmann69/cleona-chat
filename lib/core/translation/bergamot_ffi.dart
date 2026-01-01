/// FFI bindings for libcleona_translate: on-device translation with Bergamot
/// and language detection with CLD2 (v4_2 §21.7a, D-64).
///
/// The C ABI is `native/cleona_translate/cleona_translate.h`. The library
/// never ends the process on an engine error; every failure comes back as a
/// status code and is raised here as [TranslationEngineException].
///
/// Callers must verify the SHA-256 of every model file against
/// `model_catalog.dart` BEFORE [BergamotFFI.loadModel]. The library does not
/// check files; a corrupted file can make the engine read out of bounds.
///
/// All calls block: loading a model takes 0.2–0.5 s, a translation
/// 40–550 ms (S407-BERGAMOT-PROBE.md §6). Run them off the UI isolate.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/platform/app_paths.dart';

// ── Native function types (cleona_translate.h) ─────────────────────────────

typedef _AbiNative = Int32 Function();
typedef _AbiDart = int Function();

typedef _ModelLoadNative = Int32 Function(Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Pointer<Void>>, Pointer<Pointer<Utf8>>);
typedef _ModelLoadDart = int Function(Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Pointer<Void>>, Pointer<Pointer<Utf8>>);

typedef _ModelFreeNative = Void Function(Pointer<Void>);
typedef _ModelFreeDart = void Function(Pointer<Void>);

typedef _TranslateNative = Int32 Function(Pointer<Void>, Pointer<Void>,
    Pointer<Uint8>, Int32, Int32, Pointer<Pointer<Utf8>>, Pointer<Pointer<Utf8>>);
typedef _TranslateDart = int Function(Pointer<Void>, Pointer<Void>,
    Pointer<Uint8>, int, int, Pointer<Pointer<Utf8>>, Pointer<Pointer<Utf8>>);

typedef _DetectNative = Int32 Function(
    Pointer<Uint8>, Int32, Pointer<Utf8>, Int32, Pointer<Int32>, Pointer<Int32>);
typedef _DetectDart = int Function(
    Pointer<Uint8>, int, Pointer<Utf8>, int, Pointer<Int32>, Pointer<Int32>);

typedef _StringFreeNative = Void Function(Pointer<Utf8>);
typedef _StringFreeDart = void Function(Pointer<Utf8>);

/// ABI number this binding was written against (`CLEONA_TRANSLATE_ABI`).
const int kTranslateAbi = 1;

/// `CLEONA_TRANSLATE_MAX_INPUT_BYTES`.
const int kTranslateMaxInputBytes = 256 * 1024;

/// Status codes of cleona_translate.h.
class TranslateStatus {
  static const int ok = 0;
  static const int argument = -1;
  static const int file = -2;
  static const int engine = -3;
  static const int utf8 = -4;
  static const int memory = -5;
}

/// The native library is missing or has a different ABI.
class TranslationNotAvailableException implements Exception {
  final String message;
  TranslationNotAvailableException(this.message);
  @override
  String toString() => 'TranslationNotAvailableException: $message';
}

/// The engine refused a call; [status] is one of [TranslateStatus].
class TranslationEngineException implements Exception {
  final int status;
  final String message;
  TranslationEngineException(this.status, this.message);
  @override
  String toString() => 'TranslationEngineException($status): $message';
}

/// One loaded translation direction. Free it with [BergamotFFI.freeModel].
class BergamotModel {
  Pointer<Void> _handle;
  BergamotModel._(this._handle);
  bool get isFreed => _handle == nullptr;
}

/// Result of [BergamotFFI.detectLanguage]. [cld2Code] is CLD2's own code
/// ("un" = unknown, "iw" = Hebrew, "zh"/"zh-Hant" = Chinese); map it with
/// `catalogLanguageForDetected` in model_catalog.dart.
class DetectedLanguage {
  final String cld2Code;
  final bool reliable;
  final int percent;
  const DetectedLanguage(this.cld2Code, this.reliable, this.percent);
}

class BergamotFFI {
  static final _log = CLogger.get('bergamot-ffi', profileDir: AppPaths.dataDir);

  late final DynamicLibrary _lib;
  late final _ModelLoadDart _modelLoad;
  late final _ModelFreeDart _modelFree;
  late final _TranslateDart _translate;
  late final _DetectDart _detect;
  late final _StringFreeDart _stringFree;

  /// Loads the library and checks its ABI number.
  /// Throws [TranslationNotAvailableException].
  BergamotFFI() {
    _lib = _open();
    try {
      final abi = _lib.lookupFunction<_AbiNative, _AbiDart>('cleona_translate_abi')();
      if (abi != kTranslateAbi) {
        throw TranslationNotAvailableException(
            'libcleona_translate has ABI $abi, this build expects $kTranslateAbi');
      }
      _modelLoad = _lib.lookupFunction<_ModelLoadNative, _ModelLoadDart>(
          'cleona_translate_model_load');
      _modelFree = _lib.lookupFunction<_ModelFreeNative, _ModelFreeDart>(
          'cleona_translate_model_free');
      _translate = _lib.lookupFunction<_TranslateNative, _TranslateDart>(
          'cleona_translate_text');
      _detect = _lib.lookupFunction<_DetectNative, _DetectDart>(
          'cleona_translate_detect_language');
      _stringFree = _lib.lookupFunction<_StringFreeNative, _StringFreeDart>(
          'cleona_translate_string_free');
    } on ArgumentError catch (e) {
      throw TranslationNotAvailableException('symbol missing: $e');
    }
  }

  static String get _libName {
    if (Platform.isWindows) return 'cleona_translate.dll';
    if (Platform.isMacOS) return 'libcleona_translate.dylib';
    return 'libcleona_translate.so';
  }

  static DynamicLibrary _open() {
    // iOS: statically linked into the Runner image.
    if (Platform.isIOS) return DynamicLibrary.process();
    final name = _libName;
    final sep = Platform.pathSeparator;
    final candidates = <String>[
      name,
      '${AppPaths.bundleLibDir}$sep$name',
      // Windows: the bundle's top directory holds the DLLs (the daemon runs
      // from bin\) — as `elligator_ffi.dart` looks them up.
      if (Platform.isWindows) '${AppPaths.bundleDir}$sep$name',
      if (Platform.isMacOS) '${AppPaths.macFrameworksDir}/$name',
      if (Platform.isLinux) 'build/cleona_translate/linux-x86_64/$name',
    ];
    for (final path in candidates) {
      try {
        final lib = DynamicLibrary.open(path);
        _log.info('Loaded translation library from: $path');
        return lib;
      } catch (e) {
        _log.debug('translation library not at $path: $e');
      }
    }
    throw TranslationNotAvailableException('$name not found');
  }

  /// Loads one direction from checksum-verified files. A model with one
  /// shared vocabulary passes the same path twice.
  BergamotModel loadModel({
    required String modelPath,
    required String lexPath,
    required String srcVocabPath,
    required String trgVocabPath,
  }) {
    final paths = [modelPath, lexPath, srcVocabPath, trgVocabPath]
        .map((p) => p.toNativeUtf8())
        .toList();
    final out = calloc<Pointer<Void>>();
    final err = calloc<Pointer<Utf8>>();
    try {
      final status =
          _modelLoad(paths[0], paths[1], paths[2], paths[3], out, err);
      if (status != TranslateStatus.ok) {
        throw TranslationEngineException(status, _takeString(err.value) ?? 'load failed');
      }
      return BergamotModel._(out.value);
    } finally {
      for (final p in paths) {
        malloc.free(p);
      }
      calloc.free(out);
      calloc.free(err);
    }
  }

  void freeModel(BergamotModel model) {
    if (model.isFreed) return;
    _modelFree(model._handle);
    model._handle = nullptr;
  }

  /// Translates [text] with [first]; with [second] the text goes through the
  /// pivot language (English) first. [joinWithSpace] selects
  /// `CLEONA_TRANSLATE_JOIN_SPACE` (one space between target sentences)
  /// instead of copying the source's whitespace.
  String translate(BergamotModel first, String text,
      {BergamotModel? second, bool joinWithSpace = false}) {
    if (first.isFreed || (second?.isFreed ?? false)) {
      throw TranslationEngineException(TranslateStatus.argument, 'model already freed');
    }
    final bytes = utf8.encode(text);
    if (bytes.length > kTranslateMaxInputBytes) {
      throw TranslationEngineException(TranslateStatus.argument, 'text too long');
    }
    final buf = _copyBytes(bytes);
    final out = calloc<Pointer<Utf8>>();
    final err = calloc<Pointer<Utf8>>();
    try {
      final status = _translate(first._handle, second?._handle ?? nullptr, buf,
          bytes.length, joinWithSpace ? 1 : 0, out, err);
      if (status != TranslateStatus.ok) {
        throw TranslationEngineException(status, _takeString(err.value) ?? 'translate failed');
      }
      return _takeString(out.value) ?? '';
    } finally {
      malloc.free(buf);
      calloc.free(out);
      calloc.free(err);
    }
  }

  /// Detects the language of [text] with CLD2.
  DetectedLanguage detectLanguage(String text) {
    final bytes = utf8.encode(text);
    if (bytes.length > kTranslateMaxInputBytes) {
      throw TranslationEngineException(TranslateStatus.argument, 'text too long');
    }
    const capacity = 16;
    final buf = _copyBytes(bytes);
    final code = calloc<Uint8>(capacity);
    final reliable = calloc<Int32>();
    final percent = calloc<Int32>();
    try {
      final status = _detect(buf, bytes.length, code.cast<Utf8>(), capacity,
          reliable, percent);
      if (status != TranslateStatus.ok) {
        throw TranslationEngineException(status, 'language detection failed');
      }
      return DetectedLanguage(
          code.cast<Utf8>().toDartString(), reliable.value == 1, percent.value);
    } finally {
      malloc.free(buf);
      calloc.free(code);
      calloc.free(reliable);
      calloc.free(percent);
    }
  }

  // At least one byte, so an empty text still gets a valid pointer.
  static Pointer<Uint8> _copyBytes(Uint8List bytes) {
    final buf = malloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    buf.asTypedList(bytes.isEmpty ? 1 : bytes.length).setAll(0, bytes);
    return buf;
  }

  String? _takeString(Pointer<Utf8> p) {
    if (p == nullptr) return null;
    try {
      return p.toDartString();
    } finally {
      _stringFree(p);
    }
  }
}
