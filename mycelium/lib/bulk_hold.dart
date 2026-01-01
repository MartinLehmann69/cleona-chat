/// The holder of lane 3 (§9.4 "Lane 3, holding"; D-30): keeps sealed
/// pieces for others in the bulk cache and hands them to whoever asks with
/// the identifier.
///
/// Active only with a budget above 0 — the app passes it (§21.3.3: desktop
/// 1 GB, phone 100 MB, D-32); a node without a budget answers every open
/// with `0x53` count 0. Every `0x53` states the holder's [BulkClass].
///
/// ## A holder holds only with evidenced reachability (§9.4, §11.8a, D-30)
/// "A holder is a node with evidenced reachability": a holder the
/// recipient cannot reach would take pieces nobody can collect. A phone
/// takes an open only when the address it was written to lies in a family
/// found open from outside — by the check of §8.1 or by a mapping or
/// pinhole the router granted ([_reachable]). A desktop takes it only when
/// its reachability is evidenced at all ([_proven]): a granted mapping or
/// pinhole, a passed open check, or the board's proof
/// (`Board.reachableProven`: mapping OR an unsolicited packet, §11.8a). An
/// address confirmed from outside is no such evidence — behind a
/// translator it answers only whom it asked. Without the evidence:
/// `0x53` count 0, and the sender moves on.
///
/// While the app reports data-saving mode on a metered connection
/// ([_serveAllowed] `false`) a phone refuses every open with count 0, takes
/// no piece and does not answer `0x54` at all — silence, not `0x55`: "nothing
/// here" would end the recipient's collection, silence leaves it to the next
/// edge of §8.2. A desktop ignores [_serveAllowed] (D-32).
///
/// ## Bounds (§20.2 — every buffer states its bound and its overflow)
/// | Buffer | Bound | On overflow |
/// |---|---|---|
/// | all pieces together | [budget] B less [reserved] | oldest identifier's oldest pieces evicted |
/// | pieces per identifier | the `count` of its open | the rest discarded |
/// | identifiers | [kIdentifiersAtMost] | oldest identifier evicted |
/// | piece numbers of a transfer in intake ([_Held.known]) | one per piece held, so the budget / 1040 | dropped with the transfer, at eviction and when it is complete |
/// | answers to `0x54` running at once | [kAnswersAtMost] | the question ignored — it comes again at the asker's next edge |
/// | one open larger than the budget | refused with count 0 | — |
///
/// Evicting, never blocking: an attacker with one valid proof can fill the
/// budget, but what it pushes out ages out first — its own pieces are the
/// newest (§20.2). Lost pieces of others cost them at most four of eleven
/// per stripe before the transfer breaks (§9.4).
///
/// ## No clock, no deletion on request
/// Expiry after `TTL_media` is checked when a packet arrives and at start,
/// never on a timer (§5.4). The one timer here is the 300 ms quiet of an
/// intake (§11.3) — it runs only while pieces arrive. Nobody can delete: a
/// "done" packet would be a delete command anyone could send (§9.4).
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/bulk_disk.dart';
import 'package:mycelium/bulk_hand_out.dart';
import 'package:mycelium/bulk_piece.dart';
import 'package:mycelium/bulk_want.dart' show readCollectWanted;
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/kinds.dart' as kinds;

/// At most this many identifiers are held at once.
const int kIdentifiersAtMost = 4096;

/// At most this many `0x54` are answered at the same time.
const int kAnswersAtMost = 32;

class _Held {
  final Uint8List tag;
  final DateTime inserted;

  /// The sender's addresses. ONE node may be named under several (LAN and public, the recipient's list and the
  /// own one); the sender then places one share per address — each arrives from the address it was sent to.
  final List<CardAddress> from = [];

  /// The proofs taken for this identifier: each distinct valid open adds
  /// its count once; the same open again (a repeat) adds nothing.
  final Set<String> proofs = {};
  int allowed;
  int onDisk;
  final Map<int, Uint8List> fresh = {};

  /// The pieces on disk, `stripe << 8 | no`; null until an intake needs it.
  Set<int>? known;
  Timer? quiet;

