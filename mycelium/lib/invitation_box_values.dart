/// The record of a distress call at its issuer (v4_2 §13.4.2, §13.4.3;
/// D-160, S448 P3): what an invitation record carries beyond
/// `invitation.dart` when it stands for a distress call.
///
/// ── WHAT A DISTRESS RECORD IS ─────────────────────────────────────────────
///
/// "The key pair, the code and the box keys are drawn for the call as for an
/// invitation (§15.2) and kept with an invitation record of the identity for
/// the call's life" (§13.4.2). A contact answers the call with a request (2)
/// as from an out-of-band invitation (§15.1): sealed against the call's key
/// pair ([inv.Invitation.kem]), with its code and proof of work — so the
/// record is an ordinary invitation record on the wire, with three
/// differences that live here:
///
///   * SEVEN box key pairs instead of one ([DistressRecord.boxes]): a request
///     lies under `first 16 B of SHA-256(box key j)`, and the seven values
///     go in ONE question (`0x32`, at most 7 per question, §8.2) with the
///     holders the call names ([DistressRecord.holders]), at every post-box
///     edge while the call lives (`node_first_contact_box.dart`);
///   * 31 days from the issue minute, any number of redemptions
///     ([kDistressRedemptions]) — every contact may answer;
///   * outside the user's invitations ([inv.Invitation.distress]): not
///     counted against the cap of ten, not revoked by F-1 at start, not by
///     the bulk revocation, never the bundle of a request (0).
///
/// ── WHERE IT LIES ────────────────────────────────────────────────────────
///
/// On disk the record is an invitation of the OPEN kind (kind byte 1), the
/// layout 4.2.8 and 4.2.9 read (`memory_invitation.dart`, unchanged since
/// them); its key pair and first box pair go with every invitation's keys,
/// and the rest — the mark, the seven box pairs, the holders, the issue
/// minute — in a trailing section of the first-contact store
/// (`memory_first_contact.dart`). That store is read before the invitations
/// are restored and hands each record over by its code ([distressLoaded]);
/// the restore takes it back before F-1 is checked ([distressAdopt]).
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/bundle.dart'
    show invitationBoxFresh, invitationKemFresh;
import 'package:mycelium/card_address.dart'
    show CardAddress, addressRead, addressWrite;
import 'package:mycelium/memory_invitation.dart' show MemoryError, Reader;
import 'package:mycelium/memory_first_contact.dart'
    show FirstContactStore, RequestExtras;
import 'package:mycelium/memory_request.dart'
    show requestsDecode, requestsEncode;
import 'package:mycelium/distress_call.dart'
    show
        kDistressBoxKeys,
        kDistressHoldersAtMost,
        kDistressLifetimeMinutes,
        kDistressSaltBytes;
import 'package:mycelium/identity.dart' show Identity;
import 'package:mycelium/invitation.dart' as inv;
import 'package:mycelium/mailbox.dart' show Mailbox;
import 'package:mycelium/mailbox_first_contact.dart' show MailboxFirstContact;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_invitation.dart' show NodeInvitation;
import 'package:mycelium/pair.dart' show dayValue, kPairRandomLength;
import 'package:mycelium/first_contact_pair.dart'
    show givenKey, givenSecrets, givenParts, ReturnedParts, partsRead, partsWrite;
import 'package:mycelium/post_box_proof.dart' show Question;

/// A box key pair (`pk_inv`/`sk_inv`, §15.1).
typedef BoxPair = ({Uint8List pk, Uint8List sk});

/// "Any number of redemptions": the largest count the record's file layout
/// holds (u16, `memory_invitation.dart`).
const int kDistressRedemptions = 0xFFFF;

/// The record's code length — the code of §15.3.
const int kDistressRecordCode = 16;

class DistressRecord {
  /// The call's issue minute (UTC minutes since 1970) — its life is counted
  /// from it (§13.4.6).
  final int issueMinute;

