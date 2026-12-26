// Pocket runs the credential transaction in a background instance of itself.
// Only the verified, bundled Plex process has the other end of the socket.
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <libproc.h>
#include <spawn.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#include <errno.h>

static const uint32_t limit = 1024 * 1024;
static NSString *const legacyService = @"org.plex-ipod-sync.plex.preview";
static NSString *const service = @"com.cmatta.Pocket.plex.session";

// No access-control prompt, biometric requirement, sharing group or iCloud sync.
// The default access group is Pocket's provisioned application identifier.
static OSStatus item(BOOL legacy, char op, NSData **value) {
#ifdef POCKET_KEYCHAIN_TEST
    NSString *dir = NSProcessInfo.processInfo.environment[@"MOCK_DIR"];
    if (!dir.length) return errSecParam;
    NSString *path = [dir stringByAppendingPathComponent:legacy ? @"preview/legacy" : @"preview/state"];
    if (op == 'R') {
        *value = [NSData dataWithContentsOfFile:path];
        return *value ? errSecSuccess : errSecItemNotFound;
    }
    if (op == 'W') {
        if (getenv("MOCK_WRITE_FAILURE")) return errSecNotAvailable;
        return [*value writeToFile:path atomically:YES] ? errSecSuccess : errSecIO;
    }
    return !unlink(path.fileSystemRepresentation) || errno == ENOENT ? errSecSuccess : errSecIO;
#else
    NSMutableDictionary *q = [@{(__bridge id)kSecClass:(__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService:legacy ? legacyService : service,
        (__bridge id)kSecAttrAccount:@"session",
        (__bridge id)kSecUseDataProtectionKeychain:@(!legacy)} mutableCopy];
    if (op == 'R') {
        q[(__bridge id)kSecReturnData] = @YES;
        CFTypeRef data = NULL;
        OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)q, &data);
        *value = CFBridgingRelease(data);
        return status;
    }
    if (op == 'D') {
        OSStatus status = SecItemDelete((__bridge CFDictionaryRef)q);
        return status == errSecItemNotFound ? errSecSuccess : status;
    }
    if (legacy || op != 'W') return errSecParam;
    NSDictionary *attrs = @{(__bridge id)kSecValueData:*value,
        (__bridge id)kSecAttrAccessible:(__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly};
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)q, (__bridge CFDictionaryRef)attrs);
    if (status != errSecItemNotFound) return status;
    [q addEntriesFromDictionary:attrs];
    return SecItemAdd((__bridge CFDictionaryRef)q, NULL);
#endif
}

static NSData *librarySession(NSData *data) {
    if (!data.length || data.length > limit) return nil;
    NSDictionary *s = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![s isKindOfClass:NSDictionary.class] || ![s[@"client"] isKindOfClass:NSString.class] ||
        ![s[@"scope"] isKindOfClass:NSArray.class] || [s[@"scope"] count] != 3 ||
        ![s[@"server"] isKindOfClass:NSDictionary.class] ||
        ![s[@"server"][@"token"] isKindOfClass:NSString.class]) return nil;
    return [NSJSONSerialization dataWithJSONObject:@{@"client":s[@"client"], @"scope":s[@"scope"],
        @"server":s[@"server"]} options:0 error:nil];
}

// The helper holds the exclusive generation lock throughout this exchange.
static OSStatus transaction(char op, BOOL interactive, NSData **value) {
#ifdef POCKET_KEYCHAIN_TEST
    if (op == 'R' && getenv("MOCK_COUNT_LOADS")) {
        NSString *path = [NSProcessInfo.processInfo.environment[@"MOCK_DIR"] stringByAppendingPathComponent:@"preview/state.loads"];
        FILE *f = fopen(path.fileSystemRepresentation, "a");
        if (!f) return errSecIO;
        fputc('.', f);
        fclose(f);
    }
#else
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (!interactive && SecKeychainSetUserInteractionAllowed(false) != errSecSuccess)
        return errSecInteractionNotAllowed;
#pragma clang diagnostic pop
#endif
    if (op == 'D') {
        // Do not let an old login reappear after a successful sign-out.
        OSStatus status = item(YES, 'D', NULL);
        return status ? status : item(NO, 'D', NULL);
    }
    if (op == 'R') {
        OSStatus status = item(NO, 'R', value);
        if (!status) {
            *value = librarySession(*value);
            return *value ? errSecSuccess : errSecDecode;
        }
        if (status != errSecItemNotFound) return status;
#ifdef POCKET_KEYCHAIN_TEST
        if (!interactive && getenv("MOCK_REQUIRE_APPROVAL")) return errSecInteractionNotAllowed;
#endif
        status = item(YES, 'R', value);
        if (status) return status;
    }
    NSData *scoped = librarySession(*value);
    if (!scoped) return errSecDecode;
    OSStatus status = item(NO, 'W', &scoped);
    if (status) return status;
    NSData *saved = nil;
    status = item(NO, 'R', &saved);
    if (status || ![saved isEqual:scoped]) return status ?: errSecIO;
    *value = saved;
    // An ACL may defer cleanup until explicit logout. Never discard the
    // original on a failed write, or fall back on a locked protected item.
    item(YES, 'D', NULL);
    return errSecSuccess;
}

