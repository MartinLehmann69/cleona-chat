/// What survives a restart for the WebRTC door (S461): this node's own door
/// key, its own UDP port (drawn once and kept, G-14 b), its DTLS certificate
/// and the WebRTC doors it learned from `.w` and `0x08`.
///
/// ── WHY A RECORD OF ITS OWN ───────────────────────────────────────────────
///
/// The record of the door on 443 (`door_store.dart`, version 1) is read by
/// 4.2.11 as well; a field added there would make 4.2.11 read "another
/// version" after a step back and draw a new 443 key. This record no 4.2.11
/// device opens.
///
/// ── LAYOUT ─────────────────────────────────────────────────────────────────
/// ```
/// version (1 B, 0x01) | own door key (16 B) | own UDP port (u16 LE)
/// certificate drawn at (u64 LE, ms) | certificate length (u16) | PEM
/// | key length (u16) | PEM
/// count (1 B, ≤ kWebrtcDoorsKeptAtMost) | per door: the entry codec
/// ```
/// Unreadable or of another version: a new key and port are drawn, the
/// learned doors start empty.
///
/// ── THE CERTIFICATE ───────────────────────────────────────────────────────
///
/// Drawn by the stack as for a browser and renewed after
/// [kWebrtcCertificateDays] — a browser's certificate is short-lived too,
/// and one kept for years would stand out in the clear DTLS handshake. A
/// renewal changes the fingerprint, so the own entries change: cover and
/// the private door carry the new one at their next edge; an invitation
/// issued before loses this door, never the card.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/card.dart' show CardFormatError;
import 'package:mycelium/device_records.dart';
import 'package:mycelium/door_entry.dart' show kDoorKeyLength;
import 'package:mycelium/webrtc_door_entry.dart';

/// The record's name beside `door`.
const String kRecordWebrtcDoor = 'webrtc_door';

/// Learned WebRTC doors kept, newest first.
const int kWebrtcDoorsKeptAtMost = 16;

/// The certificate is drawn anew after this many days.
const int kWebrtcCertificateDays = 29;

/// The range the own UDP port is drawn from — the range of the data port
/// (§11.1), so that it is no fixed, published port.
const int kWebrtcPortLow = 20000, kWebrtcPortHigh = 60000;

const int _version = 1;

class WebrtcDoorStore {
  final DeviceRecords? _records;
  final void Function(String)? _report;
  final Random _random = Random.secure();
  late Uint8List _key;
  late int _port;
  ({String certificate, String key})? _certificate;
  DateTime? _certificateAt;
  final List<WebrtcDoorEntry> _known = [];

  /// [records] `null`: memory only (probes).
  WebrtcDoorStore(this._records, {void Function(String)? report})
      : _report = report {
    final r = _records;
    final bytes = r == null || !r.holds(kRecordWebrtcDoor)
        ? null
        : r.read(kRecordWebrtcDoor);
    if (bytes != null && bytes.isNotEmpty) {
      try {
        _decode(bytes);
        return;
      } on Object catch (e) {
        _known.clear();
        _certificate = null;
        _report?.call('WebRTC door: record unreadable ($e) — new key and port');
      }
    }
    _key = Uint8List.fromList(
        List.generate(kDoorKeyLength, (_) => _random.nextInt(256)));
    _port = _portDraw();
    save();
  }

  int _portDraw() =>
      kWebrtcPortLow + _random.nextInt(kWebrtcPortHigh - kWebrtcPortLow + 1);

  /// This node's WebRTC door key.
  Uint8List get key => _key;

  /// This node's own UDP port for the WebRTC door.
  int get port => _port;

  /// The port did not bind (another program holds it): drawn once more and
  /// kept from now on.
  void portRedraw({int? avoid}) {
    var p = _portDraw();
    while (p == _port || p == avoid) {
      p = _portDraw();
    }
    _port = p;
    save();
  }

