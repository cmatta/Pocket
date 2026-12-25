# macOS audio helper

Build on Apple silicon with Blood 0.0.22 and Xcode Command Line Tools. From the project root:

```sh
audio/build.sh
audio/convert SOURCE TRACK_JSON OUTPUT_DIR
```

`SOURCE` is a local file; its extension is irrelevant. `TRACK_JSON` is a
regular UTF-8 JSON file of at most 1 MiB. A symlink at the final path is
rejected. For example:

```json
{"id":"42","title":"Silence","artist":"Test","album":"Samples","albumArtist":"Test","genre":"Test","year":2026,"disc":1,"number":3,"duration":2000,"art":"/path/to/cover.jpg"}
```

`audio/package.blood` defines a standalone package. The build script runs
Blood inside `audio/`. The helper resolves `ffmpeg`, `ffprobe`, and `plex`
beside its own executable, independently of `PATH`. It passes separate
arguments to FFprobe and FFmpeg and allows only the `file` protocol for
each input, including artwork and nested media. It takes the first
audio stream, replaces file tags with the supplied metadata, and embeds
the local JPEG as front cover. Use `""` for no cover. Relative paths use
the caller's working directory. `id` and `duration` (milliseconds) are
caller data; the helper processes the entire source.

Mono/stereo MP3 and AAC-LC at 32, 44.1 or 48 kHz are remuxed without
re-encoding unless the reported bitrate exceeds 320 kb/s. Other audio
is converted to 44.1 kHz stereo AAC targeting 256 kb/s via AudioToolbox.
MP3 uses ID3v2.3; AAC uses M4A.

Success creates the directory if necessary and prints one JSON object:
`{"path":"/absolute/output/UUID.m4a"}` (or `.mp3`). Each call creates
a unique file. The caller owns cleanup. Errors go to stderr with a
nonzero exit status, including unreadable nonempty artwork paths.

## Building and shipping FFmpeg

`build-ffmpeg.sh` downloads the pinned upstream 8.1.4 release on first use
and verifies its SHA-256 before extraction. The pin was checked against
the detached signature using FFmpeg's published release key fingerprint
`FCF986EA15E6E293A5644F10B4322F04D67658D8`. For offline builds, provide
`audio/.build/ffmpeg-8.1.4.tar.xz` beforehand. The ignored `.build/`
directory caches the archive and a build tree keyed by the script hash.
Remove that directory to force a clean download and rebuild.

Both command-line tools target arm64 macOS 26.0. They link FFmpeg
libraries statically and use only Apple system frameworks and libraries
at runtime. The build enables only the file protocol, disables network,
GPL, version 3 and nonfree components, and disables dependency autodetection.
The limited CLI supports the helper's inputs (FLAC, MP3, AAC, WAV, ALAC,
Ogg Vorbis/Opus, AIFF, JPEG) and outputs (MP3, M4A with `aac_at`).

Release packaging:

1. Copy `audio/convert`, `audio/ffmpeg`, `audio/ffprobe` and the separately
   built `plex` executable into `Contents/MacOS/`. Sign the executables
   before signing the app.
2. Copy `audio/notices/` to `Contents/Resources/FFmpeg/` and include
   `audio/build-ffmpeg.sh` there. Keep the license and notices accessible.
3. Distribute the complete matching `audio/.build/ffmpeg-8.1.4.tar.xz`
   and `audio/build-ffmpeg.sh` alongside the app download with equivalent
   access, or include them in the distribution. An upstream link alone
   does not supply the corresponding source. Preserve LGPL user rights
   in any distribution terms.

## Prepare a Plex track

```sh
audio/convert prepare TRACK_JSON_FILE "/absolute/cache root"
```

Supply an existing, private directory and a catalog track with an opaque
Plex `id` and optional Plex artwork ID in `art`. Place `plex` beside
`convert`. On a miss the helper invokes `plex cover ART DEST` if needed
and `plex audio ID DEST`, then runs the same conversion pipeline. Success
prints the original JSON object with `path` set to the absolute audio
path and `art` set to an absolute JPEG path or `""`. The caller retains
the cache. Errors are reported on stderr with a nonzero exit status.

### Parent-managed downloads

Set `POCKET_BROKER=1` on `convert prepare` to delegate downloads to the
parent's authenticated session. Each required download writes one UTF-8
line directly to stderr, for example:

```text
POCKET_FETCH:["cover","opaque artwork ID","/absolute/cache root/.../file.jpg"]
```

Read stderr while the process runs. For each `POCKET_FETCH:` line, parse
the JSON array `[kind, id, dest]` (`kind` is `cover` or `audio`). Only these
three arguments cross the request pipe. Keep credentials in the parent.
After closing the completed destination file, write and flush `1\n` to
the child's stdin, or `0\n` on failure. The child waits for each reply
before sending another request. Failure, malformed replies, and EOF abort
preparation without falling back to `plex`. Full cache hits send no requests.
Other stderr lines are diagnostics; stdout still carries the final JSON.

`AAC-v2/` separates these entries from the native helper's older cache.
Blood’s standard SHA-256 implementation hashes track metadata with sorted top-level fields.
Each track folder has an `index.json` atomically replaced only after
conversion succeeds. Hits require a regular file in that folder with the
recorded byte count, SHA-256 digest and matching local artwork location and size.
The converter streams the prepared file to compute its digest before publishing
the index and again before reuse. Older indexes without a digest and files
with same-size corruption trigger a fresh conversion. JPEGs
are shared by artwork ID under `covers/` and verified against SHA-256
sidecars. Invalid entries rebuild; unexpected directory symlinks fail
closed. Interrupted jobs can leave unindexed files, which are ignored.

## Tests

From `audio/`, run `blood check`, `blood lint`, and `blood test`.
Run `audio/test.sh` after building (`jq` and `/usr/bin/python3` for tests only).
`fixtures/` contains synthetic silence in each input format and a black
JPEG. Tests use the bundled executables, check tags,
cover attachment, compressed audio hashes for passthrough, conversion,
omitted artwork, minimal PATH, invalid input and blocked HTTP playlist
references. An isolated mock `plex` exercises reuse, interrupted
downloads, malformed media, and damaged or redirected cache entries.
The mock broker exercises real stdin/stderr pipes without a Plex session.
The script removes temporary copies and generated output on exit.
