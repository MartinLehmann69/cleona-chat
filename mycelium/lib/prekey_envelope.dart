/// The one-time prekey pool of an identity as the envelope's port (V4.2
/// §4.6 items 2 and 3, "Within 4.2"; §4.3 "PQ cadence"; S447 U-0, the
/// connection of package P4 `prekey_pool.dart` and package P5
/// `envelope_prekey.dart`). Wired per post box by the mailbox.
///
/// ── ONE MECHANISM EACH ─────────────────────────────────────────────────
/// - Candidates: the envelope computes the selector over the PUBLIC keys
///   ([PrekeyPool.prekeyCandidates]) and asks only the named ones for their
///   secrets ([PrekeyPool.secretOf], copies the opening zeroes).
/// - Sealing: a key of a batch the peer issued, from [PrekeyStock.sealKey]
///   — `ss_n` leaves the store when handed out and the sealing zeroes it.
/// - The capsule and the key's deletion: the envelope reports an opening
///   only after the pair tag or the signatures held ([prekeyOpened]); the
///   `ss_n` of a carried capsule wait here until the message is stored
///   ([stored]), then ONE record write takes the capsule in, deletes `sk_i`
///   with its `ss_n` and leaves the mark against a second copy
///   ([PrekeyPool.handedOver], §4.5.3, §4.6 item 3).
/// - The mark: written by [PrekeyPool.handedOver], read by
///   [PrekeyPool.copyOf] ([prekeyCopyOf]) — one 15-day constant, one record
///   access where expired marks go.
///
/// ── WHAT IS NOT HERE ──────────────────────────────────────────────────
/// Whether a peer reads one-time prekeys ([reads], `prekey_capability.dart`),
/// the call of [stored] once the application has the message and the
/// distribution of batches (`prekey_rider.dart`, package P6). The rider reads
/// [lastKey] — which batch, and whether its capsule, the last sealing used —
/// and hears every opening with a selector through [onOpened].
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/prekey_kem.dart' show OneTimeCandidate, PrekeyKem;
import 'package:cleona/core/crypto/secure_memory.dart';
import 'package:mycelium/envelope.dart' show Address, PostBox;
import 'package:mycelium/envelope_prekey.dart';
import 'package:mycelium/mailbox.dart' show identifierFrom;
import 'package:mycelium/prekey_batch.dart';
import 'package:mycelium/prekey_pool.dart';

/// An opened envelope whose message is not stored yet.
typedef _Pending = ({String pair, int index, Uint8List? capsule, Map<int, Uint8List>? secrets});

/// [pool] behind [EnvelopePrekeys].
class PrekeyEnvelopePort implements EnvelopePrekeys {
  final PrekeyPool pool;

  /// Whether a peer has shown it reads one-time prekeys (§4.6 "Within
  /// 4.2"). Where it says no, every envelope stays form 2.
  final bool Function(Address to) reads;

  final Map<String, _Pending> _pending = {};

  /// The key the last sealing took: the pair, its batch and whether the
  /// batch's capsule rode along (§4.3) — for the rider, which clears it.
  ({String pair, PrekeyBatchId batch, bool capsule})? lastKey;

  /// An envelope with a selector from [sender] opened; [oneTime]: against a
  /// one-time prekey (stage 1), otherwise the identity keys (stage 3);
  /// [timing] for the log (P11).
  void Function(Address sender, bool oneTime, EnvelopeSelectorTiming timing)? onOpened;

  PrekeyEnvelopePort(this.pool, {required this.reads});

  @override
  bool prekeysReadBy(Address to) => reads(to);

  @override
  EnvelopePrekeyKey? prekeySealKey(Address to) {
    final pair = identifierFrom(to);
    final k = pool.held.sealKey(pair);
    lastKey = k == null ? null : (pair: pair, batch: k.batch, capsule: k.capsule != null);
    // S451 measurement 6b (log only): which key of the peer this sealing takes.
    pool.report?.call(k == null
        ? 'prekeys: sealing to ${pair.substring(0, 8)}… on stage 3 — no usable '
            'key of it held (§4.6)'
        : 'prekeys: sealing to ${pair.substring(0, 8)}… against batch '
            '${prekeyBatchLabel(pair, k.batch)} position ${k.index - k.batch.first}'
            '${k.capsule == null ? '' : ', capsule carried'} (§4.6 stage 1)');
    return k == null ? null : (publicKey: k.publicKey, keySecret: k.keySecret, capsule: k.capsule);
  }

