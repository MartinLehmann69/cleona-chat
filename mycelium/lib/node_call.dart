import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/card.dart' show CardAddress, CardAddressType;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_helpers.dart'
    show hexFrom, shortFrom, ownTarget, roll;
import 'package:mycelium/neighbourhood.dart' show Neighbourhood;
import 'package:mycelium/neighbour_found_by.dart';
export 'package:mycelium/neighbour_found_by.dart' show NeighbourSource;
import 'package:mycelium/neighbours.dart' as nb;
import 'package:mycelium/node_enrolment.dart' show NodeEnrolment;
import 'package:mycelium/node_roam.dart' show nodeAskOverCap;
import 'package:mycelium/own_former.dart' show ownFormer;

/// Open the call in the segment and carry its finds into the node.
///
/// Its own file, because `node.dart` is at the line budget and because the
/// cut holds: here is HOW a neighbour is found, over there, what
/// the node does with it. A free function instead of an `extension`,
/// because it runs BEFORE the finished node — while `Node.start`
/// is still building.
///
/// It gets by with the public side of [Node]:
/// [Node.neighbourhood], [Node.coverStream], [Node.identities],
/// [Node.foundNeighbours].
///
/// **At start, the call is made ONCE** (G1, S385). Until then `call()`
/// had only the ladder as caller: two freshly started nodes without remembered
/// neighbours, both sending nothing, never found each other. §11.8 requires all
/// sources at start simultaneously. Afterwards there is silence — no clock.
Future<nb.Neighbours> neighbourSearchOpen(
  Node k, {
  required int dataPort,
  required void Function(String) report,
  void Function(InternetAddress address, int port)? onNewNeighbours,
}) async {
  // Call D (S385): a NODE identifier, rolled anew each start, with no relation to
  // any identity. Until here the identifier of the
  // first identity stood in the call — every device in the segment saw with every call
  // which identity runs under which IP, and whoever had the card
  // could compute it.
  final own = hexFrom(k.nodeIdentifier);
  void find(String identifier, InternetAddress address, int port, bool answer) {
    if (identifier == own) return; // one's own call
    if (!neighbourFound(k, identifier, address, port, answer: answer)) return;
    report('Neighbour found: ${shortFrom(identifier)} at '
        '${address.address}:$port');
    onNewNeighbours?.call(address, port);
  }

  final n = await nb.Neighbours.open(
    own,
    (identifier, address, port) => find(identifier, address, port, false),
    onAnswer: (identifier, address, port) => find(identifier, address, port, true),
    // THE DATA PORT, not the call port: the answer comes from the
    // listening post on 41341, whose sender port accepts nothing
    // (measured 14.09.2026, S384).
    dataPort: dataPort,
    report: report,
    // Call D: a search call is answered only by whoever HOLDS the identifier — with
    // the Ed25519 signature of this identity (S388, proposal C).
    sign: (identifier, data) {
      for (final i in k.identities) {
        // D-40: a held identity answers nothing in its name.
        if (i.identifierHex == identifier && !k.postHeld(i)) {
          return i.postBox.signEd25519(data);
        }
      }
      return null;
    },
    onFind: (identifier, address, port, data, signature) =>
        _onFind[k]?.call(
            identifier,
            CardAddress(Uint8List.fromList(address.rawAddress), port),
            data,
            signature) ==
        true,
  );
  _search[k] = n;
  return n..call();
}

/// A find of the neighbour call (§7.2) at [address]:[port], naming the node
/// identifier [identifier]: [answer] when it answered this node's own call,
/// otherwise a foreign call. `true` if the address is NEW in the list.
///
/// S391/W8: a foreign call is a HINT, the answer to one's own call a
/// CONFIRMATION — it answered a packet of this node that expected an answer
/// (§11.8.4 "the answer to the neighbour call").
bool neighbourFound(
    Node k, String identifier, InternetAddress address, int port,
    {required bool answer}) {
  // `neighbourAdd` reports only a NEW one as new — the edge must
  // not fire on every answer. An answer to the own call is a stamp
  // (§11.8.4), dated now, and the address's own answer: it returns a
  // removed address (§11.8.6). A foreign call is a hint that carries no
  // time and does not (S407-LB-P7, C-8).
  final fresh = neighbourAdd(k, address.rawAddress, port,
      confirmedAt: answer ? DateTime.now() : null,
      ownAnswer: answer,
      source: NeighbourSource.localSegment);
  // B1 (S388): whoever names its node identifier IN AN ANSWER counts ONCE
  // under each of its addresses (`readiness.dart`). One's own address is
  // neither entered nor confirmed. A foreign call teaches the readiness
  // nothing — neither a stamp nor the identifier (S407-LB-P5, C-5): §11.8
  // groups addresses by "the same node identifier in answers to this
  // node's requests", and §11.8.6 lets a new identifier withdraw the old
  // one's addresses only through an answer; until S407 a forgeable call
  // took answering addresses out of the count.
  if (answer && !_ownTarget(k, address, port)) {
    k.readiness.nodeLearn(address, port, identifier);
    // §11.8.6: its own answer lifts the removal — also where the list was full
    // and [neighbourAdd] took no hint in (S477 F1).
    k.readiness.dropped.forget(address, port);
  }
  return fresh;
}

