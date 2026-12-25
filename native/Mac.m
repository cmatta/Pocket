#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import "Media.h"
#import "Jobs.h"

static NSString *text(const unsigned char *p, size_t n) {
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding];
}
int pocket_matches(const unsigned char *p,size_t n,const unsigned char *q,size_t m) {
    @autoreleasepool { return [text(p,n) localizedStandardContainsString:text(q,m)]; }
}
uint64_t pocket_random(uint64_t bound) { return arc4random_uniform((uint32_t)bound); }

@interface Pane : NSView
@property(copy) void (^resize)(void);
@end
@implementation Pane
- (BOOL)isFlipped { return YES; }
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    if (_resize) _resize();
}
@end

@interface Action : NSButton
@property(copy) void (^fire)(void);
@property(copy) void (^rowClick)(NSInteger clicks);
@property(copy) void (^contextClick)(void);
@end
@implementation Action
- (void)rightMouseDown:(NSEvent *)event {
    if (_contextClick) _contextClick(); else [super rightMouseDown:event];
}
- (void)mouseDown:(NSEvent *)event {
    if (_rowClick && self.enabled) _rowClick(event.clickCount);
    else [super mouseDown:event];
}
- (void)invoke:(id)sender { if (_fire) _fire(); }
@end
static Action *button(NSView *parent, NSRect r, NSString *title, NSString *symbol, void (^block)(void)) {
    Action *b = [[Action alloc] initWithFrame:r];
    b.title = title;
    b.bezelStyle = NSBezelStyleRounded;
    b.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    b.target = b;
    b.action = @selector(invoke:);
    b.fire = block;
    if (symbol) {
        b.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:title];
        b.imagePosition = title.length ? NSImageLeading : NSImageOnly;
        b.imageScaling = NSImageScaleProportionallyDown;
    }
    [parent addSubview:b];
    return b;
}
static NSTextField *label(NSView *parent, NSRect r, NSString *value, CGFloat size, CGFloat weight, NSColor *color) {
    NSTextField *f = [NSTextField labelWithString:value ?: @""];
    f.font = [NSFont systemFontOfSize:size weight:weight];
    f.textColor = color;
    f.frame = r;
    f.lineBreakMode = NSLineBreakByTruncatingTail;
    f.maximumNumberOfLines = 1;
    f.toolTip = value;
    [parent addSubview:f];
    return f;
}
static void fill(NSView *v, NSColor *color, CGFloat radius) {
    v.wantsLayer = YES;
    v.layer.backgroundColor = color.CGColor;
    v.layer.cornerRadius = radius;
    v.layer.masksToBounds = YES;
}
// Offline fixture artwork uses only system symbols and colors.
static void sampleCover(NSImageView *image, NSString *key) {
    NSArray *symbols = @[@"moon.stars.fill",@"bird.fill",@"water.waves",@"sun.max.fill",@"tree.fill",
        @"snowflake",@"leaf.fill",@"sailboat.fill",@"camera.macro",@"sun.horizon.fill",@"wind",
        @"flame.fill",@"moon.fill",@"sparkles",@"cloud.sun.fill"];
    NSInteger i = [key componentsSeparatedByString:@":"].lastObject.integerValue % symbols.count;
    CGFloat hue = fmod(0.70 + i * 0.347,1.0);
    NSColor *start = [NSColor colorWithHue:hue saturation:0.62 brightness:0.88 alpha:1];
    NSColor *end = [NSColor colorWithHue:fmod(hue+0.12,1.0) saturation:0.8 brightness:0.48 alpha:1];
    NSString *symbol = symbols[i];
    image.image = [NSImage imageWithSize:NSMakeSize(256,256) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        [[[NSGradient alloc] initWithStartingColor:start endingColor:end] drawInRect:rect angle:314];
        NSImage *glyph = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
        NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration configurationWithPaletteColors:@[NSColor.whiteColor]];
        glyph = [glyph imageWithSymbolConfiguration:config];
        CGFloat scale = 116/MAX(glyph.size.width,glyph.size.height);
        NSSize size = NSMakeSize(glyph.size.width*scale,glyph.size.height*scale);
        [glyph drawInRect:NSMakeRect(128-size.width/2,128-size.height/2,size.width,size.height)
                 fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:0.90];
        return YES;
    }];
}
static NSString *local(NSString *name) { return [PocketSupport() stringByAppendingPathComponent:name]; }
static NSString *string(NSData *data) { return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil; }
static NSMutableArray<NSData *> *events;
static void emit(NSString *name, NSString *value) {
    [events addObject:[[NSString stringWithFormat:@"%@\n%@",name,value ?: @""] dataUsingEncoding:NSUTF8StringEncoding]];
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint
        modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
}
static NSString *fmt(NSString *format, ...) NS_FORMAT_FUNCTION(1,2);
static NSString *fmt(NSString *format, ...) {
    va_list args; va_start(args,format);
    NSString *result = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args); return result;
}
static BOOL demo, testing;
#ifdef POCKET_TEST
#import "Flow.h"
#endif
@interface Pocket : NSObject <NSWindowDelegate,NSSearchFieldDelegate,NSApplicationDelegate> {
    NSWindow *window;
    Pane *root, *document;
    NSVisualEffectView *sidebar;
    NSScrollView *scroll;
    NSSearchField *search;
    Action *account, *sync, *eject, *refresh, *backButton, *authorize;
    NSMutableDictionary<NSString *,Action *> *nav;
    NSArray *navigation, *sidebarStates, *transferStates, *songCommands;
    NSDictionary *reviewSpec;
    NSTextField *summary, *deviceLabel, *deviceHeading, *status, *loadingText;
    Media *media;
    NSProgress *transfer;
    NSProgressIndicator *bar;
    NSDictionary *model, *layoutSpec;
    NSString *mount;
    NSString *selectedSong;
    BOOL busy, syncing, loaded, signingIn, reconnecting;
    NSDictionary *currentPage;
    NSMutableDictionary<NSString *,NSDictionary *> *sectionViews;
    NSArray *history;
    NSTimer *searchTimer;
    NSMapTable<NSImageView *,NSString *> *pendingCovers;
    NSProgress *pageRequest;
    NSCache<NSArray *,NSDictionary *> *pages;
    NSString *loadingSection;
    dispatch_queue_t pageDisk;
    CGFloat gridCenter;
    NSMutableDictionary<NSString *,NSArray *> *gridViews;
    NSNumber *restoreY;
    BOOL scrollQueued;
    NSMutableIndexSet *gridPages, *failedPages;
    NSNumber *fetchOffset;
}
- (void)start;
- (CGFloat)width;
- (void)receive:(NSString *)action data:(NSData *)data;
@end
static Pocket *app;

