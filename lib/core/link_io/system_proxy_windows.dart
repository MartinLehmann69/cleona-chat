/// The proxy Windows names for a URL — WinHTTP through Dart FFI (S457 E-17
/// A; E-66 rule 1), for `system_proxy.dart`.
///
/// ── THE ORDER, AS WINDOWS ITSELF APPLIES IT ──────────────────────────────
///
/// 1. `WinHttpGetIEProxyConfigForCurrentUser` — the user's setting
///    (Settings → Network → Proxy): automatic detection, a PAC address, a
///    manual proxy with its bypass list.
/// 2. With automatic detection or a PAC address: `WinHttpGetProxyForUrl`
///    — WinHTTP finds WPAD and evaluates the PAC script itself (the
///    platform's evaluation, not one of Cleona's own). Its answer decides;
///    when it names nothing, the manual setting of step 1 holds.
/// 3. No user setting readable (a process without a user profile):
///    `WinHttpGetDefaultProxyConfiguration` — the machine setting of
///    `netsh winhttp set proxy`.
///
/// Step 2 may take seconds (WPAD over DHCP/DNS, fetching the script): it
/// runs in its own isolate, never in the host's.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

final class _IeProxyConfig extends Struct {
  @Int32()
  external int fAutoDetect;
  external Pointer<Utf16> lpszAutoConfigUrl;
  external Pointer<Utf16> lpszProxy;
  external Pointer<Utf16> lpszProxyBypass;
}

final class _AutoProxyOptions extends Struct {
  @Uint32()
  external int dwFlags;
  @Uint32()
  external int dwAutoDetectFlags;
  external Pointer<Utf16> lpszAutoConfigUrl;
  external Pointer<Void> lpvReserved;
  @Uint32()
  external int dwReserved;
  @Int32()
  external int fAutoLogonIfChallenged;
}

final class _ProxyInfo extends Struct {
  @Uint32()
  external int dwAccessType;
  external Pointer<Utf16> lpszProxy;
  external Pointer<Utf16> lpszProxyBypass;
}

const int _accessNoProxy = 1; // WINHTTP_ACCESS_TYPE_NO_PROXY
const int _accessNamedProxy = 3; // WINHTTP_ACCESS_TYPE_NAMED_PROXY
const int _autoDetect = 1; // WINHTTP_AUTOPROXY_AUTO_DETECT
const int _autoConfigUrl = 2; // WINHTTP_AUTOPROXY_CONFIG_URL
const int _detectDhcpDns = 3; // WINHTTP_AUTO_DETECT_TYPE_DHCP | _DNS_A

/// Windows' proxy list and bypass list for [url] — `null` off Windows or
/// when WinHTTP cannot be read; `(null, …)` means direct.
Future<(String?, String?)?> windowsProxyRead(Uri url) async {
  if (!Platform.isWindows) return null;
  final u = url.toString();
  return Isolate.run(() => _read(u));
}

(String?, String?)? _read(String url) {
  final winhttp = DynamicLibrary.open('winhttp.dll');
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final getIe = winhttp.lookupFunction<Int32 Function(Pointer<_IeProxyConfig>),
      int Function(Pointer<_IeProxyConfig>)>(
      'WinHttpGetIEProxyConfigForCurrentUser');
  final getDefault = winhttp.lookupFunction<Int32 Function(Pointer<_ProxyInfo>),
      int Function(Pointer<_ProxyInfo>)>('WinHttpGetDefaultProxyConfiguration');
  final open = winhttp.lookupFunction<
      Pointer<Void> Function(
          Pointer<Utf16>, Uint32, Pointer<Utf16>, Pointer<Utf16>, Uint32),
      Pointer<Void> Function(Pointer<Utf16>, int, Pointer<Utf16>,
          Pointer<Utf16>, int)>('WinHttpOpen');
  final forUrl = winhttp.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Utf16>, Pointer<_AutoProxyOptions>,
          Pointer<_ProxyInfo>),
      int Function(Pointer<Void>, Pointer<Utf16>, Pointer<_AutoProxyOptions>,
          Pointer<_ProxyInfo>)>('WinHttpGetProxyForUrl');
  final closeHandle = winhttp.lookupFunction<Int32 Function(Pointer<Void>),
      int Function(Pointer<Void>)>('WinHttpCloseHandle');
  final globalFree = kernel32.lookupFunction<
      Pointer<Void> Function(Pointer<Void>),
      Pointer<Void> Function(Pointer<Void>)>('GlobalFree');

  String? take(Pointer<Utf16> p) {
    if (p == nullptr) return null;
    final s = p.toDartString();
    globalFree(p.cast());
    return s.trim().isEmpty ? null : s;
  }

  final ie = calloc<_IeProxyConfig>();
  final info = calloc<_ProxyInfo>();
  final opts = calloc<_AutoProxyOptions>();
  final urlW = url.toNativeUtf16();
  final agent = ''.toNativeUtf16();
  var session = nullptr.cast<Void>();
  try {
    if (getIe(ie) == 0) {
      if (getDefault(info) == 0) return null;
      final named = info.ref.dwAccessType == _accessNamedProxy;
      final proxy = take(info.ref.lpszProxy);
      final bypass = take(info.ref.lpszProxyBypass);
      return (named ? proxy : null, bypass);
    }
    final auto = ie.ref.fAutoDetect != 0;
    final pac = ie.ref.lpszAutoConfigUrl;
    final manual = ie.ref.lpszProxy == nullptr
        ? null
        : ie.ref.lpszProxy.toDartString();
    final manualBypass = ie.ref.lpszProxyBypass == nullptr
        ? null
        : ie.ref.lpszProxyBypass.toDartString();
    if (auto || pac != nullptr) {
      session = open(agent, _accessNoProxy, nullptr, nullptr, 0);
      if (session != nullptr) {
        opts.ref
          ..dwFlags = (auto ? _autoDetect : 0) | (pac != nullptr ? _autoConfigUrl : 0)
          ..dwAutoDetectFlags = auto ? _detectDhcpDns : 0
          ..lpszAutoConfigUrl = pac
          ..lpvReserved = nullptr
          ..dwReserved = 0
          ..fAutoLogonIfChallenged = 1;
        if (forUrl(session, urlW, opts, info) != 0) {
          final named = info.ref.dwAccessType == _accessNamedProxy;
          final proxy = take(info.ref.lpszProxy);
          final bypass = take(info.ref.lpszProxyBypass);
          return (named ? proxy : null, bypass);
        }
      }
    }
    return (manual, manualBypass);
  } finally {
    for (final p in [
      ie.ref.lpszAutoConfigUrl,
      ie.ref.lpszProxy,
      ie.ref.lpszProxyBypass
    ]) {
      if (p != nullptr) globalFree(p.cast());
    }
    if (session != nullptr) closeHandle(session);
    calloc
      ..free(ie)
      ..free(info)
      ..free(opts)
      ..free(urlW)
      ..free(agent);
  }
}
