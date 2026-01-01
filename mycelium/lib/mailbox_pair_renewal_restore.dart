/// What of a renewed pair secret comes back after a loss and goes to the own
/// devices (V4.2 §4.3 "Renewal of the pair secret", §13.3.2 table, §13.5,
/// §13.5.5 "Re-contact", §14.7 Type 0/6, §15.5 "Re-contact"; D-161 Rule B,
/// owner S447 E-13/E-14; package G-E of `S447-VORLAGE-N2-GESAMT.md`).
///
/// ── THE FOUR WAYS BACK ───────────────────────────────────────────────────
///
///  * **Re-contact, issuer side** — [pairRandomRecognized], [pairPartsHeld]:
///    a request whose key bundle the issuer recognizes (the same signing keys,
///    or a chain through the held ones, §4.5.4) gets the same `s_AB` and the
///    renewal parts held; one that differs — keys the issuer has seen
///    superseded included — gets neither: never the pair secret held (§15.5).
///    Adopted all the same by the user (§15.8), the pair starts with a new
///    `s_AB` and no parts ([pairStartsAnew]).
///  * **Re-contact, requester side** — [pairPartsReturned]: the parts of the
///    acceptance (3); the recovering device forms the same `K_AB` with them.
///  * **The recovery bundle** — [pairRenewalExport] / [pairRenewalRestore]:
///    per pair the number of the own part in effect, the peer's part with its
///    number and, during a switch, the previous own part (§13.3.2: the PART,
///    not the pair secret it formed — see the report S448-BAU-N2-GDE §G-C 4).
///    The own part in effect follows from the root the bundle carries; where
///    it does not (a part a re-contact handed back) the bundle carries it.
///  * **Another own device** — [pairRenewalTakeOver]: what Type 0/6 carry
///    (`pairRenewalWrite` bytes); a higher number wins, nothing goes back.
library;

import 'dart:typed_data';

import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/first_contact_pair.dart' show ReturnedParts;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_group_pair.dart';
import 'package:mycelium/mailbox_inbound.dart' show MailboxInbound;
import 'package:mycelium/mailbox_outbound.dart' show MailboxOutbound;
import 'package:mycelium/mailbox_pair_renewal.dart';
import 'package:mycelium/neighbour_list.dart' show PairPart;
import 'package:mycelium/pair.dart';
import 'package:mycelium/pair_renewal.dart';

/// A pair's renewal as the recovery bundle carries it (§13.3.2).
typedef RenewalHeld = ({
  /// The number of the own part in effect; 0: none.
  int ownNumber,

  /// The own part in effect where it does not follow from the root; else null.
  Uint8List? ownPart,

  /// The peer's part with its number, where the peer has renewed.
  PairPart? peer,

  /// The own part in effect is not shown yet: a switch is running.
  bool switching,

  /// During a switch: the own part the peer still holds (none: `null`).
  PairPart? previousOwn,
});

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

extension MailboxPairRenewalRestore on Mailbox {
  Address? _pairAddress(String id) =>
      contactOrNull(id)?.address ?? groupPairOrNull(id)?.address;

  /// The pair secrets [id] tags under now (one per seed of a group pair).
  List<Uint8List> _keysNow(String id) {
    if (contactOrNull(id) == null) return groupPairInboundKeys(id);
    final a = _pairAddress(id);
    final k = a == null ? null : pairCurrent(a);
    return k == null ? const [] : [k];
  }

  void _keep(String id, PairRenewal? r) {
    final k = contactOrNull(id);
    if (k != null) {
      k.renewal = r;
      memorySave();
    } else {
      groupPairOrNull(id)?.renewal = r;
      groupPairsSave();
    }
    node.codeRoute.codesChanged(); // EDGE (§8.1): the codes follow K_AB
  }

  /// [who] is a held contact and its key bundle continues the held one: the
  /// same signing keys, or a chain that passes through them (§4.5.4).
  bool _recognized(Address who) {
    final k = contactOrNull(identifierFrom(who));
    return k != null &&
        (k.address.sameKeys(who) ||
            who.chain.passesThrough(k.address.signingKeys));
  }

  /// `PairHook.knownRandom`: the held `s_AB` for a recognized re-contact;
  /// `null` for a stranger and for a key bundle that differs (§15.5, §13.5.5).
  Uint8List? pairRandomRecognized(Address who) {
    final k = contactOrNull(identifierFrom(who));
    if (k == null) return null;
    if (_recognized(who)) return k.pairRandom;
    report?.call('re-contact of ${identifierFrom(who).substring(0, 8)} with a '
        'key bundle that differs from the held one — the pair secret held '
        'does not go back (§15.5, §13.5.5)');
    return null;
  }

  /// `PairHook.heldParts`: the parts that go back with `s_AB` to a recognized
  /// re-contact — the own part in effect and the requester's part held.
  ReturnedParts? pairPartsHeld(Address who) {
    if (!_recognized(who)) return null;
    final r = pairRenewalOf(identifierFrom(who));
    if (r == null) return null;
    final own = r.ownEffective, peer = r.peerPart;
    if (own == null && peer == null) return null;
    return (
      issuer: own == null ? null : (number: r.ownNumber, value: own),
      requester: peer == null ? null : (number: r.peerNumber, value: peer),
    );
  }

