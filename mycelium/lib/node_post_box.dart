import 'dart:async';
import 'dart:typed_data';

import 'package:mycelium/collect_trace.dart'
    show collectPieceTraced, collectRoundTraced; // S469 M-SM3-1/-2
import 'package:mycelium/post_box_deposit.dart'
    show Neighbour, Question, ownAsk;
import 'package:mycelium/post_box_proof.dart' show previousAsk;
import 'package:mycelium/post_box_holders.dart';
import 'package:mycelium/post_box_log.dart' show holdersNamed;
import 'package:mycelium/post_box_runs.dart'
    show HolderEnd, holdersAnswered, neighbourKey;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_collect_answered.dart';
import 'package:mycelium/node_collect_edge.dart';
import 'package:mycelium/node_collect_move_up.dart';
import 'package:mycelium/node_collect_queue.dart';
import 'package:mycelium/node_enrolment.dart' show NodeEnrolment;
export 'package:mycelium/node_collect_queue.dart' show NodeCompartment;
export 'package:mycelium/node_deposit.dart';
import 'package:mycelium/node_first_contact_box.dart';
import 'package:mycelium/node_receipt.dart' show NodeReceipt;
import 'package:mycelium/own_line.dart' show ownLineAsk; // D-37, §14.7
import 'package:mycelium/identity.dart' show Identity;
import 'package:mycelium/parked.dart'; // D-40

/// The post box side of the node: collect what lies there for oneself —
/// since S391 (proposal M, §8.2) under day values instead of identifiers.
/// The sender side (step 4 of the ladder) stands in `node_deposit.dart`
/// (line budget, S407-VB20), exported from here.
///
/// Collector side: [collect] asks per identity under its own
/// day keys of today and the six days before (`ownAsk`,
/// `deriveDayKey(postBox, day)` from `pair.dart`).
///
/// Its own file for the line budget of `node.dart`; it gets by with the
/// public side of [Node].
///
/// ── NO CLOCK ────────────────────────────────────────────────────────
///
/// [collect] is ONE round of questions, not a service. Whoever calls it
/// decides when — at start, when the network changes, when the user opens
/// the app (§8.2); [collectFrom] is the edge "a new neighbour".
extension NodePostBox on Node {
  /// Whom a collection asks: the own fixed neighbours first — a sender leaves
  /// post there first (§8.2, `post_box_holders.dart`) — then
  /// [NodeCollectQueue.lastHeard].
  /// Behind the fixed neighbours: what an owner registered with
  /// [collectAlso] (§13.2.1: the former fixed neighbours after a recovery).
  List<Neighbour> get collectNeighbours => holdersJoin(
      holdersJoin([
        for (final f in neighbourhood.fixedNeighbours) (f.address, f.port)
      ], [
        for (final f in (_collectAlso[this] ?? const {}).values) ...f()
      ]),
      lastHeard);

  /// Registers [also] for [owner] (`null` removes it); the owner decides
  /// when it is empty — no clock here.
  void collectAlso(Object owner, List<Neighbour> Function()? also) {
    final m = _collectAlso[this] ??= {};
    also == null ? m.remove(owner) : m[owner] = also;
  }

  /// An edge of §8.2 (start, network change, the application opened, an
  /// enrolment handover): asks the own neighbours for everything that lies
  /// for oneself under the own day values, and feeds in every piece as if
  /// it had just arrived.
  ///
  /// Every conversation ends by itself (§8.2: after one request for what is
  /// missing at the latest); at a holder where one of an earlier round still
  /// stands, only values not standing there yet are put, behind it.
  ///
  /// [von] is the HOLDER here, not the sender — that is not
  /// carelessness but the truth: where the piece came from is the
  /// neighbour. Whoever needs the sender unseals; it stands in the seal.
  ///
  /// Returns how many pieces were collected, once every holder asked is
  /// done — answered, unreachable, or silent after one request for what is
  /// missing. That future waits alone: every piece is fed when it
  /// arrives. `0` is not an error — usually nothing is lying there.
  /// A neighbour whose address failed before it answered gives way to the
  /// next of the list (§8.2, `node_collect_move_up.dart`); the round then
  /// ends when that one is done as well.
  /// [withWhom] asks EXACTLY these holders instead of the found neighbours,
  /// and nobody moves up for them (§8.2 "holders a caller named").
  /// Needed from two sides: by a caller who has remembered a holder,
  /// and by a probe that must not depend on
  /// whom the call has just found in the network of the test machine.
  ///
  /// PER IDENTITY under ITS day values. Until S385 the node asked only under
  /// the identifier of the first, and what lay for identity 2..N nobody ever
  /// collected (S385-WIDERLEGUNG W1.a.1). The questions to one holder
  /// follow one another (`post_box_collect.dart`).
  Future<int> collect({List<Neighbour>? withWhom}) =>
      _round(withWhom ?? collectNeighbours, edge: true, named: withWhom != null);

