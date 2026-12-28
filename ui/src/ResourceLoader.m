#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <fcntl.h>
#include <unistd.h>

void PocketPlayerLoad(AVPlayerItem *item);

// Progressive files contain only verified, complete 128 KiB blocks (except
// the final short block). Never infer availability from a sparse file's size.
static const uint64_t blockSize = 131072;
static dispatch_queue_t fileQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.cmatta.Pocket.audio", DISPATCH_QUEUE_SERIAL_WITH_AUTORELEASE_POOL);
    });
    return queue;
}

@interface PocketAudioFile : NSObject <AVAssetResourceLoaderDelegate>
@property int fd;
@property uint64_t total;
@property NSString *type;
@property NSMutableIndexSet *blocks;
@property NSMutableArray<AVAssetResourceLoadingRequest *> *requests;
@property BOOL closed, scheduled;
- (void)deliver;
@end

static NSMutableDictionary<NSNumber *, PocketAudioFile *> *files;
static PocketAudioFile *attachedFile; // main thread only

@implementation PocketAudioFile
- (void)dealloc { if (_fd >= 0) close(_fd); }

- (void)deliver {
    if (_closed) return;
    // Revisit all consumers, including the new seek when an older read
    // still waits on a hole. Yield between chunks to admit cancellation.
    BOOL more = NO;
    for (AVAssetResourceLoadingRequest *request in _requests.copy) {
        AVAssetResourceLoadingDataRequest *data = request.dataRequest;
        if (request.cancelled || request.finished) {
            [_requests removeObjectIdenticalTo:request];
            continue;
        }
        uint64_t offset = data.currentOffset, start = data.requestedOffset;
        uint64_t end = data.requestsAllDataToEndOfResource ? _total :
            start + MIN((uint64_t)data.requestedLength, _total - start);
        if (offset < end) {
            if (![_blocks containsIndex:offset / blockSize]) continue;
            NSUInteger size = MIN(end - offset, blockSize - offset % blockSize);
            NSMutableData *bytes = [NSMutableData dataWithLength:size];
            if (pread(_fd, bytes.mutableBytes, size, offset) != (ssize_t)size) {
                [_requests removeObjectIdenticalTo:request];
                [request finishLoadingWithError:[NSError errorWithDomain:NSPOSIXErrorDomain code:EIO userInfo:nil]];
                continue;
            }
            [data respondWithData:bytes];
            if (offset + size < end) { more = YES; continue; }
        }
        [_requests removeObjectIdenticalTo:request];
        [request finishLoading];
    }
    if (more && !_scheduled) {
        _scheduled = YES;
        dispatch_async(fileQueue(), ^{ self.scheduled = NO; [self deliver]; });
    }
}

- (BOOL)resourceLoader:(AVAssetResourceLoader *)loader
 shouldWaitForLoadingOfRequestedResource:(AVAssetResourceLoadingRequest *)request {
    if (_closed || _requests.count >= 8 || request.cancelled || request.finished) return NO;
    AVAssetResourceLoadingContentInformationRequest *info = request.contentInformationRequest;
    info.contentType = _type;
    info.contentLength = (int64_t)_total;
    info.byteRangeAccessSupported = YES;
    AVAssetResourceLoadingDataRequest *data = request.dataRequest;
    if (!data) {
        if (!info) return NO;
        [request finishLoading];
        return YES;
    }
    if (data.requestedOffset < 0 || data.currentOffset < data.requestedOffset ||
        (uint64_t)data.currentOffset > _total || (!data.requestsAllDataToEndOfResource &&
        data.currentOffset - data.requestedOffset > data.requestedLength)) return NO;
    [_requests addObject:request];
    [self deliver];
    return YES;
}

- (void)resourceLoader:(AVAssetResourceLoader *)loader didCancelLoadingRequest:(AVAssetResourceLoadingRequest *)request {
    [_requests removeObjectIdenticalTo:request];
}
@end