static NSString *codeHash(pid_t pid) {
    SecCodeRef code = NULL;
    NSDictionary *attrs = @{(__bridge id)kSecGuestAttributePid:@(pid)};
    if (SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attrs, 0, &code)) return nil;
    CFDictionaryRef info = NULL;
    SecCodeCopySigningInformation((SecStaticCodeRef)code, kSecCSSigningInformation, &info);
    CFRelease(code);
    NSDictionary *signing = CFBridgingRelease(info);
    NSData *hash = signing[(__bridge id)kSecCodeInfoUnique];
    NSMutableString *text = [NSMutableString string];
    for (NSUInteger i = 0; i < hash.length; i++) [text appendFormat:@"%02x", ((const uint8_t *)hash.bytes)[i]];
    return text.length == 40 ? text : nil;
}

static void exchange(int fd, char op, BOOL interactive) {
    uint32_t size;
    if (recv(fd, &size, sizeof size, MSG_WAITALL) != sizeof size || size > limit ||
        (op == 'W') != (size != 0)) return;
    NSMutableData *input = [NSMutableData dataWithLength:size];
    if (size && recv(fd, input.mutableBytes, size, MSG_WAITALL) != size) return;
    NSData *value = input;
    OSStatus status = transaction(op, interactive, &value);
    size = (op == 'R' && !status && value.length <= limit) ? (uint32_t)value.length : 0;
    if (send(fd, &status, sizeof status, 0) != sizeof status ||
        send(fd, &size, sizeof size, 0) != sizeof size) return;
    for (size_t offset = 0; offset < size;) {
        ssize_t n = send(fd, (const char *)value.bytes + offset, size - offset, 0);
        if (n <= 0) return;
        offset += n;
    }
}

extern char **environ;
int32_t pocket_session_dispatch(void) {
    @autoreleasepool {
        NSString *expected = NSBundle.mainBundle.infoDictionary[@"PocketPlexCDHash"];
#ifdef POCKET_KEYCHAIN_TEST
        expected = NSProcessInfo.processInfo.environment[@"MOCK_HELPER_HASH"];
#endif
        if (!expected.length) return -1; // Unprovisioned development build.
        NSArray *args = NSProcessInfo.processInfo.arguments;
        if (args.count < 2) return -2;
        BOOL authorize = args.count == 3 && [args[2] isEqual:@"--authorize"];
        char op = [args[1] isEqual:@"worker"] ? 'R' : [args[1] isEqual:@"signin"] ? 'W' :
                  [args[1] isEqual:@"logout"] ? 'D' : 0;
        if (!op) return -2;
        if (args.count != 2 && !(op == 'R' && authorize)) return 1;
        if (![codeHash(getpid()) isEqual:codeHash(getppid())]) return 1;
#ifndef POCKET_KEYCHAIN_TEST
        // The helper hash must come from the signed Info.plist of this app.
        SecCodeRef selfCode = NULL;
        if (SecCodeCopySelf(0, &selfCode)) return 1;
        OSStatus valid = SecCodeCheckValidity(selfCode, kSecCSDefaultFlags, NULL);
        CFRelease(selfCode);
        if (valid != errSecSuccess) return 1;
#endif
        char path[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pidpath(getpid(), path, sizeof path) <= 0) return 1;
        NSString *helper = [[NSString stringWithUTF8String:path].stringByDeletingLastPathComponent
            stringByAppendingPathComponent:@"plex"];
        char *argv[] = {(char *)helper.fileSystemRepresentation, (char *)[args[1] UTF8String],
                       authorize ? "--authorize" : NULL, NULL};
        int pair[2], yes = 1;
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) return 1;
        if (setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes)) return 1;
        posix_spawn_file_actions_t actions;
        posix_spawnattr_t attrs;
        if (posix_spawn_file_actions_init(&actions) || posix_spawnattr_init(&attrs) ||
            posix_spawnattr_setflags(&attrs, POSIX_SPAWN_CLOEXEC_DEFAULT)) return 1;
        for (int i = 0; i < 3; ++i) if (posix_spawn_file_actions_addinherit_np(&actions, i)) return 1;
        if (posix_spawn_file_actions_adddup2(&actions, pair[1], 3)) return 1;
        pid_t pid;
        int error = posix_spawn(&pid, argv[0], &actions, &attrs, argv, environ);
        posix_spawnattr_destroy(&attrs);
        posix_spawn_file_actions_destroy(&actions);
        close(pair[1]);
        if (error) return 1;
        if ([expected isEqual:codeHash(pid)]) exchange(pair[0], op, authorize || op != 'R');
        else kill(pid, SIGKILL);
        close(pair[0]);
        int status;
        while (waitpid(pid, &status, 0) < 0) if (errno != EINTR) return 1;
        return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
    }
}
