#import <AppKit/AppKit.h>
#import <Security/Security.h>
#import <ImageIO/ImageIO.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <os/log.h>
#include <libproc.h>
#include <signal.h>
#include <termios.h>
#include <unistd.h>
#include "catalog.h"

static NSMutableDictionary *state;
static BOOL staging;
static NSArray *stagedProfiles;
static BOOL workerParent, workerChild;
static id childData;
static BOOL showProgress;
static BOOL thumbnailCommand;
static const NSUInteger thumbnailByteLimit = 16 * 1024 * 1024;
static void progress(NSString *message) {
    if (!showProgress) return;
    fprintf(stderr, "POCKET_PROGRESS:%s\n", message.UTF8String);
    fflush(stderr);
}

// Blood supplies only fixed stage labels and aggregate counts.
void plex_progress(const uint8_t *bytes, size_t len) {
    if (!showProgress) return;
    @autoreleasepool {
        progress([[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding]);
    }
}
static NSString *const cloud = @"https://plex.tv";
#ifndef MOCK
static NSString *const product = @"Plex iPod Sync";
#endif

// Each worker child serves one request. Keep transport status separate from
// human-readable errors so the desktop can choose its retry policy.
static NSNumber *requestStatus;
static void check(BOOL ok, NSString *message) {
    if (!ok) {
        if (workerParent) @throw [NSException exceptionWithName:@"PlexWorkerError" reason:message userInfo:nil];
        if (workerChild) {
            NSMutableDictionary *failure = [@{@"error":message} mutableCopy];
            if (requestStatus) failure[@"requestStatus"] = requestStatus;
            NSData *data = [NSJSONSerialization dataWithJSONObject:failure options:0 error:nil];
            fwrite(data.bytes, 1, data.length, stdout);
            exit(1);
        }
        fprintf(stderr, "plex: %s\n", message.UTF8String);
        exit(1);
    }
}
static NSString *str(id x) {
    if ([x isKindOfClass:NSString.class]) return x;
    return [x isKindOfClass:NSNumber.class] ? [x stringValue] : @"";
}
static BOOL digits(NSString *s) {
    return s.length && [s rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet].location == NSNotFound;
}
static NSData *encode(id x) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:x options:0 error:nil];
    check(data != nil, @"Cannot encode response.");
    return data;
}
static id decode(NSData *data) {
    id x = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    check(x != nil, @"Invalid JSON.");
    return x;
}
static void output(id x) {
    // Escaping every slash can double the size of a base64 range.
    NSData *data = [NSJSONSerialization dataWithJSONObject:x options:NSJSONWritingWithoutEscapingSlashes error:nil];
    check(data != nil, @"Cannot encode response.");
    fwrite(data.bytes, 1, data.length, stdout);
    puts("");
    fflush(stdout);
}
static NSString *pack(NSArray *parts) {
    NSString *encoded = [encode(parts) base64EncodedStringWithOptions:0];
    return [[encoded stringByReplacingOccurrencesOfString:@"/" withString:@"_"]
        stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
}
static NSArray *unpack(NSString *s, NSUInteger count) {
    s = [[s stringByReplacingOccurrencesOfString:@"_" withString:@"/"]
        stringByReplacingOccurrencesOfString:@"-" withString:@"+"];
    NSArray *a = decode([[NSData alloc] initWithBase64EncodedString:s options:0]);
    check([a isKindOfClass:NSArray.class] && a.count == count, @"Invalid identifier.");
    for (id item in a) check([item isKindOfClass:NSString.class], @"Invalid identifier.");
    return a;
}

static NSString *sessionDirectory(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/PlexIPodSync"];
#ifdef MOCK
    dir = NSProcessInfo.processInfo.environment[@"MOCK_DIR"];
#endif
#ifdef POCKET_PREVIEW
    dir = [dir stringByAppendingPathComponent:@"preview"];
#endif
    check([NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
        attributes:@{NSFilePosixPermissions:@0700} error:nil], @"Cannot create lock directory.");
    return dir;
}

static int openLock(NSString *name) {
    int fd = open([sessionDirectory() stringByAppendingPathComponent:name].fileSystemRepresentation,
                  O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    check(fd >= 0, @"Cannot open session lock.");
    return fd;
}

// Limit background artwork work across processes without consuming a slot
// for playback, catalog or authentication. Process exit releases the slot.
static void acquireCoverSlot(BOOL thumbnail) {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 10;
    int slots[4];
    for (int i = 0; i < 4; i++) slots[i] = openLock([NSString stringWithFormat:@"cover-%d", i]);
    for (;;) {
        for (int i = 0; i < 4; i++) {
            if (flock(slots[i], LOCK_EX | LOCK_NB) == 0) return;
            check(errno == EWOULDBLOCK || errno == EINTR, @"Cannot lock cover slot.");
        }
        check(!thumbnail || NSProcessInfo.processInfo.systemUptime < deadline, @"Artwork queue busy.");
        usleep(50000 + arc4random_uniform(50000));
    }
}

typedef enum { Load, Save, Clear } Operation;
static BOOL interactiveWorker;
static NSString *const approvalNeeded = @"Choose Allow Plex Access in the sidebar to use the saved Plex session.";
static void store(Operation op) {
    NSData *data = nil;
#ifdef POCKET_BROKER
    // One private, inherited socket for exactly one transaction. No session
    // data appears in the desktop protocol, arguments, environment or logs.
    int fd = 3;
    NSData *payload = op == Save ? encode(@{@"client":state[@"client"], @"scope":state[@"scope"],
                                           @"server":state[@"server"]}) : nil;
    check(payload.length <= 1048576, @"Plex session is too large.");
    uint32_t size = (uint32_t)payload.length;
    int yes = 1;
    check(!setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes) &&
          send(fd, &size, sizeof size, 0) == sizeof size, @"Pocket session unavailable.");
    for (NSUInteger offset = 0; offset < size;) {
        ssize_t n = send(fd, (const char *)payload.bytes + offset, size - offset, 0);
        check(n > 0, @"Cannot save Plex login.");
        offset += n;
    }
    OSStatus status;
    check(recv(fd, &status, sizeof status, MSG_WAITALL) == sizeof status &&
          recv(fd, &size, sizeof size, MSG_WAITALL) == sizeof size && size <= 1048576,
          @"Cannot reach Pocket Keychain.");
    NSMutableData *bytes = [NSMutableData dataWithLength:size];
    check(!size || recv(fd, bytes.mutableBytes, size, MSG_WAITALL) == size, @"Incomplete Pocket session.");
    close(fd);
    if (op == Load && (status == errSecInteractionNotAllowed || status == errSecAuthFailed ||
                       status == errSecUserCanceled)) check(NO, approvalNeeded);
    check(!status || (op == Load && status == errSecItemNotFound), @"Pocket Keychain unavailable.");
    if (size) data = bytes;
#elif defined(MOCK)
    NSString *path = [sessionDirectory() stringByAppendingPathComponent:@"state"];
    if (op == Load && NSProcessInfo.processInfo.environment[@"MOCK_COUNT_LOADS"]) {
        int fd = open([path stringByAppendingString:@".loads"].fileSystemRepresentation,
                      O_APPEND | O_CREAT | O_WRONLY | O_NOFOLLOW, 0600);
        check(fd >= 0 && write(fd, ".", 1) == 1, @"Cannot count mock reads.");
        close(fd);
    }
    if (op == Load && workerParent && !interactiveWorker)
        check(!getenv("MOCK_REQUIRE_APPROVAL"), approvalNeeded);
    if (op == Load) data = [NSData dataWithContentsOfFile:path];
    if (op == Save) check([encode(state) writeToFile:path atomically:YES], @"Mock write failed.");
    if (op == Clear) unlink(path.fileSystemRepresentation);
#else
#ifdef POCKET_PREVIEW
    NSString *service = @"org.plex-ipod-sync.plex.preview";
#else
    NSString *service = @"org.plex-ipod-sync.plex";
#endif
    NSDictionary *query = @{(__bridge id)kSecClass:(__bridge id)kSecClassGenericPassword,
                            (__bridge id)kSecAttrService:service,
                            (__bridge id)kSecAttrAccount:@"session"};
    NSMutableDictionary *item = query.mutableCopy;
    OSStatus status;
    if (op == Load) {
        item[(__bridge id)kSecReturnData] = @YES;
        // The login keychain uses the file-based backend. Disable its UI
        // process-wide only in the dedicated, read-only background worker.
        if (workerParent && !interactiveWorker) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            check(SecKeychainSetUserInteractionAllowed(false) == errSecSuccess, approvalNeeded);
#pragma clang diagnostic pop
        }
        CFTypeRef result = NULL;
        status = SecItemCopyMatching((__bridge CFDictionaryRef)item, &result);
        data = CFBridgingRelease(result);
        if (workerParent && (status == errSecInteractionNotAllowed || status == errSecAuthFailed ||
                             status == errSecUserCanceled)) check(NO, approvalNeeded);
    } else if (op == Save) {
        NSDictionary *value = @{(__bridge id)kSecValueData:encode(state)};
        status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)value);
        if (status == errSecItemNotFound) {
            [item addEntriesFromDictionary:value];
            status = SecItemAdd((__bridge CFDictionaryRef)item, NULL);
        }
    } else status = SecItemDelete((__bridge CFDictionaryRef)query);
    check(status == errSecSuccess || (op != Save && status == errSecItemNotFound),
          @"Keychain operation failed. Unlock the login keychain and retry.");
#endif
    if (op == Load) state = data ? [decode(data) mutableCopy] : [NSMutableDictionary dictionary];
}

