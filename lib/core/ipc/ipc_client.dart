import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:cleona/core/calls/call_consent.dart';
import 'package:cleona/core/channels/system_channels.dart';
import 'package:cleona/core/channels/system_channel_api.dart';
import 'package:cleona/core/channels/system_channel_json.dart';
import 'package:cleona/core/ipc/ipc_channel.dart';
import 'package:cleona/core/ipc/ipc_messages.dart';
import 'package:cleona/core/ipc/ipc_probe.dart' show parseCleonaPortFile;
import 'package:cleona/core/ipc/ipc_secret.dart';
import 'package:cleona/core/ipc/ipc_video_host.dart';
import 'package:cleona/core/ipc/ipc_video_relay.dart' show VideoRelayWire;
import 'package:cleona/core/crypto/hd_wallet.dart' show HdWallet;
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/platform/windows_session.dart'
    show windowsProcessRunning;
import 'package:cleona/core/contact/contact_seed.dart'
    show ContactSeedBuilder, ContactSeedDataSource, EntrySeedCandidate;
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/core/service/bulk_cache_setting.dart'
    show bulkCacheDefaultMb;
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/core/archive/archive_config.dart'
    show ArchiveConfig, ArchiveSettingsView;
import 'package:cleona/core/archive/archive_types.dart'
    show ArchiveRetrievalStart;
import 'package:cleona/core/archive/share_identity.dart'
    show ShareIdentityState;
import 'package:cleona/core/stats/network_stats.dart';
import 'package:cleona/core/service/notification_sound_service.dart';
import 'package:cleona/core/media/link_preview_fetcher.dart';
import 'package:cleona/core/calendar/calendar_copy.dart' show PeerFreeBusy;
import 'package:cleona/core/calendar/calendar_manager.dart';
import 'package:cleona/core/polls/poll_manager.dart';
import 'package:cleona/core/identity/identity_context.dart';
import 'package:cleona/core/update/update_manifest.dart';
import 'package:cleona/core/update/binary_update_manager.dart' show BinaryUpdateState;
import 'package:cleona/core/service/app_version.dart' show kAppVersion;

/// What the GUI does when the daemon it reached runs another app version
/// (S407-E7, §22.1: daemon and GUI are one program in two processes).
enum IpcVersionAction {
  /// Same version.
  none,

  /// The daemon is newer: this GUI process still runs the code from before an
  /// update (the daemon restarted from the new bundle). The GUI restarts from
  /// disk, where the new GUI lies.
  restartGui,

  /// The daemon is older or names no version (a daemon left running while a
  /// new bundle was installed), or the GUI already restarted once and still
  /// meets a newer daemon: the GUI's bundle is the installed one, so the
  /// daemon is replaced from it — the same way a daemon without a display is
  /// replaced (`_ensureDaemonRunning`).
  replaceDaemon,
}

/// The action for a GUI of version [gui] that reached a daemon of version
/// [daemon] (`''` = the daemon named none). [guiRestarted]: this GUI process
/// was started by a version restart — a second restart would loop.
IpcVersionAction ipcVersionAction(
    {required String gui, required String daemon, required bool guiRestarted}) {
  if (daemon == gui) return IpcVersionAction.none;
  if (!guiRestarted && _versionNewer(daemon, gui)) {
    return IpcVersionAction.restartGui;
  }
  return IpcVersionAction.replaceDaemon;
}

/// Whether version [a] is newer than [b] (major.minor.patch; anything else
/// is not newer).
bool _versionNewer(String a, String b) {
  List<int>? parse(String v) {
    final m = RegExp(r'^(\d+)\.(\d+)\.(\d+)').firstMatch(v);
    if (m == null) return null;
    return [for (var i = 1; i <= 3; i++) int.parse(m.group(i)!)];
  }

  final pa = parse(a), pb = parse(b);
  if (pa == null || pb == null) return false;
  for (var i = 0; i < 3; i++) {
    if (pa[i] != pb[i]) return pa[i] > pb[i];
  }
  return false;
}

/// The daemon's events of a 1:1 call (`IpcServer`, `onIncomingCall` ff.).
const _kCallEvents = {
  'incoming_call',
  'call_accepted',
  'call_rejected',
  'call_ended',
  'call_unavailable',
};

/// The daemon's events of a group call.
const _kGroupCallEvents = {
  'incoming_group_call',
  'group_call_started',
  'group_call_ended',
};

/// IPC client that connects to the cleona-daemon via Unix Domain Socket.
/// Implements ICleonaService so the GUI can use it transparently.
class IpcClient implements ICleonaService, ContactSeedDataSource {
  final String socketPath;

  /// The secret of the connection (§22.1). Asked at every connect — a
  /// device database created anew brings a new secret, and a reconnect must
  /// use it. Default: the device database of the profile the socket lies
  /// in, opened with the master seed from the keyring
  /// (`ipc_secret.dart`).
  final Uint8List Function() _connectionSecret;

  /// The protected connection (`ipc_channel.dart`): every line in and out
  /// is sealed. `null` while not connected.
  IpcSecureLink? _link;
  int _nextRequestId = 1;
  final Map<int, Completer<IpcResponse>> _pendingRequests = {};
  bool _connected = false;

  /// Called when the daemon process is genuinely gone (lock file missing or
  /// PID dead) and reconnect retries are exhausted. GUI should exit — daemon
  /// and GUI act as one unit per CLAUDE.md §1.
  void Function()? onDaemonDied;

  /// Called when reconnect retries are exhausted but the daemon process is
  /// still alive (lock file present, PID still reachable). This typically
  /// means the daemon is mid-restart or doing slow PQ keygen. The GUI should
  /// re-arm a longer-window retry instead of exiting; otherwise a transient
  /// stall would tear down the GUI even though the daemon will be back in
  /// seconds. Architecturally distinct from `onDaemonDied`.
  void Function()? onIpcStalled;

  /// The app version the daemon named when this client last connected
  /// (`''`: it named none). See [ipcVersionAction].
  String daemonAppVersion = '';

  /// Called when a RECONNECT reached a daemon of another version than this
  /// GUI ([kAppVersion]) — typically the daemon that restarted after an
  /// update, while this process still runs the old code (S407-E7). Without
  /// it the fast reconnect would join old GUI and new daemon silently.
  void Function(String daemonVersion)? onVersionMismatch;

  // Active identity for this client connection
  String? activeIdentityId;

  late final ContactSeedBuilder _contactSeedBuilder = ContactSeedBuilder(this);
  @override
  ContactSeedBuilder get contactSeedBuilder => _contactSeedBuilder;

  // Cached state from daemon
  String _nodeIdHex = '';
  // C1: the active identity's profileDir, filled from `get_state`. Needed
  // so GUI-side bridges (AndroidCalendarBridge) can log to the SAME file
  // the daemon writes to instead of falling back to the process-log.
  String _profileDir = '';
  // §13.3.4 (B-1): until when the rescue bundle lies with its holders, ms;
  // null: no bundle in the network. Filled from `get_state`.
  int? _recoveryBundleUntilMs;
  // Welle 5/6: device identity bits (= deviceNodeIdHex + Device-KEM-PKs).
  // Filled from `get_state` snapshot; required by ContactSeed-URI generation
  // (identity_detail_screen.dart) so the receiver can run First-CR without
  // a 2D-DHT DeviceKemRecord lookup (Architecture §8.1.1).
  String _deviceNodeIdHex = '';
  Uint8List _deviceX25519Pk = Uint8List(0);
  Uint8List _deviceMlKemPk = Uint8List(0);
  Uint8List _userEd25519Pk = Uint8List(0);
  Uint8List _foundingEd25519Pk = Uint8List(0);
  String _displayName = '';
  int _port = 0;
  /// §22.7 — initial value `searching`, NOT `ready`. Before the first
  /// answer of the daemon this client knows nothing; the cautious
  /// direction is the only one that silently opens no gate.
  String _readinessState = 'searching';

  // §25.4: the partner numbers by direction. Initial value 0 and not a
  // substitute computed from `peerCount` — as long as the daemon has
  // reported nothing, "zero known" is the truth, and a surrogate would be
  // exactly the defect that `smoke_ipc_interface_completeness.dart` looks for.
  // `null` from the daemon = its delivery layer has no such number
  // (mycelium, S405 A-2) — carried as `null`, not turned into 0.
  int? _syncPartnersOutbound = 0;
  int? _syncPartnersInbound = 0;
  int _independentSyncPartners = 0;

  /// §24.4.2 — data saver mode, transmitted by the daemon.
  ///
  /// Initial values `false`/`false` and NO local recomputation: the state
  /// arises in the daemon's cover stream, this process cannot know it
  /// before it has heard it. A substitute value computed here would be
  /// exactly the constant that
  /// `smoke_ipc_interface_completeness.dart` looks for.
  bool _dataSaverActive = false;

  /// V4.2 §11.9 — source 4 on/off, transmitted by the daemon (S388). Initial
  /// value as in the host (on); the first state packet overwrites it.
  bool _externalRecordsEnabled = true;

  // ── §12.7: THE OTHER TWO NETWORK SWITCHES, ACROSS IPC (S398-W4) ────────
  //
  // Initial values are the defaults of §12.7; the first state packet
  // overwrites them. The cover reduction has two quantities: the wish and
  // whether it TAKES EFFECT (only on an unmetered link) — the display
  // shows the effect.
  bool _coverReduceEnabled = false;
  bool _coverReduceActive = false;
  bool _portMappingEnabled = true;

  /// S457 A: the door's W/LAN consent (default off) and whether it listens.
  bool _doorConsentEnabled = false;
  bool _doorActive = false;

  /// D-176 (1): public or private, and the active identity's chosen contacts.
  bool _doorPrivateEnabled = false;
  List<String> _doorPrivateContacts = const [];

  /// S461: the WebRTC door — consent, effect, stack in this build, own port.
  bool _webrtcDoorConsentEnabled = false;
  bool _webrtcDoorActive = false;
  bool _webrtcDoorAvailable = false;
  int _webrtcDoorPort = 0;

  /// §21.3.3 item 3 (S407-MASSENCACHE): the bulk-cache size in MB. Initial
  /// value is the default of D-32 for this platform — the daemon runs on the
  /// same one; the first state packet overwrites it.
  int _bulkCacheMb = bulkCacheDefaultMb(mobile: Platform.isAndroid || Platform.isIOS);

  /// Reads the switches from a state packet. A missing entry leaves the
  /// previous value standing, so that a partial packet deletes nothing.
  void _readNetworkSwitches(Map<String, dynamic> d) {
    _coverReduceEnabled =
        d['coverReduceEnabled'] as bool? ?? _coverReduceEnabled;
    _coverReduceActive = d['coverReduceActive'] as bool? ?? _coverReduceActive;
    _portMappingEnabled =
        d['portMappingEnabled'] as bool? ?? _portMappingEnabled;
    _doorConsentEnabled =
        d['doorConsentEnabled'] as bool? ?? _doorConsentEnabled;
    _doorActive = d['doorActive'] as bool? ?? _doorActive;
    _doorPrivateEnabled =
        d['doorPrivateEnabled'] as bool? ?? _doorPrivateEnabled;
    if (d['doorPrivateContacts'] case final List l) {
      _doorPrivateContacts = [for (final c in l) if (c is String) c];
    }
    _webrtcDoorConsentEnabled =
        d['webrtcDoorConsentEnabled'] as bool? ?? _webrtcDoorConsentEnabled;
    _webrtcDoorActive = d['webrtcDoorActive'] as bool? ?? _webrtcDoorActive;
    _webrtcDoorAvailable =
        d['webrtcDoorAvailable'] as bool? ?? _webrtcDoorAvailable;
    _webrtcDoorPort = d['webrtcDoorPort'] as int? ?? _webrtcDoorPort;
    _bulkCacheMb = d['bulkCacheMb'] as int? ?? _bulkCacheMb;
  }
  int _peerCount = 0;
  int _confirmedPeerCount = 0;
  int _reachablePeerCount = 0;
  bool _hasPortMapping = false;
  bool _mobileFallbackActive = false;
  bool _isRunning = false;
  String? _profilePictureBase64;
  String? _profileDescription;

  @override
  final Map<String, Conversation> conversations = {};
  List<ContactInfo> _acceptedContacts = [];
  List<ContactInfo> _pendingContacts = [];
  List<ContactInfo> _pendingOutgoingContacts = [];
  List<ContactInfo> _storedForDeliveryContacts = [];

  // Cached call state
  CallInfo? _currentCall;

  /// The identity [_currentCall] belongs to (S417 C-3b). All identities are
  /// active at once (v4_2 §4.5.1), so a call can arrive on one that is not
  /// displayed. Every call command carries this id, the daemon resolves the
  /// service by it (`IpcServer._resolveService`), and the events of this
  /// identity's call are taken although it is not the active one. Without
  /// it, "accept" went to the displayed identity, which has no call.
  String? _callIdentityId;

  /// The identity (nodeIdHex) the running 1:1 call belongs to — read by the
  /// call screen to name it (S418, C-3). Null without a call.
  String? get callIdentityId => _callIdentityId;

  // Typing indicator state
  final Set<String> _typingContacts = {};

  // Cached groups
  final Map<String, GroupInfo> _groups = {};

  // Cached channels
  final Map<String, ChannelInfo> _channels = {};

  // Cached identities list
  List<Map<String, dynamic>> _identities = [];

  /// Unread message counts per identity (identityId → count).
  /// Tracks incoming messages for non-active identities.
  final Map<String, int> identityUnreadCounts = {};

  /// Callback for GUI navigation actions triggered via IPC.
  void Function(Map<String, dynamic> data)? onGuiAction;

  // Callbacks
  @override
  void Function()? onStateChanged;
  @override
  void Function(String conversationId, UiMessage message)? onNewMessage;

  @override
  void Function(String conversationId, String messageId, TransferPhase phase,
      int percent)? onMediaTransferProgress;

  /// The last `media_transfer_progress` per message (§22.5.1). Bounded: an
  /// entry leaves at 100 % of `available`/`collecting`, the oldest gives way
  /// beyond [_kTransferProgressAtMost].
  final Map<String, TransferProgress> _transferProgress = {};
  static const int _kTransferProgressAtMost = 256;

  /// The identity each entry of [_transferProgress] belongs to (S435 D-1):
  /// a state snapshot is one identity's whole list, so only that identity's
  /// entries may be dropped when the snapshot no longer names them.
  final Map<String, String?> _transferProgressOwner = {};

  /// Records one progress value of [messageId] and hands it to the surface —
  /// the one place for the event and for the state snapshot.
  ///
  /// [done]/[total]: the parts count (S436 F2), 0/0 from a daemon that
  /// sends none — the surface then shows the percent.
  void _noteTransferProgress(String? identityId, String conversationId,
      String messageId, TransferPhase phase, int percent,
      {int done = 0, int total = 0}) {
    // `seeding 100` / `streaming 100` are followed by `available`.
    if (percent >= 100 &&
        phase != TransferPhase.seeding &&
        phase != TransferPhase.streaming) {
      _transferProgress.remove(messageId);
      _transferProgressOwner.remove(messageId);
    } else {
      final t = total < 0 ? 0 : total;
      _transferProgress[messageId] = (
        phase: phase,
        percent: percent,
        done: done.clamp(0, t),
        total: t,
      );
      _transferProgressOwner[messageId] = identityId;
      while (_transferProgress.length > _kTransferProgressAtMost) {
        final oldest = _transferProgress.keys.first;
        _transferProgress.remove(oldest);
        _transferProgressOwner.remove(oldest);
      }
    }
    onMediaTransferProgress?.call(conversationId, messageId, phase, percent);
  }

  /// §22.5.1 (S435 D-1): the running transfers of the snapshot's identity
  /// ([identityId]). A GUI that connects, switches identity or reconnects
  /// has seen no event for them; this hands them to the surface at once.
  /// An entry of this identity the snapshot no longer names has ended
  /// while no event reached us (connection gone, or a failure, which ends
  /// the record without an event): it leaves, and the surface is told so
  /// with `available 100`, the value it treats as "ended" for every phase
  /// (`TransferProgressState.report`). A daemon without the key sends no
  /// list — then nothing changes.
  void _applyTransferProgress(Object? list, String? identityId) {
    if (list is! List) return;
    final named = <String>{};
    for (final raw in list) {
      if (raw is! Map) continue;
      final id = raw['messageId'] as String? ?? '';
      final phase = TransferPhase.fromWire(raw['phase']);
      final percent = (raw['percent'] as num?)?.toInt() ?? 0;
      if (id.isEmpty || phase == null) continue;
      named.add(id);
      _noteTransferProgress(identityId, '', id, phase, percent,
          done: (raw['done'] as num?)?.toInt() ?? 0,
          total: (raw['total'] as num?)?.toInt() ?? 0);
    }
    final ended = [
      for (final e in _transferProgressOwner.entries)
        if (e.value == identityId && !named.contains(e.key)) e.key,
    ];
    for (final id in ended) {
      _transferProgress.remove(id);
      _transferProgressOwner.remove(id);
      onMediaTransferProgress?.call('', id, TransferPhase.available, 100);
    }
  }

  @override
  TransferProgress? mediaTransferProgressOf(String messageId) =>
      _transferProgress[messageId];
  @override
  void Function(String nodeIdHex, String displayName)? onContactRequestReceived;
  @override
  void Function(String nodeIdHex)? onContactAccepted;
  @override
  void Function(String groupIdHex, String groupName)? onGroupInviteReceived;
  @override
  void Function(String channelIdHex, String channelName)? onChannelInviteReceived;
  @override
  void Function(CallInfo call)? onIncomingCall;
  @override
  void Function(CallInfo call)? onCallAccepted;
  @override
  void Function(CallInfo call, String reason)? onCallRejected;
  @override
  void Function(CallInfo call)? onCallEnded;
  @override
  void Function(CallUnavailableReason reason, String diagnostic)?
      onCallUnavailable;

  IpcClient({required this.socketPath, Uint8List Function()? connectionSecret})
      : _connectionSecret = connectionSecret ??
            (() => ipcConnectionSecretForClient(ipcBaseDirOf(socketPath)));

  /// Opens the socket — Unix socket, or on Windows TCP loopback on the port
  /// in `cleona.port` — and runs the protected exchange. Throws if the
  /// endpoint is not there or the exchange fails (another secret, an
  /// endpoint of an earlier build).
  Future<IpcSecureLink> _openLink() async {
    final Socket socket;
    if (Platform.isWindows) {
      final portFile = File(socketPath.replaceAll('.sock', '.port'));
      if (!portFile.existsSync()) {
        throw const IpcChannelException('no cleona.port');
      }
      // §22.1: the port number and nothing else.
      final port = parseCleonaPortFile(portFile.readAsStringSync())?.port;
      if (port == null) {
        throw const IpcChannelException('cleona.port holds no port number');
      }
      socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
    } else {
      socket = await Socket.connect(
        InternetAddress(socketPath, type: InternetAddressType.unix),
        0,
      );
    }
    try {
      return await IpcSecureLink.open(socket, _connectionSecret());
    } catch (e) {
      try {
        socket.destroy();
      } catch (_) {}
      rethrow;
    }
  }

  bool get isConnected => _connected;
  List<Map<String, dynamic>> get identities => _identities;

  /// Connect to the daemon's IPC socket.
  /// Linux/macOS: Unix Domain Socket at socketPath.
  /// Windows: TCP loopback — the port read from cleona.port file.
  /// On both: the protected exchange of §22.1 before anything else.
  ///
  /// [reconnect]: this process was connected to the daemon before and
  /// connects anew (the connection had stalled). The foreground state is
  /// reported as such, so that the daemon does not take it for the user
  /// opening the application (§8.2; `IpcServer.onUserInterfaceOpened`).
  Future<bool> connect({bool reconnect = false}) async {
    _stopped = false;
    try {
      _link = await _openLink();
      daemonAppVersion = _link!.daemonAppVersion;
      _connected = true;
      _attachSocketListener(reconnect: reconnect);

      // Fetch initial state. Apply a hard timeout so a half-open socket
      // (kernel `bind()` happened, but the daemon's accept-loop hasn't started
      // serving yet — observed during PQ keygen on slow VMs) cannot leave the
      // GUI in a deaf "_connected=true but no responses" state. On timeout,
      // tear the connection down and let the caller fall through to
      // `_scheduleRetryConnect()`.
      try {
        await refreshState().timeout(const Duration(seconds: 5));
      } on TimeoutException {
        _connected = false;
        _link?.close();
        _link = null;
        return false;
      }
      unawaited(_refreshCalendarMirror());
      return true;
    } catch (e) {
      _connected = false;
      return false;
    }
  }

  void _attachSocketListener({bool reconnect = false}) {
    // New connection, new recipient: a daemon restarted in the meantime
    // no longer knows the reported language. Without this reset its tray
    // would stay on the system language, because the client would
    // consider the language "already reported".
    _reportedLocale = null;
    // The opened lines of the protected connection. A line that does not
    // open ends the stream with an error — the connection is gone then.
    _link!.lines.listen(
      _handleMessage,
      onError: (e) => _handleDisconnect('error: $e'),
      onDone: () => _handleDisconnect('done'),
    );
    // The same for the foreground state (§22.8 L1/L5): a new connection
    // counts as "no user interface in front" at the daemon until told.
    _reportForeground(reconnect: reconnect);
    // And for the video host (S461 V-2): a new connection carries no video
    // until this window says it does.
    _registerVideoHost();
  }

  // ── Video in a desktop call (S461 V-2) ─────────────────────────────

  IpcVideoHost? _videoHost;

  /// This window's video host: camera, codec and picture of a call run in
  /// this process (`ipc_video_host.dart`). Set by the app (`main.dart`);
  /// a probe or a test client leaves it `null` and carries no video.
  IpcVideoHost? get videoHost => _videoHost;
  set videoHost(IpcVideoHost? host) {
    _videoHost?.detach();
    _videoHost = host;
    if (_connected) _registerVideoHost();
  }

  void _registerVideoHost() {
    final host = _videoHost;
    if (host == null || !_connected || _link == null) return;
    host.attach(_sendOneWay);
    unawaited(_sendRequest(VideoRelayWire.hostRegister));
  }

