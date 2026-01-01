// U-0 P9b (V4.2 §14.3 "Decided: a shared stock", "Capability"; §14.7 Type
// 15 PREKEY_STOCK; §4.6 "Within 4.2"; D-155 with its side note of
// 02.12.2026) — the app on the shared stock of one-time prekeys.
//
// mycelium keeps the stock and decides what a Type 15 carries
// (`mycelium/lib/prekey_shared_stock.dart`); this file
//
//  * keeps its entries in the identity's store, area [_kPrekeyLineArea]
//    ([_PrekeyLinePort]) — what is to be placed survives a restart;
//  * tells it the device set at the attach and at every change
//    ([_prekeyLineSettle], asked from `_pairRenewalSettle`);
//  * places what is due over the own line, like Type 19
//    (`cleona_service_kem_line.dart`): at once after an own batch is issued
//    or a capsule taken in, at the next start what was not placed, at every
//    collection edge what was collected meanwhile (consumed keys, batches of
//    peers), the notice after a change of the set, and the notice "back"
//    after more than 7 days without a collection (`catchUpLastCollection`);
//  * takes a Type 15 in ([_handlePrekeyStock]) — and answers "back" with
//    the own batches;
//  * after a collection round that parked a cell, or a parking of a cell
//    that arrived directly or under a code (§4.6 item 2), collects the own
//    values once more — at most once until the next edge (§14.3 "Own
//    batches").
//
// With ONE device nothing here sends anything: no Type 15, no deposit, no
// extra collection (working rule 5). No clock: every step hangs on an event
// that happens anyway — an issue, an opening, a collection edge, a start.

part of 'cleona_service.dart';

/// The store area of the shared stock's entries (`prekey_shared_stock.dart`).
const String _kPrekeyLineArea = 'prekey_line';

/// The entries of the shared stock in the identity's store.
class _PrekeyLinePort implements mycelium.PrekeySharedPort {
  final MessageStore Function() _store;
  _PrekeyLinePort(this._store);

  @override
  Map<String, String> entries() => {
        for (final e in _store().loadArea(_kPrekeyLineArea).entries)
          if (e.value['v'] case final String v) e.key: v
      };

  @override
  void put(String key, String value) =>
      _store().putEntry(_kPrekeyLineArea, key, {'v': value});

  @override
  void remove(String key) => _store().removeEntry(_kPrekeyLineArea, key);
}

/// Per service: the node whose edges are hooked, and the placing under way.
class _PrekeyLineRun {
  Object? node;
  bool sending = false;
  bool edge = false, notice = false, back = false, again = false;
  bool collectLeft = false;

  /// True while the one own collection after a parking hands its round to
  /// the collection edges — that round is no edge (§14.3, S451 G-1).
  bool ownCollect = false;
}

final Expando<_PrekeyLineRun> _prekeyLineRuns = Expando('prekey line');

extension CleonaServicePrekeyLine on CleonaService {
  _PrekeyLineRun get _prekeyRun => _prekeyLineRuns[this] ??= _PrekeyLineRun();

  /// The DeviceIDs (hex) of the own set that take part in the own line.
  List<String> _prekeyLineSet() => [
        for (final d in _devices.values)
          if (_ownLineDeviceId(d.deviceId) != null) d.deviceId,
      ];

  /// Whether own device [deviceId] has sent a Type 15 (§4.6 "Within 4.2").
  bool _prekeyLineSentBy(String deviceId) {
    final s = _prekeyShared;
    if (s != null) return s.sentBy(deviceId);
    try {
      return store.entry(_kPrekeyLineArea, 'heard:${deviceId.toLowerCase()}') != null;
    } catch (_) {
      return false;
    }
  }

  /// Whether every other own device named the display mark of §9.2 in its
  /// last Type 15 (§14.3 "Capability").
  bool get _prekeyLineEveryReadsMark {
    final s = _prekeyShared;
    int reads(String deviceId) {
      if (s != null) return s.readsOf(deviceId);
      try {
        final e = store.entry(_kPrekeyLineArea, 'reads:${deviceId.toLowerCase()}');
        return int.tryParse('${e?['v']}') ?? 0;
      } catch (_) {
        return 0;
      }
    }

    return _devices.values
        .where((d) => !d.isThisDevice)
        .every((d) => reads(d.deviceId) & mycelium.kStockReadsDisplayMark != 0);
  }

  mycelium.PrekeyShared? get _prekeyShared {
    final p = myceliumMailbox;
    return p == null ? null : mycelium.PrekeyShared.of(p.prekeys);
  }

