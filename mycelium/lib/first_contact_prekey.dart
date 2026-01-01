/// One-time prekeys at first contact (V4.2 §4.6 "How a batch travels",
/// "Within 4.2", ladder; §15.5 "Payload of the request (2)", §15.5.1
/// "Payload of the answer (3)"; §15.6 the mark `.p`; S447 U-0, package P7).
///
/// ── WHEN ───────────────────────────────────────────────────────────────
/// The request (2) carries a batch only where the invitation line shows `.p`
/// (`card_text_key.dart`, [cardReadsPrekeys]) and this identity shows the
/// capability itself ([firstContactPrekeysWire], `prekey_capability.dart`)
/// — never in a distress answer (§13.4.3, form 2). Without `.p` the request
/// is byte for byte what it was. The answer (3) carries the issuer's batch
/// only where the request carried one and the issuer shows the capability,
/// and is then sealed against a key of the requester's batch (stage 1);
/// every other answer is the identity form, as before. A batch is taken only
/// from the signed form (§4.4.3, D-161 Rule A).
///
/// ── WHERE ──────────────────────────────────────────────────────────────
/// ```
/// request (2):  code | answer code 16 | neighbour flag (0x00/0x01 | 0x20)
///               | [address] | batch 1712 | 31 day keys | introduction …
/// answer (3):   0x01 | s_AB 32 | 31 day keys | neighbour count (| 0x20)
///               | addresses | batch 1712 | [renewal parts] | introduction
/// ```
/// Bit 0x20 ([kBatchFollows]) is the bit of §9.2: the batch stands behind
/// the fixed neighbour(s), before the renewal parts. 4.2.8 and 4.2.9 refuse
/// either bit (flag ≠ 0/1, count ≥ 32) — they never get one: no 4.2.8/4.2.9
/// line shows `.p`, and an answer carries a batch only after a request did.
///
/// ── WHAT THE BATCH DOES NOT CHANGE ─────────────────────────────────────
/// It does not count against the 8 KB of the request (§15.5): it is cut out
/// before the payload is read, and written into it after the payload is built.
library;

import 'dart:async' show scheduleMicrotask;
import 'dart:typed_data';

import 'package:mycelium/card.dart';
import 'package:mycelium/card_text_key.dart' show cardReadsPrekeys;
import 'package:mycelium/envelope.dart';
import 'package:mycelium/envelope_prekey.dart';
import 'package:mycelium/first_contact_pair.dart';
import 'package:mycelium/introduction.dart' show IntroductionError;
import 'package:mycelium/mailbox.dart' show identifierFrom;
import 'package:mycelium/neighbour_list.dart'
    show kBatchFollows, kPartFollows, neighbourListRead;
import 'package:mycelium/pair.dart' show kCodeLength, kPairRandomLength;
import 'package:mycelium/prekey_batch.dart';
import 'package:mycelium/prekey_pool.dart';
import 'package:mycelium/prekey_rider.dart' show messagePrekeysOf;
import 'package:mycelium/prekey_store.dart' show kOpenedIdentifierLength;

class _Wired {
  final PrekeyPool pool;
  final bool Function() own;
  final void Function(String id) shown;
  final void Function(Address from) roundChanged;
  final void Function(String)? report;
  _Wired(this.pool, this.own, this.shown, this.roundChanged, this.report);

  /// The batch of [from] was of a higher round (§9.3): what is open to it was
  /// sealed against a lower one. AFTER this turn: the answer leaves, or the
  /// contact stands, first.
  void changed(Address from) => scheduleMicrotask(() => roundChanged(from));
}

final Expando<_Wired> _wired = Expando('first contact prekeys');

/// Plaintexts that came in the signed form ([firstContactUnseal]).
final Expando<bool> _signed = Expando('signed first contact');

/// The requester's batch of a request, by the requester's address object,
/// until the answer to it is sealed ([firstContactAnswerSeal]).
final Expando<PrekeyBatch> _requestBatch = Expando('request batch');

/// Wires [pool] of the identity with post box [me]; [own]: whether it shows
/// the capability (§4.6 "Within 4.2"); [shown]: a peer has shown it;
/// [roundChanged]: a batch of a higher round came from it (§9.3).
void firstContactPrekeysWire(PostBox me, PrekeyPool pool,
        {required bool Function() own,
        required void Function(String id) shown,
        required void Function(Address from) roundChanged,
        void Function(String)? report}) =>
    _wired[me] = _Wired(pool, own, shown, roundChanged, report);

