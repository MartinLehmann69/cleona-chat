import 'package:cleona/core/archive/windows_audio_decoder.dart';
import 'package:cleona/core/calls/plane_d_host.dart';
import 'package:cleona/core/calls/voice_lab_tone.dart';
import 'package:cleona/core/service/mycelium_seam.dart';
import 'package:cleona/core/storage/device_store.dart';
import 'package:cleona/core/storage/device_state_legacy.dart';
import 'package:cleona/core/update/data_port_http.dart';
import 'package:cleona/core/util/for_each_still_present.dart';
import 'package:cleona/core/util/host_interfaces.dart';
import 'package:cleona/core/platform/process_hardening.dart';
import 'package:mycelium/host.dart';
import 'package:mycelium/host_codes.dart' show HostCodes;
import 'package:mycelium/post_box_proof_of_work.dart'
    show depositProofOfWorkRunning;
import 'package:mycelium/start_step.dart';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:cleona/core/crypto/keyring_service.dart';
import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/identity/identity_manager.dart';
import 'package:cleona/core/identity/identity_remote_deletion.dart';
import 'package:cleona/core/identity/identity_context.dart';
import 'package:cleona/core/service/cleona_service.dart';
import 'package:cleona/core/service/notification_content.dart'
    show notificationProductName, reactionNotificationId;
import 'package:cleona/core/ipc/ipc_probe.dart';
import 'package:cleona/core/ipc/ipc_secret.dart';
import 'package:cleona/core/ipc/ipc_server.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/log/log_redaction.dart';
import 'package:cleona/core/log/redacted_console.dart';
import 'package:cleona/core/tray/native_tray.dart';
import 'package:cleona/core/tray/tray_status.dart';
import 'package:cleona/core/platform/app_paths.dart';
import 'package:cleona/core/platform/profile_move.dart';
import 'package:cleona/core/platform/daemon_stdio.dart';
import 'package:cleona/core/platform/linux_native_libraries.dart';
import 'package:cleona/core/service/calendar_wiring.dart';
import 'package:cleona/core/calendar/sync/local_caldav_hosting.dart';
import 'package:cleona/core/platform/desktop_notifier.dart';
import 'package:cleona/core/platform/windows_toast_notifier.dart';
import 'package:cleona/core/platform/windows_firewall.dart';
import 'package:cleona/core/update/binary_update_manager.dart';
import 'package:cleona/core/update/update_offer.dart';
import 'package:cleona/core/update/user_copy.dart';
import 'package:cleona/core/update/update_manifest.dart' show UpdateChecker;
import 'package:cleona/core/contact/contact_seed.dart';

/// Holds the machine-global single-instance flock (§15.1) for the entire
/// process lifetime. Top-level so it is NEVER garbage-collected — a block- or
/// method-scoped RandomAccessFile would be finalized once out of scope, closing
/// the fd and silently releasing the lock (observed 2026-05-30: a second daemon
/// then slipped past Guard 2 to the IPC-socket check).
RandomAccessFile? _machineGlobalLockRaf;

/// The marker with the UDP port that THIS run actually bound.
///
/// Purely for process coordination, like `cleona.pid` / `cleona.lock` /
/// `cleona.ready` / `cleona.sock` — it carries a port number and nothing
/// else. Written as soon as the V4.1 node is up; deleted on an orderly
/// stop and also by Guard 3 as soon as the recorded port is demonstrably
/// free (then the marker was the corpse of a run that no longer
/// exists).
///
/// It replaces reading `identities.json` in Guard 3 — see the
/// reasoning there (the port probed until S368 was bound by no
/// daemon).
const String _udpPortFilename = 'cleona.udp';

/// Process name behind [targetPid], or `null` when the process does not exist
/// or cannot be queried.
///
/// Used by Guard 0 to decide whether a PID from `cleona.pid` still belongs to a
/// daemon. Two properties matter and neither is optional:
///
///  * **Platform-correct.** The previous implementation called `kill -0` on
///    every platform. Windows has no `kill` (verified on the test VM: `where
///    kill` finds nothing), so `Process.runSync` threw `ProcessException` —
///    swallowed by a `catch (_)` meant for corrupt PID files, which made
///    Guard 0 a silent no-op there. Guard 1/2 still covered Windows (§15.1
///    names the machine-global lock as the authority), but the defence-in-depth
///    layer was missing.
///  * **Name-checked, not just alive-checked.** PIDs are recycled. A stale
///    `cleona.pid` whose number now belongs to an unrelated process would
///    otherwise block every future start. Callers compare against their OWN
///    process name rather than a hardcoded string, which stays correct for both
///    the AOT binary (`cleona-daemon`) and `dart run lib/service_daemon.dart`
///    in development.
String? _processNameOf(int targetPid) {
  try {
    if (Platform.isWindows) {
      // tasklist exits 0 even when nothing matches and reports the miss as
      // localized prose ("INFORMATION: Es konnten keine ..." on the German
      // test VM), so the text is useless as a signal. The CSV row is not:
      //   "cleona-daemon.exe","4840","Console","1","123.456 K"
      // Field 0 is the image name, field 1 the quoted PID.
      final r = Process.runSync(
          'tasklist', ['/FI', 'PID eq $targetPid', '/NH', '/FO', 'CSV']);
      if (r.exitCode != 0) return null;
      final line = (r.stdout as String)
          .split('\n')
          .firstWhere((l) => l.contains('"$targetPid"'), orElse: () => '');
      if (line.isEmpty) return null;
      final name = line.split('","').first.replaceAll('"', '').trim();
      return name.isEmpty ? null : name;
    }
    // Linux/macOS: `ps` exits non-zero when the PID is gone. `comm` is the
    // executable name without arguments, capped at 15 chars on Linux —
    // "cleona-daemon" (13) fits, and self-comparison makes the cap harmless
    // even if it did not.
    final r = Process.runSync('ps', ['-p', '$targetPid', '-o', 'comm=']);
    if (r.exitCode != 0) return null;
    final name = (r.stdout as String).trim();
    return name.isEmpty ? null : name;
  } on ProcessException {
    return null; // query tool unavailable — treat as "cannot confirm alive"
  }
}