  _Held(this.tag, this.inserted, this.allowed, [this.onDisk = 0]);

  int get held => onDisk + fresh.length;
  HeldIndex get index =>
      (tag: tag, inserted: inserted, allowed: allowed, held: held);
}

class BulkHolder {
  /// The bulk cache in bytes of sealed pieces; 0 = no bulk. The user may
  /// change it while the holder runs ([budgetSet]).
  int get budget => _budget;
  int _budget;

  /// Bytes of the same class held outside this holder: the binary objects a desktop holds for others (§31.3 tier 1,
  /// §26.6.1 step 3). Never evicted — the pieces get what is left; read when a piece needs room, no clock.
  int Function() reserved = () => 0;

  int get _cap => max(0, budget - reserved());

  /// Desktop or phone — stated in every `0x53`.
  final BulkClass cls;
  final bool Function(CardAddress own) _reachable;
  final bool Function() _proven;
  final bool Function() _serveAllowed;
  final BulkDisk? _disk;

  /// The passes for collectors, each at its rate (`bulk_hand_out.dart`).
  final HandOuts handOuts;
  final void Function(Uint8List packet, CardAddress to) _send;
  final void Function(String)? report;

  /// The addresses under which this node knows itself (interfaces, the
  /// public address confirmed from outside or granted by the router). An
  /// open counts only with a proof bound to one of them (D-30: once per
  /// transfer AND holder) — a proof for another holder opens nothing.
  final List<CardAddress> Function() _own;

  /// Oldest first — the order of eviction.
  final Map<String, _Held> _held = {};
  final Set<String> _answering = {};
  int _used = 0;

  /// Pieces pushed out because the cache was full (§21.3.3 item 4: eviction
  /// under budget pressure is shown in the network statistics, §25).
  /// Expiry after `kTtlMedia` is not counted.
  int evicted = 0;

  BulkHolder({
    required int budget,
    required void Function(Uint8List packet, CardAddress to) send,
    required List<CardAddress> Function() own,
    this.cls = BulkClass.desktop,
    bool Function(CardAddress own)? reachable,
    bool Function()? proven,
    bool Function()? serveAllowed,
    BulkDisk? disk,
    BulkPace? pace,
    this.report,
  })  : _budget = budget,
        _send = send,
        _own = own,
        _reachable = reachable ?? ((_) => false),
        _proven = proven ?? (() => false),
        _serveAllowed = serveAllowed ?? (() => true),
        _disk = budget > 0 ? disk : null,
        handOuts = HandOuts(pace ?? BulkPace(), send, report) {
    _load();
  }

  /// Bytes of sealed pieces held — for the statistics (§21.3.3 item 4).
  int get usedBytes => _used;

  /// [reserved] grew: the oldest pieces give way until the class fits.
  void fit() {
    if (budget > 0 && _used > _cap) _room(0, '');
  }

  /// The user's new size (§21.3.1, §21.3.3 item 3: "user-overridable in tiers"). A smaller one frees the space at
  /// once by the rule of every full cache ([_room]: oldest pieces of the oldest transfer first; [reserved] counts
  /// against it); a larger one evicts nothing. `false` for a size of 0 or less and for a holder started without
  /// bulk (the start paths always pass one, `mycelium_seam.dart`).
  bool budgetSet(int bytes) {
    if (bytes <= 0 || _budget <= 0) return false;
    _budget = bytes;
    report?.call('Bulk: cache set to ${bytes >> 20} MB, '
        '${_used >> 20} MB held');
    if (_used > _cap) _room(0, '');
    return true;
  }

  /// Pieces held under [tag].
  int heldFor(Uint8List tag) => _held[tagHex(tag)]?.held ?? 0;

  bool get _phone => cls == BulkClass.phone;

  /// A phone under data-saving mode on a metered connection (D-32).
  bool get _resting => _phone && !_serveAllowed();

