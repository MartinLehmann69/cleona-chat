/// How a batch of one-time prekeys travels, and what the message path does
/// with batches and capsules (V4.2 §4.6 "How a batch travels", "confirmed",
/// items 1 and 3; §4.3 "The capsule rides along until it is acknowledged";
/// §4.4.3 "The key signature"; §9.2 table rows "acknowledgement for an
/// unknown identifier", "duplicate acknowledgement"). S447 U-0, package P6.
///
/// ── THE RIDER RULE ─────────────────────────────────────────────────────
/// A batch is never a delivery of its own and never follows a clock. It is
/// issued when an envelope goes to a peer that reads batches and holds fewer
/// than 8 unused keys by this side's count, or whose envelope this side last
/// opened on stage 3 ([counted]; [PrekeyPool.issue] decides), and it rides
/// on the first two envelopes to that peer after it was issued — messages
/// and acknowledgements alike ([kPrekeyRides]). Unconfirmed, it rides again
/// once on the next envelope after an edge of §8.2 ([PrekeyRider.edge];
/// after a start nothing is in memory, which counts as that edge), never in
/// between, and never once it is 7 days old. Confirmed by the acknowledgement
/// of an envelope that carried it ([PrekeyRider.acknowledged]) or by the
/// first envelope sealed against one of its keys ([PrekeyPool.handedOver]).
///
/// ── THE CAPSULE ────────────────────────────────────────────────────────
/// Like `Outbound.carriedChain`: each sealing of a delivery notes which
/// batch's capsule it carried ([PrekeyRider.sealed], from the port's
/// `lastKey`); the acknowledgement of that delivery ends the capsule's ride
/// ([PrekeyStock.capsuleAcknowledged]). A delivery sealed more than once
/// (§9.3) proves the capsule only when every sealing carried it — the
/// acknowledgement may answer any of its copies.
///
/// ── TAKING ONE ─────────────────────────────────────────────────────────
/// Only where a hybrid signature covers it — the signed form, or the tagged
/// form with a key signature that held (§4.4.3, D-161 Rule A); a batch under
/// the tag alone is passed over. Also from an acknowledgement for an unknown
/// identifier and from a duplicate (§9.2). [PrekeyStock.take] refuses a batch
/// held before and one older than the newest held (F-3 a).
library;

import 'dart:typed_data';

import 'package:mycelium/envelope.dart' show Address, PostBox;
import 'package:mycelium/envelope_copy.dart' show envelopeHash;
import 'package:mycelium/envelope_prekey.dart' show EnvelopeSelectorTiming, envelopeSelectorForm;
import 'package:mycelium/prekey_batch.dart';
import 'package:mycelium/prekey_envelope.dart';
import 'package:mycelium/prekey_pool.dart';
import 'package:mycelium/prekey_shared_opened.dart' show prekeyDisplayKeep;
import 'package:mycelium/prekey_stock.dart' show PrekeyTakeIn;

/// A batch rides on the first two envelopes to the peer (§4.6).
const int kPrekeyRides = 2;

/// What the message path (`message.dart`, `message_receipt.dart`) asks of
/// the one-time prekeys of its post box. [delivery] is the `Outbound` of a
/// message, `null` for an acknowledgement (it is not acknowledged).
abstract interface class MessagePrekeys {
  /// The batch to ride on the next envelope to [to], or null — call it right
  /// before that envelope is sealed.
  Uint8List? batchTo(Address to, Object? delivery);

  /// The envelope for [delivery] is sealed: which capsule it carried.
  void sealed(Object? delivery);

  /// A batch came from [from]; [covered]: a hybrid signature covers it.
  void batchCame(Address from, Uint8List batch, bool covered);

  /// The message under [identifier] in [envelope] is handed to the
  /// application and stored (§4.6 item 3) — before its acknowledgement, whose
  /// display mark is [withheld] (§21.5.5): kept for a second copy.
  void stored(Uint8List envelope, Uint8List identifier, [bool? withheld]);

  /// The display mark of the acknowledgement that went for the opened
  /// [envelope] — for its second copy; `null`: none, or not known.
  bool? displaySaid(Uint8List envelope);

  /// The acknowledgement of [identifier] to [to] goes only now, with the
  /// display mark [withheld] (`receiptSendHeld`): kept as by [stored].
  void displayKeep(Address to, Uint8List identifier, bool withheld);

  /// The message in [envelope] was not handed over: its key stays.
  void dropped(Uint8List envelope);

  /// [delivery] has been acknowledged.
  void acknowledged(Object delivery);
}

final Expando<MessagePrekeys> _wired = Expando('message prekeys');

/// Wires [p] to the post box [me].
void messagePrekeysWire(PostBox me, MessagePrekeys p) => _wired[me] = p;

