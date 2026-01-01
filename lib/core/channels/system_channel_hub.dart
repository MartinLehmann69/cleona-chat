/// The system channels on this device (v4_2 §16.0, §16.7; S407 SK-4).
///
/// ONE per device, beside the identities: the store of objects
/// ([SystemObjectStore], SK-2) and the transport (mycelium
/// `DurableTransport`, SK-1) are device-wide, the report pseudonym is per
/// identity ([SystemChannelService]). The hub keeps:
///
/// * **the own deposits** and their state — saved / deposited (n) /
///   published / failed (§16.7) — one row per object in the device database
///   ([DeviceStore.areaSystemReports]); "published" follows from two
///   distinct holders that acknowledged (`0x91`), never from anything else;
/// * **the edges** of §16.0 — start ([attach]), network change and a new
///   neighbour ([edge], called by the seam), the user opened a channel
///   ([channelOpened]). At each edge a report that rests (no holder, or
///   fewer than two acknowledgements) is deposited again, like a message
///   without a way (D-47). There is no clock: the 14 days of "failed" are
///   checked only when a report would be deposited again (§16.7);
/// * **what a phone learned** at an edge without fetching (§16.7: "marks it
///   as new") — memory only;
/// * **the capable nodes** of the transport across a restart (§16.0; SK-1
///   finding B5), in [DeviceStore.areaDevice].
///
/// A deposit is sent once per edge; the repeats on silence belong to the
/// transport (§11.3a).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/channels/system_channel_api.dart';
import 'package:cleona/core/channels/system_object.dart';
import 'package:cleona/core/channels/system_object_legacy.dart';
import 'package:cleona/core/channels/system_object_stock.dart';
import 'package:cleona/core/channels/system_object_store.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex, hexToBytes;
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/moderation/moderation_desk.dart';
import 'package:cleona/core/moderation/moderation_store.dart';
import 'package:cleona/core/service/gui_device_setting.dart'
    show guiDeviceSettingsRead, kGuiFieldLocale;
import 'package:cleona/core/storage/device_store.dart';
import 'package:cleona/core/tray/tray_status.dart'
    show isTrayLanguage, trayLocaleCode;
import 'package:cleona/core/storage/encrypted_store.dart';
import 'package:mycelium/durable_attestation.dart' show DurableAttestation;
import 'package:cleona/core/recovery/distress_store.dart';
import 'package:mycelium/distress_call.dart' show kDistressLifetimeMinutes;
import 'package:mycelium/durable_id.dart'
    show kChannelModeration, kChannelRecovery, objectHash;
import 'package:mycelium/durable_stock.dart';

/// The hub's stock: the [SystemObjectStock] of SK-2/K1, which tells the
/// device's moderation desk (plan S444 K3) what happens in the moderation
/// channel — an object held or carried (fetched or deposited: [offer]; taken
/// from the cover stream: [attest] with `fromCover`), and attestations met or
/// written ([meet], [attest]: the object may have its age now). The
/// system channels pass through unchanged.
class _HubStock extends SystemObjectStock {
  final void Function(Uint8List frame, String? fromNode,
      {required bool fromCover}) arrived;

  /// `aged`: the minute the object's age counts from was set or moved.
  final void Function(DurableId id, {required bool aged}) attested;

  _HubStock(super.store,
      {required super.isContact,
      super.moderation,
      super.recovery,
      super.onLearned,
      super.onKept,
      super.readCapable,
      super.writeCapable,
      super.onChannelShown,
      required this.arrived,
      required this.attested});

  @override
  DurableVerdict offer(int channel, Uint8List object,
      {required String fromNode}) {
    final v = super.offer(channel, object, fromNode: fromNode);
    if (channel == kChannelModeration && v == DurableVerdict.kept) {
      arrived(object, fromNode, fromCover: false);
    }
    return v;
  }

  int? _agedAt(DurableId id) => id.channel == kChannelModeration
      ? moderation?.attestedMinuteOf(id.hash)
      : null;

  @override
  void meet(DurableId id, List<DurableAttestation> attestations) {
    final before = _agedAt(id);
    super.meet(id, attestations);
    if (id.channel == kChannelModeration) {
      attested(id, aged: _agedAt(id) != before);
    }
  }

