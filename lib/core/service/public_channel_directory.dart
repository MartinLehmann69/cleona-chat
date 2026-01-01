/// The channel directory of one identity (v4_2 §16.3 "Directory", "Name
/// FCFS", "Sort signal of the search", §16.8; plan S444 K6, step S7; owner
/// E-19 "Planen und direkt im Anschluß bauen", D-146, D-148).
///
/// Three things, each on an event, never on a clock (CLAUDE.md rule 5):
///
///   * CREATING A PUBLIC CHANNEL — [create]: the checks of §16.3 ("Channel
///     creation requires a publisher registration ≥ 7 days old", D-148: one
///     that names the channel's language; the name is free in the entries
///     this device holds), then the channel key `CreatorPubKey` is drawn and
///     kept; the channel's identifier is `Hash(CreatorPubKey)` (N-9 a). A
///     public channel created earlier keeps its identifier and gets no entry.
///   * THE OWN ENTRY — [publish]: the directory entry built from the channel
///     and the reading material of its shared key (§16.2.5), signed under
///     the owner's publisher pseudonym and the channel key, deposited over
///     the device's moderation desk (`0x90`, §16.0; not fed in). It is
///     renewed with a higher counter only when name, description, rating,
///     language or the reading material (generation, keeper list) changed —
///     the daily key change derives forward and renews nothing.
///   * THE SEARCH — [search]: the directory entries this device holds
///     (`DirectoryService` over the moderation store), sorted by "last
///     updated", NSFW hidden without the over-18 self-declaration, badge and
///     tombstone from the verdicts (handed in, `ConsequenceView`). The answer
///     is the display form `ChannelIndexEntry` (`channel_index.dart`).
///
/// The channel key is kept per identity in the encrypted store of the
/// identity (area [area]); every device of the owner holds it (§16.3) — the
/// own-device channel record carries it ([twinKeyOf], [twinKeyTake]).
///
/// THE ADMINS (S444 E-27, F-51 a): the entry names "the publisher pseudonyms
/// of its admins (at most 16)". An admin tells the owner its pseudonym once
/// when it becomes admin (`MT_CHANNEL_ADMIN_PSEUDONYM`); the owner keeps it
/// beside the channel key (area [areaAdmins], [adminTake]) and names every
/// member that is admin NOW ([adminsOf]) — [renewOwn] renews at the next edge
/// when the set changed, so a member that lost the role falls out with the
/// next renewal. The admin's side keeps what it sent ([areaAdminSent]).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/moderation/directory_entry.dart';
import 'package:cleona/core/moderation/directory_service.dart';
import 'package:cleona/core/moderation/moderation_desk.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/registration.dart';
import 'package:cleona/core/moderation/role_pseudonym.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/core/service/shared_key_state.dart';
import 'package:cleona/core/storage/channel_index.dart';
import 'package:cleona/core/storage/message_store.dart';
import 'package:cleona/core/util/hex.dart';

/// Why a public channel may not be created (§16.3, D-148).
enum PublicChannelRefusal {
  /// No moderation desk on this device, or no role pseudonym (no HD
  /// derivation) — nothing can be signed.
  unavailable,

  /// No own publisher registration with an age, or one younger than the
  /// minimum age or lapsed (§16.3, §16.5).
  notRegistered,

  /// The own registration does not name the channel's language (D-148).
  languageMissing,

  /// Not a name a directory entry can carry (§16.3: at most 100 bytes,
  /// no surrounding white space).
  nameInvalid,

  /// An entry this device holds carries the name already (§16.3 "the older
  /// name registration wins").
  nameTaken,
}

class PublicChannelDirectory {
  /// Area of the identity store: channel id hex → the channel key and the
  /// last own entry (`k`: secret key base64; `e`: framed entry base64;
  /// `m`: the reading-material mark of that entry).
  static const String area = 'directory_channel_keys';

  /// Area of the identity store on the owner's side: channel id hex →
  /// {member user id hex → role pseudonym hex} as the admins sent them.
  static const String areaAdmins = 'directory_admin_pseudonyms';

  /// Area of the identity store on an admin's side: channel id hex →
  /// `{'v': '<owner user id hex>/<own pseudonym hex>'}` last sent.
  static const String areaAdminSent = 'directory_admin_pseudonym_sent';

  final ModerationDesk? Function() desk;
  final RolePseudonym? Function() pseudonym;
  final MessageStore? _store;
  final DateTime Function() _now;
  final CLogger _log;

