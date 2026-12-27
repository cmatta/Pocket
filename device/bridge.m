#import <Foundation/Foundation.h>
#include "itdb.h"
#include "db-artwork-parser.h"
#include <copyfile.h>
#include <gdk-pixbuf/gdk-pixbuf.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
int itdb_sqlite_generate_itdbs(void *unused) { return -1; }

static void fail(const char *message, GError *error) {
    fprintf(stderr, "%s%s%s\n", message, error ? ": " : "", error ? error->message : "");
    exit(1);
}

// The coordinator writes a private operations file. Check the descriptor
// again here so a replacement cannot redirect or block the bridge.
static NSData *operations(const char *path) {
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) ||
        st.st_size <= 0 || st.st_size > 64 * 1024 * 1024)
        fail("Invalid operations file", NULL);
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)st.st_size + 1];
    size_t total = 0;
    while (total < data.length) {
        ssize_t n = read(fd, (char *)data.mutableBytes + total, data.length - total);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) fail("Cannot read operations file", NULL);
        if (!n) break;
        total += n;
    }
    if (close(fd) || total != (NSUInteger)st.st_size)
        fail("Incomplete operations file", NULL);
    data.length = total;
    return data;
}

static NSString *text(const char *s) { return s ? @(s) : @""; }
static NSString *key(Itdb_Track *t) {
    return [NSString stringWithFormat:@"%llu", (unsigned long long)t->dbid];
}
static void assign(char **field, NSString *s) {
    g_free(*field);
    *field = g_strdup(s.UTF8String);
}

static void update(Itdb_iTunesDB *db, Itdb_Track *t, NSDictionary *row) {
    BOOL fresh = !t;
    if (fresh) t = itdb_track_new();
    assign(&t->title, row[@"title"]);
    assign(&t->artist, row[@"artist"]);
    assign(&t->album, row[@"album"]);
    assign(&t->albumartist, row[@"albumArtist"]);
    assign(&t->genre, row[@"genre"]);
    t->year = [row[@"year"] intValue];
    t->cd_nr = [row[@"disc"] intValue];
    t->track_nr = [row[@"number"] intValue];
    t->tracklen = [row[@"duration"] intValue];
    if (fresh) {
        NSString *path = row[@"location"];
        assign(&t->ipod_path, path);
        assign(&t->filetype, [path hasSuffix:@".mp3"] ? @"MPEG audio file" : @"AAC audio file");
        t->size = [row[@"size"] unsignedIntValue];
        t->transferred = TRUE;
        t->time_added = time(NULL);
        t->mediatype = ITDB_MEDIATYPE_AUDIO;
        itdb_track_add(db, t, -1);
        itdb_playlist_add_track(itdb_playlist_mpl(db), t, -1);
    }
    t->time_modified = time(NULL);
    if (t->tracklen) t->bitrate = (guint64)t->size * 8 / t->tracklen;
    if ([row[@"art"] length]) {
        GError *err = NULL;
        const char *filename = [row[@"art"] fileSystemRepresentation];
        // Validate now, but let libgpod load each image on demand during export.
        GdkPixbuf *image = gdk_pixbuf_new_from_file_at_size(filename, 200, 200, &err);
        if (!image || !itdb_track_set_thumbnails(t, filename))
            fail("Can't load cover", err);
        g_object_unref(image);
    }
}

static BOOL ordinary(Itdb_Playlist *list) {
    return !list->type && !list->is_spl && !list->podcastflag &&
           !list->flag1 && !list->flag2 && !list->flag3;
}

static void write_playlists(Itdb_iTunesDB *db, NSArray *writes) {
    NSMutableDictionary *tracks = [NSMutableDictionary dictionary];
    for (GList *p = db->tracks; p; p = p->next) {
        Itdb_Track *t = p->data;
        tracks[text(t->ipod_path)] = [NSValue valueWithPointer:t];
    }
    NSMutableArray *lists = [NSMutableArray array];
    Itdb_Playlist *master = itdb_playlist_mpl(db);
    for (GList *p = db->playlists; p; p = p->next)
        if (p->data != master) [lists addObject:[NSValue valueWithPointer:p->data]];
    for (NSDictionary *write in writes) {
        const char *title = [write[@"title"] UTF8String];
        NSUInteger position = [write[@"position"] unsignedIntegerValue];
        Itdb_Playlist *list;
        if (position) {
            if (position > lists.count) fail("Missing playlist", NULL);
            list = [lists[position - 1] pointerValue];
            if (!ordinary(list) || g_strcmp0(list->name, title)) fail("Changed playlist", NULL);
            g_list_free(list->members);
            list->members = NULL;
        } else {
            list = itdb_playlist_new(title, FALSE);
            itdb_playlist_add(db, list, -1);
        }
        list->sortorder = ITDB_PSO_MANUAL;
        // Prepend in reverse so even a long playlist takes linear time.
        for (NSString *path in [write[@"locations"] reverseObjectEnumerator]) {
            Itdb_Track *track = [tracks[path] pointerValue];
            if (!track) fail("Missing playlist track", NULL);
            itdb_playlist_add_track(list, track, 0);
        }
        list->num = g_list_length(list->members);
    }
}

