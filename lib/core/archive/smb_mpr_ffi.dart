// The SMB login of Windows itself, for the media archive (§21.6
// "Protocols: SMB/CIFS ... (mandatory)", owner S436 E-9: "Windows macht doch
// nativ SMB"). `WNetAddConnection2W` / `WNetCancelConnection2W` from
// `mpr.dll`, a part of every Windows since NT — no external program (§27.7),
// no new dependency (§27.6: `ffi` is already listed).
//
// WINDOWS ONLY. The file is excluded from `scripts/check_ios_exports.sh`
// (EXCLUDE_PATTERN): `mpr.dll` is a Windows system library, its symbols
// cannot exist in the iOS image. It is reached only from
// `WindowsSmbTransport`, which `ArchiveTransport.forProtocol` builds only on
// Windows.
//
// What the login does: it opens a connection to `\\server\share` WITHOUT a
// drive letter (`lpLocalName` = NULL) and WITHOUT `CONNECT_UPDATE_PROFILE`, so
// Windows does not remember it across logons. Afterwards every `dart:io`
// call on `\\server\share\...` runs over that session.
//
// Both calls block the calling thread for as long as the redirector waits
// for the server. They therefore run in a helper isolate (`Isolate.run`),
// never in the isolate that called; the deadline is the caller's
// (`WindowsSmbTransport`). The password crosses to the helper as UTF-16
// code units, is copied into native memory there, and every copy (the
// helper's list and the native buffer) is overwritten with zeros before it
// is released. The caller overwrites its own list.

import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'package:cleona/core/archive/smb_windows.dart';

/// NETRESOURCEW (winnetwk.h).
final class _NetResource extends Struct {
  @Uint32()
  external int dwScope;
  @Uint32()
  external int dwType;
  @Uint32()
  external int dwDisplayType;
  @Uint32()
  external int dwUsage;
  external Pointer<Utf16> lpLocalName;
  external Pointer<Utf16> lpRemoteName;
  external Pointer<Utf16> lpComment;
  external Pointer<Utf16> lpProvider;
}

typedef _AddNative = Uint32 Function(Pointer<_NetResource> netResource,
    Pointer<Utf16> password, Pointer<Utf16> userName, Uint32 flags);
typedef _AddDart = int Function(Pointer<_NetResource> netResource,
    Pointer<Utf16> password, Pointer<Utf16> userName, int flags);

typedef _CancelNative = Uint32 Function(
    Pointer<Utf16> name, Uint32 flags, Int32 force);
typedef _CancelDart = int Function(Pointer<Utf16> name, int flags, int force);

/// RESOURCETYPE_DISK.
const int _resourceTypeDisk = 1;

/// dwFlags 0: neither CONNECT_UPDATE_PROFILE (remembered across logons) nor
/// CONNECT_INTERACTIVE (may show a dialog).
const int _connectFlags = 0;

/// Copies [units] into a NUL-terminated native UTF-16 buffer.
Pointer<Uint16> _nativeUtf16(List<int> units) {
  final p = calloc<Uint16>(units.length + 1);
  p.asTypedList(units.length + 1)
    ..setAll(0, units)
    ..[units.length] = 0;
  return p;
}

/// Overwrites a buffer of [length] code units (plus the terminator) and
/// frees it.
void _wipeAndFree(Pointer<Uint16> p, int length) {
  p.asTypedList(length + 1).fillRange(0, length + 1, 0);
  calloc.free(p);
}

/// Runs in the helper isolate. Returns the Win32 status.
int _addBlocking(String remote, String? user, Uint16List? password) {
  final mpr = DynamicLibrary.open('mpr.dll');
  final add =
      mpr.lookupFunction<_AddNative, _AddDart>('WNetAddConnection2W');
  final res = calloc<_NetResource>();
  final remoteBuf = _nativeUtf16(remote.codeUnits);
  final userBuf = user == null ? null : _nativeUtf16(user.codeUnits);
  final passBuf = password == null ? null : _nativeUtf16(password);
  try {
    res.ref
      ..dwScope = 0
      ..dwType = _resourceTypeDisk
      ..dwDisplayType = 0
      ..dwUsage = 0
      ..lpLocalName = nullptr
      ..lpRemoteName = remoteBuf.cast()
      ..lpComment = nullptr
      ..lpProvider = nullptr;
    return add(res, passBuf?.cast() ?? nullptr, userBuf?.cast() ?? nullptr,
        _connectFlags);
  } finally {
    if (passBuf != null) _wipeAndFree(passBuf, password!.length);
    password?.fillRange(0, password.length, 0);
    if (userBuf != null) _wipeAndFree(userBuf, user!.length);
    calloc.free(remoteBuf);
    calloc.free(res);
  }
}

/// Runs in the helper isolate. Returns the Win32 status.
int _cancelBlocking(String remote) {
  final mpr = DynamicLibrary.open('mpr.dll');
  final cancel =
      mpr.lookupFunction<_CancelNative, _CancelDart>('WNetCancelConnection2W');
  final nameBuf = _nativeUtf16(remote.codeUnits);
  try {
    // dwFlags 0: the connection is not remembered, there is no profile entry
    // to remove. fForce FALSE: a file another program of this logon still
    // holds open on the share stays open (the call then answers
    // ERROR_OPEN_FILES and the connection lives on until that program ends).
    return cancel(nameBuf.cast(), 0, 0);
  } finally {
    calloc.free(nameBuf);
  }
}

/// The real [SmbSessionConnector]: `mpr.dll` in a helper isolate.
class MprSmbConnector implements SmbSessionConnector {
  const MprSmbConnector();

  @override
  Future<int> addConnection(String remote,
          {String? user, Uint16List? password}) =>
      Isolate.run(() => _addBlocking(remote, user, password));

  @override
  Future<int> cancelConnection(String remote) =>
      Isolate.run(() => _cancelBlocking(remote));
}
