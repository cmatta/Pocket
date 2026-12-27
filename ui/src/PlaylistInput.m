#import <AppKit/AppKit.h>

typedef struct { float x, y; } PocketContextClick;

// AppKit dispatch and the Blood window loop both run on the main thread.
enum { pocketContextCapacity = 32 };
static PocketContextClick contextClicks[pocketContextCapacity];
static unsigned contextHead, contextCount;
static id contextMonitor;
static __weak NSWindow *contextWindow;

static NSWindow *pocketWindow(void) {
    NSWindow *main = NSApp.mainWindow;
    if ([main.title isEqualToString:@"Pocket"]) return main;
    NSWindow *key = NSApp.keyWindow;
    if ([key.title isEqualToString:@"Pocket"]) return key;

    // AppKit can assign main/key status after the window loop starts.
    for (NSWindow *window in NSApp.windows) {
        if ([window.title isEqualToString:@"Pocket"]) return window;
    }
    return nil;
}

void pocket_install_playlist_input(void) {
    if (contextMonitor) return;
    contextWindow = pocketWindow();
    contextMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:
        NSEventMaskRightMouseDown handler:^NSEvent *(NSEvent *event) {
        NSWindow *target = contextWindow;
        if (!target) {
            target = pocketWindow();
            contextWindow = target;
        }
        if (!target || event.window != target) return event;

        NSView *content = target.contentView;
        NSPoint location = event.locationInWindow;
        if (!content || !NSPointInRect(location, target.contentLayoutRect)) return event;
        NSPoint point = [content convertPoint:location fromView:nil];
        NSRect bounds = content.bounds;
        if (!NSPointInRect(point, bounds)) return event;

        unsigned tail = (contextHead + contextCount) % pocketContextCapacity;
        contextClicks[tail] = (PocketContextClick) {
            .x = (float)(point.x - NSMinX(bounds)),
            .y = (float)(content.isFlipped ? point.y - NSMinY(bounds) : NSMaxY(bounds) - point.y)
        };
        if (contextCount < pocketContextCapacity) {
            contextCount++;
        } else {
            contextHead = (contextHead + 1) % pocketContextCapacity;
        }
        // Blood decides which rows have context actions; preserve normal AppKit dispatch.
        return event;
    }];
}

void pocket_uninstall_playlist_input(void) {
    if (contextMonitor) [NSEvent removeMonitor:contextMonitor];
    contextMonitor = nil;
    contextWindow = nil;
    contextHead = 0;
    contextCount = 0;
}

uint8_t pocket_next_context_click(PocketContextClick *point) {
    if (!contextCount) return 0;
    *point = contextClicks[contextHead];
    contextHead = (contextHead + 1) % pocketContextCapacity;
    contextCount--;
    return 1;
}
