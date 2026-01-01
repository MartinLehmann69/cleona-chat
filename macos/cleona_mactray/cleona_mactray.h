/*
 * cleona_mactray — the macOS menu bar icon of the daemon (v4_2 §22.6
 * "tray via NSStatusBar FFI", §22.9 one indicator: the readiness state).
 *
 * Bound from Dart by lib/core/tray/mac_status_bar.dart; driven by
 * lib/core/tray/native_tray_macos.dart. Built by scripts/build-macos-libs.sh
 * (target cleona_mactray) into Contents/Frameworks/libcleona_mactray.dylib.
 *
 * THE MAIN THREAD (open, see cleona_mactray.m): AppKit objects must be made
 * and used on the main thread, with the main run loop serving the main
 * dispatch queue. The daemon is a plain Dart program; whether its main thread
 * serves the main queue is NOT proven in this repository. This library never
 * touches AppKit off the main thread: it hands every AppKit step to the main
 * queue and, at start, waits a bounded time for the main queue to run it.
 * The start code says which case happened.
 */
#ifndef CLEONA_MACTRAY_H
#define CLEONA_MACTRAY_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CLEONA_MACTRAY_API __attribute__((visibility("default")))

/* Start codes of cleona_mactray_start. Must match mac_status_bar.dart. */
#define CLEONA_MACTRAY_STARTED            1  /* status item made on the main queue */
#define CLEONA_MACTRAY_MAIN_QUEUE_IDLE    0  /* main queue did not run within the wait; nothing made */
#define CLEONA_MACTRAY_ALREADY_STARTED   -1
#define CLEONA_MACTRAY_ON_MAIN_THREAD    -2  /* caller holds the main thread; refused (would deadlock) */
#define CLEONA_MACTRAY_ITEM_FAILED       -3  /* NSStatusBar returned no item/button */

/* Menu identifiers reported through the event callback (same numbers as the
 * Windows tray, native_tray_windows.dart _IDM_*). */
#define CLEONA_MACTRAY_EVENT_SHOW  1001
#define CLEONA_MACTRAY_EVENT_STOP  1002
#define CLEONA_MACTRAY_EVENT_START 1003
#define CLEONA_MACTRAY_EVENT_QUIT  1004

typedef void (*cleona_mactray_event_fn)(int32_t event);

/* Starts the status item. [on_event] is called on the main thread for every
 * chosen menu item with its identifier; it must stay valid until
 * cleona_mactray_stop returned 1. Waits at most [wait_ms] for the main queue.
 * Returns one of the CLEONA_MACTRAY_* start codes. */
CLEONA_MACTRAY_API int32_t cleona_mactray_start(cleona_mactray_event_fn on_event,
                                                int32_t wait_ms);

/* 1 when the calling thread is the process's main thread, else 0. Diagnostic
 * for the probe: tells on which thread Dart calls in. */
CLEONA_MACTRAY_API int32_t cleona_mactray_on_main_thread(void);

/* Image of the status item from a PNG file, with [description] as its
 * accessibility text (UTF-8). Queued to the main queue; returns 1 when
 * queued, 0 when not started. */
CLEONA_MACTRAY_API int32_t cleona_mactray_set_icon(const char *png_path,
                                                   const char *description);

/* Hover text of the status item (UTF-8). Queued; 1 when queued. */
CLEONA_MACTRAY_API int32_t cleona_mactray_set_tooltip(const char *text);

/* The menu (UTF-8), in the format of trayMenuSpec (native_tray_windows.dart):
 * lines separated by '\n'; "-" is a separator, every other line is
 * "<id>\t<text>", id 0 an information line (greyed, not selectable).
 * Queued; 1 when queued. */
CLEONA_MACTRAY_API int32_t cleona_mactray_set_menu(const char *spec);

/* Removes the status item on the main queue and waits at most [wait_ms].
 * Returns 1 when the item is gone (or was never made) — only then may the
 * callback given to cleona_mactray_start be released. */
CLEONA_MACTRAY_API int32_t cleona_mactray_stop(int32_t wait_ms);

#ifdef __cplusplus
}
#endif

#endif /* CLEONA_MACTRAY_H */
