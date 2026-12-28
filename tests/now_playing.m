// Compile this file alone with -Iui/src. The real center accessors are excluded.
#define POCKET_NOW_TEST 1
#include "NowPlaying.m"
#include <assert.h>

typedef MPRemoteCommandHandlerStatus (^Handler)(MPRemoteCommandEvent *);

@interface FakeCommand : NSObject
@property (getter=isEnabled) BOOL enabled;
@property (copy) Handler handler;
@property id token;
@property unsigned installs, removals;
@end
@implementation FakeCommand
- (id)addTargetWithHandler:(Handler)handler {
    assert(NSThread.isMainThread && !_token);
    self.handler = handler;
    _installs++;
    return _token = [NSObject new];
}
- (void)removeTarget:(id)target {
    // A nil removal would unregister unrelated targets.
    assert(NSThread.isMainThread && target && target == _token);
    _removals++;
    _token = nil;
    _handler = nil;
}
@end

@interface FakeCenter : NSObject
@property (copy) NSDictionary *nowPlayingInfo;
@property MPNowPlayingPlaybackState playbackState;
@property FakeCommand *playCommand, *pauseCommand, *togglePlayPauseCommand;
@property FakeCommand *previousTrackCommand, *nextTrackCommand, *changePlaybackPositionCommand;
@end
@implementation FakeCenter
@end

@interface FakeSeek : NSObject
@property double positionTime;
@end
@implementation FakeSeek
@end

static FakeCenter *fake;
static FakeCenter *makeCenter(void) {
    FakeCenter *center = [FakeCenter new];
    center.playCommand = [FakeCommand new];
    center.pauseCommand = [FakeCommand new];
    center.togglePlayPauseCommand = [FakeCommand new];
    center.previousTrackCommand = [FakeCommand new];
    center.nextTrackCommand = [FakeCommand new];
    center.changePlaybackPositionCommand = [FakeCommand new];
    return center;
}
static MPNowPlayingInfoCenter *infoCenter(void) {
    if (!fake) fake = makeCenter();
    return (id)fake;
}
static MPRemoteCommandCenter *commandCenter(void) { return (id)infoCenter(); }

static MPRemoteCommandHandlerStatus seek(double seconds) {
    FakeSeek *event = [FakeSeek new];
    event.positionTime = seconds;
    return fake.changePlaybackPositionCommand.handler((id)event);
}

static void update(uint64_t generation, uint64_t flags) {
    const uint8_t title[] = "Café extra";
    pocket_now_update(generation, title, 5, (const uint8_t *)"Band", 4,
                      (const uint8_t *)"Record", 6, 1234, 10456, flags);
}

static void consume(uint64_t command, uint64_t position) {
    assert(pocket_now_command() == command);
    assert(pocket_now_position() == position);
    assert(pocket_now_command() == command);
    pocket_now_pop();
}

#ifdef POCKET_TEST_DESKTOP
int32_t pocket_test_remote_burst(void) {
    if (!fake.pauseCommand.handler || !fake.playCommand.handler) return 0;
    return fake.pauseCommand.handler(nil) == MPRemoteCommandHandlerStatusSuccess &&
           fake.playCommand.handler(nil) == MPRemoteCommandHandlerStatusSuccess;
}

