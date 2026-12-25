#import "Jobs.h"
#import "pocket.h"

static NSString *directory(NSSearchPathDirectory type) {
#ifdef POCKET_TEST
    (void)type;
    NSString *root = NSProcessInfo.processInfo.environment[@"MOCK_DIR"];
    if (!root.length) abort();
#else
    NSString *root = NSSearchPathForDirectoriesInDomains(type, NSUserDomainMask, YES).firstObject;
#endif
    NSString *path = [root stringByAppendingPathComponent:@"Pocket Music"];
    [NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES
                                            attributes:@{NSFilePosixPermissions:@0700} error:nil];
    return path;
}
NSString *PocketCache(void) { return directory(NSCachesDirectory); }
NSString *PocketSupport(void) { return directory(NSApplicationSupportDirectory); }
id PocketJSON(NSData *data) { return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil; }
NSData *PocketData(id value) { return [NSJSONSerialization dataWithJSONObject:value options:0 error:nil]; }
static id fail(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"Pocket" code:1 userInfo:@{NSLocalizedDescriptionKey:message}];
    return nil;
}
#import "PlexSession.h"
static NSData *launch(NSString *name, NSArray<NSString *> *args, NSString *input, void (^progress)(NSString *), NSError **error) {
    if ([name isEqual:@"plex"]) {
        if ([@[@"audio",@"cover",@"thumbnail",@"members",@"browse"] containsObject:args.firstObject])
            return sessionRequest(args,nil,error);
        if ([@[@"login",@"logout",@"profile",@"library"] containsObject:args.firstObject]) PocketEndSession();
    }
    BOOL broker = [name isEqual:@"convert"] && [args.firstObject isEqual:@"prepare"];
    NSTask *task = [NSTask new];
    NSString *folder = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
    task.executableURL = [NSURL fileURLWithPath:[folder stringByAppendingPathComponent:name]];
    task.arguments = args;
    if (progress || broker) {
        NSMutableDictionary *env = NSProcessInfo.processInfo.environment.mutableCopy;
        if (progress) env[@"POCKET_PROGRESS"] = @"1";
        if (broker) env[@"POCKET_BROKER"] = @"1";
        task.environment = env;
    }
    NSPipe *out = NSPipe.pipe, *err = NSPipe.pipe, *in = NSPipe.pipe;
    task.standardOutput = out;
    task.standardError = err;
    task.standardInput = in;
    if (![task launchAndReturnError:error]) return nil;
    if (broker) fcntl(in.fileHandleForWriting.fileDescriptor,F_SETNOSIGPIPE,1);
    __block NSError *fetchError;
    NSMutableData *log = [NSMutableData data];
    dispatch_group_t drain = dispatch_group_create();
    dispatch_group_async(drain, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableData *pending = [NSMutableData data];
        NSData *chunk;
        while ((chunk = err.fileHandleForReading.availableData).length) @autoreleasepool {
            [pending appendData:chunk];
            const unsigned char *lf;
            while ((lf = memchr(pending.bytes,'\n',pending.length))) {
                NSUInteger count = lf - (const unsigned char *)pending.bytes;
                NSString *line = [[NSString alloc] initWithBytes:pending.bytes length:count encoding:NSUTF8StringEncoding];
                NSString *prefix = @"POCKET_PROGRESS:";
                if (broker && [line hasPrefix:@"POCKET_FETCH:"]) {
                    NSArray *fetch = PocketJSON([[line substringFromIndex:@"POCKET_FETCH:".length] dataUsingEncoding:NSUTF8StringEncoding]);
                    BOOL allowed = [fetch isKindOfClass:NSArray.class] && fetch.count == 3 &&
                        [@[@"audio",@"cover"] containsObject:fetch.firstObject];
                    BOOL ok = allowed && sessionRequest(fetch,nil,&fetchError) != nil;
                    [in.fileHandleForWriting writeData:[(ok ? @"1\n" : @"0\n") dataUsingEncoding:NSUTF8StringEncoding] error:nil];
                } else if (progress && [line hasPrefix:prefix]) {
                    progress([line substringFromIndex:prefix.length]);
                } else [log appendBytes:pending.bytes length:count+1];
                [pending replaceBytesInRange:NSMakeRange(0,count+1) withBytes:NULL length:0];
            }
        }
        [log appendData:pending];
    });
    if (input) [in.fileHandleForWriting writeData:[input dataUsingEncoding:NSUTF8StringEncoding] error:nil];
    if (!broker) [in.fileHandleForWriting closeFile];
    NSData *data = [out.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    dispatch_group_wait(drain, DISPATCH_TIME_FOREVER);
    if (broker) [in.fileHandleForWriting closeFile];
    if (fetchError) return fail(error,fetchError.localizedDescription);
    if (task.terminationStatus) {
        NSString *msg = [[NSString alloc] initWithData:log encoding:NSUTF8StringEncoding];
        return fail(error, msg.length ? msg : [name stringByAppendingString:@" could not complete the operation."]);
    }
    return data;
}
NSData *PocketTool(NSString *name, NSArray<NSString *> *args, NSString *input, NSError **error) {
    return launch(name,args,input,nil,error);
}
NSData *PocketPlex(NSArray<NSString *> *args, NSString *input, void (^progress)(NSString *), NSError **error) {
    return launch(@"plex",args,input,progress,error);
}
NSData *PocketPage(NSArray<NSString *> *args, NSProgress *request, NSError **error) {
    if (request.cancelled) return nil;
    return sessionRequest(args,request,error);
}

