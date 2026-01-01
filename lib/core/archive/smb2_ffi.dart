// libsmb2 through dart:ffi — the SMB2/3 client of the media archive on
// Android and iOS (§21.6 "Protocols: SMB/CIFS ... (mandatory)"; owner S436
// E-9 "2c überall wo SMB fehlt implementieren", S437 E-6 "3 b": libsmb2 built
// by Cleona itself, LGPL-2.1 accepted). Android and iOS ship no `smbclient`
// (§27.7), Windows has its own client (`smb_mpr_ffi.dart`), Linux keeps the
// `smbclient` program.
//
// The library is vendored under `native/cleona_smb/vendor/libsmb2` (tag
// libsmb2-7.0.0) and shipped as its OWN dynamic library — Android
// `libsmb2.so` in the APK, iOS the dynamic `smb2.framework` — and opened by
// name here. That keeps it replaceable by the user, as LGPL-2.1 section 6
// asks; it is never merged into the Runner binary.
//
// MOBILE ONLY. The file is excluded from `scripts/check_ios_exports.sh`
// (EXCLUDE_PATTERN): the symbols live in `smb2.framework`, opened with
// `DynamicLibrary.open`, not in the Runner image (`DynamicLibrary.process()`)
// that the exports file describes. It is reached only from
// `MobileSmbTransport`, which `ArchiveTransport.forProtocol` builds only on
// Android and iOS.
//
// Every request is one complete SMB session: connect (negotiate, NTLMSSP
// login, tree connect), the operation, disconnect. libsmb2's synchronous API
// blocks the calling thread, so a request runs in a helper isolate
// (`Isolate.run`); libsmb2's own command timeout bounds each round trip in
// the helper, the caller's deadline bounds the whole request. Nothing stays
// connected between requests — no idle traffic.
//
// Credentials: the password crosses to the helper as UTF-8 bytes, is copied
// into native memory there, handed to `smb2_set_password` (which keeps its
// own copy until `smb2_destroy_context`), and the helper's list and native
// buffer are overwritten with zeros right after that call. The copy inside
// libsmb2 is freed, not overwritten (upstream `smb2_set_password`,
// `lib/init.c:965`); the helper isolate ends with the request.

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'package:cleona/core/archive/smb_mobile.dart';

/// `struct smb2_stat_64` (include/smb2/libsmb2.h).
final class _Stat64 extends Struct {
  @Uint32()
  external int type;
  @Uint32()
  external int nlink;
  @Uint64()
  external int ino;
  @Uint64()
  external int size;
  @Uint64()
  external int atime;
  @Uint64()
  external int atimeNsec;
  @Uint64()
  external int mtime;
  @Uint64()
  external int mtimeNsec;
  @Uint64()
  external int ctime;
  @Uint64()
  external int ctimeNsec;
  @Uint64()
  external int btime;
  @Uint64()
  external int btimeNsec;
  @Uint32()
  external int attributes;
  @Uint32()
  external int reparseTag;
}

/// `struct smb2dirent`.
final class _Dirent extends Struct {
  external Pointer<Utf8> name;
  external _Stat64 st;
}

const int _typeDirectory = 1; // SMB2_TYPE_DIRECTORY
const int _secNtlmssp = 1; // SMB2_SEC_NTLMSSP
const int _enoent = 2;

/// open(2) flags as libsmb2 reads them — the platform's own values.
int get _oWronly => 1;
int get _oCreat => Platform.isIOS || Platform.isMacOS ? 0x200 : 0x40;
int get _oTrunc => Platform.isIOS || Platform.isMacOS ? 0x400 : 0x200;

typedef _CtxP = Pointer<Void>;

