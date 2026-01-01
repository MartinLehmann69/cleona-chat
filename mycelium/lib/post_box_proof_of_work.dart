import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/address.dart';
import 'package:mycelium/proof_of_work.dart';

/// The proof of computation on the deposit (0x30) — S385, proposal holder,
/// owner decision F3: the cap of 100 per day value (until S391: per
/// identifier) is supposed to protect the RECIPIENT, not just the holder.
///
/// Without proof it cost nothing to deposit 100 packets under a foreign value;
/// the cap then threw the real post out, because with the
/// FIFO cap the attacker's packets are always the NEWEST (proposal
/// B4, measured in `smoke_holder`: 100 of 100 places then belonged
/// to the attacker). The sender stays anonymous towards the holder (V4.2
/// §4.4.3) — he cannot prove anything, but he can pay.
///
/// The building block is [ProofOfWork] (`proof_of_work.dart`, the same procedure as the
/// contact request, V4.2 §15.5.1) and NOT `ProofOfWork` from
/// `lib/core/crypto`: that one returns a V3 protobuf.
///
/// **Bound to exactly this packet.** The code of the proof is
/// `SHA-256("mycelium-deposit-2" ‖ id ‖ Tageswert ‖ Inhalt)[0:16]` (since S391
/// under the day value instead of the identifier, proposal M). A proof
/// thus carries no other id, no other value, no other
/// content; a repetition of the same packet is at the holder a duplicate
/// of the same id and occupies no second place.
///
/// **Outdated after a time window** (10 min, [ProofOfWork.windowSeconds]):
/// computing ahead in stock does not work. The holder accepts the current and the
/// previous window — a packet that was computed shortly before the change
/// would otherwise never arrive. The clock is the wall clock of both sides, as with
/// first contact (`first_contact_invitation.dart`).
///
/// Wire form, 16 B between day value and content, like the header of the request
/// (`first_contact.dart` `nachweisKopfLaenge`):
/// `Zufallswert (8) | Zaehler (u64 LE)`.

/// Leading zero bits that a 0x30 must show. Measured and justified in
/// `berichte/S385-BAU-HALTER.md`, section 8 (`bin/store_proof_probe.dart`).
const int kDifficultyDeposit = 18;

const int kProofOfWorkLength = ProofOfWork.randomValueLength + 8;

final Uint8List _kDeposit = utf8.encode('mycelium-deposit-2');
final Uint8List _kDepositId = utf8.encode('mycelium-deposit-id-1');
final Uint8List _kSendingSeed = utf8.encode('mycelium-sending-seed-1');

/// The id of a 0x30, bound to the packet instead of rolled per call (S407
/// B-18): `SHA-256("mycelium-deposit-id-1" ‖ day value ‖ content)[0:length]`.
/// The same packet left again under the same value — an edge of §8.2 sends
/// again what is neither acknowledged nor placed (§9.3, D-44) — is the same
/// deposit: a holder that holds it acknowledges it (`0x31`, §8.2 "one it
/// already holds is acknowledged") and takes no second copy. Until B-18 a
/// holder that had taken the first, unplaced deposit kept both, and the
/// collector found the request twice. A holder of 4.2.3 reads the id as
/// opaque bytes and deduplicates by it already; nothing on the wire changes.
///
/// A message is sealed anew at every sending, so for it [content] is its
/// [sendingSeed], not its bytes (S411): one message stays one entry per day
/// value (§8.2), and under another day value it is never the same id.
Uint8List depositId(Uint8List value, Uint8List content, int length) =>
    Uint8List.fromList(SodiumFFI()
        .sha256((BytesBuilder()
              ..add(_kDepositId)
              ..add(value)
              ..add(content))
            .toBytes())
        .sublist(0, length));

/// What stays the same while a message is sent again under the same keys:
/// its identifier, the sender's signing keys and the recipient's whole
/// address. An emergency key rotation of either side (§4.5.4, §9.3) changes
/// the keys and with them the seed: the copy sealed anew becomes a new entry.
/// The identifier travels only sealed, so a holder cannot connect the ids of
/// one message under two day values.
Uint8List sendingSeed(Uint8List message, Address from, Address to) =>
    SodiumFFI().sha256((BytesBuilder()
          ..add(_kSendingSeed)
          ..add(message)
          ..add(from.ed25519Pk)
          ..add(from.mlDsaPk)
          ..add(to.toBytes()))
        .toBytes());

Uint8List _code(Uint8List id, Uint8List value, Uint8List content) =>
    Uint8List.fromList(SodiumFFI()
        .sha256((BytesBuilder()
              ..add(_kDeposit)
              ..add(id)
              ..add(value)
              ..add(content))
            .toBytes())
        .sublist(0, ProofOfWork.codeLength));