/// [Envelope.unseal] that remembers whether the plaintext came in the
/// signed form — only there a batch is taken (D-161 Rule A).
(Uint8List, Address) firstContactUnseal(Uint8List envelope, PostBox recipient) {
  final o = Envelope.open(envelope: envelope, recipient: recipient);
  if (!o.tagged) _signed[o.plaintext] = true;
  return (o.plaintext, o.sender);
}

/// The request payload [content] of [me] to [counterpart] for [card], with
/// a batch where the line shows `.p` and [me] shows the capability — else
/// [content] itself (§15.5).
Uint8List firstContactRequestBatch(
    PostBox me, Card card, Address counterpart, Uint8List content) {
  final w = _wired[me];
  if (w == null || !w.own() || !cardReadsPrekeys(card) || requestPairSecret[card] != null) {
    return content;
  }
  final pair = identifierFrom(counterpart);
  final b = _ownBatch(w.pool, pair);
  if (b == null) return content;
  final at = card.code.length + kCodeLength;
  final end = _end(content, at + 1, (read) {
    if (content[at] == 1) addressRead(read, 'own neighbour');
  });
  w.report?.call('prekeys: batch in the request to ${pair.substring(0, 8)}… (§15.5)');
  return _spliced(content, at, content[at] | kBatchFollows, end, prekeyBatchWrite(b));
}

/// [requestExtraRead] of a request that may carry a batch: the batch is cut
/// out first and kept for the answer to [sender] — only from the signed
/// form, only while [me] shows the capability.
RequestExtra firstContactRequestRead(
    PostBox me, Address sender, Uint8List content, int from, int fromDay) {
  final at = from + kCodeLength;
  if (content.length <= at || content[at] & kBatchFollows == 0) {
    return requestExtraRead(content, from, fromDay);
  }
  final flag = content[at] & ~kBatchFollows;
  final int end;
  try {
    end = _end(content, at + 1, (read) {
      if (flag == 1) addressRead(read, 'neighbour of the request');
      if (flag > 1) throw CardFormatError('invalid flag $flag');
    });
  } on CardFormatError catch (e) {
    throw IntroductionError('neighbour of the request: $e');
  }
  final batch = _cut(content, end, 'request');
  final z = requestExtraRead(
      _spliced(content, at, flag, end, null, kPrekeyBatchLength), from, fromDay);
  final w = _wired[me];
  if (w != null && w.own() && (_signed[content] ?? false)) {
    final b = _batchRead(w, sender, batch);
    if (b != null) _requestBatch[sender] = b;
  }
  return z;
}

/// The answer (3) to [recipient], sealed: with the issuer's batch and
/// against a key of the requester's where its request carried one and
/// [sender] shows the capability (§15.5.1) — else the identity form.
Uint8List firstContactAnswerSeal(
    {required Uint8List plaintext,
    required Address recipient,
    required PostBox sender}) {
  final w = _wired[sender], theirs = _requestBatch[recipient];
  _requestBatch[recipient] = null;
  if (w == null || theirs == null || !w.own()) {
    return Envelope.seal(
        plaintext: plaintext,
        recipient: recipient,
        sender: sender,
        form: const EnvelopeFormIdentity());
  }
  final pair = identifierFrom(recipient);
  final took = w.pool.held.take(pair, theirs);
  if (took.roundChanged) w.changed(recipient);
  w.shown(pair);
  final mine = _ownBatch(w.pool, pair);
  final key = w.pool.held.sealKey(pair);
  w.report?.call('prekeys: answer to ${pair.substring(0, 8)}… '
      '${key == null ? 'on stage 3' : 'against its batch'} (${took.name}), '
      '${mine == null ? 'no' : 'with a'} batch of its own (§15.5.1)');
  return Envelope.seal(
      plaintext: mine == null ? plaintext : _acceptanceWith(plaintext, prekeyBatchWrite(mine)),
      recipient: recipient,
      sender: sender,
      form: key == null
          ? const EnvelopeFormSelector()
          : EnvelopeFormPrekey((
              publicKey: key.publicKey,
              keySecret: key.keySecret,
              capsule: key.capsule)));
}

/// [acceptanceContentRead] of an answer from [sender] that may carry a
/// batch: the batch is cut out and taken from the signed form while [me]
/// shows the capability. [envelope]: the answer's envelope — sealed against
/// an own key, that key goes once the acceptance is read (§4.6 item 3).
Acceptance firstContactAcceptanceRead(PostBox me, Uint8List envelope,
    Address sender, Uint8List content, int fromDay) {
  final rider = messagePrekeysOf(me);
  try {
    final a = _acceptanceRead(me, sender, content, fromDay);
    rider?.stored(envelope, Uint8List(kOpenedIdentifierLength));
    return a;
  } on Object {
    rider?.dropped(envelope);
    rethrow;
  }
}

