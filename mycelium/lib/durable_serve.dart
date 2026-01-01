/// The holder's side of the durable-object class — what a node answers to
/// `0x90`, `0x92`, `0x95` and `0x97` (v4_2 §16.0, §16.7, §11.5). S407 SK-1.
///
/// Every answer is an answer to exactly one request; nothing here sends on
/// its own or keeps a clock. A node that holds a channel answers for it; a
/// node that holds no channel ([DurableStock.heldChannels] empty — a 4.2
/// phone before D-126; since then every device holds, §16.7)
/// names nothing, holds nothing, and therefore answers a deposit with `0x94`
/// and stays silent to the questions it is never asked (§16.0: only a node
/// that named an identifier or answered such a question is asked).
///
/// **Hand-out.** A fetch is answered with fresh fountain blocks of random
/// seed (rateless, as the update holder does, `update_holder.dart`): as many
/// as the object still needs by the fetching node's own count, plus a
/// margin for the coding overhead of small objects, in batches of
/// [kSendBatch] with one event-loop turn between them (§11.1).
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/fountain/fountain_block.dart';
import 'package:cleona/core/fountain/fountain_encoder.dart';
import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/durable_appendix.dart';
import 'package:mycelium/durable_attestation.dart';
import 'package:mycelium/durable_fetch.dart' show DurableSend, nodeKey;
import 'package:mycelium/durable_packets.dart';
import 'package:mycelium/durable_proof.dart';
import 'package:mycelium/durable_stock.dart';
import 'package:mycelium/durable_trace.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/post_box_proof_of_work.dart' show kProofOfWorkLength;
import 'package:mycelium/send_batch.dart';

/// Blocks beyond what the object needs: a quarter of its source blocks and
/// two more — LT coding of a few blocks needs that overhead. An object of
/// one source block is not coded: every block is the object (degree 1,
/// `degree_distribution.dart`). It gets one block more, against the loss of
/// a single packet — question and two blocks, the "≈ 3 packets" of §5.6.
int durableBlocksFor(int sourceBlocks, int received) {
  if (sourceBlocks == 1) return 2;
  final missing = sourceBlocks - received;
  return (missing < 0 ? 0 : missing) + (sourceBlocks + 3) ~/ 4 + 2;
}

/// The state root as `0x95` carries it: the application's root if it is
/// 32 B, otherwise its SHA-256 — the comparison only needs both sides to do
/// the same.
Uint8List stateRootOf(DurableStock stock, int channel) {
  final r = stock.stateRoot(channel);
  return r.length == kStateRootBytes ? r : SodiumFFI().sha256(r);
}

class DurableServe {
  final DurableStock stock;
  final DurableSend send;
  final void Function(String) report;
  final Random _random = Random.secure();

  /// Diagnostics.
  int depositsKept = 0;
  int piecesOut = 0;
  int stockAnswers = 0;

  DurableServe(this.stock, this.send, this.report);

  bool _holds(int channel) => stock.heldChannels().contains(channel);

  /// `0x90` — answered `0x91` (kept or already held) or `0x94` (not
  /// held here: no such channel, no valid proof of work, or refused by the
  /// application). An object above [kDurableObjectAtMost] is answered
  /// `0x94` as well (§16.7 "a limit", D-123 (10)) — silence would make the
  /// author's device count this holder as incapable (`durable_ask.dart`).
  ///
  /// In the moderation channel the object comes in its attestation envelope
  /// (`durable_attestation.dart`): the proof and the identifier are those of
  /// the signed object; the holder takes the attestations it lacks and
  /// answers with its own attestation, `0x99` in place of `0x91` (§16.0 "A
  /// deposit"), when its stock attests ([DurableAttesting]).
  void deposit(Uint8List p, CardAddress from) {
    final raw = depositRead(p);
    if (raw == null) return _oversize(p, from);
    final enveloped = durableCarriesAttestations(raw.channel) && _holds(raw.channel);
    final env = enveloped ? attestationEnvelopeRead(raw.object) : null;
    final d = (channel: raw.channel, proof: raw.proof, object: env?.object ?? raw.object);
    final id = DurableId.of(d.channel, d.object);
    bool kept;
    String why;
    if (!_holds(d.channel)) {
      kept = false;
      why = 'channel not held';
    } else if (enveloped && env == null) {
      kept = false;
      why = 'no readable attestation envelope';
    } else if (!durableProofCarries(d.channel, d.object, d.proof)) {
      kept = false; // §16.7: no valid proof of work, no deposit
      why = 'no valid proof';
      report('Durable: deposit from ${nodeKey(from)} without a valid proof');
    } else if (stock.isHeldOrRejected(id)) {
      kept = stock.object(id) != null;
      why = kept ? 'held before' : 'known and not held whole';
    } else {
      kept = stock.offer(d.channel, d.object, fromNode: nodeKey(from)) ==
          DurableVerdict.kept;
      why = kept ? 'kept' : 'refused by the application';
      if (kept) depositsKept++;
    }
    durableTraceDepositIn(report, id, from, d.object.length,
        kept: kept, why: why);
    final mine =
        kept && env != null ? _attest(id, env.attestations, env.appendix) : null;
    unawaited(send(
        mine != null
            ? attestedPacket(d.channel, mine)
            : kept
                ? depositedPacket(d.channel, id.hash)
                : notHeldPacket(id),
        from));
  }

