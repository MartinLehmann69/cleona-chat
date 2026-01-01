cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "flutter_window.cpp"
  "main.cpp"
  "utils.cpp"
  "video_texture.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
# S462: the video texture of a desktop call registers through a plugin
# registrar of the runner itself (flutter_window.cpp, PluginRegistrarManager);
# plugin_registrar.cc lives in the plugin wrapper only.
target_link_libraries(${BINARY_NAME} PRIVATE flutter_wrapper_plugin)
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib")
# §23.10 own screenshot: SHGetKnownFolderPath (shell32), CoTaskMemFree (ole32).
target_link_libraries(${BINARY_NAME} PRIVATE "shell32.lib" "ole32.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)

# === cleona_net shim (cleona_net.dll) ===
# Direct-syscall UDP send-path — see Cleona_Chat_Architecture_v3_0.md §4.5.2.
# Built from native/cleona_net/, copied next to cleona.exe so DynamicLibrary
# can load it for FFI calls (native_udp_sender.dart looks for "cleona_net.dll"
# in the same directory as the executable). Hard dependency on Windows desktop;
# the daemon refuses to start if this DLL is missing from the bundle.
add_subdirectory("${CMAKE_SOURCE_DIR}/../native/cleona_net" "${CMAKE_BINARY_DIR}/cleona_net_build")
add_dependencies(${BINARY_NAME} cleona_net)
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            $<TARGET_FILE:cleona_net>
            $<TARGET_FILE_DIR:${BINARY_NAME}>
    COMMENT "Copying cleona_net.dll into Windows bundle"
)

# === cleona_link shim (cleona_link.dll) ===
# V4 Elligator2 link-handshake shim — architecture v4_2 §27.4.1 (build history:
# deleted plan docs/MIGRATION_V3_TO_V4_0_MYZEL.md §4d, git e5ce37ece), V4-Doc
# §20.4.1. Monocypher 4.0.3 is vendored inside native/cleona_link/vendor/, so
# this subdirectory resolves no external package. Built from
# native/cleona_link/ and copied next to cleona.exe — same OUTPUT pattern as
# cleona_net ($<TARGET_FILE:...>), deliberately NOT in NATIVE_DLLS
# below: that list is for build INPUTS with a provenance script, and preflight
# Check 14 fails if an add_subdirectory output is listed there.
# CLEONA_LINK_BUILD_SMOKE=OFF: keeps the step-0 smoke executables and the
# deliberately broken cleona_link_saboteur library out of the production build
# tree (they are the standalone-build gate, native/cleona_link/CMakeLists.txt).
set(CLEONA_LINK_BUILD_SMOKE OFF CACHE BOOL "" FORCE)
add_subdirectory("${CMAKE_SOURCE_DIR}/../native/cleona_link" "${CMAKE_BINARY_DIR}/cleona_link_build")
add_dependencies(${BINARY_NAME} cleona_link)
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            $<TARGET_FILE:cleona_link>
            $<TARGET_FILE_DIR:${BINARY_NAME}>
    COMMENT "Copying cleona_link.dll into Windows bundle"
)

# === cleona_webrtc (cleona_webrtc.dll) — WebRTC door, D-176 (2) ===
# Windows is door and caller (S461 E-20 "g-8 b": libwebrtc). Built from
# native/cleona_webrtc/ and copied next to cleona.exe — same OUTPUT pattern as
# cleona_link, deliberately NOT in NATIVE_DLLS below. Since S462 stage 2 it
# links libwebrtc m160.8195.0.1 statically: configuring runs
# scripts/fetch-libwebrtc.sh windows-x86_64 through the bash of Git for
# Windows (pinned webrtc.lib + Chromium clang-cl, SHA-256 verified, cache in
# <CLEONA_LIBS_DIR>/cleona-webrtc, ≈ 850 MB once, network) and fails the
# configure if that fails — no silent skeleton. The result is ONE DLL with
# libwebrtc, BoringSSL, libc++ and the static MSVC runtime inside; it imports
# system DLLs only (native/cleona_webrtc/CMakeLists.txt).
add_subdirectory("${CMAKE_SOURCE_DIR}/../native/cleona_webrtc" "${CMAKE_BINARY_DIR}/cleona_webrtc_build")
add_dependencies(${BINARY_NAME} cleona_webrtc)
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            $<TARGET_FILE:cleona_webrtc>
            $<TARGET_FILE_DIR:${BINARY_NAME}>
    COMMENT "Copying cleona_webrtc.dll into Windows bundle"
)

# === cleona_voice backend (cleona_voice.dll) ===
# WASAPI voice session — Cleona_Chat_Architecture_v3_0.md §10.4, work package
# docs/SPEC_VOICE_VIDEO_REWORK.md V1.4. Built from
# native/cleona_voice/windows/, copied next to cleona.exe so DynamicLibrary
# can load it for FFI calls (voice_session.dart looks for "cleona_voice.dll"
# in the same directory as the executable, VoiceNativeLibrary.platform()).
#
# native/cleona_voice/CMakeLists.txt's own platform loop already
# add_subdirectory()s native/cleona_voice/windows when it exists, so this
# add_subdirectory line is what pulls native/cleona_voice/** as a whole into
# the Flutter Windows build for the first time (BUGFIX_CURRENT.md AV-V1.4 §1).
# CMake target name is cleona_voice_windows (not cleona_voice — collision
# avoidance, native/cleona_voice/windows/CMakeLists.txt), OUTPUT_NAME/PREFIX
# make the produced file cleona_voice.dll regardless.
add_subdirectory("${CMAKE_SOURCE_DIR}/../native/cleona_voice" "${CMAKE_BINARY_DIR}/cleona_voice_build")
add_dependencies(${BINARY_NAME} cleona_voice_windows)
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            $<TARGET_FILE:cleona_voice_windows>
            $<TARGET_FILE_DIR:${BINARY_NAME}>
    COMMENT "Copying cleona_voice.dll into Windows bundle"
)

