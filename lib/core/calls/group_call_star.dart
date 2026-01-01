/// The star of the control plane above 25 participants (§17.1.1, S457).
///
/// §17.1.1: "The control plane is meshed to 25 participants over the media
/// pairs of §17.7 and has no topology of its own. […] Above 25 participants
/// the mesh gives way to a star. From 26 on, one participant becomes the
/// control root, every other talks only to it, and the root **aggregates**."
///
/// ── WHAT THE STAR CARRIES ─────────────────────────────────────────────
///
/// Every leaf sends the root its own speech level and its readiness
/// ([ControlRecordType.speechLevel], [ControlRecordType.readiness]), once per
/// control tick. The root sends every leaf the *filtered* state, once per
/// tick ([ControlRecordType.starState]): "the four loudest speakers, the
/// presenting participant, the layout version, a readiness bitmap and the
/// tree version". That is the norm's own figure for the traffic — "1.4 kbps
/// at a leaf, (N-1) x 1.4 kbps at the root", one 176-B frame per second and
/// pair — and it runs only while a call of more than 25 runs (rule 5: a
/// running call, not idle). Leaves measure only the root for RTT
/// ("Leaves no longer measure each other, only the root"); that part lives
/// in `GroupCallManager._sendRttPings`.
///
/// ── WHO THE ROOT IS ───────────────────────────────────────────────────
///
/// "The root is chosen like any relay (§17.7): reachability first, then
/// link type, then power source, then measured upload. It is **not**
/// automatically the call initiator." That is exactly the ranking by which
/// the crystal of §17.7 — which every call above 6 participants already
/// runs — chooses its root (`crystalRank`, `GroupCallCrystal._bestRoot`),
/// and the crystal is what makes every participant believe in the SAME root
/// without a further exchange. So the control root is the crystal root; the
/// star asks it through [GroupCallStar.rootOf] and adds no election of its
/// own. When the root leaves or its media pairs end, the crystal chooses the
/// next one (offers naming a root that is no longer joined are no longer
/// valid), and the star follows on its next tick: a root it does not see
/// joined is no root, and the reports collected by an earlier root are
/// dropped ([GroupCallStar.tick]).
///
/// ── WHAT THE STAR CANNOT DO, NAMED ────────────────────────────────────
///
/// A control frame rides a Plane D session, and a session exists only on a
/// media pair — between two contacts with call consent (§17.7). A leaf that
/// is no contact of the root has no way to it: its reports do not arrive and
/// the root's state does not reach it. The norm says nothing about that
/// case; the leaf keeps reading the speech levels from the media it hears,
/// as in the mesh, and says so once in its log.
library;

import 'dart:typed_data';

import 'package:cleona/core/calls/call_control_frame.dart';

/// The largest call whose control plane is a mesh (§17.1.1: "meshed to 25
/// participants"); from one more on it is a star.
const int kControlMeshCeiling = 25;

/// The shape of the control plane (§17.1.1, §17.7 table "Control").
enum ControlShape { mesh, star }

/// "mesh to 25, star above" (§17.7) — by the number of joined participants,
/// the own device included.
ControlShape controlShapeFor(int joinedCount) =>
    joinedCount > kControlMeshCeiling ? ControlShape.star : ControlShape.mesh;

/// How many speakers the filtered state names (§17.1.1: "the four loudest
/// speakers").
const int kStarLoudest = 4;

/// The presenter field of a state without a presenting participant.
const int kStarNoPresenter = 0xFF;

/// The filtered state the root sends (§17.1.1), indices resolved.
final class StarState {
  const StarState({
    required this.treeVersion,
    required this.layoutVersion,
    required this.presenter,
    required this.loudest,
    required this.ready,
  });

  final int treeVersion;
  final int layoutVersion;

  /// The presenting participant, or `null`.
  final String? presenter;

  /// The loudest speakers, loudest first, at most [kStarLoudest], with their
  /// level 0..1.
  final List<(String, double)> loudest;

  /// The participants that showed themselves ready.
  final Set<String> ready;
}

/// `roster(2) ‖ treeVersion(2) ‖ layoutVersion(2) ‖ presenter(1) ‖
/// count(1) ‖ [index(1) ‖ level(1)]*count ‖ readiness bitmap(B)`, `B` as in
/// [subtreeBitmapBytes]. 20 B at 25 and at 30 participants, 23 B at 50 —
/// inside the 131 B a record carries at every size, which is the point the
/// norm makes about aggregation ("That fits at every size").
ControlRecord buildStarState(List<String> list, StarState s) {
  final h = rosterHash(list);
  final loudest = s.loudest.take(kStarLoudest).toList();
  final b = subtreeBitmapBytes(list.length);
  final v = Uint8List(8 + 2 * loudest.length + b);
  v[0] = h >> 8;
  v[1] = h & 0xFF;
  v[2] = (s.treeVersion >> 8) & 0xFF;
  v[3] = s.treeVersion & 0xFF;
  v[4] = (s.layoutVersion >> 8) & 0xFF;
  v[5] = s.layoutVersion & 0xFF;
  final p = s.presenter == null ? -1 : list.indexOf(s.presenter!);
  v[6] = p < 0 ? kStarNoPresenter : p;
  v[7] = loudest.length;
  var o = 8;
  for (final (hex, level) in loudest) {
    final i = list.indexOf(hex);
    if (i < 0) throw ArgumentError('speaker outside the list');
    v[o] = i;
    v[o + 1] = (level.clamp(0.0, 1.0) * 255).round();
    o += 2;
  }
  for (final r in s.ready) {
    final i = list.indexOf(r);
    if (i >= 0) v[o + (i >> 3)] |= 1 << (i & 7);
  }
  return ControlRecord(ControlRecordType.starState, v);
}

