// §11.6a "Where door entries travel" — the private door (D-176 (1), template
// `mycelium/berichte/S458-VORLAGE-TUER-PRIVAT-WEBRTC.md` part A; built in
// 4.2.11 by owner decision S457 E-34).
//
// ── WHAT THIS FILE DOES ──────────────────────────────────────────────────
//
// A door is public or private by its user's choice (device value,
// `door_setting.dart`). A private door's entries stay out of `.d` and `0x07`
// (`mycelium/lib/host_door.dart`) and travel as an ordinary delivery — sealed
// end to end like a message, through [sendToUser] and the mailbox, with its
// retries and its post box (§8.2, §9.3) — to the contacts this identity
// chose, and only to a contact that has shown [kCapPrivateDoor] in its
// capability notice (§16.2.5). The model is the way the capability notice
// itself goes (`cleona_service_shared_key.dart`, `MT_CAPABILITY_NOTICE`):
// once per contact and value, remembered in a store area.
//
// ── WHEN SOMETHING IS SENT (working rule 5) ──────────────────────────────
//
// Only at an edge, and only what differs from what the contact got last
// ([kPrivateDoorSentArea]): the door's own entries changed at the end of a
// round (it opened or closed, an address or the key changed —
// `HostDoor.onOwnChanged`), the user changed the choice, or a chosen contact
// showed the bit. A contact deselected, a door made public or closed gets the
// revocation (count 0) once, and only if it holds something. Nothing
// periodic.
//
// ── WHERE IT LIES ────────────────────────────────────────────────────────
//
// In this identity's store (the same encrypted store as its contacts,
// §4.5.3): which contacts are chosen ([kPrivateDoorToArea]), what each got
// last ([kPrivateDoorSentArea]), and the private doors received from contacts
// ([kPrivateDoorInArea]), handed to the host at every attach. The contacts
// are the identity's, so is the choice — the door itself is the host's.

part of 'cleona_service.dart';

/// The contacts this identity chose for its private door: hex → `{}`.
const String kPrivateDoorToArea = 'private_door_to';

/// What each contact got last: hex → `{'v': print}` (`privateDoorsPrint`);
/// no row = nothing held.
const String kPrivateDoorSentArea = 'private_door_sent';

/// The private doors received: hex → `{'d': list hex, 'at': ms}`.
const String kPrivateDoorInArea = 'private_door_in';

final Expando<bool> _privateDoorRunning = Expando('private door edge running');
final Expando<bool> _privateDoorAgain = Expando('private door edge again');

extension CleonaServicePrivateDoor on CleonaService {
  String _pdShort(String h) => h.length > 8 ? h.substring(0, 8) : h;

  /// The contacts chosen for the private door (hex, sorted).
  List<String> get privateDoorChosen {
    try {
      return store.loadArea(kPrivateDoorToArea).keys.toList()..sort();
    } catch (_) {
      return const [];
    }
  }

  /// The user's choice: public or private ([private]) and, for this
  /// identity, the contacts that get a private door. Only accepted contacts
  /// are kept. `false` without a host.
  Future<bool> privateDoorApply(bool private, List<String> contacts) async {
    final p = myceliumMailbox;
    if (p == null) return false;
    if (!seam.doorPrivateSet(p.host, private)) return false;
    final want = {
      for (final c in contacts)
        if (_contacts[c]?.status == 'accepted') c
    };
    try {
      for (final old in store.loadArea(kPrivateDoorToArea).keys) {
        if (!want.contains(old)) store.removeEntry(kPrivateDoorToArea, old);
      }
      for (final c in want) {
        store.putEntry(kPrivateDoorToArea, c, const {});
      }
    } catch (e) {
      _log.warn('private door: choice not saved ($e)');
      return false;
    }
    // A chosen contact that has not shown the bit learns this identity's
    // bits once (per value, as before the first delivery, §16.2.5) — its
    // answer shows its own ([_privateDoorNoticed]).
    for (final c in want) {
      if (capabilitiesOf(c) & kCapPrivateDoor == 0) {
        unawaited(_capabilityNoticeFirst(
            hexToBytes(c), proto.MessageType.MT_PRIVATE_DOOR, null));
      }
    }
    // The mode is the host's: every identity on it hands over or revokes.
    for (final d in servicesOnHost(p.host, this)) {
      d.privateDoorEdge();
    }
    _log.info('Quiet door ${private ? 'private' : 'public'}, '
        '${want.length} contact(s) chosen — by the user (D-176)');
    onStateChanged?.call();
    return true;
  }

  /// The edge: hands each chosen contact what it lacks, revokes where it
  /// holds what it should no longer. One run at a time; an edge during a
  /// run makes one more.
  void privateDoorEdge() {
    if (_privateDoorRunning[this] == true) {
      _privateDoorAgain[this] = true;
      return;
    }
    _privateDoorRunning[this] = true;
    unawaited(() async {
      try {
        do {
          _privateDoorAgain[this] = false;
          await _privateDoorSendDue();
          // S461: the same edge hands over the private WebRTC door (219).
          await _privateWebrtcDoorSendDue();
        } while (_privateDoorAgain[this] == true);
      } catch (e) {
        _log.warn('private door: edge aborted ($e)');
      } finally {
        _privateDoorRunning[this] = false;
      }
    }());
  }