# === cleona_video backend (cleona_video.dll) ===
# Media Foundation capture/encode/decode — Cleona_Chat_Architecture_v3_0.md
# §10.6, work package docs/SPEC_VOICE_VIDEO_REWORK.md V1.16. Built from
# native/cleona_video/windows/, copied next to cleona.exe so DynamicLibrary
# can load it for FFI calls (video_pipeline.dart looks for "cleona_video.dll"
# in the same directory as the executable).
add_subdirectory("${CMAKE_SOURCE_DIR}/../native/cleona_video" "${CMAKE_BINARY_DIR}/cleona_video_build")
add_dependencies(${BINARY_NAME} cleona_video_windows)
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            $<TARGET_FILE:cleona_video_windows>
            $<TARGET_FILE_DIR:${BINARY_NAME}>
    COMMENT "Copying cleona_video.dll into Windows bundle"
)

# === cleona-play.exe (sound player the daemon starts per sound) ===
# Built from windows/cleona_play/ (libogg + libvorbis from pinned Xiph
# sources, output through winmm), copied next to cleona.exe:
# notification_sound_service.dart starts `<bundleDir>\cleona-play.exe`, and
# the MSVC runtime DLLs it needs are bundled in the same directory. Without
# it every sound is silent on Windows -- the verification below fails the
# build when it is missing (-DEXPECTED_PROGRAMS).
add_subdirectory("${CMAKE_SOURCE_DIR}/cleona_play" "${CMAKE_BINARY_DIR}/cleona_play_build")
add_dependencies(${BINARY_NAME} cleona-play)
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            $<TARGET_FILE:cleona-play>
            $<TARGET_FILE_DIR:${BINARY_NAME}>
    COMMENT "Copying cleona-play.exe into Windows bundle"
)
# === cleona-notify.exe (toast helper the daemon starts per notification) ===
# Built from windows/cleona_notify/ (C++/WinRT from the Windows SDK, no
# download), copied next to cleona.exe: windows_toast_notifier.dart starts
# `<bundleDir>\cleona-notify.exe`, and the MSVC runtime DLLs it needs are
# bundled in the same directory. Without it Windows shows no system
# notification -- the verification below fails the build when it is missing
# (-DEXPECTED_PROGRAMS).
add_subdirectory("${CMAKE_SOURCE_DIR}/cleona_notify" "${CMAKE_BINARY_DIR}/cleona_notify_build")
add_dependencies(${BINARY_NAME} cleona-notify)
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            $<TARGET_FILE:cleona-notify>
            $<TARGET_FILE_DIR:${BINARY_NAME}>
    COMMENT "Copying cleona-notify.exe into Windows bundle"
)
# The helper must build its toast as text-only and silent (no toast shown,
# nothing written) -- see windows/cleona_notify/check_notify.cmake.
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND}
            -DHELPER=$<TARGET_FILE:cleona-notify>
            -P "${CMAKE_SOURCE_DIR}/cleona_notify/check_notify.cmake"
    COMMENT "Self check of cleona-notify.exe (toast XML, no toast)"
    VERBATIM
)
# === cleona_tray.dll (owner thread of the daemon's tray icon, S423 B-5) ===
# Built from windows/cleona_tray/ (system libraries only), copied next to
# cleona.exe: windows_tray_thread.dart opens `<bundleDir>\cleona_tray.dll`.
# The thread in it owns the hidden tray window; before S423 that window was
# created on a Dart thread-pool worker and freed by Windows when the worker
# ended. Without the DLL the daemon has no tray icon -- the verification
# below fails the build when it is missing (-DEXPECTED_DLLS).
add_subdirectory("${CMAKE_SOURCE_DIR}/cleona_tray" "${CMAKE_BINARY_DIR}/cleona_tray_build")
add_dependencies(${BINARY_NAME} cleona_tray)
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            $<TARGET_FILE:cleona_tray>
            $<TARGET_FILE_DIR:${BINARY_NAME}>
    COMMENT "Copying cleona_tray.dll into Windows bundle"
)
# === cleona-firewall.cmd (inbound firewall rule of the daemon, S407) ===
# The one definition of the rule: the setup runs it elevated after install,
# the uninstaller to remove it, and the app's "Allow in firewall" button
# (lib/core/platform/windows_firewall.dart) from `<bundleDir>`. Checked by
# the verification below (-DEXPECTED_PROGRAMS).
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_SOURCE_DIR}/cleona-firewall.cmd"
            $<TARGET_FILE_DIR:${BINARY_NAME}>
    COMMENT "Copying cleona-firewall.cmd into Windows bundle"
)
# The player must decode every sound the bundle ships (decode only, no
# output device needed) -- see windows/cleona_play/check_sounds.cmake.
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND}
            -DPLAYER=$<TARGET_FILE:cleona-play>
            -DSOUNDS_DIR=${CMAKE_SOURCE_DIR}/../assets/sounds
            -P "${CMAKE_SOURCE_DIR}/cleona_play/check_sounds.cmake"
    COMMENT "Decoding every bundled sound with cleona-play.exe"
    VERBATIM
)

