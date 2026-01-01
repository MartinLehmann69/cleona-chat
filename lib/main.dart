import 'package:cleona/core/crypto/file_encryption.dart';
import 'package:cleona/core/crypto/hd_wallet.dart';
import 'package:cleona/core/calls/plane_d_host.dart';
import 'package:cleona/core/service/mycelium_seam.dart';
import 'package:cleona/core/update/data_port_http.dart';
import 'package:cleona/core/util/network_metered.dart' as network_metered;
import 'package:cleona/core/link_io/system_proxy.dart' as system_proxy;
import 'package:mycelium/host.dart';
import 'package:mycelium/host_codes.dart' show HostCodes;
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';
import 'package:cleona/ui/screens/calendar_screen.dart';
import 'package:cleona/ui/screens/poll_editor_screen.dart';
import 'package:cleona/ui/screens/home_screen.dart';
import 'package:cleona/ui/screens/nat_wizard/nat_wizard_dialog.dart';
import 'package:cleona/ui/screens/nat_wizard/nat_wizard_flow.dart';
import 'package:cleona/ui/screens/nat_wizard/nat_wizard_instructions_screen.dart';
import 'package:cleona/ui/screens/nat_wizard/nat_wizard_router_select_screen.dart';
import 'package:cleona/core/platform/daemon_stdio.dart';
import 'package:cleona/core/platform/router_db.dart';
import 'package:cleona/core/platform/linux_native_libraries.dart';
import 'package:cleona/ui/screens/native_library_missing_screen.dart';
import 'package:cleona/ui/screens/setup_screen.dart';
import 'package:cleona/ui/screens/settings_screen.dart';
import 'package:cleona/ui/screens/device_management_screen.dart';
import 'package:cleona/ui/screens/identity_detail_screen.dart';
import 'package:cleona/ui/screens/network_stats_screen.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/core/service/gui_device_setting.dart';
import 'package:cleona/core/calls/call_integration_channel.dart';
import 'package:cleona/core/calls/session_behaviour_channel.dart';
import 'package:cleona/core/service/calendar_wiring.dart';
import 'package:cleona/core/calendar/sync/local_caldav_hosting.dart';
import 'package:cleona/core/service/cleona_service.dart';
import 'package:cleona/core/channels/crash_report_builder.dart';
import 'package:cleona/core/channels/system_channel_api.dart'
    show SystemChannelApi;
import 'package:cleona/core/channels/system_channels.dart' show CrashReport;
import 'package:cleona/core/ipc/ipc_client.dart';
import 'package:cleona/core/ipc/ipc_probe.dart' show parseCleonaPortFile;
import 'package:collection/collection.dart';
import 'package:cleona/core/identity/identity_manager.dart';
import 'package:cleona/core/identity/identity_remote_deletion.dart';
import 'package:cleona/core/media/media_store.dart';
import 'package:cleona/core/media/media_vault.dart';
import 'package:cleona/core/media/transient_files.dart';
import 'package:cleona/core/crypto/keyring_service.dart';
import 'package:cleona/core/crypto/keyring_file_warning.dart';
import 'package:cleona/core/crypto/keyring_mobile.dart';
import 'package:cleona/core/config/network_channel.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cleona/core/identity/identity_context.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/tray/tray_status.dart'
    show trayLocaleCode, trayTranslate;
import 'package:cleona/ui/screens/call_screen.dart';
import 'package:cleona/ui/screens/chat_screen.dart';
import 'package:cleona/ui/screens/system_channel_screen.dart';
import 'package:cleona/ui/screens/group_call_screen.dart';
import 'package:cleona/ui/screens/qr_contact_screen.dart';
import 'package:flutter/services.dart';
import 'package:cleona/core/update/install_source.dart';
import 'dart:async';
import 'dart:ui' show PlatformDispatcher;
import 'package:cleona/core/calls/video_engine.dart';
import 'package:cleona/core/calls/video_pipeline.dart' show VideoPipeline;
import 'package:cleona/core/platform/platform_video_texture.dart';
import 'package:cleona/core/calls/group_video_receiver.dart'
    show GroupVideoReceiver;
import 'package:cleona/core/ipc/ipc_video_host.dart';
import 'package:cleona/core/calls/video_lab_picture.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/platform/window_show.dart';
import 'package:cleona/core/platform/android_badge.dart';
import 'package:cleona/core/platform/android_notification_texts.dart';
import 'package:cleona/core/platform/app_paths.dart';
import 'package:cleona/core/platform/profile_move.dart';
import 'package:cleona/core/platform/app_screenshot.dart';
import 'package:cleona/core/platform/capture_exclusion.dart';
import 'package:cleona/core/platform/process_hardening.dart';
import 'package:cleona/core/platform/windows_session.dart';
import 'package:cleona/core/platform/disk_space.dart';
import 'package:cleona/core/platform/device_name.dart' show PlatformDeviceName;
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/log/log_redaction.dart';
import 'package:cleona/core/log/redacted_debug_print.dart';
import 'package:cleona/ui/flutter_error_route.dart';
import 'package:cleona/ui/focus_trace.dart';
import 'package:cleona/ui/text_input_channel_trace.dart';
import 'package:cleona/core/platform/lifecycle_drain_observer.dart';
import 'package:cleona/core/platform/notification_tap.dart';
import 'package:cleona/core/platform/notification_tap_receiver.dart';
import 'package:cleona/core/platform/ios_background_fetch.dart';
import 'package:cleona/ui/theme/skin.dart';
import 'package:cleona/ui/theme/skins.dart';
import 'package:cleona/core/update/update_manifest.dart';
import 'package:cleona/core/update/binary_update_manager.dart';
import 'package:cleona/core/update/gui_update_start.dart';
import 'package:cleona/core/update/update_offer.dart';
import 'package:cleona/core/update/user_copy.dart';
import 'package:cleona/core/service/cover_saver.dart' show CoverSaver;
import 'package:cleona/core/platform/apk_installer.dart';
import 'package:cleona/ui/screens/update_required_screen.dart';
import 'package:cleona/ui/screens/first_start_wipe_notice_screen.dart';
import 'package:cleona/ui/screens/keyring_file_warning_screen.dart';
import 'package:cleona/ui/screens/keychain_takeover_screen.dart';
import 'package:cleona/core/platform/keychain_ffi.dart' show KeychainTakeoverOutcome;
import 'package:cleona/core/platform/first_start_wipe.dart';
import 'package:cleona/ui/components/archive_retrieval_state.dart';
import 'package:cleona/ui/components/archive_preview_cache.dart';
import 'package:cleona/ui/components/call_notice.dart';
import 'package:cleona/ui/components/called_identity_label.dart';
import 'package:cleona/ui/components/escape_pops_route.dart';
import 'package:cleona/ui/components/connection_sheet.dart';
import 'package:cleona/ui/components/transfer_progress_state.dart';
import 'package:cleona/ui/components/crash_report_dialog.dart';
import 'package:cleona/ui/crash_offer_queue.dart';
import 'package:cleona/ui/components/pending_security_dialogs.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:path_provider/path_provider.dart' as pp;


/// S403 (owner decision 03.10.2026): the license texts of the bundled
/// third-party native libraries ship as Flutter assets (see `pubspec.yaml`)
/// and are registered here with Flutter's [LicenseRegistry], so the license
/// page reachable from the settings shows them next to the Flutter/Dart
/// package licenses. The texts are VERBATIM upstream copies — the table of
/// origin is `assets/licenses/INDEX.txt`, and the registered package
/// name is the library name from that table. A new bundled library extends
/// this list AND the README table together (guarded by
/// `test/smoke/smoke_third_party_licenses.dart`).
const List<(String, String)> kThirdPartyLicenseEntries = [
  ('libsodium', 'assets/licenses/libsodium.txt'),
  ('liboqs', 'assets/licenses/liboqs.txt'),
  ('Zstandard', 'assets/licenses/zstd.txt'),
  ('Opus', 'assets/licenses/opus.txt'),
  ('whisper.cpp + GGML', 'assets/licenses/whisper_cpp.txt'),
  ('SQLite3 Multiple Ciphers', 'assets/licenses/sqlite3mc.txt'),
  ('SQLite', 'assets/licenses/sqlite3.txt'),
  ('Monocypher', 'assets/licenses/monocypher.txt'),
  ('BearSSL', 'assets/licenses/bearssl.txt'),
  ('libogg', 'assets/licenses/libogg.txt'),
  ('libvorbis', 'assets/licenses/libvorbis.txt'),
  ('webrtc-audio-processing', 'assets/licenses/webrtc_audio_processing.txt'),
  ('Abseil', 'assets/licenses/abseil.txt'),
  ('libwebrtc', 'assets/licenses/libwebrtc.txt'),
  ('libsmb2', 'assets/licenses/libsmb2.txt'),
];

/// Loads every bundled third-party license text and hands it to
/// [LicenseRegistry.addLicense] as one [LicenseEntryWithLineBreaks] per
/// library. A text that fails to load is logged and skipped — the app must
/// not refuse to start over a license text.
Future<void> _registerThirdPartyLicenses() async {
  for (final (package, asset) in kThirdPartyLicenseEntries) {
    try {
      final text = await rootBundle.loadString(asset);
      LicenseRegistry.addLicense(() async* {
        yield LicenseEntryWithLineBreaks([package], text);
      });
    } catch (e) {
      debugPrint('[main] third-party license not registered: $asset ($e)');
    }
  }
}


/// The crypto start of the UI process: the FFI libraries and the keyring.
///
/// One function for every UI entry point — `main()` and the integration
/// tests (`integration_test/app_test_ci.dart`). S407-7: the CI test had its
/// own copy that loaded the FFI libraries but never started the keyring;
/// since S368/S403 the master seed has no storage location without it, the
/// setup failed with "No keyring available" and the macOS workflow stayed red
/// from 25.09.2026 on.
Future<void> initUiCrypto() async {
  debugPrint('[main] Initializing SodiumFFI...');
  SodiumFFI();
  debugPrint('[main] SodiumFFI OK. Initializing OqsFFI...');
  OqsFFI().init();
  debugPrint('[main] OqsFFI OK.');
  // §4.5.2: start up the keyring. On Linux/Windows the
  // START sequence (`initCrypto`: first-start wipe path, envelope change,
  // cleaner) belongs to the daemon — the UI there ONLY starts up the
  // keyring, see the `else` branch below.
  //
  // S368: here stood "the GUI connects via IPC and never accesses keys
  // directly". That was wrong and carried the finding: `setup_screen.dart`
  // CREATES the master seed in this process and reads it again.
  // Without a keyring it had no admissible storage location there and
  // landed under the raw `db.key` — the chain that S368 closes.
  if (Platform.isAndroid || Platform.isIOS) {
    debugPrint('[main] Initializing KeyringService (mobile)...');
    await MobileKeyringService.init(AppPaths.dataDir);
    await IdentityContext.initCrypto(AppPaths.dataDir);
    debugPrint('[main] KeyringService OK (hw=${KeyringService.instance.isHardwareProtected}).');
  } else if (Platform.isMacOS) {
    debugPrint('[main] Initializing KeyringService (macOS)...');
    await IdentityContext.initCrypto(AppPaths.dataDir);
    debugPrint('[main] KeyringService OK (hw=${KeyringService.instance.isHardwareProtected}).');
  } else {
    // ── THE UI DOES NEED THE KEYRING AFTER ALL (S368) ──────
    //
    // Here stood only "Skipping KeyringService init (daemon owns
    // keyring)". The omission was a saving measure (W3: double
    // DPAPI probe, file locks) — but the UI CREATES the seed on
    // Linux and Windows (`setup_screen.dart:143`,
    // `generateSeedPhrase`) and READS it afterwards itself (`:1880`,
    // `:2097`, `:2888` via `mgr.loadMasterSeed()`). Without a
    // keyring the only way for that was
    // `master_seed.json.enc` under the raw `db.key` — the
    // plaintext key from which the whole chain down to the
    // message store falls.
    //
    // It is EXPRESSLY only the keyring, not `initCrypto`:
    // the first-start wipe path, the envelope change and the cleaner
    // stay with the daemon. Two wipers on one profile would be a
    // race with data loss as the price.
    debugPrint('[main] Initializing KeyringService (desktop GUI — '
        'the seed is created and read here, S368)...');
    await KeyringService.init(AppPaths.dataDir);
    debugPrint('[main] KeyringService OK '
        '(hw=${KeyringService.instance.isHardwareProtected}).');
  }
}

/// The app's own semantics handle (S419, 0b.03). Held while a view exists,
/// released at [AppLifecycleState.detached].
///
/// Why it may not be held for the whole process: a [SemanticsOwner] — and
/// with it a COMPLETE semantics tree, root node 0 included — is only created
/// on the transition "semantics off -> on" (Flutter framework,
/// `PipelineOwner._updateSemanticsOwner`; the new owner triggers
/// `RenderView.scheduleInitialSemantics`).
/// `SemanticsBinding.semanticsEnabled` stays true as long as ANY handle is
/// open (`SemanticsBinding.ensureSemantics` / `_didDisposeSemanticsHandle`).
/// On Android the cached engine outlives its activity
/// (`MainActivity.provideFlutterEngine`); the next activity brings a new
/// FlutterView with a new, empty AccessibilityBridge (Flutter embedding).
/// With a permanent handle there is never an off -> on transition, the
/// framework only sends changed nodes, root node 0 never reaches the new
/// bridge, and its tree stays empty (log line "Attempted to
/// getRootSemanticsNode without a root semantics node.", S419 run
/// 10.11.2026, `mycelium/berichte/S419-RCA-0B03.md`).
///
/// Android sends `detached` when the activity lets go of the engine
/// (`FlutterActivityAndFragmentDelegate.onDetach`, `appIsDetached()`) and
/// `resumed` when the next one shows it (`onResume`, `appIsResumed()`). The
/// Linux and Windows embedders never send `detached`, so the desktop keeps
/// the handle for the whole run as before.
SemanticsHandle? _appSemanticsHandle;

void _keepSemanticsOn() {
  _appSemanticsHandle ??= SemanticsBinding.instance.ensureSemantics();
}

void _releaseSemanticsWhileDetached() {
  _appSemanticsHandle?.dispose();
  _appSemanticsHandle = null;
}

void main() async {
  // §4.5.3: every console line of this process goes through the log
  // redaction — first statement, before anything can call `debugPrint`.
  RedactedDebugPrint.install();
  // S456 E-2 measurement (00w.05): on beta desktop builds the binding gets a
  // messenger that logs the text input channel (`text_input_channel_trace.dart`);
  // everywhere else the default binding below, unchanged.
  final textInputTrace = TextInputTraceBinding.installIfWanted(
      (Platform.isLinux || Platform.isWindows || Platform.isMacOS) &&
          activeNetworkChannel == NetworkChannel.beta);
  WidgetsFlutterBinding.ensureInitialized();
  // §21.4: before anything reads or creates the profile directory.
  final profileMove = ProfileMove.ensure();
  if (profileMove != ProfileMoveOutcome.nothing) {
    debugPrint('[main] $profileMove: ${ProfileMove.lastReport}');
  }
  // §23.10: the native side excluded the window from capture before the
  // first frame; only the test run's switch lifts it (capture_exclusion.dart).
  await CaptureExclusion.applyTestSwitch();

  // S403: the bundled third-party license texts go into Flutter's license
  // registry BEFORE runApp, so the license page (settings → licenses) shows
  // every entry from the first frame on.
  await _registerThirdPartyLicenses();

  // Architecture §23.10: live build on Linux disables core dumps and
  // cross-process memory access. Done before any key material is loaded.
  hardenLinuxProcessMemory(context: 'gui');

  // §19.6: hand the Android platform call to lib/core, which must stay
  // Flutter-free — the daemon is a pure-Dart AOT binary and cannot link
  // dart:ui (S299). Registered here, in the only entry point that actually
  // has a Flutter binding; the daemon leaves it null and falls back to
  // `sideload`, exactly as the previous MissingPluginException branch did.
  InstallSourceDetector.installerPackageNameProvider = () async {
    const channel = MethodChannel('chat.cleona/update');
    return channel.invokeMethod<String?>('getInstallerPackageName');
  };

  // §16.2 (V3.1.117): stamp the Dart heartbeat as early as possible — before
  // FFI/keyring init, which can be slow or crash. The Kotlin watchdog must
  // see a fresh stamp from THIS run, not judge the app by a stale file or a
  // late first stamp after full boot.
  if (Platform.isAndroid) {
    try {
      final dir = Directory(AppPaths.dataDir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      File('${dir.path}/.dart-heartbeat')
          .writeAsStringSync('${DateTime.now().millisecondsSinceEpoch}');
    } catch (_) {}
    CleonaService.apkPathResolver = () async {
      const channel = MethodChannel('chat.cleona/share');
      return await channel.invokeMethod<String>('getApkSourcePath');
    };
  }

  // iOS: resolve writable data container via path_provider BEFORE anything
  // touches AppPaths.home. On iOS, HOME is '/tmp' (sandbox) and the bundle
  // path is read-only — only path_provider gives the correct writable
  // Application Support directory inside the data container.
  if (Platform.isIOS) {
    try {
      final appSupport = await pp.getApplicationSupportDirectory();
      AppPaths.setHome(appSupport.path);
      debugPrint('[main] iOS home set via path_provider: ${appSupport.path}');
      // Mirror ALL CLogger output to Documents/ — the only directory
      // accessible via AFC/iTunes for debug log retrieval on iOS 18+
      // (idevicesyslog no longer shows app-level logs).
      final docs = await pp.getApplicationDocumentsDirectory();
      CLogger.iosMirrorPath = docs.path;
      debugPrint('[main] iOS log mirror: ${docs.path}/logs/');
    } catch (e) {
      debugPrint('[main] path_provider failed: $e — falling back to AppPaths default');
    }
  }

  // Single-Instance (desktops: Linux, macOS, Windows)
  if (Platform.isLinux || Platform.isMacOS || Platform.isWindows) {
    if (_signalExistingInstance()) {
      exit(0);
    }
    _writeGuiLock();
  }

  // §26.5.4: "automatic recovery if the app crashes within 30 s of an
  // update" — the app includes the window (owner 19.10.2026, S407-RUECKNAHME
  // R-2). After the single-instance check: a second start must not judge the
  // running window. Linux and Windows only (daemon + window from one bundle).
  if (Platform.isLinux || Platform.isWindows) {
    final command = [Platform.resolvedExecutable];
    if (Platform.isLinux) {
      try {
        final parts = String.fromCharCodes(
                File('/proc/self/cmdline').readAsBytesSync())
            .split('\x00')
            .where((s) => s.isNotEmpty)
            .toList();
        command.addAll(parts.skip(1));
      } catch (_) {}
    }
    if (await GuiUpdateStart.atStart(command: command, log: _guiUpdateLine)) {
      exit(0);
    }
    // An orderly window exit within its 30 s is no crash. The window's own
    // deliberate exits call `markGuiStopped`; a window closed by the user
    // ends the process without running Dart code on Windows — the runner
    // leaves a note for the next start (windows/runner/main.cpp). Linux
    // hides the window on close (linux/runner/my_application.cc).
  }

  // The start edge of the surface: what an earlier run left behind of its
  // own plaintext in transit (a voice recording, a pasted clipboard item, a
  // camera picture — after a crash, or from a build that never deleted them)
  // goes, before any new one can exist. After the single-instance check: a
  // second start must not clear what the running instance is recording.
  try {
    TransientFiles.sweepSurfaceAtStart();
  } catch (e) {
    debugPrint('[main] transient sweep failed: $e');
  }

  // Mobile: Portrait lock prevents Activity/Scene recreation on rotation
  // which would destroy the in-process node (port conflict, state
  // corruption). Until the CUT of 2026-08-31 that was the `CleonaNode`; since
  // the CUT it is the V4.1 node (`_v41`, see below) — the same
  // reasoning, a different object.
  if (Platform.isAndroid || Platform.isIOS) {
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
  }
  // Android-only: Edge-to-Edge transparent system bars.
  if (Platform.isAndroid) {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
    ));
  }

  // S410, I-6: Linux takes libsodium and libzstd from the system and liboqs
  // from the bundle. A missing one is named, with the package to install,
  // in the user's language — instead of the technical startup error below
  // ("SodiumException: libsodium.so not found" plus a stack, in English).
  if (Platform.isLinux) {
    final missing = missingLinuxNativeLibraries();
    if (missing.isNotEmpty) {
      for (final m in missing) {
        debugPrint('[main] FATAL: ${m.describe()}');
      }
      runApp(NativeLibraryMissingApp(missing: missing));
      return;
    }
  }

  // iOS startup diagnostics: catch FFI init failures that would otherwise
  // silently prevent runApp() from being reached (→ white screen).
  String? startupError;
  try {
    debugPrint('[main] Platform: ${Platform.operatingSystem}, home: ${AppPaths.home}, dataDir: ${AppPaths.dataDir}');
    await initUiCrypto();
  } catch (e, stack) {
    startupError = 'FFI init failed on ${Platform.operatingSystem}\n'
        'home=${AppPaths.home}\ndataDir=${AppPaths.dataDir}\n\n$e\n$stack';
    debugPrint('[main] FATAL: $startupError');
    _logCrash('main-ffi-init', e, stack);
  }

  // Keep accessibility semantics on so AT-SPI / uiautomator can read the
  // widget tree (automated GUI tests via accessibility tools). The handle is
  // released while the engine has no view (AppLifecycleState.detached: on
  // Android the activity is gone while the cached engine lives on) and taken
  // again when a view returns — see `_keepSemanticsOn`.
  _keepSemanticsOn();

  // S420 N2-1C04: the desktop window logs every change of the primary focus
  // (kind of node, never a text) and every platform channel error the
  // framework caught, into the profile's log — see `lib/ui/focus_trace.dart`.
  void Function(String line)? guiInputNote;
  if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
    final guiInputLog = CLogger.get('gui-input', profileDir: AppPaths.dataDir);
    FocusTrace(guiInputLog.info).install();
    // S425 N4-3 measurement: key presses reaching the window (kind and focus,
    // never a key or character) — beta only.
    if (activeNetworkChannel == NetworkChannel.beta) {
      KeyTrace(guiInputLog.info).install();
      // S456 E-2 measurement: the text input channel, both directions.
      textInputTrace?.sink = guiInputLog.info;
    }
    guiInputNote = budgetedNote(guiInputLog.warn);
  }

  // S420 N2-1C04, owner decision variant B: a platform channel error the
  // framework caught is offered through `handleCrash` once no text field
  // holds the focus — on every platform, a soft keyboard loses the typing
  // the same way. It waits while no place to send the report to exists
  // (else `handleCrash` would park it in `_pendingCrashes`, which the
  // connection drains regardless of the focus) and while another crash
  // popup is open (`_crashOffers` would open it right after that one,
  // regardless of the focus as well).
  final deferredCrashOffer = DeferredCrashOffer(
    offer: (error, stack) =>
        CleonaAppState._instance?.handleCrash(error, stack),
    canOffer: () {
      final app = CleonaAppState._instance;
      return app != null &&
          app._crashReportApi != null &&
          !app._crashDialogShowing;
    },
    note: guiInputNote,
  )..install();

  // H7 (#U17): global error handlers — uncaught exceptions otherwise crash
  // Android silently. Mirror of the pattern from service_daemon.dart.
  // Every report goes into crash.log; the crash popup opens for every report
  // with a stack — a platform channel error the framework caught itself
  // only later, when no text field holds the focus (S420 N2-1C04,
  // `lib/ui/flutter_error_route.dart`).
  FlutterError.onError = (details) {
    routeFlutterError(details,
        logCrash: _logCrash,
        openCrashPopup: CleonaAppState._instance?.handleCrash,
        deferCrashPopup: deferredCrashOffer.defer,
        note: guiInputNote,
        focus: () => describeFocusNode(FocusManager.instance.primaryFocus));
    FlutterError.presentError(details);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    _logCrash('PlatformDispatcher', error, stack);
    CleonaAppState._instance?.handleCrash(error, stack);
    return true;
  };

  // If FFI init failed, show error on screen instead of white screen.
  if (startupError != null) {
    runApp(MaterialApp(
      home: Scaffold(
        backgroundColor: Colors.red.shade900,
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Text(
              'Cleona Startup Error:\n\n$startupError',
              style: const TextStyle(color: Colors.white, fontSize: 12,
                fontFamily: 'monospace'),
            ),
          ),
        ),
      ),
    ));
    return;
  }

  // Sec H-5 (V3.1.72) / T13: Hard-block check at startup.
  // Reads the cached, signature-verified update manifest written by the
  // previous session (`CleonaService._manifestsProcess`).
  // If the manifest specifies `minRequiredVersion` and the running app
  // is older, we route to [UpdateRequiredScreen] before any service is
  // constructed. Fail-safe: any IO/parse/signature problem leaves the
  // user on the normal path. On a fresh install no cache exists, so the
  // splash only kicks in once a manifest has been observed at least once.
  UpdateManifest? blockManifest;
  bool hardBlocked = false;
  try {
    final cachedJson = _readCachedManifestSync();
    if (cachedJson != null) {
      final manifest = UpdateChecker().verifyManifest(cachedJson);
      if (manifest != null &&
          UpdateChecker().isHardBlocked(manifest, CleonaService.kCurrentAppVersion)) {
        blockManifest = manifest;
        hardBlocked = true;
      }
    }
  } catch (_) {/* never crash startup on cache IO */}

  // §16.2 (V3.1.117): no runZonedGuarded — runApp in a custom zone competes
  // with the root-zone binding, and PlatformDispatcher.onError (above) is the
  // single global sink for uncaught async errors (+ FlutterError.onError for
  // framework errors).
  // ── THE NOTE FROM THE WIPE PATH (§21.4, S363 option A) ──────────────
  //
  // On Android, iOS and macOS `IdentityContext.initCrypto` has run above in
  // THIS process (l. 157-166) — a wipe from just now is thus
  // already present as a note. On Linux and Windows the DAEMON wipes, and
  // the UI deliberately runs here without `initCrypto`; there the
  // note is that of an EARLIER start. Both are the same call, and
  // both are right: the note stays until someone has
  // confirmed it.
  final wipeNotice = FirstStartWipe.readNotice(AppPaths.dataDir);

  runApp(CleonaApp(
    hardBlocked: hardBlocked,
    blockManifest: blockManifest,
    wipeNotice: wipeNotice,
  ));
}

/// Reads the manifest cache written by [CleonaService._checkForUpdates].
/// Synchronous to keep startup-before-runApp simple — file is small (<2 KB).
/// Returns null if the file does not exist or is unreadable.
String? _readCachedManifestSync() {
  try {
    final file = File('${AppPaths.dataDir}${Platform.pathSeparator}update_manifest_cache.json');
    if (!file.existsSync()) return null;
    return file.readAsStringSync();
  } catch (_) {
    return null;
  }
}

/// Appends a crash entry to `~/.cleona/crash.log`. Swallows all IO errors
/// so the handler itself never crashes.
void _logCrash(String source, Object error, StackTrace? stack) {
  // Bypasses the buffering of CLogger, not its redaction — see the
  // identically worded place in `service_daemon.dart`.
  final entry = LogRedaction.apply(
      '${DateTime.now().toIso8601String()} [$source] $error\n$stack\n\n');
  try {
    final dir = Directory(AppPaths.dataDir);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    File('${dir.path}/crash.log').writeAsStringSync(
      entry, mode: FileMode.append, flush: true);
  } catch (_) {/* never crash the crash handler */}
  if (Platform.isIOS) {
    // Write to CLogger's iOS mirror path (Documents/, AFC-accessible).
    // Falls back to bundle-derived paths if mirror isn't set yet (early crash).
    final candidates = <String>[
      if (CLogger.iosMirrorPath != null)
        '${CLogger.iosMirrorPath}/crash.log',
      if (Platform.environment['HOME'] != null)
        '${Platform.environment['HOME']}/Documents/crash.log',
      '/tmp/crash.log',
    ];
    for (final path in candidates) {
      try {
        final dir = Directory(path).parent;
        if (!dir.existsSync()) dir.createSync(recursive: true);
        File(path).writeAsStringSync(entry, mode: FileMode.append, flush: true);
        break;
      } catch (_) {}
    }
  }
}

/// One line into `gui-update.log` (as `_guiUpdateLog` of the app state), for
/// the window's update start before any state exists.
void _guiUpdateLine(String msg) {
  final line = '${DateTime.now().toIso8601String()} [gui-update] '
      '${LogRedaction.apply(msg)}';
  debugPrint(line);
  try {
    File('${AppPaths.dataDir}/gui-update.log')
        .writeAsStringSync('$line\n', mode: FileMode.append);
  } catch (_) {}
}

/// Checks if another GUI instance is running. If so, write a trigger.
bool _signalExistingInstance() {
  final dataDir = AppPaths.dataDir;
  final lockFile = File('$dataDir/gui.lock');
  if (!lockFile.existsSync()) return false;

  try {
    final otherPid = int.parse(lockFile.readAsStringSync().trim());
    if (otherPid == pid) return false; // It's us
    if (_isGuiProcessAlive(otherPid)) {
      File('$dataDir/gui.show').writeAsStringSync('$pid');
      return true;
    }
  } catch (_) {}

  // Stale lock file
  try { lockFile.deleteSync(); } catch (_) {}
  return false;
}

bool _isGuiProcessAlive(int p) {
  try {
    if (Platform.isWindows) {
      return _isWindowsProcessAlive(p);
    }
    return Process.runSync('kill', ['-0', '$p']).exitCode == 0;
  } catch (_) {
    return false;
  }
}

