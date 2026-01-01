// §18.1.5 — the calendar copy at contacts: writing it (owner side) and
// keeping it (holder side).
//
// Owner side. Two kinds of copy, both written on change and never on a
// clock (§5.4): the Free/Busy copy at every contact the user released
// Free/Busy for, and the full copy at three contacts that showed the
// capability bit. A change of an event appends to every copy it concerns; a
// copy whose entries held exceed twice the live ones is rewritten whole.
// What was placed where is kept in the identity's store, area
// [kCopyOutArea], so that a restart neither forgets a copy nor sends one
// again.
//
// Holder side. A Free/Busy copy lies in the identity's store, area
// [kPeerArea], one entry per contact — the contact released it to be read.
// A full copy lies in the device database, area [kHeldArea], under its
// value alone: one meta row `<value>` and one row per entry
// `<value>/<index>`. The sender is not recorded with it.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/calendar/calendar_copy.dart';
import 'package:cleona/core/calendar/calendar_manager.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/service/harvest_event.dart';
import 'package:cleona/core/service/service_context.dart';
import 'package:cleona/core/service/service_types.dart'
    show CalendarEvent, FreeBusySettings;
import 'package:cleona/core/service/shared_key_state.dart';
import 'package:cleona/core/storage/device_store.dart';
import 'package:cleona/core/util/hex.dart';
import 'package:cleona/generated/proto/app_payloads.pb.dart' as proto;
import 'package:cleona/generated/proto/transport.pb.dart' as proto;
import 'package:fixnum/fixnum.dart';

/// Owner side: what was placed in which copy (identity store).
const String kCopyOutArea = 'calendar_copy_out';

/// Owner side, after a recovery (§13.5.2): the sequence number of the full
/// copy taken back and the events it brought — one entry (identity store).
/// Its own area: [kCopyOutArea] holds only copy keys.
const String kCopyRestoredArea = 'calendar_copy_restored';

/// Holder side: the Free/Busy copies of contacts (identity store).
const String kPeerArea = 'calendar_peer';

/// Holder side: the full copies this device keeps (device database).
const String kHeldArea = 'calendar_copies';

class CalendarCopyService {
  CalendarCopyService(this._ctx, this._cal, {required this.capabilitiesOf});

  final ServiceContext _ctx;
  final CalendarManager _cal;

  /// Capability bits and device class a contact showed (§16.2.5).
  final (int, int) Function(String contactHex) capabilitiesOf;

  /// The clock; replaced in tests.
  DateTime Function() now = DateTime.now;

  late final CLogger _log;
  final Set<String> _pending = {};
  bool _pendingAll = false;
  bool _flushScheduled = false;

  void init() {
    _log = CLogger.get('calendar-copy', profileDir: _ctx.identity.profileDir);
    _cal.onEventChanged = eventChanged;
    _dropOrphans();
  }

  // ── Keys of this identity ───────────────────────────────────────────

  Uint8List? get _calKey {
    final seed = _ctx.identity.masterSeed;
    final idx = _ctx.identity.hdIndex;
    if (seed == null || idx == null) return null;
    return calendarKey(seed, idx);
  }

  bool _accepted(String hex) => _ctx.contacts[hex]?.status == 'accepted';

  // ── Owner side: settings ────────────────────────────────────────────

  bool isReleased(String contactHex) =>
      _cal.freeBusySettings.released.contains(contactHex);

  Future<void> setRelease(String contactHex, bool released) async {
    final set = _cal.freeBusySettings.released;
    final changed = released ? set.add(contactHex) : set.remove(contactHex);
    if (!changed) return;
    _cal.saveSettings();
    _log.info('Free/Busy release ${released ? 'granted to' : 'withdrawn from'} '
        '${shortHex(contactHex)}');
    await reconcile();
  }

