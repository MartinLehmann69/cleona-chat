// The encrypted storage of the invitation ledger (§21.4).
//
// WHY ENCRYPTED AND NOT ON THE SIDE. §21.4 is explicit: the local identity
// data lie under the seed-derived key, and "a ‚cache directory' …
// outside encryption is explicitly impermissible". The invitation ledger
// is exactly such a correlation target: it lists HOW MANY invitations a
// node holds open, with which label and since when. Whoever finds it in
// plaintext has the tag lines this node listens to (§15.3.2) — they can
// be computed from index and generation as soon as the seed is added,
// and already the NUMBER is information about the person.
//
// WHAT IS NOT IN THE STORAGE: no `K_inv(i)`, no invitation root, no
// seed. All of that is computed (`InviteLedger.keyFor`), none of it
// stored.
library;

import 'dart:convert';

import 'package:cleona/core/contact/invite_ledger.dart';
import 'package:cleona/core/storage/message_store.dart';
import 'package:mycelium/invitation.dart' show kGracePeriodSeconds;

/// Loads and writes the invitation ledger of an identity.
///
/// S366: until now the ledger lay as `invites.json.enc` per identity in
/// the profile and was rewritten completely on EVERY change. That is
/// exactly the pattern the storage is built against, and here it weighs
/// more heavily than elsewhere: **the ledger grows monotonically.**
/// `kMaxOpenInvites` (ten) caps only the OPEN invitations; revoked,
/// expired and generation-step-invalidated records remain, because
/// `byIndex` still needs them. An identity that invites over years thus
/// rewrites an ever longer ledger every time.
///
/// That is why [MessageStore.putEntry] stands here and not `replaceArea`:
/// an issuing costs two rows (the new record and the header), no matter
/// how long the ledger is.
///
/// [store] may be `null` — that is the UI proxy (IPC client), which has
/// no profile on disk. Then nothing happens, the same construction as in
/// `PollManager`.
class InviteStore {
  /// The profile directory of the identity (`~/.cleona/identities/<id>`).
  ///
  /// No longer needed for writing — the storage knows its own path.
  /// Remains, because callers and log lines pin the identity to it.
  final String profileDir;

  final MessageStore? _store;

  // `this._store` is still called `store` at the CALL SITE — since
  // language version 3.x Dart maps the private name onto the public one.
  // The call thus stays the same as in `PollManager` and `ChannelIndex`.
  InviteStore({required this.profileDir, this._store});

  /// The area in the table `state`.
  static const String area = 'invites';

  /// The header record: generation, highwater and the withdrawn
  /// generations. It carries a leading underscore so that it cannot
  /// collide with any record key — those look like `3:17`.
  static const String headerKey = '_';

  /// The key of ONE record.
  ///
  /// Generation AND index, although today the index alone would already
  /// be unique (`issue` keeps counting `highwater` across generation
  /// boundaries). That is intentional: `byIndex` asks for both, and a
  /// key that is only unique by chance is one that no longer is at the
  /// next rework.
  static String keyFor(InviteRecord rec) =>
      '${rec.generation}:${rec.index}';

