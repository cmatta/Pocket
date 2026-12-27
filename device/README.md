# iPod Video 5.5G device helper

Build on macOS with Xcode Command Line Tools, Blood 0.0.22
and Python 3.9+ on Apple silicon. No global packages are installed.

```sh
device/build.sh
device/test.sh
```

`device/` is an independent Blood package. `src/` coordinates inspection,
planning, validation, publication and recovery. `platform.m` supplies guarded
renames, volume identification, filename generation, case folding, random bytes
and SIGPIPE handling for streaming input.
The Objective-C/libgpod bridge runs in a separate process so a library failure
can be handled before publication.

When relocating the standalone CLI, keep these together:

- `device/ipod` — native Blood executable.
- `device/bridge` — required libgpod helper.
- `device/Frameworks/` — private runtime libraries.

`device/deps.py` verifies pinned arm64 macOS 26 Homebrew bottles and rewrites
the library paths. `build.sh` moves the libraries to `Contents/Frameworks`
and adjusts the embedded bridge. The build fetches
libgpod 0.8.3 (LGPL, Debian source archive, pinned SHA-256), disables the
unused SQLite backend, prevents read-side creation of `Artwork`, propagates
artwork write failures, confines album covers to `Artwork` and skips alternate
mobile layouts that can trigger a blocking FAT root scan on FSKit.
For distribution, review LGPL source/relinking requirements and macOS signing.

`device/test.sh` builds and tests a candidate under `device/.build/candidate/`
without replacing the installed CLI. `TEST_FIXTURE=1 device/build.sh` builds
only `device/.build/bridge-test`; its `fixture MOUNT` command initializes
an empty simulated MA446 volume. Use that command only on a disposable
temporary directory. The shipping bridge excludes fixture creation.

## Opt-in disk image tests

Run `device/test-images.sh` as an ordinary macOS user, without arguments.
This builds a candidate and fixture helper, then uses `hdiutil` to create
fresh 128 MiB HFS+ and MS-DOS FAT32 images, one at a time. It accepts no
existing image, device or mountpoint. Each attachment uses an explicit
mountpoint inside a private temporary directory, `-nobrowse` and `-noautoopen`.
Creation requests `-nospotlight` and the test adds `.metadata_never_index`.
`diskutil info -plist` checks the filesystem at that mountpoint. Cleanup
detaches by the same verified mountpoint without force. If the mount changes
or cannot be detached, the script reports the path and leaves it in place.

The test creates a simulated MA446 library, adds audio and artwork, checks a
no-op and metadata edit, replaces a track, and reverts the commit rename to
simulate interruption. It detaches, remounts, rolls back twice, compares the
original database and audio bytes, checks stale ownership rejection, then
removes the track. A failed or unsupported operation exits nonzero. macOS
27.3 prints deprecation warnings for `hdiutil` even on successful runs.

## Commands

```sh
device/ipod inspect "/Volumes/My iPod"
device/ipod library "/Volumes/My iPod"
device/ipod art "/Volumes/My iPod" UID /absolute/path/cover.jpg
device/ipod audio "/Volumes/My iPod" UID /absolute/path/track.m4a
device/ipod manage "/Volumes/My iPod" /absolute/path/changes.json
device/ipod add "/Volumes/My iPod" /absolute/path/additions.json
device/ipod stream "/Volumes/My iPod" /absolute/path/plan.json
device/ipod identity "/Volumes/My iPod"
device/ipod sync "/Volumes/My iPod" /absolute/path/manifest.json
device/ipod recovery "/Volumes/My iPod"
device/ipod recover "/Volumes/My iPod" REVIEW_TOKEN
```

Use a trusted, initialized original-firmware iPod with a readable `iTunesDB`
and model identification in `iPod_Control/Device/SysInfo`. The supported model
numbers are MA444, MA446, MA448, MA450 and MA664. Quit other sync software,
disable automatic sync and take an independent full backup before first use.
The advisory directory lock only coordinates copies of this helper. On FAT32
the driver rejects exclusive renames. The helper checks the destination again
immediately before a normal rename on that filesystem. **Keep other writers
closed**: another application could create a file between those two operations.
Staging uses exclusive file creation and streaming copies; it requires no
hard links. During rollback the helper recognizes leftover macOS AppleDouble
metadata by its `._` prefix and binary header.

