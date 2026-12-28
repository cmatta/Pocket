# Pocket effect boundaries · Blood 0.0.22

Run `python3 tests/effects.py` to check the five packages and compare these
signatures with `blood show --sig`. Eight deliberately invalid callers must be
rejected: collection and device writes without filesystem authority, an
undeclared save error, worker startup without process authority, and calls
without the required playback or Plex services. One probe checks that the
Plex catalog service alone cannot create a playlist. Another adds
standard error output to the UI entry point. Even though it provides
`std.sys.Host`, its package ceiling excludes `.Stdio`. These checks only compile
the callers. After an intentional change, regenerate with
`python3 tests/effects.py --write` and review the diff before committing.

`needs` lists the services a caller must supply. `fails` lists errors that can
escape the function. `provide` supplies services at a root, such as `main`
or a test. For example, the collection tests supply `std.sys.MemFs` in place
of the live filesystem. Rendering and navigation can update state and queue
requests without having permission to start processes themselves.

Follow a request from [session.blood](../ui/src/session.blood) to
[connection.blood](../ui/src/connection.blood): `request` queues a typed
`WorkerRequest`. The adapter converts it into arguments and derives media
paths from a scratch directory and serial number. `connect_worker` needs
`std.sys.Process` to spawn the worker. `send_pending` can write to an
existing pipe through its `Connection` argument. A signature with no
`needs` clause can still use capabilities passed as values.

Each `caps` list limits standard host services in that package. It does
not sandbox foreign code. For example, Plex uses native URLSession and
Keychain bindings even with `caps: []`. The isolated UI test executable
adds `.Stdio` for progress reporting.

These are selected boundaries. A service can expose several operations.
The compiler checks authority and error propagation across Blood calls.
Native implementations, process arguments, remote input, and the correctness
of a sync plan still require validation and integration tests.

## Shared core

`caps: [.Fs]`

```blood
fn pocket.toggle(lib: Library, mut chosen: Chosen, tracks: Vec<u64>)
fn pocket.screen(s: State) -> Screen
fn pocket.accept_page(mut s: State, move p: Browse)
fn pocket.grid_target(top: f64, stride: f64, columns: u64, total: u64, y: f64, height: f64, unavailable: [u64], pending: u64) -> u64
fn pocket.advance(mut s: State, action: str) -> bool
fn pocket.save(mut s: State) needs { Mac }
fn pocket.preview(s: State, data: str) needs { Mac } fails { std.json.Bad }
fn pocket.handle(mut s: State, kind: view str, data: view str) needs { Mac } fails { std.json.Bad }
```

## ui

`caps: [.Fs, .Process, .Env, .Clock, .Scheduler]`

