#import <AVFoundation/AVFoundation.h>
#include <sys/stat.h>

// Main-thread adapter. The route picker keeps its binding across item changes.
static AVPlayer *player;
static id endObserver, failureObserver;
static uint64_t loadID, timelineID;
static BOOL seeking, ended, failed;
static float gain = 1.0f;
static BOOL muted;

static BOOL playerFailed(void) {
#ifdef POCKET_PLAYER_TEST
    extern AVPlayer *PocketTestFailedPlayer;
    if (player && player == PocketTestFailedPlayer) return YES;
#endif
    return player.status == AVPlayerStatusFailed;
}

AVPlayer *PocketPlayer(void) {
    if (!player) {
        player = [AVPlayer new];
        player.volume = gain;
        player.muted = muted;
        player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
    }
    return player;
}

void pocket_player_volume(uint64_t percent, int32_t mute) {
    gain = MIN(percent, 100) / 100.0f;
    muted = mute != 0;
    player.volume = gain;
    player.muted = muted;
}

static uint64_t milliseconds(CMTime time) {
    if (!CMTIME_IS_NUMERIC(time) || time.value <= 0) return 0;
    CMTime ms = CMTimeConvertScale(time, 1000, kCMTimeRoundingMethod_Default);
    return CMTIME_IS_NUMERIC(ms) ? (uint64_t)ms.value : 0;
}

uint64_t pocket_player_elapsed(void) {
    return player.currentItem ? milliseconds(player.currentTime) : 0;
}

uint64_t pocket_player_duration(void) {
    return player.currentItem ? milliseconds(player.currentItem.duration) : 0;
}

int32_t pocket_player_state(void) {
    AVPlayerItem *item = player.currentItem;
    if (!item) return 0;
    if (failed || item.status == AVPlayerItemStatusFailed || playerFailed()) return 5;
    if (seeking || item.status == AVPlayerItemStatusUnknown) return 1;
    if (ended) return 4;
    switch (player.timeControlStatus) {
        case AVPlayerTimeControlStatusPlaying: return 2;
        case AVPlayerTimeControlStatusPaused: return 3;
        default: return 1;
    }
}

// AVFoundation can post on any thread. Avoid a turn of the run loop where
// Blood sees a pause despite an end notification already delivered on main.
static void onMain(dispatch_block_t block) {
    if (NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

// A seek invalidates even an end already enqueued for this same item.
static void resetTimeline(AVPlayerItem *item) {
    uint64_t timeline = ++timelineID;
    ended = NO;
    seeking = NO;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    if (endObserver) [center removeObserver:endObserver];
    endObserver = nil;
    if (!item) return;
    endObserver = [center addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
        object:item queue:nil usingBlock:^(NSNotification *note) {
            onMain(^{
                if (timeline != timelineID || note.object != player.currentItem) return;
                ended = YES;
            });
        }];
}

void PocketPlayerLoad(AVPlayerItem *item) {
    uint64_t load = ++loadID;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    if (failureObserver) [center removeObserver:failureObserver];
    failureObserver = nil;
    failed = NO;
    [player pause];
    [player.currentItem cancelPendingSeeks];
    resetTimeline(item);
    if (item) {
        // Only a failed AVPlayer is terminal. Keep it observable through
        // picker updates and stop; recover when the next item arrives.
        if (playerFailed()) {
            [player replaceCurrentItemWithPlayerItem:nil];
            player = nil;
        }
        failureObserver = [center addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification
            object:item queue:nil usingBlock:^(NSNotification *note) {
                onMain(^{
                    if (load == loadID && note.object == player.currentItem) failed = YES;
                });
            }];
        PocketPlayer();
        // Let AVPlayer wait for data after a seek. Disabling automatic waiting
        // makes a cold range miss indistinguishable from an external pause.
        player.automaticallyWaitsToMinimizeStalling = YES;
    }
    [player replaceCurrentItemWithPlayerItem:item];
}

void pocket_player_stop(void) {
    PocketPlayerLoad(nil);
}

int32_t pocket_player_open(const uint8_t *path, size_t length) {
    if (!path || !length || length >= PATH_MAX || memchr(path, 0, length)) return 0;
    NSString *name = [[NSString alloc] initWithBytes:path length:length encoding:NSUTF8StringEncoding];
    if (!name) return 0;
    struct stat info;
    if (stat(name.fileSystemRepresentation, &info) || !S_ISREG(info.st_mode) || !info.st_size) return 0;
    @autoreleasepool {
        PocketPlayerLoad([AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:name isDirectory:NO]]);
    }
    return 1;
}

void pocket_player_play(void) {
    if (player.currentItem) [player play];
}

void pocket_player_pause(void) {
    [player pause];
}

void pocket_player_seek(uint64_t ms) {
    AVPlayerItem *item = player.currentItem;
    if (!item) return;
    CMTime target = CMTimeMake((int64_t)MIN(ms, (uint64_t)INT64_MAX), 1000);
    CMTime duration = item.duration;
    if (CMTIME_IS_NUMERIC(duration)) target = CMTimeMinimum(target, duration);
    resetTimeline(item);
    seeking = YES;
    uint64_t timeline = timelineID;
    [player seekToTime:target toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
        completionHandler:^(BOOL finished) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (timeline != timelineID) return;
                seeking = NO;
                // An end from before the seek can arrive while it is in flight.
                if (ended && (!finished || !CMTIME_IS_NUMERIC(item.duration) ||
                              CMTimeCompare(player.currentTime, item.duration) < 0)) ended = NO;
            });
        }];
}