  /// `PairHook.onPair`, before `s_AB` is kept: a held contact accepted with
  /// another `s_AB` (a differing key bundle the user adopted, §15.8) starts
  /// without renewal parts — the previous ones are never returned (§13.5.5).
  void pairStartsAnew(Address who, Uint8List s) {
    final id = identifierFrom(who);
    final k = contactOrNull(id);
    final held = k?.pairRandom;
    if (k == null || k.renewal == null || (held != null && _same(held, s))) return;
    _keep(id, null);
    report?.call('${id.substring(0, 8)}: new s_AB — the pair starts without '
        'renewal parts (§13.5.5)');
  }

  /// The acceptance (3) of a re-contact carried [parts]: the issuer's part
  /// (its number at most the links of its chain) and this side's own part as
  /// the issuer holds it — shown, since the issuer holds it. `K_AB` is then
  /// the one the issuer forms (§4.3 "hands … the renewal parts back").
  void pairPartsReturned(Address from, ReturnedParts? parts) {
    if (parts == null) return;
    final id = identifierFrom(from);
    if (contactOrNull(id) == null) return;
    final issuer = parts.issuer, mine = parts.requester;
    if (issuer != null && issuer.number > from.chain.length) {
      report?.call('re-contact of ${id.substring(0, 8)}: part number '
          '${issuer.number} beyond its chain of ${from.chain.length} — '
          'discarded (§4.3)');
      return;
    }
    _keep(
        id,
        PairRenewal(
          ownNumber: mine?.number ?? 0,
          ownPart: mine?.value,
          ownInEffect: mine != null,
          ownShown: true,
          peerNumber: issuer?.number ?? 0,
          peerPart: issuer?.value,
        ));
    report?.call('re-contact of ${id.substring(0, 8)}: renewal parts handed '
        'back (own ${mine?.number ?? 0}, peer ${issuer?.number ?? 0}) — the '
        'same K_AB as the contact (§4.3, §13.5.5)');
  }

  /// The recovering side accepted a request (2) on its distress record that
  /// carried [parts] behind `s_AB` (§13.4.3, §4.3; D-161): its own part as the
  /// contact holds it (`issuer`, shown) and the contact's part (`requester`) —
  /// `K_AB` is then the one the contact forms, and §13.5.1 runs under it.
  void pairPartsGiven(Address from, ReturnedParts parts) {
    final id = identifierFrom(from);
    if (contactOrNull(id) == null) return;
    final mine = parts.issuer, theirs = parts.requester;
    _keep(
        id,
        PairRenewal(
          ownNumber: mine?.number ?? 0,
          ownPart: mine?.value,
          ownInEffect: mine != null,
          ownShown: true,
          peerNumber: theirs?.number ?? 0,
          peerPart: theirs?.value,
        ));
    report?.call('distress answer of ${id.substring(0, 8)}: renewal parts '
        'taken with s_AB (own ${mine?.number ?? 0}, peer ${theirs?.number ?? 0}) '
        '— the same K_AB as the contact (§4.3, §13.4.3)');
  }

  /// What a contact puts behind `s_AB` in its request (2) answering the
  /// distress call of [to] (§13.4.3; D-161): the parts held, named from the
  /// request — the recovering issuer's part as held, and the own part in
  /// effect; `null` without any. Only for keys this side recognizes.
  ReturnedParts? pairPartsForDistress(Address to) {
    final p = pairPartsHeld(to);
    return p == null ? null : (issuer: p.requester, requester: p.issuer);
  }

  /// The renewal of [id] for the recovery bundle (§13.3.2), or `null` where
  /// it holds none. [root]/[rootNumber]: the own root in force — an own part
  /// that follows from it is not written out.
  RenewalHeld? pairRenewalExport(String id,
      {Uint8List? root, int rootNumber = 0}) {
    final r = pairRenewalOf(id);
    final a = _pairAddress(id);
    if (r == null || a == null || a.foundingEd25519Pk == null) return null;
    final own = r.ownEffective;
    if (own == null && r.peerPart == null) return null;
    final fromRoot = own != null &&
        root != null &&
        r.ownNumber == rootNumber &&
        _same(renewalPart(root, foundingPk(identity.postBox.address),
            foundingPk(a)), own);
    final previous = r.previousOwnPart;
    return (
      ownNumber: own == null ? 0 : r.ownNumber,
      ownPart: own != null && !fromRoot ? own : null,
      peer: r.peerPart == null
          ? null
          : (number: r.peerNumber, value: r.peerPart!),
      switching: r.ownPending,
      previousOwn: r.ownPending && previous != null
          ? (number: r.previousOwnNumber, value: previous)
          : null,
    );
  }

