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
///   takes it along ([DroppedForRenewal.end]) — unless it was a request's
///   renewal that stayed unanswered while the counterpart sent under the
///   dropped key: then the dropped link stands again (D-201).
///
/// Without a handshake a link gives way when its address takes the link of
/// another address of the node (`roamReceive`, §11.8.6, §11.8.7 "its answer
/// puts that link under both"). The counterpart switches only with this
/// node's answer; until then it seals under the older link, which is
/// therefore kept aside at that address ([keepAside], [asideEnd]; S473 ZA-1).
///
/// A packet that opens only under such a key is read and handed up, and
/// nothing more: it renews nothing (`Link.heard`, `last`, the companion stay
/// as they are), moves no address (no `Shell.onHeard`, no roaming,
/// `shell_roam.dart`), and it is no packet "it can open under no key" for
/// the re-admission of a restarted counterpart (`Shell._assemble`).
///
/// **Cost, named:** per packet that does not open under the key that stands
/// at its address, at most six AEAD checks more: the replaced key, a link
/// kept aside there, a key dropped for a renewal, and the replaced key of
/// each other address of the same node (at most three). No packet of its
/// own and no format on the wire (4.2.8, 4.2.9 and 4.2.10 build and read
/// the same handshake and packets). Memory only (§11.6): at most one
/// replaced key per link, at most [kLinksAtMost] dropped keys, at most one
/// link aside per address.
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

/// [old] gave way to [n] at the addresses [at] without a handshake
/// (`roamReceive`): its key still opens packets from there (§11.8.6,
/// §11.8.7). [asked]: the path request runs, [asideEnd] ends it; else the
/// next packet under [n] from there ends the key (`heardUnder`).
///
/// Not [Link.replaced]: any packet under [n] ends that one, from whatever
/// address — the counterpart sends under [n] from its other address all the
/// time — and an unanswered path request needs [old] itself back.
void keepAside(Map<String, Link> links, Link n, Link old, List<String> at,
    {required bool asked}) {
  n.aside.removeWhere((a, _) => !identical(links[a], n)); // an address that left [n] keeps nothing
  for (final a in at) {
    old.aside.remove(a); // one per address, no chain
    if (identical(links[a], n)) n.aside[a] = (link: old, asked: asked);
  }
}

/// The path request to [to] ended (§11.8.6). [answered]: the counterpart is
/// there and switches now; the next packet under the link from there ends
/// the older key. Else the request "changes nothing": the older link stands
/// there again, whoever replayed the packet. `true`: a request was noted.
bool asideEnd(Map<String, Link> links, String to, {required bool answered}) {
  final n = links[to], x = n?.aside.remove(to);
  if (x == null) return false;
  if (answered || !x.asked) {
    n!.aside[to] = (link: x.link, asked: false);
  } else {
    links[to] = x.link;
  }
  return x.asked;
}

/// One link dropped for a renewal, held under each address it stood under.
class _Dropped {
  _Dropped(this.link, this.request) : heard = link.heard;
  final Link link;

  /// When [link] was last heard, at the drop.
  final DateTime heard;

  /// Dropped before the last repeat of a request (`Shell.renewIfSilent`,
  /// D-196), not after 120 s of silence.
  final bool request;

  /// The addresses [link] stood under.
  final Set<String> at = {};

  /// A packet opened under [link]'s receive key while a handshake to one of
  /// [at] ran or waited its turn: the counterpart lives (F-12 a, D-201).
  bool opened = false;
}

/// Receive keys of links dropped for a renewal, by address (`shellWho`),
/// while the handshake that replaces them runs.
///
/// §11.8.7 (N-3, D-201, S469 RCA31-1): when the handshake of a request's
/// renewal stays unanswered but a packet of the counterpart opened under the
/// dropped key while it ran, the counterpart lives — the dropped link stands
/// again ([end]) instead of ending. Until S470 it ended: on 20.12.2026 one
/// sender read fifteen such packets and then threw the link away, and the
/// counterpart's next packets started a fresh handshake. Unchanged: such a
/// packet renews nothing and moves no address; what waited for the handshake
/// drops, and whether the address failed is judged by §11.3a alone.
///
/// **Price, named (owner E-38):** the shell has no replay protection — an
/// old packet replayed at the right moment keeps a dead link until the next
/// renewal. A restarted counterpart cannot send under the old key and is
/// still noticed. Nothing on the wire; memory only, the dropped [Link]
/// instead of its key, at most [kLinksAtMost] addresses.
class DroppedForRenewal {
  DroppedForRenewal({bool Function(String w)? runs}) : _runs = runs ?? ((_) => false);

  /// Whether a handshake to the address runs or waits its turn (`OneStart.busy`).
  final bool Function(String) _runs;
  final Map<String, _Dropped> _at = {};