  /// The certificate while it is young enough, else `null`.
  ({String certificate, String key})? certificateAt(DateTime now) {
    final at = _certificateAt;
    if (_certificate == null || at == null) return null;
    return now.difference(at).inDays >= kWebrtcCertificateDays
        ? null
        : _certificate;
  }

  /// Keeps [c] as drawn at [at].
  void certificateSet(({String certificate, String key}) c, DateTime at) {
    _certificate = c;
    _certificateAt = at;
    save();
  }

  /// The WebRTC doors learned, newest first.
  List<WebrtcDoorEntry> get known => List.unmodifiable(_known);

  /// Takes [doors] as newest (same address replaces); entries with this
  /// node's own key are skipped. `true` when something changed.
  bool learn(Iterable<WebrtcDoorEntry> doors) {
    var changed = false;
    for (final d in doors.toList().reversed) {
      if (webrtcSameBytes(d.key, _key)) continue;
      final at = _known.indexWhere((k) => k.sameAddress(d));
      if (at == 0 && _known[0].same(d)) continue;
      if (at >= 0) _known.removeAt(at);
      _known.insert(0, d);
      changed = true;
    }
    if (_known.length > kWebrtcDoorsKeptAtMost) {
      _known.removeRange(kWebrtcDoorsKeptAtMost, _known.length);
    }
    if (changed) save();
    return changed;
  }

  void save() {
    final r = _records;
    if (r == null) return;
    final b = BytesBuilder()
      ..addByte(_version)
      ..add(_key)
      ..addByte(_port & 255)
      ..addByte(_port >> 8);
    final at = _certificateAt?.millisecondsSinceEpoch ?? 0;
    for (var i = 0; i < 8; i++) {
      b.addByte((at >> (8 * i)) & 255);
    }
    void text(String? s) {
      final t = s == null ? const <int>[] : ascii.encode(s);
      b
        ..addByte(t.length & 255)
        ..addByte(t.length >> 8)
        ..add(t);
    }

    text(_certificate?.certificate);
    text(_certificate?.key);
    b.addByte(_known.length);
    for (final d in _known) {
      final one = webrtcDoorsBytes([d]);
      b.add(Uint8List.sublistView(one, 1));
    }
    try {
      r.write(kRecordWebrtcDoor, b.toBytes());
    } on Object catch (e) {
      _report?.call('WebRTC door: record not written ($e)');
    }
  }

  void _decode(Uint8List bytes) {
    var i = 0;
    Uint8List read(int n) {
      if (i + n > bytes.length) {
        throw CardFormatError('WebRTC door record too short');
      }
      return Uint8List.sublistView(bytes, i, i += n);
    }

    if (read(1)[0] != _version) {
      throw CardFormatError('WebRTC door record version');
    }
    _key = Uint8List.fromList(read(kDoorKeyLength));
    final p = read(2);
    _port = p[0] | (p[1] << 8);
    final t = read(8);
    var at = 0;
    for (var j = 7; j >= 0; j--) {
      at = (at << 8) | t[j];
    }
    String text() {
      final l = read(2);
      return ascii.decode(read(l[0] | (l[1] << 8)));
    }

    final c = text(), k = text();
    _certificate = c.isEmpty || k.isEmpty ? null : (certificate: c, key: k);
    _certificateAt =
        _certificate == null ? null : DateTime.fromMillisecondsSinceEpoch(at);
    final n = read(1)[0];
    if (n > kWebrtcDoorsKeptAtMost) {
      throw CardFormatError('WebRTC door count $n');
    }
    for (var j = 0; j < n; j++) {
      // One entry at a time through the list codec (count 1 in front).
      final start = i;
      var probe = 0;
      Uint8List readOne(int m) {
        if (probe == 0) {
          probe++;
          return Uint8List.fromList(const [1]);
        }
        return read(m);
      }

      _known.addAll(webrtcDoorsRead(readOne));
      if (i == start) throw CardFormatError('WebRTC door entry empty');
    }
    if (i != bytes.length) throw CardFormatError('WebRTC door record too long');
  }
}
