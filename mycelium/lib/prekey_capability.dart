/// Who reads one-time prekeys, and the wiring of the pool to the envelope
/// and the message path (V4.2 §4.6 "Within 4.2", §16.2.5 "Mixed operation
/// within 4.2"; S447 U-0, package P6).
///
/// ── WHO HAS SHOWN IT ───────────────────────────────────────────────────
/// A peer has shown it reads one-time prekeys by its capability notice with
/// bit 32 (`kCapPrekeys`, the application's word: [MailboxPrekeys.prekeysNotice]),
/// by a batch under a signature or an envelope with a selector from it
/// ([PrekeyRider], [PrekeyEnvelopePort.onOpened]). Held in memory; after a
/// start the application names again whom its stored notices show, and a
/// peer whose batch this side holds counts as shown. A notice without the bit
/// from a peer that showed it discards every batch held of it and ends the
/// issuing to it. The mark `.p` and a first-contact request with a batch:
/// `first_contact_prekey.dart` (P7), wired here with this identity's bit.
///
/// ── THIS IDENTITY ──────────────────────────────────────────────────────
/// [MailboxPrekeys.prekeysOwn] — set by the application: the identity shows
/// the bit with one device, and with more only while every other own device
/// has sent a Type 15 PREKEY_STOCK (§14.3 "Capability", D-155; the
/// application's `capsShownBy` in `shared_key_state.dart`). Off, every
/// envelope this side seals is form 2, no batch is issued and none is
/// taken — byte for byte as before. Off by default.
///
/// Contacts and group pairs (`group_pair_prekey.dart`, P10); every other
/// party stays on form 2.
library;

import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/envelope_prekey.dart' show envelopePrekeysWire, envelopeUnopenedWire;
import 'package:mycelium/first_contact_prekey.dart' show firstContactPrekeysWire;
import 'package:mycelium/group_pair_prekey.dart' show MailboxGroupPairPrekeys;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_inbound.dart' show MailboxInbound;
import 'package:mycelium/node_collect_edge.dart' show NodeCollectEdge;
import 'package:mycelium/prekey_envelope.dart' show PrekeyEnvelopePort;
import 'package:mycelium/prekey_rider.dart';
import 'package:mycelium/prekey_round.dart' show MailboxPrekeyRound;

class _Capability {
  bool own = false;
  final Set<String> shown = {};
  PrekeyRider? rider;
}

final Expando<_Capability> _capability = Expando('prekey capability');

extension MailboxPrekeys on Mailbox {
  _Capability get _c => _capability[this] ??= _Capability();

  /// Wires the pool of this identity to its envelope and its message path —
  /// once, when the mailbox opens (`mailbox.dart`).
  void prekeysWire() {
    final port = PrekeyEnvelopePort(prekeys, reads: prekeysReadBy);
    final rider = PrekeyRider(prekeys, port,
        carries: (to) => prekeysReadBy(to) && keyChangesSigned(identifierFrom(to)),
        takes: (from) => _c.own && prekeyPeer(identifierFrom(from)),
        shown: prekeysShown,
        idOf: identifierFrom,
        report: report,
        roundChanged: prekeyRoundChanged); // §9.3, U-28 (`prekey_round.dart`)
    prekeys.held.roundGoes = prekeyRoundGoes; // §9.3: before the record
    port.onOpened = (sender, oneTime, timing) {
      prekeysShown(identifierFrom(sender));
      rider.counted(sender, oneTime, timing); // stage 3 notes a batch due (§4.6 item 1)
    };
    _c.rider = rider;
    envelopePrekeysWire(identity.postBox, port);
    envelopeUnopenedWire(identity.postBox, rider.unopened); // P11: log only
    messagePrekeysWire(identity.postBox, rider);
    firstContactPrekeysWire(identity.postBox, prekeys,
        own: () => _c.own, shown: prekeysShown,
        roundChanged: prekeyRoundChanged, report: report); // §15.5, P7; §9.3
    node.addCollectEdge((_, __) => rider.edge()); // §8.2 edges: an unconfirmed batch rides again
  }

  /// Whether this identity shows the bit for one-time prekeys (§4.6).
  bool get prekeysOwn => _c.own;
  set prekeysOwn(bool on) {
    if (_c.own == on) return;
    _c.own = on;
    report?.call('prekeys: this identity ${on ? 'reads' : 'does not read'} one-time prekeys (§4.6)');
  }

  /// Whether [to] has shown it reads one-time prekeys and this identity
  /// shows it, too — only then a form with a selector and a batch go to it.
  bool prekeysReadBy(Address to) {
    final id = identifierFrom(to);
    if (!_c.own || !prekeyPeer(id)) return false;
    return _c.shown.contains(id) || prekeys.held.batches(id).isNotEmpty;
  }

  /// [id] has shown it reads one-time prekeys.
  void prekeysShown(String id) {
    if (_c.shown.add(id)) {
      report?.call('prekeys: ${id.substring(0, 8)}… reads one-time prekeys (§4.6 "Within 4.2")');
    }
  }

  /// The capability notice of [id] (§16.2.5): with [bit] it has shown it;
  /// without, every batch held of it goes and nothing more is issued to it.
  void prekeysNotice(String id, bool bit) {
    if (bit) return prekeysShown(id);
    final had = _c.shown.remove(id);
    if (!had && prekeys.held.batches(id).isEmpty) return;
    prekeys.held.discard(id);
    report?.call('prekeys: ${id.substring(0, 8)}… no longer reads one-time prekeys — '
        'its batches discarded (§4.6 "Within 4.2")');
  }

  /// Envelopes with a selector opened, by stage (§4.6 ladder).
  ({int stage1, int stage3}) get prekeyOpenings =>
      (stage1: _c.rider?.stage1 ?? 0, stage3: _c.rider?.stage3 ?? 0);
}
