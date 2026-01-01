#Requires -Version 5.1
<#
.SYNOPSIS
    Provisions cleona_translate.dll (on-device translation: Bergamot + CLD2,
    architecture v4_2 section 21.7a, D-64) for the Windows build.

.DESCRIPTION
    Windows counterpart of the libcleona_translate builds of the other
    platforms:

        scripts/build-translate-linux.sh   Linux x86_64
        scripts/build-android-libs.sh      Android arm64-v8a / x86_64
        scripts/build-ios-libs.sh          iOS (static)
        scripts/build-macos-libs.sh        macOS

    ONE source of truth for the third-party state. Nothing of Bergamot, CLD2
    or PCRE2 is pinned in this file: the fetch runs scripts/lib/
    translate-sources.sh itself (through the bash of Git for Windows), with
    the same commit pins, submodule gitlink checks, PCRE2 SHA-256 and build
    edits (B-1(a), PCRE2 JIT off) as every other platform. A second copy of
    the pins in PowerShell would be the drift class this repository has
    gates against.

    Windows-specific, and only here:
      * PCRE2 is built by this script from the tarball translate-sources.sh
        fetched and verified, not by ssplit's ExternalProject: that one runs
        a bare `cmake <src>` (multi-config Visual Studio generator, then
        `cmake --build` without --config = Debug) and expects pcre2-8.lib,
        while PCRE2 names its static library pcre2-8-static.lib under MSVC
        (pcre2-10.39/CMakeLists.txt:687). ssplit takes the result through
        SSPLIT_USE_INTERNAL_PCRE2=OFF and the PCRE2_LIBRARIES /
        PCRE2_INCLUDE_DIRS cache entries (ssplit-cpp/cmake/FindPCRE2.cmake,
        else branch: find_library does nothing when the entry is set).
      * Static C runtime (/MT) everywhere, see native/cleona_translate/
        CMakeLists.txt ("Windows (MSVC)") and the PCRE2 switches below.

    The engine variant is the x86_64 one of Linux and the Android emulator:
    USE_WASM_COMPATIBLE_SOURCE=ON (intgemm + onnx sgemm, no MKL, no BLAS),
    BUILD_ARCH=x86-64-v2.

    Package layout: <Root>\cleona_translate\
        src\          translate-sources.sh work dir (translations\, cld2\)
        pcre2-build\  pcre2-pkg\
        build\        cleona_translate (CMakeCache.txt is checked)
        pkg\bin\cleona_translate.dll
        pkg\cleona_translate_inputs.sha256

    Idempotent: a complete package is left untouched unless -Force is given
    or its inputs stamp differs. The stamp covers every file of THIS
    repository the DLL is made from (list $StampInputs below), so a changed
    pin, edit, switch or C ABI source rebuilds it on the normal build.
    windows/runner/CMakeLists.txt computes the same hash from the same files
    and calls this script when it differs.

    It does not copy anything into the source tree.
    windows/runner/CMakeLists.txt copies pkg\bin\cleona_translate.dll into
    the bundle root, next to cleona.exe.

.PARAMETER Root
    Directory that holds provisioned packages. Default:
    $env:CLEONA_LIBS_DIR, else "$env:LOCALAPPDATA\cleona-libs".

.PARAMETER Generator
    CMake generator. Override when the VM gets a different Visual Studio.

.PARAMETER Platform
    CMake generator platform (architecture).

.PARAMETER Parallel
    Compiler processes, same reasoning as provision-liboqs.ps1's -Parallel.

.PARAMETER Force
    Re-fetch, rebuild and re-install even when the package is current.

.PARAMETER EmitRootTo
    Optional file path. The resolved package bin directory is written to it
    (one line), for callers that cannot parse stdout reliably.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File windows\provision-translate.ps1