// Only protect the Keychain transaction. The generation survives even when
// logout deletes the item, invalidating pending browser logins and switches.
static int sessionFD;
static uint64_t generation;
static uint64_t readGeneration(int mode) {
    check(flock(sessionFD, mode) == 0, @"Cannot lock session.");
    uint64_t value = 0;
    ssize_t n = pread(sessionFD, &value, sizeof value, 0);
    check(n == 0 || n == sizeof value, @"Cannot read session generation.");
    return value;
}
static void snapshot(void) {
    generation = readGeneration(LOCK_SH);
    store(Load);
    flock(sessionFD, LOCK_UN);
}
static void commit(Operation op, BOOL logout) {
    uint64_t current = readGeneration(LOCK_EX);
    check(logout || current == generation, @"Session changed. Retry the command.");
    generation = current + 1;
    check(pwrite(sessionFD, &generation, sizeof generation, 0) == sizeof generation,
          @"Cannot update session generation.");
    store(op);
    // Keep the generation lock intact so outstanding clients stay invalid.
    // This marker only suppresses automatic reconnection after explicit logout.
    if (logout) close(openLock(@"signed-out"));
    else if (op == Save) unlink([sessionDirectory() stringByAppendingPathComponent:@"signed-out"].fileSystemRepresentation);
    flock(sessionFD, LOCK_UN);
}

@interface Transport : NSObject <NSURLSessionTaskDelegate, NSXMLParserDelegate>
@property NSMutableArray *users;
@end
@implementation Transport
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
 willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}
- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)element namespaceURI:(NSString *)ns
 qualifiedName:(NSString *)name attributes:(NSDictionary *)attrs {
    if ([element.lowercaseString isEqual:@"user"]) [_users addObject:attrs];
}
@end

static NSString *escape(NSString *value) {
    return [value stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet];
}
// Download tasks keep original media off the heap. Only successful responses
// are installed at the destination, while the temporary file is still valid.
static void requestFailed(NSInteger code) {
    if (workerChild) requestStatus = @(code);
    check(code != -2, @"Plex audio download interrupted. Check the server connection and retry.");
    check(code != -3, @"Cannot save audio on this Mac. Check disk space and permissions.");
    check(code != -1, @"Artwork exceeds the thumbnail download limit.");
    check(code != 401 && code != 403, @"Access denied. Check profile permissions, PIN or login.");
    check(code != 200, @"Plex returned an incomplete response.");
    check(code != 0, @"Cannot reach Plex over HTTPS. Check connectivity or sign in again to refresh endpoints.");
    check(NO, [NSString stringWithFormat:@"Plex request failed (HTTP %ld).", (long)code]);
}
// A successful status alone does not mean NSURLSession received the file.
// Each callback owns only its attempt. The waiting thread alone can append
// to the assembly or publish a file, after acquiring the semaphore.
@interface AudioAttempt : NSObject
@property (copy) NSString *stage, *range, *validator, *etag, *modified, *playbackID;
@property (strong) dispatch_semaphore_t done;
@property NSInteger status;
@property uint64_t offset, width, total, received;
@property BOOL streaming;
@property BOOL resource;
#ifdef MOCK
@property BOOL repeated;
@property NSDictionary *rangeFixture;
@property NSString *mockContentRange;
#endif
@end
@implementation AudioAttempt
- (void)dealloc {
    if (_stage) [NSFileManager.defaultManager removeItemAtPath:_stage error:nil];
}
@end

static NSInteger audioStatus(AudioAttempt *a, NSInteger status, NSError *error,
                             NSString *contentRange, int64_t expected, uint64_t received) {
    if (status == 0 && [error.domain isEqual:NSURLErrorDomain] &&
        error.code == NSURLErrorNetworkConnectionLost) return -2;
    if ([error.domain isEqual:NSURLErrorDomain] &&
        (error.code == NSURLErrorCannotCreateFile || error.code == NSURLErrorCannotOpenFile ||
         error.code == NSURLErrorCannotWriteToFile || error.code == NSURLErrorCannotMoveFile)) return -3;
    if (status != 200 && status != 206) return status;
    if (error || !received || (expected >= 0 && received != (uint64_t)expected)) return -2;
    a.received = received;
    // A server ignoring Range (including an If-Range mismatch) may send a
    // complete representation. Never append that response to a prefix.
    if (status == 200)
        return !contentRange && (!a.total || a.total == received) ? 200 : -2;
    if (!a.range || !contentRange) return -2;
    NSString *size = [contentRange componentsSeparatedByString:@"/"].lastObject;
    if (!digits(size) || size.longLongValue <= 0) return -2;
    uint64_t total = size.longLongValue;
    if ((a.total && total != a.total) || a.offset >= total) return -2;
    uint64_t count = total - a.offset;
    if (a.width) count = MIN(count, a.width);
    NSString *exact = [NSString stringWithFormat:@"bytes %llu-%llu/%llu",
                       a.offset, a.offset + count - 1, total];
    if (received != count || ![contentRange isEqual:exact]) return -2;
    a.total = total;
    return a.width ? 206 : 200;
}
typedef void (^Completion)(NSData *, NSInteger);
#define HTTPS_OBJECT(object) ((__bridge const void *)(object))
static const NSUInteger resourceLimit = 128 * 1024;

// Reject a full representation (including an If-Range miss) before URLSession
// downloads it. The per-task delegate receives callbacks on a serial queue.
@interface RangeReader : Transport <NSURLSessionDataDelegate>
@property (copy) Completion complete;
@property AudioAttempt *attempt;
@property NSMutableData *bytes;
@property NSInteger status;
@end
@implementation RangeReader
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
 didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))reply {
    NSHTTPURLResponse *r = (NSHTTPURLResponse *)response;
    AudioAttempt *a = _attempt;
    if (_status) {
        _bytes = nil;
        _status = -4;
        reply(NSURLSessionResponseCancel);
        return;
    }
    _status = r.statusCode;
    if (_status == 206) {
        NSString *coding = [r valueForHTTPHeaderField:@"Content-Encoding"];
        NSString *range = [r valueForHTTPHeaderField:@"Content-Range"];
        NSString *length = [r valueForHTTPHeaderField:@"Content-Length"];
        NSString *etag = [r valueForHTTPHeaderField:@"ETag"];
        NSString *modified = [r valueForHTTPHeaderField:@"Last-Modified"];
        // After the probe the attempt carries the original validators, even
        // a weak ETag unsuitable for If-Range. Reject changes before buffering.
        BOOL changed = a.total && ((a.etag != etag && ![a.etag isEqual:etag]) ||
                                    (a.modified != modified && ![a.modified isEqual:modified]));
        if (!a.width || a.width > resourceLimit || (coding && ![coding.lowercaseString isEqual:@"identity"]) ||
            changed || [r.MIMEType.lowercaseString hasPrefix:@"multipart/"] ||
            (length && (!digits(length) || length.longLongValue != (int64_t)a.width)) ||
            audioStatus(a, 206, nil, range, r.expectedContentLength, a.width) != 206) {
            _status = -4; // Protocol mismatch; do not retry a different representation.
        } else {
            a.etag = etag;
            a.modified = modified;
            _bytes = [NSMutableData dataWithCapacity:a.width];
        }
    }
    reply(_bytes ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)chunk {
    if (!_bytes || chunk.length > _attempt.width - _bytes.length) {
        _status = -4;
        _bytes = nil;
        [task cancel];
    } else [_bytes appendData:chunk];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (_status == 206 && (error || !_bytes || _bytes.length != _attempt.width)) _status = -2;
    _attempt.received = _bytes.length;
    _complete(_status == 206 ? _bytes : nil, _status);
}
@end

#ifdef MOCK
static id fixtureReply(NSString *url, NSString *token, NSString *method, AudioAttempt *a) {
    NSDictionary *routes = decode([NSData dataWithContentsOfFile:
        [NSProcessInfo.processInfo.environment[@"MOCK_DIR"] stringByAppendingPathComponent:@"routes"]]);
    id result = routes[[NSString stringWithFormat:@"%@ %@ %@", method, url, token ?: @"-"]];
    if (a.repeated && [result isKindOfClass:NSDictionary.class] && result[@"retryReply"])
        return result[@"retryReply"];
    if (a.range && [result isKindOfClass:NSDictionary.class]) {
        if (a.width && !a.streaming) {
            result = result[@"segments"][a.range];
            if (result[@"ifRange"] && ![a.validator isEqual:result[@"ifRange"]]) return @{@"httpStatus":@412};
        } else if (result[@"rangeReply"]) result = result[@"rangeReply"];
    }
    return result;
}
static NSData *fixture(NSString *url, NSString *token, NSString *method,
                       NSTimeInterval timeout, AudioAttempt *a, NSInteger *status) {
    if ([NSProcessInfo.processInfo.environment[@"MOCK_HOLD"] isEqual:url]) {
        fprintf(stderr, "paused\n");
        fflush(stderr);
        check(getchar() != EOF, @"Test interrupted.");
    }
    id result = fixtureReply(url, token, method, a);
    if (a.resource && [result isKindOfClass:NSDictionary.class]) {
        NSDictionary *override = result[@"ranges"][a.range];
        a.rangeFixture = override ?: result;
        if (override) result = override;
    }
    if ([result isKindOfClass:NSDictionary.class] && result[@"firstStatus"]) {
        static BOOL injected[2];
        @synchronized (Transport.class) {
            if (!injected[a != nil]) {
                injected[a != nil] = YES;
                *status = [result[@"firstStatus"] integerValue];
                return nil;
            }
        }
    }
    if (a.streaming && [result isKindOfClass:NSDictionary.class] && result[@"silentStream"]) {
        NSString *root = NSProcessInfo.processInfo.environment[@"MOCK_DIR"];
        NSString *path = [root stringByAppendingPathComponent:@"stream.wav"];
        NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:path];
        uint64_t total = [file seekToEndOfFile];
        if (a.offset >= total) { *status = 416; return nil; }
        uint64_t count = MIN(total-a.offset, a.width);
        if (a.offset+count > total/2 && a.offset < total-262144)
            [NSThread sleepForTimeInterval:9];
        [file seekToFileOffset:a.offset];
        NSData *bytes = [file readDataOfLength:count];
        NSString *range = [NSString stringWithFormat:@"bytes %llu-%llu/%llu", a.offset, a.offset+count-1, total];
        if (a.resource) {
            a.mockContentRange = range;
            *status = 206;
        } else *status = audioStatus(a, 206, nil, range, count, bytes.length);
        return bytes;
    }
    if ([result isKindOfClass:NSDictionary.class] && result[@"mockDelay"]) {
        double delay = [result[@"mockDelay"] doubleValue];
        [NSThread sleepForTimeInterval:MIN(timeout, delay)];
        if (delay >= timeout) { *status = 0; return nil; }
    }
    if (!result || ([result isKindOfClass:NSDictionary.class] && result[@"httpStatus"])) {
        *status = [result[@"httpStatus"] integerValue];
        return nil;
    }
    *status = 200;
    NSData *data;
    if ([result isKindOfClass:NSDictionary.class] && result[@"base64"])
        data = [[NSData alloc] initWithBase64EncodedString:result[@"base64"] options:0];
    else data = [result isKindOfClass:NSString.class] ? [result dataUsingEncoding:NSUTF8StringEncoding] : encode(result);
    if (a) {
        NSDictionary *params = [result isKindOfClass:NSDictionary.class] ? result : @{};
        if (a.streaming) {
            if (a.offset >= data.length) { *status = 416; return nil; }
            NSUInteger n = MIN(data.length-a.offset, a.width);
            NSString *range = [NSString stringWithFormat:@"bytes %llu-%llu/%lu", a.offset,
                a.offset+n-1, (unsigned long)data.length];
            // Resource responses must reach RangeReader with the actual
            // representation size, independent of the probe's pinned total.
            if (a.resource) {
                a.mockContentRange = range;
                *status = 206;
            } else *status = audioStatus(a, 206, nil, range, n, n);
            return [data subdataWithRange:NSMakeRange(a.offset,n)];
        }
        NSError *err = params[@"interrupted"] ? [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNetworkConnectionLost userInfo:nil] : nil;
        a.etag = params[@"etag"];
        a.modified = params[@"modified"];
        *status = audioStatus(a, params[@"noHeaders"] ? 0 : params[@"contentRange"] ? 206 : 200, err, params[@"contentRange"],
                              params[@"length"] ? [params[@"length"] longLongValue] : -1, data.length);
        if (*status != 200 && *status != 206) return nil;
        if (![data writeToFile:a.stage atomically:YES]) { *status = -3; return nil; }
    }
    return data;
}

