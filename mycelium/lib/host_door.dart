/// The quiet door at the host (S428 "Ja, leise Tür auf 443"; S457 E-17:
/// A-F1 a, A-F2, A-F3 a, A-F4 b, A-F5 a; E-26) — where both sides of the
/// door meet the node: the listener of a door, the knock of a caller, the
/// door entries in the invitation line (`.d`) and in cover (`0x07`).
///
/// ── WHO IS A DOOR (A-F2) ──────────────────────────────────────────────────
///
/// A node whose reachability is evidenced (§11.8a, [Board.reachableProven])
/// AND that the app allows to be one ([HostDoor.allowed]): never a phone
/// (E-30, E-64 — a cold inbound path to a handset dies at the carrier), any
/// other node only when its user agreed in the settings — with the note
/// that the router and the firewall must let TCP 443 in
/// (`lib/core/service/door_setting.dart`). Decided at every round
/// of §11.8.2 (start, network change, a removal), never on a clock. Its
/// entries name the addresses source 4 would publish (`outside_address.dart`,
/// the seen one only with its family evidenced open), each with port
/// [kDoorPort] and the one door key (`door_store.dart`).
///
/// ── PUBLIC OR PRIVATE (S458 D-176 (1), S457 E-34) ─────────────────────────
///
/// [private], set by the app from its user's choice: the own entries stay
/// out of `.d` and `0x07` ([forLine]) and reach only chosen contacts, as an
/// ordinary delivery the app sends at [onOwnChanged] (`door_for_contacts.dart`).
/// Doors learned from `.d` and `0x07` still travel on. Private doors this
/// node received lie in [privateDoors], never in the store, and are knocked
/// at like every door.
///
/// ── WHO KNOCKS ────────────────────────────────────────────────────────────
///
/// A node that, at the end of a round — after sources 1–3, the board, the
/// slice directory and source 4 —, has no answering neighbour: it knocks at
/// up to [kDoorsAtMost] doors it knows (private ones first, each kind newest
/// first, [knockOrder]), each through the
/// proxy its platform names ([proxyFor]). A door that opens becomes a hint
/// under its address and port 443 like any address learned (§11.8.3); the
/// shell handshake, the board and everything else run through the tunnel.
/// A tunnel that ends is not opened again before the next round. No clock,
/// no retry outside the rounds.
///
/// ── WHAT IT COSTS AT REST (working rule 5) ───────────────────────────────
///
/// A node that needs no door: nothing on the wire. A door: a listener that
/// sends nothing unasked. Door entries ride in cover packets that are drawn
/// anyway (§5.5 rule 1), once per list and target. A caller: the tunnel
/// carries what UDP would have carried, its cover stream included — no
/// keep-alive of its own.
///
/// ── 443 AT THE ROUTER AND IN THE SYSTEM ──────────────────────────────────
///
/// The door binds TCP 443 itself or is no door (owner S457 E-32/E-33: no
/// detour over another port, no change to the system). Where 443 does not
/// bind for an unprivileged process (Linux, unless its administrator freed
/// it) or another service holds it (E-31), there is no door. Behind a router
/// whose mapping of the data port stands (§7.3), the door asks that router
/// once per edge for TCP 443 → its listener (`PortMapper.mapDoor`), renewed
/// and torn down with the data port's mapping. "Open from outside"
/// ([openEvidenced]) is what costs no packet: the router granted 443, or a
/// caller came through with the door proof. No probe from outside — that
/// would be standing traffic of its own (working rule 5).
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart' show SodiumFFI;
import 'package:mycelium/board_node.dart' show NodeAnswer;
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/cover_stream.dart' show Neighbour;
import 'package:mycelium/cover_stream_content.dart';
import 'package:mycelium/device_records.dart' show DeviceRecords;
import 'package:mycelium/door_caller.dart';
import 'package:mycelium/door_certificate.dart';
import 'package:mycelium/door_entry.dart';
import 'package:mycelium/door_listener.dart';
import 'package:mycelium/door_for_contacts.dart';
import 'package:mycelium/door_proxy.dart' show DoorProxyResolve;
import 'package:mycelium/door_route.dart';
import 'package:mycelium/door_store.dart';
import 'package:mycelium/host.dart';
import 'package:mycelium/host_door_webrtc.dart';
import 'package:mycelium/own_door_port.dart' show ownDoorPortSet;
import 'package:mycelium/host_outside.dart' show OutsideSource;
import 'package:mycelium/node_helpers.dart' show interfaces;
import 'package:mycelium/outside_address.dart' show outsideAddresses;

final Expando<HostDoor> _doors = Expando('host door');