  /// Sets the default level and the per-contact overrides. The releases are
  /// not part of a settings write — they change only through [setRelease]
  /// — so a writer that knows nothing of them (an older surface, a test)
  /// cannot withdraw them silently and leave a copy standing at the
  /// contact. A changed override rewrites the copies it concerns
  /// ([reconcile], level signature).
  Future<void> setSettings(FreeBusySettings settings) async {
    _cal.freeBusySettings = FreeBusySettings(
      defaultLevel: settings.defaultLevel,
      contactOverrides: settings.contactOverrides,
      released: _cal.freeBusySettings.released,
    );
    _cal.saveSettings();
    await reconcile();
  }

  // ── Owner side: changes ─────────────────────────────────────────────

  /// [CalendarManager.onEventChanged]: one event ([eventId]) or the whole
  /// stock (null) changed. Changes made in one go are sent together.
  void eventChanged(String? eventId) {
    if (eventId == null) {
      _pendingAll = true;
    } else {
      _pending.add(eventId);
    }
    if (_flushScheduled) return;
    _flushScheduled = true;
    scheduleMicrotask(() async {
      _flushScheduled = false;
      await flush();
    });
  }

  Map<String, Map<String, dynamic>> _out() {
    try {
      return _ctx.store.loadArea(kCopyOutArea);
    } catch (e) {
      _log.warn('copy state unreadable: $e');
      return {};
    }
  }

  void _putOut(String key, Map<String, dynamic> v) {
    try {
      _ctx.store.putEntry(kCopyOutArea, key, v);
    } catch (e) {
      _log.warn('copy state not written ($key): $e');
    }
  }

  void _removeOut(String key) {
    try {
      _ctx.store.removeEntry(kCopyOutArea, key);
    } catch (_) {}
  }

  /// The record of [eventId] for the copy [copyKey] — `null` when the event
  /// does not belong in that copy (absent, hidden, cancelled).
  Map<String, dynamic>? _recordFor(String copyKey, String eventId) {
    final e = _cal.events[eventId];
    if (e == null) return null;
    if (copyKey.startsWith('fb/')) {
      return freeBusyRecord(e, _cal.freeBusyLevelFor(e, copyKey.substring(3)));
    }
    return fullRecord(e);
  }

  /// Sends what is pending to every copy it concerns.
  Future<void> flush() async {
    if (_ctx.reducedMode) return; // kept pending; sent once reduced mode ends
    final all = _pendingAll;
    final ids = Set<String>.from(_pending);
    _pendingAll = false;
    _pending.clear();
    if (!all && ids.isEmpty) return;
    for (final entry in _out().entries) {
      final key = entry.key;
      final st = entry.value;
      if (all) {
        await _rewrite(key, st, initial: false);
        continue;
      }
      final placed = Map<String, dynamic>.from(st['ids'] as Map? ?? const {});
      final newEntries = <Uint8List>[];
      for (final id in ids) {
        final rec = _recordFor(key, id);
        final ev = _cal.events[id];
        if (rec == null) {
          if (!placed.containsKey(id)) continue;
          newEntries.addAll(encodeRecord(tombstoneRecord(id)));
          placed.remove(id);
        } else {
          // A change of an event never placed goes in only while it lies
          // ahead (§18.1.5: the copy holds events from its placement on).
          if (!placed.containsKey(id) && (ev == null || !isFutureEvent(ev, now()))) {
            continue;
          }
          final parts = encodeRecord(rec);
          newEntries.addAll(parts);
          placed[id] = parts.length;
        }
      }
      if (newEntries.isEmpty) continue;
      final live = placed.values.fold<int>(0, (a, b) => a + (b as int));
      final held = (st['held'] as int? ?? 0) + newEntries.length;
      st['ids'] = placed;
      // Compaction needs live entries: a rewrite down to nothing would show
      // the holder that the last change was a deletion (E-4). With no live
      // entry, tombstones append until the bound forces the rewrite.
      if ((live > 0 && held > 2 * live) || held > kCalendarCopyMaxEntries) {
        await _rewrite(key, st, initial: false);
      } else if (await _send(key, st, newEntries, rewrite: false)) {
        st['held'] = held;
        st.remove('dirty');
        _putOut(key, st);
      } else {
        _markDirty(key, st);
      }
    }
  }

