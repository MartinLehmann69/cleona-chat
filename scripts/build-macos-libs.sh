#!/bin/bash
###############################################################################
# build-macos-libs.sh — Build native libraries for macOS
#
# Builds libsodium, liboqs, libzstd, liberasurecode, libopus, whisper.cpp
# and the cleona_* shims (link, voice, video, mactray) as dylibs for macOS
# (arm64, x86_64 or universal via lipo).
#
# Run this on a macOS host (it cannot cross-compile from Linux — Apple's SDK
# and codesign are required). The resulting dylibs are dropped into
#   build/macos-libs/<arch>/
# and can then be copied into Cleona.app/Contents/Frameworks/ by the
# deploy step.
#
# Prerequisites (Homebrew):
#   brew install cmake autoconf automake libtool pkg-config git
#
# Usage:
#   ./scripts/build-macos-libs.sh                      # arm64 (Apple Silicon)
#   ./scripts/build-macos-libs.sh --arch x86_64        # Intel
#   ./scripts/build-macos-libs.sh --arch universal     # both + lipo merge
#   ./scripts/build-macos-libs.sh sodium               # only libsodium, arm64
#   ./scripts/build-macos-libs.sh --arch arm64 whisper # only whisper, arm64
#   ./scripts/build-macos-libs.sh --use-homebrew       # symlink Homebrew-built
#                                                      #   libs instead of from
#                                                      #   source (dev shortcut)
###############################################################################
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "ERROR: This script must run on macOS."
    echo "       For cross-compile alternatives see docs/CROSS_MACOS.md (TBD)."
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ── Flag parsing ─────────────────────────────────────────────────────────────
ARCH="arm64"
USE_HOMEBREW=0
while [[ "${1:-}" == --* ]]; do
    case "$1" in
        --arch) ARCH="$2"; shift 2 ;;
        --use-homebrew) USE_HOMEBREW=1; shift ;;
        *) echo "Unknown flag: $1"; exit 1 ;;
    esac
done

TARGETS=("${@:-all}")

MACOS_DEPLOYMENT_TARGET="${MACOS_DEPLOYMENT_TARGET:-11.0}"
export MACOSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET"

# Versions pinned — match Android script where possible so both platforms
# agree on ABI-relevant flags.
LIBSODIUM_VERSION="1.0.20"
LIBOQS_VERSION="0.15.0"
LIBZSTD_VERSION="1.5.6"
LIBERASURECODE_VERSION="1.6.2"
LIBOPUS_VERSION="1.5.2"
WHISPER_VERSION="v1.8.4"  # must match jniLibs/XCFrameworks — see build-android-libs.sh

# ── Architecture setup ───────────────────────────────────────────────────────
setup_arch() {
    local arch="$1"
    case "$arch" in
        arm64)
            export CMAKE_OSX_ARCHITECTURES="arm64"
            CONFIGURE_HOST="aarch64-apple-darwin"
            ;;
        x86_64)
            export CMAKE_OSX_ARCHITECTURES="x86_64"
            CONFIGURE_HOST="x86_64-apple-darwin"
            ;;
        *) echo "Unknown arch: $arch (arm64 or x86_64)"; exit 1 ;;
    esac
    CFLAGS_BASE="-arch $arch -mmacosx-version-min=$MACOS_DEPLOYMENT_TARGET -O2"
    export CFLAGS="$CFLAGS_BASE"
    export CXXFLAGS="$CFLAGS_BASE"
    export LDFLAGS="-arch $arch -mmacosx-version-min=$MACOS_DEPLOYMENT_TARGET"
    OUT_DIR="$PROJECT_DIR/build/macos-libs/$arch"
    BUILD_DIR="/tmp/macos-libs-build-$arch"
    mkdir -p "$OUT_DIR" "$BUILD_DIR"
    export CONFIGURE_HOST OUT_DIR BUILD_DIR
    echo ">>> Target: $arch → $OUT_DIR"
}