  @override
  DurableAttestation? attest(DurableId id, {bool fromCover = false}) {
    final before = _agedAt(id);
    final mine = super.attest(id, fromCover: fromCover);
    if (id.channel == kChannelModeration) {
      final frame = fromCover ? moderation?.objectOf(id.hash) : null;
      if (frame != null) arrived(frame, null, fromCover: true);
      // `arrived` has already evaluated with the age of this attestation.
      attested(id, aged: frame == null && _agedAt(id) != before);
    }
    return mine;
  }
}

/// One own object on its way out.
class _Own {
  final Uint8List bytes;
  final int channel;
  final int savedMs;
  final Set<String> acked;
  bool holderKnown;
  String? lastReason;
  SystemFailureReason? failure;
  String? detail;

  _Own(this.bytes, this.channel, this.savedMs, this.acked,
      {this.holderKnown = false, this.lastReason, this.failure, this.detail});

  bool get published => acked.length >= SystemReportStatus.kPublishedAt;

  Map<String, dynamic> toJson() => {
        'b': base64Encode(bytes),
        'c': channel,
        't': savedMs,
        'h': acked.toList(),
        'k': holderKnown,
        if (lastReason != null) 'r': lastReason,
        if (failure != null) 'f': failure!.name,
        if (detail != null) 'd': detail,
      };

  static _Own? fromJson(Map<String, dynamic> j) {
    try {
      final f = j['f'] as String?;
      return _Own(base64Decode(j['b'] as String), j['c'] as int,
          j['t'] as int, {...(j['h'] as List).cast<String>()},
          holderKnown: j['k'] as bool? ?? false,
          lastReason: j['r'] as String?,
          failure: f == null
              ? null
              : SystemFailureReason.values.firstWhere((v) => v.name == f),
          detail: j['d'] as String?);
    } catch (_) {
      return null; // a damaged row is skipped
    }
  }
}

class SystemChannelHub {
  /// §16.7: "failed — 14 days without two acknowledgements".
  static const Duration kFailAfter = Duration(days: 14);

  final SystemObjectStore store;
  final EncryptedStore? db;
  final DateTime Function() _now;
  final CLogger _log;

  /// Whether a node (`address:port`) is a device of a contact of any
  /// identity on this device — set by the seam from the mailboxes.
  bool Function(String node) isContact = (_) => false;

  /// The moderation channel's holdings (S442 B1, owner E-9), held in the
  /// same transport stock as the system channels; `null` in a hub built
  /// without it (the probes of the system channels).
  final ModerationStore? moderation;

  /// The recovery channel's holdings (S448 P2/P2b/P3, D-160): whole calls on
  /// a desktop, open parts on a phone and the sealed part only of a call
  /// whose tag matches (`DistressStore.tagMatches`, set per identity by
  /// `cleona_service_distress.dart`); `null` in a hub built without it —
  /// then the device does not hold channel 4.
  final DistressStore? recovery;

  late final SystemObjectStock stock = _HubStock(store,
      moderation: moderation,
      recovery: recovery,
      isContact: (n) => isContact(n),
      onLearned: _learnedIds,
      onKept: (_) => _keptFromNetwork(),
      readCapable: _readCapable,
      writeCapable: _writeCapable,
      onChannelShown: _channelShown,
      arrived: (frame, fromNode, {required fromCover}) =>
          desk?.arrived(frame, fromNode: fromNode, fromCover: fromCover),
      attested: (id, {required aged}) => desk?.attested(id, aged: aged));

  /// The device's moderation desk (plan S444 K3), built by [forDevice];
  /// `null` in a hub without the moderation channel or built directly.
  ModerationDesk? get desk => ModerationDesk.of(this);

  DurableTransport? _transport;
  final StreamController<void> _changes = StreamController<void>.broadcast();
  final Map<int, Map<String, DurableId>> _learned = {};
  final Map<String, _Own> _own = {};
  final Set<String> _depositing = {};

  /// An edge was met while the object's deposit ran: one more run.
  final Set<String> _again = {};

