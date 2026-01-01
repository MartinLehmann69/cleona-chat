import 'dart:io';

import 'identity_manager.dart';

/// [IdentityManager.deleteIdentity] for a host — every way on which an
/// identity leaves a running device: deleted by the user here, deleted or
/// retired elsewhere (Type 17), locked out (§14.4). Returns whether the
/// profile directory is gone as well.
///
/// A directory that cannot be deleted must not stop the host (S469 00W12-A):
/// the entry is gone, so the services stop, "the interface says why"
/// (§14.4) and a device without identities "returns to the first-start
/// state" (§14.7 row 17). The error goes to [logError]; the directory is
/// noted and goes at the next start
/// ([IdentityManager.removeDirectoriesLeft]). Any other error — the list
/// could not be changed — throws on: then nothing has happened yet.
bool deleteIdentityOfHost(
    IdentityManager mgr, String id, void Function(String)? logError) {
  try {
    mgr.deleteIdentity(id);
    return true;
  } on IdentityDirectoryLeft catch (e, s) {
    logError?.call('The identity $id is deleted, but its profile directory is '
        'still there — removed at the next start: $e\n$s');
    return false;
  }
}

/// ── THE HOST PART OF THE REMOTE DELETION (P-12) ───────────────────────────
///
/// In response to the message TWIN_IDENTITY_DELETED, `CleonaService` clears
/// away EVERYTHING that belongs to IT (`_wipeLocalIdentityData`: memory,
/// storage `messages.db`, legacy `*.json.enc`) and reports the deletion
/// upwards via [CleonaService.onIdentityDeletedRemotely]. What is then
/// still pending belongs to a layer above and is exactly this here:
///
///   1. the entry in the list of identities (device database, S403),
///   2. the profile directory itself — and with it the attachments
///      (`<profileDir>/media/*.cmenc`, `media_store.dart:25`).
///
/// [IdentityManager.deleteIdentity] does both in ONE step
/// (`identity_manager.dart:1319-1335`: `saveIdentities` without the entry,
/// then `dir.deleteSync(recursive: true)`).
///
/// ── WHY THIS STANDS HERE AND NOT TWICE IN THE HOST ───────────────────
///
/// There are TWO hosts: `service_daemon.dart` (Linux/Windows/macOS) and
/// the in-process path in `main.dart` (Android/iOS). Both need the same
/// body. A second copy would be the next place at which a deletion
/// deletes only on one platform — and a guard that measures a copy
/// measures a proxy.
/// `smoke_twin_identity_deleted_host.dart` runs EXACTLY THIS function.
///
/// ── WHAT DELIBERATELY DOES NOT HAPPEN HERE ─────────────────────────────────
///
/// NO renewed broadcast to the contacts (`broadcastIdentityDeleted`).
/// The deletion came from outside — the broadcast has already run on the
/// deleting device. A second one would be additional network traffic
/// without purpose (work rule #5). That is the only difference to the
/// tail of `_deleteIdentityAtRuntime`.
///
/// NO gate `_services.length <= 1`. Owner decision of 09.09.2026,
/// variant (b): the twin message overrules it. A device whose only
/// identity was deleted elsewhere ends with ZERO identities — otherwise
/// the promise "deleted on all my devices" would not hold precisely where
/// only one identity lives. For the IPC path (the user deletes himself)
/// the gate stays unchanged (`service_daemon.dart`
/// `_deleteIdentityAtRuntime`, `ipc_server.dart` `delete_identity`) —
/// there it is right.
///
/// The return value is the number of REMAINING identities. `0` means for
/// the host: go into the waiting state. What that means in each case is
/// decided by the host, not by this function — the daemon holds a
/// process and a tray, the UI holds a screen state.
///
/// A directory that cannot be deleted does NOT change that number and does
/// not throw ([deleteIdentityOfHost]): the host's transition hangs on the
/// list. [logError] takes that error; without it [log] does.
int remoteDeletionRemoveEntry({
  required String nodeIdHex,
  required IdentityManager mgr,
  String? profileDir,
  void Function(String)? log,
  void Function(String)? logError,
}) {
  final identities = mgr.loadIdentities();

  // First by the identifier, then by the directory. The same order as in
  // the IPC path: `nodeIdHex` may be missing from an entry written before
  // the first start (`identity_manager.dart` sets it only when the
  // service is running) — then only the path holds.
  var match = identities.where((i) => i.nodeIdHex == nodeIdHex).toList();
  if (match.isEmpty && profileDir != null) {
    match = identities.where((i) => i.profileDir == profileDir).toList();
  }

  var left = 0;
  for (final id in match) {
    if (!deleteIdentityOfHost(mgr, id.id, logError ?? log)) left++;
  }

  final remaining = mgr.loadIdentities().length;
  log?.call('Remote deletion carried out: ${match.length} entry/entries '
      'removed from the list of identities, profile directory '
      '${left == 0 ? 'deleted' : 'NOT deleted'} — '
      '$remaining identity(ies) remain');

  // Only a MEASUREMENT, not a second deletion path: if the directory stays
  // lying there, the deletion is not complete, and that must stand in the
  // log instead of passing silently. A deletion that does not delete is
  // the error.
  if (profileDir != null && Directory(profileDir).existsSync()) {
    log?.call('WARNING: profile directory $profileDir is STILL THERE after the '
        'remote deletion — entries hit: ${match.length}');
  }

  return remaining;
}
