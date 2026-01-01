/// The recovery bundle in the post box (V4.2 §13.3; finding B-1, owner
/// approval S398: E1-b, E2-a, E3-a, E5-a, E6-a).
///
/// mycelium carries the bytes and knows neither the seed nor what they say:
/// the application seals the bundle (`bundle_key`, §13.3.3) and supplies the
/// box key per UTC day (`recovery_key(i)`, E3-a). Here stands WHERE it lies,
/// WHEN it is renewed and HOW it is looked for:
///
///  * **Where (E1-b).** One deposit (E6-a) — split on the wire like any
///    packet (§11.2), no lane of its own — with three holders: the own fixed
///    neighbours first (contacts' devices, §5.2: the ones a recovering device
///    reaches by reading such a contact's card again), then the own
///    neighbours by rank (§8.2, `post_box_holders.dart`).
///  * **When (E2-a).** At a collection edge (§8.2, `node_collect_edge.dart`),
///    if the last deposit is [kBundleRenewAfter] old or older. No timer
///    (§5.4): a device that meets no edge for [kBundleLife] lets it lapse,
///    and [BundleBox.lastDeposit] is what the interface shows (§13.3.4).
///  * **How it is found.** ONE question with the values of today and the six
///    days before (the retention of §8.2, [bundleAsk]) — at every collection
///    edge while the application says this is the recovery case
///    ([BundleBox.seeking]), and with the addresses of any card read
///    ([BundleBox.seek] with `withWhom`). A holder hands it out only against
///    the proof with that day's box key and deletes it on the collector's
///    receipt (E5-a); the device lays a fresh one once it has taken it over.
///
/// While [BundleBox.seeking] nothing is laid: a device that has not found its
/// bundle yet would lay an emptier, newer one over it (§13.3.2 "time of
/// deposit — the newest of several copies wins").
///
/// **Before a renewal (§13.3.4 "A retired device removes the identity",
/// D-103).** The box first reads the values of the days since its own last
/// deposit, from the day after it ([renewAsk]), and leaves what it finds with
/// its holders; the application decides ([BundleBox.retiredBy]) whether a
/// bundle among them continues this device's keys along the rotation chain.
/// Then the box is retired: it lays nothing and asks nothing any more. One
/// question per renewal, no packet of its own; a holder without anything
/// answers `0x34` (§13.7). A device with siblings is never retired by a key
/// change one of them made (D-107): the application says `behind`, the box
/// lays nothing, asks again once its own collection round has ended (which
/// brings the key package, §14.7 Type 16), and is held until released.
///
/// **At the start and a network change (§13.6, owner S449 E-14).** The same
/// reading once, the day of the own last deposit included
/// ([BundleBox.lockReadDue]): a device locked out on that day learns it as
/// soon as it is online. Only `retired` counts there; nothing is laid.
///
/// **For 7 days after a takeover (§13.3.4 "At a rotation").** The recovering
/// device names the former fixed neighbours of the taken-over bundle first
/// among the holders of its own deposits ([BundleBox.alsoNamed]) — there the
/// previous device asks before its renewal.
///
/// Idle: nothing. A [BundleBox] sends only from an edge or a call.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_collect_edge.dart';
import 'package:mycelium/node_first_contact_box.dart';
import 'package:mycelium/node_post_box.dart' show NodePostBox;
import 'package:mycelium/pair.dart' show dayValue, utcDay;
import 'package:mycelium/post_box_deposit.dart' show Neighbour;
import 'package:mycelium/recovery_bundle_ask.dart';
import 'package:mycelium/recovery_bundle_reach.dart';
import 'package:mycelium/recovery_bundle_read.dart';

export 'package:mycelium/recovery_bundle_ask.dart';

/// The recovery bundle of ONE identity, at the node of its mailbox
/// (`Mailbox.node`).
class BundleBox {
  final Node node;
  final BoxKeyFor keyFor;

  /// The log — decides nothing.
  final void Function(String)? report;

  /// The sealed bundle as of now, or `null`: nothing to lay.
  final Uint8List? Function() sealed;