/// Cleona service daemon — runs independently of the GUI.
/// One daemon, one port, one node — all identities active simultaneously.
void main(List<String> args) {
  // Architecture §23.10: live build on Linux disables core dumps and
  // cross-process memory access. Done before any key material is loaded.
  hardenLinuxProcessMemory(context: 'daemon');


  // Captured for the zone error handler: CLogger.get without profileDir
  // buffers NOTHING (key `daemon:null`, no file sink) — an uncaught error
  // logged that way is lost when the GUI drains the daemon's stderr
  // (S122: exit(99) left zero trace in any log).
  String? zoneLogBaseDir;
  runZonedGuarded(() async {
    final config = _parseArgs(args);

    if (config.exportContactSeed) {
      await _exportContactSeed(config);
      return;
    }

    zoneLogBaseDir = config.baseDir;
    final log = CLogger.get('daemon', profileDir: config.baseDir);
    if (ProfileMove.lastReport != null) log.info(ProfileMove.lastReport!);

    // S418 (W-1-D): a Windows daemon started without a redirection (autostart,
    // update and rollback scripts, scheduled tasks, a double click) would lose
    // its stderr — the only record of a Dart VM abort. It starts itself once
    // more through the GUI's launcher and ends; the launcher marks the second
    // start, so this happens at most once. Before every guard, lock and file
    // of this run: nothing has been taken that the second start would need.
    bool stderrIsTerminal;
    try {
      stderrIsTerminal = stderr.hasTerminal;
    } catch (_) {
      stderrIsTerminal = false; // no stderr handle at all (GUI subsystem)
    }
    if (windowsDaemonNeedsRelaunch(
        isWindows: Platform.isWindows,
        environment: Platform.environment,
        stderrIsTerminal: stderrIsTerminal)) {
      log.info('Started without stderr redirection — starting again through '
          'daemon-start.cmd so that a VM abort leaves its reason in '
          'logs/daemon-stdio.log');
      await CLogger.flushAll();
      await startWindowsDaemonWithStdioLog(
          config.baseDir, Platform.resolvedExecutable, args);
      exit(0);
    }
    // Where a lab daemon finds its lab tone switch (`voice_lab_tone.dart`);
    // only this process kind sets it, so no other process has a lab tone.
    VoiceLabTone.deviceDir = config.baseDir;

    log.info('Starting Cleona daemon...');
    log.info('Base dir: ${config.baseDir}');
    log.info('Port: ${config.port ?? "(auto — from identity)"}');
    log.info('DISPLAY: ${Platform.environment['DISPLAY'] ?? 'NOT SET'}');
    log.info('WAYLAND_DISPLAY: ${Platform.environment['WAYLAND_DISPLAY'] ?? 'NOT SET'}');
    // Flush the startup banner immediately so a crash before the 2s periodic
    // flush-timer doesn't swallow the log. Critical for diagnosing gui-00
    // 0.06-style failures where the daemon log appears empty post-mortem.
    await CLogger.flushAll();

    // S410, I-6: every library the daemon opens by name is there — or it
    // says which one is missing and ends, before anything else runs.
    await _exitIfNativeLibrariesMissing(log);

    // ── Single-Instance Guard ────────────────────────────────────────
    Directory(config.baseDir).createSync(recursive: true);

    // Guard 0 (defense-in-depth): PID-file alive check. Catches duplicates
    // even when cleona.lock was deleted externally (which defeats the flock
    // guard because the new file has a different inode).
    final pidPath = '${config.baseDir}/cleona.pid';
    try {
      final pidFile = File(pidPath);
      if (pidFile.existsSync()) {
        final otherPid = int.parse(pidFile.readAsStringSync().trim());
        if (otherPid != pid) {
          // Guard 0 may only fire when the PID still belongs to a daemon of
          // OUR kind. Comparing against our own process name covers both the
          // compiled binary and `dart run` without hardcoding either, and it
          // keeps a recycled PID in a stale cleona.pid from locking us out.
          final otherName = _processNameOf(otherPid);
          final ownName = _processNameOf(pid);
          if (otherName != null && ownName != null && otherName == ownName) {
            RedactedConsole.err(
              'ERROR: Cleona daemon already running (PID $otherPid). '
              'Stop the running process first before starting a new one.');
            log.info('Daemon PID $otherPid is still alive — exiting.');
            await CLogger.flushAll();
            exit(1);
          }
        }
      }
    } catch (_) { /* stale/corrupt PID file — proceed to flock guard */ }

    // Guard 1 (primary): advisory exclusive file lock (LOCK_EX|LOCK_NB).
    // The lock is released automatically when the winning process exits (fd
    // closed by kernel). IMPORTANT: never delete cleona.lock externally — the
    // flock is inode-based; deleting the file lets a second process create a
    // new inode and acquire its own lock, defeating the guard.
    final lockFile = File('${config.baseDir}/cleona.lock');
    // openSync gets its OWN try. Two reasons, both measured:
    //  1. It really can throw — a non-writable baseDir yields
    //     PathAccessException (EACCES), and `Directory.createSync` above is a
    //     no-op on an existing-but-unwritable dir, so it does not shield us.
    //  2. An escaping FileSystemException does NOT crash the daemon: the zone
    //     handler treats `is IOException` as survivable (see isSurvivable
    //     below), so there is no exit — and CLogger's 2s flush timer keeps the
    //     event loop alive. The result is a half-initialised zombie with no
    //     IPC and no port file. Same failure shape as W-1: not a clean death,
    //     but a wrong survival.
    // The catch below must stay separate from the lock() catch: an open error
    // is NOT "another daemon holds the lock", and reporting it as such sends
    // whoever reads the log hunting for a process that does not exist.
    final RandomAccessFile lockRaf;
    try {
      lockRaf = lockFile.openSync(mode: FileMode.write);
    } on FileSystemException catch (e) {
      RedactedConsole.err('ERROR: Cannot open lock file ${lockFile.path}: '
          '${e.osError?.message ?? e.message}');
      log.info('Lock file open failed: $e — exiting.');
      await CLogger.flushAll();
      exit(1);
    }
    try {
      await lockRaf.lock(FileLock.exclusive);
      lockRaf.writeStringSync('$pid\n');
    } on FileSystemException {
      RedactedConsole.err(
        'ERROR: Another Cleona daemon holds the lock file. '
        'Stop the running process first before starting a new one.');
      log.info('Another Cleona daemon already holds the lock — exiting.');
      await CLogger.flushAll();
      lockRaf.closeSync();
      exit(1);
    }
    // lockRaf stays open: lock is held until this process exits.

    // Guard 2 (machine-global, V3.1.72, §15.1): a fixed, profile-independent
    // lock so a SECOND daemon with a different --base-dir/--profile cannot
    // start on the same machine. The per-baseDir lock above is blind across
    // data roots — that was the V3.1.72 split-brain (~/.cleona vs
    // ~/.cleona/Cleona2 both started, inbound + GUI/IPC state diverged).
    // Bypass only via --ignore-single-instance in BETA builds (lab multi-instance).
    if (config.ignoreSingleInstance &&
        activeNetworkChannel == NetworkChannel.beta) {
      log.info('--ignore-single-instance (beta): machine-global guard skipped.');
    } else {
      // Path MUST be deterministic across launch contexts (start.sh, systemd,
      // ssh) — env vars like XDG_RUNTIME_DIR are not reliably set, so two
      // launches could pick different paths and defeat the guard. Use the
      // stable per-user home (AppPaths.home → USERPROFILE on Windows), as a
      // SIBLING of the profile dir so an E2E/profile wipe of ~/.cleona (which
      // deletes the inode-based cleona.lock and defeats Guard 0/1) does NOT
      // remove this lock.
      final globalLockPath = AppPaths.daemonLockPath;
      final globalLock = File(globalLockPath);
      try {
        globalLock.parent.createSync(recursive: true);
      } catch (_) {}
      // Same split as Guard 1, and here it matters more: at this point we
      // ALREADY hold the Guard-1 flock on cleona.lock. A zombie surviving an
      // open error would keep holding it, so every later start would fail with
      // "Another Cleona daemon holds the lock file" while no daemon is running
      // — a self-inflicted permanent lockout with a misleading message.
      try {
        _machineGlobalLockRaf = globalLock.openSync(mode: FileMode.write);
      } on FileSystemException catch (e) {
        RedactedConsole.err('ERROR: Cannot open machine-global lock $globalLockPath: '
            '${e.osError?.message ?? e.message}');
        log.info('Machine-global lock open failed: $e — exiting.');
        await CLogger.flushAll();
        exit(1);
      }
      try {
        await _machineGlobalLockRaf!.lock(FileLock.exclusive);
        _machineGlobalLockRaf!.writeStringSync('$pid\n');
      } on FileSystemException {
        RedactedConsole.err(
          'ERROR: Another Cleona daemon is already running on this machine '
          '(machine-global lock $globalLockPath held). One daemon per machine; '
          'use --ignore-single-instance (beta only) for lab multi-instance.');
        log.info('Machine-global single-instance lock held — exiting.');
        await CLogger.flushAll();
        _machineGlobalLockRaf!.closeSync();
        _machineGlobalLockRaf = null;
        exit(1);
      }
      // _machineGlobalLockRaf is top-level → never GC'd → lock held for the
      // entire process lifetime.
    }

    // §26.5: "automatic recovery if the app crashes within 30 s of an
    // update" — as early as possible, before the code that crashed runs
    // again. Until S407 the marker was only logged and `rollback` had no
    // caller (S392-11). The marker lies where `applyDesktopUpdate` writes
    // it (`AppPaths.dataDir`, `null` here), not under `config.baseDir`.
    // On Windows the running .exe cannot be overwritten in place: as for the
    // update itself, a helper script restores the bundle after this process
    // ended and starts daemon and window again.
    final updateStart = BinaryUpdateManager.startAfterUpdate(null);
    if (updateStart == UpdateStart.crashed) {
      final pending = BinaryUpdateManager.checkUpdatePending(null);
      log.warn('[update] the previous start of v${pending?['version']} ended '
          'within 30 s without an orderly shutdown — rolling back (§26.5)');
      if (Platform.isWindows) {
        final bat = BinaryUpdateManager.writeWindowsRollback(
            Platform.resolvedExecutable, null);
        if (bat != null) {
          final winPath = bat.replaceAll('/', '\\');
          log.warn('[update] spawning update-rollback.bat: $winPath — exiting');
          await Process.start('cmd.exe', ['/c', 'start', '/MIN', '', winPath],
              mode: ProcessStartMode.detached);
          await CLogger.flushAll();
          exit(0);
        }
        log.error('[update] no marker for the rollback — the update stays');
      } else if (!Platform.isLinux) {
        log.warn('[update] rollback on ${Platform.operatingSystem} is not '
            'built — the update stays');
      } else if (BinaryUpdateManager.rollback(Platform.resolvedExecutable, null)) {
        log.warn('[update] rolled back to the previous bundle — restarting');
        await _restartSelfLinux(log);
        await CLogger.flushAll();
        exit(0);
      } else {
        log.error('[update] rollback failed — the update stays');
      }
    } else if (updateStart == UpdateStart.first) {
      log.info('[update] first start after the update of '
          'v${BinaryUpdateManager.checkUpdatePending(null)?['version']}');
    }

    // Write PID file early so Guard 0 can detect us before we finish init.
    File(pidPath).writeAsStringSync('$pid\n');

    // Guard 2: the IPC endpoint belongs to another CLEONA daemon.
    //
    // ── "IS SOMETHING LISTENING" WAS A PROXY (finding 3, S370) ────
    //
    // Until S370 a bare `Socket.connect` stood here: if it succeeds, the
    // endpoint counts as taken. On Windows the port number is EPHEMERAL
    // (49152-65535) and sits in a file that survives a hard abort —
    // some other program gets it. Reproduced on 06.09.2026 on the build
    // VM with a plain PowerShell TcpListener: the daemon no longer
    // started, reported "Another daemon is listening on TCP port 49999"
    // (there was none) and did NOT DELETE the port file, because the
    // deletion lay in the `catch` branch. Permanent lock-out.
    //
    // Now the endpoint is QUERIED (`cleonaIpcEndpointAnswers`): since S403
    // with the open hello of the protected exchange — a Cleona daemon
    // answers it with its own hello, a foreign listener does not. (Until
    // S403: an authenticated `ping` with the token from the port file; the
    // token is gone, §22.1.)
    // Why no PID check: Guard 0 above already leaves the process when a
    // live PID with the same process name exists, the conjunction would
    // be dead code — and the job of Guard 2 is precisely the daemon that
    // Guard 0 and 1 have lost (`cleona.lock` AND `cleona.pid` deleted
    // from outside). There the endpoint is the only witness.
    //
    // An unconfirmed endpoint now ALWAYS clears away the port file
    // — even if something is listening there. That is the direction in
    // which this third bolt may fall: Guard 0 and Guard 1 carry the
    // single-instance promise (both proven in a run on Windows on 06.09.),
    // and a false "taken" locks the user out permanently.
    if (Platform.isWindows) {
      // Windows: TCP loopback — check port file (the port number, §22.1)
      final portFile = File('${config.baseDir}/cleona.port');
      if (portFile.existsSync()) {
        String? content;
        try {
          content = portFile.readAsStringSync();
        } catch (_) {
          content = null;
        }
        final endpoint = parseCleonaPortFile(content);
        final proven = endpoint == null
            ? false
            : await cleonaIpcEndpointAnswers(port: endpoint.port);
        if (proven) {
          RedactedConsole.err(
            'ERROR: Another Cleona daemon owns the IPC endpoint on TCP port '
            '${endpoint.port}. Stop the running process first.');
          log.info('Cleona daemon answered ping on TCP port '
              '${endpoint.port}, exiting.');
          await CLogger.flushAll();
          exit(1);
        }
        log.info('Stale cleona.port (${endpoint == null ? 'unreadable' : 'Port '
            '${endpoint.port}'}) — no Cleona daemon answered; removing it.');
        try { portFile.deleteSync(); } catch (_) {}
      }
    } else {
      // Linux/macOS: Unix Domain Socket
      final socketFile = File('${config.baseDir}/cleona.sock');
      if (socketFile.existsSync()) {
        try {
          final testSock = await Socket.connect(
            InternetAddress('${config.baseDir}/cleona.sock', type: InternetAddressType.unix),
            0,
          );
          testSock.destroy();
          RedactedConsole.err(
            'ERROR: Another daemon is listening on IPC socket. '
            'Stop the running process first.');
          log.info('Another daemon is listening on socket, exiting.');
          exit(1);
        } catch (_) {
          // Socket exists but not connectable — stale, remove it
          try { socketFile.deleteSync(); } catch (_) {}
        }
      }
    }
    // Check 3: UDP port already bound (catches orphaned daemons whose
    // lock file was deleted but are still holding the port). Dart sets the
    // process name to "dart:cleona-dae" (truncated to 15 chars), which makes
    // pkill -x matching unreliable and leaves killed-by-checksum but not
    // actually-killed processes around across redeploys.
    //
    // ── UNTIL S368 THIS CHECK MEASURED A PORT THAT NOBODY HOLDS ────
    //
    // It read the port from `identities.json` (`identities.first.port`) —
    // and exactly this port was **not** bound by the daemon between the CUT
    // and S374. `_startAllInner` computed `v41Port = nodePort + 1` back then
    // and passed ONLY that one to `startV41Node`; `nodePort` itself stayed
    // free. Re-measured on 05.09.2026 on a running daemon (profile
    // with `port: 34260`):
    //
    //     "[daemon] V4.1-Knoten gestartet auf Port 34261, 1 Identitäten"
    //     $ ss -lunap | grep pid=174331
    //     UNCONN 0 0  0.0.0.0:34261 ... fd=22
    //     UNCONN 0 0  0.0.0.0:41340 ... fd=26   (LAN entry)
    //     UNCONN 0 0  0.0.0.0:57123 ... fd=27
    //
    // 34260 appears on no line. So the check could not find a zombie
    // — and conversely would have fired on the next start if some
    // FOREIGN process happened to sit on 34260. A proxy that is wrong in
    // both directions.
    //
    // ── WHAT IT MEASURES NOW ──────────────────────────────────────────
    //
    // The port that a running daemon ACTUALLY bound. The daemon
    // writes it to `cleona.udp` on start-up (see
    // `_startAllInner`, next to `cleona.ready`) and clears it away on an
    // orderly stop. That is the same rank as `cleona.pid`,
    // `cleona.lock`, `cleona.ready`, `cleona.sock` — pure
    // process coordination, no identity knowledge.
    //
    // ── AND WHY NO LONGER FROM `identities.json` ──────────────────────
    //
    // In addition to the measurement error: since S368 the file is stored
    // encrypted (`identities.json.enc`, device-wide key from the
    // master seed). Here — before `IdentityContext.initCrypto` — there is
    // no keyring yet, hence no seed, hence no key. Pulling the keyring
    // forward is NOT an option: `initCrypto` explicitly requires that
    // `FirstStartWipe` is its first line, and `KeyringService.init` creates
    // `.keyring_salt`. The port therefore belongs where it originates —
    // to the run, not to the identity.
    int? probePort;
    try {
      final portFile = File('${config.baseDir}/$_udpPortFilename');
      if (portFile.existsSync()) {
        probePort = int.tryParse(portFile.readAsStringSync().trim());
      }
    } catch (_) { /* unreadable — then no port check */ }
    if (probePort != null) {
      try {
        final probe = await RawDatagramSocket.bind(InternetAddress.anyIPv4, probePort);
        probe.close();
        // Port was free — we can proceed
      } on SocketException {
        RedactedConsole.err(
          'ERROR: UDP port $probePort already in use. '
          'Stop the running process first.');
        log.info('Port $probePort already in use (orphaned daemon?), exiting.');
        exit(1);
      }
    }

    // Clear any stale ready-flag from a crashed previous instance. Ready-flag
    // is written only after ipcServer.start() succeeds (see `_startAllInner`).
    try {
      final readyFile = File('${config.baseDir}/cleona.ready');
      if (readyFile.existsSync()) readyFile.deleteSync();
    } catch (_) { /* non-fatal */ }

    // The same for the port marker: if we got this far, the port recorded
    // there was free — so the marker stems from a run that no longer
    // exists. Deleting it here keeps it self-healing; otherwise a value
    // would remain that at some point belongs to a foreign process and
    // rejects the next start for no reason.
    try {
      final portFile = File('${config.baseDir}/$_udpPortFilename');
      if (portFile.existsSync()) portFile.deleteSync();
    } catch (_) { /* non-fatal */ }

    // Init crypto
    SodiumFFI();
    OqsFFI().init();

    // ── Tray icon (FIRST, before anything else) ──────────────────────
    final isBeta = activeNetworkChannel == NetworkChannel.beta;
    final trayTooltip = isBeta ? 'Cleona Beta' : 'Cleona Chat';
    final tray = NativeTray();
    final iconPath = config.iconPath ?? _findIconPath(beta: isBeta);
    if (iconPath != null) {
      final ok = tray.init(
        iconPath: iconPath,
        tooltip: trayTooltip,
        logger: (level, msg) {
          if (level == 'warn') { log.warn(msg); } else { log.info(msg); }
        },
      );
      log.info('Tray icon: ${ok ? "OK" : "FAILED"} (icon: $iconPath, channel: ${activeNetworkChannel.name})');
    } else {
      log.warn('No tray icon found, running without tray');
    }

    // ── Multi-Service lifecycle management ───────────────────────────
    final lifecycle = _MultiServiceDaemon(config: config, log: log, tray: tray);
    await lifecycle.startAll();

    // ── Signal handling ───────────────────────────────────────────────
    // Windows only supports SIGINT (Ctrl+C), not SIGTERM/SIGHUP.
    // Log every signal — distinguishing "killed by signal" from "died spontaneously"
    // is the first forensic split when investigating a daemon crash (C-3).
    //
    // `CLogger.writeThrough()` FIRST (S407-KLEIN3): it writes what is still
    // buffered and puts every following line on disk before the call
    // returns. A signalled daemon often does not live to the flush at the
    // end of `shutdownAll` (session logout: SIGTERM + SIGHUP, the X server
    // goes at the same moment) — measured on a test node 09.10.2026, the shutdown
    // lines existed only in the console copy, which S395-2 no longer keeps.
    ProcessSignal.sigint.watch().listen((_) {
      CLogger.writeThrough();
      log.warn('SIGINT received — initiating shutdown');
      lifecycle.shutdownAll();
    });
    if (!Platform.isWindows) {
      ProcessSignal.sigterm.watch().listen((_) {
        CLogger.writeThrough();
        log.warn('SIGTERM received — initiating shutdown');
        lifecycle.shutdownAll();
      });
      // Ignore SIGHUP — daemon must survive when parent (GUI) exits or session changes
      try {
        ProcessSignal.sighup.watch().listen((_) {
          log.info('SIGHUP received — ignoring (daemon stays alive)');
        });
      } catch (_) {}
    }

    log.info('Cleona daemon running.');
  }, (error, stack) async {
    // C-3 forensics: an uncaught async error here used to be logged into the
    // in-memory buffer only, with flush running on a 2s timer — if the daemon
    // died before that tick, the stack trace was lost (B-4 crash 2026-05-14
    // 13:36 had exactly this pattern). Now: synchronous stderr write (lands
    // in wrapper-captured log immediately), then await flushAll.
    // Survivable errors (TimeoutException, SocketException) are logged but do
    // NOT terminate the daemon — they occur routinely when peers are
    // temporarily unreachable. Only truly unexpected errors exit(99).
    final msg = 'UNHANDLED ASYNC ERROR: $error\nStack:\n$stack';
    // A failed console write arrives here as an unhandled async error (Dart's
    // stdout/stderr flush asynchronously, so the exception escapes the
    // try/catch at the call site). Reporting it through stderr/CLogger below
    // would write to the same dead sink and generate the next error — the
    // feedback loop that killed the Windows daemon before it ever wrote
    // cleona.port. Shut the console down first, then report to file only.
    if (error is FileSystemException && CLogger.consoleEnabled) {
      CLogger.disableConsole('zone');
    }
    if (CLogger.consoleEnabled) {
      try { RedactedConsole.err(msg); } catch (_) { CLogger.disableConsole('zone'); }
    }
    try {
      final log = CLogger.get('daemon', profileDir: zoneLogBaseDir);
      log.error(msg);
      await CLogger.flushAll();
    } catch (_) {}
    // Sync fallback sink — survives even if CLogger's buffer/flush path is
    // the thing that broke: append directly next to the regular logs.
    try {
      if (zoneLogBaseDir != null) {
        // This sink bypasses CLogger's BUFFERING, not its
        // REDACTION. `LogRedaction.apply` is a pure function without
        // state in CLogger — it holds even when exactly the
        // flush path is what is broken. Measured on 06.09.2026, otherwise
        // a home path lay here in plain text.
        File('$zoneLogBaseDir/daemon-crash.log').writeAsStringSync(
            '${DateTime.now().toIso8601String()} ${LogRedaction.apply(msg)}\n',
            mode: FileMode.append, flush: true);
      }
    } catch (_) {}
    final isSurvivable = error is TimeoutException ||
        error is SocketException ||
        error is IOException ||
        (error is StateError && error.message.contains('DhtRpc disposed'));
    if (!isSurvivable) exit(99);
  });
}

/// Runs ONE V4.1 node with SEVERAL CleonaServices (one per identity).
class _MultiServiceDaemon {
  final _DaemonConfig config;
  final CLogger log;
  final NativeTray tray;

  /// Carries readiness and connection level to the tray (§22.9).
  ///
  /// EVENT-DRIVEN, no timer: [_bindIdentityToTray] hooks itself
  /// onto `service.onStateChanged` — the same edge the IPC server
  /// already uses. No network traffic arises (working rule 5), and
  /// the binder only passes on what has changed.
  late final TrayStatusBinder _trayStatus =
      TrayStatusBinder(sink: tray.updateStatus);

  /// The ONE mycelium host of this process (S387, V4.2 §4.5.1): one node,
  /// one port, one mailbox per identity. Replaces `V41Runtime` +
  /// `V41Host` per identity.
  ///
  /// It holds the wire and the state checker — `shutdownAll()` MUST
  /// stop it, otherwise a timer keeps the Dart VM alive.
  Host? _host;

  /// The stop of `_host` under way or done ([_hostStop]).
  Future<void>? _hostStopping;

  /// The start of a host under way ([_hostAttach]) — a second identity that
  /// needs a host meanwhile waits for it instead of starting another one on
  /// the same port (§11.1).
  Future<Host>? _hostStarting;

  /// The host whose last mailbox left ([onLastMailboxLeft]) — it stops in a
  /// later event; no new mailbox is registered at it (S449 P10R-3).
  Host? _hostLeft;

  /// The port the last host bound — the device's one data port (§11.1), on
  /// which a host started again at runtime binds ([_hostAttach]).
  int? _hostPort;

  /// The seed of `_host`'s key (`hostKey`, set on start) — held for the
  /// methods without the start method's local `masterSeedForHost`. The port
  /// mapping at the network change no longer needs it: the one entry
  /// (`networkChangeEdge`) knows the host's key itself.
  Uint8List? _masterSeedForHost;

  /// The HTTP delivery at the host port (§26.6.5, S386 part A).
  DataPortHttp? _delivery;
  final Map<String, CleonaService> _services = {}; // nodeIdHex → service

  /// The one update offer of this daemon (§26.5.4: one node, one
  /// offer across all identities). It originates in [_startAllInner] and
  /// is bound there to the services' callbacks; it is held here
  /// because [_updateManifestAsk] must reach it at the edges (E-9,
  /// package 10 = A). Before the first start it is `null` — then there is
  /// also nothing to repeat.
  UpdateOffer<CleonaService>? _updateOffer;
  final Map<String, IdentityContext> _contexts = {}; // nodeIdHex → context
  IpcServer? _ipcServer;
  /// Reminders and the external-sync cadence (§18.1.6, §18.2) — the same
  /// wiring the app process uses (`calendar_wiring.dart`).
  CalendarWiring? _calendar;

  /// §22.6 — Linux: "notifications via `notify-send`/D-Bus" (the session
  /// bus, no program); Windows: "toast notifications" through the bundled
  /// helper `cleona-notify.exe` (one process per notification, title and
  /// text over its standard input). macOS has no backend yet; there a
  /// service posts nothing.
  late final SystemNotifier? _desktopNotifier = Platform.isLinux
      ? DesktopNotifier(warn: log.warn, appName: _productName)
      : Platform.isWindows
          ? WindowsToastNotifier(
              appId: WindowsToastNotifier.appIdFor(activeNetworkChannel),
              displayName: _productName,
              iconPath: WindowsToastNotifier.iconPathFor(
                  AppPaths.bundleDir, activeNetworkChannel),
              helperPath:
                  WindowsToastNotifier.helperPathFor(AppPaths.bundleDir),
              warn: log.warn,
              trace: log.debug)
          : null;

