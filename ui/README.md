# Pocket desktop

From the project root, run `POCKET_UI_TEST=1 ./build.sh`, then
`open build/Pocket.app`. Close Pocket before replacing its bundle.

Pocket uses Blood 0.0.22 `pkg/ui` and macOS SF Symbols. It opens a fictional
library with a temporary Collection on first use. After sign-in it tries
to reconnect silently at launch. **Sample Library** in the sidebar means
the albums are fictional and have no artwork. Choose **Sign In to Plex…** for browser
sign-in, Plex Home profile selection and a music library. **Connect to Plex**
reuses the saved session. **Allow Plex Access** retries with Keychain
interaction after a silent refusal. Provisioned builds use Pocket’s private
Data Protection Keychain group. During migration the original login remains
intact until the protected copy has been read back successfully. The legacy
AppKit client uses separate credentials. See [Developer ID distribution](../docs/guide.md#local-developer-id-distribution).

Live mode requests visible artwork and metadata pages, streams supported
originals through AVPlayer, and keeps a per-library collection under
`~/Library/Application Support/Pocket Blood/`. The album background uses the
average color of the decoded cover. Selected songs have a neutral highlight.
Missing artwork uses a gray tile.

If Plex denies playback, Pocket stops and keeps your place in the queue.
Check the active profile and library permissions or sign in again. Pocket
does not request a temporary download after an access denial.

**Search Library** in the sidebar searches artists, albums, songs, playlists
and genres together. Open a card or choose **See All**, then **Back to
Results** to return to the grouped matches. Clearing the sidebar field
restores the original section and scroll position. The toolbar search still
filters the current section. The Songs checkbox covers all matching songs,
including those beyond the preview.

Right-click a song or open its **…** menu and choose **Go to Artist** or
**Go to Album**. Pocket opens the album artist’s records or the album’s
track list. **Back** returns to the source list without changing playback.

The sidebar shows a mounted FAT or HFS+ iPod's name and available space,
including devices connected before launch. A separate read-only monitor
checks the macOS mount table every second, independently of Plex. Pocket
automatically reads the library in the background and shows its name and
song count. The library name stays visible during transfers even if Finder
uses a different volume label. Disconnecting discards that snapshot. A pending recovery
marker prevents automatic reads.

Where shown, the checkbox above a song list selects or clears the full list across
pages, respecting the current search. A dash indicates partial or pending
selection. In Collection, **Restore all** brings back the songs just
cleared while you remain in that view. In the iPod library, checkboxes
only change the pending removal selection.

Click the iPod to open **Overview** and browse its own playlists, artists,
albums, songs and genres. Switching libraries stops the current queue.
Playing a device track uses a temporary local copy. The device library
and its removal selection are separate from the Plex Collection. **Songs →
No Plex Match** shows tracks without a Pocket ID in the current collection,
including music added by other software. Matching is by saved ID only.

**Back up the iPod before editing.** On a verified 5.5G iPod Video, edit
the library name on Overview or select tracks to remove, then choose
**Review Changes**. The confirmation identifies the iPod, new name and
tracks to delete. Removing a song also removes it from iPod playlists.
Finder’s volume name and the Plex library are unchanged. A new review is
required if the device database changed. Keep the cable connected until
the operation finishes. **Eject iPod** asks for confirmation and uses
normal macOS ejection. It does not apply pending edits.

To copy a local playlist, open it under **Playlists → On My Mac** and click **Sync to iPod**
beside **Shuffle**. The checkmark includes the whole playlist in the next
review, even when you’ve filtered its songs. Pocket keeps the name, song order
and repeated entries. It copies missing songs once, sharing them with other
selected playlists and your Collection. Turn sync off to stop including that
playlist in future transfers. This leaves the iPod copy and its songs intact.

To copy individual songs, select them for your Collection. Open the iPod’s
**Overview → Review Additions**. Check the playlist names, numbered entries
and songs to add, then
choose **Add to iPod**. If an existing playlist with the same name has
different songs or a different order, review the replacement before confirming.
Replacing a playlist changes its entries and leaves the audio on the iPod.
Pocket skips saved Plex IDs already on the device. Music added by other apps
can appear as a duplicate. This operation never removes existing songs.
Scroll through additions or removals in one list before confirming.
After confirmation, Pocket returns to Plex. An animated panel above the
player counts songs downloaded from Plex, converted or repackaged, and
staged on the iPod. As soon as a song is ready, Pocket
can stage it while later songs download and convert. Pocket starts with two
audio downloads, staggers requests, raises concurrency after fast replies,
and backs off when downloads fail or take eight seconds. Pocket can submit
eight Plex copy requests at a time. The worker runs up to six file requests
at once, reserving capacity for browsing and streaming. Up to six conversions
and two file copies can run at once. Songs
can finish out of order; the final library follows the reviewed order.
Keep the iPod connected from confirmation through finalization.
Browse, search or play music while the copy runs. Click the animated panel
or the iPod’s name in the sidebar to view details or cancel during preparation.
Use **Back to Plex** to continue browsing. Collection edits made while
browsing apply to future reviews.

**Staged on iPod** counts temporary files. The songs appear in the iPod
library together after finalization. If a download stops receiving bytes
for 15 seconds, Pocket retries from the beginning of that song. Open the
transfer panel to check whether Pocket is waiting for Plex. Each staged
song frees another slot even if an earlier download is still pending.
Pocket retries missing audio or artwork after 2, 5 and 15 seconds. For
interrupted downloads, unreachable servers and transient HTTP errors, it
keeps trying after 30 seconds and then once a minute, even while you browse.
If another error persists or access is denied, open copy details
to see the affected song and choose **Retry Downloads**. Quitting at this
point saves progress but requires a fresh review on relaunch. Pocket keeps
finished tracks and waits for every reviewed song before updating the library.
If a helper stops during preparation, Pocket tries to save completed files
for a new review. These files require a fresh **Add to iPod** confirmation
with the same device, Plex library, song order and metadata.

Closing during preparation lets the current file copies finish, removes
the unpublished staging files from the iPod and saves all completed conversions,
including songs that finished ahead of a stalled download,
under `~/Library/Application Support/Pocket Blood/Paused`. On relaunch,
Pocket resumes after reconnecting to the same Plex library and checking
the iPod database, collection metadata, and saved file sizes. Incomplete
songs are prepared again. Saved files are staged again without another
download or conversion. **Cancel Copy** removes staged files and discards
local progress. Wait for cleanup before disconnecting.

Once the library is being finalized, closing hides the window and lets the
transaction finish in the background. Pocket publishes the verified
database once, after all songs have been staged. **Keep the cable
connected until the update finishes.** A force quit, power loss or
disconnect may require the recovery procedure in the device guide.

When `SysInfo` is empty, Pocket can identify supported iPod Videos through
Apple’s storage driver. Unknown models stay read-only. If
macOS prompts for removable volume access, grant it to Pocket to read
the iPod. See the [device guide](../device/README.md) for backup and recovery.

The playing song has a seven-bar waveform in place of its album track number,
over its artwork in playlists, Songs, Collection and search results, or beside
its title when artwork is hidden. It freezes when paused and stays still with
macOS Reduce Motion.

Album pages show numbered titles and times. The footer shows the release
date or year, song count, runtime and copyright when available. For paged
albums, Pocket uses Plex's album duration if supplied and omits the runtime
when only a partial track list is available.

The AirPlay button beside Queue opens the system picker for the desktop
player. Pocket uses one AVPlayer for Plex ranges, iPod copies and converted
files. macOS supplies the device list and its icons. Use the slider at the
right of the player to adjust Pocket’s volume, or click the speaker to mute
and unmute. For speaker volume, open **AirPlay** and use the controls macOS
provides for the receiver, or use the receiver’s own controls. The system
picker does not expose individual speaker volumes or a speaker count to Pocket.
See [AirPlay verification](../docs/airplay.md) for receiver checks
that require a physical speaker.

While a track is loaded, Pocket publishes title, artist, album, elapsed
time, duration and play state to macOS Now Playing. Connected devices may
display that information. System play, pause, previous, next and seek
commands use the same queue as the playback bar. Stopping playback clears
Pocket’s metadata and removes its command handlers.

Playing a song leaves the Collection unchanged. For unsupported streams,
Pocket downloads a temporary original. If AVPlayer rejects it, Pocket runs the bundled file-only FFmpeg
in the background and plays a temporary 256 kbps AAC copy. Skipping a track
cancels pending conversion. The original on Plex stays untouched. See the
[FFmpeg source and distribution notes](../audio/README.md#building-and-shipping-ffmpeg).

Click the player artwork to open the current album without interrupting
playback. Click the artist name on an album to browse that artist’s records.
Right-click an album in Plex, including in search results or on the album
cover in its detail view. Choose **Play**, **Shuffle**, **Play Next**,
**Get Info**, **Show Album in Library** or **Add to Playlist**. Local lists
skip songs already present. Plex adds one song at a time; if an addition
fails, check the playlist before trying again.
The list button beside AirPlay opens **Queue** alongside the library.
Play an album to queue
the whole record, or start on any song for the rest of the album. Use **Play
Next** or **Add to Queue** from a song’s menu. Click an upcoming song to jump
to it, drag its handle to reorder, or click the minus to remove it. A dark
line marks where the lifted song will land. Press Escape to cancel the drag. **Clear
Queue** stops playback. Escape closes the panel.

**Save as Playlist…** captures the current song and upcoming songs in order.
You can also click **+** beside **Playlists** while you have a queue.
Choose **Plex** to create an audio playlist for your signed-in profile, or
**On My Mac** to keep it local to this Mac and Plex library. Pocket initially
selects Plex and remembers the last successful destination for each library.
Neither choice adds songs to your iPod Collection.

To add one song, right-click it or click **•••**, then choose **Add to Playlist**.
Choose **New Playlist…** to start with just that song. **Recents** shows up to
three recently created or updated playlists. The full list follows under
**On My Mac** and **Plex**. Plex smart playlists manage their own membership.

You can also drag a song from an album, search results, or a song list to the
playlist panel on the left. Release over a highlighted destination to add it.
Hold near the top or bottom to scroll, or press Escape to cancel.

- Click **Playlists** to see **Plex Playlists** and **On My Mac Playlists**
  in separate sections. The arrow beside **Playlists** expands or collapses
  shortcuts to each source without changing the main view.
  Saving a new playlist to Plex never replaces a server playlist. If a request times out, check Plex
  before submitting again. Pocket doesn't automatically repeat the write.
  Open a playlist and choose **Duplicate on My Mac** to review a local copy
  of its available songs without changing playback.
- **Playlists → On My Mac** shows only local playlists. Click a name to browse its songs in the
  main window without changing playback or the queue. Choose **Play**, **Shuffle**,
  or double-click a song to start playback. Clear the playlist search and
  drag a song up or down to reorder it. The dark line shows where it will land.
  To rename a playlist, right-click its card or detail header and choose
  **Rename**. Type over the highlighted name. Press
  Return or click outside to save, or press Escape to cancel. If you’ve
  synced it before, the next review uses the new name and leaves the old
  iPod playlist intact.
  Right-click a local playlist name and choose **Delete Playlist…** to remove
  the saved list after confirmation. Your songs and queue stay intact.
  To replace a playlist,
  edit the queue and save locally under the same name, then choose **Replace**.
  **Copy to Plex** opens a draft for review and leaves the local copy intact.

The album Shuffle button starts shuffled playback. The bottom Shuffle button
shuffles upcoming songs without restarting the current track. Repeat cycles
through one song (`repeat.1`), the whole queue (`repeat`), and off. Active
modes have a blue circular background.

Use the circular arrow beside Search to retry failed covers, reload the current Plex page and
invalidate cached group memberships. A playlist edit can replace a song
without changing the count. Refresh leaves your saved song IDs intact.

Collection files are limited to 64 MiB on save and restore. Pocket refuses
to load a symlink in place of a collection file. If a save fails, closing
offers retry, continued editing, or explicit discard. An unexpected audio
stop pauses the queue when the player cannot confirm the end of the track.

For playback-only iterations, run `./verify.sh --playback` from the project
root after a full build. It reuses the device helpers, runs the desktop suite,
mock Plex and native playback checks offscreen, and builds `build/playback/Pocket.app`.
It skips packaged device transfers, recovery and release archive checks.
Run `./verify.sh` before release or after changing the device helpers.

Run `python3 ui/test.py` for the isolated mock account, thumbnail, silent audio,
save, relaunch, approval, cancellation and unsafe-file checks. These run offscreen by default.
GitHub Actions sets `POCKET_VISIBLE_TESTS=1` to exercise a native window. See [effect boundaries](../docs/effects.md)
for the compiler-checked service requirements and failure types.
After `./verify.sh`, run `POCKET_STRESS_COPY=1 POCKET_DEVICE_APP="$PWD/build/Pocket.app" python3 ui/test.py`
to exercise 211 additions with two stalled requests, a restart and a failed download.

To inspect an album without screen recording permissions, run:

```sh
POCKET_UI_SHOT="$PWD/build/detail.png" POCKET_UI_DETAIL=2 \
  build/Pocket.app/Contents/MacOS/Pocket
```

Pocket renders one frame offscreen and exits. Omit `POCKET_UI_DETAIL` for the
album grid. The sample library has gray placeholders and no playable audio.
