// §11.6a — the private WebRTC door (D-176 (1) and (2); S461 E-20, E-24;
// build plan `mycelium/berichte/S461-BAUPLAN-WEBRTC-TUER-TARNUNG.md` 1.5).
//
// ── WHAT THIS FILE DOES ──────────────────────────────────────────────────
//
// The door is private or public as one (`door_setting.dart`), and the
// identity's chosen contacts are the same for both kinds
// (`cleona_service_door_for_contacts.dart`, [kPrivateDoorToArea]). This file
// hands the WebRTC entries of a private door to those contacts as message type 219
// (`MT_PRIVATE_WEBRTC_DOOR`), only to a contact that showed
// [kCapPrivateWebrtcDoor] (1024) — a 4.2.11 reader of 218 would drop a list
// with an entry it does not know, the TLS doors included, so the two kinds
// never share a payload. It runs on the same edge as 218 (`privateDoorEdge`),
// never on a clock; it remembers per contact what it handed over last.

part of 'cleona_service.dart';

/// What each contact got last of the WebRTC door: hex → `{'v': print}`.
const String kPrivateWebrtcDoorSentArea = 'private_webrtc_door_sent';

/// The private WebRTC doors received: hex → `{'d': list hex, 'at': ms}`.
const String kPrivateWebrtcDoorInArea = 'private_webrtc_door_in';

extension CleonaServicePrivateWebrtcDoor on CleonaService {
  /// The edge's second half: each chosen contact that reads 219 gets what it
  /// lacks; one that should hold nothing any more gets the revocation once.
  Future<void> _privateWebrtcDoorSendDue() async {
    final p = myceliumMailbox;
    if (p == null) return;
    final own = seam.privateWebrtcDoorOwn(p.host);
    final Map<String, Map<String, dynamic>> chosen, sent;
    try {
      chosen = store.loadArea(kPrivateDoorToArea);
      sent = store.loadArea(kPrivateWebrtcDoorSentArea);
    } catch (e) {
      _log.warn('private WebRTC door: store unreadable ($e) — nothing sent');
      return;
    }
    for (final hex in {...chosen.keys, ...sent.keys}) {
      if (_contacts[hex]?.status != 'accepted') continue;
      final want = privateWebrtcDoorDue(
        capable: capabilitiesOf(hex) & kCapPrivateWebrtcDoor != 0,
        chosen: chosen.containsKey(hex),
        own: own,
        last: sent[hex]?['v'] as String? ?? '',
      );
      if (want == null) continue;
      final ok = await sendToUser(
        recipientUserId: hexToBytes(hex),
        messageType: proto.MessageType.MT_PRIVATE_WEBRTC_DOOR,
        payload: privateWebrtcDoorsBytes(want),
      );
      if (!ok) {
        _log.warn('private WebRTC door: not handed over to ${_pdShort(hex)}');
        continue;
      }
      final doorsPrint = webrtcDoorsPrint(want);
      try {
        if (doorsPrint.isEmpty) {
          store.removeEntry(kPrivateWebrtcDoorSentArea, hex);
        } else {
          store.putEntry(kPrivateWebrtcDoorSentArea, hex, {'v': doorsPrint});
        }
      } catch (_) {}
      _log.info('private WebRTC door: ${want.isEmpty ? 'revocation' : '${want.length} '
          'entr${want.length == 1 ? 'y' : 'ies'}'} to ${_pdShort(hex)}');
    }
  }

  /// `MT_PRIVATE_WEBRTC_DOOR`: a contact's private WebRTC doors (or their
  /// revocation). From an accepted contact only; kept and handed to the host.
  void _privateWebrtcDoorReceived(HarvestEvent event) {
    final from = event.senderUserId.hex;
    if (_contacts[from]?.status != 'accepted') {
      _log.info('private WebRTC door from ${_pdShort(from)}: no contact — dropped');
      return;
    }
    final doors = privateWebrtcDoorsFrom(Uint8List.fromList(event.payload));
    if (doors == null) {
      _log.warn('private WebRTC door from ${_pdShort(from)}: unreadable — dropped');
      return;
    }
    final at = DateTime.now();
    try {
      if (doors.isEmpty) {
        store.removeEntry(kPrivateWebrtcDoorInArea, from);
      } else {
        store.putEntry(kPrivateWebrtcDoorInArea, from, {
          'd': bytesToHex(privateWebrtcDoorsBytes(doors)),
          'at': at.millisecondsSinceEpoch,
        });
      }
    } catch (e) {
      _log.warn('private WebRTC door from ${_pdShort(from)}: not saved ($e)');
    }
    final p = myceliumMailbox;
    if (p != null) {
      seam.privateWebrtcDoorTake(
          p.host, '${identity.userIdHex}:$from', doors, at: at);
    }
    _log.info('private WebRTC door from ${_pdShort(from)}: '
        '${doors.isEmpty ? 'revoked' : '${doors.length} kept'}');
  }

  /// The attach: the private WebRTC doors of earlier runs go to the host
  /// again — only those of contacts that are accepted now.
  void _privateWebrtcDoorAttach(mycelium.Mailbox p) {
    final Map<String, Map<String, dynamic>> rows;
    try {
      rows = store.loadArea(kPrivateWebrtcDoorInArea);
    } catch (_) {
      return;
    }
    rows.forEach((hex, v) {
      if (_contacts[hex]?.status != 'accepted') return;
      final raw = v['d'];
      if (raw is! String) return;
      final doors = privateWebrtcDoorsFrom(hexToBytes(raw));
      if (doors == null || doors.isEmpty) return;
      final ms = v['at'];
      seam.privateWebrtcDoorTake(p.host, '${identity.userIdHex}:$hex', doors,
          at: ms is int ? DateTime.fromMillisecondsSinceEpoch(ms) : null);
    });
  }
}
