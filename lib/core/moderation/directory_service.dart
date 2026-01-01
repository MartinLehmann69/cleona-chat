/// The channel directory as this device sees it (v4_2 §16.3 "Directory",
/// "Name FCFS", "Sort signal of the search", §16.4 "Bad badge" / "Limit of
/// enforcement", §16.8; S443 building block B3).
///
/// A local view over the directory entries the device holds — search is "the
/// device filters the directory entries it holds" (§16.3), there is no query
/// into the network and no traffic here. It decides:
///
///   * WHICH ENTRY OF A CHANNEL COUNTS — "replaces a held entry of a
///     `channelId` only by one with a higher counter" ([DirectoryService.take]);
///   * WHO HOLDS A NAME — "the older name registration wins … Tiebreak on an
///     identical age: the lexicographically smaller `channelId` … Name
///     equality is checked normalized to lowercase"
///     ([DirectoryService.nameHolder]);
///   * WHETHER A CHANNEL MAY BE CREATED — "Channel creation requires a
///     publisher registration ≥ 7 days old" ([DirectoryService.mayCreate]);
///   * THE SEARCH — name and language filter, NSFW hidden without the over-18
///     self-declaration, tombstoned channels gone, sorted by "last updated"
///     ([DirectoryService.search]).
///
/// ── AGES COME FROM OUTSIDE ────────────────────────────────────────────────
///
/// No entry asserts a date (§16.3 "there is no such thing as a self-claimed
/// date"). The moment from which an entry's age counts — the minute of the
/// earliest of `k = 2` attestations under different witness keys (§16.0 "The
/// attestation") — is handed in as [DirectoryAgeStart]; the attestations are
/// building block B11. `null` means "no age yet" (fewer than two
/// attestations): such an entry is younger than every entry with an age.
/// Ages compare in whole UTC days in the live network and in minutes in the
/// beta network (§16.0, §16.4 "Beta network"), [DirectoryAgeUnit].
///
/// ── THE AGE OF A NAME ─────────────────────────────────────────────────────
///
/// "The age of a name is the age of the first entry of this `channelId` that
/// carries this name … a renewed entry carries that entry whole with its
/// attestations, outside its signed part — a renewal that changes the name
/// carries none, and the name's age begins with it." The carried first
/// entry is the [DirectoryRecord.nameOrigin]. Besides a carried one, the view
/// keeps the origin itself when it took the directly preceding entry
/// (counter + 1) under the same name — both are signed by the channel key, so
/// that knowledge is as good as a carried copy.
library;

import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/moderation/directory_entry.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart';
import 'package:cleona/core/moderation/registration.dart';
import 'package:mycelium/durable_attestation.dart' show attestedStart;

/// The moment (UTC) from which the age of [entry] counts, or `null` while it
/// has none (B11).
typedef DirectoryAgeStart = DateTime? Function(DirectoryEntry entry);

/// The grain in which ages compare (§16.0 "in whole UTC days in the live
/// network, in minutes in the beta network").
enum DirectoryAgeUnit {
  day,
  minute;

  static DirectoryAgeUnit forNetwork(NetworkChannel network) =>
      network == NetworkChannel.live ? day : minute;

  static DirectoryAgeUnit get active => forNetwork(activeNetworkChannel);

  /// The ordinal of [t] in this grain (days or minutes since 1970-01-01 UTC).
  int ordinal(DateTime t) {
    final minutes = t.toUtc().millisecondsSinceEpoch ~/ 60000;
    return this == day ? minutes ~/ (24 * 60) : minutes;
  }
}

/// What [DirectoryService.take] did with an entry.
enum DirectoryTake {
  /// Now the entry of its channel.
  taken,

  /// The held entry of the channel has the same or a higher counter.
  notNewer,

  /// One of the two signatures, or the encoding, does not hold.
  invalid,

  /// The carried first entry of the name is no entry of this channel with
  /// this name and a counter not above the entry's.
  originRefused,
}

/// Why a channel may not be created.
enum DirectoryCreate {
  allowed,

  /// The publisher registration is younger than the minimum age or lapsed
  /// (§16.3; `RegistrationStatus.effective`).
  registrationTooYoung,

