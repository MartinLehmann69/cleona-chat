import 'dart:async';
import 'dart:io' show Platform;

import 'package:cleona/core/update/binary_update_manager.dart'
    show BinaryUpdateState;
import 'package:cleona/core/update/update_manifest.dart';
import 'package:mycelium/update_trace.dart';

/// The diagnosis line of [step] for [m] (S406-UPD2).
void _trace(String step, UpdateManifest? m, String reason) => updateTrace(step,
    seq: m?.minMonotoneSeq,
    version: m?.version,
    object: m?.binaryHashes?[Platform.operatingSystem],
    platform: Platform.operatingSystem,
    reason: reason);

/// Whether the update fetch path is suspended right now (v4_2 §26.6.1
/// "Data-saving mode suspends the fetch path over metered connections";
/// §24.4.2 "The mode also suspends the update fetch path over metered
/// connections"; D-32 says the same for bulk pieces).
///
/// ONLY the data-saving mode, which the user switches on, suspends it, and
/// only over a metered connection. Mobile data without data-saving mode
/// fetches (S406-UPD, finding U-1: until S406 every metered connection
/// blocked the fetch, so a phone that lives on mobile data never
/// collected an update).
///
/// [metered] `null` = not read yet. With data-saving mode on, a phone
/// treats that as metered — the same direction as `bulkServeAllowedNow`
/// (`mycelium_seam.dart`) — a desktop as unmetered.
bool updateFetchLockedFor({
  required bool mobile,
  required bool dataSaving,
  required bool? metered,
}) {
  if (!dataSaving) return false;
  return metered ?? mobile;
}

/// The offer of a FINISHED update — separate from collecting.
///
/// ── THE DECISION (owner, 14.09.2026) ─────────────────────────────────
///
/// v4_2 §26.5.4 and §26.6.1 steps 4-6, reminder
/// `project_android_update_flow_v145.md`:
///
/// ```
/// Manifest known → collect + store pieces (automatic, invisible)
///                → complete → assemble → SHA-256 + signature
///                → banner "Update vX.Y.Z bereit" ["Installieren"] [X]
///                → click → installation
/// ```
///
/// ── WHY THIS CLASS EXISTS ─────────────────────────────────────────
///
/// Until S387 `BinaryUpdateState.ready` meant two things: "checked, lies
/// ready" AND — because `ready` only came after the download click — "the user
/// has consented". The daemon therefore installed immediately on `ready`
/// (`service_daemon.dart:946` in `95626215`), the in-process branch likewise
/// (`main.dart:3044`). As soon as collecting runs automatically,
/// the same `ready` would be an installation without consent.
///
/// Here the two halves lie separately: [onState] accepts EVERY
/// state and NEVER installs; installing only happens from [consent],
/// and that is called solely by the click on "Installieren" (daemon: IPC
/// `apply_update`; in-process: `CleonaAppState.applyUpdate`). The probe
/// `test/smoke/smoke_update_angebot.dart` pins both down.
///
/// ── ONE COLLECTOR PER PROCESS ─────────────────────────────────────────────
///
/// A daemon carries N identities, and each has its own service with
/// its own update manager. All read the same manifest. Without selection
/// every identity would collect the same binary — N-fold traffic for one
/// file (working rule 5). Collecting therefore only happens at the [source]
/// that FIRST reports with an in-network-distributed manifest; the
/// states of other sources are not read.
/// What the install step did (S420 G3 11b, D-123).
///
/// Until S422 the step returned a `bool` that served the surface ("the hint
/// stays, a second click is possible") and the trace line read it as
/// "carried out yes/no": on Android a successful handover to the system
/// installer and a missing file both logged `NOT carried out`
/// (`S412-ZELLE-UPDATE-TEST.md:36`). The result now names the case; [done]
/// keeps the old meaning for the surface unchanged (§26.6.1 step 6, D-23).
enum UpdateInstall {
  /// Desktop: the update is applied and the process restarts.
  carriedOut('carried out — the process restarts'),

  /// Android: the APK is handed to the system installer; whether the user
  /// confirms there is not visible here, so the hint stays.
  handedToSystem('handed to the system installer'),

  /// The assembled file is not on disk.
  fileMissing('NOT carried out — the assembled file is missing'),

  /// The user did not grant the permission to install packages.
  noPermission('NOT carried out — no permission to install'),

  /// No update manager / store, or no verified binary.
  notReady('NOT carried out — no verified update at hand'),

  /// Applying the verified update failed.
  failed('NOT carried out — applying the update failed');

  const UpdateInstall(this.traceText);

  /// The reason text of the `install` trace line.
  final String traceText;