  @override
  Iterable<PrekeyCandidate> prekeyCandidates({String? pair}) =>
      pool.prekeyCandidates(pair: pair);

  @override
  ({OneTimeCandidate secret, String pair})? prekeySecret(PrekeyCandidate c) {
    final m = pool.secretOf(c);
    return m == null ? null : (secret: m.key, pair: m.pair);
  }

  @override
  void prekeyOpened(EnvelopePrekeyOpened o) {
    final c = o.candidate, pair = o.pair, hash = o.envelopeHash;
    onOpened?.call(o.sender, c != null, o.timing);
    if (c == null || pair == null || hash == null) {
      // Stage 3: opened under the identity keys, nothing of the pool used.
      return _zero(o.capsuleKeySecrets);
    }
    final key = _hex(hash);
    _forget(key); // a second opening of the same bytes (parking probe)
    _pending[key] = (pair: pair, index: c.index, capsule: o.capsule, secrets: o.capsuleKeySecrets);
  }

  @override
  ({String pair, Uint8List identifier})? prekeyCopyOf(Uint8List envelopeHash, {String? pair}) {
    final m = pool.copyOf(envelopeHash, pair: pair);
    return m == null ? null : (pair: m.pair, identifier: m.mark.identifier);
  }

  /// The message of the envelope with [envelopeHash], carrying
  /// [identifier], has been handed to the application and stored (§4.6
  /// item 3): the pool takes the capsule in, deletes `sk_i` and leaves the
  /// mark — before the acknowledgement leaves, whose display mark is
  /// [withheld]. False if nothing was open.
  bool stored(Uint8List envelopeHash, Uint8List identifier, {DateTime? now, bool? withheld}) {
    final p = _pending.remove(_hex(envelopeHash));
    if (p == null) return false;
    pool.handedOver(p.pair, p.index,
        envelopeHash: envelopeHash,
        identifier: identifier,
        capsule: p.capsule,
        capsuleKeySecrets: p.secrets,
        now: now,
        withheld: withheld);
    return true;
  }

  /// The opened envelope with [envelopeHash] was not delivered: its key
  /// stays (§4.6 item 3, "weaker and never a loss"), the capsule's `ss_n`
  /// are zeroed.
  void dropped(Uint8List envelopeHash) => _forget(_hex(envelopeHash));

  void _forget(String key) => _zero(_pending.remove(key)?.secrets);

  /// S451 measurement 6b — for the log only, nothing changes: for an
  /// envelope with a selector that nothing opened, the own round, every own
  /// batch still held (label, keys open, confirmed, capsules taken in) and
  /// what its selector names among the held keys and the current identity.
  String parkView(Uint8List envelope, PostBox me) {
    final now = DateTime.now();
    final own = <String>[];
    for (final p in pool.store.pairs()) {
      for (final o in pool.own(p, now: now)) {
        own.add('${prekeyBatchLabel(p, o.batch.id)} ${o.unused} open'
            '${o.confirmed ? ' confirmed' : ''} ${o.capsules.length} capsule(s)');
        o.erase();
      }
    }
    final s = envelopeSelectorOf(envelope);
    if (s == null) return 'own round ${pool.store.round()}, own: ${own.join('; ')}; no selector';
    bool names(Uint8List pk) => _hex(PrekeyKem.selector(pk, s.eph)) == _hex(s.selector);
    final hits = [
      for (final c in pool.prekeyCandidates(now: now))
        if (names(c.publicKey)) '${prekeyBatchLabel('', c.batch.id)} position ${c.index - c.batch.first}'
    ];
    return 'own round ${pool.store.round()}, own: ${own.isEmpty ? 'none' : own.join('; ')}; '
        'the selector names ${hits.isEmpty ? 'no held key' : hits.join(', ')}'
        '${names(me.address.x25519Pk) ? ', the current identity key' : ''}';
  }
}

void _zero(Map<int, Uint8List>? secrets) {
  if (secrets != null) SecureMemory.zeroAll(secrets.values.toList());
}

String _hex(Uint8List b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
