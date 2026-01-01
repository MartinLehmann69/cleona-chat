# Project-level configuration.
cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "cleona")
# The unique GTK application identifier for this application. See:
# https://wiki.gnome.org/HowDoI/ChooseApplicationID
set(APPLICATION_ID "chat.cleona.cleona")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(SET CMP0063 NEW)

# Load bundled libraries from the lib/ directory relative to the binary.
set(CMAKE_INSTALL_RPATH "$ORIGIN/lib")

# By default, "installing" just makes a relocatable bundle in the build
# directory. Set before any step that can stop the configure (the
# cleona_translate build below ends in FATAL_ERROR when it fails): a configure
# that stopped earlier left CMAKE_INSTALL_PREFIX=/usr/local in the cache, and
# the next run, no longer "initialized to default", installed there —
# "file INSTALL cannot copy file … to /usr/local/cleona: Permission denied"
# (S467, vm-deploy after a failed translate build).
set(BUILD_BUNDLE_DIR "${PROJECT_BINARY_DIR}/bundle")
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()

# Root filesystem for cross-building.
if(FLUTTER_TARGET_PLATFORM_SYSROOT)
  set(CMAKE_SYSROOT ${FLUTTER_TARGET_PLATFORM_SYSROOT})
  set(CMAKE_FIND_ROOT_PATH ${CMAKE_SYSROOT})
  set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
  set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
  set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
  set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
endif()

# Define build configuration options.
if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE "Debug" CACHE
    STRING "Flutter build mode" FORCE)
  set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
    "Debug" "Profile" "Release")
