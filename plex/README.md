# Plex helper for macOS

Run `plex/build.sh` from the project root with `blood` on `PATH` and the
Xcode command line tools installed. The script builds the `plexcatalog` Blood
package as a static library, generates its C header under `plex/.blood/`, and
links it into `plex/plex`. The resulting executable runs without a separate
Blood installation. The deployment target is macOS 26.0 on Apple silicon.

`src/auth.blood` handles browser authorization, profile selection and library
discovery. `src/transport.blood` binds to macOS URLSession for HTTPS.
`src/race.blood` coordinates concurrent endpoint attempts and deadlines.
`src/browse.blood` handles on-demand metadata and selected groups.
`src/routes.blood` orders validated endpoints, budgets alternate page requests,
and decides when to retry or fall back to original artwork. Foundation keeps
the URLs and credentials, runs concurrent transfers and enforces deadlines.
`src/catalog.blood` provides shared paging and track mapping. Its legacy
catalog path indexes albums, maps and
deduplicates tracks, joins playlist members against selected tracks, and
encodes catalog JSON. `main.m` owns the CLI, Foundation callbacks, Keychain,
browser launch, opaque ID codec, and media downloads and JPEG export. The
synchronous `plex_catalog` call receives only the section key. Its callbacks
return page bytes or scoped IDs. Credentials stay in the helper.

Provisioned desktop builds use `--broker`. Only Pocket has the private
application identifier entitlement. A background instance of Pocket verifies
its parent and the signed helper's code hash, then performs one Keychain
transaction over an inherited socket while the helper holds the generation
lock. Only the client ID, selected server and library scope are persisted.
No Plex login token or PIN is sent to the desktop UI. The mock desktop uses
`--broker-mock` and a disposable store.

The ad-hoc desktop build uses `--preview`, a separate Keychain service
(`org.plex-ipod-sync.plex.preview`) and its own generation lock. Its `signin`
command keeps a pending login in memory and commits only after successful
library selection. `worker` accepts `["scope"]` to identify the selected
library without returning server addresses or tokens. Test with `--preview-mock`.

## CLI

Commands returning data emit a single JSON value on stdout. Other successful
commands are silent on stdout. Diagnostics go to stderr; check the exit status
before parsing stdout. Pass opaque IDs as individual string arguments.

1. `plex/plex login` opens the Plex authorization page in the default browser,
   polls the strong PIN for up to five minutes, and returns
   `[{ "id": "42", "title": "Home", "protected": true }]`. Home discovery
   accepts XML and JSON. If no Home list is available, the helper can offer
   the signed-in account alone when Plex explicitly reports `home: false`
   and the account has no PIN, protection or managed-user restriction.
2. `plex/plex profile ID` reads **one newline-terminated line from stdin**:
   four PIN digits or a blank line. Terminal input is hidden. Returns
   `[{ "id": "...", "title": "Music — Server" }]` for music sections on
   reachable servers. Use `printf '\n' | plex/plex profile 42` for a profile
   without a PIN. Send protected PINs through a pipe, never as command arguments.
3. `plex/plex library ID` persists one of those sections. Start with `browse`
   below. No import is needed.
4. `plex/plex catalog` remains available for compatibility. It explicitly reads
   the entire selected library and profile's audio playlists:

   ```json
   {
     "tracks": [
       {"id":"...", "title":"Title", "artist":"Artist", "album":"Album", "albumId":"123",
        "albumArtist":"Artist", "genre":"Rock", "year":2020, "disc":1,
        "number":2, "duration":189000, "art":"..."}
     ],
     "playlists":[{"title":"Favorites", "art":"", "ids":["..."]}]
   }
   ```

   Duration is in milliseconds. Missing numbers are zero; missing text and
   artwork are empty strings. `albumId` is the album's `parentRatingKey` from
   the track, converted to a string, or `""` if missing. Use it to distinguish
   same-title albums **within this catalog**. It survives login changes while
   that album keeps its Plex key; different servers can reuse the same key.
   Genre is the first track or album genre. Artwork falls back to album and
   artist thumbnails when available.
   Playlist order and repetitions are preserved; items outside the section
   and playlists with no remaining tracks are omitted. Track identifiers
   combine the profile ID, server machine identifier, section key and track
   rating key. They survive reauthorization while those Plex keys remain stable.
   If album metadata, playlists or individual playlist items are denied or
   unavailable (HTTP 401/403/404/405), the helper warns on stderr and skips
   that enrichment or playlist. Failure to read the track list is fatal.
