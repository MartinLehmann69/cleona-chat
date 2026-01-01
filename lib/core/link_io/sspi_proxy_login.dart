/// The proxy login Windows performs for the user — Negotiate (Kerberos or
/// NTLM) and NTLM through SSPI (`secur32.dll`, Dart FFI) with the logon of
/// the user the process runs as (S457 E-17 A; E-66 rule 1: "including the
/// authentication the platform performs on its behalf"). No password is
/// asked, stored or seen: SSPI answers the proxy's challenge with the
/// credentials Windows already holds.
///
/// ── THE LEGS (RFC 4559, MS-NTHT) ─────────────────────────────────────────
///
/// 407 `Proxy-Authenticate: Negotiate` → `InitializeSecurityContextW`
/// without input → `Proxy-Authorization: Negotiate <token>`; a second 407
/// with `Negotiate <challenge>` → the context again, with the challenge as
/// input → the answer token. Kerberos usually needs one leg, NTLM two; the
/// tunnel bounds them (`kDoorProxyLegs`, `mycelium/lib/door_proxy.dart`).
/// The legs ride one TCP connection — NTLM binds to it.
///
/// ── WHAT IS NOT BUILT ────────────────────────────────────────────────────
///
/// Digest, and a Basic login with credentials stored in the Windows
/// credential manager (`CredRead`) — the first is rare at proxies, the
/// second would be a password Cleona reads on its own (E-66 rule 2: a login
/// of Cleona's own is the last resort, offered by nobody yet).
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:mycelium/door_proxy.dart' show DoorProxyLogin;

final class _SecHandle extends Struct {
  @IntPtr()
  external int lower;
  @IntPtr()
  external int upper;
}

final class _SecBuffer extends Struct {
  @Uint32()
  external int cbBuffer;
  @Uint32()
  external int bufferType;
  external Pointer<Void> pvBuffer;
}

final class _SecBufferDesc extends Struct {
  @Uint32()
  external int ulVersion;
  @Uint32()
  external int cBuffers;
  external Pointer<_SecBuffer> pBuffers;
}

const int _credOutbound = 2; // SECPKG_CRED_OUTBOUND
const int _bufferToken = 2; // SECBUFFER_TOKEN
const int _reqAllocate = 0x100; // ISC_REQ_ALLOCATE_MEMORY
const int _nativeRep = 0x10; // SECURITY_NATIVE_DREP
const int _continueNeeded = 0x00090312; // SEC_I_CONTINUE_NEEDED
const int _completeNeeded = 0x00090313; // SEC_I_COMPLETE_NEEDED
const int _completeAndContinue = 0x00090314; // SEC_I_COMPLETE_AND_CONTINUE

/// The Windows login for a proxy named [proxyHost]; elsewhere one that
/// never answers.
DoorProxyLogin sspiLoginFor(String proxyHost) =>
    Platform.isWindows ? SspiProxyLogin(proxyHost) : const _NoLogin();

final class _NoLogin implements DoorProxyLogin {
  const _NoLogin();
  @override
  String? answer(List<String> challenges) => null;
  @override
  void close() {}
}

/// The challenge a scheme of [challenges] carries: `(scheme, token)`, the
/// token `null` on the first leg. Negotiate before NTLM; once a scheme is
/// chosen ([chosen]) only that one. `null` when none is offered.
(String, Uint8List?)? sspiChallengePick(List<String> challenges,
    {String? chosen}) {
  (String, Uint8List?)? of(String scheme) {
    for (final c in challenges) {
      final t = c.trim();
      final sp = t.indexOf(' ');
      final name = sp < 0 ? t : t.substring(0, sp);
      if (name.toLowerCase() != scheme.toLowerCase()) continue;
      if (sp < 0) return (scheme, null);
      try {
        return (scheme, base64.decode(t.substring(sp + 1).trim()));
      } on FormatException {
        return null;
      }
    }
    return null;
  }

  if (chosen != null) return of(chosen);
  return of('Negotiate') ?? of('NTLM');
}

/// One SSPI context per tunnel.
final class SspiProxyLogin implements DoorProxyLogin {
  final String proxyHost;
  String? _scheme;
  Pointer<_SecHandle>? _cred;
  Pointer<_SecHandle>? _ctx;
  bool _ctxValid = false;

  SspiProxyLogin(this.proxyHost);