  /// Writes the copy [key] whole: on [initial] all future events (§18.1.5
  /// "all future events — not past ones"), otherwise what it holds live
  /// (compaction).
  Future<void> _rewrite(String key, Map<String, dynamic> st,
      {required bool initial}) async {
    // Initial: the future events. Otherwise also what the copy holds and
    // still exists — a past event placed earlier stays in the copy.
    final ids = <String>{
      for (final e in _cal.events.values)
        if (isFutureEvent(e, now())) e.eventId,
      if (!initial)
        for (final id in (st['ids'] as Map? ?? const {}).keys)
          if (_cal.events.containsKey(id)) id as String,
    }.toList();
    final placed = <String, dynamic>{};
    final entries = <Uint8List>[];
    for (final id in ids) {
      final rec = _recordFor(key, id);
      if (rec == null) continue;
      final parts = encodeRecord(rec);
      if (entries.length + parts.length > kCalendarCopyMaxEntries) {
        _log.warn('copy $key: bound of $kCalendarCopyMaxEntries entries '
            'reached — ${ids.length - placed.length} events not placed');
        break;
      }
      entries.addAll(parts);
      placed[id] = parts.length;
    }
    st['ids'] = placed;
    if (await _send(key, st, entries, rewrite: true)) {
      st['held'] = entries.length;
      st.remove('dirty');
      _putOut(key, st);
    } else {
      _markDirty(key, st);
    }
  }

  /// A write that did not go out: the copy is rewritten whole at the next
  /// [reconcile] (start, release, contact or capability change), so that no
  /// change is lost and none waits for the next change of the same event.
  void _markDirty(String key, Map<String, dynamic> st) {
    st['dirty'] = true;
    _putOut(key, st);
  }

  /// Sends [entries] to the holder of copy [key]. Returns whether it went.
  Future<bool> _send(String key, Map<String, dynamic> st, List<Uint8List> entries,
      {required bool rewrite}) async {
    final msg = proto.CalendarCopyWrite()
      ..rewrite = rewrite
      ..writtenAt = Int64(now().millisecondsSinceEpoch);
    String holder;
    if (key.startsWith('fb/')) {
      holder = key.substring(3);
      msg
        ..kind = proto.CalendarCopyKind.CC_FREE_BUSY
        ..entries.addAll(entries);
    } else {
      final calKey = _calKey;
      if (calKey == null) return false;
      holder = st['holder'] as String;
      final slot = int.parse(key.substring(5));
      final box = calendarBoxKey(calKey, slot);
      final value = calendarValue(box.pk);
      final sealed = [for (final e in entries) sealEntry(e, calKey)];
      final seq = _nextSeq(st);
      final sig = SodiumSigner.sign(
          calendarSignatureInput(
              op: kCalendarOpWrite,
              value: value,
              seq: seq,
              rewrite: rewrite,
              entries: sealed),
          box.sk);
      msg
        ..kind = proto.CalendarCopyKind.CC_FULL
        ..entries.addAll(sealed)
        ..value = value
        ..boxPk = box.pk
        ..seq = Int64(seq)
        ..signature = sig;
      st['seq'] = seq;
    }
    try {
      await _ctx.sendEncryptedPayload(hexToBytes(holder),
          proto.MessageType.MT_CALENDAR_COPY_WRITE,
          Uint8List.fromList(msg.writeToBuffer()));
      _log.info('copy $key → ${shortHex(holder)}: ${entries.length} '
          '${rewrite ? 'entries (rewrite)' : 'entries appended'}');
      return true;
    } catch (e) {
      _log.warn('copy $key → ${shortHex(holder)} not sent: $e');
      return false;
    }
  }

  /// The next sequence number of a full copy: above the last one sent and
  /// not below the clock in milliseconds. Every own device writes the
  /// copies (§18.1.5) under the same value; a counter of its own would have
  /// a holder refuse the writes of the device whose counter lags.
  int _nextSeq(Map<String, dynamic> st) {
    final last = st['seq'] as int? ?? 0;
    final clock = now().millisecondsSinceEpoch;
    return last + 1 > clock ? last + 1 : clock;
  }

