/// A packet that promises storage leaves only once the application's stores
/// are on disk (S468 ST-1, owner E-5/E-6).
///
/// The application's stores no longer wait for the disk on the main loop
/// (`lib/core/storage/store_syncer.dart`): a commit lands in the write-ahead
/// log, and an isolate per database makes it durable. Measured on the lab
/// (S468-RCA-F23.md, ST-1): with the commit waiting for the disk on the main
/// loop, a node stood 30.6 s without answering a single packet, and its
/// peers took it off their lists. Now a node keeps answering while the disk
/// stalls; only a packet that tells a peer "I hold it now" waits — the peer
/// deletes or counts on what it names (§8.2, §9.2, §15.5, §16.0, §11.9), so
/// it must not leave before what it names would survive a power loss.
///
/// Without the application (probes, smokes, `FileDeviceRecords`)
/// [storesDurable] stays null and everything leaves at once, as before.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/split.dart';

/// Set by the application: completes once everything its stores have
/// written so far is on disk; completes with an error if that failed.
Future<void> Function()? storesDurable;

/// Runs [send] with [value] once [storesDurable] has completed — at once
/// when there is no hook. If making the stores durable failed, nothing is
/// sent: a promise over data that may be lost is not given (the peer asks
/// again or sends again, §9.3). Returns null, so that a caller returning a
/// `Shipment?` can return it directly.
Null afterStoresDurable<T>(T value, void Function(T value) send,
    void Function(String)? report) {
  final durable = storesDurable;
  if (durable == null) {
    send(value);
    return null;
  }
  unawaited(durable().then((_) => send(value), onError: (Object e) {
    report?.call('stores not durable, promise not sent: $e');
  }));
  return null;
}

/// The kinds a node sends directly as a promise that it now holds what the
/// packet names. The receipt (`0x11`) and the first-contact receipt (`0x05`)
/// wait where they are made (`node.dart` `_viaLadder`, `first_contact.dart`):
/// their ways wrap them into other kinds before they reach the splitter.
const Set<int> kPromisesStorage = {
  kinds.kDeposited, // 0x31: the holder took a deposit; the collector's delete receipt
  kinds.kBulkHeld, // 0x53
  kinds.kChannelHeld, // 0x61
  kinds.kDurableDeposited, // 0x91 (§16.0)
  kinds.kDurableAttested, // 0x99 (§16.0)
  kinds.kRecordHeld, // 0xA1 (§11.9)
};

/// The node's splitter: a packet of a kind in [kPromisesStorage] waits for
/// [storesDurable] before it is split and sent; every other packet, and
/// every foreign one (others' promise, forwarded), goes at once.
class StorageGatedSplitter extends Splitter {
  final void Function(String)? _report;

  StorageGatedSplitter(super.wire, {required super.onShipment, super.report})
      : _report = report;

  @override
  Future<SendEnd> send(Uint8List data, InternetAddress target, int targetPort,
      {bool foreign = false, bool Function()? ended}) {
    final durable = storesDurable;
    if (durable == null ||
        foreign ||
        data.isEmpty ||
        !kPromisesStorage.contains(data[0])) {
      return super.send(data, target, targetPort, foreign: foreign, ended: ended);
    }
    return durable().then(
        (_) => super.send(data, target, targetPort, foreign: foreign, ended: ended),
        onError: (Object e) {
      _report?.call('stores not durable, promise 0x'
          '${data[0].toRadixString(16)} not sent: $e');
      return SendEnd.unreachable;
    });
  }
}