// Exercise Blood's real request builder without starting a network task.
@interface MockRequestSession : NSObject
@property NSURLRequest *request;
@property RangeReader *delegate;
@end
@implementation MockRequestSession
- (id)dataTaskWithRequest:(NSURLRequest *)request {
    self.request = request;
    return self;
}
- (id)dataTaskWithRequest:(NSURLRequest *)request completionHandler:(id)callback {
    (void)callback;
    self.request = request;
    return self;
}
- (id)downloadTaskWithRequest:(NSURLRequest *)request completionHandler:(id)callback {
    (void)callback;
    NSString *client = [request valueForHTTPHeaderField:@"X-Plex-Client-Identifier"];
    NSString *playback = [request valueForHTTPHeaderField:@"X-Plex-Session-Identifier"];
    check(client && [client isEqual:state[@"client"]] && ![playback isEqual:client] &&
          [[NSUUID alloc] initWithUUIDString:playback], @"Invalid playback identity.");
    if (getenv("MOCK_TRACE_SESSIONS")) {
        fprintf(stderr, "session %s %s\n", client.UTF8String, playback.UTF8String);
    }
    return self;
}
- (void)resume {}
- (void)cancel {}
@end

// Exercise the production request builder, response checks and chunk limit.
// Return no cancellable task, so delayed completions also test supersession.
static void mockRange(NSURL *u, NSString *token, NSString *method, NSTimeInterval timeout,
                      AudioAttempt *a, Completion complete, const plexcatalog_HttpOptions *options) {
    MockRequestSession *mock = [MockRequestSession new];
    RangeReader *reader = [RangeReader new];
    reader.attempt = a;
    reader.complete = complete;
    check(plex_https_start(HTTPS_OBJECT(mock), HTTPS_OBJECT(u), HTTPS_OBJECT(state[@"client"]),
        HTTPS_OBJECT(token), HTTPS_OBJECT(method), options, timeout, HTTPS_OBJECT(a.range),
        HTTPS_OBJECT(a.validator), HTTPS_OBJECT(a.playbackID), HTTPS_OBJECT(reader)) != NULL &&
        mock.delegate == reader, @"Missing range delegate.");
    NSURLRequest *req = mock.request;
    static NSString *identity;
    if (!identity) identity = a.playbackID;
    check([[req valueForHTTPHeaderField:@"X-Plex-Session-Identifier"] isEqual:identity] &&
          [[NSUUID alloc] initWithUUIDString:identity] && ![identity isEqual:state[@"client"]] &&
          [[req valueForHTTPHeaderField:@"X-Plex-Client-Identifier"] isEqual:state[@"client"]] &&
          [[req valueForHTTPHeaderField:@"Accept-Encoding"] isEqual:@"identity"] &&
          [[req valueForHTTPHeaderField:@"Range"] isEqual:a.range], @"Invalid playback headers.");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSInteger status;
            NSData *data = fixture(req.URL.absoluteString, [req valueForHTTPHeaderField:@"X-Plex-Token"],
                                   req.HTTPMethod, timeout, a, &status);
            NSDictionary *params = a.rangeFixture;
            if ([params[@"stall"] boolValue]) return; // exercise the real resource watchdog
            if (params[@"ifRange"] && ![([req valueForHTTPHeaderField:@"If-Range"] ?: @"") isEqual:params[@"ifRange"]])
                status = 412;
            if (status != 206) { complete(nil, status); return; }
            NSMutableDictionary *headers = [@{@"Content-Range":params[@"contentRange"] ?: a.mockContentRange} mutableCopy];
            if (params[@"length"]) headers[@"Content-Length"] = str(params[@"length"]);
            if (params[@"etag"]) headers[@"ETag"] = params[@"etag"];
            if (params[@"modified"]) headers[@"Last-Modified"] = params[@"modified"];
            if (params[@"encoding"]) headers[@"Content-Encoding"] = params[@"encoding"];
            if (params[@"type"]) headers[@"Content-Type"] = params[@"type"];
            if (params[@"redirect"]) headers[@"Location"] = params[@"redirect"];
            NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:u
                statusCode:params[@"response"] ? [params[@"response"] integerValue] : 206
                HTTPVersion:@"HTTP/1.1" headerFields:headers];
            if (headers[@"Location"]) {
                NSMutableURLRequest *redirect = req.mutableCopy;
                redirect.URL = [NSURL URLWithString:headers[@"Location"]];
                check(response.statusCode == 302 && ![redirect.URL.host isEqual:u.host],
                      @"Invalid mock redirect.");
                __block NSUInteger calls = 0;
                [reader URLSession:(id)mock task:(id)mock willPerformHTTPRedirection:response
                       newRequest:redirect completionHandler:^(NSURLRequest *next) {
                    ++calls;
                    check(!next, @"Unexpected playback redirect.");
                }];
                check(calls == 1, @"Missing redirect decision.");
            }
            [reader URLSession:(id)mock dataTask:(id)mock didReceiveResponse:response
                completionHandler:^(NSURLSessionResponseDisposition disposition) {
                    if (disposition != NSURLSessionResponseAllow) return;
                    NSUInteger n = data.length - [params[@"short"] boolValue];
                    [reader URLSession:(id)mock dataTask:(id)mock didReceiveData:[data subdataWithRange:NSMakeRange(0,n)]];
                    if (params[@"overflow"]) [reader URLSession:(id)mock dataTask:(id)mock didReceiveData:data];
                }];
            if (params[@"traceRange"]) {
                NSString *path = [NSProcessInfo.processInfo.environment[@"MOCK_DIR"]
                    stringByAppendingPathComponent:@"range-status"];
                int fd = open(path.fileSystemRepresentation, O_CREAT | O_APPEND | O_WRONLY | O_NOFOLLOW, 0600);
                check(fd >= 0 && dprintf(fd, "%ld\n", (long)reader.status) > 0, @"Cannot trace mock range.");
                close(fd);
            }
            [reader URLSession:(id)mock task:(id)mock didCompleteWithError:nil];
        }
    });
}
#else
// Bound even chunked originals from servers without a photo transcoder.
// NSURLSession serializes these callbacks on its delegate queue.
@interface ThumbnailReader : Transport <NSURLSessionDataDelegate>
@property (copy) Completion complete;
@property NSMutableData *bytes;
@end
@implementation ThumbnailReader
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)chunk {
    if (!_bytes || chunk.length > thumbnailByteLimit - _bytes.length) {
        _bytes = nil;
        plex_https_cancel(HTTPS_OBJECT(task));
    } else [_bytes appendData:chunk];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSInteger code = [(NSHTTPURLResponse *)task.response statusCode];
    if (!_bytes) _complete(nil, -1);
    else _complete(!error && code == 200 ? _bytes : nil, error && code < 400 ? 0 : code);
}
@end
#endif
static NSURLSessionTask *startTransfer(NSString *url, NSString *token, NSString *method, BOOL xml,
                                      NSTimeInterval timeout, AudioAttempt *a, Completion complete) {
    NSURL *u = [NSURL URLWithString:url];
    const plexcatalog_HttpOptions options = {
        .xml = xml, .download = a != nil, .bounded = thumbnailCommand || a.resource
    };
#ifdef MOCK
    check(plex_https_valid(HTTPS_OBJECT(u)), @"Invalid HTTPS URL.");
    if (a.resource) {
        mockRange(u, token, method, timeout, a, complete, &options);
        return nil;
    }
    if (a || ![method isEqual:@"GET"]) {
        MockRequestSession *mock = [MockRequestSession new];
        check(plex_https_start(HTTPS_OBJECT(mock), HTTPS_OBJECT(u), HTTPS_OBJECT(state[@"client"]),
            HTTPS_OBJECT(token), HTTPS_OBJECT(method), &options, timeout, HTTPS_OBJECT(a.range),
            HTTPS_OBJECT(a.validator), HTTPS_OBJECT(a.playbackID), HTTPS_OBJECT(complete)) != NULL,
            @"Invalid mock request.");
        if (!a) {
            check(mock.request != nil, @"Missing mock request.");
            method = mock.request.HTTPMethod;
            url = mock.request.URL.absoluteString;
            token = [mock.request valueForHTTPHeaderField:@"X-Plex-Token"];
        }
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSInteger status;
            NSData *data = fixture(url, token, method, timeout, a, &status);
            if (thumbnailCommand && data.length > thumbnailByteLimit) complete(nil, -1);
            else complete(data, status);
        }
    });
    return nil;