endif()

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_14)
  target_compile_options(${TARGET} PRIVATE -Wall -Werror)
  target_compile_options(${TARGET} PRIVATE "$<$<NOT:$<CONFIG:Debug>>:-O3>")
  target_compile_definitions(${TARGET} PRIVATE "$<$<NOT:$<CONFIG:Debug>>:NDEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# === Network channel of the bundle (data/channel) ===
# Derived from --dart-define=NETWORK_CHANNEL, the same define that goes into
# libapp.so, so every `flutter build linux` carries the file — the lab build
# exactly like the release build (S413-13); scripts/release-build.sh only
# checks it. One module for Linux and Windows; the rule is described there.
include("${CMAKE_SOURCE_DIR}/../native/cleona_channel/network_channel.cmake")
cleona_network_channel_file(
  "${FLUTTER_MANAGED_DIR}/ephemeral/generated_config.cmake" CLEONA_CHANNEL_FILE)

# System-level dependencies.
find_package(PkgConfig REQUIRED)
pkg_check_modules(GTK REQUIRED IMPORTED_TARGET gtk+-3.0)

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")

# === cleona_net shim (libcleona_net.so) ===
# Direct-syscall UDP send-path — see Cleona_Chat_Architecture_v3_0.md §4.5.2.
# Built here, installed below into bundle/lib/ after the Flutter bundle wipe.
add_subdirectory("${CMAKE_SOURCE_DIR}/../native/cleona_net" "${CMAKE_BINARY_DIR}/cleona_net_build")

# === libopus (audio codec, V1.8/V1.9) ===
# Built from the pinned Xiph upstream source — same LIBOPUS_VERSION as
# scripts/build-android-libs.sh / scripts/build-ios-libs.sh /
# scripts/build-macos-libs.sh / windows/provision-opus.ps1. One version across
# all five platforms is deliberate, same reasoning as
# windows/provision-liboqs.ps1's version-drift comment: opus_ffi.dart (V1.9)
# talks Opus with a peer over the wire, and a version drift there is a
# correctness risk, not a cosmetic packaging detail.
#
# Deliberately NOT a system libopus-dev dependency the way libsodium is
# (a package dependency, scripts/build-linux-packages.sh): a distro
# package is whatever that distro happens to ship, not a pin, and the other
# four platforms already build this exact tag from source (see
# scripts/build-ios-libs.sh's build_libopus(), the template for all three
# platforms this package adds).
#
# FetchContent clones the tag into CMAKE_BINARY_DIR/_deps only on the FIRST
# configure of a given build/ directory — a rebuild in the same tree needs no
# network. A fresh `flutter clean` (or a first build in a new worktree) does
# need network access for this one dependency; every other Linux dependency in
# this file (GTK, libpipewire, webrtc-audio-processing) already comes from the
# system and needs none.
include(FetchContent)
set(CLEONA_OPUS_VERSION "1.5.2")
set(OPUS_BUILD_SHARED_LIBRARY ON CACHE BOOL "" FORCE)
set(OPUS_BUILD_TESTING OFF CACHE BOOL "" FORCE)
set(OPUS_BUILD_PROGRAMS OFF CACHE BOOL "" FORCE)
set(OPUS_INSTALL_PKG_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
set(OPUS_INSTALL_CMAKE_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
FetchContent_Declare(cleona_opus_src
    GIT_REPOSITORY https://github.com/xiph/opus.git
    GIT_TAG        "v${CLEONA_OPUS_VERSION}"
    GIT_SHALLOW    TRUE
)
FetchContent_MakeAvailable(cleona_opus_src)
# opus_ffi.dart (V1.9) loads libopus.so by symbol name via dart:ffi — it needs
# no C header at runtime. Clearing PUBLIC_HEADER makes that explicit and
# silences a CMake dev warning ("Target opus has PUBLIC_HEADER files but no
# PUBLIC_HEADER DESTINATION") from the plain install(TARGETS opus ...) below,
# which installs LIBRARY only on purpose.
set_target_properties(opus PROPERTIES PUBLIC_HEADER "")

# === cleona_voice (libcleona_voice.so) — V1.1, PipeWire ===
# Built from native/cleona_voice/, installed into bundle/lib/ for FFI loading.
# Same install pattern as cleona_net: the install(TARGETS)
# directive lives further down, after the bundle REMOVE_RECURSE block.
# CLEONA_VOICE_BUILD_MOCK is intentionally left at its default (ON): Check 15
# (scripts/preflight.sh) only forbids REFERENCING the mock target from a
# production build file (below, nothing names `cleona_voice_mock`), and the
# mock target still needs to exist for native/cleona_voice/test's conformance
# harness (built as a subdirectory of the same CMake tree) to have something
# to link against in link mode (BUGFIX_CURRENT.md AV-V1.1 §1).
set(CLEONA_VOICE_BUILD_SMOKE OFF CACHE BOOL "" FORCE)
add_subdirectory("${CMAKE_SOURCE_DIR}/../native/cleona_voice" "${CMAKE_BINARY_DIR}/cleona_voice_build")

# === cleona_link (libcleona_link.so) — V4 Elligator2 shim, migration plan §4d ===
# Built from native/cleona_link/ (vendored Monocypher 4.0.3, no external deps),
# installed into bundle/lib/ for FFI loading — same install pattern as
# cleona_net/cleona_voice: the install(TARGETS) directive lives further down,
# after the bundle REMOVE_RECURSE block.
# CLEONA_LINK_BUILD_SMOKE=OFF: the step-0 gate (smoke_link_elligator +
# the deliberately broken cleona_link_saboteur library it links against) is a
# standalone-build concern (native/cleona_link/CMakeLists.txt header); neither
# executable nor saboteur belongs in a production build tree. OFF also keeps
# the saboteur .so from ever sitting next to the real one in the build dir.
set(CLEONA_LINK_BUILD_SMOKE OFF CACHE BOOL "" FORCE)
add_subdirectory("${CMAKE_SOURCE_DIR}/../native/cleona_link" "${CMAKE_BINARY_DIR}/cleona_link_build")

# === cleona_webrtc (libcleona_webrtc.so) — WebRTC door, D-176 (2) ===
# Linux is door and caller (S461 E-20 "g-8 b": libwebrtc; S462 E-3). Built
# from native/cleona_webrtc/ against the pinned libwebrtc m160.8195.0.1 —
# the first configure loads and verifies it once (scripts/fetch-libwebrtc.sh,
# a cache outside git) and fails on any hash mismatch; there is no silent
# skeleton on Linux. Installed into bundle/lib/ — same pattern as
# cleona_link (install(TARGETS) further down). The library carries
# libwebrtc, BoringSSL and libc++ inside and exports only cleona_webrtc_*;
# licence texts: assets/licenses/libwebrtc.txt.
add_subdirectory("${CMAKE_SOURCE_DIR}/../native/cleona_webrtc" "${CMAKE_BINARY_DIR}/cleona_webrtc_build")

# === liboqs (liboqs.so) — S410, finding I-6 ===
# Packaged by no distribution Cleona targets, so every Linux bundle carries
# it. Built from the pinned 0.15.0 source (SHA-256 of the archive, the same
# commit Windows pins) by linux/liboqs, which scripts/build-daemon.sh
# builds too — one pin for window and daemon. The loader looks for it in
# bundle/lib FIRST (lib/core/platform/linux_native_libraries.dart).
# scripts/release-build.sh (linux_bundle_check) refuses a bundle without it.
add_subdirectory("${CMAKE_SOURCE_DIR}/liboqs" "${CMAKE_BINARY_DIR}/cleona_oqs_build")
add_dependencies(${BINARY_NAME} cleona_oqs)

# === cleona_translate (libcleona_translate.so) — S462 TR-1 ===
# On-device translation of received posts (v4_2 §21.7a, D-64, D-175):
# Bergamot + CLD2 behind the C ABI of native/cleona_translate/. The window
# and the daemon open it from bundle/lib/ (lib/core/translation/
# bergamot_ffi.dart, AppPaths.bundleLibDir); until S462 no Linux bundle
# carried it and translation was unavailable on Linux.
#
# Built apart by scripts/build-translate-linux.sh into
# build/cleona_translate/linux-x86_64/ from the sources
# scripts/lib/translate-sources.sh pins and verifies — not an
# add_subdirectory, because the engine's directories overwrite
# CMAKE_CXX_FLAGS and cache options and would do so inside this build tree
# (same reason as windows/runner/CMakeLists.txt, cleona_translate.dll).
# Same rule as the Windows package: built when the library is missing OR
# its inputs stamp differs from the inputs (`--check`); the script alone
# knows the inputs. The engine is built with the system's default compiler,
# as measured in S407-BERGAMOT-PROBE.md (GCC), not with the clang the
# Flutter tool hands this configure through CC/CXX. The work directory lies
# in this build tree, so two trees never share one.
# No hand-placed fallback and no skip: a configure that cannot produce the
# library fails.
if(NOT CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64)$")
  message(FATAL_ERROR "cleona_translate: scripts/build-translate-linux.sh builds "
          "x86_64 only; no Linux bundle for ${CMAKE_SYSTEM_PROCESSOR} is defined.")
endif()
set(CLEONA_TRANSLATE_SCRIPT "${CMAKE_SOURCE_DIR}/../scripts/build-translate-linux.sh")
set(CLEONA_TRANSLATE_LIBRARY
    "${CMAKE_SOURCE_DIR}/../build/cleona_translate/linux-x86_64/libcleona_translate.so")
execute_process(COMMAND bash "${CLEONA_TRANSLATE_SCRIPT}" --inputs
  RESULT_VARIABLE _ct_rc OUTPUT_VARIABLE _ct_inputs OUTPUT_STRIP_TRAILING_WHITESPACE)
if(NOT _ct_rc EQUAL 0 OR NOT _ct_inputs)
  message(FATAL_ERROR "cleona_translate: ${CLEONA_TRANSLATE_SCRIPT} --inputs failed (exit ${_ct_rc})")
endif()
string(REPLACE "\n" ";" _ct_inputs "${_ct_inputs}")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${_ct_inputs})
execute_process(COMMAND bash "${CLEONA_TRANSLATE_SCRIPT}" --check
  RESULT_VARIABLE _ct_rc OUTPUT_VARIABLE _ct_out OUTPUT_STRIP_TRAILING_WHITESPACE)
if(NOT _ct_rc EQUAL 0)
  message(STATUS "cleona_translate: ${_ct_out} — building with scripts/build-translate-linux.sh")
  execute_process(
    COMMAND ${CMAKE_COMMAND} -E env --unset=CC --unset=CXX --unset=CFLAGS
            --unset=CXXFLAGS --unset=LDFLAGS
            "BUILD_DIR=${CMAKE_BINARY_DIR}/cleona_translate_work"
            bash "${CLEONA_TRANSLATE_SCRIPT}"
    RESULT_VARIABLE _ct_rc)
  if(NOT _ct_rc EQUAL 0)
    message(FATAL_ERROR "cleona_translate: scripts/build-translate-linux.sh failed "
            "(exit ${_ct_rc}); see its output above.")
  endif()
  execute_process(COMMAND bash "${CLEONA_TRANSLATE_SCRIPT}" --check
    RESULT_VARIABLE _ct_rc OUTPUT_VARIABLE _ct_out OUTPUT_STRIP_TRAILING_WHITESPACE)
  if(NOT _ct_rc EQUAL 0)
    message(FATAL_ERROR "cleona_translate: still not usable after the build: ${_ct_out}")
  endif()
endif()
message(STATUS "cleona_translate: ${_ct_out}")

# === cleona_video (libcleona_video.so) — VA-API + V4L2 (S461 V-6) ===
# The Linux backend (native/cleona_video/linux; conformance 34/34 in
# 3b71b760, 37/0 in bd9fadc4) runs in the WINDOW process: camera, codec and
# the remote picture of a desktop call live there, the daemon passes the
# frames through (v4_2 §17.5, norm text N-1; lib/core/ipc/ipc_video_relay.dart).
# Installed into bundle/lib/ like cleona_voice — install(TARGETS) further
# down, after the bundle wipe. Build dependency: libva-dev (libva, libva-drm).
# Runtime: libva2 and libva-drm2 are linked (the ELF part of
# scripts/build-linux-packages.sh finds them); the VA driver of the GPU is
# opened at run time and is not linked, so it is not derived from the bundle
# and stands in that script by name.
#
# Same posture as cleona_voice above: SMOKE off, MOCK at its default ON so
# the conformance harness (native/cleona_video/test) has a library to link
# against. The mock (native/cleona_video/mock) answers every call with a
# synthetic bitstream and is never installed — this file installs only the
# real target and never names the mock (scripts/preflight.sh, check
# "Mock backend not in production build wiring").
#
# Not proven: cross-implementation H.264 interop of this encoder's inter
# frames (native/cleona_video/linux/cleona_video_linux.c, "KNOWN
# LIMITATION") — measured only with a device that has a camera and a
# hardware codec (D-117).
set(CLEONA_VIDEO_BUILD_SMOKE OFF CACHE BOOL "" FORCE)
add_subdirectory("${CMAKE_SOURCE_DIR}/../native/cleona_video" "${CMAKE_BINARY_DIR}/cleona_video_build")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)

# Only the install-generated bundle's copy of the executable will launch
# correctly, since the resources must in the right relative locations. To avoid
# people trying to run the unbundled copy, put it in a subdirectory instead of
# the default top-level location.
set_target_properties(${BINARY_NAME}
  PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/intermediates_do_not_run"
)


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)


