// Group pairs in private channels (v4_2 §4.3 "`s_AB` for co-members who are
// not contacts … of a group or private channel (§16.2)", §16.2.2, D-36).
//
// The same mechanism as for groups (`cleona_service_group_pairs.dart`), with
// the channel identifier as the group identifier of the pair:
//  * the invitation leg to each subscriber carries `s_AB` for every pair the
//    invitation makes co-members (`ChannelInvite.pair_seeds`), and every
//    member's address as the member itself signed it for this channel;
//  * a subscriber signs its own entry when the first invitation arrives (a
//    channel has no separate join step) and sends it to the inviter as
//    `GROUP_JOIN`; the inviter passes it on in the next update;
//  * with a co-subscriber's checked entry and the waiting seed the mailbox
//    forms the pair. Where two members share several groups or channels the
//    mailbox takes the seed of the smallest identifier (`GroupPair.pairRandom`)
//    — one rule across both, because a channel identifier is just another
//    group identifier there; it moves to a newly shared smaller one only
//    once it has heard the co-member under it (§4.3, D-131).
//
// 4.2.3 (D-21): `pair_seeds` is a new field — an older device keeps it as an
// unknown field and ignores it; the entry fields of `GroupMember` are read
// by its group path only. A `GROUP_JOIN` naming a channel finds no group
// there and is discarded after its receipt.

part of 'cleona_service.dart';

extension CleonaServiceChannelPairs on CleonaService {
  /// [m] on the wire; with its signed entry only when [full].
  proto.GroupMember _channelMemberWire(ChannelMemberInfo m,
      {required bool full}) {
    final w = proto.GroupMember()
      ..nodeId = hexToBytes(m.nodeIdHex)
      ..displayName = m.displayName
      ..role = m.role
      ..ed25519PublicKey = m.ed25519Pk ?? Uint8List(0)
      ..x25519PublicKey = m.x25519Pk ?? Uint8List(0)
      ..mlKemPublicKey = m.mlKemPk ?? Uint8List(0);
    if (full && m.hasSignedEntry) {
      w
        ..address = m.address!
        ..addressSigEd25519 = m.addressSigEd25519!
        ..addressSigMlDsa = m.addressSigMlDsa!;
      if (m.neighbours != null) w.neighbours = m.neighbours!;
    }
    return w;
  }

  /// Signs the own entry of [c] with the current keys of this identity's
  /// post box. `false`: no mailbox, or not a member.
  bool _channelOwnEntrySign(ChannelInfo c) {
    final p = myceliumMailbox;
    final me = c.members[identity.userIdHex];
    if (p == null || me == null) return false;
    final e = groupMemberSign(p.identity.postBox, hexToBytes(c.channelIdHex));
    me
      ..address = e.address
      ..addressSigEd25519 = e.ed
      ..addressSigMlDsa = e.dsa
      ..neighbours = groupMemberNeighboursWire(p.ownNeighbours);
    return true;
  }

  /// The checked entry of [m] for [channelIdHex] into [into]; `false` if it
  /// does not prove itself (the member's own signature over this channel,
  /// its identifier the member's UserID).
  bool _channelEntryTake(
      String channelIdHex, proto.GroupMember m, ChannelMemberInfo into) {
    final a = groupMemberCheck(hexToBytes(channelIdHex),
        Uint8List.fromList(m.address), Uint8List.fromList(m.addressSigEd25519),
        Uint8List.fromList(m.addressSigMlDsa));
    if (a == null || bytesToHex(a.identifier) != into.nodeIdHex) return false;
    into
      ..address = Uint8List.fromList(m.address)
      ..addressSigEd25519 = Uint8List.fromList(m.addressSigEd25519)
      ..addressSigMlDsa = Uint8List.fromList(m.addressSigMlDsa)
      ..neighbours = m.neighbours.isEmpty
          ? into.neighbours
          : Uint8List.fromList(m.neighbours);
    return true;
  }

  /// The entries of an arriving invitation into [members] — a full one only
  /// if it proves itself, a compact one keeps what [old] held.
  void _channelEntriesTake(proto.ChannelInvite invite,
      Map<String, ChannelMemberInfo> members, ChannelInfo? old) {
    final cid = invite.channelId.hex;
    for (final w in invite.members) {
      final info = members[w.nodeId.hex];
      if (info == null) continue;
      final prev = old?.members[info.nodeIdHex];
      if (w.address.isNotEmpty && _channelEntryTake(cid, w, info)) continue;
      if (prev != null && prev.hasSignedEntry) {
        info
          ..address = prev.address
          ..addressSigEd25519 = prev.addressSigEd25519
          ..addressSigMlDsa = prev.addressSigMlDsa
          ..neighbours = prev.neighbours;
      }
    }
  }