  /// The seven box key pairs, in the order of the call's box keys.
  final List<BoxPair> boxes;

  /// The holders the call names — the fixed neighbours at issue (§13.4.2).
  final List<CardAddress> holders;

  /// The call's salt — a request lies under box key `j` = SHA-256(the
  /// requester's identifier ‖ salt)[0] mod 7 (§13.4.3).
  final Uint8List salt;

  /// The waiting requests read from the store, until the restore takes
  /// them ([distressAdopt]); afterwards [waiting] reads the living buffer.
  List<inv.WaitingRequest> loaded;
  List<inv.WaitingRequest> Function()? _waiting;

  /// The pair secret each request carried (§13.4.3), by [givenKey] — the
  /// map the invitation's [givenSecrets] holds; saved with the record.
  final Map<String, Uint8List> given;

  /// The renewal parts those requests carried (D-161), keyed as [given].
  final Map<String, ReturnedParts> givenRenewal = {};

  DistressRecord(this.issueMinute, List<BoxPair> boxes,
      List<CardAddress> holders,
      {required this.salt, this.loaded = const [], Map<String, Uint8List>? given})
      : given = given ?? {},
        boxes = List.unmodifiable(boxes),
        holders = List.unmodifiable(holders) {
    if (boxes.length != kDistressBoxKeys) {
      throw ArgumentError('$kDistressBoxKeys box pairs, got ${boxes.length}');
    }
    if (holders.isEmpty || holders.length > kDistressHoldersAtMost) {
      throw ArgumentError('1 to $kDistressHoldersAtMost holders, '
          'got ${holders.length}');
    }
    if (salt.length != kDistressSaltBytes) throw ArgumentError('salt');
  }

  /// The end of the call's life in Unix seconds (§13.4.6: 31 days).
  int get expiryUnixSeconds => (issueMinute + kDistressLifetimeMinutes) * 60;

  /// The seven values in one question, each proven with its box pair.
  List<Question> get question => [
        for (final b in boxes) (value: dayValue(b.pk), pair: b),
      ];

  /// The box key index a request of [who] lies under (§13.4.3).
  int valueOf(Uint8List who) =>
      SodiumFFI().sha256(Uint8List.fromList([...who, ...salt]))[0] %
      kDistressBoxKeys;

  /// The requests waiting on the record now — what the store writes.
  List<inv.WaitingRequest> get waiting => _waiting?.call() ?? loaded;
}

/// A distress record keeps 100 waiting requests per post-box value, 700 in
/// all (§13.4.3: "Seven values keep up to 700 waiting requests within the
/// bound of 100 per value (§8.2)"); an invitation keeps 20 (§15.4).
const int kDistressWaitingPerValue = 100;

/// [e]'s buffer takes the bounds of its distress record [r].
void _bufferFor(inv.Invitation e, DistressRecord r) {
  e.requests
    ..atMost = kDistressBoxKeys * kDistressWaitingPerValue
    ..perValue = kDistressWaitingPerValue
    ..valueOf = ((a) => r.valueOf(a.who.identifier));
  r._waiting = () => e.requests.all;
  givenSecrets[e] = r.given; // P5: the same map — saved, and back after a restart
  givenParts[e] = r.givenRenewal; // D-161: the same, for the renewal parts
}

final Expando<DistressRecord> _records = Expando('distressRecord');

/// The distress record of [e], `null` for an ordinary invitation.
DistressRecord? distressOf(inv.Invitation e) => _records[e];

/// Records read from a first-contact store and not yet taken back by the
/// restore of their invitation — by code (hex), random 16 B each.
final Map<String, DistressRecord> _loaded = {};

/// The first-contact store read the record of the invitation with [code].
void distressLoaded(Uint8List code, DistressRecord r) => _loaded[_hex(code)] = r;

