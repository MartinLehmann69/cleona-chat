/// Which pair gets the tagged envelope (V4.2 §4.4.3, §1.2 principle 8;
/// owner 15.10.2026, S407-UMSCHLAG) — the mailbox side of
/// `envelope_tag.dart`.
///
/// `K_AB` comes from [MailboxPair.pairFrom]: a contact with `s_AB`, or a
/// group pair with the `s_AB` its inviter drew (§4.3) — the same secret the
/// codes hang on. Received tags of a group pair are checked under every seed
/// it may arrive under, as its codes are (S407 B-12, [MailboxGroupPair.groupPairInboundKeys]). The tagged form goes only to a pair that SHOWED it reads
/// it; a 4.2.3 device discards it (`envelope_tag.dart`):
///
///  * a contact: [Contact.readsKeys] — the mark of this release's reader,
///    shown by the contact itself (a keyed neighbour list, the suffix behind
///    its invitation line, the bit of a device of it, `neighbour_keys.dart`),
///    and set by a tagged envelope from it ([NeighbourKeysContact.readsKeysShown]);
///  * a group pair: a tagged envelope from it, or the mark its own member
///    entry carries (§16.2.2, [groupPairReadsTag]) — in memory only: the
///    group-pair store keeps its format (a new version would be removed by
///    the enforcer, and with it every pair); after a start the mark comes
///    back with the member state and with the pair's first tagged leg.
///
/// Until then the pair gets the signed form, which every 4.2 device reads.
///
/// The renewal of the pair secret (D-161, `mailbox_pair_renewal.dart`): a tag
/// is checked under the CURRENT pair secret only, so what a holder of the
/// previous one tagged is refused; while the own renewal part is not shown the
/// pair gets the signed form, which carries the part.
library;

import 'dart:typed_data';

import 'package:mycelium/envelope.dart'
    show Address, EnvelopeKeyChanges, EnvelopeSignedHeld;
import 'package:mycelium/envelope_key_signature.dart' show envelopeSignedWhile;
import 'package:mycelium/envelope_tag.dart';
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_inbound.dart' show MailboxInbound;
import 'package:mycelium/mailbox_crossing.dart';
import 'package:mycelium/mailbox_group_pair.dart';
import 'package:mycelium/mailbox_group_pair_heard.dart';
import 'package:mycelium/mailbox_pair_contact.dart';
import 'package:mycelium/mailbox_pair_renewal.dart';
import 'package:mycelium/mailbox_recovery_pairs.dart';
import 'package:mycelium/neighbour_keys.dart';
import 'package:mycelium/pair.dart' show pairSecret;
import 'package:mycelium/prekey_capability.dart' show MailboxPrekeys;

final Expando<Set<String>> _groupPairTag = Expando('group pairs reading tags');

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

extension MailboxEnvelopeTag on Mailbox {
  /// Wires the pairs of this identity to its post box — when the mailbox
  /// opens ([MailboxGroupPair.groupPairOpen]).
  /// Also: the renewal part behind the list of every message and
  /// acknowledgement (D-161, §4.3), and the own KEM generation each contact
  /// acknowledged, as memory kept it ([keyStateKeep], §4.5.4).
  void envelopeTagWire() {
    envelopePairsWire(identity.postBox, _Pairs(this));
    identity.messages
      ..ownPart = pairPartTo
      ..onPart = pairPartCame;
    for (final k in contacts) {
      if (k.keyStateAcked >= 0) identity.postBox.keyStateAcked(k.address, k.keyStateAcked);
    }
  }

  /// A receipt from [peer] arrived (`MailboxInbound.receiptArrived`): if it now
  /// holds this identity's current KEM generation, memory keeps that, so that
  /// after a start envelopes to it bear no key signature again until the next
  /// generation (§4.5.4 "until the contact has acknowledged", G-B point 2).
  void keyStateKeep(Address peer) {
    final k = contactOrNull(identifierFrom(peer));
    final box = identity.postBox;
    if (k == null || box.carriesKeyStateTo(peer)) return;
    if (k.keyStateAcked == box.address.state) return;
    k.keyStateAcked = box.address.state;
    memorySave();
  }

  /// The group pair with [identifier] (hex) reads the tagged form — its
  /// member entry says so (§16.2.2) or a tagged leg from it held.
  void groupPairReadsTag(String identifier) =>
      (_groupPairTag[this] ??= {}).add(identifier);