# === Third-party license texts (S403) ===================================
# cleona-play.exe statically links the pinned libogg/libvorbis sources (see
# assets/licenses/INDEX.txt), so their BSD-3-Clause texts ship with the
# bundle. Copied into a `licenses/` folder next to the executables, the same
# POST_BUILD pattern as the copies above. The Flutter assets carry the same
# texts into the GUI bundle (pubspec.yaml); this is the side the GUI does not
# own. make_directory first: `cmake -E copy` does not create the destination
# path, and the Release directory is not cleared between builds.
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E make_directory
            "$<TARGET_FILE_DIR:${BINARY_NAME}>/licenses"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_SOURCE_DIR}/../assets/licenses/libogg.txt"
            "$<TARGET_FILE_DIR:${BINARY_NAME}>/licenses/libogg.txt"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_SOURCE_DIR}/../assets/licenses/libvorbis.txt"
            "$<TARGET_FILE_DIR:${BINARY_NAME}>/licenses/libvorbis.txt"
    COMMENT "Copying Xiph license texts into Windows bundle"
)

# === libsodium MSVC package (import library + matching DLL) ===
# Resolves the official pre-built libsodium package and sets CLEONA_SODIUM_DLL,
# which the libsodium bundle copy below prefers. Until S461 this lived in the
# CMakeLists of the native PoW shim (removed with F-11, v4_2 §27-O-7); it moved
# here unchanged because the bundled libsodium.dll still has to come from it.
# It must stay BEFORE the NATIVE_DLLS block.
#
# Always the Release/dynamic variant of ONE package: libsodium.lib and
# libsodium.dll come out of the same archive directory, so they cannot drift
# apart. The package is provisioned on demand exactly like
# scripts/build-android-libs.sh clones libsodium and scripts/build-macos-libs.sh
# downloads the pinned tarball.
if(MSVC AND NOT SODIUM_LIB)

  # 1) Locate the package root (the "libsodium" directory inside the archive).
  set(_sp_root "")
  if(SODIUM_ROOT)
    set(_sp_root "${SODIUM_ROOT}")
  elseif(DEFINED ENV{SODIUM_ROOT})
    set(_sp_root "$ENV{SODIUM_ROOT}")
  endif()

  set(_sp_libs_dir "$ENV{CLEONA_LIBS_DIR}")
  if(NOT _sp_libs_dir)
    set(_sp_libs_dir "$ENV{LOCALAPPDATA}/cleona-libs")
  endif()
  file(TO_CMAKE_PATH "${_sp_libs_dir}" _sp_libs_dir)

  set(_sp_provision "${CMAKE_CURRENT_SOURCE_DIR}/../provision-libsodium.ps1")

  function(_sp_find_package_root outvar)
    file(GLOB _cands "${_sp_libs_dir}/libsodium-*-stable-msvc/libsodium")
    list(SORT _cands)
    set(_hit "")
    foreach(_c ${_cands})
      if(EXISTS "${_c}/include/sodium.h")
        set(_hit "${_c}")   # sorted glob: last match wins = highest version
      endif()
    endforeach()
    set(${outvar} "${_hit}" PARENT_SCOPE)
  endfunction()

  if(NOT _sp_root)
    _sp_find_package_root(_sp_root)
  endif()

  option(CLEONA_AUTO_PROVISION
         "Download the pinned libsodium MSVC package when it is missing" ON)

  if(NOT _sp_root AND CLEONA_AUTO_PROVISION AND EXISTS "${_sp_provision}")
    message(STATUS "runner: libsodium MSVC package missing — provisioning into ${_sp_libs_dir}")
    execute_process(
      COMMAND powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass
              -File "${_sp_provision}" -Root "${_sp_libs_dir}"
      RESULT_VARIABLE _sp_rc
      OUTPUT_VARIABLE _sp_out
      ERROR_VARIABLE  _sp_err)
    if(NOT _sp_rc EQUAL 0)
      message(WARNING "runner: provisioning failed (exit ${_sp_rc}):\n${_sp_out}\n${_sp_err}")
    endif()
    _sp_find_package_root(_sp_root)
  endif()

  if(NOT _sp_root)
    message(FATAL_ERROR
      "libsodium MSVC package not found.\n"
      "  Run:  powershell -NoProfile -ExecutionPolicy Bypass -File "
      "windows\\provision-libsodium.ps1\n"
      "  Or point SODIUM_ROOT at an extracted libsodium-<ver>-stable-msvc/libsodium "
      "directory (-DSODIUM_ROOT=... or environment variable).")
  endif()

  # 2) Architecture directory. The archive names them exactly like MSVC's
  #    generator platform (x64 / Win32 / ARM64).
  if(CMAKE_GENERATOR_PLATFORM)
    set(_sp_arch "${CMAKE_GENERATOR_PLATFORM}")
  elseif(CMAKE_SIZEOF_VOID_P EQUAL 8)
    set(_sp_arch "x64")
  else()
    set(_sp_arch "Win32")
  endif()

  # 3) Toolset directory. The package ships one directory per MSVC toolset
  #    (currently v142 and v143); which ones exist changes with every libsodium
  #    release, so this must not be hardcoded. Pick the newest one that is not
  #    newer than the compiler in use: MSVC toolsets are binary compatible
  #    forwards (v142 objects link into a v143 build), not backwards.
  set(_sp_relbase "${_sp_root}/${_sp_arch}/Release")
  if(NOT IS_DIRECTORY "${_sp_relbase}")
    message(FATAL_ERROR "runner: ${_sp_relbase} does not exist — "
                        "package has no ${_sp_arch} build.")
  endif()
  file(GLOB _sp_tsdirs RELATIVE "${_sp_relbase}" "${_sp_relbase}/v*")
  set(_sp_want "${MSVC_TOOLSET_VERSION}")   # e.g. 143; empty on odd generators
  if(NOT _sp_want MATCHES "^[0-9]+$")
    set(_sp_want 99999)   # unknown compiler toolset: accept the newest present
  endif()
  set(_sp_best 0)
  foreach(_t ${_sp_tsdirs})
    if(IS_DIRECTORY "${_sp_relbase}/${_t}")
      string(REGEX REPLACE "^v" "" _tn "${_t}")
      if(_tn MATCHES "^[0-9]+$")
        if(NOT _tn GREATER _sp_want)      # not newer than the compiler
          if(_tn GREATER _sp_best)
            set(_sp_best "${_tn}")
          endif()
        endif()
      endif()
    endif()
  endforeach()
  if(_sp_best EQUAL 0)
    set(_sp_best "")
  endif()
  if(NOT _sp_best)
    message(FATAL_ERROR
      "runner: no usable toolset in ${_sp_relbase} "
      "(found '${_sp_tsdirs}', compiler toolset v${_sp_want}). "
      "Update the pinned libsodium version in windows/provision-libsodium.ps1.")
  endif()

  # 4) Always the Release/dynamic variant: that is the DLL the app ships, and
  #    the import library must belong to it. The Debug variant links the debug
  #    CRT and would drag msvcp140d.dll into user machines.
  set(_sp_dyn "${_sp_relbase}/v${_sp_best}/dynamic")
  set(SODIUM_LIB     "${_sp_dyn}/libsodium.lib" CACHE FILEPATH "libsodium import library" FORCE)
  set(SODIUM_INCLUDE "${_sp_root}/include"      CACHE PATH     "libsodium headers"        FORCE)
  set(CLEONA_SODIUM_DLL "${_sp_dyn}/libsodium.dll"
      CACHE FILEPATH "libsodium runtime DLL matching SODIUM_LIB" FORCE)

  if(NOT EXISTS "${SODIUM_LIB}" OR NOT EXISTS "${CLEONA_SODIUM_DLL}")
    message(FATAL_ERROR "runner: incomplete libsodium package — "
                        "${SODIUM_LIB} or ${CLEONA_SODIUM_DLL} missing.")
  endif()
  message(STATUS "runner: libsodium ${_sp_arch}/v${_sp_best} from ${_sp_root}")
