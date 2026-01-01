// The display mark on the acknowledgement of the delivery layer (v4_2 §9.2,
// §21.5.5; D-224, D-225): one packet closes the sending AND says whether the
// sender may show it as delivered. Until 4.2.10 a second delivery, the
// application's MT_DELIVERY_RECEIPT, said the latter; it still goes to a peer
// that has not shown it reads the mark, and is still read.
//
// The sender's side. A mark takes the path a delivery receipt takes
// ([MessageStateOps._handleDeliveryReceipt]): the same proof, the same
// disclosure rule, one place that changes the display. An acknowledgement
// WITHOUT a mark never changes it (§9.2 "Within 4.2").
//
// Which message it speaks for: the delivery layer names a delivery (8 bytes),
// the application a message (16 bytes). The note of this run knows both
// ([CleonaService._myceliumOutboundIds]); after a restart the frame in the
// history does, and once its copy is dropped, 7 days after it was placed
// (§9.3), the name kept in its place.
//
// Several own devices (§14.7 Type 18): the acknowledgement lies in the post
// boxes of the identity and any of them may collect it. The device that holds
// the sending tells the others what it shows now, as a delivery receipt
// naming the message. A device that does not hold it hands it on under the
// DELIVERY identifier — it knows no other —, and the device that holds it
// closes its sending. That form is never handed on again.
//
// The recipient's side ([DisplayMarkSays]). Whether an acknowledgement
// carries the mark is said ONCE per copy, before the message reaches the
// application (`Inbound.ackWithheld`), and handed on with it: exactly the
// copy whose acknowledgement carries it gets no delivery receipt of the
// application.

part of 'cleona_service.dart';

/// The application's word on the display, for the delivery layer.
class _ServiceDisplayMark implements DisplayMark {
  final CleonaService _service;
  _ServiceDisplayMark(this._service);

  @override
  bool? says(mycelium.Inbound m) => _service._displayMarkSays(m);

  @override
  bool readBy(mycelium.Address to) => _service._displayMarkReadBy(to);

  @override
  void owed(Uint8List identifier, mycelium.Address to, bool withheld) =>
      _service._ackOwed(identifier, to, withheld);

  @override
  void placed(Uint8List identifier, mycelium.Address to) =>
      _service._ackOwedDrop(identifier, to);
}

/// Store area: the acknowledgements with a display mark this identity owes
/// for messages it collected from a post box (§9.2) — not yet held by two
/// holders. The holders deleted the message when it was taken over (§8.2) and
/// its sender does not send it again (§9.3), so nothing else would bring the
/// acknowledgement back after the process ended. Keyed
/// `<peer hex>:<delivery identifier hex>`; `w`: 1 withheld, 0 shown; `d`: the
/// day (UTC) it came to be owed. `h`: 1 instead of `w` while the application
/// holds it back (§9.4, D-29, D-152): only its way is kept, no edge leaves it.
const String kAcksOwedArea = 'acks_owed';

/// How many days an owed acknowledgement is kept (§20.2).
const int kAcksOwedDays = 7;

/// At most this many owed acknowledgements per identity; the oldest gives way
/// (§20.2). As many as a node places at a time.
const int kAcksOwedAtMost = 1024;

/// The node each service hangs its owed acknowledgements on: an edge hook
/// cannot be taken back, so it is set once per node.
final Expando<Object> _acksOwedNode = Expando('acks owed edge');

extension AcksOwedOps on CleonaService {
  String _ackOwedKey(Uint8List identifier, mycelium.Address to) =>
      '${mycelium.identifierFrom(to)}:${bytesToHex(identifier)}';

  int _ackOwedToday() => utcDay(DateTime.now());

  /// The acknowledgement of [identifier] to [to] is about to be left in a post
  /// box. Synchronous, while the message is fed. Never throws.
  void _ackOwed(Uint8List identifier, mycelium.Address to, bool withheld) =>
      _ackOwedPut(_ackOwedKey(identifier, to), {'w': withheld ? 1 : 0});

