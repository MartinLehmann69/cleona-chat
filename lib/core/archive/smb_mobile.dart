// SMB for the media archive on Android and iOS through libsmb2
// (`smb2_ffi.dart`; §21.6 "Protocols: SMB/CIFS ... (mandatory)"; owner S436
// E-9 "2c überall wo SMB fehlt implementieren", S437 E-6 "3 b": libsmb2 built
// by Cleona itself). Neither platform ships `smbclient` (§27.7 "Android/iOS:
// no external program").
//
// Same target and the same rules as the Windows way (`smb_windows.dart`):
// the configured path is split by [parseSmbTarget] — share + folder,
// leading/trailing/doubled `/` tolerated — and the marker of §21.6 and every
// remote path lie under the CONFIGURED folder, not the share root. Upload as
// `<name>.part`, then rename; list, delete, stat; the marker read and laid
// down exactly as `WindowsSmbTransport` does.
//
// Unlike Windows, libsmb2 can use another port: a configured port other than
// 445 is passed on as `host:port`.
//
// Every operation is one SMB session in a helper isolate (connect, login,
// tree connect, operation, disconnect) — nothing stays connected between
// operations, no idle traffic (rule 5). A successful tree connect also proves
// that the SHARE answers, so "marker missing" is never reported for a server
// that did not answer.
//
// Everything in this file is platform independent; the probe runs the
// transport with a recording executor in place of libsmb2
// (`test/smoke/smoke_archive_smb_mobile.dart`).

import 'dart:async';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cleona/core/archive/archive_config.dart';
import 'package:cleona/core/archive/archive_transport.dart';
import 'package:cleona/core/archive/share_identity.dart';
import 'package:cleona/core/archive/smb2_ffi.dart';
import 'package:cleona/core/archive/smb_windows.dart';
import 'package:cleona/core/log/clogger.dart';

/// One libsmb2 request kind.
enum Smb2Op { probe, stat, readFile, writeFile, mkdirs, delete, list }

/// Where a request failed.
enum Smb2Stage { library, connect, operation }

/// One request to the share — crosses to the helper isolate as a copy.
class Smb2Request {
  final Smb2Op op;

  /// `host` or `host:port`.
  final String server;
  final String share;
  final String user;

  /// UTF-8; overwritten by the executor once handed to libsmb2.
  final Uint8List? password;

  /// libsmb2's bound for ONE command round trip.
  final int commandTimeoutSeconds;

  /// Path relative to the share root, `/`-separated (folder included).
  final String path;

  /// Directories to create first (`writeFile`, `mkdirs`), as segments
  /// relative to the share root.
  final List<String> parentDirs;
  final Uint8List? data;

  const Smb2Request({
    required this.op,
    required this.server,
    required this.share,
    required this.user,
    required this.password,
    required this.commandTimeoutSeconds,
    this.path = '',
    this.parentDirs = const [],
    this.data,
  });
}

/// The answer of one [Smb2Request].
class Smb2Reply {
  final Smb2Stage? stage;

  /// 0 or a negative errno from libsmb2.
  final int status;

  /// The NT status libsmb2 recorded (as a signed 32-bit value).
  final int ntStatus;
  final String error;
  final bool? exists;
  final Uint8List? data;
  final List<String>? names;

  const Smb2Reply.ok({this.exists, this.data, this.names})
      : stage = null,
        status = 0,
        ntStatus = 0,
        error = '';

  const Smb2Reply.failed(Smb2Stage this.stage, this.status, this.ntStatus,
      this.error)
      : exists = null,
        data = null,
        names = null;

  bool get ok => stage == null;
}

/// Runs a request — libsmb2 in a helper isolate in operation.
typedef Smb2Executor = Future<Smb2Reply> Function(Smb2Request request);

Future<Smb2Reply> _isolateExecutor(Smb2Request r) =>
    Isolate.run(() => smb2Execute(r));

// --- NT status codes (MS-ERREF 2.3.1; include/smb2/smb2-errors.h) ------------