static void extract(Itdb_iTunesDB *db, BOOL art, NSString *uid, NSString *dest) {
    Itdb_Track *track = NULL;
    for (GList *p = db->tracks; p; p = p->next) {
        if (![key(p->data) isEqual:uid]) continue;
        if (track) fail("Ambiguous track", NULL);
        track = p->data;
    }
    if (!track || !track->dbid) fail("Unknown track", NULL);
    NSString *mount = text(itdb_get_mountpoint(db));
    char parent[PATH_MAX];
    if (!dest.isAbsolutePath || !realpath(dest.stringByDeletingLastPathComponent.fileSystemRepresentation, parent))
        fail("Expected absolute destination in an existing directory", NULL);
    NSString *out = [text(parent) stringByAppendingPathComponent:dest.lastPathComponent];
    if ([out.lowercaseString hasPrefix:[mount.lowercaseString stringByAppendingString:@"/"]])
        fail("Destination must be outside the iPod", NULL);
    int input = -1;
    gchar *jpeg = NULL;
    gsize length = 0;
    if (art) {
        GdkPixbuf *pic = itdb_track_get_thumbnail(track, -1, -1);
        if (!pic) fail("No cover for track", NULL);
        GError *err = NULL;
        if (gdk_pixbuf_get_width(pic) > 400 || gdk_pixbuf_get_height(pic) > 400) {
            GdkPixbuf *small = gdk_pixbuf_scale_simple(pic, 400, 400, GDK_INTERP_BILINEAR);
            g_object_unref(pic);
            pic = small;
        }
        if (!pic || !gdk_pixbuf_save_to_buffer(pic, &jpeg, &length, "jpeg", &err, "quality", "90", NULL))
            fail("Cannot encode cover", err);
        g_object_unref(pic);
    } else {
        NSString *location = text(track->ipod_path);
        NSString *pattern = @"\\A:iPod_Control:Music:F[0-9]{2}:[^.:/\\\\][^:/\\\\]*[.](mp3|m4a|m4b|m4p|wav|aif|aiff|aa|aac)\\z";
        if ([location rangeOfString:pattern options:NSRegularExpressionSearch|NSCaseInsensitiveSearch].location == NSNotFound)
            fail("Invalid audio location", NULL);
        NSString *path = [mount stringByAppendingString:[location stringByReplacingOccurrencesOfString:@":" withString:@"/"]];
        input = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC);
        struct stat st;
        if (input < 0 || fstat(input, &st) || !S_ISREG(st.st_mode) || !track->size || st.st_size != track->size)
            fail("Invalid audio file", NULL);
    }
    int fd = open(out.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0600);
    if (fd < 0) fail("Cannot create new destination", NULL);
    BOOL ok = art ? write(fd, jpeg, length) == (ssize_t)length :
        fcopyfile(input, fd, NULL, COPYFILE_DATA) == 0 && lseek(fd, 0, SEEK_END) == track->size;
    if (input >= 0) close(input);
    g_free(jpeg);
    if (close(fd) || !ok) {
        unlink(out.fileSystemRepresentation);
        fail("Incomplete media export", NULL);
    }
}

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc < 3) return 2;
    BOOL media = !strcmp(argv[1], "art") || !strcmp(argv[1], "audio");
    BOOL recovery = !strcmp(argv[1], "paths");
    if (argc != (media ? 5 : !strcmp(argv[1], "write") ? 4 : 3)) return 2;
    GError *err = NULL;
    const char *mount = argv[2];
#ifdef TEST_FIXTURE
    if (!strcmp(argv[1], "fixture")) {
        if (!itdb_init_ipod(mount, "MA446", "Test", &err)) fail("Fixture", err);
        return 0;
    }
#endif
    Itdb_iTunesDB *db = recovery ? itdb_parse_file(mount, &err) : itdb_parse(mount, &err);
    if (!db || err || !itdb_playlist_mpl(db)) fail("Invalid iTunesDB", err);
    const Itdb_IpodInfo *info = itdb_device_get_ipod_info(db->device);
    gchar *model = itdb_device_get_sysinfo(db->device, "ModelNumStr");
    BOOL supported = info && info->ipod_generation == ITDB_IPOD_GENERATION_VIDEO_2 &&
        model && *model && (!strcmp(model, info->model_number) ||
                           (model[0] == 'M' && !strcmp(model + 1, info->model_number)));
    g_free(model);
    if (!supported && !media && !recovery && strcmp(argv[1], "library"))
        fail("Expected 5.5G iPod Video (check Device/SysInfo ModelNumStr)", NULL);
    if (!supported && !recovery && !itdb_device_supports_artwork(db->device)) {
        // Decode known Video thumbnail formats in memory only. Never infer
        // write support from the presence of a matching artwork format.
        itdb_device_set_sysinfo(db->device, "ModelNumStr", "MA446");
        ipod_parse_artwork_db(db);
    }
    if (media) {
        extract(db, !strcmp(argv[1], "art"), @(argv[3]), @(argv[4]));
        itdb_free(db);
        return 0;
    }
    Itdb_Playlist *master = itdb_playlist_mpl(db);