  /// Writes the row [key] with [what]; it keeps the day it came to be owed.
  void _ackOwedPut(String key, Map<String, dynamic> what) {
    try {
      final old = store.entry(kAcksOwedArea, key);
      if (old != null && what.entries.every((e) => old[e.key] == e.value)) return;
      if (old == null && store.countArea(kAcksOwedArea) >= kAcksOwedAtMost) {
        final rows = store.loadArea(kAcksOwedArea).entries.toList()
          ..sort((a, b) => _ackOwedDay(a.value).compareTo(_ackOwedDay(b.value)));
        for (final r in rows.take(rows.length - kAcksOwedAtMost + 1)) {
          store.removeEntry(kAcksOwedArea, r.key);
        }
        _log.warn('more than $kAcksOwedAtMost acknowledgements owed — the '
            'oldest gave way (§20.2)');
      }
      store.putEntry(kAcksOwedArea, key,
          {...what, 'd': old == null ? _ackOwedToday() : _ackOwedDay(old)});
    } catch (e) {
      _log.warn('owed acknowledgement not kept: $e');
    }
  }

  static int _ackOwedDay(Map<String, dynamic> row) => (row['d'] as int?) ?? 0;

  /// Nothing is owed for [identifier] to [to] any more. Never throws.
  void _ackOwedDrop(Uint8List identifier, mycelium.Address to) {
    try {
      store.removeEntry(kAcksOwedArea, _ackOwedKey(identifier, to));
    } catch (e) {
      _log.warn('owed acknowledgement not removed: $e');
    }
  }

  /// The message [identifier] of [from] was collected from a post box, and its
  /// acknowledgement is held back (`_receiptLater`): kept as a row `h`, so
  /// that it takes the way of collected post (§9.2) also after a restart. Not
  /// left at an edge — [_receiptHeldGo] sends it. Never throws.
  void _ackOwedHeld(Uint8List identifier, mycelium.Address from) {
    try {
      if (constantTimeEquals(userIdFrom(from), identity.userId) ||
          !_displayMarkReadBy(from)) {
        return;
      }
      final key = _ackOwedKey(identifier, from);
      if (store.entry(kAcksOwedArea, key)?['w'] != null) return; // owed already
      _ackOwedPut(key, {'h': 1});
    } catch (e) {
      _log.warn('way of a held-back acknowledgement not kept: $e');
    }
  }

  /// Whether [_ackOwedHeld] kept [identifier] and it did not go yet.
  bool _ackOwedHeldKnown(Uint8List identifier, mycelium.Address to) {
    try {
      return store.entry(kAcksOwedArea, _ackOwedKey(identifier, to))?['h'] == 1;
    } catch (e) {
      _log.warn('way of a held-back acknowledgement unreadable: $e');
      return false;
    }
  }

  /// The held-back acknowledgement of [identifier] to [to] goes now, with the
  /// display mark [said]: on the way of collected post where its message was
  /// collected (§9.2), else as before.
  void _receiptHeldGo(mycelium.Mailbox p, Uint8List identifier,
      mycelium.Address to, CardAddress? origin, bool? said) {
    final m = p.identity.messages;
    if (said == null || !_ackOwedHeldKnown(identifier, to)) {
      // Without a mark the application's delivery receipt says it (§9.2).
      if (said == null) _ackOwedDrop(identifier, to);
      return m.receiptSendHeld(identifier, to, origin, said);
    }
    messagePrekeysOf(m.me)?.displayKeep(to, identifier, said);
    p.host.node.receiptOwedAgain(m, identifier, to, said);
    // In the process that held it back the way of the FIRST copy counts
    // (`receiptWays`). That was no post box: nothing is owed.
    if (_ackOwedHeldKnown(identifier, to)) _ackOwedDrop(identifier, to);
  }

  /// Hangs what is owed on the collection edges of [p]'s node (§8.2) — and
  /// only there: at the attach the node has no neighbour yet to leave
  /// anything with. No clock.
  void _acksOwedAttach(mycelium.Mailbox p) {
    final node = p.node;
    if (identical(_acksOwedNode[this], node)) return;
    _acksOwedNode[this] = node;
    node.addCollectEdge((_, _) {
      final m = myceliumMailbox;
      if (_disposed || m == null || !identical(m.node, node)) return;
      _acksOwedLeave(m);
    });
  }