  Future<void> _sendDelete(String key, Map<String, dynamic> st) async {
    final msg = proto.CalendarCopyDelete();
    String holder;
    if (key.startsWith('fb/')) {
      holder = key.substring(3);
      msg.kind = proto.CalendarCopyKind.CC_FREE_BUSY;
    } else {
      final calKey = _calKey;
      if (calKey == null) return;
      holder = st['holder'] as String;
      final box = calendarBoxKey(calKey, int.parse(key.substring(5)));
      final value = calendarValue(box.pk);
      final seq = _nextSeq(st);
      msg
        ..kind = proto.CalendarCopyKind.CC_FULL
        ..value = value
        ..boxPk = box.pk
        ..seq = Int64(seq)
        ..signature = SodiumSigner.sign(
            calendarSignatureInput(op: kCalendarOpDelete, value: value, seq: seq),
            box.sk);
    }
    if (!_accepted(holder)) return; // no longer a contact: nothing reaches it
    try {
      await _ctx.sendEncryptedPayload(hexToBytes(holder),
          proto.MessageType.MT_CALENDAR_COPY_DELETE,
          Uint8List.fromList(msg.writeToBuffer()));
      _log.info('copy $key deleted at ${shortHex(holder)}');
    } catch (e) {
      _log.warn('copy $key: delete at ${shortHex(holder)} not sent: $e');
    }
  }

  // ── Owner side: who holds what ──────────────────────────────────────

  /// Brings the copies in line with the releases, the contacts and the
  /// capabilities shown: writes a copy where one is owed, deletes one where
  /// a release was withdrawn or a holder replaced. Sends nothing when all is
  /// in place.
  Future<void> reconcile() async {
    if (_ctx.reducedMode) return;
    final out = _out();
    final settings = _cal.freeBusySettings;

    // Copies whose last write did not go out.
    for (final e in out.entries) {
      if (e.value['dirty'] == true) await _rewrite(e.key, e.value, initial: false);
    }

    // Free/Busy copies.
    for (final hex in settings.released) {
      if (!_accepted(hex)) continue;
      final key = 'fb/$hex';
      final sig = _levelSignature(hex);
      final st = out[key];
      if (st == null || st['lv'] != sig) {
        final fresh = <String, dynamic>{'lv': sig, 'ids': <String, dynamic>{}};
        await _rewrite(key, fresh, initial: true);
      }
    }
    for (final key in out.keys.where((k) => k.startsWith('fb/')).toList()) {
      final hex = key.substring(3);
      if (!settings.released.contains(hex) || !_accepted(hex)) {
        await _sendDelete(key, out[key]!);
        _removeOut(key);
      }
    }

    // Full copies: three holders among contacts that showed the bit,
    // desktops before phones.
    if (_calKey == null) return;
    final eligible = _ctx.contacts.keys.where((h) {
      if (!_accepted(h)) return false;
      return capabilitiesOf(h).$1 & kCapCalendarCopy != 0;
    }).toList()
      ..sort((a, b) {
        final ca = capabilitiesOf(a).$2 == kClassDesktop ? 0 : 1;
        final cb = capabilitiesOf(b).$2 == kClassDesktop ? 0 : 1;
        return ca != cb ? ca - cb : a.compareTo(b);
      });
    final current = <int, String>{};
    for (var slot = 0; slot < kCalendarCopyHolders; slot++) {
      final st = out['full/$slot'];
      if (st != null) current[slot] = st['holder'] as String;
    }
    for (var slot = 0; slot < kCalendarCopyHolders; slot++) {
      final key = 'full/$slot';
      final holder = current[slot];
      if (holder != null && eligible.contains(holder)) continue;
      final taken = current.values.toSet();
      final next = eligible.where((h) => !taken.contains(h)).firstOrNull;
      final old = out[key];
      if (holder != null && old != null) {
        await _sendDelete(key, old);
        _removeOut(key);
        current.remove(slot);
      }
      if (next == null) continue;
      current[slot] = next;
      final st = <String, dynamic>{
        'holder': next,
        'seq': old?['seq'] as int? ?? 0,
        'ids': <String, dynamic>{},
      };
      await _rewrite(key, st, initial: true);
    }
  }

