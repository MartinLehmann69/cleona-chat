import 'package:cleona/core/crypto/file_encryption.dart';
import 'package:cleona/core/storage/device_store.dart'
    show kDeviceStoreFileName;

/// THE TAKEOVER OF A LEGACY PROFILE IS GONE (S368). What remains here is
/// the device-wide envelope change — and the inventory lists against which
/// the guards measure which file lies under which key.
///
/// ── WHAT WAS REMOVED, AND WHY ──────────────────────────────────
///
/// Here stood `migrateIfNeeded` / `_performMigration` (takeover of a
/// profile from the time before the keyring) and `repairIfNeeded`
/// (after-repair of a takeover from versions before v3.1.109). Both were
/// removed on 05.09.2026, for two reasons, each of which suffices on
/// its own:
///
/// **1. The invariant.** "V4.1 is not backward compatible", "There are
/// no legacy profiles", "Profiles are wiped" (owner, literally on three
/// days). Code that READS an old format is thus dead; code that DELETES
/// it lives. Both functions read.
///
/// **2. They could no longer hit their target at all — measured.** Since
/// the first-start deletion path (S363, option A), `FirstStartWipe
/// .runFirstStartWipe` is the FIRST line of `IdentityContext.initCrypto`
/// and `migrateIfNeeded` stood after it. A profile without the V4.1 marker
/// is already completely deleted at this point; a profile WITH the marker
/// stems from a V4.1 state and was never a legacy profile. The set to
/// which `migrateIfNeeded` could ever apply was empty after S363.
///
/// **3. It asked the question of a proxy.** `migrateIfNeeded`
/// decided "new or old profile?" by the mere EXISTENCE of
/// `db.key` — a file that the application back then created ITSELF:
/// `IdentityManager._storeMasterSeed` built a `FileEncryption` without a
/// key, and its keyless branch created it anew.
///
/// **RE-MEASURED ON 08.09.2026 (S376): this branch no longer
/// exists.** `FileEncryption` without a key THROWS since S368
/// (`_loadLegacyKeyOrThrow`: "refusing to mint a random db.key"), and
/// `IdentityManager._storeMasterSeed` throws as well, instead of falling
/// back to `master_seed.json.enc` under the raw `db.key`. The sentence
/// stood here in the present tense until today and named a line location
/// (`file_encryption.dart:66-68`) where `hasLegacyKey` stands today —
/// the gate `check-code-line-refs.sh` checks THAT a reference resolves,
/// not TO WHAT. It is thus past, and that now stands there. On the UI's
/// order (seed -> identity -> daemon) the takeover therefore started on a
/// profile that was not a second old, and at the end renamed `db.key` to
/// `.db.key.migrated` — a raw 32-byte key that would not have come into
/// existence at all without this misdiagnosis and afterwards lay
/// permanently in the profile. (`LegacyKeyPurge` cleaned it up
/// retroactively until S438.)
///
/// ── S438 (inventory W3 C7): THE `db.key` PATHS ARE GONE TOO ─────────
///
/// `migrateDeviceScopedFiles` (re-sealing device-wide files from a found
/// `db.key`), `deliberatelyUnderDbKey` and `LegacyKeyPurge` fell: no
/// profile a 4.2 build can load carries a `db.key` (last writer S368,
/// store schema 2 refused since S393, unmarked profiles wiped at first
/// start). v4_2 §4.5.2: no code path creates or reads a `db.key`. What is
/// left in this file is the register of the files under a DERIVED key
/// that `smoke_key_rotation_list.dart` measures, and its applying
/// counterpart [reencryptIdentityFiles].
class KeyMigration {
  // ── THE RE-KEYING SET (re-measured in S366) ─────────────────────
  //
  // WHAT THESE LISTS ARE: the complete set of files that lie sealed in the
  // profile under a DERIVED key. Whatever is missing here stays under the
  // OLD key on a key change and can no longer be decrypted afterwards.
  //
  // ── THE BASIC QUESTION: IS THIS LIST STILL NEEDED AT ALL? ────────
  //
  // For the largest part of the holdings: NO, no longer. Until S366 every
  // collection lay in its own `*.json.enc` file, and every single one had
  // to stand here. Since S366 about thirty collections lie in the
  // STORAGE — `messages.db`, ONE file under ONE key
  // (`HdWallet.deriveFileEncKey`, `message_store.dart`). A key change is
  // ONE operation there and needs no entry per collection; the next moved
  // collection therefore no longer falls out here either. Exactly for
  // that reason the list shrank on re-measuring from eighteen names to
  // ten: THIRTEEN of them no longer had a writer in `lib/`
  // (`conversations.json`, `contacts.json`,
  // `groups.json`, `channels.json`, `outbox.json`,
  // `mailbox_transition.json`, `membership_resend.json`,
  // `moderation.json`, `channel_index.json`, `media_settings.json`,
  // `link_preview_settings.json`, `multi_interface_mode.json`,
  // `nat_wizard_settings.json`), nor did the six that were listed
  // individually further below (`polls.json`, the four `calendar_*` and
  // `key_rotation_retry.json`). They were not "forgotten" — they moved
  // into the storage.
  //
  // What REMAINS lying next to it stands here, and it is measured instead
  // of enumerated: `smoke_key_rotation_list.dart` holds these lists
  // against the actual callers of `FileEncryption.writeJsonFile`/
  // `writeBinaryFile` in `lib/` — in BOTH directions. A new writer without
  // an entry is red, an entry without a writer as well. Since S403 the same
  // holds for the writers in `mycelium/lib` and the two `mycelium…` lists
  // further below (part F of the guard).
  //
  // THE FOUR SWEEPER NAMES ARE OUT (S401, 02.10.2026).
  // `voice_transcriptions.json`, `profile_picture.b64`,
  // `profile_description.txt` and `reputation.json` stood here because
  // `PlaintextSweep` SEALED a plaintext file found under one of these
  // names. The result was a sealed file no code opened — the running
  // service reads the same content from the store (areas
  // `voice_transcriptions` and `profile`), and transcripts are message
  // content, which lives in the store and nowhere else (v4_2 §21.4.2).
  // Since S401 the sweeper REMOVES every form of these four names
  // (`cleona_service.dart:_sweepPlaintextUserContent`), so they have no
  // writer any more and an entry here would be a dead one.
  //
  // What that meant for `LegacyKeyPurge` (until S438 the running reader of
  // [perIdentityFiles]): a file of one of these names that still lies
  // sealed under a found key file no longer holds that key file. Nothing
  // is lost by it — the sealed file has no reader, and the sweeper deletes
  // it at the same start.