  /// Asks [holders] without an edge: nothing open is dropped, the questions
  /// wait their turn behind it. The edge "a new neighbour" asks that
  /// neighbour alone this way (§8.2, §11.8; G4: a neighbour that joined
  /// while a query ran must not remain without question, §22.7.1), and a
  /// newly registered identity asks the holders of a collection.
  /// [only]: the questions of this identity alone (the newly registered one).
  /// [unaskedOnly]: a holder at which a question still stands gets only the
  /// values not standing there yet, as at an edge — for a neighbour found by
  /// its own answer, which may have answered just that question.
  Future<int> collectFrom(List<Neighbour> holders,
          {Identity? only, bool unaskedOnly = false}) =>
      _round(holders, edge: false, only: only, named: true, unaskedOnly: unaskedOnly);

  /// [named]: the caller named the holders — said in the S469 M-SM3-1 line
  /// ([collectRoundTraced]), and nobody moves up for them (§8.2).
  Future<int> _round(List<Neighbour> neighbours,
      {required bool edge, Identity? only, bool named = false, bool unaskedOnly = false}) {
    // A copy: an identity that is deregistered meanwhile must not throw
    // the loop out of step. D-40: a held identity searches only, no own post.
    final asking = [
      for (final i in List.of(identities))
        if (!postHeld(i) && (only == null || identical(i, only))) i
    ];
    // §8.2: the holders an invitation, an open join or a distress call names
    // are asked at an edge whether or not this node has a neighbour.
    final also = !edge
        ? const <Neighbour>[]
        : holdersJoin([
            for (final i in asking) ...invitationHolders(i, const []),
          ], [
            for (final i in asking) ...acceptanceHolders(i, const []),
          ]);
    if (neighbours.isEmpty && also.isEmpty) {
      report('collect: no neighbour known where something could be resting');
      return Future.value(0);
    }
    if (edge) {
      postBoxDeposit.collectEdge(); // §11.8: one use per holder and edge
      receiptEdge(); // §9.2: a copy from now on is answered again
    }
    // §8.2 "follow one another": a holder at which a question of an earlier
    // round still stands (it ends after two quiet periods without an answer;
    // no timer runs while a transmission of that holder is arriving) gets
    // only the values not standing there yet, behind that question.
    final standing = edge
        ? [
            for (final n in holdersJoin(neighbours, also))
              if (postBoxDeposit.collectBusy(n)) n
          ]
        : [
            if (unaskedOnly)
              for (final n in neighbours)
                if (postBoxDeposit.collectBusy(n)) n
          ];
    final stays = {for (final n in standing) neighbourKey(n)};
    collectRoundTraced(this, neighbours, standing, edge: edge, named: named);
    final started = DateTime.now();
    final questions = <Future<int?>>[];
    // §8.2 "After more than 7 days": the identities whose question under
    // their OWN day values a holder answered in this round.
    final answered = <Identity>{};
    // §8.2 "gives way": the fixed neighbours and the three of the list.
    final up = !edge || named
        ? null
        : CollectMoveUp(this, questions, _collectFor, [
            for (final f in neighbourhood.fixedNeighbours) (f.address, f.port),
            ...lastHeard,
          ]);
    var behind = 0;
    for (final i in asking) {
      parkedOf(i)?.sweep(); // D-40: expired parked cells are counted here
      final own = ownAsk(i.postBox, postBoxDeposit.now());
      final previous = previousAsk(i.postBox, postBoxDeposit.now());
      // §8.2: while a join is open, also the stable nodes its line names.
      final ownFrom = edge ? acceptanceHolders(i, neighbours) : neighbours;
      // Proposal E: the invitation post boxes under their own questions.
      const post = BoxWay.collecting(); // §8.2 "Collecting"
      for (final (ask, from, way) in [
        (own, ownFrom, post),
        if (previous.isNotEmpty) (previous, ownFrom, post), // E-A6, §8.2
        for (final q in invitationQuestions(i))
          (
            q,
            edge ? invitationHolders(i, neighbours) : neighbours,
            invitationWay(i, q)
          ),
        for (final q in ownLineAsk(i, postBoxDeposit.now()))
          (q, neighbours, const BoxWay.own('own line')), // §14.7
      ]) {
        final isOwn = identical(ask, own);
        // §14.6.1 step 1 x §8.2 (E-A6): a further device whose bundle is
        // older than a key change lays its request under the PREVIOUS day
        // value; the identity asks there for 7 more days, and what lies
        // there is its post — tested like under the own (S459 L10-11).
        final under = isOwn
            ? 'an own'
            : identical(ask, previous)
                ? 'a previous'
                : null;
        final mark = isOwn ? answered : null;
        up?.asks(from);
        if (under != null) up?.own(i, ask, mark, under);
        final free = [
          for (final n in from)
            if (!stays.contains(neighbourKey(n))) n
        ];
        if (free.isNotEmpty) {
          questions.add(_collectFor(ask, free, i, way, mark, under, up?.ended));
        }
        // What this holder was not asked yet waits its turn behind the open
        // question; the same values are not put a second time.
        for (final n in from) {
          if (!stays.contains(neighbourKey(n))) continue;
          final fresh = postBoxDeposit.collectUnasked(n, ask);
          if (fresh.isEmpty) continue;
          behind += fresh.length;
          questions.add(_collectFor(fresh, [n], i, way, mark, under, up?.ended));
        }
      }
    }
    if (behind > 0) {
      report('collect: $behind new value(s) wait behind the open question at '
          '${holdersNamed(standing)}');
    }
    if (questions.isEmpty && stays.isNotEmpty) {
      report('collect: every holder still has these values open — '
          'none is asked a second time');
      // The edge itself happened; there is no round. A new neighbour's edge
      // stays with it alone (§8.2) — `null` would ask every holder.
      fireCollectEdge(edge ? null : neighbours);
      return Future.value(0);
    }
    final own = neighbours.where((n) => !stays.contains(neighbourKey(n)));
    report('collect: round asks ${own.length} neighbour(s): '
        '${holdersNamed(own.toList())}');
    final round = everyEnd(questions).then((counts) {
      final number = counts.fold(0, (s, n) => s + (n ?? 0));
      final completed = !counts.contains(null);
      report('collect: round ended after '
          '${DateTime.now().difference(started).inMilliseconds} ms — $number '
          'piece(s)${completed ? "" : ", a question failed"}');
      // Every holder asked in this round is done — answered, unreachable or
      // silent after one request — and every piece is fed (`feed` is
      // synchronous): whatever announcements were lying there are read.
      // Only NOW may the own rotation announce — at the first round that
      // ENDS, whichever began first.
      // Not where only named holders were asked: no neighbour was.
      final callback = _onFirst[this];
      if (completed && callback != null && neighbours.isNotEmpty) {
        _onFirst[this] = null;
        callback();
      }
      // §8.2: the collection of these identities ended with an answer from
      // at least one holder (`node_collect_answered.dart`).
      answered.forEach(fireCollectionAnswered);
      return number;
    });
    // Whoever else asks at this moment (§9.4 lane 3, the bundle search, the
    // enrolment) does so now, behind the own questions at each holder — it
    // does not wait for a holder to answer them. What must follow the post
    // of this edge gets the round's end handed along.
    fireCollectEdge(edge ? null : neighbours, round);
    return round;
  }

