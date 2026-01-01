#!/bin/bash
###############################################################################
# fetch-libwebrtc.sh — load the pinned, prebuilt libwebrtc for the WebRTC door
# and the toolchain it was built with, and verify every byte (D-176 (2);
# S461 E-20 "g-8 b": libwebrtc; S462 E-3).
#
# WHAT IS LOADED (linux-x86_64; the platforms of stages 2/3 get their pins
# here when they are built — see the S462 stage 1 build report)
#
#   1. libwebrtc: shiguredo-webrtc-build/webrtc-build release m160.8195.0.1
#      (Google libwebrtc commit af168e84bf68c2224eb4646cb142d0552276cf8e,
#      M160; built from Google's source with that repository's published
#      scripts, Apache-2.0). Archive webrtc.ubuntu-22.04_x86_64.tar.gz —
#      the oldest x86_64 baseline of the release, so the library runs on
#      Ubuntu 22.04, 24.04 and 26.04 alike. It holds the static libwebrtc.a
#      (BoringSSL, libc++ and libc++abi inside), the webrtc headers, NOTICE
#      (every licence) and VERSIONS (every pinned commit, read below).
#   2. The compiler libwebrtc was built with: Chromium's clang
#      llvmorg-24-init-22088-g7ba4f04e-3 (tools/clang/scripts/update.py at
#      the tools commit VERSIONS names). The glue must be compiled with it:
#      libwebrtc's C++ ABI is Chromium's libc++ (namespace std::__Cr), whose
#      headers need a current clang.
#   3. Those libc++ / libc++abi headers at the commits VERSIONS names, and
#      Chromium's __config_site / __assertion_handler (buildtools commit of
#      VERSIONS) — the archive ships only the *.h files of libc++, not the
#      extension-less standard headers.
#
# WHERE IT GOES — outside git:
#   ${CLEONA_WEBRTC_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/cleona-webrtc}/<release>/
#     <part>/            one directory per part above, unpacked
#     <part>/.verified   the pin it was checked against, written LAST: its
#                        presence means "complete and verified"
#   A second call with verified parts present loads nothing.
#
# FAIL CLOSED: archives are checked against the SHA-256 pinned below before
# they are unpacked; the header trees, which the server packs anew on every
# request (the archive bytes differ, measured S462), against the SHA-256 of
# their content manifest (`sha256sum` of every file, sorted by path). A
# mismatch ends with exit 1 and leaves nothing behind. No "latest", no
# fallback, no unverified path.
#
# PLATFORMS (S462 stage 2): linux-x86_64 (above), android-arm64 (Android
# archive, arm64-v8a only; same Linux-host clang, the NDK links) and
# windows-x86_64 (Windows zip, Windows-host clang-cl; run by the bash of Git
# for Windows from native/cleona_webrtc/CMakeLists.txt). S462 stage 3:
# ios-arm64 (iOS archive: ONE arm64 slice, platform iOS device, minimum iOS
# 14.0 — there is no simulator slice) and macos-arm64 (macOS archive: thin
# arm64, minimum macOS 14.0 — the release has no x86_64 macOS archive); both
# are compiled on an arm64 Mac with the Mac_arm64 build of the same Chromium
# clang (the Apple linker links). Measured S462 on the streamed archives,
# nothing stored. The libc++ headers and __config_site are the same for all
# platforms (one libwebrtc commit; the script checks VERSIONS of each).
#
# USAGE
#   scripts/fetch-libwebrtc.sh [platform]                load (default linux-x86_64)
#   scripts/fetch-libwebrtc.sh --print-paths [platform]  load if needed, then
#                                              print KEY=path lines (for CMake)
# Environment: CLEONA_CMAKE — the cmake that unpacks under Git for Windows
# (default: cmake on PATH).
###############################################################################
set -euo pipefail
export LC_ALL=C

PRINT=0
if [ "${1:-}" = "--print-paths" ]; then
  PRINT=1
  shift
fi
PLATFORM="${1:-linux-x86_64}"