/// Proofs of work for a deposit computing right now in this process (S462
/// L10-8 measurement M-1, log only — nothing reads it to decide anything).
int _running = 0;

/// See [_running]; the daemon heartbeat names it in its DRIFT line.
int get depositProofOfWorkRunning => _running;

int _micros() => DateTime.now().microsecondsSinceEpoch;

/// Computes the proof for a 0x30 and returns the 16 B wire form.
///
/// In an isolate of its own: the node carries on the same event loop
/// cover stream, ladder and calls, and a computation of a few hundred
/// milliseconds would otherwise stop everything. If the isolate fails, the computation happens
/// here — the same trade-off as `ProofOfWork.computeAsync`
/// (`lib/core/crypto/proof_of_work.dart`, „FFI loading on Android").
///
/// [report] (S462 L10-8 measurement M-1, log only): one line at the start
/// and one at the end. The end line splits the time into: `wait` (call until
/// the isolate runs), `compute` (inside the isolate, with the number of
/// hashes tried — hashes per ms show the share of a core the isolate got),
/// `back` (isolate done until this event loop takes the result — the delay
/// of the main loop at that moment).
Future<Uint8List> depositProofOfWork(
    Uint8List id, Uint8List value, Uint8List content,
    {void Function(String)? report}) async {
  final code = _code(id, value, content);
  final short =
      id.take(4).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  final calledAt = _micros();
  _running++;
  report?.call('proof of work start $short: $_running running');
  (Uint8List, int) r;
  var startedAt = calledAt, endedAt = calledAt;
  var where = 'isolate';
  try {
    try {
      final m = await Isolate.run(() {
        final s = _micros();
        SodiumFFI();
        final g = ProofOfWork.generate(code, kDifficultyDeposit);
        return (g, s, _micros());
      });
      (r, startedAt, endedAt) = m;
    } on Object catch (e) {
      if (e is ProofOfWorkAborted) rethrow;
      where = 'main loop';
      startedAt = _micros();
      r = ProofOfWork.generate(code, kDifficultyDeposit);
      endedAt = _micros();
    }
  } finally {
    _running--;
  }
  final backAt = _micros();
  report?.call('proof of work end $short ($where): $_running running, '
      'wait ${(startedAt - calledAt) ~/ 1000} ms, compute '
      '${(endedAt - startedAt) ~/ 1000} ms (${r.$2 + 1} hashes), back '
      '${(backAt - endedAt) ~/ 1000} ms');
  final header = Uint8List(kProofOfWorkLength)..setRange(0, ProofOfWork.randomValueLength, r.$1);
  ByteData.sublistView(header).setUint64(ProofOfWork.randomValueLength, r.$2, Endian.little);
  return header;
}

/// Does [header] (16 B) carry the proof for exactly this packet? One
/// SHA-256 over the content, then at most two checks.
bool depositProofOfWorkCarries(
    Uint8List id, Uint8List value, Uint8List content, Uint8List header) {
  if (header.length != kProofOfWorkLength) return false;
  final code = _code(id, value, content);
  final randomValue = header.sublist(0, ProofOfWork.randomValueLength);
  final counter = ByteData.sublistView(header)
      .getUint64(ProofOfWork.randomValueLength, Endian.little);
  final now = ProofOfWork.windowNow();
  return ProofOfWork.check(code, randomValue, counter, kDifficultyDeposit,
          timeWindow: now) ||
      ProofOfWork.check(code, randomValue, counter, kDifficultyDeposit,
          timeWindow: now - 1);
}

/// For the log of a discarded deposit only: the window, relative to the
/// holder's current one, for which [header] does carry the proof — a sender
/// whose clock runs ahead or behind shows here (`+1`, `-3`, …) — or that it
/// fits none within ±[span]. At most 2 × [span] + 1 hashes, and the holder
/// asks only for the lines it writes (`post_box_holder_answers.dart`).
String depositProofOfWorkWindow(
    Uint8List id, Uint8List value, Uint8List content, Uint8List header,
    {int span = 3}) {
  if (header.length != kProofOfWorkLength) return 'proof field of ${header.length} B';
  final code = _code(id, value, content);
  final randomValue = header.sublist(0, ProofOfWork.randomValueLength);
  final counter = ByteData.sublistView(header)
      .getUint64(ProofOfWork.randomValueLength, Endian.little);
  final now = ProofOfWork.windowNow();
  for (var d = -span; d <= span; d++) {
    if (ProofOfWork.check(code, randomValue, counter, kDifficultyDeposit,
        timeWindow: now + d)) {
      return 'proof fits window ${d > 0 ? '+' : ''}$d of ${ProofOfWork.windowSeconds} s';
    }
  }
  return 'proof fits no window within ±$span';
}
