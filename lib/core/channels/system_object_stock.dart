/// The app side of the seam `DurableStock` (build plan S407, v4_2 §16.0):
/// what the transport asks of the system-channel holdings. S407 SK-2.
///
/// SK-4 connects it: `SystemObjectStock(store, isContact: …)` handed to the
/// host of mycelium. Nothing here sends or waits — every method answers
/// from [SystemObjectStore] at once.
///
/// S442 B1: the transport takes ONE stock per node (`durableAttach`), so the
/// moderation channel ([kChannelModeration], owner E-9) rides in the same
/// stock: with a [ModerationStore] it is held and named beside the system
/// channels, every call for it answered by that store. Without one the stock
/// is what 4.2.9 had.
///
/// S444 K1 (plan `S444-PLAN-ANSCHLUSS-MODERATION.md` S1) — the four
/// optional seams of the transport for the moderation channel only (each
/// must stand in the `implements` list, `scripts/check-stock-seams.py`):
///   * [DurableOwnLacking] — the own objects fetched once more from a
///     neighbour that answers "same" (§16.0 "The stock at an edge");
///   * [DurableAttesting] — attestations and the `0x99` of a deposit go to
///     the [ModerationStore] (§16.0 "The attestation"); the system channels
///     carry none ([durableCarriesAttestations]);
///   * [DurableAppendix] — the appendix of a renewal or of a renewed
///     directory entry (§16.5, §16.3) goes to the [ModerationStore] once it
///     implements [DurableAppendix] (building block K2b); until then none is
///     sent and one met is dropped;
///   * [DurableNamed] — who named an identifier of channel 3 goes to
///     [onNamed], set by the device's desk (building block K3: the report's
///     "named by two other nodes", §16.4 "Reports", and `JurorPull.named`).
///
/// D-212 — [DurableChannelShown]: a node showed the moderation or the
/// recovery channel for the first time in the run; the hub sends the own
/// objects in it that still lack their holders ([onChannelShown]).
///
/// S448 P2 — the recovery channel ([kChannelRecovery], D-160): with a
/// [DistressStore] it is held and named beside the others, every call for it
/// answered by that store; no attestations, no appendix, nobody told who
/// named it. Without one the node does not hold channel 4 and behaves
/// towards it as 4.2.9 does (passes its identifiers over, `0x94` to a
/// deposit, silence to a question).
///
/// S448 P2b — [DurableOpenPart], channel 4 only: a phone's [DistressStore]
/// ([DistressStore.phone]) fetches the open part of a named call (`0x9A`)
/// and the whole only of a call whose tag matches; every holder hands the
/// open part out. A deposit a phone keeps only by its open part is answered
/// `0x94` ([offer] says rejected; nothing enters the rejected set).
library;

import 'dart:typed_data';

import 'package:cleona/core/channels/system_object_store.dart';
import 'package:cleona/core/moderation/moderation_store.dart';
import 'package:cleona/core/recovery/distress_store.dart';
import 'package:mycelium/durable_appendix.dart';
import 'package:mycelium/durable_attestation.dart';
import 'package:mycelium/durable_channel_capability.dart'
    show DurableChannelShown;
import 'package:mycelium/durable_id.dart'
    show kChannelModeration, kChannelRecovery;
import 'package:mycelium/durable_named.dart';
import 'package:mycelium/durable_questions.dart' show DurableOwnLacking;
import 'package:mycelium/durable_stock.dart';