  PublicChannelDirectory({
    required this.desk,
    required this.pseudonym,
    this._store,
    DateTime Function()? clock,
    String? profileDir,
  })  : _now = clock ?? DateTime.now,
        _log = CLogger.get('moderation', profileDir: profileDir);

  // ── Creating ────────────────────────────────────────────────────────

  /// Whether this identity may create a public channel [name] in
  /// [language] now; `null` when it may.
  PublicChannelRefusal? refusal({required String name, required String language}) {
    final d = desk();
    final p = pseudonym();
    if (d == null || p == null) return PublicChannelRefusal.unavailable;
    final lang = language.toLowerCase();
    final lineage = d.store.registrationLineageOf(p.publicKey);
    if (lineage == null || lineage.ageStartMinute == null) {
      return PublicChannelRefusal.notRegistered;
    }
    final since = lineage.languageSinceMinute(lang);
    if (since == null) {
      return lineage.current.languages.contains(lang)
          ? PublicChannelRefusal.notRegistered
          : PublicChannelRefusal.languageMissing;
    }
    final renewed = lineage.renewedAtMinute ?? since;
    final status = RegistrationStatus.attested(
        registeredSinceMinute: since,
        renewedAtMinute: renewed < since ? since : renewed,
        now: _now().toUtc(),
        ages: d.ages);
    if (status == null) return PublicChannelRefusal.notRegistered;
    return switch (_view(d).mayCreate(publisher: status, name: name)) {
      DirectoryCreate.allowed => null,
      DirectoryCreate.registrationTooYoung => PublicChannelRefusal.notRegistered,
      DirectoryCreate.nameInvalid => PublicChannelRefusal.nameInvalid,
      DirectoryCreate.nameTaken => PublicChannelRefusal.nameTaken,
    };
  }

  /// Checks ([refusal]), draws the channel key and keeps it; returns the
  /// new channel's identifier `Hash(CreatorPubKey)` (hex), or `null` with
  /// the reason in the log. The entry follows with [publish] once the
  /// channel and its shared key exist.
  String? create({required String name, required String language}) {
    final r = refusal(name: name, language: language);
    if (r != null) {
      _log.info('moderation: public channel not created — ${r.name}');
      return null;
    }
    final key = DirectoryChannelKey.generate();
    final id = bytesToHex(key.channelId);
    _put(id, {'k': base64Encode(key.secretKey)});
    return id;
  }

  /// The channel key of [channelIdHex], if this identity holds it.
  DirectoryChannelKey? keyOf(String channelIdHex) {
    final k = _row(channelIdHex)?['k'];
    if (k is! String) return null;
    try {
      final key = DirectoryChannelKey.fromSecretKey(base64Decode(k));
      return bytesToHex(key.channelId) == channelIdHex ? key : null;
    } catch (_) {
      return null;
    }
  }

  // ── The own entry ───────────────────────────────────────────────────

  /// Deposits the entry of [channel], or its renewal when something it
  /// carries changed (§16.3 "renews it, with a higher counter, when the
  /// reading material, the name, the description or the admins change").
  /// [sharedKey]: the channel's shared-key state; without a generation and
  /// at least one keeper there is no reading material and no entry yet.
  /// Returns `true` when the entry as it stands is deposited (now or
  /// before).
  bool publish(ChannelInfo channel, SharedKeyState? sharedKey) {
    final id = channel.channelIdHex;
    final key = keyOf(id);
    final d = desk();
    final p = pseudonym();
    if (key == null || d == null || p == null || !channel.isPublic) return false;
    final material = _material(sharedKey);
    if (material == null) {
      _log.info('moderation: directory entry of ${_short(id)} waits for the '
          'reading material (shared key without a generation or keepers)');
      return false;
    }
    final row = _row(id) ?? {};
    final previous = _ownEntry(row);
    final mark = _mark(sharedKey!);
    final name = channel.name.trim();
    final description = _clip(channel.description ?? '',
        DirectoryEntry.kMaxDescriptionBytes);
    final rating =
        channel.isAdult ? DirectoryRating.nsfw : DirectoryRating.general;
    // §16.3 "the language never changes": the last own entry decides — every
    // holder, this device included, refuses a renewal in another language.
    final language = previous?.language ?? channel.language.toLowerCase();
    final admins = adminsOf(channel, ownerPseudonym: p.publicKey);
    if (previous != null &&
        row['m'] == mark &&
        previous.name == name &&
        previous.description == description &&
        previous.rating == rating &&
        previous.language == language &&
        bytesToHex(previous.owner) == bytesToHex(p.publicKey) &&
        _sameKeys(previous.admins, admins)) {
      return true;
    }
    final DirectoryEntry entry;
    try {
      entry = DirectoryEntry.create(
          channelKey: key,
          owner: p,
          counter: previous == null ? 0 : previous.counter + 1,
          admins: admins,
          language: language,
          rating: rating,
          name: name,
          description: description,
          reading: material);
    } on ArgumentError catch (e) {
      _log.warn('moderation: directory entry of ${_short(id)} not formed: '
          '${e.message}');
      return false;
    }
    if (!d.deposit(entry.object)) {
      _log.warn('moderation: directory entry of ${_short(id)} '
          '(counter ${entry.counter}) not deposited');
      return false;
    }
    _carryNameOrigin(d, entry, previous);
    _put(id, {...row, 'e': base64Encode(entry.object.bytes), 'm': mark});
    _log.info('moderation: directory entry of ${_short(id)} deposited '
        '(counter ${entry.counter})');
    return true;
  }

