#import <AVFoundation/AVFoundation.h>
#include <assert.h>

int32_t pocket_resource_open(uint64_t, const uint8_t *, size_t, uint64_t);
void pocket_resource_close(void);
uint64_t pocket_resource_kind(void);
uint64_t pocket_resource_generation(void);
uint64_t pocket_resource_seq(void);
uint64_t pocket_resource_offset(void);
uint64_t pocket_resource_length(void);
void pocket_resource_pop(void);
int32_t pocket_resource_supply(uint64_t, uint64_t, uint64_t, const uint8_t *, size_t);
int32_t pocket_file_begin(uint64_t, uint64_t);
void pocket_file_end(uint64_t);
uint64_t pocket_file_gap(uint64_t, uint64_t);
uint64_t pocket_file_demand(uint64_t);
int32_t pocket_file_open(uint64_t, const uint8_t *, size_t, uint64_t);
int32_t pocket_file_put(uint64_t, uint64_t, const uint8_t *, size_t);

static AVPlayerItem *loaded;
static AVPlayer *player;

void PocketPlayerLoad(AVPlayerItem *item) {
    assert(NSThread.isMainThread);
    loaded = item;
    [player replaceCurrentItemWithPlayerItem:item];
}

// 256 seconds of silent 16-bit mono PCM at 8192 Hz.
static const uint8_t wav[44 + 4194304] =
    "RIFF\x24\x00\x40\x00WAVEfmt \x10\0\0\0\x01\0\x01\0"
    "\x00\x20\0\0\x00\x40\0\0\x02\0\x10\0data\0\0\x40\0";
static const uint8_t ext[] = "WAV";

// AVFoundation creates its own requests. Exercise the delegate with controlled
// stand-ins before attaching a real player so cancellation timing is repeatable.
@interface RangeRequest : NSObject
@property (weak) NSData *lastChunk;
@property (getter=isCancelled) BOOL cancelled;
@property (getter=isFinished) BOOL finished;
@property BOOL infoOnly, byteRangeAccessSupported, requestsAllDataToEndOfResource;
@property NSString *contentType;
@property int64_t contentLength, requestedOffset, currentOffset;
@property NSInteger requestedLength;
@property NSError *error;
@end

@implementation RangeRequest
- (id)contentInformationRequest { return self; }
- (id)dataRequest { return _infoOnly ? nil : self; }
- (void)finishLoading {
    assert(!_finished && !_cancelled);
    _finished = YES;
}
- (void)finishLoadingWithError:(NSError *)error {
    _error = error;
    [self finishLoading];
}
- (void)respondWithData:(NSData *)data {
    assert(!_finished && !_cancelled && data.length && data.length <= 131072);
    assert((uint64_t)_currentOffset <= sizeof wav - data.length);
    assert(!memcmp(wav + _currentOffset, data.bytes, data.length));
    _lastChunk = data;
    _currentOffset += data.length;
}
@end

static BOOL enqueue(AVAssetResourceLoader *loader, RangeRequest *r) {
    return [loader.delegate resourceLoader:loader shouldWaitForLoadingOfRequestedResource:(id)r];
}

static void cancel(AVAssetResourceLoader *loader, RangeRequest *r) {
    r.cancelled = YES;
    [loader.delegate resourceLoader:loader didCancelLoadingRequest:(id)r];
}

static uint64_t last;
static uint64_t takeRead(uint64_t generation) {
    assert(pocket_resource_kind() == 1 && pocket_resource_generation() == generation);
    uint64_t seq = pocket_resource_seq(), length = pocket_resource_length();
    assert(seq > last && length && length <= 131072 && pocket_resource_offset() <= sizeof wav - length);
    last = seq;
    pocket_resource_pop();
    assert(!pocket_resource_kind() && !pocket_resource_seq());
    return seq;
}

