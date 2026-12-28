// Compiled only for the isolated test app. Interact with AppKit controls via
// their targets and use the same modal/worker run loops as an interactive run.
@interface FlowDefaults : NSObject
@property(copy) NSString *profile;
@property(copy) NSString *library;
@end
@implementation FlowDefaults
- (NSString *)stringForKey:(NSString *)key { return [self valueForKey:key]; }
- (void)setObject:(NSString *)value forKey:(NSString *)key {
    [self setValue:value forKey:key];
    if ([key isEqual:@"library"]) [value writeToFile:local(@"mock-library") atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
- (void)removeObjectForKey:(NSString *)key { [self setValue:nil forKey:key]; }
@end
static FlowDefaults *MockDefaults(void) {
    static FlowDefaults *settings;
    if (!settings) {
        settings = [FlowDefaults new];
        if (getenv("RESTORE_CHECK")) {
            settings.profile = @"Home";
            settings.library = string([NSData dataWithContentsOfFile:local(@"mock-library")]);
        }
    }
    return settings;
}
static NSButton *findButton(NSView *v, NSString *name) {
    if ([v isKindOfClass:NSButton.class]) {
        NSButton *b = (NSButton *)v;
        if ([b.title isEqual:name] || [b.toolTip isEqual:name]) return b;
    }
    for (NSView *child in v.subviews) {
        NSButton *b = findButton(child,name);
        if (b) return b;
    }
    return nil;
}
static NSTextField *findText(NSView *v, NSString *prefix) {
    if ([v isKindOfClass:NSTextField.class] && [[(NSTextField *)v stringValue] hasPrefix:prefix])
        return (NSTextField *)v;
    for (NSView *child in v.subviews) {
        NSTextField *f = findText(child,prefix);
        if (f) return f;
    }
    return nil;
}
static NSScrollView *libraryScroll(NSWindow *window) {
    for (NSView *v in window.contentView.subviews)
        if ([v isKindOfClass:NSScrollView.class]) return (NSScrollView *)v;
    abort();
}
static void BeginFlow(NSWindow *window) {
    NSTimeInterval start = NSProcessInfo.processInfo.systemUptime;
    __block NSInteger step = getenv("MOCK_REQUIRE_APPROVAL") ? 15 : getenv("RESTORE_CHECK") ? 9 : 0;
    __block CGFloat savedY = 0, initialHeight = 0;
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.12 repeats:YES block:^(__unused NSTimer *timer) {
        NSWindow *modal = NSApp.modalWindow;
        NSButton *b = nil;
        switch (step) {
            case 15:
                b = findButton(window.contentView,@"Allow Plex Access");
                if (!b || b.hidden || !findButton(window.contentView,@"Record")) return;
                break;
            case 16:
                if (!findButton(window.contentView,@"Allow Plex Access").hidden) return;
                b = findButton(window.contentView,@"  Artists");
                break;
            case 17:
                if (!findButton(window.contentView,@"Artist 0")) return;
                fprintf(stderr,"Native flow passed: silent Keychain refusal, explicit approval, reused session.\n");
                exit(0);
            case 0: b = findButton(window.contentView,@"Sign in to Plex"); break;
            case 1: b = findButton(modal.contentView,@"Continue"); break;
            case 2: {
                NSSecureTextField *field = (NSSecureTextField *)modal.initialFirstResponder;
                if (![field isKindOfClass:NSSecureTextField.class]) return;
                field.stringValue = @"0000";
                b = findButton(modal.contentView,@"Continue");
                break;
            }
            case 3:
                // performClick: can run a nested timer before the PIN panel
                // closes. Both alerts have Continue; only this one has the
                // expected mock music library selected in a pop-up.
                if (![findButton(modal.contentView,@"Music — NAS") isKindOfClass:NSPopUpButton.class]) return;
                b = findButton(modal.contentView,@"Continue");
                break;
            case 4: b = findButton(window.contentView,@"Record"); break;
            case 5: b = findButton(window.contentView,@"Include Test on iPod"); break;
            case 6:
                if (findText(window.contentView,@"1 selected"))
                    b = findButton(window.contentView,@"Review Sync…");
                break;
            case 7: b = findButton(modal.contentView,@"Sync"); break;
            case 8:
                if (!findText(window.contentView,@"Sync complete")) return;
                fprintf(stderr,"Native flow passed: sign-in, PIN, library, selection, review, sync.\n");
                step = 18;
                b = findButton(window.contentView,@"  Collection");
                break;
            case 19:
                if (!findText(window.contentView,@"Test") || !findButton(window.contentView,@"Back (⌘[)").hidden) return;
                b = findButton(window.contentView,@"  Albums");
                break;
            case 20:
                b = findButton(window.contentView,@" Back to Albums");
                if (!b || b.hidden || !findText(window.contentView,@"Test")) return;
                fprintf(stderr,"Native flow passed: Collection → Albums restores open record.\n");
                exit(0);
            case 9:
                if (!findText(window.contentView,@"1 selected") || !findButton(window.contentView,@"Record")) return;
                if (NSProcessInfo.processInfo.systemUptime-start > 3) abort();
                fprintf(stderr,"Cached metadata displayed before delayed Plex response.\n");
                b = findButton(window.contentView,@"  Collection");
                break;
            case 10:
                if (!findText(window.contentView,@"Test")) return;
                if (NSProcessInfo.processInfo.systemUptime-start > 3) abort();
                if (findButton(window.contentView,@"Include Test on iPod").state != NSControlStateValueOn) abort();
                fprintf(stderr,"Native flow passed: cached collection restored on relaunch.\n");
                b = findButton(window.contentView,@"Review Sync…");
                break;
            case 11:
                if (!findText(window.contentView,@"Your iPod is up to date.")) return;
                fprintf(stderr,"Native flow passed: no repeated transfers on second review.\n");
                b = findButton(window.contentView,@"  Artists");
                break;
            case 12: {
                NSView *doc = libraryScroll(window).documentView;
                if (!findButton(doc,@"Artist 0") && doc.visibleRect.origin.y < 1) return;
                if (!initialHeight) {
                    initialHeight = doc.bounds.size.height;
                    [doc scrollPoint:NSMakePoint(0,initialHeight)];
                    savedY = doc.visibleRect.origin.y;
                }
                if (doc.bounds.size.height != initialHeight || fabs(doc.visibleRect.origin.y-savedY)>1) abort();
                b = findButton(doc,@"Artist 96");
                break;
            }
            case 13:
                if (!findButton(libraryScroll(window).documentView,@"Record")) return;
                b = findButton(window.contentView,@" Back to Artists");
                if (b.hidden || b.superview != window.contentView || savedY < 1000) abort();
                break;
            case 14: {
                NSView *doc = libraryScroll(window).documentView;
                if (!findButton(doc,@"Artist 96")) return;
                if (fabs(doc.visibleRect.origin.y-savedY)>1) abort();
                fprintf(stderr,"Native flow passed: fixed grid height, jump to last artist, drill down, return at same offset.\n");
                exit(0);
            }
        }
        if (b && b.enabled) {
            fprintf(stderr,"Flow %ld: %s\n", (long)step, b.title.UTF8String);
            ++step;
            // A click can start a modal loop. Let the timer return first so
            // the next control remains reachable from that loop.
            [b performSelector:@selector(performClick:) withObject:nil afterDelay:0
                       inModes:@[NSDefaultRunLoopMode,NSModalPanelRunLoopMode]];
        }
    }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSDefaultRunLoopMode];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSModalPanelRunLoopMode];
}