  /// A LATE invitation (epoch not above [c]'s) decides nothing, but a
  /// self-signed entry it carries for a member [c] holds without one is
  /// taken — as for a group (§16.2.2). Returns how many were taken.
  int _channelLateEntriesTake(proto.ChannelInvite invite, ChannelInfo c) {
    var taken = 0;
    for (final w in invite.members) {
      final held = c.members[w.nodeId.hex];
      if (w.address.isEmpty || held == null || held.hasSignedEntry) continue;
      if (_channelEntryTake(c.channelIdHex, w, held)) taken++;
    }
    return taken;
  }

  /// The seeds of a LATE leg (§4.3, §16.2.2; S457 LC-9): a seed is a one-time
  /// secret, not state — an update overtaken in transport may be the only
  /// copy of this identity's `s_AB` with the members it names. Taken for
  /// members [members] still holds, never over a seed that waits or a pair
  /// that already carries the group: both come from a newer update, and an
  /// older seed over them would give the two sides different `s_AB`.
  int _lateSeedsTake(List<int> entityId, List<proto.GroupPairSeed> pairSeeds,
      Set<String> members) {
    final p = myceliumMailbox;
    if (p == null) return 0;
    final gid = Uint8List.fromList(entityId);
    var n = 0;
    for (final s in pairSeeds) {
      final mid = s.memberId.hex;
      if (mid == identity.userIdHex || !members.contains(mid)) continue;
      final id = Uint8List.fromList(s.memberId);
      if (p.groupPairSeedHeld(gid, id)) continue;
      p.groupPairSeed(gid, id, Uint8List.fromList(s.seed));
      n++;
    }
    return n;
  }

  /// The members a LATE invitation [invite] names, where its list proves
  /// itself as the sender's signed state (S462 LCE-1): the canonical hash
  /// over [members] at its epoch is the one it carries, the sender's Ed25519
  /// signature [senderEd25519Pk] holds over it, and so does its ML-DSA
  /// signature where the sender's key is known. Empty otherwise — a list
  /// without a signature, or with one that does not hold, names nobody.
  Set<String> _channelLateNamed(proto.ChannelInvite invite,
      Map<String, ChannelMemberInfo> members, String senderHex,
      Uint8List? senderEd25519Pk) {
    final hash = Uint8List.fromList(invite.membershipHash);
    final sigEd = Uint8List.fromList(invite.membershipSigEd25519);
    final sigMl = Uint8List.fromList(invite.membershipSigMlDsa);
    if (hash.isEmpty || sigEd.isEmpty) return const {};
    if (senderEd25519Pk == null || senderEd25519Pk.isEmpty) return const {};
    final expected = _computeChannelMembershipHash(
        invite.membershipEpoch.toInt(), invite.channelId.hex, members);
    if (!constantTimeEquals(hash, expected)) return const {};
    if (!SodiumFFI().verifyEd25519(hash, sigEd, senderEd25519Pk)) {
      return const {};
    }
    final mlPk = _contacts[senderHex]?.mlDsaPk;
    if (sigMl.isNotEmpty &&
        mlPk != null &&
        mlPk.isNotEmpty &&
        !OqsFFI().mlDsaVerify(hash, sigMl, mlPk)) {
      return const {};
    }
    return members.keys.toSet();
  }

  /// The seeds of an invitation for THIS identity wait in the mailbox until
  /// the pair can be formed.
  void _channelPairSeedsTake(proto.ChannelInvite invite, ChannelInfo c) {
    final p = myceliumMailbox;
    if (p == null) return;
    final cid = Uint8List.fromList(invite.channelId);
    for (final s in invite.pairSeeds) {
      final mid = s.memberId.hex;
      if (mid == identity.userIdHex || !c.members.containsKey(mid)) continue;
      p.groupPairSeed(
          cid, Uint8List.fromList(s.memberId), Uint8List.fromList(s.seed));
    }
  }

