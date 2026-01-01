// Locking out from a device that holds the words (V4.2 §13.6, §13.3.4,
// §14.6.1 "Locking out from the waiting device"; S449 E-9/E-10/E-12 K-2 a).
//
//   * THE LOCKING DEVICE takes the bundle over (§13.2.1) when its user chose
//     "lock out my other devices" (`enrolRecover`), and performs the
//     Emergency Key Rotation of §4.5.4 with N = 1 at once
//     ([RecoveryEndOps._recoveryLockOutRotate]) — there is no running stage,
//     no completion by the user and no reminder. The rotation places the
//     bundle of the new keys at once (§13.3.4 "At a rotation"). Without a
//     bundle the rotation took place at the choice (§13.2.2, `enrolRecover`).
//   * A PREVIOUS DEVICE reads, before it renews its bundle, the values of
//     the days since its own last placement (`BundleBox.retiredBy`) — and
//     once at its start and at every network change, that day included
//     (owner S449 E-14: it learns the lock-out as soon as it is online,
//     `BundleBox.lockReadDue`). A
//     bundle whose keys continue its own along the rotation chain means, for
//     a device that holds no other own device: a device that was not yet in
//     its set has locked it out. It deletes every identity on itself as a
//     lock-out does (§14.4, Type 11: `_lockedOutSelf`, the note of a
//     lock-out for the interface). So does a device whose own keys lie
//     before the bundle's lock-out link (§13.3.2, S449 F-KC3), siblings or
//     not. A bundle whose chain forks from its own keys is only shown.
//     Otherwise a device with siblings deletes nothing (D-107):
//     the newer keys are a sibling's key change, whose key package (Type 16)
//     it collects; without one it says it was offline too long (§14.6.3).
//
// No timer, no packet of its own (rule 5): the rotation happens at the
// takeover, the check at the renewal that is due anyway and at the edges
// start and network change (§8.2) — one question each.

part of 'cleona_service.dart';

/// How long after a takeover the former fixed neighbours are named among the
/// holders of the own deposits (§13.3.4 "At a rotation": 7 days — the
/// retention of a post-box entry, §8.2).
const Duration kRecoveryFormerNamedFor = kAtMostAge;

/// Per service: [RecoveryEndOps.recoveryOfflineTooLong] (memory only — after
/// a restart the next renewal finds the same and says it again).
final Expando<bool> _recoveryOfflineTooLongOf = Expando('offline-too-long');

extension RecoveryEndOps on CleonaService {
  // ── The locking device: takeover and rotation at once (§13.6) ───────────

  /// Called at the takeover of a bundle (`_recoveryBundleFound`), which only
  /// the user's lock-out from the waiting device starts (§14.6.1): the
  /// Emergency Key Rotation follows at once (S449 K-2 a). [restored]: the
  /// contacts restored from the bundle; [former]: the fixed neighbours the
  /// bundle named — named first at the deposits of the next 7 days
  /// ([_recoveryAlsoNamed]), the rotation's deposit included.
  ///
  /// If the rotation does not take place (named in the log), the bundle just
  /// taken over is placed again as it is — the holder deleted it on the
  /// receipt (E5-a), and a lapsed bundle would restore nothing.
  Future<void> _recoveryLockOutRotate(
      mycelium.BundleBox box, int restored, List<BundleNeighbour> former) async {
    _enrol.recoveryTakenAt = recoveryBundleClock();
    _enrol.recoveryFormer = List.of(former);
    _enrolmentSave();
    _log.info('Lock-out (§13.6): bundle taken over with $restored restored '
        'contact(s) — the Emergency Key Rotation follows at once');
    _recoveryPartsPin();
    final before = _recoveryLockOutLinkSet();
    if (!await emergencyKeyRotation()) {
      _recoveryLockOutLinkUndo(before);
      _log.error('Lock-out (§13.6): the Emergency Key Rotation did NOT take '
          'place — the previous devices are NOT locked out; the bundle taken '
          'over is placed again unchanged');
      unawaited(box.deposit());
      onStateChanged?.call();
      return;
    }
    _recoveryLockOutLinkCheck();
    _log.event('Lock-out (§13.6): keys renewed at the takeover — every '
        'previous device that finds the new bundle deletes its identities '
        '(§13.3.4)');
    onStateChanged?.call();
  }

