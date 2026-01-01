/// The device's half of the open check (V4.2 §8.1 "Is the family open?",
/// proposal 24.09.2026 3b/6.11; the data port first, S437 E-7/E-9): is an
/// address family of this node open from outside, without state in a
/// translator or firewall?
///
/// A global IPv6 address says nothing about a firewall (§11.8a), and no
/// carrier documents one. So the node checks, per family, at the edges of
/// §11.8 — start, network change, a neighbour confirmed. Two attempts per
/// (network, fixed neighbour, family), each the same three packets:
///
/// 1. **The data port.** From its data port the node sends `0x48` to its
///    fixed neighbour, naming the DATA PORT and 16 random bytes; the
///    neighbour asks one other open neighbour (`0x49`,
///    `open_check_answer.dart`), which sends `0x4A` once to the observed
///    address and the data port. A forward the user set at the router is
///    seen only here. The answer counts only if its sender reached the data
///    port before the data port ever sent to it — the passive proof of
///    §11.8a (`board_proof.dart`) judges that under the shell; from a node
///    the data port already sent to, the router may let it in because it
///    knows the connection, so it proves nothing. The attempt waits for the
///    fixed neighbour's `0x25` of this network: before it the neighbour drops
///    the `0x48` as not registered. Its result decides whether the own
///    router is asked for this family (§7.3, `HostRouter.checked`) — open:
///    no.
/// 2. **An untouched port** (the second attempt, not before
///    [kOpenAgainAfter]): a second UDP socket that has never sent anything,
///    named in the `0x48`. It finds a family open without any state in
///    between even where the helper of the first attempt was already
///    touched. It does not ask the router.
///
/// If either finds the family open, no keep-alive runs on it
/// (`keep_alive.dart`) and the node's reachability is evidenced (§11.8a).
/// If nothing arrives, the family counts as not open — silence is not
/// evidence of anything else (§11.8).
///
/// The untouched port carries only `0x4A` (and the shell's handshake it
/// answers after the first packet has already arrived), never delivery,
/// like the probe port (§11.1). It is closed after every check.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/board_node.dart' show NodeAnswer;
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/neighbourhood.dart';
import 'package:mycelium/node.dart';
import 'package:mycelium/node_helpers.dart' show interfacesAsRead;
import 'package:mycelium/outside_address.dart' show fromOutsideReachable;
import 'package:mycelium/outside_route.dart' show kIdentifierLength;
import 'package:mycelium/shell.dart';
import 'package:mycelium/split.dart';
import 'package:mycelium/trace.dart' show traceOn;
import 'package:mycelium/wire.dart';

/// How long the `0x4A` may take — it costs the helper's handshake first.
const Duration kOpenDeadline = Duration(seconds: 5);

/// Checks per family and (network, fixed neighbour): the data port, then
/// an untouched port.
const int kOpenAttempts = 2;

/// The second check comes no sooner — the neighbour answers a device at
/// most once a minute (`open_check_answer.dart`).
const Duration kOpenAgainAfter = Duration(minutes: 1);

/// What the node knows about one family.
enum FamilyOpen { unknown, open, notOpen }

class _Done {
  final String key;
  int attempts = 0;
  DateTime last;
  _Done(this.key, this.last);
}

class OpenCheck {
  final Node _k;
  final Duration deadline;

  /// Whether the fixed neighbour lies outside the own segment — different
  /// only for probes on 127.0.0.1: towards a neighbour in the own segment
  /// nothing in between is checked.
  bool Function(InternetAddress a) outside = fromOutsideReachable;

  /// A family was found open — the host network lets the keep-alive look.
  void Function(InternetAddressType type)? onOpen;

  /// The check of the DATA PORT for [type] ended: `true` open, `false`
  /// closed, no answer, or an answer that proves nothing. The host network
  /// hands it to the router (§7.3).
  void Function(InternetAddressType type, bool open)? onDataPort;

