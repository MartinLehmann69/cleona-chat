/// The worker isolate that holds the translation engine (v4_2 §21.7a).
///
/// WHY AN ISOLATE OF ITS OWN. Loading a direction takes 0.2–0.5 s and a
/// translation up to ~550 ms (S407-BERGAMOT-PROBE.md §6); in the isolate that
/// serves the IPC socket or the window that would stall every other request.
/// The worker also bounds a failure: an exception, a refused model or a call
/// that does not come back ends at most this isolate — the request fails, the
/// next one starts a fresh worker. What an isolate cannot bound is a native
/// crash of the engine itself (it shares the process); that is why every
/// model file is checked against its fixed SHA-256 before it is loaded
/// (`translation_models.dart`, §23.8), and why the C layer catches every
/// engine exception (`native/cleona_translate/`).
///
/// MEMORY. At most two directions are loaded at a time — exactly what one
/// route through the pivot language needs (up to ~419 MB measured on the
/// Pixel 8 Pro, S407). After [idleLimit] without a request the worker is
/// ended and the memory returns to the system. That is a one-shot timer in
/// this process, re-armed per request; it touches no socket (§1.2).
///
/// One worker per process: every identity of a daemon shares it, as they
/// share the model files.
library;

import 'dart:async';
import 'dart:isolate';

import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/platform/app_paths.dart';
import 'package:cleona/core/translation/bergamot_ffi.dart';
import 'package:cleona/core/translation/translation_engine.dart';

/// The worker could not answer: the library is missing, the engine refused,
/// or the call did not come back in time. [notAvailable] marks the first.
class TranslationWorkerException implements Exception {
  final String message;
  final bool notAvailable;
  TranslationWorkerException(this.message, {this.notAvailable = false});
  @override
  String toString() => 'TranslationWorkerException: $message';
}

/// One direction of a route as the worker loads it: a key (`from-to`) and
/// its checked files.
class WorkerDirection {
  final String key;
  final ModelFilePaths paths;
  const WorkerDirection(this.key, this.paths);
}

class TranslationWorker {
  TranslationWorker({
    this.engineFactory = bergamotEngineFactory,
    this.callTimeout = const Duration(seconds: 60),
    this.idleLimit = const Duration(minutes: 5),
  });

  /// The one worker of this process.
  static final TranslationWorker shared = TranslationWorker();

  final TranslationEngineFactory engineFactory;

  /// Longest wait for one answer; a worker that exceeds it is ended.
  final Duration callTimeout;

  /// Idle time after which the worker (and its loaded models) goes.
  final Duration idleLimit;

  late final CLogger _log =
      CLogger.get('translation', profileDir: AppPaths.dataDir);

  Isolate? _isolate;
  SendPort? _send;
  ReceivePort? _receive;
  Future<void>? _starting;
  Timer? _idle;
  int _nextId = 1;
  final Map<int, Completer<Object?>> _pending = {};

  /// `false` once the engine reported that the library is missing — it does
  /// not appear later in the same process. `null` until first probed.
  bool? _libraryAvailable;
  bool? get libraryAvailable => _libraryAvailable;

  /// Whether a worker isolate runs now (for the smoke).
  bool get isRunning => _isolate != null;

  /// CLD2's code for [text].
  Future<({String code, bool reliable})> detect(String text) async {
    final r = await _call({'op': 'detect', 'text': text}) as List;
    return (code: r[0] as String, reliable: r[1] as bool);
  }

  /// Translates [text] along [route] (one direction, or two through the
  /// pivot language).
  Future<String> translate(String text, List<WorkerDirection> route) async {
    if (route.isEmpty || route.length > 2) {
      throw TranslationWorkerException('route of ${route.length} directions');
    }
    final r = await _call({
      'op': 'translate',
      'text': text,
      'route': [
        for (final d in route) [d.key, d.paths.toList()]
      ],
    });
    return r as String;
  }

  /// Frees a direction if it is loaded (its files are being deleted).
  Future<void> drop(String key) async {
    if (_isolate == null) return;
    try {
      await _call({'op': 'drop', 'key': key});
    } on TranslationWorkerException {
      // A worker that cannot drop is ended anyway; nothing to free then.
    }
  }

  /// Ends the worker now; pending requests fail.
  void shutdown() => _end('shut down');

  Future<Object?> _call(Map<String, Object?> request) async {
    if (_libraryAvailable == false) {
      throw TranslationWorkerException('translation library not available',
          notAvailable: true);
    }
    await _ensureStarted();
    final send = _send;
    if (send == null) {
      throw TranslationWorkerException('worker did not start');
    }
    _idle?.cancel();
    final id = _nextId++;
    final c = Completer<Object?>();
    _pending[id] = c;
    send.send({...request, 'id': id});
    try {
      return await c.future.timeout(callTimeout);
    } on TimeoutException {
      _log.warn('Translation worker gave no answer within '
          '${callTimeout.inSeconds} s — ended');
      _end('timeout');
      throw TranslationWorkerException('no answer in time');
    } finally {
      _pending.remove(id);
      if (_pending.isEmpty && _isolate != null) {
        _idle = Timer(idleLimit, () => _end('idle'));
      }
    }
  }

