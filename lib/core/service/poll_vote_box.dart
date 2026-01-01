// The vote box of anonymous group polls on the application side (v4_2
// §18.4.2 option B; owner S457 E-12 "9 Umsetzen", E-17 "V-0 a V-1 b V-2 b").
//
// mycelium carries the bytes (`mycelium/lib/vote_box.dart`, `post_box_way.dart`);
// here stands WHEN a box is built, WHAT goes into it and WHAT comes out:
//
//  * Built by the poll's creator when every member showed capability bit 128
//    ([kCapVoteBox]) and at least [kVoteHoldersLeast] holders are known —
//    otherwise the poll runs as option A and the card says so.
//  * A plaintext is one byte of kind ([kEntryVote], [kEntryRevoke]) and the
//    serialized `PollVoteAnonymousMsg` / `PollVoteRevokeMsg`.
//  * Read at every collection edge of the node (§8.2) while the poll is open;
//    the own entry is left again once its last placed deposit is five days
//    old ([voteRenewDue]) — never on a clock (§5.4).

import 'dart:async';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/service/service_context.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/core/service/shared_key_state.dart'
    show kCapVoteBox, kSharedKeyFrom;
import 'package:cleona/core/util/hex.dart';
import 'package:mycelium/card_address.dart' show CardAddress, addressRead, addressWrite;
import 'package:mycelium/mailbox.dart' show Mailbox;
import 'package:mycelium/node_collect_edge.dart' show NodeCollectEdge;
import 'package:mycelium/vote_box.dart';

/// Kind byte of a vote box plaintext.
const int kEntryVote = 1;
const int kEntryRevoke = 2;

/// A holder as it travels in `POLL_CREATE` (card address codec).
Uint8List holderBytes(CardAddress c) {
  final b = BytesBuilder(copy: false);
  addressWrite(b, c);
  return b.toBytes();
}

/// The holder of [b], or `null` when it does not read.
CardAddress? holderOf(List<int> b) {
  var at = 0;
  final bytes = Uint8List.fromList(b);
  try {
    final c = addressRead((n) {
      final r = Uint8List.sublistView(bytes, at, at + n);
      at += n;
      return r;
    }, 'vote box holder');
    return at == bytes.length ? c : null;
  } on Object {
    return null;
  }
}

class PollVoteBox {
  PollVoteBox(this._ctx, this._log,
      {required this.openPolls, required this.onEntry, required this.ownPlain});

  final ServiceContext _ctx;
  final CLogger _log;

  /// The polls this identity holds that are not closed.
  final Iterable<Poll> Function() openPolls;

  /// An opened entry of [poll]'s box.
  final void Function(Poll poll, Uint8List plain) onEntry;

  /// The own entry of [poll] as of now (signed over the current ring), or
  /// `null`: nothing to leave.
  final Uint8List? Function(Poll poll) ownPlain;

  /// Called when a poll's box state changed (persist, refresh the UI).
  void Function(Poll poll)? onChanged;

  Mailbox? _attached;
  bool _edgeRuns = false;

  /// From this mailbox on: the box is read and renewed at every collection
  /// edge of its node. Once per mailbox.
  void attach(Mailbox p) {
    if (identical(_attached, p)) return;
    _attached = p;
    p.node.addCollectEdge((_, _) {
      if (identical(_attached, p)) unawaited(edge());
    });
  }

  void detach() => _attached = null;

  /// Whether a new anonymous poll in [gid] gets a box: a group of fewer than
  /// [kSharedKeyFrom] members whose votes do not go to the creator, a
  /// mailbox, and bit 128 from this identity and every member.
  bool possible(String gid) {
    final g = _ctx.groups[gid];
    if (g == null || _attached == null) return false;
    if (_ctx.tallyAtCreator(gid) || !_ctx.anonymousPollPossible(gid)) return false;
    if (g.members.length >= kSharedKeyFrom) return false;
    if (_ctx.ownCapabilities & kCapVoteBox == 0) return false;
    final me = _ctx.identity.userIdHex;
    return g.members.keys
        .where((h) => h != me)
        .every((h) => _ctx.capabilitiesOf(h) & kCapVoteBox != 0);
  }

