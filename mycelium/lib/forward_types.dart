/// The names a forwarder is wired with — where a packet goes, the address of
/// a neighbour, the step for a `0x22`, the start values of the hop count and
/// the error (V4.2 §8.1; table in `forward.dart`). Separate from
/// `forward.dart` for the line budget (mycelium/README.md rule 2, S449);
/// `forward.dart` exports them, so every caller keeps its import.
library;

import 'dart:io';
import 'dart:typed_data';

/// Where a packet goes — fits directly onto `Splitter.send`.
typedef Send = void Function(Uint8List packet, InternetAddress target, int targetPort);

/// Network address of a neighbour or device.
typedef NeighbourTarget = ({InternetAddress address, int port});

/// Where the inner packet of a `0x22` goes: to [target] as it is, or —
/// [detour] — wrapped again as a `0x22` with hop count − 1 (§8.1, V5).
typedef NextStep = ({NeighbourTarget target, bool detour});

/// Start value of the hop count for `0x20` and `0x22`.
const int kStartHopCount = 3;

/// Start value of the hop count for `0x23` — reaches every node in two
/// hops (§8.1, around 1,000 packets at 32 neighbours).
const int kStartHopCountSearch = 2;

class ForwardError implements Exception {
  final String reason;
  ForwardError(this.reason);
  @override
  String toString() => 'WeiterreichenFehler: $reason';
}
