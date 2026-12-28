#import <AVKit/AVKit.h>

AVPlayer *PocketPlayer(void);

// One desktop window, updated on the AppKit main thread.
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
    if (resizeObserver) [NSNotificationCenter.defaultCenter removeObserver:resizeObserver];
    resizeObserver = nil;
    [picker removeFromSuperview];
    picker.player = nil;
    picker = nil;
}

void pocket_airplay_update(int32_t visible) {
    if (picker) {
        AVPlayer *current = PocketPlayer();
        if (picker.player != current) picker.player = current;
    }
    if (!visible) {
        if (!picker.hidden) picker.hidden = YES;
        return;
    }
    if (picker.window) {
        if (picker.hidden) picker.hidden = NO;
        return;
    }
    if (picker) pocket_airplay_uninstall();

    // The first present can precede assignment of the main/key window.
    for (NSWindow *window in NSApp.windows) {
        if (![window.title isEqualToString:@"Pocket"]) continue;
        NSView *root = window.contentView;
        if (!root) continue;
        picker = [[AVRoutePickerView alloc] initWithFrame:NSMakeRect(0, 0, 40, 40)];
        picker.player = PocketPlayer();
        picker.routePickerButtonBordered = NO;
        // AVKit supplies a localized accessibility label and the button action.
        picker.toolTip = @"AirPlay";
        layoutPicker(root);
        // Blood dispatches native input to siblings above its Metal view.
        [root addSubview:picker positioned:NSWindowAbove relativeTo:nil];
        // AppKit runs a nested event loop during live resize.
        root.postsFrameChangedNotifications = YES;
        resizeObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:NSViewFrameDidChangeNotification object:root queue:nil
            usingBlock:^(NSNotification *note) { layoutPicker(note.object); }];
        return;
    }
}
