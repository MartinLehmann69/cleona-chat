/// The vote box (V4.2 §18.4.2 option B on the post box; owner S457 E-12
/// "9 Umsetzen", E-17 "V-0 a V-1 b V-2 b").
///
/// Anonymous votes of a group do not travel over pairwise legs — there the
/// tag of the pair tells every recipient who placed the vote (§18.4.2). They
/// lie in ONE post box per poll that every member can read and nobody can
/// attribute:
///
///  * **The box secret `s_v`** (32 B) is drawn by the poll's creator and
///    travels sealed inside `POLL_CREATE` with the list of up to
///    [kVoteHoldersAtMost] holders ([voteHolders]). A member that leaves
///    while the poll runs takes a new `s_v` away from the remaining ones
///    (V-2 b, the application).
///  * **Per UTC day a box value** ([voteDayPair]): an Ed25519 pair derived
///    from `s_v`, its value the first 16 B of `SHA-256(pk)` — a holder sees a
///    day value like any other (§8.2). Every member holds the secret half,
///    so every member can collect; nobody deletes ([voteRead] with `keep`).
///  * **A vote is sealed** under `k_seal` ([voteSeal], XSalsa20-Poly1305
///    with a random nonce) and left as an ordinary `0x30` with its proof of
///    work with three holders — placed at the second receipt — through a
///    foreign open neighbour as every deposit (§8.2, `post_box_way.dart`).
///  * **Collected** at the collection edges (§8.2) from
///    [kVoteCollectHolders] holders, removed or silent ones giving way to
///    the next ([voteReadHolders]), read only; the application keeps per
///    key image the vote with the highest `voteSeq` (§18.4.4).
///  * **Renewed** at an edge once the own last deposit is [kVoteRenewAfter]
///    old: the retention is 7 days (§8.2), and no clock runs (§5.4).
///
/// What a holder learns: a day value, opaque bytes, and the relay's address
/// — never the voter's, unless no relay was there and the vote was left
/// directly (the application says so).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/host_contact_seats.dart' show deviceOfContact;
import 'package:mycelium/mailbox.dart' show Mailbox;
import 'package:mycelium/neighbour.dart' as nb;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_collect_queue.dart' show NodeCompartment;
import 'package:mycelium/node_deposit.dart' show BoxWay, NodeDeposit;
import 'package:mycelium/node_helpers.dart' show hexFrom;
import 'package:mycelium/pair.dart' show dayKeyFrom, dayValue, utcDay;
import 'package:mycelium/post_box_deposit.dart'
    show DayPair, Neighbour, Question, kAtMostAge, kAtMostValues;
import 'package:mycelium/post_box_holders.dart'
    show kDepositHolders, ownHoldersRanked;
import 'package:mycelium/recovery_bundle_ask.dart' show cardHolders;

/// Length of the box secret `s_v`.
const int kVoteSeedLength = 32;

/// At most this many holders a poll names (S457 proposal 9).
const int kVoteHoldersAtMost = 5;

/// Fewer holders than this and no box is built: placing needs two receipts
/// (§8.2) — the poll runs as option A with its notice.
const int kVoteHoldersLeast = 2;

/// A member collects from this many holders. Deposits go to the first three
/// in the same order (failing ones give way to the next), and a read passes
/// over removed or silent ones the same way ([voteReadHolders]), so both
/// meet on the first holders that answer.
const int kVoteCollectHolders = 2;

/// The own vote is left again at an edge from this age on: a device with an
/// edge at least every two days keeps it inside the retention of §8.2.
const Duration kVoteRenewAfter = Duration(days: 5);

/// Nonce of the seal (XSalsa20-Poly1305).
const int kVoteNonceLength = 24;

final SodiumFFI _na = SodiumFFI();

Uint8List _derive(Uint8List seed, String label) {
  if (seed.length != kVoteSeedLength) {
    throw ArgumentError('box secret must be $kVoteSeedLength B, was ${seed.length}');
  }
  return _na.hkdfSha256(seed, info: utf8.encode(label), length: 32);
}

/// The box pair of UTC day [day] — every member derives the same.
DayPair voteDayPair(Uint8List seed, int day) =>
    dayKeyFrom(_derive(seed, 'mycelium-vote-day-1'), day);

/// The box value of UTC day [day] — where a vote of that day is left.
Uint8List voteDayValue(Uint8List seed, int day) =>
    dayValue(voteDayPair(seed, day).pk);

/// The ONE question of a collection: the box values of today and the six
/// days before, each with its pair (a holder hands out only against the
/// proof, §8.2).
List<Question> voteAsk(Uint8List seed, DateTime now) {
  final today = utcDay(now);
  return [
    for (var d = 0; d < kAtMostValues; d++)
      if (voteDayPair(seed, today - d) case final p)
        (value: dayValue(p.pk), pair: p),
  ];
}

/// Seals [plain] under `k_seal`: nonce 24 B ‖ secretbox. [nonce]: drawn by
/// the caller (random; a test fixes it).
Uint8List voteSeal(Uint8List seed, Uint8List plain, Uint8List nonce) {
  if (nonce.length != kVoteNonceLength) {
    throw ArgumentError('nonce must be $kVoteNonceLength B');
  }
  final k = _derive(seed, 'mycelium-vote-seal-1');
  return (BytesBuilder(copy: false)
        ..add(nonce)
        ..add(_na.secretBoxEncrypt(plain, k, nonce)))
      .toBytes();
}

