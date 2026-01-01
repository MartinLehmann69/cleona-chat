/// Which keepers one collection asks (V4.2 §16.2.5 step 4, S470 F-10 a,
/// owner S469 E-37).
///
/// A member that is itself a keeper on its newest list first takes from its
/// own keeper store the entries it lacks — read here, no packet
/// ([collectOwnStore]); then it asks the first keeper on its list that
/// answers, through its own fixed neighbour (§8.1). Where that keeper says
/// "same", the member asks the next keeper on its list that answers as
/// well, once per collection; a second "same" ends the collection
/// ([collectAskKeepers]).
///
/// A collection ends "same" ([CollectEnd.same]) only when its last answer
/// was "same": a first "same" followed by a list leaves the days open, so a
/// later collection asks for them again — the first "same" may be the old
/// state of a keeper that missed a post (RCA27-2).
library;

import 'dart:typed_data';

import 'package:mycelium/card_address.dart';
import 'package:mycelium/channel_chain.dart' show entryHash, hexOf;
import 'package:mycelium/channel_collect.dart' show CollectAsk, CollectEnd;

/// One keeper at one way: answered ([end]), the keeper did not answer
/// (neither), or the fixed neighbour did not relay ([relaySilent]).
typedef KeeperOutcome = ({CollectEnd? end, bool relaySilent});

/// The entries this node holds as a keeper under one channel value.
typedef OwnKeeperStore = List<Uint8List> Function(Uint8List value);

/// Takes from [store] every entry under the values of [ask] that it lacks
/// and wants, hands each to [onEntry], and returns the question for the
/// other keepers — its state root then covers what was taken (§16.0) —,
/// the number taken, and whether the store holds exactly what the member
/// holds (what the own keeper answered as "same").
({CollectAsk ask, int got, bool same}) collectOwnStore(CollectAsk ask,
    OwnKeeperStore store, void Function(Uint8List value, Uint8List entry) onEntry) {
  final held = {...ask.heldOrRefused};
  final there = <String>{};
  var got = 0;
  for (final v in ask.values) {
    for (final e in store(v.value)) {
      final h = hexOf(entryHash(e));
      there.add(h);
      if (held.contains(h) || !(ask.wanted?.call(h, e[0]) ?? true)) continue;
      held.add(h);
      got++;
      onEntry(v.value, e);
    }
  }
  return (
    ask: (
      generationPk: ask.generationPk,
      values: ask.values,
      heldOrRefused: held,
      wanted: ask.wanted,
    ),
    got: got,
    same: there.isNotEmpty && there.length == held.length && held.containsAll(there),
  );
}

/// Asks [keepers] — none of them this node — in order through [relays]
/// (this device's fixed neighbours, those that relayed before first) with
/// [at]; [ownGot] entries came from the own keeper store before.
Future<CollectEnd> collectAskKeepers({
  required List<CardAddress> keepers,
  required List<CardAddress> relays,
  required Future<bool> Function(CardAddress relay) registered,
  required Future<KeeperOutcome> Function(CardAddress keeper, CardAddress relay) at,
  int ownGot = 0,
  void Function(String)? report,
}) async {
  CollectEnd counted(CollectEnd e) =>
      (same: e.same, keeper: e.keeper, got: e.got + ownGot, noRelay: e.noRelay);
  CollectEnd? first; // the first keeper that answered said "same"
  var i = 0;
  for (final k in keepers) {
    while (true) {
      if (i >= relays.length) {
        if (first != null) return counted(first);
        report?.call('channel collection: none of the ${relays.length} fixed '
            'neighbour(s) relays — not collected, never asked directly; '
            'again at the next occasion (§8.1, §16.2.5 step 4)');
        return (same: false, keeper: null, got: ownGot, noRelay: true);
      }
      final o = await registered(relays[i]) // a 0x26 only where the codes stand
          ? await at(k, relays[i])
          : (end: null, relaySilent: true);
      final e = o.end;
      if (e != null) {
        if (!e.same || first != null) return counted(e);
        first = e;
        report?.call('channel collection: $k answered "same" — the next keeper '
            'that answers is asked once (§16.2.5 step 4)');
        break;
      }
      if (!o.relaySilent) break; // the keeper did not answer: the next one
      i++;
    }
  }
  return first != null
      ? counted(first)
      : (same: false, keeper: null, got: ownGot, noRelay: false);
}
