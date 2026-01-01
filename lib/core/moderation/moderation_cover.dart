/// The moderation channel's side of the cover stream (v4_2 §5.5 content
/// byte `0x06`, §16.5 "Feed-in" (1) and (3), §16.0 "Holders"; S443 B10).
///
/// mycelium (`cover_moderation.dart`) carries bytes and bundles by kind; it
/// knows no moderation object. This file answers what it asks:
///
///   * WHICH objects this device carries whole ([carried]): registrations,
///     votes, reports and consumption objects ([ridesWhole]) it holds or —
///     a phone — carries as a passage (owner S442 E-24 "Q-2 a"), younger
///     than 24 hours by the age it names, each fitting a cover packet. A
///     phone's passage objects are third-party objects for the bundling
///     like held ones;
///   * WHAT happens to a received one ([_take]): checked and held as if
///     fetched (`ModerationStore.offer`), so the store names it (`0x05`)
///     and carries it on; a kind that does not ride whole is not taken;
///   * WHERE an own object goes when the bundling releases it: into the
///     holdings as the device's own (`offer(own: true)`).
///
/// **The entry point for own objects** is [feedIn]: a report, consumption
/// object or vote ([fedIn]) built on this device is handed in here, NOT
/// offered to the store, so that it is neither named nor handed out before
/// it is released (§16.5 (3)). An own registration is deposited instead
/// (`ModerationDesk.deposit`, D-212); one still waiting here from before
/// that is taken back out ([waitingOwn], [withdraw]).
///
/// **A renewal carries its first generation** (§16.5 "Age from
/// attestations": "A renewal carries the first generation whole with its
/// attestations, so it keeps the pseudonym's age and every holder can check
/// that this age belongs to this pseudonym"; S444 K5b, P39-3). A
/// registration that carries a first generation rides whole together with
/// it, in the form a fetch hands it out — the attestation envelope of
/// `durable_attestation.dart` with no attestation of its own and the
/// appendix flag ([wholeOf]):
///
/// ```
/// 0x80 | 0x00 | length (2, BE) | appendix (first generation with its
/// attestations, `CarriedFirstGeneration.appendix`) | framed renewal
/// ```
///
/// A plain object starts with the frame byte `0x01`, so the first byte
/// tells the two apart ([wholeRead]). The renewal itself still rides
/// without its attestations (§5.5 `0x06`); a holder that takes it checks
/// the appendix as it checks one of a fetch (`ModerationStore.appendixMet`)
/// and has the pseudonym's age at once. Size: at most 2 + 2 + 2 + 4 × 132 +
/// 119 + 119 = 772 B with eight languages and four attestations, below the
/// 1,156 B of a cover packet's whole object ([kWholeAtMost]); measured in
/// `smoke_system_channels_wiring` section 14 d. Older versions: 4.2.8 and
/// 4.2.9 read the content byte `0x06` as fill (`cover_stream_content.dart`)
/// and hold no moderation channel; a build before K5b refuses a whole
/// object that is no frame (`ModerationObject.parse`), so it takes nothing
/// else for it.
///
/// **Longest wait** of the bundling: 3 days in the live network, 2 minutes
/// in the beta network (§16.4 "Beta network" table, §16.5 (3)).
///
/// **Where the waiting objects lie:** in the encrypted device database
/// (§21.4.1), area [kAreaModerationFeedIn], one row per own object while it
/// waits and for 24 hours after its release; nothing beside it (§21.4.2).
library;

import 'dart:typed_data';

import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart';
import 'package:cleona/core/storage/encrypted_store.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex;
import 'package:mycelium/cover_moderation.dart';
import 'package:mycelium/cover_stream_content.dart' show kWholeAtMost;
import 'package:mycelium/durable_attestation.dart'
    show attestationEnvelope, attestationEnvelopeRead;
import 'package:mycelium/durable_id.dart' show kCoverAgeHours;

/// The device-database area of the own objects waiting for feed-in.
const String kAreaModerationFeedIn = 'moderation_feed_in';

/// What carries whole moderation objects in the cover stream — handed in by
/// the seam (`system_channel_seam.dart`: the node's `moderationCarry`), so
/// that this file does not reach into the node (§22.5, S451 SR-4).
typedef ModerationCarry = CoverModeration Function({
  required List<WholeObject> Function() carried,
  required bool Function(Uint8List object) take,
  required void Function(Uint8List object) release,
  required Duration longestWait,
});

