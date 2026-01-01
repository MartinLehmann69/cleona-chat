/*
 * cleona_webrtc.h — the C interface of the WebRTC door's browser stack
 * (D-176 (2); S461 E-20 "g-8 b": libwebrtc; E-24 "g-14 b, g-13 a").
 *
 * Bound in Dart by lib/core/link_io/webrtc_door_ffi.dart (ABI 1). The Dart
 * side owns the UDP socket: every datagram from the peer goes in through
 * cleona_webrtc_session_input, every datagram the stack sends comes out
 * through the event callback (kind 1). The stack owns ICE (with the
 * credentials it is given — no SDP, no broker, no STUN/TURN server), DTLS 1.2
 * and the SCTP data channel, and it keeps its own consent checks while a
 * session stands, exactly as libwebrtc does (G-13 a).
 *
 * Threading: the callback runs on a thread of the stack. `data` is
 * allocated by the stack with malloc and belongs to the receiver, which
 * frees it with cleona_webrtc_free.
 */
#ifndef CLEONA_WEBRTC_H
#define CLEONA_WEBRTC_H

#include <stdint.h>

#if defined(_WIN32)
#define CLEONA_WEBRTC_EXPORT __declspec(dllexport)
#else
#define CLEONA_WEBRTC_EXPORT __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* Event kinds of the callback. */
#define CLEONA_WEBRTC_EV_OUT 1     /* a datagram for the peer */
#define CLEONA_WEBRTC_EV_MESSAGE 2 /* a data channel message */
#define CLEONA_WEBRTC_EV_OPENED 3  /* the data channel is open */
#define CLEONA_WEBRTC_EV_CLOSED 4  /* the session ended; no event follows */

typedef void (*cleona_webrtc_event_fn)(int64_t session, int32_t kind,
                                       uint8_t *data, int32_t len);

/* The ABI version: 1. */
CLEONA_WEBRTC_EXPORT int32_t cleona_webrtc_abi(void);

/* 1 when libwebrtc is linked in, 0 for the skeleton (no stack). */
CLEONA_WEBRTC_EXPORT int32_t cleona_webrtc_stack(void);

/* Draws a certificate as the browser stack does for a peer connection
 * (rtc::RTCCertificateGenerator, ECDSA P-256, self-signed) and writes the
 * PEM certificate and the PEM private key, NUL-terminated. 0 on success. */
CLEONA_WEBRTC_EXPORT int32_t cleona_webrtc_certificate_make(char *cert_pem,
                                                            int32_t cert_cap,
                                                            char *key_pem,
                                                            int32_t key_cap);

/* Opens one session. door = 1: ICE controlled, DTLS server, cert_pem/key_pem
 * are the door's own; door = 0: ICE controlling, DTLS client, cert_pem and
 * key_pem empty (a certificate is drawn per session), remote_fingerprint the
 * 32-byte SHA-256 of the door's certificate. Addresses are "ip:port".
 * Returns a handle > 0, or 0 when no session could be opened. */
CLEONA_WEBRTC_EXPORT int64_t cleona_webrtc_session_open(
    int32_t door, const char *local_ufrag, const char *local_pwd,
    const char *remote_ufrag, const char *remote_pwd,
    const char *local_address, const char *remote_address,
    const char *cert_pem, const char *key_pem,
    const uint8_t *remote_fingerprint, cleona_webrtc_event_fn on_event);

/* A datagram that came from the peer. Returns 0. */
CLEONA_WEBRTC_EXPORT int32_t cleona_webrtc_session_input(int64_t session,
                                                         const uint8_t *data,
                                                         int32_t len);

/* One binary data channel message. 0 when queued, -1 otherwise. */
CLEONA_WEBRTC_EXPORT int32_t cleona_webrtc_session_send(int64_t session,
                                                        const uint8_t *data,
                                                        int32_t len);

/* Ends the session; CLEONA_WEBRTC_EV_CLOSED follows once. */
CLEONA_WEBRTC_EXPORT void cleona_webrtc_session_close(int64_t session);

/* Frees `data` handed out by the callback. */
CLEONA_WEBRTC_EXPORT void cleona_webrtc_free(uint8_t *data);

#ifdef __cplusplus
}
#endif

#endif /* CLEONA_WEBRTC_H */