5. `plex/plex audio ID DEST` downloads the original single-part file from the
   first media version without transcoding. Full and ranged requests use
   `stripTags=0` because Plex counts ID3 tags in `Part.size` even when it
   omits them from the default MP3 response. Each download or playback gets
   its own `X-Plex-Session-Identifier`, shared by its retries and ranges.
   All requests retain the installation's `X-Plex-Client-Identifier`.
   This lets Plex distinguish concurrent sessions on one device.
   After an interrupted response,
   Pocket retries the same origin with a full GET and then `bytes=0-`,
   pausing 150 ms and 350 ms respectively. If that stream also drops,
   Pocket requests sequential 128 KiB ranges, halving the window on failure
   down to 16 KiB and doubling it after four successes up to 2 MiB.
   Each 206 must match the requested interval, byte count and consistent
   total, including Plex's Part size when available. Pocket compares ETags
   and Last-Modified values across segments and sends If-Range with a strong
   ETag or modification date when available. Without validators a same-size
   change cannot be detected. A complete 200 replaces any staged prefix.

   The preferred download gets five seconds to start; a silent preferred
   route gets one open-range retry. Silent alternates get one two-second
   probe each within an eight-second search window. Once bytes arrive,
   progress resets a 15-second idle timer. The track lookup and all attempts
   share a 240-second budget. Each attempt stages its own file. Only the
   waiting thread can assemble and atomically install a complete file,
   so late completions cannot overwrite a replacement. Local save failures are
   reported separately. `plex/plex cover ART DEST` writes
   a JPEG up to 2048 pixels on the longest side for sync.
   `plex/plex thumbnail ART DEST` requests a 400 × 400 bounding box from
   Plex's photo transcoder for display. It accepts the same scoped artwork
   IDs as `cover`, with only validated server-relative paths. Skip empty art strings.
   A small upright JPEG passes through unchanged. Other images are scaled
   and converted locally. Unsupported resize responses (including HTTP 404
   or an undecodable image) fall back to the original within the same budget.
   Permission errors stop the command. Thumbnails allow 10 seconds for a
   slot and 10 seconds of network time, with a 16 MiB limit per response.
   Supply a file path in an existing directory. Successful writes can replace
   existing files.
6. `plex/plex logout` deletes the local Keychain item. This does not revoke
   browser sessions or authorizations at Plex.

## Persistent worker

After selecting a library, launch **one** `plex/plex worker` per app session.
It starts silently and runs up to ten requests concurrently. Two slots serve
`resource` and `stream`, six serve `audio`, `cover`, `thumbnail` and `listen`,
and two serve the remaining commands, including browsing. Idle slots stay
reserved so copies cannot occupy the slots for browsing or streaming.
Temporary `listen` downloads take priority over queued file transfers.
Each worker process independently reads Keychain once, on the first accepted read. Keep
that process alive and multiplex requests through it. Continue using the
ordinary CLI for login, profile, library, logout and catalog.

The ordinary worker disables login keychain prompts. A reply with `needsApproval:true`
means the user must explicitly authorize access. Only after that user action,
replace the worker with `plex worker --authorize`, send `{"id":1,"args":["authorize"]}`
as its first request, and keep using that worker after success (`data:null`).
Failures are remembered for the worker lifetime to avoid repeated prompts.

