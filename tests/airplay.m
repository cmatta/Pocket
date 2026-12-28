#import <AVKit/AVKit.h>

void pocket_airplay_update(int32_t visible);
void pocket_airplay_uninstall(void);

static AVPlayer *player;
AVPlayer *PocketPlayer(void) {
    return player;
}

static void checkSlot(AVRoutePickerView *picker, NSView *host, CGFloat x) {
    NSRect frame = picker.frame;
    NSCAssert(fabs(NSMinX(frame) - x) < 0.01 && NSMinY(frame) == 17.5 &&
              NSWidth(frame) == 40 && NSHeight(frame) == 40, @"Wrong slot: %@", NSStringFromRect(frame));
    NSPoint center = NSMakePoint(NSMidX(frame), NSMidY(frame));
    NSView *hit = [host.superview hitTest:center];
    NSCAssert([hit isDescendantOf:picker], @"AirPlay must receive the click");
    center.x += 40;
    NSCAssert([host.superview hitTest:center] == host, @"Queue must remain clickable");
}

int main(void) {
    @autoreleasepool {
        [NSApplication.sharedApplication setActivationPolicy:NSApplicationActivationPolicyProhibited];
        player = [AVPlayer new];
        player.muted = YES;
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1120, 740)
            styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
        window.title = @"Other";
        NSView *root = window.contentView;
        NSView *host = [[NSView alloc] initWithFrame:root.bounds];
        host.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:host];
        pocket_airplay_update(1);
        NSCAssert(root.subviews.count == 1, @"Ignore unrelated windows");
        window.title = @"Pocket";
        pocket_airplay_update(0);
        NSCAssert(root.subviews.count == 1, @"No picker under an initial modal");
        pocket_airplay_update(1);
        pocket_airplay_update(1);
        AVRoutePickerView *picker = (AVRoutePickerView *)root.subviews.lastObject;
        NSCAssert(root.subviews.count == 2 && [picker isKindOfClass:AVRoutePickerView.class] &&
                  picker.player == player, @"Bind one picker above the host to the desktop player");
        NSCAssert([picker.accessibilityRole isEqual:NSAccessibilityButtonRole] &&
                  picker.accessibilityLabel.length, @"Missing native accessible button");
        checkSlot(picker, host, 786.1);
        player = [AVPlayer new];
        player.muted = YES;
        pocket_airplay_update(1);
        NSCAssert(picker.player == player && root.subviews.lastObject == picker &&
                  root.subviews.count == 2, @"Rebind the existing picker after player failure");

        // Resize without another desktop update, as in AppKit's modal drag loop.
        [window setContentSize:NSMakeSize(900, 560)];
        checkSlot(picker, host, 657);
        pocket_airplay_update(0);
        NSCAssert(picker.hidden && [root hitTest:NSMakePoint(677, 38)] == host, @"Overlay must receive input");
        player = [AVPlayer new];
        player.muted = YES;
        pocket_airplay_update(0);
        NSCAssert(picker.hidden && picker.player == player, @"Rebinding must preserve the overlay");
        [window setContentSize:NSMakeSize(1380, 800)];
        pocket_airplay_update(1);
        checkSlot(picker, host, 1044);
        pocket_airplay_uninstall();
        pocket_airplay_uninstall();
        NSCAssert(!picker.superview && !picker.player && root.subviews.count == 1, @"Picker still attached");
        NSCAssert(!window.visible && !player.currentItem, @"Tests must stay offscreen and silent");
    }
}