class ModerationCover {
  /// §16.5 (3) "a node waits at most 3 days".
  static const Duration kLongestWaitLive = Duration(days: 3);

  /// §16.4 "Beta network": "Longest wait of the bundling | 3 days | 2 minutes".
  static const Duration kLongestWaitBeta = Duration(minutes: 2);

  static Duration longestWaitFor(NetworkChannel network) =>
      network == NetworkChannel.live ? kLongestWaitLive : kLongestWaitBeta;

  /// §5.5 `0x06`: "a registration, a vote, a report or a consumption object".
  static bool ridesWhole(int kind) =>
      kind == ModerationKind.registration ||
      kind == ModerationKind.vote ||
      kind == ModerationKind.report ||
      kind == ModerationKind.consumption;

  /// §16.5 "Feed-in" (1): the own objects that leave the device inside a
  /// cover packet — "a vote, a report and a consumption object". An own
  /// registration is deposited (D-212); one this device holds, its own or
  /// another's, still rides whole ([ridesWhole]).
  static bool fedIn(int kind) =>
      kind == ModerationKind.vote ||
      kind == ModerationKind.report ||
      kind == ModerationKind.consumption;

  final ModerationStore store;
  final EncryptedStore? _db;
  final CLogger _log;
  late final CoverModeration carrier;

  static final Expando<ModerationCover> _ofStore = Expando('moderation-cover');

  /// The feed-in of [store], once attached.
  static ModerationCover? of(ModerationStore store) => _ofStore[store];

  ModerationCover._(this.store, this._db, this._log);

  /// Attaches the moderation channel to the cover stream that [carry] (the
  /// node's `moderationCarry`, handed in by the seam) feeds; a second call
  /// returns the first attachment.
  static ModerationCover attach(ModerationCarry carry, ModerationStore store,
      {EncryptedStore? db, String? profileDir, NetworkChannel? network}) {
    final present = _ofStore[store];
    if (present != null) return present;
    final m = ModerationCover._(
        store, db, CLogger.get('moderation', profileDir: profileDir));
    m.carrier = carry(
        carried: m.carried,
        take: m._take,
        release: m._release,
        longestWait: longestWaitFor(network ?? activeNetworkChannel));
    m.carrier
      // An own renewal stays own when other attestations of its first
      // generation are met later and the bytes it rides as change (S447).
      ..identity = ((whole) => wholeRead(whole)?.object.bytes ?? whole)
      ..persist = m._persist
      ..forget = m._forget
      ..load(m._load());
    _ofStore[store] = m;
    return m;
  }

  /// The bytes [object] rides whole as: the frame itself, or — a
  /// registration with the first generation it carries ([appendix], see the
  /// file header) — the envelope with that appendix.
  static Uint8List wholeOf(ModerationObject object, [Uint8List? appendix]) =>
      appendix == null || object.kind != ModerationKind.registration
          ? object.bytes
          : attestationEnvelope(const [], object.bytes, appendix: appendix);

  /// The object and appendix of whole bytes ([wholeOf]), or `null`: no
  /// frame, an envelope with attestations, or an appendix on another kind
  /// than a registration.
  static ({ModerationObject object, Uint8List? appendix})? wholeRead(
      Uint8List whole) {
    if (whole.isNotEmpty && whole[0] == kModerationFrame) {
      final o = ModerationObject.parse(whole);
      return o == null ? null : (object: o, appendix: null);
    }
    final e = attestationEnvelopeRead(whole);
    if (e == null || e.attestations.isNotEmpty || e.appendix == null) {
      return null;
    }
    final o = ModerationObject.parse(e.object);
    if (o == null || o.kind != ModerationKind.registration) return null;
    return (object: o, appendix: e.appendix);
  }

  /// Hands an own object in (§16.5 (1)): a vote is released at once and
  /// goes first, every other kind waits for its bundle. `false`: the object
  /// is not fed in (another kind, or too large for a cover packet).
  bool feedIn(ModerationObject object) {
    if (!fedIn(object.kind)) return false;
    final ok = carrier.feedIn(object.bytes,
        kind: object.kind, unbundled: object.kind == ModerationKind.vote);
    if (!ok) {
      _log.warn('moderation: own ${ModerationKind.name(object.kind)} of '
          '${object.bytes.length} B does not fit a cover packet');
    }
    return ok;
  }

