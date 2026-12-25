#import "Media.h"
#import <AVFoundation/AVFoundation.h>

static NSString *root;
static dispatch_semaphore_t started, releaseOld;

static void check(BOOL ok, NSString *message) {
    if (!ok) {
        fprintf(stderr, "Playback test failed: %s\n", message.UTF8String);
        exit(1);
    }
}

static void waitFor(NSString *message, BOOL (^ready)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
    while (!ready()) {
        check(deadline.timeIntervalSinceNow > 0, message);
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
}

NSString *PocketCache(void) { return root; }

NSData *PocketTool(NSString *name, NSArray<NSString *> *args, NSString *input, NSError **error) {
    check(!NSThread.isMainThread, @"fixture invoked on main thread");
    check([name isEqual:@"plex"] && args.count == 3, [@"unexpected tool: " stringByAppendingString:name]);
    BOOL audio = [args[0] isEqual:@"audio"];
    check(audio || [args[0] isEqual:@"thumbnail"], @"unexpected command");
    if ([args[1] isEqual:@"old"]) {
        dispatch_semaphore_signal(started);
        check(!dispatch_semaphore_wait(releaseOld, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC)),
              @"old request was never released");
    } else {
        check([args[1] isEqual:@"current"], @"unknown fixture");
    }
    NSString *file = audio ? @"silent.flac" : [args[1] stringByAppendingPathExtension:@"jpg"];
    check([NSFileManager.defaultManager copyItemAtPath:[root stringByAppendingPathComponent:file]
                                               toPath:args[2] error:error], @"copy fixture");
    return [NSData data];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        check(argc == 2, @"expected fixture directory");
        root = [NSString stringWithUTF8String:argv[1]];
        started = dispatch_semaphore_create(0);
        releaseOld = dispatch_semaphore_create(0);
        [NSApplication sharedApplication];
        Media *media = [[Media alloc] initWithFrame:NSMakeRect(0, 0, 820, 76)];
        __block NSUInteger next = 0;
        media.action = ^(NSString *name, NSString *arg) {
            check(NSThread.isMainThread, @"action off main thread");
            check([name isEqual:@"ended"] && [arg isEqual:@"0"],
                  [NSString stringWithFormat:@"unexpected action %@: %@", name, arg]);
            next++;
        };

        [media play:@{@"id":@"old", @"art":@"old", @"title":@"Old"}];
        for (int i = 0; i < 2; i++)
            waitFor(@"old requests did not start", ^BOOL{
                return dispatch_semaphore_wait(started, DISPATCH_TIME_NOW) == 0;
            });
        [media play:@{@"id":@"current", @"art":@"current", @"title":@"Current", @"duration":@2000}];
        NSImageView *grid = [NSImageView new];
        [media cover:@"current" into:grid];
        NSImageView *art = [media valueForKey:@"art"];
        waitFor(@"FLAC did not advance", ^BOOL{
            AVAudioPlayer *p = [media valueForKey:@"player"];
            return p.playing && p.currentTime > 0.1;
        });
        AVAudioPlayer *player = [media valueForKey:@"player"];
        check([player isKindOfClass:AVAudioPlayer.class] && fabs(player.duration - 2) < 0.05,
              @"wrong player or duration");
        [media toggle];
        check(!player.playing, @"pause");
        double paused = player.currentTime;
        waitFor(@"shared artwork missing", ^BOOL{
            return art.image == grid.image && NSEqualSizes(art.image.size, NSMakeSize(400, 200));
        });
        NSImage *cover = art.image;

        // Let both old requests finish after the replacement is already visible.
        dispatch_semaphore_signal(releaseOld);
        dispatch_semaphore_signal(releaseOld);
        NSOperationQueue *audio = [media valueForKey:@"audioQueue"];
        NSOperationQueue *covers = [media valueForKey:@"coverQueue"];
        waitFor(@"stale operations did not finish", ^BOOL{
            return !audio.operationCount && !covers.operationCount;
        });
        __block BOOL drained = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ drained = YES; });
        waitFor(@"main queue did not drain", ^BOOL{ return drained; });
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        check([media valueForKey:@"player"] == player && !player.playing &&
              fabs(player.currentTime - paused) < 0.02 && !next, @"paused track changed");
        check(art.image == cover && grid.image == cover, @"stale cover replaced current artwork");
        [media toggle];
        waitFor(@"resume", ^BOOL{ return player.playing && player.currentTime > paused + 0.05; });
        waitFor(@"missing next on natural finish", ^BOOL{ return next > 0; });
        check(next == 1 && ![media valueForKey:@"player"], @"finish did not clear player exactly once");
        puts("Offline playback passed: FLAC, pause/resume, artwork, stale requests, next");
    }
    return 0;
}
