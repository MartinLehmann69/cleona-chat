/// Dart binding to `native/cleona_webrtc` — the browser stack of the WebRTC
/// door (D-176 (2); S461 E-20 "g-8 b": libwebrtc; build plan
/// `mycelium/berichte/S461-BAUPLAN-WEBRTC-TUER-TARNUNG.md` 1.5).
///
/// ── OPTIONAL, NOT A FALLBACK ──────────────────────────────────────────────
///
/// The library is a new native component on five platforms; each comes onto
/// `main` only with its own build evidence (CLAUDE.md rule 14 M-7). Linux
/// x86_64 carries libwebrtc m160.8195.0.1 (S462 stage 1), Android arm64-v8a
/// and Windows x86_64 too (stage 2; Android x86_64 has no prebuilt
/// libwebrtc and keeps the skeleton), the iOS device and macOS arm64 too
/// (stage 3; the iOS simulator and macOS x86_64 keep the skeleton, macOS
/// needs 14.0 like the prebuilt archive). Where a platform
/// still builds the skeleton, [WebrtcDoorNative.load] returns `null`, the
/// seam hands nothing to the delivery layer (`HostWebrtcDoor.sessionOpen`
/// stays `null`), and the node is neither a WebRTC door nor a WebRTC caller.
/// There is no Dart stand-in: a hand-made DTLS would be exactly the imitation
/// E-75 and D-176 exclude. The skeleton answers `cleona_webrtc_stack() == 0`
/// and is treated as missing.
///
/// ── THE INTERFACE (native/cleona_webrtc/include/cleona_webrtc.h) ─────────
///
/// The UDP socket stays in Dart (`webrtc_door_listener.dart`,
/// `webrtc_door_caller.dart`): the stack gets every datagram through
/// `cleona_webrtc_session_input` and hands every datagram it sends to the
/// event callback (kind 1). Data channel messages come as kind 2, the open
/// channel as kind 3, the end as kind 4. The callback runs on a thread of the
/// stack; it is a `NativeCallable.listener`, so it only posts to this
/// isolate. `data` is malloc'd by the stack and freed here with
/// `cleona_webrtc_free` after it is copied.
library;

import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'package:cleona/core/platform/app_paths.dart';
import 'package:mycelium/webrtc_door_session.dart';

/// The ABI version this binding speaks.
const int kWebrtcAbi = 1;

/// Event kinds of the callback.
const int _evOut = 1, _evMessage = 2, _evOpened = 3, _evClosed = 4;

typedef _EventC = ffi.Void Function(
    ffi.Int64 session, ffi.Int32 kind, ffi.Pointer<ffi.Uint8> data, ffi.Int32 len);

typedef _IntVoidC = ffi.Int32 Function();
typedef _IntVoidD = int Function();

typedef _CertMakeC = ffi.Int32 Function(ffi.Pointer<Utf8> cert, ffi.Int32 certCap,
    ffi.Pointer<Utf8> key, ffi.Int32 keyCap);
typedef _CertMakeD = int Function(
    ffi.Pointer<Utf8> cert, int certCap, ffi.Pointer<Utf8> key, int keyCap);

typedef _OpenC = ffi.Int64 Function(
    ffi.Int32 door,
    ffi.Pointer<Utf8> localUfrag,
    ffi.Pointer<Utf8> localPwd,
    ffi.Pointer<Utf8> remoteUfrag,
    ffi.Pointer<Utf8> remotePwd,
    ffi.Pointer<Utf8> localAddress,
    ffi.Pointer<Utf8> remoteAddress,
    ffi.Pointer<Utf8> certPem,
    ffi.Pointer<Utf8> keyPem,
    ffi.Pointer<ffi.Uint8> remoteFingerprint,
    ffi.Pointer<ffi.NativeFunction<_EventC>> onEvent);
typedef _OpenD = int Function(
    int door,
    ffi.Pointer<Utf8> localUfrag,
    ffi.Pointer<Utf8> localPwd,
    ffi.Pointer<Utf8> remoteUfrag,
    ffi.Pointer<Utf8> remotePwd,
    ffi.Pointer<Utf8> localAddress,
    ffi.Pointer<Utf8> remoteAddress,
    ffi.Pointer<Utf8> certPem,
    ffi.Pointer<Utf8> keyPem,
    ffi.Pointer<ffi.Uint8> remoteFingerprint,
    ffi.Pointer<ffi.NativeFunction<_EventC>> onEvent);

typedef _BytesC = ffi.Int32 Function(
    ffi.Int64 s, ffi.Pointer<ffi.Uint8> data, ffi.Int32 len);
typedef _BytesD = int Function(int s, ffi.Pointer<ffi.Uint8> data, int len);
typedef _CloseC = ffi.Void Function(ffi.Int64 s);
typedef _CloseD = void Function(int s);
typedef _FreeC = ffi.Void Function(ffi.Pointer<ffi.Uint8> p);
typedef _FreeD = void Function(ffi.Pointer<ffi.Uint8> p);

/// The loaded stack.
class WebrtcDoorNative {
  final _CertMakeD _certMake;
  final _OpenD _open;
  final _BytesD _input;
  final _BytesD _send;
  final _CloseD _close;
  final _FreeD _free;
  final Map<int, _Session> _sessions = {};
  late final ffi.NativeCallable<_EventC> _callback =
      ffi.NativeCallable<_EventC>.listener(_event);

