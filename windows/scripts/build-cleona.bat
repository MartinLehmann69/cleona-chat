@echo off
REM ============================================================================
REM Cleona Windows: full build -- kills processes, builds GUI + daemon,
REM verifies the native DLLs. Exit 0 = success.
REM
REM Runs ON the Windows build VM via scheduled task `CleonaBuild`, because
REM Visual Studio Build Tools require an active desktop session -- see
REM windows/scripts/README.md.
REM ============================================================================
setlocal

if "%CLEONA_PROJECT%"==""     set CLEONA_PROJECT=C:\Users\Cleona\Cleona
if "%CLEONA_FLUTTER_BIN%"=="" set CLEONA_FLUTTER_BIN=C:\Users\Cleona\flutter\bin
if "%CLEONA_TMP%"==""         set CLEONA_TMP=C:\tmp

REM MSBuild parallelism: `flutter build windows` runs `cmake --build` without
REM --parallel, so CMake omits /m and MSBuild compiles every project serially.
REM Measured on the build VM 2026-07-28: one CL.exe on 8 cores, ~25 % CPU.
REM 6 rather than 8 -- see README.md for the memory rationale.
if "%CMAKE_BUILD_PARALLEL_LEVEL%"=="" set CMAKE_BUILD_PARALLEL_LEVEL=6

set PROJECT=%CLEONA_PROJECT%
set FLUTTER=%CLEONA_FLUTTER_BIN%\flutter
set DART=%CLEONA_FLUTTER_BIN%\dart
set RELEASE=%PROJECT%\build\windows\x64\runner\Release
set LOG=%CLEONA_TMP%\cleona-build.log
set MARK=%CLEONA_TMP%\cleona-build-exit.txt

echo [%date% %time%] Build started > %LOG%
echo [info] CMAKE_BUILD_PARALLEL_LEVEL=%CMAKE_BUILD_PARALLEL_LEVEL% >> %LOG%

REM --- Step timing (S435-B, owner S431 E-47) ------------------------------
REM A deploy took 17:21 min, the build 700 s against 560-600 s before, and
REM nothing said which step took the time. Every step below therefore writes
REM a "[TIMING] ... begin STEP" and a "[TIMING] ... end STEP OK-or-FAIL
REM SECONDS s" line into the log, and the whole build a "total" line before
REM the end marker is written. scripts/vm/win-deploy.sh prints these lines
REM into its own output after the task ended. Measurement only: no step is
REM changed, skipped or reordered.
call :tick CLEONA_BUILD_T0

REM --- Kill existing processes ---
echo [STEP 1] Killing existing processes...
call :step_begin kill_processes
taskkill /IM cleona.exe /F >NUL 2>&1
taskkill /IM cleona-daemon.exe /F >NUL 2>&1
taskkill /IM dart.exe /F >NUL 2>&1
timeout /T 2 /NOBREAK >NUL
call :step_end kill_processes OK
echo [OK] Processes killed >> %LOG%

REM --- Flutter pub get ---
echo [STEP 2] Flutter pub get...
cd /d %PROJECT%
call :step_begin pub_get
call %FLUTTER% pub get >> %LOG% 2>&1
if errorlevel 1 (
    call :step_end pub_get FAIL
    call :total FAIL
    echo [FAIL] pub get failed >> %LOG%
    echo FAIL_PUBGET > %MARK%
    exit /b 1
)
call :step_end pub_get OK
echo [OK] pub get >> %LOG%

REM --- Flutter build windows ---
REM One step for this script: CMake configure (including any provisioning
REM through windows/provision-*.ps1), MSBuild and the Dart AOT build all run
REM inside `flutter build windows`, which shows their output only with -v.
echo [STEP 3] Flutter build windows --release...
call :step_begin flutter_build_windows
call %FLUTTER% build windows --release >> %LOG% 2>&1
if errorlevel 1 (
    call :step_end flutter_build_windows FAIL
    call :total FAIL
    echo [FAIL] flutter build failed >> %LOG%
    echo FAIL_BUILD > %MARK%
    exit /b 1
)
call :step_end flutter_build_windows OK
echo [OK] flutter build >> %LOG%