  void receive(Uint8List p, CardAddress from) {
    _expire();
    if (p.isEmpty) return;
    if (p[0] == kinds.kBulkCollect) {
      final c = readCollectWanted(p);
      if (c != null && !_resting) unawaited(_answer(c.tag, from, c.wants, c.says, c.marks));
      return;
    }
    if (p[0] == kinds.kBulkRate) return handOuts.mark(p, from);
    final open = readOpen(p);
    if (open != null) return _open(open, from);
    final piece = readHoldPiece(p);
    if (piece != null) _piece(piece, from);
  }

  void _open(BulkOpen o, CardAddress from) {
    final size = o.count * kSealedLength;
    if (budget <= 0 || o.count == 0 || size > _cap || _resting) {
      _send(heldPacket(o.tag, 0, cls), from);
      return;
    }
    // Without a valid proof for one of the own addresses: silently nothing,
    // like the post box (§8.2).
    final to = _own()
        .where((a) => holdProofCarries(o.tag, o.count, a, o.proof))
        .firstOrNull;
    if (to == null) return;
    // Without evidenced reachability (§9.4, §11.8a; rule in the header).
    if (_phone ? !_reachable(to) : !_proven()) {
      _send(heldPacket(o.tag, 0, cls), from);
      return;
    }
    final k = tagHex(o.tag);
    var h = _held[k];
    if (h == null) {
      if (_held.length >= kIdentifiersAtMost) _evict(_held.keys.first);
      h = _held[k] = _Held(o.tag, DateTime.now(), 0);
    }
    // One paid proof per share (D-30): a second share for this node under
    // another of its addresses adds its count; a repeated open does not.
    if (h.proofs.add(tagHex(o.proof))) h.allowed += o.count;
    if (!h.from.any((x) => x.equal(from))) h.from.add(from);
    _room(size, k);
    _indexSave();
    _send(heldPacket(o.tag, o.count, cls), from);
  }

  void _piece(BulkPiece x, CardAddress from) {
    final h = _held[tagHex(x.tag)];
    if (h == null || !h.from.any((x) => x.equal(from)) || _resting) return;
    final key = x.stripe << 8 | x.no;
    if (x.no >= kHoldersAtMost || h.fresh.containsKey(key)) return;
    if (h.held >= h.allowed) return; // more than announced: discarded
    if (_used + kSealedLength > _cap) _room(kSealedLength, tagHex(x.tag));
    if (_used + kSealedLength > _cap) return;
    h.fresh[key] = x.sealed;
    _used += kSealedLength;
    h.quiet?.cancel();
    h.quiet = Timer(kHeldQuiet, () => _rest(h));
  }

  /// The intake has come to rest: to disk, and tell the sender what is
  /// really held (the second `0x53`).
  void _rest(_Held h) {
    h.quiet = null;
    if (!identical(_held[tagHex(h.tag)], h)) return; // evicted meanwhile
    _flush(h);
    _indexSave();
    report?.call('Bulk: holder took ${tagHex(h.tag).substring(0, 8)}: '
        '${h.held} of ${h.allowed} piece(s) held, from ${h.from.join(', ')}');
    for (final to in h.from) {
      _send(heldPacket(h.tag, min(h.held, 0xFFFF), cls), to);
    }
  }

  void _flush(_Held h) {
    final disk = _disk;
    if (disk == null || h.fresh.isEmpty) return;
    final known = h.known ??= {
      for (final s in disk.piecesLoad(h.tag)) s.stripe << 8 | s.no
    };
    final add = <StoredPiece>[
      for (final e in h.fresh.entries)
        if (!known.contains(e.key))
          (stripe: e.key >> 8, no: e.key & 0xFF, sealed: e.value)
    ];
    // If this throws, nothing below ran: the pieces stay in [_Held.fresh].
    if (add.isNotEmpty) disk.piecesAppend(h.tag, add);
    _used += (known.length + add.length - h.held) * kSealedLength;
    h.onDisk = known.length + add.length;
    known.addAll(h.fresh.keys);
    h.fresh.clear();
    if (h.held >= h.allowed) h.known = null; // complete: nothing more comes
  }

