/// Return and move: one rule (V4.2 §11.8.6; owner 14.10.2026).
///
/// A packet opens under a link (§11.8.7) and comes from an address that is
/// not a confirmed address of that counterpart — the address is removed or
/// silent ([Readiness.flagged]), or the counterpart moved there (the packet
/// opened under the link of ANOTHER address, `shell_roam.dart`). Then this
/// node sends that address ONE request: the address question `0x40` of §7.3,
/// repeated as §11.3a says. Only its answer confirms the address — it lifts
/// the removal, takes the address into the list as confirmed and makes the
/// neighbour answering again ([Readiness.returned]). Until the answer the
/// packet is handled as any packet, but it confirms, lifts and adopts
/// nothing. A replayed packet, or one whose sender cannot be reached there,
/// brings no answer and changes nothing — path validation as QUIC does it
/// (RFC 9000 §8.2) and §17.4 for calls.
///
/// At most one request per address and edge: an address whose request
/// stayed unanswered is not asked again before the next network change
/// ([Readiness.resets]). At most [kPathChecksAtMost] addresses are remembered.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart';
import 'package:mycelium/neighbourhood.dart' show Neighbourhood;
import 'package:mycelium/node.dart';
import 'package:mycelium/shell.dart';
import 'package:mycelium/trace.dart' show traceOn;
import 'package:mycelium/who_question.dart';

/// Addresses asked in this edge, at most (§20.2).
const int kPathChecksAtMost = 64;

/// Address → its one request in this edge; a request that stayed
/// unanswered stays here until the next network change.
final Expando<Map<String, Future<bool>>> _asked =
    Expando<Map<String, Future<bool>>>('path asked');
final Expando<int> _edge = Expando<int>('path edge');

/// A packet opened under the link of [a]:[p] itself (`Shell.onHeard`).
void nodeHeard(Node k, InternetAddress a, int p) {
  if (k.readiness.flagged(a, p)) _pathCheck(k, a, p);
}

/// A packet from [to]:[toPort] opened under the link of [old]:[oldPort]
/// (`Shell.onMoved`): its counterpart moved. [to] borrows that link at once,
/// so that the packet is read and answered (§11.8.6 "handled as any
/// packet"); the request decides whether it stays. A link [to] held before
/// still opens packets from there meanwhile: answered, it ends with the next
/// packet under the borrowed one; unanswered, it stands again (`roamUnlend`).
/// Asked in this edge already, [to] borrows nothing here: the shell lends it
/// the link for reading this one packet (`roamThisCall`).
void nodeMoved(Node k, Shell shell, InternetAddress old, int oldPort,
    InternetAddress to, int toPort) {
  if (_thisEdge(k).containsKey('${to.address}:$toPort')) { // asked in this edge: no second request
    if (traceOn) {
      k.report('TRACE roam: ${old.address}:$oldPort at ${to.address}:$toPort, not asked again in '
          'this edge — read, nothing adopted (§11.8.6)');
    }
    return;
  }
  if (!shell.roamValidate(to, toPort, old, oldPort)) return;
  // Into the neighbour list only what was a neighbour (§11.8.6 "the
  // neighbour's set"); another link keeps just its new address.
  // A request still out for [old]: it moved again before that answer came.
  final neighbour = k.neighbourhood.holding(old, oldPort) != null ||
      k.readiness.dropped.removedAt(old, oldPort) != null ||
      _thisEdge(k).containsKey('${old.address}:$oldPort');
  k.report('Roam: ${old.address}:$oldPort seen at ${to.address}:$toPort — '
      'path request');
  _pathCheck(k, to, toPort,
      adopt: neighbour,
      movedFrom: (old, oldPort),
      onFail: () => shell.roamEnd(to, toPort, old, oldPort),
      onAnswered: () => shell.roamEnd(to, toPort, old, oldPort, answered: true));
}

/// Whether [a]:[p] answers its one request of this edge (§11.8.6) — for
/// the code table, which moves a device's entry only on that answer
/// (§8.1, §11.8.9; `code_move.dart`). A request already out for the address
/// is joined, not repeated; one that stayed unanswered in this edge is
/// `false` at once. The answer adopts nothing into the neighbour list.
Future<bool> nodePathAnswered(Node k, InternetAddress a, int p) {
  final asked = _thisEdge(k);
  return asked['${a.address}:$p'] ?? _request(k, asked, a, p, adopt: false);
}

