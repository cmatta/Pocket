// Keep navigation requests separate from the active page until the helper
// succeeds. History retains the sparse page, loaded offsets and scroll position.
#import "pocket.h"

static pocket_BrowseRequest browseRequest(NSString *kind, NSUInteger page) {
    NSData *bytes = [kind dataUsingEncoding:NSUTF8StringEncoding];
    return pocket_browse_request(bytes.bytes,bytes.length,page);
}
- (void)cancelPage {
    if (!pageRequest) return;
    [pageRequest cancel];
    pageRequest = nil;
    fetchOffset = nil;
    loadingSection = nil;
    [self highlightSection];
}
- (BOOL)validPage:(NSDictionary *)response {
    return [response isKindOfClass:NSDictionary.class] && [response[@"rows"] isKindOfClass:NSArray.class]
        && [response[@"tracks"] isKindOfClass:NSArray.class] && [response[@"total"] isKindOfClass:NSNumber.class];
}
- (void)drawMissingTiles:(NSRect)region previous:(NSMutableDictionary *)previous {
    CGFloat top = [layoutSpec[@"gridTop"] doubleValue], stride = [layoutSpec[@"stride"] doubleValue];
    CGFloat side = stride-74;
    NSUInteger columns = [layoutSpec[@"columns"] unsignedIntegerValue];
    pocket_GridSlots slots = pocket_grid_slots(top,stride,columns,[model[@"total"] unsignedIntegerValue],
                                               NSMinY(region),NSHeight(region));
    if (blood_last_trap_code()) return;
    for (NSUInteger i=slots.first;i<slots.end;i++) {
        NSUInteger offset = pocket_grid_offset(i);
        if (blood_last_trap_code()) return;
        if ([gridPages containsIndex:offset]) continue;
        NSRect frame = NSMakeRect(28+(i%columns)*(side+21),top+(i/columns)*stride,side,side);
        NSString *key = fmt(@"placeholder:%lu:%d",i,[failedPages containsIndex:offset]);
        if (previous[key] && NSEqualRects([(NSView *)[previous[key] lastObject] frame],frame)) {
            gridViews[key] = previous[key];
            [previous removeObjectForKey:key];
            continue;
        }
        NSView *tile = [[NSView alloc] initWithFrame:frame];
        gridViews[key] = @[tile];
        fill(tile,NSColor.quaternaryLabelColor,9);
        [document addSubview:tile];
        if ([failedPages containsIndex:offset]) {
            button(tile,NSMakeRect(side/2-44,side/2-16,88,32),@"Retry",nil,^{
                [app->failedPages removeIndex:offset];
                [app loadVisiblePages];
            });
        }
    }
}
- (void)loadVisiblePages {
    if (busy || (pageRequest && !fetchOffset) || ![model[@"continuous"] boolValue] || ![currentPage[@"grid"] boolValue]) return;
    NSRect visible = document.visibleRect;
    NSUInteger total = [model[@"total"] unsignedIntegerValue];
    NSMutableIndexSet *skip = gridPages.mutableCopy;
    [skip addIndexes:failedPages];
    NSMutableData *offsets = [NSMutableData dataWithLength:skip.count*sizeof(NSUInteger)];
    [skip getIndexes:offsets.mutableBytes maxCount:skip.count inIndexRange:NULL];
    NSUInteger offset = pocket_grid_target([layoutSpec[@"gridTop"] doubleValue],[layoutSpec[@"stride"] doubleValue],
        [layoutSpec[@"columns"] unsignedIntegerValue],total,NSMinY(visible),NSHeight(visible),
        offsets.bytes,skip.count,fetchOffset ? fetchOffset.unsignedIntegerValue : total);
    if (blood_last_trap_code() || offset >= total) return;
    if (fetchOffset) [self cancelPage];
    NSDictionary *parent = currentPage[@"header"];
    NSString *kind = parent[@"kind"] ?: [currentPage[@"section"] lowercaseString];
    pocket_BrowseRequest plan = browseRequest(kind,0);
    if (blood_last_trap_code() || !plan.limit) return;
    fetchOffset = @(offset);
    NSArray *args = @[@"browse",kind,parent[@"id"] ?: @"",@(offset).stringValue,@(plan.limit).stringValue,
                      history.count ? @"" : currentPage[@"query"]];
    NSProgress *request = pageRequest = [NSProgress progressWithTotalUnitCount:1];
    [self message:@"Loading more…"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        NSError *error = nil;
        NSDictionary *chunk = PocketJSON(PocketPage(args,request,&error));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (app->pageRequest != request) return;
            app->pageRequest = nil;
            app->fetchOffset = nil;
            if (![app validPage:chunk] || [chunk[@"nextOffset"] unsignedIntegerValue] <= offset) {
                [app->failedPages addIndex:offset];
                [app message:error.localizedDescription ?: @"Couldn’t load this page. Try again."];
                [app drawLibrary];
                return;
            }
            NSMutableDictionary *view = app->currentPage.mutableCopy;
            NSMutableArray *rows = [view[@"rows"] mutableCopy];
            NSUInteger count = pocket_grid_count(offset,[view[@"total"] unsignedIntegerValue],[chunk[@"rows"] count]);
            if (blood_last_trap_code()) { [app->failedPages addIndex:offset]; return; }
            for (NSUInteger i=0;i<count;i++) {
                NSMutableDictionary *card = [chunk[@"rows"][i] mutableCopy];
                if (!card[@"slot"]) card[@"slot"] = @(offset+i);
                NSUInteger slot = [card[@"slot"] unsignedIntegerValue];
                if (slot < offset || slot >= total) continue;
                NSUInteger page = pocket_grid_offset(slot);
                if (blood_last_trap_code() || page != offset) continue;
                [rows addObject:card];
            }
            [app->gridPages addIndex:offset];
            NSMutableData *indices = [NSMutableData dataWithLength:app->gridPages.count*sizeof(NSUInteger)];
            [app->gridPages getIndexes:indices.mutableBytes maxCount:app->gridPages.count inIndexRange:NULL];
            NSRect viewport = app->document.visibleRect;
            pocket_GridSlots visible = pocket_grid_slots([app->layoutSpec[@"gridTop"] doubleValue],
                [app->layoutSpec[@"stride"] doubleValue],[app->layoutSpec[@"columns"] unsignedIntegerValue],
                total,NSMinY(viewport),NSHeight(viewport));
            if (blood_last_trap_code()) { [app->gridPages removeIndex:offset]; return; }
            NSUInteger drop = pocket_grid_evict(indices.bytes,app->gridPages.count,offset,visible.end-visible.first);
            if (blood_last_trap_code()) { [app->gridPages removeIndex:offset]; return; }
            if (drop) {
                [app->gridPages removeIndex:drop];
                [rows removeObjectsAtIndexes:[rows indexesOfObjectsPassingTest:^BOOL(NSDictionary *row,
                    __unused NSUInteger index, __unused BOOL *stop) {
                    NSUInteger page = pocket_grid_offset([row[@"slot"] unsignedIntegerValue]);
                    return !blood_last_trap_code() && page == drop;
                }]];
            }
            view[@"rows"] = rows;
            app->currentPage = view;
            [app message:@""];
            emit(@"browse",string(PocketData(view)));
        });
    });
}
- (void)loadSection:(NSString *)section query:(NSString *)query page:(NSInteger)page history:(NSArray *)stack {
    [self cancelPage];
    NSDictionary *parent = stack.lastObject[@"node"] ?: @{};
    NSString *kind = parent[@"kind"] ?: section.lowercaseString;
    pocket_BrowseRequest plan = browseRequest(kind,page);
    if (blood_last_trap_code() || !plan.limit) { [self message:@"Invalid library page."]; return; }
    BOOL grid = plan.grid;
    NSDictionary *context = @{@"section":section,@"query":query,@"page":@(page),@"grid":@(grid),
        @"header":parent,@"back":stack.count>1 ? @"Albums" : section};
    void (^install)(NSDictionary *) = ^(NSDictionary *response) {
        NSMutableDictionary *view = response.mutableCopy;
        [view addEntriesFromDictionary:context];
        app->gridPages = [NSMutableIndexSet indexSetWithIndex:0];
        app->failedPages = [NSMutableIndexSet indexSet];
        app->history = stack;
        app->currentPage = view;
        emit(@"browse",string(PocketData(view)));
    };
    if ([section isEqual:@"Collection"]) {
        [self message:@""];
        install(@{@"rows":@[],@"tracks":@[],@"total":@0});
        return;
    }
    NSArray *args = @[@"browse",kind,parent[@"id"] ?: @"",@(plan.offset).stringValue,
                      @(plan.limit).stringValue,stack.count ? @"" : query];
    NSString *library = [self libraryScope];
    NSArray *key = @[library,args];
    NSDictionary *cached = [pages objectForKey:key];
    if (cached && [cached[@"date"] timeIntervalSinceNow] > -180) {
        [self message:@""];
        install(cached[@"page"]);
        return;
    }
    NSProgress *request = pageRequest = [NSProgress progressWithTotalUnitCount:1];
    loadingSection = section;
    [self highlightSection];
    if (!searchTimer.valid && ![search.stringValue isEqual:query]) search.stringValue = query;
    [self message:fmt(@"Loading %@…",grid ? (stack.count ? @"albums" : kind) : @"songs")];
    if (!loaded) [self drawLibrary];
    BOOL allowPreview = !loaded || ![currentPage[@"section"] isEqual:section] ||
        [currentPage[@"query"] length] || history.count || [currentPage[@"page"] integerValue] != page;
    dispatch_queue_t disk = pageDisk;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        __block NSString *path;
        __block NSDictionary *preview;
        dispatch_sync(disk, ^{
            if (request.cancelled) return;
            path = PocketPagePath(args,library);
            if (allowPreview && path) preview = PocketJSON([NSData dataWithContentsOfFile:path]);
        });
        if ([app validPage:preview]) dispatch_async(dispatch_get_main_queue(), ^{
            if (app->pageRequest != request) return;
            install(preview);
            [app message:@"Updating from Plex…"];
        });
        NSError *error = nil;
        NSData *data = PocketPage(args,request,&error);
        if (request.cancelled) return;
        NSDictionary *response = PocketJSON(data);
        BOOL valid = [app validPage:response];
        NSString *failure = error.localizedDescription ?: @"Plex returned an unreadable page.";
        dispatch_async(dispatch_get_main_queue(), ^{
            if (app->pageRequest != request) return;
            app->pageRequest = nil;
            app->loadingSection = nil;
            if (!valid) {
                [app highlightSection];
                if (!app->searchTimer.valid) app->search.stringValue = app->model[@"query"] ?: @"";
                if (!app->currentPage) [app loadSection:@"Collection" query:@"" page:0 history:@[]];
                [app message:fmt(@"%@  %@",preview ? @"Showing saved titles." : @"Couldn’t load this page.",failure)];
                return;
            }
            [app->pages setObject:@{@"date":NSDate.date,@"page":response} forKey:key];
            if (path) dispatch_async(disk,^{ [data writeToFile:path atomically:YES]; });
            [app message:@""];
            if (![response isEqual:preview]) install(response);
            else [app queueScroll];
        });
    });
}
- (void)resumeView:(NSDictionary *)snapshot history:(NSArray *)stack {
    [self cancelPage];
    [searchTimer invalidate];
    gridPages = [snapshot[@"pages"] mutableCopy];
    failedPages = [NSMutableIndexSet indexSet];
    restoreY = snapshot[@"y"];
    currentPage = snapshot[@"view"];
    history = stack;
    [self message:@""];
    emit(@"browse",string(PocketData(currentPage)));
}
- (void)navigate:(NSString *)action arg:(NSString *)arg {
    if (!currentPage && !pageRequest) { emit(action,arg); return; }
    if (busy) return;
    NSString *section = currentPage[@"section"] ?: loadingSection, *query = currentPage[@"query"] ?: @"";
    NSArray *stack = history;
    NSInteger page = 0;
    NSData *bytes = [action dataUsingEncoding:NSUTF8StringEncoding];
    pocket_BrowseRoute route = pocket_browse_route(bytes.bytes,bytes.length,arg.integerValue,
        [currentPage[@"rows"] count],stack.count,[currentPage[@"grid"] boolValue],
        [currentPage[@"tracks"] count],[currentPage[@"total"] unsignedIntegerValue]);
    if (blood_last_trap_code() || route == pocket_BrowseRoute_Ignore) return;
    if (route == pocket_BrowseRoute_Section || route == pocket_BrowseRoute_Search) {
        if (route == pocket_BrowseRoute_Section) {
            [searchTimer invalidate];
            if (currentPage && ![section isEqual:arg]) {
                sectionViews[section] = @{@"view":currentPage,@"pages":gridPages.copy,
                    @"y":@(document.visibleRect.origin.y),@"history":history ?: @[]};
            }
            NSDictionary *saved = sectionViews[arg];
            if (saved && ![currentPage[@"section"] isEqual:arg]) {
                [sectionViews removeObjectForKey:arg];
                [self resumeView:saved history:saved[@"history"]];
                return;
            }
            if (loadingSection && [currentPage[@"section"] isEqual:arg] && ![loadingSection isEqual:arg]) {
                [self cancelPage];
                [self message:@""];
                [self queueScroll];
                return;
            }
            section = arg;
            query = @"";
        } else {
            section = loadingSection ?: section;
            query = arg;
        }
        stack = @[];
    } else if (route == pocket_BrowseRoute_Page) page = arg.integerValue;
    else if (route == pocket_BrowseRoute_Open) {
        NSDictionary *node = currentPage[@"rows"][arg.integerValue];
        stack = [stack arrayByAddingObject:@{@"node":node,@"view":currentPage,@"y":@(document.visibleRect.origin.y),@"pages":gridPages.copy}];
    } else if (route == pocket_BrowseRoute_Back) {
        [self resumeView:stack.lastObject history:[stack subarrayWithRange:NSMakeRange(0,stack.count-1)]];
        return;
    } else if (route == pocket_BrowseRoute_SelectRow || route == pocket_BrowseRoute_SelectHeader ||
               route == pocket_BrowseRoute_PlayHeader) {
        BOOL select = route != pocket_BrowseRoute_PlayHeader;
        NSDictionary *node = route == pocket_BrowseRoute_SelectRow ?
            currentPage[@"rows"][arg.integerValue] : currentPage[@"header"];
        [self plex:@[@"members",node[@"kind"],node[@"id"]] input:nil title:@"Loading song details…" done:^(NSData *data) {
            NSArray *tracks = PocketJSON(data);
            if (![tracks isKindOfClass:NSArray.class] || !tracks.count) {
                [app drawLibrary];
                [app message:@"No songs available for this user."];
                return;
            }
            emit(@"members",string(PocketData(@{@"tracks":tracks,@"id":node[@"id"],@"action":select ? @"group" : action})));
        }];
        return;
    } else { emit(action,arg); return; }
    [self loadSection:section query:query page:page history:stack];
}
- (void)songCommand:(NSMenuItem *)sender {
    NSArray *payload = sender.representedObject;
    NSString *action = payload[0], *index = payload[1];
    if ([action isEqual:@"copy"]) {
        [NSPasteboard.generalPasteboard clearContents];
        [NSPasteboard.generalPasteboard setString:payload[2] forType:NSPasteboardTypeString];
    } else if (![action isEqual:@"track"] || (!syncing && !busy)) emit(action,index);
}
- (NSMenu *)menuForSong:(NSString *)index {
    NSDictionary *row = nil;
    for (NSDictionary *r in model[@"rows"]) if ([[r[@"index"] stringValue] isEqual:index]) { row = r; break; }
    if (!row) return nil;
    NSMenu *menu = [NSMenu new];
    for (NSDictionary *entry in songCommands) {
        if ([entry[@"separator"] boolValue]) [menu addItem:NSMenuItem.separatorItem];
        NSString *title = [row[@"mark"] boolValue] && [entry[@"selected"] length] ? entry[@"selected"] : entry[@"title"];
        NSMenuItem *item = [menu addItemWithTitle:title action:@selector(songCommand:) keyEquivalent:@""];
        item.target = self;
        item.image = [NSImage imageWithSystemSymbolName:entry[@"icon"] accessibilityDescription:nil];
        item.representedObject = @[entry[@"action"],index,fmt(@"%@ — %@",row[@"title"],row[@"subtitle"])];
    }
    return menu;
}
- (void)songMenu:(NSString *)index {
    if (busy) return;
    [self selectSong:index clicks:1];
    [[self menuForSong:index] popUpMenuPositioningItem:nil atLocation:[document convertPoint:window.mouseLocationOutsideOfEventStream fromView:nil] inView:document];
}