/// At restore, before F-1 is checked: [e] takes back the record its store
/// read, if any.
void distressAdopt(inv.Invitation e) {
  final r = _loaded.remove(_hex(e.code));
  if (r == null) return;
  _records[e] = r;
  e.distress = true;
  _bufferFor(e, r);
  e.requests.adopt(r.loaded); // they stood in the store, not the memory
  r.loaded = const [];
}

/// Issues the distress record of [i] on [node] (§13.4.3): a random code, its
/// own key pair, seven box pairs, 31 days from [issueMinute], any number of
/// redemptions; [holders] are the holders the call names. It enters the
/// identity's list the way a restored invitation does — no cap, no F-1 —
/// and waits on the wire for the requests (2) that answer the call.
inv.Invitation distressRecordIssue(Node node, Identity i,
    {required int issueMinute,
    required List<CardAddress> holders,
    required Uint8List salt}) {
  final r = DistressRecord(issueMinute,
      [for (var j = 0; j < kDistressBoxKeys; j++) invitationBoxFresh()],
      holders,
      salt: salt);
  final e = inv.Invitation.outSplit(
    code: SodiumFFI().randomBytes(kDistressRecordCode),
    kind: inv.Kind.open,
    expiryUnixSeconds: r.expiryUnixSeconds,
    difficulty: inv.kDifficultySingleUse,
    atMost: kDistressRedemptions,
    accepted: 0,
    revoke: false,
  )
    ..distress = true
    ..kem = invitationKemFresh()
    ..box = r.boxes.first;
  _records[e] = r;
  _bufferFor(e, r);
  node.invitationRestore(i, e);
  return e;
}

/// The mailbox side: issue and save, read — always AS this identity.
extension MailboxDistress on Mailbox {
  /// Issues the distress record of this identity ([distressRecordIssue])
  /// and saves it: the invitation in the memory, its keys and its record
  /// in the first-contact store.
  inv.Invitation distressIssue(
      {required int issueMinute,
      required List<CardAddress> holders,
      required Uint8List salt}) {
    final e = distressRecordIssue(node, identity,
        issueMinute: issueMinute, holders: holders, salt: salt);
    firstContactStore.distress[_hex(e.code)] =
        (code: e.code, record: distressOf(e)!);
    invitationsRemember();
    return e;
  }

  /// The distress records of this identity whose call still lives.
  List<(inv.Invitation, DistressRecord)> get distressRecords =>
      distressLiving(identity).toList();
}

/// The distress records of [i] whose call still lives at [now] (Unix s).
Iterable<(inv.Invitation, DistressRecord)> distressLiving(Identity i,
    {int? now}) sync* {
  final t = now ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
  for (final e in i.invitations.all) {
    final r = distressOf(e);
    if (r != null && !e.revoke && t <= r.expiryUnixSeconds) yield (e, r);
  }
}

/// A distress record as the first-contact store keeps it, by code (hex).
typedef StoredDistress = ({Uint8List code, DistressRecord record});