  /// A request the daemon does not answer (S461 V-1): the frame way sends
  /// up to one line per video frame, and an answer per frame would double
  /// the lines for nothing. Id 0 is never a waiting request's id.
  void _sendOneWay(String command, Map<String, dynamic> params) {
    if (!_connected || _link == null) return;
    _link!.send(IpcRequest(id: 0, command: command, params: params)
        .toJsonLine());
  }

  /// Transient socket blips (systemd restart, kernel scheduling, a brief
  /// ip-monitor pause) otherwise tear the GUI down unnecessarily. Retry the
  /// connect up to 3 times with a 500 ms / 1 s / 2 s backoff before giving
  /// up and firing [onDaemonDied].
  bool _reconnecting = false;

  /// [stop] closed the link on purpose: no reconnect.
  bool _stopped = false;

  Future<void> _handleDisconnect(String reason) async {
    if (_reconnecting || _stopped) return;
    _reconnecting = true;
    _connected = false;
    // The daemon ended this window's video sessions with the connection
    // (S461 V-1); the camera here closes too.
    _videoHost?.detach();
    try {
      for (var attempt = 0; attempt < 3; attempt++) {
        await Future<void>.delayed(
            Duration(milliseconds: 500 * (1 << attempt)));
        try {
          _link = await _openLink();
          daemonAppVersion = _link!.daemonAppVersion;
          if (daemonAppVersion != kAppVersion && onVersionMismatch != null) {
            // Not this program any more: no resync against it — the GUI
            // restores one version first (S407-E7).
            _connected = true;
            _attachSocketListener(reconnect: true);
            onVersionMismatch!(daemonAppVersion);
            return;
          }
          _connected = true;
          _attachSocketListener(reconnect: true);
          // Resync state after reconnect so UI doesn't lag behind any
          // changes that landed while the socket was down.
          await refreshState();
          unawaited(_refreshCalendarMirror());
          return;
        } catch (_) {
          // try next iteration
        }
      }
      // All 3 fast-retries exhausted. Distinguish "daemon really gone"
      // (lock file missing or PID dead → onDaemonDied) from "daemon alive
      // but IPC unreachable" (mid-restart, slow PQ keygen → onIpcStalled).
      // The 3-attempt × 3.5 s backoff is too short for PQ keygen on slow
      // VMs (15–30 s observed); on a transient stall we want the higher-
      // level `_scheduleRetryConnect` (5 s × 24 = 2 min window) to take over,
      // not an immediate `exit(0)`.
      if (_isDaemonProcessAlive()) {
        onIpcStalled?.call();
      } else {
        onDaemonDied?.call();
      }
    } finally {
      _reconnecting = false;
    }
  }

  /// Is the daemon process still running according to the lock file?
  /// Best-effort: missing lock file → daemon gone; lock-file PID alive → daemon up.
  bool _isDaemonProcessAlive() {
    final lockPath = socketPath.replaceAll(
        RegExp(r'cleona\.sock$'), 'cleona.lock');
    final lockFile = File(lockPath);
    if (!lockFile.existsSync()) return false;

    int? pid;
    try {
      pid = int.tryParse(lockFile.readAsStringSync().trim());
    } catch (_) {
      // Windows: the read may fail while the daemon holds cleona.lock;
      // fall back to cleona.pid.
      try {
        final pidPath = socketPath.replaceAll(
            RegExp(r'cleona\.sock$'), 'cleona.pid');
        pid = int.tryParse(File(pidPath).readAsStringSync().trim());
      } catch (_) {}
      if (pid == null || pid <= 0) return true; // lock exists → daemon owns it
    }
    if (pid == null || pid <= 0) return false;

    try {
      if (Platform.isLinux || Platform.isMacOS) {
        return Process.runSync('kill', ['-0', '$pid']).exitCode == 0;
      }
      if (Platform.isWindows) {
        // A process probe, as `kill -0` above. Opening cleona.lock for
        // appending is no sign of life: it succeeded while the daemon ran
        // (lab run 20261206-214015, 00z4.05) — after the remote deletion of
        // the last identity the daemon stops its services and lives on.
        return windowsProcessRunning(pid);
      }
    } catch (_) {
      return true;
    }
    return true;
  }

  void _handleMessage(String line) {
    try {
      final msg = parseIpcMessage(line);
      if (msg is IpcResponse) {
        final completer = _pendingRequests.remove(msg.id);
        if (completer != null) {
          completer.complete(msg);
        }
      } else if (msg is IpcEvent) {
        _handleEvent(msg);
      }
    } catch (e) {
      // Ignore parse errors
    }
  }

  void _handleEvent(IpcEvent event) {
    // S461 V-2: the frame way of a desktop call goes to this window's video
    // host whichever identity the call belongs to — the camera and the
    // picture are this window's.
    if (VideoRelayWire.toHost.contains(event.event)) {
      _videoHost?.handleEvent(event.event, event.data);
      return;
    }
    // Binary updates live on the primary identity's service — never filter.
    final isGlobalEvent = event.event == 'update_state_changed' ||
        // §17.5: keyed by call id and peer, so another identity's call
        // cannot land on the displayed one (S461 V-2).
        event.event == 'peer_call_media_state' ||
        event.event == 'update_available' ||
        // §22.5.1 (S435 D-1): keyed by message id, so another identity's
        // transfer cannot land in the displayed bubbles; dropping it left
        // that identity's bubbles without progress after a switch.
        event.event == 'media_transfer_progress';
    // A call of another identity is that identity's: its events are handled
    // below like the active identity's (S417 C-3b).
    final isForeignCallEvent = event.identityId != null &&
        ((_kCallEvents.contains(event.event) &&
                (event.event == 'incoming_call' ||
                    event.identityId == _callIdentityId)) ||
            (_kGroupCallEvents.contains(event.event) &&
                (event.event == 'incoming_group_call' ||
                    event.identityId == _groupCallIdentityId)));
    // Event for a different identity — track unread counts
    if (!isGlobalEvent &&
        !isForeignCallEvent &&
        event.identityId != null &&
        activeIdentityId != null &&
        event.identityId != activeIdentityId) {
      if (event.event == 'new_message') {
        // Track unread for non-active identity
        final msgData = event.data['message'] as Map<String, dynamic>?;
        final isOutgoing = msgData?['isOutgoing'] as bool? ?? true;
        if (!isOutgoing) {
          identityUnreadCounts[event.identityId!] =
              (identityUnreadCounts[event.identityId!] ?? 0) + 1;
          onStateChanged?.call(); // Trigger UI refresh for badge update
        }
      } else if (event.event == 'contact_request' ||
                 event.event == 'contact_accepted') {
        // V3.1.52: Track pending CR / acceptance for non-active identity so
        // the badge counter updates and switchIdentity shows fresh state.
        identityUnreadCounts[event.identityId!] =
            (identityUnreadCounts[event.identityId!] ?? 0) + 1;
        onStateChanged?.call();
      }
      return;
    }

    switch (event.event) {
      case 'system_channels_changed':
        _systemChannels?._changed.add(null);
        return;
      case 'peer_call_media_state':
        final state = PeerCallMediaState.fromJson(event.data);
        _peerCallMediaStates['${state.callIdHex}/${state.peerUserIdHex}'] =
            state;
        onPeerCallMediaStateChanged?.call(state);
        return;
      case 'state_changed':
        // Lightweight notification — update basic fields, schedule coalesced refresh
        _readinessState =
            event.data['readiness'] as String? ?? _readinessState;
        if (event.data.containsKey('syncPartnersOutbound')) {
          _syncPartnersOutbound = event.data['syncPartnersOutbound'] as int?;
        }
        if (event.data.containsKey('syncPartnersInbound')) {
          _syncPartnersInbound = event.data['syncPartnersInbound'] as int?;
        }
        _independentSyncPartners = event.data['independentSyncPartners']
                as int? ??
            _independentSyncPartners;
        _dataSaverActive =
            event.data['dataSaverActive'] as bool? ?? _dataSaverActive;
        _externalRecordsEnabled =
            event.data['externalRecordsEnabled'] as bool? ??
                _externalRecordsEnabled;
        _readNetworkSwitches(event.data);
        _peerCount = event.data['peerCount'] as int? ?? _peerCount;
        _confirmedPeerCount = event.data['confirmedPeerCount'] as int? ?? _confirmedPeerCount;
        _reachablePeerCount = event.data['reachablePeerCount'] as int? ?? _reachablePeerCount;
        _hasPortMapping = event.data['hasPortMapping'] as bool? ?? _hasPortMapping;
        _hasSessionConfirmedPeers = event.data['hasSessionConfirmedPeers']
                as bool? ??
            _hasSessionConfirmedPeers;
        _mobileFallbackActive = event.data['mobileFallbackActive'] as bool? ?? _mobileFallbackActive;
        _isRunning = event.data['isRunning'] as bool? ?? _isRunning;
        onStateChanged?.call();
        _scheduleRefresh();
        break;
      case 'new_message':
        final convId = event.data['conversationId'] as String;
        final msgData = event.data['message'] as Map<String, dynamic>;
        final message = UiMessage.fromJson(msgData);
        // Update local state. Mirror daemon's `_addMessageToConversation`
        // pattern (cleona_service.dart:4400 — `conversations.putIfAbsent`):
        // if the conversation doesn't exist yet on the GUI side because the
        // initial `refreshState()` is still pending or this is a brand-new
        // contact whose conversation hasn't been pulled, create a placeholder
        // entry so the incoming message is not silently dropped from the
        // GUI cache. Display fields (displayName, profile picture) get
        // populated by the next `refreshState()` triggered via _scheduleRefresh.
        final conv = conversations.putIfAbsent(convId, () => Conversation(
          id: convId,
          displayName: convId.length >= 8 ? convId.substring(0, 8) : convId,
        ));
        // In the daemon's order (by `timestamp`, `_addMessageToConversation`):
        // a message that waited behind a file (§9.4, S398-W5) stands after it
        // here too, even when it came first.
        var at = conv.messages.length;
        while (at > 0 &&
            conv.messages[at - 1].timestamp.isAfter(message.timestamp)) {
          at--;
        }
        conv.messages.insert(at, message);
        conv.lastActivity = message.timestamp;
        if (!message.isOutgoing) conv.unreadCount++;
        onNewMessage?.call(convId, message);
        onStateChanged?.call();
        // Pull authoritative state so the placeholder gets the real
        // displayName / profile picture / config from the daemon.
        _scheduleRefresh();
        break;
      case 'media_transfer_progress':
        final tpConvId = event.data['conversationId'] as String? ?? '';
        final tpMsgId = event.data['messageId'] as String? ?? '';
        final tpPhase = TransferPhase.fromWire(event.data['phase']);
        final tpPercent = (event.data['percent'] as num?)?.toInt() ?? 0;
        if (tpPhase == null || tpMsgId.isEmpty) break;
        _noteTransferProgress(
            event.identityId, tpConvId, tpMsgId, tpPhase, tpPercent,
            done: (event.data['done'] as num?)?.toInt() ?? 0,
            total: (event.data['total'] as num?)?.toInt() ?? 0);
        break;
      case 'archive_retrieve_progress':
        final arId = event.data['messageId'] as String? ?? '';
        if (arId.isEmpty) break;
        onArchiveRetrieveProgress?.call(
          arId,
          (event.data['bytesTransferred'] as num?)?.toInt() ?? 0,
          (event.data['totalBytes'] as num?)?.toInt() ?? 0,
        );
        break;
      case 'transcription_status':
        // §21.7 model download in the daemon (S405 A-6).
        onTranscriptionStatusChanged
            ?.call(TranscriptionStatus.fromJson(event.data));
        break;
      case 'translation_status':
        // §21.7a model download in the daemon.
        onTranslationStatusChanged
            ?.call(TranslationModelStatus.fromJson(event.data));
        break;
      case 'archive_retrieve_done':
        final adId = event.data['messageId'] as String? ?? '';
        if (adId.isEmpty) break;
        onArchiveRetrieveDone?.call(adId, event.data['ok'] as bool? ?? false);
        // The tier of the message changed in the daemon's archive view.
        _scheduleRefresh();
        break;
      case 'read_receipt':
        final rrConvId = event.data['conversationId'] as String;
        final rrMsgId = event.data['messageId'] as String;
        final rrConv = conversations[rrConvId];
        if (rrConv != null) {
          for (final m in rrConv.messages) {
            if (m.id == rrMsgId && m.isOutgoing) {
              // S390: read marker, not a delivery state (§9.1 lists four).
              m.readByRecipient = true;
              break;
            }
          }
        }
        onStateChanged?.call();
        break;
      case 'contact_request':
        onContactRequestReceived?.call(
          event.data['nodeIdHex'] as String,
          event.data['displayName'] as String,
        );
        refreshState();
        break;
      case 'contact_accepted':
        onContactAccepted?.call(event.data['nodeIdHex'] as String);
        refreshState();
        break;
      case 'group_invite':
        final gid = event.data['groupIdHex'] as String;
        final gname = event.data['groupName'] as String;
        onGroupInviteReceived?.call(gid, gname);
        refreshState();
        break;
      case 'channel_invite':
        final chid = event.data['channelIdHex'] as String;
        final chname = event.data['channelName'] as String;
        onChannelInviteReceived?.call(chid, chname);
        refreshState();
        break;
      case 'jury_request':
        // AP-5a: the list itself also rides getStateSnapshot(); this case only
        // makes it IMMEDIATE and finally fires the declared callback. Merging
        // by juryId (not append) keeps a repeated event idempotent and keeps
        // the entry consistent with what the next snapshot will bring.
        final jr = JuryRequest.fromJson(Map<String, dynamic>.from(event.data));
        final merged = List<JuryRequest>.from(_pendingJuryRequests);
        final at = merged.indexWhere((r) => r.juryId == jr.juryId);
        if (at >= 0) {
          merged[at] = jr;
        } else {
          merged.add(jr);
        }
        _pendingJuryRequests = List<JuryRequest>.unmodifiable(merged);
        onJuryRequestReceived?.call(jr);
        onStateChanged?.call();
        break;
      case 'incoming_call':
        _currentCall = CallInfo.fromJson(event.data);
        _callIdentityId = event.identityId ?? activeIdentityId;
        onIncomingCall?.call(_currentCall!);
        onStateChanged?.call();
        break;
      case 'call_accepted':
        _currentCall = CallInfo.fromJson(event.data);
        _callIdentityId = event.identityId ?? _callIdentityId;
        onCallAccepted?.call(_currentCall!);
        onStateChanged?.call();
        break;
      case 'call_rejected':
        final call = CallInfo.fromJson(event.data);
        final reason = event.data['reason'] as String? ?? 'rejected';
        _currentCall = null;
        _callIdentityId = null;
        onCallRejected?.call(call, reason);
        onStateChanged?.call();
        break;
      case 'call_ended':
        final call = CallInfo.fromJson(event.data);
        _currentCall = null;
        _callIdentityId = null;
        _peerCallMediaStates
            .removeWhere((k, _) => k.startsWith('${call.callId}/'));
        onCallEnded?.call(call);
        onStateChanged?.call();
        break;
      case 'call_unavailable':
        // An unknown name (a newer daemon) still says "no call" — the
        // general reason, never silence. The diagnostic line is not sent.
        onCallUnavailable?.call(
            CallUnavailableReason.values
                    .asNameMap()[event.data['reason']] ??
                CallUnavailableReason.noMediaPath,
            '');
        break;
      case 'incoming_group_call':
        _currentGroupCall = GroupCallInfo.fromJson(event.data);
        _groupCallIdentityId = event.identityId ?? activeIdentityId;
        onIncomingGroupCall?.call(_currentGroupCall!);
        onStateChanged?.call();
        break;
      case 'group_call_started':
        _currentGroupCall = GroupCallInfo.fromJson(event.data);
        _groupCallIdentityId = event.identityId ?? _groupCallIdentityId;
        onGroupCallStarted?.call(_currentGroupCall!);
        onStateChanged?.call();
        break;
      case 'group_call_ended':
        final call = GroupCallInfo.fromJson(event.data);
        _currentGroupCall = null;
        _groupCallIdentityId = null;
        _peerCallMediaStates
            .removeWhere((k, _) => k.startsWith('${call.callId}/'));
        onGroupCallEnded?.call(call);
        onStateChanged?.call();
        break;
      case 'gui_action':
        onGuiAction?.call(event.data);
        break;
      case 'calendar_invite':
        final senderHex = event.data['senderNodeIdHex'] as String;
        final eventId = event.data['eventId'] as String;
        final title = event.data['title'] as String;
        onCalendarInviteReceived?.call(senderHex, eventId, title);
        unawaited(_refreshCalendarMirror());
        break;
      case 'calendar_rsvp':
        final eventId = event.data['eventId'] as String;
        final responderHex = event.data['responderNodeIdHex'] as String;
        final statusIdx = event.data['status'] as int? ?? 0;
        final status = RsvpStatus.values[statusIdx.clamp(0, RsvpStatus.values.length - 1)];
        // The daemon took the answer into the event; the mirror the event
        // card reads takes it too, or the card keeps the old count.
        _calendarManager.setRsvp(eventId, responderHex, status);
        onCalendarRsvpReceived?.call(eventId, responderHex, status);
        onStateChanged?.call();
        break;
      case 'calendar_event_updated':
        final eventId = event.data['eventId'] as String;
        onCalendarEventUpdated?.call(eventId);
        unawaited(_refreshCalendarMirror());
        break;
      case 'calendar_reminder':
        final eventId = event.data['eventId'] as String;
        final title = event.data['title'] as String;
        final minutesBefore = event.data['minutesBefore'] as int;
        onCalendarReminderDue?.call(eventId, title, minutesBefore);
        break;
      case 'calendar_sync_completed':
        onCalendarSyncCompleted?.call(event.data);
        break;
      case 'calendar_sync_google_connected':
        onCalendarSyncGoogleConnected?.call(
            event.data['accountEmail'] as String? ?? '');
        break;
      case 'calendar_sync_google_error':
        onCalendarSyncGoogleError?.call(
            event.data['error'] as String? ?? 'unknown error');
        break;
      case 'calendar_sync_conflict_pending':
        onCalendarSyncConflictPending?.call(event.data);
        break;
      case 'poll_created':
        final pollId = event.data['pollId'] as String? ?? '';
        final groupId = event.data['groupId'] as String? ?? '';
        final question = event.data['question'] as String? ?? '';
        onPollCreated?.call(pollId, groupId, question);
        fetchPolls(groupIdHex: groupId);
        onStateChanged?.call();
        break;
      case 'poll_tally_updated':
        final pollId = event.data['pollId'] as String? ?? '';
        onPollTallyUpdated?.call(pollId);
        fetchPolls();
        onStateChanged?.call();
        break;
      case 'poll_state_changed':
        final pollId = event.data['pollId'] as String? ?? '';
        onPollStateChanged?.call(pollId);
        fetchPolls();
        onStateChanged?.call();
        break;
      case 'devices_updated':
        final devList = event.data['devices'] as List<dynamic>? ?? const [];
        _devices = devList
            .map((d) => DeviceRecord.fromJson(d as Map<String, dynamic>))
            .toList();
        _localDeviceId = event.data['localDeviceId'] as String? ?? _localDeviceId;
        onDevicesUpdated?.call();
        onStateChanged?.call();
        break;
      case 'identity_removed':
        // S466 L-IDGONE: the daemon removed an identity — deleted by another
        // client or on another own device (Type 17, §14.7). If this client
        // showed it, the daemon already moved this connection to
        // `activeIdentityId`; the window follows ([onIdentityRemoved]).
        final removed = event.data['removedIdentityId'] as String? ?? '';
        final next = event.data['activeIdentityId'] as String?;
        if (removed.isEmpty) break;
        _identities = _identities
            .where((i) => i['identityId'] != removed)
            .toList();
        identityUnreadCounts.remove(removed);
        final wasShown = activeIdentityId == removed;
        if (wasShown && next != null) activeIdentityId = next;
        onIdentityRemoved?.call(removed, wasShown ? next : null);
        onStateChanged?.call();
        break;
      case 'key_rotation_pending_contact':
        final contactHex = event.data['contactNodeIdHex'] as String? ?? '';
        final pendingCount = (event.data['pendingCount'] as num?)?.toInt() ?? 0;
        onKeyRotationPendingExpired?.call(contactHex, pendingCount);
        break;
      case 'contact_identity_rotated':
        // SR-1 (§7.4b step 6 / §8.3): a contact emergency-rotated; the
        // verification level was reset. Surface the key-change warning.
        final contactHex = event.data['contactNodeIdHex'] as String? ?? '';
        final displayName = event.data['displayName'] as String? ?? '';
        final wasVerified = event.data['wasVerified'] as bool? ?? false;
        onContactIdentityRotated?.call(contactHex, displayName, wasVerified);
        onStateChanged?.call();
        break;
      case 'contact_key_fork':
        // §4.5.4 (S398, E-A9): two successors of one key of a contact.
        final forkContactHex = event.data['contactNodeIdHex'] as String? ?? '';
        final forkDisplayName = event.data['displayName'] as String? ?? '';
        onContactKeyFork?.call(forkContactHex, forkDisplayName);
        onStateChanged?.call();
        break;
      case 'rotation_co_auth_warning':
        // §7.5: rotation without device quorum — possible Primary theft.
        final coAuthContactHex = event.data['contactNodeIdHex'] as String? ?? '';
        final coAuthDisplayName = event.data['displayName'] as String? ?? '';
        final tokensPresent = event.data['tokensPresent'] as int? ?? 0;
        final tokensRequired = event.data['tokensRequired'] as int? ?? 0;
        onRotationCoAuthWarning?.call(
            coAuthContactHex, coAuthDisplayName, tokensPresent, tokensRequired);
        onStateChanged?.call();
        break;
      case 'rotation_rejection_alert':
        // §7.5: a linked device actively rejected a rotation.
        final rejectContactHex = event.data['contactNodeIdHex'] as String? ?? '';
        final rejectDisplayName = event.data['displayName'] as String? ?? '';
        onRotationRejectionAlert?.call(rejectContactHex, rejectDisplayName);
        onStateChanged?.call();
        break;
      case 'nat_wizard_triggered':
        // §25.9: the daemon holds an offer of the assistant; home_screen
        // takes it (`takeNatWizardOffer`) and shows the dialog.
        onNatWizardTriggered?.call();
        break;
      case 'nat_wizard_user_requested':
        // User-initiated (connection-icon tap) — bypass the GUI's
        // auto-trigger latch so the dialog always opens on demand.
        onNatWizardUserRequested?.call();
        break;
      case 'rotation_approval_request':
        // §7.5: the Primary wants a Device-Sig countersignature — for an
        // Emergency Key Rotation or for a device-set change, told apart by
        // `approvalKind`. The GUI must ask the user, naming the right
        // occasion; ignoring the event means nothing is sent back, which is
        // the safe default.
        final rotationHashHex = event.data['rotationHashHex'] as String? ?? '';
        final rotationRequesterHex =
            event.data['requestingDeviceIdHex'] as String? ?? '';
        // A daemon that predates the field sends no `approvalKind`;
        // `fromWireName` maps that to `keyRotation`, which is what such a
        // daemon could only ever have meant.
        final approvalKind = RotationApprovalKind.fromWireName(
            event.data['approvalKind'] as String?);
        final newDeviceNodeIdHexes =
            (event.data['newDeviceNodeIdHexes'] as List<dynamic>? ?? const [])
                .whereType<String>()
                .toList();
        if (rotationHashHex.isNotEmpty) {
          onRotationApprovalRequest?.call(rotationHashHex,
              rotationRequesterHex, approvalKind, newDeviceNodeIdHexes);
        }
        break;
      case 'update_available':
        final manifestData = event.data['manifest'] as Map<String, dynamic>?;
        final inNetwork = event.data['inNetworkAvailable'] as bool? ?? false;
        if (manifestData != null) {
          final manifest = UpdateManifest.fromJson(manifestData);
          if (manifest != null) {
            onUpdateAvailable?.call(manifest, inNetwork);
          }
        }
        break;
      case 'update_state_changed':
        final stateIdx = event.data['state'] as int? ?? 0;
        final progress = (event.data['progress'] as num?)?.toDouble() ?? 0.0;
        if (stateIdx >= 0 && stateIdx < BinaryUpdateState.values.length) {
          onUpdateStateChanged?.call(BinaryUpdateState.values[stateIdx], progress);
        }
        break;
    }
  }

