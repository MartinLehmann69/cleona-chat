/// Source 4 (V4.2 §11.8, §11.9): the external address entries — when
/// read, when written, when nothing.
///
/// ── WHEN READING HAPPENS (S457 E-17, B-F2 a) ────────────────────────────────
///
/// A ROUND begins at start and at every network change; sources 1–3 are done
/// in it when the call series is over (§11.8). Then the board is asked ONCE
/// (§11.8a), then the slice directory ([sliceRound]) — and the relays are read
/// only when after all that NO neighbour answers that can point further
/// ([outsideReadWanted], S462 E-3: one whose `0x25` says "not evidenced" keeps
/// no board, `responding_with_way.dart`). Until S457: fewer than 32 answered.
///
/// ── WHEN WRITING HAPPENS (S390, B-F3 a: unchanged) ──────────────────────────
///
/// §11.9: "Publishing follows reachability, not need" — every node with an
/// address through which it can be reached publishes, whether or not it ever
/// needed the relay itself; the one question is "is there a reachable
/// address" (`outside_address.dart`, D2-7). S410 A: the seen one counts only
/// with its family evidenced open ([familyEvidenced]). The same record goes
/// to up to three stable neighbours as well ([onRecord], stage 2a).
///
/// ── THE REFRESH, AND WHY IT MOSTLY DOES NOTHING ─────────────────────
///
/// §11.9: "the check suppresses the publish while the addresses are
/// byte-identical AND less than 80 % of the record's lifetime has elapsed.
/// Only a genuine address change, or an approaching expiry, produces a single
/// write to 2–3 relays."
///
/// §5.4 lists this check as the SECOND clock in the system — explicitly not
/// on the data port, "a clock that usually decides to do nothing". It
/// therefore does not compete with delivery for socket, queue or budget,
/// and that is the reason why §5.4 permits it at all. What it costs at
/// rest: ONE event per ~19 h to 2–3 relays, a few hundred
/// bytes — under 2 KB/day, over TCP to the relay. Behind CGNAT: nothing.
///
/// The flag for it (`outside_state.dart`) is RESTART-PROOF (no entry per start).
///
/// ── DELETION ─────────────────────────────────────────────────────────────
///
/// §11.9: "a node leaving for good may additionally delete its record, because it still holds
/// the key." Orderly leaving: the user switches the source off ([Host.outsideSourceOn]) or the
/// application calls [entryDelete]. NOT on ordinary stopping — its entry stays valid.
///
/// ── WHICH RELAYS ────────────────────────────────────────────────────────
///
/// `Node.knownRelay`: configured ones first, then those from read
/// cards (§11.9 "learned from the relay lists of cards it has read"), the
/// first three.
///
/// ── SWITCHED OFF ─────────────────────────────────────────────────────────
///
/// §11.9: "A node with it switched off neither reads nor publishes." [to]
/// is set by the host from its memory; it is flipped by the user.
library;

import 'dart:async';
import 'dart:io';

import 'package:mycelium/outside_address.dart';
import 'package:mycelium/outside_check.dart';
import 'package:mycelium/outside_entry.dart';
import 'package:mycelium/outside_relay.dart';
import 'package:mycelium/outside_state.dart';
import 'package:mycelium/device_records.dart' show DeviceRecords;
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_outside.dart';
import 'package:mycelium/node_invitation.dart';
import 'package:mycelium/public_address_ask.dart';
import 'package:mycelium/node_helpers.dart' show cardChannel, interfaces;
import 'package:mycelium/node_call.dart';
import 'package:mycelium/board.dart';
import 'package:mycelium/neighbourhood.dart';
import 'package:mycelium/one_at_a_time.dart';
import 'package:mycelium/responding_with_way.dart';

/// §11.9 „relays written and read: 2–3" — the upper limit.
const int kOutsideRelayAtMost = 3;

/// §5.4 "checked hourly, written at most once per ~19 h": the check's interval.
const Duration kRefreshCheck = Duration(hours: 1);

/// S457 B-F2 a, S462 E-3: after sources 1–3, the board and the slice directory
/// the relays are read only when no neighbour answers that can point further.
bool outsideReadWanted(int respondingWithWay) => respondingWithWay == 0;