/// Enters [ip]:[port] as a HINT (without stamp, `neighbourhood.dart`)
/// and passes the list on to the cover stream. `true` if it was NEW. One's
/// own address (loopback or own interface, own port)
/// is never entered — a card or an external entry may
/// name it.
///
/// The entry path for sources 2–4 (§11.8): the call, the addresses of a
/// card and the external entries all go through here. **Source 1 bypasses
/// this** (`Neighbourhood.outMemory`) — that is why the
/// check whether an address can be a neighbour at all sits one level
/// lower in [Neighbourhood.possible] and not here.
///
/// S389: card (source 3) and relay entry (source 4) are bytes from a
/// foreign hand. A broadcast or group target in them was until here
/// remembered, saved and loaded again at the next start; the first
/// throw at a broadcast without permission closes the wire forever, in
/// both directions (`wire_target.dart`). A port 0 even threw out of the
/// constructor of `Neighbour` — in the middle of the join.
///
/// S406 (§5.5, §11.8, §11.9, D-9): [confirmedAt] is when the hint's source
/// last confirmed the address — the creation of an external record, the age
/// of a board or cover entry, or now for the answer to the own neighbour
/// call (a stamp, §11.8.4). An address this node removed because its request
/// and repeats stayed unanswered (§11.3a) is admitted again until the next
/// network change only with its OWN answer ([ownAnswer]: the answer to this
/// node's neighbour call; the answer to the one `0x40` request of §11.8.6
/// returns it through `Readiness.returned`). A confirmation by another node
/// — a board, an address entry in cover, an external record — is no answer
/// of the address to this node, however new it is: §11.8.4 "a stamp says
/// that **this** node reaches the neighbour" (S462 VR-2, owner E-3 F-5 a:
/// such a confirmation re-admitted, in idle, an address this node cannot
/// reach, every few minutes — removal, refill, admission, edge "new
/// neighbour", failure, removal; D-9). A hint WITHOUT [confirmedAt] — the
/// address in an invitation, a foreign call — does not bring it back either
/// (S407-LB-P7, C-8). [confirmedAt] then only says in the log why.
bool neighbourAdd(Node k, List<int> ip, int port,
    {DateTime? confirmedAt, bool ownAnswer = false, NeighbourSource? source}) {
  // S390: here stood `ip.length != 4` — „only IPv4 is remembered". That was
  // the SECOND door next to `Neighbourhood.possible`, and it leads the
  // sources 2 (call), 3 (card, via `Host.neighbourRemember`) and 4
  // (relay entry, `host_outside.dart`). Without it the fallen
  // bolt one level lower would have remained without effect: only source 1
  // (`outMemory`, which bypasses this) would have carried IPv6.
  // The same question is checked as there — a length the card
  // knows; anything else would make `fromRawAddress` throw right below.
  if (CardAddressType.fromLength(ip.length) == null) return false;
  final a = InternetAddress.fromRawAddress(Uint8List.fromList(ip));
  // S394 diagnosis: the neighbourhood stayed at 2 although source 4 read 12
  // addresses — nothing said which door each address met.
  if (_ownTarget(k, a, port)) {
    k.report('Neighbour hint ${a.address}:$port not admitted — own address');
    return false;
  }
  if (ownFormer(k, CardAddress(Uint8List.fromList(a.rawAddress), port))) {
    k.report('Neighbour hint ${a.address}:$port not admitted — a former own '
        'address of this run');
    return false;
  }
  final known = k.neighbourhood.holding(a, port) != null;
  final dropped = k.readiness.dropped;
  final removedAt = dropped.removedAt(a, port);
  if (!known && removedAt != null && !ownAnswer) {
    k.report('Neighbour hint ${a.address}:$port not admitted — removed after '
        'its request and repeats stayed unanswered (§11.3a) at '
        '${removedAt.toIso8601String()}, the hint '
        '${confirmedAt == null ? "carries no time" : dropped.stale(a, port, confirmedAt) ? "is not newer" : "is no answer of its own — confirmed by another node"}'
        ' (§11.8.6)');
    return false;
  }
  final fresh = k.neighbourhood.remember(a, port);
  // §11.8.3: over a full list a hint is asked once, else it never gets in.
  final overCap = !fresh && !known && k.speaks(a) && Neighbourhood.possible(a, port);
  if (overCap) nodeAskOverCap(k, a, port);
  if (overCap && source != null) k.neighbourhood.noteNamedBy(a, port, source);
  if (fresh) dropped.forget(a, port);
  if (fresh && source != null) {
    k.neighbourhood.noteFoundBy(k.neighbourhood.holding(a, port)!, source);
  }
  // S394 V1 (§11.1): a hint in an address family without socket is neither
  // stored nor tried — measured 24.09.2026, a test node without IPv6 admitted
  // IPv6 hints and tried them.
  k.report('Neighbour hint ${a.address}:$port '
      '${fresh ? "admitted" : known ? "already known" : !k.speaks(a) ? "not admitted — no socket for its address family (§11.1)" : Neighbourhood.possible(a, port) ? "fell over the cap" : "not admitted — impossible target"}'
      ' (list ${k.neighbourhood.all.length})');
  k.coverStream.neighboursSet(
      k.foundNeighbours.map((n) => (n.address, n.port)).toList());
  return fresh;
}

