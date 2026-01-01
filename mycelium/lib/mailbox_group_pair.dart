/// The group pairs of a mailbox (V4.2 §4.3 "`s_AB` for co-members who are
/// not contacts", §8.2, §15.7, §16.2.2, D-36; owner decision B-3, G2).
///
/// Two members of a group who are not contacts of each other still exchange
/// pairwise legs (§16.2). Their `s_AB` is drawn by the inviter and travels
/// sealed in the invitation leg to each of the two; the formula of `K_AB` is
/// unchanged (§4.3). From it follow the pair's codes (step 3, §8.1) and, with
/// the first day-key notice the pair sends at the edge "new group pair",
/// its post box (step 4, §8.2).
///
/// ── A GROUP PAIR IS NOT A CONTACT ───────────────────────────────────────
///
/// It lives in its own store (`memory_group_pair.dart`, E5 = b): [Mailbox.contacts], the contact
/// seats (a group pair never takes a fixed seat, §5.2), the search call and the route sources
/// never see it. Its legs go by code and post box only; what it may carry into the application
/// is the application's gate (§15.7); mycelium only knows WHO it is.
///
/// ── WHEN IT ARISES AND ENDS ─────────────────────────────────────────────
///
/// A seed that arrives before the pair can be formed WAITS ([groupPairSeed]) — before the own
/// join or the co-member's self-signed address (§16.2.2). The application forms the pair
/// ([groupPairRemember]) and ends it per group ([groupPairLeave]); with the last group the pair,
/// its codes and its day keys are gone.
library;

import 'dart:typed_data';

import 'package:mycelium/card_address.dart';
import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/group_member.dart';
import 'package:mycelium/history.dart' show HistoryEntry;
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_envelope_tag.dart';
import 'package:mycelium/mailbox_inbound.dart' show MailboxInbound;
import 'package:mycelium/mailbox_outbound.dart' show MailboxOutbound;
import 'package:mycelium/mailbox_pair.dart';
import 'package:mycelium/mailbox_pair_renewal.dart' show MailboxPairRenewal;
import 'package:mycelium/mailbox_start.dart' show MailboxDetails;
import 'package:mycelium/memory.dart' show MemoryError, kDayKeyAtMost;
import 'package:mycelium/memory_enforcer.dart' show legacyDataClear;
import 'package:mycelium/memory_group_pair.dart';
import 'package:mycelium/message.dart' show Inbound, Outbound;
import 'package:mycelium/neighbour_list.dart';
import 'package:mycelium/node_bundle_plea_signed.dart' show IdentityGroupPairHeld;
import 'package:mycelium/pair.dart';

export 'package:mycelium/memory_group_pair.dart' show GroupPair;

extension MailboxGroupPair on Mailbox {
  GroupPairStore? get _store => _stores[this];

  /// Opens the store of this identity — when the mailbox is created. A store
  /// of a foreign version is removed by the enforcer (no conversion); one
  /// that cannot be read is reported and replaced by an empty one: the pairs
  /// arise again with the next membership update that carries their seeds.
  void groupPairOpen(MailboxDetails a) {
    legacyDataClear(
        directory: a.directory,
        fileName: kFileGroupPairs,
        runningVersion: kVersionGroupPairs,
        key: a.key,
        report: report);
    try {
      _stores[this] = GroupPairStore.open(a.directory, a.key);
    } on MemoryError catch (e) {
      report?.call('group-pair store not readable — starts empty: $e');
      a.directory.createSync(recursive: true);
      _stores[this] = GroupPairStore.empty(a.directory, a.key);
    }
    identity.messages.onReceiptToMailbox = receiptArrived; // §6.3, then day keys
    envelopeTagWire(); // §4.4.3: the pairs' tag for the envelope (S407)
    identity.groupPairHeld = (id) => groupPairOrNull(_hex(id))?.address; // §15.1, N-FD-1
  }

  /// All group pairs of THIS identity.
  List<GroupPair> get groupPairs => [...?_store?.pairs.values];

  /// The group pair with [identifier] (hex), or `null`.
  GroupPair? groupPairOrNull(String identifier) => _store?.pairs[identifier];