const int kNtObjectNameNotFound = 0xC0000034;
const int kNtObjectPathNotFound = 0xC000003A;
const int kNtAccessDenied = 0xC0000022;
const int kNtWrongPassword = 0xC000006A;
const int kNtLogonFailure = 0xC000006D;
const int kNtPasswordExpired = 0xC0000071;
const int kNtAccountDisabled = 0xC0000072;
const int kNtAccountLockedOut = 0xC0000234;
const int kNtNetworkAccessDenied = 0xC00000CA;
const int kNtBadNetworkName = 0xC00000CC;

/// What a failed [Smb2Reply] means for the archive — the same classes as
/// the Windows way ([SmbFailure]).
SmbFailure smb2FailureOf(Smb2Reply r) {
  switch (r.ntStatus.toUnsigned(32)) {
    case kNtObjectNameNotFound:
    case kNtObjectPathNotFound:
      return SmbFailure.notFound;
    case kNtBadNetworkName:
      return SmbFailure.noSuchShare;
    case kNtWrongPassword:
    case kNtLogonFailure:
    case kNtPasswordExpired:
    case kNtAccountDisabled:
    case kNtAccountLockedOut:
      return SmbFailure.loginRefused;
    case kNtAccessDenied:
    case kNtNetworkAccessDenied:
      return SmbFailure.accessDenied;
  }
  // No NT status: the connection itself failed (no route, refused,
  // libsmb2's command timeout) or the library is missing.
  if (r.stage == Smb2Stage.connect) return SmbFailure.unreachable;
  if (r.status == -2) return SmbFailure.notFound; // -ENOENT
  return SmbFailure.other;
}

/// A failed reply as text for the log and the surface — never a credential.
String describeSmb2Reply(Smb2Reply r) {
  final nt = r.ntStatus == 0
      ? ''
      : ' (NT 0x${r.ntStatus.toUnsigned(32).toRadixString(16).toUpperCase()})';
  final what = switch (smb2FailureOf(r)) {
    SmbFailure.unreachable => 'server not reachable',
    SmbFailure.noSuchShare => 'no such share on the server',
    SmbFailure.loginRefused => 'login refused',
    SmbFailure.credentialConflict => 'credential conflict',
    SmbFailure.accessDenied => 'access denied',
    SmbFailure.notFound => 'not found',
    SmbFailure.other => 'failed',
  };
  return '$what$nt${r.error.isEmpty ? '' : ': ${r.error}'}';
}

/// The server string libsmb2 connects to: the host, plus `:port` when a
/// port other than 445 is configured.
String smb2ServerOf(SmbTarget t, int? port) =>
    (port == null || port == 445) ? t.host : '${t.host}:$port';

/// SMB2/3 through libsmb2 (Android, iOS).
///
/// The marker of §21.6 is the same file as with `SmbTransport`
/// ([kShareMarkerPath], 32 random bytes), and the same limit applies: to read
/// it, libsmb2 must log in, so a foreign machine under the address sees the
/// login attempt (user name, NTLMv2 response) but receives no archived file.
class MobileSmbTransport extends ArchiveTransport {
  MobileSmbTransport({required String profileDir, Smb2Executor? executor})
      : _exec = executor ?? _isolateExecutor,
        _log = CLogger.get('archive-smb', profileDir: profileDir);

  final Smb2Executor _exec;
  final CLogger _log;

  SmbTarget? _target;
  String? _configError;
  String _server = '';
  String _user = 'guest';
  String? _password;

  @override
  ArchiveProtocol get protocol => ArchiveProtocol.smb;

  /// The parsed target, `null` when the setting cannot be used.
  SmbTarget? get target => _target;

  /// The server string libsmb2 is given (`host` or `host:port`).
  String get server => _server;

  @override
  Future<void> connect({
    required String host,
    required String path,
    String? username,
    String? password,
    int? port,
  }) async {
    _target = null;
    _configError = null;
    try {
      // The port is not handed to the parser: it refuses anything but 445,
      // which is right for the UNC path of Windows but not for libsmb2.
      _target = parseSmbTarget(host, path);
      if (port != null && (port < 1 || port > 65535)) {
        throw ArchiveTransportException('SMB: port $port is not valid');
      }
      _server = smb2ServerOf(_target!, port);
    } on ArchiveTransportException catch (e) {
      // Kept, not thrown: the archive treats it like an unreachable share
      // and the reason reaches the log at the first operation.
      _target = null;
      _configError = e.message;
    }
    final u = username?.trim();
    // Without a user name: the guest login — a phone has no account the
    // share could know (Windows takes the logged-in account instead).
    _user = (u == null || u.isEmpty) ? 'guest' : u;
    _password = password;
  }

