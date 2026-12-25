#import "Media.h"
#import <AVFoundation/AVFoundation.h>

#import "pocket.h"
typedef pocket_Playback Playback;

static NSImage *Symbol(NSString *name, CGFloat size) {
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    return [image imageWithSymbolConfiguration:
            [NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightMedium]];
}

// Keep downloaded originals and conversion outputs alive only while in use.
@interface MediaFiles : NSObject
@property (readonly) NSString *directory;
@end

@implementation MediaFiles
- (instancetype)init {
    if ((self = [super init])) {
        _directory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        if (![NSFileManager.defaultManager createDirectoryAtPath:_directory
            withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:nil])
            return nil;
    }
    return self;
}
- (void)dealloc {
    if (_directory) [NSFileManager.defaultManager removeItemAtPath:_directory error:nil];
}
@end

static AVAudioPlayer *LoadTrack(NSDictionary *track, MediaFiles *files, NSOperation *operation,
                                NSError **error) {
    NSString *dir = files.directory;
    NSString *source = [dir stringByAppendingPathComponent:@"original"];
    PocketTool(@"plex", @[@"audio", track[@"id"], source], nil, error);
    if (*error || operation.cancelled) return nil;
    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:
                             [NSURL fileURLWithPath:source] error:nil];
    if ([player prepareToPlay]) return player;

    NSMutableDictionary *metadata = track.mutableCopy;
    metadata[@"art"] = @"";
    NSString *json = [dir stringByAppendingPathComponent:@"track.json"];
    NSData *data = [NSJSONSerialization dataWithJSONObject:metadata options:0 error:error];
    if (![data writeToFile:json options:NSDataWritingAtomic error:error]) return nil;
    NSData *result = PocketTool(@"convert", @[source, json, dir], nil, error);
    if (*error || !result) return nil;
    id output = [NSJSONSerialization JSONObjectWithData:result options:0 error:error];
    NSString *path = [output isKindOfClass:NSDictionary.class] ? output[@"path"] : nil;
    if (![path isKindOfClass:NSString.class] || !path.length) return nil;
    player = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] error:error];
    return [player prepareToPlay] ? player : nil;
}

static NSData *FetchCover(NSString *key) {
    __attribute__((objc_precise_lifetime)) MediaFiles *files = [MediaFiles new];
    if (!files) return nil;
    NSString *dest = [files.directory stringByAppendingPathComponent:@"cover.jpg"];
    NSError *error = nil;
    PocketTool(@"plex", @[@"thumbnail", key, dest], nil, &error);
    if (error) return nil;
    NSData *data = [NSData dataWithContentsOfFile:dest];
    NSBitmapImageRep *original = data ? [NSBitmapImageRep imageRepWithData:data] : nil;
    if (!original) return nil;
    uint64_t size[2];
    if (!pocket_cover_size(original.pixelsWide, original.pixelsHigh, size, 2)) return data;
    NSInteger w = size[0], h = size[1];
    NSBitmapImageRep *thumb = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
        pixelsWide:w pixelsHigh:h bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
        isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    if (!thumb) return nil;
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:thumb];
    NSGraphicsContext.currentContext.imageInterpolation = NSImageInterpolationHigh;
    [original drawInRect:NSMakeRect(0, 0, w, h)];
    [NSGraphicsContext restoreGraphicsState];
    return [thumb representationUsingType:NSBitmapImageFileTypeJPEG
                              properties:@{NSImageCompressionFactor:@0.84}];
}

static NSString *ClockText(NSTimeInterval seconds, BOOL remaining) {
    uint8_t text[32] = {};
    pocket_media_clock((int64_t)seconds, remaining, text, sizeof text);
    return [NSString stringWithUTF8String:(const char *)text];
}

@interface Media () <AVAudioPlayerDelegate>
@end

@implementation Media {
    NSImageView *_art;
    NSTextField *_title, *_artist, *_elapsed, *_remaining;
    NSButton *_previous, *_play, *_next, *_shuffle;
    NSSlider *_progress;
    NSProgressIndicator *_spinner;
    AVAudioPlayer *_player;
    MediaFiles *_files;
    NSTimer *_timer;
    Playback _playback;
    NSOperationQueue *_audioQueue, *_coverQueue;
    dispatch_queue_t _disk;
    NSCache *_images;
    NSMapTable<NSImageView *, NSString *> *_keys;
    NSMutableDictionary<NSString *, NSHashTable<NSImageView *> *> *_pending;
}

