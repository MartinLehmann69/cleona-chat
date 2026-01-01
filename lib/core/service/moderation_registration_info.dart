/// The state of this identity's role registration as the UI shows it
/// (v4_2 §16.3 "Publisher registration", §16.5 "Age from attestations";
/// moderation building block B13, part 1).
///
/// Read only: it looks into the moderation channel's holdings of this device
/// ([ModerationStore]) for a registration of the identity's role pseudonym
/// ([RolePseudonym]) and reads the age its attestations give it. It creates,
/// deposits and feeds in nothing (owner S443 E-2: attestations and feed-in
/// stay off) — while nothing builds the own registration, the answer is
/// [ModerationRegistrationState.none].
///
/// The object asserts no date (§16.5 "There is no self-asserted
/// registration date"): [ModerationRegistrationInfo.since] is the start of
/// the age from the earlier of two attestations under different witness
/// keys, and [ModerationRegistrationInfo.effectiveFrom] adds the minimum age
/// of the network this build runs on (live 7 days, beta 2 minutes, §16.4
/// "Beta network").
library;

import 'dart:typed_data';

import 'package:cleona/core/moderation/moderation_store.dart';
import 'package:cleona/core/moderation/registration.dart';
import 'package:mycelium/durable_attestation.dart' show attestedStart;

/// What the identity screen says about the registration.
enum ModerationRegistrationState {
  /// No registration of this pseudonym is held on this device.
  none,

  /// Held, but fewer than two attestations under different witness keys:
  /// no age yet (§16.5 "Age from attestations").
  unconfirmed,

  /// Has an age, below the minimum age: does not count yet for reports,
  /// juries and channel creation.
  aging,

  /// At least the minimum age and not lapsed.
  effective,

  /// Validity year and grace period are over (§16.5 renewal).
  lapsed,
}

class ModerationRegistrationInfo {
  final ModerationRegistrationState state;

  /// Start of the age (UTC); `null` for [ModerationRegistrationState.none],
  /// [ModerationRegistrationState.unconfirmed] and a lineage that lapsed
  /// before its renewal was attested.
  final DateTime? since;

  /// [since] plus the minimum age; `null` where [since] is.
  final DateTime? effectiveFrom;

  const ModerationRegistrationInfo(this.state,
      {this.since, this.effectiveFrom});

  static const ModerationRegistrationInfo none =
      ModerationRegistrationInfo(ModerationRegistrationState.none);

  Map<String, dynamic> toJson() => {
        'state': state.name,
        if (since != null) 'since': since!.millisecondsSinceEpoch,
        if (effectiveFrom != null)
          'effectiveFrom': effectiveFrom!.millisecondsSinceEpoch,
      };

  /// The IPC answer back; an unknown or missing state reads as
  /// [ModerationRegistrationState.none].
  factory ModerationRegistrationInfo.fromJson(Map<String, dynamic> json) {
    final name = json['state'];
    final state = ModerationRegistrationState.values
            .where((s) => s.name == name)
            .firstOrNull ??
        ModerationRegistrationState.none;
    DateTime? at(String k) => json[k] is int
        ? DateTime.fromMillisecondsSinceEpoch(json[k] as int, isUtc: true)
        : null;
    return ModerationRegistrationInfo(state,
        since: at('since'), effectiveFrom: at('effectiveFrom'));
  }
}

/// The registration of [pseudonym] held in [store], evaluated at [now].
///
/// The current object is the held one — a holder keeps per pseudonym only
/// the highest generation (§16.5). The age counts from the first generation
/// (§16.5: a renewal "carries the first generation whole with its
/// attestations, so it keeps the pseudonym's age"): the held generation 0
/// itself, or the generation 0 a renewal carries
/// ([ModerationStore.registrationLineageOf], S444 K2b). A renewal that
/// carries none has no age: [ModerationRegistrationState.unconfirmed].
ModerationRegistrationInfo ownRegistrationInfo(
    ModerationStore? store, Uint8List pseudonym, DateTime now,
    {RegistrationAges? ages}) {
  if (store == null) return ModerationRegistrationInfo.none;
  final lineage = store.registrationLineageOf(pseudonym);
  if (lineage == null) return ModerationRegistrationInfo.none;
  // A renewal attested only after validity and grace inherits no age
  // (§16.5) — that is not "unconfirmed": no attestation changes it any more.
  if (lineage.lapsed) {
    return const ModerationRegistrationInfo(ModerationRegistrationState.lapsed);
  }
  final a = ages ?? RegistrationAges.active;
  final sinceMinute = lineage.ageStartMinute;
  final status = RegistrationStatus.attested(
      registeredSinceMinute: sinceMinute,
      renewedAtMinute:
          lineage.current.generation == 0 ? null : lineage.renewedAtMinute,
      now: now,
      ages: a);
  if (status == null || sinceMinute == null) {
    return const ModerationRegistrationInfo(
        ModerationRegistrationState.unconfirmed);
  }
  final since = attestedStart(sinceMinute, inMinutes: a.ageInMinutes);
  final state = status.lapsed
      ? ModerationRegistrationState.lapsed
      : status.effective
          ? ModerationRegistrationState.effective
          : ModerationRegistrationState.aging;
  return ModerationRegistrationInfo(state,
      since: since, effectiveFrom: since.add(a.minAge));
}