  /// CLAUDE.md "Linien": a head of 4.2.8/4.2.9 named a staged recovery still
  /// running (`recoveryOpen`, D-103 F-1) — the bundle was taken over, the
  /// rotation that ends it never came. This build has no stage, so the
  /// rotation follows at the first attach (`_enrolmentAttach`), once per run
  /// (§13.6, K-2 a). Until it took place the head carries `rotationOwed`
  /// (saved here at once, so that any later save keeps it); done, the head
  /// is saved without it. Not done (named in the log), the next start tries
  /// again.
  Future<void> _recoveryOwedRotate() async {
    _enrolmentSave();
    _log.warn('Lock-out (§13.6): a staged recovery of an earlier version '
        'was still running — its Emergency Key Rotation follows now');
    _recoveryPartsPin();
    final before = _recoveryLockOutLinkSet();
    if (!await emergencyKeyRotation()) {
      _recoveryLockOutLinkUndo(before);
      _log.error('Lock-out (§13.6): the owed Emergency Key Rotation did NOT '
          'take place — the previous devices are NOT locked out; the next '
          'start tries again');
      return;
    }
    _recoveryLockOutLinkCheck();
    _enrol.rotationOwed = false;
    _enrolmentSave();
    _log.event('Lock-out (§13.6): the owed rotation took place — every '
        'previous device that finds the new bundle deletes its identities '
        '(§13.3.4)');
    onStateChanged?.call();
  }

  /// §13.3.2 row "lock-out link", §13.6 (S449 F-KC3, owner E-17): the
  /// rotation of a lock-out from the waiting device adds ONE link to the
  /// chain, and the bundle it places at once (§13.3.4 "At a rotation") names
  /// that link — so the number is set before the rotation. Returns the
  /// previous value for [_recoveryLockOutLinkUndo].
  int _recoveryLockOutLinkSet() {
    final before = _enrol.lockOutLink;
    _enrol.lockOutLink = identity.rotationChain.length + 1;
    _enrolmentSave();
    return before;
  }

  /// The rotation did not take place: the keys are unchanged, so is the link.
  void _recoveryLockOutLinkUndo(int before) {
    _enrol.lockOutLink = before;
    _enrolmentSave();
  }

  /// After the rotation: the link must be the newest one of the chain. If
  /// not (named in the log), it is set to it and the next placement carries
  /// it.
  void _recoveryLockOutLinkCheck() {
    final n = identity.rotationChain.length;
    if (_enrol.lockOutLink == n) {
      _log.info('Lock-out (§13.3.2): the bundle names link $n as its '
          'lock-out link');
      return;
    }
    _log.warn('Lock-out (§13.3.2): lock-out link ${_enrol.lockOutLink} '
        'expected, the chain has $n link(s) — set to $n');
    _enrol.lockOutLink = n;
    _enrolmentSave();
  }

  // ── The list of locked-out devices (§13.3.2, S449 E-18/E-19) ───────────

  /// Whether the UTC day [day] lies within the year an entry is kept.
  bool _recoveryLockedOutCurrent(int day) =>
      bundleDayOf(recoveryBundleClock()) - day < kBundleLockedOutDays;

  /// §14.4: the lock-out of [deviceIdHex] took effect here — entered with
  /// today's UTC day; the bundle the rotation lays at once names it
  /// (§13.3.4 "At a rotation"), every later one for 1 year.
  void _recoveryLockedOutEnter(String deviceIdHex) {
    if (deviceIdHex.length != kBundleDeviceIdBytes * 2) return;
    _enrol.lockedOut[deviceIdHex] = bundleDayOf(recoveryBundleClock());
    _enrolmentSave();
    _log.info('Lock-out (§13.3.2): device ${deviceIdHex.substring(0, 8)} '
        'named as locked out in the bundles of the next year');
  }

