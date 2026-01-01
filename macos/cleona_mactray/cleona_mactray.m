/*
 * cleona_mactray — the macOS menu bar icon of the daemon (v4_2 §22.6, §22.9).
 * ABI and start codes: cleona_mactray.h.
 *
 * ── THE MAIN THREAD — WHAT IS PROVEN AND WHAT IS NOT ────────────────────
 *
 * AppKit (NSStatusBar, NSStatusItem, NSMenu) is used here ONLY inside blocks
 * on the main dispatch queue, never on the calling thread. Apple documents
 * AppKit's user interface objects as main-thread objects; a menu click is
 * delivered by the main run loop.
 *
 * What is NOT proven in this repository (there is no Mac, D-95):
 *   1. whether the main thread of the daemon — a Dart program built with
 *      `dart build cli`, whose main thread the Dart embedder keeps — serves
 *      the main dispatch queue at all. If it does not, a block queued there
 *      never runs. cleona_mactray_start therefore waits a BOUNDED time and,
 *      when the block has not started, cancels it (it then does nothing when
 *      it runs later) and reports CLEONA_MACTRAY_MAIN_QUEUE_IDLE. No status
 *      item is then made and nothing hangs.
 *   2. whether, when the main queue does run, menu clicks reach the item
 *      without an `[NSApp run]` on the main thread.
 * The macOS CI probe (ios-build.yml, step "Menu bar probe") answers 1; 2 can
 * only be seen on a Mac with a person at it.
 *
 * Why a call ON the main thread is refused (CLEONA_MACTRAY_ON_MAIN_THREAD):
 * the start waits for a block on the main queue; waiting for it on the main
 * thread itself would deadlock. And a caller that holds the main thread is
 * the Dart embedder, which gives it back to its own loop, not to AppKit.
 */
#import <AppKit/AppKit.h>
#include <dispatch/dispatch.h>
#include <pthread.h>

#include "cleona_mactray.h"

/* Lifecycle. Guarded by g_lock; the AppKit objects below are touched only on
 * the main thread. */
enum {
  ST_IDLE = 0,    /* nothing made, start allowed */
  ST_PENDING,     /* start block queued, not yet run */
  ST_RUNNING,     /* start block running on the main thread */
  ST_STARTED,     /* status item exists */
  ST_STOPPING     /* stop block queued */
};

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_state = ST_IDLE;
/* Each start gets its own number; a start block of a cancelled start sees a
 * different number and does nothing. */
static uint64_t g_generation = 0;
static cleona_mactray_event_fn g_on_event = NULL;

/* Main thread only. */
static NSStatusItem *g_item = nil;
static id g_target = nil;

@interface CleonaMacTrayTarget : NSObject
- (void)chosen:(NSMenuItem *)item;
@end

@implementation CleonaMacTrayTarget
- (void)chosen:(NSMenuItem *)item {
  cleona_mactray_event_fn fn = NULL;
  pthread_mutex_lock(&g_lock);
  if (g_state == ST_STARTED) fn = g_on_event;
  pthread_mutex_unlock(&g_lock);
  /* A NativeCallable.listener on the Dart side: may be called from any
   * thread, returns at once. */
  if (fn != NULL) fn((int32_t)item.tag);
}
@end

int32_t cleona_mactray_on_main_thread(void) {
  return pthread_main_np() ? 1 : 0;
}

/* Main thread. */
static int32_t make_item(void) {
  [NSApplication sharedApplication];
  /* No Dock icon and no menu of its own: the daemon is not an app window. */
  [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
  NSStatusItem *item =
      [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
  if (item == nil || item.button == nil) {
    if (item != nil) [[NSStatusBar systemStatusBar] removeStatusItem:item];
    return CLEONA_MACTRAY_ITEM_FAILED;
  }
  g_target = [CleonaMacTrayTarget new];
  NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Cleona"];
  menu.autoenablesItems = NO;
  item.menu = menu;
  g_item = item;
  return CLEONA_MACTRAY_STARTED;
}

int32_t cleona_mactray_start(cleona_mactray_event_fn on_event, int32_t wait_ms) {
  if (pthread_main_np()) return CLEONA_MACTRAY_ON_MAIN_THREAD;

  pthread_mutex_lock(&g_lock);
  if (g_state != ST_IDLE) {
    pthread_mutex_unlock(&g_lock);
    return CLEONA_MACTRAY_ALREADY_STARTED;
  }
  g_state = ST_PENDING;
  g_on_event = on_event;
  const uint64_t generation = ++g_generation;
  pthread_mutex_unlock(&g_lock);

  __block int32_t result = CLEONA_MACTRAY_ITEM_FAILED;
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_main_queue(), ^{
    pthread_mutex_lock(&g_lock);
    if (g_state != ST_PENDING || g_generation != generation) {
      /* Cancelled by the bounded wait below: make nothing. */
      pthread_mutex_unlock(&g_lock);
      return;
    }
    g_state = ST_RUNNING;
    pthread_mutex_unlock(&g_lock);

    const int32_t r = make_item();

    pthread_mutex_lock(&g_lock);
    if (r == CLEONA_MACTRAY_STARTED) {
      g_state = ST_STARTED;
    } else {
      g_state = ST_IDLE;
      g_on_event = NULL;
    }
    pthread_mutex_unlock(&g_lock);
    result = r;
    dispatch_semaphore_signal(done);
  });

  const int64_t wait_ns = (int64_t)(wait_ms > 0 ? wait_ms : 0) * (int64_t)NSEC_PER_MSEC;
  if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, wait_ns)) == 0) {
    return result;
  }

  pthread_mutex_lock(&g_lock);
  if (g_state == ST_PENDING && g_generation == generation) {
    /* The main queue did not run the block: cancel it. */
    g_state = ST_IDLE;
    g_on_event = NULL;
    pthread_mutex_unlock(&g_lock);
    return CLEONA_MACTRAY_MAIN_QUEUE_IDLE;
  }
  pthread_mutex_unlock(&g_lock);
  /* The block started just as the wait ended; it only makes a few AppKit
   * objects, so its end is waited for. */
  dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
  return result;
}