  /// The product name the system notifications are shown under — the
  /// `ProductName` of the Windows setup (`cleona-setup.iss`).
  /// The same name a notification without content carries as its title.
  String get _productName => notificationProductName(activeNetworkChannel);

  /// Language of the text this process words itself — how long until a
  /// reminded event starts: that of the operating system until the GUI
  /// reports its own (the same edge as the tray, `onUiLocale`).
  String _notificationLocale = trayLocaleCode();

  /// Windows: the audio decoder of voice transcription is the bundled
  /// cleona-play (`--decode-wav`, Media Foundation). Windows ships no
  /// `ffmpeg`, and §27.7 allows it only the bundled helpers (S436 R-11b).
  /// Linux keeps `ffmpeg`. Set BEFORE `startService()`, which hands the
  /// decoder to the transcription service it creates.
  void _bindAudioDecoder(CleonaService service) {
    if (Platform.isWindows) {
      service.setPlatformAudioDecoder(WindowsAudioDecoder.decodeToWav);
    }
  }

  /// One way for incoming messages and due reminders (§22.8 "What a system
  /// notification shows"): the title and the text the service decided on —
  /// the same two the Android notification gets — go to the platform's
  /// notification service (the session bus on Linux, the toast helper on
  /// Windows), and nowhere else. A later
  /// notification under the same identifier (a conversation, a reminder)
  /// replaces the earlier one.
  void _bindDesktopNotifications(CleonaService service) {
    // The words of an invitation notification (S407 G-2) in the language
    // the GUI reported — the same as a reminder's.
    service.notificationWords = (key) => trayTranslate(key, _notificationLocale);
    final notifier = _desktopNotifier;
    if (notifier == null) return;
    service.onPostDesktopNotification = (title, body, notificationId) =>
        notifier.post(summary: title, body: body, key: notificationId);
    // §22.8 "A reaction" (S437 E-4 K-3): one reaction notification per
    // conversation, the newest replaces the one before (Signal-Desktop's one
    // slot). Its own key, so it never replaces the message notification. A
    // removal or reading takes nothing away here — the desktop notifiers
    // cannot withdraw a shown notification, for messages neither.
    service.onReactionNotification = (u) {
      final line = u.addedLine;
      if (line == null) return;
      notifier.post(
          summary: line.title,
          body: line.body,
          key: reactionNotificationId(u.conversationId));
    };
  }

  Timer? _statusTimer;
  Timer? _networkPollTimer; // Windows-only: 30s poll fallback for network changes
  Process? _networkMonitor;
  Timer? _triggerTimer;
  Timer? _heartbeatTimer;
  Timer? _socketWatchdog;
  DateTime? _heartbeatLastAt;
  int _heartbeatTick = 0;
  _CpuSample? _heartbeatCpu; // S462 L10-8 measurement M-3
  bool _running = false;

