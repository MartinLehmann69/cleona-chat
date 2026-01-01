#!/bin/bash
###############################################################################
# build-ios-libs.sh — Build native libraries for iOS
#
# Builds libsodium, liboqs, libzstd, liberasurecode, libopus, whisper.cpp,
# the cleona_* shims (link, voice, video) as STATIC libraries (.a) for iOS.
#
# iOS does not allow loading custom dynamic libraries — all native code must
# be statically linked into the app binary. Flutter's dart:ffi then accesses
# the symbols via DynamicLibrary.process().
#
# Output: XCFrameworks in build/ios-frameworks/<lib>.xcframework
# Each XCFramework bundles arm64-iphoneos + arm64-iphonesimulator slices.
#
# Must run on macOS with Xcode installed (xcrun, clang, iOS SDKs).
#
# Prerequisites (Homebrew):
#   brew install cmake autoconf automake libtool ninja pkg-config git
#
# Usage:
#   ./scripts/build-ios-libs.sh                      # all libs, device + sim
#   ./scripts/build-ios-libs.sh --device-only         # arm64-iphoneos only
#   ./scripts/build-ios-libs.sh --sim-only            # arm64-iphonesimulator
#   ./scripts/build-ios-libs.sh sodium                # only libsodium
#   ./scripts/build-ios-libs.sh sodium oqs            # only libsodium + liboqs
#   ./scripts/build-ios-libs.sh smb2                  # only smb2.framework (DYNAMIC,
#                                                     #   LGPL; not in "all", see build_smb2)
#   ./scripts/build-ios-libs.sh --device-only translate  # only libcleona_translate (Bergamot +
#                                                     #   CLD2; not in "all", see build_bergamot)
###############################################################################
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "ERROR: This script must run on macOS (needs Xcode iOS SDK)."
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ── Flag parsing ─────────────────────────────────────────────────────────────
BUILD_DEVICE=1
BUILD_SIM=1
while [[ "${1:-}" == --* ]]; do
    case "$1" in
        --device-only) BUILD_SIM=0; shift ;;
        --sim-only) BUILD_DEVICE=0; shift ;;
        *) echo "Unknown flag: $1"; exit 1 ;;
    esac
done

TARGETS=("${@:-all}")

IOS_DEPLOYMENT_TARGET="${IOS_DEPLOYMENT_TARGET:-13.0}"

LIBSODIUM_VERSION="1.0.20"
LIBOQS_VERSION="0.15.0"
LIBZSTD_VERSION="1.5.6"
LIBERASURECODE_VERSION="1.6.2"
LIBOPUS_VERSION="1.5.2"
WHISPER_VERSION="v1.8.4"  NPROC="$(sysctl -n hw.ncpu)"

# macOS Homebrew names libtool as glibtool to avoid conflict with Apple's
# libtool. Autotools scripts (autogen.sh) look for libtoolize which is
# glibtoolize on macOS. Ensure the symlink path from brew is on PATH.
if command -v glibtoolize &>/dev/null && ! command -v libtoolize &>/dev/null; then
    export LIBTOOLIZE="glibtoolize"
fi
XCFW_DIR="$PROJECT_DIR/build/ios-frameworks"
mkdir -p "$XCFW_DIR"

# ── SDK paths ────────────────────────────────────────────────────────────────
IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"

# ── Architecture setup ───────────────────────────────────────────────────────
setup_env() {
    local platform="$1"  # iphoneos | iphonesimulator
    case "$platform" in
        iphoneos)
            SDK_PATH="$IOS_SDK"
            ARCH="arm64"
            TARGET_TRIPLE="arm64-apple-ios${IOS_DEPLOYMENT_TARGET}"
            CONFIGURE_HOST="aarch64-apple-darwin"
            PLATFORM_TAG="device"
            ;;
        iphonesimulator)
            SDK_PATH="$SIM_SDK"
            ARCH="arm64"
            TARGET_TRIPLE="arm64-apple-ios${IOS_DEPLOYMENT_TARGET}-simulator"
            CONFIGURE_HOST="aarch64-apple-darwin"
            PLATFORM_TAG="simulator"
            ;;
        *) echo "Unknown platform: $platform"; exit 1 ;;
    esac

    CC="$(xcrun --sdk "$platform" -f clang)"
    CXX="$(xcrun --sdk "$platform" -f clang++)"
    AR="$(xcrun --sdk "$platform" -f ar)"
    RANLIB="$(xcrun --sdk "$platform" -f ranlib)"

    CFLAGS_BASE="-arch $ARCH -isysroot $SDK_PATH -target $TARGET_TRIPLE -O2 -fPIC"
    export CC CXX AR RANLIB
    export CFLAGS="$CFLAGS_BASE"
    export CXXFLAGS="$CFLAGS_BASE"
    export LDFLAGS="-arch $ARCH -isysroot $SDK_PATH -target $TARGET_TRIPLE"

    BUILD_DIR="/tmp/ios-libs-build-$PLATFORM_TAG"
    INSTALL_DIR="$BUILD_DIR/install"
    mkdir -p "$BUILD_DIR" "$INSTALL_DIR"

    echo ">>> Target: $platform ($ARCH) → $BUILD_DIR"
}

