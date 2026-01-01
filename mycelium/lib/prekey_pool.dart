/// The one-time prekey pool of ONE identity: the own stock — the batches
/// this side issued, with their secrets — and the record access both halves
/// of the pool share (V4.2 §4.6 "Construction." items 1–3, "Cost."; §4.3
/// "PQ cadence"; §4.5.3 area `prekeys`). The batches held of peers stand in
/// `prekey_stock.dart` ([PrekeyPool.held]). S447 U-0, package P4.
///
/// ── WHAT IS KEPT, AND WHEN IT GOES ─────────────────────────────────────
/// - A batch is stored BEFORE its public part is handed out ([issue]): a
///   batch sent and then lost in a restart would be sealed against and
///   never opened (§4.6 "The issuer stores a batch before it sends").
/// - `sk_i` goes once the opened message has been handed to the application
///   and stored ([handedOver], item 3); with it every `ss_n` derived for it
///   from a capsule (§4.3), and the batch's ML-KEM secret with the last key.
/// - What is left goes 15 days after issue, and so do the marks against a
///   second copy — when the stock is read or written ([recordOf]), never by
///   a timer (item 3; CLAUDE.md rule 5).
/// - A batch of a round other than the identity's current one goes, too
///   (§14.3 lock-out, §13.5.1): raising the round discards the own stock.
///
/// The stored form of an own batch stands in `prekey_own_batch.dart`.
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/crypto/prekey_kem.dart'
    show OneTimeCandidate;
import 'package:cleona/core/crypto/secure_memory.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/prekey_batch.dart';
import 'package:mycelium/prekey_kept.dart';
import 'package:mycelium/prekey_own_batch.dart';
import 'package:mycelium/prekey_stock.dart';
import 'package:mycelium/prekey_store.dart';
export 'package:mycelium/prekey_own_batch.dart';

/// A batch is issued below B/2 unused keys (§4.6 item 1).
const int kPrekeyRefillBelow = kPrekeyBatchKeys ~/ 2;

/// At most two batches per pair are outstanding (§4.6 item 1).
const int kPrekeyOutstandingMax = 2;

/// A key is sealed against only while its batch is less than 7 days old
/// (§4.6 item 3, counted in UTC days of issue).
const int kPrekeyUseDays = 7;

/// Unused keys go 15 days after issue (§4.6 item 3).
const int kPrekeyKeepDays = 15;

/// The marks against a second copy are kept 15 days (§4.6).
const Duration kPrekeyMarkKeep = Duration(days: kPrekeyKeepDays);

/// The UTC day of [now] — the unit of a batch's day of issue.
int prekeyDay(DateTime now) =>
    now.toUtc().millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;

/// A key of the own stock whose selector matched — with the pair it
/// belongs to, for [PrekeyPool.handedOver].
typedef PrekeyMatch = ({String pair, OneTimeCandidate key});

/// What the shared stock of several own devices (§14.3,
/// `prekey_shared_stock.dart`) hears from the pool. Each call comes after
/// the store holds the change ([peerTaken], [peerRefused]: before it does),
/// and before the caller goes on.
abstract interface class PrekeyPoolEvents {
  /// An own batch was issued to [pair] (stored, not sent yet).
  void issued(String pair, PrekeyBatchId id);

  /// Own key [position] of batch [id] was consumed by the envelope with
  /// [envelopeHash] ([PrekeyPool.handedOver]; §14.3 "Consumption").
  void consumed(String pair, PrekeyBatchId id, int position, Uint8List envelopeHash);

  /// A capsule for own batch [id] was taken in — before its acknowledgement.
  void capsule(String pair, PrekeyBatchId id, Uint8List capsule);

  /// A batch of the peer [pair] was taken in from the peer itself.
  void peerTaken(String pair, PrekeyBatchId id);

  /// [batch] of a higher round came from the peer [pair] itself and was
  /// refused (§4.6): not held here, but the other own devices must learn that
  /// the keys of the lower round are gone (§9.3).
  void peerRefused(String pair, PrekeyBatch batch);

  /// Whether own batch [id] has reached every other own device — a batch
  /// rides to its peer only then (§14.3 "before the batch leaves").
  bool placed(String pair, PrekeyBatchId id);
}

/// The one-time prekeys of ONE identity over its [store].
class PrekeyPool implements PrekeyCandidates {
  /// The store, watched: every writer reaches the records through this
  /// field, so every write reaches what [_kept] holds (`prekey_kept.dart`).
  final WatchedPrekeyStore store;
  final void Function(String)? report;