On a mounted USB iPod Video with an empty `SysInfo` and no `SysInfoExtended`,
Pocket can read the hardware plist via SCSI INQUIRY through the macOS
iPod storage driver. It checks the USB parent, device GUID, family IDs,
partition status, serial suffix and capacity. Ambiguous or missing matches
leave the library read-only. The full serial is never saved. Only the
transaction's staging copy receives a model file; the live `Device` directory
is unchanged. The review token includes the USB connection’s registry ID.

`add` accepts a token and **only the new tracks** in `sync` manifest format.
It rejects IDs already on the device and preserves existing tracks and playlists.

`stream` accepts a plan such as `{"token":"<review token>","ids":["42","43","44"]}`.
List the new IDs once each in reviewed order. The helper holds the exclusive
lock while it reads newline-terminated UTF-8 messages on stdin. Each batch
contains one or two `add` rows paired with zero-based plan slots, in any order:

```text
{"slots":[2,0],"tracks":[{"id":"44","path":"/tmp/c.m4a"},{"id":"42","path":"/tmp/a.mp3"}]}
{"slots":[1],"tracks":[{"id":"43","path":"/tmp/b.m4a"}]}
commit
```

Wait for exactly `staged\n` on stdout after each batch. The helper has then
copied both audio and any artwork into the pending transaction and the sender
may release those source files. The plan and the combined input lines each
have a 64 MiB limit. After all slots are staged, send `commit\n` and wait for
exit status zero. The helper rechecks the token, renames the staged audio into
place in reviewed order and uses the same verification and backup as `add`.
There is no final stdout message. Before commit, `cancel\n`, EOF, a failed
acknowledgment or invalid input discards staging and exits nonzero. Keep the
volume connected until the helper exits.

The optional `playlists` array in a `stream` plan defaults to `[]`. For example,
if `42` is managed on the iPod and `43` is new:

```json
{"token":"<review token>","ids":["43"],"playlists":[
  {"title":"Road trip","ids":["43","42","43"]},
  {"title":"Favorites","ids":["42"],"replace":true}
]}
```

Each playlist lists managed Plex IDs in playback order. Repeats and empty
playlists are allowed. Only new tracks go in the top-level `ids` array.
For playlist-only changes use `"ids":[]` and send `commit\n` without batches.
The plan must include at least one new track or playlist edit.

Titles must be nonblank, at most 255 UTF-8 bytes, free of NUL and unique in
the plan. Matching is exact. `replace` defaults to `false`, which requires a
new title. Set it to `true` only after reviewing replacement of the entire
membership of a unique, editable playlist with that title. The master name,
ambiguous names, smart playlists and special playlists cannot be targeted.
The helper reopens the staged database and verifies playlist titles, order
and every membership, including duplicates and unaffected playlists, before
publishing tracks and playlists together under the same token and backup.

`inspect` is read-only. It prints `{"token":"...","tracks":[{"id":"42","title":"Song",
"artist":"Artist",...}]}`. Unmanaged tracks have `id: ""`. Failures use
stderr and a nonzero exit code. `sync` takes the **complete desired set** of
managed tracks. Copy the opaque token from the inspected library you reviewed.
The helper checks the volume, database, ownership file and recovery generation
under its exclusive lock. An empty `tracks` array removes every managed track.
Every sync requires a token, including the first sync to an empty library.
Bare arrays are rejected. Example:

```json
{"token":"<token from inspect>","tracks":[
  {"id":"42","title":"Song","artist":"Artist","album":"Record",
   "albumArtist":"Artist","genre":"Rock","year":2005,"disc":1,
   "number":3,"duration":223000,"path":"/tmp/song.m4a","art":"/tmp/cover.jpg"}
]}
```

`library` returns one JSON line containing `token`, the master playlist
`name`, `model`, `writable`, `tracks` (as in `inspect`, with numeric `artwork`
0 or 1), and `playlists` (each has `title`, ordered `ids` of track UID
strings and `editable`). Treat a missing `editable` as false. This flag
identifies ordinary static playlists safe to target by title; the device
must also be writable. An unknown or missing model reports `"model":"iPod","writable":false`.
`library`, `art` and `audio` can read these devices. For unidentified devices
the reader tries Video cover formats in memory. `art` exports a JPEG up to
400 pixels per side. `audio` copies the original audio bytes. Both require
a new absolute destination outside the iPod and a database UID from `library`.

