import 'dart:io';
import 'dart:typed_data';
import 'package:cleona/core/crypto/device_keys_store.dart';
import 'package:cleona/core/crypto/file_encryption.dart';
import 'package:cleona/core/crypto/hd_wallet.dart';
import 'package:cleona/core/crypto/keyring_service.dart';
import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/crypto/pq_isolate.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/identity/identity_manager.dart';
import 'package:cleona/core/identity/kem_generation.dart';
import 'package:cleona/core/log/log_redaction.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/util/hex.dart';
import 'package:cleona/core/platform/app_paths.dart';
import 'package:cleona/core/platform/first_start_wipe.dart';
import 'package:cleona/core/storage/device_store.dart';
import 'package:cleona/core/storage/message_store.dart';
import 'package:cleona/core/storage/superseded_device_files.dart';
import 'package:mycelium/start_step.dart';

/// One persisted soft-re-key link old→new (§7.4b / SR-2). Plain data holder
/// in this file. The reason for this stood here until S368 as
/// "auth_manifest.dart imports identity_context, defining the class here
/// avoids the cycle" — that file no longer exists (2D DHT model, fell
/// with the CUT), and with it the wire-level `RotationChainLink` onto
/// which the IdentityPublisher once mapped these links. The class stays
/// exactly here, because it is the PERSISTED state of the rotation chain:
/// it is written and read by [IdentityContext], has nothing to do with a
/// wire form any more, and its content still carries the stable anchor.
/// The OLD key signs `newEd25519Pk || newMlDsaPk` (the §4.3 link shape).
class StoredRotationLink {
  final Uint8List oldEd25519Pk;

  /// The ML-DSA-65 key BEFORE this rotation (S388). Since "identifier = A"
  /// the UserID depends on both signing keys (v4.2 §4.1); without this
  /// field the founding UserID of a rotated identity could no longer be
  /// computed — the first link carries the founding ML-DSA.
  final Uint8List oldMlDsaPk;
  final Uint8List newEd25519Pk;
  final Uint8List newMlDsaPk;
  final Uint8List oldSignatureEd25519;

  /// The ML-DSA-65 signature of the OLD keypair over the same bytes
  /// (S392). v4.2 §4.5.4: "The chain is signed hybrid (§4.4.3, a long-lived
  /// verifiable artifact)." Without this field the founding binding of
  /// every rotated author hangs on Ed25519 alone — whoever breaks Ed25519
  /// builds himself a chain to any foreign UserID and writes in its name.
  /// Empty exactly where [oldSignatureEd25519] is empty as well.
  final Uint8List oldSignatureMlDsa;

  StoredRotationLink({
    required this.oldEd25519Pk,
    required this.oldMlDsaPk,
    required this.newEd25519Pk,
    required this.newMlDsaPk,
    required this.oldSignatureEd25519,
    required this.oldSignatureMlDsa,
  });

  /// The bytes over which both signatures run: `newEd25519Pk ‖
  /// newMlDsaPk`. ONE place, so that producer and checker cannot drift
  /// apart.
  static Uint8List linkContentOf(Uint8List newEd25519Pk, Uint8List newMlDsaPk) {
    final out = Uint8List(newEd25519Pk.length + newMlDsaPk.length);
    out.setRange(0, newEd25519Pk.length, newEd25519Pk);
    out.setRange(newEd25519Pk.length, out.length, newMlDsaPk);
    return out;
  }

  Uint8List get linkContent => linkContentOf(newEd25519Pk, newMlDsaPk);

  Map<String, dynamic> toJson() => {
        'old_ed25519_pk': bytesToHex(oldEd25519Pk),
        'old_ml_dsa_pk': bytesToHex(oldMlDsaPk),
        'new_ed25519_pk': bytesToHex(newEd25519Pk),
        'new_ml_dsa_pk': bytesToHex(newMlDsaPk),
        'old_signature_ed25519': bytesToHex(oldSignatureEd25519),
        'old_signature_ml_dsa': bytesToHex(oldSignatureMlDsa),
      };

  /// Reads a stored link. Every field is mandatory.
  ///
  /// K-5 (S388): if a field is missing — e.g. `old_ml_dsa_pk` in a chain from
  /// before `3f9d3b83` —, this throws a [StateError] that names the field,
  /// instead of a null-cast `_TypeError` without a cause. No migration, no
  /// substitute value: such a chain belongs to a profile that does not exist
  /// on the V4.2 line.
  static StoredRotationLink fromJson(Map<String, dynamic> json) {
    Uint8List mandatory(String field) {
      final value = json[field];
      if (value is! String) {
        throw StateError('StoredRotationLink: required field $field '
            '${value == null ? 'is missing' : 'is not text (${value.runtimeType})'}'
            ' — link not readable; no conversion (v4.2 §4.1, S388)');
      }
      return hexToBytes(value);
    }

    return StoredRotationLink(
      oldEd25519Pk: mandatory('old_ed25519_pk'),
      oldMlDsaPk: mandatory('old_ml_dsa_pk'),
      newEd25519Pk: mandatory('new_ed25519_pk'),
      newMlDsaPk: mandatory('new_ml_dsa_pk'),
      oldSignatureEd25519: mandatory('old_signature_ed25519'),
      // Mandatory like the other five (S392). A chain from before this
      // change does not carry the field and is thus not readable — that
      // is intended: it could not be checked hybrid, and on the 4.2 line
      // there is no profile that would have it (CLAUDE.md "Linien").
      oldSignatureMlDsa: mandatory('old_signature_ml_dsa'),
    );
  }
}

/// Holds all cryptographic keys and identity for one user profile.
///
/// **HISTORICAL:** here stood "Multiple IdentityContexts can share a single
/// CleonaNode." `CleonaNode` was deleted with the CUT of 2026-08-31
/// (`lib/core/node/` has zero files, measured 2026-09-03). What is shared
/// today is the ONE V4.1 node of the process — `V41Runtime`, held in
/// `lib/service_daemon.dart` or `lib/main.dart` respectively.
class IdentityContext {
  final String profileDir;
  final String networkChannel;
  final String displayName;
  final CLogger _log;

  // Identity keys (permanent)
  late Uint8List ed25519PublicKey;
  late Uint8List ed25519SecretKey;
  late Uint8List mlDsaPublicKey;
  late Uint8List mlDsaSecretKey;

  // KEM keys (rotatable)
  late Uint8List x25519PublicKey;
  late Uint8List x25519SecretKey;
  late Uint8List mlKemPublicKey;
  late Uint8List mlKemSecretKey;

  // Previous KEM keys — retained for [previousKeyRetention] after rotation so
  // that a cell sealed against the old generation is still openable
  // (§4.5.4; the reader side is `MessageOpener`, see there).
  Uint8List? previousX25519Sk;
  Uint8List? previousMlKemSk;
  DateTime? keyRotatedAt;
  DateTime? keysCreatedAt;

  /// V4.2 §4.3 "Renewal of the pair secret" (D-161): the renewal root in
  /// force — drawn at an Emergency Key Rotation or a lock-out, never from the
  /// seed or a key — with the number of its rotation (the links of the chain
  /// then). Every own part follows from it; it goes to the remaining own
  /// devices in Type 16 and into the recovery bundle (§13.3.2). `null`: this
  /// identity never renewed.
  Uint8List? renewalRoot;
  int renewalRootNumber = 0;

  /// A root drawn at a rotation that did not renew, because not every
  /// remaining own device had sent a Type 15 (§4.3 "Within 4.2"): it takes
  /// effect once that holds (`CleonaService._pairRenewalSettle`).
  Uint8List? renewalRootPending;

  /// Keeps [root] (number [number]) as the root in force and clears a
  /// pending one; or, with [pending], only notes a root waiting for the own
  /// devices. Written with the key row.
  void renewalRootKeep(Uint8List root, {int number = 0, bool pending = false}) {
    if (pending) {
      renewalRootPending = Uint8List.fromList(root);
    } else {
      renewalRoot = Uint8List.fromList(root);
      renewalRootNumber = number;
      renewalRootPending = null;
    }
    _saveKeys(FileEncryption(baseDir: _baseDir, key: _fileEncKeyEffective));
  }

  // Inner-sig signing keys: every device signs with the identity signing
  // keys (v4_2 §14.6.2 "There is no delegation certificate", D-39).
  Uint8List get signingEd25519Sk => ed25519SecretKey;
  Uint8List get signingMlDsaSk => mlDsaSecretKey;
  Uint8List get signingEd25519Pk => ed25519PublicKey;
  Uint8List get signingMlDsaPk => mlDsaPublicKey;