  /// The candidates and marks in memory (§4.6 item 2, S457 GC-10).
  late final PrekeyKept _kept = PrekeyKept(this);

  /// The batches held of peers (`prekey_stock.dart`).
  late final PrekeyStock held = PrekeyStock(this);

  /// The shared stock of §14.3, where one is wired; `null`: nothing is told.
  PrekeyPoolEvents? events;

  /// Whether own batch [id] of [pair] may leave (see [PrekeyPoolEvents]).
  bool ownPlaced(String pair, PrekeyBatchId id) => events?.placed(pair, id) ?? true;

  /// A store already watched (another pool over it) stays as it is, so
  /// both pools see each other's writes.
  PrekeyPool(PrekeyStore store, {this.report})
      : store = store is WatchedPrekeyStore ? store : WatchedPrekeyStore(store);

  static final _sodium = SodiumFFI();

  /// The record of [pair] as it stands at [now]: what has expired is
  /// removed and the record written back — the deletion "when the stock is
  /// read or written" of §4.6 item 3. `null` if nothing is kept.
  PrekeyRecord? recordOf(String pair, DateTime now) {
    final r = store.load(pair);
    if (r == null) return null;
    final today = prekeyDay(now);
    final round = store.round();
    final own = <Uint8List>[];
    for (final b in r.own) {
      final o = PrekeyOwnBatch.fromBytes(b);
      final keep = o != null &&
          o.batch.round == round &&
          today - o.batch.day < kPrekeyKeepDays &&
          o.unused > 0;
      o?.erase();
      if (keep) own.add(b);
    }
    final opened = [
      for (final m in r.opened)
        if (now.difference(m.at) < kPrekeyMarkKeep) m
    ];
    final heldNow = PrekeyStock.prune(r.held, today);
    if (own.length == r.own.length &&
        opened.length == r.opened.length &&
        heldNow == null) {
      return r;
    }
    final out = PrekeyRecord(own: own, held: heldNow ?? r.held, opened: opened);
    store.put(pair, out);
    report?.call('prekeys: ${_short(pair)}… expired entries removed '
        '(own ${r.own.length}→${own.length}, marks ${r.opened.length}→'
        '${opened.length})');
    return out.isEmpty ? null : out;
  }

  /// Every pair's record read once — the deletion of item 3 for pairs
  /// nothing else touches. Called when the mailbox starts.
  void sweep({DateTime? now}) {
    for (final p in store.pairs()) {
      recordOf(p, now ?? DateTime.now());
    }
  }

  /// The pair has ended (§15.9, §4.3 group pair): its record goes.
  void drop(String pair) {
    store.drop(pair);
    report?.call('prekeys: record of ${_short(pair)}… dropped — the pair ended'); // S451 6b
  }

  /// The own batches issued to [pair], decoded — the caller zeroes them
  /// with [PrekeyOwnBatch.erase] when done.
  List<PrekeyOwnBatch> own(String pair, {DateTime? now}) => [
        for (final b in recordOf(pair, now ?? DateTime.now())?.own ?? const [])
          PrekeyOwnBatch.fromBytes(b)!
      ];

  /// Whether [pair] is due a batch (§4.6 item 1), with fewer than
  /// [kPrekeyOutstandingMax] batches it can still seal against: by this
  /// side's own count, fewer than [kPrekeyRefillBelow] unused keys in them;
  /// or [stage3] — the peer sealed to it on stage 3 — and none of them is
  /// unconfirmed (an unconfirmed one rides again, "never a new one"). Whether
  /// the peer reads batches is the caller's.
  bool issueDue(String pair, {DateTime? now, bool stage3 = false}) {
    now ??= DateTime.now();
    return _due(own(pair, now: now), prekeyDay(now), stage3);
  }

  /// [issueDue] over the decoded batches [mine]; zeroes them.
  bool _due(List<PrekeyOwnBatch> mine, int today, bool stage3) {
    var outstanding = 0, unused = 0, unconfirmed = false;
    for (final o in mine) {
      if (today - o.batch.day < kPrekeyUseDays) {
        outstanding++;
        unused += o.unused;
        unconfirmed |= !o.confirmed;
      }
      o.erase();
    }
    return outstanding < kPrekeyOutstandingMax &&
        (unused < kPrekeyRefillBelow || (stage3 && !unconfirmed));
  }