static NSString *digest(NSData *data) {
    if (!data) return nil;
    uint8_t hex[64] = {};
    pocket_job_digest(data.bytes,data.length,hex,sizeof hex);
    if (blood_last_trap_code() || !hex[0]) return nil;
    return [[NSString alloc] initWithBytes:hex length:sizeof hex encoding:NSASCIIStringEncoding];
}
NSString *PocketPagePath(NSArray *args, NSString *library) {
    if (!library.length || [args.lastObject length] || ![args[3] isEqual:@"0"] || [args[2] length]) return nil;
    NSString *dir = [PocketCache() stringByAppendingPathComponent:@"pages-v1"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
        attributes:@{NSFilePosixPermissions:@0700} error:nil];
    NSString *key = digest(PocketData(@[library,args]));
    return key ? [dir stringByAppendingPathComponent:key] : nil;
}
#ifndef POCKET_TEST
static NSString *database(NSString *path) {
    return [path stringByAppendingPathComponent:@"iPod_Control/iTunes/iTunesDB"];
}
#endif
BOOL PocketPending(NSString *mount) {
    if (!mount) return NO;
    NSString *pending = [mount stringByAppendingPathComponent:@"iPod_Control/.plex-sync-pending/format"];
    return [NSFileManager.defaultManager fileExistsAtPath:pending];
}
NSArray *PocketDevices(void) {
#ifdef POCKET_TEST
    NSString *mock = NSProcessInfo.processInfo.environment[@"MOCK_DIR"];
    return mock ? @[[mock stringByAppendingPathComponent:@"Mock iPod"]] : @[];
#else
    NSMutableArray *volumes = [NSMutableArray array];
    for (NSURL *url in [NSFileManager.defaultManager mountedVolumeURLsIncludingResourceValuesForKeys:@[NSURLVolumeIsLocalKey]
        options:NSVolumeEnumerationSkipHiddenVolumes]) {
        NSNumber *local = nil;
        if (![url getResourceValue:&local forKey:NSURLVolumeIsLocalKey error:nil] || !local.boolValue) continue;
        if ([NSFileManager.defaultManager fileExistsAtPath:database(url.path)] || PocketPending(url.path))
            [volumes addObject:url.path];
    }
    return volumes;
#endif
}
static NSString *identity(NSString *mount) {
    NSData *data = PocketTool(@"ipod", @[@"identity", mount], nil, NULL);
    return data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}
NSDictionary *PocketInspect(NSString *mount, NSError **error) {
    NSData *info = PocketTool(@"ipod", @[@"inspect", mount], nil, error);
    if (!info) return nil;
    NSString *token = PocketJSON(info)[@"token"];
    if (![token isKindOfClass:NSString.class] || !token.length) return fail(error, @"Missing iPod review token.");
    NSMutableData *output = [NSMutableData dataWithLength:2 * info.length + 128];
    NSUInteger size = pocket_job_inspect(info.bytes,info.length,output.mutableBytes,output.length);
    if (blood_last_trap_code() || !size) return fail(error, @"Unexpected iPod database response.");
    if (size > output.length) {
        output.length = size;
        NSUInteger written = pocket_job_inspect(info.bytes,info.length,output.mutableBytes,size);
        if (blood_last_trap_code() || written != size)
            return fail(error, @"Unexpected iPod database response.");
    }
    output.length = size;
    NSMutableDictionary *inventory = [PocketJSON(output) mutableCopy];
    if (!inventory) return fail(error, @"Unexpected iPod database response.");
    NSDictionary *fs = [NSFileManager.defaultManager attributesOfFileSystemForPath:mount error:error];
    if (!fs || ![token isEqual:identity(mount)]) return fail(error, @"The device changed. Review it again.");
    [inventory addEntriesFromDictionary:@{@"mount":mount,@"free":fs[NSFileSystemFreeSize],@"token":token}];
    return inventory;
}