Send one UTF-8 JSON object per line to stdin. Use a unique nonnegative integer
`id` per outstanding request. `args` contains the CLI command followed by its
arguments, all strings. Supported commands are `scope`, `browse`,
`members`, `thumbnail`, `cover`, `resource`, `stream`, `listen` and `audio`, plus the
worker-only commands `playlistTargets`, `createPlaylist` and `appendPlaylist`.
Use a separate destination for each concurrent file transfer.

Failed network requests include a numeric `requestStatus` alongside `error`.
Positive values are HTTP statuses (200 indicates an incomplete response).
Zero means no reachable endpoint, −1 an oversized thumbnail, −2 interrupted
audio and −3 a local audio write failure. Other errors omit the field.

```json
{"id":1,"args":["browse","albums","","0","48",""]}
{"id":2,"args":["thumbnail","<opaque art ID>","/path/to/image.jpg"]}
{"cancel":1}
```

Drain stdout continuously. The worker flushes one line per event; replies
may arrive out of order. `data` is the usual browse object, members array or
`null` for a successful file write. Examples:

```json
{"id":2,"ok":true,"data":null}
{"id":1,"ok":false,"error":"Cancelled."}
{"id":3,"ok":true,"data":{"total":0,"nextOffset":0,"rows":[],"tracks":[]}}
```

`["resource", TRACK]` opens the desktop player's verified playback child.
The child probes the first two bytes and replies with `stream:"ready"`,
`ext` and the actual byte count `total`. The desktop sends
`{"read":41,"seq":1,"offset":0,"length":131072}` on the same private pipe,
where 41 is the job ID. Only one read can be outstanding. Each response
has `stream:"bytes"`, matching sequence, offset and length, and standard
Base64 `bytes`. Send `{"drop":41,"seq":1}` to abandon a read on seek, or
`{"cancel":41}` to retire the whole resource. Sequence numbers increase
across reads. A `fallback` event ends the job and allows temporary playback.

The child keeps the URL, playback identifier, authorization and validators.
It rejects redirects, changed validators and incorrect range responses.
Without validators, a same-length replacement may go undetected. Audio
reaches the desktop's AVPlayer through an opaque custom asset URL.

The legacy `["stream", TRACK]` command opens a playback child. AVPlayer requests ranges of the
validated original through a private resource loader. Each range uses the
existing HTTPS adapter, with the token confined to the helper. The first
two bytes establish the current length from Content-Range. Subsequent reads
are at most 128 KiB. Clock replies carry `stream:"clock"` and millisecond
`elapsed` and `total` fields in `data`. The desktop sends `control` with the
job ID, `play` (0 or 1) and `seek` (0 to leave position alone, otherwise
milliseconds plus one). `ended` advances the queue. `fallback` requests a
temporary original through `listen` for local playback. The separate `audio`
command retains the stricter Part.size check for transfers.

`["playlistTargets"]` reads the selected profile's paginated Plex audio playlist
directory. `data` is an array of `{"id":"…","title":"…","addedAt":1700000000}`
objects for static audio playlists, in Plex order. IDs use the same scope and
codec as playlist browse rows. Empty playlists and playlists with songs from
other libraries on the selected server can appear. `addedAt` is a recency
timestamp: the later of Plex's `updatedAt` and `addedAt`, in epoch seconds,
or zero when both are missing or invalid.

`["createPlaylist", TITLE, IDS_JSON]` creates one Plex audio playlist in the
selected profile, server and library. `IDS_JSON` is a JSON string containing
an array of opaque scoped track IDs. Before any write, the worker validates a
nonempty, non-whitespace title of at most 255 characters without control
characters, and a nonempty JSON array of at most 10,000 nonempty scoped IDs
(at most 2,048 bytes each, 4 MiB total JSON) with the selected scope and numeric
Plex rating keys. It verifies each distinct key with authenticated
`GET /library/metadata/<comma-separated keys>` requests on the selected
origin. The reads use batches of up to 50 keys and share a 15-second budget.
Every key must be returned as a track in the selected section, using
`librarySectionID` on the track or falling back to the container when the
track omits it. Any read failure or unverified track stops creation before
the POST. The playlist preserves the original order and duplicates. The POST
path is limited to 65,536 bytes.

