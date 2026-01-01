/// The signed bundle request of a recovering device that no key bundle
/// answers (V4.2 §13.2.1, §8.1 "Losing the way"; D-203, owner S470
/// E-11/E-12/E-13/E-15).
///
/// §13.2.1: "where no key bundle answers it within the window of §8.1
/// "Losing the way", the recovering device sends that contact the one `0x23`
/// (§8.1), and once the contact's answer names fixed neighbours other than
/// those the request went to, the request goes once more to these — once per
/// contact and run". §8.1: "A signed bundle request of a recovering device
/// (§13.2.1) that no key bundle answers within the window starts it as well,
/// also without a `0x21` before it: the fixed neighbours the bundle names may
/// all be off, and a device that is off answers nothing."
///
/// Why (`berichte/S470-RCA-SMOKE-C.md` RB-1): the bundle named for a contact
/// the lost device itself and a seat that went off; the one request of the
/// run went to two dead addresses, the contact kept sealing against the lost
/// one-time prekeys, and the recovering device could open nothing of it.
///
/// The window starts when the request leaves (`node_bundle_plea_signed.dart`
/// `onOut`), so a `0x21` for its code adds nothing: the window already runs.
/// The `0x23` is built here, not by [CodeRoute.whereAreYou]: a waiting pair
/// has no address yet (E4), only the bundle's `s_AB` and founding key; the
/// bound (one per contact per hour) is the same ([CodeRoute.whereAreYouUnder]).
/// Its content is the plain list (no key bit, no stamp): nothing of the
/// contact is known before its anchor. The contact answers with an
/// acknowledgement on stage 3 (§4.6, `where_are_you_answer.dart`); its list
/// arrives through [MailboxRecoveryPairs.recoveryNeighboursHeard] and comes
/// here ([recoveryPleaAgain]). No clock beyond the one window per request.
library;

import 'dart:typed_data';

import 'package:mycelium/card_address.dart';
import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_pair.dart' show MailboxPair, suchContentSeal;
import 'package:mycelium/mailbox_recovery_pairs.dart'
    show MailboxRecoveryPairs, RecoveryPair;
import 'package:mycelium/node_bundle_plea_signed.dart' show NodeBundlePleaSigned;
import 'package:mycelium/pair.dart' show foundingPk, pairCode, utcDay;

/// One request of this run to a waiting pair: where it went, who gets the
/// bundle, and how far it is.
class _Plea {
  final List<CardAddress> to;
  final void Function(Address contact) onBundle;
  bool answered = false, windowOver = false, again = false;
  _Plea(this.to, this.onBundle);
}

final Expando<Map<String, _Plea>> _pleas =
    Expando('signed bundle requests of waiting pairs (D-203)');

extension MailboxRecoveryPleaSearch on Mailbox {
  /// Sends the signed bundle request to the waiting pair [identifier] (hex)
  /// at [to] and keeps it for D-203; the window starts once it has left.
  bool recoveryPleaSend(String identifier, RecoveryPair p,
      List<CardAddress> to, void Function(Address contact) onBundle) {
    final plea = (_pleas[this] ??= {})[identifier] = _Plea(to, onBundle);
    return node.signedPleaSend(
        identity, identifier, _code(identifier, p), to, (a) => _bundle(plea, a),
        onOut: () => node.codeRoute
            .afterRouteLossWindow(() => _windowOver(identifier, plea)));
  }

  /// A waiting pair's fixed neighbours arrived (its acknowledgement, its
  /// `0x23`): naming others than the request went to, after its window, the
  /// request goes once more to these — once per contact and run.
  void recoveryPleaAgain(String identifier, List<CardAddress> list) {
    final plea = _pleas[this]?[identifier];
    final p = recoveryPairOf(identifier);
    if (plea == null || p == null) return;
    if (plea.answered || !plea.windowOver || plea.again) return;
    final known = {for (final n in plea.to) '$n'};
    final fresh = [for (final n in list) if (!known.contains('$n')) n];
    if (fresh.isEmpty) return;
    plea.again = true;
    final sent = node.signedPleaSend(identity, identifier, _code(identifier, p),
        fresh, (a) => _bundle(plea, a));
    report?.call('Signed bundle request to ${identifier.substring(0, 8)}: '
        'its answer names ${fresh.length} other fixed neighbour(s) '
        '(${fresh.join(", ")}) — the request goes once more, to these '
        '(§13.2.1, D-203)${sent ? "" : " — not sent"}');
  }

  /// The pair's code towards the contact today (§8.1, §4.3).
  Uint8List _code(String identifier, RecoveryPair p) => pairCode(
      recoveryKey(p, identifier),
      fromPk: foundingPk(identity.postBox.address),
      toPk: p.foundingPk,
      day: utcDay(node.codeRoute.now()));

  /// Only the first bundle anchors: the second request may be answered too.
  void _bundle(_Plea plea, Address a) {
    if (plea.answered) return;
    plea.answered = true;
    plea.onBundle(a);
  }

  void _windowOver(String identifier, _Plea plea) {
    final p = recoveryPairOf(identifier);
    if (plea.answered || p == null) return;
    plea.windowOver = true;
    final who = identifier.substring(0, 8);
    final kAB = recoveryKey(p, identifier);
    final sent = node.codeRoute.whereAreYouUnder(identifier,
        () => _code(identifier, p), () {
      final n = ownNeighbours;
      return n.isEmpty ? null : suchContentSeal(kAB, n);
    });
    report?.call('Signed bundle request to $who: no key bundle within '
        '${node.codeRoute.routeLossWindow.inMilliseconds} ms — '
        '${sent ? "the one 0x23 went out" : "no 0x23 (line before)"} '
        '(§13.2.1, §8.1 "Losing the way", D-203)');
  }
}
