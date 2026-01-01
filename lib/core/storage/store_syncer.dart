// The wait for the disk, off the main loop (S468 ST-1; owner E-5 "b",
// E-6 "a"; S468-ST1-ENTWURF.md, design B).
//
// MEASURED: with `synchronous = FULL` every commit of the two databases waited
// for `fsync` on the main loop of the daemon. On a busy disk a juror of the
// lab stood 30.6 s without a single log line, answered no packet and was
// taken off its peers' lists (S468-RCA-F23.md, ST-1); in the full runs of
// 15. and 16.12. every store statement of 2 s or more was a write waiting
// for the disk, none a read.
//
// Now the connection on the main loop runs with `synchronous = NORMAL` and
// without automatic checkpoints (`encrypted_store.dart`): a commit only
// appends to the write-ahead log, in the page cache. Making it durable is
// the job of ONE isolate per database, started on first need:
//
//   * [durable] flushes the write-ahead log to the disk (`fsync`,
//     `FlushFileBuffers` on Windows) — everything committed before the call
//     survives a power loss once it completes. Nothing is flushed when the
//     connection has not changed anything since the last flush.
//   * a checkpoint (`PRAGMA wal_checkpoint(PASSIVE)`, its own short-lived
//     connection) copies the log into the database file and bounds the log;
//     it never makes a writer of the main loop wait.
//
// WHO WAITS: only a packet that promises a peer "I hold it now" (the receipt
// §9.2, a holder's 0x31 …, `mycelium/lib/stores_durable.dart`) waits for
// [allDurable]; the main loop never does. What was not promised to anybody
// (a read mark of the last second) can be lost on a power loss — never
// what a peer was told is held.
//
// No clock: a checkpoint is asked for after a flush or after
// [kCheckpointAfterWrites] counted writes, never on a timer — a short-lived
// program (init-profile, cleona-ipc) must not be kept alive by one.

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:cleona/core/log/clogger.dart';

class StoreSyncer {
  /// Above this a flush or a checkpoint writes a warning (as
  /// `EncryptedStore.kSlowStatementMs`).
  static const int kSlowMs = 500;

  /// After this many counted writes a checkpoint is asked for — SQLite's own
  /// default bound of the log (`wal_autocheckpoint` = 1000 pages).
  static const int kCheckpointAfterWrites = 1000;

  /// And after a flush, once this long has passed since the last one.
  static const Duration kCheckpointAfter = Duration(seconds: 30);

  static final Set<StoreSyncer> _open = {};

  /// Completes once every database open in this process is durable up to
  /// now; fails if one could not be made durable.
  static Future<void> allDurable() =>
      Future.wait([for (final s in List.of(_open)) s.durable()]);

  final String _path;
  final Uint8List _key;
  final CLogger _log;
  final String _store;
  final int Function() _changes;

  StoreSyncer(this._path, Uint8List key, this._log, this._store, this._changes)
      : _key = Uint8List.fromList(key) {
    _open.add(this);
  }

  SendPort? _to;
  Future<SendPort>? _starting;
  RawReceivePort? _exitPort;
  final Map<int, Completer<void>> _pending = {};
  int _nextId = 0;
  bool _closed = false;

  int _durableUpTo = -1;
  Future<void>? _flushing;
  int _writes = 0;
  DateTime _lastCheckpoint = DateTime.now();
  bool _checkpointing = false;

  /// Everything the connection committed before this call is on the disk
  /// once the future completes.
  Future<void> durable() async {
    final want = _changes();
    while (!_closed && _durableUpTo < want) {
      final running = _flushing;
      if (running != null) {
        await running;
        continue;
      }
      final covers = _changes();
      final f = _flushing = _timed('flush', () => _ask('flush'));
      try {
        await f;
        if (covers > _durableUpTo) _durableUpTo = covers;
      } finally {
        _flushing = null;
      }
      if (DateTime.now().difference(_lastCheckpoint) >= kCheckpointAfter) {
        _checkpoint();
      }
    }
  }

  /// One counted write of the main loop; every [kCheckpointAfterWrites]
  /// asks for a checkpoint.
  void wrote() {
    if (++_writes >= kCheckpointAfterWrites) _checkpoint();
  }

  void _checkpoint() {
    if (_checkpointing || _closed) return;
    _checkpointing = true;
    _writes = 0;
    _lastCheckpoint = DateTime.now();
    _checkpointRun = _timed('checkpoint', () => _ask('checkpoint'))
        .catchError((Object e) => _log.warn('$_store checkpoint failed: $e'))
        .whenComplete(() => _checkpointing = false);
  }