  SystemChannelHub(
      {required this.store,
      this.db,
      this.moderation,
      this.recovery,
      DateTime Function()? clock,
      String? profileDir})
      : _now = clock ?? DateTime.now,
        _log = CLogger.get('syschan', profileDir: profileDir) {
    _load();
  }

  static final Expando<SystemChannelHub> _byDb = Expando('system-hub');
  static SystemChannelHub? _memory;

  /// The hub of the device database [db] (one per process and database).
  /// Without a database (no master seed) one in memory.
  static SystemChannelHub forDevice(DeviceStore? db,
      {required bool phone, String? profileDir}) {
    if (db == null) {
      return _memory ??= _withDesk(
          SystemChannelHub(
              store: SystemObjectStore(phone: phone, profileDir: profileDir),
              moderation: ModerationStore(
                  phone: phone,
                  profileDir: profileDir,
                  appLanguage: () => appLanguageOf(null)),
              recovery: DistressStore(profileDir: profileDir, phone: phone)),
          profileDir);
    }
    return _byDb[db] ??= _withDesk(
        SystemChannelHub(
            store: SystemObjectStore(
                store: db, phone: phone, profileDir: profileDir)
              ..load(),
            db: db,
            moderation: ModerationStore(
                store: db,
                phone: phone,
                profileDir: profileDir,
                appLanguage: () => appLanguageOf(db))
              ..load(),
            recovery:
                DistressStore(store: db, profileDir: profileDir, phone: phone)
                  ..load(),
            profileDir: profileDir),
        profileDir);
  }

  /// The device's hub with its moderation desk (plan S444 K3, step S4): the
  /// checks of every kind, the candidate view, the juror pull and the own
  /// objects of the moderation channel.
  static SystemChannelHub _withDesk(SystemChannelHub hub, String? profileDir) {
    ModerationDesk.attach(hub, profileDir: profileDir);
    return hub;
  }

  /// The language the app shows on this device — the moderation channel's
  /// stand-in for "his languages" while there is no registration (owner
  /// S442 E-15 O-11 a). The same source the service's own notification
  /// words fall back on (`CleonaService.notificationWord`): the language the
  /// user chose, stored device-wide by the GUI (`gui_device_setting.dart`),
  /// else the operating system's (`trayLocaleCode`). Read when asked, so a
  /// change of the language takes effect without a restart.
  static String appLanguageOf(DeviceStore? db) {
    final stored = guiDeviceSettingsRead(db)[kGuiFieldLocale];
    return stored is String && isTrayLanguage(stored) ? stored : trayLocaleCode();
  }

  /// Fires whenever a list, a state or a tally may have changed.
  Stream<void> get changes => _changes.stream;

  void _changed() {
    if (!_changes.isClosed) _changes.add(null);
  }

  bool get attached => _transport != null;

  DurableTransport? get transport => _transport;

  // ── Edges (§16.0) ───────────────────────────────────────────────────

  /// The transport is there — the edge "start".
  void attach(DurableTransport t) {
    if (_transport != null) return;
    _transport = t;
    edge();
  }

  /// Network change (and start, from [attach]).
  void edge() {
    _transport?.edge();
    ownEdge();
  }

  /// A new neighbour (§16.0 "The stock at an edge", D-205): no stock
  /// question, only the own objects — resting deposits and the desk's own
  /// objects; it sends only while such an object still lacks its holders.
  void ownEdge() {
    _depositResting();
    desk?.edge();
  }

  /// A node showed [channel] — the moderation or the recovery channel — for
  /// the first time in the run (§16.0 "The stock at an edge", D-212): an
  /// edge for the own objects of THAT channel, because a deposit in it goes
  /// only to a node that has shown it.
  void _channelShown(int channel) {
    if (channel == kChannelModeration) {
      desk?.edge();
      return;
    }
    for (final key in List.of(_own.keys)) {
      if (_own[key]?.channel == channel) _deposit(key);
    }
  }

  /// The user opened [channel]: a phone fetches what it lacks. For the
  /// moderation channel (the channel search, the requests tab or the report
  /// dialog, §16.0) the desk sends its own objects again and asks the
  /// procedure.
  void channelOpened(int channel) {
    _transport?.channelOpened(channel);
    _depositResting();
    if (channel == kChannelModeration) desk?.opened();
  }

