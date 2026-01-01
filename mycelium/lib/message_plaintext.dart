import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/card.dart';
import 'package:mycelium/message.dart' show MessageError, kIdentifierLength;
import 'package:mycelium/neighbour_list.dart';

/// The sealed plaintext of every kind `message.dart` sends — message, pair
/// notice and acknowledgement (`0x11`), laid out in that file's header:
///
/// ```
/// identifier 8 ‖ fixed neighbours [‖ list stamp 4] [‖ prekey batch 1712]
///   [‖ renewal part 1 + 32] ‖ rest
/// ```
///
/// Writer and reader stand together so the layout has ONE place.

/// A read plaintext: the identifier, the fixed neighbours, whether the list
/// carried the S407 key bit, its list stamp (F10; `null`: none), the prekey
/// batch (U-0, §4.6; `null`: none), the renewal part (D-161; `null`: none),
/// the display mark of an acknowledgement (§9.2, §21.5.5; `true`: withheld,
/// `null`: no mark) and the rest.
typedef MessagePlaintext = ({
  Uint8List identifier,
  List<CardAddress> neighbours,
  bool keyed,
  int? stamp,
  Uint8List? batch,
  PairPart? part,
  bool? withheld,
  Uint8List rest
});

/// identifier ‖ [neighbours] ‖ [rest]. Whoever builds such a plaintext
/// outside `Messages` builds it here. [stamp]: the list stamp (§9.2, F10),
/// only to a reader that showed it reads one; [batch]: a prekey batch (§4.6),
/// only to a peer that showed it reads one-time prekeys; [part]: the renewal
/// part (§4.3), only in the signed form to a peer with the bit (D-161);
/// [withheld]: the display mark, only in an acknowledgement and only to a
/// peer that showed the bit for it (§9.2 "Within 4.2").
Uint8List messagePlaintext(
    Uint8List identifier, List<CardAddress> neighbours, List<int> rest,
    {bool keys = false, int? stamp, Uint8List? batch, PairPart? part, bool? withheld}) {
  final b = BytesBuilder()..add(identifier);
  neighbourListWrite(b, neighbourListClean(neighbours),
      withKeys: keys, stamp: stamp, batch: batch, part: part, withheld: withheld);
  return (b..add(rest)).toBytes();
}

/// Counterpart to [messagePlaintext] — copies, a view would keep the
/// unsealed buffer alive.
MessagePlaintext messagePlaintextRead(Uint8List plaintext) {
  var pos = 0;
  Uint8List read(int n) {
    if (pos + n > plaintext.length) {
      throw MessageError('plaintext too short (${plaintext.length} B)');
    }
    return Uint8List.sublistView(plaintext, pos, pos += n);
  }

  final identifier = Uint8List.fromList(read(kIdentifierLength));
  final ({
    List<CardAddress> list,
    bool keyed,
    int? stamp,
    Uint8List? batch,
    PairPart? part,
    bool? withheld
  }) l;
  try {
    l = neighbourListReadPart(read, 'fixed neighbours');
  } on CardFormatError catch (e) {
    throw MessageError('$e');
  }
  return (
    identifier: identifier,
    neighbours: l.list,
    keyed: l.keyed,
    stamp: l.stamp,
    batch: l.batch,
    part: l.part,
    withheld: l.withheld,
    rest: Uint8List.fromList(Uint8List.sublistView(plaintext, pos)),
  );
}

/// [kind] ‖ [rest] — the packet `message.dart` hands on.
Uint8List withKind(int kind, Uint8List rest) {
  final b = Uint8List(1 + rest.length);
  b[0] = kind;
  b.setRange(1, b.length, rest);
  return b;
}

/// The map key of an identifier.
String identifierKey(Uint8List k) => k.join(',');

/// The first three bytes of an identifier in hex, for the log.
String identifierShort(Uint8List k) =>
    k.take(3).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// [n] random bytes from [r] — a fresh identifier.
Uint8List identifierRoll(int n, Random r) {
  final b = Uint8List(n);
  for (var i = 0; i < n; i++) {
    b[i] = r.nextInt(256);
  }
  return b;
}
