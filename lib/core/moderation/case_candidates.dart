/// The candidate set of one language and one selection period, and its
/// Merkle root (v4_2 §16.4 "Jury selection", "Verifiability of the
/// selection"; owner S442 E-8 N-12 a, E-26 "Q-9 b"). Moderation block B5,
/// S443.
///
/// §16.4: the root is "over the sorted record IDs of the candidate
/// registrations of the case's language for its selection period — the
/// registrations that at the start of that period have the minimum age
/// (§16.0), with over-18 and opt-in flag …; one root per language and
/// period, the same for every case of that language and period, whenever a
/// holder computes it". A candidate is therefore decided by the START of
/// the period, never by the moment someone computes: a registration that
/// reaches its age in the middle of period d is a candidate from period
/// d + 1 on, for everyone alike.
///
/// The ids the case excludes by no-repeat stay IN the root ("taken out
/// before the ranking", not before the root), so the root of a language
/// and period does not depend on the channel.
library;

import 'dart:typed_data';

import 'package:cleona/core/moderation/jury_selection.dart';
import 'package:cleona/core/moderation/merkle.dart';
import 'package:cleona/core/moderation/registration.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex;

/// A registration as a holder keeps it, with the two minutes its
/// attestations give (§16.0 "The attestation", §16.5 "Age from
/// attestations"; the attestations themselves are block B11):
///
///   * [ageStartMinute] — the minute the pseudonym's age counts from: the
///     earliest of k = 2 attestations under different witness keys of its
///     FIRST generation (a renewal carries generation 0 with its
///     attestations, §16.5);
///   * [renewedAtMinute] — the same for the CURRENT generation, the start
///     of its validity year (equal to [ageStartMinute] before the first
///     renewal).
///
/// [registration] is one that passed [Registration.check] when it was
/// accepted; the candidate set does not check signatures again.
class CandidateRegistration {
  final Registration registration;
  final int ageStartMinute;
  final int renewedAtMinute;

  /// The minute from which the over-18 declaration counts for an object of
  /// the given age ([RegistrationLineage.over18SinceAt]); without it only
  /// [registration] itself decides ([over18SinceAt]).
  final int? Function(int minute)? over18Since;

  CandidateRegistration(
      this.registration, this.ageStartMinute, this.renewedAtMinute,
      {this.over18Since}) {
    if (renewedAtMinute < ageStartMinute) {
      throw ArgumentError('renewedAtMinute lies before ageStartMinute');
    }
  }

  late final Uint8List recordId =
      registrationRecordId(registration.pseudonym);

  /// The minute from which the over-18 declaration counts for an object of
  /// age [minute], or `null` when it does not.
  int? over18SinceAt(int minute) => over18Since == null
      ? (registration.over18 ? ageStartMinute : null)
      : over18Since!(minute);

  /// Effective at [at]: at least the minimum age and not lapsed — the
  /// state of B11 ([RegistrationStatus.attested]: whole UTC days live,
  /// minutes beta; lapsed after validity + grace of the current
  /// generation).
  bool effectiveAt(DateTime at, RegistrationAges ages) =>
      RegistrationStatus.attested(
              registeredSinceMinute: ageStartMinute,
              renewedAtMinute: renewedAtMinute,
              now: at,
              ages: ages)!
          .effective;
}

/// The candidates of [language] for selection period [period], with their
/// Merkle tree.
class CandidateSet {
  final String language;
  final int period;
  final MerkleTree tree;
  final Map<String, CandidateRegistration> _byId;

  CandidateSet._(this.language, this.period, this.tree, this._byId);

  /// The candidates among [registrations] (the holder's registry view):
  /// language [language], over-18 and opt-in flag, at least the minimum
  /// age at the start of [period] and not lapsed then. Of several
  /// generations of one pseudonym the highest counts (§16.5 "a holder
  /// keeps per pseudonym only the highest generation").
  factory CandidateSet.of({
    required String language,
    required int period,
    required Iterable<CandidateRegistration> registrations,
    SelectionPeriods? periods,
    RegistrationAges? ages,
  }) {
    final p = periods ?? SelectionPeriods.active;
    final a = ages ?? RegistrationAges.active;
    final start = p.startOf(period);
    final lang = language.toLowerCase();
    final newest = <String, CandidateRegistration>{};
    for (final c in registrations) {
      final key = bytesToHex(c.recordId);
      final held = newest[key];
      if (held == null ||
          c.registration.generation > held.registration.generation) {
        newest[key] = c;
      }
    }
    final byId = <String, CandidateRegistration>{};
    for (final e in newest.entries) {
      final c = e.value;
      final r = c.registration;
      if (!r.languages.contains(lang)) continue;
      if (!r.qualifiesAsJurorByFlags) continue;
      if (!c.effectiveAt(start, a)) continue;
      byId[e.key] = c;
    }
    final tree = MerkleTree.of(byId.values.map((c) => c.recordId));
    return CandidateSet._(lang, period, tree, byId);
  }

  /// The root a case of this language and period carries.
  Uint8List get root => tree.root;

  int get size => tree.size;

  /// The record IDs, sorted ascending.
  List<Uint8List> get recordIds => tree.leaves;

  CandidateRegistration? operator [](Uint8List recordId) =>
      _byId[bytesToHex(recordId)];

  /// The candidates without [excluded] (no-repeat, earlier rounds) — what
  /// the ranking runs over.
  List<Uint8List> without(Set<String> excludedHex) => [
        for (final id in tree.leaves)
          if (!excludedHex.contains(bytesToHex(id))) id,
      ];
}

/// "Registrierungen_Sprache" (§16.4 "The case", §16.6 "Basis of
/// assessment"): the registrations of [language] in the holder's view, one
/// per pseudonym, whatever their flags and age. A holder keeps only
/// registrations it accepted and drops lapsed ones, so the view is its
/// holdings; the case carries the result only through its report count,
/// checked as a band (`CaseRules.carriedReportsAtLeast/AtMost`).
int registrationsOfLanguage(
    String language, Iterable<CandidateRegistration> registrations) {
  final lang = language.toLowerCase();
  return {
    for (final c in registrations)
      if (c.registration.languages.contains(lang)) bytesToHex(c.recordId),
  }.length;
}