# ── Install-name rewrite so dylibs load from @rpath/Frameworks ───────────────
# macOS apps look up dylibs via the LC_LOAD_DYLIB install name recorded in
# the binary. We rewrite that to @rpath/<name>.dylib so the Cleona.app
# bundle can find them in Contents/Frameworks regardless of where the
# build was staged.
rewrite_install_name() {
    local dylib="$1"
    local name; name="$(basename "$dylib")"
    install_name_tool -id "@rpath/$name" "$dylib"
    # Fix transitive deps (e.g. libwhisper -> libggml)
    otool -L "$dylib" | awk 'NR>1 {print $1}' | while read -r dep; do
        case "$dep" in
            /opt/homebrew/*|/usr/local/*)
                local depname; depname="$(basename "$dep")"
                install_name_tool -change "$dep" "@rpath/$depname" "$dylib" || true
                ;;
        esac
    done
    codesign --force --sign - "$dylib"
}

# ── Individual build steps ───────────────────────────────────────────────────
build_libsodium() {
    echo "── libsodium ────────────────────────────────────────────────"
    local src="$BUILD_DIR/libsodium"
    if [ ! -d "$src" ]; then
        curl -fsSL "https://download.libsodium.org/libsodium/releases/libsodium-$LIBSODIUM_VERSION.tar.gz" \
            | tar xz -C "$BUILD_DIR"
        mv "$BUILD_DIR/libsodium-$LIBSODIUM_VERSION" "$src"
    fi
    cd "$src"
    ./configure --host="$CONFIGURE_HOST" \
        --prefix="$BUILD_DIR/install-sodium" \
        --disable-static --enable-shared \
        --disable-dependency-tracking
    make -j"$(sysctl -n hw.ncpu)"
    make install
    cp "$(find "$BUILD_DIR/install-sodium/lib" -name 'libsodium.*.dylib' -not -type l | head -1)" "$OUT_DIR/libsodium.dylib"
    rewrite_install_name "$OUT_DIR/libsodium.dylib"
    cd "$PROJECT_DIR"
}

build_liboqs() {
    echo "── liboqs ───────────────────────────────────────────────────"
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
    rm -rf build && mkdir build && cd build
    cmake -GNinja \
        -DCMAKE_INSTALL_PREFIX="$BUILD_DIR/install-oqs" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_ARCHITECTURES="$CMAKE_OSX_ARCHITECTURES" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET" \
        -DBUILD_SHARED_LIBS=ON \
        -DOQS_USE_OPENSSL=OFF \
        -DOQS_MINIMAL_BUILD="KEM_ml_kem_768;SIG_ml_dsa_65" \
        -DOQS_DIST_BUILD=ON \
        ..
    ninja install
    cp "$(find "$BUILD_DIR/install-oqs/lib" -name 'liboqs.*.dylib' -not -type l | head -1)" "$OUT_DIR/liboqs.dylib"
    rewrite_install_name "$OUT_DIR/liboqs.dylib"
    cd "$PROJECT_DIR"
}

build_libzstd() {
    echo "── libzstd ──────────────────────────────────────────────────"
    local src="$BUILD_DIR/zstd"
    if [ ! -d "$src" ]; then
        git clone --depth 1 --branch "v$LIBZSTD_VERSION" \
            https://github.com/facebook/zstd.git "$src"
    fi
    cd "$src/build/cmake"
    rm -rf build && mkdir build && cd build
    cmake -GNinja \
        -DCMAKE_INSTALL_PREFIX="$BUILD_DIR/install-zstd" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_ARCHITECTURES="$CMAKE_OSX_ARCHITECTURES" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET" \
        -DZSTD_BUILD_STATIC=OFF \
        -DZSTD_BUILD_SHARED=ON \
        -DZSTD_BUILD_PROGRAMS=OFF \
        -DZSTD_BUILD_TESTS=OFF \
        ..
    ninja install
    cp "$(find "$BUILD_DIR/install-zstd/lib" -name 'libzstd.*.dylib' -not -type l | head -1)" "$OUT_DIR/libzstd.dylib"
    rewrite_install_name "$OUT_DIR/libzstd.dylib"
    cd "$PROJECT_DIR"
}

build_liberasurecode() {
    echo "── liberasurecode ───────────────────────────────────────────"
    local src="$BUILD_DIR/liberasurecode"
    if [ ! -d "$src" ]; then
        git clone --depth 1 --branch "$LIBERASURECODE_VERSION" \
            https://opendev.org/openstack/liberasurecode.git "$src"
    fi
    cd "$src"
    ./autogen.sh
    CFLAGS="$CFLAGS -Wno-strict-prototypes -Wno-error" \
    ./configure --host="$CONFIGURE_HOST" \
        --prefix="$BUILD_DIR/install-ec" \
        --disable-static --enable-shared
    make -j"$(sysctl -n hw.ncpu)"
    make install
    cp "$(find "$BUILD_DIR/install-ec/lib" -name 'liberasurecode.*.dylib' -not -type l | head -1)" "$OUT_DIR/liberasurecode.dylib"
    rewrite_install_name "$OUT_DIR/liberasurecode.dylib"
    cd "$PROJECT_DIR"
}

build_libopus() {
    echo "── libopus ──────────────────────────────────────────────────"
    local src="$BUILD_DIR/opus"
    if [ ! -d "$src" ]; then
        git clone --depth 1 --branch "v$LIBOPUS_VERSION" \
            https://github.com/xiph/opus.git "$src"
    fi
    cd "$src"
    ./autogen.sh
    ./configure --host="$CONFIGURE_HOST" \
        --prefix="$BUILD_DIR/install-opus" \
        --disable-static --enable-shared \
        --disable-doc --disable-extra-programs
    make -j"$(sysctl -n hw.ncpu)"
    make install
    cp "$(find "$BUILD_DIR/install-opus/lib" -name 'libopus.*.dylib' -not -type l | head -1)" "$OUT_DIR/libopus.dylib"
    rewrite_install_name "$OUT_DIR/libopus.dylib"
    cd "$PROJECT_DIR"
}

build_whisper() {
    echo "── whisper.cpp (+ libggml) ──────────────────────────────────"
    local src="$BUILD_DIR/whisper.cpp"
    if [ ! -d "$src" ]; then
        git clone --depth 1 --branch "$WHISPER_VERSION" \
            https://github.com/ggerganov/whisper.cpp.git "$src"
    fi
    cd "$src"
    rm -rf build && mkdir build && cd build
    # Metal acceleration is macOS-native and fast; enable it on arm64.
    local metal_flag="-DGGML_METAL=ON"
    if [ "$CMAKE_OSX_ARCHITECTURES" = "x86_64" ]; then
        metal_flag="-DGGML_METAL=OFF"
    fi
    cmake -GNinja \
        -DCMAKE_INSTALL_PREFIX="$BUILD_DIR/install-whisper" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_ARCHITECTURES="$CMAKE_OSX_ARCHITECTURES" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET" \
        -DBUILD_SHARED_LIBS=ON \
        -DWHISPER_BUILD_EXAMPLES=OFF \
        -DWHISPER_BUILD_TESTS=OFF \
        -DGGML_NATIVE=OFF \
        $metal_flag \
        ..
    ninja install
    for lib in libwhisper libggml libggml-base libggml-cpu; do
        if ls "$BUILD_DIR/install-whisper/lib/$lib."*.dylib 2>/dev/null; then
            local real; real="$(find "$BUILD_DIR/install-whisper/lib" -name "${lib}.*.dylib" -not -type l | head -1)"
            [ -n "$real" ] && cp "$real" "$OUT_DIR/$lib.dylib"
            rewrite_install_name "$OUT_DIR/$lib.dylib"
        fi
    done
    cd "$PROJECT_DIR"
}

build_cleona_link() {
    echo "── libcleona_link (Elligator2, V4 §4d) ──────────────────────"
    local src="$PROJECT_DIR/native/cleona_link"
    local build="$BUILD_DIR/cleona_link"
    rm -rf "$build" && mkdir -p "$build"
    # No CMAKE_PREFIX_PATH: Monocypher 4.0.3 is vendored
    # (native/cleona_link/vendor/, migration plan §4d.5), no external
    # dependency. CLEONA_LINK_BUILD_SMOKE=OFF keeps the step-0 smoke
    # executables and the deliberately broken saboteur library (exports
    # the same three symbols) out of the production build tree — standalone build
    # see native/cleona_link/CMakeLists.txt header.
    cmake -GNinja -S "$src" -B "$build" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_ARCHITECTURES="$CMAKE_OSX_ARCHITECTURES" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET" \
        -DCLEONA_LINK_BUILD_SMOKE=OFF
    ninja -C "$build"
    # Name WITH lib prefix like cleona_video (only cleona_voice
    # deviates — see the comment in build_cleona_video below).
    cp "$build/libcleona_link.dylib" "$OUT_DIR/libcleona_link.dylib"
    rewrite_install_name "$OUT_DIR/libcleona_link.dylib"
}

build_cleona_webrtc() {
    echo "── libcleona_webrtc (WebRTC door, D-176 (2)) ──────────────────"
    local src="$PROJECT_DIR/native/cleona_webrtc"
    local build="$BUILD_DIR/cleona_webrtc"
    rm -rf "$build" && mkdir -p "$build"
    # macOS is door and caller (S461 E-20 "g-8 b": libwebrtc; S462 stage 3).
    # arm64: native/cleona_webrtc/CMakeLists.txt loads the pinned libwebrtc
    # m160.8195.0.1 for macOS through scripts/fetch-libwebrtc.sh macos-arm64
    # (SHA-256 checked, cache outside git, CLEONA_WEBRTC_CACHE) and links it
    # statically into the dylib, which exports only cleona_webrtc_*. Every
    # member of that archive is built for macOS 14.0 (measured S462), so this
    # one library is built for 14.0, not for $MACOS_DEPLOYMENT_TARGET.
    # x86_64: the release has no macOS x86_64 archive — the skeleton
    # (cleona_webrtc_stack() == 0: an Intel Mac has no WebRTC door and knocks
    # at none); --arch universal merges the arm64 stack with that skeleton.
    local min="$MACOS_DEPLOYMENT_TARGET"
    if [ "$CMAKE_OSX_ARCHITECTURES" = "arm64" ]; then
        min="14.0"
    fi
    cmake -GNinja -S "$src" -B "$build" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_ARCHITECTURES="$CMAKE_OSX_ARCHITECTURES" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$min"
    ninja -C "$build"
    verify_cleona_webrtc "$build/libcleona_webrtc.dylib"
    cp "$build/libcleona_webrtc.dylib" "$OUT_DIR/libcleona_webrtc.dylib"
    rewrite_install_name "$OUT_DIR/libcleona_webrtc.dylib"
}

# Fail closed on the dylib before it is installed:
#   - it exports exactly the eight cleona_webrtc_* of the ABI
#     (native/cleona_webrtc/include/cleona_webrtc.h), nothing of webrtc::,
#     BoringSSL or Chromium's libc++;
#   - it loads only system libraries (/usr/lib, /System) — libwebrtc is
#     inside, nothing to ship next to it;
#   - loaded and called on this host (a small C program, dlopen + dlsym),
#     cleona_webrtc_stack() answers 1 for arm64 and 0 for the x86_64
#     skeleton. The call only runs when the host can execute the slice.
verify_cleona_webrtc() {
    local dylib="$1"
    local want got
    want="$(printf '%s\n' _cleona_webrtc_abi _cleona_webrtc_certificate_make \
        _cleona_webrtc_free _cleona_webrtc_session_close _cleona_webrtc_session_input \
        _cleona_webrtc_session_open _cleona_webrtc_session_send _cleona_webrtc_stack | sort)"
    got="$(nm -gU "$dylib" 2>/dev/null | awk 'NF >= 3 { print $3 }' | sort -u || true)"
    if [ "$got" != "$want" ]; then
        echo "  [!] $dylib: exports differ from the eight cleona_webrtc_* of the ABI:"
        diff <(echo "$want") <(echo "$got") | sed 's/^/      /' || true
        exit 1
    fi
    local foreign
    foreign="$(otool -L "$dylib" | awk 'NR > 2 { print $1 }' \
        | grep -vE '^(/usr/lib/|/System/Library/)' || true)"
    if [ -n "$foreign" ]; then
        echo "  [!] $dylib: loads non-system libraries:"
        echo "$foreign" | sed 's/^/      /'
        exit 1
    fi
    local expect=0
    [ "$CMAKE_OSX_ARCHITECTURES" = "arm64" ] && expect=1
    if [ "$(uname -m)" = "$CMAKE_OSX_ARCHITECTURES" ]; then
        local probe="$BUILD_DIR/cleona_webrtc/stack_probe"
        cat > "$probe.c" <<'PROBE'
#include <dlfcn.h>
#include <stdio.h>
int main(int argc, char **argv) {
  void *h = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
  if (!h) { printf("WEBRTC_PROBE load=failed %s\n", dlerror()); return 2; }
  int (*abi)(void) = (int (*)(void))dlsym(h, "cleona_webrtc_abi");
  int (*stack)(void) = (int (*)(void))dlsym(h, "cleona_webrtc_stack");
  if (!abi || !stack) { printf("WEBRTC_PROBE symbols=missing\n"); return 3; }
  printf("WEBRTC_PROBE abi=%d stack=%d\n", abi(), stack());
  return 0;
}
PROBE
        cc -arch "$CMAKE_OSX_ARCHITECTURES" -o "$probe" "$probe.c"
        local line
        line="$("$probe" "$dylib")" || { echo "  [!] $line"; exit 1; }
        echo "  $line"
        if [ "$line" != "WEBRTC_PROBE abi=1 stack=$expect" ]; then
            echo "  [!] $dylib: expected abi=1 stack=$expect for $CMAKE_OSX_ARCHITECTURES"
            exit 1
        fi
    else
        echo "  (stack probe skipped: host $(uname -m) does not run $CMAKE_OSX_ARCHITECTURES)"
    fi
    echo "  ✓ libcleona_webrtc.dylib ($CMAKE_OSX_ARCHITECTURES): 8 exports, system libraries only, stack=$expect"
}

# libcleona_translate — Bergamot + CLD2 (native/cleona_translate/, v4_2
# §21.7a, D-64). NOT in all_targets: never built on macOS yet; the iOS proof
# (.github/workflows/translate-probe.yml) comes first. Engine variant as on
# the other platforms: arm64 = ruy with Accelerate off (Marian's Accelerate
# path is hardwired to the CommandLineTools SDK, marian-fork/CMakeLists.txt:652),
# x86_64 = wasm-compatible source set (intgemm + onnx sgemm).
build_cleona_translate() {
    echo "── libcleona_translate (Bergamot + CLD2) ─────────────────────"
    # shellcheck source=scripts/lib/translate-sources.sh
    source "$SCRIPT_DIR/lib/translate-sources.sh"
    translate_sources_fetch "$BUILD_DIR/translate-src"
    local src="$PROJECT_DIR/native/cleona_translate"
    local build="$BUILD_DIR/cleona_translate"
    rm -rf "$build" && mkdir -p "$build"
    local engine_flags
    case "$CMAKE_OSX_ARCHITECTURES" in
        arm64)  engine_flags=(-DUSE_WASM_COMPATIBLE_SOURCE=OFF -DBUILD_ARCH=armv8-a
                              -DUSE_APPLE_ACCELERATE=OFF -DUSE_RUY_SGEMM=ON) ;;
        x86_64) engine_flags=(-DUSE_WASM_COMPATIBLE_SOURCE=ON -DBUILD_ARCH=x86-64-v2
                              -DUSE_APPLE_ACCELERATE=OFF) ;;
        *) echo "ERROR: no Bergamot engine variant for $CMAKE_OSX_ARCHITECTURES"; exit 1 ;;
    esac
    cmake -GNinja -S "$src" -B "$build" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_ARCHITECTURES="$CMAKE_OSX_ARCHITECTURES" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET" \
        -DCLEONA_TRANSLATE_BERGAMOT_SRC="$TRANSLATE_BERGAMOT_SRC" \
        -DCLEONA_TRANSLATE_CLD2_SRC="$TRANSLATE_CLD2_SRC" \
        -DGIT_SUBMODULE=OFF -DUSE_DOXYGEN=OFF -DUSE_MKL=OFF -DUSE_STATIC_LIBS=ON \
        -DSSPLIT_USE_INTERNAL_PCRE2=ON -DCOMPILE_CPU=ON -DCOMPILE_CUDA=OFF \
        -DCOMPILE_LIBRARY_ONLY=ON \
        "${engine_flags[@]}"
    ninja -C "$build" cleona_translate
    cp "$build/libcleona_translate.dylib" "$OUT_DIR/libcleona_translate.dylib"
    rewrite_install_name "$OUT_DIR/libcleona_translate.dylib"
}

build_cleona_voice() {
    echo "── libcleona_voice (VoiceProcessingIO) ──────────────────────"
    local src="$PROJECT_DIR/native/cleona_voice"
    local build="$BUILD_DIR/cleona_voice"
    rm -rf "$build" && mkdir -p "$build"
    cmake -GNinja -S "$src" -B "$build" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_ARCHITECTURES="$CMAKE_OSX_ARCHITECTURES" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET" \
        -DCLEONA_VOICE_BUILD_MOCK=OFF \
        -DCLEONA_VOICE_BUILD_SMOKE=OFF \
        -DCLEONA_VOICE_APPLE_BUILD_CONFORMANCE=OFF
    ninja -C "$build"
    cp "$build/apple/libcleona_voice.dylib" "$OUT_DIR/cleona_voice.dylib"
    rewrite_install_name "$OUT_DIR/cleona_voice.dylib"
}

build_cleona_video() {
    echo "── libcleona_video (AVFoundation + VideoToolbox) ─────────────"
    local src="$PROJECT_DIR/native/cleona_video"
    local build="$BUILD_DIR/cleona_video"
    rm -rf "$build" && mkdir -p "$build"
    # BUILD_PLATFORM stays on -- exactly this backend is the target. The
    # platform loop in native/cleona_video/CMakeLists.txt descends only into
    # apple/ on an Apple host; linux/, android/ and windows/ all have
    # a host guard at the start of the file.
    cmake -GNinja -S "$src" -B "$build" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_ARCHITECTURES="$CMAKE_OSX_ARCHITECTURES" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET" \
        -DCLEONA_VIDEO_BUILD_MOCK=OFF \
        -DCLEONA_VIDEO_BUILD_SMOKE=OFF
    ninja -C "$build"
    # Name WITH lib prefix, unlike cleona_voice above: video_pipeline.dart
    # :691-693 looks for "libcleona_video.dylib", voice_session.dart:345/:392 looks for
    # "cleona_voice.dylib". The two bindings disagree; what counts is
    # in each case what is actually opened at runtime.
    cp "$build/apple/libcleona_video.dylib" "$OUT_DIR/libcleona_video.dylib"
    rewrite_install_name "$OUT_DIR/libcleona_video.dylib"
}

# libcleona_mactray — the daemon's menu bar icon (NSStatusBar, v4_2 §22.6,
# §22.9; macos/cleona_mactray/). Opened by lib/core/tray/mac_status_bar.dart
# as "libcleona_mactray.dylib" from Contents/Frameworks.
build_cleona_mactray() {
    echo "── libcleona_mactray (NSStatusBar menu bar icon) ────────────"
    local src="$PROJECT_DIR/macos/cleona_mactray"
    local build="$BUILD_DIR/cleona_mactray"
    rm -rf "$build" && mkdir -p "$build"
    cmake -GNinja -S "$src" -B "$build" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_ARCHITECTURES="$CMAKE_OSX_ARCHITECTURES" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET"
    ninja -C "$build"
    cp "$build/libcleona_mactray.dylib" "$OUT_DIR/libcleona_mactray.dylib"
    rewrite_install_name "$OUT_DIR/libcleona_mactray.dylib"
}

# ── Homebrew shortcut ────────────────────────────────────────────────────────
use_homebrew_libs() {
    echo ">>> Using Homebrew-installed libs (symlinks into $OUT_DIR)"
    local mapping=(
        "libsodium:libsodium.dylib"
        "libzstd:libzstd.dylib"
        "libopus:libopus.dylib"
    )
    for m in "${mapping[@]}"; do
        local pkg="${m%%:*}"; local lib="${m##*:}"
        local prefix; prefix="$(brew --prefix "$pkg" 2>/dev/null || true)"
        if [ -n "$prefix" ] && [ -f "$prefix/lib/$lib" ]; then
            cp "$prefix/lib/$lib" "$OUT_DIR/$lib"
            rewrite_install_name "$OUT_DIR/$lib"
            echo "  ✓ $lib"
        else
            echo "  ✗ $pkg missing — brew install $pkg"
        fi
    done
    echo ">>> Homebrew path does not cover liboqs/liberasurecode/whisper —"
    echo "    run without --use-homebrew for a full build."
}

# ── Universal binary merge ───────────────────────────────────────────────────
merge_universal() {
    echo ">>> Merging arm64 + x86_64 → universal"
    local uni="$PROJECT_DIR/build/macos-libs/universal"
    mkdir -p "$uni"
    local a64="$PROJECT_DIR/build/macos-libs/arm64"
    local x64="$PROJECT_DIR/build/macos-libs/x86_64"
    for f in "$a64"/*.dylib; do
        local name; name="$(basename "$f")"
        if [ -f "$x64/$name" ]; then
            lipo -create "$a64/$name" "$x64/$name" -output "$uni/$name"
            codesign --force --sign - "$uni/$name"
            echo "  ✓ $name (universal)"
        else
            cp "$f" "$uni/$name"
            echo "  ~ $name (arm64 only)"
        fi
    done
}

# ── Verify ───────────────────────────────────────────────────────────────────
verify() {
    echo ">>> Verifying $OUT_DIR"
    for f in "$OUT_DIR"/*.dylib; do
        [ -f "$f" ] || continue
        local arch; arch="$(lipo -archs "$f" 2>/dev/null || echo '?')"
        local name; name="$(basename "$f")"
        echo "  ✓ $name ($arch)"
    done
}

# ── Dispatch ─────────────────────────────────────────────────────────────────
run_builds() {
    local wanted=("${TARGETS[@]}")
    local all_targets=(sodium oqs zstd erasurecode opus whisper cleona_link cleona_webrtc cleona_voice cleona_video cleona_mactray)
    if [ "${wanted[0]}" = "all" ]; then
        wanted=("${all_targets[@]}")
    fi
    if [ "$USE_HOMEBREW" -eq 1 ]; then
        use_homebrew_libs
        return
    fi
    for t in "${wanted[@]}"; do
        case "$t" in
            sodium) build_libsodium ;;
            oqs) build_liboqs ;;
            zstd) build_libzstd ;;
            erasurecode) build_liberasurecode ;;
            opus) build_libopus ;;
            whisper) build_whisper ;;
            cleona_link) build_cleona_link ;;
            cleona_webrtc) build_cleona_webrtc ;;
            cleona_voice) build_cleona_voice ;;
            cleona_video) build_cleona_video ;;
            cleona_translate) build_cleona_translate ;;
            cleona_mactray) build_cleona_mactray ;;
            *) echo "Unknown target: $t"; exit 1 ;;
        esac
    done
    verify
}

if [ "$ARCH" = "universal" ]; then
    setup_arch arm64; run_builds
    setup_arch x86_64; run_builds
    merge_universal
else
    setup_arch "$ARCH"
    run_builds
fi

echo ""
echo "✓ Done. Dylibs: $PROJECT_DIR/build/macos-libs/$ARCH/"
echo ""
echo "Next step: deploy into Cleona.app"
echo "  ./scripts/deploy-macos-app.sh --arch $ARCH"
