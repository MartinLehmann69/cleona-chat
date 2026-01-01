// Adding a further device over the 24 words without the user's act on the
// living device (V4.2 §13.0, §14.6.1, §14.6.2, §14.7 Type 9; owner S449
// E-9/E-10/E-12 "way a": whoever enters the words is at once a further
// device, without an approval on the old one — no window, no rejection, no
// `EnrolmentGate`; every device shows the addition with "Lock out").
//
// ── THE LIVING DEVICE ────────────────────────────────────────────────────
//
//   * A request reaches it in the own post box — a piece under the own day
//     value that does not open as post is offered to the app first
//     ([enrolRequestPieceIn], the mycelium hook `enrolRequestPiece`, K-1 b)
//     — or at once on the LAN as an enrolment call under `value_E` of today
//     (`enrol_window.dart`).
//   * The first living device that gets it hands over WITHOUT asking its
//     user (§14.6.1 step 2): the material of §14.6.2 — directly while both
//     are present, the rest in the post box — adds the device to the set and
//     announces it to the other own devices (Type 9). Automatic too: a
//     request of the earlier form is refused (D-108), a sixth device of the
//     user is refused (§14.8) — both said on both devices — and a request is
//     held while a lock-out waits for its quorum (§14.4, D-109).
//   * Every own device shows "New device ‹name› (platform) has joined" with
//     "Lock out" until its user dismisses it ([enrolJoinedSeen]).
//
// ── THE FRESH INSTALL ────────────────────────────────────────────────────
//
//   * From the words and without contacts it SEARCHES ONLY (D-40): the
//     identity is held (no own post collected, no search call answered),
//     the bundle is read, not deleted, and nothing is laid — an undecided
//     install never lays a bundle (it would lay an emptier, newer one over
//     the living device's).
//   * A bundle of format 7 or later (a 4.2 version that adds devices) → the
//     request (§14.6.1 step 1), then it waits under its reply values. A
//     bundle of an earlier format (4.2.8/4.2.9 place format 5) → no request:
//     the other device must be updated first (phase `noWindow`, which means
//     "older version" since S449). Recovery or the lock-out from the waiting
//     device begins only with the user's choice ([enrolmentRecoverNow]).
//   * The handover arrives → its files and key state are written, the
//     mailbox is opened anew from them, and it is an ordinary own device.

part of 'cleona_service.dart';

/// §14.6.1 "Within 4.2" (S449): the first bundle format whose placing device
/// adds a further device. 4.2.8 and 4.2.9 place format 5; a new device that
/// finds only such a bundle places no request.
const int kBundleFormatAddsDevice = 7;

/// The row prefix of a joined-device notice in [kEnrolmentArea] — followed
/// by the DeviceID in hex (§14.6.1 step 4).
const String _kEnrolJoinedPrefix = 'joined:';

/// §13.0 as a pure function: the phase an identity starts in. A fresh
/// install from the words without contacts searches (D-40); a phase chosen
/// or reached before a restart is kept while the case lasts; everything
/// else is an ordinary device.
EnrolmentPhase enrolmentStartPhase({
  required bool outPhrase,
  required bool hasContacts,
  EnrolmentPhase saved = EnrolmentPhase.none,
  bool settled = false,
}) {
  if (!outPhrase || hasContacts || settled) return EnrolmentPhase.none;
  return saved == EnrolmentPhase.none ? EnrolmentPhase.searching : saved;
}

/// §13.0, §14.6.1 (S449): what a found bundle means for a fresh install.
///
///  * format below [kBundleFormatAddsDevice] → [EnrolmentPhase.noWindow]:
///    the living device runs an earlier 4.2 version and adds no device;
///  * after a refusal (§14.8: the user has five devices) a request is laid
///    again only from a bundle laid AFTER the refusal ([bundleAtMs] >
///    [rejectedAtMs]) — the living device's set changed meanwhile or not;
///    both times are on the living device's clock (`enrolRejectionBody`).
///    Until then [EnrolmentPhase.rejected];
///  * else [EnrolmentPhase.waiting]: the request is laid.
EnrolmentPhase enrolmentAfterBundle(int formatRead,
    {int? bundleAtMs, int? rejectedAtMs}) {
  if (formatRead < kBundleFormatAddsDevice) return EnrolmentPhase.noWindow;
  final afterRefusal = rejectedAtMs == null ||
      (bundleAtMs != null && bundleAtMs > rejectedAtMs);
  return afterRefusal ? EnrolmentPhase.waiting : EnrolmentPhase.rejected;
}

/// The phases in which an identity is held: search only, no own post.
bool enrolmentHolds(EnrolmentPhase p) =>
    p == EnrolmentPhase.searching ||
    p == EnrolmentPhase.waiting ||
    p == EnrolmentPhase.noWindow ||
    p == EnrolmentPhase.rejected;

/// The runtime state of one identity's enrolment.
class EnrolmentRuntime {
  mycelium.EnrolWindow? window;
  mycelium.EnrolWait? wait;
  EnrolmentPhase phase = EnrolmentPhase.none;

  /// The node whose collection edges retry the held requests — once per
  /// node (an edge cannot be taken back).
  Object? edgeNode;

  /// Requests HELD while a lock-out waits for its quorum (§14.4, D-109), by
  /// request id (hex) — handed over at the first collection edge after.
  final Map<String, ({EnrolRequest q, DateTime at})> pending = {};

  /// §14.6.1 step 4: devices that joined this identity's set and whose
  /// notice the user has not dismissed yet, by DeviceID (hex).
  final Map<String, ({String name, String platform, DateTime at})> joined = {};

  /// New device: the request it laid and the reply key pairs.
  Uint8List? requestId;
  List<({Uint8List pk, Uint8List sk})> reply = const [];

  /// New device: the sealed request as laid — laid again at the holders of
  /// a later copy that counts (`_enrolWaitingCopy`, S457 LG-2). In memory
  /// only, like the running wait it belongs to.
  Uint8List? requestSealed;

  /// New device, while the request waits for the outside pass before it is
  /// sealed (`_enrolRequestSeal`, S459 L3-ENR-1): the copy it was found on
  /// first, then every later copy kept meanwhile (`_enrolWaitingCopy`) — laid
  /// at their holders once sealed. `null` when no seal is pending.
  List<RecoveryBundleContent>? copiesBeforeSeal;
  EnrolAnswerAssembly? assembly;

  /// New device: the newest bundle found (sealed) and when it was laid —
  /// kept for the question without a window and a later explicit recovery.
  Uint8List? found;
  DateTime? foundAt;

  /// New device: when the living device refused the last request (§14.8:
  /// five devices), in ms on the LIVING device's clock (the time its answer
  /// carries, at least the laying time of the bundle the request was laid
  /// on). Only a bundle laid after it brings a new request (S398, B-2).
  int? rejectedAtMs;

  /// Requests answered in this run — a repeat of the same call is dropped.
  final Set<String> answered = {};

  /// The case is settled — enrolled or recovered: never searching again,
  /// even for an identity without contacts.
  bool settled = false;

  /// When the bundle was taken over, and the former fixed neighbours it
  /// named: named first among the holders of the own deposits for 7 days
  /// after it (§13.3.4 "At a rotation").
  DateTime? recoveryTakenAt;
  List<BundleNeighbour> recoveryFormer = const [];

  /// A head of 4.2.8/4.2.9 says a staged recovery was still running
  /// (`recoveryOpen`, D-103 F-1): its Emergency Key Rotation is owed (§13.6,
  /// S449 K-2 a). Kept in the head as `rotationOwed` until the rotation took
  /// place (the old field itself is never written); [rotationOwedStarted]
  /// keeps a re-attach in the same run from starting it twice.
  bool rotationOwed = false;
  bool rotationOwedStarted = false;

  /// §13.3.2 row "lock-out link" (S449 F-KC3): the number of the chain link
  /// from which this identity's keys come from a device outside the previous
  /// set — set by a lock-out from this waiting device (§13.6), taken over
  /// from a sibling's bundle otherwise; 0 = none. Every bundle laid here
  /// names it (`buildRecoveryBundle`); a normal rotation leaves it standing.
  int lockOutLink = 0;

  /// §13.3.2 row "locked-out devices" (S449 E-18/E-19): DeviceID (hex) →
  /// UTC day of its lock-out (§14.4) — entered at the lock-out here, taken
  /// over from a bundle of this identity otherwise; named in every bundle
  /// for 1 year ([kBundleLockedOutDays]).
  final Map<String, int> lockedOut = {};

  /// §13.3.2, §13.3.4: when copies of this identity's bundle were last seen
  /// whose chains fork — shown to the user, nothing taken or deleted.
  DateTime? forkSeenAt;
}

/// Area of the enrolment state in the store of the identity.
///
/// S401 (02.10.2026): until then it lay in a file of its own next to the
/// store (`enrolment.json.enc`, under the same key as the store). It is
/// state of ONE identity like the lock-out transitions and the rotation
/// windows, which have lain in the store since S366 — and it names the
/// devices that asked to be added (owner 02.10.2026: what does not belong
/// into a file goes into the store).
///
/// The head ([kEnrolmentHeadKey]) carries the phase and, on a new device,
/// its request with the reply keys and the bundle it found. **Each held
/// request is a row of its own**, keyed by its request id in hex, written
/// when it is held (§14.4, D-109) and removed when it is handed over. **Each
/// joined-device notice is a row of its own**, keyed `joined:<DeviceID>`
/// (§14.6.1 step 4), removed when the user dismisses it or the device is
/// locked out.
const String kEnrolmentArea = 'enrolment';

