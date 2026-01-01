/// The holdings of the recovery channel on this device (v4_2 §13.4.2,
/// §13.4.6, §16.0 "The recovery channel", §21.3.1; D-160). S448 P2, P2b.
///
/// ── WHAT IT DECIDES ───────────────────────────────────────────────────────
///
/// A holder cannot open a distress call — its signature is sealed — so it
/// keeps a call by form alone (`distressFormFault`, mycelium
/// `distress_call.dart`): version, size, issue minute at most 31 days old
/// and at most 10 minutes ahead. The proof of work of a deposit is checked
/// by the transport before the call reaches this store (`durable_serve.dart`).
/// A refused call goes into the REJECTED SET (§16.0) and is never fetched
/// again.
///
/// ── HOW LONG, HOW MUCH, WHAT GIVES WAY ────────────────────────────────────
///
///   * 31 days from the issue minute (§13.4.6). Nothing runs on a clock: a
///     call past its life leaves at the next read or write of this store and
///     joins the rejected set, so a neighbour that still names it does not
///     make this node fetch it again.
///   * Two bounds (§13.4.6 "Bounds", §21.3.1): the OPEN PARTS — 37 B with
///     identifier and deposit proof, [kOpenEntryBytes] — within 2 MB, and
///     the SEALED PARTS within 25 MB. When a bound is full the call with the
///     oldest issue minute gives way (§13.4.6 "Declared limit", §20.2
///     "Evicting beats blocking", owner S447 E-14) and joins the rejected
///     set; a newcomer older than everything held gives way at once.
///
/// ── DESKTOP AND PHONE (S448 P2b) ──────────────────────────────────────────
///
/// "Every device, a phone too, holds the open part of every call within
/// 2 MB; a desktop also holds the sealed part within 25 MB, and a phone
/// fetches the sealed part only of a call whose tag matches" (§16.0).
///
///   * A DESKTOP holds whole calls and names them with the size class of a
///     call (6); it hands out the whole (`0x92`) and the open part (`0x9A`).
///   * A PHONE ([phone]) fetches the open part of a named call (`0x9A` →
///     `0x9B`, [fetchOpenPart]) and holds it with the identifier the namer
///     gave — the hash of the whole call cannot be computed from 37 B; a
///     wrong hash only makes the later fetch of the whole fail its check. It
///     asks [tagMatches] — the candidate question of the contact side
///     (§13.4.4, P4): "does this tag belong to an accepted contact?". Only
///     then does it want the sealed part ([wantsWholeFrom]), from a namer
///     that named the call whole. It names an open part with size class 0,
///     so a desktop does not fetch the whole from it; it hands out the open
///     part, and a whole call only when it holds one. A deposit it does not
///     keep whole it answers `0x94` (`SystemObjectStock.offer`), keeping
///     the open part.
///
/// ── WHERE IT LIES ─────────────────────────────────────────────────────────
///
/// In the encrypted device database, areas [areaCalls] and [areaRejected],
/// one row per call, written when it changes (§4.5.3, §21.4.2). Without a
/// database the holdings live in memory only.
library;

import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/channels/system_object.dart'
    show minutesOf, sizeClassOf;
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/storage/encrypted_store.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex, hexToBytes;
import 'package:mycelium/distress_call.dart';
import 'package:mycelium/durable_id.dart';

/// The outcome of an offer; [reason] names why a call was refused. [whole]:
/// the call is held whole — a phone that keeps only the open part says
/// kept, not whole.
class DistressAdmission {
  final bool kept;
  final bool whole;
  final String? reason;
  const DistressAdmission.kept()
      : kept = true,
        whole = true,
        reason = null;
  const DistressAdmission.openOnly()
      : kept = true,
        whole = false,
        reason = null;
  const DistressAdmission.rejected(this.reason)
      : kept = false,
        whole = false;

  @override
  String toString() =>
      kept ? (whole ? 'kept' : 'kept, open part only') : 'rejected: $reason';
}

class _Call {
  /// The whole call, or its open part alone (a phone).
  final Uint8List bytes;
  final String hashHex;
  final int issueMinute;