  /// [publish] for every public channel of [channels] this identity holds
  /// the key of — at an edge of §16.0 or when the user opened the search: a
  /// change made since (name, description, a new generation, a new keeper
  /// list, an admin that sent its pseudonym or lost the role) goes out then.
  /// Unchanged entries cost nothing.
  void renewOwn(Iterable<ChannelInfo> channels,
      SharedKeyState? Function(String channelIdHex) sharedKeyOf) {
    final s = _store;
    if (s == null) return;
    final held = s.loadArea(area);
    for (final c in channels) {
      if (!c.isPublic || !held.containsKey(c.channelIdHex)) continue;
      publish(c, sharedKeyOf(c.channelIdHex));
    }
  }

  /// A renewal under the same name carries the first entry of that name
  /// whole with its attestations, outside its signed part (§16.3 "Name
  /// FCFS"). The store hands it out with the entry when it is fetched.
  void _carryNameOrigin(
      ModerationDesk d, DirectoryEntry entry, DirectoryEntry? previous) {
    if (previous == null || previous.normalizedName != entry.normalizedName) {
      return;
    }
    final prevObj = previous.object;
    final carried = d.store.carriedOf(prevObj.hash);
    final originFrame = carried?.object.bytes ?? prevObj.bytes;
    final attestations =
        carried?.attestations ?? d.store.attestationsOf(prevObj.id());
    final origin = CarriedNameOrigin.of(entry, originFrame, attestations);
    if (origin == null) return;
    d.store.appendixMet(entry.object.id(), origin.appendix);
  }

  DirectoryEntry? _ownEntry(Map<String, dynamic> row) {
    final e = row['e'];
    if (e is! String) return null;
    final o = ModerationObject.parse(base64Decode(e));
    return o == null ? null : DirectoryEntry.parse(o.body);
  }

  /// The reading material of the generation in force (§16.3, §16.2.5 "The
  /// key chain"): its number and identifier, the first day this device
  /// holds a day key of with that key (a reader derives forward), `A_g`,
  /// the generation public key and the keeper list.
  static DirectoryReadingMaterial? _material(SharedKeyState? s) {
    final g = s?.current;
    if (s == null || g == null || !s.on || s.keepers.isEmpty) return null;
    final days = g.dayKeys.keys.toList()..sort();
    if (days.isEmpty) return null;
    final day = days.first;
    final dayKey = g.dayKey(day);
    if (dayKey == null) return null;
    return DirectoryReadingMaterial(
        generation: g.number,
        generationId: g.id,
        day: day,
        dayKey: dayKey,
        keeperKey: g.keeperKey,
        generationPk: g.generationPk,
        keepers: s.keepers.take(DirectoryEntry.kMaxKeepers).toList());
  }

  /// What of the reading material renews the entry: the generation and the
  /// keeper list — not the day, which a reader derives forward.
  static String _mark(SharedKeyState s) =>
      '${s.current?.key}|${[for (final k in s.keepers) bytesToHex(k)].join(',')}';

  // ── Search ──────────────────────────────────────────────────────────

  /// The directory view over the entries the device holds (§16.3).
  DirectoryService _view(ModerationDesk d,
      {bool Function(String channelIdHex)? tombstoned,
      int? Function(String channelIdHex)? badgeOf,
      bool Function(String channelIdHex)? hidden,
      bool Function(String channelIdHex)? nsfw}) {
    final v = DirectoryService(
        ageStart: DirectoryService.ageStartFrom(d.store),
        tombstoned: tombstoned,
        badgeOf: badgeOf,
        hidden: hidden,
        nsfw: nsfw);
    v.takeFromStore(d.store);
    return v;
  }

