/// What survives a restart for the stable nodes (S457 E-17, B-F1 a): the
/// persistent first-confirmation stamp of every remembered neighbour address,
/// and the stable nodes read from invitation lines (`card_stable.dart`) —
/// source 3 of §11.8.3 "the addresses … carried in the invitation data … and
/// those learned from later invitations", next to the relays of read cards.
///
/// ── WHY A RECORD OF ITS OWN ────────────────────────────────────────────────
///
/// The host memory (`host_memory.dart`, version 9) is rejected and cleared
/// by every reader of another version, and with it the fixed port and the
/// device code would go (`memory_enforcer.dart`). An update from 4.2.8–4.2.10
/// must not cost them (CLAUDE.md "Linien": a format change reads old and
/// new). The stamps therefore lie beside it, under their own name; a 4.2.10
/// device never opens the record, and a device without it starts every
/// standing at its next confirmation — which is exactly the case of a
/// first start.
///
/// ── LAYOUT ─────────────────────────────────────────────────────────────────
/// ```
/// version (1 B, 0x01)
/// count (u16) | per address: type + address + port (card codec) | first (u64 ms)
/// count (1 B, ≤ kStableFromCardsAtMost) | per stable node: holds (1 B 0/1)
///     | type + address + port
/// -- only while a join of a line naming stable nodes is open (§8.2) --
/// count (1 B, ≤ kStandingLinesAtMost) | per line, newest first:
///     invitation code (16 B) | expiry (u32 s) | nodes (1 B, 1–3)
///     | per node: holds (1 B 0/1) | type + address + port
/// ```
/// The last section belongs to the open joins: the first-contact store keeps
/// the bare card, and an older release rejects any field more in it. A record
/// without the section is a complete one; a damaged section is dropped alone.
/// Unreadable or of another version: ignored and rewritten at the next save —
/// it holds hints and stamps, nothing that would be lost for good.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/card.dart'
    show Card, CardAddress, addressRead, addressWrite;
import 'package:mycelium/card_stable.dart' show StableNode, kStableAtMost;
import 'package:mycelium/device_records.dart';
import 'package:mycelium/invitation.dart' show kGracePeriodSeconds;
import 'package:mycelium/memory_invitation.dart' show Reader;
import 'package:mycelium/neighbourhood.dart';
import 'package:mycelium/node_helpers.dart' show hexFrom;

/// The record's name beside `host`, `post_box`, `outside`.
const String kRecordStanding = 'standing';

/// Stable nodes kept from read lines: those of three invitations, newest
/// first — as many lines' worth as relays are kept (`kRelayAtMost`).
const int kStableFromCardsAtMost = 3 * kStableAtMost;

/// Lines kept for open joins; above it the oldest give way (at most 5 KB).
const int kStandingLinesAtMost = 64;

typedef _Line = ({Uint8List code, int expiry, List<StableNode> nodes});

const int _version = 1;

/// More remembered addresses than this cannot exist (32 × 4).
const int _stampsAtMost =
    Neighbourhood.atMost * kAddressesPerNeighbour;

class StandingStore {
  final DeviceRecords? _records;
  final Map<String, DateTime> _first = {};
  final List<StableNode> _fromCards = [];
  final List<_Line> _lines = [];
  final void Function(String)? _report;

  /// [records] `null`: memory only (probes, a node without storage).
  StandingStore(this._records, {void Function(String)? report})
      : _report = report {
    final r = _records;
    final bytes = r == null || !r.holds(kRecordStanding) ? null : r.read(kRecordStanding);
    if (bytes == null || bytes.isEmpty) return;
    try {
      _decode(bytes);
    } on Object catch (e) {
      _first.clear();
      _fromCards.clear();
      report?.call('standing: record unreadable ($e) — ignored, rewritten');
    }
  }

  /// The stable nodes read from invitation lines, newest first.
  List<StableNode> get fromCards => List.unmodifiable(_fromCards);

  /// [remembered] with the first-confirmation stamps this record holds.
  List<Neighbour> apply(List<Neighbour> remembered) => [
        for (final n in remembered)
          n.copy(addresses: [
            for (final a in n.addresses)
              NeighbourAddress(a.address, a.port, a.last,
                  first: a.confirmedEver ? (_first[a.key] ?? a.first) : null)
          ])
      ];

  /// Takes the stamps of [remembered] (what the host memory saves) and
  /// writes the record.
  void save(List<Neighbour> remembered) {
    _first.clear();
    for (final n in remembered) {
      for (final a in n.addresses) {
        final f = a.first;
        if (f != null && a.confirmedEver) _first[a.key] = f;
      }
    }
    _write();
  }

  /// Admits the stable nodes of a read line, the newest first; above
  /// [kStableFromCardsAtMost] the oldest give way. `true` if the list
  /// changed — then it is written.
  bool admit(List<StableNode> fresh) {
    final before = _key(_fromCards);
    for (final s in fresh.reversed) {
      _fromCards
        ..removeWhere((x) => x.address.equal(s.address))
        ..insert(0, s);
    }
    if (_fromCards.length > kStableFromCardsAtMost) {
      _fromCards.removeRange(kStableFromCardsAtMost, _fromCards.length);
    }
    if (_key(_fromCards) == before) return false;
    _write();
    return true;
  }