#ifdef TEST_FIXTURE
    if (!strcmp(argv[1], "protected-lists")) {
        itdb_playlist_add(db, itdb_playlist_new("Smart", TRUE), -1);
        Itdb_Playlist *podcasts = itdb_playlist_new("Podcasts", FALSE);
        itdb_playlist_set_podcasts(podcasts);
        itdb_playlist_add(db, podcasts, -1);
        itdb_playlist_add(db, itdb_playlist_new("Same", FALSE), -1);
        itdb_playlist_add(db, itdb_playlist_new("Same", FALSE), -1);
        itdb_playlist_add(db, itdb_playlist_new(master->name, FALSE), -1);
        if (!itdb_write(db, &err) || err) fail("Fixture playlists", err);
        itdb_free(db);
        return 0;
    }
    if (!strcmp(argv[1], "playlist") || !strcmp(argv[1], "non-audio")) {
        Itdb_Playlist *list = itdb_playlist_new("Favorites", FALSE);
        itdb_playlist_add(db, list, -1);
        for (GList *p = db->tracks; p; p = p->next) itdb_playlist_add_track(list, p->data, -1);
        Itdb_Playlist *repeat = itdb_playlist_new("Repeat", FALSE);
        itdb_playlist_add(db, repeat, -1);
        for (GList *p = g_list_last(db->tracks); p; p = p->prev) {
            itdb_playlist_add_track(repeat, p->data, -1);
            itdb_playlist_add_track(repeat, p->data, -1);
        }
        Itdb_Track *first = db->tracks->data;
        assign(&first->ipod_path, !strcmp(argv[1], "playlist") ?
            @":iPod_Control:Music:F00:ABCD.M4A" : @":iPod_Control:Music:F00:ABCD.txt");
        if (!itdb_write(db, &err) || err) fail("Fixture playlist", err);
        itdb_free(db);
        return 0;
    }
#endif
    NSDictionary *ops = nil;
    if (!strcmp(argv[1], "write")) {
        NSData *data = operations(argv[3]);
        if (data) ops = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (!ops) fail("Invalid operations", NULL);
        if ([ops[@"name"] length]) assign(&master->name, ops[@"name"]);
    }
    NSMutableArray *tracks = [NSMutableArray array];
    for (GList *p = db->tracks, *next; p; p = next) {
        next = p->next;
        Itdb_Track *t = p->data;
        NSString *uid = key(t);
        id change = ops[@"changes"][uid];
        if (change == NSNull.null) {
            for (GList *q = db->playlists; q; q = q->next)
                while (itdb_playlist_contains_track(q->data, t))
                    itdb_playlist_remove_track(q->data, t);
            itdb_track_remove(t);
        } else if (change) {
            update(db, t, change);
        } else if (!ops) {
            [tracks addObject:@{@"uid":uid, @"location":text(t->ipod_path),
                @"title":text(t->title), @"artist":text(t->artist), @"album":text(t->album),
                @"albumArtist":text(t->albumartist), @"genre":text(t->genre),
                @"year":@(t->year), @"disc":@(t->cd_nr), @"number":@(t->track_nr),
                @"duration":@(t->tracklen), @"artwork":@(!!itdb_track_has_thumbnails(t)),
                @"expectsArtwork":@(t->has_artwork == 1),
                @"size":@(t->size)}];
        }
    }
    if (ops) {
        for (NSDictionary *row in ops[@"add"]) update(db, NULL, row);
        if ([ops[@"playlists"] count]) write_playlists(db, ops[@"playlists"]);
        if (!itdb_write(db, &err) || err) fail("Database write failed", err);
    } else {
        NSMutableArray *lists = [NSMutableArray array];
        for (GList *p = db->playlists; p; p = p->next) {
            Itdb_Playlist *list = p->data;
            if (list == master) continue;
            NSMutableArray *ids = [NSMutableArray array];
            for (GList *item = list->members; item; item = item->next)
                [ids addObject:key(item->data)];
            [lists addObject:@{@"title":text(list->name), @"ids":ids, @"editable":@(ordinary(list))}];
        }
        NSString *control = [text(mount) stringByAppendingPathComponent:@"iPod_Control"];
        BOOL writable = supported && access(control.fileSystemRepresentation, W_OK) == 0;
        NSDictionary *library = @{@"name":text(master->name), @"playlists":lists, @"tracks":tracks,
            @"model":supported ? [@"M" stringByAppendingString:text(info->model_number)] : @"iPod",
            @"writable":@(writable)};
        NSData *data = [NSJSONSerialization dataWithJSONObject:library options:0 error:NULL];
        fwrite(data.bytes, 1, data.length, stdout);
    }
    itdb_free(db);
    return 0;
  }
}
