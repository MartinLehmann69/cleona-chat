/// The seam between the app and the delivery layer V4.2 (`package:mycelium`).
///
/// It replaces `attachV41` from `lib/core/tagline/v41_attach.dart`. The
/// difference is not the size, but that almost nothing stands here: the
/// old seam had to plug together prekeys, sealer, opener, host and LAN
/// entry by hand (3275 lines). mycelium does all of that itself —
/// `Envelope` seals per message, `PostBox` holds the keys, `Node` finds
/// neighbours. What remains to be done is a translation.
///
/// ── AND THE TRANSLATION IS LOSSLESS ─────────────────────────────
///
/// Measured on 14.09.2026, and it is the finding on which the whole
/// replacement hangs: both sides match one to one.
///
/// | App | mycelium |
/// |---|---|
/// | `IdentityContext.ed25519PublicKey`/`…SecretKey` | `Address.ed25519Pk` / `ed25519Sk` |
/// | `…mlKemPublicKey`/`…SecretKey` | `Address.mlKemPk` / `mlKemSk` |
/// | `…mlDsaPublicKey`/`…SecretKey` | `Address.mlDsaPk` / `mlDsaSk` |
/// | `ContactInfo.ed25519Pk`/`mlDsaPk`/`mlKemPk` | `Address` of the counterpart |
///
/// **No key migration, no renewed first contact.** Since S385 (E1)
/// mycelium keeps X25519 separately and the generation as `state` — like
/// the app (`x25519PublicKey`, `keyRotatedAt`/`keysCreatedAt`,
/// `ContactInfo.x25519Pk`/`kemSeenAt`). The complete connection of the
/// rotation is part of the later seam; here stands only the translation.
///
/// Since S385 (cut F) the delivery layer is a [Host] with N mailboxes:
/// ONE port for all identities of the daemon (V4.2 §4.5.1). Since S387
/// the app hangs on it: [hostStart] at the three start paths,
/// [serviceRegister]/[serviceDeregister] at runtime.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:cleona/core/config/rendezvous_relays.dart';
import 'package:cleona/core/crypto/constant_time.dart';
import 'package:cleona/core/crypto/file_encryption.dart';
import 'package:cleona/core/crypto/hd_wallet.dart';
import 'package:cleona/core/identity/identity_context.dart';
import 'package:cleona/core/identity/rotation_chain.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/service/cleona_service.dart';
import 'package:cleona/core/service/mycelium_device_records.dart';
import 'package:cleona/core/service/mycelium_history_store.dart';
import 'package:cleona/core/storage/prekey_store_db.dart' show PrekeyStoreDb;
import 'package:cleona/core/storage/store_syncer.dart' show StoreSyncer;
import 'package:mycelium/stores_durable.dart' as mycelium_durable;
import 'package:cleona/core/service/port_mapping_setting.dart';
import 'package:cleona/core/service/cover_reduce_setting.dart';
import 'package:cleona/core/service/door_setting.dart';
import 'package:cleona/core/link_io/system_proxy.dart' show systemProxyFor;
import 'package:mycelium/door_entry.dart' show DoorEntry;
import 'package:mycelium/host_door.dart' show HostDoor;
import 'package:cleona/core/link_io/webrtc_door_ffi.dart' show WebrtcDoorNative;
import 'package:mycelium/host_door_webrtc.dart' show HostWebrtcDoor;
import 'package:mycelium/webrtc_door_entry.dart' show WebrtcDoorEntry;
import 'package:cleona/core/service/bulk_cache_setting.dart';
import 'package:cleona/core/update/binary_http_server.dart';
import 'package:cleona/core/update/data_port_http.dart';
import 'package:cleona/core/service/cover_saver.dart' show CoverSaver;
import 'package:cleona/core/util/network_metered.dart' show coverMeteredRead;
import 'package:cleona/core/util/uplink_state.dart' show NetworkKind;
import 'package:mycelium/bulk_piece.dart' show BulkClass;
import 'package:mycelium/device_records.dart' show DeviceRecords;
import 'package:mycelium/update.dart' show updateAttach;
import 'package:mycelium/readiness.dart' show ReadinessState;
import 'package:mycelium/node_helpers.dart' show cardChannel;
import 'package:mycelium/start_step.dart' show startStep;
import 'package:mycelium/node_cover.dart' show NodeCover;
import 'package:mycelium/node_collect_answered.dart' show NodeCollectAnswered;
import 'package:mycelium/neighbour_evidence.dart' show NeighbourEvidence;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_ended.dart' show MailboxEnded;
import 'package:mycelium/mailbox_rotation.dart' show keyTakeoverGive;
import 'package:mycelium/mailbox_start.dart';
import 'package:mycelium/envelope.dart';
import 'package:mycelium/history_store.dart' show historyStoreGive;
import 'package:mycelium/prekey_store.dart' show prekeyStoreGive;
import 'package:mycelium/update_cover_route.dart' show updateCoverRouteAttach;
import 'package:mycelium/host.dart';
import 'package:cleona/core/service/system_channel_seam.dart';
import 'package:mycelium/host_stream.dart' show HostStreamOn;
import 'package:mycelium/host_channel.dart' show HostChannel;
import 'package:mycelium/node_outside.dart' show NodeOutside;
import 'package:mycelium/trace.dart' show kErrorLinePrefix, kTraceLinePrefix;

/// The contact does not carry all three keys — then there is no address,
/// and a fallback would be worse than the error: it would seal against the
/// wrong recipient.
class SeamError implements Exception {
  final String reason;
  SeamError(this.reason);
  @override
  String toString() => 'NahtFehler: $reason';
}

// ── THE MAPPING UserID <-> mycelium ADDRESS, IN ONE PLACE ────────────
//
// THERE IS ONE IDENTIFIER (owner decision "Kennung = A", 15.09.2026, S388).
// V4.2 §4.1: `userId = SHA-256(kIdentityDomain ‖ Ed25519 ‖ ML-DSA-65)`;
// §15.2: the card fingerprint is "the identifier of §4.1". Thus
//   * the app UserID (`HdWallet.computeUserId`, `IdentityContext.userId`),
//   * the mycelium identifier (`Address.identifier`) and
//   * the fingerprint of the card
// are THE SAME value. Until S388 three different calculations stood here
// and a translation between them. The seam therefore no longer computes
// anything: [userIdFrom] IS the identifier, [addressHeardTo] compares it,
// and [addressKeysOf] compares the current signing keys.
//
// SINCE S398 (proposal A, D-33) the identifier is the FOUNDING value on
// both sides, also after an Emergency Key Rotation: mycelium's address
// carries it next to the current keys, and the rotation chain connects
// them. The limit that stood here ("mycelium keeps a NEW identifier after a
// change of the signing keys") is gone.

/// The app's UserID for the identity behind [a] — the mycelium identifier
/// itself, no second calculation path.
Uint8List userIdFrom(Address a) => a.identifier;

/// Does [a] belong to [k]? The IDENTIFIER is compared (§4.1: the founding
/// value, stable across every rotation) — not the keys, not the KEM
/// generation. Whether [a] carries the keys the contact record holds says
/// [addressKeysOf].
bool addressHeardTo(Address a, ContactInfo k) =>
    k.nodeId.length == 32 && constantTimeEquals(a.identifier, k.nodeId);

