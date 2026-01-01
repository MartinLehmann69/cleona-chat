// The device database (S403; v4_2 §4.5.2, §4.5.3 form 2, §21.4.1, Appendix D
// D-51).
//
// "State of the device rather than of one identity lives in a second
// database of the same build, the device database, under
// `deriveSharedFileEncKey(master_seed)`" (§4.5.3). ONE file per profile,
// `<baseDir>/device.db`, built like the store of an identity
// ([EncryptedStore]): SQLite3 Multiple Ciphers, the key as `PRAGMA hexkey`,
// WAL, `synchronous = FULL`.
//
// ── WHAT LIES IN IT ────────────────────────────────────────────────────
//
// Only the state table. Its areas are named below, each with its bound
// (§20.2). There is no table for messages or conversations and no method
// that takes one: "No message, no conversation and no contact of the user
// is ever stored in it" (§21.4.1) holds by the form of this class.
//
// ── TWO PROGRAMS, ONE FILE ─────────────────────────────────────────────
//
// "On the desktop the daemon and the GUI both open it; a writer that finds
// it busy waits rather than fails" (§21.4.1). WAL lets a reader and a writer
// work at the same time; two writers take turns, and the one that comes
// second waits for [kDeviceStoreBusyTimeoutMs]. A change that reads first
// and then writes runs in [transaction], which takes the write lock at its
// start (the reason stands there).
//
// ── ONE HANDLE PER PROCESS AND PROFILE ─────────────────────────────────
//
// [at] and [atIfPresent] hand out the same handle for the same directory
// for as long as the file is there. Opening is not free (the cipher
// derives its page key at every open; measured in
// `smoke_device_store.dart`), and the readers of this database are called
// often, some from a widget's build.
//
// ── A READER DOES NOT CREATE THE FILE ──────────────────────────────────
//
// [atIfPresent] returns `null` where no file lies. A profile directory
// that was only LOOKED at stays without `device.db` — which matters because
// the file is evidence of a profile (`FirstStartWipe.baseEvidenceFiles`)
// and the installer's mark for "a profile is set up"
// (`scripts/install-desktop.sh`).
//
// ── A FILE THAT WENT AWAY UNDER AN OPEN HANDLE ─────────────────────────
//
// A wipe (`FirstStartWipe.wipeProfileData`) releases the handle of its own
// process before it deletes. For a deletion from outside, both entry
// points look whether the file is still there and drop a handle whose file
// is gone — otherwise the process would go on reading and writing a file
// no path leads to any more. NOT caught: a file that another process
// deleted AND created anew between two calls of this process; this process
// then still holds the deleted one. Dart offers no way to ask a path and an
// open file whether they are the same file. The daemon's watchdog closes
// this for the daemon (`service_daemon.dart`, `_checkProfileIntegrity`);
// a window that ran through such a replacement reads the old content until
// its next start.

import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/storage/encrypted_store.dart';

/// Name of the device database in the profile directory (§4.5.2).
const String kDeviceStoreFileName = 'device.db';

/// Schema version, kept in `PRAGMA user_version`.
///
/// 1 — the state table, and the secret of the daemon–GUI connection drawn
///     with it (S403).
const int kDeviceStoreSchemaVersion = 1;

/// How long a statement waits for a lock another connection holds
/// (`PRAGMA busy_timeout`), in milliseconds.
///
/// The value is derived from what it has to cover and what it must not
/// exceed (measured 02.10.2026 with `smoke_device_store_two_processes` on
/// ext4/NVMe; report `mycelium/berichte/S403-GERAETE-DATENBANK-SCHRITT-1.md`):
///
///  * Lower end — how long a writer can be kept waiting. A write here is
///    one row or a handful (an identity, a setting, the device keys),
///    committed with one `fsync` of the journal: 3 ms per commit on
///    average (600 commits in 1 815 ms). The longest wait of a single
///    write was 933 ms — against a second program that committed 300 times
///    without a pause, which no caller of this database does; SQLite's
///    waiting polls with growing pauses and can lose several rounds in a
///    row. Against a program that held the lock for 1 500 ms on purpose,
///    the wait was 1 538 ms and the write succeeded.
///  * Upper end — a wait runs on the caller's thread; in the GUI that is
///    the thread that draws. A wait is worth having only while it is
///    shorter than what a user takes for a hang.
///
/// 5 000 ms is five times the longest wait measured under artificial load
/// and three times the deliberately held lock. When the time runs out the
/// statement fails with `SQLITE_BUSY`, as it would at once without the
/// setting (measured: after 5 ms); the caller sees the exception.
const int kDeviceStoreBusyTimeoutMs = 5000;

