"""Release check: python3 tests/qa_portable.py on an Apple silicon Mac.

Requires Command Line Tools, a GUI session and the test-only bridge fixture
builder. Only the fixture builder may use developer-installed libraries.
"""
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import wave
import zipfile


ROOT = Path(__file__).resolve().parents[1]
TOOLS = ("Pocket", "ipod", "bridge", "volumes", "convert", "plex", "ffmpeg", "ffprobe")
MAGIC = {bytes.fromhex(n) for n in (
    "feedface", "cefaedfe", "feedfacf", "cffaedfe",
    "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
)}
PROFILE = '(version 1)(allow default)(deny file-read* (subpath "/opt/homebrew") (subpath "/usr/local"))'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def minimum(value):
    require(re.fullmatch(r"\d+(\.\d+){0,2}", value), f"invalid deployment target {value!r}")
    parts = tuple(map(int, value.split(".")))
    require(parts <= (26, 0, 0), f"minimum macOS {value} exceeds 26.0")


def check_path(image, app, ref, is_rpath):
    if ref.startswith(("/System/Library/", "/usr/lib/")) and ".." not in Path(ref).parts:
        return
    base, _, tail = ref.partition("/")
    require(base in ("@loader_path", "@executable_path"), f"external or unresolved path: {ref}")
    parent = image.parent if base == "@loader_path" else app / "Contents/MacOS"
    dest = (parent / tail).resolve()
    require(dest.is_relative_to(app), f"escapes bundle: {ref}")
    require(dest.is_dir() if is_rpath else dest.is_file(), f"missing bundle target: {ref}")


def verify_image(run, image, app):
    arches = run("/usr/bin/lipo", "-archs", image).split()
    require("arm64" in arches, f"missing arm64 slice: {arches}")
    errors = []
    for arch in arches:
        output = run("/usr/bin/otool", "-arch", arch, "-l", image)
        versions = 0
        for block in re.split(r"(?m)^Load command \d+\s*$", output)[1:]:
            cmd = re.search(r"(?m)^\s*cmd\s+(\S+)", block)
            require(cmd, "unrecognized load command")
            kind = cmd[1]
            try:
                if kind == "LC_BUILD_VERSION":
                    versions += 1
                    require(re.search(r"(?im)^\s*platform\s+(1|macos)\s*$", block), "not a macOS image")
                    minimum(re.search(r"\bminos\s+(\S+)", block)[1])
                elif kind == "LC_VERSION_MIN_MACOSX":
                    versions += 1
                    minimum(re.search(r"\bversion\s+(\S+)", block)[1])
                elif kind == "LC_RPATH" or kind.endswith(("_DYLIB", "_DYLINKER")):
                    ref = re.search(r"(?m)^\s*(?:name|path)\s+(.+?) \(offset \d+\)", block)
                    require(ref, f"cannot parse {kind}")
                    check_path(image, app, ref[1], kind == "LC_RPATH")
                elif kind == "LC_DYLD_ENVIRONMENT":
                    raise ValueError("embedded dyld environment")
            except ValueError as exc:
                errors.append(f"{arch} {kind}: {exc}")
        if not versions:
            errors.append(f"{arch}: missing macOS deployment target")
    require(not errors, "\n  ".join(errors))