class OutsideSource {
  final Node _k;
  final OutsideState _state;
  final void Function(List<int> ip, int port, {DateTime? confirmedAt}) _neighbourRemember;
  final void Function(String)? _report;
  final Duration _checkInterval;
  final int Function() _responding, _withWay; // the second decides the read
  final PublicAsk _publicLearn; // §7.3 address question

  /// §11.8a: asked once per round after sources 1–3; `null` = not attached yet.
  Board? answer;

  /// S457 A: the door at the end of every round (`host_door.dart`) — it decides itself.
  Future<void> Function()? doorRound;

  /// §11.9: on, or switched off by the user.
  bool to;

  /// Whether a family of this node is evidenced open from outside (§8.1
  /// open check, §7.3 mapping, §11.8a unsolicited packet) — set by
  /// `HostNetwork`; unset nothing is evidenced.
  bool Function(InternetAddressType family) familyEvidenced = (_) => false;

  /// Stage 2a: a record to publish (`null`: the check found the published one
  /// current) — the host leaves it with its stable neighbours.
  Future<void> Function(Map<String, dynamic>? event)? onRecord;

  /// Stage 2b: the slice directory, after the board, before the relays.
  Future<void> Function()? sliceRound;

  Timer? _clock;
  DateTime _roundsStart;
  CardAddress? _publicBeforeRound;

  /// What the last round decided — the probes check the wire against it.
  ({int responding, int reported, int answerAsk, bool read})?
      lastRound;

  /// What the last write check decided, and why — `reason` is for humans and
  /// the probes (a gate that only counts "at most one" would be a proxy).
  ({bool written, String reason})? lastSpelling;

  /// [records] say where the stable key lies (in the app the device
  /// database); without them it is transient (probes, a node without storage).
  ///
  /// THE CLOCK RUNS FROM CONSTRUCTION, and that is intentional: an outside source that
  /// lives keeps its entry alive (§11.9). Arming it with a second
  /// call would mean that a forgotten call lets a node
  /// silently fall out of the relay — an error that nobody sees.
  /// [stop] is the counterpart; [checkInterval] `Duration.zero` leaves out
  /// the clock.
  OutsideSource(this._k,
      {required this.to,
      required DateTime roundsStart,
      required void Function(List<int> ip, int port, {DateTime? confirmedAt}) neighbourRemember,
      DeviceRecords? records,
      Duration checkInterval = kRefreshCheck,
      int Function()? responding,
      PublicAsk? publicAsk,
      void Function(String)? report})
      : _roundsStart = roundsStart,
        _state = records == null
            ? OutsideState.ephemeral()
            : OutsideState.open(records),
        _checkInterval = checkInterval,
        _responding = responding ?? (() => _k.readiness.respondingCount),
        _withWay = responding ?? (() => _k.respondingWithWayCount),
        _publicLearn = publicAsk ?? ((ip, port) => _k.publicAddressLearn(ip, port)),
        _neighbourRemember = neighbourRemember,
        _report = report {
    if (_checkInterval > Duration.zero) {
      _clock = Timer.periodic(_checkInterval, (_) => unawaited(write()));
    }
    // §15.2: an issued card names the key only while the record stands.
    _k.publisherKeyFrom(() =>
        to && _state.publishedAt(nowSeconds()) ? _state.publicKey : null);
  }

  /// The public key under which this node publishes —
  /// the same across restarts.
  String get publicHex => _state.publicHex;

  /// What this node last published, and with what. Readable because
  /// the refresh gate could otherwise only be measured via 19 hours of waiting
  /// — a probe that nobody runs is none.
  OutsideState get state => _state;

  /// Stops the clock. NO deletion — the entry stays valid (§11.9:
  /// deletion happens on leaving, not on stopping).
  void stop() {
    _clock?.cancel();
    _clock = null;
  }

  /// Flips the user's switch (§11.9 "The source can be switched off
  /// by the user"). Switching off is orderly leaving: the own
  /// entry is withdrawn. [to] takes effect IMMEDIATELY, the deletion runs
  /// afterwards — otherwise a caller reading directly after flipping would still read the
  /// old value.
  Future<void> move(bool fresh) {
    to = fresh;
    return fresh ? afterSources(Future.value()) : entryDelete();
  }