#else
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        session = (__bridge NSURLSession *)plex_https_session(HTTPS_OBJECT([Transport new]));
        check(!blood_last_trap_code() && session, @"Could not initialize HTTPS.");
    });
    __attribute__((objc_precise_lifetime)) id callback;
    if (a.resource) {
        RangeReader *reader = [RangeReader new];
        reader.attempt = a;
        reader.complete = complete;
        callback = reader;
    } else if (thumbnailCommand) {
        ThumbnailReader *reader = [ThumbnailReader new];
        reader.complete = complete;
        reader.bytes = [NSMutableData data];
        callback = reader;
    } else if (a) {
        callback = ^(NSURL *temp, NSURLResponse *r, NSError *err) {
            NSHTTPURLResponse *response = (NSHTTPURLResponse *)r;
            if (response.statusCode >= 500)
                os_log_error(OS_LOG_DEFAULT, "Pocket Plex %{public}s HTTP %ld",
                    a.streaming ? "stream range" : "audio file", (long)response.statusCode);
            NSFileManager *fm = NSFileManager.defaultManager;
            uint64_t received = temp ? [fm attributesOfItemAtPath:temp.path error:nil].fileSize : 0;
            a.etag = [response valueForHTTPHeaderField:@"ETag"];
            a.modified = [response valueForHTTPHeaderField:@"Last-Modified"];
            NSInteger code = audioStatus(a,response.statusCode,err,[response valueForHTTPHeaderField:@"Content-Range"],
                                         response.expectedContentLength,received);
            NSString *coding = [response valueForHTTPHeaderField:@"Content-Encoding"];
            if ((code == 200 || code == 206) && coding && ![coding.lowercaseString isEqual:@"identity"]) code = -2;
            NSData *data = nil;
            if (!err && (code == 200 || code == 206) && temp) {
                if (a.streaming) {
                    if (code == 206) data = [NSData dataWithContentsOfURL:temp];
                } else if ([fm moveItemAtURL:temp toURL:[NSURL fileURLWithPath:a.stage] error:nil]) data = NSData.data;
                else code = -3;
            }
            complete(data, code);
        };
    } else {
        callback = ^(NSData *body, NSURLResponse *r, NSError *err) {
            NSInteger code = [(NSHTTPURLResponse *)r statusCode];
            complete(!err && code >= 200 && code < 300 ? body : nil, err && code < 400 ? 0 : code);
        };
    }
    NSURLSessionTask *task = (__bridge NSURLSessionTask *)plex_https_start(
        HTTPS_OBJECT(session), HTTPS_OBJECT(u), HTTPS_OBJECT(state[@"client"]), HTTPS_OBJECT(token),
        HTTPS_OBJECT(method), &options, timeout, HTTPS_OBJECT(a.range), HTTPS_OBJECT(a.validator),
        HTTPS_OBJECT(a.playbackID), HTTPS_OBJECT(callback));
    check(task != nil, @"Invalid HTTPS URL.");
    return task;
#endif
}
static NSData *transfer(NSString *url, NSString *token, NSString *method, BOOL xml,
                        NSTimeInterval timeout, NSInteger *status) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSData *data;
    __block NSInteger code;
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC));
    NSURLSessionTask *task = startTransfer(url, token, method, xml, timeout, nil, ^(NSData *body, NSInteger http) {
        data = body;
        code = http;
        dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, deadline) != 0) {
        plex_https_cancel(HTTPS_OBJECT(task));
        *status = 0;
        return nil;
    }
    *status = code;
    return data;
}
#undef HTTPS_OBJECT
static NSData *reply;
static NSString *accountText(const uint8_t *bytes, size_t len) {
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
}

static NSInteger cloudStatus;
int64_t plex_cloud_status(void) { return cloudStatus; }
void plex_cloud_failed(int64_t status) { requestFailed(status); }

// The legacy Home endpoint serves XML or JSON. Only decode XML here;
// Blood handles all JSON shapes, profile checks and fallback decisions.
uint64_t plex_cloud(const uint8_t *bytes, size_t len, const uint8_t *token, size_t tokenLen,
                    bool post, bool xml, bool home) {
    @autoreleasepool {
        NSString *path = accountText(bytes, len);
        check([path hasPrefix:@"/api/"], @"Invalid Plex account request.");
        NSData *data = transfer([cloud stringByAppendingString:path],
            tokenLen ? accountText(token, tokenLen) : nil, post ? @"POST" : @"GET", xml, 15, &cloudStatus);
        if (!data) return 0;
        if (home && ![NSJSONSerialization JSONObjectWithData:data options:0 error:nil]) {
            NSXMLParser *parser = [[NSXMLParser alloc] initWithData:data];
            Transport *delegate = [Transport new];
            delegate.users = [NSMutableArray array];
            parser.delegate = delegate;
            data = encode([parser parse] ? delegate.users : @[]);
        }
        reply = data;
        return reply.length;
    }
}

uint64_t plex_authorize(const uint8_t *bytes, size_t len) {
    NSString *code = escape(accountText(bytes, len));
#ifndef MOCK
    NSString *link = [NSString stringWithFormat:@"https://app.plex.tv/auth#?clientID=%@&code=%@&context%%5Bdevice%%5D%%5Bproduct%%5D=%@",
                      state[@"client"], code, escape(product)];
    check([NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:link]], @"Cannot open browser.");
    fprintf(stderr, "Authorize Plex iPod Sync in your browser.\n");
#endif
    reply = [code dataUsingEncoding:NSUTF8StringEncoding];
    return reply.length;
}
double plex_account_now(void) { return NSProcessInfo.processInfo.systemUptime; }
void plex_account_wait(uint32_t seconds) { sleep(seconds); }
void plex_save_login(const uint8_t *token, size_t len, const uint8_t *uid, size_t uidLen) {
    state[@"login"] = accountText(token, len);
    if (uidLen) state[@"standalone"] = accountText(uid, uidLen);
    if (!staging) commit(Save, NO);
}
void plex_clear_login(const uint8_t *uid, size_t len) {
    [state removeObjectsForKeys:@[@"login", @"standalone"]];
    state[@"profile"] = accountText(uid, len);
    if (!staging) commit(Clear, NO);
}
static void accountResult(int32_t result) {
    if (result == 1) return;
    NSArray *errors = @[@"Invalid Plex response.", @"", @"Invalid Plex login challenge.",
        @"Login timed out.", @"No Plex Home profiles available.", @"Invalid profile or PIN.",
        @"Run login before selecting a profile.", @"Invalid standalone account selection.",
        @"Profile switch failed."];
    check(NO, errors[(NSUInteger)result < errors.count ? result : 0]);
}
static void login(void) {
    state = [@{@"client":NSUUID.UUID.UUIDString} mutableCopy];
    accountResult(plex_login());
}

static void prefer(NSDictionary *server, NSString *url) {
    if ([url isEqual:server[@"url"]]) return;
    NSMutableDictionary *preferred = server.mutableCopy;
    preferred[@"url"] = url;
    state[@"server"] = preferred;
    if (workerChild || workerParent || staging) return;
    // Never restore credentials after logout or a profile change.
    if (readGeneration(LOCK_EX) == generation) store(Save);
    flock(sessionFD, LOCK_UN);
}

