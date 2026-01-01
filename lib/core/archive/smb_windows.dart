// SMB for the media archive through the SMB client of Windows itself
// (§21.6 "Protocols: SMB/CIFS ... (mandatory)"; owner S436 E-9: "2c überall
// wo SMB fehlt implementieren. Aber unter Windows einen SMBClient
// installieren? Windows macht doch nativ SMB?!?"). Windows ships no
// `smbclient` (gui-23a WIN 23.W01: `smbclient=missing`), and §27.7 allows no
// external program there besides the bundled helpers.
//
// The way: log in to `\\server\share` with `WNetAddConnection2W`
// (`smb_mpr_ffi.dart`; only when a user name is set — without one, Windows
// uses the logged-in account, as Explorer does), then plain `dart:io` on the
// UNC path. Upload as `<name>.part`, then rename; list, delete, stat; the
// share marker of §21.6 read and laid down exactly as `SmbTransport` does.
//
// Everything in this file except the default connector is platform
// independent: UNC building, path checks, the meaning of Win32 status codes,
// and the transport itself, which the probe runs against a local directory
// with a recording connector in place of `mpr.dll`
// (`test/smoke/smoke_archive_smb_windows.dart`).
//
// Deadlines: the three classes of [ArchiveTransport]. `dart:io` file calls
// run on the IO thread pool, the login in a helper isolate; neither blocks
// the calling isolate, and every one is bounded with `.timeout`. A call that
// outlives its deadline keeps its pool thread / helper until Windows gives
// up; a second login to the same share while the first still hangs is
// refused at once instead of starting another hanging helper.
//
// Credentials: the password is never logged and never written to a file;
// the UTF-16 copy handed to the login is overwritten after the call (the
// connector overwrites its own copies). The user name is not logged either.

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'package:cleona/core/archive/archive_config.dart';
import 'package:cleona/core/archive/archive_transport.dart';
import 'package:cleona/core/archive/share_identity.dart';
import 'package:cleona/core/archive/smb_mpr_ffi.dart';
import 'package:cleona/core/log/clogger.dart';

/// Logs in to and out of a `\\server\share` — `mpr.dll` in operation
/// ([MprSmbConnector]); the probe puts a recorder in its place.
abstract class SmbSessionConnector {
  /// `WNetAddConnection2W` for [remote] (`\\server\share`). Returns the
  /// Win32 status (0 = connected). [password] is UTF-16 code units; the
  /// CALLER overwrites it once the future has completed.
  Future<int> addConnection(String remote,
      {String? user, Uint16List? password});

  /// `WNetCancelConnection2W` for [remote]. Returns the Win32 status.
  Future<int> cancelConnection(String remote);
}

// --- Win32 status codes (winerror.h, lmerr.h) ------------------------------

const int kWinNoError = 0;
const int kWinFileNotFound = 2;
const int kWinPathNotFound = 3;
const int kWinAccessDenied = 5;
const int kWinBadNetPath = 53;
const int kWinUnexpectedNetError = 59;
const int kWinNetNameDeleted = 64;
const int kWinBadNetName = 67;
const int kWinInvalidPassword = 86;
const int kWinSemTimeout = 121;
const int kWinNoNetOrBadPath = 1203;
const int kWinExtendedError = 1208;
const int kWinSessionCredentialConflict = 1219;
const int kWinNoNetwork = 1222;
const int kWinNetworkUnreachable = 1231;
const int kWinHostUnreachable = 1232;
const int kWinNotAuthenticated = 1244;
const int kWinLogonFailure = 1326;
const int kWinAccountRestriction = 1327;
const int kWinAccountDisabled = 1331;
const int kWinAccountLockedOut = 1909;
const int kWinBadUsername = 2202;
const int kWinNotConnected = 2250;
const int kWinOpenFiles = 2401;

/// What a failed login or file call means for the archive.
enum SmbFailure {
  /// The server does not answer under this name (off, wrong name, no route).
  unreachable,

  /// The server answers but has no share of this name.
  noSuchShare,

  /// The server refused the user name or password.
  loginRefused,

  /// This Windows logon already holds a connection to the server with OTHER
  /// credentials; Windows allows one set per server and logon.
  credentialConflict,

  /// Logged in, but the account may not do this.
  accessDenied,