/// Does [a] carry the signing keys the contact record holds — Ed25519 AND
/// ML-DSA? `false` if the record does not carry them. A difference under the
/// same identifier is an Emergency Key Rotation, adopted only with its chain
/// (`CleonaServiceMycelium._adoptChainedKeys`, §4.5.4).
bool addressKeysOf(Address a, ContactInfo k) {
  final ed = k.ed25519Pk;
  final dsa = k.mlDsaPk;
  if (ed == null || ed.isEmpty || dsa == null || dsa.isEmpty) return false;
  return constantTimeEquals(a.ed25519Pk, ed) &&
      constantTimeEquals(a.mlDsaPk, dsa);
}

/// The mycelium address of a counterpart from the app's contact record.
///
/// All three keys are nullable in `ContactInfo`, because a contact can
/// come about there already before first contact (`status: pending`). If
/// one is missing, the counterpart is not addressable — that is a
/// statement about the contact, not an error of the seam.
Address addressFrom(ContactInfo k) {
  final ed = k.ed25519Pk;
  final x = k.x25519Pk;
  final kem = k.mlKemPk;
  final dsa = k.mlDsaPk;
  final state = k.kemSeenAt;
  if (ed == null || x == null || kem == null || dsa == null || state == null) {
    throw SeamError('Contact ${k.displayName} has no complete '
        'address (ed25519: ${ed != null}, x25519: ${x != null}, '
        'mlKem: ${kem != null}, mlDsa: ${dsa != null}, '
        'state: ${state != null}) — before first contact this is normal');
  }
  // The identifier is the contact's UserID (§4.1) — also for a contact that
  // rotated: the app adopted its keys only with the chain (§4.5.4). This
  // copy carries no chain; mycelium keeps the one it checked with the
  // contact (`memory_contact.dart`).
  return Address(
      identifier: k.nodeId.length == 32 ? k.nodeId : null,
      ed25519Pk: ed,
      mlDsaPk: dsa,
      x25519Pk: x,
      mlKemPk: kem,
      state: state.millisecondsSinceEpoch);
}

/// The own post box from the app's identity.
///
/// The identity stays where it is. mycelium is handed it and creates NO
/// second one — if it were otherwise, the same person would have two
/// identities after the switch-over, and the cards of the one would not be
/// answered by the other.
PostBox postBoxFrom(IdentityContext id) {
  final state = id.keyRotatedAt ?? id.keysCreatedAt;
  if (state == null) {
    throw SeamError('Identity without the time of its KEM generation');
  }
  // After an Emergency Key Rotation (§4.5.4, D-33): the founding identifier,
  // the hybrid chain and the founding secret key — all from the ONE source,
  // `IdentityContext` (§2.10 of proposal A). Without a derivable founding
  // key mycelium could not form `K_AB` (§4.3); the rotation refuses exactly
  // that case (`rotateIdentityKeys`), so it can only meet an identity that
  // rotated elsewhere (a linked device after LD-8, which has no sender).
  final Uint8List? foundingSk;
  if (id.hasRotated) {
    foundingSk = id.foundingEd25519SecretKeyDerived;
    if (foundingSk == null) {
      throw SeamError('rotated identity whose founding secret key cannot be '
          'derived here — the delivery layer cannot form K_AB (§4.3)');
    }
  } else {
    foundingSk = null;
  }
  return PostBox.outSplit(
    address: Address(
      // Before any rotation the keys found the identifier themselves.
      identifier: id.hasRotated ? id.userId : null,
      ed25519Pk: id.ed25519PublicKey,
      mlDsaPk: id.mlDsaPublicKey,
      x25519Pk: id.x25519PublicKey,
      mlKemPk: id.mlKemPublicKey,
      state: state.millisecondsSinceEpoch,
      chain: RotationChain.fromStored(id.rotationChain),
    ),
    foundingEd25519Sk: foundingSk,
    ed25519Sk: id.ed25519SecretKey,
    x25519Sk: id.x25519SecretKey,
    mlKemSk: id.mlKemSecretKey,
    mlDsaSk: id.mlDsaSecretKey,
    // The app keeps the previous generation for 7 d from `keyRotatedAt`
    // (§4.5.4); mycelium uses it within the same deadline from `state` and
    // discards it itself afterwards.
    previous: id.previousX25519Sk == null || id.previousMlKemSk == null
        ? null
        : (x25519Sk: id.previousX25519Sk!, mlKemSk: id.previousMlKemSk!),
  );
}

/// The host's directory: `<baseDir>/mycelium` — the pieces held for others
/// (`bulk/`, lane 3, v4_2 §4.5.2). It belongs to the DEVICE, not to an
/// identity (V4.2 §4.5.1). The node's own state does NOT lie here any more
/// but in the device database ([hostRecordsIn], S403).
Directory hostDirectoryIn(String baseDir) =>
    Directory('$baseDir/mycelium')..createSync(recursive: true);

/// Where the host keeps its own state — fixed port and neighbours, its post
/// box, the key of its address record: the area `node` of the device
/// database of [baseDir] (v4_2 §4.5.3 form 2, D-51; S403 G-1 = A). [key] is
/// [hostKey], the key of the device database.
DeviceRecords hostRecordsIn(String baseDir, Uint8List key) =>
    MyceliumDeviceRecords(baseDir, key);

/// The directory of an identity's mailbox: `<profileDir>/mycelium` — what
/// v4_2 §4.5.2 names for it: memory (post box, contacts' delivery state,
/// invitations), group pairs, first contact, parked cells. NOT the
/// histories: they lie in the identity's store ([mailboxDetailsFor]).
Directory mailboxDirectoryIn(String profileDir) =>
    Directory('$profileDir/mycelium')..createSync(recursive: true);

/// The host's file key. THE SAME device-wide, seed-derived key under which
/// the app protects its other files per node
/// (`HdWallet.deriveSharedFileEncKey`, S362) — mycelium derives no key of
/// its own, so that there is no second secret someone would have to back
/// up. `masterSeed == null` THROWS (`FileEncryption` without a key): until
/// S438 it fell back to a found `db.key`, and no profile a 4.2 build can
/// load carries one (inventory W3 C7, v4_2 §4.5.2).
Uint8List hostKey(String baseDir, Uint8List? masterSeed) =>
    FileEncryption(
      baseDir: baseDir,
      key: masterSeed == null ? null : HdWallet.deriveSharedFileEncKey(masterSeed),
    ).effectiveKey;

