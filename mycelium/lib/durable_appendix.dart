/// The appendix of a moderation object — what an object carries beside its
/// attestations, outside its signed part (v4_2 §16.5 box "registration":
/// "first generation // in a renewal only: generation 0 whole, with its
/// attestations, outside the signature"; §16.3 "Name FCFS": "a renewed
/// entry carries that entry whole with its attestations, outside its signed
/// part"). S444 K1 (plan `S444-PLAN-ANSCHLUSS-MODERATION.md` S1).
///
/// **What the transport knows of it:** bytes, at most
/// [kDurableAppendixAtMost]. Their content — for a registration renewal its
/// generation 0 with the attestations it keeps, for a renewed directory
/// entry the first entry of the name with its attestations — is the
/// application's ([DurableAppendix]); identifier, hash and proof of work stay
/// those of the signed object, as with the attestations.
///
/// **Where it travels:** only in the moderation channel, only inside the
/// attestation envelope of a deposit (`0x90`) and of the object a holder
/// hands out for a fetch (`0x92` → `0x93`); the envelope's first count byte
/// carries [kAppendixFlag] then (`durable_attestation.dart`). Inside a cover
/// packet (`0x06`) an object travels without it, as without attestations: a
/// holder that took it from the cover stream fetches it once more while it
/// lacks two witness keys (§16.0), and that fetch brings the appendix.
///
/// **Older 4.2 versions:** 4.2.8 and 4.2.9 never meet an envelope — they
/// hold channels 1 and 2 only (`mycelium/wire/current.txt`, the `0x99`
/// line); channels 1 and 2 carry no envelope and no appendix.
library;

import 'dart:typed_data';

import 'package:mycelium/durable_attestation.dart';
import 'package:mycelium/durable_stock.dart';
import 'package:mycelium/kinds.dart' as kinds;

/// The largest appendix an envelope carries: a directory entry of the
/// largest form (`directory_entry.dart`: name 100 B, description 1000 B,
/// 16 admins, 5 keepers, reading material) with four attestations stays
/// well below it; it fits the 2 B length of the envelope.
const int kDurableAppendixAtMost = 8192;

/// Bit of the envelope's first count byte: "an appendix follows the
/// attestations" — `length (2, BE) | appendix`. The count itself is at most
/// [kAttestationsCarriedAtMost], so the bit is free. Assigned in `kinds.dart`.
const int kAppendixFlag = kinds.kBitAppendixFollows;

/// mycelium: what the transport needs of a stock whose objects carry an
/// appendix. Optional, like [DurableAttesting]; a stock without it sends no
/// appendix and takes none.
abstract interface class DurableAppendix {
  /// The appendix [id] carries, or `null` — handed out with the object and
  /// sent with a deposit of it.
  Uint8List? appendixOf(DurableId id);

  /// The appendix met with [id] on a fetch or a deposit, after the stock
  /// kept the object (or held it before) and before the attestations met
  /// with it ([DurableAttesting.meet]); unchecked — the stock checks it.
  void appendixMet(DurableId id, Uint8List appendix);
}

DurableAppendix? durableAppendixOf(DurableStock stock) =>
    stock is DurableAppendix ? stock as DurableAppendix : null;

/// What came with an object of [id] the stock did not reject, on a fetch
/// or a deposit: first the appendix, then the attestations (§16.0, §16.5).
/// Nothing for a channel without attestations.
void durableMeet(DurableStock stock, DurableId id,
    List<DurableAttestation> attestations, Uint8List? appendix) {
  if (!durableCarriesAttestations(id.channel)) return;
  if (appendix != null) durableAppendixOf(stock)?.appendixMet(id, appendix);
  durableAttestingOf(stock)?.meet(id, attestations);
}