  /// What the Free/Busy copy of [hex] depends on beyond the events
  /// themselves: the per-contact override. A change rewrites the copy.
  String _levelSignature(String hex) {
    final o = _cal.freeBusySettings.contactOverrides[hex];
    return o == null ? '-' : '${o.index}';
  }

  // ── Holder side ─────────────────────────────────────────────────────

  /// `MT_CALENDAR_COPY_WRITE`.
  void handleWrite(HarvestEvent harvest) {
    final sender = bytesToHex(Uint8List.fromList(harvest.senderUserId));
    if (!_accepted(sender)) {
      _log.info('copy write from non-contact ${shortHex(sender)} — dropped');
      return;
    }
    final proto.CalendarCopyWrite msg;
    try {
      msg = proto.CalendarCopyWrite.fromBuffer(harvest.payload);
    } catch (e) {
      _log.warn('copy write from ${shortHex(sender)} unreadable: $e');
      return;
    }
    if (msg.kind == proto.CalendarCopyKind.CC_FREE_BUSY) {
      _storeFreeBusy(sender, msg);
    } else {
      _storeFull(msg);
    }
  }

  void _storeFreeBusy(String sender, proto.CalendarCopyWrite msg) {
    final entries = [for (final e in msg.entries) Uint8List.fromList(e)];
    if (entries.any((e) => e.length != kCalendarEntryBytes)) {
      _log.warn('Free/Busy copy of ${shortHex(sender)}: entry of wrong size — dropped');
      return;
    }
    Map<String, dynamic>? held;
    try {
      held = _ctx.store.entry(kPeerArea, sender);
    } catch (_) {}
    final count = (msg.rewrite ? 0 : (held?['n'] as int? ?? 0)) + entries.length;
    if (count > kCalendarCopyMaxEntries) {
      _log.warn('Free/Busy copy of ${shortHex(sender)}: $count entries exceed '
          '$kCalendarCopyMaxEntries — refused');
      return;
    }
    final recs = <String, Map<String, dynamic>>{};
    if (!msg.rewrite && held != null) {
      (held['recs'] as Map? ?? const {}).forEach((k, v) =>
          recs[k as String] = Map<String, dynamic>.from(v as Map));
    }
    applyRecords(recs, decodeEntries(entries));
    final at = msg.writtenAt.toInt();
    try {
      _ctx.store.putEntry(kPeerArea, sender, {
        'at': at > 0 ? at : now().millisecondsSinceEpoch,
        'n': count,
        'recs': recs,
      });
    } catch (e) {
      _log.warn('Free/Busy copy of ${shortHex(sender)} not stored: $e');
      return;
    }
    _log.info('Free/Busy copy of ${shortHex(sender)}: ${entries.length} entries '
        '${msg.rewrite ? '(rewrite)' : 'appended'}, ${recs.length} events');
    _ctx.notifyStateChanged();
  }

  DeviceStore? get _device => _ctx.identity.deviceStoreForWrite();

