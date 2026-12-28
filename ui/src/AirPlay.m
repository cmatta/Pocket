#import <AVKit/AVKit.h>
#import <os/log.h>

AVPlayer *PocketPlayer(void);

// Blood's transparent, full-size title bar passes clicks through to Metal.
// Keep the empty top of the sidebar in AppKit's input path.
@interface PocketTitleBar : NSView
@property NSRect beforeFill;
@end

@implementation PocketTitleBar
- (void)viewWillStartLiveResize {
    [super viewWillStartLiveResize];
    os_log(OS_LOG_DEFAULT, "Pocket live resize began");
}
- (void)viewDidEndLiveResize {
    [super viewDidEndLiveResize];
    os_log(OS_LOG_DEFAULT, "Pocket live resize ended");
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }

- (void)mouseDown:(NSEvent *)event {
    if (event.clickCount != 2) {
        [self.window performWindowDragWithEvent:event];
        return;
    }
    NSString *action = [NSUserDefaults.standardUserDefaults stringForKey:@"AppleActionOnDoubleClick"];
    if ([action isEqualToString:@"Fill"]) {
        NSWindow *window = self.window;
        NSScreen *screen = window.screen;
        if (!screen || (window.styleMask & NSWindowStyleMaskFullScreen)) return;
        NSRect target = screen.visibleFrame;
        if (NSEqualRects(window.frame, target)) {
            if (NSIsEmptyRect(self.beforeFill)) return;
            target = [window constrainFrameRect:self.beforeFill toScreen:screen];
            self.beforeFill = NSZeroRect;
        } else {
            self.beforeFill = window.frame;
        }
        [window setFrame:target display:YES];
    } else if ([action isEqualToString:@"Minimize"]) [self.window performMiniaturize:self];
    else if (![action isEqualToString:@"None"]) [self.window performZoom:self];
}
@end

// One desktop window, updated on the AppKit main thread.
static PocketTitleBar *titleBar;
static AVRoutePickerView *picker;
static id resizeObserver;

static void layoutPicker(NSView *root) {
    // Mirror draw_library_window and draw_deck. The desktop minimum is 900 pt.
    NSRect bounds = root.bounds;
    CGFloat width = NSWidth(bounds) - 205;
    CGFloat detail = width >= 660 ? MIN(MIN(240, width * 0.26), width - 548) : 0;
    CGFloat pad = width >= 472 ? 16 : 4;
    CGFloat x = NSMaxX(bounds) - pad - detail - 40 - 40; // Queue, then AirPlay
    CGFloat inset = (75 - 40) / 2.0;
    CGFloat y = root.isFlipped ? NSMaxY(bounds) - inset - 40 : NSMinY(bounds) + inset;
    picker.frame = NSMakeRect(x, y, 40, 40);
}

void pocket_airplay_uninstall(void) {
    [titleBar removeFromSuperview];
    titleBar = nil;
    if (resizeObserver) [NSNotificationCenter.defaultCenter removeObserver:resizeObserver];
    resizeObserver = nil;
    [picker removeFromSuperview];
    picker.player = nil;
    picker = nil;
}

void pocket_airplay_update(int32_t visible) {
    if (!titleBar.window) {
        pocket_airplay_uninstall();
        // The first present can precede assignment of the main/key window.
        for (NSWindow *window in NSApp.windows) {
            if (![window.title isEqualToString:@"Pocket"]) continue;
            NSView *root = window.contentView;
            if (!root) continue;
            NSButton *zoom = [window standardWindowButton:NSWindowZoomButton];
            CGFloat x = NSMaxX([root convertRect:zoom.bounds fromView:zoom]);
            // The sidebar ends at 205; Back to Plex starts 36 pt down.
            NSRect frame = NSMakeRect(x, NSMaxY(root.bounds) - 32, MAX(0, 205 - x), 32);
            titleBar = [[PocketTitleBar alloc] initWithFrame:frame];
            titleBar.autoresizingMask = NSViewMinYMargin | NSViewMaxXMargin;
            [root addSubview:titleBar positioned:NSWindowAbove relativeTo:nil];
            break;
        }
    }
    NSView *root = titleBar.superview;
    if (!root) return;
    if (visible && !picker) {
        picker = [[AVRoutePickerView alloc] initWithFrame:NSMakeRect(0, 0, 40, 40)];
        picker.routePickerButtonBordered = NO;
        // AVKit owns the selected routes. The Mac's default Core Audio output
        // can be unrelated to this player, even when it too uses AirPlay.
        picker.toolTip = @"AirPlay: choose speakers and adjust their volume where available";
        picker.accessibilityHelp = @"Choose AirPlay speakers and adjust their volume where available. "
                                    "The Pocket slider adjusts player volume.";
        layoutPicker(root);
        // Blood dispatches native input to siblings above its Metal view.
        [root addSubview:picker positioned:NSWindowAbove relativeTo:nil];
        // AppKit runs a nested event loop during live resize.
        root.postsFrameChangedNotifications = YES;
        resizeObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:NSViewFrameDidChangeNotification object:root queue:nil
            usingBlock:^(NSNotification *note) { layoutPicker(note.object); }];
    }
    if (picker) {
        AVPlayer *current = PocketPlayer();
        if (picker.player != current) picker.player = current;
        if (picker.hidden != !visible) picker.hidden = !visible;
    }
}