  void _applyStateSnapshot(Map<String, dynamic> state) {
    _nodeIdHex = state['nodeIdHex'] as String? ?? _nodeIdHex;
    _profileDir = state['profileDir'] as String? ?? _profileDir;
    // null is a value here ("no bundle"), not "field missing".
    _recoveryBundleUntilMs = state['recoveryBundleUntil'] as int?;
    _deviceNodeIdHex = state['deviceNodeIdHex'] as String? ?? _deviceNodeIdHex;
    final dxkB64 = state['deviceX25519PkB64'] as String? ?? state['dxkB64'] as String?;
    if (dxkB64 != null && dxkB64.isNotEmpty) {
      try { _deviceX25519Pk = base64Decode(dxkB64); } catch (_) {}
    }
    final dmkB64 = state['deviceMlKemPkB64'] as String? ?? state['dmkB64'] as String?;
    if (dmkB64 != null && dmkB64.isNotEmpty) {
      try { _deviceMlKemPk = base64Decode(dmkB64); } catch (_) {}
    }
    final epB64 = state['userEd25519PkB64'] as String?;
    if (epB64 != null && epB64.isNotEmpty) {
      try { _userEd25519Pk = base64Decode(epB64); } catch (_) {}
    }
    // SR-2: founding anchor; old daemons without the field → getter falls
    // back to ep (correct for never-rotated identities, which is all a
    // pre-SR-2 daemon can host under the stable-anchor model).
    final fpB64 = state['foundingEd25519PkB64'] as String?;
    if (fpB64 != null && fpB64.isNotEmpty) {
      try { _foundingEd25519Pk = base64Decode(fpB64); } catch (_) {}
    }
    _displayName = state['displayName'] as String? ?? _displayName;
    _port = state['port'] as int? ?? _port;
    _readinessState = state['readiness'] as String? ?? _readinessState;
    if (state.containsKey('syncPartnersOutbound')) {
      _syncPartnersOutbound = state['syncPartnersOutbound'] as int?;
    }
    if (state.containsKey('syncPartnersInbound')) {
      _syncPartnersInbound = state['syncPartnersInbound'] as int?;
    }
    _independentSyncPartners =
        state['independentSyncPartners'] as int? ?? _independentSyncPartners;
    _dataSaverActive = state['dataSaverActive'] as bool? ?? _dataSaverActive;
    _externalRecordsEnabled =
        state['externalRecordsEnabled'] as bool? ?? _externalRecordsEnabled;
    _readNetworkSwitches(state);
    _peerCount = state['peerCount'] as int? ?? _peerCount;
    _confirmedPeerCount = state['confirmedPeerCount'] as int? ?? _confirmedPeerCount;
    _reachablePeerCount = state['reachablePeerCount'] as int? ?? _reachablePeerCount;
    // AP-5a: sticky — a daemon without the field must not clear the latch.
    _hasSessionConfirmedPeers =
        state['hasSessionConfirmedPeers'] as bool? ?? _hasSessionConfirmedPeers;
    final startedMs = state['nodeStartedAtMs'] as int?;
    if (startedMs != null) {
      _nodeStartedAt = DateTime.fromMillisecondsSinceEpoch(startedMs);
    }
    _mobileFallbackActive = state['mobileFallbackActive'] as bool? ?? _mobileFallbackActive;
    _isRunning = state['isRunning'] as bool? ?? _isRunning;
    final ev = state['enrolment'] as Map<String, dynamic>?;
    if (ev != null) _enrolmentView = EnrolmentView.fromJson(ev);
    final dv = state['distress'] as Map<String, dynamic>?;
    _distressView = dv == null ? const DistressView() : DistressView.fromJson(dv);
    final ud = state['userDevices'] as Map<String, dynamic>?;
    if (ud != null) _userDevices = UserDevicesView.fromJson(ud);
    _profilePictureBase64 = state['profilePicture'] as String?;
    _profileDescription = state['profileDescription'] as String?;
    // AP-5a: absent on a pre-AP-5a daemon -> keep the previous list rather
    // than clearing it, so an older daemon degrades to today's empty list
    // instead of dropping entries the event path may have delivered.
    final juryList = state['pendingJuryRequests'] as List<dynamic>?;
    if (juryList != null) {
      _pendingJuryRequests = juryList
          .map((e) => JuryRequest.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(growable: false);
    }
    final ms = state['mediaSettings'] as Map<String, dynamic>?;
    if (ms != null) _mediaSettings = MediaSettings.fromJson(ms);
    final lps = state['linkPreviewSettings'] as Map<String, dynamic>?;
    if (lps != null) _linkPreviewSettings = LinkPreviewSettings.fromJson(lps);
    _masterMute = state['masterMute'] as bool? ?? _masterMute;
    _notificationWithoutContent =
        state['notificationWithoutContent'] as bool? ??
            _notificationWithoutContent;
    final gds = state['guiDeviceSettings'] as Map?;
    if (gds != null) _guiDeviceSettings = Map<String, dynamic>.from(gds);
    final ns = state['notificationSettings'] as Map<String, dynamic>?;
    if (ns != null) _notificationSoundService.updateSettings(NotificationSettings.fromJson(ns));

    // Network info for QR code generation
    final ips = state['localIps'] as List<dynamic>?;
    if (ips != null) _localIps = ips.cast<String>();
    _publicIp = state['publicIp'] as String?;

    // Identity-derivation skew (see HdWallet.identityDerivationFingerprint).
    // A daemon that predates the field leaves this `unknown` — absence is not
    // disagreement, and reporting it as one would cry wolf on every rollout
    // where the daemon lags by one build.
    final daemonFp = state['identityDerivationFp'] as String?;
    _identityDerivationSkew = IdentityDerivationSkew.classify(daemonFp);
    if (_identityDerivationSkew == IdentityDerivationSkew.mismatch) {
      // Once, not per snapshot: state_changed arrives continuously and this
      // condition does not clear by itself — it needs a redeploy.
      if (!_skewLoggedOnce) {
        _skewLoggedOnce = true;
        CLogger.get('ipc-client', profileDir: profileDir).error(
            'Identity derivation skew: daemon mints UserIDs as $daemonFp, this '
            'GUI as ${HdWallet.identityDerivationFingerprint}. The two halves '
            'of the app are from different builds; every UserID the daemon '
            'reports is one this GUI cannot reproduce. No ContactSeed can be '
            'vouched for until both halves are redeployed together.');
      }
    }
    _publicPort = state['publicPort'] as int?;

    // Multi-Device (§26)
    final devList = state['devices'] as List<dynamic>?;
    if (devList != null) {
      _devices = devList
          .map((d) => DeviceRecord.fromJson(d as Map<String, dynamic>))
          .toList();
    }
    _localDeviceId = state['localDeviceId'] as String? ?? _localDeviceId;
    // §24.4.3: the transition state of the device lockouts. If the field
    // is missing, the daemon is older than this change — then KEEP the
    // previous list instead of emptying it: in the display an empty list
    // means "no transition is running", and that would be a statement an
    // old daemon never made.
    final lockJson = state['deviceLockouts'] as List<dynamic>?;
    if (lockJson != null) {
      _deviceLockouts = lockJson
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList(growable: false);
    }
    // §14.9.2 (S422): the co-signing round; `null` = none open.
    final round = state['coSignRound'];
    _coSignRound =
        round is Map ? Map<String, dynamic>.from(round) : null;
    // §14.6.3 (S422): an older daemon sends none — then nothing runs.
    final rec = state['reconcile'];
    _reconcile = rec is Map
        ? Map<String, dynamic>.from(rec)
        : const {'running': false, 'olderHistory': []};

    // Update active identity
    if (state['activeIdentityId'] != null) {
      activeIdentityId = state['activeIdentityId'] as String;
    }

    // §22.5.1 (S435 D-1): after the active identity — the snapshot is that
    // identity's (`get_state` answers for it, `switch_active` and
    // `create_identity` set it before applying).
    _applyTransferProgress(state['transferProgress'], activeIdentityId);

    // Update identities list
    final idList = state['identities'] as List<dynamic>?;
    if (idList != null) {
      _identities = idList.map((e) => Map<String, dynamic>.from(e as Map)).toList();
    }

    // Initialize unread counts from server snapshot (don't overwrite higher local counts)
    final serverUnread = state['identityUnreadCounts'] as Map<String, dynamic>?;
    if (serverUnread != null) {
      for (final entry in serverUnread.entries) {
        final serverCount = entry.value as int? ?? 0;
        final localCount = identityUnreadCounts[entry.key] ?? 0;
        if (serverCount > localCount) {
          identityUnreadCounts[entry.key] = serverCount;
        }
      }
    }

    // Catch up on pending update state from daemon
    final manifestData = state['updateManifest'] as Map<String, dynamic>?;
    if (manifestData != null) {
      final manifest = UpdateManifest.fromJson(manifestData);
      if (manifest != null) {
        final stateIdx = state['updateState'] as int? ?? 0;
        final progress = (state['updateProgress'] as num?)?.toDouble() ?? 0.0;
        final inNetwork = stateIdx >= BinaryUpdateState.downloading.index;
        onUpdateAvailable?.call(manifest, inNetwork);
        if (stateIdx >= 0 && stateIdx < BinaryUpdateState.values.length) {
          onUpdateStateChanged?.call(BinaryUpdateState.values[stateIdx], progress);
        }
      }
    }

    // Update conversations
    final convMap = state['conversations'] as Map<String, dynamic>?;
    if (convMap != null) {
      conversations.clear();
      for (final entry in convMap.entries) {
        conversations[entry.key] = Conversation.fromJson(
          {'id': entry.key, ...(entry.value as Map<String, dynamic>)},
        );
      }
    }

    // Update contacts
    final accepted = state['acceptedContacts'] as List<dynamic>?;
    if (accepted != null) {
      _acceptedContacts = accepted
          .map((c) => ContactInfo.fromJson(c as Map<String, dynamic>))
          .toList();
    }

    final pending = state['pendingContacts'] as List<dynamic>?;
    if (pending != null) {
      _pendingContacts = pending
          .map((c) => ContactInfo.fromJson(c as Map<String, dynamic>))
          .toList();
    }

    final pendingOut = state['pendingOutgoingContacts'] as List<dynamic>?;
    if (pendingOut != null) {
      _pendingOutgoingContacts = pendingOut
          .map((c) => ContactInfo.fromJson(c as Map<String, dynamic>))
          .toList();
    }

    final storedForDelivery =
        state['storedForDeliveryContacts'] as List<dynamic>?;
    if (storedForDelivery != null) {
      _storedForDeliveryContacts = storedForDelivery
          .map((c) => ContactInfo.fromJson(c as Map<String, dynamic>))
          .toList();
    }

    // Update groups
    final groupsData = state['groups'] as Map<String, dynamic>?;
    if (groupsData != null) {
      _groups.clear();
      for (final e in groupsData.entries) {
        _groups[e.key] = GroupInfo.fromJson(e.value as Map<String, dynamic>);
      }
    }

    // §16.2.2 (S403, V2): the removed-from marks ride the same snapshot.
    final removedFrom = state['groupsRemovedFrom'] as List<dynamic>?;
    if (removedFrom != null) {
      _removedFromGroups
        ..clear()
        ..addAll(removedFrom.cast<String>());
    }
    // §16.2.1 (S407 group list): where no anonymous poll can be built.
    final noAnonymous = state['anonymousPollsImpossible'] as List<dynamic>?;
    if (noAnonymous != null) {
      _anonymousPollsImpossible
        ..clear()
        ..addAll(noAnonymous.cast<String>());
    }
    // §18.4.2 option B (S457): where a new anonymous poll gets a vote box.
    final voteBox = state['voteBoxPossible'] as List<dynamic>?;
    if (voteBox != null) {
      _voteBoxPossible
        ..clear()
        ..addAll(voteBox.cast<String>());
    }
    // §16.3, §8.1 (S446 K8a): the public channels that cannot be collected.
    final cannotCollect = state['channelsCannotCollect'] as List<dynamic>?;
    if (cannotCollect != null) {
      _channelsCannotCollect
        ..clear()
        ..addAll(cannotCollect.cast<String>());
    }

    // Update channels
    final channelsData = state['channels'] as Map<String, dynamic>?;
    if (channelsData != null) {
      _channels.clear();
      for (final e in channelsData.entries) {
        _channels[e.key] = ChannelInfo.fromJson(e.value as Map<String, dynamic>);
      }
    }

    // The snapshot is the ACTIVE identity's. A call of another identity is
    // not in it and must not be wiped by it (S417 C-3b) — [refreshState]
    // reads that call from its own identity.
    if (_callIdentityId == null || _callIdentityId == activeIdentityId) {
      final callData = state['currentCall'] as Map<String, dynamic>?;
      _currentCall = callData != null ? CallInfo.fromJson(callData) : null;
      _callIdentityId = _currentCall != null ? activeIdentityId : null;
      // The speaker button follows the route the daemon's voice session
      // reports (S438), not a value the GUI assumed.
      final speaker = state['isSpeakerEnabled'];
      if (speaker is bool) _isSpeakerEnabled = speaker;
    }

    if (_groupCallIdentityId == null ||
        _groupCallIdentityId == activeIdentityId) {
      final groupCallData = state['currentGroupCall'] as Map<String, dynamic>?;
      _currentGroupCall = groupCallData != null
          ? GroupCallInfo.fromJson(groupCallData)
          : null;
      _groupCallIdentityId =
          _currentGroupCall != null ? activeIdentityId : null;
    }

    // §11/G-11: the start peer candidates of the NODE. If the key is
    // missing, the last state stays instead of jumping to empty — a
    // partial snapshot must not rob the QR code of its `s=`.
    final candidates = state['entrySeedCandidates'] as List<dynamic>?;
    if (candidates != null) {
      _entrySeedCandidates = <EntrySeedCandidate>[
        for (final k in candidates)
          if (k is Map<String, dynamic>)
            EntrySeedCandidate(
              nodeIdHex: k['n'] as String? ?? '',
              addresses: (k['a'] as List<dynamic>? ?? const [])
                  .whereType<String>()
                  .toList(growable: false),
              expiryMs: k['x'] as int? ?? 0,
            ),
      ];
    }

    // Update typing contacts
    final typing = state['typingContacts'] as List<dynamic>?;
    if (typing != null) {
      _typingContacts.clear();
      _typingContacts.addAll(typing.cast<String>());
    }
  }

  /// Check if a contact is currently typing.
  bool isContactTyping(String nodeIdHex) => _typingContacts.contains(nodeIdHex);

  /// The language chosen in the GUI, as `main.dart` reports it.
  ///
  /// Owner decision V-10-a = b (09.09.2026): the daemon is to show the
  /// tray state text in THIS language, not in that of the operating
  /// system.
  String? _uiLocale;

  /// What of it has already arrived at the daemon.
  ///
  /// The comparison is the whole reason why no additional traffic arises
  /// here: the field hangs on the next request that the client makes
  /// anyway, and after that on none any more. On a new connection it is
  /// reset ([_attachSocketListener]) — a newly started daemon does not
  /// have the old state.
  String? _reportedLocale;

  String? get uiLocale => _uiLocale;

  /// Reports the GUI language. Costs NOTHING in itself — it travels with
  /// the next request that is due anyway.
  ///
  /// MEASURED LIMIT, explicitly named (price of variant b): until the next
  /// request the tray stays on the old state, and until the first GUI
  /// start on the system language — permanently on a server without a
  /// GUI. That is the accepted price for no round trip of its own and no
  /// timer being added (work rule 5).
  set uiLocale(String? code) {
    if (code == _uiLocale) return;
    _uiLocale = code;
  }

  Future<IpcResponse> _sendRequest(String command, {
    Map<String, dynamic> params = const {},
    String? identityId,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (!_connected || _link == null) {
      return IpcResponse(id: -1, success: false, error: 'Not connected');
    }

    final id = _nextRequestId++;
    // Only as long as the daemon does not yet have the state — after that
    // the field is `null` and the request as long as before.
    final locale = _uiLocale != _reportedLocale ? _uiLocale : null;
    final request = IpcRequest(
      id: id,
      command: command,
      params: params,
      identityId: identityId,
      uiLocale: locale,
    );
    final completer = Completer<IpcResponse>();
    _pendingRequests[id] = completer;

    try {
      _link!.send(request.toJsonLine());
      // ONLY after the successful write — otherwise a language would count
      // as reported that never left the socket.
      if (locale != null) _reportedLocale = locale;
    } catch (e) {
      _pendingRequests.remove(id);
      return IpcResponse(id: id, success: false, error: '$e');
    }

    // Timeout after 10 seconds unless the command waits longer by design
    // (§12.4: `invitation_card_way_in`).
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pendingRequests.remove(id);
        return IpcResponse(id: id, success: false, error: 'Timeout');
      },
    );
  }

  /// Fetch full state from daemon.
  Timer? _refreshTimer;
  DateTime _lastRefreshAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _refreshDebounce = Duration(seconds: 1);
  static const Duration _refreshMaxStaleness = Duration(seconds: 2);

  /// Debounced refresh: coalesces multiple state_changed events into one
  /// get_state call. B-33: the debounce was reset by every state_changed event,
  /// so a continuous traffic storm could starve refreshState() indefinitely and
  /// leave `conversations` stale. Cap it — once it has been >2s since the last
  /// actual refresh, fire immediately instead of rescheduling.
  void _scheduleRefresh() {
    if (DateTime.now().difference(_lastRefreshAt) >= _refreshMaxStaleness) {
      _refreshTimer?.cancel();
      _refreshTimer = null;
      unawaited(refreshState());
      return;
    }
    _refreshTimer?.cancel();
    _refreshTimer = Timer(_refreshDebounce, () async {
      await refreshState();
    });
  }

  /// Fetch full state from daemon.
  Future<void> refreshState() async {
    _lastRefreshAt = DateTime.now(); // B-33: advance the staleness clock
    final resp = await _sendRequest('get_state');
    if (resp.success) {
      _applyStateSnapshot(resp.data);
      await _refreshCallsOfOtherIdentity();
      onStateChanged?.call();
    }
  }

  /// S417 C-3b: a call that belongs to an identity other than the active
  /// one is read from that identity (`get_call_state` /
  /// `get_group_call_state` with its id) — the state snapshot does not
  /// carry it. Local IPC only, and only while such a call exists.
  Future<void> _refreshCallsOfOtherIdentity() async {
    final callId = _callIdentityId;
    if (callId != null && callId != activeIdentityId) {
      final r = await _sendRequest('get_call_state', identityId: callId);
      if (r.success && _callIdentityId == callId) {
        final data = r.data['currentCall'] as Map<String, dynamic>?;
        _currentCall = data != null ? CallInfo.fromJson(data) : null;
        if (_currentCall == null) _callIdentityId = null;
      }
    }
    final groupId = _groupCallIdentityId;
    if (groupId != null && groupId != activeIdentityId) {
      final r = await _sendRequest('get_group_call_state', identityId: groupId);
      if (r.success && _groupCallIdentityId == groupId) {
        final data = r.data['currentGroupCall'] as Map<String, dynamic>?;
        _currentGroupCall = data != null ? GroupCallInfo.fromJson(data) : null;
        if (_currentGroupCall == null) _groupCallIdentityId = null;
      }
    }
  }

  /// Switch to a different identity — instant, no reconnect needed.
  Future<bool> switchIdentity(String identityId) async {
    final resp = await _sendRequest('switch_active', params: {
      'identityId': identityId,
    });
    if (resp.success) {
      activeIdentityId = identityId;
      identityUnreadCounts.remove(identityId); // Clear badge for now-active identity
      _applyStateSnapshot(resp.data);
      // The release marks belonged to the previous identity (§18.1.5).
      _freeBusyReleased.clear();
      onStateChanged?.call();
      // The mirror held the previous identity's events.
      unawaited(_refreshCalendarMirror());
      return true;
    }
    return false;
  }