/// The one-time prekeys of the message path of [me], or null (unwired:
/// no batch rides, nothing changes).
MessagePrekeys? messagePrekeysOf(PostBox me) => _wired[me];

/// The key fields of an envelope (§4.4.3): the batch and the day keys, in
/// their order on the wire — the batch stands behind the list, the day keys
/// are the content. Null where there are none.
Uint8List? prekeyKeyFields(Uint8List? batch, Uint8List? dayKeys) {
  if (batch == null) return dayKeys;
  if (dayKeys == null) return batch;
  return Uint8List.fromList([...batch, ...dayKeys]);
}

typedef _Carried = ({String pair, PrekeyBatchId id});

/// The rider of ONE identity, over its [pool] and the envelope [port].
class PrekeyRider implements MessagePrekeys {
  final PrekeyPool pool;
  final PrekeyEnvelopePort port;

  /// Whether a batch may ride to [to]: it reads one-time prekeys and has
  /// shown the bit for signed key changes (the batch needs a key signature).
  final bool Function(Address to) carries;

  /// Whether a batch from [from] is taken at all (a contact, this identity
  /// shows the bit itself).
  final bool Function(Address from) takes;

  /// [id] has shown it reads one-time prekeys (a batch from it).
  final void Function(String id) shown;
  final String Function(Address a) idOf;
  final void Function(String)? report;

  /// A batch of a higher round came from [from] (`prekey_round.dart`).
  final void Function(Address from)? roundChanged;

  /// Envelopes with a selector opened: against a one-time prekey (stage 1),
  /// against the identity keys (stage 3) — for the log (§20.2, P11).
  int stage1 = 0, stage3 = 0;

  /// Envelopes with a selector that no key of this identity opened, each
  /// counted once by its hash however often it is tried again (parking
  /// probe, reopening) — for the log only (P11). [_unopenedSeen] keeps the
  /// last [_unopenedKept] hashes, in memory.
  int unopenedCount = 0;
  final Set<String> _unopenedSeen = {};
  static const int _unopenedKept = 256;

  /// pair → batch → rides left (in memory; unknown counts as one).
  final Map<String, Map<String, int>> _rides = {};

  /// Pairs that sealed to this side on stage 3 since the last envelope to
  /// them (in memory; after a start the next such envelope notes it again).
  final Set<String> _stage3 = {};
  final Expando<List<_Carried?>> _batchOn = Expando('batch carried');
  final Expando<List<_Carried?>> _capsuleOn = Expando('capsule carried');

  PrekeyRider(this.pool, this.port,
      {required this.carries,
      required this.takes,
      required this.shown,
      required this.idOf,
      this.report,
      this.roundChanged});

  @override
  Uint8List? batchTo(Address to, Object? delivery) {
    port.lastKey = null; // a sealing outside this path left nothing here
    if (!carries(to)) return _note(_batchOn, delivery, null);
    final pair = idOf(to), now = DateTime.now(), today = prekeyDay(now);
    final rides = _rides[pair] ??= {};
    // A stage-3 note is answered by this envelope, with or without a new
    // batch: none if two are outstanding or an unconfirmed one rides again.
    final stage3 = _stage3.remove(pair);
    if (pool.issue(pair, now: now, stage3: stage3) case final b?) rides[_key(b.id)] = kPrekeyRides;
    PrekeyBatch? pick;
    final own = pool.own(pair, now: now)..sort((x, y) => x.batch.day.compareTo(y.batch.day));
    for (final o in own) {
      final k = _key(o.batch.id), left = rides[k] ?? 1;
      // §14.3 "Own batches": with other own devices a batch leaves only once
      // it is placed with each of them (`prekey_shared_stock.dart`).
      final usable = !o.confirmed && today - o.batch.day < kPrekeyUseDays && left > 0;
      if (pick == null && usable && pool.ownPlaced(pair, o.batch.id)) {
        pick = o.batch;
        rides[k] = left - 1;
      } else if (pick == null && usable) {
        // S451 OL-1 measurement (§14.3 "before the batch leaves"): log only.
        report?.call('prekeys: batch ${prekeyBatchLabel(pair, o.batch.id)} held '
            'back — not yet placed with every own device (§14.3)');
      }
      o.erase();
    }
    if (pick != null) {
      // S451 OL-1 measurement: the batch is sealed into this envelope now;
      // a message logs "on the ladder" right after it (`message.dart`).
      report?.call('prekeys: batch ${prekeyBatchLabel(pair, pick.id)} leaves '
          'with ${delivery == null ? 'an acknowledgement' : 'a message'} (§14.3)');
    }
    _note(_batchOn, delivery, pick == null ? null : (pair: pair, id: pick.id));
    return pick == null ? null : prekeyBatchWrite(pick);
  }