  /// Contacts with `s_AB` and group pairs — everyone this identity forms a
  /// `K_AB` with (§4.3) — for what ARRIVES: the inbound codes, the `0x23`
  /// and the nudge. A group pair comes once per seed it may arrive under
  /// ([_groupPairInboundSeeds]); what is SENT uses [GroupPair.pairRandom]
  /// alone (`mailbox_pair.dart`, `pairFrom`).
  List<({Address address, Uint8List s})> get pairPartners => [
        for (final k in contacts)
          if (k.pairRandom case final s?)
            if (k.address.foundingEd25519Pk != null) (address: k.address, s: s),
        for (final p in groupPairs)
          if (p.address.foundingEd25519Pk != null)
            for (final s in _groupPairInboundSeeds(p).values)
              (address: p.address, s: s),
      ];

  /// The seeds [p] may arrive under, by hex: the seed of every group that
  /// carries it and every seed waiting for its co-member. The two sides of
  /// a pair learn of a new shared group one after the other — the joining
  /// side at its own join, the other with the joiner's entry (§16.2.2) —
  /// and in between each may send under another seed (a 4.2.8 side under
  /// the smallest group IT carries; D-131: a side after its start). The
  /// receiver holds both seeds, so nothing sent in between is refused with
  /// a `0x21` and left to the next collection (S407 B-12).
  Map<String, Uint8List> _groupPairInboundSeeds(GroupPair p) {
    final id = identifierFrom(p.address);
    return {
      for (final s in p.groupSeeds.values) _hex(s): s,
      for (final e in [...?_store?.seeds.entries])
        if (e.key.endsWith(':$id')) _hex(e.value): e.value,
    };
  }

  /// The `K_AB` of every seed the group pair [id] (hex) may arrive under —
  /// the tag of a tagged envelope from it is checked against these (§4.4.3,
  /// `mailbox_envelope_tag.dart`); empty for no group pair. With its renewal parts (D-161).
  List<Uint8List> groupPairInboundKeys(String id) => switch (_store?.pairs[id]) {
        final p? when p.address.foundingEd25519Pk != null => [
            for (final s in _groupPairInboundSeeds(p).values) pairKey(p.address, s),
          ],
        _ => const [],
      };

  /// Writes the store — after a renewal state changed (`mailbox_pair_renewal.dart`).
  void groupPairsSave() => _store?.save();

  /// A tagged envelope from the group pair [id] (hex) held under [kAB]
  /// (`mailbox_envelope_tag.dart`; a signed one by its code, `mailbox_group_pair_heard.dart`): the group whose seed formed it is one the
  /// co-member carries — the pair may send under it now (§4.3, S431 D-131,
  /// [GroupPair.pairRandom]). Only groups not heard yet are tried. No edge:
  /// the inbound codes hang on every seed it may arrive under, not on the
  /// one it sends under, and the sending code is formed per leg.
  void groupPairHeard(String id, Uint8List kAB) {
    final p = _store?.pairs[id];
    if (p == null || p.address.foundingEd25519Pk == null) return;
    final before = _hex(p.pairRandom);
    for (final e in p.groupSeeds.entries) {
      if (p.heard.contains(e.key)) continue;
      // Both values are own secrets — no foreign input is compared here.
      if (_hex(pairKey(p.address, e.value)) != _hex(kAB)) continue;
      p.heard.add(e.key);
      if (_hex(p.pairRandom) != before) {
        report?.call('group pair ${id.substring(0, 8)} sends under group '
            '${e.key.substring(0, 8)} now — heard under it (§4.3)');
      }
      return;
    }
  }

  /// The seeds [id] arrives under, sorted — compared before and after a
  /// change to know whether the codes changed.
  String _groupPairInboundKey(String id) => switch (_store?.pairs[id]) {
        final p? => (_groupPairInboundSeeds(p).keys.toList()..sort()).join(),
        null => '',
      };