  /// How long the window waits for the daemon's answer to `create_identity`.
  /// Creating is an action with a duration of its own (keys, opening the
  /// identity's stores), not a race: measured 14 s on a slow lab VM (S467
  /// L1-1) against the 10 s every other command gets. The bound only ends
  /// "the daemon never answers"; until then the window shows the creating
  /// chip.
  static const Duration kIdentityCreateWait = Duration(seconds: 120);

  /// Create a new identity at runtime via daemon IPC.
  /// Returns the new identity's nodeIdHex, or null on failure.
  Future<String?> createIdentity(String displayName) async {
    final resp = await _sendRequest('create_identity', params: {
      'displayName': displayName,
    }, timeout: kIdentityCreateWait);
    if (resp.success) {
      final newId = resp.data['identityId'] as String?;
      if (newId != null) {
        activeIdentityId = newId;
        _applyStateSnapshot(resp.data);
        onStateChanged?.call();
      }
      return newId;
    }
    return null;
  }

  /// Delete an identity at runtime (stops service, unregisters from node).
  Future<bool> deleteIdentity(String nodeIdHex) async {
    final resp = await _sendRequest('delete_identity', params: {
      'identityId': nodeIdHex,
    });
    if (resp.success) {
      if (activeIdentityId == nodeIdHex) {
        final newActiveId = resp.data['activeIdentityId'] as String?;
        if (newActiveId != null) activeIdentityId = newActiveId;
      }
      _applyStateSnapshot(resp.data);
      onStateChanged?.call();
    }
    return resp.success;
  }

  /// List all identities with their status.
  Future<List<Map<String, dynamic>>> listIdentities() async {
    final resp = await _sendRequest('list_identities');
    if (resp.success) {
      final list = resp.data['identities'] as List<dynamic>? ?? [];
      _identities = list.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      return _identities;
    }
    return [];
  }


  // ── ICleonaService implementation ─────────────────────────────────

  @override
  String get nodeIdHex => _nodeIdHex;
  @override
  String get profileDir => _profileDir;
  @override
  DateTime? get recoveryBundleValidUntil => _recoveryBundleUntilMs == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(_recoveryBundleUntilMs!);
  @override
  String get deviceNodeIdHex => _deviceNodeIdHex;
  @override
  Uint8List get deviceX25519Pk => _deviceX25519Pk;
  @override
  Uint8List get deviceMlKemPk => _deviceMlKemPk;
  @override
  Uint8List get userEd25519Pk => _userEd25519Pk;
  @override
  Uint8List get foundingEd25519Pk =>
      _foundingEd25519Pk.isNotEmpty ? _foundingEd25519Pk : _userEd25519Pk;
  @override
  String get displayName => _displayName;
  @override
  int get port => _port;
  /// §22.7.2, normative: the same value as in the daemon, fed from the
  /// state — no constant, no `null`, no local recomputation from
  /// `peerCount`. The guard
  /// `smoke_ipc_interface_completeness.dart` checks exactly that.
  @override
  String get readinessState => _readinessState;
  @override
  int? get syncPartnersOutbound => _syncPartnersOutbound;
  @override
  int? get syncPartnersInbound => _syncPartnersInbound;
  @override
  int get independentSyncPartners => _independentSyncPartners;

  /// §24.4.2, transmitted — no constant, no local recomputation.
  @override
  bool get dataSaverActive => _dataSaverActive;

  /// §11.9, transmitted — no constant.
  @override
  bool get externalRecordsEnabled => _externalRecordsEnabled;

  @override
  bool get coverReduceEnabled => _coverReduceEnabled;

  @override
  bool get coverReduceActive => _coverReduceActive;

  @override
  bool get portMappingEnabled => _portMappingEnabled;

  @override
  bool get doorConsentEnabled => _doorConsentEnabled;

  @override
  bool get doorActive => _doorActive;

  @override
  bool get doorPrivateEnabled => _doorPrivateEnabled;

  @override
  List<String> get doorPrivateContacts => _doorPrivateContacts;

  @override
  bool get webrtcDoorConsentEnabled => _webrtcDoorConsentEnabled;

  @override
  bool get webrtcDoorActive => _webrtcDoorActive;

  @override
  bool get webrtcDoorAvailable => _webrtcDoorAvailable;

  @override
  int get webrtcDoorPort => _webrtcDoorPort;

  @override
  int get bulkCacheMb => _bulkCacheMb;

  @override
  int get peerCount => _peerCount;
  @override
  int get confirmedPeerCount => _confirmedPeerCount;
  @override
  int get reachablePeerCount => _reachablePeerCount;
  @override
  bool get hasPortMapping => _hasPortMapping;
  // AP-5a: the daemon holds a monotonic latch (cleona_node.dart:577, only
  // ever set to true). `_confirmedPeerCount > 0` was a live comparison and a
  // different predicate: when the counter fell back to 0, PEER-GATE G-3
  // flipped back on daemon platforms while it stayed latched in-process. The
  // `||` keeps a pre-AP-5a daemon (which does not send the field) at exactly
  // today's behaviour instead of regressing it to a constant false.
  //
  // NUMBER RANGE, added in S361. This "G-3" is NOT the gap G-3
  // (§13 recovery) from the gap bookkeeping. It is the peer gate G-3 from
  // the gate inventory in the deleted plan `docs/MIGRATION_V3_TO_V4_0_MYZEL.md`
  // (git `e5ce37ece`, line 8639: `contact_seed.dart isReady`) — a different number range
  // that uses the same digits. Distinguishing mark: the gap bookkeeping
  // always writes the word "Luecke" (gap) in front. This peer gate has
  // meanwhile been done: `contact_seed.dart:970` today reads
  // `isReady => _source.readinessState == kReadinessReady`, without an
  // address condition — exactly the target state required in the table.
  IdentityDerivationSkew _identityDerivationSkew = IdentityDerivationSkew.unknown;
  bool _skewLoggedOnce = false;
  @override
  IdentityDerivationSkew get identityDerivationSkew => _identityDerivationSkew;
  bool _hasSessionConfirmedPeers = false;
  @override
  bool get hasSessionConfirmedPeers =>
      _hasSessionConfirmedPeers || _confirmedPeerCount > 0;
  DateTime? _nodeStartedAt;
  @override
  DateTime? get nodeStartedAt => _nodeStartedAt;
  bool get mobileFallbackActive => _mobileFallbackActive;
  @override
  bool get isRunning => _isRunning;
  // B-4b (§14.6.1, D-39, D-40): the enrolment, from the `get_state` snapshot.
  EnrolmentView _enrolmentView = const EnrolmentView();

  @override
  EnrolmentView get enrolmentView => _enrolmentView;

  // D-99 (§14.9.2): the devices of the user, from the `get_state` snapshot.
  UserDevicesView _userDevices = const UserDevicesView();

  @override
  UserDevicesView get userDevices => _userDevices;

  /// §14.6.1 step 4: dismisses the joined-device notice of [deviceIdHex].
  @override
  Future<bool> enrolmentJoinedSeen(String deviceIdHex) async =>
      (await _sendRequest('enrolment_joined_seen',
              params: {'deviceId': deviceIdHex}))
          .success;

  @override
  Future<bool> enrolmentRecoverNow() async =>
      (await _sendRequest('enrolment_recover_now')).success;

  @override
  Future<bool> enrolmentRetiredSeen() async =>
      (await _sendRequest('enrolment_retired_seen')).success;

  // §13.4 (D-160, S448 Notruf P5): the distress call, from the snapshot.
  DistressView _distressView = const DistressView();

  @override
  DistressView get distressView => _distressView;

  @override
  Future<bool> distressTakeBack(List<String>? contactHexes) async =>
      (await _sendRequest('distress_take_back',
              params: {'contacts': ?contactHexes}))
          .success;

  @override
  Future<bool> distressAnswer(String callHex, bool confirm) async =>
      (await _sendRequest('distress_answer',
              params: {'call': callHex, 'confirm': confirm}))
          .success;

  @override
  Future<bool> distressOwnWarningSeen() async =>
      (await _sendRequest('distress_own_seen')).success;

  @override
  Future<bool> distressAddBack(
          String groupHex, String contactHex, bool send) async =>
      (await _sendRequest('distress_add_back',
              params: {'group': groupHex, 'contact': contactHex, 'send': send}))
          .success;

  @override
  Future<bool> identityRunNameIndex(int index) async =>
      (await _sendRequest('identity_run_name_index', params: {'index': index}))
          .success;

  @override
  Future<bool> identityRunEnd() async =>
      (await _sendRequest('identity_run_end')).success;
  // sec-h5 §8.2 / T11 + follow-up task 2026-04-26: reducedMode is a per-session
  // flag toggled by the GUI splash. On Desktop the splash runs in this GUI
  // process while CleonaService lives in the daemon — we mirror the bool
  // locally (so the [ReducedModeBanner] in home_screen renders) AND push it
  // to the daemon via [setReducedModeSession] so user-message Send/Receive
  // is gated daemon-side. Reset by daemon restart (splash will re-show).
  bool _reducedMode = false;
  @override
  bool get reducedMode => _reducedMode;

  /// Tell the daemon to enter/leave reducedMode for this session and mirror
  /// the flag locally. Returns true on success.
  Future<bool> setReducedModeSession(bool enabled) async {
    final resp = await _sendRequest('set_reduced_mode_session',
        params: {'enabled': enabled});
    if (resp.success) {
      _reducedMode = enabled;
    }
    return resp.success;
  }

  @override
  List<ContactInfo> get acceptedContacts => _acceptedContacts;
  @override
  List<ContactInfo> get pendingContacts => _pendingContacts;
  @override
  List<ContactInfo> get pendingOutgoingContacts => _pendingOutgoingContacts;

  @override
  List<ContactInfo> get storedForDeliveryContacts => _storedForDeliveryContacts;

  @override
  ContactInfo? getContact(String nodeIdHex) {
    // S299: _storedForDeliveryContacts belongs in this aggregation. Without
    // it a contact whose CR a seed peer had accepted was not resolvable in
    // the GUI process at all — not merely missing from a list.
    for (final c in [
      ..._acceptedContacts,
      ..._pendingContacts,
      ..._pendingOutgoingContacts,
      ..._storedForDeliveryContacts
    ]) {
      if (c.nodeIdHex == nodeIdHex) return c;
    }
    return null;
  }

  @override
  List<Conversation> get sortedConversations {
    final list = conversations.values.toList();
    list.sort((a, b) => b.lastActivity.compareTo(a.lastActivity));
    return list;
  }

  @override
  Future<UiMessage?> sendTextMessage(String recipientUserIdHex, String text, {String? replyToMessageId, String? replyToText, String? replyToSender}) async {
    final resp = await _sendRequest('send_text', params: {
      'recipientId': recipientUserIdHex,
      'text': text,
      'replyToMessageId': ?replyToMessageId,
      'replyToText': ?replyToText,
      'replyToSender': ?replyToSender,
    });
    if (resp.success) {
      final msg = UiMessage(
        id: resp.data['messageId'] as String? ?? '',
        conversationId: recipientUserIdHex,
        senderNodeIdHex: _nodeIdHex,
        text: text,
        timestamp: DateTime.now(),
        type: UiMessageType.text,
        // AP-4 (§5.1c, finding 1): here stood `MessageStatus.sent` — derived
        // from the success of an IPC round trip, i.e. from an observation
        // about the own socket connection to the daemon and not about the
        // network. `sent` has been dropped; the switch does not end at the
        // IPC boundary. The authoritative value comes anyway with the next
        // `refreshState()`/`new_message` from the daemon.
        status: MessageStatus.resting,
        isOutgoing: true,
      );
      return msg;
    }
    return null;
  }

  @override
  Future<UiMessage?> sendMediaMessage(String conversationId, String filePath,
      {bool consent = false}) async {
    final resp = await _sendRequest('send_media', params: {
      'conversationId': conversationId,
      'filePath': filePath,
      'consent': consent,
    });
    if (resp.success) {
      await refreshState();
      return UiMessage(
        id: resp.data['messageId'] as String? ?? '',
        conversationId: conversationId,
        senderNodeIdHex: _nodeIdHex,
        text: filePath.split('/').last,
        timestamp: DateTime.now(),
        type: UiMessageType.file,
        // AP-4 (§5.1c, finding 1): here stood `MessageStatus.sent` — derived
        // from the success of an IPC round trip, i.e. from an observation
        // about the own socket connection to the daemon and not about the
        // network. `sent` has been dropped; the switch does not end at the
        // IPC boundary. The authoritative value comes anyway with the next
        // `refreshState()`/`new_message` from the daemon.
        status: MessageStatus.resting,
        isOutgoing: true,
        filePath: filePath,
        mediaState: MediaDownloadState.completed,
      );
    }
    return null;
  }

  @override
  Future<bool> acceptMediaDownload(String conversationId, String messageId) async {
    final resp = await _sendRequest('accept_media_download', params: {
      'conversationId': conversationId,
      'messageId': messageId,
    });
    return resp.success;
  }

  @override
  Future<bool> editMessage(String conversationId, String messageId, String newText) async {
    final resp = await _sendRequest('edit_message', params: {
      'conversationId': conversationId,
      'messageId': messageId,
      'newText': newText,
    });
    if (resp.success) {
      // Apply locally
      ensureLoaded(conversationId);
      final conv = conversations[conversationId];
      if (conv != null) {
        final msg = conv.messages.where((m) => m.id == messageId).firstOrNull;
        if (msg != null) {
          msg.text = newText;
          msg.editedAt = DateTime.now();
        }
      }
      onStateChanged?.call();
    }
    return resp.success;
  }

  @override
  Future<bool> deleteMessage(String conversationId, String messageId) async {
    final resp = await _sendRequest('delete_message', params: {
      'conversationId': conversationId,
      'messageId': messageId,
    });
    if (resp.success) {
      // Apply locally
      final conv = conversations[conversationId];
      if (conv != null) {
        ensureLoaded(conversationId);
        // As in the daemon (§21.5.2): nothing of the message stays in this
        // process either — no entry, no file path, no preview image.
        conv.messages.removeWhere((m) => m.id == messageId);
      }
      onStateChanged?.call();
    }
    return resp.success;
  }

  // ── THE SECOND CLOCK HAS FALLEN (S390, finding B-4) ─────────────────
  //
  // Here stood `checkExpiredMessages`, word for word the same check as in
  // `cleona_service_msgstate.dart::_checkAndMarkExpired` — built twice,
  // once in the daemon and once in the UI, and the comment next to it
  // itself warned that both halves had to carry the same deadline and
  // the same set of states. Both are gone: §9.3 allows no clock that
  // gives up a message, and `expired` as a fifth state next to the four
  // of §9.1 has been dropped without replacement.

  @override
  Future<UiMessage?> resendFailedMessage(
      String conversationId, String messageId) async {
    // Find the original text, then re-send via sendTextMessage.
    final conv = conversations[conversationId];
    if (conv == null) return null;
    ensureLoaded(conversationId);
    final original =
        conv.messages.where((m) => m.id == messageId).firstOrNull;
    if (original == null || original.status != MessageStatus.failed) {
      return null;
    }
    // A file is never sent again (§9.3, D-34, S398-W1): this path would
    // send its NAME as a text and drop the file's entry.
    if (original.isMedia) return null;
    // A group or channel post goes again only to the members whose leg
    // failed, and nothing is erased (owner decision 30.10.2026, S410 "B") —
    // the daemon knows which legs failed (`UiMessage.legFailedBy`).
    if (conv.isGroup || conv.isChannel) {
      final resp = await _sendRequest('resend_failed_legs', params: {
        'conversationId': conversationId,
        'messageId': messageId,
      });
      onStateChanged?.call();
      return resp.success ? original : null;
    }
    // §9.3: the old entry goes out, the new attempt gets a new identifier
    // via sendTextMessage.
    ensureLoaded(conversationId);
    conv.messages.removeWhere((m) => m.id == messageId);
    onStateChanged?.call();
    return sendTextMessage(
      conversationId,
      original.text,
      replyToMessageId: original.replyToMessageId,
      replyToText: original.replyToText,
      replyToSender: original.replyToSender,
    );
  }

  @override
  Future<void> sendReaction({required String conversationId, required String messageId, required String emoji, required bool remove}) async {
    await _sendRequest('send_reaction', params: {
      'conversationId': conversationId,
      'messageId': messageId,
      'emoji': emoji,
      'remove': remove,
    });
    onStateChanged?.call();
  }

  @override
  Future<bool> updateChatConfig(String conversationId, ChatConfig config) async {
    final resp = await _sendRequest('update_chat_config', params: {
      'conversationId': conversationId,
      'config': config.toJson(),
    });
    if (resp.success) {
      // Don't set config locally — state refresh from daemon will provide correct state
      // (for DMs: pending proposal, for groups: directly applied)
      onStateChanged?.call();
    }
    return resp.success;
  }

  @override
  Future<bool> updateGroupProfile(String conversationId,
      {String? name,
      String? description,
      bool setPicture = false,
      String? pictureBase64}) async {
    final resp = await _sendRequest('update_group_profile', params: {
      'conversationId': conversationId,
      'name': ?name,
      'description': ?description,
      if (setPicture) 'setPicture': true,
      'pictureBase64': ?pictureBase64,
    });
    if (resp.success) onStateChanged?.call();
    return resp.success;
  }

  @override
  void updateConversationNotifications(String conversationId, {bool? enabled, String? soundName}) {
    _sendRequest('update_conversation_notifications', params: {
      'conversationId': conversationId,
      'enabled': ?enabled,
      'soundName': ?soundName,
    });
  }

  @override
  Future<bool> acceptConfigProposal(String conversationId) async {
    final resp = await _sendRequest('accept_config_proposal', params: {
      'conversationId': conversationId,
    });
    if (resp.success) onStateChanged?.call();
    return resp.success;
  }

  @override
  Future<bool> rejectConfigProposal(String conversationId) async {
    final resp = await _sendRequest('reject_config_proposal', params: {
      'conversationId': conversationId,
    });
    if (resp.success) onStateChanged?.call();
    return resp.success;
  }

  @override
  void toggleFavorite(String conversationId) {
    _sendRequest('toggle_favorite', params: {'conversationId': conversationId});
    final conv = conversations[conversationId];
    if (conv != null) {
      conv.isFavorite = !conv.isFavorite;
      onStateChanged?.call();
    }
  }

  @override
  void sendTypingIndicator(String conversationId) {
    _sendRequest('send_typing', params: {'conversationId': conversationId});
  }

  @override
  void markConversationRead(String conversationId) {
    _sendRequest('mark_read', params: {'conversationId': conversationId});
    final conv = conversations[conversationId];
    if (conv != null) conv.unreadCount = 0;
  }

  /// Fetches the history of a conversation from the service (S366, stage B).
  ///
  /// The state that the service sends of its own accord carries only the
  /// most recent message per conversation — that is the preview for the
  /// list. Whoever opens the chat calls this once; afterwards the history
  /// stands in `conversations[id].messages` as before.
  ///
  /// The second call is cheap, but not free (one round over the socket):
  /// `messagesLoaded` records that it has already happened.
  // NO @override: `ensureLoadedAsync` stands in NO interface —
  // `ICleonaService` only declares `ensureLoaded`/`ensureAllLoaded`. The
  // method is the client's own promise to wait for the socket.
  Future<void> ensureLoadedAsync(String conversationId) async {
    final conv = conversations[conversationId];
    if (conv == null || conv.messagesLoaded) return;
    final answer = await _sendRequest('load_history',
        params: {'conversationId': conversationId});
    if (!answer.success) {
      CLogger.get('ipc-client', profileDir: profileDir)
          .warn('load_history($conversationId): ${answer.error}');
      return; // Do NOT mark as loaded — otherwise empty counts as history.
    }
    final list = (answer.data['messages'] as List<dynamic>?) ?? const [];
    conv.messages
      ..clear()
      ..addAll(list
          .map((m) => UiMessage.fromJson(m as Map<String, dynamic>)));
    conv.messagesLoaded = true;
    onStateChanged?.call();
  }

  /// The synchronous version of the interface. On the client side the
  /// history cannot come synchronously — it lies at the other end of a
  /// socket. The call triggers the reloading and returns immediately; the
  /// UI redraws as soon as it is there (`onStateChanged`). Whoever NEEDS
  /// the history for certain takes [ensureLoadedAsync].
  @override
  void ensureLoaded(String conversationId) {
    unawaited(ensureLoadedAsync(conversationId));
  }

  @override
  void ensureAllLoaded() {
    // On the client that is N rounds over the socket. Today there is no
    // caller for it — the two operations that need the whole inventory
    // (archive run, recovery answer) run in the SERVICE. The body
    // nevertheless stands here and does the right thing instead of
    // throwing: an interface whose fulfilment depends on the side would
    // be harder to use than one that costs N rounds.
    for (final id in conversations.keys.toList()) {
      ensureLoaded(id);
    }
  }

  // ── FOREGROUND STATE GOES TO THE DAEMON (§22.8 L1, L5) ────────────────
  //
  // Sound and system notification are made in the daemon process, and the
  // layers that suppress them ask "is the user interface in front, and
  // which chat is open". Only this process knows that. Both values are
  // kept here as well, so that a new connection (daemon restarted) is told
  // again — see [_attachSocketListener].
  bool _appResumed = true;
  String? _activeConversationId;

  /// Tells the daemon the foreground state and the open chat.
  ///
  /// [reconnect]: the state is the one this client had before its connection
  /// broke — the user has not opened anything (V4.2 §8.2). The daemon takes
  /// the state over and asks no post box for it; without the mark a flapping
  /// connection would cost one query per reconnect.
  void _reportForeground({bool reconnect = false}) {
    _sendRequest('set_app_resumed', params: {
      'resumed': _appResumed,
      'visible': _appResumed || windowVisible,
      if (reconnect) 'reconnect': true,
    });
    _sendRequest('set_active_conversation',
        params: {'conversationId': ?_activeConversationId});
  }

  @override
  void setActiveConversationId(String? conversationId) {
    _activeConversationId = conversationId;
    _sendRequest('set_active_conversation',
        params: {'conversationId': ?conversationId});
  }