RELEASE="m160.8195.0.1"
WEBRTC_COMMIT="af168e84bf68c2224eb4646cb142d0552276cf8e"
LIBCXX_COMMIT="94b3fb7cac4a5fbf7353ff26e6f23adf4ea7dbe8"
LIBCXXABI_COMMIT="53d9d9a264e0f2526e6dd8f2eba3a0d6cb2c3d2f"
BUILDTOOLS_COMMIT="828c029ac3a096297bb43eab03549e904a5fe488"
CLANG_PACKAGE="clang-llvmorg-24-init-22088-g7ba4f04e-3"

CLANG_BUCKET="https://commondatastorage.googleapis.com/chromium-browser-clang"
# The Linux host package: it compiles the glue for Linux and for Android (the
# Android build runs on a Linux host; the NDK links, this clang only compiles).
# Measured S462: the MD5 of this file equals the x-goog-hash the bucket states
# for it (s/y0qKTJyrlzsfBzb/Azzw==).
CLANG_LINUX_SHA256="65708ffb274d0666fbbdca62d16ed17e3e089cd617557807e03f2b31cdb14fa0"
case "$PLATFORM" in
  linux-x86_64)
    WEBRTC_ASSET="webrtc.ubuntu-22.04_x86_64.tar.gz"
    WEBRTC_SHA256="4cf7145c8e2daaa914cbe0ceca44df08ed1848c1bcb30f18de5d07bbfc2df8e5"
    WEBRTC_LIB="lib/libwebrtc.a"
    CLANG_URL="$CLANG_BUCKET/Linux_x64/${CLANG_PACKAGE}.tar.xz"
    CLANG_SHA256="$CLANG_LINUX_SHA256"
    CLANG_NAME="$CLANG_PACKAGE"
    CLANG_TOOL="bin/clang++"
    ;;
  android-arm64)
    # S462 stage 2: the release's Android archive carries arm64-v8a only
    # (lib/arm64-v8a/libwebrtc.a, Chromium's libc++ inside like Linux). There
    # is no x86_64 Android archive — the emulator ABI gets the skeleton
    # (native/cleona_webrtc/CMakeLists.txt). SHA-256 measured S462 = the
    # digest the GitHub release API states.
    WEBRTC_ASSET="webrtc.android.tar.gz"
    WEBRTC_SHA256="82535f7699311e82f3c074bbe55ed6601b1d184cb53372d8f695962be6b76735"
    WEBRTC_LIB="lib/arm64-v8a/libwebrtc.a"
    CLANG_URL="$CLANG_BUCKET/Linux_x64/${CLANG_PACKAGE}.tar.xz"
    CLANG_SHA256="$CLANG_LINUX_SHA256"
    CLANG_NAME="$CLANG_PACKAGE"
    CLANG_TOOL="bin/clang++"
    ;;
  windows-x86_64)
    # S462 stage 2: webrtc.lib is built with clang-cl, static CRT (/MT,
    # /DEFAULTLIB:libcmt.lib) and Chromium's libc++ (std::__Cr) inside, no
    # LTO bitcode (measured S462 on the archive bytes). It runs under the bash
    # of Git for Windows (native/cleona_webrtc/CMakeLists.txt); the zip and
    # the .tar.xz are unpacked with `cmake -E tar` there. SHA-256 of the
    # archive = the digest the GitHub release API states, measured S462 by
    # streaming it through sha256sum. The clang package is the Windows host
    # build of the same Chromium clang (clang-cl.exe, lld-link.exe); its MD5
    # equals the bucket's x-goog-hash (9ORzxhgeTuPD4yUcOEm0Dg==), measured S462.
    WEBRTC_ASSET="webrtc.windows_x86_64.zip"
    WEBRTC_SHA256="1e8366a5dae718defef0a6d278cc80e6163faa9bde488984db6cb6a310309878"
    WEBRTC_LIB="lib/webrtc.lib"
    CLANG_URL="$CLANG_BUCKET/Win/${CLANG_PACKAGE}.tar.xz"
    CLANG_SHA256="2f0aaa8ed11fbba395e5fc2b9a235a92821012047991a107ca85e82f2eea5a81"
    CLANG_NAME="win-$CLANG_PACKAGE"
    CLANG_TOOL="bin/clang-cl.exe"
    ;;
  ios-arm64|macos-arm64)
    # S462 stage 3. webrtc.ios.tar.gz: lib/libwebrtc.a is a universal file
    # with one slice (arm64, LC_BUILD_VERSION platform 2 = iOS device,
    # minos 14.0; 3454 Mach-O members, no LLVM bitcode). webrtc.macos_arm64:
    # thin arm64 archive (platform 1 = macOS, minos 14.0; 3641 members) plus
    # the ObjC WebRTC.xcframework, which the glue does not use. Both carry
    # Chromium's libc++ (std::__Cr) as hidden symbols and NO libc++abi: on
    # Apple platforms Chromium uses the system libc++abi (__config_site,
    # "On Apple platforms, Chromium links against the system
    # /usr/lib/libc++abi.dylib"). SHA-256 measured S462 by streaming each
    # archive through sha256sum = the digest the GitHub release API states.
    if [ "$PLATFORM" = ios-arm64 ]; then
      WEBRTC_ASSET="webrtc.ios.tar.gz"
      WEBRTC_SHA256="b8bc984d22bf48ce162e9fcaea80c282f6a966f5207e18420b97b08e3273054a"
    else
      WEBRTC_ASSET="webrtc.macos_arm64.tar.gz"
      WEBRTC_SHA256="95c9fcbfbacd77ade3dc02749a982c0a6650c1492cc4872b9066792b110f2d05"
    fi
    WEBRTC_LIB="lib/libwebrtc.a"
    # The Mac_arm64 host build of the same clang (bin/clang, bin/clang++ ->
    # clang, lib/clang/24/lib/darwin/libclang_rt.{ios,osx}.a). SHA-256
    # measured S462 by streaming; its MD5 equals the bucket's x-goog-hash
    # (BtgXcGHK3BWHYXAmEXTxMA==). Only an arm64 Mac host is pinned (the CI
    # runner macos-26 is one); an Intel Mac host stops here.
    if [ "$(uname -s)" = Darwin ] && [ "$(uname -m)" != arm64 ]; then
      echo "fetch-libwebrtc: no pinned Chromium clang for a $(uname -m) Mac host (Mac_arm64 only)" >&2
      exit 2
    fi
    CLANG_URL="$CLANG_BUCKET/Mac_arm64/${CLANG_PACKAGE}.tar.xz"
    CLANG_SHA256="772d4f10a254cad33ede3f1e4443f3b7f7acc6cb942c2f914dcd4781342319a4"
    CLANG_NAME="mac-arm64-$CLANG_PACKAGE"
    CLANG_TOOL="bin/clang++"
    ;;
  *)
    echo "fetch-libwebrtc: no pinned archive for platform '$PLATFORM'" >&2
    exit 2
    ;;
