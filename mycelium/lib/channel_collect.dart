/// The collection of a member from its keepers (V4.2 §16.2.5 step 4).
///
/// At start, on a network change and when the user opens the group or
/// channel — never on a clock (§5.4) — the application takes from its own
/// keeper store first and then asks the keepers of its newest list in the
/// order of `channel_collect_order.dart` (`0x62`): the channel values of the days
/// it still lacks, its state root over the hashes of the entries it holds or
/// has refused under those values (the formula of §16.0), and per value the
/// collect public key with a signature. Roots that agree: one packet back,
/// "same" (`0x63`). Otherwise the keeper lists its hashes (`0x64`), the
/// member fetches what it lacks (`0x65`), the keeper hands each out (`0x66`)
/// and closes the pass with the number (`0x67`).
///
/// **Through the own fixed neighbour** (§8.1 "Collecting through the own
/// fixed neighbour"): the question and every fetch go unchanged as `0x26` to
/// one of this device's fixed neighbours ([relays]); every answer comes back
/// the way the question went, as `0x27`. A `0x27` without an answer means
/// "keeper did not answer": the next keeper, and the neighbour has not
/// failed. A neighbour that has never answered a `0x26` gets ONE sending —
/// it is not a request in the sense of §11.3a, its silence means only "does
/// not relay" — and the next fixed neighbour is tried. When none relays the
/// device does NOT collect and never asks a keeper directly: the end says so
/// ([CollectEnd] `noRelay`), and the next occasion of step 4 tries again —
/// never a clock. A keeper that is this node itself ([local]) is not asked:
/// its store is read here ([ownStore]), nothing leaves the node.
///
/// Silence is the transport's (§11.3a): a question to a neighbour that has
/// relayed before goes through [Silence.ask]; a fetch that brings nothing
/// within its wait is asked again as [SilentRounds] counts. Nothing here
/// repeats on its own account.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart';
import 'package:mycelium/channel_chain.dart';
import 'package:mycelium/channel_collect_order.dart';
import 'package:mycelium/channel_keeper.dart' show ChannelSend;
import 'package:mycelium/channel_relay_wire.dart';
import 'package:mycelium/channel_wire.dart' as w;
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/silence.dart';
import 'package:mycelium/split.dart' show endedAfter, kRestPeriod;

/// One question: the values of one generation. [wanted] decides per listed
/// entry (hash hex, kind byte) whether it is fetched now — an inline image
/// only as "always load images" allows (§9.4); `null` fetches everything.
typedef CollectAsk = ({
  Uint8List generationPk,
  List<({Uint8List value, Uint8List collectPk, Uint8List collectSk})> values,
  Set<String> heldOrRefused,
  bool Function(String hash, int kind)? wanted,
});

/// How a collection ended: [same] — the keeper's root agreed; [keeper] — the
/// one that answered, `null` when none did; [got] entries taken; [noRelay] —
/// none of this device's fixed neighbours relays, nothing was asked and
/// nothing collected; the next occasion of §16.2.5 step 4 tries again.
typedef CollectEnd = ({bool same, CardAddress? keeper, int got, bool noRelay});

/// How long a device waits for the answer to one `0x26`: the fixed
/// neighbour's handshake towards the keeper and its request with repeats
/// (§11.3a, each at most [kAddressFailsAfter]) and one answer wait for the
/// way between device and neighbour. Its "keeper did not answer" arrives
/// inside it.
final Duration kRelayWait = kAddressFailsAfter * 2 + kAnswerWait;

class _Pass {
  final CardAddress keeper;
  final CardAddress? relay; // `null`: asked here, the keeper is this node
  _Pass(this.keeper, this.relay);
  final Completer<Uint8List> first = Completer();
  final List<List<w.Listed>?> parts = [];
  Completer<void> partsDone = Completer();
  Completer<void>? ended;
  DateTime last = DateTime.now();
  void Function(Uint8List value, Uint8List entry)? onEntry;
  int got = 0;
  bool keeperSilent = false; // a 0x27 without an answer arrived
}

class ChannelCollector {
  final ChannelSend send;
  final Silence silence;

