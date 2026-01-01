/// One link per counterpart (V4.2 §11.8.7, D-92 A): a link may stand under
/// several addresses of one node, and it changes under all of them at once.
///
/// The shell keys its maps by address and port (`shellWho`); a node under
/// two addresses — Wi-Fi and cable, IPv4 and IPv6, a workstation with a
/// bridge — was therefore two counterparts with two keys. Its counterpart
/// keeps ONE key for this node (it sees one sender address), so every
/// second handshake to the other address replaced that key, and for the
/// node that started it the answer came from the wrong address (S412 RCA
/// B-1, gui-34: 14 s in which neither side could open the other's packets).
///
/// The rules here, each named in §11.8.7:
///
/// * An address its list joins to a neighbour that holds a link is asked
///   under that link (`shell_asked.dart`); only a packet from it under that
///   link puts the link there ([roamReceive]), never the unsigned list.
/// * The answer to a handshake is bound to that handshake (§4.2: both
///   Elligator shares are its additional data, `shell_start.dart`), not to
///   an address: arriving from another address under the same port it is
///   the answer all the same ([answerElsewhere]), and the link stands under
///   both.
/// * A new key for one address of a counterpart is the new key for every
///   address holding the same link ([linkPut]); a link that expires,
///   expires under all of them ([linkDrop]).
///
/// **What it costs, named.** No packet, no clock, nothing on the wire. A
/// packet that opens under no link and answers no start at its own address
/// is tried against the running starts under the same port at OTHER
/// addresses — one X25519 and one AES-GCM verification each (the ML-KEM
/// decapsulation runs only once that verification held), well under a
/// millisecond; without a running start under that port, nothing. A forger
/// gains nothing by it: without the Elligator share of the start nothing
/// opens.
///
/// **The bound** stays the one of `capLinks`: at most [kLinksAtMost]
/// entries, so at most that many links; a link under two addresses takes
/// two of them.
///
/// Separate from `shell.dart`, which is at the line budget of 400
/// (mycelium/README.md rule 2).
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/shell_key_history.dart' show KeyHistory;
import 'package:mycelium/shell_link.dart';
import 'package:mycelium/shell_replaced.dart' show DroppedForRenewal, keepAside, keepReplaced;
import 'package:mycelium/shell_roam.dart' show roamThisCall;
import 'package:mycelium/shell_start.dart' show Start, complete, smaller, unpack;

/// The other addresses the neighbour list holds for the node at [a]:[port]
/// (§11.8: "a neighbour is a node, not an address"); empty if none.
typedef SameNode = List<(InternetAddress, int)> Function(
    InternetAddress a, int port);

/// §11.8.7 "Whether the COUNTERPART of a link lives is judged only by what
/// arrives from it" (S469 K-2): whether another address of the node
/// ([others]) holds a link that is not [silent]. Then the silent link of one
/// address is no reason for a handshake. Until S469 each address was judged
/// alone: a second key was agreed beside a living link, and packets under
/// the first were lost (19.12.2026, two nodes with both logs).
bool nodeLives(Map<String, Link> links, Iterable<String> others,
        bool Function(Link) silent) =>
    others.any((o) => switch (links[o]) { final l? => !silent(l), _ => false });

/// The addresses of one [node] that hold a link older than its newest one,
/// each handed to [ask] with that newest link (S469 K-5, `node_one_link.dart`).
/// Changes nothing: only a packet from there under that link does
/// ([roamReceive]), never the list alone — it is unsigned.
void olderLinks(Map<String, Link> links, Iterable<(InternetAddress, int)> node,
    void Function(Link newest, InternetAddress a, int port) ask) {
  Link? newest;
  for (final (a, p) in node) {
    final l = links[shellWho(a, p)];
    if (l != null && (newest == null || l.born > newest.born)) newest = l;
  }
  if (newest == null) return;
  for (final (a, p) in node) {
    final l = links[shellWho(a, p)];
    if (l != null && !identical(l, newest)) ask(newest, a, p);
  }
}