esac
LIBCXX_MANIFEST="08b398170415a6841aa54dc9aab5622f5eac82ff59492c20c11e79242c52c2db"
LIBCXXABI_MANIFEST="a256557a6020ca32b0ec689ec9c957299965a2a97c032f853062c1c0431962fb"
CONFIG_SITE_SHA256="8ea40a85f68cb137df02259067eefd7c09e72984573c11a966d0fe5c6d6e6a96"
ASSERTION_HANDLER_SHA256="6f9934bea04c9e23f264a82725925354274af6ca2651a1056a737f96a73d0193"

CACHE="${CLEONA_WEBRTC_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/cleona-webrtc}"
BASE="$CACHE/$RELEASE"
WEBRTC_DIR="$BASE/${WEBRTC_ASSET%.tar.gz}"
WEBRTC_DIR="${WEBRTC_DIR%.zip}"
CLANG_DIR="$BASE/$CLANG_NAME"
# Git for Windows (MSYS): its tar has no zip reader, so every archive is
# unpacked by cmake there; paths handed to CMake are printed as C:/… .
MSYS=0
case "$(uname -s)" in MINGW*|MSYS*) MSYS=1 ;; esac
LIBCXX_DIR="$BASE/libcxx-$LIBCXX_COMMIT"
LIBCXXABI_DIR="$BASE/libcxxabi-$LIBCXXABI_COMMIT"
CONFIG_DIR="$BASE/buildtools-libcxx-$BUILDTOOLS_COMMIT"