  /// A check of [type] started at an edge has ended and its result stands
  /// ([stateOf]; [running] no longer names it) — not a check of [byHand],
  /// not one of an old network. The callability assistant decides here
  /// (§25.9): the router may have answered before the check could run.
  void Function(InternetAddressType type)? onEdgeCheckEnded;

  /// Changeable ONLY for tests.
  DateTime Function() now = DateTime.now;

  final Random _random = Random.secure();
  final Map<InternetAddressType, FamilyOpen> _state = {};
  final Map<InternetAddressType, _Done> _done = {};
  final Set<InternetAddressType> _running = {};
  final Set<void Function()> _open = {};
  final Map<String, Completer<void>> _answers = {};
  int _network = 0;
  DateTime _networkSince = DateTime.now();
  bool _stopped = false;

  /// Counters for probes and the network statistics (§25) — read only.
  int checks = 0;
  int foundOpen = 0;

  /// The port named in the last check — ONLY for probes.
  int? lastUntouchedPort;
  int? lastNamedPort;

  OpenCheck(this._k, {this.deadline = kOpenDeadline});

  FamilyOpen stateOf(InternetAddressType type) =>
      _state[type] ?? FamilyOpen.unknown;

  bool isOpen(InternetAddressType type) => stateOf(type) == FamilyOpen.open;

  /// Whether a check of [type] is under way.
  bool running(InternetAddressType type) => _running.contains(type);

  /// Edge network change: what was found belongs to the old network.
  void networkChanged() {
    _network++;
    _networkSince = DateTime.now();
    _k.codeRoute.registration.spoken.forget(); // the next 0x25 names the address anew
    _state.clear();
    _done.clear();
    edge();
  }

  /// The node stops: a running check ends at once.
  void stop() {
    _stopped = true;
    for (final c in List.of(_open)) {
      c();
    }
    _open.clear();
  }

  /// An edge: check every family the fixed neighbour is confirmed in.
  void edge() {
    if (_stopped) return;
    final t = now();
    final f = _k.neighbourhood.fixedNeighbour;
    if (f == null) return;
    for (final type in [InternetAddressType.IPv4, InternetAddressType.IPv6]) {
      if (_running.contains(type)) continue;
      if (!_k.speaks(type == InternetAddressType.IPv4
          ? InternetAddress.loopbackIPv4
          : InternetAddress.loopbackIPv6)) {
        continue;
      }
      final a = _k.codeRoute.registration.spoken
          .of(f, type, t.subtract(Neighbourhood.staleAfter));
      if (a == null || !outside(a.address)) continue;
      final key = '$_network/${f.id}';
      var d = _done[type];
      if (d != null && d.key != key) {
        _state.remove(type); // another fixed neighbour: ask anew
        d = null;
      }
      if (d != null &&
          (_state[type] == FamilyOpen.open ||
              d.attempts >= kOpenAttempts ||
              t.difference(d.last) < kOpenAgainAfter)) {
        continue;
      }
      final dataPort = d == null;
      // The data port only once the neighbour holds this network's
      // registration — before it, it drops the 0x48 (§8.1).
      final r = _k.codeRoute.registration.answeredAt(f);
      if (dataPort && (r == null || r.isBefore(_networkSince))) continue;
      d ??= _done[type] = _Done(key, t);
      d
        ..attempts += 1
        ..last = t;
      unawaited(_run(type, (a.address, a.port), dataPort));
    }
  }