/// Before a request would renew the link of [w]: whether another address of
/// the node ([others]) holds a link of its own that is not [silent]. Then
/// [w]'s link is not renewed, and the request goes out under it: the list
/// alone puts no other link there (§11.8.7, D-218). `false`: [w]'s link is
/// the only one that lives.
bool nodeOther(Map<String, Link> links, String w, Iterable<String> others,
    bool Function(Link) silent) {
  final own = links[w];
  return others.any((o) => switch (links[o]) {
        final l? => !identical(l, own) && !silent(l),
        _ => false,
      });
}

/// Whether [a] and [b] (`shellWho` form) stand under ONE link (D-92, §11.8.4,
/// S425 D73B-2): an answer from [b] to a request sent to [a] is then [a]'s
/// answer — RFC 9000 §8.2.3 (§11.8.6 "as QUIC does it"): a response on any
/// path validates the path the challenge went on. A multi-homed counterpart
/// answers from the address its routing picks, not the one it was asked at.
bool oneLink(Map<String, Link> links, String a, String b) {
  final l = links[a];
  return l != null && identical(l, links[b]);
}

/// The test the layers above the shell use (`Shell.sameCounterpart`); without
/// a shell (probes on the raw wire) they keep the strict address comparison.
typedef SameCounterpart = bool Function(
    InternetAddress a, int ap, InternetAddress b, int bp);

/// [asked] when [from] is it or stands under its link ([same]), else `null`.
(InternetAddress, int)? askedOf(SameCounterpart? same,
        (InternetAddress, int) asked, InternetAddress from, int fromPort) =>
    (asked.$1.address == from.address && asked.$2 == fromPort) ||
            (same?.call(asked.$1, asked.$2, from, fromPort) ?? false)
        ? asked
        : null;

/// The one of [asked] an answer from [from] belongs to (D73B-2, §11.8.4):
/// [from] itself when it was asked, else an asked address under the same
/// link ([same]), else [from] unchanged. For layers that key by
/// [CardAddress] (the durable-object class).
CardAddress askedCard(
    SameCounterpart? same, List<CardAddress> asked, CardAddress from) {
  String key(CardAddress c) =>
      '${InternetAddress.fromRawAddress(c.address).address}:${c.port}';
  if (asked.any((a) => key(a) == key(from))) return from;
  final f = InternetAddress.fromRawAddress(from.address);
  for (final a in asked) {
    final x = (InternetAddress.fromRawAddress(a.address), a.port);
    if (askedOf(same, x, f, from.port) != null) return a;
  }
  return from;
}

/// [n] stands under [w] and under every address that held [w]'s link.
/// [replaced] (tracing only, S426 AVM-M1) is told the link that gave way
/// and the addresses it stood under.
void linkPut(Map<String, Link> links, String w, Link n,
    [void Function(Link old, List<String> at)? replaced]) {
  final old = links[w];
  if (old != null && !identical(old, n)) {
    final at = <String>[];
    for (final e in links.entries.toList()) {
      if (identical(e.value, old)) {
        links[e.key] = n;
        at.add(e.key);
      }
    }
    replaced?.call(old, at);
  }
  links[w] = n;
}

/// The link [n] a handshake set up: [linkPut] under [w] and, when it is
/// another key, under [also] (the address the handshake went to). Out of
/// `shell.dart` for the line budget. §11.8.7 "The replaced key still opens"
/// (D-163): [n] keeps the receive key of a link it replaced here, or of the
/// link a renewal dropped before the handshake ([renewal]) — one of them
/// (`shell_replaced.dart`). Only here: [roamReceive] joins addresses, it
/// replaces no link by a handshake and keeps the older one aside instead.
void linkPutAlso(Map<String, Link> links, String w, String? also, Link n,
    DroppedForRenewal renewal,
    [void Function(Link old, List<String> at)? replaced]) {
  void gave(Link old, List<String> at) {
    keepReplaced(n, old.receiveKey, old.heard);
    replaced?.call(old, at);
  }
  linkPut(links, w, n, gave);
  if (also != null && also != w) linkPut(links, also, n, gave);
  renewal.handOver(links, n, w, also);
}

/// [l] leaves every address it stands under; [gone] is told each.
void linkDrop(Map<String, Link> links, Link l, void Function(String) gone) {
  for (final e in links.entries.toList()) {
    if (!identical(e.value, l)) continue;
    links.remove(e.key);
    gone(e.key);
  }
}