class DeviceStoreException implements Exception {
  final String message;
  const DeviceStoreException(this.message);
  @override
  String toString() => 'DeviceStoreException: $message';
}

/// The device database of ONE profile directory.
class DeviceStore extends EncryptedStore {
  /// The profile directory this database belongs to.
  final String baseDir;

  final Uint8List _key;

  DeviceStore._(super.db, super.log, this.baseDir, this._key)
      : super(path: pathIn(baseDir), key: _key); // S468 ST-1: durable off the main loop

  // ── The areas, and what bounds each (§20.2) ─────────────────────────
  //
  // None of them is a queue: nothing is appended here by traffic, and
  // nothing waits here to be drained. Every area holds a fixed number of
  // rows, except [areaIdentities], which holds one row per identity the
  // user has on this device.

  /// One row per identity of this device, keyed by its id (`identity-N`):
  /// display name, HD index, profile directory, creation time and the
  /// identity's switches (`Identity.toJson`). Grows only when the user
  /// creates or restores an identity, shrinks when one is deleted.
  static const String areaIdentities = 'identities';

  /// Single values of the device, one row each — the keys below.
  static const String areaDevice = 'device';

  /// [areaDevice]: the highest HD index ever assigned (`{'v': n}`). It
  /// survives the deletion of an identity, so that an index is never
  /// assigned twice.
  static const String keyMaxHdIndex = 'max_hd_index';

  /// [areaDevice]: the HD indices of deleted identities (`{'v': [i, …]}`,
  /// §4.5.1 "a deleted index is never given again", §13.7) — deleted on
  /// this device, or found deleted by the derivation run (a bundle with
  /// `active = false`). Only ever grows; at most one entry per index ever
  /// assigned.
  static const String keyDeletedHdIndices = 'deleted_hd_indices';

  /// [areaDevice]: the derivation run of §13.7 is open (`{'v': true}`);
  /// absent when it is not. Opened when an identity is created from the
  /// words, closed only by the user ("no further identity" is never
  /// concluded automatically, §13.7).
  static const String keyIdentityRun = 'identity_run';

  /// [areaDevice]: the identity list this device last sent to its other own
  /// devices (§14.7 Type 23, D-99) as its signature (`{'v': '…'}`). Absent
  /// before the first start of a version that knows the type — that start
  /// sends the list once; afterwards only a changed list is sent.
  static const String keyIdentitySetSent = 'identity_set_sent';

  /// [areaDevice]: the devices the user approved for enrolment (`{'v':
  /// [DeviceID hex, …]}`, §14.6.1 step 3, D-99, D-106) — one approval counts
  /// for every identity of that device until it is locked out, also for a
  /// request that arrives after a restart.
  static const String keyEnrolApproved = 'enrol_approved';

  /// [areaDevice]: identities this device removed because a recovery on
  /// another device retired it (§13.3.4, §13.6, D-103) — `{'v': [{'i':
  /// index, 'name': …, 'at': ms}, …]}`, for the interface to say why. Their
  /// index is NOT noted as deleted: the identity lives on, on the recovering
  /// device, and a minimal bundle with `active = false` would hide it from
  /// the next derivation run (§13.7).
  static const String keyRetiredIdentities = 'retired_identities';

  /// [areaDevice]: this device was locked out by the user's other devices
  /// (§14.4, D-107, S422) — `{'v': {'at': ms, 'ids': [{'i': index, 'name':
  /// …}, …], 'seen': bool}}`, for the interface to say why every identity
  /// went. Their indices are NOT noted as deleted: the identities live on, on
  /// the other own devices.
  static const String keyLockedOutSelf = 'locked_out_self';