/// The ONE row of [kEnrolmentArea] that is neither a held request nor a
/// notice. A request id in hex has 32 characters, so this key meets none.
const String kEnrolmentHeadKey = '_';

/// The name the state had as a file. No writer is left; the name is only
/// asked for by `_stateFileIntoStore`, which empties a file an earlier
/// build of this line left in the profile.
const String _kEnrolmentFile = 'enrolment.json';

/// At most this many requests are held at once per identity (§14.8: 5
/// devices per user).
const int _kEnrolPendingAtMost = 5;

/// Per host: the name of the device last refused at the cap (§14.8).
final Expando<String> _enrolCapRefusedOf = Expando('enrol-cap');

/// Per host: the name of the device last refused because its request is of
/// the earlier form (D-108).
final Expando<String> _enrolOlderRefusedOf = Expando('enrol-older');

/// What an existing device hands over from the storage (§14.6.2): the key
/// state, contacts with their deletion marks, groups, channels, profile,
/// the standing invitations and the device set. NOT: histories, local UI
/// settings, the bundle state (each device lays its own).
const List<String> _kHandoverAreas = [
  IdentityContext.areaKeys,
  IdentityContext.areaRotationChain,
  'contacts',
  'contacts_deleted',
  'groups',
  'channels',
  CleonaService._areaProfile,
  InviteStore.area,
  CleonaService._areaDevices,
];

/// What it hands over from the delivery layer's memory: own post box with
/// its previous generation and day-key seed, every contact's full record
/// (address with chain, `s_AB`, day keys, fixed neighbours, card addresses),
/// the invitations with their waiting requests, the group pairs.
const List<String> _kHandoverMemory = [
  kFileMailbox,
  kFileGroupPairs,
  kFileFirstContact,
];

extension CleonaServiceEnrolment on CleonaService {
  // ── What the interface shows ───────────────────────────────────────────

  EnrolmentView get enrolViewBuild {
    final run = identityRunState;
    List<({String name, DateTime at})> retired;
    try {
      retired = [
        for (final r in _identityMgr.retiredIdentities())
          if (!r.seen) (name: r.name, at: r.at)
      ];
    } on Object {
      retired = const [];
    }
    return EnrolmentView(
        identityRunOpen: run.open,
        identityRunFound: run.found,
        available: true,
        phase: _enrol.phase,
        bundleAt: _enrol.foundAt,
        held: _enrolHeldOfHost,
        joined: _enrolJoinedOfHost,
        refusedAtCap: _enrolCapRefused,
        refusedOlderForm: _enrolOlderRefused,
        forkSeenAt: _enrol.forkSeenAt,
        retired: retired,
        offlineTooLong: recoveryOfflineTooLong,
      );
  }

  // ── At the mailbox ─────────────────────────────────────────────────────

  /// Called by `_recoveryBundleAttach` with the fresh [box]. Decides the
  /// phase (§13.0, D-40), hangs the LAN answer for `value_E` of today on the
  /// node (`enrol_window.dart`) and retries held requests at the collection
  /// edges.
  ///
  /// S449 K-1 b: a request in the own post box reaches [enrolRequestPieceIn]
  /// over the mycelium hook `Mailbox.enrolRequestPiece` — asked before the
  /// piece is fed by its kind byte (`node_post_box.dart` `_fedFor`).
  void _enrolmentAttach(mycelium.Mailbox p, mycelium.BundleBox box,
      Uint8List recoveryKeyI) {
    _enrol.window?.detach();
    _enrol.wait?.detach();
    _enrol.wait = null;
    _enrolmentLoad();
    _enrol.phase = enrolmentStartPhase(
        outPhrase: identity.restoredFromPhrase,
        hasContacts: _contacts.isNotEmpty || _deletedContacts.isNotEmpty,
        saved: _enrol.phase,
        settled: _enrol.settled);
    _enrol.window = mycelium.EnrolWindow(p.node,
        keyFor: (d) => enrolBoxKey(recoveryKeyI, d),
        now: () => recoveryBundleClock(),
        report: _log.info,
        onRequests: _enrolRequestsIn)
      ..attach();
    p.enrolRequestPiece = enrolRequestPieceIn;
    final node = p.node;
    if (!identical(_enrol.edgeNode, node)) {
      _enrol.edgeNode = node;
      // §14.4 (D-109): a request held while a lock-out waited is handed over
      // at the first collection edge after it — an edge that runs anyway,
      // no clock (§5.4).
      node.addCollectEdge((_, _) {
        if (!identical(myceliumMailbox?.node, node)) return;
        _enrolHeldRetry();
      });
    }
    _enrolmentApply(p, box);
    // A staged recovery of 4.2.8/4.2.9 still running at the update: its
    // rotation follows now, once (§13.6, K-2 a) — after the attach, not in
    // its stack.
    if (_enrol.rotationOwed &&
        !_enrol.rotationOwedStarted &&
        !enrolmentHolds(_enrol.phase)) {
      _enrol.rotationOwedStarted = true;
      unawaited(Future(_recoveryOwedRotate));
    }
    _log.info('Enrolment (§13.0): phase ${_enrol.phase.name}'
        '${_enrol.pending.isEmpty ? "" : ", ${_enrol.pending.length} request(s) held"}');
  }

  /// Puts the phase into effect at the node and the bundle box.
  void _enrolmentApply(mycelium.Mailbox p, mycelium.BundleBox box) {
    final held = enrolmentHolds(_enrol.phase);
    p.node.postHold(p.identity, held);
    box.readOnly = held;
    // §13.0: "the fresh install searches and waits" — also while it waits
    // for the handover, so that a lock-out takes the copy that counts
    // (§13.3.2, S418; `enrolRecover`). Nothing is laid while it seeks.
    box.seeking = _enrol.phase == EnrolmentPhase.searching ||
        _enrol.phase == EnrolmentPhase.waiting ||
        _enrol.phase == EnrolmentPhase.noWindow ||
        _enrol.phase == EnrolmentPhase.rejected ||
        _enrol.phase == EnrolmentPhase.recovering;
    if (_enrol.phase == EnrolmentPhase.waiting && _enrol.wait == null) {
      _enrolWaitAttach(p);
    }
    _distressAttach(p); // §13.2.2 point 3: recovering without a bundle
  }

  // ── The existing device ────────────────────────────────────────────────

  /// Requests from the LAN call (`enrol_window.dart`, [from] the caller) or
  /// handed in by a test: each is opened under this identity's words and
  /// taken ([_enrolRequestTake]). Completes when every one is decided.
  Future<void> _enrolRequestsIn(List<Uint8List> sealed, CardAddress? from) async {
    if (_enrolEnded) return;
    final rk = _enrolRecoveryKey();
    if (rk == null) return;
    _enrolHeldRetry();
    for (final s in sealed) {
      final q = openEnrolRequest(rk, s);
      if (q == null) {
        _log.warn('Enrolment: a piece under value_E does not open as a '
            'request of these words — dropped');
        continue;
      }
      await _enrolRequestTake(q, lan: from != null);
    }
  }

  /// S449 K-1 b — the app side of the mycelium hook `enrolRequestPiece`: a
  /// piece under this identity's own day value (or a previous one during the
  /// 7 days after a key change, §8.2, S459 L10-11) that did not open as post is
  /// offered here before it is parked. `true` when it is an enrolment request
  /// of these words (it is then consumed and taken); `false` otherwise, and
  /// mycelium goes on with it as before. A device that waits for its own
  /// handover takes no request.
  bool enrolRequestPieceIn(Uint8List piece) {
    if (_enrolEnded) return false;
    final rk = _enrolRecoveryKey();
    if (rk == null) return false;
    final q = openEnrolRequest(rk, piece);
    if (q == null) return false;
    _enrolHeldRetry();
    unawaited(_enrolRequestTake(q, lan: false));
    return true;
  }

  /// One opened request (§14.6.1 step 2): dropped when it is this device's
  /// own, already taken in this run, or this device itself waits for a
  /// handover; else decided at once ([_enrolAdmit]).
  Future<void> _enrolRequestTake(EnrolRequest q, {required bool lan}) async {
    if (_enrolEnded || enrolmentHolds(_enrol.phase)) return;
    final id = q.requestIdHex;
    if (q.deviceIdHex == _localDeviceId || _enrol.pending.containsKey(id)) {
      return;
    }
    if (!_enrol.answered.add(id)) return;
    _log.info('Enrolment: request of "${q.deviceName}" (${q.platform}, '
        'device ${q.deviceIdHex.substring(0, 8)}) received'
        '${lan ? " (LAN call)" : " (post box)"}');
    await _enrolAdmit(q);
  }