  /// When this node accepted it (minutes) — the age it names (§16.0).
  final int acceptedMinutes;

  /// Phone: whether its tag belongs to an accepted contact, once asked.
  bool? matched;
  _Call(this.bytes, this.hashHex, this.issueMinute, this.acceptedMinutes);

  bool get whole => bytes.length > kDistressOpenBytes;
  int get sealedBytes => whole ? bytes.length - kDistressOpenBytes : 0;
}

class DistressStore {
  /// The kind in the identifier's kind byte (high nibble): a call.
  static const int kindCall = 1;

  /// Open part + identifier hash + deposit proof (§13.4.6: "about 70 B").
  static const int kOpenEntryBytes = kDistressOpenBytes + 16 + 16;

  /// 2 MB of open parts on every platform (§21.3.1).
  static const int kOpenBudget = 2 * 1024 * 1024;

  /// 25 MB of sealed parts on a desktop (§21.3.1).
  static const int kSealedBudget = 25 * 1024 * 1024;

  /// The rejected set: at most so many, the oldest leave (§16.0).
  static const int kRejectedAtMost = 100000;

  static const String areaCalls = 'recovery_calls';
  static const String areaRejected = 'recovery_rejected';
  static const String _rootLabel = 'cleona-recovery-root-v1';

  final EncryptedStore? _db;
  final DateTime Function() _now;
  final CLogger _log;
  final int _openBudget;
  final int _sealedBudget;

  /// This device is a phone: open parts of every call, the sealed part only
  /// of a call whose tag matches (§16.0).
  final bool phone;

  /// A call was kept whole — the contact side compares its tag with the
  /// contacts (§13.4.4). Unset: nobody listens.
  void Function(Uint8List call)? onKept;

  /// Phone: the candidate question of the contact side (§13.4.4, P4) —
  /// whether [open]'s tag belongs to an accepted contact. Unset: no call
  /// matches, the phone holds open parts only.
  bool Function(DistressOpen open)? tagMatches;

  final Map<String, _Call> _held = {};

  /// Oldest issue minute first — the order in which calls give way.
  final SplayTreeMap<String, _Call> _byAge = SplayTreeMap();
  final LinkedHashMap<String, int> _rejected = LinkedHashMap();
  int _sealed = 0;

  /// The budgets are replaced only so that a smoke can fill a bound
  /// without megabytes.
  DistressStore({
    EncryptedStore? store,
    DateTime Function()? clock,
    String? profileDir,
    this.phone = false,
    int? openBudgetForTests,
    int? sealedBudgetForTests,
  })  : _db = store,
        _now = clock ?? DateTime.now,
        _openBudget = openBudgetForTests ?? kOpenBudget,
        _sealedBudget = sealedBudgetForTests ?? kSealedBudget,
        _log = CLogger.get('recovery', profileDir: profileDir);

  int get _nowMinutes => minutesOf(_now());

  static String _ageKey(_Call c) =>
      '${c.issueMinute.toString().padLeft(10, '0')}:${c.hashHex}';

  // ── Queries ─────────────────────────────────────────────────────────

  int get heldCount {
    _expire();
    return _held.length;
  }

  int get rejectedCount => _rejected.length;
  int get sealedBytes => _sealed;
  int get openBytes => _held.length * kOpenEntryBytes;

  /// Held or rejected — what the transport does not fetch again. A phone's
  /// open part whose tag matches does not count: its whole is still wanted
  /// (§16.0), so the next namer of the whole call is fetched from.
  bool knows(Uint8List hash) {
    final h = bytesToHex(hash);
    final c = _held[h];
    if (c != null) return c.whole || !_matches(c);
    return _rejected.containsKey(h);
  }

  bool isHeld(Uint8List hash) {
    _expire();
    return _held.containsKey(bytesToHex(hash));
  }

  /// Held whole (a desktop: every held call).
  bool isHeldWhole(Uint8List hash) {
    _expire();
    return _held[bytesToHex(hash)]?.whole ?? false;
  }

  bool isRejected(Uint8List hash) => _rejected.containsKey(bytesToHex(hash));

