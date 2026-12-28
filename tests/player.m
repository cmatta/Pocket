#import <AVFoundation/AVFoundation.h>
#include <assert.h>

AVPlayer *PocketPlayer(void);
void PocketPlayerLoad(AVPlayerItem *item);
int32_t pocket_player_open(const uint8_t *path, size_t length);
void pocket_player_stop(void);
void pocket_player_play(void);
void pocket_player_pause(void);
void pocket_player_seek(uint64_t ms);
void pocket_player_volume(uint64_t percent, int32_t mute);
uint64_t pocket_player_elapsed(void);
uint64_t pocket_player_duration(void);
int32_t pocket_player_state(void);

#ifdef POCKET_PLAYER_TEST
AVPlayer *PocketTestFailedPlayer;
#endif

static void waitForState(int32_t expected) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8];
    while (pocket_player_state() != expected && deadline.timeIntervalSinceNow > 0) {
        @autoreleasepool {
            [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
    }
    NSCAssert(pocket_player_state() == expected, @"Expected %d; got %d at %llu ms",
              expected, pocket_player_state(), pocket_player_elapsed());
}

static void checkGain(AVPlayer *player, float expected) {
    AVPlayerItem *item = player.currentItem;
    AVAudioMixInputParameters *input = item.audioMix.inputParameters.firstObject;
    assert(input && input.trackID == item.tracks.firstObject.assetTrack.trackID);
    float value = 0;
    assert([input getVolumeRampForTime:kCMTimeZero startVolume:&value endVolume:NULL timeRange:NULL]);
    assert(value == expected && player.volume == 1);
}

// Measure the actual mix independently of the output device. This fixture
// is only read offline; never attach it to a playing transport.
static void measureMix(NSURL *url) {
    uint8_t pcm[44 + 32000] =
        "RIFF\x24\x7d\0\0WAVEfmt \x10\0\0\0\x01\0\x01\0"
        "\x40\x1f\0\0\x80\x3e\0\0\x02\0\x10\0data\0\x7d\0\0";
    for (size_t i = 45; i < sizeof pcm; i += 2) pcm[i] = 32;
    assert([[NSData dataWithBytes:pcm length:sizeof pcm] writeToURL:url atomically:YES]);
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
    pocket_player_volume(25, 1);
    PocketPlayerLoad(item);
    waitForState(3);
    for (int percent = 25; percent <= 100; percent += 25) {
        pocket_player_volume(percent, 1);
        AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:item.asset error:nil];
        NSDictionary *format = @{AVFormatIDKey:@(kAudioFormatLinearPCM), AVLinearPCMBitDepthKey:@16,
            AVLinearPCMIsFloatKey:@NO, AVLinearPCMIsBigEndianKey:@NO};
        AVAssetReaderAudioMixOutput *output = [[AVAssetReaderAudioMixOutput alloc]
            initWithAudioTracks:@[item.tracks.firstObject.assetTrack] audioSettings:format];
        output.audioMix = item.audioMix;
        [reader addOutput:output];
        assert([reader startReading]);
        CMSampleBufferRef buffer = [output copyNextSampleBuffer];
        assert(buffer);
        int16_t sample = 0;
        CMBlockBufferRef data = CMSampleBufferGetDataBuffer(buffer);
        assert(CMBlockBufferCopyDataBytes(data, 128, sizeof sample, &sample) == 0);
        assert(abs(sample - 8192 * percent / 100) <= 2);
        CFRelease(buffer);
        [reader cancelReading];
    }
    pocket_player_stop();
}

