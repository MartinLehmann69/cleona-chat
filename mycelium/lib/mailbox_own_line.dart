import 'dart:typed_data';

import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_own_signal.dart'
    show MailboxOwnSignal, ownNodeOf, ownWhereOf;
import 'package:mycelium/node_first_contact_box.dart' show NodeFirstContactBox;
import 'package:mycelium/node_post_box.dart';
import 'package:mycelium/own_line.dart';
import 'package:mycelium/pair.dart' show utcDay;
import 'package:mycelium/post_box_deposit.dart' show Neighbour;

/// The own-device line of the mailbox (V4.2 §14.7, §22.5.2, D-168): what the
/// application sends to its own UserID goes out here — per other own device
/// at once on steps 1 and 3 (`ownSteps`, under `ring(A→B, d)`) and as one
/// post-box deposit under that device's value (`own_line.dart`), the same
/// packet on every way.
///
/// No history, no re-dispatch, no receipt: a twin-sync delivery is placed or
/// not (§9.2), and its duplicate detection is the receiver's received memory
/// and the application's `sync_id`. Step 2 carries no message (D-4); a
/// delivery steps 1 and 3 do not carry appears at the other device's next
/// collection edge (§8.2).
///
/// Holders (§8.2 "chosen so that the recipient will ask them"): first the
/// fixed neighbours the other device named in its own-line deposits (§14.7,
/// `ownWhereOf`), then the own holders ranked (OP-19), none on the node of
/// one of its segment addresses (OP-19 part B, as `depositFor` does for a
/// contact). Before that device's first deposit nothing is named, and the
/// own ranking alone remains (S456 00Z09-2).
extension MailboxOwnLine on Mailbox {
  /// Tells the delivery layer this device ([thisDevice]) and the other own
  /// devices ([others]) — at start and at every change of the device set.
  /// With no other device the line is inactive: nothing is asked, nothing
  /// sent. Setting it is no collection edge of its own (§8.2 names them):
  /// the device values are asked at the next one. It IS an edge of §8.1:
  /// the own-device codes of a call signal's mirror (`own_ring.dart`) come
  /// and go with the other devices, and the registration follows at once.
  void ownLineSet(Uint8List thisDevice, Iterable<Uint8List> others) {
    final line = OwnLine(thisDevice, others);
    final before = ownLineOf(identity);
    ownLinePut(identity, line);
    // Only a CHANGED set is an edge: the application tells the set at every
    // change of its device records (a name, a time seen), and each
    // `codesChanged` sends the registration anew (working rule 5).
    if (before == null || !_sameSet(before, line)) {
      node.codeRoute.codesChanged();
    }
    report?.call('own line: ${line.others.length} other own device(s)'
        '${line.active ? '' : ' — inactive'}');
  }

  /// Sends [content] to each own device of [toDevices] (default: every other
  /// own device, §14.7) on steps 1 and 3 and deposits it under its value of
  /// today. Returns how many deposits were placed (§8.2: two
  /// acknowledgements) — steps 1 and 3 report nothing back. `0` without an active
  /// line. [withWhom] names the holders instead of the own ranking — for a
  /// probe that must not depend on the network of the test machine.
  Future<int> ownSend(Uint8List content,
      {List<Uint8List>? toDevices, List<Neighbour>? withWhom}) async {
    final line = ownLineOf(identity);
    if (line == null || !line.active) {
      report?.call('own line: inactive — nothing sent');
      return 0;
    }
    final day = utcDay(node.postBoxDeposit.now());
    final to = toDevices ?? line.others;
    var placed = 0;
    for (final device in to) {
      if (!line.others.any((o) => _same(o, device))) {
        report?.call('own line: ${_short(device)} is not another own '
            'device — skipped');
        continue;
      }
      // Sealed per device: one envelope under several values would tell a
      // holder that those values belong together.
      final packet = ownLinePacket(identity.postBox, content);
      // §14.7 "Stage" (D-168): at once on steps 1 and 3, and the SAME packet
      // into the post box below — one delivery identifier, so the receiver
      // takes the second copy for what it is (its received memory, then the
      // application's `sync_id`).
      final stepped = ownSteps(line, device, packet);
      if (!stepped) {
        report?.call('own line: no segment address and no fixed neighbour '
            'known for ${_short(device)} — the post box alone carries it');
      }
      final value = deviceValue(identity.postBox, device, day);
      final where = ownWhereOf(identity)[_hex(device)];
      // §14.7, D-169: never at the device's own node, under whatever address
      // it answered here — its node identifier of the current run.
      final itsNode = ownNodeOf(identity)[_hex(device)];
      final (done, _) = withWhom != null
          ? await node.deposit(packet, value,
              way: const BoxWay.own('own line'), withWhom: withWhom)
          : await node.depositNamed(packet, value, where?.neighbours ?? const [],
              way: const BoxWay.own('own line'), // §8.2 "Directly", §14.7
              at: where?.segment ?? const [],
              notNamed: [if (itsNode != null) itsNode]);
      if (done) placed++;
    }
    report?.call('own line: $placed of ${to.length} deposit(s) placed');
    return placed;
  }
}

bool _sameSet(OwnLine a, OwnLine b) =>
    _same(a.device, b.device) &&
    a.others.length == b.others.length &&
    a.others.every((o) => b.others.any((p) => _same(o, p)));

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

String _hex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

String _short(Uint8List b) => _hex(b).substring(0, 8);
