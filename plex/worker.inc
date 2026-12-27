#include <poll.h>

// The CLI's Blood callbacks, media slots and fatal error paths are process
// scoped. Keep them in short-lived children; only this broker opens Keychain.
static int child(void) {
    workerChild = YES;
    showProgress = NO;
    size_t length;
    char *line = fgetln(stdin, &length);
    check(line && length && line[length - 1] == '\n', @"Missing worker request.");
    NSDictionary *packet = decode([NSData dataWithBytes:line length:length]);
    NSArray *args = packet[@"args"];
    BOOL write = writeCommand(args);
    check(write || readCommand(args), @"Invalid worker command.");
    // The broker keeps stdin open as a lifeline. Never outlive a killed app's
    // broker while waiting for a slot, transferring media or holding the write lock.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if ([args[0] isEqual:@"stream"]) {
            char command[128];
            while (fgets(command, sizeof command, stdin)) {
                long long position;
                int play;
                if (sscanf(command, "%d %lld", &play, &position) == 2)
                    dispatch_async(dispatch_get_main_queue(), ^{ streamControl(play, position); });
            }
        } else (void)getchar();
        _exit(1);
    });
    thumbnailCommand = [args[0] isEqual:@"thumbnail"];
    if (thumbnailCommand || [args[0] isEqual:@"cover"]) acquireCoverSlot(thumbnailCommand);
    sessionFD = openLock(@"lock");
    uint64_t current = readGeneration(LOCK_SH);
    if (!write) flock(sessionFD, LOCK_UN);
    check(current == [packet[@"generation"] unsignedLongLongValue], @"Session changed. Restart the worker.");
    state = [packet[@"session"] mutableCopy];
    NSArray *urls = endpoints(state[@"server"]);
    if (write) {
        // The broker may have exited while this child was acquiring the lock.
        struct pollfd lifeline = {.fd = STDIN_FILENO, .events = POLLIN};
        if (poll(&lifeline, 1, 0) != 0) _exit(1);
    }
    // Keep selection stable through the write; other readers can share the lock.
    runRead([@[@"plex"] arrayByAddingObjectsFromArray:args]);
    if (write) flock(sessionFD, LOCK_UN);
    output(@{@"data":childData ?: NSNull.null, @"endpoint":@([urls indexOfObject:state[@"server"][@"url"]])});
    return 0;
}

@interface WorkerJob : NSObject
@property NSTask *task;
@property BOOL cancelled;
@property BOOL started;
@property BOOL write;
@property (weak) NSOperation *operation;
@property NSNumber *key;
@property NSNumber *requestStatus;
@property NSFileHandle *control;
@property BOOL streaming;
@end
@implementation WorkerJob
@end

// Serialize flock on the shared descriptor, including the initial lazy load.
// Never send login/profile-switch credentials or an entire account snapshot.
static NSDictionary *workerSession(void) {
    static BOOL attempted;
    static NSString *loadFailure;
    @synchronized (WorkerJob.class) {
        @try {
            if (!attempted) {
                attempted = YES;
                sessionFD = openLock(@"lock");
                // The first read can migrate the legacy item. Serialize it
                // against logout, account selection and other first reads.
                generation = readGeneration(LOCK_EX);
                @try { store(Load); }
                @catch (NSException *exception) {
                    if ([exception.name isEqual:@"PlexWorkerError"]) loadFailure = exception.reason;
                    @throw;
                }
            } else {
                if (loadFailure) check(NO, loadFailure);
                check(state != nil, @"Session unavailable. Restart the worker.");
                check(readGeneration(LOCK_SH) == generation, @"Session changed. Restart the worker.");
            }
            check(state[@"server"] && state[@"scope"] && state[@"client"], @"Choose a library first.");
            return @{@"client":state[@"client"], @"scope":state[@"scope"], @"server":state[@"server"]};
        } @finally {
            if (sessionFD >= 0) flock(sessionFD, LOCK_UN);
        }
    }
}

// A path alone can be replaced during an app update. Verify the running
// child's code directory hash before releasing the private stdin payload.
static NSData *codeHash(pid_t pid) {
    SecCodeRef code = NULL;
    NSDictionary *attrs = @{(__bridge id)kSecGuestAttributePid:@(pid)};
    OSStatus result = pid == getpid() ? SecCodeCopySelf(kSecCSDefaultFlags, &code) :
        SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attrs, kSecCSDefaultFlags, &code);
    if (result != errSecSuccess) return nil;
    CFDictionaryRef info = NULL;
    SecCodeCopySigningInformation((SecStaticCodeRef)code, kSecCSSigningInformation, &info);
    CFRelease(code);
    NSDictionary *signing = CFBridgingRelease(info);
    return signing[(__bridge id)kSecCodeInfoUnique];
}