  void _storeFull(proto.CalendarCopyWrite msg) {
    final dev = _device;
    if (dev == null) return;
    final value = Uint8List.fromList(msg.value);
    final valueHex = bytesToHex(value);
    final entries = [for (final e in msg.entries) Uint8List.fromList(e)];
    if (entries.any((e) => e.length != kCalendarSealedEntryBytes)) {
      _log.warn('full copy: entry of wrong size — dropped');
      return;
    }
    CalendarCopyHolding? held;
    try {
      final m = dev.entry(kHeldArea, valueHex);
      if (m != null) held = CalendarCopyHolding.fromJson(m);
    } catch (_) {}
    if (held != null && held.orphanedAt(now())) {
      _dropValue(dev, valueHex);
      held = null;
    }
    final refusal = checkCalendarProof(
      op: kCalendarOpWrite,
      value: value,
      boxPk: Uint8List.fromList(msg.boxPk),
      seq: msg.seq.toInt(),
      signature: Uint8List.fromList(msg.signature),
      rewrite: msg.rewrite,
      entries: entries,
      held: held,
    );
    if (refusal != null) {
      _log.warn('full copy: write refused (${refusal.name})');
      return;
    }
    if (held != null && !_samePk(held.boxPk, msg.boxPk)) {
      _log.warn('full copy: write under a different box key — refused');
      return;
    }
    final start = msg.rewrite ? 0 : (held?.count ?? 0);
    if (start + entries.length > kCalendarCopyMaxEntries) {
      _log.warn('full copy: ${start + entries.length} entries exceed '
          '$kCalendarCopyMaxEntries — refused');
      return;
    }
    try {
      dev.transaction(() {
        if (msg.rewrite) dev.removeAreaPrefix(kHeldArea, '$valueHex/');
        for (var i = 0; i < entries.length; i++) {
          dev.putEntry(kHeldArea, '$valueHex/${(start + i).toString().padLeft(5, '0')}',
              {'e': base64.encode(entries[i])});
        }
        dev.putEntry(kHeldArea, valueHex, CalendarCopyHolding(
          boxPk: Uint8List.fromList(msg.boxPk),
          seq: msg.seq.toInt(),
          lastWriteMs: now().millisecondsSinceEpoch,
          count: start + entries.length,
        ).toJson());
      });
    } catch (e) {
      _log.warn('full copy: not stored: $e');
      return;
    }
    _log.info('full copy held: ${entries.length} entries '
        '${msg.rewrite ? '(rewrite)' : 'appended'}, ${start + entries.length} in all');
  }