  /// The name is no canonical directory name (empty, surrounding white
  /// space, longer than [DirectoryEntry.kMaxNameBytes]).
  nameInvalid,

  /// An entry this device holds already carries the name. Whatever its age,
  /// a new channel's name would be younger (§16.3 "the older name
  /// registration wins").
  nameTaken,
}

/// The entry of one channel and the first entry of its current name.
class DirectoryRecord {
  final DirectoryEntry entry;

  /// The first entry of this channel carrying the current name, when it is
  /// not [entry] itself.
  final DirectoryEntry? nameOrigin;

  const DirectoryRecord(this.entry, this.nameOrigin);

  /// The entry whose age is the age of the name.
  DirectoryEntry get nameEntry => nameOrigin ?? entry;
}

class DirectoryService {
  final DirectoryAgeStart ageStart;
  final DirectoryAgeUnit unit;

  /// Whether a tombstone takes the place of the channel's entry (§16.4
  /// "Limit of enforcement" (1); building block B8,
  /// `ConsequenceView.tombstonedAt`). The entry carries no tombstone
  /// reference (owner S444 E-13 F-31 a): deletion follows only from
  /// verdicts. Default: none.
  final bool Function(String channelIdHex) tombstoned;

  /// The badge stage from the verdicts (B8, `ConsequenceView.badgeOfAt`).
  /// The entry carries no badge state (owner S444 E-13 F-31 a); `null`
  /// (no false-content verdict held) is stage 0.
  final int? Function(String channelIdHex) badgeOf;

  /// Whether the CSAM procedure hides the channel from search (§16.6 stages
  /// 2 and 3). Read by [search] alone: a hidden channel keeps its entry and
  /// its name. Default: none.
  final bool Function(String channelIdHex) hidden;

  /// Whether a verdict reclassifies the channel as NSFW (§16.4 "Not safe for
  /// minors", `ConsequenceView.nsfw`), whatever rating its entry carries.
  /// Read by [search] alone. Default: none.
  final bool Function(String channelIdHex) nsfw;

  final Map<String, DirectoryRecord> _byChannel = {};

  DirectoryService({
    required this.ageStart,
    DirectoryAgeUnit? unit,
    bool Function(String channelIdHex)? tombstoned,
    int? Function(String channelIdHex)? badgeOf,
    bool Function(String channelIdHex)? hidden,
    bool Function(String channelIdHex)? nsfw,
  })  : unit = unit ?? DirectoryAgeUnit.active,
        tombstoned = tombstoned ?? _never,
        badgeOf = badgeOf ?? _noBadge,
        hidden = hidden ?? _never,
        nsfw = nsfw ?? _never;

  static bool _never(String _) => false;
  static int? _noBadge(String _) => null;

  // ── Taking entries ──────────────────────────────────────────────────

  /// Takes [entry] (verified here) with the first entry of its name, if one
  /// travelled with it ([nameOrigin], outside its signed part).
  DirectoryTake take(DirectoryEntry entry, {DirectoryEntry? nameOrigin}) {
    if (entry.verify() != DirectoryEntryCheck.valid) return DirectoryTake.invalid;
    final id = entry.channelIdHex;
    final held = _byChannel[id];
    if (held != null && held.entry.counter >= entry.counter) {
      return DirectoryTake.notNewer;
    }
    if (nameOrigin != null && !isNameOrigin(entry, nameOrigin)) {
      return DirectoryTake.originRefused;
    }
    DirectoryEntry? origin = nameOrigin;
    if (held != null &&
        held.entry.counter + 1 == entry.counter &&
        held.entry.normalizedName == entry.normalizedName) {
      final local = held.nameEntry;
      if (origin == null || local.counter < origin.counter) origin = local;
    }
    if (origin != null && origin.counter == entry.counter) origin = null;
    _byChannel[id] = DirectoryRecord(entry, origin);
    return DirectoryTake.taken;
  }

