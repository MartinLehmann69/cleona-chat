#!/bin/bash
###############################################################################
# build-android-libs.sh — Cross-compile native libs for Android
#
# Builds libsodium, liboqs, libzstd, libopus, whisper.cpp (incl. libggml) as well as
# the libcleona_voice/libcleona_video Android backends (V1.2/V1.14) and the
# libcleona_link Elligator2 shim (V4, migration plan §4d) with
# 16KB page alignment (Android 15+).
# Result lands in android/app/src/main/jniLibs/<ABI>/
#
# Prerequisites: Android NDK (28.x), git, cmake, ninja-build, autoconf,
#                automake, libtool
#
# Usage:
#   ./scripts/build-android-libs.sh                        # arm64-v8a (default)
#   ./scripts/build-android-libs.sh --arch x86_64          # x86_64 (emulator)
#   ./scripts/build-android-libs.sh --arch all             # Both architectures
#   ./scripts/build-android-libs.sh --arch x86_64 sodium   # Only libsodium x86_64
#   ./scripts/build-android-libs.sh whisper                # Only whisper.cpp arm64
#   ./scripts/build-android-libs.sh --arch all whisper-wrapper  # Only the bridge to whisper_full,
#                                                          #   both ABIs (libwhisper.so untouched)
#   ./scripts/build-android-libs.sh voice                  # Only libcleona_voice arm64
#   ./scripts/build-android-libs.sh link                   # Only libcleona_link arm64
#   ./scripts/build-android-libs.sh webrtc                 # Only libcleona_webrtc arm64
#   ./scripts/build-android-libs.sh --arch all smb2        # Only libsmb2 (archive SMB), both ABIs
#   ./scripts/build-android-libs.sh --arch all translate   # Only libcleona_translate (Bergamot +
#                                                          #   CLD2, needs network + curl), both ABIs
###############################################################################
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Parse --arch flag
ARCH="arm64-v8a"
while [[ "${1:-}" == --* ]]; do
    case "$1" in
        --arch) ARCH="$2"; shift 2 ;;
        *) echo "Unknown flag: $1"; exit 1 ;;
    esac
done

# NDK Setup
NDK_DIR="$HOME/Android/ndk/28.2.13676358"
TOOLCHAIN="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64"
API_LEVEL=24  # minSdkVersion
AR="$TOOLCHAIN/bin/llvm-ar"
RANLIB="$TOOLCHAIN/bin/llvm-ranlib"
STRIP="$TOOLCHAIN/bin/llvm-strip"
CMAKE_TOOLCHAIN="$NDK_DIR/build/cmake/android.toolchain.cmake"

# 16KB Page-Alignment (Android 15 Requirement)
PAGE_SIZE_FLAG="-Wl,-z,max-page-size=16384"

# Pin whisper.cpp version — MUST match iOS/macOS scripts.
# The shipped jniLibs/XCFrameworks are 1.8.4 (version string in the
# binary, plus whisper_vad_* and carry_initial_prompt, which do not exist in v1.7.1)
# — the pin nevertheless stood at v1.7.1. A clean rebuild would thus have
# produced a different whisper_full_params layout than the shipped
# binary: `language` is at offset 96 in v1.7.1, at 104 in 1.8.4.
# whisper_ffi.dart now probes the layout at runtime, the pin nevertheless
# remains the reference and must be correct.
WHISPER_VERSION="v1.8.4"

# Pin libopus version — MUST match scripts/build-ios-libs.sh and
# scripts/build-macos-libs.sh (V1.9's opus_ffi.dart talks to whichever backend
# a peer shipped; a version drift between platforms is a wire-format risk the
# same way an oqs/sodium drift would be).
LIBOPUS_VERSION="1.5.2"

setup_arch() {
    local arch="$1"
    case "$arch" in
        arm64-v8a)
            CC="$TOOLCHAIN/bin/aarch64-linux-android${API_LEVEL}-clang"
            CXX="$TOOLCHAIN/bin/aarch64-linux-android${API_LEVEL}-clang++"
            CONFIGURE_HOST="aarch64-linux-android"
            CMAKE_ABI="arm64-v8a"
            ;;
        x86_64)
            CC="$TOOLCHAIN/bin/x86_64-linux-android${API_LEVEL}-clang"
            CXX="$TOOLCHAIN/bin/x86_64-linux-android${API_LEVEL}-clang++"
            CONFIGURE_HOST="x86_64-linux-android"
            CMAKE_ABI="x86_64"
            ;;
        *) echo "Unknown architecture: $arch (arm64-v8a or x86_64)"; exit 1 ;;
    esac
    JNILIBS="$PROJECT_DIR/android/app/src/main/jniLibs/$arch"
    BUILD_DIR="/tmp/android-libs-build-$arch"
    mkdir -p "$BUILD_DIR" "$JNILIBS"
    export CC CXX CONFIGURE_HOST CMAKE_ABI JNILIBS BUILD_DIR
}

# Default setup (may be overridden by 'all' loop)
if [ "$ARCH" != "all" ]; then
    setup_arch "$ARCH"
fi

verify_alignment() {
    local lib="$1"
    local name; name="$(basename "$lib")"
    # Alignment is the last hex field on the continuation line after LOAD
    # Format: "   LOAD  0x... 0x... 0x...\n               0x... 0x...  R E  0x4000"
    local align; align=$(readelf -l "$lib" 2>/dev/null | grep -A1 '^\s*LOAD' | grep -v 'LOAD' | grep -oP '0x[0-9a-f]+' | tail -1 | head -1)
    if [ "$align" = "0x4000" ]; then
        echo "  [✓] $name: 16KB-aligned (0x4000)"
    else
        echo "  [✗] $name: Alignment=$align (expected 0x4000)"
        return 1
    fi
}