  /// A round begins (network change) — BEFORE call and query. The public address
  /// confirmed up to then no longer counts as current from here on.
  void roundStarts() {
    _roundsStart = DateTime.now();
    _publicBeforeRound = _k.publicAddress;
    answer?.networkChanged();
  }

  /// The edge "sources 1–3 done" — [settled] ends with the call series, never
  /// a holder's answer (§11.8). No throw. Its part up to the own public
  /// address is `NodeOutside.publicAddressPass` (S459 L3-ENR-1).
  Future<void> afterSources(Future<void> settled) async {
    final go = await (_k.publicAddressPass = _toAddress(settled));
    if (go == null) return; // aborted, reported
    if (go) await write();
    await doorRound?.call(); // S457 A: after sources 1–4 and the board
  }

  /// Board, own public address, slice directory, relays when read. `true`:
  /// write the own entry; `false`: source 4 off; `null`: aborted. No throw.
  Future<bool?> _toAddress(Future<void> settled) async {
    try {
      await settled;
      // §11.8a: after 1–3, before the entries — and independent of the switch
      // of source 4, which only concerns the relays.
      final ask = await answer?.toTheEdge() ?? 0;
      // §7.3 (S459 L2-19): the own public address from answering neighbours —
      // not tied to reading the relays (D-170) nor to the switch of source 4.
      await _publicAsk(answeringOutside(_k.neighbourhood.all));
      if (!to) return false; // the door does not hang on source 4
      if (_responding() < Neighbourhood.atMost) await sliceRound?.call();
      final responding = _responding();
      final reported = _k.neighbourhood.all
          .where((n) =>
              !n.last.isBefore(_roundsStart) &&
              _k.readiness.knows(n.address, n.port))
          .length;
      final way = _withWay(); // S462 E-3: "not evidenced" does not count
      final read = outsideReadWanted(way);
      lastRound = (responding: responding, reported: reported,
          answerAsk: ask, read: read);
      if (read) {
        await _read();
      } else {
        _report?.call('Source 4 not read: $responding responding, $way '
            'can point further — read only when none can (S462 E-3)');
      }
      return true;
    } on Object catch (e) {
      _report?.call('Source 4: round aborted: $e');
      return null;
    }
  }

  /// Writes the own entry if there is a reachable address and §11.9 does not
  /// suppress it; one at a time (S459 OC-1, `one_at_a_time.dart`). No throw.
  /// Never from a clock on the data port: round end ([afterSources]), edges
  /// "address learned", "mapping granted", "family evidenced", clock §5.4.
  Future<void> write() => _oneWrite.run();
  late final OneAtATime _oneWrite = OneAtATime(_writeOnce);
  Future<void> _writeOnce() async {
    if (!to) return;
    try {
      final addresses = _addresses();
      if (addresses.isEmpty) {
        _say(false, 'no reachable address — no own entry');
        return;
      }
      final now = nowSeconds();
      final inhibit = _state.refreshInhibit(addresses, now);
      if (inhibit != null) {
        await onRecord?.call(null); // 2a: a new stable neighbour may lack it
        _say(false, inhibit);
        return;
      }
      final event = entryEvent(
          AddressRecord(
              channel: cardChannel,
              node: _k.nodeIdentifier,
              addresses: addresses,
              expiry: now + kEntryLifetime),
          secret: _state.secret,
          now: now);
      await onRecord?.call(event); // 2a: with or without a relay
      final relay = _relay;
      if (relay.isEmpty) {
        _say(false, 'no relay known');
        return;
      }
      final ok = await Future.wait([
        for (final r in relay) entryDeposit(r, event, report: _report)
      ]);
      final number = ok.where((x) => x).length;
      if (number > 0) _state.remember(addresses, now);
      _say(number > 0,
          '${addresses.join(', ')} at $number of ${relay.length} relays');
    } on Object catch (e) {
      _say(false, 'writing aborted: $e');
    }
  }

