# Pocket 0.5.0: AirPlay plan

Implementation plan and remaining receiver tests. Target native
AppKit on Apple silicon, macOS 26 and 27. The picker and player binding
compiled against SDK 27.3 with a macOS 26 deployment target.

## First experiment

Bind a real [AVRoutePickerView](https://developer.apple.com/documentation/avkit/avroutepickerview/player)
to one desktop-owned `AVPlayer`. Verify audible playback of a local file,
then a `pocket-audio://` asset served by a mock range loader. Switch between
the Mac and a receiver, seek and replace the item. Check whether the selected
route survives these transitions before migrating production playback.

## Architecture

- Pocket 0.4.1 used a separate Plex playback process per song and an
  `AVAudioPlayer` for local files. The picker takes an in-process player.
  `ui/src/Player.m` now retains one `AVPlayer` and replaces its item.
  Blood owns queue order, repeat, shuffle, playback intent and recovery.
  Item and seek generations guard asynchronous native events.
- The [resource loader](https://developer.apple.com/documentation/avfoundation/avassetresourceloader)
  runs next to the desktop player. Blood sends one bounded read at a time
  through the existing [private worker pipes](../plex/README.md). The helper
  handles HTTPS, tokens, scoped track resolution, per-stream IDs and validator
  checks. Sequence numbers distinguish obsolete reads after a seek or skip.
  Keep credentials out of asset URLs, logs and metadata. Avoid a LAN server
  and undocumented [header options](https://developer.apple.com/forums/thread/20421).
- Preserve the temporary-file fallback. Handle asynchronous item readiness
  and failures, keep files alive until detached, and discard stale events.
  Use the player timeline. Only a confirmed end advances the queue. On an
  unexpected stop retain position and wait for explicit resume. Test whether
  route loss causes automatic local playback before promising pause behavior.
- Blood reserves space beside Queue and AppKit positions the native picker.
  Offscreen tests cover resizing, hiding and hit testing. Check focus,
  keyboard and VoiceOver with the visible app.
  Use the native active appearance. Picker delegate callbacks describe
  presentation; `AVRouteDetector` describes availability. `isExternalPlaybackActive`
  concerns video. None reliably identifies the current audio speaker.
- Leave discovery, pairing and grouping to macOS. [Local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)
  treats system AirPlay separately from direct Plex LAN access. No additional
  Bonjour browsing or inbound listener is planned.

## Milestones and verification

1. **Beta 1:** Prove the picker and player design, then migrate local playback.
   Keep existing Plex playback working during migration.
2. **Beta 2:** Route authenticated Plex, converted audio and iPod copies
   through the same player. Test silent mock streams, cancellation, failed
   ranges, repeated queue items, fallback and cleanup offscreen.
3. **Beta 3:** `MPNowPlayingInfoCenter` publishes the current title, artist,
   album and timeline. `MPRemoteCommandCenter` forwards controls to Blood.
   The observed playback rate drops to zero while waiting for a range.
   Stop clears metadata and unregisters Pocket's handlers. The desktop test
   uses fake centers for command bursts, playback and cleanup. SDK checks
   exclude `MPNowPlayingSession` on native macOS.
4. **Release candidate:** With permission, test on macOS 26 and 27 with a
   receiving Mac, HomePod and Apple TV where available. Record receiver OS,
   discovery, pairing refusal, actual audible output, latency, track changes,
   network loss and return to local output. Check other apps' audio separately.
   Verify Control Center and keyboard commands while playing and paused,
   and confirm Pocket releases the controls after stop, sign-out and quit.
   Confirm grouping on real receivers before advertising multiroom or speaker
   names. Run full verification and notarize the release.

Apple references: [AirPlay audio and buffering](https://developer.apple.com/videos/play/wwdc2023/10238/),
[AirPlay design](https://developer.apple.com/design/human-interface-guidelines/airplay),
[Mac speaker selection](https://support.apple.com/en-us/105068),
[receiver troubleshooting](https://support.apple.com/en-us/102587).
