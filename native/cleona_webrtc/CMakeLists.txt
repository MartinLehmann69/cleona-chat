# libcleona_webrtc — the WebRTC door's browser stack (D-176 (2); S461 E-20
# "g-8 b": libwebrtc; E-24 "g-14 b, g-13 a"; S462 E-3).
#
# SCOPE OF THIS FILE. It builds exclusively what lies under
# native/cleona_webrtc/. It is wired into every build path like cleona_link
# (linux/CMakeLists.txt, windows/runner/CMakeLists.txt,
# scripts/build-android-libs.sh, scripts/build-ios-libs.sh +
# ios/CleonaNative/cleona_exported_symbols.txt, scripts/build-macos-libs.sh,
# scripts/build-daemon.sh).
#
# TWO FORMS
#   with libwebrtc: the glue in src/cleona_webrtc.cc onto libwebrtc
#     m160.8195.0.1 — Linux x86_64 (S462 stage 1), Android arm64-v8a and
#     Windows x86_64 (S462 stage 2), iOS arm64 device and macOS arm64 (S462
#     stage 3; on iOS a single-object prelink, see below). Configuring loads and verifies the
#     pinned archive and toolchain once (scripts/fetch-libwebrtc.sh, a cache
#     outside git; fails closed on any hash mismatch — then the configure
#     fails, there is no silent skeleton). The glue is compiled with the clang
#     libwebrtc was built with, against the libc++ headers libwebrtc was built
#     against (its C++ ABI is Chromium's libc++, std::__Cr), then linked here
#     with the static libwebrtc, which carries BoringSSL and libc++ (and on
#     Linux/Android libc++abi and the unwinder; on Windows the static MSVC
#     runtime, /MT, provides them; on Apple platforms the system libc++abi).
#     Only cleona_webrtc_* leaves the library, so its webrtc:: and BoringSSL
#     code never meets libcleona_voice_apm.so's webrtc:: code or another
#     crypto library in the process (or, on iOS, in the static Runner link).
#   skeleton (Android x86_64, the iOS simulator and macOS x86_64 — the
#     release has no prebuilt archive for them, they do not knock; or
#     -DCLEONA_WEBRTC_SKELETON=ON): no libwebrtc; cleona_webrtc_stack()
#     answers 0 and the Dart side treats the library as missing.
#
# Licences: libwebrtc BSD-3-Clause with the WebRTC patent grant, BoringSSL
# (OpenSSL/ISC/MIT parts), abseil (Apache-2.0); the texts are in
# assets/licenses/libwebrtc.txt and assets/licenses/abseil.txt (bundle and
# licence page), the archive's own NOTICE in the cache.

cmake_minimum_required(VERSION 3.16)
project(cleona_webrtc C CXX)

option(CLEONA_WEBRTC_SKELETON "Build the skeleton without libwebrtc" OFF)