  /// The entries a bundle laid now names: those of the last year (older
  /// ones are dropped from the head as well).
  List<BundleLockedOut> _recoveryLockedOutNamed() {
    final before = _enrol.lockedOut.length;
    _enrol.lockedOut.removeWhere((_, day) => !_recoveryLockedOutCurrent(day));
    if (_enrol.lockedOut.length != before) _enrolmentSave();
    return [
      for (final e in _enrol.lockedOut.entries)
        (deviceId: hexToBytes(e.key), day: e.value)
    ];
  }

  /// §13.2.1, §13.6 (S449 K-2 a, run `/var/tmp/s449-pcpd2`
  /// smoke_recovery_bundle_mycelium 4g/5a): a restored pair still waiting
  /// for its anchor forms `K_AB` and its codes with the own renewal part the
  /// bundle names. Where the bundle names only its NUMBER, the part follows
  /// from the taken-over renewal root (`_renewalPartsWaiting`, D-161). The
  /// rotation that follows the takeover replaces that root — the part would
  /// no longer follow, and the codes the contact still writes under would no
  /// longer be this device's. So the part is fixed into the waiting row
  /// BEFORE the rotation; the anchor hangs it on as it stood
  /// (`_renewalRestore`).
  void _recoveryPartsPin() {
    final root = identity.renewalRoot;
    final p = myceliumMailbox;
    if (root == null || p == null) return;
    var pinned = 0;
    for (final MapEntry(key: hex, value: w)
        in p.recoveryPairsWaiting.entries) {
      final r = _renewalsWaiting[hex];
      if (r == null ||
          r.ownNumber == 0 ||
          r.ownPart != null ||
          r.ownNumber != identity.renewalRootNumber) {
        continue;
      }
      _renewalWait(
          hex,
          BundleRenewal(
            ownNumber: r.ownNumber,
            ownPart: renewalPart(root, identity.foundingEd25519Pk, w.foundingPk),
            peer: r.peer,
            switching: r.switching,
            previousOwn: r.previousOwn,
          ));
      if (_recoveryAnchors.containsKey(hex)) {
        _recoveryAnchorSave(hex);
      } else {
        _recoveryCoMemberSave(hex);
      }
      pinned++;
    }
    if (pinned > 0) {
      _log.info('Lock-out (§13.6): the own renewal part of $pinned waiting '
          'pair(s) fixed before the rotation replaces its root (§4.3, D-161)');
    }
  }

  /// The user dismissed the notice of identities an earlier version removed
  /// here because a recovery elsewhere retired them (4.2.8/4.2.9, D-103) —
  /// marked as read in the device database, nothing sent. `false`: not
  /// writable.
  bool enrolRetiredSeen() {
    try {
      _identityMgr.retiredIdentitiesSeen();
    } on Object catch (e) {
      _log.warn('Recovery (§13.3.4): notice not marked as read — $e');
      return false;
    }
    onStateChanged?.call();
    return true;
  }

  /// §13.3.4: the former fixed neighbours, named first at a deposit for
  /// [kRecoveryFormerNamedFor] after the takeover — decided at the deposit,
  /// no clock.
  List<CardAddress> _recoveryAlsoNamed() {
    final at = _enrol.recoveryTakenAt;
    if (at == null || _enrol.recoveryFormer.isEmpty) return const [];
    if (recoveryBundleClock().difference(at) >= kRecoveryFormerNamedFor) {
      return const [];
    }
    return [for (final n in _enrol.recoveryFormer) CardAddress(n.ip, n.port)];
  }

  /// §13.3.2, §13.3.4: copies whose chains fork were seen — kept for the
  /// interface, nothing taken or deleted.
  void _recoveryForkSeen(String where) {
    _enrol.forkSeenAt = recoveryBundleClock();
    _enrolmentSave();
    _log.warn('Rescue bundle (§13.3.2): copies whose rotation chains FORK — '
        '$where; none is taken, nothing is deleted; another install of '
        'these words runs with other keys (§4.5.4)');
    onStateChanged?.call();
  }

  // ── A previous device: locked out by a device holding the words ────────