static NSDictionary *prepare(NSDictionary *track, NSError **error) {
    NSString *folder = PocketCache();
    NSString *meta = [folder stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    if (![PocketData(track) writeToFile:meta options:NSDataWritingAtomic error:error]) return nil;
    NSData *data = PocketTool(@"convert", @[@"prepare",meta,folder], nil, error);
    [NSFileManager.defaultManager removeItemAtPath:meta error:nil];
    if (!data) return nil;
    NSDictionary *result = PocketJSON(data);
    if (![result isKindOfClass:NSDictionary.class] || ![result[@"id"] isEqual:track[@"id"]] ||
        ![result[@"path"] isKindOfClass:NSString.class] || ![result[@"path"] length])
        return fail(error,@"Invalid response from the audio converter.");
    return result;
}
BOOL PocketSync(NSDictionary *plan, void (^status)(NSString *), NSError **error) {
    return PocketTransfer(plan,nil,status,error);
}
BOOL PocketTransfer(NSDictionary *plan, NSProgress *progress, void (^status)(NSString *), NSError **error) {
    NSString *mount = plan[@"mount"];
    NSDictionary *device = PocketInspect(mount,error);
    if (!device) return NO;
    if (![plan[@"token"] isEqual:device[@"token"]]) {
        fail(error, @"The iPod changed. Review your sync again.");
        return NO;
    }
    NSArray *tracks = plan[@"tracks"];
    if (![tracks isKindOfClass:NSArray.class]) {
        fail(error,@"Invalid sync plan.");
        return NO;
    }
    if (progress.cancelled) return NO;
    NSData *request = PocketData(@{@"ids":device[@"ids"], @"tracks":tracks});
    NSMutableData *steps = [NSMutableData dataWithLength:tracks.count * sizeof(uint64_t)];
    int valid = pocket_job_transfer(request.bytes,request.length,steps.mutableBytes,tracks.count);
    if (blood_last_trap_code() || valid != 1) {
        fail(error,@"Invalid sync plan.");
        return NO;
    }
    NSMutableArray *entries = [NSMutableArray array];
    for (NSUInteger index = 0; index < tracks.count; ++index) {
        if (progress.cancelled) return NO;
        NSDictionary *track = tracks[index];
        NSUInteger count = ((const uint64_t *)steps.bytes)[index];
        if (!count) {
            NSMutableDictionary *existing = [track mutableCopy];
            existing[@"path"] = existing[@"art"] = @"";
            [entries addObject:existing];
        } else {
            status([NSString stringWithFormat:@"Preparing %lu of %@  ·  %@", count, plan[@"additions"], track[@"title"]]);
            NSError *failure = nil;
            NSDictionary *ready;
            @autoreleasepool { ready = prepare(track,&failure); }
            if (!ready) {
                if (error) *error = failure;
                return NO;
            }
            [entries addObject:ready];
            progress.completedUnitCount = count;
        }
    }
    if (![plan[@"token"] isEqual:identity(mount)]) {
        fail(error, @"iPod disconnected or changed. Prepared tracks are cached for next time.");
        return NO;
    }
    // Serialize the last cancellation check and transition to the non-cancellable
    // write phase with the button on the main thread.
    if (progress) {
        dispatch_sync(dispatch_get_main_queue(), ^{ progress.cancellable = NO; });
        if (progress.cancelled) return NO;
    }
    status(@"Writing to iPod — keep it connected.");
    NSString *file = [PocketCache() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSData *manifest = PocketData(@{@"token":plan[@"token"], @"tracks":entries});
    if (![manifest writeToFile:file options:NSDataWritingAtomic error:error]) return NO;
    NSData *result = PocketTool(@"ipod", @[@"sync",mount,file], nil, error);
    [NSFileManager.defaultManager removeItemAtPath:file error:nil];
    return result != nil;
}
