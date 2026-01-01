// ignore_for_file: avoid_print
//
// The macOS CI probe for the menu bar icon (S461, v4_2 §22.6 "tray via
// NSStatusBar FFI"). Run by .github/workflows/ios-build.yml, step
// "Menu bar probe", on the macOS runner:
//
//   dart run test/support/probe_mac_status_bar.dart <path to libcleona_mactray.dylib>
//
// THE QUESTION IT ANSWERS: does the main thread of a plain Dart program (the
// standalone Dart embedder — the daemon is built from it by `dart build cli`)
// serve the main dispatch queue that AppKit needs? It calls exactly the
// binding the daemon uses (lib/core/tray/mac_status_bar.dart) and prints the
// start code:
//
//   MACTRAY_PROBE start=1   the status item was made on the main queue
//   MACTRAY_PROBE start=0   the main queue did not run within the wait —
//                           the FFI way of §22.6 does not carry; another way
//                           (helper program or GUI) becomes a norm proposal
//   MACTRAY_PROBE start=-2  Dart called in on the main thread (refused)
//
// WHAT IT DOES NOT ANSWER: whether a menu click reaches the item. That needs
// a person at a Mac.
//
// Deliberately NOT under `test/smoke/`: the smoke runners collect that
// directory and this file only means something on macOS.

import 'dart:ffi';
import 'dart:io';

import 'package:cleona/core/tray/mac_status_bar.dart';

void main(List<String> args) {
  if (!Platform.isMacOS) {
    print('MACTRAY_PROBE skipped: not macOS');
    return;
  }
  final MacStatusBarLibrary lib;
  try {
    lib = MacStatusBarLibrary.open(extraCandidates: args);
  } catch (e) {
    print('MACTRAY_PROBE load=failed $e');
    exitCode = 2;
    return;
  }
  print('MACTRAY_PROBE load=ok');
  print('MACTRAY_PROBE called_on_main_thread=${lib.calledOnMainThread}');

  final events = NativeCallable<MacTrayEventCallback>.listener((int e) {
    print('MACTRAY_PROBE event=$e');
  });
  events.keepIsolateAlive = false;
  final code = lib.start(events.nativeFunction);
  print('MACTRAY_PROBE start=$code (${macTrayStartText(code)})');
  if (code == kMacTrayStarted) {
    print('MACTRAY_PROBE set_tooltip=${lib.setTooltip('Cleona probe')}');
    print('MACTRAY_PROBE set_menu=${lib.setMenu('0\tprobe\n-\n1004\tquit')}');
    final stopped = lib.stop();
    print('MACTRAY_PROBE stop=$stopped');
    if (stopped) events.close();
  } else {
    events.close();
  }
}
