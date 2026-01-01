// §16.2.5 (S407 channel step 2) — groups and channels on the shared key:
// the state per group or channel, the capability notice, the construction
// (17 members on, back at 12 or fewer) and the keepers.
//
// The key deliveries are `cleona_service_shared_key_keys.dart`, a post going
// out `cleona_service_shared_key_post.dart`, an entry coming in (nudge or
// collection) `cleona_service_shared_key_take.dart`. The transport — keeper,
// deposit, collection, nudge — is mycelium (`channel_*.dart`).
//
// One group stays one group: roles, settings and posting rights are those of
// §16.2.2 in both constructions; the construction changes only how a post
// travels (§16.2.1).

part of 'cleona_service.dart';

/// Per service: the notice value last sent to each recipient (hex) — the
/// memory copy of [kCapabilitySentArea] — and the recipients whose notice
/// before the first delivery is on its way (§16.2.5).
final Expando<Map<String, String>> _capabilitySentCache = Expando('capability sent');
final Expando<Set<String>> _capabilityFirstUnderway = Expando('capability first');

extension CleonaServiceSharedKey on CleonaService {
  // ── State ─────────────────────────────────────────────────────────────

  void _skLoadAll() {
    if (_sharedKeysLoaded) return;
    _sharedKeysLoaded = true;
    try {
      for (final e in store.loadArea(kSharedKeyArea).entries) {
        _sharedKeys[e.key] = SharedKeyState.fromJson(e.value);
      }
      for (final e in store.loadArea(kCapabilityArea).entries) {
        _capabilities[e.key] =
            (e.value['caps'] as int? ?? 0, e.value['class'] as int? ?? 0);
      }
    } catch (e) {
      _log.warn('shared key: state unreadable ($e) — starts empty');
    }
  }

  /// The state of [gid], or `null` when this identity holds none.
  SharedKeyState? _sk(String gid) {
    _skLoadAll();
    return _sharedKeys[gid];
  }

  SharedKeyState _skOrNew(String gid) {
    _skLoadAll();
    return _sharedKeys[gid] ??= SharedKeyState(gid: gid);
  }

  void _skSave(SharedKeyState s) {
    s.prune(_skToday());
    try {
      store.putEntry(kSharedKeyArea, s.gid, s.toJson());
    } catch (e) {
      _log.warn('shared key ${_skShort(s.gid)}: not saved ($e)');
    }
  }

  void _skForget(String gid) {
    _skLoadAll();
    _sharedKeys.remove(gid);
    try {
      store.removeEntry(kSharedKeyArea, gid);
    } catch (_) {}
  }

  int _skToday() => chain.channelDay(sharedKeyClock());

  String _skShort(String h) => h.length > 8 ? h.substring(0, 8) : h;

  /// The state of [gid] — read by probes only.
  @visibleForTesting
  SharedKeyState? debugSharedKey(String gid) => _sk(gid);

  /// Whether [gid] runs on the shared key on this device.
  bool _skOn(String gid) => !sharedKeyOff && (_sk(gid)?.on ?? false);

  // ── The group or channel, read the same way for both ──────────────────

  bool _skIsChannel(String gid) => _channels.containsKey(gid);

  /// Member → role ('owner', 'admin', 'member' or 'subscriber') as this
  /// device holds the list (a subscriber holds owner, admins and itself).
  Map<String, String> _skRoles(String gid) {
    final c = _channels[gid];
    if (c != null) return {for (final m in c.members.values) m.nodeIdHex: m.role};
    final g = _groups[gid];
    if (g != null) return {for (final m in g.members.values) m.nodeIdHex: m.role};
    return const {};
  }

  bool _skRecords(String gid) {
    final r = _skRoles(gid)[identity.userIdHex];
    return r == 'owner' || r == 'admin';
  }

  bool _skOwnerHere(String gid) => _skRoles(gid)[identity.userIdHex] == 'owner';