static void exerciseDelegate(void) {
    assert(!pocket_resource_open(1, NULL, 3, sizeof wav));
    assert(!pocket_resource_open(0, ext, 3, sizeof wav));
    assert(!pocket_resource_open(1, ext, 3, 0));
    assert(!pocket_resource_open(1, ext, 3, UINT64_MAX));
    assert(!pocket_resource_open(1, ext, sizeof ext, sizeof wav));
    assert(pocket_resource_open(1, ext, 3, sizeof wav));
    AVURLAsset *asset = (AVURLAsset *)loaded.asset;
    assert([asset.URL.scheme isEqual:@"pocket-audio"] && [asset.URL.pathExtension isEqual:@"wav"]);
    assert(!asset.URL.query && !asset.URL.user && !asset.URL.password);
    AVAssetResourceLoader *loader = asset.resourceLoader;
    assert(loader.delegateQueue == dispatch_get_main_queue());
    RangeRequest *info = [RangeRequest new];
    info.infoOnly = YES;
    assert(enqueue(loader, info) && info.finished && !info.error && info.contentType.length);
    assert(info.contentLength == sizeof wav && info.byteRangeAccessSupported && !pocket_resource_kind());
    RangeRequest *bad = [RangeRequest new];
    bad.requestedOffset = -1;
    assert(enqueue(loader, bad) && bad.error && !pocket_resource_kind());
    bad = [RangeRequest new];
    bad.currentOffset = 3;
    bad.requestedLength = 2;
    assert(enqueue(loader, bad) && bad.error && !pocket_resource_kind());
    RangeRequest *range = [RangeRequest new];
    range.requestedLength = 131073;
    assert(enqueue(loader, range) && pocket_resource_length() == 131072);
    uint64_t seq = takeRead(1);
    assert(pocket_resource_supply(2, seq, 0, wav, 131072) == 0);
    assert(pocket_resource_supply(1, seq + 1, 0, wav, 131072) == 0);
    assert(pocket_resource_supply(1, seq, UINT64_MAX, wav, 131072) == -1);
    assert(pocket_resource_supply(1, seq, 0, NULL, 131072) == -1);
    assert(pocket_resource_supply(1, seq, 0, wav, 131071) == -1);
    assert(pocket_resource_supply(1, seq, 0, wav, SIZE_MAX) == -1);
    assert(pocket_resource_supply(1, seq, 0, wav, 131072) == 1);
    // Blood supplies bytes outside the host's per-poll autorelease pool.
    // This stand-in consumes synchronously and keeps only a weak reference.
    assert(range.currentOffset == 131072 && !range.lastChunk);
    assert(pocket_resource_offset() == 131072 && pocket_resource_length() == 1);
    seq = takeRead(1);
    assert(pocket_resource_supply(1, seq, 131072, wav + 131072, 1) == 1);
    assert(range.finished && !range.error && !pocket_resource_kind());

    RangeRequest *head = [RangeRequest new], *tail = [RangeRequest new];
    head.requestsAllDataToEndOfResource = YES;
    tail.requestedOffset = tail.currentOffset = sizeof wav - 2;
    tail.requestedLength = NSIntegerMax;
    assert(enqueue(loader, head) && enqueue(loader, tail));
    for (int i = 0; i < 6; ++i) assert(enqueue(loader, [RangeRequest new]));
    assert(!enqueue(loader, [RangeRequest new]));
    seq = takeRead(1);
    cancel(loader, head);
    assert(pocket_resource_kind() == 2 && pocket_resource_seq() == seq);
    assert(!pocket_resource_supply(1, seq, 0, wav, 131072));
    pocket_resource_pop();
    assert(pocket_resource_offset() == sizeof wav - 2 && pocket_resource_length() == 2);
    cancel(loader, tail); // Unsent read disappears without a cancellation.
    assert(!pocket_resource_kind());
    RangeRequest *closing = [RangeRequest new];
    closing.requestedLength = 2;
    assert(enqueue(loader, closing));
    seq = takeRead(1);
    pocket_resource_close();
    pocket_resource_close();
    assert(!loaded && closing.error.code == NSURLErrorCancelled);
    assert(pocket_resource_kind() == 2 && pocket_resource_seq() == seq);
    assert(!pocket_resource_supply(1, seq, 0, wav, 2));
    pocket_resource_pop();
    assert(!pocket_resource_kind());
}

static void waitUntil(BOOL (^done)(void), uint64_t generation) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
    while (!done()) @autoreleasepool {
        assert(deadline.timeIntervalSinceNow > 0 && loaded.status != AVPlayerItemStatusFailed);
        if (pocket_resource_kind() == 2) {
            pocket_resource_pop();
        } else if (pocket_resource_kind() == 1) {
            uint64_t offset = pocket_resource_offset(), length = pocket_resource_length();
            uint64_t seq = takeRead(generation);
            // AVFoundation can mark a pending read cancelled during a seek
            // before its delegate callback reaches the main queue.
            int32_t result = pocket_resource_supply(generation, seq, offset, wav + offset, length);
            if (result != 1) {
                assert(result == 0 && pocket_resource_kind() == 2);
                assert(pocket_resource_generation() == generation && pocket_resource_seq() == seq);
                pocket_resource_pop();
            }
            assert(!pocket_resource_supply(generation, seq, offset, wav + offset, length));
        }
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    }
}