bool _isWindowsProcessAlive(int p) {
  try {
    final result = Process.runSync(
        'tasklist', ['/FI', 'PID eq $p', '/FO', 'CSV', '/NH']);
    final out = result.stdout.toString().trim();
    if (out.isEmpty || out.startsWith('INFO:')) return false;
    return out.contains('"$p"');
  } catch (_) {
    return false;
  }
}

void _writeGuiLock() {
  final dir = Directory(AppPaths.dataDir);
  if (!dir.existsSync()) dir.createSync(recursive: true);
  File('${dir.path}/gui.lock').writeAsStringSync('$pid');
}

GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

class CleonaApp extends StatefulWidget {
  /// Sec H-5 (V3.1.72) / T13: when true, render [UpdateRequiredScreen] as
  /// the initial route. Determined synchronously in [main] from the cached
  /// signed update manifest.
  final bool hardBlocked;
  final UpdateManifest? blockManifest;

  /// §21.4: report of a first-start wipe path that has not yet been confirmed.
  /// `null` in the normal case.
  final WipeReport? wipeNotice;

  const CleonaApp({
    super.key,
    this.hardBlocked = false,
    this.blockManifest,
    this.wipeNotice,
  });

  @override
  State<CleonaApp> createState() => _CleonaAppState();
}

class _CleonaAppState extends State<CleonaApp> {
  late bool _showHardBlock = widget.hardBlocked && widget.blockManifest != null;

  /// §21.4: as long as set, the message about the wipe path stands before everything
  /// else except the version block screen.
  late WipeReport? _wipeNotice = widget.wipeNotice;

  // B-30: ONE stable AppLocale for the whole app lifetime. Previously a fresh
  // AppLocale() was created on every build() and handed to
  // ChangeNotifierProvider.value, so Consumer2 watched the newest instance while
  // CleonaAppState._appLocale (assigned once in the create-lambda) stayed pinned
  // to the first instance — IPC switch_language then notified an orphaned object
  // and the UI never rebuilt. Calling load() once in initState also restores a
  // persisted locale on startup (it was needlessly re-run on every rebuild before).
  final AppLocale _appLocale = AppLocale();

  @override
  void initState() {
    super.initState();
    // The chosen language comes from the device database once a service is
    // there (`CleonaAppState._guiAdopt`); until then the system language.
    legacyGuiPrefsSweep();
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) {
          final state = CleonaAppState();
          state.appLocaleAdopt(_appLocale);
          // Sec H-5 / T13: if the user already chose "skip into limited" on
          // this session before the appState was constructed (impossible in
          // the current flow — appState is created the first build — but
          // guards against future reordering), re-apply.
          if (!_showHardBlock && widget.hardBlocked) {
            state._sessionReducedMode = true;
          }
          state._boot();
          // Bug #U16 + lifecycle-hijack fix: single observer drains both
          // shares and deep links on resume (and once on cold start).
          LifecycleDrainObserver.register(
            contextProvider: () => navigatorKey.currentContext!,
            serviceProvider: () => state.service,
            onNotificationTap: state.requestOpenFromNotification,
          );
          NotificationTapReceiver.install(state.requestOpenFromNotification);
          return state;
        }),
        ChangeNotifierProvider.value(value: _appLocale),
      ],
      child: Consumer2<CleonaAppState, AppLocale>(
        builder: (context, appState, locale, _) {
          final activeSkin = appState.activeSkin;
          final Widget home;
          if (_showHardBlock && widget.blockManifest != null) {
            // Sec H-5 / T13 splash. Skipping flips the flag locally and
            // marks reducedMode on every per-identity service via appState.
            // §19.6: the sync startup cache-read that produced blockManifest
            // cannot know in-network availability (needs a running service's
            // DHT check) — fold in the live result once CleonaService.
            // onUpdateAvailable has fired for the same manifest version.
            final liveManifest = appState.availableUpdateManifest;
            final inNetworkAvailable = appState.availableUpdateInNetwork &&
                liveManifest != null &&
                liveManifest.version == widget.blockManifest!.version;
            home = UpdateRequiredScreen(
              downloadUrl: widget.blockManifest!.downloadUrl,
              reasonI18nKey: widget.blockManifest!.minRequiredReason
                  ?? 'update_required_kem_v2',
              inNetworkAvailable: inNetworkAvailable,
              onApplyUpdate: appState.applyUpdate,
              updateState: appState.updateState,
              updateProgress: appState.updateProgress,
              onSkipLimited: () {
                appState.setReducedModeSession(true);
                setState(() {
                  _showHardBlock = false;
                });
              },
            );
          } else if (_wipeNotice != null) {
            // §13.8 standard: active and unmistakable, before the
            // first frame of the application. The note is only
            // thrown away on confirmation — whoever closes the application before
            // gets the message at the next start.
            home = FirstStartWipeNoticeScreen(
              report: _wipeNotice!,
              onAcknowledge: () {
                FirstStartWipe.clearNotice(AppPaths.dataDir);
                setState(() => _wipeNotice = null);
              },
            );
          } else if (appState.keychainTakeoverPending) {
            // D-95: a keychain entry of 4.2.3–4.2.6 is present but needs
            // the macOS dialog. Before the setup and before the daemon:
            // nothing may read, generate or overwrite the seed until it is
            // taken over.
            home = KeychainTakeoverScreen(
              onStart: appState.keychainTakeoverRunning
                  ? null
                  : () => unawaited(appState.runKeychainTakeover()),
              running: appState.keychainTakeoverRunning,
              failedOnce: appState.keychainTakeoverFailedOnce,
            );
          } else if (appState.keyringFileWarningPending) {
            // V18: no unlocked OS keyring — the master secret lies in the
            // file-variant containers. A blocking screen before the first
            // HomeScreen frame, shown exactly once (the acknowledge button
            // persists the flag in the device database).
            home = KeyringFileWarningScreen(
              onAcknowledge: appState.acknowledgeKeyringFileWarning,
            );
          } else if (appState.isInitialized) {
            home = const HomeScreen();
          } else if (appState.hasProfile) {
            home = _LoadingScreen(error: appState._initError);
          } else {
            home = SetupScreen(restoreOnly: appState.seedRestoreOnly);
          }
          return Directionality(
            textDirection: locale.textDirection,
            child: MaterialApp(
              key: ValueKey('app_${locale.currentLocale}'),
              navigatorKey: navigatorKey,
              title: activeNetworkChannel == NetworkChannel.beta
                  ? 'Cleona Chat (Beta)' : 'Cleona Chat',
              debugShowCheckedModeBanner: false,
              theme: activeSkin.toLightTheme(),
              darkTheme: activeSkin.toDarkTheme(),
              themeMode: appState.themeMode,
              themeAnimationDuration: const Duration(milliseconds: 400),
              themeAnimationCurve: Curves.easeInOut,
              // S405 (owner decision 1A): Escape closes the topmost page;
              // dialogs keep their own dismiss behaviour
              // (lib/ui/components/escape_pops_route.dart).
              shortcuts: escapePopsRouteShortcuts(),
              actions: escapePopsRouteActions(() => navigatorKey.currentState),
              // §23.10: the application's own screenshot is made from this
              // one boundary around everything a route shows.
              builder: (context, child) => RepaintBoundary(
                key: AppScreenshot.boundaryKey,
                child: child ?? const SizedBox.shrink(),
              ),
              home: home,
            ),
          );
        },
      ),
    );
  }
}

/// Loading screen while daemon starts / IPC connects.
class _LoadingScreen extends StatelessWidget {
  const _LoadingScreen({this.error});
  final String? error;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                error != null ? Icons.error_outline : Icons.lock_outline,
                size: 64,
                color: error != null
                    ? Theme.of(context).colorScheme.error
                    : Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(height: 24),
              Text('Cleona Chat',
                  style: Theme.of(context).textTheme.headlineLarge),
              const SizedBox(height: 16),
              if (error == null) const CircularProgressIndicator(),
              const SizedBox(height: 16),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  child: SelectableText(
                    'Init failed:\n$error',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.error),
                  ),
                )
              else
                Text('Connecting to service...',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ],
          ),
        ),
      ),
    );
  }
}

/// §7.5: an outstanding "rotation quorum not met" warning for one contact —
/// see [ICleonaService.onRotationCoAuthWarning]. Purely a UI-side record;
/// there is no daemon-side counterpart to keep in sync (unlike the pairing /
/// rotation-approval lists, nothing here is ever "answered").
class CoAuthWarning {
  final String contactNodeIdHex;
  final String displayName;
  final int tokensPresent;
  final int tokensRequired;

  const CoAuthWarning({
    required this.contactNodeIdHex,
    required this.displayName,
    required this.tokensPresent,
    required this.tokensRequired,
  });
}

/// §14.4/§14.5: an applied identity rotation of a CONTACT — the "visible
/// warning" of the visibility principle. Fires for EVERY accepted rotation
/// (`ICleonaService.onContactIdentityRotated`), because §14.5 applies the new
/// key even when the quorum cannot be judged ("the new key is **applied
/// anyway** — the **visibility principle**"). [wasVerified] says whether the
/// contact held `verified`/`trusted` before, and only drives how loudly the
/// banner words itself — never whether it appears.
class ContactRotationNotice {
  final String contactNodeIdHex;
  final String displayName;
  final bool wasVerified;

  const ContactRotationNotice({
    required this.contactNodeIdHex,
    required this.displayName,
    required this.wasVerified,
  });
}

/// §4.5.4 (S398, E-A9): a FORK of a contact's rotation chain — two
/// successors of one key; the old keys are in other hands. Nothing was
/// adopted; the banner asks the user to verify the contact in person.
class ContactKeyForkNotice {
  final String contactNodeIdHex;
  final String displayName;

  const ContactKeyForkNotice({
    required this.contactNodeIdHex,
    required this.displayName,
  });
}

/// §7.5 / §14.5: a LINKED DEVICE of a contact actively rejected a rotation —
/// the strongest theft signal the system has. Distinct from
/// [CoAuthWarning] (which says "the quorum was not reached"): here a device
/// did not merely stay silent, it objected.
class RotationRejectionNotice {
  final String contactNodeIdHex;
  final String displayName;

  const RotationRejectionNotice({
    required this.contactNodeIdHex,
    required this.displayName,
  });
}

/// Whether the one-time V18 warning stands: this DESKTOP machine's keyring
/// fell to the file variant (no Secret Service, or a LOCKED collection
/// behind automatic login), a master seed exists, and the warning has not
/// been acknowledged yet.
///
/// Mobile is excluded deliberately: an unregistered mobile keyring is a
/// broken build state with its own gate flow (`keyring_mobile.dart`), and
/// the warning text speaks of the disk and the computer name. Windows and
/// macOS answer the question as well — on both, a working backend is
/// chosen by [KeyringService.init] and only the failure path lands here.
bool _keyringFileVariantWarningDue() {
  // S427 measurement (gui-00d 00d.11, run 20261118-151542): the warning did
  // not appear and no line said which exit was taken — one line per exit.
  void say(String why) => debugPrint('[main] keyring file warning: $why');
  if (!Platform.isLinux && !Platform.isWindows && !Platform.isMacOS) {
    say('not due — no desktop platform');
    return false;
  }
  if (!KeyringService.isInitialized ||
      KeyringService.instance.isHardwareProtected) {
    say('not due — keyring ${KeyringService.isInitialized ? "hardware-protected" : "not initialised"}');
    return false;
  }
  final seed = IdentityManager().loadMasterSeed();
  if (seed == null) {
    say('not due — no master seed readable');
    return false;
  }
  final shown = keyringFileWarningShown(
      AppPaths.dataDir, HdWallet.deriveSharedFileEncKey(seed));
  say(shown ? 'not due — already shown on this device' : 'DUE — file variant, not shown yet');
  return !shown;
}

class CleonaAppState extends ChangeNotifier with WidgetsBindingObserver {
  static CleonaAppState? _instance;

  /// S451 A-6 measurement (AVM 60.A01): which event asked for the latest
  /// rebuild. A service callback that carries an event names it in
  /// [_pendingNotifyCause] right before `notifyListeners()`; every other
  /// caller counts as `other`. Read by the chat list's log line only.
  String? _pendingNotifyCause;
  int notifySeq = 0;
  String lastNotifyCause = 'none';
  DateTime? lastNotifyAt;

  ICleonaService? _service;
  IpcClient? _ipcClient;
  bool _isInitialized = false;
  bool _hasProfile = false;
  String? _initError;

  /// V18 (02.10.2026): set while the one-time warning about the file
  /// variant of the keyring stands — the machine has no unlocked OS
  /// keyring (headless or automatic login), the master secret lies in
  /// the file-variant containers, and the user has not acknowledged the
  /// warning yet. Evaluated at the start of [initialize]; cleared by
  /// [acknowledgeKeyringFileWarning], which persists the flag in the
  /// device database so it is shown EXACTLY ONCE.
  bool _keyringFileWarningPending = false;
  bool get keyringFileWarningPending => _keyringFileWarningPending;

  /// D-95: set while the keychain holds an entry of 4.2.3–4.2.6 that this
  /// build cannot read without the macOS dialog. Evaluated in [_boot]
  /// before anything reads the seed; cleared only by a takeover that
  /// succeeded. While it stands, neither the setup nor the daemon starts.
  bool _keychainTakeoverPending = false;
  bool get keychainTakeoverPending => _keychainTakeoverPending;
  bool _keychainTakeoverRunning = false;
  bool get keychainTakeoverRunning => _keychainTakeoverRunning;
  bool _keychainTakeoverFailedOnce = false;
  bool get keychainTakeoverFailedOnce => _keychainTakeoverFailedOnce;

  /// Whether a keychain entry is present but not readable right now.
  static bool _keychainTakeoverDue() {
    if (!KeyringService.isInitialized) return false;
    final ring = KeyringService.instance;
    if (!ring.canTakeOver) return false;
    final names = ring.unreadableEntries();
    if (names.isNotEmpty) {
      debugPrint('[main] keychain: present but not readable: '
          '${names.join(', ')} — takeover pending (D-95)');
    }
    return names.isNotEmpty;
  }

  /// S413 (finding D): set when the master seed is present but not readable
  /// and this keyring has no takeover (Windows: DPAPI refuses
  /// `master_seed.dpapi`). Evaluated in [_boot] instead of reading the
  /// profile, which would throw; the setup then offers only the restore
  /// from the 24 words, the planned way (§13.5.2: delete the profile
  /// completely, then the words).
  bool _seedRestoreOnly = false;
  bool get seedRestoreOnly => _seedRestoreOnly;

  /// Whether the master seed is present but not readable and no takeover
  /// can read it (every keyring but macOS, D-95).
  static bool seedRestoreOnlyDue() {
    if (!KeyringService.isInitialized) return false;
    final ring = KeyringService.instance;
    if (ring.canTakeOver) return false;
    if (!ring.unreadableEntries().contains('master_seed')) return false;
    debugPrint('[main] keyring: master_seed present but not readable, no '
        'takeover — setup offers only the restore from the 24 words');
    return true;
  }

  /// The button of [KeychainTakeoverScreen]. Bounded (two minutes); a
  /// declined or unanswered dialog leaves the screen and offers it again.
  Future<void> runKeychainTakeover() async {
    if (_keychainTakeoverRunning) return;
    _keychainTakeoverRunning = true;
    notifyListeners();
    final outcome = await KeyringService.instance.takeOverUnreadable();
    _keychainTakeoverRunning = false;
    final stillDue = outcome != KeychainTakeoverOutcome.done ||
        _keychainTakeoverDue();
    if (stillDue) {
      _keychainTakeoverFailedOnce = true;
      notifyListeners();
      return;
    }
    _keychainTakeoverPending = false;
    notifyListeners();
    _bootProfile();
  }

  /// The acknowledge button of the warning screen. Marks the flag in the
  /// device database (device-wide row, no second key) and lets the app
  /// continue into the HomeScreen.
  void acknowledgeKeyringFileWarning() {
    try {
      final seed = IdentityManager().loadMasterSeed();
      if (seed != null) {
        markKeyringFileWarningShown(
            AppPaths.dataDir, HdWallet.deriveSharedFileEncKey(seed));
      } else {
        debugPrint('[main] Keyring file warning acknowledged without a '
            'seed — the flag is not persisted, the warning returns.');
      }
    } catch (e) {
      debugPrint('[main] Could not persist the keyring warning flag ($e) '
          '— it will be shown again at the next start.');
    }
    _keyringFileWarningPending = false;
    notifyListeners();
  }

  /// S395 (S394-5): exit status of the daemon THIS GUI started (Linux).
  /// `null` when the daemon was already running or was started otherwise —
  /// then the crash report says so instead of guessing.
  Future<int>? _daemonExit;

  /// V2.3: texture-based video delivery. [CallScreen] registers a callback
  /// that receives the remote peer's texture id (non-null = video active,
  /// null = video stopped). No longer per-frame — the texture is valid for
  /// the pipeline's lifetime; the native backend renders into it continuously.
  void Function(int? textureId)? onRemoteVideoTextureChanged;

  /// Group call video (S442 GV-2): the texture each participant's picture is
  /// drawn into, by participant (UserID hex). Filled from
  /// `CleonaService.onGroupVideoTexture` (in-process service) or, on the
  /// desktop, from the group receiver this window's video host runs
  /// (S461 V-2); a participant without an entry shows its avatar.
  final Map<String, int> _groupVideoTextures = {};
  Map<String, int> get groupVideoTextures =>
      Map.unmodifiable(_groupVideoTextures);

  /// A participant's picture became drawable under [textureId], or is gone
  /// when it is null — what `CleonaService.onGroupVideoTexture` reports.
  void groupVideoTextureChanged(String senderHex, int? textureId) {
    if (textureId == null) {
      if (_groupVideoTextures.remove(senderHex) == null) return;
    } else {
      if (_groupVideoTextures[senderHex] == textureId) return;
      _groupVideoTextures[senderHex] = textureId;
    }
    notifyListeners();
  }

  /// Non-null while a second (or later) identity is being created.
  /// Set before PQ keygen starts so the IdentityTabBar can show
  /// a "creating..." placeholder chip with a spinner immediately.
  String? _creatingIdentityName;
  String? get creatingIdentityName => _creatingIdentityName;
  /// Sec H-5 (V3.1.72) / T13: true after the user clicked "open anyway
  /// (limited)" on the [UpdateRequiredScreen]. Per-session, not persisted.
  /// Propagated to every concrete [CleonaService] (in-process) and,
  /// on Desktop, pushed to the daemon via [IpcClient.setReducedModeSession]
  /// (follow-up task 2026-04-26). See sec-h5 §8.2.
  bool _sessionReducedMode = false;

  /// Toggle reducedMode for this GUI session. Sets the flag on every
  /// concrete [CleonaService] currently known to this state (in-process
  /// multi-identity), pushes it to the daemon over IPC (Desktop), and
  /// stores the value so future services created via [_boot] /
  /// identity-add inherit it.
  void setReducedModeSession(bool v) {
    _sessionReducedMode = v;
    for (final service in _inProcessServices.values) {
      service.reducedMode = v;
    }
    if (_service is CleonaService) {
      (_service as CleonaService).reducedMode = v;
    }
    // Desktop IPC path: push to daemon (sets all per-identity services
    // there) and refresh listeners again once the wire round-trip lands so
    // the [ReducedModeBanner] reflects the daemon's mirrored flag.
    final ipc = _ipcClient;
    if (ipc != null) {
      ipc.setReducedModeSession(v).then((_) => notifyListeners());
    }
    notifyListeners();
  }
  ThemeMode _themeMode = ThemeMode.system;
  Timer? _showTriggerTimer;
  Timer? _heartbeatTimer;
  DateTime? _heartbeatLastAt;
  int _heartbeatTick = 0;
  AppLocale? _appLocale;

  /// Takes over the language management AND reports every change to the
  /// daemon (owner decision V-10-a = b, 09.09.2026).
  ///
  /// The daemon draws the tray state text (§22.9) and until S377 had
  /// only `Platform.localeName` — the language of the OPERATING SYSTEM. The
  /// listener hangs on `AppLocale` itself and not on the language selector,
  /// because there are TWO ways to change the language: the selection in the
  /// settings (`language_selector.dart`) and the GUI action
  /// `switch_language` from the E2E path. One listener covers both.
  void appLocaleAdopt(AppLocale locale) {
    _appLocale?.removeListener(_uiLanguageReport);
    _appLocale?.removeListener(_androidNotificationTextsSend);
    _appLocale = locale;
    locale.addListener(_uiLanguageReport);
    locale.addListener(_androidNotificationTextsSend);
    locale.onChosen = (code) => _guiChoose(kGuiFieldLocale, code);
    _uiLanguageReport();
    _androidNotificationTextsSend();
  }

  /// Android: the words of the system notifications in the app language
  /// (S410-F, working rule 7) — on adoption and on every language change,
  /// by both ways of changing it (the same listener as
  /// [_uiLanguageReport]). The platform stores them; what stands on screen
  /// is redrawn at once: the channel names, the unread summary and the
  /// service notice.
  void _androidNotificationTextsSend() {
    if (!Platform.isAndroid) return;
    final locale = _appLocale;
    if (locale == null) return;
    const channel = MethodChannel('chat.cleona/notification');
    channel.invokeMethod(
        'setNotificationTexts', androidNotificationTexts(locale.get));
    _updateAndroidBadge();
    _lastNotificationText = '';
    _updateAndroidNotification();
  }

  // ── GUI device-wide choices in the device database (S407, §4.5.3) ─────

  /// Choices made while no service could store them (first setup: no master
  /// seed, so no device database). Written by [_guiAdopt] once one can.
  final Map<String, Object?> _guiPending = {};

  /// The service whose stored choices were last applied — they are read
  /// once per service, not at every state change.
  ICleonaService? _guiAdoptedFrom;

  /// A write of [_guiPending] is under way — one at a time.
  bool _guiFlushing = false;

  void _guiChoose(String field, Object? value) {
    final svc = _service;
    if (svc == null) {
      _guiPending[field] = value;
      return;
    }
    svc.setGuiDeviceSetting(field, value).then((stored) {
      if (!stored) _guiPending[field] = value;
    });
  }

  /// Writes pending choices and applies the stored ones of the current
  /// service. Called on every state change; cheap after the first time.
  void _guiAdopt() {
    final svc = _service;
    if (svc == null) return;
    if (_guiPending.isNotEmpty && !_guiFlushing) {
      _guiFlushing = true;
      final batch = Map<String, Object?>.from(_guiPending);
      Future.wait(batch.entries.map((e) =>
          svc.setGuiDeviceSetting(e.key, e.value).then((stored) {
            if (stored && identical(_guiPending[e.key], e.value)) {
              _guiPending.remove(e.key);
            }
          }))).whenComplete(() => _guiFlushing = false);
    }
    if (identical(_guiAdoptedFrom, svc)) return;
    _guiAdoptedFrom = svc;
    final stored = svc.guiDeviceSettings;
    final theme = stored[kGuiFieldTheme];
    if (!_guiPending.containsKey(kGuiFieldTheme) &&
        theme is int &&
        theme >= 0 &&
        theme < ThemeMode.values.length &&
        ThemeMode.values[theme] != _themeMode) {
      _themeMode = ThemeMode.values[theme];
      notifyListeners();
    }
    final locale = stored[kGuiFieldLocale];
    if (!_guiPending.containsKey(kGuiFieldLocale) && locale is String) {
      _appLocale?.adoptStored(locale);
    }
  }

  /// Only sets a field on the IPC client. By itself it costs NO
  /// message — the code travels with the next request that is due anyway
  /// (`IpcClient._sendRequest`).
  void _uiLanguageReport() {
    _ipcClient?.uiLocale = _appLocale?.currentLocale;
  }
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  List<ConnectivityResult> _connectivityResults = [];
  // The settling, the last address list (S380) and the guard against two
  // edges at once lie in the delivery layer since S407-LB-P14
  // (`NetworkWatch`, `mycelium/lib/network_watch.dart`).
  String _lastNotificationText = '';

  /// Buffered incoming 1:1/group call when the Navigator is not yet attached.
  /// Drained via [WidgetsBinding.instance.addPostFrameCallback] once the
  /// [MaterialApp] has rendered its first frame and [navigatorKey.currentState]
  /// is non-null. Fixes the Linux-Desktop race where an early `incoming_call`
  /// event arrived before `runApp` finished building.
  CallInfo? _pendingIncomingCall;

  /// The service that owns [_pendingIncomingCall] (see
  /// [_showIncomingCallScreen]); null in IPC mode.
  ICleonaService? _pendingIncomingCallOwner;
  GroupCallInfo? _pendingIncomingGroupCall;

  /// The service that owns [_pendingIncomingGroupCall]; null in IPC mode.
  ICleonaService? _pendingIncomingGroupCallOwner;

  /// Current connectivity results from connectivity_plus.
  /// Used by HomeScreen to display connection status icon.
  List<ConnectivityResult> get connectivityResults => _connectivityResults;

  /// Peers with confirmed mutual contact in this session.
  ///
  /// IN-PROCESS THE V3 SOURCE HAS GONE (CUT, 31.08.): it was
  /// `NodeHost.confirmedPeerCount` -> `CleonaNode.confirmedPeerIds`, i.e.
  /// Kademlia peers. The V4.1 replacement is NOT this quantity, but
  /// [syncPartnersOutbound] (§25.4/§22.9: confirmed sync partners are
  /// the input quantity of the connection icon). Putting the one in place
  /// of the other would be exactly the surrogate that §22.7
  /// excludes — that is why `0` stands here and not a substitute value.
  /// The IPC path stays untouched; it belongs to the `ipc_*` package.
  int get confirmedPeerCount {
    if (_ipcClient != null) return _ipcClient!.confirmedPeerCount;
    return 0;
  }

  /// §22.7 — the readiness state for the display layer.
  ///
  /// Via [service] and not via [_nodeHost]: readiness
  /// arises in the V4.1 delivery layer, and that hangs on the service, not
  /// on the node. Without a service `searching` — that is the cautious
  /// direction, the same as in `CleonaService.readinessState`.
  String get readinessState => _service?.readinessState ?? kReadinessSearching;

  /// §25.4 — confirmed sync partners by direction, for the display.
  ///
  /// Outgoing is the input quantity of the five-tier
  /// connection icon (§22.9: "The tiering's input quantity is the
  /// count of verified outbound sync partners"). Incoming says what
  /// this node carries for others.
  int? get syncPartnersOutbound => _service?.syncPartnersOutbound;
  int? get syncPartnersInbound => _service?.syncPartnersInbound;
  int get independentSyncPartners => _service?.independentSyncPartners ?? 0;


  // ── UI peer counter (S252) ─────────────────────────────────────────
  // Confirmed + relay-reachable peers. Must be used by ALL UI surfaces
  // that display a peer count (Home badge, Settings, Contacts, Status).
  // The comparison with `NetworkStats.activePeerCount` stood here until
  // 01.09.2026 (S360). The field has gone — the network statistics now show
  // the direction-separated partner counts (§25.4) and read them
  // from the same source as this line. Reasoning in detail in
  // `service_interface.dart` at [peerCount].
  int get reachablePeerCount {
    // Like [confirmedPeerCount]: in-process without V3 source and without
    // substitute quantity. §25.4 lists the V4.1 numbers separately.
    if (_ipcClient != null) return _ipcClient!.reachablePeerCount;
    return 0;
  }

  /// True when UPnP/PCP successfully opened an inbound port mapping — used by
  /// the connection-status icon to split "strong (Hulk)" from "good (normal man)".
  bool get hasPortMapping {
    // ── UNTIL S373 A THREEFOLD WRONG TOMBSTONE STOOD HERE ──────────
    //
    // "V4.1 opens no port forwarding — it knows neither hole
    // punching nor port prediction." Of the three statements none was
    // tenable any more since 02.09.: hole punching and port prediction exist
    // for calls (`calls/punch_window.dart`,
    // `calls/address_candidates.dart:389-411`), and the port mapping was
    // brought back on 07.09.2026 with owner approval
    // (`lib/core/link_io/port_mapper.dart`). Right about the paragraph was
    // only that the V3 carrier lay in `lib/core/network/`.
    //
    // BOTH PATHS NOW READ THE SAME SOURCE: via IPC the daemon, which
    // sends `CleonaService.hasPortMapping` (`ipc_server.dart:233`), and
    // in-process the same getter directly. The `false` fallback only applies
    // when no service hangs at all.
    if (_ipcClient != null) return _ipcClient!.hasPortMapping;
    return _service?.hasPortMapping ?? false;
  }

  /// Whether transport is using mobile fallback (WiFi broken, mobile works).
  /// When true, icon should show mobile even if OS reports WiFi.
  // `final`, because since the CUT there is no writer any more: the
  // observer was `NodeHost.onMobileFallbackChanged` ->
  // `Transport.isMobileFallbackActive`. V4.1 holds ONE socket set and
  // knows no substitute path with dead WLAN. The value deliberately stays as a
  // field (instead of disappearing as a constant in the getter), so that
  // the place stays visible at which a V4.1 counterpart would have to
  // dock.
  final bool _mobileFallbackActive = false;
  bool get isMobileFallbackActive {
    // Gone in-process: the mobile fallback socket was a
    // `Transport` state from `lib/core/network/`. V4.1 holds ONE
    // socket set via `UdpSocketSet` and knows no substitute path with
    // dead WLAN — reported gap, no substitute value.
    if (_ipcClient != null) return _ipcClient!.mobileFallbackActive;
    return _mobileFallbackActive;
  }

  // System channel crash reporting (§9.5)
  final List<(Object, StackTrace)> _pendingCrashes = [];
  bool get _crashDialogShowing => _crashOffers.showing;