Acceptance _acceptanceRead(
    PostBox me, Address sender, Uint8List content, int fromDay) {
  const at = 1 + kPairRandomLength + kDayKeysLength;
  if (content.length <= at || content[0] != 1 || content[at] & kBatchFollows == 0) {
    return acceptanceContentRead(content, fromDay);
  }
  final end = _listEnd(content, at);
  final batch = _cut(content, end, 'answer');
  final a = acceptanceContentRead(
      _spliced(content, at, content[at] & ~kBatchFollows, end, null, kPrekeyBatchLength),
      fromDay);
  final w = _wired[me];
  if (w != null && w.own() && (_signed[content] ?? false)) {
    if (_batchRead(w, sender, batch) case final b?) {
      final pair = identifierFrom(sender);
      final r = w.pool.held.take(pair, b);
      if (r.roundChanged) w.changed(sender);
      w.shown(pair);
      w.report?.call('prekeys: batch of ${pair.substring(0, 8)}… from the answer (${r.name})');
    }
  }
  return a;
}

/// [plaintext] of an acceptance with [batch] behind its neighbour list.
Uint8List _acceptanceWith(Uint8List plaintext, Uint8List batch) {
  const at = 1 + kPairRandomLength + kDayKeysLength;
  return _spliced(plaintext, at, plaintext[at] | kBatchFollows, _listEnd(plaintext, at), batch);
}

/// Where the neighbour list from [at] ends — its count byte read without
/// the batch and the renewal-part bits.
int _listEnd(Uint8List c, int at) {
  var first = true;
  try {
    return _end(c, at, (read) => neighbourListRead((n) {
          final b = read(n);
          if (!first) return b;
          first = false;
          return Uint8List.fromList([b[0] & ~kBatchFollows & ~kPartFollows, ...b.skip(1)]);
        }, 'neighbours of the acceptance', withKeys: true));
  } on CardFormatError catch (e) {
    throw IntroductionError('neighbours of the acceptance: $e');
  }
}

/// Where [parse], reading [c] from [at], stops.
int _end(Uint8List c, int at, void Function(Uint8List Function(int n) read) parse) {
  var p = at;
  parse((n) {
    if (p + n > c.length) throw IntroductionError('payload cut short');
    return Uint8List.sublistView(c, p, p += n);
  });
  return p;
}

Uint8List _cut(Uint8List c, int at, String where) {
  if (at + kPrekeyBatchLength > c.length) {
    throw IntroductionError('$where: prekey batch cut short');
  }
  return Uint8List.fromList(c.sublist(at, at + kPrekeyBatchLength));
}

/// [c] with byte [at] set to [byte], [insert] at [end] and [drop] bytes
/// from [end] left out.
Uint8List _spliced(Uint8List c, int at, int byte, int end, Uint8List? insert,
        [int drop = 0]) =>
    Uint8List.fromList([
      ...c.sublist(0, at),
      byte,
      ...c.sublist(at + 1, end),
      ...?insert,
      ...c.sublist(end + drop),
    ]);

PrekeyBatch? _batchRead(_Wired w, Address from, Uint8List bytes) {
  try {
    return prekeyBatchRead(bytes);
  } on FormatException catch (e) {
    w.report?.call('prekeys: batch of ${identifierFrom(from).substring(0, 8)}… '
        'does not read — passed over ($e)');
    return null;
  }
}

/// A batch for [pair]: a new one if it is due one (§4.6 item 1), else the
/// newest of its own still usable — the same batch, never a third. With
/// other own devices only a batch placed with each of them (§14.3). Only an
/// untouched one (S449 RC-4): a peer that ended the pair dropped its record
/// of the batch, takes it anew and would seal against a key already opened.
PrekeyBatch? _ownBatch(PrekeyPool pool, String pair) {
  final now = DateTime.now();
  if (pool.issue(pair, now: now) case final b? when pool.ownPlaced(pair, b.id)) return b;
  final today = prekeyDay(now);
  PrekeyBatch? pick;
  for (final o in pool.own(pair, now: now)) {
    if (today - o.batch.day < kPrekeyUseDays &&
        o.unused == kPrekeyBatchKeys &&
        pool.ownPlaced(pair, o.batch.id) &&
        (pick == null || o.batch.day >= pick.day)) {
      pick = o.batch;
    }
    o.erase();
  }
  return pick;
}
