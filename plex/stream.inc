// One AVPlayer per isolated playback child. Only offsets, controls and
// clock events traverse the pipes. AVFoundation never sees a Plex token.
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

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
    if (![@[@"mp3",@"flac",@"m4a",@"aac",@"wav",@"aiff",@"aif",@"mp4"] containsObject:ext])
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