  @override
  void setAppResumed(bool isResumed, {bool triggerNodeHarvest = true}) {
    // `triggerNodeHarvest` has no subject here: the node stands in the
    // DAEMON, not in this process — the UI has none on which it could
    // harvest, and the daemon's node was never away.
    _appResumed = isResumed;
    _sendRequest('set_app_resumed',
        params: {'resumed': isResumed, 'visible': isResumed || windowVisible});
  }

  /// Whether the window can be seen while it is NOT in the foreground: `true`
  /// for a window that only lost the input focus, `false` for one that is
  /// hidden or minimised. Set by the life-cycle observer BEFORE
  /// [setAppResumed]; it travels with that request, there is none of its
  /// own. The daemon asks the post box when a window appears, not when one
  /// that was visible all along gets the focus back (V4.2 §8.2;
  /// `IpcServer._applyForeground`).
  bool windowVisible = true;

  @override
  Future<UiMessage?> forwardMessage(String sourceConversationId, String messageId, String targetConversationId,
      {bool consent = false}) async {
    final resp = await _sendRequest('forward_message', params: {
      'sourceConversationId': sourceConversationId,
      'messageId': messageId,
      'targetConversationId': targetConversationId,
      'consent': consent,
    });
    if (resp.success) onStateChanged?.call();
    return resp.success ? UiMessage(
      id: resp.data['messageId'] as String? ?? '',
      conversationId: targetConversationId,
      senderNodeIdHex: nodeIdHex,
      text: '',
      timestamp: DateTime.now(),
      type: UiMessageType.text,
      isOutgoing: true,
    ) : null;
  }

  @override
  Map<String, GroupInfo> get groups => _groups;

  // §16.2.2 (S403, V2): the groups this device was REMOVED from, taken from
  // the state snapshot (`groupsRemovedFrom`) — the mark lives in the
  // daemon's store and crosses the IPC trench only with the snapshot.
  final Set<String> _removedFromGroups = {};

  @override
  bool isRemovedFromGroup(String conversationId) =>
      _removedFromGroups.contains(conversationId);

  // §16.2.1, §18.4.3 (S407 group list): taken from the state snapshot.
  final Set<String> _anonymousPollsImpossible = {};

  @override
  bool anonymousPollPossible(String conversationId) =>
      !_anonymousPollsImpossible.contains(conversationId);

  // §18.4.2 option B (S457): taken from the state snapshot.
  final Set<String> _voteBoxPossible = {};

  @override
  bool voteBoxPossible(String conversationId) =>
      _voteBoxPossible.contains(conversationId);

  // §16.3, §8.1 (S446 K8a): taken from the state snapshot.
  final Set<String> _channelsCannotCollect = {};

  @override
  bool channelCannotCollect(String channelIdHex) =>
      _channelsCannotCollect.contains(channelIdHex);

  @override
  Map<String, ChannelInfo> get channels => _channels;

  @override
  Future<String?> createGroup(String name, List<String> memberNodeIdHexList) async {
    final resp = await _sendRequest('create_group', params: {
      'name': name,
      'memberIds': memberNodeIdHexList,
    });
    if (resp.success) {
      await refreshState();
      return resp.data['groupIdHex'] as String?;
    }
    return null;
  }

  @override
  Future<UiMessage?> sendGroupTextMessage(String groupIdHex, String text, {String? replyToMessageId, String? replyToText, String? replyToSender}) async {
    final resp = await _sendRequest('send_group_text', params: {
      'groupIdHex': groupIdHex,
      'text': text,
      'replyToMessageId': ?replyToMessageId,
      'replyToText': ?replyToText,
      'replyToSender': ?replyToSender,
    });
    if (resp.success) {
      return UiMessage(
        id: resp.data['messageId'] as String? ?? '',
        conversationId: groupIdHex,
        senderNodeIdHex: _nodeIdHex,
        text: text,
        timestamp: DateTime.now(),
        type: UiMessageType.text,
        // AP-4 (§5.1c, finding 1): here stood `MessageStatus.sent` — derived
        // from the success of an IPC round trip, i.e. from an observation
        // about the own socket connection to the daemon and not about the
        // network. `sent` has been dropped; the switch does not end at the
        // IPC boundary. The authoritative value comes anyway with the next
        // `refreshState()`/`new_message` from the daemon.
        status: MessageStatus.resting,
        isOutgoing: true,
      );
    }
    return null;
  }

  @override
  Future<bool> leaveGroup(String groupIdHex, {String via = 'unknown'}) async {
    final resp = await _sendRequest('leave_group', params: {
      'groupIdHex': groupIdHex,
      'via': via,
    });
    if (resp.success) await refreshState();
    return resp.success;
  }

  @override
  Future<bool> answerGroupAloneQuestion(String groupIdHex,
      {required bool delete}) async {
    final resp = await _sendRequest('answer_group_alone_question', params: {
      'groupIdHex': groupIdHex,
      'delete': delete,
    });
    if (resp.success) await refreshState();
    return resp.success;
  }

  @override
  Future<bool> joinGroup(String groupIdHex) async {
    final resp = await _sendRequest('join_group', params: {
      'groupIdHex': groupIdHex,
    });
    if (resp.success) await refreshState();
    return resp.success;
  }

  @override
  Future<bool> inviteToGroup(String groupIdHex, String memberNodeIdHex) async {
    final resp = await _sendRequest('invite_to_group', params: {
      'groupIdHex': groupIdHex,
      'memberNodeIdHex': memberNodeIdHex,
    });
    if (resp.success) await refreshState();
    return resp.success;
  }

  @override
  Future<bool> setMemberRole(String groupIdHex, String memberNodeIdHex, String role) async {
    final resp = await _sendRequest('set_member_role', params: {
      'groupIdHex': groupIdHex,
      'memberNodeIdHex': memberNodeIdHex,
      'role': role,
    });
    if (resp.success) await refreshState();
    return resp.success;
  }

  @override
  Future<bool> removeMemberFromGroup(String groupIdHex, String memberNodeIdHex) async {
    final resp = await _sendRequest('remove_member', params: {
      'groupIdHex': groupIdHex,
      'memberNodeIdHex': memberNodeIdHex,
    });
    if (resp.success) await refreshState();
    return resp.success;
  }

  // ── Channel IPC methods ───────────────────────────────────────

  @override
  Future<String?> createChannel(String name, List<String> subscriberNodeIdHexList, {
    bool isPublic = false,
    bool isAdult = true,
    String language = 'de',
    String category = 'general',
    String? description,
    String? pictureBase64,
  }) async {
    final resp = await _sendRequest('create_channel', params: {
      'name': name,
      'subscriberIds': subscriberNodeIdHexList,
      'isPublic': isPublic,
      'isAdult': isAdult,
      'language': language,
      if (category != 'general') 'category': category,
      'description': ?description,
      'pictureBase64': ?pictureBase64,
    });
    if (resp.success) {
      await refreshState();
      return resp.data['channelIdHex'] as String?;
    }
    return null;
  }

  @override
  Future<UiMessage?> sendChannelPost(String channelIdHex, String text) async {
    final resp = await _sendRequest('send_channel_post', params: {
      'channelIdHex': channelIdHex,
      'text': text,
    });
    if (resp.success) {
      return UiMessage(
        id: resp.data['messageId'] as String? ?? '',
        conversationId: channelIdHex,
        senderNodeIdHex: _nodeIdHex,
        text: text,
        timestamp: DateTime.now(),
        type: UiMessageType.channelPost,
        // AP-4 (§5.1c, finding 1): here stood `MessageStatus.sent` — derived
        // from the success of an IPC round trip, i.e. from an observation
        // about the own socket connection to the daemon and not about the
        // network. `sent` has been dropped; the switch does not end at the
        // IPC boundary. The authoritative value comes anyway with the next
        // `refreshState()`/`new_message` from the daemon.
        status: MessageStatus.resting,
        isOutgoing: true,
      );
    }
    return null;
  }

  // ── Retrieval of an archived original (§21.6, S398-W4) ─────────────
  //
  // The daemon had the command and both events since S392/B4; this client
  // had neither a method nor a `case`, so the placeholder tile was never
  // tappable on Linux, Windows and macOS.

  @override
  void Function(String messageId, int bytesTransferred, int totalBytes)?
      onArchiveRetrieveProgress;

  @override
  void Function(String messageId, bool ok)? onArchiveRetrieveDone;

  @override
  Future<({ArchiveRetrievalStart start, String? error})>
      requestArchiveRetrieval(String messageId) async {
    final resp = await _sendRequest('archive_retrieve', params: {
      'messageId': messageId,
    });
    if (!resp.success) {
      return (start: ArchiveRetrievalStart.unavailable, error: resp.error);
    }
    final running = resp.data['alreadyRunning'] as bool? ?? false;
    return (
      start: running
          ? ArchiveRetrievalStart.alreadyRunning
          : ArchiveRetrievalStart.started,
      error: null,
    );
  }

  @override
  Future<Uint8List?> getArchivePreview(String messageId) async {
    final resp = await _sendRequest('archive_preview', params: {
      'messageId': messageId,
    });
    final b64 = resp.success ? resp.data['preview'] as String? : null;
    if (b64 == null || b64.isEmpty) return null;
    try {
      return base64Decode(b64);
    } on FormatException {
      return null;
    }
  }

  // ── Voice transcription (§21.7, S405 A-6) ──────────────────────────────

  @override
  void Function(TranscriptionStatus status)? onTranscriptionStatusChanged;

  @override
  Future<TranscriptionStatus?> getTranscriptionStatus() async {
    final resp = await _sendRequest('transcription_status');
    if (!resp.success) return null;
    return TranscriptionStatus.fromJson(resp.data);
  }

  @override
  Future<bool> setTranscriptionSettings({
    required String language,
    required int retentionDays,
  }) async {
    final resp = await _sendRequest('transcription_settings_set', params: {
      'language': language,
      'retentionDays': retentionDays,
    });
    return resp.success;
  }

  @override
  Future<bool> setTranscriptionModel(String modelSize) async {
    final resp = await _sendRequest('transcription_model_set',
        params: {'modelSize': modelSize});
    return resp.success;
  }

  @override
  Future<bool> downloadTranscriptionModel(String modelSize) async {
    final resp = await _sendRequest('transcription_model_download',
        params: {'modelSize': modelSize});
    return resp.success;
  }

  // ── Translation of incoming posts (§21.7a, D-64) ─────────────────────

  @override
  void Function(TranslationModelStatus status)? onTranslationStatusChanged;

  @override
  Future<MessageTranslationResult> translateMessage(
      String conversationId, String messageId, String targetLanguage) async {
    final resp = await _sendRequest('translation_translate', params: {
      'conversationId': conversationId,
      'messageId': messageId,
      'targetLanguage': targetLanguage,
    });
    if (!resp.success) {
      return const MessageTranslationResult(TranslationOutcome.failed);
    }
    return MessageTranslationResult.fromJson(resp.data);
  }

  @override
  Future<bool> setMessageTranslationShown(String messageId, bool shown) async {
    final resp = await _sendRequest('translation_set_shown',
        params: {'messageId': messageId, 'shown': shown});
    return resp.success;
  }

  @override
  Future<Map<String, MessageTranslationView>> shownTranslations(
      String conversationId, String targetLanguage) async {
    final resp = await _sendRequest('translation_shown_list', params: {
      'conversationId': conversationId,
      'targetLanguage': targetLanguage,
    });
    if (!resp.success) return const {};
    return {
      for (final item in (resp.data['items'] as List? ?? const []))
        if (item is Map)
          (item['messageId'] as String? ?? ''): MessageTranslationView.fromJson(
              item.cast<String, dynamic>()),
    };
  }

  @override
  Future<TranslationModelStatus?> getTranslationModelStatus() async {
    final resp = await _sendRequest('translation_model_status');
    if (!resp.success) return null;
    return TranslationModelStatus.fromJson(resp.data);
  }

  @override
  Future<bool> downloadTranslationModels(
      String sourceLanguage, String targetLanguage) async {
    final resp = await _sendRequest('translation_model_download', params: {
      'sourceLanguage': sourceLanguage,
      'targetLanguage': targetLanguage,
    });
    return resp.success;
  }

  @override
  Future<bool> deleteTranslationModel(String from, String to) async {
    final resp = await _sendRequest('translation_model_delete',
        params: {'from': from, 'to': to});
    return resp.success;
  }


  @override
  Future<bool> leaveChannel(String channelIdHex) async {
    final resp = await _sendRequest('leave_channel', params: {
      'channelIdHex': channelIdHex,
    });
    if (resp.success) await refreshState();
    return resp.success;
  }

  @override
  Future<bool> inviteToChannel(String channelIdHex, String memberNodeIdHex) async {
    final resp = await _sendRequest('invite_to_channel', params: {
      'channelIdHex': channelIdHex,
      'memberNodeIdHex': memberNodeIdHex,
    });
    if (resp.success) await refreshState();
    return resp.success;
  }

  @override
  Future<bool> removeFromChannel(String channelIdHex, String memberNodeIdHex) async {
    final resp = await _sendRequest('remove_from_channel', params: {
      'channelIdHex': channelIdHex,
      'memberNodeIdHex': memberNodeIdHex,
    });
    if (resp.success) await refreshState();
    return resp.success;
  }

  @override
  Future<bool> setChannelRole(String channelIdHex, String memberNodeIdHex, String role) async {
    final resp = await _sendRequest('set_channel_role', params: {
      'channelIdHex': channelIdHex,
      'memberNodeIdHex': memberNodeIdHex,
      'role': role,
    });
    if (resp.success) await refreshState();
    return resp.success;
  }

  // ── Public Channel IPC methods ──────────────────────────────────

  @override
  Future<List<ChannelIndexEntry>> searchPublicChannels({
    String? query,
    String? language,
    bool? includeAdult,
  }) async {
    final resp = await _sendRequest('search_public_channels', params: {
      'query': ?query,
      'language': ?language,
      'includeAdult': ?includeAdult,
    });
    if (resp.success) {
      final list = resp.data['channels'] as List<dynamic>? ?? [];
      return list.map((e) => ChannelIndexEntry.fromJson(e as Map<String, dynamic>)).toList();
    }
    return [];
  }

  @override
  Future<bool> publishChannelToIndex(String channelIdHex) async {
    final resp = await _sendRequest('publish_channel_to_index', params: {
      'channelIdHex': channelIdHex,
    });
    return resp.success;
  }

  @override
  Future<bool> joinPublicChannel(String channelIdHex) async {
    final resp = await _sendRequest('join_public_channel', params: {
      'channelIdHex': channelIdHex,
    });
    if (resp.success) await refreshState();
    return resp.success;
  }

  @override
  Future<ChannelReportOutcome> reportChannel(String channelIdHex, int category, List<String> evidencePostIds, {String? description}) async {
    final resp = await _sendRequest('report_channel', params: {
      'channelIdHex': channelIdHex,
      'category': category,
      'evidencePostIds': evidencePostIds,
      'description': ?description,
    });
    // S398-W4: the outcome, not `success` — see [ChannelReportOutcome].
    return ChannelReportOutcome.fromWire(resp.data['outcome']);
  }

  @override
  Future<ChannelReportOutcome> reportPost(String channelIdHex, String postId, int category, {String? description}) async {
    final resp = await _sendRequest('report_post', params: {
      'channelIdHex': channelIdHex,
      'postId': postId,
      'category': category,
      'description': ?description,
    });
    return ChannelReportOutcome.fromWire(resp.data['outcome']);
  }

  @override
  void Function(JuryRequest request)? onJuryRequestReceived;

  List<JuryRequest> _pendingJuryRequests = const [];
  @override
  List<JuryRequest> get pendingJuryRequests =>
      List.unmodifiable(_pendingJuryRequests);

  /// The requests tab opened (§16.0 edge of the moderation channel): the
  /// daemon is told with `get_jury_requests` (`opened`), the list it
  /// answers replaces the held one; until then the held list answers.
  @override
  List<JuryRequest> openJuryRequests() {
    unawaited(_sendRequest('get_jury_requests', params: {'opened': true})
        .then((resp) {
      final list = resp.data['requests'];
      if (!resp.success || list is! List) return;
      _pendingJuryRequests = List<JuryRequest>.unmodifiable([
        for (final j in list)
          if (j is Map) JuryRequest.fromJson(Map<String, dynamic>.from(j)),
      ]);
      // The tab shows what the edge brought (S444 K7).
      onStateChanged?.call();
    }));
    return pendingJuryRequests;
  }

  @override
  Future<JuryVoteOutcome> castJuryVote(
      String juryId, int round, JuryVoteResult choice) async {
    final resp = await _sendRequest('cast_jury_vote', params: {
      'juryId': juryId,
      'round': round,
      'vote': choice.name,
    });
    final outcome = JuryVoteOutcome.fromWire(resp.data['outcome']);
    if (outcome == JuryVoteOutcome.cast) await refreshState();
    return outcome;
  }

  @override
  Future<List<JuryEvidencePost>> juryEvidence(String juryId, int round) async {
    final resp = await _sendRequest('jury_evidence',
        params: {'juryId': juryId, 'round': round});
    final list = resp.data['posts'];
    if (!resp.success || list is! List) return const [];
    return [
      for (final p in list)
        if (p is Map) JuryEvidencePost.fromJson(Map<String, dynamic>.from(p)),
    ];
  }

  @override
  Future<List<int>?> channelPostingFrequency(String channelIdHex) async {
    final resp = await _sendRequest('channel_posting_frequency',
        params: {'channelIdHex': channelIdHex});
    final days = resp.data['days'];
    if (!resp.success || days is! List) return null;
    return [for (final d in days) d is int ? d : 0];
  }

  @override
  Future<ObjectionOutcome> fileObjection(String channelIdHex) async {
    final resp = await _sendRequest('file_objection',
        params: {'channelIdHex': channelIdHex});
    return ObjectionOutcome.fromWire(resp.data['outcome']);
  }

  @override
  Future<String?> publicChannelRefusal(String name, String language) async {
    final resp = await _sendRequest('public_channel_refusal',
        params: {'name': name, 'language': language});
    if (!resp.success) return 'unavailable';
    final r = resp.data['refusal'];
    return r is String ? r : null;
  }

  @override
  Future<ModerationRegistrationInfo> moderationRegistrationInfo() async {
    final resp = await _sendRequest('get_moderation_registration');
    if (!resp.success) return ModerationRegistrationInfo.none;
    return ModerationRegistrationInfo.fromJson(
        Map<String, dynamic>.from(resp.data));
  }

  @override
  Future<Map<String, dynamic>> getChannelModerationInfo(
      String channelIdHex) async {
    final resp = await _sendRequest('get_channel_moderation_info',
        params: {'channelIdHex': channelIdHex});
    if (!resp.success) return {};
    return Map<String, dynamic>.from(resp.data);
  }

  @override
  Future<bool> dismissPostReport(String channelIdHex, String reportId) async {
    final resp = await _sendRequest('dismiss_post_report', params: {
      'channelIdHex': channelIdHex,
      'reportId': reportId,
    });
    return resp.success;
  }

  @override
  Future<bool> submitBadgeCorrection(String channelIdHex, {String? newName, String? newDescription}) async {
    final resp = await _sendRequest('submit_badge_correction', params: {
      'channelIdHex': channelIdHex,
      'newName': ?newName,
      'newDescription': ?newDescription,
    });
    return resp.success;
  }

  @override
  Future<bool> contestCsamHide(String channelIdHex) async {
    final resp = await _sendRequest('contest_csam_hide', params: {
      'channelIdHex': channelIdHex,
    });
    return resp.success;
  }

  @override
  String? get profilePictureBase64 => _profilePictureBase64;

  @override
  void updateDisplayName(String newName) {
    _sendRequest('update_display_name', params: {'newName': newName});
    _displayName = newName;
    onStateChanged?.call();
  }

  @override
  Future<bool> setProfilePicture(String? base64Jpeg) async {
    final resp = await _sendRequest('set_profile_picture', params: {
      'base64Jpeg': base64Jpeg,
    });
    if (resp.success) {
      _profilePictureBase64 = base64Jpeg;
      onStateChanged?.call();
    }
    return resp.success;
  }

  // ── Profile Description ─────────────────────────────────────────

  @override
  String? get profileDescription => _profileDescription;

  @override
  Future<bool> setProfileDescription(String? description) async {
    final resp = await _sendRequest('set_profile_description', params: {
      'description': description,
    });
    if (resp.success) {
      _profileDescription = description;
      onStateChanged?.call();
    }
    return resp.success;
  }

  // ── Media Settings ───────────────────────────────────────────────

  MediaSettings _mediaSettings = MediaSettings();

  @override
  MediaSettings get mediaSettings => _mediaSettings;

  @override
  void updateMediaSettings(MediaSettings settings) {
    _mediaSettings = settings;
    _sendRequest('update_media_settings', params: settings.toJson());
    onStateChanged?.call();
  }

  @override
  bool get serveBinaryUpdates => true;

  @override
  Future<String?> generateInviteLinkUrl() async {
    // A pre-AP-5a daemon does not know the verb and answers
    // `Unknown command` -> success=false -> null, i.e. exactly the previous
    // behaviour (invite block hidden) instead of an exception.
    final resp = await _sendRequest('generate_invite_link_url');
    if (!resp.success) return null;
    return resp.data['url'] as String?;
  }

  /// §15.3/§15.5 — issuing happens IN THE DAEMON, not here.
  ///
  /// The daemon holds the master seed, keeps the invitation ledger and
  /// harvests the invitation line (§15.3.2). This side only passes the
  /// user's choice there and the key back; it creates nothing.
  @override
  Future<InviteIssueResult> issueInviteForSharing({
    required String inviteClassCode,
    Duration? validity,
    bool singleUse = false,
    String label = 'qr-card',
  }) async {
    final resp = await _sendRequest('issue_invitation', params: {
      'class': inviteClassCode,
      'validityMs': validity?.inMilliseconds,
      'singleUse': singleUse,
      'label': label,
    });
    // ── REBUILD THE REASON, DO NOT GUESS (S381) ──────────────────
    //
    // If this version does not know the reason named — older or newer
    // other side —, then `fromWire` says so too
    // ([InviteIssueRefusal.unknownReason]) and does NOT fall back to the
    // most frequent neighbour. Exactly this fallback was the defect: the
    // card showed "cap reached" where in truth the master seed was
    // missing.
    if (!resp.success) {
      return InviteIssueResult.refused(
          refusalFromWire(resp.data[kInviteRefusalField] as String?));
    }
    final kiB64 = resp.data['kiB64'] as String?;
    if (kiB64 == null || kiB64.isEmpty) {
      // Success reported, but without a carrier — that is no success (§15.5).
      return const InviteIssueResult.refused(InviteIssueRefusal.noMasterSeed);
    }
    return InviteIssueResult.issued(IssuedInvite(
      inviteClassCode: resp.data['class'] as String? ?? inviteClassCode,
      index: resp.data['index'] as int? ?? 0,
      inviteKey: Uint8List.fromList(base64.decode(kiB64)),
      expiresAtMs: resp.data['expiresAtMs'] as int?,
    ));
  }