  /// Cold-start callback — the mycelium replacement for the report „first
  /// collection pass" to the rotation gate of the app (`cleona_service.dart`),
  /// whose only reporter drops away with the old seam. Fires ONCE, at the
  /// first round with at least one neighbour that ENDS: every holder it
  /// asked is done — answered (0 pieces and „nothing there" count),
  /// unreachable, or silent after one request for what is missing (§8.2 —
  /// every round ends). An earlier round still running does not keep the
  /// gate shut for a later one that ends first. It
  /// waits alone and holds nothing up. NOT on „no neighbour" — for that the
  /// app has its fallback hour, and otherwise the gate would open at cold
  /// start almost always after milliseconds, without anyone having been
  /// asked (S385-E1-WIDERLEGUNG 6). Not on a failed request.
  set onFirstCollection(void Function()? f) => _onFirst[this] = f;

  /// Does not throw. `null` means: the request failed, not finished.
  /// [ask] carries the pairs: the holder only hands out against evidence
  /// signed by the day key (S391) or the invitation key (proposal E).
  /// [answered]: [i] is added once a holder answered this question to the end.
  /// [under]: [ask] is (part of) [i]'s own day values (`ownAsk`, "an own")
  /// or its previous ones while their 7 days run (`previousAsk`, "a
  /// previous"); `null` for every other question.
  /// [onEnd]: learns how each conversation ended ([CollectMoveUp.ended]).
  Future<int?> _collectFor(List<Question> ask, List<Neighbour> neighbours,
      Identity i, BoxWay way, [Set<Identity>? answered, String? under, HolderEnd? onEnd]) async {
    // DOES NOT THROW. This method is called from edges whose result
    // nobody awaits (`unawaited`); a throw from here would be an
    // unhandled asynchronous error and would end the process. The
    // promise therefore belongs here and not in every caller — a
    // protective coat that everyone has to put on themselves will at some point be
    // forgotten. Nothing is swallowed: the reason goes into the report.
    try {
      // Deliberately via the same entrance as a packet from the wire: a
      // collected piece IS a packet, it just took a detour — flagged as
      // collected (proposal E), and fed the moment it arrives (§8.2).
      final pieces = await postBoxDeposit.collect(
          ask: ask,
          withWhom: neighbours,
          way: way,
          onPiece: (piece, holder) => _fedFor(i, piece, holder, under),
          onEnd: onEnd);
      if (answered != null && holdersAnswered(pieces) > 0) answered.add(i);
      return pieces.length;
    } on Object catch (e) {
      report('collect failed: $e');
      return null;
    }
  }