One POST is sent only to the already selected server origin:
`/playlists?type=audio&smart=0&title=…&uri=…`, with `title` and the
`server://<machineIdentifier>/com.plexapp.plugins.library/library/metadata/<comma-separated rating keys>`
URI percent-encoded. Playlist writes never race, retry, fall back to another
endpoint, replay or follow redirects. Success is reported as
`{"created":true,"id":"…"}` only after a 2xx response confirms
`MediaContainer.Metadata[0]` has the requested title as a string, `type`
`playlist`, `playlistType` `audio`, a false `smart` flag, a `ratingKey`
expressed as a number or decimal string, and a `leafCount` equal to the
requested track count. A different count is an error
saying Plex created the playlist with a different track count and to check
Plex before trying again. The ID is scoped the same way as in `playlistTargets`.

Local validation errors omit `requestStatus`. Verification errors report the
read status and that no playlist was created. POST failures include the status: 401/403
report access denied, other 4xx responses report that the playlist was not
created, and 0, 408, redirects, 5xx responses and invalid 2xx responses report
an uncertain outcome that may have created the playlist, so check Plex rather
than retrying blindly.

`["appendPlaylist", PLAYLIST, SONG]` appends one scoped song to one scoped
playlist in the selected profile. On the selected HTTPS origin, the worker
verifies the target with `GET /playlists/<key>` (matching static audio playlist
with a valid numeric `leafCount`)
and verifies the song's library membership with `GET /library/metadata/<key>`.
The preflight reads share a 15-second budget. It then sends one
`PUT /playlists/<key>/items?uri=…` with a percent-encoded URI in the same format
as creation, containing just that song's key. `data` is `{"added":true}` after
a 2xx reply confirms the same static audio playlist and reports a `leafCount`
exactly one higher than the preflight count. Plex can skip inaccessible items
while returning a 2xx reply. The preflight checks
membership in the selected library; it permits adding a song already present
in the target playlist. There are no automatic write retries or alternate
origins. If a playlist write may have been sent and the response cannot confirm
it, including after cancellation or a session change, check Plex before trying
again.

Cancellation is best effort. It can race a completed request or file write.
It produces no separate acknowledgement; unknown IDs are ignored. Requests
above the limit of 256 outstanding jobs are rejected. Malformed requests
without a valid ID return an error with `id:null`. EOF stops streams, drains pending requests
and exits. Cancel unwanted work before closing stdin.

`worker.inc` launches a short-lived copy of the helper with `NSTask` to
isolate CLI errors and Blood's process-global callbacks. Before sending the
selected library snapshot, the parent checks the child's code-signing hash
against its own. Only the private child stdin pipe carries credentials. The
child performs no Keychain operations. It reports the winning endpoint by
index to the parent, which updates its preference in memory only. The index
is omitted from app replies.

The worker checks the session generation before dispatch, in the child and
before accepting successful results. Stop and replace it when switching
accounts, profiles or libraries, or logging out. A stale worker rejects
requests; it never reloads credentials. An already-started transfer may
still finish writing its file, so discard obsolete results on the client.

## On-demand metadata

`plex/plex browse KIND PARENT OFFSET LIMIT QUERY` requests one metadata
page. All five arguments are required. Use `''` for an empty parent or query.
`OFFSET` is zero-based, `LIMIT` is 1–1000. For example:

```sh
plex/plex browse artists '' 0 50 ''
plex/plex browse artist "$artist_id" 0 50 ''
plex/plex browse album "$album_id" 0 50 ''
plex/plex browse songs '' 0 50 'title fragment'
```

| KIND | PARENT | Result |
| --- | --- | --- |
| `artists`, `albums`, `playlists`, `genres` | empty | rows of the corresponding singular kind |
| `artist` | artist row ID | album rows |
| `songs` | empty | tracks |
| `songAlbum`, `songArtist` | track ID | one album or artist row |
| `album`, `playlist`, `genre` | matching row ID | tracks in Plex order |

