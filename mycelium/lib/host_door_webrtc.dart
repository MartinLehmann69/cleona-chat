/// The WebRTC door at the host (D-176 (2); S461 E-20 "g-8 b g-9 a g-10 c",
/// E-23, E-24 "g-14 b, g-13 a"; build plan
/// `berichte/S461-BAUPLAN-WEBRTC-TUER-TARNUNG.md`) — the second kind of door
/// beside the quiet door on 443 (`host_door.dart`), built after it and
/// wired beside it: the listener, the knock, the entries behind `.w` and in
/// cover `0x08`, public or private.
///
/// ── WHO IS A WEBRTC DOOR ─────────────────────────────────────────────────
///
/// Exactly who may be a door on 443, with a consent of its own: evidenced
/// reachability (§11.8a), the app's [allowed] — never a phone (§31.1: "the
/// door role follows the always-on tier"), any other node only after its
/// user agreed that the router and the firewall must let the door's own UDP
/// port in —, and a browser stack in this build ([sessionOpen]). Decided at
/// every round of §11.8.2, never on a clock.
///
/// ── THE PORT (G-14 b) ────────────────────────────────────────────────────
///
/// A UDP port of its own, drawn once and kept (`webrtc_door_store.dart`),
/// never the data port, so the data port stays 1,200-B uniform. Behind a
/// router whose mapping of the data port stands, the door asks that router
/// once per edge for this port, renewed and torn down with that mapping —
/// as the door on 443 asks for 443.
///
/// ── WHO KNOCKS (E-23, G-9 a) ─────────────────────────────────────────────
///
/// WebRTC is a fall-back, as the door on 443 is: a node knocks only when,
/// at the end of a round, no neighbour answers over the data port
/// ("entweder kommunizieren wir über den Port Cleona, oder WebRTC"). It
/// then knocks at up to three WebRTC doors at once, beside up to three doors
/// on 443 — three of each kind, because the kinds answer different blocks
/// and a node may not guess which one meets it (E-62). Private doors first,
/// then newest first. Directly only: no proxy carries UDP.
///
/// ── AT REST (working rule 5) ─────────────────────────────────────────────
///
/// A node that needs no door sends nothing for it. A door: a socket that
/// answers nothing but a keyed check. Entries ride in cover packets drawn
/// anyway. While a tunnel stands, the stack keeps its consent checks as
/// libwebrtc does (G-13 a, owner-approved standing traffic of the tunnel);
/// none before, none after.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart' show SodiumFFI;
import 'package:mycelium/board_node.dart' show NodeAnswer;
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/cover_stream.dart' show Neighbour;
import 'package:mycelium/cover_stream_content.dart';
import 'package:mycelium/device_records.dart' show DeviceRecords;
import 'package:mycelium/door_route.dart' show DoorRoute;
import 'package:mycelium/host.dart';
import 'package:mycelium/host_outside.dart' show OutsideSource;
import 'package:mycelium/node_helpers.dart' show interfaces;
import 'package:mycelium/outside_address.dart' show outsideAddresses;
import 'package:mycelium/own_door_port.dart' show ownWebrtcDoorPortSet;
import 'package:mycelium/webrtc_door_caller.dart';
import 'package:mycelium/webrtc_door_entry.dart';
import 'package:mycelium/webrtc_door_listener.dart';
import 'package:mycelium/webrtc_door_for_contacts.dart';
import 'package:mycelium/webrtc_door_route.dart';
import 'package:mycelium/webrtc_door_session.dart';
import 'package:mycelium/webrtc_door_store.dart';

final Expando<HostWebrtcDoor> _doors = Expando('host WebRTC door');

/// Wires the WebRTC door into [w] beside the door on 443 — called by
/// `doorWireUp` (`host_door.dart`) with the route it found.
void webrtcDoorWireUp(
    Host w, OutsideSource outside, DeviceRecords records, DoorRoute route) {
  final r = webrtcDoorRouteUnder(route);
  if (r == null) return;
  final d = _doors[w] = HostWebrtcDoor._(
      w, outside, WebrtcDoorStore(records, report: w.report), r);
  final cs = w.node.coverStream;
  final first = cs.doorContent;
  cs
    ..doorContent = ((t) => first?.call(t) ?? d._coverContent(t))
    ..onWebrtcDoors = (c, _, __) => d.remember(c.webrtcDoors ?? const []);
}