/// Reads a filtered state against [list]. `null` if it is not well-formed
/// or points into another participant list — a state for another list is
/// not half an answer (the rule of every indexed record, `rosterHash`).
StarState? readStarState(ControlRecord r, List<String> list) {
  final v = r.value;
  if (r.type != ControlRecordType.starState || v.length < 8) return null;
  if (((v[0] << 8) | v[1]) != rosterHash(list)) return null;
  final count = v[7];
  final b = subtreeBitmapBytes(list.length);
  if (count > kStarLoudest || v.length != 8 + 2 * count + b) return null;
  if (v[6] != kStarNoPresenter && v[6] >= list.length) return null;
  final loudest = <(String, double)>[];
  var o = 8;
  for (var c = 0; c < count; c++) {
    if (v[o] >= list.length) return null;
    loudest.add((list[v[o]], v[o + 1] / 255.0));
    o += 2;
  }
  return StarState(
    treeVersion: (v[2] << 8) | v[3],
    layoutVersion: (v[4] << 8) | v[5],
    presenter: v[6] == kStarNoPresenter ? null : list[v[6]],
    loudest: loudest,
    ready: <String>{
      for (var i = 0; i < list.length; i++)
        if (v[o + (i >> 3)] & (1 << (i & 7)) != 0) list[i],
    },
  );
}

/// The [kStarLoudest] loudest of [levels], loudest first; silence (0) is
/// no speaker, equal levels fall to the smaller identifier so that the
/// root's choice does not depend on map order.
List<(String, double)> loudestOf(Map<String, double> levels) {
  final l = [
    for (final MapEntry(key: k, value: v) in levels.entries)
      if (v > 0) (k, v),
  ]..sort((a, b) {
      final c = b.$2.compareTo(a.$2);
      return c != 0 ? c : a.$1.compareTo(b.$1);
    });
  return l.take(kStarLoudest).toList();
}

/// One participant's side of the star.
class GroupCallStar {
  GroupCallStar({
    required this.ownHex,
    required this.roster,
    required this.joined,
    required this.rootOf,
    required this.ownLevel,
    required this.ownReady,
    required this.presenter,
    required this.treeVersion,
    required this.send,
    this.onState,
    this.log,
  });

  final String ownHex;

  /// The sorted participant list every index points into.
  final List<String> Function() roster;

  /// The joined participants, the own device included.
  final List<String> Function() joined;

  /// The root the crystal believes in (§17.7 ranking), or `null` without a
  /// crystal.
  final String? Function() rootOf;

  /// This device's own speech level 0..1 (the captured signal).
  final double Function() ownLevel;

  /// This device's readiness (it captures and plays).
  final bool Function() ownReady;

  /// The participant presenting now, or `null`.
  final String? Function() presenter;

  /// The root's tree version (edges of its crystal place).
  final int Function() treeVersion;

  /// Queues a record for [toHex] on the control plane; `false` if no
  /// session carries to it.
  final bool Function(String toHex, ControlRecord record) send;

  /// The state every participant applies — from the root, or at the root
  /// its own aggregate.
  final void Function(StarState state)? onState;
  final void Function(String line)? log;

  /// At the root: the levels and readiness its leaves reported.
  final Map<String, double> _levels = {};
  final Map<String, bool> _ready = {};

  String? _root;
  ControlShape _shape = ControlShape.mesh;
  int _layoutVersion = 0;
  String? _lastPresenter;
  bool _toldNoWay = false;
  StarState? _state;
  int _stateAge = 0;

  /// Ticks without a state from the root after which a leaf drops the last
  /// one and reads speech levels from the media it hears again: a root that
  /// stays silent (gone before the crystal noticed, an older version, no
  /// media pair) must not freeze the speaker frame. Three ticks are two
  /// lost frames of margin at the 1 Hz of §17.1.1.
  static const int stateStaleTicks = 3;

  ControlShape get shape => _shape;

  /// The control root while the star runs, `null` in the mesh.
  String? get root => _shape == ControlShape.star ? _root : null;
  bool get isRoot => root == ownHex;