build_libsodium() {
    echo "=== build libsodium ==="
    local SRC="$BUILD_DIR/libsodium"

    if [ ! -d "$SRC" ]; then
        echo "  Klone libsodium (stable)..."
        git clone --depth 1 --branch stable https://github.com/jedisct1/libsodium.git "$SRC"
    fi

    cd "$SRC"
    make distclean 2>/dev/null || true
    ./autogen.sh

    ./configure \
        --host="$CONFIGURE_HOST" \
        --prefix="$BUILD_DIR/install/sodium" \
        --disable-static \
        --enable-shared \
        CC="$CC" \
        CXX="$CXX" \
        AR="$AR" \
        RANLIB="$RANLIB" \
        CFLAGS="-O2 -fPIC" \
        LDFLAGS="$PAGE_SIZE_FLAG"

    make -j"$(nproc)" clean 2>/dev/null || true
    make -j"$(nproc)"
    make install

    cp "$BUILD_DIR/install/sodium/lib/libsodium.so" "$JNILIBS/libsodium.so"
    "$STRIP" "$JNILIBS/libsodium.so"
    verify_alignment "$JNILIBS/libsodium.so"
    echo "  → $JNILIBS/libsodium.so ($(du -h "$JNILIBS/libsodium.so" | cut -f1))"
}

build_liboqs() {
    echo "=== build liboqs ==="
    local LIBOQS_VERSION="0.15.0"
    local SRC="$BUILD_DIR/liboqs"

    if [ -d "$SRC" ]; then
        local cached_tag
        cached_tag=$(git -C "$SRC" describe --tags --exact-match 2>/dev/null || echo "unknown")
        if [ "$cached_tag" != "$LIBOQS_VERSION" ]; then
            echo "  Cached liboqs is $cached_tag, need $LIBOQS_VERSION — re-cloning"
            rm -rf "$SRC"
        fi
    fi
    if [ ! -d "$SRC" ]; then
        echo "  Klone liboqs ($LIBOQS_VERSION)..."
        git clone --depth 1 --branch "$LIBOQS_VERSION" https://github.com/open-quantum-safe/liboqs.git "$SRC"
    fi

    local BUILD="$SRC/build-android"
    rm -rf "$BUILD"
    mkdir -p "$BUILD"
    cd "$BUILD"

    cmake -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$CMAKE_TOOLCHAIN" \
        -DANDROID_ABI="$CMAKE_ABI" \
        -DANDROID_NATIVE_API_LEVEL=$API_LEVEL \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$BUILD_DIR/install/oqs" \
        -DBUILD_SHARED_LIBS=ON \
        -DOQS_BUILD_ONLY_LIB=ON \
        -DOQS_USE_OPENSSL=OFF \
        -DOQS_MINIMAL_BUILD="KEM_ml_kem_768;SIG_ml_dsa_65" \
        -DCMAKE_SHARED_LINKER_FLAGS="$PAGE_SIZE_FLAG" \
        ..

    ninja -j"$(nproc)"
    ninja install

    cp "$BUILD_DIR/install/oqs/lib/liboqs.so" "$JNILIBS/liboqs.so"
    "$STRIP" "$JNILIBS/liboqs.so"
    verify_alignment "$JNILIBS/liboqs.so"
    echo "  → $JNILIBS/liboqs.so ($(du -h "$JNILIBS/liboqs.so" | cut -f1))"
}

build_libwhisper() {
    echo "=== build whisper.cpp (incl. libggml) ==="
    local SRC="$BUILD_DIR/whisper.cpp"

    if [ ! -d "$SRC" ]; then
        echo "  Klone whisper.cpp ($WHISPER_VERSION)..."
        git clone --depth 1 --branch "$WHISPER_VERSION" https://github.com/ggerganov/whisper.cpp.git "$SRC"
    fi

    local BUILD="$SRC/build-android"
    rm -rf "$BUILD"
    mkdir -p "$BUILD"
    cd "$BUILD"

    # GGML_NATIVE=OFF: no -march=native (would be host architecture instead of ARM64).
    # GGML_NEON=ON: ARM NEON SIMD for faster inference on Android.
    # GGML_OPENMP=OFF: OpenMP needs libomp.so, which is not in the NDK sysroot.
    #   Whisper uses only 1-4 threads, NEON brings more than OMP parallelism.
    # WHISPER_BUILD_EXAMPLES/TESTS=OFF: library only, no CLI tool.
    cmake -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$CMAKE_TOOLCHAIN" \
        -DANDROID_ABI="$CMAKE_ABI" \
        -DANDROID_NATIVE_API_LEVEL=$API_LEVEL \
        -DCMAKE_INSTALL_PREFIX="$BUILD_DIR/install/whisper" \
        -DCMAKE_BUILD_TYPE=Release \
        -DBUILD_SHARED_LIBS=ON \
        -DWHISPER_BUILD_EXAMPLES=OFF \
        -DWHISPER_BUILD_TESTS=OFF \
        -DGGML_NATIVE=OFF \
        -DGGML_NEON=ON \
        -DGGML_OPENMP=OFF \
        -DCMAKE_SHARED_LINKER_FLAGS="$PAGE_SIZE_FLAG" \
        ..

    ninja -j"$(nproc)"

    # whisper.cpp builds: libwhisper.so, libggml.so, libggml-base.so, libggml-cpu.so
    # Find all .so (can live in src/, ggml/src/ etc.)
    for libname in libwhisper libggml-cpu libggml-base libggml; do
        local REAL_LIB; REAL_LIB=$(find "$BUILD" -name "${libname}.so*" -type f ! -type l 2>/dev/null | head -1)
        if [ -n "$REAL_LIB" ]; then
            cp "$REAL_LIB" "$JNILIBS/${libname}.so"
            "$STRIP" "$JNILIBS/${libname}.so"
            verify_alignment "$JNILIBS/${libname}.so"
            echo "  → $JNILIBS/${libname}.so ($(du -h "$JNILIBS/${libname}.so" | cut -f1))"
        else
            echo "  [!] ${libname}.so not found in the build output"
        fi
    done
    build_libwhisper_wrapper
}

