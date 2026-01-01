# Toolchain file for building libcleona_translate for iOS (arm64), used by
# scripts/build-ios-libs.sh (build_bergamot).
#
# Why a toolchain file and not -DCMAKE_SYSTEM_NAME=iOS on the command line
# like the other iOS builds of that script: ssplit-cpp builds PCRE2 as an
# ExternalProject and forwards only CMAKE_TOOLCHAIN_FILE to it, not
# CMAKE_SYSTEM_NAME, CMAKE_OSX_SYSROOT or CMAKE_OSX_ARCHITECTURES
# (ssplit-cpp/cmake/FindPCRE2.cmake, PCRE2_CONFIGURE_OPTIONS;
# S407-BERGAMOT-PROBE.md §7.1). Without this file PCRE2 would be built for the
# macOS host and the link would fail or, worse, mix architectures.
#
# The ExternalProject re-reads this file without any -D values, so the three
# settings come from the environment, exported by the build script before
# cmake and ninja run.

foreach(_var CLEONA_TRANSLATE_IOS_SYSROOT CLEONA_TRANSLATE_IOS_DEPLOYMENT_TARGET)
  if(NOT DEFINED ENV{${_var}} OR "$ENV{${_var}}" STREQUAL "")
    message(FATAL_ERROR "${_var} is not set in the environment "
            "(scripts/build-ios-libs.sh build_bergamot exports it).")
  endif()
endforeach()

set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_SYSTEM_PROCESSOR arm64)
set(CMAKE_OSX_ARCHITECTURES arm64 CACHE STRING "" FORCE)
set(CMAKE_OSX_SYSROOT "$ENV{CLEONA_TRANSLATE_IOS_SYSROOT}" CACHE PATH "" FORCE)
set(CMAKE_OSX_DEPLOYMENT_TARGET "$ENV{CLEONA_TRANSLATE_IOS_DEPLOYMENT_TARGET}" CACHE STRING "" FORCE)
# Static archives only; try_compile must not try to link an iOS executable.
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