REM --- Dart build daemon ---
REM ── S372 (07.09.2026): this step contradicted the layout ──────────────────
REM Until today it stood as `dart compile exe ... -o %RELEASE%\cleona-daemon.exe`
REM and so had TWO errors that `compile-daemon.bat` no longer has since S367:
REM   1. `dart compile exe` runs NO build hooks. It silently produces an
REM      exe WITHOUT sqlite3.dll; the daemon starts, fails when opening the
REM      store (v4_1 §21.4.1) and ends with EXIT 0.
REM   2. The target was the release ROOT. The exe looks for its DLL as
REM      ..\lib\sqlite3.dll RELATIVE TO ITSELF and finds it only from
REM      Release\bin\. Exactly this layout is what release-build.sh puts into
REM      the ZIP, and exactly there the E2E suite starts the daemon
REM      (windows-vm-helper.ts, BUILD_DIR\bin\cleona-daemon.exe).
REM Both build routes therefore now put the daemon in the same place. The step
REM is NOT abolished: the scheduled task `CleonaBuild` is listed in
REM docs/WINDOWS_BUILD_SCRIPTS.md as "full build: GUI + daemon"; a script
REM that leaves out the daemon would be a third contradiction instead of a
REM resolution.
echo [STEP 4] Dart build daemon (dart build cli)...
call :step_begin daemon_build_cli
call %DART% build cli --target bin/cleona_daemon.dart --output build\.daemon-cli >> %LOG% 2>&1
if errorlevel 1 (
    call :step_end daemon_build_cli FAIL
    call :total FAIL
    echo [FAIL] daemon build failed >> %LOG%
    echo FAIL_DAEMON > %MARK%
    exit /b 1
)
call :step_end daemon_build_cli OK
REM S407: the daemon runs without a console window (v4_2 section 22,
REM "Windows Desktop") — marked as a GUI-subsystem program in the staging
REM directory, so the copy below (and the SHA check of win-deploy.sh) sees
REM the same file. Rationale in set-gui-subsystem.ps1.
call :step_begin daemon_gui_subsystem
powershell -NoProfile -ExecutionPolicy Bypass -File windows\scripts\set-gui-subsystem.ps1 -Path build\.daemon-cli\bundle\bin\cleona_daemon.exe >> %LOG% 2>&1
if errorlevel 1 (
    call :step_end daemon_gui_subsystem FAIL
    call :total FAIL
    echo [FAIL] daemon subsystem not set >> %LOG%
    echo FAIL_DAEMON > %MARK%
    exit /b 1
)
call :step_end daemon_gui_subsystem OK
call :step_begin daemon_copy
if not exist %RELEASE%\bin mkdir %RELEASE%\bin
if not exist %RELEASE%\lib mkdir %RELEASE%\lib
copy /Y build\.daemon-cli\bundle\bin\cleona_daemon.exe %RELEASE%\bin\cleona-daemon.exe >> %LOG% 2>&1
if errorlevel 1 (
    call :step_end daemon_copy FAIL
    call :total FAIL
    echo [FAIL] daemon copy to bin\ failed >> %LOG%
    echo FAIL_DAEMON > %MARK%
    exit /b 1
)
copy /Y build\.daemon-cli\bundle\lib\*.dll %RELEASE%\lib\ >> %LOG% 2>&1
if errorlevel 1 (
    call :step_end daemon_copy FAIL
    call :total FAIL
    echo [FAIL] daemon runtime DLL copy to lib\ failed >> %LOG%
    echo FAIL_DAEMON > %MARK%
    exit /b 1
)
REM A leftover in the root would be worse than none: the GUI would find it
REM and start a daemon that cannot open its store.
if exist %RELEASE%\cleona-daemon.exe del /Q %RELEASE%\cleona-daemon.exe
REM Resolvability probe: exactly the path the exe uses (<exe>\..\lib\).
if not exist %RELEASE%\bin\..\lib\*.dll (
    call :step_end daemon_copy FAIL
    call :total FAIL
    echo [FAIL] There is no DLL under %RELEASE%\bin\..\lib\ — exactly this path is where the exe looks. >> %LOG%
    echo FAIL_DAEMON > %MARK%
    exit /b 1
)
call :step_end daemon_copy OK
echo [OK] daemon build >> %LOG%

