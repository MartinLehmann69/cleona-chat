/// Port Mapper — the coordinator over NAT-PMP/PCP and UPnP/IGD.
///
/// ── WHERE THIS FILE COMES FROM (S373) ──────────────────────────────────
///
/// Like its two building blocks next to it: until the CUT of 31.08.2026 it stood
/// as `lib/core/network/port_mapper.dart` in the V3 tree and fell with it.
/// Bringing it back approved by the owner on 07.09.2026.
///
/// ONE DIFFERENCE FROM THE V3 VERSION, and it is the only substantive one: back then it
/// was passed a `NatTraversal` and wrote its
/// status signals there (§27.9.1: `upnpStatus`, `pcpStatus`,
/// `upnpRouterInfoJson`). This class no longer exists in V4.1. The three
/// signals have therefore become fields of THIS class — they arise here,
/// they are read here, and there is no third place where they
/// could become outdated.
///
/// ── WHAT IT DOES ─────────────────────────────────────────────────────
///
/// Both protocols run SIDE BY SIDE, not one after the other; the first
/// result wins, on a tie NAT-PMP/PCP (it is the cheaper and
/// the more precise one — it delivers the outer address in the same dialogue). The
/// renewal runs at half lifetime. A UPnP renewal has exactly ONE retry
/// after 5 s; a NAT-PMP/PCP renewal is ONE request to the gateway that
/// granted, without retry (S435 E-9, v4_2 §5.4: "one packet into the local
/// segment per granted lifetime"). After that the mapping counts as lost
/// and the event stream says so; the next edge (start, network change)
/// asks again.
///
/// ── A TIMER THAT KEEPS THE VM ALIVE ────────────────────────
///
/// [dispose] IS MANDATORY. The renewal timer is a `Timer` with a
/// duration of up to one hour, and a pending timer keeps the
/// Dart VM alive — the same trap for which `V41Runtime.entryPersist`
/// stands in the return value of `startV41Node` at all. A daemon that
/// forgets this call does not terminate after `stopAll()` for up to an
/// hour.
///
/// ── PACKET COUNT (working rule #5) ─────────────────────────────────────
///
/// It stands with the two building blocks. Summarised, per detection run:
/// in the FAVOURABLE case (gateway answers, IGD in the own segment) 2
/// NAT-PMP datagrams + 6 SSDP datagrams + 3 HTTP/SOAP requests; in the
/// WORST case (nothing answers) 2 NAT-PMP/PCP datagrams to the own gateway
/// over about four seconds (S435 E-9, v4_2 §7.3: "A mapping that fails
/// costs two packets in the local segment"; until S435: 37 datagrams to up
/// to three addresses over around eight and a half minutes), 12 SSDP
/// datagrams and the hop probe. A router that REFUSES (a NAT-PMP/PCP result
/// code other than success, a SOAP fault) is not asked again — neither for
/// the mapping nor for its outside address (S436 E-10, G5-U5; until S437 the
/// failure branch asked it once more for the external address, S377 W-2,
/// and nobody read the answer). A detection run occurs at node start and afterwards
/// only on a NETWORK CHANGE. Ongoing operation: 1 datagram per half
/// lifetime, i.e. with the default of 7200 s one packet per hour. There is
/// no polling.
///
/// SINCE S380 THE NAT-PMP/PCP PATH IS WAVED OFF when UPnP delivers a
/// mapping first — three SOAP requests, in the field 3.2 s: `requestMapping`
/// asks before every request whether it is still worthwhile.
///
/// SINCE S376 (P2-1) the second mapping for TCP is added — namely
/// ONLY after a successful UDP mapping, with exactly one datagram
/// or one SOAP request without retry. The worst case therefore stays
/// at 2; the favourable one goes from 2 to 3 datagrams (or from 3
/// to 4 SOAP requests). If the gateway refuses the TCP half, the
/// RENEWAL passes `tryTcp: false` through — otherwise a gateway without
/// TCP mappings would cost a useless datagram per hour, permanently.
///
/// ── THE GENERATION COUNTER (S376, P2-2) ─────────────────────────────
///
/// A detection run took until S435 in the worst case eight and a half
/// minutes (RFC 6886 backoff); since S435 E-9 the NAT-PMP/PCP half takes
/// about four seconds, the UPnP half its SSDP rounds and SOAP requests. A
/// network change during a run stays possible, and then it is the normal
/// case, not the special case — exactly for that there is `onNetworkChanged`.
///
/// Until 08.09.2026 [start] only checked `_disposed` after the `await Future.wait`.
/// [reset] does not abort the running run (there is in
/// Dart no cancellation for a `Future`) and sets the state to
/// `idle`, whereby the lock `_state == acquiring` at the start of [start]
/// let the SECOND run through. Two runs then ran side by side,
/// and the OLD one typically came back first — it had been running longer, after all.
/// Its `_setMapping` set `mappingAcquired`, the seam set
/// `portMappingConfirmed = true` and called `announceOwnEntry(vorrangig:
/// true)`. The entry board then carried the outer address of the
/// OLD network, announced with priority, and the node counted as proven
/// reachable.
///
/// [generation] turns this into a question with an answer: every run remembers
/// its number and checks it after EVERY `await`. [start] increments
/// it, [stop] increments it (and thus also [reset], which only calls
/// `stop`). What comes back too late no longer stores its results
/// — neither the mapping nor the status signals of the NAT assistant.
///
/// THIS ALSO APPLIES TO THE RENEWAL. `_scheduleRenewal` remembers the
/// generation when scheduling; if the timer fires after a network change,
/// it belongs to the old one and does nothing.
library;

