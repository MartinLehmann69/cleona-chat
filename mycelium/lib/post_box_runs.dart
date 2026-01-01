/// The run states of an own deposit and an own collection.
///
/// Stood until S391 as private classes in `post_box_deposit.dart`; moved
/// out for the line budget. Only data — sending and deciding happen in the
/// deposit (`post_box_deposit.dart`) and the collector
/// (`post_box_collect.dart`).
///
/// Both run on events, never on a clock (§8.2, D-44): a deposit ends when
/// every holder has acknowledged or its transmission has ended; a
/// collection is a conversation per holder, and a holder is done when it
/// has handed out what it announced, its link has ended unanswered, or a
/// request for what is missing and its repeats have brought nothing (the
/// quiet period of §11.3, the repeats of §11.3a — no timer runs while
/// answers are arriving).
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:mycelium/post_box_proof.dart' show Question;
import 'package:mycelium/post_box_holder.dart' show Neighbour;
import 'package:mycelium/post_box_way.dart' show BoxWay;
import 'package:mycelium/silence.dart' show SilentRounds;

/// The way of a receipt that came straight from the holder.
const String kDirectWay = 'direct';

class DepositRun {
  /// The way its caller named (§8.2).
  final BoxWay way;
  DepositRun(this.way);

  /// Who was addressed — only set AFTER dispatch: if already the
  /// computation fails, nobody was asked, and nobody is mute. A holder that
  /// gave way adds its replacement here ([reserve]).
  List<Neighbour> asked = const [];

  /// The candidates not addressed yet, in their order (§8.2 "once failed,
  /// gives way to the next holder"): the recipient's named fixed
  /// neighbours, then the sender's own neighbours by rank. A holder that
  /// ended without a receipt gives way to the first of them while the run
  /// is not placed; when it is empty and every holder has ended, the run is
  /// not placed.
  final List<Neighbour> reserve = [];

  /// The next candidate of [reserve] not asked yet, moved into [asked];
  /// `null` when none is left.
  Neighbour? giveWay() {
    while (reserve.isNotEmpty) {
      final n = reserve.removeAt(0);
      final k = neighbourKey(n);
      if (asked.any((a) => neighbourKey(a) == k)) continue;
      asked = [...asked, n];
      return n;
    }
    return null;
  }

  /// `adresse:port` -> node identifier of the receipt. Placed is by
  /// NODES, not by addresses (B1, S388): a holder under two addresses
  /// is ONE copy.
  final Map<String, String> acknowledged = {};
  int get node => acknowledged.values.toSet().length;

  /// The hops this run may use (`post_box_way.dart`), by [neighbourKey], best
  /// first; one that returned nothing leaves. Empty: every holder is reached
  /// directly.
  final Map<String, Neighbour> hops = {};

  /// Takes [found] as the hops of this run. A hop that became a holder would
  /// see both roles: it goes to the end of the [reserve].
  void hopsTake(List<Neighbour> found, String Function(Neighbour n) nodeOf) {
    for (final x in found) {
      hops[neighbourKey(x)] = x;
    }
    final nodes = {for (final x in found) nodeOf(x)};
    bool isHop(Neighbour n) => nodes.contains(nodeOf(n));
    final later = [
      ...reserve.where((n) => !isHop(n)),
      ...reserve.where(isHop),
    ];
    reserve
      ..clear()
      ..addAll(later);
  }

  /// `adresse:port` of a holder -> the way its receipt came: a key of [hops],
  /// or [kDirectWay].
  final Map<String, String> via = {};

  /// `adresse:port` of a holder -> the hops it was tried through.
  final Map<String, Set<String>> tried = {};

  /// The holders asked directly, and those a hop reported silent.
  final Set<String> direct = {};
  final Set<String> notReached = {};

  /// Placed (§8.2): two nodes acknowledged, not both through the same hop —
  /// unless this device has no second one ([oneHopOnly]).
  bool get placedNow {
    if (node < 2) return false;
    if (oneHopOnly) return true;
    final ways = {
      for (final MapEntry(:key, :value) in acknowledged.entries)
        value: via[key] ?? kDirectWay
    };
    return ways.values.contains(kDirectWay) || ways.values.toSet().length > 1;
  }

  /// At most one hop is possible: both receipts count through it (§8.2).
  bool get oneHopOnly => hops.length < 2;

  /// The next hop for the holder [n] at place [at] of the asked: the first
  /// holder takes the first hop, the second the second (§8.2) — a hop that
  /// brought a receipt already comes last. `null`: none is left. [reaches]:
  /// see `PostBoxWay.reaches`.
  Neighbour? nextHop(Neighbour n, bool Function(Neighbour hop) reaches) {
    final k = neighbourKey(n);
    final keys = hops.keys.toList();
    if (keys.isEmpty) return null;
    final place = asked.indexWhere((a) => neighbourKey(a) == k);
    final from = (place < 0 ? 0 : place) % keys.length;
    final order = [...keys.skip(from), ...keys.take(from)];
    final used = via.values.toSet();
    for (final h in [
      ...order.where((h) => !used.contains(h)),
      ...order.where(used.contains),
    ]) {
      if (tried[k]?.contains(h) ?? false) continue;
      if (h != k && reaches(hops[h]!)) return hops[h];
    }
    return null;
  }

