/// The proxy macOS and iOS name for a URL — CFNetwork through Dart FFI
/// (S457 E-17 A; E-66 rule 1), for `system_proxy.dart`.
///
/// ── THE READING ──────────────────────────────────────────────────────────
///
/// `CFNetworkCopySystemProxySettings` (the system's setting: manual,
/// automatic, PAC) → `CFNetworkCopyProxiesForURL` (the ways for this URL,
/// in the system's order). A way of type "PAC URL" is handed to
/// `CFNetworkExecuteProxyAutoConfigurationURL` — CFNetwork fetches and
/// evaluates the script itself, on a run loop of the reading's own isolate
/// (at most [kApplePacWithin]); its ways take the PAC entry's place. A PAC
/// script given inline (type "PAC JavaScript") is not evaluated: it is
/// skipped like SOCKS.
///
/// Each way leaves as a map (`type`, `host`, `port`, `user`, `password`)
/// that `appleProxiesParse` turns into the ways of the knock. A password
/// appears only where the setting itself carries one; one held in the
/// keychain is not read (E-66 rule 2).
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

/// How long CFNetwork may take for a PAC script (fetch and evaluation).
const double kApplePacWithin = 10.0;

const int _utf8 = 0x08000100; // kCFStringEncodingUTF8
const int _sInt32 = 3; // kCFNumberSInt32Type

/// The ways of macOS/iOS for [url] as maps — `null` elsewhere or when
/// CFNetwork cannot be read.
Future<List<Map<String, Object?>>?> appleProxyRead(Uri url) async {
  if (!Platform.isMacOS && !Platform.isIOS) return null;
  final u = url.toString();
  return Isolate.run(() => _AppleProxy().read(u));
}

final class _StreamClientContext extends Struct {
  @IntPtr()
  external int version;
  external Pointer<Void> info;
  external Pointer<Void> retain;
  external Pointer<Void> release;
  external Pointer<Void> copyDescription;
}

typedef _PacCallbackC = Void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>);

final class _AppleProxy {
  final DynamicLibrary cf = DynamicLibrary.open(
      '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation');
  final DynamicLibrary net = DynamicLibrary.open(
      '/System/Library/Frameworks/CFNetwork.framework/CFNetwork');