  /// The file or directory is not there.
  notFound,

  /// Anything else.
  other,
}

/// The meaning of a Win32 status code from the login or a file call.
SmbFailure smbFailureOf(int code) {
  switch (code) {
    case kWinBadNetPath:
    case kWinNoNetwork:
    case kWinNetworkUnreachable:
    case kWinHostUnreachable:
    case kWinNoNetOrBadPath:
    case kWinSemTimeout:
    case kWinNetNameDeleted:
    case kWinUnexpectedNetError:
      return SmbFailure.unreachable;
    case kWinBadNetName:
      return SmbFailure.noSuchShare;
    case kWinLogonFailure:
    case kWinInvalidPassword:
    case kWinBadUsername:
    case kWinAccountRestriction:
    case kWinAccountDisabled:
    case kWinAccountLockedOut:
    case kWinNotAuthenticated:
      return SmbFailure.loginRefused;
    case kWinSessionCredentialConflict:
      return SmbFailure.credentialConflict;
    case kWinAccessDenied:
      return SmbFailure.accessDenied;
    case kWinFileNotFound:
    case kWinPathNotFound:
      return SmbFailure.notFound;
    default:
      return SmbFailure.other;
  }
}

/// A status code as text for the log and the surface — never a credential.
String describeSmbStatus(int code) {
  switch (smbFailureOf(code)) {
    case SmbFailure.unreachable:
      return 'server not reachable (Win32 $code)';
    case SmbFailure.noSuchShare:
      return 'no such share on the server (Win32 $code)';
    case SmbFailure.loginRefused:
      return 'login refused (Win32 $code)';
    case SmbFailure.credentialConflict:
      return 'this Windows account is already connected to the server with '
          'other credentials; Windows allows one set per server '
          '(Win32 $code)';
    case SmbFailure.accessDenied:
      return 'access denied (Win32 $code)';
    case SmbFailure.notFound:
      return 'not found (Win32 $code)';
    case SmbFailure.other:
      return code == kWinExtendedError
          ? 'network provider error (Win32 $code)'
          : 'Win32 $code';
  }
}

// --- Target and paths --------------------------------------------------------

/// Characters Windows does not allow in a file or share name segment.
final RegExp _badSegmentChars = RegExp(r'[<>:"|?*\\/\x00-\x1F]');

/// Characters not allowed in a host name of a UNC path.
final RegExp _badHostChars = RegExp(r'[<>:"|?*\\/\s@\x00-\x1F]');

/// Characters that break the `//host/share` argument of `smbclient` or the
/// quoting of its command string. A colon stays allowed there (raw IPv6
/// address, as the Linux way accepted it before).
final RegExp _badSmbclientHostChars = RegExp(r'[<>"|?*\\/\s@\x00-\x1F]');

/// Checks one path segment. Returns the reason it is refused, or `null`.
String? smbSegmentProblem(String s) {
  if (s.isEmpty) return 'empty segment';
  if (s == '.' || s == '..') return 'segment "$s" is not allowed';
  if (_badSegmentChars.hasMatch(s)) {
    return 'segment "$s" contains a character Windows does not allow';
  }
  // Windows drops a trailing dot or space silently; the file would land
  // under another name than the one the archive records.
  if (s.endsWith('.') || s.endsWith(' ')) {
    return 'segment "$s" ends with a dot or a space';
  }
  return null;
}

/// Splits a relative remote path (`Chat/2026-09/x.jpg`, as the archive
/// manager builds it) into checked segments. A leading, trailing or
/// doubled `/` is tolerated; `\` counts as `/`. Throws
/// [ArchiveTransportException] on a refused segment.
List<String> smbRelativeSegments(String remotePath) {
  final parts = remotePath
      .replaceAll('\\', '/')
      .split('/')
      .where((p) => p.isNotEmpty)
      .toList();
  for (final p in parts) {
    final why = smbSegmentProblem(p);
    if (why != null) {
      throw ArchiveTransportException('SMB path "$remotePath" refused: $why');
    }
  }
  return parts;
}

/// The configured share as Windows addresses it.
class SmbTarget {
  /// Host name or IPv4 address.
  final String host;

  /// The share — the first segment of the configured path.
  final String share;

  /// The folder inside the share — the remaining segments; may be empty.
  final List<String> folder;