  /// The decision WITHOUT the user (§14.6.1 step 2, S449 E-10/E-12 way a):
  ///
  ///  * the device is already in this identity's set → nothing again;
  ///  * a request of the earlier form → refused (D-108): the device could
  ///    not countersign (§14.5), does not know Type 16 and would be cut off
  ///    at the first key change; both devices say so;
  ///  * a lock-out waits for its quorum → HELD (§14.4, D-109): the set does
  ///    not grow meanwhile; handed over at the first collection edge after;
  ///  * a device that would make the user's devices more than
  ///    [kDeviceCapPerUser] → refused (§14.8); both devices say so;
  ///  * else → handed over ([_enrolHandOver]).
  ///
  /// Requests of one device for several identities are one addition: once
  /// one identity added it, the device counts already (D-99, D-106).
  Future<void> _enrolAdmit(EnrolRequest q) async {
    if (_enrolEnded) return;
    final device = q.deviceIdHex;
    if (_devices.containsKey(device)) {
      _log.info('Enrolment: "${q.deviceName}" is in the set already — '
          'nothing handed over again');
      return;
    }
    // S449 K-C2 (§13.3.4, §14.6.1, D-107 note "rotating the keys from
    // outside the set is a lock-out"): a request can still lie after the
    // device that placed it locked this one out from the waiting device —
    // taken, it would make that device a sibling and this one would never
    // see itself locked out. So the reading question of the renewal comes
    // first; locked out, nothing is admitted (the identity is deleted by the
    // check, `_recoveryLockedOut`). Bundle copies do not carry the time of
    // their rotation, so a sibling cannot be judged afterwards by when it
    // joined (report S449-BAU-PC §8.7).
    final box = recoveryBox;
    if (box != null && await box.lockedOutBeforeAdmission()) {
      _log.event('Enrolment: "${q.deviceName}" NOT admitted — a bundle '
          'continues the keys of this device: it was locked out (§13.3.4)');
      return;
    }
    // The reading took a while: meanwhile another path (a lock-out naming
    // this device, Type 17, a recovery elsewhere) may have wiped the
    // identity and detached the box — then nothing is admitted.
    if (_enrolEnded) {
      _log.info('Enrolment: "${q.deviceName}" NOT admitted — this identity '
          'was deleted on this device meanwhile (§14.4)');
      return;
    }
    if (_devices.containsKey(device)) return;
    if (!q.namesSigningKeys) {
      _enrolOlderRefused = q.deviceName;
      _log.event('Enrolment: "${q.deviceName}" REFUSED — request of the '
          'earlier form (no device signing keys), the device must be updated '
          'first (D-108)');
      await _enrolRefuse(q);
      return;
    }
    if (coSignLockOutPendingOnHost) {
      final id = q.requestIdHex;
      if (_enrol.pending.length < _kEnrolPendingAtMost) {
        _enrol.pending[id] = (q: q, at: DateTime.now());
        _enrolPendingSave(id);
      }
      _log.event('Enrolment: "${q.deviceName}" HELD — a lock-out waits for '
          'its quorum and the device set does not grow meanwhile (§14.4, '
          'D-109); handed over at the first collection edge after it');
      onStateChanged?.call();
      return;
    }
    final known = _enrolApproved.contains(device) ||
        _enrolHostServices.any((s) => s._devices.containsKey(device));
    final count = _enrolUserDeviceCount;
    if (!known && count >= kDeviceCapPerUser) {
      _enrolCapRefused = q.deviceName;
      _log.event('Enrolment: "${q.deviceName}" REFUSED — the user has $count '
          'device(s), at most $kDeviceCapPerUser (§14.8)');
      await _enrolRefuse(q);
      return;
    }
    _enrolCapRefused = null;
    // The device counts for every identity of this host from here on — also
    // for a request of it that arrives later, until it is locked out (D-99).
    if (!_enrolApproved.contains(device)) _enrolApprovedSet(device, true);
    await _enrolHandOver(q);
  }

  /// Tells the new device that it was refused; the answer carries the time
  /// on this device's clock — the clock of the bundles (S398, B-2).
  Future<void> _enrolRefuse(EnrolRequest q) async {
    final placed = await _enrolAnswer(q, EnrolAnswerType.rejected,
        enrolRejectionBody(recoveryBundleClock().millisecondsSinceEpoch));
    _log.info('Enrolment: refusal to "${q.deviceName}" — $placed');
    onStateChanged?.call();
  }

  /// §14.4, §14.7 Type 17, §21.5.2: this identity was wiped on this device
  /// (locked out, deleted from another own device, retired) — `_disposed`
  /// is set by the wipe (`_leaveEveryEdge`), the store is closed for good
  /// (`storeRetired`). A wiped identity takes no request and builds no
  /// handover; its box is detached, so the reading before an admission no
  /// longer stands in the way (S459 test run: handover built on the
  /// retired store → unhandled `StateError`, exit 255).
  bool get _enrolEnded => _disposed || identity.storeRetired;

  /// §14.4 (D-109): the held requests once no lock-out waits any more — at a
  /// collection edge or when a further request arrives.
  void _enrolHeldRetry() {
    if (_enrolEnded) return;
    if (_enrol.pending.isEmpty || coSignLockOutPendingOnHost) return;
    final held = [for (final e in _enrol.pending.values) e.q];
    _enrol.pending.clear();
    for (final q in held) {
      _enrolPendingSave(q.requestIdHex);
    }
    _log.info('Enrolment: no lock-out waits any more — ${held.length} held '
        'request(s) decided now');
    for (final q in held) {
      unawaited(_enrolAdmit(q));
    }
    onStateChanged?.call();
  }

  /// The held requests of every identity of this host, one entry per new
  /// device: the requests of one device for several identities carry the
  /// same DeviceID (§4.1, D-104) and are one addition.
  List<EnrolmentRequestView> get _enrolHeldOfHost {
    final seen = <String>{};
    final out = <EnrolmentRequestView>[];
    for (final s in _enrolHostServices) {
      for (final e in s._enrol.pending.entries) {
        if (!seen.add(e.value.q.deviceIdHex)) continue;
        out.add(EnrolmentRequestView(
          requestIdHex: e.key,
          deviceName: e.value.q.deviceName,
          platform: e.value.q.platform,
          deviceIdHex: e.value.q.deviceIdHex,
          receivedAt: e.value.at,
        ));
      }
    }
    return out;
  }

  /// §14.6.1 step 4: the joined-device notices of every identity of this
  /// host, one per device, oldest first — only for a device still in the
  /// set of that identity (a device locked out meanwhile shows none).
  List<EnrolmentJoinedView> get _enrolJoinedOfHost {
    final seen = <String>{};
    final out = <EnrolmentJoinedView>[];
    for (final s in _enrolHostServices) {
      for (final e in s._enrol.joined.entries) {
        if (!s._devices.containsKey(e.key) || !seen.add(e.key)) continue;
        out.add(EnrolmentJoinedView(
          deviceIdHex: e.key,
          deviceName: e.value.name,
          platform: e.value.platform,
          joinedAt: e.value.at,
        ));
      }
    }
    out.sort((a, b) => a.joinedAt.compareTo(b.joinedAt));
    return out;
  }

  /// §14.6.1 step 4, §14.7 Type 9: device [deviceIdHex] joined this
  /// identity's set — by this device's handover or by a Type 9 of another
  /// own device. The notice stays until the user dismisses it.
  void _enrolJoinedNote(String deviceIdHex, String name, String platform) {
    if (deviceIdHex == _localDeviceId ||
        _enrol.joined.containsKey(deviceIdHex)) {
      return;
    }
    final at = DateTime.now();
    _enrol.joined[deviceIdHex] = (name: name, platform: platform, at: at);
    try {
      store.putEntry(kEnrolmentArea, '$_kEnrolJoinedPrefix$deviceIdHex', {
        'name': name,
        'platform': platform,
        'at': at.millisecondsSinceEpoch,
      });
    } catch (e) {
      _log.warn('Enrolment: joined-device notice not written ($e)');
    }
    _log.event('Enrolment: new device "$name" ($platform, device '
        '${deviceIdHex.substring(0, 8)}) has joined — shown with "Lock out"');
    _enrolHostViewChanged();
  }

  /// The joined-device notices are ONE view over every identity of this host
  /// ([_enrolJoinedOfHost]); the interface reloads only on events of the
  /// identity it shows (`ipc_client.dart` `_handleEvent`). A change in any
  /// identity is therefore reported through every identity of the host.
  void _enrolHostViewChanged() {
    for (final s in _enrolHostServices) {
      s.onStateChanged?.call();
    }
  }

  void _enrolJoinedDrop(String deviceIdHex) {
    if (_enrol.joined.remove(deviceIdHex) == null) return;
    try {
      store.removeEntry(kEnrolmentArea, '$_kEnrolJoinedPrefix$deviceIdHex');
    } catch (e) {
      _log.warn('Enrolment: joined-device notice not removed ($e)');
    }
  }

  /// The user dismissed the notice of device [deviceIdHex] — on this device,
  /// for every identity at once (§14.6.1 step 4). `false` when none showed.
  bool enrolJoinedSeen(String deviceIdHex) {
    var any = false;
    for (final s in _enrolHostServices) {
      if (s._enrol.joined.containsKey(deviceIdHex)) {
        s._enrolJoinedDrop(deviceIdHex);
        any = true;
      }
    }
    if (any) onStateChanged?.call();
    return any;
  }

  List<CleonaService> get _enrolHostServices {
    final p = myceliumMailbox;
    return p == null ? [this] : servicesOnHost(p.host, this);
  }

