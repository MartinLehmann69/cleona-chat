/// The router's answer as the NAT assistant and the network statistics show
/// it — v4_2 §25.9 "UPnP/PCP status, router info" (S447 B-2, B-5, B-7).
///
/// Built from what the host's router mapping and the read interfaces already
/// hold when someone looks: no packet, no clock of its own (§25.10, working
/// rule 5). The service reads the live objects and hands their values in;
/// this file decides only what they mean, so a smoke can check every case
/// without a router.
library;

import 'dart:io';

import 'package:cleona/core/link_io/ipv6_pinhole.dart'
    show Ipv6Pinhole, PinholeOutcome;
import 'package:cleona/core/link_io/nat_pmp.dart'
    show parseDefaultRouteInterface;
import 'package:cleona/core/link_io/port_mapper.dart' show PortMapperState;
import 'package:cleona/core/stats/network_stats.dart';
import 'package:cleona/core/util/local_addresses.dart';

/// The answer for one host, from the values of its router mapping.
///
/// [switchOn] `null`: no mapping was built yet (no edge) — nothing asked.
/// [ipv4State] the IPv4 coordinator's state; `failed` means asked to its end
/// and nothing granted. [upnpStatus]/[pcpStatus] say whether a router
/// refused ('rejected') or nobody answered. [pinhole] is the IPv6 outcome of
/// this edge. [routerOutside] is the outer IPv4 of a granted mapping,
/// [carrierOutside] the carrier-shared outer IPv4 of a grant that was not
/// taken as a mapping (`PortMapper.carrierOutsideIp`, S447 B-8): the router
/// did grant — shown as such — and the address is the CGNAT evidence.
/// [routerAddress] is the router's LAN address, [routerInfo] the UPnP device
/// description already read.
RouterReport routerReportFrom({
  required bool? switchOn,
  required PortMapperState? ipv4State,
  required bool ipv4Granted,
  required bool ipv6Granted,
  required String? upnpStatus,
  required String? pcpStatus,
  required PinholeOutcome? pinhole,
  required String? routerOutside,
  String? carrierOutside,
  required String? routerAddress,
  required Map<String, dynamic>? routerInfo,
  required Iterable<NetworkInterface> interfaces,
  String? defaultRouteInterface,
}) {
  String answerIpv4() {
    if (switchOn == false) return kRouterOff;
    if (ipv4Granted || carrierOutside != null) return kRouterGranted;
    if (switchOn == null || ipv4State != PortMapperState.failed) {
      return kRouterNotAsked;
    }
    if (upnpStatus == 'rejected' || pcpStatus == 'rejected') {
      return kRouterRefused;
    }
    return kRouterNoAnswer;
  }

  String answerIpv6() {
    if (switchOn == false) return kRouterOff;
    if (ipv6Granted) return kRouterGranted;
    return switch (pinhole) {
      null => kRouterNotAsked,
      PinholeOutcome.granted => kRouterNotAsked, // lapsed since
      PinholeOutcome.refused => kRouterRefused,
      PinholeOutcome.firewallOff => kRouterFirewallOff,
      PinholeOutcome.noGlobalIpv6 => kRouterNoIpv6,
      PinholeOutcome.noAnswer => kRouterNoAnswer,
    };
  }

  final info = <String, String>{
    if (routerInfo != null)
      for (final e in routerInfo.entries)
        if (e.value is String && (e.value as String).isNotEmpty)
          e.key: e.value as String,
  };
  return RouterReport(
    ipv4: answerIpv4(),
    ipv6: answerIpv6(),
    carrierNat: carrierSharedIpv4Evidenced(interfaces,
        routerOutside: carrierOutside ?? (ipv4Granted ? routerOutside : null)),
    lanIpv4: routerFacingIpv4(interfaces,
        defaultRouteInterface: defaultRouteInterface, router: routerAddress),
    routerInfo: info.isEmpty ? null : info,
  );
}

/// The IPv6 half's answer at this edge, `null` without a mapping.
PinholeOutcome? pinholeOutcomeOf(Ipv6Pinhole? pinhole) => pinhole?.outcome;

/// The interface of the IPv4 default route, read from `/proc/net/route`
/// where the platform has it and lets the app read it (Linux; Android only
/// where readable). `null` elsewhere — Windows, macOS, iOS have no such
/// file, and no subprocess is started for it (same reasoning as
/// `detectGatewayIp`).
String? defaultRouteInterfaceNow() {
  try {
    final f = File('/proc/net/route');
    if (!f.existsSync()) return null;
    return parseDefaultRouteInterface(f.readAsStringSync());
  } catch (_) {
    return null;
  }
}