/// One's own address (B22-2, S407-LB-P5: the confirmed public address was
/// admitted as a neighbour; a packet to it never arrives, B-19) — the one
/// rule of `ownTarget` (`node_helpers.dart`, INTEGRATION3 N-1).
bool _ownTarget(Node k, InternetAddress a, int port) =>
    ownTarget(k, CardAddress(Uint8List.fromList(a.rawAddress), port));

/// The neighbour search of a node and the receiver of its finds — next to
/// the node instead of in it: `node.dart` is at the line budget.
final Expando<nb.Neighbours> _search = Expando<nb.Neighbours>('search');
final Expando<FindAccept> _onFind = Expando<FindAccept>('onFind');
final Expando<Uint8List> _nodeIdentifier = Expando<Uint8List>('nodeIdentifier');

/// Accepts a find: identifier (hex), data address of the holder, the data
/// that the searched identity must have signed, and the signature from
/// the packet. `true` only if the signature held and the route is set.
typedef FindAccept = bool Function(
    String identifier, CardAddress where, Uint8List data, Uint8List signature);

/// Search call and find at the node (call D, S385).
extension NodeCall on Node {
  /// The node identifier (16 B, new each start, without identity relation, call D).
  /// It stands in the neighbour call and since S388 (B1) in the answers of a
  /// holder (`0x31`, `0x35`), so that a node under two addresses counts
  /// once. Here instead of in `node.dart`, which is at the line budget.
  Uint8List get nodeIdentifier => _nodeIdentifier[this] ??= roll(16);

  /// Searches the identity with [identifier] (32 B) in the segment — only to be called
  /// when a sending to it has no route. See `Neighbours.search`.
  void search(Uint8List identifier) => _search[this]?.search(hexFrom(identifier));

  /// One call series in the segment — for the network change (§11.8: „the neighbour
  /// call is repeated once"). If one is already running, the call does nothing. The
  /// Future ends with the series (`Neighbours.call`).
  Future<void> call() {
    // S394 diagnosis: whether the call went out at a network change, and
    // what it found, was not readable.
    final s = _search[this];
    if (s == null) {
      report('Neighbour call: no search socket — not called');
      return Future.value();
    }
    final started = DateTime.now();
    report('Neighbour call: started');
    return s.call().then((_) => report('Neighbour call: ended after '
        '${DateTime.now().difference(started).inMilliseconds} ms — '
        '${neighbourhood.all.length} neighbour(s)'));
  }

  /// The end of the running call series — the one at start or the one last
  /// triggered; immediately if none is running.
  Future<void> get callSeriesDone => _search[this]?.rowDone ?? Future.value();

  /// Who gets a find and CHECKS it — the host, whose mailboxes hold the
  /// keys of the contacts.
  FindAccept? get onFind => _onFind[this];
  set onFind(FindAccept? f) => _onFind[this] = f;
}