static void sendReply(NSNumber *, id, NSString *);
static id runJob(WorkerJob *job, NSArray *args) {
    NSDictionary *session = workerSession();
    if ([args.firstObject isEqual:@"authorize"]) return NSNull.null;
    if ([args.firstObject isEqual:@"scope"]) return pack(session[@"scope"]);
    NSMutableData *packet = [encode(@{@"session":session, @"generation":@(generation), @"args":args}) mutableCopy];
    [packet appendBytes:"\n" length:1];
    char path[PROC_PIDPATHINFO_MAXSIZE];
    check(proc_pidpath(getpid(), path, sizeof path) > 0, @"Cannot locate helper.");
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    task.arguments = @[@"--worker-child"];
    NSPipe *input = [NSPipe pipe], *result = [NSPipe pipe];
    task.standardInput = input;
    task.standardOutput = result;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    @try {
        @synchronized (job) {
            check(!job.cancelled, @"Cancelled.");
            check([task launchAndReturnError:nil], @"Cannot launch helper.");
            job.task = task;
            job.started = YES;
        }
        static NSData *identity;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ identity = codeHash(getpid()); });
        check([identity isEqual:codeHash(task.processIdentifier)], @"Cannot verify helper identity.");
        check([input.fileHandleForWriting writeData:packet error:nil], @"Cannot send helper request.");
        if ([args.firstObject isEqual:@"stream"]) {
            @synchronized (job) { job.control = input.fileHandleForWriting; }
            FILE *events = fdopen(dup(result.fileHandleForReading.fileDescriptor), "r");
            check(events != NULL, @"Cannot open playback channel.");
            @try {
                size_t size;
                char *line;
                while ((line = fgetln(events, &size))) @autoreleasepool {
                    NSDictionary *event = decode([NSData dataWithBytes:line length:size]);
                    if (event[@"error"]) check(NO, event[@"error"]);
                    if (event[@"data"]) return event[@"data"];
                    check(event[@"stream"], @"Invalid playback event.");
                    sendReply(job.key, event, nil);
                }
                check(NO, @"Playback stopped unexpectedly.");
            } @finally {
                fclose(events);
            }
        }
        NSData *bytes = [result.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
        [task waitUntilExit];
        NSDictionary *response = bytes.length ? decode(bytes) : nil;
        check([response isKindOfClass:NSDictionary.class], @"Helper exited without a response.");
        job.requestStatus = response[@"requestStatus"];
        check(task.terminationStatus == 0 && response[@"data"], response[@"error"] ?: @"Helper request failed.");
        NSArray *urls = endpoints(session[@"server"]);
        NSUInteger index = [response[@"endpoint"] unsignedIntegerValue];
        @try {
            @synchronized (WorkerJob.class) {
                workerSession(); // reject a result that raced logout or another selection
                if (index && index < urls.count) prefer(state[@"server"], urls[index]);
            }
        } @catch (NSException *exception) {
            if (job.write && [exception.name isEqual:@"PlexWorkerError"]) {
                check(NO, [args.firstObject isEqual:@"appendPlaylist"]
                    ? @"Plex added the song, but the session changed. Check Plex before trying again."
                    : @"Plex created the playlist, but the session changed. Check Plex before trying again.");
            }
            @throw;
        }
        return response[@"data"];
    } @finally {
        [input.fileHandleForWriting closeFile];
        @synchronized (job) {
            if (task.running) [task terminate];
            job.task = nil;
        }
    }
}

static void sendResult(NSNumber *key, id data, NSString *error, NSNumber *status) {
    NSDictionary *response = error ? @{@"id":key ?: NSNull.null, @"ok":@NO, @"error":error} :
                                      @{@"id":key, @"ok":@YES, @"data":data};
    if ([error isEqual:approvalNeeded])
        response = @{@"id":key, @"ok":@NO, @"error":error, @"needsApproval":@YES};
    else if (error && status)
        response = @{@"id":key, @"ok":@NO, @"error":error, @"requestStatus":status};
    @synchronized (NSFileHandle.class) {
        output(response);
        if (fflush(stdout) || ferror(stdout)) _exit(1);
    }
}

static void sendReply(NSNumber *key, id data, NSString *error) {
    sendResult(key, data, error, nil);
}