/// Opens what [voteSeal] sealed, or `null`: not sealed under this box (a
/// foreign entry under the same value, a broken one).
Uint8List? voteOpen(Uint8List seed, Uint8List sealed) {
  if (sealed.length <= kVoteNonceLength) return null;
  try {
    return _na.secretBoxDecrypt(
        Uint8List.sublistView(sealed, kVoteNonceLength),
        _derive(seed, 'mycelium-vote-seal-1'),
        Uint8List.sublistView(sealed, 0, kVoteNonceLength));
  } on Object {
    return null;
  }
}

/// Whether the own vote is to be left again at [now] — never left, or the
/// last deposit [kVoteRenewAfter] old. A clock set back makes it not due.
bool voteRenewDue(DateTime? last, DateTime now) =>
    last == null || now.difference(last) >= kVoteRenewAfter;

/// Whether an entry left at [at] can still lie with its holders.
bool voteStillHeld(DateTime at, DateTime now) =>
    now.difference(at) < kAtMostAge;

/// The devices of the members [members] (identifier hex) among this
/// mailbox's contacts — as the contact seats recognise them (§5.2).
bool Function(nb.Neighbour n) memberDevicesOf(Mailbox p, Set<String> members) =>
    (n) => p.contacts.any((k) =>
        members.contains(hexFrom(k.address.identifier)) && deviceOfContact(k, n));

/// The holders of a new box (S457 proposal 9): the own fixed neighbours that
/// are no member's device, then the open set, then the other neighbours by
/// rank (§8.2 OP-19) — one place per NODE, at most [kVoteHoldersAtMost].
List<CardAddress> voteHolders(Node node, bool Function(nb.Neighbour n) memberDevice) {
  final n = node.neighbourhood;
  final out = <CardAddress>[];
  final seen = <String>{};
  void take(nb.Neighbour x) {
    if (out.length >= kVoteHoldersAtMost || memberDevice(x)) return;
    if (seen.add(node.readiness.nodeOf(x.address, x.port))) out.add(x.asCardAddress);
  }

  n.fixedNeighbours.forEach(take);
  n.openSet().forEach(take);
  ownHoldersRanked(n.all,
          live: node.linkLive, answered: node.readiness.answeredRecently)
      .forEach(take);
  return out;
}

/// What leaving a vote came to: [placed] (§8.2 "Two receipts, two ways"),
/// [receipts] the nodes that acknowledged, [direct] — a holder got it from
/// this device's own address (§8.2 "Last resort").
typedef VoteLaid = ({bool placed, int receipts, bool direct});

/// Leaves [plain] in the box of [seed] (§18.4.2 option B): sealed under
/// `k_seal` with [nonce], under the box value of [now]'s UTC day, with the
/// first three of [holders] (the rest stand in for one that fails), through
/// an open neighbour that is no device of a contact or a member
/// ([memberDevice]) and no holder. Does not throw.
Future<VoteLaid> voteBoxLay(Node node, Uint8List seed, Uint8List plain,
    List<CardAddress> holders, bool Function(nb.Neighbour n) memberDevice,
    {required DateTime now, required Uint8List nonce}) async {
  final to = cardHolders(holders, null);
  var direct = false;
  final (placed, receipts) = await node.deposit(
      voteSeal(seed, plain, nonce), voteDayValue(seed, utcDay(now)),
      way: BoxWay.vote(memberDevice, onDirect: () => direct = true),
      withWhom: to.take(kDepositHolders).toList(),
      reserve: to.skip(kDepositHolders).toList());
  return (placed: placed, receipts: receipts, direct: direct);
}

/// The [kVoteCollectHolders] holders a read asks (§18.4.2 B 3 "at two
/// holders", D-171; S462 VR-3). Each named holder under the address of its
/// node that answered in this run (`Readiness.answeringFor`, as a named
/// deposit takes them, §6.2); then the ones this node removed or that are
/// silent (`Readiness.flagged`, §11.8.5: a removed address is not used)
/// give way to the next of up to [kVoteHoldersAtMost]. Only when fewer than
/// [kVoteCollectHolders] others are left do flagged ones fill up, so the
/// box is still read — never more holders are asked than before.
List<Neighbour> voteReadHolders(Node node, List<CardAddress> holders) {
  final r = node.readiness;
  final all = [for (final (a, p) in cardHolders(holders, null)) r.answeringFor(a, p)];
  bool off(Neighbour h) => r.flagged(h.$1, h.$2);
  return [...all.where((h) => !off(h)), ...all.where(off)]
      .take(kVoteCollectHolders)
      .toList();
}

/// Reads the box: one question with the values of the last 7 days to the
/// holders of [voteReadHolders], nothing deleted (read only, D-40).
/// Returns the opened plaintexts; an entry that does not open is skipped.
/// `null`: not asked (no holder) or failed. Does not throw.
Future<List<Uint8List>?> voteRead(
    Node node, Uint8List seed, List<CardAddress> holders, DateTime now) async {
  if (holders.isEmpty) return null;
  final found = await node.compartmentCollect(voteAsk(seed, now),
      way: const BoxWay.collecting(),
      withWhom: voteReadHolders(node, holders), keep: true);
  if (found == null) return null;
  return [
    for (final s in found)
      if (voteOpen(seed, s) case final p?) p,
  ];
}