  /// Whether [hex] may post (§16.2.5 "Authors"): in a channel and in a group
  /// in announcement mode the owner and the admins; in a group in discussion
  /// mode every member. A member that may not post gets no certificate, and
  /// its post is refused at the check.
  bool _skMayPost(String gid, String hex) {
    final r = _skRoles(gid)[hex];
    if (r == null) return false;
    return _skIsChannel(gid)
        ? (r == 'owner' || r == 'admin')
        : _groupMayPost(gid, hex);
  }

  /// The Ed25519 identity key of member [hex], as the list carries it.
  Uint8List? _skMemberEdPk(String gid, String hex) =>
      _channels[gid]?.members[hex]?.ed25519Pk ??
      _groups[gid]?.members[hex]?.ed25519Pk ??
      _contacts[hex]?.ed25519Pk;

  // ── Capabilities (§16.2.5 "Mixed operation within 4.2") ──────────────

  /// §4.6 "Within 4.2", §14.3 "Capability": bit 32 while this identity has
  /// one device, or while every other own device has sent a Type 15
  /// (`cleona_service_prekey_line.dart`); bit 2048 so while every other own
  /// device named the display mark in its last one.
  int get _skOwnCaps => sharedKeyOff
      ? kCapMemberList | kCapGroupProfile | kCapCalendarCopy
      : capsShownBy(_devices.length,
          everyStockSent: _pairRenewalAllowed(),
          everyDisplayMark: _prekeyLineEveryReadsMark);

  /// Tells mycelium whether this identity shows bit 32 (U-0 P6) — before a
  /// notice goes, so that no batch is issued that the notice does not back.
  void _skPrekeysOwn(mycelium.Mailbox p) =>
      p.prekeysOwnSet(_skOwnCaps & kCapPrekeys != 0);

  int get _skOwnClass =>
      sharedKeyDeviceClass ??
      (Platform.isAndroid || Platform.isIOS ? kClassPhone : kClassDesktop);

  /// Whether [hex] has shown the capability of §16.2.5.
  bool _skCapable(String hex) {
    if (hex == identity.userIdHex) return !sharedKeyOff;
    _skLoadAll();
    return (_capabilities[hex]?.$1 ?? 0) & kCapSharedKey != 0;
  }

  /// S459 E-11, FS-1 a (E-21) (§16.2.5 "Keepers"): whether this device keeps
  /// now (`HostChannel.keeps`: a desktop with evidenced reachability, §11.8a;
  /// a phone with a family found open, not in data-saving mode on a metered
  /// link) — what the bit [kCapKeeper] shows.
  bool get _skKeepsNow {
    final p = myceliumMailbox;
    return !sharedKeyOff && p != null && HostChannel.of(p.host.node).keeps();
  }

  /// S459 E-11, FS-1 a: the bits of the notice to [hex] — [_skOwnCaps], and
  /// [kCapKeeper] while this device (desktop or phone) keeps and [hex] is an
  /// owner or admin of a group or channel this identity belongs to (they
  /// draw the keeper lists). Any other recipient gets the same value as
  /// before, so a change of keeping owes it no notice (§16.2.5 "Mixed
  /// operation within 4.2").
  int _skCapsTo(String hex) {
    if (!_skKeepsNow) return _skOwnCaps;
    bool lead(String gid) {
      final r = _skRoles(gid)[hex];
      return r == 'owner' || r == 'admin';
    }

    final leads = _groups.values.any((g) => g.joined && lead(g.groupIdHex)) ||
        _channels.keys.any(lead);
    return leads ? _skOwnCaps | kCapKeeper : _skOwnCaps;
  }

  /// S459 E-11, FS-1 a: this node keeps now, seen at an edge of the host — a
  /// family found open or a router mapping granted
  /// (`NodeOutside.ownKeeperEdge`, no clock). A desktop or phone tells each
  /// owner and admin whose last notice lacks the bit [kCapKeeper]; where it
  /// is sent already, nothing goes. That it no longer keeps reaches them
  /// with the next notice owed ([_capabilityNoticeFirst], an acceptance, a
  /// role change) — no notice of its own.
  void ownKeeperShown() {
    if (sharedKeyOff) return;
    unawaited(_capabilityNoticesDue());
  }

