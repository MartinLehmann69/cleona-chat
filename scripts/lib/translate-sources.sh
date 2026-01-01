#!/usr/bin/env bash
# translate-sources.sh — fetch, verify and prepare the third-party sources of
# libcleona_translate (native/cleona_translate/, v4_2 §21.7a, D-64). Meant for
# sourcing by scripts/build-android-libs.sh, scripts/build-ios-libs.sh,
# scripts/build-macos-libs.sh and scripts/build-translate-linux.sh.
#
# Nothing of Bergamot or CLD2 is vendored into this repository. Every build
# fetches the exact pinned state and refuses to continue if anything differs:
#   - git sources by commit id (`git fetch --depth 1 origin <commit>`), then
#     `git rev-parse HEAD` must equal the pin; a commit id is the hash of the
#     whole tree, so this is the checksum of the source;
#   - every submodule pin below must equal the gitlink its parent repository
#     records at the pinned commit (`git ls-tree`), so a pin cannot drift
#     away from what upstream built and tested together;
#   - the PCRE2 release tarball by SHA-256 (ssplit-cpp would otherwise
#     download it at configure time without any checksum,
#     ssplit-cpp/cmake/FindPCRE2.cmake).
# A fresh checkout every time: a reused tree could carry edits of an earlier
# run, and an artefact must demonstrably originate from its own sources
# (docs/PUBLISHING.md §9.3a). By default the objects behind that checkout
# come from the network as well.
#
# Object store, lab builds only (S466): with CLEONA_TRANSLATE_SOURCE_CACHE set
# to an absolute directory outside every git work tree (scripts/vm/vm-deploy.sh
# sets ~/.cache/cleona-translate-src for its `flutter build linux`), the pinned
# commits are kept there, one bare repository per source URL holding only
# refs/pins/<commit>, plus the PCRE2 tarball under its SHA-256. This is the
# kind of cache §9.3a allows — additive and immutable downloads, never a
# directory anything is built in:
#   - the store holds git objects, never a work tree; every build still
#     checks out fresh into its own work directory, fetching from the store
#     over file:// (index-pack recomputes the id of every object it copies,
#     so altered content cannot pass under a valid id), then verifies HEAD and
#     the gitlinks as above and applies the build edits anew;
#   - a commit missing in the store is fetched from the network into it
#     (additive); a store whose pin ref names another commit, that is no
#     repository, or that a copy out of it fails on is discarded and fetched
#     again — never used silently; a cached tarball with another SHA-256 is
#     discarded the same way;
#   - every submodule of the translations checkout, recursively, is checked
#     out from the store at the gitlink its parent records and registered,
#     so marian-fork's own `git submodule update --init --recursive
#     --no-fetch` finds them in place and fetches nothing (see "Submodules"
#     below); `git submodule status --recursive` must then show none
#     uninitialized or off its gitlink, else the build stops;
#   - the store is filled one source per call with
#     `scripts/build-translate-linux.sh --fill-cache [source]`;
#   - release paths never set the variable (scripts/release-build.sh, CI,
#     scripts/build-*-libs.sh): §9.3a "release runs build without a cache".
# Unset or empty: everything as before, nothing is written outside the work
# directory. Self-test: scripts/test-translate-source-cache.sh.
#
# Build edits applied after the fetch (code of this repository, run at build
# time, each one verified with grep -c; a miss aborts the build):
#   B-1(a)  pathie-cpp without iconv/nl_langinfo/glob on Android. Bionic has
#           iconv_open and glob from API 28 and nl_langinfo from API 26; Cleona
#           keeps minSdk 24 (owner S457 E-17 "Ü2 … Dann a"). Android file names
#           are UTF-8, and Marian never calls Path::glob
#           (S407-BERGAMOT-PROBE.md §3.2 B-1). Guarded by __ANDROID__, so the
#           same tree builds unchanged everywhere else.
#   PCRE2   JIT off. iOS gives apps no executable memory; ssplit ignores the
#           result of pcre2_jit_compile (ssplit/regex.cpp) and would rely on
#           PCRE2's interpreter fallback there anyway. Switching JIT off on
#           every platform keeps one sentence splitter everywhere — the
#           interpreter is also what Firefox's WASM engine runs.
# B-2 (ARM switches) is not a source edit; it lives in
# native/cleona_translate/CMakeLists.txt.
#
# Pins: S407-BERGAMOT-PROBE.md §2 (mozilla/translations 69455aca, v0.6.0, the
# state built and measured on Linux, Android x86_64/arm64 and the Pixel 8 Pro);
# CLD2 at the last commit of CLD2Owners/cld2 (S457). Changing a pin means a
# new probe of that state, not just a new number.
#
# Portable bash 3.2 (the macOS runner): no associative arrays, no mapfile,
# awk instead of GNU-only sed options.

