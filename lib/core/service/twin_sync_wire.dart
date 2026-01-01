// The wire of twin synchronisation — ONE derivation site.
//
// ── WHY THIS IS A FILE OF ITS OWN ───────────────────────────────────────
//
// The `TwinSyncEnvelope` was assembled by hand in two places in `cleona_service.dart`
// (`_sendTwinSync` and `_sendTwinAnnounce`), and
// the question "is this type unknown?" would have had to be answered in a third one with a
// typed-in field number. Both are private
// places of a 13 000-line class and thus not checkable from outside —
// the same reasoning with which `shortPairLabel` was pulled out of `delivery_routing.dart`:
// "a private method of `CleonaService` would
// not be checkable — and this line was wrong because nobody checked
// it."
library;

import 'dart:typed_data';

import 'package:fixnum/fixnum.dart';
import 'package:mycelium/mailbox_own_signal.dart' show ownWhereRead;

import 'package:cleona/generated/proto/app_payloads.pb.dart' as proto;

/// Die Feldnummer von `TwinSyncEnvelope.sync_type` (`app_payloads.proto`).
const int kTwinSyncTypeFieldNumber = 4;

/// Builds the twin envelope. Only derivation site.
///
/// [deliveryId] is only read by a [proto.TwinSyncType.DELIVERY_MIRROR]
/// envelope: the 8-byte delivery identifier of the delivery that carried
/// the mirrored frame, so the twin checks and keeps it in the same
/// `received_ids` table (§20.2) as the device that received it first.
/// `null` (every other type) writes the field not at all.
///
/// [keyProof] is only read by a [proto.TwinSyncType.DELIVERY_MIRROR] of a
/// contact's key rotation: the key signature its envelope bore
/// (`mycelium/lib/envelope_key_signature.dart`, `keyProofOf`).
///
/// [where]: the sending device's fixed neighbours and segment addresses in
/// the delivery layer's wire form (`ownWhereWire`) — §14.7 "Every own-line
/// deposit carries, sealed, the depositing device's fixed neighbours and its
/// segment addresses" (D-46). Every sender on the own line passes them; an
/// empty list is not written. Its `node` is the node identifier of the
/// current run (D-169, field 9), written when it has 16 bytes.
Uint8List buildTwinSyncEnvelope({
  required Uint8List syncId,
  required Uint8List deviceId,
  required int timestampMs,
  required proto.TwinSyncType syncType,
  required Uint8List payload,
  Uint8List? deliveryId,
  Uint8List? keyProof,
  ({Uint8List neighbours, Uint8List segment, Uint8List node})? where,
}) {
  final envelope = proto.TwinSyncEnvelope()
    ..syncId = syncId
    ..deviceId = deviceId
    ..timestamp = Int64(timestampMs)
    ..syncType = syncType
    ..payload = payload;
  if (deliveryId != null) {
    envelope.deliveryId = deliveryId;
  }
  if (keyProof != null) envelope.keyProof = keyProof;
  if (where != null) {
    if (_listed(where.neighbours)) envelope.neighbours = where.neighbours;
    if (_listed(where.segment)) envelope.segmentAddresses = where.segment;
    // §14.7 (D-169): the node identifier of the current run (16 B).
    if (where.node.length == 16) envelope.node = where.node;
  }
  return Uint8List.fromList(envelope.writeToBuffer());
}

/// A wire list that names at least one address.
bool _listed(Uint8List wire) => ownWhereRead(wire).isNotEmpty;

/// Did the envelope carry a type that THIS version does not know?
///
/// ── MEASURED, NOT ASSUMED (2026-08-30) ──────────────────────────────────
///
/// protobuf 4.2.0 puts an unknown enum value into `unknownFields` and
/// leaves the FIELD UNSET (`lib/src/protobuf/coded_buffer.dart:74-83`).
/// The generated getter then returns the zero value of the enum — and that is
/// `CONTACT_ADDED` here. Probe against a hand-built envelope with
/// `sync_type = 17`:
///
///     syncType (getter)        = CONTACT_ADDED
///     syncType.value           = 0
///     hasSyncType()            = false
///     unknownFields[4] varints = [17]
///
/// A `switch` over `syncType` therefore interprets an unknown type as
/// CONTACT_ADDED and reads its payload as contact JSON. That does
/// not crash, but "not crashing" is not "skipping".
///
/// `hasSyncType()` is NOT usable as a distinction: proto3 does not serialise the
/// zero value at all, a real `CONTACT_ADDED` likewise arrives with
/// `hasSyncType() == false` (shown in the same probe). The only
/// place where the unknown value still stands is `unknownFields`.
bool twinSyncTypeIsUnknown(proto.TwinSyncEnvelope envelope) =>
    envelope.unknownFields.hasField(kTwinSyncTypeFieldNumber);

/// The raw, unknown type value — for the log, so that an operator
/// sees WHAT was skipped, not only THAT.
String? rawUnknownTwinSyncType(proto.TwinSyncEnvelope envelope) => envelope
    .unknownFields
    .getField(kTwinSyncTypeFieldNumber)
    ?.varints
    .join(',');