/// What mycelium needs to register the mailbox of [service].
///
/// The key is the file key of THIS identity (`CleonaService.fileEnc`) — the
/// same class as `conversations.json.enc`.
/// [CleonaServiceMycelium.takeMyceliumInbound] carries every inbound into
/// the same receive path that the UI gets today (`handleApplicationFrame`).
///
/// ── THE ACCEPTANCE (S388): ONE decision, and it is made in the app ──
///
/// V4.2 §12.5: "A contact exists only after an explicit acceptance. The
/// delivery layer exposes this as a single decision point and holds no
/// policy of its own." mycelium buffers every request (re-contact and a
/// card handed over in person excepted) and reports it ONCE via
/// `onContactRequest`; a callback that decides immediately has not existed
/// since ES-10. The seam hangs on it:
///   * [CleonaServiceMycelium.takeMyceliumContactRequest] creates the
///     `pending` contact and asks the user (`onContactRequestReceived`);
///   * `acceptContactRequest` decides with `accept: true` BEFORE the
///     CONTACT_REQUEST_RESPONSE goes out;
///   * `deleteContact` on a `pending` contact (inbox "Ablehnen") decides
///     with `accept: false`.
/// Until S387 it said here that mycelium accepts by itself (`?? true`) —
/// that only held before `029c2c55` and after the merge made every join
/// wait without end.
///
/// ── THE HISTORY LIES IN THE STORE OF THE IDENTITY (S401) ────────────────
///
/// What the mailbox keeps of its conversations — the frame of every own
/// message still open, the identifier of everything else — goes into
/// `messages.db` of THIS identity (v4_2 §4.5.3 form 1), not into a file in
/// the mailbox's directory: the store is handed to the mailbox WITH its
/// registration (`mycelium_history_store.dart`). It must be there at that
/// moment, not at the attach: the host sends every open message again as
/// soon as the mailbox exists (`Host.start`), before `myceliumAttach` runs.
/// `service.store` opens the store if it is not open and THROWS without a
/// seed (§21.4.1) — there is no registration that keeps its history
/// somewhere else.
///
/// The one-time prekeys go the same way (§4.5.3 area `prekeys`, §4.6):
/// handed with the registration (`prekey_store_db.dart`), into the same
/// store — never into a file beside it.
///
/// With them goes a change of the signing keys the last run stored and the
/// mailbox did not take over (§4.5.4, `cleona_service_key_takeover.dart`).
MailboxDetails mailboxDetailsFor(CleonaService service) => keyTakeoverGive(
    prekeyStoreGive(
    historyStoreGive(
    MailboxDetails(
      mailboxDirectoryIn(service.profileDir),
      service.fileEnc.effectiveKey,
      me: postBoxFrom(service.identity),
      onContactRequest: service.takeMyceliumContactRequest,
      onMessage: service.takeMyceliumInbound,
      // Proposal E: a join restored after a restart whose answer came later.
      onJoinCompleted: service.takeMyceliumJoinCompleted,
      // §15.5 (D-154): a doubling kept the other s_AB — Type 0 again.
      onPairKept: service.takeMyceliumPairKept,
      // §4.5.4 (E-A9): a fork mycelium's acceptance found — shown.
      onFork: (held, _) => service.takeMyceliumFork(identifierFrom(held)),
      // §9.3, D-86: what an older version left in the history as a message.
      ephemeralOld: CleonaService.isEphemeralFrame,
    ),
    DeliveryHistoryStore(() => service.store,
        log: CLogger.get('DeliveryHistory', profileDir: service.profileDir))),
    PrekeyStoreDb(() => service.store,
        log: CLogger.get('Prekeys', profileDir: service.profileDir))),
    service.keyTakeoverForMailbox());

/// The services per host — for the ONE readiness edge the host has
/// (`Host.onReadiness`, one receiver). An `Expando`, because the host
/// belongs to mycelium and carries no field for the app.
final Expando<Set<CleonaService>> _servicesPerHost = Expando('mycelium-services');

/// The services attached to [host] — every identity this device hosts
/// (B-4b: the enrolment window opens for all of them, §14.6.1). [self]
/// when the host knows none (a probe that attached by hand).
List<CleonaService> servicesOnHost(Host host, CleonaService self) {
  final s = _servicesPerHost[host];
  return s == null || s.isEmpty ? [self] : List.of(s);
}

