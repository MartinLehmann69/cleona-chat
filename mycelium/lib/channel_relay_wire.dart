/// The packets `0x26` and `0x27` — a packet handed on by another node, and
/// the answer it brings back (V4.2 §8.1 "Collecting through the own fixed
/// neighbour", §8.2 "A holder does not learn the sender", §11.5) — build and
/// read, nothing else.
///
/// ```
/// 0x26 collection relay  keeper address (type 1 | address 4/16 | port 2)
///                        | the question 0x62 or the fetch 0x65, unchanged,
///                          or a post-box packet to a holder (hop_packet.dart)
/// 0x27 relayed answer    keeper address (type 1 | address 4/16 | port 2)
///                        | [the keeper's answer 0x63/0x64/0x66/0x67 or the
///                          holder's 0x31/0x33/0x34/0x35/0x37, unchanged]
/// ```
///
/// A `0x26` with the asker's own address and nothing behind it asks whether
/// the node relays; the `0x27` that says so names the address it saw (§8.2).
///
/// The keeper address has the layout of a next address in a `0x22`
/// (`card_address.dart` [addressWrite]). A `0x27` that ends behind the
/// address carries no answer: "keeper did not answer".
library;

import 'dart:typed_data';

import 'package:mycelium/card_address.dart';
import 'package:mycelium/channel_wire.dart' as w;
import 'package:mycelium/hop_packet.dart' show hopAnswerOf, hopAskOf;
import 'package:mycelium/kinds.dart' as kinds;

/// A read `0x26` or `0x27`: the keeper and the packet behind it — for a
/// `0x27` without an answer [inner] is empty.
typedef Relayed = ({CardAddress keeper, Uint8List inner});

/// `0x26` — hand [inner] to [keeper].
Uint8List collectRelayBuild(CardAddress keeper, Uint8List inner) =>
    _build(kinds.kCollectRelay, keeper, inner);

/// `0x27` — the keeper's [answer], or `null`: "keeper did not answer".
Uint8List relayedAnswerBuild(CardAddress keeper, Uint8List? answer) =>
    _build(kinds.kRelayedAnswer, keeper, answer ?? Uint8List(0));

Uint8List _build(int kind, CardAddress keeper, Uint8List inner) {
  final b = BytesBuilder(copy: false)..addByte(kind);
  addressWrite(b, keeper);
  b.add(inner);
  return b.toBytes();
}

Relayed? _read(Uint8List p, int kind) {
  if (p.isEmpty || p[0] != kind) return null;
  var pos = 1;
  Uint8List take(int n) {
    if (pos + n > p.length) throw const FormatException('short');
    return Uint8List.sublistView(p, pos, pos += n);
  }

  try {
    final keeper = addressRead(take, 'keeper address');
    return (
      keeper: keeper,
      inner: Uint8List.fromList(Uint8List.sublistView(p, pos)),
    );
  } on Object {
    return null;
  }
}

/// Reads a `0x26`; `null` unless it carries nothing, a readable question or
/// fetch, or a post-box packet to a holder.
Relayed? collectRelayRead(Uint8List p) {
  final r = _read(p, kinds.kCollectRelay);
  if (r == null) return null;
  final i = r.inner;
  return i.isEmpty || requestOfAsked(i) != null || hopAskOf(i) != null ? r : null;
}

/// Reads a `0x27`; `null` unless it carries nothing or the answer of a
/// keeper or a holder.
Relayed? relayedAnswerRead(Uint8List p) {
  final r = _read(p, kinds.kRelayedAnswer);
  if (r == null) return null;
  if (r.inner.isNotEmpty &&
      hopAnswerOf(r.inner) == null &&
      (w.requestOf(r.inner) == null || r.inner[0] == kinds.kChannelHeld)) {
    return null;
  }
  return r;
}

/// The request identifier of a question or a fetch, `null` for anything else
/// — the identifier every answer of the keeper names (`channel_wire.dart`).
Uint8List? requestOfAsked(Uint8List inner) =>
    w.questionRead(inner)?.request ?? w.fetchRead(inner)?.request;