static BOOL browsing;
static NSData *jpeg(NSData *data, BOOL thumbnail);
typedef struct RouteIO RouteIO;
typedef void (^RouteReply)(RouteIO *);
struct RouteIO {
    NSArray<NSString *> *urls;
    NSString *token, *path, *resize, *dest, *origin, *playbackID;
    NSData *body;
    NSInteger status;
    NSMutableArray<NSURLSessionTask *> *tasks;
    NSMutableArray<RouteReply> *replies;
    dispatch_semaphore_t ready;
    double audioStart;
    AudioAttempt *attempt, *assembly;
    uint64_t mediaSize;
    NSURLSessionTask *download;
#ifdef MOCK
    double clock, ticks;
    NSString *lastDownload;
    NSArray *samples;
    dispatch_block_t deliver, late;
#endif
};
double plex_route_now(void) { return NSProcessInfo.processInfo.systemUptime; }
bool plex_route_receiving(uint64_t handle) {
    for (NSURLSessionTask *task in ((RouteIO *)handle)->tasks)
        if (task.state == NSURLSessionTaskStateRunning && task.response) return true;
    return false;
}
void plex_route_start(uint64_t handle, uint64_t index, double timeout) {
    RouteIO *io = (RouteIO *)handle;
    if (!io->tasks) {
        io->tasks = [NSMutableArray array];
        io->replies = [NSMutableArray array];
        io->ready = dispatch_semaphore_create(0);
    }
    // A cancelled task may finish after the stack frame is gone. Capture
    // only the mailbox and origin; replies are applied on the caller thread.
    NSMutableArray *replies = io->replies;
    dispatch_semaphore_t ready = io->ready;
    NSString *origin = io->urls[index];
    NSURLSessionTask *task = startTransfer([origin stringByAppendingString:io->path], io->token,
         @"GET", NO, timeout, nil, ^(NSData *body, NSInteger status) {
            @synchronized (replies) {
                [replies addObject:^(RouteIO *out) {
                    out->origin = origin;
                    out->body = body;
                    out->status = status;
                }];
            }
            dispatch_semaphore_signal(ready);
        });
    if (task) [io->tasks addObject:task];
}
bool plex_route_take(uint64_t handle, double timeout) {
    RouteIO *io = (RouteIO *)handle;
    dispatch_time_t until = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(io->ready, until)) return false;
    @synchronized (io->replies) {
        io->replies.firstObject(io);
        [io->replies removeObjectAtIndex:0];
    }
    return true;
}
void plex_route_cancel(uint64_t handle) {
    for (NSURLSessionTask *task in ((RouteIO *)handle)->tasks) [task cancel];
}
void plex_audio_pause(double seconds) {
#ifndef MOCK
    [NSThread sleepForTimeInterval:seconds];
#else
    (void)seconds;
#endif
}
void plex_route_send(uint64_t handle, uint64_t index, double timeout, bool resize, bool range, uint64_t width) {
    RouteIO *io = (RouteIO *)handle;
    io->origin = io->urls[index];
    NSString *url = [io->origin stringByAppendingString:resize ? io->resize : io->path];
    if (!io->dest) {
        io->body = transfer(url, io->token, @"GET", NO, timeout, &io->status);
        if (io->audioStart && io->status >= 500)
            os_log_error(OS_LOG_DEFAULT, "Pocket Plex track lookup HTTP %ld", (long)io->status);
        return;
    }
    AudioAttempt *attempt = io->attempt = [AudioAttempt new];
    attempt.playbackID = io->playbackID;
    AudioAttempt *prefix = io->assembly;
    attempt.total = prefix ? prefix.total : io->mediaSize;
    attempt.offset = prefix.received;
    attempt.width = width;
    if (width) {
        uint64_t count = attempt.total ? MIN(width, attempt.total - attempt.offset) : width;
        attempt.range = [NSString stringWithFormat:@"bytes=%llu-%llu", attempt.offset, attempt.offset + count - 1];
        attempt.validator = [prefix.etag hasPrefix:@"\""] && [prefix.etag hasSuffix:@"\""]
            ? prefix.etag : prefix.modified;
    } else if (range) attempt.range = @"bytes=0-";
    attempt.done = dispatch_semaphore_create(0);
    attempt.stage = [io->dest.stringByDeletingLastPathComponent
        stringByAppendingPathComponent:[@".pocket-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    Completion complete = ^(NSData *body, NSInteger status) {
        attempt.status = !body && (status == 200 || status == 206) ? -2 : status;
        dispatch_semaphore_signal(attempt.done);
    };
#ifdef MOCK
    attempt.repeated = !range && [io->lastDownload isEqual:url];
    io->lastDownload = url;
    id result = fixtureReply(url, io->token, @"GET", attempt);
    io->samples = [result isKindOfClass:NSDictionary.class] ? result[@"mockBytes"] : nil;
    if (io->samples) {
        io->ticks = 0;
        NSString *token = io->token;
        io->deliver = ^{
            NSInteger status;
            NSData *body = fixture(url, token, @"GET", timeout, attempt, &status);
            complete(body, status);
        };
        return;
    }
#endif
    io->download = startTransfer(url, io->token, @"GET", NO, timeout, attempt, complete);
}
double plex_audio_elapsed(uint64_t handle) {
    RouteIO *io = (RouteIO *)handle;
#ifdef MOCK
    return io->clock + plex_route_now() - io->audioStart;
#else
    return plex_route_now() - io->audioStart;
#endif
}
int64_t plex_audio_received(uint64_t handle) {
    RouteIO *io = (RouteIO *)handle;
#ifdef MOCK
    if (io->samples) return io->ticks < 1 ? 0 : [io->samples[(NSUInteger)io->ticks - 1] longLongValue];
#endif
    return io->download.countOfBytesReceived;
}
bool plex_audio_wait(uint64_t handle, double seconds) {
    RouteIO *io = (RouteIO *)handle;
#ifdef MOCK
    if (io->samples) {
        io->ticks += seconds;
        io->clock += seconds;
        if (io->ticks <= io->samples.count) return false;
        io->deliver();
        io->deliver = nil;
        seconds = 0;
    }
#endif
    return !dispatch_semaphore_wait(io->attempt.done,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)));
}
void plex_audio_discard(uint64_t handle) {
    RouteIO *io = (RouteIO *)handle;
    if (io->assembly.stage) {
        [NSFileManager.defaultManager removeItemAtPath:io->assembly.stage error:nil];
        io->assembly.stage = nil;
    }
    io->assembly = nil;
}
static NSInteger appendSegment(RouteIO *io, AudioAttempt *a) {
    AudioAttempt *prefix = io->assembly;
    if (!prefix) io->assembly = prefix = a;
    else {
        if ((prefix.etag || a.etag) && ![prefix.etag isEqual:a.etag]) return -2;
        if ((prefix.modified || a.modified) && ![prefix.modified isEqual:a.modified]) return -2;
        @autoreleasepool {
            NSData *bytes = [NSData dataWithContentsOfFile:a.stage];
            if (bytes.length != a.received) return -3;
            int fd = open(prefix.stage.fileSystemRepresentation, O_WRONLY | O_APPEND | O_NOFOLLOW);
            if (fd < 0) return -3;
            ssize_t written = write(fd, bytes.bytes, bytes.length);
            if (close(fd) || written != (ssize_t)bytes.length) return -3;
        }
        prefix.received += a.received;
    }
    return prefix.received == prefix.total ? 200 : 206;
}
void plex_audio_finish(uint64_t handle, bool accept) {
    RouteIO *io = (RouteIO *)handle;
    AudioAttempt *attempt = io->attempt;
    if (!accept) {
        NSInteger http = [(NSHTTPURLResponse *)io->download.response statusCode];
        io->status = http >= 400 ? http : plex_audio_received(handle) > 0 ? -2 : 0;
        [io->download cancel];
    } else {
        io->status = attempt.status;
        if (io->status == 206) {
            io->status = appendSegment(io, attempt);
            if (io->status == 200) attempt = io->assembly;
        }
        if (io->status == 200) {
            if (rename(attempt.stage.fileSystemRepresentation, io->dest.fileSystemRepresentation)) io->status = -3;
            else {
                attempt.stage = nil;
                io->body = NSData.data;
            }
        }
        // The process can exit immediately on failure, before ARC releases
        // the completion block and its captured attempt.
        if (io->attempt != io->assembly && io->attempt.stage) {
            [NSFileManager.defaultManager removeItemAtPath:io->attempt.stage error:nil];
            io->attempt.stage = nil;
        }
    }
#ifdef MOCK
    // Deliver the cancelled response after the replacement has finished.
    if (io->late) io->late();
    io->late = io->deliver;
    io->deliver = nil;
#endif
    io->attempt = nil;
    io->download = nil;
}
int64_t plex_route_status(uint64_t handle) { return ((RouteIO *)handle)->status; }
bool plex_route_body(uint64_t handle) { return ((RouteIO *)handle)->body != nil; }
bool plex_route_decode(uint64_t handle) {
    RouteIO *io = (RouteIO *)handle;
    io->body = jpeg(io->body, YES);
    return io->body != nil;
}
void plex_route_skipped(int64_t status) {
    fprintf(stderr, "plex: skipping unavailable optional metadata (HTTP %ld).\n", (long)status);
}
void plex_route_failed(int64_t status, bool invalidImage) {
    check(!invalidImage, @"Cannot decode artwork.");
    requestFailed(status);
}
// Plex embeds IPv4 addresses in the first label of its TLS hosts. Parse
// only for ranking: the original validated URL, TLS name and token stay intact.
static uint8_t networkKind(NSString *origin, const struct ifaddrs *interfaces) {
    NSString *host = [NSURL URLWithString:origin].host.lowercaseString;
    if (!host.length) return 0;
    if ([host hasSuffix:@".plex.direct"]) {
        host = [[host componentsSeparatedByString:@"."].firstObject
            stringByReplacingOccurrencesOfString:@"-" withString:@"."];
    }
    struct in_addr address;
    if (inet_pton(AF_INET, host.UTF8String, &address) != 1) return 0;
    for (const struct ifaddrs *i = interfaces; i; i = i->ifa_next) {
        if (!i->ifa_addr || !i->ifa_netmask || i->ifa_addr->sa_family != AF_INET ||
            (i->ifa_flags & (IFF_UP | IFF_RUNNING | IFF_BROADCAST)) != (IFF_UP | IFF_RUNNING | IFF_BROADCAST) ||
            (i->ifa_flags & (IFF_LOOPBACK | IFF_POINTOPOINT))) continue;
        uint32_t local = ((const struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr;
        uint32_t mask = ((const struct sockaddr_in *)i->ifa_netmask)->sin_addr.s_addr;
        if (mask && (local & mask) == (address.s_addr & mask)) return 1;
    }
    uint32_t ip = ntohl(address.s_addr);
    return (ip >> 24 == 10 || ip >> 20 == 0xac1 || ip >> 16 == 0xc0a8) ? 2 : 0;
}

static NSArray *localRoutes(NSArray<NSString *> *urls, BOOL audio) {
    if (urls.count < 2) return urls;
    struct ifaddrs *interfaces = NULL;
#ifdef MOCK
    // Fixed test subnet, independent of the build machine's interfaces.
    struct sockaddr_in ip = {.sin_family = AF_INET}, mask = {.sin_family = AF_INET};
    inet_pton(AF_INET, "192.0.2.10", &ip.sin_addr);
    inet_pton(AF_INET, "255.255.255.0", &mask.sin_addr);
    struct ifaddrs fixture = {.ifa_addr = (struct sockaddr *)&ip, .ifa_netmask = (struct sockaddr *)&mask,
                              .ifa_flags = IFF_UP | IFF_RUNNING | IFF_BROADCAST};
    interfaces = &fixture;
#else
    if (getifaddrs(&interfaces)) return urls;
#endif
    NSMutableData *kinds = [NSMutableData dataWithLength:urls.count];
    for (NSUInteger i = 0; i < urls.count; i++)
        ((uint8_t *)kinds.mutableBytes)[i] = networkKind(urls[i], interfaces);
#ifndef MOCK
    freeifaddrs(interfaces);
#endif
    if (audio) {
        NSUInteger count = plex_audio_routes(kinds.bytes, kinds.length);
        check(!blood_last_trap_code() && count && count <= urls.count, @"Invalid audio route count.");
        return [urls subarrayWithRange:NSMakeRange(0, count)];
    }
    __attribute__((objc_precise_lifetime)) NSMutableData *indices =
        [NSMutableData dataWithLength:urls.count * sizeof(uint64_t)];
    uint64_t *order = indices.mutableBytes;
    if (!plex_lan_order(kinds.bytes, kinds.length, order, urls.count) || blood_last_trap_code()) return urls;
    NSMutableArray *ranked = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSUInteger i = 0; i < urls.count; i++) [ranked addObject:urls[order[i]]];
    return ranked;
}

static NSArray *endpoints(NSDictionary *server) {
    NSMutableOrderedSet *urls = [NSMutableOrderedSet orderedSetWithObject:server[@"url"]];
    NSArray *saved = server[@"urls"];
    for (NSUInteger i = 0; i < saved.count; i++) {
        NSUInteger index = plex_saved_index(i, saved.count, server[@"diverse"] != nil);
        check(!blood_last_trap_code() && index < saved.count, @"Invalid saved server order.");
        [urls addObject:saved[index]];
    }
    return urls.array;
}
static NSData *routedRequest(NSString *path, NSString *dest, BOOL optional, NSString *resize,
                             double audioStart, uint64_t mediaSize) {
    NSDictionary *server = state[@"server"];
    RouteIO io = {.urls = localRoutes(endpoints(server), dest != nil), .token = server[@"token"], .path = path,
                  .dest = dest, .resize = resize, .audioStart = audioStart, .mediaSize = mediaSize,
                  .playbackID = dest ? NSUUID.UUID.UUIDString : nil};
    const plexcatalog_RouteOptions options = {
        .browsing = browsing, .download = dest != nil, .optional = optional, .thumbnail = resize != nil,
        .audio = audioStart > 0
    };
    plex_server_request((uintptr_t)&io, io.urls.count, &options);
    check(!blood_last_trap_code(), @"Could not complete the server request.");
    if (io.body) prefer(server, io.origin);
    return io.body;
}

// Validate every origin before ranking. A local flag never permits HTTP.
static NSArray *secureURLs(NSDictionary *resource, BOOL *hasLocal) {
    NSMutableArray *urls = [NSMutableArray array];
    NSMutableData *flags = [NSMutableData data];
    for (NSDictionary *conn in resource[@"connections"]) {
        if (![conn isKindOfClass:NSDictionary.class]) continue;
        NSString *uri = str(conn[@"uri"]);
        NSURL *u = [NSURL URLWithString:uri];
        if (![u.scheme isEqual:@"https"] || !u.host.length || u.user || u.password ||
            u.query || u.fragment || u.path.length > 1) continue;
        NSString *url = [uri hasSuffix:@"/"] ? [uri substringToIndex:uri.length-1] : uri;
        [urls addObject:url];
        uint8_t bits = (str(conn[@"local"]).boolValue ? 1 : 0) | (str(conn[@"relay"]).boolValue ? 2 : 0);
        [flags appendBytes:&bits length:1];
    }
    *hasLocal = NO;
    if (!urls.count) return @[];
    __attribute__((objc_precise_lifetime)) NSMutableData *indices =
        [NSMutableData dataWithLength:urls.count * sizeof(uint64_t)];
    uint64_t *order = indices.mutableBytes;
    *hasLocal = plex_discovery_order(flags.bytes, flags.length, order, urls.count);
    check(!blood_last_trap_code(), @"Could not rank server addresses.");
    NSMutableOrderedSet *routes = [NSMutableOrderedSet orderedSet];
    for (NSUInteger i = 0; i < urls.count; i++) {
        check(order[i] < urls.count, @"Invalid server address index.");
        [routes addObject:urls[order[i]]];
    }
    return routes.array;
}

typedef struct {
    NSArray *urls;
    NSString *access, *origin;
    NSData *body;
    NSArray *sections;
} ProbeIO;
uint64_t plex_probe_fetch(uint64_t handle, uint64_t index, const uint8_t *path, size_t len, double timeout) {
    ProbeIO *io = (ProbeIO *)handle;
    io->origin = io->urls[index];
    NSInteger status;
    io->body = transfer([io->origin stringByAppendingString:accountText(path, len)],
                        io->access, @"GET", NO, timeout, &status);
    return io->body.length;
}
void plex_probe_copy(uint64_t handle, uint8_t *bytes, size_t len) {
    ProbeIO *io = (ProbeIO *)handle;
    check(io->body.length == len, @"Invalid probe buffer.");
    [io->body getBytes:bytes length:len];
}
void plex_probe_found(uint64_t handle, const uint8_t *bytes, size_t len) {
    ((ProbeIO *)handle)->sections = decode([NSData dataWithBytes:bytes length:len]);
}

// Keep validated routes and access tokens in native storage while Blood
// filters the ordered section lists. Only selected music servers are saved.
static NSArray *candidates;
static NSDictionary *probed;
uint64_t plex_probe(const uint8_t *bytes, size_t len, double deadline, uint64_t concurrency) {
    candidates = decode([NSData dataWithBytes:bytes length:len]);
    // Only the collector mutates session state. Workers publish their result
    // by index so a fast remote server cannot reorder the library picker.
    NSOperationQueue *queue = [NSOperationQueue new];
    queue.maxConcurrentOperationCount = concurrency;
    queue.suspended = YES;
    NSMutableDictionary *results = [NSMutableDictionary dictionary];
    NSUInteger count = candidates.count;
    __block NSUInteger finished = 0;
    if (count) progress([NSString stringWithFormat:@"Checking music servers (0 of %lu)…", (unsigned long)count]);
    for (NSUInteger i = 0; i < count; i++) {
        NSDictionary *resource = candidates[i];
        BOOL hasLocal;
        NSArray *urls = secureURLs(resource, &hasLocal);
        NSString *access = str(resource[@"accessToken"]);
        NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
            @autoreleasepool {
                ProbeIO io = {.urls = urls, .access = access};
                BOOL found = plex_probe_server((uint64_t)&io, urls.count, deadline);
                check(!blood_last_trap_code(), @"Could not check the server's libraries.");
                @synchronized (results) {
                    if (found) results[@(i)] = @{@"sections":io.sections,
                        @"server":@{@"url":io.origin, @"urls":urls, @"token":access, @"diverse":@YES}};
                    finished++;
                    progress([NSString stringWithFormat:@"Checking music servers (%lu of %lu)…",
                              (unsigned long)finished, (unsigned long)count]);
                }
            }
        }];
        if (hasLocal) op.queuePriority = NSOperationQueuePriorityHigh;
        [queue addOperation:op];
    }
    queue.suspended = NO;
    [queue waitUntilAllOperationsAreFinished];

    NSMutableArray *sections = [NSMutableArray array];
    for (NSUInteger i = 0; i < count; i++) {
        NSDictionary *found = results[@(i)];
        if (!found) fprintf(stderr, "plex: skipped an unavailable server (HTTPS required or discovery timed out).\n");
        [sections addObject:found[@"sections"] ?: @[]];
    }
    probed = results;
    state[@"servers"] = [NSMutableDictionary dictionary];
    reply = encode(sections);
    return reply.length;
}
uint64_t plex_library_id(uint64_t index, const uint8_t *bytes, size_t len) {
    NSString *section = accountText(bytes, len);
    NSDictionary *server = probed[@(index)][@"server"];
    check(server && digits(section), @"Invalid library.");
    NSString *machine = candidates[index][@"clientIdentifier"];
    state[@"servers"][machine] = server;
    reply = [pack(@[state[@"profile"], machine, section]) dataUsingEncoding:NSUTF8StringEncoding];
    return reply.length;
}
void plex_save_libraries(const uint8_t *bytes, size_t len) {
    state[@"libraries"] = [decode([NSData dataWithBytes:bytes length:len]) valueForKey:@"id"];
    if (!staging) commit(Save, NO);
}