  @override
  void sealed(Object? delivery) {
    final k = port.lastKey;
    port.lastKey = null;
    _note(_capsuleOn, delivery, k == null || !k.capsule ? null : (pair: k.pair, id: k.batch));
  }

  @override
  void batchCame(Address from, Uint8List batch, bool covered) {
    if (!takes(from)) return;
    final pair = idOf(from), short = pair.substring(0, 8);
    if (!covered) {
      report?.call('prekeys: batch of $short… under the tag alone — passed over (§4.4.3)');
      return;
    }
    final PrekeyBatch b;
    try {
      b = prekeyBatchRead(batch);
    } on FormatException catch (e) {
      report?.call('prekeys: batch of $short… does not read — passed over ($e)');
      return;
    }
    shown(pair);
    final r = pool.held.take(pair, b);
    // §9.3, U-28: what is open to it was sealed against a lower round.
    if (r.roundChanged) roundChanged?.call(from);
    if (r != PrekeyTakeIn.taken && r != PrekeyTakeIn.newRound) {
      report?.call('prekeys: batch of $short… not taken (${r.name})');
    }
  }

  @override
  void stored(Uint8List envelope, Uint8List identifier, [bool? withheld]) {
    if (_selector(envelope)) {
      port.stored(envelopeHash(envelope), identifier, withheld: withheld);
    }
  }

  @override
  bool? displaySaid(Uint8List envelope) =>
      pool.copyOf(envelopeHash(envelope))?.mark.withheld;

  @override
  void displayKeep(Address to, Uint8List identifier, bool withheld) =>
      prekeyDisplayKeep(pool, idOf(to), identifier, withheld);

  @override
  void dropped(Uint8List envelope) {
    if (_selector(envelope)) port.dropped(envelopeHash(envelope));
  }

  @override
  void acknowledged(Object delivery) {
    if (_every(_batchOn[delivery]) case final b?) {
      pool.ownConfirmed(b.pair, b.id);
      _rides[b.pair]?.remove(_key(b.id));
    }
    if (_every(_capsuleOn[delivery]) case final c?) {
      pool.held.capsuleAcknowledged(c.pair, c.id);
    }
    _batchOn[delivery] = null;
    _capsuleOn[delivery] = null;
  }

  /// An edge of §8.2: an unconfirmed batch with no ride left rides once more.
  void edge() {
    for (final m in _rides.values) {
      m.removeWhere((_, left) => left <= 0);
    }
  }

  /// An opening with a selector from [from], counted by its stage. On stage
  /// 3 from a peer a batch may ride to, the next envelope to it is due a
  /// batch even above this side's count (§4.6 item 1, "and when that peer
  /// seals to it on stage 3").
  void counted(Address from, bool oneTime, [EnvelopeSelectorTiming? timing]) {
    if (oneTime) {
      stage1++;
    } else {
      stage3++;
      if (carries(from)) _stage3.add(idOf(from));
    }
    report?.call('prekeys: opened stage ${oneTime ? 1 : 3} from '
        '${idOf(from).substring(0, 8)}… (${_counters()}${_timed(timing)})');
  }

  /// An envelope with a selector that no key of this identity opened and
  /// that is no known copy (`envelope_prekey.dart`) — counted and reported
  /// once per envelope; nothing else changes (P11).
  void unopened(Uint8List envelopeHash, EnvelopeSelectorTiming timing) {
    final k = envelopeHash.take(8).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    if (!_unopenedSeen.add(k)) return;
    if (_unopenedSeen.length > _unopenedKept) _unopenedSeen.remove(_unopenedSeen.first);
    unopenedCount++;
    report?.call('prekeys: unopened envelope with a selector (${_counters()}${_timed(timing)})');
  }

  String _counters() => 'stage1=$stage1, stage3=$stage3, unopened=$unopenedCount';

  T? _note<T>(Expando<List<_Carried?>> on, Object? delivery, _Carried? c) {
    if (delivery != null) (on[delivery] ??= []).add(c);
    return null;
  }
}

/// The selector and opening time of [t] for the log line (O-14, P11).
String _timed(EnvelopeSelectorTiming? t) => t == null
    ? ''
    : '; selector ${_ms(t.selector)} ms over ${t.candidates} candidates, open ${_ms(t.open)} ms';

String _ms(Duration d) => (d.inMicroseconds / 1000).toStringAsFixed(1);

/// The one entry every sealing of a delivery carried, or null.
_Carried? _every(List<_Carried?>? l) {
  if (l == null || l.isEmpty || l.first == null) return null;
  final f = l.first!;
  return l.every((c) => c != null && c.pair == f.pair && c.id == f.id) ? f : null;
}

bool _selector(Uint8List envelope) => envelope.length > 4 && envelopeSelectorForm(envelope[4]);

String _key(PrekeyBatchId id) => '${id.round}/${id.first}';