class _Lib {
  _Lib(DynamicLibrary l)
      : init = l.lookupFunction<_CtxP Function(), _CtxP Function()>(
            'smb2_init_context'),
        destroy = l.lookupFunction<Void Function(_CtxP), void Function(_CtxP)>(
            'smb2_destroy_context'),
        setTimeout = l.lookupFunction<Void Function(_CtxP, Int32),
            void Function(_CtxP, int)>('smb2_set_timeout'),
        setAuth = l.lookupFunction<Void Function(_CtxP, Int32),
            void Function(_CtxP, int)>('smb2_set_authentication'),
        setUser = l.lookupFunction<Void Function(_CtxP, Pointer<Utf8>),
            void Function(_CtxP, Pointer<Utf8>)>('smb2_set_user'),
        setPassword = l.lookupFunction<Void Function(_CtxP, Pointer<Utf8>),
            void Function(_CtxP, Pointer<Utf8>)>('smb2_set_password'),
        connect = l.lookupFunction<
            Int32 Function(_CtxP, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>),
            int Function(_CtxP, Pointer<Utf8>, Pointer<Utf8>,
                Pointer<Utf8>)>('smb2_connect_share'),
        disconnect = l.lookupFunction<Int32 Function(_CtxP),
            int Function(_CtxP)>('smb2_disconnect_share'),
        errorText = l.lookupFunction<Pointer<Utf8> Function(_CtxP),
            Pointer<Utf8> Function(_CtxP)>('smb2_get_error'),
        nterror = l.lookupFunction<Int32 Function(_CtxP), int Function(_CtxP)>(
            'smb2_get_nterror'),
        open = l.lookupFunction<
            Pointer<Void> Function(_CtxP, Pointer<Utf8>, Int32),
            Pointer<Void> Function(_CtxP, Pointer<Utf8>, int)>('smb2_open'),
        close = l.lookupFunction<Int32 Function(_CtxP, Pointer<Void>),
            int Function(_CtxP, Pointer<Void>)>('smb2_close'),
        read = l.lookupFunction<
            Int32 Function(_CtxP, Pointer<Void>, Pointer<Uint8>, Uint32),
            int Function(
                _CtxP, Pointer<Void>, Pointer<Uint8>, int)>('smb2_read'),
        write = l.lookupFunction<
            Int32 Function(_CtxP, Pointer<Void>, Pointer<Uint8>, Uint32),
            int Function(
                _CtxP, Pointer<Void>, Pointer<Uint8>, int)>('smb2_write'),
        maxRead = l.lookupFunction<Uint32 Function(_CtxP), int Function(_CtxP)>(
            'smb2_get_max_read_size'),
        maxWrite = l.lookupFunction<Uint32 Function(_CtxP),
            int Function(_CtxP)>('smb2_get_max_write_size'),
        mkdir = l.lookupFunction<Int32 Function(_CtxP, Pointer<Utf8>),
            int Function(_CtxP, Pointer<Utf8>)>('smb2_mkdir'),
        unlink = l.lookupFunction<Int32 Function(_CtxP, Pointer<Utf8>),
            int Function(_CtxP, Pointer<Utf8>)>('smb2_unlink'),
        rename = l.lookupFunction<
            Int32 Function(_CtxP, Pointer<Utf8>, Pointer<Utf8>),
            int Function(_CtxP, Pointer<Utf8>, Pointer<Utf8>)>('smb2_rename'),
        stat = l.lookupFunction<
            Int32 Function(_CtxP, Pointer<Utf8>, Pointer<_Stat64>),
            int Function(_CtxP, Pointer<Utf8>, Pointer<_Stat64>)>('smb2_stat'),
        opendir = l.lookupFunction<Pointer<Void> Function(_CtxP, Pointer<Utf8>),
            Pointer<Void> Function(_CtxP, Pointer<Utf8>)>('smb2_opendir'),
        readdir = l.lookupFunction<
            Pointer<_Dirent> Function(_CtxP, Pointer<Void>),
            Pointer<_Dirent> Function(_CtxP, Pointer<Void>)>('smb2_readdir'),
        closedir = l.lookupFunction<Void Function(_CtxP, Pointer<Void>),
            void Function(_CtxP, Pointer<Void>)>('smb2_closedir');

  final _CtxP Function() init;
  final void Function(_CtxP) destroy;
  final void Function(_CtxP, int) setTimeout;
  final void Function(_CtxP, int) setAuth;
  final void Function(_CtxP, Pointer<Utf8>) setUser;
  final void Function(_CtxP, Pointer<Utf8>) setPassword;
  final int Function(_CtxP, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>)
      connect;
  final int Function(_CtxP) disconnect;
  final Pointer<Utf8> Function(_CtxP) errorText;
  final int Function(_CtxP) nterror;
  final Pointer<Void> Function(_CtxP, Pointer<Utf8>, int) open;
  final int Function(_CtxP, Pointer<Void>) close;
  final int Function(_CtxP, Pointer<Void>, Pointer<Uint8>, int) read;
  final int Function(_CtxP, Pointer<Void>, Pointer<Uint8>, int) write;
  final int Function(_CtxP) maxRead;
  final int Function(_CtxP) maxWrite;
  final int Function(_CtxP, Pointer<Utf8>) mkdir;
  final int Function(_CtxP, Pointer<Utf8>) unlink;
  final int Function(_CtxP, Pointer<Utf8>, Pointer<Utf8>) rename;
  final int Function(_CtxP, Pointer<Utf8>, Pointer<_Stat64>) stat;
  final Pointer<Void> Function(_CtxP, Pointer<Utf8>) opendir;
  final Pointer<_Dirent> Function(_CtxP, Pointer<Void>) readdir;
  final void Function(_CtxP, Pointer<Void>) closedir;
}

