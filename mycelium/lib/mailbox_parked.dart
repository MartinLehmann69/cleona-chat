import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/envelope.dart' show EnvelopeBroken, KemParts;
import 'package:mycelium/envelope_copy.dart' show EnvelopeCopy;
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_group_pair.dart' show MailboxGroupPair;
import 'package:mycelium/mailbox_pair.dart' show MailboxPair;
import 'package:mycelium/node_helpers.dart' show hexFrom;
import 'package:mycelium/own_ring.dart' show ownRingInbound;
import 'package:mycelium/pair.dart' show utcDay;
import 'package:mycelium/parked.dart';
import 'package:mycelium/prekey_round.dart' show MailboxPrekeyRound;
import 'package:mycelium/prekey_shared.dart' show PrekeyStockDoc;
import 'package:mycelium/prekey_shared_stock.dart';

/// The mailbox side of the parked cells (V4.2 §4.5.4, D-40, E7 = c): attach
/// the store of THIS identity, take a generation another own device rotated
/// to, and open what was parked for want of it (`parked.dart`).

/// Attaches the parked cells of [m]'s identity, stored next to its memory in
/// [directory] under [key]. Called once, by the mailbox's constructor.
///
/// With them the test whether an own code is [m]'s (§4.6 item 2: a cell
/// under a code names its pair, so its identity, `parked.dart`): its inbound
/// codes and the mirror codes of its own devices, yesterday, today and
/// tomorrow by the code route's clock — as [CodeRoute.isOwnCode] affirmed it.
void parkedAttach(Mailbox m, Directory directory, Uint8List key) {
  parkedPut(m.identity,
      ParkedCells(directory: directory, key: key, report: m.report));
  ownsCodePut(m.identity, (code) {
    final h = hexFrom(code);
    final today = utcDay(m.node.codeRoute.now());
    for (var day = today - 1; day <= today + 1; day++) {
      for (final c in [...m.inboundCodes(day), ...ownRingInbound(m.identity, day)]) {
        if (hexFrom(c) == h) return true;
      }
    }
    return false;
  });
}

extension MailboxParked on Mailbox {
  /// Type 19 `KEM_ROTATED` arrived (§14.7): [fresh] becomes the current
  /// generation — the current one the ONE previous, exactly as on the
  /// rotating device ([keyChange], same [now]) — and the parked cells are
  /// opened. Returns how many opened.
  int kemTake(KemParts fresh, {DateTime? now}) {
    keyChange(fresh, now: now);
    return parkedOpen();
  }

  /// Type 15 `PREKEY_STOCK` from own device [from] arrived (§14.3, §14.7,
  /// `prekey_shared_stock.dart`): the shared stock takes it, and where an
  /// own batch or a capsule came, the parked cells are opened — the
  /// occasion "a batch arrived" of §4.5.4 (U-51); also where it named opened
  /// envelopes: a copy parked before the notice came goes now (§4.6 item 3).
  /// What a peer that raised
  /// its round had open to it is sealed again (§9.3), as on the device that
  /// took the batch from the peer. `null`: no shared stock is wired.
  ({PrekeyStockTaken taken, int opened})? prekeyStockTake(String from, PrekeyStockDoc doc,
      {DateTime? now}) {
    final shared = PrekeyShared.of(prekeys);
    if (shared == null) return null;
    final t = shared.take(from, doc, now: now);
    for (final pair in t.newRound) {
      final a = contactOrNull(pair)?.address ?? groupPairOrNull(pair)?.address;
      if (a != null) prekeyRoundChanged(a);
    }
    final again = t.own + t.capsules > 0 || doc.opened.isNotEmpty;
    return (taken: t, opened: again ? parkedOpen() : 0);
  }

  /// Opens the parked cells with the generations held now and feeds each as
  /// if just collected: a message is acknowledged to its sender and reaches
  /// the application like any other (which mirrors it, §14.2) — with the
  /// time it ARRIVED here, when it was parked, not the time it opened
  /// (§22.5.3; §17.2 counts an INVITE's age from its own arrival). What
  /// still does not open at the KEM goes back, keeping its time; a known copy
  /// is discarded and not counted as lost (§4.6 item 3); anything else is
  /// dropped and reported. Returns how many opened.
  int parkedOpen() {
    final store = parkedOf(identity);
    if (store == null || store.held == 0) return 0;
    var opened = 0;
    var copies = 0;
    var dropped = 0;
    for (final c in store.takeAll()) {
      try {
        if (kinds.isAmendment(c.cell[0])) {
          identity.amendments.receive(c.cell, c.origin, arrivedAt: c.at);
        } else {
          identity.messages.receive(c.cell, null, arrivedAt: c.at);
        }
        opened++;
      } on EnvelopeCopy {
        copies++; // §4.6 item 3: opened meanwhile, here or on another own device
      } on EnvelopeBroken catch (e) {
        if (e.reason == EnvelopeBroken.kemClosed) {
          store.putBack(c);
        } else {
          dropped++;
        }
      } on Object {
        dropped++;
      }
    }
    store.save();
    report?.call('parked: $opened opened, ${store.held} still parked'
        '${copies == 0 ? '' : ', $copies known copy(ies) discarded (§4.6 item 3)'}'
        '${dropped == 0 ? '' : ', $dropped dropped (not a KEM failure)'}');
    return opened;
  }

  /// Cells of this identity lost unopened (expired or pushed out, D-40) —
  /// for the application's statistics.
  int get parkedLost => parkedOf(identity)?.lost ?? 0;

  /// Cells of this identity parked right now.
  int get parkedHeld => parkedOf(identity)?.held ?? 0;

  /// §14.6.1 step 2 (S449 K-1 b): a further device of the user leaves its
  /// enrolment request under today's day value of this identity. A piece
  /// collected under an OWN day value is given here before the kind
  /// dispatch; `true` takes it — it is not fed, not parked, not counted as
  /// unopened, and its holder deletes it. `false` (or `null`): the piece
  /// goes on exactly as before. Must not throw and must not wait: it runs
  /// inside the collection, before the next piece.
  EnrolRequestPiece? get enrolRequestPiece => enrolRequestPieceOf(identity);
  set enrolRequestPiece(EnrolRequestPiece? f) =>
      enrolRequestPiecePut(identity, f);

  /// §4.6 item 2, §14.3 (S451 OL-1 B1): called as a microtask after a cell
  /// of this identity that arrived directly or under a code was parked —
  /// the application collects its own values once (`parked.dart`).
  set parkedArrived(void Function()? f) => parkedArrivedPut(identity, f);
}