  /// The piece answered [i]'s question: what none of the identities opens
  /// may be parked for [i] (D-40, `parked.dart`). Does not throw: it runs
  /// inside the collector's takeover, which acknowledges the piece next —
  /// `false` (it could not be fed, or the application did not take it,
  /// §8.2 "collection ends", D-152) leaves it with its holder.
  ///
  /// [under]: under an own day value — or a previous one while its 7 days
  /// run (§8.2) — an enrolment request of a further device may lie
  /// (§14.6.1 step 2, S449 K-1 b). Sealed with the words, it has no
  /// kind byte — fed, its random first byte would pick the dispatch — so
  /// the application's test ([enrolRequestPieceOf]) sees it first, in the
  /// same call; what the test does not take is fed exactly as before.
  bool _fedFor(Identity i, Uint8List piece, Neighbour holder, String? under) {
    // §13.0, D-40: a question can still run when the identity is held. What
    // arrives then is another device's post: not taken, not acknowledged.
    if (postHeld(i)) {
      report('collect: a piece of ${piece.length} B for the held identity '
          '${i.identifierHex.substring(0, 8)} stays with its holder (§13.0)');
      return false;
    }
    if (under != null && _enrolRequestTaken(i, piece, under)) return true;
    collectingFor = i;
    try {
      final taken = feedCollectedTaken(piece, holder);
      collectPieceTraced(this, piece, holder, taken); // S469 M-SM3-2
      return taken;
    } on Object catch (e) {
      report('collect: a collected piece could not be fed: $e');
      return false;
    } finally {
      collectingFor = null;
    }
  }

  /// Whether the application took [piece] as an enrolment request of [i]
  /// (`parked.dart` [EnrolRequestPiece]). Without a test, or when the test
  /// throws, `false`: the piece goes on as before.
  bool _enrolRequestTaken(Identity i, Uint8List piece, String under) {
    final test = enrolRequestPieceOf(i);
    if (test == null) return false;
    try {
      if (!test(piece)) return false;
    } on Object catch (e) {
      report('collect: the enrolment test threw ($e) — the piece is fed');
      return false;
    }
    report('enrolment: request of ${piece.length} B collected under $under '
        'day value — taken, not fed (§14.6.1 step 2)');
    return true;
  }
}

// [NodeCompartment] and [NodeCollectQueue.lastHeard] stand in
// `node_collect_queue.dart` (line budget, S398).

/// The not yet fired cold-start callback per node — see
/// [NodePostBox.onFirstCollection]. Next to the node instead of in it:
/// `node.dart` is at the line budget.
final Expando<void Function()> _onFirst =
    Expando<void Function()>('onFirstFetch');

/// What an owner registered with [NodePostBox.collectAlso], per node.
final _collectAlso = Expando<Map<Object, List<Neighbour> Function()>>();