/// The library file per platform: the APK's `lib/<abi>/libsmb2.so`, the
/// app's `Frameworks/smb2.framework/smb2`.
String get smb2LibraryName =>
    Platform.isIOS ? 'smb2.framework/smb2' : 'libsmb2.so';

/// Runs [r] against the share — BLOCKING; call it in a helper isolate
/// ([Smb2Request] crosses as a copy). Never throws: every failure is an
/// [Smb2Reply] with its stage, status and text.
Smb2Reply smb2Execute(Smb2Request r) {
  final _Lib lib;
  try {
    lib = _Lib(DynamicLibrary.open(smb2LibraryName));
  } catch (e) {
    r.password?.fillRange(0, r.password!.length, 0);
    return Smb2Reply.failed(Smb2Stage.library, -1, 0,
        'libsmb2 could not be loaded ($smb2LibraryName): ${e.runtimeType}');
  }
  final ctx = lib.init();
  if (ctx == nullptr) {
    r.password?.fillRange(0, r.password!.length, 0);
    return const Smb2Reply.failed(
        Smb2Stage.library, -1, 0, 'smb2_init_context failed');
  }
  final arena = Arena();
  try {
    lib.setTimeout(ctx, r.commandTimeoutSeconds);
    lib.setAuth(ctx, _secNtlmssp);
    lib.setUser(ctx, r.user.toNativeUtf8(allocator: arena));
    final pw = r.password;
    if (pw != null) {
      final buf = calloc<Uint8>(pw.length + 1);
      final view = buf.asTypedList(pw.length + 1)
        ..setAll(0, pw)
        ..[pw.length] = 0;
      lib.setPassword(ctx, buf.cast());
      view.fillRange(0, view.length, 0);
      pw.fillRange(0, pw.length, 0);
      calloc.free(buf);
    }
    final rc = lib.connect(ctx, r.server.toNativeUtf8(allocator: arena),
        r.share.toNativeUtf8(allocator: arena), nullptr);
    if (rc < 0) return _fail(lib, ctx, Smb2Stage.connect, rc);
    try {
      return _run(lib, ctx, r, arena);
    } finally {
      lib.disconnect(ctx);
    }
  } finally {
    lib.destroy(ctx);
    arena.releaseAll();
  }
}

Smb2Reply _fail(_Lib lib, _CtxP ctx, Smb2Stage stage, int rc) {
  final p = lib.errorText(ctx);
  final text = p == nullptr ? '' : p.toDartString();
  return Smb2Reply.failed(stage, rc, lib.nterror(ctx), text);
}

Smb2Reply _run(_Lib lib, _CtxP ctx, Smb2Request r, Arena arena) {
  Pointer<Utf8> p(String s) => s.toNativeUtf8(allocator: arena);
  switch (r.op) {
    case Smb2Op.probe:
      if (r.path.isEmpty) return const Smb2Reply.ok(exists: true);
      final st = arena<_Stat64>();
      final rc = lib.stat(ctx, p(r.path), st);
      if (rc < 0) {
        return rc == -_enoent
            ? const Smb2Reply.ok(exists: false)
            : _fail(lib, ctx, Smb2Stage.operation, rc);
      }
      return Smb2Reply.ok(exists: st.ref.type == _typeDirectory);
    case Smb2Op.stat:
      final st = arena<_Stat64>();
      final rc = lib.stat(ctx, p(r.path), st);
      if (rc < 0) {
        return rc == -_enoent
            ? const Smb2Reply.ok(exists: false)
            : _fail(lib, ctx, Smb2Stage.operation, rc);
      }
      return Smb2Reply.ok(exists: st.ref.type != _typeDirectory);
    case Smb2Op.readFile:
      return _readFile(lib, ctx, p(r.path));
    case Smb2Op.writeFile:
      _mkdirs(lib, ctx, r.parentDirs, p);
      return _writeViaPart(lib, ctx, r, p);
    case Smb2Op.mkdirs:
      _mkdirs(lib, ctx, r.parentDirs, p);
      return const Smb2Reply.ok();
    case Smb2Op.delete:
      final rc = lib.unlink(ctx, p(r.path));
      if (rc < 0 && rc != -_enoent) {
        return _fail(lib, ctx, Smb2Stage.operation, rc);
      }
      return const Smb2Reply.ok();
    case Smb2Op.list:
      final dir = lib.opendir(ctx, p(r.path));
      if (dir == nullptr) {
        return _fail(lib, ctx, Smb2Stage.operation, -1);
      }
      final names = <String>[];
      try {
        while (true) {
          final e = lib.readdir(ctx, dir);
          if (e == nullptr) break;
          final n = e.ref.name.toDartString();
          if (n != '.' && n != '..') names.add(n);
        }
      } finally {
        lib.closedir(ctx, dir);
      }
      return Smb2Reply.ok(names: names);
  }
}