  /// The appendix and the attestations a deposit brought, then this
  /// holder's own attestation (§16.0, §16.5).
  DurableAttestation? _attest(
      DurableId id, List<DurableAttestation> brought, Uint8List? appendix) {
    durableMeet(stock, id, brought, appendix);
    return durableAttestingOf(stock)?.attest(id);
  }

  /// A `0x90` [depositRead] did not take: above the limit → `0x94`, one
  /// line; anything else (malformed) stays unanswered as before.
  void _oversize(Uint8List p, CardAddress from) {
    final id = depositOversizeRead(p);
    if (id == null) return;
    report('Durable: deposit from ${nodeKey(from)} refused — object of '
        '${p.length - 2 - kProofOfWorkLength} B above $kDurableObjectAtMost B, '
        'answered 0x94');
    unawaited(send(notHeldPacket(id), from));
  }

  /// `0x92` — fountain blocks of the object, or `0x94`. In the moderation
  /// channel the object goes out with the attestations this holder keeps
  /// (§16.0: "A holder hands an object out with the attestations it keeps
  /// whenever the object is fetched"), and with its appendix, if it has one
  /// (§16.5 renewal, §16.3 name origin; `durable_appendix.dart`).
  Future<void> fetch(Uint8List p, CardAddress from) async {
    if (p[0] == kinds.kDurableOpenFetch) return _openPart(p, from);
    final f = fetchRead(p);
    if (f == null) return;
    final object = _holds(f.id.channel) ? stock.object(f.id) : null;
    if (object == null || object.isEmpty) {
      unawaited(send(notHeldPacket(f.id), from));
      return;
    }
    final enc = FountainEncoder(
        objectId: Uint8List.fromList(
            f.id.hash.sublist(0, kFountainObjectIdBytes)),
        data: durableCarriesAttestations(f.id.channel)
            ? attestationEnvelope(
                durableAttestingOf(stock)?.attestationsOf(f.id) ?? const [],
                object,
                appendix: durableAppendixOf(stock)?.appendixOf(f.id))
            : object);
    final count = durableBlocksFor(enc.sourceBlocks, f.received ?? 0);
    for (var sent = 0; sent < count; sent++) {
      if (sent > 0 && sent % kSendBatch == 0) await Future<void>(() {});
      unawaited(send(
          durablePiecePacket(enc.blockAt(_random.nextInt(1 << 32))), from));
      piecesOut++;
    }
  }

  /// `0x9A` — one `0x9B` with the open part, or `0x94` (S448 P2b, §16.0 "The
  /// recovery channel"). Silent for a channel this node does not hold, as a
  /// 4.2.8/4.2.9 node is silent to the unknown kind (no branch for it in its
  /// `DurableNode.receive`).
  void _openPart(Uint8List p, CardAddress from) {
    final id = openFetchRead(p);
    if (id == null || !_holds(id.channel)) return;
    final open = durableOpenPartOf(stock)?.openPartOf(id);
    unawaited(send(
        open == null || open.isEmpty || open.length > kOpenPartAtMost
            ? notHeldPacket(id)
            : openPartPacket(id, open),
        from));
  }

  /// `0x95` — "same" when the roots agree, otherwise the identifiers whose
  /// age is at most T. Silent for a channel this node does not hold.
  void stockAsk(Uint8List p, CardAddress from) {
    final a = stockAskRead(p);
    if (a == null || !_holds(a.channel)) return;
    stockAnswers++;
    final own = stateRootOf(stock, a.channel);
    final same = _equal(own, a.root);
    final ids = same
        ? null
        : stock.held(a.channel,
            sinceHours: a.sinceHours == kSinceBeginning ? null : a.sinceHours);
    durableTraceStockServe(report, a.channel, from, own, a.root, // S462 VR-6
        same: same, stock: stock);
    unawaited(send(stockAnswerPacket(a.channel, ids), from));
  }

  /// `0x97` — the head of the group, or "unknown". Silent for a channel
  /// this node does not hold.
  void fingerprint(Uint8List p, CardAddress from) {
    final a = fingerprintAskRead(p);
    if (a == null || !_holds(a.channel)) return;
    final head = stock.headFor(a.channel, a.fingerprint);
    unawaited(send(
        fingerprintAnswerPacket(a.channel, a.random,
            head != null && head.length <= kDurableObjectAtMost ? head : null),
        from));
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