  /// [areaDevice]: devices locked out of this user's devices (§14.4, D-109,
  /// S422) — `{'v': ['u:<DeviceID>', 'n:<node id of the device>', …]}`; an
  /// identity list (Type 23) never enters such a device into a set again.
  static const String keyLockedOutDevices = 'locked_out_devices';

  /// [areaDevice]: the profile directories of deleted identities that still
  /// have to go (§14.7 row 17, §21.4.1 "deleting an identity stays a
  /// directory removal") — `{'v': ['identity-2', …]}`, the directory names
  /// under `identities/`. A name is entered in the transaction that removes
  /// the identity from the list and leaves once its directory is gone; what
  /// is left is removed at the next start
  /// (`IdentityManager.removeDirectoriesLeft`). A 4.2 version before this
  /// key does not read it and leaves the row alone. At most one name per
  /// directory left; absent in the normal case.
  static const String keyDirectoriesLeft = 'directories_left';

  /// [areaDevice]: the DeviceID of this device (`{'v': <32 hex digits>}`,
  /// §14.1; §4.1 "a daemon hosting N identities has exactly one DeviceID")
  /// — ONE for every identity of the device. Set by the first identity that
  /// starts on a device without it; every identity created later takes it
  /// (`CleonaService._initLocalDevice`).
  static const String keyDeviceId = 'device_id';

  /// [areaDevice]: the data port of this device (`{'v': port}`, §11.1).
  static const String keyDataPort = 'data_port';

  /// [areaDevice]: the identity the GUI showed last.
  static const String keyActiveIdentity = 'active_identity';

  /// [areaDevice]: the highest monotone sequence of an update manifest this
  /// device has accepted (`{'v': n}`, §26.5) — the downgrade bound. Only
  /// ever raised.
  static const String keyUpdateMonotoneSeq = 'update_monotone_seq';

  /// [areaDevice]: an in-network update is available (`{'v': true}`);
  /// absent when none is.
  static const String keyUpdateInNetwork = 'update_in_network';

  /// [areaDevice]: how the app was installed (`{'v': 'playstore' |
  /// 'sideload' | 'unknown'}`), detected once.
  static const String keyInstallSource = 'install_source';

  /// [areaDevice]: Windows only — the result of the last check of the
  /// daemon's inbound firewall rule (`{'state': 'allowed' | 'missing' |
  /// 'blocked' | 'unknown', 'at': ms}`), checked at every start. Rows of
  /// 4.2.3 and earlier (`{'v': true}`) are overwritten by the next check.
  static const String keyWindowsFirewallRule = 'windows_firewall_rule';

  /// The device keys (§4.4.2): the device-wide container under [keySingle]
  /// (it forms only the node identifier of the device, §4.1) and one
  /// container per identity under its HD index (D-106,
  /// `DeviceKeysStore.loadOrCreateFor`), each the container of
  /// `DeviceKeysStore` as base64.
  static const String areaDeviceKeys = 'device_keys';

  /// The secret of the daemon–GUI connection (§22.1): ONE row, key
  /// [keySingle]. Written once, in the transaction that creates the
  /// database, and never again.
  static const String areaConnection = 'connection';

  /// Device-wide settings, one row per setting — a fixed set of keys, named
  /// by their owners (`port_mapping_setting.dart`,
  /// `cover_reduce_setting.dart`, `caldav_server_setting.dart`,
  /// `CleonaService`).
  static const String areaSettings = 'settings';

  /// The node's own state (§4.5.3 form 2, §11.1, §8.2, §11.9), keyed by the
  /// record names of the delivery layer (`mycelium/lib/device_records.dart`,
  /// `mycelium/lib/channel_keeper_disk.dart`): `host` (fixed port, device
  /// code, remembered neighbours, relays from cards), `outside` (the key of
  /// the own address record), `channel_keeper`, and since S407 ONE ROW PER
  /// HELD PACKET, `post_box/<id>` (what this node holds for others; bounded
  /// per day value and by the seven-day period in `post_box_holder.dart`,
  /// not in rows overall) — so the area grows with the held stock, and a
  /// question about one row goes to the primary key, never over the area
  /// (S451 WS1-A). Each row is `{'b': <the record's bytes as base64>}`,
  /// written as a whole (`MyceliumDeviceRecords`,
  /// `mycelium_device_records.dart`).
  static const String areaNode = 'node';