class HostWebrtcDoor {
  final Host _w;
  final OutsideSource _outside;
  final WebrtcDoorStore store;
  final WebrtcDoorRoute route;
  final Random _random = Random.secure();
  WebrtcDoorListener? _listener;
  Uint8List? _fingerprint;
  String? _bindRefusedOn;
  final Set<String> _calling = {};
  final Map<String, String> _sentTo = {};
  String? _ownPrint;

  /// Whether this node may be a WebRTC door NOW — set by the app (desktop
  /// and the user's consent); unset it is never one.
  Future<bool> Function() allowed = () async => false;

  /// The door is private: the own entries stay out of `.w` and `0x08` and go
  /// only to chosen contacts (message type 219). Set by the app from the one
  /// door setting; default public.
  bool private = false;

  /// The own entries changed at the end of a round — the edge at which the
  /// app hands a private door to its chosen contacts.
  void Function()? onOwnChanged;

  /// The browser stack of this build — `null` until the native component is
  /// built and loads on this platform (M-7): then no door, no knock.
  WebrtcDoorSessionOpen? sessionOpen;

  /// Draws the door's DTLS certificate through the stack.
  WebrtcDoorCertificateMake? certificateMake;

  /// The private WebRTC doors this node received from contacts.
  final PrivateWebrtcDoors privateDoors = PrivateWebrtcDoors();

  /// The router of the standing data port mapping, asked for the door's own
  /// UDP port (`PortMapping.webrtcDoorAsk`); a probe may set its own.
  late Future<bool> Function(int port) routerAsk = (port) async =>
      await _w.network.router.current?.webrtcDoorAsk(port) ?? false;
  late Future<void> Function() routerRelease = () async =>
      await _w.network.router.current?.webrtcDoorRelease();
  late bool Function() routerGranted =
      () => _w.network.router.current?.webrtcDoorGranted ?? false;

  HostWebrtcDoor._(this._w, this._outside, this.store, this.route);

  /// The WebRTC door of [w], or `null`.
  static HostWebrtcDoor? of(Host w) => _doors[w];

  /// Whether this build carries a browser stack.
  bool get available => sessionOpen != null && certificateMake != null;

  /// Whether this node listens as a WebRTC door right now.
  bool get listening => _listener != null;

  /// The door's own UDP port (drawn once and kept).
  int get port => store.port;

  /// Open from outside without a packet of its own: the router granted the
  /// port, or a caller came through with the proof.
  bool get openEvidenced =>
      _listener != null && (routerGranted() || _listener!.admitted > 0);

  /// This node's own entries — only while it listens and its reachability
  /// is evidenced.
  List<WebrtcDoorEntry> get own {
    final k = _w.node, fp = _fingerprint, l = _listener;
    if (l == null || fp == null || !(k.board?.reachableProven ?? false)) {
      return const [];
    }
    final seen = k.publicAddress;
    final open = seen != null &&
        _outside.familyEvidenced(
            InternetAddress.fromRawAddress(seen.address).type);
    return [
      for (final a in outsideAddresses(
          confirmed: open ? seen : null, port: l.port, interfaces: interfaces))
        WebrtcDoorEntry(CardAddress(a.address, l.port), fp, store.key),
    ].take(kWebrtcDoorsAtMost).toList();
  }

  /// The WebRTC doors for `.w` and `0x08`: own first (not while private),
  /// then learned ones.
  List<WebrtcDoorEntry> forLine() =>
      webrtcDoorsForLine(private ? const [] : own, store.known,
          private: private);

  /// The order a caller knocks in: private doors, then learned ones.
  List<WebrtcDoorEntry> knockOrder() =>
      webrtcDoorsKnockOrder(privateDoors.newestFirst, store.known);

  /// WebRTC doors named by a read line or a cover packet — kept, none
  /// believed; a node without an answering neighbour knocks once at once.
  void remember(List<WebrtcDoorEntry> doors) {
    if (doors.isEmpty || !store.learn(doors)) return;
    _w.report?.call('WebRTC door: ${doors.length} entr'
        '${doors.length == 1 ? 'y' : 'ies'} learned');
    unawaited(_callerSide().catchError((Object e) {
      _w.report?.call('WebRTC door: knock after learning aborted: $e');
    }));
  }

  /// Private WebRTC doors from [source] (an empty list revokes them).
  void privateTake(String source, List<WebrtcDoorEntry> doors, {DateTime? at}) {
    if (privateDoors.take(source, doors, at: at, ownKey: store.key)) {
      _w.report?.call('WebRTC door: ${doors.length} private entr'
          '${doors.length == 1 ? 'y' : 'ies'} from a contact');
    }
  }