  /// §15.3.2 — the daemon fetches the open invitations from its ledger.
  @override
  Future<List<OpenInvitation>> listOpenInvitations({DateTime? now}) async {
    final resp = await _sendRequest('list_open_invitations');
    if (!resp.success) {
      // §21.4: unreadable is not empty. An empty list here would be the
      // false statement "you have no open invitations" — and the user
      // would keep searching for the invitation that fills the cap.
      throw StateError(
          'list_open_invitations failed: ${resp.error ?? "no reason given"}');
    }
    final raw = (resp.data['invitations'] as List?) ?? const [];
    return raw
        .whereType<Map<String, dynamic>>()
        .map(OpenInvitation.fromJson)
        .toList(growable: false);
  }

  /// §15.3.3 — revocation happens IN THE DAEMON, the ledger lies there.
  @override
  Future<bool> revokeInvitation(int index, {DateTime? now}) async {
    final resp =
        await _sendRequest('revoke_invitation', params: {'index': index});
    return resp.success && resp.data['revoked'] == true;
  }

  // ── V4.2 invitation card (S387, `mycelium/berichte/S387-API-KARTE.md`) ──
  //
  // A `success: false` here means: no service in the daemon or a missing
  // parameter. It is mapped to `notConnected` or `failed` respectively —
  // never to an empty list or a silent zero.

  @override
  Future<InvitationIssueResult> issueInvitationCard({
    InvitationKind kind = InvitationKind.single,
    InvitationValidity? validity,
    String label = '',
    bool faceToFace = false,
  }) async {
    final resp = await _sendRequest('invitation_card_issue', params: {
      'kind': kind.name,
      if (validity != null) 'validity': validity.name,
      'label': label,
      if (faceToFace) 'faceToFace': true,
    });
    if (!resp.success) {
      return InvitationIssueResult.refused(
          InvitationIssueRefusal.notConnected, resp.error);
    }
    return InvitationIssueResult.fromJson(resp.data);
  }

  @override
  Future<InvitationIssueResult> awaitInvitationWayIn(String id) async {
    // The daemon answers at the latest after [kInvitationWayInWait]; the
    // margin covers the round trip, so its answer — not this timeout — ends
    // the wait.
    final resp = await _sendRequest('invitation_card_way_in',
        params: {'id': id},
        timeout: kInvitationWayInWait + const Duration(seconds: 10));
    if (!resp.success) {
      return InvitationIssueResult.refused(
          InvitationIssueRefusal.notConnected, resp.error);
    }
    return InvitationIssueResult.fromJson(resp.data);
  }

  @override
  Future<bool> reportInvitationShown(String invitationId) async {
    final resp = await _sendRequest('invitation_card_shown',
        params: {'id': invitationId});
    // No daemon: nothing can be said to stand — not shown.
    return resp.success && resp.data['standing'] == true;
  }

  @override
  Future<InvitationRedeemResult> redeemInvitationText(String text) async {
    final resp = await _sendRequest('invitation_card_redeem_text',
        params: {'text': text});
    if (!resp.success) {
      return InvitationRedeemResult(InvitationRedeemOutcome.notConnected,
          detail: resp.error);
    }
    return InvitationRedeemResult.fromJson(resp.data);
  }

  @override
  Future<InvitationRedeemResult> redeemInvitationCardBytes(
      Uint8List packed) async {
    final resp = await _sendRequest('invitation_card_redeem_bytes',
        params: {'packedB64': base64.encode(packed)});
    if (!resp.success) {
      return InvitationRedeemResult(InvitationRedeemOutcome.notConnected,
          detail: resp.error);
    }
    return InvitationRedeemResult.fromJson(resp.data);
  }

  @override
  Future<StandingInvitationsResult> standingInvitations() async {
    final resp = await _sendRequest('invitation_card_standing');
    if (!resp.success) {
      return const StandingInvitationsResult.unavailable(notConnected: true);
    }
    return StandingInvitationsResult.fromJson(resp.data);
  }

  @override
  Future<InvitationRevokeOutcome> revokeInvitationCard(
      String invitationId) async {
    final resp = await _sendRequest('invitation_card_revoke',
        params: {'id': invitationId});
    if (!resp.success) return InvitationRevokeOutcome.notConnected;
    return InvitationRevokeOutcome.byName(resp.data['outcome'] as String?) ??
        InvitationRevokeOutcome.unknown;
  }

  @override
  Future<InvitationRevokeAllResult> revokeAllInvitationCards() async {
    final resp = await _sendRequest('invitation_card_revoke_all');
    if (!resp.success) return const InvitationRevokeAllResult.notConnected();
    return InvitationRevokeAllResult.fromJson(resp.data);
  }

  @override
  Future<bool> setPort(int newPort) async {
    final resp = await _sendRequest('set_port', params: {'port': newPort});
    if (resp.success) {
      _port = newPort;
      onStateChanged?.call();
      return true;
    }
    return false;
  }

  // ── Link Preview Settings ──────────────────────────────────────

  LinkPreviewSettings _linkPreviewSettings = LinkPreviewSettings();

  @override
  LinkPreviewSettings get linkPreviewSettings => _linkPreviewSettings;

  @override
  void updateLinkPreviewSettings(LinkPreviewSettings settings) {
    _linkPreviewSettings = settings;
    _sendRequest('update_link_preview_settings', params: settings.toJson());
    onStateChanged?.call();
  }

  // ── GUI device-wide choices (S407, §4.5.3) ──────────────────────────

  bool _masterMute = false;

  @override
  bool get masterMute => _masterMute;

  @override
  Future<bool> setMasterMute(bool on) async {
    final resp = await _sendRequest('set_master_mute', params: {'on': on});
    if (resp.success) {
      _masterMute = on;
      onStateChanged?.call();
    }
    return resp.success;
  }

  bool _notificationWithoutContent = false;

  @override
  bool get notificationWithoutContent => _notificationWithoutContent;

  @override
  Future<bool> setNotificationWithoutContent(bool on) async {
    final resp = await _sendRequest('set_notification_without_content',
        params: {'on': on});
    if (resp.success) {
      _notificationWithoutContent = on;
      onStateChanged?.call();
    }
    return resp.success;
  }

  Map<String, dynamic> _guiDeviceSettings = <String, dynamic>{};

  @override
  Map<String, dynamic> get guiDeviceSettings => _guiDeviceSettings;

  @override
  Future<bool> setGuiDeviceSetting(String field, Object? value) async {
    final resp = await _sendRequest('set_gui_device_setting',
        params: {'field': field, 'value': value});
    if (resp.success) {
      final next = Map<String, dynamic>.from(_guiDeviceSettings);
      if (value == null) {
        next.remove(field);
      } else {
        next[field] = value;
      }
      _guiDeviceSettings = next;
      onStateChanged?.call();
    }
    return resp.success;
  }

  // ── NFC Contact Exchange (not supported via IPC — NFC runs in-process) ──

  @override
  Uint8List? get ed25519PublicKey => null;
  @override
  Uint8List? get mlDsaPublicKey => null;
  @override
  Uint8List? get x25519PublicKey => null;
  @override
  Uint8List? get mlKemPublicKey => null;
  @override
  Uint8List? get profilePicture => null;
  @override
  Uint8List signEd25519(Uint8List message) => throw UnsupportedError('NFC signing not available via IPC');
  @override
  bool verifyEd25519(Uint8List message, Uint8List signature, Uint8List publicKey) => false;

  // ── Notification Sound Service ──────────────────────────────────

  // A MIRROR of the daemon's settings for the GUI to read (filled from the
  // daemon state in `refreshState`). It is never initialised: it has no
  // store and no sound directory, so it neither persists nor plays. Changes
  // and previews go to the daemon, which does both.
  final NotificationSoundService _notificationSoundService = NotificationSoundService();

  @override
  NotificationSoundService get notificationSound => _notificationSoundService;

  @override
  void updateNotificationSettings(NotificationSettings settings) {
    _notificationSoundService.updateSettings(settings);
    _sendRequest('update_notification_settings', params: settings.toJson());
  }

  @override
  void previewRingtone(Ringtone ringtone) {
    _sendRequest('preview_ringtone', params: {'ringtone': ringtone.name});
  }

  @override
  void stopRingtonePreview() {
    _sendRequest('stop_ringtone_preview');
  }

  // `sendContactRequest` has been dropped (S388-BAU-KONTAKT) — see
  // `ICleonaService`.

  List<String> _localIps = [];
  String? _publicIp;
  int? _publicPort;

  @override
  List<String> get localIps => _localIps;
  @override
  String? get publicIp => _publicIp;
  @override
  int? get publicPort => _publicPort;

  /// §15.3 (S449 G-4): the contacts whose acceptance the daemon reported as
  /// held in its answer to `accept_contact` (`held: true`).
  final Set<String> _contactAcceptHeld = {};

  @override
  Future<bool> acceptContactRequest(String nodeIdHex) async {
    final resp = await _sendRequest('accept_contact', params: {
      'nodeIdHex': nodeIdHex,
    });
    if (resp.data['held'] == true) {
      _contactAcceptHeld.add(nodeIdHex);
    } else {
      _contactAcceptHeld.remove(nodeIdHex);
    }
    return resp.success;
  }

  @override
  bool contactAcceptHeld(String nodeIdHex) =>
      _contactAcceptHeld.contains(nodeIdHex);

  @override
  void deleteContact(String nodeIdHex, {required String source}) {
    _sendRequest('delete_contact', params: {'nodeIdHex': nodeIdHex});
  }

  @override
  void renameContact(String nodeIdHex, String? localAlias) {
    _sendRequest('rename_contact', params: {
      'nodeIdHex': nodeIdHex,
      'localAlias': ?localAlias,
    });
  }

  @override
  bool setContactBirthday(String nodeIdHex,
      {int? month, int? day, int? year}) {
    // Update the cached contact so the UI reflects the change immediately;
    // the authoritative update happens daemon-side via IPC.
    final contact = getContact(nodeIdHex);
    if (contact != null) {
      contact.birthdayMonth = month;
      contact.birthdayDay = day;
      contact.birthdayYear = year;
      onStateChanged?.call();
    }
    _sendRequest('contact_set_birthday', params: {
      'nodeIdHex': nodeIdHex,
      'month': ?month,
      'day': ?day,
      'year': ?year,
    });
    return contact != null;
  }

  @override
  bool setContactNeverFixedNeighbour(String nodeIdHex, bool never) {
    // Cached copy first so the switch follows at once; the daemon holds the
    // authoritative record and hands the mark to the delivery layer.
    final contact = getContact(nodeIdHex);
    if (contact != null) {
      contact.neverFixedNeighbour = never;
      onStateChanged?.call();
    }
    _sendRequest('contact_set_never_fixed_neighbour', params: {
      'nodeIdHex': nodeIdHex,
      'never': never,
    });
    return contact != null;
  }

  @override
  bool setContactCallsAllowed(String nodeIdHex, bool allowed) {
    // Cached copy first so the switch follows at once; the daemon holds the
    // authoritative record and the call paths that read it.
    final contact = getContact(nodeIdHex);
    if (contact != null) {
      contact.callsAllowed = allowed;
      onStateChanged?.call();
    }
    _sendRequest('contact_set_calls_allowed', params: {
      'nodeIdHex': nodeIdHex,
      'allowed': allowed,
    });
    return contact != null;
  }

  @override
  bool setIsAdult(bool adult) {
    // The daemon stores it in the identity record (which the identity
    // screen reads) and tells the other own devices (§14.7 Type 8, D-72).
    _sendRequest('set_is_adult', params: {'value': adult});
    return true;
  }

  @override
  bool setReviewEnabled(bool enabled) {
    _sendRequest('set_can_review_reports', params: {'value': enabled});
    return true;
  }

  @override
  bool contactCallsAllowed(String nodeIdHex) {
    // The GUI holds the contacts as lists; the predicate stays the one in
    // `call_consent.dart`.
    final contact = getContact(nodeIdHex);
    return contact != null &&
        callsAllowedWith({nodeIdHex: contact}, nodeIdHex);
  }

  /// §14.7.4: withhold this node's delivery status from a contact or group.
  /// Mirrors the daemon-side setting into the local cache so the toggle
  /// reflects immediately; the daemon remains authoritative.
  @override
  bool setWithholdDeliveryStatus(String entityIdHex, bool withhold) {
    final group = _groups[entityIdHex];
    final contact = group == null ? getContact(entityIdHex) : null;
    if (group == null && contact == null) return false;
    group?.withholdDeliveryStatus = withhold;
    contact?.withholdDeliveryStatus = withhold;
    onStateChanged?.call();
    _sendRequest('set_withhold_delivery_status', params: {
      'entityIdHex': entityIdHex,
      'withhold': withhold,
    });
    return true;
  }

  /// §9.4 "Automatic loading" of one chat — the local cache follows at once;
  /// the daemon is authoritative.
  @override
  bool setChatAutoLoad(String conversationId, ChatAutoLoad settings) {
    final conv = conversations[conversationId];
    if (conv == null) return false;
    conv.autoLoad = settings.isEmpty ? null : settings;
    onStateChanged?.call();
    _sendRequest('set_chat_auto_load', params: {
      'conversationId': conversationId,
      'settings': settings.toJson(),
    });
    return true;
  }

  /// §12 V4.1: Secure/Speed choice for a chat.
  ///
  /// THIS METHOD IS THE ACTUAL FIX. Until 30.08. `chat_screen.dart`
  /// mutated the fields directly on the object from [getContact] — and in
  /// here that is an entry from the GUI process's state snapshot, not the
  /// daemon's contact. The choice fizzled out and was gone again at the
  /// next `state_changed`. The snapshot is still pulled along, but now
  /// only as optimism for the display; the daemon is authoritative.
  // NO `setSecureMode` ANY MORE (S389). The path over the socket
  // (`set_secure_mode`) has been dropped with the switch: §12.1 allows no
  // per-chat setting of the send path, so there is also no IPC verb with
  // which the UI passes it to the daemon.

  /// §24.4.2 — the setter across the IPC boundary. The daemon is
  /// authoritative (`CoverSaver.instance.request`); the anticipation here
  /// is overwritten by the next snapshot.
  @override
  String setDataSaver(bool on) {
    _dataSaverActive = on;
    onStateChanged?.call();
    _sendRequest('set_data_saver', params: {'on': on});
    return kDataSaverOk;
  }

  /// §11.9 — optimistic like [setDataSaver]: the switch has no latch, and
  /// the daemon's next state packet overwrites the anticipation. What is
  /// reported is that the request went out.
  @override
  bool setExternalRecordsEnabled(bool on) {
    _externalRecordsEnabled = on;
    onStateChanged?.call();
    _sendRequest('set_external_records', params: {'on': on});
    return true;
  }

  /// §12.7 (S398-W4) — "fewer empty cover packets on W/LAN".
  ///
  /// **No optimistic anticipation when switching ON:** the surface would
  /// claim for a moment that concealment is given up while the stream still
  /// runs in full — only what the daemon confirmed is shown. Switching OFF
  /// may be anticipated: it leads to MORE cover, never to less.
  @override
  bool setCoverReduce(bool on) {
    if (!on) {
      _coverReduceEnabled = false;
      _coverReduceActive = false;
      onStateChanged?.call();
    }
    _sendRequest('set_cover_reduce', params: {'enabled': on}).then((resp) {
      if (!resp.success) return;
      _coverReduceEnabled =
          resp.data['enabled'] as bool? ?? _coverReduceEnabled;
      _coverReduceActive = resp.data['active'] as bool? ?? _coverReduceActive;
      onStateChanged?.call();
    });
    return true;
  }

  /// §12.7 (S398-W4) — "router mapping". What the daemon answers is shown;
  /// `false` when it could not set it (no host).
  @override
  Future<bool> setPortMappingEnabled(bool on) async {
    final resp =
        await _sendRequest('set_port_mapping', params: {'enabled': on});
    if (resp.success) {
      _portMappingEnabled = resp.data['enabled'] as bool? ?? on;
      onStateChanged?.call();
    }
    return resp.success;
  }

  /// S457 A — the door's W/LAN consent. What the daemon answers is shown.
  @override
  Future<bool> setDoorConsent(bool on) async {
    final resp =
        await _sendRequest('set_door_consent', params: {'enabled': on});
    if (resp.success) {
      _doorConsentEnabled = resp.data['enabled'] as bool? ?? on;
      _doorActive = resp.data['active'] as bool? ?? _doorActive;
      onStateChanged?.call();
    }
    return resp.success;
  }

  /// S461 — the WebRTC door's consent. What the daemon answers is shown.
  @override
  Future<bool> setWebrtcDoorConsent(bool on) async {
    final resp = await _sendRequest('set_webrtc_door_consent',
        params: {'enabled': on});
    if (resp.success) {
      _webrtcDoorConsentEnabled = resp.data['enabled'] as bool? ?? on;
      _webrtcDoorActive = resp.data['active'] as bool? ?? _webrtcDoorActive;
      onStateChanged?.call();
    }
    return resp.success;
  }

  /// D-176 (1) — public or private and the chosen contacts. What the daemon
  /// answers is shown.
  @override
  Future<bool> setDoorPrivate(bool private, List<String> contacts) async {
    final resp = await _sendRequest('set_door_private',
        params: {'private': private, 'contacts': contacts});
    if (resp.success) {
      _doorPrivateEnabled = resp.data['private'] as bool? ?? private;
      if (resp.data['contacts'] case final List l) {
        _doorPrivateContacts = [for (final c in l) if (c is String) c];
      }
      onStateChanged?.call();
    }
    return resp.success;
  }

  /// §21.3.3 item 3 (S407-MASSENCACHE). What the daemon answers is shown —
  /// no anticipation: a smaller size deletes pieces, so the surface says so
  /// only once it happened.
  @override
  Future<bool> setBulkCacheMb(int mb) async {
    final resp = await _sendRequest('set_bulk_cache', params: {'mb': mb});
    final now = resp.data['mb'] as int?;
    if (now != null && now != _bulkCacheMb) {
      _bulkCacheMb = now;
      onStateChanged?.call();
    }
    return resp.success;
  }

  @override
  void acceptContactNameChange(String nodeIdHex, bool accept) {
    _sendRequest('accept_name_change', params: {
      'nodeIdHex': nodeIdHex,
      'accept': accept,
    });
  }

  List<EntrySeedCandidate> _entrySeedCandidates = const [];

  /// §11/G-11 — passed through from the daemon's snapshot. The builder
  /// makes the selection, not this client.
  @override
  List<EntrySeedCandidate> get entrySeedCandidates => _entrySeedCandidates;

  @override
  CallInfo? get currentCall => _currentCall;

  @override
  Future<CallInfo?> startCall(String peerNodeIdHex, {bool video = false}) async {
    final resp = await _sendRequest('start_call', params: {
      'peerNodeIdHex': peerNodeIdHex,
      'video': video,
    });
    if (resp.success) {
      _currentCall = CallInfo.fromJson(resp.data);
      // `start_call` above went to the active identity.
      _callIdentityId = activeIdentityId;
      return _currentCall;
    }
    return null;
  }

  @override
  Future<void> acceptCall() async {
    await _sendRequest('accept_call', identityId: _callIdentityId);
  }

  @override
  Future<void> rejectCall({String reason = 'declined'}) async {
    await _sendRequest('reject_call',
        params: {'reason': reason}, identityId: _callIdentityId);
    _currentCall = null;
    _callIdentityId = null;
  }

  @override
  Future<void> hangup() async {
    await _sendRequest('hangup', identityId: _callIdentityId);
    _currentCall = null;
    _callIdentityId = null;
  }

  // ── Group Calls ──────────────────────────────────────────────────

  @override
  GroupCallInfo? get currentGroupCall => _currentGroupCall;
  GroupCallInfo? _currentGroupCall;

  /// The identity [_currentGroupCall] belongs to — see [_callIdentityId].
  String? _groupCallIdentityId;

  /// Read side of [_groupCallIdentityId] for the call screen (S418, C-3).
  String? get groupCallIdentityId => _groupCallIdentityId;

  /// The identity a mute/speaker/video command is for: the 1:1 call's while
  /// there is one, else the group call's. Null = the active identity.
  String? get _mediaIdentityId =>
      _currentCall != null ? _callIdentityId : _groupCallIdentityId;

  @override
  void Function(GroupCallInfo info)? onIncomingGroupCall;
  @override
  void Function(GroupCallInfo info)? onGroupCallStarted;
  @override
  void Function(GroupCallInfo info)? onGroupCallEnded;

  @override
  Future<GroupCallInfo?> startGroupCall(String groupIdHex,
      {Set<String>? invitees}) async {
    final resp = await _sendRequest('start_group_call', params: {
      'groupIdHex': groupIdHex,
      if (invitees != null) 'invitees': invitees.toList(),
    });
    if (resp.success && resp.data.containsKey('callId')) {
      _currentGroupCall = GroupCallInfo.fromJson(resp.data);
      // `start_group_call` above went to the active identity.
      _groupCallIdentityId = activeIdentityId;
      return _currentGroupCall;
    }
    return null;
  }

  @override
  Future<void> acceptGroupCall() async {
    await _sendRequest('accept_group_call', identityId: _groupCallIdentityId);
  }

  @override
  Future<void> rejectGroupCall({String reason = 'declined'}) async {
    await _sendRequest('reject_group_call',
        params: {'reason': reason}, identityId: _groupCallIdentityId);
    _currentGroupCall = null;
    _groupCallIdentityId = null;
  }

