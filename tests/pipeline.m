#import "../native/Jobs.h"

// This binary is built only by pipeline.py, next to the offline transport.
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2 || !getenv("MOCK_DIR")) return 2;
        NSString *mount = @(argv[1]);
        NSError *err = nil;
        NSDictionary *catalog = PocketJSON(PocketTool(@"plex",@[@"catalog"],nil,&err));
        NSDictionary *track = [catalog[@"tracks"] firstObject];
        NSDictionary *device = PocketInspect(mount,&err);
        if (!track || !device) { NSLog(@"Fixture: %@",err); return 1; }
        NSDictionary *plan = @{@"tracks":@[track],@"mount":mount,@"token":device[@"token"],@"additions":@1};
        void (^progress)(NSString *) = ^(NSString *s) { NSLog(@"%@",s); };
        NSProgress *cancelled = [NSProgress progressWithTotalUnitCount:1];
        [cancelled cancel];
        if (PocketTransfer(plan,cancelled,progress,&err)) return 1;
        if (![device[@"token"] isEqual:PocketInspect(mount,&err)[@"token"]]) return 1;
        if (!PocketSync(plan,progress,&err)) { NSLog(@"Sync: %@",err); return 1; }
        if (PocketSync(plan,progress,&err)) return 1;
        device = PocketInspect(mount,&err);
        if (![device[@"ids"] isEqual:@[track[@"id"]]]) { NSLog(@"Read back: %@",err); return 1; }
        NSDictionary *remove = @{@"tracks":@[],@"mount":mount,@"token":device[@"token"],@"additions":@0};
        if (!PocketSync(remove,progress,&err)) return 1;
        device = PocketInspect(mount,&err);
        if (![device[@"ids"] isEqual:@[]]) return 1;
        return 0;
    }
}