  /// SR-2 (§3.1 stable anchor / §7.4b): persisted founding→current rotation
  /// chain. Empty unless the identity has soft-re-keyed. The userId is
  /// derived from [foundingEd25519Pk], NOT from the current key — it never
  /// changes across rotations. The IdentityPublisher embeds this chain in
  /// every Auth-Manifest so resolvers verify via §4.3 path 2.
  final List<StoredRotationLink> rotationChain = [];

  /// The founding Ed25519 pubkey — the key whose hash IS the userId.
  /// Equals the current key for never-rotated identities.
  Uint8List get foundingEd25519Pk => rotationChain.isEmpty
      ? ed25519PublicKey
      : rotationChain.first.oldEd25519Pk;

  /// The founding ML-DSA-65 pubkey — the second key whose hash IS the userId
  /// (v4.2 §4.1, S388). Equals the current key for never-rotated identities.
  Uint8List get foundingMlDsaPk => rotationChain.isEmpty
      ? mlDsaPublicKey
      : rotationChain.first.oldMlDsaPk;

  /// True once this identity has soft-re-keyed at least once.
  bool get hasRotated => rotationChain.isNotEmpty;

  /// The FOUNDING secret key of this identity (§15.2).
  ///
  /// ── WHY THIS GETTER EXISTS (path A of the S361 proposal) ────────────
  ///
  /// §15.2 normative: "`K_AB` has exactly one source: the founding keys of
  /// both sides … Because the founding keys are the identity anchor stable
  /// across rotations (§4.1), `K_AB` survives every key rotation without a
  /// transition window."
  ///
  /// Until now the pair key took [ed25519SecretKey] — the CURRENT one.
  /// After a rotation this side computed under a different tag than the
  /// counterpart, which keeps using the founding pubkey. Delivery failed
  /// silently; after the 14-day cap of the transition window (§14.4)
  /// permanently.
  ///
  /// ── WHERE IT COMES FROM, WITHOUT STORING IT ───────────────────────────
  ///
  /// From the HD wallet: the founding keypair IS the derivation at
  /// [hdIndex] (`_generateKeysAsync`, §3.6 invariant "hdIndex implies
  /// deterministic keys from seed", `identity_manager.dart:554-560`).
  /// [rotateIdentityFull] only overwrites the fields and does not touch
  /// the seed — so the derivation stays valid. That is why NOTHING is
  /// cached here and NOTHING is newly persisted: the value can be
  /// recomputed at any time, and a second stored place would be a second
  /// truth about the same key.
  ///
  /// ── THE PROBE, AND WHY IT IS NOT OMITTED ─────────────────
  ///
  /// The derived PUBKEY must match [foundingEd25519Pk] — the anchor on
  /// which the UserID and the outgoing direction hang. Only then does the
  /// derived secret key demonstrably belong to the anchor against which
  /// the counterpart computes. Without this probe the match would be an
  /// assumption (e.g. an identity created the legacy way and later given
  /// a `hdIndex` would silently deliver a foreign key).
  ///
  /// ── THE LIMIT, NAMED INSTEAD OF HIDDEN ─────────────────────────────
  ///
  /// Without [masterSeed]/[hdIndex] (identities created the legacy way)
  /// there is no back-derivation. These cases stay on [ed25519SecretKey] —
  /// which is EXACTLY today's behaviour, so no deterioration, but no
  /// improvement either. Every further device holds the seed (D-39), so
  /// this is not a per-device limit.
  Uint8List get foundingEd25519SecretKey =>
      foundingEd25519SecretKeyDerived ?? ed25519SecretKey;

  /// The founding secret key derived from the seed and checked against the
  /// founding public key — or `null` where it cannot be (no HD wallet, or
  /// the derivation does not match). V4.2 §4.5.4: "An identity whose
  /// founding secret key cannot be derived from the seed on the rotating
  /// device does not rotate — `K_AB` would change silently"
  /// (`CleonaService.rotateIdentityKeys`, E-A8); the delivery layer takes it
  /// as the founding key of a rotated identity (`mycelium_seam.dart`).
  Uint8List? get foundingEd25519SecretKeyDerived {
    final seed = masterSeed;
    final idx = hdIndex;
    if (seed == null || idx == null) {
      if (hasRotated) {
        _log.warn('§15.2: rotated identity without HD wallet '
            '(masterSeed/hdIndex missing) — the founding secret cannot be '
            'recomputed.');
      }
      return null;
    }
    final derived = HdWallet.deriveEd25519(seed, idx);
    if (!_bytesEqual(derived.publicKey, foundingEd25519Pk)) {
      _log.warn('§15.2: the HD derivation at index $idx does NOT match the '
          'founding pubkey — anchor and derivation diverge; no founding '
          'secret key instead of a foreign one.');
      return null;
    }
    return derived.secretKey;
  }

  static bool _bytesEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// User-ID: stable identity across all devices =
  /// SHA-256(kIdentityDomain ‖ founding ed25519_pk ‖ founding mldsa65_pk)
  /// (v4.2 §4.1; until S388 the V3 formula with network_secret still stood here).
  /// Used for contact lookup, sender_id in envelopes, S&F storage key.
  late Uint8List userId;

  /// The identifier under which THIS identity's device set names this device
  /// to its own devices and to its contacts (§4.1, §14.5, §14.9.1):
  /// `SHA-256(kIdentityDomain ‖ Ed25519 device key this device holds for the
  /// identity)`. Since D-101/D-106 it differs per identity, so that a contact
  /// of two identities of one user sees no device identifier both have in
  /// common (§4.4.2, §15.10).
  late Uint8List deviceNodeId;

  /// The node identifier of the device (§4.1): the same derivation applied
  /// to the device-wide Device-Sig key pair — one for all identities of this
  /// device. Only the own devices learn it (§14.7 Type 23 `node`); it
  /// recognises a device across identities and never goes to a contact.
  late Uint8List deviceNodeOfDevice;
  String get deviceNodeOfDeviceHex => bytesToHex(deviceNodeOfDevice);

  // ── 2D-DHT IDENTITY RESOLUTION: DROPPED (S366) ──────────────────
  //
  // Here stood four counter fields (`_authManifestSeq`, `_livenessSeq`,
  // `_deviceKemSeq`, `_lastAuthManifestContentHash`), their getters, three
  // `bump*` methods, `setLastAuthManifestContentHash`, `recoverAuthSeq`
  // as well as `persistIdentityResolutionState` / `_loadIdentityResolutionState`
  // together with the file `<profileDir>/identity_resolution.json.enc`.
  //
  // RE-MEASURED ON 04.09.2026 AGAINST THIS BRANCH: not a single one of these
  // members still had a caller in `lib/`. The only one there ever was,
  // was `IdentityPublisher._publishLivenessNow` in
  // `lib/core/identity_resolution/` — and that directory was deleted with
  // the CUT of 31.08.2026 (`_initIdentityPublisher` in
  // `cleona_service_identity.dart` is an empty body today; until S368 the
  // line number 420 stood here — the file has since become shorter,
  // because the unentered V3 infra entrance of the emergency rotation
  // fell. The symbol name does not wander, the line does). The counters
  // were thus read on every start, never incremented and never written
  // again.
  //
  // IT IS NOT A BACKLOG BUT THE REPLACEMENT. v3_0 §4.3 (2D-DHT
  // Identity Resolution) is REPLACED in V4.1 and not renumbered:
  // V4.1 knows no pollable third-party knowledge, liveness is pairwise
  // (v4_1 §6, §8). Whoever brings these counters back rebuilds the
  // rejected layer.
  //
  // The name `identity_resolution.json` remains in
  // `first_start_wipe.dart` — the list clears out existing
  // installations.

  /// Legacy alias: returns userId (backward compat for identity comparisons).
  /// 50+ places in the codebase compare identity.nodeId with contact IDs,
  /// group member IDs, etc. — all of these are identity operations, not routing.
  Uint8List get nodeId => userId;

  /// Base directory for shared daemon-global resources (device keys, db.key).
  /// Always resolves to ~/.cleona regardless of profileDir.
  final String _baseDir;
  String get baseDir => _baseDir;