  /// `adresse:port` of the holders whose transmission of the `0x30` has
  /// ended (`delivered`, `unconfirmed`, `refused`, `unreachable` — §11.3,
  /// §11.6). A holder acknowledges before its end mark leaves
  /// (`split.dart`), so a holder that ended without a receipt gives none.
  final Set<String> ended = {};

  /// `adresse:port` of the holders that answered `0x37`: not taken, but
  /// answered — not mute (§11.3a).
  final Set<String> refused = {};

  /// `adresse:port` the `0x30` went to -> the answer its holder's request
  /// waits for (`silence.dart`, §11.3a). A receipt from that address
  /// completes it. Completed when the run ends: nothing waits any more.
  final Map<String, Completer<void>> answers = {};

  /// The run leaves: the waits of its requests end, no timer stays behind.
  void release() {
    for (final a in answers.values) {
      if (!a.isCompleted) a.complete();
    }
  }

  /// Every addressed holder has acknowledged or its transmission has ended:
  /// nothing more can come (§8.2 "placing ends").
  bool get finished => asked.every((n) {
        final k = neighbourKey(n);
        return acknowledged.containsKey(k) || ended.contains(k);
      });

  /// For the log only (`post_box_log.dart`): when the packet went out, after
  /// how many ms each holder's receipt came, and which came after the run
  /// was already placed.
  DateTime? sentAt;
  String value = '', valueShort = '';
  final Map<String, int> ackMs = {};
  final Set<String> afterPlaced = {};
  final Completer<(bool done, int acknowledged)> result = Completer();

  /// The result, fixed ONCE by [complete] and read by everyone after it —
  /// the result future and the final log line alike (S398, OP-22): `null`
  /// while open, `true` as soon as two nodes have acknowledged (§8.2),
  /// `false` only once every transmission has ended short of two.
  bool? placed;

  /// Fixes [placed] from the nodes acknowledged so far; later calls change
  /// nothing.
  void complete() {
    if (placed != null) return;
    final p = placedNow;
    placed = p;
    result.complete((p, node));
  }
}

/// One question — up to seven values — put to several holders. Every holder
/// answers it in a conversation of its own ([Conversation]); no holder waits
/// for another (§8.2 "collection ends").
class CollectionRun {
  /// The asked holders, each once, in the order they were named.
  final List<Neighbour> holder;

  /// What is asked, by value (hex) — every question carries the
  /// day key that signs its proof and its delete receipts.
  final Map<String, Question> ask;

  /// Read, do not delete: no delete receipt goes out — a fresh install
  /// that only searches must not take a living device's bundle (D-40).
  final bool keep;

  /// Where every piece goes the moment it arrives (§8.2 "taken over and
  /// acknowledged for deletion when it arrives") — see [PieceTaken].
  final PieceTaken? onPiece;

  /// Who learns that a conversation of this run has ended — see [HolderEnd].
  final HolderEnd? onEnd;

  /// Per asked holder (`adresse:port`): its conversation. Only their
  /// answers count — until S385 every sender counted, and three foreign
  /// 0x34 ended a collection before a holder had answered (proposal
  /// holder, B6).
  final Map<String, Conversation> talks = {};

  /// What was taken over, each piece once.
  final List<Uint8List> found = [];
  final Set<String> seen = {};

  /// Per value (hex): the ids taken over in this run — a holder whose task
  /// comes after a takeover gets their deletion behind its proofs (§8.2
  /// "to every holder it asked", M-2).
  final Map<String, List<Uint8List>> taken = {};

  /// Completes with [found] once every asked holder is done. It waits
  /// alone: nothing else of the collector depends on it.
  final Completer<List<Uint8List>> result = Completer();

  /// The way its caller named (§8.2).
  final BoxWay way;

  CollectionRun(List<Neighbour> holders, List<Question> askedValues, this.way,
      {this.keep = false, this.onPiece, this.onEnd})
      : holder = [],
        ask = {for (final f in askedValues) asHex(f.value): f} {
    for (final n in holders) {
      final k = neighbourKey(n);
      if (talks.containsKey(k)) continue;
      holder.add(n);
      talks[k] = Conversation(this, n);
    }
    _runOf[found] = this;
  }

  /// Every asked holder is done.
  bool get complete => talks.values.every((t) => t.end != null);

  /// How many asked holders answered the question to the end: handed out
  /// what they announced, or said "nothing here" ([TalkEnd.answered]).
  int get answered =>
      talks.values.where((t) => t.end == TalkEnd.answered).length;
}

/// The run a collection's result list came from. The collector completes a
/// run with its [CollectionRun.found]; whoever holds that list can ask how
/// the run ended without the collector's signature carrying it.
final Expando<CollectionRun> _runOf = Expando<CollectionRun>('collectionRun');