  /// How many devices the user has (§14.8, D-99): every device of every set
  /// of this host, each once, this device included. Two records are one
  /// device when they share the DeviceID or the node identifier of the device
  /// (D-106, `deviceRecordKeys`) — the device keys differ per identity.
  int get _enrolUserDeviceCount {
    final groups = <Set<String>>[];
    for (final s in _enrolHostServices) {
      for (final r in s._devices.values) {
        final keys = deviceRecordKeys(r);
        final hit = groups.where((g) => g.any(keys.contains)).toList();
        for (final g in hit) {
          keys.addAll(g);
          groups.remove(g);
        }
        groups.add(keys);
      }
    }
    return groups.length;
  }

  /// Test-only: sealed requests as the LAN call brings them
  /// ([_enrolRequestsIn]) — opened under this identity's words and decided;
  /// completes when every one is decided (the handover placed).
  @visibleForTesting
  Future<void> enrolRequestsInForTesting(List<Uint8List> sealed) =>
      _enrolRequestsIn(sealed, null);

  /// The devices this host added (their DeviceIDs, the device database —
  /// D-106: no longer a device key, which differs per identity); empty when
  /// it is not readable. A device in it counts already for the cap of §14.8
  /// when it asks for a further identity (D-99).
  Set<String> get _enrolApproved {
    try {
      return _identityMgr.enrolApproved();
    } on Object catch (e) {
      _log.warn('Enrolment: approved devices not readable — $e');
      return const {};
    }
  }

  void _enrolApprovedSet(String deviceIdHex, bool approved) {
    try {
      _identityMgr.enrolApprovedSet(deviceIdHex, approved);
    } on Object catch (e) {
      _log.warn('Enrolment: approval not ${approved ? "kept" : "removed"} — $e');
    }
  }

  /// A device left the set by a lock-out: it no longer counts (D-99), and
  /// its joined-device notice goes.
  void enrolApprovalEnd(DeviceRecord? removed) {
    if (removed == null) return;
    _enrolApprovedSet(removed.deviceId, false);
    _enrolJoinedDrop(removed.deviceId);
    _enrolHostViewChanged(); // the notice may have come from this identity
  }

  /// The device refused at the cap (§14.8), its name, for the interface —
  /// until the next addition.
  String? get _enrolCapRefused => _enrolCapRefusedOf[_enrolHostKey];
  set _enrolCapRefused(String? v) => _enrolCapRefusedOf[_enrolHostKey] = v;

  /// The device refused for a request of the earlier form (D-108).
  String? get _enrolOlderRefused => _enrolOlderRefusedOf[_enrolHostKey];
  set _enrolOlderRefused(String? v) => _enrolOlderRefusedOf[_enrolHostKey] = v;
  Object get _enrolHostKey => myceliumMailbox?.host ?? this;

  /// §14.6.1 steps 3–5 for ONE request of this identity, without the user.
  Future<void> _enrolHandOver(EnrolRequest q) async {
    if (_enrolEnded) return;
    // The new device joins the set BEFORE the handover is built: the
    // device list it receives already names it.
    final now = DateTime.now();
    _devices[q.deviceIdHex] = DeviceRecord(
      deviceId: q.deviceIdHex,
      deviceName: q.deviceName,
      platform: q.platform,
      firstSeen: now,
      lastSeen: now,
      deviceKemHex: bytesToHex(q.deviceX25519Pk),
      // §14.9.1 (S414): every device public key the request names; the node
      // identifier follows from the Ed25519 key (§4.4.2). A request of the
      // earlier form names no signing keys — the entry then has none.
      deviceMlKemHex: bytesToHex(q.deviceMlKemPk),
      deviceSigEd25519Hex:
          q.namesSigningKeys ? bytesToHex(q.deviceEd25519Pk!) : null,
      deviceSigMlDsaHex:
          q.namesSigningKeys ? bytesToHex(q.deviceMlDsaPk!) : null,
      deviceNodeIdHex: q.namesSigningKeys
          ? bytesToHex(HdWallet.computeDeviceNodeId(q.deviceEd25519Pk!))
          : null,
      // §14.6.3 "directly on the LAN while both devices are present, like
      // §14.6.1 step 4" (S425 N5-00W08-1): until its first own-line deposit
      // names where it is (§14.7, `_ownWhereFrom` replaces this), the new
      // device is where its request said — the addresses the handover goes
      // to directly and the holders it asks. Without them the initial
      // reconciliation header went to the post box although both devices
      // stood in the same LAN.
      whereSegmentHex: bytesToHex(mycelium.ownWhereWire(
          [for (final a in q.addresses) CardAddress(a.ip, a.port)])),
      whereNeighboursHex: bytesToHex(mycelium.ownWhereWire(
          [for (final h in q.holders) CardAddress(h.ip, h.port)])),
    );
    _saveDevices();
    final addedId = _ownLineDeviceId(q.deviceIdHex);
    if (addedId != null) _ownWhereHand(addedId, _devices[q.deviceIdHex]!);
    await _enrolPrekeyNoticeFirst(); // §14.3 "Capability", before the handover
    if (_enrolEnded) return; // wiped meanwhile (§14.4): no handover is built
    final body = enrolBodyOf(_enrolHandoverBuild());
    final placed = await _enrolAnswer(q, EnrolAnswerType.handover, body);
    _enrolAnnounce(q);
    _notifyDevicesChanged();
    // §14.6.1 step 4, §14.5 path 2: the grown set to the contacts. The
    // announcement proves only a set whose device signing keys this node
    // holds; it names itself in the log when it stays silent.
    _announceDeviceSetToContacts(occasion: 'Device enrolled');
    // §14.6.1 step 5, §14.6.3 (S422): the initial reconciliation follows the
    // handover — header now, the newest messages on the new device's fetch.
    reconcileBegin(q.deviceIdHex);
    _log.event('Enrolment: "${q.deviceName}" ADDED without the user\'s act '
        '(§14.6.1 step 2) — ${body.length} B handed over ($placed), Type 9 to '
        'the other own devices');
    // §14.6.1 step 4: this device shows the addition too.
    _enrolJoinedNote(q.deviceIdHex, q.deviceName, q.platform);
  }

  /// §14.6.2 — what the seed does not give. The histories stay (§14.6.3:
  /// a full reconciliation is the user's decision).
  Map<String, dynamic> _enrolHandoverBuild() {
    final areas = <String, dynamic>{};
    for (final a in _kHandoverAreas) {
      areas[a] = store.loadArea(a);
    }
    final memory = <String, String>{};
    final d = mailboxDetailsFor(this);
    final enc = FileEncryption(baseDir: d.directory.path, key: d.key);
    for (final name in _kHandoverMemory) {
      final bytes = enc.readBinaryFile('${d.directory.path}/$name');
      if (bytes != null) memory[name] = base64Encode(bytes);
    }
    // §14.6.2 "shared settings" (A-1, D-71, D-72): the values of Type 8 with
    // the time of each change. A key of its own next to `areas`: the
    // transcription language shares its record with the model size and the
    // retention, which stay per device. A v4.2.3 device reads only `v`,
    // `areas` and `memory` and passes over it
    // (`398a6e40:lib/core/service/cleona_service_enrolment.dart:620-645`).
    // §14.6.2, §14.3 "At enrolment" (U-0 P9a, U-37): the own one-time
    // prekeys still kept, with the round — a key of its own as well; 4.2.8
    // and 4.2.9 pass over it (`ea993eeb2`, same function).
    final prekeys = myceliumMailbox?.prekeys.prekeyHandoverOut();
    return {
      'v': 1,
      'areas': areas,
      'memory': memory,
      'shared': _sharedSnapshot(),
      'prekeys': ?prekeys,
      // §14.6.2 "display name" (S469 ZG-3): it lies in the list of
      // identities, not in a storage area. The new device took the name
      // typed on its setup screen; the identity's name comes from here.
      // 4.2.8-4.2.10 read `v`, `areas`, `memory`, `shared` (and `prekeys`)
      // and pass over this key — such a new device keeps its typed name.
      'displayName': displayName,
    };
  }

  /// §14.3 "Capability" (D-155, U-0 P9a): the identity shows bit 32 only
  /// while every own device has sent a Type 15, and the device about to be
  /// handed over has sent none — it may be of an earlier 4.2 version, which
  /// never does. Its record is in the set already, so the bit is off; BEFORE
  /// the handover leaves, every peer that holds a batch of this identity
  /// gets the notice without it and discards what it holds
  /// (`_capabilityNoticeFirst`, once per peer and value — nothing goes where
  /// the notice without the bit went before). Peers holding no batch get it
  /// before their next delivery, as always (§16.2.5).
  Future<void> _enrolPrekeyNoticeFirst() async {
    final p = myceliumMailbox;
    if (p == null) return;
    _skPrekeysOwn(p); // no batch is issued from here on that the bit backs
    const both = kCapPrekeys | kCapAckDisplay;
    if (_skOwnCaps & both == both) return;
    final now = DateTime.now();
    final holders = {
      for (final pair in p.prekeys.store.pairs())
        if (p.prekeys.recordOf(pair, now)?.own.isNotEmpty ?? false) pair,
      // The same for bit 2048 (§9.2): the peers that may still acknowledge a
      // sending of this identity with the display mark, which an own device
      // of 4.2.8–4.2.10 does not read.
      for (final k in p.contacts)
        if (_capabilitySentShows(
                mycelium.identifierFrom(k.address), kCapAckDisplay) &&
            p.historyFor(k.address).openOutbounds.isNotEmpty)
          mycelium.identifierFrom(k.address),
    };
    if (holders.isEmpty) return;
    // The handover (a twin-sync to the new own device) is the delivery the
    // notice goes before.
    await Future.wait([
      for (final h in holders)
        _capabilityNoticeFirst(
            hexToBytes(h), proto.MessageType.MT_TWIN_SYNC, null)
    ]);
    _log.info('§14.3: ${holders.length} peer(s) holding a batch of this '
        'identity or an open sending told before the handover — bits $_skOwnCaps');
  }