  /// The port the setting names, `null` = the default. Only `smbclient`
  /// can honour another port (`-p`); a UNC path cannot name one.
  final int? port;

  const SmbTarget(this.host, this.share, this.folder, {this.port});

  /// The folder as the prefix of every remote path inside the share: its
  /// segments joined with `/`, `''` without a folder.
  String get folderPath => folder.join('/');

  /// `\\host\share` — what the login names.
  String get shareUnc => '\\\\$host\\$share';

  /// `\\host\share\folder…` — the archive's base directory, where the
  /// marker and every remote path lie.
  String get baseUnc =>
      folder.isEmpty ? shareUnc : '$shareUnc\\${folder.join('\\')}';
}

/// The host field without surrounding space and without a leading `\\`
/// or `//`.
String _bareSmbHost(String host) {
  var h = host.trim();
  while (h.startsWith('\\') || h.startsWith('/')) {
    h = h.substring(1);
  }
  return h;
}

/// Is [path] a full address `smb://…` (any case)?
bool isSmbAddress(String path) =>
    path.trim().toLowerCase().startsWith('smb://');

/// The path field carries a full address `smb://<address host>/…`, and the
/// host field names another host.
class SmbHostConflictException extends ArchiveTransportException {
  SmbHostConflictException(this.hostField, this.addressHost)
      : super('SMB: the address in the path names host "$addressHost", '
            'the host field "$hostField"');

  /// The host field as set (without a leading `\\` or `//`).
  final String hostField;

  /// The host the address names.
  final String addressHost;
}

/// Host, path and port of a setting whose path field may carry a full
/// address `smb://host[:port]/share/folder` (owner S437 E-8).
///
/// * Without `smb://` the three come back unchanged.
/// * With it: the host comes from the address when the host field is empty
///   or names the same host (case-insensitive); another host in the field
///   throws [SmbHostConflictException]. The path becomes `share/folder`
///   (percent escapes decoded). A port in the address is taken when the
///   port field is empty or the same; another one is refused.
/// * Refused with the reason ([ArchiveTransportException]): an address that
///   cannot be read, without a host, with a user name or password in it
///   (they belong in their own fields — and must never reach a log), with
///   `?` or `#`.
({String host, String path, int? port}) resolveSmbAddress(
    String host, String path,
    {int? port}) {
  if (!isSmbAddress(path)) return (host: host, path: path, port: port);
  final Uri uri;
  try {
    uri = Uri.parse(path.trim());
  } on FormatException {
    // The text itself is not repeated: it may carry a password.
    throw ArchiveTransportException('SMB: the address in the path cannot '
        'be read');
  }
  if (uri.userInfo.isNotEmpty) {
    throw ArchiveTransportException('SMB: the address in the path carries a '
        'user name; user name and password belong in their own fields');
  }
  if (uri.hasQuery || uri.hasFragment) {
    throw ArchiveTransportException('SMB: the address in the path carries '
        '"?" or "#"');
  }
  final addressHost = uri.host;
  if (addressHost.isEmpty) {
    throw ArchiveTransportException('SMB: the address in the path names no '
        'host');
  }
  final field = _bareSmbHost(host);
  if (field.isNotEmpty && field.toLowerCase() != addressHost.toLowerCase()) {
    throw SmbHostConflictException(field, addressHost);
  }
  var p = port;
  if (uri.hasPort) {
    if (port != null && port != uri.port) {
      throw ArchiveTransportException('SMB: the address in the path names '
          'port ${uri.port}, the port field $port');
    }
    p = uri.port;
  }
  return (
    host: field.isNotEmpty ? field : addressHost,
    path: uri.pathSegments.join('/'),
    port: p,
  );
}