  _MultiServiceDaemon({
    required this.config,
    required this.log,
    required this.tray,
  }) {
    tray.onShowWindow = () {
      log.info('Tray: Anzeigen');
      _launchGui();
    };
    tray.onStop = () => stopAll();
    tray.onStart = () => startAll();
    tray.onQuit = () => shutdownAll();

    // Periodically check if the GUI requests service start
    _triggerTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      _checkStartTrigger();
    });
  }

  void _checkStartTrigger() {
    final triggerFile = File('${config.baseDir}/cleona.start');
    if (triggerFile.existsSync()) {
      triggerFile.deleteSync();
      if (!_running) {
        log.info('Start trigger from GUI detected');
        startAll();
      }
    }
  }

  Future<void> startAll() async {
    if (_running) return;
    _running = true;
    log.info('Service is starting...');

    // §4.5.2: Initialize crypto subsystem (shared sequence — S106 fix)
    await IdentityContext.initCrypto(config.baseDir);

    // Load all identities. S451 (W-2): each start step says its duration
    // ([startStep], a measurement — `mycelium/berichte/S451-RCA-WIN-START.md`).
    final mgr = IdentityManager(baseDir: config.baseDir);
    final List<Identity> identities;
    try {
      identities = startStep('load identities', log.info, mgr.loadIdentities);
    } on KeyringEntryUnreadable catch (e) {
      // S413 (finding D): the master seed is present but the keyring does
      // not open it (Windows: DPAPI refuses `master_seed.dpapi`). The
      // device database opens only under a key from that seed. No crash:
      // the GUI offers the restore from the 24 words, which deletes the
      // profile first (§13.5.2) and then sends the start trigger.
      log.error('Master seed present but not readable ($e) — not starting; '
          'restore from the 24 words in the GUI (§13.5.2). Waiting for the '
          'cleona.start trigger.');
      _running = false;
      return;
    }
    // Directories earlier deletions had to leave behind (§14.7 row 17).
    // BEFORE the return below: a device that was locked out has no identity
    // left, and it is the one with such a directory (S469 00W12-C).
    startStep('directories left over', log.info, mgr.removeDirectoriesLeft);
    if (identities.isEmpty) {
      log.warn('No identities found — waiting for GUI setup (cleona.start trigger)');
      _running = false;
      return;
    }

    try {
      await _startAllInner(identities, mgr);
    } catch (e, stack) {
      log.error('Service start failed: $e');
      log.error('Stack: $stack');
      // Critical: exit on startup failure (e.g. port already in use).
      // Without this, the daemon stays alive as a zombie — holding the lock
      // file but without transport, socket, or any useful functionality.
      await shutdownAll();
    }
  }

  Future<void> _startAllInner(List<Identity> identities, IdentityManager mgr) async {

    // Use configured port, or first identity's port
    // THE DEVICE'S PORT, not that of the first identity (S374, §11).
    // `identities.first.port` stood here until S374 and made a
    // LIST POSITION the decisive quantity: deleting the first
    // identity silently changed the bound port of the whole device,
    // along with firewall exception, port mapping and every published
    // entry hint.
    final nodePort = config.port ??
        startStep<int>('device data port', log.info, () => mgr.deviceDataPort);

    // Routing table stored in base dir (shared across identities)
    final routingDir = config.baseDir;
    Directory(routingDir).createSync(recursive: true);

    // Create primary identity context (shared sequence — S106 fix)
    final primaryId = identities.first;
    final masterSeed = startStep('master seed', log.info, mgr.loadMasterSeed);

    final primaryCtx = await startStepAsync('primary identity context',
        log.info, () => IdentityContext.createFromIdentity(
      identity: primaryId,
      baseDir: config.baseDir,
      masterSeed: masterSeed,
    ));

    // The directory is now only needed for the entry pool and the
    // node keys; the V3 routing table for which it was originally
    // created no longer exists.
    if (routingDir.isEmpty) throw StateError('routingDir leer');

    // Register primary identity
    _contexts[primaryCtx.userIdHex] = primaryCtx;

    // Create contexts for all other identities (shared sequence — S106 fix).
    // initKeys() runs in isolates (PQ-Keygen 15-30s on fresh profiles) —
    // parallelize so total startup time does not scale linearly with identity count.
    final secondaryFutures = <Future<IdentityContext>>[];
    for (var i = 1; i < identities.length; i++) {
      secondaryFutures.add(IdentityContext.createFromIdentity(
        identity: identities[i],
        baseDir: config.baseDir,
        masterSeed: masterSeed,
      ));
    }
    final secondaryCtxs = await startStepAsync('further identity contexts',
        log.info, () => Future.wait(secondaryFutures));
    for (final ctx in secondaryCtxs) {
      _contexts[ctx.userIdHex] = ctx;
    }

    // ── THE ASSERTION FROM `NodeHost.adoptIdentities` (carried over, CUT) ─
    //
    // `NodeHost.adoptIdentities` threw if the passed view was empty
    // or did not contain the primary identity. The reason was a
    // field finding: `_contexts.values` is a LIVE view on a map
    // that the caller has yet to fill. If the call stood one line too
    // early, the node registered NOTHING, but started up completely —
    // and afterwards discarded every service-routed frame. Between
    // 8b387931 and S348 exactly that was in the field: no contact came
    // about. A quiet nothing was the most expensive outcome.
    //
    // The registration itself went away with `CleonaNode` — V4.1
    // hangs on the service per identity via `attachV41`, there is no
    // identity table at the node any more. THE CHECK STAYS, because the
    // error class stays: the loop further below that calls
    // `attachV41` runs over the same live view, and if it runs zero times,
    // the delivery layer hangs on nothing. The outcome would be the same:
    // daemon up, everything silent.
    if (_contexts.isEmpty) {
      throw StateError('Identity collection is empty — the V4.1 delivery '
          'would hang on nothing, and the daemon would start up mute. Called too '
          'early?');
    }
    if (!_contexts.values.any((ctx) => identical(ctx, primaryCtx))) {
      throw StateError('The primary identity is missing from the collection '
          '(primary=${primaryCtx.displayName}, all=${_contexts.length}).');
    }

    // ── THE V3 RECEIVE SIDE IS GONE (CUT, 31.08.) ────────────────────
    //
    // 216 lines stood here: `host.wireReceive(...)` with the
    // ApplicationFrame dispatcher (KEM try loop over all hosted
    // identities) and the infrastructure switch with 24 `MessageType`
    // selectors (CONTACT_REQUEST, FRAGMENT_*, PEER_*, SYSCHAN_*,
    // DEVICE_KEM_*, POLL_ANON_*, GUARDIAN_*), plus
    // `host.wireEvents(onPeersChanged:)`.
    //
    // IT IS A PURE SELECTOR LIST OVER A WIRE THAT NO LONGER
    // EXISTS. `InfrastructureFrameV3`/`NetworkPacket` originated in
    // `CleonaNode`; without the node nobody calls the hooks, and no
    // frame of this kind reaches this process. The handlers on the
    // service side fell with the ten `cleona_service_v3_*.dart`.
    //
    // V4.1 receives at a different place: `attachV41` (further below)
    // hooks in the read side per identity — `V41Host.accept`,
    // `MessageSealer.open`, `Aggregate.unpack`. There is nothing here to
    // carry over, only to take away.
    //
    // OPEN AND REPORTED: `onPeersChanged` was the signal with which the
    // UI learned about address changes via `service.onStateChanged`.
    // V4.1 today has no producer for it.

    // Windows: check the inbound firewall rule for the daemon (no rights
    // needed; setting it is the elevated step of setup and GUI). Not
    // awaited: PowerShell takes a moment, and nothing of the start waits
    // for the answer.
    if (Platform.isWindows) {
      unawaited(_checkWindowsFirewallRule(primaryCtx.deviceStoreForWrite()));
    }

    // ── THE V4.1 NODE IS NOW THE START PATH (CUT, 31.08.) ─────────
    //
    // Up to here stood `await host.start()` — the V3 node —, and the
    // V4.1 delivery was hung alongside 90 lines further below.
    // The other way round does not work: `CleonaService` gets its `port` from
    // this node, so it must stand BEFORE the service loop.
    //
    // §4.11.9 Infrastructure Rendezvous went away with it and is
    // NOT replaced: its only consumer in `lib/` was
    // `CleonaNode.infraRendezvousManager` (re-measured over `lib/` and
    // `bin/` — otherwise only comments and `smoke_rendezvous_secret_
    // rotation.dart`). V4.1's external rendezvous is a different
    // thing and already lies IN `startV41Node`: step 3 of the
    // entry cascade via `ExternalEntrySource` + `NostrRendezvous`
    // (`v41_attach.dart:384-397`). Running two rendezvous systems
    // side by side would be the duplication that this cut
    // removes.
    // ── THE ENVELOPE FOR `node_keys.enc` AND THE POOL (S362) ───────
    //
    // Until S362 `FileEncryption(baseDir: …)` stood here WITHOUT a key —
    // the legacy path from `file_encryption.dart:23`, which loads
    // OR CREATES `db.key`: 32 random bytes in the SAME directory as the
    // ciphertext. Against a second local user that holds (`0600`), against
    // a stolen device, a disk image or a backup it does not.
    //
    // The right key is the DEVICE-WIDE, seed-derived one:
    // `node_keys.enc` and the entry pool are per NODE, not per
    // identity (§2.6 "per-node", §3.5.2 "node-level, identity-free"),
    // and lie at the profile root directory — the same class as
    // `device_keys.bin`, which already lies under `deriveSharedFileEncKey`
    // (`identity_context.dart:407-409`). `deriveFileEncKey(seed, hdIndex)`
    // would be wrong here: it would give one envelope PER IDENTITY for a
    // file of which there is exactly one.
    //
    // (Until S438 existing files migrated from a found `db.key` to this key
    // in `KeyMigration.migrateDeviceScopedFiles`; that fell with `NodeKeys`
    // and the `db.key` paths, inventory W3 C1/C7, v4_2 §4.5.2.)
    //
    // `null` means "no master seed" (linked device, §7.6.2) and
    // deliberately falls back to the legacy path: there is nothing to derive
    // there, and a node without `node_keys.enc` would not be reachable.
    //
    // S387: `node_keys.enc` no longer has a reader with the V4.1 node. The
    // key stays — it is the key of the device database (`hostKey`), which
    // holds the node's own state since S403 (`hostRecordsIn`), the same
    // class.
    final masterSeedForHost = masterSeed;
    // Held for the network-change edge of the port mapping (task D),
    // which lies in a separate method (`_startNetworkMonitor`).
    _masterSeedForHost = masterSeedForHost;

    // ── THE PORT IS THE ONE PASSED IN. THE `+1` OFFSET IS GONE (S374) ─
    //
    // `nodePort + 1` stood here. The `+1` was the COEXISTENCE OFFSET from
    // the time when V3 and V4.1 ran on the same host: introduced
    // with the CUT commit `62151c46` (31.08.2026), whose prior state
    // started both nodes side by side —
    //
    //     port: nodePort,        // V3
    //     port: nodePort + 1,    // V4.1 alongside
    //
    // With the cut V3 fell. The offset stayed and thereby went from
    // fallback port to the ONLY port: nobody has bound `nodePort`
    // since.
    //
    // For a node with a randomly drawn port that is invisible. For
    // the bootstrap it is deadly, because its port is not a free
    // choice but nailed down externally — the firewall opens 8081 for
    // beta (live 8080). Measured on 07.09.2026 on the bootstrap:
    // started with `--port=8081`, logged `Port: 8081`, but bound
    // and announced 8082; `ss -ulnp` showed 8081 on no line.
    // So the port forwarding pointed to a port without a listener,
    // and the announced address to a port without forwarding.
    //
    // The reasoning for keeping it that formerly stood here
    // (neighbours would have `nodePort + 1` in still valid
    // entry records) does not hold: V4.1 knows no
    // legacy-data compatibility, and a special case only for the
    // bootstrap would be exactly what the owner decision from S372
    // rules out — "only the bootstrap may have a fixed port,
    // announced in the ContactSeed, WITHOUT a special case in code".
    //
    // Side effect that is healed along with it: `DataPort.drawDataPort()`
    // excludes `lanDiscoveryPort` (41338) and `browserUnsafePort`
    // (10080). With the offset this exclusion protected the
    // wrong value — a draw of 41337 bound 41338, one of 10079
    // bound 10080, and 41339 bound `kLanEntryPort` (41340), which is not
    // on the list at all. Without the offset the exclusion again applies
    // to the port that is also bound.
    //
    // The same cut at the two other start paths:
    // `lib/main.dart` (GUI in-process) and
    // `lib/core/platform/ios_background_fetch.dart`.
    //
    // S387: the port is now bound by the mycelium host — and it starts
    // AFTER the service loop (see there, `hostStart`). The services
    // get the device port in advance; `serviceRegister` sets it on
    // attachment to the one actually bound.

    // ── THE UPDATE IS OFFERED, NOT INSTALLED (S387) ─────────────
    //
    // Owner decision 14.09.2026 (v4_2 §26.5.4, §26.6.1 steps 4-6):
    // collect automatically, only offer what is finished, install ONLY
    // after the click. Here stood "Auto-download + auto-install for daemon
    // (no GUI to click)" — the daemon installed immediately on `ready`. That
    // was right as long as `ready` only came after the download click; since
    // collecting runs automatically, it would be an installation without
    // consent. The click comes as IPC `apply_update` from the GUI
    // (`ipcServer.onApplyUpdate` below).
    //
    // Collecting happens at ONE identity — the first one that reports an
    // in-network distributed manifest; all read the same (`UpdateOffer`).
    final updateOffer = _updateOffer = UpdateOffer<CleonaService>(
      assemble: (svc, manifest) => svc.startInNetworkUpdate(manifest),
      install: (svc) async {
        final mgr = svc.binaryUpdateManager;
        if (mgr == null) {
          log.warn('apply_update: no binaryUpdateManager');
          return UpdateInstall.notReady;
        }
        log.info('apply_update: user agreed — installing '
            'v${mgr.targetVersion}');
        return _applyAndRestart(mgr, log, shutdownAll);
      },
      isNew: (a, b) => UpdateChecker(log: log).isNewer(a, b),
      report: log.info,
      expect: (svc, manifest) => svc.updateTargetExpect(manifest),
      endedWithoutResult: (svc) =>
          svc.onUpdateStateChanged?.call(BinaryUpdateState.idle, 0.0),
    );

    // Create and start a CleonaService for each identity
    for (final ctx in _contexts.values) {
      final service = CleonaService(
        identity: ctx,
        displayName: ctx.displayName,
        // The device port in advance; the host binds it after this loop,
        // and `serviceRegister` sets the one actually bound (S387).
        port: nodePort,
      );
      // S388: here a `--bootstrap` mode accepted every contact request
      // AUTOMATICALLY. V4.2 §12.5: "A contact exists only after an explicit
      // acceptance" — and §11.7: no node has a special role. Removed.
      // Wire badge count to tray icon
      service.onBadgeCountChanged = (count) => _updateTrayBadge();
      // §22.9: readiness and connection level to the tray. MUST stand
      // here and not later — `IpcServer` chains the existing
      // `onStateChanged` at construction (ipc_server.dart:203). Whoever
      // registers afterwards displaces the IPC broadcast; whoever registers
      // before is called along by it.
      _bindIdentityToTray(ctx.userIdHex, service);
      _bindRemoteDeletion(ctx.userIdHex, service);
      service.onIdentityFound = _startRecoveredIdentity; // §13.7
      _bindDesktopNotifications(service);
      _bindAudioDecoder(service);
      _bindUpdateOffer(service, updateOffer);
      await service.startService();
      _services[ctx.userIdHex] = service;
      // ── S369: THE NAME MOVED FROM `info` TO `debug` ───────
      //
      // Owner decision of 02.09.2026 ("display names only on
      // debug", recorded in `smoke_log_kein_nutzerinhalt_guard.dart`).
      // This line did not keep it — and the guard still reported
      // green, because it only read `_log.` and the daemon calls its logger
      // `log` (`:481`, `final CLogger log;`). Measured 06.09.2026: the
      // narrow rule saw 1237 calls, a rule without underscore sees
      // 1342 — 105 calls via `debug` were never checked, and among them
      // lay exactly these three.
      //
      // The damage is the same as the one closed by S368, only under
      // a different file name: the line wrote the display name
      // NEXT TO the user ID into `identities/<id>/logs/cleona_*.log` — in
      // plain text, retained 3 days (live) or 7 days (beta), and sendable
      // to third parties via the bug log channel (§9.5).
      //
      // The IDENTIFIER stays on `info`: it is the routing quantity that
      // is on the wire anyway, and `cleona_service.dart:1631`
      // has always logged it likewise.
      log.info('Service started: ${ctx.userIdHex.substring(0, 16)}...');
      log.debug('Service started — displayName="${ctx.displayName}"');
    }

    // ── THE ONE HOST, ONE MAILBOX PER IDENTITY (S387) ─────────────
    //
    // Replaces `startV41Node` (before the loop) and `attachV41` per
    // identity. AFTER the service loop, because the host collects and
    // delivers immediately on start — an incoming message to a service that
    // has not yet loaded its conversations would be receipted and lost.
    // What `startService` sends beforehand lies in the outbox and goes
    // to the mailbox on attachment (`serviceRegister`).
    //
    // `attachV41` also set `binaerQuellenAusEintritt` and the
    // cover filling (`naechsterTarnfuellungsBlock`/`nimmTarnfuellungsBlock`)
    // here. Neither has a carrier at the mycelium host; since S388 the update
    // goes via `attachUpdateToService` (manifest slot + fetch path, §26.5.4/§26.6.1).
    await _hostUp(_services.values.toList(), nodePort);

    // (The boot-window gate `_servicesReady` stood here. It held back the
    // V3 receive hooks during start-up and afterwards had
    // no reader any more — gone together with the hooks.)

    // Save updated nodeIdHex values
    mgr.saveIdentities(identities);

    // IPC socket — ONE socket for all identities
    final socketPath = '${config.baseDir}/cleona.sock';
    final ipcServer = IpcServer(
      services: _services,
      socketPath: socketPath,
      defaultIdentityId: primaryCtx.userIdHex,
      // §22.1: the secret of the connection, from the device database —
      // read at every connection, so that a database the watchdog created
      // anew (and its new secret) applies from the next connection on.
      connectionSecret: () {
        final seed = _masterSeedForHost;
        if (seed == null) {
          throw StateError('no master seed — the device database, and with '
              'it the secret of the connection, cannot be opened');
        }
        return ipcConnectionSecretForDaemon(config.baseDir, seed);
      },
      profileDir: config.baseDir,
    );
    // §17.5 / N-1 (S461 V-1): camera, codec and picture of a desktop call
    // run in the window process; the daemon carries the call and passes the
    // frames through. Every identity's call service gets the relay's
    // factories — without a window they answer `notSupported`.
    ipcServer.enableVideoRelay();
    ipcServer.onCreateIdentity = _createIdentityAtRuntime;
    ipcServer.onDeleteIdentity = _deleteIdentityAtRuntime;
    ipcServer.onCalDAVServerGetState = _localCalDav.state;
    ipcServer.onCalDAVServerSetEnabled = _localCalDav.setEnabled;
    ipcServer.onCalDAVServerRegenerateToken = _localCalDav.regenerateToken;
    ipcServer.onCalDAVServerSetPort = _localCalDav.setPort;
    if (Platform.isWindows) {
      ipcServer.onWindowsFirewall = ({required bool recheck}) async {
        final running = _windowsFirewallCheck;
        final WindowsFirewallState state;
        if (recheck) {
          // S426 W-2 (53.F01): a recheck asks for the rules as they are now.
          // A check already running may have read them before the change
          // that prompted the request (the elevated helper deletes, then
          // adds) — joining it returned "missing" after the rule stood.
          // Wait for it to end, then check again; requests that wait
          // together still share the one new check.
          if (running != null) {
            try {
              await running;
            } catch (_) {}
          }
          state = await _checkWindowsFirewallRule(
              primaryCtx.deviceStoreForWrite());
        } else {
          state = running != null ? await running : _windowsFirewall;
        }
        return {'state': state.name, 'exe': Platform.resolvedExecutable};
      };
    }
    // The click on [Install] — the ONLY way to installation.
    // Formerly this place asked the manager of the PRIMARY service; since
    // S387 whoever reports first collects, and exactly that one installs.
    ipcServer.onApplyUpdate = () async {
      final ok = await updateOffer.consent();
      if (!ok) {
        log.warn('apply_update: not installed '
            '(state ${updateOffer.state.name}, '
            'running=${updateOffer.installedCurrently})');
      }
    };
    ipcServer.onCommandDispatched = (cmd) {
      log.info('IPC cmd: $cmd');
    };
    // ── THE TRAY'S LANGUAGE COMES FROM THE GUI (V-10-a = b) ───────────
    //
    // Without this edge the tray status text showed the language of the
    // OPERATING SYSTEM, not the one chosen in the GUI. The code travels as a
    // field on an IPC request that is made anyway — no round trip of its own,
    // no timer, no network traffic.
    ipcServer.onUiLocale = (code) {
      log.info('Tray language from the GUI: $code');
      tray.setLocale(code);
      _notificationLocale = code;
    };
    // ── OPENING THE WINDOW ASKS THE POST BOX (V4.2 §8.2, S403) ───────────
    //
    // "Once at start; again when the network changes; again when the user
    // opens the application." The edge is the server's (no window to be
    // seen -> a window to be seen); ONE round of questions, no timer. The
    // counterpart of the life-cycle edge in `main.dart` — which is also a
    // moment of the update (§26.5.4 "when the user opens the application"):
    // the manifest is asked and the known target retried (S406-UPDPKG P5;
    // until S406 the daemon's surface opening was no update moment,
    // S406-UPD2 finding B-6).
    ipcServer.onUserInterfaceOpened = () {
      final w = _host;
      // S407-OLAPPW W-2: post box AND the day-key notices still due (§8.2).
      if (w != null) {
        unawaited(w.applicationOpened());
        // §16.2.5 "Delivery state": the posts on the shared key that are
        // not placed yet are deposited again at this edge (§8.2, §9.3).
        sharedKeyResendEdge(w, report: log.info);
      }
      unawaited(_updateManifestAsk(moment: 'app opened'));
    };
    await ipcServer.start();
    _ipcServer = ipcServer;
    log.info('IPC server started — port file written, profileDir=${config.baseDir}');

    // PID file already written early (Guard 0 needs it before init completes).

    // Calendar reminders (§18.1.6) and the external-sync cadence (§18.2)
    // for every identity — the one wiring shared with the app process.
    _calendar = CalendarWiring(services: () => _services, report: log.info)
      ..start();

    // Local CalDAV server (§23.8.7) — exposes each identity's calendar as
    // a CalDAV endpoint on 127.0.0.1 so desktop calendar apps (Thunderbird
    // / Outlook / Apple Calendar / Evolution) can sync directly against
    // the daemon without any external server. Opt-in; disabled by default.
    await _localCalDav.start();

    // §26.5.4: 30 s after the start the daemon counts as healthy. Marker and
    // backup go only when no window started or the window is healthy too —
    // "the app" includes the window (owner 19.10.2026, S407-RUECKNAHME R-2;
    // the window's part: `GuiUpdateStart`). The crash check itself runs at
    // the very start (above).
    Timer(const Duration(seconds: 30), () {
      BinaryUpdateManager.markDaemonHealthy(null);
    });

    // (§19.6 auto-download + auto-install callbacks are wired in the
    // service creation loop above, before startService().)

    // Periodic timers
    _statusTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      if (!_running) return;
      final svcNames = _services.values.map((s) => s.displayName).join(', ');
      // `host.peerCount` were Kademlia peers of the V3 routing table.
      // The V4.1 replacement is NOT the same quantity and is therefore also
      // not named so: `V41Node.status` names slots, sessions by
      // direction and the readiness — evidence instead of acquaintance
      // (§22.7).
      final w = _host;
      log.info('Status: ${w == null ? "no mycelium host" : "mycelium port=${w.port} "
          // S394 V4: a neighbour is a NODE; the addresses are counted apart.
          "neighbours=${w.node.neighbourhood.count} "
          "(addresses ${w.node.neighbourhood.all.fold<int>(0, (s, n) => s + n.addresses.length)}) "
          "mailboxes=${w.mailboxes.length}"}, '
          'identities=${_services.length} [$svcNames]');
    });

    // Heartbeat (5s) for main-event-loop liveness diagnostics. The 60s
    // status line above is too coarse to localize a hang — if the daemon
    // freezes between two status ticks, we know only "hang happened within
    // 60s of tick N", but not whether the main loop was already stalled at
    // 30s, 45s, or 59s. The 5s heartbeat narrows that window to ~5s and
    // logs the *observed* interval so drift (GC pauses, slow event handlers)
    // shows up as dt > 5500ms WARN before the full hang.
    //
    // Added 2026-04-24 after a daemon hung silently from 15:10:20 to
    // 19:44:53 (4h 34min) without a single log entry — the last entry was
    // a PeerListPush handler, and the next status tick never fired.
    // Without this heartbeat the ante-hang timeline was 60s-fuzzy; with it,
    // the next occurrence gives a 5s window + drift signal.
    _heartbeatLastAt = DateTime.now();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!_running) return;
      final now = DateTime.now();
      final last = _heartbeatLastAt;
      _heartbeatLastAt = now;
      _heartbeatTick++;
      final dtMs = last == null ? 0 : now.difference(last).inMilliseconds;
      final cpuBefore = _heartbeatCpu;
      final cpuNow = _heartbeatCpu = _CpuSample.read();
      // Expected dt ≈ 5000ms. Log every tick at debug for post-mortem
      // reconstruction; escalate to WARN on drift so live-tail greppers
      // see it, and log INFO once per minute as a heartbeat marker that
      // survives level-filtered viewers.
      if (dtMs > 6500) {
        log.warn('heartbeat tick=$_heartbeatTick dt=${dtMs}ms (DRIFT — main loop delayed ${dtMs - 5000}ms)');
        // S462 L10-8 measurement M-3, log only: busy or starved? Over the
        // same interval: CPU of the whole process, and of the main thread
        // on the CPU and waiting in the run queue (Linux schedstat).
        if (cpuBefore != null && cpuNow != null) {
          log.warn('heartbeat tick=$_heartbeatTick cpu over ${dtMs}ms: '
              'process +${cpuNow.processTicks - cpuBefore.processTicks} '
              'clock ticks, main thread on cpu '
              '${(cpuNow.mainRunNs - cpuBefore.mainRunNs) ~/ 1000000}ms, '
              'main thread waiting for a cpu '
              '${(cpuNow.mainWaitNs - cpuBefore.mainWaitNs) ~/ 1000000}ms, '
              'major page faults +${cpuNow.majorFaults - cpuBefore.majorFaults}, '
              'deposit proofs of work running $depositProofOfWorkRunning');
        }
      } else if (_heartbeatTick % 12 == 0) {
        // Every 60s: one info-level beat, sits alongside the 60s Status line.
        log.info('heartbeat tick=$_heartbeatTick dt=${dtMs}ms');
      } else {
        log.debug('heartbeat tick=$_heartbeatTick dt=${dtMs}ms');
      }
      // ── A RETURN FROM SLEEP IS A NETWORK CHANGE (S407-LB-P13, A-2) ───
      //
      // v4_2 §11.8.2: "network change — another interface, a new or lost
      // own address, a return from sleep, or the user's 'reconnect'".
      // Until S407 the gap was only the DRIFT line above. While the machine
      // sleeps no tick runs and the wall clock goes on, so this tick sees
      // the whole absence — on Linux, Windows and macOS alike. Away longer
      // than the keep-alive interval, the edge runs. No new clock: this
      // heartbeat ran before.
      //
      // Since S407-LB-P14 the delivery layer decides (`networkHeartbeat` →
      // `NetworkWatch.heartbeat`) and logs the return; the edge it runs
      // re-reads the own addresses, so the poll or `ip monitor` does not run
      // the same change a second time, and it never runs beside another.
      final w = _host;
      if (w != null) {
        networkHeartbeat(w,
            gap: Duration(milliseconds: dtMs),
            period: const Duration(seconds: 5),
            report: log.info);
      }
      // GONE WITH V3 (CUT, 31.08.): `_nodeHost.checkReceiveHealth()`
      // and the firewall blockage warning. Both read state from
      // `CleonaNode.transport` (`externalPacketsReceived`,
      // `firewallWarningEmitted`) — the socket no longer exists.
      //
      // REPORTED GAP, not silently replaced: the
      // firewall detection was the only place where a user
      // learned that their operating system blocks incoming UDP. The
      // equivalent quantity in V4.1 would be "zero incoming datagrams
      // after 60 s" at the `UdpSocketSet`; there it is today only counted, not
      // evaluated.
    });

    _startNetworkMonitor();

    // ── THE V3 ADDRESS MODEL IS GONE (CUT, 31.08.) ─────────────────────
    //
    // Here stood the ipify fallback and its repetition on
    // network change. Both lived in `service_daemon_v3_address.dart`, and
    // its header said so itself: "V4 ch. 4 knows neither hole punching
    // nor port prediction nor a public address that one would have to
    // ask for. Caller AND callee disappear
    // together." The file is deleted.
    //
    // V4.1 determines its announceable addresses itself and without a
    // foreign service: `dialableLocalAddresses()` in `startV41Node`, filtered
    // against DS-Lite/464XLAT, CGNAT and link-local (B-26). What no longer
    // arises in the process is the public address CONFIRMED by NAT probe
    // of a node behind symmetric NAT — that is a
    // reported gap, not a finished task.
    //
    // With them `--public-ip` also goes away: the switch set
    // `CleonaNode.manualPublicIp`. It is still parsed, but has no effect
    // anywhere any more.

    _running = true;
    _trayStatus.setServiceRunning(true);
    log.info('Service started. Socket: $socketPath');

    // Startup-readiness flag for external orchestrators (E2E tests, systemd,
    // restart scripts). Consumers poll for this file instead of guessing with
    // blind sleeps or racy IPC pings — Fix for gui-37.04 daemon-restart hang.
    try {
      File('${config.baseDir}/cleona.ready').writeAsStringSync('$pid');
    } catch (_) { /* non-fatal */ }

    // Socket + profile watchdog: periodic integrity check for critical files.
    // (1) IPC socket: if deleted externally (e.g. by a test script), new IPC
    //     connections silently fail. Recreate on the same path.
    // (2) the device database (the list of identities, S403) + master_seed
    //     keyring: if the profile directory is
    //     rm'd while the daemon is running (e.g. E2E cleanup racing against
    //     systemd Restart=always), the daemon continues from RAM but loses all
    //     on-disk identity data. On next restart → "Keine Identitaeten". The
    //     watchdog re-persists from RAM before that restart can happen.
    _socketWatchdog = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!_running) return;
      // (1) Socket watchdog
      if (!Platform.isWindows && _ipcServer != null) {
        if (!File(socketPath).existsSync()) {
          log.warn('IPC socket deleted externally — recreating');
          _ipcServer!.rebindSocket();
        }
      }
      // (2) Profile watchdog — only when services are loaded
      if (_services.isNotEmpty) {
        _checkProfileIntegrity(mgr, identities);
      }
    });
  }

  // ── GONE WITH THE V3 RECEIVE SIDE (CUT, 31.08.) ──────────────
  //
  // Here stood `_servicesReady` (boot-window gate of the V3 hooks),
  // `_serviceRecency`, `_orderedServicesByRecency()` and
  // `_markServiceActive()` — together the KEM try-loop heuristic apparatus
  // from §2.4 step [9]: try the most recently supplied identity
  // first, so that an incoming `ApplicationFrame` is normally
  // assigned with ONE decap probe.
  //
  // V4.1 does not need it, and for a structural reason: the
  // assignment no longer happens by trying. The pair key
  // `K_AB` is pairwise, `V41Host.accept` knows from the session who
  // is speaking, and `attachV41` hangs exactly one identity on exactly one
  // host. There is no list that one could sort.

  /// Add a new identity at runtime.
  Future<CleonaService?> addIdentity(IdentityContext ctx) async {
    if (!_running) return null;
    if (_services.containsKey(ctx.userIdHex)) return _services[ctx.userIdHex];

    _contexts[ctx.userIdHex] = ctx;

    final service = CleonaService(
      identity: ctx,
      displayName: ctx.displayName,
      // The device port in advance, as in `_startAllInner`; the attachment
      // sets the one actually bound.
      port: _host?.port ?? _hostPort ?? 0,
    );
    _bindAudioDecoder(service);
    final offer = _updateOffer;
    if (offer != null) _bindUpdateOffer(service, offer);
    await service.startService();

    // CATCH UP THE MAILBOX (S387) — the same host, the same port. First
    // the service, then the attachment: the attachment collects immediately.
    // Without it an identity created at runtime would be mute, without
    // an error appearing anywhere. Without a running host (its last mailbox
    // left, S449 P10R-3) the attachment starts the host again.
    try {
      if (_running) await _hostAttach(service);
    } catch (_) {
      // No host could start (e.g. the port taken): the service must not
      // run on unregistered.
      await service.stop();
      _contexts.remove(ctx.userIdHex);
      rethrow;
    }
    if (!_running) {
      // `stopAll` ran meanwhile; it did not know this service.
      await service.stop();
      _contexts.remove(ctx.userIdHex);
      return null;
    }
    _services[ctx.userIdHex] = service;

    // §22.9: BEFORE `addService`, otherwise the IPC server does not chain our
    // edge — see the reasoning in `_bindIdentityToTray`.
    _bindIdentityToTray(ctx.userIdHex, service);
    _bindRemoteDeletion(ctx.userIdHex, service);
    service.onIdentityFound = _startRecoveredIdentity; // §13.7
    _bindDesktopNotifications(service);

    // Update IPC server
    _ipcServer?.addService(ctx.userIdHex, service);

    // Its external-sync cadence (§18.2); until S422 an identity added at
    // runtime had none until the daemon restarted.
    _calendar?.identityAdded(service);

    // If the local CalDAV server is running, register the new identity
    // so desktop apps can immediately discover its calendar.
    _localCalDav.identityAdded(calDavIdentityOf(service));

    // S369: name on `debug`, identifier on `info` — reasoning at
    // "Service started" in `_startAllInner`.
    log.info('Identity added: ${ctx.userIdHex.substring(0, 16)}...');
    log.debug('Identity added — displayName="${ctx.displayName}"');
    return service;
  }

  /// Remove an identity at runtime.
  Future<void> removeIdentity(String nodeIdHex) async {
    final service = _services.remove(nodeIdHex);
    if (service != null) {
      // Its sync clock stops with it — `CleonaService.stop` does not (S422).
      _calendar?.identityRemoved(service);
      await service.stop();
    }
    _contexts.remove(nodeIdHex);
    // DEREGISTER THIS IDENTITY'S MAILBOX (S387). Without this line
    // the host kept delivering to a stopped service. The last
    // mailbox leaving stops the host (S448 O-1, `onLastMailboxLeft`).
    final host = _host;
    if (host != null && service != null) {
      serviceDeregister(host, service, report: log.info);
    }
    // The update carrier and the offer's source do not stay at a stopped
    // service (S449).
    if (service != null) _updateCarrierLeft(service);
    // And the display (S376, P8): the tray aggregates across all identities
    // — readiness as minimum, partners as maximum. If the removed
    // identity stayed in the aggregate, its last state would pull the
    // display down permanently.
    _trayStatus.unregisterIdentity(nodeIdHex);
    _ipcServer?.removeService(nodeIdHex);
    _localCalDav.identityRemoved(nodeIdHex);
    log.info('Identity removed: $nodeIdHex');
  }

  /// IPC callback: create a new identity at runtime.
  Future<String?> _createIdentityAtRuntime(String displayName) async {
    // Without a running host `addIdentity` starts it again (S449 P10R-3).
    if (!_running) return null;

    final mgr = IdentityManager(baseDir: config.baseDir);
    final identity = await mgr.createIdentity(displayName);

    final ctx = await IdentityContext.createFromIdentity(
      identity: identity,
      baseDir: config.baseDir,
      masterSeed: mgr.loadMasterSeed(),
    );
    // Update nodeIdHex in persisted identities list
    final identities = mgr.loadIdentities();
    for (final id in identities) {
      if (id.id == identity.id) {
        id.nodeIdHex = ctx.userIdHex;
        break;
      }
    }
    mgr.saveIdentities(identities);

    await addIdentity(ctx);
    return ctx.userIdHex;
  }

  /// Starts an identity the derivation run found or the user named (§13.7,
  /// `CleonaService.onIdentityFound`). The record already exists in the
  /// device database (`createIdentityAtIndex`); it needs a context and a
  /// service.
  Future<void> _startRecoveredIdentity(Identity identity) async {
    // Without a running host `addIdentity` starts it again (S449 P10R-3).
    if (!_running) return;
    final mgr = IdentityManager(baseDir: config.baseDir);
    final ctx = await IdentityContext.createFromIdentity(
      identity: identity,
      baseDir: config.baseDir,
      masterSeed: mgr.loadMasterSeed(),
    );
    final identities = mgr.loadIdentities();
    for (final id in identities) {
      if (id.id == identity.id) {
        id.nodeIdHex = ctx.userIdHex;
        break;
      }
    }
    mgr.saveIdentities(identities);
    await addIdentity(ctx);
    // S369: name on `debug` — reasoning at "Service started".
    log.info('Recovered identity started: '
        '${ctx.userIdHex.substring(0, 16)}... (hdIndex=${identity.hdIndex})');
    log.debug('Recovered identity started — '
        'displayName="${identity.displayName}"');
  }

  // ── P-12: REMOTE DELETION NEEDS A LISTENER ──────────────────
  //
  // `CleonaService.onIdentityDeletedRemotely` had NO assigner in `lib/`
  // until today — declaration `cleona_service.dart:611`, call
  // `cleona_service_identity_deletion.dart:85`, only assignment in
  // a smoke test. In operation the callback was always `null`. The
  // service cleared away its data on the message TWIN_IDENTITY_DELETED
  // and reported upwards, where nobody stood: the identity stayed
  // registered in the running daemon and stayed in `identities.json`
  // — an empty shell. (Gap book P-12, open since S361.)
  //
  // HERE the host hooks in.
  void _bindRemoteDeletion(String nodeIdHex, CleonaService service) {
    service.onIdentityDeletedRemotely = (id) {
      // NOT in the stack of the frame that brought the message.
      // `onIdentityDeletedRemotely` is called synchronously from within
      // `_handleTwinIdentityDeleted`; `removeIdentity` stops exactly the
      // service whose receive path is still on the stack. `Future(…)`
      // puts the work at the END of the event queue (not
      // `Future.microtask`, which would still run into the ongoing
      // continuation), so that the frame is processed to the end first.
      unawaited(Future(() => _identityFernDeleted(id)));
    };
  }

  /// The host part of remote deletion. Body and reasoning are in
  /// `identity_remote_deletion.dart`; here stands only what belongs to THIS
  /// host: the running service and the state of the process.
  Future<void> _identityFernDeleted(String nodeIdHex) async {
    try {
      // Remember the directory BEFORE `removeIdentity` — afterwards the
      // context is removed and the fallback path via `profileDir`
      // (for an entry without `nodeIdHex`) would have no source any more.
      final profileDir = _contexts[nodeIdHex]?.profileDir;

      // First deregister and stop, then delete. The other way round the
      // still running service would have re-created `messages.db` (and
      // `-wal`/`-shm`) in the just deleted directory.
      await removeIdentity(nodeIdHex);
      // If this was the last mailbox, the host is stopping already (S448
      // O-1, [onLastMailboxLeft]); its `Host.stop` saves the mailbox memory
      // into the profile directory — the directory falls after that, not
      // before (§21.4.1).
      await _hostStopping;
      // Windows does not delete a file this process is appending to (S469).
      if (profileDir != null) await CLogger.retireProfileSettled(profileDir);

      final remaining = remoteDeletionRemoveEntry(
        nodeIdHex: nodeIdHex,
        mgr: IdentityManager(baseDir: config.baseDir),
        profileDir: profileDir,
        log: log.info,
        logError: log.error,
      );

      // ── THE TRANSITION INTO "ZERO IDENTITIES" (owner decision (b)) ──
      //
      // This state already exists, and it is used daily on first
      // start: `startAll()` finds no identities, reports
      // "Keine Identitaeten gefunden — warte auf GUI-Setup (cleona.start
      // trigger)" and sets `_running = false`. The daemon lives on,
      // the tray stays, `_triggerTimer` listens for `cleona.start`.
      //
      // `stopAll()` leads exactly there: services, IPC server, V4.1 node
      // and all clocks are cleanly torn down, `_running` falls, the
      // tray state goes to "stopped", and `_triggerTimer` keeps
      // running (it is only cancelled in `shutdownAll()`). If the
      // UI then creates a new identity, it writes
      // `cleona.start` (`main.dart::_signalDaemonToStart`) and the daemon
      // starts up again by itself.
      //
      // NO process end. `_exportContactSeed` (same file) exits
      // with `exit(1)` on zero identities — that is the CLI path
      // `--export-contact-seed` and is never entered from here.
      if (remaining == 0) {
        log.warn('The last identity of this device was deleted on '
            'another own device — services are being stopped, '
            'the daemon waits for GUI setup (cleona.start trigger)');
        await stopAll();
      }
    } catch (e, stack) {
      // The error MUST be visible: this is a deletion path, and a
      // deletion that silently does not delete is the error.
      log.error('Remote deletion of the host failed for '
          '${nodeIdHex.length >= 16 ? nodeIdHex.substring(0, 16) : nodeIdHex}'
          '...: $e');
      log.error('Stack: $stack');
    }
  }

  /// IPC callback: delete an identity at runtime.
  Future<bool> _deleteIdentityAtRuntime(String nodeIdHex) async {
    // THIS GATE STAYS — and it applies ONLY to this path (the
    // user deletes themselves, via the UI). Here it is
    // right: it prevents someone from locking themselves out of
    // their own device with a slip. It does not apply to the TWIN MESSAGE
    // — there the user deliberately triggered the deletion on another
    // own device, and the promise reads "on
    // all my devices" (owner decision (b) of 09.09.2026, P-12).
    // The twin path therefore runs via `_identityFernDeleted`
    // and not through this function. The same applies to the
    // identically worded gate in `ipc_server.dart` (`delete_identity`).
    if (_services.length <= 1) return false;

    // Send IDENTITY_DELETED to all contacts + hang up active calls BEFORE removing.
    // Bounded timeout: contacts may be offline → sequential sendToUser can block.
    final service = _services[nodeIdHex];
    if (service != null) {
      try {
        await service.broadcastIdentityDeleted().timeout(const Duration(seconds: 15));
      } catch (_) {
        log.warn('broadcastIdentityDeleted timed out for $nodeIdHex, proceeding with deletion');
      }
    }

    // Look up profileDir from context before removing (for fallback match)
    final ctx = _contexts[nodeIdHex];
    final profileDir = ctx?.profileDir;

    await removeIdentity(nodeIdHex);
    // Windows does not delete a file this process is appending to (S469).
    if (profileDir != null) await CLogger.retireProfileSettled(profileDir);

    // Find and remove from IdentityManager
    final mgr = IdentityManager(baseDir: config.baseDir);
    final identities = mgr.loadIdentities();
    // Match by nodeIdHex first, then fallback to profileDir
    var match = identities.where((i) => i.nodeIdHex == nodeIdHex).toList();
    if (match.isEmpty && profileDir != null) {
      match = identities.where((i) => i.profileDir == profileDir).toList();
    }
    // `true` also when the directory stayed: the identity is gone, and the
    // window has to leave it.
    for (final id in match) {
      deleteIdentityOfHost(mgr, id.id, log.error);
    }

    return true;
  }

  // ── NO IDENTITY REGISTRY (§13.7) ────────────────────────────────────
  //
  // Here stood `_publishIdentityRegistry()`, which stored the list of
  // identities in the V3 DHT. §13.7: there is no directory of one's own
  // identities in the network. A device set up from the words finds them by
  // the derivation run (`cleona_service_recovery.dart`, S413); the host
  // starts each find ([_startRecoveredIdentity] as
  // `CleonaService.onIdentityFound`).

  void _checkProfileIntegrity(IdentityManager mgr, List<Identity> identities) {
    // THE SEED FIRST (S403): the device database below opens only under a
    // key derived from it. In the other order a profile whose keyring lies
    // inside the deleted directory (file fallback, Windows) could not get
    // its list back in this round — the write would fail for want of a key
    // that the next lines only then restore.
    if (KeyringService.isInitialized) {
      final firstCtx = _contexts.values.firstOrNull;
      if (firstCtx != null && firstCtx.masterSeed != null) {
        final ks = KeyringService.instance;
        // D-95: only an entry known to be ABSENT is written back. One that
        // is present but not readable (macOS before the takeover) is not
        // "deleted externally" — rewriting it would replace a value this
        // daemon cannot compare with its own.
        bool absent;
        try {
          absent = ks.load('master_seed') == null;
        } on Exception catch (e) {
          absent = false;
          log.warn('PROFILE WATCHDOG: master_seed is present in the keyring '
              'but not readable ($e) — not rewritten');
        }
        if (absent) {
          log.warn('PROFILE WATCHDOG: master_seed keyring deleted externally — '
              're-persisting from RAM');
          try {
            ks.store('master_seed', firstCtx.masterSeed!);
            log.info('PROFILE WATCHDOG: master_seed keyring restored');
          } catch (e) {
            log.error('PROFILE WATCHDOG: failed to restore master_seed: $e');
          }
        }
      }
    }

    // S403: the list of identities lies in the device database
    // (`device.db`); until then it was the file `identities.json.enc`, and
    // this check asked for that name. A check for a name nothing writes
    // would fire every 30 s and rewrite the list every time.
    //
    // `saveIdentities` goes through `DeviceStore.at`, which drops the
    // handle of the deleted file and creates the database anew — without
    // that, the list would be written into a file no path leads to.
    if (!DeviceStore.present(config.baseDir)) {
      log.warn('PROFILE WATCHDOG: device.db deleted externally — '
          're-persisting ${identities.length} identities from RAM');
      try {
        Directory(config.baseDir).createSync(recursive: true);
        mgr.saveIdentities(identities);
        log.info('PROFILE WATCHDOG: device.db restored');
      } catch (e) {
        log.error('PROFILE WATCHDOG: failed to restore device.db: $e');
      }
    }
  }

  Future<void> stopAll() async {
    if (!_running) return;
    log.info('Service is stopping...');

    _running = false;

    _statusTimer?.cancel();
    _statusTimer = null;
    _networkPollTimer?.cancel();
    _networkPollTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _calendar?.dispose();
    _calendar = null;
    await _localCalDav.stop();
    _networkMonitor?.kill();
    _networkMonitor = null;

    await _ipcServer?.stop();
    _ipcServer = null;

    // THE HOST FIRST (S387), then the services. The other way round the still
    // running host delivered to an already stopped service — a receipted
    // message that nobody stores any more. `stop` saves the neighbours
    // and closes wire and state checker; an open timer would keep the
    // Dart VM alive, and the daemon would not exit after `stopAll()`.
    // The HTTP delivery at the host port closes with it ([_hostStop]).
    await _hostStop();

    // Over a copy, like `_updateManifestAsk` (S411).
    await forEachStillPresent(_services, (service) => service.stop());
    _services.clear();
    _contexts.clear();

    final pidFile = File('${config.baseDir}/cleona.pid');
    if (pidFile.existsSync()) pidFile.deleteSync();

    // The port marker falls with the node that held the port.
    // If it is left lying (crash, SIGKILL, power failure), that is no
    // damage: Guard 3 of the next start probes the port, finds it
    // free and clears the marker away itself.
    try {
      final portFile = File('${config.baseDir}/$_udpPortFilename');
      if (portFile.existsSync()) portFile.deleteSync();
    } catch (_) { /* non-fatal */ }

    _trayStatus.setServiceRunning(false);
    log.info('Service stopped (tray stays active)');
  }

  /// The stop of the host — from `stopAll` and from the event "the last
  /// mailbox left" (S448 O-1, [onLastMailboxLeft]), whichever comes first.
  /// `_host` falls before the first `await`, so the second caller does not
  /// stop it again but waits for the stop already under way.
  ///
  /// The HTTP delivery at the host port (§26.6.5) closes first, as it did in
  /// `stopAll` — it serves the port of this host and the update server of
  /// a service of it; a host started again ([_hostUp]) binds its own (S449
  /// P10R-3).
  Future<void> _hostStop() {
    final host = _host;
    if (host == null) return _hostStopping ?? Future.value();
    _host = null;
    final delivery = _delivery;
    _delivery = null;
    return _hostStopping = () async {
      await delivery?.close();
      // The port mapping is laid down by `Host.stop` itself, first (S408
      // P15). Plane D off before the wire closes (S398-W2).
      await planeDDetach(host, _services.values);
      await hostStop(host); // lane 2 clocks, then the host
    }();
  }

  /// Stops [host] if it is still the running one; otherwise waits for the
  /// stop that took it ([_hostStop]).
  Future<void> _hostStopIfCurrent(Host host) => identical(_host, host)
      ? _hostStop()
      : (_hostStopping ?? Future.value());

  /// Starts THE host of this process with [services] on [port] and binds
  /// to it what belongs to it: the event "last mailbox left", Plane D, the
  /// update, the port marker and the HTTP delivery. The one routine of the
  /// start ([_startAllInner]) and of a start again at runtime
  /// ([_hostAttach], S449 P10R-3).
  Future<Host> _hostUp(List<CleonaService> services, int port) async {
    // S451 (W-1): each start step says its duration ([startStep]).
    final deviceKey = startStep('host key', log.info,
        () => hostKey(config.baseDir, _masterSeedForHost));
    final host = await hostStart(
      services: services,
      baseDir: config.baseDir,
      key: deviceKey,
      port: port,
      // Lane 3 (§21.3.3, D-30, D-32): the user's tier, else desktop 1 GB,
      // phone 100 MB.
      bulkCacheBytes: startStep('bulk cache setting', log.info,
          () => bulkCacheBytesConfigured(config.baseDir, deviceKey)),
      bulkClass: bulkClassForPlatform(),
      bulkServeAllowed: bulkServeAllowedNow,
      askRouter: true, // §7.3: the host asks the router at its edges
      report: log.info,
      traceReport: log.trace, // beta diagnosis: log file only (S406)
      errorReport: log.error, // S427: e.g. no IP address of any kind (§11.1)
    );
    _host = host;
    _hostPort = host.port;
    // S448 O-1 (§14.7 Type 17, §14.4, §21.5.2): the last mailbox left — the
    // device hosts no identity any more, the host stops now. NOT in the
    // stack of the receive that wiped the identity: `Future(…)` runs after
    // it returned (the pattern of `_bindRemoteDeletion`). The rest of the
    // transition into "zero identities" stays with `_identityFernDeleted`.
    // From this event on no mailbox is registered at this host
    // (`_hostLeft`, S449 P10R-3): an identity that starts meanwhile waits
    // for the stop and starts a host again ([_hostAttach]).
    onLastMailboxLeft(host, () {
      _hostLeft = host;
      unawaited(Future(() => _hostStopIfCurrent(host)));
    });
    // Plane D (§17, S398-W2): the call frames use this host's one data port
    // (§11.1), beside its shell (§17.1). Until S398 only `attachV41` did
    // this, and it has no caller — every call was rejected.
    planeDAttach(host, services, report: log.info);
    // The moment "start" (S388): ONE service per process carries the update,
    // and it is the offer's source ([_updateCarrierBind], S449 P10R-3).
    _updateCarrierBind(host, services.first, momentBound: false);
    log.info('mycelium host started on port ${host.port}, '
        '${host.mailboxes.length} mailbox(es)');

    // The port mapping (task D, §7.3) is the host's own since S408 P15
    // (A-4): asked at its edge start inside `hostStart`, not awaited.

    // The port marker for Guard 3 of the NEXT start — here, because the
    // port is demonstrably bound from here on (`hostStart` has
    // returned); `cleona.ready` only falls after the IPC server.
    try {
      File('${config.baseDir}/$_udpPortFilename')
          .writeAsStringSync('${host.port}');
    } catch (_) { /* non-fatal — then Guard 3 is skipped on the next start */ }

    // The HTTP delivery at the host port (§26.6.5, S386 part A): LAN link
    // and invitation link depend on it, delivery does not.
    final delivery =
        await deliveryForServices(host, services, report: log.info);
    if (!identical(_host, host)) {
      // The host stopped while the delivery bound — it goes with it.
      await delivery?.close();
      return host;
    }
    _delivery = delivery;
    return host;
  }

  /// THE ONE RULE OF THE UPDATE CARRIER (S449): ONE service per process
  /// carries the update (`attachUpdateToService`), and the offer collects and
  /// installs at exactly that one (`UpdateOffer.sourceMoved`). Both move
  /// together — here — when a host starts ([_hostUp]) and when the carrying
  /// identity leaves while others run ([_updateCarrierLeft]).
  ///
  /// [momentBound]: the running [host] carried the update already, so its
  /// moment "new neighbour" is chained onto `Host.onNewNeighbours` once;
  /// `attachUpdateToService` would chain it a second time, and every new
  /// neighbour would ask the manifest twice (working rule 5). The moment
  /// function asks every running service, not the carrier, so the existing
  /// chain stays as it is.
  void _updateCarrierBind(Host host, CleonaService service,
      {required bool momentBound}) {
    final neighbours = host.onNewNeighbours;
    attachUpdateToService(host, service,
        moment: (m) => _updateManifestAsk(moment: m), report: log.info);
    if (momentBound) host.onNewNeighbours = neighbours;
    _updateOffer?.sourceMoved(service);
  }

  /// [service] left (`removeIdentity`, after its mailbox is deregistered).
  /// Was it the carrier, its collection ends with it — it would write into a
  /// profile folder that falls next (§21.4.1) — and the carrier with the
  /// source goes to the next running service on the running host, or the
  /// source is free when none runs (its last mailbox left; the next
  /// [_hostUp] binds one). Until S449 the carrier and the source stayed at
  /// the stopped service: the others never asked a manifest and never
  /// collected, and a click installed nothing.
  void _updateCarrierLeft(CleonaService service) {
    final offer = _updateOffer;
    if (offer == null || !identical(offer.source, service)) return;
    service.updateCarrier?.fetchAbort();
    final host = _host;
    final next = _services.values.firstOrNull;
    if (host == null || identical(host, _hostLeft) || next == null) {
      offer.sourceMoved(null);
      return;
    }
    log.info('Update: the identity that carried the update left — '
        '${next.identity.userIdHex.substring(0, 16)}... carries it now');
    _updateCarrierBind(host, next, momentBound: true);
  }

  /// Registers the mailbox of [service] at THE host. Is there none — its
  /// last mailbox left while this identity was being created (S449 P10R-3,
  /// §14.7 Type 23 "The receiving device creates an identity …"; Type 17
  /// returns to the first start only for the LAST identity) — the host
  /// starts again with this service, on the same data port (§11.1). Never
  /// two hosts on one port: a stop under way ends first, and a start under
  /// way is waited for, its host then takes this mailbox.
  Future<void> _hostAttach(CleonaService service) async {
    while (true) {
      final host = _host;
      if (host != null && !identical(host, _hostLeft)) {
        serviceRegister(host, service);
        planeDRegister(host, service, report: log.info);
        return;
      }
      if (host != null) {
        // Its last mailbox left; its stop is queued (`onLastMailboxLeft`).
        // Waited for from a later event, like that stop itself.
        await Future(() => _hostStopIfCurrent(host));
        continue;
      }
      final starting = _hostStarting;
      if (starting != null) {
        await starting;
        continue;
      }
      await _hostStopping; // a stop under way ends first (§11.1)
      if (!_running) return;
      if (_host != null || _hostStarting != null) continue;
      log.warn('No host runs (its last mailbox left) while an identity '
          'starts — the host starts again on port $_hostPort');
      final start = _hostStarting = _hostUp([service], _hostPort ?? 0);
      try {
        await start;
      } finally {
        _hostStarting = null;
      }
      // `stopAll` ran meanwhile and did not see the new host.
      if (!_running) await _hostStop();
      return;
    }
  }

  /// The update callbacks of [service] (§26.5.4) — BEFORE `startService()`:
  /// the start reports a cached manifest itself. Sequence (S387): manifest →
  /// collect automatically → `ready` → banner in the GUI → click →
  /// `apply_update` → installation. A state never installs.
  void _bindUpdateOffer(
      CleonaService service, UpdateOffer<CleonaService> updateOffer) {
    service.onUpdateAvailable = (manifest, inNetworkAvailable) {
      log.info('Update available: v${manifest.version} (inNetwork=$inNetworkAvailable)');
      updateOffer.onManifest(service, manifest, inNetworkAvailable);
    };
    service.onUpdateStateChanged = (state, progress) {
      updateOffer.onState(service, state);
      if (state == BinaryUpdateState.failed) {
        log.warn('Update: collecting without result — the next occasion '
            'tries again');
      }
      if (state == BinaryUpdateState.ready &&
          identical(updateOffer.source, service)) {
        log.info('Update v${service.binaryUpdateManager?.targetVersion} '
            'checked and ready — waiting for the click');
      }
    };
  }

  Future<void> shutdownAll() async {
    log.info('Daemon is shutting down...');
    _triggerTimer?.cancel();
    _socketWatchdog?.cancel();
    if (_running) await stopAll();
    // Do NOT delete cleona.lock — the flock is inode-based and released
    // automatically by the kernel when this process exits (fd closed).
    // Deleting the file would break the single-instance guarantee if
    // another daemon starts before this one fully exits (new inode = new
    // lock = two daemons with valid exclusive locks on different inodes).
    // The stale PID in the file is detected by the GUI via kill -0.
    tray.dispose();
    // An orderly shutdown within 30 s of an update is no crash (§26.5,
    // S392-11): the next start counts as the first again.
    BinaryUpdateManager.markUpdateStopped(null);
    // THE LAST FLUSH, and it was MISSING until 01.09.2026. Seven other
    // exit points of this file (`:113 :139 :172 :184 :222 :236 :403`)
    // call it, of all things the orderly shutdown did not — `exit`
    // asks no timer, so on EVERY clean exit up to 2 s of
    // log were lost, exactly at the forensically most interesting edge (C-3, B-4).
    await CLogger.flushAll();
    exit(0);
  }

  /// Windows: the state of the inbound firewall rule for this daemon
  /// (v4_2 §22.x "Windows Desktop": "At every start the application checks
  /// the rule"). Read by the GUI over IPC (`windows_firewall_state`), which
  /// shows "Allow in firewall" when it is not [WindowsFirewallState.allowed].
  WindowsFirewallState _windowsFirewall = WindowsFirewallState.unknown;

  /// The running check, so that a second request waits for it instead of
  /// starting PowerShell twice.
  Future<WindowsFirewallState>? _windowsFirewallCheck;

  /// Windows: checks the inbound firewall rule for this executable — at
  /// every start and again on request of the GUI after "Allow in firewall".
  ///
  /// Until S407 the daemon tried `netsh advfirewall firewall add rule`
  /// itself. Without administrator rights — the daemon never has them —
  /// that always failed ("needs admin rights — should be set by installer"),
  /// and the setup set no rule either; Windows then asked at the first
  /// listen, and "Cancel" left two blocking "Query User" rules (measured on
  /// the lab VM with the published v4.2.3 setup, 14.10.2026). Setting the
  /// rule is now the elevated step of the setup and of the GUI
  /// (`windows/cleona-firewall.cmd`); the daemon only reads, which needs no
  /// rights.
  ///
  /// The result is a row of the device database [device]
  /// (`DeviceStore.keyWindowsFirewallRule`, §4.5.3; until S407 the file
  /// `firewall_rule_added`, which is dropped).
  Future<WindowsFirewallState> _checkWindowsFirewallRule(DeviceStore? device) {
    return _windowsFirewallCheck ??= () async {
      try {
        legacyDeviceStateDrop(config.baseDir, kLegacyFirewallMarkerFile);
        final exe = Platform.resolvedExecutable;
        final state = await WindowsFirewall.check(exe);
        _windowsFirewall = state;
        log.info('Windows: inbound firewall rule for $exe: ${state.name}');
        try {
          device?.putEntry(DeviceStore.areaDevice,
              DeviceStore.keyWindowsFirewallRule, {
            'state': state.name,
            'at': DateTime.now().millisecondsSinceEpoch,
          });
        } catch (e) {
          log.warn('Windows: firewall rule state not stored: $e');
        }
        return state;
      } finally {
        _windowsFirewallCheck = null;
      }
    }();
  }

  // ── Local CalDAV server (§23.8.7) ───────────────────────────────────

  /// The device's local CalDAV server — setting, token, identities, life
  /// (`local_caldav_hosting.dart`, shared with the Android app process
  /// since S461). Read and write here on the desktop.
  ///
  /// The key of the device database the setting lies in is the host's
  /// (`hostKey`), like the port mapping — the server belongs to the device,
  /// not to an identity. `_masterSeedForHost` is set before the first
  /// caller runs: the start reaches the server after the host is up, and
  /// the IPC handlers are wired after that; the key is read only when the
  /// setting is.
  late final LocalCalDavHosting _localCalDav = LocalCalDavHosting(
    baseDir: config.baseDir,
    key: () => hostKey(config.baseDir, _masterSeedForHost),
    identities: () => _services.values.map(calDavIdentityOf),
    info: log.info,
    warn: log.warn,
  );

  /// Linux: `ip monitor address` — fires on every IPv4/IPv6 address add/delete.
  /// Windows **and macOS**: 30-s poll (no `ip monitor` available).
  ///
  /// ── macOS HAD NO EDGE AT ALL UNTIL S376 (P5 finding 4) ────────────
  ///
  /// This method knew two cases: `Platform.isWindows` and "otherwise".
  /// "Otherwise" meant `Process.start('ip', ['monitor', 'address'])` — that
  /// is Linux `iproute2`. On macOS there is no `ip`; the start throws,
  /// the `catch` writes a warning line and ends **without replacement**.
  /// `Platform.isMacOS` had zero occurrences in this file.
  ///
  /// The macOS daemon thus learned nothing of a network change: no
  /// new announce addresses, no dropped sessions, no
  /// `announceOwnEntry(vorrangig: true)`, no catch-up harvest. On every
  /// Wi-Fi change of a notebook — office, home, waking from
  /// sleep — an entry record stood in the network that points to the
  /// old address, until the daemon restarts. §22.6.
  ///
  /// THE DEVICE WAS NOT MEASURED. There is no running macOS daemon from
  /// the V4.1 tree in this project (S370: iOS/macOS have never been
  /// built from this line). What is proven is the CODE path — which
  /// branch macOS takes and that it ends without replacement. What is NOT
  /// proven: the exact error message of `Process.start` on macOS.
  /// It is irrelevant to the correctness of the fix: the poll is
  /// now chosen BEFORE the `ip monitor` attempt, so macOS no longer reaches
  /// the throwing call at all.
  ///
  /// WHY THE POLL AND NOT `SCNetworkReachability`. The poll is
  /// built, measured (Windows has run with it since S370) and needs no
  /// second native bridge. An event path would be more economical; it is a
  /// separate task and not a prerequisite for macOS getting an edge
  /// at all.
  void _startNetworkMonitor() async {
    // ONE condition for both platforms, no second branch with
    // the same body: the Windows version is the version, and macOS
    // falls into it.
    //
    // VIA [networkChangeDetectionFor] and not via a `Platform.is…`
    // at this place: a guard cannot set `Platform.isMacOS`, but
    // can query this function for every platform. The
    // detailed reasoning is there.
    final detection = networkChangeDetectionFor(
      isWindows: Platform.isWindows,
      isMacOS: Platform.isMacOS,
    );
    if (detection == NetworkChangeDetection.poll) {
      // Poll for network changes every 30s (no ip monitor equivalent).
      // The node-reset runs once for the whole daemon; per-service we only
      // trigger the service-side cleanup (mailbox poll, identity-publisher).
      _networkPollTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (!_running) return;
        // ── THE EVENT ONLY (S407-LB-P14, finding A-1) ─────────────────
        //
        // This tick is an EVENT of the platform, no decision. Whether the
        // own addresses changed decides the delivery layer
        // (`networkEvent` → `NetworkWatch`, `mycelium/lib/network_watch.dart`):
        // it read them at the host's start, so the first tick is no change
        // — until S407 the list here started empty and the tick 30 s after
        // every start ran the whole edge for nothing. The comparison that
        // stood here since S380 (`isRealNetworkChange`, the same for
        // `ip monitor` below) and the change line moved there too.
        //
        // DETECTION: here by 30-s poll (neither Windows nor macOS have
        // `ip monitor`); in-process and under Linux event-driven, see below.
        //
        // ── UNTIL S373 THE PRIOR STATE STOOD HERE ───────────────────────
        //
        // Verbatim: "`_nodeHost.onNetworkChanged()` and the
        // ipify fallback went away with V3 and are NOT
        // replaced in V4.1: the node binds its socket once and announces the
        // address determined at start. An address change makes the
        // own entry record silently wrong — reported gap."
        //
        // That was wrong since S360 — the gap was closed there,
        // the comment stayed. On 07.09.2026 it
        // misled someone. It stands here explicitly once
        // more so that nobody revives the old reading: whoever
        // checks the chain finds it complete.
        //
        // ── THE ONE EDGE THIS POLL DOES NOT SEE ──────────────
        //
        // It compares LOCAL addresses. If only the OUTER one changes —
        // the provider assigns a new WAN IP, the forced disconnect —,
        // the local IPs stay the same and the poll stays silent. This
        // edge is covered by the observed address from §17.3: `onAgreedChanged`
        // carries the announcement forward (package `s373-beobachtete-adresse`,
        // `8e3ea26c`). Without it exactly this one case would stay open — and
        // only this one.
        //
        // ── THE ONE ENTRY (S407-LB-P12, finding A-3) ──────────────────
        //
        // The edge "network change" of §11.8.2 runs through
        // `networkChangeEdge` (`mycelium_seam.dart`): the host part ONCE
        // per event for the whole process (S376 P5 finding 5), every
        // identity as subscriber for its application part, the port
        // mapping at the same edge (§7.3) and the manifest moment after
        // the host part (S388). Until S407 these four steps stood here
        // and below by hand, and "reconnect" lacked two of them.
        final w = _host;
        if (w != null) {
          unawaited(networkEvent(w, reason: 'poll', report: log.info));
        }
      });
      return;
    }

    try {
      // Kill orphaned `ip monitor address` from prior crashes (kill -9, segfault)
      await Process.run('pkill', ['-f', 'ip monitor address']);
      final proc = await Process.start('ip', ['monitor', 'address']);
      _networkMonitor = proc;
      proc.stdout.transform(const SystemEncoding().decoder).listen((line) {
        if (!_running) return;
        // ── AN EVENT IS NOT YET A CHANGE (S380, S407-LB-P14) ──────────
        //
        // Until S380 EVERY netlink event counted as a network change and
        // dropped all sessions. A router advertisement refreshes the
        // lifetimes of an existing address and is such an event — measured
        // on the bootstrap six in 40 minutes while the address set stayed
        // unchanged. Since S407-LB-P14 the delivery layer settles the burst
        // (2 s, as here before), compares the own addresses with those it
        // last acted on — read at the host's start, so the first event is
        // no change — names them in its change line and runs the edge
        // (`networkEvent` → `NetworkWatch`).
        //
        // ── THE PRIOR STATE STILL STOOD HERE (S376) ────────────────
        //
        // Verbatim: "As in the Windows branch above: the node part of the
        // network change went away with V3 and is not replaced in V4.1."
        // S373 corrected the Windows branch and left THIS sentence
        // standing — so it referred to a correction and at the same
        // time claimed its opposite. Re-measured on 08.09.2026: the full
        // node part runs ONCE per edge (P5 finding 5) — since S407-LB-P12
        // through the ONE entry, since S407-LB-P14 decided in the delivery
        // layer, as in the poll branch above.
        final w = _host;
        if (w == null) return;
        unawaited(networkEvent(w, reason: 'ip monitor', report: log.info)
            .then((ran) {
          if (!ran) {
            log.debug('Address event without address change — discarded '
                '(ip monitor)');
          }
        }));
      });
      proc.exitCode.then((code) {
        log.debug('ip monitor exited with $code');
        _networkMonitor = null;
      });
    } catch (e) {
      // ── AND HERE IT ENDS WITHOUT REPLACEMENT (S376, P5 finding 4) ─────────
      //
      // That is intentional and no longer a gap: the two platforms
      // without `ip monitor` — Windows and macOS — take the poll above and
      // do not reach this line. Whoever lands here is a
      // Linux-like system WITHOUT `iproute2`. Building a third
      // detection for it would be a path without a known user.
      //
      // BUT IT REMAINS A FINDING AND NOT OPERATING NOISE: without a
      // network-change edge the own entry record stands silently wrong in the
      // network after an address change. `warn` is therefore right,
      // and the line now says WHAT fails instead of only what is missing.
      log.warn('ip monitor not available: $e — this daemon has no '
          'network-change edge any more: an address change stays '
          'unnoticed until the restart (§22.6)');
    }
  }


  /// Since S376 the unread count is only ONE of the quantities that
  /// the tray shows — it travels in the same [TrayStatus] as the
  /// readiness state. The sum arises in
  /// [TrayStatusBinder.refresh] from the counters reported per
  /// identity; here only the trigger remains.
  void _updateTrayBadge() => _trayStatus.refresh();

  /// A moment after M1+ (S388). Only the service with an update carrier asks
  /// (`attachUpdateToService`); for the others the call is empty — no packet.
  Future<void> _updateManifestAsk({required String moment}) async {
    // Over a copy: an identity added or removed while one service is asked
    // (`addIdentity`, `removeIdentity`) must not end the walk (S411: exit 99
    // on the second identity, `for_each_still_present.dart`).
    await forEachStillPresent(
        _services, (s) => s.updateManifestAsk(moment: moment));
    // E-9 (package 10 = A, S389): the same retry as in `main.dart`,
    // at the same edges. No timer, no deadline (§1.2, working rule 5);
    // whether collecting happens is decided by `onManifest`.
    _updateOffer?.againTry();
  }

  /// Registers an identity with the tray state (§22.9).
  ///
  /// ── WHAT THE DAEMON KNOWS ABOUT THE STATE ─────────────────────────
  ///
  /// The daemon reads `readinessState` directly from the service — the same
  /// getter that `ipc_server.dart` sends across the IPC boundary. The tray
  /// thus gets NO second calculation, but the same quantity one
  /// layer earlier.
  ///
  /// S388 (owner decision E3 = A, V4.2 §22.9 version A2): here also stood
  /// `syncPartnersOutbound`, `syncPartnersInbound`,
  /// `hasPortMapping` and `hasNetwork` — the inputs of the five-level
  /// connection display and the reachability marker. Both have
  /// gone; the tray shows ONE indicator, the readiness state.
  /// This also makes moot the named gap from S376 that the
  /// daemon does not know the connection type and could never show
  /// the level `medium`.
  void _bindIdentityToTray(String identityId, CleonaService service) {
    _trayStatus.registerIdentity(
      identityId,
      () => IdentityStatus(
        readiness: service.readinessState,
        // V-10-c = b (09.09.2026): the tray no longer aggregates by the
        // weakest, but shows "Ready 2/3" and lists the
        // identities individually in the menu. For that the
        // aggregate needs the name — it did not have it until S377.
        displayName: service.displayName,
        unreadCount: service.conversations.values
            .fold<int>(0, (sum, c) => sum + c.unreadCount),
      ),
      (onChange) {
        // CHAIN, do not overwrite — `onStateChanged` is a field,
        // not a stream. Exactly this construction is used by `IpcServer`
        // (ipc_server.dart:203); whoever breaks it here takes from the GUI
        // its state report.
        final before = service.onStateChanged;
        service.onStateChanged = () {
          before?.call();
          onChange();
        };
      },
    );
  }

  void _launchGui() {
    if (_ipcServer != null && _ipcServer!.hasClients) {
      final triggerFile = File('${config.baseDir}/gui.show');
      triggerFile.writeAsStringSync('$pid');
      log.info('Tray: GUI already connected — wrote gui.show trigger');
      return;
    }
    // `AppPaths.bundleDir` instead of the own directory (S367): since the
    // rebuild the daemon lies in `<bundleDir>/bin/`, the GUI in the
    // bundle root. `$dir$sep$guiName` would be from here
    // `…/bin/cleona` and hit nothing; only the
    // `..` entry would still have carried, and that is a lucky hit, not a path.
    final sep = Platform.pathSeparator;
    final dir = AppPaths.bundleDir;
    final guiName = AppPaths.guiBinaryName;
    for (final path in ['$dir$sep$guiName', '$dir$sep..$sep$guiName']) {
      if (File(path).existsSync()) {
        log.info('Launching GUI: $path');
        Process.start(path, [], mode: ProcessStartMode.detached);
        return;
      }
    }
    log.warn('GUI binary not found');
  }
}