TRANSLATE_BERGAMOT_REPO="https://github.com/mozilla/translations.git"
TRANSLATE_BERGAMOT_COMMIT="69455acaecbe8650cdba988dbcf7c10ca20e7c48"

# "<path below the translations checkout> <url> <commit>"
TRANSLATE_BERGAMOT_SUBMODULES=(
    "inference/3rd_party/ssplit-cpp https://github.com/browsermt/ssplit-cpp.git a311f9865ade34db1e8e080e6cc146f55dafb067"
    "inference/marian-fork/src/3rd_party/sentencepiece https://github.com/browsermt/sentencepiece.git ae41b7740d7006596bb9257e83340b2620db9d00"
    "inference/marian-fork/src/3rd_party/intgemm https://github.com/kpu/intgemm.git f7401513da71758dacce52fed1c7855549abee59"
    "inference/marian-fork/src/3rd_party/onnxjs https://github.com/browsermt/onnxjs.git 924924b08e9596b41aeebada4a172f026be95f5a"
    "inference/marian-fork/src/3rd_party/ruy https://github.com/google/ruy.git 2d950b3bfa7ebfbe7a97ecb44b1cc4da5ac1d6f0"
    "inference/marian-fork/src/3rd_party/simd_utils https://github.com/browsermt/simd_utils.git d0793d86aea9036a5bc77b9ca7791dff024168ca"
)
# Nested: "<parent path> <path below parent> <url> <commit>"
TRANSLATE_BERGAMOT_NESTED=(
    "inference/marian-fork/src/3rd_party/ruy third_party/cpuinfo https://github.com/pytorch/cpuinfo.git 5916273f79a21551890fd3d56fc5375a78d1598d"
    "inference/marian-fork/src/3rd_party/onnxjs deps/eigen https://github.com/abhi-agg/eigen-git-mirror.git fff37f4ca0397af9ed7e04f3bd6b893a1ea2b08e"
)

TRANSLATE_PCRE2_VERSION="10.39"
TRANSLATE_PCRE2_URL="https://github.com/PhilipHazel/pcre2/releases/download/pcre2-${TRANSLATE_PCRE2_VERSION}/pcre2-${TRANSLATE_PCRE2_VERSION}.tar.gz"
# SHA-256 of the release asset (2 309 964 bytes), computed 07.12.2026 from the
# download stream; the release page publishes no digest, only a GPG signature
# (.sig), which this script does not check.
TRANSLATE_PCRE2_SHA256="0781bd2536ef5279b1943471fdcdbd9961a2845e1d2c9ad849b9bd98ba1a9bd4"

TRANSLATE_CLD2_REPO="https://github.com/CLD2Owners/cld2.git"
TRANSLATE_CLD2_COMMIT="b56fa78a2fe44ac2851bae5bf4f4693a0644da7b"

_translate_fail() {
    echo "ERROR (translate sources): $*" >&2
    exit 1
}

_translate_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

# Object store directory, set by translate_sources_fetch from
# CLEONA_TRANSLATE_SOURCE_CACHE; empty = no store (see header).
TRANSLATE_CACHE_DIR=""

