# libcleona_translate — on-device translation of incoming messages
# (v4_2 §21.7a, D-64): a thin C ABI (cleona_translate.h) around Bergamot
# (mozilla/translations, directory inference/, MPL-2.0) and the CLD2
# language detector (Apache-2.0).
#
# NO VENDORED SOURCES. Bergamot and CLD2 are fetched at a pinned commit, with
# their commit ids and the PCRE2 tarball SHA-256 verified, by
# scripts/lib/translate-sources.sh; the build scripts pass the two source
# directories in:
#   -DCLEONA_TRANSLATE_BERGAMOT_SRC=<checkout>/inference
#   -DCLEONA_TRANSLATE_CLD2_SRC=<cld2 checkout>
# The same script applies the build edits B-1(a) (pathie-cpp without iconv
# and glob on Android, so minSdk 24 stays; owner S457 E-17 "Ü2 … a") and
# switches PCRE2's JIT off; both are code in this repository, run at build
# time, checked with grep afterwards.
#
# Engine variants (S407-BERGAMOT-PROBE.md §3):
#   x86_64 (Linux, Android emulator, Windows): USE_WASM_COMPATIBLE_SOURCE=ON —
#     intgemm + onnx sgemm, no BLAS needed (B-3).
#   arm64 (Android, iOS, macOS): ruy for int8 and sgemm; Apple Accelerate off,
#     so all ARM targets run the path measured on the Pixel 8 Pro.
# The build scripts set those cache options; this file only adds what the
# upstream build misses on ARM (B-2, below).
#
# Platforms: SHARED everywhere except iOS, where Apple forbids own dylibs and
# the library is STATIC (same switch as native/cleona_link). On iOS the build
# script merges this archive with every engine archive into one
# (scripts/build-ios-libs.sh, build_bergamot).

cmake_minimum_required(VERSION 3.20)

project(cleona_translate
        VERSION 1.0.0
        LANGUAGES C CXX
        DESCRIPTION "Cleona on-device translation (Bergamot + CLD2)")

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
# Every engine archive ends up inside a shared library.
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

set(CLEONA_TRANSLATE_BERGAMOT_SRC "" CACHE PATH "mozilla/translations checkout, directory inference/")
set(CLEONA_TRANSLATE_CLD2_SRC "" CACHE PATH "CLD2 checkout (CLD2Owners/cld2)")
foreach(_src_var CLEONA_TRANSLATE_BERGAMOT_SRC CLEONA_TRANSLATE_CLD2_SRC)
  if(NOT ${_src_var} OR NOT IS_DIRECTORY "${${_src_var}}")
    message(FATAL_ERROR "${_src_var} is not set or not a directory. Fetch the "
            "sources with scripts/lib/translate-sources.sh (called by the build "
            "scripts); building without them is not supported.")
  endif()
endforeach()

# ── B-2: ARM switches for the Bergamot part (S407-BERGAMOT-PROBE.md §3.2) ──
# marian-fork sets ARM;FMA;SSE, USE_RUY_SGEMM and -flax-vector-conversions only
# in its own directory scope (marian-fork/CMakeLists.txt:68-103). The sibling
# target bergamot-translator-source includes Marian headers that need them and
# fails on ARM without (simd_utils.h FE_TOWARDZERO, operators.h _mm_*). Setting
# them globally before add_subdirectory is the fix that built and translated
# correctly in the probe (Android arm64, Pixel 8 Pro).
set(_cleona_translate_arm OFF)
if(CMAKE_SYSTEM_PROCESSOR MATCHES "aarch64|arm64|ARM64" OR CMAKE_OSX_ARCHITECTURES MATCHES "arm64")
  set(_cleona_translate_arm ON)
endif()
if(_cleona_translate_arm)
  add_compile_definitions(ARM FMA SSE USE_RUY_SGEMM=1)
  add_compile_options(-flax-vector-conversions)
endif()

# ── Windows (MSVC), built by windows/provision-translate.ps1 ──────────────
# Static C runtime (/MT) for every target: marian-fork and the Bergamot top
# level write /MT into their CMAKE_CXX_FLAGS_RELEASE (marian-fork/
# CMakeLists.txt:229, inference/CMakeLists.txt MSVC block) and sentencepiece
# replaces /MD by /MT (sentencepiece/CMakeLists.txt:58-62); our own targets
# must match or the link mixes two C runtimes. PCRE2 is linked as a static
# library there; pcre2.h declares its API dllimport unless PCRE2_STATIC is
# defined (pcre2.h: `#if defined(_WIN32) && !defined(PCRE2_STATIC)`), and
# ssplit does not define it. Directory scope, before add_subdirectory, so the
# engine directories inherit it (same mechanism as B-2 above).
if(MSVC)
  set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
  add_compile_definitions(PCRE2_STATIC)
endif()

add_subdirectory("${CLEONA_TRANSLATE_BERGAMOT_SRC}" bergamot EXCLUDE_FROM_ALL)