  /// Brings the group pairs of [c] in line with its member state: members
  /// gone end their pair for this channel; with the own signed entry a pair
  /// is formed with every co-member that is not a contact and has a checked
  /// entry and a seed.
  void _channelPairsSync(ChannelInfo c) {
    final p = myceliumMailbox;
    if (p == null) return;
    final cid = hexToBytes(c.channelIdHex);
    final me = c.members[identity.userIdHex];
    if (me == null) {
      p.groupPairLeave(cid);
      return;
    }
    // A short list names owner and admins only (§16.2.2): it cannot tell a
    // stale waiting seed from one a late leg left for a subscriber it does
    // not name (S462 LCE-1). Pairs end as before; waiting seeds stay until
    // the complete list or the leaving.
    final ended = p.groupPairLeave(cid,
        keep: c.members.keys.toSet(), seedsToo: !c.roleView);
    if (ended > 0) {
      _log.info('channel pairs: $ended ended with the member state');
    }
    if (!me.hasSignedEntry) return;
    for (final m in c.members.values) {
      if (m.nodeIdHex == identity.userIdHex) continue;
      if (!m.hasSignedEntry) {
        // S457 LC-1 part b: does a subscriber ever hold the entry of a new
        // owner or admin? Measured for role holders only.
        if (_channelIsRole(m)) {
          _log.info('channel pairs ${c.channelIdHex.substring(0, 8)}: '
              '${m.nodeIdHex.substring(0, 8)} (${m.role}) without a signed entry — no pair yet');
        }
        continue;
      }
      if (_contacts[m.nodeIdHex]?.status == 'accepted' ||
          p.contactOrNull(m.nodeIdHex) != null) {
        continue;
      }
      // §4.4.3 (S407-UMSCHLAG): channel entries exist only from this release
      // on (channel pairs, S407), so a co-subscriber that signed one has
      // itself shown it reads the pair tag.
      p.groupPairFromEntry(
          cid, m.address!, m.addressSigEd25519!, m.addressSigMlDsa!,
          neighboursWire: m.neighbours, readsTag: true);
    }
  }

  /// The first invitation into [c] arrived: the own entry is signed and goes
  /// to the inviter [toHex], who passes it on (§16.2.2).
  Future<void> _channelJoin(ChannelInfo c, String toHex) async {
    if (!_channelOwnEntrySign(c)) return;
    _saveChannels();
    // §16.2.2, §16.2.5, D-21: what this build takes — the short list and
    // changes, the shared key — goes in the capability notice, ahead of the
    // acceptance (the bit of channel step 1 went up in it).
    await _capabilityNoticesDue();
    final join = proto.GroupJoin()
      ..groupId = hexToBytes(c.channelIdHex)
      ..member = _channelMemberWire(c.members[identity.userIdHex]!, full: true);
    final sent = await sendToUser(
      recipientUserId: hexToBytes(toHex),
      messageType: proto.MessageType.MT_GROUP_JOIN,
      payload: Uint8List.fromList(join.writeToBuffer()),
      groupId: hexToBytes(c.channelIdHex),
    );
    // An update of this channel may have arrived while the join was being
    // sent: it replaced [c] in `_channels`. The pairs follow the state held
    // now, never the one the join started from (S462 LCE-2); a channel left
    // meanwhile has ended its pairs on the way out.
    final now = _channels[c.channelIdHex];
    if (now != null) {
      _channelPairsSync(now);
      _sendTwinChannelJoined(now); // §14.7 Type 22: joined on this device
    }
    _log.info('Joined channel ${c.channelIdHex.substring(0, 8)} — own entry to '
        '${toHex.substring(0, 8)} (${sent ? 'handed over' : 'not sent'})');
  }

