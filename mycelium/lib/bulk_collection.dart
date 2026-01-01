/// One open collection of lane 3 (§9.4 "Lane 3, collection") — what the
/// announcement says about the transfer, and how far the recipient is.
///
/// Its own file since S401: `bulk_collect.dart` is at its line budget. It
/// lives in memory only. That a collection is open stands in the store of
/// its identity (the layer above), never on the delivery layer's disk; the
/// stripes already complete stand in that identity's folder
/// (`bulk_disk.dart`).
library;

import 'dart:math' show min;
import 'dart:typed_data';

import 'package:mycelium/bulk_piece.dart';
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/media.dart'
    show kBlock, kPiecesPerStripe, kStripeWidth, stripeNumber;

typedef OnBulkObject = void Function(Uint8List tag, Uint8List object);
typedef OnBulkFailure = void Function(Uint8List tag, String reason);

/// How far a collection got, of all stripes — for the transfer phase of the
/// app. [held] is the pieces kept so far, counted in stripes of seven
/// ([BulkCollection.usable] ~/ 7, S437 N-05), not the complete stripes
/// only: pieces of one transfer arrive spread over many stripes, and a count
/// of complete stripes stood at 32 of 314 while 1775 of 2198 pieces were
/// there (Android field log, 20.11.2026).
typedef OnBulkProgress = void Function(Uint8List tag, int held, int stripes);

/// How a round goes on ([BulkCollection.roundNext]): it is still open; ask
/// again at once; failed, every holder answered to the end; or no new stripe
/// while a holder does not answer — the collection stays open.
enum RoundNext { wait, again, incomplete, stalled }

class BulkCollection {
  /// The identifier `HKDF(K_T, "bulk/tag")` and the key the pieces open
  /// under, `HKDF(K_T, "bulk/seal")` (§9.4 "The transfer key").
  final Uint8List tag;
  final Uint8List seal;

  /// Length and SHA-256 of the object, as announced.
  final int length;
  final Uint8List sha256;

  /// When the announcement came: `TTL_media` runs from there (§9.4
  /// "Holding time"), also across a restart.
  final DateTime started;

  /// The holders the announcement names, at most eleven.
  final List<CardAddress> holders;

  final int stripes;

  /// Stripe -> piece number -> opened block.
  final Map<int, Map<int, Uint8List>> per = {};

  /// Holders that answered "nothing here" / ended their pass, this round.
  final Set<String> nothing = {};
  final Set<String> ended = {};

  /// Complete stripes not yet written to disk.
  final Set<int> unsaved = {};
  final Map<String, int> fromHolder = {};
  final DateTime began = DateTime.now();
  int complete = 0;

  /// Pieces kept that count toward their stripe — at most seven per stripe,
  /// all stripes. `usable ~/ 7` is what [progress] reports.
  int usable = 0;
  int roundStart = 0;
  int rounds = 0;
  int received = 0;
  int decile = 0;
  OnBulkObject? onObject;
  OnBulkFailure? onFailure;
  OnBulkProgress? progress;

  /// Holders whose address failed (§11.3a) since the last edge of §8.2:
  /// asked again at the next one, and back at once when they answer late.
  final Set<String> silent = {};

  /// Called when the collection stands still because a holder does not
  /// answer ([RoundNext.stalled]); the collection stays open.
  OnBulkFailure? onStalled;

  /// That was reported for these [holders]; the next edges ask once each
  /// instead of repeating the rounds towards the holders that answer.
  bool stalled = false;

  BulkCollection({
    required Uint8List transferKey,
    required this.length,
    required this.sha256,
    required this.started,
    required List<CardAddress> holders,
  })  : holders = List.of(holders),
        tag = bulkTag(transferKey),
        seal = bulkSealKey(transferKey),
        stripes = stripeNumber(length);

  String get short => tagHex(tag).substring(0, 8);

  /// The holders a round asks: all named ones but the [silent].
  List<CardAddress> get asking =>
      [for (final h in holders) if (!silent.contains('$h')) h];

  /// Whether one of [nodes] is a holder the announcement names.
  bool names(List<CardAddress> nodes) =>
      nodes.any((n) => holders.any((h) => h.equal(n)));

  /// A holder list that came while the collection is open (§9.3 "the
  /// recipient collects from the new and the earlier holders") takes the
  /// place of the old one, and its rounds start anew — also where it names
  /// the same addresses: they may hold what the sender placed again.
  void holdersNow(List<CardAddress> named) {
    holders
      ..clear()
      ..addAll(named);
    rounds = 0;
    stalled = false;
  }

  /// What follows on an end of pass, a "nothing here" or a failed address
  /// (§9.4 "Lane 3, collection"); counts the round when it is over. A
  /// round is over when every holder ended it or is [silent] — and at least
  /// one ended it: where nobody answers, the next edge asks.
  RoundNext roundNext(int roundsAtMost) {
    if (!holders.any((h) => ended.contains('$h')) ||
        !holders.every((h) => ended.contains('$h') || silent.contains('$h'))) {
      return RoundNext.wait;
    }
    final grew = complete > roundStart;
    if (stalled && silent.isNotEmpty && !grew) return RoundNext.wait;
    rounds = grew ? 0 : rounds + 1;
    if (rounds < roundsAtMost) return RoundNext.again;
    return silent.isEmpty ? RoundNext.incomplete : RoundNext.stalled;
  }

  /// Takes [pieces] opened elsewhere (disk, a fallen-back stream); `true`
  /// if every stripe is then complete. [save]: complete stripes of it still
  /// have to be written to disk.
  bool take(Map<int, Map<int, Uint8List>> pieces, {required bool save}) {
    for (final e in pieces.entries) {
      if (e.key < 0 || e.key >= stripes) continue;
      final there = per[e.key] ??= {};
      if (there.length >= kStripeWidth) continue;
      for (final b in e.value.entries) {
        if (there.length >= kStripeWidth) break;
        if (b.key < 0 || b.key >= kPiecesPerStripe || b.value.length != kBlock) {
          continue;
        }
        there[b.key] ??= Uint8List.fromList(b.value);
      }
      if (there.length == kStripeWidth) {
        complete++;
        if (save) unsaved.add(e.key);
      }
    }
    if (recount()) progress?.call(tag, usable ~/ kStripeWidth, stripes);
    return complete == stripes;
  }

  /// Counts [usable] anew from [per] (after pieces were taken from disk or
  /// a seed); `true` if it grew.
  bool recount() {
    final before = usable;
    usable = per.values.fold(0, (a, m) => a + min(m.length, kStripeWidth));
    return usable > before;
  }
}
