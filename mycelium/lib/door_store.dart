/// What survives a restart for the door (S457 E-17 A): this node's own door
/// key and certificate, and the doors it learned — from invitation lines
/// (`.d`, `card_door.dart`) and from cover (`0x07`).
///
/// ── WHY A RECORD OF ITS OWN ────────────────────────────────────────────────
///
/// For the same reason as `standing_store.dart`: the host memory is cleared
/// by a reader of another version, and with it the fixed port and the device
/// code would go. A 4.2.10 device never opens this record.
///
/// ── LAYOUT ─────────────────────────────────────────────────────────────────
/// ```
/// version (1 B, 0x01) | own door key (16 B)
/// certificate length (u16) | certificate PEM | key length (u16) | key PEM
/// count (1 B, ≤ kDoorsKeptAtMost) | per door: type + address + port | key 16
/// ```
/// Unreadable or of another version: a new own key is drawn and the learned
/// doors start empty — a door whose key changes is found again through cover;
/// the invitations already issued with its entry lose it, which is why the
/// key is kept and never drawn anew while the record reads.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/card.dart' show CardFormatError, addressRead, addressWrite;
import 'package:mycelium/device_records.dart';
import 'package:mycelium/door_certificate.dart' show DoorCertificate;
import 'package:mycelium/door_entry.dart';

/// The record's name beside `host`, `post_box`, `outside`, `standing`.
const String kRecordDoor = 'door';

/// Learned doors kept, newest first.
const int kDoorsKeptAtMost = 16;

const int _version = 1;

class DoorStore {
  final DeviceRecords? _records;
  final void Function(String)? _report;
  late Uint8List _key;
  DoorCertificate? _certificate;
  final List<DoorEntry> _known = [];

  /// [records] `null`: memory only (probes, a node without storage).
  DoorStore(this._records, {void Function(String)? report}) : _report = report {
    final r = _records;
    final bytes = r == null || !r.holds(kRecordDoor) ? null : r.read(kRecordDoor);
    if (bytes != null && bytes.isNotEmpty) {
      try {
        _decode(bytes);
        return;
      } on Object catch (e) {
        _known.clear();
        _certificate = null;
        _report?.call('door: record unreadable ($e) — a new door key');
      }
    }
    final rnd = Random.secure();
    _key = Uint8List.fromList(List.generate(kDoorKeyLength, (_) => rnd.nextInt(256)));
    save();
  }

  /// This node's door key — the same across restarts.
  Uint8List get key => _key;

  /// The certificate, once drawn.
  DoorCertificate? get certificate => _certificate;
  set certificate(DoorCertificate? c) {
    _certificate = c;
    save();
  }

  /// The doors learned, newest first.
  List<DoorEntry> get known => List.unmodifiable(_known);

  /// Takes [doors] as newest (an entry with an address already known
  /// replaces it — the door's key may have changed); entries with this
  /// node's own key are not doors to call. `true` when something changed.
  bool learn(Iterable<DoorEntry> doors) {
    var changed = false;
    for (final d in doors.toList().reversed) {
      if (_sameKey(d.key, _key)) continue;
      final at = _known.indexWhere((k) => k.sameAddress(d));
      if (at == 0 && _known[0].same(d)) continue;
      if (at >= 0) _known.removeAt(at);
      _known.insert(0, d);
      changed = true;
    }
    if (_known.length > kDoorsKeptAtMost) {
      _known.removeRange(kDoorsKeptAtMost, _known.length);
    }
    if (changed) save();
    return changed;
  }

  void save() {
    final r = _records;
    if (r == null) return;
    final b = BytesBuilder()
      ..addByte(_version)
      ..add(_key);
    void text(String? s) {
      final t = s == null ? const <int>[] : ascii.encode(s);
      b
        ..addByte(t.length & 0xFF)
        ..addByte(t.length >> 8)
        ..add(t);
    }

    text(_certificate?.certificate);
    text(_certificate?.key);
    b.addByte(_known.length);
    for (final d in _known) {
      addressWrite(b, d.address);
      b.add(d.key);
    }
    try {
      r.write(kRecordDoor, b.toBytes());
    } on Object catch (e) {
      _report?.call('door: record not written ($e)');
    }
  }

  void _decode(Uint8List bytes) {
    var i = 0;
    Uint8List read(int n) {
      if (i + n > bytes.length) throw CardFormatError('door record too short');
      return Uint8List.sublistView(bytes, i, i += n);
    }

    if (read(1)[0] != _version) throw CardFormatError('door record version');
    _key = Uint8List.fromList(read(kDoorKeyLength));
    String text() {
      final l = read(2);
      return ascii.decode(read(l[0] | (l[1] << 8)));
    }

    final c = text(), k = text();
    _certificate = c.isEmpty || k.isEmpty ? null : (certificate: c, key: k);
    final n = read(1)[0];
    if (n > kDoorsKeptAtMost) throw CardFormatError('door count $n');
    for (var j = 0; j < n; j++) {
      _known.add(DoorEntry(addressRead(read, 'door ${j + 1}'),
          Uint8List.fromList(read(kDoorKeyLength))));
    }
    if (i != bytes.length) throw CardFormatError('door record too long');
  }
}

bool _sameKey(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}
