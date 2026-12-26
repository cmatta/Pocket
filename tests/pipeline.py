"""Offline mocked Home account -> real AAC -> disposable libgpod database."""
import base64
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import sys

root = Path(__file__).resolve().parents[1]
fixtures = runpy.run_path(str(root / "plex/test.py"))

with tempfile.TemporaryDirectory() as folder:
    temp = Path(folder)
    bin_dir = temp / "MacOS"
    bin_dir.mkdir()
    mount = temp / "Mock iPod"
    mount.mkdir()
    env = {**os.environ, "MOCK_DIR": folder}

    def run(*args, line=None):
        return subprocess.run(args, check=True, env=env, input=line, capture_output=False,
                              stdout=subprocess.PIPE).stdout

    bundle = root/"build/Pocket.app/Contents"
    shutil.copytree(bundle/"Frameworks", temp/"Frameworks")
    for source in ("convert", "ffmpeg", "ffprobe", "ipod", "bridge"):
        shutil.copy2(bundle/"MacOS"/source, bin_dir)
    plex = bin_dir/"plex"
    if not (root/"plex/plex-mock").exists():
        run(root/"plex/build.sh", "--mock")
    shutil.copy2(root/"plex/plex-mock", plex)
    run(root/"device/.build/bridge-test", "fixture", mount)
    silent = (root/"audio/fixtures/silence.flac").read_bytes()
    routes = fixtures["routes"]
    for path in (fixtures["part"], fixtures["original"]):
        routes[f'GET {fixtures["server"]}{path} access'] = dict(base64=base64.b64encode(silent).decode())
    if "--app" in sys.argv:
        routes = {key: value for key, value in routes.items() if "X-Plex-Container" not in key}
        album = dict(type="album", ratingKey=10, title="Record", parentTitle="Band", thumb=fixtures["art"])
        for path, limit, rows in (
            ("/library/sections/7/all?type=9", 48, [album]),
            ("/library/metadata/1096/children", 48, [album]),
            ("/library/metadata/10/children", 100, [fixtures["track"]]),
        ):
            sep = "&" if "?" in path else "?"
            url = f'{fixtures["server"]}{path}{sep}X-Plex-Container-Start=0&X-Plex-Container-Size={limit}'
            routes[f"GET {url} access"] = dict(MediaContainer=dict(Metadata=rows, totalSize=len(rows), offset=0))
            if "type=9" in path:
                albums = routes[f"GET {url} access"]
        for offset in (0, 48, 96):
            rows = [dict(type="artist", title=f"Artist {i}", ratingKey=1000+i)
                    for i in range(offset, min(97,offset+48))]
            url = f'{fixtures["server"]}/library/sections/7/all?type=8&X-Plex-Container-Start={offset}&X-Plex-Container-Size=48'
            routes[f"GET {url} access"] = dict(MediaContainer=dict(Metadata=rows,totalSize=97,offset=offset))
    (temp/"routes").write_text(json.dumps(routes))
    if "--app" in sys.argv:
        project = temp/"project"
        shutil.copytree(root/"src", project/"src")
        shutil.copytree(root/"native", project/"native")
        shutil.copy2(root/"tests/Flow.h", project/"native")
        shutil.copy2(root/"package.blood", project/"package.blood")
        # Only the test copy gets an isolated settings suite.
        mac = project/"native/Mac.m"
        mac.write_text(mac.read_text().replace("NSUserDefaults.standardUserDefaults", "MockDefaults()")
                      .replace("status.stringValue = message", 'NSLog(@"Status: %@",message); status.stringValue = message'))
        exe = bin_dir/"Flow"
        subprocess.run(["sh","native/build.sh",exe,"-DPOCKET_TEST"],cwd=project,check=True)
        for stage in [{}, {"RESTORE_CHECK":"1","MOCK_REQUIRE_APPROVAL":"1","MOCK_COUNT_LOADS":"1"},
                      {"RESTORE_CHECK":"1"}]:
            if stage and "MOCK_REQUIRE_APPROVAL" not in stage:
                albums["mockDelay"] = 5
                (temp/"routes").write_text(json.dumps(routes))
            subprocess.run([exe],env={**env,**stage},check=True,timeout=45)
            if "MOCK_REQUIRE_APPROVAL" in stage:
                assert (temp/"state.loads").read_bytes() == b".."  # silent check, then one explicit approval
        assert len(json.loads(run(bin_dir/"ipod", "inspect", mount))["tracks"]) == 1
        sys.exit(0)
    (temp/"src").mkdir()
    shutil.copy2(root/"src/jobs.blood", temp/"src")
    shutil.copy2(root/"package.blood", temp)
    subprocess.run(["blood", "build", "pocket", "--emit", "staticlib", "--emit-header", "pocket.h", "-o", "jobs.a"],
                   cwd=temp, check=True)
    run("clang", "-fobjc-arc", "-DPOCKET_TEST", "-I", temp,
        root/"tests/pipeline.m", root/"native/Jobs.m", temp/"jobs.a",
        "-framework", "Foundation", "-o", bin_dir/"pipeline")
    run(plex, "login")
    libs = json.loads(run(plex, "profile", "42", line=b"0000\n"))
    run(plex, "library", libs[0]["id"])
    run(bin_dir/"pipeline", mount)
    backup = mount/"iPod_Control/.plex-sync-backup/old/Music"
    audio, = list(backup.rglob("*.m4a"))
    codec = run(bin_dir/"ffprobe", "-v", "error", "-select_streams", "a:0", "-show_entries",
                "stream=codec_name", "-of", "csv=p=0", audio)
    assert codec.strip() == b"aac"
    print("Passed: Home login fixture, FLAC, artwork, AAC, sync, stale preview, removal, backup.")