/// Parses host and configured path into an [SmbTarget].
///
/// * host: `nas`, `nas.local`, `192.168.1.5`; a leading `\\` or `//` is
///   dropped. For Windows a colon is refused (an IPv6 address needs the
///   `…ipv6-literal.net` form in a UNC path; a port cannot be given there);
///   for `smbclient` ([smbclient] true) it stays allowed.
/// * path: `share`, `share/sub/folder`, `/share/sub`, `\share\sub` — leading,
///   trailing and doubled separators are tolerated, the first segment is
///   the share, the rest the folder. A full address
///   `smb://host[:port]/share/folder` is accepted ([resolveSmbAddress]).
/// * port: SMB through Windows always uses 445; anything else is refused
///   instead of silently going to 445. `smbclient` takes any port (`-p`).
///
/// Throws [ArchiveTransportException] with the reason.
SmbTarget parseSmbTarget(String host, String path,
    {int? port, bool smbclient = false}) {
  final r = resolveSmbAddress(host, path, port: port);
  final h = _bareSmbHost(r.host);
  if (h.isEmpty) {
    throw ArchiveTransportException('SMB: no host is set');
  }
  if (smbclient) {
    if (_badSmbclientHostChars.hasMatch(h)) {
      throw ArchiveTransportException('SMB: host "$h" cannot be used '
          '(no slash, no space, no "@", no quote)');
    }
  } else if (_badHostChars.hasMatch(h)) {
    throw ArchiveTransportException('SMB: host "$h" cannot be used in a UNC '
        'path (no port, no colon, no slash; IPv6 only in the '
        '…ipv6-literal.net form)');
  }
  if (!smbclient && r.port != null && r.port != 445) {
    throw ArchiveTransportException('SMB on Windows always uses port 445; '
        'port ${r.port} cannot be honoured');
  }
  final segs = smbRelativeSegments(r.path);
  if (segs.isEmpty) {
    throw ArchiveTransportException('SMB: the path names no share');
  }
  return SmbTarget(h, segs.first, segs.sublist(1), port: r.port);
}

// --- The transport -----------------------------------------------------------

/// SMB/CIFS through the SMB client of Windows ([SmbSessionConnector] for the
/// login, `dart:io` on the UNC path for the files).
///
/// The marker of §21.6 is the same file as with `SmbTransport`
/// ([kShareMarkerPath], 32 random bytes), and the same limit applies: to
/// read it, Windows must log in, so a foreign machine under the address
/// sees the login attempt (user name, NTLMv2 response) but receives no
/// archived file.
///
/// The marker and every remote path lie under the CONFIGURED path —
/// `\\host\share\folder\…` — not under the share root.
class WindowsSmbTransport extends ArchiveTransport {
  WindowsSmbTransport({
    required String profileDir,
    SmbSessionConnector? connector,
    this.idleRelease = const Duration(seconds: 30),
    @visibleForTesting this.localRootForTesting,
  })  : _connector = connector ?? const MprSmbConnector(),
        _log = CLogger.get('archive-smb', profileDir: profileDir);

  final SmbSessionConnector _connector;
  final CLogger _log;

  /// How long a session the transport opened stays after the last
  /// operation before it is cancelled — nothing stays connected between
  /// archive runs (no idle traffic, §1.2 rule). One-shot, re-armed by each
  /// operation; not periodic.
  final Duration idleRelease;

  /// Probes only: the base directory is this local directory instead of
  /// `\\host\share\folder`; the connector is still called with the UNC
  /// share name.
  final String? localRootForTesting;

  SmbTarget? _target;
  String? _configError;
  String? _user;
  String? _password;

  /// The login in flight or done for this transport.
  Future<int>? _session;

  /// `true` once [_connector] reported a connection THIS transport opened
  /// (it then cancels it).
  bool _sessionOpened = false;
  Timer? _idleTimer;

  /// Shares (`\\host\share`, lower case) whose login has outlived its
  /// deadline and still hangs in a helper — process-wide, since the
  /// redirector is.
  static final Set<String> _hangingLogins = <String>{};

  @override
  ArchiveProtocol get protocol => ArchiveProtocol.smb;

  /// The parsed target, `null` when the setting cannot be used.
  SmbTarget? get target => _target;

  @override
  Future<void> connect({
    required String host,
    required String path,
    String? username,
    String? password,
    int? port,
  }) async {
    _idleTimer?.cancel();
    _target = null;
    _configError = null;
    try {
      _target = parseSmbTarget(host, path, port: port);
    } on ArchiveTransportException catch (e) {
      // Kept, not thrown: the archive treats it like an unreachable share
      // and the reason reaches the log at the first operation.
      _configError = e.message;
    }
    final u = username?.trim();
    _user = (u == null || u.isEmpty) ? null : u;
    _password = password;
    _session = null;
    _sessionOpened = false;
  }