  /// The daemon-global device key bundle (Device-Sig + Device-KEM),
  /// set by [initKeys].
  ///
  /// ── WHY IT LIES HERE AND NOT IN THE SERVICE ─────────────────────────
  ///
  /// `cleona_service.dart` (gap G-9) justified the empty field by saying
  /// that "every service with its own `identity.baseDir` would get a
  /// DIFFERENT device keypair" and §3.1 C-1 (all hosted identities share
  /// ONE deviceNodeId) would thereby break. The concern is justified and
  /// the solution is precisely therefore HERE: [initKeys] already loads the
  /// bundle anyway — from [_baseDir], which according to its own
  /// documentation "always resolves to ~/.cleona regardless of profileDir".
  /// It is THE SAME bundle from which [deviceNodeId] derives; C-1 holds
  /// today exactly for that reason. It was just thrown away after this one
  /// derivation.
  ///
  /// So nothing is loaded a second time and no second source is opened —
  /// the existing one is no longer discarded. A service that called
  /// `DeviceKeysStore.loadOrCreate` itself would be the second source that
  /// comment warns against; that stays forbidden.
  ///
  /// Null until [initKeys] has run. Carrier for §7.5/§14.5: without the
  /// private Device-Sig key no approval token comes into existence, and
  /// without a token there is no quorum.
  ///
  /// D-101/D-106 (§4.4.2 "One key set per identity"): this is the device key
  /// set the device holds for THIS identity — its own row of the device
  /// database, not the device-wide row, which only forms
  /// [deviceNodeOfDevice].
  DeviceKeyBundle? _deviceKeys;
  DeviceKeyBundle? get deviceKeys => _deviceKeys;

  /// Whether [initKeys] generated [deviceKeys] in this run — the identity's
  /// first start on this device, or the first start of a version with one
  /// key set per identity. The other own devices then do not know the keys
  /// yet and are sent a Type 9 with them (§14.7 Type 23, D-106).
  bool deviceKeysCreatedNow = false;

  /// HD-Wallet derivation index (null = legacy random keys).
  final int? hdIndex;

  /// Master seed for HD-Wallet derivation (null = legacy).
  final Uint8List? masterSeed;

  /// When this identity was created (from IdentityManager).
  final DateTime createdAt;

  /// Self-declaration: user claims to be 18+ (from IdentityManager).
  bool isAdult;

  /// Opt-in "evaluate channel reports" (from IdentityManager). Like
  /// [isAdult] a setting of the identity on every own device (§15.10,
  /// §14.7 Type 8, D-72); this is the running service's copy.
  bool reviewEnabled;

  /// §13 (S382): runtime mirror of `Identity.restoredFromPhrase`
  /// (identity_manager.dart) — the complete reasoning stands there.
  ///
  /// Not `final`: the marker is deleted as soon as the search has
  /// fulfilled its purpose, and the running service must see that without
  /// a restart.
  bool restoredFromPhrase;

  IdentityContext({
    required this.profileDir,
    required this.displayName,
    this.networkChannel = 'beta',
    String? baseDir,
    this.hdIndex,
    this.masterSeed,
    DateTime? createdAt,
    this.isAdult = false,
    this.reviewEnabled = true,
    this.restoredFromPhrase = false,
  })  : _baseDir = baseDir ?? _resolveBaseDir(),
        createdAt = createdAt ?? DateTime.now(),
        _log = CLogger.get('identity', profileDir: profileDir) {
    // `displayName` is `final` here — a registration in the constructor is
    // therefore complete. It stands BEFORE every log line of this context,
    // in particular before `_log.debug('Identity displayName=...')`
    // further below.
    LogRedaction.registerName(displayName);
  }

  /// Daemon-global default base dir (§3.1). Deliberately takes no
  /// `profileDir`: the base dir is per-DEVICE, never per-profile. Callers
  /// that need isolation (tests, multi-device scenarios) MUST pass an
  /// explicit `baseDir` — setting only `profileDir` does not isolate
  /// device keys or db.key.
  static String _resolveBaseDir() => AppPaths.dataDir;

  // ── Shared startup sequence (S106 fix) ──────────────────────────────
  // Single source of truth for crypto init + IdentityContext creation.
  // All entry points (service_daemon, main.dart) use these
  // instead of duplicating the init sequence.

  /// §4.5.2: Initialize crypto subsystem — keyring + migration.
  /// Call once at daemon/app startup before any key access.
  /// On Android/iOS: call MobileKeyringService.init() BEFORE this.
  static Future<void> initCrypto(String baseDir) async {
    // ── THE DELETION PATH AT FIRST START (§21.4, AP-8) ───────────────────
    //
    // Owner decision of 03.09.2026, option A of the S363 proposal: a
    // first start without the V4.1 marker deletes the profile content
    // completely and creates an empty one. Reasoning, markers and deletion
    // set: `lib/core/platform/first_start_wipe.dart`.
    //
    // **MUST BE THE FIRST LINE.** Not only "before
    // `migrateDeviceScopedFiles`" (otherwise the migration first re-keys
    // what falls right afterwards), but before EVERY step of this
    // sequence: `KeyringService.init` builds a `CLogger` on `baseDir`,
    // and every construction of `FileEncryption(baseDir:)` without a key
    // creates `db.key` ANEW (`file_encryption.dart:66-68`).
    // `db.key` stands in `FirstStartWipe.baseEvidenceFiles`; whoever writes
    // before the deletion path produces, on a real fresh start, the very
    // evidence by which it recognises legacy holdings.
    final wipeReport = FirstStartWipe.runFirstStartWipe(baseDir);

    final keyring = await KeyringService.init(baseDir);

    // §4.2 (D-130): name the AES-256-GCM way of this process once at start —
    // libsodium where the processor carries it, otherwise the software way.
    // Here and not earlier: the line above has built the logger on `baseDir`
    // (the deletion path must run before any write, see above).
    CLogger.get('identity', profileDir: baseDir)
        .info(SodiumFFI().aesGcmBackendDescription);

    // ── THE SECOND HALF OF THE SAME WIPE (RB-4, S370) ───────────────
    //
    // The line above clears the disk. On four of five platforms the
    // keyring does NOT lie on the disk (GNOME keyring via `secret-tool`,
    // macOS Keychain, Android/iOS backend) and therefore stayed: measured
    // on 06.09.2026, `hasMasterSeed()` kept returning `true` after the wipe
    // and `loadMasterSeed()` the V3 seed byte-IDENTICALLY. A surviving V3
    // seed is a compatibility path — and there is none on this line.
    //
    // **Why here and not in `runFirstStartWipe`:** the deletion path must
    // run BEFORE `KeyringService.init` (see reasoning above, D3 in the
    // guard). At that time there is no backend. The keyring therefore
    // goes one line later.
    //
    // **Only on a wipe that really ran.** `wipeReport == null` means: V4.1
    // marker present or no profile there at all. In both cases the keyring
    // stays untouched — otherwise the first start of a freshly created
    // identity would take away its own seed.
    //
    if (wipeReport != null) {
      FirstStartWipe.wipeKeyringSecrets(keyring, baseDir, report: wipeReport);
    }

    // ── THE DEVICE FILES THE DEVICE DATABASE SUPERSEDED (S403) ──────────
    //
    // The list of identities, the device keys and the device-wide settings
    // lie in `device.db` since S403. What an earlier build of this line
    // left under the old file names is removed here, at every start, and
    // not read (`superseded_device_files.dart`).
    //
    // S451: from the line above on, each step says its duration
    // ([startStep], a measurement — `mycelium/berichte/S451-RCA-WIN-START.md`
    // W-2: 39 s between that line and "Keys loaded", no step named).
    final steps = CLogger.get('identity', profileDir: baseDir).info;
    startStep('superseded device files', steps, () =>
        removeSupersededDeviceFiles(baseDir,
            log: CLogger.get('identity', profileDir: baseDir)));

    // ── NO LEGACY KEY PATH (S438, inventory W3 C7, v4_2 §4.5.2) ─────────
    //
    // Here stood, until S438, the file-to-keyring reconciliation
    // (`reconcileKeyringDeposit`), the re-sealing of device-wide files that
    // lay under a found `db.key` (`KeyMigration.migrateDeviceScopedFiles`)
    // and the cleaner of that key (`LegacyKeyPurge`). All three worked on a
    // `db.key` or on files under it. No profile a 4.2 build can load
    // carries one: the last writer fell in S368 (05.09.2026), profiles of
    // store schema 2 are refused since S393, and a profile without the
    // marker of this line is wiped above. §4.5.2: no code path creates or
    // reads a `db.key`.

    // S363: a twin of the 24 words that a keyring holds ungated is moved
    // behind the device code lock as soon as it is open. Without a lock
    // (every non-Android platform, thus also the daemon) the call is a
    // no-op.
    await startStepAsync('seed phrase gate', steps,
        () => IdentityManager(baseDir: baseDir).reconcileSeedPhraseGate());
  }