endif()

# Copy native DLLs (libsodium, liboqs, libzstd) to the build output directory.
# libsodium comes out of the provisioned MSVC package resolved above (same
# archive as libsodium.lib); the hand-placed windows/runner/libsodium.dll stays
# as fallback.
if(CLEONA_SODIUM_DLL AND EXISTS "${CLEONA_SODIUM_DLL}")
  set(SODIUM_DLL_SRC "${CLEONA_SODIUM_DLL}")
  message(STATUS "runner: libsodium.dll from provisioned package (${CLEONA_SODIUM_DLL})")
else()
  set(SODIUM_DLL_SRC "${CMAKE_CURRENT_SOURCE_DIR}/libsodium.dll")
endif()

# liboqs, libzstd and opus: same treatment, same reason. Until S290 liboqs and
# libzstd were resolved from the source tree only — hand-placed, unversioned
# copies on the build VM whose provenance nothing recorded (git ls-files
# windows/ lists no .dll at all). PUBLISHING.md §9.3a: a published artifact
# must demonstrably originate from its own sources. windows/provision-liboqs.ps1,
# windows/provision-libzstd.ps1 and windows/provision-opus.ps1 (V1.8) build
# them from a commit-pinned upstream checkout; this block prefers that
# package and keeps the hand-placed DLL as fallback, mirroring the libsodium
# handling above.
#
# Unlike libsodium there is no .lib to keep in sync: nothing links against
# these three, they are opened with DynamicLibrary.open() (oqs_ffi.dart,
# compression.dart, opus_ffi.dart). Source builds are therefore a
# full-fledged path here.
set(CLEONA_OQS_DLL "")
set(CLEONA_ZSTD_DLL "")
set(CLEONA_OPUS_DLL "")
if(MSVC)
  set(_cr_libs_dir "$ENV{CLEONA_LIBS_DIR}")
  if(NOT _cr_libs_dir)
    set(_cr_libs_dir "$ENV{LOCALAPPDATA}/cleona-libs")
  endif()
  file(TO_CMAKE_PATH "${_cr_libs_dir}" _cr_libs_dir)

  # Already declared by the libsodium block above when it ran; option() is a
  # no-op when the cache entry exists, so this only matters when that block was
  # skipped (SODIUM_LIB given) or its ordering changes.
  option(CLEONA_AUTO_PROVISION
         "Build/download pinned native packages when they are missing" ON)

  # <pkg-prefix>-<version>/pkg/bin/<dll> is the layout both provision scripts
  # produce. The sorted glob picks the last match, i.e. the highest version —
  # lexicographically, the same simplification the libsodium lookup makes.
  macro(_cr_resolve_dll _prefix _dll _script _outvar)
    set(${_outvar} "")
    file(GLOB _cr_hits "${_cr_libs_dir}/${_prefix}-*/pkg/bin/${_dll}")
    list(SORT _cr_hits)
    foreach(_cr_h ${_cr_hits})
      set(${_outvar} "${_cr_h}")
    endforeach()
    if(NOT ${_outvar} AND CLEONA_AUTO_PROVISION
       AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../${_script}")
      message(STATUS "runner: ${_dll} missing — provisioning into ${_cr_libs_dir}")
      execute_process(
        COMMAND powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass
                -File "${CMAKE_CURRENT_SOURCE_DIR}/../${_script}" -Root "${_cr_libs_dir}"
        RESULT_VARIABLE _cr_rc
        OUTPUT_VARIABLE _cr_out
        ERROR_VARIABLE  _cr_err)
      if(NOT _cr_rc EQUAL 0)
        message(WARNING "runner: ${_script} failed (exit ${_cr_rc}):\n${_cr_out}\n${_cr_err}")
      endif()
      file(GLOB _cr_hits "${_cr_libs_dir}/${_prefix}-*/pkg/bin/${_dll}")
      list(SORT _cr_hits)
      foreach(_cr_h ${_cr_hits})
        set(${_outvar} "${_cr_h}")
      endforeach()
    endif()
  endmacro()

  _cr_resolve_dll("liboqs" "liboqs.dll"  "provision-liboqs.ps1"  CLEONA_OQS_DLL)
  _cr_resolve_dll("zstd"   "libzstd.dll" "provision-libzstd.ps1" CLEONA_ZSTD_DLL)
  _cr_resolve_dll("opus"   "opus.dll"    "provision-opus.ps1"    CLEONA_OPUS_DLL)

  # whisper.cpp (S422, R-11): five DLLs from ONE package,
  # <libs>/whisper-<version>/pkg/bin/, built by provision-whisper.ps1 from the
  # pinned source archive. Resolved as a directory rather than per DLL
  # because the five belong together: whisper_wrapper.dll is linked against
  # exactly this whisper.dll, and the ggml*.dll are its own dependencies.
  # Provisioning runs when a file is missing OR when native/whisper_wrapper.c
  # no longer matches the hash the package recorded for its wrapper — the
  # wrapper source lives in this repository, so a changed wrapper must not be
  # served from an old package. CMAKE_CONFIGURE_DEPENDS re-runs the configure
  # when that file changes.
  set(_cr_wrapper_c "${CMAKE_SOURCE_DIR}/../native/whisper_wrapper.c")
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${_cr_wrapper_c}")
  file(SHA256 "${_cr_wrapper_c}" _cr_wrapper_sha)
  # S453 NT-2: the same for the cmake switches of the whisper.cpp build. They
  # stand in provision-whisper.ps1 between the lines
  # "# whisper-build-flags-begin" and "# whisper-build-flags-end"; the
  # package records their SHA-256 in pkg/whisper_build_flags.sha256. Hash
  # computed exactly as Get-BuildFlagsSha does it: each line trimmed, empty
  # lines dropped, joined with "\n". A package built with other switches
  # (before S453: with the AVX2/BMI2 baseline that killed the daemon on a
  # CPU without AVX2) is stale and gets rebuilt by the provisioning below.
  set(_cr_prov_whisper "${CMAKE_CURRENT_SOURCE_DIR}/../provision-whisper.ps1")
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${_cr_prov_whisper}")
  set(_cr_flags_sha "")
  if(EXISTS "${_cr_prov_whisper}")
    file(READ "${_cr_prov_whisper}" _cr_prov_txt)
    string(REPLACE "\r" "" _cr_prov_txt "${_cr_prov_txt}")
    set(_cr_fb "# whisper-build-flags-begin")
    set(_cr_fe "# whisper-build-flags-end")
    string(FIND "${_cr_prov_txt}" "${_cr_fb}" _cr_fb_at)
    string(FIND "${_cr_prov_txt}" "${_cr_fe}" _cr_fe_at)
    string(LENGTH "${_cr_fb}" _cr_fb_len)
    math(EXPR _cr_fl_at "${_cr_fb_at} + ${_cr_fb_len}")
    if(_cr_fb_at GREATER -1 AND _cr_fe_at GREATER _cr_fl_at)
      math(EXPR _cr_fl_len "${_cr_fe_at} - ${_cr_fl_at}")
      string(SUBSTRING "${_cr_prov_txt}" ${_cr_fl_at} ${_cr_fl_len} _cr_fl_block)
      # Only switch lines stand in the block: no ';' or brackets, so the
      # newline-to-list split is safe here (it would not be for the file).
      string(REPLACE "\n" ";" _cr_fl_lines "${_cr_fl_block}")
      set(_cr_fl_kept "")
      foreach(_cr_fl ${_cr_fl_lines})
        string(STRIP "${_cr_fl}" _cr_fl)
        if(NOT _cr_fl STREQUAL "")
          list(APPEND _cr_fl_kept "${_cr_fl}")
        endif()
      endforeach()
      if(_cr_fl_kept)
        string(JOIN "\n" _cr_fl_joined ${_cr_fl_kept})
        string(SHA256 _cr_flags_sha "${_cr_fl_joined}")
      endif()
    endif()
    if(NOT _cr_flags_sha)
      message(FATAL_ERROR
        "runner: no build-flags block in ${_cr_prov_whisper}\n"
        "(markers \"${_cr_fb}\" / \"${_cr_fe}\" missing or empty).\n"
        "Without it a whisper package built with other switches cannot be\n"
        "told apart (S453 NT-2) — refusing instead of shipping it.")
    endif()
  endif()
  macro(_cr_find_whisper_bin)
    set(CLEONA_WHISPER_BIN "")
    file(GLOB _cr_whits "${_cr_libs_dir}/whisper-*/pkg/bin/whisper.dll")
    list(SORT _cr_whits)
    foreach(_cr_h ${_cr_whits})
      get_filename_component(CLEONA_WHISPER_BIN "${_cr_h}" DIRECTORY)
    endforeach()
    set(_cr_whisper_complete FALSE)
    if(CLEONA_WHISPER_BIN)
      set(_cr_whisper_complete TRUE)
      foreach(_cr_w whisper.dll whisper_wrapper.dll ggml.dll ggml-base.dll ggml-cpu.dll)
        if(NOT EXISTS "${CLEONA_WHISPER_BIN}/${_cr_w}")
          set(_cr_whisper_complete FALSE)
        endif()
      endforeach()
      set(_cr_stamp "${CLEONA_WHISPER_BIN}/../whisper_wrapper.c.sha256")
      if(EXISTS "${_cr_stamp}")
        file(READ "${_cr_stamp}" _cr_stamp_sha)
        string(STRIP "${_cr_stamp_sha}" _cr_stamp_sha)
        if(NOT _cr_stamp_sha STREQUAL _cr_wrapper_sha)
          set(_cr_whisper_complete FALSE)
        endif()
      else()
        set(_cr_whisper_complete FALSE)
      endif()
      set(_cr_fstamp "${CLEONA_WHISPER_BIN}/../whisper_build_flags.sha256")
      if(EXISTS "${_cr_fstamp}")
        file(READ "${_cr_fstamp}" _cr_fstamp_sha)
        string(STRIP "${_cr_fstamp_sha}" _cr_fstamp_sha)
        if(NOT _cr_fstamp_sha STREQUAL _cr_flags_sha)
          set(_cr_whisper_complete FALSE)
        endif()
      else()
        set(_cr_whisper_complete FALSE)
      endif()
    endif()
  endmacro()
  _cr_find_whisper_bin()
  if(NOT _cr_whisper_complete AND CLEONA_AUTO_PROVISION
     AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../provision-whisper.ps1")
    message(STATUS "runner: whisper package missing or stale — provisioning into ${_cr_libs_dir}")
    execute_process(
      COMMAND powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass
              -File "${CMAKE_CURRENT_SOURCE_DIR}/../provision-whisper.ps1" -Root "${_cr_libs_dir}"
      RESULT_VARIABLE _cr_rc
      OUTPUT_VARIABLE _cr_out
      ERROR_VARIABLE  _cr_err)
    if(NOT _cr_rc EQUAL 0)
      message(WARNING "runner: provision-whisper.ps1 failed (exit ${_cr_rc}):\n${_cr_out}\n${_cr_err}")
    endif()
    _cr_find_whisper_bin()
  endif()
  if(NOT _cr_whisper_complete)
    set(CLEONA_WHISPER_BIN "")
  endif()
  # S453 NT-2, fail closed: the package's own CMakeCache.txt must not show an
  # AVX2/BMI2 baseline — ggml-cpu.dll built that way dies with 0xC000001D on a
  # CPU without AVX2 and takes the daemon with it. No cache = baseline not
  # provable = refused. Layout <libs>/whisper-<v>/{pkg/bin,build}.
  if(CLEONA_WHISPER_BIN)
    get_filename_component(_cr_wcache "${CLEONA_WHISPER_BIN}/../../build/CMakeCache.txt" ABSOLUTE)
    if(NOT EXISTS "${_cr_wcache}")
      message(FATAL_ERROR
        "runner: no ${_cr_wcache} — the instruction-set baseline of the\n"
        "whisper package ${CLEONA_WHISPER_BIN} cannot be checked (S453 NT-2).\n"
        "Rebuild it: windows/provision-whisper.ps1 -Force.")
    endif()
    file(STRINGS "${_cr_wcache}" _cr_wbad
         REGEX "^GGML_(AVX2|BMI2):BOOL=(ON|TRUE|YES|1)[ \t]*$")
    if(_cr_wbad)
      message(FATAL_ERROR
        "runner: whisper package built with an AVX2/BMI2 baseline\n"
        "(${_cr_wcache}: ${_cr_wbad}). ggml-cpu.dll would crash on a CPU\n"
        "without AVX2 (0xC000001D, S453 NT-2). Refusing to bundle it.")
    endif()
  endif()

  # cleona_translate.dll (S457, on-device translation, v4_2 §21.7a, D-64):
  # Bergamot + CLD2 behind the C ABI of native/cleona_translate/, built by
  # provision-translate.ps1 into <libs>/cleona_translate/pkg/bin/ from the
  # sources scripts/lib/translate-sources.sh pins and verifies. Not an
  # add_subdirectory like cleona_link: the engine's directories overwrite
  # CMAKE_CXX_FLAGS (/MT, /DUNICODE, /arch) and would do so inside the
  # Flutter build tree; built apart, they only shape their own DLL.
  # Provisioning runs when the DLL is missing OR when the inputs stamp the
  # package recorded differs from the hash of the files below — computed
  # exactly as Get-InputsSha in provision-translate.ps1 does it: lines
  # "<path> <sha256>" in this order, joined with "\n". Keep both lists equal.
  set(_cr_tr_inputs
      "windows/provision-translate.ps1"
      "scripts/lib/translate-sources.sh"
      "native/cleona_translate/CMakeLists.txt"
      "native/cleona_translate/cleona_translate.cpp"
      "native/cleona_translate/cleona_translate.h")
  set(_cr_tr_lines "")
  foreach(_cr_tr_rel ${_cr_tr_inputs})
    set(_cr_tr_file "${CMAKE_SOURCE_DIR}/../${_cr_tr_rel}")
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${_cr_tr_file}")
    if(NOT EXISTS "${_cr_tr_file}")
      message(FATAL_ERROR "runner: translate stamp input missing: ${_cr_tr_file}")
    endif()
    file(SHA256 "${_cr_tr_file}" _cr_tr_h)
    list(APPEND _cr_tr_lines "${_cr_tr_rel} ${_cr_tr_h}")
  endforeach()
  string(JOIN "\n" _cr_tr_joined ${_cr_tr_lines})
  string(SHA256 _cr_tr_sha "${_cr_tr_joined}")
  macro(_cr_find_translate)
    set(CLEONA_TRANSLATE_DLL "${_cr_libs_dir}/cleona_translate/pkg/bin/cleona_translate.dll")
    set(_cr_tr_complete FALSE)
    set(_cr_tr_stamp "${_cr_libs_dir}/cleona_translate/pkg/cleona_translate_inputs.sha256")
    if(EXISTS "${CLEONA_TRANSLATE_DLL}" AND EXISTS "${_cr_tr_stamp}")
      file(READ "${_cr_tr_stamp}" _cr_tr_stamp_sha)
      string(STRIP "${_cr_tr_stamp_sha}" _cr_tr_stamp_sha)
      if(_cr_tr_stamp_sha STREQUAL _cr_tr_sha)
        set(_cr_tr_complete TRUE)
      endif()
    endif()
  endmacro()
  _cr_find_translate()
  if(NOT _cr_tr_complete AND CLEONA_AUTO_PROVISION
     AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../provision-translate.ps1")
    message(STATUS "runner: cleona_translate package missing or stale — provisioning into ${_cr_libs_dir}")
    execute_process(
      COMMAND powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass
              -File "${CMAKE_CURRENT_SOURCE_DIR}/../provision-translate.ps1" -Root "${_cr_libs_dir}"
      RESULT_VARIABLE _cr_rc
      OUTPUT_VARIABLE _cr_out
      ERROR_VARIABLE  _cr_err)
    if(NOT _cr_rc EQUAL 0)
      message(WARNING "runner: provision-translate.ps1 failed (exit ${_cr_rc}):\n${_cr_out}\n${_cr_err}")
    endif()
    _cr_find_translate()
  endif()
  if(NOT _cr_tr_complete)
    set(CLEONA_TRANSLATE_DLL "")
  endif()
endif()

if(CLEONA_OQS_DLL AND EXISTS "${CLEONA_OQS_DLL}")
  set(OQS_DLL_SRC "${CLEONA_OQS_DLL}")
  message(STATUS "runner: liboqs.dll from provisioned package (${CLEONA_OQS_DLL})")
else()
  set(OQS_DLL_SRC "${CMAKE_CURRENT_SOURCE_DIR}/liboqs.dll")
endif()

if(CLEONA_ZSTD_DLL AND EXISTS "${CLEONA_ZSTD_DLL}")
  set(ZSTD_DLL_SRC "${CLEONA_ZSTD_DLL}")
  message(STATUS "runner: libzstd.dll from provisioned package (${CLEONA_ZSTD_DLL})")
else()
  set(ZSTD_DLL_SRC "${CMAKE_CURRENT_SOURCE_DIR}/libzstd.dll")
endif()

if(CLEONA_OPUS_DLL AND EXISTS "${CLEONA_OPUS_DLL}")
  set(OPUS_DLL_SRC "${CLEONA_OPUS_DLL}")
  message(STATUS "runner: opus.dll from provisioned package (${CLEONA_OPUS_DLL})")
else()
  set(OPUS_DLL_SRC "${CMAKE_CURRENT_SOURCE_DIR}/opus.dll")
endif()

# Fail closed on an incomplete bundle (S290). This used to be `if(EXISTS ...)`
# with a silent skip, justified by the worry that a FATAL_ERROR would make
# `flutter build windows` unbuildable on a machine without the full DLL set
# (PUBLISHING.md 10, reproducible builds). That reason no longer holds: the four
# inputs are provisioned from pinned sources by _cr_resolve_dll above, so a
# missing file now means the provisioning failed or was switched off -- not that
# the developer is merely unequipped. And a build that silently omits a DLL is
# worse than one that refuses: without cleona_net.dll the client degrades to
# Dart's RawDatagramSocket.send(), which returns 0 for every destination on
# Windows (architecture 4.5.2), so it cannot send a single packet and says so
# only in one warn line.
set(NATIVE_DLLS
  "${SODIUM_DLL_SRC}"
  "${OQS_DLL_SRC}"
  "${ZSTD_DLL_SRC}"
  "${OPUS_DLL_SRC}"
)
foreach(DLL ${NATIVE_DLLS})
  if(NOT EXISTS "${DLL}")
    message(FATAL_ERROR
      "Required native DLL is missing:\n"
      "  ${DLL}\n"
      "This is a build INPUT, expected in the provisioned package or in\n"
      "windows/runner/. Run windows/provision-<lib>.ps1 or place the file, then\n"
      "configure again.")
  endif()
  add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different "${DLL}" "$<TARGET_FILE_DIR:${BINARY_NAME}>"
  )
endforeach()

# === whisper.cpp into lib\ (S422, R-11) ===
# Voice transcription (architecture v4_2 §21.7, §27.3 "libwhisper (+ GGML)").
# Until S422 no build path put these into the Windows bundle, so the
# transcription page of every Windows build said "whisper.cpp library not
# available".
#
# WHERE: <bundle>\lib\, not beside cleona.exe. Transcription runs in the
# daemon (VoiceTranscriptionService lives in CleonaService), and the daemon
# is bin\cleona-daemon.exe. whisper_ffi.dart searches the bare name — which
# LoadLibraryW resolves from the directory of the EXECUTABLE, bin\ for the
# daemon — and `${AppPaths.bundleLibDir}\whisper.dll`, i.e. <bundle>\lib\
# for GUI and daemon alike (AppPaths.bundleDir maps bin\ to its parent). The
# bundle root is in neither list for the daemon. The ggml*.dll that
# whisper.dll imports are not searched in lib\ by Windows; whisper_ffi.dart
# loads them first by full path, and the loader then reuses the loaded
# modules (see _dirOf in whisper_ffi.dart).
#
# No hand-placed fallback: provisioning from the pinned archive is the only
# origin. The list here and -DEXPECTED_LIB_DLLS below must name the same
# five; a drift is caught at build time by the verification (missing file,
# or a whisper*/ggml* DLL in lib\ that is not expected).
foreach(_wdll whisper.dll whisper_wrapper.dll ggml.dll ggml-base.dll ggml-cpu.dll)
  if(NOT CLEONA_WHISPER_BIN OR NOT EXISTS "${CLEONA_WHISPER_BIN}/${_wdll}")
    message(FATAL_ERROR
      "Required whisper.cpp DLL is missing: ${_wdll}\n"
      "It is a build INPUT from the provisioned package\n"
      "<libs>/whisper-<version>/pkg/bin/. Run windows/provision-whisper.ps1\n"
      "(see its output for the reason), then configure again.")
  endif()
  add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E make_directory "$<TARGET_FILE_DIR:${BINARY_NAME}>/lib"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different "${CLEONA_WHISPER_BIN}/${_wdll}"
            "$<TARGET_FILE_DIR:${BINARY_NAME}>/lib/${_wdll}"
  )
endforeach()
message(STATUS "runner: whisper.cpp DLLs from provisioned package (${CLEONA_WHISPER_BIN})")

# === cleona_translate.dll into the bundle root (S457) ===
# Next to the other cleona_*.dll, listed in -DEXPECTED_DLLS below (preflight
# Check 14b binds native/cleona_translate to it). No hand-placed fallback:
# the provisioned package is the only origin.
if(NOT CLEONA_TRANSLATE_DLL OR NOT EXISTS "${CLEONA_TRANSLATE_DLL}")
  message(FATAL_ERROR
    "Required cleona_translate.dll is missing or stale.\n"
    "It is a build INPUT from the provisioned package\n"
    "<libs>/cleona_translate/pkg/bin/. Run windows/provision-translate.ps1\n"
    "(see its output for the reason), then configure again.")
endif()
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy_if_different "${CLEONA_TRANSLATE_DLL}"
          "$<TARGET_FILE_DIR:${BINARY_NAME}>"
  COMMENT "Copying cleona_translate.dll into Windows bundle"
)
message(STATUS "runner: cleona_translate.dll from provisioned package (${CLEONA_TRANSLATE_DLL})")