  /// Per IDENTITY, sealed with `HdWallet.deriveFileEncKey(seed, hdIndex)`.
  ///
  /// Measured completely against the writers in `lib/` (02.10.2026):
  ///
  ///   keys.json                 identity_context.dart, identity_manager.dart
  ///
  /// ── THREE NAMES ARE OUT OF HERE (S368) ───────────────────────────────
  ///
  /// `identity_resolution.json`, `processed_msg_ids.json` and
  /// `linked_device_keys.json` stood in the list until now and had
  /// NEITHER writer NOR reader in `lib/` and `bin/`. Re-measured on
  /// 05.09.2026 with seven independent search patterns (full file name,
  /// stem without extension, camelCase variants, concatenation pattern,
  /// `lib/core/ipc/` for name strings, `proto/` including generated code,
  /// and `git grep` as a second indexer): not a single hit is a
  /// `File(...)`, `writeJsonFile`, `readJsonFile` or `AtomicJsonWriter`
  /// on one of these names — only comments, docs and this list entry
  /// itself.
  ///
  /// They moved into `messages.db` with `31328094` ("identity collections
  /// into the storage", S366). Their carriers today are AREAS of the table
  /// `state`: `linked_device_keys` (the store fell with the delegation
  /// model in S398 P1, D-39 — the area has no writer any more),
  /// `CleonaService.areaProcessedIds = 'processed_msg_ids'`
  /// (`cleona_service.dart:7564`); the counters behind
  /// `identity_resolution.json` have been dropped entirely with the 2D DHT
  /// resolution (`identity_context.dart:202-226`).
  ///
  /// ── AND IS THIS CONTENT TAKEN ALONG ON A KEY CHANGE? ──────
  ///
  /// The question is the right one — a name that falls out of the work
  /// list without the new carrier being covered would be silent data loss
  /// at the next emergency rotation. Re-measured, and the answer is:
  /// **today there is no key change at this place at all**, neither for
  /// the files nor for the storage.
  ///
  ///  * [reencryptIdentityFiles] is the ONLY executor of this list
  ///    and has ZERO callers in `lib/` and `bin/` (only the guard
  ///    `smoke_key_rotation_list.dart` runs it).
  ///  * The emergency rotation (§7.5/§14.4,
  ///    `cleona_service.dart:_performEmergencyKeyRotation`) does form a
  ///    `newMasterSeed`, but uses it only as a derivation function for the
  ///    new signature/KEM keys and throws it away. What is applied is
  ///    `identity.rotateIdentityFull(...)`, and the method assigns NEITHER
  ///    `masterSeed` NOR `hdIndex` (re-measured over all assignments in
  ///    `identity_context.dart`).
  ///  * `deriveFileEncKey(masterSeed, hdIndex)` depends on exactly these
  ///    two values. They do not change, so the key of `messages.db` does
  ///    not change, so there is nothing to re-key.
  ///
  /// **Nothing is lost by the deletion**: the three files do not exist,
  /// and the list they fall out of is run by nobody. **What REMAINS open
  /// and is named here instead of kept silent:** should a real change of
  /// the storage key ever grow in, `messages.db` is covered by NO list
  /// (`smoke_key_rotation_list.dart` part D records that explicitly)
  /// — then a re-keyer for the STORAGE is needed, and this file list would
  /// not have helped with that anyway.
  /// ── TWO MORE NAMES ARE OUT (S372, 06.09.2026) ────────────────
  ///
  /// `v41_prekeys.json` and `v41_daily_secrets.json` moved into
  /// `messages.db` with this session's storage switch (areas
  /// `v41_prekeys` and `v41_daily_secrets`, `v41_attach.dart`). After that
  /// they no longer had a writer in `lib/` — the guard
  /// `smoke_key_rotation_list.dart` reported exactly that
  /// ("OHNE SCHREIBER: je Identitaet: v41_prekeys.json"), and it thereby
  /// did what it was built for: a list that carries a name without a
  /// carrier is a list that can no longer be believed.
  ///
  /// The question from the section above applies here unchanged and with
  /// the same answer: nothing can be lost, because there is no key change
  /// at this place — [reencryptIdentityFiles] still has zero callers, and
  /// the emergency rotation leaves `masterSeed` and `hdIndex`, on which
  /// `deriveFileEncKey` depends, untouched. The open point stays the same
  /// and only grows by two areas: should a real change of the STORAGE key
  /// ever come, `messages.db` is covered by no list.
  ///
  /// The legacy holdings are taken care of: `v41_attach.dart` takes over a
  /// found file into the storage on first access and deletes it only after
  /// the content demonstrably lies there.
  ///
  /// ── THIS LIST HAD A RUNNING READER (S401 to S438) ────────────────────
  ///
  /// (`LegacyKeyPurge` fell in S438, inventory W3 C7; what follows is the
  /// record.) The sections above do not name it: `LegacyKeyPurge.purge` (called on
  /// every start from `IdentityContext.initCrypto`) asks for EVERY name of
  /// this list, in every identity directory, whether a found legacy key
  /// (`db.key`, `.db.key.migrated`) still opens the file — and removes the
  /// key only if it opens none. A file that is sealed under the legacy key
  /// and is NOT listed here loses its key at the next start. The cleaner
  /// reads the listed files and never writes or deletes them (measured in
  /// `smoke_key_rotation_list.dart`, part E).
  ///
  /// ── TWO NAMES CAME AND WENT THE SAME DAY (S401, 02.10.2026) ──────────
  ///
  /// `recovery_bundle.json` (`078af47c`, S398 B-1, D-35 — the state of the
  /// rescue bundle box) and `enrolment.json` (`3672405c`, S398 B-4b, D-39 —
  /// the enrolment window and its pending requests) were written by the
  /// service into `<profileDir>/` since 29.09.2026 without an entry here.
  /// They were entered on the morning of 02.10. and are out again: both
  /// states are metadata of one identity and moved into its store (areas
  /// `recovery_bundle` and `enrolment`,
  /// `cleona_service_recovery_bundle.dart` / `cleona_service_enrolment.dart`;
  /// owner 02.10.2026, v4_2 §21.4.2). A name without a writer is a dead
  /// entry, and the staleness test of the guard reports it.
  ///
  /// What the removal means for the cleaner, the running reader of this
  /// list: it no longer asks for the two names, so a file of one of them
  /// that lies sealed under a FOUND key file no longer holds that key file.
  /// Nothing is lost by it. The removed writers only ever sealed with
  /// `_fileEnc` of a service that has a master seed — the derived key of
  /// the identity, never a found key file (the bundle box and the enrolment
  /// are attached only for an identity with seed and HD index). A file of
  /// these names under a found key file is therefore not one this line
  /// wrote; the reader of the state cannot open it and removes it
  /// (`_stateFileIntoStore`).
  ///
  /// And the question of the sections above, for the two new areas: the
  /// answer is the same. They lie in `messages.db` under
  /// `deriveFileEncKey(masterSeed, hdIndex)`; no rotation changes these two
  /// values, so there is nothing to re-key — and should a real change of
  /// the storage key ever come, the store needs a re-keyer of its own,
  /// which no file list would have replaced.
  ///
  /// ── `keys.json` STOOD HERE AND IS GONE (S407, E10) ─────────────────
  /// Since E10 (owner decision 08.10.2026, V16 = B) every identity has a
  /// master seed, and the keys.json path of `initKeys`/`_saveKeys` is
  /// removed: nothing writes the file any more (the guard
  /// `smoke_key_rotation_list.dart` reported it as an entry without
  /// writer). The list stays, empty, so that a future per-identity file
  /// sealed under a found key has its place.
  static const List<String> perIdentityFiles = [];