  /// The key under which the files of THIS identity lie:
  /// `deriveFileEncKey(masterSeed, hdIndex)` and nothing else. No key is
  /// ever written next to the ciphertext (S368), and since S407 (owner
  /// decision 08.10.2026, S403 V16 = B) there is no stage for an identity
  /// without a seed either — without one this throws.
  Uint8List? _resolvedFileEncKey;

  Future<Uint8List> _dissolveFileEncKey() async {
    final derived = _fileEncKey;
    if (derived == null) {
      throw StateError(_noSeedMessage);
    }
    return _resolvedFileEncKey = derived;
  }

  /// Every start path reads the master seed before it builds an identity
  /// (`service_daemon.dart`, `main.dart`, `ios_background_fetch.dart`,
  /// `scripts/init_profile.dart`); an identity without one does not exist
  /// (§4.5.2, §21.4.1). Owner decision 08.10.2026 (S403 V16 = B): the
  /// former special path for guards without a seed is gone.
  String get _noSeedMessage =>
      'Identity without master seed or HD index in $profileDir — there is '
      'no such identity (§4.5.2, §21.4.1); every start path reads the seed '
      'first.';

  /// The device-wide device keys (§4.1, §4.4.2), from the device database
  /// (`DeviceKeysStore.loadOrCreate`) under `deriveSharedFileEncKey(seed)`,
  /// created at the first start and the same ever after — they form only
  /// the node identifier of the device. Fail-loud (§4.5.2): a device
  /// database that does not open THROWS, and without a master seed there is
  /// no device database — and no identity (S407).
  DeviceKeyBundle _deviceNodeKeysOf() {
    final seed = masterSeed;
    if (seed == null) throw StateError(_noSeedMessage);
    return DeviceKeysStore.loadOrCreate(
        baseDir: _baseDir, key: HdWallet.deriveSharedFileEncKey(seed));
  }

  /// The device key set this device holds for THIS identity (§4.4.2 "One key
  /// set per identity", D-106): its own row of the device database under the
  /// HD index, generated at the identity's first start here. Fail-loud as
  /// [_deviceNodeKeysOf].
  ({DeviceKeyBundle bundle, bool created}) _deviceKeysOf() {
    final seed = masterSeed;
    final index = hdIndex;
    if (seed == null || index == null) throw StateError(_noSeedMessage);
    return DeviceKeysStore.loadOrCreateFor(
        baseDir: _baseDir,
        key: HdWallet.deriveSharedFileEncKey(seed),
        index: index);
  }

  /// The resolved key for the SYNCHRONOUS write paths.
  ///
  /// [_dissolveFileEncKey] is `async` (the keyring may cost a process
  /// call) and runs once in [initKeys]; after that the result stands here.
  /// The remaining places are synchronous and take it from here — they all
  /// run AFTER [initKeys].
  Uint8List? get _fileEncKeyEffective => _fileEncKey ?? _resolvedFileEncKey;

  /// Create a fully-configured IdentityContext from an Identity record.
  /// Ensures masterSeed, hdIndex, baseDir, networkChannel are always set.
  static Future<IdentityContext> createFromIdentity({
    required Identity identity,
    required String baseDir,
    required Uint8List? masterSeed,
    String? overrideDisplayName,
  }) async {
    // S451 (W-2): the build is said once the context's own log exists.
    final watch = Stopwatch()..start();
    final ctx = IdentityContext(
      profileDir: identity.profileDir,
      baseDir: baseDir,
      displayName: overrideDisplayName ?? identity.displayName,
      networkChannel: activeNetworkChannel.name,
      hdIndex: identity.hdIndex,
      masterSeed: masterSeed,
      createdAt: identity.createdAt,
      isAdult: identity.isAdult,
      reviewEnabled: identity.reviewEnabled,
      restoredFromPhrase: identity.restoredFromPhrase,
    );
    ctx._log.info('${kStartStepPrefix}identity context build: '
        '${watch.elapsedMilliseconds} ms');
    await ctx.initKeys();
    identity.nodeIdHex = ctx.userIdHex;
    return ctx;
  }

  /// nodeIdHex returns the per-device routing ID (used by transport layer).
  /// For service-level identification (contacts, groups, channels), use userIdHex.
  String get nodeIdHex => bytesToHex(deviceNodeId);
  String get userIdHex => bytesToHex(userId);
  String get deviceNodeIdHex => bytesToHex(deviceNodeId);

  /// §3.7 step 5: per-identity FileEncryption key derived from master seed.
  /// Null for legacy profiles without HD-Wallet (random keys, pre-migration).
  Uint8List? get _fileEncKey =>
      (masterSeed != null && hdIndex != null)
          ? HdWallet.deriveFileEncKey(masterSeed!, hdIndex!)
          : null;

  // ── THE ENCRYPTED STORAGE OF THIS IDENTITY (S366, §21.4) ─────
  //
  // WHY IT LIES HERE AND NOT IN THE SERVICE. Until S366 `CleonaService.store`
  // was the only opener. That held as long as only service collections
  // were switched — but [initKeys] runs BEFORE there is a
  // `CleonaService` (`IdentityContext.createFromIdentity` ->
  // `initKeys`, only afterwards `CleonaService(identity: ...)`). The owner
  // of the storage must therefore be the one that can hold its key:
  // profile directory, master seed and HD index all lie here.
  //
  // `CleonaService.store` has since forwarded here — ONE handle per
  // identity on ONE file, not two.
  //
  // ── THE UNLOCK CHAIN, RE-MEASURED (S366) ───────────────────────
  //
  // What is needed to OPEN the storage cannot lie in it. Measured against
  // the start order, these are exactly two things, and both lie outside:
  //   * the master seed — keyring, otherwise `<baseDir>/master_seed.json`
  //     (`IdentityManager.loadMasterSeed`, explicitly justified there),
  //   * the list of identities, which carries the `hdIndex` — in the
  //     device database since S403 (`<baseDir>/device.db`, which opens
  //     under the seed alone), a file of its own before.
  // The start paths fetch the seed, `hdIndex` comes from the list — and
  // only AFTER that does `createFromIdentity` call
  // `initKeys()`. `keys.json` was thus never part of the unlock chain,
  // but always its consumer.
  MessageStore? _store;

  /// The storage of this identity, or `null` if no seed-derived key
  /// exists — which after [initKeys] cannot be: [initKeys] throws without
  /// a seed (S407). `null` remains only for a context whose keys were never
  /// initialised.
  MessageStore? get storeOrNull {
    final k = _fileEncKey;
    if (k == null) return null;
    if (_storeRetired) {
      // S427-NT-2: a wiped identity's store stays closed. Reopened, it
      // recreated `messages.db` (with `-wal`/`-shm`) and held the profile
      // directory on Windows, so its deletion failed with errno 32 (run
      // 20261118-101320). The caller is named: who still reaches for it.
      _log.warn('Store of a wiped identity not opened again — caller: '
          '${StackTrace.current.toString().split('\n').skip(1).take(6).join(' | ')}');
      return null;
    }
    if (_store != null) return _store;
    Directory(profileDir).createSync(recursive: true);
    return _store = MessageStore.open('$profileDir/messages.db', k, logger: _log);
  }

  /// The DEVICE database (`device.db` in [_baseDir], S403; v4_2 §21.4.1)
  /// for a reader — `null` without a master seed (it opens only under the
  /// key derived from the seed) or where none lies (the reader does not
  /// create it). For state of the device that a service of this identity
  /// reads, so that every identity of the device reads the same value.
  DeviceStore? get deviceStoreOrNull {
    final seed = masterSeed;
    if (seed == null) return null;
    return DeviceStore.atIfPresent(
        _baseDir, HdWallet.deriveSharedFileEncKey(seed));
  }

  /// The DEVICE database for a writer — created if it is not there; `null`
  /// without a master seed. There is no falling back to the database of
  /// the identity: a device setting written there would be one value per
  /// identity again.
  DeviceStore? deviceStoreForWrite() {
    final seed = masterSeed;
    if (seed == null) return null;
    return DeviceStore.at(_baseDir, HdWallet.deriveSharedFileEncKey(seed));
  }

  /// Closes the storage. Callable separately, so that an identity switch
  /// does not leave the file open.
  void closeStore() {
    _store?.close();
    _store = null;
  }

  bool _storeRetired = false;

  /// Whether [retireStore] ran: the identity was wiped on this device.
  bool get storeRetired => _storeRetired;

  /// Closes the storage for good — the identity is being wiped (§21.5.2,
  /// §14.4, §13.3.4): [storeOrNull] does not open it again (S427-NT-2).
  void retireStore() {
    closeStore();
    _storeRetired = true;
  }

