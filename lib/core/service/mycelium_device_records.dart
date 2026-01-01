// The node's own state in the device database (S403 step 3; v4_2 §4.5.2,
// §4.5.3 form 2, D-51; owner decision G-1 = A).
//
// The delivery layer writes three records of the device — the host's
// memory, its post box, the key of its address record — through the
// interface `DeviceRecords` (`mycelium/lib/device_records.dart`), and leaves
// it to whoever starts the host where they lie. The app puts them here: the
// area `node` of the device database, one row per record, the bytes as
// base64 (the same carriage as the history of the delivery layer in the
// identity's store, `mycelium_history_store.dart`; the compression of the
// state table takes back what it can).
//
// ── WHY THE HANDLE IS ASKED FOR AT EVERY CALL ──────────────────────────
//
// `DeviceStore.at` hands out the handle this process holds and drops one
// whose file went away (`device_store.dart`, "A FILE THAT WENT AWAY UNDER AN
// OPEN HANDLE"); the daemon's watchdog may create the database anew. A
// handle kept here would write into a file no path leads to any more.
// Asking costs a map lookup and one `existsSync`.
//
// ── WHAT "CANNOT BE READ" MEANS HERE ───────────────────────────────────
//
// The database is encrypted page by page; a row that is there opens with
// the database or not at all (then `DeviceStore.at` throws, and the host
// does not start — the same as an unreadable file before). A row whose
// value is not base64 is named as unreadable ([read] → `null`, [holds] →
// `true`); what that means is each store's decision, as with files.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/storage/device_store.dart';
import 'package:cleona/core/storage/encrypted_store.dart' show EncryptedStore;
import 'package:mycelium/device_records.dart';

class MyceliumDeviceRecords implements DeviceRecords {
  /// The profile directory and the key of its device database —
  /// `hostKey(baseDir, masterSeed)`, which is
  /// `HdWallet.deriveSharedFileEncKey(masterSeed)` (§4.5.3).
  final String baseDir;
  final Uint8List _key;

  MyceliumDeviceRecords(this.baseDir, Uint8List key)
      : _key = Uint8List.fromList(key);

  DeviceStore get _store => DeviceStore.at(baseDir, _key);

  static const String _field = 'b';

  /// S451 (a MEASUREMENT, `mycelium/berichte/S451-RCA-WIN-START.md` W-1/W-3):
  /// a call of the delivery layer on these records that takes longer than
  /// [EncryptedStore.kSlowStatementMs] — the handle asked for, the
  /// statements, the decoding, for [readPrefix] the whole walk — writes ONE
  /// warning: the call and the KIND of record (`host`, `post_box`, …), never
  /// the rest of its name (a held packet's id) and never a value. Nothing
  /// else changes: the call runs as before and what it throws is thrown on.
  ///
  /// [detail] (S451 WS1-B, M-1) adds counts to that one warning — never a
  /// name or a value.
  T _timed<T>(String call, String name, T Function() run,
      {String Function()? detail}) {
    final watch = Stopwatch()..start();
    try {
      return run();
    } finally {
      final ms = watch.elapsedMilliseconds;
      if (ms > EncryptedStore.kSlowStatementMs) {
        final more = detail == null ? '' : ', ${detail()}';
        CLogger.get('DeviceStore', profileDir: baseDir).warn(
            'slow device record call: $call (record ${name.split('/').first}) '
            'took $ms ms$more');
      }
    }
  }

  /// One lookup on the primary key, never the value: the old post box block
  /// was one value of ~15 MB (S407-BOOTSTRAPSPEICHER), and the area holds
  /// one row per held packet since then — walking its keys grew with them
  /// (S451 WS1-A).
  @override
  bool holds(String name) => _timed('holds', name,
      () => _store.hasEntry(DeviceStore.areaNode, name));

  @override
  Uint8List? read(String name) => _timed('read', name, () {
        final row = _store.entry(DeviceStore.areaNode, name);
        final text = row?[_field];
        if (text is! String) return null;
        try {
          return base64Decode(text);
        } on FormatException {
          return null;
        }
      });

  /// ONE row, replaced in one statement — the old bytes or the new ones.
  @override
  void write(String name, Uint8List bytes) => _timed('write', name,
      () => _store.putEntry(
          DeviceStore.areaNode, name, {_field: base64Encode(bytes)}));

  @override
  void remove(String name) => _timed(
      'remove', name, () => _store.removeEntry(DeviceStore.areaNode, name));

  /// Row by row through a cursor ([EncryptedStore.eachAreaPrefix]); the
  /// rows are collected first and handed out after the cursor is closed, so
  /// that the caller may write while it walks them. A row is one held packet
  /// of a few KB — what is collected is the stock itself, never a copy of it
  /// as one value (S407-BOOTSTRAPSPEICHER).
  ///
  /// S451 (a MEASUREMENT, WS1-B, M-1): a slow walk says in its warning how
  /// many rows it handed out and after how many ms the first one came.
  @override
  Iterable<(String, Uint8List?)> readPrefix(String prefix) {
    final watch = Stopwatch()..start();
    final out = <(String, Uint8List?)>[];
    int? firstMs;
    return _timed('read prefix', prefix, () {
      for (final (key, row)
          in _store.eachAreaPrefix(DeviceStore.areaNode, prefix)) {
        firstMs ??= watch.elapsedMilliseconds;
        final text = row?[_field];
        Uint8List? bytes;
        if (text is String) {
          try {
            bytes = base64Decode(text);
          } on FormatException {
            bytes = null;
          }
        }
        out.add((key, bytes));
      }
      return out;
    },
        detail: () => 'first row after ${firstMs ?? watch.elapsedMilliseconds} '
            'ms, ${out.length} row(s)');
  }

  @override
  void removePrefix(String prefix) => _timed('remove prefix', prefix,
      () => _store.removeAreaPrefix(DeviceStore.areaNode, prefix));

  @override
  String where(String name) =>
      '${DeviceStore.pathIn(baseDir)} (${DeviceStore.areaNode}/$name)';
}