/// Starts the ONE host of this process with one mailbox per service.
///
/// Replaces `startV41Node` + `attachV41` (per identity) at the three start
/// paths `service_daemon.dart`, `main.dart`, `ios_background_fetch.dart`.
/// The services must be STARTED (`startService`) before the host starts:
/// at start it collects and delivers immediately, and an inbound to a
/// service that has not yet loaded its conversations would be an
/// acknowledged but lost message.
///
/// [port] 0 means: mycelium chooses the fixed port itself and remembers it
/// (`HostMemory.portSet`). A named port wins and is not remembered — the
/// app names its device port (`deviceDataPort`).
///
/// READINESS (V4.2 §22.7.1): `CleonaService.readinessState` reads
/// `Host.readiness` live; the EDGE for it is carried by this callback to
/// every attached service as `onStateChanged` — the same edge that the IPC
/// broadcast and the tray hang on. Set AT start (the callback never fires
/// when being set), no clock.
///
/// NO ENTRY POINT (V4.2 §11.7, owner decision 15.09.2026): until S388 a
/// parameter `bootstrap` stood here, together with reading an environment
/// variable with entry addresses. Both are removed — there is no address,
/// no port and no variable that prescribes an entry. The node finds
/// neighbours via the sources of §11.8: remembered, call, cards, and only
/// when those yield nothing, the external entries (§11.9).
///
/// [bulkCacheBytes] is the bulk cache of lane 3 (§9.4, §21.3.3): what this
/// device holds for others. The start paths pass [bulkCacheBytesConfigured];
/// the default 0 holds nothing (probes). [bulkClass] is
/// what a `0x53` states ([bulkClassForPlatform]); [bulkServeAllowed] tells a
/// phone whether it may hold and hand out now ([bulkServeAllowedNow], D-32).
///
/// [askRouter]: the host asks the own router for a mapping and a pinhole at
/// its edges (§7.3), under the switch of §12.7 — the start paths pass `true`;
/// the default asks no router (probes), like the bulk cache's 0.
///
/// [traceReport] takes the diagnosis lines of the beta network (every line
/// that starts with [kTraceLinePrefix], `mycelium/lib/trace.dart`) instead
/// of [report] — the start paths pass the TRACE level of their logger, so
/// the lines stay in the log file but stay out of the console and out of the
/// crash-report ring (`clogger.dart`, S406). Without it (probes, the iOS
/// wake-up, which has no log file) they go to [report] like every other line.
Future<Host> hostStart({
  required List<CleonaService> services,
  required String baseDir,
  required Uint8List key,
  int port = 0,
  int bulkCacheBytes = 0,
  BulkClass bulkClass = BulkClass.desktop,
  bool Function()? bulkServeAllowed,
  bool askRouter = false,
  void Function(String)? report,
  void Function(String)? traceReport,
  void Function(String)? errorReport,
}) async {
  // S420 measurement (IB-2): which host instance of this process takes an
  // inbound link. The shell's callee line (`shell.dart` `_setUp`, §11.8.6)
  // gets the instance number of this host; two hosts on one port in one
  // process (the iOS wake-up beside the app until S420) were
  // indistinguishable in the log. A number, no name, no address.
  final instance = ++_hostInstancesStarted;
  String tagged(String line) => line.contains(_calleeLine)
      ? '$line (host instance $instance)'
      : line;
  final plainReport = report == null
      ? null
      : traceReport == null
          ? (String line) => report(tagged(line))
          : (String line) => line.startsWith(kTraceLinePrefix)
              ? traceReport(tagged(line))
              : report(line);
  // S427 (§11.1): a line the delivery layer marks as an error goes to the
  // ERROR level — e.g. a node without any IP address of any kind.
  final hostReport = plainReport == null || errorReport == null
      ? plainReport
      : (String line) => line.startsWith(kErrorLinePrefix)
          ? errorReport(line)
          : plainReport(line);
  if (services.isEmpty) {
    throw StateError('a host needs at least one service — without a '
        'mailbox the node would start up mute');
  }
  final attached = <CleonaService>{};
  // The last state the node reported — for the edge into `ready`.
  ReadinessState? lastReadiness;
  void readinessChanged(ReadinessState state, int responding) {
    report?.call('mycelium:readiness ${state.name} '
        '($responding responding neighbours)');
    // §22.8 "Normative": a readiness transition `searching`/`connecting` →
    // `ready` opens a first collection, bundled like the one after a start
    // (D-124). The callback also fires on a mere change of the number, so
    // only the edge into `ready` counts.
    final intoReady = state == ReadinessState.ready &&
        lastReadiness != null &&
        lastReadiness != ReadinessState.ready;
    lastReadiness = state;
    for (final d in List.of(attached)) {
      // §25.4: the history, the time in state and the settling time are fed
      // by this one event — every change of state or number, no clock.
      d.statsCollector.noteReadiness(state.name, responding);
      if (intoReady) d.openFirstCollection();
      d.onStateChanged?.call();
    }
  }

  // §4.5.4/S363 — THE COLD-START ROTATION GATE GETS ITS EDGE BACK.
  //
  // The gate reverses the order: first harvest, then announce. Otherwise a
  // device that comes up after days seals its rotation announcement
  // against exactly the contact keys it did not keep up to date during its
  // absence. Derivation and calculated price:
  // `cold_start_rotation_gate.dart`.
  //
  // Until S392 the reporter was set exclusively by `attachV41`
  // (`runtime.node.addHarvestRunListener(service.reportHarvestRun)`), and
  // `attachV41` has had no caller since the replacement. mycelium has had
  // the substitute ready since S385 (`Host.start(onFirstCollection:)` ->
  // `NodePostBox.onFirstCollection`), but it stayed unset: the gate
  // therefore ALWAYS opened via the fallback period (one hour, ~120 empty
  // checks on the 30 s clock) and logged in the process "es gibt kein
  // erreichbares zustaendiges Relais" — even when collection ran
  // flawlessly. With this line the fallback message is true again.
  //
  // NO NEW CLOCK (working rule 5): the callback fires on the collection run
  // that §8.2 runs at its edges anyway (start, new neighbour, network
  // change). No packet, no timer — on the contrary, it REPLACES the
  // waiting time of the fallback period.
  //
  // TO EVERY ATTACHED SERVICE, not only to the first: the host has ONE
  // node and N mailboxes (§4.5.1), every identity keeps its own gate. The
  // same distribution as [readinessChanged], and for the same reason via
  // the living set instead of via a copy: `attached` is only filled after
  // `Host.start`, and the first completed run needs at least one network
  // round — it cannot overtake the filling below (between
  // `await Host.start` and the `return` there is no further `await`).
  void firstCollection() {
    for (final d in List.of(attached)) {
      d.reportHarvestRun();
    }
  }

  final first = services.first;
  // S451 (W-1): the arguments of `Host.start` that read something, in the
  // order Dart evaluated them inline, each saying its duration ([startStep],
  // a measurement). `Host.start` itself says its own steps.
  final hostDirectory = hostDirectoryIn(baseDir);
  final records = startStep(
      'host records', report, () => hostRecordsIn(baseDir, key));
  // The relays of the own card (V4.2 §11.9 "which relays"). The ONE
  // existing relay configuration of the app is `RendezvousRelays`
  // (environment, file in the device folder, built-in list); the card
  // takes the first three of it (§15.2).
  final relay = startStep('relay list', report,
      () => RendezvousRelays.forNode(baseDir, onNote: report));
  final firstDetails = startStep(
      'first mailbox details', report, () => mailboxDetailsFor(first));
  // S468 ST-1: a packet that promises storage waits until the stores of this
  // process are on disk; the main loop never does (`store_syncer.dart`).
  mycelium_durable.storesDurable = StoreSyncer.allDurable;
  final host = await Host.start(
    hostDirectory,
    key,
    records: records,
    port: port,
    onFirstCollection: firstCollection,
    relay: relay,
    report: hostReport,
    first: firstDetails,
    onReadiness: readinessChanged,
    bulkCacheBytes: bulkCacheBytes,
    bulkClass: bulkClass,
    bulkServeAllowed: bulkServeAllowed,
    // §12.7 "router mapping": the device database's row, read when the host
    // first asks the router (§7.3, A-4: the host holds the mapping). Only
    // the start paths ask a router ([askRouter]); a probe asks none.
    routerMapping:
        askRouter ? () => portMappingConfigured(baseDir, key) : null,
  );
  _servicesPerHost[host] = attached;
  _hostInstance[host] = instance;
  report?.call('mycelium:host instance $instance started, port ${host.port}');
  // §8.2 "After more than 7 days" (D-48): the node says when a collection of
  // an identity ended with an answer from at least one holder; the service
  // of THAT identity keeps the moment and checks its age (§9.5). The edge of
  // §8.2 it hangs on runs anyway — no clock, no packet. Set here, with no
  // `await` since `Host.start`: a round needs a network round trip to end.
  host.node.onCollectionAnswered = (identity) {
    for (final d in List.of(attached)) {
      if (identical(d.myceliumMailbox?.identity, identity)) {
        d.collectionAnswered();
      }
    }
  };
  // §16.2.5 "Keepers", R-1 a (S447 E-10): a fixed neighbour showed the keeper
  // capability in its `0x25` — the edge at which every attached owner tops up
  // its keeper lists (the third stage). Set before the first round trip, as
  // above.
  host.node.onKeeperShown = () {
    for (final d in List.of(attached)) {
      d.fixedNeighbourKeeperShown();
    }
  };
  // Lane 2 (§17.6, D-31): every inbound-reachable always-on node is a
  // volunteer, with no switch. "Always-on" is the desktop class (the same
  // one the bulk cache follows, §21.3.3); "inbound-reachable" the volunteer
  // checks itself at every ask (`HostStream.reachable`: evidenced
  // reachability, §11.8a) and refuses without it. A phone never volunteers.
  host.stream.volunteer = bulkClass == BulkClass.desktop;
  // §16.2.5 "Keepers", S459 E-11: a phone keeps too, while an address family
  // of it is found open from outside and it is not in data-saving mode on a
  // metered link — the test of a phone holder of lane 3 (D-30, D-32). Where
  // the host finds a family open or gets a mapping granted (an edge, no
  // clock), each attached identity tells the owners and admins of its groups
  // and channels with the bit "keeps now" — a phone, and (S459 FS-1 a) a
  // desktop with evidenced reachability too.
  HostChannel.of(host.node)
    ..phone = bulkClass == BulkClass.phone
    ..serveAllowed = bulkServeAllowed ?? () => true;
  host.node.onOwnKeeperShown = () {
    for (final d in List.of(attached)) {
      d.ownKeeperShown();
    }
  };
  // Measurement S447 K-1 (no behaviour): the keeper's parts once at start;
  // later lines only when they change (`host_channel.dart`).
  HostChannel.of(host.node).keeps();
  // Lane 3 (§9.4), S401: a collection belongs to ONE identity, and which
  // collections are open stands in ONE place — the store area
  // `kBulkIncomingArea` of that identity. The delivery layer remembers none
  // across a restart; every service hands its own over again at its attach
  // (`_bulkResume`), with its own callbacks, to the collector of its own
  // mailbox. So there is no collection without an owner any more, and no
  // host-wide callback that would have to ask every identity whose it is.
  //
  // S398-W1: the edges of §8.2 also resume every sender's interrupted
  // lane 2/3 transfer (§9.4 "The rest goes into the network"). No clock.
  host.bulk.onEdge = () {
    for (final d in List.of(attached)) {
      d.bulkEdge();
    }
  };
  // The cover rate follows the network kind (V4.2 §5.3, W1): read now and
  // at every `Host.networkChanged` (`node_cover.dart`), never on a clock.
  host.node.coverAttach(coverMeteredRead);
  // §12.7 (S398-W4): the device's two switches of this seam remember where
  // their setting lies (the device database of this profile, S403), and
  // "fewer empty cover packets on W/LAN" takes effect
  // from the start (default off).
  _switchPlace[host] = (baseDir: baseDir, key: key);
  host.node.coverStream.emptyReduce = coverReduceConfigured(baseDir, key);
  // S457 A (E-17 A-F2): may this device be a quiet door on TCP 443 — read at
  // every round of §11.8.2, never on a clock (`door_setting.dart`). Set before
  // the first round ends: that waits for the call series.
  // The caller's way out is the one the platform names (E-66 rule 1,
  // `system_proxy.dart`). The door binds 443 itself or is none (E-33).
  final door = HostDoor.of(host);
  if (door != null) {
    door.allowed =
        () => doorAllowedNow(consent: doorConsentConfigured(baseDir, key));
    door.proxyFor = systemProxyFor;
    // D-176 (1), S457 E-34: public or private (device value, default public).
    // A change of the own entries is the edge at which every identity hands
    // a private door to its chosen contacts — at the end of a round, never on
    // a clock (`cleona_service_door_for_contacts.dart`).
    door.private = doorPrivateConfigured(baseDir, key);
    door.onOwnChanged = () {
      for (final d in List.of(attached)) {
        d.privateDoorEdge();
      }
    };
  }
  // S461 (D-176 (2), E-20, E-24): the WebRTC door beside it — a consent of
  // its own (UDP on the door's own port), the same platforms (never a phone,
  // §31.1), the same public/private value. The stack is the native
  // component of this build; without it (M-7: not yet built on this
  // platform) nothing is handed in and the node neither listens nor knocks.
  final webrtc = HostWebrtcDoor.of(host);
  if (webrtc != null) {
    webrtc.allowed = () =>
        doorAllowedNow(consent: webrtcDoorConsentConfigured(baseDir, key));
    webrtc.private = doorPrivateConfigured(baseDir, key);
    final stack = WebrtcDoorNative.load(report: report);
    if (stack != null) {
      webrtc
        ..sessionOpen = stack.sessionOpen
        ..certificateMake = stack.certificateMake;
    }
    webrtc.onOwnChanged = () {
      for (final d in List.of(attached)) {
        d.privateDoorEdge();
      }
    };
  }
  first.myceliumAttach(host.mailboxes.first);
  attached.add(first);
  for (final d in services.skip(1)) {
    serviceRegister(host, d);
  }
  // §16.0/§16.7 (S407 SK-4): the system channels — the edge "start" is
  // the attachment, "network change" is [hostNetworkChanged] inside the one
  // entry [networkChangeEdge]. A new neighbour (this callback; the update
  // adds its moment to it in [attachUpdateToService]) asks no stock (D-205),
  // it only moves the own objects that still lack their holders.
  // The same callback is the edge "new neighbour" of the posts on the
  // shared key that are not placed yet (§16.2.5 "Delivery state", §8.2).
  host.onNewNeighbours = () {
    systemChannelsNewNeighbour(host);
    sharedKeyResendEdge(host, report: report);
  };
  systemChannelsAttach(host, first, report: report);
  return host;
}