  /// The area with the key material of this identity.
  static const String areaKeys = 'keys';

  /// The ONE row in it. The key material is fixed in the number of its
  /// fields; it does not grow.
  static const String keyKeys = '_';

  /// The rotation chain (SR-2) — AN AREA OF ITS OWN, and for the same
  /// reason for which `syschan_records`/`syschan_gone` and
  /// `devices`/`device_sync_dedup` are also separate: it GROWS. Every soft
  /// re-key appends a link of about 4 kB, and none is ever removed
  /// (`foundingEd25519Pk` needs the first link forever). If it lay as a
  /// field in the `keys` row, every rotation would rewrite the whole chain
  /// — exactly the full write the table is built against. Here one link
  /// costs one row.
  static const String areaRotationChain = 'key_rotation_chain';

  /// What the delivery layer and the contacts still have to learn of the last
  /// change of the signing keys (§4.5.4) — ONE row, written in one write with
  /// the keys ([keysAtomic]) and removed when both know. It names the
  /// day-key seed of the replaced key: never handed to another device, never
  /// logged.
  static const String areaKeyTakeover = 'key_takeover';
  static const String _keyTakeoverRow = 'open';

  /// The open row of [areaKeyTakeover], `null` when nothing is owed.
  Map<String, dynamic>? get keyTakeoverOpen =>
      storeOrNull?.loadArea(areaKeyTakeover)[_keyTakeoverRow];

  /// Writes the row of [areaKeyTakeover]; `null` removes it.
  void keyTakeoverPut(Map<String, dynamic>? row) {
    final deposit = storeOrNull;
    if (deposit == null) throw StateError(_noSeedMessage);
    if (row == null) {
      deposit.removeEntry(areaKeyTakeover, _keyTakeoverRow);
    } else {
      deposit.putEntry(areaKeyTakeover, _keyTakeoverRow, row);
    }
  }

  /// Runs [body] as ONE write of the store: the key row, the chain links and
  /// the row of [areaKeyTakeover] stand together or not at all.
  T keysAtomic<T>(T Function() body) {
    final deposit = storeOrNull;
    if (deposit == null) throw StateError(_noSeedMessage);
    return deposit.transaction(body);
  }

  /// Loads the key material of this identity — or generates it.
  ///
  /// S366: from the encrypted storage (area [areaKeys], chain in
  /// [areaRotationChain]) instead of from `keys.json.enc`. The takeover
  /// step for legacy holdings is deliberately dropped; the reasoning
  /// stands above `MessageStore.putEntry` (first-start deletion,
  /// owner decision 3 of 03.09.2026).
  ///
  /// Also dropped: the branch that tentatively opened `keys.json.enc` with
  /// the legacy `db.key` and then re-encrypted it. It had exactly the same
  /// subject — legacy profiles — and that does not exist.
  ///
  /// ── THE DATA-LOSS LATCH THAT NEVER EXISTED HERE ──────────────────
  ///
  /// The previous version ran into the `else` branch on `json == null`
  /// and GENERATED NEW KEYS. But `FileEncryption.readJsonFile` returns
  /// `null` not only if the file is missing, but also if it cannot be
  /// decrypted (own documentation: "Returns null if file doesn't exist
  /// **or cannot be decrypted**"). A single flipped bit in
  /// `keys.json.enc` thus cost the identity: new Ed25519 key, new user
  /// ID, every contact points to a stranger, every group loses the member
  /// — and the log said "New keys generated", as if it were a first
  /// start.
  ///
  /// The latch now measures on the carrier: if the area holds rows
  /// (`countArea`) from which nevertheless no key set can be built, it
  /// THROWS. An empty area remains the first start. The same for the
  /// rotation chain: if even just its FIRST link is missing,
  /// `foundingEd25519Pk` wanders onto today's key and the user ID of the
  /// identity changes (§3.1 stable anchor / SR-2) — so there too it throws
  /// instead of guessing.
  Future<void> initKeys() async {
    // The key comes from the seed alone ([_dissolveFileEncKey]); without a
    // seed this throws before anything is read or written (S407).
    // S451 (W-2): each step says its duration ([startStep], a measurement).
    final fileEnc = FileEncryption(baseDir: _baseDir,
        key: await startStepAsync('file key', _log.info, _dissolveFileEncKey));
    final deposit =
        startStep('messages.db open', _log.info, () => storeOrNull!);
    final Map<String, dynamic>? json = startStep(
        'keys read', _log.info, () => _readKeysOutDeposit(deposit));

    if (json != null) {
      startStep('keys apply', _log.info, () => _keysApply(json));
      if (json['keys_created_at'] != null) {
        keysCreatedAt = DateTime.fromMillisecondsSinceEpoch(json['keys_created_at'] as int);
      } else {
        // Migrate legacy keys: set creation time to now, rotation starts in 7 days
        keysCreatedAt = DateTime.now();
        _saveKeys(fileEnc);
      }
      // SR-2: the rotation chain, from its own area of the storage.
      rotationChain.clear();
      startStep('rotation chain read', _log.info,
          () => _readRotationChainOutDeposit(deposit));
      _log.info('Keys loaded'
          '${rotationChain.isNotEmpty ? ' (rotation chain: ${rotationChain.length} link(s))' : ''}');
    } else {
      await _generateKeysAsync();
      keysCreatedAt = DateTime.now();
      _saveKeys(fileEnc);
      _log.info('New keys generated');
    }

    // Compute User-ID: SHA-256(kIdentityDomain + FOUNDING ed25519 pk) —
    // stable anchor (v4.1 §4.1 / SR-2). `kIdentityDomain` is the PUBLIC,
    // channel-specific domain constant; it replaced the maintainer-key-derived
    // `NetworkSecret.identitySecret` because §4.1 forbids binding network
    // identity to the maintainer key. For never-rotated identities the founding
    // key IS the current key; after a soft re-key the userId stays pinned to
    // the chain's first link.
    // S388 ("identifier = A", v4.2 §4.1): the UserID depends on BOTH
    // founding signing keys, Ed25519 AND ML-DSA-65 — the same value as
    // `Address.identifier` in mycelium and the card fingerprint.
    userId = HdWallet.computeUserId(foundingEd25519Pk, foundingMlDsaPk);

    // The node identifier of the device from the device-wide Device-Sig
    // keypair (§4.1): all IdentityContexts of this device load the SAME row
    // of the device database (`device.db` in baseDir, S403) and derive the
    // SAME value. The device database opens under the device-wide key
    // derived from the master seed, not under the key of an identity.
    deviceNodeOfDevice = HdWallet.computeDeviceNodeId(
        _deviceNodeKeysOf().sig.ed25519PublicKey);
    // D-101/D-106 (§4.4.2): the device keys of THIS identity, and the
    // identifier its device set names this device by. S360: the bundle is
    // KEPT instead of thrown away after the one derivation — see
    // [deviceKeys].
    final own = _deviceKeysOf();
    _deviceKeys = own.bundle;
    // Kept across a second `initKeys` of the same context in this run.
    deviceKeysCreatedNow = deviceKeysCreatedNow || own.created;
    deviceNodeId = HdWallet.computeDeviceNodeId(own.bundle.sig.ed25519PublicKey);

    // S362: the display name is now only on `debug`. The identifiers
    // carry the diagnosis; the name is the part that names a person.
    _log.debug('Identity displayName="$displayName"');
    _log.info('Identity User-ID: ${userIdHex.substring(0, 16)}... '
        'Device-Node-ID: ${deviceNodeIdHex.substring(0, 16)}...');

    // ── `device_kem_public.json` IS NO LONGER WRITTEN (S401, U-2) ──────────
    //
    // Until S401 every start of every identity wrote this file into the
    // device directory, unencrypted: the device node ID, the device's two
    // public KEM keys and — since S368 — the identity's public signing key
    // and founding key. S362 kept it in plaintext for a price that was real
    // then: three E2E suites read it with `adb run-as … cat`
    // (`gui-01b-ensure-contacts-android`,
    // `gui-01c-ensure-contacts-avm-pair`, `gui-55-identity-resolution`).
    // The same note left open "that a pure test crutch is written at all on
    // every production start".
    //
    // That question is answered by what became of the readers: all three
    // suites are switched off as V3 (`test.skip(true, v3ReturnRoute(…))`,
    // `test.describe.skip`, S382/S383) — they built a ContactSeed from the
    // file, a thing this line no longer has (a contact arises from an
    // invitation card, §15.2). Nothing in `lib/`, `bin/`, `scripts/` or the
    // native shells reads the file. What stayed was a writer without a
    // reader that put, next to the device keys, a file saying which
    // identity this device runs — and with several identities the one that
    // happened to start last.
    //
    // So the writer is gone, and what an earlier build left is removed
    // here, at the place that wrote it at every start. One `existsSync`.
    try {
      final left = File('$_baseDir/device_kem_public.json');
      if (left.existsSync()) {
        left.deleteSync();
        _log.info('Removed device_kem_public.json — a file of an earlier '
            'build that named this device together with its identity');
      }
    } catch (e) {
      _log.warn('device_kem_public.json could not be removed: $e');
    }
  }