import 'dart:async';

import 'package:cleona/core/link_io/nat_pmp.dart';
import 'package:cleona/core/link_io/upnp_igd.dart';
import 'package:cleona/core/util/local_addresses.dart' show isCarrierSharedIpv4;

// ── Events ──────────────────────────────────────────────────────────

/// Port mapper event types.
enum PortMapperEventType {
  mappingAcquired,
  mappingRenewed,
  mappingLost,
  externalIpDiscovered,
}

/// Event emitted by PortMapper when state changes.
class PortMapperEvent {
  final PortMapperEventType type;
  final PortMappingResult? mapping;
  final String? externalIp;
  final String? source; // 'nat-pmp', 'pcp', 'upnp'

  PortMapperEvent({
    required this.type,
    this.mapping,
    this.externalIp,
    this.source,
  });

  @override
  String toString() => 'PortMapperEvent($type, mapping=$mapping, '
      'ip=$externalIp, source=$source)';
}

// ── Port Mapper State ───────────────────────────────────────────────

/// Current state of the port mapper.
enum PortMapperState {
  idle,
  acquiring,
  mapped,
  failed,
  disposed,
}

// ── Port Mapper ─────────────────────────────────────────────────────

/// Coordinates NAT-PMP/PCP and UPnP/IGD for port mapping.
class PortMapper {
  final int internalPort;
  final int requestedExternalPort;
  final int requestedLifetime;

  final void Function(String)? _log;
  final NatPmpClient _natPmp;
  final UpnpIgdClient _upnp;

  PortMapperState _state = PortMapperState.idle;
  PortMapperState get state => _state;

  PortMappingResult? _activeMapping;
  String? _mappingSource; // 'nat-pmp', 'pcp', 'upnp'

  Timer? _renewalTimer;
  bool _disposed = false;

  /// The number of the currently valid run. See file header.
  ///
  /// A run counts as outdated as soon as this number has changed;
  /// it may then no longer write anything and no longer report anything.
  int _generation = 0;

  /// Visible for the gate: without it
  /// `smoke_port_mapping_wired` would have to measure the race by its effect, and
  /// an effect that only sometimes occurs is no guard.
  int get generation => _generation;

  // ── The signals of the NAT assistant (§27.9.1) ─────────────────────
  //
  // In V3 they lay on `NatTraversal`. The class no longer exists;
  // the signals arise here and are read here.
  //
  //   `pcpStatus`   — 'ok' | 'rejected' (gateway answered with an error
  //                 code) | 'failed' (no answer) | null (not yet attempted)
  //   `upnpStatus`  — 'ok' | 'rejected' (IGD present, mapping refused)
  //                 | 'unavailable' (no IGD found) | null
  //
  // The difference between 'rejected' and 'unavailable' is the whole
  // point: §27.9.2 step 2 tells the user in the first case "UPnP is switched off
  // on your router" and in the second "your router does not speak
  // UPnP". Two different instructions.
  String? _pcpStatus;
  String? get pcpStatus => _pcpStatus;

  String? _upnpStatus;
  String? get upnpStatus => _upnpStatus;

  /// The outer IPv4 a router reported for a mapping it granted, when that
  /// address is carrier-shared (`100.64/10` CGNAT, `192.0.0.0/29` DS-Lite;
  /// S447 B-8). Such a grant is no mapping: nobody outside reaches the
  /// device under it, and an address behind carrier IPv4 CGNAT is never
  /// advertised (v4_2 §31.3, §11.9). It is kept only as the evidence of
  /// the CGNAT note (`carrierSharedIpv4Evidenced`); cleared at every run.
  String? _carrierOutsideIp;
  String? get carrierOutsideIp => _carrierOutsideIp;