# ── XCFramework creator ─────────────────────────────────────────────────────
create_xcframework() {
    local name="$1"      # e.g. libsodium
    local device_lib="$2"  # path to device .a (or empty)
    local sim_lib="$3"     # path to simulator .a (or empty)
    local header_dir="${4:-}"  # optional headers

    local outdir="$XCFW_DIR/${name}.xcframework"
    rm -rf "$outdir"

    local args=()
    if [ -n "$device_lib" ] && [ -f "$device_lib" ]; then
        args+=(-library "$device_lib")
        if [ -n "$header_dir" ] && [ -d "$header_dir" ]; then
            args+=(-headers "$header_dir")
        fi
    fi
    if [ -n "$sim_lib" ] && [ -f "$sim_lib" ]; then
        args+=(-library "$sim_lib")
        if [ -n "$header_dir" ] && [ -d "$header_dir" ]; then
            args+=(-headers "$header_dir")
        fi
    fi

    if [ ${#args[@]} -eq 0 ]; then
        echo "  [!] No libraries found for $name — skipping XCFramework"
        return 1
    fi

    xcodebuild -create-xcframework "${args[@]}" -output "$outdir"
    echo "  ✓ $outdir"
}

# ── Individual build steps ───────────────────────────────────────────────────

build_libsodium() {
    local platform="$1"
    echo "── libsodium ($platform) ──────────────────────────────────────"
    setup_env "$platform"
    local src="$BUILD_DIR/libsodium"
    if [ ! -d "$src" ]; then
        git clone --depth 1 --branch "$LIBSODIUM_VERSION-RELEASE" \
            https://github.com/jedisct1/libsodium.git "$src"
    fi
    cd "$src"
    make distclean 2>/dev/null || true
    ./configure --host="$CONFIGURE_HOST" \
        --prefix="$INSTALL_DIR/sodium" \
        --enable-static --disable-shared \
        --disable-dependency-tracking
    make -j"$NPROC"
    make install
    cd "$PROJECT_DIR"
}

build_liboqs() {
    local platform="$1"
    echo "── liboqs ($platform) ─────────────────────────────────────────"
    setup_env "$platform"
    local src="$BUILD_DIR/liboqs"
    if [ -d "$src" ]; then
        local cached_tag
        cached_tag=$(git -C "$src" describe --tags --exact-match 2>/dev/null || echo "unknown")
        if [ "$cached_tag" != "$LIBOQS_VERSION" ]; then
            echo "  Cached liboqs is $cached_tag, need $LIBOQS_VERSION — re-cloning"
            rm -rf "$src"
        fi
    fi
    if [ ! -d "$src" ]; then
        git clone --depth 1 --branch "$LIBOQS_VERSION" \
            https://github.com/open-quantum-safe/liboqs.git "$src"
    fi
    cd "$src"
    rm -rf build-ios && mkdir build-ios && cd build-ios

    # iOS cross-compile via CMake toolchain variables (no external toolchain file)
    cmake -GNinja \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET" \
        -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
        -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
        -DCMAKE_INSTALL_PREFIX="$INSTALL_DIR/oqs" \
        -DCMAKE_BUILD_TYPE=Release \
        -DBUILD_SHARED_LIBS=OFF \
        -DOQS_USE_OPENSSL=OFF \
        -DOQS_MINIMAL_BUILD="KEM_ml_kem_768;SIG_ml_dsa_65" \
        -DOQS_DIST_BUILD=ON \
        -DOQS_PERMIT_UNSUPPORTED_ARCHITECTURE=ON \
        ..
    ninja -j"$NPROC" install
    cd "$PROJECT_DIR"
}

build_libzstd() {
    local platform="$1"
    echo "── libzstd ($platform) ────────────────────────────────────────"
    setup_env "$platform"
    local src="$BUILD_DIR/zstd"
    if [ ! -d "$src" ]; then
        git clone --depth 1 --branch "v$LIBZSTD_VERSION" \
            https://github.com/facebook/zstd.git "$src"
    fi
    cd "$src/build/cmake"
    rm -rf build-ios && mkdir build-ios && cd build-ios
    cmake -GNinja \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET" \
        -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
        -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
        -DCMAKE_INSTALL_PREFIX="$INSTALL_DIR/zstd" \
        -DCMAKE_BUILD_TYPE=Release \
        -DZSTD_BUILD_STATIC=ON \
        -DZSTD_BUILD_SHARED=OFF \
        -DZSTD_BUILD_PROGRAMS=OFF \
        -DZSTD_BUILD_TESTS=OFF \
        ..
    ninja -j"$NPROC" install
    cd "$PROJECT_DIR"
}

build_liberasurecode() {
    local platform="$1"
    echo "── liberasurecode ($platform) ─────────────────────────────────"
    setup_env "$platform"
    local src="$BUILD_DIR/liberasurecode"
    if [ ! -d "$src" ]; then
        git clone --depth 1 --branch "$LIBERASURECODE_VERSION" \
            https://opendev.org/openstack/liberasurecode.git "$src"
    fi
    cd "$src"
    make distclean 2>/dev/null || true
    if [ -d m4 ] && [ ! -f "m4/lt~obsolete.m4" ]; then
        touch "m4/lt~obsolete.m4"
    fi
    ./autogen.sh
    CFLAGS="$CFLAGS -Wno-strict-prototypes -Wno-error" \
    ./configure --host="$CONFIGURE_HOST" \
        --prefix="$INSTALL_DIR/ec" \
        --enable-static --disable-shared
    make -j"$NPROC"
    make install
    cd "$PROJECT_DIR"
}

build_libopus() {
    local platform="$1"
    echo "── libopus ($platform) ────────────────────────────────────────"
    setup_env "$platform"
    local src="$BUILD_DIR/opus"
    if [ ! -d "$src" ]; then
        git clone --depth 1 --branch "v$LIBOPUS_VERSION" \
            https://github.com/xiph/opus.git "$src"
    fi
    cd "$src"
    make distclean 2>/dev/null || true
    # macOS APFS + newer libtool may drop lt~obsolete.m4 (tilde in filename)
    if [ -d m4 ] && [ ! -f "m4/lt~obsolete.m4" ]; then
        touch "m4/lt~obsolete.m4"
    fi
    ./autogen.sh
    ./configure --host="$CONFIGURE_HOST" \
        --prefix="$INSTALL_DIR/opus" \
        --enable-static --disable-shared \
        --disable-doc --disable-extra-programs
    make -j"$NPROC"
    make install
    cd "$PROJECT_DIR"
}

build_whisper() {
    local platform="$1"
    echo "── whisper.cpp ($platform) ────────────────────────────────────"
    setup_env "$platform"
    local src="$BUILD_DIR/whisper.cpp"
    if [ ! -d "$src" ]; then
        git clone --depth 1 --branch "$WHISPER_VERSION" \
            https://github.com/ggerganov/whisper.cpp.git "$src"
    fi
    cd "$src"
    rm -rf build-ios && mkdir build-ios && cd build-ios

    # Metal acceleration only on device (not simulator). Requires iOS Metal SDK
    # in the Xcode toolchain. Disable if Metal headers aren't available.
    local metal_flag="-DGGML_METAL=OFF"
    if [ "$platform" = "iphoneos" ] && [ -d "$SDK_PATH/System/Library/Frameworks/Metal.framework" ]; then
        metal_flag="-DGGML_METAL=ON"
    fi

    cmake -GNinja \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET" \
        -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
        -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
        -DCMAKE_INSTALL_PREFIX="$INSTALL_DIR/whisper" \
        -DCMAKE_BUILD_TYPE=Release \
        -DBUILD_SHARED_LIBS=OFF \
        -DWHISPER_BUILD_EXAMPLES=OFF \
        -DWHISPER_BUILD_TESTS=OFF \
        -DGGML_NATIVE=OFF \
        -DGGML_OPENMP=OFF \
        $metal_flag \
        ..
    ninja -j"$NPROC" install
    cd "$PROJECT_DIR"
}

build_cleona_link() {
    local platform="$1"
    echo "── libcleona_link (Elligator2, V4 §4d) ($platform) ────────────"
    setup_env "$platform"
    local src="$PROJECT_DIR/native/cleona_link"
    local build="$BUILD_DIR/cleona_link"
    rm -rf "$build" && mkdir -p "$build" && cd "$build"

    # No SODIUM_LIB: Monocypher 4.0.3 is vendored
    # (native/cleona_link/vendor/, migration plan §4d.5), no external
    # dependency. CMAKE_SYSTEM_NAME=iOS makes native/cleona_link/
    # CMakeLists.txt choose STATIC by itself. CLEONA_LINK_BUILD_SMOKE=OFF:
    # the step-0 gate (smoke
    # executables + the deliberately broken saboteur library) is a
    # standalone build artefact and would have no business on iOS anyway —
    # the saboteur exports the same three symbols and must never get
    # near the static merge.
    cmake -GNinja \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET" \
        -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
        -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCLEONA_LINK_BUILD_SMOKE=OFF \
        "$src"
    ninja -j"$NPROC"
    mkdir -p "$INSTALL_DIR/cleona_link/lib"
    cp libcleona_link.a "$INSTALL_DIR/cleona_link/lib/"
    cd "$PROJECT_DIR"
}

build_cleona_webrtc() {
    local platform="$1"
    echo "── libcleona_webrtc (WebRTC door, caller side) ($platform) ──────"
    setup_env "$platform"
    local src="$PROJECT_DIR/native/cleona_webrtc"
    local build="$BUILD_DIR/cleona_webrtc"
    rm -rf "$build" && mkdir -p "$build" && cd "$build"

    # iOS is a caller only (telephones are never a door, S457 E-30, D-174).
    # S462 stage 3: on the device (iphoneos) native/cleona_webrtc/
    # CMakeLists.txt loads the pinned libwebrtc m160.8195.0.1 for iOS through
    # scripts/fetch-libwebrtc.sh ios-arm64 (SHA-256 checked, cache outside
    # git, CLEONA_WEBRTC_CACHE), compiles the glue with the Chromium clang
    # and prelinks it with libwebrtc into ONE object in which only
    # cleona_webrtc_* is global (`ld -r` + exported symbols list) — so no
    # symbol of webrtc::, BoringSSL or Chromium's libc++ meets libsodium,
    # liboqs, libopus, … in the merged libcleona_all.a. The release has no
    # simulator slice: the simulator builds the skeleton
    # (cleona_webrtc_stack() == 0, the simulator does not knock).
    cmake -GNinja \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET" \
        -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
        -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
        -DCMAKE_BUILD_TYPE=Release \
        "$src"
    ninja -j"$NPROC"
    verify_cleona_webrtc "$platform" libcleona_webrtc.a
    mkdir -p "$INSTALL_DIR/cleona_webrtc/lib"
    cp libcleona_webrtc.a "$INSTALL_DIR/cleona_webrtc/lib/"
    cd "$PROJECT_DIR"
}

# Fail closed on what the merge gets from native/cleona_webrtc:
#   - every platform: exactly the eight cleona_webrtc_* of the ABI
#     (native/cleona_webrtc/include/cleona_webrtc.h) are defined globals —
#     anything else would enter the static Runner link with the merge;
#   - iphoneos: the stack is inside (local webrtc:: symbols of the prelinked
#     object) and the prelink resolved libwebrtc (no undefined webrtc::
#     reference left for the Runner link); the undefined references that
#     remain (system libraries and frameworks) are printed for the CI log.
#   - iphonesimulator: the skeleton, no webrtc:: at all.
verify_cleona_webrtc() {
    local platform="$1" archive="$2"
    local want got
    want="$(printf '%s\n' _cleona_webrtc_abi _cleona_webrtc_certificate_make \
        _cleona_webrtc_free _cleona_webrtc_session_close _cleona_webrtc_session_input \
        _cleona_webrtc_session_open _cleona_webrtc_session_send _cleona_webrtc_stack | sort)"
    # -m prints the kind: a "private external" (hidden) symbol counts as
    # global for nm -g but never leaves the object; only "external" does.
    got="$(nm -gUm "$archive" 2>/dev/null | grep -v 'private external' \
        | awk '{ print $NF }' | grep '^_' | sort -u || true)"
    if [ "$got" != "$want" ]; then
        echo "  [!] $archive: defined globals differ from the eight cleona_webrtc_* of the ABI:"
        diff <(echo "$want") <(echo "$got") | sed 's/^/      /' || true
        exit 1
    fi
    local webrtc_local
    webrtc_local="$(nm -m "$archive" 2>/dev/null | grep -c 'non-external.*6webrtc19P2PTransportChannel' || true)"
    if [ "$platform" = "iphoneos" ]; then
        if [ "$webrtc_local" -eq 0 ]; then
            echo "  [!] $archive: no libwebrtc inside (no local webrtc::P2PTransportChannel) — the skeleton was built for the device"
            exit 1
        fi
        # Captured first: under pipefail a `grep -q` that stops early would
        # turn nm's SIGPIPE into "no match".
        local undef undef_webrtc
        undef="$(nm -u "$archive" 2>/dev/null | grep -vE '^$|:$' | sort -u || true)"
        undef_webrtc="$(echo "$undef" | grep '6webrtc' || true)"
        if [ -n "$undef_webrtc" ]; then
            echo "  [!] $archive: the prelink left webrtc:: references undefined (ld -r did not load libwebrtc.a members):"
            echo "$undef_webrtc" | head -20 | sed 's/^/      /'
            exit 1
        fi
        echo "  ✓ libcleona_webrtc.a: libwebrtc prelinked, 8 globals ($(du -h "$archive" | cut -f1))"
        echo "    undefined C references left for the Runner link (system libraries/frameworks):"
        echo "$undef" | grep -v '^__Z' | tr '\n' ' ' | fold -w 110 | sed 's/^/      /' || true
        echo ""
    else
        if [ "$webrtc_local" -ne 0 ]; then
            echo "  [!] $archive: libwebrtc found in a $platform build that has no pinned archive"
            exit 1
        fi
        echo "  ✓ libcleona_webrtc.a: skeleton for $platform (no WebRTC door, cleona_webrtc_stack() == 0)"
    fi
}

# Dart FFI bridge to whisper.cpp (S280).
#
# native/whisper_wrapper.c provides whisper_full_from_ptr() plus the setters
# whisper_params_set_language/_n_threads. Since 2026-07-26 both setters are
# listed in ios/CleonaNative/cleona_exported_symbols.txt (lines 83-84) and thus
# must be resolved at runner link time — but they were never built for iOS.
# build-whisper-wrapper.sh claims in its header that
# "iOS/macOS-Statik-Builds linken die Quelle direkt mit"; for iOS that was not
# true. The last green iOS build (v3.1.156, 2026-07-24) predates those lines,
# and afterwards the prefix cache masked the breakage.
#
# Installed into whisper/lib because that directory is already on the merge
# subdir list.
build_whisper_wrapper() {
    local platform="$1"
    echo "── whisper_wrapper ($platform) ───────────────────────────────"
    setup_env "$platform"
    local src="$PROJECT_DIR/native/whisper_wrapper.c"
    local build="$BUILD_DIR/whisper_wrapper"
    rm -rf "$build" && mkdir -p "$build" && cd "$build"

    if [ ! -f "$INSTALL_DIR/whisper/include/whisper.h" ]; then
        echo "  [!] whisper.h missing in $INSTALL_DIR/whisper/include — whisper must be built first"
        exit 1
    fi

    # whisper.h pulls in ggml.h; in the install tree both live under include/,
    # and for some whisper releases additionally under ggml/include.
    local ggml_inc=""
    [ -d "$INSTALL_DIR/whisper/include/ggml" ] && ggml_inc="-I$INSTALL_DIR/whisper/include/ggml"

    # shellcheck disable=SC2086  # CFLAGS intentionally word-split (arch/-isysroot/-target)
    "$CC" $CFLAGS -I"$INSTALL_DIR/whisper/include" $ggml_inc \
        -c "$src" -o whisper_wrapper.o
    "$AR" rcs libwhisper_wrapper.a whisper_wrapper.o
    "$RANLIB" libwhisper_wrapper.a

    for sym in _whisper_params_set_language _whisper_params_set_n_threads _whisper_full_from_ptr; do
        if ! nm -g libwhisper_wrapper.a 2>/dev/null | grep -q "$sym"; then
            echo "  [!] libwhisper_wrapper.a does not define $sym"
            exit 1
        fi
    done

    mkdir -p "$INSTALL_DIR/whisper/lib"
    cp libwhisper_wrapper.a "$INSTALL_DIR/whisper/lib/"
    echo "  -> $INSTALL_DIR/whisper/lib/libwhisper_wrapper.a"
    cd "$PROJECT_DIR"
}

build_cleona_voice() {
    local platform="$1"
    echo "── libcleona_voice (VoiceProcessingIO) ($platform) ─────────────"
    setup_env "$platform"
    local src="$PROJECT_DIR/native/cleona_voice"
    local build="$BUILD_DIR/cleona_voice"
    rm -rf "$build" && mkdir -p "$build" && cd "$build"

    cmake -GNinja \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET" \
        -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
        -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCLEONA_IOS_STATIC=ON \
        -DCLEONA_VOICE_BUILD_MOCK=OFF \
        -DCLEONA_VOICE_BUILD_SMOKE=OFF \
        -DCLEONA_VOICE_APPLE_BUILD_CONFORMANCE=OFF \
        "$src"
    ninja -j"$NPROC"
    mkdir -p "$INSTALL_DIR/cleona_voice/lib" "$INSTALL_DIR/cleona_voice/include"
    cp apple/libcleona_voice.a "$INSTALL_DIR/cleona_voice/lib/"
    cp "$src/cleona_voice.h"   "$INSTALL_DIR/cleona_voice/include/"
    cd "$PROJECT_DIR"
}

build_cleona_video() {
    local platform="$1"
    echo "── libcleona_video (AVFoundation + VideoToolbox) ($platform) ───"
    setup_env "$platform"
    local src="$PROJECT_DIR/native/cleona_video"
    local build="$BUILD_DIR/cleona_video"
    rm -rf "$build" && mkdir -p "$build" && cd "$build"

    # CLEONA_VIDEO_STATIC=ON is redundant here (apple/CMakeLists.txt already chooses
    # STATIC for CMAKE_SYSTEM_NAME=iOS), but explicit: iOS has no
    # dlopen, dart:ffi uses DynamicLibrary.process(), so it MUST be a .a
    # that later lands in libcleona_all.a.
    cmake -GNinja \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET" \
        -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
        -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCLEONA_VIDEO_STATIC=ON \
        -DCLEONA_VIDEO_BUILD_MOCK=OFF \
        -DCLEONA_VIDEO_BUILD_SMOKE=OFF \
        "$src"
    ninja -j"$NPROC"
    mkdir -p "$INSTALL_DIR/cleona_video/lib" "$INSTALL_DIR/cleona_video/include"
    cp apple/libcleona_video.a "$INSTALL_DIR/cleona_video/lib/"
    cp "$src/cleona_video.h"   "$INSTALL_DIR/cleona_video/include/"
    cd "$PROJECT_DIR"
}

# libsmb2 — the SMB2/3 client of the media archive (owner S437 E-6 "3 b",
# vendored under native/cleona_smb/vendor/libsmb2, LGPL-2.1+).
#
# The ONE library of this script that is NOT static and NOT merged into
# libcleona_all.a: LGPL-2.1 section 6 lets the user replace the library, which
# a static link into the Runner binary would not allow. CMake builds a
# DYNAMIC smb2.framework (FRAMEWORK TRUE in native/cleona_smb/cmake/
# CMakeLists.txt, install name @rpath/smb2.framework/smb2); Dart opens it by
# name (lib/core/archive/smb2_ffi.dart, `smb2.framework/smb2`).
#
# NOT in ALL_LIBS and not embedded in the app yet: the iOS build of this
# target has not run on a macOS runner (S437-N09-LIBSMB2-BAU.md, "Offen").
# Embedding needs a pod with `vendored_frameworks` (ios/Podfile) that exists
# BEFORE `pod install` in .github/workflows/ios-build.yml — the workflow
# installs the pods while the native build still runs. Until then the archive
# reports SMB on iOS as "libsmb2 could not be loaded".
build_smb2() {
    local platform="$1"
    echo "── smb2.framework (libsmb2, dynamic) ($platform) ──────────────"
    setup_env "$platform"
    local src="$PROJECT_DIR/native/cleona_smb/cmake"
    local build="$BUILD_DIR/cleona_smb"
    rm -rf "$build" && mkdir -p "$build" && cd "$build"

    cmake -GNinja \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET" \
        -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
        -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
        -DCMAKE_BUILD_TYPE=Release \
        "$src"
    ninja -j"$NPROC"
    if [ ! -f smb2.framework/smb2 ]; then
        echo "  [!] smb2.framework/smb2 was not produced"
        exit 1
    fi
    # Dynamic, not an archive — fail closed if CMake produced anything else.
    if ! file smb2.framework/smb2 | grep -q 'dynamically linked shared library'; then
        echo "  [!] smb2.framework/smb2 is not a dynamic library"
        exit 1
    fi
    for sym in _smb2_init_context _smb2_connect_share _smb2_open _smb2_write _smb2_rename; do
        if ! nm -gU smb2.framework/smb2 2>/dev/null | grep -q " $sym\$"; then
            echo "  [!] smb2.framework does not export $sym"
            exit 1
        fi
    done
    mkdir -p "$INSTALL_DIR/smb2"
    rm -rf "$INSTALL_DIR/smb2/smb2.framework"
    cp -R smb2.framework "$INSTALL_DIR/smb2/"
    echo "  -> $INSTALL_DIR/smb2/smb2.framework ($(du -sh "$INSTALL_DIR/smb2/smb2.framework" | cut -f1))"
    cd "$PROJECT_DIR"
}

# libcleona_translate — Bergamot + CLD2 behind the C ABI of
# native/cleona_translate/cleona_translate.h (v4_2 §21.7a, D-64).
#
# NOT in ALL_LIBS and NOT on the merge list below yet: the iOS build of the
# engine has never run (S407-BERGAMOT-PROBE.md §7, "baubar, Erfolg auf dem
# ersten CI-Lauf unwahrscheinlich"). Its proof is the manual workflow
# .github/workflows/translate-probe.yml (owner S457 E-17 "Ü1 b"). The release
# workflow stays untouched until that proof is green; then `translate` joins
# ALL_LIBS and `cleona_translate/lib` the merge list (preflight Check 12 A
# then demands both together, because the XCFramework switches to make_xcfw).
#
# iOS-specific choices (S407-BERGAMOT-PROBE.md §7.2, §7.3):
#   - deployment target 15.5 (owner, S457-VORLAGE-UEBERSETZUNG.md §1), arm64;
#   - ruy for int8 and sgemm, Apple Accelerate off: the same arithmetic as on
#     Android arm64, and Marian's Accelerate path is hardwired to the macOS
#     SDK (marian-fork/CMakeLists.txt:652);
#   - a toolchain file instead of -DCMAKE_SYSTEM_NAME=iOS, because ssplit's
#     PCRE2 ExternalProject only inherits CMAKE_TOOLCHAIN_FILE; the file
#     reads sysroot and deployment target from the environment;
#   - PCRE2 without JIT (scripts/lib/translate-sources.sh);
#   - the CFLAGS/CXXFLAGS/LDFLAGS that setup_env exports carry the -target
#     triple of the global IOS_DEPLOYMENT_TARGET; they are removed for this
#     build so the toolchain file alone decides;
#   - STATIC library (CMakeLists switch); all engine archives are merged into
#     one libcleona_translate.a with `xcrun libtool -static`.
TRANSLATE_IOS_DEPLOYMENT_TARGET="15.5"

build_bergamot() {
    local platform="$1"
    echo "── libcleona_translate (Bergamot + CLD2) ($platform) ──────────"
    setup_env "$platform"
    # shellcheck source=scripts/lib/translate-sources.sh
    source "$SCRIPT_DIR/lib/translate-sources.sh"
    translate_sources_fetch "$BUILD_DIR/translate-src"

    local src="$PROJECT_DIR/native/cleona_translate"
    local build="$BUILD_DIR/cleona_translate"
    rm -rf "$build" && mkdir -p "$build"

    export CLEONA_TRANSLATE_IOS_SYSROOT="$SDK_PATH"
    export CLEONA_TRANSLATE_IOS_DEPLOYMENT_TARGET="$TRANSLATE_IOS_DEPLOYMENT_TARGET"
    env -u CFLAGS -u CXXFLAGS -u LDFLAGS -u CC -u CXX \
    cmake -GNinja -S "$src" -B "$build" \
        -DCMAKE_TOOLCHAIN_FILE="$src/cmake/ios.toolchain.cmake" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCLEONA_TRANSLATE_BERGAMOT_SRC="$TRANSLATE_BERGAMOT_SRC" \
        -DCLEONA_TRANSLATE_CLD2_SRC="$TRANSLATE_CLD2_SRC" \
        -DGIT_SUBMODULE=OFF -DUSE_DOXYGEN=OFF -DUSE_MKL=OFF -DUSE_STATIC_LIBS=ON \
        -DSSPLIT_USE_INTERNAL_PCRE2=ON -DCOMPILE_CPU=ON -DCOMPILE_CUDA=OFF \
        -DCOMPILE_LIBRARY_ONLY=ON \
        -DUSE_WASM_COMPATIBLE_SOURCE=OFF -DBUILD_ARCH=armv8-a \
        -DUSE_APPLE_ACCELERATE=OFF -DUSE_RUY_SGEMM=ON
    env -u CFLAGS -u CXXFLAGS -u LDFLAGS -u CC -u CXX \
    ninja -C "$build" -j"$NPROC" cleona_translate

    # Every archive the link of cleona_translate needs, once each: skip
    # CMake's own probe trees and the PCRE2 ExternalProject build tree (its
    # libpcre2-8.a is installed into $build/lib, which is taken instead), and
    # PCRE2's POSIX wrapper, which nothing uses.
    local archives=()
    local a
    while IFS= read -r a; do
        case "$a" in
            */CMakeFiles/*|*/pcre2/src/*|*/libpcre2-posix*.a) continue ;;
        esac
        archives+=("$a")
    done < <(find "$build" -name '*.a' -type f | sort)
    if [ ${#archives[@]} -eq 0 ]; then
        echo "  [!] no archives found under $build"
        exit 1
    fi
    echo "  merging ${#archives[@]} archives:"
    printf '    %s\n' "${archives[@]#"$build"/}"
    mkdir -p "$INSTALL_DIR/cleona_translate/lib" "$INSTALL_DIR/cleona_translate/include"
    xcrun libtool -static -o "$INSTALL_DIR/cleona_translate/lib/libcleona_translate.a" "${archives[@]}"
    cp "$src/cleona_translate.h" "$INSTALL_DIR/cleona_translate/include/"

    local sym
    for sym in _cleona_translate_abi _cleona_translate_model_load _cleona_translate_model_free \
               _cleona_translate_text _cleona_translate_detect_language _cleona_translate_string_free; do
        if ! nm -g "$INSTALL_DIR/cleona_translate/lib/libcleona_translate.a" 2>/dev/null | grep -q " T $sym\$"; then
            echo "  [!] libcleona_translate.a does not define $sym"
            exit 1
        fi
    done
    echo "  -> $INSTALL_DIR/cleona_translate/lib/libcleona_translate.a ($(du -h "$INSTALL_DIR/cleona_translate/lib/libcleona_translate.a" | cut -f1))"
    cd "$PROJECT_DIR"
}

# XCFramework of libcleona_translate. Through create_xcframework, not the
# merging helper: preflight Check 12 A reads each of its calls as "merged
# into libcleona_all.a", and this library is deliberately not merged yet
# (see build_bergamot).
create_translate_xcframework() {
    local device_lib="" sim_lib=""
    [ -f "$DEVICE_INSTALL/cleona_translate/lib/libcleona_translate.a" ] && device_lib="$DEVICE_INSTALL/cleona_translate/lib/libcleona_translate.a"
    [ -f "$SIM_INSTALL/cleona_translate/lib/libcleona_translate.a" ] && sim_lib="$SIM_INSTALL/cleona_translate/lib/libcleona_translate.a"
    create_xcframework libcleona_translate "$device_lib" "$sim_lib"
}

# XCFramework of the DYNAMIC smb2.framework (both slices when built).
create_smb2_xcframework() {
    local outdir="$XCFW_DIR/smb2.xcframework"
    local args=()
    [ -d "$DEVICE_INSTALL/smb2/smb2.framework" ] && args+=(-framework "$DEVICE_INSTALL/smb2/smb2.framework")
    [ -d "$SIM_INSTALL/smb2/smb2.framework" ] && args+=(-framework "$SIM_INSTALL/smb2/smb2.framework")
    if [ ${#args[@]} -eq 0 ]; then
        echo "  [!] smb2: no framework built — skipped"
        return 1
    fi
    rm -rf "$outdir"
    xcodebuild -create-xcframework "${args[@]}" -output "$outdir"
    echo "  ✓ $outdir"
}

# ── Build orchestrator ───────────────────────────────────────────────────────
PLATFORMS=()
[ "$BUILD_DEVICE" -eq 1 ] && PLATFORMS+=(iphoneos)
[ "$BUILD_SIM" -eq 1 ] && PLATFORMS+=(iphonesimulator)

ALL_LIBS=(sodium oqs zstd erasurecode opus whisper cleona_link cleona_webrtc cleona_voice cleona_video)
WANTED=("${TARGETS[@]}")
if [ "${WANTED[0]}" = "all" ]; then
    WANTED=("${ALL_LIBS[@]}")
fi

for platform in "${PLATFORMS[@]}"; do
    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║  Platform: $platform"
    echo "╚══════════════════════════════════════════════════════════════╝"
    for t in "${WANTED[@]}"; do
        case "$t" in
            sodium)        build_libsodium "$platform" ;;
            oqs)           build_liboqs "$platform" ;;
            zstd)          build_libzstd "$platform" ;;
            erasurecode)   build_liberasurecode "$platform" ;;
            opus)          build_libopus "$platform" ;;
            # The wrapper depends on whisper (needs its headers) and is
            # therefore built in the same target — that way
            # `build-ios-libs.sh whisper` also covers it.
            whisper)       build_whisper "$platform"; build_whisper_wrapper "$platform" ;;
            cleona_link)   build_cleona_link "$platform" ;;
            cleona_webrtc) build_cleona_webrtc "$platform" ;;
            cleona_voice)  build_cleona_voice "$platform" ;;
            cleona_video)  build_cleona_video "$platform" ;;
            smb2)          build_smb2 "$platform" ;;
            translate)     build_bergamot "$platform" ;;
            *) echo "Unknown target: $t"; exit 1 ;;
        esac
    done