  /// At the attach and at every change of the device set: wires the shared
  /// stock to the mailbox (once per mailbox — then also what a start owes),
  /// tells it the set, and places the notice where the set changed.
  void _prekeyLineSettle() {
    final p = myceliumMailbox;
    if (p == null || !_devices.containsKey(_localDeviceId)) return;
    var s = mycelium.PrekeyShared.of(p.prekeys);
    final start = s == null;
    s ??= mycelium.PrekeyShared.wire(p.prekeys, _PrekeyLinePort(() => store))
      ..onDue = () => unawaited(Future.microtask(_prekeyStockFlush));
    final changed = s.setDevices(_localDeviceId, _prekeyLineSet());
    if (start) {
      _prekeyLineEdgeHook(p);
      _prekeyLineParkedHook(p);
    }
    if (changed) {
      _log.info('§14.3: the device set changed (${_prekeyLineSet().length} '
          'device(s)) — batches of peers discarded, stage 3 until every '
          'other device has named the new set');
      _skPrekeysOwn(p);
    }
    if (!s.active) return;
    final back = start && _collectedNothingLong();
    if (back) {
      _log.info('§14.3 "Return": nothing collected since '
          '$catchUpLastCollection — the own devices are asked for the own '
          'batches');
    }
    if (start || changed) {
      unawaited(_prekeyStockFlush(notice: changed, back: back));
    }
  }

  /// Hooks the collection edges of [p]'s node — once per node.
  void _prekeyLineEdgeHook(mycelium.Mailbox p) {
    final run = _prekeyRun, node = p.node;
    if (identical(run.node, node)) return;
    run.node = node;
    node.addCollectEdge((_, round) {
      final m = myceliumMailbox;
      if (!identical(m?.node, node) || _prekeyShared?.active != true) return;
      // §14.3 "at most once until its next edge" (S451 G-1): the one own
      // collection after a parking runs through the same round and calls
      // these hooks; it is no edge and must not open the gate it went
      // through, nor place again.
      if (run.ownCollect) return;
      run.collectLeft = true;
      unawaited(_prekeyStockFlush(edge: true));
      // §14.3 "Own batches" (S453 OLA-1): another own device issues a batch
      // as soon as IT has heard every Type 15 — this device's own view
      // ("every other device has sent one") does not decide whether a cell
      // can wait for a batch of another own device.
      if (round != null) {
        unawaited(_prekeyLineAfterRound(m!, round));
      }
    });
  }

  /// §14.3 "Own batches": a collection round that parked a cell is followed
  /// by ONE more collection of this identity's values (the own line among
  /// them) — at most once until the next edge.
  Future<void> _prekeyLineAfterRound(mycelium.Mailbox m, Future<int> round) async {
    final before = mycelium.MailboxParked(m).parkedHeld;
    try {
      await round;
    } catch (_) {
      return;
    }
    final run = _prekeyRun;
    if (!identical(myceliumMailbox, m) ||
        !run.collectLeft ||
        mycelium.MailboxParked(m).parkedHeld <= before) {
      return;
    }
    _prekeyLineCollectOnce(m, 'a cell was parked');
  }

  /// §4.6 item 2, §14.3 (S451 OL-1 B1): a cell that arrived directly or
  /// under a code and that no held batch opens is parked as a collected one
  /// is (`mycelium/lib/parked.dart`) — and is followed by the same ONE
  /// collection of the own values, at most once until the next edge.
  void _prekeyLineParkedHook(mycelium.Mailbox p) {
    mycelium.MailboxParked(p).parkedArrived = () {
      // More than one own device, and the one collection is still left
      // until the next edge — not "every own device has sent a Type 15"
      // (S453 OLA-1, as in the edge hook above).
      if (!identical(myceliumMailbox, p) ||
          _prekeyShared?.active != true ||
          !_prekeyRun.collectLeft) {
        return;
      }
      _prekeyLineCollectOnce(p, 'a cell that arrived directly was parked');
    };
  }

  /// The one collection of [m]'s values after a parking (§14.3 "collects
  /// its own-line values at once — at most once until its next edge").
  void _prekeyLineCollectOnce(mycelium.Mailbox m, String why) {
    final run = _prekeyRun;
    run.collectLeft = false;
    _log.info('§14.3: $why — the own values are collected once more before '
        'the next edge');
    // `collectFrom` calls the collection edges synchronously before it
    // returns its round (`node_post_box.dart` `_round`).
    run.ownCollect = true;
    try {
      unawaited(m.node.collectFrom(m.node.collectNeighbours, only: m.identity));
    } finally {
      run.ownCollect = false;
    }
  }

  /// Places what the shared stock has due — one placing at a time; what
  /// comes while one runs follows it. Does not throw.
  Future<void> _prekeyStockFlush(
      {bool edge = false, bool notice = false, bool back = false}) async {
    final run = _prekeyRun;
    run
      ..edge |= edge
      ..notice |= notice
      ..back |= back
      ..again = true;
    if (run.sending) return;
    run.sending = true;
    try {
      while (run.again) {
        run.again = false;
        final s = _prekeyShared;
        if (s == null || !s.active) break;
        final pieces = s.due(edge: run.edge, notice: run.notice, back: run.back);
        run
          ..edge = false
          ..notice = false
          ..back = false;
        await _prekeyStockSend(s, pieces);
      }
    } catch (e) {
      _log.warn('§14.3: Type 15 not placed: $e');
    } finally {
      run.sending = false;
    }
  }

