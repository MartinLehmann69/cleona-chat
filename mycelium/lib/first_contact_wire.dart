/// The request (2) on the wire — built by the joiner, read by the issuer
/// (V4.2 §15.5, §15.5.1; proposal E, owner approval 28.09.2026).
///
/// ```
/// type 1 | random value 8 | counter 8 | time window 4 (u32 LE) | envelope
/// ```
///
/// The time window is the Unix time in minutes divided by ten — the one the
/// proof of work was computed for. Until proposal E it was not in the packet:
/// the issuer tried the current and the previous window, and a request that
/// had rested in a post box for more than ten minutes was discarded silently.
/// Now the issuer READS it and accepts it while it lies within the retention
/// of the post box ([ProofOfWork.windowAccepted]) — still one hash per
/// standing code, at most ten.
///
/// The window also anchors the day keys of (2) and (3): the first of the 31
/// belongs to the UTC day of this window (`first_contact_pair.dart`).
///
/// A separate file because `first_contact.dart` and
/// `first_contact_invitation.dart` stand at the line budget of 400; both
/// sides need these few lines, and one codec for both is one place.
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/card.dart';
import 'package:mycelium/envelope.dart';
import 'package:mycelium/envelope_prekey.dart' show EnvelopeFormIdentity, envelopeFormStage3;
import 'package:mycelium/first_contact.dart' show Join;
import 'package:mycelium/first_contact_pair.dart';
import 'package:mycelium/first_contact_prekey.dart' show firstContactRequestBatch;
import 'package:mycelium/introduction.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/proof_of_work.dart';

/// Both sides reach the one-time prekeys of first contact through here.
export 'package:mycelium/first_contact_prekey.dart'
    show firstContactUnseal, firstContactRequestRead, firstContactAnswerSeal, firstContactAcceptanceRead;

/// The request (2), the decline (3) and the receipt (4) are sealed on stage 3
/// (S449 RC-1/RC-3): each may reach a side that has ended the pair.
export 'package:mycelium/envelope_prekey.dart' show envelopeFormStage3;

/// Length of the visible proof header before the envelope in packet (2):
/// random value (8 B) + counter (8 B) + time window (4 B). The type byte
/// before it does not count here.
const int proofOfWorkHeaderLength = ProofOfWork.randomValueLength + 8 + 4;

/// The UTC day a time window belongs to.
int dayOfWindow(int window) => window * ProofOfWork.windowSeconds ~/ 86400;

/// The visible header of a request: random value, counter, time window —
/// or `null` if [packet] is too short for it.
({Uint8List randomValue, int counter, int window})? requestHeaderRead(
    Uint8List packet) {
  if (packet.length < 1 + proofOfWorkHeaderLength) return null;
  final d = ByteData.sublistView(packet);
  return (
    randomValue: Uint8List.fromList(
        Uint8List.sublistView(packet, 1, 1 + ProofOfWork.randomValueLength)),
    counter: d.getUint64(1 + ProofOfWork.randomValueLength, Endian.little),
    window: d.getUint32(1 + ProofOfWork.randomValueLength + 8, Endian.little),
  );
}

/// The proof of work of a request (2), computed ahead for its [window].
typedef RequestProof = ({int window, Uint8List randomValue, int counter});

/// The proof for [card]'s request (2) in an isolate of its own, as the
/// deposit's (`post_box_proof_of_work.dart`): at the card's difficulty (20)
/// it took 13.2 s on the Windows lab machine, and computed on the event loop
/// it stopped IPC, cover stream and ladder for that long (S427-NT-1). It
/// depends only on the card and the window, not on the counterpart, so it
/// can be computed before the join starts. If the isolate fails, the
/// computation happens here.
Future<RequestProof> requestProofOfWork(Card card) async {
  final w = ProofOfWork.windowNow();
  (Uint8List, int) r;
  try {
    r = await Isolate.run(() {
      SodiumFFI();
      return ProofOfWork.generate(card.code, card.difficulty, timeWindow: w);
    });
  } on Object catch (e) {
    if (e is ProofOfWorkAborted) rethrow;
    r = ProofOfWork.generate(card.code, card.difficulty, timeWindow: w);
  }
  if (_proofSlower > Duration.zero) await Future<void>.delayed(_proofSlower);
  return (window: w, randomValue: r.$1, counter: r.$2);
}

