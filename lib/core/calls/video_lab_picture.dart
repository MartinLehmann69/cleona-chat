// lib/core/calls/video_lab_picture.dart
//
// The lab picture (S461 V-7): a LAB window's camera and codec replaced by the
// video mock (`native/cleona_video/mock/`), so that a desktop video call can
// be checked end to end on a lab machine that has neither a camera nor a
// hardware codec. The counterpart of the lab tone (`voice_lab_tone.dart`).
//
// ── HOW IT IS SWITCHED ON ────────────────────────────────────────────────
//
// A file `video_test_picture.json` in the device directory (`--base-dir`,
// the directory the window and its daemon share), content `{}`. It is read
// whenever the video library is loaded for a session, so a test lays it
// down before a call; no restart.
//
// ── WHERE THE MOCK COMES FROM — AND FROM NOWHERE ELSE ────────────────────
//
// Only under its fixed name from the window's OWN library directory,
// `<bundleDir>/lib/libcleona_video_mock.so` ([AppPaths.bundleLibDir]). No
// path from the file, no search path, no environment variable: the file
// switches, it never names code. A file that names a library is refused.
//
// The mock lies there only in a lab. No shipping path puts it there:
// `linux/CMakeLists.txt` installs only the real backend and never names the
// mock (`scripts/preflight.sh`, "Mock backend not in production build
// wiring"); `scripts/vm/vm-deploy.sh` skips mock libraries.
//
// ── WHY IT CANNOT BE SWITCHED ON IN A SHIPPED INSTALL ───────────────────
//
//  1. Only a Linux window process reads the file: [deviceDir] is set by
//     `main.dart` for the desktop window alone, and [library] answers
//     `null` elsewhere.
//  2. The library must lie under the fixed name in the window's own lib/
//     AND export the mock's configuration surface (`video_pipeline.dart`);
//     a shipped bundle has no such file.
//  3. A file that is there but unusable fails the video session: the call
//     gets NO video rather than silently the real camera
//     ([VideoLabPictureInvalid]).
import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';

import 'package:cleona/core/platform/app_paths.dart';

/// The lab picture switch is present but cannot be honoured.
class VideoLabPictureInvalid implements Exception {
  VideoLabPictureInvalid(this.message);
  final String message;
  @override
  String toString() => 'VideoLabPictureInvalid: $message';
}

abstract final class VideoLabPicture {
  static const String fileName = 'video_test_picture.json';

  /// The one name the mock is loaded under, inside the window's own lib/.
  static const String mockFileName = 'libcleona_video_mock.so';

  /// The window's device directory; set once by `main.dart` (desktop Linux
  /// window). `null` in every other process — then there is no lab picture.
  static String? deviceDir;

  /// Probes only: stands in for the window's own lib/.
  @visibleForTesting
  static String? libDirForTesting;

  static String get _libDir => libDirForTesting ?? AppPaths.bundleLibDir;

  /// The mock to load instead of the real backend, or `null` without a
  /// switch. Throws [VideoLabPictureInvalid] when the switch is there but
  /// unusable.
  static String? library() {
    final dir = deviceDir;
    if (dir == null || !Platform.isLinux) return null;
    final f = File('$dir/$fileName');
    if (!f.existsSync()) return null;
    final Object? j;
    try {
      j = jsonDecode(f.readAsStringSync());
    } catch (e) {
      throw VideoLabPictureInvalid('$fileName is not JSON: $e');
    }
    if (j is! Map) throw VideoLabPictureInvalid('$fileName is not an object');
    if (j.containsKey('library')) {
      throw VideoLabPictureInvalid('$fileName names a library — the mock is '
          'loaded only as $mockFileName from the window\'s own lib/');
    }
    final lib = '$_libDir/$mockFileName';
    if (!File(lib).existsSync()) {
      throw VideoLabPictureInvalid(
          'no $mockFileName in the window\'s lib/ ($lib)');
    }
    return lib;
  }
}