log() { if [ "$PRINT" = 1 ]; then echo "$*" >&2; else echo "$*"; fi; }
fail() { echo "fetch-libwebrtc: $*" >&2; exit 1; }

# SHA-256 tool: GNU sha256sum (Linux, Git for Windows), else the shasum of
# macOS — both print "<hash>  <name>", so the manifest lines are identical.
if command -v sha256sum >/dev/null 2>&1; then
  SHA256=(sha256sum)
else
  SHA256=(shasum -a 256)
fi
sha256_of() { "${SHA256[@]}" "$@" | cut -d' ' -f1; }

# verified <dir> <pin> — the part is complete and was checked against <pin>.
verified() { [ -f "$1/.verified" ] && [ "$(cat "$1/.verified")" = "$2" ]; }

# manifest <dir> — SHA-256 over `sha256sum` of every file, sorted by path.
# The order is byte order (LC_ALL=C): `sort` follows the locale otherwise, and
# the same tree gave three manifests (C, de_DE.UTF-8, MSYS on the Windows build
# VM — S462, CONTENT MISMATCH for libcxx include.tar.gz on Windows). The pins
# below were computed in byte order.
# The list lines are normalised to the text form "<hash>  <path>": coreutils
# under MSYS (Git for Windows) write the binary-mode marker "<hash> *<path>"
# by default, which gave the Windows build VM a different manifest of the same
# tree (S462, measured: the marker alone turns 08b398… into 0e946f…).
manifest() {
  (cd "$1" && find . -type f ! -name .verified -print0 | LC_ALL=C sort -z \
     | xargs -0 "${SHA256[@]}" | sed 's/^\([0-9a-f]*\) \*/\1  /' | sha256_of)
}

mkdir -p "$BASE"
WORK="$(mktemp -d "$BASE/.fetch.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# fetch_archive <url> <sha256> <dest> <inner dir or ''> <tar flag>
fetch_archive() {
  local url="$1" sha="$2" dest="$3" inner="$4" flag="$5" got part
  verified "$dest" "$sha" && return 0
  part="$WORK/$(basename "$dest")"
  mkdir "$part" "$part.x"
  log "fetch-libwebrtc: loading $url"
  curl -fsSL --retry 3 --proto '=https' -o "$part/archive" "$url"
  got="$(sha256_of "$part/archive")"
  [ "$got" = "$sha" ] || fail "SHA-256 MISMATCH for $url: expected $sha, got $got"
  if [ "$flag" = zip ] || [ "$MSYS" = 1 ]; then
    # libarchive inside cmake reads zip, gzip and xz alike.
    (cd "$part.x" && "${CLEONA_CMAKE:-cmake}" -E tar xf "$part/archive")
  else
    tar "-x${flag}f" "$part/archive" -C "$part.x" --no-same-owner
  fi
  rm -f "$part/archive"
  rm -rf "$dest"
  mv "$part.x${inner:+/$inner}" "$dest"
  echo "$sha" > "$dest/.verified"
  log "fetch-libwebrtc: verified ($sha) -> $dest"
}

# fetch_tree <url of a .tar.gz of a tree> <manifest pin> <dest>
fetch_tree() {
  local url="$1" pin="$2" dest="$3" got part
  verified "$dest" "$pin" && return 0
  part="$WORK/$(basename "$dest")"
  mkdir "$part"
  log "fetch-libwebrtc: loading $url"
  curl -fsSL --retry 3 --proto '=https' "$url" | tar -xz -C "$part" --no-same-owner
  got="$(manifest "$part")"
  [ "$got" = "$pin" ] || fail "CONTENT MISMATCH for $url: expected $pin, got $got"
  rm -rf "$dest"
  mv "$part" "$dest"
  echo "$pin" > "$dest/.verified"
  log "fetch-libwebrtc: verified (content $pin) -> $dest"
}

# fetch_file <gitiles url> <sha256> <dest file> — gitiles serves base64.
fetch_file() {
  local url="$1" sha="$2" dest="$3" got
  if [ -f "$dest" ] && [ "$(sha256_of "$dest")" = "$sha" ]; then
    return 0
  fi
  curl -fsSL --retry 3 --proto '=https' "$url?format=TEXT" | base64 -d > "$WORK/file"
  got="$(sha256_of "$WORK/file")"
  [ "$got" = "$sha" ] || fail "SHA-256 MISMATCH for $url: expected $sha, got $got"
  mv "$WORK/file" "$dest"
}