  @override
  Future<void> disconnect() async {
    _idleTimer?.cancel();
    _idleTimer = null;
    await _release();
  }

  Future<void> _release() async {
    final t = _target;
    final opened = _sessionOpened;
    _session = null;
    _sessionOpened = false;
    if (!opened || t == null) return;
    try {
      final r = await _connector
          .cancelConnection(t.shareUnc)
          .timeout(ArchiveTransport.kMetadataTimeout);
      if (r != kWinNoError && r != kWinNotConnected) {
        _log.debug('SMB: releasing ${t.shareUnc}: ${describeSmbStatus(r)}');
      }
    } catch (e) {
      _log.debug('SMB: releasing ${t.shareUnc} did not answer: '
          '${e.runtimeType}');
    }
  }

  void _armIdleRelease() {
    _idleTimer?.cancel();
    if (!_sessionOpened) return;
    _idleTimer = Timer(idleRelease, () {
      _idleTimer = null;
      unawaited(_release());
    });
  }

  SmbTarget _requireTarget(String op) {
    final t = _target;
    if (t == null) {
      throw ArchiveTransportException(
          'SMB $op: ${_configError ?? 'not connected'}');
    }
    return t;
  }

  /// Logs in once per transport (and again after an idle release). Without
  /// a user name there is no login call: Windows connects with the
  /// logged-in account at the first file call. Throws
  /// [ArchiveTransportException] on a refused or hanging login.
  Future<void> _ensureSession(String op, Duration bound) async {
    final t = _requireTarget(op);
    _idleTimer?.cancel();
    if (_user == null) return;
    final key = t.shareUnc.toLowerCase();
    var pending = _session;
    if (pending == null) {
      if (_hangingLogins.contains(key)) {
        throw ArchiveTransportException('SMB $op: an earlier login to '
            '${t.shareUnc} has not answered yet');
      }
      final pw = _password == null
          ? null
          : Uint16List.fromList(_password!.codeUnits);
      final started = Stopwatch()..start();
      final call = _connector.addConnection(t.shareUnc,
          user: _user, password: pw);
      pending = call.timeout(bound, onTimeout: () {
        _hangingLogins.add(key);
        // When the hanging login does connect after all, nobody uses that
        // connection: it is cancelled at once, then the share is free for
        // the next login. The line says how long Windows waited.
        unawaited(call.then((late) async {
          _log.info('SMB: late login answer for ${t.shareUnc} after '
              '${started.elapsedMilliseconds} ms: '
              '${late == kWinNoError ? 'connected' : describeSmbStatus(late)}');
          if (late == kWinNoError) {
            try {
              await _connector
                  .cancelConnection(t.shareUnc)
                  .timeout(ArchiveTransport.kMetadataTimeout);
            } catch (_) {}
          }
        }, onError: (_) {}).whenComplete(() => _hangingLogins.remove(key)));
        return -1;
      }).whenComplete(() => pw?.fillRange(0, pw.length, 0));
      _session = pending;
    }
    final int code;
    try {
      code = await pending;
    } catch (e) {
      _session = null;
      throw ArchiveTransportException(
          'SMB $op: login to ${t.shareUnc} failed: ${e.runtimeType}');
    }
    if (code == kWinNoError) {
      _sessionOpened = true;
      return;
    }
    _session = null;
    if (code == -1) {
      _log.warn('SMB $op: login to ${t.shareUnc} gave no answer within '
          '${bound.inSeconds}s');
      throw ArchiveTransportException('SMB $op: login to ${t.shareUnc} '
          'timed out after ${bound.inSeconds}s');
    }
    _log.warn('SMB $op: login to ${t.shareUnc}: ${describeSmbStatus(code)}');
    throw ArchiveTransportException(
        'SMB $op: login to ${t.shareUnc}: ${describeSmbStatus(code)}');
  }

  String get _sep => localRootForTesting != null ? Platform.pathSeparator : '\\';

  String _base(SmbTarget t) => localRootForTesting ?? t.baseUnc;

  /// The local form of a remote path under the base directory.
  String _pathOf(SmbTarget t, List<String> segs) =>
      segs.isEmpty ? _base(t) : '${_base(t)}$_sep${segs.join(_sep)}';