# The bridge to whisper_full (native/whisper_wrapper.c), for EVERY ABI (S469
# V-2): whisper_full takes its 304-byte parameter struct by value, and on
# x86_64 a direct call from Dart shifts every argument behind it. Until S469
# no Android package carried it. Own target, so that it can be built against
# the shipped libwhisper.so without rebuilding that one; it needs only the
# headers of the pinned version.
build_libwhisper_wrapper() {
    echo "=== build libwhisper_wrapper ==="
    local SRC="$BUILD_DIR/whisper.cpp"
    if [ ! -d "$SRC" ]; then
        echo "  Klone whisper.cpp ($WHISPER_VERSION)..."
        git clone --depth 1 --branch "$WHISPER_VERSION" https://github.com/ggerganov/whisper.cpp.git "$SRC"
    fi
    if [ ! -f "$JNILIBS/libwhisper.so" ]; then
        echo "  [!] $JNILIBS/libwhisper.so missing — build the target 'whisper' first"
        return 1
    fi

    # -z defs: a symbol libwhisper.so does not export fails here, not on the
    # device.
    "$CC" -O2 -fPIC -shared "$PAGE_SIZE_FLAG" -Wl,-z,defs \
        -Wl,-soname,libwhisper_wrapper.so \
        -I"$SRC/include" -I"$SRC/ggml/include" \
        "$PROJECT_DIR/native/whisper_wrapper.c" \
        -L"$JNILIBS" -Wl,-rpath-link,"$JNILIBS" -lwhisper \
        -o "$BUILD_DIR/libwhisper_wrapper.so"
    cp "$BUILD_DIR/libwhisper_wrapper.so" "$JNILIBS/libwhisper_wrapper.so"
    "$STRIP" "$JNILIBS/libwhisper_wrapper.so"
    verify_alignment "$JNILIBS/libwhisper_wrapper.so"

    local exported sym
    exported="$(readelf --dyn-syms -W "$JNILIBS/libwhisper_wrapper.so")"
    for sym in whisper_full_from_ptr whisper_params_set_language whisper_params_set_n_threads; do
        if ! grep -qE "GLOBAL +DEFAULT +[0-9]+ +${sym}\$" <<< "$exported"; then
            echo "  [!] libwhisper_wrapper.so does not export $sym"
            return 1
        fi
    done
    echo "  → $JNILIBS/libwhisper_wrapper.so ($(du -h "$JNILIBS/libwhisper_wrapper.so" | cut -f1))"
}

build_libzstd() {
    echo "=== build libzstd ==="
    local SRC="$BUILD_DIR/zstd"

    if [ ! -d "$SRC" ]; then
        echo "  Klone zstd (release)..."
        git clone --depth 1 --branch release https://github.com/facebook/zstd.git "$SRC"
    fi

    local BUILD="$SRC/build-android"
    rm -rf "$BUILD"
    mkdir -p "$BUILD"
    cd "$BUILD"

    cmake -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$CMAKE_TOOLCHAIN" \
        -DANDROID_ABI="$CMAKE_ABI" \
        -DANDROID_NATIVE_API_LEVEL=$API_LEVEL \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$BUILD_DIR/install/zstd" \
        -DBUILD_SHARED_LIBS=ON \
        -DZSTD_BUILD_PROGRAMS=OFF \
        -DZSTD_BUILD_TESTS=OFF \
        -DCMAKE_SHARED_LINKER_FLAGS="$PAGE_SIZE_FLAG" \
        "$SRC/build/cmake"

    ninja -j"$(nproc)"
    ninja install

    # zstd builds libzstd.so.X.Y.Z with symlinks — we only need libzstd.so
    local REAL_LIB; REAL_LIB=$(find "$BUILD_DIR/install/zstd/lib" -name "libzstd.so.*.*.*" -type f 2>/dev/null | head -1)
    if [ -n "$REAL_LIB" ]; then
        cp "$REAL_LIB" "$JNILIBS/libzstd.so"
    else
        cp "$BUILD_DIR/install/zstd/lib/libzstd.so" "$JNILIBS/libzstd.so"
    fi
    "$STRIP" "$JNILIBS/libzstd.so"
    verify_alignment "$JNILIBS/libzstd.so"
    echo "  → $JNILIBS/libzstd.so ($(du -h "$JNILIBS/libzstd.so" | cut -f1))"
}

