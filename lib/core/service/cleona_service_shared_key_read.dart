// §16.3 "Directory", §16.2.5 steps 4 and 5 (S446 K8b) — the reader of a
// public channel.
//
// A reader is no member: it takes the reading material of the channel's held
// directory entry — the generation `g` with its 8-byte identifier, a day `d`
// with its day key `D_g(d)` from which it derives forward, `A_g`, the
// generation public key and the keeper list — into its shared-key state and
// collects as a member does (`cleona_service_shared_key_take.dart`). It
// receives no nudge and is known to no one in the channel.
//
// An entry with a higher counter replaces the material: a new generation is
// adopted, the earlier one stays readable for its 7 days (§16.2.5 "Leaving
// and removal"). The entry is read again only at an edge of the collection
// — start, network change, opening the channel — never on a clock (§5.4).
// A tombstone ends collecting (§16.4 "Verdict"): the state is dropped, what
// was collected stays in the conversation.
//
// The check of a post (step 5) — against the author key the post carries and
// that key's certificate under the generation public key of the entry — is
// in `_skTake`.

part of 'cleona_service.dart';

extension CleonaServiceSharedKeyRead on CleonaService {
  /// Whether [gid] is a public channel — its posts are signed by the
  /// certified author key alone (§16.3 "Posting").
  bool _skPublic(String gid) => _channels[gid]?.isPublic ?? false;

  /// Whether [hex] can be served on the shared key in [gid]: it showed the
  /// capability of §16.2.5, and in a public channel also that it takes a
  /// post signed by the author key alone ([kCapPublicChannel]) — a 4.2.8 or
  /// 4.2.9 member checks every post against the identity key and stays on
  /// pairwise legs there.
  bool _skCapableIn(String gid, String hex) {
    if (!_skCapable(hex)) return false;
    if (hex == identity.userIdHex || !_skPublic(gid)) return true;
    return (_capabilities[hex]?.$1 ?? 0) & kCapPublicChannel != 0;
  }

  /// Whether the public channel [gid] is tombstoned now.
  bool _skTombstoned(String gid) =>
      sharedKeyTombstoned?.call(gid) ?? _moderation.tombstonedNow(gid);

  /// Joining from the directory (`joinPublicChannel`): takes the reading
  /// material of [entry] and collects. Returns whether it was taken.
  bool _skJoinRead(String gid, DirectoryEntry entry) {
    if (!_skReadFrom(gid, entry)) return false;
    unawaited(_skCollect(gid, reason: 'joined'));
    return true;
  }

  /// Takes the reading material of [entry] into the state of [gid] when this
  /// identity reads the channel and the entry is newer than the one it read
  /// (§16.3 "A reader takes the reading material from the entry"). Not for
  /// the owner or an admin. A member whose keys came in 1:1 deliveries takes
  /// only a NEWER generation and stays a member ([_skMemberTakesNewer]).
  /// Returns whether it was taken.
  bool _skReadFrom(String gid, DirectoryEntry entry) {
    if (sharedKeyOff || entry.channelIdHex != gid || !_skPublic(gid)) {
      return false;
    }
    final role = _skRoles(gid)[identity.userIdHex];
    if (role == 'owner' || role == 'admin') return false;
    final held = _sk(gid);
    final counter = held?.directoryCounter;
    if (held != null && counter == null && held.generations.isNotEmpty) {
      return _skMemberTakesNewer(held, entry); // a member served on the shared key
    }
    if (counter != null && entry.counter <= counter) return false;
    final m = entry.reading;
    final s = _skOrNew(gid);
    s
      ..adopt(_skEntryGeneration(s, m))
      ..on = true
      ..keepers = [for (final k in m.keepers) Uint8List.fromList(k)]
      ..directoryCounter = entry.counter;
    _skSave(s);
    _log.info('shared key ${_skShort(gid)}: reads from the directory entry '
        '(counter ${entry.counter}, generation ${m.generation}, day ${m.day}, '
        '${m.keepers.length} keeper(s))');
    return true;
  }

  /// The generation [m] publishes, as [s] holds it or new from the material.
  SharedGeneration _skEntryGeneration(
      SharedKeyState s, DirectoryReadingMaterial m) {
    final g = s.byHead(m.generation, m.generationId) ??
        SharedGeneration(
          number: m.generation,
          id: m.generationId,
          keeperKey: m.keeperKey,
          generationPk: m.generationPk,
          day: m.day,
        );
    // A day key at or before d derives D_g(d) already; nothing backward.
    if (g.dayKey(m.day) == null) g.dayKeys[m.day] = Uint8List.fromList(m.dayKey);
    return g;
  }

  /// A member of a public channel served on the shared key (D-151 (5)):
  /// after a restored owner drew the next generation (§13.2.1), no 1:1
  /// delivery brings it — its posts are those of a channel on the shared key
  /// whose reading material its directory entry publishes (§16.3). The
  /// member takes a generation NEWER than the one it holds, never an older
  /// or the same one, with the keeper list of the entry; its posts are
  /// checked as a reader's are (`_skPublicPostHolds`: author key, its
  /// certificate under the generation public key of the entry). It stays a
  /// member: no directory counter, its role untouched, no reader rules.
  /// Returns whether it was taken.
  bool _skMemberTakesNewer(SharedKeyState s, DirectoryEntry entry) {
    final m = entry.reading;
    final c = s.current;
    if (c != null && m.generation <= c.number) return false;
    s
      ..adopt(_skEntryGeneration(s, m))
      ..on = true
      ..keepers = [for (final k in m.keepers) Uint8List.fromList(k)];
    _skSave(s);
    _log.info('shared key ${_skShort(s.gid)}: member takes the newer '
        'generation ${m.generation} of the directory entry (counter '
        '${entry.counter}, was ${c?.number}, ${m.keepers.length} keeper(s)) '
        '(§16.3)');
    return true;
  }

  /// At an edge of the collection of [gid]: on a tombstone reader and member
  /// stop collecting (§16.4 "Verdict") — a reader drops its state and does
  /// not take the reading material of the held entry again, a member keeps
  /// its keys. Otherwise a reader takes a newer directory entry, a member
  /// served on the shared key a newer generation from the held entry.
  /// Returns whether it collects on.
  bool _skReaderEdge(String gid) {
    final counter = _sk(gid)?.directoryCounter;
    if (_skPublic(gid) && _skTombstoned(gid)) {
      if (counter != null) {
        _skForget(gid);
        _log.info('shared key ${_skShort(gid)}: tombstoned — collecting ends '
            '(§16.4)');
      }
      return false;
    }
    if (counter == null) {
      if (_skPublic(gid)) {
        final e = _moderation.directory.entryOf(gid);
        if (e != null) _skReadFrom(gid, e);
      }
      return true;
    }
    final e = _moderation.directory.entryOf(gid);
    if (e != null && e.counter > counter) _skReadFrom(gid, e);
    return true;
  }
}