// The preview sends one ASCII value per line. Reject EOF mid-line, NUL,
// carriage returns and oversized values before constructing an NSString.
static NSString *signinLine(size_t limit) {
    char line[4096];
    size_t n = 0;
    for (;;) {
        int c = getchar();
        if (c == '\n') break;
        check(c >= '!' && c <= '~' && n < limit && n < sizeof line, @"Invalid sign-in input.");
        line[n++] = (char)c;
    }
    return [[NSString alloc] initWithBytes:line length:n encoding:NSASCIIStringEncoding];
}

static void switchProfile(NSString *uid, NSString *pin) {
    NSData *selection = encode(@{@"uid":uid, @"pin":pin, @"login":state[@"login"] ?: @"",
                                 @"standalone":state[@"standalone"] ?: @""});
    accountResult(plex_select_profile(selection.bytes, selection.length));
}

static void selectProfile(NSString *uid) {
    char input[16] = {0};
    struct termios saved;
    BOOL tty = isatty(STDIN_FILENO);
    if (tty) {
        check(tcgetattr(STDIN_FILENO, &saved) == 0, @"Cannot read terminal settings.");
        struct termios hidden = saved;
        hidden.c_lflag &= ~ECHO;
        check(tcsetattr(STDIN_FILENO, TCSANOW, &hidden) == 0, @"Cannot hide PIN.");
        fprintf(stderr, "Profile PIN (Enter for none): ");
    }
    BOOL gotLine = fgets(input, sizeof input, stdin) != NULL;
    if (tty) {
        tcsetattr(STDIN_FILENO, TCSANOW, &saved);
        fprintf(stderr, "\n");
    }
    check(gotLine && strchr(input, '\n'), @"Expected a PIN or an empty line on stdin.");
    NSString *pin = [[NSString stringWithUTF8String:input] stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
    check(pin != nil, @"Invalid profile or PIN.");
    switchProfile(uid, pin);
}

static void selectLibrary(NSString *key) {
    check([state[@"libraries"] containsObject:key], @"Select a library returned by profile.");
    NSArray *scope = unpack(key, 3);
    state[@"server"] = state[@"servers"][scope[1]];
    state[@"scope"] = scope;
    [state removeObjectsForKeys:@[@"servers", @"libraries"]];
    commit(Save, NO);
}

// No Keychain reads or writes while waiting for the browser or either picker.
// Only selectLibrary commits, after rechecking the original generation.
static void signin(void) {
    check(!isatty(STDIN_FILENO), @"Use a pipe for sign-in input.");
    generation = readGeneration(LOCK_SH);
    check(flock(sessionFD, LOCK_UN) == 0, @"Cannot unlock session.");
    staging = YES;
    login();
    NSString *uid = signinLine(64);
    check(digits(uid) && [stagedProfiles containsObject:uid], @"Invalid Plex profile.");
    switchProfile(uid, signinLine(4));
    selectLibrary(signinLine(4096));
}

static NSString *scoped(NSString *value) {
    return pack([state[@"scope"] arrayByAddingObject:value]);
}
static NSString *local(NSString *opaque) {
    NSArray *a = unpack(opaque, 4);
    check([[a subarrayWithRange:NSMakeRange(0,3)] isEqual:state[@"scope"]], @"Identifier belongs to another library.");
    return a.lastObject;
}
static BOOL matches(NSString *path, NSString *pattern) {
    return [path rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}
static BOOL isArt(NSString *path) {
    if (!path.length) return NO;
    static NSRegularExpression *pattern;
    if (!pattern) pattern = [NSRegularExpression regularExpressionWithPattern:
        @"\\A/(library/metadata/[0-9]+/(thumb|art)|playlists?/[0-9]+/(composite|thumb))(/[0-9]+)?\\z"
        options:0 error:nil];
    return [pattern firstMatchInString:path options:0 range:NSMakeRange(0, path.length)] != nil;
}
// One synchronous catalog call per process. Blood copies each response before
// requesting another. Keep tokens, URL validation and the ID codec native.
uint64_t plex_fetch(const uint8_t *bytes, size_t len, bool optional) {
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
        check([path hasPrefix:@"/library/sections/"] || [path hasPrefix:@"/library/metadata/"] ||
              [path hasPrefix:@"/playlists"],
              @"Invalid catalog request.");
        reply = routedRequest(path, nil, optional, nil, 0, 0);
        check(!reply || reply.length, @"Empty catalog response.");
        return reply.length;
    }
}
uint64_t plex_scope(const uint8_t *bytes, size_t len) {
    @autoreleasepool {
        NSString *value = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
        if (!digits(value) && !isArt(value) &&
            !matches(value, @"\\A(artist|album|playlist|genre):[0-9]+\\z")) return 0;
        reply = [scoped(value) dataUsingEncoding:NSUTF8StringEncoding];
        return reply.length;
    }
}
bool plex_contains_ci(const uint8_t *text, size_t len, const uint8_t *query, size_t queryLen) {
    @autoreleasepool {
        NSString *title = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        NSString *needle = [[NSString alloc] initWithBytes:query length:queryLen encoding:NSUTF8StringEncoding];
        return [title rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound;
    }
}
void plex_copy(uint8_t *bytes, size_t len) {
    check(reply && len == reply.length, @"Invalid catalog buffer.");
    [reply getBytes:bytes length:len];
    reply = nil;
}
void plex_output(const uint8_t *bytes, size_t len) {
    if (workerChild) {
        childData = decode([NSData dataWithBytes:bytes length:len]);
        return;
    }
    if (staging && !stagedProfiles)
        stagedProfiles = [decode([NSData dataWithBytes:bytes length:len]) valueForKey:@"id"];
    check(fwrite(bytes, 1, len, stdout) == len && puts("") >= 0 && fflush(stdout) == 0, @"Cannot write Plex response.");
}
// Playlist preflight and writes stay on the selected origin. Blood
// validates the request and constructs the paths.
static NSTimeInterval playlistPreflightDeadline;
uint64_t plex_playlist_local(const uint8_t *bytes, size_t len) {
    @autoreleasepool {
        NSString *opaque = accountText(bytes, len);
        if (!opaque) return 0;
        reply = [local(opaque) dataUsingEncoding:NSUTF8StringEncoding];
        return reply.length;
    }
}
int64_t plex_playlist_request(const uint8_t *verb, size_t verbLen, const uint8_t *bytes, size_t len) {
    @autoreleasepool {
        check(workerChild, @"Playlist changes require the Plex worker.");
        NSString *method = accountText(verb, verbLen);
        NSString *path = accountText(bytes, len);
        check(path != nil && len <= 65536, @"Invalid playlist request.");
        BOOL get = [method isEqual:@"GET"];
        BOOL post = [method isEqual:@"POST"];
        BOOL put = [method isEqual:@"PUT"];
        check((get && matches(path, @"\\A/(library/metadata/[0-9]+(,[0-9]+)*|playlists/[0-9]+)\\z")) ||
              (post && [path hasPrefix:@"/playlists?type=audio&smart=0&title="]) ||
              (put && matches(path, @"\\A/playlists/[0-9]+/items\\?uri=[a-zA-Z0-9.%_-]+\\z")),
              @"Invalid playlist request.");
        NSDictionary *server = state[@"server"];
        NSString *origin = server[@"url"];
        NSString *token = server[@"token"];
        NSURL *url = origin ? [NSURL URLWithString:[origin stringByAppendingString:path]] : nil;
        check(token.length && url != nil && [url.scheme isEqual:@"https"] && url.host.length &&
              [url.path isEqual:[path componentsSeparatedByString:@"?"].firstObject] &&
              !url.user && !url.password && !url.fragment,
               @"Invalid Plex server.");
        reply = nil;
        NSTimeInterval timeout = get ? playlistPreflightDeadline - NSProcessInfo.processInfo.systemUptime : 15.0;
        if (timeout <= 0) return 0;
#ifdef MOCK
        if (!get && getenv("MOCK_TRACE_PLAYLIST")) {
            NSString *log = [sessionDirectory() stringByAppendingPathComponent:@"playlist.writes"];
            int fd = open(log.fileSystemRepresentation, O_APPEND | O_CREAT | O_WRONLY | O_NOFOLLOW, 0600);
            check(fd >= 0 && write(fd, ".", 1) == 1, @"Cannot count mock playlist writes.");
            close(fd);
        }
#endif
        // Use the selected HTTPS origin directly. The transport rejects redirects.
        NSInteger status = 0;
        reply = transfer(url.absoluteString, token, method, NO, timeout, &status);
        return status;
    }
}
uint64_t plex_playlist_response() {
    return reply ? reply.length : 0;
}
void plex_playlist_fail(const uint8_t *bytes, size_t len, int64_t status) {
    @autoreleasepool {
        if (workerChild && status >= 0) requestStatus = @(status);
        check(NO, accountText(bytes, len));
    }
}
static void changePlaylist(NSArray<NSString *> *args) {
    check(workerChild, @"Playlist changes require the Plex worker.");
    NSArray *scope = state[@"scope"];
    check([scope isKindOfClass:NSArray.class] && scope.count == 3, @"Choose a library first.");
    BOOL append = [args[1] isEqual:@"appendPlaylist"];
    NSData *request = encode(append
        ? @{@"machine":scope[1], @"section":scope[2], @"playlist":args[2], @"song":args[3]}
        : @{@"machine":scope[1], @"section":scope[2], @"title":args[2], @"ids":args[3]});
    playlistPreflightDeadline = NSProcessInfo.processInfo.systemUptime + 15.0;
    int result = append ? plex_append_playlist(request.bytes, request.length) :
        plex_create_playlist(request.bytes, request.length);
    check(result == 1, @"Invalid playlist request.");
}
static void browse(NSArray<NSString *> *args, BOOL members) {
    browsing = YES;
    check(state[@"scope"] != nil, @"Choose a library first.");
    NSString *kind = args[2], *parent = args[3], *key = @"";
    if ([@[@"artist", @"album", @"playlist", @"genre"] containsObject:kind]) {
        NSArray *parts = [local(parent) componentsSeparatedByString:@":"];
        check(parts.count == 2 && [parts.firstObject isEqual:kind] && digits(parts.lastObject),
              @"Invalid group identifier.");
        key = parts.lastObject;
    } else if (!members && [@[@"songAlbum", @"songArtist"] containsObject:kind]) {
        key = local(parent);
        check(digits(key), @"Invalid track identifier.");
    } else {
        check(!members && !parent.length &&
              [@[@"artists", @"albums", @"playlists", @"genres", @"songs"] containsObject:kind],
              @"Invalid browse kind or parent.");
    }
    long long offset = members ? 0 : args[4].longLongValue;
    long long limit = members ? 500 : args[5].longLongValue;
    check(members || (digits(args[4]) && digits(args[5]) && offset <= INT_MAX && limit >= 1 && limit <= 1000),
          @"Expected a nonnegative offset and a limit from 1 to 1000.");
    BOOL genres = [kind isEqual:@"genres"];
    NSData *request = encode(@{@"kind":kind, @"key":key, @"section":state[@"scope"][2],
        @"offset":@(offset), @"limit":@(limit), @"query":members || genres ? @"" : escape(args[6]),
        @"genreQuery":genres ? args[6] : @"", @"whole":@(members)});
    int result = plex_browse(request.bytes, request.length);
    check(result != 2, @"Song group unavailable.");
    check(result == 1, @"Invalid or incomplete browse response.");
}
static NSDictionary *audioPart(NSString *key, double started) {
    check(digits(key), @"Invalid track identifier.");
    NSString *metadata = [@"/library/metadata/" stringByAppendingString:key];
    NSDictionary *c = decode(routedRequest(metadata, nil, NO, nil, started, 0))[@"MediaContainer"];
    check([c isKindOfClass:NSDictionary.class], @"Invalid media server response.");
    NSDictionary *track = [c[@"Metadata"] firstObject];
    check([str(track[@"ratingKey"]) isEqual:key] && [track[@"type"] isEqual:@"track"] &&
          [str(track[@"librarySectionID"] ?: c[@"librarySectionID"]) isEqual:state[@"scope"][2]],
          @"Track is outside the selected library.");
    NSArray *parts = [track[@"Media"] firstObject][@"Part"];
    NSString *part = str([parts firstObject][@"key"]);
    check(parts.count == 1 && matches(part, @"\\A/library/parts/[0-9]+/([0-9]+/)?file(\\.[A-Za-z0-9]+)?\\z"),
          @"No supported original audio part.");
    return parts.firstObject;
}
static void audio(NSString *key, NSString *dest) {
    double started = plex_route_now();
    NSDictionary *part = audioPart(key, started);
    NSString *size = str(part[@"size"]);
    // Part.size includes ID3 tags that Plex may strip from the default response.
    // Use the same original representation for full downloads and every range.
    NSString *original = [part[@"key"] stringByAppendingString:@"?stripTags=0"];
    routedRequest(original, dest, NO, nil, started, digits(size) ? size.longLongValue : 0);
}
#include "stream.inc"
static NSData *jpeg(NSData *data, BOOL thumbnail) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return nil;
    if (thumbnail && [(__bridge NSString *)CGImageSourceGetType(source) isEqual:@"public.jpeg"]) {
        NSDictionary *info = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
        NSUInteger width = [info[(__bridge id)kCGImagePropertyPixelWidth] unsignedIntegerValue];
        NSUInteger height = [info[(__bridge id)kCGImagePropertyPixelHeight] unsignedIntegerValue];
        if (width && height && MAX(width, height) <= 400 &&
            [info[(__bridge id)kCGImagePropertyOrientation] integerValue] <= 1 &&
            CGImageSourceGetStatusAtIndex(source, 0) == kCGImageStatusComplete) {
            CFRelease(source);
            return data;
        }
    }
    NSDictionary *options = @{(__bridge id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
        (__bridge id)kCGImageSourceThumbnailMaxPixelSize:thumbnail ? @400 : @2048,
        (__bridge id)kCGImageSourceCreateThumbnailWithTransform:@YES};
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    if (!image) return nil;
    NSMutableData *jpg = [NSMutableData data];
    CGImageDestinationRef out = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)jpg, CFSTR("public.jpeg"), 1, NULL);
    check(out != NULL, @"Cannot encode artwork.");
    CGImageDestinationAddImage(out, image, NULL);
    BOOL ok = CGImageDestinationFinalize(out);
    CFRelease(out);
    CGImageRelease(image);
    return ok ? jpg : nil;
}