  /// The `gone` of `linkDrop` for [l] dropped for a renewal: [also] runs for
  /// each address, and [l]'s receive key is held under it. [request]: the
  /// renewal before the last repeat of a request — only that one may stand
  /// again ([end]).
  void Function(String) dropping(Link l, void Function(String) also, {bool request = false}) {
    final x = _Dropped(l, request);
    return (w) {
      also(w);
      _at.remove(w); // a map keeps insertion order: the first key is the oldest
      x.at.add(w);
      _at[w] = x;
      while (_at.length > kLinksAtMost) {
        _at.remove(_at.keys.first);
      }
    };
  }

  /// The entries that still hold [k]'s link, under any address.
  List<MapEntry<String, _Dropped>> _same(_Dropped k) =>
      [for (final e in _at.entries) if (identical(e.value.link, k.link)) e];

  /// A packet from [w] opened under the key dropped there ([openReplaced]).
  void heard(String w) {
    final k = _at[w];
    if (k == null || !k.request) return;
    final same = _same(k);
    if (!same.any((e) => _runs(e.key))) return; // only while the handshake runs (N-3)
    for (final e in same) {
      e.value.opened = true;
    }
  }

  /// The handshake under [w] (answered from [also]) set up [n]: [n] takes
  /// the key dropped there, and the key leaves every address it was held
  /// under. [n] stands under each of them in [links], as `linkPut` puts it
  /// under every address of a link that still stood (§11.8.7 "one link per
  /// counterpart") — else a packet from the second address met neither a
  /// link nor the replaced key (S469 R-4006, case 14). An address that holds
  /// another link by now keeps it.
  void handOver(Map<String, Link> links, Link n, String w, String? also) {
    final k = _at[w] ?? (also == null ? null : _at[also]);
    if (k == null) return;
    keepReplaced(n, k.link.receiveKey, k.heard);
    _at.removeWhere((a, v) {
      if (!identical(v.link, k.link)) return false;
      links.putIfAbsent(a, () => n);
      return true;
    });
  }

  /// The handshake under [w] ended without a link: the key goes with it —
  /// from [w] alone while a handshake to another address the link stood
  /// under still runs or waits its turn ([busy]), and then with that one.
  ///
  /// [links]: the handshake stayed unanswered (§11.3a), not proven to be
  /// this node. Then a link dropped for a request's renewal whose counterpart
  /// sent under it meanwhile ([heard]) stands again in [links] under each of
  /// its addresses that holds no other link by now, and [links] keeps its
  /// bound ([capLinks], [gone]); [report] gets one line. `true`: it stands.
  bool end(String w, bool Function(String) busy,
      {Map<String, Link>? links, void Function(String)? gone, void Function(String)? report}) {
    final k = _at.remove(w);
    if (k == null) return false;
    final rest = _same(k);
    if (rest.any((e) => busy(e.key))) return false;
    for (final e in rest) {
      _at.remove(e.key);
    }
    if (links == null || !k.request || !(k.opened || rest.any((e) => e.value.opened))) return false;
    for (final a in {w, ...k.at, for (final e in rest) e.key}) {
      links.putIfAbsent(a, () => k.link);
    }
    capLinks(links, gone ?? (_) {});
    report?.call('Shell: $w — a packet of the counterpart opened under the key dropped for this renewal '
        'while its handshake ran: the dropped link stands again (§11.8.7)');
    return true;
  }

  void clear() => _at.clear();

  Uint8List? at(String w) => _at[w]?.link.receiveKey;
}

/// [p] from [w] under the key the link [l] at [w] replaced, else under the
/// link kept aside there ([keepAside]), else under the key a renewal dropped
/// at [w] ([d]). If it opens, [up] gets the content —
/// cover (empty) goes nowhere (§5.1) — and [trace] one line. `true`: opened.
///
/// [others]: the links at the other addresses of the same node. §11.8.7 "the
/// receive key it replaced still opens packets from that COUNTERPART" — not
/// from one address of it: the counterpart may have sent under the replaced
/// key from its second address, where another link stands here (S469 RCA30-2).
bool openReplaced(Link? l, DroppedForRenewal d, Uint8List p, String w,
    void Function(Uint8List) up, void Function(String)? trace,
    [Iterable<Link?> others = const []]) {
  for (final k in [l?.replaced?.$1, l?.aside[w]?.link.receiveKey, d.at(w), for (final o in others) if (!identical(o, l)) o?.replaced?.$1]) {
    final c = k == null ? null : unpack(p, k);
    if (c == null) continue;
    if (identical(k, d.at(w))) d.heard(w); // keeps the dropped link if the renewal fails (D-201)
    trace?.call('TRACE shell packet from $w opened under the replaced key '
        '(${shellPart(c)}; read and handed up, renews nothing, moves no address, §11.8.7)');
    if (c.isNotEmpty) up(c);
    return true;
  }
  return false;
}
