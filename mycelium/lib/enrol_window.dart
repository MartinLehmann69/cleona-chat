/// The LAN side of an existing device for the enrolment of a further device
/// (V4.2 §14.6.1 step 2, S449 E-10 Weg a, K-1 b): every device answers an
/// enrolment call under its own `value_E(i, d)` of today — always, without
/// a window and without a question of its own.
///
/// mycelium knows neither the seed nor what a request says: the application
/// supplies the enrol box key per UTC day (`enrol_box(i, d)`, formed from
/// `recovery_key(i)` like the bundle's box key, §13.3.1) and opens what is
/// heard. Here stands only WHICH call is taken.
///
///  * **No post-box question (K-1 b).** The request of a further device
///    lies under the identity's own day value (`enrol_wait.dart`); a living
///    device collects it with its own post and the application takes it
///    before the kind dispatch (`node_post_box.dart`,
///    `Mailbox.enrolRequestPiece`). Nothing here asks a holder — idle:
///    nothing (§5.4, CLAUDE.md rule 5).
///  * **The LAN call.** A `0x80` whose value is today's `value_E` is taken
///    and answered with `0x81`; another value is not answered — a device
///    reveals nothing to a caller without the words.
///  * **[open]/[close]/[until]** stay only for the application until its
///    window is gone (S449 P-B); they change nothing at the node.
library;

import 'dart:typed_data';

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_enrolment.dart';
import 'package:mycelium/pair.dart' show dayValue, utcDay;
import 'package:mycelium/post_box_deposit.dart' show DayPair;

/// The enrol box key pair of UTC day `d` — from the application.
typedef EnrolKeyFor = DayPair Function(int day);

/// The enrolment call of ONE identity, at the node of its mailbox.
class EnrolWindow {
  final Node node;
  final EnrolKeyFor keyFor;
  final DateTime Function() now;
  final void Function(String)? report;

  /// What a call brought — sealed requests, opened by the application;
  /// [from] is the caller's address.
  final void Function(List<Uint8List> sealed, CardAddress? from) onRequests;

  DateTime? _until;

  bool _attached = false;
  late final EnrolReceiver _receiver = _receive;

  EnrolWindow(
    this.node, {
    required this.keyFor,
    required this.onRequests,
    this.report,
    this.now = DateTime.now,
  });

  /// The application's window end, or `null` — no effect at the node.
  DateTime? get until => isOpen ? _until : null;

  bool get isOpen {
    final u = _until;
    return u != null && now().isBefore(u);
  }

  /// Notes the application's window end; [from] is not used any more.
  void open(DateTime until, {DateTime? from}) => _until = until;

  void close() => _until = null;

  /// From now on for every LAN call. Once.
  void attach() {
    if (_attached) return;
    _attached = true;
    node.enrolReceiverAdd(_receiver);
  }

  void detach() {
    _attached = false;
    node.enrolReceiverRemove(_receiver);
  }

  /// Today's `value_E` — the one value a call is answered under.
  Uint8List valueToday() => dayValue(keyFor(utcDay(now())).pk);

  bool _receive(int kind, Uint8List value, Uint8List rest, CardAddress from) {
    if (kind != kinds.kEnrolCall || rest.isEmpty) return false;
    if (!enrolSame(valueToday(), value)) return false;
    node.enrolSend(kinds.kEnrolHeard, value, Uint8List(0), from);
    _say('call heard from ${from.port} (${rest.length} B)');
    onRequests([rest], from);
    return true;
  }

  void _say(String s) => report?.call('enrolment: $s');
}