/// §16.2.5 "Delivery state", §9.3: at the edges of §8.2 that collect
/// nothing on the shared key — a new neighbour ([hostStart]) and the user
/// opening the application (`service_daemon.dart`, `main.dart`) — every
/// service on [host] deposits again what is not placed yet. ONE call per
/// edge, no clock (working rule 5); without a resting post it sends
/// nothing.
void sharedKeyResendEdge(Host host, {void Function(String)? report}) {
  for (final d in List.of(_servicesPerHost[host] ?? const <CleonaService>{})) {
    unawaited(d.sharedKeyResendEdge().catchError(
        (Object e) => report?.call('Shared key resend edge: $e')));
  }
}

bool get _mobile => Platform.isAndroid || Platform.isIOS;

/// Hosts started in this process so far — the instance number of the next
/// one (S420 measurement, see [hostStart]).
int _hostInstancesStarted = 0;
final Expando<int> _hostInstance = Expando('host-instance');

/// The part of the shell's line for an inbound link that [hostStart] tags
/// (`mycelium/lib/shell.dart` `_setUp`: `set up as callee`).
const String _calleeLine = ' set up as callee';

/// The instance number [hostStart] gave [host] (1 for the first host of the
/// process), or `null` for a host it did not start — for the log only.
int? hostInstance(Host? host) => host == null ? null : _hostInstance[host];

/// Stops [host] and, before it, the session clocks of lane 2 (§17.6) —
/// `HostStream` lives beside the host (`host_stream.dart`), and `host.dart`
/// is at its line budget. An open volunteer or reception timer would
/// otherwise keep the Dart VM alive. The ONE stop path of the start paths.
///
/// Completes once begun transmissions have left whole (R-1, S399 finding
/// 6); a caller that does not await it stays correct, the closing follows.
Future<void> hostStop(Host host) async {
  host.stream.stop();
  await host.stop();
}

/// The default bulk cache of lane 3 for this platform (§21.3.1, §21.3.3
/// item 3, D-32): 1 GB on desktop installations, 100 MB on phones. It lies
/// in the device folder of the host (`hostDirectoryIn`), on every platform.
int bulkCacheBytesForPlatform() => bulkCacheDefaultMb(mobile: _mobile) << 20;

/// The bulk cache the start paths pass to [hostStart]: the user's tier
/// (`bulk_cache_setting.dart`, device database of [baseDir] under the
/// host's [key]), else [bulkCacheBytesForPlatform].
int bulkCacheBytesConfigured(String baseDir, Uint8List key) {
  final mb = bulkCacheConfiguredMb(baseDir, key);
  return mb == null ? bulkCacheBytesForPlatform() : mb << 20;
}

/// The size of the running bulk cache in MB.
int bulkCacheMb(Host host) => host.bulk.holder.budget >> 20;