  /// This device's fixed neighbours, in their order (§5.2, §8.1).
  final List<CardAddress> Function() relays;
  /// `true` once [relays] entry has confirmed this device's registration (`0x25`, §8.1).
  final Future<bool> Function(CardAddress relay) registered;

  /// Whether [keeper] is this node itself.
  final bool Function(CardAddress keeper) local;

  /// This node's own keeper store, read where it is on the list.
  final OwnKeeperStore ownStore;

  final void Function(String)? report;
  final Random _random = Random.secure();
  final Map<String, _Pass> _passes = {};

  /// The fixed neighbours that have answered a `0x26` (since start).
  final Set<String> _relaying = {};

  ChannelCollector(
      {required this.send,
      required this.silence,
      required this.relays,
      required this.registered,
      required this.local,
      OwnKeeperStore? ownStore,
      this.report})
      : ownStore = ownStore ?? ((_) => const []);

  /// Whether [relay] has answered a `0x26` of this device — for probes.
  bool relayed(CardAddress relay) => _relaying.contains('$relay');

  /// `0x63`, `0x64`, `0x66`, `0x67` — matched to their pass by the request.
  /// [from]: where it came from; a fixed neighbour that is itself the keeper
  /// answers directly (§8.1), and has so relayed.
  void onAnswer(Uint8List p, [CardAddress? from]) {
    final r = w.requestOf(p);
    final pass = r == null ? null : _passes[hexOf(r)];
    if (pass == null) {
      if (r != null && p.isNotEmpty) {
        report?.call('channel collection: answer 0x${p[0].toRadixString(16)} '
            '(${p.length} B) for no running pass');
      }
      return;
    }
    final relay = pass.relay;
    if (from != null && relay != null && relay.equal(from)) {
      _relaying.add('$relay');
    }
    pass.last = DateTime.now();
    final list = w.listRead(p);
    if (list != null) {
      if (pass.parts.isEmpty) pass.parts.addAll(List.filled(list.parts, null));
      if (list.parts == pass.parts.length) {
        pass.parts[list.part] = list.items;
      }
      if (!pass.parts.contains(null) && !pass.partsDone.isCompleted) {
        pass.partsDone.complete();
      }
      if (!pass.first.isCompleted) pass.first.complete(p);
      return;
    }
    final e = w.entryRead(p);
    if (e != null) {
      pass.got++;
      pass.onEntry?.call(e.value, e.entry);
      return;
    }
    if (!pass.first.isCompleted) pass.first.complete(p);
    final end = p.isEmpty ? null : w.endRead(p);
    if (end != null) {
      report?.call('channel collection at ${pass.keeper}: end — '
          '${end.handedOut} handed out, ${pass.got} taken in this pass');
      final c = pass.ended;
      if (c != null && !c.isCompleted) c.complete();
    }
  }

  /// A `0x27` from [from]: the keeper's answer, or "keeper did not answer"
  /// for every pass to that keeper through that neighbour.
  void onRelayed(Uint8List p, CardAddress from) {
    final r = relayedAnswerRead(p);
    if (r == null) return;
    final mine = _passes.values.where((s) =>
        s.relay != null && s.relay!.equal(from) && s.keeper.equal(r.keeper));
    final id = r.inner.isEmpty ? null : w.requestOf(r.inner);
    if (id == null || !mine.any((s) => identical(s, _passes[hexOf(id)]))) {
      if (r.inner.isNotEmpty) {
        report?.call('channel collection: relayed answer '
            '0x${r.inner[0].toRadixString(16)} (${r.inner.length} B) from '
            '$from for no running pass');
      }
    }
    if (mine.isEmpty) return;
    _relaying.add('$from');
    if (r.inner.isNotEmpty) {
      if (id != null && mine.any((s) => identical(s, _passes[hexOf(id)]))) {
        onAnswer(r.inner);
      }
      return;
    }
    for (final s in mine.toList()) {
      s.keeperSilent = true;
      if (!s.first.isCompleted) s.first.complete(Uint8List(0));
      final c = s.ended;
      if (c != null && !c.isCompleted) c.complete();
    }
  }