  /// The fields of a `keys` row (the layout of [_saveKeys]).
  void _keysApply(Map<String, dynamic> json) {
    ed25519PublicKey = hexToBytes(json['ed25519_pk'] as String);
    ed25519SecretKey = hexToBytes(json['ed25519_sk'] as String);
    mlDsaPublicKey = hexToBytes(json['ml_dsa_pk'] as String);
    mlDsaSecretKey = hexToBytes(json['ml_dsa_sk'] as String);
    x25519PublicKey = hexToBytes(json['x25519_pk'] as String);
    x25519SecretKey = hexToBytes(json['x25519_sk'] as String);
    mlKemPublicKey = hexToBytes(json['ml_kem_pk'] as String);
    mlKemSecretKey = hexToBytes(json['ml_kem_sk'] as String);
    // The previous generation (rotation fallback), if present.
    previousX25519Sk = json['prev_x25519_sk'] == null
        ? null
        : hexToBytes(json['prev_x25519_sk'] as String);
    previousMlKemSk = json['prev_ml_kem_sk'] == null
        ? null
        : hexToBytes(json['prev_ml_kem_sk'] as String);
    keyRotatedAt = json['key_rotated_at'] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(json['key_rotated_at'] as int);
    if (json['keys_created_at'] != null) {
      keysCreatedAt =
          DateTime.fromMillisecondsSinceEpoch(json['keys_created_at'] as int);
    }
    // D-161: the renewal root — a row of 4.2.8/4.2.9 has none.
    final root = json['renewal_root'], pending = json['renewal_pending'];
    renewalRoot = root is String ? hexToBytes(root) : null;
    renewalRootNumber = json['renewal_number'] as int? ?? 0;
    renewalRootPending = pending is String ? hexToBytes(pending) : null;
  }

  /// B-4b (§14.6.2, D-39): the key state an existing own device handed
  /// over — the current signing keys with the rotation chain and the
  /// current and previous KEM generation with its time. Written as it came
  /// and read back like at start. The caller has checked that [row] and
  /// [chain] continue THIS identity (the UserID does not change).
  void keysTakeOver(
      Map<String, dynamic> row, Map<String, Map<String, dynamic>> chain) {
    final deposit = storeOrNull;
    if (deposit == null) {
      throw StateError('keys handed over to an identity without storage');
    }
    deposit.transaction(() {
      deposit.replaceArea(areaRotationChain, chain);
      deposit.putEntry(areaKeys, keyKeys, row);
      // What this device still owed for its own keys fell with them.
      deposit.replaceArea(areaKeyTakeover, const {});
    });
    rotationChain.clear();
    _readRotationChainOutDeposit(deposit);
    _keysApply(row);
    _log.info('Keys handed over by an own device taken over (§14.6.2): '
        'chain ${rotationChain.length} link(s), previous KEM generation '
        '${previousX25519Sk == null ? "none" : "kept"}');
  }

  /// Reads the `keys` row — with the latch from [initKeys].
  Map<String, dynamic>? _readKeysOutDeposit(MessageStore deposit) {
    final line = deposit.loadArea(areaKeys)[keyKeys];
    if (line != null) return line;

    final present = deposit.countArea(areaKeys);
    if (present > 0) {
      throw StateError(
          'IdentityContext: the area `$areaKeys` holds $present '
          'row(s), but no readable key set — NO new keys '
          'are generated. New keys would mean: a new '
          'Ed25519 root, a new user ID, every contact and every group '
          'points to a stranger (§3.1 stable anchor).');
    }
    return null; // First start — there is nothing yet.
  }

  /// Reads the rotation chain — with the latch from [initKeys].
  void _readRotationChainOutDeposit(MessageStore deposit) {
    final lines = deposit.loadArea(areaRotationChain);
    final present = deposit.countArea(areaRotationChain);
    if (lines.length < present) {
      throw StateError(
          'IdentityContext: the area `$areaRotationChain` holds '
          '$present link(s), of which only ${lines.length} '
          'can be unpacked — NO incomplete chain is '
          'returned. If the first link is missing, `foundingEd25519Pk` moves '
          'to the current key and the user ID of the identity '
          'changes (SR-2 / §7.4b).');
    }
    // The storage does not guarantee any order; but the chain is an
    // order. The key IS the position.
    final positions = lines.keys.map(int.parse).toList()..sort();
    for (final i in positions) {
      rotationChain.add(StoredRotationLink.fromJson(lines['$i']!));
    }
  }

  Future<void> _generateKeysAsync() async {
    final sodium = SodiumFFI();

    // Ed25519 + X25519: deterministic from seed if HD-Wallet, random otherwise
    if (masterSeed != null && hdIndex != null) {
      final edKeys = HdWallet.deriveEd25519(masterSeed!, hdIndex!);
      ed25519PublicKey = edKeys.publicKey;
      ed25519SecretKey = edKeys.secretKey;
      _log.info('Ed25519 keys derived from HD-Wallet index $hdIndex');
    } else {
      final edKeys = sodium.generateEd25519KeyPair();
      ed25519PublicKey = edKeys.publicKey;
      ed25519SecretKey = edKeys.secretKey;
    }

    x25519PublicKey = sodium.ed25519PkToX25519(ed25519PublicKey);
    x25519SecretKey = sodium.ed25519SkToX25519(ed25519SecretKey);

    // PQ keys: deterministic from seed (seed recovery), or random.
    // Background isolate avoids ANR on Android (15-30s on slow devices).
    final ({Uint8List mlDsaPk, Uint8List mlDsaSk, Uint8List mlKemPk, Uint8List mlKemSk}) pqKeys;
    if (masterSeed != null && hdIndex != null) {
      pqKeys = await generatePqKeysDeterministicIsolated(masterSeed!, hdIndex!);
      _log.info('PQ keys derived deterministically from HD-Wallet index $hdIndex');
    } else {
      pqKeys = await generatePqKeysIsolated();
    }
    mlDsaPublicKey = pqKeys.mlDsaPk;
    mlDsaSecretKey = pqKeys.mlDsaSk;
    mlKemPublicKey = pqKeys.mlKemPk;
    mlKemSecretKey = pqKeys.mlKemSk;
  }

  /// Writes the key material.
  ///
  /// `putEntry` and not `replaceArea` — for BOTH areas, but for two
  /// different reasons: the `keys` row is the only copy of the secret keys
  /// of this identity, and `replaceArea` would delete it first; the
  /// rotation chain grows monotonically, and a link never disappears
  /// from it.
  void _saveKeys(FileEncryption fileEnc) {
    Directory(profileDir).createSync(recursive: true);
    final data = <String, dynamic>{
      'ed25519_pk': bytesToHex(ed25519PublicKey),
      'ed25519_sk': bytesToHex(ed25519SecretKey),
      'ml_dsa_pk': bytesToHex(mlDsaPublicKey),
      'ml_dsa_sk': bytesToHex(mlDsaSecretKey),
      'x25519_pk': bytesToHex(x25519PublicKey),
      'x25519_sk': bytesToHex(x25519SecretKey),
      'ml_kem_pk': bytesToHex(mlKemPublicKey),
      'ml_kem_sk': bytesToHex(mlKemSecretKey),
    };
    if (previousX25519Sk != null) data['prev_x25519_sk'] = bytesToHex(previousX25519Sk!);
    if (previousMlKemSk != null) data['prev_ml_kem_sk'] = bytesToHex(previousMlKemSk!);
    if (keyRotatedAt != null) data['key_rotated_at'] = keyRotatedAt!.millisecondsSinceEpoch;
    if (keysCreatedAt != null) data['keys_created_at'] = keysCreatedAt!.millisecondsSinceEpoch;
    // D-161 (§4.3): only once this identity drew a root — the row stays the
    // row of 4.2.8/4.2.9 otherwise, and an older reader passes the keys over.
    if (renewalRoot != null) {
      data['renewal_root'] = bytesToHex(renewalRoot!);
      data['renewal_number'] = renewalRootNumber;
    }
    if (renewalRootPending != null) {
      data['renewal_pending'] = bytesToHex(renewalRootPending!);
    }

    final deposit = storeOrNull;
    if (deposit == null) throw StateError(_noSeedMessage);

    // ONE write for the key set and the chain (S477 L-3): keys without their
    // last link are keys no contact can connect to the identifier (§4.5.4),
    // and at the first rotation the user ID itself hangs on that link. No
    // later run appends a link that is missing.
    deposit.transaction(() {
      deposit.putEntry(areaKeys, keyKeys, data);
      for (var i = 0; i < rotationChain.length; i++) {
        deposit.putEntry(areaRotationChain, '$i', rotationChain[i].toJson());
      }
    });
  }