  /// Sends the answer to the new device: directly to its addresses while
  /// both are present, the unacknowledged rest in the post box under its
  /// reply value of today, named first at the holders it asks (§8.2).
  /// Returns a line for the log.
  Future<String> _enrolAnswer(
      EnrolRequest q, EnrolAnswerType type, Uint8List body) async {
    final p = myceliumMailbox;
    if (p == null) return 'no mailbox';
    final pieces = sealEnrolAnswer(
        requestId: q.requestId,
        type: type,
        body: body,
        x25519Pk: q.deviceX25519Pk,
        mlKemPk: q.deviceMlKemPk);
    final age = utcDay(recoveryBundleClock()) -
        utcDay(DateTime.fromMillisecondsSinceEpoch(q.atMs, isUtc: true));
    final i = age < 0 ? 0 : (age >= q.replyPks.length ? q.replyPks.length - 1 : age);
    final value = dayValue(q.replyPks[i]);
    var rest = pieces;
    for (final a in q.addresses) {
      if (rest.isEmpty) break;
      rest = await p.node.enrolDirect(CardAddress(a.ip, a.port), value, rest);
    }
    final named = [for (final h in q.holders) CardAddress(h.ip, h.port)];
    var boxed = 0;
    for (final piece in rest) {
      final (done, _) = await p.node.depositNamed(piece, value, named,
          way: const BoxWay.own('enrolment'));
      if (done) boxed++;
    }
    return '${pieces.length - rest.length} of ${pieces.length} piece(s) '
        'directly, $boxed in the post box';
  }

  /// Type 9 (§14.7): the new device to every OTHER own device — the new one
  /// learns the set from the handover.
  void _enrolAnnounce(EnrolRequest q) {
    final added = _devices[q.deviceIdHex];
    if (added == null) return;
    for (final other in _devices.values) {
      if (other.isThisDevice || other.deviceId == q.deviceIdHex) continue;
      _enrolAnnounceTo(added, other.deviceId);
    }
  }

  /// Type 9 (§14.7) of the set's device [r] to own device [toHex] alone.
  /// `false` when [toHex] is no DeviceID (§14.1).
  bool _enrolAnnounceTo(DeviceRecord r, String toHex) {
    final to = _ownLineDeviceId(toHex);
    final id = _ownLineDeviceId(r.deviceId);
    if (to == null || id == null) return false;
    final now = Int64(DateTime.now().millisecondsSinceEpoch);
    final record = proto.DeviceRecord()
      ..deviceId = id
      ..deviceName = r.deviceName
      ..platform = CleonaService._platformToProto(r.platform)
      ..firstSeen = now
      ..lastSeen = now;
    CleonaService._deviceKeysToProto(r, record);
    _sendTwinSync(proto.TwinSyncType.DEVICE_ANNOUNCE,
        Uint8List.fromList(record.writeToBuffer()),
        targetDeviceId: to);
    return true;
  }

  /// §14.9.3, §14.7 Type 9 (S449 N-18): own device [fromHex] returned after
  /// more than 7 days and named its set ([theirSet], DeviceIDs in hex) in its
  /// Type 15 "back" (§14.3 "Return"). Every device this set holds and its set
  /// lacks gets its Type 9 to [fromHex] — an addition made while it was off
  /// reaches it. Nothing is sent when the sets agree. Returns how many.
  int _enrolAnswerSetLack(List<String> theirSet, String fromHex) {
    final theirs = {for (final d in theirSet) d.toLowerCase()};
    final from = fromHex.toLowerCase();
    var sent = 0;
    for (final r in _devices.values) {
      final id = r.deviceId.toLowerCase();
      if (r.isThisDevice || id == from || theirs.contains(id)) continue;
      if (_enrolAnnounceTo(r, fromHex)) sent++;
    }
    if (sent > 0) {
      _log.info('Enrolment (§14.9.3): device ${fromHex.substring(0, 8)} came '
          'back without $sent device(s) of this set — their Type 9 sent to it');
    }
    return sent;
  }

  /// Test-only: the answer to a Type 15 "back" whose set is [theirSet]
  /// ([_enrolAnswerSetLack]); how many Type 9 went to [fromHex].
  @visibleForTesting
  int enrolSetLackForTesting(List<String> theirSet, String fromHex) =>
      _enrolAnswerSetLack(theirSet, fromHex);

  // ── The fresh install ──────────────────────────────────────────────────

  /// §13.3.2: the holders answer one after the other — [best] replaces the
  /// copy found so far only when it counts more (further along the rotation
  /// chain, among the same keys newer); copies whose chains fork are shown
  /// and none is kept. `true`: kept.
  bool _enrolFoundKeep(RecoveryBundleContent best, Uint8List sealed) {
    final before = _enrol.found;
    final held = before == null ? null : openRecoveryBundle(before);
    if (held != null) {
      switch (keyPathOrder(bundleKeyPath(held), bundleKeyPath(best))) {
        case KeyPathOrder.fork:
          _recoveryForkSeen('the copy found before and a new one');
          return false;
        case KeyPathOrder.behind:
          return false;
        case KeyPathOrder.same:
        case KeyPathOrder.unknown:
          if (best.depositedAtMs < held.depositedAtMs) return false;
        case KeyPathOrder.ahead:
          break;
      }
    }
    _enrol.found = sealed;
    _enrol.foundAt = DateTime.fromMillisecondsSinceEpoch(best.depositedAtMs);
    return true;
  }

  /// §13.0 (S449, run `/var/tmp/s449-pcpd2`
  /// smoke_recovery_public_channel_owner 2.2): the waiting device "searches
  /// and waits" — a copy found while it waits that counts more than the one
  /// held is kept for a lock-out (§13.3.2: the copy furthest along the
  /// chain, among the same keys the newest). §14.6.1 step 1 lays the request
  /// "with the holders the bundle names", and the bundle is the copy that
  /// counts: the same sealed request is laid at the holders this copy names
  /// too, where it does not lie yet (S457 LG-2: the first copy found was
  /// that of a device locked out since, whose fixed neighbours no living
  /// device asks). No second LAN call; only on such a find, never on a clock.
  void _enrolWaitingCopy(RecoveryBundleContent best, Uint8List sealed) {
    if (!_enrolFoundKeep(best, sealed)) return;
    _enrolmentSave();
    final laid = _enrol.requestSealed;
    final wait = _enrol.wait;
    final pending = _enrol.copiesBeforeSeal;
    if (pending != null) {
      pending.add(best); // laid at its holders once sealed (L3-ENR-1)
    } else if (laid != null && wait != null) {
      unawaited(wait.requestAgain(laid,
          daySeed: Uint8List.fromList(best.ed25519SecretKey.sublist(0, 32)),
          named: [
            for (final n in best.ownNeighbours) CardAddress(n.ip, n.port)
          ]));
    }
    _log.info('Enrolment (§13.3.2): while waiting a copy of '
        '${_enrol.foundAt!.toUtc().toIso8601String()} found — kept for a '
        'lock-out; the request goes to the holders it names too '
        '(§14.6.1 step 1)');
    onStateChanged?.call();
  }

  /// A bundle was found while this install searches (§13.0, §14.6.1): of
  /// format 7 or later it asks to be added ([enrolmentAfterBundle]); of an
  /// earlier format it places nothing — the other device must be updated
  /// first. Nothing from the bundle is taken into use — only its format, its
  /// laying time and the fixed neighbours to lay the request at. Which copy
  /// counts: [_enrolFoundKeep].
  void _enrolBundleFound(RecoveryBundleContent best, Uint8List sealed) {
    final p = myceliumMailbox;
    if (p == null) return;
    if (!_enrolFoundKeep(best, sealed)) return;
    final next = enrolmentAfterBundle(best.formatRead,
        bundleAtMs: best.depositedAtMs, rejectedAtMs: _enrol.rejectedAtMs);
    if (next == EnrolmentPhase.waiting) {
      _enrolRequestLay(p, best);
    } else {
      _enrol.phase = next;
    }
    final box = recoveryBox;
    if (box != null) _enrolmentApply(p, box);
    _enrolmentSave();
    final String what;
    if (next == EnrolmentPhase.waiting) {
      what = 'format ${best.formatRead}: request laid, waiting for the '
          'handover of the first living device';
    } else if (next == EnrolmentPhase.rejected) {
      what = 'laid before the refusal of '
          '${DateTime.fromMillisecondsSinceEpoch(_enrol.rejectedAtMs!).toUtc().toIso8601String()} '
          '(living device\'s clock) — no new request';
    } else {
      what = 'format ${best.formatRead} of an earlier 4.2 version: no '
          'request — the other device must be updated first, or the user '
          'locks it out (§14.6.1 "Within 4.2")';
    }
    _log.event('Enrolment (§13.0): bundle of '
        '${_enrol.foundAt!.toUtc().toIso8601String()} found — $what');
    onStateChanged?.call();
  }

