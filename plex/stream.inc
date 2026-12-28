// The desktop requests bounded ranges via resource. The legacy stream command
// still owns a child AVPlayer. Neither player sees a Plex token.
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static BOOL playableExtension(NSString *ext) {
    return [@[@"mp3",@"flac",@"m4a",@"aac",@"wav",@"aiff",@"aif",@"mp4"] containsObject:ext];
}

// One verified child owns the selected origin and validators for the lifetime
// of an asset. Only the main queue changes its active read or publishes bytes.
@interface PlaybackResource : NSObject
@property NSString *url, *ext, *playbackID, *etag, *modified, *validator;
@property uint64_t total, sequence;
@property AudioAttempt *active;
@property NSURLSessionTask *task;
@property dispatch_source_t timer;
@end
static PlaybackResource *resource;

static void resourceFallback(void) {
    output(@{@"data":@{@"stream":@"fallback"}});
    _exit(0);
}

@implementation PlaybackResource
- (void)discard {
    _active = nil;
    [_task cancel];
    _task = nil;
    if (_timer) dispatch_source_cancel(_timer);
    _timer = nil;
}
- (void)failRead:(NSInteger)status {
    [self discard];
    BOOL denied = status == 401 || status == 403;
    if (!_sequence) {
        // Probe failures precede ready, so no read can supersede them.
        if (denied) requestFailed(status);
        resourceFallback();
    }
    // The broker may have accepted a drop while this event was in flight.
    // Stay alive for the next read until the broker retires this child.
    output(@{@"stream":@"failed", @"seq":@(_sequence), @"status":@(denied ? status : 0)});
}
- (void)fetch:(uint64_t)offset width:(uint64_t)width retries:(int)left {
    uint64_t current = readGeneration(LOCK_SH);
    flock(sessionFD, LOCK_UN);
    check(current == generation, @"Session changed. Restart the worker.");
    AudioAttempt *a = [AudioAttempt new];
    _active = a;
    a.resource = YES;
    a.streaming = YES;
    a.playbackID = _playbackID;
    a.total = _total;
    a.offset = offset;
    a.width = width;
    a.range = [NSString stringWithFormat:@"bytes=%llu-%llu", offset, offset + width - 1];
    a.validator = _validator;
    a.etag = _etag;
    a.modified = _modified;
    // A server sending a trickle of bytes can defeat an idle timeout.
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, 8*NSEC_PER_SEC), DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(_timer, ^{
        if (self.active == a) [self failRead:0];
    });
    dispatch_resume(_timer);
    _task = startTransfer(_url, state[@"server"][@"token"], @"GET", NO, 8, a, ^(NSData *bytes, NSInteger status) {
        dispatch_async(dispatch_get_main_queue(), ^{ @autoreleasepool {
            if (self.active != a) return; // dropped, including mock transfers without tasks
            self.task = nil;
            dispatch_source_cancel(self.timer);
            self.timer = nil;
            if (left && (status == 0 || status == -2 || status >= 500)) {
                int delay = left == 2 ? 250 : 750;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay*NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    @autoreleasepool { if (self.active == a) [self fetch:offset width:width retries:left-1]; }
                });
                return;
            }
            self.active = nil;
            if (status != 206 || bytes.length != width || a.received != width ||
                a.total < 2 || a.total > INT64_MAX || (self.total && a.total != self.total)) {
                [self failRead:status];
                return;
            }
            if (!self.total) {
                self.total = a.total;
                self.etag = a.etag;
                self.modified = a.modified;
                BOOL strong = a.etag && matches(a.etag, @"\\A\"[!#-~]*\"\\z");
                BOOL date = a.modified && matches(a.modified,
                    @"\\A[A-Z][a-z]{2}, [0-9]{2} [A-Z][a-z]{2} [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT\\z");
                self.validator = strong ? a.etag : date ? a.modified : nil;
                output(@{@"stream":@"ready", @"ext":self.ext, @"total":@(self.total)});
                return;
            }
            output(@{@"stream":@"bytes", @"seq":@(self.sequence), @"offset":@(offset),
                     @"length":@(width), @"bytes":[bytes base64EncodedStringWithOptions:0]});
        }});
    });
}
@end

// Internal ASCII controls fit in one atomic pipe write. Zero length means drop.
static void resourceControl(uint64_t seq, uint64_t offset, uint64_t length) {
    if (!length) {
        if (seq == resource.sequence) [resource discard];
        return;
    }
    check(resource && !resource.active && seq > resource.sequence && length <= resourceLimit &&
          offset < resource.total && length <= resource.total-offset, @"Invalid playback range.");
    resource.sequence = seq;
    [resource fetch:offset width:length retries:2];
}

static void resourceTrack(NSDictionary *part) {
    NSString *path = part[@"key"];
    NSString *ext = path.pathExtension.lowercaseString;
    if (!playableExtension(ext)) resourceFallback();
    resource = [PlaybackResource new];
    resource.ext = ext;
    resource.playbackID = NSUUID.UUID.UUIDString;
    // Match stream/listen exactly. Only sync downloads use ?stripTags=0.
    resource.url = [state[@"server"][@"url"] stringByAppendingString:path];
    [resource fetch:0 width:2 retries:2];
    dispatch_main();
}

@interface PartLoader : NSObject <AVAssetResourceLoaderDelegate>
@property NSString *url, *type, *validator, *playbackID;
@property uint64_t total;
@property NSMapTable<AVAssetResourceLoadingRequest *, NSURLSessionTask *> *tasks;
@end