@implementation Pocket
- (void)menu {
    NSMenu *mainMenu = [NSMenu new];
    for (NSString *name in @[@"Pocket",@"Edit",@"Playback",@"Window"]) {
        NSMenuItem *item = [mainMenu addItemWithTitle:name action:nil keyEquivalent:@""];
        NSMenu *m = item.submenu = [[NSMenu alloc] initWithTitle:name];
        if ([name isEqual:@"Pocket"]) {
            [m addItemWithTitle:@"About Pocket" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
            [m addItemWithTitle:@"Hide Pocket" action:@selector(hide:) keyEquivalent:@"h"];
            [m addItemWithTitle:@"Quit Pocket" action:@selector(terminate:) keyEquivalent:@"q"];
        } else if ([name isEqual:@"Edit"]) {
            [m addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
            [m addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
            [m addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
            [m addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
            [m addItemWithTitle:@"Search Library" action:@selector(find:) keyEquivalent:@"f"].target = self;
        } else if ([name isEqual:@"Playback"]) {
            [m addItemWithTitle:@"Up Next…" action:@selector(upNext:) keyEquivalent:@"u"].target = self;
            for (NSString *mode in @[@"Off",@"All",@"Song"]) {
                NSMenuItem *item = [m addItemWithTitle:fmt(@"Repeat: %@",mode) action:@selector(repeatMode:) keyEquivalent:@""];
                item.representedObject = mode.lowercaseString;
                item.target = self;
                if ([mode isEqual:@"Off"]) item.state = NSControlStateValueOn;
            }
            [m addItem:NSMenuItem.separatorItem];
            [m addItemWithTitle:@"Previous" action:@selector(prev:) keyEquivalent:@"\uF702"].target = self;
            [m addItemWithTitle:@"Next" action:@selector(next:) keyEquivalent:@"\uF703"].target = self;
        } else {
            [m addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
            [m addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
        }
    }
    NSApp.mainMenu = mainMenu;
}
- (void)find:(id)sender { [window makeFirstResponder:search]; [search selectText:nil]; }
- (void)prev:(id)sender { emit(@"previous",@""); }
- (void)next:(id)sender { emit(@"next",@""); }
- (void)upNext:(id)sender { emit(@"queue",@""); }
- (void)repeatMode:(NSMenuItem *)sender {
    for (NSMenuItem *item in sender.menu.itemArray)
        if (item.representedObject) item.state = item == sender ? NSControlStateValueOn : NSControlStateValueOff;
    emit(@"repeat",sender.representedObject);
}
- (void)jump:(NSMenuItem *)sender { emit(@"jump",sender.representedObject); }
- (void)displayQueue:(NSArray *)songs {
    NSMenu *menu = [NSMenu new];
    for (NSDictionary *song in songs) {
        NSString *title = fmt(@"%@ — %@",song[@"title"],song[@"artist"]);
        NSMenuItem *item = [menu addItemWithTitle:title action:@selector(jump:) keyEquivalent:@""];
        item.target = self;
        item.representedObject = [song[@"index"] stringValue];
        if (menu.numberOfItems==1) item.state = NSControlStateValueOn;
    }
    if (!songs.count) [menu addItemWithTitle:@"No songs queued" action:nil keyEquivalent:@""];
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(24,media.bounds.size.height) inView:media];
}
- (void)start {
    sectionViews = [NSMutableDictionary dictionary];
    pages = [NSCache new];
    pages.countLimit = 40;
    pageDisk = dispatch_queue_create("pocket.pages", DISPATCH_QUEUE_SERIAL);
    demo = [NSProcessInfo.processInfo.arguments containsObject:@"--demo"];
    testing = [NSProcessInfo.processInfo.arguments containsObject:@"--smoke"];
    if (testing) demo = YES;
    [self menu];
    window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,1120,740)
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    window.title = demo ? @"Pocket — Sample Library" : @"Pocket";
    window.titlebarAppearsTransparent = YES;
    window.contentMinSize = NSMakeSize(900,560);
    window.delegate = self;
    window.releasedWhenClosed = NO;
    root = [[Pane alloc] initWithFrame:window.contentView.bounds];
    window.contentView = root;
    sidebar = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0,0,205,740)];
    sidebar.material = NSVisualEffectMaterialSidebar;
    sidebar.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    [root addSubview:sidebar];
    nav = [NSMutableDictionary dictionary];
    for (NSDictionary *link in navigation) {
        NSString *name = link[@"name"];
        NSView *highlight = [[NSView alloc] initWithFrame:NSMakeRect(12,0,181,32)];
        [sidebar addSubview:highlight];
        Action *b = button(highlight,NSMakeRect(10,0,165,32),fmt(@"  %@",name),link[@"icon"],^{ [app navigate:@"section" arg:name]; });
        b.bordered = NO;
        b.alignment = NSTextAlignmentLeft;
        b.font = [NSFont systemFontOfSize:14];
        nav[name] = b;
    }
    label(sidebar,NSMakeRect(18,700,170,20),@"Library",12,NSFontWeightSemibold,NSColor.secondaryLabelColor).autoresizingMask = NSViewMinYMargin;
    deviceHeading = label(sidebar,NSMakeRect(18,429,170,20),@"iPod",12,NSFontWeightSemibold,NSColor.secondaryLabelColor);
    deviceHeading.autoresizingMask = NSViewMinYMargin;
    summary = label(sidebar,NSMakeRect(18,408,182,20),@"",12,0,NSColor.secondaryLabelColor);
    summary.autoresizingMask = NSViewMinYMargin;
    deviceLabel = label(sidebar,NSMakeRect(18,384,153,20),@"",12,0,NSColor.secondaryLabelColor);
    deviceLabel.autoresizingMask = NSViewMinYMargin;
    sync = button(sidebar,NSMakeRect(12,340,179,32),sidebarStates[0][@"title"],@"arrow.triangle.2.circlepath",^{ [app inspect]; });
    sync.autoresizingMask = NSViewMinYMargin;
    bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(18,320,166,10)];
    bar.autoresizingMask = NSViewMinYMargin;
    bar.controlSize = NSControlSizeSmall;
    bar.indeterminate = NO;
    bar.maxValue = 1;
    bar.hidden = YES;
    [sidebar addSubview:bar];
    eject = button(sidebar,NSMakeRect(166,384,24,24),@"",@"eject.fill",^{ [app eject]; });
    eject.bordered = NO;
    eject.toolTip = @"Eject iPod";
    eject.autoresizingMask = NSViewMinYMargin;
    account = button(sidebar,NSMakeRect(12,16,180,36),@"Sign in to Plex",@"person.crop.circle",^{ [app account]; });
    account.bordered = NO;
    account.alignment = NSTextAlignmentLeft;
    authorize = button(sidebar,NSMakeRect(12,56,181,32),@"Allow Plex Access",@"key",^{
        [app authorizePlex];
    });
    authorize.hidden = YES;
    authorize.toolTip = @"Ask macOS to let Pocket’s plex helper read your saved session. Always Allow remembers this build.";
    [NSNotificationCenter.defaultCenter addObserverForName:@"PocketNeedsApproval" object:nil queue:nil
        usingBlock:^(__unused NSNotification *note) {
            if (!demo && !app->signingIn && [app libraryScope].length) app->authorize.hidden = NO;
        }];
    search = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    search.delegate = self;
    search.placeholderString = @"Search";
    [root addSubview:search];
    backButton = button(root,NSMakeRect(222,12,130,32),@"Back",@"chevron.left",^{
        [app navigate:@"back" arg:@""];
    });
    backButton.hidden = YES;
    backButton.toolTip = @"Back (⌘[)";
    backButton.keyEquivalent = @"[";
    backButton.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    refresh = button(root,NSZeroRect,@"",@"arrow.clockwise",^{ [app refresh]; });
    refresh.bordered = NO;
    refresh.toolTip = @"Refresh from Plex";
    status = label(root,NSZeroRect,@"",12,0,NSColor.secondaryLabelColor);
    status.alignment = NSTextAlignmentRight;
    scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.hasVerticalScroller = YES;
    scroll.drawsBackground = NO;
    document = [[Pane alloc] initWithFrame:NSZeroRect];
    scroll.documentView = document;
    scroll.contentView.postsBoundsChangedNotifications = YES;
    [NSNotificationCenter.defaultCenter addObserverForName:NSViewBoundsDidChangeNotification
        object:scroll.contentView queue:nil usingBlock:^(__unused NSNotification *note) { [app queueScroll]; }];
    [root addSubview:scroll];
    media = [[Media alloc] initWithFrame:NSMakeRect(205,664,915,76)];
    media.action = ^(NSString *name, NSString *arg) {
        if ([name isEqual:@"error"]) [app message:arg];
        else emit(name,arg);
    };
    [root addSubview:media];
    root.resize = ^{ [app layout]; };
    [self layout];
    [window center];
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        if (e.window == app->window && e.keyCode == 49 && ![app->window.firstResponder isKindOfClass:NSTextView.class]) {
            [app->media toggle]; return nil;
        }
        return e;
    }];
    for (NSString *notification in @[NSWorkspaceDidMountNotification,NSWorkspaceDidUnmountNotification]) {
        [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:notification object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(__unused NSNotification *note) { [app devices]; }];
    }
    [self devices];
#ifdef POCKET_TEST
    BeginFlow(window);
#endif
    emit(@"init",@"");
    if (demo) {
        emit(@"demo",@"");
    } else [self restore];
}
- (void)restore {
    if (![NSUserDefaults.standardUserDefaults stringForKey:@"profile"]) return;
    NSData *raw = [NSData dataWithContentsOfFile:local(@"selection.json")];
    id stored = raw ? PocketJSON(raw) : nil;
    BOOL legacy = [stored isKindOfClass:NSArray.class];
    NSString *selection = legacy ? string(raw) : [stored isKindOfClass:NSDictionary.class] && [stored[@"ids"] isKindOfClass:NSArray.class] ? string(PocketData(stored[@"ids"])) : nil;
    if (selection) emit(@"restore",selection);
    if (legacy && [stored count]) {
        NSSet *ids = [NSSet setWithArray:stored];
        NSMutableArray *tracks = [NSMutableArray array];
        NSData *old = [NSData dataWithContentsOfFile:local(@"catalog.json")];
        if (old) for (NSDictionary *t in PocketJSON(old)[@"tracks"])
            if ([ids containsObject:t[@"id"]]) [tracks addObject:t];
        emit(@"cached",string(PocketData(tracks)));
    } else if (selection && !legacy) emit(@"cached",string(PocketData(stored[@"tracks"] ?: @[])));
    [self refresh];
}
- (void)sample:(BOOL)enabled {
    if (busy) return;
    [self cancelPage];
    [sectionViews removeAllObjects];
    [pages removeAllObjects];
    [media reset];
    demo = enabled;
    currentPage = nil;
    history = nil;
    loaded = NO;
    window.title = demo ? @"Pocket — Sample Library" : @"Pocket";
    [self devices];
    emit(@"reset",@"");
    if (demo) {
        emit(@"demo",@"");
        [self message:@"Preview only · Playback and sync are off"];
    } else {
        [self message:@""];
        [self restore];
    }
}
- (void)layout {
    CGFloat w = root.bounds.size.width, h = root.bounds.size.height;
    sidebar.frame = NSMakeRect(0,0,205,h);
    NSUInteger i=0;
    for (NSDictionary *link in navigation) {
        nav[link[@"name"]].superview.frame = NSMakeRect(12,h-78-i*35,181,32);
        ++i;
    }
    [self layoutSearch];
    refresh.frame = NSMakeRect(w-56,13,32,30);
    scroll.frame = NSMakeRect(205,54,w-205,h-130);
    media.frame = NSMakeRect(205,h-76,w-205,76);
    if (model) {
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reflow) object:nil];
        [self performSelector:@selector(reflow) withObject:nil afterDelay:0.03];
    }
}
- (void)layoutSearch {
    CGFloat w = root.bounds.size.width;
    CGFloat start = backButton.hidden ? 233 : 364;
    search.frame = NSMakeRect(start,14,MIN(340,w*0.34),28);
    status.frame = NSMakeRect(NSMaxX(search.frame)+12,19,w-72-NSMaxX(search.frame),22);
}
- (CGFloat)width { return scroll.contentSize.width; }
- (void)reflow { emit(@"resize",@""); }
- (void)controlTextDidChange:(NSNotification *)n {
    [searchTimer invalidate];
    if (!currentPage && !pageRequest) { emit(@"search",search.stringValue); return; }
    searchTimer = [NSTimer scheduledTimerWithTimeInterval:0.28 repeats:YES block:^(NSTimer *timer){
        if (app->busy) return;
        [timer invalidate];
        [app navigate:@"search" arg:app->search.stringValue];
    }];
}
- (void)message:(NSString *)message {
    status.stringValue = message ?: @"";
    status.toolTip = message;
    loadingText.stringValue = message ?: @"";
}
- (void)error:(NSString *)message {
#ifdef POCKET_TEST
    NSLog(@"Unexpected error: %@",message);
    exit(1);
#endif
    [self message:@"Please try again."];
    NSAlert *a = [NSAlert new];
    a.messageText = @"Pocket couldn’t complete this step";
    a.informativeText = message ?: @"Unexpected helper response.";
    [a runModal];
}
- (void)highlightSong {
    BOOL selected = NO;
    for (NSView *view in document.subviews) {
        if ([view.identifier hasPrefix:@"stripe:"]) {
            selected = [[view.identifier lastPathComponent] isEqual:selectedSong];
            NSColor *stripe = [view.identifier hasPrefix:@"stripe:1/"] ? NSColor.clearColor : [NSColor.labelColor colorWithAlphaComponent:0.045];
            fill(view,selected ? NSColor.selectedContentBackgroundColor : stripe,6);
        } else if ([view isKindOfClass:NSTextField.class] && view.identifier) {
            ((NSTextField *)view).textColor = selected ? NSColor.alternateSelectedControlTextColor :
                ([view.identifier isEqual:@"small"] ? NSColor.secondaryLabelColor : NSColor.labelColor);
        } else if ([view isKindOfClass:Action.class] && ((Action *)view).rowClick) {
            [view setAccessibilitySelected:selected];
        } else if ([view.identifier isEqual:@"songAction"]) {
            ((NSButton *)view).contentTintColor = selected ? NSColor.alternateSelectedControlTextColor : NSColor.labelColor;
        }
    }
}
- (void)selectSong:(NSString *)index clicks:(NSInteger)clicks {
    selectedSong = index;
    [window makeFirstResponder:nil];
    [self highlightSong];
    if (clicks == 2) emit(@"play",index);
}
- (void)queueScroll {
    if (scrollQueued) return;
    scrollQueued = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->scrollQueued = NO;
        NSRect visible = self->document.visibleRect;
        if ([self->model[@"continuous"] boolValue] && fabs(NSMidY(visible)-self->gridCenter) > 180) {
            [self drawLibrary];
            return;
        }
        [self visibleCovers];
        [self loadVisiblePages];
    });
}
- (void)visibleCovers {
    if (!pendingCovers.count) return;
    NSRect visible = document.visibleRect;
    for (NSImageView *image in pendingCovers.keyEnumerator.allObjects) {
        if (!NSIntersectsRect(visible,image.frame)) continue;
        [media cover:[pendingCovers objectForKey:image] into:image];
        [pendingCovers removeObjectForKey:image];
    }
}
- (void)drawLibrary {
    BOOL virtualGrid = loaded && [model[@"continuous"] boolValue];
    NSMutableDictionary *previous = gridViews;
    gridViews = virtualGrid ? [NSMutableDictionary dictionary] : nil;
    if (!virtualGrid || !previous) {
        pendingCovers = [NSMapTable weakToStrongObjectsMapTable];
        document.subviews = @[];
    }
    loadingText = nil;
    if (!loaded && (busy || pageRequest) && !syncing) {
        CGFloat w = scroll.contentSize.width, h = scroll.contentSize.height;
        document.frame = NSMakeRect(0,0,w,h);
        NSProgressIndicator *spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(w/2-18,h*0.32,36,36)];
        spinner.style = NSProgressIndicatorStyleSpinning;
        [document addSubview:spinner];
        [spinner startAnimation:nil];
        NSString *heading = signingIn ? @"Connecting to Plex" : @"Loading your music";
        label(document,NSMakeRect(0,h*0.32+54,w,38),heading,25,NSFontWeightBold,NSColor.labelColor).alignment = NSTextAlignmentCenter;
        loadingText = label(document,NSMakeRect(18,h*0.32+98,w-36,26),status.stringValue,15,0,NSColor.secondaryLabelColor);
        loadingText.alignment = NSTextAlignmentCenter;
        return;
    }
    BOOL songList = NO;
    NSRect region = document.visibleRect;
    gridCenter = NSMidY(region);
    region = NSInsetRect(region,0,-MAX(360,region.size.height*0.55));
    if (virtualGrid) [self drawMissingTiles:region previous:previous];
    for (NSDictionary *item in layoutSpec[@"controls"]) {
        NSDictionary *box = item[@"rect"];
        NSRect r = NSMakeRect([box[@"x"] doubleValue],[box[@"y"] doubleValue],
                              [box[@"w"] doubleValue],[box[@"h"] doubleValue]);
        if (virtualGrid && !NSIntersectsRect(r,region)) continue;
        NSString *kind = item[@"kind"], *title = item[@"title"], *symbol = item[@"symbol"];
        NSString *action = item[@"action"], *arg = item[@"argument"];
        // Equal Blood controls have identical frames, content and actions.
        // Retain overlapping views (especially decoded covers) across scrolls.
        NSString *key = virtualGrid ? fmt(@"%@:%@:%@",kind,box[@"x"],box[@"y"]) : nil;
        NSArray *cached = virtualGrid ? previous[key] : nil;
        if (cached && [cached.firstObject isEqual:item]) {
            NSView *existing = cached.lastObject;
            if ([kind isEqual:@"check"]) ((Action *)existing).enabled = !syncing && [item[@"enabled"] boolValue];
            gridViews[key] = cached;
            [previous removeObjectForKey:key];
            continue;
        }
        if ([kind isEqual:@"art"] || [kind isEqual:@"symbol"]) {
            NSImageView *image = [[NSImageView alloc] initWithFrame:r];
            image.imageScaling = NSImageScaleProportionallyUpOrDown;
            [document addSubview:image];
            if (symbol.length) {
                image.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:title];
                image.contentTintColor = NSColor.systemPinkColor;
            } else {
                fill(image,NSColor.quaternaryLabelColor,r.size.width>50?9:4);
                if (demo && [title hasPrefix:@"demo:"]) sampleCover(image,title);
                else {
                    image.image = [NSImage imageWithSystemSymbolName:@"music.note" accessibilityDescription:nil];
                    image.contentTintColor = NSColor.tertiaryLabelColor;
                    if (title.length) [pendingCovers setObject:title forKey:image];
                }
            }
        } else if ([kind isEqual:@"stripe"]) {
            songList = YES;
            NSView *bg = [[NSView alloc] initWithFrame:r];
            bg.identifier = fmt(@"stripe:%@/%@",item[@"mark"],arg);
            [document addSubview:bg];
        } else if ([kind isEqual:@"song"]) {
            Action *b = button(document,r,@"",nil,^{ [app selectSong:arg clicks:1]; });
            b.bordered = NO;
            b.identifier = arg;
            b.accessibilityLabel = title;
            b.rowClick = ^(NSInteger clicks){ [app selectSong:arg clicks:clicks]; };
            b.contextClick = ^{ [app songMenu:arg]; };
        } else if (action.length) {
            BOOL check = [kind isEqual:@"check"], open = [kind isEqual:@"open"];
            Action *b = button(document,r,check||open?@"":title,symbol.length?symbol:nil,^{
                if ([action isEqual:@"login"]) [app account];
                else if ([action isEqual:@"sample"]) [app sample:YES];
                else if ([action isEqual:@"more"]) [app songMenu:arg];
                else if ([action isEqual:@"play"] && [kind isEqual:@"flat"]) emit(action,arg);
                else [app navigate:action arg:arg];
            });
            b.enabled = [item[@"enabled"] boolValue] && !(syncing && check);
            if (songList && !check) b.identifier = @"songAction";
            if (open || [kind isEqual:@"flat"]) b.bordered = NO;
            if (check) {
                [b setButtonType:NSButtonTypeSwitch];
                b.allowsMixedState = YES;
                b.state = [item[@"mark"] integerValue]==2 ? NSControlStateValueMixed : [item[@"mark"] integerValue];
                b.contentTintColor = NSColor.systemPinkColor;
            }
            if (open || check || !title.length) {
                b.toolTip = title.length ? title : action.capitalizedString;
                [b setAccessibilityLabel:b.toolTip];
            }
            if ([kind isEqual:@"primary"]) b.bezelColor = NSColor.systemPinkColor;
        } else {
            CGFloat size = 13, weight = 0;
            NSColor *color = NSColor.labelColor;
            if ([kind isEqual:@"heading"] || [kind isEqual:@"welcome"]) { size=29; weight=NSFontWeightBold; }
            if ([kind isEqual:@"title"]) { size=14; weight=NSFontWeightMedium; }
            if ([kind isEqual:@"accent"]) { size=18; weight=NSFontWeightMedium; color=NSColor.systemPinkColor; }
            if ([kind isEqual:@"hint"]) { size=15; color=NSColor.secondaryLabelColor; }
            if ([kind isEqual:@"secondary"]) color=NSColor.secondaryLabelColor;
            if ([kind isEqual:@"small"] || [kind isEqual:@"page"]) { size=12; color=NSColor.secondaryLabelColor; }
            NSTextField *f = label(document,r,title,size,weight,color);
            if (songList) f.identifier = kind;
            if ([@[@"page",@"welcome",@"hint"] containsObject:kind]) f.alignment = NSTextAlignmentCenter;
        }
        if (virtualGrid) gridViews[key] = @[item,document.subviews.lastObject];
    }
    for (NSArray *unused in previous.allValues) [unused.lastObject removeFromSuperview];
    if (songList) [self highlightSong];
    NSRect frame = NSMakeRect(0,0,scroll.contentSize.width,MAX(scroll.contentSize.height,[layoutSpec[@"height"] doubleValue]));
    if (!NSEqualRects(frame,document.frame)) document.frame = frame;
    [self queueScroll];
}
- (void)highlightSection {
    NSString *section = loadingSection ?: model[@"section"];
    for (NSString *name in nav) {
        BOOL active = [name isEqual:section];
        fill(nav[name].superview, active ? [NSColor.systemPinkColor colorWithAlphaComponent:0.14] : NSColor.clearColor,7);
        nav[name].contentTintColor = active ? NSColor.systemPinkColor : NSColor.labelColor;
    }
    search.placeholderString = fmt(@"Search %@",section);
}
- (void)render:(NSDictionary *)next {
    BOOL reset = ![next[@"section"] isEqual:model[@"section"]] || ![next[@"detail"] isEqual:model[@"detail"]] || ![next[@"grid"] isEqual:model[@"grid"]] ||
        ![next[@"page"] isEqual:model[@"page"]] || ![next[@"query"] isEqual:model[@"query"]];
    if (reset ||
        ![[next[@"rows"] valueForKey:@"title"] isEqual:[model[@"rows"] valueForKey:@"title"]]) selectedSong = nil;
    model = next;
    backButton.hidden = ![model[@"detail"] boolValue];
    backButton.title = fmt(@" Back to %@",model[@"back"]);
    backButton.accessibilityLabel = fmt(@"Back to %@",model[@"back"]);
    [self layoutSearch];
    [self highlightSection];
    summary.stringValue = model[@"summary"];
    if (!pageRequest && !searchTimer.valid && ![search.stringValue isEqual:model[@"query"]]) search.stringValue = model[@"query"];
    [self drawLibrary];
    if (restoreY || reset) [document scrollPoint:NSMakePoint(0,restoreY.doubleValue)];
    restoreY = nil;
    if (testing) [self smoke];
}
- (void)controls {
    // Bit order matches configure_interface in interface.blood.
    NSUInteger flags = (mount.length ? 1 : 0) | (demo ? 2 : 0) | (busy ? 4 : 0) |
        (loaded ? 8 : 0) | (PocketPending(mount) ? 16 : 0);
    NSDictionary *spec = sidebarStates[flags];
    NSDictionary *button = transfer ? transferStates[(transfer.cancellable ? 1 : 0) | (transfer.cancelled ? 2 : 0)] : spec;
    BOOL hideDevice = ![spec[@"device"] boolValue];
    for (NSView *v in @[deviceHeading,deviceLabel,eject,sync]) v.hidden = hideDevice;
    summary.frame = NSMakeRect(18,sidebar.bounds.size.height-277,182,20);
    summary.hidden = ![spec[@"summary"] boolValue];
    sync.title = button[@"title"];
    sync.enabled = [button[@"sync"] boolValue];
    eject.enabled = [spec[@"eject"] boolValue];
    refresh.enabled = [spec[@"refresh"] boolValue];
    account.enabled = !busy;
    authorize.enabled = !busy;
    if (demo) authorize.hidden = YES;
    account.title = demo ? @"Exit Sample Library" : signingIn ? @"Connecting…" :
        [NSUserDefaults.standardUserDefaults stringForKey:@"profile"] ?: @"Sign in to Plex";
}
- (void)devices {
    NSArray *devices = demo ? @[] : PocketDevices();
    mount = devices.count==1 ? devices.firstObject : nil;
    deviceLabel.stringValue = mount.lastPathComponent ?: @"";
    if (devices.count > 1) [self message:@"Connect one iPod at a time."];
    if (mount) {
        NSDictionary *fs = [NSFileManager.defaultManager attributesOfFileSystemForPath:mount error:nil];
        NSString *free = [NSByteCountFormatter stringFromByteCount:[fs[NSFileSystemFreeSize] longLongValue]
                                                       countStyle:NSByteCountFormatterCountStyleFile];
        deviceLabel.stringValue = fmt(@"%@ · %@ free",mount.lastPathComponent,free);
    }
    deviceLabel.toolTip = deviceLabel.stringValue;
    [self controls];
}
- (void)work:(NSString *)message job:(id (^)(NSError **))job done:(void (^)(id))done {
    if (busy) return;
    [self cancelPage];
    busy = YES;
    [self controls];
    [self message:message];
    if (!loaded) [self drawLibrary];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        NSError *err = nil;
        id result = job(&err);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->busy = NO;
            BOOL cancelled = self->transfer.cancelled;
            self->transfer = nil;
            self->bar.hidden = YES;
            if (self->syncing) {
                self->syncing = NO;
                [self drawLibrary];
            }
            [self devices];
            [self message:@""];
            if (!self->loaded) [self drawLibrary];
            if (cancelled) [self message:@"Sync canceled. Prepared songs are cached."];
            else if (result) done(result);
            else {
                if (!self->loaded && !self->signingIn && [NSUserDefaults.standardUserDefaults stringForKey:@"profile"]) {
                    [self loadSection:@"Collection" query:@"" page:0 history:@[]];
                }
                [self drawLibrary];
                [self error:err.localizedDescription];
            }
        });
    });
}
- (void)inspect {
    if (transfer) {
        if (transfer.cancellable) [transfer cancel];
        [self controls];
        return;
    }
    NSString *volume = mount;
    if (!volume || demo) return;
    if (PocketPending(volume)) {
        NSAlert *alert = [NSAlert new];
        alert.messageText = fmt(@"Recover %@ after interrupted sync?",volume.lastPathComponent);
        alert.informativeText = @"Pocket will use its transaction journal to restore the previous database and files. Close other device managers and keep your iPod connected.";
        [alert addButtonWithTitle:@"Cancel"];
        [alert addButtonWithTitle:@"Recover"];
        if ([alert runModal]!=NSAlertSecondButtonReturn || busy || ![mount isEqual:volume]) return;
        syncing = YES;
        [self drawLibrary];
        [self work:@"Restoring the previous database…" job:^id(NSError **err) {
            return PocketTool(@"ipod",@[@"recover",volume],nil,err);
        } done:^(__unused id result) { [app message:@"Recovery complete. Review your selection before syncing."]; }];
        return;
    }
    [self work:@"Reading iPod…" job:^id(NSError **err) {
        return PocketInspect(volume,err);
    } done:^(id info) { emit(@"device",string(PocketData(info))); }];
}
- (void)preview:(NSDictionary *)plan {
    NSDictionary *review = reviewSpec;
    reviewSpec = nil;
    if (demo || busy || ![mount isEqual:plan[@"mount"]]) return;
    if (!review) {
        [self error:@"Could not prepare the sync review."];
        return;
    }
    NSAlert *a = [NSAlert new];
    a.messageText = fmt(@"Sync %@?",mount.lastPathComponent);
    a.informativeText = fmt(@"%@\n\nEstimated additions: %@. Available: %@.\n\nKeep the iPod connected until sync finishes.",
        review[@"summary"],
        [NSByteCountFormatter stringFromByteCount:[plan[@"bytes"] longLongValue] countStyle:NSByteCountFormatterCountStyleFile],
        [NSByteCountFormatter stringFromByteCount:[plan[@"free"] longLongValue] countStyle:NSByteCountFormatterCountStyleFile]);
    NSScrollView *changes = [[NSScrollView alloc] initWithFrame:NSMakeRect(0,0,390,142)];
    changes.hasVerticalScroller = YES;
    changes.borderType = NSBezelBorder;
    NSTextView *list = [[NSTextView alloc] initWithFrame:NSMakeRect(0,0,365,142)];
    list.editable = NO;
    list.font = [NSFont systemFontOfSize:12];
    list.textContainerInset = NSMakeSize(6,6);
    list.string = [review[@"changes"] componentsJoinedByString:@"\n"];
    changes.documentView = list;
    a.accessoryView = changes;
    [a addButtonWithTitle:@"Cancel"];
    [a addButtonWithTitle:@"Sync"];
    if ([a runModal]!=NSAlertSecondButtonReturn) return;
    if ([review[@"warning"] length]) {
        NSAlert *warning = [NSAlert new];
        warning.alertStyle = NSAlertStyleWarning;
        warning.messageText = review[@"warning"];
        warning.informativeText = review[@"explanation"];
        [warning addButtonWithTitle:@"Cancel"];
        [warning addButtonWithTitle:@"Remove and Sync"];
        if ([warning runModal]!=NSAlertSecondButtonReturn) return;
    }
    syncing = YES;
    transfer = [NSProgress progressWithTotalUnitCount:MAX(1,[plan[@"additions"] longLongValue])];
    transfer.cancellable = YES;
    bar.doubleValue = 0;
    bar.hidden = NO;
    NSProgress *progress = transfer;
    [self drawLibrary];
    [self work:@"Preparing songs…" job:^id(NSError **err) {
        BOOL ok = PocketTransfer(plan,progress,^(NSString *message) {
            dispatch_async(dispatch_get_main_queue(),^{
                [app message:message];
                app->bar.doubleValue = progress.fractionCompleted;
                [app controls];
            });
        },err);
        return ok ? @YES : nil;
    } done:^(__unused id result) { [app message:@"Sync complete. You can eject your iPod."]; }];
}
- (void)eject {
    if (busy || !mount || demo) return;
    NSError *error = nil;
    if (![NSWorkspace.sharedWorkspace unmountAndEjectDeviceAtURL:[NSURL fileURLWithPath:mount] error:&error])
        [self error:error.localizedDescription];
}
- (NSDictionary *)choose:(NSArray *)values title:(NSString *)title {
    if (!values.count) { [self error:fmt(@"No choices found. %@",title)]; return nil; }
    NSAlert *alert = [NSAlert new];
    alert.messageText = title;
    NSPopUpButton *list = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0,0,300,32)];
    for (NSDictionary *item in values) {
        [list.menu addItemWithTitle:item[@"title"] action:nil keyEquivalent:@""];
    }
    [list selectItemAtIndex:0];
    alert.accessoryView = list;
    [alert addButtonWithTitle:@"Continue"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal]!=NSAlertFirstButtonReturn) return nil;
    return values[list.indexOfSelectedItem];
}
- (void)plex:(NSArray *)args input:(NSString *)input title:(NSString *)title done:(void (^)(NSData *))done {
    BOOL setup = [@[@"login",@"profile",@"library"] containsObject:args.firstObject];
    [self work:title job:^id(NSError **err) {
        NSData *data = PocketPlex(args,input,^(NSString *line) {
            dispatch_async(dispatch_get_main_queue(),^{ [app message:line]; });
        },err);
        if (!data && setup) {
            // A rejected PIN or interrupted setup must not leave a parent
            // credential available for a later profile switch.
            PocketTool(@"plex",@[@"logout"],nil,NULL);
            dispatch_async(dispatch_get_main_queue(),^{ app->signingIn = NO; });
        }
        return data;
    } done:done];
}
- (NSString *)libraryScope { return [NSUserDefaults.standardUserDefaults stringForKey:@"library"] ?: @""; }
- (void)authorizePlex {
    if (busy || demo || authorize.hidden) return;
    [self work:@"Waiting for Keychain approval…" job:^id(NSError **err) {
        return PocketAuthorizeSession(err) ? @YES : nil;
    } done:^(__unused id result) {
        app->authorize.hidden = YES;
        [app->pages removeAllObjects];
        NSString *section = app->currentPage[@"section"];
        if (!section || [section isEqual:@"Collection"])
            [app loadSection:@"Albums" query:@"" page:0 history:@[]];
        else [app refresh];
    }];
}
#import "Browse.h"
- (void)refresh {
    if (demo) return;
    if (![NSUserDefaults.standardUserDefaults stringForKey:@"profile"]) { [self account]; return; }
    emit(@"invalidateMemberships",@"");
    [pages removeAllObjects];
    [self loadSection:currentPage[@"section"] ?: loadingSection ?: @"Albums" query:currentPage[@"query"] ?: @""
                 page:[currentPage[@"page"] integerValue] history:history ?: @[]];
}
- (void)selectLibrary:(NSDictionary *)decision {
    if (!signingIn) return;
    if ([decision[@"error"] length]) {
        [self error:decision[@"error"]];
        [self cancelLogin];
        return;
    }
    NSString *library = decision[@"id"];
    if ([decision[@"choices"] count])
        library = [self choose:decision[@"choices"] title:@"Choose a music library for this user"][@"id"];
    if (!library.length) { [self cancelLogin]; return; }
    [self plex:@[@"library",library] input:nil title:@"Connecting…" done:^(__unused NSData *data) {
        app->signingIn = NO;
        app->reconnecting = NO;
        app->authorize.hidden = YES;
        [NSUserDefaults.standardUserDefaults setObject:library forKey:@"library"];
        [NSUserDefaults.standardUserDefaults setObject:decision[@"profile"] forKey:@"profile"];
        [app controls];
        [app refresh];
    }];
}
- (void)selectProfile:(NSArray *)profiles {
    NSDictionary *profile = [self choose:profiles title:@"Pick a Plex Home user"];
    if (!profile) { [self cancelLogin]; return; }
    NSString *pin = @"";
    if ([profile[@"protected"] boolValue]) {
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"Enter the profile PIN";
        NSSecureTextField *field = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0,0,220,26)];
        alert.accessoryView = field;
        alert.window.initialFirstResponder = field;
        [alert addButtonWithTitle:@"Continue"];
        [alert addButtonWithTitle:@"Cancel"];
        if ([alert runModal]!=NSAlertFirstButtonReturn) { [self cancelLogin]; return; }
        pin = field.stringValue;
    }
    [self plex:@[@"profile",profile[@"id"]] input:[pin stringByAppendingString:@"\n"] title:@"Finding music libraries…" done:^(NSData *data) {
        emit(@"libraries",string(PocketData(@{@"profile":profile[@"title"],@"choices":PocketJSON(data) ?: @[],
            @"reconnect":@(app->reconnecting),@"expected":[app libraryScope]})));
    }];
}
- (void)cancelLogin {
    [self plex:@[@"logout"] input:nil title:@"Canceling sign-in…" done:^(__unused NSData *data) {
        app->signingIn = NO;
        app->reconnecting = NO;
    }];
}
- (void)login:(BOOL)reconnect {
    [sectionViews removeAllObjects];
    signingIn = YES;
    reconnecting = reconnect;
    [self plex:@[@"login"] input:nil title:@"Complete sign-in in your browser…" done:^(NSData *data) {
        [app selectProfile:PocketJSON(data)];
    }];
}
- (void)logout {
    [sectionViews removeAllObjects];
    [searchTimer invalidate];
    [pages removeAllObjects];
    [media reset];
    [self plex:@[@"logout"] input:nil title:@"Signing out…" done:^(__unused NSData *data) {
        app->signingIn = NO;
        app->authorize.hidden = YES;
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"profile"];
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"library"];
        for (NSString *name in @[@"catalog.json",@"selection.json"]) {
            [NSFileManager.defaultManager removeItemAtPath:local(name) error:nil];
        }
        dispatch_async(app->pageDisk,^{ [NSFileManager.defaultManager removeItemAtPath:PocketCache() error:nil]; });
        app->loaded = NO;
        app->currentPage = nil;
        app->history = nil;
        [app controls];
        emit(@"reset",@"");
    }];
}
- (void)account {
    if (busy) return;
    if (demo) { [self sample:NO]; return; }
    NSString *name = [NSUserDefaults.standardUserDefaults stringForKey:@"profile"];
    if (!name) {
        [self login:NO];
        return;
    }
    NSAlert *alert = [NSAlert new];
    alert.messageText = fmt(@"Plex Home · %@",name);
    alert.informativeText = @"Reconnect to renew access to the same library and keep your collection. Signing out clears this Mac’s selection, catalog and cached music. Your iPod is unchanged. Clearing unavailable selections only removes references to missing songs.";
    [alert addButtonWithTitle:@"Done"];
    [alert addButtonWithTitle:@"Sign Out"];
    [alert addButtonWithTitle:@"Clear Unavailable"];
    if ([NSUserDefaults.standardUserDefaults stringForKey:@"library"]) [alert addButtonWithTitle:@"Reconnect"];
    NSInteger choice = [alert runModal];
    if (choice==NSAlertSecondButtonReturn) [self logout];
    else if (choice==NSAlertThirdButtonReturn && loaded) emit(@"prune",@"");
    else if (choice==NSAlertFirstButtonReturn+3) [self login:YES];
}
- (void)receive:(NSString *)action data:(NSData *)data {
    if ([action isEqual:@"libraryDecision"]) { [self selectLibrary:PocketJSON(data)]; return; }
    if ([action isEqual:@"interface"]) {
        NSDictionary *spec = PocketJSON(data);
        navigation = spec[@"links"];
        songCommands = spec[@"songs"];
        sidebarStates = spec[@"sidebar"];
        transferStates = spec[@"transfers"];
        [self start];
    } else if ([action isEqual:@"review"]) reviewSpec = PocketJSON(data);
    else if ([action isEqual:@"layout"]) layoutSpec = PocketJSON(data);
    else if ([action isEqual:@"render"]) [self render:PocketJSON(data)];
    else if ([action isEqual:@"accepted"]) {
        loaded = YES;
        [self controls];
    } else if ([action isEqual:@"info"]) {
        NSDictionary *t = PocketJSON(data);
        NSAlert *a = [NSAlert new];
        a.messageText = t[@"title"];
        a.informativeText = t[@"details"];
        [a runModal];
    } else if ([action isEqual:@"preview"]) [self preview:PocketJSON(data)];
    else if ([action isEqual:@"queue"]) [self displayQueue:PocketJSON(data)];
    else if ([action isEqual:@"play"]) [media play:PocketJSON(data)];
    else if ([action isEqual:@"stop"]) [media stop];
    else if ([action isEqual:@"status"]) [self message:string(data)];
    else if ([action isEqual:@"error"]) {
        if (testing) abort();
        [self error:string(data)];
    }
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    if (syncing) { NSBeep(); return NSTerminateCancel; }
    [self cancelPage];
    if (signingIn && !demo) PocketTool(@"plex",@[@"logout"],nil,NULL);
    PocketEndSession();
    return NSTerminateNow;
}
- (BOOL)windowShouldClose:(NSWindow *)sender {
    if (syncing) { NSBeep(); return NO; }
    return YES;
}
- (void)windowWillClose:(NSNotification *)note { [NSApp terminate:nil]; }
- (void)smoke {
    static int step = 0;
    if (!loaded) return;
    NSArray *rows = model[@"rows"];
    if (!rows.count) abort();
    if (step<2 && NSProcessInfo.processInfo.environment[@"POCKET_PREVIEW"]) {
        [window displayIfNeeded];
        NSBitmapImageRep *bitmap = [root bitmapImageRepForCachingDisplayInRect:root.bounds];
        [root cacheDisplayInRect:root.bounds toBitmapImageRep:bitmap];
        NSString *path = [NSProcessInfo.processInfo.environment[@"POCKET_PREVIEW"] stringByAppendingPathComponent:fmt(@"window-%d.png",step)];
        [[bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
    }
    switch (step++) {
        case 0: emit(@"open",@"0"); break;
        case 1: if (![model[@"detail"] boolValue]) abort(); emit(@"track",@"0"); break;
        case 2: if ([model[@"header"][@"mark"] intValue]!=2) abort(); emit(@"group",@"0"); break;
        case 3: if ([model[@"header"][@"mark"] intValue]!=1) abort(); emit(@"section",@"Collection"); break;
        case 4: if (rows.count<2) abort(); emit(@"section",@"Artists"); break;
        case 5: emit(@"search",@"cafe"); break;
        case 6: if (rows.count!=1) abort(); emit(@"open",@"0"); break;
        case 7: if (rows.count!=3 || ![model[@"grid"] boolValue]) abort(); emit(@"artist",@"0"); break;
        case 8: if ([model[@"header"][@"mark"] intValue]!=1) abort(); emit(@"open",@"0"); break;
        case 9: if (rows.count!=5 || [model[@"grid"] boolValue]) abort(); emit(@"back",@""); break;
        case 10: if (rows.count!=3) abort(); emit(@"back",@""); break;
        default:
            if (rows.count!=1) abort();
            fprintf(stderr,"Pocket smoke passed: grid, detail, partial/full selection, collection, Unicode search.\n");
            [window displayIfNeeded];
            exit(0);
    }
}
@end

uint64_t pocket_width(void) { return (uint64_t)[app width]; }
int pocket_persist(const unsigned char *bytes, size_t length) {
    @autoreleasepool {
        if (demo) return 0;
        NSError *err = nil;
        NSData *data = [NSData dataWithBytes:bytes length:length];
        if ([data writeToFile:local(@"selection.json") options:NSDataWritingAtomic error:&err]) return 1;
        [app error:fmt(@"Could not save this selection. Make space and try again.\n\n%@",err.localizedDescription)];
        return 0;
    }
}
void pocket_start(void) {
    @autoreleasepool {
        events = [NSMutableArray array];
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        app = [Pocket new];
        NSApp.delegate = app;
        [NSApp finishLaunching];
    }
}
uint64_t pocket_event(void) {
    while (!events.count) @autoreleasepool {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantFuture
            inMode:NSDefaultRunLoopMode dequeue:YES];
        if (e) [NSApp sendEvent:e];
        [NSApp updateWindows];
    }
    return events.firstObject.length;
}
void pocket_read(unsigned char *p,size_t n) {
    [events.firstObject getBytes:p length:n];
    [events removeObjectAtIndex:0];
}
void pocket_send(const unsigned char *p,size_t n,const unsigned char *q,size_t m) {
    @autoreleasepool { [app receive:text(p,n) data:[NSData dataWithBytes:q length:m]]; }
}