  void _enrolRequestLay(mycelium.Mailbox p, RecoveryBundleContent best) {
    final rk = _enrolRecoveryKey();
    final kem = identity.deviceKeys?.kem;
    final sig = identity.deviceKeys?.sig;
    if (rk == null || kem == null || sig == null) {
      _log.error('Enrolment: no request — ${rk == null ? "no recovery key" : "no device KEM keys"}');
      return;
    }
    final na = SodiumFFI();
    _enrol.requestId = na.randomBytes(16);
    _enrol.reply = [
      for (var i = 0; i < kEnrolReplyKeys; i++)
        (() {
          final k = na.generateEd25519KeyPair();
          return (pk: k.publicKey, sk: k.secretKey);
        })()
    ];
    _enrol.assembly = null;
    _enrol.phase = EnrolmentPhase.waiting;
    _enrolWaitAttach(p);
    final wait = _enrol.wait;
    if (wait == null) return;
    _enrol.copiesBeforeSeal = [best];
    unawaited(_enrolRequestSeal(p, wait));
  }

  /// §14.6.1 step 3 "directly while both are present": the request names
  /// the addresses the living device sends the handover to. The own public
  /// address (§7.3) is learned in the outside pass of the edge
  /// (`NodeOutside.publicAddressPass`); sealed before that part of the pass
  /// ended, the request named only interface addresses — private ones that a
  /// device outside the segment discards (§7.2), so the handover went to the
  /// post box alone (S459 lab run 3, 00z.07, L3-ENR-1). No clock (§5.4): it
  /// waits for the pass of the running edge, which ends with or without an
  /// address. The copies kept meanwhile ([EnrolmentRuntime.copiesBeforeSeal])
  /// get the request at their holders as `_enrolWaitingCopy` does.
  Future<void> _enrolRequestSeal(
      mycelium.Mailbox p, mycelium.EnrolWait wait) async {
    final waited = Stopwatch()..start();
    await p.node.publicAddressPass;
    final copies = _enrol.copiesBeforeSeal;
    _enrol.copiesBeforeSeal = null;
    // The wait may have ended meanwhile (a handover, a lock-out, a new wait).
    if (copies == null ||
        !identical(_enrol.wait, wait) ||
        _enrol.phase != EnrolmentPhase.waiting) {
      return;
    }
    final rk = _enrolRecoveryKey();
    final kem = identity.deviceKeys?.kem;
    final sig = identity.deviceKeys?.sig;
    final id = _enrol.requestId;
    if (rk == null || kem == null || sig == null || id == null) {
      _log.error('Enrolment: no request — the keys went while the outside '
          'pass ran');
      return;
    }
    final now = recoveryBundleClock();
    BundleNeighbour held(CardAddress c) => (ip: c.address, port: c.port);
    final named = cardOwnAddresses(p.node).take(4).toList();
    // S459 L3-ENR-1 measurement: whether the request names the address seen
    // from outside, and how long it waited for the pass.
    _log.info('enrolment: request sealed after ${waited.elapsedMilliseconds} '
        'ms of the outside pass — ${named.length} address(es), '
        '${p.node.publicAddress == null ? "no" : "with the"} own public '
        'address (§14.6.1 step 3, §7.3)');
    final q = EnrolRequest(
      requestId: id,
      deviceId: hexToBytes(_localDeviceId),
      deviceName: _devices[_localDeviceId]?.deviceName ??
          localDeviceName(CleonaService._detectPlatform()),
      platform: CleonaService._detectPlatform(),
      deviceX25519Pk: kem.x25519PublicKey,
      deviceMlKemPk: kem.mlKemPublicKey,
      // §14.6.1 step 2, §14.9.1 (S414): the device signing keys too.
      deviceEd25519Pk: sig.ed25519PublicKey,
      deviceMlDsaPk: sig.mlDsaPublicKey,
      replyPks: [for (final r in _enrol.reply) r.pk],
      addresses: [for (final c in named) held(c)],
      holders: [
        for (final n in p.node.collectNeighbours.take(3))
          (ip: Uint8List.fromList(n.$1.rawAddress), port: n.$2)
      ],
      atMs: now.millisecondsSinceEpoch,
    );
    final sealed = sealEnrolRequest(rk, q);
    final valueE = dayValue(enrolBoxKey(rk, utcDay(now)).pk);
    _enrol.requestSealed = sealed;
    // `request` notes its holders before its first await, so a later copy
    // lays only where the request does not lie yet (`EnrolWait._laidAt`).
    unawaited(_enrolRequestPlace(wait, sealed, valueE, copies.first));
    for (final later in copies.skip(1)) {
      unawaited(wait.requestAgain(sealed,
          daySeed: Uint8List.fromList(later.ed25519SecretKey.sublist(0, 32)),
          named: [
            for (final n in later.ownNeighbours) CardAddress(n.ip, n.port)
          ]));
    }
  }

  /// S449 K-1 b, §14.6.1 step 1: places the sealed request [sealed] in the
  /// identity's own post box under today's day value of the keys [best]
  /// carries (its day seed = the first 32 B of the bundle's Ed25519 secret
  /// key, as `PostBox.daySeed`), named first at the fixed neighbours the
  /// bundle names — where a living device collects anyway, no question of
  /// its own — and calls it on the LAN under [valueE].
  Future<int> _enrolRequestPlace(mycelium.EnrolWait wait, Uint8List sealed,
      Uint8List valueE, RecoveryBundleContent best) {
    final named = [
      for (final n in best.ownNeighbours) CardAddress(n.ip, n.port)
    ];
    final daySeed = Uint8List.fromList(best.ed25519SecretKey.sublist(0, 32));
    return wait.request(sealed, valueE, daySeed: daySeed, named: named);
  }

  void _enrolWaitAttach(mycelium.Mailbox p) {
    if (_enrol.reply.isEmpty) {
      // A restart lost nothing but the running wait: the pairs are in the
      // head of the stored state. Without them the request cannot be
      // answered — search on.
      _enrol.phase = EnrolmentPhase.searching;
      return;
    }
    _enrol.wait?.detach();
    _enrol.wait = mycelium.EnrolWait(p.node,
        pairs: _enrol.reply,
        now: () => recoveryBundleClock(),
        report: _log.info,
        onPieces: _enrolPiecesIn)
      ..attach();
  }

  /// Pieces under the reply values: opened with the device KEM keys and put
  /// together; a complete answer is taken.
  void _enrolPiecesIn(List<Uint8List> pieces) {
    final kem = identity.deviceKeys?.kem;
    final id = _enrol.requestId;
    if (kem == null || id == null || _enrol.phase != EnrolmentPhase.waiting) {
      return;
    }
    final a = _enrol.assembly ??= EnrolAnswerAssembly(id);
    for (final piece in pieces) {
      final opened =
          openEnrolAnswer(piece, kem.x25519PrivateKey, kem.mlKemPrivateKey);
      if (opened == null) continue;
      final done = a.add(opened);
      if (done == null) continue;
      if (done.type == EnrolAnswerType.rejected) {
        _enrolRejected(done.body);
      } else {
        _enrolTakeOver(done.body);
      }
      return;
    }
    _log.info('Enrolment: answer ${a.have} of ${a.count ?? "?"} piece(s)');
  }

  /// The living device refused the request (§14.8: the user has five
  /// devices; a 4.2.10 request is never of the earlier form, D-108). The
  /// interface says so; a request is laid again from a bundle laid after it.
  void _enrolRejected(Uint8List body) {
    _enrol.wait?.detach();
    _enrol.wait = null;
    _enrol.phase = EnrolmentPhase.rejected;
    _enrol.assembly = null;
    // S398, B-2: from now on only a bundle laid after the refusal brings a
    // new request. Both candidates are on the living device's clock: the
    // time the answer carries, and — as the floor — when the bundle this
    // request was laid on was laid (a refusal is never older than that).
    var at = enrolRejectionAt(body);
    final laidOn = _enrol.foundAt?.millisecondsSinceEpoch;
    if (laidOn != null && (at == null || laidOn > at)) at = laidOn;
    final before = _enrol.rejectedAtMs;
    if (at != null && (before == null || at > before)) _enrol.rejectedAtMs = at;
    final p = myceliumMailbox;
    final box = recoveryBox;
    if (p != null && box != null) _enrolmentApply(p, box);
    _enrolmentSave();
    _log.event('Enrolment: the living device REFUSED the request (at most '
        '$kDeviceCapPerUser devices, §14.8) — a new request from a bundle laid '
        'after it');
    onStateChanged?.call();
  }

