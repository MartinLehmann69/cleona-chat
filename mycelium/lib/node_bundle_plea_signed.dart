/// The signed bundle request on the node — both ends (v4_2 §15.1, owner
/// S436 E-9). The packet itself: `first_contact_plea_signed.dart`.
///
/// ── THE RECEIVER ─────────────────────────────────────────────────────────
///
/// Answers when "its identifier belongs to a stored contact, and the
/// signature verifies against that contact's stored Ed25519 key", within
/// ± 300 s; nothing else (§15.1 "When a node answers"). The same for a
/// stored member of a shared group or private channel who is no contact —
/// its group pair, checked against its stored Ed25519 key (§15.1, §13.2.1
/// N-FD-1, S450 E-1): the book holds contacts only ("A GROUP PAIR IS NOT A
/// CONTACT", `mailbox_group_pair.dart`), so its mailbox hands the group
/// pairs in ([IdentityGroupPairHeld]); no contact arises. No standing
/// invitation is needed and none is asked ([NodeInvitation.firstContact]
/// keeps the anonymous form). The answer is the bundle (1) of the identity
/// that holds the sender, sent by the request's way back (§15.1 "The way
/// back for the bundle", owner S450 E-5 RB-1 a): directly to the address the
/// request came from when it came directly, else under its reply code
/// through the neighbour it named (§8.1) — never under the pair's code:
/// after a recovery the forwarders may still give that code to the lost
/// device (`berichte/S450-RCA-RB-MYCELIUM.md` RB-1). Once, steps 1 or 3
/// only: a bundle is no message and waits for no acknowledgement.
///
/// ── THE SENDER ───────────────────────────────────────────────────────────
///
/// [signedPleaSend] sends one request under the pair's code to the waiting
/// contact's fixed neighbours (step 3; the device knows no address of it,
/// §13.3.2), and at once also to the last resort (§8.1 "Signals of a running
/// call", RB-2 a). Like a join (`node_join.dart`), it first registers a
/// one-time reply code with the own fixed neighbour and leaves when the
/// `0x25` for it is back or its piece stayed unanswered (§15.1 "registers a
/// one-time reply code there before the bundle request leaves the device");
/// the requests of one moment share one registration round. Without an own
/// fixed neighbour it holds the request and sends it once when the first is
/// confirmed (§15.1, owner S450 E-6, GR-1 a): the request always arrives
/// through a neighbour, and zeros as its way back are never answered
/// (`berichte/S450-RCA-GROUPS-RUECKWEG.md`). The 16 random
/// bytes bind the answer to it (§15.1 "The random value"); the bundle that
/// comes back is checked like packet (1) of a join — signature over the
/// random value, then the identifier — and handed to the caller. No timer,
/// no repeat (§5.4, D-44): a lost request leaves the contact to anchor with
/// its first envelope, as before (§13.2.1, D-35).
library;

import 'dart:async' show scheduleMicrotask;
import 'dart:typed_data';

import 'package:mycelium/bundle.dart' show bundleCheck;
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/envelope.dart' show Address, EnvelopeBroken;
import 'package:mycelium/first_contact.dart' show FirstContactError, PacketKind;
import 'package:mycelium/first_contact_plea.dart' show bundleAnswerBuild;
import 'package:mycelium/first_contact_plea_signed.dart';
import 'package:mycelium/identity.dart';
import 'package:mycelium/neighbour.dart' show Neighbour;
import 'package:mycelium/neighbourhood.dart' show Neighbourhood;
import 'package:mycelium/neighbourhood_card.dart' show cardSeatForStrangers;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_helpers.dart';

/// A signed request out: whose, to whom (identifier hex), who gets the
/// bundle, sent when (Unix seconds), its one-time reply code.
typedef _Asked = ({
  Identity who,
  String identifier,
  void Function(Address contact) onBundle,
  int at,
  Uint8List reply,
});

/// The requests of this node waiting for their bundle, by random value (hex).
final Expando<Map<String, _Asked>> _asked =
    Expando('signed bundle requests out');

/// Requests whose reply code joins the next registration round, per node.
final Expando<List<void Function()>> _registering =
    Expando('signed bundle requests waiting for their reply code');

/// A request older than this is dropped at the next sending — the bundle
/// comes at once or not at all; nothing runs to clear it (§5.4).
const int _keptSeconds = 3600;

int _nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// Requests held until the first own fixed neighbour, per node (§15.1,
/// owner S450 E-6, GR-1 a).
final Expando<List<void Function()>> _noSeatYet =
    Expando('signed bundle requests waiting for a fixed neighbour');