build_libopus() {
    echo "=== build libopus ==="
    local SRC="$BUILD_DIR/opus"

    if [ -d "$SRC" ]; then
        local cached_tag
        cached_tag=$(git -C "$SRC" describe --tags --exact-match 2>/dev/null || echo "unknown")
        if [ "$cached_tag" != "v$LIBOPUS_VERSION" ]; then
            echo "  Cached opus is $cached_tag, need v$LIBOPUS_VERSION — re-cloning"
            rm -rf "$SRC"
        fi
    fi
    if [ ! -d "$SRC" ]; then
        echo "  Klone opus (v$LIBOPUS_VERSION)..."
        git clone --depth 1 --branch "v$LIBOPUS_VERSION" https://github.com/xiph/opus.git "$SRC"
    fi

    cd "$SRC"
    make distclean 2>/dev/null || true
    ./autogen.sh

    ./configure \
        --host="$CONFIGURE_HOST" \
        --prefix="$BUILD_DIR/install/opus" \
        --disable-static \
        --enable-shared \
        --disable-doc --disable-extra-programs \
        CC="$CC" \
        AR="$AR" \
        RANLIB="$RANLIB" \
        CFLAGS="-O2 -fPIC" \
        LDFLAGS="$PAGE_SIZE_FLAG"

    make -j"$(nproc)" clean 2>/dev/null || true
    make -j"$(nproc)"
    make install

    cp "$BUILD_DIR/install/opus/lib/libopus.so" "$JNILIBS/libopus.so"
    "$STRIP" "$JNILIBS/libopus.so"
    verify_alignment "$JNILIBS/libopus.so"
    echo "  → $JNILIBS/libopus.so ($(du -h "$JNILIBS/libopus.so" | cut -f1))"
}

build_libcleona_net() {
    echo "=== build libcleona_net ==="
    local SRC="$PROJECT_DIR/native/cleona_net"
    local BUILD="$BUILD_DIR/cleona_net"
    rm -rf "$BUILD"
    mkdir -p "$BUILD"
    cd "$BUILD"

    cmake -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$CMAKE_TOOLCHAIN" \
        -DANDROID_ABI="$CMAKE_ABI" \
        -DANDROID_NATIVE_API_LEVEL=$API_LEVEL \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SHARED_LINKER_FLAGS="$PAGE_SIZE_FLAG" \
        "$SRC"

    ninja -j"$(nproc)"

    cp libcleona_net.so "$JNILIBS/libcleona_net.so"
    "$STRIP" "$JNILIBS/libcleona_net.so"
    verify_alignment "$JNILIBS/libcleona_net.so"
    echo "  → $JNILIBS/libcleona_net.so ($(du -h "$JNILIBS/libcleona_net.so" | cut -f1))"

    # Content stamp for preflight.sh Check 5 (Android native lib staleness).
    # mtimes are meaningless in git worktrees (checkout order, not content,
    # decides them) — the stamp lets that check compare source hash instead.
    # Note: cleona_net's source lives under src/
    # (native/cleona_net/src/cleona_net.c), not directly in native/cleona_net/.
    sha256sum "$SRC/src/cleona_net.c" | cut -d' ' -f1 > "$JNILIBS/libcleona_net.so.srchash"
    echo "  → $JNILIBS/libcleona_net.so.srchash ($(cat "$JNILIBS/libcleona_net.so.srchash"))"
}