  String _describeIo(Object e) {
    if (e is FileSystemException) {
      final os = e.osError;
      if (os != null && Platform.isWindows) {
        return describeSmbStatus(os.errorCode);
      }
      return '${e.message}${os != null ? ' (${os.message}, ${os.errorCode})' : ''}';
    }
    if (e is TimeoutException) return 'no answer';
    return '${e.runtimeType}';
  }

  /// Is [e] "the file or directory is not there"?
  static bool _isNotFound(Object e) {
    if (e is PathNotFoundException) return true;
    if (e is FileSystemException) {
      final c = e.osError?.errorCode;
      return c == kWinFileNotFound || c == kWinPathNotFound;
    }
    return false;
  }

  /// Runs one share operation: login, then [body] within [bound], then the
  /// idle release re-armed.
  Future<R> _op<R>(
      String op, Duration bound, Future<R> Function(SmbTarget t) body) async {
    final t = _requireTarget(op);
    try {
      await _ensureSession(op, bound);
      return await body(t).timeout(bound);
    } finally {
      _armIdleRelease();
    }
  }

  // --- Marker (§21.6) --------------------------------------------------------

  /// Reads the marker: its hex, `''` when the share says it is not there,
  /// `null` when the share could not be asked.
  Future<String?> _readMarker(SmbTarget t) async {
    final base = Directory(_base(t));
    final bool baseThere;
    try {
      baseThere = await base.exists().timeout(ArchiveTransport.kMetadataTimeout);
    } catch (e) {
      _log.warn('SMB marker: ${t.baseUnc} not readable: ${_describeIo(e)}');
      return null;
    }
    final f = File(_pathOf(t, kShareMarkerPath.split('/')));
    try {
      final b = await f.readAsBytes().timeout(ArchiveTransport.kMetadataTimeout);
      if (b.length != kShareMarkerBytes) return null;
      return b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    } catch (e) {
      // The folder may be missing as a whole on first use — that is "no
      // marker" only if the share itself answered (share root readable,
      // or the base folder exists).
      if (_isNotFound(e) && (baseThere || await _shareAnswers(t))) return '';
      _log.warn('SMB marker: read failed: ${_describeIo(e)}');
      return null;
    }
  }

