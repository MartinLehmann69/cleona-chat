/// The host's router mapping and pinhole (v4_2 §7.3, §11.4, §11.8.2;
/// S408-LEBENSLAUF P15, finding A-4).
///
/// Until P15 the app seam held the mapping beside the host (an `Expando` in
/// `mycelium_seam.dart`), every start path asked it at start and laid it down
/// at stop, and the seam wrote the keep-alive flags (§8.1) and the own public
/// address (§7.3) of the delivery layer from above — a second writer of the
/// delivery layer's state. Now the host holds it: it is asked at the edges
/// start and network change (§11.8.2: "the router is asked for a mapping"),
/// laid down when the host stops, and only the host's network part reads its
/// proof. Above the seam stays the switch of §12.7 alone ([allowed]).
///
/// Since S437 (owner E-7/E-9, `mycelium/berichte/S437-ENTSCHEIDE.md`) the
/// edge itself asks nothing ([atEdge]): per family the router is asked only
/// when the open check of §8.1 did not find the data port open from outside
/// — a forward the user already set at the router needs no request.
///
/// No clock of its own: the coordinator's renewal is the third clock of §5.4
/// (`port_mapper.dart`), towards the own router only, never the data port.
library;

import 'dart:async';
import 'dart:io';

import 'package:mycelium/router_mapping.dart';

export 'package:mycelium/router_mapping.dart' show PortMapping;

/// Builds the mapping of a host port — the real one, or a probe's.
typedef RouterMappingBuild = PortMapping Function(
    int port, bool active, void Function(String)? log);

PortMapping _real(int port, bool active, void Function(String)? log) =>
    PortMapping(port: port, active: active, log: log);

class HostRouter {
  final int Function() _port;
  final void Function(String)? _report;

  /// A granted mapping or pinhole: the outer address (§7.3, §11.9).
  final void Function(InternetAddress outside, int port) _granted;

  /// The switch "router mapping" of §12.7, read when the mapping is built;
  /// `null`: this host never asks a router (probes, a host without a
  /// switch).
  bool Function()? allowed;

  /// Replaced by probes, which bring their own gateway.
  RouterMappingBuild build = _real;

  PortMapping? _p;

  /// The address types decided at the current edge ([atEdge]) — asked, or found
  /// open; each is decided once per edge.
  final Set<InternetAddressType> _settled = {};
  Future<void> _prepared = Future.value();

  /// ONLY for observation: the router is asked for [type] at this edge.
  void Function(InternetAddressType type)? onAsk;

  /// The question to the router for [type] at this edge has ended — granted
  /// or not ([ipv4Proven]/[ipv6Proven] say which). The callability
  /// assistant of §25.9 decides here (S440 F13): the end of the router's
  /// answer is one of the two moments at start and network change (the
  /// other: `OpenCheck.onEdgeCheckEnded`) at which "not open and nothing
  /// granted" can become settled — no clock, no packet.
  void Function(InternetAddressType type)? onAnswered;

  /// The address types whose question to the router ended at this edge.
  final Set<InternetAddressType> _answered = {};

  /// Counts the edges ([atEdge]); an answer of an older edge is not one.
  int _edge = 0;

  /// Whether the question to the router for [type] ended at this edge and no
  /// IPv4 attempt of another caller ([edge]) still runs.
  bool answered(InternetAddressType type) =>
      _answered.contains(type) &&
      !(type == InternetAddressType.IPv4 &&
          _p?.mapper.state == PortMapperState.acquiring);

  HostRouter(this._port, this._granted, [this._report]);

  /// The running mapping, `null` before the first edge or after [layDown].
  PortMapping? get current => _p;

  /// The router granted a mapping or a pinhole that has not expired —
  /// evidence for the board (§11.8a), and per family for the keep-alive.
  bool get proven => _p?.mappingProven ?? false;
  bool get ipv4Proven => _p?.ipv4Proven ?? false;
  bool get ipv6Proven => _p?.ipv6Proven ?? false;

  /// The edges start and network change (§7.3, S437 E-7/E-9): built on the
  /// first, what the old network granted is cleared on every later one —
  /// and nothing is asked yet. Each family is asked only when the open check
  /// of §8.1 did not find the data port open ([checked]) or no check could
  /// run by the end of the call series ([unchecked]).
  Future<void> atEdge() {
    _settled.clear();
    _answered.clear();
    _edge++;
    return _prepared = _prepare();
  }

  Future<void> _prepare() async {
    final on = allowed;
    if (on == null) return;
    try {
      final p = _p;
      if (p == null) {
        _build(on);
      } else {
        await p.forget();
      }
    } catch (e) {
      _report?.call('Port mapping: $e');
    }
  }

  void _build(bool Function() on) {
    final active = on();
    if (!active) {
      _report?.call('mycelium:port mapping off by setting (§12.7) — '
          'no router is asked');
    }
    final p = _p = build(_port(), active, _report);
    p.onMapping = _granted;
  }

  /// The check of the data port of [type] ended (§8.1): open — the router
  /// is not asked for this family at this edge; otherwise it is asked now.
  void checked(InternetAddressType type, bool open) {
    if (allowed == null || !_settled.add(type)) return;
    if (open) {
      _report?.call('Port mapping: the data port is open from outside over '
          '${type.name} — the router is not asked for it (§7.3)');
      return;
    }
    _ask(type, 'the data port was not found open from outside');
  }

  /// No check of the data port of [type] ran by the end of the call series
  /// of this edge — no fixed neighbour outside the own segment, or none that
  /// holds this network's registration: the router is asked, as before.
  void unchecked(InternetAddressType type) {
    if (allowed == null || !_settled.add(type)) return;
    _ask(type, 'no check of the data port could run');
  }

  void _ask(InternetAddressType type, String why) {
    _report?.call('Port mapping: ${type.name} — $why; the router is asked (§7.3)');
    onAsk?.call(type);
    final edgeNow = _edge;
    unawaited(() async {
      await _prepared;
      try {
        await _p?.askFamily(type);
      } catch (e) {
        _report?.call('Port mapping: $e');
      }
      // A later edge began meanwhile: this answer belongs to the old one.
      if (edgeNow != _edge) return;
      _answered.add(type);
      onAnswered?.call(type);
    }());
  }

  /// Asked NOW, for both address types: the NAT assistant (§27.9) and the switch
  /// ([switched]) — the user changed something at the router. Built on the
  /// first call, reset and asked anew on every later one
  /// ([PortMapping.toEdge]). Callers do not await it at an edge — the
  /// RFC 6886 backoff takes minutes.
  Future<void> edge() async {
    final on = allowed;
    if (on == null) return;
    try {
      if (_p == null) _build(on);
      await _p!.toEdge();
    } catch (e) {
      _report?.call('Port mapping: $e');
    }
  }

  /// MANDATORY when the host stops: the renewal timer would keep the Dart
  /// VM alive for up to an hour. Lays down mapping and pinhole at the router.
  Future<void> layDown() async {
    final p = _p;
    _p = null;
    if (p == null) return;
    try {
      await p.layDown();
    } catch (e) {
      _report?.call('Port mapping (lay down): $e');
    }
  }

  /// The user turned the switch (§12.7): off lays down now ("no mapping or
  /// pinhole is requested"), on asks now, not at the next network change.
  Future<void> switched() async {
    await layDown();
    unawaited(edge());
  }
}