  /// One collection (§16.2.5 step 4, `channel_collect_order.dart`): the own
  /// keeper store first where this node is on [keepers], then the other
  /// keepers in order through this device's fixed neighbours; [onEntry] gets
  /// every entry taken, as it arrives.
  Future<CollectEnd> collect(CollectAsk ask, List<CardAddress> keepers,
      void Function(Uint8List value, Uint8List entry) onEntry) async {
    // Those that relayed before first, otherwise in their order.
    final all = relays();
    final order = [
      ...all.where((r) => _relaying.contains('$r')),
      ...all.where((r) => !_relaying.contains('$r')),
    ];
    // Measurement S447 N-4 (no behaviour): the order asked, `*` relayed before.
    report?.call('channel collection: generation key '
        '${hexOf(ask.generationPk).substring(0, 8)}, ${keepers.length} keeper(s), '
        'fixed neighbours in order [${order.map((r) => _relaying.contains('$r') ? '$r*' : '$r').join(', ')}]');
    final own = keepers.where(local).firstOrNull;
    final taken = own == null ? null : collectOwnStore(ask, ownStore, onEntry);
    if (taken != null) {
      report?.call('channel collection: own keeper store — ${taken.got} '
          'entr(ies) taken, nothing sent (§16.2.5 step 4)');
    }
    final others = [for (final k in keepers) if (!local(k)) k];
    if (own != null && others.isEmpty) {
      return (same: taken!.same, keeper: own, got: taken.got, noRelay: false);
    }
    return collectAskKeepers(
        keepers: others,
        relays: order,
        registered: registered,
        at: (k, relay) => _at(k, relay, taken?.ask ?? ask, onEntry),
        ownGot: taken?.got ?? 0,
        report: report);
  }

  Future<KeeperOutcome> _at(CardAddress k, CardAddress? relay, CollectAsk ask,
      void Function(Uint8List value, Uint8List entry) onEntry) async {
    final request = Uint8List.fromList(List<int>.generate(
        w.kChannelRequestLength, (_) => _random.nextInt(256)));
    final key = hexOf(request);
    final root = stateRoot(ask.heldOrRefused.map(hexBytes));
    final packet = w.question((
      request: request,
      root: root,
      generationPk: ask.generationPk,
      items: [
        for (final v in ask.values.take(w.kValuesPerQuestion))
          (
            value: v.value,
            collectPk: v.collectPk,
            signature:
                sign(w.questionSigned(request, root, v.value, k), v.collectSk),
          )
      ],
    ));
    final pass = _Pass(k, relay)..onEntry = onEntry;
    _passes[key] = pass;
    try {
      await _ask(pass, packet);
      if (pass.keeperSilent) return (end: null, relaySilent: false);
      if (!pass.first.isCompleted) {
        if (relay != null) {
          report?.call('channel collection: fixed neighbour $relay did not '
              'relay the question to $k — the next fixed neighbour');
        }
        return (end: null, relaySilent: relay != null);
      }
      final first = await pass.first.future;
      if (first[0] != kinds.kChannelList) {
        // "same", or "nothing here".
        return (
          end: (same: first[0] == kinds.kChannelSame, keeper: k, got: 0, noRelay: false),
          relaySilent: false
        );
      }
      // The other parts of the list arrive behind the first; what is still
      // missing after a quiet period is collected at the next edge.
      await _quiet(pass, pass.partsDone.future);
      final missing = <Uint8List>[
        for (final part in pass.parts.whereType<List<w.Listed>>())
          for (final it in part)
            if (!ask.heldOrRefused.contains(hexOf(it.hash)) &&
                (ask.wanted?.call(hexOf(it.hash), it.kind) ?? true))
              it.hash,
      ];
      for (var i = 0; i < missing.length && !pass.keeperSilent;
          i += w.kHashesPerPacket) {
        final chunk = missing.sublist(
            i, min(i + w.kHashesPerPacket, missing.length));
        await _fetch(pass, request, chunk);
      }
      report?.call('channel collection at $k via ${relay ?? 'this node'}: '
          '${pass.parts.whereType<List<w.Listed>>().fold<int>(0, (n, p) => n + p.length)} '
          'listed, ${missing.length} asked, ${pass.got} taken'
          '${pass.keeperSilent ? ', keeper went silent' : ''}');
      return (
        end: (same: false, keeper: k, got: pass.got, noRelay: false),
        relaySilent: false
      );
    } finally {
      _passes.remove(key);
    }
  }