/// The user's tier (§21.3.3 item 3) — ONLY from a user action. Stored in
/// the device database and taken by the running holder at once; a smaller
/// tier frees the space now (`BulkHolder.budgetSet`). `false` without a
/// started host, for a size that is no tier, and for a host started
/// without bulk (probes) — then nothing is stored either.
bool bulkCacheSet(Host host, int mb) {
  final at = _switchPlace[host];
  if (at == null ||
      !kBulkCacheTiersMb.contains(mb) ||
      host.bulk.holder.budget <= 0) {
    return false;
  }
  bulkCacheConfigure(at.baseDir, at.key, mb);
  return host.bulk.holder.budgetSet(mb << 20);
}

/// The class this device states in `0x53` (§9.4, D-30).
BulkClass bulkClassForPlatform() =>
    _mobile ? BulkClass.phone : BulkClass.desktop;

/// D-32 (§21.3.3 item 3, §24.4.2): a phone neither accepts nor hands out
/// bulk pieces while data-saving mode is on AND the connection is metered.
/// Read at the moment a packet asks — no clock. The metered flag is the one
/// the cover stream reads at its edges ([coverMeteredRead] -> [NetworkKind]);
/// unknown counts as metered on a phone, the same direction as there. A
/// desktop holder never asks (`bulk_hold.dart`).
bool bulkServeAllowedNow() =>
    !(CoverSaver.instance.active && (NetworkKind.instance.metered ?? _mobile));

/// Binds the public update (M1+/P1, §26.5.4/§26.6.1) to the host — for ONE
/// service per process, [service] (the start paths pass the first: it
/// reports a cached manifest first and thus becomes the source of
/// `UpdateOffer`).
///
/// The channel comes from `cardChannel` — the same place that computes card
/// and identifier; there is no second determination here.
///
/// The four moments, each once, no additional traffic:
/// * start: setting `updateCarrier` asks (behind the start collection of
///   `Host.start` in the same sequence).
/// * new neighbour: [Host.onNewNeighbours], set here — it calls [moment]
///   like every other moment; there the manifest is not asked
///   (`CleonaService.updateManifestAsk`, §26.5.4, D-202), only the target
///   of an incomplete update is presented again (§26.6.1, S470 E-9).
/// * network change: [networkChangeEdge] calls [moment] after the end of the
///   host part (S407-LB-P12: the moment is remembered here for that);
/// * app open: the start paths call [moment] after the end of `collect`.
///
/// [moment] is the start path's ONE moment function: it asks the manifest
/// of every service AND presents the known target to the offer again
/// (`UpdateOffer.againTry`). Until S406 the new neighbour only asked the
/// manifest, so a collection that had ended without the object was not
/// retried there (S406-UPD2 finding B-6; S406-UPDPKG P5).
///
/// The partial state of the update target lies in the service's profile,
/// `update-target/` (P2).
void attachUpdateToService(Host host, CleonaService service,
    {required Future<void> Function(String moment) moment,
    void Function(String)? report}) {
  final a = updateAttach(host,
      channel: cardChannel,
      partialDir: '${service.profileDir}${Platform.pathSeparator}update-target',
      report: report);
  // The update objects a desktop holds for others belong to the bulk-cache
  // class (§31.3 tier 1, S407-UPDATEFRAGMENTE): the pieces get the rest.
  host.bulk.holder.reserved = () => service.heldObjectBytes;
  service.updateCarrier = a;
  // §5.5 rule 2: a drawn cover packet carries a piece of the update instead
  // of filling. That is NOT a delivery path — the fetch path above runs
  // unchanged, even with the cover stream switched off (§3.1, §26.6.1:
  // "Push makes fetching cheaper; it does not replace it").
  //
  // The gate is the tier from §22.6: the reserve-limited one (Android,
  // iOS) TAKES pieces, but puts none into its own cover packets. The same
  // limit was kept by the replaced layer as `UpdateCoverFill.pushes`
  // (`cleona_service_update.dart`: `pushes: !mobil`); it stands here
  // because the delivery layer reads no platform.
  final mobil = Platform.isAndroid || Platform.isIOS;
  updateCoverRouteAttach(host.node.coverStream, a.holder, a.assembler,
      pushes: () => !mobil);
  final before = host.onNewNeighbours; // the system channels (hostStart)
  host.onNewNeighbours = () {
    before?.call();
    unawaited(moment('new neighbour'));
  };
  // The moment "network change" hangs on the one entry (S407-LB-P12).
  _updateMomentPerHost[host] = moment;
}

/// Registers the mailbox of [service] at runtime at the running host —
/// the same port, the same node (new identity, recovered identity).
Mailbox serviceRegister(Host host, CleonaService service) {
  final p = host.register(mailboxDetailsFor(service));
  service.myceliumAttach(p);
  _servicesPerHost[host]?.add(service);
  return p;
}

/// The host layer's answer to "the last mailbox left" per host
/// ([onLastMailboxLeft]).
final Expando<void Function()> _lastMailboxLeftPerHost =
    Expando('last-mailbox-left');

/// The host layer (`service_daemon.dart`, `main.dart`) hears here when the
/// LAST mailbox of [host] is deregistered — the device then hosts no
/// identity any more (§14.7 Type 17: "the device ends with zero identities
/// and returns to the first-start state"), and the host has nothing left
/// to serve (§14.4, §21.5.2). [stop] is called synchronously from inside
/// [serviceDeregister], which may run inside the receive path of the frame
/// that wiped the identity; the host layer therefore stops the host only
/// after that receive has returned (`Future(…)`), never in the middle of it.
/// One answer per host; a later call replaces it.
void onLastMailboxLeft(Host host, void Function() stop) {
  _lastMailboxLeftPerHost[host] = stop;
}

/// Deregisters the mailbox of [service]. The LAST mailbox stays at the
/// node (`Node.deregister` throws otherwise): the whole host has to stop
/// then, and its [Host.stop] saves. The event goes to the host layer
/// ([onLastMailboxLeft]) at once — the host does not wait for a later
/// step of the deletion with a mailbox that serves a wiped identity (S448
/// O-1).
void serviceDeregister(Host host, CleonaService service,
    {void Function(String)? report}) {
  _servicesPerHost[host]?.remove(service);
  final p = service.myceliumDetach();
  if (p == null) return;
  // §14.4, §14.7 Type 17, §15.8: a WIPED identity's mailbox serves nothing
  // any more — no edge, no find, no collection, nothing entered into its
  // closed store. Above all the last mailbox, which stays at the node below
  // until the host stops (S459 L10S-6: a new neighbour re-dispatched for it,
  // its prekeys read the retired store, exit 255). A service that only
  // stops (`removeIdentity`) keeps its store and is not ended.
  if (service.identity.storeRetired) p.end();
  // Lane 3 (S401): the collections of this identity end with its service —
  // also for the last mailbox, which stays at the node: nobody hears their
  // result any more, and nothing may be written into a profile folder that
  // is removed next (§21.4.1).
  host.bulk.release(p.ownIdentifier);
  if (host.mailboxes.length <= 1) {
    final stop = _lastMailboxLeftPerHost[host];
    if (stop == null) {
      report?.call('mycelium:last mailbox stays until the host is stopped');
      return;
    }
    report?.call('mycelium:last mailbox left — the host layer stops the host');
    stop();
    return;
  }
  host.deregister(p);
}