  /// Leaves every owed acknowledgement again whose placing does not run.
  void _acksOwedLeave(mycelium.Mailbox p) {
    final Map<String, Map<String, dynamic>> rows;
    try {
      rows = store.loadArea(kAcksOwedArea);
    } catch (e) {
      _log.warn('owed acknowledgements unreadable: $e');
      return;
    }
    final today = _ackOwedToday();
    for (final MapEntry(:key, value: row) in rows.entries) {
      try {
        final at = key.indexOf(':');
        final peer = key.substring(0, at);
        final to = p.contactOrNull(peer)?.address ?? p.groupPairOrNull(peer)?.address;
        if (to == null || today - _ackOwedDay(row) >= kAcksOwedDays) {
          _log.info('acknowledgement owed to ${peer.substring(0, 8)} given up: '
              '${to == null ? 'no contact and no group pair' : '$kAcksOwedDays days'}');
          store.removeEntry(kAcksOwedArea, key);
          continue;
        }
        if (row['h'] == 1) continue; // still held back
        if (!_displayMarkReadBy(to)) {
          // Without the mark it would change nothing at the sender (§9.2
          // "Within 4.2").
          _log.info('acknowledgement owed to ${peer.substring(0, 8)} given up: '
              'it does not read the display mark any more');
          store.removeEntry(kAcksOwedArea, key);
          continue;
        }
        p.node.receiptOwedAgain(p.identity.messages,
            hexToBytes(key.substring(at + 1)), to, row['w'] == 1);
      } catch (e) {
        _log.warn('owed acknowledgement not left again: $e');
      }
    }
  }
}

extension DisplayMarkSays on CleonaService {
  /// Whether [to] has shown it reads the mark (§9.2 "Within 4.2", §16.2.5).
  /// A stand-in for a version without the notice sends none.
  bool _displayMarkReadBy(mycelium.Address to) =>
      !sharedKeyOff &&
      !channelReceiveAs423 &&
      capabilitiesOf(bytesToHex(userIdFrom(to))) & kCapAckDisplay != 0;

  /// The display mark for the acknowledgement of [e] (`true`: withheld), or
  /// `null`: none, and the application's delivery receipt follows where one
  /// is due.
  ///
  /// It stands for that receipt, so it is given only where one would follow:
  /// [_myceliumInboundAccept] hands the frame on, and [handleApplicationFrame]
  /// then acknowledges it. Every way out before that is asked here, without
  /// changing anything; a frame whose handling first changes what this device
  /// holds of the sender — a key change by its chain, a contact or co-member
  /// restored from the rescue bundle — gets none, and the old form says it.
  bool? _displayMarkSays(mycelium.Inbound e) {
    if (_disposed || e.kind != null) return null;
    try {
      if (!_displayMarkReadBy(e.from)) return null;
      final frame = proto.ApplicationFrame.fromBuffer(e.content);
      final sender = Uint8List.fromList(frame.senderUserId);
      if (!constantTimeEquals(
              Uint8List.fromList(frame.recipientUserId), identity.userId) ||
          constantTimeEquals(sender, identity.userId) ||
          !constantTimeEquals(userIdFrom(e.from), sender)) {
        return null;
      }
      final senderHex = bytesToHex(sender);
      final contact = _contacts[senderHex];
      final hasAnchor = (contact?.ed25519Pk?.isNotEmpty ?? false) &&
          (contact?.mlDsaPk?.isNotEmpty ?? false);
      if (hasAnchor
          ? !addressHeardTo(e.from, contact!) || !addressKeysOf(e.from, contact)
          : contact != null) {
        return null;
      }
      if (!_myceliumBodyKeysMatch(frame, e.from) ||
          !(_myceliumDecided(frame, contact) ||
              _myceliumGroupPairTakes(frame, senderHex, contact)) ||
          !_displayMarkDue(frame, senderHex)) {
        return null;
      }
      return _withholdsDeliveryStatusTo(sender, frame.groupId);
    } catch (_) {
      return null; // unreadable: the receive path reports it
    }
  }

  /// The mark for the acknowledgement of a file held back until it is decoded
  /// (§9.4), to [to], the address of [fromHex], in [groupHex] or 1:1.
  bool? _displayMarkForFile(
          mycelium.Address to, String fromHex, String? groupHex) =>
      _displayMarkReadBy(to)
          ? _withholdsDeliveryStatusTo(hexToBytes(fromHex),
              groupHex == null ? const <int>[] : hexToBytes(groupHex))
          : null;