  @override
  Future<void> leaveGroupCall() async {
    await _sendRequest('leave_group_call', identityId: _groupCallIdentityId);
    _currentGroupCall = null;
    _groupCallIdentityId = null;
  }

  @override
  bool get isMuted => _isMuted;
  bool _isMuted = false;

  @override
  void toggleMute() {
    _sendRequest('toggle_mute', identityId: _mediaIdentityId).then((resp) {
      if (resp.success) {
        _isMuted = resp.data['isMuted'] as bool? ?? false;
      }
    });
  }

  @override
  bool get isSpeakerEnabled => _isSpeakerEnabled;

  /// The daemon's value from the state snapshot and the toggle answer — the
  /// daemon reads it from the route its voice session reports (S438). Until
  /// one arrives nothing claims the speaker is on.
  bool _isSpeakerEnabled = false;

  @override
  void toggleSpeaker() {
    // Shown at once; the daemon's answer corrects it to the route it applied.
    _isSpeakerEnabled = !_isSpeakerEnabled;
    _sendRequest('toggle_speaker', identityId: _mediaIdentityId).then((resp) {
      if (resp.success) {
        final value = resp.data['isSpeakerEnabled'];
        if (value is bool) _isSpeakerEnabled = value;
      }
    });
  }

  @override
  bool get isVideoMuted => _isVideoMuted;
  bool _isVideoMuted = false;

  @override
  void toggleVideoMute() {
    _sendRequest('toggle_video_mute', identityId: _mediaIdentityId)
        .then((resp) {
      if (resp.success) {
        _isVideoMuted = resp.data['isVideoMuted'] as bool? ?? false;
      }
    });
  }

  /// The engine runs in THIS process (S461 V-2) — the switch needs no round
  /// trip to the daemon.
  @override
  Future<bool> switchCamera() async =>
      await _videoHost?.switchCamera() ?? false;

  @override
  Future<void> toggleGroupVideo() async {
    final resp = await _sendRequest('toggle_group_video',
        identityId: _groupCallIdentityId);
    if (!resp.success) return;
    final data = resp.data['currentGroupCall'];
    if (data is Map<String, dynamic>) {
      _currentGroupCall = GroupCallInfo.fromJson(data);
    }
    onStateChanged?.call();
  }

  @override
  bool get isGroupVideoSending => _currentGroupCall?.ownVideoSending ?? false;

  // §17.5 `CALL_MEDIA_STATE` of the peers, pushed by the daemon
  // (`peer_call_media_state`, S461 V-2). Key: "<callIdHex>/<peerUserIdHex>".
  final Map<String, PeerCallMediaState> _peerCallMediaStates = {};

  @override
  void Function(PeerCallMediaState state)? onPeerCallMediaStateChanged;

  @override
  PeerCallMediaState? peerCallMediaState(
          String callIdHex, String peerUserIdHex) =>
      _peerCallMediaStates['$callIdHex/$peerUserIdHex'];

  // Network statistics
  @override
  NetworkStats getNetworkStats() => _cachedStats ?? const NetworkStats();
  NetworkStats? _cachedStats;

  /// Fetch fresh network stats from the daemon.
  Future<NetworkStats> fetchNetworkStats() async {
    final resp = await _sendRequest('get_network_stats');
    if (resp.success && resp.data.containsKey('stats')) {
      _cachedStats = NetworkStats.fromJson(resp.data['stats'] as Map<String, dynamic>);
    }
    return _cachedStats ?? const NetworkStats();
  }

  // ── Contact issue reporting ────────────────────────────────────────
  @override
  Future<ContactIssueReport?> buildContactIssueReport(
      String contactNodeIdHex) async {
    final resp = await _sendRequest('build_contact_issue_report',
        params: {'nodeIdHex': contactNodeIdHex});
    if (resp.success && resp.data.containsKey('report')) {
      return ContactIssueReport.fromJson(
          resp.data['report'] as Map<String, dynamic>);
    }
    return null;
  }

  /// S368 — AN EMPTY REPORT STOOD HERE.
  ///
  /// The implementation returned `appVersion: ''`, `platform: ''`,
  /// `logTail: ''`, `peerCount: 0` — a completely empty `LogReport`,
  /// because the interface was synchronous and nothing can be fetched
  /// synchronously over the IPC socket. The preview dialog (§9.5.2b,
  /// "Preview + Consent") thus showed an EMPTY report on desktop, and
  /// `publishLogReport()` then sent the REAL one from the daemon. The user
  /// did not see what he was consenting to.
  ///
  /// `fetchLogReport()` — the right path — stood directly below the whole
  /// time and had ZERO callers.
  ///
  /// Now: the real report, or an error. No third outcome. An empty preview
  /// would be worse than none at all, because it looks like a result.
  @override
  Future<LogReport> buildLogReport() async {
    final report = await fetchLogReport();
    if (report == null) {
      throw StateError(
          'Log report not retrievable: the daemon did not answer '
          'build_log_report. No empty substitute report — the preview must '
          'show what is sent.');
    }
    return report;
  }

  Future<LogReport?> fetchLogReport() async {
    final resp = await _sendRequest('build_log_report');
    if (resp.success && resp.data.containsKey('report')) {
      return LogReport.fromJson(
          resp.data['report'] as Map<String, dynamic>);
    }
    return null;
  }

  /// §16.7 (S407 SK-4): the system channels of the daemon, command by
  /// command (`ipc_server.dart` `_handleSystemChannels`); a change there
  /// arrives as the event `system_channels_changed`.
  @override
  SystemChannelApi get systemChannelApi =>
      _systemChannels ??= _IpcSystemChannels(this);
  _IpcSystemChannels? _systemChannels;

  // ── NAT-Troubleshooting-Wizard (§27.9) — IPC proxy ──────────────────
  @override
  void Function()? onNatWizardTriggered;
  @override
  void Function()? onNatWizardUserRequested;

  @override
  Future<void> dismissNatWizard({required int durationSeconds}) async {
    await _sendRequest('nat_wizard_dismiss',
        params: {'durationSeconds': durationSeconds});
  }

  @override
  Future<bool> takeNatWizardOffer() async {
    // §25.9 (S440 F13): the daemon holds the offer until a GUI takes it.
    final resp = await _sendRequest('take_nat_wizard_offer');
    return resp.success && (resp.data['offer'] as bool? ?? false);
  }

  @override
  Future<bool> recheckNatWizard() async {
    final resp = await _sendRequest('nat_wizard_recheck');
    return resp.success && (resp.data['hasDirect'] as bool? ?? false);
  }

  @override
  void testForceNatWizardTrigger() {
    // Proxy stub: GUI never calls this (E2E harness talks direct IPC).
    _sendRequest('test_force_nat_wizard_trigger');
  }

  @override
  void requestNatWizard() {
    // User-initiated trigger (connection-icon tap). Desktop path: GUI asks
    // the daemon to fire onNatWizardTriggered; the daemon dispatches it
    // directly on the service side, and the GUI's home_screen latch is
    // reset via CleonaAppState.bumpNatWizardResetCounter() (called from
    // the tap handler before this).
    _sendRequest('request_nat_wizard');
  }

  @override
  void testResetNatWizardDismissed() {
    // Proxy stub: GUI never calls this (E2E harness talks direct IPC).
    _sendRequest('test_reset_nat_wizard_dismissed');
  }

  // ── Multi-Device (§26) ─────────────────────────────────────────────

  List<DeviceRecord> _devices = [];
  String _localDeviceId = '';

  @override
  List<DeviceRecord> get devices => _devices;

  /// §24.4.3 — transition state last transmitted by the daemon.
  ///
  /// Initial value empty, because nothing is known before the first
  /// answer. The value is set in `_applyStateSnapshot` and NOT computed
  /// here: the numbers stand in the daemon's `_lockouts`, the client does
  /// not have them.
  List<Map<String, dynamic>> _deviceLockouts = const [];

  @override
  String get localDeviceId => _localDeviceId;

  @override
  List<Map<String, dynamic>> get deviceLockouts => _deviceLockouts;

  void Function()? onDevicesUpdated;

  /// S466 L-IDGONE: the daemon removed the identity [removedId] without this
  /// client deleting it. [nowShownId] is the identity this connection shows
  /// from now on if it showed the removed one, else `null`.
  void Function(String removedId, String? nowShownId)? onIdentityRemoved;

  // §19.6: Update availability (daemon→GUI via IPC)
  void Function(UpdateManifest manifest, bool inNetworkAvailable)? onUpdateAvailable;
  void Function(BinaryUpdateState state, double progress)? onUpdateStateChanged;

  Future<bool> startInNetworkUpdate() async {
    final resp = await _sendRequest('start_in_network_update');
    return resp.success;
  }

  Future<bool> applyUpdate() async {
    final resp = await _sendRequest('apply_update');
    return resp.success;
  }

  @override
  void renameDevice(String deviceId, String newName) {
    _sendRequest('rename_device', params: {
      'deviceId': deviceId,
      'newName': newName,
    });
    // Optimistic update
    final d = _devices.where((d) => d.deviceId == deviceId).firstOrNull;
    if (d != null) d.deviceName = newName;
  }

  @override
  Future<bool> revokeDevice(String deviceId) async {
    // The answer comes after the lock-out took effect in every identity, or
    // after a key change in progress has ended (S472-NEU-14) — as for
    // `rotate_identity_keys`.
    final resp = await _sendRequest('revoke_device', params: {
      'deviceId': deviceId,
    }, timeout: const Duration(seconds: 65));
    // S422: the device stays in the list until the quorum of the remaining
    // devices is reached — the next snapshot shows the round and, once it
    // took effect, the list without the device. No optimistic removal.
    return resp.success;
  }

  Map<String, dynamic>? _coSignRound;

  @override
  Map<String, dynamic>? get coSignRoundView => _coSignRound;

  @override
  Future<int> cancelCoSign() async {
    final resp = await _sendRequest('co_sign_cancel');
    return resp.success ? (resp.data['cancelled'] as int? ?? 0) : 0;
  }

  Map<String, dynamic> _reconcile = const {'running': false, 'olderHistory': []};

  @override
  Map<String, dynamic> get reconcileView => _reconcile;

  @override
  Future<bool> reconcileFetchHistoryOf(String conversationId) async =>
      (await _sendRequest('reconcile_fetch_history',
              params: {'conversationId': conversationId}))
          .success;

  @override
  Future<bool> reconcileFetchAttachmentsOf(String conversationId) async =>
      (await _sendRequest('reconcile_fetch_attachments',
              params: {'conversationId': conversationId}))
          .success;

  @override
  Future<KeyRotationResult> rotateIdentityKeys() async {
    final resp = await _sendRequest('rotate_identity_keys',
        timeout: const Duration(seconds: 65));
    final data = resp.data;
    final named = KeyRotationOutcome.values.asNameMap()[data['outcome']];
    // No outcome in the answer: an answer that came says nothing (unknown);
    // a request that never left, or no service, started nothing.
    final outcome = named ??
        (resp.success || resp.error == 'Timeout'
            ? KeyRotationOutcome.unknown
            : KeyRotationOutcome.notStarted);
    return (
      outcome: outcome,
      need: (data['need'] as int?) ?? 0,
      have: (data['have'] as int?) ?? 0,
    );
  }

  @override
  void injectTestDevice(String deviceId, String name, String platform) {
    _sendRequest('test_inject_device', params: {
      'deviceId': deviceId,
      'name': name,
      'platform': platform,
    });
  }

  @override
  Map<String, dynamic> testGetKeyRotationRetryState() {
    // Proxy stub: GUI never calls this (E2E harness talks direct IPC).
    return const <String, dynamic>{};
  }

  @override
  void testForceKeyRotationRetry() {
    _sendRequest('test_key_rotation_force_retry');
  }

  // ── Polls (§24) ───────────────────────────────────────────────────

  /// Proxy PollManager — holds cached state from daemon, no local persistence.
  late final PollManager _pollManager = PollManager(
    profileDir: '',
    identityId: _nodeIdHex,
  );

  @override
  PollManager get pollManager => _pollManager;

  @override
  void Function(String pollId, String groupId, String question)? onPollCreated;
  @override
  void Function(String pollId)? onPollTallyUpdated;
  @override
  void Function(String pollId)? onPollStateChanged;

  @override
  void Function(String contactNodeIdHex, int pendingCount)?
      onKeyRotationPendingExpired;

  @override
  void Function(
          String contactNodeIdHex, String displayName, bool wasVerified)?
      onContactIdentityRotated;

  @override
  void Function(String contactNodeIdHex, String displayName)? onContactKeyFork;

  @override
  void Function(String contactNodeIdHex, String displayName,
      int tokensPresent, int tokensRequired)? onRotationCoAuthWarning;
  @override
  void Function(String contactNodeIdHex, String displayName)?
      onRotationRejectionAlert;

  /// §7.5: the daemon parked a rotation-approval request and waits for an
  /// explicit user decision. Answer with [approveRotation] / [rejectRotation]
  /// — not answering sends nothing (silence is not consent). `kind` says
  /// whether this is a key rotation or a device-set change and MUST be shown
  /// to the user; the last argument lists the devices remaining after a
  /// device-set change.
  @override
  void Function(String rotationHashHex, String requestingDeviceIdHex,
          RotationApprovalKind kind, List<String> newDeviceNodeIdHexes)?
      onRotationApprovalRequest;

  @override
  Future<bool> approveRotation(String rotationHashHex) async {
    final resp = await _sendRequest('approve_rotation',
        params: {'rotationHashHex': rotationHashHex});
    return resp.success;
  }

  @override
  Future<bool> rejectRotation(String rotationHashHex) async {
    final resp = await _sendRequest('reject_rotation',
        params: {'rotationHashHex': rotationHashHex});
    return resp.success;
  }