  /// Manufacturer/model from the UPnP `rootDesc`, as soon as one has been read.
  /// Shape like `UpnpRouterInfo.toJson` (`lib/core/platform/router_db.dart`).
  Map<String, dynamic>? get upnpRouterInfoJson => _upnp.lastRouterInfoJson;

  /// The LAN address of the router that answered this device — the gateway
  /// that granted by NAT-PMP/PCP, else the host of the IGD found by UPnP;
  /// `null` while no router answered. Read by the NAT assistant to name the
  /// own address in the router's network (S447 B-5); no packet of its own.
  String? get routerAddress {
    final gw = _activeMapping?.gatewayIp;
    if (gw != null && gw.isNotEmpty) return gw;
    for (final d in _upnp.lastDiscoveredDevices) {
      final host = Uri.tryParse(d.baseUrl)?.host;
      if (host != null && host.isNotEmpty) return host;
    }
    return null;
  }

  // ── The quiet door's TCP 443 (S457 A, E-17 A-F2) ───────────────────
  //
  // A door asks the router that granted the data port's mapping for TCP
  // [doorExternalPort] → its listener, with ONE request ([mapDoor]) — and
  // only in a generation in which that mapping stands, so only after an
  // edge at which the router was asked anyway (start, network change, §7.3);
  // never twice in one generation. It is renewed with the data port's
  // mapping, by one request on the same timer (no clock of its own), and
  // torn down with it ([stop]). A router without a data port mapping is
  // not asked for the door: the request would cost a packet the edge did
  // not already cost.

  /// The external port a door asks for.
  static const int doorExternalPort = 443;

  int? _doorInternal;
  int _doorAskedIn = -1;
  bool _doorMapped = false;

  /// The router granted TCP [doorExternalPort] to the door in this
  /// generation — the evidence "the door is open from outside" a router can
  /// give (`HostDoor.openEvidenced`).
  bool get doorMapped => _doorMapped && hasMapping;

  /// Asks the router of the standing mapping for TCP [doorExternalPort] →
  /// [internalPort] (the port the door's listener bound). One request per
  /// generation; `false` without a standing mapping or on a refusal.
  Future<bool> mapDoor(int internalPort) async {
    final m = _activeMapping;
    if (_disposed || m == null || !hasMapping) return false;
    if (_doorAskedIn == _generation && _doorInternal == internalPort) {
      return _doorMapped;
    }
    final gen = _doorAskedIn = _generation;
    _doorInternal = internalPort;
    _doorMapped = false;
    final ok = await _doorRequest(m, internalPort, requestedLifetime);
    if (_disposed || gen != _generation) return false;
    _doorMapped = ok;
    _log?.call('Door: TCP $doorExternalPort at the router '
        '${ok ? 'granted' : 'not granted'} (via $_mappingSource)');
    return ok;
  }

  /// The door closed: its mapping is torn down (one request), and the next
  /// door asks anew.
  Future<void> unmapDoor() async {
    final m = _activeMapping;
    final internal = _doorInternal;
    final had = _doorMapped;
    _doorMapped = false;
    _doorInternal = null;
    _doorAskedIn = -1;
    if (!had || m == null || internal == null) return;
    await _doorTearDown(m, internal);
  }

  Future<bool> _doorRequest(PortMappingResult m, int internal, int lifetime) {
    if (_mappingSource == 'upnp') {
      return _upnp.requestTcp(
        internalPort: internal,
        externalPort: doorExternalPort,
        knownDevices: _upnp.lastDiscoveredDevices,
        leaseDuration: lifetime,
      );
    }
    final gw = m.gatewayIp;
    if (gw == null) return Future.value(false);
    return _natPmp.requestTcp(
      gatewayIp: gw,
      grantedBy: m.grantedBy,
      internalPort: internal,
      externalPort: doorExternalPort,
      lifetime: lifetime,
    );
  }

  Future<void> _doorTearDown(PortMappingResult m, int internal) async {
    try {
      if (_mappingSource == 'upnp') {
        await _upnp.deleteMapping(
          externalPort: doorExternalPort,
          protocol: 'TCP',
          knownDevices: _upnp.lastDiscoveredDevices,
        );
      } else if (m.gatewayIp != null) {
        await _natPmp.requestTcp(
          gatewayIp: m.gatewayIp!,
          grantedBy: m.grantedBy,
          internalPort: internal,
          externalPort: doorExternalPort,
          lifetime: 0,
        );
      }
    } catch (_) {}
  }

