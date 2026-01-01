/// A second copy of an envelope opened against a one-time prekey (V4.2 §4.6
/// item 3 "A second copy of an opened envelope"; S447 U-0, package P5).
///
/// All ladder steps start together (§7.1), so the same envelope regularly
/// arrives more than once — and its key is gone after the first. Without a
/// mark the copy would match no candidate and be parked for 7 days, then
/// counted as lost (§4.5.4). So the receiver keeps, for 15 days,
/// `SHA-256(envelope)` of every envelope it opened against a one-time
/// prekey, with the message identifier, in the record of the sender's pair
/// (`prekey_store.dart`). A copy it recognises is acknowledged again and
/// discarded: never parked, never counted as lost (§20.2).
///
/// Copies are byte-equal: a message is sealed once per sending and the same
/// bytes go on every step (`message.dart`, `ship`). A message sent again is
/// sealed anew (§9.3) and is recognised by its identifier, not here.
///
/// Who writes and reads the mark: the pool — it writes it in the same record
/// write that deletes the key (`PrekeyPool.handedOver`, §4.5.3 "opening an
/// envelope touches one record") and reads it through its record access,
/// where a mark of 15 days and older goes (`PrekeyPool.copyOf`, §4.6 item 3).
/// The envelope asks through `EnvelopePrekeys.prekeyCopyOf` before anything
/// is parked (`envelope_prekey.dart`).
///
/// With several own devices the mark also comes from the device that opened
/// the envelope, with its consumption notice (§14.3,
/// `prekey_shared_opened.dart`). Such a mark carries no identifier; the copy
/// is discarded WITHOUT an acknowledgement, which is the opening device's.
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/envelope.dart';
import 'package:mycelium/identity.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/prekey_rider.dart' show messagePrekeysOf;
import 'package:mycelium/prekey_store.dart' show openedWithoutIdentifier;

/// A known copy — its envelope was opened before against a one-time prekey.
/// Not [EnvelopeBroken.kemClosed]: it is never parked.
class EnvelopeCopy extends EnvelopeBroken {
  static const String knownCopy = 'known copy';

  /// The message identifier the first copy carried.
  final Uint8List identifier;

  /// The pair (`identifierFrom`, hex) the envelope came from.
  final String pair;

  EnvelopeCopy(this.identifier, this.pair) : super(knownCopy);
}

/// `SHA-256(envelope)` — the envelope without its kind byte.
Uint8List envelopeHash(Uint8List envelope) => SodiumFFI().sha256(envelope);

/// Acknowledges the known copy [c] of [data] (kind byte + envelope) again,
/// as the first copy was (§4.6 item 3, §9.2): only a message or a pair
/// notice, only to a sender [i] holds, never to an own device (§9.2, D-37),
/// only once the first copy's receipt went ([Messages.receiptHeld]: none
/// while the application holds it back, §9.4 Q1), only where the edge rule
/// lets this copy have one ([receiptDue]), and never for an envelope another
/// own device opened (§14.3).
/// Returns whether a receipt went.
bool envelopeCopyAcknowledge(
    Identity i, Uint8List data, EnvelopeCopy c, CardAddress? origin) {
  if (!(data[0] == kinds.kMessage || kinds.isPairNotice(data[0]))) return false;
  // §4.6 item 3, §14.3: another own device opened it. That device may still
  // hold the acknowledgement back (§9.4), which this one cannot know — so
  // nothing is asked here and nothing goes.
  if (openedWithoutIdentifier(c.identifier)) {
    i.messages.report?.call('known copy of an envelope another own device '
        'opened — discarded, not acknowledged here (§4.6 item 3, §14.3)');
    return false;
  }
  final sender = i.postBox.book.held(_bytes(c.pair));
  if (sender == null || sender.sameIdentity(i.postBox.address)) return false;
  final m = i.messages;
  // "Again" only once the first copy was acknowledged: a receipt the
  // application holds back (§9.4 Q1, D-29) goes with the object, not here.
  if (m.receiptHeld?.call(c.identifier) ?? false) return false;
  if (!(m.receiptDue?.call(c.identifier, sender) ?? true)) return false;
  m.report?.call('known copy of an opened envelope — acknowledged again, '
      'discarded (§4.6 item 3)');
  // With the display mark the first copy's receipt carried (§21.5.5): that
  // one may be lost, and nothing else says it.
  m.receiptSend(c.identifier, sender, origin, null,
      messagePrekeysOf(i.postBox)?.displaySaid(Uint8List.sublistView(data, 1)));
  return true;
}

Uint8List _bytes(String hex) => Uint8List.fromList([
      for (var i = 0; i + 1 < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)
    ]);