/// §11.8.3 "the neighbour whose newest stamp is oldest gives way to a fresher
/// one": a hint that fell over a full list carries no stamp, so it could
/// never become fresher — nothing of this node ever asked it, and the list
/// stayed shut while its entries were long gone (S424 NL-1, field VM .74).
/// It gets the one request of this edge (`0x40` beside "who are you", D-87,
/// repeated as §11.3a says); its answer stamps it and the oldest-stamped
/// unseated neighbour gives way (`Neighbourhood.confirm`). Silence removes
/// nothing: the hint is not in the list. Asked in the next microtask, so a
/// caller that confirms the address itself right after (the answer to the
/// own call, `neighbourFound`) sends nothing extra.
void nodeAskOverCap(Node k, InternetAddress a, int p) {
  scheduleMicrotask(() {
    if (k.neighbourhood.holding(a, p) != null) return;
    if (_pathCheck(k, a, p)) {
      k.report('Neighbour hint ${a.address}:$p — list full, asked once '
          '(§11.8.3)');
    }
  });
}

/// §11.8.5: a newly found address that no answer has stamped is tried at the
/// edge "new neighbour" — until its answer it counts for nothing (§8.1: no
/// hop, no seat). In the next microtask, as [nodeAskOverCap]: a caller that
/// confirms the address itself right after sends nothing extra.
void nodeAskFound(Node k, InternetAddress a, int p) {
  scheduleMicrotask(() {
    final n = k.neighbourhood.holding(a, p);
    if (n == null || !k.speaks(a)) return;
    if (n.addresses.any((x) => x.isAt(a, p) && x.confirmedEver)) return;
    _pathCheck(k, a, p);
  });
}

/// `false` if [a]:[p] was asked in this edge already.
bool _pathCheck(Node k, InternetAddress a, int p,
    {bool adopt = true,
    (InternetAddress, int)? movedFrom,
    void Function()? onFail,
    void Function()? onAnswered}) {
  final asked = _thisEdge(k);
  if (asked.containsKey('${a.address}:$p')) return false;
  unawaited(_request(k, asked, a, p,
      adopt: adopt, movedFrom: movedFrom, onFail: onFail, onAnswered: onAnswered));
  return true;
}

/// §11.8: "a packet under its link arrives from the second and is confirmed
/// there" — the address joins the neighbour of the old one, as [Readiness.
/// nodeLearn] does: joined first, then stamped, so the neighbour stays the
/// node it was — its id, its seat, its open place (§11.8 "a neighbour is a
/// node, not an address"). Stamped first, the confirmation made the address
/// a neighbour of its own, and the join kept that new id: a fixed neighbour
/// that moved counted as a new one (`host_network.dart`, `0x24`). The cap of
/// addresses never takes the new address (`keepFrom`): the newest address
/// never gives way. Without the old address in the list it simply returns.
void _moved(Node k, InternetAddress a, int p, InternetAddress old, int oldPort) {
  final n = k.neighbourhood;
  k.readiness.together(() {
    if (n.holding(old, oldPort) != null &&
        Neighbourhood.possible(a, p) &&
        n.speaks(a)) {
      n.ownAddresses(a, p, [
        CardAddress(Uint8List.fromList(a.rawAddress), p),
        CardAddress(Uint8List.fromList(old.rawAddress), oldPort),
      ], keepFrom: true);
    }
    k.readiness.returned(a, p); // stamps it — inside the old neighbour now
  });
}

Map<String, Future<bool>> _thisEdge(Node k) {
  if (_edge[k] != k.readiness.resets) {
    _edge[k] = k.readiness.resets;
    _asked[k]?.clear(); // a new edge: every address may be asked once again
  }
  return _asked[k] ??= {};
}

Future<bool> _request(
    Node k, Map<String, Future<bool>> asked, InternetAddress a, int p,
    {required bool adopt,
    (InternetAddress, int)? movedFrom,
    void Function()? onFail,
    void Function()? onAnswered}) {
  final key = '${a.address}:$p';
  if (adopt) k.who.ask(a, p); // beside the 0x40 (§11.8, D-87)
  late final Future<bool> f;
  f = k.outsideRoute.whatIsMyAddress(a, p).then((seen) {
    if (seen == null) {
      onFail?.call();
      k.report('Roam: $key did not answer its path request — nothing adopted');
      return false;
    }
    onAnswered?.call();
    if (identical(asked[key], f)) asked.remove(key);
    final memo = k.readiness.dropped.memo(key); // S451 OL-1: before `returned` forgets it
    if (adopt) {
      if (movedFrom case (final old, final oldPort)) {
        _moved(k, a, p, old, oldPort);
      } else {
        k.readiness.returned(a, p);
      }
    }
    k.report('Roam: $key answered — confirmed (§11.8.6), was in removal memory: $memo'
        '${adopt ? '' : ' (not adopted)'}');
    return true;
  });
  asked[key] = f;
  while (asked.length > kPathChecksAtMost) {
    asked.remove(asked.keys.first);
  }
  return f;
}