  /// With the renewal of the data port's mapping: the door's, one request
  /// (and the WebRTC door's, one more, S461).
  Future<void> _doorRenew(PortMappingResult m) async {
    await _webrtcDoorRenew(m);
    final internal = _doorInternal;
    if (!_doorMapped || internal == null) return;
    _doorMapped = await _doorRequest(m, internal, requestedLifetime);
  }

  // ── The WebRTC door's own UDP port (S461 E-24 "g-14 b") ─────────────────
  //
  // The same rule as the door's 443 above: asked of the router that granted
  // the data port's mapping, once per generation, renewed by one request on
  // the data port's timer, torn down with it. External port = the door's own
  // port (it stands in the door's entries), UDP.

  int? _webrtcPort;
  int _webrtcAskedIn = -1;
  bool _webrtcDoorMapped = false;

  /// The router granted the WebRTC door's UDP port in this generation.
  bool get webrtcDoorMapped => _webrtcDoorMapped && hasMapping;

  /// Asks the router of the standing mapping for UDP [port] → [port]. One
  /// request per generation; `false` without a standing mapping.
  Future<bool> mapWebrtcDoor(int port) async {
    final m = _activeMapping;
    if (_disposed || m == null || !hasMapping) return false;
    if (_webrtcAskedIn == _generation && _webrtcPort == port) {
      return _webrtcDoorMapped;
    }
    final gen = _webrtcAskedIn = _generation;
    _webrtcPort = port;
    _webrtcDoorMapped = false;
    final ok = await _webrtcRequest(m, port, requestedLifetime);
    if (_disposed || gen != _generation) return false;
    _webrtcDoorMapped = ok;
    _log?.call('WebRTC door: UDP $port at the router '
        '${ok ? 'granted' : 'not granted'} (via $_mappingSource)');
    return ok;
  }

  /// The WebRTC door closed: its mapping is torn down (one request).
  Future<void> unmapWebrtcDoor() async {
    final m = _activeMapping;
    final port = _webrtcPort;
    final had = _webrtcDoorMapped;
    _webrtcDoorMapped = false;
    _webrtcPort = null;
    _webrtcAskedIn = -1;
    if (!had || m == null || port == null) return;
    try {
      if (_mappingSource == 'upnp') {
        await _upnp.deleteMapping(
          externalPort: port,
          protocol: 'UDP',
          knownDevices: _upnp.lastDiscoveredDevices,
        );
      } else if (m.gatewayIp != null) {
        await _natPmp.requestTcp(
          gatewayIp: m.gatewayIp!,
          grantedBy: m.grantedBy,
          internalPort: port,
          externalPort: port,
          lifetime: 0,
          udp: true,
        );
      }
    } catch (_) {}
  }

  Future<bool> _webrtcRequest(PortMappingResult m, int port, int lifetime) {
    if (_mappingSource == 'upnp') {
      return _upnp.requestTcp(
        internalPort: port,
        externalPort: port,
        knownDevices: _upnp.lastDiscoveredDevices,
        leaseDuration: lifetime,
        protocol: 'UDP',
      );
    }
    final gw = m.gatewayIp;
    if (gw == null) return Future.value(false);
    return _natPmp.requestTcp(
      gatewayIp: gw,
      grantedBy: m.grantedBy,
      internalPort: port,
      externalPort: port,
      lifetime: lifetime,
      udp: true,
    );
  }

  Future<void> _webrtcDoorRenew(PortMappingResult m) async {
    final port = _webrtcPort;
    if (!_webrtcDoorMapped || port == null) return;
    _webrtcDoorMapped = await _webrtcRequest(m, port, requestedLifetime);
  }

  final StreamController<PortMapperEvent> _eventController =
      StreamController<PortMapperEvent>.broadcast();

  /// Event stream for state changes.
  Stream<PortMapperEvent> get events => _eventController.stream;

  /// Whether we currently have an active port mapping.
  bool get hasMapping => _activeMapping != null && !_activeMapping!.isExpired;

  /// Current mapping result (or null).
  PortMappingResult? get activeMapping => _activeMapping;

  /// External IP from the active mapping.
  String? get externalIp => _activeMapping?.externalIp;

  /// External port from the active mapping.
  int? get externalPort => _activeMapping?.externalPort;

  PortMapper({
    required this.internalPort,
    this.requestedExternalPort = 0,
    this.requestedLifetime = 7200,
    void Function(String)? log,
    NatPmpClient? natPmpClient,
    UpnpIgdClient? upnpClient,
  })  : _log = log,
        _natPmp = natPmpClient ?? NatPmpClient(log: log),
        _upnp = upnpClient ?? UpnpIgdClient(log: log);