  @override
  Future<void> disconnect() async {
    // Nothing held: every operation opens and closes its own session.
  }

  SmbTarget _requireTarget(String op) {
    final t = _target;
    if (t == null) {
      throw ArchiveTransportException(
          'SMB $op: ${_configError ?? 'not connected'}');
    }
    return t;
  }

  /// [segs] under the configured folder, relative to the share root.
  String remotePathOf(SmbTarget t, List<String> segs) =>
      [...t.folder, ...segs].join('/');

  Future<Smb2Reply> _call(String op, Duration bound, Smb2Op kind,
      {List<String> segs = const [],
      List<String>? parentDirs,
      Uint8List? data}) async {
    final t = _requireTarget(op);
    final pw = smb2PasswordBytes(_password);
    try {
      final req = Smb2Request(
        op: kind,
        server: _server,
        share: t.share,
        user: _user,
        password: pw,
        commandTimeoutSeconds:
            min(bound.inSeconds, ArchiveTransport.kMetadataTimeout.inSeconds)
                .clamp(1, 3600),
        path: remotePathOf(t, segs),
        parentDirs: parentDirs ?? const [],
        data: data,
      );
      return await _exec(req).timeout(bound,
          onTimeout: () => Smb2Reply.failed(Smb2Stage.connect, -110, 0,
              'no answer within ${bound.inSeconds}s'));
    } finally {
      pw?.fillRange(0, pw.length, 0);
    }
  }

  // --- Marker (§21.6) --------------------------------------------------------

  /// Reads the marker: its hex, `''` when the share says it is not there,
  /// `null` when the share could not be asked (reason logged).
  Future<String?> _readMarker() async {
    final r = await _call('marker', ArchiveTransport.kMetadataTimeout,
        Smb2Op.readFile,
        segs: kShareMarkerPath.split('/'));
    if (r.ok) {
      final b = r.data!;
      if (b.length != kShareMarkerBytes) return null;
      return b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    }
    // Not found after a successful tree connect: the share answered.
    if (r.stage == Smb2Stage.operation &&
        smb2FailureOf(r) == SmbFailure.notFound) {
      return '';
    }
    _log.warn('SMB marker: ${_target?.share} on $_server: '
        '${describeSmb2Reply(r)}');
    return null;
  }

  @override
  Future<ShareIdentityProbe> probeIdentity({required String? pinned}) async {
    if (_target == null) {
      return ShareIdentityProbe.unavailable(
          _configError ?? 'SMB: not connected');
    }
    final found = await _readMarker();
    if (found == null) {
      return const ShareIdentityProbe.unavailable(
          'SMB share did not answer the marker read');
    }
    if (found.isNotEmpty) return ShareIdentityProbe.presented('smb:$found');
    if (pinned != null) {
      return const ShareIdentityProbe.refused(
          'the pinned marker $kShareMarkerPath is missing on this share');
    }
    // Unpinned: first use — lay the marker down, then read it back.
    final rnd = Random.secure();
    final bytes = Uint8List.fromList(
        List<int>.generate(kShareMarkerBytes, (_) => rnd.nextInt(256)));
    final segs = kShareMarkerPath.split('/');
    final t = _target!;
    final w = await _call('marker', ArchiveTransport.kMetadataTimeout,
        Smb2Op.writeFile,
        segs: segs,
        parentDirs: [...t.folder, ...segs.sublist(0, segs.length - 1)],
        data: bytes);
    if (!w.ok) {
      _log.warn('SMB marker: could not be written: ${describeSmb2Reply(w)}');
    }
    final back = await _readMarker();
    if (back == null || back.isEmpty) {
      return const ShareIdentityProbe.unavailable(
          'SMB marker could not be written');
    }
    return ShareIdentityProbe.presented('smb:$back', detail: 'marker created');
  }