static void exerciseFile(void) {
    assert(pocket_file_begin(11, sizeof wav));
    assert(!pocket_file_begin(11, sizeof wav));
    assert(pocket_file_begin(12, sizeof wav));
    assert(!pocket_file_begin(13, sizeof wav));
    assert(!pocket_file_open(11, ext, 3, sizeof wav - 1));
    assert(pocket_file_open(11, ext, 3, sizeof wav));
    AVAssetResourceLoader *loader = ((AVURLAsset *)loaded.asset).resourceLoader;
    assert(loader.delegateQueue && loader.delegateQueue != dispatch_get_main_queue());
    RangeRequest *front = [RangeRequest new], *tail = [RangeRequest new];
    front.requestedLength = 131073;
    tail.requestedOffset = tail.currentOffset = sizeof wav - 44;
    tail.requestsAllDataToEndOfResource = YES;
    dispatch_sync(loader.delegateQueue, ^{
        assert(enqueue(loader, front) && enqueue(loader, tail));
    });
    assert(pocket_file_demand(11) == sizeof wav - 44);
    assert(!pocket_file_put(11, 1, wav, 131072));
    assert(!pocket_file_put(11, 0, wav, 131071));
    assert(pocket_file_put(11, sizeof wav - 44, wav + sizeof wav - 44, 44));
    assert(tail.finished && !front.finished && front.currentOffset == 0);
    assert(pocket_file_gap(11, 0) == 0 && pocket_file_demand(11) == 0);
    // Block this main thread until production and consumption both finish.
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        assert(pocket_file_put(11, 0, wav, 131072));
        assert(pocket_file_put(11, 131072, wav+131072, 131072));
        dispatch_async(loader.delegateQueue, ^{
            assert(front.finished && !front.error && front.currentOffset == 131073);
            dispatch_semaphore_signal(done);
        });
    });
    assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)));
    assert(pocket_file_gap(11, 0) == 262144 && pocket_file_gap(12, 0) == 0);
    RangeRequest *back = [RangeRequest new], *hole = [RangeRequest new];
    back.requestedLength = 44;
    hole.requestedOffset = hole.currentOffset = 300000;
    hole.requestedLength = 50;
    dispatch_sync(loader.delegateQueue, ^{
        assert(enqueue(loader, back) && back.finished && !back.error);
        assert(enqueue(loader, hole) && !hole.finished);
    });
    pocket_resource_close();
    pocket_file_end(11);
    assert(hole.error.code == NSURLErrorCancelled);
    assert(!pocket_file_put(11, 262144, wav+262144, 131072));
    pocket_file_end(12);
}

static void exercisePlayer(void) {
    player = [AVPlayer new];
    player.muted = YES;
    player.automaticallyWaitsToMinimizeStalling = NO;
    assert(pocket_resource_open(2, ext, 3, sizeof wav));
    waitUntil(^BOOL{ return pocket_resource_kind() == 1; }, 2);
    AVPlayerItem *first = loaded;
    uint64_t seq = takeRead(2);
    assert(!pocket_resource_open(3, (const uint8_t *)"xyz", 3, sizeof wav) && first == loaded);
    assert(pocket_resource_open(3, ext, 3, sizeof wav) && first != loaded);
    assert(pocket_resource_kind() == 2 && pocket_resource_generation() == 2 && pocket_resource_seq() == seq);
    assert(!pocket_resource_supply(2, seq, 0, wav, 2));
    pocket_resource_pop();
    waitUntil(^BOOL{ return loaded.status == AVPlayerItemStatusReadyToPlay; }, 3);
    assert(CMTimeGetSeconds(loaded.duration) == 256);
    __block BOOL sought = NO;
    [player seekToTime:CMTimeMake(230, 1) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
        completionHandler:^(BOOL finished) { sought = finished; }];
    waitUntil(^BOOL{ return sought; }, 3);
    assert(fabs(CMTimeGetSeconds(player.currentTime) - 230) < 0.1);
    pocket_resource_close();
    assert(!player.currentItem && !pocket_resource_kind());
}

int main(void) {
    @autoreleasepool {
        exerciseDelegate();
        exerciseFile();
        exercisePlayer();
    }
    return 0;
}