  /// "Check now" in the callability assistant (§25.9, §8.1, D-156): the
  /// FIRST check (the data port) once more for every family not already
  /// evidenced open — only on that press, never by itself. A family whose
  /// last check is less than [kOpenAgainAfter] ago runs none: the neighbour
  /// answers `0x48` at most once a minute per device. Not counted against
  /// the two checks of an edge; where no edge check ran yet in this
  /// network, this one stands for its first. Completes when the started
  /// checks ended and names the address types checked.
  Future<List<InternetAddressType>> byHand() async {
    if (_stopped) return const [];
    final t = now();
    final f = _k.neighbourhood.fixedNeighbour;
    if (f == null) return const [];
    // Before this network's registration the neighbour drops the 0x48.
    final r = _k.codeRoute.registration.answeredAt(f);
    if (r == null || r.isBefore(_networkSince)) return const [];
    final key = '$_network/${f.id}';
    final checked = <InternetAddressType>[];
    final runs = <Future<void>>[];
    for (final type in [InternetAddressType.IPv4, InternetAddressType.IPv6]) {
      if (_running.contains(type) || isOpen(type)) continue;
      if (!_k.speaks(type == InternetAddressType.IPv4
          ? InternetAddress.loopbackIPv4
          : InternetAddress.loopbackIPv6)) {
        continue;
      }
      final a = _k.codeRoute.registration.spoken
          .of(f, type, t.subtract(Neighbourhood.staleAfter));
      if (a == null || !outside(a.address)) continue;
      var d = _done[type];
      if (d != null && d.key != key) {
        _state.remove(type); // another fixed neighbour: ask anew
        d = null;
      }
      if (d != null && t.difference(d.last) < kOpenAgainAfter) continue;
      if (d == null) {
        d = _done[type] = _Done(key, t)..attempts = 1;
      } else {
        d.last = t;
      }
      checked.add(type);
      runs.add(_run(type, (a.address, a.port), true, byHand: true));
    }
    await Future.wait(runs);
    return checked;
  }

  Future<void> _run(InternetAddressType type,
      (InternetAddress, int) target, bool dataPort,
      {bool byHand = false}) async {
    _running.add(type);
    final network = _network;
    var stale = false;
    try {
      final r = dataPort ? await checkDataPort(target) : await check(target);
      if (_stopped) return;
      if (network != _network) {
        stale = true;
        return;
      }
      if (dataPort) onDataPort?.call(type, r ?? false);
      if (r == null) return;
      final wasOpen = _state[type] == FamilyOpen.open;
      if (r || !wasOpen) _state[type] = r ? FamilyOpen.open : FamilyOpen.notOpen;
      final what = dataPort ? 'data port' : 'untouched port';
      _k.report('Open check ${type.name} ($what) towards '
          '${target.$1.address}:${target.$2}: '
          '${r ? "open — no keep-alive on it, reachability evidenced" : "nothing that proves it arrived — not open"}'
          ' (§8.1)');
      if (r && !wasOpen) {
        foundOpen++;
        _k.passiveProof?.evidenced('open check ${type.name}');
        onOpen?.call(type);
      }
    } finally {
      _running.remove(type);
      // A check of the old network ended after a network change: the new
      // network's check starts now, at this edge.
      if (stale) edge();
      if (!stale && !_stopped && !byHand) onEdgeCheckEnded?.call(type);
    }
  }

  /// ONE check of the DATA PORT towards the fixed neighbour at [target]:
  /// `true` open, `false` nothing that proves it arrived. No packet if the
  /// passive proof already holds for the family.
  Future<bool> checkDataPort((InternetAddress, int) target) async {
    final proof = _k.passiveProof;
    final type = target.$1.type;
    if (_stopped || proof == null) return false;
    checks++;
    if (proof.provenFor(type)) return true;
    final nonce = _nonce();
    final key = nonce.join(',');
    final arrived = _answers[key] = Completer<void>();
    lastNamedPort = _k.port;
    _traceAsk(target, 'data port');
    _k.outsideRoute.send(_ask(_k.port, nonce), target.$1, target.$2);
    try {
      await arrived.future.timeout(deadline);
    } on TimeoutException {
      return false;
    } finally {
      _answers.remove(key);
    }
    // The helper's first packet reached the data port before the data port
    // ever sent to it — only then is it evidence (§11.8a).
    final open = proof.provenFor(type);
    if (!open) {
      _k.report('Open check ${type.name}: the 0x4A came from a node the data '
          'port had already sent to — it proves nothing (§8.1)');
    }
    return open;
  }