  /// Draws a new box secret and holders onto [poll] (generation + 1). Returns
  /// whether a box stands: fewer than [kVoteHoldersLeast] holders build none.
  bool build(Poll poll) {
    final p = _attached;
    final g = _ctx.groups[poll.groupId];
    if (p == null || g == null) return false;
    final members = g.members.keys.toSet();
    final holders = voteHolders(p.node, memberDevicesOf(p, members));
    if (holders.length < kVoteHoldersLeast) {
      _log.info('vote box ${_short(poll.pollId)}: ${holders.length} holder(s) — '
          'none built, option A (§18.4.2)');
      return false;
    }
    poll
      ..voteBoxSeedHex = bytesToHex(SodiumFFI().randomBytes(kVoteSeedLength))
      ..voteBoxHolders = [for (final h in holders) bytesToHex(holderBytes(h))]
      ..voteBoxGeneration = poll.voteBoxGeneration + 1
      ..voteBoxLastLaid = 0;
    _log.info('vote box ${_short(poll.pollId)}: generation '
        '${poll.voteBoxGeneration}, ${holders.length} holder(s)');
    return true;
  }

  List<CardAddress> _holders(Poll poll) => [
        for (final h in poll.voteBoxHolders) ?holderOf(hexToBytes(h)),
      ];

  /// Leaves [plain] in [poll]'s box: sealed, through a foreign open
  /// neighbour (§8.2, §18.4.2), directly when none answers. The
  /// deposit counts at the second receipt (§8.2). Does not throw.
  Future<bool> lay(Poll poll, Uint8List plain) async {
    final p = _attached;
    final seedHex = poll.voteBoxSeedHex;
    final g = _ctx.groups[poll.groupId];
    if (p == null || seedHex == null || g == null) return false;
    try {
      final seed = hexToBytes(seedHex);
      final holders = _holders(poll);
      final now = DateTime.now();
      final laid = await voteBoxLay(p.node, seed, plain, holders,
          memberDevicesOf(p, g.members.keys.toSet()),
          now: now, nonce: SodiumFFI().randomBytes(kVoteNonceLength));
      if (poll.voteBoxSeedHex != seedHex) return false; // a new box meanwhile
      poll.voteBoxDirect = laid.direct;
      if (laid.placed) poll.voteBoxLastLaid = now.millisecondsSinceEpoch;
      _log.info('vote box ${_short(poll.pollId)}: entry '
          '${laid.placed ? "placed" : "NOT placed"}, ${laid.receipts} receipt(s)'
          '${laid.direct ? ", left directly (no relay answered)" : ""}');
      onChanged?.call(poll);
      return laid.placed;
    } on Object catch (e) {
      _log.warn('vote box ${_short(poll.pollId)}: not left — $e');
      return false;
    }
  }

  /// The collection edge: every open poll with a box is read, and an own
  /// entry that is due is left again.
  Future<void> edge() async {
    final p = _attached;
    if (p == null || _edgeRuns) return;
    _edgeRuns = true;
    try {
      for (final poll in openPolls().toList()) {
        final seedHex = poll.voteBoxSeedHex;
        if (seedHex == null) continue;
        await read(poll);
        final last = poll.voteBoxLastLaid;
        if (voteRenewDue(
            last == 0 ? null : DateTime.fromMillisecondsSinceEpoch(last),
            DateTime.now())) {
          final plain = ownPlain(poll);
          if (plain != null) await lay(poll, plain);
        }
      }
    } finally {
      _edgeRuns = false;
    }
  }

  /// The user opened the conversation [groupId] (§18.4.2 B: the box is read
  /// at the edges AND on opening): every open poll of it with a box is read
  /// once. Does not throw.
  Future<void> opened(String groupId) async {
    if (_attached == null) return;
    for (final poll in openPolls().toList()) {
      if (poll.groupId != groupId || poll.voteBoxSeedHex == null) continue;
      try {
        await read(poll);
      } on Object catch (e) {
        _log.warn('vote box ${_short(poll.pollId)}: not read on opening — $e');
      }
    }
  }

  /// Reads [poll]'s box once; every opened entry goes to [onEntry]. Returns
  /// how many opened.
  Future<int> read(Poll poll) async {
    final p = _attached;
    final seedHex = poll.voteBoxSeedHex;
    if (p == null || seedHex == null) return 0;
    final found = await voteRead(
        p.node, hexToBytes(seedHex), _holders(poll), DateTime.now());
    for (final plain in found ?? const <Uint8List>[]) {
      try {
        onEntry(poll, plain);
      } on Object catch (e) {
        _log.warn('vote box ${_short(poll.pollId)}: entry not taken — $e');
      }
    }
    return found?.length ?? 0;
  }

  static String _short(String hex) => hex.length < 8 ? hex : hex.substring(0, 8);
}