int32_t pocket_file_begin(uint64_t key, uint64_t total) {
    if (!key || !total || total > INT64_MAX) return 0;
    @autoreleasepool {
        char path[PATH_MAX];
        NSString *name = [NSTemporaryDirectory() stringByAppendingPathComponent:@"Pocket-audio.XXXXXXXX"];
        if (![name getFileSystemRepresentation:path maxLength:sizeof path]) return 0;
        int fd = mkostemp(path, O_CLOEXEC);
        if (fd < 0) return 0;
        if (unlink(path)) { close(fd); return 0; }
        PocketAudioFile *file = [PocketAudioFile new];
        file.fd = fd;
        file.total = total;
        file.blocks = [NSMutableIndexSet indexSet];
        file.requests = [NSMutableArray array];
        __block BOOL added = NO;
        dispatch_sync(fileQueue(), ^{
            if (!files) files = [NSMutableDictionary dictionary];
            if (!files[@(key)] && files.count < 2) { files[@(key)] = file; added = YES; }
        });
        return added;
    }
}

void pocket_file_end(uint64_t key) {
    dispatch_sync(fileQueue(), ^{ @autoreleasepool {
        PocketAudioFile *file = files[@(key)];
        file.closed = YES;
        [files removeObjectForKey:@(key)];
        for (AVAssetResourceLoadingRequest *request in file.requests)
            if (!request.cancelled && !request.finished)
                [request finishLoadingWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]];
        [file.requests removeAllObjects];
    } });
}

uint64_t pocket_file_demand(uint64_t key) {
    __block uint64_t offset = UINT64_MAX;
    dispatch_sync(fileQueue(), ^{ @autoreleasepool {
        PocketAudioFile *file = files[@(key)];
        for (AVAssetResourceLoadingRequest *request in file.requests.reverseObjectEnumerator) {
            if (request.cancelled || request.finished) continue;
            uint64_t block = request.dataRequest.currentOffset / blockSize;
            if (![file.blocks containsIndex:block]) { offset = block * blockSize; break; }
        }
    } });
    return offset;
}

uint64_t pocket_file_gap(uint64_t key, uint64_t start) {
    __block uint64_t offset = UINT64_MAX;
    dispatch_sync(fileQueue(), ^{ @autoreleasepool {
        PocketAudioFile *file = files[@(key)];
        if (!file) return;
        uint64_t block = start / blockSize;
        while ([file.blocks containsIndex:block]) ++block;
        offset = MIN(block * blockSize, file.total);
    } });
    return offset;
}

int32_t pocket_file_put(uint64_t key, uint64_t offset, const uint8_t *bytes, size_t length) {
    __block BOOL ok = NO;
    dispatch_sync(fileQueue(), ^{ @autoreleasepool {
        PocketAudioFile *file = files[@(key)];
        if (!bytes || offset >= file.total || offset % blockSize ||
            length != MIN(blockSize, file.total - offset)) return;
        if (pwrite(file.fd, bytes, length, offset) != (ssize_t)length) return;
        [file.blocks addIndex:offset / blockSize];
        [file deliver];
        ok = YES;
    } });
    return ok;
}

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
    if (!NSThread.isMainThread || (!current && !attachedFile)) return;
    attachedFile = nil;
    discardLoader();
    PocketPlayerLoad(nil);
}

static int32_t openResource(uint64_t generation, const uint8_t *extension, size_t length, uint64_t total, BOOL cached) {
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
    if (cached) {
        __block PocketAudioFile *file;
        dispatch_sync(fileQueue(), ^{ file = files[@(generation)]; });
        if (!file || file.total != total || file.type) return 0;
        file.type = type;
        [asset.resourceLoader setDelegate:file queue:fileQueue()];
        AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
        item.preferredForwardBufferDuration = 30;
        discardLoader();
        attachedFile = file;
        PocketPlayerLoad(item);
        return 1;
    }
    attachedFile = nil;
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
        return openResource(generation, extension, length, total, NO);
    }
}

int32_t pocket_file_open(uint64_t key, const uint8_t *extension, size_t length, uint64_t total) {
    @autoreleasepool { return openResource(key, extension, length, total, YES); }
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