  /// The objects of the system channels this device holds or has read
  /// (§16.7, §21.3.1): one row per object, key `<channel>:<hash hex>`, value
  /// `{'b': base64, 'a': accepted (minutes), 's': seen, 'o': eviction time
  /// of a tombstone}` (`SystemObjectStore`). Bounded per channel by the
  /// budget — 25 MB on a desktop, 5 MB read cache on a phone.
  static const String areaSystemObjects = 'system_objects';

  /// The rejected set of the system channels (§16.0): one row per refused
  /// identifier, key `<channel>:<hash hex>`, value `{'t': minutes}`. Bounded
  /// per channel by `SystemObjectStore.kRejectedAtMost`.
  static const String areaSystemRejected = 'system_rejected';

  /// The +1 count of a crash fingerprint (§16.7: distinct pseudonyms, it
  /// outlives a retraction): one row per fingerprint, key `<fp hex>`,
  /// value `{'p': [pseudonym hex, …]}`. Bounded with the Bug Log: a row
  /// whose fingerprint no held object names any more is dropped with the
  /// last such object.
  static const String areaSystemPlusOnes = 'system_plus_ones';

  /// The own system-channel objects this device deposits (§16.7 "How a
  /// report leaves the device"): one row per object, key `<hash hex>`,
  /// value `{'b': base64, 'c': channel, 't': saved (ms), 'h': [holders that
  /// acknowledged], 'k': a holder was ever known, 'r': last end reason,
  /// 'f': failure}` (`SystemChannelHub`). A row goes when the object is
  /// retracted, or once it is published (two acknowledgements) and no
  /// longer in this device's store; bounded by the own limits of §16.7.
  static const String areaSystemReports = 'system_reports';

  /// The objects of the moderation channel this device holds (§16.0,
  /// §21.3.1; S442 B1): one row per object, key `<hash hex>`, value
  /// `{'b': the frame as base64, 'a': accepted (minutes), 'd':
  /// first-acceptance day}` (`ModerationStore`). Bounded by the class budget
  /// of 10 MB, split 6 / 2 / 2 MB.
  static const String areaModerationObjects = 'moderation_objects';

  /// The rejected set of the moderation channel (§16.0): one row per refused
  /// identifier, key `<hash hex>`, value `{'t': minutes}`. At most
  /// `ModerationStore.kRejectedAtMost` rows, the oldest leave.
  static const String areaModerationRejected = 'moderation_rejected';

  /// The spent reports of the moderation channel (§16.4 "The case": "a
  /// report carried in a closed case is spent and does not count again") whose
  /// case has left this device: one row per report, key `<SHA-256 hex of its
  /// frame>`, value `{'t': minutes}`. At most `ModerationStore.kSpentAtMost`
  /// rows, the oldest leave. Local; no part of the state root.
  static const String areaModerationSpent = 'moderation_spent';

  /// The not-held set of the moderation channel (owner S442 E-10 a): what a
  /// phone's holding rule leaves to others on purpose — an identifier of a
  /// kind it does not hold or a case it is not drawn for, an object of
  /// another language. Part of the state root; may be fetched later. Key
  /// `<hash hex>`, value `{'t': minutes, 'k': kind byte, 'l': [languages]}`
  /// (`'l'` only for an object of another language). At most
  /// `ModerationStore.kNotHeldAtMost` rows, the oldest leave.
  static const String areaModerationNotHeld = 'moderation_not_held';

  /// The transit of a phone in the moderation channel (owner S442 E-24
  /// "Q-2 a"): others' reports, votes and consumption objects younger than
  /// 24 h, carried, named and handed out, but in no part of the budget
  /// (`ModerationTransit`). Key `<hash hex>`, value `{'b': the frame as
  /// base64, 'o': origin (minutes)}`; a row leaves when the object turns
  /// 24 h old (its identifier goes into [areaModerationNotHeld]) or is held.
  static const String areaModerationTransit = 'moderation_transit';