/// Wires the door into [w]: the round of [outside], cover, the store in
/// [records]. Once, at `Host.start`.
void doorWireUp(Host w, OutsideSource outside, DeviceRecords records) {
  final route = doorRoutes[w.node.coverStream];
  if (route == null) return; // a node built without `socketBuild` (probes)
  final d = _doors[w] = HostDoor._(w, outside,
      DoorStore(records, report: w.report), route);
  w.node.coverStream
    ..doorContent = d._coverContent
    ..onDoors = (l, _, __) => d.remember(l);
  // S461: the WebRTC door beside it (`host_door_webrtc.dart`), its round
  // right after this one's — the same edge, never a clock of its own.
  webrtcDoorWireUp(w, outside, records, route);
  outside.doorRound = () async {
    await d.round();
    await HostWebrtcDoor.of(w)?.round();
  };
}

class HostDoor {
  final Host _w;
  final OutsideSource _outside;
  final DoorStore store;
  final DoorRoute route;
  final Random _random = Random.secure();
  DoorListener? _listener;
  String? _bindRefusedOn;
  final Set<String> _calling = {};
  final Map<String, String> _sentTo = {};
  String? _ownPrint;

  /// Whether this node may be a door NOW (A-F2) — set by the app, read at
  /// every round; unset it is never one.
  Future<bool> Function() allowed = () async => false;

  /// The door is private (D-176 (1)): its own entries stay out of `.d` and
  /// `0x07`. Set by the app from its user's choice; default public.
  bool private = false;

  /// The own entries changed at the end of a round (the door opened or
  /// closed, an address or the key changed) — the edge at which the app
  /// hands a private door to its chosen contacts. Once per change, never on
  /// a clock; the first round always reports.
  void Function()? onOwnChanged;

  /// The private doors this node received from contacts (`door_for_contacts.dart`).
  final PrivateDoors privateDoors = PrivateDoors();

  /// The ways out the platform names for a URL (E-66 rule 1) — set by the
  /// seam (`lib/core/link_io/system_proxy.dart`); unset: the environment.
  DoorProxyResolve? proxyFor;

  /// The port the listener binds — [kDoorPort]; other values for probes.
  int listenPort = kDoorPort;

  /// The router of the standing data port mapping: asks it for TCP 443 →
  /// the listener's port, `true` when granted (`PortMapping.doorAsk`). Set
  /// by [doorWireUp]; a probe may set its own.
  late Future<bool> Function(int port) routerAsk = (port) async =>
      await _w.network.router.current?.doorAsk(port) ?? false;

  /// The listener closed: the router's 443 is torn down.
  late Future<void> Function() routerRelease = () async =>
      await _w.network.router.current?.doorRelease();

  /// Whether the router's 443 stands now (`PortMapping.doorGranted`) — the
  /// mapper's own state, so a refused renewal or a new generation counts
  /// (S459 L2-14: a copy taken at the edge did not follow either).
  late bool Function() routerGranted =
      () => _w.network.router.current?.doorGranted ?? false;

  /// Whether the door is evidenced open from outside without a packet of
  /// its own: the router granted TCP 443, or a caller came through with the
  /// door proof.
  bool get openEvidenced =>
      _listener != null && (routerGranted() || _listener!.admitted > 0);

  HostDoor._(this._w, this._outside, this.store, this.route);

  /// The door of [w], or `null`.
  static HostDoor? of(Host w) => _doors[w];

  /// Whether this node listens as a door right now.
  bool get listening => _listener != null;

  /// This node's own entries — only while it listens and its reachability
  /// is evidenced.
  List<DoorEntry> get own {
    final k = _w.node;
    if (_listener == null || !(k.board?.reachableProven ?? false)) {
      return const [];
    }
    final seen = k.publicAddress;
    final open = seen != null &&
        _outside.familyEvidenced(
            InternetAddress.fromRawAddress(seen.address).type);
    return [
      for (final a in outsideAddresses(
          confirmed: open ? seen : null,
          port: kDoorPort,
          interfaces: interfaces))
        DoorEntry(CardAddress(a.address, kDoorPort), store.key),
    ].take(kDoorsAtMost).toList();
  }

  /// The doors for a line this host issues NOW (`.d`) and for cover
  /// (`0x07`): its own first — not while the door is [private] —, then those
  /// it learned from `.d` and `0x07` — at most [kDoorsAtMost]. Private doors
  /// it received never stand here.
  List<DoorEntry> forLine() =>
      doorsForLine(private ? const [] : own, store.known, private: private);

  /// Doors named by a read line or a cover packet — kept, none believed.
  void remember(List<DoorEntry> doors) {
    if (doors.isEmpty) return;
    if (store.learn(doors)) {
      _w.report?.call('Door: ${doors.length} door entr'
          '${doors.length == 1 ? 'y' : 'ies'} learned');
      // §11.6a "Who knocks": a node with no answering neighbour that learns
      // doors knocks once at once — waiting for the next round left a fresh
      // node behind a proxy unreachable until a restart or a network change
      // (S457-RCA-TUER-E2E-OPEN run 7: "door entry learned", no knock). One
      // event, no clock; a node with neighbours returns in _callerSide.
      unawaited(_knockOnce());
    }
  }

  Future<void> _knockOnce() async {
    try {
      await _callerSide();
    } on Object catch (e) {
      _w.report?.call('Door: knock after learning aborted: $e');
    }
  }