def main(work):
    env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(work),
               CFFIXED_USER_HOME=str(work), TMPDIR=str(work) + "/", LC_ALL="C")
    failures = []

    def run(*args, packaged=False, marker=None):
        command = list(args)
        if packaged and Path("/usr/bin/sandbox-exec").exists():
            command = ["/usr/bin/sandbox-exec", "-p", PROFILE, *command]
        result = subprocess.run(command, cwd=work, env=env, stdin=subprocess.DEVNULL,
                                text=True, errors="replace", capture_output=True, timeout=60)
        require(result.returncode == 0,
                f"{Path(args[0]).name} exited {result.returncode}: {result.stderr.strip()[:1500]}")
        if marker:
            require(marker in result.stdout + result.stderr, f"missing success marker: {marker}")
        return result.stdout

    def check(label, action):
        try:
            action()
        except (OSError, ValueError, TypeError, KeyError, IndexError, subprocess.TimeoutExpired) as exc:
            failures.append(label)
            print(f"FAIL {label}: {exc}", flush=True)
        else:
            print(f"PASS {label}", flush=True)

    run("/usr/bin/ditto", "-x", "-k", ROOT / "build/Pocket.zip", work)
    app = work / "Pocket.app"
    contents = app / "Contents"
    bin_dir = contents / "MacOS"
    require(contents.is_dir() and not app.is_symlink(), "expected Pocket.app/Contents in archive")
    for path in app.rglob("*"):
        if path.is_symlink():
            require(not os.path.isabs(os.readlink(path)) and path.resolve(strict=True).is_relative_to(app),
                    f"nonportable symlink: {path.relative_to(app)}")

    check("deep strict signature", lambda: run("/usr/bin/codesign", "--verify", "--deep", "--strict", app))

    def plist():
        info = plistlib.loads((contents / "Info.plist").read_bytes())
        require(info["CFBundleIdentifier"] == "com.cmatta.Pocket", "unexpected bundle identifier")
        for target, identifier in ((app, "com.cmatta.Pocket"), (bin_dir / "plex", "com.cmatta.Pocket.plex")):
            run("/usr/bin/codesign", "--verify", "-R", f'=identifier "{identifier}"', target)
        if os.environ.get("POCKET_PROFILE") or "PocketPlexCDHash" in info:
            profile = contents / "embedded.provisionprofile"
            require(profile.is_file(), "missing Keychain provisioning profile")
            run("/usr/bin/codesign", "--verify", "-R",
                '=cdhash H"{}"'.format(info["PocketPlexCDHash"]), bin_dir / "plex")
            run("/usr/bin/codesign", "-d", f"--extract-certificates={work / 'leaf'}", app)
            # Apple's CMS decoder needs the signing user's default keychain.
            # Keep the packaged app and helpers in the isolated test HOME.
            decoded = subprocess.run(["/usr/bin/security", "cms", "-D", "-i", profile],
                                     capture_output=True, timeout=30)
            require(decoded.returncode == 0, "cannot decode Developer ID provisioning profile")
            provision = plistlib.loads(decoded.stdout)
            require((work / "leaf0").read_bytes() in provision["DeveloperCertificates"],
                    "profile does not authorize the signing certificate")
            signed = plistlib.loads(run("/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", app).encode())
            expected = provision["ApplicationIdentifierPrefix"][0] + ".com.cmatta.Pocket"
            require(signed["com.apple.application-identifier"] == expected, "wrong Keychain identity")
        require(info["CFBundleExecutable"] == "Pocket", "unexpected main executable")
        require(info["CFBundleDisplayName"] == "Pocket" and info["CFBundleName"] == "Pocket",
                "unexpected app name")
        source = plistlib.loads((ROOT / "native/Info.plist").read_bytes())
        for key in ("CFBundleShortVersionString", "CFBundleVersion", "PocketPrerelease"):
            require(info.get(key) == source.get(key), f"bundle differs from source: {key}")
        version = info["CFBundleShortVersionString"]
        number = r"(?:0|[1-9][0-9]*)"
        require(re.fullmatch(rf"{number}\.{number}\.{number}", version), "expected major.minor.patch")
        require(re.fullmatch(r"[1-9][0-9]*", info["CFBundleVersion"]), "expected a positive build number")
        suffix = info.get("PocketPrerelease", "")
        require(not suffix or re.fullmatch(r"(?:beta|rc)\.[1-9][0-9]*", suffix), "invalid prerelease")
        release = f"{version}-{suffix}" if suffix else version
        if os.environ.get("GITHUB_REF_TYPE") == "tag":
            require(os.environ.get("GITHUB_REF_NAME") == f"v{release}", "tag differs from app version")
        transport = (ROOT / "plex/src/transport.blood").read_text()
        require(f'ns(c"{version}"), ns(c"X-Plex-Version")' in transport, "Plex version differs from app")
        notes = (contents / "Resources/CHANGELOG.md").read_bytes()
        require(notes == (ROOT / "CHANGELOG.md").read_bytes(), "outdated bundled changelog")
        require(f"## {release}" in notes.decode().splitlines(), "missing release notes")
        require((contents / "Resources/Pocket.icns").is_file(), "missing Pocket icon")
        minimum(info.get("LSMinimumSystemVersion", "0"))
        minimum(info.get("LSMinimumSystemVersionByArchitecture", {}).get("arm64", "0"))

    check("Info.plist", plist)

    def playback_adapters():
        # Inspect the shipped desktop itself. The mock desktop links fake
        # MediaPlayer centers, and the Plex helper also imports AVPlayer.
        desktop = bin_dir / "Pocket"
        imports = set(run("/usr/bin/nm", "-arch", "arm64", "-u", desktop).split())
        for name in ("AVPlayer", "AVRoutePickerView", "MPNowPlayingInfoCenter", "MPRemoteCommandCenter"):
            require("_OBJC_CLASS_$_" + name in imports, f"missing desktop media adapter: {name}")
        image = desktop.read_bytes()
        for marker in (b"PocketTestFailedPlayer", b"pocket_test_remote_", b"FakeCenter",
                       b"MOCK_HELPER_HASH", b"AVURLAssetHTTPHeaderFieldsKey"):
            require(marker not in image, f"unexpected desktop playback marker: {marker!r}")

    check("production AirPlay and Now Playing adapters", playback_adapters)

    def licensing():
        require(plistlib.loads((contents / "Info.plist").read_bytes())["NSHumanReadableCopyright"]
                == "© 2026 Chris Matta", "missing About copyright")
        licenses = contents / "Resources/Licenses"
        require((licenses / "Pocket.txt").read_bytes() == (ROOT / "LICENSE").read_bytes(), "wrong GPL text")
        for name in ["Blood/LICENSE", "Blood/THIRD-PARTY-NOTICES.md", "Blood/UNICODE-LICENSE.txt",
                     "FFmpeg/FFmpeg.txt", "libgpod-COPYING.txt"]:
            require((licenses / name).stat().st_size > 0, "missing notice: " + name)
        with zipfile.ZipFile(ROOT / "build/Pocket-sources.zip") as sources:
            for name in ["LICENSE", "CHANGELOG.md", "AGENTS.md", "BLOOD_GUIDE.md", "ui/src/About.m", "ui/src/PlaylistInput.m",
                         "ui/src/Player.m", "ui/src/AirPlay.m", "ui/src/player_controls.blood",
                         "ui/src/ResourceLoader.m", "ui/src/resource_pump.blood", "plex/stream.inc", "plex/worker.inc",
                         "ui/src/NowPlaying.m", "ui/src/now_playing.blood",
                         "ui/src/playlist_gestures.blood", "ui/src/shell.blood", "plex/main.m",
                         "native/Info.plist", "src/appkit/entry.blood", "device/bridge.m", "audio/src/main.blood", "ui/build.sh"]:
                require(sources.read(name) == (ROOT / name).read_bytes(), "source mismatch: " + name)

    check("About notices and matching source", licensing)
    images = set()
    for path in sorted(app.rglob("*")):
        if path.is_file() and not path.is_symlink():
            with path.open("rb") as data:
                if data.read(4) in MAGIC:
                    images.add(path)
                    check(str(path.relative_to(app)), lambda: verify_image(run, path, app))
                elif path.suffix == ".dylib" or os.access(path, os.X_OK):
                    failures.append(str(path))
                    print(f"FAIL unexpected non-Mach-O code: {path.relative_to(app)}")
    for name in TOOLS:
        path = bin_dir / name
        if path.resolve() not in images or not os.access(path, os.X_OK):
            failures.append(name)
            print(f"FAIL missing or non-executable MacOS/{name}")

    if not Path("/usr/bin/sandbox-exec").exists():
        print("WARNING: sandbox-exec unavailable; Homebrew prefixes cannot be hidden on this host.")

    def convert():
        wav = work / "generated silence.wav"
        source = work / "generated silence.flac"
        with wave.open(str(wav), "wb") as stream:
            stream.setparams((2, 2, 44100, 0, "NONE", ""))
            stream.writeframes(bytes(44100 * 2 * 2 * 2))
        run("/usr/bin/afconvert", "-f", "flac", "-d", "flac", wav, source)
        require(source.read_bytes().startswith(b"fLaC"), "invalid FLAC fixture")
        meta = work / "track metadata.json"
        meta.write_text(json.dumps(dict(id="fixture", title="Silence", artist="QA",
                                        album="Test", art="", duration=2000)))
        out = work / "converted songs"
        data = json.loads(run(bin_dir / "convert", source, meta, out, packaged=True))
        song = Path(data["path"]).resolve(strict=True)
        require(song.parent == out and song.suffix == ".m4a" and song.stat().st_size, "invalid M4A output")
        probe = run(bin_dir / "ffprobe", "-v", "error", "-select_streams", "a:0",
                    "-show_entries", "stream=codec_name,profile,sample_rate,channels,duration",
                    "-of", "json", song, packaged=True)
        audio, = json.loads(probe)["streams"]
        # Small FFmpeg builds omit profile names; FF_PROFILE_AAC_LOW is 1.
        require(audio["codec_name"] == "aac" and str(audio["profile"]) in ("LC", "1") and
                audio["channels"] == 2 and audio["sample_rate"] == "44100" and
                abs(float(audio["duration"]) - 2) < 0.15, f"unexpected AAC stream: {audio}")

    def inspect():
        mount = work / "Disposable iPod"
        mount.mkdir()
        run(ROOT / "device/.build/bridge-test", "fixture", mount)
        db = mount / "iPod_Control/iTunes/iTunesDB"
        before = db.read_bytes()
        result = json.loads(run(bin_dir / "ipod", "inspect", mount, packaged=True))
        require(result["tracks"] == [] and before and db.read_bytes() == before,
                "unexpected tracks or database changed during inspection")

    def desktop():
        shot = work / "Pocket.png"
        env["POCKET_UI_SHOT"] = str(shot)
        try:
            run(bin_dir / "Pocket", packaged=True)
        finally:
            del env["POCKET_UI_SHOT"]
        require(shot.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"), "missing desktop screenshot")

    check("Pocket offline desktop", desktop)
    check("packaged ffmpeg", lambda: run(bin_dir / "ffmpeg", "-version", packaged=True))
    check("silent FLAC → AAC-LC", convert)
    check("packaged ipod inspect", inspect)
    print(f"{len(images)} Mach-O images, {len(failures)} failed checks")
    return int(bool(failures))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="Pocket relocated QA ") as folder:
        try:
            sys.exit(main(Path(folder).resolve()))
        except (OSError, ValueError, subprocess.TimeoutExpired) as error:
            sys.exit(f"FAIL archive: {error}")