/// The S448 trailing section of the first-contact store
/// (`memory_first_contact.dart`, layout in its header).
void distressSectionWrite(BytesBuilder b, Map<String, StoredDistress> all) {
  if (all.isEmpty) return;
  b.add((ByteData(2)..setUint16(0, all.length)).buffer.asUint8List());
  for (final d in all.values) {
    final r = d.record;
    b
      ..add(d.code)
      ..add((ByteData(4)..setUint32(0, r.issueMinute)).buffer.asUint8List());
    for (final p in r.boxes) {
      b
        ..add(p.pk)
        ..add(p.sk);
    }
    b.addByte(r.holders.length);
    for (final h in r.holders) {
      addressWrite(b, h);
    }
    // The waiting requests (up to 700): in pieces of at most 20, each in
    // the codec of `memory_request.dart` — none of them in the memory.
    b.add(r.salt);
    final w = r.waiting;
    final pieces = (w.length + inv.kBufferPerInvitation - 1) ~/
        inv.kBufferPerInvitation;
    b.addByte(pieces);
    for (var k = 0; k < w.length; k += inv.kBufferPerInvitation) {
      requestsEncode(b, w.sublist(k,
          k + inv.kBufferPerInvitation > w.length ? w.length : k + inv.kBufferPerInvitation));
    }
  }
  // S448 P5: the pair secret of each waiting request (§13.4.3), behind every
  // record — a file without it (P3) reads as before, with none.
  final given = [
    for (final d in all.values)
      for (final w in d.record.waiting)
        if (d.record.given[givenKey(w.who)] case final s?)
          (code: d.code, id: w.who.identifier, s: s),
  ];
  b.add((ByteData(2)..setUint16(0, given.length)).buffer.asUint8List());
  for (final g in given) {
    b
      ..add(g.code)
      ..addByte(g.id.length)
      ..add(g.id)
      ..add(g.s);
  }
  // D-161: the renewal parts behind them — a file without (P5) reads as none.
  final parts = [
    for (final d in all.values)
      for (final w in d.record.waiting)
        if (d.record.givenRenewal[givenKey(w.who)] case final p?)
          (code: d.code, id: w.who.identifier, p: p),
  ];
  if (parts.isEmpty) return;
  b.add((ByteData(2)..setUint16(0, parts.length)).buffer.asUint8List());
  for (final g in parts) {
    b
      ..add(g.code)
      ..addByte(g.id.length)
      ..add(g.id);
    partsWrite(b, g.p);
  }
}

/// Reads the S448 section and hands every record over by its code, before
/// the invitations are restored ([distressLoaded]); [extras] are the day
/// keys and marks of the store's waiting requests (`FirstContactStore`).
void distressSectionRead(Reader l, Map<String, StoredDistress> all,
    Map<String, RequestExtras> extras) {
  for (var n = l.u16(); n > 0; n--) {
    final code = l.bytes(kDistressRecordCode), minute = l.u32();
    final boxes = [
      for (var j = 0; j < kDistressBoxKeys; j++)
        (pk: l.bytes(32), sk: l.bytes(cryptoSignSecretKeyBytes)),
    ];
    try {
      final holders = [
        for (var h = l.byte(); h > 0; h--) addressRead(l.bytes, 'distress holder'),
      ];
      final salt = l.bytes(kDistressSaltBytes);
      final waiting = <inv.WaitingRequest>[
        for (var p = l.byte(); p > 0; p--)
          for (final r in requestsDecode(l))
            switch (extras[FirstContactStore.requestKey(code, r.who)]) {
              final x? => inv.LoadedRequest(
                  who: r.who,
                  origin: r.origin,
                  at: r.at,
                  introduction: r.introduction,
                  neighbour: r.neighbour,
                  answerCode: r.answerCode,
                  dayKeys: x.dayKeys,
                  collected: x.collected),
              null => r,
            },
      ];
      all[_hex(code)] = (
        code: code,
        record: DistressRecord(minute, boxes, holders,
            salt: salt, loaded: waiting),
      );
    } on MemoryError {
      rethrow;
    } on Object catch (e) {
      throw MemoryError('distress record: $e');
    }
    distressLoaded(code, all[_hex(code)]!.record);
  }
  if (l.atEnd) return; // a P3 file: no pair secrets
  for (var n = l.u16(); n > 0; n--) {
    final code = l.bytes(kDistressRecordCode), id = l.bytes(l.byte());
    final s = l.bytes(kPairRandomLength);
    all[_hex(code)]?.record.given[_hex(id)] = s;
  }
  if (l.atEnd) return; // no renewal parts (D-161)
  for (var n = l.u16(); n > 0; n--) {
    final code = l.bytes(kDistressRecordCode), id = l.bytes(l.byte());
    final p = partsRead(l.bytes);
    all[_hex(code)]?.record.givenRenewal[_hex(id)] = p;
  }
}

String _hex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