# ── CLD2, small ("chrome") tables ─────────────────────────────────────────
# Source list = the first library of CLD2's own internal/compile_libs.sh
# (libcld2.so), at the pinned commit.
set(CLD2_INTERNAL "${CLEONA_TRANSLATE_CLD2_SRC}/internal")
set(CLD2_SOURCES
    cldutil.cc cldutil_shared.cc compact_lang_det.cc compact_lang_det_hint_code.cc
    compact_lang_det_impl.cc debug.cc fixunicodevalue.cc
    generated_entities.cc generated_language.cc generated_ulscript.cc
    getonescriptspan.cc lang_script.cc offsetmap.cc scoreonescriptspan.cc
    tote.cc utf8statetable.cc
    cld_generated_cjk_uni_prop_80.cc cld2_generated_cjk_compatible.cc
    cld_generated_cjk_delta_bi_4.cc generated_distinct_bi_0.cc
    cld2_generated_quadchrome_2.cc cld2_generated_deltaoctachrome.cc
    cld2_generated_distinctoctachrome.cc cld_generated_score_quad_octa_2.cc)
list(TRANSFORM CLD2_SOURCES PREPEND "${CLD2_INTERNAL}/")
add_library(cleona_cld2 STATIC ${CLD2_SOURCES})
# CLD2 (2015) predates C++17; its generated tables narrow integer constants in
# brace initialisers, which C++11 and later reject unless the warning is off.
set_target_properties(cleona_cld2 PROPERTIES CXX_STANDARD 11)
if(NOT MSVC)
  target_compile_options(cleona_cld2 PRIVATE -Wno-narrowing -w)
else()
  # MSVC reports the same narrowing as warning C4838; /w as -w above.
  target_compile_options(cleona_cld2 PRIVATE /w)
endif()
target_include_directories(cleona_cld2 PUBLIC "${CLEONA_TRANSLATE_CLD2_SRC}")

# ── The C ABI ─────────────────────────────────────────────────────────────
if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
  add_library(cleona_translate STATIC cleona_translate.cpp)
else()
  add_library(cleona_translate SHARED cleona_translate.cpp)
endif()
if(WIN32)
  set_target_properties(cleona_translate PROPERTIES PREFIX "")
endif()
target_include_directories(cleona_translate PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(cleona_translate PRIVATE bergamot-translator-source cleona_cld2)
set_target_properties(cleona_translate PROPERTIES
                      CXX_VISIBILITY_PRESET hidden
                      VISIBILITY_INLINES_HIDDEN ON)

# marian-fork sets directory-scoped definitions/options (USE_INTGEMM,
# ARM/FMA/SSE, USE_RUY_SGEMM, -flax-vector-conversions, …) and puts -D flags
# into its directory-scoped CMAKE_CXX_FLAGS (-DUSE_SENTENCEPIECE,
# -D_USE_INTERNAL_STRING_VIEW). The included engine headers depend on them;
# this translation unit must see the same set as the engine library, or both
# disagree about struct layouts (S407-BERGAMOT-PROBE.md B-2, point 5).
set(_marian_dir "${CLEONA_TRANSLATE_BERGAMOT_SRC}/marian-fork")
get_directory_property(_marian_defs DIRECTORY "${_marian_dir}" COMPILE_DEFINITIONS)
get_directory_property(_marian_opts DIRECTORY "${_marian_dir}" COMPILE_OPTIONS)
target_compile_definitions(cleona_translate PRIVATE ${_marian_defs})
target_compile_options(cleona_translate PRIVATE ${_marian_opts})
get_directory_property(_marian_cxx_flags DIRECTORY "${_marian_dir}" DEFINITION CMAKE_CXX_FLAGS)
separate_arguments(_marian_cxx_flag_list UNIX_COMMAND "${_marian_cxx_flags}")
foreach(_flag ${_marian_cxx_flag_list})
  # "/D…": MSVC spelling (marian-fork/CMakeLists.txt:228, /DUNICODE etc.).
  if(_flag MATCHES "^-D|^/D|^-march|^-msse|^-mavx")
    target_compile_options(cleona_translate PRIVATE ${_flag})
  endif()
endforeach()
message(STATUS "cleona_translate: marian definitions: ${_marian_defs}")
message(STATUS "cleona_translate: marian CMAKE_CXX_FLAGS: ${_marian_cxx_flags}")

# Export exactly the cleona_translate_* functions. The engine archives carry
# default visibility; without these flags every Marian, sentencepiece and
# protobuf-lite symbol would be exported from the shared library.
if(NOT CMAKE_SYSTEM_NAME STREQUAL "iOS")
  if(APPLE)
    target_link_options(cleona_translate PRIVATE "LINKER:-exported_symbol,_cleona_translate_*")
  elseif(NOT MSVC)
    target_link_options(cleona_translate PRIVATE "LINKER:--exclude-libs,ALL")
  endif()
endif()