```json
{"total":1,"nextOffset":1,"rows":[{"id":"…","kind":"album","title":"Record","subtitle":"Band","art":"…","albumId":"123","count":9,"slot":0}],"tracks":[]}
```

Use the opaque `id` for navigation. Parents must match the kind, profile,
server and library. `albumId` is the raw Plex album key on album rows and
`""` elsewhere; compare it to `Track.albumId` for selections. `count` is
Plex's `leafCount`, or zero if unknown. Track objects follow the catalog
schema above. Metadata comes from the requested page only, so fields available
only through a separate album lookup can be empty. No media is fetched.

`["browse","songAlbum",TRACK,"0","1",""]` and the equivalent `songArtist`
request require offset 0, limit 1 and an empty query. The helper reads
`/library/metadata/<track key>` and verifies the track key, type and selected
section before using `parentRatingKey` or `grandparentRatingKey`. The artist
is Plex's album artist, even when a song has a different credited performer.
The row uses the corresponding title and thumbnail, plus the artist subtitle
and parent year for albums. `count` is unknown (zero), `slot` is zero, and
`total` and `nextOffset` are both 1.

An empty metadata list or a missing or invalid group key or title returns
`Song group unavailable.` Clients can then filter Albums or Artists by title.
Scope errors, conflicting track metadata and network failures remain separate
errors. These lookups are unavailable through `members`.

Use `nextOffset` for the next request and stop when `nextOffset >= total`.
`total` counts Plex source items before filtering. Each group row carries its
zero-based absolute source `slot`. A filtered row can leave a gap; preserve
the returned slots when merging pages, including short server responses.
Playlist items must have
evidence of membership in the selected section; mixed playlists may have
empty pages. Repeated tracks are retained. If Plex returns a full directory
without paging, the helper slices it locally. For section searches (`artists`,
`albums`, `songs`, `genre`) and `playlists`, `QUERY` is sent as a percent-encoded
`title` filter. For `genres`, a nonempty `QUERY` stays local. Each request scans
the complete genre directory for case-insensitive title substrings. In this
case `total`, `slot`, `OFFSET` and `nextOffset` refer to valid matches in Plex
order. Other endpoints ignore `QUERY`.

`plex/plex members KIND PARENT` explicitly loads the selected `artist`,
`album`, `playlist` or `genre`, in pages of 500. Stdout is a JSON array of
full Track objects, including for artist selections. The command uses the
artist's `allLeaves` endpoint directly and never expands unrelated groups.

Each `browse` or `members` page has a shared 10-second network deadline
across the selected server's HTTPS addresses. The preferred address gets
an 800 ms head start. If no response has started, one alternate can run
alongside it. A retryable failure with no other request in flight advances
immediately. The first successful transfer wins; the helper cancels outstanding
tasks and remembers the winning address. HTTP 401/403 stops the page.
Artwork, audio and full catalog transfers never race duplicate requests.

## Progress protocol

Set `POCKET_PROGRESS=1` to receive flushed UTF-8 stderr lines of the form
`POCKET_PROGRESS:<display text>\n`. There is no space after the colon.
Drain stderr concurrently with stdout and treat other lines as diagnostics.
Messages contain fixed labels and aggregate counts only. Examples:

```text
POCKET_PROGRESS:Checking music servers (2 of 4)…
POCKET_PROGRESS:Loading songs…
POCKET_PROGRESS:Loading selected songs (500 of 1001)…
```

Progress is optional. Completion is signaled by the exit status and the
normal JSON result on stdout.

## Credentials and connectivity

The login Keychain item `org.plex-ipod-sync.plex` holds the initial account
credential only until a successful profile switch or logout. The switch clears
it **before** server discovery. The switched profile's cloud token is used in
memory; only the server credentials Plex grants that profile are saved.
Choosing a library discards other server credentials. Selecting an administrator
profile gives the helper that profile's server access.