  WebrtcDoorNative._(ffi.DynamicLibrary lib)
      : _certMake = lib.lookupFunction<_CertMakeC, _CertMakeD>(
            'cleona_webrtc_certificate_make'),
        _open = lib.lookupFunction<_OpenC, _OpenD>('cleona_webrtc_session_open'),
        _input =
            lib.lookupFunction<_BytesC, _BytesD>('cleona_webrtc_session_input'),
        _send =
            lib.lookupFunction<_BytesC, _BytesD>('cleona_webrtc_session_send'),
        _close =
            lib.lookupFunction<_CloseC, _CloseD>('cleona_webrtc_session_close'),
        _free = lib.lookupFunction<_FreeC, _FreeD>('cleona_webrtc_free');

  static WebrtcDoorNative? _instance;
  static bool _tried = false;

  /// The stack of this build, or `null` when there is none (file header).
  static WebrtcDoorNative? load({void Function(String)? report}) {
    if (_tried) return _instance;
    _tried = true;
    for (final open in _candidates()) {
      try {
        final lib = open();
        final abi = lib.lookupFunction<_IntVoidC, _IntVoidD>('cleona_webrtc_abi')();
        final stack =
            lib.lookupFunction<_IntVoidC, _IntVoidD>('cleona_webrtc_stack')();
        if (abi != kWebrtcAbi || stack != 1) {
          report?.call('WebRTC door: native component without a stack '
              '(abi $abi, stack $stack) — no WebRTC door in this build');
          return null;
        }
        return _instance = WebrtcDoorNative._(lib);
      } on Object {
        // next candidate
      }
    }
    report?.call('WebRTC door: no native component in this build');
    return null;
  }

  static List<ffi.DynamicLibrary Function()> _candidates() {
    if (Platform.isIOS) return [ffi.DynamicLibrary.process];
    if (Platform.isAndroid) {
      return [() => ffi.DynamicLibrary.open('libcleona_webrtc.so')];
    }
    final names = <String>[];
    if (Platform.isLinux) {
      names.add('libcleona_webrtc.so');
      try {
        names.add('${AppPaths.bundleDir}/lib/libcleona_webrtc.so');
      } catch (_) {}
      names.add('${Directory.current.path}/build/cleona_webrtc/libcleona_webrtc.so');
    } else if (Platform.isWindows) {
      names.add('cleona_webrtc.dll');
      try {
        names.add('${AppPaths.bundleDir}\\cleona_webrtc.dll');
      } catch (_) {}
    } else if (Platform.isMacOS) {
      names.add('libcleona_webrtc.dylib');
      try {
        names.add('${AppPaths.macFrameworksDir}/libcleona_webrtc.dylib');
      } catch (_) {}
    }
    return [for (final n in names) () => ffi.DynamicLibrary.open(n)];
  }

  /// The certificate maker for `HostWebrtcDoor.certificateMake`.
  Future<({String certificate, String key})?> certificateMake() async {
    const cap = 8192;
    final cert = calloc<ffi.Uint8>(cap).cast<Utf8>();
    final key = calloc<ffi.Uint8>(cap).cast<Utf8>();
    try {
      if (_certMake(cert, cap, key, cap) != 0) return null;
      return (certificate: cert.toDartString(), key: key.toDartString());
    } finally {
      calloc.free(cert);
      calloc.free(key);
    }
  }

  /// The session opener for `HostWebrtcDoor.sessionOpen`.
  WebrtcDoorSession? sessionOpen({
    required bool door,
    required String localUfrag,
    required String localPwd,
    required String remoteUfrag,
    required String remotePwd,
    required String localAddress,
    required String remoteAddress,
    String? certificate,
    String? key,
    Uint8List? remoteFingerprint,
    required WebrtcDoorEvents events,
  }) {
    final strings = [
      localUfrag, localPwd, remoteUfrag, remotePwd, localAddress,
      remoteAddress, certificate ?? '', key ?? ''
    ].map((s) => s.toNativeUtf8()).toList();
    final fp = remoteFingerprint == null
        ? ffi.nullptr.cast<ffi.Uint8>()
        : (calloc<ffi.Uint8>(remoteFingerprint.length)
          ..asTypedList(remoteFingerprint.length).setAll(0, remoteFingerprint));
    try {
      final h = _open(door ? 1 : 0, strings[0], strings[1], strings[2],
          strings[3], strings[4], strings[5], strings[6], strings[7], fp,
          _callback.nativeFunction);
      if (h <= 0) return null;
      return _sessions[h] = _Session(this, h, events);
    } finally {
      for (final s in strings) {
        calloc.free(s);
      }
      if (fp != ffi.nullptr) calloc.free(fp);
    }
  }

  void _event(int session, int kind, ffi.Pointer<ffi.Uint8> data, int len) {
    final bytes = data == ffi.nullptr || len <= 0
        ? Uint8List(0)
        : Uint8List.fromList(data.asTypedList(len));
    if (data != ffi.nullptr) _free(data);
    final s = _sessions[session];
    if (s == null) return;
    switch (kind) {
      case _evOut:
        s.events.out(bytes);
      case _evMessage:
        s.events.message(bytes);
      case _evOpened:
        s.events.opened();
      case _evClosed:
        _sessions.remove(session);
        s.events.closed();
    }
  }

  int _bytes(_BytesD f, int h, Uint8List b) {
    final p = calloc<ffi.Uint8>(b.isEmpty ? 1 : b.length);
    try {
      p.asTypedList(b.length).setAll(0, b);
      return f(h, p, b.length);
    } finally {
      calloc.free(p);
    }
  }
}

class _Session implements WebrtcDoorSession {
  final WebrtcDoorNative _n;
  final int _h;
  final WebrtcDoorEvents events;
  bool _closed = false;

  _Session(this._n, this._h, this.events);

  @override
  void input(Uint8List datagram) {
    if (!_closed) _n._bytes(_n._input, _h, datagram);
  }

  @override
  bool send(Uint8List message) =>
      !_closed && _n._bytes(_n._send, _h, message) == 0;

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _n._close(_h);
  }
}