  /// The round of §11.8.2 has ended (after the door on 443). Never throws.
  Future<void> round() async {
    try {
      await _doorSide();
      final now = webrtcDoorsPrint(own);
      if (now != _ownPrint) {
        _ownPrint = now;
        onOwnChanged?.call();
      }
      await _callerSide();
    } on Object catch (e) {
      _w.report?.call('WebRTC door: round aborted: $e');
    }
  }

  Future<void> _close(String why) async {
    final l = _listener;
    if (l == null) return;
    _listener = null;
    _fingerprint = null;
    ownWebrtcDoorPortSet(_w.node, null);
    await l.close();
    await routerRelease();
    _w.report?.call('WebRTC door: $why');
  }

  Future<void> _doorSide() async {
    final open = sessionOpen, make = certificateMake;
    final want = open != null &&
        make != null &&
        (_w.node.board?.reachableProven ?? false) &&
        await allowed();
    if (!want) return _close('no longer a door');
    final now = DateTime.now();
    if (_listener != null && store.certificateAt(now) == null) {
      await _close('certificate renewed');
    }
    final l = _listener;
    if (l != null) {
      await routerAsk(l.port);
      return;
    }
    final here = [
      for (final s in interfaces)
        for (final a in s.addresses) a.address
    ].join(',');
    if (_bindRefusedOn == here) return;
    var c = store.certificateAt(now);
    if (c == null) {
      c = await make();
      if (c == null) return;
      store.certificateSet(c, now);
    }
    var opened = await WebrtcDoorListener.open(route, store.key, c, open,
        port: store.port, report: _w.report);
    if (opened == null) {
      // Another program holds the port: drawn once more and kept (G-14 b).
      store.portRedraw();
      opened = await WebrtcDoorListener.open(route, store.key, c, open,
          port: store.port, report: _w.report);
    }
    if (opened == null) {
      _bindRefusedOn = here;
      return;
    }
    _listener = opened;
    _fingerprint = webrtcCertificateFingerprint(c.certificate);
    ownWebrtcDoorPortSet(_w.node, opened.port);
    await routerAsk(opened.port);
  }

  Future<void> _callerSide() async {
    final open = sessionOpen;
    if (open == null || _w.node.readiness.respondingCount > 0) return;
    final room = kWebrtcDoorsAtMost - _calling.length;
    if (room <= 0) return;
    final candidates = [
      for (final d in knockOrder())
        if (_w.node.speaks(InternetAddress.fromRawAddress(d.address.address)) &&
            !_calling.contains('${d.address}'))
          d
    ].take(room).toList();
    if (candidates.isEmpty) return;
    _w.report?.call('WebRTC door: no neighbour answers — knocking at '
        '${candidates.length} door(s)');
    await Future.wait([
      for (final d in candidates)
        () async {
          final k = '${d.address}';
          _calling.add(k);
          final ok = await webrtcDoorKnock(route, d, open,
              onEnd: () => _calling.remove(k), report: _w.report);
          if (!ok) {
            _calling.remove(k);
            return;
          }
          _w.neighbourRemember(d.address.address, d.address.port);
        }()
    ]);
  }

  /// `0x08` for [target] when the list is new to it (§5.5 rule 1).
  Uint8List? _coverContent(Neighbour target) {
    final l = forLine();
    if (l.isEmpty) return null;
    final fp = [for (final d in l) '${d.address}'].join(',');
    final who = '${target.$1.address}:${target.$2}';
    if (_sentTo[who] == fp) return null;
    if (_sentTo.length >= 64) _sentTo.clear();
    _sentTo[who] = fp;
    return coverPayloadBuild(kContentWebrtcDoors, _random, webrtcDoors: l);
  }

  /// Stops the listener and ends every tunnel — on `Host.stop`.
  Future<void> stop() async {
    route.closeAll();
    await _close('stopped');
  }
}

/// SHA-256 over the DER inside [pem] — the fingerprint an entry carries.
Uint8List webrtcCertificateFingerprint(String pem) {
  final body = pem
      .split('\n')
      .where((l) => l.isNotEmpty && !l.startsWith('-----'))
      .join()
      .trim();
  return SodiumFFI().sha256(Uint8List.fromList(base64.decode(body)));
}