- (NSTextField *)label:(CGFloat)size secondary:(BOOL)secondary {
    NSTextField *label = [NSTextField labelWithString:@""];
    label.font = [NSFont systemFontOfSize:size weight:secondary ? NSFontWeightRegular : NSFontWeightSemibold];
    label.textColor = secondary ? NSColor.secondaryLabelColor : NSColor.labelColor;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    [self addSubview:label];
    return label;
}

- (NSButton *)button:(NSString *)icon title:(NSString *)title size:(CGFloat)size {
    NSButton *button = [NSButton buttonWithImage:Symbol(icon, size) target:self action:@selector(clicked:)];
    button.bordered = NO;
    button.toolTip = title;
    button.accessibilityLabel = title;
    [self addSubview:button];
    return button;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.clipsToBounds = YES;
    _disk = dispatch_queue_create("pocket.thumbnails", DISPATCH_QUEUE_SERIAL);
    _coverQueue = [NSOperationQueue new];
    // Leave a slot in the four-job Plex worker for interactive navigation.
    _coverQueue.maxConcurrentOperationCount = 3;
    _coverQueue.qualityOfService = NSQualityOfServiceUtility;
    _audioQueue = [NSOperationQueue new];
    _audioQueue.maxConcurrentOperationCount = 2;
    _audioQueue.qualityOfService = NSQualityOfServiceUserInitiated;
    _images = [NSCache new];
    _images.totalCostLimit = 48 * 1024 * 1024;
    _images.countLimit = 160;
    _keys = [NSMapTable weakToStrongObjectsMapTable];
    _pending = [NSMutableDictionary dictionary];
    _art = [NSImageView new];
    _art.imageScaling = NSImageScaleProportionallyUpOrDown;
    _art.wantsLayer = YES;
    _art.layer.cornerRadius = 6;
    _art.layer.masksToBounds = YES;
    [self addSubview:_art];
    _title = [self label:13 secondary:NO];
    _artist = [self label:12 secondary:YES];
    _previous = [self button:@"backward.fill" title:@"Previous" size:17];
    _play = [self button:@"play.fill" title:@"Play" size:24];
    _next = [self button:@"forward.fill" title:@"Next" size:17];
    _shuffle = [self button:@"shuffle" title:@"Shuffle" size:15];
    _elapsed = [self label:11 secondary:YES];
    _remaining = [self label:11 secondary:YES];
    _elapsed.font = _remaining.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    _elapsed.alignment = NSTextAlignmentRight;
    _progress = [NSSlider sliderWithValue:0 minValue:0 maxValue:1 target:self action:@selector(seek:)];
    _progress.controlSize = NSControlSizeSmall;
    _progress.continuous = YES;
    _progress.accessibilityLabel = @"Playback position";
    [self addSubview:_progress];
    _spinner = [NSProgressIndicator new];
    _spinner.style = NSProgressIndicatorStyleSpinning;
    _spinner.controlSize = NSControlSizeSmall;
    _spinner.displayedWhenStopped = NO;
    [self addSubview:_spinner];
    [self stop];
    return self;
}

- (void)drawRect:(NSRect)dirty {
    [NSColor.windowBackgroundColor setFill];
    NSRectFill(NSIntersectionRect(dirty,self.bounds));
    [NSColor.separatorColor setFill];
    NSRectFill(NSMakeRect(0, NSHeight(self.bounds)-1, NSWidth(self.bounds), 1));
    [NSColor.quaternaryLabelColor setFill];
    [[NSBezierPath bezierPathWithRoundedRect:_art.frame xRadius:6 yRadius:6] fill];
}

- (void)layout {
    [super layout];
    CGFloat w = NSWidth(self.bounds), y = floor(NSMidY(self.bounds)), x = floor(w * .35);
    _art.frame = NSMakeRect(16, y-26, 52, 52);
    _title.frame = NSMakeRect(78, y+1, x-86, 18);
    _artist.frame = NSMakeRect(78, y-18, x-86, 17);
    _previous.frame = NSMakeRect(x, y-16, 32, 32);
    _play.frame = NSMakeRect(x+35, y-20, 40, 40);
    _next.frame = NSMakeRect(x+78, y-16, 32, 32);
    _elapsed.frame = NSMakeRect(x+110, y-8, 47, 16);
    _spinner.frame = NSMakeRect(x+133, y-8, 16, 16);
    _progress.frame = NSMakeRect(x+164, y-9, w-x-268, 18);
    _remaining.frame = NSMakeRect(w-97, y-8, 49, 16);
    _shuffle.frame = NSMakeRect(w-46, y-16, 32, 32);
}

