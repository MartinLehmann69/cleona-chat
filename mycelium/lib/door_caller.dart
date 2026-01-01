/// The caller's side of a door — the way out the platform names, `CONNECT
/// ip:443`, TLS, WebSocket, the door proof (S428; S457 E-17 A; draft
/// `berichte/S457-VORLAGE-443-VOLL.md` part A §3 "Ablauf beim
/// Eingesperrten"; E-66).
///
/// ── THE WAY OUT ──────────────────────────────────────────────────────────
///
/// E-66 rule 1: the proxy the PLATFORM names, never one this node finds by
/// itself. The ways reach this file as a [DoorProxyResolve] through
/// `HostDoor.proxyFor`, set by the seam to the platform's reading
/// (`lib/core/link_io/system_proxy.dart`); unset it is the environment
/// (`https_proxy`, `no_proxy`). The ways are tried in the platform's order;
/// the first tunnel that stands ends the knock. Through a proxy the tunnel
/// is opened by hand (`door_proxy.dart`) so that a 407 can be answered by
/// the platform's login; a refusal ends the way with its cause in the log
/// (E-66 rule 2).
///
/// ── WHAT GOES OUT ────────────────────────────────────────────────────────
///
/// No `User-Agent`, no `Origin`, the bare address in the URL (no name). The
/// certificate is not checked against an authority: the door is proven by
/// the shell handshake inside the tunnel (§4.2), and a door has no name.
library;

import 'dart:async';
import 'dart:io';

import 'package:mycelium/door_entry.dart';
import 'package:mycelium/door_proof.dart';
import 'package:mycelium/door_proxy.dart';
import 'package:mycelium/door_route.dart';

/// How long a knock may take on one way — TCP, proxy, TLS and upgrade
/// together.
const Duration kDoorKnockWithin = Duration(seconds: 15);

/// The ways the platform names are tried up to this many.
const int kDoorWaysAtMost = 3;

/// The ways of the environment — what a platform without its own proxy
/// reading has.
Future<List<DoorProxy>> doorProxiesFromEnvironment(Uri u) async =>
    doorProxiesParse(HttpClient.findProxyFromEnvironment(u));

/// Knocks at [door] and, when it opens, hands the tunnel to [route] under
/// the door's address and port. `true` when the tunnel stands. Never throws.
Future<bool> doorKnock(DoorRoute route, DoorEntry door,
    {DoorProxyResolve? proxyFor,
    Duration within = kDoorKnockWithin,
    void Function()? onEnd,
    void Function(String)? report}) async {
  final ip = InternetAddress.fromRawAddress(door.address.address);
  final port = door.address.port;
  if (route.has(ip, port)) return true;
  final host =
      ip.type == InternetAddressType.IPv6 ? '[${ip.address}]' : ip.address;
  List<DoorProxy> ways;
  try {
    ways = await (proxyFor ?? doorProxiesFromEnvironment)(
            Uri.parse('https://$host:$port/'))
        .timeout(within);
  } on Object catch (e) {
    report?.call('Door: the platform named no way out ($e) — direct');
    ways = const [];
  }
  if (ways.isEmpty) ways = const [DoorProxy.direct()];
  for (final way in ways.take(kDoorWaysAtMost)) {
    if (await _knockVia(route, door, ip, host, port, way, within,
        onEnd: onEnd, report: report)) {
      return true;
    }
  }
  return false;
}

Future<bool> _knockVia(DoorRoute route, DoorEntry door, InternetAddress ip,
    String host, int port, DoorProxy way, Duration within,
    {void Function()? onEnd, void Function(String)? report}) async {
  // The connection is made here, not by the client: the client sees a
  // direct TLS socket (`connectionFactory` with `DIRECT` hands it over
  // as it is) and speaks the upgrade on it.
  final client = HttpClient()
    ..userAgent = null
    ..connectionTimeout = within
    ..findProxy = ((_) => 'DIRECT')
    ..connectionFactory = (_, __, ___) async => ConnectionTask.fromSocket(
        _tlsTo(ip, '$host:$port', port, way, within), () {});
  try {
    final ws = await WebSocket.connect('wss://$host:$port/',
            customClient: client)
        .timeout(within);
    ws.add(doorProofBuild(door.key));
    if (!route.attach(ws, ip, port, onEnd: onEnd)) {
      unawaited(ws.close().then((_) {}, onError: (_) {}));
      return false;
    }
    report?.call('Door: tunnel to $door stands ($way)');
    return true;
  } on Object catch (e) {
    // E-66 rule 2: a refusal ends the way with a cause that can be named.
    report?.call('Door: $door not reached via $way ($e)');
    return false;
  } finally {
    client.close();
  }
}

/// TLS to the door — directly, or inside the proxy's tunnel. The
/// certificate is taken as it is (file header).
Future<SecureSocket> _tlsTo(InternetAddress ip, String target, int port,
    DoorProxy way, Duration within) async {
  if (way.direct) {
    return SecureSocket.connect(ip, port,
        timeout: within, onBadCertificate: (_) => true);
  }
  final tunnel = await doorProxyConnect(way, target, within: within);
  return SecureSocket.secure(tunnel,
      host: ip.address, onBadCertificate: (_) => true);
}
