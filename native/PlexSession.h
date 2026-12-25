// Private app-to-helper pipes. Only the helper holds Plex credentials.
// The serial queue owns the process and pending table; reading responses
// off that queue lets page changes cancel a slow request immediately.
#include <fcntl.h>

typedef void (^PocketReply)(NSDictionary *);
static NSTask *worker;
static NSFileHandle *workerInput;
static NSMutableDictionary<NSNumber *,PocketReply> *pendingReplies;
static uint64_t requestSerial;
static dispatch_queue_t sessionQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("pocket.plex.session",DISPATCH_QUEUE_SERIAL);
        pendingReplies = [NSMutableDictionary dictionary];
    });
    return queue;
}
static void shutdownSession(void) {
    [workerInput closeFile];
    workerInput = nil;
    if (worker.running) [worker terminate];
    worker = nil;
    for (PocketReply reply in pendingReplies.allValues) reply(nil);
    [pendingReplies removeAllObjects];
}
void PocketEndSession(void) {
    dispatch_sync(sessionQueue(), ^{ shutdownSession(); });
}
static void sendCommand(NSDictionary *message) {
    NSMutableData *data = PocketData(message).mutableCopy;
    [data appendBytes:"\n" length:1];
    if (![workerInput writeData:data error:nil]) shutdownSession();
}
static BOOL startSession(BOOL authorize) {
    if (!authorize && worker.running) return YES;
    shutdownSession();
    NSTask *task = [NSTask new];
    NSString *dir = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
    task.executableURL = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"plex"]];
    task.arguments = authorize ? @[@"worker",@"--authorize"] : @[@"worker"];
    NSPipe *input = NSPipe.pipe, *output = NSPipe.pipe;
    task.standardInput = input;
    task.standardOutput = output;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return NO;
    worker = task;
    workerInput = input.fileHandleForWriting;
    fcntl(workerInput.fileDescriptor,F_SETNOSIGPIPE,1);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        NSMutableData *buffer = [NSMutableData data];
        NSData *chunk;
        while ((chunk = output.fileHandleForReading.availableData).length) @autoreleasepool {
            [buffer appendData:chunk];
            const unsigned char *lf;
            while ((lf = memchr(buffer.bytes,'\n',buffer.length))) {
                NSUInteger length = lf - (const unsigned char *)buffer.bytes;
                NSDictionary *result = PocketJSON([buffer subdataWithRange:NSMakeRange(0,length)]);
                [buffer replaceBytesInRange:NSMakeRange(0,length+1) withBytes:NULL length:0];
                dispatch_async(sessionQueue(), ^{
                    if (worker != task) return;
                    if (![result isKindOfClass:NSDictionary.class] || ![result[@"id"] isKindOfClass:NSNumber.class]) {
                        shutdownSession();
                        return;
                    }
                    PocketReply reply = pendingReplies[result[@"id"]];
                    [pendingReplies removeObjectForKey:result[@"id"]];
                    if ([result[@"needsApproval"] boolValue]) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [NSNotificationCenter.defaultCenter postNotificationName:@"PocketNeedsApproval" object:nil];
                        });
                    }
                    if (reply) reply(result);
                });
            }
        }
        dispatch_async(sessionQueue(), ^{ if (worker == task) shutdownSession(); });
    });
    return YES;
}
static NSData *sessionRequest(NSArray *args, NSProgress *request, NSError **error) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSDictionary *response;
    dispatch_async(sessionQueue(), ^{
        if (request.cancelled || !startSession([args isEqual:@[@"authorize"]])) { dispatch_semaphore_signal(done); return; }
        NSNumber *key = @(++requestSerial);
        pendingReplies[key] = ^(NSDictionary *reply) {
            response = reply;
            dispatch_semaphore_signal(done);
        };
        request.cancellationHandler = ^{
            dispatch_async(sessionQueue(), ^{
                PocketReply reply = pendingReplies[key];
                if (!reply) return;
                [pendingReplies removeObjectForKey:key];
                sendCommand(@{@"cancel":key});
                reply(nil);
            });
        };
        sendCommand(@{@"id":key,@"args":args});
    });
    dispatch_semaphore_wait(done,DISPATCH_TIME_FOREVER);
    request.cancellationHandler = nil;
    if (![response[@"ok"] boolValue])
        return fail(error,response[@"error"] ?: @"Plex session interrupted. Try again.");
    id body = response[@"data"];
    return body && body != NSNull.null ? PocketData(body) : NSData.data;
}
BOOL PocketAuthorizeSession(NSError **error) {
    return sessionRequest(@[@"authorize"],nil,error) != nil;
}
