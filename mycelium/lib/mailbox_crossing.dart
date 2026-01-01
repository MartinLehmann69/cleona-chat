/// One pair secret after simultaneous mutual requests (V4.2 §15.5
/// "Simultaneous mutual requests: one pair secret", §4.3, §4.4.3; D-154,
/// owner S447 E-2/E-4).
///
/// When both sides accept the other's request before either answer (3)
/// arrives, each draws its own `s_AB`. Until S447 each side then adopted the
/// value of the answer it received and overwrote its own — X held `s_Y`, Y
/// held `s_X`, and no direction arrived any more (field case F-1,
/// `berichte/S447-RCA-FELD-IPHONE-BEKANNTER.md`). Here exactly one value is
/// kept:
///
///  * **note** — an answer given while the own request to the same party is
///    open notes its `s_AB` with the open request ([crossingNote]);
///  * **mark** — the answer to the own request carries another value: the
///    receipt (4) carries the 16 B doubling mark of both ([crossingMark]);
///  * **kept** — with a fitting mark from the other side the smaller value,
///    else the own one ([crossingAnswered], [crossingReceipt]); a 4.2.8/4.2.9
///    side adopts the answer's value, which is exactly that own one;
///  * **switch** — the other value is held only here, for receiving (codes,
///    pair tags); envelopes to the other side go signed until it has shown
///    its request complete; the first envelope from it whose tag holds under
///    the kept value ends the switch ([crossingHeard]). No timer, no extra
///    packet.
///
/// The state goes to disk with the open requests (`memory_first_contact.dart`,
/// trailing section, still version 3). The contact holds one `s_AB`; the
/// other value never reaches a recovery bundle or `CONTACT_ADDED`.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/first_contact_pair.dart';
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_first_contact.dart';
import 'package:mycelium/memory_first_contact.dart' show Crossing;
import 'package:mycelium/pair.dart' show pairCode, pairSecret, foundingPk;

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

/// The value the pair keeps for [c] once its answer is known (§15.5).
Uint8List _kept(Crossing c) {
  final a = c.answer!, m = c.mark;
  final fits = m != null && _same(m, crossingMarkOf(c.own, a));
  return fits && !bytesBefore(c.own, a) ? a : c.own;
}

/// The value held for receiving only during the switch, or `null`.
Uint8List? _other(Crossing c) {
  final a = c.answer;
  if (a == null) return null;
  return _same(_kept(c), c.own) ? a : c.own;
}

extension MailboxCrossing on Mailbox {
  Map<String, Crossing> get _crossings => firstContactStore.crossings;

  void _save() => firstContactStore.save();

  /// This side accepts [who] with [given] (§15.5 "notes, on its open
  /// request, the `s_AB` it gave"): only while its own request to [who] is
  /// open — a re-contact without one is no doubling.
  void crossingNote(Address who, Uint8List given) {
    final open = identity.joins.any((b) =>
        !b.done && !b.declined && b.card.matchesIdentifier(who.identifier));
    if (!open) return;
    final id = identifierFrom(who), soFar = _crossings[id];
    // A repeated answer of the same round keeps what has arrived since.
    if (soFar != null && soFar.answer == null && _same(soFar.own, given)) return;
    _crossings[id] = Crossing(Uint8List.fromList(given));
    _save();
    report?.call('first contact ${id.substring(0, 8)}: answered while the own '
        'request is open — the s_AB given is noted (§15.5)');
  }

  /// The doubling mark for the own receipt (4) when the answer to the own
  /// request carries [answered] and a different value was noted; else `null`.
  Uint8List? crossingMark(Address who, Uint8List answered) {
    final c = _crossings[identifierFrom(who)];
    if (c == null || _same(c.own, answered)) return null;
    return crossingMarkOf(c.own, answered);
  }

  /// The answer to the own request to [who] carries [answered]: returns the
  /// `s_AB` the contact keeps. Without a noted value it is [answered] (the
  /// plain case and the re-contact); with the same one the doubling is none.
  Uint8List crossingAnswered(Address who, Uint8List answered) {
    final id = identifierFrom(who), c = _crossings[id];
    if (c == null) return answered;
    if (_same(c.own, answered)) {
      _crossings.remove(id);
      _save();
      return answered;
    }
    c.answer = Uint8List.fromList(answered);
    _save();
    final kept = _kept(c), own = _same(kept, c.own);
    report?.call('first contact ${id.substring(0, 8)}: doubling of s_AB — '
        'keeps ${own ? "the value it gave" : "the smaller value, the answer's"} '
        '(${c.mark == null ? "no mark from the other side yet" : "mark from the other side"}, §15.5)');
    if (!own) _keptReport(who);
    return kept;
  }

