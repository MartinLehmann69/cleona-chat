import 'dart:async';
import 'dart:typed_data';

import 'package:cleona/core/crypto/linkable_ring_signature.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/channels/system_channels.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/util/hex.dart';
import 'package:cleona/core/polls/poll_manager.dart';
import 'package:cleona/core/service/service_context.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/generated/proto/app_payloads.pb.dart' as proto;
import 'package:cleona/generated/proto/transport.pb.dart' as proto;
import 'package:fixnum/fixnum.dart';
import 'package:cleona/core/service/harvest_event.dart';
import 'package:cleona/core/service/poll_vote_box.dart';
import 'package:mycelium/mailbox.dart' show Mailbox;

class PollService {
  PollService(this._ctx);

  final ServiceContext _ctx;
  late final CLogger _log;

  late PollManager pollManager;

  /// §18.4.2 option B (S457): the vote boxes of this identity's anonymous
  /// group polls. Made in [init].
  PollVoteBox? _box;

  // ── State ─────────────────────────────────────────────────────────
  final Map<String, Set<String>> anonymousKeyImages = {};
  Timer? _pollDeadlineTimer;
  final Map<String, Timer> _pendingAnonVoteSends = {};

  // ── Callbacks (wired from CleonaService) ──────────────────────────
  void Function(String pollId, String groupId, String question)? onPollCreated;
  void Function(String pollId)? onPollTallyUpdated;
  void Function(String pollId)? onPollStateChanged;

  // ── Init / Dispose ────────────────────────────────────────────────

  void init() {
    _log = CLogger.get('polls', profileDir: _ctx.identity.profileDir);
    pollManager = PollManager(
      profileDir: _ctx.profileDir,
      identityId: _ctx.identity.userIdHex,
      store: _ctx.store,
    );
    pollManager.load();

    for (final poll in pollManager.polls.values) {
      for (final v in poll.votes.values) {
        if (v.anonymous) {
          anonymousKeyImages
              .putIfAbsent(poll.pollId, () => {})
              .add(v.voterIdHex);
        }
      }
    }
    _box = PollVoteBox(_ctx, _log,
        openPolls: () => pollManager.polls.values.where(
            (p) => p.voteBoxSeedHex != null && PollManager.openForVoting(
                p, DateTime.now().millisecondsSinceEpoch)),
        onEntry: voteBoxEntry,
        ownPlain: _ownPlain)
      ..onChanged = (p) {
        pollManager.persistPoll(p.pollId);
        onPollStateChanged?.call(p.pollId);
        _ctx.notifyStateChanged();
      };
    _startPollDeadlineTimer();
  }

  // ── Vote box (§18.4.2 option B, S457) ─────────────────────────────

  /// The mailbox of this identity is attached: its node's collection edges
  /// read and renew the boxes.
  void voteBoxAttach(Mailbox p) => _box?.attach(p);
  void voteBoxDetach() => _box?.detach();

  /// The user opened the conversation [groupId]: its vote boxes are read.
  Future<void> voteBoxOpened(String groupId) =>
      _box?.opened(groupId) ?? Future<void>.value();

  /// Whether a new anonymous poll in [gid] gets a vote box.
  bool voteBoxPossible(String gid) => _box?.possible(gid) ?? false;

  Uint8List _ownKeyImage(String pollId) => LinkableRingSignature.deriveKeyImage(
        signerSk: _ctx.identity.ed25519SecretKey,
        signerPk: _ctx.identity.ed25519PublicKey,
        context: hexToBytes(pollId),
      );

  /// The own entry of [poll] for its box, signed over the current ring: the
  /// own vote, else the own withdrawal, else nothing.
  Uint8List? _ownPlain(Poll poll) {
    final ki = _ownKeyImage(poll.pollId);
    final kiHex = bytesToHex(ki);
    final own = poll.votes[kiHex];
    if (own != null) {
      return Uint8List.fromList(
          [kEntryVote, ..._anonVoteMsg(poll, own).writeToBuffer()]);
    }
    final seq = poll.revokedSeq[kiHex];
    if (seq == null) return null;
    return Uint8List.fromList(
        [kEntryRevoke, ..._revokeMsg(poll, ki, seq).writeToBuffer()]);
  }

  Future<void> _layOwn(Poll poll) async {
    final plain = _ownPlain(poll);
    if (plain != null) await _box?.lay(poll, plain);
  }

  /// An opened entry of [poll]'s box (§18.4.2 option B): a vote or a
  /// withdrawal, checked as one over pairwise legs — without a sender, the
  /// ring and the key image carry it.
  void voteBoxEntry(Poll poll, Uint8List plain) {
    if (plain.isEmpty) return;
    final body = Uint8List.sublistView(plain, 1);
    switch (plain[0]) {
      case kEntryVote:
        final msg = proto.PollVoteAnonymousMsg.fromBuffer(body);
        if (bytesToHex(Uint8List.fromList(msg.pollId)) != poll.pollId) return;
        _takeAnonymous(poll, msg);
      case kEntryRevoke:
        final msg = proto.PollVoteRevokeMsg.fromBuffer(body);
        if (bytesToHex(Uint8List.fromList(msg.pollId)) != poll.pollId) return;
        _takeRevoke(poll, msg);
    }
  }