  /// Start acquiring a port mapping.
  ///
  /// Runs NAT-PMP/PCP and UPnP in parallel. Uses the first successful result.
  Future<void> start() async {
    if (_disposed) return;
    if (_state == PortMapperState.acquiring) return;

    // The number of THIS run. Everything below checks it after every
    // `await` — see file header, section "The generation counter".
    final gen = ++_generation;

    _state = PortMapperState.acquiring;
    _carrierOutsideIp = null;
    _log?.call('Port mapping for port $internalPort is being searched...');

    try {
      // ── THE FIRST RESULT WINS — AND REALLY SO (S380) ───────
      //
      // Here stood `await Future.wait([...])`. That waits for BOTH
      // paths, and the file header above this class had always claimed
      // the opposite ("the first result wins").
      //
      // MEASURED IN THE FIELD on 10.09.2026 on a bootstrap node:
      // UPnP had a confirmed mapping after 3.2 s
      // (public IPv4, static port forwarding of the router).
      // NAT-PMP/PCP ran alongside through its four stages — gateway,
      // PCP at the gateway, PCP at two CGNAT addresses — with nine
      // retries each in the RFC 6886 backoff, together around eight and a half
      // minutes. `Future.wait` hangs that long, `_setMapping` never ran,
      // `portMappingConfirmed` stayed `false`, and the node stored
      // no board record.
      //
      // It did not stop at the delay: the run was typically
      // still underway when the next network change incremented the generation
      // — "result of run 1 discarded, meanwhile 3 is running"
      // stands three times in the log of the same day. A node behind a
      // router without NAT-PMP thus NEVER got a mapping, although
      // one of the two paths was done in three seconds.
      //
      // ON A TIE NAT-PMP/PCP, as the file header says: it is
      // the cheaper path and names the outer address in the same
      // dialogue. The priority costs nothing — it only decides who
      // wins when both answer in the same turn.
      final abort = Completer<void>();
      final natPmp = _tryNatPmp(gen, () => abort.isCompleted);
      final upnp = _tryUpnp(gen);
      final winner = await _firstSuccess(natPmp: natPmp, upnp: upnp);
      // THE LOSER IS WAVED OFF, not waited for: as soon as the
      // mapping stands, every further datagram of the other path is
      // traffic without value (working rule 5). `_tryUpnp` has no
      // long tail — it is three SOAP requests —, that is why only
      // the NAT-PMP path has this leash.
      if (!abort.isCompleted) abort.complete();

      if (_disposed || gen != _generation) {
        _log?.call('Port mapping: result of run $gen discarded — '
            'run $_generation is running meanwhile (network change)');
        return;
      }

      if (winner != null && isCarrierSharedIpv4(winner.$1.externalIp)) {
        _refuseCarrierShared(winner.$1, winner.$2);
      } else if (winner != null) {
        _setMapping(winner.$1, winner.$2);
      } else {
        // v4_2 §7.3: a mapping that fails — refused or unanswered — costs
        // its requests and is not asked again at this edge; the next edge
        // (start, network change) asks again. A router that refused is not
        // asked for its outside address either: that address comes from a
        // neighbour (0x40/0x41, §7.3), and without a mapping the node is
        // reached through its neighbour (§8.1, §15.2). S436 E-10, G5-U5.
        _state = PortMapperState.failed;
        _log?.call('Port mapping: refused or unanswered — the router is not '
            'asked again at this edge (v4_2 §7.3)');
      }
    } catch (e) {
      if (_disposed || gen != _generation) return;
      _state = PortMapperState.failed;
      _log?.call('Port mapping: $e');
    }
  }

  /// Stop and clear all mappings.
  ///
  /// INCREMENTS THE GENERATION (S376). A detection run that is currently
  /// running cannot be aborted — it is declared invalid here
  /// and no longer stores its result. This also applies to
  /// [reset], which does nothing more than `stop`.
  Future<void> stop() async {
    _generation++;
    _renewalTimer?.cancel();
    _renewalTimer = null;

    if (_activeMapping != null && _mappingSource != null) {
      // Try to delete the mapping (best effort)
      // BOTH HALVES, but only if there are two (S376). `tcpMapped`
      // says so; an unconditional second teardown would be a packet for
      // a mapping that mostly does not exist.
      final alsoTcp = _activeMapping!.tcpMapped;
      await unmapDoor(); // the door's half first: it needs the source
      await unmapWebrtcDoor(); // S461: the WebRTC door's UDP port likewise
      try {
        if (_mappingSource == 'upnp') {
          await _upnp.deleteMapping(
            externalPort: _activeMapping!.externalPort,
            // WITHOUT A SECOND SEARCH. Reasoning at `deleteMapping`.
            knownDevices: _upnp.lastDiscoveredDevices,
          );
          if (alsoTcp) {
            await _upnp.deleteMapping(
              externalPort: _activeMapping!.externalPort,
              protocol: 'TCP',
              knownDevices: _upnp.lastDiscoveredDevices,
            );
          }
        } else {
          await _natPmp.deleteMapping(
              internalPort: internalPort, tcp: alsoTcp);
        }
      } catch (_) {}
    }

    _activeMapping = null;
    _mappingSource = null;
    _doorMapped = false; // asked anew in the next generation
    _webrtcDoorMapped = false;
    _carrierOutsideIp = null; // evidence of the old network (S447 B-8)
    _state = PortMapperState.idle;
  }