build_libcleona_link() {
    echo "=== build libcleona_link (Elligator2 shim, V4 migration plan §4d) ==="  # V3-TOUCH-OK: names the plan document, no compatibility path
    local SRC="$PROJECT_DIR/native/cleona_link"
    local BUILD="$BUILD_DIR/cleona_link"
    rm -rf "$BUILD"
    mkdir -p "$BUILD"
    cd "$BUILD"

    # No SODIUM_LIB fiddling: Monocypher 4.0.3 is vendored under
    # native/cleona_link/vendor/ (migration plan §4d.5), the shim has
    # no external dependency and is thus the only cleona_* target
    # buildable without a pre-build step.
    # CLEONA_LINK_BUILD_SMOKE=OFF: the step-0 gate (smoke executables + the
    # deliberately broken cleona_link_saboteur library) belongs in the
    # standalone build (native/cleona_link/CMakeLists.txt header), not in a
    # production build tree — the saboteur exports the same three symbols
    # as the real library and must never lie next to it (the same rule
    # as CLEONA_VOICE_BUILD_MOCK=OFF above).
    cmake -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$CMAKE_TOOLCHAIN" \
        -DANDROID_ABI="$CMAKE_ABI" \
        -DANDROID_NATIVE_API_LEVEL=$API_LEVEL \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SHARED_LINKER_FLAGS="$PAGE_SIZE_FLAG" \
        -DCLEONA_LINK_BUILD_SMOKE=OFF \
        "$SRC"

    ninja -j"$(nproc)"

    cp libcleona_link.so "$JNILIBS/libcleona_link.so"
    "$STRIP" "$JNILIBS/libcleona_link.so"
    verify_alignment "$JNILIBS/libcleona_link.so"
    echo "  → $JNILIBS/libcleona_link.so ($(du -h "$JNILIBS/libcleona_link.so" | cut -f1))"

    # Content stamp for preflight.sh Check 5 (Android native lib staleness).
    # Multi-source formula, NOT the single-file formula of cleona_net:
    # the shim consists of cleona_link.c PLUS the vendored Monocypher — a
    # Monocypher bump without a change to cleona_link.c must flip the stamp.
    # The formula MUST match Check 5's default branch exactly (tracked
    # *.c/*.h/*.cc/*.cpp/*.mm under native/cleona_link/ except test/ and smoke/, as
    # "<path-relative-to-PROJECT_DIR> <content-sha256>" lines — rationale
    # for relative paths and tracked-only in Check 5's comment; git ls-files
    # instead of find, so that an untracked local CMake build tree does not
    # poison the stamp, S299).
    { git -C "$PROJECT_DIR" ls-files -z -- "native/cleona_link" \
        | while IFS= read -r -d '' _rel; do
            case "$_rel" in
              */test/*|*/smoke/*) continue ;;
              *.c|*.h|*.cc|*.cpp|*.mm) printf '%s\0' "$PROJECT_DIR/$_rel" ;; # = Check 5 (S462 P5-CC)
            esac
          done | sort -z
    } | while IFS= read -r -d '' _bl_f; do
        printf '%s %s\n' "${_bl_f#"$PROJECT_DIR"/}" "$(sha256sum "$_bl_f" | cut -d' ' -f1)"
      done | sha256sum | cut -d' ' -f1 > "$JNILIBS/libcleona_link.so.srchash"
    echo "  → $JNILIBS/libcleona_link.so.srchash ($(cat "$JNILIBS/libcleona_link.so.srchash"))"
}

build_libcleona_webrtc() {
    echo "=== build libcleona_webrtc (WebRTC door, caller side; D-176 (2)) ==="
    local SRC="$PROJECT_DIR/native/cleona_webrtc"
    # In this tree's build/, not the shared /tmp build directory: the glue is
    # compiled against this tree's sources and the cache of
    # scripts/fetch-libwebrtc.sh, and two trees must not clear each other's.
    local BUILD="$PROJECT_DIR/build/android-cleona_webrtc-$CMAKE_ABI"
    rm -rf "$BUILD"
    mkdir -p "$BUILD"
    cd "$BUILD"

    # Android is a caller only (telephones are never a door, S457 E-30, D-174; they
    # knock). arm64-v8a links libwebrtc m160.8195.0.1 (S462 stage 2):
    # native/cleona_webrtc/CMakeLists.txt loads and verifies the pinned
    # Android archive and toolchain (scripts/fetch-libwebrtc.sh
    # android-arm64, ≈ 150 MB once, network) and fails the build if that
    # fails — no silent skeleton. x86_64 (the emulator) has no prebuilt
    # archive: it gets the skeleton (cleona_webrtc_stack() answers 0, the
    # Dart side treats the library as missing), see the S462 stage 2 report.
    cmake -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$CMAKE_TOOLCHAIN" \
        -DANDROID_ABI="$CMAKE_ABI" \
        -DANDROID_NATIVE_API_LEVEL=$API_LEVEL \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SHARED_LINKER_FLAGS="$PAGE_SIZE_FLAG" \
        "$SRC"

    ninja -j"$(nproc)"

    cp libcleona_webrtc.so "$JNILIBS/libcleona_webrtc.so"
    "$STRIP" "$JNILIBS/libcleona_webrtc.so"
    verify_alignment "$JNILIBS/libcleona_webrtc.so"
    echo "  → $JNILIBS/libcleona_webrtc.so ($(du -h "$JNILIBS/libcleona_webrtc.so" | cut -f1))"

    # Content stamp for preflight.sh Check 5 — the multi-source default
    # formula, character for character as build_libcleona_link writes it
    # (tracked *.c/*.h/*.cc/*.cpp/*.mm under native/cleona_webrtc/ except
    # test/ and smoke/; S462 P5-CC — src/cleona_webrtc.cc counts).
    { git -C "$PROJECT_DIR" ls-files -z -- "native/cleona_webrtc" \
        | while IFS= read -r -d '' _rel; do
            case "$_rel" in
              */test/*|*/smoke/*) continue ;;
              *.c|*.h|*.cc|*.cpp|*.mm) printf '%s\0' "$PROJECT_DIR/$_rel" ;; # = Check 5 (S462 P5-CC)
            esac
          done | sort -z
    } | while IFS= read -r -d '' _bw_f; do
        printf '%s %s\n' "${_bw_f#"$PROJECT_DIR"/}" "$(sha256sum "$_bw_f" | cut -d' ' -f1)"
      done | sha256sum | cut -d' ' -f1 > "$JNILIBS/libcleona_webrtc.so.srchash"
    echo "  → $JNILIBS/libcleona_webrtc.so.srchash ($(cat "$JNILIBS/libcleona_webrtc.so.srchash"))"
}

build_libsmb2() {
    echo "=== build libsmb2 (SMB2/3 client of the media archive, LGPL-2.1+) ==="
    # Vendored source (native/cleona_smb/vendor/libsmb2, tag libsmb2-7.0.0),
    # built with Cleona's own CMakeLists (native/cleona_smb/cmake/ — why not
    # one directory higher: see the header of that file). A SHARED library of
    # its own, never merged into another .so: LGPL-2.1 section 6 lets the
    # user replace it. No external crypto (NTLMv2, signing and AES-128-CCM
    # encryption are built in); no OpenSSL, no Kerberos.
    local SRC="$PROJECT_DIR/native/cleona_smb/cmake"
    local BUILD="$BUILD_DIR/cleona_smb"
    rm -rf "$BUILD"
    mkdir -p "$BUILD"
    cd "$BUILD"

    cmake -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$CMAKE_TOOLCHAIN" \
        -DANDROID_ABI="$CMAKE_ABI" \
        -DANDROID_NATIVE_API_LEVEL=$API_LEVEL \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SHARED_LINKER_FLAGS="$PAGE_SIZE_FLAG" \
        "$SRC"

    ninja -j"$(nproc)"

    cp libsmb2.so "$JNILIBS/libsmb2.so"
    "$STRIP" "$JNILIBS/libsmb2.so"
    verify_alignment "$JNILIBS/libsmb2.so"
    echo "  → $JNILIBS/libsmb2.so ($(du -h "$JNILIBS/libsmb2.so" | cut -f1))"
}

build_libcleona_voice() {
    echo "=== build libcleona_voice (Android backend, V1.2) ==="
    local SRC="$PROJECT_DIR/native/cleona_voice"
    local BUILD="$BUILD_DIR/cleona_voice"
    rm -rf "$BUILD"
    mkdir -p "$BUILD"
    cd "$BUILD"

    # MOCK=OFF and SMOKE=OFF are not optional. CLEONA_VOICE_BUILD_MOCK
    # defaults ON (native/cleona_voice/CMakeLists.txt) and would also emit
    # libcleona_voice_mock.so into the same build tree — both libraries export
    # the identical twelve symbols, and voice_session.dart states the rule "a
    # process must never load both". Shipping the mock alongside the real
    # backend also puts wire value 100 (CLEONA_VOICE_BACKEND_MOCK) within
    # reach of a release build, exactly what preflight.sh Check 15 ("Mock
    # voice/video backend not in production build wiring") exists to prevent
    # (BUGFIX_CURRENT.md AV-V0.2 §7). CLEONA_VOICE_ANDROID_CONFORMANCE
    # stays at its default OFF — the on-device conformance harness is test-only,
    # built via native/cleona_voice/android/conformance/run_conformance.sh, not
    # via this script.
    cmake -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$CMAKE_TOOLCHAIN" \
        -DANDROID_ABI="$CMAKE_ABI" \
        -DANDROID_NATIVE_API_LEVEL=$API_LEVEL \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SHARED_LINKER_FLAGS="$PAGE_SIZE_FLAG" \
        -DCLEONA_VOICE_BUILD_MOCK=OFF \
        -DCLEONA_VOICE_BUILD_SMOKE=OFF \
        "$SRC"

    ninja -j"$(nproc)"

    # native/cleona_voice/CMakeLists.txt adds the platform backend as a
    # subdirectory, so the artefact lands under android/ in the build tree.
    cp android/libcleona_voice.so "$JNILIBS/libcleona_voice.so"
    "$STRIP" "$JNILIBS/libcleona_voice.so"
    verify_alignment "$JNILIBS/libcleona_voice.so"
    echo "  → $JNILIBS/libcleona_voice.so ($(du -h "$JNILIBS/libcleona_voice.so" | cut -f1))"

    # Content stamp for preflight.sh Check 5 (Android native lib staleness).
    # cleona_voice is a header-only-ABI package (sources live per-platform
    # under mock/, linux/, android/, apple/, windows/, not at a single
    # native/cleona_voice/cleona_voice.c) — the formula below MUST match
    # preflight.sh Check 5's cleona_voice branch exactly (path-relative-to-
    # PROJECT_DIR + content hash, NOT the absolute path — see that check's
    # comment for why an absolute path in the hash makes a .so built in one
    # worktree read as stale in every other one, measured cross-worktree),
    # or the two disagree about what "current" means. It hashes every
    # tracked *.c/*.h/*.cc/*.cpp/*.mm under native/cleona_voice/ except test/ and smoke/
    # (neither ships in the .so), plus VoiceSession.kt: the JNI facade
    # cleona_voice_android.c is a thin shell around it, so a rate-ladder or
    # effect change there changes no .c file at all and would otherwise
    # leave a stale stamp looking current.
    # Tracked files only (git ls-files, not find), exactly as Check 5 since
    # S299: an untracked CMake probe under native/cleona_voice/build/
    # (CMakeFiles/*/CompilerIdC/CMakeCCompilerId.c) otherwise enters this
    # stamp but not the preflight's, and no rebuild can clear the mismatch
    # (S394, measured 24.09.2026).
    { git -C "$PROJECT_DIR" ls-files -z -- "native/cleona_voice" \
        | while IFS= read -r -d '' _rel; do
            case "$_rel" in
              */test/*|*/smoke/*) continue ;;
              *.c|*.h|*.cc|*.cpp|*.mm) printf '%s\0' "$PROJECT_DIR/$_rel" ;; # = Check 5 (S462 P5-CC)
            esac
          done | sort -z
      printf '%s\0' "$PROJECT_DIR/android/app/src/main/kotlin/chat/cleona/cleona/VoiceSession.kt"
    } | while IFS= read -r -d '' _bv_f; do
        printf '%s %s\n' "${_bv_f#"$PROJECT_DIR"/}" "$(sha256sum "$_bv_f" | cut -d' ' -f1)"
      done | sha256sum | cut -d' ' -f1 > "$JNILIBS/libcleona_voice.so.srchash"
    echo "  → $JNILIBS/libcleona_voice.so.srchash ($(cat "$JNILIBS/libcleona_voice.so.srchash"))"
}

build_libcleona_video() {
    echo "=== build libcleona_video (Android backend, V1.14) ==="
    local SRC="$PROJECT_DIR/native/cleona_video"
    local BUILD="$BUILD_DIR/cleona_video"
    rm -rf "$BUILD"
    mkdir -p "$BUILD"
    cd "$BUILD"

    # MOCK=OFF and SMOKE=OFF are not optional, for the same reason as
    # cleona_voice above: CLEONA_VIDEO_BUILD_MOCK defaults ON
    # (native/cleona_video/CMakeLists.txt) and would also emit
    # libcleona_video_mock.so into the same build tree — the mock answers
    # every call with a synthetic bitstream, indistinguishable from success,
    # which is exactly what preflight.sh Check 15 ("Mock voice/video backend
    # not in production build wiring") exists to keep out of a release build.
    # CLEONA_VIDEO_ANDROID_CONFORMANCE stays at its default OFF — the
    # on-device conformance harness is test-only, built via
    # native/cleona_video/android/conformance/run_conformance.sh, not via
    # this script. ANDROID_ABI/the NDK toolchain file already set ANDROID=1
    # for CMake, the same way build_libcleona_voice above relies on it —
    # no separate -DANDROID=ON is needed or read by any CMakeLists here.
    cmake -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$CMAKE_TOOLCHAIN" \
        -DANDROID_ABI="$CMAKE_ABI" \
        -DANDROID_NATIVE_API_LEVEL=$API_LEVEL \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SHARED_LINKER_FLAGS="$PAGE_SIZE_FLAG" \
        -DCLEONA_VIDEO_BUILD_MOCK=OFF \
        -DCLEONA_VIDEO_BUILD_SMOKE=OFF \
        "$SRC"

    ninja -j"$(nproc)"

    # native/cleona_video/CMakeLists.txt adds the platform backend as a
    # subdirectory, so the artefact lands under android/ in the build tree.
    cp android/libcleona_video.so "$JNILIBS/libcleona_video.so"
    "$STRIP" "$JNILIBS/libcleona_video.so"
    verify_alignment "$JNILIBS/libcleona_video.so"
    echo "  → $JNILIBS/libcleona_video.so ($(du -h "$JNILIBS/libcleona_video.so" | cut -f1))"

    # Content stamp for preflight.sh Check 5 (Android native lib staleness).
    # Must match Check 5's cleona_video branch exactly: every tracked
    # *.c/*.h/*.cc/*.cpp/*.mm under native/cleona_video/ except test/ and smoke/, fed as
    # "<path-relative-to-PROJECT_DIR> <content-sha256>" pairs — NOT the
    # absolute path (BUGFIX_CURRENT.md AV-V1.2 §4: an
    # absolute path in the hash makes a .so built in one worktree read as
    # stale in every other one). Unlike cleona_voice's branch, Check 5 does
    # not fold VideoSession.kt into this hash, so this stamp does not either.
    # Tracked files only, for the same reason as cleona_voice above (S394).
    { git -C "$PROJECT_DIR" ls-files -z -- "native/cleona_video" \
        | while IFS= read -r -d '' _rel; do
            case "$_rel" in
              */test/*|*/smoke/*) continue ;;
              *.c|*.h|*.cc|*.cpp|*.mm) printf '%s\0' "$PROJECT_DIR/$_rel" ;; # = Check 5 (S462 P5-CC)
            esac
          done | sort -z
    } | while IFS= read -r -d '' _bv_f; do
        printf '%s %s\n' "${_bv_f#"$PROJECT_DIR"/}" "$(sha256sum "$_bv_f" | cut -d' ' -f1)"
      done | sha256sum | cut -d' ' -f1 > "$JNILIBS/libcleona_video.so.srchash"
    echo "  → $JNILIBS/libcleona_video.so.srchash ($(cat "$JNILIBS/libcleona_video.so.srchash"))"
}

build_libcleona_translate() {
    echo "=== build libcleona_translate (Bergamot + CLD2, v4_2 §21.7a, D-64) ==="
    # Sources are fetched at a pinned commit and verified, B-1(a) (pathie-cpp
    # without iconv/glob, so API_LEVEL stays 24) and PCRE2 JIT off are applied
    # and checked: scripts/lib/translate-sources.sh. B-2 (ARM switches) is in
    # native/cleona_translate/CMakeLists.txt.
    # shellcheck source=scripts/lib/translate-sources.sh
    source "$SCRIPT_DIR/lib/translate-sources.sh"
    translate_sources_fetch "$BUILD_DIR/translate-src"

    local SRC="$PROJECT_DIR/native/cleona_translate"
    local BUILD="$BUILD_DIR/cleona_translate"
    rm -rf "$BUILD"
    mkdir -p "$BUILD"
    cd "$BUILD"

    # Engine variant per ABI (S407-BERGAMOT-PROBE.md §3, build_android.sh of
    # the probe): x86_64 has no BLAS in the NDK and uses the wasm-compatible
    # source set (intgemm + onnx sgemm); arm64 uses ruy.
    local ENGINE_FLAGS
    case "$CMAKE_ABI" in
        x86_64)    ENGINE_FLAGS=(-DUSE_WASM_COMPATIBLE_SOURCE=ON -DBUILD_ARCH=x86-64-v2) ;;
        arm64-v8a) ENGINE_FLAGS=(-DUSE_WASM_COMPATIBLE_SOURCE=OFF -DBUILD_ARCH=armv8-a) ;;
        *) echo "ERROR: no Bergamot engine variant for $CMAKE_ABI"; exit 1 ;;
    esac

    cmake -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$CMAKE_TOOLCHAIN" \
        -DANDROID_ABI="$CMAKE_ABI" \
        -DANDROID_PLATFORM="android-$API_LEVEL" \
        -DANDROID_NATIVE_API_LEVEL=$API_LEVEL \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SHARED_LINKER_FLAGS="$PAGE_SIZE_FLAG" \
        -DCLEONA_TRANSLATE_BERGAMOT_SRC="$TRANSLATE_BERGAMOT_SRC" \
        -DCLEONA_TRANSLATE_CLD2_SRC="$TRANSLATE_CLD2_SRC" \
        -DGIT_SUBMODULE=OFF -DUSE_DOXYGEN=OFF -DUSE_MKL=OFF -DUSE_STATIC_LIBS=ON \
        -DSSPLIT_USE_INTERNAL_PCRE2=ON -DCOMPILE_CPU=ON -DCOMPILE_CUDA=OFF \
        -DCOMPILE_LIBRARY_ONLY=ON \
        "${ENGINE_FLAGS[@]}" \
        "$SRC"

    ninja -j"$(nproc)" cleona_translate

    cp libcleona_translate.so "$JNILIBS/libcleona_translate.so"
    "$STRIP" "$JNILIBS/libcleona_translate.so"
    verify_alignment "$JNILIBS/libcleona_translate.so"
    # Minimum API of the result: nothing above API_LEVEL may be imported
    # (B-1(a) exists exactly for iconv_open/glob/nl_langinfo).
    for sym in iconv_open nl_langinfo glob globfree; do
        if "$TOOLCHAIN/bin/llvm-nm" -D --undefined-only "$JNILIBS/libcleona_translate.so" \
             | awk '{print $NF}' | grep -qx "$sym"; then
            echo "  [✗] libcleona_translate.so imports $sym (API 26/28+) — B-1(a) did not take effect"
            exit 1
        fi
    done
    echo "  → $JNILIBS/libcleona_translate.so ($(du -h "$JNILIBS/libcleona_translate.so" | cut -f1))"

    # Content stamp for preflight.sh Check 5, the DEFAULT formula of that
    # check (tracked *.c/*.h/*.cc/*.cpp/*.mm under native/cleona_translate/
    # except test/ and smoke/). It MUST match Check 5 exactly; since S462
    # (P5-CC) it covers cleona_translate.cpp too. Check 5 still does not hash
    # CMakeLists.txt or the pins in scripts/lib/translate-sources.sh — open
    # point, see S457 report.
    { git -C "$PROJECT_DIR" ls-files -z -- "native/cleona_translate" \
        | while IFS= read -r -d '' _rel; do
            case "$_rel" in
              */test/*|*/smoke/*) continue ;;
              *.c|*.h|*.cc|*.cpp|*.mm) printf '%s\0' "$PROJECT_DIR/$_rel" ;; # = Check 5 (S462 P5-CC)
            esac
          done | sort -z
    } | while IFS= read -r -d '' _bt_f; do
        printf '%s %s\n' "${_bt_f#"$PROJECT_DIR"/}" "$(sha256sum "$_bt_f" | cut -d' ' -f1)"
      done | sha256sum | cut -d' ' -f1 > "$JNILIBS/libcleona_translate.so.srchash"
    echo "  → $JNILIBS/libcleona_translate.so.srchash ($(cat "$JNILIBS/libcleona_translate.so.srchash"))"
}

# --- Main ---
# Every remaining argument is a target. This used to be `TARGET="${1:-all}"`,
# which read the FIRST argument and silently discarded the rest: an invocation
# like `--arch x86_64 sodium net` built libsodium, never touched the second
# target, and still exited 0, because the closing alignment check passes
# regardless of what was built. A caller had no way to notice the dropped
# target — the script reported success for work it had not done.
TARGETS=("$@")
[ ${#TARGETS[@]} -eq 0 ] && TARGETS=("all")

build_target() {
    case "$TARGET" in
        sodium)        build_libsodium ;;
        oqs)           build_liboqs ;;
        zstd)          build_libzstd ;;
        opus)          build_libopus ;;
        whisper)       build_libwhisper ;;
        whisper-wrapper) build_libwhisper_wrapper ;;
        net)           build_libcleona_net ;;
        link)          build_libcleona_link ;;
        webrtc)        build_libcleona_webrtc ;;
        voice)         build_libcleona_voice ;;
        video)         build_libcleona_video ;;
        smb2)          build_libsmb2 ;;
        translate)     build_libcleona_translate ;;
        all)
            build_libsodium
            echo ""
            build_liboqs
            echo ""
            build_libzstd
            echo ""
            build_libopus
            echo ""
            echo ""
            echo ""
            build_libcleona_net
            echo ""
            build_libcleona_link
            echo ""
            build_libcleona_webrtc
            echo ""
            build_libcleona_voice
            echo ""
            build_libcleona_video
            echo ""
            build_libsmb2
            echo ""
            build_libwhisper
            echo ""
            build_libcleona_translate
            ;;
        *)
            echo "Usage: $0 [--arch arm64-v8a|x86_64|all] [sodium|oqs|zstd|opus|whisper|whisper-wrapper|net|link|webrtc|voice|video|smb2|translate|all]"
            exit 1
            ;;
    esac
}

build_all_targets() {
    for TARGET in "${TARGETS[@]}"; do
        build_target
        echo ""
    done
}

if [ "$ARCH" = "all" ]; then
    for a in arm64-v8a x86_64; do
        echo "╔══════════════════════════════════════╗"
        echo "║  Architektur: $a"
        echo "╚══════════════════════════════════════╝"
        setup_arch "$a"
        build_all_targets
    done
else
    build_all_targets
fi

echo ""
echo "=== Result ==="
echo "Alignment-Check aller Libraries:"
FAIL=0
for abi_dir in "$PROJECT_DIR/android/app/src/main/jniLibs"/*/; do
    [ -d "$abi_dir" ] || continue
    echo "  $(basename "$abi_dir"):"
    for lib in "$abi_dir"*.so; do
        [ -f "$lib" ] || continue
        verify_alignment "$lib" || FAIL=1
    done
done
if [ $FAIL -eq 0 ]; then
    echo ""
    echo "All libraries 16KB-aligned. APK can be built."
else
    echo ""
    echo "WARNING: not all libraries correctly aligned!"
    exit 1
fi
