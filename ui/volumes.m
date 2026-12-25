// Report mounted volumes independently of Plex. Eject only on explicit request.
#import <AppKit/AppKit.h>
#import <IOKit/IOKitLib.h>
#include <errno.h>
#include <poll.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

// Metadata only. Opening the FAT root directory can block on FSKit.
static BOOL entry(NSString *path, mode_t type) {
    struct stat st;
    return lstat(path.fileSystemRepresentation, &st) == 0 && (st.st_mode & S_IFMT) == type;
}

// A BSD device name can be reused after disconnect. Include the lifetime of
// the media registry entry as well as the kernel's mounted filesystem ID.
static NSString *identity(struct statfs fs) {
    if (!(fs.f_flags & MNT_LOCAL) || (fs.f_flags & MNT_DONTBROWSE)) return nil;
    if (strcmp(fs.f_fstypename, "msdos") && strcmp(fs.f_fstypename, "hfs")) return nil;
    if (strncmp(fs.f_mntonname, "/Volumes/", 9) || strncmp(fs.f_mntfromname, "/dev/", 5)) return nil;
    CFMutableDictionaryRef match = IOBSDNameMatching(kIOMainPortDefault, 0, fs.f_mntfromname + 5);
    if (!match) return nil;
    io_service_t media = IOServiceGetMatchingService(kIOMainPortDefault, match);
    if (!media) return nil;
    uint64_t registryID = 0;
    kern_return_t result = IORegistryEntryGetRegistryEntryID(media, &registryID);
    IOObjectRelease(media);
    if (result != KERN_SUCCESS || !registryID) return nil;
    return [NSString stringWithFormat:@"%d:%d:%llu", fs.f_fsid.val[0], fs.f_fsid.val[1], registryID];
}

static NSDictionary *volume(struct statfs fs) {
    NSString *key = identity(fs);
    if (!key) return nil;
    NSString *path = [NSString stringWithUTF8String:fs.f_mntonname];
    NSString *dir = [path stringByAppendingPathComponent:@"iPod_Control"];
    if (!entry(dir, S_IFDIR)) return nil;
    NSString *itunes = [dir stringByAppendingPathComponent:@"iTunes"];
    NSString *journal = [dir stringByAppendingPathComponent:@".plex-sync-pending"];
    BOOL database = entry(itunes, S_IFDIR) && entry([itunes stringByAppendingPathComponent:@"iTunesDB"], S_IFREG);
    struct stat st;
    BOOL pending = lstat(journal.fileSystemRepresentation, &st) == 0;
    if (!pending && errno != ENOENT) return nil;
    if (!database && !(pending && S_ISDIR(st.st_mode) &&
                       entry([journal stringByAppendingPathComponent:@"format"], S_IFREG))) return nil;
    return @{@"name":path.lastPathComponent, @"database":@(database), @"pending":@(pending),
             @"mount":path, @"identity":key, @"available":@(fs.f_bavail * (uint64_t)fs.f_bsize),
             @"capacity":@(fs.f_blocks * (uint64_t)fs.f_bsize)};
}

static BOOL eject(const char *mount, NSString *key) {
    struct statfs fs;
    if (strncmp(mount, "/Volumes/", 9) || statfs(mount, &fs) || strcmp(fs.f_mntonname, mount) ||
        !(fs.f_flags & MNT_REMOVABLE)) return NO;
    NSDictionary *info = volume(fs);
    if (![key isEqual:info[@"identity"]] || ![info[@"database"] boolValue] || [info[@"pending"] boolValue]) return NO;
    NSURL *url = [NSURL fileURLWithPath:info[@"mount"] isDirectory:YES];
    // Reading markers can block. Revalidate after that I/O, just before eject.
    if (statfs(mount, &fs) || strcmp(fs.f_mntonname, mount) || !(fs.f_flags & MNT_REMOVABLE) ||
        ![key isEqual:identity(fs)]) return NO;
    return [NSWorkspace.sharedWorkspace unmountAndEjectDeviceAtURL:url error:nil];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc > 1) {
            BOOL ok = argc == 4 && !strcmp(argv[1], "eject") &&
                eject(argv[2], [NSString stringWithUTF8String:argv[3]]);
            return puts(ok ? "{\"ok\":true}" : "{\"ok\":false}") == EOF;
        }
        NSArray *last = nil;
        struct pollfd input = { .fd = STDIN_FILENO, .events = POLLIN };
        do {
            @autoreleasepool {
                // The kernel's cached table avoids waking a sleeping disk.
                struct statfs *mounts = NULL;
                int count = getmntinfo_r_np(&mounts, MNT_NOWAIT);
                if (count <= 0) continue;
                NSMutableArray *rows = [NSMutableArray array];
                for (int i = 0; i < count; ++i) {
                    NSDictionary *row = volume(mounts[i]);
                    if (row) [rows addObject:row];
                }
                free(mounts);
                if (![rows isEqual:last]) {
                    NSData *data = [NSJSONSerialization dataWithJSONObject:rows options:0 error:nil];
                    if (!data || fwrite(data.bytes, 1, data.length, stdout) != data.length ||
                        putchar('\n') == EOF || fflush(stdout)) return 1;
                    last = rows;
                }
            }
        } while (poll(&input, 1, 1000) == 0);
    }
    return 0;
}