/* Queues [block] to the main queue when the item exists. */
static int32_t enqueue(void (^block)(void)) {
  pthread_mutex_lock(&g_lock);
  const int ok = (g_state == ST_STARTED);
  pthread_mutex_unlock(&g_lock);
  if (!ok) return 0;
  dispatch_async(dispatch_get_main_queue(), ^{
    if (g_item != nil) block();
  });
  return 1;
}

static NSString *string_of(const char *utf8) {
  if (utf8 == NULL) return @"";
  NSString *s = [NSString stringWithUTF8String:utf8];
  return s != nil ? s : @"";
}

int32_t cleona_mactray_set_icon(const char *png_path, const char *description) {
  NSString *path = string_of(png_path);
  NSString *text = string_of(description);
  return enqueue(^{
    NSImage *image = [[NSImage alloc] initWithContentsOfFile:path];
    /* No image: the previous one stays (the same fail-safe as GTK and
     * Win32 — a tray that loses its icon at a state change is worse than
     * one that does not show the state in it). */
    if (image == nil) return;
    /* The menu bar is 22 pt high; 18 pt leaves the usual margin. */
    image.size = NSMakeSize(18, 18);
    image.accessibilityDescription = text;
    g_item.button.image = image;
  });
}

int32_t cleona_mactray_set_tooltip(const char *text) {
  NSString *tip = string_of(text);
  return enqueue(^{
    g_item.button.toolTip = tip;
  });
}

int32_t cleona_mactray_set_menu(const char *spec) {
  NSString *all = string_of(spec);
  return enqueue(^{
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Cleona"];
    menu.autoenablesItems = NO;
    for (NSString *line in [all componentsSeparatedByString:@"\n"]) {
      if (line.length == 0) continue;
      if ([line isEqualToString:@"-"]) {
        [menu addItem:[NSMenuItem separatorItem]];
        continue;
      }
      const NSRange tab = [line rangeOfString:@"\t"];
      if (tab.location == NSNotFound) continue;
      const NSInteger ident = [[line substringToIndex:tab.location] integerValue];
      NSString *title = [line substringFromIndex:tab.location + 1];
      NSMenuItem *entry =
          [[NSMenuItem alloc] initWithTitle:title
                                     action:(ident != 0 ? @selector(chosen:) : NULL)
                              keyEquivalent:@""];
      entry.tag = ident;
      if (ident != 0) {
        entry.target = g_target;
        entry.enabled = YES;
      } else {
        /* Information line (state, identities): greyed, not a command. */
        entry.enabled = NO;
      }
      [menu addItem:entry];
    }
    g_item.menu = menu;
  });
}

int32_t cleona_mactray_stop(int32_t wait_ms) {
  pthread_mutex_lock(&g_lock);
  if (g_state != ST_STARTED) {
    const int idle = (g_state == ST_IDLE);
    pthread_mutex_unlock(&g_lock);
    return idle ? 1 : 0;
  }
  g_state = ST_STOPPING;
  pthread_mutex_unlock(&g_lock);

  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  void (^remove)(void) = ^{
    if (g_item != nil) {
      [[NSStatusBar systemStatusBar] removeStatusItem:g_item];
      g_item = nil;
    }
    g_target = nil;
    pthread_mutex_lock(&g_lock);
    g_state = ST_IDLE;
    g_on_event = NULL;
    pthread_mutex_unlock(&g_lock);
    dispatch_semaphore_signal(done);
  };
  if (pthread_main_np()) {
    remove();
    return 1;
  }
  dispatch_async(dispatch_get_main_queue(), remove);
  const int64_t wait_ns = (int64_t)(wait_ms > 0 ? wait_ms : 0) * (int64_t)NSEC_PER_MSEC;
  return dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, wait_ns)) == 0 ? 1 : 0;
}