/// A packet from [w] opened under the link of [moved], not under [w]'s own
/// key [l] (none, or one that opened nothing). When [w] holds that link now,
/// [read] reads the packet under it.
///
/// * [w] and [moved] are one node by the list ([same]), and [w] holds a link
///   or was [asked] under [moved]'s: this packet is the proof of §11.8.7, and
///   [w] takes that link (D-92 A.3, D-218).
/// * Otherwise — no key at [w], or a key that is not that node's by the
///   list — the path request decides (§11.8.6 "a packet opens under a link
///   and comes from an address that is not a confirmed address of that
///   counterpart"): [move] (`Shell.onMoved`) may lend [moved]'s link to [w]
///   for it, so the standing key gives way meanwhile; when no request was
///   started, it gives way only while [read] runs ([roamThisCall], S473
///   ZA-2). Never a silent drop (S412 E2E run 8,
///   `smoke_media_seed_kept_run`: a counterpart restarted under the same
///   port, its second address a neighbour of its own — four packets gone).
///
/// In both cases [l] is kept aside where it gave way ([keepAside]; S473
/// ZA-1): the counterpart asks under the newer link, but goes on sealing
/// under [l] until it has the answer (§11.8.7) — until S473 what it sent in
/// that round trip was lost.
///
/// The price (rule 5): at most the one request of §11.8.6 per address and
/// edge (`node_roam.dart`); nothing periodic. A packet of a third node
/// replayed with [w] as its sender changes nothing for [w]'s owner while the
/// request runs, and [l] stands again once it fails (`roamUnlend`). Where
/// the list joins both addresses no request runs: two such packets end [l].
void roamReceive(Map<String, Link> links, String w, String moved, Link? l,
    Iterable<String> same, void Function()? move, void Function() read, {bool asked = false}) {
  final joined = (asked || l != null) && same.contains(moved);
  var at = [w];
  if (joined) {
    linkPut(links, w, links[moved]!, (_, a) => at = a);
  } else {
    if (move == null) return;
    if (l != null) links.remove(w);
    move();
    if (!links.containsKey(w)) return roamThisCall(links, w, moved, l, read);
  }
  final n = links[w]!;
  read(); // first: the packet that brought [n] does not end the older key
  if (l != null) keepAside(links, n, l, at, asked: !joined);
}

/// A packet [p] from [w] opened under the link of [moved], but [w] holds a
/// NEWER link [l] (S469 K-4): the counterpart sealed it before it took the
/// answer to its handshake. The newer link stays — until S469 [roamReceive]
/// put the older one back, and what came next under the key just agreed was
/// unreadable. The packet is read ([up]; [trace] one line) and, like one
/// under a replaced key, renews nothing and moves no address (§11.8.7).
///
/// Where the list joins both addresses ([same]), [l] remembers the older
/// link and takes its place with the first packet under [l] ([heardUnder]):
/// not before, because only that packet shows that the counterpart holds it
/// — a forged flight 1 from [w] would else cost every address its link.
/// Only while nothing opened under [l] yet: later the counterpart seals under
/// [l] at [w], and the packet is its one question of §11.8.7 (S469 K-5) —
/// it takes the OTHER link for the newer one. That happens when the two
/// handshakes ran at once ([handshakesCrossed]); both ends then took their
/// own link for both addresses, and each dropped the one the other used
/// (S469 RCA24). Now [goesFirst] decides, alike at both ends: the winner is
/// put under both addresses by [roamReceive], the loser's question is read.
///
/// `false` — [l] is none, older, [silent] (the counterpart may never have
/// got it), or the loser of crossed handshakes: [roamReceive] decides.
bool readOlder(Map<String, Link> links, String w, String moved, Link? l,
    Iterable<String> same, bool Function(Link) silent, Uint8List p,
    void Function(Uint8List) up, void Function(String)? trace) {
  final o = links[moved]!;
  if (l == null || l.born < o.born || silent(l)) return false;
  final c = unpack(p, o.receiveKey);
  if (c == null) return false;
  if (same.contains(moved)) {
    final crossed = handshakesCrossed(links, l, o);
    if (!l.opened && !crossed) l.older[moved] = o;
    if (l.opened && crossed && goesFirst(o, l)) {
      trace?.call('TRACE shell packet from $w opened under the link of $moved: both handshakes '
          'ran at once, that link is taken for both addresses (§11.8.7)');
      return false;
    }
  }
  trace?.call('TRACE shell packet from $w opened under the older link of $moved '
      '(read and handed up; the newer link stays, §11.8.7)');
  if (c.isNotEmpty) up(c);
  return true;
}