  /// The own objects of the moderation channel this device follows out
  /// (plan S444 K3, `moderation_deposits.dart`): a report fed in until two
  /// other nodes named it (§16.4 "Reports"), a deposited object — a
  /// registration included (D-212) — until two
  /// holders acknowledged it (§16.0, the pattern of §16.7). Key `<hash
  /// hex>`, value `{'b': the frame as base64, 'w': 'fedIn' | 'deposited',
  /// 't': saved (ms), 'n': [other nodes that named / acknowledged]}`. A row
  /// goes once its object is through or no longer held here; bounded by the
  /// own objects a device builds (its reports by the rate of §16.4, the
  /// rest by its procedures).
  static const String areaModerationOwn = 'moderation_own';

  /// The calls of the recovery channel this device holds (v4_2 §13.4.6,
  /// §16.0 "The recovery channel"; S448 P2): one row per call, key `<hash
  /// hex>`, value `{'b': the call as base64, 'a': accepted (minutes)}`
  /// (`DistressStore.areaCalls`). Bounded by 2 MB of open parts and 25 MB of
  /// sealed parts; a call leaves 31 days after its issue minute.
  static const String areaRecoveryCalls = 'recovery_calls';

  /// The rejected set of the recovery channel (§16.0): key `<hash hex>`,
  /// value `{'t': minutes}` (`DistressStore.areaRejected`); at most
  /// `DistressStore.kRejectedAtMost` rows, the oldest leave.
  static const String areaRecoveryRejected = 'recovery_rejected';

  /// The distress calls this device issued (§13.4.3 "Once"; S448 P3): one
  /// row per identity, key `<identifier hex>`, value `{'m': issue minute,
  /// 'h': hash hex}`. Never removed — an identity issues one call in its
  /// life on this device and it is not renewed; bounded by the identities.
  /// The call itself goes out as an own object ([areaSystemReports]).
  static const String areaDistressIssued = 'distress_issued';

  /// [areaDevice]: the nodes that showed the capability of the
  /// durable-object class (§16.0), `{'v': ['address:port', …]}`, at most
  /// `kCapableRemembered` (mycelium `durable_node.dart`).
  static const String keySystemCapable = 'system_capable';

  /// [areaDevice]: the witness key of this device (v4_2 §16.0 "The witness
  /// key"; owner S442 E-14 "O-3 a"), `{'v': <64-byte Ed25519 secret key
  /// (seed ‖ public key) as base64>}`. Drawn once at random by the first
  /// device that holds the moderation channel ([witnessSecretKey]), never
  /// changed, signs nothing but attestations; not derived from the master
  /// seed and belonging to the device, not to an identity.
  static const String keyWitnessKey = 'witness_key';

  static const int _witnessSecretLength = 64;

  /// The key of the one row of an area that holds a single record.
  static const String keySingle = '_';

  static const int _connectionSecretLength = 32;

  // ── The handles of this process ─────────────────────────────────────

  static final Map<String, DeviceStore> _open = {};

  /// The name a directory has in the table above: absolute and without
  /// `.`/`..` and a trailing separator, so that two spellings of one
  /// directory get one handle. Symbolic links are not resolved.
  static String _place(String baseDir) {
    final path =
        Directory(baseDir).absolute.uri.normalizePath().toFilePath();
    final sep = Platform.pathSeparator;
    return path.length > 1 && path.endsWith(sep)
        ? path.substring(0, path.length - 1)
        : path;
  }

  /// The path of the database file of [baseDir].
  static String pathIn(String baseDir) =>
      '$baseDir${Platform.pathSeparator}$kDeviceStoreFileName';

  /// Does a device database lie in [baseDir]? Nothing is opened.
  static bool present(String baseDir) => File(pathIn(baseDir)).existsSync();

  /// The device database of [baseDir] — opened, and CREATED if it is not
  /// there. For a caller that writes. [key] is
  /// `HdWallet.deriveSharedFileEncKey(masterSeed)`.
  static DeviceStore at(String baseDir, Uint8List key, {CLogger? logger}) {
    final held = _held(baseDir, key);
    if (held != null) return held;
    Directory(baseDir).createSync(recursive: true);
    return _openAt(baseDir, key, logger);
  }

