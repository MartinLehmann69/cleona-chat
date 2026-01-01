/// What the NAT assistant reads before it opens (§25.9, S447 B-2/B-5/B-7).
///
/// One place for the three things every opening path needs from the router's
/// answer (`RouterReport`, network statistics): the own address in the
/// router's network, whether IPv4 is evidenced behind CGNAT/DS-Lite, and the
/// router model the UPnP device description named. Read from the service —
/// over IPC from the daemon, in-process directly; no packet of its own.
library;

import 'package:cleona/core/ipc/ipc_client.dart';
import 'package:cleona/core/platform/router_db.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/core/stats/network_stats.dart';

/// The router's answer as the service holds it, `null` if it has none (no
/// host started, an older daemon, the IPC call failed).
Future<RouterReport?> natRouterReport(ICleonaService service) async {
  try {
    final stats = service is IpcClient
        ? await service.fetchNetworkStats()
        : service.getNetworkStats();
    return stats.router;
  } catch (_) {
    return null;
  }
}

/// The local address the assistant names for a forward: the own IPv4 in the
/// router's network when the service knows it (B-5), else the first dialable
/// address as before.
String? natWizardLocalIp(ICleonaService service, RouterReport? report) =>
    report?.lanIpv4 ??
    (service.localIps.isNotEmpty ? service.localIps.first : null);

/// The router model from the UPnP device description already read (B-7), for
/// the preselection in step 2; `null` when none was read.
UpnpRouterInfo? natDetectedRouter(RouterReport? report) {
  final info = report?.routerInfo;
  if (info == null) return null;
  final r = UpnpRouterInfo.fromJson(info);
  return r.isEmpty ? null : r;
}
