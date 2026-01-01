/// The proxy the platform names for a URL — the resolver behind
/// `HostDoor.proxyFor` (S457 E-17 A; E-66 rule 1: the proxy the platform
/// knows, including the login the platform performs; no proxy finding and
/// no PAC interpreter of Cleona's own).
///
/// ── PER PLATFORM ─────────────────────────────────────────────────────────
///
/// | Platform | Source | Login on 407 |
/// |---|---|---|
/// | Windows | WinHTTP: the user's setting, WPAD and PAC evaluated by WinHTTP (`system_proxy_windows.dart`) | Negotiate/NTLM through SSPI with the user's logon (`sspi_proxy_login.dart`); Basic only from the environment |
/// | macOS, iOS | CFNetwork: the system's setting, PAC evaluated by CFNetwork (`system_proxy_apple.dart`) | Basic when the setting carries user and password; Negotiate/NTLM not built |
/// | Android | `java.net.ProxySelector` of the app process, PAC included, over the channel `chat.cleona/update` ([androidProxyFor], set by the app) | none (Android names no login) |
/// | Linux, the daemon elsewhere | the environment (`https_proxy`, `no_proxy`) | Basic from `user:pass@` |
///
/// Whatever fails or names nothing: the environment, then direct. Read at
/// a knock only — at the end of a round with no answering neighbour — never
/// on a clock.
library;

import 'dart:io';

import 'package:cleona/core/link_io/system_proxy_apple.dart';
import 'package:cleona/core/link_io/sspi_proxy_login.dart' show sspiLoginFor;
import 'package:cleona/core/link_io/system_proxy_windows.dart';
import 'package:mycelium/door_proxy.dart';

/// Android: the app's reading — one entry per way, `"DIRECT"` or
/// `"host:port"`. Set by the Flutter app (`lib/main.dart`); `null` in the
/// daemon.
Future<List<String>?> Function(String url)? androidProxyFor;

/// The ways out the platform names for [url], in its order.
Future<List<DoorProxy>> systemProxyFor(Uri url) async {
  try {
    if (Platform.isWindows) {
      final w = await windowsProxyRead(url);
      if (w != null) return winHttpProxiesParse(w.$1, w.$2, url);
    } else if (Platform.isMacOS || Platform.isIOS) {
      final a = await appleProxyRead(url);
      if (a != null) return appleProxiesParse(a);
    } else if (Platform.isAndroid) {
      final names = await androidProxyFor?.call(url.toString());
      if (names != null) return androidProxiesParse(names);
    }
  } on Object {
    // the platform's reading failed: the environment below
  }
  return doorProxiesParse(HttpClient.findProxyFromEnvironment(url));
}

/// Android's answer: `"DIRECT"` or `"host:port"` per way.
List<DoorProxy> androidProxiesParse(List<String> names) {
  final out = <DoorProxy>[];
  for (final n in names) {
    if (n == 'DIRECT') {
      out.add(const DoorProxy.direct());
    } else {
      final p = doorProxyParseOne(n);
      if (p != null) out.add(p);
    }
  }
  return out.isEmpty ? const [DoorProxy.direct()] : out;
}

/// WinHTTP's proxy list for [url]: `lpszProxy` (`host:port`, or
/// `http=h:p;https=h:p`, entries split by `;` or blanks) and
/// `lpszProxyBypass` (`<local>` and wildcards). `null` or empty: direct.
/// Every proxy gets the SSPI login for its own name ([login], default the
/// Windows one).
List<DoorProxy> winHttpProxiesParse(String? proxy, String? bypass, Uri url,
    {DoorProxyLogin Function(String proxyHost)? login}) {
  const direct = [DoorProxy.direct()];
  if (proxy == null || proxy.trim().isEmpty) return direct;
  if (winHttpBypassed(bypass, url.host)) return direct;
  final make = login ?? sspiLoginFor;
  final out = <DoorProxy>[];
  for (final e in proxy.split(RegExp(r'[;\s]+'))) {
    if (e.isEmpty) continue;
    final eq = e.indexOf('=');
    var value = e;
    if (eq >= 0) {
      // A scheme-bound entry counts only for the scheme of the URL.
      if (e.substring(0, eq).toLowerCase() != url.scheme.toLowerCase()) {
        continue;
      }
      value = e.substring(eq + 1);
    }
    final p = doorProxyParseOne(value);
    if (p == null) continue;
    final host = p.host!;
    out.add(DoorProxy(host, p.port,
        user: p.user, password: p.password, login: () => make(host)));
  }
  return out.isEmpty ? direct : out;
}

/// Whether [host] is in a WinHTTP bypass list: `<local>` for names without
/// a dot, otherwise the wildcard patterns (`*.corp`, `10.*`).
bool winHttpBypassed(String? bypass, String host) {
  if (bypass == null) return false;
  final h = host.toLowerCase();
  for (final raw in bypass.split(RegExp(r'[;\s]+'))) {
    final b = raw.trim().toLowerCase();
    if (b.isEmpty) continue;
    if (b == '<local>') {
      if (!h.contains('.') && !h.contains(':')) return true;
      continue;
    }
    final re = RegExp('^${b.split('*').map(RegExp.escape).join('.*')}\$');
    if (re.hasMatch(h)) return true;
  }
  return false;
}

/// CFNetwork's ways, read into maps by `system_proxy_apple.dart`: `type`
/// (`none`, `http`, `https`, others skipped), `host`, `port`, `user`,
/// `password`. A user counts only with its password (Basic needs both).
List<DoorProxy> appleProxiesParse(List<Map<String, Object?>> ways) {
  final out = <DoorProxy>[];
  for (final w in ways) {
    final type = w['type'];
    if (type == 'none') {
      out.add(const DoorProxy.direct());
      continue;
    }
    if (type != 'http' && type != 'https') continue;
    final host = w['host'];
    final port = w['port'];
    if (host is! String || host.isEmpty) continue;
    final user = w['user'];
    final password = w['password'];
    final withLogin = user is String && password is String;
    out.add(DoorProxy(host, port is int && port > 0 ? port : 80,
        user: withLogin ? user : null,
        password: withLogin ? password : null));
  }
  return out.isEmpty ? const [DoorProxy.direct()] : out;
}