done

# ── Create XCFrameworks ──────────────────────────────────────────────────────
echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║  Creating XCFrameworks"
echo "╚══════════════════════════════════════════════════════════════╝"

DEVICE_INSTALL="/tmp/ios-libs-build-device/install"
SIM_INSTALL="/tmp/ios-libs-build-simulator/install"

make_xcfw() {
    local name="$1"
    local subdir="$2"
    local libfile="$3"
    local headerdir="${4:-}"

    local device_lib="" sim_lib="" headers=""
    [ -f "$DEVICE_INSTALL/$subdir/lib/$libfile" ] && device_lib="$DEVICE_INSTALL/$subdir/lib/$libfile"
    [ -f "$SIM_INSTALL/$subdir/lib/$libfile" ] && sim_lib="$SIM_INSTALL/$subdir/lib/$libfile"
    [ -n "$headerdir" ] && [ -d "$DEVICE_INSTALL/$subdir/$headerdir" ] && headers="$DEVICE_INSTALL/$subdir/$headerdir"
    [ -n "$headerdir" ] && [ -z "$headers" ] && [ -d "$SIM_INSTALL/$subdir/$headerdir" ] && headers="$SIM_INSTALL/$subdir/$headerdir"

    if [ -n "$device_lib" ] || [ -n "$sim_lib" ]; then
        create_xcframework "$name" "$device_lib" "$sim_lib" "$headers"
    else
        echo "  [!] $name: no .a files found — skipped"
    fi
}