  /// [inner] to the keeper of [pass] — through its fixed neighbour as `0x26`
  /// (at [to], one of the neighbour's addresses), or here when the keeper is
  /// this node.
  Object? _out(_Pass pass, Uint8List inner, [CardAddress? to]) {
    final relay = pass.relay;
    return relay == null
        ? send(inner, to ?? pass.keeper)
        : send(collectRelayBuild(pass.keeper, inner), to ?? relay);
  }

  /// The question: here or to a neighbour that relayed before as a request
  /// of §11.3a; to a neighbour that never relayed ONE sending and its wait.
  Future<void> _ask(_Pass pass, Uint8List packet) async {
    final relay = pass.relay;
    if (relay == null || _relaying.contains('$relay')) {
      final to = relay ?? pass.keeper;
      await silence.ask(pass.first.future,
          to: InternetAddress.fromRawAddress(to.address),
          port: to.port,
          wait: relay == null ? kAnswerWait : kRelayWait,
          send: (a, p) =>
              _out(pass, packet, CardAddress(Uint8List.fromList(a.rawAddress), p)),
          others: false,
          what: relay == null ? 'channel question 0x62' : 'channel relay 0x26');
      return;
    }
    _out(pass, packet);
    try {
      await pass.first.future.timeout(kRelayWait);
    } on TimeoutException {
      // Not a request of §11.3a: its silence fails nothing (§8.1).
    }
  }

  /// One fetch of [chunk], asked again for what is still missing as
  /// [SilentRounds] counts (§11.3a); a keeper asked here that answered
  /// nothing at all has failed at that address — through a fixed neighbour
  /// the neighbour's own silence says so (`channel_relay.dart`).
  Future<void> _fetch(_Pass pass, Uint8List request, List<Uint8List> chunk) async {
    final rounds = SilentRounds();
    var open = List.of(chunk);
    final onEntry = pass.onEntry;
    final seen = <String>{};
    pass.onEntry = (v, e) {
      seen.add(hexOf(entryHash(e)));
      onEntry?.call(v, e);
    };
    try {
      while (open.isNotEmpty) {
        final before = seen.length;
        pass.ended = Completer();
        pass.last = DateTime.now();
        _out(pass, w.fetch(request, open));
        await _quiet(pass, pass.ended!.future);
        open = open.where((h) => !seen.contains(hexOf(h))).toList();
        if (seen.length > before) rounds.progress();
        // The keeper closed the pass: what it did not hand out it does not
        // hold any more. Or it did not answer the neighbour at all.
        if (open.isEmpty || pass.ended!.isCompleted || pass.keeperSilent) break;
        if (!rounds.again()) {
          if (seen.isEmpty && pass.relay == null) {
            silence.failedAddress(InternetAddress.fromRawAddress(pass.keeper.address),
                pass.keeper.port, 'channel fetch 0x65');
          }
          break;
        }
      }
    } finally {
      pass.onEntry = onEntry;
    }
  }

  /// Waits for [done], or until no answer has arrived for a quiet period —
  /// no timer runs while answers are arriving (§8.2). Through a fixed
  /// neighbour the quiet period is [kRelayWait]: the neighbour's own repeats
  /// towards the keeper lie inside it.
  Future<void> _quiet(_Pass pass, Future<void> done) {
    final c = Completer<void>();
    final quiet = pass.relay == null ? endedAfter(kRestPeriod) : kRelayWait;
    Timer? t;
    void arm() {
      final left = quiet - DateTime.now().difference(pass.last);
      t = Timer(left.isNegative ? Duration.zero : left, () {
        if (DateTime.now().difference(pass.last) >= quiet) {
          if (!c.isCompleted) c.complete();
        } else {
          arm(); // an answer arrived meanwhile: the quiet period starts over
        }
      });
    }

    arm();
    unawaited(done.then((_) {
      t?.cancel();
      if (!c.isCompleted) c.complete();
    }));
    return c.future;
  }
}