  // --- Operations ------------------------------------------------------------

  @override
  Future<bool> testConnectivity({Duration? timeout}) async {
    final bound = timeout ?? ArchiveTransport.kProbeTimeout;
    if (_target == null) {
      _log.warn('SMB connectivity: ${_configError ?? 'not connected'}');
      return false;
    }
    final r = await _call('connectivity', bound, Smb2Op.probe);
    if (!r.ok) {
      _log.debug('SMB connectivity: ${describeSmb2Reply(r)}');
      return false;
    }
    return r.exists == true;
  }

  @override
  Future<void> uploadFile(
    Uint8List data,
    String remotePath, {
    ProgressCallback? onProgress,
  }) async {
    requireIdentity('SMB upload');
    final segs = smbRelativeSegments(remotePath);
    if (segs.isEmpty) {
      throw ArchiveTransportException('SMB upload: empty remote path');
    }
    final t = _requireTarget('upload');
    final deadline = ArchiveTransport.transferTimeout(data.length);
    onProgress?.call(0, data.length);
    final r = await _call('upload', deadline, Smb2Op.writeFile,
        segs: segs,
        parentDirs: [...t.folder, ...segs.sublist(0, segs.length - 1)],
        data: data);
    if (!r.ok) {
      throw ArchiveTransportException(
          'SMB upload failed: ${describeSmb2Reply(r)}');
    }
    onProgress?.call(data.length, data.length);
  }

  @override
  Future<Uint8List> downloadFile(
    String remotePath, {
    ProgressCallback? onProgress,
  }) async {
    requireIdentity('SMB download');
    final segs = smbRelativeSegments(remotePath);
    final r = await _call(
        'download', ArchiveTransport.downloadTimeout, Smb2Op.readFile,
        segs: segs);
    if (!r.ok) {
      throw ArchiveTransportException(
          'SMB download failed: ${describeSmb2Reply(r)}');
    }
    onProgress?.call(r.data!.length, r.data!.length);
    return r.data!;
  }

  @override
  Future<void> createDirectory(String remotePath) async {
    requireIdentity('SMB mkdir');
    final segs = smbRelativeSegments(remotePath);
    final t = _requireTarget('mkdir');
    final r = await _call('mkdir', ArchiveTransport.kMetadataTimeout,
        Smb2Op.mkdirs,
        parentDirs: [...t.folder, ...segs]);
    // As with `SmbTransport`: the failure shows at the upload, which
    // creates the folder itself.
    if (!r.ok) _log.debug('SMB mkdir: ${describeSmb2Reply(r)}');
  }

  @override
  Future<bool> fileExists(String remotePath) async {
    requireIdentity('SMB stat');
    final segs = smbRelativeSegments(remotePath);
    final r = await _call('stat', ArchiveTransport.kMetadataTimeout,
        Smb2Op.stat,
        segs: segs);
    if (!r.ok) {
      // Deadline or error == "not demonstrably there".
      _log.debug('SMB stat: ${describeSmb2Reply(r)}');
      return false;
    }
    return r.exists == true;
  }

  @override
  Future<void> deleteFile(String remotePath) async {
    requireIdentity('SMB delete');
    final segs = smbRelativeSegments(remotePath);
    final r = await _call('delete', ArchiveTransport.kMetadataTimeout,
        Smb2Op.delete,
        segs: segs);
    // Not there is fine; anything else is logged — the caller does not
    // evaluate the outcome (as `WindowsSmbTransport`).
    if (!r.ok && smb2FailureOf(r) != SmbFailure.notFound) {
      _log.debug('SMB delete: ${describeSmb2Reply(r)}');
    }
  }

  @override
  Future<List<String>> listDirectory(String remotePath) async {
    requireIdentity('SMB list');
    final segs = smbRelativeSegments(remotePath);
    final r = await _call('list', ArchiveTransport.kMetadataTimeout,
        Smb2Op.list,
        segs: segs);
    if (!r.ok) {
      _log.debug('SMB list: ${describeSmb2Reply(r)}');
      return [];
    }
    return r.names!;
  }
}