  /// The whole call for handing out (`0x92`), or `null` — an open part
  /// alone is never handed out as the object.
  Uint8List? callOf(Uint8List hash) {
    _expire();
    final c = _held[bytesToHex(hash)];
    return c != null && c.whole ? c.bytes : null;
  }

  /// The open part of a held call for handing out (`0x9B`), or `null`.
  Uint8List? openPartOf(Uint8List hash) {
    _expire();
    final c = _held[bytesToHex(hash)];
    return c == null ? null : Uint8List.sublistView(c.bytes, 0, kDistressOpenBytes);
  }

  /// Every call held whole, oldest issue minute first.
  List<Uint8List> calls() {
    _expire();
    return [for (final c in _byAge.values) if (c.whole) c.bytes];
  }

  /// Identifiers held, newest accepted first, with the age this node
  /// states; [sinceHours] keeps only those at most so old. An open part
  /// alone carries size class 0, a whole call class 6.
  List<DurableId> identifiers({int? sinceHours}) {
    _expire();
    final now = _nowMinutes;
    final list = _held.values.toList()
      ..sort((a, b) {
        final c = b.acceptedMinutes.compareTo(a.acceptedMinutes);
        return c != 0 ? c : a.hashHex.compareTo(b.hashHex);
      });
    return [
      for (final c in list)
        if (sinceHours == null || (now - c.acceptedMinutes) ~/ 60 <= sinceHours)
          DurableId(kChannelRecovery, ((now - c.acceptedMinutes) ~/ 60).clamp(0, 0xFFFF),
              kindSizeOf(c.bytes.length), hexToBytes(c.hashHex)),
    ];
  }

  /// The kind byte a call's identifier carries.
  static int kindSizeOf(int length) => (kindCall << 4) | sizeClassOf(length);

  static bool _isCall(DurableId id) =>
      id.channel == kChannelRecovery && id.kindSize >> 4 == kindCall;

  /// Whether [id] was named by a node that holds the call whole (size class
  /// of a call: 4,891 and 4,941 B both fall into class 6, up to 8 KB).
  static bool namedWhole(DurableId id) =>
      _isCall(id) && (id.kindSize & 0x0F) == sizeClassOf(kDistressCallAtMost);

  /// Whether [id] was named by a node that holds only its open part.
  static bool namedOpen(DurableId id) =>
      _isCall(id) && (id.kindSize & 0x0F) == sizeClassOf(kDistressOpenBytes);

  /// Whether this holder would fetch [id] before fetching it: a desktop a
  /// call named whole; a phone also one named by its open part — except a
  /// call whose open part it holds and whose tag matches: that it fetches
  /// only from a namer of the whole.
  bool wouldKeep(DurableId id) {
    if (!phone) return namedWhole(id);
    final c = _held[bytesToHex(id.hash)];
    if (c != null && !c.whole && _matches(c)) return namedWhole(id);
    return namedWhole(id) || namedOpen(id);
  }

  /// Whether a named [id] is fetched by its open part only (`0x9A`): on a
  /// phone, unless its tag matched — then the whole is wanted.
  bool fetchOpenPart(DurableId id) => phone && !wantsWholeFrom(id);

  /// Whether the whole call of [id] is wanted from a node that named it so:
  /// a phone holds its open part, the tag matches, and [id] was named whole.
  bool wantsWholeFrom(DurableId id) {
    if (!phone || !namedWhole(id)) return false;
    final c = _held[bytesToHex(id.hash)];
    return c != null && !c.whole && _matches(c);
  }

  /// The tag check of the contact side, asked once per call.
  bool _matches(_Call c) {
    final m = c.matched;
    if (m != null) return m;
    final ask = tagMatches;
    if (ask == null) return false; // not wired yet: asked again later
    final open = DistressOpen.read(c.bytes);
    return c.matched = open != null && ask(open);
  }