/// Candidate paths for the tray icon, in search order.
///
/// Extracted from [_findIconPath] so that the order can be checked WITHOUT
/// a file system — `test/smoke/
/// smoke_windows_heimatpfad_guard.dart` measures on this function that the
/// fallback to the shipped `cleona-app` bundle is in the list
/// and the home part comes from [AppPaths.home].
///
/// ── WHY `AppPaths.home` AND NOT `Platform.environment['HOME']` ────
///
/// Until S370 `Platform.environment['HOME']` stood here, and the fallback
/// was thus DEAD on Windows — i.e. exactly where the comment below
/// promises it ("so the tray icon is still found on deployed VMs"). Measured
/// on 06.09.2026 on the Windows build VM (`192.0.2.74`):
///
///   PS> [Environment]::GetEnvironmentVariable("HOME","User")     -> empty
///   PS> [Environment]::GetEnvironmentVariable("HOME","Machine")  -> empty
///   cmd(via sshd)> echo %HOME%                 -> C:\Users\Cleona
///
/// `HOME` is not a Windows variable. It exists there ONLY inside an
/// sshd session, because the OpenSSH service sets it for its session. On
/// start via Explorer, shortcut, the `Run` registry key or
/// the task scheduler — i.e. in every end-user case and in every
/// autostart — `home` was null and the two `cleona-app` candidates
/// fell out of the list. [AppPaths.home] resolves `USERPROFILE` on Windows
/// and returns `$HOME` unchanged under Linux/macOS.
List<String> trayIconCandidatePaths({
  required String exeDir,
  required String sep,
  required bool beta,
  required bool windowsIcons,
  bool macBundle = false,
}) {
  // Beta builds prefer _beta icon variants; fall back to standard if not found.
  final suffixes = beta ? ['_beta', ''] : [''];
  // Windows tray requires .ico format; search .ico first, then .png as fallback.
  final extensions = windowsIcons ? ['ico', 'png'] : ['png'];
  // Since c7ea816 moved daemon from ~/cleona-app/cleona-daemon to ~/cleona-daemon,
  // the binary no longer lives next to the Flutter bundle. Also search the sibling
  // cleona-app bundle under the user's home so the tray icon is still found on
  // deployed VMs.
  final homeBundleDir = '${AppPaths.home}${sep}cleona-app';
  // macOS (S461, menu bar icon): the Flutter assets of a `.app` lie in
  // `Contents/Frameworks/App.framework/Resources/flutter_assets`, not in
  // `<bundleDir>/data/` — [exeDir] is `Contents/MacOS` there, so none of the
  // six candidates below could hit.
  final macAssets = '$exeDir$sep..${sep}Frameworks${sep}App.framework'
      '${sep}Resources${sep}flutter_assets${sep}assets';
  final out = <String>[];
  for (final suffix in suffixes) {
    for (final ext in extensions) {
      if (macBundle) {
        out.addAll([
          '$macAssets${sep}tray_icon$suffix.$ext',
          '$macAssets${sep}app_icon$suffix.$ext',
        ]);
      }
      out.addAll([
        '$exeDir${sep}data${sep}flutter_assets${sep}assets${sep}tray_icon$suffix.$ext',
        '$exeDir${sep}data${sep}flutter_assets${sep}assets${sep}app_icon$suffix.$ext',
        '$exeDir$sep..${sep}data${sep}flutter_assets${sep}assets${sep}tray_icon$suffix.$ext',
        '$exeDir$sep..${sep}data${sep}flutter_assets${sep}assets${sep}app_icon$suffix.$ext',
        '$homeBundleDir${sep}data${sep}flutter_assets${sep}assets${sep}tray_icon$suffix.$ext',
        '$homeBundleDir${sep}data${sep}flutter_assets${sep}assets${sep}app_icon$suffix.$ext',
      ]);
    }
  }
  return out;
}

