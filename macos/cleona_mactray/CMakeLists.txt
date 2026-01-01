# libcleona_mactray — the macOS menu bar icon of the daemon (NSStatusBar),
# v4_2 §22.6 ("tray via NSStatusBar FFI"), §22.9.
#
# macOS only. Linux has its tray through GTK/AppIndicator in Dart
# (lib/core/tray/native_tray.dart), Windows through cleona_tray.dll
# (windows/cleona_tray/), iOS and Android have no tray (§22.9).
#
# Build (macOS, the way scripts/build-macos-libs.sh does it):
#   cmake -GNinja -S macos/cleona_mactray -B build/mactray \
#         -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0
#   ninja -C build/mactray
# Output: libcleona_mactray.dylib — copied by the build script into
# build/macos-libs/<arch>/ and by .github/workflows/ios-build.yml into
# Cleona.app/Contents/Frameworks/, where the daemon opens it
# (lib/core/tray/mac_status_bar.dart, AppPaths.macFrameworksDir).

cmake_minimum_required(VERSION 3.13)

project(cleona_mactray
        VERSION 1.0.0
        LANGUAGES C OBJC
        DESCRIPTION "Cleona macOS menu bar icon (NSStatusBar)")

if(NOT APPLE OR CMAKE_SYSTEM_NAME STREQUAL "iOS")
  message(FATAL_ERROR "cleona_mactray is macOS only (iOS has no menu bar icon, §22.9)")
endif()

add_library(cleona_mactray SHARED cleona_mactray.m)

target_compile_options(cleona_mactray PRIVATE
  -fobjc-arc -fvisibility=hidden -Wall -Wextra -O2)

target_link_libraries(cleona_mactray PRIVATE
  "-framework AppKit"
  "-framework Foundation")