  @override
  Future<List<Map<String, dynamic>>> getPendingRotationApprovals() async {
    final resp = await _sendRequest('get_pending_rotation_approvals');
    if (!resp.success) return const [];
    final list =
        resp.data['pendingRotationApprovals'] as List<dynamic>? ?? const [];
    return list
        .whereType<Map<String, dynamic>>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  @override
  Future<String> createPoll({
    required String question,
    String description = '',
    required PollType pollType,
    required List<PollOption> options,
    required PollSettings settings,
    required String groupIdHex,
  }) async {
    final resp = await _sendRequest('poll_create', params: {
      'question': question,
      'description': description,
      'pollType': pollType.index,
      'options': options.map((o) => o.toJson()).toList(),
      'settings': settings.toJson(),
      'groupId': groupIdHex,
    });
    return resp.data['pollId'] as String? ?? '';
  }

  @override
  Future<bool> submitPollVote({
    required String pollId,
    List<int>? selectedOptions,
    Map<int, DateAvailability>? dateResponses,
    int? scaleValue,
    String? freeText,
  }) async {
    final resp = await _sendRequest('poll_vote', params: {
      'pollId': pollId,
      'selectedOptions': ?selectedOptions,
      'dateResponses':
          dateResponses?.map((k, v) => MapEntry(k.toString(), v.index)),
      'scaleValue': ?scaleValue,
      'freeText': ?freeText,
    });
    return resp.success;
  }

  @override
  Future<bool> submitPollVoteAnonymous({
    required String pollId,
    List<int>? selectedOptions,
    Map<int, DateAvailability>? dateResponses,
    int? scaleValue,
    String? freeText,
  }) async {
    final resp = await _sendRequest('poll_vote_anonymous', params: {
      'pollId': pollId,
      'selectedOptions': ?selectedOptions,
      'dateResponses':
          dateResponses?.map((k, v) => MapEntry(k.toString(), v.index)),
      'scaleValue': ?scaleValue,
      'freeText': ?freeText,
    });
    return resp.success;
  }

  @override
  Future<bool> revokePollVoteAnonymous(String pollId) async {
    final resp = await _sendRequest('poll_vote_revoke', params: {
      'pollId': pollId,
    });
    return resp.success;
  }

  @override
  Future<bool> updatePoll(String pollId, {
    bool? close,
    bool? reopen,
    List<PollOption>? addOptions,
    List<int>? removeOptions,
    int? newDeadline,
    bool delete = false,
  }) async {
    final resp = await _sendRequest('poll_update', params: {
      'pollId': pollId,
      'close': ?close,
      'reopen': ?reopen,
      'addOptions': addOptions?.map((o) => o.toJson()).toList(),
      'removeOptions': ?removeOptions,
      'newDeadline': ?newDeadline,
      'delete': delete,
    });
    return resp.success;
  }

  @override
  Future<String?> convertDatePollToEvent(String pollId, int winningOptionId) async {
    final resp = await _sendRequest('poll_convert_to_event', params: {
      'pollId': pollId,
      'winningOptionId': winningOptionId,
    });
    if (!resp.success) return null;
    return resp.data['eventId'] as String?;
  }

  @override
  Future<bool> isPollFinal(String pollId) async {
    final resp = await _sendRequest('poll_finality', params: {'pollId': pollId});
    if (!resp.success) return false;
    return resp.data['final'] == true;
  }

  /// Refresh poll state from the daemon (used on open_chat / Settings entry).
  Future<void> fetchPolls({String? groupIdHex}) async {
    final resp = await _sendRequest('poll_list', params: {
      'groupId': ?groupIdHex,
    });
    if (!resp.success) return;
    _pollManager.polls.clear();
    final list = resp.data['polls'] as List<dynamic>? ?? [];
    for (final p in list) {
      try {
        final poll = Poll.fromJson((p as Map).cast<String, dynamic>());
        _pollManager.polls[poll.pollId] = poll;
      } catch (_) {}
    }
  }

  /// Compute the local tally for a given poll. Returns an empty tally if
  /// the poll is unknown.
  PollTally pollTally(String pollId) => _pollManager.computeTally(pollId);

  // ── Calendar (§23) ──────────────────────────────────────────────

  /// Proxy CalendarManager — holds cached state from daemon, no local persistence.
  late final CalendarManager _calendarManager = CalendarManager(
    profileDir: '',
    identityId: _nodeIdHex,
  );

  @override
  CalendarManager get calendarManager => _calendarManager;

  @override
  IdentityContext get identity =>
      throw UnsupportedError('IdentityContext not available via IPC — use nodeIdHex');

  /// Calendar callbacks (forwarded from daemon events).
  void Function(String senderNodeIdHex, String eventId, String title)? onCalendarInviteReceived;
  void Function(String eventId, String responderNodeIdHex, RsvpStatus status)? onCalendarRsvpReceived;
  void Function(String eventId)? onCalendarEventUpdated;
  void Function(String eventId, String title, int minutesBefore)? onCalendarReminderDue;

  /// Fired after a sync run finishes. Payload contains pull/push counters.
  void Function(Map<String, dynamic> payload)? onCalendarSyncCompleted;
  /// Fired after the user successfully completes the Google OAuth2 flow.
  void Function(String accountEmail)? onCalendarSyncGoogleConnected;
  /// Fired when the Google OAuth2 flow fails (timeout, user denied, etc).
  void Function(String error)? onCalendarSyncGoogleError;
  /// Fired when a provider queues a conflict for user decision
  /// (askOnConflict=true). Payload matches PendingConflict.toJson().
  void Function(Map<String, dynamic> conflict)? onCalendarSyncConflictPending;

  @override
  Future<String> createCalendarEvent(CalendarEvent event) async {
    final resp = await _sendRequest('calendar_create_event', params: {
      'event': event.toJson(),
    });
    if (resp.success) {
      // Optimistic update: add to local proxy cache
      _calendarManager.events[event.eventId] = event;
    }
    return event.eventId;
  }

  @override
  Future<bool> updateCalendarEvent(String eventIdHex, {
    String? title, String? description, String? location,
    int? startTime, int? endTime, bool? allDay, bool? hasCall,
    List<int>? reminders, String? recurrenceRule,
    bool? taskCompleted, int? taskPriority, bool? cancelled,
    List<String>? attendeeNodeIds,
  }) async {
    final resp = await _sendRequest('calendar_update_event', params: {
      'eventId': eventIdHex,
      'updates': {
        'title': ?title,
        'description': ?description,
        'location': ?location,
        'startTime': ?startTime,
        'endTime': ?endTime,
        'allDay': ?allDay,
        'hasCall': ?hasCall,
        'reminders': ?reminders,
        'recurrenceRule': ?recurrenceRule,
        'taskCompleted': ?taskCompleted,
        'taskPriority': ?taskPriority,
        'cancelled': ?cancelled,
        'attendeeNodeIds': ?attendeeNodeIds,
      },
    });
    if (resp.success) {
      // Optimistic update: apply to local proxy cache
      _calendarManager.updateEvent(eventIdHex,
        title: title, description: description, location: location,
        startTime: startTime, endTime: endTime, allDay: allDay,
        hasCall: hasCall, reminders: reminders, recurrenceRule: recurrenceRule,
        taskCompleted: taskCompleted, taskPriority: taskPriority,
      );
    }
    return resp.success;
  }

  @override
  Future<bool> deleteCalendarEvent(String eventIdHex) async {
    final resp = await _sendRequest('calendar_delete_event', params: {
      'eventId': eventIdHex,
    });
    if (resp.success) {
      _calendarManager.events.remove(eventIdHex);
    }
    return resp.success;
  }

  @override
  Future<void> sendCalendarInvite(CalendarEvent event) async {
    // In IPC context, createCalendarEvent already handles group invites
    await createCalendarEvent(event);
  }

  @override
  Future<void> sendCalendarRsvp(String eventIdHex, RsvpStatus status, {int? proposedStart, int? proposedEnd, String? comment}) async {
    final resp = await _sendRequest('calendar_send_rsvp', params: {
      'eventId': eventIdHex,
      'status': status.index,
      'proposedStart': ?proposedStart,
      'proposedEnd': ?proposedEnd,
      'comment': ?comment,
    });
    if (resp.success) {
      // The daemon records the own answer in the event (calendar_protocol_
      // service.dart `sendCalendarRsvp`); the mirror the card reads does
      // the same, as `createCalendarEvent` does for a new event.
      _calendarManager.setRsvp(eventIdHex, _nodeIdHex, status);
      onStateChanged?.call();
    }
  }

  @override
  Future<void> sendCalendarUpdate(String eventIdHex) async {
    final event = _calendarManager.events[eventIdHex];
    if (event == null) return;
    await _sendRequest('calendar_update_event', params: {
      'eventId': eventIdHex,
      'updates': {
        'title': event.title,
        'description': event.description,
        'location': event.location,
        'startTime': event.startTime,
        'endTime': event.endTime,
        'allDay': event.allDay,
        'recurrenceRule': event.recurrenceRule,
        'hasCall': event.hasCall,
        'reminders': event.reminders,
        'taskCompleted': event.taskCompleted,
        'taskPriority': event.taskPriority,
      },
    });
  }

  @override
  Future<void> sendCalendarDelete(String eventIdHex) async {
    await _sendRequest('calendar_delete_event', params: {
      'eventId': eventIdHex,
    });
    _calendarManager.events.remove(eventIdHex);
  }

  // §18.1.5: the Free/Busy release per contact. The daemon holds it; this
  // map mirrors what a fetch or a set returned so the synchronous getter
  // can answer while a switch is drawn. A contact not yet in the map is
  // fetched once and the surface redrawn when the answer differs.
  final Map<String, bool> _freeBusyReleased = {};
  final Set<String> _freeBusyReleaseFetching = {};

  @override
  bool isFreeBusyReleased(String contactNodeIdHex) {
    final cached = _freeBusyReleased[contactNodeIdHex];
    if (cached != null) return cached;
    if (_freeBusyReleaseFetching.add(contactNodeIdHex)) {
      unawaited(_fetchFreeBusyRelease(contactNodeIdHex));
    }
    return false;
  }

  Future<void> _fetchFreeBusyRelease(String contactNodeIdHex) async {
    try {
      final resp = await _sendRequest('calendar_get_free_busy_release',
          params: {'contactId': contactNodeIdHex});
      if (!resp.success) return;
      final released = resp.data['released'] as bool? ?? false;
      final before = _freeBusyReleased[contactNodeIdHex];
      _freeBusyReleased[contactNodeIdHex] = released;
      if (before != released) onStateChanged?.call();
    } finally {
      _freeBusyReleaseFetching.remove(contactNodeIdHex);
    }
  }

  @override
  Future<void> setFreeBusyRelease(String contactNodeIdHex, bool released) async {
    // Cached value first so the switch follows at once; the daemon is
    // authoritative and writes or deletes the copy at the contact.
    _freeBusyReleased[contactNodeIdHex] = released;
    onStateChanged?.call();
    final resp = await _sendRequest('calendar_set_free_busy_release', params: {
      'contactId': contactNodeIdHex,
      'released': released,
    });
    if (!resp.success) {
      CLogger.get('ipc-client', profileDir: profileDir)
          .warn('calendar_set_free_busy_release failed: ${resp.error}');
      _freeBusyReleased.remove(contactNodeIdHex);
      onStateChanged?.call();
    }
  }

  @override
  Future<PeerFreeBusy?> peerFreeBusy(
      String contactNodeIdHex, int rangeStart, int rangeEnd) async {
    final resp = await _sendRequest('calendar_get_peer_free_busy', params: {
      'contactId': contactNodeIdHex,
      'start': rangeStart,
      'end': rangeEnd,
    });
    if (!resp.success || resp.data['none'] == true) return null;
    return PeerFreeBusy.fromJson(resp.data);
  }

  @override
  Future<void> setFreeBusySettings(FreeBusySettings settings) async {
    final resp = await _sendRequest('calendar_set_free_busy_settings',
        params: {'settings': settings.toJson()});
    if (!resp.success) {
      CLogger.get('ipc-client', profileDir: profileDir)
          .warn('calendar_set_free_busy_settings failed: ${resp.error}');
    }
  }

  /// Refills the calendar mirror, THEN tells the surface. The event card in
  /// the chat (§18.1.7) looks its event up in this mirror while it builds;
  /// a redraw ordered before the answer came drew "event not available"
  /// and nothing redrew it once the events were there. Also run when the
  /// mirror's content is unknown — a new connection (the GUI started after
  /// the invitation arrived) and a switch of identity.
  Future<void> _refreshCalendarMirror() async {
    try {
      await fetchCalendarEvents();
    } finally {
      onStateChanged?.call();
    }
  }

  /// Fetch calendar events from daemon and populate proxy CalendarManager.
  Future<void> fetchCalendarEvents({int? windowStart, int? windowEnd}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final resp = await _sendRequest('calendar_list_events', params: {
      'windowStart': windowStart ?? now - 30 * 24 * 60 * 60 * 1000,
      'windowEnd': windowEnd ?? now + 90 * 24 * 60 * 60 * 1000,
    });
    if (resp.success) {
      _calendarManager.events.clear();
      final eventsList = resp.data['events'] as List<dynamic>? ?? [];
      for (final e in eventsList) {
        final eventJson = e as Map<String, dynamic>;
        try {
          final event = CalendarEvent.fromJson(eventJson);
          _calendarManager.events[event.eventId] = event;
        } catch (_) {}
      }
    }
  }

  // ── Calendar Sync (§23.8) ─────────────────────────────────────────

  /// Get current sync status (providers, last sync, errors).
  Future<Map<String, dynamic>> getCalendarSyncStatus() async {
    final resp = await _sendRequest('calendar_sync_status');
    if (!resp.success) return {};
    return (resp.data['status'] as Map?)?.cast<String, dynamic>() ?? {};
  }

  /// Trigger an immediate sync. Returns true if accepted; actual result
  /// arrives via the 'calendar_sync_completed' event.
  Future<bool> triggerCalendarSync() async {
    final resp = await _sendRequest('calendar_sync_trigger');
    return resp.success;
  }

  /// Probe a CalDAV server with the given credentials and return the
  /// discovered calendar list. Does not persist anything.
  Future<List<Map<String, dynamic>>> caldavListCalendars({
    required String serverUrl,
    required String username,
    required String password,
  }) async {
    final resp = await _sendRequest('calendar_sync_caldav_list_calendars', params: {
      'config': {
        'serverUrl': serverUrl,
        'username': username,
        'password': password,
      },
    });
    if (!resp.success) throw Exception(resp.error ?? 'discovery failed');
    return ((resp.data['calendars'] as List?) ?? [])
        .map((e) => (e as Map).cast<String, dynamic>())
        .toList();
  }

  /// Save a CalDAV configuration for the active identity.
  Future<Map<String, dynamic>> configureCaldav({
    required String serverUrl,
    required String username,
    required String password,
    String? calendarUrl,
    String direction = 'bidirectional',
  }) async {
    final resp = await _sendRequest('calendar_sync_configure_caldav', params: {
      'config': <String, dynamic>{
        'serverUrl': serverUrl,
        'username': username,
        'password': password,
        // ignore: use_null_aware_elements
        if (calendarUrl != null) 'calendarUrl': calendarUrl,
        'direction': direction,
      },
    });
    if (!resp.success) throw Exception(resp.error ?? 'configure failed');
    return (resp.data['status'] as Map?)?.cast<String, dynamic>() ?? {};
  }

  Future<void> removeCaldavSync() async {
    final resp = await _sendRequest('calendar_sync_remove_caldav');
    if (!resp.success) throw Exception(resp.error ?? 'remove failed');
  }

  /// Begin Google OAuth2 consent flow. Returns the auth URL to open in the
  /// system browser. The daemon listens for the callback and fires a
  /// 'calendar_sync_google_connected' event on success.
  Future<String> startGoogleOauth({required String clientId}) async {
    final resp = await _sendRequest('calendar_sync_google_oauth_start', params: {
      'clientId': clientId,
    });
    if (!resp.success) throw Exception(resp.error ?? 'oauth start failed');
    return resp.data['authUrl'] as String;
  }

  Future<void> removeGoogleSync() async {
    final resp = await _sendRequest('calendar_sync_remove_google');
    if (!resp.success) throw Exception(resp.error ?? 'remove failed');
  }

  // ── Exchange (EWS) sync ───────────────────────────────────────────

  /// Configure Exchange sync with Basic auth (on-premise).
  Future<Map<String, dynamic>> configureExchange({
    required String serverUrl,
    required String email,
    required String username,
    required String password,
    String direction = 'bidirectional',
  }) async {
    final resp = await _sendRequest('calendar_sync_configure_exchange', params: {
      'config': <String, dynamic>{
        'serverUrl': serverUrl,
        'email': email,
        'username': username,
        'password': password,
        'direction': direction,
      },
    });
    if (!resp.success) throw Exception(resp.error ?? 'configure failed');
    return (resp.data['status'] as Map?)?.cast<String, dynamic>() ?? {};
  }

  /// Begin Exchange OAuth2 consent flow (Microsoft 365). Returns the auth
  /// URL to open in the system browser.
  Future<String> startExchangeOauth({
    required String clientId,
    required String email,
    String direction = 'bidirectional',
  }) async {
    final resp = await _sendRequest('calendar_sync_exchange_oauth_start', params: {
      'clientId': clientId,
      'email': email,
      'direction': direction,
    });
    if (!resp.success) throw Exception(resp.error ?? 'oauth start failed');
    return resp.data['authUrl'] as String;
  }

  /// Remove Exchange sync configuration for the active identity.
  Future<void> removeExchangeSync() async {
    final resp = await _sendRequest('calendar_sync_remove_exchange');
    if (!resp.success) throw Exception(resp.error ?? 'remove failed');
  }

  /// Run EWS Autodiscover for the given email to find the server URL.
  Future<String> ewsAutodiscover({required String email}) async {
    final resp = await _sendRequest('calendar_sync_ews_autodiscover', params: {
      'email': email,
    });
    if (!resp.success) throw Exception(resp.error ?? 'autodiscover failed');
    return resp.data['serverUrl'] as String;
  }

  /// Tell the daemon whether the calendar UI is in the foreground. Switches
  /// sync cadence between aggressive (foreground, ~3 min) and conservative
  /// (background, ~15 min).
  Future<void> setCalendarSyncForeground(bool foreground) async {
    await _sendRequest('calendar_sync_set_foreground', params: {
      'foreground': foreground,
    });
  }

  // ── Windows: the daemon's inbound firewall rule (v4_2 §22.x) ──────────

  /// `{state, exe}` from the daemon: `state` is a [WindowsFirewallState]
  /// name, `exe` the daemon's own program path — the path the rule must
  /// name. [recheck] makes the daemon check again (after "Allow in
  /// firewall"). Empty map when the daemon does not answer it.
  Future<Map<String, dynamic>> windowsFirewall({bool recheck = false}) async {
    final resp = await _sendRequest(
        recheck ? 'windows_firewall_recheck' : 'windows_firewall_state',
        // The daemon's check runs PowerShell (bounded at 60 s there).
        timeout: const Duration(seconds: 65));
    if (!resp.success) return {};
    return resp.data.cast<String, dynamic>();
  }

  // ── Local CalDAV server (§23.8.7) ─────────────────────────────────

  /// Current state of the embedded CalDAV server.
  /// Shape: `{enabled, running, port, hasToken, token, baseUrl,
  /// identities: [{shortId, displayName, calendarUrl}, ...]}`.
  Future<Map<String, dynamic>> getCalDAVServerState() async {
    final resp = await _sendRequest('caldav_server_state');
    if (!resp.success) return {};
    return resp.data.cast<String, dynamic>();
  }

  /// Enable or disable the embedded CalDAV server. Returns the new state.
  Future<Map<String, dynamic>> setCalDAVServerEnabled(bool enabled) async {
    final resp = await _sendRequest('caldav_server_set_enabled', params: {
      'enabled': enabled,
    });
    if (!resp.success) {
      throw Exception(resp.error ?? 'caldav_server_set_enabled failed');
    }
    return resp.data.cast<String, dynamic>();
  }

  /// Generate a new random auth token for the embedded CalDAV server.
  /// Returns the new state (including the new token).
  Future<Map<String, dynamic>> regenerateCalDAVServerToken() async {
    final resp = await _sendRequest('caldav_server_regenerate_token');
    if (!resp.success) {
      throw Exception(
          resp.error ?? 'caldav_server_regenerate_token failed');
    }
    return resp.data.cast<String, dynamic>();
  }

  /// Change the listening port of the embedded CalDAV server. Returns
  /// the new state.
  Future<Map<String, dynamic>> setCalDAVServerPort(int port) async {
    final resp = await _sendRequest('caldav_server_set_port', params: {
      'port': port,
    });
    if (!resp.success) {
      throw Exception(resp.error ?? 'caldav_server_set_port failed');
    }
    return resp.data.cast<String, dynamic>();
  }

  /// Configure a local `.ics` file bridge (for Thunderbird/Outlook/Apple
  /// Calendar subscription). [direction] is `export`, `import`, or
  /// `bidirectional`.
  Future<void> configureLocalIcs({
    required String filePath,
    String direction = 'export',
    bool askOnConflict = false,
  }) async {
    final resp = await _sendRequest('calendar_sync_configure_local_ics', params: {
      'config': <String, dynamic>{
        'filePath': filePath,
        'direction': direction,
        'askOnConflict': askOnConflict,
      },
    });
    if (!resp.success) throw Exception(resp.error ?? 'configure failed');
  }

  Future<void> removeLocalIcsSync() async {
    final resp = await _sendRequest('calendar_sync_remove_local_ics');
    if (!resp.success) throw Exception(resp.error ?? 'remove failed');
  }

  /// Fetch the conflict log (resolved + pending).
  Future<Map<String, List<Map<String, dynamic>>>> listCalendarConflicts() async {
    final resp = await _sendRequest('calendar_sync_list_conflicts');
    if (!resp.success) return {'conflicts': [], 'pending': []};
    return {
      'conflicts': ((resp.data['conflicts'] as List?) ?? [])
          .map((e) => (e as Map).cast<String, dynamic>())
          .toList(),
      'pending': ((resp.data['pending'] as List?) ?? [])
          .map((e) => (e as Map).cast<String, dynamic>())
          .toList(),
    };
  }

  Future<void> clearCalendarConflicts() async {
    await _sendRequest('calendar_sync_clear_conflicts');
  }

  /// Restore the losing event from a recorded conflict.
  Future<bool> restoreCalendarConflict(String conflictId) async {
    final resp = await _sendRequest('calendar_sync_restore_conflict', params: {
      'conflictId': conflictId,
    });
    return resp.success;
  }

  /// Resolve a pending conflict by choosing which side to keep.
  /// [keep] must be `"local"` or `"external"`.
  Future<bool> resolvePendingCalendarConflict(
      String conflictId, String keep) async {
    final resp = await _sendRequest('calendar_sync_resolve_pending', params: {
      'conflictId': conflictId,
      'keep': keep,
    });
    return resp.success;
  }

  // ── Feature ②: Manual Reconnect (§12.3.1) ───────────────────────────────

  /// Trigger the full §12.3 recovery sequence on demand.
  ///
  /// The server enforces a 60-second debounce (mirrors Stage-5 cooldown).
  /// Returns a map with:
  ///   - `debounced` (bool): true if the call was suppressed by the cooldown
  ///   - `remainingSeconds` (int): seconds until the next call is allowed
  ///     (only meaningful when `debounced == true`)
  Future<Map<String, dynamic>> manualReconnect() async {
    final resp = await _sendRequest('manual_reconnect');
    if (!resp.success) return {'debounced': false};
    return {
      'debounced': resp.data['debounced'] as bool? ?? false,
      'remainingSeconds': resp.data['remainingSeconds'] as int? ?? 0,
    };
  }

  /// The daemon runs the edge; the command stays `manual_reconnect`, so a
  /// GUI and a daemon of different builds of one installation still agree.
  @override
  Future<Map<String, dynamic>> reconnect() => manualReconnect();

  // ── Media archive: share identity and narrowing (§21.6, S394) ──────────

  @override
  Future<Map<String, dynamic>?> getArchiveShareStatus() async {
    final resp = await _sendRequest('archive_status');
    return resp.success ? Map<String, dynamic>.from(resp.data) : null;
  }

  @override
  Future<bool> rebindArchiveShare() async =>
      (await _sendRequest('archive_rebind_share')).success;

  @override
  Future<Map<String, dynamic>?> captureArchiveNetwork() async {
    final resp = await _sendRequest('archive_capture_network');
    return resp.success ? Map<String, dynamic>.from(resp.data) : null;
  }

  @override
  Future<bool> clearArchiveNetworks() async =>
      (await _sendRequest('archive_clear_networks')).success;

  // ── Media archive: the setting (§21.6, S410 E10) ───────────────────────

  @override
  Future<ArchiveSettingsView?> getArchiveSettings() async {
    final resp = await _sendRequest('archive_settings_get');
    if (!resp.success) return null;
    return ArchiveSettingsView.fromJson(Map<String, dynamic>.from(resp.data));
  }

  @override
  Future<bool> setArchiveSettings(ArchiveConfig config,
      {String? password}) async {
    // The setting goes without its password field; the password only when
    // the user typed one (`null`: the daemon keeps the stored one).
    final resp = await _sendRequest('archive_settings_set', params: {
      'config': config.withArchivePassword(null).toJson(),
      'password': ?password,
    });
    return resp.success;
  }

  @override
  Future<({bool reachable, ShareIdentityState? identity})?>
      testArchiveShare() async {
    final resp = await _sendRequest('archive_test_connection');
    final reachable = resp.data['reachable'];
    if (reachable is! bool) return null; // no share configured, or no answer
    final identity = resp.data['identity'] as String?;
    return (
      reachable: reachable,
      identity: identity == null
          ? null
          : ShareIdentityState.values.asNameMap()[identity],
    );
  }

  /// The surface behind IPC is Linux/Windows: its daemon logs in to an SFTP
  /// share with the operating-system account's keys and/or the share
  /// password (`ArchiveTransport.forProtocol`), not with an identity key —
  /// there is none to show, and no IPC command for it.
  @override
  Future<String?> archiveSftpPublicKey({bool create = false}) async => null;

  // ── Binary Seeding (§19.6.2) ─────────────────────────────────────────────

  /// WITHOUT CALLER, RE-MEASURED (S361) — but its counterpart answers
  /// again (02.09.2026).
  ///
  /// Here stood that `seed_binary` had been dropped server-side with the
  /// CUT (2026-08-31) and fell into the `default` branch ("Unknown
  /// command"). That applied until 02.09.2026 and no longer applies: the
  /// case is back in `ipc_server.dart`, the body lies as
  /// `CleonaService.seedBinaryFromFile` in `cleona_service_pure.dart`.
  /// The reasoning there in short: the deleted body only touches the local
  /// fragment store, and `_selfSeedCurrentBinary` takes the same path at
  /// start anyway.
  ///
  /// STILL APPLIES UNCHANGED: this method has no caller in `lib/` or
  /// `test/`. The callers of the WIRE COMMAND
  /// (`test/e2e/tests/binary-update.spec.ts`,
  /// `scripts/publish-in-network-update.sh:191`) bypass the client here
  /// and go directly via the raw IPC string. It stays nevertheless — it is
  /// the typed connection for GUI code. `maxFragments` fell with
  /// S407-UPDATEFRAGMENTE: only the complete object is stored.
  Future<Map<String, dynamic>> seedBinary({
    required String platform,
    required String version,
    required String filePath,
  }) async {
    final resp = await _sendRequest('seed_binary', params: {
      'platform': platform,
      'version': version,
      'filePath': filePath,
    });
    return resp.data;
  }

  Future<Map<String, dynamic>> getSeededPlatforms() async {
    final resp = await _sendRequest('get_seeded_platforms');
    return resp.data;
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    _link?.close();
    _link = null;
    _connected = false;
  }

  /// Disconnect GUI client (does NOT stop the daemon).
  Future<void> disconnect() async {
    await stop();
  }
}

/// The IPC proxy of [SystemChannelApi] (S407 SK-4). Each method is one
/// command; a failed answer throws — a preview that cannot be fetched must
/// not look like an empty one (the lesson of S368, `buildLogReport`).
class _IpcSystemChannels implements SystemChannelApi {
  final IpcClient _c;
  final StreamController<void> _changed = StreamController<void>.broadcast();

  _IpcSystemChannels(this._c);

  Future<Map<String, dynamic>> _ok(IpcResponse r) async {
    if (!r.success) {
      throw StateError('system channels: ${r.error ?? 'no answer'}');
    }
    return r.data;
  }

  @override
  Stream<void> get changes => _changed.stream;

  @override
  Future<List<BugLogGroupView>> bugLog() async {
    final d = await _ok(await _c._sendRequest('syschan_bug_log'));
    return [
      for (final g in (d['groups'] as List? ?? const []))
        groupFromJson((g as Map).cast<String, dynamic>())
    ];
  }

  @override
  Future<List<FeatureRequestView>> featureRequests() async {
    final d = await _ok(await _c._sendRequest('syschan_feature_requests'));
    return [
      for (final f in (d['requests'] as List? ?? const []))
        requestFromJson((f as Map).cast<String, dynamic>())
    ];
  }

  @override
  Future<void> channelOpened(int channel) async => _ok(await _c
      ._sendRequest('syschan_channel_opened', params: {'channel': channel}));

  @override
  Future<void> markSeen(int channel, List<String> idHexes) async =>
      _ok(await _c._sendRequest('syschan_mark_seen',
          params: {'channel': channel, 'ids': idHexes}));

  @override
  Future<SystemDepositPreview> prepare(SystemDraft draft) async =>
      previewFromJson(await _ok(await _c._sendRequest('syschan_prepare',
          params: {'draft': draftToJson(draft)})));

  @override
  Future<SystemSendResult> send(String token, SystemSendChoice choice) async =>
      resultFromJson(await _ok(await _c._sendRequest('syschan_send',
          params: {'token': token, 'choice': choice.name})));

  @override
  Future<void> discard(String token) async => _ok(
      await _c._sendRequest('syschan_discard', params: {'token': token}));

  @override
  Future<SystemSendResult> vote(String requestIdHex, int option) async =>
      resultFromJson(await _ok(await _c._sendRequest('syschan_vote',
          params: {'id': requestIdHex, 'option': option})));

  @override
  Future<SystemSendResult> retract(String idHex) async => resultFromJson(
      await _ok(await _c._sendRequest('syschan_retract', params: {'id': idHex})));

  @override
  Future<bool> holdersKnown() async =>
      (await _ok(await _c._sendRequest('syschan_holders_known')))['known'] ==
      true;
}