  /// §18.4.2 V-2 b: a member left [gid] — every open poll with a box there
  /// gets a new box secret and holders from its creator (or, when the
  /// creator is gone, from the owner), and every member leaves its entry
  /// again into the new box.
  ///
  /// [mirrored]: the leaving came as a copy from another own device (§14.7
  /// Type 18). A poll another member created lies on every own device, and
  /// the collecting device draws its new box; a poll this identity created
  /// lies only on the device that created it, which draws it also from a
  /// copy.
  void membersLeft(String gid, {bool mirrored = false}) {
    final box = _box;
    final g = _ctx.groups[gid];
    if (box == null || g == null) return;
    final me = _ctx.identity.userIdHex;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final poll in pollManager.polls.values.toList()) {
      if (poll.groupId != gid || poll.voteBoxSeedHex == null) continue;
      if (!PollManager.openForVoting(poll, now)) continue;
      final rotator = g.members.containsKey(poll.createdByHex)
          ? poll.createdByHex
          : g.ownerNodeIdHex;
      if (rotator != me) continue;
      if (mirrored && poll.createdByHex != me) continue;
      if (!box.build(poll)) {
        _log.warn('vote box ${poll.pollId.substring(0, 8)}: a member left, '
            'no new box (too few holders) — the old one stays');
        continue;
      }
      pollManager.persistPoll(poll.pollId);
      unawaited(_sendPollUpdate(poll, proto.PollAction.POLL_ACTION_VOTE_BOX));
      unawaited(_layOwn(poll));
    }
  }

  void dispose() {
    _box?.detach();
    _pollDeadlineTimer?.cancel();
    _pollDeadlineTimer = null;
    for (final t in _pendingAnonVoteSends.values) {
      t.cancel();
    }
    _pendingAnonVoteSends.clear();
  }

  // ── Utilities ─────────────────────────────────────────────────────

  Iterable<String>? _pollRecipients(String entityIdHex) {
    final group = _ctx.groups[entityIdHex];
    if (group != null) {
      return group.members.keys.where((h) => h != _ctx.identity.userIdHex);
    }
    final channel = _ctx.channels[entityIdHex];
    if (channel != null) {
      return channel.members.keys.where((h) => h != _ctx.identity.userIdHex);
    }
    return null;
  }

  /// §16.3: [entityIdHex] is a public channel (system channels included,
  /// §16.7) — it offers no polls and no votes (§18.3.3).
  bool _inPublicChannel(String entityIdHex) =>
      _ctx.channels[entityIdHex]?.isPublic ?? false;

  /// §16.3, §18.3.3: a vote in a public channel would be a write by a reader
  /// and make it known to the poll's creator — refused, with a log line.
  /// Reaches only a poll an older 4.2 owner still created there.
  bool _votePublicRefused(Poll poll, String what) {
    if (!_inPublicChannel(poll.groupId)) return false;
    _log.warn('$what refused: no votes in a public channel (§16.3) '
        '${poll.groupId.substring(0, 8)}');
    return true;
  }

  /// §16.2.2: "Posts from non-members are silently discarded." True when
  /// [entityIdHex] is a group or a private channel held here and
  /// [senderHex] is not one of its members.
  ///
  /// Not judged: an entity not held here, and a public channel (system
  /// channels included, §16.7) — its subscribers join at the owner, and the
  /// other members' lists do not learn of them.
  bool _fromNonMember(String entityIdHex, String senderHex) {
    final group = _ctx.groups[entityIdHex];
    if (group != null) return !group.members.containsKey(senderHex);
    final channel = _ctx.channels[entityIdHex];
    if (channel == null || channel.isPublic) return false;
    return !channel.members.containsKey(senderHex);
  }

  List<Uint8List> _ringForEntity(String entityIdHex) {
    final members = _pollRecipients(entityIdHex)?.toList() ?? const [];
    final keys = <Uint8List>[];
    final channel = _ctx.channels[entityIdHex];
    final group = _ctx.groups[entityIdHex];
    for (final memberHex in members) {
      final c = _ctx.contacts[memberHex];
      if (c?.ed25519Pk != null) {
        keys.add(c!.ed25519Pk!);
      } else if (channel != null) {
        final m = channel.members[memberHex];
        if (m?.ed25519Pk != null) keys.add(m!.ed25519Pk!);
      } else if (group != null) {
        // B-3: a co-member who is not a contact belongs to the ring too —
        // with the key its member entry carries (every member forms the
        // same ring).
        final m = group.members[memberHex];
        if (m?.ed25519Pk != null) keys.add(m!.ed25519Pk!);
      }
    }
    keys.add(_ctx.identity.ed25519PublicKey);
    keys.sort((a, b) {
      for (var i = 0; i < a.length && i < b.length; i++) {
        final d = a[i] - b[i];
        if (d != 0) return d;
      }
      return a.length - b.length;
    });
    return keys;
  }

  // ── Protobuf encode/decode ────────────────────────────────────────

  proto.PollCreateMsg _encodePollCreate(Poll poll) {
    final msg = proto.PollCreateMsg()
      ..pollId = hexToBytes(poll.pollId)
      ..question = poll.question
      ..description = poll.description
      ..pollType =
          proto.PollType.valueOf(poll.pollType.index) ?? proto.PollType.POLL_SINGLE_CHOICE
      ..groupId = hexToBytes(poll.groupId)
      ..createdBy = _ctx.identity.userId
      ..createdByName = poll.createdByName
      ..createdAt = Int64(poll.createdAt)
      ..settings = (proto.PollSettingsMsg()
        ..anonymous = poll.settings.anonymous
        ..deadline = Int64(poll.settings.deadline)
        ..allowVoteChange = poll.settings.allowVoteChange
        ..showResultsBeforeClose = poll.settings.showResultsBeforeClose
        ..maxChoices = poll.settings.maxChoices
        ..scaleMin = poll.settings.scaleMin
        ..scaleMax = poll.settings.scaleMax);
    for (final o in poll.options) {
      msg.options.add(proto.PollOptionMsg()
        ..optionId = o.optionId
        ..label = o.label
        ..dateStart = Int64(o.dateStart ?? 0)
        ..dateEnd = Int64(o.dateEnd ?? 0));
    }
    // §18.4.2 option B: the box travels sealed with the poll.
    final seed = poll.voteBoxSeedHex;
    if (seed != null) {
      msg.voteBoxSeed = hexToBytes(seed);
      msg.voteBoxHolders.addAll(poll.voteBoxHolders.map(hexToBytes));
    }
    return msg;
  }

  Poll _decodePollCreate(proto.PollCreateMsg msg, {required String senderHex}) {
    final pollIdHex = bytesToHex(Uint8List.fromList(msg.pollId));
    final groupIdHex = bytesToHex(Uint8List.fromList(msg.groupId));
    final settings = PollSettings(
      anonymous: msg.settings.anonymous,
      deadline: msg.settings.deadline.toInt(),
      allowVoteChange: msg.settings.allowVoteChange,
      showResultsBeforeClose: msg.settings.showResultsBeforeClose,
      maxChoices: msg.settings.maxChoices,
      scaleMin: msg.settings.scaleMin == 0 ? 1 : msg.settings.scaleMin,
      scaleMax: msg.settings.scaleMax == 0 ? 5 : msg.settings.scaleMax,
    );
    final options = msg.options
        .map((o) => PollOption(
              optionId: o.optionId,
              label: o.label,
              dateStart: o.dateStart.toInt() == 0 ? null : o.dateStart.toInt(),
              dateEnd: o.dateEnd.toInt() == 0 ? null : o.dateEnd.toInt(),
            ))
        .toList();
    // §18.4.2 option B: a box only for an anonymous poll, with a secret of
    // its length and holders that read.
    final box = settings.anonymous && msg.voteBoxSeed.length == 32;
    final holders = [
      if (box)
        for (final h in msg.voteBoxHolders)
          if (holderOf(h) != null) bytesToHex(Uint8List.fromList(h)),
    ];
    return Poll(
      pollId: pollIdHex,
      identityId: _ctx.identity.userIdHex,
      question: msg.question,
      description: msg.description,
      pollType:
          PollType.values[msg.pollType.value.clamp(0, PollType.values.length - 1)],
      options: options,
      settings: settings,
      groupId: groupIdHex,
      createdByHex: senderHex,
      createdByName: msg.createdByName,
      createdAt: msg.createdAt.toInt(),
      voteBoxSeedHex: box && holders.length >= 2
          ? bytesToHex(Uint8List.fromList(msg.voteBoxSeed))
          : null,
      voteBoxHolders: box && holders.length >= 2 ? holders : null,
      voteBoxGeneration: box && holders.length >= 2 ? 1 : 0,
    );
  }

  proto.PollVoteMsg _encodePollVote(PollVoteRecord v, {bool stripIdentity = false}) {
    final msg = proto.PollVoteMsg()
      ..pollId = hexToBytes(v.pollId)
      ..scaleValue = v.scaleValue
      ..freeText = v.freeText
      ..votedAt = Int64(v.votedAt);
    if (!stripIdentity) {
      msg
        ..voterId = _ctx.identity.userId
        ..voterName = v.voterName;
    }
    msg.selectedOptions.addAll(v.selectedOptions);
    for (final entry in v.dateResponses.entries) {
      msg.dateResponses.add(proto.DateResponseMsg()
        ..optionId = entry.key
        ..availability = proto.DateAvailability.valueOf(entry.value.index) ??
            proto.DateAvailability.DATE_AVAIL_YES);
    }
    return msg;
  }

  PollVoteRecord _decodePollVote(
    proto.PollVoteMsg msg, {
    required String voterIdHex,
    required bool anonymous,
  }) {
    return PollVoteRecord(
      pollId: bytesToHex(Uint8List.fromList(msg.pollId)),
      voterIdHex: voterIdHex,
      voterName: msg.voterName,
      selectedOptions: msg.selectedOptions.toList(),
      dateResponses: {
        for (final r in msg.dateResponses)
          r.optionId:
              DateAvailability.values[r.availability.value.clamp(0, DateAvailability.values.length - 1)]
      },
      scaleValue: msg.scaleValue,
      freeText: msg.freeText,
      votedAt: msg.votedAt.toInt(),
      anonymous: anonymous,
    );
  }

  // ── Senders ───────────────────────────────────────────────────────

  /// [withRoster]: the frame carries the sender's epoch and hash (fields
  /// 18/19) — a poll change by an admin, which the receiver checks against
  /// its member state (§16.2.2, D-152).
  ///
  /// [card]: the own poll card this post carries (S459 KS-2). It takes the
  /// state of the post like any group or channel post (§9.1, §16.2.3): on the
  /// shared key the state of its placing, otherwise the weakest of its legs —
  /// each leg under its own wire identifier in `card.fanoutLegs`.
  Future<void> _fanoutToEntity(String entityIdHex, proto.MessageType type, List<int> payload,
      {bool withRoster = false, UiMessage? card}) async {
    final recipients = _pollRecipients(entityIdHex);
    if (recipients == null) return;
    final roster = withRoster
        ? _ctx.roleRoster(entityIdHex)
        : (epoch: null, hash: null);
    // §16.2.5: on the shared key a poll or a vote is a post of its own —
    // deposited once and nudged; members without the capability keep legs.
    final pairwise = await _ctx.sharedKeyServe(
        entityIdHex, type, Uint8List.fromList(payload),
        msg: card);
    bool leg(String hex) => pairwise == null || pairwise.contains(hex);

    final channel = _ctx.channels[entityIdHex];
    final targets = <String>[];
    if (channel != null) {
      for (final member in channel.members.values) {
        if (member.nodeIdHex == _ctx.identity.userIdHex) continue;
        if (!leg(member.nodeIdHex)) continue;
        final contact = _ctx.contacts[member.nodeIdHex];
        final x25519Pk = contact?.x25519Pk ?? member.x25519Pk;
        final mlKemPk = contact?.mlKemPk ?? member.mlKemPk;
        if (x25519Pk == null || x25519Pk.isEmpty ||
            mlKemPk == null || mlKemPk.isEmpty) {
          continue;
        }
        targets.add(member.nodeIdHex);
      }
    } else {
      targets.addAll(recipients.where(leg));
    }
    // One wire identifier per leg, on the card BEFORE sending — the index
    // its receipts are attributed by, as for a group post.
    final legIds = <String, Uint8List>{};
    if (card != null) {
      for (final hex in targets) {
        final id = SodiumFFI().randomBytes(16);
        legIds[hex] = id;
        card.fanoutLegs[hex] = bytesToHex(id);
      }
      _ctx.outgoingLegsChanged(card);
    }

    if (channel != null) {
      final channelIdBytes = hexToBytes(entityIdHex);
      for (final hex in targets) {
        await _ctx.sendToUser(
          recipientUserId: hexToBytes(hex),
          messageType: type,
          payload: Uint8List.fromList(payload),
          groupId: channelIdBytes,
          messageId: legIds[hex],
          groupMembershipEpoch: roster.epoch,
          groupMembershipHash: roster.hash,
        );
      }
      if (card != null) _ctx.outgoingLegsChanged(card);
      return;
    }

    // A group: the frame names the group, so that a co-member who is not a
    // contact is reached as a group pair (B-3, §16.2.2 "poll and vote").
    final groupIdBytes = hexToBytes(entityIdHex);
    for (final memberHex in targets) {
      if (withRoster) {
        // As `sendEncryptedPayload` sends a frame that names a group, with
        // the epoch and hash (§16.2.2, D-152).
        await _ctx.sendToUser(
          recipientUserId: hexToBytes(memberHex),
          messageType: type,
          payload: Uint8List.fromList(payload),
          groupId: groupIdBytes,
          messageId: legIds[memberHex],
          groupMembershipEpoch: roster.epoch,
          groupMembershipHash: roster.hash,
        );
        continue;
      }
      await _ctx.sendEncryptedPayload(
        hexToBytes(memberHex),
        type,
        Uint8List.fromList(payload),
        groupId: groupIdBytes,
        messageId: legIds[memberHex],
      );
    }
    if (card != null) _ctx.outgoingLegsChanged(card);
  }

  /// [card]: the own poll card, which takes the state of this post (S459 KS-2).
  Future<void> _sendPollCreate(Poll poll, {UiMessage? card}) async {
    final payload = _encodePollCreate(poll).writeToBuffer();
    await _fanoutToEntity(poll.groupId, proto.MessageType.MT_POLL_CREATE, payload,
        card: card);
    _log.info('Sent POLL_CREATE ${poll.pollId.substring(0, 8)} to entity ${poll.groupId.substring(0, 8)}');
  }

  Future<void> _sendPollVoteNonAnonymous(Poll poll, PollVoteRecord vote) async {
    final msg = _encodePollVote(vote);
    final payload = msg.writeToBuffer();

    if (_ctx.tallyAtCreator(poll.groupId) &&
        poll.createdByHex != _ctx.identity.userIdHex) {
      // §16.2.4/§16.2.5: to the creator, which publishes the tally; in a
      // group the frame names it (the creator may be a group pair).
      await _ctx.sendEncryptedPayload(
        hexToBytes(poll.createdByHex),
        proto.MessageType.MT_POLL_VOTE,
        Uint8List.fromList(payload),
        groupId: _ctx.groups.containsKey(poll.groupId)
            ? hexToBytes(poll.groupId)
            : null,
      );
    } else {
      await _fanoutToEntity(poll.groupId, proto.MessageType.MT_POLL_VOTE, payload);
    }
  }

  /// The signed anonymous vote of [vote] over the current ring, with its
  /// counter (§18.4.4 rule 1).
  proto.PollVoteAnonymousMsg _anonVoteMsg(Poll poll, PollVoteRecord vote) {
    final identityIndexed = _encodePollVote(vote, stripIdentity: true);
    final voteBytes = identityIndexed.writeToBuffer();
    final ring = _ringForEntity(poll.groupId);
    final context = hexToBytes(poll.pollId);
    final signed = LinkableRingSignature.sign(
      message: Uint8List.fromList(voteBytes),
      context: context,
      ringMembers: ring,
      signerSk: _ctx.identity.ed25519SecretKey,
      signerPk: _ctx.identity.ed25519PublicKey,
    );

    final msg = proto.PollVoteAnonymousMsg()
      ..pollId = hexToBytes(poll.pollId)
      ..encryptedChoice = voteBytes
      ..keyImage = signed.keyImage
      ..ringSignature = signed.signature
      ..votedAt = Int64(vote.votedAt)
      ..voteSeq = Int64(vote.voteSeq);
    for (final pk in ring) {
      msg.ringMembers.add(pk);
    }
    return msg;
  }

  /// The signed withdrawal of [keyImage] with counter [seq] (§18.4.4 rule 3).
  proto.PollVoteRevokeMsg _revokeMsg(Poll poll, Uint8List keyImage, int seq) {
    final ring = _ringForEntity(poll.groupId);
    final context = hexToBytes(poll.pollId);
    final marker = Uint8List.fromList('revoke'.codeUnits);
    final signed = LinkableRingSignature.sign(
      message: marker,
      context: context,
      ringMembers: ring,
      signerSk: _ctx.identity.ed25519SecretKey,
      signerPk: _ctx.identity.ed25519PublicKey,
      presetKeyImage: keyImage,
    );

    final msg = proto.PollVoteRevokeMsg()
      ..pollId = hexToBytes(poll.pollId)
      ..keyImage = keyImage
      ..ringSignature = signed.signature
      ..revokedAt = Int64(DateTime.now().millisecondsSinceEpoch)
      ..voteSeq = Int64(seq);
    for (final pk in ring) {
      msg.ringMembers.add(pk);
    }
    return msg;
  }

  Future<void> _sendPollVoteAnonymous(Poll poll, PollVoteRecord vote) async {
    // §18.4.2 option B: into the box, never over pairwise legs.
    if (poll.voteBoxSeedHex != null) {
      await _box?.lay(poll,
          Uint8List.fromList([kEntryVote, ..._anonVoteMsg(poll, vote).writeToBuffer()]));
      return;
    }
    final payload = Uint8List.fromList(_anonVoteMsg(poll, vote).writeToBuffer());
    await _sendAnonVote(
      poll: poll,
      messageType: proto.MessageType.MT_POLL_VOTE_ANONYMOUS,
      payload: payload,
    );
  }

  Future<void> _sendPollVoteRevoke(Poll poll, Uint8List keyImage, int seq) async {
    if (poll.voteBoxSeedHex != null) {
      await _box?.lay(poll, Uint8List.fromList(
          [kEntryRevoke, ..._revokeMsg(poll, keyImage, seq).writeToBuffer()]));
      return;
    }
    final payload =
        Uint8List.fromList(_revokeMsg(poll, keyImage, seq).writeToBuffer());
    await _sendAnonVote(
      poll: poll,
      messageType: proto.MessageType.MT_POLL_REVOKE,
      payload: payload,
    );
  }

  // ── ANONYMOUS VOTES: THE RE-BROADCASTER IS GONE (2026-08-31, CUT) ──
  //
  // WHAT STOOD HERE. §11.4.8 (v3_0) did not let an anonymous vote go
  // directly to the members, but via a randomly chosen third node R from
  // the routing table: the bundle travelled as POLL_ANON_SUBMIT to R, R
  // packed every entry into its own outer frame (`V3FrameCodec.buildOuter`)
  // and sent it on under ITS device identifier, acknowledged via
  // POLL_ANON_SUBMIT_ACK. Part of it were `_selectReBroadcaster` (drew its
  // candidates from `routingTable.allPeers`), `_sendAnonSubmitAck` and the
  // two infra handlers at the end of the file.
  //
  // WHY IT DOES NOT MERELY FALL FOR LACK OF A CARRIER, BUT IS REJECTED.
  // `Cleona_Chat_Architecture_v4_1.md` §18.4.2 (Anonymity toward fellow
  // voters), literally:
  //
  //   "Forwarding via a randomly chosen third node that resends every
  //    vote blob under its own device identifier is not needed for this
  //    and would be worse: the third party would learn that device X
  //    voted."
  //
  // That is a decision AGAINST the construction, not merely the loss of
  // its carrier. Hence (T) and without replacement.
  //
  // WHAT V4.1 PROVIDES INSTEAD — AND WHAT OF IT IS MISSING. §18.4.2
  // decides (2026-08-08) option B as normative: anonymous votes do NOT run
  // via pairwise legs, but under an own mark family
  // `tag_vote = HKDF(pollId, "vote" || n)`, which all group members
  // subscribe to for the duration of the poll. This family is NOT built —
  // there is no producer for `tag_vote` in the tree. That is the open gap
  // of this section.
  //
  // WHAT APPLIES UNTIL THEN ALSO STANDS IN THE DOCUMENT: "Option A remains
  // the transition state until B is implemented — until then, the UI
  // must not assert an anonymity that the carrier does not deliver."
  // Option A is delivery via the normal pairwise legs: anonymous in the
  // RESULT DISPLAY (ring signature, key image), not towards the fellow
  // voters. Exactly that is what `_sendAnonPairwise` below achieves, and
  // the requirement on the UI is met:
  // `lib/ui/screens/poll_editor_screen.dart:296-315` shows
  // `poll_anonymity_scope_hint` for every anonymous poll — "Anonym in der
  // Ergebnisanzeige — auf Netzwerkebene koennen Teilnehmer derzeit
  // sehen, dass und wann du abgestimmt hast."
  //
  // So here there is NO silent switch to a weaker path: the weaker path
  // is the transition state named by the document, and it stands like
  // that in the UI.

  /// Distributes an anonymous vote (§18.4, transition state option A).
  Future<void> _sendAnonVote({
    required Poll poll,
    required proto.MessageType messageType,
    required Uint8List payload,
  }) async {
    final recipients = _pollRecipients(poll.groupId);
    if (recipients == null || recipients.isEmpty) return;

    // Channel special path taken over unchanged from the old version
    // (§18.3.3): subscribers vote only at the creator, the creator then
    // publishes the POLL_SNAPSHOT.
    final isChannel = _ctx.tallyAtCreator(poll.groupId);
    final effectiveRecipients =
        isChannel && poll.createdByHex != _ctx.identity.userIdHex
            ? [poll.createdByHex]
            : recipients.toList();

    await _sendAnonPairwise(poll, messageType, payload, effectiveRecipients);
  }

  /// Option A (§18.4.2): delivery via the normal pairwise legs.
  Future<void> _sendAnonPairwise(
    Poll poll,
    proto.MessageType messageType,
    Uint8List payload,
    List<String> recipients,
  ) async {
    final channel = _ctx.channels[poll.groupId];
    if (channel != null) {
      final channelIdBytes = hexToBytes(poll.groupId);
      for (final memberHex in recipients) {
        final contact = _ctx.contacts[memberHex];
        final m = channel.members[memberHex];
        final x25519Pk = contact?.x25519Pk ?? m?.x25519Pk;
        final mlKemPk = contact?.mlKemPk ?? m?.mlKemPk;
        if (x25519Pk == null || x25519Pk.isEmpty ||
            mlKemPk == null || mlKemPk.isEmpty) {
          continue;
        }
        await _ctx.sendToUser(
          recipientUserId: hexToBytes(memberHex),
          messageType: messageType,
          payload: payload,
          groupId: channelIdBytes,
        );
      }
      return;
    }
    for (final memberHex in recipients) {
      await _ctx.sendEncryptedPayload(
        hexToBytes(memberHex),
        messageType,
        payload,
        groupId: hexToBytes(poll.groupId), // B-3: see `_fanoutToEntity`
      );
    }
  }


  Future<void> _sendPollUpdate(Poll poll, proto.PollAction action,
      {List<PollOption>? addedOptions,
      List<int>? removedOptions,
      int? newDeadline}) async {
    final msg = proto.PollUpdateMsg()
      ..pollId = hexToBytes(poll.pollId)
      ..action = action
      ..updatedBy = _ctx.identity.userId
      ..updatedAt = Int64(DateTime.now().millisecondsSinceEpoch);
    if (addedOptions != null) {
      for (final o in addedOptions) {
        msg.addedOptions.add(proto.PollOptionMsg()
          ..optionId = o.optionId
          ..label = o.label
          ..dateStart = Int64(o.dateStart ?? 0)
          ..dateEnd = Int64(o.dateEnd ?? 0));
      }
    }
    if (removedOptions != null) msg.removedOptions.addAll(removedOptions);
    if (newDeadline != null) msg.newDeadline = Int64(newDeadline);
    if (action == proto.PollAction.POLL_ACTION_VOTE_BOX) {
      // §18.4.2 V-2 b: the new box goes only to the remaining members, all
      // of which showed bit 128 when the box was built.
      msg
        ..voteBoxSeed = hexToBytes(poll.voteBoxSeedHex!)
        ..voteBoxGeneration = poll.voteBoxGeneration;
      msg.voteBoxHolders.addAll(poll.voteBoxHolders.map(hexToBytes));
    }

    await _fanoutToEntity(poll.groupId, proto.MessageType.MT_POLL_UPDATE, msg.writeToBuffer(),
        withRoster: true);
  }

  Future<void> _broadcastPollSnapshot(Poll poll) async {
    final tally = pollManager.computeTally(poll.pollId);
    final msg = proto.PollSnapshotMsg()
      ..pollId = hexToBytes(poll.pollId)
      ..totalVotes = tally.totalVotes
      ..scaleAverage = tally.scaleAverage
      ..scaleCount = tally.scaleCount
      ..closed = poll.closed
      ..snapshotAt = Int64(DateTime.now().millisecondsSinceEpoch);
    if (poll.pollType == PollType.datePoll) {
      for (final entry in tally.dateCounts.entries) {
        msg.optionCounts.add(proto.OptionCountMsg()
          ..optionId = entry.key
          ..yesCount = entry.value[DateAvailability.yes] ?? 0
          ..maybeCount = entry.value[DateAvailability.maybe] ?? 0
          ..noCount = entry.value[DateAvailability.no] ?? 0);
      }
    } else {
      for (final entry in tally.optionCounts.entries) {
        msg.optionCounts.add(proto.OptionCountMsg()
          ..optionId = entry.key
          ..count = entry.value);
      }
    }
    await _fanoutToEntity(poll.groupId, proto.MessageType.MT_POLL_SNAPSHOT, msg.writeToBuffer());
  }

  void _startPollDeadlineTimer() {
    _pollDeadlineTimer?.cancel();
    _pollDeadlineTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      final closed = pollManager.enforceDeadlines();
      for (final id in closed) {
        final poll = pollManager.polls[id];
        if (poll != null && poll.createdByHex == _ctx.identity.userIdHex) {
          _sendPollUpdate(poll, proto.PollAction.POLL_ACTION_CLOSE);
          if (_ctx.tallyAtCreator(poll.groupId)) {
            _broadcastPollSnapshot(poll);
          }
        }
        onPollStateChanged?.call(id);
      }
      if (closed.isNotEmpty) _ctx.notifyStateChanged();
    });
  }

  // ── Business Logic (public API) ───────────────────────────────────

  Future<String> createPoll({
    required String question,
    String description = '',
    required PollType pollType,
    required List<PollOption> options,
    required PollSettings settings,
    required String groupIdHex,
  }) async {
    if (_ctx.reducedMode) {
      _log.warn('createPoll blocked: reducedMode active');
      return '';
    }
    if (_pollRecipients(groupIdHex) == null) {
      throw ArgumentError('Unknown group/channel $groupIdHex');
    }
    // §16.3, §18.3.3: a public channel offers no polls — its readers read
    // and do not write (S459 KS-3).
    if (_inPublicChannel(groupIdHex)) {
      _log.warn('createPoll refused: no polls in a public channel (§16.3) '
          '${groupIdHex.substring(0, 8)}');
      return '';
    }
    final channel = _ctx.channels[groupIdHex];
    if (channel != null && !_ctx.hasChannelPermission(channel, 'post')) {
      _log.warn('createPoll blocked: no post permission in channel');
      return '';
    }
    // §16.2.2: in announcement mode a member starts no poll.
    if (_ctx.groups.containsKey(groupIdHex) && !_ctx.mayPostInGroup(groupIdHex)) {
      _log.warn('createPoll blocked: announcement mode, this identity is a '
          'member');
      return '';
    }
    // §16.2.1, §18.4.3: on the shared key a vote carries its author's
    // signature — an anonymous poll cannot be built there.
    if (settings.anonymous && !_ctx.anonymousPollPossible(groupIdHex)) {
      _log.warn('createPoll refused: anonymous poll on the shared key '
          '(§16.2.1) in ${groupIdHex.substring(0, 8)}');
      throw StateError('anonymous poll not possible here (§16.2.1)');
    }
    final normalisedOptions = <PollOption>[];
    for (var i = 0; i < options.length; i++) {
      normalisedOptions.add(PollOption(
        optionId: i,
        label: options[i].label,
        dateStart: options[i].dateStart,
        dateEnd: options[i].dateEnd,
      ));
    }
    final poll = Poll(
      pollId: PollManager.generateUuid(),
      identityId: _ctx.identity.userIdHex,
      question: question,
      description: description,
      pollType: pollType,
      options: normalisedOptions,
      settings: settings,
      groupId: groupIdHex,
      createdByHex: _ctx.identity.userIdHex,
      createdByName: _ctx.displayName,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    // §18.4.2 option B: a box when every member can read one — otherwise the
    // poll runs as option A and its card says so.
    if (settings.anonymous && voteBoxPossible(groupIdHex)) _box!.build(poll);
    pollManager.createPoll(poll);

    // S459 KS-2 (§9.1, §16.2.3): the own card is the post that carries the
    // poll — `resting` until it is sent, then the state of its placing on the
    // shared key or of its legs. Until S459 it was created `delivered`, a
    // state no receipt had given (field, 08.12. 22:17: ✓ under a post that
    // was "not placed").
    UiMessage? card;
    if (_ctx.conversations.containsKey(groupIdHex)) {
      card = UiMessage(
        id: bytesToHex(SodiumFFI().randomBytes(16)),
        conversationId: groupIdHex,
        senderNodeIdHex: _ctx.identity.userIdHex,
        text: '${_ctx.displayName}: ${poll.question}',
        timestamp: DateTime.fromMillisecondsSinceEpoch(poll.createdAt),
        type: UiMessageType.pollCreate,
        status: MessageStatus.resting,
        isOutgoing: true,
        pollId: poll.pollId,
      );
      _ctx.addMessageToConversation(groupIdHex, card,
          isGroup: _ctx.groups.containsKey(groupIdHex),
          isChannel: _ctx.channels.containsKey(groupIdHex));
    }

    await _sendPollCreate(poll, card: card);
    onPollCreated?.call(poll.pollId, groupIdHex, poll.question);
    _ctx.notifyStateChanged();
    return poll.pollId;
  }

  Future<bool> submitPollVote({
    required String pollId,
    List<int>? selectedOptions,
    Map<int, DateAvailability>? dateResponses,
    int? scaleValue,
    String? freeText,
  }) async {
    if (_ctx.reducedMode) {
      _log.warn('submitPollVote blocked: reducedMode active');
      return false;
    }
    final poll = pollManager.polls[pollId];
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    // §18.3.4 rule 1: a vote cast after the deadline does not count — it
    // is not sent either, also before the deadline tick closes the poll.
    if (poll == null || !PollManager.openForVoting(poll, nowMs)) return false;
    if (_votePublicRefused(poll, 'submitPollVote')) return false;
    if (poll.settings.anonymous) {
      throw StateError('Use submitPollVoteAnonymous for anonymous polls');
    }
    final vote = PollVoteRecord(
      pollId: pollId,
      voterIdHex: _ctx.identity.userIdHex,
      voterName: _ctx.displayName,
      selectedOptions: selectedOptions ?? [],
      dateResponses: dateResponses ?? {},
      scaleValue: scaleValue ?? 0,
      freeText: freeText ?? '',
      votedAt: nowMs,
    );
    if (!pollManager.recordVote(vote)) return false;
    await _sendPollVoteNonAnonymous(poll, vote);

    if (_ctx.tallyAtCreator(poll.groupId) &&
        poll.createdByHex == _ctx.identity.userIdHex) {
      await _broadcastPollSnapshot(poll);
    }
    onPollTallyUpdated?.call(pollId);
    _ctx.notifyStateChanged();
    return true;
  }

  Future<bool> submitPollVoteAnonymous({
    required String pollId,
    List<int>? selectedOptions,
    Map<int, DateAvailability>? dateResponses,
    int? scaleValue,
    String? freeText,
  }) async {
    if (_ctx.reducedMode) {
      _log.warn('submitPollVoteAnonymous blocked: reducedMode active');
      return false;
    }
    final poll = pollManager.polls[pollId];
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    // §18.3.4 rule 1: checked here, before the old vote is revoked — the
    // result of recordVote below does not stop the send on this path.
    if (poll == null || !PollManager.openForVoting(poll, nowMs)) return false;
    if (_votePublicRefused(poll, 'submitPollVoteAnonymous')) return false;
    if (!poll.settings.anonymous) {
      throw StateError('Poll is not configured as anonymous');
    }

    final vote = PollVoteRecord(
      pollId: pollId,
      voterIdHex: '',
      voterName: '',
      selectedOptions: selectedOptions ?? [],
      dateResponses: dateResponses ?? {},
      scaleValue: scaleValue ?? 0,
      freeText: freeText ?? '',
      votedAt: nowMs,
      anonymous: true,
    );

    final ring = _ringForEntity(poll.groupId);
    final keyImage = LinkableRingSignature.deriveKeyImage(
      signerSk: _ctx.identity.ed25519SecretKey,
      signerPk: _ctx.identity.ed25519PublicKey,
      context: hexToBytes(pollId),
    );
    final keyImageHex = bytesToHex(keyImage);

    final seen = anonymousKeyImages.putIfAbsent(pollId, () => {});
    final pendingKey = '$pollId:$keyImageHex';
    var needsRevoke = false;
    // §18.4.4: every own anonymous vote and withdrawal carries the next
    // counter. On the box (option B) the higher counter replaces the older
    // vote, so a change needs no withdrawal; over pairwise legs (option A)
    // a 4.2.10 peer still needs it.
    var revokeSeq = 0;
    if (seen.contains(keyImageHex)) {
      if (!poll.settings.allowVoteChange) return false;
      final pending = _pendingAnonVoteSends.remove(pendingKey);
      pending?.cancel();
      needsRevoke = pending == null && poll.voteBoxSeedHex == null;
      if (needsRevoke) revokeSeq = ++poll.ownVoteSeq;
      pollManager.revokeAnonymousVote(pollId, keyImageHex);
      seen.remove(keyImageHex);
    }
    final own = PollVoteRecord(
      pollId: pollId,
      voterIdHex: keyImageHex,
      voterName: '',
      selectedOptions: vote.selectedOptions,
      dateResponses: vote.dateResponses,
      scaleValue: vote.scaleValue,
      freeText: vote.freeText,
      votedAt: vote.votedAt,
      anonymous: true,
      voteSeq: ++poll.ownVoteSeq,
    );
    poll.revokedSeq.remove(keyImageHex);
    pollManager.recordVote(own);
    pollManager.persistPoll(pollId);
    seen.add(keyImageHex);

    ring.length;

    Future<void> sendNow() async {
      try {
        if (needsRevoke) await _sendPollVoteRevoke(poll, keyImage, revokeSeq);
        await _sendPollVoteAnonymous(poll, own);
      } catch (e) {
        _log.warn('Anonymous vote send failed: $e');
      }
    }

    final jitter = _anonVoteJitter();
    if (jitter == Duration.zero) {
      await sendNow();
    } else {
      _pendingAnonVoteSends[pendingKey] = Timer(jitter, () {
        _pendingAnonVoteSends.remove(pendingKey);
        sendNow();
      });
    }
    onPollTallyUpdated?.call(pollId);
    _ctx.notifyStateChanged();
    return true;
  }

  Duration _anonVoteJitter() {
    final maxMs = _ctx.moderationConfig.anonVoteJitterMax.inMilliseconds;
    if (maxMs <= 0) return Duration.zero;
    final b = SodiumFFI().randomBytes(4);
    final v = ((b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3]) & 0x7fffffff;
    return Duration(milliseconds: v % maxMs);
  }

  Future<bool> revokePollVoteAnonymous(String pollId) async {
    if (_ctx.reducedMode) {
      _log.warn('revokePollVoteAnonymous blocked: reducedMode active');
      return false;
    }
    final poll = pollManager.polls[pollId];
    if (poll == null || !poll.settings.anonymous) return false;
    final keyImage = LinkableRingSignature.deriveKeyImage(
      signerSk: _ctx.identity.ed25519SecretKey,
      signerPk: _ctx.identity.ed25519PublicKey,
      context: hexToBytes(pollId),
    );
    final keyImageHex = bytesToHex(keyImage);
    if (!(anonymousKeyImages[pollId]?.contains(keyImageHex) ?? false)) {
      return false;
    }
    final pending = _pendingAnonVoteSends.remove('$pollId:$keyImageHex');
    pending?.cancel();
    final seq = ++poll.ownVoteSeq;
    poll.revokedSeq[keyImageHex] = seq;
    pollManager.revokeAnonymousVote(pollId, keyImageHex);
    anonymousKeyImages[pollId]?.remove(keyImageHex);
    // On the box the withdrawal replaces the own entry even when the vote
    // never left (the box may hold an earlier one); over legs only a sent
    // vote needs one.
    if (pending == null || poll.voteBoxSeedHex != null) {
      await _sendPollVoteRevoke(poll, keyImage, seq);
    }
    onPollTallyUpdated?.call(pollId);
    _ctx.notifyStateChanged();
    return true;
  }

  Future<bool> updatePoll(String pollId, {
    bool? close,
    bool? reopen,
    List<PollOption>? addOptions,
    List<int>? removeOptions,
    int? newDeadline,
    bool delete = false,
  }) async {
    if (_ctx.reducedMode) {
      _log.warn('updatePoll blocked: reducedMode active');
      return false;
    }
    final poll = pollManager.polls[pollId];
    if (poll == null) return false;
    final group = _ctx.groups[poll.groupId];
    final channel = _ctx.channels[poll.groupId];
    final role = group?.members[_ctx.identity.userIdHex]?.role ??
        channel?.members[_ctx.identity.userIdHex]?.role;
    final isCreator = poll.createdByHex == _ctx.identity.userIdHex;
    final isAdmin = role == 'owner' || role == 'admin';
    if (!isCreator && !isAdmin) return false;

    if (delete) {
      pollManager.deletePoll(pollId);
      await _sendPollUpdate(poll, proto.PollAction.POLL_ACTION_DELETE);
      if (SystemChannels.isSystemChannel(poll.groupId)) {
        final conv = _ctx.conversations[poll.groupId];
        _ctx.ensureLoaded(poll.groupId);
        conv?.messages.removeWhere((m) => m.pollId == pollId);
      }
      onPollStateChanged?.call(pollId);
      _ctx.notifyStateChanged();
      _ctx.saveConversations();
      return true;
    }
    if (close == true) {
      pollManager.closePoll(pollId);
      await _sendPollUpdate(poll, proto.PollAction.POLL_ACTION_CLOSE);
      if (_ctx.tallyAtCreator(poll.groupId)) {
        await _broadcastPollSnapshot(poll);
      }
    }
    if (reopen == true) {
      pollManager.reopenPoll(pollId);
      await _sendPollUpdate(poll, proto.PollAction.POLL_ACTION_REOPEN);
    }
    if (addOptions != null && addOptions.isNotEmpty) {
      pollManager.addOptions(pollId, addOptions);
      await _sendPollUpdate(poll, proto.PollAction.POLL_ACTION_ADD_OPTIONS,
          addedOptions: addOptions);
    }
    if (removeOptions != null && removeOptions.isNotEmpty) {
      pollManager.removeOptions(pollId, removeOptions);
      await _sendPollUpdate(poll, proto.PollAction.POLL_ACTION_REMOVE_OPTIONS,
          removedOptions: removeOptions);
    }
    if (newDeadline != null) {
      pollManager.extendDeadline(pollId, newDeadline);
      await _sendPollUpdate(poll, proto.PollAction.POLL_ACTION_EXTEND_DEADLINE,
          newDeadline: newDeadline);
    }
    onPollStateChanged?.call(pollId);
    _ctx.notifyStateChanged();
    return true;
  }

  // ── THE TWO INFRA HANDLERS ARE GONE (2026-08-31, CUT) ─────────
  //
  // `handleIncomingPollAnonSubmit` was the counterpart of the
  // re-broadcaster: it accepted the POLL_ANON_SUBMIT bundle and produced
  // for every entry a new outer V3 frame under the OWN device identifier
  // (`V3FrameCodec.buildOuter` + `node.sendToDevice`).
  // `handleIncomingPollAnonSubmitAck` acknowledged that back. Both are
  // dropped with the construction (§18.4.2, the justification stands above
  // at `_sendAnonVote`).
  //
  // CALLERS OUTSIDE THIS FILE, measured 2026-08-31:
  // `lib/core/service/cleona_service_pure.dart:314-328` passes both
  // through. These forwardings die along — they lie in a foreign file and
  // are reported, not removed here.

  // ── V3 Application Frame Handlers ────────────────────────────────

  void handlePollCreate(HarvestEvent event) {
    try {
      final msg = proto.PollCreateMsg.fromBuffer(event.payload);
      final senderHex = bytesToHex(Uint8List.fromList(event.senderUserId));
      final poll = _decodePollCreate(msg, senderHex: senderHex);

      if (_pollRecipients(poll.groupId) == null) {
        _log.debug('POLL_CREATE for unknown entity ${poll.groupId.substring(0, 8)}, ignoring');
        return;
      }
      if (_fromNonMember(poll.groupId, senderHex)) {
        _log.warn('POLL_CREATE from non-member ${senderHex.substring(0, 8)} '
            'in ${poll.groupId.substring(0, 8)} — dropped');
        return;
      }

      if (pollManager.polls.containsKey(poll.pollId)) {
        _log.debug('Duplicate POLL_CREATE ${poll.pollId.substring(0, 8)}');
        return;
      }
      pollManager.createPoll(poll);

      if (_ctx.conversations.containsKey(poll.groupId)) {
        final name = _ctx.contacts[senderHex]?.displayName ?? msg.createdByName;
        _ctx.addMessageToConversation(poll.groupId, UiMessage(
          id: bytesToHex(SodiumFFI().randomBytes(16)),
          conversationId: poll.groupId,
          senderNodeIdHex: senderHex,
          text: '$name: ${poll.question}',
          timestamp: DateTime.fromMillisecondsSinceEpoch(poll.createdAt),
          type: UiMessageType.pollCreate,
          status: MessageStatus.delivered,
          isOutgoing: false,
          pollId: poll.pollId,
        ), isGroup: _ctx.groups.containsKey(poll.groupId), isChannel: _ctx.channels.containsKey(poll.groupId));
      }

      onPollCreated?.call(poll.pollId, poll.groupId, poll.question);
      _ctx.notifyStateChanged();
      _log.info('Received POLL_CREATE ${poll.pollId.substring(0, 8)} from ${senderHex.substring(0, 8)}');
    } catch (e) {
      _log.warn('handlePollCreate: $e (sender=${_hexShort(Uint8List.fromList(event.senderUserId))} device=${_hexShort(event.senderDeviceId)})');
    }
  }

  void handlePollVote(HarvestEvent event) {
    try {
      final msg = proto.PollVoteMsg.fromBuffer(event.payload);
      final senderHex = bytesToHex(Uint8List.fromList(event.senderUserId));
      final pollIdHex = bytesToHex(Uint8List.fromList(msg.pollId));
      final poll = pollManager.polls[pollIdHex];
      if (poll == null) {
        _log.debug('POLL_VOTE for unknown poll $pollIdHex');
        return;
      }
      if (_fromNonMember(poll.groupId, senderHex)) {
        _log.warn('POLL_VOTE from non-member ${senderHex.substring(0, 8)} '
            'in ${poll.groupId.substring(0, 8)} — dropped');
        return;
      }
      if (poll.settings.anonymous) {
        _log.warn('Ignoring non-anonymous POLL_VOTE on anonymous poll $pollIdHex');
        return;
      }
      final record = _decodePollVote(msg, voterIdHex: senderHex, anonymous: false);
      if (pollManager.recordVote(record)) {
        onPollTallyUpdated?.call(pollIdHex);
        _ctx.notifyStateChanged();

        if (_ctx.tallyAtCreator(poll.groupId) &&
            poll.createdByHex == _ctx.identity.userIdHex) {
          _broadcastPollSnapshot(poll);
        }
      }
    } catch (e) {
      _log.warn('handlePollVote: $e (sender=${_hexShort(Uint8List.fromList(event.senderUserId))} device=${_hexShort(event.senderDeviceId)})');
    }
  }

  void handlePollVoteAnonymous(HarvestEvent event) {
    try {
      final msg = proto.PollVoteAnonymousMsg.fromBuffer(event.payload);
      final pollIdHex = bytesToHex(Uint8List.fromList(msg.pollId));
      final poll = pollManager.polls[pollIdHex];
      if (poll == null) return;
      if (!poll.settings.anonymous) {
        _log.warn('POLL_VOTE_ANONYMOUS for non-anonymous poll, dropping');
        return;
      }
      // The ring travels in the vote and proves nothing about membership;
      // the leg it arrives on does (§16.2.2).
      final senderHex = bytesToHex(Uint8List.fromList(event.senderUserId));
      if (_fromNonMember(poll.groupId, senderHex)) {
        _log.warn('POLL_VOTE_ANONYMOUS from non-member '
            '${senderHex.substring(0, 8)} in ${poll.groupId.substring(0, 8)} '
            '— dropped');
        return;
      }
      _takeAnonymous(poll, msg);
    } catch (e) {
      _log.warn('handlePollVoteAnonymous: $e (sender=${_hexShort(Uint8List.fromList(event.senderUserId))} device=${_hexShort(event.senderDeviceId)})');
    }
  }

  /// Takes an anonymous vote — from a pairwise leg (option A) or out of the
  /// vote box (option B, no sender): the ring must be the member list, the
  /// ring signature must hold, and per key image the highest `voteSeq`
  /// stands (§18.4.4).
  void _takeAnonymous(Poll poll, proto.PollVoteAnonymousMsg msg) {
    final pollIdHex = poll.pollId;
    {
      final ring = msg.ringMembers.map((e) => Uint8List.fromList(e)).toList();
      // §18.4.3: "In a group the ring is well-defined: the member list." A
      // key image is one per signing key (§18.4.1) — over keys of its own
      // making a member would cast one vote per key. Every key of the ring
      // must therefore be a member's as this device knows them; a ring that
      // leaves members out narrows only the voter's own anonymity set.
      final members = {
        for (final pk in _ringForEntity(poll.groupId)) bytesToHex(pk),
      };
      if (ring.isEmpty || ring.any((pk) => !members.contains(bytesToHex(pk)))) {
        _log.warn('POLL_VOTE_ANONYMOUS over a ring with a key outside the '
            'member list of ${poll.groupId.substring(0, 8)} — dropped');
        return;
      }
      final keyImage = Uint8List.fromList(msg.keyImage);
      final keyImageHex = bytesToHex(keyImage);
      final payload = Uint8List.fromList(msg.encryptedChoice);

      final context = hexToBytes(pollIdHex);
      final valid = LinkableRingSignature.verify(
        message: payload,
        context: context,
        keyImage: keyImage,
        ringMembers: ring,
        signature: Uint8List.fromList(msg.ringSignature),
      );
      if (!valid) {
        _log.warn('Ring signature invalid for poll $pollIdHex, dropping');
        return;
      }

      final seq = msg.voteSeq.toInt();
      // §18.4.4 rule 3: a withdrawal with this or a higher counter stands.
      if (seq > 0 && seq <= (poll.revokedSeq[keyImageHex] ?? 0)) {
        _log.debug('Anonymous vote of $pollIdHex below its withdrawal — dropped');
        return;
      }
      final seen = anonymousKeyImages.putIfAbsent(pollIdHex, () => {});
      if (seen.contains(keyImageHex) && !poll.settings.allowVoteChange) {
        _log.debug('Duplicate key image for $pollIdHex, dropping');
        return;
      }

      final voteMsg = proto.PollVoteMsg.fromBuffer(payload);
      final record = _decodePollVote(voteMsg, voterIdHex: keyImageHex, anonymous: true);
      final counted = pollManager.recordVote(PollVoteRecord(
        pollId: record.pollId,
        voterIdHex: keyImageHex,
        voterName: '',
        selectedOptions: record.selectedOptions,
        dateResponses: record.dateResponses,
        scaleValue: record.scaleValue,
        freeText: record.freeText,
        votedAt: record.votedAt,
        anonymous: true,
        voteSeq: seq,
      ));
      // A vote that does not count leaves no key image: the set says "a vote
      // of this key image is counted", as init() rebuilds it from the stored
      // votes and handlePollRevoke clears it.
      if (!counted) return;
      seen.add(keyImageHex);
      onPollTallyUpdated?.call(pollIdHex);
      _ctx.notifyStateChanged();
    }
  }

  /// Takes a withdrawal (§18.4.4 rule 3) — from a leg or out of the box. A
  /// vote of the same key image with a higher counter stays.
  void _takeRevoke(Poll poll, proto.PollVoteRevokeMsg msg) {
    final pollIdHex = poll.pollId;
    final ring = msg.ringMembers.map((e) => Uint8List.fromList(e)).toList();
    final keyImage = Uint8List.fromList(msg.keyImage);
    final keyImageHex = bytesToHex(keyImage);
    final valid = LinkableRingSignature.verify(
      message: Uint8List.fromList('revoke'.codeUnits),
      context: hexToBytes(pollIdHex),
      keyImage: keyImage,
      ringMembers: ring,
      signature: Uint8List.fromList(msg.ringSignature),
    );
    if (!valid) {
      _log.warn('Revoke signature invalid for poll $pollIdHex, dropping');
      return;
    }
    final seq = msg.voteSeq.toInt();
    if (seq > 0) {
      final standing = poll.votes[keyImageHex]?.voteSeq ?? 0;
      if (standing >= seq) return; // a later vote stands
      if (seq <= (poll.revokedSeq[keyImageHex] ?? 0)) return; // known
      poll.revokedSeq[keyImageHex] = seq;
      pollManager.persistPoll(pollIdHex);
    }
    if (pollManager.revokeAnonymousVote(pollIdHex, keyImageHex)) {
      anonymousKeyImages[pollIdHex]?.remove(keyImageHex);
      onPollTallyUpdated?.call(pollIdHex);
      _ctx.notifyStateChanged();
    }
  }

  void handlePollUpdate(HarvestEvent event) {
    try {
      final msg = proto.PollUpdateMsg.fromBuffer(event.payload);
      final senderHex = bytesToHex(Uint8List.fromList(event.senderUserId));
      final pollIdHex = bytesToHex(Uint8List.fromList(msg.pollId));
      final poll = pollManager.polls[pollIdHex];
      if (poll == null) return;

      final group = _ctx.groups[poll.groupId];
      final channel = _ctx.channels[poll.groupId];
      final role = group?.members[senderHex]?.role ?? channel?.members[senderHex]?.role;
      final isCreator = senderHex == poll.createdByHex;
      final isAdmin = role == 'owner' || role == 'admin';
      if (!isCreator && !isAdmin) {
        _log.warn('POLL_UPDATE from non-privileged ${senderHex.substring(0, 8)}, ignoring');
        // §16.2.2 (D-152): an admin of a newer member state — the change
        // waits for it.
        _ctx.roleRefused(poll.groupId, event);
        return;
      }

      switch (msg.action) {
        case proto.PollAction.POLL_ACTION_CLOSE:
          pollManager.closePoll(pollIdHex);
          break;
        case proto.PollAction.POLL_ACTION_REOPEN:
          pollManager.reopenPoll(pollIdHex);
          break;
        case proto.PollAction.POLL_ACTION_ADD_OPTIONS:
          pollManager.addOptions(
              pollIdHex,
              msg.addedOptions
                  .map((o) => PollOption(
                        optionId: -1,
                        label: o.label,
                        dateStart: o.dateStart.toInt() == 0 ? null : o.dateStart.toInt(),
                        dateEnd: o.dateEnd.toInt() == 0 ? null : o.dateEnd.toInt(),
                      ))
                  .toList());
          break;
        case proto.PollAction.POLL_ACTION_REMOVE_OPTIONS:
          pollManager.removeOptions(pollIdHex, msg.removedOptions.toList());
          break;
        case proto.PollAction.POLL_ACTION_EXTEND_DEADLINE:
          pollManager.extendDeadline(pollIdHex, msg.newDeadline.toInt());
          break;
        case proto.PollAction.POLL_ACTION_DELETE:
          if (SystemChannels.isSystemChannel(poll.groupId)) {
            final conv = _ctx.conversations[poll.groupId];
            _ctx.ensureLoaded(poll.groupId);
            conv?.messages.removeWhere((m) => m.pollId == pollIdHex);
          }
          pollManager.deletePoll(pollIdHex);
          _ctx.saveConversations();
          break;
        case proto.PollAction.POLL_ACTION_VOTE_BOX:
          // §18.4.2 V-2 b: a member left — the new box replaces the old one
          // and this member leaves its entry again into it.
          final holders = [
            for (final h in msg.voteBoxHolders)
              if (holderOf(h) != null) bytesToHex(Uint8List.fromList(h)),
          ];
          if (!poll.settings.anonymous ||
              msg.voteBoxSeed.length != 32 ||
              holders.length < 2 ||
              msg.voteBoxGeneration <= poll.voteBoxGeneration) {
            break;
          }
          poll
            ..voteBoxSeedHex = bytesToHex(Uint8List.fromList(msg.voteBoxSeed))
            ..voteBoxHolders = holders
            ..voteBoxGeneration = msg.voteBoxGeneration
            ..voteBoxLastLaid = 0;
          pollManager.persistPoll(pollIdHex);
          unawaited(_layOwn(poll));
          break;
        default:
          break;
      }
      onPollStateChanged?.call(pollIdHex);
      _ctx.notifyStateChanged();
    } catch (e) {
      _log.warn('handlePollUpdate: $e (sender=${_hexShort(Uint8List.fromList(event.senderUserId))} device=${_hexShort(event.senderDeviceId)})');
    }
  }

  void handlePollSnapshot(HarvestEvent event) {
    try {
      final msg = proto.PollSnapshotMsg.fromBuffer(event.payload);
      final pollIdHex = bytesToHex(Uint8List.fromList(msg.pollId));
      final poll = pollManager.polls[pollIdHex];
      if (poll == null) return;

      final senderHex = bytesToHex(Uint8List.fromList(event.senderUserId));
      if (senderHex != poll.createdByHex) {
        _log.warn('POLL_SNAPSHOT from non-creator, ignoring');
        return;
      }

      final optionCounts = <int, int>{};
      final dateCounts = <int, Map<DateAvailability, int>>{};
      for (final oc in msg.optionCounts) {
        if (oc.yesCount + oc.maybeCount + oc.noCount > 0) {
          dateCounts[oc.optionId] = {
            DateAvailability.yes: oc.yesCount,
            DateAvailability.maybe: oc.maybeCount,
            DateAvailability.no: oc.noCount,
          };
        } else {
          optionCounts[oc.optionId] = oc.count;
        }
      }

      poll.cachedSnapshot = PollSnapshotCache(
        pollId: pollIdHex,
        totalVotes: msg.totalVotes,
        optionCounts: optionCounts,
        dateCounts: dateCounts,
        scaleAverage: msg.scaleAverage,
        scaleCount: msg.scaleCount,
        closed: msg.closed,
        snapshotAt: msg.snapshotAt.toInt(),
      );
      if (msg.closed && !poll.closed) poll.closed = true;
      poll.updatedAt = DateTime.now().millisecondsSinceEpoch;
      pollManager.save();

      onPollTallyUpdated?.call(pollIdHex);
      _ctx.notifyStateChanged();
    } catch (e) {
      _log.warn('handlePollSnapshot: $e (sender=${_hexShort(Uint8List.fromList(event.senderUserId))} device=${_hexShort(event.senderDeviceId)})');
    }
  }

  void handlePollRevoke(HarvestEvent event) {
    try {
      final msg = proto.PollVoteRevokeMsg.fromBuffer(event.payload);
      final pollIdHex = bytesToHex(Uint8List.fromList(msg.pollId));
      final poll = pollManager.polls[pollIdHex];
      if (poll == null) return;
      _takeRevoke(poll, msg);
    } catch (e) {
      _log.warn('handlePollRevoke: $e (sender=${_hexShort(Uint8List.fromList(event.senderUserId))} device=${_hexShort(event.senderDeviceId)})');
    }
  }

  // ── Private helpers ───────────────────────────────────────────────

  /// Short form for log lines. Tolerates `null` since the device identifier
  /// is optional (§14.1: the V4.1 path knows no device) — a log line is no
  /// reason to insert an untruth.
  static String _hexShort(Uint8List? bytes) {
    if (bytes == null) return 'no-device';
    final n = bytes.length < 4 ? bytes.length : 4;
    final sb = StringBuffer();
    for (var i = 0; i < n; i++) {
      sb.write(bytes[i].toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }
}