`manage` takes `{"token":"...","remove":["123"],"name":"My iPod"}`.
An empty name keeps the current master playlist name. Only the supplied UIDs
are removed, **including unmanaged tracks**. Review the list first. Unknown
or duplicate UIDs and stale tokens fail before staging. The same backup and
recovery process applies as for `sync`. Neither command writes to an
unidentified model.

Unmanaged removals require a regular file under `Music/Fnn` with an audio
extension accepted by `audio`: MP3, M4A, M4B, M4P, WAV, AIF, AIFF, AA or AAC.
Before publication, `manage` reopens the staged library and checks the master
name, playlist names and order, and every playlist entry in order, including
duplicates. Only entries for the selected UIDs may disappear.

`identity` returns just the current token without a trailing newline for
preflight comparisons. Tokens include hashes of both device information files.
The helper limits manifests, ownership files, operations and recovery journals
to 64 MiB each, cover images to 32 MiB, device information files to 1 MiB
and iTunesDB and ArtworkDB to 512 MiB each. It streams the iTunesDB hash.

IDs must be stable, unique, nonempty strings. Duration is milliseconds.
Supply playable MP3 or AAC M4A files for new IDs; the helper trusts the
converter for audio format and duration. Existing IDs keep their on-device
audio even if a source path is supplied. A missing or empty `art` preserves
existing artwork. New JPEGs are converted to native 100 and 200 pixel covers.
The helper updates iPod metadata; it leaves embedded audio tags unchanged.
Missing metadata fields default to empty strings or zero.

`iPod_Control/iTunes/PlexSync.json` records ownership by persistent database ID
and iPod path. Losing it makes tracks unmanaged. A stale database ID, changed
path, empty ID or duplicate managed Plex ID blocks inspection and sync.
Restore a matching `PlexSync.json` and `iTunesDB` pair from the same backup;
deleting the sidecar can cause duplicate imports. Missing managed files and
shared audio paths also block sync.

## Recovery and limits

Changes are staged in `iPod_Control/.plex-sync-pending` on the volume. The
helper reopens the staged database and checks track IDs, metadata and artwork
references before moving files. Allow space for the new audio, a copy of
`iTunes`, `Device` and `Artwork`, temporary copies of changed covers,
generated artwork and the existing backup.
Unchanged audio stays in place. The most recent successful transaction leaves
the previous `iTunes` and `Artwork` directories and removed audio in
`iPod_Control/.plex-sync-backup/old`. The next changed sync moves this backup
inside the pending transaction immediately before commit. It prunes `previous`
only after commit. A no-op leaves the backup intact.

After an interruption, reconnect and choose **Review Recovery…** in Pocket.
The `recovery` helper checks the shared lock and reports `locked` if unavailable.
Otherwise it returns the journal status, staged audio file count and a review
token. `recover MOUNT TOKEN` rechecks the token under an exclusive lock before
any changes. The original `recover MOUNT` command remains available for manual recovery.
It rolls back pending moves and restores any previous backup. `sync` refuses
pending transactions. Inspect and review again after recovery, even when
the original database was restored byte for byte. Recovery checks
the journal against both ownership files and, for explicit unmanaged removals,
both databases. It refuses ambiguous audio moves,
missing original directories and unjournaled backup data. If it refuses,
preserve the whole volume including `.plex-sync-pending` before manual repair.
An interruption during setup or final cleanup can leave a uniquely named
`.plex-sync-create-*` or `.plex-sync-discard-*` directory. The helper ignores
these; inspect them manually before reclaiming space.
`recover` leaves completed transactions alone. To undo a completed sync manually, first copy
the entire volume elsewhere. With other writers stopped, restore removed
files from `old/Music` at the corresponding `Music` paths, and restore the
previous `Artwork` and `iTunes` directories together from `old`. Audio added
by the undone sync will be orphaned; check `journal.json` and the restored
database before cleaning it up. Always eject safely.

This is a sequence of recoverable renames, with no guarantee against filesystem
corruption, device failure or concurrent third-party changes. libgpod rewrites
the database and may discard unknown Apple fields or unsupported playlist
features. Use only trusted volumes. Tests use temporary directories with
libgpod-created MA446 databases, placeholder audio bytes and JPEG artwork.
They exercise incremental updates, unmanaged tracks, rollback, locking and
validation. The image tests exercise filesystem behavior on macOS. Physical
playback, USB disconnection and actual power loss remain untested.