  /// Check if KEM keys need rotation (older than [kKemRotationInterval]).
  ///
  /// ── THE NUMBER STOOD HERE TWICE, BARE (S363) ──────────────────────
  ///
  /// Until S363 a literal `7` stood in both branches, and there was no
  /// named constant for it. But the same quantity also decides from when
  /// on a STORED copy of foreign KEM keys misses the one previous
  /// generation from §4.5.4 ([kemCopyFreshness]). Two literals for one
  /// quantity means: the freshness rule would hang on a number that only
  /// coincides with the rotation interval by chance. It now stands once,
  /// in `kem_generation.dart`.
  bool needsRotation() {
    final now = DateTime.now();
    // If rotated before, check time since last rotation
    if (keyRotatedAt != null) {
      return now.difference(keyRotatedAt!) >= kKemRotationInterval;
    }
    // Never rotated: check time since key creation
    if (keysCreatedAt != null) {
      return now.difference(keysCreatedAt!) >= kKemRotationInterval;
    }
    return false;
  }

  /// Rotate x25519 + ML-KEM keys. Moves current to previous, generates new.
  /// ML-KEM keygen runs in background isolate to avoid ANR on Android.
  Future<void> rotateKemKeys() async {
    final fileEnc = FileEncryption(baseDir: _baseDir, key: _fileEncKeyEffective);
    final sodium = SodiumFFI();

    // Move current to previous
    previousX25519Sk = x25519SecretKey;
    previousMlKemSk = mlKemSecretKey;

    // Generate new x25519 (independent, not derived from ed25519)
    final newX25519 = sodium.generateX25519KeyPair();
    x25519PublicKey = newX25519.publicKey;
    x25519SecretKey = newX25519.secretKey;

    // Generate new ML-KEM in background isolate (avoids ANR)
    final newKem = await generateMlKemIsolated();
    mlKemPublicKey = newKem.publicKey;
    mlKemSecretKey = newKem.secretKey;

    keyRotatedAt = DateTime.now();
    _saveKeys(fileEnc);
    _log.info('KEM keys rotated. Previous keys kept for '
        '${previousKeyRetention.inDays} days.');
  }

  /// Since when the current KEM generation stands: its rotation time, or
  /// the creation of the keys when it never rotated. `null` without either.
  DateTime? get kemGenerationSince => keyRotatedAt ?? keysCreatedAt;

  /// §14.7 Type 19 `KEM_ROTATED` (§4.5.4, D-40): takes the generation another
  /// own device rotated to as the current one. The current generation
  /// becomes the ONE previous one — exactly what [rotateKemKeys] does on the
  /// rotating device, so both devices hold the same pair of generations.
  /// [at] is the rotating device's time; it becomes [keyRotatedAt], so both
  /// devices count the next interval and the retention from the same instant.
  void adoptKemGeneration({
    required Uint8List x25519Pk,
    required Uint8List x25519Sk,
    required Uint8List mlKemPk,
    required Uint8List mlKemSk,
    required DateTime at,
  }) {
    final fileEnc = FileEncryption(baseDir: _baseDir, key: _fileEncKeyEffective);
    previousX25519Sk = x25519SecretKey;
    previousMlKemSk = mlKemSecretKey;
    x25519PublicKey = x25519Pk;
    x25519SecretKey = x25519Sk;
    mlKemPublicKey = mlKemPk;
    mlKemSecretKey = mlKemSk;
    keyRotatedAt = at;
    _saveKeys(fileEnc);
    _log.info('KEM generation of another own device taken over (Type 19). '
        'Previous keys kept for ${previousKeyRetention.inDays} days.');
  }

  /// Emergency full identity rotation (§26.6.2).
  /// Replaces ALL keys (Ed25519, ML-DSA, X25519, ML-KEM), recomputes Node-ID,
  /// keeps old KEM secret keys as previous for the [previousKeyRetention]
  /// transit-message grace period.
  void rotateIdentityFull({
    required Uint8List newEd25519Pk,
    required Uint8List newEd25519Sk,
    required Uint8List newMlDsaPk,
    required Uint8List newMlDsaSk,
    required Uint8List newX25519Pk,
    required Uint8List newX25519Sk,
    required Uint8List newMlKemPk,
    required Uint8List newMlKemSk,
    StoredRotationLink? link,
  }) {
    final fileEnc = FileEncryption(baseDir: _baseDir, key: _fileEncKeyEffective);

    // S414: [link] — the link the rotating device already formed with
    // [rotationLinkTo] and handed to its siblings in their key packages
    // (§14.7 Type 16), so that every device keeps the SAME chain.
    if (link != null) {
      rotationChain.add(link);
    } else {
      rotationChain.add(rotationLinkTo(newEd25519Pk, newMlDsaPk));
    }
    _replaceKeysAfterLink(fileEnc,
        newEd25519Pk: newEd25519Pk,
        newEd25519Sk: newEd25519Sk,
        newMlDsaPk: newMlDsaPk,
        newMlDsaSk: newMlDsaSk,
        newX25519Pk: newX25519Pk,
        newX25519Sk: newX25519Sk,
        newMlKemPk: newMlKemPk,
        newMlKemSk: newMlKemSk);
  }

  /// The continuity link from the current signing keys to [newEd25519Pk] /
  /// [newMlDsaPk], signed hybrid by the current secret keys (§4.5.4) — not
  /// yet appended.
  StoredRotationLink rotationLinkTo(Uint8List newEd25519Pk, Uint8List newMlDsaPk) {
    // SR-2 (§3.1 stable anchor / §7.4b step 4): append the continuity link
    // BEFORE replacing keys — the OLD secret key signs the successor pubkeys
    // (`newEd25519Pk || newMlDsaPk`, the §4.3 RotationChainLink shape).
    // Ed25519 signing is deterministic, so a twin device re-deriving the
    // same new keys from the synced entropy produces a byte-identical
    // Ed25519 link signature. The ML-DSA signature next to it is NOT
    // (liboqs signs hedged) — two twins produce different bytes there.
    // That is without consequence: no consumer compares links across
    // devices, and every checker checks the signature instead of comparing
    // it (S392, measured in
    // `test/smoke/smoke_syschan_rotation_chain.dart`).
    final linkContent =
        StoredRotationLink.linkContentOf(newEd25519Pk, newMlDsaPk);
    return StoredRotationLink(
      oldEd25519Pk: ed25519PublicKey,
      oldMlDsaPk: mlDsaPublicKey,
      newEd25519Pk: newEd25519Pk,
      newMlDsaPk: newMlDsaPk,
      oldSignatureEd25519:
          SodiumFFI().signEd25519(linkContent, ed25519SecretKey),
      // §4.5.4 "The chain is signed hybrid": the whole keypair is present
      // here, so BOTH old keys sign.
      oldSignatureMlDsa: OqsFFI().mlDsaSign(linkContent, mlDsaSecretKey),
    );
  }

  void _replaceKeysAfterLink(
    FileEncryption fileEnc, {
    required Uint8List newEd25519Pk,
    required Uint8List newEd25519Sk,
    required Uint8List newMlDsaPk,
    required Uint8List newMlDsaSk,
    required Uint8List newX25519Pk,
    required Uint8List newX25519Sk,
    required Uint8List newMlKemPk,
    required Uint8List newMlKemSk,
  }) {
    // Keep old KEM secret keys for transit messages ([previousKeyRetention])
    previousX25519Sk = x25519SecretKey;
    previousMlKemSk = mlKemSecretKey;

    // Replace all keys
    ed25519PublicKey = newEd25519Pk;
    ed25519SecretKey = newEd25519Sk;
    mlDsaPublicKey = newMlDsaPk;
    mlDsaSecretKey = newMlDsaSk;
    x25519PublicKey = newX25519Pk;
    x25519SecretKey = newX25519Sk;
    mlKemPublicKey = newMlKemPk;
    mlKemSecretKey = newMlKemSk;

    keyRotatedAt = DateTime.now();

    // SR-2: the User-ID is NOT recomputed — it stays pinned to the founding
    // key (§3.1 stable anchor); the chain above proves founding→current.
    // (The pre-SR-2 implementation recomputed it from the new key here —
    // that contradicted §3.1, left the D1 chain path unused, and made
    // rotation a free identity reset.) DeviceID is likewise unchanged: it
    // derives from the daemon-global Device-Sig keypair (§3.1, §3.5).

    _saveKeys(fileEnc);
    _log.info('Full identity rotation complete (stable anchor): User-ID '
        '${userIdHex.substring(0, 16)}... unchanged, '
        'chain length ${rotationChain.length}');
  }

