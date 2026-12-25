#import <Foundation/Foundation.h>
#include <unistd.h>
#include <signal.h>
#include <sys/mount.h>
#include <sys/stat.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/scsi/SCSITaskLib.h>

// A disconnected stream reader must surface as EPIPE so Blood can unwind.
int32_t ipod_ignore_sigpipe(void) {
    return signal(SIGPIPE, SIG_IGN) == SIG_ERR ? -1 : 0;
}

// Follow this mounted partition to its USB parent. Never claim an interface,
// reset the device, or ask the mass-storage driver to relinquish the disk.
static io_service_t video_usb(const char *path, io_service_t *nub) {
    struct statfs fs;
    if (statfs(path, &fs) || strncmp(fs.f_mntfromname, "/dev/", 5)) return 0;
    io_service_t entry = IOServiceGetMatchingService(kIOMainPortDefault,
        IOBSDNameMatching(kIOMainPortDefault, 0, fs.f_mntfromname + 5));
    while (entry) {
        if (nub && !*nub && IOObjectConformsTo(entry, "com_apple_driver_iPodSBCNub")) {
            if (IOObjectRetain(entry) == KERN_SUCCESS) *nub = entry;
        }
        if (IOObjectConformsTo(entry, "IOUSBHostDevice")) {
            NSNumber *vendor = CFBridgingRelease(IORegistryEntryCreateCFProperty(entry, CFSTR("idVendor"), NULL, 0));
            NSNumber *product = CFBridgingRelease(IORegistryEntryCreateCFProperty(entry, CFSTR("idProduct"), NULL, 0));
            if ([vendor isEqual:@0x05ac] && [product isEqual:@0x1209]) return entry;
            IOObjectRelease(entry);
            return 0;
        }
        io_registry_entry_t parent = 0;
        kern_return_t result = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent);
        IOObjectRelease(entry);
        if (result != KERN_SUCCESS) return 0;
        entry = parent;
    }
    return 0;
}

static uint64_t video_id(const char *path) {
    io_service_t usb = video_usb(path, NULL);
    if (!usb) return 0;
    uint64_t registry = 0;
    kern_return_t result = IORegistryEntryGetRegistryEntryID(usb, &registry);
    IOObjectRelease(usb);
    return result == KERN_SUCCESS ? registry : 0;
}

// SCSI INQUIRY only. Apple's iPod storage nub supports these requests
// while mounted, without obtaining exclusive access or sending writes.
static NSData *inquiry(SCSITaskDeviceInterface **client, UInt8 number) {
    SCSITaskInterface **task = (*client)->CreateSCSITask(client);
    if (!task) return nil;
    UInt8 bytes[252] = {0};
    UInt8 cdb[] = {0x12, 1, number, 0, sizeof bytes, 0};
    SCSITaskSGElement sg = {(uintptr_t)bytes, sizeof bytes};
    SCSI_Sense_Data sense = {0};
    SCSITaskStatus status = 0;
    UInt64 count = 0;
    IOReturn err = (*task)->SetCommandDescriptorBlock(task, cdb, sizeof cdb);
    if (!err) err = (*task)->SetScatterGatherEntries(task, &sg, 1, sizeof bytes, kSCSIDataTransfer_FromTargetToInitiator);
    if (!err) err = (*task)->SetTimeoutDuration(task, 1000);
    if (!err) err = (*task)->ExecuteTaskSync(task, &sense, &status, &count);
    (*task)->Release(task);
    if (err || status || count < 4 || count > sizeof bytes || bytes[1] != number ||
        bytes[2] || !bytes[3] || bytes[3] > count - 4) return nil;
    return [NSData dataWithBytes:bytes + 4 length:bytes[3]];
}

// As in libgpod tools/ipod-scsi.c, page C0 lists the pages of Apple's plist.
static NSDictionary *extended_info(io_service_t nub) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    if (IOCreatePlugInInterfaceForService(nub, kIOSCSITaskDeviceUserClientTypeID,
            kIOCFPlugInInterfaceID, &plugin, &score) || !plugin) return nil;
    SCSITaskDeviceInterface **client = NULL;
    HRESULT rc = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOSCSITaskDeviceInterfaceID), (LPVOID *)&client);
    (*plugin)->Release(plugin);
    if (rc || !client) return nil;
    NSData *pages = inquiry(client, 0xc0);
    NSMutableData *xml = [NSMutableData data];
    UInt8 previous = 0xc0;
    for (NSUInteger i = 0; i < pages.length; ++i) {
        UInt8 number = ((const UInt8 *)pages.bytes)[i];
        if (!number && i+1 == pages.length) break;
        NSData *part = number > previous ? inquiry(client, number) : nil;
        if (!part) { xml = nil; break; }
        [xml appendData:part];
        previous = number;
    }
    (*client)->Release(client);
    if (!xml.length) return nil;
    id info = [NSPropertyListSerialization propertyListWithData:xml options:0 format:NULL error:nil];
    return [info isKindOfClass:NSDictionary.class] ? info : nil;
}