# The platform name of scripts/fetch-libwebrtc.sh, or empty for the skeleton.
set(_cw_platform "")
if(NOT CLEONA_WEBRTC_SKELETON)
  if(ANDROID)
    # Telephones are never a door (S457 E-30, D-174), they knock: the caller side.
    if(ANDROID_ABI STREQUAL "arm64-v8a")
      set(_cw_platform android-arm64)
    else()
      message(STATUS "cleona_webrtc: no prebuilt libwebrtc for Android ${ANDROID_ABI} "
                     "(the release carries arm64-v8a only) — skeleton, this ABI does not knock")
    endif()
  elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    if(NOT CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64|amd64)$")
      message(FATAL_ERROR "cleona_webrtc: no pinned libwebrtc for Linux ${CMAKE_SYSTEM_PROCESSOR} "
                          "(scripts/fetch-libwebrtc.sh pins linux-x86_64)")
    endif()
    set(_cw_platform linux-x86_64)
  elseif(WIN32)
    if(NOT CMAKE_SIZEOF_VOID_P EQUAL 8 OR CMAKE_SYSTEM_PROCESSOR MATCHES "^(ARM64|arm64|aarch64)$")
      message(FATAL_ERROR "cleona_webrtc: no pinned libwebrtc for Windows ${CMAKE_SYSTEM_PROCESSOR} "
                          "(scripts/fetch-libwebrtc.sh pins windows-x86_64)")
    endif()
    set(_cw_platform windows-x86_64)
  elseif(CMAKE_SYSTEM_NAME STREQUAL "iOS")
    # iOS knocks, it is never a door (telephones, S457 E-30, D-174). The
    # release's iOS archive carries ONE slice, arm64 for the device
    # (platform iOS, minos 14.0, measured S462) — the simulator gets the
    # skeleton like Android x86_64.
    if(CMAKE_OSX_SYSROOT MATCHES "[Ss]imulator")
      message(STATUS "cleona_webrtc: no prebuilt libwebrtc for the iOS simulator "
                     "(the release carries the device slice only) — skeleton, the simulator does not knock")
    elseif(NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64")
      message(FATAL_ERROR "cleona_webrtc: no pinned libwebrtc for iOS '${CMAKE_OSX_ARCHITECTURES}' "
                          "(scripts/fetch-libwebrtc.sh pins ios-arm64, one architecture per build)")
    else()
      set(_cw_platform ios-arm64)
    endif()
  elseif(APPLE)
    # macOS is door and caller. The release has a macOS archive for arm64
    # only (thin, minos 14.0, measured S462): an x86_64 build is the
    # skeleton — an Intel Mac has no WebRTC door and knocks at none.
    set(_cw_arch "${CMAKE_OSX_ARCHITECTURES}")
    if(NOT _cw_arch)
      set(_cw_arch "${CMAKE_HOST_SYSTEM_PROCESSOR}")
    endif()
    if(_cw_arch STREQUAL "arm64")
      set(_cw_platform macos-arm64)
    elseif(_cw_arch STREQUAL "x86_64")
      message(STATUS "cleona_webrtc: no prebuilt libwebrtc for macOS x86_64 "
                     "(the release carries arm64 only) — skeleton, this build has no WebRTC door")
    else()
      message(FATAL_ERROR "cleona_webrtc: build one macOS architecture at a time, not '${_cw_arch}' "
                          "(scripts/build-macos-libs.sh builds arm64 and x86_64 apart and merges them with lipo)")
    endif()
  endif()
endif()

if(_cw_platform STREQUAL "")
  # iOS requires static libraries (no own dylibs allowed) — same switch as
  # native/cleona_link/CMakeLists.txt; the archive goes into libcleona_all.a.
  if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
    add_library(cleona_webrtc STATIC src/cleona_webrtc.cc)
  else()
    add_library(cleona_webrtc SHARED src/cleona_webrtc.cc)
  endif()
  set_target_properties(cleona_webrtc PROPERTIES CXX_STANDARD 20
    CXX_STANDARD_REQUIRED ON CXX_VISIBILITY_PRESET hidden
    POSITION_INDEPENDENT_CODE ON)
  target_include_directories(cleona_webrtc PUBLIC include)
  if(WIN32)
    set_target_properties(cleona_webrtc PROPERTIES PREFIX "")
  endif()
  return()
endif()

# ── Load and verify libwebrtc + toolchain (scripts/fetch-libwebrtc.sh) ──────

get_filename_component(_cw_repo "${CMAKE_CURRENT_SOURCE_DIR}/../.." ABSOLUTE)
set(_cw_fetch "${_cw_repo}/scripts/fetch-libwebrtc.sh")
if(WIN32)
  # The bash of Git for Windows, next to the git.exe that checks out this
  # repository (<git root>\cmd\git.exe or <git root>\mingw64\bin\git.exe ->
  # <git root>\bin\bash.exe) — the same lookup as Find-GitBash in
  # windows/provision-translate.ps1; that bash brings curl, sha256sum,
  # base64, cygpath. The cache lives in the provisioned-libraries directory
  # of the runner (CLEONA_LIBS_DIR, default %LOCALAPPDATA%\cleona-libs).
  find_package(Git REQUIRED)
  get_filename_component(_cw_dir "${GIT_EXECUTABLE}" DIRECTORY)
  set(_cw_bash "")
  foreach(_cw_up 1 2 3)
    foreach(_cw_rel bin/bash.exe usr/bin/bash.exe)
      if(NOT _cw_bash AND EXISTS "${_cw_dir}/${_cw_rel}")
        set(_cw_bash "${_cw_dir}/${_cw_rel}")
      endif()
    endforeach()
    get_filename_component(_cw_dir "${_cw_dir}" DIRECTORY)
  endforeach()
  if(NOT _cw_bash)
    message(FATAL_ERROR "cleona_webrtc: no bash.exe of Git for Windows above ${GIT_EXECUTABLE} — "
                        "scripts/fetch-libwebrtc.sh is the one place that pins and verifies libwebrtc")
  endif()
  set(_cw_libs "$ENV{CLEONA_LIBS_DIR}")
  if(NOT _cw_libs)
    set(_cw_libs "$ENV{LOCALAPPDATA}/cleona-libs")
  endif()
  file(TO_CMAKE_PATH "${_cw_libs}/cleona-webrtc" _cw_cache)
  # set -o igncr: a checkout with core.autocrlf=true gives the script CRLF
  # line ends (the same guard as provision-translate.ps1).
  execute_process(
    COMMAND "${CMAKE_COMMAND}" -E env "CLEONA_WEBRTC_CACHE=${_cw_cache}" "CLEONA_CMAKE=${CMAKE_COMMAND}"
            "${_cw_bash}" -c "set -o igncr 2>/dev/null || true; f=$(cygpath -u \"$0\"); . \"$f\" \"$@\""
            "${_cw_fetch}" --print-paths ${_cw_platform}
    OUTPUT_VARIABLE _cw_paths
    RESULT_VARIABLE _cw_rc)
else()
  execute_process(
    COMMAND bash "${_cw_fetch}" --print-paths ${_cw_platform}
    OUTPUT_VARIABLE _cw_paths
    RESULT_VARIABLE _cw_rc)
endif()
if(NOT _cw_rc EQUAL 0)
  message(FATAL_ERROR "cleona_webrtc: scripts/fetch-libwebrtc.sh ${_cw_platform} failed (exit ${_cw_rc}) — "
                      "no WebRTC door without the verified libwebrtc")
endif()
string(REPLACE "\r" "" _cw_paths "${_cw_paths}")
string(REPLACE "\n" ";" _cw_lines "${_cw_paths}")
foreach(_cw_line IN LISTS _cw_lines)
  if(_cw_line MATCHES "^([A-Z_]+)=(.+)$")
    set(_CW_${CMAKE_MATCH_1} "${CMAKE_MATCH_2}")
  endif()
endforeach()
foreach(_cw_key WEBRTC_ROOT WEBRTC_LIB CLANG_ROOT LIBCXX_INCLUDE LIBCXXABI_INCLUDE LIBCXX_CONFIG)
  if(NOT _CW_${_cw_key})
    message(FATAL_ERROR "cleona_webrtc: fetch-libwebrtc.sh named no ${_cw_key}")
  endif()
endforeach()

set(_cw_src "${CMAKE_CURRENT_SOURCE_DIR}/src/cleona_webrtc.cc")
set(_cw_common_defs
  -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE
  -D_LIBCPP_INSTRUMENTED_WITH_ASAN=0
  -DNDEBUG
  -DCLEONA_WEBRTC_WITH_LIBWEBRTC)
set(_cw_includes
  -I "${CMAKE_CURRENT_SOURCE_DIR}/include"
  -I "${_CW_WEBRTC_ROOT}/include"
  -I "${_CW_WEBRTC_ROOT}/include/third_party/abseil-cpp")
set(_cw_warnings
  -Wno-deprecated-declarations
  # libwebrtc's headers annotate some pointers with absl_nonnull and leave
  # others bare; Chromium builds them without this warning too.
  -Wno-nullability-completeness)

# ── Windows x86_64: clang-cl + MSVC linker, static runtime ──────────────────

if(WIN32)
  set(_cw_clang "${_CW_CLANG_ROOT}/bin/clang-cl.exe")
  set(_cw_glue "${CMAKE_CURRENT_BINARY_DIR}/cleona_webrtc_glue.obj")
  # libc++ ahead of the MSVC headers: as -I (user) directories they are
  # searched before the MSVC/UCRT system directories clang-cl finds itself;
  # -nostdinc++ keeps clang from adding its own C++ library path. /MT and
  # /GR- /EHs-c- as webrtc.lib is built (/DEFAULTLIB:libcmt.lib, measured
  # S462); __config_site sets _LIBCPP_NO_AUTO_LINK, so no c++.lib is asked for.
  set(_cw_flags
    /nologo /c /std:c++20 /O2 /MT /GR- /EHs-c- /Gy /Gw /Zc:inline
    /clang:-nostdinc++
    -I "${_CW_LIBCXX_CONFIG}"
    -I "${_CW_LIBCXX_INCLUDE}"
    -I "${_CW_LIBCXXABI_INCLUDE}"
    ${_cw_common_defs}
    -DWEBRTC_WIN -DNOMINMAX -DWIN32_LEAN_AND_MEAN -DUNICODE -D_UNICODE
    -D_HAS_EXCEPTIONS=0 -D_CRT_SECURE_NO_WARNINGS
    -D_WIN32_WINNT=0x0A00 -DWINVER=0x0A00
    ${_cw_includes}
    ${_cw_warnings})
  add_custom_command(
    OUTPUT "${_cw_glue}"
    COMMAND "${_cw_clang}" ${_cw_flags} "${_cw_src}" "/Fo${_cw_glue}"
    DEPENDS "${_cw_src}" "${CMAKE_CURRENT_SOURCE_DIR}/include/cleona_webrtc.h"
    COMMENT "cleona_webrtc: glue with Chromium clang-cl against libwebrtc m160.8195.0.1"
    VERBATIM)
  set_source_files_properties("${_cw_glue}" PROPERTIES EXTERNAL_OBJECT TRUE GENERATED TRUE)

  # clang-cl's own builtins (128-bit arithmetic in abseil/BoringSSL objects).
  file(GLOB _cw_builtins "${_CW_CLANG_ROOT}/lib/clang/*/lib/windows/clang_rt.builtins-x86_64.lib")
  if(NOT _cw_builtins)
    message(FATAL_ERROR "cleona_webrtc: clang_rt.builtins-x86_64.lib missing in ${_CW_CLANG_ROOT}")
  endif()

  add_library(cleona_webrtc SHARED "${_cw_glue}")
  target_include_directories(cleona_webrtc PUBLIC include)
  # One DLL, statically linked: libwebrtc, BoringSSL, libc++ and the MSVC
  # runtime (/MT) are inside cleona_webrtc.dll, which imports only system
  # DLLs. Only the dllexport'ed cleona_webrtc_* functions are exported
  # (include/cleona_webrtc.h); memory crosses the interface only through
  # cleona_webrtc_free, so its own runtime is no hazard.
  set_target_properties(cleona_webrtc PROPERTIES PREFIX "" LINKER_LANGUAGE C
    MSVC_RUNTIME_LIBRARY "MultiThreaded")
  target_link_options(cleona_webrtc PRIVATE /OPT:REF /OPT:ICF /INCREMENTAL:NO
    # Which archive members went in — the list the licence texts are checked
    # against (assets/licenses/INDEX.txt).
    "/MAP:${CMAKE_CURRENT_BINARY_DIR}/cleona_webrtc.map.txt")
  target_link_libraries(cleona_webrtc PRIVATE "${_CW_WEBRTC_LIB}" ${_cw_builtins}
    ws2_32 secur32 winmm iphlpapi crypt32 bcrypt ntdll userenv advapi32 ole32
    shell32 user32 dbghelp)
  return()
endif()

# ── iOS arm64 and macOS arm64: Chromium clang, then the Apple linker ────────

if(APPLE)
  # The SDK the Apple toolchain of this build uses; the Chromium clang has
  # none of its own. iOS builds name it (scripts/build-ios-libs.sh), a macOS
  # build may leave CMAKE_OSX_SYSROOT empty or as the SDK name.
  set(_cw_sysroot "${CMAKE_OSX_SYSROOT}")
  if(NOT IS_DIRECTORY "${_cw_sysroot}")
    if(_cw_platform STREQUAL "ios-arm64")
      set(_cw_sdk iphoneos)
    else()
      set(_cw_sdk macosx)
    endif()
    execute_process(COMMAND xcrun --sdk ${_cw_sdk} --show-sdk-path
      OUTPUT_VARIABLE _cw_sysroot OUTPUT_STRIP_TRAILING_WHITESPACE RESULT_VARIABLE _cw_rc)
    if(NOT _cw_rc EQUAL 0 OR NOT IS_DIRECTORY "${_cw_sysroot}")
      message(FATAL_ERROR "cleona_webrtc: no ${_cw_sdk} SDK (xcrun --sdk ${_cw_sdk} --show-sdk-path)")
    endif()
  endif()
  # Both archives are built for iOS 14.0 / macOS 14.0 (LC_BUILD_VERSION of
  # every member, measured S462). The glue is compiled for the deployment
  # target of the build, never below what libwebrtc itself needs.
  set(_cw_min "${CMAKE_OSX_DEPLOYMENT_TARGET}")
  if(_cw_platform STREQUAL "ios-arm64")
    if(NOT _cw_min OR _cw_min VERSION_LESS 14.0)
      set(_cw_min 14.0)
    endif()
    set(_cw_target "arm64-apple-ios${_cw_min}")
    set(_cw_platform_defs -DWEBRTC_POSIX -DWEBRTC_MAC -DWEBRTC_IOS)
  else()
    # A dylib that says macOS 11 while every libwebrtc member says 14.0
    # would hide what the library needs: build it for 14.0 or not at all.
    if(NOT _cw_min OR _cw_min VERSION_LESS 14.0)
      message(FATAL_ERROR "cleona_webrtc: libwebrtc m160.8195.0.1 for macOS is built for macOS 14.0; "
                          "configure with CMAKE_OSX_DEPLOYMENT_TARGET >= 14.0 (scripts/build-macos-libs.sh does)")
    endif()
    set(_cw_target "arm64-apple-macos${_cw_min}")
    set(_cw_platform_defs -DWEBRTC_POSIX -DWEBRTC_MAC)
  endif()

  set(_cw_clang "${_CW_CLANG_ROOT}/bin/clang++")
  set(_cw_glue "${CMAKE_CURRENT_BINARY_DIR}/cleona_webrtc_glue.o")
  set(_cw_exports "${CMAKE_CURRENT_SOURCE_DIR}/cleona_webrtc_apple.exports")
  add_custom_command(
    OUTPUT "${_cw_glue}"
    COMMAND "${_cw_clang}" "--target=${_cw_target}" -isysroot "${_cw_sysroot}"
            -std=c++20 -O2 -g0
            -fno-rtti -fno-exceptions
            -fvisibility=hidden -fvisibility-inlines-hidden
            -ffunction-sections -fdata-sections
            -nostdinc++
            -isystem "${_CW_LIBCXX_CONFIG}"
            -isystem "${_CW_LIBCXX_INCLUDE}"
            -isystem "${_CW_LIBCXXABI_INCLUDE}"
            ${_cw_common_defs} ${_cw_platform_defs}
            ${_cw_includes} ${_cw_warnings}
            -c "${_cw_src}" -o "${_cw_glue}"
    DEPENDS "${_cw_src}" "${CMAKE_CURRENT_SOURCE_DIR}/include/cleona_webrtc.h"
    COMMENT "cleona_webrtc: glue with Chromium clang against libwebrtc m160.8195.0.1 (${_cw_platform})"
    VERBATIM)
  set_source_files_properties("${_cw_glue}" PROPERTIES EXTERNAL_OBJECT TRUE GENERATED TRUE)

  if(_cw_platform STREQUAL "ios-arm64")
    # iOS: a static archive for libcleona_all.a (no own dylibs on iOS), but
    # NOT libwebrtc.a itself. The Runner force-loads libcleona_all.a, which
    # would load all 3454 members of libwebrtc.a, and their hidden symbols
    # would meet the other libraries of the merge in one link: the archive
    # defines opus_encode, opus_decode, … (70 names of libopus.a, which the
    # merge carries too) and operator new/delete (measured S462). So a
    # single-object prelink first, as Xcode's "Perform Single-Object
    # Prelink" does: `ld -r` loads from libwebrtc.a only the members the glue
    # needs, and with the exported symbols list every symbol but
    # cleona_webrtc_* becomes local (`ld -r` turns private externs into
    # local symbols unless -keep_private_externs). Nothing of webrtc::,
    # BoringSSL or Chromium's libc++ can then bind to or collide with
    # another library of the merge. `-t` logs every loaded member — the list
    # the licence texts are checked against (assets/licenses/INDEX.txt).
    set(_cw_prelinked "${CMAKE_CURRENT_BINARY_DIR}/cleona_webrtc_prelinked.o")
    add_custom_command(
      OUTPUT "${_cw_prelinked}"
      COMMAND /bin/sh -c "xcrun ld -r -arch arm64 -exported_symbols_list \"$1\" -o \"$2\" \"$3\" \"$4\" -t > \"$5\""
              sh "${_cw_exports}" "${_cw_prelinked}" "${_cw_glue}" "${_CW_WEBRTC_LIB}"
              "${CMAKE_CURRENT_BINARY_DIR}/cleona_webrtc.linkmap"
      DEPENDS "${_cw_glue}" "${_cw_exports}"
      COMMENT "cleona_webrtc: single-object prelink with libwebrtc (only cleona_webrtc_* stays global)"
      VERBATIM)
    set_source_files_properties("${_cw_prelinked}" PROPERTIES EXTERNAL_OBJECT TRUE GENERATED TRUE)
    add_library(cleona_webrtc STATIC "${_cw_prelinked}")
    set_target_properties(cleona_webrtc PROPERTIES LINKER_LANGUAGE C)
    target_include_directories(cleona_webrtc PUBLIC include)
    return()
  endif()

  # macOS: one dylib, statically linked with libwebrtc, exporting only
  # cleona_webrtc_*. Chromium's libc++ (std::__Cr) is inside libwebrtc.a;
  # libc++abi is the system's (-lc++ re-exports it: __cxa_*, the std::
  # exception type info, the personality routine). The frameworks are those
  # the members the glue needs refer to (CFString*, CFBundle*,
  # CFPreferences*, NSObject, NSThread; S462, from the archive's symbol
  # tables). The Apple linker refuses undefined symbols in a dylib by
  # default (-undefined error), like -z defs on Linux.
  add_library(cleona_webrtc SHARED "${_cw_glue}")
  target_include_directories(cleona_webrtc PUBLIC include)
  set_target_properties(cleona_webrtc PROPERTIES LINKER_LANGUAGE C)
  target_link_options(cleona_webrtc PRIVATE
    "-Wl,-exported_symbols_list,${_cw_exports}"
    "-Wl,-dead_strip"
    "-Wl,-x"
    "-Wl,-S"
    "-Wl,-map,${CMAKE_CURRENT_BINARY_DIR}/cleona_webrtc.linkmap")
  target_link_libraries(cleona_webrtc PRIVATE "${_CW_WEBRTC_LIB}" c++
    "-framework Foundation" "-framework CoreFoundation")
  return()
endif()

# ── Linux x86_64 and Android arm64-v8a: Chromium clang, then the C linker ───

set(_cw_clang "${_CW_CLANG_ROOT}/bin/clang++")
set(_cw_glue "${CMAKE_CURRENT_BINARY_DIR}/cleona_webrtc_glue.o")
set(_cw_flags
  -std=c++20 -O2 -fPIC -g0
  -fno-rtti -fno-exceptions
  -fvisibility=hidden -fvisibility-inlines-hidden
  -ffunction-sections -fdata-sections
  -nostdinc++
  -isystem "${_CW_LIBCXX_CONFIG}"
  -isystem "${_CW_LIBCXX_INCLUDE}"
  -isystem "${_CW_LIBCXXABI_INCLUDE}"
  ${_cw_common_defs}
  -DWEBRTC_POSIX -DWEBRTC_LINUX
  ${_cw_includes}
  ${_cw_warnings})
if(ANDROID)
  # The Chromium clang compiles for the Android target against the NDK's
  # sysroot (bionic headers at the app's minimum API level); the NDK
  # toolchain of this CMake build links, with its own compiler-rt.
  list(APPEND _cw_flags
    "--target=aarch64-linux-android${ANDROID_PLATFORM_LEVEL}"
    "--sysroot=${CMAKE_SYSROOT}"
    -DWEBRTC_ANDROID)
  set(_cw_system_libs log dl m)
else()
  set(_cw_system_libs pthread dl m)
endif()

add_custom_command(
  OUTPUT "${_cw_glue}"
  COMMAND "${_cw_clang}" ${_cw_flags} -c "${_cw_src}" -o "${_cw_glue}"
  DEPENDS "${_cw_src}" "${CMAKE_CURRENT_SOURCE_DIR}/include/cleona_webrtc.h"
  COMMENT "cleona_webrtc: glue with Chromium clang against libwebrtc m160.8195.0.1 (${_cw_platform})"
  VERBATIM)
set_source_files_properties("${_cw_glue}" PROPERTIES EXTERNAL_OBJECT TRUE GENERATED TRUE)

add_library(cleona_webrtc SHARED "${_cw_glue}")
target_include_directories(cleona_webrtc PUBLIC include)
# Linked as C: the C++ runtime is libc++ inside libwebrtc.a; neither the host
# libstdc++ nor the NDK's libc++ nor their headers take part.
set_target_properties(cleona_webrtc PROPERTIES LINKER_LANGUAGE C)
target_link_options(cleona_webrtc PRIVATE
  "-Wl,--version-script=${CMAKE_CURRENT_SOURCE_DIR}/cleona_webrtc.map"
  "-Wl,--exclude-libs,ALL"
  "-Wl,--gc-sections"
  "-Wl,-Bsymbolic"
  "-Wl,-z,defs"
  "-Wl,--strip-all"
  # Which archive members went in — the list the licence texts are checked
  # against (assets/licenses/INDEX.txt).
  "-Wl,-Map=${CMAKE_CURRENT_BINARY_DIR}/cleona_webrtc.linkmap")
target_link_libraries(cleona_webrtc PRIVATE "${_CW_WEBRTC_LIB}" ${_cw_system_libs})
