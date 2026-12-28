#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

void PocketPlayerLoad(AVPlayerItem *item);

// Main thread only. The first queued request owns the read. Popping a read
// commits it to the worker; a cancellation must be popped before another
// read can be issued, even across close/open. This bounds events to one.
enum { Idle, Read, Cancel, Sent };
typedef struct {
    uint64_t kind, generation, seq, offset, length;
} ResourceEvent;
static ResourceEvent event;
static uint64_t lastSequence;

@interface PocketResourceLoader : NSObject <AVAssetResourceLoaderDelegate>
@property uint64_t generation, total;
@property NSString *type;
@property NSMutableArray<AVAssetResourceLoadingRequest *> *requests;
- (void)pump;
@end

static PocketResourceLoader *current;

static void retireRead(void) {
    if (event.kind == Sent) event.kind = Cancel;
    else if (event.kind == Read) event = (ResourceEvent){0};
}

static void failRequest(AVAssetResourceLoadingRequest *request, NSInteger code) {
    if (!request.cancelled && !request.finished)
        [request finishLoadingWithError:[NSError errorWithDomain:NSURLErrorDomain code:code userInfo:nil]];
}

@implementation PocketResourceLoader
- (void)pump {
    while (self == current && _requests.count) {
        AVAssetResourceLoadingRequest *request = _requests.firstObject;
        if (request.cancelled || request.finished) {
            retireRead();
            [_requests removeObjectAtIndex:0];
            continue;
        }
        if (event.kind != Idle) return;
        AVAssetResourceLoadingDataRequest *data = request.dataRequest;
        int64_t start = data.requestedOffset, offset = data.currentOffset;
        BOOL all = data.requestsAllDataToEndOfResource;
        if (start < 0 || offset < start || (uint64_t)offset > _total ||
            (!all && offset - start > data.requestedLength) || lastSequence == UINT64_MAX) {
            [_requests removeObjectAtIndex:0];
            failRequest(request, NSURLErrorBadServerResponse);
            continue;
        }
        uint64_t end = all ? _total : start + MIN((uint64_t)data.requestedLength, _total - start);
        if ((uint64_t)offset >= end) {
            [_requests removeObjectAtIndex:0];
            [request finishLoading];
            continue;
        }
        event = (ResourceEvent){Read, _generation, ++lastSequence, offset, MIN(end - offset, 131072ULL)};
        return;
    }
}

- (BOOL)resourceLoader:(AVAssetResourceLoader *)loader
 shouldWaitForLoadingOfRequestedResource:(AVAssetResourceLoadingRequest *)request {
    if (self != current || request.cancelled || request.finished) return NO;
    AVAssetResourceLoadingContentInformationRequest *info = request.contentInformationRequest;
    info.contentType = _type;
    info.contentLength = (int64_t)_total;
    info.byteRangeAccessSupported = YES;
    if (!request.dataRequest) {
        if (!info) return NO;
        [request finishLoading];
        return YES;
    }
    if (_requests.count >= 8) return NO;
    [_requests addObject:request];
    [self pump];
    return YES;
}

- (void)resourceLoader:(AVAssetResourceLoader *)loader didCancelLoadingRequest:(AVAssetResourceLoadingRequest *)request {
    if (self != current) return;
    NSUInteger index = [_requests indexOfObjectIdenticalTo:request];
    if (index == NSNotFound) return;
    if (!index) retireRead();
    [_requests removeObjectAtIndex:index];
    [self pump];
}
@end

static void discardLoader(void) {
    PocketResourceLoader *old = current;
    current = nil;
    retireRead();
    for (AVAssetResourceLoadingRequest *request in old.requests)
        failRequest(request, NSURLErrorCancelled);
    [old.requests removeAllObjects];
}

void pocket_resource_close(void) {
    if (!NSThread.isMainThread || !current) return;
    discardLoader();
    PocketPlayerLoad(nil);
}

static int32_t openResource(uint64_t generation, const uint8_t *extension, size_t length, uint64_t total) {
    if (!NSThread.isMainThread || !generation || !total || total > INT64_MAX ||
        !extension || length < 3 || length > 4) return 0;
    NSString *ext = [[NSString alloc] initWithBytes:extension length:length encoding:NSASCIIStringEncoding];
    ext = ext.lowercaseString;
    if (!ext || ![@[@"mp3", @"flac", @"m4a", @"aac", @"wav", @"aiff", @"aif", @"mp4"] containsObject:ext])
        return 0;
    NSString *type = [UTType typeWithFilenameExtension:ext].identifier;
    if (!type) return 0;
    NSString *name = [NSString stringWithFormat:@"pocket-audio://track/%@.%@", NSUUID.UUID.UUIDString, ext];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL URLWithString:name] options:nil];
    PocketResourceLoader *delegate = [PocketResourceLoader new];
    delegate.generation = generation;
    delegate.total = total;
    delegate.type = type;
    delegate.requests = [NSMutableArray array];
    [asset.resourceLoader setDelegate:delegate queue:dispatch_get_main_queue()];
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
    item.preferredForwardBufferDuration = 4;
    discardLoader();
    current = delegate;
    PocketPlayerLoad(item);
    return 1;
}

int32_t pocket_resource_open(uint64_t generation, const uint8_t *extension, size_t length, uint64_t total) {
    @autoreleasepool {
        return openResource(generation, extension, length, total);
    }
}

static ResourceEvent pending(void) {
    if (!NSThread.isMainThread || event.kind == Sent) return (ResourceEvent){0};
    return event;
}

uint64_t pocket_resource_kind(void) { return pending().kind; }
uint64_t pocket_resource_generation(void) { return pending().generation; }
uint64_t pocket_resource_seq(void) { return pending().seq; }
uint64_t pocket_resource_offset(void) { return pending().offset; }
uint64_t pocket_resource_length(void) { return pending().length; }

void pocket_resource_pop(void) {
    if (!NSThread.isMainThread) return;
    if (event.kind == Read) event.kind = Sent;
    else if (event.kind == Cancel) {
        event = (ResourceEvent){0};
        [current pump];
    }
}

int32_t pocket_resource_supply(uint64_t generation, uint64_t seq, uint64_t offset,
                               const uint8_t *bytes, size_t length) {
    if (!NSThread.isMainThread) return -1;
    if (event.kind != Sent || generation != event.generation || seq != event.seq) return 0;
    AVAssetResourceLoadingRequest *request = current.requests.firstObject;
    if (request.cancelled || request.finished) {
        [current pump];
        return 0;
    }
    if (!bytes || offset != event.offset || length != event.length ||
        (uint64_t)request.dataRequest.currentOffset != offset) return -1;
    event = (ResourceEvent){0};
    // The Blood event loop calls this after AppKit's poll pool has drained.
    // AVFoundation can retain its own buffer, but our copy must not live
    // until the outer application pool drains.
    @autoreleasepool {
        [request.dataRequest respondWithData:[NSData dataWithBytes:bytes length:length]];
        [current pump];
    }
    return 1;
}