  late final _string = cf.lookupFunction<
      Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>, Uint32),
      Pointer<Void> Function(
          Pointer<Void>, Pointer<Utf8>, int)>('CFStringCreateWithCString');
  late final _url = cf.lookupFunction<
      Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Void>),
      Pointer<Void> Function(
          Pointer<Void>, Pointer<Void>, Pointer<Void>)>('CFURLCreateWithString');
  late final _release = cf.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('CFRelease');
  late final _count = cf.lookupFunction<IntPtr Function(Pointer<Void>),
      int Function(Pointer<Void>)>('CFArrayGetCount');
  late final _at = cf.lookupFunction<Pointer<Void> Function(Pointer<Void>, IntPtr),
      Pointer<Void> Function(Pointer<Void>, int)>('CFArrayGetValueAtIndex');
  late final _get = cf.lookupFunction<
      Pointer<Void> Function(Pointer<Void>, Pointer<Void>),
      Pointer<Void> Function(Pointer<Void>, Pointer<Void>)>('CFDictionaryGetValue');
  late final _cString = cf.lookupFunction<
      Uint8 Function(Pointer<Void>, Pointer<Utf8>, IntPtr, Uint32),
      int Function(Pointer<Void>, Pointer<Utf8>, int, int)>('CFStringGetCString');
  late final _number = cf.lookupFunction<
      Uint8 Function(Pointer<Void>, IntPtr, Pointer<Void>),
      int Function(Pointer<Void>, int, Pointer<Void>)>('CFNumberGetValue');
  late final _equal = cf.lookupFunction<Uint8 Function(Pointer<Void>, Pointer<Void>),
      int Function(Pointer<Void>, Pointer<Void>)>('CFEqual');
  late final _loopCurrent = cf.lookupFunction<Pointer<Void> Function(),
      Pointer<Void> Function()>('CFRunLoopGetCurrent');
  late final _loopAdd = cf.lookupFunction<
      Void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>),
      void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)>('CFRunLoopAddSource');
  late final _loopRemove = cf.lookupFunction<
      Void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>),
      void Function(
          Pointer<Void>, Pointer<Void>, Pointer<Void>)>('CFRunLoopRemoveSource');
  late final _loopRun = cf.lookupFunction<Int32 Function(Pointer<Void>, Double, Uint8),
      int Function(Pointer<Void>, double, int)>('CFRunLoopRunInMode');
  late final _loopStop = cf.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('CFRunLoopStop');
  late final _invalidate = cf.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('CFRunLoopSourceInvalidate');
  late final _settings = net.lookupFunction<Pointer<Void> Function(),
      Pointer<Void> Function()>('CFNetworkCopySystemProxySettings');
  late final _forUrl = net.lookupFunction<
      Pointer<Void> Function(Pointer<Void>, Pointer<Void>),
      Pointer<Void> Function(Pointer<Void>, Pointer<Void>)>('CFNetworkCopyProxiesForURL');
  late final _executePac = net.lookupFunction<
      Pointer<Void> Function(Pointer<Void>, Pointer<Void>,
          Pointer<NativeFunction<_PacCallbackC>>, Pointer<_StreamClientContext>),
      Pointer<Void> Function(
          Pointer<Void>,
          Pointer<Void>,
          Pointer<NativeFunction<_PacCallbackC>>,
          Pointer<_StreamClientContext>)>('CFNetworkExecuteProxyAutoConfigurationURL');

  Pointer<Void> _key(String name) => net.lookup<Pointer<Void>>(name).value;
  late final kType = _key('kCFProxyTypeKey');
  late final kHost = _key('kCFProxyHostNameKey');
  late final kPort = _key('kCFProxyPortNumberKey');
  late final kUser = _key('kCFProxyUsernameKey');
  late final kPassword = _key('kCFProxyPasswordKey');
  late final kPacUrl = _key('kCFProxyAutoConfigurationURLKey');
  late final kNone = _key('kCFProxyTypeNone');
  late final kHttp = _key('kCFProxyTypeHTTP');
  late final kHttps = _key('kCFProxyTypeHTTPS');
  late final kPac = _key('kCFProxyTypeAutoConfigurationURL');

  Pointer<Void> _cf(String s) {
    final c = s.toNativeUtf8();
    try {
      return _string(nullptr, c, _utf8);
    } finally {
      calloc.free(c);
    }
  }

  String? _text(Pointer<Void> s) {
    if (s == nullptr) return null;
    final buf = calloc<Uint8>(1024).cast<Utf8>();
    try {
      return _cString(s, buf, 1024, _utf8) != 0 ? buf.toDartString() : null;
    } finally {
      calloc.free(buf);
    }
  }

  int? _int(Pointer<Void> n) {
    if (n == nullptr) return null;
    final v = calloc<Int32>();
    try {
      return _number(n, _sInt32, v.cast()) != 0 ? v.value : null;
    } finally {
      calloc.free(v);
    }
  }

  bool _is(Pointer<Void> a, Pointer<Void> b) =>
      a != nullptr && _equal(a, b) != 0;

  List<Map<String, Object?>>? read(String url) {
    final settings = _settings();
    if (settings == nullptr) return null;
    final urlString = _cf(url);
    final target = _url(nullptr, urlString, nullptr);
    try {
      if (target == nullptr) return null;
      final list = _forUrl(target, settings);
      if (list == nullptr) return null;
      try {
        return _ways(list, target, pacAllowed: true);
      } finally {
        _release(list);
      }
    } finally {
      if (target != nullptr) _release(target);
      _release(urlString);
      _release(settings);
    }
  }

  List<Map<String, Object?>> _ways(Pointer<Void> list, Pointer<Void> target,
      {required bool pacAllowed}) {
    final out = <Map<String, Object?>>[];
    for (var i = 0; i < _count(list); i++) {
      final d = _at(list, i);
      final type = _get(d, kType);
      if (_is(type, kPac)) {
        if (pacAllowed) out.addAll(_pac(_get(d, kPacUrl), target));
        continue;
      }
      out.add({
        'type': _is(type, kNone)
            ? 'none'
            : _is(type, kHttps)
                ? 'https'
                : _is(type, kHttp)
                    ? 'http'
                    : 'other',
        'host': _text(_get(d, kHost)),
        'port': _int(_get(d, kPort)),
        'user': _text(_get(d, kUser)),
        'password': _text(_get(d, kPassword)),
      });
    }
    return out;
  }

  /// CFNetwork evaluates the PAC script at [pacUrl] for [target] on a run
  /// loop of this isolate's thread; the callback stops it.
  List<Map<String, Object?>> _pac(Pointer<Void> pacUrl, Pointer<Void> target) {
    if (pacUrl == nullptr) return const [];
    final found = <Map<String, Object?>>[];
    final loop = _loopCurrent();
    late final NativeCallable<_PacCallbackC> callback;
    callback = NativeCallable<_PacCallbackC>.isolateLocal(
        (Pointer<Void> _, Pointer<Void> list, Pointer<Void> error) {
      if (list != nullptr && error == nullptr) {
        found.addAll(_ways(list, target, pacAllowed: false));
      }
      _loopStop(loop);
    });
    final context = calloc<_StreamClientContext>();
    final mode = _cf('chat.cleona.door.pac');
    try {
      final source =
          _executePac(pacUrl, target, callback.nativeFunction, context);
      if (source == nullptr) return const [];
      _loopAdd(loop, source, mode);
      _loopRun(mode, kApplePacWithin, 0);
      // Out of time or answered: the source never fires again — the
      // callback is closed below.
      _loopRemove(loop, source, mode);
      _invalidate(source);
      _release(source);
      return found;
    } finally {
      _release(mode);
      calloc.free(context);
      callback.close();
    }
  }
}