/// Tests only (S459 INVR-1, `smoke_join_slow_proof.dart`): every proof of a
/// request (2) takes [d] longer — a slow machine (13.2 s on the Windows lab
/// machine) made deterministic, beyond the answer budget of the plea (0).
void requestProofSlowerForTests(Duration d) => _proofSlower = d;
Duration _proofSlower = Duration.zero;

/// Starts [b] with its proof computed off the event loop
/// ([requestProofOfWork]), then [then]. A `cleona:2:` line sends the request
/// (2) at once, so it starts once the proof is there; the QR/NFC round trip
/// sends the plea (0) now — it carries no proof — and only the request (2)
/// waits for it (S427 V-3: the plea had waited 8–16 s for a proof it does
/// not need). Should the computation fail, (2) computes as before.
///
/// Its attempts and duration are reported (S459 INVR-M2): attempts per
/// millisecond is the hash rate, which tells a long random search from a
/// machine short of computing time.
void joinStartProven(Join b, void Function() then) {
  final watch = Stopwatch()..start();
  final proof = requestProofOfWork(b.card)
    ..then((p) => b.report?.call('proof of work of the request (2) ready: '
            '${p.counter + 1} attempts at difficulty ${b.card.difficulty} '
            'in ${watch.elapsedMilliseconds} ms'),
        onError: (Object e) => b.report?.call('proof of work of the request '
            '(2) failed after ${watch.elapsedMilliseconds} ms: $e'))
      .ignore();
  if (b.lineBundle == null) {
    b.start(null, proof);
    then();
    return;
  }
  unawaited(proof
      .then((p) => b.start(p), onError: (Object _) => b.start())
      .whenComplete(then));
}

/// Builds the request (2) of [me] to [counterpart] for [card]: proof of work
/// for the card's code and difficulty in [window] (default: now) — or the
/// [proof] computed ahead for that window — then the sealed payload — code,
/// [answerCode], the own fixed [neighbour], the own day keys from the
/// window's day on, the [introduction].
Uint8List requestBuild({
  required Card card,
  required PostBox me,
  required Address counterpart,
  required Uint8List answerCode,
  required CardAddress? neighbour,
  required Introduction? introduction,
  required int window,
  RequestProof? proof,
}) {
  final (randomValue, counter) = proof != null && proof.window == window
      ? (proof.randomValue, proof.counter)
      : ProofOfWork.generate(card.code, card.difficulty, timeWindow: window);
  // A distress answer carries the pair secret (§13.4.3, [requestPairSecret])
  // and is sealed in form 2 against the call's own key pair: it is a first
  // contact, whatever one-time prekeys the pair showed before (§13.4.4 4).
  final pairSecret = requestPairSecret[card];
  // U-0 P7: a prekey batch where the line shows `.p` (`first_contact_prekey.dart`).
  final content = firstContactRequestBatch(me, card, counterpart, requestContentBuild(
      card.code, answerCode, neighbour, dayKeysBuild(me, dayOfWindow(window)), introduction,
      pairSecret: pairSecret,
      parts: pairSecret == null ? null : requestParts[card])); // D-161
  final envelope = Envelope.seal(
      plaintext: content,
      recipient: counterpart,
      sender: me,
      // Never against a one-time prekey: the issuer may have ended the pair
      // and dropped its stock (S449 RC-1, `envelopeFormStage3`).
      form: pairSecret == null
          ? envelopeFormStage3(me, counterpart)
          : const EnvelopeFormIdentity());
  final b = Uint8List(1 + proofOfWorkHeaderLength + envelope.length);
  b[0] = kinds.kRequest;
  b.setRange(1, 1 + ProofOfWork.randomValueLength, randomValue);
  final d = ByteData.sublistView(b);
  d.setUint64(1 + ProofOfWork.randomValueLength, counter, Endian.little);
  d.setUint32(1 + ProofOfWork.randomValueLength + 8, window, Endian.little);
  b.setRange(1 + proofOfWorkHeaderLength, b.length, envelope);
  return b;
}

/// Byte-wise comparison. Needed by both sides, therefore not private.
bool bytesEqual(Uint8List x, Uint8List y) {
  if (x.length != y.length) return false;
  for (var i = 0; i < x.length; i++) {
    if (x[i] != y[i]) return false;
  }
  return true;
}
