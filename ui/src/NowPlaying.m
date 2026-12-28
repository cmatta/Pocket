#import <MediaPlayer/MediaPlayer.h>
#include <math.h>

#ifdef POCKET_NOW_TEST
static MPNowPlayingInfoCenter *infoCenter(void);
static MPRemoteCommandCenter *commandCenter(void);
#else
static MPNowPlayingInfoCenter *infoCenter(void) { return MPNowPlayingInfoCenter.defaultCenter; }
static MPRemoteCommandCenter *commandCenter(void) { return MPRemoteCommandCenter.sharedCommandCenter; }
#endif

enum { Play = 1, Pause, Toggle, Previous, Next, Seek };
enum { Playing = 1, CanPrevious = 2, CanNext = 4, CanSeek = 8 };
enum { Capacity = 32 };
typedef struct { uint64_t command, position; } PocketNowEvent;

// Each registration captures its own inbox. Retired handlers can never write
// into a replacement, even if Blood reuses a generation after clearing.
@interface PocketNowInbox : NSObject {
@public
    BOOL active;
    uint64_t flags, duration;
    unsigned head, count;
    PocketNowEvent events[Capacity];
}
@end
@implementation PocketNowInbox
@end

// Only callbacks may run off the main thread. Keep the handoff bounded even
// while AppKit is busy, and never call MediaPlayer under the inbox lock.
static BOOL available(unsigned command, uint64_t flags) {
    switch (command) {
        case Previous: return (flags & CanPrevious) != 0;
        case Next: return (flags & CanNext) != 0;
        case Seek: return (flags & CanSeek) != 0;
        default: return YES;
    }
}

static MPRemoteCommandHandlerStatus enqueue(PocketNowInbox *box, unsigned command,
                                            MPRemoteCommandEvent *event) {
    uint64_t position = 0;
    if (command == Seek) {
        if (![event respondsToSelector:@selector(positionTime)])
            return MPRemoteCommandHandlerStatusCommandFailed;
        double ms = ((MPChangePlaybackPositionCommandEvent *)event).positionTime * 1000;
        if (!isfinite(ms) || ms < 0 || ms >= 0x1p64)
            return MPRemoteCommandHandlerStatusCommandFailed;
        position = (uint64_t)round(ms);
    }
    @synchronized (box) {
        if (!box->active) return MPRemoteCommandHandlerStatusNoActionableNowPlayingItem;
        if (!available(command, box->flags) || box->count == Capacity)
            return MPRemoteCommandHandlerStatusCommandFailed;
        if (box->duration && position > box->duration) position = box->duration;
        unsigned tail = (box->head + box->count) % Capacity;
        box->events[tail] = (PocketNowEvent){command, position};
        box->count++;
        return MPRemoteCommandHandlerStatusSuccess;
    }
}

static PocketNowInbox *inbox;
static uint64_t currentGeneration;
static NSArray<MPRemoteCommand *> *commands;
static id targets[Seek];
static BOOL originalEnabled[Seek];
static NSDictionary *published;

static PocketNowEvent front(BOOL pop) {
    if (!inbox) return (PocketNowEvent){0};
    @synchronized (inbox) {
        if (!inbox->count) return (PocketNowEvent){0};
        PocketNowEvent event = inbox->events[inbox->head];
        if (pop) {
            inbox->head = (inbox->head + 1) % Capacity;
            inbox->count--;
        }
        return event;
    }
}

uint64_t pocket_now_command(void) { return front(NO).command; }
uint64_t pocket_now_position(void) { return front(NO).position; }
void pocket_now_pop(void) { front(YES); }

static void detach(BOOL restore) {
    @synchronized (inbox) { inbox->active = NO; }
    inbox = nil;
    for (unsigned i = 0; i < commands.count; i++) {
        if (targets[i]) [commands[i] removeTarget:targets[i]];
        targets[i] = nil;
        if (restore) commands[i].enabled = originalEnabled[i];
    }
    if (restore) commands = nil;
}

void pocket_now_clear(void) {
    if (!inbox) return;
    detach(YES);
    currentGeneration = 0;
    MPNowPlayingInfoCenter *center = infoCenter();
    if ([published isEqualToDictionary:center.nowPlayingInfo]) {
        center.playbackState = MPNowPlayingPlaybackStateStopped;
        center.nowPlayingInfo = nil;
    }
    published = nil;
}

static NSString *text(const uint8_t *bytes, size_t length) {
    if (!bytes || !length) return nil;
    return [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
}

// Main-thread ABI. Blood supplies display strings and authoritative snapshots
// on item, timeline or capability changes. MediaPlayer extrapolates elapsed time.
void pocket_now_update(uint64_t generation, const uint8_t *title, size_t titleLen,
                       const uint8_t *artist, size_t artistLen,
                       const uint8_t *album, size_t albumLen,
                       uint64_t elapsedMs, uint64_t totalMs, uint64_t flags) {
    if (!generation) return;
#ifndef POCKET_NOW_TEST
    if (!currentGeneration) {
        NSArray *args = NSProcessInfo.processInfo.arguments;
        if ([args containsObject:@"--headless-render"] || [args containsObject:@"--headless-daemon"]) return;
    }
#endif
    if (generation != currentGeneration) {
        if (inbox) detach(NO);
        if (!commands) {
            MPRemoteCommandCenter *center = commandCenter();
            commands = @[center.playCommand, center.pauseCommand, center.togglePlayPauseCommand,
                         center.previousTrackCommand, center.nextTrackCommand,
                         center.changePlaybackPositionCommand];
            for (unsigned i = 0; i < commands.count; i++)
                originalEnabled[i] = commands[i].enabled;
        }
        currentGeneration = generation;
        inbox = [PocketNowInbox new];
    }
    @synchronized (inbox) {
        inbox->flags = flags;
        inbox->duration = totalMs;
        inbox->active = YES;
    }
    PocketNowInbox *box = inbox;
    for (unsigned i = 0; i < commands.count; i++) {
        unsigned command = i + 1;
        MPRemoteCommand *remote = commands[i];
        if (!targets[i]) {
            targets[i] = [remote addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
                return enqueue(box, command, event);
            }];
        }
        BOOL enabled = available(command, flags);
        if (remote.enabled != enabled) remote.enabled = enabled;
    }

    BOOL playing = (flags & Playing) != 0;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = text(title, titleLen);
    info[MPMediaItemPropertyArtist] = text(artist, artistLen);
    info[MPMediaItemPropertyAlbumTitle] = text(album, albumLen);
    if (totalMs) {
        info[MPMediaItemPropertyPlaybackDuration] = @(totalMs / 1000.0);
        elapsedMs = MIN(elapsedMs, totalMs);
    }
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(elapsedMs / 1000.0);
    info[MPNowPlayingInfoPropertyPlaybackRate] = @(playing ? 1.0 : 0.0);
    MPNowPlayingInfoCenter *center = infoCenter();
    published = [info copy];
    center.nowPlayingInfo = published;
    center.playbackState = playing ? MPNowPlayingPlaybackStatePlaying : MPNowPlayingPlaybackStatePaused;
}
