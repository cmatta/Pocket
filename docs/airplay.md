# Pocket 0.5.0: AirPlay plan

Implementation plan and remaining receiver tests. Target native
AppKit on Apple silicon, macOS 26 and 27. The picker and player binding
compiled against SDK 27.3 with a macOS 26 deployment target.

## What the automated checks establish

Pocket binds an [AVRoutePickerView](https://developer.apple.com/documentation/avkit/avroutepickerview/player)
to the desktop `AVPlayer`. `tests/qa_portable.py` checks that the shipped
executable links the system picker, player and media centers. Silent tests
exercise player changes, authenticated byte ranges, fallback and queue
controls. Actual audio routing still needs a listener and a receiver.

## Architecture

- Pocket 0.4.1 used a separate Plex playback process per song and an
  `AVAudioPlayer` for local files. The picker takes an in-process player.
  `ui/src/Player.m` now retains one `AVPlayer` and replaces its item.
  Blood owns queue order, repeat, shuffle, playback intent and recovery.
  Item and seek generations guard asynchronous native events.
- The [resource loader](https://developer.apple.com/documentation/avfoundation/avassetresourceloader)
  runs on a serial queue independent of AppKit. A scoped Blood task owns a
  separate, noninteractive Plex worker. It sends one bounded read at a time
  through the existing [private worker pipes](../plex/README.md). The helper
  handles HTTPS, tokens, scoped track resolution, per-stream IDs and validator
  checks. Sequence numbers distinguish obsolete reads after a seek or skip.
  Keep credentials out of asset URLs, logs and metadata. Avoid a LAN server
  and undocumented [header options](https://developer.apple.com/forums/thread/20421).
- The worker fills an unlinked temporary file in verified 128 KiB blocks.
  A seek into a missing block takes priority over sequential reads. Only
  complete blocks are available to AVFoundation, even after writing the tail
  of a sparse file. macOS caches file pages. Once the current download is
  complete and playback has three seconds left, the next track can preload
  up to 4 MiB. Queue edits invalidate a mismatched preload.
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
4. **Release candidate:** Complete the receiver checks below, run full
   verification and notarize the release.

## Receiver checks requiring explicit permission

Run on macOS 26 and 27 with an authorized receiving Mac, HomePod or Apple TV.
Start at low volume on both ends, use a private room and choose a non-sensitive
test track. Title, artist and album can appear on the receiver. Record the
Pocket build, macOS version, receiver model and OS, audio format, observed
delay and outcome for each check. Omit server addresses and account details.

1. **Discovery and pairing.** Open AirPlay beside Queue. Cancel once and
   decline pairing once where possible. Check that the original output and
   queue remain usable. Connect, then confirm the sound comes from the
   receiver. Check whether another app's output changed separately.
2. **Position and queue.** Use a queue containing the same song twice.
   Pause midway, switch outputs and verify playback stays paused. Resume,
   seek past the buffered portion and skip to the next occurrence. Check
   queue position, sound location, elapsed time and Repeat One. Switch back
   to the Mac and verify the same song continues.
3. **Sources.** Repeat with a Plex stream, a song requiring local conversion
   and an authorized read-only iPod playback fixture. Record any need to
   reselect the receiver after a song change. No sync or device edits.
4. **Disconnect.** With the Mac volume still low, disconnect the receiver
   while playing and again while paused. Record whether audio moves to the
   Mac, stops or resumes unexpectedly. Check the song and position, then
   reconnect and confirm that one resume action suffices.
5. **Controls.** Check keyboard focus, VoiceOver, resizing and opening the
   picker above the playback bar. Check Control Center and media keys while
   playing and paused. Confirm Pocket releases controls on stop and quit.
   Test sign-out only with a disposable account.

Mark untested cases explicitly. Keep multiroom and speaker-name claims
out of release notes until tested on the relevant hardware.

Apple references: [AirPlay audio and buffering](https://developer.apple.com/videos/play/wwdc2023/10238/),
[AirPlay design](https://developer.apple.com/design/human-interface-guidelines/airplay),
[Mac speaker selection](https://support.apple.com/en-us/105068),
[receiver troubleshooting](https://support.apple.com/en-us/102587).