for t in "${WANTED[@]}"; do
    case "$t" in
        sodium)        make_xcfw libsodium sodium libsodium.a include ;;
        oqs)           make_xcfw liboqs oqs liboqs.a include ;;
        zstd)          make_xcfw libzstd zstd libzstd.a include ;;
        erasurecode)   make_xcfw liberasurecode ec liberasurecode.a include ;;
        opus)          make_xcfw libopus opus libopus.a include ;;
        whisper)
            make_xcfw libwhisper whisper libwhisper.a include
            for ggml_lib in libggml.a libggml-base.a libggml-cpu.a; do
                local_name="${ggml_lib%.a}"
                [ -f "$DEVICE_INSTALL/whisper/lib/$ggml_lib" ] || [ -f "$SIM_INSTALL/whisper/lib/$ggml_lib" ] && \
                    make_xcfw "$local_name" whisper "$ggml_lib" ""
            done
            ;;
        cleona_link)   make_xcfw libcleona_link cleona_link libcleona_link.a ;;
        cleona_webrtc) make_xcfw libcleona_webrtc cleona_webrtc libcleona_webrtc.a ;;
        cleona_voice)  make_xcfw CleonaVoice cleona_voice libcleona_voice.a include ;;
        cleona_video)  make_xcfw CleonaVideo cleona_video libcleona_video.a include ;;
        # Dynamic framework, its own XCFramework, NOT on the merge list below.
        smb2)          create_smb2_xcframework ;;
        # Static, but not merged yet — see build_bergamot.
        translate)     create_translate_xcframework ;;
    esac
