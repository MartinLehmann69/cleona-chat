/// Reading an invitation text for a join (§15.2, §15.6) — moved out of
/// `mailbox_invitation.dart` (S448 G-E: its line budget), unchanged.
library;

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/bundle.dart' show lineBundleFits;
import 'package:mycelium/card.dart';
import 'package:mycelium/card_text.dart';
import 'package:mycelium/node_helpers.dart' show cardChannel;

/// Reads the card in the own channel ([cardChannel]). The text reader
/// deliberately wraps a channel error as `wrongVersion`
/// (`card_text.dart`, "Deliberately NO sixth error kind"). Only on this
/// error path is it therefore re-read in the foreign channel: if that succeeds, it is
/// a card of the other network, and [CardChannelError] says so by
/// name — without evaluating the message text.
CardLine invitationCardRead(String text) {
  try {
    final line = outInvitationLine(text,
        expectedChannel: cardChannel, verify: SodiumFFI().verifyEd25519);
    if (!lineBundleFits(line)) {
      throw CardTextError(CardTextErrorKind.badSignature,
          'the bundle of the line neither founds the fingerprint nor is '
          'connected to it by its chain — the line was altered (§15.6)');
    }
    return line;
  } on CardTextError catch (error) {
    if (error.kind != CardTextErrorKind.wrongVersion) rethrow;
    final foreign =
        cardChannel == Card.channelLive ? Card.channelBeta : Card.channelLive;
    final Card inForeign;
    try {
      inForeign = outInvitationText(text, expectedChannel: foreign);
    } on CardTextError {
      // Not readable in the foreign channel either: a really foreign version.
      throw error;
    }
    throw CardChannelError(inForeign.channel, cardChannel);
  }
}
