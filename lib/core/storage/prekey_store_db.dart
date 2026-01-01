/// The one-time prekeys of the delivery layer in the identity's message
/// store (v4_2 §4.5.3, §4.6; U-0 plan P3).
///
/// `package:mycelium` names what it keeps through a port
/// (`mycelium/lib/prekey_store.dart`); this file serves that port with the
/// store of the identity, the same way `DeliveryHistoryStore`
/// (`lib/core/service/mycelium_history_store.dart`) serves the histories.
/// The keys lie in the encrypted store and nowhere else: no file of their
/// own beside it (the S399 `prekeys.json.enc` is not taken up, U-10).
///
/// ── THE FORM ───────────────────────────────────────────────────────────
/// The state table, area [kPrekeyArea]:
///
/// ```
/// entry_key  p:<pair identifier, hex>   ONE row per pair
/// data       {"o": ["<own batch with secrets, base64>", …],
///             "h": ["<batch held of the pair, base64>", …],
///             "x": "<opened envelopes, base64 — 48 B each:
///                   SHA-256 ‖ identifier 8 B ‖ ms 8 B>",
///             "d": "<the display mark of each acknowledgement, one
///                   character per opened envelope>"}
///            (a field stands only when it is not empty; 4.2.10 passes "d"
///            over and writes the row without it)
/// entry_key  round                     the identity's own round
/// data       {"r": <round>}
/// entry_key  after                     no batch of a peer issued up to it
/// data       {"d": <UTC day>}          is taken (`prekey_take_after.dart`)
/// ```
///
/// Opening an envelope deletes one `sk_i` and adds one mark: both are in
/// the record of the pair, so it is ONE row written (§4.5.3 "so that
/// opening an envelope touches one record"). No schema change: the state
/// table takes JSON, the bytes travel as base64.
library;

import 'dart:convert';

import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/storage/message_store.dart';
import 'package:mycelium/prekey_store.dart';

/// The area of the identity's store that holds the one-time prekeys.
const String kPrekeyArea = 'prekeys';

/// The row of the identity's own round.
const String kPrekeyRoundKey = 'round';

/// The row of the day up to which no batch of a peer is taken (§4.6, §14.3).
const String kPrekeyTakeAfterKey = 'after';

/// [PrekeyStore] over the message store of ONE identity.
class PrekeyStoreDb implements PrekeyStore {
  final MessageStore Function() _store;

  /// The identity's logger, with its profile directory.
  final CLogger log;

  /// [store] returns the identity's store — a function, because the handle
  /// can be closed and opened anew while the mailbox lives (as for
  /// `DeliveryHistoryStore`). It is asked ONCE here: no mailbox is
  /// registered for an identity whose store cannot be opened, and there is
  /// no falling back to memory.
  PrekeyStoreDb(this._store, {required this.log}) {
    _store();
  }

  static const String _pairPrefix = 'p:';

  static String _keyOf(String pair) => '$_pairPrefix$pair';

  @override
  PrekeyRecord? load(String pair) {
    final key = _keyOf(pair);
    final data = _store().entry(kPrekeyArea, key);
    if (data == null) return null;
    final record = _read(data);
    if (record == null) {
      // A row that does not read can never be read again. It goes, and
      // that is said: the pair falls back to stage 3 (§4.6), nothing else
      // is touched.
      log.warn('prekeys: the row of ${pair.length > 8 ? pair.substring(0, 8) : pair}…'
          ' does not read — removed');
      _store().removeEntry(kPrekeyArea, key);
    }
    return record;
  }

  @override
  void put(String pair, PrekeyRecord record) {
    if (record.isEmpty) {
      _store().removeEntry(kPrekeyArea, _keyOf(pair));
      return;
    }
    _store().putEntry(kPrekeyArea, _keyOf(pair), {
      if (record.own.isNotEmpty) 'o': [for (final b in record.own) base64Encode(b)],
      if (record.held.isNotEmpty)
        'h': [for (final b in record.held) base64Encode(b)],
      if (record.opened.isNotEmpty) 'x': base64Encode(record.openedBytes()),
      'd': ?record.openedSaid(),
    });
  }

  @override
  void drop(String pair) => _store().removeEntry(kPrekeyArea, _keyOf(pair));

  @override
  Set<String> pairs() => {
        for (final key in _store().areaKeys(kPrekeyArea))
          if (key.startsWith(_pairPrefix)) key.substring(_pairPrefix.length),
      };

  @override
  int round() {
    final r = _store().entry(kPrekeyArea, kPrekeyRoundKey)?['r'];
    return r is int && r >= 0 ? r : 0;
  }

  @override
  void roundKeep(int round) {
    if (round < 0) throw ArgumentError.value(round, 'round', 'must be ≥ 0');
    _store().putEntry(kPrekeyArea, kPrekeyRoundKey, {'r': round});
  }

  @override
  int takeAfter() {
    final d = _store().entry(kPrekeyArea, kPrekeyTakeAfterKey)?['d'];
    return d is int && d >= 0 ? d : 0;
  }

  @override
  void takeAfterKeep(int day) {
    if (day < 0) throw ArgumentError.value(day, 'day', 'must be ≥ 0');
    _store().putEntry(kPrekeyArea, kPrekeyTakeAfterKey, {'d': day});
  }

  /// The record behind a row, or `null` if the row is not one this file
  /// wrote.
  static PrekeyRecord? _read(Map<String, dynamic> data) {
    try {
      final o = data['o'];
      final h = data['h'];
      final x = data['x'];
      if (o != null && o is! List) return null;
      if (h != null && h is! List) return null;
      if (x != null && x is! String) return null;
      final opened = x == null
          ? const <PrekeyOpened>[]
          : PrekeyRecord.openedFrom(base64Decode(x as String),
              data['d'] is String ? data['d'] as String : null);
      if (opened == null) return null;
      return PrekeyRecord(
        own: [for (final b in (o as List?) ?? const []) base64Decode(b as String)],
        held: [for (final b in (h as List?) ?? const []) base64Decode(b as String)],
        opened: opened,
      );
    } on Object {
      return null;
    }
  }
}