String? _findIconPath({bool beta = false}) {
  // `AppPaths.bundleDir` instead of the own directory (S367) — the
  // Flutter assets lie under `<bundleDir>/data/`, but the daemon in
  // `<bundleDir>/bin/`. Without this change, of the six
  // candidates below only the `$home/cleona-app` fallback would hit, which does
  // not exist on a normal installation: the tray service would have
  // lost its icon.
  final sep = Platform.pathSeparator;
  // MERGE S370: the candidate list now stands as a separate,
  // checkable function `trayIconCandidatePaths` (it also fixes
  // the `HOME` finding under Windows) — and it gets as root the
  // BUNDLE ROOT, not the directory of the executable. Both
  // are necessary: with `exePath`'s directory the root for the
  // daemon would be at `<bundleDir>/bin`, and exactly that is what the
  // paragraph above warns about. The parameter is called `exeDir` because for
  // the UI it is both at once; here it is the bundle root.
  for (final path in trayIconCandidatePaths(
    exeDir: AppPaths.bundleDir,
    sep: sep,
    beta: beta,
    windowsIcons: Platform.isWindows,
    macBundle: Platform.isMacOS,
  )) {
    if (File(path).existsSync()) return path;
  }
  return null;
}

/// Linux: starts this daemon again, detached, 2 s after this process ends —
/// with the same arguments, from the canonical place in the bundle as it is
/// NOW (after an update or a rollback replaced it).
Future<void> _restartSelfLinux(CLogger log) async {
  final cmdlineBytes = File('/proc/self/cmdline').readAsBytesSync();
  final cmdParts = String.fromCharCodes(cmdlineBytes)
      .split('\x00')
      .where((s) => s.isNotEmpty)
      .toList();
  // Swap argv[0] for the canonical place in the bundle (S367). If the
  // daemon lay in the root before and in `bin/` now (or back), the own
  // command line points to a file that no longer exists — the restart would
  // run into nothing, and quietly, because `Process.start` is detached. The
  // arguments stay unchanged; only the path is updated, and that also only
  // if a file really lies there.
  //
  // A package installation updates into the per-user copy (§22.6): the bundle
  // to restart from is then the copy, with its libraries instead of the ones
  // the starter put on the inherited path.
  final running = AppPaths.bundleDirOf(Platform.resolvedExecutable);
  final bundle = UserCopy.preferredBundle(running);
  if (cmdParts.isNotEmpty) {
    final fresh = AppPaths.daemonPathIn(bundle);
    if (File(fresh).existsSync()) {
      log.info('Restart via $fresh (was: ${cmdParts.first})');
      cmdParts[0] = fresh;
    }
  }
  final quotedCmd = cmdParts.map((p) => "'${p.replaceAll("'", r"'\''")}'").join(' ');
  await Process.start('/bin/bash', [
    '-c',
    'sleep 2 && exec $quotedCmd',
  ],
      environment: UserCopy.restartEnvironment(running, bundle),
      mode: ProcessStartMode.detached);
}

