#!/usr/bin/env bash
# Quality gate: verifies every FFI symbol loaded via lookupFunction in Dart
# code is listed in the iOS exported symbols file.
# Without this, the iOS linker silently dead-strips unlisted symbols and the
# app crashes at runtime with "symbol not found" from dlsym().
#
# Usage: scripts/check_ios_exports.sh [--ci]
#   --ci  exit 1 on missing symbols (for CI / pre-commit)
#   default: prints warnings only

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXPORTS="$REPO_ROOT/ios/CleonaNative/cleona_exported_symbols.txt"
LIB_DIR="$REPO_ROOT/lib"

CI_MODE=0
[[ "${1:-}" == "--ci" ]] && CI_MODE=1

if [[ ! -f "$EXPORTS" ]]; then
  echo "ERROR: exports file not found: $EXPORTS"
  exit 1
fi

# Files that contain platform-specific FFI bindings NOT relevant for iOS.
# These load Win32 APIs, Linux GTK/appindicator, V4L2, or Windows-only shims.
#
# UPDATED 06.09.2026. The list named `native_udp_sender.dart` and
# `android_udp_sender.dart` — NEITHER exists on this line any more,
# they disappeared with the V3 teardown (`7f1b19b9`) together with `lib/core/network/`.
# Two dead names in a hand-maintained exclusion list
# are not harmless: they make the list look complete while
# the successor is missing. The successor is `native_send_path.dart`, the
# V4.1 carrier of `cleona_net` — WINDOWS-ONLY (v4_1 §27.3: the native
# send path of the data port is only used there). `cleona_net` is not built
# for iOS at all (`scripts/build-ios-libs.sh` does not know it), so its
# symbols CANNOT exist in the iOS image — exactly the case
# that EXCLUDE_PATTERN is there for, and not the case that
# OPTIONAL_SYMBOLS below rightly refuses.
#
# ADDED S403 (02.10.2026): `process_hardening.dart` binds `prctl` from the
# process's own libc — a LINUX system call wrapper (prctl(2)); iOS has no
# such function, and the file returns before the lookup on every platform
# but Linux (`Platform.isLinux`). The symbol cannot exist in the iOS image.
#
# ADDED S403 (02.10.2026): `libsecret_ffi.dart` binds libsecret-1.so.0 and
# libglib-2.0.so.0 for the Linux keyring store (S402-1). Both are Linux
# desktop libraries; neither is built into the iOS image, and the file is
# only reached from the Linux branch of `KeyringService.init`
# (`Platform.isLinux`). Its symbols cannot exist in the iOS image.
#
# ADDED S409 (28.10.2026): `gobject_signal.dart` holds the
# `g_signal_connect_data` binding moved out of `native_tray.dart` (S409 tray
# fix); it binds libgobject-2.0.so.0 for the Linux GTK tray only. Same reason
# as `native_tray.dart`: not built into the iOS image.
#
# ADDED S413 (06.11.2026): `keychain_ffi.dart` binds the macOS system
# frameworks Security and CoreFoundation by absolute path for the macOS
# keyring (D-95). It is only reached from the macOS branch of
# `KeyringService.init` (`Platform.isMacOS`); iOS keeps its keychain in
# `ios/Runner/KeyringHandler.swift`. Its symbols are not Cleona's own
# exports and cannot be dead-stripped from a system framework.
#
# ADDED S423 (14.11.2026): `windows_tray_thread.dart` binds cleona_tray.dll,
# the owner thread of the WINDOWS tray icon (windows/cleona_tray/, B-5). It is
# built for Windows only and reached only from `native_tray_windows.dart`,
# which is excluded above for the same reason. Its symbols cannot exist in
# the iOS image.
#
# ADDED S436 (22.11.2026): `clipboard_windows.dart` binds user32.dll,
# kernel32.dll and shell32.dll for the WINDOWS clipboard (S414-12 2a/2b:
# OpenClipboard, GetClipboardData, GlobalAlloc, DragQueryFileW, ...). It is
# reached only from the Windows branches of `ClipboardHelper`
# (`Platform.isWindows`, `MediaCopyPolicy` admits no other platform). Win32
# system symbols cannot exist in the iOS image.
#
# ADDED S436 (22.11.2026): `smb_mpr_ffi.dart` binds mpr.dll
# (WNetAddConnection2W / WNetCancelConnection2W), the SMB login of Windows for
# the media archive (owner S436 E-9). It is reached only from
# `WindowsSmbTransport`, which `ArchiveTransport.forProtocol` builds only on
# Windows (`Platform.isWindows`). mpr.dll is a Windows system library; its
# symbols cannot exist in the iOS image.
#
# ADDED S437 (23.11.2026): `smb2_ffi.dart` binds libsmb2 for the media
# archive on Android and iOS (owner S437 E-6 "3 b"). On iOS libsmb2 is NOT
# part of the static Runner image this exports file describes: it ships as
# the DYNAMIC `smb2.framework` (LGPL-2.1 section 6: the user must be able to
# replace it) and is opened by name with `DynamicLibrary.open`
# (`smb2LibraryName`), never through `DynamicLibrary.process()`. Its symbols
# are exported by the framework itself (built from lib/libsmb2.syms in
# native/cleona_smb/cmake/CMakeLists.txt); listing them here would make the
# Runner link demand symbols that are deliberately not in it.
#
# ADDED S457 (07.12.2026): `windows_session.dart` binds kernel32.dll
# (ProcessIdToSessionId, OpenProcess, GetExitCodeProcess, CloseHandle) to ask
# Windows about a process — the session of the daemon and, since LG-1, whether
# the daemon process still runs (`windowsProcessRunning`, called from the
# Windows branch of `IpcClient._isDaemonProcessAlive`). Every entry point
# returns before the lookup unless `Platform.isWindows`. Win32 system symbols
# cannot exist in the iOS image.
#
# ADDED S461 (09.12.2026): `mac_status_bar.dart` binds libcleona_mactray.dylib,
# the macOS menu bar icon of the daemon (macos/cleona_mactray/, NSStatusBar,
# v4_2 §22.6). It is built for macOS only (its CMakeLists refuses iOS) and
# reached only from `native_tray_macos.dart` via the macOS branch of
# `NativeTray.init` (`Platform.isMacOS`). iOS has no menu bar icon (§22.9);
# its symbols cannot exist in the iOS image.
#
# ADDED S469 (19.12.2026): `windows_file_holders.dart` binds rstrtmgr.dll
# (RmStartSession, RmRegisterResources, RmGetList, RmEndSession), the Windows
# Restart Manager, to name the holder of a file that cannot be deleted.
# `windowsFileHolders` returns before the lookup unless `Platform.isWindows`.
# Win32 system symbols cannot exist in the iOS image.
EXCLUDE_PATTERN="windows_file_holders\.dart|native_tray\.dart|native_tray_windows\.dart|windows_tray_thread\.dart|mac_status_bar\.dart|gobject_signal\.dart|native_send_path\.dart|dpapi_ffi\.dart|process_hardening\.dart|libsecret_ffi\.dart|keychain_ffi\.dart|clipboard_windows\.dart|smb_mpr_ffi\.dart|smb2_ffi\.dart|windows_session\.dart|system_proxy_apple\.dart|system_proxy_windows\.dart|sspi_proxy_login\.dart"