  /// An `s_AB` for [identifier] in [group] waits or the pair carries [group] (S457 LC-9).
  bool groupPairSeedHeld(Uint8List group, Uint8List identifier) =>
      (_store?.seeds.containsKey(GroupPairStore.seedKey(_hex(group), _hex(identifier))) ?? false) ||
      (_store?.pairs[_hex(identifier)]?.groupSeeds.containsKey(_hex(group)) ?? false);

  /// An `s_AB` for the co-member [identifier] in [group] arrived in an
  /// invitation leg (§16.2.2). It waits until [groupPairRemember] forms the
  /// pair or adds [group] to it. A contact keeps its own `s_AB` and ignores
  /// it; a group that already carries the pair keeps its seed.
  void groupPairSeed(Uint8List group, Uint8List identifier, Uint8List s) {
    final store = _store;
    final id = _hex(identifier);
    final g = _hex(group);
    if (store == null || s.length != kPairRandomLength) return;
    if (contactOrNull(id) != null) return;
    if (store.pairs[id]?.groupSeeds.containsKey(g) ?? false) return;
    final before = _groupPairInboundKey(id);
    store.seeds[GroupPairStore.seedKey(g, id)] = s;
    store.save();
    // EDGE (§8.1): a seed for a pair that exists is a code it may arrive
    // under from now on ([_groupPairInboundSeeds]).
    if (_groupPairInboundKey(id) != before) node.codeRoute.codesChanged();
  }

  /// Forms the group pair with [a] for [group], or adds [group] to an
  /// existing one — called by the application after the own explicit join,
  /// with the co-member's address it checked (`group_member.dart`). Needs the
  /// waiting seed for exactly this group and co-member (unless [group]
  /// already carries the pair). `false`: no pair for [group] — a contact, no
  /// seed, or the own identity.
  ///
  /// EDGE (§8.1, §8.2): a new pair brings a code, and it gets the own day
  /// keys at once ("new contact or group pair"); a new group can change the
  /// pair's `s_AB` ([GroupPair.pairRandom]), and with it the code.
  bool groupPairRemember(Address a, Uint8List group,
      {List<CardAddress> neighbours = const []}) {
    final store = _store;
    final id = identifierFrom(a);
    final g = _hex(group);
    if (store == null || id == ownIdentifier || contactOrNull(id) != null) {
      return false;
    }
    final known = store.pairs[id];
    final s = store.seeds.remove(GroupPairStore.seedKey(g, id));
    if (known != null) {
      final before = '${_hex(known.pairRandom)}${_groupPairInboundKey(id)}';
      if (s != null) known.groupSeeds.putIfAbsent(g, () => s);
      if (!known.groupSeeds.containsKey(g)) return false;
      _adopt(known, a);
      if (s != null || known.neighbours.isEmpty) _neighboursTake(known, neighbours); // else a late copy (§9.2)
      store.save();
      if ('${_hex(known.pairRandom)}${_groupPairInboundKey(id)}' != before) {
        node.codeRoute.codesChanged();
      }
      return true;
    }
    if (s == null) return false;
    store.pairs[id] =
        GroupPair(address: a, groupSeeds: {g: s}, neighbours: neighbours);
    store.save();
    report?.call('group pair ${id.substring(0, 8)} formed');
    node.codeRoute.codesChanged();
    dayKeyDistribute(only: a);
    return true;
  }

  /// The application's call per co-member entry of [group] (§16.2.2): the
  /// entry must carry the co-member's own signature (`group_member.dart`,
  /// E3); then the pair is formed or extended ([groupPairRemember]).
  /// `address == null`: the entry does not prove itself — no pair (the
  /// application shows it, proposal Z-5). `paired == false` with an address:
  /// a contact, or no seed for it yet. [readsTag]: the entry says the
  /// co-member reads the tagged envelope (§4.4.3, `mailbox_envelope_tag.dart`).
  ({Address? address, bool paired}) groupPairFromEntry(Uint8List group,
      Uint8List addressWire, Uint8List ed, Uint8List dsa,
      {Uint8List? neighboursWire, bool readsTag = false}) {
    final a = groupMemberCheck(group, addressWire, ed, dsa);
    if (a == null) return (address: null, paired: false);
    if (readsTag) groupPairReadsTag(identifierFrom(a));
    return (
      address: a,
      paired: groupPairRemember(a, group,
          neighbours: groupMemberNeighboursRead(neighboursWire ?? Uint8List(0))),
    );
  }