  /// §16.2.5 (D-161): what [send] hands to the node goes in the signed form,
  /// now and on every later sending under its identifier — the capability
  /// notice, whose bit for signed key changes counts only from a signed
  /// notice (`envelope_key_signature.dart`). [send] hands over synchronously.
  T signedWhile<T>(T Function() send) => envelopeSignedWhile(identity.postBox, send);

  /// U-0 (§4.6 "Within 4.2", §16.2.5): the application's word — this identity
  /// shows the bit for one-time prekeys ([on]: one device), and [id]'s notice
  /// shows it or not ([bit]). The doors to `prekey_capability.dart`.
  void prekeysOwnSet(bool on) => prekeysOwn = on;
  void prekeysNoticed(String id, bool bit) => prekeysNotice(id, bit);

  /// Whether [to] showed it reads the tagged form.
  bool readsTag(Address to) {
    final id = identifierFrom(to);
    if (contactOrNull(id) != null) return readsKeysOf(to);
    return groupPairOrNull(id) != null &&
        (_groupPairTag[this]?.contains(id) ?? false);
  }
}

class _Pairs
    implements EnvelopePairs, EnvelopeTagHeld, EnvelopeKeyChanges, EnvelopeSignedHeld {
  final Mailbox m;
  _Pairs(this.m);

  /// D-161: the peer showed the bit for signed key changes (§16.2.5).
  @override
  bool keyChangesSigned(Address peer) => m.keyChangesSigned(identifierFrom(peer));

  /// §15.5: a contact in the switch of a doubling gets the signed form until
  /// it has shown that its own request is complete; §4.3 (D-161): a pair the
  /// own renewal part is pending for gets it until it has shown the part.
  @override
  Uint8List? tagKeyTo(Address to) =>
      m.readsTag(to) && !m.crossingSigned(to) && !m.pairPartPending(to)
          ? m.pairCurrent(to)
          : null;

  /// A contact: its current pair secret (with the renewal parts in effect —
  /// never a previous one, §4.3), and during the switch of §15.5 the other value.
  @override
  List<Uint8List> tagKeysOf(Address from) {
    final id = identifierFrom(from);
    if (m.contactOrNull(id) != null) {
      return [
        if (m.pairCurrent(from) case final k?) k,
        ...m.crossingOtherKeys(from),
      ];
    }
    final waiting = m.recoveryPairOf(id);
    if (waiting != null) return _recoveryKeys(from, waiting);
    return m.groupPairInboundKeys(id); // every seed it may arrive under (B-12)
  }

  /// `K_AB` of a restored contact that waits for its anchor (§13.2.1,
  /// `mailbox_recovery_pairs.dart`): a tagged envelope from one is checked
  /// under the `K_AB` of the bundle's pair (§4.4.3 "the K_AB of the pair the
  /// sender address names") — the same [pairSecret] as for an anchored
  /// contact, both FOUNDING keys and the `s_AB` of the bundle. Only when the
  /// envelope's founding key is the one the bundle names; otherwise no key,
  /// and the tag is refused.
  List<Uint8List> _recoveryKeys(Address from, RecoveryPair waiting) {
    final founding = from.foundingEd25519Pk;
    if (founding == null || !_sameBytes(founding, waiting.foundingPk)) {
      return const [];
    }
    // D-161: with the renewal parts the bundle carried (§4.3, §13.3.2).
    return [m.recoveryKey(waiting, identifierFrom(from))];
  }

  @override
  void tagShown(Address from) {
    final id = identifierFrom(from);
    if (m.contactOrNull(id) != null) {
      m.readsKeysShown(from);
    } else if (m.groupPairOrNull(id) != null && !m.readsTag(from)) {
      m.groupPairReadsTag(id);
      m.report?.call('group pair ${id.substring(0, 8)} reads tagged envelopes');
    }
  }

  /// The seed of the held `K_AB` is one the group pair carries (§4.3,
  /// S431 D-131); for a contact it may end the switch of §15.5 and show that
  /// a former group pair holds the contact's `s_AB` (§9.3, D-221).
  @override
  void tagHeld(Address from, Uint8List kAB) {
    m.pairTagHeld(from, kAB); // §4.3: the part is shown, the switch ends
    final id = identifierFrom(from);
    if (m.contactOrNull(id) == null) return m.groupPairHeard(id, kAB);
    m.crossingHeard(from, kAB);
    m.pairContactHeard(from, kAB);
  }

  /// A SIGNED envelope from [from] held: the code it came under may show a
  /// group the group pair carries (§4.3, D-131, `mailbox_group_pair_heard.dart`).
  @override
  void signedHeld(Address from) => m.groupPairSignedHeld(from);
}
