// cleona_translate — implementation of the C ABI in cleona_translate.h.
//
// Engine: Bergamot (mozilla/translations, inference/), BlockingService, one
// instance per process, decoder settings as Firefox's translations engine
// worker (S407-BERGAMOT-PROBE.md §6.1). Detector: CLD2 with the small
// "chrome" tables (internal/compile_libs.sh, first library).
//
// Error policy: Marian's ABORT() calls std::abort() unless
// marian::setThrowExceptionOnAbort(true) is set (marian-fork
// src/common/logging.h, ABORT macro; src/common/logging.cpp). The flag is set
// once before the first engine call, and every entry point below catches all
// exceptions, so an engine failure becomes a status code instead of ending
// the process. A model file whose bytes are not the published ones can still
// make the engine read out of bounds; that is why the caller verifies the
// SHA-256 of every file before it calls cleona_translate_model_load().

#include "cleona_translate.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <memory>
#include <mutex>
#include <new>
#include <sstream>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "common/logging.h"
#include "internal/compact_lang_det_impl.h"  // DetectLanguageSummaryV2
#include "public/compact_lang_det.h"
#include "public/encodings.h"  // UNKNOWN_ENCODING for CLDHints
#include "translator/parser.h"
#include "translator/response.h"
#include "translator/response_options.h"
#include "translator/service.h"
#include "translator/translation_model.h"

namespace bergamot = marian::bergamot;

struct cleona_translate_model {
  std::shared_ptr<bergamot::TranslationModel> model;
};

namespace {

std::mutex g_engine_mutex;  // guards g_service and every engine call
std::unique_ptr<bergamot::BlockingService> g_service;
std::once_flag g_abort_flag_once;

char *copy_string(const std::string &s) {
  char *out = static_cast<char *>(std::malloc(s.size() + 1));
  if (out == nullptr) return nullptr;
  std::memcpy(out, s.data(), s.size());
  out[s.size()] = '\0';
  return out;
}

void set_error(char **error_out, const std::string &message) {
  if (error_out == nullptr) return;
  *error_out = copy_string(message);
}

// Strict UTF-8 check (RFC 3629): no overlong forms, no surrogates, nothing
// above U+10FFFF. Embedded NUL bytes are refused as well; neither engine
// expects them in chat text.
bool is_valid_utf8(const unsigned char *s, size_t n) {
  size_t i = 0;
  while (i < n) {
    unsigned char c = s[i];
    if (c == 0) return false;
    if (c < 0x80) {
      i += 1;
      continue;
    }
    size_t len;
    uint32_t cp;
    if ((c & 0xE0) == 0xC0) {
      len = 2;
      cp = c & 0x1F;
    } else if ((c & 0xF0) == 0xE0) {
      len = 3;
      cp = c & 0x0F;
    } else if ((c & 0xF8) == 0xF0) {
      len = 4;
      cp = c & 0x07;
    } else {
      return false;
    }
    if (i + len > n) return false;
    for (size_t k = 1; k < len; ++k) {
      unsigned char cc = s[i + k];
      if ((cc & 0xC0) != 0x80) return false;
      cp = (cp << 6) | (cc & 0x3F);
    }
    if ((len == 2 && cp < 0x80) || (len == 3 && cp < 0x800) ||
        (len == 4 && cp < 0x10000) || cp > 0x10FFFF ||
        (cp >= 0xD800 && cp <= 0xDFFF)) {
      return false;
    }
    i += len;
  }
  return true;
}

bool file_readable(const char *path) {
  FILE *f = std::fopen(path, "rb");
  if (f == nullptr) return false;
  std::fclose(f);
  return true;
}

// YAML double-quoted scalar. Paths come from the app's own model directory,
// but a quote or backslash in a path must not change the configuration.
std::string yaml_quote(const std::string &s) {
  std::string out = "\"";
  for (char ch : s) {
    if (ch == '"' || ch == '\\') out += '\\';
    out += ch;
  }
  out += '"';
  return out;
}

bool has_control_char(const char *s) {
  for (const unsigned char *p = reinterpret_cast<const unsigned char *>(s);
       *p != 0; ++p) {
    if (*p < 0x20) return true;
  }
  return false;
}

std::string model_config(const char *model_path, const char *lex_path,
                         const char *src_vocab_path,
                         const char *trg_vocab_path) {
  std::ostringstream c;
  c << "models: [" << yaml_quote(model_path) << "]\n";
  c << "vocabs: [" << yaml_quote(src_vocab_path) << ", "
    << yaml_quote(trg_vocab_path) << "]\n";
  c << "shortlist: [" << yaml_quote(lex_path) << ", false]\n";
  // Same decoder settings as Firefox's translations engine worker
  // (inference/wasm/tests/engine/translations-engine.worker.mjs, measured in
  // S407-BERGAMOT-PROBE.md §6).
  c << "beam-size: 1\n"
       "normalize: 1.0\n"
       "word-penalty: 0\n"
       "max-length-break: 128\n"
       "mini-batch-words: 1024\n"
       "workspace: 128\n"
       "max-length-factor: 2.0\n"
       "skip-cost: true\n"
       "cpu-threads: 0\n"
       "quiet: true\n"
       "quiet-translation: true\n"
       "gemm-precision: int8shiftAlphaAll\n"
       "alignment: soft\n";
  return c.str();
}

// Caller holds g_engine_mutex.
bergamot::BlockingService &service_locked() {
  std::call_once(g_abort_flag_once,
                 [] { marian::setThrowExceptionOnAbort(true); });
  if (!g_service) {
    bergamot::BlockingService::Config config;
    config.cacheSize = 0;
    g_service.reset(new bergamot::BlockingService(config));
  }
  return *g_service;
}

// Caller holds g_engine_mutex.
std::string translate_locked(cleona_translate_model *first,
                             cleona_translate_model *second, std::string text,
                             int32_t join) {
  bergamot::BlockingService &service = service_locked();
  std::vector<std::string> input;
  input.push_back(std::move(text));
  std::vector<bergamot::ResponseOptions> options(1);
  options[0].concatStrategy = join == CLEONA_TRANSLATE_JOIN_SPACE
                                  ? bergamot::ConcatStrategy::SPACE
                                  : bergamot::ConcatStrategy::FAITHFUL;
  std::vector<bergamot::Response> responses =
      second == nullptr
          ? service.translateMultiple(first->model, std::move(input), options)
          : service.pivotMultiple(first->model, second->model,
                                  std::move(input), options);
  if (responses.size() != 1) {
    throw std::runtime_error("engine returned no response");
  }
  return responses[0].target.text;
}

}  // namespace