  /// Loads the ledger. A missing ledger is an empty ledger — an identity
  /// that has never issued an invitation is the normal case and not an
  /// error.
  ///
  /// **An unreadable ledger is not.** An empty ledger at this point would
  /// not be a harmless loss: the next `issue()` would start at index 0
  /// again, and TWO invitations would get the same `K_inv(i)` — the same
  /// promise for two different people.
  ///
  /// ── THE DATA-LOSS LATCH, AND WHAT IT HANGS ON NOW ─────────────
  ///
  /// Until S366 it asked about the FILE: "`readJsonFile` returned `null`,
  /// but `invites.json.enc` is there" — i.e. unreadable instead of
  /// missing. After the switch this file no longer exists; the same latch
  /// would have stayed silently green and would no longer have held
  /// anything. It now measures the same statement on the new carrier: if
  /// there are rows in the storage (`countArea`) from which nevertheless
  /// no ledger can be built, it THROWS and does not start at 0.
  ///
  /// Two paths lead there, and both are covered:
  ///   1. the header record is missing while records are there,
  ///   2. `loadArea` returns nothing at all although `countArea > 0`
  ///      (a row whose payload cannot be unpacked — exactly the case
  ///      that `loadArea` silently skips).
  ///
  /// The failure is closed: if the storage itself throws, nobody here
  /// catches it; the error goes to the caller.
  InviteLedger load() {
    final s = _store;
    if (s == null) return InviteLedger(); // Stellvertreter-Betrieb (IPC)

    final lines = s.loadArea(area);
    final header = lines.remove(headerKey);

    if (header == null) {
      final present = s.countArea(area);
      if (present > 0) {
        throw StateError(
            'InviteStore: the area `$area` holds $present line(s), '
            'but no readable header record — NO fresh book is '
            'created. A fresh book would reset the invitation index to 0 '
            'and give a second invitation the same K_inv(i) '
            'as one already issued (v4.1 §15.3.1: "i monotonic '
            'per invitation").');
      }
      return InviteLedger();
    }

    // Path 2: the header is there, but the records got lost along the
    // way. `highwater` alone saves the index; the revocations and labels
    // would be gone, and a revoked invitation would be armed again after
    // the restart.
    final expected = s.countArea(area) - 1; // without the header
    if (lines.length < expected) {
      throw StateError(
          'InviteStore: the area `$area` holds $expected record '
          'line(s), of which only ${lines.length} can be unpacked — '
          'NO incomplete book is delivered. A missing '
          'record makes a revoked invitation live again '
          '(§15.3.3).');
    }

    // The storage does not guarantee any order. `byIndex` and `openAt`
    // search the list anyway, but an unsorted list makes every log line
    // and every test dependent on the row order — so it is sorted the
    // way the ledger came into being.
    final records = lines.values.toList()
      ..sort((a, b) {
        final ga = (a['g'] as int? ?? 0).compareTo(b['g'] as int? ?? 0);
        return ga != 0
            ? ga
            : (a['i'] as int? ?? 0).compareTo(b['i'] as int? ?? 0);
      });

    return InviteLedger.fromJson({...header, 'records': records});
  }

  /// Writes ONE record and the header.
  ///
  /// The path for every single change to the ledger — issuing,
  /// revocation, redemption. The header comes along because `highwater`
  /// and `generation` can change with the record, and a ledger with a
  /// new record but old `highwater` would assign the same index a second
  /// time at the next `issue()`.
  ///
  /// ORDER: first the record, then the header. If it breaks off in
  /// between, a record without increased `highwater` lies there — the
  /// next issuing burns it and keeps counting. The other way round, an
  /// increased `highwater` without a record would lie there, and the
  /// revocation of an already issued invitation would be lost.
  void persistRecord(InviteLedger ledger, InviteRecord rec) {
    final s = _store;
    if (s == null) return;
    s.putEntry(area, keyFor(rec), rec.toJson());
    s.putEntry(area, headerKey, _header(ledger));
  }

  /// Writes ONLY the header — generation and highwater.
  ///
  /// For recovery from the rescue bundle (§15.3.3, K-7):
  /// there `g_inv` and `highwater` move upwards without a single record
  /// coming into existence.
  void persistHead(InviteLedger ledger) {
    final s = _store;
    if (s == null) return;
    s.putEntry(area, headerKey, _header(ledger));
  }

  /// Writes the whole ledger.
  ///
  /// Deliberately WITHOUT `replaceArea`: that would first delete the area
  /// completely and rebuild it: a crash in the middle is covered by the
  /// transaction, but the full-state writer is the wrong path anyway for
  /// a monotonically growing collection. Here the rows are overwritten
  /// individually; nothing is deleted, because a record never disappears
  /// from the ledger.
  void save(InviteLedger ledger) {
    final s = _store;
    if (s == null) return;
    for (final rec in ledger.records) {
      s.putEntry(area, keyFor(rec), rec.toJson());
    }
    s.putEntry(area, headerKey, _header(ledger));
  }

  /// The header record — everything from [InviteLedger.toJson] except the
  /// records, which have their own rows.
  Map<String, dynamic> _header(InviteLedger ledger) {
    final j = ledger.toJson();
    j.remove('records');
    return j;
  }
}

// ── §14.7 Type 14 INVITE_LIST, §15.3 "Revocation" (S449 G-4) ─────────────
//
// The invitation list the own devices reconcile among themselves. What
// travels is the list of the mycelium invitation card (§15.2) — never a key
// and never a code: an invitation is named by its local identifier
// (`sha256(code)`, 16 hex digits), which every device that holds it computes
// alike, and which a device that does not hold it can only keep, not use.

