# Pocket guide and developer notes

Pocket is a local macOS music browser and sync app for a **5.5-generation iPod Video running Apple firmware**. [Pocket.app](../ui/README.md) uses Blood `pkg/ui`, native SF Symbols, and direct Blood bindings for audio and artwork.

## Typed effects and verification

All five packages pin **Blood 0.0.22**. The [effect report](effects.md) shows compiler-reported signatures from the core, UI, Plex, audio, and device packages. For example, [saving the collection](../ui/src/session.blood) requires filesystem access and can return an I/O error:

```blood
fn save_collection(d:Desktop,home:str) needs { std.sys.Fs } fails { std.sys.IoError }
```

`python3 tests/effects.py` compares the signatures and package capability limits to the reviewed report and verifies that the compiler rejects eight invalid callers. `./verify.sh` includes this check. See `blood guide effects` and `blood guide packages` for the language rules.

The [0.0.22 safety review](blood-review.md) maps the findings to runtime tests and explains the remaining risks.

## Try it

Unzip [Pocket.zip](https://github.com/cmatta/Pocket/releases/latest/download/Pocket.zip), drag **Pocket.app** into **Applications**, and open it on an Apple silicon Mac running macOS 26 or 27. Homebrew is not required. See [What’s new](../CHANGELOG.md) for changes by version.

On first launch Pocket shows a sample library with fictional metadata and no playable audio. If you previously used the Blood preview, Pocket reuses its Plex login, collection and paused copies.

To use Plex:

1. Choose **Sign in to Plex**. Authorize in the browser, pick a Plex Home user and enter their PIN if needed. Pocket opens the only available music library automatically or asks you to choose among several. Complete setup as the parent; protect the administrator profile with a PIN and sign out of the parent’s browser session afterwards. Pocket does not sign out of Plex in your browser.
2. Use **Search Library** for grouped results across artists, albums, songs, playlists and genres, or the toolbar search for the current section. Checkboxes edit the saved Collection. Selecting a group takes a snapshot; future releases stay unchecked. A playlist selects songs but does not create a named playlist on the iPod.
3. Double-click a song to stream it from Plex before deciding whether to add it. Listening leaves the Collection unchanged. Use the checkbox to keep a song, **•••** for song actions, and ⌘← / ⌘→ to skip tracks.
4. Before a first real transfer, **back up the iPod independently**, disable other automatic syncing, and close other sync software. Use an initialized, trusted device with a readable database and model information. Enable disk use if necessary. Start with a small album.
5. Open the iPod in the sidebar and choose **Review Additions → Add to iPod**. Click the animated panel above the player to see progress or cancel during preparation. Keep the device connected until completion, then use the eject control. Verify the album, artwork and playback on the iPod.

Additions preserve existing tracks. To remove songs, select them in the iPod library and choose **Review Changes**. **This can delete songs added by other software.**

libgpod rewrites the database and can lose unsupported fields. **FAT32 requires exclusive access:** no other app should change files on the iPod during sync or recovery. If interrupted, see [recovery](../device/README.md#recovery-and-limits). Never restore an empty database over an existing collection.

### Recover an interrupted transfer

Keep the iPod connected. If a transfer is still running, let it finish and refresh the iPod. If **Recovery needed** remains, close other apps that sync the iPod and back it up, including the hidden `iPod_Control` folder.

1. Select the iPod in Pocket and choose **Review Recovery…** on the Overview screen. This check is read-only.
2. Check the device name and proposed changes. **Cancel** leaves the iPod untouched. **Recover Library** discards staged files and rolls back any unfinished library changes.
3. Wait for Pocket to reopen the library. Review missing songs before copying them again.

If Pocket cannot verify the transfer, leave the pending folder intact. Don’t delete it or restore the iPod in Finder.

### Browsing and slow connections

Pocket streams supported originals in small HTTPS ranges, including when you seek. If the server or format does not support streaming, Pocket can download a temporary copy for local playback. iPod transfers always require complete files.

Pocket requests up to 48 group titles or 100 songs per page. The scrollbar represents the entire grid from the first response. Drag anywhere to request that range directly. Unloaded tiles reserve their space, and **Retry** appears if a request fails. The Back button beside Search (⌘[) returns to the previous grid, preserving its search and scroll position. Song lists have page arrows.

Visible artwork fills in over music-note placeholders using thumbnails up to 400 pixels across. The larger sync artwork is handled separately. You can change sections or search while Plex is responding; leaving a page cancels its outstanding metadata request. The Collection view uses saved selections locally.

Each metadata page has a 10-second network budget shared across the server’s secure addresses. This excludes startup, Keychain prompts, and time spent loading additional pages for a whole-group selection. A slow preferred address gets an 800 ms head start before Pocket tries a second route. Pocket remembers the working address for later requests.

If browsing stalls on a home network, check Pocket’s access under **System Settings → Privacy & Security → Local Network**, then confirm that Plex allows secure connections.

### Keychain prompts

Click **Plex · Connected** at the bottom of the sidebar, then **Sign Out** to stop playback and remove Pocket’s saved Plex login from this Mac. Finish or cancel any iPod copy first. Your Collection stays on this Mac, and signing out of Pocket leaves your browser session unchanged.

Provisioned Developer ID builds keep the selected Plex library session in Pocket’s private Data Protection Keychain group on this Mac. Pocket tries to import an existing login silently. If macOS requires approval for that migration, click **Allow Plex Access** in the sidebar. Pocket verifies the new item before removing the old one. Subsequent launches use the protected item while the Mac is unlocked.

Ad-hoc development builds still use the login keychain and cannot access the protected session. macOS can treat a rebuilt `plex` helper as a different program. Only approve a prompt if you recognize the requester and expected the action. Pocket never needs you to type your Mac password into its own window.

## Versioning

Pocket uses `major.minor.patch`. Increment the patch for fixes and the minor
version for new features. During 0.x, use a minor version for breaking
changes and document them in the changelog. Starting at 1.0.0, breaking
changes require a new major version.

Set `CFBundleShortVersionString` in `native/Info.plist` and `X-Plex-Version`
in `plex/src/transport.blood` to the same numeric version. Increment
`CFBundleVersion` for every distributed build, including test builds.
About Pocket shows the release version and keeps the build number internal.
For prereleases, add a `PocketPrerelease` string such as `beta.1` or `rc.1`
to the plist. Remove it for the final release. Add a matching heading to
`CHANGELOG.md`, for example `## 0.5.0-beta.1`. The app and source archive
both include this file.

## Build on macOS

[GitHub Actions](https://github.com/cmatta/Pocket/actions/workflows/macos.yml) runs `./verify.sh` on macOS 26 for pushes to `main`, pull requests and manual builds. A matching `v` tag such as `v0.4.0` publishes the verified app, dependency sources and `SHA256SUMS.txt` to GitHub Releases. Tags such as `v0.5.0-beta.1` publish as prereleases. The current workflow uses ad-hoc signing. Use the Developer ID distribution process for notarized downloads. To verify both downloaded ZIPs, put them and the checksum file in one directory and run `shasum -a 256 -c SHA256SUMS.txt` there.

Pocket runs on Apple silicon (arm64) with macOS 26.0 or later. The app bundles FFmpeg, FFprobe and the device libraries. No Homebrew installation is required to run or build it.

To build, install Blood (`blood toolchain install 0.0.22`), Xcode Command Line Tools and Python 3.9+. The first build downloads checksum-pinned FFmpeg and libgpod sources and Homebrew `arm64_tahoe` bottles for the device libraries. Keep the `audio/.build` and `device/.build` caches for subsequent builds.

```sh
(cd ui && blood pkg fetch)
./build.sh
open build/Pocket.app
```

By default `build/Pocket.zip` contains an ad-hoc signed, unnotarized app. Distribute `build/Pocket-sources.zip` alongside it with equivalent access to the matching Pocket, FFmpeg and libgpod sources and build scripts. Choose **Pocket → About Pocket** for the version, source repository, [GPL v3.0 license](../LICENSE) and third-party notices. See [FFmpeg distribution requirements](../audio/README.md#building-and-shipping-ffmpeg).

Use `./build.sh --ui` to reuse the compiled device helpers and cached dependencies. For an offline desktop check, run `POCKET_UI_SHOT="$PWD/build/Pocket.png" build/Pocket.app/Contents/MacOS/Pocket`. The legacy AppKit adapter remains available for regression tests via `native/build.sh`.

### Local Developer ID distribution

Choose a Developer ID Application identity from `security find-identity -v -p codesigning`. In Apple Developer, register `com.cmatta.Pocket` as an explicit App ID and download a Developer ID distribution profile for that certificate. Pocket uses its own application identifier as its private access group; no shared Keychain entitlement or helper App ID is required. Configure `xcrun notarytool store-credentials Pocket` once on the signing Mac. Keep private keys outside the checkout.

```sh
POCKET_PROFILE="/absolute/path/Pocket.provisionprofile" \
  POCKET_SIGN_IDENTITY="<certificate fingerprint>" ./verify.sh && ./notarize.sh
```

The signed build enables hardened runtime and secure timestamps for the app, helpers and libraries. `notarize.sh` submits the verified ZIP using the `Pocket` Keychain profile (override with `POCKET_NOTARY_PROFILE`). It staples the accepted ticket to an extracted copy, checks the repackaged app with Gatekeeper and writes `build/SHA256SUMS.txt`. Distribute the final `build/Pocket.zip`; the original `build/Pocket.app` remains unstapled.

With `POCKET_PROFILE` and `POCKET_SIGN_IDENTITY` exported, `bash tests/keychain_update.sh` checks access across two different signed test builds. It uses random, disposable Keychain service names and a fictional session. The first build saves the item. The second reads it with interaction disabled and signs out. Neither build opens a window or contacts Plex.

## Data and compatibility

- [Plex](../plex/README.md): trusted HTTPS connections, Home profile selection, credentials stored in macOS Keychain. Requires access to original single-part audio files. Refreshing metadata does not replace existing on-device audio for an unchanged track ID.
- [Audio](../audio/README.md): compatible AAC and MP3 are remuxed; FLAC and other incompatible inputs use Apple's 256 kb/s AAC encoder through FFmpeg. Storage numbers are estimates.
- Local selections, metadata and paused transfers: `~/Library/Application Support/Pocket Blood/`. The existing directory name is retained for compatibility. Keep enough free space on the Mac for prepared music.
- [Device](../device/README.md): Apple firmware only. No Rockbox support yet. No cloud sync of selections or play counts.

### First hardware check

Test a single short album before a large transfer. Verify track order and artwork in the iPod's menus and play the first and last tracks. Reconnect and confirm those tracks no longer appear as additions. If the model is unrecognized, the database is compressed, or a previous sync needs recovery, stop and address the warning before attempting a larger transfer.

## Verification

Run `./verify.sh` from a macOS desktop with `jq` installed. It rebuilds all packages and renders the Blood desktop and screenshots offscreen. The first build needs network access for pinned dependencies; the tests use mock Plex responses, synthetic silence and disposable iPod databases.

GitHub Actions runs `POCKET_VISIBLE_TESTS=1 ./verify.sh` to exercise real windows and the two additional AppKit suites. This mode can take keyboard focus. Running `tests/qa_appkit.py` or `tests/pipeline.py --app` directly also opens windows.

- `python3 ui/test.py` runs the Blood desktop with an isolated mock helper, exercises transactional Plex Home sign-in and checks that the playback clock advances on silent audio before pausing and relaunching.
- `python3 tests/qa_portable.py` extracts the release ZIP to a path with spaces, checks signatures and macOS deployment targets, and exercises the app, converter and iPod reader with a system-only PATH. When `sandbox-exec` is available it also blocks access to Homebrew paths.
- `python3 tests/qa_appkit.py` checks native controls, row clicks, menu actions, selection persistence, playback queues and recovery.
- `python3 tests/pipeline.py --app` exercises sign-in, relaunch, simulated Keychain refusal and explicit approval. It jumps to the last artist and verifies that grid height and scroll position are stable. Without `--app` it checks cancellation, stale plans, removals and backups.
- Optional: `device/test-images.sh` creates and mounts temporary HFS+ and FAT32 disk images.

These tests cannot verify live Plex permissions, macOS Keychain prompts, USB hardware or playback on Apple firmware.