static BOOL validID(id key) {
    return [key isKindOfClass:NSNumber.class] && digits([key stringValue]) &&
        CFGetTypeID((__bridge CFTypeRef)key) != CFBooleanGetTypeID();
}
static int worker(void) {
    workerParent = YES;
    sessionFD = -1;
    signal(SIGPIPE, SIG_IGN);
    NSOperationQueue *queue = [NSOperationQueue new];
    // Eight background requests leave capacity for playback and browsing.
    queue.maxConcurrentOperationCount = 10;
    NSMutableDictionary<NSNumber *, WorkerJob *> *jobs = [NSMutableDictionary dictionary];
    BOOL awaitingApproval = interactiveWorker;
    size_t length;
    char *line;
    while ((line = fgetln(stdin, &length))) @autoreleasepool {
        id msg = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:line length:length] options:0 error:nil];
        if (![msg isKindOfClass:NSDictionary.class]) msg = nil;
        if (validID(msg[@"control"])) {
            WorkerJob *job;
            @synchronized (jobs) { job = jobs[msg[@"control"]]; }
            if (job && validID(msg[@"play"]) && validID(msg[@"seek"])) {
                NSString *line = [NSString stringWithFormat:@"%d %lld\n", [msg[@"play"] boolValue],
                                  [msg[@"seek"] longLongValue]-1];
                @synchronized (job) {
                    [job.control writeData:[line dataUsingEncoding:NSASCIIStringEncoding] error:nil];
                }
            }
            continue;
        }
        if (validID(msg[@"cancel"])) {
            NSNumber *key = msg[@"cancel"];
            BOOL queued = NO;
            @synchronized (jobs) {
                WorkerJob *job = jobs[key];
                if (!job) continue;
                @synchronized (job) {
                    // A launched write may already have a result en route even
                    // after runJob clears the child task. Let it publish that result.
                    if (job.write && job.started && !job.task.running) continue;
                    job.cancelled = YES;
                    if (!job.task) {
                        queued = YES;
                        [job.operation cancel];
                        [jobs removeObjectForKey:key];
                    } else if (job.task.running) [job.task terminate];
                }
            }
            if (queued) sendReply(key, nil, @"Cancelled.");
            continue;
        }
        NSNumber *key = validID(msg[@"id"]) ? msg[@"id"] : nil;
        NSArray *args = msg[@"args"];
        BOOL allowed = awaitingApproval ? [args isEqual:@[@"authorize"]] :
            ([args isEqual:@[@"scope"]] || readCommand(args) || writeCommand(args));
        if (!key || !allowed) {
            sendReply(key, nil, @"Invalid worker request.");
            continue;
        }
        awaitingApproval = NO;
        WorkerJob *job = [WorkerJob new];
        job.key = key;
        job.streaming = [args.firstObject isEqual:@"stream"];
        job.write = writeCommand(args);
        @synchronized (jobs) {
            if (jobs[key] || jobs.count >= 256) {
                sendReply(key, nil, @"Duplicate request or worker queue full.");
                continue;
            }
            jobs[key] = job;
        }
        NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
            @autoreleasepool {
                id data = nil;
                NSString *error = nil;
                @try {
                    @synchronized (job) { check(!job.cancelled, @"Cancelled."); }
                    data = runJob(job, args);
                } @catch (NSException *e) {
                    error = [e.name isEqual:@"PlexWorkerError"] ? e.reason : @"Helper request failed.";
                }
                @synchronized (jobs) {
                    // Cancellation may have already replied before launch.
                    if (jobs[key] != job) return;
                    [jobs removeObjectForKey:key];
                }
                @synchronized (job) {
                    // A verified write result is final; otherwise cancellation
                    // after launch leaves a non-idempotent write uncertain.
                    if (job.cancelled && !(job.write && data != nil)) {
                        error = @"Cancelled.";
                        if (job.write && job.started) {
                            error = [args.firstObject isEqual:@"appendPlaylist"]
                                ? @"Cancelled. The song may have been added. Check Plex before trying again."
                                : @"Cancelled. The playlist request outcome is uncertain and the playlist may have been created. Check Plex before trying again.";
                        }
                        job.requestStatus = nil;
                    }
                }
                sendResult(key, data, error, job.requestStatus);
            }
        }];
        job.operation = op;
        [queue addOperation:op];
    }
    @synchronized (jobs) {
        for (WorkerJob *job in jobs.allValues) @synchronized (job) {
            if (!job.streaming) continue;
            job.cancelled = YES;
            if (job.task.running) [job.task terminate];
        }
    }
    [queue waitUntilAllOperationsAreFinished];
    return 0;
}