  /// SHA-256 over a label, the channel and the sorted 16 B hashes of every
  /// call held AND rejected (§16.0). Age is not part of it; a call that
  /// expires moves from held to rejected and leaves the root unchanged.
  Uint8List stateRoot() {
    _expire();
    final all = <String>{..._held.keys, ..._rejected.keys}.toList()..sort();
    final b = BytesBuilder(copy: false)
      ..add(utf8.encode(_rootLabel))
      ..addByte(kChannelRecovery);
    for (final h in all) {
      b.add(hexToBytes(h));
    }
    return SodiumFFI().sha256(b.toBytes());
  }

  // ── Admission ───────────────────────────────────────────────────────

  /// A fetched or deposited call (§16.0): kept, or rejected into the
  /// rejected set. A phone keeps only the open part of a call whose tag
  /// does not match ([DistressAdmission.openOnly]); a call whose open part
  /// it holds and whose tag matches it now holds whole.
  DistressAdmission offer(Uint8List call) {
    _expire();
    final hashHex = bytesToHex(objectHash(call));
    final present = _held[hashHex];
    if (present != null && present.whole) return const DistressAdmission.kept();
    if (_rejected.containsKey(hashHex)) {
      return const DistressAdmission.rejected('rejected before');
    }
    final now = _nowMinutes;
    final fault = distressFormFault(call, now);
    if (fault != null) {
      if (present != null) return const DistressAdmission.openOnly();
      return _reject(hashHex, fault);
    }
    final open = DistressOpen.read(call)!;
    if (present != null && !_same(present.bytes, call, kDistressOpenBytes)) {
      return const DistressAdmission.openOnly(); // not the call it named
    }
    final whole = !phone ||
        _matches(present ?? _Call(call, hashHex, open.issueMinute, now));
    if (present != null && !whole) return const DistressAdmission.openOnly();
    if (present != null) _remove(present);
    final c = _Call(
        Uint8List.fromList(whole ? call : call.sublist(0, kDistressOpenBytes)),
        hashHex, open.issueMinute, present?.acceptedMinutes ?? now);
    if (phone && tagMatches != null) c.matched = whole;
    final r = _admit(c);
    if (!r.kept || !whole) return r;
    onKept?.call(c.bytes);
    return const DistressAdmission.kept();
  }

  /// The open part of the call [hash] names, fetched by a phone (`0x9B`):
  /// kept by form — version, issue minute — or rejected into the rejected
  /// set. A desktop holds whole calls only and takes none.
  DistressAdmission offerOpen(Uint8List hash, Uint8List open) {
    _expire();
    final hashHex = bytesToHex(hash);
    if (_held.containsKey(hashHex)) {
      return _held[hashHex]!.whole
          ? const DistressAdmission.kept()
          : const DistressAdmission.openOnly();
    }
    if (_rejected.containsKey(hashHex)) {
      return const DistressAdmission.rejected('rejected before');
    }
    if (!phone || hash.length != kIdentifierHashBytes) {
      return const DistressAdmission.rejected('whole calls only');
    }
    final fault = _openFault(open, _nowMinutes);
    if (fault != null) return _reject(hashHex, fault);
    final c = _Call(Uint8List.fromList(open), hashHex,
        DistressOpen.read(open)!.issueMinute, _nowMinutes);
    final r = _admit(c);
    if (r.kept) _matches(c);
    return r.kept ? const DistressAdmission.openOnly() : r;
  }

  /// The form of an open part alone: length, version, issue minute.
  static String? _openFault(Uint8List open, int nowMinute) {
    if (open.length != kDistressOpenBytes) return 'open part of ${open.length} B';
    final o = DistressOpen.read(open)!;
    if (o.version != kDistressVersion) return 'version ${o.version} unknown';
    if (o.issueMinute > nowMinute + kDistressAheadMinutes) {
      return 'issue minute ${o.issueMinute - nowMinute} min ahead';
    }
    if (nowMinute - o.issueMinute > kDistressLifetimeMinutes) {
      return 'older than 31 days';
    }
    return null;
  }

  DistressAdmission _admit(_Call c) {
    _add(c);
    _persist(c);
    _fit();
    if (!_held.containsKey(c.hashHex)) {
      return const DistressAdmission.rejected('bound full, oldest gives way');
    }
    return c.whole
        ? const DistressAdmission.kept()
        : const DistressAdmission.openOnly();
  }