# _translate_cache_setup <work dir>
# Validates CLEONA_TRANSLATE_SOURCE_CACHE and sets TRANSLATE_CACHE_DIR.
_translate_cache_setup() {
    local work="$1" cache="${CLEONA_TRANSLATE_SOURCE_CACHE:-}"
    TRANSLATE_CACHE_DIR=""
    [ -n "$cache" ] || return 0
    case "$cache" in
        /*) ;;
        *) _translate_fail "CLEONA_TRANSLATE_SOURCE_CACHE must be an absolute path, got '$cache'" ;;
    esac
    case "$cache/" in
        "$work"/*) _translate_fail "CLEONA_TRANSLATE_SOURCE_CACHE ($cache) lies inside the work directory $work" ;;
    esac
    mkdir -p "$cache/git" "$cache/pcre2" \
        || _translate_fail "cannot create the object store $cache"
    # Outside every work tree, so neither build/ nor a checkout ever holds it.
    if [ "$(git -C "$cache" rev-parse --is-inside-work-tree 2>/dev/null || true)" = "true" ]; then
        _translate_fail "CLEONA_TRANSLATE_SOURCE_CACHE ($cache) lies inside a git work tree"
    fi
    TRANSLATE_CACHE_DIR="$cache"
    echo "  object store $cache (CLEONA_TRANSLATE_SOURCE_CACHE, lab build)"
}

# _translate_store_path <url> — the bare repository of <url> in the store.
_translate_store_path() {
    printf '%s/git/%s\n' "$TRANSLATE_CACHE_DIR" "$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"
}

# _translate_store_pin <store> <commit> — the commit refs/pins/<commit> names,
# empty when the ref is missing or the store is no repository. --git-dir, so
# git never walks up into a surrounding repository.
_translate_store_pin() {
    git --git-dir="$1" rev-parse -q --verify "refs/pins/$2^{commit}" 2>/dev/null || true
}

# _translate_store_ensure <url> <commit>
# Sets _TRANSLATE_STORE to the bare repository for <url> and makes sure its
# refs/pins/<commit> names exactly <commit>, fetching from the network only
# when it does not.
_translate_store_ensure() {
    local url="$1" commit="$2" store got
    store="$(_translate_store_path "$url")"
    _TRANSLATE_STORE="$store"
    if [ -d "$store" ]; then
        if ! git --git-dir="$store" rev-parse --git-dir >/dev/null 2>&1; then
            echo "    object store $store is no repository — discarded"
            rm -rf "$store"
        else
            got="$(_translate_store_pin "$store" "$commit")"
            if [ "$got" = "$commit" ]; then
                return 0
            fi
            if [ -n "$got" ]; then
                echo "    object store $store: refs/pins/$commit names $got — discarded"
                rm -rf "$store"
            fi
        fi
    fi
    if [ ! -d "$store" ]; then
        git init -q --bare "$store" || _translate_fail "cannot create the object store $store"
    fi
    echo "    fetch $url @ ${commit:0:8} from the network into the object store"
    git --git-dir="$store" fetch -q --no-tags --depth 1 "$url" "+$commit:refs/pins/$commit" \
        || _translate_fail "fetch of $url @ $commit into the object store failed"
    got="$(_translate_store_pin "$store" "$commit")"
    [ "$got" = "$commit" ] \
        || _translate_fail "object store $store: refs/pins/$commit names '${got:-nothing}' after the fetch"
}

# _translate_fetch_from_store <dir> <url> <commit>
# Copies the pinned commit from the object store into the fresh repository
# <dir> (no alternates: the work repository owns its objects, and the copy
# goes through index-pack, which recomputes every object id). A store the
# copy fails on is discarded and fetched again once.
_translate_fetch_from_store() {
    local dir="$1" url="$2" commit="$3"
    _translate_store_ensure "$url" "$commit"
    if git -C "$dir" fetch -q --no-tags --depth 1 "file://$_TRANSLATE_STORE" "refs/pins/$commit"; then
        return 0
    fi
    echo "    object store $_TRANSLATE_STORE unusable for $commit — discarded"
    rm -rf "$_TRANSLATE_STORE"
    _translate_store_ensure "$url" "$commit"
    git -C "$dir" fetch -q --no-tags --depth 1 "file://$_TRANSLATE_STORE" "refs/pins/$commit" \
        || _translate_fail "fetch of $url @ $commit from the object store failed"
}

# _translate_fetch_commit <dir> <url> <commit> [sparse path]
_translate_fetch_commit() {
    local dir="$1" url="$2" commit="$3" sparse="${4:-}"
    rm -rf "$dir"
    mkdir -p "$dir"
    git -C "$dir" init -q
    git -C "$dir" remote add origin "$url"
    if [ -n "$sparse" ]; then
        # Cone-mode sparse checkout written directly: `git sparse-checkout set`
        # wants a HEAD, and before the fetch there is none.
        git -C "$dir" config core.sparseCheckout true
        git -C "$dir" config core.sparseCheckoutCone true
        printf '/*\n!/*/\n/%s/\n' "$sparse" > "$dir/.git/info/sparse-checkout"
    fi
    if [ -n "$TRANSLATE_CACHE_DIR" ]; then
        # The store keeps whole commits (no blob filter: a partial store could
        # not serve the blobs a sparse checkout asks for later).
        _translate_fetch_from_store "$dir" "$url" "$commit"
    elif [ -n "$sparse" ]; then
        git -C "$dir" fetch -q --depth 1 --filter=blob:none origin "$commit" \
            || _translate_fail "fetch of $url @ $commit failed"
    else
        git -C "$dir" fetch -q --depth 1 origin "$commit" \
            || _translate_fail "fetch of $url @ $commit failed"
    fi
    git -C "$dir" -c advice.detachedHead=false checkout -q FETCH_HEAD \
        || _translate_fail "checkout of $url @ $commit failed"
    local head
    head="$(git -C "$dir" rev-parse HEAD)"
    [ "$head" = "$commit" ] || _translate_fail "$url: HEAD is $head, pinned $commit"
}