Discovery checks up to six servers concurrently, trying one local HTTPS,
one direct remote HTTPS and one relay address before additional interfaces.
For older saved sessions with long lists, Pocket tries the last address
immediately after the preferred one, since external routes often appear last.
The picker retains Plex's server and
section order. Network budgets are 4 seconds per endpoint, 10 seconds per
server, and 18 seconds across server probes. Slow or unavailable servers
can be skipped with a diagnostic. Cloud requests have separate 15-second
deadlines. Discovery saves the server's advertised HTTPS endpoints.
For saved lookups, Pocket prefers IPv4 literals and Plex Direct names
matching an active local subnet. Without a match it keeps the previous
winner first. Other private IPv4 addresses follow unclassified routes.
If track metadata succeeds on the local subnet, that audio download stays
on the same HTTPS origin. A fresh lookup can select a new route. On connection
failure, HTTP 408 or a 5xx response, the helper tries alternate addresses for
the same server and remembers a working address. It rejects redirects and
uses an ephemeral session with normal TLS certificate checks. Servers with
no working secure endpoint are skipped with a warning. Repeat login → profile
→ library to change selection, refresh credentials, discover new addresses
or populate alternatives for a session saved by an older version.

### Diagnosing a delay on macOS

Time process launch, the first `Loading …` line and completion separately.
The first line follows session locking and Keychain access and precedes the
first page request. Page deadlines exclude startup, session persistence,
mapping and output. A parent process should also bound the overall command.

Compare launches from the app and Terminal separately. macOS can attribute
local network access to the responsible app. Check **System Settings →
Privacy & Security → Local Network** for the GUI app and verify its signing
identity and `NSLocalNetworkUsageDescription` after rebuilding. A successful
Terminal launch alone cannot establish the GUI app's permission state.
An available network path doesn't establish DNS, TCP or TLS success.
Compare resolver, connection and TLS timings for the two launches, including
any per-app VPN or network filters. Keep URLs, credentials and media details
out of diagnostics. `NSURLErrorCancelled` (-999) at a helper deadline is
consistent with local cancellation; it doesn't identify what delayed the request.

## Concurrent commands

Session locks in `~/Library/Application Support/PlexIPodSync/` protect short
Keychain operations. Playlist writes hold a shared lock during preflight and
the write to keep the selected session stable. Other network requests, browser
authorization, PIN input and image conversion run without a session lock.
Covers and thumbnails share
four slots across processes. Queued artwork waits before reading credentials. Audio,
catalog and account commands use no cover slots. Use separate destination
files for simultaneous transfers.

Already started reads can finish with their session snapshot after logout.
Logout invalidates pending session writes, so a delayed login, discovery or
endpoint update cannot restore the previous session. If competing commands
change the session, retry the rejected selection using the current session.

## Offline tests

Run `blood test` inside `plex/` for the mapping and playlist unit tests.
From the project root, run `python3 plex/test.py` for the CLI suite.
This compiles a separate `plex/plex-mock` with the same Blood code and a
fixture transport and temporary fake credential store. It exercises the CLI
across processes, including bad PINs, profile credential removal, server
fallback, bounded discovery, progress, all browse kinds, group membership,
persistent selection, pagination, permission errors, album IDs,
artwork fallback, identifier scope, media output, JPEG conversion and logout.
It checks a slow preferred server, a fast alternate, a shared page deadline
across stalled addresses, thumbnail sizing, JPEG passthrough and response limits.
Worker tests count mock credential reads and cover repeated requests,
concurrent jobs, queued and running cancellation, error recovery, in-memory
endpoint preferences and logout invalidation.
It stalls transfers in a batch of 48 covers to check playback and catalog
access, then checks logout during pending login and media requests.
It never opens a browser, contacts Plex or touches Keychain. Browser authorization, actual Keychain
permissions and live server compatibility require separate integration testing.