// Plex resolves the relative path on its own server. Never embed an absolute
// source URL, arbitrary query parameters or credentials in this request.
static NSData *smallArtwork(NSString *path) {
    NSString *resize = [@"/photo/:/transcode?width=400&height=400&minSize=0&upscale=0&url="
        stringByAppendingString:escape(path)];
    return routedRequest(path, nil, NO, resize, 0, 0);
}
static void cover(NSString *path, NSString *dest, BOOL thumbnail) {
    check(isArt(path), @"Invalid artwork identifier.");
    NSData *jpg = thumbnail ? smallArtwork(path) : jpeg(routedRequest(path, nil, NO, nil, 0, 0), NO);
    check(jpg && [jpg writeToFile:dest atomically:YES], @"Cannot save artwork.");
}

// Only these commands may run with a worker's selected-library snapshot.
static BOOL readCommand(NSArray *args) {
    if (![args isKindOfClass:NSArray.class] || !args.count) return NO;
    for (id arg in args) if (![arg isKindOfClass:NSString.class]) return NO;
    if ([args[0] isEqual:@"browse"]) return args.count == 6;
    if ([args[0] isEqual:@"playlistTargets"]) return args.count == 1;
    if ([args[0] isEqual:@"stream"] || [args[0] isEqual:@"resource"]) return args.count == 2;
    if ([args[0] isEqual:@"listen"]) return args.count == 3;
    return args.count == 3 && [@[@"members", @"audio", @"thumbnail", @"cover"] containsObject:args[0]];
}
static BOOL writeCommand(NSArray *args) {
    if (![args isKindOfClass:NSArray.class] || args.count != 3) return NO;
    for (id arg in args) if (![arg isKindOfClass:NSString.class]) return NO;
    return [args[0] isEqual:@"createPlaylist"] || [args[0] isEqual:@"appendPlaylist"];
}
static void runRead(NSArray *args) {
    NSString *cmd = args[1];
    check(state[@"scope"] != nil, @"Choose a library first.");
    if ([cmd isEqual:@"createPlaylist"] || [cmd isEqual:@"appendPlaylist"]) changePlaylist(args);
    else if ([cmd isEqual:@"playlistTargets"]) {
        check(workerChild, @"Playlist targets require the Plex worker.");
        browsing = YES;
        check(plex_playlist_targets() == 1, @"Invalid or incomplete playlist response.");
    }
    else if ([cmd isEqual:@"browse"]) browse(args, NO);
    else if ([cmd isEqual:@"members"]) browse(args, YES);
    else if ([cmd isEqual:@"resource"]) {
        check(workerChild, @"Resources require a worker.");
        resourceTrack(audioPart(local(args[2]), plex_route_now()));
    } else if ([cmd isEqual:@"stream"]) {
        check(workerChild, @"Streaming requires a worker.");
        streamTrack(audioPart(local(args[2]), plex_route_now()));
    }
    else {
        BOOL dir = NO;
        check([args[3] length] && (![NSFileManager.defaultManager fileExistsAtPath:args[3] isDirectory:&dir] || !dir),
              @"Expected a destination file.");
        if ([cmd isEqual:@"audio"]) audio(local(args[2]), args[3]);
        else if ([cmd isEqual:@"listen"]) {
            double start = plex_route_now();
            NSDictionary *part = audioPart(local(args[2]), start);
            routedRequest(part[@"key"], args[3], NO, nil, start, 0);
        }
        else cover(local(args[2]), args[3], thumbnailCommand);
    }
}

