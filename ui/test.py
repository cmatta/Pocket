"""Exercise the Blood desktop offscreen unless POCKET_VISIBLE_TESTS=1."""
import base64
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import urllib.parse
import wave

root = Path(__file__).resolve().parents[1]
fixtures = runpy.run_path(str(root / "plex/test.py"))


def media(path):
    return {"base64": base64.b64encode((root / "audio/fixtures" / path).read_bytes()).decode()}


def routes(sample="silence.flac"):
    table = fixtures["routes"].copy()
    server = fixtures["server"]
    album = dict(type="album", ratingKey=10, title="Record", parentTitle="Band", thumb=fixtures["art"],
                 originallyAvailableAt="2022-03-07", copyright="℗ 2022 Test", year=2022)
    for path, limit, rows in (
        ("/library/sections/7/all?type=9", 48, [album]),
        ("/library/sections/7/all?type=8&title=Test", 48, [dict(type="artist", ratingKey=8, title="Test Artist")]),
        ("/library/sections/7/all?type=9&title=Test", 48, [dict(album, title="Test Record")]),
        ("/library/sections/7/all?type=10&title=Test", 100, [fixtures["track"]]),
        ("/playlists?playlistType=audio&title=Test", 48, [dict(playlistType="audio", ratingKey=6, title="Test Mix")]),
        ("/library/sections/7/genre?type=10", 500, [dict(key=9, title="Test Genre"), dict(key=5, title="Other")]),
        ("/library/metadata/10/children", 100, [fixtures["track"]]),
        ("/library/metadata/8/children", 48, [album]),
    ):
        sep = "&" if "?" in path else "?"
        url = f"{server}{path}{sep}X-Plex-Container-Start=0&X-Plex-Container-Size={limit}"
        table[f"GET {url} access"] = dict(MediaContainer=dict(Metadata=rows, totalSize=len(rows), offset=0))
    part = fixtures["part"].replace(".flac", Path(sample).suffix)
    row = dict(fixtures["track"], grandparentRatingKey="8", librarySectionID="7",
               Media=[dict(Part=[dict(key=part)])])
    table[f"GET {server}/library/metadata/12 access"] = dict(MediaContainer=dict(Metadata=[row]))
    title = "Morning & Evening"
    table.update(fixtures["playlist_routes"](title, ["12"], fixtures["playlist_metadata"](title, 1)))
    target = fixtures["playlist_metadata"]("Road Trip", 3, "6")
    table[fixtures["playlist_route"]] = target
    table[f"GET {server}/playlists/6 access"] = target
    uri = "server://machine/com.plexapp.plugins.library/library/metadata/12"
    table[f"PUT {server}/playlists/6/items?uri={urllib.parse.quote(uri, safe='')} access"] = (
        fixtures["playlist_metadata"]("Road Trip", 4, "6"))
    table[f"GET {server}{part} access"] = media(sample)
    table[f"GET {server}{part}?stripTags=0 access"] = table[f"GET {server}{part} access"]
    table[f"GET {server}{fixtures['art']} access"] = media("art.jpg")
    table[f"GET {server}/photo/:/transcode?width=400&height=400&minSize=0&upscale=0"
          "&url=%2Flibrary%2Fmetadata%2F9%2Fthumb%2F123 access"] = media("art.jpg")
    return table