uint64_t ipod_video(const char *input, size_t n, char *out, size_t capacity) {
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:input length:n encoding:NSUTF8StringEncoding];
        const char *root = path.fileSystemRepresentation;
        struct statfs fs;
        if (capacity != 3 || !root || statfs(root, &fs) || strcmp(fs.f_mntonname, root) ||
            (fs.f_flags & MNT_RDONLY) || (strcmp(fs.f_fstypename,"msdos") && strcmp(fs.f_fstypename,"hfs")) ||
            access([path stringByAppendingPathComponent:@"iPod_Control"].fileSystemRepresentation, W_OK))
            return 0;
        io_service_t nub = 0, usb = video_usb(root, &nub);
        NSDictionary *info = usb && nub ? extended_info(nub) : nil;
        NSString *guid = usb ? CFBridgingRelease(IORegistryEntryCreateCFProperty(usb, CFSTR("USB Serial Number"), NULL, 0)) : nil;
        if (nub) IOObjectRelease(nub);
        if (usb) IOObjectRelease(usb);
        NSString *serial = info[@"SerialNumber"];
        if (![guid isKindOfClass:NSString.class] || guid.length != 16 ||
            ![info[@"FireWireGUID"] isKindOfClass:NSString.class] ||
            [guid caseInsensitiveCompare:info[@"FireWireGUID"]] != NSOrderedSame ||
            ![info[@"FamilyID"] isEqual:@6] || ![info[@"UpdaterFamilyID"] isEqual:@25] ||
            ![info[@"CorruptFirmwarePartition"] isEqual:@NO] || ![info[@"CorruptDataPartition"] isEqual:@NO] ||
            ![serial isKindOfClass:NSString.class] || serial.length != 11) return 0;
        NSData *suffix = [[serial substringFromIndex:8] dataUsingEncoding:NSASCIIStringEncoding];
        if (suffix.length != 3) return 0;
        memcpy(out, suffix.bytes, 3);
        return fs.f_blocks * (uint64_t)fs.f_bsize;
    }
}

size_t ipod_volume(const char *input, size_t n, char *out, size_t capacity) {
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:input length:n encoding:NSUTF8StringEncoding];
        NSDictionary *fs = [NSFileManager.defaultManager attributesOfFileSystemForPath:path error:nil];
        NSString *key = [fs[NSFileSystemNumber] stringValue];
        if (!key) return 0;
        uint64_t registry = video_id(path.fileSystemRepresentation);
        if (registry) key = [key stringByAppendingFormat:@"-%llu", registry];
        NSData *data = [key dataUsingEncoding:NSASCIIStringEncoding];
        if (data.length && data.length <= capacity) memcpy(out, data.bytes, data.length);
        return data.length;
    }
}

void ipod_nonce(char *out, size_t n) {
    arc4random_buf(out, n);
}

// Apple's FAT driver rejects RENAME_EXCL. Keep the directory flock held,
// check the destination immediately before rename, and never retry other
// errors or filesystems. FAT still requires exclusive access by the user.
static int fat_move(const char *src, const char *dst) {
    struct statfs fs;
    struct stat st;
    if (statfs(src, &fs) != 0) return errno;
    if (strcmp(fs.f_fstypename, "msdos") != 0) return ENOTSUP;
    if (lstat(dst, &st) == 0) return EEXIST;
    if (errno != ENOENT) return errno;
    return rename(src, dst) ? errno : 0;
}

int ipod_move(const char *src, size_t n, const char *dst, size_t m) {
    char *a = strndup(src, n), *b = strndup(dst, m);
    int error = !a || !b ? ENOMEM : renamex_np(a, b, RENAME_EXCL) ? errno : 0;
    if (error == ENOTSUP) error = fat_move(a, b);
    free(a);
    free(b);
    return error;
}

void ipod_random(char *out, size_t n) {
    char s[16];
    snprintf(s, sizeof s, "F%02u/P%07x", arc4random_uniform(50), arc4random() & 0xfffffff);
    if (n == strlen(s)) memcpy(out, s, n);
}

size_t ipod_fold(const char *input, size_t n, char *out, size_t capacity) {
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:input length:n encoding:NSUTF8StringEncoding];
        NSString *folded = [s stringByFoldingWithOptions:NSCaseInsensitiveSearch locale:nil];
        NSData *data = [folded.precomposedStringWithCanonicalMapping dataUsingEncoding:NSUTF8StringEncoding];
        if (data.length <= capacity && data.length) memcpy(out, data.bytes, data.length);
        return data.length;
    }
}