  /// The clock — the UTC day of a value and the age of the last deposit.
  final DateTime Function() now;

  /// A deposit that was placed (§8.2): when, and with how many receipts.
  final void Function(DateTime at, int holders)? onDeposited;

  /// What a search brought — sealed bundles, opened by the application.
  final void Function(List<Uint8List> found)? onFound;

  /// Before a renewal: what the question of [renewAsk] found, sealed, and
  /// whether the own collection round of that edge has ended. `retired`: the
  /// box lays nothing any more (§13.3.4). `behind` (D-107): asked again once
  /// that round has ended; still `behind` then, the box is [held]. `null`: no
  /// check (the box renews as before D-103).
  final BundleFinding Function(List<Uint8List> found, bool afterRound)?
      retiredBy;

  /// Holders named FIRST at a deposit, before the own fixed neighbours —
  /// the former fixed neighbours for 7 days after a takeover (§13.3.4).
  final List<CardAddress> Function()? alsoNamed;

  /// The application's reason to renew at this edge outside the 3-day
  /// cadence (§13.3.4: a bundle format newer than that of the last deposit
  /// lays the bundle at once). Read at every edge.
  final bool Function()? renewNow;

  /// Set once [retiredBy] said so: nothing is laid or asked any more.
  bool retired = false;

  /// Set when [retiredBy] said `behind` after the own round (D-107): nothing
  /// is laid or asked until [release] — the application releases the box
  /// once the device's keys caught up.
  bool held = false;

  /// The device's keys caught up with its sibling's (§14.7 Type 16): the box
  /// renews again from its next edge.
  void release() => held = false;

  /// When the last deposit was placed (§8.2), `null`: none known. One that
  /// ended NOT placed changes nothing here.
  DateTime? lastDeposit;

  /// How many holders acknowledged the placed one.
  int lastHolders;

  /// The recovery case (§13.0): look for the bundle at every edge, lay none.
  bool seeking = false;

  /// While seeking: read the bundle, do not delete it at its holder — a
  /// fresh install that has not decided yet may find a LIVING device's
  /// bundle (§13.0, D-40). `false` in the recovery case (E5-a: deleted on
  /// the receipt, a fresh one is laid after the takeover).
  bool readOnly = false;

  /// Diagnostics: deposits and searches this box started.
  int deposits = 0;
  int seeks = 0;

  /// §13.6 (owner S449 E-14): the start (the attachment) and every network
  /// change (§8.2) read ONCE the days since the own last deposit, its day
  /// included ([renewAsk] `ownDay`) — a device locked out meanwhile learns
  /// it as soon as it is online. Stays due until that question went out.
  bool lockReadDue = true;

  /// EDGE network change (§8.2): read once more, at the next edge.
  void networkChanged() => lockReadDue = true;

  bool _attached = false;
  bool _depositRuns = false;
  late final BundleReach reach = BundleReach(node);

  BundleBox(
    this.node, {
    required this.keyFor,
    required this.sealed,
    this.report,
    this.now = DateTime.now,
    this.onDeposited,
    this.onFound,
    this.retiredBy,
    this.alsoNamed,
    this.renewNow,
    this.lastDeposit,
    this.lastHolders = 0,
  });

  /// From now on at every collection edge of the node. Once. This is the edge
  /// "start" of this box: the host's start collection ran before it ([lockReadDue]).
  void attach() {
    if (_attached) return;
    _attached = true;
    node.addCollectEdge(_edge);
    reach.listen(_reachableShown);
    if (seeking) {
      lockReadDue = false; // the recovery case: no deposit of its own to read
    } else if (!_renewDue) {
      unawaited(bundleLockedOutRead(this, null));
    }
  }

  /// The FIRST deposit of an identity set up on a running node (§14.6.1).
  void firstDeposit() {
    if (_attached && !seeking && !retired && !held && lastDeposit == null &&
        node.collectNeighbours.isNotEmpty) { unawaited(_renew(null)); }
  }

  /// Due, the renewal's own question reads the own day as well ([_mayLay]).
  bool get _renewDue =>
      bundleRenewDue(lastDeposit, now()) || (renewNow?.call() ?? false);