  /// Takes over the keys and the rotation chain a recovery bundle brought
  /// (§13.3.2, §4.5.4, D-33; B-1 E7-a) — on a device that came from the
  /// 24 words and holds the FOUNDING keys, after an Emergency Key Rotation
  /// elsewhere. No link is signed here: the chain comes whole, signed by the
  /// device that rotated.
  ///
  /// The caller has checked the chain against this identity's UserID and the
  /// new signing keys (`RotationChain.holds`). Here only what that check
  /// cannot see: the chain starts at THIS device's current keys (the
  /// founding ones), it ends at [ed25519Pk]/[mlDsaPk], and the secret keys
  /// belong to them. Throws [ArgumentError] otherwise; nothing changed then.
  /// The current KEM generation becomes the previous one (7 d window).
  void adoptRecoveredKeys({
    required List<StoredRotationLink> chain,
    required Uint8List ed25519Pk,
    required Uint8List ed25519Sk,
    required Uint8List mlDsaPk,
    required Uint8List mlDsaSk,
    required Uint8List x25519Pk,
    required Uint8List x25519Sk,
    required Uint8List mlKemPk,
    required Uint8List mlKemSk,
  }) {
    bool same(Uint8List a, Uint8List b) =>
        a.length == b.length &&
        Iterable<int>.generate(a.length).every((i) => a[i] == b[i]);
    if (chain.isEmpty ||
        !same(chain.first.oldEd25519Pk, ed25519PublicKey) ||
        !same(chain.first.oldMlDsaPk, mlDsaPublicKey) ||
        !same(chain.last.newEd25519Pk, ed25519Pk) ||
        !same(chain.last.newMlDsaPk, mlDsaPk) ||
        ed25519Sk.length != 64 ||
        !same(Uint8List.sublistView(ed25519Sk, 32), ed25519Pk)) {
      throw ArgumentError('recovered keys do not continue this identity');
    }
    final fileEnc = FileEncryption(baseDir: _baseDir, key: _fileEncKeyEffective);
    rotationChain
      ..clear()
      ..addAll(chain);
    previousX25519Sk = x25519SecretKey;
    previousMlKemSk = mlKemSecretKey;
    ed25519PublicKey = ed25519Pk;
    ed25519SecretKey = ed25519Sk;
    mlDsaPublicKey = mlDsaPk;
    mlDsaSecretKey = mlDsaSk;
    x25519PublicKey = x25519Pk;
    x25519SecretKey = x25519Sk;
    mlKemPublicKey = mlKemPk;
    mlKemSecretKey = mlKemSk;
    keyRotatedAt = DateTime.now();
    _saveKeys(fileEnc);
    _log.info('Recovered keys adopted (§13.3, D-33): User-ID '
        '${userIdHex.substring(0, 16)}... unchanged, chain length '
        '${rotationChain.length}');
  }

  /// Takes over the keys and the chain of a key package from another own
  /// device (§14.4 "Device side", §14.7 Type 16, S414). The chain must be
  /// THIS device's chain with at least one link more, the first new link
  /// leaving THIS device's current signing keys, the last ending at
  /// [ed25519Pk]/[mlDsaPk]; the caller has checked the signatures
  /// (`RotationChain.holds`). Throws [ArgumentError] otherwise; nothing
  /// changed then. The current KEM generation becomes the previous one
  /// (7 d window, §14.4 "End of the transition").
  void adoptSiblingRotation({
    required List<StoredRotationLink> chain,
    required Uint8List ed25519Pk,
    required Uint8List ed25519Sk,
    required Uint8List mlDsaPk,
    required Uint8List mlDsaSk,
    required Uint8List x25519Pk,
    required Uint8List x25519Sk,
    required Uint8List mlKemPk,
    required Uint8List mlKemSk,
  }) {
    bool same(Uint8List a, Uint8List b) =>
        a.length == b.length &&
        Iterable<int>.generate(a.length).every((i) => a[i] == b[i]);
    final n = rotationChain.length;
    var prefix = chain.length > n;
    for (var i = 0; prefix && i < n; i++) {
      prefix = same(chain[i].newEd25519Pk, rotationChain[i].newEd25519Pk) &&
          same(chain[i].newMlDsaPk, rotationChain[i].newMlDsaPk);
    }
    if (!prefix ||
        !same(chain[n].oldEd25519Pk, ed25519PublicKey) ||
        !same(chain[n].oldMlDsaPk, mlDsaPublicKey) ||
        !same(chain.last.newEd25519Pk, ed25519Pk) ||
        !same(chain.last.newMlDsaPk, mlDsaPk) ||
        ed25519Sk.length != 64 ||
        !same(Uint8List.sublistView(ed25519Sk, 32), ed25519Pk)) {
      throw ArgumentError('the package does not continue this device\'s keys');
    }
    final fileEnc = FileEncryption(baseDir: _baseDir, key: _fileEncKeyEffective);
    rotationChain.addAll(chain.sublist(n));
    _replaceKeysAfterLink(fileEnc,
        newEd25519Pk: ed25519Pk,
        newEd25519Sk: ed25519Sk,
        newMlDsaPk: mlDsaPk,
        newMlDsaSk: mlDsaSk,
        newX25519Pk: x25519Pk,
        newX25519Sk: x25519Sk,
        newMlKemPk: mlKemPk,
        newMlKemSk: mlKemSk);
  }

  /// How long the PREVIOUS KEM generation stays around after a rotation.
  ///
  /// §4.5.4: "the retention deadline for the previous KEM keys is the
  /// rotation interval itself — 7 days". The delivery layer applies the
  /// same deadline from `state` (`mycelium/lib/post_box.dart`
  /// `_previousInDeadline`), and only the delivery layer opens with it; so
  /// past 7 days a kept predecessor opens nothing and only lengthens the
  /// exposure of a seized device. (Until S414 this stood at 32 days, for
  /// the 31-day class of the superseded layer that the norm dropped on
  /// 02.10.2026.) When the discarding fires before a due rotation that then
  /// aborts, the predecessor is gone and the current generation stays —
  /// the price §4.5.4 names and accepts.
  static const Duration previousKeyRetention = kKemRotationInterval;

  /// Discard previous keys once [previousKeyRetention] has passed.
  void discardPreviousKeysIfExpired() {
    if (keyRotatedAt == null || previousX25519Sk == null) return;
    if (DateTime.now().difference(keyRotatedAt!) >= previousKeyRetention) {
      previousX25519Sk = null;
      previousMlKemSk = null;
      final fileEnc = FileEncryption(baseDir: _baseDir, key: _fileEncKeyEffective);
      _saveKeys(fileEnc);
      _log.info('Previous KEM keys discarded (retention expired)');
    }
  }

  // ── `ownPeerInfo()` REMOVED ON 2026-08-31 (CUT) ───────────────────
  //
  // The method built a `PeerInfo` from this identity — the V3 wire model
  // of a node (address list with `PeerAddressType`, public/local IP pair,
  // device PoW nonce) — for the self-broadcast via PEER_LIST_PUSH. It had
  // FOUR callers, all in `lib/core/node/cleona_node.dart` (:3220, :7370,
  // :7480, :7542), and not a single one outside of that. With
  // `lib/core/node/` and `lib/core/network/peer_info.dart` the last
  // consumer falls away.
  //
  // V4.1 has no counterpart at this place and needs none: the own
  // reachability is no longer scattered as a node record into a routing
  // table, but published pairwise via the rendezvous (§4.1/§23) —
  // `lib/core/rendezvous/` read the addresses there via
  // `RendezvousAddress`, not via `PeerInfo` (that directory is deleted,
  // S438; 4.2 carries it in `mycelium/lib/outside_*.dart`, §11.9).
  // Hence (T) and not (G): without replacement, no gap.
}