  /// Does the share itself (not the configured folder) answer?
  Future<bool> _shareAnswers(SmbTarget t) async {
    if (localRootForTesting != null) {
      return Directory(localRootForTesting!).parent.exists();
    }
    try {
      return await Directory(t.shareUnc)
          .exists()
          .timeout(ArchiveTransport.kMetadataTimeout);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<ShareIdentityProbe> probeIdentity({required String? pinned}) async {
    final t = _target;
    if (t == null) {
      return ShareIdentityProbe.unavailable(
          _configError ?? 'SMB: not connected');
    }
    try {
      await _ensureSession('marker', ArchiveTransport.kMetadataTimeout);
    } on ArchiveTransportException catch (e) {
      _armIdleRelease();
      return ShareIdentityProbe.unavailable(e.message);
    }
    try {
      final found = await _readMarker(t);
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
      try {
        await Directory(_pathOf(t, segs.sublist(0, segs.length - 1)))
            .create(recursive: true)
            .timeout(ArchiveTransport.kMetadataTimeout);
        await _writeViaPart(_pathOf(t, segs), bytes,
            ArchiveTransport.kMetadataTimeout);
      } catch (e) {
        _log.warn('SMB marker: could not be written: ${_describeIo(e)}');
      }
      final back = await _readMarker(t);
      if (back == null || back.isEmpty) {
        return const ShareIdentityProbe.unavailable(
            'SMB marker could not be written');
      }
      return ShareIdentityProbe.presented('smb:$back',
          detail: 'marker created');
    } finally {
      _armIdleRelease();
    }
  }

  /// Writes [data] to `<path>.part`, then renames it to [path] — a reader
  /// never sees a half-written file under the final name. On failure the
  /// `.part` file is removed (best effort).
  Future<void> _writeViaPart(String path, Uint8List data, Duration bound) async {
    final part = File('$path.part');
    try {
      await part.writeAsBytes(data, flush: true).timeout(bound);
      await part.rename(path).timeout(ArchiveTransport.kMetadataTimeout);
    } catch (_) {
      unawaited(part.delete().then((_) {}, onError: (_) {}));
      rethrow;
    }
  }

  // --- Operations ------------------------------------------------------------

  @override
  Future<bool> testConnectivity({Duration? timeout}) async {
    final bound = timeout ?? ArchiveTransport.kProbeTimeout;
    if (_target == null) {
      _log.warn('SMB connectivity: ${_configError ?? 'not connected'}');
      return false;
    }
    try {
      return await _op('connectivity', bound,
          (t) => Directory(_base(t)).exists());
    } catch (e) {
      _log.debug('SMB connectivity: ${e is ArchiveTransportException ? e.message : _describeIo(e)}');
      return false;
    }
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
    final deadline = ArchiveTransport.transferTimeout(data.length);
    onProgress?.call(0, data.length);
    try {
      await _op('upload', deadline, (t) async {
        await Directory(_pathOf(t, segs.sublist(0, segs.length - 1)))
            .create(recursive: true);
        await _writeViaPart(_pathOf(t, segs), data, deadline);
      });
    } on TimeoutException {
      throw ArchiveTransportException('SMB upload timed out after '
          '${deadline.inSeconds}s (${data.length} bytes)');
    } on ArchiveTransportException {
      rethrow;
    } catch (e) {
      throw ArchiveTransportException('SMB upload failed: ${_describeIo(e)}');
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
    final deadline = ArchiveTransport.downloadTimeout;
    try {
      final data = await _op(
          'download', deadline, (t) => File(_pathOf(t, segs)).readAsBytes());
      onProgress?.call(data.length, data.length);
      return data;
    } on TimeoutException {
      throw ArchiveTransportException('SMB download timed out after '
          '${deadline.inSeconds}s ($remotePath)');
    } on ArchiveTransportException {
      rethrow;
    } catch (e) {
      throw ArchiveTransportException(
          'SMB download failed: ${_describeIo(e)}');
    }
  }

  @override
  Future<void> createDirectory(String remotePath) async {
    requireIdentity('SMB mkdir');
    final segs = smbRelativeSegments(remotePath);
    try {
      await _op('mkdir', ArchiveTransport.kMetadataTimeout,
          (t) => Directory(_pathOf(t, segs)).create(recursive: true));
    } on ArchiveTransportException {
      rethrow;
    } catch (e) {
      // As with `SmbTransport`: the failure shows at the upload, which
      // creates the folder itself.
      _log.debug('SMB mkdir: ${_describeIo(e)}');
    }
  }

  @override
  Future<bool> fileExists(String remotePath) async {
    requireIdentity('SMB stat');
    final segs = smbRelativeSegments(remotePath);
    try {
      return await _op('stat', ArchiveTransport.kMetadataTimeout,
          (t) => File(_pathOf(t, segs)).exists());
    } catch (e) {
      // Deadline or error == "not demonstrably there".
      _log.debug('SMB stat: ${e is ArchiveTransportException ? e.message : _describeIo(e)}');
      return false;
    }
  }

  @override
  Future<void> deleteFile(String remotePath) async {
    requireIdentity('SMB delete');
    final segs = smbRelativeSegments(remotePath);
    try {
      await _op('delete', ArchiveTransport.kMetadataTimeout,
          (t) => File(_pathOf(t, segs)).delete());
    } on ArchiveTransportException {
      rethrow;
    } catch (e) {
      // Not there is fine; anything else is logged — as with
      // `SmbTransport`, the caller does not evaluate the outcome.
      if (!_isNotFound(e)) _log.debug('SMB delete: ${_describeIo(e)}');
    }
  }

  @override
  Future<List<String>> listDirectory(String remotePath) async {
    requireIdentity('SMB list');
    final segs = smbRelativeSegments(remotePath);
    try {
      return await _op('list', ArchiveTransport.kMetadataTimeout, (t) async {
        final names = <String>[];
        await for (final e in Directory(_pathOf(t, segs)).list()) {
          final p = e.path;
          final i = p.lastIndexOf(_sep);
          names.add(i < 0 ? p : p.substring(i + 1));
        }
        return names;
      });
    } catch (e) {
      _log.debug('SMB list: ${e is ArchiveTransportException ? e.message : _describeIo(e)}');
      return [];
    }
  }
}
