/// What a pair holds of the renewal of its pair secret (V4.2 §4.3 "Renewal of
/// the pair secret", §4.5.4 "The pair secret is renewed", §14.4; D-161, Rule B)
/// — the state and its bytes in memory. What is done with it:
/// `mailbox_pair_renewal.dart`.
///
/// ── PER PAIR (a contact or a group pair) ────────────────────────────────
///
///  * the OWN part last drawn with the number of its rotation (the links of
///    the own chain), whether it is in effect — it takes effect only toward a
///    peer that has shown the bit for signed key changes (§4.3 "Within 4.2") —
///    and whether the peer has shown it;
///  * the PEER's part with its number, once taken from a signed envelope;
///  * during a switch, the previous pair secrets — for codes and nothing else
///    (§4.3 "The switch, bounded by an event"), at most [kPreviousAtMost] —
///    and the previous own part, the one the peer holds until it shows the
///    new one: the recovery bundle carries the part, not the secret (§13.3.2).
///
/// ── LAYOUT (a trailing field of the contact, `memory_contact.dart`, and of
/// the group-pair store, `memory_group_pair.dart`) ─────────────────────────
/// ```
/// own number 1 | own part 32 (only with number > 0)
/// | flags 1 (0x01 in effect, 0x02 shown, 0x04 previous own part follows)
/// | peer number 1 | peer part 32 (only with number > 0)
/// | previous count 1 | previous pair secrets 32 each
/// | previous own number 1 | previous own part 32 (only with flag 0x04 and
///   number > 0)
/// ```
/// A pair without renewal has no such field: its record is byte for byte that
/// of 4.2.8/4.2.9, and a file of theirs reads as "no renewal".
library;

import 'dart:typed_data';

import 'package:mycelium/memory_invitation.dart' show MemoryError, Reader;
import 'package:mycelium/pair.dart' show kRenewalPartBytes;

/// V4.2 §4.3 "The switch" holds exactly "the previous pair secret" — the one
/// in effect before the switch began, for codes and nothing else. A second
/// renewal of either side inside the switch adds none: what the peer tags
/// under a pair secret this side no longer takes is discarded without
/// acknowledgement and sent again once the peer holds the part (no loss).
/// For a group pair that is one value per seed it sends under, so the stored
/// list is bounded by the seeds, at most this many.
const int kPreviousAtMost = 255;

/// The renewal state of one pair. Mutable: the mailbox changes it in place and
/// writes the store it lies in.
class PairRenewal {
  /// The number of the own part (links of the own chain at its rotation); 0: none.
  int ownNumber;
  Uint8List? ownPart;

  /// The own part counts in `K_AB` (the peer has shown the bit, §4.3 "Within 4.2").
  bool ownInEffect;

  /// The peer has shown the own part in effect (§4.3 "Handing over").
  bool ownShown;

  /// The peer's part with its number; 0: none taken.
  int peerNumber;
  Uint8List? peerPart;

  /// The previous pair secrets during a switch — codes only (§4.3).
  final List<Uint8List> previous;

  /// The own part the peer held before the one now pending, with its number
  /// (0 / `null`: none) — set when a part takes effect, read only for the
  /// recovery bundle (§13.3.2 "during a switch the previous own part").
  int previousOwnNumber;
  Uint8List? previousOwnPart;

  PairRenewal({
    this.ownNumber = 0,
    this.ownPart,
    this.ownInEffect = false,
    this.ownShown = false,
    this.peerNumber = 0,
    this.peerPart,
    List<Uint8List>? previous,
    this.previousOwnNumber = 0,
    this.previousOwnPart,
  }) : previous = previous ?? [];

  /// The own part in effect becomes the previous one — called right before
  /// a new own part takes effect (`pairRenew`, `pairBitShown`).
  void previousOwnNote() {
    if (ownPending) return; // the peer still holds the one noted before
    previousOwnNumber = ownEffective == null ? 0 : ownNumber;
    previousOwnPart = ownEffective == null ? null : Uint8List.fromList(ownPart!);
  }

  /// The own part as it enters `K_AB`, or `null`.
  Uint8List? get ownEffective => ownInEffect ? ownPart : null;

  /// The own part travels to the peer: in effect and not shown yet.
  bool get ownPending => ownInEffect && ownPart != null && !ownShown;

  /// Nothing held — the field is then not written.
  bool get isEmpty =>
      ownPart == null && peerPart == null && previous.isEmpty;

  /// [before] (the pair secret in effect until now, one per seed) becomes THE
  /// previous one — only when no switch holds one already (§4.3: exactly one
  /// previous pair secret, the one before the switch).
  void previousAdd(Iterable<Uint8List> before) {
    if (previous.isNotEmpty) return;
    for (final k in before) {
      if (previous.any((p) => _same(p, k))) continue;
      if (previous.length < kPreviousAtMost) previous.add(Uint8List.fromList(k));
    }
  }
}

/// Writes [r] in the layout of the file header.
void pairRenewalWrite(BytesBuilder b, PairRenewal r) {
  final own = r.ownPart, peer = r.peerPart;
  final previousOwn = r.previousOwnPart;
  final withPrevious = r.ownPending;
  b.addByte(own == null ? 0 : r.ownNumber);
  if (own != null) b.add(own);
  b.addByte((r.ownInEffect ? 1 : 0) |
      (r.ownShown ? 2 : 0) |
      (withPrevious ? 4 : 0));
  b.addByte(peer == null ? 0 : r.peerNumber);
  if (peer != null) b.add(peer);
  b.addByte(r.previous.length);
  for (final k in r.previous) {
    b.add(k);
  }
  if (!withPrevious) return;
  b.addByte(previousOwn == null ? 0 : r.previousOwnNumber);
  if (previousOwn != null) b.add(previousOwn);
}

/// Counterpart to [pairRenewalWrite]; throws [MemoryError] on a form error.
PairRenewal pairRenewalRead(Reader l) {
  final ownNumber = l.byte();
  final own = ownNumber == 0 ? null : l.bytes(kRenewalPartBytes);
  final flags = l.byte();
  if (flags > 7) throw MemoryError('renewal: invalid flags $flags');
  final peerNumber = l.byte();
  final peer = peerNumber == 0 ? null : l.bytes(kRenewalPartBytes);
  final n = l.byte();
  if (n > kPreviousAtMost) throw MemoryError('renewal: $n previous pair secrets');
  final previous = [for (var i = 0; i < n; i++) l.bytes(32)];
  final previousOwnNumber = flags & 4 == 0 ? 0 : l.byte();
  return PairRenewal(
    ownNumber: ownNumber,
    ownPart: own,
    ownInEffect: flags & 1 != 0,
    ownShown: flags & 2 != 0,
    peerNumber: peerNumber,
    peerPart: peer,
    previous: previous,
    previousOwnNumber: previousOwnNumber,
    previousOwnPart:
        previousOwnNumber == 0 ? null : l.bytes(kRenewalPartBytes),
  );
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}
