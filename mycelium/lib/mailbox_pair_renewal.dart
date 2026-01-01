/// The renewal of the pair secret at the mailbox (V4.2 §4.3 "Renewal of the
/// pair secret", §4.5.4 "The pair secret is renewed", §14.4 "End of the
/// transition", §16.2.5; D-161 Rule B, owner S447 E-13 "Q2/3 Ja", E-14 Q2.3
/// "verwerfen").
///
/// ── WHAT FOR ─────────────────────────────────────────────────────────────
///
/// Until D-161 `K_AB` survived every rotation: whoever held the previous
/// device state kept tag and codes of every pair, and so could write,
/// acknowledge and amend in a contact's name after a lock-out (RCA S447 N-2,
/// statement 6). At an Emergency Key Rotation and a lock-out each side now
/// draws a **renewal root** and gives each peer a **part** derived from it
/// ([pairRenew]); `K_AB = HKDF(dh_AB ‖ s_AB ‖ r_1 ‖ r_2, …)` (`pair.dart`).
///
/// ── THE RULES, EACH AT ONE PLACE ─────────────────────────────────────────
///
///  * **Formula** — [pairKey]: every `K_AB` of a contact or group pair is
///    formed here, with the parts in effect; without any the bytes are those
///    of every earlier 4.2 version.
///  * **Handing over** — [pairPartTo]: while the own part is in effect and
///    not shown, every message and acknowledgement to the peer carries it
///    behind the list (`neighbour_list.dart`, bit 0x10); the tag then gives
///    way to the signed form (`mailbox_envelope_tag.dart`).
///  * **Taking** — [pairPartCame]: only from the signed form, only with the
///    number of the sender's chain, only a higher number; the same number
///    with another value is discarded and reported. Then every open message
///    to the peer goes again, sealed anew.
///  * **Acceptance** — the tag of an envelope is checked under the current
///    pair secret only (`mailbox_envelope_tag.dart` `tagKeysOf`): what a
///    holder of the previous one tagged — message, acknowledgement,
///    amendment — is refused before anything is taken or acknowledged.
///  * **The switch** — the previous pair secrets make codes and nothing else
///    ([pairPreviousInboundCodes], and [pairCodeKey] for sending while the own
///    part is not shown). It ends with the first tagged envelope from the
///    peer under the new one ([pairTagHeld]), or — for the own part — with
///    the acknowledgement of an envelope that carried it ([pairReceiptArrived]).
///    No timer.
///  * **Within 4.2** — the own part takes effect toward a peer only once it
///    has shown the bit for signed key changes ([pairBitShown]); until then
///    its pair secret stays as it is.
///
/// The trigger (G-D) is `MailboxRotation.identityRotate(renewalRoot:)`; the
/// root itself, Type 16, Type 0/6 and "renew only while every own device has
/// sent a Type 15" live in the app (`cleona_service.dart` `_emergencyApply`).
/// What the recovery bundle and a re-contact hand back (G-E):
/// `mailbox_pair_renewal_restore.dart`.
library;

import 'dart:typed_data';

import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_group_pair.dart';
import 'package:mycelium/mailbox_inbound.dart' show MailboxInbound;
import 'package:mycelium/mailbox_outbound.dart' show MailboxOutbound;
import 'package:mycelium/message.dart' show Outbound;
import 'package:mycelium/message_plaintext.dart' show identifierKey;
import 'package:mycelium/neighbour_list.dart' show PairPart;
import 'package:mycelium/pair.dart';
import 'package:mycelium/pair_renewal.dart';

/// Per peer (identifier, hex): the identifiers of deliveries that carried the
/// own part, with its number — an acknowledgement of one shows the part.
/// Held in memory: after a start the part rides again until shown.
final Expando<Map<String, Map<String, int>>> _carried = Expando('parts carried');

/// Per mailbox: told the identifier (hex) of a contact or group pair whose
/// part this device has just taken — the app reports it to the other own
/// devices (§4.3 "Handing over", §14.7 Type 0, Type 6).
final Expando<void Function(String id)> pairPartTaken = Expando('part taken');

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

extension MailboxPairRenewal on Mailbox {
  /// The renewal state of the contact or group pair [id] (hex), or `null`.
  PairRenewal? pairRenewalOf(String id) =>
      contactOrNull(id)?.renewal ?? groupPairOrNull(id)?.renewal;

  /// Hangs [r] on the contact or group pair [id] and writes its store.
  void _renewalKeep(String id, PairRenewal r) {
    final k = contactOrNull(id);
    if (k != null) {
      k.renewal = r;
      memorySave();
      return;
    }
    final p = groupPairOrNull(id);
    if (p == null) return;
    p.renewal = r;
    groupPairsSave();
  }