REM --- Dart build IPC tool ---
REM S403 (v4_2 §22.1): the connection between window and daemon is protected,
REM a plaintext line is not served any more. Scripts and the E2E harness talk
REM to the daemon through `cleona-ipc.exe`, built like the daemon (`dart build
REM cli`, the same hooks; it opens the device database) and placed beside it
REM in bin\. Until S403-9 only scripts/vm/win-deploy.sh built it, over SSH.
echo [STEP 4b] Dart build IPC tool (dart build cli)...
call :step_begin ipc_build_cli
call %DART% build cli --target bin/cleona_ipc.dart --output build\.ipc-cli >> %LOG% 2>&1
if errorlevel 1 (
    call :step_end ipc_build_cli FAIL
    call :total FAIL
    echo [FAIL] IPC tool build failed >> %LOG%
    echo FAIL_IPC > %MARK%
    exit /b 1
)
call :step_end ipc_build_cli OK
call :step_begin ipc_copy
copy /Y build\.ipc-cli\bundle\bin\cleona_ipc.exe %RELEASE%\bin\cleona-ipc.exe >> %LOG% 2>&1
if errorlevel 1 (
    call :step_end ipc_copy FAIL
    call :total FAIL
    echo [FAIL] IPC tool copy to bin\ failed >> %LOG%
    echo FAIL_IPC > %MARK%
    exit /b 1
)
copy /Y build\.ipc-cli\bundle\lib\*.dll %RELEASE%\lib\ >> %LOG% 2>&1
if errorlevel 1 (
    call :step_end ipc_copy FAIL
    call :total FAIL
    echo [FAIL] IPC tool runtime DLL copy to lib\ failed >> %LOG%
    echo FAIL_IPC > %MARK%
    exit /b 1
)
call :step_end ipc_copy OK
echo [OK] IPC tool build >> %LOG%

REM --- DLL Check ---
REM Fallback copies from windows\runner\. For libsodium.dll this branch should
REM no longer trigger since provisioning via windows/provision-libsodium.ps1 --
REM if it does, the provisioned package did not reach the Release directory and
REM that is worth investigating rather than silently patching over.
echo [STEP 5] DLL verification...
call :step_begin dll_check
set DLL_OK=1
call :checkdll libsodium.dll
call :checkdll liboqs.dll
call :checkdll libzstd.dll
if "%DLL_OK%"=="0" (
    call :step_end dll_check FAIL
    call :total FAIL
    echo FAIL_DLL > %MARK%
    exit /b 1
)
call :step_end dll_check OK
echo [OK] All DLLs present >> %LOG%

REM --- Summary ---
echo [STEP 6] Build complete! >> %LOG%
dir %RELEASE%\cleona.exe %RELEASE%\bin\cleona-daemon.exe %RELEASE%\bin\cleona-ipc.exe %RELEASE%\libsodium.dll %RELEASE%\liboqs.dll %RELEASE%\libzstd.dll >> %LOG% 2>&1
REM The total line is written BEFORE the end marker: win-deploy.sh reads the
REM log as soon as the marker exists.
call :total OK
echo ALL_DONE > %MARK%
echo [%date% %time%] Build finished successfully >> %LOG%
exit /b 0

REM --- helpers: step timing (see "Step timing" above) ---------------------
REM :tick VAR -- sets VAR to the centiseconds since midnight of %time%.
REM %time% is HH:MM:SS,cc (German) or HH:MM:SS.cc, the hour with a leading
REM blank before 10; the fields stand at fixed positions whatever the
REM separator. The "1xx-100" form keeps "08"/"09" from being read as octal.
:tick
set "_ct=%time: =0%"
set /a "%~1=((1%_ct:~0,2%-100)*3600 + (1%_ct:~3,2%-100)*60 + (1%_ct:~6,2%-100))*100 + (1%_ct:~9,2%-100)"
exit /b 0

REM :step_begin NAME
:step_begin
call :tick CLEONA_STEP_T0
echo [TIMING] %date% %time% begin %~1 >> %LOG%
exit /b 0

REM :step_end NAME RESULT (OK or FAIL) -- duration since the last :step_begin
:step_end
call :elapsed CLEONA_STEP_T0
echo [TIMING] %date% %time% end %~1 %~2 %_secs% s >> %LOG%
exit /b 0

REM :total RESULT (OK or FAIL) -- duration since the build started
:total
call :elapsed CLEONA_BUILD_T0
echo [TIMING] %date% %time% total build %~1 %_secs% s >> %LOG%
exit /b 0

REM :elapsed T0VAR -- sets _secs to "SECONDS.CC" since the tick in T0VAR; a
REM build that crosses midnight adds one day.
:elapsed
call :tick _ct1
set /a "_cs=_ct1-%~1"
if %_cs% lss 0 set /a "_cs+=8640000"
set /a "_s=_cs/100, _c=_cs%%100"
if %_c% lss 10 set "_c=0%_c%"
set "_secs=%_s%.%_c%"
exit /b 0

REM --- helper: verify one DLL, fall back to windows\runner\ ---
:checkdll
if not exist "%RELEASE%\%~1" (
    echo [WARN] %~1 missing in Release, copying from runner... >> %LOG%
    if exist "%PROJECT%\windows\runner\%~1" (
        copy "%PROJECT%\windows\runner\%~1" "%RELEASE%\" >NUL
    ) else (
        echo [FAIL] %~1 not found anywhere >> %LOG%
        set DLL_OK=0
    )
)
exit /b 0
