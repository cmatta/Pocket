# What’s new in Pocket

## 0.5.0-beta.18

- See the current song’s waveform in Plex and local playlists, Songs, Collection and search results. It appears over the artwork or beside the title in narrow windows.

## 0.5.0-beta.17

- A seven-bar waveform replaces the current song’s number in album view. It pauses with playback and stays still when Reduce Motion is on.

## 0.5.0-beta.16

- Open Playlists to see Plex and On My Mac in separate sections. Expand the sidebar arrow to browse either source on its own.
- Show the AirPlay icon without a text label underneath.

## 0.5.0-beta.15

- Browse Plex and local playlists together in Playlists. On My Mac now opens local playlists in the main window.
- Right-click a Plex album to play it, shuffle it, play it next, add it to a playlist, get info or show it in the library.
- Center the Back button text and distinguish Pocket’s volume from AirPlay speaker controls.

## 0.5.0-beta.14

- Plex audio now downloads in the background while Pocket plays it. Resizing the window no longer holds up audio requests, and seeking back can reuse downloaded audio.
- When the current download is complete, Pocket can start loading the next song during the last three seconds of playback.

## 0.5.0-beta.13

- Apply Pocket’s volume adjustment to the audio mix before routing it to AirPlay.
- Refresh the player clock as you resize the window.
- Start recovery after eight seconds without progress on an established Plex stream. Initial buffering still allows 30 seconds.

## 0.5.0-beta.12

- Adjust Pocket’s volume in the player. Click the speaker to mute or restore the previous level.
- Open Queue beside your library. The track list adjusts to fit, and the player stays in place.
- Click the player artwork to open the current album, then click the artist’s name to browse their albums. Back now names the playlist you came from.
- Drag the space beside the window controls to move Pocket. Double-click there to use your macOS title-bar setting: Fill, Zoom, Minimize, or Do Nothing.

## 0.5.0-beta.11

- Resume from the displayed position if the audio player resets to the beginning while a song is paused.

## 0.5.0-beta.10

- When you quit during an iPod transfer, playback stops as the window closes. Pocket still finishes pending device writes safely.

## 0.5.0-beta.9

- If the song changes while you’re dragging the playback position, releasing the mouse leaves the new song at its own position.

## 0.5.0-beta.8

- Avoid unnecessary file cleanup and memory use when skipping quickly through songs on an iPod.

## 0.5.0-beta.7

- Reduce memory use during long Plex listening sessions by releasing temporary audio buffers as soon as the player has received them.

## 0.5.0-beta.6

- If Plex denies access to a song, Pocket keeps your place in the queue and skips the automatic download attempt.

## 0.5.0-beta.5

- Keep streaming after a long window resize when playback is still progressing. A pause from macOS also keeps the queue paused if a delayed end-of-track event arrives after an interruption.

## 0.5.0-beta.4

- Start streaming a song while Plex is busy downloading music for your iPod or loading other pages. Pocket reserves room for playback and browsing during transfers.

## 0.5.0-beta.3

- Control Pocket from macOS Now Playing. Play, pause, skip or seek with system controls. Pocket shares the current title, artist, album and playback progress with macOS while a track is loaded.

## 0.5.0-beta.2

- Use the AirPlay picker for Plex streams and iPod tracks. Pocket keeps the same player when you change songs, seek or switch to a temporary local copy.

## 0.5.0-beta.1

- Try the native AirPlay picker beside Queue when playing iPod tracks or temporary local copies. Direct Plex streams still use the existing player in this beta.

## 0.4.1

- Pocket now redraws the library, queue and playback controls as you drag the window edges.

## 0.4.0

### Playback and browsing

- Start an album at any song to play from there to the end. Use Play Next and Add to Queue to decide what follows.
- Open Queue to jump to a song, drag songs into a new order, remove them or clear the queue. Shuffle keeps the current song and listening history in place.
- Right-click a song and choose Go to Artist or Go to Album. Pocket stays in the library you’re browsing, on Plex or on your iPod. Back returns to the source list.

### Playlists

- Save a queue to Plex or On My Mac. Add songs from the right-click menu or drag them onto a playlist.
- Browse local playlists without changing playback. Drag songs to reorder them, or duplicate a Plex playlist to edit a local copy.
- Rename a local playlist by clicking its selected name again or choosing Rename from its menu. Press Return to save or Escape to cancel.

### iPod transfers

- Select Sync to iPod beside Shuffle on a local playlist. Review the playlist name and song order before creating or replacing it on the iPod.
- Repeated songs keep their positions. Pocket copies missing audio once, even when several playlists share a song. Turning sync off leaves the iPod copy intact.
- Interrupted downloads retry automatically. Pocket preserves ID3 tags on original downloads and uses separate Plex sessions for playback and transfers.

## 0.3

- Stream from Plex on Apple silicon Macs, save a Collection and review transfers to an iPod Video running Apple firmware.
- Sign in with Plex Home and reconnect using a session stored in the macOS Keychain.