/// Creates each prefix of [dirs] (`a`, `a/b`, …). An existing directory
/// answers with an error, which is ignored here; a real failure shows at
/// the open that follows.
void _mkdirs(_Lib lib, _CtxP ctx, List<String> dirs,
    Pointer<Utf8> Function(String) p) {
  for (var i = 1; i <= dirs.length; i++) {
    lib.mkdir(ctx, p(dirs.sublist(0, i).join('/')));
  }
}

Smb2Reply _readFile(_Lib lib, _CtxP ctx, Pointer<Utf8> path) {
  final fh = lib.open(ctx, path, 0); // O_RDONLY
  // The NT status of the failed CREATE (e.g. OBJECT_NAME_NOT_FOUND) is in
  // the reply's nterror; the transport reads "not there" from it.
  if (fh == nullptr) return _fail(lib, ctx, Smb2Stage.operation, -1);
  final chunk = lib.maxRead(ctx).clamp(4096, 1 << 20);
  final buf = calloc<Uint8>(chunk);
  final out = BytesBuilder(copy: true);
  try {
    while (true) {
      final n = lib.read(ctx, fh, buf, chunk);
      if (n < 0) return _fail(lib, ctx, Smb2Stage.operation, n);
      if (n == 0) break;
      out.add(buf.asTypedList(n));
    }
  } finally {
    calloc.free(buf);
    lib.close(ctx, fh);
  }
  return Smb2Reply.ok(data: out.takeBytes());
}

/// `<name>.part`, then the final name replaced — a reader never sees a
/// half-written file under the final name (as `WindowsSmbTransport`). SMB2
/// rename does not replace an existing target, so the old one is removed
/// first; on any failure the `.part` file is removed.
Smb2Reply _writeViaPart(_Lib lib, _CtxP ctx, Smb2Request r,
    Pointer<Utf8> Function(String) p) {
  final data = r.data ?? Uint8List(0);
  final part = p('${r.path}.part');
  final fh = lib.open(ctx, part, _oWronly | _oCreat | _oTrunc);
  if (fh == nullptr) return _fail(lib, ctx, Smb2Stage.operation, -1);
  final chunk = lib.maxWrite(ctx).clamp(4096, 1 << 20);
  final buf = calloc<Uint8>(chunk);
  var ok = true;
  Smb2Reply? failure;
  try {
    var off = 0;
    while (off < data.length) {
      final len = (data.length - off).clamp(0, chunk);
      buf.asTypedList(len).setRange(0, len, data, off);
      final n = lib.write(ctx, fh, buf, len);
      if (n <= 0) {
        ok = false;
        failure = _fail(lib, ctx, Smb2Stage.operation, n == 0 ? -5 : n);
        break;
      }
      off += n;
    }
  } finally {
    calloc.free(buf);
    if (lib.close(ctx, fh) < 0 && ok) {
      ok = false;
      failure = _fail(lib, ctx, Smb2Stage.operation, -5);
    }
  }
  if (ok) {
    final target = p(r.path);
    lib.unlink(ctx, target);
    final rc = lib.rename(ctx, part, target);
    if (rc >= 0) return const Smb2Reply.ok();
    failure = _fail(lib, ctx, Smb2Stage.operation, rc);
  }
  lib.unlink(ctx, part);
  return failure!;
}

/// The password as UTF-8 for one request; the caller overwrites it after.
Uint8List? smb2PasswordBytes(String? password) =>
    password == null ? null : Uint8List.fromList(utf8.encode(password));