  /// What [UpdateOffer.consent] returns: only a carried-out installation
  /// counts; everything else leaves the banner and a second click.
  bool get done => this == carriedOut;
}

class UpdateOffer<Q extends Object> {
  /// Triggers the automatic collecting for [target]. Returns when
  /// the pass ends — successfully or not; the outcome comes via
  /// [onState].
  final Future<void> Function(Q source, UpdateManifest target) assemble;

  /// Installs the checked, ready update and names what happened
  /// ([UpdateInstall]); only [UpdateInstall.carriedOut] counts as done
  /// (desktop: the process ends anyway).
  final Future<UpdateInstall> Function(Q source) install;

  /// Version comparison — `UpdateChecker.isNewer`, passed in, so that
  /// this class needs no logger and no data directory.
  final bool Function(String a, String b) isNew;

  final void Function(String)? report;

  /// A collection ended and the last state it reported was still a running
  /// one (see [onManifest]): the surfaces hear it through this. The offer's
  /// own state is back on `idle` already; `updateState` of the app and the IPC
  /// broadcast of the daemon know only what the service reports.
  final void Function(Q source)? endedWithoutResult;

  /// `true` as long as fetching is blocked — data-saving mode on AND a
  /// metered connection ([updateFetchLockedFor]; v4_2 §24.4.2, §26.6.1
  /// "Data-saving mode suspends the fetch path over metered connections").
  /// Synchronous: the caller holds the last read value and reports every
  /// change via [networkKindChanged]. `null` = never blocked (desktop).
  final bool Function()? fetchLocked;

  /// The target is known, but fetching is locked ([fetchLocked]): its object
  /// is expected all the same — pieces arriving by cover fill are kept, and
  /// an object completed that way is checked and offered (v4_2 §26.6.1
  /// "pieces arriving by cover fill are still kept", §24.4.2 "an update then
  /// completes through cover fill"; S406-UPDPKG P3). Until S406 a lock
  /// returned before anything expected the object, and every cover piece of
  /// it was dropped (S406-UPD2 finding B-4).
  final void Function(Q source, UpdateManifest target)? expect;

  Q? _source;
  UpdateManifest? _target;
  BinaryUpdateState _state = BinaryUpdateState.idle;
  bool _collects = false;
  bool _installed = false;
  bool _waitsOnNetwork = false;

  UpdateOffer({
    required this.assemble,
    required this.install,
    required this.isNew,
    this.report,
    this.fetchLocked,
    this.expect,
    this.endedWithoutResult,
  });

  /// Whether a collection did not begin only because of a metered connection.
  bool get waitsOnNetwork => _waitsOnNetwork;

  /// The EDGE "network kind changed" (S388). If a collection was waiting for an
  /// unmetered connection and it is now there, it begins here — exactly
  /// once. Otherwise nothing happens; no tick, no renewed asking.
  void networkKindChanged() {
    final q = _source;
    final z = _target;
    if (!_waitsOnNetwork || q == null || z == null) {
      _trace('retry-moment', z, 'network kind changed — nothing waits on it');
      return;
    }
    if (fetchLocked?.call() == true) {
      _trace('retry-moment', z, 'network kind changed — fetching still locked');
      return;
    }
    _trace('retry-moment', z, 'network kind changed — the waiting target goes on');
    onManifest(q, z, true);
  }

  /// The EDGE "moment according to M1+" — start, network change, new neighbour, app
  /// opened (v4_2 §8.2 "When the recipient asks", §26.5.4 "Manifest
  /// freshness", §26.6.1 "asks again at the next such moment").
  ///
  /// ── WHAT THIS CLOSES (E-9, owner decision 10 = A of 15.09.2026) ──
  ///
  /// If a collection run ended without a result, until here there was **no
  /// occasion any more to try again**: collecting only happened when a
  /// NEWER manifest came in (`update_manifest_fach.dart` only reports
  /// `folge > vorher`, and `_manifesteVerarbeiten` aborts for the same
  /// version with the same sequence). Until the next restart nobody
  /// collected — measured and described in `S388-BAU-UPDATE.md`,
  /// section 9.
  ///
  /// The occasion is now the edge itself, and **only** it: no timer,
  /// no repetition interval, no deadline. This class contains
  /// no clock, and the guard
  /// `test/smoke/smoke_update_erneut.dart` pins that down.
  ///
  /// **When collecting happens is decided by [onManifest] — no second
  /// version of the same rules stands here.** Without a known target nothing
  /// happens; otherwise the same target is presented once more, and the
  /// conditions there ("the same target, and the last pass ended
  /// without a result") decide. If the update lies `ready` or a
  /// collection is running, nothing goes out.
  ///
  /// That the rules stand only ONCE is measured and not
  /// taste: the first version repeated them here, and the
  /// mutation probe N2 (state check removed) stayed GREEN — the
  /// guard measured the copy, not the rule.
  void againTry() {
    final q = _source;
    final z = _target;
    if (q == null || z == null) {
      _trace('retry-moment', z,
          z == null ? 'moment — no target known yet' : 'moment — no source runs');
      return;
    }
    _trace('retry-moment', z, 'moment — the known target is presented again');
    onManifest(q, z, true);
  }