  /// The round of §11.8.2 has ended — be a door or stop being one, then
  /// knock if nobody answers. Never throws.
  Future<void> round() async {
    try {
      await _doorSide();
      _ownChangedCheck();
      await _callerSide();
    } on Object catch (e) {
      _w.report?.call('Door: round aborted: $e');
    }
  }

  /// Calls [onOwnChanged] when the own entries differ from those at the
  /// last check — the first check always reports.
  void _ownChangedCheck() {
    final now = privateDoorsPrint(own);
    if (now == _ownPrint) return;
    _ownPrint = now;
    onOwnChanged?.call();
  }

  /// Doors received privately from [source] (an empty list revokes them) —
  /// kept beside the store, never in `.d` or `0x07`.
  void privateTake(String source, List<DoorEntry> doors, {DateTime? at}) {
    if (privateDoors.take(source, doors, at: at, ownKey: store.key)) {
      _w.report?.call('Door: ${doors.length} private door entr'
          '${doors.length == 1 ? 'y' : 'ies'} from a contact');
    }
  }

  /// The doors a caller knocks at, in order: private ones (each confirmed
  /// by its own door and revoked when it closes) newest first, then those
  /// learned from `.d` and `0x07` newest first; one per address.
  List<DoorEntry> knockOrder() =>
      doorsKnockOrder(privateDoors.newestFirst, store.known);

  Future<void> _doorSide() async {
    var want = (_w.node.board?.reachableProven ?? false) && await allowed();
    final l = _listener;
    // E-31: never where another service answers on 443 — checked over
    // loopback before the listener binds (a bind can succeed beside a
    // service that holds 443 on another address or through http.sys).
    if (want && l == null && await doorPortTaken(listenPort)) {
      want = false;
      _w.report?.call('Door: TCP $kDoorPort is used by another service on '
          'this host — no door (E-31)');
    }
    if (!want) {
      if (l != null) {
        _listener = null;
        ownDoorPortSet(_w.node, null);
        await l.close();
        // The listener's close does not reach the tunnels it admitted
        // (detached sockets): without consent no caller stays (T-7609-1).
        route.closeAdmitted();
        await routerRelease();
        _w.report?.call('Door: no longer a door');
      }
      return;
    }
    if (l != null) {
      // A new edge (network change) may bring a new router: it is asked
      // once per edge, never twice (`PortMapper.mapDoor`).
      await routerAsk(l.port);
      return;
    }
    // Refused once (443 not free for this process, E-33): not again on the
    // same interfaces — the round would only repeat the same refusal.
    final here = [
      for (final s in interfaces)
        for (final a in s.addresses) a.address
    ].join(',');
    if (_bindRefusedOn == here) return;
    final c = store.certificate ??
        (store.certificate = await doorCertificateMake(SodiumFFI().sha256));
    final opened = await DoorListener.open(route, store.key, c,
        port: listenPort, report: _w.report);
    _listener = opened;
    // The door's own name (address:443) is this node (own_door_port.dart).
    ownDoorPortSet(_w.node, opened?.port);
    if (opened == null) {
      _bindRefusedOn = here;
      return;
    }
    await routerAsk(opened.port);
  }

  Future<void> _callerSide() async {
    if (_w.node.readiness.respondingCount > 0) return;
    final room = kDoorsAtMost - _calling.length;
    if (room <= 0) return;
    final candidates = [
      for (final d in knockOrder())
        if (_w.node.speaks(InternetAddress.fromRawAddress(d.address.address)) &&
            !_calling.contains('${d.address}'))
          d
    ].take(room).toList();
    if (candidates.isEmpty) return;
    _w.report?.call('Door: no neighbour answers — knocking at '
        '${candidates.length} door(s)');
    await Future.wait([
      for (final d in candidates)
        () async {
          final k = '${d.address}';
          _calling.add(k);
          final ok = await doorKnock(route, d,
              proxyFor: proxyFor,
              onEnd: () => _calling.remove(k),
              report: _w.report);
          if (!ok) {
            _calling.remove(k);
            return;
          }
          _w.neighbourRemember(d.address.address, d.address.port);
        }()
    ]);
  }

  /// `0x07` for [target] when the door list is new to it (§5.5 rule 1: it
  /// only fills a packet that was drawn anyway).
  Uint8List? _coverContent(Neighbour target) {
    final l = forLine();
    if (l.isEmpty) return null;
    final fp = [for (final d in l) '${d.address}'].join(',');
    final who = '${target.$1.address}:${target.$2}';
    if (_sentTo[who] == fp) return null;
    if (_sentTo.length >= 64) _sentTo.clear();
    _sentTo[who] = fp;
    return coverPayloadBuild(kContentDoors, _random, doors: l);
  }

  /// Stops the listener and ends every tunnel — on `Host.stop`.
  Future<void> stop() async {
    final l = _listener;
    _listener = null;
    ownDoorPortSet(_w.node, null);
    route.closeAll();
    await l?.close();
    await HostWebrtcDoor.of(_w)?.stop(); // S461: the WebRTC door with it
  }
}