/// The Type 14 payload version.
const int kInviteListVersion = 1;

/// More entries than this are no list of ours (≤ 10 standing, §15.3, plus
/// the live revocations) — the payload is refused.
const int kInviteListAtMost = 256;

/// One invitation in a Type 14 list (§14.7): `i`, `exp`, class, label,
/// revoked, time of the change.
class InviteListItem {
  const InviteListItem({
    required this.id,
    required this.expiryUnixSeconds,
    required this.open,
    this.label = '',
    this.revoked = false,
    this.atMs,
  });

  /// The local identifier (`sha256(code)`, 16 hex digits) — not the code.
  final String id;
  final int expiryUnixSeconds;

  /// The class: open (`o`) or for one person (`s`).
  final bool open;
  final String label;
  final bool revoked;

  /// The time of the change: the revocation, or the issue of a standing
  /// one; `null` where the sending device does not know it.
  final int? atMs;

  /// Still within expiry + 7 d (§15.3 "Expiry and the acceptance window are
  /// separate") — after that a request on it is refused anyway, and the
  /// entry leaves the list.
  bool liveAt(int nowUnixSeconds) =>
      nowUnixSeconds <= expiryUnixSeconds + kGracePeriodSeconds;

  InviteListItem asRevoked(int atMs) => InviteListItem(
      id: id,
      expiryUnixSeconds: expiryUnixSeconds,
      open: open,
      label: label,
      revoked: true,
      atMs: atMs);

  Map<String, dynamic> toJson() => {
        'i': id,
        'exp': expiryUnixSeconds,
        'c': open ? 'o' : 's',
        if (label.isNotEmpty) 'l': label,
        if (revoked) 'r': true,
        if (atMs != null) 'at': atMs,
      };

  static InviteListItem fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('invite list: item not an object');
    final id = raw['i'], exp = raw['exp'], c = raw['c'];
    final l = raw['l'] ?? '', r = raw['r'] ?? false, at = raw['at'];
    if (id is! String ||
        !RegExp(r'^[0-9a-f]{16}$').hasMatch(id) ||
        exp is! int ||
        (c != 'o' && c != 's') ||
        l is! String ||
        r is! bool ||
        (at != null && at is! int)) {
      throw FormatException('invite list: malformed item $raw');
    }
    return InviteListItem(
        id: id,
        expiryUnixSeconds: exp,
        open: c == 'o',
        label: l,
        revoked: r,
        atMs: at as int?);
  }
}

/// A Type 14 list. [back]: sent by a device that collected nothing for more
/// than 7 days at its start (§14.3 "Return"); it waits for an answer.
class InviteList {
  const InviteList(this.items, {this.back = false});

  final List<InviteListItem> items;
  final bool back;

  List<int> encode() => utf8.encode(jsonEncode({
        'v': kInviteListVersion,
        if (back) 'back': true,
        'items': [for (final i in items) i.toJson()],
      }));

  /// Throws [FormatException] on anything that is not a list of ours.
  static InviteList decode(List<int> bytes) {
    final Object? j;
    try {
      j = jsonDecode(utf8.decode(bytes));
    } catch (e) {
      throw FormatException('invite list: not JSON ($e)');
    }
    if (j is! Map || j['v'] != kInviteListVersion) {
      throw const FormatException('invite list: unknown version');
    }
    final raw = j['items'], back = j['back'] ?? false;
    if (raw is! List || raw.length > kInviteListAtMost || back is! bool) {
      throw const FormatException('invite list: malformed');
    }
    return InviteList([for (final r in raw) InviteListItem.fromJson(r)],
        back: back);
  }

  /// The identifiers this list names revoked and still live.
  Set<String> revokedAt(int nowUnixSeconds) => {
        for (final i in items)
          if (i.revoked && i.liveAt(nowUnixSeconds)) i.id
      };
}

