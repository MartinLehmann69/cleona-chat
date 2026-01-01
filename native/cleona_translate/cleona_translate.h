/*
 * cleona_translate — C ABI around the Bergamot translation engine
 * (mozilla/translations, directory inference/) and the CLD2 language
 * detector, for on-device translation of incoming messages
 * (v4_2 §21.7a, D-64).
 *
 * Contract:
 *  - Nothing in this library ends the process on bad input. Every engine
 *    failure (Marian ABORT, C++ exception, allocation failure) is caught at
 *    this boundary and returned as a status code plus a message.
 *  - The library never downloads and never verifies model files. The caller
 *    checks the SHA-256 of every file against the pinned catalog BEFORE it
 *    passes a path here (lib/core/translation/model_catalog.dart). A file
 *    that passes the checksum is the file Mozilla published; the checksum is
 *    what keeps a corrupted or swapped file away from the engine.
 *  - All text is UTF-8. Input is validated; invalid UTF-8 is refused with
 *    CLEONA_TRANSLATE_ERR_UTF8 and never reaches the engine.
 *  - Strings returned through `char **` out-parameters are allocated by this
 *    library and must be released with cleona_translate_string_free().
 *  - Translation calls are serialised inside the library (one engine
 *    instance per process); callers run them off the UI thread.
 *
 * Build: scripts/build-android-libs.sh translate, scripts/build-ios-libs.sh
 * translate, scripts/build-macos-libs.sh cleona_translate,
 * scripts/build-translate-linux.sh. Sources of Bergamot and CLD2 are fetched
 * at a pinned commit by scripts/lib/translate-sources.sh, never vendored.
 */
#ifndef CLEONA_TRANSLATE_H
#define CLEONA_TRANSLATE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#define CLEONA_TRANSLATE_EXPORT __declspec(dllexport)
#else
#define CLEONA_TRANSLATE_EXPORT __attribute__((visibility("default")))
#endif

/* Bumped whenever a signature or a status code below changes meaning.
 * lib/core/translation/bergamot_ffi.dart refuses a library whose number
 * differs from the one it was written against. */
#define CLEONA_TRANSLATE_ABI 1

/* Status codes. 0 is success, everything else is negative. */
#define CLEONA_TRANSLATE_OK 0
#define CLEONA_TRANSLATE_ERR_ARGUMENT (-1) /* NULL pointer, empty path, length out of range */
#define CLEONA_TRANSLATE_ERR_FILE (-2)     /* a model file cannot be opened for reading */
#define CLEONA_TRANSLATE_ERR_ENGINE (-3)   /* Bergamot/Marian reported an error (exception or ABORT) */
#define CLEONA_TRANSLATE_ERR_UTF8 (-4)     /* input is not valid UTF-8 */
#define CLEONA_TRANSLATE_ERR_MEMORY (-5)   /* allocation failed */

/* Upper bound for one input text in bytes. A chat message is far below it;
 * the bound keeps a single call from holding the engine for minutes. */
#define CLEONA_TRANSLATE_MAX_INPUT_BYTES (256 * 1024)

/* Concatenation of translated sentences (Bergamot ConcatStrategy):
 * FAITHFUL copies the whitespace between source sentences, SPACE puts one
 * space between target sentences. SPACE is right when the target language
 * separates words with spaces and the source language does not (ja→en);
 * see S407-BERGAMOT-PROBE.md §6.4. */
#define CLEONA_TRANSLATE_JOIN_FAITHFUL 0
#define CLEONA_TRANSLATE_JOIN_SPACE 1

typedef struct cleona_translate_model cleona_translate_model;

/* Returns CLEONA_TRANSLATE_ABI of the compiled library. */
CLEONA_TRANSLATE_EXPORT int32_t cleona_translate_abi(void);

/* Loads one translation direction from four files (all checksum-verified by
 * the caller). A model with one shared vocabulary passes the same path for
 * src_vocab_path and trg_vocab_path. The first translation of a single word
 * runs inside this call, so a broken model fails here and not on the first
 * message.
 * Returns CLEONA_TRANSLATE_OK and stores the handle in *model_out, or a
 * negative status; on failure *error_out (if not NULL) receives a message. */
CLEONA_TRANSLATE_EXPORT int32_t cleona_translate_model_load(
    const char *model_path, const char *lex_path, const char *src_vocab_path,
    const char *trg_vocab_path, cleona_translate_model **model_out,
    char **error_out);

/* Releases a model. NULL is ignored. The model must not be in use. */
CLEONA_TRANSLATE_EXPORT void cleona_translate_model_free(
    cleona_translate_model *model);

/* Translates `text` (UTF-8, `text_len` bytes, no terminator needed).
 * `second` is NULL for a direct direction; otherwise the text is translated
 * with `first` into the pivot language (English) and then with `second`.
 * `join` is one of CLEONA_TRANSLATE_JOIN_*.
 * On success *out_text receives a NUL-terminated UTF-8 string. */
CLEONA_TRANSLATE_EXPORT int32_t cleona_translate_text(
    cleona_translate_model *first, cleona_translate_model *second,
    const char *text, int32_t text_len, int32_t join, char **out_text,
    char **error_out);

/* Detects the language of `text` with CLD2 (plain text, UTF-8).
 * Writes the CLD2 language code into `code_out` (NUL-terminated, at most
 * code_capacity bytes including the terminator). The code is CLD2's own:
 * "un" for unknown, "iw" for Hebrew, "zh" / "zh-Hant" for Chinese; the Dart
 * side maps it to the catalog codes. *reliable_out is 1 when CLD2 marks the
 * result reliable, else 0. *percent_out is the share (0..100) of the text
 * attributed to that language. */
CLEONA_TRANSLATE_EXPORT int32_t cleona_translate_detect_language(
    const char *text, int32_t text_len, char *code_out, int32_t code_capacity,
    int32_t *reliable_out, int32_t *percent_out);

/* Releases a string returned by this library. NULL is ignored. */
CLEONA_TRANSLATE_EXPORT void cleona_translate_string_free(char *s);

#ifdef __cplusplus
}
#endif

#endif /* CLEONA_TRANSLATE_H */