  /// Places [pieces] to each other own device, or to [to] alone (the answer
  /// to "back"). Returns how many were placed.
  Future<int> _prekeyStockSend(
      mycelium.PrekeyShared s, List<mycelium.PrekeyStockPiece> pieces,
      {String? to}) async {
    var placed = 0;
    for (final piece in pieces) {
      final payload = piece.doc.encode();
      final syncId = SodiumFFI().randomBytes(16);
      _processedSyncIds[bytesToHex(syncId)] = DateTime.now().millisecondsSinceEpoch;
      final envelope = buildTwinSyncEnvelope(
        syncId: syncId,
        deviceId: hexToBytes(_localDeviceId),
        timestampMs: DateTime.now().millisecondsSinceEpoch,
        syncType: proto.TwinSyncType.PREKEY_STOCK,
        payload: payload,
        where: _ownWhereWires(), // §14.7, D-46
      );
      // S451 OL-1 measurement (§14.3 "before the batch leaves"): log only;
      // matched against "prekeys: batch … leaves" of the same label.
      final labels = s.ownLabels(piece);
      if (labels.isNotEmpty) {
        _log.info('§14.3: Type 15 deposit started (own batch $labels; device '
            '${_localDeviceId.substring(0, 8)}${to == null ? '' : ', for ${to.substring(0, 8)}'})');
      }
      final ok = await _myceliumOwnSend(
          messageType: proto.MessageType.MT_TWIN_SYNC,
          payload: envelope,
          targetDeviceId: to == null ? null : hexToBytes(to));
      if (ok) {
        placed++;
        s.done(piece);
      }
      final d = piece.doc;
      _log.info('§14.3: Type 15 ${ok ? 'placed' : 'NOT placed'}'
          '${to == null ? '' : ' for ${to.substring(0, 8)}'} — '
          '${d.isNotice ? 'the notice' : '${d.own.values.fold(0, (a, l) => a + l.length)} own '
              'batch(es), ${d.capsules.length} capsule(s), ${d.consumed.length} '
              'consumed, ${d.peers.values.fold(0, (a, l) => a + l.length)} of peers'}'
          '${d.back ? ', back' : ''} (${payload.length} B)');
    }
    return placed;
  }

  /// A Type 15 from own device [deviceIdHex] (§14.7). Does not throw.
  void _handlePrekeyStock(List<int> payload, String deviceIdHex) {
    final p = myceliumMailbox;
    if (p == null) return;
    if (deviceIdHex == _localDeviceId || !_devices.containsKey(deviceIdHex)) {
      _log.warn('Twin PREKEY_STOCK from ${deviceIdHex.substring(0, 8)}: not '
          'another device of the set — dropped');
      return;
    }
    final mycelium.PrekeyStockDoc doc;
    try {
      doc = mycelium.PrekeyStockDoc.decode(payload);
    } on FormatException catch (e) {
      _log.warn('Twin PREKEY_STOCK: $e — dropped');
      return;
    }
    _prekeyLineSettle(); // wired, and the set as it stands here
    // §14.9.3, §14.7 Type 9 (S449 N-18): a device that comes back after more
    // than 7 days names its set; a device it lacks gets announced to it.
    if (doc.back) _enrolAnswerSetLack(doc.set, deviceIdHex);
    final before = _skOwnCaps & kCapAckDisplay;
    final r = mycelium.MailboxParked(p).prekeyStockTake(deviceIdHex, doc);
    final s = _prekeyShared;
    if (r == null || s == null) return;
    // The peers learn it before the next delivery to them (§16.2.5,
    // `_capabilityNoticeFirst`): nothing goes out here.
    if (_skOwnCaps & kCapAckDisplay != before) {
      _log.info('§14.3 "Capability": the identity '
          '${before == 0 ? 'shows' : 'no longer shows'} that it reads the '
          'display mark (§9.2) — device ${deviceIdHex.substring(0, 8)} '
          '${before == 0 ? 'names' : 'does not name'} it');
    }
    if (r.opened > 0) {
      _log.info('§14.3: ${r.opened} parked cell(s) opened after the Type 15');
    }
    if (r.taken.first) {
      _log.info('§14.3: device ${deviceIdHex.substring(0, 8)} reads the shared '
          'stock — ${s.everySent ? 'every' : 'not yet every'} own device has '
          'sent a Type 15');
      _skPrekeysOwn(p); // bit 32 may be shown now (§14.3 "Capability")
      _pairRenewalSettle(); // §4.3 "Within 4.2": a waiting renewal may go now
    }
    if (r.taken.back) {
      unawaited(_prekeyStockSend(s, s.answer(), to: deviceIdHex)
          .catchError((Object e) {
        _log.warn('§14.3: the answer to "back" was not placed: $e');
        return 0;
      }));
    }
  }
}