# _translate_check_gitlink <parent repo dir> <path below parent> <commit>
_translate_check_gitlink() {
    local parent="$1" path="$2" commit="$3" recorded
    recorded="$(git -C "$parent" ls-tree HEAD -- "$path" | awk '$2 == "commit" { print $3 }')"
    [ "$recorded" = "$commit" ] \
        || _translate_fail "$parent records ${recorded:-nothing} for $path, pinned $commit"
}

# _translate_count <file> <marker> <expected count>
_translate_count() {
    local n
    n="$(grep -c -- "$2" "$1" || true)"
    [ "$n" = "$3" ] || _translate_fail "edit check: $1 has $n line(s) with '$2', expected $3"
}

_translate_awk_in_place() {
    local file="$1"; shift
    awk "$@" "$file" > "$file.cleona-edit" || _translate_fail "awk on $file failed"
    mv "$file.cleona-edit" "$file"
}

# B-1(a), see header.
_translate_edit_pathie() {
    local dir="$1/inference/marian-fork/src/3rd_party/pathie-cpp/src"
    local pathie="$dir/pathie.cpp" path="$dir/path.cpp"
    [ -f "$pathie" ] && [ -f "$path" ] || _translate_fail "pathie-cpp sources not found under $dir"
    _translate_count "$pathie" "cleona-b1a" 0
    _translate_count "$path" "cleona-b1a" 0

    # 1. nl_langinfo: treat Android like Apple (file names are UTF-8).
    _translate_awk_in_place "$pathie" \
        -v old='#if defined(__APPLE__) || defined(PATHIE_ASSUME_UTF8_ON_UNIX)' \
        -v new='#if defined(__APPLE__) || defined(__ANDROID__) || defined(PATHIE_ASSUME_UTF8_ON_UNIX) // cleona-b1a' \
        '$0 == old { print new; next } { print }'
    _translate_count "$pathie" "cleona-b1a" 2

    # 2. iconv: on Android convert_encodings() is never reached (both callers
    #    return early for UTF-8 after edit 1); compile a stub instead of the
    #    iconv body.
    _translate_awk_in_place "$pathie" \
        -v start='std::string Pathie::convert_encodings(' \
        -v stub='#if defined(__ANDROID__) // cleona-b1a: iconv is API 28+, see scripts/lib/translate-sources.sh\nstd::string Pathie::convert_encodings(const char*, const char*, const std::string&)\n{\n  throw Pathie::ErrnoError(ENOSYS);\n}\n#else' \
        'index($0, start) == 1 && !done { print stub; print; infn = 1; next }
         infn && $0 == "}" { print; print "#endif // cleona-b1a"; infn = 0; done = 1; next }
         { print }'
    _translate_count "$pathie" "cleona-b1a" 4

    # 3. glob/globfree (API 28+): Path::glob throws on Android.
    _translate_awk_in_place "$path" \
        -v sig='std::vector<Path> Path::glob(const std::string& pattern, int flags' \
        -v repl='#if defined(__ANDROID__) // cleona-b1a: glob is API 28+, Marian never calls Path::glob\n  (void)pattern;\n  throw Pathie::ErrnoError(ENOSYS);\n#elif defined(_PATHIE_UNIX)' \
        'index($0, sig) == 1 { infn = 1 }
         infn && $0 == "#if defined(_PATHIE_UNIX)" { print repl; infn = 0; next }
         { print }'
    _translate_count "$path" "cleona-b1a" 1
}