  /// Measurement (S448 FE-P2-1): where the `0x48` goes and from where the
  /// fixed neighbour's last `0x25` came.
  void _traceAsk((InternetAddress, int) target, String what) {
    if (!traceOn) return;
    final f = _k.neighbourhood.fixedNeighbour;
    _k.report('TRACE open 0x48 ($what) to ${target.$1.address}:${target.$2}'
        ' (last 0x25 from '
        '${f == null ? "no fixed neighbour" : _k.codeRoute.registration.answeredByText(f.id)})');
  }

  /// A `0x4A` at the data port (`open_check_answer.dart`).
  void openArrived(Uint8List packet, InternetAddress from, int fromPort) {
    if (packet.length != 1 + kIdentifierLength) return;
    final c = _answers[Uint8List.sublistView(packet, 1).join(',')];
    if (c != null && !c.isCompleted) c.complete();
  }

  /// ONE check towards the fixed neighbour at [target] with an untouched
  /// port: `true` open, `false` nothing arrived, `null` no untouched port
  /// could be opened.
  Future<bool?> check((InternetAddress, int) target) async {
    if (_stopped) return null;
    checks++;
    Wire? wire;
    Shell? shell;
    Splitter? splitter;
    var closed = false;
    void close() {
      if (closed) return;
      closed = true;
      splitter?.close();
      shell?.close();
      wire?.close();
    }

    _open.add(close);
    try {
      wire = await Wire.open(port: 0, interfaces: interfacesAsRead, report: (_) {});
      // No socket of the target's kind (§11.1, S427: both kinds equal).
      if (target.$1.type == InternetAddressType.IPv6 ? !wire.hasIpv6 : !wire.hasIpv4) {
        return null;
      }
      shell = Shell(wire, report: (_) {});
      final nonce = _nonce();
      final arrived = Completer<bool>();
      // Silent like wire and shell above: the splitter's reports name the
      // probed address and port, and a default report would print them
      // unredacted to stderr, i.e. into daemon-stdio.log (S403 finding 2a).
      splitter = Splitter(shell, report: (_) {}, onShipment: (data, from, fromPort) {
        if (data.length == 1 + kIdentifierLength &&
            data[0] == kinds.kOpen &&
            _same(data, 1, nonce) &&
            !arrived.isCompleted) {
          arrived.complete(true);
        }
      });
      final port = wire.port;
      lastUntouchedPort = lastNamedPort = port;
      _traceAsk(target, 'untouched port');
      _k.outsideRoute.send(_ask(port, nonce), target.$1, target.$2);
      return await arrived.future.timeout(deadline, onTimeout: () => false);
    } on Object catch (e) {
      _k.report('Open check: untouched port failed ($e)');
      return null;
    } finally {
      _open.remove(close);
      close();
    }
  }

  Uint8List _nonce() => Uint8List.fromList(
      List<int>.generate(kIdentifierLength, (_) => _random.nextInt(256)));

  /// `0x48`: kind + port (2, little end first) + the 16 random bytes — the
  /// layout every 4.2 neighbour reads (§8.1).
  static Uint8List _ask(int port, Uint8List nonce) =>
      Uint8List(3 + kIdentifierLength)
        ..[0] = kinds.kIsMyFamilyOpen
        ..[1] = port & 0xFF
        ..[2] = (port >> 8) & 0xFF
        ..setRange(3, 3 + kIdentifierLength, nonce);

  static bool _same(Uint8List a, int offset, Uint8List b) {
    for (var i = 0; i < b.length; i++) {
      if (a[offset + i] != b[i]) return false;
    }
    return true;
  }
}