  /// [group] no longer carries the co-members outside [keep] (identifiers,
  /// hex; `null`: none of them — the own identity left the group). A pair
  /// without any group ends: its codes and day keys are gone (§4.3 "ends
  /// when no shared group carries it"). Waiting seeds of [group] outside [keep] go too,
  /// unless [seedsToo] is false (a short list, §16.2.2). Returns the pairs that ended.
  int groupPairLeave(Uint8List group, {Set<String>? keep, bool seedsToo = true}) {
    final store = _store;
    if (store == null) return 0;
    final g = _hex(group);
    final inbound = {for (final id in store.pairs.keys) id: _groupPairInboundKey(id)};
    final left = [
      for (final e in store.pairs.entries)
        if (!(keep?.contains(e.key) ?? false) && e.value.groupSeeds.containsKey(g)) e,
    ];
    // §9.3: a pair another group still carries — not a contact, which has its own `s_AB`.
    final stay = [
      for (final MapEntry(key: id, value: p) in left)
        if (p.groupSeeds.length > 1 && contactOrNull(id) == null) p.address,
    ]..forEach((a) => placingsGo(only: a)); // before the seed goes
    var ended = 0;
    for (final MapEntry(key: id, value: p) in left) {
      p.groupSeeds.remove(g);
      p.heard.remove(g); // D-131: no longer a group it may send under
      if (p.groupSeeds.isNotEmpty) continue;
      store.pairs.remove(id);
      if (contactOrNull(id) == null) peerEnd(id); // S401 U-11, §4.6; a contact keeps history and prekeys (§15.9)
      report?.call('group pair ${id.substring(0, 8)} ended');
      ended++;
    }
    final before = store.seeds.length;
    store.seeds.removeWhere((k, _) => k.startsWith('$g:') &&
        (keep == null || (seedsToo && !keep.contains(k.substring(g.length + 1)))));
    if (left.isNotEmpty || store.seeds.length != before) store.save();
    // Another group's seed may be the pair's `s_AB` now, and the seeds it arrives under are fewer.
    if (ended > 0 || store.pairs.keys.any((id) => _groupPairInboundKey(id) != inbound[id])) node.codeRoute.codesChanged();
    for (final a in stay) { giveUpAgain(only: a, reseal: true); } // under the seed that stays
    return ended;
  }

  /// Sends [content] to the group pair [identifier] — by code and post box
  /// only: a group pair has no route and no search call (`mailbox.dart`,
  /// "exactly three sources"). Throws [MailboxError] for an unknown pair.
  Outbound groupPairSend(String identifier, Uint8List content, {bool acknowledges = false}) {
    final p = groupPairOrNull(identifier) ??
        (throw MailboxError('no group pair $identifier'));
    // Through the one entrance of the outbound: the placing of this leg is
    // remembered on its own entry (`mailbox_outbound.dart`, §9.3).
    final outbound = dispatch(p.address, content, null, acknowledges: acknowledges);
    historyFor(p.address).append(HistoryEntry(
      identifier: outbound.identifier,
      outgoing: true,
      content: content,
      instant: DateTime.now(),
      state: outbound.state,
    ));
    return outbound;
  }

  /// An inbound from a group pair: a newer address of it is adopted
  /// ([Address.adopt]), its identifier goes into the identity's received
  /// memory (`mailbox_inbound.dart`, B2-3 variant A; §20.2). The check
  /// against the second copy runs above, at the one entrance of the
  /// inbound — for every sender, this one included.
  bool groupPairInbound(Inbound e) {
    final p = groupPairOrNull(identifierFrom(e.from));
    if (p == null) return false;
    if (!keysPassedOver(e) && _adopt(p, e.from)) _store!.save(); // D-161
    // The content is the application's (§21.4.2); of the delivery only
    // the identifier is kept — no peer, no time (V-2 = b, V-4).
    histories.store.incomingKeep(e.identifier);
    return true;
  }