  static bool _samePk(Uint8List a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// `MT_CALENDAR_COPY_DELETE`.
  void handleDelete(HarvestEvent harvest) {
    final sender = bytesToHex(Uint8List.fromList(harvest.senderUserId));
    final proto.CalendarCopyDelete msg;
    try {
      msg = proto.CalendarCopyDelete.fromBuffer(harvest.payload);
    } catch (e) {
      _log.warn('copy delete from ${shortHex(sender)} unreadable: $e');
      return;
    }
    if (msg.kind == proto.CalendarCopyKind.CC_FREE_BUSY) {
      try {
        _ctx.store.removeEntry(kPeerArea, sender);
      } catch (_) {}
      _log.info('Free/Busy copy of ${shortHex(sender)} deleted (release withdrawn)');
      _ctx.notifyStateChanged();
      return;
    }
    final dev = _device;
    if (dev == null) return;
    final value = Uint8List.fromList(msg.value);
    final valueHex = bytesToHex(value);
    final m = dev.entry(kHeldArea, valueHex);
    if (m == null) return;
    final held = CalendarCopyHolding.fromJson(m);
    final refusal = checkCalendarProof(
      op: kCalendarOpDelete,
      value: value,
      boxPk: Uint8List.fromList(msg.boxPk),
      seq: msg.seq.toInt(),
      signature: Uint8List.fromList(msg.signature),
      held: held,
    );
    if (refusal != null || !_samePk(held.boxPk, msg.boxPk)) {
      _log.warn('full copy: delete refused (${refusal?.name ?? 'other box key'})');
      return;
    }
    _dropValue(dev, valueHex);
    _log.info('full copy deleted by its owner');
  }

  void _dropValue(DeviceStore dev, String valueHex) {
    try {
      dev.transaction(() {
        dev.removeAreaPrefix(kHeldArea, '$valueHex/');
        dev.removeEntry(kHeldArea, valueHex);
      });
    } catch (e) {
      _log.warn('full copy: not removed: $e');
    }
  }

  /// Drops full copies not written for [kCalendarCopyOrphanAfter] (§18.1.5
  /// "Bounds") and Free/Busy copies of contacts that are no contacts any
  /// more. Local only — sends nothing.
  void _dropOrphans() {
    final dev = _device;
    if (dev != null) {
      try {
        for (final key in dev.areaKeys(kHeldArea)) {
          if (key.contains('/')) continue;
          final m = dev.entry(kHeldArea, key);
          if (m != null && CalendarCopyHolding.fromJson(m).orphanedAt(now())) {
            _dropValue(dev, key);
            _log.info('full copy dropped: not written for '
                '${kCalendarCopyOrphanAfter.inDays} days');
          }
        }
      } catch (e) {
        _log.warn('full copies not checked: $e');
      }
    }
    try {
      for (final hex in _ctx.store.areaKeys(kPeerArea)) {
        if (!_ctx.contacts.containsKey(hex)) _ctx.store.removeEntry(kPeerArea, hex);
      }
    } catch (_) {}
  }

  // ── After a recovery (§13.5.2 "The calendar", D-147) ────────────────

  /// Owner side: the three values of the full copy, each with the box key
  /// and its signature over [fetchId] — named in the restore request,
  /// since the recovering device does not know which contacts hold it.
  List<proto.ReconcileCalendarAsk> restoreAsks(List<int> fetchId) {
    final calKey = _calKey;
    if (calKey == null) return const [];
    final id = Uint8List.fromList(fetchId);
    return [
      for (var slot = 0; slot < kCalendarCopyHolders; slot++)
        () {
          final box = calendarBoxKey(calKey, slot);
          final value = calendarValue(box.pk);
          return proto.ReconcileCalendarAsk()
            ..value = value
            ..boxPk = box.pk
            ..signature = SodiumSigner.sign(
                calendarSignatureInput(
                    op: kCalendarOpHandout, value: value, seq: 0, entries: [id]),
                box.sk);
        }(),
    ];
  }

  /// Holder side: [handout] for each of at most [kCalendarCopyHolders] asks
  /// — the copies held here, each at most once.
  List<proto.ReconcileCalendar> handoutAll(
      List<proto.ReconcileCalendarAsk> asks, List<int> fetchId) {
    final out = <proto.ReconcileCalendar>[];
    final seen = <String>{};
    for (final ask in asks.take(kCalendarCopyHolders)) {
      if (!seen.add(bytesToHex(Uint8List.fromList(ask.value)))) continue;
      final copy = handout(ask, fetchId);
      if (copy != null) out.add(copy);
    }
    return out;
  }

  /// Holder side: the full copy held under [ask]'s value, handed back with
  /// every entry and the last sequence number — only against the box key's
  /// signature over [fetchId]. The copy stays held. `null`: none held here,
  /// or the proof fails (named).
  proto.ReconcileCalendar? handout(
      proto.ReconcileCalendarAsk ask, List<int> fetchId) {
    final dev = _device;
    if (dev == null) return null;
    final value = Uint8List.fromList(ask.value);
    if (value.length != 16) return null;
    final valueHex = bytesToHex(value);
    final m = dev.entry(kHeldArea, valueHex);
    if (m == null) return null;
    final held = CalendarCopyHolding.fromJson(m);
    final refusal = checkCalendarProof(
      op: kCalendarOpHandout,
      value: value,
      boxPk: Uint8List.fromList(ask.boxPk),
      seq: 0,
      signature: Uint8List.fromList(ask.signature),
      entries: [Uint8List.fromList(fetchId)],
    );
    if (refusal != null || !_samePk(held.boxPk, ask.boxPk)) {
      _log.warn('full copy: handout refused '
          '(${refusal?.name ?? 'other box key'})');
      return null;
    }
    final keys = [
      for (final k in dev.areaKeys(kHeldArea))
        if (k.startsWith('$valueHex/')) k
    ]..sort();
    final entries = <Uint8List>[];
    for (final k in keys) {
      final e = dev.entry(kHeldArea, k)?['e'];
      if (e is String) entries.add(base64.decode(e));
    }
    _log.info('full copy handed back to its owner after a recovery: '
        '${entries.length} entries, seq ${held.seq}');
    return proto.ReconcileCalendar()
      ..fetchId = fetchId
      ..value = value
      ..seq = Int64(held.seq)
      ..entries.addAll(entries);
  }

  /// Owner side: a full copy handed back by [holderHex]. "The device takes
  /// the copy that is furthest along by sequence number": a copy not
  /// further along than the one taken is dropped; a further one replaces
  /// the events the earlier one brought. An event deleted on this device
  /// since (a deletion mark) is not brought back. Returns the events taken.
  int takeHandout(String holderHex, proto.ReconcileCalendar c) {
    final calKey = _calKey;
    if (calKey == null) return 0;
    final value = Uint8List.fromList(c.value);
    final own = [
      for (var slot = 0; slot < kCalendarCopyHolders; slot++)
        bytesToHex(calendarValue(calendarBoxKey(calKey, slot).pk))
    ];
    final slot = own.indexOf(bytesToHex(value));
    if (slot < 0) {
      _log.warn('full copy from ${shortHex(holderHex)}: not one of the own '
          'values — dropped');
      return 0;
    }
    final seq = c.seq.toInt();
    Map<String, dynamic>? before;
    try {
      before = _ctx.store.entry(kCopyRestoredArea, kCopyRestoredArea);
    } catch (_) {}
    if (seq <= (before?['seq'] as int? ?? -1)) {
      _log.info('full copy from ${shortHex(holderHex)}: seq $seq is not '
          'further along than the copy taken — dropped');
      return 0;
    }
    final opened = <Uint8List>[];
    for (final e in c.entries) {
      final o = openEntry(Uint8List.fromList(e), calKey);
      if (o != null) opened.add(o);
    }
    final byEvent = <String, Map<String, dynamic>>{};
    applyRecords(byEvent, decodeEntries(opened));
    final events = <String, CalendarEvent>{};
    for (final r in byEvent.values) {
      final ev = r['ev'];
      if (ev is! Map) continue;
      try {
        events[r['id'] as String] =
            CalendarEvent.fromJson(Map<String, dynamic>.from(ev));
      } catch (_) {}
    }
    // The events the earlier copy brought and this one does not carry go.
    for (final id in [...(before?['ids'] as List? ?? const [])]) {
      if (id is String && !events.containsKey(id) && _cal.events.remove(id) != null) {
        _cal.persistEvent(id);
      }
    }
    var taken = 0;
    for (final e in events.entries) {
      if (_cal.deleteMarkerOf(e.key) != null) continue;
      _cal.events[e.key] = e.value;
      _cal.persistEvent(e.key);
      taken++;
    }
    try {
      _ctx.store.putEntry(kCopyRestoredArea, kCopyRestoredArea,
          {'seq': seq, 'ids': events.keys.toList()});
    } catch (e) {
      _log.warn('full copy: the copy taken is not recorded: $e');
    }
    _log.info('full copy from ${shortHex(holderHex)} taken after a recovery: '
        '$taken event(s), seq $seq (${opened.length} of ${c.entries.length} '
        'entries opened)');
    _ctx.notifyStateChanged();
    return taken;
  }

  /// The Free/Busy copy [contactHex] keeps here, within the range.
  PeerFreeBusy? peerFreeBusy(String contactHex, int rangeStart, int rangeEnd) {
    Map<String, dynamic>? held;
    try {
      held = _ctx.store.entry(kPeerArea, contactHex);
    } catch (_) {}
    if (held == null) return null;
    final recs = <String, Map<String, dynamic>>{};
    (held['recs'] as Map? ?? const {}).forEach(
        (k, v) => recs[k as String] = Map<String, dynamic>.from(v as Map));
    return PeerFreeBusy(
      asOfMs: held['at'] as int? ?? 0,
      blocks: freeBusyBlocksInRange(recs, rangeStart, rangeEnd),
    );
  }
}

/// Ed25519 signing with the box key.
class SodiumSigner {
  static Uint8List sign(Uint8List message, Uint8List sk) =>
      SodiumFFI().signEd25519(message, sk);
}