  /// The last state applied, `null` in the mesh or before the first one.
  StarState? get state => _shape == ControlShape.star ? _state : null;

  /// One control tick (§17.1.1, 1 Hz): decide the shape and the root, then
  /// the leaf reports or the root aggregates and sends.
  void tick() {
    final now = joined();
    final shape = controlShapeFor(now.length);
    if (shape != _shape) {
      _log(shape == ControlShape.star
          ? '${now.length} participants — the control plane becomes a star '
              '(§17.1.1, from ${kControlMeshCeiling + 1} on)'
          : '${now.length} participants — the control plane is a mesh again '
              '(§17.1.1, to $kControlMeshCeiling)');
      _shape = shape;
      _reset();
    }
    if (_shape == ControlShape.mesh) return;
    final r = rootOf();
    final root = r != null && now.contains(r) ? r : null;
    if (root != _root) {
      _log(root == null
          ? 'control root ${_s(_root)} gone — waiting for the crystal to '
              'choose the next (§17.7 ranking)'
          : 'control root ${_s(_root)} -> ${_s(root)}'
              '${root == ownHex ? ' (this device aggregates)' : ''}');
      _root = root;
      _reset();
    }
    if (root == null) return;
    if (root == ownHex) {
      _aggregate(now);
    } else {
      if (_state != null && ++_stateAge > stateStaleTicks) {
        _log('no state from the control root ${_s(root)} for '
            '$stateStaleTicks ticks — speech levels come from the media '
            'heard until it sends again');
        _state = null;
      }
      _report(root);
    }
  }

  /// A control record of the star from [fromHex]; `true` if it was the
  /// star's.
  bool handle(String fromHex, ControlRecord record) {
    switch (record.type) {
      case ControlRecordType.speechLevel:
      case ControlRecordType.readiness:
        if (!isRoot || record.value.isEmpty) return false;
        if (record.type == ControlRecordType.speechLevel) {
          _levels[fromHex] = record.value[0] / 255.0;
        } else {
          _ready[fromHex] = record.value[0] != 0;
        }
        return true;
      case ControlRecordType.starState:
        // Only from the root this device believes in: a state from anyone
        // else would let one participant steer everybody's layout.
        if (_shape != ControlShape.star || fromHex != _root || isRoot) {
          return true;
        }
        final s = readStarState(record, roster());
        if (s == null) {
          _log('state from ${_s(fromHex)} dropped — not well-formed or for '
              'another participant list');
          return true;
        }
        _apply(s);
        return true;
      default:
        return false;
    }
  }

  void clear() {
    _shape = ControlShape.mesh;
    _root = null;
    _reset();
  }

  void _reset() {
    _levels.clear();
    _ready.clear();
    _state = null;
    _stateAge = 0;
    _toldNoWay = false;
  }

  void _report(String root) {
    final level = Uint8List.fromList([(ownLevel().clamp(0.0, 1.0) * 255).round()]);
    final ok = send(root, ControlRecord(ControlRecordType.speechLevel, level)) &&
        send(root,
            ControlRecord(ControlRecordType.readiness,
                Uint8List.fromList([ownReady() ? 1 : 0])));
    if (!ok && !_toldNoWay) {
      _toldNoWay = true;
      _log('no media pair to the control root ${_s(root)} — its state does '
          'not reach this device; speech levels come from the media heard '
          '(§17.1.1, §17.7)');
    }
  }

  void _aggregate(List<String> now) {
    final list = roster();
    final levels = <String, double>{
      for (final MapEntry(key: k, value: v) in _levels.entries)
        if (now.contains(k) && list.contains(k)) k: v,
      ownHex: ownLevel(),
    };
    final p = presenter();
    if (p != _lastPresenter) {
      _lastPresenter = p;
      _layoutVersion = (_layoutVersion + 1) & 0xFFFF;
    }
    final state = StarState(
      treeVersion: treeVersion() & 0xFFFF,
      layoutVersion: _layoutVersion,
      presenter: p != null && list.contains(p) ? p : null,
      loudest: loudestOf(levels),
      ready: <String>{
        for (final MapEntry(key: k, value: v) in _ready.entries)
          if (v && now.contains(k) && list.contains(k)) k,
        if (ownReady()) ownHex,
      },
    );
    final record = buildStarState(list, state);
    var unreached = 0;
    for (final leaf in now) {
      if (leaf == ownHex) continue;
      if (!send(leaf, record)) unreached++;
    }
    if (unreached > 0 && !_toldNoWay) {
      _toldNoWay = true;
      _log('control root without a media pair to $unreached leaf/leaves — '
          'the state does not reach them (§17.1.1, §17.7)');
    }
    _apply(state);
  }

  void _apply(StarState s) {
    _state = s;
    _stateAge = 0;
    onState?.call(s);
  }

  void _log(String line) => log?.call(line);

  static String _s(String? hex) =>
      hex == null ? '-' : (hex.length > 8 ? hex.substring(0, 8) : hex);
}