class SystemObjectStock
    implements
        DurableStock,
        DurableKindFilter,
        DurableAttesting,
        DurableAppendix,
        DurableOwnLacking,
        DurableNamed,
        DurableChannelShown,
        DurableOpenPart {
  final SystemObjectStore store;

  /// The moderation channel's holdings, or `null` (system channels only).
  final ModerationStore? moderation;

  /// The recovery channel's holdings, or `null` (channel 4 not held).
  final DistressStore? recovery;

  /// Whether a node (`address:port`, the seam's node form) is a device of
  /// one of this user's contacts — holder choice: non-contacts first
  /// (§16.7). The application owns the contacts; SK-4 passes the lookup.
  final bool Function(String nodeId) isContact;

  /// A read channel's identifiers learned at an edge, not fetched (§16.7,
  /// phone) — the application marks them as new.
  final void Function(int channel, List<DurableId> ids)? onLearned;

  /// An object was offered (fetched or deposited) and kept — the views
  /// reload.
  final void Function(int channel)? onKept;

  /// Where the capable nodes are kept across a restart (device data).
  final List<String> Function()? readCapable;
  final void Function(List<String> nodes)? writeCapable;

  /// A node (`address:port`) named an identifier of the moderation channel
  /// (`0x05` or `0x96`, mycelium `durable_named.dart`). Set by the device's
  /// desk (K3); unset — nobody listens. Called on every naming heard, so the
  /// same pair comes again and again: keep it cheap.
  void Function(DurableId id, String node)? onNamed;

  /// A node showed a channel of its own capability (moderation, recovery)
  /// for the first time in the run — an edge for the own objects in it
  /// (§16.0 "The stock at an edge", D-212).
  final void Function(int channel)? onChannelShown;

  SystemObjectStock(this.store,
      {required this.isContact,
      this.moderation,
      this.recovery,
      this.onChannelShown,
      this.onLearned,
      this.onKept,
      this.readCapable,
      this.writeCapable});

  bool _moderation(int channel) => channel == kChannelModeration;
  bool _recovery(int channel) => channel == kChannelRecovery;

  /// Every device holds and names both channels, a phone within 5 MB each
  /// (§16.0, §16.7, D-126 — S426 V1); with a [moderation] store also the
  /// moderation channel — a phone only part of it (owner E-6 N-5 a); with a
  /// [recovery] store also the recovery channel (D-160).
  @override
  List<int> heldChannels() => [
        ...SystemObjectStore.channels,
        if (moderation != null) kChannelModeration,
        if (recovery != null) kChannelRecovery,
      ];

  @override
  List<DurableId> held(int channel, {int? sinceHours}) => _moderation(channel)
      ? moderation?.identifiers(sinceHours: sinceHours) ?? const []
      : _recovery(channel)
          ? recovery?.identifiers(sinceHours: sinceHours) ?? const []
          : store.identifiers(channel, sinceHours: sinceHours);

  @override
  Uint8List stateRoot(int channel) => _moderation(channel) && moderation != null
      ? moderation!.stateRoot()
      : _recovery(channel) && recovery != null
          ? recovery!.stateRoot()
          : store.stateRoot(channel);

  @override
  bool isHeldOrRejected(DurableId id) => _moderation(id.channel)
      ? moderation?.knows(id.hash) ?? false
      : _recovery(id.channel)
          ? recovery?.knows(id.hash) ?? false
          : store.isHeld(id.channel, id.hash) ||
              store.isRejected(id.channel, id.hash);

  /// Handed out (0x93) by every device that holds it (D-126).
  @override
  Uint8List? object(DurableId id) => _moderation(id.channel)
      ? moderation?.objectOf(id.hash)
      : _recovery(id.channel)
          ? recovery?.callOf(id.hash)
          : store.objectOf(id.channel, id.hash)?.bytes;

  @override
  DurableVerdict offer(int channel, Uint8List object,
      {required String fromNode}) {
    if (_recovery(channel)) {
      // Kept whole, or refused; a phone that keeps only the open part
      // refuses the deposit (`0x94`) — it cannot hand the call out.
      final a = recovery?.offer(object);
      if (a == null || !a.kept || !a.whole) return DurableVerdict.rejected;
      onKept?.call(channel);
      return DurableVerdict.kept;
    }
    if (_moderation(channel)) {
      // Kept, or carried in transit by a phone (owner S442 E-24): either
      // way named and handed out from now on.
      return moderation?.offer(object).handedOut ?? false
          ? DurableVerdict.kept
          : DurableVerdict.rejected;
    }
    if (!store.offer(channel, object).kept) return DurableVerdict.rejected;
    onKept?.call(channel);
    return DurableVerdict.kept;
  }

  /// The system channels keep every kind they hold; the moderation channel
  /// decides by the kind byte (S442 B1). The transport asks this the moment
  /// before fetching a named identifier, so a phone remembers there what
  /// its holding rule leaves to others (owner E-10 a,
  /// `ModerationStore.fetchNamed`).
  @override
  bool wouldKeep(DurableId id) => _recovery(id.channel)
      ? recovery?.wouldKeep(id) ?? false
      : !_moderation(id.channel) || (moderation?.fetchNamed(id) ?? false);

  @override
  Uint8List? headFor(int channel, Uint8List fingerprint) =>
      _moderation(channel) || _recovery(channel)
          ? null
          : store.headFor(channel, fingerprint);

  @override
  bool isContactNode(String nodeId) => isContact(nodeId);

  /// Every device holds what it reads (D-126); no channel is only read.
  @override
  List<int> readChannels() => const [];

  @override
  void learned(int channel, List<DurableId> ids) =>
      onLearned?.call(channel, ids);

  @override
  List<String> rememberedCapable() => readCapable?.call() ?? const [];

  @override
  void rememberCapable(List<String> nodes) => writeCapable?.call(nodes);

  // ── DurableAttesting: channel 3 → ModerationStore (S444 K1) ────────────

  /// The store that attests [id], or `null` (another channel, or none).
  ModerationStore? _attesting(DurableId id) =>
      _moderation(id.channel) ? moderation : null;

  @override
  List<DurableAttestation> attestationsOf(DurableId id) =>
      _attesting(id)?.attestationsOf(id) ?? const [];

  @override
  void meet(DurableId id, List<DurableAttestation> attestations) =>
      _attesting(id)?.meet(id, attestations);

  @override
  DurableAttestation? attest(DurableId id, {bool fromCover = false}) =>
      _attesting(id)?.attest(id, fromCover: fromCover);

  @override
  bool lacksAttestations(DurableId id, {String? namer}) =>
      _attesting(id)?.lacksAttestations(id, namer: namer) ?? false;

  @override
  void refetching(DurableId id, {String? namer}) =>
      _attesting(id)?.refetching(id, namer: namer);

  // ── DurableOwnLacking: channel 3 → ModerationStore (S459 AW-1 a) ───────

  /// The own objects of the moderation channel still lacking an attestation
  /// under another witness key (§16.0 "The stock at an edge"); none for any
  /// other channel and none without a [moderation] store.
  @override
  List<DurableId> ownLacking(int channel) => _moderation(channel)
      ? moderation?.ownLacking(channel) ?? const []
      : const [];

  // ── DurableAppendix: channel 3 → ModerationStore once it reads one ─────

  DurableAppendix? _appendix(DurableId id) => switch (_attesting(id)) {
        final DurableAppendix a => a,
        _ => null,
      };

  @override
  Uint8List? appendixOf(DurableId id) => _appendix(id)?.appendixOf(id);

  @override
  void appendixMet(DurableId id, Uint8List appendix) =>
      _appendix(id)?.appendixMet(id, appendix);

  // ── DurableOpenPart: channel 4 → DistressStore (S448 P2b) ──────────────

  @override
  bool fetchOpenPart(DurableId id) =>
      _recovery(id.channel) && (recovery?.fetchOpenPart(id) ?? false);

  @override
  Uint8List? openPartOf(DurableId id) =>
      _recovery(id.channel) ? recovery?.openPartOf(id.hash) : null;

  @override
  bool offerOpenPart(DurableId id, Uint8List open, {required String fromNode}) {
    final r = recovery;
    if (!_recovery(id.channel) || r == null) return false;
    return r.offerOpen(id.hash, open).kept && r.wantsWholeFrom(id);
  }

  // ── DurableNamed: channel 3 → the desk ─────────────────────────────────

  @override
  void named(DurableId id, String node) {
    if (_moderation(id.channel) && moderation != null) onNamed?.call(id, node);
  }

  // ── DurableChannelShown: the hub (D-212) ───────────────────────────────

  @override
  void channelShown(int channel, String node) => onChannelShown?.call(channel);
}