done

# ── Merge all .a into libcleona_all.a ───────────────────────────────────────
# iOS requires static linking (no dlopen). dart:ffi uses DynamicLibrary.process()
# which needs symbols in the Runner binary. The linker dead-strips unreferenced
# C symbols unless we use -force_load. Merging into one archive avoids:
#   - liberasurecode internal cross-object-file deps under selective loading
#   - 10 separate -force_load flags
#   - path resolution headaches with per-lib XCFramework directories
# The merged archive is placed in ios/CleonaNative/ where the Podfile can
# reference it with a stable, known path.
echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║  Merging all .a into libcleona_all.a"
echo "╚══════════════════════════════════════════════════════════════╝"

CLEONA_NATIVE_DIR="$PROJECT_DIR/ios/CleonaNative"
mkdir -p "$CLEONA_NATIVE_DIR"

for platform_tag in device simulator; do
    INSTALL="$( [ "$platform_tag" = "device" ] && echo "$DEVICE_INSTALL" || echo "$SIM_INSTALL" )"
    [ -d "$INSTALL" ] || continue

    # Collect all .a files from all lib install dirs.
    #
    # ggml is split across libggml.a / libggml-base.a / libggml-cpu.a and how
    # the objects are distributed across those three archives is a whisper.cpp
    # implementation detail that CHANGES BETWEEN VERSIONS. Up to whisper 1.7.1
    # libggml.a was an umbrella that already contained the other two, so this
    # loop skipped them by name. b042cd09 pinned whisper 1.8.4, where the three
    # archives are disjoint — the hardcoded skip then dropped every symbol that
    # only lives in libggml-base.a / libggml-cpu.a and the Runner link died with
    # "Undefined symbol: _ggml_reshape_2d" and ~200 siblings (S279, run
    # 30209700530). The macOS job ships all three as separate dylibs, which is
    # what proved they are disjoint under 1.8.4.
    #
    # So: do not encode the layout, MEASURE it. Include an archive unless its
    # global symbols are already fully covered by an archive we accepted
    # earlier. That is correct for both the umbrella layout and the disjoint
    # layout, and it stays correct across the next whisper bump.
    # Order matters: an umbrella archive must be considered BEFORE its parts,
    # otherwise the parts get accepted first and the umbrella still adds unique
    # symbols on top, so all three land in the merge and we are back to
    # duplicate symbols. Processing by descending symbol count makes the
    # umbrella win in the 1.7.1 layout, and is a no-op in the 1.8.4 layout where
    # the three archives are disjoint and all three are needed.
    _symdir="$(mktemp -d)"
    _index="$_symdir/index"
    : > "$_index"

    for subdir in sodium/lib oqs/lib zstd/lib ec/lib opus/lib whisper/lib cleona_link/lib cleona_webrtc/lib cleona_voice/lib cleona_video/lib; do
        for a in "$INSTALL/$subdir"/*.a; do
            [ -f "$a" ] || continue
            _slug="$(echo "$a" | tr -c 'A-Za-z0-9' '_')"
            # Defined global symbols. Uppercase type letters are definitions;
            # 'U' entries are undefined references and must not count as
            # "provided by this archive".
            nm -g "$a" 2>/dev/null \
              | awk '$2 ~ /^[A-TV-Z]$/ { print $3 }' \
              | sort -u > "$_symdir/$_slug"
            printf '%s\t%s\t%s\n' \
              "$(wc -l < "$_symdir/$_slug" | tr -d ' ')" "$a" "$_symdir/$_slug" >> "$_index"
        done
    done

    ALL_ARCHIVES=()
    _accepted="$_symdir/.accepted"
    : > "$_accepted"
    # Descending symbol count, path as tie-breaker for reproducibility.
    while IFS=$'\t' read -r _count _path _syms; do
        [ -n "$_path" ] || continue
        if [ "$_count" -eq 0 ]; then
            echo "  skip $(basename "$_path") (no global symbols)"
            continue
        fi
        if [ -s "$_accepted" ] && [ -z "$(comm -23 "$_syms" "$_accepted" | head -1)" ]; then
            echo "  skip $(basename "$_path") ($_count symbols already covered)"
            continue
        fi
        ALL_ARCHIVES+=("$_path")
        sort -u -o "$_accepted" "$_accepted" "$_syms"
    done < <(sort -t"$(printf '\t')" -k1,1nr -k2,2 "$_index")

    rm -rf "$_symdir"

    if [ ${#ALL_ARCHIVES[@]} -eq 0 ]; then
        echo "  [!] No .a files for $platform_tag — skipping merge"
        continue
    fi

    MERGED="$INSTALL/libcleona_all.a"
    echo "  Merging ${#ALL_ARCHIVES[@]} archives for $platform_tag..."
    # Apple libtool -static merges multiple .a into one, resolving internal refs
    xcrun libtool -static -o "$MERGED" "${ALL_ARCHIVES[@]}"
    echo "  -> $MERGED ($(du -h "$MERGED" | cut -f1))"
done

# Create XCFramework for the merged archive
MERGED_XCFW="$XCFW_DIR/libcleona_all.xcframework"
rm -rf "$MERGED_XCFW"
MERGE_ARGS=()
[ -f "$DEVICE_INSTALL/libcleona_all.a" ] && MERGE_ARGS+=(-library "$DEVICE_INSTALL/libcleona_all.a")
[ -f "$SIM_INSTALL/libcleona_all.a" ] && MERGE_ARGS+=(-library "$SIM_INSTALL/libcleona_all.a")
if [ ${#MERGE_ARGS[@]} -gt 0 ]; then
    xcodebuild -create-xcframework "${MERGE_ARGS[@]}" -output "$MERGED_XCFW"
    echo "  -> $MERGED_XCFW"
fi

# Also copy the merged .a directly into ios/CleonaNative/ for the Podfile.
# The Podfile post_install references this path for -force_load.
# We copy the device slice (arm64-iphoneos) which is what ships in the IPA.
# For simulator builds, the xcframework approach handles slice selection.
if [ -f "$DEVICE_INSTALL/libcleona_all.a" ]; then
    cp "$DEVICE_INSTALL/libcleona_all.a" "$CLEONA_NATIVE_DIR/libcleona_all_device.a"
    echo "  -> $CLEONA_NATIVE_DIR/libcleona_all_device.a"
fi
if [ -f "$SIM_INSTALL/libcleona_all.a" ]; then
    cp "$SIM_INSTALL/libcleona_all.a" "$CLEONA_NATIVE_DIR/libcleona_all_simulator.a"
    echo "  -> $CLEONA_NATIVE_DIR/libcleona_all_simulator.a"
fi

# ── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║  Done"
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""
echo "XCFrameworks in: $XCFW_DIR/"
ls -1 "$XCFW_DIR/" 2>/dev/null | sed 's/^/  /'
echo ""
echo "Merged archives in: $CLEONA_NATIVE_DIR/"
ls -lh "$CLEONA_NATIVE_DIR"/libcleona_all_*.a 2>/dev/null | awk '{print "  " $NF " (" $5 ")"}'
echo ""
echo "Next: run 'cd ios && pod install' to set up the Xcode project."
echo "The Podfile post_install hook injects -force_load automatically."