  /// How many lines are kept for open joins.
  int get lineCount => _lines.length;

  /// The stable nodes the line of invitation [code] named; empty if none kept.
  List<StableNode> lineNodes(Uint8List code) {
    final c = hexFrom(code);
    for (final l in _lines) {
      if (hexFrom(l.code) == c) return l.nodes;
    }
    return const [];
  }

  /// Keeps the [nodes] of the line of invitation [code] while a join of it is
  /// open (§8.2, §15.3); written only on a change.
  void lineAdmit(Uint8List code, int expiry, List<StableNode> nodes) {
    if (nodes.isEmpty) return;
    final kept = nodes.take(kStableAtMost).toList();
    if (_key(lineNodes(code)) == _key(kept)) return;
    final c = hexFrom(code);
    _lines
      ..removeWhere((l) => hexFrom(l.code) == c)
      ..insert(0, (code: code, expiry: expiry, nodes: kept));
    if (_lines.length > kStandingLinesAtMost) {
      _lines.removeRange(kStandingLinesAtMost, _lines.length);
    }
    _write();
  }

  /// The join of invitation [code] has ended: its line leaves the record.
  void lineForget(Uint8List code) {
    final before = _lines.length, c = hexFrom(code);
    _lines.removeWhere((l) => hexFrom(l.code) == c);
    if (_lines.length != before) _write();
  }

  static String _key(List<StableNode> l) =>
      [for (final s in l) '${s.address}/${s.holds}'].join(' ');

  void _write() {
    // Past expiry and grace period no answer comes any more (§15.3).
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    _lines.removeWhere((l) => now > l.expiry + kGracePeriodSeconds);
    final r = _records;
    if (r == null) return;
    final b = BytesBuilder()..addByte(_version);
    final stamps = _first.entries.take(_stampsAtMost).toList();
    b.add((ByteData(2)..setUint16(0, stamps.length)).buffer.asUint8List());
    for (final e in stamps) {
      final i = e.key.lastIndexOf(':');
      final ip = InternetAddress(e.key.substring(0, i));
      addressWrite(b, CardAddress(Uint8List.fromList(ip.rawAddress),
          int.parse(e.key.substring(i + 1))));
      b.add((ByteData(8)..setUint64(0, e.value.millisecondsSinceEpoch))
          .buffer
          .asUint8List());
    }
    _nodesWrite(b, _fromCards);
    if (_lines.isNotEmpty) {
      b.addByte(_lines.length);
      for (final l in _lines) {
        b.add(l.code);
        b.add((ByteData(4)..setUint32(0, l.expiry)).buffer.asUint8List());
        _nodesWrite(b, l.nodes);
      }
    }
    r.write(kRecordStanding, b.toBytes());
  }

  static void _nodesWrite(BytesBuilder b, List<StableNode> nodes) {
    b.addByte(nodes.length);
    for (final s in nodes) {
      b.addByte(s.holds ? 1 : 0);
      addressWrite(b, s.address);
    }
  }

  static List<StableNode> _nodesRead(Reader l, int atMost) {
    final m = l.byte();
    if (m > atMost) throw FormatException('$m stable nodes');
    final nodes = <StableNode>[];
    for (var i = 0; i < m; i++) {
      final holds = l.byte();
      if (holds > 1) throw FormatException('holds byte $holds');
      nodes.add((address: addressRead(l.bytes, 'stable ${i + 1}'), holds: holds == 1));
    }
    return nodes;
  }

  void _decode(Uint8List bytes) {
    final l = Reader(bytes);
    if (l.byte() != _version) throw const FormatException('other version');
    final n = l.u16();
    if (n > _stampsAtMost) throw FormatException('$n stamps');
    for (var i = 0; i < n; i++) {
      final a = addressRead(l.bytes, 'stamp ${i + 1}');
      final ip = InternetAddress.fromRawAddress(a.address);
      _first['${ip.address}:${a.port}'] =
          DateTime.fromMillisecondsSinceEpoch(l.u64());
    }
    _fromCards.addAll(_nodesRead(l, kStableFromCardsAtMost));
    if (l.atEnd) return; // no open join, or a record from before the section
    try {
      _linesDecode(l);
    } on Object catch (e) {
      _lines.clear();
      _report?.call('standing: lines of open joins unreadable ($e) — '
          'dropped, the rest of the record stays');
    }
  }

  void _linesDecode(Reader l) {
    final n = l.byte();
    if (n > kStandingLinesAtMost) throw FormatException('$n lines');
    for (var i = 0; i < n; i++) {
      final code = l.bytes(Card.codeLength), expiry = l.u32();
      final nodes = _nodesRead(l, kStableAtMost);
      if (nodes.isEmpty) throw const FormatException('line without nodes');
      _lines.add((code: code, expiry: expiry, nodes: nodes));
    }
    l.done();
  }
}