  /// The device database of [baseDir], or `null` if none lies there. For a
  /// caller that only reads: it does not create the file.
  static DeviceStore? atIfPresent(String baseDir, Uint8List key,
      {CLogger? logger}) {
    final held = _held(baseDir, key);
    if (held != null) return held;
    if (!present(baseDir)) return null;
    return _openAt(baseDir, key, logger);
  }

  /// The handle this process already holds for [baseDir], if its file is
  /// still there.
  static DeviceStore? _held(String baseDir, Uint8List key) {
    final place = _place(baseDir);
    final held = _open[place];
    if (held == null) return null;
    if (!present(baseDir)) {
      // The file went away under the open handle (header of this file).
      _open.remove(place);
      held._closeQuietly();
      return null;
    }
    if (!_sameKey(held._key, key)) {
      throw DeviceStoreException(
          'the device database of $baseDir is open in this process under '
          'another key');
    }
    return held;
  }

  /// How often the opening of a NEW file is repeated when it fails on the
  /// key ([_openAt]).
  static const int _creationAttempts = 5;

  /// Opens the file and brings it to the schema.
  ///
  /// ── TWO PROGRAMS THAT CREATE THE FILE AT THE SAME MOMENT ─────────────
  ///
  /// The cipher keeps a random salt in the first 16 bytes of the file and
  /// derives the page key from the key handed over AND that salt
  /// (`sqlite3mc_amalgamation.c`, `GenerateKeyChaCha20Cipher`). A
  /// connection reads the salt when it is keyed; on a file that is still
  /// EMPTY there is none to read, and the connection draws its own. Two
  /// programs that key the same empty file therefore hold two different
  /// page keys. Only one of them writes the first page (SQLite's file lock
  /// decides); the other one then reads a first page it cannot open and
  /// fails — with the right key in its hand.
  ///
  /// Measured before this loop existed (`smoke_device_store_two_processes`,
  /// part A, 02.10.2026): 8 of 8 simultaneous creations ended with "wrong
  /// key" in one of the two programs.
  ///
  /// The failed connection wrote nothing, and its failure says nothing
  /// about the key: it is closed and the file is opened ANEW — the salt is
  /// there now. This applies only to a file that was missing or empty when
  /// the attempt began; a file with content that does not open under [key]
  /// is the wrong key or a damaged file and is reported at once.
  static DeviceStore _openAt(String baseDir, Uint8List key, CLogger? logger) {
    final log = logger ?? CLogger.get('DeviceStore', profileDir: baseDir);
    final file = File(pathIn(baseDir));
    for (var attempt = 1;; attempt++) {
      final wasNew = !file.existsSync() || file.lengthSync() == 0;
      try {
        final store = EncryptedStore.timedOn(log, 'DeviceStore', 'open', '-',
            () => _openOnce(baseDir, key, log)); // S451: slow open warns
        if (attempt > 1) {
          log.info('device database opened at attempt $attempt — another '
              'program created the file at the same moment');
        }
        return store;
      } catch (e) {
        final onKey = EncryptedStore.isNotADatabase(e) ||
            (e is DeviceStoreException &&
                e.message == EncryptedStore.wrongKeyMessage);
        if (!onKey) rethrow;
        if (!wasNew || attempt >= _creationAttempts) {
          throw const DeviceStoreException(EncryptedStore.wrongKeyMessage);
        }
        sleep(Duration(milliseconds: 20 * attempt));
      }
    }
  }

  static DeviceStore _openOnce(String baseDir, Uint8List key, CLogger log) {
    final db = EncryptedStore.openDatabase(pathIn(baseDir), key,
        fail: DeviceStoreException.new,
        busyTimeoutMs: kDeviceStoreBusyTimeoutMs);
    try {
      final store =
          DeviceStore._(db, log, baseDir, Uint8List.fromList(key));
      store._migrate();
      return _open[_place(baseDir)] = store;
    } catch (e) {
      db.close();
      rethrow;
    }
  }

  /// Closes the handle this process holds for [baseDir]. The next [at] or
  /// [atIfPresent] opens anew. MUST run before the file is deleted by this
  /// process (`FirstStartWipe.wipeProfileData`).
  static void release(String baseDir) =>
      _open.remove(_place(baseDir))?._closeQuietly();