  /// §11.9, NIP-09: deletes the own entry at all known relays —
  /// for orderly leaving. The key stays; whoever
  /// comes back continues publishing under the same name. Does not throw.
  Future<void> entryDelete() async {
    try {
      if (_state.lastCreated == null) return;
      final relay = _relay;
      if (relay.isNotEmpty) {
        final event =
            deleteEvent(_state.secret, channel: cardChannel);
        final ok = await Future.wait([
          for (final r in relay) entryDeposit(r, event, report: _report)
        ]);
        _report?.call('Source 4: own entry withdrawn at '
            '${ok.where((x) => x).length} of ${relay.length} relay(s)');
      }
      _state.forget();
    } on Object catch (e) {
      _report?.call('Source 4: deletion aborted: $e');
    }
  }

  /// The addresses under which this node is reachable from outside — up to
  /// three, confirmed public ones first (§11.9, D2-8), own address family only (V1).
  /// The SEEN address only with its family evidenced open (S410 A): behind a
  /// translator it answers only whom it asked; interface addresses stay.
  List<CardAddress> _addresses() {
    final o = _k.publicAddress;
    final seen = identical(o, _publicBeforeRound) ? null : o;
    final open = seen != null &&
        familyEvidenced(InternetAddress.fromRawAddress(seen.address).type);
    return outsideAddresses(
            confirmed: open ? seen : null,
            port: _k.port,
            interfaces: interfaces)
        .where((a) => _k.speaks(InternetAddress.fromRawAddress(a.address)))
        .toList();
  }

  void _say(bool written, String reason) {
    lastSpelling = (written: written, reason: reason);
    _report?.call('Source 4 ${written ? 'written' : 'not '
        'written'}: $reason');
  }

  List<String> get _relay =>
      _k.knownRelay.take(kOutsideRelayAtMost).toList();

  Future<void> _read() async {
    final relay = _relay;
    if (relay.isEmpty) {
      _report?.call('Source 4: no relay known (neither configured nor '
          'from a card)');
      return;
    }
    final filter =
        entryFilter(cardChannel, limit: Neighbourhood.atMost);
    final answers = await Future.wait([
      for (final r in relay) entriesFetch(r, filter, report: _report)
    ]);
    final finds = <String, (CardAddress, DateTime)>{}; // S406: newest creation
    var own = 0;
    final foreign = <Map<String, dynamic>>[];
    for (final ev in answers.expand((x) => x)) {
      // D2-6: the OWN entry still lies in the relay at the next start.
      // Behind NAT the published address stands on no own
      // interface, so `neighbourAdd` does not recognise it — the node
      // would enter itself as a neighbour. With the STABLE key
      // the comparison is a string comparison, and it holds even across
      // a restart (the node identifier does not, it is drawn anew
      // per start).
      if (ev['pubkey'] == _state.publicHex) {
        own++;
        continue;
      }
      foreign.add(ev);
    }
    // S409: the signature checks off the event loop, identical records once
    // (`outside_check.dart`) — they held the node for seconds.
    final checked = await eventsCheck(foreign, cardChannel);
    for (var i = 0; i < foreign.length; i++) {
      final ev = foreign[i];
      final e = checked[i];
      if (e == null) continue;
      final c = DateTime.fromMillisecondsSinceEpoch((ev['created_at'] as int) * 1000);
      for (final a in e.addresses) {
        if (!(finds['$a']?.$2.isAfter(c) ?? false)) finds['$a'] = (a, c);
      }
    }
    // S394 V1: no candidate of a family without socket — it takes a place.
    final taken = finds.values
        .where((a) => _k.speaks(InternetAddress.fromRawAddress(a.$1.address)))
        .take(Neighbourhood.atMost)
        .toList();
    _report?.call('Source 4: ${relay.length} relay(s) read, '
        '${taken.length} address(es)'
        '${own > 0 ? ', $own own skipped' : ''}');
    for (final (a, c) in taken) {
      _neighbourRemember(a.address, a.port, confirmedAt: c); // S406, §11.8
    }
    // A node that read the relays had no answering neighbour to ask (§7.3).
    await _publicAsk([
      for (final (a, _) in taken) (InternetAddress.fromRawAddress(a.address), a.port)
    ]);
  }

  Future<int> _publicAsk(List<(InternetAddress, int)> targets) =>
      publicAddressAsk(_k, targets, before: _publicBeforeRound, ask: _publicLearn);
}
