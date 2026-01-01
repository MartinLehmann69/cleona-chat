/// Which processes hold a file on Windows — the Restart Manager
/// (rstrtmgr.dll, part of Windows since Vista) through Dart FFI.
///
/// MEASUREMENT ONLY (S469 00W12-D): when the profile directory of a deleted
/// identity cannot be removed, the log names the holder at that moment
/// (`IdentityManager.deleteIdentity`). Nothing is decided from the answer.
/// The same query from outside is `winIdentityDirHolders` in
/// `test/e2e/lib/enrol-second-device.ts`.
///
/// It runs in its own isolate: the query walks every process of the session
/// and may take its time, and neither the deletion nor the change of the
/// host to "no identity" may wait for it.
///
/// Limit: without elevated rights the Restart Manager can leave out services
/// of other accounts — "none" does not prove that nobody held the file.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

/// `RM_PROCESS_INFO`, with `RM_UNIQUE_PROCESS` written out (process id and
/// start time).
final class _ProcessInfo extends Struct {
  @Uint32()
  external int processId;
  @Uint32()
  external int startTimeLow;
  @Uint32()
  external int startTimeHigh;
  @Array(256) // CCH_RM_MAX_APP_NAME + 1
  external Array<Uint16> appName;
  @Array(64) // CCH_RM_MAX_SVC_NAME + 1
  external Array<Uint16> serviceName;
  @Uint32()
  external int applicationType;
  @Uint32()
  external int appStatus;
  @Uint32()
  external int sessionId;
  @Int32()
  external int restartable;
}

const int _sessionKeyChars = 33; // CCH_RM_SESSION_KEY + 1
const int _errorMoreData = 234; // ERROR_MORE_DATA

/// At most this many files are asked about in one measurement.
const int _filesAtMost = 8;

/// The holders of each of [paths], one text `<path> <- <name>#<pid>,…` per
/// file; `null` off Windows.
Future<List<String>?> windowsFileHolders(List<String> paths) async {
  if (!Platform.isWindows) return null;
  final asked = paths.take(_filesAtMost).toList();
  return Isolate.run(() => [for (final p in asked) '$p <- ${_holdersOf(p)}']);
}

String _holdersOf(String path) {
  final rm = DynamicLibrary.open('rstrtmgr.dll');
  final start = rm.lookupFunction<
      Uint32 Function(Pointer<Uint32>, Uint32, Pointer<Uint16>),
      int Function(Pointer<Uint32>, int, Pointer<Uint16>)>('RmStartSession');
  final register = rm.lookupFunction<
      Uint32 Function(Uint32, Uint32, Pointer<Pointer<Utf16>>, Uint32,
          Pointer<Void>, Uint32, Pointer<Void>),
      int Function(int, int, Pointer<Pointer<Utf16>>, int, Pointer<Void>, int,
          Pointer<Void>)>('RmRegisterResources');
  final list = rm.lookupFunction<
      Uint32 Function(Uint32, Pointer<Uint32>, Pointer<Uint32>,
          Pointer<_ProcessInfo>, Pointer<Uint32>),
      int Function(int, Pointer<Uint32>, Pointer<Uint32>,
          Pointer<_ProcessInfo>, Pointer<Uint32>)>('RmGetList');
  final end = rm.lookupFunction<Uint32 Function(Uint32), int Function(int)>(
      'RmEndSession');

  final session = calloc<Uint32>();
  final key = calloc<Uint16>(_sessionKeyChars);
  // The Restart Manager wants a full path with Windows separators.
  final pathW = path.replaceAll('/', r'\').toNativeUtf16();
  final files = calloc<Pointer<Utf16>>();
  final needed = calloc<Uint32>();
  final count = calloc<Uint32>();
  final reasons = calloc<Uint32>();
  var infos = nullptr.cast<_ProcessInfo>();
  var open = false;
  try {
    var rc = start(session, 0, key);
    if (rc != 0) return 'session error $rc';
    open = true;
    files.value = pathW;
    rc = register(session.value, 1, files, 0, nullptr, 0, nullptr);
    if (rc != 0) return 'register error $rc';
    rc = list(session.value, needed, count, nullptr, reasons);
    if (rc != 0 && rc != _errorMoreData) return 'list error $rc';
    if (needed.value == 0) return 'none';
    // Room for a few more than named: the list may grow between the calls.
    count.value = needed.value + 4;
    infos = calloc<_ProcessInfo>(count.value);
    rc = list(session.value, needed, count, infos, reasons);
    if (rc != 0) return 'list error $rc';
    if (count.value == 0) return 'none';
    return [
      for (var i = 0; i < count.value; i++)
        '${_text((infos + i).ref.appName, 256)}#${(infos + i).ref.processId}'
    ].join(',');
  } finally {
    if (open) end(session.value);
    if (infos != nullptr) calloc.free(infos);
    calloc.free(reasons);
    calloc.free(count);
    calloc.free(needed);
    calloc.free(files);
    calloc.free(pathW);
    calloc.free(key);
    calloc.free(session);
  }
}

String _text(Array<Uint16> chars, int length) {
  final out = StringBuffer();
  for (var i = 0; i < length && chars[i] != 0; i++) {
    out.writeCharCode(chars[i]);
  }
  return out.toString();
}