  /// Reset after network change: stop → clear → ready for restart.
  ///
  /// The generation is incremented in [stop] — that is why it does not stand here
  /// again. Two increments would not be wrong (the number
  /// only has to be different), but they would be a second place where
  /// the same rule stands.
  Future<void> reset() async {
    await stop();
  }

  /// Dispose the port mapper permanently.
  ///
  /// MANDATORY on shutdown — see the file header: the
  /// renewal timer otherwise keeps the VM alive.
  Future<void> dispose() async {
    _disposed = true;
    _generation++;
    _state = PortMapperState.disposed;
    _renewalTimer?.cancel();
    _renewalTimer = null;
    _natPmp.dispose();
    await _eventController.close();
  }

  // ── Internal ──────────────────────────────────────────────────────

  /// [gen] is the number of the run this attempt belongs to.
  ///
  /// It is needed because the STATUS SIGNALS of the NAT assistant
  /// (§27.9.1) can also become outdated: a run from the old network that comes back
  /// with `failed` after the network change would otherwise tell the user
  /// "PCP fails at your router" about a network in which it
  /// never tried.
  Future<PortMappingResult?> _tryNatPmp(int gen,
      [bool Function()? abort]) async {
    try {
      final result = await _natPmp.requestMapping(
        internalPort: internalPort,
        externalPort: requestedExternalPort,
        lifetime: requestedLifetime,
        abort: abort,
      );
      if (_disposed || gen != _generation) return null;
      // NAT assistant (§27.9.1): success = PCP ok, null = PCP failed
      // (no answer to the one request, or an error code in the NatPmpClient).
      // 'rejected' when the gateway answered with an error code (S447 B-2):
      // the assistant says "the router refused", not "it does not answer".
      _pcpStatus = result != null
          ? 'ok'
          : (_natPmp.lastRefused ? 'rejected' : 'failed');
      return result;
    } catch (e) {
      _log?.call('NAT-PMP attempt: $e');
      if (_disposed || gen != _generation) return null;
      _pcpStatus = 'failed';
      return null;
    }
  }

  /// [gen] as with [_tryNatPmp] — `_upnpStatus` must not stem from an
  /// outdated run either.
  Future<PortMappingResult?> _tryUpnp(int gen) async {
    // Explicit discover → attempt-mapping split so we can distinguish
    // "no IGD on the network" from "IGD rejected AddPortMapping" for the
    // NAT-Wizard signal (§27.9.1 condition 2).
    List<IgdDevice> devices;
    try {
      devices = await _upnp.discoverDevices();
    } catch (e) {
      _log?.call('UPnP search: $e');
      if (_disposed || gen != _generation) return null;
      _upnpStatus = 'unavailable';
      return null;
    }

    if (_disposed || gen != _generation) return null;

    if (devices.isEmpty) {
      // SSDP returned no IGD after the discovery deadline. UPnP is either
      // disabled on the router, not supported, or blocked by the firewall.
      _upnpStatus = 'unavailable';
      return null;
    }

    try {
      final result = await _upnp.requestMapping(
        internalPort: internalPort,
        externalPort: requestedExternalPort,
        leaseDuration: requestedLifetime,
        knownDevices: devices,
      );
      if (_disposed || gen != _generation) return null;
      // A working IGD responded but may have rejected the mapping (error 718
      // conflict retry also failed, or admin-disabled AddPortMapping while
      // advertising the service). Either way: rejected, not unavailable.
      _upnpStatus = result != null ? 'ok' : 'rejected';
      return result;
    } catch (e) {
      _log?.call('UPnP attempt: $e');
      if (_disposed || gen != _generation) return null;
      // IGD was reachable during discovery but the mapping call threw.
      // Classify as rejected rather than unavailable — the router is there.
      _upnpStatus = 'rejected';
      return null;
    }
  }