  // (`deliberatelyUnderDbKey` — `seed_phrase.json` under a FOUND `db.key`,
  // owner decision D3 — fell in S438, inventory W3 C7: no loadable 4.2
  // profile carries a `db.key`, so `_storeSeedPhrase` has no writer for
  // the file any more; the words stay in the keyring or nowhere.)

  /// Device-wide under `HdWallet.deriveSharedFileEncKey(seed)` — and, until
  /// S438, EXPLICITLY NOT in `deviceScopedJsonFiles`, i.e. not part of the
  /// takeover `migrateDeviceScopedFiles` ran on every start (both fell in
  /// S438, inventory W3 C7).
  ///
  /// **Why a list of its own and not the one next to it.** The list began
  /// in S368 with `identities.json` and `last_profile.json` (both moved on
  /// in S403, see the end of this comment). The two files had lain in
  /// PLAINTEXT until then, not under `db.key`. So there could be no
  /// profile that carried them under the legacy key — and entered in
  /// `deviceScopedJsonFiles`, `migrateDeviceScopedFiles` would have tried
  /// on a profile with a found `db.key` to open with the WRONG key a
  /// ciphertext that already lay under the right one. Building a takeover
  /// for holdings that do not exist would be exactly the compatibility
  /// path that V4.1 does not have. The same holds for every member since.
  ///
  /// The list is purely EXPLANATORY: it says to
  /// which key class the files belong, so that the guard
  /// `smoke_key_rotation_list.dart` finds no writer without
  /// classification. It is run by nobody.
  ///
  /// From S401 the list also carried the two network switches of the
  /// device (`port_mapping`, v4_2 §7.3; `cover_reduce`, §12.7) and the
  /// setting of the local CalDAV server (`caldav_server.json`, §18.2), for
  /// the same reason: files created after S368 by a writer that only ever
  /// took the key of the host.
  ///
  /// ── THE LIST IS EMPTY SINCE S403 ─────────────────────────────────────
  ///
  /// Every one of its members moved into the device database
  /// ([deviceDatabase]): the list of identities and the identity shown
  /// last (areas `DeviceStore.areaIdentities` and `DeviceStore.areaDevice`;
  /// `identity_manager.dart`) and the three settings (area
  /// `DeviceStore.areaSettings`; `port_mapping_setting.dart`,
  /// `cover_reduce_setting.dart`, `caldav_server_setting.dart`). None has a
  /// writer any more — the staleness test of the guard would report an
  /// entry that stayed as dead. The files an earlier build left are
  /// removed at start (`removeSupersededDeviceFiles`), not taken over.
  ///
  /// The list itself stays: it is the class a device-wide file under the
  /// derived key WITHOUT holdings under a legacy key belongs to, and the
  /// guard's comparison names it. A new file of that class is entered here
  /// — or, better, becomes a row of the device database.
  static const List<String> deviceWideWithoutTakeover = [];

