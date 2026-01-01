/// Which own transmissions are acknowledgements (V4.2 §9.2) — what the row
/// per next hop has to know to let a message go before them, and to let one
/// that already waits speak for the next one for the same message
/// (`split_flow.dart`, §20.2).
///
/// The packet gets its mark where it is made (`message.dart` for a `0x11`,
/// `node.dart` for an application that sends its own acknowledgement as a
/// message). On its way it is wrapped: as `0x20`/`0x22` on step 3, as `0x30`
/// and `0x26` on step 4. Nobody down there can look inside, so the mark
/// travels with the OBJECT: from the packet to the question `ended` of its
/// sending ([Shipment.ended] in `ladder.dart`), which every way hands on
/// unchanged, and from there to a deposit built for it. Where the object is
/// lost, the transmission waits like a message; nothing else changes.
library;

import 'dart:typed_data';

/// [answers]: which message, of whom, by which own identity; `null`: not
/// known here, then nothing is ever the same. [bytes]: the packet's length.
typedef _Mark = ({String? answers, int bytes});

final Expando<_Mark> _marks = Expando('acknowledgement');

/// Puts the mark on [packet] and returns it.
Uint8List acknowledgementMark(Uint8List packet, {String? answers}) {
  _marks[packet] = (answers: answers, bytes: packet.length);
  return packet;
}

/// [to] belongs to the same sending as [from]: it takes over the mark, if
/// there is one. Returns [to].
T acknowledgementCarry<T extends Object>(Object? from, T to) {
  final m = from == null ? null : _marks[from];
  if (m != null) _marks[to] = m;
  return to;
}

/// Whether [o] — a packet, or the question `ended` of a sending — has it.
bool isAcknowledgement(Object? o) => o != null && _marks[o] != null;

/// What two transmissions to one hop have in common when they carry an
/// acknowledgement for the same message to the same place: the message and
/// everything wrapped around the acknowledgement — code, onward addresses,
/// holder, deposit. The acknowledgement itself is sealed anew each time and
/// always stands last. `null`: [data] is none, or its message is unknown.
///
/// A new deposit has a new id (§8.2), so only its own repeat is the same.
String? sameAcknowledgement(Uint8List data, Object? ended) {
  final m = (ended == null ? null : _marks[ended]) ?? _marks[data];
  final answers = m?.answers;
  if (m == null || answers == null || m.bytes > data.length) return null;
  final around = Uint8List.sublistView(data, 0, data.length - m.bytes);
  return '$answers|${String.fromCharCodes(around)}';
}