  /// EDGE §13.3.4 "When a reachable holder appears" (D-167,
  /// `recovery_bundle_reach.dart`); a running deposit is judged at its end.
  void _reachableShown() {
    if (!_attached || retired || held || seeking || _running != null) return;
    if (!reach.lacking) return;
    reach.lacking = false;
    _say('recovery bundle: a fixed neighbour shows evidenced reachability, the'
        ' last deposit had no holder with it — laid once more (§13.3.4, D-167)');
    unawaited(_renew(null));
  }

  /// The edge stays registered at the node (no removal there); it does
  /// nothing any more. A deposit still running ends, but no longer reports
  /// to [onDeposited]: its owner detached the box because the identity left
  /// the process or stopped (S406).
  void detach() {
    _attached = false;
    _detaches++;
  }

  int _detaches = 0;

  /// Until when the last deposit lies with its holders, or `null`.
  DateTime? get validUntil => lastDeposit?.add(kBundleLife);

  void _edge(List<Neighbour>? only, Future<int>? round) {
    if (!_attached || retired || held) return;
    if (seeking) {
      lockReadDue = false;
      unawaited(seek(withWhom: only, why: only == null ? 'a collection edge' : 'the edge "a new neighbour"'));
    } else if (_renewDue) {
      unawaited(_renew(round));
    } else if (lockReadDue) {
      unawaited(bundleLockedOutRead(this, null));
    }
  }

  bool _renewRuns = false;

  /// An edge of §8.2 found the bundle due while a deposit ran, whose holders
  /// were chosen before that edge. Answered when that deposit ends: laid
  /// once more if the bundle is still due then (§13.3.4 "Cadence: at a
  /// post-box edge"; as `MailboxOutbound._placingEnded` does for a message).
  /// No clock (§5.4): without an edge in between nothing follows.
  bool _edgeWhileRuns = false;

  /// A renewal at an edge: first the question of [renewAsk], then the
  /// deposit — unless the device is retired by what came.
  Future<void> _renew(Future<int>? round) async {
    if (_renewRuns) return;
    _renewRuns = true;
    try {
      if (!await _mayLay(round)) return;
    } finally {
      _renewRuns = false;
    }
    if (!_attached || seeking) return;
    if (_depositRuns) {
      _edgeWhileRuns = true;
    } else {
      unawaited(deposit());
    }
    // The post of this edge is fed after that bundle was built: once the
    // round has ended and brought pieces, one more is laid with them.
    unawaited(round?.then((pieces) {
      if (_attached && !seeking && !retired && pieces > 0) {
        unawaited(depositSoon());
      }
    }));
  }

  /// Reads the values since the own last deposit (they stay with their
  /// holders) and asks [retiredBy] — a second time after the own [round]
  /// when it says `behind` (D-107). `false`: retired, held, or detached
  /// meanwhile — nothing is laid. Does not throw.
  Future<bool> _mayLay(Future<int>? round) async {
    final check = retiredBy;
    final last = lastDeposit;
    final ownDay = lockReadDue; // the start or a network change: [lockReadDue]
    lockReadDue = false;
    if (check == null || last == null) return true;
    final found = await bundleRead(node, keyFor, last, now(),
        at: 'before the renewal', ownDay: ownDay, report: report);
    if (found == null && ownDay) lockReadDue = true;
    if (!_attached || retired) return false; // retired meanwhile: judged once
    if (found == null || found.isEmpty) return true;
    var finding = bundleJudged(check, found, false, report);
    if (finding == BundleFinding.behind) {
      // The pieces of the own round are fed synchronously; one turn of the
      // event loop lets what they started finish (a key package taken over).
      if (round == null) return false;
      await round;
      await Future<void>.delayed(Duration.zero);
      if (!_attached) return false;
      finding = bundleJudged(check, found, true, report);
      if (finding == BundleFinding.behind) {
        held = true;
        _say('recovery bundle: a newer bundle continues these keys and the '
            'own round brought none of them — held, nothing laid (D-107)');
        return false;
      }
    }
    if (finding == BundleFinding.none) return true;
    retired = true;
    _say('recovery bundle: a newer bundle continues these keys — this device '
        'is retired, nothing laid (§13.3.4)');
    return false;
  }