/// Whether [o] was set up while this node's own handshake for the newer link
/// [l] ran: the counterpart may have agreed them in the other order.
bool handshakesCrossed(Map<String, Link> links, Link l, Link o) =>
    o.beside.any((a) => identical(links[a], l));

/// Which of two crossed links both ends keep: the one with the smaller key —
/// the two keys of a link are the same pair at both ends, only swapped. As
/// the smaller share decides two handshakes on ONE address (`Shell._answer`).
bool goesFirst(Link a, Link b) {
  Uint8List low(Link x) => smaller(x.sendKey, x.receiveKey) ? x.sendKey : x.receiveKey;
  return smaller(low(a), low(b));
}

/// A packet opened under [l] at its own address [w], at [now]: the
/// counterpart lives and holds [l]. The replaced key ends (§11.8.7), and [l]
/// takes the place of the older links its counterpart still used
/// ([readOlder]). A link kept aside ends at [w] alone, and not while the path
/// request runs: until its answer such a packet may be a replay (§11.8.6).
void heardUnder(Map<String, Link> links, Link l, String w, DateTime now) {
  l.heard = l.last = now;
  l.opened = true;
  l.companionSpent = false; // a new silence starts ([kCompanionAfter])
  l.replaced = null;
  if (l.aside[w]?.asked == false) l.aside.remove(w);
  if (l.older.isEmpty) return;
  for (final e in l.older.entries.toList()) {
    if (identical(links[e.key], e.value)) linkPut(links, e.key, l);
  }
  l.older.clear();
}

/// The start (its `shellWho` key) at ANOTHER address than [w] under the
/// same [port] that [p] answers, with the link key — or `null`.
(String, Uint8List)? answerElsewhere(
    Map<String, Start> running, Uint8List p, String w, int port) {
  final tail = ':$port';
  for (final e in running.entries.toList()) {
    if (e.key == w || !e.key.endsWith(tail)) continue;
    final k = complete(e.value, p);
    if (k != null) return (e.key, k);
  }
  return null;
}

/// S425 N5-1 (73.W2) trace, used only with tracing on: "opens under no link"
/// for an address at most once per [every], with the number of such packets
/// since its last line — the once-per-life mark was blind for a sender port
/// that had been heard hours earlier. At most 64 addresses.
class UnopenedTrace {
  UnopenedTrace(this._now, [this.every = const Duration(seconds: 30)])
      : keys = KeyHistory(_now);
  final DateTime Function() _now;
  final Duration every;
  final Map<String, (DateTime, int)> _seen = {};

  /// The replaced and dropped keys (S426 AVM-M1, `shell_key_history.dart`).
  final KeyHistory keys;

  /// The line for a packet from [w], or null while [every] has not passed.
  String? note(String w, int held) {
    final now = _now();
    final s = _seen[w];
    if (s != null && now.difference(s.$1) < every) {
      _seen[w] = (s.$1, s.$2 + 1);
      return null;
    }
    if (s == null && _seen.length >= 64) _seen.remove(_seen.keys.first);
    _seen[w] = (now, 0);
    return 'TRACE shell packet from $w opens under no link ($held held)'
        '${s == null ? '' : ', ${s.$2} more since the last line'}';
  }

  /// S469 ZG-2 measurement (`S469-RCA-ZWEITGERAET.md` ZG-2): what the shell
  /// decided for a packet from [w] that opened under no link — answered, or
  /// not and why — ONCE per address and outcome (at most 256 pairs, the
  /// oldest goes): a stranger's first packets are named, a node in idle
  /// writes nothing new. Not per datagram (owner decision S406 "A").
  void decided(String w, String what, void Function(String) report) {
    if (!_decided.add('$w|$what')) return;
    if (_decided.length > 256) _decided.remove(_decided.first);
    report('TRACE shell packet from $w that opened under no link: $what');
  }

  final Set<String> _decided = {};
}