  // ── THE TWO DATABASES (S403) ───────────────────────────────────────────
  //
  // The statement at the top of these lists — "the complete set of files
  // that lie sealed in the profile under a DERIVED key" — has two members
  // that are no files of `FileEncryption` and stand in none of the lists
  // above: the database of an identity and, since S403, the database of the
  // device (v4_2 §4.5.3 forms 1 and 2, §21.4.1). They are NAMED here so
  // that the register is complete; they must never be ENTERED into a list
  // a re-keyer runs: `_reEncryptJsonFile` would read the database as JSON
  // and write it back — that destroys it (guard, part D).
  //
  // Neither has a re-keyer, and neither needs one today: both keys depend
  // on the master seed (and, for the identity, the HD index) alone, and no
  // rotation changes those ([perIdentityFiles], section "AND IS THIS
  // CONTENT TAKEN ALONG ON A KEY CHANGE?"). Should the seed ever change,
  // both databases need a re-keyer of their own.

  /// Per IDENTITY, `<profileDir>/messages.db`, under
  /// `HdWallet.deriveFileEncKey(seed, hdIndex)` (`message_store.dart`).
  static const String identityDatabase = 'messages.db';

  /// Per DEVICE, `<baseDir>/device.db`, under
  /// `HdWallet.deriveSharedFileEncKey(seed)` (`device_store.dart`): the
  /// list of identities, the device keys, device-wide settings, the secret
  /// of the daemon–GUI connection.
  static const String deviceDatabase = kDeviceStoreFileName;