  /// Mints a batch for [pair], STORES it, and returns its public part — or
  /// `null` if the pair is not due one ([issueDue], [stage3] as there). Its
  /// first index is random and a multiple of 16: no counter to keep, and two
  /// own devices that issue at the same moment (§14.3) do not meet.
  PrekeyBatch? issue(String pair, {DateTime? now, bool stage3 = false}) {
    now ??= DateTime.now();
    final r = recordOf(pair, now); // read once: each read decrypts and decodes
    final mine = [for (final b in r?.own ?? const <Uint8List>[]) PrekeyOwnBatch.fromBytes(b)!];
    final taken = {for (final o in mine) o.batch.first};
    if (!_due(mine, prekeyDay(now), stage3)) return null;
    int first;
    do {
      first = ByteData.sublistView(_sodium.randomBytes(4)).getUint32(0) & ~0xF;
    } while (taken.contains(first));
    final watch = Stopwatch()..start(); // P11, O-14: minting time, log only
    final x = [for (var i = 0; i < kPrekeyBatchKeys; i++) _sodium.generateX25519KeyPair()];
    final k = (OqsFFI()..init()).mlKemKeypair();
    final minted = PrekeyOwnBatch(
        PrekeyBatch(
            round: store.round(),
            first: first,
            day: prekeyDay(now),
            keys: [for (final p in x) p.publicKey],
            mlKemPk: k.publicKey),
        mlKemSk: k.secretKey,
        secrets: [for (final p in x) p.secretKey]);
    final mintedIn = watch.elapsed;
    watch.reset();
    store.put(
        pair,
        PrekeyRecord(
            own: [...?r?.own, minted.toBytes()],
            held: r?.held ?? const [],
            opened: r?.opened ?? const []));
    minted.erase();
    report?.call('prekeys: batch issued to ${_short(pair)}… '
        '(round ${minted.batch.round}, day ${minted.batch.day}; '
        'minted in ${_ms(mintedIn)} ms, stored in ${_ms(watch.elapsed)} ms)');
    events?.issued(pair, minted.batch.id);
    return minted.batch;
  }

  /// Marks the own batch [id] of [pair] confirmed (§4.6 "confirmed"): by
  /// the acknowledgement of an envelope that carried it, or by an envelope
  /// sealed against one of its keys ([handedOver] does that itself).
  void ownConfirmed(String pair, PrekeyBatchId id, {DateTime? now}) =>
      _ownChange(pair, now ?? DateTime.now(), (o) {
        if (o.batch.id != id || o.confirmed) return false;
        return o.confirmed = true;
      });

  /// The keys of the own stock to try (P2 interface, §4.6 "Which
  /// candidates"): every key still held, of [pair] or of every pair. Public
  /// parts only, kept in memory and followed per written pair (GC-10, GC-11).
  @override
  Iterable<PrekeyCandidate> prekeyCandidates({String? pair, DateTime? now}) =>
      _kept.candidates(pair: pair, now: now ?? DateTime.now());

  /// What opens an envelope against the candidate [c] (§4.6 item 2): the
  /// selector named it among [prekeyCandidates]. COPIES of `sk`, the
  /// batch's ML-KEM secret and the `ss_n` of every capsule taken in — the
  /// caller zeroes them once the opening is done; `null` once `sk` is gone.
  /// Read from the store — only the record of the pair [c] came from.
  PrekeyMatch? secretOf(PrekeyCandidate c, {String? pair, DateTime? now}) {
    now ??= DateTime.now();
    PrekeyMatch? out;
    final only = pair ?? _kept.pairOf(c);
    for (final p in only == null ? store.pairs() : {only}) {
      for (final o in own(p, now: now)) {
        final i = c.index - o.batch.first;
        if (out == null &&
            o.batch.id == c.batch.id &&
            i >= 0 &&
            i < kPrekeyBatchKeys &&
            _equal(o.batch.keys[i], c.publicKey)) {
          if (o.secrets[i] case final sk?) {
            out = (
              pair: p,
              key: OneTimeCandidate(
                  index: c.index,
                  batchFirstIndex: o.batch.first,
                  publicKey: o.batch.keys[i],
                  secretKey: Uint8List.fromList(sk),
                  batchMlKemSecretKey:
                      o.mlKemSk == null ? null : Uint8List.fromList(o.mlKemSk!),
                  keySecrets: [
                    for (final k in o.capsules)
                      if (k.keySecrets[i] case final s?) Uint8List.fromList(s)
                  ])
            );
          }
        }
        o.erase();
      }
    }
    return out;
  }