// Drive the same handler that MediaPlayer calls, after the Blood desktop
// has published the current track to our isolated fake center.
int32_t pocket_test_remote_pause(void) {
    if (![fake.nowPlayingInfo[MPMediaItemPropertyTitle] length] ||
        fake.playbackState != MPNowPlayingPlaybackStatePlaying || !fake.pauseCommand.handler) return 0;
    return fake.pauseCommand.handler(nil) == MPRemoteCommandHandlerStatusSuccess;
}
#else
int main(void) {
    @autoreleasepool {
        fake = makeCenter();
        fake.nextTrackCommand.enabled = YES;
        NSArray<FakeCommand *> *all = @[fake.playCommand, fake.pauseCommand,
            fake.togglePlayPauseCommand, fake.previousTrackCommand,
            fake.nextTrackCommand, fake.changePlaybackPositionCommand];
        NSDictionary *foreign = @{@"other": @1};
        fake.nowPlayingInfo = foreign;
        update(0, 15);
        pocket_now_clear();
        assert(fake.nowPlayingInfo == foreign && !fake.playCommand.installs);
        consume(0, 0);

        update(17, 15);
        NSDictionary *expected = @{
            MPMediaItemPropertyTitle: @"Café", MPMediaItemPropertyArtist: @"Band",
            MPMediaItemPropertyAlbumTitle: @"Record", MPMediaItemPropertyPlaybackDuration: @10.456,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: @1.234,
            MPNowPlayingInfoPropertyPlaybackRate: @1
        };
        assert([fake.nowPlayingInfo isEqual:expected]);
        assert(fake.playbackState == MPNowPlayingPlaybackStatePlaying);
        for (FakeCommand *command in all) assert(command.enabled && command.installs == 1);
        for (unsigned i = 0; i < 5; i++)
            assert(all[i].handler(nil) == MPRemoteCommandHandlerStatusSuccess);
        assert(seek(3.4567) == MPRemoteCommandHandlerStatusSuccess);
        assert(seek(50) == MPRemoteCommandHandlerStatusSuccess);
        assert(seek(-1) && seek(NAN) && seek(INFINITY) && seek(1e100));
        assert(fake.changePlaybackPositionCommand.handler(nil));
        update(17, 15);
        for (unsigned i = 1; i <= 5; i++) consume(i, 0);
        consume(6, 3457);
        consume(6, 10456);
        consume(0, 0);

        update(17, 2);
        assert(fake.playbackState == MPNowPlayingPlaybackStatePaused);
        assert([fake.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] isEqual:@0]);
        assert(fake.previousTrackCommand.enabled && !fake.nextTrackCommand.enabled);
        assert(!fake.changePlaybackPositionCommand.enabled && seek(1) && fake.nextTrackCommand.handler(nil));
        update(17, 4);
        assert(!fake.previousTrackCommand.enabled && fake.nextTrackCommand.enabled);
        assert(fake.previousTrackCommand.handler(nil));
        for (FakeCommand *command in all) assert(command.installs == 1);

        Handler stale = fake.playCommand.handler;
        assert(!stale(nil));
        update(18, 15);
        assert(stale(nil));
        consume(0, 0);
        Handler current = fake.togglePlayPauseCommand.handler;
        dispatch_apply(256, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t i) {
            (void)i;
            assert(stale(nil));
            current(nil);
        });
        assert(fake.pauseCommand.handler(nil));
        for (unsigned i = 0; i < 16; i++) consume(3, 0);
        for (unsigned i = 0; i < 16; i++) assert(!seek(i / 1000.0));
        for (unsigned i = 0; i < 16; i++) consume(3, 0);
        for (unsigned i = 0; i < 16; i++) consume(6, i);
        consume(0, 0);

        pocket_now_update(18, (const uint8_t *)"\xff", 1, NULL, 0, NULL, 0, 7000, 0, 0);
        assert(fake.nowPlayingInfo.count == 2);
        assert([fake.nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] isEqual:@7]);
        pocket_now_update(18, NULL, 0, NULL, 0, NULL, 0, 7000, 5000, 0);
        assert([fake.nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] isEqual:@5]);
        assert(!current(nil));
        pocket_now_clear();
        pocket_now_clear();
        assert(!fake.nowPlayingInfo && fake.playbackState == MPNowPlayingPlaybackStateStopped);
        for (FakeCommand *command in all) {
            assert(!command.handler && command.removals == 2);
            assert(command.enabled == (command == fake.nextTrackCommand));
        }
        consume(0, 0);
        update(18, 15);
        assert(current(nil));
        consume(0, 0);
        fake.nowPlayingInfo = foreign;
        pocket_now_clear();
        assert(fake.nowPlayingInfo == foreign && fake.playbackState == MPNowPlayingPlaybackStatePlaying);
        assert(current(nil));
    }
    return 0;
}
#endif