@implementation PartLoader
- (void)load:(AVAssetResourceLoadingRequest *)request width:(uint64_t)width retries:(int)left {
    if (request.cancelled || request.finished) return;
    AVAssetResourceLoadingDataRequest *data = request.dataRequest;
    BOOL probe = !_total;
    uint64_t start = data.currentOffset;
    if (_total) {
        AVAssetResourceLoadingContentInformationRequest *info = request.contentInformationRequest;
        info.contentType = _type;
        info.contentLength = _total;
        info.byteRangeAccessSupported = YES;
        uint64_t end = data.requestsAllDataToEndOfResource ? _total :
            MIN(_total, (uint64_t)data.requestedOffset + data.requestedLength);
        if (!data || start >= end) { [request finishLoading]; return; }
        width = MIN(width, end-start);
    } else {
        width = 2; // Discover the current size rather than relying on the scanner's Part.size.
        start = 0;
    }
    AudioAttempt *a = [AudioAttempt new];
    a.streaming = YES;
    a.playbackID = _playbackID;
    a.total = _total;
    a.offset = start;
    a.width = width;
    a.range = [NSString stringWithFormat:@"bytes=%llu-%llu", start, start+width-1];
    a.validator = _validator;
    NSURLSessionTask *task = startTransfer(_url, state[@"server"][@"token"], @"GET", NO, 8, a,
        ^(NSData *bytes, NSInteger status) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.tasks removeObjectForKey:request];
            if (request.cancelled || request.finished) return;
            NSString *tag = [a.etag hasPrefix:@"\""] ? a.etag : a.modified;
            if (status != 206 || !bytes.length || bytes.length != a.received ||
                (self.total && self.total != a.total) ||
                (self.validator && ![self.validator isEqual:tag])) {
                if (left && (status <= 0 || status >= 500)) {
                    int delay = status >= 500 ? (left == 2 ? 250 : 750) : 0;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay*NSEC_PER_MSEC),
                        dispatch_get_main_queue(), ^{
                            [self load:request width:MAX(16384, width/2) retries:left-1];
                        });
                    return;
                }
                [request finishLoadingWithError:[NSError errorWithDomain:NSURLErrorDomain
                    code:NSURLErrorCannotDecodeContentData userInfo:nil]];
                return;
            }
            if (!self.total) { self.total = a.total; self.validator = tag; }
            if (!probe && data) [data respondWithData:bytes];
            [self load:request width:131072 retries:2];
        });
    });
    if (task) [_tasks setObject:task forKey:request];
}
- (BOOL)resourceLoader:(AVAssetResourceLoader *)loader
 shouldWaitForLoadingOfRequestedResource:(AVAssetResourceLoadingRequest *)request {
    [self load:request width:131072 retries:2];
    return YES;
}
- (void)resourceLoader:(AVAssetResourceLoader *)loader didCancelLoadingRequest:(AVAssetResourceLoadingRequest *)request {
    [[_tasks objectForKey:request] cancel];
    [_tasks removeObjectForKey:request];
}
@end

static AVPlayer *streamPlayer;
static PartLoader *streamLoader;
static BOOL wantsPlayback;
static double lastProgress;
static void streamControl(int play, long long ms) {
    wantsPlayback = play != 0;
    lastProgress = plex_route_now();
    if (ms >= 0) [streamPlayer seekToTime:CMTimeMake(ms,1000) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    if (play) [streamPlayer play]; else [streamPlayer pause];
}
static void streamFinish(NSString *event) {
    output(@{@"data":@{@"stream":event}});
    _exit(0);
}
static void streamTrack(NSDictionary *part) {
    NSString *path = part[@"key"];
    NSString *ext = path.pathExtension.lowercaseString;
    if (!playableExtension(ext))
        streamFinish(@"fallback");
    streamLoader = [PartLoader new];
    streamLoader.playbackID = NSUUID.UUID.UUIDString;
    streamLoader.type = [UTType typeWithFilenameExtension:ext].identifier;
    streamLoader.url = [state[@"server"][@"url"] stringByAppendingString:path];
    streamLoader.tasks = [NSMapTable strongToStrongObjectsMapTable];
    NSURL *url = [NSURL URLWithString:[@"pocket-audio://track/file." stringByAppendingString:ext]];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    [asset.resourceLoader setDelegate:streamLoader queue:dispatch_get_main_queue()];
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
    item.preferredForwardBufferDuration = 4;
    streamPlayer = [AVPlayer playerWithPlayerItem:item];
    streamPlayer.automaticallyWaitsToMinimizeStalling = NO;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:AVPlayerItemDidPlayToEndTimeNotification object:item
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { (void)n; streamFinish(@"ended"); }];
    [center addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification object:item
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { (void)n; streamFinish(@"fallback"); }];
    double start = plex_route_now();
    double previous = -1;
    while (true) @autoreleasepool {
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        double duration = CMTimeGetSeconds(item.duration);
        if (item.status == AVPlayerItemStatusFailed) streamFinish(@"fallback");
        if (item.status != AVPlayerItemStatusReadyToPlay || !isfinite(duration) || duration <= 0) {
            if (plex_route_now()-start > 12) streamFinish(@"fallback");
            continue;
        }
        double elapsed = CMTimeGetSeconds(item.currentTime);
        if (isfinite(elapsed) && elapsed != previous) {
            previous = elapsed;
            lastProgress = plex_route_now();
        }
        if (wantsPlayback && plex_route_now()-lastProgress > 15) streamFinish(@"fallback");
        output(@{@"stream":@"clock", @"elapsed":@(isfinite(elapsed) ? (long long)(MAX(0,elapsed)*1000) : 0),
                 @"total":@((long long)(duration*1000))});
    }
}
