# Pocket 0.5.0: AirPlay plan

Research and proposed milestones, pending receiver tests. Target native
AppKit on Apple silicon, macOS 26 and 27. The picker and player binding
compiled against SDK 27.3 with a macOS 26 deployment target.

## First experiment

Bind a real [AVRoutePickerView](https://developer.apple.com/documentation/avkit/avroutepickerview/player)
to one desktop-owned `AVPlayer`. Verify audible playback of a local file,
then a `pocket-audio://` asset served by a mock range loader. Switch between
the Mac and a receiver, seek and replace the item. Check whether the selected
route survives these transitions before migrating production playback.

## Architecture

- Today `plex/stream.inc` owns an `AVPlayer` in a separate child for each
  stream. The Blood desktop uses `AVAudioPlayer` for temporary originals,
  converted files and iPod copies (`ui/src/player_controls.blood`). The
  picker takes an in-process player object. Reuse one `AVPlayer` and replace
  its item. Blood retains queue order, repeat, shuffle, playback intent and
  recovery; the native adapter delivers player events tagged by request ID.
- Move the [resource loader](https://developer.apple.com/documentation/avfoundation/avassetresourceloader)
  next to the player. Design a bounded private byte channel to the verified
  Plex helper. Keep HTTPS, tokens, scoped track resolution, per-stream IDs,
  range and validator checks there. Cancel obsolete reads on seek or skip.
  Keep credentials out of asset URLs, logs and metadata. Avoid a LAN server
  and undocumented [header options](https://developer.apple.com/forums/thread/20421).
- Preserve the temporary-file fallback. Handle asynchronous item readiness
  and failures, keep files alive until detached, and discard stale events.
  Use the player timeline. Only a confirmed end advances the queue. On an
  unexpected stop retain position and wait for explicit resume. Test whether
  route loss causes automatic local playback before promising pause behavior.
- Reserve space beside Queue in Blood and position the native picker there
  through AppKit. Test live resize, overlays, focus, keyboard and VoiceOver.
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
3. **Beta 3:** Test disconnect recovery. Add `MPNowPlayingInfoCenter` and
   `MPRemoteCommandCenter` if ready; publish only current track metadata and
   clear it on stop. SDK checks exclude `MPNowPlayingSession` on native macOS.
4. **Release candidate:** With permission, test on macOS 26 and 27 with a
   receiving Mac, HomePod and Apple TV where available. Record receiver OS,
   discovery, pairing refusal, actual audible output, latency, track changes,
   network loss and return to local output. Check other apps' audio separately.
   Confirm grouping on real receivers before advertising multiroom or speaker
   names. Run full verification and notarize the release.

Apple references: [AirPlay audio and buffering](https://developer.apple.com/videos/play/wwdc2023/10238/),
[AirPlay design](https://developer.apple.com/design/human-interface-guidelines/airplay),
[Mac speaker selection](https://support.apple.com/en-us/105068),
[receiver troubleshooting](https://support.apple.com/en-us/102587).