# Post-build check over the finished bundle, in both directions (S338):
# completeness AND no foreign cleona_*.dll. The four above are inputs and
# already verified at configure time, but their POST_BUILD copy can still
# fail; cleona_net/cleona_link/cleona_voice/cleona_video are build
# OUTPUTS whose copy can fail for a second reason (target dropped from the
# MSBuild solution filter, destination locked by a running cleona.exe). And a
# stale DLL of a REMOVED native module survives in the Release directory
# forever — it is never cleared between builds; that is how cleona_audio.dll
# outlived the §10.4 audio rework by 18 days on the build VM. Inspecting the
# directory is the only place that catches all three classes. EXPECTED_DLLS
# is the authoritative allowed-set; preflight Check 14b keeps it bound to the
# tracked native/*/CMakeLists.txt in both directions (and accepts a
# Windows-only cleona_*.dll whose module is tracked under windows/<name>/,
# cleona_tray since S423), and release-build.sh
# derives WIN_BUNDLE_DLLS from this literal — keep the -DEXPECTED_DLLS=
# format greppable. Comma-separated on purpose: a semicolon would be split
# while CMake assembles the argument list.
# EXPECTED_LIB_DLLS (S422) is the same for <bundle>\lib\ — the whisper.cpp
# set above. A separate list rather than "lib/whisper.dll" entries in
# EXPECTED_DLLS: every consumer of EXPECTED_DLLS reads it with the character
# class [A-Za-z0-9_.,+-], which ends at a "/" and would silently cut the list
# (release-build.sh, win-deploy.sh, preflight Check 14b, two self-tests).
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
  COMMAND ${CMAKE_COMMAND}
          -DBUNDLE_DIR=$<TARGET_FILE_DIR:${BINARY_NAME}>
          -DEXPECTED_LIB_DLLS=whisper.dll,whisper_wrapper.dll,ggml.dll,ggml-base.dll,ggml-cpu.dll
          -DEXPECTED_DLLS=libsodium.dll,liboqs.dll,libzstd.dll,opus.dll,cleona_net.dll,cleona_link.dll,cleona_webrtc.dll,cleona_voice.dll,cleona_video.dll,cleona_tray.dll,cleona_translate.dll
          -DEXPECTED_PROGRAMS=cleona-play.exe,cleona-notify.exe,cleona-firewall.cmd
          -P "${CMAKE_CURRENT_SOURCE_DIR}/../verify_bundle_dlls.cmake"
  COMMENT "Verifying native DLLs in the Windows bundle"
  VERBATIM
)

# Bundle MSVC runtime (vcruntime140.dll, msvcp140.dll, etc.) next to the
# executable so end users don't need the VC++ Redistributable installed.
set(CMAKE_INSTALL_SYSTEM_RUNTIME_LIBS_SKIP TRUE)
include(InstallRequiredSystemLibraries)
foreach(RUNTIME_LIB ${CMAKE_INSTALL_SYSTEM_RUNTIME_LIBS})
  add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${RUNTIME_LIB}" "$<TARGET_FILE_DIR:${BINARY_NAME}>")
endforeach()