  /// The holders a deposit would ask now (`address:port`).
  List<String> holders() => _transport?.depositHolders() ?? const [];

  // ── Own objects ─────────────────────────────────────────────────────

  /// Writes an own object and deposits it. A refusal of the own store
  /// (the limits of §16.7) writes nothing.
  SystemAdmission submit(Uint8List bytes) {
    final r = store.addOwn(bytes);
    if (!r.kept) return r;
    final o = SystemObject.parse(bytes)!;
    final key = bytesToHex(o.hash);
    if (o.kind == SystemObjectKind.retract) _forget(bytesToHex(o.target!));
    _own.putIfAbsent(
        key, () => _Own(bytes, o.channel, _now().millisecondsSinceEpoch, {}));
    _persist(key);
    _deposit(key);
    _changed();
    return r;
  }

  /// Deposits an own distress call (v4_2 §13.4.3 "When"): kept in the own
  /// recovery store where the device holds channel 4, then deposited as a
  /// report is — with nodes that showed channel 4, held until two
  /// acknowledged, resting and deposited again at every edge while the call
  /// lives (31 days, not 14). Returns its hash (hex).
  String submitDistress(Uint8List call) {
    recovery?.offer(call);
    final key = bytesToHex(objectHash(call));
    _own.putIfAbsent(key,
        () => _Own(call, kChannelRecovery, _now().millisecondsSinceEpoch, {}));
    _persist(key);
    _deposit(key);
    _changed();
    return key;
  }

  /// Whether this device holds the object [hash] of [channel].
  bool _holds(int channel, Uint8List hash) => channel == kChannelRecovery
      ? recovery?.isHeld(hash) ?? false
      : store.isHeld(channel, hash);

  /// The state of an own object, or `null` when this device did not write
  /// it (it came from another device of the same identity).
  SystemReportStatus? statusOf(String hashHex) {
    final o = _own[hashHex];
    if (o == null) return null;
    return SystemReportStatus(
        acknowledgements: o.acked.length, failure: o.failure, detail: o.detail);
  }

  /// Own objects that are not in the store (refused when re-signed from
  /// 4.2.3, evicted from a phone's read cache): still shown with their
  /// state.
  List<SystemObject> ownOutsideStore(int channel) {
    final out = <SystemObject>[];
    for (final e in _own.entries) {
      if (e.value.channel != channel) continue;
      if (store.isHeld(channel, hexToBytes(e.key))) continue;
      final o = SystemObject.parse(e.value.bytes);
      if (o != null) out.add(o);
    }
    return out;
  }

  void _deposit(String key) {
    final o = _own[key];
    final t = _transport;
    if (o == null || o.published || o.failure != null) return;
    if (_depositing.contains(key)) {
      // An edge met while the run is under way: its candidates were fixed
      // at its start, so one more run follows it (§16.0, §16.7).
      _again.add(key);
      return;
    }
    final age = _now().millisecondsSinceEpoch - o.savedMs;
    final limit = o.channel == kChannelRecovery
        ? const Duration(minutes: kDistressLifetimeMinutes) // §13.4.6
        : kFailAfter;
    if (age > limit.inMilliseconds) {
      _fail(key, o);
      return;
    }
    if (t == null) return; // rests until the transport is there
    if (t.depositHolders().isNotEmpty) o.holderKnown = true;
    o.lastReason = null; // this run's end says why, if it ends unpublished
    _depositing.add(key);
    t.deposit(o.channel, o.bytes, acknowledged: o.acked).listen((e) {
      final h = e.holder;
      if (!e.ended && h != null && o.acked.add(h)) {
        o.holderKnown = true;
        _persist(key);
        _changed();
      }
      if (e.ended) {
        o.lastReason = e.reason;
        _persist(key);
      }
    }, onDone: () {
      _depositing.remove(key);
      _log.info('syschan: deposit of ${key.substring(0, 8)} ended — '
          '${o.acked.length} acknowledgement(s)'
          '${o.lastReason == null ? '' : ', ${o.lastReason}'}');
      if (_again.remove(key) && o.lastReason != kDepositStopped) _deposit(key);
    });
  }

