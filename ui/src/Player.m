#import <AVFoundation/AVFoundation.h>
#import <os/log.h>
#include <sys/stat.h>

// Main-thread adapter. The route picker keeps its binding across item changes.
static AVPlayer *player;
static id endObserver, failureObserver, stallObserver;
static uint64_t loadID, timelineID;
static BOOL seeking, ended, failed;
static float gain = 1.0f;
static BOOL muted;
static BOOL awaitingMix, playAfterMix;
static BOOL stalled, playRequested;

// Only fixed event labels and session-local request numbers go to Console.
void pocket_player_event(uint64_t event, uint64_t request) {
    static const char *const labels[] = {"UI selection", "remote selection", "item ended",
        "playback interrupted", "playback failed", "stream stalled"};
    if (event < sizeof labels / sizeof labels[0])
        os_log(OS_LOG_DEFAULT, "Pocket playback: %{public}s request=%{public}llu", labels[event], request);
}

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

// Some AirPlay routes honor mute but bypass AVPlayer's output gain. Scale
// the item's audio before routing, exactly once for local and remote outputs.
static void applyGain(void) {
    AVPlayerItem *item = player.currentItem;
    awaitingMix = item && gain < 1 && item.status == AVPlayerItemStatusUnknown;
    if (muted || awaitingMix) player.muted = YES;
    if (gain < 1 && item.status == AVPlayerItemStatusReadyToPlay) {
        NSMutableArray *inputs = [NSMutableArray array];
        for (AVPlayerItemTrack *track in item.tracks) {
            AVAssetTrack *audio = track.assetTrack;
            if (![audio.mediaType isEqual:AVMediaTypeAudio]) continue;
            AVMutableAudioMixInputParameters *input =
                [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:audio];
            [input setVolume:gain atTime:kCMTimeZero];
            [inputs addObject:input];
        }
        if (inputs.count) {
            AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
            mix.inputParameters = inputs;
            item.audioMix = mix;
        }
    } else if (item.audioMix) {
        item.audioMix = nil;
    }
    player.volume = item.audioMix ? 1.0f : gain;
    player.muted = muted || awaitingMix;
    if (playAfterMix && !awaitingMix) {
        playAfterMix = NO;
        [player play];
    }
}

void pocket_player_volume(uint64_t percent, int32_t mute) {
    gain = MIN(percent, 100) / 100.0f;
    muted = mute != 0;
    applyGain();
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
    if (awaitingMix && item.status == AVPlayerItemStatusReadyToPlay) applyGain();
    if (seeking || item.status == AVPlayerItemStatusUnknown) return 1;
    if (ended) return 4;
    if (stalled && playRequested) {
        if (item.playbackBufferEmpty) return 1;
        stalled = NO;
        if (player.timeControlStatus == AVPlayerTimeControlStatusPaused) {
            [player play];
            return 1;
        }
    }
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
    stalled = NO;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    if (endObserver) [center removeObserver:endObserver];
    if (stallObserver) [center removeObserver:stallObserver];
    stallObserver = nil;
    endObserver = nil;
    if (!item) return;
    stallObserver = [center addObserverForName:AVPlayerItemPlaybackStalledNotification
        object:item queue:nil usingBlock:^(NSNotification *note) {
            onMain(^{
                if (timeline == timelineID && note.object == player.currentItem &&
                    playRequested && !player.automaticallyWaitsToMinimizeStalling) stalled = YES;
            });
        }];
    endObserver = [center addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
        object:item queue:nil usingBlock:^(NSNotification *note) {
            onMain(^{
                if (timeline != timelineID || note.object != player.currentItem) return;
                ended = YES;
            });
        }];
}

void PocketPlayerLoad(AVPlayerItem *item) {
    playRequested = NO;
    playAfterMix = NO;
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
        // AVFoundation's network predictions don't see client-supplied bytes.
        // Only a confirmed stall permits automatic resumption after a pause.
        AVURLAsset *asset = [item.asset isKindOfClass:AVURLAsset.class] ? (AVURLAsset *)item.asset : nil;
        player.automaticallyWaitsToMinimizeStalling = ![asset.URL.scheme isEqual:@"pocket-audio"];
    }
    [player replaceCurrentItemWithPlayerItem:item];
    applyGain();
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
    playRequested = player.currentItem != nil;
    // Don't lose the first samples while the new track IDs become available.
    if (awaitingMix) playAfterMix = YES;
    else if (player.currentItem) [player play];
}

void pocket_player_pause(void) {
    playRequested = NO;
    stalled = NO;
    playAfterMix = NO;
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