extern "C" {

int32_t cleona_translate_abi(void) { return CLEONA_TRANSLATE_ABI; }

int32_t cleona_translate_model_load(const char *model_path,
                                    const char *lex_path,
                                    const char *src_vocab_path,
                                    const char *trg_vocab_path,
                                    cleona_translate_model **model_out,
                                    char **error_out) {
  if (error_out != nullptr) *error_out = nullptr;
  if (model_out == nullptr) return CLEONA_TRANSLATE_ERR_ARGUMENT;
  *model_out = nullptr;
  const char *paths[] = {model_path, lex_path, src_vocab_path, trg_vocab_path};
  for (const char *p : paths) {
    if (p == nullptr || *p == '\0' || has_control_char(p)) {
      set_error(error_out, "model path missing or contains control characters");
      return CLEONA_TRANSLATE_ERR_ARGUMENT;
    }
    if (!file_readable(p)) {
      set_error(error_out, std::string("cannot open model file: ") + p);
      return CLEONA_TRANSLATE_ERR_FILE;
    }
  }
  std::lock_guard<std::mutex> lock(g_engine_mutex);
  try {
    service_locked();
    std::unique_ptr<cleona_translate_model> handle(new cleona_translate_model());
    handle->model = std::make_shared<bergamot::TranslationModel>(
        bergamot::parseOptionsFromString(
            model_config(model_path, lex_path, src_vocab_path, trg_vocab_path),
            /*validate=*/false));
    // Marian loads graph and weights lazily on the first translation
    // (translation_model.cpp, `if (!backend.initialized) loadBackend(...)`).
    // One word here moves every load error into this call.
    translate_locked(handle.get(), nullptr, "Hello", CLEONA_TRANSLATE_JOIN_FAITHFUL);
    *model_out = handle.release();
    return CLEONA_TRANSLATE_OK;
  } catch (const std::bad_alloc &) {
    set_error(error_out, "out of memory while loading the model");
    return CLEONA_TRANSLATE_ERR_MEMORY;
  } catch (const std::exception &e) {
    set_error(error_out, std::string("engine error while loading: ") + e.what());
    return CLEONA_TRANSLATE_ERR_ENGINE;
  } catch (...) {
    set_error(error_out, "unknown engine error while loading");
    return CLEONA_TRANSLATE_ERR_ENGINE;
  }
}

void cleona_translate_model_free(cleona_translate_model *model) {
  if (model == nullptr) return;
  std::lock_guard<std::mutex> lock(g_engine_mutex);
  try {
    delete model;
  } catch (...) {
    // A destructor that throws must not end the process; the memory is lost.
  }
}

int32_t cleona_translate_text(cleona_translate_model *first,
                              cleona_translate_model *second, const char *text,
                              int32_t text_len, int32_t join, char **out_text,
                              char **error_out) {
  if (error_out != nullptr) *error_out = nullptr;
  if (out_text == nullptr) return CLEONA_TRANSLATE_ERR_ARGUMENT;
  *out_text = nullptr;
  if (first == nullptr || text == nullptr || text_len < 0 ||
      text_len > CLEONA_TRANSLATE_MAX_INPUT_BYTES ||
      (join != CLEONA_TRANSLATE_JOIN_FAITHFUL &&
       join != CLEONA_TRANSLATE_JOIN_SPACE)) {
    set_error(error_out, "invalid argument");
    return CLEONA_TRANSLATE_ERR_ARGUMENT;
  }
  const size_t n = static_cast<size_t>(text_len);
  if (!is_valid_utf8(reinterpret_cast<const unsigned char *>(text), n)) {
    set_error(error_out, "input is not valid UTF-8");
    return CLEONA_TRANSLATE_ERR_UTF8;
  }
  std::lock_guard<std::mutex> lock(g_engine_mutex);
  try {
    std::string result = translate_locked(first, second, std::string(text, n), join);
    char *copy = copy_string(result);
    if (copy == nullptr) {
      set_error(error_out, "out of memory");
      return CLEONA_TRANSLATE_ERR_MEMORY;
    }
    *out_text = copy;
    return CLEONA_TRANSLATE_OK;
  } catch (const std::bad_alloc &) {
    set_error(error_out, "out of memory while translating");
    return CLEONA_TRANSLATE_ERR_MEMORY;
  } catch (const std::exception &e) {
    set_error(error_out, std::string("engine error while translating: ") + e.what());
    return CLEONA_TRANSLATE_ERR_ENGINE;
  } catch (...) {
    set_error(error_out, "unknown engine error while translating");
    return CLEONA_TRANSLATE_ERR_ENGINE;
  }
}

int32_t cleona_translate_detect_language(const char *text, int32_t text_len,
                                         char *code_out, int32_t code_capacity,
                                         int32_t *reliable_out,
                                         int32_t *percent_out) {
  if (text == nullptr || text_len < 0 ||
      text_len > CLEONA_TRANSLATE_MAX_INPUT_BYTES || code_out == nullptr ||
      code_capacity < 2 || reliable_out == nullptr || percent_out == nullptr) {
    return CLEONA_TRANSLATE_ERR_ARGUMENT;
  }
  code_out[0] = '\0';
  *reliable_out = 0;
  *percent_out = 0;
  const size_t n = static_cast<size_t>(text_len);
  if (!is_valid_utf8(reinterpret_cast<const unsigned char *>(text), n)) {
    return CLEONA_TRANSLATE_ERR_UTF8;
  }
  try {
    CLD2::Language language3[3];
    int percent3[3] = {0, 0, 0};
    double normalized_score3[3] = {0.0, 0.0, 0.0};
    int text_bytes = 0;
    bool reliable = false;
    // Not CLD2::DetectLanguageSummary: that overload turns UNKNOWN_LANGUAGE
    // into ENGLISH ("Default to English", internal/compact_lang_det.cc), so a
    // post without any language (digits, emoji) was reported as "en" and the
    // user was offered an English model. This is the same core call with the
    // same parameters as that overload, only without the default, so the
    // header's contract ("un" for unknown) holds.
    CLD2::CLDHints hints = {nullptr, "", CLD2::UNKNOWN_ENCODING,
                            CLD2::UNKNOWN_LANGUAGE};
    CLD2::Language lang = CLD2::DetectLanguageSummaryV2(
        text, text_len, /*is_plain_text=*/true, &hints,
        /*allow_extended_lang=*/false, /*flags=*/0,
        /*plus_one=*/CLD2::UNKNOWN_LANGUAGE, language3, percent3,
        normalized_score3, /*resultchunkvector=*/nullptr, &text_bytes,
        &reliable);
    const char *code =
        lang == CLD2::UNKNOWN_LANGUAGE ? "un" : CLD2::LanguageCode(lang);
    if (code == nullptr) code = "un";
    const size_t len = std::strlen(code);
    if (len + 1 > static_cast<size_t>(code_capacity)) {
      return CLEONA_TRANSLATE_ERR_ARGUMENT;
    }
    std::memcpy(code_out, code, len + 1);
    *reliable_out = reliable ? 1 : 0;
    *percent_out = language3[0] == lang ? percent3[0] : 0;
    return CLEONA_TRANSLATE_OK;
  } catch (...) {
    return CLEONA_TRANSLATE_ERR_ENGINE;
  }
}

void cleona_translate_string_free(char *s) { std::free(s); }

}  // extern "C"