Future<UpdateInstall> _applyAndRestart(BinaryUpdateManager mgr, CLogger log, Future<void> Function() shutdownAll) async {
  try {
    final path = await mgr.getVerifiedBinaryPath(
        Platform.operatingSystem, mgr.targetVersion ?? '');
    if (path == null) {
      log.warn('getVerifiedBinaryPath returned null');
      return UpdateInstall.notReady;
    }
    final ok = await mgr.applyDesktopUpdate(Platform.resolvedExecutable);
    if (ok) {
      log.info('Update applied: v${mgr.targetVersion} — spawning restart helper');
      await CLogger.flushAll();
      if (Platform.isLinux) {
        await _restartSelfLinux(log);
      } else if (Platform.isWindows) {
        final batPath = mgr.windowsUpdateBatPath;
        if (batPath != null) {
          final winPath = batPath.replaceAll('/', '\\');
          log.info('Spawning update-apply.bat: $winPath');
          await Process.start('cmd.exe', ['/c', 'start', '/MIN', '', winPath],
              mode: ProcessStartMode.detached);
        }
      }
      log.info('Shutting down daemon before exit...');
      await shutdownAll();
      return UpdateInstall.carriedOut;
    } else {
      log.warn('applyDesktopUpdate returned false');
      return UpdateInstall.failed;
    }
  } catch (e) {
    log.error('Apply error: $e');
    return UpdateInstall.failed;
  }
}