  /// Closes every handle of this process.
  static void releaseAll() {
    for (final store in List.of(_open.values)) {
      store._closeQuietly();
    }
    _open.clear();
  }

  void _closeQuietly() {
    try {
      closeConnection(); // the sync isolate first (S468 ST-1)
    } catch (_) {}
  }

  /// Closing goes through [release]: a handle closed behind the back of
  /// the table above would be handed out again, closed.
  @override
  void close() => release(baseDir);

  static bool _sameKey(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a[i] ^ b[i];
    }
    return d == 0;
  }

  // ── Schema ──────────────────────────────────────────────────────────

  /// Brings a new file to the schema — in ONE transaction that holds the
  /// write lock from its start, so that of two programs that open a new
  /// file at the same moment one creates the table and draws the secret
  /// and the other finds both.
  void _migrate() {
    int version() =>
        db.select('PRAGMA user_version;').first.values.first as int;
    if (version() == kDeviceStoreSchemaVersion) return;
    transaction(() {
      final current = version();
      if (current == kDeviceStoreSchemaVersion) return;
      if (current != 0) {
        throw DeviceStoreException(
            'device database schema is $current, this build knows only '
            '$kDeviceStoreSchemaVersion — refusing to open rather than '
            'writing a shape another build would not recognise');
      }
      EncryptedStore.createStateTable(db);
      // "Its secret — 32 random bytes — is drawn once, when the device
      // database is created, and lives there" (§22.1).
      final random = Random.secure();
      final secret = Uint8List.fromList(List<int>.generate(
          _connectionSecretLength, (_) => random.nextInt(256)));
      putEntry(areaConnection, keySingle, {'secret': base64Encode(secret)});
      db.execute('PRAGMA user_version = $kDeviceStoreSchemaVersion;');
      log.info('device database created, schema $kDeviceStoreSchemaVersion');
    });
  }

  /// Only for the guard `smoke_device_store_two_processes`: sets the wait
  /// time of THIS handle. The guard needs it for its counter-probe — the
  /// same two programs without a wait time must fail, or the guard would
  /// not show that the wait time is what keeps them from failing.
  @visibleForTesting
  void debugSetBusyTimeout(int milliseconds) =>
      db.execute('PRAGMA busy_timeout = $milliseconds;');

  // ── The secret of the daemon–GUI connection (§22.1) ─────────────────

  /// The 32 bytes both programs derive their connection keys from. They
  /// are in every device database from the moment it exists; a database
  /// without them is damaged and is named as such.
  Uint8List connectionSecret() {
    final row = entry(areaConnection, keySingle);
    final text = row?['secret'] as String?;
    final secret = text == null ? null : base64Decode(text);
    if (secret == null || secret.length != _connectionSecretLength) {
      throw DeviceStoreException(
          'the device database of $baseDir carries no connection secret of '
          '$_connectionSecretLength bytes');
    }
    return secret;
  }

  // ── The witness key (§16.0) ─────────────────────────────────────────

  /// The witness secret key of this device; [draw] makes one when there is
  /// none. Read and written in ONE transaction, so that daemon and GUI that
  /// both ask first draw one key between them. A row that is there but not
  /// 64 bytes is damaged and named as such — never replaced, for the key
  /// "never changes" (§16.0).
  Uint8List witnessSecretKey(Uint8List Function() draw) => transaction(() {
        final row = entry(areaDevice, keyWitnessKey);
        final text = row?['v'] as String?;
        if (text != null) {
          final key = base64Decode(text);
          if (key.length != _witnessSecretLength) {
            throw DeviceStoreException('the witness key in the device '
                'database of $baseDir is not $_witnessSecretLength bytes');
          }
          return key;
        }
        final key = draw();
        if (key.length != _witnessSecretLength) {
          throw ArgumentError('a witness key is $_witnessSecretLength bytes');
        }
        putEntry(areaDevice, keyWitnessKey, {'v': base64Encode(key)});
        log.info('witness key drawn (§16.0)');
        return key;
      });
}