  static final DynamicLibrary _lib = DynamicLibrary.open('secur32.dll');
  static final _acquire = _lib.lookupFunction<
      Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32, Pointer<Void>,
          Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<_SecHandle>,
          Pointer<Int64>),
      int Function(Pointer<Utf16>, Pointer<Utf16>, int, Pointer<Void>,
          Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<_SecHandle>,
          Pointer<Int64>)>('AcquireCredentialsHandleW');
  static final _init = _lib.lookupFunction<
      Int32 Function(
          Pointer<_SecHandle>,
          Pointer<_SecHandle>,
          Pointer<Utf16>,
          Uint32,
          Uint32,
          Uint32,
          Pointer<_SecBufferDesc>,
          Uint32,
          Pointer<_SecHandle>,
          Pointer<_SecBufferDesc>,
          Pointer<Uint32>,
          Pointer<Int64>),
      int Function(
          Pointer<_SecHandle>,
          Pointer<_SecHandle>,
          Pointer<Utf16>,
          int,
          int,
          int,
          Pointer<_SecBufferDesc>,
          int,
          Pointer<_SecHandle>,
          Pointer<_SecBufferDesc>,
          Pointer<Uint32>,
          Pointer<Int64>)>('InitializeSecurityContextW');
  static final _complete = _lib.lookupFunction<
      Int32 Function(Pointer<_SecHandle>, Pointer<_SecBufferDesc>),
      int Function(
          Pointer<_SecHandle>, Pointer<_SecBufferDesc>)>('CompleteAuthToken');
  static final _freeBuffer = _lib.lookupFunction<Int32 Function(Pointer<Void>),
      int Function(Pointer<Void>)>('FreeContextBuffer');
  static final _deleteContext = _lib.lookupFunction<
      Int32 Function(Pointer<_SecHandle>),
      int Function(Pointer<_SecHandle>)>('DeleteSecurityContext');
  static final _freeCred = _lib.lookupFunction<
      Int32 Function(Pointer<_SecHandle>),
      int Function(Pointer<_SecHandle>)>('FreeCredentialsHandle');

  @override
  String? answer(List<String> challenges) {
    final pick = sspiChallengePick(challenges, chosen: _scheme);
    if (pick == null) return null;
    // A later leg without a challenge token is a refusal, not a new start.
    if (_ctxValid && pick.$2 == null) return null;
    _scheme = pick.$1;
    final token = _step(pick.$1, pick.$2);
    return token == null ? null : '${pick.$1} ${base64.encode(token)}';
  }

  Uint8List? _step(String package, Uint8List? input) {
    if (_cred == null) {
      final cred = calloc<_SecHandle>();
      final expiry = calloc<Int64>();
      final pkg = package.toNativeUtf16();
      try {
        final st = _acquire(nullptr, pkg, _credOutbound, nullptr, nullptr,
            nullptr, nullptr, cred, expiry);
        if (st != 0) {
          calloc.free(cred);
          return null;
        }
        _cred = cred;
      } finally {
        calloc
          ..free(expiry)
          ..free(pkg);
      }
    }
    final ctx = _ctx ??= calloc<_SecHandle>();
    final target = 'HTTP/$proxyHost'.toNativeUtf16();
    final outBuf = calloc<_SecBuffer>();
    outBuf.ref
      ..cbBuffer = 0
      ..bufferType = _bufferToken
      ..pvBuffer = nullptr;
    final outDesc = calloc<_SecBufferDesc>();
    outDesc.ref
      ..ulVersion = 0
      ..cBuffers = 1
      ..pBuffers = outBuf;
    var inData = nullptr.cast<Uint8>();
    var inBuf = nullptr.cast<_SecBuffer>();
    var inDesc = nullptr.cast<_SecBufferDesc>();
    if (input != null) {
      inData = calloc<Uint8>(input.length);
      inData.asTypedList(input.length).setAll(0, input);
      inBuf = calloc<_SecBuffer>();
      inBuf.ref
        ..cbBuffer = input.length
        ..bufferType = _bufferToken
        ..pvBuffer = inData.cast();
      inDesc = calloc<_SecBufferDesc>();
      inDesc.ref
        ..ulVersion = 0
        ..cBuffers = 1
        ..pBuffers = inBuf;
    }
    final attrs = calloc<Uint32>();
    final expiry = calloc<Int64>();
    try {
      final st = _init(_cred!, _ctxValid ? ctx : nullptr, target, _reqAllocate,
          0, _nativeRep, inDesc, 0, ctx, outDesc, attrs, expiry);
      if (st != 0 &&
          st != _continueNeeded &&
          st != _completeNeeded &&
          st != _completeAndContinue) {
        return null;
      }
      _ctxValid = true;
      if (st == _completeNeeded || st == _completeAndContinue) {
        if (_complete(ctx, outDesc) != 0) return null;
      }
      final b = outBuf.ref;
      if (b.cbBuffer == 0 || b.pvBuffer == nullptr) return null;
      return Uint8List.fromList(b.pvBuffer.cast<Uint8>().asTypedList(b.cbBuffer));
    } finally {
      if (outBuf.ref.pvBuffer != nullptr) _freeBuffer(outBuf.ref.pvBuffer);
      calloc
        ..free(target)
        ..free(outBuf)
        ..free(outDesc)
        ..free(attrs)
        ..free(expiry);
      if (input != null) {
        calloc
          ..free(inData)
          ..free(inBuf)
          ..free(inDesc);
      }
    }
  }

  @override
  void close() {
    final ctx = _ctx;
    if (ctx != null) {
      if (_ctxValid) _deleteContext(ctx);
      calloc.free(ctx);
    }
    final cred = _cred;
    if (cred != null) {
      _freeCred(cred);
      calloc.free(cred);
    }
    _ctx = null;
    _cred = null;
    _ctxValid = false;
  }
}