/// Binds the HTTP delivery (§26.6.5) to the host's port number.
///
/// Replaces the HTTP switch from `attachV41` (`v41_attach.dart`), which
/// falls with `tagline/`. Without this call the node has neither LAN link
/// (§26.6.6) nor invitation link (§26.6.3). If an address family does not
/// bind, it is reported and carried on — delivery does not hang on it.
Future<DataPortHttp> deliveryStart(
  Host host,
  BinaryHttpServer http, {
  void Function(String)? report,
}) async {
  final d = DataPortHttp(port: host.port, http: http, log: report ?? (_) {});
  await d.start();
  return d;
}

/// Binds the HTTP delivery to the host port with the delivery server of
/// the FIRST service that has one — the same choice that `attachV41` made
/// ("one port, one switch"; the running binary is the same for all
/// identities).
Future<DataPortHttp?> deliveryForServices(
  Host host,
  Iterable<CleonaService> services, {
  void Function(String)? report,
}) async {
  for (final d in services) {
    final http = d.binaryHttpServer;
    if (http != null) return deliveryStart(host, http, report: report);
  }
  report?.call('mycelium:no service with delivery server — no '
      'HTTP delivery at the host port (§26.6.5)');
  return null;
}

// ── THE PORT MAPPING (task D, V4.2 §7.3) ───────────────────────────────
//
// Since S408-LEBENSLAUF P15 (finding A-4) the HOST holds the router mapping
// and pinhole (`mycelium/lib/host_router.dart`): asked at its edges start and
// network change, laid down when it stops, and only the host writes the
// keep-alive flags and the own public address. Here stays the switch of §12.7
// alone — [hostStart] hands the stored setting over, [portMappingSet] turns
// it. The Expando that held the mapping beside the host is gone.

// ── THE EDGE "NETWORK CHANGE": ONE ENTRY (S407-LB-P12, finding A-3) ─────────
//
// v4_2 §11.8.2 has ONE edge "network change — another interface, a new or
// lost own address, a return from sleep, or the user's 'reconnect'
// (§25.7)", and every section that hangs work on it says so (§7.3 the
// router, §8.2 the post box, §16.0 the system channels, …). Until this
// package the app had four ways in, written out by hand at each place:
// daemon (poll, `ip monitor`) and app (`connectivity_plus`) ran the host
// part, the router, the update moment and a loop over the services; the
// "reconnect" of IPC and connection sheet ran ONE service's
// `onNetworkChanged`, which reached the host through a per-service seam —
// without the router mapping, without the update moment, and the other
// identities on the host never heard of the edge.

/// The update's moment function per host ([attachUpdateToService]) — the
/// moment "network change" belongs to the edge, not to each source.
final Expando<Future<void> Function(String moment)> _updateMomentPerHost =
    Expando('update-moment');

/// THE ONE entry into the edge "network change" of this process (v4_2
/// §11.8.2, §25.7), unconditionally — the user's "reconnect" (IPC command,
/// connection sheet). A platform EVENT goes through [networkEvent], the
/// heartbeat through [networkHeartbeat]; none runs a step of the edge
/// itself. [reason] names the source for the log.
///
/// Since S407-LB-P14 the delivery layer decides (`NetworkWatch` at
/// `host.network.watch`, `mycelium/lib/network_watch.dart`): edges do not
/// overlap — one runs, at most one follows, and every request before it
/// starts is folded into it. The future completes when the edge that covers
/// this request has ended.
Future<void> networkChangeEdge(Host host,
        {required String reason, void Function(String)? report}) =>
    host.network.watch.run(reason,
        () => _networkChangeSteps(host, reason: reason, report: report));

/// A platform event — the daemon's poll (Windows, macOS), `ip monitor`
/// (Linux), `connectivity_plus` (app): something may have changed. The
/// delivery layer settles the burst, reads the own addresses and runs the
/// edge only on a change of them; the first report after the start is no
/// change (finding A-1). Completes with whether the edge runs.
Future<bool> networkEvent(Host host,
        {required String reason, void Function(String)? report}) =>
    host.network.watch.nudge(reason,
        () => _networkChangeSteps(host, reason: reason, report: report));

/// The heartbeat's tick (daemon and in-process app, every [period]): the
/// wall clock moved [gap] since the last one. Away longer than the
/// keep-alive interval, the process returned from sleep and the edge runs
/// (S407-LB-P13; the decision lies in the delivery layer since
/// S407-LB-P14). Returns whether it did. No clock is added: the heartbeat
/// ran before.
bool networkHeartbeat(Host host,
        {required Duration gap,
        required Duration period,
        void Function(String)? report}) =>
    host.network.watch.heartbeat(
        gap: gap,
        period: period,
        steps: () => _networkChangeSteps(host,
            reason: 'return from sleep', report: report));

/// The steps of the edge, run by the delivery layer's watch only.
///
/// What runs, each ONCE per edge, for the whole process:
///  1. the host part: [hostNetworkChanged] (`Host.networkChanged`, then the
///     edge of the system channels);
///  2. every service on the host as SUBSCRIBER, for the application
///     consequences only (`CleonaService.onNetworkChanged`: running calls,
///     resends of §5.8 and §16.2.5). Started right behind the host part's
///     synchronous start (the readiness is reset by then), not behind its
///     end: a running call has a loss deadline of 10 s (§17.4), and the
///     host part reads interfaces, which can take seconds;
///  3. after the host part: the update moment "network change" (S388: after
///     the end of the network change, before it the old neighbourhood still
///     applies). The router is the host part's own (§7.3, S408 P15).
///
/// No repeat, no clock (working rule 5): one call, one run.
Future<void> _networkChangeSteps(Host host,
    {required String reason, void Function(String)? report}) async {
  report?.call('mycelium:network change ($reason)');
  final hostPart = hostNetworkChanged(host);
  for (final d in List.of(_servicesPerHost[host] ?? const <CleonaService>{})) {
    unawaited(d.onNetworkChanged().catchError(
        (Object e) => report?.call('Network change (service part): $e')));
  }
  try {
    await hostPart;
  } catch (e) {
    report?.call('mycelium network change failed: $e');
  }
  final moment = _updateMomentPerHost[host];
  if (moment != null) {
    unawaited(moment('network change').catchError(
        (Object e) => report?.call('Update moment (network change): $e')));
  }
}

// ── A RETURN FROM SLEEP IS THE EDGE (S407-LB-P13, finding A-2) ──────────────
//
// §11.8.2 lists "a return from sleep" among the network changes. Until this
// package the heartbeats of daemon and app saw it (a wall-clock gap between
// two ticks) and only logged it. The heartbeats now hand their gap to
// [networkHeartbeat] — no new clock: the heartbeat ran before. Since
// S407-LB-P14 the decision (`isReturnFromSleep`, threshold = the shortest
// keep-alive interval in force, §8.1) lies in the delivery layer
// (`NetworkWatch.heartbeat`); it stood here before.

