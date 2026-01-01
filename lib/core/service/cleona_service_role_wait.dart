part of 'cleona_service.dart';

// A frame that arrives before the role it needs (§16.2.2 "Membership
// consistency", "A frame can arrive before the role it needs."; §16.2.5
// "A post." step 5; §20.2; D-152, owner 30.11.2026, S447 E-1 "1a", E-2
// "2 ja").
//
// The owner sends a change of role separately to every member (§16.2 "Fan-
// out does not serialize"), and there is no transport ordering (§21.5.4).
// A member that sees itself as admin acts at once; its frame can reach
// another member before the change that makes it admin. Until S447 that
// member discarded the frame for good and acknowledged it (§9.2); its
// sender never sent it again (L6-GP-2: a profile change of a new admin
// stayed unknown at a member, `mycelium/berichte/S446-RCA-P4-L6GP1.md`).
//
// ONE RULE FOR EVERY CHECK PLACE ([_roleRefused]): a frame that the
// authority gate or the right to post refuses against this device's member
// state and that names a newer epoch than this device holds waits, in the
// identity's store next to the posts that wait for their invitation
// (`cleona_service_group_gate.dart`, row field `held`), and is tried again
// with each newer member state the device takes. It is applied once the
// gate lets it pass; it is discarded once the gate refuses it against a
// member state of the epoch it names or a newer one, and with the group's
// other waiting frames when the device leaves the group or is removed from
// it. A frame that names no epoch, or none newer, is discarded at once, as
// before. The wait sends nothing beyond the one resync per observed epoch
// that the newer epoch already asks.
//
// THE BOUND (§20.2): at most [kRoleWaitAtMost] such frames wait per sender
// and group. At the bound a further frame of that sender is not taken and
// NOT acknowledged — neither by the delivery layer nor by the application —
// so its sender sends it again at its next edge (§9.2, §9.3); a piece
// collected from a post box is not acknowledged for deletion either — it
// stays with its holder and is collected again at a later edge (§8.2
// "collection ends", `Node.collectedNotTaken`). A copy from an own device
// (§14.7) never counts against the bound and is always taken (owner S447
// E-6 "V-1 beide ja"). Nothing is discarded for the bound. To withhold the delivery layer's receipt the
// decision is made before the frame is opened for the application
// ([_roleReceiptLater], `Messages.receiptLater`): for a sender that already
// has [kRoleWaitAtMost] frames waiting in a held group the receipt is held
// back, and the application sends it as soon as it has taken the frame
// ([_roleInboundTake]); a frame it did not take leaves no trace — its
// delivery identifier is forgotten, so that the second sending is taken.
//
// NO CLOCK, NO STANDING TRAFFIC (working rule 5): a waiting frame is tried
// again only on the edge "a newer member state was taken".

/// At most this many frames that came before their role wait per sender and
/// group or channel (§20.2, D-152).
const int kRoleWaitAtMost = 16;

extension RoleWaitOps on CleonaService {
  static String _short(String hex) =>
      hex.length > 8 ? hex.substring(0, 8) : hex;

  /// The epoch this device holds for [gid], in the sense a frame names it
  /// (§16.2.2): the membership epoch of a group, and of a channel for the
  /// owner and the admins and for a subscriber with the complete list; a
  /// subscriber on the short list waits on the role state. `null`: the
  /// device holds neither.
  int? _roleHeldEpoch(String gid) {
    final g = _groups[gid];
    if (g != null) return g.membershipEpoch;
    final c = _channels[gid];
    if (c == null) return null;
    if (c.roleView && !_channelIsRole(c.members[identity.userIdHex])) {
      final r = _channelRoleEpoch(c);
      return r > c.viewEpoch ? r : c.viewEpoch;
    }
    return c.membershipEpoch;
  }

  /// The epoch and hash a frame into [gid] carries (§16.2.2 "Every post
  /// carries epoch + hash, and so does every other frame the authority gate
  /// or the right to post checks"): fields 18/19 of the application frame,
  /// which every 4.2 build since 4.2.8 reads. For a channel `sendToUser`
  /// replaces them per recipient on the short list (`_channelRosterFor`).
  ({int? epoch, Uint8List? hash}) _roleRoster(String gid) {
    final g = _groups[gid];
    if (g != null) {
      return (
        epoch: g.membershipEpoch,
        hash: _computeMembershipHash(g.membershipEpoch, gid, g.members),
      );
    }
    final c = _channels[gid];
    if (c != null) {
      return (
        epoch: c.membershipEpoch,
        hash: _computeChannelMembershipHash(c.membershipEpoch, gid, c.members),
      );
    }
    return (epoch: null, hash: null);
  }