# PCRE2 JIT off, see header.
_translate_edit_pcre2_jit() {
    local find="$1/inference/3rd_party/ssplit-cpp/cmake/FindPCRE2.cmake"
    [ -f "$find" ] || _translate_fail "$find not found"
    _translate_count "$find" "cleona-pcre2-nojit" 0
    _translate_awk_in_place "$find" \
        -v old='    set(PCRE2_JIT_OPTION  "-DPCRE2_SUPPORT_JIT=ON")' \
        -v new='    set(PCRE2_JIT_OPTION  "-DPCRE2_SUPPORT_JIT=OFF") # cleona-pcre2-nojit' \
        '$0 == old { print new; next } { print }'
    _translate_count "$find" "cleona-pcre2-nojit" 1
    _translate_count "$find" "PCRE2_SUPPORT_JIT=ON" 0
}

# _translate_store_pcre2 — the PCRE2 tarball in the object store under its
# pinned SHA-256, checked before it enters the store and again at every use;
# sets _TRANSLATE_PCRE2_TARBALL.
_translate_store_pcre2() {
    local tarball got
    tarball="$TRANSLATE_CACHE_DIR/pcre2/pcre2-${TRANSLATE_PCRE2_VERSION}-${TRANSLATE_PCRE2_SHA256}.tar.gz"
    _TRANSLATE_PCRE2_TARBALL="$tarball"
    if [ -f "$tarball" ] && [ "$(_translate_sha256 "$tarball")" != "$TRANSLATE_PCRE2_SHA256" ]; then
        echo "    cached $tarball has another SHA-256 — discarded"
        rm -f "$tarball"
    fi
    if [ ! -f "$tarball" ]; then
        echo "    download PCRE2 ${TRANSLATE_PCRE2_VERSION} into the object store"
        rm -f "$tarball.part"
        curl -sSfL --retry 3 -o "$tarball.part" "$TRANSLATE_PCRE2_URL" \
            || { rm -f "$tarball.part"; _translate_fail "download of $TRANSLATE_PCRE2_URL failed"; }
        got="$(_translate_sha256 "$tarball.part")"
        [ "$got" = "$TRANSLATE_PCRE2_SHA256" ] \
            || { rm -f "$tarball.part"; _translate_fail "PCRE2 tarball SHA-256 $got, pinned $TRANSLATE_PCRE2_SHA256"; }
        mv "$tarball.part" "$tarball" || _translate_fail "cannot store $tarball"
    fi
}

# PCRE2 tarball into the place where FindPCRE2.cmake skips its own download
# (it checks for <ssplit>/src/3rd-party/pcre2-<version>/configure).
_translate_fetch_pcre2() {
    local third="$1/inference/3rd_party/ssplit-cpp/src/3rd-party"
    local tarball="$third/pcre2-${TRANSLATE_PCRE2_VERSION}.tar.gz"
    mkdir -p "$third"
    local got
    if [ -n "$TRANSLATE_CACHE_DIR" ]; then
        _translate_store_pcre2
        tarball="$_TRANSLATE_PCRE2_TARBALL"
    else
        curl -sSfL --retry 3 -o "$tarball" "$TRANSLATE_PCRE2_URL" \
            || _translate_fail "download of $TRANSLATE_PCRE2_URL failed"
    fi
    got="$(_translate_sha256 "$tarball")"
    [ "$got" = "$TRANSLATE_PCRE2_SHA256" ] \
        || _translate_fail "PCRE2 tarball SHA-256 $got, pinned $TRANSLATE_PCRE2_SHA256"
    tar -xzf "$tarball" -C "$third" || _translate_fail "unpacking $tarball failed"
    [ -n "$TRANSLATE_CACHE_DIR" ] || rm -f "$tarball"
    [ -f "$third/pcre2-${TRANSLATE_PCRE2_VERSION}/configure" ] \
        || _translate_fail "PCRE2 tarball did not unpack to pcre2-${TRANSLATE_PCRE2_VERSION}/"
}

