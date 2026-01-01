/// The fingerprint question of the durable-object class (v4_2 §16.7 "Before
/// a deposit the device asks"; `0x97`, `0x98`). S407 SK-1; moved out of
/// `durable_questions.dart` unchanged (S469 BL-1, its line budget).
///
/// Before the preview the device asks the holder it would deposit with
/// first; the answer is the head of the group or "unknown". A holder that
/// does not answer gives way to the next, at most [kDepositHolders] are
/// asked. Each question is a request of the transport ([DurableAsk] →
/// `Silence.ask`, §11.3a): nothing here repeats or times.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/durable_ask.dart';
import 'package:mycelium/durable_deposit.dart' show kDepositHolders;
import 'package:mycelium/durable_fetch.dart' show nodeKey;
import 'package:mycelium/durable_node.dart';
import 'package:mycelium/durable_packets.dart';
import 'package:mycelium/durable_stock.dart';
import 'package:mycelium/node_silence.dart' show NodeSilence;

class _Fingerprint {
  final int channel;
  final Uint8List fingerprint;
  final List<CardAddress> holders;
  final Completer<FingerprintAnswer> done = Completer();
  int next = 0;
  DurableAsk? ask;
  CardAddress? at;
  _Fingerprint(this.channel, this.fingerprint, this.holders);
}

class DurableFingerprints {
  final DurableNode d;
  final Random _random = Random.secure();
  final Map<String, _Fingerprint> _prints = {};

  DurableFingerprints(this.d);

  /// The nodes the running questions went to (D73B-2, `durable_node.dart`).
  Iterable<CardAddress> get askedAt => [
        for (final f in _prints.values)
          if (f.at != null) f.at!,
      ];

  Future<FingerprintAnswer> ask(int channel, Uint8List fingerprint) {
    final f = _Fingerprint(channel, fingerprint, d.holders());
    _printNext(f);
    return f.done.future;
  }

  void _printNext(_Fingerprint f) {
    if (f.next >= f.holders.length || f.next >= kDepositHolders) {
      f.done.complete(const FingerprintAnswer(null, unanswered: true));
      return;
    }
    final to = f.holders[f.next++];
    final r = Uint8List.fromList(
        List.generate(kAskRandomBytes, (_) => _random.nextInt(256)));
    final key = _hex(r);
    f.at = to;
    f.ask = DurableAsk(d.node.silence, to,
        () => d.send(fingerprintAskPacket(f.channel, r, f.fingerprint), to),
        (_, reached) {
      _prints.remove(key);
      if (reached) d.failed(to);
      _printNext(f);
    },
        // A holder that has not shown the capability may be an older 4.2
        // version (§16.0): its silence fails no address.
        evidence: d.isCapable(nodeKey(to)),
        what: 'durable fingerprint question 0x97');
    _prints[key] = f;
    f.ask!.start();
  }

  /// `0x98`.
  void receive(Uint8List p, CardAddress from) {
    final a = fingerprintAnswerRead(p);
    if (a == null) return;
    final f = _prints[_hex(a.random)];
    if (f == null || f.channel != a.channel || nodeKey(f.at!) != nodeKey(from)) {
      return;
    }
    _prints.remove(_hex(a.random));
    f.ask?.answered();
    d.capable(from);
    f.done.complete(FingerprintAnswer(a.head));
  }

  void stop() {
    for (final f in _prints.values) {
      f.ask?.cancel();
      if (!f.done.isCompleted) {
        f.done.complete(const FingerprintAnswer(null, unanswered: true));
      }
    }
    _prints.clear();
  }
}

String _hex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