  /// Whether [frame] comes from a [contact] about which a decision has been
  /// made (§15.7), or answers an own join that still runs (§15.5) — asked
  /// here and by [_myceliumInboundAccept].
  bool _myceliumDecided(proto.ApplicationFrame frame, ContactInfo? contact) {
    final state = contact?.status;
    return state == 'accepted' ||
        state == 'pending_outgoing' ||
        (state == 'pending' &&
            frame.messageType ==
                proto.MessageType.MT_CONTACT_REQUEST_RESPONSE &&
            _myceliumJoinRunsTo(contact!));
  }

  /// Whether a group pair admits [frame] of [senderHex], who is no contact or
  /// one whose request is open (§15.5, §15.7) — asked at both places as well.
  bool _myceliumGroupPairTakes(proto.ApplicationFrame frame, String senderHex,
          ContactInfo? contact) =>
      (contact == null || contact.status == 'pending') &&
      _groupPairAdmits(frame, senderHex);

  /// Whether the application acknowledges [frame] for the display — the
  /// conditions of [handleApplicationFrame]. A file is acknowledged once it
  /// is decoded (§9.4): `_bulkReceiptsSend` says it then, and a later copy of
  /// its announcement says it again here.
  bool _displayMarkDue(proto.ApplicationFrame frame, String senderHex) {
    if (HarvestEvent.unknownTypeOf(frame) != null || frame.messageId.isEmpty) {
      return false;
    }
    final id = bytesToHex(Uint8List.fromList(frame.messageId));
    final group = bytesToHex(Uint8List.fromList(frame.groupId));
    if (group == senderHex || _suppressedReceiptMsgIds.contains(id)) {
      return false;
    }
    if (frame.messageType == proto.MessageType.MT_MEDIA_ANNOUNCE) {
      return _bulkMessage(group.isEmpty ? senderHex : group, id)?.mediaState ==
          MediaDownloadState.completed;
    }
    return isAckWorthy(frame.messageType);
  }
}

extension DisplayMarkOps on CleonaService {
  /// Asks the delivery layer's register for the display of the own message
  /// [messageIdHex] once more, as any later event of its sending does.
  @visibleForTesting
  void debugDisplayAskAgain(String messageIdHex) =>
      _reflectLegStatus(messageIdHex);

  /// The delivery layer's acknowledgement of [out], a sending of this run.
  void _displayMarkCame(mycelium.Outbound out) {
    if (out.acknowledgedWithheld == null) return;
    var id = _myceliumOutboundIds[out];
    if (id == null) {
      // Sent again at an edge: its shipment is new, its entry is not.
      final entry = myceliumMailbox
          ?.historyFor(out.to)
          .entries
          .where((e) =>
              e.outgoing && constantTimeEquals(e.identifier, out.identifier))
          .firstOrNull;
      final name =
          entry == null ? null : entry.name ?? _displayNameOf(entry.content);
      if (name == null) return; // no message of the application
      id = bytesToHex(name);
    }
    _displayMarkTake(id, out.to, out.acknowledgedWithheld);
  }

  /// The application's identifier of the message [content] is the frame of;
  /// `null` if it is none.
  Uint8List? _displayNameOf(Uint8List content) {
    if (content.isEmpty) return null;
    try {
      final id = proto.ApplicationFrame.fromBuffer(content).messageId;
      return id.length == 16 ? Uint8List.fromList(id) : null;
    } catch (_) {
      return null;
    }
  }

