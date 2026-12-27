#import <AppKit/AppKit.h>

void pocket_install_about(void);
@interface PocketAbout : NSObject
+ (NSString *)releaseVersion:(NSDictionary *)info;
@end

// Capture the actual menu action without ever putting a panel onscreen.
@interface AboutTestApp : NSApplication
@property BOOL shown;
@end

@implementation AboutTestApp
- (void)orderFrontStandardAboutPanelWithOptions:(NSDictionary *)options {
    NSAttributedString *credits = options[NSAboutPanelOptionCredits];
    NSCAssert([options[NSAboutPanelOptionVersion] isEqual:@""], @"Internal build must stay hidden");
    NSCAssert(options[NSAboutPanelOptionApplicationVersion] != nil, @"Missing release version");
    NSArray *labels = @[@"Source Code", @"GPL v3.0 only", @"Third-Party Notices", @"What’s New"];
    NSArray *destinations = @[@"https://github.com/cmatta/Pocket", @"Pocket.txt", @"Licenses", @"CHANGELOG.md"];
    for (NSUInteger i = 0; i < labels.count; ++i) {
        NSRange range = [credits.string rangeOfString:labels[i]];
        NSCAssert(range.location != NSNotFound, @"Missing About link");
        NSURL *url = [credits attribute:NSLinkAttributeName atIndex:range.location effectiveRange:NULL];
        NSCAssert(i ? [url.lastPathComponent isEqual:destinations[i]] :
                  [url.absoluteString isEqual:destinations[i]], @"Incorrect About destination");
    }
    self.shown = YES;
}
@end

int main(void) {
    @autoreleasepool {
        NSMutableDictionary *info = [@{@"CFBundleShortVersionString":@"0.4.0", @"CFBundleVersion":@"17"} mutableCopy];
        NSCAssert([[PocketAbout releaseVersion:info] isEqual:@"0.4.0"], @"Unexpected release version");
        info[@"PocketPrerelease"] = @"beta.2";
        NSCAssert([[PocketAbout releaseVersion:info] isEqual:@"0.4.0-beta.2"], @"Missing prerelease suffix");
        AboutTestApp *app = [AboutTestApp sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyProhibited];
        app.mainMenu = [NSMenu new];
        NSMenuItem *root = [NSMenuItem new];
        [app.mainMenu addItem:root];
        NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Pocket"];
        root.submenu = menu;
        [menu addItemWithTitle:@"Quit Pocket" action:@selector(terminate:) keyEquivalent:@"q"];
        pocket_install_about();
        pocket_install_about();
        NSCAssert(menu.numberOfItems == 3 && [[menu itemAtIndex:0].title isEqual:@"About Pocket"] &&
                  [menu itemAtIndex:1].separatorItem && [[menu itemAtIndex:2].keyEquivalent isEqual:@"q"],
                  @"Unexpected Pocket menu");
        [menu performActionForItemAtIndex:0];
        return app.shown ? 0 : 1;
    }
}