# Symbols this gate deliberately does NOT require in the exports file.
# Currently empty, and the bar for adding one is high.
#
# THE RULE: a `providesSymbol()` guard in Dart is NOT a reason for an entry
# here. The guard only means the app SURVIVES the symbol being absent — it
# says nothing about the absence being intended. Counter-example that must
# stay outside this list: `whisper_free_params` is guarded exactly the same
# way, is correctly listed (cleona_exported_symbols.txt:82), and is therefore
# checked like every other symbol. The only legitimate entry would be a
# symbol that genuinely cannot exist in the iOS image (e.g. a Win32 or
# GTK/V4L2 entry point) — and those are already handled one level up by
# EXCLUDE_PATTERN, which drops whole platform-specific Dart files.
#
# HISTORY: whisper_params_set_language and whisper_params_set_n_threads sat
# here until S290, claiming to be "desktop-only". That was wrong from
# 99942e72 (2026-07-28) onwards: build_whisper_wrapper() in
# scripts/build-ios-libs.sh:415 compiles native/whisper_wrapper.c with the iOS
# toolchain and fail-closed verifies both setters via `nm -g` before
# installing libwhisper_wrapper.a into whisper/lib (which is on the static
# merge subdir list). Both setters ARE in the iOS image and ARE dead-strip
# roots (cleona_exported_symbols.txt:83-84). 99942e72 fixed the
# "Undefined symbol: _whisper_params_set_language" link error by BUILDING them
# for iOS — not by removing them from the image; the comment that used to
# stand here preserved the old misdiagnosis as if it were the intent.
#
# WHY THAT MATTERED: the exception made this gate silent for precisely the
# change it exists to catch. Deleting lines 83-84 from the exports file would
# dead-strip both setters; whisper_ffi.dart:277-292 would then see
# providesSymbol() == false and fall back, silently, to Dart-side struct-offset
# arithmetic — the very failure class the wrapper exists to eliminate. A wrong
# offset produces a wrong transcription language, not an error.
# The opposite direction ("listed but not built") is covered by
# scripts/preflight.sh Check 12 part B; "looked up by Dart but not listed" is
# THIS gate, and nothing may be exempt from it without a hard reason.
OPTIONAL_SYMBOLS=()

