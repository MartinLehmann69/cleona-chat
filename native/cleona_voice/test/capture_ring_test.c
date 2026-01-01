/* capture_ring_test.c — the ring of the Windows capture thread, without Windows.
 *
 * Replays in virtual time what the capture thread and the reader do: a device
 * packet of 10 ms, 48 kHz, every 10 ms; a reader that pauses and then takes
 * every whole frame. No device, no thread, no clock. Samples are numbered, so
 * a lost, doubled or swapped one is seen.
 */

#include <stdio.h>
#include <string.h>

#include "../windows/wv_capture_ring.h"

#define FRAME  960   /* 20 ms at 48 kHz */
#define PACKET 480   /* 10 ms */
#define CAP    (FRAME * WV_CAPTURE_RING_FRAMES)

static int g_failed = 0;

static void check(int ok, const char* what, long got, long want) {
    printf("%s %s (got %ld, want %ld)\n", ok ? "PASS" : "FAIL", what, got, want);
    if (!ok) g_failed++;
}

static int16_t g_buf[CAP];

static wv_capture_ring_t fresh(void) {
    wv_capture_ring_t r;
    memset(g_buf, 0x5A, sizeof(g_buf));
    r.buf = g_buf;
    r.cap = CAP;
    wv_capture_ring_clear(&r);
    return r;
}

/* Never 0 (that is silence) and no short period. */
static int16_t sample_at(int64_t i) { return (int16_t)(1 + i % 32000); }

static int32_t push_numbered(wv_capture_ring_t* r, int64_t from, int32_t n) {
    static int16_t src[CAP * 2];
    for (int32_t i = 0; i < n; i++) src[i] = sample_at(from + i);
    return wv_capture_ring_push(r, src, n);
}

/* 10 s of device time against a reader that pauses `pause_ms` each time.
 * Returns the frames read; *out_lost counts lost samples, *out_broken frames
 * that do not continue the one before although nothing was lost. */
static int32_t replay(int32_t pause, int64_t* out_lost, int32_t* out_broken) {
    wv_capture_ring_t r = fresh();
    int16_t frame[FRAME];
    int64_t written = 0, next = 0;
    int32_t frames = 0;
    *out_lost = 0;
    *out_broken = 0;
    for (int32_t t = 10; t <= 10000; t += 10) {
        *out_lost += push_numbered(&r, written, PACKET);
        written += PACKET;
        if (t % pause != 0) continue;
        while (wv_capture_ring_pop(&r, frame, FRAME)) {
            frames++;
            if (*out_lost == 0) {
                for (int32_t i = 0; i < FRAME; i++) {
                    if (frame[i] != sample_at(next + i)) { (*out_broken)++; break; }
                }
                next += FRAME;
            }
        }
    }
    return frames;
}

int main(void) {
    /* Pauses the ring must cover without a loss. */
    static const int32_t covered[] = { 10, 20, 40, 100, 160 };
    for (size_t k = 0; k < sizeof(covered) / sizeof(covered[0]); k++) {
        int64_t lost; int32_t broken;
        int32_t frames = replay(covered[k], &lost, &broken);
        /* A device second that ends inside the last pause is still queued. */
        int32_t want = (10000 / covered[k]) * covered[k] / 20;
        printf("pause %d ms\n", covered[k]);
        check(frames == want, "  every frame arrives", frames, want);
        check(lost == 0, "  no sample lost", (long)lost, 0);
        check(broken == 0, "  samples in order", broken, 0);
    }

    /* A longer pause: exactly the ring, no more. Nothing piles up over time. */
    {
        int64_t lost; int32_t broken;
        int32_t frames = replay(250, &lost, &broken);
        check(frames == 40 * WV_CAPTURE_RING_FRAMES,
              "pause 250 ms: 8 frames per pause", frames, 40 * WV_CAPTURE_RING_FRAMES);
        check(lost == 40 * (250 * 48 - CAP), "pause 250 ms: the rest is counted",
              (long)lost, 40L * (250 * 48 - CAP));
    }

    /* Full: the oldest go, the newest stay. */
    {
        wv_capture_ring_t r = fresh();
        int16_t frame[FRAME];
        push_numbered(&r, 0, CAP);
        int32_t lost = push_numbered(&r, CAP, PACKET);
        check(lost == PACKET, "overflow reports what was lost", lost, PACKET);
        check(wv_capture_ring_pop(&r, frame, FRAME) == 1 && frame[0] == sample_at(PACKET),
              "overflow drops the oldest samples", frame[0], sample_at(PACKET));
        check(r.len == CAP - FRAME, "fill level after one frame", r.len, CAP - FRAME);
    }

    /* A packet larger than the ring keeps its end. */
    {
        wv_capture_ring_t r = fresh();
        int16_t frame[FRAME];
        push_numbered(&r, 0, 100);
        int32_t lost = push_numbered(&r, 100, CAP + 30);
        check(lost == 130, "oversized packet: loss", lost, 130);
        check(wv_capture_ring_pop(&r, frame, FRAME) == 1 && frame[0] == sample_at(130),
              "oversized packet: its end stays", frame[0], sample_at(130));
    }

    /* Silence is written, not skipped; a short fill gives nothing (I4). */
    {
        wv_capture_ring_t r = fresh();
        int16_t frame[FRAME];
        memset(frame, 0x5A, sizeof(frame));
        wv_capture_ring_push(&r, NULL, FRAME - 1);
        check(wv_capture_ring_pop(&r, frame, FRAME) == 0 && frame[0] == 0x5A5A,
              "one sample short: nothing written", frame[0], 0x5A5A);
        wv_capture_ring_push(&r, NULL, 1);
        long sum = 0;
        int got = wv_capture_ring_pop(&r, frame, FRAME);
        for (int32_t i = 0; i < FRAME; i++) sum += frame[i] != 0;
        check(got == 1 && sum == 0, "silence is a frame of zeroes", sum, 0);
    }

    printf("%s\n", g_failed ? "RESULT: FAILED" : "RESULT: OK");
    return g_failed ? 1 : 0;
}