# === Installation ===
# BUILD_BUNDLE_DIR and the install prefix are set at the top of this file.

# Start with a clean build bundle directory every time.
install(CODE "
  file(REMOVE_RECURSE \"${BUILD_BUNDLE_DIR}/\")
  " COMPONENT Runtime)

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}/lib")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

# cleona_net shim — installed after the bundle wipe above so the .so lands in
# bundle/lib/ next to libapp.so (RPATH $ORIGIN/lib resolves it for FFI).
install(TARGETS cleona_net LIBRARY DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# libopus — same install pattern as cleona_net.
install(TARGETS opus LIBRARY DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# cleona_voice — same install pattern as cleona_net.
install(TARGETS cleona_voice LIBRARY DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# cleona_voice_apm — the fallback chain (webrtc-audio-processing 1.3, static),
# opened by libcleona_voice.so from the same directory only when the PipeWire
# AEC plugin is missing (S410, native/cleona_voice/linux/voice_apm_shim.h).
install(TARGETS cleona_voice_apm LIBRARY DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# cleona_link — same install pattern as cleona_net.
install(TARGETS cleona_link LIBRARY DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# cleona_translate (S462 TR-1) — built above by scripts/build-translate-linux.sh.
# Keep this on ONE line: scripts/release-build.sh
# (derive_linux_bundle_lib_targets) reads the RENAME of this form as a
# bundle target, so a bundle without the file is refused.
install(FILES "${CLEONA_TRANSLATE_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" RENAME "libcleona_translate.so" COMPONENT Runtime)

# cleona_video (S461 V-6) — the real backend only, same install pattern as
# cleona_net; video_pipeline.dart looks for it in bundle/lib/.
install(TARGETS cleona_video LIBRARY DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# cleona_webrtc — same install pattern as cleona_link.
install(TARGETS cleona_webrtc LIBRARY DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# liboqs (S410, I-6) — the real file under the name the loader opens; one
# file, no symlink chain (linux/liboqs/CMakeLists.txt, OUTPUT).
install(FILES "${CLEONA_OQS_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  RENAME "liboqs.so" COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

# data/channel, derived above from --dart-define=NETWORK_CHANNEL.
install(FILES "${CLEONA_CHANNEL_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  RENAME "channel" COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

foreach(bundled_library ${PLUGIN_BUNDLED_LIBRARIES})
  install(FILES "${bundled_library}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endforeach(bundled_library)

# Copy the native assets provided by the build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/linux/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
   COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
if(NOT CMAKE_BUILD_TYPE MATCHES "Debug")
  install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()