  /// A receipt (4) from [who] with [content] arrived: the other side has
  /// completed its request, and its doubling mark, if any, is noted. Where
  /// the own answer is known and the kept value changes, the contact moves.
  void crossingReceipt(Address who, Uint8List content) {
    final id = identifierFrom(who), c = _crossings[id];
    if (c == null) return;
    final mark = receiptMarkRead(content), answer = c.answer;
    final before = answer == null ? null : _kept(c);
    c.otherDone = true;
    // With the answer known only a mark that fits both values counts (§15.5:
    // a mark from an earlier first contact of the pair is ignored).
    if (mark != null &&
        (answer == null || _same(mark, crossingMarkOf(c.own, answer)))) {
      c.mark = Uint8List.fromList(mark);
    }
    _save();
    if (before == null) return; // decided when the own answer comes
    final kept = _kept(c);
    if (_same(kept, before)) return;
    contactRemember(who, pairRandom: kept);
    node.codeRoute.codesChanged();
    report?.call('first contact ${id.substring(0, 8)}: the other side saw the '
        'same doubling — the pair keeps the smaller s_AB (§15.5)');
    _keptReport(who);
  }

  /// Whether a receipt from [who] is still awaited for a doubling.
  bool crossingWaits(Address who) =>
      !(_crossings[identifierFrom(who)]?.otherDone ?? true);

  /// Whether the `s_AB` of the pair with [who] is fixed and [who] holds it, as
  /// far as a doubling is concerned: none noted, or [who] has completed its
  /// request and the own answer is known. With its mark the own answer is
  /// still to come and may change the value; without one it cannot.
  bool crossingSettled(Address who) {
    final c = _crossings[identifierFrom(who)];
    return c == null || (c.otherDone && (c.answer != null || c.mark == null));
  }

  /// Whether envelopes to [to] go in the signed form (§4.4.3): during a
  /// doubling until [to] has shown that its own request is complete.
  bool crossingSigned(Address to) => crossingWaits(to);

  /// `K_AB` under the value held for receiving only, for a tag from [from].
  List<Uint8List> crossingOtherKeys(Address from) {
    final c = _crossings[identifierFrom(from)];
    final k = contactOrNull(identifierFrom(from));
    final s = c == null ? null : _other(c);
    if (s == null || k == null || k.address.foundingEd25519Pk == null) {
      return const [];
    }
    return [pairSecret(identity.postBox, k.address, s)];
  }

  /// The codes under the values held for receiving only (§8.1).
  List<Uint8List> crossingInboundCodes(int day) {
    final me = identity.postBox;
    return [
      for (final e in _crossings.entries)
        if (_other(e.value) case final s?)
          if (contactOrNull(e.key) case final k?)
            if (k.address.foundingEd25519Pk != null)
              pairCode(pairSecret(me, k.address, s),
                  fromPk: foundingPk(k.address),
                  toPk: foundingPk(me.address),
                  day: day),
    ];
  }

  /// A tagged envelope from [from] held under [kAB]. Under the value the
  /// contact sends under it shows that [from] has completed its request;
  /// once the own answer is known it ends the switch — the other value is
  /// dropped with the noted request.
  void crossingHeard(Address from, Uint8List kAB) {
    final id = identifierFrom(from), c = _crossings[id];
    final k = contactOrNull(id), s = k?.pairRandom;
    if (c == null || k == null || s == null) return;
    if (!_same(kAB, pairSecret(identity.postBox, k.address, s))) return;
    if (c.answer == null) {
      if (!c.otherDone) {
        c.otherDone = true;
        _save();
      }
      return;
    }
    _crossings.remove(id);
    _save();
    node.codeRoute.codesChanged();
    report?.call('first contact ${id.substring(0, 8)}: the other side sends '
        'under the kept s_AB — the switch ends, the other value is dropped (§15.5)');
  }

  /// The own request to [who] was declined: nothing to keep.
  void crossingDrop(Address who) {
    if (_crossings.remove(identifierFrom(who)) != null) _save();
  }

  /// At start: a doubling noted for a request that is no longer open and
  /// whose answer never came is dropped ([openTo]: the restored joins).
  void crossingsAtStart(Iterable<Address> openTo) {
    final open = {for (final a in openTo) identifierFrom(a)};
    final before = _crossings.length;
    _crossings.removeWhere((id, c) => c.answer == null && !open.contains(id));
    if (_crossings.length != before) _save();
  }

  /// The kept value differs from the one given first: the application
  /// reports the contact again (§14.7 Type 0) — one turn later, after the
  /// caller has written the contact.
  void _keptReport(Address who) => scheduleMicrotask(() {
        final k = contactOrNull(identifierFrom(who));
        if (k != null) onPairKept?.call(k);
      });
}