  // ── THE FILES OF THE DELIVERY LAYER (S403, owner decision 6 = A) ──────
  //
  // Until S403 the statement at the top of these lists — "the complete set
  // of files that lie sealed in the profile under a DERIVED key" — was not
  // true: what the package `mycelium/` seals stood in no list, and the
  // guard `smoke_key_rotation_list.dart` searched `lib/` only. The owner
  // decided on 02.10.2026 (point 6 = A,
  // `mycelium/berichte/S401-ENTSCHEIDE-02-10.md`): the register carries the
  // files of the delivery layer as a group of their own, per identity and
  // per device, and the guard searches `mycelium/lib` as well.
  //
  // Names are RELATIVE TO THE `mycelium/` DIRECTORY of their class and
  // carry no `.enc` (`FileEncryption` appends it), like every name in this
  // file. An entry that ends in `*` names a FAMILY: the rest of the name
  // arises at runtime (one file per medium), the part before the `*` is
  // fixed in the source.
  //
  // BOTH LISTS ARE PURELY EXPLANATORY, like [deviceWideWithoutTakeover]:
  // nothing in `lib/` runs them. (`LegacyKeyPurge` and
  // `migrateDeviceScopedFiles`, both gone since S438, did not either) — that is
  // the variant the owner chose ("the new group only describes"). The
  // consequence, named: a file of the delivery layer that lay under a
  // FOUND key file (`db.key`) would not hold that key file. No 4.2 profile
  // has one (it is never minted, `file_encryption.dart`; no old profiles,
  // v4_2 Appendix D, D-21), and there are no holdings a takeover could
  // fetch — the delivery layer was built after S368.
  //
  // The files are BINARY (`writeBinaryFile`); should a re-keyer for them
  // ever grow in, it cannot be `_reEncryptJsonFile`.

  /// Per IDENTITY, in `<profileDir>/mycelium/` (`mailboxDirectoryIn`,
  /// `mycelium_seam.dart`), sealed with the file key of the identity —
  /// `HdWallet.deriveFileEncKey(seed, hdIndex)`, handed over by
  /// `mailboxDetailsFor`. What v4_2 §4.5.2 names for
  /// `identities/N/mycelium/` ("contacts' delivery state, group pairs,
  /// first contact, parked cells") and §9.4 for a medium in reception.
  ///
  /// Measured against the writers on 02.10.2026:
  ///
  ///   memory          mycelium/lib/memory.dart (`Memory.save`); also
  ///                   written by `lib/` when a further own device is
  ///                   enrolled (`cleona_service_enrolment.dart`, §14.6.2)
  ///   first-contact   mycelium/lib/memory_first_contact.dart; enrolment
  ///   group-pairs     mycelium/lib/memory_group_pair.dart; enrolment
  ///   parked          mycelium/lib/parked.dart
  ///   bulk/o_*        mycelium/lib/bulk_disk.dart (`openedAppend`): the
  ///                   opened stripes of a medium in reception, one file
  ///                   per chunk (`o_<identifier>_<n>`)
  ///
  /// NOT here, because they are no files any more (S401): the history
  /// (`verlauf_<identifier>`) and the open collections (`bulk/collect`) —
  /// both lie in the store of the identity.
  static const List<String> myceliumPerIdentityFiles = [
    'memory',
    'first-contact',
    'group-pairs',
    'parked',
    'bulk/o_*',
  ];