  Future<void>? _checkpointRun;

  /// Only for the guards: completes once no flush and no checkpoint of any
  /// store is running — a smoke that closes and deletes right after must
  /// not race the isolate's own connection.
  @visibleForTesting
  static Future<void> allSettled() async {
    for (final s in List.of(_open)) {
      await s._flushing?.catchError((_) {});
      await s._checkpointRun;
    }
  }

  /// Ends the isolate. The connection of the main loop closes after this
  /// and, as the last one on the file, checkpoints and removes the log
  /// itself (SQLite). Requests still open end with an error.
  void close() {
    if (_closed) return;
    _closed = true;
    _open.remove(this);
    _to?.send(null);
    _exitPort?.close();
    _failAll(StateError('$_store closed'));
  }

  Future<void> _timed(String what, Future<void> Function() run) async {
    final watch = Stopwatch()..start();
    try {
      await run();
    } finally {
      final ms = watch.elapsedMilliseconds;
      if (ms > kSlowMs) {
        _log.warn('slow store $what: $_store took $ms ms (isolate, the main '
            'loop did not wait; pid $pid)');
      }
    }
  }

  Future<void> _ask(String op) async {
    if (_closed) throw StateError('$_store closed');
    final to = _to ?? await (_starting ??= _start());
    final id = _nextId++;
    final done = _pending[id] = Completer<void>();
    final reply = RawReceivePort();
    reply.handler = (Object? answer) {
      reply.close();
      final c = _pending.remove(id);
      if (c == null || c.isCompleted) return;
      answer == null ? c.complete() : c.completeError(StateError('$answer'));
    };
    to.send((op, reply.sendPort));
    try {
      return await done.future;
    } finally {
      // An isolate that died closes nothing: [_failAll] ended the request.
      if (!_pending.containsKey(id)) reply.close();
    }
  }

  Future<SendPort> _start() async {
    final first = ReceivePort();
    final exit = _exitPort = RawReceivePort();
    // The isolate ending without [close] (an error) fails what waits — a
    // promise never waits for an isolate that is gone.
    exit.handler = (Object? _) {
      exit.close();
      _to = null;
      _starting = null;
      _failAll(StateError('$_store sync isolate ended'));
    };
    await Isolate.spawn(_syncMain, (_path, _key, first.sendPort),
        debugName: 'store-sync $_store',
        onExit: exit.sendPort,
        onError: exit.sendPort,
        errorsAreFatal: true);
    final to = await first.first as SendPort;
    first.close();
    return _to = to;
  }

  void _failAll(Object e) {
    final all = List.of(_pending.values);
    _pending.clear();
    for (final c in all) {
      if (!c.isCompleted) c.completeError(e);
    }
  }
}

/// The isolate: one request at a time, in order.
void _syncMain((String, Uint8List, SendPort) a) {
  final (path, key, back) = a;
  final inbox = ReceivePort();
  back.send(inbox.sendPort);
  inbox.listen((Object? m) {
    if (m == null) return inbox.close(); // [StoreSyncer.close]
    final (op, SendPort reply) = m as (String, SendPort);
    try {
      switch (op) {
        case 'flush':
          _flushLog(path);
        case 'checkpoint':
          _checkpointOnce(path, key);
      }
      reply.send(null);
    } catch (e) {
      reply.send('$op: $e');
    }
  });
}

/// `fsync` of the write-ahead log. Opened for writing (Windows needs write
/// access for `FlushFileBuffers`), nothing is written; closed at once, so
/// that no handle of this isolate stands in the way of deleting the file.
/// No log file: nothing was written since the last checkpoint removed it.
void _flushLog(String path) {
  final wal = File('$path-wal');
  if (!wal.existsSync()) return;
  final f = wal.openSync(mode: FileMode.append);
  try {
    f.flushSync();
  } finally {
    f.closeSync();
  }
}

/// A checkpoint on a connection of its own, opened for it and closed after
/// it: `PASSIVE` copies what no reader still needs and makes no writer wait;
/// `synchronous = FULL` on this connection syncs the log and the database
/// file in the order SQLite needs.
void _checkpointOnce(String path, Uint8List key) {
  final db = sqlite3.open(path);
  try {
    db.execute("PRAGMA hexkey = '${_hex(key)}';");
    db.execute('PRAGMA synchronous = FULL;');
    db.select('PRAGMA wal_checkpoint(PASSIVE);');
  } finally {
    db.close();
  }
}

String _hex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