  Q? get source => _source;
  UpdateManifest? get target => _target;
  BinaryUpdateState get state => _state;

  /// Checked and assembled, waiting for the click.
  bool get ready => _state == BinaryUpdateState.ready && _target != null;

  /// Consent is given, the installation is running.
  bool get installedCurrently => _installed;

  /// Whether the window still waits for the installation it asked the daemon
  /// for. A failed installation ends the wait: without this the banner stayed
  /// on "being installed", without a button, until the window was restarted
  /// (measured S411: `Directory backup failed` on a package installation).
  static bool applyPendingAfter(BinaryUpdateState state, bool pending) =>
      pending && state != BinaryUpdateState.failed;

  /// Whether the banner is visible. One rule for every surface —
  /// daemon GUI and in-process read the same function.
  ///
  /// `switch` without `default`: a new state forces a
  /// decision here, instead of silently slipping through as "invisible" or "visible".
  static bool bannerVisible({
    required BinaryUpdateState state,
    required bool dismissed,
    required bool installedCurrently,
  }) {
    if (installedCurrently) return true;
    if (dismissed) return false;
    switch (state) {
      // `failed` is the hint line (§25.2 rule 1: the user sees what the node
      // does); the reason stays in the log.
      case BinaryUpdateState.ready:
      case BinaryUpdateState.failed:
        return true;
      case BinaryUpdateState.idle:
      case BinaryUpdateState.checking:
      case BinaryUpdateState.downloading:
      case BinaryUpdateState.assembling:
      case BinaryUpdateState.verifying:
        return false;
    }
  }

  /// A checked manifest has become known. If it is distributed in-network,
  /// collecting begins — without user action.
  ///
  /// * **Newer than the previous target** (Z1, §26.6.1 "A newer manifest
  ///   while collecting"): switch over immediately. If the old target already lay
  ///   ready, it is no longer offered.
  /// * **The same target**, and the last pass ended without a result
  ///   (`idle`/`failed`): collect again. That is "asks again at the next
  ///   such moment" — the manifest comes at exactly these moments.
  /// * **Older**, or the same target is running/lies ready: nothing.
  void onManifest(Q source, UpdateManifest manifest, bool inNetworkDistributed) {
    if (!inNetworkDistributed) {
      _trace('load-decision', manifest, 'NO — not distributed in-network');
      return;
    }
    final q = _source ??= source;
    if (!identical(q, source)) {
      _trace('load-decision', manifest, 'NO — another service collects');
      return;
    }
    final old = _target;
    final newer = old == null ||
        isNew(manifest.version, old.version) ||
        (!isNew(old.version, manifest.version) &&
            (manifest.minMonotoneSeq ?? 0) > (old.minMonotoneSeq ?? 0));
    if (newer) {
      if (old != null) {
        report?.call('Update: newer manifest v${manifest.version} — '
            'v${old.version} is no longer collected/offered (Z1)');
      }
      _target = manifest;
      _state = BinaryUpdateState.idle;
    } else {
      final equal = !isNew(old.version, manifest.version);
      final withoutResult = _state == BinaryUpdateState.idle ||
          _state == BinaryUpdateState.failed;
      if (!equal || !withoutResult || _collects) {
        _trace('load-decision', manifest,
            'NO — ${!equal ? 'older than the target' : _collects ? 'a collection runs already' : 'the target lies ${_state.name}'}');
        return;
      }
    }
    if (fetchLocked?.call() == true) {
      _trace('load-decision', _target,
          'NO fetch — data-saving mode over a metered connection; waits, '
          'the object is expected (cover fill kept)');
      if (!_waitsOnNetwork) {
        report?.call('Update: metered connection — v${_target!.version} is '
            'fetched only over an unmetered one');
      }
      _waitsOnNetwork = true;
      expect?.call(q, _target!);
      return;
    }
    _trace('load-decision', _target,
        'YES — ${newer ? (old == null ? 'first target' : 'newer than v${old.version} seq ${old.minMonotoneSeq ?? 0}') : 'same target again after ${_state.name}'}, '
        'fetching not locked');
    _waitsOnNetwork = false;
    _collects = true;
    final target = _target!;
    unawaited(Future<void>.sync(() => assemble(q, target)).catchError((Object e) {
      report?.call('Update: collecting v${target.version} aborted: $e');
    }).whenComplete(() {
      // A run of a source that has since left ([sourceMoved]) no longer
      // speaks for the offer.
      if (!identical(_target, target) || !identical(_source, q)) return;
      _collects = false;
      // A run that ended while its last report was a running state has no
      // result (S411: a thrown collection stayed `downloading`, and no moment
      // ever tried again). `ready` and `failed` are results and stay; `failed`
      // is shown by the mandatory-update screen and collects again anyway.
      switch (_state) {
        case BinaryUpdateState.idle:
        case BinaryUpdateState.ready:
        case BinaryUpdateState.failed:
          return;
        case BinaryUpdateState.checking:
        case BinaryUpdateState.downloading:
        case BinaryUpdateState.assembling:
        case BinaryUpdateState.verifying:
          _state = BinaryUpdateState.idle;
          endedWithoutResult?.call(q);
      }
    }));
  }