  Future<void> _ensureStarted() {
    if (_send != null) return Future.value();
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<void> _start() async {
    final receive = ReceivePort();
    final ready = Completer<void>();
    receive.listen((msg) {
      if (msg is SendPort) {
        _send = msg;
        return;
      }
      if (msg is! Map) return;
      if (msg.containsKey('ready')) {
        if (msg['ready'] == true) {
          _libraryAvailable = true;
          if (!ready.isCompleted) ready.complete();
        } else {
          if (msg['notAvailable'] == true) _libraryAvailable = false;
          if (!ready.isCompleted) {
            ready.completeError(TranslationWorkerException(
                msg['error'] as String? ?? 'engine not ready',
                notAvailable: msg['notAvailable'] == true));
          }
        }
        return;
      }
      final c = _pending[msg['id']];
      if (c == null || c.isCompleted) return;
      if (msg['ok'] == true) {
        c.complete(msg['value']);
      } else {
        c.completeError(TranslationWorkerException(
            msg['error'] as String? ?? 'engine error'));
      }
    });
    _receive = receive;
    // The isolate's end (an uncaught error ends it, `errorsAreFatal`) comes
    // on a port of its own: every pending call fails at once instead of
    // waiting for [callTimeout].
    final exit = ReceivePort();
    exit.listen((_) {
      exit.close();
      if (!ready.isCompleted) {
        ready.completeError(TranslationWorkerException('worker ended'));
      }
      if (identical(_receive, receive)) _end('ended', killed: true);
    });
    try {
      _isolate = await Isolate.spawn(
        _workerMain,
        [receive.sendPort, engineFactory, AppPaths.dataDir],
        onExit: exit.sendPort,
        onError: exit.sendPort,
        errorsAreFatal: true,
        debugName: 'translation-worker',
      );
    } catch (e) {
      exit.close();
      _end('spawn failed');
      throw TranslationWorkerException('worker did not start: ${e.runtimeType}');
    }
    try {
      await ready.future.timeout(callTimeout);
    } on TimeoutException {
      _end('start timeout');
      throw TranslationWorkerException('worker did not start in time');
    } on TranslationWorkerException {
      _end('not ready');
      rethrow;
    }
  }

  void _end(String why, {bool killed = false}) {
    _idle?.cancel();
    _idle = null;
    final iso = _isolate;
    _isolate = null;
    _send = null;
    _receive?.close();
    _receive = null;
    if (!killed) iso?.kill(priority: Isolate.immediate);
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(TranslationWorkerException('worker $why'));
      }
    }
    _pending.clear();
    if (iso != null) _log.info('Translation worker ended ($why)');
  }
}

// ── Inside the worker isolate ──────────────────────────────────────────────

/// Loaded directions, oldest first; at most [_kMaxLoaded].
const int _kMaxLoaded = 2;

void _workerMain(List<Object?> args) {
  final reply = args[0] as SendPort;
  final factory = args[1] as TranslationEngineFactory;
  // Statics are per isolate: the data directory set by the platform layer
  // (Android/iOS/macOS) must be carried over, or the library's log lands
  // elsewhere.
  AppPaths.setDataDir(args[2] as String);

  final TranslationEngine engine;
  try {
    engine = factory();
  } on TranslationNotAvailableException catch (e) {
    reply.send({'ready': false, 'notAvailable': true, 'error': e.message});
    return;
  } catch (e) {
    reply.send({'ready': false, 'error': e.runtimeType.toString()});
    return;
  }

  final loaded = <String, Object>{};
  final order = <String>[];

  Object use(String key, ModelFilePaths paths, Set<String> keep) {
    final have = loaded[key];
    if (have != null) {
      order
        ..remove(key)
        ..add(key);
      return have;
    }
    while (order.length >= _kMaxLoaded) {
      final victim = order.firstWhere((k) => !keep.contains(k),
          orElse: () => order.first);
      order.remove(victim);
      final h = loaded.remove(victim);
      if (h != null) engine.free(h);
    }
    final h = engine.load(paths);
    loaded[key] = h;
    order.add(key);
    return h;
  }

  final port = ReceivePort();
  reply.send(port.sendPort);
  reply.send({'ready': true});
  port.listen((msg) {
    if (msg is! Map) return;
    final id = msg['id'];
    try {
      switch (msg['op']) {
        case 'detect':
          final d = engine.detect(msg['text'] as String);
          reply.send({'id': id, 'ok': true, 'value': [d.code, d.reliable]});
        case 'translate':
          final route = [
            for (final r in msg['route'] as List)
              (
                key: (r as List)[0] as String,
                paths: ModelFilePaths.fromList(r[1] as List),
              )
          ];
          final keys = {for (final r in route) r.key};
          final first = use(route[0].key, route[0].paths, keys);
          final second =
              route.length > 1 ? use(route[1].key, route[1].paths, keys) : null;
          final out =
              engine.translate(first, msg['text'] as String, second: second);
          reply.send({'id': id, 'ok': true, 'value': out});
        case 'drop':
          final key = msg['key'] as String;
          order.remove(key);
          final h = loaded.remove(key);
          if (h != null) engine.free(h);
          reply.send({'id': id, 'ok': true, 'value': null});
        default:
          reply.send({'id': id, 'ok': false, 'error': 'unknown op'});
      }
    } on TranslationEngineException catch (e) {
      // The engine's message names a file or a status, never the text.
      reply.send({'id': id, 'ok': false, 'error': 'engine ${e.status}'});
    } catch (e) {
      reply.send({'id': id, 'ok': false, 'error': e.runtimeType.toString()});
    }
  });
}
