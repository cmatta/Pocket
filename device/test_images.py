"""Opt-in macOS integration test. Never accepts a mount or image as input."""
import base64
import contextlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import traceback

from test import HERE, JPEG

HDI = "/usr/bin/hdiutil"
CLI = HERE / ".build/candidate/ipod"


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def run(*args):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL).stdout


@contextlib.contextmanager
def attached(image, mount, fs):
    mount.mkdir(mode=0o700, exist_ok=True)
    require(not mount.is_symlink() and not mount.is_mount() and not any(mount.iterdir()),
            "Expected a new, empty mountpoint")
    token = None
    try:
        data = run(HDI, "attach", "-plist", "-nobrowse", "-noautoopen",
                   "-mountpoint", mount, image)
        require(mount.is_mount() and not mount.is_symlink(), "Image did not mount privately")
        token = mount.stat().st_dev
        points = [Path(e["mount-point"]).resolve() for e in plistlib.loads(data)["system-entities"]
                  if "mount-point" in e]
        require(points == [mount], "Unexpected image mountpoint")
        (mount / ".metadata_never_index").touch()
        info = plistlib.loads(run("/usr/sbin/diskutil", "info", "-plist", mount))
        actual = info.get("FilesystemName", "")
        print(f"{fs}: mounted {actual} at {mount}", flush=True)
        require((fs == "HFS+" and info.get("FilesystemType") == "hfs") or
                (fs == "MS-DOS FAT32" and "FAT32" in actual), "Wrong filesystem")
        yield
    finally:
        if token is not None:
            require(mount.is_mount() and not mount.is_symlink() and mount.stat().st_dev == token,
                    "Mount changed; refusing to detach")
            run(HDI, "detach", mount)
            require(not mount.is_mount(), "Private image still mounted")


def exercise(fs):
    parent = Path(tempfile.gettempdir()) / "opencode"
    work = Path(tempfile.mkdtemp(prefix="ipod-image-", dir=parent if parent.is_dir() else None)).resolve()
    mount = work / "private mount"
    image = work / "blank.dmg"
    manifest = work / "manifest.json"
    audio = work / "source.m4a"
    art = work / "source.jpg"
    control = mount / "iPod_Control"
    backup = control / ".plex-sync-backup"
    pending = control / ".plex-sync-pending"
    db = control / "iTunes/iTunesDB"

    def sync(rows):
        token = json.loads(run(CLI, "inspect", mount))["token"]
        manifest.write_text(json.dumps(dict(token=token, tracks=rows)))
        run(CLI, "sync", mount, manifest)

    def inspect():
        return json.loads(run(CLI, "inspect", mount))["tracks"]

    try:
        print(f"Creating {fs} in {work}", flush=True)
        run(HDI, "create", "-nospotlight", "-size", "128m", "-layout", "NONE",
            "-fs", fs, "-volname", "PODTEST", image)
        audio.write_bytes(b"audio fixture" * 16384)
        art.write_bytes(base64.b64decode(JPEG[:144] + "EBAQ" + JPEG[144:]))
        row = dict(id="42", title="Björk 🎧", artist="Artist", album="Album",
                   path=str(audio), art=str(art), duration=1234)
        with attached(image, mount, fs):
            run(HERE / ".build/bridge-test", "fixture", mount)
            require(inspect() == [], "Unexpected initial database")
            sync([row])
            t, = inspect()
            require(t["id"] == "42" and t["artwork"] and t["title"] == row["title"],
                    "Metadata or artwork mismatch")
            song = mount / t["location"].replace(":", "/").lstrip("/")
            require(song.read_bytes() == audio.read_bytes(), "Audio copy mismatch")
            stamp = db.stat().st_ino, db.read_bytes()
            sync([dict(row, path="")])
            require(stamp == (db.stat().st_ino, db.read_bytes()), "No-op rewrote database")
            sync([dict(row, path="", art="", title="Updated")])
            require(inspect()[0]["title"] == "Updated", "Update failed")
            original = db.read_bytes()
            sync([dict(row, id="43")])
            require(not song.exists() and (backup / "old" / song.relative_to(control)).is_file(),
                    "Removed audio missing from backup")
            # Recreate an interruption after all moves, before the commit rename.
            backup.rename(pending)
        with attached(image, mount, fs):
            run(CLI, "recover", mount)
            run(CLI, "recover", mount)
            require(db.read_bytes() == original and song.read_bytes() == audio.read_bytes()
                    and inspect()[0]["id"] == "42", "Recovery after remount failed")
            sidecar = control / "iTunes/PlexSync.json"
            token = json.loads(run(CLI, "inspect", mount))["token"]
            good = sidecar.read_bytes()
            data = json.loads(good)
            data["0"] = next(iter(data.values()))
            sidecar.write_text(json.dumps(data))
            manifest.write_text(json.dumps(dict(token=token, tracks=[])))
            rejected = subprocess.run([CLI, "sync", mount, manifest], capture_output=True)
            require(rejected.returncode != 0 and b"ownership" in rejected.stderr.lower()
                    and song.exists() and db.read_bytes() == original and not pending.exists(),
                    "Stale ownership was not rejected safely")
            sidecar.write_bytes(good)
            sync([])
            require(inspect() == [] and not song.exists(), "Removal failed")
            sync([row, dict(row, id="43", title="Retained")])
            library = json.loads(run(CLI, "library", mount))
            uid = next(t["uid"] for t in library["tracks"] if t["id"] == "42")
            manifest.write_text(json.dumps(dict(token=library["token"], name="Road Trip", remove=[uid])))
            run(CLI, "manage", mount, manifest)
        with attached(image, mount, fs):
            updated = json.loads(run(CLI, "library", mount))
            require(updated["name"] == "Road Trip" and [t["id"] for t in updated["tracks"]] == ["43"],
                    "Reviewed rename or removal did not persist after remount")
            retained = mount / updated["tracks"][0]["location"].replace(":", "/").lstrip("/")
            require(retained.read_bytes() == audio.read_bytes(), "Retained audio changed")
            manifest.write_text(json.dumps(dict(token=updated["token"], tracks=[row])))
            run(CLI, "add", mount, manifest)
            added = json.loads(run(CLI, "library", mount))
            require(added["name"] == "Road Trip" and sorted(t["id"] for t in added["tracks"]) == ["42", "43"]
                    and retained.read_bytes() == audio.read_bytes(), "Adding music changed the retained library")
        print(f"PASS: {fs}", flush=True)
    finally:
        # Never recurse into a mount, even if an attach or detach failed.
        if mount.is_mount() or mount.is_symlink():
            print(f"Cleanup stopped; check private mount {mount}", file=sys.stderr)
        else:
            if mount.exists():
                mount.rmdir()
            for path in (audio, art, manifest, image):
                path.unlink(missing_ok=True)
            work.rmdir()


if __name__ == "__main__":
    require(sys.platform == "darwin" and os.geteuid() != 0 and len(sys.argv) == 1,
            "Run as an ordinary macOS user without arguments")
    failed = False
    for filesystem in ("HFS+", "MS-DOS FAT32"):
        try:
            exercise(filesystem)
        except Exception:
            traceback.print_exc()
            failed = True
    sys.exit(int(failed))