  /// [from] acknowledged the own message [messageIdHex] with the display mark
  /// [withheld]; `null` says nothing about the display. Never throws: the
  /// delivery layer closes its sending after this.
  void _displayMarkTake(
      String messageIdHex, mycelium.Address from, bool? withheld) {
    if (withheld == null || _disposed) return;
    try {
      final frame = _receiptFrame(
          userIdFrom(from), hexToBytes(messageIdHex), withheld);
      _handleDeliveryReceipt(HarvestEvent.fromApplicationFrame(
        frame: frame,
        senderDeviceId: null,
        deliveryId: null,
        snapshot: SenderIdentitySnapshot(
          senderDeviceId: null,
          senderUserId: Uint8List.fromList(frame.senderUserId),
          // The envelope proved the sender, and the delivery layer matched it
          // with the party the message went to (§9.2).
          outerSigStatus: OuterSigStatus.verified,
          verifiedDeviceEd25519Pk: null,
          verifiedDeviceMlDsaPk: null,
          newKeyDetectedForSenderUser: false,
          receivedAt: DateTime.now(),
        ),
      ));
      if (!withheld && _receiptOfShownMessage(frame)) {
        _sendTwinSync(proto.TwinSyncType.DELIVERY_MIRROR,
            Uint8List.fromList(frame.writeToBuffer()));
      }
    } catch (e) {
      _log.warn('display mark for ${messageIdHex.substring(0, 8)}: $e');
    }
  }

  /// A delivery receipt of [senderUserId] for [messageId], as it lies in a
  /// Type 18 (§14.7) — to the own devices only, never to a contact.
  proto.ApplicationFrame _receiptFrame(
      Uint8List senderUserId, Uint8List messageId, bool withheld) {
    final now = Int64(DateTime.now().millisecondsSinceEpoch);
    return proto.ApplicationFrame()
      ..recipientUserId = identity.userId
      ..senderUserId = senderUserId
      ..timestampMs = now
      ..messageId = SodiumFFI().randomBytes(16)
      ..messageType = proto.MessageType.MT_DELIVERY_RECEIPT
      ..payload = (proto.DeliveryReceipt()
            ..messageId = messageId
            ..deliveredAt = now
            ..withholdDeliveryStatus = withheld)
          .writeToBuffer();
  }

  /// Hands the acknowledgement of the delivery [identifier] from [from] on to
  /// the other own devices: this one holds no such sending. Once per
  /// identifier — every copy of the message is acknowledged. `false` where
  /// this is the only device.
  bool _receiptHandOn(
      Uint8List identifier, mycelium.Address from, bool withheld) {
    if (!_devices.values.any((d) => !d.isThisDevice)) return false;
    if (!_receiptsHandedOn.add(bytesToHex(identifier))) return true;
    while (_receiptsHandedOn.length > _kMyceliumOutboundsMax) {
      _receiptsHandedOn.remove(_receiptsHandedOn.first);
    }
    _log.info('mycelium: receipt ${bytesToHex(identifier.sublist(0, 3))} — '
        'no sending of this device, handed on to the other own devices '
        '(§14.7 Type 18)');
    _sendTwinSync(
        proto.TwinSyncType.DELIVERY_MIRROR,
        Uint8List.fromList(
            _receiptFrame(userIdFrom(from), identifier, withheld)
                .writeToBuffer()));
    return true;
  }

  /// `true` if the mirrored [frame] is an acknowledgement another own device
  /// handed on ([_receiptHandOn]) — then it is dealt with here. A device that
  /// does not hold the sending either changes nothing.
  bool _receiptHandedOnTake(proto.ApplicationFrame frame) {
    if (frame.messageType != proto.MessageType.MT_DELIVERY_RECEIPT) return false;
    final proto.DeliveryReceipt receipt;
    try {
      receipt = proto.DeliveryReceipt.fromBuffer(frame.payload);
    } catch (_) {
      return false; // the path of a delivery receipt reports it
    }
    if (receipt.messageId.length != mycelium.kIdentifierLength) return false;
    final p = myceliumMailbox;
    if (p == null ||
        !constantTimeEquals(
            Uint8List.fromList(frame.recipientUserId), identity.userId)) {
      return true;
    }
    final peer = bytesToHex(Uint8List.fromList(frame.senderUserId));
    final from = p.contactOrNull(peer)?.address ?? p.groupPairOrNull(peer)?.address;
    if (from == null) return true;
    final identifier = Uint8List.fromList(receipt.messageId);
    final withheld = receipt.withholdDeliveryStatus;
    final messages = p.identity.messages;
    final open = messages.openOf(identifier);
    if (open != null && open.to.sameIdentity(from)) {
      messages.acknowledged(open, from, withheld); // on to [_displayMarkCame]
    } else {
      _myceliumReceiptLate(identifier, from, withheld, handedOn: true);
    }
    return true;
  }
}