  /// `K_AB` with [a] under the seed [s], with the renewal parts in effect.
  Uint8List pairKey(Address a, Uint8List s) {
    final r = pairRenewalOf(identifierFrom(a));
    return pairSecretWith(identity.postBox, foundingPk(a), s,
        ownPart: r?.ownEffective, peerPart: r?.peerPart);
  }

  /// The current `K_AB` toward [to] — the one tags and the `0x23` seal hang
  /// on: a contact's `s_AB`, a group pair's sending seed; `null` without a pair.
  Uint8List? pairCurrent(Address to) {
    final id = identifierFrom(to);
    final k = contactOrNull(id);
    final p = k == null ? groupPairOrNull(id) : null;
    final address = k?.address ?? p?.address;
    final s = k?.pairRandom ?? p?.pairRandom;
    if (address == null || s == null || address.foundingEd25519Pk == null) return null;
    return pairKey(address, s);
  }

  /// The pair secrets [id] may tag under now — one per seed of a group pair.
  List<Uint8List> _currentKeys(String id) {
    final k = contactOrNull(id);
    if (k == null) return groupPairInboundKeys(id);
    final s = k.pairRandom;
    if (s == null || k.address.foundingEd25519Pk == null) return const [];
    return [pairKey(k.address, s)];
  }

  /// The own part toward [to] is in effect and not shown: envelopes to it go
  /// in the signed form and carry it (§4.3 "The switch").
  bool pairPartPending(Address to) =>
      pairRenewalOf(identifierFrom(to))?.ownPending ?? false;

  /// The `K_AB` codes toward [id] are formed with while the own part is not
  /// shown: the earliest previous pair secret, the one the peer still holds
  /// (§4.3 "under the codes of the previous pair secret"); else `null`.
  Uint8List? pairCodeKey(String id) {
    final r = pairRenewalOf(id);
    if (r == null || !r.ownPending || r.previous.isEmpty) return null;
    return r.previous.first;
  }

  /// `Messages.ownPart`: the own part behind the list of a sealing to [to]
  /// under [identifier], while it is pending — noted, so that the
  /// acknowledgement of that delivery shows it ([pairReceiptArrived]).
  PairPart? pairPartTo(Address to, Uint8List identifier) {
    final id = identifierFrom(to);
    final r = pairRenewalOf(id);
    if (r == null || !r.ownPending) return null;
    ((_carried[this] ??= {})[id] ??= {})[identifierKey(identifier)] = r.ownNumber;
    return (number: r.ownNumber, value: r.ownPart!);
  }

  /// **The API for the trigger (package G-D).** An Emergency Key Rotation or a
  /// lock-out drew [root] (`newRenewalRoot`, 32 B, never from the seed or a
  /// key); this identity has taken its new chain already
  /// (`MailboxRotation.identityRotate` — the number of the part is the chain's
  /// length). Call it right after the new keys are taken and BEFORE the day
  /// keys and the open messages go out again, so that they carry the part.
  /// Toward each contact and group pair the own part follows from [root]
  /// (§4.3); it takes effect at once toward a peer that has shown the bit for
  /// signed key changes, otherwise when it shows it ([pairBitShown]). A later
  /// root replaces the earlier one. Returns the number of pairs renewed now.
  int pairRenew(Uint8List root) {
    final me = identity.postBox;
    final number = me.address.chain.length;
    if (number < 1 || number > 255) {
      throw StateError('a renewal needs a rotated identity (chain of $number links)');
    }
    final own = foundingPk(me.address);
    var now = 0, waiting = 0;
    void renew(String id, Address a) {
      if (a.foundingEd25519Pk == null) return;
      final before = _currentKeys(id);
      final r = pairRenewalOf(id) ?? PairRenewal();
      final bit = keyChangesSigned(id);
      if (bit) r.previousOwnNote();
      r
        ..ownNumber = number
        ..ownPart = renewalPart(root, own, foundingPk(a))
        ..ownShown = false
        ..ownInEffect = bit;
      if (bit) r.previousAdd(before);
      if (bit) {
        now++;
      } else {
        waiting++;
      }
      final k = contactOrNull(id);
      if (k != null) {
        k.renewal = r;
      } else {
        groupPairOrNull(id)?.renewal = r;
      }
    }

    for (final k in contacts) {
      if (k.pairRandom != null) renew(identifierFrom(k.address), k.address);
    }
    for (final p in groupPairs) {
      renew(identifierFrom(p.address), p.address);
    }
    _carried[this] = null;
    memorySave();
    groupPairsSave();
    node.codeRoute.codesChanged(); // EDGE (§8.1): previous codes beside the new
    report?.call('pair secret renewed (§4.3): part $number toward $now pair(s) at '
        'once, $waiting waiting for the bit for signed key changes');
    return now;
  }