  /// Whether [origin] can be the first entry of [entry]'s name: a valid
  /// entry of the same channel key, the same name (normalized) and a counter
  /// not above the entry's.
  static bool isNameOrigin(DirectoryEntry entry, DirectoryEntry origin) =>
      isDirectoryNameOrigin(entry, origin);

  /// The supplier of the ages from [store] (S444 K2b): an entry the store
  /// holds counts from its own attestations, a first entry of a name that a
  /// held entry carries from the attestations it carries with it
  /// (`ModerationStore.attestedMinuteOf`, `carriedAttestedMinuteOf`) — the
  /// earliest of two under different witness keys (§16.0), in the live
  /// network from the start of that UTC day ([unit]).
  static DirectoryAgeStart ageStartFrom(ModerationStore store,
      {DirectoryAgeUnit? unit}) {
    final inMinutes = (unit ?? DirectoryAgeUnit.active) == DirectoryAgeUnit.minute;
    return (DirectoryEntry e) {
      final hash = e.object.hash;
      final m = store.attestedMinuteOf(hash) ?? store.carriedAttestedMinuteOf(hash);
      return m == null ? null : attestedStart(m, inMinutes: inMinutes);
    };
  }

  /// The first entry of the name a renewal [next] has to carry after
  /// [previous] (whose own carried origin is [previousOrigin]): none when the
  /// name changes — "the name's age begins with it".
  static DirectoryEntry? nameOriginFor({
    required DirectoryEntry previous,
    DirectoryEntry? previousOrigin,
    required String nextName,
  }) =>
      normalizeDirectoryName(nextName) == previous.normalizedName
          ? (previousOrigin ?? previous)
          : null;

  /// Takes every directory entry [store] holds, lowest counter first, so
  /// that the view learns the first entry of each name it holds, each with
  /// the first entry of its name the store holds as its appendix (§16.3
  /// "Name FCFS", S444 K2b). What the store holds of other kinds is passed
  /// over.
  int takeFromStore(ModerationStore store) {
    final entries = <(DirectoryEntry, DirectoryEntry?)>[];
    for (final id in store.identifiers()) {
      if (moderationKindOf(id.kindSize) != ModerationKind.directoryEntry) continue;
      final frame = store.objectOf(id.hash);
      if (frame == null) continue;
      final o = ModerationObject.parse(frame);
      if (o == null || o.kind != ModerationKind.directoryEntry) continue;
      final e = DirectoryEntry.parse(o.body);
      if (e == null) continue;
      final carried = store.carriedOf(id.hash)?.object;
      entries.add((
        e,
        carried == null ? null : DirectoryEntry.parse(carried.body),
      ));
    }
    entries.sort((a, b) => a.$1.counter.compareTo(b.$1.counter));
    var n = 0;
    for (final (e, origin) in entries) {
      var t = take(e, nameOrigin: origin);
      // The store checked the carried entry on taking it; one that does
      // not fit after all leaves the entry without its name's origin.
      if (t == DirectoryTake.originRefused) t = take(e);
      if (t == DirectoryTake.taken) n++;
    }
    return n;
  }

  DirectoryRecord? recordOf(String channelIdHex) => _byChannel[channelIdHex];
  DirectoryEntry? entryOf(String channelIdHex) => _byChannel[channelIdHex]?.entry;
  int get length => _byChannel.length;

  // ── Ages, names ─────────────────────────────────────────────────────

  /// The grain ordinal from which the name of [channelIdHex] counts, or
  /// `null` (no age yet / unknown channel).
  int? nameSince(String channelIdHex) {
    final r = _byChannel[channelIdHex];
    if (r == null) return null;
    final t = ageStart(r.nameEntry);
    return t == null ? null : unit.ordinal(t);
  }

  /// "Last updated": the grain ordinal of the latest directory renewal — the
  /// moment from which the age of the newest entry counts (§16.3, §16.8).
  int? lastUpdated(String channelIdHex) {
    final r = _byChannel[channelIdHex];
    if (r == null) return null;
    final t = ageStart(r.entry);
    return t == null ? null : unit.ordinal(t);
  }

