#import <AppKit/AppKit.h>

typedef struct { float x, y; } PocketContextClick;

void pocket_install_playlist_input(void);
void pocket_uninstall_playlist_input(void);
uint8_t pocket_next_context_click(PocketContextClick *point);

@interface PlaylistInputTestWindow : NSWindow
@property NSUInteger rightClicks;
@end

@implementation PlaylistInputTestWindow
- (void)sendEvent:(NSEvent *)event {
    if (event.type == NSEventTypeRightMouseDown) self.rightClicks++;
}
@end

static PlaylistInputTestWindow *testWindow(NSString *title) {
    PlaylistInputTestWindow *window = [[PlaylistInputTestWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 320, 200) styleMask:NSWindowStyleMaskTitled
        backing:NSBackingStoreBuffered defer:NO];
    window.title = title;
    return window;
}

static void click(NSWindow *window, NSEventType type, NSPoint point, NSEventModifierFlags modifiers) {
    NSEvent *event = [NSEvent mouseEventWithType:type location:point modifierFlags:modifiers timestamp:0
        windowNumber:window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
    NSCAssert(event.window == window, @"Synthetic click must target the test window");
    [NSApp sendEvent:event];
}

int main(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyProhibited];
        // The monitor must work even before AppKit has a Pocket main/key window.
        pocket_install_playlist_input();
        PlaylistInputTestWindow *pocket = testWindow(@"Pocket");
        PlaylistInputTestWindow *other = testWindow(@"Other");
        NSCAssert(!app.mainWindow && !app.keyWindow, @"Test windows must remain offscreen");
        pocket_install_playlist_input();

        PocketContextClick point;
        click(other, NSEventTypeRightMouseDown, NSMakePoint(10, 20), 0);
        click(pocket, NSEventTypeLeftMouseDown, NSMakePoint(10, 20), NSEventModifierFlagControl);
        NSCAssert(!pocket_next_context_click(&point), @"Only secondary clicks in Pocket should be observed");
        NSCAssert(other.rightClicks == 1, @"Another window's right-click must reach AppKit");

        click(pocket, NSEventTypeRightMouseDown, NSMakePoint(10, 20), 0);
        click(pocket, NSEventTypeRightMouseDown, NSMakePoint(30, 40), 0);
        NSCAssert(pocket_next_context_click(&point) && point.x == 10 && point.y == 180, @"Incorrect first click");
        NSCAssert(pocket_next_context_click(&point) && point.x == 30 && point.y == 160, @"Incorrect second click");
        NSCAssert(!pocket_next_context_click(&point), @"Each click should be observed once");
        NSCAssert(pocket.rightClicks == 2, @"Pocket right-clicks must still reach AppKit");

        click(pocket, NSEventTypeRightMouseDown, NSMakePoint(10, 20), 0);
        pocket_uninstall_playlist_input();
        click(pocket, NSEventTypeRightMouseDown, NSMakePoint(10, 20), 0);
        NSCAssert(!pocket_next_context_click(&point), @"Uninstall must discard pending clicks and stop observation");
    }
}
