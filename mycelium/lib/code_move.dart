/// The fixed neighbour moves a device's code-table entry (V4.2 §8.1
/// "Safety net: the neighbour reports a move", §11.8.9; S407 C-13).
///
/// A keep-alive or a registration of a registered device that arrives from
/// another address than the device's entry IN THAT FAMILY holds
/// ([CodeTable.holds]) is treated as §11.8.6 says: ONE request to that
/// address — the address question `0x40`, repeated as §11.3a says, shared
/// with the return-and-move rule of `node_roam.dart` — and only on its answer
/// does the entry move ([CodeTable.moveConfirmed]). Until then step 3 keeps
/// forwarding to the old entry. A keep-alive or registration replayed from a
/// third address brings no answer there and moves nothing — path validation
/// as QUIC does it (RFC 9000 §8.2).
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/node.dart';
import 'package:mycelium/node_roam.dart';

/// [device] showed up at [a]:[p] (keep-alive or registration). If that is
/// not its entry in that family, one path request goes out; [answered] runs
/// only once [a]:[p] answered it — without one, the entry follows as after
/// a registration (`node_codes.dart`).
void codeMoveAsk(Node k, Uint8List device, InternetAddress a, int p,
    {void Function()? answered}) {
  final table = k.codeRoute.table;
  if (table.holds(device, a, p)) return;
  answered ??= () => table.moveConfirmed(device, a, p, registration: true);
  final who = device
      .take(4)
      .map((x) => x.toRadixString(16).padLeft(2, '0'))
      .join();
  k.report('Device $who seen at ${a.address}:$p, not its entry in that family '
      '— path request before the entry moves (§11.8.9)');
  final key = '${a.address}:$p';
  final open = _openOf(k).putIfAbsent(key, () => _Open(who));
  unawaited(nodePathAnswered(k, a, p).then((ok) {
    if (ok) answered!();
    // The first answer of the question settles what was held for it.
    if (_openOf(k)[key] != open) return;
    _openOf(k).remove(key);
    final held = open.held;
    if (held == null) return;
    ok ? held.run() : held.drop();
  }));
}

/// The one `0x48` held for a device while the path request to its sender is
/// open (S448 FE-P2-4): [run] once the answer moved the entry, [drop] when
/// the question ended without one.
typedef HeldAsk = ({void Function() run, void Function() drop});

class _Open {
  final String device;
  HeldAsk? held;
  _Open(this.device);
}

final Expando<Map<String, _Open>> _open = Expando();

Map<String, _Open> _openOf(Node k) => _open[k] ??= {};

/// A `0x48` came from [a]:[p], which no entry holds. If the one path request
/// to that address is open, the `0x48` is held — one per device, the
/// youngest — and `true`; the registration was acknowledged (`0x25`) before
/// the entry follows (§11.8.6: the packet is handled, nothing is adopted
/// until the answer). `false`: nothing is open for that address.
bool codeMoveHold(Node k, InternetAddress a, int p, HeldAsk ask) {
  final open = _openOf(k)['${a.address}:$p'];
  if (open == null) return false;
  for (final o in _openOf(k).values) {
    if (o.device == open.device && o.held != null) {
      o.held!.drop();
      o.held = null;
    }
  }
  open.held = ask;
  return true;
}