  /// `GROUP_JOIN` naming a channel, at the inviter: the subscriber's
  /// self-signed entry is checked, kept, and goes to every member in the
  /// next update.
  ///
  /// The same joining can reach every device of this identity (one directly,
  /// another from the post box, §14.2). The device that already holds the
  /// entry — from the state of the one that took it first (§14.7 Type 22) —
  /// neither counts nor passes it on again: one joining is one step of the
  /// epoch (§16.2.2).
  void _channelJoinReceived(String senderHex, proto.GroupJoin join) {
    final cid = join.groupId.hex;
    final c = _channels[cid];
    final member = c?.members[senderHex];
    if (c == null || member == null || !_hasChannelPermission(c, 'invite')) {
      _log.warn('GROUP_JOIN (channel) from ${senderHex.substring(0, 8)}: no '
          'such member or no owner/admin here — discarded');
      return;
    }
    final repeated = _signedEntryRepeated(join.member, senderHex,
        address: member.address,
        ed: member.addressSigEd25519,
        mlDsa: member.addressSigMlDsa);
    if (join.member.nodeId.hex != senderHex ||
        (!repeated && !_channelEntryTake(cid, join.member, member))) {
      _log.warn('GROUP_JOIN (channel) from ${senderHex.substring(0, 8)}: the '
          'entry does not prove itself — discarded (E3)');
      return;
    }
    final known = myceliumMailbox?.contactOrNull(senderHex)?.neighbours ??
        const <CardAddress>[];
    if (known.isNotEmpty) member.neighbours = groupMemberNeighboursWire(known);
    // §16.2.2, D-21: what the subscriber's version builds — from its
    // capability notice (§16.2.5), which goes ahead of the acceptance.
    member.capabilities = _capabilities[senderHex]?.$1 ?? member.capabilities;
    if (repeated) {
      _saveChannels();
      _log.info('GROUP_JOIN: ${senderHex.substring(0, 8)} in channel '
          '${cid.substring(0, 8)} — this entry is already held, epoch stays '
          '${c.membershipEpoch}');
      // Admits only where no own device has yet (§16.2.5 "Joining").
      unawaited(_skAdmit(cid, senderHex));
      _channelPairsSync(c);
      return;
    }
    _channelJoinPassOn(c, member);
    // §16.2.2, §21.5.4: the settings in force — one 1:1 delivery, none on
    // the defaults.
    _settingsToNewcomer(cid, senderHex);
  }

  /// Whether [m], an entry [senderHex] sent about itself, is byte for byte
  /// the signed entry already held ([address], [ed], [mlDsa]). Every held
  /// entry was checked when it was taken. A joining after a leaving meets a
  /// member without an entry, changed keys other bytes: neither is repeated.
  bool _signedEntryRepeated(proto.GroupMember m, String senderHex,
      {required Uint8List? address,
      required Uint8List? ed,
      required Uint8List? mlDsa}) {
    if (address == null || ed == null || mlDsa == null) return false;
    return m.nodeId.hex == senderHex &&
        constantTimeEquals(address, Uint8List.fromList(m.address)) &&
        constantTimeEquals(ed, Uint8List.fromList(m.addressSigEd25519)) &&
        constantTimeEquals(mlDsa, Uint8List.fromList(m.addressSigMlDsa));
  }

  /// [taken], the state of another own device at the epoch of [held], is
  /// about to replace it (§14.7 Type 22). Each device counted something the
  /// other had not seen, so [taken] may lack the signed entry of a member it
  /// names: the entry is kept — it proves itself, as in a late update
  /// (§16.2.2). Returns the members whose joining THIS device counted; that
  /// step is made again on [taken] ([_channelJoinPassOn]).
  List<ChannelMemberInfo> _channelEntriesKeep(
      ChannelInfo held, ChannelInfo taken) {
    final again = <ChannelMemberInfo>[];
    if (held.membershipEpoch != taken.membershipEpoch) return again;
    for (final m in taken.members.values) {
      final had = held.members[m.nodeIdHex];
      if (had == null || !had.hasSignedEntry || m.hasSignedEntry) continue;
      m
        ..address = had.address
        ..addressSigEd25519 = had.addressSigEd25519
        ..addressSigMlDsa = had.addressSigMlDsa
        ..neighbours = had.neighbours;
      if (m.capabilities == 0) m.capabilities = had.capabilities;
      if (had.joinTakenHere) again.add(m);
    }
    return again;
  }

  /// The joining of [member], whose checked entry [c] holds, as one step of
  /// the epoch: counted, stored and passed on (§16.2.2).
  void _channelJoinPassOn(ChannelInfo c, ChannelMemberInfo member) {
    final cid = c.channelIdHex;
    final senderHex = member.nodeIdHex;
    member.joinTakenHere = true;
    c.membershipEpoch++;
    _saveChannels();
    _log.info('GROUP_JOIN: ${senderHex.substring(0, 8)} joined channel '
        '${cid.substring(0, 8)} — entry passed on '
        '(capabilities ${member.capabilities})');
    // §16.2.5 "Joining": the keys first — `_skAdmit` advances the step before
    // its first `await` —, so that the change, built from THIS state, carries
    // it; then the size. No `await` in between (order of the updates).
    unawaited(_skAdmit(cid, senderHex));
    if (_channelShortList(c)) {
      // A subscriber's joining goes to the owner and the admins only.
      unawaited(_channelShortJoined(c, member));
    } else {
      unawaited(_broadcastChannelUpdate(c, fresh: {senderHex}));
    }
    unawaited(_skSizeCheck(cid));
    _channelPairsSync(c);
  }
}
