/// The seam between the WebRTC door and the browser stack that speaks it
/// (S461 E-20 "g-8 b": libwebrtc) — what the delivery layer asks of one
/// session, and nothing of how the stack does it.
///
/// ── WHY AN INTERFACE ──────────────────────────────────────────────────────
///
/// The stack is a native component (`native/cleona_webrtc/`, bound in
/// `lib/core/link_io/webrtc_door_ffi.dart`). Until it is built and proven on
/// a platform (CLAUDE.md rule 14 M-7) the seam hands in nothing, and a node
/// is then neither a WebRTC door nor a WebRTC caller — the TLS door on 443
/// and everything else stay as they are. A probe hands in its own sessions.
///
/// ── WHAT A SESSION IS ─────────────────────────────────────────────────────
///
/// One ICE + DTLS 1.2 + SCTP data channel between this node and ONE peer, as
/// a browser makes it, without a broker: both ends know each other's ICE
/// credentials from the door key (`webrtc_door_ice.dart`), the caller knows
/// the door's certificate fingerprint from the entry. The UDP socket stays
/// on the Dart side: the session gets every datagram from the peer through
/// [WebrtcDoorSession.input] and hands every datagram for the peer to `out`
/// — so the door's gate (`WebrtcIceGate`) sees each packet first, and the
/// stack never answers a stranger.
///
/// The stack keeps its own consent checks on its own clock while the
/// session stands (G-13 a, "wie libwebrtc"); they leave through `out` like
/// every other datagram.
library;

import 'dart:typed_data';

/// One open session.
abstract class WebrtcDoorSession {
  /// A datagram that came from the peer (already past the gate on the door
  /// side).
  void input(Uint8List datagram);

  /// One message into the data channel — one 1,200-B packet. `false` when
  /// the channel is not open or the stack refused it.
  bool send(Uint8List message);

  /// Ends the session (DTLS close, no further datagram).
  void close();
}

/// What a session reports.
typedef WebrtcDoorEvents = ({
  void Function(Uint8List datagram) out,
  void Function(Uint8List message) message,
  void Function() opened,
  void Function() closed,
});

/// Opens a session — [door] true on the door's side (ICE controlled, DTLS
/// server), false on the caller's (ICE controlling, DTLS client).
/// [localAddress]/[remoteAddress] are `ip:port`, for the host candidates.
/// [certificate] and [key] (PEM) are the door's own on the door side, `null`
/// on the caller's side (the stack draws one per session, as a browser does).
/// [remoteFingerprint] (32 B) only on the caller's side. `null` when the
/// stack could not open one.
typedef WebrtcDoorSessionOpen = WebrtcDoorSession? Function({
  required bool door,
  required String localUfrag,
  required String localPwd,
  required String remoteUfrag,
  required String remotePwd,
  required String localAddress,
  required String remoteAddress,
  String? certificate,
  String? key,
  Uint8List? remoteFingerprint,
  required WebrtcDoorEvents events,
});

/// Draws the door's DTLS certificate as the stack does for a browser
/// (ECDSA P-256, self-signed) — PEM certificate and key, `null` when the
/// stack cannot.
typedef WebrtcDoorCertificateMake = Future<({String certificate, String key})?>
    Function();