  /// §14.6.2: the handover is taken over — key state, storage areas and
  /// the delivery layer's memory written, then read back; the mailbox is
  /// opened anew from its files. Refused (named) when it does not continue
  /// this identity.
  void _enrolTakeOver(Uint8List body) {
    final j = enrolBodyRead(body);
    final p = myceliumMailbox;
    if (j == null || j['v'] != 1 || p == null) {
      _log.error('Enrolment: handover unreadable — not taken over');
      return;
    }
    final areas = (j['areas'] as Map).cast<String, dynamic>();
    Map<String, Map<String, dynamic>> area(String n) => {
          for (final e in ((areas[n] as Map?) ?? const {}).entries)
            e.key as String: (e.value as Map).cast<String, dynamic>()
        };
    final keys = area(IdentityContext.areaKeys)[IdentityContext.keyKeys];
    // S422 (§14.4): a device locked out before and added again (the words
    // entered anew, S449) is no longer the locked-out device — its note
    // goes, so later deletions note their indices as usual again.
    try {
      _identityMgr.lockedOutSelfClear();
    } on Object catch (e) {
      _log.warn('Enrolment: lock-out note not cleared — $e');
    }
    if (keys == null || !_enrolContinues(keys, area(IdentityContext.areaRotationChain))) {
      _log.error('Enrolment: the handed-over keys do not continue this '
          'identity (§4.5.4) — NOT taken over');
      return;
    }
    // This device's own record: the handed-over set names it when the
    // sender added it first (enrolment, §14.7 Type 23); kept either way.
    final ownRecord = _devices[_localDeviceId];
    // 1. the delivery layer's memory, under THIS device's mailbox key.
    final d = mailboxDetailsFor(this);
    final enc = FileEncryption(baseDir: d.directory.path, key: d.key);
    final memory = (j['memory'] as Map).cast<String, dynamic>();
    for (final e in memory.entries) {
      if (!_kHandoverMemory.contains(e.key)) continue;
      enc.writeBinaryFile(
          '${d.directory.path}/${e.key}', base64Decode(e.value as String));
    }
    // 2. the storage areas; this device stays this device in the set.
    for (final n in _kHandoverAreas) {
      if (n == IdentityContext.areaKeys ||
          n == IdentityContext.areaRotationChain) {
        continue;
      }
      final rows = area(n);
      if (n == CleonaService._areaDevices) {
        for (final r in rows.values) {
          r['isThisDevice'] = r['deviceId'] == _localDeviceId;
        }
      }
      store.replaceArea(n, rows);
    }
    // §14.6.2, §14.3 "At enrolment" (U-0 P9a, U-37): the own one-time
    // prekeys with the round, into this identity's store — before the
    // mailbox opens anew from it. A handover of 4.2.8/4.2.9 carries none.
    p.prekeys.prekeyHandoverIn(j['prekeys']);
    identity.keysTakeOver(keys, area(IdentityContext.areaRotationChain));
    // 3. read back what the service keeps in memory.
    _contacts.clear();
    _deletedContacts.clear();
    _loadContacts();
    _groups.clear();
    _loadGroups();
    _channels.clear();
    _loadChannels();
    // What a chat loads by itself is this device's own choice (§9.4): the
    // former switch of the handing device (4.2.10 or older) is not taken
    // over, as in Type 6 and Type 22.
    if (_groups.values.any((g) => g.formerImagesOff)) {
      for (final g in _groups.values) {
        g.formerImagesOff = false;
      }
      _saveGroups();
    }
    if (_channels.values.any((c) => c.formerImagesOff)) {
      for (final c in _channels.values) {
        c.formerImagesOff = false;
      }
      _saveChannels();
    }
    _loadProfilePicture();
    _loadProfileDescription();
    _loadProfileUpdateState();
    // §14.6.2 "display name" (S469 ZG-3): the identity's name instead of
    // the one typed on this device's setup screen — written to the list of
    // identities as Type 7 does (§14.7). Neither the contacts nor the other
    // own devices get an update: they carry this name already. A handover
    // of 4.2.8-4.2.10 carries none; the typed name stays.
    final handedName = j['displayName'];
    if (handedName is String &&
        handedName.trim().isNotEmpty &&
        handedName != displayName) {
      displayName = handedName;
      try {
        _persistDisplayName(handedName);
        _log.info('Enrolment: display name taken over from the handover '
            '(§14.6.2)');
      } on Object catch (e) {
        // The rest of the takeover does not hang on the list of identities.
        _log.warn('Enrolment: display name from the handover not written to '
            'the list of identities — $e');
      }
    }
    _devices.clear();
    _loadDevices();
    if (ownRecord != null && !_devices.containsKey(_localDeviceId)) {
      _devices[_localDeviceId] = ownRecord;
      _saveDevices();
    }
    _inviteLedgerCached = null;
    // §14.6.2 "shared settings" — after the contacts, whose "allow calls"
    // they carry with its time. A v4.2.3 device hands over none.
    final shared = j['shared'];
    if (shared is Map) {
      _sharedApply(shared.cast<String, dynamic>(), from: 'the handover');
    }
    // 4. an ordinary own device from here on.
    _enrol.wait?.detach();
    _enrol.wait = null;
    _enrol.phase = EnrolmentPhase.none;
    _enrol.found = null;
    _enrol.rejectedAtMs = null;
    _enrol.requestId = null;
    _enrol.requestSealed = null;
    _enrol.copiesBeforeSeal = null;
    _enrol.reply = const [];
    _enrol.settled = true;
    identity.restoredFromPhrase = false;
    _enrolmentSave();
    final host = p.host;
    myceliumDetach();
    final fresh = host.reopen(p, mailboxDetailsFor(this));
    myceliumAttach(fresh);
    // §8.2 "once when a device has taken over an enrolment handover" (S459
    // L3-ENR-2): the round of `Host.register` in `reopen` ran before
    // `myceliumAttach` set the own line (§14.7) and asked no device value —
    // the mirrors laid for this device since its addition waited for the
    // next edge. Asked now, once, with the own line set; no clock (§5.4).
    _log.info('Enrolment: own line set after the takeover — the values of '
        'this identity asked once more, the device values with them (§8.2, '
        '§14.7)');
    unawaited(fresh.node.collectFrom(fresh.node.collectNeighbours,
        only: fresh.identity));
    _sendTwinAnnounce(withKeys: true);
    _log.event('Enrolment: handover taken over (§14.6.2) — '
        '${_contacts.length} contact(s), ${_groups.length} group(s), '
        '${_devices.length} own device(s); an ordinary own device now');
    onStateChanged?.call();
  }

  /// Whether a handed-over key row continues THIS identity: without a
  /// rotation the words' own signing key, after one a chain from this
  /// UserID to the row's keys (§4.5.4, D-33).
  bool _enrolContinues(
      Map<String, dynamic> keys, Map<String, Map<String, dynamic>> chain) {
    try {
      final ed = hexToBytes(keys['ed25519_pk'] as String);
      final dsa = hexToBytes(keys['ml_dsa_pk'] as String);
      if (chain.isEmpty) {
        return constantTimeEquals(ed, identity.ed25519PublicKey) &&
            constantTimeEquals(dsa, identity.mlDsaPublicKey);
      }
      final links = [
        for (final i in (chain.keys.map(int.parse).toList()..sort()))
          StoredRotationLink.fromJson(chain['$i']!)
      ];
      return RotationChain.fromStored(links)
          .holds(identity.userId, ChainKeys(ed, dsa));
    } on Object catch (e) {
      _log.warn('Enrolment: key row not checkable — $e');
      return false;
    }
  }

  /// "Lock out my other devices" on the waiting device (§14.6.1 "Locking out
  /// from the waiting device", §13.0): the user's explicit choice, the one
  /// way a previous device ends from here. Nothing ends one before it.
  ///
  /// With a bundle found (§13.6, S449 K-2 a) the bundle is taken over
  /// (§13.2.1) and the Emergency Key Rotation of §4.5.4 follows at once
  /// ([RecoveryEndOps._recoveryLockOutRotate]): a previous device that finds
  /// the bundle of the new keys deletes its identities (§13.3.4). An identity
  /// that may not rotate here (no founding key from the seed, §4.5.4) is not
  /// taken over at all (`false`) — a takeover without the lock-out would
  /// collect the post of a device that still lives.
  ///
  /// Without a bundle (§13.2.2) the choice performs an Emergency Key
  /// Rotation first, with N = 1 and without the previous day values: a
  /// previous device that never rotated holds the same keys and day values,
  /// and its post stays where it lies. If the rotation does not take place,
  /// the choice is refused (`false`, the phase is unchanged) — recovering on
  /// the words' keys would collect and delete that device's post.
  Future<bool> enrolRecover() async {
    if (!enrolmentHolds(_enrol.phase)) return false;
    final p = myceliumMailbox;
    final box = recoveryBox;
    if (p == null || box == null) return false;
    if (_enrol.found != null &&
        identity.foundingEd25519SecretKeyDerived == null) {
      _log.error('Enrolment: lock-out from the waiting device REFUSED — the '
          'founding secret key of this identity cannot be derived from the '
          'seed here, so the rotation of §13.6 cannot follow the takeover '
          '(§4.5.4); nothing is taken over');
      return false;
    }
    if (_enrol.found == null) {
      if (!await emergencyKeyRotation(askPreviousDayValues: false)) {
        _log.warn('Enrolment: recovery WITHOUT a bundle refused — the '
            'Emergency Key Rotation of §13.2.2 did not take place');
        return false;
      }
      // The rotation awaited: the phase may have changed meanwhile.
      if (!enrolmentHolds(_enrol.phase) || myceliumMailbox != p) return false;
    } else if (box.seeking) {
      // §13.3.2 (S418, owner A, 09.11.2026): the copy held so far came from
      // the holders that answered first; of several copies the one furthest
      // along the rotation chain wins over ALL holders. A holder of an old
      // copy (the device's first fixed neighbour keeps it 7 days) can answer
      // before the holders of the newer one — taking it over at once ran the
      // fresh deposit and, without contacts to wait for, the Emergency Key
      // Rotation on the OLD keys, a fork against the real chain. So before
      // the choice is applied, every collection holder is asked once and
      // has answered (`seek`, §8.2: two quiet periods at the latest); each
      // piece passes `_enrolBundleFound`, which keeps the best copy.
      await box.seek();
      if (!enrolmentHolds(_enrol.phase) || myceliumMailbox != p) return false;
    }
    _enrol.wait?.detach();
    _enrol.wait = null;
    _enrol.phase = EnrolmentPhase.recovering;
    _enrolmentApply(p, box);
    _enrolmentSave();
    _log.event('Enrolment: the user chose to LOCK OUT the other devices '
        '(§14.6.1) — ${_enrol.found != null ? "the bundle is taken over and the keys rotate at once (§13.6)" : "recovery without a bundle (§13.2.2)"}; '
        'own post is collected from now on');
    final found = _enrol.found;
    if (found != null) {
      _recoveryBundleFound([found]);
    } else {
      unawaited(p.node.collect());
    }
    onStateChanged?.call();
    return true;
  }