#>
[CmdletBinding()]
param(
    [string]$Root = '',
    [string]$Generator = 'Visual Studio 17 2022',
    [string]$Platform = 'x64',
    [int]$Parallel = 6,
    [switch]$Force,
    [string]$EmitRootTo = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if (-not $Root -or $Root.Trim() -eq '') {
    if ($env:CLEONA_LIBS_DIR) {
        $Root = $env:CLEONA_LIBS_DIR
    } else {
        $Root = Join-Path $env:LOCALAPPDATA 'cleona-libs'
    }
}

$RepoRoot      = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$SourcesSh     = Join-Path $RepoRoot 'scripts\lib\translate-sources.sh'
$NativeDir     = Join-Path $RepoRoot 'native\cleona_translate'

$BaseDir       = Join-Path $Root 'cleona_translate'
$WorkDir       = Join-Path $BaseDir 'src'
$DriverSh      = Join-Path $BaseDir 'fetch-driver.sh'
$Pcre2BuildDir = Join-Path $BaseDir 'pcre2-build'
$Pcre2PkgDir   = Join-Path $BaseDir 'pcre2-pkg'
$BuildDir      = Join-Path $BaseDir 'build'
$PkgDir        = Join-Path $BaseDir 'pkg'
$BinDir        = Join-Path $PkgDir 'bin'
$Dll           = 'cleona_translate.dll'
$InputsStamp   = Join-Path $PkgDir 'cleona_translate_inputs.sha256'
$CMakeCache    = Join-Path $BuildDir 'CMakeCache.txt'

# Files of this repository the DLL is made from, as paths relative to the
# repository root with forward slashes. The stamp is the SHA-256 of the lines
# "<path> <sha256 of the file>" joined with "\n" (UTF-8), in THIS order.
# windows/runner/CMakeLists.txt computes the same from the same list -- keep
# both in step.
$StampInputs = @(
    'windows/provision-translate.ps1'
    'scripts/lib/translate-sources.sh'
    'native/cleona_translate/CMakeLists.txt'
    'native/cleona_translate/cleona_translate.cpp'
    'native/cleona_translate/cleona_translate.h'
)

# The C ABI (cleona_translate.h); exactly these and nothing else may be
# exported -- the same list scripts/build-translate-linux.sh checks.
$RequiredExports = @(
    'cleona_translate_abi', 'cleona_translate_model_load',
    'cleona_translate_model_free', 'cleona_translate_text',
    'cleona_translate_detect_language', 'cleona_translate_string_free'
)

# PCRE2 switches (pcre2-10.39/CMakeLists.txt):
#   BUILD_SHARED_LIBS=OFF, BUILD_STATIC_LIBS=ON   static pcre2-8-static.lib
#                                                 (:182, :687)
#   PCRE2_SUPPORT_JIT=OFF          as on every other platform (translate-
#                                  sources.sh "PCRE2 JIT off": one sentence
#                                  splitter everywhere) (:229)
#   PCRE2_STATIC_RUNTIME=ON        /MD -> /MT in the C flags (:275, :641-648),
#                                  matching the engine's static runtime
#   PCRE2_BUILD_PCRE2GREP/TESTS=OFF  library only (:261-262)
$Pcre2CMakeFlags = @(
    '-DCMAKE_BUILD_TYPE=Release'
    '-DBUILD_SHARED_LIBS=OFF'
    '-DBUILD_STATIC_LIBS=ON'
    '-DPCRE2_SUPPORT_JIT=OFF'
    '-DPCRE2_STATIC_RUNTIME=ON'
    '-DPCRE2_BUILD_PCRE2GREP=OFF'
    '-DPCRE2_BUILD_TESTS=OFF'
)

# cleona_translate switches. Same set as scripts/build-translate-linux.sh
# except where Windows needs another one; the reason stands per line.
$TranslateCMakeFlags = @(
    '-DCMAKE_BUILD_TYPE=Release'
    # No `git submodule update` at configure time: translate-sources.sh
    # fetched every submodule at its pin (inference/CMakeLists.txt, GIT_SUBMODULE).
    '-DGIT_SUBMODULE=OFF'
    '-DUSE_DOXYGEN=OFF'
    # No Intel MKL: USE_WASM_COMPATIBLE_SOURCE=ON switches USE_MKL off by
    # itself (inference/CMakeLists.txt: "if (USE_WASM_COMPATIBLE_SOURCE) ...
    # SET(USE_MKL OFF ...)") and selects onnx sgemm instead of any BLAS
    # (marian-fork/CMakeLists.txt:62-63 USE_ONNX_SGEMM, :643-647); OFF here
    # as well, as on Linux.
    '-DUSE_MKL=OFF'
    '-DUSE_STATIC_LIBS=ON'
    # PCRE2 from this script, see .DESCRIPTION.
    '-DSSPLIT_USE_INTERNAL_PCRE2=OFF'
    '-DCOMPILE_CPU=ON'
    '-DCOMPILE_CUDA=OFF'
    '-DCOMPILE_LIBRARY_ONLY=ON'
    '-DUSE_WASM_COMPATIBLE_SOURCE=ON'
    # MSVC maps x86-64-v2 to /arch:SSE2 (inference/CMakeLists.txt and
    # marian-fork/CMakeLists.txt:144, MSVC_BUILD_ARCH). The default "native"
    # would be /arch:AVX2 -- the baseline that killed the daemon on the lab's
    # Windows VM without AVX2 (S453 NT-2, provision-whisper.ps1). intgemm
    # picks its AVX2/AVX512 kernels at run time.
    '-DBUILD_ARCH=x86-64-v2'
    # Static runtime in every directory, including those whose
    # cmake_minimum_required resets the policy (inference/ 3.5.1, ssplit
    # 3.5.1, sentencepiece 3.1): CMP0091 NEW makes CMAKE_MSVC_RUNTIME_LIBRARY
    # (set in native/cleona_translate/CMakeLists.txt) govern C sources too.
    '-DCMAKE_POLICY_DEFAULT_CMP0091=NEW'
    '-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded'
)

function Write-Step($msg) { Write-Host "[provision-translate] $msg" }

function Get-Sha256([string]$path) {
    return (Get-FileHash -Path $path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-StringSha256([string]$text) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return (($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally {
        $sha.Dispose()
    }
}

function Invoke-Native([string]$exe, [string[]]$argv, [string]$what) {
    & $exe @argv
    if ($LASTEXITCODE -ne 0) {
        throw "$what failed (exit $LASTEXITCODE): $exe $($argv -join ' ')"
    }
}

function ToCMakePath([string]$p) { return $p.Replace('\', '/') }

function Find-Tool([string]$name, [string[]]$globs) {
    $cmd = Get-Command $name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path $vswhere) {
        $inst = & $vswhere -latest -products * `
                    -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
                    -property installationPath
        if ($LASTEXITCODE -eq 0 -and $inst) {
            foreach ($g in $globs) {
                $hit = Get-ChildItem -Path (Join-Path $inst.Trim() $g) -ErrorAction SilentlyContinue |
                       Sort-Object FullName | Select-Object -Last 1
                if ($hit) { return $hit.FullName }
            }
        }
    }
    return ''
}

function Find-CMake {
    $cmake = Find-Tool 'cmake' @(
        'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe')
    if (-not $cmake) {
        throw ('cmake not found in PATH and not in the Visual Studio ' +
               'installation -- install the "C++ CMake tools for Windows" component.')
    }
    return $cmake
}

# The bash of Git for Windows, next to the git.exe that checks out this
# repository: <git root>\cmd\git.exe or <git root>\mingw64\bin\git.exe ->
# <git root>\bin\bash.exe (the wrapper that puts /mingw64/bin and /usr/bin,
# i.e. git, curl, tar, sha256sum and awk, on PATH).
function Find-GitBash {
    $git = Find-Tool 'git' @('Common7\IDE\CommonExtensions\Microsoft\TeamFoundation\Team Explorer\Git\cmd\git.exe')
    if (-not $git) { throw 'git not found in PATH -- install Git for Windows.' }
    $dir = Split-Path -Parent $git
    for ($i = 0; $i -lt 3 -and $dir; $i++) {
        foreach ($rel in @('bin\bash.exe', 'usr\bin\bash.exe')) {
            $cand = Join-Path $dir $rel
            if (Test-Path $cand) { return $cand }
        }
        $dir = Split-Path -Parent $dir
    }
    throw ("No bash.exe of Git for Windows found above $git. scripts/lib/" +
           "translate-sources.sh is the one place that pins and verifies the " +
           "translation sources; it is not duplicated here.")
}

function Get-InputsSha {
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($rel in $StampInputs) {
        $path = Join-Path $RepoRoot ($rel.Replace('/', '\'))
        if (-not (Test-Path $path)) { throw "stamp input missing: $path" }
        $lines.Add("$rel $(Get-Sha256 $path)")
    }
    return Get-StringSha256 ($lines -join "`n")
}

function Assert-CpuBaseline {
    if (-not (Test-Path $CMakeCache)) {
        throw ("No $CMakeCache -- the instruction-set baseline of the translate " +
               "package cannot be checked. Rebuild with -Force.")
    }
    $ok = Select-String -LiteralPath $CMakeCache -Pattern '^BUILD_ARCH:STRING=x86-64-v2\s*$' -Quiet
    if (-not $ok) {
        throw ("translate package not configured with BUILD_ARCH=x86-64-v2 " +
               "($CMakeCache) -- MSVC would build /arch:AVX2, which crashes on a " +
               "CPU without AVX2. Refused.")
    }
}

$inputsSha = Get-InputsSha
$dllPath   = Join-Path $BinDir $Dll
$stampOk   = (Test-Path $InputsStamp) -and
             ((Get-Content $InputsStamp -Raw).Trim() -eq $inputsSha)

if ((Test-Path $dllPath) -and $stampOk -and -not $Force) {
    Assert-CpuBaseline
    Write-Step "already provisioned: $BinDir"
} else {
    if ((Test-Path $dllPath) -and -not $stampOk) {
        Write-Step "inputs changed or unstamped ($InputsStamp) -- rebuilding"
    }
    $cmake = Find-CMake
    $bash  = Find-GitBash
    Write-Step "cmake: $cmake"
    Write-Step "bash:  $bash"

    # A leftover tree cannot be trusted; translate-sources.sh fetches fresh
    # anyway (its header: "A fresh fetch every time").
    foreach ($d in @($WorkDir, $Pcre2BuildDir, $Pcre2PkgDir, $BuildDir, $PkgDir)) {
        if (Test-Path $d) {
            Write-Step "removing previous $d"
            Remove-Item $d -Recurse -Force
        }
    }
    New-Item -ItemType Directory -Force -Path $BaseDir | Out-Null

    # --- 1. Sources: scripts/lib/translate-sources.sh, unchanged ------------
    # A driver file instead of `bash -c "<command>"`: Windows PowerShell 5.1
    # does not escape embedded double quotes in native arguments.
    # set -o igncr: a checkout with core.autocrlf=true gives the sourced
    # script CRLF line ends. GIT_CONFIG_*: the fetched upstream trees must be
    # checked out with LF, or the awk edits (exact line match) miss and
    # translate-sources.sh aborts.
    # UNVERIFIED (S457): that the build VM's Git for Windows supports
    # `set -o igncr` (MSYS bash) and GIT_CONFIG_COUNT (git >= 2.31), and that
    # its bash finds curl, tar, sha256sum, awk and cygpath. A miss fails
    # loudly in translate-sources.sh, never silently.
    foreach ($p in @($SourcesSh, $WorkDir)) {
        if ($p.Contains("'")) { throw "path contains a single quote, refused: $p" }
    }
    $driver = @(
        'set -o igncr 2>/dev/null || true'
        'set -euo pipefail'
        'export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.autocrlf GIT_CONFIG_VALUE_0=false'
        "source `"`$(cygpath -u '$(ToCMakePath $SourcesSh)')`""
        "translate_sources_fetch `"`$(cygpath -u '$(ToCMakePath $WorkDir)')`""
        'echo "TRANSLATE_BERGAMOT_SRC=$TRANSLATE_BERGAMOT_SRC"'
        'echo "TRANSLATE_CLD2_SRC=$TRANSLATE_CLD2_SRC"'
        'echo "TRANSLATE_PCRE2_VERSION=$TRANSLATE_PCRE2_VERSION"'
    ) -join "`n"
    [IO.File]::WriteAllText($DriverSh, $driver + "`n", (New-Object Text.UTF8Encoding($false)))
    Write-Step "fetching pinned sources (scripts/lib/translate-sources.sh)"
    $fetchOut = & $bash (ToCMakePath $DriverSh)
    if ($LASTEXITCODE -ne 0) {
        throw "translate-sources.sh failed (exit $LASTEXITCODE) -- see its output above."
    }
    $fetchOut | ForEach-Object { Write-Host $_ }
    $pcre2Version = ($fetchOut | Where-Object { $_ -match '^TRANSLATE_PCRE2_VERSION=' } |
                     Select-Object -Last 1) -replace '^TRANSLATE_PCRE2_VERSION=', ''
    if (-not $pcre2Version) { throw 'translate-sources.sh reported no PCRE2 version.' }

    # The trees translate-sources.sh produced (translate_sources_fetch:
    # <work>\translations\inference and <work>\cld2).
    $BergamotSrc = Join-Path $WorkDir 'translations\inference'
    $Cld2Src     = Join-Path $WorkDir 'cld2'
    $Pcre2Src    = Join-Path $BergamotSrc "3rd_party\ssplit-cpp\src\3rd-party\pcre2-$pcre2Version"
    foreach ($p in @((Join-Path $BergamotSrc 'CMakeLists.txt'),
                     (Join-Path $Cld2Src 'internal\compact_lang_det.cc'),
                     (Join-Path $Pcre2Src 'CMakeLists.txt'))) {
        if (-not (Test-Path $p)) { throw "expected after the fetch, missing: $p" }
    }

    # --- 2. PCRE2, static, static runtime, no JIT ----------------------------
    Write-Step "building PCRE2 $pcre2Version ($Generator / $Platform)"
    Invoke-Native $cmake (@(
        '-S', (ToCMakePath $Pcre2Src),
        '-B', (ToCMakePath $Pcre2BuildDir),
        '-G', $Generator,
        '-A', $Platform,
        "-DCMAKE_INSTALL_PREFIX=$(ToCMakePath $Pcre2PkgDir)"
    ) + $Pcre2CMakeFlags) 'cmake configure (PCRE2)'
    Invoke-Native $cmake @('--build', (ToCMakePath $Pcre2BuildDir), '--config', 'Release',
                           '--parallel', "$Parallel") 'cmake build (PCRE2)'
    Invoke-Native $cmake @('--install', (ToCMakePath $Pcre2BuildDir), '--config', 'Release') 'cmake install (PCRE2)'
    $pcre2Lib = Get-ChildItem -Path $Pcre2PkgDir -Filter 'pcre2-8-static.lib' -Recurse -File -ErrorAction SilentlyContinue |
                Select-Object -First 1
    $pcre2Inc = Join-Path $Pcre2PkgDir 'include'
    if (-not $pcre2Lib) { throw "PCRE2 install produced no pcre2-8-static.lib under $Pcre2PkgDir." }
    if (-not (Test-Path (Join-Path $pcre2Inc 'pcre2.h'))) { throw "PCRE2 install produced no $pcre2Inc\pcre2.h." }

    # --- 3. cleona_translate.dll ----------------------------------------------
    # UNVERIFIED (S457): no MSVC build of this engine state exists yet (the
    # probe S407-BERGAMOT-PROBE.md built Linux/Android only). Open on the
    # first VM build: intgemm compiles with /W4 /WX under MSVC
    # (intgemm/CMakeLists.txt:13), marian targets with ALL_WARNINGS /WX /W4
    # (marian-fork/CMakeLists.txt:212); the /GL engine archives make the DLL
    # link restart with /LTCG.
    Write-Step "configuring cleona_translate ($Generator / $Platform)"
    Invoke-Native $cmake (@(
        '-S', (ToCMakePath $NativeDir),
        '-B', (ToCMakePath $BuildDir),
        '-G', $Generator,
        '-A', $Platform,
        "-DCLEONA_TRANSLATE_BERGAMOT_SRC=$(ToCMakePath $BergamotSrc)",
        "-DCLEONA_TRANSLATE_CLD2_SRC=$(ToCMakePath $Cld2Src)",
        "-DPCRE2_LIBRARIES=$(ToCMakePath $pcre2Lib.FullName)",
        "-DPCRE2_INCLUDE_DIRS=$(ToCMakePath $pcre2Inc)"
    ) + $TranslateCMakeFlags) 'cmake configure (cleona_translate)'
    Assert-CpuBaseline

    Write-Step "building cleona_translate (--parallel $Parallel)"
    Invoke-Native $cmake @('--build', (ToCMakePath $BuildDir), '--config', 'Release',
                           '--target', 'cleona_translate', '--parallel', "$Parallel") 'cmake build (cleona_translate)'

    $built = Get-ChildItem -Path $BuildDir -Filter $Dll -Recurse -File -ErrorAction SilentlyContinue |
             Where-Object { $_.FullName -match '\\Release\\' } | Select-Object -First 1
    if (-not $built) { throw "Build produced no $Dll under $BuildDir\...\Release\." }
    New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
    Copy-Item $built.FullName $dllPath -Force
    Write-Step "placed $dllPath (from $($built.FullName))"
}

# --- 4. Checks, fail-closed (also for an existing package) -----------------
$dumpbin = Find-Tool 'dumpbin' @('VC\Tools\MSVC\*\bin\Hostx64\x64\dumpbin.exe')
if (-not $dumpbin) {
    throw ('dumpbin.exe not found -- cannot verify the exports of ' + $Dll +
           '. Refusing to report an unverified DLL as provisioned.')
}
$exportLines = & $dumpbin /nologo /exports $dllPath
if ($LASTEXITCODE -ne 0) { throw "dumpbin /exports failed (exit $LASTEXITCODE) on $dllPath" }
# Export table rows: "ordinal hint RVA name".
$exported = @($exportLines | ForEach-Object {
    if ($_ -match '^\s+\d+\s+[0-9A-Fa-f]+\s+[0-9A-Fa-f]{8}\s+(\S+)') { $Matches[1] }
} | Sort-Object -Unique)
foreach ($sym in $RequiredExports) {
    if ($exported -notcontains $sym) {
        Remove-Item $dllPath -Force -ErrorAction SilentlyContinue
        throw "$dllPath does not export $sym -- unusable for bergamot_ffi.dart. Deleted."
    }
}
$foreign = @($exported | Where-Object { $RequiredExports -notcontains $_ })
if ($foreign.Count -gt 0) {
    Remove-Item $dllPath -Force -ErrorAction SilentlyContinue
    throw "$dllPath exports more than the C ABI ($($foreign[0..([Math]::Min(9, $foreign.Count - 1))] -join ', ')). Deleted."
}
Write-Step "verified exports: $($RequiredExports -join ', ')"

# Imports: printed for the build log. A dynamic C/C++ runtime import means
# /MD leaked into the link next to the engine's /MT -- two runtimes in one
# DLL; an OpenMP import is a runtime the bundle does not carry.
$deps = & $dumpbin /nologo /dependents $dllPath
if ($LASTEXITCODE -ne 0) { throw "dumpbin /dependents failed (exit $LASTEXITCODE) on $dllPath" }
$depNames = @($deps | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '\.dll$' -and $_ -notmatch '^Dump of' })
Write-Step "  $Dll imports: $($depNames -join ' ')"
$badDeps = @($depNames | Where-Object { $_ -match '^(vcomp|msvcp|vcruntime|ucrtbase|api-ms-win-crt-)' })
if ($badDeps.Count -gt 0) {
    Remove-Item $dllPath -Force -ErrorAction SilentlyContinue
    throw "$dllPath imports a dynamic runtime ($($badDeps -join ' ')); expected the static one (/MT). Deleted."
}

# Last step of a complete package: these inputs made it. $PkgDir was removed
# before a rebuild, so a build that failed before here leaves no stamp.
Set-Content -Path $InputsStamp -Value $inputsSha -Encoding ASCII -NoNewline
Write-Step "inputs stamp $inputsSha"

if ($EmitRootTo -and $EmitRootTo.Trim() -ne '') {
    $dir = Split-Path -Parent $EmitRootTo
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    Set-Content -Path $EmitRootTo -Value $BinDir -Encoding ASCII -NoNewline
}

Write-Output $BinDir