  /// The bits the capability notice [frame] names; 0 if it is unreadable.
  int _capabilityBitsOf(proto.ApplicationFrame frame) {
    try {
      return proto.CapabilityNotice.fromBuffer(frame.payload).capabilities;
    } catch (_) {
      return 0;
    }
  }

  /// When [hex] sent the capability notice held here (ms, its own clock); 0
  /// without one, or for one held since before the time was kept.
  int _capabilityNoticeAt(String hex) {
    try {
      return store.loadArea(kCapabilityArea)[hex]?['at'] as int? ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// `MT_CAPABILITY_NOTICE`.
  void _capabilityNoticeReceived(HarvestEvent event) {
    if (sharedKeyOff) return; // a version without §16.2.5 does not read it
    final from = event.senderUserId.hex;
    final proto.CapabilityNotice n;
    try {
      n = proto.CapabilityNotice.fromBuffer(event.payload);
    } catch (e) {
      _log.warn('capability notice from ${_skShort(from)}: unreadable — dropped');
      return;
    }
    _skLoadAll();
    _capabilities[from] = (n.capabilities, n.deviceClass);
    try {
      // 'at' orders the copies of other own devices ([_capabilityNoticeAt]).
      store.putEntry(kCapabilityArea, from, {
        'caps': n.capabilities,
        'class': n.deviceClass,
        'at': event.claimedSentAt?.millisecondsSinceEpoch ?? 0,
      });
    } catch (_) {}
    // Channel step 1 kept the bit per channel member; it goes up here.
    for (final c in _channels.values) {
      final m = c.members[from];
      if (m != null && m.capabilities != n.capabilities) {
        m.capabilities = n.capabilities;
      }
    }
    _saveChannels();
    _log.info('capability notice from ${_skShort(from)}: '
        'bits ${n.capabilities}, class ${n.deviceClass}');
    // §4.6 "Within 4.2": bit 32 shown, or withdrawn — then its batches go.
    myceliumMailbox?.prekeysNoticed(from, n.capabilities & kCapPrekeys != 0);
    // §14.7 Type 18: a copy records what the peer shows; what follows from
    // it for the identity the collecting device has done.
    if (identical(_roleOwnCopyEvent, event)) return;
    // §18.1.5: a contact that shows the calendar-copy bit can hold a copy.
    if (n.capabilities & kCapCalendarCopy != 0) {
      unawaited(_calendarCopy.reconcile());
    }
    // §11.6a, D-176 (1): a contact that reads private doors gets the door if
    // it is chosen (`cleona_service_door_for_contacts.dart`).
    if (n.capabilities & kCapPrivateDoor != 0) _privateDoorNoticed(from);
    // S461: and its private WebRTC door, if it reads type 219.
    if (n.capabilities & kCapPrivateWebrtcDoor != 0 &&
        n.capabilities & kCapPrivateDoor == 0) {
      _privateDoorNoticed(from);
    }
    // §16.2.2 (S407 group profile): a change of the profile made here that
    // did not reach it reaches it now.
    _profileOwedNotice(from);
    // A member that can now be served on the shared key gets its keys; the
    // owner's keeper list takes a desktop it did not know of yet, or a phone
    // that keeps now (S459 E-11) — the next post or key delivery carries the
    // list.
    for (final s in _sharedKeys.values.toList()) {
      if (!s.on || !_skRoles(s.gid).containsKey(from)) continue;
      _skKeepersTopUp(s);
      if (_skRecords(s.gid)) unawaited(_skAdmit(s.gid, from));
    }
  }

  /// The owner's keeper list of [s] takes a keeper it did not know of yet
  /// (the next post, key delivery or directory renewal carries the list).
  void _skKeepersTopUp(SharedKeyState s) {
    if (!_skOwnerHere(s.gid) || s.keepers.length >= kKeepersAtMost) return;
    final list = _skKeeperList(s.gid);
    if (list.length <= s.keepers.length) return;
    s
      ..keepers = list
      ..keepersVersion = s.keepersVersion + 1;
    _skSave(s);
    _log.info('shared key ${_skShort(s.gid)}: keeper list topped up — '
        '${s.keepers.length} keeper(s) (§16.2.5)');
  }

  /// R-1 a (S447 E-10): a fixed neighbour of this device showed the keeper
  /// capability in its `0x25` — an edge (no clock): every own group and
  /// channel on the shared key with fewer than five keepers takes it; a
  /// public channel without a directory entry deposits it at the next edge
  /// of the moderation desk (§16.3).
  void fixedNeighbourKeeperShown() {
    if (sharedKeyOff) return;
    for (final s in _sharedKeys.values.toList()) {
      if (s.on) _skKeepersTopUp(s);
    }
  }

  /// Sends the notice where it is owed (§16.2.5): to each owner and admin of
  /// every group and channel this identity belongs to, and to every contact
  /// whose fixed neighbour this node is — once per recipient and value
  /// (store area [kCapabilitySentArea]). Called at the attach, after an own
  /// acceptance and after a role change; costs nothing when all is sent.
  Future<void> _capabilityNoticesDue() async {
    final p = myceliumMailbox;
    // A version that does not build the notice sends none (probe stand-ins).
    if (p == null || channelReceiveAs423 || sharedKeyOff) return;
    // U-0 P6 at the attach: whom the stored notices show bit 32 (mycelium
    // holds it in memory only), and whether this identity shows it.
    _skPrekeysOwn(p);
    _skLoadAll();
    _capabilities.forEach((hex, c) {
      if (c.$1 & kCapPrekeys != 0) p.prekeysNoticed(hex, true);
    });
    // S459 E-11: the value per recipient — an owner or admin may get the bit
    // "keeps now" of a phone ([_skCapsTo]).
    String valueTo(String hex) => '${_skCapsTo(hex)}/$_skOwnClass';
    Map<String, Map<String, dynamic>> sent;
    try {
      sent = store.loadArea(kCapabilitySentArea);
    } catch (_) {
      sent = {};
    }
    final due = <String, String?>{}; // recipient → a group both belong to
    void owe(String gid) {
      _skRoles(gid).forEach((hex, role) {
        if (hex != identity.userIdHex &&
            (role == 'owner' || role == 'admin') &&
            sent[hex]?['v'] != valueTo(hex)) {
          due.putIfAbsent(hex, () => gid);
        }
      });
    }

    for (final g in _groups.values) {
      if (g.joined) owe(g.groupIdHex);
      // §18.4.2 option B (S457): any member may start an anonymous poll, and
      // it gets a vote box only when every member showed bit 128 — so in a
      // group on pairwise legs every co-member learns the bits, once per
      // value (a one-time notice, nothing standing).
      if (g.joined && anonymousPollPossible(g.groupIdHex)) {
        for (final hex in g.members.keys) {
          if (hex != identity.userIdHex && sent[hex]?['v'] != valueTo(hex)) {
            due.putIfAbsent(hex, () => g.groupIdHex);
          }
        }
      }
    }
    // Public channels too (S446 K8b): owner and admins post there on the
    // shared key and are served by [kCapPublicChannel]. A reader holds no
    // owner or admin in its list and owes no one a notice (§16.3: it "is
    // known to no one in the channel").
    for (final c in _channels.values) {
      owe(c.channelIdHex);
    }
    for (final hex in p.servedContacts()) {
      if (sent[hex]?['v'] != valueTo(hex) &&
          _contacts[hex]?.status == 'accepted') {
        due[hex] = null;
      }
    }
    if (due.isEmpty) return;
    var keeper = 0;
    await Future.wait([
      for (final e in due.entries)
        () {
          final caps = _skCapsTo(e.key);
          if (caps & kCapKeeper != 0) keeper++;
          final value = '$caps/$_skOwnClass';
          return sendToUser(
            recipientUserId: hexToBytes(e.key),
            messageType: proto.MessageType.MT_CAPABILITY_NOTICE,
            payload: Uint8List.fromList((proto.CapabilityNotice()
                  ..capabilities = caps
                  ..deviceClass = _skOwnClass)
                .writeToBuffer()),
            groupId: e.value == null ? null : hexToBytes(e.value!),
          ).then((ok) {
            if (!ok) return;
            _capabilitySent(e.key, value);
          });
        }(),
    ]);
    _log.info('capability notice to ${due.length} owner(s), admin(s) or '
        'served contact(s): bits $_skOwnCaps, class $_skOwnClass'
        '${keeper > 0 ? ' — $keeper with "keeps now" (§16.2.5, S459 E-11)' : ''}');
  }

  /// [hex] got the notice with [value]: the store area [kCapabilitySentArea]
  /// and its copy in memory ([_capabilitySentValue]).
  void _capabilitySent(String hex, String value) {
    (_capabilitySentCache[this] ??= {})[hex] = value;
    try {
      store.putEntry(kCapabilitySentArea, hex, {'v': value});
    } catch (_) {}
  }

  /// The notice value this identity last sent [hex], or `null` — read from
  /// the store once per process, then held in memory.
  String? _capabilitySentValue(String hex) {
    var cache = _capabilitySentCache[this];
    if (cache == null) {
      cache = {};
      try {
        store.loadArea(kCapabilitySentArea).forEach((k, v) {
          if (v['v'] case final String s) cache![k] = s;
        });
      } catch (_) {}
      _capabilitySentCache[this] = cache;
    }
    return cache[hex];
  }

  /// Whether the notice last sent to [hex] showed capability [bit].
  bool _capabilitySentShows(String hex, int bit) =>
      (int.tryParse(_capabilitySentValue(hex)?.split('/').first ?? '') ?? 0) &
          bit !=
      0;

  /// §16.2.5 "once to every contact and group pair before the first delivery
  /// to it after the notice's content changed" (G-B point 3; D-161: the bit
  /// for signed key changes must reach every pair, or the renewal of the pair
  /// secret never takes effect toward it). Called by [sendToUser] before a
  /// delivery to [recipientUserId]: an event, no clock and no packet of its
  /// own beyond the one notice per pair and value. A group pair gets it naming
  /// a group both belong to ([groupId] of the delivery, else one it carries),
  /// as its gate requires (`cleona_service_group_pairs.dart`).
  Future<void> _capabilityNoticeFirst(Uint8List recipientUserId,
      proto.MessageType messageType, Uint8List? groupId) async {
    if (messageType == proto.MessageType.MT_CAPABILITY_NOTICE) return;
    final p = myceliumMailbox;
    if (p == null || channelReceiveAs423 || sharedKeyOff) return;
    final hex = bytesToHex(recipientUserId);
    if (hex == identity.userIdHex) return;
    _skPrekeysOwn(p); // a device added or gone changes bit 32 (§4.6)
    final caps = _skCapsTo(hex); // S459 E-11: "keeps now" to owners/admins
    final value = '$caps/$_skOwnClass';
    if (_capabilitySentValue(hex) == value) return;
    String? gid;
    if (_contacts[hex]?.status != 'accepted') {
      final pair = p.groupPairOrNull(hex);
      if (pair == null) return; // neither contact nor group pair: nothing owed
      final g = groupId == null ? null : bytesToHex(groupId);
      gid = g != null && pair.groups.contains(g) ? g : pair.groups.firstOrNull;
      if (gid == null) return;
    }
    final underway = _capabilityFirstUnderway[this] ??= {};
    if (!underway.add(hex)) return; // the notice to it is on its way already
    try {
      final ok = await sendToUser(
        recipientUserId: recipientUserId,
        messageType: proto.MessageType.MT_CAPABILITY_NOTICE,
        payload: Uint8List.fromList((proto.CapabilityNotice()
              ..capabilities = caps
              ..deviceClass = _skOwnClass)
            .writeToBuffer()),
        groupId: gid == null ? null : hexToBytes(gid),
      );
      if (ok) _capabilitySent(hex, value);
      _log.info('capability notice to ${_skShort(hex)} before its first '
          'delivery: bits $caps${ok ? '' : ' — not handed over'}');
    } finally {
      underway.remove(hex);
    }
  }

  // ── The construction (§16.2.1) ────────────────────────────────────────

  /// The owner checks the size after every membership change: to the shared
  /// key at 17 members, back to pairwise legs at 12 or fewer; none at
  /// 13–16. Only the owner switches.
  Future<void> _skSizeCheck(String gid) async {
    if (sharedKeyOff || !_skOwnerHere(gid)) return;
    final c = _channels[gid];
    if (c != null && c.isPublic) return;
    final n = _skRoles(gid).length;
    final s = _sk(gid);
    final on = s?.on ?? false;
    if (!on && n >= kSharedKeyFrom) {
      _log.info('shared key ${_skShort(gid)}: $n members — to the shared key');
      await _skNewGeneration(gid);
    } else if (on && n <= kPairwiseAtMost) {
      _log.info('shared key ${_skShort(gid)}: $n members — back to pairwise legs');
      await _skReturnPairwise(gid);
    }
  }

  /// A leaving or removal was recorded here (§16.2.5 "Leaving and
  /// removal"): the owner — or the admin who removed — draws the next
  /// generation for every remaining member. Then the size is checked.
  Future<void> _skDeparted(String gid, {bool removedHere = false}) async {
    if (sharedKeyOff) return;
    // A leaving can pass the ownership on: the new owner is owed the notice.
    unawaited(_capabilityNoticesDue());
    final s = _sk(gid);
    if (s != null && s.on && (_skOwnerHere(gid) || (removedHere && _skRecords(gid)))) {
      s.served.removeWhere((h) => !_skRoles(gid).containsKey(h));
      await _skNewGeneration(gid);
    }
    await _skSizeCheck(gid);
  }

  /// The keeper list (§16.2.5 "Keepers"), drawn by the owner: desktops of the
  /// owner and the admins, then (S459 E-11, owner E-12) phones of the owner
  /// and the admins that keep now, then desktops of the other members, then
  /// phones of the other members that keep now, then the owner's fixed
  /// neighbours — each one that showed the capability, at an address this
  /// device holds; up to five, without [without]. The role first, the class
  /// within it — "desktops before phones among equals" as lane 3 (D-30). A
  /// desktop of 4.2.11 on counts only while it shows "keeps now" (S459 FS-1
  /// a, E-21); one of 4.2.8–4.2.10 counts by its class.
  List<Uint8List> _skKeeperList(String gid, {Set<String> without = const {}}) {
    final p = myceliumMailbox;
    if (p == null) return const [];
    final out = <CardAddress>[];
    void add(CardAddress? a) {
      if (a == null || out.length >= kKeepersAtMost) return;
      if (without.contains(_skPack(a).join(','))) return;
      if (out.any((x) => x.equal(a))) return;
      out.add(a);
    }

    // S459 FS-1 a (E-21): a desktop of 4.2.11 on (it shows [kCapPrivateDoor])
    // says whether it keeps now — taken only with [kCapKeeper]; one of
    // 4.2.8–4.2.10 shows neither and is taken by its class, as before.
    bool desktop(String hex) {
      if (!_skCapable(hex) || (_capabilities[hex]?.$2 ?? 0) != kClassDesktop) {
        return false;
      }
      final caps = _capabilities[hex]?.$1 ?? 0;
      return caps & kCapPrivateDoor == 0 || caps & kCapKeeper != 0;
    }
    // S459 E-11: a phone that showed "keeps now" in its last notice.
    bool phone(String hex) =>
        _skCapable(hex) &&
        (_capabilities[hex]?.$2 ?? 0) == kClassPhone &&
        (_capabilities[hex]?.$1 ?? 0) & kCapKeeper != 0;
    final roles = _skRoles(gid);
    final node = p.host.node;
    final channel = HostChannel.of(node);
    // [leads]: the owner and the admins, else the other members.
    void members(bool Function(String hex) ofClass, {required bool leads}) {
      roles.forEach((hex, role) {
        final lead = role == 'owner' || role == 'admin';
        if (hex == identity.userIdHex || lead != leads || !ofClass(hex)) return;
        add(p.contactOrNull(hex)?.lastSeen);
      });
    }

    // The own desktop first, when it keeps (evidenced reachability).
    if (_skOwnClass == kClassDesktop && channel.keeps()) {
      add(node.publicAddress);
    }
    members(desktop, leads: true);
    // S459 E-11, owner E-12 (stages b and c swapped): the phones of owner and admins
    // come before the desktops of the other members — the own phone when it
    // keeps (at an address of an open family), then those that keep now.
    if (_skOwnClass == kClassPhone && channel.keeps()) {
      add(channel.ownKeeperAddress());
    }
    members(phone, leads: true);
    members(desktop, leads: false);
    members(phone, leads: false);
    for (final n in node.neighbourhood.fixedNeighbours) {
      // R-1 a (S447 E-10): a fixed neighbour whose own `0x25` showed the
      // keeper capability (desktop with evidenced reachability, or — S459
      // E-11 — a phone with a family found open) — contact or not.
      // One of 4.2.8/4.2.9 shows nothing and qualifies only as a contact's
      // desktop below.
      if (node.keeperShown(n.id)) {
        add(n.asCardAddress);
        continue;
      }
      for (final k in p.contacts) {
        final hex = mycelium.identifierFrom(k.address);
        if (desktop(hex) && deviceOfContact(k, n)) add(n.asCardAddress);
      }
    }
    return [for (final a in out) _skPack(a)];
  }

  Uint8List _skPack(CardAddress a) =>
      Uint8List.fromList([a.kind.index, ...a.address, a.port >> 8, a.port & 0xFF]);

  CardAddress? _skUnpack(Uint8List b) {
    try {
      final len = b.length - 3;
      if (len != 4 && len != 16) return null;
      return CardAddress(Uint8List.sublistView(b, 1, 1 + len),
          (b[1 + len] << 8) | b[2 + len]);
    } catch (_) {
      return null;
    }
  }

  List<CardAddress> _skKeepers(SharedKeyState s) =>
      [for (final k in s.keepers) ?_skUnpack(k)];

  /// The members this device serves on the shared key: those that showed
  /// the capability (owner and admins know it from the notices, every other
  /// member from the last key delivery).
  Set<String> _skServed(SharedKeyState s) {
    final roles = _skRoles(s.gid);
    return {
      for (final hex in roles.keys)
        if (hex != identity.userIdHex &&
            (s.served.contains(hex) ||
                (_skRecords(s.gid) && _skCapableIn(s.gid, hex))))
          hex,
    };
  }

  // ── Own other devices (§14.7 Type 6 / Type 22) ───────────────────────

  /// The key state a twin record carries — without `r_g`, which never
  /// leaves the device that drew it (§16.2.5). `null`: none held.
  Map<String, dynamic>? _skTwinState(String gid) {
    final s = _sk(gid);
    if (s == null || s.generations.isEmpty) return null;
    final j = s.toJson();
    for (final g in (j['gens'] as Map).values) {
      (g as Map).remove('r');
    }
    // What this device collected or refused is its own; the twin collects.
    j
      ..remove('held')
      ..remove('vday')
      ..remove('closed')
      ..remove('objects');
    return j;
  }

  /// The key state changed here: the own other devices get it with the
  /// record of the group or channel (§16.2.5 "Catching up and restoring").
  void _skTwinSend(String gid) {
    final g = _groups[gid];
    if (g != null && g.joined) _sendTwinGroupCreated(g);
    final c = _channels[gid];
    if (c != null) _sendTwinChannelJoined(c);
  }

  /// Takes the key state of another own device: generations this device
  /// does not hold, the keys of days it lacks, the construction, the newest
  /// keeper list. [epoch]: the membership epoch of the state it came with.
  void _skTwinTake(String gid, Object? json, int epoch) {
    if (json is! Map || sharedKeyOff) return;
    final SharedKeyState other;
    try {
      other = SharedKeyState.fromJson(Map<String, dynamic>.from(json));
    } catch (e) {
      _log.warn('shared key twin state for ${_skShort(gid)} unreadable ($e)');
      return;
    }
    final s = _skOrNew(gid);
    for (final g in other.generations.values) {
      final mine = s.generations[g.key];
      if (mine == null) {
        s.adopt(g);
        continue;
      }
      g.dayKeys.forEach((d, k) => mine.dayKeys.putIfAbsent(d, () => k));
      g.stepFloor.forEach((d, f) => mine.stepFloor.putIfAbsent(d, () => f));
      mine.generationSeed ??= g.generationSeed;
      if (mine.certificate == null && g.certificate != null) {
        mine
          ..authorPk = g.authorPk
          ..authorSk = g.authorSk
          ..certificate = g.certificate;
      }
      mine.seen(g.day, g.step);
    }
    if (other.keepersVersion >= s.keepersVersion && other.keepers.isNotEmpty) {
      s
        ..keepers = other.keepers
        ..keepersVersion = other.keepersVersion;
    }
    // §16.2.5 "Size changes": a return to pairwise legs is named by its
    // epoch, and own-line deliveries keep no order. "On" never switches off,
    // and it switches on where the sender knows every return this device
    // knows (it grew again after it) or names a later epoch — a subscriber's
    // epoch can lag behind. "Off" is news only when it names a return this
    // device has not followed yet, or when neither side names one
    // (4.2.8–4.2.10).
    final known = s.pairwiseEpoch;
    if (other.pairwiseEpoch > known) s.pairwiseEpoch = other.pairwiseEpoch;
    final on = other.on
        ? s.on ||
            s.pairwiseEpoch == 0 ||
            epoch > s.pairwiseEpoch ||
            other.pairwiseEpoch >= known
        : s.on && known != 0 && other.pairwiseEpoch <= known;
    s
      ..on = on
      ..served = {...s.served, ...other.served}
      ..authorKeys.addAll(other.authorKeys);
    // A reader's other device reads from the same directory entry.
    final dc = other.directoryCounter;
    if (dc != null && dc > (s.directoryCounter ?? -1)) s.directoryCounter = dc;
    _skSave(s);
  }

  /// Whether an inline image of a group or channel is collected as it
  /// arrives (§9.4): it is below 256 KB, so only the limit 0 stops it.
  bool _skLoadImages(String gid) => _autoLoadOf(gid)
      .shouldAutoDownload('image/', 0, metered: _meteredNow);

  /// Runs [change] on the settings for automatic loading and then collects
  /// the inline images of every group and channel that did not load them
  /// before and does now.
  void _skAutoLoadChange(void Function() change) {
    _skLoadAll();
    final off = [
      for (final gid in _sharedKeys.keys)
        if (_skOn(gid) && !_skLoadImages(gid)) gid,
    ];
    change();
    for (final gid in off.where(_skLoadImages)) {
      unawaited(_skCollect(gid, reason: 'automatic loading'));
    }
  }

  /// A profile of 4.2.10 or older: a group or channel whose switch for
  /// loading images was off keeps that as the image limit 0 of its chat
  /// (D-227). Without a conversation yet the note waits for a later start.
  void _autoLoadTakeFormer() {
    var groups = false, channels = false, moved = false;
    bool take(String id) {
      final conv = conversations[id];
      if (conv == null) return false;
      (conv.autoLoad ??= ChatAutoLoad()).maxImage ??= 0;
      return moved = true;
    }

    for (final g in _groups.values.where((g) => g.formerImagesOff)) {
      if (take(g.groupIdHex)) {
        g.formerImagesOff = false;
        groups = true;
      }
    }
    for (final c in _channels.values.where((c) => c.formerImagesOff)) {
      if (take(c.channelIdHex)) {
        c.formerImagesOff = false;
        channels = true;
      }
    }
    // The conversation first: a stop in between repeats the step.
    if (moved) _saveConversationsNow();
    if (groups) _saveGroups();
    if (channels) _saveChannels();
  }
}