# Collect all FFI symbols from Dart code that runs on iOS.
SYMBOLS=$(grep -rA1 "lookupFunction\|\.lookup<" "$LIB_DIR" --include="*.dart" \
  | grep -vE "$EXCLUDE_PATTERN" \
  | grep -oE "'[a-zA-Z_][a-zA-Z0-9_]*'" \
  | tr -d "'" \
  | sort -u)

TOTAL=0
MISSING=()
for sym in $SYMBOLS; do
  # Optional, guarded lookups are not expected in the iOS image.
  # The ${a[@]+"${a[@]}"} form is required: `set -u` is active (line 11) and an
  # empty array expanded as "${a[@]}" is an unbound variable under bash < 4.4 —
  # this script runs on the macOS CI runner, which ships bash 3.2.
  skip=0
  for opt in ${OPTIONAL_SYMBOLS[@]+"${OPTIONAL_SYMBOLS[@]}"}; do
    [[ "$sym" == "$opt" ]] && skip=1 && break
  done
  [[ $skip -eq 1 ]] && continue

  TOTAL=$((TOTAL + 1))

  # Check exact match
  if grep -q "^_${sym}$" "$EXPORTS"; then
    continue
  fi

  # Check wildcard match (e.g. _cleona_voice_* matches _cleona_voice_open)
  matched=0
  while IFS= read -r line; do
    prefix="${line%\*}"
    if [[ "_${sym}" == "${prefix}"* ]]; then
      matched=1
      break
    fi
  done < <(grep '\*$' "$EXPORTS" | grep -v '^#')

  if [[ $matched -eq 0 ]]; then
    MISSING+=("$sym")
  fi
done

if [[ ${#MISSING[@]} -eq 0 ]]; then
  echo "✓ All $TOTAL FFI symbols found in iOS exports file."
  exit 0
fi

echo "ERROR: ${#MISSING[@]} FFI symbol(s) missing from iOS exports file!"
echo ""
echo "  File: ios/CleonaNative/cleona_exported_symbols.txt"
echo ""
for sym in "${MISSING[@]}"; do
  echo "  MISSING: _${sym}"
done
echo ""
echo "Add the missing symbol(s) with underscore prefix to the exports file."
echo "Without this, iOS will silently dead-strip them and the app crashes."

if [[ $CI_MODE -eq 1 ]]; then
  exit 1
fi