/// What a device does with a Type 14 list [theirs], knowing the live
/// revocations [known] (§14.7 "in answer to a list that differs"):
///
///  * [adopt] — the revocations it does not know yet; it takes them at once;
///  * [answer] — it answers with its own list when it adopted one (the
///    answer is the confirmation, Twin-Sync carries no receipt, §9.2), when
///    it knows a revocation the list does not name, or when the list comes
///    from a device back after more than 7 days.
///
/// A list "differs" in its REVOCATIONS, never in the standing invitations:
/// a device does not take up an invitation it does not hold (without keys it
/// is useless), so a standing difference would stay forever and every answer
/// would draw the next one. With this reading two devices end after at most
/// one answer each.
({List<InviteListItem> adopt, bool answer}) inviteListCompare({
  required Set<String> known,
  required InviteList theirs,
  required int nowUnixSeconds,
}) {
  final named = theirs.revokedAt(nowUnixSeconds);
  final adopt = <String, InviteListItem>{
    for (final i in theirs.items)
      if (i.revoked && i.liveAt(nowUnixSeconds) && !known.contains(i.id)) i.id: i
  };
  final answer =
      adopt.isNotEmpty || theirs.back || known.any((id) => !named.contains(id));
  return (adopt: adopt.values.toList(), answer: answer);
}

/// One revocation this device knows: [own] — revoked here (then shown
/// "revoked, synchronization in progress" until every other device named it,
/// §15.3); [named] — the own devices that sent a list naming it revoked.
class InviteLineRevocation {
  InviteLineRevocation(this.item, {this.own = false, Set<String>? named})
      : named = named ?? <String>{};

  final InviteListItem item;
  final bool own;
  final Set<String> named;

  /// Still waiting for one of [others] (DeviceIDs, hex).
  bool pendingFor(Iterable<String> others) =>
      own && others.any((d) => !named.contains(d));
}

/// The own-device state of Type 14 in the identity's store (§21.4): the
/// known revocations with the devices that named them, the issue times of
/// standing invitations, the devices heard sending a Type 14, and the mark
/// "back, waiting for an answer". [store] `null` (IPC proxy): no-ops.
class InviteLineState {
  InviteLineState(this._store);

  final MessageStore? _store;

  static const String area = 'invite_line';
  static const String _backKey = '_back';

  Map<String, Map<String, dynamic>> _load() {
    final s = _store;
    return s == null ? const {} : s.loadArea(area);
  }

  /// The known revocations by identifier.
  Map<String, InviteLineRevocation> revocations() {
    final out = <String, InviteLineRevocation>{};
    for (final e in _load().entries) {
      if (!e.key.startsWith('r:')) continue;
      try {
        final named = e.value['named'];
        out[e.key.substring(2)] = InviteLineRevocation(
            InviteListItem.fromJson(e.value['item']),
            own: e.value['own'] == true,
            named: {if (named is List) ...named.whereType<String>()});
      } on FormatException {
        continue; // a row of ours that does not read is no revocation
      }
    }
    return out;
  }

  void keep(InviteLineRevocation r) => _store?.putEntry(area, 'r:${r.item.id}', {
        'item': r.item.toJson(),
        'own': r.own,
        'named': r.named.toList()..sort(),
      });

  /// The issue time of standing invitation [id], or `null`.
  int? issuedAt(String id) => _load()['s:$id']?['at'] as int?;

  void issued(String id, int atMs, int expiryUnixSeconds) =>
      _store?.putEntry(area, 's:$id', {'at': atMs, 'exp': expiryUnixSeconds});

  bool heard(String deviceId) => _load().containsKey('h:$deviceId');

  void hear(String deviceId) => _store?.putEntry(area, 'h:$deviceId', {});

  bool get back => _load().containsKey(_backKey);

  set back(bool on) {
    final s = _store;
    if (s == null) return;
    on
        ? s.putEntry(area, _backKey, {'at': DateTime.now().millisecondsSinceEpoch})
        : s.removeEntry(area, _backKey);
  }

  /// Drops what is past expiry + 7 d. Returns how many rows fell.
  int prune(int nowUnixSeconds) {
    final s = _store;
    if (s == null) return 0;
    var n = 0;
    for (final e in _load().entries) {
      final exp = e.key.startsWith('r:')
          ? (e.value['item'] is Map ? e.value['item']['exp'] : null)
          : e.key.startsWith('s:')
              ? e.value['exp']
              : null;
      if (exp is int && nowUnixSeconds > exp + kGracePeriodSeconds) {
        s.removeEntry(area, e.key);
        n++;
      }
    }
    return n;
  }
}