#include "worker.inc"

int main(int argc, const char **argv) {
    (void)argv;
    @autoreleasepool {
        @try {
            NSArray *args = NSProcessInfo.processInfo.arguments;
            showProgress = [NSProcessInfo.processInfo.environment[@"POCKET_PROGRESS"] isEqual:@"1"];
            NSString *cmd = argc > 1 ? args[1] : @"";
            if (argc == 3 && [cmd isEqual:@"worker"] && [args[2] isEqual:@"--authorize"]) {
                interactiveWorker = YES;
                return worker();
            }
            if (argc == 2 && [cmd isEqual:@"worker"]) return worker();
            if (argc == 2 && [cmd isEqual:@"--worker-child"]) return child();
#ifdef POCKET_BROKER
            check(argc == 2 && ([cmd isEqual:@"signin"] || [cmd isEqual:@"logout"]), @"Use Pocket to connect.");
#endif
            thumbnailCommand = [cmd isEqual:@"thumbnail"];
            BOOL artwork = thumbnailCommand || [cmd isEqual:@"cover"];
            if (argc == 4 && artwork) acquireCoverSlot(thumbnailCommand);
            sessionFD = openLock(@"lock");
            if (argc == 2 && [cmd isEqual:@"signin"]) { signin(); return 0; }
            if (argc == 2 && [cmd isEqual:@"logout"]) { commit(Clear, YES); return 0; }
            snapshot();
            if (argc == 2 && [cmd isEqual:@"login"]) login();
            else if (argc == 3 && [cmd isEqual:@"profile"]) selectProfile(args[2]);
            else if (argc == 3 && [cmd isEqual:@"library"]) selectLibrary(args[2]);
            else if (readCommand([args subarrayWithRange:NSMakeRange(1, args.count - 1)])) runRead(args);
            else if (argc == 2 && [cmd isEqual:@"catalog"]) {
                check(state[@"scope"] != nil, @"Choose a library first.");
                NSData *section = [state[@"scope"][2] dataUsingEncoding:NSUTF8StringEncoding];
                check(plex_catalog(section.bytes, section.length) == 1, @"Invalid or incomplete catalog page.");
            }
            else check(NO, @"Usage: plex worker | signin | login | profile ID | library ID | browse KIND PARENT OFFSET LIMIT QUERY | members KIND PARENT | catalog | audio ID DEST | cover ART DEST | thumbnail ART DEST | logout");
        } @catch (NSException *exception) {
            check(NO, @"Unexpected response or invalid argument.");
        }
    }
    return 0;
}
