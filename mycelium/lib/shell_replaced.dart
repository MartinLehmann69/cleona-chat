/// "The replaced key still opens" (V4.2 §11.8.7, D-163, S451 RBM-1).
///
/// When a handshake replaces the link of a counterpart, packets the
/// counterpart sealed before it switched are still on their way. Until S451
/// they met a key that stood no longer and were lost: parts 1–9 of a
/// 12-part transmission 57–61 ms after the replacement
/// (`berichte/S451-RCA-RBM-FDW1.md` RBM-1; the cases 1f.05 and AVM 35.05,
/// measured by `shell_key_history.dart`). So the receive key a handshake
/// replaced still opens packets from that counterpart until the first packet
/// arrives under the new one — as WireGuard keeps its previous key pair.
///
/// Two ways a handshake replaces a link, both covered:
/// * the link stands when the new one is set up ([linkPut] gives way —
///   whoever started the handshake): the new [Link] takes the key ([keepReplaced]);
/// * this node dropped the link for a renewal first (`Shell.renewIfSilent`,
///   the 120-s renewal of `Shell._send`), and the handshake that follows sets
///   up the new one: [DroppedForRenewal] holds the key under the addresses
///   the link stood under meanwhile and hands it to the new link
///   ([DroppedForRenewal.handOver]); a handshake that ends without a link
///   takes it along ([DroppedForRenewal.end]).
///
/// A packet that opens only under such a key is read and handed up, and
/// nothing more: it renews nothing (`Link.heard`, `last`, the companion stay
/// as they are), moves no address (no `Shell.onHeard`, no roaming,
/// `shell_roam.dart`), and it is no packet "it can open under no key" for
/// the re-admission of a restarted counterpart (`Shell._assemble`).
///
/// **Cost, named:** at most two AEAD checks more per packet that does not
/// open under the key that stands at its address; nothing on the wire, the
/// receiver only (4.2.8/4.2.9 unaffected). Memory only (§11.6): at most one
/// replaced key per link, at most [kLinksAtMost] dropped keys.
library;

import 'dart:typed_data';

import 'package:mycelium/shell_key_history.dart' show shellPart;
import 'package:mycelium/shell_link.dart';
import 'package:mycelium/shell_start.dart' show unpack;

/// [n] replaced a link whose receive key is [key], last heard [heard]. One
/// key per link: of two, the one heard last — the counterpart sent under it.
void keepReplaced(Link n, Uint8List key, DateTime heard) {
  final had = n.replaced;
  if (had == null || heard.isAfter(had.$2)) n.replaced = (key, heard);
}

/// Receive keys of links dropped for a renewal, by address (`shellWho`),
/// while the handshake that replaces them runs.
class DroppedForRenewal {
  final Map<String, (Uint8List, DateTime)> _at = {};

  /// The `gone` of `linkDrop` for [l] dropped for a renewal: [also] runs for
  /// each address, and [l]'s receive key is held under it.
  void Function(String) dropping(Link l, void Function(String) also) => (w) {
        also(w);
        _at.remove(w); // a map keeps insertion order: the first key is the oldest
        _at[w] = (l.receiveKey, l.heard);
        while (_at.length > kLinksAtMost) {
          _at.remove(_at.keys.first);
        }
      };

  /// The handshake under [w] (answered from [also]) set up [n]: [n] takes
  /// the key dropped there, and the key leaves every address it was held
  /// under.
  void handOver(Link n, String w, String? also) {
    final k = _at[w] ?? (also == null ? null : _at[also]);
    if (k == null) return;
    keepReplaced(n, k.$1, k.$2);
    _at.removeWhere((_, v) => identical(v.$1, k.$1));
  }

  /// The handshake under [w] ended without a link: the key goes with it.
  void end(String w) {
    final k = _at[w];
    if (k != null) _at.removeWhere((_, v) => identical(v.$1, k.$1));
  }

  void clear() => _at.clear();

  Uint8List? at(String w) => _at[w]?.$1;
}

/// [p] from [w] under the key the link [l] at [w] replaced, else under the
/// key a renewal dropped at [w] ([d]). If it opens, [up] gets the content —
/// cover (empty) goes nowhere (§5.1) — and [trace] one line. `true`: opened.
bool openReplaced(Link? l, DroppedForRenewal d, Uint8List p, String w,
    void Function(Uint8List) up, void Function(String)? trace) {
  for (final k in [l?.replaced?.$1, d.at(w)]) {
    final c = k == null ? null : unpack(p, k);
    if (c == null) continue;
    trace?.call('TRACE shell packet from $w opened under the replaced key '
        '(${shellPart(c)}; read and handed up, renews nothing, moves no address, §11.8.7)');
    if (c.isNotEmpty) up(c);
    return true;
  }
  return false;
}