  void _add(_Call c) {
    _held[c.hashHex] = c;
    _byAge[_ageKey(c)] = c;
    _sealed += c.sealedBytes;
  }

  void _remove(_Call c) {
    _held.remove(c.hashHex);
    _byAge.remove(_ageKey(c));
    _sealed -= c.sealedBytes;
    try {
      _db?.removeEntry(areaCalls, c.hashHex);
    } catch (e) {
      _log.warn('recovery: remove call failed: $e');
    }
  }

  /// The oldest issue minute gives way while a bound is exceeded.
  void _fit() {
    while (_held.isNotEmpty &&
        (openBytes > _openBudget || _sealed > _sealedBudget)) {
      final oldest = _byAge.values.first;
      _remove(oldest);
      _reject(oldest.hashHex, 'bound full, oldest gives way');
    }
  }

  /// Calls past 31 days leave — at a read or write, never on a clock.
  void _expire() {
    final now = _nowMinutes;
    while (_byAge.isNotEmpty &&
        now - _byAge.values.first.issueMinute > kDistressLifetimeMinutes) {
      final c = _byAge.values.first;
      _remove(c);
      _reject(c.hashHex, 'older than 31 days');
    }
  }

  DistressAdmission _reject(String hashHex, String reason) {
    _rejected.remove(hashHex);
    _rejected[hashHex] = _nowMinutes;
    try {
      _db?.putEntry(areaRejected, hashHex, {'t': _rejected[hashHex]});
    } catch (e) {
      _log.warn('recovery: persist rejection failed: $e');
    }
    while (_rejected.length > kRejectedAtMost) {
      final first = _rejected.keys.first;
      _rejected.remove(first);
      try {
        _db?.removeEntry(areaRejected, first);
      } catch (_) {}
    }
    _log.debug('recovery: ${hashHex.substring(0, 8)} rejected: $reason');
    return DistressAdmission.rejected(reason);
  }

  // ── Persistence ─────────────────────────────────────────────────────

  void _persist(_Call c) {
    try {
      _db?.putEntry(areaCalls, c.hashHex,
          {'b': base64Encode(c.bytes), 'a': c.acceptedMinutes});
    } catch (e) {
      _log.warn('recovery: persist call failed: $e');
    }
  }

  /// Loads the holdings. The hash of a whole call is recomputed from the
  /// bytes, never taken from the key; an open part alone keeps the key it
  /// was named under (a phone). A row that no longer passes the form is
  /// dropped.
  void load() {
    final db = _db;
    if (db == null) return;
    try {
      final rejected = db.loadArea(areaRejected).entries.toList()
        ..sort((a, b) => ((a.value['t'] as num?) ?? 0)
            .compareTo((b.value['t'] as num?) ?? 0));
      for (final e in rejected) {
        _rejected[e.key] = (e.value['t'] as num?)?.toInt() ?? 0;
      }
      final now = _nowMinutes;
      for (final e in db.loadArea(areaCalls).entries) {
        try {
          final bytes = base64Decode(e.value['b'] as String);
          final openOnly = bytes.length == kDistressOpenBytes;
          final bad = openOnly
              ? !phone || e.key.length != 2 * kIdentifierHashBytes ||
                  _openFault(bytes, now) != null
              : bytesToHex(objectHash(bytes)) != e.key ||
                  distressFormFault(bytes, now) != null;
          if (bad) {
            db.removeEntry(areaCalls, e.key);
            continue;
          }
          _add(_Call(bytes, e.key, DistressOpen.read(bytes)!.issueMinute,
              (e.value['a'] as num?)?.toInt() ?? now));
        } catch (_) {/* skip a damaged row */}
      }
      _fit();
    } catch (e) {
      _log.warn('recovery: load failed: $e');
    }
  }
}

/// Whether the first [n] bytes of [a] and [b] agree.
bool _same(Uint8List a, Uint8List b, int n) {
  if (a.length < n || b.length < n) return false;
  for (var i = 0; i < n; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