# ── Submodules of the translations checkout (object store only) ──────────
# marian-fork/CMakeLists.txt (pinned upstream code) runs, unconditionally at
# every configure,
#   execute_process(COMMAND git submodule update --init --recursive --no-fetch
#                   WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR})
# over the whole translations checkout. With --no-fetch it fetches nothing
# for a submodule that is checked out at the commit its parent records; it
# clones every submodule that is not (git-submodule(1), "update" and
# "--no-fetch"; build log of 15.12.2026: the pinned submodules above were
# only registered, the 23 others cloned). With the object store set, the
# fetch below therefore checks out every submodule, recursively, from the
# store at the commit its parent records as gitlink, and registers it, so
# that call finds everything in place. Without the store nothing changes.

# _translate_pinned_url <key> — the URL the pinned lists above give for the
# submodule path <key> below the translations checkout; empty when unpinned.
_translate_pinned_url() {
    local key="$1" entry path url commit parent sub
    for entry in "${TRANSLATE_BERGAMOT_SUBMODULES[@]}"; do
        read -r path url commit <<< "$entry"
        if [ "$path" = "$key" ]; then echo "$url"; return 0; fi
    done
    for entry in "${TRANSLATE_BERGAMOT_NESTED[@]}"; do
        read -r parent sub url commit <<< "$entry"
        if [ "$parent/$sub" = "$key" ]; then echo "$url"; return 0; fi
    done
    return 0
}