  /// A day-key notice of a group pair (§8.2). `false`: not a group pair.
  bool groupPairNoticeAccept(Inbound e, int today) {
    final p = groupPairOrNull(identifierFrom(e.from));
    if (p == null || e.kind != kinds.kDayKey) return false;
    if (keysPassedOver(e)) { report?.call('group pair ${identifierFrom(e.from).substring(0, 8)}: day keys under the tag alone — passed over (D-161, §4.4.3)'); return true; }
    final first = p.dayKey.isEmpty;
    p.dayKey = dayKeysMerge(p.dayKey, dayKeyRead(e.content), today);
    _store!.save();
    // EDGE "the pair's first day keys arrived" (§8.2 "new group pair", §9.3; S398 N-1a, S459 L2-15b): what rests for the
    // pair goes again as at every edge (`mailbox_edge.dart`), then our notice while unreceipted. Once per pair, no clock.
    if (first) giveUpAgain(only: p.address);
    if (first && p.dayKeySent == null) dayKeyDistribute(only: p.address);
    return true;
  }

  /// A group pair's fixed neighbours arrived sealed (§9.2). `true` if adopted.
  bool groupPairNeighbours(Address from, List<CardAddress> list) {
    final p = groupPairOrNull(identifierFrom(from));
    if (p == null || !_neighboursTake(p, list)) return false;
    _store!.save();
    return true;
  }

  /// What another own device holds of the group pair [identifier] (§14.7
  /// Type 6): the co-member's day keys and fixed neighbours. `false`: no such
  /// pair here.
  bool groupPairTakeOver(String identifier, int today,
      {Map<int, Uint8List>? dayKey, List<CardAddress>? neighbours}) {
    final p = groupPairOrNull(identifier);
    if (p == null) return false;
    if (dayKey != null) p.dayKey = dayKeysMerge(p.dayKey, dayKey, today);
    if (neighbours != null) _neighboursTake(p, neighbours);
    _store!.save();
    return true;
  }

  /// The group pairs whose own day keys are due (§8.2: none yet, or the last
  /// shipment at least [kDayKeyInterval] back); [only]: just that one.
  List<GroupPair> groupPairsDue({Address? only, required DateTime at}) => [
        for (final p in groupPairs)
          if ((only == null || p.address.sameIdentity(only)) &&
              (p.dayKeySent == null ||
                  at.difference(p.dayKeySent!) >= kDayKeyInterval))
            p,
      ];

  /// The day-key notice to the group pair [identifier] counts as sent at
  /// [at] (`day_key_notice.dart`: with its receipt or placing). `false`: no
  /// such pair here.
  bool groupPairDayKeysCounted(String identifier, DateTime at) {
    final p = groupPairOrNull(identifier);
    if (p == null) return false;
    p.dayKeySent = at;
    _store!.save();
    return true;
  }

  bool _adopt(GroupPair p, Address fresh) {
    if (!Address.adoptStored(p.address, fresh)) return false;
    p.address = fresh;
    return true;
  }

  bool _neighboursTake(GroupPair p, List<CardAddress> list) {
    final clean = neighbourListClean(list);
    if (clean.isEmpty || neighbourListEqual(p.neighbours, clean)) return false;
    p.neighbours = clean;
    return true;
  }
}

/// [held] and [fresh] day keys together, trimmed to yesterday ..
/// today + [kDayKeyDays] and at most [kDayKeyAtMost] (`mailbox_pair.dart`).
Map<int, Uint8List> dayKeysMerge(
    Map<int, Uint8List> held, Map<int, Uint8List> fresh, int today) {
  final all = {...held, ...fresh}
    ..removeWhere((t, _) => t < today - 1 || t > today + kDayKeyDays);
  final days = all.keys.toList()..sort();
  return {for (final t in days.take(kDayKeyAtMost)) t: all[t]!};
}

final Expando<GroupPairStore> _stores = Expando('groupPairStore');

String _hex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