/// The own fixed neighbour that takes the reply code: the one a first
/// contact names (`node_join.dart`), no contact's device — the request shows
/// the sender's identifier in the clear beside it (6.5); only where every
/// fixed neighbour is one, the first of them. `null`: none yet.
Neighbour? _replySeat(Neighbourhood n) =>
    cardSeatForStrangers(n) ??
    n.fixedNeighbours.where((f) => !n.isContactDevice(f)).firstOrNull ??
    n.fixedNeighbours.firstOrNull;

/// The stored group pair of an identity for an identifier, per identity —
/// see [IdentityGroupPairHeld].
final Expando<Address? Function(Uint8List identifier)> _groupPairHeld =
    Expando('group pairs held for the signed bundle request');

extension IdentityGroupPairHeld on Identity {
  /// The address of this identity's stored group pair for an identifier, or
  /// `null` — set by its mailbox when it opens its group-pair store
  /// (`mailbox_group_pair.dart`). Asked by the receiver of a signed bundle
  /// request after the book (§15.1 "When a node answers").
  set groupPairHeld(Address? Function(Uint8List identifier)? f) =>
      _groupPairHeld[this] = f;
}

extension NodeBundlePleaSigned on Node {
  /// Sends the signed bundle request of [asValue] under [code] — the pair's
  /// code towards the contact [identifier] (hex) — to [neighbours], the
  /// contact's fixed neighbours. [onBundle] gets the contact's address from
  /// its signed bundle. `true`: sent, or held until the first own fixed
  /// neighbour (§15.1). `false`: no neighbour of the contact, nothing sent.
  /// [onOut]: once the request has left (the window of D-203 starts there,
  /// `mailbox_recovery_plea_search.dart`).
  bool signedPleaSend(Identity asValue, String identifier, Uint8List code,
      List<CardAddress> neighbours, void Function(Address contact) onBundle,
      {void Function()? onOut}) {
    final who = shortFrom(identifier);
    if (neighbours.isEmpty) {
      report('Signed bundle request to $who: no fixed neighbour of it known '
          '— not sent');
      return false;
    }
    // §15.1 "The way back for the bundle": a one-time reply code at the own
    // fixed neighbour. Without one the request is held (owner S450 E-6,
    // GR-1 a): it always arrives through a neighbour and without a way back
    // could not be answered.
    final seat = _replySeat(neighbourhood);
    if (seat == null) {
      _holdForSeat(() => signedPleaSend(
          asValue, identifier, code, neighbours, onBundle, onOut: onOut));
      report('Signed bundle request to $who held: no own fixed neighbour yet '
          '— it leaves once, with the first one confirmed (§15.1)');
      return true;
    }
    // Built only now, so its timestamp is fresh (± 300 s, §15.1).
    final now = _nowSeconds();
    final open = _asked[this] ??= {};
    open.removeWhere((_, a) => now - a.at > _keptSeconds);
    final random = roll(16);
    final reply = roll(16);
    open[hexFrom(random)] = (
      who: asValue,
      identifier: identifier,
      onBundle: onBundle,
      at: now,
      reply: reply
    );
    void out(CardAddress via) {
      codeRoute.underCodeSendTo(
          code,
          neighbours,
          bundlePleaSignedBuild(asValue.postBox, random, now,
              replyCode: reply, neighbour: via),
          resortToo: true); // §8.1, RB-2 a
      report('Signed bundle request to $who out under its code to '
          '${neighbours.length} fixed neighbour(s), way back under reply '
          'code ${shortFrom(hexFrom(reply))} via $via (§15.1)');
      onOut?.call();
    }

    codeRoute.replyCodes = () => [
          for (final a in _asked[this]?.values ?? const <_Asked>[]) a.reply
        ];
    report('Signed bundle request to $who: reply code '
        '${shortFrom(hexFrom(reply))} registers with the own fixed neighbour '
        'first (§15.1)');
    // The requests of one moment (the takeover asks every waiting contact,
    // §13.5.1) share ONE registration round — the edge of §8.1 — instead of
    // one round each.
    final batch = _registering[this] ??= [];
    if (batch.isEmpty) {
      scheduleMicrotask(() {
        final due = List.of(batch);
        batch.clear();
        codeRoute.codesChanged();
        for (final f in due) {
          f();
        }
      });
    }
    final t0 = DateTime.now();
    batch.add(() => codeRoute.registration.whenRegistered(seat, reply, (at) {
          report('Signed bundle request to $who: reply code '
              '${shortFrom(hexFrom(reply))} ${at == null ? "not confirmed by "
                  "the fixed neighbour" : "registered at $at"} after '
              '${DateTime.now().difference(t0).inMilliseconds} ms — request '
              'leaves');
          out(codeRoute.registration.namedAddress(seat));
        }));
    return true;
  }

  /// Holds [send] until the first own fixed neighbour is confirmed — the
  /// edge of §8.1 that also registers the codes anew (`node_codes.dart`).
  /// Each held request leaves once there; no clock, no repetition (§15.1,
  /// owner S450 E-6). The watcher is laid once per node.
  void _holdForSeat(void Function() send) {
    final held = _noSeatYet[this];
    if (held != null) {
      held.add(send);
      return;
    }
    _noSeatYet[this] = [send];
    neighbourhood.observe(removed: (_) {}, onConfirmed: (_) {
      final due = _noSeatYet[this];
      if (due == null || due.isEmpty || _replySeat(neighbourhood) == null) {
        return;
      }
      final run = List.of(due);
      due.clear();
      report('Signed bundle request(s): first own fixed neighbour confirmed — '
          '${run.length} held request(s) leave (§15.1)');
      for (final f in run) {
        f();
      }
    });
  }

  /// Takes [data] if it is a signed bundle request, or the bundle answering
  /// one of this node's; `false` leaves it to [NodeInvitation.firstContact].
  /// [returnRoute] as there: `null` for a forwarded or collected packet.
  /// Throws [FirstContactError] for a bundle that does not carry.
  bool signedPleaTake(
      Uint8List data, CardAddress origin, CardAddress? returnRoute) {
    // The plain form (152 B) and, after a rotation, the chained one (S449
    // K-3, `first_contact_plea_signed.dart`).
    if (isBundlePleaSigned(data)) {
      _signedPleaAnswer(data, returnRoute);
      return true;
    }
    if (data[0] != PacketKind.bundle.code || data.length < 17) return false;
    final key = hexFrom(Uint8List.sublistView(data, 1, 17));
    final a = _asked[this]?[key];
    if (a == null) return false;
    final who = shortFrom(a.identifier);
    final Address contact;
    try {
      contact = bundleCheck(Uint8List.sublistView(data, 1, 17),
          Uint8List.sublistView(data, 17));
    } on EnvelopeBroken catch (e) {
      throw FirstContactError('bundle for the signed request to $who without '
          'a carrying signature: ${e.reason}');
    }
    if (hexFrom(contact.identifier) != a.identifier) {
      throw FirstContactError('bundle for the signed request to $who is '
          'another identity\'s');
    }
    // Only a bundle that carries ends the request: a forged answer under a
    // random value seen on the wire must not cancel the real one.
    _asked[this]?.remove(key);
    report('Bundle of contact $who back for the signed request — its keys '
        'go to the application (§15.1)');
    a.onBundle(contact);
    return true;
  }

  void _signedPleaAnswer(Uint8List data, CardAddress? returnRoute) {
    final p = bundlePleaSignedRead(data);
    final who = shortFrom(hexFrom(p.identifier));
    Identity? at;
    Address? held;
    for (final i in identities) {
      // A contact, else a stored co-member who is no contact (§15.1, N-FD-1).
      held = i.postBox.book.held(p.identifier) ??
          _groupPairHeld[i]?.call(p.identifier);
      if (held != null) {
        at = i;
        break;
      }
    }
    final why = bundlePleaSignedRefusal(data, held, _nowSeconds());
    if (why != null || at == null || held == null) {
      report('Signed bundle request from $who discarded — $why (§15.1)');
      return;
    }
    final bundle = bundleAnswerBuild(p.randomValue, at.postBox);
    if (returnRoute != null) {
      rawSend(bundle, returnRoute);
      report('Bundle handed out directly to contact $who (signed request)');
      return;
    }
    // §15.1 "The way back for the bundle": under the reply code through the
    // neighbour the request named — never under the pair's code (RB-1 a).
    final code = p.replyCode, via = p.neighbour;
    if (code == null || via == null) {
      report('Signed bundle request from contact $who through a neighbour '
          'without a way back — not answerable (never under the pair\'s '
          'code, §15.1)');
      return;
    }
    codeRoute.underCodeSend(code, via, bundle);
    report('Bundle handed out to contact $who under its reply code '
        '${shortFrom(hexFrom(code))} via $via (signed request)');
  }
}