  /// Before a further device is admitted (§14.6.1 step 2, S449 K-C2): the
  /// reading question of a renewal (§13.3.4), the own day included; `true`:
  /// locked out, the request must not be taken ([bundleLockedOutRead]).
  Future<bool> lockedOutBeforeAdmission() =>
      bundleLockedOutRead(this, 'an admission');

  /// Whether the owner still holds the box ([attach] without [detach]).
  bool get attached => _attached;

  /// Lays the bundle under today's value (E1-b, E6-a). Returns how many
  /// holders acknowledged it; `0` also when nothing was laid (a deposit is
  /// running, the recovery case, retired, nothing to lay). Does not throw.
  Future<int> deposit() {
    if (_depositRuns || seeking || retired) return Future.value(0);
    final f = _deposit();
    _running = f.whenComplete(() {
      _running = null;
      final missed = _edgeWhileRuns;
      _edgeWhileRuns = false;
      // A waiting [depositSoon] lays its own, with the holders of then.
      if (missed && _again == null && _attached && !held && _renewDue) {
        unawaited(deposit());
      } else if (reach.dueAfterDeposit) {
        _reachableShown();
      }
    });
    return f;
  }

  Future<int> _deposit() async {
    final Uint8List? s;
    try {
      s = sealed();
    } on Object catch (e) {
      _say('recovery bundle: not built — $e');
      return 0;
    }
    if (s == null) return 0;
    _depositRuns = true;
    final detachesAtStart = _detaches;
    try {
      final at = now();
      final p = keyFor(utcDay(at));
      deposits++;
      final first = alsoNamed?.call() ?? const <CardAddress>[];
      final named = bundleNamed(node, first);
      reach.starts(named);
      final r = await node.depositNamed(s, dayValue(p.pk), named, way: const BoxWay.own('recovery bundle'));
      _say('recovery bundle: ${s.length} B, ${named.length - first.length} '
          'own fixed neighbour(s)'
          '${first.isEmpty ? "" : " after ${first.length} former one(s)"} '
          'named — ${r.$1 ? "placed" : "NOT placed"}, '
          '${r.$2} holder(s) acknowledged');
      // §13.3.1: three holders, placed per §8.2 (two receipts). A deposit
      // that ended NOT placed does not count: the box keeps the previous
      // one, and the next collection edge lays it again (S451 LG-1).
      if (r.$1) {
        lastDeposit = at;
        lastHolders = r.$2;
        if (reach.placed()) {
          _say('recovery bundle: no holder with evidenced reachability (§11.8a)'
              ' — laid once more when a fixed neighbour shows it (D-167)');
        }
        if (_detaches == detachesAtStart) onDeposited?.call(at, r.$2);
      }
      return r.$2;
    } finally {
      _depositRuns = false;
    }
  }

  /// A deposit NOW, outside the cadence — opening an enrolment window
  /// (§13.3.4, §14.6.1). If one is running, it may have been built before
  /// the change: exactly one more follows it, built then. Returns the
  /// receipts of the deposit that carries the change. Does not throw.
  Future<int> depositSoon() async {
    final running = _running;
    if (running == null) return deposit();
    _again ??= running.then((_) {
      _again = null;
      return deposit();
    });
    return _again!;
  }

  Future<int>? _running;
  Future<int>? _again;

  /// Asks for the bundle — [withWhom] (the holders a card names), else the
  /// holders a collection asks (own fixed neighbours first). Once every
  /// asked holder is done (§8.2: each is, after two quiet periods at the
  /// latest) everything found goes to [onFound] as ONE list — the newest of
  /// several copies wins over ALL holders (§13.3.2). Returns how many came;
  /// "none" concludes nothing (D-40). Does not throw. [why]: log only (S469 PB-48C04).
  Future<int> seek({List<Neighbour>? withWhom, String? why}) =>
      bundleSeek(this, withWhom: withWhom, why: why);

  void _say(String s) => report?.call(s);
}