  /// The way of every crash report to its opt-in popup: it waits for
  /// `ready` (§22.7.2), for a navigator and for the popup before it, and is
  /// never discarded for want of a holder (§16.7 "the report rests").
  /// Offered when a popup closes and at the next notification in which the
  /// service is `ready` (every readiness change notifies, `onStateChanged`)
  /// — no clock.
  late final CrashOfferQueue<SystemChannelApi> _crashOffers = CrashOfferQueue(
    api: () => _crashReportApi,
    isReady: () => _crashReportService?.isReady ?? false,
    canOpen: () => navigatorKey.currentContext != null,
    // §16.7: the popup is the preview; a known fingerprint is shown in it
    // with "+1" / "send my report as a variant" — the user decides.
    open: (api, report) => showCrashReportDialog(
      context: navigatorKey.currentContext!,
      service: _crashReportService!,
      api: api,
      report: report,
    ),
  );

  // In-process multi-identity state (Android, iOS, macOS-no-daemon)

  /// The ONE mycelium host of this process (S387, V4.2 §4.5.1): one node,
  /// one port, one mailbox per identity. Replaces `V41Runtime` +
  /// `V41Host` per identity.
  Host? _host;

  /// The HTTP delivery at the host port (§26.6.5, S386 part A).
  DataPortHttp? _delivery;
  final Map<String, CleonaService> _inProcessServices = {};
  final Map<String, IdentityContext> _inProcessContexts = {};

  /// Reminders and the external-sync cadence of the in-process services
  /// (§18.1.6, §18.2, D-125) — the same wiring the daemon uses.
  CalendarWiring? _calendar;

  /// The local CalDAV server of the app process — Android only, READ-ONLY
  /// (§18.2 "no two-way Android sync", D-125 (5), S461 E-22). The
  /// foreground service keeps the process and the listener alive (§12.6).
  /// Null on iOS (a suspended app does not listen) and on the desktop (the
  /// daemon hosts it).
  LocalCalDavHosting? _localCalDav;

  /// Read by the calendar sync screen for its in-process bridge.
  LocalCalDavHosting? get localCalDav => _localCalDav;

  /// Is the app in the foreground? The edge counter for the catch-up harvest.
  ///
  /// SINCE S376 IT LIES HERE and no longer only in every service: the
  /// NODE PART of the foreground edge is run once by the process (P5
  /// finding 5), and whoever runs it needs the edge.
  ///
  /// Initial value `false`, so that the first report `resumed` counts as an edge
  /// — the same assumption as in `CleonaService._isAppResumed`.
  bool _appResumed = false;

  /// This process has been connected to the daemon before (desktop). A
  /// later connection is a reconnect, not an opening of the application.
  bool _daemonConnectedBefore = false;

  /// S407-E7: this GUI process was started by a version restart
  /// ([_spawnGuiRestartHelper] with `versionRestart`) — a second restart
  /// would loop (`ipcVersionAction`).
  static final bool _guiVersionRestarted =
      Platform.environment['CLEONA_GUI_VERSION_RESTART'] == '1';

  /// S407-E7: the daemon was replaced once for a version difference in this
  /// process — a second replacement would loop.
  bool _daemonReplacedForVersion = false;

  /// S407-E7 (v4_2 §22.1): daemon and GUI are one program in two processes
  /// and must run one version. [client] reached a daemon of
  /// `client.daemonAppVersion`. Returns `true` when this connection is not
  /// used — the GUI restarts itself, or the daemon was replaced and
  /// [initialize] ran again.
  Future<bool> _versionRestore(IpcClient client) async {
    final action = ipcVersionAction(
        gui: CleonaService.kCurrentAppVersion,
        daemon: client.daemonAppVersion,
        guiRestarted: _guiVersionRestarted);
    if (action == IpcVersionAction.none) return false;
    _guiUpdateLog('version: GUI ${CleonaService.kCurrentAppVersion}, daemon '
        '"${client.daemonAppVersion}" -> ${action.name}');
    if (action == IpcVersionAction.restartGui) {
      client.onDaemonDied = null;
      client.onIpcStalled = null;
      await client.stop();
      _spawnGuiRestartHelper(versionRestart: true);
      return true;
    }
    if (_daemonReplacedForVersion) {
      // The daemon started from this GUI's own bundle still runs another
      // version: the installation itself is mixed. Replacing again would
      // loop; the connection is used as it is and the case is logged.
      _guiUpdateLog('version: daemon from the own bundle runs another '
          'version — installation is mixed, no further replacement');
      return false;
    }
    _daemonReplacedForVersion = true;
    client.onDaemonDied = null;
    client.onIpcStalled = null;
    await client.stop();
    _killExistingDaemon();
    await initialize();
    return true;
  }


  ICleonaService? get service => _service;
  IpcClient? get ipcClient => _ipcClient;

  /// Refreshes UI after identity changes.
  void refresh() => notifyListeners();

  /// Called from the global error handlers to queue a crash for reporting.
  /// If a CleonaService is available and the UI is ready, shows the dialog
  /// immediately; otherwise queues it for later processing.
  void handleCrash(Object error, StackTrace stack) {
    final service = _activeCleonaService;
    if (service != null) {
      try {
        service.saveState();
      } catch (_) {}
    }
    final api = _crashReportApi;
    if (api == null) {
      _pendingCrashes.add((error, stack));
      return;
    }
    _crashOffers.offer(api, _buildCrashReport(error, stack));
  }

  /// When this state was created — the uptime a crash report of the desktop
  /// window names (the window holds no `CleonaService`, S417 W-1).
  final DateTime _createdAt = DateTime.now();

  /// Where a crash report goes after the opt-in popup (§16.7): the
  /// in-process service on Android/iOS/macOS without a daemon, the daemon's
  /// system channels over IPC on the desktop (S417 W-1 — until then a crash
  /// of the desktop window stayed in [_pendingCrashes] and the popup never
  /// appeared). Null while neither is there.
  SystemChannelApi? get _crashReportApi =>
      _activeCleonaService?.systemChannelApi ?? _ipcClient?.systemChannelApi;

  /// The service behind [_crashReportApi] — its `ReadinessGate.isReady` is
  /// the gate of §22.7.2 for the crash popup.
  ICleonaService? get _crashReportService => _activeCleonaService ?? _ipcClient;

  CrashReport _buildCrashReport(Object error, StackTrace stack) {
    final service = _activeCleonaService;
    if (service != null) return service.crashReporter.buildReport(error, stack);
    return buildCrashReport(error, stack,
        startedAt: _createdAt,
        peerCount: _ipcClient?.independentSyncPartners ?? 0);
  }

  CleonaService? get _activeCleonaService {
    final s = _service;
    if (s is CleonaService && _inProcessServices.containsValue(s)) {
      return s;
    }
    if (_inProcessServices.isNotEmpty) {
      return _inProcessServices.values.first;
    }
    return null;
  }

  void _processPendingCrashes() {
    if (_pendingCrashes.isEmpty) return;
    final api = _crashReportApi;
    if (api == null) return;
    final pending = List<(Object, StackTrace)>.from(_pendingCrashes);
    _pendingCrashes.clear();
    for (final (error, stack) in pending) {
      _crashOffers.offer(api, _buildCrashReport(error, stack));
    }
  }

  /// S417 W-1: a daemon that vanished under the previous window without an
  /// orderly stop ([_logDaemonCrash]) is offered now, in the same opt-in
  /// popup with its preview (§16.7). The record goes when the popup shows
  /// it — at most once per crash; when the popup cannot show it now (no
  /// navigator yet, another crash popup open) it waits in [_crashOffers],
  /// and the record stays for the next start should the window end first.
  void _offerDaemonExitReport(SystemChannelApi api) {
    final record = DaemonExitRecord.load(_baseDir);
    if (record == null) return;
    _crashOffers.offer(api, record.toReport(),
        onShown: () => DaemonExitRecord.drop(_baseDir));
  }

  @override
  void notifyListeners() {
    notifySeq++;
    lastNotifyCause = _pendingNotifyCause ?? 'other';
    _pendingNotifyCause = null;
    lastNotifyAt = DateTime.now();
    super.notifyListeners();
    if (Platform.isAndroid) _updateAndroidNotification();
    _crashOffers.offerNext();
  }

  /// Updates the foreground service notification with current connection status.
  void _updateAndroidNotification() {
    final hasNetwork = _connectivityResults.isNotEmpty &&
        !_connectivityResults.contains(ConnectivityResult.none);
    final hasWifi = _connectivityResults.contains(ConnectivityResult.wifi) ||
        _connectivityResults.contains(ConnectivityResult.ethernet) ||
        _connectivityResults.contains(ConnectivityResult.vpn);
    final hasMobile = _connectivityResults.contains(ConnectivityResult.mobile);

    // §22.9: "Android foreground notification | Readiness state as the
    // leading statement." Until AP-5 a PEER COUNT stood here and, what
    // weighs more heavily, the word "Verbunden" — a success message that
    // §22.7 expressly forbids before `ready` ("before `ready`, the app
    // reports progress, not success"). A reachable peer count says
    // nothing about whether a message can be placed.
    //
    // COMPOSITION (§22.9 "Text of the Android foreground notification"):
    // one of three fixed texts per state, followed by the connection
    // kind — a TRAILING addition, because it answers a different question
    // (§22.9: "complementary … not competing").
    //
    // The texts come from `translations.dart` (§24.4.1). Before, they
    // were German literals — in each of the 34 languages the same German
    // line in the system bar.
    final locale = _appLocale;
    String t(String key) => locale == null ? key : locale.get(key);

    final String text;
    if (!hasNetwork) {
      // No network is no readiness statement, but the absence
      // of the prerequisite — it takes precedence.
      text = t('conn_offline');
    } else {
      final state = switch (readinessState) {
        kReadinessReady => t('readiness_ready'),
        kReadinessConnecting => t('readiness_connecting'),
        _ => t('readiness_searching'),
      };
      final String? kind;
      if (isMobileFallbackActive) {
        kind = t('conn_mobile_fallback');
      } else if (hasWifi) {
        kind = t('conn_wifi');
      } else if (hasMobile) {
        kind = t('conn_mobile');
      } else {
        kind = null;
      }
      text = kind == null ? state : '$state \u00b7 $kind';
    }

    if (text == _lastNotificationText) return;
    _lastNotificationText = text;

    const channel = MethodChannel('chat.cleona/service');
    channel.invokeMethod('updateServiceNotification', {
      'title': 'Cleona Chat',
      'text': text,
    });
  }

  /// Save state on pause, re-bootstrap on resume (§27 Doze resilience).
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // S419 (0b.03): without a view the app's semantics handle is released, so
    // the next view gets a complete semantics tree (`_appSemanticsHandle`).
    if (state == AppLifecycleState.detached) {
      _releaseSemanticsWhileDetached();
    } else {
      _keepSemanticsOn();
    }
    final isResumed = state == AppLifecycleState.resumed;
    // Desktop (V4.2 §8.2): the daemon asks the post box when a window
    // APPEARS, not when a visible one gets the focus back. `inactive` is "at
    // least one view is visible, but none have input focus"; `hidden` is
    // "minimized or placed on a desktop that is no longer visible"
    // (`AppLifecycleState`, dart:ui). Said BEFORE the foreground state below,
    // because it travels with that request (`IpcClient.windowVisible`).
    _ipcClient?.windowVisible =
        isResumed || state == AppLifecycleState.inactive;
    // Propagate foreground state to every per-identity service so that
    // _shouldSuppressForegroundNotification can gate sound/vibrate/banner
    // for the conversation that ChatScreen has registered as active.
    //
    // ── WITHOUT THE NODE PART (S376, P5 finding 5) ─────────────────────
    //
    // This here is a loop PER IDENTITY, and the catch-up harvest is
    // a matter of the NODE: one responsibility set, one
    // have-list. Until S376 every pass triggered it — with three
    // identities three times network traffic for ONE return to the
    // foreground (working rule 5). The node part now runs exactly
    // once, below, on the EDGE of this state object.
    for (final service in _inProcessServices.values) {
      service.setAppResumed(isResumed, triggerNodeHarvest: false);
    }
    _service?.setAppResumed(isResumed, triggerNodeHarvest: false);
    // §18.2 cadence: 3 min only while the app is in front. `inactive` (the
    // notification shade, a system dialog) stays in front, so pulling the
    // shade does not cost a sync round on the return.
    _calendar?.appResumed(isResumed || state == AppLifecycleState.inactive);