  /// Per DEVICE, in `<baseDir>/mycelium/` (`hostDirectoryIn`,
  /// `mycelium_seam.dart`), sealed with the key of the host —
  /// `hostKey(baseDir, seed)` = `HdWallet.deriveSharedFileEncKey(seed)`.
  /// What v4_2 §4.5.2 names for the node, and the holder's side of lane 3
  /// (§21.3.3).
  ///
  /// Measured against the writers on 02.10.2026:
  ///
  ///   host              mycelium/lib/device_records.dart
  ///   post_box          (`FileDeviceRecords`, the names `kRecord*`)
  ///   outside
  ///   bulk/bulk_index   mycelium/lib/bulk_disk.dart (`indexSave`)
  ///   bulk/h_*          mycelium/lib/bulk_disk.dart (`_segmentSave`): the
  ///                     sealed pieces held for third parties, one or more
  ///                     files per transfer (`h_<hash>`, `h_<hash>_<i>`)
  ///
  /// `host`, `post_box`, `outside` (S403 step 3): the host's memory, the
  /// post box and the key of the own address record. The APP never lets
  /// them become files — it hands the host the device database
  /// (`hostRecordsIn`, rows of `DeviceStore.areaNode`, under the same key),
  /// and `kSupersededDeviceFiles` removes files of an earlier build. The
  /// package still CAN seal them as files: where no records are handed in
  /// (`FileDeviceRecords` — the probes and `myceliumd`). That is what this
  /// explanatory list names.
  static const List<String> myceliumDeviceWideFiles = [
    'host',
    'post_box',
    'outside',
    'bulk/bulk_index',
    'bulk/h_*',
  ];

  // ── THE DEVICE-WIDE RE-SEALING UNDER A FOUND `db.key` FELL (S438) ─────
  //
  // Here stood, from S362 to S438, `migrateDeviceScopedFiles` with its
  // lists `deviceScopedJsonFiles`/`deviceScopedBinaryFiles`: it moved
  // device-wide files (last `node_keys`, before that the V4.1 entry stock)
  // from a found `db.key` to `deriveSharedFileEncKey(seed)`. No profile a
  // 4.2 build can load carries a `db.key` — the last writer fell in S368
  // (05.09.2026), store schema 2 is refused since S393, and a profile
  // without the marker of this line is wiped at first start; `node_keys`
  // itself fell with the V4.1 link layer (S438, W3 C1). v4_2 §4.5.2: no
  // code path creates or reads a `db.key`. Inventory W3 C7.

  /// Re-keys ALL files from [perIdentityFiles] in [profileDir] from
  /// [oldEnc] to [newEnc]. Whatever is not present is skipped.
  ///
  /// PUBLIC, because the guard must be able to run it: a test that only
  /// READS the list does not prove that it is also applied.
  /// `smoke_key_rotation_list.dart` creates one file per name under one
  /// key, calls this function and reads all back under the other.
  ///
  /// **EXPLICITLY NAMED (S368): since the removal it has NO caller in
  /// `lib/` any more.** Its only one was `_performMigration`. It stays
  /// nevertheless, because it is the APPLYING counterpart to
  /// [perIdentityFiles] and the guard would otherwise only read a list
  /// that nobody runs. A key change during operation does not exist
  /// today: `deriveFileEncKey(masterSeed, hdIndex)` depends on two values
  /// that an identity rotation (§7.5, `_performKeyRotation`) touches
  /// NEITHER of — re-measured over all callers of `deriveFileEncKey` in
  /// `lib/`. Should such a change ever grow in, this is its place; until
  /// then the state is named here instead of kept silent.
  static void reencryptIdentityFiles(
      String profileDir, FileEncryption oldEnc, FileEncryption newEnc) {
    for (final name in perIdentityFiles) {
      _reEncryptJsonFile(oldEnc, newEnc, '$profileDir/$name');
    }
  }

  static void _reEncryptJsonFile(
    FileEncryption oldEnc, FileEncryption newEnc, String path,
  ) {
    final json = oldEnc.readJsonFile(path);
    if (json == null) return;
    newEnc.writeJsonFile(path, json);
  }
}