  /// Search over the directory entries this device holds (§16.3): [query]
  /// in name or description, [language], NSFW — by the entry or by a verdict
  /// ([nsfw]) — only with [adultDeclared];
  /// tombstoned channels and those [hidden] by the CSAM procedure (§16.6)
  /// gone, badge stage from the verdicts; sorted by badge stage, then "last
  /// updated", newest first.
  List<ChannelIndexEntry> search({
    String? query,
    String? language,
    required bool adultDeclared,
    bool Function(String channelIdHex)? tombstoned,
    int? Function(String channelIdHex)? badgeOf,
    bool Function(String channelIdHex)? hidden,
    bool Function(String channelIdHex)? nsfw,
  }) {
    final d = desk();
    if (d == null) return const [];
    final v = _view(d,
        tombstoned: tombstoned, badgeOf: badgeOf, hidden: hidden, nsfw: nsfw);
    final age = DirectoryService.ageStartFrom(d.store);
    return [
      for (final e in v.search(
          query: query,
          language: language == null || language == 'multi' ? null : language,
          adultDeclared: adultDeclared))
        channelIndexEntryOfDirectory(e,
            lastUpdated: age(e), badge: v.badgeStage(e.channelIdHex)),
    ];
  }

  /// The held entry of [channelIdHex] that counts (the highest counter), or
  /// `null` — what a reader joins by (§16.3).
  DirectoryEntry? entryOf(String channelIdHex) {
    final d = desk();
    if (d == null) return null;
    DirectoryEntry? best;
    for (final o in d.store.heldOf(ModerationKind.directoryEntry)) {
      final e = DirectoryEntry.parse(o.body);
      if (e == null || e.channelIdHex != channelIdHex) continue;
      if (best == null || e.counter > best.counter) best = e;
    }
    return best;
  }

  // ── Own devices (§16.3 "Every device of the owner holds the channel key")

  /// The channel key and the last own entry of [channelIdHex] for the
  /// own-device channel record (§14.7 Type 22), or `null`.
  Map<String, dynamic>? twinKeyOf(String channelIdHex) {
    final row = _row(channelIdHex);
    return row == null || row['k'] is! String ? null : Map.of(row);
  }

  /// Takes the channel key another own device sent with the channel record:
  /// kept when it is the key of [channelIdHex]; of two last entries the one
  /// with the higher counter stays. A record without it (an older 4.2
  /// version) changes nothing.
  void twinKeyTake(String channelIdHex, Object? json) {
    if (json is! Map) return;
    final k = json['k'];
    if (k is! String) return;
    try {
      final key = DirectoryChannelKey.fromSecretKey(base64Decode(k));
      if (bytesToHex(key.channelId) != channelIdHex) return;
    } catch (_) {
      return;
    }
    final mine = _row(channelIdHex) ?? {};
    final other = Map<String, dynamic>.from(json);
    final a = _ownEntry(mine), b = _ownEntry(other);
    final keepOther = a == null || (b != null && b.counter > a.counter);
    _put(channelIdHex, {
      'k': k,
      if (keepOther && other['e'] is String) 'e': other['e'],
      if (keepOther && other['m'] is String) 'm': other['m'],
      if (!keepOther && mine['e'] is String) 'e': mine['e'],
      if (!keepOther && mine['m'] is String) 'm': mine['m'],
    });
  }

  // ── The admins (§16.3 "the publisher pseudonyms of its admins") ─────