  /// The envelope opened against own key [index] of [pair] has been handed
  /// to the application and stored (§4.6 item 3): ONE write takes in the
  /// carried [capsule] with its [capsuleKeySecrets] (form 3, P1
  /// `PrekeyOpened.capsuleKeySecrets`), deletes `sk_index` with its `ss_n`,
  /// confirms the batch and leaves the mark against a second copy. Call it
  /// before the acknowledgement leaves: the acknowledgement ends the
  /// capsule's ride (§4.3). [capsuleKeySecrets] are zeroed here.
  /// [withheld]: the display mark of that acknowledgement, kept in the mark.
  void handedOver(String pair, int index,
      {required Uint8List envelopeHash,
      required Uint8List identifier,
      Uint8List? capsule,
      Map<int, Uint8List>? capsuleKeySecrets,
      DateTime? now, bool? withheld}) {
    now ??= DateTime.now();
    final hash = capsule == null ? null : _sodium.sha256(capsule);
    ({PrekeyBatchId id, int position, bool capsule})? done;
    _ownChange(pair, now, (o) {
      final p = index - o.batch.first;
      if (p < 0 || p >= kPrekeyBatchKeys || o.secrets[p] == null) return false;
      var added = false;
      if (hash != null &&
          capsuleKeySecrets != null &&
          !o.capsules.any((c) => _equal(c.hash, hash))) {
        o.capsules.add(PrekeyCapsuleTaken(hash, [
          for (var i = 0; i < kPrekeyBatchKeys; i++)
            o.secrets[i] == null || capsuleKeySecrets[o.batch.first + i] == null
                ? null
                : Uint8List.fromList(capsuleKeySecrets[o.batch.first + i]!)
        ]));
        added = true;
      }
      o.delete(p);
      o.confirmed = true;
      done = (id: o.batch.id, position: p, capsule: added);
      return true;
    }, marks: [PrekeyOpened(envelopeHash, identifier, now, withheld)]);
    if (capsuleKeySecrets != null) {
      SecureMemory.zeroAll(capsuleKeySecrets.values.toList());
    }
    // §14.3 "Capsules", "Consumption": told after the write, before the
    // acknowledgement leaves.
    if (done case final d?) {
      if (d.capsule) events?.capsule(pair, d.id, capsule!);
      events?.consumed(pair, d.id, d.position, envelopeHash);
    }
  }

  /// Applies [change] to the own batches of [pair] (the shared stock,
  /// `prekey_shared_stock.dart`) and leaves [marks]: ONE write if any changed
  /// or a mark is left; a batch without keys goes. Returns whether one changed.
  bool ownApply(String pair, bool Function(PrekeyOwnBatch) change,
      {DateTime? now, List<PrekeyOpened> marks = const []}) {
    var any = false;
    _ownChange(pair, now ?? DateTime.now(), (o) => change(o) && (any = true), marks: marks);
    return any;
  }

  /// The mark of an envelope opened earlier with this [envelopeHash]
  /// (§4.6 "A second copy") and the pair whose record holds it, or `null`.
  /// [pair] — arrived under that pair's code; `null` — every pair. A mark
  /// of 15 days and older does not count. Kept in memory (GC-10).
  PrekeyMarkOf? copyOf(Uint8List envelopeHash, {String? pair, DateTime? now}) =>
      _kept.copyOf(envelopeHash, pair: pair, now: now ?? DateTime.now());

  /// Applies [change] to the own batches of [pair] and writes ONE record
  /// if any changed or [marks] are to be left. A batch without keys goes.
  void _ownChange(String pair, DateTime now, bool Function(PrekeyOwnBatch) change,
      {List<PrekeyOpened> marks = const []}) {
    final r = recordOf(pair, now);
    var changed = false;
    final own = <Uint8List>[];
    for (final b in r?.own ?? const <Uint8List>[]) {
      final o = PrekeyOwnBatch.fromBytes(b)!;
      if (change(o)) {
        changed = true;
        if (o.unused > 0) own.add(o.toBytes());
      } else {
        own.add(b);
      }
      o.erase();
    }
    if (!changed && marks.isEmpty) return;
    store.put(
        pair,
        PrekeyRecord(
            own: own,
            held: r?.held ?? const [],
            opened: [...?r?.opened, ...marks]));
  }
}

bool _equal(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

String _short(String pair) => pair.length > 8 ? pair.substring(0, 8) : pair;

String _ms(Duration d) => (d.inMicroseconds / 1000).toStringAsFixed(1);