  void _fail(String key, _Own o) {
    final reason = o.lastReason ?? '';
    if (o.acked.isEmpty && reason.contains('0x94')) {
      o.failure = SystemFailureReason.rejected;
      o.detail = reason;
    } else if (o.holderKnown || o.acked.isNotEmpty) {
      o.failure = SystemFailureReason.notAcknowledged;
    } else {
      o.failure = SystemFailureReason.noHolderKnown;
    }
    _persist(key);
    _changed();
  }

  /// Every own object that rests is deposited again; a published one that
  /// left the store is forgotten.
  void _depositResting() {
    for (final key in List.of(_own.keys)) {
      final o = _own[key]!;
      if (o.published && !_holds(o.channel, hexToBytes(key))) {
        _forget(key);
        continue;
      }
      _deposit(key);
    }
  }

  void _forget(String key) {
    if (_own.remove(key) == null) return;
    db?.removeEntry(DeviceStore.areaSystemReports, key);
  }

  void _persist(String key) {
    final o = _own[key];
    if (o == null) return;
    db?.putEntry(DeviceStore.areaSystemReports, key, o.toJson());
  }

  void _load() {
    final db = this.db;
    if (db == null) return;
    for (final e in db.loadArea(DeviceStore.areaSystemReports).entries) {
      final o = _Own.fromJson(e.value);
      if (o != null) _own[e.key] = o;
    }
  }

  // ── 4.2.3 records (SK-2, `system_object_legacy.dart`) ────────────────

  /// Re-signs the own records the identity wrote under 4.2.3 (they never
  /// left the device) and deposits them; the old rows go. One that the own
  /// limits refuse stays visible as failed, with the reason.
  int resignLegacy(EncryptedStore identityDb,
      {required Uint8List ownUserId, required SystemObjectAuthor author}) {
    final old = readLegacyRecords(identityDb);
    if (old.isEmpty) return 0;
    final out =
        resignLegacyRecords(old, ownUserId: ownUserId, author: author);
    for (final r in out) {
      final a = submit(r.object);
      if (!a.kept) {
        final o = SystemObject.parse(r.object)!;
        final key = bytesToHex(o.hash);
        _own[key] = _Own(r.object, o.channel, _now().millisecondsSinceEpoch,
            {}, failure: SystemFailureReason.rejected, detail: a.reason);
        _persist(key);
      }
    }
    identityDb.replaceArea(kLegacyRecordArea, const {});
    identityDb.replaceArea(kLegacyGoneArea, const {});
    _log.info('syschan: ${out.length} own 4.2.3 record(s) re-signed, '
        '${old.length} old row(s) removed');
    _changed();
    return out.length;
  }

  // ── What a phone learned (§16.7) ────────────────────────────────────

  /// Identifiers learned at an edge and not fetched, by channel.
  List<DurableId> learned(int channel) =>
      (_learned[channel]?.values ?? const <DurableId>[]).toList();

  void _learnedIds(int channel, List<DurableId> ids) {
    final m = _learned[channel] ??= {};
    for (final id in ids) {
      m[bytesToHex(id.hash)] = id;
    }
    _changed();
  }

  void _keptFromNetwork() {
    for (final e in _learned.entries) {
      e.value.removeWhere((h, _) => store.isHeld(e.key, hexToBytes(h)));
    }
    _changed();
  }

  /// The user has seen these objects.
  void seen(int channel, Iterable<Uint8List> hashes) {
    for (final h in hashes) {
      store.markSeen(channel, h);
    }
    _changed();
  }

  // ── Capable nodes (§16.0) ───────────────────────────────────────────

  List<String> _readCapable() {
    final row = db?.entry(DeviceStore.areaDevice, DeviceStore.keySystemCapable);
    return ((row?['v'] as List?) ?? const []).cast<String>();
  }

  void _writeCapable(List<String> nodes) => db?.putEntry(
      DeviceStore.areaDevice, DeviceStore.keySystemCapable, {'v': nodes});

  Future<void> close() => _changes.close();
}