  /// The key path of this identity: founding key to current key.
  List<Uint8List> get _ownKeyPath => keyPathOf(identity.ed25519PublicKey, [
        for (final l in identity.rotationChain)
          (oldPk: l.oldEd25519Pk, newPk: l.newEd25519Pk)
      ]);

  /// What the question before a renewal found (`BundleBox.retiredBy`).
  ///
  /// A bundle of this identity that continues its keys along the rotation
  /// chain means, for a device that is the only one of its set: a device
  /// that was not yet in its set locked it out (§13.3.4, §14.6.1) — every
  /// identity on this device is deleted as a lock-out does
  /// ([_recoveryLockedOut]).
  ///
  /// For a device whose set names other own devices it means a key change one
  /// of them made, and that device's key package (§14.7 Type 16) lies under
  /// this device's value: D-107 — a device regards itself as locked out
  /// only when it is explicitly locked out, never at a key change in which it
  /// stays in the set. It is `behind`: it lays no bundle of its old keys over
  /// the newer one and deletes nothing. Still behind once its own collection
  /// round has ended ([afterRound]), it did not find its package — §14.6.3:
  /// it was off too long and must be enrolled again; the interface says so
  /// ([recoveryOfflineTooLong]), and still nothing is deleted.
  mycelium.BundleFinding _recoveryRetiredBy(
      List<Uint8List> found, bool afterRound) {
    final own = _ownKeyPath;
    final ownLinks = identity.rotationChain.length;
    final index = identity.hdIndex;
    RecoveryBundleContent? newer;
    var fork = false;
    // §13.3.2 "lock-out link" (S449 F-KC3): the highest one named by a
    // bundle that continues or equals the own keys — a sibling enrolled
    // after the lock-out may lay its bundle without it, the locking device
    // renews its own every 3 days.
    var lockOut = 0;
    // §13.3.2 "locked-out devices" (S449 E-18/E-19): the bundle of this
    // identity that names THIS device, and the entries to keep.
    final me = _localDeviceId;
    RecoveryBundleContent? namesMe;
    final named = <String, int>{};
    for (final s in found) {
      final c = openRecoveryBundle(s);
      if (c == null || !c.active || c.identityIndex != index) continue;
      final order = keyPathOrder(own, bundleKeyPath(c));
      final continues =
          order == KeyPathOrder.ahead || order == KeyPathOrder.same;
      if (continues &&
          c.lockOutLink <= c.rotationChain.length &&
          c.lockOutLink > lockOut) {
        lockOut = c.lockOutLink;
      }
      if (continues) {
        for (final e in c.lockedOutDevices) {
          if (!_recoveryLockedOutCurrent(e.day)) continue;
          final hex = bytesToHex(e.deviceId);
          if (hex == me) {
            namesMe = c;
          } else if ((named[hex] ?? -1) < e.day) {
            named[hex] = e.day;
          }
        }
      }
      switch (order) {
        case KeyPathOrder.ahead:
          if (newer == null || c.depositedAtMs > newer.depositedAtMs) {
            newer = c;
          }
        case KeyPathOrder.fork:
          fork = true;
        case KeyPathOrder.same:
        case KeyPathOrder.behind:
        case KeyPathOrder.unknown:
          break;
      }
    }
    // A link at or below the own keys: this device is past it (a sibling of
    // the locking device) — it keeps the number and names it in its own
    // bundles; a normal rotation leaves it standing (§13.3.2).
    if (lockOut > _enrol.lockOutLink && lockOut <= ownLinks) {
      _enrol.lockOutLink = lockOut;
      _enrolmentSave();
      _log.info('Recovery (§13.3.2): lock-out link $lockOut taken over from '
          'a bundle of this identity');
    }
    // The entries of other devices: kept and named on (a sibling of the
    // locking device), the newer day per device.
    var adopted = 0;
    for (final MapEntry(key: hex, value: day) in named.entries) {
      if ((_enrol.lockedOut[hex] ?? -1) >= day) continue;
      _enrol.lockedOut[hex] = day;
      adopted++;
    }
    if (adopted > 0) {
      _enrolmentSave();
      _log.info('Recovery (§13.3.2): $adopted locked-out device(s) taken '
          'over from a bundle of this identity');
    }
    final named0 = namesMe;
    if (named0 != null) {
      // §13.3.4 (S449 E-19): the bundle names this device as locked out —
      // it deletes, however long it was off and whatever other own devices
      // it holds.
      unawaited(Future(() => _recoveryLockedOut(named0, deviceNamed: true)));
      return mycelium.BundleFinding.retired;
    }
    if (newer == null) {
      if (fork) _recoveryForkSeen('a bundle forks from the own keys');
      return mycelium.BundleFinding.none;
    }
    if (lockOut > ownLinks) {
      // §13.3.4 (N-KC3-2): the own keys lie before the lock-out link — a
      // waiting device locked this one out (§13.6); it deletes, its other
      // own devices notwithstanding.
      final by = newer;
      unawaited(Future(() => _recoveryLockedOut(by,
          lockOutLink: lockOut, ownLinks: ownLinks)));
      return mycelium.BundleFinding.retired;
    }
    if (_devices.values.any((d) => !d.isThisDevice)) {
      if (!afterRound) {
        _log.info('Recovery (§13.3.4): a bundle of '
            '${DateTime.fromMillisecondsSinceEpoch(newer.depositedAtMs).toUtc().toIso8601String()} '
            'continues these keys (${newer.rotationChain.length} link(s)) — '
            'another own device changed them; its key package (§14.7 '
            'Type 16) comes with this edge\'s collection. Nothing is laid, '
            'nothing deleted (D-107)');
      } else if (!recoveryOfflineTooLong) {
        recoveryOfflineTooLong = true;
        _log.warn('Recovery (§14.6.3): the keys of this identity were changed '
            'on another own device and this device found no key package for '
            'it — it was offline too long and must be enrolled again. '
            'Nothing is deleted (D-107)');
        onStateChanged?.call();
      }
      return mycelium.BundleFinding.behind;
    }
    final by = newer;
    unawaited(Future(() => _recoveryLockedOut(by)));
    return mycelium.BundleFinding.retired;
  }