```blood
fn pocket.desktop_draw(d: Desktop, mut v: ui.View<UiMsg>)
fn pocket.desktop_action(mut d:Desktop,action:str,arg:str)
fn pocket.rename_action(mut d:Desktop,action:str,arg:str) -> bool
fn pocket.song_navigate(mut d:Desktop,action:str,arg:str)
fn pocket.search_action(mut d:Desktop,action:str,arg:str) -> bool
fn pocket.search_tick(mut d:Desktop,now:u64) -> bool
fn pocket.search_reply(mut d:Desktop,id:u64,line:str) -> bool
fn pocket.remote_action(mut d:Desktop, action:str, arg:str)
fn pocket.remote_viewport(mut d:Desktop,width:f32,height:f32)
fn pocket.request(mut d:Desktop, move command:WorkerRequest) -> u64
fn pocket.worker_args(move command:WorkerRequest,scratch:str) -> Vec<str>
fn pocket.playlist_input(mut d:Desktop,width:f32,height:f32) -> bool needs { PlaylistInput }
fn pocket.playlist_drag(mut d:Desktop,i:u64,ev:ui.DragEvent,width:f32,height:f32)
fn pocket.playlist_target_add(mut d:Desktop,id:str,track:u64)
fn pocket.playlist_submit(mut d:Desktop, move title:str)
fn pocket.playlist_save_reply(mut d:Desktop,id:u64,line:str) -> bool
fn pocket.playlist_sync_toggle(mut d:Desktop)
fn pocket.playlist_plan(mut p:PodState)
fn pocket.pod_collection(mut pod:PodState,previous:Desktop)
fn pocket.send_pending(mut d:Desktop,mut link:Connection)
fn pocket.connect_worker(path: str, authorize: bool) -> Connection needs { std.sys.Process } fails { std.sys.IoError }
fn pocket.signin_step(mut d:Desktop, mut task:Option<std.sys.IoChild>, helper:str) -> bool needs { std.sys.Process }
fn pocket.save_collection(d:Desktop,home:str) needs { std.sys.Fs } fails { std.sys.IoError }
fn pocket.restore_collection(mut s:State,home:str,scope:str) needs { std.sys.Fs } fails { std.sys.IoError,std.json.Bad,std.Malformed }
fn pocket.close_ready(mut d:Desktop,home:str) -> bool needs { std.sys.Fs }
fn pocket.pixel_average(rgba:[u8]) -> ui.Color
fn pocket.read_pixels(path: str) -> Option<CoverPixels> needs { CoverIO }
fn pocket.cover_step(mut d:Desktop,mut host:ui.Window,width:f32,height:f32) needs {ui.WindowHost,CoverIO,std.sys.Fs}
fn pocket.resource_reply(line:str,job:u64) -> ResourceReply
fn pocket.resource_pump(mut s:ResourceSession,mut pending:Vec<Outgoing>) -> bool needs { AssetLoader }
fn pocket.playback_tick(mut d: Desktop, tick: DeckTick) -> bool needs { DeckAudio,AssetLoader }
fn pocket.playback_step(mut d: Desktop) -> bool needs { DeckAudio,AssetLoader,std.sys.Fs }
fn pocket.plex_playback_step(mut d:Desktop,mut watch:ResourceWatch,now:u64) -> bool needs { DeckAudio,AssetLoader,std.sys.Fs }
fn pocket.now_action(mut d:Desktop,request:u64,command:u64,position:u64) -> bool
fn pocket.now_input(mut d:Desktop,s:NowSnapshot) -> bool needs { NowPlaying }
fn pocket.now_publish(d:Desktop,mut s:NowSnapshot) needs { NowPlaying }
fn pocket.start_decoder(helper:str,path:str) -> std.sys.IoChild needs { std.sys.Process } fails { std.sys.IoError }
fn pocket.decoder_step(mut d:Desktop,mut task:Option<std.sys.IoChild>,helper:str) -> bool needs { std.sys.Process }
fn pocket.device_notice(line:str) -> DeviceNotice
fn pocket.watch_devices(helper:str) -> Option<Connection> needs { std.sys.Process }
fn pocket.pod_install(mut d:Desktop,line:str,chosen:Chosen) -> bool
fn pocket.pod_review(mut d:Desktop)
fn pocket.pod_action(mut d:Desktop,action:str,arg:str)
fn pocket.pod_start(d:Desktop,helper:str,job:PodJob,uid:str,path:str) -> Connection needs { std.sys.Process,std.sys.Fs } fails { std.sys.IoError }
fn pocket.pod_step(mut d:Desktop,mut task:Option<Connection>,helper:str,now:u64,chosen:Chosen) -> bool needs { std.sys.Process,std.sys.Fs }
fn pocket.preload_step(mut d:Desktop,mut warm:Option<Desktop>,mut task:Option<Connection>,helper:str,now:u64) -> bool needs { std.sys.Process,std.sys.Fs }
fn pocket.prepare_additions(mut d:Desktop,mut task:PrepJobs,helper:str,now:u64, mut plex:Desktop,mut worker:Connection,home:str) -> bool needs { std.sys.Process,std.sys.Fs } fails { PrepError }
fn pocket.stage_batch(p:PodState) -> StageBatch
fn pocket.stage_step(mut d:Desktop,mut task:Option<Connection>,helper:str,now:u64) -> bool needs { std.sys.Fs,std.sys.Process } fails { PrepError }
fn pocket.stage_drained(mut task:Option<Connection>) -> bool needs { std.sys.Process }
fn pocket.copy_step(mut reader:Desktop,mut plex:Desktop,mut link:Option<Connection>,mut jobs:PrepJobs,mut task:Option<Connection>, helper:str,now:u64,home:str) -> bool needs { std.sys.Process,std.sys.Fs }
fn pocket.background_step(mut plex:Desktop,mut background:Option<Desktop>,mut link:Option<Connection>, mut jobs:PrepJobs,mut task:Option<Connection>,helper:str,now:u64,home:str) -> bool needs { std.sys.Process,std.sys.Fs }
fn pocket.checkpoint_copy(mut reader:Desktop,scope:str,home:str,mut link:Option<Connection>,mut jobs:PrepJobs) -> bool needs { std.sys.Process,std.sys.Fs }
fn pocket.pause_copy(d:Desktop,home:str,scope:str) needs { std.sys.Fs } fails { std.sys.IoError }
fn pocket.restore_copy(mut reader:Desktop,plex:Desktop,dir:str,key:str) -> bool needs { std.sys.Fs } fails { std.sys.IoError,std.json.Bad,std.Malformed }
fn pocket.prepare_desktop(broker:bool) -> Launch needs { std.sys.Env, std.sys.Fs, std.sys.Process, std.os.Libc } fails { std.sys.IoError, std.os.Errno }
pub fn pocket_live_resize(target:u64, event:ui.engine.HostEvent, id:u64) -> u64 needs { ui.WindowHost, DeckAudio }
fn pocket.poll_desktop(move frame:ResizeFrame, wait:u64, mut events:[ui.engine.HostEvent]) -> (ResizeFrame,bool) needs { ui.WindowHost, ResizeCallback }
fn pocket.run_desktop(config:Launch) -> u8 needs { ui.WindowHost, std.sys.Process, std.sys.Fs, std.sys.Clock, CoverIO, DeckAudio, AssetLoader, NowPlaying, AppMenu, PlaylistInput, ResizeCallback, AirPlay, std.tasks.Tasks, AudioFile }
```