  /// The channel that holds [name] among the entries of this view: the
  /// oldest name registration, an entry without age after every entry with
  /// one, on an identical age the lexicographically smaller `channelId`.
  /// Tombstoned channels hold no name.
  String? nameHolder(String name) {
    final wanted = normalizeDirectoryName(name);
    String? best;
    int? bestSince;
    for (final e in _byChannel.entries) {
      if (e.value.entry.normalizedName != wanted || tombstoned(e.key)) continue;
      final since = nameSince(e.key);
      if (best == null || _older(since, e.key, bestSince, best)) {
        best = e.key;
        bestSince = since;
      }
    }
    return best;
  }

  static bool _older(int? a, String idA, int? b, String idB) {
    if (a != b) {
      if (a == null) return false;
      if (b == null) return true;
      return a < b;
    }
    return idA.compareTo(idB) < 0;
  }

  /// Whether [channelIdHex] holds the name its entry carries.
  bool holdsItsName(String channelIdHex) {
    final r = _byChannel[channelIdHex];
    return r != null && nameHolder(r.entry.name) == channelIdHex;
  }

  /// May the holder of [publisher] create a channel named [name]?
  DirectoryCreate mayCreate({
    required RegistrationStatus publisher,
    required String name,
  }) {
    if (!publisher.effective) return DirectoryCreate.registrationTooYoung;
    if (name.isEmpty ||
        name.trim() != name ||
        _utf8Length(name) > DirectoryEntry.kMaxNameBytes) {
      return DirectoryCreate.nameInvalid;
    }
    if (nameHolder(name) != null) return DirectoryCreate.nameTaken;
    return DirectoryCreate.allowed;
  }

  static int _utf8Length(String s) {
    var n = 0;
    for (final r in s.runes) {
      n += r < 0x80
          ? 1
          : r < 0x800
              ? 2
              : r < 0x10000
                  ? 3
                  : 4;
    }
    return n;
  }

  // ── Search ──────────────────────────────────────────────────────────

  /// The badge stage a channel is sorted and shown with — only from the
  /// verdicts, never from the owner-signed entry (F-31 a).
  int badgeStage(String channelIdHex) => badgeOf(channelIdHex) ?? 0;

  /// Search over the entries this device holds (§16.3): [query] matches name
  /// or description case-insensitively, [language] the channel language;
  /// NSFW entries only for an identity with the over-18 self-declaration
  /// ([adultDeclared], §16.3, §16.8); tombstoned channels, channels [hidden]
  /// by the CSAM procedure (§16.6) and channels whose name another channel
  /// holds are not listed. Order: badge stage ascending
  /// (stages 1–2 sort down, stage 3 to the end — never hidden, §16.4), then
  /// "last updated" newest first (no age yet at the end), then the name
  /// normalized, then the `channelId` — a total order.
  List<DirectoryEntry> search({
    String? query,
    String? language,
    required bool adultDeclared,
  }) {
    final q = query == null || query.isEmpty ? null : query.toLowerCase();
    final lang = language?.toLowerCase();
    final hits = <String>[];
    for (final e in _byChannel.entries) {
      final entry = e.value.entry;
      if (tombstoned(e.key) || hidden(e.key)) continue;
      if ((entry.nsfw || nsfw(e.key)) && !adultDeclared) continue;
      if (lang != null && entry.language != lang) continue;
      if (q != null &&
          !entry.normalizedName.contains(q) &&
          !entry.description.toLowerCase().contains(q)) {
        continue;
      }
      if (!holdsItsName(e.key)) continue;
      hits.add(e.key);
    }
    final updated = {for (final id in hits) id: lastUpdated(id)};
    hits.sort((a, b) {
      final byBadge = badgeStage(a).compareTo(badgeStage(b));
      if (byBadge != 0) return byBadge;
      final ua = updated[a], ub = updated[b];
      if (ua != ub) {
        if (ua == null) return 1;
        if (ub == null) return -1;
        return ub.compareTo(ua);
      }
      final byName = _byChannel[a]!.entry.normalizedName
          .compareTo(_byChannel[b]!.entry.normalizedName);
      if (byName != 0) return byName;
      return a.compareTo(b);
    });
    return [for (final id in hits) _byChannel[id]!.entry];
  }
}
