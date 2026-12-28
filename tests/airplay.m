#import <AVKit/AVKit.h>

void pocket_airplay_update(int32_t visible);
void pocket_airplay_uninstall(void);

@interface TestWindow : NSWindow
@property NSEvent *drag;
@property NSInteger zooms, minimizes;
@end

@implementation TestWindow
- (void)performWindowDragWithEvent:(NSEvent *)event { self.drag = event; }
- (void)performZoom:(id)sender { self.zooms++; }
- (void)performMiniaturize:(id)sender { self.minimizes++; }
@end

static void checkTitleBar(TestWindow *window, NSView *host, NSView *bar) {
    NSView *root = host.superview;
    NSButton *zoom = [window standardWindowButton:NSWindowZoomButton];
    NSRect button = [root convertRect:zoom.bounds fromView:zoom];
    CGFloat y = NSMaxY(root.bounds) - 16;
    NSCAssert([root hitTest:NSMakePoint(NSMidX(button), NSMidY(button))] == host,
              @"Leave traffic lights alone");
    NSCAssert([root hitTest:NSMakePoint(NSMaxX(button) + 4, y)] == bar &&
              [root hitTest:NSMakePoint(200, y)] == bar, @"Missing title bar beside traffic lights");
    NSCAssert([root hitTest:NSMakePoint(206, y)] == host &&
              [root hitTest:NSMakePoint(120, y - 22)] == host, @"Keep toolbar and sidebar interactive");
    NSPoint point = [root convertPoint:NSMakePoint(120, y) toView:nil];
    NSCAssert([root.superview hitTest:point] == bar, @"AppKit must route clicks to the title bar");
    NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:point
        modifierFlags:0 timestamp:0 windowNumber:window.windowNumber context:nil eventNumber:1 clickCount:1 pressure:1];
    [bar mouseDown:down];
    NSCAssert(window.drag == down, @"Hand the original event to the window server");
}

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
        TestWindow *window = [[TestWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1120, 740)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                      NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView
            backing:NSBackingStoreBuffered defer:NO];
        window.titlebarAppearsTransparent = YES;
        window.titleVisibility = NSWindowTitleHidden;
        window.title = @"Other";
        NSView *root = window.contentView;
        NSView *host = [[NSView alloc] initWithFrame:root.bounds];
        host.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:host];
        pocket_airplay_update(1);
        NSCAssert(root.subviews.count == 1, @"Ignore unrelated windows");
        window.title = @"Pocket";
        pocket_airplay_update(0);
        NSView *bar = root.subviews.lastObject;
        NSCAssert(root.subviews.count == 2 && ![bar isKindOfClass:AVRoutePickerView.class],
                  @"Install only the title bar under an initial modal");
        checkTitleBar(window, host, bar);
        NSEvent *twice = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:window.drag.locationInWindow
            modifierFlags:0 timestamp:0 windowNumber:window.windowNumber context:nil eventNumber:2 clickCount:2 pressure:1];
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSDictionary *arguments = [defaults volatileDomainForName:NSArgumentDomain];
        [defaults setVolatileDomain:@{@"AppleActionOnDoubleClick":@"Fill"} forName:NSArgumentDomain];
        NSRect original = window.frame;
        NSScreen *screen = NSScreen.mainScreen;
        NSRect usable = screen.visibleFrame;
        NSCAssert(!NSIsEmptyRect(usable), @"Expected an available desktop");
        for (CGFloat inset = 40; inset <= 80; inset += 40) {
            [window setFrame:NSInsetRect(usable, inset, inset) display:NO];
            NSRect previous = window.frame;
            [bar mouseDown:twice];
            NSCAssert(NSEqualRects(window.frame, usable) && !window.zooms, @"Fill should use the visible desktop");
            [bar mouseDown:twice];
            NSCAssert(NSEqualRects(window.frame, previous), @"Restore the latest frame after Fill");
        }
        [window setFrame:original display:NO];
        for (NSString *action in @[@"Maximize", @"Minimize", @"None"]) {
            [defaults setVolatileDomain:@{@"AppleActionOnDoubleClick":action} forName:NSArgumentDomain];
            [bar mouseDown:twice];
            NSCAssert(window.zooms == 1 && window.minimizes == ![action isEqual:@"Maximize"] &&
                      window.drag != twice, @"Incorrect double-click action: %@", action);
        }
        [defaults setVolatileDomain:arguments forName:NSArgumentDomain];
        pocket_airplay_update(1);
        pocket_airplay_update(1);
        AVRoutePickerView *picker = (AVRoutePickerView *)root.subviews.lastObject;
        NSCAssert(root.subviews.count == 3 && [picker isKindOfClass:AVRoutePickerView.class] &&
                  picker.player == player, @"Bind one picker above the host to the desktop player");
        NSCAssert([picker.accessibilityRole isEqual:NSAccessibilityButtonRole] &&
                  picker.accessibilityLabel.length, @"Missing native accessible button");
        NSCAssert([picker.toolTip containsString:@"volume"] &&
                  [picker.accessibilityHelp containsString:@"player volume"] &&
                  [picker.accessibilityHelp containsString:@"AirPlay speakers"],
                  @"Explain speaker and player volume without replacing the native button");
        checkSlot(picker, host, 786.1);
        player = [AVPlayer new];
        player.muted = YES;
        pocket_airplay_update(1);
        NSCAssert(picker.player == player && root.subviews.lastObject == picker &&
                  root.subviews.count == 3, @"Rebind the existing picker after player failure");

        // Resize without another desktop update, as in AppKit's modal drag loop.
        [window setContentSize:NSMakeSize(900, 560)];
        checkSlot(picker, host, 657);
        pocket_airplay_update(0);
        checkTitleBar(window, host, bar);
        NSCAssert(picker.hidden && [root hitTest:NSMakePoint(677, 38)] == host, @"Overlay must receive input");
        player = [AVPlayer new];
        player.muted = YES;
        pocket_airplay_update(0);
        NSCAssert(picker.hidden && picker.player == player, @"Rebinding must preserve the overlay");
        [window setContentSize:NSMakeSize(1380, 800)];
        pocket_airplay_update(1);
        checkSlot(picker, host, 1044);
        checkTitleBar(window, host, bar);
        pocket_airplay_uninstall();
        pocket_airplay_uninstall();
        NSCAssert(!picker.superview && !picker.player && root.subviews.count == 1, @"Picker still attached");
        NSCAssert(!window.visible && !player.currentItem, @"Tests must stay offscreen and silent");
    }
}