with tempfile.TemporaryDirectory() as folder:
    tmp = Path(folder)
    env = dict(os.environ, MOCK_DIR=folder, MOCK_COUNT_LOADS="1", HOME=folder, TMPDIR=folder)
    # Drive multiple 128 KiB resource reads, including a seek near EOF.
    table = routes("silence.wav")
    pcm = io.BytesIO()
    with wave.open(pcm, "wb") as wav:
        wav.setparams((2, 2, 44100, 0, "NONE", ""))
        wav.writeframes(bytes(44100 * 4 * 4))
    part = fixtures["part"].replace(".flac", ".wav")
    for suffix in ("", "?stripTags=0"):
        table[f"GET {fixtures['server']}{part}{suffix} access"] = dict(
            base64=base64.b64encode(pcm.getvalue()).decode())
    (tmp / "routes").write_text(json.dumps(table))
    shutil.copytree(root / "plex", tmp / "plex", ignore=shutil.ignore_patterns(".blood", "plex", "plex-mock"))
    # Exceed the old three-retry ceiling after restoring two stalled songs.
    # The fifth request must succeed without another UI action.
    mock = tmp / "plex/main.m"
    signature = "static void audio(NSString *key, NSString *dest) {"
    assert mock.read_text().count(signature) == 1
    mock.write_text(mock.read_text().replace(signature, signature + """
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    if (env[@"DENIED_COPY"] && [dest.lastPathComponent isEqual:@"audio-0"]) requestFailed(403);
    if (env[@"RESUME_COPY"] && [dest.lastPathComponent isEqual:@"audio-0"]) {
        NSString *marker = [env[@"MOCK_DIR"] stringByAppendingPathComponent:@"audio-failures"];
        NSData *previous = [NSData dataWithContentsOfFile:marker];
        if (previous.length < 4) {
            [[NSMutableData dataWithLength:previous.length+1] writeToFile:marker atomically:YES];
            requestFailed(-2);
        }
    }
"""))
    subprocess.run(["sh", "build.sh", "--broker-mock"], cwd=tmp / "plex", check=True)
    package = tmp / "desktop"
    shutil.copytree(root / "ui/src", package / "src")
    adapter = package / "src/Keychain.m"
    adapter.write_text("#define POCKET_KEYCHAIN_TEST 1\n" + adapter.read_text())
    # Exercise the full media adapter without taking over system media keys
    # or publishing the simulated library to a real Now Playing center.
    now = package / "src/NowPlaying.m"
    now.rename(now.with_name("NowPlaying.inc"))
    fake = (root / "tests/now_playing.m").read_text()
    assert fake.count('#include "NowPlaying.m"') == 1
    now.write_text("#define POCKET_TEST_DESKTOP 1\n" + fake.replace('"NowPlaying.m"', '"NowPlaying.inc"'))
    for source in (root / "src").glob("*.blood"):
        if not source.name.endswith("_tests.blood"):
            shutil.copy(source, package / "src")
    for name in ("package.blood", "package.lock"):
        shutil.copy(root / "ui" / name, package)
    # Link test-only automation into the isolated executable, never into Pocket.
    manifest = package / "package.blood"
    caps = manifest.read_text()
    assert caps.count("caps: [") == 1
    manifest.write_text(caps.replace("caps: [", "caps: [.Stdio, "))
    shell = package / "src/shell.blood"
    source = shell.read_text()
    assert source.count("AssetLoader, NowPlaying,") == 3
    source = source.replace("AssetLoader, NowPlaying,", "AssetLoader, NowPlaying, TestRemote,")
    if os.environ.get("POCKET_VISIBLE_TESTS") != "1":
        # Keep the normal event loop and mock devices, without activating a window.
        mode = ".Standard { min_w_pt:900.0,min_h_pt:560.0 }"
        assert source.count(mode) == 1
        source = source.replace(mode, ".Headless {}")
        # Dispatch AVFoundation events normally handled by the AppKit loop.
        (package / "src/deck_loop_tests.blood").rename(package / "src/deck_loop.blood")
        source = source.replace("ResizeCallback, AirPlay", "ResizeCallback, AirPlay, DeckTestLoop")
    assert source.count("needs { ui.WindowHost, std.sys.Process,") == 2
    source = source.replace("needs { ui.WindowHost, std.sys.Process,",
                            "needs { std.sys.Env, std.sys.Stdio, ui.WindowHost, std.sys.Process,")
    if os.environ.get("POCKET_VISIBLE_TESTS") != "1":
        source = source.replace("let quit = false", """DeckTestLoop.run_until(
            DeckTestLoop.main_loop(DeckTestLoop.loops()),DeckTestLoop.after(DeckTestLoop.dates(),0.001))
        let quit = false""")
    for before, after in (
        ("let audio_driver = AudioDriver {}", "let audio_driver = AudioDriver {}\n    let stage = 0u64"),
        ("if !alive {", """let pause_test = std.sys.Env.var_non_empty("PAUSE_COPY").is_some() &&
            stage == 5 && background is .Some(copy) && pod_preparing(copy.pod) &&
            copy.pod.prep.staged+2 == copy.pod.additions.len() && copy.pod.prep.ready.is_empty()
        let finish_test = std.sys.Env.var_non_empty("RESUME_COPY").is_some() && d.transfer.finalizing && !finishing
        let denied = std.sys.Env.var_non_empty("DENIED_COPY").is_some() && stage == 5 &&
            d.transfer.retry && d.transfer.counts.moved >= 2
        if pause_test || finish_test || denied || !alive {"""),
        ("let frame = scene.step_host_with", """if flow(mut d,mut stage) { break }
        scene.invalidate()
        let frame = scene.step_host_with"""),
        ('let home = std.sys.home_dir() ?? ""', 'let home = std.sys.Env.var_non_empty("MOCK_DIR") ?? ""'),
    ):
        assert source.count(before) == 1
        source = source.replace(before, after)
    shell.write_text(source)
    shutil.copy(root / "ui/flow.blood", package / "src")
    binary = package / "Pocket"
    helper = package / "plex"
    # Device monitoring is independent of the mock Plex worker and never
    # enumerates the host's drives during automated window tests.
    monitor = package / "volumes"
    monitor.write_text("""#!/bin/sh
if [ "$1" = eject ]; then
    test "$2" = "/mock/iPod" && test "$3" = fixture || exit 1
    echo '{"ok":true}'
    exit
fi
echo '[{"name":"Fixture iPod","database":true,"pending":'${RECOVERY_FLOW:-false}',"available":4000000000,"capacity":30000000000,"mount":"/mock/iPod","identity":"fixture"}]'
exec /bin/cat
""")
    monitor.chmod(0o700)
    ipod = package / "ipod"
    ipod.write_text("""#!/bin/sh
set -eu
test "$2" = "/mock/iPod"
case "$1" in
library) cat "$MOCK_DIR/fixture.json"; echo ;;
audio) test "$3" = 22; cp "$MOCK_DIR/silent" "$4" ;;
art) test "$3" = 22; cp "$MOCK_DIR/cover" "$4" ;;
manage) cp "$3" "$MOCK_DIR/review";;
*) exit 1;;
esac
""")
    ipod.chmod(0o700)
    shutil.copy(root / "audio/fixtures/silence.flac",tmp / "silent")
    shutil.copy(root / "audio/fixtures/art.jpg",tmp / "cover")
    track = dict(uid="22",id="",title="On Device",artist="Band",albumArtist="Band",
                 album="Local",duration=500,number=1,disc=1,genre="Jazz",year=2001,size=9000,artwork=1)
    (tmp / "fixture.json").write_text(json.dumps(dict(name="Test",model="iPod Video",token="original",
        writable=True,tracks=[track],playlists=[dict(title="Favorites",ids=["22","22"])])))
    shutil.copy(tmp / "plex/plex-mock", helper)
    signature = subprocess.check_output(["codesign", "-dvvv", helper], stderr=subprocess.STDOUT, text=True)
    env["MOCK_HELPER_HASH"] = next(s.split("=")[1] for s in signature.splitlines() if s.startswith("CDHash="))
    if not (root / "audio/ffmpeg").exists():
        subprocess.run(["sh","audio/build-ffmpeg.sh"],check=True,cwd=root)
    shutil.copy(root / "audio/ffmpeg", package / "ffmpeg")
    subprocess.run(["blood", "build", "-o", binary], cwd=package, check=True)
    subprocess.run([binary], env={**env, "DEVICE_FLOW":"1"}, check=True, timeout=30)
    assert json.loads((tmp / "review").read_text()) == dict(name="New Name",token="original",remove=["22"])
    if os.environ.get("POCKET_DEVICE_APP"):
        # Exercise the shipping helper against a fresh temporary database.
        # The UI still receives only our fake volume and fake eject command.
        cli = Path(os.environ["POCKET_DEVICE_APP"]).resolve() / "Contents/MacOS/ipod"
        disk = tmp / "disk"
        disk.mkdir()
        subprocess.run([root / "device/.build/bridge-test", "fixture", disk], check=True)
        def snapshot():
            return json.loads(subprocess.check_output([cli,"library",disk]))
        song = dict(title="Local",artist="Band",album="Fixture",albumArtist="Band",
                    duration=500,year=2001,disc=1,genre="Jazz",art=str(tmp / "cover"),
                    path=str(root / "audio/fixtures/silence.m4a"))
        manifest = tmp / "seed.json"
        manifest.write_text(json.dumps(dict(token=snapshot()["token"],
            tracks=[dict(song,id=str(i),number=i) for i in [1,2]])))
        subprocess.run([cli,"sync",disk,manifest],check=True)
        ipod.write_text("""#!/bin/sh
set -eu
test "$2" = "/mock/iPod"
command=$1
shift 2
if [ "$command" = stream ] && [ -n "${STAGE_FAILURE:-}" ]; then
    read -r batch
    exit 1
fi
exec "$MOCK_CLI" "$command" "$MOCK_DIR/disk" "$@"
""")
        # The packaged helper flushes the volume at transaction boundaries.
        # System-wide writeback can take tens of seconds per flush.
        subprocess.run([binary],env={**env,"DEVICE_FLOW":"1","MOCK_CLI":str(cli)},check=True,timeout=300)
        final = snapshot()
        assert final["name"] == "New Name" and len(final["tracks"]) == 1
        print("Packaged iPod library, artwork, silent playback, rename and removal passed.")
        control = disk / "iPod_Control"
        pending = control / ".plex-sync-pending"
        pending.mkdir()
        (pending / "format").write_text("plex-sync-1")
        (pending / "generation").write_text("plex-sync-1:" + "a"*64)
        for i in range(16):
            (pending / f"slot-{i}.m4a").write_bytes(b"fixture")
            (pending / f"._slot-{i}.m4a").write_bytes(b"metadata")
        import fcntl
        lock = os.open(control, os.O_RDONLY)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX)
            assert subprocess.check_output([cli,"recovery",disk]) == b"locked\n"
        finally:
            os.close(lock)
        token = json.loads(subprocess.check_output([cli,"recovery",disk]))["token"]
        (pending / "generation").write_text("plex-sync-1:" + "b"*64)
        assert subprocess.run([cli,"recover",disk,token],capture_output=True).returncode != 0
        assert (pending / "slot-15.m4a").exists()
        subprocess.run([binary],env={**env,"RECOVERY_FLOW":"true","MOCK_CLI":str(cli)},check=True,timeout=300)
        recovered = snapshot()
        assert not pending.exists() and recovered["token"] != final["token"]
        assert {**recovered,"token":final["token"]} == final
        final = recovered
        print("Recovery lock, stale confirmation, cancel, 16 staged files and library reload passed.")

    for restore in (False, True):
        if restore:
            marker = tmp / "Library/Application Support/PlexIPodSync/preview/lock"
            marker.parent.mkdir(parents=True)
            shutil.copy(tmp / "preview/lock", marker)
            # An older Pocket saved the full login in the file-based Keychain.
            legacy = (tmp / "preview/state").rename(tmp / "preview/legacy")
            legacy.write_text(json.dumps({**json.loads(legacy.read_text()), "login":"obsolete"}))
            previous = legacy.read_bytes()
            failed = {**env, "RESTORE":"1", "MOCK_WRITE_FAILURE":"1"}
            failed.pop("MOCK_COUNT_LOADS")
            subprocess.run([binary], env=failed, check=True, timeout=30)
            assert legacy.read_bytes() == previous and not (tmp / "preview/state").exists()
        stage = dict(MOCK_REQUIRE_APPROVAL="1", RESTORE="1") if restore else {}
        subprocess.run([binary], env={**env, **stage}, check=True, timeout=30)
        # One silent audio worker alongside the library worker, reused on repeat.
        assert (tmp / "preview/state.loads").read_bytes() == (b"...." if restore else b"..")
        assert set(json.loads((tmp / "preview/state").read_bytes())) == {"client", "scope", "server"}
        assert not (tmp / "preview/legacy").exists()
    subprocess.run([binary], env={**env, **stage, "SILENT_RESTORE":"1"}, check=True, timeout=30)
    assert (tmp / "preview/state.loads").read_bytes() == b"....."
    # Deny the range probe but allow the ordinary full-file response. A
    # mistaken fallback would start playing the synthetic FLAC.
    denied_stream = routes()
    denied_stream[f"GET {fixtures['server']}{fixtures['part']} access"]["rangeReply"] = dict(httpStatus=403)
    (tmp / "routes").write_text(json.dumps(denied_stream))
    subprocess.run([binary], env={**env, **stage, "DENIED_STREAM":"1"}, check=True, timeout=30)
    if os.environ.get("POCKET_DEVICE_APP"):
        for name in ("convert", "ffprobe"):
            shutil.copy(cli.parent / name, package / name)
        collection, = (tmp / "Library/Application Support/Pocket Blood").glob("*.json")
        saved_collection = collection.read_bytes()
        batch = json.loads(saved_collection)
        table = routes()
        audio_key = f"GET {fixtures['server']}{fixtures['original']} access"
        table[audio_key] = dict(interrupted=True, rangeReply=table[audio_key])
        total = 211 if os.environ.get("POCKET_STRESS_COPY") else 10
        for key in range(13, 12+total):
            title = f"Test {key}"
            scoped = json.loads(base64.urlsafe_b64decode(batch["ids"][0]))
            scoped[-1] = str(key)
            identifier = base64.urlsafe_b64encode(json.dumps(scoped,separators=(",",":")).encode()).decode()
            batch["ids"].append(identifier)
            batch["tracks"].append(dict(batch["tracks"][0], id=identifier, title=title))
            row = dict(fixtures["track"], ratingKey=str(key), title=title)
            table[f"GET {fixtures['server']}/library/metadata/{key} access"] = dict(MediaContainer=dict(Metadata=[row]))
        collection.write_text(json.dumps(batch))
        (tmp / "routes").write_text(json.dumps(table))
        copy_env = {**env,"COPY_TEST":"1","MOCK_REQUIRE_APPROVAL":"1","MOCK_CLI":str(cli)}
        subprocess.run([binary],env={**copy_env,"STAGE_FAILURE":"1"},check=True,timeout=60)
        assert snapshot() == final
        failed, = (collection.parent / "Paused").glob("failed-*/copy.json")
        recovered = json.loads(failed.read_text())
        assert any(recovered["sizes"])
        print("Helper failure saved converted files for a fresh review.", flush=True)
        shutil.copytree(disk, tmp / "before-copy")
        subprocess.run([binary],env={**copy_env,"BACKGROUND_COPY":"1"},check=True,timeout=300)
        assert not failed.exists()
        assert len(snapshot()["tracks"]) == total+1
        disk.rename(tmp / "background-result")
        (tmp / "before-copy").rename(disk)
        assert snapshot() == final
        subprocess.run([binary],env={**copy_env,"DENIED_COPY":"1"},check=True,timeout=300)
        assert failed.exists() and snapshot() == final
        assert len(list((collection.parent / "Paused").glob("*/copy.json"))) == 1
        subprocess.run([binary],env={**copy_env,"PAUSE_COPY":"1"},check=True,timeout=300)
        assert not failed.exists()
        checkpoint, = (collection.parent / "Paused").glob("*/copy.json")
        progress = json.loads(checkpoint.read_text())
        assert progress["sizes"][:2] == [0, 0] and sum(bool(n) for n in progress["sizes"]) == total-2
        print(f"Saved {total-2} out-of-order conversions with two stalled downloads.", flush=True)
        assert snapshot() == final
        for identifier, size in zip(progress["order"], progress["sizes"]):
            if not size:
                continue
            key = json.loads(base64.urlsafe_b64decode(identifier))[-1]
            del table[f"GET {fixtures['server']}/library/metadata/{key} access"]
        (tmp / "routes").write_text(json.dumps(table))
        subprocess.run([binary],env={**copy_env,"RESUME_COPY":"1"},check=True,timeout=300)
        assert (tmp / "audio-failures").stat().st_size == 4 and not checkpoint.exists()
        collection.write_bytes(saved_collection)
        after = snapshot()
        assert after["name"] == "New Name" and len(after["tracks"]) == total+1
        assert final["tracks"][0]["uid"] in [t["uid"] for t in after["tracks"]]
        assert [t["id"] for t in after["tracks"] if t["id"] in batch["ids"]] == progress["order"]
        assert {t["id"]: t["title"] for t in after["tracks"] if t["artwork"] and t["id"] in batch["ids"]} == {
            t["id"]: t["title"] for t in batch["tracks"]}
        print(f"Early staging, helper failure, cancellation, resume, automatic retry and {total} reviewed additions passed.")
        by_id = {t["id"]:t["uid"] for t in after["tracks"]}
        a, b = batch["ids"][:2]
        for replacing, order in [(False,[a,b,a]), (True,[b,a,b])]:
            fixture = dict(ids=[],tracks=[],playlists=[dict(title="Sunday",art="",ids=order)],
                           playlistTracks=batch["tracks"][:2])
            collection.write_text(json.dumps(fixture))
            run_env = {**copy_env,"PLAYLIST_COPY":"1"}
            if replacing:
                run_env["REPLACE_LIST"] = "1"
            subprocess.run([binary],env=run_env,check=True,timeout=300)
            synced = snapshot()
            assert [p["ids"] for p in synced["playlists"] if p["title"]=="Sunday"] == [[by_id[i] for i in order]]
            assert synced["tracks"] == after["tracks"]
        collection.write_bytes(saved_collection)
        print("Reviewed playlist creation and replacement with existing audio passed.")
    marker.unlink()
    state = tmp / "preview/state"
    saved = state.read_bytes()
    subprocess.run([binary], env={**env, "CANCEL_LOGIN":"1"}, check=True, timeout=30)
    assert state.read_bytes() == saved and not (tmp / "state").exists()

    collection, = (tmp / "Library/Application Support/Pocket Blood").glob("*.json")
    before_logout = collection.read_bytes()
    (tmp / "routes").write_text(json.dumps(routes()))
    subprocess.run([binary], env={**env, "LOGOUT_TEST":"1"}, check=True, timeout=30)
    assert not state.exists() and (tmp / "preview/signed-out").exists()
    assert collection.read_bytes() == before_logout
    original = collection.rename(tmp / "saved.json")
    (tmp / "routes").write_text(json.dumps(routes("silence.ogg")))
    subprocess.run([binary], env={**env, "DECODE_TEST":"1"}, check=True, timeout=30)
    assert state.exists() and not (tmp / "preview/signed-out").exists()
    collection.unlink()
    collection.symlink_to(original)
    denied = {**env, "UNSAFE_COLLECTION":"1"}
    subprocess.run([binary], env=denied, check=True, timeout=30)
    assert collection.is_symlink()
    collection.unlink()
    with collection.open("wb") as output:
        output.truncate(64 * 1024 * 1024 + 1)
    subprocess.run([binary], env=denied, check=True, timeout=30)
    assert collection.stat().st_size == 64 * 1024 * 1024 + 1
    print("Blood window passed: Plex, playlist creation, artwork, silent playback, collection, approval, cancellation and unsafe files.")