    // ── THE EDGE, ONCE PER PROCESS ───────────────────────────────
    //
    // IT MUST LIE HERE, since the services no longer evaluate it:
    // the life-cycle observer reports `resumed` even when the
    // app was already in the foreground (dialogs, keyboard, permission requests).
    // Without the edge an edge would have become a tick — exactly
    // what working rule 5 excludes. The same calculation as before
    // in `CleonaService.setAppResumed`, only one level higher.
    final beforeFront = _appResumed;
    _appResumed = isResumed;
    // S407-IOS-BILD: iOS may have released the media reader's listening
    // socket while the app was suspended (Apple TN2277). One check on the
    // same edge, over the loopback only — no network, no clock.
    if (isResumed && !beforeFront) {
      unawaited(MediaVault.instance.ensureRunning());
      // S420 IB-1: every return to the front sets the iOS icon to the unread
      // sum — a number a wake-up's notification left behind is corrected
      // here. Android keeps its own path (the count changes set it).
      if (Platform.isIOS) _updateAndroidBadge();
    }
    final host = _host;
    if (isResumed && !beforeFront && host != null) {
      // S387: the mycelium counterpart of the V4.1 catch-up harvest — ONE
      // collection request per known holder, on the edge, no tick
      // (`NodePostBox.collect`).
      // The manifest slot at the same edge (M1+), behind the collection's
      // questions at each holder — it does not wait for a holder (§8.2).
      // S407-OLAPPW W-2: the edge also sends the day-key notices still due
      // (§8.2, §9.3) — `HostCodes.applicationOpened`.
      unawaited(host.applicationOpened());
      // §16.2.5 "Delivery state": the posts on the shared key that are not
      // placed yet are deposited again at this edge (§8.2, §9.3).
      sharedKeyResendEdge(host);
      unawaited(_updateManifestAsk(moment: 'app opened'));
    }

    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      for (final service in _inProcessServices.values) {
        service.saveState();
      }
      if (_service is CleonaService) {
        (_service as CleonaService).saveState();
      }
      // `_nodeHost.saveNetworkState()` (V3 routing table) has gone with the
      // CUT. The V4.1 counterpart — entry supply and age
      // of the peers — is saved by `startV41Node` itself via the debounced
      // `entryPersist` timer; there is nothing to catch up here.
      // S12.5: Schedule iOS background fetch when going to background.
      // The BGTaskScheduler will wake the app periodically (earliest 15 min)
      // to retrieve pending P2P messages.
      if (Platform.isIOS) {
        IosBackgroundFetch.scheduleBackgroundFetch();
      }
    } else if (isResumed) {
      // Android 14: user can dismiss FGS notification; re-push on resume.
      if (Platform.isAndroid) _lastNotificationText = '';
      // GONE WITH V3 (CUT, 31.08.): after Doze/background seed peers
      // were pinged anew here (`onNetworkChanged`) and the public
      // address was asked anew via ipify (`_queryPublicIp`, from the
      // deleted `main_v3_address.dart`).
      //
      // ── UNTIL S376 A REPORTED GAP STOOD HERE THAT DOES NOT EXIST ──
      //
      // Verbatim: "V4.1 binds its socket at start and announces the address
      // determined then. If a phone switches from WLAN to mobile during Doze,
      // the own entry record is silently wrong afterwards,
      // and today there is no path that issues it anew."
      //
      // The path has lain there since S360, and it lies there twice. Re-measured on
      // 08.09.2026 on THIS tree:
      //
      //   1. THIS method, at the head: `service.setAppResumed(isResumed)`
      //      runs over every service (`cleona_service.dart`,
      //      "if (isResumed && !vorher)") calls `v41OnForeground` and thus
      //      `V41Node.nachholErnte(grund: 'Vordergrund')` — that fetches what
      //      stayed lying on the responsible relays during the absence.
      //   2. The network change itself, via `_startConnectivityMonitor`
      //      further below: since S407-LB-P12 the one entry
      //      `networkChangeEdge` (`mycelium_seam.dart`) — `Host.networkChanged`
      //      (§11.8.2: evidence expires, interfaces re-read, calls anew),
      //      the router mapping (§7.3), every identity's application part.
      //
      // (Until S408-P23 a remaining gap of the V4.1 LAN call stood here —
      // its multicast membership was joined once at start only. The LAN
      // call, `lan_entry_wiring.dart`, fell with `lib/core/tagline/`.)
    }
  }


  /// Counter incremented by go_back to signal HomeScreen to reset to "Aktuell" tab.
  int _goBackCounter = 0;
  int get goBackCounter => _goBackCounter;

  /// The conversation of a tapped system notification, kept until the home
  /// screen stands (§22.8, D-125 (3)). Only [HomeScreen] runs it
  /// ([runPendingNotificationOpen]) — never over the mandatory update, the
  /// wipe notice, the keychain takeover, the keyring warning, the loading
  /// screen or the setup, none of which is the home screen.
  NotificationTap? _pendingNotificationOpen;
  NotificationTap? get pendingNotificationOpen => _pendingNotificationOpen;

  /// Remembers [tap]; a later tap replaces an earlier one not yet opened.
  void requestOpenFromNotification(NotificationTap tap) {
    _pendingNotificationOpen = tap;
    debugPrint('[notification] tap stashed for the home screen');
    notifyListeners();
  }

  /// Opens the remembered conversation, in the identity that posted it.
  /// Every identity's service has joined before the home screen exists
  /// (`_isInitialized` follows the service loop). A notification of an
  /// identity no longer on this device opens nothing — the app is open.
  Future<void> runPendingNotificationOpen() async {
    final tap = _pendingNotificationOpen;
    if (tap == null) return;
    _pendingNotificationOpen = null;
    if (tap.identity.isNotEmpty &&
        !IdentityManager()
            .loadIdentities()
            .any((i) => i.nodeIdHex == tap.identity)) {
      debugPrint('[notification] tap of an identity no longer present');
      return;
    }
    await openConversation(tap.conversationId,
        identityId: tap.identity.isEmpty ? null : tap.identity);
  }

  /// Counter incremented by test-only `gui_action('reset_nat_wizard_latch')`
  /// AND by user-initiated re-triggers (connection-icon tap) to signal
  /// HomeScreen to clear its `_natWizardShown` one-shot latch so the next
  /// NAT-Wizard trigger fires again.
  int _natWizardResetCounter = 0;
  int get natWizardResetCounter => _natWizardResetCounter;

  /// Called from the connection-status icon tap handler before the service's
  /// `requestNatWizard()` so the GUI-side latch gives way to the new trigger.
  void bumpNatWizardResetCounter() {
    _natWizardResetCounter++;
    notifyListeners();
  }

  /// §25.9 (D-164, S451 F-2): bumped when "later"/"never" is set from
  /// outside the home screen (`gui_action('nat_wizard_dialog_action')`) —
  /// HomeScreen then removes the offer notice, as a click on it would.
  int _natOfferCloseCounter = 0;
  int get natOfferCloseCounter => _natOfferCloseCounter;
  bool get isInitialized => _isInitialized;
  bool get hasProfile => _hasProfile;
  ThemeMode get themeMode => _themeMode;

  /// §19.6: latest verified update manifest reported by any in-process
  /// [CleonaService.onUpdateAvailable] fire (newest wins). Consumed by the
  /// hard-block [UpdateRequiredScreen] to offer the in-network update path
  /// in addition to the external `downloadUrl` — the synchronous startup
  /// cache-read in [main] cannot know [_availableUpdateInNetwork] because
  /// the DHT binary-availability check requires a running service.
  UpdateManifest? _availableUpdateManifest;
  bool _availableUpdateInNetwork = false;
  CleonaService? _availableUpdateSourceService;

  UpdateManifest? get availableUpdateManifest => _availableUpdateManifest;
  bool get availableUpdateInNetwork => _availableUpdateInNetwork;

  /// In-process (Android/iOS): collecting and installing separated (S387,
  /// owner decision 14.09.2026). In daemon mode the daemon holds its
  /// own offer; the GUI there only sends the click (`apply_update`).
  /// A moment according to M1+ (S388). Only the service with an update carrier asks
  /// (`updateAnbinden`); for the others the call is empty — no packet.
  Future<void> _updateManifestAsk({required String moment}) async {
    for (final s in List.of(_inProcessServices.values)) {
      await s.updateManifestAsk(moment: moment);
    }
    // E-9 (package 10 = A, S389): a collection run that ended without a result
    // was never repeated until the restart. The renewed attempt hangs on
    // THIS edge — no timer, no deadline (§1.2, working rule 5). Whether
    // collecting really happens is decided by `beiManifest`; no
    // second version of the rules stands here.
    _updateOffer.againTry();
  }

  late final UpdateOffer<CleonaService> _updateOffer =
      UpdateOffer<CleonaService>(
    assemble: (svc, manifest) => svc.startInNetworkUpdate(manifest),
    install: _installInProcess,
    isNew: (a, b) => UpdateChecker().isNewer(a, b),
    report: _updateOfferReport,
    fetchLocked: _updateFetchLocked,
    expect: (svc, manifest) => svc.updateTargetExpect(manifest),
    endedWithoutResult: (svc) =>
        svc.onUpdateStateChanged?.call(BinaryUpdateState.idle, 0.0),
  );

  /// What the offer has to say goes into the log file of the identity (S411):
  /// an aborted collection reported through `debugPrint` left no line on the
  /// phone (`mycelium/berichte/S411-RCA-FELDTEST-4-2-4.md`, finding 1).
  void _updateOfferReport(String msg) {
    if (_inProcessServices.isEmpty) {
      debugPrint('[update] $msg');
      return;
    }
    CLogger.get('update', profileDir: _inProcessServices.values.first.profileDir)
        .warn('[update] $msg');
  }

  /// Metered connection, last read — `null`: not yet read. Read at the
  /// edges of `connectivity_plus` in [_startConnectivityMonitor], no tick.
  bool? _connectionMetered;

  /// v4_2 §26.6.1/§24.4.2: only the data-saving mode suspends the fetch
  /// path, and only over a metered connection — mobile data alone does not
  /// (S406-UPD, finding U-1). The rule lives in [updateFetchLockedFor].
  bool _updateFetchLocked() => updateFetchLockedFor(
        mobile: Platform.isAndroid || Platform.isIOS,
        dataSaving: CoverSaver.instance.active,
        metered: _connectionMetered,
      );

  /// Reads the network kind and reports a change to the offer.
  ///
  /// Android: `ConnectivityManager.isActiveNetworkMetered` — the information
  /// of the system, it also covers a WLAN marked as metered.
  /// iOS: `connectivity_plus` only knows the kind; mobile without WLAN counts
  /// as metered (`NWPath.isExpensive` is not connected, report S388).
  static Future<bool> _meteredDetermine(List<ConnectivityResult> results) async {
    final onlyMobil = results.contains(ConnectivityResult.mobile) &&
        !results.contains(ConnectivityResult.wifi) &&
        !results.contains(ConnectivityResult.ethernet);
    var metered = onlyMobil;
    if (Platform.isAndroid) {
      try {
        metered = await const MethodChannel('chat.cleona/update')
                .invokeMethod<bool>('isActiveNetworkMetered') ??
            true;
      } catch (e) {
        debugPrint('[update] network kind not readable ($e) — mobile data counts as '
            'metered');
      }
    }
    return metered;
  }

  Future<void> _networkKindRead(List<ConnectivityResult> results) async {
    final metered = await _meteredDetermine(results);
    final before = _connectionMetered;
    _connectionMetered = metered;
    if (before != metered) {
      debugPrint('[update] connection ${metered ? 'metered' : 'unmetered'}');
      _updateOffer.networkKindChanged();
    }
  }

  BinaryUpdateState _updateState = BinaryUpdateState.idle;
  double _updateProgress = 0.0;
  bool _updateBannerDismissed = false;
  bool _updateApplyPending = false;
  bool _updateNeedsInstallPermission = false;

  BinaryUpdateState get updateState => _updateState;
  double get updateProgress => _updateProgress;
  /// The hint about a failed update has its own session dismissal: a failure
  /// can come back at every occasion, and a closed hint must not hide the
  /// banner of an update that finishes later.
  bool _updateFailedDismissed = false;
  bool get updateBannerDismissed => _updateState == BinaryUpdateState.failed
      ? _updateFailedDismissed
      : _updateBannerDismissed;
  bool get updateApplyPending => _updateApplyPending;
  bool get updateNeedsInstallPermission => _updateNeedsInstallPermission;

  void dismissUpdateBanner() {
    if (_updateState == BinaryUpdateState.failed) {
      _updateFailedDismissed = true;
    } else {
      _updateBannerDismissed = true;
    }
    notifyListeners();
  }

  void undismissUpdateBanner() {
    _updateBannerDismissed = false;
    _updateFailedDismissed = false;
    notifyListeners();
  }

  // ── §7.1 LD-2 / §7.5: pending pairing + rotation-approval catch-up, and
  // the §7.5 co-authorization warning banner ────────────────────────────
  //
  // Single source of truth for state that arrives via fire-and-forget daemon
  // events (`onDevicePairRequest` / `onRotationApprovalRequest` /
  // `onRotationCoAuthWarning`). Both transport wiring blocks below (IPC and
  // in-process) funnel into the private handlers here instead of setting the
  // callback fields directly in two places with drifting logic — so the
  // global live dialog (works regardless of which screen is open, same
  // pattern as [_showIncomingCallScreen]) and the persistent list in
  // Settings → Devices (read via `context.watch<CleonaAppState>()`) always
  // agree on what is still outstanding.

  List<Map<String, dynamic>> _pendingRotationApprovals = [];
  final List<CoAuthWarning> _coAuthWarnings = [];

  // WIRING ERROR, PRE-EXISTING (S360). `onContactIdentityRotated` and
  // `onRotationRejectionAlert` were fired by the service
  // (`cleona_service.dart` emergency rotation, `cleona_service_contact_request
  // .dart` 3x) and passed on by the IPC server (`ipc_server.dart:491`,
  // `:545`) — but never assigned in THIS file, neither on the IPC client
  // nor on the in-process service. Measured on 2026-09-01:
  //
  //     $ grep -n "onContactIdentityRotated\\|onRotationRejectionAlert" lib/main.dart
  //     (no match)
  //
  // Thus the "visible warning" required by §14.5 was ineffective
  // all along: the service called into a null callback, and the
  // visibility principle ("a rotation is never blocked, only shown") showed
  // nothing. NOT caused by the CUT — `onRotationCoAuthWarning` next to it was
  // always wired, these two never.
  final List<ContactRotationNotice> _contactRotationNotices = [];
  final List<RotationRejectionNotice> _rotationRejections = [];
  final List<ContactKeyForkNotice> _keyForks = [];
  List<ContactKeyForkNotice> get keyForks => List.unmodifiable(_keyForks);

  List<Map<String, dynamic>> get pendingRotationApprovals =>
      _pendingRotationApprovals;
  List<CoAuthWarning> get coAuthWarnings => List.unmodifiable(_coAuthWarnings);
  List<ContactRotationNotice> get contactRotationNotices =>
      List.unmodifiable(_contactRotationNotices);
  List<RotationRejectionNotice> get rotationRejections =>
      List.unmodifiable(_rotationRejections);

  bool _showingGlobalRotationDialog = false;

  /// Re-fetches both catch-up lists from the active service. No-op with no
  /// active service. Called at startup/reconnect/identity-switch (the actual
  /// catch-up — see [ICleonaService.getPendingPairRequests] /
  /// [ICleonaService.getPendingRotationApprovals]) AND after every live event
  /// and every user decision, so the daemon's now-authoritative state is
  /// always what these lists show — nothing here hand-mutates them.
  Future<void> refreshPendingSecurityRequests() async {
    final svc = _service;
    if (svc == null) return;
    // B-4b: the V3 pairing requests are gone; an enrolment request is part
    // of the state snapshot (`enrolmentView`) and shows in the Requests tab.
    _pendingRotationApprovals = await svc.getPendingRotationApprovals();
    notifyListeners();
  }

  /// §14.8: a request its device withdrew is no longer shown. A withdrawal
  /// arrives as a state change of the daemon, not as an event of its own;
  /// while a request is listed, every state change re-reads the list (one
  /// local IPC request, nothing on the network) — the list in Settings →
  /// Devices and an open approval dialog then drop it. Without a listed
  /// request nothing is asked.
  void _pendingRotationApprovalsRecheck() {
    if (_pendingRotationApprovals.isEmpty) return;
    unawaited(refreshPendingSecurityRequests());
  }

  /// Whether the request [rotationHashHex] is still listed (§14.8).
  bool rotationApprovalStillPending(String rotationHashHex) =>
      _pendingRotationApprovals
          .any((e) => e['rotationHashHex'] == rotationHashHex);

  /// §7.5: dismiss a co-auth warning banner. Purely a UI acknowledgement —
  /// there is nothing to answer (unlike the pairing/rotation prompts), so
  /// this never touches the service.
  void dismissCoAuthWarning(String contactNodeIdHex) {
    _coAuthWarnings.removeWhere((w) => w.contactNodeIdHex == contactNodeIdHex);
    notifyListeners();
  }

  /// [kind] distinguishes key rotation from device-set change (§7.5,
  /// proto field `approval_kind`). It is passed through up to here so that the
  /// dialog can name what it is about — otherwise one would obtain consent under a
  /// false description. The labelling in the dialog is still pending
  /// (needs its own i18n keys in all 34 locales); until then the value is
  /// available here and is logged.
  Future<void> _handleRotationApprovalRequest(
      String rotationHashHex, String requestingDeviceIdHex,
      RotationApprovalKind kind, List<String> newDeviceNodeIds) async {
    await refreshPendingSecurityRequests();
    final svc = _service;
    if (svc == null || _showingGlobalRotationDialog) return;
    final entry = _pendingRotationApprovals
        .firstWhereOrNull((e) => e['rotationHashHex'] == rotationHashHex);
    if (entry == null) return; // already answered/expired before we refreshed
    // S422: a request waits for the user's decision without a clock — a
    // daemon of this version sends no `expiresAtMs`.
    final expiresAtMs = entry['expiresAtMs'] as int?;
    // Until the dialog labels the occasion, it at least stays traceable in the log
    // — a device-set change must not pass unnoticed as a
    // key rotation (§7.5).
    debugPrint('§7.5 approval request: kind=${kind.wireName} '
        'devices=${newDeviceNodeIds.length} hash=${rotationHashHex.substring(0, 8)}');
    _showGlobalDialog((ctx) {
      _showingGlobalRotationDialog = true;
      return showRotationApprovalDialog(
        context: ctx,
        service: svc,
        rotationHashHex: rotationHashHex,
        requestingDeviceIdHex: requestingDeviceIdHex,
        expiresAtMs: expiresAtMs,
        pendingChanged: this,
        stillPending: () => rotationApprovalStillPending(rotationHashHex),
      ).whenComplete(() {
        _showingGlobalRotationDialog = false;
        unawaited(refreshPendingSecurityRequests());
      });
    });
  }

  void _handleRotationCoAuthWarning(String contactNodeIdHex,
      String displayName, int tokensPresent, int tokensRequired) {
    // A repeat broadcast for the same contact replaces rather than stacks —
    // the banner shows the latest token count, not a growing pile of alerts
    // for one ongoing incident.
    _coAuthWarnings.removeWhere((w) => w.contactNodeIdHex == contactNodeIdHex);
    _coAuthWarnings.add(CoAuthWarning(
      contactNodeIdHex: contactNodeIdHex,
      displayName: displayName,
      tokensPresent: tokensPresent,
      tokensRequired: tokensRequired,
    ));
    notifyListeners();
  }

  /// §14.5 visibility principle: an accepted identity rotation of a contact.
  /// Replaces rather than stacks per contact, same reason as
  /// [_handleRotationCoAuthWarning] — one incident, one line.
  ///
  /// `wasVerified` is sticky across repeats: a contact who was `verified`
  /// before the FIRST rotation is still the loud case if a second rotation
  /// arrives before the user acknowledged the first, even though by then the
  /// level has already been reset to `unverified` and the second event
  /// reports `wasVerified == false`. Dropping the flag on the repeat would
  /// silently downgrade the very warning the repeat makes more urgent.
  void _handleContactIdentityRotated(
      String contactNodeIdHex, String displayName, bool wasVerified) {
    final before = _contactRotationNotices
        .where((n) => n.contactNodeIdHex == contactNodeIdHex)
        .any((n) => n.wasVerified);
    _contactRotationNotices
        .removeWhere((n) => n.contactNodeIdHex == contactNodeIdHex);
    _contactRotationNotices.add(ContactRotationNotice(
      contactNodeIdHex: contactNodeIdHex,
      displayName: displayName,
      wasVerified: wasVerified || before,
    ));
    notifyListeners();
  }

  /// §7.5: a linked device of a contact actively rejected a rotation.
  void _handleRotationRejectionAlert(
      String contactNodeIdHex, String displayName) {
    _rotationRejections
        .removeWhere((n) => n.contactNodeIdHex == contactNodeIdHex);
    _rotationRejections.add(RotationRejectionNotice(
      contactNodeIdHex: contactNodeIdHex,
      displayName: displayName,
    ));
    notifyListeners();
  }

  /// §4.5.4 (S398, E-A9): a fork of a contact's rotation chain. One line per
  /// contact, like the other rotation notices.
  void _handleContactKeyFork(String contactNodeIdHex, String displayName) {
    _keyForks.removeWhere((n) => n.contactNodeIdHex == contactNodeIdHex);
    _keyForks.add(ContactKeyForkNotice(
        contactNodeIdHex: contactNodeIdHex, displayName: displayName));
    notifyListeners();
  }

  /// UI acknowledgement only — see [dismissContactRotationNotice].
  void dismissKeyFork(String contactNodeIdHex) {
    _keyForks.removeWhere((n) => n.contactNodeIdHex == contactNodeIdHex);
    notifyListeners();
  }

  /// UI acknowledgement only — nothing to answer, same as
  /// [dismissCoAuthWarning].
  void dismissContactRotationNotice(String contactNodeIdHex) {
    _contactRotationNotices
        .removeWhere((n) => n.contactNodeIdHex == contactNodeIdHex);
    notifyListeners();
  }

  /// UI acknowledgement only — see [dismissContactRotationNotice].
  void dismissRotationRejection(String contactNodeIdHex) {
    _rotationRejections
        .removeWhere((n) => n.contactNodeIdHex == contactNodeIdHex);
    notifyListeners();
  }

  /// Shows a dialog against `navigatorKey`'s current context regardless of
  /// which screen is on top. Buffers like [_showIncomingCallScreen] for the
  /// case where the event races the very first frame (Navigator not attached
  /// yet).
  void _showGlobalDialog(Future<void> Function(BuildContext) show) {
    final ctx = navigatorKey.currentContext;
    if (ctx == null) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _showGlobalDialog(show));
      return;
    }
    show(ctx);
  }

  Future<void> retryInstallPermission() async {
    final hasPermission = await ApkInstaller.requestInstallPermission();
    if (hasPermission) {
      _updateNeedsInstallPermission = false;
      notifyListeners();
      await applyUpdate();
    } else {
      notifyListeners();
    }
  }

  void cancelUpdate() {
    _updateNeedsInstallPermission = false;
    _updateState = BinaryUpdateState.idle;
    _updateBannerDismissed = true;
    notifyListeners();
  }

  /// Starts the in-network binary update. In IPC mode (Linux/Windows desktop)
  /// sends the command to the daemon; in-process (Android/iOS) calls the
  /// service directly.
  Future<void> startInNetworkUpdate() async {
    final ipc = _ipcClient;
    debugPrint('[update] startInNetworkUpdate: ipc=${ipc != null}, '
        'manifest=${_availableUpdateManifest?.version}, '
        'state=$_updateState');
    if (ipc != null) {
      final ok = await ipc.startInNetworkUpdate();
      debugPrint('[update] IPC startInNetworkUpdate returned: $ok');
      return;
    }
    final manifest = _availableUpdateManifest;
    final source = _availableUpdateSourceService;
    if (manifest == null || source == null) {
      debugPrint('[update] in-process fallback: manifest=${manifest != null}, source=${source != null} — no-op');
      return;
    }
    await source.startInNetworkUpdate(manifest);
  }

  /// The click on "Installieren" — in the banner or in the UpdateRequiredScreen.
  /// The ONLY path to installation (S387, [UpdateOffer]).
  Future<void> applyUpdate() async {
    // IPC/daemon mode: tell daemon to apply the update and restart
    final ipc = _ipcClient;
    if (ipc != null) {
      _updateApplyPending = true;
      notifyListeners();
      await ipc.applyUpdate();
      return;
    }
    await _updateOffer.consent();
  }

  /// In-process: installs the checked, ready update. Called
  /// exclusively from [UpdateOffer.consent], i.e. after the click.
  /// Names what happened ([UpdateInstall]); only a carried-out installation
  /// counts as done. On Android the system installer returns, and an abort
  /// there leaves the banner standing — hence [UpdateInstall.handedToSystem]
  /// there (not done), a second click remains possible.
  Future<UpdateInstall> _installInProcess(CleonaService source) async {
    if (Platform.isAndroid) {
      // ── BACK IN OPERATION (2026-09-01, gap G-7) ───────────────────
      //
      // From the cut on 31.08. up to here this branch was a visible
      // failure: it lacked `source.updateBinaryStore`, the access to the
      // path of the finished assembled APK. The getter has been recreated in
      // `cleona_service_update.dart` — field and class
      // had survived the cut anyway, only the access was missing.
      //
      // The body below is VERBATIM the state before the cut (`git show
      // 62151c46 -- lib/main.dart`), not newly invented. §26.6.1 step 6
      // lists it as a critical user path that must not be
      // changed; `test/smoke/smoke_update_mandatory_flow.dart` now measures
      // each of its four stages individually, so that a second cut does not
      // silently take it along again.
      final mgr = source.binaryUpdateManager;
      final store = source.updateBinaryStore;
      if (mgr == null || store == null) return UpdateInstall.notReady;
      _updateNeedsInstallPermission = false;
      // The state stays `ready` — the update IS ready. Earlier
      // `verifying` stood here, and the banner (only visible on `ready`)
      // would disappear during the handover; an abort in the
      // system installer would allow no second click.
      _updateApplyPending = true;
      notifyListeners();
      try {
        final completePath = store.completePath(
            Platform.operatingSystem, mgr.targetVersion ?? '');
        if (!File(completePath).existsSync()) return UpdateInstall.fileMissing;
        var hasPermission = await ApkInstaller.canInstallPackages();
        if (!hasPermission) {
          hasPermission = await ApkInstaller.requestInstallPermission();
        }
        if (!hasPermission) {
          _updateNeedsInstallPermission = true;
          return UpdateInstall.noPermission;
        }
        await ApkInstaller.installApk(completePath);
        return UpdateInstall.handedToSystem;
      } finally {
        _updateApplyPending = false;
        notifyListeners();
      }
    } else {
      final mgr = source.binaryUpdateManager;
      if (mgr == null) return UpdateInstall.notReady;
      _updateApplyPending = true;
      notifyListeners();
      final path = await mgr.getVerifiedBinaryPath(
          Platform.operatingSystem, mgr.targetVersion ?? '');
      final ok = path != null &&
          await mgr.applyDesktopUpdate(Platform.resolvedExecutable);
      if (ok) {
        // The process ends here, so `consent` never writes the line.
        _updateOffer.noteInstall(UpdateInstall.carriedOut);
        await CLogger.flushAll();
        exit(0);
      }
      _updateApplyPending = false;
      notifyListeners();
      return path == null ? UpdateInstall.notReady : UpdateInstall.failed;
    }
  }

  /// The active skin based on the current identity's skinId.
  Skin get activeSkin {
    final activeId = IdentityManager().getActiveIdentity();
    return Skins.byId(activeId?.skinId);
  }

  void setThemeMode(ThemeMode mode) {
    _themeMode = mode;
    notifyListeners();
    _guiChoose(kGuiFieldTheme, mode.index);
  }

  /// Boot: check profile SYNCHRONOUSLY, then connect async.
  void _boot() {
    _instance = this;
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isLinux || Platform.isMacOS || Platform.isWindows) {
      _showTriggerTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
        _checkShowTrigger();
      });
    }

    // D-95: BEFORE the list of identities — it opens only under a key
    // derived from the seed, and an unreadable seed must lead to the
    // takeover, not to an error or to the setup.
    if (_keychainTakeoverDue()) {
      _keychainTakeoverPending = true;
      return;
    }
    // S413 (finding D): without a takeover the list of identities would
    // throw on the unreadable seed; the only way back is the restore.
    if (seedRestoreOnlyDue()) {
      _seedRestoreOnly = true;
      return;
    }
    _bootProfile();
  }

  /// The part of [_boot] that reads the profile.
  void _bootProfile() {
    final mgr = IdentityManager();
    final hasIdentities = mgr.loadIdentities().isNotEmpty;
    // Directories earlier deletions had to leave behind (§14.7 row 17), also
    // with no identity left. On the desktop the daemon does it at its start.
    if (Platform.isAndroid || Platform.isIOS) mgr.removeDirectoriesLeft();
    if (hasIdentities) {
      _hasProfile = true;
      initialize();
    }
  }

  void _checkShowTrigger() {
    final triggerFile = File('${AppPaths.dataDir}/gui.show');
    if (triggerFile.existsSync()) {
      triggerFile.deleteSync();
      WindowShow.show();
    }
  }

  // ── Daemon lifecycle ──────────────────────────────────────────────

  String get _baseDir => AppPaths.dataDir;

  /// Check if a process with the given PID is alive.
  bool _isProcessAlive(int p) {
    try {
      if (Platform.isWindows) return _isWindowsProcessAlive(p);
      return Process.runSync('kill', ['-0', '$p']).exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  bool _isDaemonServiceRunning() {
    final pidFile = File('$_baseDir/cleona.pid');
    if (!pidFile.existsSync()) return false;
    try {
      final p = int.parse(pidFile.readAsStringSync().trim());
      if (_isProcessAlive(p)) {
        // Windows: check port file (TCP loopback), Linux: check socket file
        if (Platform.isWindows) {
          return File('$_baseDir/cleona.port').existsSync();
        }
        return File('$_baseDir/cleona.sock').existsSync();
      }
    } catch (_) {}
    try { pidFile.deleteSync(); } catch (_) {}
    return false;
  }

  bool _isDaemonProcessAlive() {
    final lockFile = File('$_baseDir/cleona.lock');
    if (!lockFile.existsSync()) return false;
    try {
      final p = int.parse(lockFile.readAsStringSync().trim());
      return _isProcessAlive(p);
    } catch (_) {
      // Do NOT delete the lock file here — the daemon holds an flock on
      // the inode. Deleting it would break the single-instance guarantee.
      // A temporarily unreadable lock file is not evidence that no daemon
      // is running. On Windows the live daemon holds cleona.lock with a
      // MANDATORY exclusive lock (LockFileEx) that also blocks READS, so
      // readAsStringSync throws for the ENTIRE daemon lifetime (on Linux
      // flock is advisory → the read succeeds). Returning false here made
      // the GUI think no daemon exists → it spawned a SECOND daemon that
      // then died on the machine-global lock, leaving no cleona.port and
      // the GUI stuck on "Verbinde mit Dienst". Fall back to the readable
      // cleona.pid (same source _isDaemonServiceRunning uses); if that is
      // unreadable too, an existing-but-locked lock file is itself proof a
      // daemon owns it → report alive so the GUI SIGNALS it (cleona.start)
      // instead of spawning a duplicate.
      try {
        final pidFile = File('$_baseDir/cleona.pid');
        if (pidFile.existsSync()) {
          return _isProcessAlive(int.parse(pidFile.readAsStringSync().trim()));
        }
      } catch (_) {}
      return true;
    }
  }

  /// Restarts this GUI from disk and ends the process. [versionRestart]
  /// (S407-E7): the restart is for a version difference with the daemon —
  /// the new process carries `CLEONA_GUI_VERSION_RESTART=1`, and on Windows
  /// and macOS it is started here (after an update `update-apply.bat` starts
  /// both on Windows, so the plain update path needs no helper there).
  void _spawnGuiRestartHelper({bool versionRestart = false}) {
    () async {
      try {
        final env = versionRestart
            ? const {'CLEONA_GUI_VERSION_RESTART': '1'}
            : const <String, String>{};
        if (Platform.isLinux) {
          final cmdlineBytes = File('/proc/self/cmdline').readAsBytesSync();
          final cmdParts = String.fromCharCodes(cmdlineBytes)
              .split('\x00')
              .where((s) => s.isNotEmpty)
              .toList();
          // From the higher bundle: the per-user copy of a package
          // installation (§22.6), or the AppImage file if the mount ends with
          // this process.
          final restart = UserCopy.windowRestart(cmdParts, AppPaths.bundleDir,
              appImage: Platform.environment['APPIMAGE']);
          final quotedCmd = restart.command.map((p) => "'${p.replaceAll("'", r"'\''")}'").join(' ');
          await Process.start('/bin/bash', ['-c', 'sleep 3 && exec $quotedCmd'],
              environment: {...env, ...restart.environment},
              mode: ProcessStartMode.detached);
        } else if (versionRestart && (Platform.isWindows || Platform.isMacOS)) {
          await Process.start(Platform.resolvedExecutable, const [],
              environment: env, mode: ProcessStartMode.detached);
        }
      } catch (e) {
        _guiUpdateLog('Failed to spawn restart helper: $e');
      }
      _guiUpdateLog('exit(0)');
      // A deliberate restart is no crash of the window (§26.5.4, R-2).
      BinaryUpdateManager.markGuiStopped(null);
      exit(0);
    }();
  }

  void _guiUpdateLog(String msg) {
    final line = '${DateTime.now().toIso8601String()} [gui-update] '
        '${LogRedaction.apply(msg)}';
    debugPrint(line);
    try {
      File('${AppPaths.dataDir}/gui-update.log').writeAsStringSync('$line\n', mode: FileMode.append);
    } catch (_) {}
  }

  /// Where the daemon's stderr goes (Linux S395, Windows S397; stdout is
  /// discarded, it only repeats the log — S395-2). Cut to its last half
  /// before each start once it passes 1 MB, so it cannot grow without bound.
  String _prepareDaemonStdioLog() {
    final r = prepareDaemonStdioLog(_baseDir);
    if (r.error != null) {
      debugPrint('[main] Daemon stdio log not prepared: ${r.error}');
    }
    return r.path;
  }

  /// The last [lines] lines of the daemon's stderr, or a line
  /// saying why there are none.
  String _daemonStdioTail({int lines = 40}) {
    try {
      final f = File('$_baseDir/logs/daemon-stdio.log');
      if (!f.existsSync()) return '(no daemon-stdio.log)';
      final all = f.readAsLinesSync();
      final from = all.length > lines ? all.length - lines : 0;
      return all.sublist(from).join('\n');
    } catch (e) {
      return '(daemon-stdio.log not readable: $e)';
    }
  }

  /// Reports a vanished daemon, then ends the GUI. Waits briefly for the exit
  /// status: the IPC socket and the process end at nearly the same moment,
  /// and without the wait the report would regularly miss it.
  Future<void> _logDaemonCrashAndExit() async {
    int? exitCode;
    try {
      exitCode = await _daemonExit?.timeout(const Duration(seconds: 2));
    } catch (_) {}
    _logDaemonCrash(exitCode: exitCode);
    // The window ends on purpose here; its own crash it is not (§26.5.4,
    // R-2). The daemon's crash is judged at the daemon's next start.
    BinaryUpdateManager.markGuiStopped(null);
    exit(0);
  }

  void _logDaemonCrash({int? exitCode}) {
    try {
      final ts = DateTime.now().toIso8601String();
      final buf = StringBuffer()
        ..writeln('=== Daemon crash detected at $ts ===');
      final String exitLine;
      if (_daemonExit == null && Platform.isWindows) {
        // S430 WT-3: under Windows the window starts the daemon detached via
        // cmd.exe and never holds its exit status — the old line "daemon not
        // started by this GUI" was wrong for every daemon this window started
        // (field report 18.11.2026, PID 6692 started with --port 23384).
        exitLine = 'Exit status: not measured on Windows '
            '(the daemon runs detached via cmd.exe)';
      } else if (_daemonExit == null) {
        exitLine = 'Exit status: unknown (daemon not started by this GUI)';
      } else if (exitCode == null) {
        exitLine = 'Exit status: not yet available after 2 s';
      } else if (exitCode < 0) {
        exitLine = 'Exit status: killed by signal ${-exitCode}';
      } else {
        exitLine = 'Exit status: $exitCode';
      }
      buf.writeln(exitLine);

      // S417 W-1: this window notices an orderly stop of the daemon the
      // same way as a crash (measured: a test node 08.11.2026 17:29:25 "SIGTERM
      // received" -> 17:29:28 "Daemon crash detected", "Exit status: 0").
      // Only an end that was not orderly is offered as a crash report.
      final pidLeft = File('$_baseDir/cleona.pid').existsSync();
      final endedInOrder = DaemonExitRecord.endedInOrder(
          pidFileLeft: pidLeft, exitCode: exitCode);
      buf.writeln('Ended in order: ${endedInOrder ? 'yes' : 'no'} '
          '(cleona.pid ${pidLeft ? 'present' : 'gone'})');

      // Read PID from lock/pid file
      int? daemonPid;
      for (final name in ['cleona.lock', 'cleona.pid']) {
        try {
          final content = File('$_baseDir/$name').readAsStringSync().trim();
          daemonPid = int.tryParse(content);
          if (daemonPid != null) break;
        } catch (_) {}
      }
      buf.writeln('Daemon PID: ${daemonPid ?? "unknown"}');

      // Check dmesg for OOM/segfault for this PID (Linux only)
      if (Platform.isLinux) {
        try {
          final r = Process.runSync('dmesg', ['--time-format', 'iso'],
              stdoutEncoding: const SystemEncoding());
          if (r.exitCode == 0) {
            final lines = (r.stdout as String).split('\n');
            final relevant = lines.where((l) =>
                l.contains('oom-kill') ||
                l.contains('Out of memory') ||
                l.contains('segfault') ||
                l.contains('killed process') ||
                (daemonPid != null && l.contains('$daemonPid')));
            if (relevant.isNotEmpty) {
              buf.writeln('dmesg matches:');
              for (final l in relevant) {
                buf.writeln('  $l');
              }
            } else {
              buf.writeln('dmesg: no OOM/segfault/kill signals found');
            }
          } else {
            // S395: an ordinary user usually may not read the kernel ring
            // buffer (`kernel.dmesg_restrict`). Until now that case wrote
            // nothing, which read like "nothing was checked".
            buf.writeln('dmesg: not readable (exit ${r.exitCode})');
          }
        } catch (e) {
          buf.writeln('dmesg: $e');
        }
      }
      // S430 WT-3: under Windows the system keeps what killed the daemon in
      // the application event log (EventID 1000, "Application Error": faulting
      // module, offset, exception code) — also for a daemon started by the
      // autostart entry, whose stderr goes nowhere. Read only, no rights
      // needed for the application log; stays local in crash-daemon.log.
      if (Platform.isWindows) {
        try {
          final r = Process.runSync('wevtutil', [
            'qe', 'Application', '/c:5', '/rd:true', '/f:text',
            "/q:*[System[Provider[@Name='Application Error'] and (EventID=1000)]]",
          ]);
          final text = '${r.stdout}';
          buf.writeln(text.contains('cleona-daemon.exe')
              ? 'Windows application errors (newest 5 of EventID 1000):\n$text'
              : 'Windows application errors: none for cleona-daemon.exe '
                  'among the newest 5 (exit ${r.exitCode})');
        } catch (e) {
          buf.writeln('Windows application errors: wevtutil failed: $e');
        }
      }
      // S416 W-1: on every platform. Under Windows the GUI never holds the
      // exit status (the daemon starts detached), so the daemon's stderr —
      // where the Dart runtime writes the reason of a fatal abort
      // (0xc0000409) — is the only evidence the crash report can carry.
      final stdioTail = _daemonStdioTail();
      buf.writeln('Last lines of $_baseDir/logs/daemon-stdio.log:');
      buf.writeln(stdioTail);

      // S417 W-1 (§16.7): the crash report waits for the next start of the
      // window with a running daemon; nothing leaves the device before the
      // user agrees in the opt-in popup.
      if (!endedInOrder) {
        try {
          DaemonExitRecord(
            detectedAtMs: DateTime.now().millisecondsSinceEpoch,
            exitStatus: exitLine,
            stdioTail: stdioTail,
            daemonVersion: _ipcClient?.daemonAppVersion ?? '',
            peerCount: _ipcClient?.independentSyncPartners ?? 0,
          ).save(_baseDir);
        } catch (e) {
          debugPrint('[main] Daemon crash report not kept: $e');
        }
      }

      final crashLog = File('$_baseDir/crash-daemon.log');
      // Architecture §23.10: crash logs go into the profile directory and are
      // readable by the owner only — never into the shared temp directory.
      Directory(_baseDir).createSync(recursive: true);
      crashLog.writeAsStringSync('${LogRedaction.apply(buf.toString())}\n',
          mode: FileMode.append, flush: true);
      if (Platform.isLinux || Platform.isMacOS) {
        try {
          Process.runSync('chmod', ['600', crashLog.path]);
        } catch (_) {/* best-effort owner-only permission */}
      }
      debugPrint('[main] Crash info written to ${crashLog.path}');
    } catch (e) {
      debugPrint('[main] Failed to log daemon crash: $e');
    }
  }

  Future<bool> _signalDaemonToStart() async {
    File('$_baseDir/cleona.start').writeAsStringSync('start');
    return _waitForSocketConnectable(maxWaitMs: 15000);
  }

  Future<bool> _ensureDaemonRunning() async {
    // iOS: always in-process, never a daemon. Skip all Process.runSync
    // calls (kill, tasklist) which throw UnsupportedError in the iOS sandbox.
    if (Platform.isIOS) return false;

    // Tray contract: daemon MUST have DISPLAY so tray icon is visible.
    // If a daemon is alive but has no DISPLAY → replace it so the tray works.
    if (_isDaemonProcessAlive()) {
      if (_isDaemonServiceRunning() && _daemonHasDisplay()) {
        return true;
      }
      if (_isDaemonServiceRunning() && !_daemonHasDisplay()) {
        _killExistingDaemon();
        // Fall through to spawn a new daemon with GUI's DISPLAY
      } else if (_daemonHasDisplay()) {
        return _signalDaemonToStart();
      } else {
        _killExistingDaemon();
      }
    }

    // No daemon process (or just killed) — clean up stale IPC artifacts
    // from a crashed/killed daemon before spawning. The daemon's own guards
    // handle this too, but cleaning here avoids races where the GUI's
    // _waitForSocketConnectable sees the stale socket and tries to connect
    // before the daemon replaces it.
    try { File('$_baseDir/cleona.sock').deleteSync(); } catch (_) {}
    try { File('$_baseDir/cleona.port').deleteSync(); } catch (_) {}
    try { File('$_baseDir/cleona.pid').deleteSync(); } catch (_) {}

    final daemonBinary = _findDaemonBinary();
    if (daemonBinary == null) return false;

    // THE PORT OF THE DEVICE (S374, §11). Here stood "Use first identity's
    // port if available" — and exactly that passed the list position through
    // to the command line of the daemon that this GUI starts.
    final mgr = IdentityManager();
    final identities = mgr.loadIdentities();
    final port = identities.isEmpty ? 4443 : mgr.deviceDataPort;

    final args = [
      '--base-dir', _baseDir,
      '--port', '$port',
    ];

    if (Platform.isLinux) {
      // Use setsid to create a new session — the daemon becomes session leader
      // and is fully detached. This avoids the zombie intermediate process that
      // Dart's ProcessStartMode.detached creates via double-fork.
      //
      // S395 (S394-5): stdout, stderr and the exit status of the daemon were
      // thrown away here (`drain`, `exitCode.then((_) {})`). stderr is where
      // the Dart VM writes its crash report on a segmentation fault — the
      // S394-4 tray crash left nothing but "Daemon crash detected, PID". The
      // shell behind `setsid` now redirects the daemon's stderr into a file
      // (stdout only repeats the log, S395-2) — see [linuxDaemonLaunchArgs].
      // No core dumps: an image of the daemon's memory would carry its keys
      // (§4).
      final stdioLog = _prepareDaemonStdioLog();
      final proc = await Process.start(
          'setsid', linuxDaemonLaunchArgs(stdioLog, daemonBinary, args));
      // Reaps the child (no zombie) and keeps its status for the crash report.
      _daemonExit = proc.exitCode;
    } else if (Platform.isWindows) {
      // S397 (S394-9): the Windows daemon died with 0xc0000409 (fail-fast of
      // the Dart VM, event log 25.09. 16:07:18) and left no reason — its
      // stderr went nowhere. Same remedy as on Linux: stderr into
      // daemon-stdio.log. A launcher file instead of an inline `cmd /c`
      // line: Dart quotes arguments with backslash escapes, which cmd.exe
      // does not understand. stdout goes to NUL — it only repeats the log.
      // No console window (S407): `cmd.exe` starts detached, without a
      // console, and the daemon is built as a GUI-subsystem program
      // (windows/scripts/set-gui-subsystem.ps1), so Windows gives it none
      // either; the redirection above still reaches it.
      // S418 (W-1-D): the launcher is shared with the daemon's own restart
      // through it (`daemon_stdio.dart`) and marks the start as redirected.
      await startWindowsDaemonWithStdioLog(_baseDir, daemonBinary, args);
    } else {
      await Process.start(daemonBinary, args, mode: ProcessStartMode.detached);
    }
    return _waitForSocketConnectable(maxWaitMs: 15000);
  }

  /// Can the running daemon show an icon in the notification area of this user?
  /// (Linux: DISPLAY/WAYLAND_DISPLAY. Windows: session comparison.)
  ///
  /// ── WINDOWS WAS UNCONDITIONALLY `true` HERE (finding 4, S370) ──────────
  ///
  /// "no SSH daemon story there" was not true. Measured on 06.09.2026 on
  /// the Windows build VM: the daemon ran in session 0, the shell in
  /// session 3 — no notification area, no icon. Because this function returned `true`,
  /// the GUI never replaced it; and because `NativeTrayWindows.init`
  /// discarded the return value of `Shell_NotifyIcon`, the daemon reported
  /// "Tray icon: OK" on top. The tray contract was checked on Windows at no
  /// place.
  ///
  /// WHAT THE GUI DOES WITH THE NEW VALUE (`_ensureDaemonRunning`, above):
  ///   * daemon alive, service running, icon possible  -> `return true`,
  ///     unchanged normal case, nothing is touched.
  ///   * daemon alive, service running, icon NOT possible (session 0)
  ///     -> `_killExistingDaemon()` and a new daemon in the session
  ///     of THIS GUI. Exactly the repair that the Linux branch has always
  ///     done for the DISPLAY-less daemon.
  ///   * session not measurable -> [windowsDaemonCanShowTray] returns
  ///     `true`, i.e. exactly the behaviour from before S370. A
  ///     failed measurement never kills a daemon.
  ///
  /// macOS stays unconditionally `true`: there is no daemon tray there
  /// (`native_tray.dart` returns immediately for macOS), and no procfs
  /// for the environment check.
  bool _daemonHasDisplay() {
    if (Platform.isMacOS) return true;
    if (Platform.isWindows) return _windowsDaemonHasTray();
    final lockFile = File('$_baseDir/cleona.lock');
    if (!lockFile.existsSync()) return false;
    try {
      final p = int.parse(lockFile.readAsStringSync().trim());
      final env = File('/proc/$p/environ').readAsStringSync();
      return env.contains('DISPLAY=') || env.contains('WAYLAND_DISPLAY=');
    } catch (_) {
      return false;
    }
  }

  /// Windows: does the daemon sit in the same session as this GUI?
  ///
  /// What is read is `cleona.pid`, NOT `cleona.lock` — the running daemon
  /// holds the lock file under Windows exclusively with `LockFileEx`, so that
  /// every read access to it throws for its whole runtime (the same
  /// reason for which `ipc_client.dart:_isDaemonProcessAlive` falls back to
  /// `cleona.pid`).
  bool _windowsDaemonHasTray() {
    int? daemonPid;
    try {
      daemonPid =
          int.tryParse(File('$_baseDir/cleona.pid').readAsStringSync().trim());
    } catch (_) {
      daemonPid = null;
    }
    // No PID = no measurement = when in doubt, do not kill.
    if (daemonPid == null || daemonPid <= 0) return true;
    return windowsDaemonCanShowTray(
      daemonSession: windowsSessionIdOf(daemonPid),
      guiSession: windowsSessionIdOf(pid),
    );
  }

  /// Kill existing daemon and wait for it to exit.
  /// IMPORTANT: Do NOT delete cleona.lock — the flock is inode-based.
  /// Deleting the file creates a new inode, breaking the single-instance
  /// guarantee: the old daemon still holds the lock on the deleted inode
  /// while a new daemon locks the newly-created file. This race condition
  /// allowed multiple daemon instances (observed 2026-05-16).
  void _killExistingDaemon() {
    final lockFile = File('$_baseDir/cleona.lock');
    try {
      final p = int.parse(lockFile.readAsStringSync().trim());
      if (Platform.isWindows) {
        Process.runSync('taskkill', ['/PID', '$p', '/F']);
      } else {
        Process.runSync('kill', ['-TERM', '$p']);
        // Wait up to 3s for graceful shutdown before SIGKILL
        for (var i = 0; i < 6; i++) {
          sleep(const Duration(milliseconds: 500));
          if (Process.runSync('kill', ['-0', '$p']).exitCode != 0) break;
        }
        if (Process.runSync('kill', ['-0', '$p']).exitCode == 0) {
          Process.runSync('kill', ['-9', '$p']);
          sleep(const Duration(milliseconds: 200));
        }
      }
    } catch (_) {}
    // Clean up IPC artifacts (socket/port/pid) but NOT the lock file.
    // The lock file is released by the kernel when the daemon's fd closes
    // (process exit), making it safe for the next daemon to acquire.
    try { File('$_baseDir/cleona.sock').deleteSync(); } catch (_) {}
    try { File('$_baseDir/cleona.port').deleteSync(); } catch (_) {}
    try { File('$_baseDir/cleona.pid').deleteSync(); } catch (_) {}
  }

  /// Finds the daemon binary in the bundle.
  ///
  /// `<bundleDir>/bin/` COMES FIRST (S367). `dart build cli` embeds the
  /// path of the store library as `../lib/…` relative to the binary;
  /// that is why the daemon lies there and no longer in the
  /// bundle root. If the GUI nonetheless starts a root copy,
  /// that fails when opening the store — and that with EXIT 0, i.e. for
  /// the GUI indistinguishable from "running, just opens no socket".
  /// The root stays in the list as fallback, so that an
  /// old-layout bundle and the test trees keep starting.
  String? _findDaemonBinary() {
    final sep = Platform.pathSeparator;
    final bundleDir = AppPaths.bundleDir;
    final daemonName = AppPaths.daemonBinaryName;
    for (final path in [
      AppPaths.daemonPathIn(bundleDir),
      '$bundleDir$sep$daemonName',
      '$bundleDir$sep..$sep$daemonName',
      '${Directory.current.path}${sep}build$sep$daemonName',
    ]) {
      if (File(path).existsSync()) return path;
    }
    return null;
  }

  Future<bool> _waitForSocketConnectable({int maxWaitMs = 15000}) async {
    final start = DateTime.now();
    while (DateTime.now().difference(start).inMilliseconds < maxWaitMs) {
      try {
        if (Platform.isWindows) {
          // Windows: TCP loopback — read the port from the file (§22.1:
          // the port number only). This only asks whether the daemon
          // accepts connections; the protected exchange is `IpcClient`'s.
          final portFile = File('$_baseDir/cleona.port');
          if (portFile.existsSync()) {
            final port = parseCleonaPortFile(portFile.readAsStringSync())?.port;
            if (port == null) {
              throw const FormatException('cleona.port holds no port number');
            }
            final sock = await Socket.connect(
              InternetAddress.loopbackIPv4, port,
            ).timeout(const Duration(seconds: 2));
            sock.destroy();
            return true;
          }
        } else {
          // Linux/macOS: Unix Domain Socket
          final socketPath = '$_baseDir/cleona.sock';
          if (File(socketPath).existsSync()) {
            final sock = await Socket.connect(
              InternetAddress(socketPath, type: InternetAddressType.unix),
              0,
            ).timeout(const Duration(seconds: 2));
            sock.destroy();
            return true;
          }
        }
      } catch (_) {
        // Not ready yet — keep waiting
      }
      await Future.delayed(const Duration(milliseconds: 300));
    }
    return false;
  }

  // ── Retry daemon connection (for slow PQ keygen on VMs) ──────────

  Timer? _retryTimer;

  void _scheduleRetryConnect() {
    _retryTimer?.cancel();
    int attempt = 0;
    _retryTimer = Timer.periodic(const Duration(seconds: 5), (timer) async {
      attempt++;
      debugPrint('[main] Retry daemon connect attempt $attempt');
      final ok = await _waitForSocketConnectable(maxWaitMs: 3000);
      if (ok) {
        timer.cancel();
        debugPrint('[main] Daemon ready after retry — reconnecting');
        await initialize();
      } else if (attempt >= 24) {
        timer.cancel();
        debugPrint('[main] Daemon still not ready after ${attempt * 5}s — giving up');
        _initError = 'Daemon not reachable after ${attempt * 5}s.\n\n'
            'baseDir: $_baseDir\n'
            'lock: ${File('$_baseDir/cleona.lock').existsSync()}\n'
            'pid: ${File('$_baseDir/cleona.pid').existsSync()}\n'
            '${Platform.isWindows ? 'port' : 'sock'}: '
            '${File('$_baseDir/${Platform.isWindows ? 'cleona.port' : 'cleona.sock'}').existsSync()}';
        notifyListeners();
      }
    });
  }

  // ── Connectivity monitoring (event-driven, no polling) ────────────

  /// INTO THE LOG FILE, NOT ONLY TO LOGCAT (S407-N7): the trigger of a
  /// network change stood only in `debugPrint`, i.e. in the rotating logcat
  /// ring — in the log file a change showed only as new addresses in the
  /// mycelium lines. Same file as the host's lines (first identity); the
  /// daemon writes its own trigger lines (`service_daemon.dart`). Without an
  /// in-process service (desktop GUI over IPC, or before start) the node is
  /// not here — then the console as before.
  void _connectivityLog(String msg, {bool debug = false, bool warn = false}) {
    if (_inProcessServices.isEmpty) {
      debugPrint(msg);
      return;
    }
    final log = CLogger.get('connectivity',
        profileDir: _inProcessServices.values.first.profileDir);
    if (warn) {
      log.warn(msg);
    } else if (debug) {
      log.debug(msg);
    } else {
      log.info(msg);
    }
  }

  void _startConnectivityMonitor() {
    _connectivitySub?.cancel();
    // Fetch initial connectivity state
    Connectivity().checkConnectivity().then((results) {
      _connectivityResults = results;
      notifyListeners();
      unawaited(_networkKindRead(results));
    });
    _connectivitySub = Connectivity().onConnectivityChanged.listen((results) {
      _connectivityLog('[connectivity] Change: $results');
      _connectivityResults = results;
      notifyListeners();
      unawaited(_networkKindRead(results));
      if (!_isInitialized) return;

      // ── `typeChanged` IS NO LONGER COMPUTED (CUT, 31.08.) ───────
      //
      // Here a `typeChanged` was computed from `prevResults`/`results`
      // — WLAN/Ethernet <-> mobile — and passed on as
      // `_nodeHost.onNetworkChanged(force: typeChanged)`.
      // `force` bypassed the "IP unchanged" lock there.
      //
      // The CALCULATION stays gone, and that is the reason why this
      // paragraph stands: V4.1 does not need it. `V41Node.onNetworkChanged`
      // knows no "IP unchanged" lock that would have to be bypassed — it
      // UNCONDITIONALLY drops all sessions and forgets the
      // observed addresses. A second bit that forced the same once more
      // would be a dead parameter.
      //
      // ── UNTIL S376 IT STOOD HERE THAT THE NODE PART WAS NOT REPLACED ───────
      //
      // Verbatim: "It is not handled — V4.1 binds its socket
      // once and has no path to rebind it after an interface change.
      // Reported gap". That was wrong since S360; the
      // chain stands written out in the resume branch further up
      // (`didChangeAppLifecycleState`). The node part runs — since
      // S407-LB-P12 through the one entry `networkChangeEdge` below.

      // ── THE EVENT ONLY (S407-LB-P14, finding A-1) ───────────────────
      //
      // Until S407 this listener kept its own settling delay (P4: hotel
      // Wi-Fi, captive portals), its own last address list — EMPTY at the
      // start, so the first event after the start (connectivity_plus
      // reports the current state when listened to) ran the whole edge for
      // nothing — its own comparison (S380) and its own guard against two
      // edges at once (`_networkChangeRunning`). All four lie in the
      // delivery layer now (`networkEvent` → `NetworkWatch`,
      // `mycelium/lib/network_watch.dart`): it settles the burst, compares
      // with the addresses it read at the host's start, writes the change
      // line into the host's log file, and lets no two edges run at once.
      // In the IPC case there is no host in this process — the daemon
      // detects the change itself.
      final host = _host;
      if (host == null) return;
      unawaited(networkEvent(host,
              reason: 'connectivity',
              report: (m) => _connectivityLog('[main] $m'))
          .then((ran) {
        if (!ran) {
          _connectivityLog('[connectivity] event without address change — '
              'discarded', debug: true);
        }
      }));
    });
  }

  // ── Initialize ────────────────────────────────────────────────────

  /// Registers the media keys of all identities and starts the
  /// decrypting reader IN THIS process (S362 variant B).
  ///
  /// **Why the UI must do this itself.** On Linux and Windows
  /// service and UI run separately (`initialize()` connects
  /// right below via IPC to the daemon). The daemon writes the
  /// attachments, the UI displays them — so it needs the same
  /// key. It can derive it itself: `loadMasterSeed()` reads the
  /// keyring or `master_seed.json` and is process-independent
  /// (`identity_manager.dart`), and `hdIndex` stands in the list of
  /// identities (the device database, S403).
  ///
  /// The reader of this process is a SEPARATE one — its own ephemeral port,
  /// its own path secret. Two readers side by side are no problem:
  /// both only bind the loopback, and neither knows the secret of the
  /// other.
  ///
  /// Without a master seed (linked device, §7.6.2) the base key
  /// falls back to `db.key` as everywhere else — the same choice that
  /// `CleonaService._fileEnc` makes, so that both processes find the same
  /// key.
  Future<void> _mediaDepositRegister() async {
    try {
      final mgr = IdentityManager();
      final masterSeed = mgr.loadMasterSeed();
      for (final id in mgr.loadIdentities()) {
        if (id.profileDir.isEmpty) continue;
        final key = (masterSeed != null && id.hdIndex != null)
            ? HdWallet.deriveFileEncKey(masterSeed, id.hdIndex!)
            : null;
        MediaStore.instance.register(id.profileDir,
            FileEncryption(baseDir: _baseDir, key: key).effectiveKey);
      }
      await MediaVault.instance.start(profileDir: _baseDir);
    } catch (e) {
      // Into the log file as well (S407-IOS-BILD): on a phone the console is
      // not readable afterwards.
      CLogger.get('mediavault', profileDir: _baseDir).error(
          'media store: $e — attachments stay invisible in this session '
          '(but they lie intact and encrypted).');
      debugPrint('[main] media store: $e — attachments stay invisible in this '
          'session (but they lie intact and encrypted).');
    }
  }

  Future<void> initialize() async {
    _hasProfile = true;

    // V18: the one-time warning about the file variant is evaluated here —
    // this covers the `_boot()` path (existing profile) AND the
    // SetupScreen path (fresh install, which calls `initialize()` again
    // once the seed exists).
    _keyringFileWarningPending = _keyringFileVariantWarningDue();

    // S362: before building the UI, so that the first rendering
    // of a conversation can already resolve the attachments.
    await _mediaDepositRegister();

    final daemonStarted = await _ensureDaemonRunning();

    if (daemonStarted) {
      final socketPath = '$_baseDir/cleona.sock';
      final ipcClient = IpcClient(socketPath: socketPath);
      // A second connection of this process (the first one had stalled) is
      // not the user opening the application — the daemon must not ask the
      // post box for it (V4.2 §8.2; `IpcServer.onUserInterfaceOpened`).
      final connected =
          await ipcClient.connect(reconnect: _daemonConnectedBefore);

      if (connected && await _versionRestore(ipcClient)) return;

      if (connected) {
        _daemonConnectedBefore = true;
        _ipcClient = ipcClient;
        _service = ipcClient;
        // S461 V-2: this window carries camera, codec and picture of a call
        // (the daemon registers it as its video host).
        ipcClient.videoHost = _desktopVideoHost();

        // V-10-a = b: the language in which the daemon labels its tray.
        // Here, because the client has only just been created —
        // `appLocaleUebernehmen` ran long ago, but had no
        // receiver yet.
        _uiLanguageReport();

        ipcClient.onStateChanged = () {
          _guiAdopt();
          notifyListeners();
          _pendingRotationApprovalsRecheck();
        };
        ipcClient.onNewMessage = (convId, msg) => notifyListeners();
        ipcClient.onContactRequestReceived = (nodeId, name) => notifyListeners();
        ipcClient.onContactAccepted = (nodeId) => notifyListeners();
        ipcClient.onIncomingCall = (call) => _showIncomingCallScreen(call);
        ipcClient.onCallEnded = _onCallEnded;
        ipcClient.onCallAccepted = (_) => notifyListeners();
        ipcClient.onCallRejected = _onCallRejected;
        ipcClient.onCallUnavailable = _onCallUnavailable;
        ipcClient.onJuryRequestReceived = (_) => notifyListeners();
        ipcClient.onIncomingGroupCall = (call) => _showIncomingGroupCallScreen(call);
        ipcClient.onGroupCallStarted = (_) => notifyListeners();
        ipcClient.onGroupCallEnded = (_) => notifyListeners();
        ipcClient.onGuiAction = (data) => _handleGuiAction(data);
        // S466 L-IDGONE: an identity removed without this window deleting
        // it (another IPC client, or Type 17 from another own device).
        ipcClient.onIdentityRemoved = (removedId, nowShownId) =>
            unawaited(_identityRemovedByDaemon(removedId, nowShownId));
        // §7.1 LD-2 / §7.5: see [refreshPendingSecurityRequests] doc for why
        // these funnel through the shared handlers instead of setting
        // per-transport UI logic here.
        ipcClient.onRotationApprovalRequest =
            (hashHex, requesterHex, kind, newDeviceNodeIds) {
          unawaited(_handleRotationApprovalRequest(
              hashHex, requesterHex, kind, newDeviceNodeIds));
        };
        ipcClient.onRotationCoAuthWarning =
            (contactHex, displayName, tokensPresent, tokensRequired) {
          _handleRotationCoAuthWarning(
              contactHex, displayName, tokensPresent, tokensRequired);
        };
        // S360: not assigned until today — the IPC client parsed both
        // events (`ipc_client.dart:637`, `:662`) and called into a
        // null callback.
        ipcClient.onContactIdentityRotated =
            (contactHex, displayName, wasVerified) {
          _handleContactIdentityRotated(
              contactHex, displayName, wasVerified);
        };
        ipcClient.onRotationRejectionAlert = (contactHex, displayName) {
          _handleRotationRejectionAlert(contactHex, displayName);
        };
        ipcClient.onContactKeyFork = (contactHex, displayName) {
          _handleContactKeyFork(contactHex, displayName);
        };
        // S398-W4: archive retrieval (§21.6) and transfer progress
        // (§22.5.1) — both events arrived and went nowhere.
        _wireSurfaceHolders(ipcClient);
        // §19.6: Desktop update notification from daemon via IPC
        ipcClient.onUpdateAvailable = (manifest, inNetworkAvailable) {
          final prev = _availableUpdateManifest;
          if (prev != null &&
              !UpdateChecker().isNewer(manifest.version, prev.version)) {
            return;
          }
          _availableUpdateManifest = manifest;
          _availableUpdateInNetwork = inNetworkAvailable;
          _updateBannerDismissed = false;
          notifyListeners();
        };
        ipcClient.onUpdateStateChanged = (state, progress) {
          _guiUpdateLog('state: ${_updateState.name} -> ${state.name} (progress=$progress)');
          _updateApplyPending =
              UpdateOffer.applyPendingAfter(state, _updateApplyPending);
          _updateState = state;
          _updateProgress = progress;
          notifyListeners();
        };
        // S407-E7: the fast reconnect reached a daemon of another version —
        // after an update the daemon restarted from the new bundle while
        // this process runs the old code. Restore one version first.
        ipcClient.onVersionMismatch = (_) => unawaited(_versionRestore(ipcClient));
        ipcClient.onDaemonDied = () {
          _guiUpdateLog('onDaemonDied: updateState=${_updateState.name}, applyPending=$_updateApplyPending');
          if (_updateApplyPending || _updateState == BinaryUpdateState.ready) {
            _guiUpdateLog('Daemon restarting for update — spawning GUI restart helper');
            _spawnGuiRestartHelper();
            return;
          }
          debugPrint('[main] Daemon process gone — logging crash info before exit');
          unawaited(_logDaemonCrashAndExit());
        };
        ipcClient.onIpcStalled = () {
          _guiUpdateLog('onIpcStalled: updateState=${_updateState.name}, applyPending=$_updateApplyPending');
          if (_updateApplyPending || _updateState == BinaryUpdateState.ready) {
            _guiUpdateLog('IPC stalled during update — spawning GUI restart helper');
            _spawnGuiRestartHelper();
            return;
          }
          debugPrint('[main] IPC stalled (daemon alive) — re-arming retry');
          _ipcClient = null;
          _service = null;
          // S398-W4: no event will arrive for runs of the old connection.
          ArchiveRetrievalState.instance.reset();
          TransferProgressState.instance.reset();
          _isInitialized = false;
          // ── P-12: `_hasProfile` IS A STATEMENT ABOUT THE DISK ────
          //
          // The switch was set ONCE to `true` at start
          // (`_hasProfile = true` in `initialize()` and in `initState`)
          // and NEVER measured again afterwards. As long as the daemon could only delete
          // an identity when a second one remained, that did
          // not show. With the remote deletion of the LAST identity
          // (owner decision (b)) the daemon stops its services, the
          // IPC socket falls, this branch runs — and the UI
          // would stand permanently with `isInitialized == false` and `hasProfile == true`
          // on the `_LoadingScreen` (l. 506-512), waiting two minutes
          // for a daemon that does exactly what it
          // should. That is why it is re-measured here.
          //
          // FAIL CLOSED: `loadIdentities()` only returns `[]` if
          // there really are none — with a missing seed or broken
          // ciphertext it THROWS (`IdentitiesFileCorruptException`,
          // `identity_manager.dart:869/881`). A throw must never lead to the
          // SetupScreen: there the user would create a new profile over an
          // existing one. So `_hasProfile` stays as it was in the
          // error case.
          try {
            _hasProfile = IdentityManager().loadIdentities().isNotEmpty;
          } catch (e) {
            debugPrint('[main] identities not readable ($e) — '
                'hasProfile stays $_hasProfile');
          }
          notifyListeners();
          if (_hasProfile) {
            _scheduleRetryConnect();
          } else {
            // No profile any more: there is nothing to wait for.
            // The SetupScreen creates the next identity and calls
            // `initialize()` itself — that wakes the waiting daemon
            // via `cleona.start` (`_signalDaemonToStart`).
            _retryTimer?.cancel();
            debugPrint('[main] No identity left on disk — '
                'no reconnect, the initial setup takes over');
            // S457 00W12-N1 measurement (beta only, output only): does a
            // page opened before the lock-out (e.g. a chat) still lie above
            // the root page that now becomes the setup screen?
            if (activeNetworkChannel == NetworkChannel.beta) {
              _guiUpdateLog('onIpcStalled: no identity left — routes above home: '
                  '${navigatorKey.currentState?.canPop() ?? 'no navigator'}');
            }
            // After the measurement: it reads the old navigator.
            _rootPageAlone();
            notifyListeners();
          }
        };

        // Sync active identity from IdentityManager to IPC
        final activeId = IdentityManager().getActiveIdentity();
        if (activeId != null && activeId.nodeIdHex != null) {
          await ipcClient.switchIdentity(activeId.nodeIdHex!);
        }

        _isInitialized = true;
        _startConnectivityMonitor();
        // Force Navigator rebuild when transitioning from loading to home
        navigatorKey = GlobalKey<NavigatorState>();
        notifyListeners();
        // S417 W-1 (§16.7): crashes of this window from before the
        // connection, then a daemon that vanished under the previous
        // window — both through the opt-in popup, over the daemon's
        // system channels.
        _processPendingCrashes();
        _offerDaemonExitReport(ipcClient.systemChannelApi);
        // §7.1 LD-2 / §7.5: catch-up for requests that arrived while no GUI
        // was connected to receive the live event.
        unawaited(refreshPendingSecurityRequests());
        // Precache the active skin's hero image after the first home-screen frame.
        final activeIdForPrecache = IdentityManager().getActiveIdentity();
        _scheduleSkinPrecache(activeIdForPrecache?.skinId);
        return;
      }
    }

    // Linux/Windows desktop: daemon spawn failed or IPC connect failed.
    // Don't silently hang — re-arm the retry loop so the GUI recovers
    // when the daemon comes up (e.g. after slow PQ keygen or a transient
    // startup crash).
    if (Platform.isLinux || Platform.isWindows) {
      onDesktopDaemonUnreachable();
      return;
    }

    // Mobile + macOS-no-daemon: start node in-process (the app IS the node).
    // On Android/iOS this is always the case. On macOS it happens when no
    // daemon binary is found (CI integration test, dev without daemon build).
    // Same multi-identity model as the Linux daemon: one node, all identities active.
    // IMPORTANT: Defer heavy work so the loading screen renders first.
    if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
      // Signal that we have a profile (shows loading screen immediately)
      notifyListeners();
      // Schedule heavy init after the current frame completes
      Future(() async {
        try {
          await _initInProcess();
        } catch (e, stack) {
          debugPrint('[main] _initInProcess FAILED: $e\n$stack');
          _logCrash('initInProcess', e, stack);
          _initError = '$e\n\nbaseDir: $_baseDir\n\n$stack';
          notifyListeners();
        }
      });
      return;
    }

    // Linux/Windows: daemon not reachable. Keys are pre-generated by
    // IdentityManager.createIdentity(), so the daemon should start in <2s.
    // If we still can't connect, schedule a brief retry (handles edge cases
    // like daemon starting from a cold binary cache).
    debugPrint('[main] Daemon not ready yet — scheduling background retry');
    _isInitialized = false;
    notifyListeners();
    _scheduleRetryConnect();
  }

  /// Desktop failure path of [initialize]: the daemon could not be started or
  /// the IPC connection failed.
  ///
  /// S405 (owner decision 2A, finding R-15 d): notify at once. [initialize]
  /// has already set [keyringFileWarningPending] and [hasProfile]; without
  /// this rebuild the warning screen (or `_LoadingScreen` with its error
  /// state) appeared only after the retry loop gave up — 24 x 5 s = 120 s —
  /// and the setup page kept showing "Starting..." until then.
  @visibleForTesting
  void onDesktopDaemonUnreachable() {
    debugPrint('[main] Daemon not reachable — scheduling retry connect');
    notifyListeners();
    _scheduleRetryConnect();
  }

  // ── In-process init (Android, iOS, macOS — deferred from initialize()) ──

  /// Foreground setup, under the iOS lock.
  ///
  /// -- WHY A WRAPPER STANDS HERE (F-8, S370) ------------------------
  ///
  /// [_initInProcessBody] set the lock
  /// `IosBackgroundFetch.foregroundInitInProgress` from outside to `true`
  /// and 121 lines later from outside to `false`. In between lay three
  /// throw paths (`NodeKeys.loadOrCreate`, the `rethrow` of the
  /// EADDRINUSE loop, the `StateError` on `startV41Node == null`) and
  /// in the whole body not a single `finally`. If one throws, the
  /// lock stays for the entire process lifetime, and
  /// `ios_background_fetch.dart` afterwards leaves EVERY background run
  /// immediately with `messageCount: 0` -- while Swift acknowledges `success: true`
  /// and reschedules. The caller above (`initialize()`, `main.dart:2036-2043`)
  /// catches the throw and shows an error screen; the lock learns
  /// nothing of it.
  ///
  /// The wrapper releases it on every exit. The release in the body
  /// (directly after the node start) additionally stays: it is the
  /// EARLY release in the healthy case -- the wake-up may already
  /// run again as soon as the port is assigned, and need not wait for the
  /// service loop. Releasing twice is a no-op.
  Future<void> _initInProcess() async {
    await IosBackgroundFetch.guardForegroundInit(_initInProcessBody);
  }

  /// S398, B-3: asks the platform for this device's name on the existing
  /// `chat.cleona/storage` channel (Android `Settings.Global.DEVICE_NAME`,
  /// `Build.MANUFACTURER`, `Build.MODEL`; iOS `UIDevice`) and hands it to
  /// [PlatformDeviceName]. The choice itself is `deviceNameChoose`
  /// (device_name.dart): never "localhost". One local channel call, no
  /// network. A platform that does not answer leaves the fallback (the
  /// platform label).
  Future<void> _platformDeviceNameAdopt() async {
    try {
      final r = await const MethodChannel('chat.cleona/storage')
          .invokeMapMethod<String, dynamic>('getDeviceName');
      if (r == null) return;
      PlatformDeviceName.reported = (
        name: r['name'] as String?,
        manufacturer: r['manufacturer'] as String?,
        model: r['model'] as String?,
      );
    } on Object catch (e) {
      debugPrint('[main] device name not reported by the platform: $e');
    }
  }

  Future<void> _initInProcessBody() async {
    // -- THE REGISTRATION STANDS BEFORE EVERY RETURN (F-8, S370) -----
    //
    // `IosBackgroundFetch.init()` stood until S370 in line 2156, i.e. BEHIND
    // the return on zero identities below. Without an identity the
    // MethodChannel handler was thus not registered, and Swift called into the
    // void.
    //
    // CORRECTION OF THE FINDING, re-measured 06.09.2026: the addition "and
    // never caught up afterwards" is NOT right. `initialize()` runs at
    // program start only with identities (l. 1427-1431) and is called again after
    // `createIdentity` (`setup_screen.dart:173` and `:606`),
    // so the handler did come in the ordinary flow after all. The error is
    // real nonetheless: the registration hangs on a condition on which it
    // has no business, and an empty `loadIdentities()` for another
    // reason (read error, deletion during the run) made it drop out without replacement.
    //
    // MAY THE HANDLER BE REGISTERED WITHOUT AN IDENTITY? Measured yes, and
    // it then does the right thing: `_performBackgroundFetch` loads the identities in step 1
    // and turns back immediately on an empty list with
    // `messageCount: 0` (`ios_background_fetch.dart:292-295`), still before
    // any node start and before the time window. A cheap, correct
    // exit -- no reason to make the registration depend on it.
    if (Platform.isIOS) {
      IosBackgroundFetch.init();
    }

    // Ensure base directory exists (iOS: path_provider container may not
    // have .cleona/ yet on first post-install run).
    final baseDirObj = Directory(_baseDir);
    if (!baseDirObj.existsSync()) {
      baseDirObj.createSync(recursive: true);
    }

    final mgr = IdentityManager();
    final identities = mgr.loadIdentities();
    if (identities.isEmpty) return;

    // iOS: the data container path is stable across reinstalls, but the
    // profileDir stored in the list of identities is absolute. If the
    // app's base dir was relocated (e.g. after an AppPaths fix deployment),
    // rebase all profileDirs to the current _baseDir.
    if (Platform.isIOS || Platform.isAndroid) {
      var needsSave = false;
      for (final id in identities) {
        if (!Directory(id.profileDir).existsSync()) {
          final relative = id.profileDir.split('/.cleona/').last; // data-dir-ok: mobile keeps the one name
          final rebased = '$_baseDir/$relative';
          if (Directory(rebased).existsSync()) {
            debugPrint('[main] Rebasing profileDir: ${id.profileDir} -> $rebased');
            id.profileDir = rebased;
            needsSave = true;
          } else {
            debugPrint('[main] profileDir missing, recreating: $rebased');
            Directory(rebased).createSync(recursive: true);
            id.profileDir = rebased;
            needsSave = true;
          }
        }
      }
      if (needsSave) mgr.saveIdentities(identities);
    }

    // Create identity contexts (shared sequence — S106 fix)
    final masterSeed = mgr.loadMasterSeed();
    final firstId = identities.first;

    final primaryCtx = await IdentityContext.createFromIdentity(
      identity: firstId,
      baseDir: _baseDir,
      masterSeed: masterSeed,
    );
    _inProcessContexts[primaryCtx.userIdHex] = primaryCtx;

    for (var i = 1; i < identities.length; i++) {
      final ctx = await IdentityContext.createFromIdentity(
        identity: identities[i],
        baseDir: _baseDir,
        masterSeed: masterSeed,
      );
      _inProcessContexts[ctx.userIdHex] = ctx;
    }

    // ── THE ASSERTION FROM `NodeHost.adoptIdentities` (taken over) ──
    //
    // `adoptIdentities` threw when the passed view was empty or the
    // primary identity was missing. The reason was a field finding:
    // `_inProcessContexts.values` is a LIVE view onto a map that
    // the caller still fills. If the call stood one line too early,
    // the node came up with ZERO identities, without an
    // error standing anywhere — and afterwards discarded every frame. The registration at the
    // node has gone with `CleonaNode` (V4.1 hangs pairwise on the
    // service), THE CHECK STAYS: the loop further below that
    // calls `attachV41` runs over the same live view. If it runs
    // zero times, the delivery layer hangs on nothing, and the app is up
    // and mute.
    if (_inProcessContexts.isEmpty ||
        !_inProcessContexts.values.any((c) => identical(c, primaryCtx))) {
      throw StateError('Identity collection empty or without primary '
          'identity (all=${_inProcessContexts.length}) — the '
          'V4.1 delivery would hang on nothing.');
    }

    // GONE WITH V3: `wireEvents(onNetworkChangeDetected:)` -> ipify,
    // and `wireEvents(onPeersChanged:)` -> `service.onStateChanged`.
    // The former was the V3 address model (`main_v3_address.dart`, deleted,
    // its own header said "caller AND callee disappear
    // together"). The latter was the signal by which the UI learned of
    // address changes; V4.1 has no producer for that today —
    // reported gap.

    // S12.5: wait for a running wake-up before the port
    // is bound.
    //
    // Setting the lock has disappeared from here with S370 -- it is
    // now taken by the wrapper [_initInProcess] and released there in the `finally`.
    // `IosBackgroundFetch.init()` has moved to the beginning of this
    // body, before the return on zero identities.
    //
    // The wait loop stays HERE, because it is bound to the port and
    // not to the registration: it must stand immediately before `startV41Node`.
    // Limited to 60 x 500 ms = 30 s -- the longest bounded path
    // in the held section, and the calculation behind the hold deadline in
    // `ios_background_fetch.dart`.
    if (Platform.isIOS && IosBackgroundFetch.isFetching) {
      debugPrint('[main] BG-fetch running — waiting for port release...');
      for (var i = 0; i < 60 && IosBackgroundFetch.isFetching; i++) {
        await Future.delayed(const Duration(milliseconds: 500));
      }
    }

    // ── THE V3 RECEIVING SIDE IS GONE (CUT, 31.08.) ────────────────────
    //
    // Here stood ~165 lines: `host.wireReceive(...)` with the
    // ApplicationFrame dispatcher (KEM try loop over all hosted
    // identities, `serviceRecency` heuristic) and the infrastructure
    // switch with 22 `MessageType` selectors.
    //
    // It is a selector list over a wire that no longer exists:
    // `InfrastructureFrameV3`/`NetworkPacket` arose in
    // `CleonaNode`, and the handlers on the service side fell with the ten
    // `cleona_service_v3_*.dart`.
    //
    // V4.1 receives via `attachV41` per identity (`V41Host.accept`,
    // `MessageSealer.open`, `Aggregate.unpack`). It also no longer needs the
    // ordering rule from above — the node can only
    // accept something when a service hangs on it, and `attachV41`
    // creates both in one go.

    // THE PORT OF THE DEVICE (S374, §11), 4443 as a substitute for one not yet
    // assigned. Since S387 it is bound by the mycelium host, and that
    // starts AFTER the service loop (see there).
    final gp = IdentityManager().deviceDataPort;
    final devicesPort = gp <= 0 ? 4443 : gp;

    // GONE WITH V3: `onMobileFallbackChanged`. The substitute path with
    // dead WLAN was a second socket in `Transport`; V4.1 holds ONE
    // socket set. See [isMobileFallbackActive] — reported gap, and
    // `_mobileFallbackActive` therefore stays at its initial value
    // instead of jumping to an invented one.

    // S398, B-3: the device name as the platform reports it — BEFORE the
    // first service registers this device (`_initLocalDevice`). Without it
    // Android named the device "localhost" in the Requests tab.
    if (Platform.isAndroid || Platform.isIOS) {
      await _platformDeviceNameAdopt();
    }

    // Wire Android/iOS disk space query for dynamic S&F storage budget.
    // Must be set BEFORE startService() so the initial _updateBudget()
    // in mailboxStore.load() gets the real free-disk value.
    if (Platform.isAndroid) {
      DiskSpace.platformQueryFn = (path) async {
        const ch = MethodChannel('chat.cleona/storage');
        return await ch.invokeMethod<int>('getFreeDiskSpace', path) ?? 0;
      };
    } else if (Platform.isIOS) {
      DiskSpace.platformQueryFn = (path) async {
        const ch = MethodChannel('chat.cleona/storage');
        return await ch.invokeMethod<int>('getFreeDiskSpace', path) ?? 0;
      };
    }

    // Create and start a CleonaService for EACH identity
    for (final ctx in _inProcessContexts.values) {
      final service = CleonaService(
        identity: ctx,
        displayName: ctx.displayName,
        // The device port in advance; `myceliumAttach` sets the actually
        // bound one on connection (S387).
        port: devicesPort,
      );
      // Sec H-5 / T13: inherit splash decision.
      if (_sessionReducedMode) service.reducedMode = true;
      _wireServiceCallbacks(service);
      await service.startService();
      _inProcessServiceAdd(ctx.userIdHex, service);
      debugPrint('[main] Service started:${ctx.displayName} (${ctx.userIdHex.substring(0, 16)}...)');
    }

    // Reminders and calendar sync (§18.1.6, §18.2, D-125): no network
    // dependency of their own, so before the host.
    _calendarStop();
    const notificationChannel = MethodChannel('chat.cleona/notification');
    _calendar = CalendarWiring(
        services: () => _inProcessServices,
        report: CLogger.get('calendar', profileDir: AppPaths.dataDir).info,
        // iOS suspends a backgrounded app: every upcoming reminder is also
        // scheduled with the system ahead (§18.1.6, D-125 (2)).
        scheduleAhead: Platform.isIOS
            ? (set) => notificationChannel.invokeMethod<void>(
                'scheduleReminders',
                {'reminders': [for (final r in set) r.toArguments()]})
            : null,
        withdrawAhead: Platform.isIOS
            ? (id) => notificationChannel
                .invokeMethod<void>('withdrawReminder', {'id': id})
            : null)
      ..appResumed(switch (WidgetsBinding.instance.lifecycleState) {
        null || AppLifecycleState.resumed || AppLifecycleState.inactive => true,
        _ => false,
      })
      ..start();

    // Local CalDAV server on Android, READ-ONLY (§18.2, D-125 (5), S461
    // E-22): loopback only, starts only if the user switched it on; the
    // setting lies in the device database under the host's key, as in the
    // daemon. A previous start's server goes first (it holds the port).
    await _localCalDavStop();
    if (Platform.isAndroid) {
      final caldavLog = CLogger.get('caldav-server', profileDir: AppPaths.dataDir);
      _localCalDav = LocalCalDavHosting(
        baseDir: _baseDir,
        key: () => hostKey(_baseDir, masterSeed),
        identities: () => _inProcessServices.values.map(calDavIdentityOf),
        info: caldavLog.info,
        warn: caldavLog.warn,
        readOnly: true,
      );
      await _localCalDav!.start();
    }

    // ── THE ONE HOST, ONE MAILBOX PER IDENTITY (S387) ─────────────
    //
    // Replaces `startV41Node` + `attachV41` per identity. AFTER the
    // service loop, because the host collects and delivers immediately at start.
    //
    // The EADDRINUSE retry stays: the iOS background run
    // (`ios_background_fetch.dart`) binds THE SAME port and can still hold it briefly after
    // tearing down.
    //
    // INTO THE LOG FILE, NOT ONLY TO LOGCAT (30.08.): on Android
    // `debugPrint` only goes into the rotating logcat ring.
    final hostLog = CLogger.get('mycelium', profileDir: firstId.profileDir);
    // W1 (S391): the cover rate follows the same network kind as the update gate.
    network_metered.mobilMetered = () async =>
        _meteredDetermine(await Connectivity().checkConnectivity());
    // S457 A (E-66 rule 1): the proxy Android names for a URL, PAC
    // included, for a knock at a quiet door (`system_proxy.dart`).
    if (Platform.isAndroid) {
      system_proxy.androidProxyFor = (url) => const MethodChannel(
              'chat.cleona/update')
          .invokeListMethod<String>('proxyFor', {'url': url});
    }
    for (var attempt = 0;; attempt++) {
      try {
        final deviceKey = hostKey(_baseDir, masterSeed);
        _host = await hostStart(
          services: _inProcessServices.values.toList(),
          baseDir: _baseDir,
          key: deviceKey,
          port: devicesPort,
          // Lane 3 (§21.3.3, D-30, D-32): the user's tier, else desktop
          // 1 GB, phone 100 MB.
          bulkCacheBytes: bulkCacheBytesConfigured(_baseDir, deviceKey),
          bulkClass: bulkClassForPlatform(),
          bulkServeAllowed: bulkServeAllowedNow,
          askRouter: true, // §7.3: the host asks the router at its edges
          report: hostLog.info,
          traceReport: hostLog.trace, // beta diagnosis: log file only (S406)
          errorReport: hostLog.error, // S427: e.g. no IP address of any kind (§11.1)
        );
        break;
      } on SocketException catch (e) {
        if (attempt < 2 && '$e'.contains('errno = 48')) {
          debugPrint('[main] Port in use (attempt ${attempt + 1}/3), '
              'retrying in 2s...');
          await Future.delayed(const Duration(seconds: 2));
          continue;
        }
        rethrow;
      }
    }
    debugPrint('[main] mycelium host started on port ${_host!.port}');
    // S448 O-1 (§14.7 Type 17, §14.4, §21.5.2): the last mailbox left — the
    // device hosts no identity any more, the host stops now. NOT in the
    // stack of the receive that wiped the identity: `Future(…)` runs after
    // it returned (the pattern of `onIdentityDeletedRemotely`). The rest of
    // the transition into "zero identities" stays with `_identityFernDeleted`.
    onLastMailboxLeft(_host!, () => unawaited(Future(_hostStop)));
    // Plane D (§17, S398-W2): call frames on this host's one data port
    // (§11.1), beside its shell (§17.1). Until S398 only `attachV41` did
    // this, and it has no caller — every call was rejected.
    planeDAttach(_host!, _inProcessServices.values, report: hostLog.info);
    // The moment "start" (S388): ONE service per process carries the update,
    // and it is the offer's source ([_updateCarrierBind], S449).
    _updateCarrierBind(_host!, _inProcessServices.values.first,
        momentBound: false);
    // The port mapping (task D, §7.3) is the host's own since S408 P15
    // (A-4): asked at its edge start inside `hostStart`, not awaited.
    // The release in the healthy case: the port is assigned, a wake-up
    // may run again. The `finally` wrapper in [_initInProcess] releases
    // the same hold once more on every exit — releasing twice
    // is a no-op.
    IosBackgroundFetch.releaseForegroundInitEarly();
    // S420 IB-2 (variant B): a wake-up in this process goes through THESE
    // services and THIS host — no second service, no second host on the
    // port. Read live: without a host the wake-up takes its cold start.
    // Cleared in [_hostStop].
    if (Platform.isIOS) {
      // S420 G1-7 A (§31.3, D-120): every return from sleep on iOS starts
      // with the fresh binding of the data port, before the network change
      // sends anything — whether the user opened the app (the heartbeat
      // below sees the return) or a background task woke it. Both ask the
      // same `NetworkWatch.wake`: one binding per return.
      _host!.network.watch.rebind = _host!.socketsReopen;
      IosBackgroundFetch.inProcess = IosFetchInProcess(
        services: () => _host == null
            ? const <CleonaService>[]
            : _inProcessServices.values.toList(),
        port: () => _host?.port ?? 0,
        socketsReopen: () async =>
            await _host?.network.watch.wake() ?? (ipv4: false, ipv6: null),
        collect: () async => _host?.applicationOpened(),
      );
    }
    // The HTTP delivery at the host port (§26.6.5, S386 part A).
    _delivery = await deliveryForServices(
        _host!, _inProcessServices.values,
        report: hostLog.info);

    // Process any crashes that occurred before services were ready (§9.5)
    _processPendingCrashes();

    // §19.6: mark previous update as healthy after 30s of stable running.
    Timer(const Duration(seconds: 30), () {
      BinaryUpdateManager.markUpdateHealthy(null);
    });


    // Save updated nodeIdHex values
    mgr.saveIdentities(identities);

    // Set active service (based on IdentityManager selection)
    final activeId = IdentityManager().getActiveIdentity();
    final activeHex = activeId?.nodeIdHex ?? primaryCtx.userIdHex;
    _service = _inProcessServices[activeHex] ?? _inProcessServices.values.first;

    _isInitialized = true;
    // Every identity is in: now the badge sum is complete (the calls during
    // the start were held back, see `_updateAndroidBadge`).
    _updateAndroidBadge();
    _startConnectivityMonitor();
    // `_queryPublicIp()` (§27, ipify) lay in `main_v3_address.dart` and
    // is deleted with the V3 address model — the file header itself said
    // "caller AND callee disappear together". V4.1 determines
    // its announceable addresses without a third-party service
    // (`dialableLocalAddresses`, filtered against DS-Lite/CGNAT/link-local,
    // B-26). What is NOT replaced: the public address behind symmetric NAT
    // confirmed via NAT probe — reported gap.
    navigatorKey = GlobalKey<NavigatorState>();
    notifyListeners();
    // §7.1 LD-2 / §7.5: catch-up for requests that arrived while no GUI was
    // connected to receive the live event.
    unawaited(refreshPendingSecurityRequests());
    // Precache the active skin's hero image after the first home-screen frame.
    _scheduleSkinPrecache(activeId?.skinId);

    // In-process heartbeat — liveness diagnostics for the main Dart
    // isolate. On Linux/Windows the equivalent lives in
    // lib/service_daemon.dart (commit a13b490); on mobile/macOS the node runs
    // in-process in the UI isolate, so we add the same Timer.periodic(5s)
    // drift-detector here. Logs to `[heartbeat]` via the primary service's
    // CLogger so entries land in the identity's daily log AND in logcat
    // (INFO level not filtered). Relevant for #U17 hotel WLAN crashes and
    // any future ANR — the last heartbeat-tick timestamp narrows the
    // freeze-window from 60s status-beacon to ~5s.
    _heartbeatLastAt = DateTime.now();
    if (Platform.isAndroid) {
      try { File('$_baseDir/.dart-heartbeat').writeAsStringSync('${DateTime.now().millisecondsSinceEpoch}'); } catch (_) {}
    }
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      final now = DateTime.now();
      // §16.2 (V3.1.117): stamp unconditionally on every tick — the file
      // attests that the Dart isolate is alive, not that a service is
      // running. The former isRunning guard starved the Kotlin watchdog
      // during degraded states and fed the kill loop (Problem 10).
      if (Platform.isAndroid) {
        try { File('$_baseDir/.dart-heartbeat').writeAsStringSync('${now.millisecondsSinceEpoch}'); } catch (_) {}
        // §12.5 S254: refresh the timed WakeLock every 5s so the CPU stays
        // active as long as the Dart isolate is alive. The 30s timeout on
        // the Kotlin side acts as a dead-man switch if ticks stop arriving.
        try {
          const channel = MethodChannel('chat.cleona/service');
          channel.invokeMethod('acquireWakeLock');
        } catch (_) {}
      }
      final last = _heartbeatLastAt;
      _heartbeatLastAt = now;
      _heartbeatTick++;
      final dtMs = last == null ? 0 : now.difference(last).inMilliseconds;
      // Expected dt ≈ 5000ms; anything >6500ms indicates main-loop drift
      // (GC pause, blocking FFI call, expensive async-gap on the isolate).
      final msg = 'tick=$_heartbeatTick dt=${dtMs}ms';
      if (dtMs > 6500) {
        debugPrint('[heartbeat] $msg (DRIFT — main loop delayed ${dtMs - 5000}ms)');
      } else if (_heartbeatTick % 12 == 0) {
        // Every 60s: an INFO-level beat marker so filtered log viewers
        // still see the app is alive.
        debugPrint('[heartbeat] $msg');
      }
      // ── A RETURN FROM SLEEP IS A NETWORK CHANGE (S407-LB-P13, A-2) ───
      //
      // v4_2 §11.8.2: "network change — … a return from sleep …". The node
      // runs here on Android, iOS and macOS without a daemon. While the
      // device sleeps or the OS freezes the process (iOS in the
      // background, Android in Doze) no tick runs and the wall clock goes
      // on, so this tick sees the whole absence. Away longer than the
      // keep-alive interval, the edge runs. No new clock: this heartbeat
      // ran before. A return to the foreground without such an absence
      // (Android, foreground service kept the process running) is no sleep
      // and runs no edge; its own work (collection, §8.2) stays in
      // `didChangeAppLifecycleState`. Since S407-LB-P14 the delivery layer
      // decides and logs it (`networkHeartbeat` → `NetworkWatch.heartbeat`)
      // and lets it never run beside another edge.
      final host = _host;
      if (host != null) {
        networkHeartbeat(host,
            gap: Duration(milliseconds: dtMs),
            period: const Duration(seconds: 5),
            report: (m) => _connectivityLog('[main] $m'));
      }
    });
  }

  // ── Call ended / did not come about ────────────────────────────
  //
  // The call screen closes itself; what the user did not cause is named in
  // a short hint on whatever screen is on top (`call_notice.dart`). An
  // ordinary end — somebody hung up — shows nothing.

  void _onCallEnded(CallInfo call) {
    showCallNotice(
        navigatorKey.currentContext, callEndNoticeKey(call.endReason));
    notifyListeners();
  }

  /// The peer's device refused the accept because its Plane D carries no
  /// media: for the caller that is "no call", the same hint as its own
  /// refusal. Every other rejection is the peer's choice and shows nothing.
  void _onCallRejected(CallInfo call, String reason) {
    if (reason == kCallRejectMediaUnavailable) {
      showCallNotice(navigatorKey.currentContext,
          callUnavailableNoticeKey(CallUnavailableReason.noMediaPath));
    }
    notifyListeners();
  }

  void _onCallUnavailable(CallUnavailableReason reason, String diagnostic) {
    showCallNotice(
        navigatorKey.currentContext, callUnavailableNoticeKey(reason));
  }

  // ── Incoming Call ──────────────────────────────────────────────

  /// [owner] is the service the call arrived on. In-process every identity
  /// runs its own service, all of them active at once (v4_2 §4.5.1), so a
  /// call to an identity that is not displayed lives only on [owner] — the
  /// screen reads the call, the caller's name and every action there, and
  /// the displayed identity stays as it is. Null in IPC mode: the
  /// `IpcClient` (= [_service]) carries a call of any identity itself.
  void _showIncomingCallScreen(CallInfo call, {ICleonaService? owner}) {
    final nav = navigatorKey.currentState;
    if (nav == null) {
      // Navigator not attached yet (early event before first frame). Buffer
      // the call and retry after the post-frame callback, matching the
      // [_scheduleSkinPrecache] pattern.
      _pendingIncomingCall = call;
      _pendingIncomingCallOwner = owner;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final pending = _pendingIncomingCall;
        final pendingOwner = _pendingIncomingCallOwner;
        if (pending != null) {
          _pendingIncomingCall = null;
          _pendingIncomingCallOwner = null;
          _showIncomingCallScreen(pending, owner: pendingOwner);
        }
      });
      return;
    }
    _pendingIncomingCall = null;
    _pendingIncomingCallOwner = null;

    // Determine display name from the contacts of the identity being called
    final contact = (owner ?? _service)?.getContact(call.peerNodeIdHex);
    final displayName = contact?.displayName ?? call.peerNodeIdHex.substring(0, 8);
    final service = _service;
    final calledId = owner?.nodeIdHex ??
        (service is IpcClient ? service.callIdentityId : service?.nodeIdHex);

    nav.push(
      MaterialPageRoute(
        builder: (_) => ChangeNotifierProvider.value(
          value: this,
          child: CallScreen(
            callInfo: call,
            peerDisplayName: displayName,
            callService: owner,
            calledIdentityName: _calledIdentityNameFor(calledId),
          ),
        ),
      ),
    );
  }

  /// The display name of the own identity [nodeIdHex] for the call screens
  /// (S418, C-3) — `null` (nothing shown) with a single identity on the
  /// device, an unknown id, or an unreadable identity list.
  String? _calledIdentityNameFor(String? nodeIdHex) {
    try {
      final identities = IdentityManager().loadIdentities();
      return calledIdentityName(nodeIdHex,
          [for (final i in identities) (i.nodeIdHex, i.displayName)]);
    } catch (e) {
      debugPrint('[call] identity list not readable, called identity not '
          'named: $e');
      return null;
    }
  }

  /// Shows the incoming/outgoing group call screen. Buffers like the 1:1 path
  /// so a `group_call_started` event that races with the first frame is not lost.
  /// [owner]: as for [_showIncomingCallScreen] — the service the group call
  /// arrived on; null in IPC mode.
  void _showIncomingGroupCallScreen(GroupCallInfo call,
      {ICleonaService? owner}) {
    final nav = navigatorKey.currentState;
    if (nav == null) {
      _pendingIncomingGroupCall = call;
      _pendingIncomingGroupCallOwner = owner;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final pending = _pendingIncomingGroupCall;
        final pendingOwner = _pendingIncomingGroupCallOwner;
        if (pending != null) {
          _pendingIncomingGroupCall = null;
          _pendingIncomingGroupCallOwner = null;
          _showIncomingGroupCallScreen(pending, owner: pendingOwner);
        }
      });
      return;
    }
    _pendingIncomingGroupCall = null;
    _pendingIncomingGroupCallOwner = null;

    final groupName = (owner ?? _service)?.groups[call.groupIdHex]?.name ??
        (call.groupIdHex.length >= 8
            ? call.groupIdHex.substring(0, 8)
            : call.groupIdHex);
    final service = _service;
    final calledId = owner?.nodeIdHex ??
        (service is IpcClient
            ? service.groupCallIdentityId
            : service?.nodeIdHex);

    nav.push(
      MaterialPageRoute(
        builder: (_) => ChangeNotifierProvider.value(
          value: this,
          child: GroupCallScreen(
            callInfo: call,
            groupName: groupName,
            callService: owner,
            calledIdentityName: _calledIdentityNameFor(calledId),
          ),
        ),
      ),
    );
  }

  // ── Multi-Identity ─────────────────────────────────────────────

  /// Switches to another identity — IMMEDIATELY via IPC or in-process.
  Future<void> switchIdentity(Identity identity) async {
    debugPrint('[switchIdentity] → ${identity.displayName} '
        'nodeIdHex=${identity.nodeIdHex?.substring(0, 8) ?? "NULL"}');
    // S362: an identity that did not yet exist at start (newly
    // created or restored from the registry) would have no
    // media key here and its attachments would stay invisible.
    // `register` is idempotent, the run costs one HKDF per identity.
    await _mediaDepositRegister();
    if (_ipcClient != null && identity.nodeIdHex != null) {
      final ok = await _ipcClient!.switchIdentity(identity.nodeIdHex!);
      debugPrint('[switchIdentity] IPC result=$ok '
          'service.nodeIdHex=${_ipcClient!.nodeIdHex.substring(0, 8)}');
      if (ok) {
        IdentityManager().setActiveIdentity(identity);
        notifyListeners();
        _scheduleSkinPrecache(identity.skinId);
        // §7.1 LD-2 / §7.5: these lists are per-identity daemon state — a
        // switch without this would keep showing the PREVIOUS identity's
        // pending requests until the next live event happened to refresh.
        unawaited(refreshPendingSecurityRequests());
        return;
      }
      debugPrint('[switchIdentity] WARNING: IPC switch FAILED for '
          '${identity.displayName} — service stays on previous identity!');
    }

    // In-process: switch to the right service
    if (_inProcessServices.isNotEmpty && identity.nodeIdHex != null) {
      final service = _inProcessServices[identity.nodeIdHex!];
      if (service != null) {
        _service = service;
        debugPrint('[switchIdentity] in-process OK: ${identity.displayName}');
        IdentityManager().setActiveIdentity(identity);
        notifyListeners();
        _scheduleSkinPrecache(identity.skinId);
        unawaited(refreshPendingSecurityRequests());
        return;
      }
      debugPrint('[switchIdentity] WARNING: in-process switch FAILED — '
          'nodeIdHex ${identity.nodeIdHex!.substring(0, 8)} not in '
          '[${_inProcessServices.keys.map((k) => k.substring(0, 8)).join(", ")}]');
    }

    debugPrint('[switchIdentity] FALLTHROUGH: both IPC and in-process switch '
        'failed — NOT persisting to avoid wrong-identity-key corruption');
    return;
  }

  /// Schedules a [precacheImage] call for the hero asset of the skin identified
  /// by [skinId] after the current frame completes.  Using a post-frame callback
  /// ensures that [navigatorKey.currentContext] is attached (the Navigator is
  /// part of [MaterialApp] which rebuilds after [notifyListeners]).
  void _scheduleSkinPrecache(String? skinId) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = navigatorKey.currentContext;
      if (ctx == null) return;
      _precacheSkinHero(ctx, Skins.byId(skinId));
    });
  }

  /// Preloads the hero [AssetImage] for [skin] into Flutter's image cache so
  /// that the first paint after a skin switch does not stall on I/O.
  /// Failures are non-fatal — the [SkinBackgroundImage] fallback gradient
  /// renders correctly without the cached asset.
  Future<void> _precacheSkinHero(BuildContext context, Skin skin) async {
    final path = skin.heroAssetPath;
    if (path == null) return;
    try {
      await precacheImage(AssetImage(path), context);
    } catch (e) {
      debugPrint('[skin] precacheImage failed for $path: $e');
    }
  }

  /// The app icon badge and the message notifications on Android, derived
  /// from the unread counts of EVERY in-process identity (#U3 — one icon,
  /// one number; S410 E1 — a badge only while something is unread, see
  /// `android_badge.dart`).
  ///
  /// iOS since S420 (IB-1): the same derivation over the same channel
  /// (`AppDelegate.swift` answers `updateBadge`: the number on the icon, and
  /// at 0 the delivered Cleona notifications go). Until S420 nothing on iOS
  /// ever set the icon back — a number a wake-up had set stayed.
  ///
  /// The result is a function of [_inProcessServices]. It is therefore
  /// recomputed on both kinds of change: a member's count changes (its
  /// `onBadgeCountChanged`, wired in [_wireServiceCallbacks]) and the
  /// membership changes ([_inProcessServiceAdd], [_inProcessServiceRemove])
  /// — the counterpart of `TrayStatus.registerIdentity`/`unregisterIdentity`
  /// in the daemon. Until S410-F the membership change was missing: a
  /// deleted identity's unread items stayed in the badge, and its
  /// notifications stayed on screen.
  ///
  /// Not before the start has put every identity in ([_isInitialized]):
  /// a sum over part of the identities would cancel the notifications of
  /// the ones not yet started. The start computes it once at its end.
  void _updateAndroidBadge() {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    if (!_isInitialized) return;
    final badge = AndroidBadge.of(
        _inProcessServices.values.map((svc) => svc.conversations));
    const channel = MethodChannel('chat.cleona/notification');
    channel.invokeMethod('updateBadge', badge.toArguments());
  }

  /// An identity's service joins the process. The one place where
  /// [_inProcessServices] gains a member (apart from the map literal).
  void _inProcessServiceAdd(String nodeIdHex, CleonaService service) {
    _takeForegroundState(service);
    _inProcessServices[nodeIdHex] = service;
    _updateAndroidBadge();
    _calendar?.identityAdded(service); // null during the start loop
    _localCalDav?.identityAdded(calDavIdentityOf(service));
  }

  /// Stops the app process's local CalDAV server (Android) — when the last
  /// identity left, at `dispose`, and before a new start builds it again.
  Future<void> _localCalDavStop() async {
    final hosting = _localCalDav;
    _localCalDav = null;
    await hosting?.stop();
  }

  /// Stops reminders and calendar sync of this process (§18.1.6, §18.2) —
  /// at `dispose` and when the last identity left; a new start builds them
  /// again.
  void _calendarStop() {
    _calendar?.dispose();
    _calendar = null;
  }

  /// The calendar screen is shown or closed: foreground sync cadence of
  /// §18.2 while it is open and the app is in front (the desktop GUI says
  /// the same to the daemon over IPC).
  void calendarSyncForeground(bool open) => _calendar?.calendarOpen(open);

  /// The foreground state the L5 gate of a joining [service] sees (§22.8).
  /// A service starts at "resumed" (`CleonaService._isAppResumed`), and
  /// [didChangeAppLifecycleState] only reaches the services already in
  /// [_inProcessServices] — one that joins after the last life-cycle message
  /// kept "resumed" whatever the app's state, e.g. after iOS started the app
  /// straight into the background (S422). Without a message yet (null) the
  /// next one reaches it through the map.
  void _takeForegroundState(CleonaService service) {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle == null) return;
    service.setAppResumed(lifecycle == AppLifecycleState.resumed,
        triggerNodeHarvest: false);
  }

  /// An identity's service leaves the process (deleted here or from another
  /// own device). The one place where [_inProcessServices] loses a member
  /// while the app runs; `dispose` clears it as a whole and leaves the
  /// notifications standing on purpose.
  ///
  /// The steps both deletion paths share, in their order: out of the map
  /// (and the badge recomputed over the remaining ones), stop, and
  /// UNREGISTER THE MAILBOX OF THIS IDENTITY (S387) — without that the host
  /// would keep delivering to a stopped service. The last mailbox leaving
  /// stops the whole host (`_hostStop`, S448 O-1, `onLastMailboxLeft`).
  Future<CleonaService?> _inProcessServiceRemove(String nodeIdHex) async {
    final service = _inProcessServices.remove(nodeIdHex);
    _updateAndroidBadge();
    if (service != null) {
      _calendar?.identityRemoved(service);
      _localCalDav?.identityRemoved(nodeIdHex);
      await service.stop();
    }
    _inProcessContexts.remove(nodeIdHex);
    final host = _host;
    if (host != null && service != null) {
      serviceDeregister(host, service, report: debugPrint);
    }
    // The update carrier and the offer's source do not stay at a stopped
    // service (S449).
    if (service != null) _updateCarrierLeft(service);
    return service;
  }

  /// THE ONE RULE OF THE UPDATE CARRIER (S449) — the same as in the daemon
  /// (`service_daemon.dart` `_updateCarrierBind`): ONE service per process
  /// carries the update (`attachUpdateToService`), and the offer collects and
  /// installs at exactly that one (`UpdateOffer.sourceMoved`). Both move
  /// together when the host starts and when the carrying identity leaves
  /// while others run ([_updateCarrierLeft]). Until S449 `_updateOffer` kept
  /// the first reporter for the life of the app: after "zero identities" and
  /// a new setup in the same process, or after the carrying identity was
  /// deleted, the source was a stopped service — nothing was collected, and
  /// a click installed nothing.
  ///
  /// [momentBound]: the running [host] carried the update already, so its
  /// moment "new neighbour" is chained once; a second chain would ask the
  /// manifest twice per new neighbour (working rule 5). The moment function
  /// asks every running service, so the existing chain stays.
  void _updateCarrierBind(Host host, CleonaService service,
      {required bool momentBound}) {
    final neighbours = host.onNewNeighbours;
    attachUpdateToService(host, service,
        moment: (m) => _updateManifestAsk(moment: m),
        report: CLogger.get('mycelium', profileDir: service.profileDir).info);
    if (momentBound) host.onNewNeighbours = neighbours;
    _updateOffer.sourceMoved(service);
  }

  /// [service] left ([_inProcessServiceRemove], after its mailbox is
  /// deregistered). Was it the carrier, its collection ends with it — it
  /// would write into a profile folder that falls next (§21.4.1) — and the
  /// carrier with the source goes to the next running service, or the source
  /// is free when none runs (the last mailbox left, the host stops; the next
  /// host start binds one).
  void _updateCarrierLeft(CleonaService service) {
    if (!identical(_updateOffer.source, service)) return;
    service.updateCarrier?.fetchAbort();
    final host = _host;
    final next = _inProcessServices.values.firstOrNull;
    if (host == null || next == null) {
      _updateOffer.sourceMoved(null);
      return;
    }
    _updateCarrierBind(host, next, momentBound: true);
  }

  /// S398-W4 — the two surface holders that had no feeder.
  ///
  /// * `ArchiveRetrievalState` (§21.6): the tile is tappable only while a
  ///   `sender` is installed. The sender reads `_service` at CALL time, so
  ///   an identity switch or a reconnect needs no re-install, and a dropped
  ///   connection (`_service == null`) answers `unavailable` instead of
  ///   leaving a ring spinning.
  /// * `TransferProgressState` (§22.5.1): the running lane 2/3 transfer.
  ///
  /// The same for both surfaces: [ICleonaService] carries the callbacks for
  /// the in-process service (Android/iOS) and for the IPC client (desktop).
  void _wireSurfaceHolders(ICleonaService service) {
    ArchiveRetrievalState.instance.sender = (messageId) async {
      final s = _service;
      if (s == null) return ArchiveRetrievalStart.unavailable;
      return (await s.requestArchiveRetrieval(messageId)).start;
    };
    service.onArchiveRetrieveProgress = (messageId, sent, total) {
      if (!identical(service, _service)) return;
      ArchiveRetrievalState.instance.reportProgress(messageId, sent, total);
    };
    // The tier-2 preview (§21.6, S407-VORSCHAU), asked when a tile draws.
    // Reads `_service` at call time, like the sender above.
    ArchivePreviewCache.instance.loader = (messageId) async {
      final s = _service;
      if (s == null) return null;
      return s.getArchivePreview(messageId);
    };
    service.onArchiveRetrieveDone = (messageId, ok) {
      ArchiveRetrievalState.instance.finish(messageId);
      if (identical(service, _service)) notifyListeners();
    };
    // Keyed by message id, so a background identity's transfer cannot land
    // in the active identity's bubbles — no identity filter needed.
    // S436 F2: the parts count of the same report is the record the service
    // (or the IPC client) wrote just before calling — no second callback.
    // S436 F2-a measurement (local log only, next to the service's
    // `[E2E media-progress]` line): whether the surface was handed the
    // report and keeps it — once per phase and per tenth of a transfer.
    final log = CLogger.get('surface',
        profileDir: service is CleonaService
            ? service.profileDir
            : AppPaths.dataDir);
    final traced = <String, (TransferPhase, int)>{};
    service.onMediaTransferProgress = (conversationId, messageId, phase, percent) {
      final rec = service.mediaTransferProgressOf(messageId);
      final counted = rec != null && rec.phase == phase;
      TransferProgressState.instance.report(messageId, phase, percent,
          done: counted ? rec.done : 0, total: counted ? rec.total : 0);
      final last = traced[messageId];
      if (last == null || last.$1 != phase || last.$2 ~/ 10 != percent ~/ 10) {
        traced.remove(messageId);
        traced[messageId] = (phase, percent);
        while (traced.length > TransferProgressState.atMost) {
          traced.remove(traced.keys.first);
        }
        final shown = TransferProgressState.instance.of(messageId);
        log.info('[E2E media-progress-ui] '
            'msgId=${messageId.length > 8 ? messageId.substring(0, 8) : messageId} '
            'phase=${phase.wireName} percent=$percent '
            'parts=${counted ? '${rec.done}/${rec.total}' : '-'} '
            'held=${shown != null} '
            'active=${identical(service, _service)}');
      }
    };
  }

  /// Wires standard callbacks on a CleonaService (avoids duplication).
  void _wireServiceCallbacks(CleonaService service) {
    // The words of an invitation notification (S407 G-2) in the language
    // chosen in the app; before it is known, the system's.
    service.notificationWords = (key) =>
        _appLocale?.get(key) ?? trayTranslate(key, trayLocaleCode());
    service.onStateChanged = () {
      _guiAdopt();
      _pendingNotifyCause = 'state changed';
      notifyListeners();
      if (identical(service, _service)) _pendingRotationApprovalsRecheck();
    };
    service.onNewMessage = (convId, msg) {
      // S451 A-6 measurement: ids only (8 hex), never a text.
      String short(String s) => s.length > 8 ? s.substring(0, 8) : s;
      _pendingNotifyCause = 'new message ${short(convId)}/${short(msg.id)}';
      notifyListeners();
    };
    service.onContactRequestReceived = (nodeId, name) => notifyListeners();
    service.onContactAccepted = (nodeId) => notifyListeners();
    service.onIncomingCall =
        (call) => _showIncomingCallScreen(call, owner: service);
    service.onCallEnded = _onCallEnded;
    service.onCallAccepted = (_) => notifyListeners();
    service.onCallRejected = _onCallRejected;
    service.onCallUnavailable = _onCallUnavailable;
    // P-12: the host hooks onto the remote deletion. NOT in the stack of the
    // frame that brought the report — `onIdentityDeletedRemotely`
    // is called synchronously from within `_handleTwinIdentityDeleted`, and
    // the body stops exactly the service whose receive path still lies on the
    // stack. `Future(…)` puts the work at the END of the
    // event queue (not `Future.microtask`, which would still run into the
    // current continuation).
    service.onIdentityDeletedRemotely = (id) {
      unawaited(Future(() => _identityFernDeleted(id)));
    };
    // §13.7: an identity the derivation run found or the user named — its
    // service and mailbox start here (the daemon does the same,
    // `service_daemon.dart` `_startRecoveredIdentity`).
    service.onIdentityFound = _startFoundIdentity;
    service.onJuryRequestReceived = (_) => notifyListeners();
    service.onIncomingGroupCall =
        (call) => _showIncomingGroupCallScreen(call, owner: service);
    service.onGroupCallStarted = (_) => notifyListeners();
    service.onGroupCallEnded = (_) => notifyListeners();

    // §7.1 LD-2 / §7.5: in-process mode wires one [CleonaService] per
    // identity (unlike IPC, which only ever forwards events for whichever
    // identity is currently switched-to server-side — see
    // `IpcClient._handleEvent`'s identityId filter). `_pendingPairRequests` /
    // `_pendingRotationApprovals` are refreshed from `_service` (the ACTIVE
    // identity) elsewhere, so acting on an event from a BACKGROUND identity's
    // `service` here would refresh/act against the wrong identity's request.
    // Mirror the IPC behaviour instead: silently drop events for identities
    // that are not currently active. A background identity's request is not
    // lost — it stays queryable via `getPendingPairRequests()` /
    // `getPendingRotationApprovals()` once the user switches to it.
    service.onRotationApprovalRequest =
        (hashHex, requesterHex, kind, newDeviceNodeIds) {
      if (!identical(service, _service)) return;
      unawaited(_handleRotationApprovalRequest(
          hashHex, requesterHex, kind, newDeviceNodeIds));
    };
    service.onRotationCoAuthWarning =
        (contactHex, displayName, tokensPresent, tokensRequired) {
      if (!identical(service, _service)) return;
      _handleRotationCoAuthWarning(
          contactHex, displayName, tokensPresent, tokensRequired);
    };
    // S360: the same gap as on the IPC path next to it. Same
    // background identity lock as the neighbours — an event of a
    // NON-active identity does not belong in the banners of the active one.
    service.onContactIdentityRotated =
        (contactHex, displayName, wasVerified) {
      if (!identical(service, _service)) return;
      _handleContactIdentityRotated(contactHex, displayName, wasVerified);
    };
    service.onRotationRejectionAlert = (contactHex, displayName) {
      if (!identical(service, _service)) return;
      _handleRotationRejectionAlert(contactHex, displayName);
    };
    service.onContactKeyFork = (contactHex, displayName) {
      if (!identical(service, _service)) return;
      _handleContactKeyFork(contactHex, displayName);
    };
    // S398-W4: archive retrieval (§21.6) and transfer progress (§22.5.1).
    _wireSurfaceHolders(service);

    // §19.6: a newer signed manifest was verified (any newer version, not
    // only hard-blocking ones) and — if it carries a DHT binary tag — the
    // in-network binary-distribution availability has already been checked.
    // Store both so the UI can offer the in-network path alongside the
    // external downloadUrl. See [_availableUpdateManifest].
    service.onUpdateAvailable = (manifest, inNetworkAvailable) {
      // S387: collecting begins without user action — the offer
      // decides whether (newer target, or the same one without a result).
      _updateOffer.onManifest(service, manifest, inNetworkAvailable);
      final prev = _availableUpdateManifest;
      if (prev != null &&
          !UpdateChecker().isNewer(manifest.version, prev.version)) {
        return;
      }
      _availableUpdateManifest = manifest;
      _availableUpdateInNetwork = inNetworkAvailable;
      _availableUpdateSourceService = service;
      _updateBannerDismissed = false;
      notifyListeners();
    };
    // S387: collecting happens automatically, installing ONLY after the click
    // ([applyUpdate]). Here stood `if (state == ready) applyUpdate();` —
    // right as long as `ready` only came after the download click.
    service.onUpdateStateChanged = (state, progress) {
      _updateOffer.onState(service, state);
      if (!identical(_updateOffer.source, service)) return;
      _updateState = state;
      _updateProgress = progress;
      notifyListeners();
    };

    // V2.3: video engine factory of the in-process service (Android, iOS).
    // On the desktop the service lives in the daemon; there the engine is
    // built by this window's video host (`_desktopVideoHost`, S461 V-2),
    // because camera, codec and texture belong to the window process.
    service.createVideoEngine = (sharedSecret, onFrame) =>
        _createVideoEngine(sharedSecret, onFrame);

    // S442 GV-2: the group receiver's textures reach the group call tiles.
    // Until S442 nobody subscribed, and every tile stayed at its avatar.
    service.onGroupVideoTexture = (senderHex, textureId) {
      if (!identical(_service, service)) return;
      groupVideoTextureChanged(senderHex, textureId);
    };

    // S442 V-3 (owner E-13): on iOS and macOS only the app can register the
    // Flutter texture the remote picture is drawn into; every video session
    // of this process asks for one through this registrar. Android's backend
    // registers its own (MainActivity.kt).
    _installVideoTextureRegistrar();

    // V3.2 / §10.4 stage 7: CallKit (iOS) and the self-managed
    // ConnectionService (Android). Constructed here rather than inside
    // CallService because the MethodChannel implementation pulls in dart:ui,
    // which would break `dart compile exe lib/service_daemon.dart`. The daemon
    // keeps the no-op, which is correct there: it has no system call UI.
    service.callIntegration = MethodChannelCallIntegration();

    // §10.4 "Session behaviour" (V1.10, S367): AudioFocus / interruption
    // handling + earpiece-only proximity monitoring. Android
    // (MainActivity.kt + CleonaForegroundService.kt) and iOS
    // (SessionBehaviourHandler.swift) are the only platforms with a native
    // handler on `chat.cleona/session_behaviour` (measured: no macOS/Linux/
    // Windows counterpart exists) — wiring it unconditionally would throw
    // MissingPluginException out of CallService's unawaited
    // onRequestAudioFocus/onAbandonAudioFocus calls on those platforms.
    if (Platform.isAndroid || Platform.isIOS) {
      SessionBehaviourChannel.ensureHandlerInstalled();
      SessionBehaviourChannel.onInterruption = (event, endInfo) {
        service.feedVoiceInterruptionEvent(event);
      };
      service.onRequestAudioFocus = SessionBehaviourChannel.requestAudioFocus;
      service.onAbandonAudioFocus = SessionBehaviourChannel.abandonAudioFocus;
      service.onSetProximityMonitoring = (enabled) {
        SessionBehaviourChannel.setProximityMonitoring(enabled);
      };
    }

    service.onVideoUnavailable = (reason) {
      debugPrint('[video] $reason');
    };

    // Badge count (Android, and iOS since S420 IB-1): sum across ALL
    // identities, not just the one that fired. The system Launcher-Badge is
    // a single number per app, so the last-writer-wins per-identity callback
    // (#U3) showed only the firing identity's count and lost the others.
    //
    // Only while the service is a member: `startService` reports its
    // loaded count BEFORE the service is put into the map (that is done
    // by [_inProcessServiceAdd], which recomputes), and a removed,
    // stopped service must not bring its count back.
    if (Platform.isAndroid || Platform.isIOS) {
      service.onBadgeCountChanged = (_) {
        if (_inProcessServices.containsValue(service)) {
          _updateAndroidBadge();
        }
      };
    }

    // Android: inject platform-specific callbacks
    if (Platform.isAndroid) {
      service.setPlatformAudioDecoder(_androidDecodeToWav);

      // Notification: post system notification for incoming messages
      // `identity`: the posting identity, so a tap opens the conversation
      // in it (§22.8, D-125 (3)).
      service.onPostNotificationAndroid = (title, body, convId) async {
        const channel = MethodChannel('chat.cleona/notification');
        await channel.invokeMethod('postNotification', {
          'title': title,
          'body': body,
          'conversationId': convId,
          'identity': service.nodeIdHex,
          // §22.8, D-125: the channel rings only while the app does not.
          'silent': !service.notificationSoundBySystem,
        });
      };

      // Cancel notification when conversation is read
      service.onCancelNotificationAndroid = (convId) {
        const channel = MethodChannel('chat.cleona/notification');
        channel.invokeMethod('cancelNotification', {'conversationId': convId});
      };

      // §22.8 "A reaction" (S437 E-4 K-3): the conversation's own reaction
      // notification beside its message notification — one line per
      // reaction not yet seen (`MainActivity.kt` `postReactionNotification`).
      // With "notification without content" every line reads the same
      // "New message", so only the newest is shown.
      service.onReactionNotification = (u) {
        const channel = MethodChannel('chat.cleona/notification');
        if (u.lines.isEmpty) {
          unawaited(channel.invokeMethod('cancelReactionNotification',
              {'conversationId': u.conversationId}).catchError((Object _) => null));
          return;
        }
        if (u.added == null && u.removed == null) return;
        final shown = service.notificationWithoutContent
            ? [u.lines.last]
            : u.lines;
        unawaited(channel.invokeMethod('postReactionNotification', {
          'conversationId': u.conversationId,
          'identity': service.nodeIdHex,
          'title': u.lines.last.title,
          'lines': [
            for (final l in shown) {'title': l.title, 'body': l.body},
          ],
          // §22.8, D-125: rings only when it alerts and the system
          // notification carries the sound; a removal or a line within
          // L4's 2 s is silent (E-1, E-3).
          'silent': !u.bySystem,
        }).catchError((Object _) => null));
      };

      // Sound playback via platform channel
      service.notificationSound.onPlaySoundAndroid =
          (filename, notification) async {
        const channel = MethodChannel('chat.cleona/notification');
        await channel.invokeMethod('playSound', {
          'asset': 'assets/sounds/$filename',
          'notification': notification,
        });
      };
      service.notificationSound.onStartLoopSoundAndroid = (asset) async {
        const channel = MethodChannel('chat.cleona/notification');
        await channel.invokeMethod('startLoopSound', {'asset': asset});
      };
      service.notificationSound.onStopSoundAndroid = () async {
        const channel = MethodChannel('chat.cleona/notification');
        await channel.invokeMethod('stopSound');
      };

      // Vibration via platform channel
      service.notificationSound.onVibrateAndroid = (durationMs) async {
        const channel = MethodChannel('chat.cleona/vibration');
        await channel.invokeMethod('vibrate', {'duration': durationMs});
      };

      // Ringer state for the screenshot click (S412, owner A).
      service.notificationSound.onRingerSilentAndroid = () async {
        const channel = MethodChannel('chat.cleona/notification');
        return await channel.invokeMethod<bool>('ringerSilent') ?? true;
      };

      service.onSetCallAudioModeAndroid = (speaker) {
        const channel = MethodChannel('chat.cleona/notification');
        channel.invokeMethod('setCallAudioMode', {'speaker': speaker});
      };
      service.onResetCallAudioModeAndroid = () {
        const channel = MethodChannel('chat.cleona/notification');
        channel.invokeMethod('resetCallAudioMode');
      };

      service.onPostCallNotificationAndroid = (callerName, callId) {
        const channel = MethodChannel('chat.cleona/notification');
        channel.invokeMethod('showIncomingCall', {
          'callerName': callerName,
          'callId': callId,
        });
      };
      service.onCancelCallNotificationAndroid = () {
        const channel = MethodChannel('chat.cleona/notification');
        channel.invokeMethod('cancelIncomingCall');
      };
    }

    // iOS (§22.8 "The same on every platform", S422 N-1): the notification
    // the service formed in `_postSystemNotification` goes to
    // UNUserNotificationCenter (`AppDelegate.swift`) — one per conversation,
    // a later one replaces it, as on Android. The text comes from the
    // service only (the "notification without content" setting applies
    // there); the badge stays with `updateBadge`.
    if (Platform.isIOS) {
      // The one iOS receiver, shared with the cold start of the background
      // wake-up (D-124).
      service.onPostNotificationIos =
          IosBackgroundFetch.systemNotificationReceiver(service);
      service.onCancelNotificationIos = (convId) {
        const channel = MethodChannel('chat.cleona/notification');
        unawaited(channel
            .invokeMethod('cancelNotification', {'conversationId': convId})
            .catchError((Object _) => null));
      };
      // §22.8 "A reaction" (S437 E-4 K-3): one notification per reaction,
      // stacked with the conversation — shared with the cold start of the
      // background wake-up.
      service.onReactionNotification =
          IosBackgroundFetch.reactionNotificationReceiver(service);
      // Vibration over the same channel as Android's message vibration
      // (S422 N-3): answered by `AppDelegate.swift` with the system's
      // vibration. The sound (S422 T-1): the `.caf` beside each Ogg file,
      // played by `AppDelegate.swift` as a system sound.
      service.notificationSound.onVibrateAndroid = (durationMs) async {
        const channel = MethodChannel('chat.cleona/notification');
        await channel.invokeMethod('vibrate', {'duration': durationMs});
      };
      service.notificationSound.onPlaySoundIos = (filename) async {
        const channel = MethodChannel('chat.cleona/notification');
        await channel.invokeMethod('playSound', {'asset': 'assets/sounds/$filename'});
      };
    }
  }

  /// The Runner's texture registrar for the remote picture: iOS and macOS
  /// (S442 V-3), Linux and Windows (S461 V-3/V-4). Android's backend
  /// registers its own texture (MainActivity.kt).
  static void _installVideoTextureRegistrar() {
    if (Platform.isIOS ||
        Platform.isMacOS ||
        Platform.isLinux ||
        Platform.isWindows) {
      VideoPipeline.textureRegistrar ??= ChannelVideoTextureRegistrar();
    }
  }

  /// The desktop window's video host (S461 V-2, N-1): the daemon carries the
  /// call, this window carries camera, codec and picture. The engine is the
  /// same as in-process ([_createVideoEngine], which wires the remote
  /// texture); the group receiver reports its textures to the group tiles.
  IpcVideoHost _desktopVideoHost() {
    _installVideoTextureRegistrar();
    // S461 V-7: the lab picture switch lies in the device directory this
    // window shares with its daemon (`video_lab_picture.dart`).
    if (Platform.isLinux) VideoLabPicture.deviceDir = _baseDir;
    return IpcVideoHost(
      createEngine: _createVideoEngine,
      createGroupReceiver: () =>
          GroupVideoReceiver(profileDir: _baseDir)
            ..onPeerTexture = groupVideoTextureChanged,
      profileDir: _baseDir,
    );
  }

  /// V2.3: constructs the [VideoEngine] behind [CleonaService.createVideoEngine].
  /// No dart:ui, no Isolate, no pixel conversions — the native backend
  /// (VideoPipeline V0.3) handles capture, H.264 encode/decode, and renders
  /// into a texture that Flutter's Texture widget displays directly (I10).
  dynamic _createVideoEngine(
      Uint8List sharedSecret, void Function(Uint8List) onFrame) {
    // A-5: pass profileDir through, otherwise the VideoEngine logs into no
    // log file (see VideoEngine constructor). `_baseDir` is the same
    // directory that is already used above as profileDir.
    final engine =
        VideoEngine(sharedSecret: sharedSecret, profileDir: _baseDir);
    engine.onVideoFrame = onFrame;

    engine.onVideoShutdown = (reason, detail) {
      debugPrint('[video] shutdown: $detail');
      onRemoteVideoTextureChanged?.call(null);
    };

    engine.onCaptureStop = () {
      onRemoteVideoTextureChanged?.call(null);
    };

    // BUILD, DO NOT START (S399, O-3). The call service starts the engine
    // after hooking `onVideoShutdown`; started here, a rate that is already
    // unachievable at open fired its shutdown before that hook existed and
    // the peer was never told why there is no picture (§17.5).
    engine.onStarted = (ok) {
      if (!ok) {
        debugPrint('[video] VideoEngine.start() failed — audio-only');
        return;
      }
      onRemoteVideoTextureChanged?.call(engine.textureId);
    };

    return engine;
  }

  /// Decode audio to WAV via Android MediaCodec MethodChannel.
  static Future<Uint8List?> _androidDecodeToWav(String inputPath, String outputPath) async {
    try {
      const channel = MethodChannel('chat.cleona/audio');
      debugPrint('[audio-decode] decodeToWav: $inputPath → $outputPath');
      final success = await channel.invokeMethod<bool>('decodeToWav', {
        'inputPath': inputPath,
        'outputPath': outputPath,
      });
      if (success != true) {
        debugPrint('[audio-decode] MediaCodec returned false');
        return null;
      }
      final file = File(outputPath);
      if (!file.existsSync()) {
        debugPrint('[audio-decode] Output file does not exist: $outputPath');
        return null;
      }
      final bytes = await file.readAsBytes();
      debugPrint('[audio-decode] Success: ${bytes.length} bytes WAV');
      return bytes;
    } catch (e) {
      debugPrint('[audio-decode] Error: $e');
      return null;
    }
  }

  /// Removes an identity at runtime (Android in-process).
  Future<bool> deleteIdentityAndroid(String nodeIdHex) async {
    if (_inProcessServices.length <= 1) return false;

    // Out of the map, badge, stop, mailbox (S387, S410-F).
    final service = await _inProcessServiceRemove(nodeIdHex);

    // Switch _service if we just deleted the active one
    if (_service == service && _inProcessServices.isNotEmpty) {
      _service = _inProcessServices.values.first;
      final mgr = IdentityManager();
      final identities = mgr.loadIdentities();
      final firstId = identities.firstOrNull;
      if (firstId != null) {
        mgr.setActiveIdentity(firstId);
      }
    }

    notifyListeners();
    return true;
  }

  /// Desktop (S466 L-IDGONE): the daemon removed [removedId] — deleted by
  /// another IPC client or on another own device (Type 17, §14.7). If the
  /// window showed it, it shows the identity the daemon moved its
  /// connection to ([nowShownId]); otherwise only the identity list
  /// changed.
  ///
  /// The window's own deletion ([deleteIdentity]) hears the event too,
  /// before its answer: the switch below goes to the same identity the
  /// daemon already shows (`switch_active` to it is answered as any other),
  /// so the two paths do not pull against each other.
  Future<void> _identityRemovedByDaemon(
      String removedId, String? nowShownId) async {
    final mgr = IdentityManager();
    final shown = mgr.getActiveIdentity();
    final showedRemoved = nowShownId != null ||
        shown == null ||
        shown.nodeIdHex == removedId;
    if (!showedRemoved) {
      notifyListeners();
      return;
    }
    final targetId = nowShownId ?? _ipcClient?.activeIdentityId;
    final List<Identity> identities;
    try {
      identities = mgr.loadIdentities();
    } catch (e) {
      debugPrint('[identityRemoved] identities not readable ($e)');
      notifyListeners();
      return;
    }
    final alive = identities.where((i) => i.nodeIdHex != removedId);
    final target = alive.where((i) => i.nodeIdHex == targetId).firstOrNull ??
        alive.firstOrNull;
    if (target == null) {
      notifyListeners();
      return;
    }
    debugPrint('[identityRemoved] $removedId removed — '
        'the window shows ${target.nodeIdHex}');
    await switchIdentity(target);
  }

  /// Deletes an identity — works on both Linux (IPC) and Android (in-process).
  /// Stops the running service, unregisters from node, deletes from disk.
  Future<bool> deleteIdentity(Identity identity) async {
    final nodeIdHex = identity.nodeIdHex;
    if (nodeIdHex == null) return false;

    // Linux: delegate to daemon via IPC
    if (_ipcClient != null) {
      final ok = await _ipcClient!.deleteIdentity(nodeIdHex);
      if (ok) {
        deleteIdentityOfHost(IdentityManager(), identity.id, debugPrint);
        final remaining = IdentityManager().loadIdentities();
        if (remaining.isNotEmpty) {
          IdentityManager().setActiveIdentity(remaining.first);
        }
        notifyListeners();
        return true;
      }
      return false;
    }

    // Android: in-process — broadcast IDENTITY_DELETED before cleanup
    if (_inProcessServices.isNotEmpty) {
      final svc = _inProcessServices[nodeIdHex];
      if (svc != null) {
        try {
          await svc.broadcastIdentityDeleted().timeout(const Duration(seconds: 15));
        } catch (_) {}
      }
      await CLogger.retireProfileSettled(identity.profileDir);
      deleteIdentityOfHost(IdentityManager(), identity.id, debugPrint);
      return deleteIdentityAndroid(nodeIdHex);
    }

    // Fallback (no daemon, no node): just delete from disk
    deleteIdentityOfHost(IdentityManager(), identity.id, debugPrint);
    final remaining = IdentityManager().loadIdentities();
    if (remaining.isNotEmpty) {
      await switchIdentity(remaining.first);
    }
    return true;
  }

  /// In-process (Android, iOS): starts an identity the derivation run found
  /// or the user named (§13.7, `CleonaService.onIdentityFound`). The record
  /// is already in the device database (`createIdentityAtIndex`).
  Future<void> _startFoundIdentity(Identity identity) async {
    final host = _host;
    if (host == null) return;
    final mgr = IdentityManager();
    final ctx = await IdentityContext.createFromIdentity(
      identity: identity,
      baseDir: _baseDir,
      masterSeed: mgr.loadMasterSeed(),
    );
    final ids = mgr.loadIdentities();
    for (final id in ids) {
      if (id.id == identity.id) {
        id.nodeIdHex = ctx.userIdHex;
        break;
      }
    }
    mgr.saveIdentities(ids);
    _inProcessContexts[ctx.userIdHex] = ctx;
    final service = CleonaService(
      identity: ctx,
      displayName: identity.displayName,
      port: host.port,
    );
    if (_sessionReducedMode) service.reducedMode = true;
    _wireServiceCallbacks(service);
    await service.startService();
    // CATCH UP THE MAILBOX (S387) — otherwise this identity would have no
    // network, and that silently. First the service, then the connection:
    // the connection collects immediately.
    serviceRegister(host, service);
    planeDRegister(host, service);
    _inProcessServiceAdd(ctx.userIdHex, service);
    debugPrint('[main] Identity run (§13.7): identity at index '
        '${identity.hdIndex} started in-process');
    notifyListeners();
  }

  /// The one way to open a conversation from outside the lists: a tapped
  /// system notification ([runPendingNotificationOpen], §22.8) and the test
  /// action `open_chat`. Switches to [identityId] first when it is given and
  /// not the active identity.
  Future<void> openConversation(String convId, {String? identityId}) async {
    if (_service == null) return;
    // `switch_active` on the IPC server is scoped to the caller's connection,
    // so an IPC client that switched identity cannot implicitly drive the GUI's
    // view. If `identityId` is supplied and differs from the GUI's active
    // identity, switch first so `_service.conversations[convId]` resolves.
    //
    // `identityId` may be either the identityId (UUID) or the
    // nodeIdHex — historically tests pass the identity UUID (returned
    // by listIdentities), but the lookup also has to support nodeIdHex
    // for callers that fetch via getState. Match against both.
    if (identityId != null) {
      final active = IdentityManager().getActiveIdentity();
      final activeMatches = active != null &&
          (active.nodeIdHex == identityId || active.id == identityId);
      if (!activeMatches) {
        final match = IdentityManager()
            .loadIdentities()
            .where((i) => i.nodeIdHex == identityId || i.id == identityId)
            .toList();
        if (match.isNotEmpty) {
          await switchIdentity(match.first);
        }
      }
    }
    // B-33: the conversation may not be in the GUI's IpcClient cache yet
    // (a just-arrived message whose new_message event hasn't landed, or a
    // debounced refreshState). Kick an immediate refresh and poll briefly
    // rather than silently giving up — otherwise ChatScreen never opens
    // and the receiver "sees nothing".
    var conv = _service?.conversations[convId];
    if (conv == null) {
      unawaited(_ipcClient?.refreshState() ?? Future<void>.value());
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (conv == null && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        conv = _service?.conversations[convId];
      }
    }
    final resolved = conv;
    final service = _service;
    if (resolved == null || service == null) return;
    final navState = navigatorKey.currentState;
    if (navState == null) return;
    navState.push(MaterialPageRoute(
      builder: (_) => ChangeNotifierProvider.value(
        value: this,
        child: systemChannelPage(service, convId, resolved.displayName) ??
            ChatScreen(
              conversationId: convId,
              displayName: resolved.displayName,
              isGroup: resolved.isGroup,
              isChannel: resolved.isChannel,
            ),
      ),
    ));
  }

  Future<void> _handleGuiAction(Map<String, dynamic> data) async {
    final action = data['action'] as String?;
    if (action == null) return;
    final nav = navigatorKey.currentState;
    if (nav == null) {
      debugPrint('[gui_action] $action DROPPED: navigatorKey.currentState=null');
      return;
    }

    switch (action) {
      case 'open_identity_detail':
        final idParam = data['identityId'] as String?;
        final identity = idParam != null
            ? IdentityManager().loadIdentities().firstWhereOrNull(
                (i) => i.nodeIdHex == idParam || i.id == idParam)
            : IdentityManager().getActiveIdentity();
        if (identity == null) {
          debugPrint('[gui_action] open_identity_detail DROPPED: '
              'identity=null (idParam=$idParam, '
              'identityCount=${IdentityManager().loadIdentities().length})');
          break;
        }
        if (_service == null) {
          debugPrint('[gui_action] open_identity_detail DROPPED: _service=null');
          break;
        }
        nav.push(MaterialPageRoute(
          builder: (_) => MultiProvider(
            providers: [
              ChangeNotifierProvider.value(value: this),
              if (_appLocale != null) ChangeNotifierProvider.value(value: _appLocale!),
            ],
            child: IdentityDetailScreen(service: _service!, identity: identity),
          ),
        ));
        break;
      case 'open_settings':
        if (_service != null) {
          nav.push(MaterialPageRoute(
            builder: (_) => MultiProvider(
              providers: [
                ChangeNotifierProvider.value(value: this),
                if (_appLocale != null) ChangeNotifierProvider.value(value: _appLocale!),
              ],
              child: SettingsScreen(service: _service!),
            ),
          ));
        }
        break;
      case 'open_calendar':
        if (_service != null) {
          nav.push(MaterialPageRoute(
            builder: (_) => MultiProvider(
              providers: [
                ChangeNotifierProvider.value(value: this),
                if (_appLocale != null) ChangeNotifierProvider.value(value: _appLocale!),
              ],
              child: const CalendarScreen(),
            ),
          ));
        }
        break;
      case 'open_network_stats':
        if (_service != null) {
          nav.push(MaterialPageRoute(
            builder: (_) => MultiProvider(
              providers: [
                ChangeNotifierProvider.value(value: this),
                if (_appLocale != null) ChangeNotifierProvider.value(value: _appLocale!),
              ],
              child: Scaffold(
                // The same title as the user's way there (rule 7: no fixed
                // English text; S457-RCA-TUER-E2E-OPEN run 5).
                appBar: AppBar(title: Text(_appLocale?.get('stats_title') ?? 'Network Statistics')),
                body: SafeArea(top: false, child: NetworkStatsScreen(service: _service!)),
              ),
            ),
          ));
        }
        break;
      case 'open_connection_sheet':
        if (_service != null) {
          showConnectionSheet(nav.context, _service!);
        }
        break;

      case 'go_back':
        if (nav.canPop()) {
          nav.pop();
        }
        // Signal HomeScreen to reset to "Aktuell" tab (index 0)
        _goBackCounter++;
        notifyListeners();
        break;

      case 'open_archive_settings':
        nav.push(MaterialPageRoute(
          builder: (_) => MultiProvider(
            providers: [
              ChangeNotifierProvider.value(value: this),
              if (_appLocale != null) ChangeNotifierProvider.value(value: _appLocale!),
            ],
            child: ArchiveSettingsScreen(service: _service!),
          ),
        ));
        break;

      case 'open_transcription_settings':
        nav.push(MaterialPageRoute(
          builder: (_) => MultiProvider(
            providers: [
              ChangeNotifierProvider.value(value: this),
              if (_appLocale != null) ChangeNotifierProvider.value(value: _appLocale!),
            ],
            child: TranscriptionSettingsScreen(service: _service!),
          ),
        ));
        break;

      case 'open_device_management':
        if (_service != null) {
          nav.push(MaterialPageRoute(
            builder: (_) => MultiProvider(
              providers: [
                ChangeNotifierProvider.value(value: this),
                if (_appLocale != null) ChangeNotifierProvider.value(value: _appLocale!),
              ],
              child: DeviceManagementScreen(service: _service!),
            ),
          ));
        }
        break;

      case 'tap_archive_placeholder':
      case 'open_chat_menu':
      case 'open_batch_retrieval':
        // Stub actions: will be wired up later with full UI integration
        break;

      case 'switch_language':
        final code = (data['code'] ?? data['language']) as String?;
        if (code != null && _appLocale != null) {
          _appLocale!.setLocale(code);
        }
        break;

      case 'open_chat':
        final convId = data['conversationId'] as String?;
        final targetIdentityId = data['identityId'] as String?;
        if (convId == null || _service == null) break;
        unawaited(openConversation(convId, identityId: targetIdentityId));
        break;

      case 'open_poll_editor':
        final convId = data['conversationId'] as String?;
        if (convId == null || _service == null) break;
        final conv = _service!.conversations[convId];
        if (conv == null) break;
        // §16.3: a public channel offers no polls (S459 KS-3) — as its
        // chat menu does not.
        if (_service!.channels[convId]?.isPublic ?? false) break;
        nav.push(MaterialPageRoute(
          builder: (_) => ChangeNotifierProvider.value(
            value: this,
            child: PollEditorScreen(
              conversationId: convId,
              isGroup: conv.isGroup,
              isChannel: conv.isChannel,
            ),
          ),
        ));
        break;

      case 'open_qr_show':
        if (_service != null) {
          nav.push(MaterialPageRoute(
            builder: (_) => MultiProvider(
              providers: [
                ChangeNotifierProvider.value(value: this),
                if (_appLocale != null) ChangeNotifierProvider.value(value: _appLocale!),
              ],
              child: QrShowScreen(service: _service!),
            ),
          ));
        }
        break;

      case 'select_skin':
        final skinId = data['skinId'] as String?;
        if (skinId != null) {
          final identity = IdentityManager().getActiveIdentity();
          if (identity != null) {
            IdentityManager().setSkinId(identity.id, skinId);
            notifyListeners();
          }
        }
        break;

      case 'show_seed_phrase':
        {
          // S363, point 1 (option D): on Android the 24 words lie
          // behind the device-code lock; `loadSeedPhrase()` no longer sees them
          // there. On all other platforms
          // `loadSeedPhraseGated` returns the same value as before.
          // The same design as in the status line further above: `_appLocale`
          // is nullable here, and a missing locale returns the
          // key instead of a German line.
          final loc = _appLocale;
          String t(String key) => loc == null ? key : loc.get(key);
          final access = await IdentityManager().loadSeedPhraseGated(
            title: t('seed_phrase_gate_title'),
            description: t('seed_phrase_gate_description'),
          );
          // The `await` above has produced a time jump (the user was in the
          // system dialog). The navigator may be gone by now.
          if (!nav.mounted) break;
          final words = access.words;
          if (words != null) {
            // The user's dialog (settings row "Recovery-Phrase anzeigen"),
            // not a second one: until S422 this built its own dialog with
            // fixed German texts and no "Drucken" (working rule 7;
            // S422-RCA-E2E-LAUF-4.2.8 R-5, side finding).
            showDialog(
              context: nav.context,
              builder: (_) => SeedPhraseDialog(words: words),
            );
          } else {
            // The reason belongs in the dialog. Three exits that a
            // user otherwise cannot place: abort, removed
            // screen lock, and "nothing lies on this device" (after
            // a reinstallation the normal case — the keyring is
            // app-bound, measured in
            // `docs/v4-redesign/S363-messung-schluesselbund.md`, 5.1).
            final String reason;
            if (access.unreadable) {
              // Present, but the keyring does not open them (S413, E).
              reason = t('seed_phrase_unreadable');
            } else {
              switch (access.outcome) {
                case GateOutcome.cancelled:
                  reason = t('seed_phrase_gate_cancelled');
                  break;
                case GateOutcome.invalidated:
                  reason = t('seed_phrase_gate_invalidated');
                  break;
                case GateOutcome.absent:
                  // NOT `hasDeviceGate` — the statement is "the
                  // keyring falls with the app installation", and
                  // that holds on both mobile platforms; the
                  // device-code lock only exists on Android.
                  reason = IdentityManager().hasAppBoundKeyring
                      ? t('seed_phrase_absent_device')
                      : t('no_recovery_phrase');
                  break;
                default:
                  reason = t('no_recovery_phrase');
              }
            }
            showDialog(
              context: nav.context,
              builder: (dialogCtx) => AlertDialog(
                title: const Text('Recovery Phrase'),
                content: Text(reason),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(dialogCtx).pop(),
                    child: const Text('OK'),
                  ),
                ],
              ),
            );
          }
        }
        break;

      case 'dismiss_dialog':
        // Pop the top-most route if it's a dialog/popup
        if (nav.canPop()) nav.pop();
        break;

      case 'reset_donation_banner':
        await _service?.setGuiDeviceSetting(kGuiFieldDonationBannerUntil, null);
        notifyListeners();
        break;

      // ── NAT-Wizard test hooks (E2E gui-53, §27.9) ────────────────────
      case 'reset_nat_wizard_latch':
        // Test-only: bump the counter so HomeScreen clears its
        // `_natWizardShown` one-shot latch. Production code never emits
        // this action; it exists purely so gui-53 tests can re-trigger
        // the wizard after a prior run already showed it.
        //
        // B-34: `notifyListeners()` only *schedules* a rebuild — HomeScreen's
        // `build()` (which sets `_natWizardShown = false`) runs on the NEXT
        // frame. A following `test_force_nat_wizard_trigger` could otherwise
        // fire while the latch is still set, so the wizard would not re-show
        // (gui-53 53.01). Await the end of the next frame so that by the time
        // this handler completes, the latch has been cleared.
        _natWizardResetCounter++;
        notifyListeners();
        await WidgetsBinding.instance.endOfFrame;
        break;

      case 'user_request_nat_wizard':
        // Test-only (gui-55): exercises the full user-tap path —
        // service.requestNatWizard() → onNatWizardUserRequested →
        // HomeScreen._showNatWizardDialog → NatWizardDialog. Use this to
        // force the wizard dialog on AVM where `good` tier is never
        // reached naturally (emulator has 0 confirmed peers).
        _service?.requestNatWizard();
        break;

      case 'open_nat_wizard':
        {
          // Test-only: show Step 1 dialog directly with a stub port/IP, no
          // service-level plumbing required. Callbacks close the dialog —
          // dismissNatWizard() is NOT called here so the production dismiss
          // path can be tested separately via testForceNatWizardTrigger.
          final port = (data['port'] as num?)?.toInt() ?? _service?.port ?? 0;
          final ip = (data['localIp'] as String?) ??
              (_service?.localIps.isNotEmpty == true
                  ? _service!.localIps.first
                  : '127.0.0.1');
          showDialog<void>(
            context: nav.context,
            barrierDismissible: false,
            builder: (ctx) => NatWizardDialog(
              currentPort: port,
              localIp: ip,
              onShowInstructions: () => Navigator.of(ctx).pop(),
              onLater: () => Navigator.of(ctx).pop(),
              onNeverAgain: () => Navigator.of(ctx).pop(),
            ),
          );
        }
        break;

      case 'nat_wizard_dialog_action':
        {
          // Test-only (E2E gui-53 53.04/05/06): simulate a click on one of the
          // Step-1 dialog action buttons. Avoids the AlertDialog action-row
          // coordinate drift that broke OCR-locate-click in early gui-53 runs.
          // `which` values: 'instructions' (push Step 2), 'later' (dismiss 7d),
          // 'never' (dismiss forever). Param name is `which` (not `action`)
          // to avoid clash with the outer `data['action']` gui-action selector.
          final which = (data['which'] as String?) ?? '';
          final svc = _service;
          if (svc == null) break;
          // 1. Pop any open dialog (the Step-1 NatWizardDialog if shown).
          if (nav.canPop()) nav.pop();
          // 2. Apply the production-side effect identical to the click handler
          //    in home_screen.dart `_showNatWizardDialog`.
          switch (which) {
            case 'later':
              svc.dismissNatWizard(durationSeconds: 7 * 24 * 3600);
              _natOfferCloseCounter++; // the offer notice goes (D-164)
              notifyListeners();
              break;
            case 'never':
              svc.dismissNatWizard(durationSeconds: 0);
              _natOfferCloseCounter++; // the offer notice goes (D-164)
              notifyListeners();
              break;
            case 'instructions':
              // Push the Step-2 router-select screen (same chain as the
              // home_screen onShowInstructions callback). Re-fetch the
              // NavigatorState inside the async closure so a stale `nav`
              // (post-pop) doesn't trip over a disposed state.
              unawaited(() async {
                CLogger.get('nat-wizard', profileDir: svc.profileDir)
                    .info('loading RouterDb...');
                final routerDb = await RouterDb.load();
                // §25.9 (S447 B-2/B-5/B-7), as in home_screen: own address
                // in the router's network, CGNAT evidence, router model.
                final report = await natRouterReport(svc);
                final navNow = navigatorKey.currentState;
                if (navNow == null || !navNow.mounted) {
                  CLogger.get('nat-wizard', profileDir: svc.profileDir)
                      .warn('navigator state gone after RouterDb.load');
                  return;
                }
                final detectedInfo = natDetectedRouter(report);
                final localIp = natWizardLocalIp(svc, report);
                final carrierNat = report?.carrierNat ?? false;
                final routerRefused = report?.refused ?? false;
                CLogger.get('nat-wizard', profileDir: svc.profileDir)
                    .info('pushing NatWizardRouterSelectScreen');
                navNow.push(
                  MaterialPageRoute<void>(
                    builder: (_) => NatWizardRouterSelectScreen(
                      routerDb: routerDb,
                      detectedInfo: detectedInfo,
                      onEntrySelected: (entry) {
                        navigatorKey.currentState?.push(
                          MaterialPageRoute<void>(
                            builder: (_) => NatWizardInstructionsScreen(
                              entry: entry,
                              currentPort: svc.port,
                              localIp: localIp,
                              carrierNat: carrierNat,
                              routerRefused: routerRefused,
                              onRecheck: () => svc.recheckNatWizard(),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                );
              }());
              break;
          }
        }
        break;

      case 'open_nat_wizard_instructions':
        {
          // Test-only: skip Step 1+2, push Step 3 directly for a specific
          // RouterDb entry. Optional `fakeResult` controls what the
          // "Jetzt pruefen" button returns (default: true after 300ms).
          final entryId = (data['entryId'] as String?) ?? 'generic';
          final fakeResult = data['fakeResult'] as bool? ?? true;
          final port = (data['port'] as num?)?.toInt() ?? _service?.port ?? 0;
          final ip = (data['localIp'] as String?) ??
              (_service?.localIps.isNotEmpty == true
                  ? _service!.localIps.first
                  : '127.0.0.1');
          unawaited(() async {
            RouterDbEntry? entry;
            try {
              final db = await RouterDb.load();
              for (final e in db.entries) {
                if (e.id == entryId) {
                  entry = e;
                  break;
                }
              }
              // Fallback: generic if the requested id is unknown.
              entry ??= db.entries.firstWhere(
                (e) => e.manufacturerContains.isEmpty && e.modelContains.isEmpty,
                orElse: () => db.entries.isNotEmpty
                    ? db.entries.last
                    : const RouterDbEntry(
                        id: 'generic',
                        displayName: 'Router',
                        manufacturerContains: <String>[],
                        modelContains: <String>[],
                        adminUrlHints: <String>[],
                        deeplinkPath: null,
                        stepsI18nKey: 'nat_wizard_steps_generic',
                        notesI18nKey: 'nat_wizard_notes_generic',
                      ),
              );
            } catch (_) {
              entry = const RouterDbEntry(
                id: 'generic',
                displayName: 'Router',
                manufacturerContains: <String>[],
                modelContains: <String>[],
                adminUrlHints: <String>[],
                deeplinkPath: null,
                stepsI18nKey: 'nat_wizard_steps_generic',
                notesI18nKey: 'nat_wizard_notes_generic',
              );
            }
            final navState = navigatorKey.currentState;
            if (navState == null) return;
            navState.push(MaterialPageRoute(
              builder: (_) => MultiProvider(
                providers: [
                  ChangeNotifierProvider.value(value: this),
                  if (_appLocale != null)
                    ChangeNotifierProvider.value(value: _appLocale!),
                ],
                child: NatWizardInstructionsScreen(
                  entry: entry!,
                  currentPort: port,
                  localIp: ip,
                  // 300ms delay so tests can observe the spinner briefly
                  // without meaningfully slowing E2E runs.
                  onRecheck: () async {
                    await Future<void>.delayed(
                        const Duration(milliseconds: 300));
                    return fakeResult;
                  },
                ),
              ),
            ));
          }());
        }
        break;
    }
  }

  /// Creates a new identity and switches to it.
  Future<void> createAndSwitchIdentity(String displayName) async {
    _creatingIdentityName = displayName;
    notifyListeners();

    try {
      if (_ipcClient != null && _ipcClient!.isConnected) {
        // Linux: daemon running — create + register identity via IPC
        final newNodeIdHex = await _ipcClient!.createIdentity(displayName);
        if (newNodeIdHex != null) {
          final identities = IdentityManager().loadIdentities();
          final newIdentity = identities.where((i) => i.nodeIdHex == newNodeIdHex).firstOrNull;
          if (newIdentity != null) {
            IdentityManager().setActiveIdentity(newIdentity);
          }
          _creatingIdentityName = null;
          notifyListeners();
          return;
        }
        // The daemon is the one writer of the identities (§22.5). A failed
        // answer is a failure — never a reason to create the same identity a
        // second time in this process, past the daemon (S467 L1-1: the
        // window's own copy had no node id, the switch to it failed, and
        // the daemon's identity was created anyway).
        throw const IdentityCreateFailed();
      }

      // Android in-process: create identity and register with running node
      final host = _host;
      if (host != null) {
        final mgr = IdentityManager();
        final identity = await mgr.createIdentity(displayName);
        final ctx = await IdentityContext.createFromIdentity(
          identity: identity,
          baseDir: _baseDir,
          masterSeed: mgr.loadMasterSeed(),
        );

        _inProcessContexts[ctx.userIdHex] = ctx;

        final service = CleonaService(
          identity: ctx,
          displayName: displayName,
          port: host.port,
        );
        // Sec H-5 / T13: inherit splash decision for newly added identities.
        if (_sessionReducedMode) service.reducedMode = true;
        _wireServiceCallbacks(service);
        await service.startService();
        // As above: without a mailbox the new identity would be mute (S387).
        serviceRegister(host, service);
        planeDRegister(host, service);
        _inProcessServiceAdd(ctx.userIdHex, service);

        // Save updated nodeIdHex
        final identities = mgr.loadIdentities();
        for (final id in identities) {
          if (id.id == identity.id) {
            id.nodeIdHex = ctx.userIdHex;
            break;
          }
        }
        mgr.saveIdentities(identities);

        _service = service;
        IdentityManager().setActiveIdentity(identity);
        _creatingIdentityName = null;
        notifyListeners();
        return;
      }

      // Fallback: create directly (no daemon, no running node)
      final identity = await IdentityManager().createIdentity(displayName);
      _creatingIdentityName = null;
      await switchIdentity(identity);
    } catch (e) {
      _creatingIdentityName = null;
      notifyListeners();
      rethrow;
    }
  }

  /// Stops the mycelium host of this process and closes the
  /// HTTP delivery (S387).
  ///
  /// PULLED OUT OF `dispose()` (S377, P-12), because there is a SECOND
  /// caller: the remote deletion of the last identity. `stop`
  /// saves the neighbours and closes wire and state checker — an
  /// open timer would keep the Dart VM alive.
  void _hostStop() {
    IosBackgroundFetch.inProcess = null; // S420: a wake-up builds its own again
    _delivery?.close();
    _delivery = null;
    // The port mapping is laid down by `Host.stop` itself (S408 P15). Not
    // awaited: this stop is synchronous (callers include `State.dispose()`).
    final hostBeforeTheStop = _host;
    if (hostBeforeTheStop != null) {
      // Plane D off (S398-W2) — synchronous part first, like the mapping.
      unawaited(
          planeDDetach(hostBeforeTheStop, _inProcessServices.values.toList()));
    }
    if (hostBeforeTheStop != null) hostStop(hostBeforeTheStop); // + lane 2
    _host = null;
  }

  /// The last identity left this device (locked out, §14.4 "the interface
  /// says why"): the root page becomes the setup screen with the lock-out
  /// notice — but a page opened before (a chat, the settings) lay above it,
  /// and the window kept showing an empty chat (S459 00W12-N1, run
  /// 20261209-021727, "routes above home: true"). `MaterialApp.home`
  /// changing only rebuilds the root route; the routes above it stay. A new
  /// navigator key builds the navigator anew with the root page alone, as
  /// the transition from loading to home does. The ONE place for both hosts:
  /// the desktop window (`onIpcStalled`, the daemon stopped its services)
  /// and the in-process node (`_identityFernDeleted`, Android/iOS). The
  /// caller notifies the listeners.
  void _rootPageAlone() {
    navigatorKey = GlobalKey<NavigatorState>();
  }

  // ── P-12: THE REMOTE DELETION ALSO NEEDS A LISTENER IN-PROCESS ──
  //
  // The in-process path (Android/iOS) is the second host next to
  // `service_daemon.dart`. Without this branch the gap would stay open on a
  // release platform: the service clears up, reports upwards, and
  // the identity would stay in the list of identities and in the process.
  //
  // Body and reasoning stand in `identity_remote_deletion.dart`;
  // here stands only what belongs to THIS host: the running service, the
  // active identity and the screen state.
  Future<void> _identityFernDeleted(String nodeIdHex) async {
    try {
      final profileDir = _inProcessContexts[nodeIdHex]?.profileDir;

      // First unregister and stop, then delete — otherwise the still
      // running service would create `messages.db` anew in the just deleted directory.
      // The same steps as `deleteIdentityAndroid`, but WITHOUT
      // its gate `_inProcessServices.length <= 1` (owner
      // decision (b) of 09.09.2026) and without a broadcast to the contacts
      // (the deletion came from outside, working rule #5).
      // Leaves the process BEFORE `_isInitialized` may fall below (last
      // identity): the badge is recomputed over the remaining ones — over
      // none, if it was the last, which cancels every message notification.
      // Out of the map, badge, stop, mailbox (S387). If it was the last
      // mailbox, the host stopped already when the wipe deregistered it
      // (S448 O-1, `onLastMailboxLeft`); `_hostStop` below is then a no-op
      // for the host.
      final service = await _inProcessServiceRemove(nodeIdHex);
      final warActive = identical(_service, service);
      if (profileDir != null) await CLogger.retireProfileSettled(profileDir);

      final remaining = remoteDeletionRemoveEntry(
        nodeIdHex: nodeIdHex,
        mgr: IdentityManager(),
        profileDir: profileDir,
        log: (m) => debugPrint('[fernloeschung] $m'),
      );

      if (remaining == 0) {
        // The transition into "zero identities" — the counterpart to
        // `stopAll()` in the daemon. The node MUST fall: `initialize()`
        // binds the port again at the next attempt
        // (`_initInProcessBody` -> `startV41Node`), and a still
        // bound socket would turn that into a start error.
        _hostStop();
        _calendarStop();
        await _localCalDavStop();
        _service = null;
        // `_isInitialized` and `_hasProfile` are the two switches
        // from which `CleonaApp` chooses its screen (`main.dart`
        // l. 506-512). Both false means: SetupScreen. That is the
        // right state — `SetupScreen` creates NO new one when a seed exists
        // (`setup_screen.dart:143`
        // `if (!identityMgr.hasMasterSeed())`), but derives the
        // next identity from the existing one.
        _isInitialized = false;
        _hasProfile = false;
        _rootPageAlone();
      } else if (warActive) {
        _service = _inProcessServices.values.firstOrNull;
        final mgr = IdentityManager();
        final firstRemaining = mgr.loadIdentities().firstOrNull;
        if (firstRemaining != null) {
          mgr.setActiveIdentity(firstRemaining);
        }
      }
      notifyListeners();
    } catch (e, s) {
      // Visible, not silent: this is a deletion path.
      debugPrint('[remote-deletion] FAILED for $nodeIdHex: $e\n$s');
    }
  }

  @override
  void dispose() {
    _appLocale?.removeListener(_uiLanguageReport);
    _appLocale?.removeListener(_androidNotificationTextsSend);
    _showTriggerTimer?.cancel();
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _connectivitySub?.cancel();
    try { File('${AppPaths.dataDir}/gui.lock').deleteSync(); } catch (_) {}
    if (_ipcClient != null) {
      // Prevent onDaemonDied from firing during intentional GUI close
      _ipcClient!.onDaemonDied = null;
      _ipcClient!.disconnect();
    } else if (_inProcessServices.isNotEmpty) {
      // In-process: THE HOST FIRST (S387), then the services — the other way round
      // the still running host would deliver to a stopped service.
      _hostStop();
      _calendarStop(); // while the services are still in the map
      unawaited(_localCalDavStop()); // dispose cannot wait; closes the port
      for (final service in _inProcessServices.values) {
        service.stop();
      }
      _inProcessServices.clear();
      _inProcessContexts.clear();
    } else if (_service is CleonaService) {
      (_service as CleonaService).stop();
    }
    super.dispose();
  }
}

// The addresses that the V4.1 entry calls in addition to the broadcast
// (B-27, S349) came here until S351 from `svc.node.routingTable.allPeers` —
// the V3 node. That was exactly the grip against which `smoke_seam_node_
// member_guard` (AP-1 step 7) stands: the V4.1 entry cascade talked
// past the V3 transport instead of replacing it as planned. Since the
// persistent entry supply (`95b2b104`) the same purpose without V3 gives
// the same information — moved to `lib/core/tagline/v41_attach.dart`
// (`vorratUnicastTargets`), source now `v41.entries.dialCandidates()`.

/// Removes the GUI choices that until S407 lay in the platform's
/// `SharedPreferences` file — appearance, language, donation banner. They
/// live in the device database now (`gui_device_setting.dart`, v4_2 §4.5.3);
/// 4.2 takes nothing over from old profiles (CLAUDE.md "4.2 ist von V3
/// vollstaendig getrennt"), so the old values are dropped, not moved. This is
/// the only remaining use of `SharedPreferences` (gate
/// `scripts/check-no-file-config.sh`).
void legacyGuiPrefsSweep() {
  SharedPreferences.getInstance().then((prefs) async {
    for (final key in const [
      'cleona_theme_mode',
      'cleona_locale',
      'donation_banner_dismissed_until',
    ]) {
      if (prefs.containsKey(key)) await prefs.remove(key);
    }
  }).catchError((Object _) {});
}