- (void)cover:(NSString *)key into:(NSImageView *)view {
    [_keys removeObjectForKey:view];
    NSImage *cached = key.length ? [_images objectForKey:key] : nil;
    view.image = cached ?: Symbol(@"music.note", 22);
    if (cached) return;
    NSData *bytes = [key dataUsingEncoding:NSUTF8StringEncoding];
    if (!pocket_cover_remote(bytes.bytes, bytes.length)) return;
    [_keys setObject:key forKey:view];
    NSHashTable *waiting = _pending[key];
    if (waiting) {
        [waiting addObject:view];
        return;
    }
    waiting = [NSHashTable weakObjectsHashTable];
    [waiting addObject:view];
    _pending[key] = waiting;
    __weak Media *weakSelf = self;
    dispatch_queue_t disk = _disk;
    NSBlockOperation *job = [NSBlockOperation new];
    __weak NSOperation *weakJob = job;
    [job addExecutionBlock:^{
        NSOperation *operation = weakJob;
        NSString *dir = [PocketCache() stringByAppendingPathComponent:@"thumbnails"];
        uint8_t digest[65] = {};
        pocket_cover_key(bytes.bytes, bytes.length, digest, sizeof digest);
        if (blood_last_trap_code() || !digest[0]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                Media *owner = weakSelf;
                if (owner && owner->_pending[key] == waiting) [owner->_pending removeObjectForKey:key];
            });
            return;
        }
        NSString *name = [NSString stringWithUTF8String:(const char *)digest];
        NSString *path = [dir stringByAppendingPathComponent:name];
        __block NSData *data;
        dispatch_sync(disk, ^{ data = [NSData dataWithContentsOfFile:path]; });
        NSImage *image = data ? [[NSImage alloc] initWithData:data] : nil;
        if (!image && !operation.cancelled) {
            // The grid may have changed while this request was queued.
            // Check weak view registrations only on the AppKit thread.
            __block BOOL needed = NO;
            dispatch_sync(dispatch_get_main_queue(), ^{
                Media *owner = weakSelf;
                if (!owner || owner->_pending[key] != waiting) return;
                for (NSImageView *target in waiting) {
                    if ([[owner->_keys objectForKey:target] isEqual:key]) { needed = YES; break; }
                }
                if (!needed) [owner->_pending removeObjectForKey:key];
            });
            if (!needed || operation.cancelled) return;
            data = FetchCover(key);
            image = data ? [[NSImage alloc] initWithData:data] : nil;
            if (image) {
                dispatch_sync(disk, ^{
                    if (operation.cancelled) return;
                    NSData *folder = [dir dataUsingEncoding:NSUTF8StringEncoding];
                    NSData *leaf = [name dataUsingEncoding:NSUTF8StringEncoding];
                    pocket_cover_store(folder.bytes, folder.length, leaf.bytes, leaf.length,
                                       data.bytes, data.length);
                });
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            Media *owner = weakSelf;
            if (!owner || owner->_pending[key] != waiting) return;
            [owner->_pending removeObjectForKey:key];
            if (!image) return;
            [owner->_images setObject:image forKey:key cost:400 * 400 * 4];
            for (NSImageView *target in waiting)
                if ([[owner->_keys objectForKey:target] isEqual:key]) target.image = image;
        });
    }];
    [_coverQueue addOperation:job];
}

- (void)emit:(NSString *)name argument:(NSString *)arg {
    if (self.action) self.action(name, arg);
}

- (void)clicked:(NSButton *)sender {
    if (sender == _play) [self toggle];
    else if (sender == _shuffle) [self emit:@"shuffle" argument:@"0"];
    else [self emit:sender == _next ? @"next" : @"previous" argument:@"0"];
}