# _translate_gitlinks <git dir> <rev>
# One line "<path> <commit> <name> <url>" per gitlink of <rev>, name and URL
# from the .gitmodules of the same <rev>. Returns 1 for a gitlink without a
# .gitmodules entry or URL, and for a relative URL (none in the pinned state).
_translate_gitlinks() {
    local gd="$1" rev="$2" tree names type sha path key name url
    tree="$(git --git-dir="$gd" ls-tree -r "$rev")" || return 1
    names="$(git --git-dir="$gd" config --blob "$rev:.gitmodules" --get-regexp '^submodule\..*\.path$' 2>/dev/null || true)"
    while read -r _ type sha path; do
        [ "$type" = "commit" ] || continue
        key="$(printf '%s\n' "$names" | awk -v p="$path" '$2 == p { print $1; exit }')"
        if [ -z "$key" ]; then
            echo "ERROR (translate sources): $gd @ $rev: no .gitmodules entry for gitlink $path" >&2
            return 1
        fi
        name="${key#submodule.}"
        name="${name%.path}"
        url="$(git --git-dir="$gd" config --blob "$rev:.gitmodules" --get "submodule.$name.url" 2>/dev/null || true)"
        case "$url" in
            ""|./*|../*)
                echo "ERROR (translate sources): $gd @ $rev: submodule $path has URL '$url' (missing or relative)" >&2
                return 1 ;;
        esac
        printf '%s %s %s %s\n' "$path" "$sha" "$name" "$url"
    done <<< "$tree"
}

# _translate_init_submodules <repo dir> <key prefix>
# Registers every submodule of <repo> (submodule.<name>.url, as
# `git submodule init` would) and checks it out from the store at its
# gitlink, then recurses into it. A submodule already checked out at its
# gitlink (the pinned lists) is kept.
_translate_init_submodules() {
    local repo="$1" prefix="$2" lines path commit name url key fetch_url sub
    lines="$(_translate_gitlinks "$repo/.git" HEAD)" \
        || _translate_fail "cannot list the submodules of $repo"
    while read -r path commit name url <&3; do
        [ -n "$path" ] || continue
        key="$prefix$path"
        fetch_url="$(_translate_pinned_url "$key")"
        [ -n "$fetch_url" ] || fetch_url="$url"
        git -C "$repo" config "submodule.$name.url" "$url" \
            || _translate_fail "cannot register submodule $key"
        sub="$repo/$path"
        if [ ! -e "$sub/.git" ] || [ "$(git -C "$sub" rev-parse HEAD 2>/dev/null)" != "$commit" ]; then
            echo "  fetch $key @ ${commit:0:8} (submodule)"
            _translate_fetch_commit "$sub" "$fetch_url" "$commit"
        fi
        _translate_init_submodules "$sub" "$key/"
    done 3<<< "$lines"
}

# _translate_check_submodule_status <top> — every submodule, recursively,
# initialized and at its gitlink: no line of `git submodule status
# --recursive` starts with '-', '+' or 'U'. Fails closed.
_translate_check_submodule_status() {
    local top="$1" st bad
    st="$(git -C "$top" submodule status --recursive 2>&1)" \
        || _translate_fail "git submodule status failed in $top: $st"
    bad="$(printf '%s\n' "$st" | grep -v '^ ' | grep -v '^$' || true)"
    [ -z "$bad" ] || _translate_fail "submodules not ready, marian-fork would fetch them:
$bad"
    echo "  $(printf '%s\n' "$st" | grep -c '^ ') submodules checked out at their gitlinks"
}

# ── Filling the object store, one source per call ────────────────────────
# _translate_store_walk <url> <commit> <key prefix>
# "<key> <url> <commit> <cached|missing>" for each submodule of <commit>
# (which must be in the store), recursing into the cached ones.
_translate_store_walk() {
    local lines path commit name url key fetch_url
    lines="$(_translate_gitlinks "$(_translate_store_path "$1")" "$2")" || return 1
    while read -r path commit name url <&3; do
        [ -n "$path" ] || continue
        key="$3$path"
        fetch_url="$(_translate_pinned_url "$key")"
        [ -n "$fetch_url" ] || fetch_url="$url"
        if [ "$(_translate_store_pin "$(_translate_store_path "$fetch_url")" "$commit")" = "$commit" ]; then
            echo "$key $fetch_url $commit cached"
            _translate_store_walk "$fetch_url" "$commit" "$key/" || return 1
        else
            echo "$key $fetch_url $commit missing"
        fi
    done 3<<< "$lines"
}

# _translate_store_entries — every source a lab build needs, in fill order;
# the submodules of a source appear once that source is in the store.
_translate_store_entries() {
    local state
    state=missing
    if [ "$(_translate_store_pin "$(_translate_store_path "$TRANSLATE_BERGAMOT_REPO")" "$TRANSLATE_BERGAMOT_COMMIT")" = "$TRANSLATE_BERGAMOT_COMMIT" ]; then
        state=cached
    fi
    echo "translations $TRANSLATE_BERGAMOT_REPO $TRANSLATE_BERGAMOT_COMMIT $state"
    if [ "$state" = cached ]; then
        _translate_store_walk "$TRANSLATE_BERGAMOT_REPO" "$TRANSLATE_BERGAMOT_COMMIT" "" || return 1
    fi
    state=missing
    if [ "$(_translate_store_pin "$(_translate_store_path "$TRANSLATE_CLD2_REPO")" "$TRANSLATE_CLD2_COMMIT")" = "$TRANSLATE_CLD2_COMMIT" ]; then
        state=cached
    fi
    echo "cld2 $TRANSLATE_CLD2_REPO $TRANSLATE_CLD2_COMMIT $state"
    state=missing
    local tarball="$TRANSLATE_CACHE_DIR/pcre2/pcre2-${TRANSLATE_PCRE2_VERSION}-${TRANSLATE_PCRE2_SHA256}.tar.gz"
    if [ -f "$tarball" ] && [ "$(_translate_sha256 "$tarball")" = "$TRANSLATE_PCRE2_SHA256" ]; then
        state=cached
    fi
    echo "pcre2 $TRANSLATE_PCRE2_URL $TRANSLATE_PCRE2_SHA256 $state"
}

# translate_sources_fill <guard dir> [source]
# Object store set by CLEONA_TRANSLATE_SOURCE_CACHE (must not lie below
# <guard dir>). Without [source]: lists every source with its state. With
# it: puts exactly that one source into the store (one network fetch).
translate_sources_fill() {
    local guard="$1" want="${2:-}" entries line key url commit state
    [ -n "${CLEONA_TRANSLATE_SOURCE_CACHE:-}" ] \
        || _translate_fail "translate_sources_fill needs CLEONA_TRANSLATE_SOURCE_CACHE"
    _translate_cache_setup "$guard"
    entries="$(_translate_store_entries)" || _translate_fail "cannot read the object store"
    if [ -z "$want" ]; then
        printf '%s\n' "$entries" | awk '{ printf "  %-8s %s @ %s\n", $4, $1, substr($3, 1, 12) }'
        echo "  $(printf '%s\n' "$entries" | grep -c ' missing$') missing; fill one per call with its name" \
             "(the submodules of a source are listed once it is filled)"
        return 0
    fi
    line="$(printf '%s\n' "$entries" | awk -v k="$want" '$1 == k')"
    [ -n "$line" ] || _translate_fail "unknown source '$want' — list the sources first (its parent may be missing)"
    read -r key url commit state <<< "$line"
    if [ "$state" = cached ]; then
        echo "  $key is already in the object store"
        return 0
    fi
    if [ "$key" = pcre2 ]; then
        _translate_store_pcre2
    else
        _translate_store_ensure "$url" "$commit"
    fi
    echo "  $key now in the object store"
}

# translate_sources_fetch <work dir>
# Sets TRANSLATE_BERGAMOT_SRC (…/translations/inference) and
# TRANSLATE_CLD2_SRC (…/cld2) for the caller's cmake call.
translate_sources_fetch() {
    local work="$1"
    [ -n "$work" ] || _translate_fail "translate_sources_fetch needs a work directory"
    _translate_cache_setup "$work"
    local top="$work/translations"
    echo "  fetch mozilla/translations @ ${TRANSLATE_BERGAMOT_COMMIT:0:8} (inference/ only)"
    _translate_fetch_commit "$top" "$TRANSLATE_BERGAMOT_REPO" "$TRANSLATE_BERGAMOT_COMMIT" inference
    [ "$(cat "$top/inference/BERGAMOT_VERSION" 2>/dev/null)" = "v0.6.0" ] \
        || _translate_fail "inference/BERGAMOT_VERSION is not v0.6.0"

    local entry path url commit parent sub
    for entry in "${TRANSLATE_BERGAMOT_SUBMODULES[@]}"; do
        read -r path url commit <<< "$entry"
        _translate_check_gitlink "$top" "$path" "$commit"
        echo "  fetch $path @ ${commit:0:8}"
        _translate_fetch_commit "$top/$path" "$url" "$commit"
    done
    for entry in "${TRANSLATE_BERGAMOT_NESTED[@]}"; do
        read -r parent sub url commit <<< "$entry"
        _translate_check_gitlink "$top/$parent" "$sub" "$commit"
        echo "  fetch $parent/$sub @ ${commit:0:8}"
        _translate_fetch_commit "$top/$parent/$sub" "$url" "$commit"
    done

    echo "  fetch PCRE2 ${TRANSLATE_PCRE2_VERSION} (SHA-256 pinned)"
    _translate_fetch_pcre2 "$top"

    echo "  fetch CLD2 @ ${TRANSLATE_CLD2_COMMIT:0:8}"
    _translate_fetch_commit "$work/cld2" "$TRANSLATE_CLD2_REPO" "$TRANSLATE_CLD2_COMMIT"

    if [ -n "$TRANSLATE_CACHE_DIR" ]; then
        echo "  submodules of the translations checkout (marian-fork/CMakeLists.txt would clone them)"
        _translate_init_submodules "$top" ""
        _translate_check_submodule_status "$top"
    fi

    echo "  apply build edits (B-1(a) pathie-cpp, PCRE2 JIT off)"
    _translate_edit_pathie "$top"
    _translate_edit_pcre2_jit "$top"

    TRANSLATE_BERGAMOT_SRC="$top/inference"
    TRANSLATE_CLD2_SRC="$work/cld2"
    export TRANSLATE_BERGAMOT_SRC TRANSLATE_CLD2_SRC
}
