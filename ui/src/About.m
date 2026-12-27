#import <AppKit/AppKit.h>

@interface PocketAbout : NSObject
@end

@implementation PocketAbout
+ (NSString *)releaseVersion:(NSDictionary *)info {
    NSString *version = info[@"CFBundleShortVersionString"] ?: @"";
    NSString *suffix = info[@"PocketPrerelease"];
    return suffix.length ? [version stringByAppendingFormat:@"-%@", suffix] : version;
}

+ (void)showAbout:(id)sender {
    (void)sender;
    NSURL *licenses = [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"Licenses" isDirectory:YES];
    NSMutableParagraphStyle *center = [NSMutableParagraphStyle new];
    center.alignment = NSTextAlignmentCenter;
    center.lineSpacing = 4;
    NSDictionary *style = @{NSFontAttributeName:[NSFont systemFontOfSize:12],
                            NSParagraphStyleAttributeName:center, NSForegroundColorAttributeName:NSColor.labelColor};
    NSMutableAttributedString *credits = [NSMutableAttributedString new];
    void (^link)(NSString *, NSURL *) = ^(NSString *title, NSURL *url) {
        NSMutableDictionary *attributes = style.mutableCopy;
        attributes[NSLinkAttributeName] = url;
        [credits appendAttributedString:[[NSAttributedString alloc] initWithString:title attributes:attributes]];
    };
    link(@"What’s New", [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"CHANGELOG.md"]);
    [credits appendAttributedString:[[NSAttributedString alloc] initWithString:@"   ·   " attributes:style]];
    link(@"Source Code", [NSURL URLWithString:@"https://github.com/cmatta/Pocket"]);
    [credits appendAttributedString:[[NSAttributedString alloc] initWithString:@"   ·   " attributes:style]];
    link(@"GPL v3.0 only", [licenses URLByAppendingPathComponent:@"Pocket.txt"]);
    [credits appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:style]];
    link(@"Third-Party Notices", licenses);
    [credits appendAttributedString:[[NSAttributedString alloc] initWithString:@"\nProvided without warranty." attributes:style]];
    [NSApp orderFrontStandardAboutPanelWithOptions:@{
        NSAboutPanelOptionCredits:credits,
        NSAboutPanelOptionApplicationVersion:[self releaseVersion:NSBundle.mainBundle.infoDictionary],
        NSAboutPanelOptionVersion:@""
    }];
}
@end

void pocket_install_about(void) {
    NSMenu *menu = NSApp.mainMenu.itemArray.firstObject.submenu;
    if (!menu || [menu itemWithTitle:@"About Pocket"]) return;
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"About Pocket" action:@selector(showAbout:) keyEquivalent:@""];
    item.target = PocketAbout.class;
    [menu insertItem:item atIndex:0];
    [menu insertItem:NSMenuItem.separatorItem atIndex:1];
}