  /// The first of the two procedures that delivers a mapping — with
  /// priority for NAT-PMP/PCP on a tie.
  ///
  /// `null` means: BOTH are done and neither has anything. A `null`
  /// from one side thus does not end the run; only the second one does.
  /// Exactly that distinguishes this function from `Future.any`, which would
  /// already come back on the first failure.
  ///
  /// An exception counts as a failure and is reported — otherwise
  /// it would hang as an unhandled error in the zone handler
  /// after the caller has long since moved on.
  Future<(PortMappingResult, String)?> _firstSuccess({
    required Future<PortMappingResult?> natPmp,
    required Future<PortMappingResult?> upnp,
  }) {
    final done = Completer<(PortMappingResult, String)?>();
    var open = 2;
    void observe(Future<PortMappingResult?> f, String source) {
      f.then(
        (r) {
          if (done.isCompleted) return;
          if (r != null) {
            done.complete((r, source));
          } else if (--open == 0) {
            done.complete(null);
          }
        },
        onError: (Object e) {
          _log?.call('Port mapping via $source: $e');
          if (done.isCompleted) return;
          if (--open == 0) done.complete(null);
        },
      );
    }

    // NAT-PMP REGISTERED FIRST, and that is the tie priority:
    // if both come back in the same turn, its `then` runs first.
    observe(natPmp, 'nat-pmp');
    observe(upnp, 'upnp');
    return done.future;
  }

  void _setMapping(PortMappingResult result, String source) {
    _activeMapping = result;
    _mappingSource = source;
    _state = PortMapperState.mapped;

    _log?.call('Port mapping via $source: '
        '${result.externalIp}:${result.externalPort} '
        '(lifetime ${result.lifetimeSeconds}s, '
        '${result.tcpMapped ? 'UDP+TCP' : 'UDP only'})');

    _emitEvent(PortMapperEvent(
      type: PortMapperEventType.mappingAcquired,
      mapping: result,
      externalIp: result.externalIp,
      source: source,
    ));

    if (result.externalIp != '0.0.0.0') {
      _emitEvent(PortMapperEvent(
        type: PortMapperEventType.externalIpDiscovered,
        externalIp: result.externalIp,
        source: source,
      ));
    }

    _scheduleRenewal(result);
  }

  /// The router granted, but under a carrier-shared outer address (S447 B-8):
  /// the grant is not taken as a mapping — no event, no [hasMapping], no
  /// renewal — so the host neither publishes the address (§11.9) nor counts
  /// itself reachable (§11.8a). No packet either: nothing is deleted at the
  /// router (a forward the user set by hand stays as it is), a lease lapses
  /// on its own. The run ends like a refusal; the address stays as
  /// [carrierOutsideIp], the evidence of the CGNAT note.
  void _refuseCarrierShared(PortMappingResult result, String source) {
    _carrierOutsideIp = result.externalIp;
    _state = PortMapperState.failed;
    _log?.call('Port mapping via $source: outer address '
        '${result.externalIp} is behind carrier NAT — not a mapping, '
        'never advertised (v4_2 §31.3)');
  }

  void _scheduleRenewal(PortMappingResult result) {
    _renewalTimer?.cancel();
    _renewalTimer = null;

    // v4_2 §5.4/§7.3: a mapping is renewed shortly before the lifetime the
    // router granted lapses. Lifetime 0 is permanent — a permanent UPnP
    // lease, or a forwarding the operator entered by hand and that
    // `GetSpecificPortMappingEntry` adopted. It never lapses, so there is
    // no renewal and no timer (working rule 5); the next edge of §11.8
    // (start, network change) asks anew. Until S437 a 30-minute timer stood
    // here and sent five SOAP requests per round for an unchanged answer
    // (S436 G5-U3).
    if (result.lifetimeSeconds <= 0) {
      _log?.call('Mapping is permanent — no renewal (v4_2 §5.4)');
      return;
    }

    // The generation this mapping belongs to. If the timer fires
    // after a network change, it is a different one and the run stays silent.
    final gen = _generation;

    // Renewal at lifetime/2.
    final renewalSeconds = result.lifetimeSeconds ~/ 2;

    _log?.call('Renewal scheduled in ${renewalSeconds}s');

    _renewalTimer = Timer(Duration(seconds: renewalSeconds), () {
      if (!_disposed && gen == _generation) _renewMapping(gen);
    });
  }