static void exercise(NSURL *url) {
    // Two seconds of silent mono PCM, 8000 samples/s, 16 bits/sample.
    static const uint8_t wav[44 + 32000] =
        "RIFF\x24\x7d\0\0WAVEfmt \x10\0\0\0\x01\0\x01\0"
        "\x40\x1f\0\0\x80\x3e\0\0\x02\0\x10\0data\0\x7d\0\0";
    assert([[NSData dataWithBytes:wav length:sizeof wav] writeToURL:url atomically:YES]);
    const uint8_t *path = (const uint8_t *)url.fileSystemRepresentation;
    size_t length = strlen((const char *)path);
    AVPlayer *player = PocketPlayer();
    assert(player.volume == 1.0f && !player.muted);
    pocket_player_volume(37, 1);
    assert(player.volume == 0.37f && player.muted);
    pocket_player_play();
    pocket_player_seek(100);
    assert(!pocket_player_open(NULL, 0));
    assert(!pocket_player_open(path, length + 1));
    assert(!pocket_player_open(path, length - 1));
    assert(pocket_player_state() == 0);

    assert(pocket_player_open(path, length));
    pocket_player_play();
    pocket_player_pause();
    waitForState(3);
    checkGain(player, 0.37f);
    assert(pocket_player_duration() == 2000);
    AVPlayerItem *first = player.currentItem;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center postNotificationName:AVPlayerItemDidPlayToEndTimeNotification object:first];
    pocket_player_seek(1800);
    pocket_player_seek(500);
    [center postNotificationName:AVPlayerItemDidPlayToEndTimeNotification object:first];
    assert(pocket_player_state() == 1);
    waitForState(3);
    assert(pocket_player_elapsed() == 500);
    pocket_player_play();
    waitForState(2);
    pocket_player_volume(37, 0);
    checkGain(player, 0.37f);
    assert(!player.muted);
    pocket_player_volume(10, 0);
    checkGain(player, 0.10f);
    pocket_player_volume(100, 0);
    assert(!player.currentItem.audioMix && player.volume == 1 && !player.muted);
    pocket_player_volume(61, 1);
    [player pause]; // Unexpected stop cannot advance the queue.
    waitForState(3);

    pocket_player_seek(1200);
    [center postNotificationName:AVPlayerItemFailedToPlayToEndTimeNotification object:first];
    PocketPlayerLoad([AVPlayerItem playerItemWithURL:url]);
    assert(PocketPlayer() == player && player.currentItem != first);
    assert(player.muted);
    [center postNotificationName:AVPlayerItemDidPlayToEndTimeNotification object:first];
    pocket_player_seek(250); // Seek before asynchronous preparation finishes.
    waitForState(3);
    checkGain(player, 0.61f);
    assert(pocket_player_elapsed() == 250);
    pocket_player_seek(1500);
    pocket_player_play();
    waitForState(4);
    pocket_player_seek(0);
    waitForState(3);
    pocket_player_play();
    waitForState(2);
    pocket_player_pause();
    waitForState(3);
    [center postNotificationName:AVPlayerItemFailedToPlayToEndTimeNotification object:player.currentItem];
    waitForState(5);
    pocket_player_stop();
    assert(!player.currentItem);

    assert([[@"invalid" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:url atomically:YES]);
    assert(pocket_player_open(path, length));
    waitForState(5);
    assert(player.currentItem.status == AVPlayerItemStatusFailed && player.status != AVPlayerStatusFailed);
    assert([[NSData dataWithBytes:wav length:sizeof wav] writeToURL:url atomically:YES]);
    assert(pocket_player_open(path, length));
    assert(PocketPlayer() == player);
    waitForState(3);

#ifdef POCKET_PLAYER_TEST
    // Simulate a terminal transport failure without touching an output route.
    for (int stopFirst = 0; stopFirst <= 1; ++stopFirst) {
        AVPlayerItem *oldItem = player.currentItem;
        PocketTestFailedPlayer = player;
        assert(PocketPlayer() == player && pocket_player_state() == 5);
        assert(!pocket_player_open(NULL, 0));
        assert(PocketPlayer() == player && pocket_player_state() == 5);
        if (stopFirst) {
            pocket_player_stop();
            assert(PocketPlayer() == player && !player.currentItem && pocket_player_state() == 0);
        }
        PocketPlayerLoad([AVPlayerItem playerItemWithURL:url]);
        assert(PocketPlayer() != player && !player.currentItem);
        player = PocketPlayer();
        assert(player.muted);
        assert(player.actionAtItemEnd == AVPlayerActionAtItemEndPause);
        assert(player.automaticallyWaitsToMinimizeStalling);
        [center postNotificationName:AVPlayerItemFailedToPlayToEndTimeNotification object:oldItem];
        waitForState(3);
        checkGain(player, 0.61f);
        assert(PocketPlayer() == player && pocket_player_duration() == 2000);
    }
    PocketTestFailedPlayer = nil;
#endif
    pocket_player_stop();
    assert(PocketPlayer() == player && !player.currentItem && pocket_player_state() == 0);
    assert(!pocket_player_elapsed() && !pocket_player_duration());
}

int main(void) {
    @autoreleasepool {
        NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSUUID.UUID.UUIDString stringByAppendingString:@" silence.wav"]]];
        @try {
            exercise(url);
            measureMix(url);
        } @finally {
            pocket_player_stop();
            [NSFileManager.defaultManager removeItemAtURL:url error:nil];
        }
    }
    return 0;
}