/// Of the collection that returned [pieces]: how many asked holders answered
/// it to the end ([CollectionRun.answered]) — `0` for a list that is no
/// collection's result. v4_2 §8.2 "After more than 7 days": only a collection
/// that ended with an answer from at least one holder counts as the device's
/// last one (`node_post_box.dart`).
int holdersAnswered(List<Uint8List> pieces) => _runOf[pieces]?.answered ?? 0;

/// At most this many questions stand in one holder's row — the open one and
/// those waiting behind it (R-2). Set, not measured: a round puts up to four
/// kinds of questions per identity; a row empties as its questions end.
const int kRowAtMost = 64;

/// At most this many conversations that ended [TalkEnd.quiet] are kept for
/// a late answer; beyond it the oldest drops (§20.2). Set, not measured: a
/// round asks a handful of holders, and only those that fell silent stand
/// here.
const int kLateAtMost = 8;

/// At most this many own deposits run at once; beyond it the oldest ends
/// with the receipts it has, without counting a use (§20.2). Set, not
/// measured: the size of the holder's tables (`kAtMostOpen`).
const int kDepositsAtMost = 1024;

/// The consumer of a collected piece: `true` — it took the piece over, and
/// only then the collector acknowledges it for deletion; `false` — the piece
/// stays with its holder (§8.2).
typedef PieceTaken = bool Function(Uint8List content, Neighbour holder);

/// Called when conversation [t] has ended, after the transport's verdict on
/// its holder's address (§11.3a) and before the run's future is heard — also
/// for one that waited behind an unreachable holder, behind the conversation
/// that found it so. Not when the node stops, and not for a question a full
/// row never took. The one user is `node_collect_move_up.dart` (§8.2).
typedef HolderEnd = void Function(Conversation t);

/// How a conversation ended (§8.2 "collection ends").
enum TalkEnd {
  /// The holder handed out the number it announced for every value
  /// (`0x34`: none, `0x37`: refused).
  answered,

  /// Its link ended unanswered (§11.6): a send to it ended `unreachable`.
  unreachable,

  /// One request for what was missing brought nothing within a quiet period
  /// (§8.2): the holder is done for this edge with what it handed out for
  /// this question; the next in its row goes out.
  quiet,

  /// The hop it was asked through reported no answer (`0x27`, §8.2): it
  /// counts as a failed address does.
  notReached,

  /// Not answered and not counted: it waited behind a question whose holder
  /// was unreachable (§20.2), the holder's row was full ([kRowAtMost]), or
  /// the node stopped.
  dropped,
}

/// The conversation with ONE holder about the question of [of]: request
/// `0x32`, task `0x35`, proofs `0x36`, pieces `0x33` up to the announced
/// number (or `0x34`, `0x37`).
class Conversation {
  final CollectionRun of;
  final Neighbour holder;
  Conversation(this.of, this.holder);

  /// The hop its packets go through (§8.2), `null`: directly; and the nodes
  /// already taken as one.
  Neighbour? hop;
  final Set<String> tried = {};

  /// Its hop failed: nothing it brought counts, except what was taken over.
  void startAnew() {
    quiet?.cancel();
    hop = random = null;
    ids.clear();
    expected.clear();
    handed.clear();
    progressAtRequest = progress;
  }

  /// The request identifiers (hex) sent to the holder for this question:
  /// the request and, after a quiet period without a task, the one further.
  final Set<String> ids = {};

  /// The holder's task. ONE per conversation is answered: a request forged
  /// onto this source could otherwise make the collector send 3.3 KB to
  /// the holder arbitrarily often.
  Uint8List? random;

  /// Per value (hex): the number announced, and the ids handed out since
  /// its proof last went out — a copy of an entry counts once.
  final Map<String, int> expected = {};
  final Map<String, Set<String>> handed = {};
  int received(String value) => handed[value]?.length ?? 0;

  /// [value] is answered: the announced number is handed out (`0x34`: none).
  bool done(String value) {
    final e = expected[value];
    return e != null && received(value) >= e;
  }

  /// The proof of [value] goes out once more: its answer counts from zero —
  /// the holder announces what it still holds.
  void restart(String value) {
    expected.remove(value);
    handed.remove(value);
  }

  /// Whether the holder has answered a request of this conversation at all.
  bool answered = false;

  /// The quiet period (§8.2, as §11.3) — only while this conversation is
  /// open. [progress] counts the holder's answers; [progressAtRequest] is
  /// its value when the request for what is missing last went out; [rounds]
  /// counts the requests that brought nothing (§11.3a, `silence.dart`).
  Timer? quiet;
  int progress = 0;
  int? progressAtRequest;
  final SilentRounds rounds = SilentRounds();

  /// `null`: waiting in the holder's row, or open.
  TalkEnd? end;

  /// The holder has answered for EVERY value.
  bool get handedOut => random != null && of.ask.keys.every(done);

  /// What this holder handed out that the run had not taken yet.
  int pieces = 0;
}

/// `adresse:port` — the key of a neighbour in the run states.
String neighbourKey(Neighbour n) => '${n.$1.address}:${n.$2}';

String asHex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