  /// The recovery case ended with a bundle taken over (§13.3, E7): the
  /// identity is released and the case is settled.
  void _enrolRecoverySettled() {
    if (_enrol.phase == EnrolmentPhase.none && _enrol.settled) return;
    _enrol.phase = EnrolmentPhase.none;
    _enrol.settled = true;
    _enrol.found = null;
    final p = myceliumMailbox;
    if (p != null) p.node.postHold(p.identity, false);
    recoveryBox?.readOnly = false;
    _enrolmentSave();
  }

  // ── The state in the store ─────────────────────────────────────────────

  Uint8List? _enrolRecoveryKey() {
    final seed = identity.masterSeed;
    final index = identity.hdIndex;
    return seed == null || index == null ? null : recoveryKey(seed, index);
  }

  /// Reads the state from the store. THE ONE READER: the view of the
  /// interface ([enrolViewBuild]), the phase at start and the waiting
  /// requests all come from here. No place asks for a file.
  void _enrolmentLoad() {
    _stateFileIntoStore(
        '$profileDir/$_kEnrolmentFile', kEnrolmentArea, _enrolRowsOfFile);
    final Map<String, Map<String, dynamic>> rows;
    try {
      rows = store.loadArea(kEnrolmentArea);
    } catch (e) {
      _log.warn('Enrolment: state not readable ($e) — starts empty');
      return;
    }
    final j = rows.remove(kEnrolmentHeadKey);
    final rk = _enrolRecoveryKey();
    _enrol.pending.clear();
    _enrol.joined.clear();
    for (final e in rows.entries) {
      if (e.key.startsWith(_kEnrolJoinedPrefix)) {
        final at = e.value['at'];
        if (at is! int) continue;
        _enrol.joined[e.key.substring(_kEnrolJoinedPrefix.length)] = (
          name: e.value['name'] as String? ?? '',
          platform: e.value['platform'] as String? ?? '',
          at: DateTime.fromMillisecondsSinceEpoch(at),
        );
        continue;
      }
      try {
        final q = rk == null
            ? null
            : EnrolRequest.read(base64Decode(e.value['q'] as String));
        if (q == null) continue;
        _enrol.pending[q.requestIdHex] = (
          q: q,
          at: DateTime.fromMillisecondsSinceEpoch(e.value['at'] as int)
        );
      } catch (err) {
        _log.warn('Enrolment: waiting request ${e.key} not readable '
            '($err) — skipped');
      }
    }
    if (j == null) return;
    _enrol.settled = j['settled'] as bool? ?? false;
    _enrol.phase = EnrolmentPhase.values.firstWhere(
        (x) => x.name == j['phase'], orElse: () => EnrolmentPhase.none);
    // CLAUDE.md "Linien" (4.2.8/4.2.9 stay readable): `recoveryOpen` of a
    // head written by those versions — a staged recovery still running
    // (D-103 F-1). This build no longer has the stage: its rotation is owed
    // and follows at the first attach (§13.6, K-2 a). The old field is read
    // only; until the rotation took place the head carries this build's own
    // `rotationOwed`, so that a save or a restart in between loses nothing.
    _enrol.rotationOwed =
        j['recoveryOpen'] == true || j['rotationOwed'] == true;
    // `windowUntil`/`windowFrom` of a head written before S449 are no longer
    // read: there is no window (S449 E-10/E-12).
    final rid = j['requestId'] as String?;
    _enrol.requestId = rid == null ? null : base64Decode(rid);
    _enrol.reply = [
      for (final s in (j['reply'] as List? ?? const []))
        (() {
          final sk = base64Decode(s as String);
          return (pk: Uint8List.fromList(sk.sublist(32)), sk: sk);
        })()
    ];
    final found = j['found'] as String?;
    _enrol.found = found == null ? null : base64Decode(found);
    final at = j['foundAt'] as int?;
    _enrol.foundAt = at == null ? null : DateTime.fromMillisecondsSinceEpoch(at);
    _enrol.rejectedAtMs = j['rejectedAtMs'] as int?;
    final taken = j['recoveryTakenAt'] as int?;
    _enrol.recoveryTakenAt =
        taken == null ? null : DateTime.fromMillisecondsSinceEpoch(taken);
    _enrol.recoveryFormer = <BundleNeighbour>[
      for (final n in (j['recoveryFormer'] as List? ?? const []))
        if (n is List && n.length == 2)
          (ip: base64Decode(n[0] as String), port: n[1] as int)
    ];
    final fork = j['forkSeenAt'] as int?;
    _enrol.forkSeenAt =
        fork == null ? null : DateTime.fromMillisecondsSinceEpoch(fork);
    _enrol.lockOutLink = j['lockOutLink'] as int? ?? 0;
    _enrol.lockedOut.clear();
    final locked = j['lockedOut'];
    if (locked is Map) {
      for (final e in locked.entries) {
        if (e.key is String && e.value is int) {
          _enrol.lockedOut[e.key as String] = e.value as int;
        }
      }
    }
  }

  /// Writes the head: the phase, and on a new device its request with the
  /// reply keys and the bundle it found. The held requests and the joined
  /// notices are NOT in it — each has its own row ([_enrolPendingSave],
  /// [_enrolJoinedNote]).
  void _enrolmentSave() {
    try {
      store.putEntry(kEnrolmentArea, kEnrolmentHeadKey, {
        'phase': _enrol.phase.name,
        'settled': _enrol.settled,
        if (_enrol.requestId != null) 'requestId': base64Encode(_enrol.requestId!),
        'reply': [for (final r in _enrol.reply) base64Encode(r.sk)],
        if (_enrol.found != null) 'found': base64Encode(_enrol.found!),
        'foundAt': _enrol.foundAt?.millisecondsSinceEpoch,
        'rejectedAtMs': _enrol.rejectedAtMs,
        // §13.3.4 "At a rotation": the takeover and the former fixed
        // neighbours the bundle named.
        // §13.6, K-2 a: the rotation of a staged recovery of 4.2.8/4.2.9
        // is still owed — kept until it took place.
        if (_enrol.rotationOwed) 'rotationOwed': true,
        'recoveryTakenAt': _enrol.recoveryTakenAt?.millisecondsSinceEpoch,
        'recoveryFormer': [
          for (final n in _enrol.recoveryFormer) [base64Encode(n.ip), n.port]
        ],
        'forkSeenAt': _enrol.forkSeenAt?.millisecondsSinceEpoch,
        // §13.3.2 "lock-out link" (S449 F-KC3).
        if (_enrol.lockOutLink > 0) 'lockOutLink': _enrol.lockOutLink,
        // §13.3.2 "locked-out devices" (S449 E-18/E-19).
        if (_enrol.lockedOut.isNotEmpty) 'lockedOut': _enrol.lockedOut,
      });
    } catch (e) {
      _log.warn('Enrolment: state not written ($e)');
    }
  }

  /// Writes EXACTLY ONE held request — or removes its row if it is no
  /// longer held. Nothing here writes the whole set from memory, so a
  /// failed load can never empty the area.
  void _enrolPendingSave(String requestIdHex) {
    try {
      final e = _enrol.pending[requestIdHex];
      if (e == null) {
        store.removeEntry(kEnrolmentArea, requestIdHex);
      } else {
        store.putEntry(kEnrolmentArea, requestIdHex, {
          'q': base64Encode(e.q.encode()),
          'at': e.at.millisecondsSinceEpoch,
        });
      }
    } catch (err) {
      _log.warn('Enrolment: waiting request $requestIdHex not written '
          '($err)');
    }
  }

  /// The rows of the area from the content of the former state file (the
  /// head's fields plus `pending: [{q, at}, …]`).
  Map<String, Map<String, dynamic>> _enrolRowsOfFile(Map<String, dynamic> j) {
    final head = Map<String, dynamic>.of(j)..remove('pending');
    final rows = <String, Map<String, dynamic>>{kEnrolmentHeadKey: head};
    for (final e in (j['pending'] as List? ?? const [])) {
      try {
        final q = EnrolRequest.read(base64Decode(e['q'] as String));
        if (q == null) continue;
        rows[q.requestIdHex] = {'q': e['q'] as String, 'at': e['at'] as int};
      } catch (err) {
        _log.warn('Enrolment: a waiting request of the left-over file is '
            'not readable ($err) — skipped');
      }
    }
    return rows;
  }
}