## plex

`caps: []`

```blood
fn plexcatalog.open_account() -> i32 needs { Account, Plex } fails { std.json.Bad }
fn plexcatalog.switch_profile(s: Selection) -> i32 needs { Account, Plex } fails { std.json.Bad }
fn plexcatalog.page_request(handle: u64, count: u64) needs { Routes, Plex }
fn plexcatalog.image_url(url: std.ffi.Ptr<()>) -> bool needs { URLSession }
fn plexcatalog.fetch_page(path: str, start: u64, limit: u64, optional: bool) -> Option<Page> needs { Plex } fails { std.json.Bad }
fn plexcatalog.song_group(r: Request) -> Browse needs { Plex } fails { std.json.Bad, InvalidPage, MissingSongGroup }
fn plexcatalog.create(req: PlaylistCreate) -> i32 needs { PlexPlaylist, Plex }
```

## audio

`caps: [.Fs, .Process, .Env, .Stdio]`

```blood
fn trackaudio.audio_digest(path: str, expected: u64) -> str needs { std.sys.Fs } fails { std.sys.IoError, Failure }
fn trackaudio.cached(folder: str, art: str) -> str needs { std.sys.Fs }
fn trackaudio.cover(base: str, id: str) -> Cover needs { std.sys.Fs, std.sys.Process, std.sys.Stdio, std.sys.Env } fails { std.sys.IoError, Failure }
fn trackaudio.run(cmd: std.sys.Command) -> str needs { std.sys.Process } fails { std.sys.IoError, Failure }
fn trackaudio.convert() needs { std.sys.Env, std.sys.Fs, std.sys.Process, std.sys.Stdio } fails { Failure, std.sys.IoError, std.json.Bad, std.Malformed }
```

## device

`caps: [.Fs, .Process, .Env, .Stdio, .Scheduler]`

```blood
fn ipodsync.validate(rows: Vec<Row>) -> Set<str> fails { Failure }
fn ipodsync.validate_playlists(device: Device, edits: Vec<PlaylistEdit>, added: Set<str>) fails { Failure }
fn ipodsync.playlist_writes(device: Device, edits: Vec<PlaylistEdit>, rows: Vec<Row>) -> Vec<PlaylistWrite> fails { Failure }
fn ipodsync.verify_edits(device: Device, edits: Vec<PlaylistEdit>, writes: Vec<PlaylistWrite>, owners: Map<str,Owner>, staged: Vec<Playlist>) fails { Failure }
fn ipodsync.database_hash(path: str) -> str needs { std.sys.Fs } fails { Failure, std.sys.IoError }
fn ipodsync.identity(mount: str) -> str needs { Mac, std.sys.Fs } fails { Failure, std.sys.IoError }
fn ipodsync.video_model(mount: str) -> str needs { Mac }
fn ipodsync.stage_file(src: str, dst: str) -> u64 needs { std.sys.Fs } fails { Failure, std.sys.IoError }
fn ipodsync.stage_audio(row: Row, dst: str) needs { std.sys.Fs } fails { Failure, std.sys.IoError }
fn ipodsync.stage_batch(pending: str, plan: StreamPlan, move batch: Batch, mut ready: Map<str,Row>) needs { Mac, std.sys.Fs, std.tasks.Tasks } fails { Failure, std.sys.IoError }
fn ipodsync.receive(mount: str, device: Device, plan: StreamPlan) -> Vec<Row> needs { Mac, std.sys.Fs, std.sys.Stdio, std.tasks.Tasks } fails { Failure, std.sys.IoError, std.Malformed, std.json.Bad }
fn ipodsync.discard_stream(root: str, pending: str) needs { Mac, std.sys.Fs } fails { Failure, std.sys.IoError, std.Malformed }
fn ipodsync.recover(root: str) needs { Mac, std.sys.Fs, std.sys.Process } fails { Failure, std.sys.IoError, std.Malformed, std.json.Bad }
fn ipodsync.publish(root: str, plan: Journal) needs { Mac, std.sys.Fs, std.sys.Stdio } fails { Failure, std.sys.IoError, std.Malformed }
fn ipodsync.sync(mount: str, device: Device, index: Map<str,Owner>, move rows: Vec<Row>, mode: SyncMode, selected: Set<str>, name: str, token: str, streamed: bool, edits: Vec<PlaylistEdit>) needs { Mac, std.sys.Fs, std.sys.Process, std.sys.Stdio, std.tasks.Tasks } fails { Failure, std.sys.IoError, std.Malformed, std.json.Bad }
```