  /// The authority gate or the right to post refused [event] for [gid]
  /// against this device's member state. [named]: the epoch the frame
  /// names, when it names it in its content (membership update,
  /// invitation, key delivery); otherwise field 18. [held]: the epoch to
  /// compare with, where the check place compares with another one than
  /// [_roleHeldEpoch]. [gate]: one of the places that kept a frame waiting
  /// for its invitation under D-129 (b) — the authority gate over a
  /// mutation, a setting, a key delivery or a channel post.
  void _roleRefused(String gid, HarvestEvent event,
      {int? named, int? held, bool gate = false}) {
    named ??= event.rosterVersion?.epoch;
    held ??= _roleHeldEpoch(gid);
    final newer = named != null && held != null && named > held;
    final sender = event.senderUserId.hex;
    if (_groupWaitingApplying == gid) {
      // The row in hand of a pass over what waits (`_groupWaitingPass`).
      // A frame that waited for its invitation keeps D-129 (b); one that
      // waits for its role stays only while it names a newer epoch.
      if (newer || (gate && !_groupWaitingRowHeld)) {
        _groupWaitingRefused = true;
        if (newer) _roleResyncOnce(gid, named);
      } else {
        _log.info('${event.type.name} from ${_short(sender)} that waited '
            'for its role in ${_short(gid)} is still refused at epoch '
            '$held (it named ${named ?? 'none'}) — discarded (§16.2.2)');
      }
      return;
    }
    if (!newer) return; // discarded at once, as before (§16.2.2)
    _roleResyncOnce(gid, named);
    // A copy from an own device (§14.7) never counts against the bound: the
    // bound guards against third parties, and such a copy is not
    // acknowledged and would not come again (D-152, S447 E-6).
    final own = identical(event, _roleOwnCopyEvent);
    final waiting = own ? 0 : _roleWaitingCount(gid, sender);
    if (waiting >= kRoleWaitAtMost) {
      if (identical(event, _roleReceiptHeldEvent)) {
        _roleNotTakenEvent = event;
        // A piece collected from a post box: its deletion is not
        // acknowledged either — it stays with its holder and is collected
        // again at a later edge (§8.2 "collection ends").
        final node = myceliumMailbox?.host.node;
        final collected = node?.feedingCollected ?? false;
        if (collected) node!.collectedNotTaken();
        _log.info('${event.type.name} from ${_short(sender)} for '
            '${_short(gid)} names epoch $named, this device holds $held; '
            '$waiting of its frames wait already — not taken and not '
            'acknowledged, ${collected ? 'it stays with its holder and is '
                'collected again (§8.2)' : 'its sender sends it again (§9.3)'} '
            '(§16.2.2)');
        return;
      }
      // Its receipt was not held back here, so it cannot be left: an entry
      // collected from the shared key is bounded before (`_skTake`); a
      // copy whose way ended before the application saw it (the start
      // queue of the host) was acknowledged already. It is taken.
      _log.info('${event.type.name} from ${_short(sender)} for '
          '${_short(gid)}: $waiting frames wait already, this copy is '
          'taken beyond the bound — it was acknowledged already');
    }
    if (_groupWaitingPut(gid, event, named: named, own: own)) {
      _log.info('${event.type.name} from ${_short(sender)} for '
          '${_short(gid)} names epoch $named, this device holds $held — '
          'it waits for the newer member state (§16.2.2)');
    }
  }

  /// One resync request per observed epoch (§16.2.2 "requests a resync
  /// from the owner once per observed epoch").
  void _roleResyncOnce(String gid, int epoch) {
    final prev = _resyncRequestedAtEpoch[gid] ?? 0;
    if (epoch <= prev) return;
    _resyncRequestedAtEpoch[gid] = epoch;
    roleResyncsAsked++;
    final g = _groups[gid];
    if (g != null) {
      _sendResyncRequest(g);
      return;
    }
    final c = _channels[gid];
    if (c == null) return;
    _sendChannelResyncRequest(c,
        localEpoch: c.roleView &&
                !_channelIsRole(c.members[identity.userIdHex])
            ? c.roleEpoch
            : null);
  }

  /// How many frames of [senderHex] wait for their role in [gid] — copies
  /// from own devices do not count (D-152).
  int _roleWaitingCount(String gid, String senderHex) {
    try {
      var n = 0;
      for (final row
          in store.loadAreaPrefix(kGroupPostsWaitingArea, '$gid:').values) {
        if (row['held'] == true &&
            row['own'] != true &&
            row['from'] == senderHex) {
          n++;
        }
      }
      return n;
    } catch (e) {
      _log.warn('Frames waiting for their role in ${_short(gid)} '
          'unreadable: $e');
      return 0;
    }
  }

  /// Test hook (D-152): one entry of the shared key of [gid], as a
  /// collection hands it in (`_skTake`), against the generation in force.
  @visibleForTesting
  Future<void> debugSharedKeyTake(String gid, Uint8List entry) async {
    final s = _sk(gid);
    final g = s?.current;
    if (s == null || g == null) return;
    await _skTake(s, g, entry);
  }

  // ── The receipt at the bound ──────────────────────────────────────────

  /// `Messages.receiptLater` of this identity: the receipt of a lane 3
  /// announcement waits for its object (§9.4, D-29, [_bulkReceiptLater]),
  /// and that of a frame of a sender at the bound of D-152 waits until the
  /// application took it ([_roleReceiptLater]). Asked synchronously before
  /// the inbound reaches the application.
  bool _receiptLater(mycelium.Inbound e) {
    if (e.kind != null) return false;
    final proto.ApplicationFrame f;
    try {
      f = proto.ApplicationFrame.fromBuffer(e.content);
    } catch (_) {
      return false;
    }
    final later = _bulkReceiptLater(e, f) || _roleReceiptLater(e, f);
    // §9.2: the way of collected post survives a restart (`acks_owed`).
    if (later && (myceliumMailbox?.host.node.feedingCollected ?? false)) {
      _ackOwedHeld(e.identifier, e.from);
    }
    return later;
  }

  /// Whether the receipt of the delivery [identifier] is still held back
  /// here ([_receiptLater]): a lane 3 announcement whose object has not
  /// decoded yet — its entry, the hand-over to the announcement, or a group
  /// post waiting with it — or a frame at the bound of D-152.
  /// `Messages.receiptHeld` of this identity: a second copy of an envelope
  /// opened against a one-time prekey cannot be opened again (§4.6 item 3)
  /// and so never reaches [_receiptLater]; the delivery layer asks this
  /// before it acknowledges it "again" (`envelope_copy.dart`). While the
  /// first copy's receipt is held back, the copy gets none: the
  /// acknowledgement of an announcement goes only once the object decodes
  /// (§9.4, §9.2, D-29), and it is the one that sets `delivered`.
  bool _receiptHeldBack(Uint8List identifier) {
    final hex = bytesToHex(identifier);
    if (_roleReceiptsHeld.containsKey(hex)) return true;
    if (_bulkReceiptsHeld.containsValue(hex)) return true;
    for (final e in _bulkIncoming.values) {
      if (e['receipt'] == hex) return true;
    }
    try {
      for (final row in store.loadArea(kGroupPostsWaitingArea).values) {
        if (row['receipt'] == hex) return true;
      }
    } catch (_) {
      // An area the store does not hand out holds nothing back here.
    }
    return false;
  }

  /// Whether the receipt of [e] is held back because its sender has
  /// [kRoleWaitAtMost] frames waiting for their role in the group [f]
  /// names (D-152). Only then may the application leave it untaken.
  bool _roleReceiptLater(mycelium.Inbound e, proto.ApplicationFrame f) {
    if (f.groupId.isEmpty) return false;
    final p = myceliumMailbox;
    if (p == null) return false;
    // A copy from an own device carries no receipt (§14.7) and never counts
    // against the bound; a piece collected from a post box is held back
    // like any other — not taken, its deletion is not acknowledged either
    // (§8.2 "collection ends", D-152).
    final sender = Uint8List.fromList(f.senderUserId);
    if (constantTimeEquals(sender, identity.userId)) return false;
    final gid = bytesToHex(Uint8List.fromList(f.groupId));
    if (!_groups.containsKey(gid) && !_channels.containsKey(gid)) return false;
    // A sender the layer below hands to the application at all — a stranger
    // is discarded there, and its receipt would never be sent.
    final from = mycelium.identifierFrom(e.from);
    if (p.contactOrNull(from) == null && p.groupPairOrNull(from) == null) {
      return false;
    }
    // A second copy is acknowledged as always (it never reaches the
    // application, `MailboxInbound.inboundAccept`).
    if (store.receivedIdKnown(e.identifier)) return false;
    if (_roleWaitingCount(gid, bytesToHex(sender)) < kRoleWaitAtMost) {
      return false;
    }
    _roleReceiptsHeld[bytesToHex(e.identifier)] = p.host.node.feedingCollected;
    return true;
  }

  /// The inbound [e] whose receipt [_roleReceiptLater] held back: handled
  /// as any other; then its receipt goes, or — not taken at the bound —
  /// its delivery identifier is forgotten, so that the sender's second
  /// sending (§9.3) or the next collection of the piece (§8.2) is taken,
  /// and nothing is acknowledged. [mayLeave]: whether it may be left
  /// untaken at all (a collected piece only while its feed runs).
  Future<void> _roleInboundTake(mycelium.Inbound e,
      {bool mayLeave = true}) async {
    final id = bytesToHex(e.identifier);
    try {
      await _myceliumInboundAccept(e, receiptHeld: mayLeave);
    } finally {
      if (_roleNotTakenIds.remove(id)) {
        _ackOwedDrop(e.identifier, e.from); // nothing is acknowledged
        try {
          store.receivedIdForget(e.identifier);
        } catch (err) {
          _log.warn('Delivery ${_short(id)} not taken, but its identifier '
              'not forgotten: $err');
        }
      } else {
        final p = myceliumMailbox;
        try {
          if (p != null) {
            _receiptHeldGo(p, e.identifier, e.from, e.origin, e.ackWithheld);
          }
        } catch (err) {
          _log.warn('Held-back receipt of ${_short(id)} not sent: $err');
        }
      }
    }
  }
}