  /// [id] showed the bit for signed key changes (§16.2.5): an own part drawn
  /// for it takes effect now — it rides with the next envelope (§4.3 "Within 4.2").
  void pairBitShown(String id) {
    final r = pairRenewalOf(id);
    if (r == null || r.ownPart == null || r.ownInEffect) return;
    final before = _currentKeys(id);
    r
      ..previousOwnNote()
      ..ownInEffect = true
      ..ownShown = false
      ..previousAdd(before);
    _renewalKeep(id, r);
    node.codeRoute.codesChanged();
    report?.call('${id.substring(0, 8)} shows the bit — the renewal part '
        '${r.ownNumber} takes effect toward it (§4.3)');
  }

  /// `Messages.onPart`: [from] (the accepted sender) carried [part]; [signed]:
  /// the envelope was the signed form (§4.3 "Handing over").
  void pairPartCame(Address from, PairPart part, bool signed) {
    final id = identifierFrom(from);
    if (contactOrNull(id) == null && groupPairOrNull(id) == null) return;
    final short = id.substring(0, 8);
    if (!signed) {
      report?.call('renewal part of $short under the tag alone — passed over (§4.3)');
      return;
    }
    if (part.number != from.chain.length) {
      report?.call('renewal part of $short: number ${part.number}, chain of '
          '${from.chain.length} link(s) — discarded (§4.3)');
      return;
    }
    final r = pairRenewalOf(id) ?? PairRenewal();
    if (part.number < r.peerNumber) return; // an earlier part, superseded
    if (part.number == r.peerNumber) {
      if (!_same(r.peerPart!, part.value)) {
        report?.call('renewal part of $short: number ${part.number} again with '
            'another value — discarded (§4.3)');
      }
      return;
    }
    placingsGo(only: from); // §9.3: before the part is stored
    final before = _currentKeys(id);
    r
      ..peerNumber = part.number
      ..peerPart = Uint8List.fromList(part.value)
      ..previousAdd(before);
    _renewalKeep(id, r);
    node.codeRoute.codesChanged();
    report?.call('renewal part ${part.number} of $short taken — pair secret formed '
        'anew, open messages sealed and sent again (§4.3)');
    giveUpAgain(only: from, reseal: true); // §4.3, §9.3: placed ones included
    pairPartTaken[this]?.call(id); // §14.7 Type 0/6 to the other own devices
  }

  /// A tagged envelope from [from] held under [kAB] — under the current pair
  /// secret, the only one a tag is checked under. It shows the own part and
  /// ends the switch on this side: the previous pair secrets are dropped.
  void pairTagHeld(Address from, Uint8List kAB) {
    final id = identifierFrom(from);
    final r = pairRenewalOf(id);
    if (r == null || (!r.ownPending && r.previous.isEmpty)) return;
    if (!_currentKeys(id).any((k) => _same(k, kAB))) return;
    final shown = r.ownPending;
    r
      ..ownShown = r.ownShown || shown
      ..previous.clear();
    _carried[this]?.remove(id);
    _renewalKeep(id, r);
    node.codeRoute.codesChanged();
    report?.call('${id.substring(0, 8)} tags under the renewed pair secret — '
        '${shown ? 'the part is shown, ' : ''}the switch ends (§4.3)');
  }

  /// The acknowledgement of [out] arrived: if its envelope carried the own
  /// part in effect, the peer holds it — shown (§4.3 "by an acknowledgement").
  /// Envelopes to it go tagged again; the previous codes stay until its first
  /// tagged envelope ([pairTagHeld]).
  void pairReceiptArrived(Outbound out) {
    final id = identifierFrom(out.to);
    final number = _carried[this]?[id]?.remove(identifierKey(out.identifier));
    final r = pairRenewalOf(id);
    if (number == null || r == null || !r.ownPending || number != r.ownNumber) return;
    r.ownShown = true;
    _carried[this]?.remove(id);
    _renewalKeep(id, r);
    report?.call('${id.substring(0, 8)} acknowledged an envelope with the renewal '
        'part ${r.ownNumber} — shown (§4.3)');
  }

  /// The codes under the previous pair secrets of every pair in a switch,
  /// registered beside the new ones (§4.3, §8.1) — codes and nothing else.
  List<Uint8List> pairPreviousInboundCodes(int day) {
    final own = foundingPk(identity.postBox.address);
    return [
      for (final (a, r) in [
        for (final k in contacts) (k.address, k.renewal),
        for (final p in groupPairs) (p.address, p.renewal),
      ])
        if (r != null && a.foundingEd25519Pk != null)
          for (final k in r.previous)
            pairCode(k, fromPk: foundingPk(a), toPk: own, day: day),
    ];
  }
}
