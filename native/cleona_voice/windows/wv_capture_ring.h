/* wv_capture_ring.h — the bounded sample ring between the Windows capture
 * thread and cleona_voice_capture_read().
 *
 * Pure C without a Windows header, so that ../test/capture_ring_test.c builds
 * and checks it on every host. The ring knows no lock: the owner
 * (cleona_voice_windows.c) calls it with `cap_lock` held.
 *
 * ---------------------------------------------------------------------------
 * HOW LARGE, AND WHY (v4_2 §17.5, frame contract: 20 ms frames)
 * ---------------------------------------------------------------------------
 * WASAPI itself keeps about 20 ms (measured: a reader that pauses 30 ms gets
 * 358 of 500 frames in 10 s). The ring has to cover the pauses of the one
 * reader, the Dart event loop.
 *
 *   lower bound   the reader's pauses. A tick comes every 15 ms on Windows; a
 *                 busy loop pauses for 100 ms and more. 100 ms is also the
 *                 point where the sender starts to send silence instead
 *                 (`CallService.kCaptureStallThreshold`), so everything below
 *                 must be covered, with a margin for the packet in flight.
 *   upper bound   the peer. After a pause the backlog arrives at once, and the
 *                 peer's playback ring holds 8 frames (Windows, Linux,
 *                 Android). A longer backlog would be thrown away there — and
 *                 until then it is only old speech, i.e. delay.
 *
 * Both meet at 8 frames = 160 ms, the size the Linux backend uses. The ring
 * adds no delay while the reader keeps up: it then holds less than one frame.
 *
 * When it is full the OLDEST samples go: after a long pause the listener gets
 * the latest 160 ms, not the first 160 ms of the pause.
 */

#ifndef WV_CAPTURE_RING_H
#define WV_CAPTURE_RING_H

#include <stdint.h>
#include <string.h>

#define WV_CAPTURE_RING_FRAMES 8

typedef struct {
    int16_t* buf;   /* owned by the session, `cap` samples */
    int32_t  cap;
    int32_t  head;  /* next sample to read */
    int32_t  len;   /* samples queued */
} wv_capture_ring_t;

static inline void wv_capture_ring_clear(wv_capture_ring_t* r) {
    r->head = 0;
    r->len = 0;
}

/* Appends `n` samples; `src == NULL` appends silence. Never refuses: what does
 * not fit pushes the oldest samples out. Returns how many samples were lost. */
static inline int32_t wv_capture_ring_push(wv_capture_ring_t* r,
                                           const int16_t* src, int32_t n) {
    int32_t lost = 0;
    if (n <= 0 || r->cap <= 0) return 0;
    if (n > r->cap) {
        lost = n - r->cap;
        if (src) src += lost;
        n = r->cap;
    }
    int32_t over = r->len + n - r->cap;
    if (over > 0) {
        r->head = (r->head + over) % r->cap;
        r->len -= over;
        lost += over;
    }
    int32_t tail = (r->head + r->len) % r->cap;
    int32_t first = r->cap - tail;
    if (first > n) first = n;
    if (src) {
        memcpy(r->buf + tail, src, (size_t)first * sizeof(int16_t));
        memcpy(r->buf, src + first, (size_t)(n - first) * sizeof(int16_t));
    } else {
        memset(r->buf + tail, 0, (size_t)first * sizeof(int16_t));
        memset(r->buf, 0, (size_t)(n - first) * sizeof(int16_t));
    }
    r->len += n;
    return lost;
}

/* Takes exactly `n` samples, or nothing (I4). Returns 1 when `out` was
 * written, 0 when fewer than `n` are queued. */
static inline int wv_capture_ring_pop(wv_capture_ring_t* r, int16_t* out, int32_t n) {
    if (n <= 0 || r->len < n) return 0;
    int32_t first = r->cap - r->head;
    if (first > n) first = n;
    memcpy(out, r->buf + r->head, (size_t)first * sizeof(int16_t));
    memcpy(out + first, r->buf, (size_t)(n - first) * sizeof(int16_t));
    r->head = (r->head + n) % r->cap;
    r->len -= n;
    return 1;
}

#endif /* WV_CAPTURE_RING_H */