  /// Frees [need] bytes by evicting the oldest pieces, never those of
  /// [except]. At least 1/16 of the budget goes at once, so that a full
  /// cache does not rewrite a file for every arriving piece.
  void _room(int need, String except) {
    var over = _used + need - _cap;
    if (over <= 0) return;
    over = max(over, budget ~/ 16);
    for (final k in _held.keys.toList()) {
      if (over <= 0) break;
      if (k == except) continue;
      final h = _held[k]!;
      final n = (over + kSealedLength - 1) ~/ kSealedLength;
      if (n >= h.held) {
        over -= h.held * kSealedLength;
        evicted += h.held;
        _evict(k);
      } else {
        _shorten(h, n);
        evicted += n;
        over -= n * kSealedLength;
      }
    }
    _indexSave();
    report?.call('Bulk: cache full — oldest pieces evicted (§20.2)');
  }

  void _shorten(_Held h, int n) {
    _flush(h);
    final left = _disk?.piecesShorten(h.tag, n) ?? 0;
    _used -= (h.onDisk - left) * kSealedLength;
    h.onDisk = left;
    h.known = null;
  }

  void _evict(String k) {
    final h = _held.remove(k);
    if (h == null) return;
    h.quiet?.cancel();
    _used -= h.held * kSealedLength;
    _disk?.piecesDrop(h.tag);
  }

  /// One pass for [to]: every piece held under [tag] of a stripe it [wants],
  /// then the end of the pass (`0x55` with the count, `bulk_piece.dart`) —
  /// the recipient's event to ask again for what is still open (S398-W1).
  /// [marks]: the collector showed the sign — the pass runs at its own rate
  /// ([HandOuts], S457 F-6 stage 2).
  Future<void> _answer(Uint8List tag, CardAddress to,
      bool Function(int stripe) wants, String says, bool marks) async {
    final k = tagHex(tag);
    final h = _held[k];
    if (h == null || h.held == 0) {
      _send(tagPacket(kinds.kBulkNothingHere, tag), to);
      return;
    }
    final running = '$k@$to';
    if (marks && _answering.contains(running)) {
      handOuts.askedAgain(running, wants, says);
    }
    if (_answering.length >= kAnswersAtMost || !_answering.add(running)) return;
    try {
      HandOutAgain? ask = (wants: wants, says: says, had: const {});
      while (ask != null) {
        final a = ask;
        final all = <StoredPiece>[
          ...?_disk?.piecesLoad(tag),
          for (final e in h.fresh.entries)
            (stripe: e.key >> 8, no: e.key & 0xFF, sealed: e.value),
        ];
        if (all.isEmpty) {
          _send(tagPacket(kinds.kBulkNothingHere, tag), to);
          return;
        }
        ask = await handOuts.pass(running, tag, to, [
          for (final s in all)
            if (a.wants(s.stripe) && !a.had.contains(s.stripe << 8 | s.no)) s
        ], all.length, a.says, marks: marks);
      }
    } finally {
      _answering.remove(running);
    }
  }

  void _expire() {
    final limit = DateTime.now().subtract(kTtlMedia);
    final old = [
      for (final e in _held.entries)
        if (e.value.inserted.isBefore(limit)) e.key
    ];
    if (old.isEmpty) return;
    old.forEach(_evict);
    _indexSave();
  }

  void _load() {
    final disk = _disk;
    if (disk == null) return;
    final all = disk.indexLoad()
      ..sort((a, b) => a.inserted.compareTo(b.inserted));
    for (final x in all) {
      if (x.held == 0) continue;
      _held[tagHex(x.tag)] = _Held(x.tag, x.inserted, x.allowed, x.held);
      _used += x.held * kSealedLength;
    }
    disk.orphansDrop(_held.values.map((h) => h.tag));
    _expire();
    if (_used > _cap) _room(0, '');
  }

  void _indexSave() => _disk?.indexSave(_held.values.map((h) => h.index));

  /// Everything still in memory to disk — at stop. A transfer in intake
  /// keeps what arrived; its sender learns the count at its next attempt.
  void stop() {
    for (final h in _held.values) {
      h.quiet?.cancel();
      _flush(h);
    }
    _indexSave();
  }
}