class _DaemonConfig {
  final String baseDir; // ~/.cleona
  final int? port;
  final String? iconPath;
  final String? publicIp;
  /// Beta-only: skip the machine-global single-instance guard (§15.1).
  /// Used by lab tooling to run N daemons on one machine (never on the
  /// workstation: the app does not run on the host, owner E-9).
  final bool ignoreSingleInstance;
  final bool exportContactSeed;
  final String? identitySelector;
  final String? name;

  _DaemonConfig({
    required this.baseDir,
    this.port,
    this.iconPath,
    this.publicIp,
    this.ignoreSingleInstance = false,
    this.exportContactSeed = false,
    this.identitySelector,
    this.name,
  });
}

_DaemonConfig _parseArgs(List<String> args) {
  String? baseDir;
  int? port;
  String? iconPath;
  String? publicIp;
  bool ignoreSingleInstance = false;
  bool exportContactSeed = false;
  String? identitySelector;
  String? name;

  // S368: here additionally stood `String? legacyProfile` for `--profile`.
  // The branch it controlled was WITHOUT EFFECT: both arms of the
  // case distinction below set `baseDir` to `$home/.cleona`.
  //
  // `--name` does NOT fall with it — the removal plan named both together, but
  // measured, `--name` has two live consumers (`overrideDisplayName`
  // and `displayName` further below) and two live callers
  // (`scripts/install-desktop.sh`, `scripts/update-bootstrap-seed.sh`).

  // Normalise `--key=value` forms (POSIX getopt-style) into separate
  // tokens so the per-flag matcher below can stay simple.
  final flat = <String>[];
  for (final a in args) {
    final eq = a.indexOf('=');
    if (a.startsWith('--') && eq > 2) {
      flat.add(a.substring(0, eq));
      flat.add(a.substring(eq + 1));
    } else {
      flat.add(a);
    }
  }

  for (var i = 0; i < flat.length; i++) {
    switch (flat[i]) {
      case '--base-dir':
        if (i + 1 < flat.length) baseDir = flat[++i];
        break;
      case '--port':
        if (i + 1 < flat.length) port = int.tryParse(flat[++i]);
        break;
      case '--name':
        if (i + 1 < flat.length) name = flat[++i];
        break;
      case '--icon':
        if (i + 1 < flat.length) iconPath = flat[++i];
        break;
      case '--public-ip':
        if (i + 1 < flat.length) publicIp = flat[++i];
        break;
      case '--ignore-single-instance':
        // Beta-only bypass of the machine-global single-instance guard
        // (lab multi-instance). Honored only in beta builds.
        ignoreSingleInstance = true;
        break;
      // `--bootstrap` stood here until S388 (V4.2 §11.7: no node has a
      // special role). It now falls into `default` and ends the start.
      case '--export-contact-seed':
        exportContactSeed = true;
        break;
      case '--identity':
        if (i + 1 < flat.length) identitySelector = flat[++i];
        break;
      default:
        // D-2 (S372, owner decision E-2 = A): unknown switches are
        // NO LONGER silently discarded. `--profile` fell in S368,
        // but `scripts/cleona.service` still passed it through unchanged
        // — the daemon accepted it, discarded it without effect, and an
        // E2E run on 05.09. started with it on a throwaway path, while
        // the daemon itself worked on the real profile and deleted 9.5 GB.
        // Fail closed instead of fail silent, BEFORE any resource creation (lock,
        // log, directory) — `_parseArgs` runs at the very beginning of
        // `main()`.
        RedactedConsole.err(
            'FATAL: unknown switch "${flat[i]}" — daemon does NOT '
            'start.\n'
            'Supported: --base-dir --port --name --icon --public-ip '
            '--identity --export-contact-seed '
            '--ignore-single-instance');
        exit(64);
    }
  }

  // Determine base dir
  //
  // S368: here stood a case distinction on `legacyProfile`, whose
  // BOTH arms set the same value — the branch never did anything other
  // than the rest.
  //
  // A daemon restarted by an update carries the command line of the previous
  // version, whose window named the old directory. It counts as the default,
  // and the profile moves here, before anything reads it (§21.4). Any other
  // directory is the caller's own and stays.
  if (baseDir == null || AppPaths.isDefaultBaseDir(baseDir)) {
    ProfileMove.ensure();
    baseDir = AppPaths.dataDir;
  }

  return _DaemonConfig(
    baseDir: baseDir,
    port: port,
    iconPath: iconPath,
    publicIp: publicIp,
    ignoreSingleInstance: ignoreSingleInstance,
    exportContactSeed: exportContactSeed,
    identitySelector: identitySelector,
    name: name,
  );
}

/// Exit code of a daemon that misses a library it opens by name (S410, I-6):
/// `EX_UNAVAILABLE` from BSD `sysexits.h` ("a service is unavailable … a
/// support program or file does not exist"). Distinct from 1 (refused start),
/// 64 (`EX_USAGE`, wrong arguments) and 99 (unhandled error).
const int kExitNativeLibraryMissing = 69;

/// Linux: opens the three libraries of `linux_native_libraries.dart` and, if
/// one is missing, names it with the package that provides it — on the
/// console, in the daemon log — and ends with [kExitNativeLibraryMissing].
///
/// Until S410 the first crypto call threw `SodiumException('libsodium.so
/// not found')` (or `StateError('liboqs.so not found')`) into the zone
/// handler, which logged "UNHANDLED ASYNC ERROR" with a stack and ended with
/// exit 99 — no package name, and a missing libzstd only surfaced at the
/// first compression, deep in operation.
Future<void> _exitIfNativeLibrariesMissing(CLogger? log) async {
  if (!Platform.isLinux) return;
  final missing = missingLinuxNativeLibraries();
  if (missing.isEmpty) return;
  for (final m in missing) {
    final line = 'ERROR: ${m.describe()}';
    try { RedactedConsole.err(line); } catch (_) {}
    log?.error(line);
  }
  log?.error('A library is missing — the daemon cannot start '
      '(exit $kExitNativeLibraryMissing).');
  await CLogger.flushAll();
  exit(kExitNativeLibraryMissing);
}

Future<void> _exportContactSeed(_DaemonConfig config) async {
  await _exitIfNativeLibrariesMissing(null);
  SodiumFFI();
  OqsFFI().init();

  await IdentityContext.initCrypto(config.baseDir);
  final mgr = IdentityManager(baseDir: config.baseDir);
  final identities = mgr.loadIdentities();
  if (identities.isEmpty) {
    RedactedConsole.err('ERROR: No identities found in ${config.baseDir}');
    exit(1);
  }
  final Identity activeId;
  if (config.identitySelector != null) {
    final sel = config.identitySelector!.toLowerCase();
    final match = identities.where((id) =>
        id.displayName.toLowerCase() == sel ||
        (id.nodeIdHex != null && id.nodeIdHex!.toLowerCase().startsWith(sel)));
    if (match.isEmpty) {
      RedactedConsole.err('ERROR: No identity matching "${config.identitySelector}"');
      exit(1);
    }
    activeId = match.first;
  } else {
    activeId = identities.first;
  }
  final identity = await IdentityContext.createFromIdentity(
    identity: activeId,
    baseDir: config.baseDir,
    masterSeed: mgr.loadMasterSeed(),
    overrideDisplayName: config.name,
  );

  final interfaces = await NetworkInterface.list();
  final localIps = <String>[];
  for (final iface in interfaces) {
    // S376 (P2-4): THE SAME CLASS AS B-4, only in the ContactSeed export.
    // `ownAddrs` below takes the FIRST TWO of these addresses and writes
    // them into the emitted ContactSeed. On a machine with libvirt
    // or Docker the virtual bridge often stands first in the operating
    // system's order — the exported seed then named
    // `192.168.122.1`, and every reader dialled into nothing. Exactly that
    // was measured on 07.09.2026 on the wire (four unanswered SYNs).
    if (!interfaceLeadsAfterOutside(iface.name)) continue;
    for (final addr in iface.addresses) {
      if (addr.isLoopback || addr.isLinkLocal) continue;
      localIps.add(addr.address);
    }
  }

  final ownAddrs = localIps.take(2).map((ip) => '$ip:${config.port}').toList();

  var publicIp = config.publicIp;
  if (publicIp == null) {
    try {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
      final req = await client.getUrl(Uri.parse('https://api.ipify.org'));
      final resp = await req.close().timeout(const Duration(seconds: 10));
      final ip = (await resp.transform(const SystemEncoding().decoder).join()).trim();
      client.close(force: true);
      if (ip.isNotEmpty && ip.contains('.')) publicIp = ip;
    } catch (_) {}
  }
  if (publicIp != null) {
    ownAddrs.add('$publicIp:${config.port}');
  }

  final seed = ContactSeed(
    nodeIdHex: identity.userIdHex,
    displayName: config.name ?? activeId.displayName,
    ownAddresses: ownAddrs,
    seedPeers: const [],
    channelTag: activeNetworkChannel == NetworkChannel.beta ? 'b' : 'l',
    deviceIdHex: identity.deviceNodeIdHex,
    userEd25519Pk: identity.ed25519PublicKey,
    // S368: the FOUNDING key must go along, otherwise the exported
    // seed of a ROTATED identity cannot be recomputed. The UserID
    // falls out of `foundingEd25519Pk` (§4.1 / `IdentityContext.userId`),
    // `ed25519PublicKey` is the CURRENT one — after a rotation these are
    // two different values, and `verifyIntegrity()` would have computed against the
    // wrong one. For a never-rotated identity both are
    // equal, and `toUri()` then omits `fp` itself
    // (`contact_seed.dart:279-282`, "only for rotated identities") —
    // so the normal case does not change.
    foundingEd25519Pk: identity.foundingEd25519Pk,
    createdAtMs: DateTime.now().millisecondsSinceEpoch,
  );

  // NOT redacted, deliberately: this is the program's OUTPUT, not a log line
  // — `--export-contact-seed` prints the seed URI that lab scripts read
  // (`scripts/update-bootstrap-seed.sh`, `scripts/lib/e2e-lab-state.sh`).
  // Pseudonymised addresses and name would make it unusable. It only runs
  // when invoked by hand with that switch, never under the GUI's stdio
  // redirection. Exception listed in
  // `test/smoke/smoke_stderr_goes_through_redaction.dart`.
  stdout.writeln(seed.toUri());
  exit(0);
}

// The addresses that the V4.1 entry calls in addition to the broadcast
// (B-27, S349) came from `node.routingTable.allPeers` here until S351 — the
// V3 node. That was exactly the grip against which `smoke_seam_node_member_
// guard` (AP-1 step 7) stands: the V4.1 entry cascade talked past the V3
// transport instead of replacing it as planned. Since the
// persistent entry pool (`95b2b104`) the same purpose gives the same
// information without V3 — moved to `lib/core/tagline/v41_attach.dart`
// (`vorratUnicastTargets`), source now `v41.entries.dialCandidates()`.


// ══════════════════════════════════════════════════════════════════════
// WHICH NETWORK-CHANGE DETECTION A PLATFORM GETS (S376, P5 fnd. 4)
// ══════════════════════════════════════════════════════════════════════
//
// ── WHY THIS IS A SEPARATE FUNCTION ──────────────────────────────
//
// The decision stood as `if (Platform.isWindows)` in the body of
// `_startNetworkMonitor` and was thus checkable only on the platform
// one happens to be running on. Exactly so the error arose and
// stayed for years: `Platform.isMacOS` had zero occurrences in this
// file, macOS fell into the Linux branch, there
// `Process.start('ip', …)` throws, and the `catch` ended without replacement — a
// daemon entirely without a network-change edge (§22.6).
//
// A guard cannot set `Platform.isMacOS`. But it can query this
// function for EVERY platform, and that is the whole
// purpose: the statement "macOS gets a detection" becomes checkable
// without owning a macOS device.
//
// WHAT IS NOT MEASURED THEREBY: whether the poll also WORKS on macOS. It
// calls `dialableLocalAddresses()`, and that is `NetworkInterface.list` —
// present on macOS, but never run on a device in this project
// (S370: iOS/macOS have never been built from the V4.1 tree).
// What is proven is the code path, not the device.
enum NetworkChangeDetection {
  /// 30-s comparison of the local addresses (`dialableLocalAddresses`).
  poll,

  /// `ip monitor address` from iproute2 — event-driven, Linux.
  ipMonitor,
}

/// Which detection this platform gets.
///
/// The condition is "does the system have `ip monitor`", not "is it
/// Windows". Windows and macOS do not have it, Linux has it. A system
/// without both does not exist in the supported set; if the
/// `ip monitor` start fails anyway, the warning line in the `catch` says what
/// fails.
NetworkChangeDetection networkChangeDetectionFor({
  required bool isWindows,
  required bool isMacOS,
}) =>
    (isWindows || isMacOS)
        ? NetworkChangeDetection.poll
        : NetworkChangeDetection.ipMonitor;

/// S462 L10-8 measurement M-3 (log only): CPU counters of this process at
/// one heartbeat. `processTicks`: utime + stime of all threads from
/// `/proc/self/stat` (fields 14 and 15, in clock ticks — `getconf CLK_TCK`).
/// `mainRunNs` / `mainWaitNs`: the main thread (`/proc/self/schedstat` is
/// the thread whose id is the process id), time on a CPU and time runnable
/// but waiting for one. `null` where `/proc` does not have them (Windows,
/// macOS, a kernel without schedstat).
///
/// S468 measurement M-4 (log only): `majorFaults` — the process's major page
/// faults (`/proc/self/stat` field 12). A drift in which the main thread
/// neither ran nor waited for a CPU is blocked in the kernel: faults > 0 say
/// it waited for memory paged out to disk, 0 points to a synchronous write
/// or read (`S468-RCA-LAUF-1216-REST.md`, R-07B).
class _CpuSample {
  final int processTicks;
  final int mainRunNs;
  final int mainWaitNs;
  final int majorFaults;

  const _CpuSample(
      this.processTicks, this.mainRunNs, this.mainWaitNs, this.majorFaults);

  static _CpuSample? read() {
    if (!Platform.isLinux && !Platform.isAndroid) return null;
    try {
      final stat = File('/proc/self/stat').readAsStringSync();
      // The name in field 2 may hold spaces; the fields after it start
      // behind the last ')'.
      final rest = stat.substring(stat.lastIndexOf(')') + 2).split(' ');
      // rest[0] is field 3 (state); utime is field 14, stime field 15.
      final ticks = int.parse(rest[11]) + int.parse(rest[12]);
      final sched = File('/proc/self/schedstat')
          .readAsStringSync()
          .trim()
          .split(' ');
      // rest[9] is field 12 (majflt).
      return _CpuSample(ticks, int.parse(sched[0]), int.parse(sched[1]),
          int.parse(rest[9]));
    } on Object {
      return null;
    }
  }
}