- (void)refresh {
    double time = _player.currentTime;
    _progress.doubleValue = time;
    _elapsed.stringValue = ClockText(time, NO);
    _remaining.stringValue = ClockText(_progress.maxValue - time, YES);
}

- (void)seek:(NSSlider *)sender {
    _player.currentTime = sender.doubleValue;
    [self refresh];
}

- (void)applyPlayback {
    BOOL playing = _playback.playing;
    _play.image = Symbol(playing ? @"pause.fill" : @"play.fill", 24);
    _play.accessibilityLabel = _play.toolTip = playing ? @"Pause" : @"Play";
    [_timer invalidate];
    _timer = nil;
    if (!playing) {
        [_player pause];
    } else if (_player) {
        if (![_player play]) {
            [self stop];
            [self emit:@"error" argument:@"Could not start audio playback."];
            return;
        }
        __weak Media *weakSelf = self;
        _timer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(__unused NSTimer *timer) {
            [weakSelf refresh];
        }];
    }
}

- (void)toggle {
    if (pocket_media_toggle(&_playback, _player != nil)) [self applyPlayback];
}

- (void)stop {
    pocket_media_stop(&_playback);
    [_audioQueue cancelAllOperations];
    _player.delegate = nil;
    [_player stop];
    _player = nil;
    _files = nil;
    _play.enabled = NO;
    [_spinner stopAnimation:nil];
    _elapsed.hidden = NO;
    [self applyPlayback];
    _title.stringValue = @"Not Playing";
    _artist.stringValue = @"";
    [self cover:@"" into:_art];
    _progress.enabled = NO;
    _progress.maxValue = 0;
    [self refresh];
}

- (void)play:(NSDictionary *)track {
    [self stop];
    NSData *identifier = [track[@"id"] dataUsingEncoding:NSUTF8StringEncoding];
    if (!pocket_media_begin(&_playback, identifier.bytes, identifier.length)) return;
    _title.stringValue = track[@"title"] ?: @"";
    _artist.stringValue = track[@"artist"] ?: @"";
    [self cover:_playback.loading ? track[@"art"] : @"" into:_art];
    _progress.maxValue = [track[@"duration"] doubleValue] / 1000.;
    [self refresh];
    if (!_playback.loading) return;
    _play.enabled = YES;
    _elapsed.hidden = YES;
    [_spinner startAnimation:nil];
    [self applyPlayback];
    uint64_t request = _playback.request;
    __weak Media *weakSelf = self;
    NSBlockOperation *job = [NSBlockOperation new];
    __weak NSOperation *weakJob = job;
    [job addExecutionBlock:^{
        NSError *error = nil;
        MediaFiles *files = [MediaFiles new];
        AVAudioPlayer *player = files ? LoadTrack(track, files, weakJob, &error) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            Media *owner = weakSelf;
            if (!owner || !pocket_media_loaded(&owner->_playback, request)) return;
            if (!player) {
                [owner stop];
                [owner emit:@"error" argument:error.localizedDescription ?: @"Could not load this track."];
                return;
            }
            owner->_files = files;
            owner->_player = player;
            player.delegate = owner;
            [owner->_spinner stopAnimation:nil];
            owner->_elapsed.hidden = NO;
            owner->_progress.maxValue = player.duration;
            owner->_progress.enabled = player.duration > 0;
            [owner refresh];
            [owner applyPlayback];
        });
    }];
    [_audioQueue addOperation:job];
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)success {
    if (player != _player) return;
    [self stop];
    if (success) [self emit:@"ended" argument:@"0"];
    else [self emit:@"error" argument:@"Playback ended unexpectedly."];
}

- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)player error:(NSError *)error {
    if (player != _player) return;
    [self stop];
    [self emit:@"error" argument:error.localizedDescription ?: @"Could not decode audio."];
}

- (void)reset {
    [self stop];
    [_coverQueue cancelAllOperations];
    [_pending removeAllObjects];
    [_keys removeAllObjects];
    [_images removeAllObjects];
    dispatch_async(_disk, ^{
        NSString *dir = [PocketCache() stringByAppendingPathComponent:@"thumbnails"];
        [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
    });
}

- (void)dealloc {
    [_timer invalidate];
    [_audioQueue cancelAllOperations];
    [_coverQueue cancelAllOperations];
    _player.delegate = nil;
    [_player stop];
}
@end