// ── THE NETWORK SWITCHES OF §12.7 (S398-W4) ─────────────────────────────
//
// Three switches, two places: external records live in the host's own
// memory (`Host.outsideSourceOn`); router mapping and fewer empty cover
// packets are rows of the app's device database (S403; `port_mapping_setting
// .dart`, `cover_reduce_setting.dart`), whose key IS the host's key.
// `hostStart` records the profile and the key; the setters below write
// there and act at once.

final Expando<({String baseDir, Uint8List key})> _switchPlace =
    Expando('network_switches');

/// §12.7 "router mapping": the stored setting (default on).
bool portMappingSetting(Host host) {
  final at = _switchPlace[host];
  return at == null ? true : portMappingConfigured(at.baseDir, at.key);
}

/// §12.7 "router mapping" — ONLY from a user action. Off: the mapping and
/// pinhole are laid down now (§7.3: "no mapping or pinhole is requested").
/// On: asked now, not at the next network change. `false` without a
/// started host (nothing to write to).
Future<bool> portMappingSet(Host host, bool on,
    {void Function(String)? report}) async {
  final at = _switchPlace[host];
  if (at == null) return false;
  portMappingConfigure(at.baseDir, at.key, on);
  await host.network.router.switched(); // the host lays down and asks anew
  return true;
}

/// The data port's state for the head of a log report (D-122 (3), S422):
/// read from the node HERE, at the seam (§22.4.6, S423 H-2) — the report
/// never holds the node. [publicAddress] is `ip:port` unredacted (the
/// caller redacts), `null` when none is known. `null` without a host.
({
  int port,
  bool ipv6Socket,
  int packetsSent,
  int packetsReceived,
  int sendFailures4,
  int sendFailures6,
  String? publicAddress,
  ({DateTime at, String reason})? lastEdge,
  List<String> lastAddresses,
})? hostWireState(Host? host) {
  if (host == null) return null;
  final node = host.node;
  final c = node.wireCounters;
  final pub = node.publicAddress;
  return (
    port: node.port,
    ipv6Socket: node.speaks(InternetAddress.loopbackIPv6),
    packetsSent: c.packetsSent,
    packetsReceived: c.packetsReceived,
    sendFailures4: c.sendFailures4,
    sendFailures6: c.sendFailures6,
    publicAddress: pub == null
        ? null
        : '${InternetAddress.fromRawAddress(Uint8List.fromList(pub.address)).address}:${pub.port}',
    lastEdge: host.network.watch.lastEdge,
    lastAddresses: host.network.watch.last,
  );
}

/// S457 A: the user's consent to be a quiet door on W/LAN (default off).
bool doorConsentSetting(Host host) {
  final at = _switchPlace[host];
  return at == null ? false : doorConsentConfigured(at.baseDir, at.key);
}

/// S457 A: whether this device listens as a door NOW — the effect, not the
/// wish (a phone on the mobile network is one without consent; without
/// evidenced reachability or a bindable 443 none is).
bool doorActive(Host host) => HostDoor.of(host)?.listening ?? false;

/// S457 A — ONLY from a user action, after the dialog with the firewall note.
/// Takes effect at once: the door side of the round runs now (a user action
/// is an edge; opening or closing the listener sends nothing).
Future<bool> doorConsentSet(Host host, bool on) async {
  final at = _switchPlace[host];
  if (at == null) return false;
  doorConsentConfigure(at.baseDir, at.key, on);
  await HostDoor.of(host)?.round();
  return true;
}

/// D-176 (1): whether the door is private (default public).
bool doorPrivateSetting(Host host) {
  final at = _switchPlace[host];
  return at == null ? false : doorPrivateConfigured(at.baseDir, at.key);
}

/// D-176 (1) — ONLY from a user action. Takes effect at once for `.d` and
/// `0x07` ([HostDoor.forLine]); the identities hand the private entries over
/// or revoke them (their caller runs `privateDoorEdge` afterwards).
bool doorPrivateSet(Host host, bool on) {
  final at = _switchPlace[host];
  if (at == null) return false;
  doorPrivateConfigure(at.baseDir, at.key, on);
  HostDoor.of(host)?.private = on;
  HostWebrtcDoor.of(host)?.private = on; // S461: one value for both kinds
  return true;
}

/// S461: the user's consent to be a WebRTC door (default off).
bool webrtcDoorConsentSetting(Host host) {
  final at = _switchPlace[host];
  return at == null ? false : webrtcDoorConsentConfigured(at.baseDir, at.key);
}

/// S461: whether this device listens as a WebRTC door NOW (the effect).
bool webrtcDoorActive(Host host) => HostWebrtcDoor.of(host)?.listening ?? false;

/// S461: whether this build carries the browser stack (M-7: per platform).
bool webrtcDoorAvailable(Host host) =>
    HostWebrtcDoor.of(host)?.available ?? false;

/// S461: the WebRTC door's own UDP port — what the consent dialog names.
int? webrtcDoorPort(Host host) => HostWebrtcDoor.of(host)?.port;

/// S461 — ONLY from a user action, after the dialog that names the UDP port.
/// Takes effect at once: the door side of the round runs now.
Future<bool> webrtcDoorConsentSet(Host host, bool on) async {
  final at = _switchPlace[host];
  if (at == null) return false;
  webrtcDoorConsentConfigure(at.baseDir, at.key, on);
  await HostWebrtcDoor.of(host)?.round();
  return true;
}

/// S461: the own WebRTC entries to hand to chosen contacts NOW (219).
List<WebrtcDoorEntry> privateWebrtcDoorOwn(Host host) {
  final d = HostWebrtcDoor.of(host);
  return d == null || !d.private ? const [] : d.own;
}

/// S461: private WebRTC doors from [source]; an empty list revokes them.
void privateWebrtcDoorTake(Host host, String source, List<WebrtcDoorEntry> doors,
        {DateTime? at}) =>
    HostWebrtcDoor.of(host)?.privateTake(source, doors, at: at);

/// The own door entries to hand to chosen contacts NOW: the door's entries
/// while it listens and is private, else none (a revocation).
List<DoorEntry> privateDoorOwn(Host host) {
  final d = HostDoor.of(host);
  return d == null || !d.private ? const [] : d.own;
}

/// Private doors from [source] (an identity and its contact) for the knock
/// of this host; an empty list revokes them.
void privateDoorTake(Host host, String source, List<DoorEntry> doors,
        {DateTime? at}) =>
    HostDoor.of(host)?.privateTake(source, doors, at: at);

/// §12.7 "fewer empty cover packets on W/LAN": the stored wish (default off).
bool coverReduceSetting(Host host) => host.node.coverStream.emptyReduce;

/// Whether the reduction TAKES EFFECT now — only on unmetered links
/// (`CoverStream.reduced`). The surface shows this, not the wish.
bool coverReduceActive(Host host) => host.node.coverStream.reduced;

/// §12.7 "fewer empty cover packets on W/LAN" — ONLY from a user action.
/// `false` without a started host.
bool coverReduceSet(Host host, bool on) {
  final at = _switchPlace[host];
  if (at == null) return false;
  coverReduceConfigure(at.baseDir, at.key, on);
  host.node.coverStream.emptyReduce = on;
  return true;
}