  /// The own object [o] still waiting here for its bundle, with the first
  /// generation it was handed in with; `null`: not waiting. Asked for a
  /// registration handed in before registrations were deposited (D-212).
  ({ModerationObject object, Uint8List? appendix})? waitingOwn(
      ModerationObject o) {
    final key = bytesToHex(o.hash);
    for (final e in _load()) {
      if (e.released != null) continue;
      final w = wholeRead(e.object);
      if (w != null && bytesToHex(w.object.hash) == key) return w;
    }
    return null;
  }

  /// Takes [o] out of the waiting own objects, unreleased; `false`: it does
  /// not wait here.
  bool withdraw(ModerationObject o) => carrier.withdraw(o.bytes);

  /// The objects this device carries whole now; a registration with the
  /// first generation it carries (§16.5).
  List<WholeObject> carried() {
    final out = <WholeObject>[];
    for (final id in store.identifiers(sinceHours: kCoverAgeHours - 1)) {
      if (id.ageHours >= kCoverAgeHours) continue;
      final kind = moderationKindOf(id.kindSize);
      if (!ridesWhole(kind)) continue;
      final bytes = store.objectOf(id.hash);
      if (bytes == null) continue;
      final appendix =
          kind == ModerationKind.registration ? store.appendixOf(id) : null;
      final o = appendix == null ? null : ModerationObject.parse(bytes);
      final whole = o == null ? bytes : wholeOf(o, appendix);
      if (whole.length <= kWholeAtMost) {
        out.add((object: whole, kind: kind));
      } else if (bytes.length <= kWholeAtMost) {
        out.add((object: bytes, kind: kind));
      }
    }
    return out;
  }

  /// A whole object from a neighbour's cover packet: checked and held as if
  /// fetched. A registration with its first generation takes it after the
  /// check (`appendixMet`, as with a fetch) and gets this holder's
  /// attestation here. The hook `onTakenFromCover` gets the whole bytes; the
  /// seam reads the object out of them ([wholeRead]) and tells the desk, which
  /// learns of the arrival nowhere else.
  bool _take(Uint8List whole) {
    final w = wholeRead(whole);
    if (w == null || !ridesWhole(w.object.kind)) return false;
    final o = w.object;
    if (!store.offer(o.bytes).handedOut) return false;
    final appendix = w.appendix;
    if (appendix != null) {
      store.appendixMet(o.id(), appendix);
      store.attest(o.id(), fromCover: true);
    }
    return true;
  }

  /// The bundling releases an own object: held as the device's own, and —
  /// a registration or a report — attested by this device before anyone
  /// can fetch it; never a vote (§16.0 "Its own", D-149; done by
  /// `ModerationStore.offer(own: true)`, so a case K3 deposits gets it too).
  /// Reports, votes and consumption objects come here; a registration only
  /// when it was handed in before registrations were deposited (D-212) and
  /// its bundle was complete before the next edge moved it — an own renewal
  /// then keeps the first generation it was fed in with. A
  /// released registration or report is then known to its builder only as
  /// one from the cover stream — nothing comes back there — so it fetches it
  /// once more from the next node that names it
  /// (`ModerationStore.releasedToCover`, §16.0 "From the cover stream",
  /// D-149; S452 HR-1).
  void _release(Uint8List whole) {
    final w = wholeRead(whole);
    if (w == null) {
      _log.warn('moderation: released own object unreadable');
      return;
    }
    final a = store.offer(w.object.bytes, own: true);
    if (!a.kept) {
      _log.warn('moderation: released own object not kept: $a');
      return;
    }
    store.releasedToCover(w.object.id());
    final appendix = w.appendix;
    if (appendix != null) store.appendixMet(w.object.id(), appendix);
  }

  void _persist(FeedInEntry e) {
    try {
      _db?.putEntry(kAreaModerationFeedIn, e.key, e.toMap());
    } catch (err) {
      _log.warn('moderation: persist feed-in failed: $err');
    }
  }

  void _forget(String key) {
    try {
      _db?.removeEntry(kAreaModerationFeedIn, key);
    } catch (err) {
      _log.warn('moderation: remove feed-in failed: $err');
    }
  }

  List<FeedInEntry> _load() {
    final db = _db;
    if (db == null) return const [];
    try {
      return db
          .loadArea(kAreaModerationFeedIn)
          .values
          .map(FeedInEntry.fromMap)
          .whereType<FeedInEntry>()
          .toList();
    } catch (err) {
      _log.warn('moderation: load feed-in failed: $err');
      return const [];
    }
  }
}