GH="https://github.com/shiguredo-webrtc-build/webrtc-build/releases/download/$RELEASE"
GS="https://chromium.googlesource.com"

case "$WEBRTC_ASSET" in *.zip) WEBRTC_FLAG=zip ;; *) WEBRTC_FLAG=z ;; esac
fetch_archive "$GH/$WEBRTC_ASSET" "$WEBRTC_SHA256" "$WEBRTC_DIR" webrtc "$WEBRTC_FLAG"
[ -f "$WEBRTC_DIR/$WEBRTC_LIB" ] || fail "archive layout unexpected (no $WEBRTC_LIB)"
# The commits below are those the archive names itself; a different archive
# under the same pin cannot exist (SHA-256), this only guards the script —
# and binds every platform's archive to the one set of headers loaded below.
# The Windows archive writes VERSIONS with CRLF (measured S462).
versions_has() { tr -d '\r' < "$WEBRTC_DIR/VERSIONS" | grep -qx "$1"; }
versions_has "WEBRTC_COMMIT=$WEBRTC_COMMIT" || fail "VERSIONS: webrtc commit differs"
versions_has "WEBRTC_SRC_THIRD_PARTY_LIBCXX_SRC_COMMIT=$LIBCXX_COMMIT" || fail "VERSIONS: libc++ commit differs"
versions_has "WEBRTC_SRC_THIRD_PARTY_LIBCXXABI_SRC_COMMIT=$LIBCXXABI_COMMIT" || fail "VERSIONS: libc++abi commit differs"
versions_has "WEBRTC_SRC_BUILDTOOLS_COMMIT=$BUILDTOOLS_COMMIT" || fail "VERSIONS: buildtools commit differs"

fetch_archive "$CLANG_URL" "$CLANG_SHA256" "$CLANG_DIR" "" J
[ -f "$CLANG_DIR/$CLANG_TOOL" ] || fail "clang package layout unexpected (no $CLANG_TOOL)"

fetch_tree "$GS/external/github.com/llvm/llvm-project/libcxx.git/+archive/$LIBCXX_COMMIT/include.tar.gz" \
  "$LIBCXX_MANIFEST" "$LIBCXX_DIR"
fetch_tree "$GS/external/github.com/llvm/llvm-project/libcxxabi.git/+archive/$LIBCXXABI_COMMIT/include.tar.gz" \
  "$LIBCXXABI_MANIFEST" "$LIBCXXABI_DIR"

mkdir -p "$CONFIG_DIR"
fetch_file "$GS/chromium/src/buildtools/+/$BUILDTOOLS_COMMIT/third_party/libc++/__config_site" \
  "$CONFIG_SITE_SHA256" "$CONFIG_DIR/__config_site"
fetch_file "$GS/chromium/src/buildtools/+/$BUILDTOOLS_COMMIT/third_party/libc++/__assertion_handler" \
  "$ASSERTION_HANDLER_SHA256" "$CONFIG_DIR/__assertion_handler"

log "fetch-libwebrtc: $RELEASE complete and verified ($BASE)"

if [ "$PRINT" = 1 ]; then
  # CMake on Windows reads C:/… paths, not the /c/… of the MSYS bash.
  out_path() { if [ "$MSYS" = 1 ]; then cygpath -m "$1"; else echo "$1"; fi; }
  echo "WEBRTC_ROOT=$(out_path "$WEBRTC_DIR")"
  echo "WEBRTC_LIB=$(out_path "$WEBRTC_DIR/$WEBRTC_LIB")"
  echo "CLANG_ROOT=$(out_path "$CLANG_DIR")"
  echo "LIBCXX_INCLUDE=$(out_path "$LIBCXX_DIR")"
  echo "LIBCXXABI_INCLUDE=$(out_path "$LIBCXXABI_DIR")"
  echo "LIBCXX_CONFIG=$(out_path "$CONFIG_DIR")"
fi
