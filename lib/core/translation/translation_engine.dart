/// The engine the translation worker drives (v4_2 §21.7a, D-64).
///
/// The worker isolate talks to the engine only through [TranslationEngine];
/// production uses [BergamotEngine] over `bergamot_ffi.dart`, a smoke hands
/// the worker a stand-in through a [TranslationEngineFactory] — the same
/// worker, queue and timeouts, without the native library.
///
/// Every call blocks; the engine lives in the worker isolate, never in the
/// isolate that serves the IPC socket or the window.
library;

import 'package:cleona/core/translation/bergamot_ffi.dart';

/// The four files of one direction, already checked against their fixed
/// SHA-256 (`translation_models.dart`). A shared vocabulary is passed twice.
class ModelFilePaths {
  final String model;
  final String lex;
  final String srcVocab;
  final String trgVocab;

  const ModelFilePaths({
    required this.model,
    required this.lex,
    required this.srcVocab,
    required this.trgVocab,
  });

  List<String> toList() => [model, lex, srcVocab, trgVocab];

  static ModelFilePaths fromList(List<Object?> l) => ModelFilePaths(
        model: l[0] as String,
        lex: l[1] as String,
        srcVocab: l[2] as String,
        trgVocab: l[3] as String,
      );
}

/// What the worker needs from an engine. Handles are opaque to the worker.
abstract class TranslationEngine {
  /// CLD2's code for [text] and whether CLD2 calls it reliable.
  ({String code, bool reliable}) detect(String text);

  /// Loads one direction. Throws on failure.
  Object load(ModelFilePaths paths);

  /// Translates with [first]; with [second] through the pivot language.
  String translate(Object first, String text, {Object? second});

  void free(Object handle);
}

/// Builds the engine INSIDE the worker isolate. Must be a top-level or
/// static function so the isolate can receive it.
typedef TranslationEngineFactory = TranslationEngine Function();

/// Production factory: Bergamot through libcleona_translate. Throws
/// [TranslationNotAvailableException] when the library is missing.
TranslationEngine bergamotEngineFactory() => BergamotEngine(BergamotFFI());

class BergamotEngine implements TranslationEngine {
  final BergamotFFI _ffi;
  BergamotEngine(this._ffi);

  @override
  ({String code, bool reliable}) detect(String text) {
    final d = _ffi.detectLanguage(text);
    return (code: d.cld2Code, reliable: d.reliable);
  }

  @override
  Object load(ModelFilePaths paths) => _ffi.loadModel(
        modelPath: paths.model,
        lexPath: paths.lex,
        srcVocabPath: paths.srcVocab,
        trgVocabPath: paths.trgVocab,
      );

  @override
  String translate(Object first, String text, {Object? second}) =>
      // The source's whitespace is kept: a post's line breaks stay where
      // the sender put them.
      _ffi.translate(first as BergamotModel, text,
          second: second as BergamotModel?, joinWithSpace: false);

  @override
  void free(Object handle) => _ffi.freeModel(handle as BergamotModel);
}
