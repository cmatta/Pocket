// Included only in the disposable copy compiled by qa_appkit.py.
- (void)qaClick:(NSButton *)button {
    NSCAssert(button && button.enabled, @"missing or disabled control");
    [button scrollRectToVisible:button.bounds];
    [window displayIfNeeded];
    NSPoint p = [button convertPoint:NSMakePoint(NSMidX(button.bounds), NSMidY(button.bounds)) toView:root.superview];
    NSCAssert([root hitTest:p] == button, @"obscured control %@", button.toolTip);
    [button performClick:nil];
}
- (NSButton *)qaButton:(NSString *)tip {
    for (NSView *v in document.subviews)
        if ([v isKindOfClass:NSButton.class] && [v.toolTip isEqual:tip]) return (NSButton *)v;
    return nil;
}
- (void)qaSongClick:(NSInteger)count {
    Action *row = nil;
    for (Action *b in document.subviews)
        if ([b isKindOfClass:Action.class] && b.rowClick && [b.identifier isEqual:@"2"]) {
            row = b;
            break;
        }
    NSCAssert(row.enabled && [row.accessibilityLabel isEqual:@"Song 2"], @"missing song row");
    [row scrollRectToVisible:row.bounds];
    [window displayIfNeeded];
    NSPoint point = [row convertPoint:NSMakePoint(75, NSMidY(row.bounds)) toView:nil];
    NSCAssert([root hitTest:[root.superview convertPoint:point fromView:nil]] == row, @"obscured song title");
    NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:point
        modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
        context:nil eventNumber:count clickCount:count pressure:1];
    [row mouseDown:down];
    NSCAssert([selectedSong isEqual:@"2"], @"song click did not select row 2");
}
- (void)qaRespond:(NSAlert *)alert {
    BOOL recover = [NSProcessInfo.processInfo.environment[@"QA_PHASE"] isEqual:@"recover"];
    NSButton *button = alert.buttons[1];
    NSCAssert([button.title isEqual:(recover ? @"Recover" : @"Sync")], @"unexpected alert");
    if (!recover) NSCAssert([alert.informativeText containsString:@"Update metadata: 1"], @"update count");
    [button performSelector:@selector(performClick:) withObject:nil afterDelay:0.05
                   inModes:@[NSModalPanelRunLoopMode]];
}
- (void)qa {
    static int step;
    NSString *phase = NSProcessInfo.processInfo.environment[@"QA_PHASE"];
    if ([phase isEqual:@"recover"] || ([phase isEqual:@"metadata"] && loaded)) {
        if (!step++) {
            NSCAssert([sync.title isEqual:(loaded ? @"Review Sync…" : @"Recover iPod…")], @"device action");
            [self qaClick:sync];
        }
        return;
    }
    if (!loaded) return;
    if ([phase isEqual:@"clicks"]) {
        if (!step++) { [self qaClick:nav[@"Songs"]]; return; }
        NSButton *checked = [self qaButton:@"Include Song 1 on iPod"];
        NSButton *unchecked = [self qaButton:@"Include Song 2 on iPod"];
        NSCAssert(checked.state == NSControlStateValueOn && unchecked &&
                  unchecked.state == NSControlStateValueOff, @"row click changed sync selection");
        if (step == 2) {
            [self qaSongClick:1];
            NSCAssert(!events.count && !qaPlays, @"single click dispatched an action");
            [self qaSongClick:2];
            NSCAssert(events.count == 1 && [string(events.firstObject) isEqual:@"play\n2"],
                      @"double click should dispatch exactly one play");
            emit(@"resize",@""); // Verify the rendered marks after Blood handles playback.
            return;
        }
        NSCAssert(qaPlays == 1, @"expected exactly one intercepted play");
        NSMenu *menu = [self menuForSong:@"2"];
        NSCAssert([menu itemWithTitle:@"Add to Collection"] &&
                  [[self menuForSong:@"1"] itemWithTitle:@"Remove from Collection"], @"wrong collection action");
        for (NSString *title in @[@"Play",@"Play Next",@"Add to Queue",@"Get Info",@"Copy"]) {
            NSMenuItem *item = [menu itemWithTitle:title];
            NSCAssert(item.target == self && [item.representedObject[1] isEqual:@"2"], @"missing song command");
        }
        [menu performActionForItemAtIndex:[menu indexOfItemWithTitle:@"Play Next"]];
        NSCAssert([string(events.lastObject) isEqual:@"playNext\n2"], @"menu targeted wrong song");
        puts("Song clicks passed: single selects, double plays once, sync unchanged.");
        exit(0);
    }
    if ([phase isEqual:@"writefail"] && step < 2) {
        if (step++ == 0) { [self qaClick:nav[@"Songs"]]; return; }
        NSString *path = local(@"selection.json");
        NSFileManager *fm = NSFileManager.defaultManager;
        NSCAssert([fm moveItemAtPath:path toPath:local(@"saved.json") error:nil], @"fixture rename");
        NSCAssert([fm createDirectoryAtPath:path withIntermediateDirectories:NO attributes:nil error:nil], @"fixture directory");
        [self qaClick:[self qaButton:@"Include Song 1 on iPod"]];
        return;
    }
    if ([phase isEqual:@"corrupt"] || [phase isEqual:@"prune"] || [phase isEqual:@"missing"] || [phase isEqual:@"writefail"]) {
        NSCAssert(sync.enabled, @"mock volume unavailable");
        if ([phase isEqual:@"prune"] && !step++) { emit(@"prune",@""); return; }
        emit(@"device",string(PocketData(@{@"mount":mount, @"free":@1000000000, @"ids":@[@"demo:1"],
            @"unmanaged":@0, @"token":@"fixture"})));
        return;
    }
    BOOL restore = [NSProcessInfo.processInfo.environment[@"QA_PHASE"] isEqual:@"restore"];
    if (restore && step == 0) step = 10;
    switch (step++) {
        case 0: [self qaClick:nav[@"Songs"]]; break;
        case 1:
            NSCAssert([model[@"pages"] intValue] == 2, @"song pages");
            for (NSButton *b in document.subviews)
                if ([b isKindOfClass:NSButton.class] && [b.toolTip isEqual:@"Page"] && b.enabled) {
                    [self qaClick:b]; return;
                }
            NSCAssert(NO, @"missing next page");
            break;
        case 2: [self qaClick:[self qaButton:@"Include Song 100 on iPod"]]; break;
        case 3: [self qaClick:nav[@"Genres"]]; break;
        case 4:
            NSCAssert([self qaButton:@"Include Jazz on iPod"].state == NSControlStateValueMixed, @"genre membership");
            [self qaClick:nav[@"Playlists"]]; break;
        case 5: [self qaClick:[self qaButton:@"Mix"]]; break;
        case 6: [self qaClick:[self qaButton:@"Include Mix on iPod"]]; break;
        case 7:
            NSCAssert([self qaButton:@"Include Mix on iPod"].state == NSControlStateValueOn, @"playlist membership");
            [self qaClick:nav[@"Collection"]]; break;
        case 8:
            NSCAssert([model[@"total"] intValue] == 2, @"duplicate playlist tracks");
            exit(0);
        case 10: [self qaClick:nav[@"Playlists"]]; break;
        case 11:
            NSCAssert([self qaButton:@"Include Mix on iPod"].state == NSControlStateValueMixed, @"snapshot changed");
            [self qaClick:nav[@"Artists"]]; break;
        case 12:
            [self find:nil];
            [(NSTextView *)window.firstResponder insertText:@"cafe" replacementRange:NSMakeRange(0,0)];
            break;
        case 13:
            NSCAssert([model[@"query"] isEqual:@"cafe"], @"search event");
            [self qaClick:[self qaButton:@"Café"]]; break;
        case 14: [self qaClick:[self qaButton:@"Album 000"]]; break;
        case 15:
            NSCAssert([self qaButton:@"Include Song 1 on iPod"].state == NSControlStateValueOn, @"restore");
            NSCAssert([self qaButton:@"Include Album 000 on iPod"].state == NSControlStateValueMixed, @"album");
            [self qaClick:[self qaButton:@"Play"]];
            [self qaClick:nav[@"Albums"]];
            break;
        case 16: {
            NSCAssert([[[media valueForKey:@"title"] stringValue] isEqual:@"Song 0"], @"play first");
            NSMutableDictionary *catalog = [PocketJSON([NSData dataWithContentsOfFile:local(@"catalog.json")]) mutableCopy];
            catalog[@"tracks"] = [catalog[@"tracks"] reverseObjectEnumerator].allObjects;
            emit(@"catalog",string(PocketData(catalog)));
            break;
        }
        case 17:
            emit(@"ended",@"0");
            [self qaClick:nav[@"Genres"]];
            break;
        case 18:
            NSCAssert([[[media valueForKey:@"title"] stringValue] isEqual:@"Song 1"], @"advance after refresh");
            emit(@"catalog",@"{\"tracks\":[],\"playlists\":[]}");
            break;
        case 19:
            NSCAssert([[[media valueForKey:@"title"] stringValue] isEqual:@"Not Playing"], @"removed playing ID");
            puts("AppKit QA passed: hit tests, pagination, checkboxes, restart, search, artist drill-down, queue refresh.");
            exit(0);
        default: exit(1);
    }
}