  /// Owner's side: takes the role pseudonym [pseudonym] that member
  /// [memberHex] sent for [channel]. Taken only for a public channel this
  /// identity owns and holds the channel key of, from a member that is admin
  /// in it now, and only a 32-byte Ed25519 point of the main subgroup (the
  /// check `DirectoryEntry.verify` makes of every admin). Sends nothing: the
  /// entry is renewed at the next edge ([renewOwn]). Returns `true` when the
  /// pseudonym is kept (new or unchanged).
  bool adminTake(ChannelInfo channel, String ownHex, String memberHex,
      Uint8List pseudonym) {
    final id = channel.channelIdHex;
    if (!channel.isPublic ||
        channel.ownerNodeIdHex != ownHex ||
        memberHex == ownHex ||
        channel.members[memberHex]?.role != 'admin' ||
        keyOf(id) == null) {
      _log.info('moderation: admin pseudonym for ${_short(id)} from '
          '${_short(memberHex)} not taken (no admin of an own public channel)');
      return false;
    }
    if (pseudonym.length != 32 || !SodiumFFI().ed25519IsValidPoint(pseudonym)) {
      _log.warn('moderation: admin pseudonym for ${_short(id)} from '
          '${_short(memberHex)} refused (no valid key)');
      return false;
    }
    final hex = bytesToHex(pseudonym);
    final held = _adminRow(id);
    if (held[memberHex] == hex) return true;
    try {
      _store?.putEntry(areaAdmins, id, {...held, memberHex: hex});
    } catch (e) {
      _log.warn('moderation: admin pseudonym for ${_short(id)} not saved: $e');
      return false;
    }
    _log.info('moderation: admin pseudonym for ${_short(id)} from '
        '${_short(memberHex)} kept — the entry renews at the next edge');
    return true;
  }

  /// The pseudonyms the entry of [channel] names: those of the members that
  /// are admin in it now, without [ownerPseudonym], ascending, at most
  /// [DirectoryEntry.kMaxAdmins].
  List<Uint8List> adminsOf(ChannelInfo channel, {Uint8List? ownerPseudonym}) {
    final ownerHex = ownerPseudonym == null ? null : bytesToHex(ownerPseudonym);
    final hexes = <String>{
      for (final e in _adminRow(channel.channelIdHex).entries)
        if (e.value is String &&
            (e.value as String).length == 64 &&
            e.value != ownerHex &&
            channel.members[e.key]?.role == 'admin')
          e.value as String,
    }.toList()
      ..sort();
    return [
      for (final h in hexes.take(DirectoryEntry.kMaxAdmins)) hexToBytes(h),
    ];
  }

  /// Admin's side: what this identity last sent the owner for
  /// [channelIdHex] (`<owner hex>/<pseudonym hex>`), or `null`.
  String? adminSentOf(String channelIdHex) {
    try {
      final v = _store?.loadArea(areaAdminSent)[channelIdHex]?['v'];
      return v is String ? v : null;
    } catch (e) {
      _log.warn('moderation: sent admin pseudonym of ${_short(channelIdHex)} '
          'unreadable: $e');
      return null;
    }
  }

  /// Admin's side: keeps [value] as sent for [channelIdHex]; `null` forgets
  /// it (the role is gone — a later appointment sends again).
  void adminSentMark(String channelIdHex, String? value) {
    try {
      if (value == null) {
        _store?.removeEntry(areaAdminSent, channelIdHex);
      } else {
        _store?.putEntry(areaAdminSent, channelIdHex, {'v': value});
      }
    } catch (e) {
      _log.warn('moderation: sent admin pseudonym of ${_short(channelIdHex)} '
          'not saved: $e');
    }
  }

  Map<String, dynamic> _adminRow(String channelIdHex) {
    try {
      return Map<String, dynamic>.of(
          _store?.loadArea(areaAdmins)[channelIdHex] ?? const {});
    } catch (e) {
      _log.warn('moderation: admin pseudonyms of ${_short(channelIdHex)} '
          'unreadable: $e');
      return {};
    }
  }

  static bool _sameKeys(List<Uint8List> a, List<Uint8List> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (bytesToHex(a[i]) != bytesToHex(b[i])) return false;
    }
    return true;
  }

  // ── Storage ─────────────────────────────────────────────────────────

  Map<String, dynamic>? _row(String channelIdHex) {
    try {
      return _store?.loadArea(area)[channelIdHex];
    } catch (e) {
      _log.warn('moderation: channel key of ${_short(channelIdHex)} '
          'unreadable: $e');
      return null;
    }
  }

  void _put(String channelIdHex, Map<String, dynamic> row) {
    try {
      _store?.putEntry(area, channelIdHex, row);
    } catch (e) {
      _log.warn('moderation: channel key of ${_short(channelIdHex)} not '
          'saved: $e');
    }
  }

  static String _short(String h) => h.length > 16 ? h.substring(0, 16) : h;

  /// [text] cut to at most [bytes] bytes of UTF-8 on a character boundary,
  /// without surrounding white space.
  static String _clip(String text, int bytes) {
    var t = text.trim();
    while (utf8.encode(t).length > bytes) {
      t = t.substring(0, t.length - 1);
    }
    return t;
  }
}