  /// Hangs the bundle's renewal of [id] on the restored pair — call it once
  /// `s_AB` is kept. The own part in effect from [held] or from [root]; a
  /// part of [root] not in effect waits for the peer's bit (§4.3 "Within
  /// 4.2"); during a switch the previous pair secret is formed again from
  /// the previous own part — for codes and nothing else. A pair with an own
  /// part in effect or a peer's part has shown the bit for signed key changes
  /// (§4.3): it is set again ([MailboxInbound.keyChangesSignedShown]), never
  /// cleared. Returns `false` where the own part in effect cannot be formed
  /// (named).
  bool pairRenewalRestore(String id, RenewalHeld held,
      {Uint8List? root, int rootNumber = 0}) {
    final a = _pairAddress(id);
    if (a == null || a.foundingEd25519Pk == null) return false;
    final fromRoot = root == null || rootNumber < 1
        ? null
        : renewalPart(root, foundingPk(identity.postBox.address), foundingPk(a));
    final inEffect = held.ownNumber > 0;
    final own = held.ownPart ??
        (inEffect && held.ownNumber == rootNumber ? fromRoot : null);
    if (inEffect && own == null) {
      report?.call('${id.substring(0, 8)}: own renewal part ${held.ownNumber} '
          'neither in the bundle nor from its root — renewal not restored');
      return false;
    }
    final peer = held.peer;
    final previous = <Uint8List>[];
    if (held.switching) {
      final p = held.previousOwn;
      _keep(
          id,
          PairRenewal(
            ownNumber: p?.number ?? 0,
            ownPart: p?.value,
            ownInEffect: p != null,
            ownShown: true,
            peerNumber: peer?.number ?? 0,
            peerPart: peer?.value,
          ));
      previous.addAll(_keysNow(id));
    }
    _keep(
        id,
        PairRenewal(
          ownNumber: inEffect ? held.ownNumber : (fromRoot == null ? 0 : rootNumber),
          ownPart: inEffect ? own : fromRoot,
          ownInEffect: inEffect,
          ownShown: !held.switching,
          peerNumber: peer?.number ?? 0,
          peerPart: peer?.value,
          previous: previous,
          previousOwnNumber: held.previousOwn?.number ?? 0,
          previousOwnPart: held.previousOwn?.value,
        ));
    // THE BIT COMES BACK WITH THE PARTS (§4.3, §16.2.5; P8R-1 S449): a part
    // goes only to a peer that has shown the bit for signed key changes, and
    // only such a peer sends one — an own part in effect or a peer's part held
    // proves the bit. Without it the renewal that ends the recovery (§13.6)
    // would drop the own part in effect from `K_AB`, the pair secret the peer
    // still forms ("toward every other peer the pair secret stays as it is"),
    // and no envelope of the peer would open again.
    if (inEffect || peer != null) {
      MailboxInbound(this).keyChangesSignedShown(id);
    }
    return true;
  }

  /// Type 0/6 from another own device carried [got] for [id] (§4.3 "The
  /// device that takes a part reports it to the other own devices"): a
  /// higher peer part is taken and the open messages to [id] go again,
  /// sealed anew; a higher own part (another device renewed) replaces the
  /// own; the same own part may only become in effect or shown.
  void pairRenewalTakeOver(String id, PairRenewal got) {
    final a = _pairAddress(id);
    if (a == null) return;
    final held = pairRenewalOf(id);
    if (held == null) {
      // The first part of a pair changes `K_AB` like every later one.
      final peerCame = got.peerPart != null;
      if (peerCame) placingsGo(only: a); // §9.3: before the part is stored
      _keep(id, got);
      if (peerCame) giveUpAgain(only: a, reseal: true); // §4.3, §9.3
      return;
    }
    var changed = false;
    final peerTaken = got.peerPart != null && got.peerNumber > held.peerNumber;
    if (peerTaken) {
      // §9.3: before the part is stored — and before [held], which is the
      // stored record itself, changes: any save in between would write it.
      placingsGo(only: a);
      held
        ..previousAdd(_keysNow(id))
        ..peerNumber = got.peerNumber
        ..peerPart = got.peerPart;
      changed = true;
    }
    if (got.ownPart != null && got.ownNumber > held.ownNumber) {
      held
        ..previousAdd(got.previous)
        ..ownNumber = got.ownNumber
        ..ownPart = got.ownPart
        ..ownInEffect = got.ownInEffect
        ..ownShown = got.ownShown
        ..previousOwnNumber = got.previousOwnNumber
        ..previousOwnPart = got.previousOwnPart;
      changed = true;
    } else if (got.ownNumber == held.ownNumber && held.ownPart != null) {
      if (got.ownInEffect && !held.ownInEffect) {
        held
          ..previousAdd(got.previous)
          ..ownInEffect = true;
        changed = true;
      }
      if (got.ownShown && !held.ownShown) {
        held.ownShown = true;
        changed = true;
      }
    }
    if (!changed) return;
    _keep(id, held);
    report?.call('${id.substring(0, 8)}: renewal taken from an own device '
        '(own ${held.ownNumber}, peer ${held.peerNumber}) — §14.7 Type 0/6');
    if (peerTaken) giveUpAgain(only: a, reseal: true); // §4.3, §9.3
  }
}