  Future<void> _privateDoorSendDue() async {
    final p = myceliumMailbox;
    if (p == null) return;
    final own = seam.privateDoorOwn(p.host);
    final Map<String, Map<String, dynamic>> chosen, sent;
    try {
      chosen = store.loadArea(kPrivateDoorToArea);
      sent = store.loadArea(kPrivateDoorSentArea);
    } catch (e) {
      _log.warn('private door: store unreadable ($e) — nothing sent');
      return;
    }
    var handed = 0;
    for (final hex in {...chosen.keys, ...sent.keys}) {
      if (_contacts[hex]?.status != 'accepted') continue;
      // Never to a contact that did not show the bit — not even a
      // revocation: 4.2.8–4.2.10 would discard the type (and never show it).
      final want = privateDoorDue(
        capable: capabilitiesOf(hex) & kCapPrivateDoor != 0,
        chosen: chosen.containsKey(hex),
        own: own,
        last: sent[hex]?['v'] as String? ?? '',
      );
      if (want == null) continue;
      final fingerprint = privateDoorsPrint(want);
      final ok = await sendToUser(
        recipientUserId: hexToBytes(hex),
        messageType: proto.MessageType.MT_PRIVATE_DOOR,
        payload: privateDoorsBytes(want),
      );
      if (!ok) {
        _log.warn('private door: not handed over to ${_pdShort(hex)}');
        continue;
      }
      try {
        if (fingerprint.isEmpty) {
          store.removeEntry(kPrivateDoorSentArea, hex);
        } else {
          store.putEntry(kPrivateDoorSentArea, hex, {'v': fingerprint});
        }
      } catch (_) {}
      handed++;
      _log.info('private door: ${want.isEmpty ? 'revocation' : '${want.length} '
          'entr${want.length == 1 ? 'y' : 'ies'}'} to ${_pdShort(hex)}');
    }
    if (handed > 0) _log.info('private door: $handed contact(s) served');
  }

  /// A contact showed [kCapPrivateDoor] (`_capabilityNoticeReceived`): it
  /// learns this identity's bits once per value, so that it may answer with
  /// its own door (no loop: each side sends its notice once per value), and
  /// it gets the door if it is chosen.
  void _privateDoorNoticed(String hex) {
    if (_contacts[hex]?.status != 'accepted') return;
    unawaited(_capabilityNoticeFirst(
        hexToBytes(hex), proto.MessageType.MT_PRIVATE_DOOR, null));
    privateDoorEdge();
  }

  /// `MT_PRIVATE_DOOR`: a contact's private doors (or their revocation).
  /// From an accepted contact only; kept in the store and handed to the
  /// host, which knocks at them like at any door (§11.6a "Who knocks").
  void _privateDoorReceived(HarvestEvent event) {
    final from = event.senderUserId.hex;
    if (_contacts[from]?.status != 'accepted') {
      _log.info('private door from ${_pdShort(from)}: no contact — dropped');
      return;
    }
    final doors = privateDoorsFrom(Uint8List.fromList(event.payload));
    if (doors == null) {
      _log.warn('private door from ${_pdShort(from)}: unreadable — dropped');
      return;
    }
    final at = DateTime.now();
    try {
      if (doors.isEmpty) {
        store.removeEntry(kPrivateDoorInArea, from);
      } else {
        store.putEntry(kPrivateDoorInArea, from, {
          'd': bytesToHex(privateDoorsBytes(doors)),
          'at': at.millisecondsSinceEpoch,
        });
      }
    } catch (e) {
      _log.warn('private door from ${_pdShort(from)}: not saved ($e)');
    }
    final p = myceliumMailbox;
    if (p != null) {
      seam.privateDoorTake(p.host, '${identity.userIdHex}:$from', doors, at: at);
    }
    _log.info('private door from ${_pdShort(from)}: '
        '${doors.isEmpty ? 'revoked' : '${doors.length} entr'
            '${doors.length == 1 ? 'y' : 'ies'} kept'}');
  }

  /// The attach: the private doors received in earlier runs go to the host
  /// again — only those of contacts still accepted.
  void _privateDoorAttach(mycelium.Mailbox p) {
    final Map<String, Map<String, dynamic>> rows;
    try {
      rows = store.loadArea(kPrivateDoorInArea);
    } catch (_) {
      return;
    }
    rows.forEach((hex, v) {
      if (_contacts[hex]?.status != 'accepted') return;
      final raw = v['d'];
      if (raw is! String) return;
      final doors = privateDoorsFrom(hexToBytes(raw));
      if (doors == null || doors.isEmpty) return;
      final ms = v['at'];
      seam.privateDoorTake(p.host, '${identity.userIdHex}:$hex', doors,
          at: ms is int ? DateTime.fromMillisecondsSinceEpoch(ms) : null);
    });
  }
}