  /// §14.6.3 (D-107): another own device changed this identity's keys and
  /// this device found no key package for it — it was offline too long and
  /// must be enrolled again. Cleared when a key package is taken over.
  bool get recoveryOfflineTooLong => _recoveryOfflineTooLongOf[this] ?? false;
  set recoveryOfflineTooLong(bool v) => _recoveryOfflineTooLongOf[this] = v;

  /// §13.3.4 "A device locked out without a key packet": the bundle of
  /// [newer] continues this device's keys and it holds no other own device —
  /// a device holding the words locked it out (§14.6.1). Every identity on
  /// this device is deleted as Type 11 deletes them (§14.4,
  /// `_lockedOutSelf`): post held first, the lock-out note for the interface
  /// written, the indices not noted as deleted — they live on, on the
  /// locking device.
  ///
  /// With [lockOutLink] (§13.3.2, S449 F-KC3): the own keys ([ownLinks]
  /// links) lie before the bundle's lock-out link — locked out from a
  /// waiting device, whatever other own devices this one holds.
  ///
  /// With [deviceNamed] (§13.3.2 "locked-out devices", S449 E-19): the
  /// bundle names this device's DeviceID as locked out.
  Future<void> _recoveryLockedOut(RecoveryBundleContent newer,
      {int? lockOutLink, int? ownLinks, bool deviceNamed = false}) async {
    final why = deviceNamed
        ? 'it names this device as locked out'
        : lockOutLink == null
            ? 'this device holds no other own device'
            : 'the own keys ($ownLinks link(s)) lie before its lock-out link '
                '$lockOutLink';
    _log.warn('Lock-out (§13.3.4): a bundle of '
        '${DateTime.fromMillisecondsSinceEpoch(newer.depositedAtMs).toUtc().toIso8601String()} '
        'continues the keys of this identity '
        '(${newer.rotationChain.length} link(s)) and $why — another device '
        'of the user locked it out; every identity on this device is '
        'deleted');
    await _lockedOutSelf();
  }
}