  /// THE ONE RULE (S449): the source is the service that carries the update
  /// (`attachUpdateToService`). Whenever the carrier changes, the host layer
  /// calls this — [source] is the new carrier, or `null` when the carrier
  /// left and no service runs (the next host start binds one again). The
  /// three occasions: a host starts (again) (`_hostUp`, P10R-3), the carrying
  /// identity is removed while others run, and the last one leaves.
  ///
  /// Until P10R-3 the first reporter stayed the source for the life of the
  /// offer: after its service stopped, the others heard "another service
  /// collects", and every moment presented the target to the stopped one (no
  /// update manager) — nothing was collected or installed until the process
  /// restarted.
  ///
  /// The target stays known; the state of the old source does not carry
  /// over — its update manager is gone, and what it had collected or checked
  /// lies in its own profile (`update-target/`, the binary store), which
  /// falls with the identity. The next moment ([againTry]) or manifest
  /// therefore collects the same target at [source], and it is offered only
  /// once it is checked there (§26.6.1 steps 4-5). A state the surfaces were
  /// told (e.g. `ready`) is withdrawn through [endedWithoutResult] of the
  /// next source — at once, or when a source is bound again — so no banner
  /// offers an update nobody holds.
  void sourceMoved(Q? source) {
    final old = _source;
    _source = source;
    if (old != null && !identical(old, source)) {
      _collects = false;
      _waitsOnNetwork = false;
      if (_state != BinaryUpdateState.idle) {
        _state = BinaryUpdateState.idle;
        _stateUntold = true;
      }
      _trace(
          'load-decision',
          _target,
          source == null
              ? 'the collecting service left, none runs — the next service '
                  'that carries the update collects the target'
              : 'the collecting service changed — the target is collected '
                  'again at the new one at the next moment');
    }
    if (source != null && _stateUntold) {
      _stateUntold = false;
      endedWithoutResult?.call(source);
    }
  }

  /// The state fell back to `idle` with a source change ([sourceMoved]),
  /// and the surfaces have not heard it yet. A state the source reports
  /// itself ([onState]) is newer and clears it — a source that bound by its
  /// own manifest before the host start must not have its run (or a `ready`
  /// from a `complete.bin` in its own profile) overwritten by `idle`.
  bool _stateUntold = false;

  /// The state of the collection. NEVER installs — not even on `ready`.
  void onState(Q source, BinaryUpdateState state) {
    if (!identical(_source, source)) return;
    _stateUntold = false;
    if (state == BinaryUpdateState.ready && _state != state) {
      _trace('offer-ready', _target, 'checked and ready — banner visible');
    }
    _state = state;
  }

  /// Writes the `install` trace line for [result]. [consent] calls it after
  /// [install] returns; an install that ends the process itself (desktop
  /// in-process, `exit(0)`) calls it before it ends, or the line is never
  /// written.
  void noteInstall(UpdateInstall result) =>
      _trace('install', _target, result.traceText);

  /// The click on "Installieren". Without a checked, ready update,
  /// or while an installation is already running, nothing happens.
  Future<bool> consent() async {
    final q = _source;
    _trace('click', _target,
        q == null || !ready || _installed
            ? 'NOTHING installed — state ${_state.name}${_installed ? ', installation runs' : ''}'
            : 'consent given');
    if (q == null || !ready || _installed) {
      report?.call('Update: consent without an update ready '
          '(state ${_state.name}) — nothing installed');
      return false;
    }
    _installed = true;
    try {
      final result = await install(q);
      noteInstall(result);
      return result.done;
    } finally {
      _installed = false;
    }
  }
}