  Future<void> _renewMapping(int gen) async {
    if (_disposed || gen != _generation) return;
    if (_activeMapping == null || _mappingSource == null) return;

    _log?.call('Port mapping is being renewed via $_mappingSource...');

    PortMappingResult? result;

    try {
      // `tryTcp` from the previous result: if the TCP half was refused on
      // creation, it is not asked for anew every hour here
      // (working rule 5). A gateway that changes its mind
      // is asked again at the next detection run — and that
      // occurs on every network change.
      final tcpRenew = _activeMapping!.tcpMapped;
      if (_mappingSource == 'upnp') {
        result = await _upnp.requestMapping(
          internalPort: internalPort,
          externalPort: _activeMapping!.externalPort,
          leaseDuration: requestedLifetime,
          tryTcp: tcpRenew,
          knownDevices: _upnp.lastDiscoveredDevices.isEmpty
              ? null
              : _upnp.lastDiscoveredDevices,
        );
      } else {
        // S435 E-9 (v4_2 §5.4): ONE request to the gateway that granted,
        // with the protocol that granted — not the whole detection run,
        // which until S435 also went to two addresses outside the segment.
        result = await _natPmp.renewMapping(
          previous: _activeMapping!,
          internalPort: internalPort,
          lifetime: requestedLifetime,
          tryTcp: tcpRenew,
        );
      }
    } catch (e) {
      _log?.call('Renewal: $e');
    }

    if (_disposed || gen != _generation) return;
    if (_state == PortMapperState.idle) return;

    // The router's outer address moved behind carrier NAT meanwhile (S447
    // B-8): the mapping no longer reaches the device from outside.
    if (result != null && isCarrierSharedIpv4(result.externalIp)) {
      _carrierOutsideIp = result.externalIp;
      _lostMapping();
      return;
    }

    if (result != null) {
      _activeMapping = result;
      await _doorRenew(result); // the door's half, one request (S457 A)
      if (_disposed || gen != _generation) return;
      _log?.call('Mapping renewed: ${result.externalPort} '
          '(${result.lifetimeSeconds}s)');

      _emitEvent(PortMapperEvent(
        type: PortMapperEventType.mappingRenewed,
        mapping: result,
        externalIp: result.externalIp,
        source: _mappingSource,
      ));

      _scheduleRenewal(result);
    } else if (_mappingSource != 'upnp') {
      // NAT-PMP/PCP: no second request, no further timer (S435 E-9, v4_2
      // §5.4 "one packet into the local segment per granted lifetime",
      // §7.3 "never on a timer"). The mapping counts as lost; the next edge
      // of §11.8 (start, network change) asks again, and until then the
      // node is as reachable as without a mapping (§11.4).
      _lostMapping();
    } else {
      // UPnP: retry once after 5 seconds
      _log?.call('Renewal failed — one attempt in 5 s');
      _renewalTimer = Timer(const Duration(seconds: 5), () async {
        if (_disposed || gen != _generation) return;
        if (_state == PortMapperState.idle) return;

        PortMappingResult? retryResult;
        try {
          final tcpRepeat = _activeMapping?.tcpMapped ?? false;
          // Only the UPnP source reaches this retry (branch above).
          retryResult = await _upnp.requestMapping(
            internalPort: internalPort,
            externalPort: _activeMapping?.externalPort ?? internalPort,
            leaseDuration: requestedLifetime,
            tryTcp: tcpRepeat,
            knownDevices: _upnp.lastDiscoveredDevices.isEmpty
                ? null
                : _upnp.lastDiscoveredDevices,
          );
        } catch (_) {}

        if (_disposed || gen != _generation) return;
        if (_state == PortMapperState.idle) return;

        if (retryResult != null &&
            isCarrierSharedIpv4(retryResult.externalIp)) {
          _carrierOutsideIp = retryResult.externalIp;
          _lostMapping();
        } else if (retryResult != null) {
          _activeMapping = retryResult;
          await _doorRenew(retryResult); // the door's half (S457 A)
          if (_disposed || gen != _generation) return;
          _log?.call('Mapping renewed (retry): '
              '${retryResult.externalPort}');
          _emitEvent(PortMapperEvent(
            type: PortMapperEventType.mappingRenewed,
            mapping: retryResult,
            externalIp: retryResult.externalIp,
            source: _mappingSource,
          ));
          _scheduleRenewal(retryResult);
        } else {
          // Both attempts failed — mapping lost
          _lostMapping();
        }
      });
    }
  }

  /// The renewal brought nothing: the mapping is lost, and the event
  /// stream says so.
  void _lostMapping() {
    _log?.call('Mapping lost — renewal via $_mappingSource without success');
    _renewalTimer = null;
    _activeMapping = null;
    _state = PortMapperState.failed;
    _emitEvent(PortMapperEvent(
      type: PortMapperEventType.mappingLost,
      source: _mappingSource,
    ));
    _mappingSource = null;
  }

  void _emitEvent(PortMapperEvent event) {
    if (!_eventController.isClosed) {
      _eventController.add(event);
    }
  }
}
