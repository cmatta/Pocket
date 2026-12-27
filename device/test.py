import base64
import errno
import fcntl
import hashlib
import json
import os
import resource
import select
import shutil
import signal
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
CLI = Path(os.environ.get("IPOD_CLI", HERE / "ipod")).resolve()
BACKUP = ".plex-sync-backup"
JPEG = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/2wBDAQMDAwQDBAgEBAgQCwkLEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBD/wAARCAAMAAwDAREAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAj/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFgEBAQEAAAAAAAAAAAAAAAAAAAcJ/8QAFBEBAAAAAAAAAAAAAAAAAAAAAP/aAAwDAQACEQMRAD8AnRDGqYAAD//Z"


class Volume(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR"))
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.mount = root / "Test iPod"
        self.mount.mkdir()
        subprocess.run([HERE / ".build/bridge-test", "fixture", self.mount], check=True)
        self.control = self.mount / "iPod_Control"
        self.db = self.control / "iTunes/iTunesDB"
        self.manifest = root / "tracks.json"
        src = root / "file.m4a"
        src.write_bytes(b"audio-placeholder")
        cover = root / "cover.jpg"
        cover.write_bytes(base64.b64decode(JPEG[:144] + "EBAQ" + JPEG[144:]))
        self.row = dict(id="42", title="Björk 🎧", artist="A", albumArtist="AA",
                        album="Album", year=2024, disc=1, number=4, genre="Pop",
                        duration=214567, path=str(src), art=str(cover))

    def review(self):
        return json.loads(subprocess.check_output([CLI, "inspect", self.mount]))["token"]

    def cli(self, cmd, rows=None, fails=False, token=None):
        args = [CLI, cmd, self.mount]
        if rows is not None:
            if isinstance(rows, list):
                if token is None:
                    snapshot = subprocess.run([CLI, "inspect", self.mount], capture_output=True)
                    token = json.loads(snapshot.stdout)["token"] if not snapshot.returncode else "invalid"
                rows = dict(token=token, tracks=rows)
            self.manifest.write_text(json.dumps(rows))
            args.append(self.manifest)
        result = subprocess.run(args, capture_output=True, text=True)
        self.assertEqual(result.returncode != 0, fails, result.stderr)
        if fails:
            self.assertTrue(result.stderr)
            return result.stderr
        elif cmd == "inspect":
            return json.loads(result.stdout)["tracks"]
        elif cmd == "library":
            self.assertEqual(result.stdout.count("\n"), 1)
            return json.loads(result.stdout)

    def test_video_hardware_edits(self):
        # Compile a private coordinator with simulated SCSI responses. The
        # shipping executable has no model overrides or test environment hooks.
        work = self.mount.parent / "coordinator"
        work.mkdir()
        shutil.copytree(HERE / "src", work / "src")
        shutil.copy(HERE / "package.blood", work)
        source = (HERE / "platform.m").read_text()
        start = source.index("uint64_t ipod_video(")
        end = source.index("size_t ipod_volume(", start)
        (work / "platform.m").write_text(source[:start] + """
uint64_t ipod_video(const char *p, size_t n, char *out, size_t cap) {
    memcpy(out, getenv("MOCK_CODE"), 3);
    return 29892460544ULL;
}
""" + source[end:])
        subprocess.run(["blood", "build", "-o", "ipod"], cwd=work, check=True)
        (work / "bridge").symlink_to(CLI.with_name("bridge"))
        info = self.control / "Device/SysInfo"
        info.write_bytes(b"")
        def run(mode, request=None, code="V9M", reject=False):
            args = [work / "ipod", mode, self.mount]
            if request is not None:
                self.manifest.write_text(json.dumps(request))
                args.append(self.manifest)
            r = subprocess.run(args, env={**os.environ, "MOCK_CODE":code}, capture_output=True)
            self.assertEqual(bool(r.returncode), reject, r.stderr)
            self.assertEqual(info.read_bytes(), b"")
            if mode == "library":
                return json.loads(r.stdout)
        for code in ("XXX", "WEE", "V9R"):
            self.assertFalse(run("library", code=code)["writable"])
        initial = run("library")
        self.assertEqual((initial["model"], initial["writable"]), ("MA446", True))
        rename = dict(token=initial["token"], name="Road Trip", remove=[])
        run("manage", rename, code="XXX", reject=True)
        run("manage", rename)
        renamed = run("library")
        self.assertEqual(renamed["name"], "Road Trip")
        song = dict(self.row, path=str(HERE.parent / "audio/fixtures/silence.m4a"))
        run("sync", dict(token=renamed["token"], tracks=[song, dict(song, id="43", title="Retained")]))
        synced = run("library")
        self.assertEqual(len(synced["tracks"]), 2)
        removed = next(t["uid"] for t in synced["tracks"] if t["id"] == "42")
        run("manage", dict(token=synced["token"], name="", remove=[removed]))
        final = run("library")
        self.assertEqual((final["name"], [t["id"] for t in final["tracks"]]), ("Road Trip", ["43"]))
        self.assertEqual(final["tracks"][0]["artwork"], 1)

    def test_media_and_unknown_model(self):
        self.cli("sync", [self.row])
        library = self.cli("library")
        self.assertEqual((library["name"], library["model"], library["writable"]), ("Test", "MA446", True))
        t, = library["tracks"]
        self.assertEqual(t["id"], "42")
        info = self.control / "Device/SysInfo"
        info.write_bytes(b"")
        def snapshot():
            return {p: (p.stat().st_mtime_ns, p.read_bytes() if p.is_file() else None)
                    for p in self.mount.rglob("*")}
        before = snapshot()
        library = self.cli("library")
        self.assertEqual((library["model"], library["writable"]), ("iPod", False))
        self.assertEqual(library["tracks"], [t])
        self.cli("manage", dict(token=library["token"], name="Oops", remove=[]), fails=True)
        for cmd in ("art", "audio"):
            dest = self.mount.parent / cmd
            args = [CLI, cmd, self.mount, t["uid"], dest]
            subprocess.run(args, check=True)
            data = dest.read_bytes()
            if cmd == "art":
                self.assertTrue(data.startswith(b"\xff\xd8"))
            else:
                self.assertEqual(data, Path(self.row["path"]).read_bytes())
            for uid, path in ((t["uid"], dest), ("../", dest.with_suffix(".bad")),
                              (t["uid"], self.mount / "new")):
                self.assertNotEqual(subprocess.run(args[:3] + [uid, path], capture_output=True).returncode, 0)
            self.assertEqual(dest.read_bytes(), data)
        self.assertEqual(before, snapshot())
        info.unlink()
        self.assertFalse(self.cli("library")["writable"])
        audio = self.mount / t["location"].replace(":", "/").lstrip("/")
        audio.unlink()
        audio.symlink_to(self.row["path"])
        self.assertNotEqual(subprocess.run([CLI, "audio", self.mount, t["uid"], self.mount.parent / "bad"],
                                           capture_output=True).returncode, 0)

    def unmanaged_fixture(self, non_audio=False):
        self.cli("sync", [self.row])
        sidecar = self.db.with_name("PlexSync.json")
        sidecar.unlink()
        self.cli("sync", [dict(self.row, id="2"), dict(self.row, id="3", art="")])
        first = self.cli("inspect")[0]
        self.assertEqual(first["id"], "")
        old = self.mount / first["location"].replace(":", "/").lstrip("/")
        new = self.control / ("Music/F00/ABCD.txt" if non_audio else "Music/F00/ABCD.M4A")
        new.parent.mkdir(exist_ok=True)
        old.rename(new)
        command = "non-audio" if non_audio else "playlist"
        subprocess.run([HERE / ".build/bridge-test", command, self.mount], check=True)
        return new

    def test_add_only_new_ids(self):
        self.unmanaged_fixture()
        before = self.cli("library")
        token = before["token"]
        sidecar = self.db.with_name("PlexSync.json")
        owners = json.loads(sidecar.read_bytes())
        backup = self.control / BACKUP
        inode = backup.stat().st_ino
        audio = [self.mount / t["location"].replace(":", "/").lstrip("/") for t in before["tracks"]]
        original = [(p.stat().st_ino, p.read_bytes()) for p in audio]
        new = dict(self.row, id="4", title="Added")
        conflict = dict(self.row, id="2", title="Should never replace")
        self.cli("add", [], token=token)
        self.cli("add", [new, conflict], token=token, fails=True)
        self.cli("add", [new, new], token=token, fails=True)
        self.cli("add", [new], token="stale", fails=True)
        self.assertEqual(before, self.cli("library"))
        self.assertEqual(inode, backup.stat().st_ino)
        self.assertFalse((self.control / ".plex-sync-pending").exists())
        self.cli("add", [new, dict(new, id="5", art="")], token=token)
        after = self.cli("library")
        self.assertEqual(after["name"], before["name"])
        self.assertEqual(after["playlists"], before["playlists"])
        self.assertEqual(after["tracks"][:-2], before["tracks"])
        self.assertEqual([(t["id"], t["artwork"]) for t in after["tracks"][-2:]], [("4", 1), ("5", 0)])
        self.assertEqual(original, [(p.stat().st_ino, p.read_bytes()) for p in audio])
        updated = json.loads(sidecar.read_bytes())
        self.assertEqual({uid: updated[uid] for uid in owners}, owners)
        self.assertEqual(json.loads((backup / "journal.json").read_bytes())["remove"], [])
        self.cli("add", [new], token=after["token"], fails=True)
        self.assertEqual(after, self.cli("library"))
        backup.rename(self.control / ".plex-sync-pending")
        self.cli("recover")
        self.assertEqual(before["tracks"], self.cli("library")["tracks"])
        self.assertEqual(owners, json.loads(sidecar.read_bytes()))

    def stream_args(self, ids, token, **options):
        self.manifest.write_text(json.dumps(dict(ids=ids, token=token, **options)))
        return [CLI, "stream", self.mount, self.manifest]

    def test_stream_playlists_and_recovery(self):
        self.unmanaged_fixture()
        before = self.cli("library")
        edits = [dict(title="Mix 🎧", ids=["42", "3", "42", "2"]), dict(title="Empty", ids=[])]
        args = self.stream_args(["42"], before["token"], playlists=edits)
        data = json.dumps(dict(slots=[0], tracks=[self.row])).encode() + b"\ncommit\n"
        result = subprocess.run(args, input=data, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, b"staged\n")
        created = self.cli("library")
        uids = {t["id"]: t["uid"] for t in created["tracks"]}
        def expected(edit):
            return dict(title=edit["title"], ids=[uids[i] for i in edit["ids"]], editable=True)
        self.assertEqual(created["playlists"], before["playlists"] + list(map(expected, edits)))
        args = self.stream_args([], created["token"], playlists=[edits[0]])
        result = subprocess.run(args, input=b"commit\n", capture_output=True, timeout=30)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.cli("library"), created)
        db = self.db.read_bytes()
        edits = [dict(title="Another", ids=["2"]), dict(title="Mix 🎧", ids=["2", "2", "3"], replace=True)]
        args = self.stream_args([], created["token"], playlists=edits)
        result = subprocess.run(args, input=b"commit\n", capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, b"")
        changed = self.cli("library")
        self.assertEqual(changed["tracks"], created["tracks"])
        self.assertEqual(changed["playlists"], before["playlists"] + [
            expected(edits[1]), created["playlists"][-1], expected(edits[0])])
        backup = self.control / BACKUP
        self.assertEqual((backup / "old/iTunes/iTunesDB").read_bytes(), db)
        backup.rename(self.control / ".plex-sync-pending")
        self.cli("recover")
        self.assertEqual(self.db.read_bytes(), db)
        self.assertEqual(self.cli("library")["playlists"], created["playlists"])

    def test_stream_playlist_guardrails(self):
        self.cli("add", [self.row])
        subprocess.run([HERE / ".build/bridge-test", "protected-lists", self.mount], check=True)
        before = self.cli("library")
        self.assertEqual([p["title"] for p in before["playlists"]],
                         ["Smart", "Podcasts", "Same", "Same", before["name"]])
        self.assertFalse(any(p["editable"] for p in before["playlists"]))
        backup = (self.control / BACKUP).stat().st_ino
        token = before["token"]
        good = dict(title="Mix", ids=["42"])
        invalid = [[], [good, good], [dict(good, replace=True)], [dict(good, replace=1)],
                   [dict(title="Missing")], [dict(good, ids=["42", "unknown"])],
                   [dict(good, ids=[before["tracks"][0]["uid"]])], [dict(good, ids=[42])],
                   [dict(good, ids=[""])], [dict(good, title=" ")], [dict(good, title="a\0b")]]
        for title in ("Smart", "Podcasts", "Same", before["name"]):
            for replace in (False, True):
                invalid.append([dict(good, title=title, replace=replace)])
        cases = [(lists, token, b"commit\n") for lists in invalid]
        cases.extend([([good], "stale", b"commit\n"), ([good], token, b"cancel\n"), ([good], token, b"")])
        for lists, review, data in cases:
            with self.subTest(lists=lists, data=data):
                result = subprocess.run(self.stream_args([], review, playlists=lists), input=data,
                                        capture_output=True, timeout=30)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertFalse((self.control / ".plex-sync-pending").exists())
                self.assertEqual((self.control / BACKUP).stat().st_ino, backup)
                self.assertEqual(self.cli("library"), before)

    def stage(self, child, slots, tracks):
        child.stdin.write(json.dumps(dict(slots=slots, tracks=tracks)).encode() + b"\n")
        child.stdin.flush()
        self.assertTrue(select.select([child.stdout], [], [], 15)[0], "No staging acknowledgment")
        self.assertEqual(child.stdout.readline(), b"staged\n")

    def test_stream_reordered_commit(self):
        self.unmanaged_fixture()
        before = self.cli("library")
        ids = ["4", "5", "6"]
        rows = [dict(self.row, id=id, title=id) for id in ids]
        args = self.stream_args(ids, before["token"])
        pending = self.control / ".plex-sync-pending"
        with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            self.stage(child, [2, 0], [rows[2], rows[0]])
            self.cli("inspect", fails=True)
            self.stage(child, [1], [rows[1]])
            inodes = [(pending / f"slot-{i}.m4a").stat().st_ino for i in range(3)]
            Path(self.row["path"]).unlink()
            Path(self.row["art"]).unlink()
            out, err = child.communicate(b"commit\n", timeout=30)
            self.assertEqual(child.returncode, 0, err)
            self.assertEqual(out, b"")
        after = self.cli("library")
        self.assertEqual(after["playlists"], before["playlists"])
        self.assertEqual(after["tracks"][:-3], before["tracks"])
        added = after["tracks"][-3:]
        self.assertEqual([t["id"] for t in added], ids)
        for track, inode in zip(added, inodes):
            path = self.mount / track["location"].replace(":", "/").lstrip("/")
            self.assertEqual(path.stat().st_ino, inode)
            self.assertEqual(track["artwork"], 1)
        (self.control / BACKUP).rename(pending)
        self.cli("recover")
        self.assertEqual(self.cli("inspect"), before["tracks"])

    def test_stream_cancel_eof_and_invalid(self):
        self.cli("add", [dict(self.row, id="1")])
        before = self.cli("library")
        backup = (self.control / BACKUP).stat().st_ino
        ids = ["42", "43"]
        line = json.dumps(dict(slots=[0], tracks=[self.row])).encode() + b"\n"
        for plan, token, data, output in [
            (ids, "stale", line, b""),
            (["42", "42"], before["token"], line, b""),
            (["42", "1"], before["token"], line, b""),
            (ids, before["token"], line + b"cancel\n", b"staged\n"),
            (ids, before["token"], line, b"staged\n"),
            (ids, before["token"], line + b"commit\n", b"staged\n"),
            (ids, before["token"], line + line, b"staged\n"),
            (ids, before["token"], line.replace(b"[0]", b"[1]"), b""),
            (ids, before["token"], line.replace(b"[0]", b"[2]"), b""),
            (["42"], before["token"], line + b"commit", b"staged\n"),
        ]:
            result = subprocess.run(self.stream_args(plan, token), input=data, capture_output=True, timeout=30)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, output, result.stderr)
            self.assertFalse((self.control / ".plex-sync-pending").exists())
            self.assertEqual(self.cli("library"), before)
            self.assertEqual((self.control / BACKUP).stat().st_ino, backup)

    def test_stream_rechecks_token_and_handles_broken_pipe(self):
        original = self.db.read_bytes()
        token = self.review()
        args = self.stream_args(["42"], token)
        with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            self.stage(child, [0], [self.row])
            self.db.write_bytes(original + b"changed")
            out, err = child.communicate(b"commit\n", timeout=30)
            self.assertNotEqual(child.returncode, 0)
            self.assertIn(b"iPod changed", err)
            self.assertEqual(out, b"")
        self.assertEqual(self.db.read_bytes(), original + b"changed")
        self.db.write_bytes(original)
        self.assertEqual(self.review(), token)
        with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            child.stdout.close()
            child.stdin.write(json.dumps(dict(slots=[0], tracks=[self.row])).encode() + b"\ncommit\n")
            child.stdin.close()
            self.assertGreater(child.wait(timeout=30), 0)
        self.assertEqual(self.review(), token)
        self.assertFalse((self.control / ".plex-sync-pending").exists())
        self.assertFalse((self.control / BACKUP).exists())

    def test_add_pair_partial_write_and_retry(self):
        limit = 1024 * 1024
        def limit_writes():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

        rows = []
        for i, size in enumerate((limit - 1, limit + 1, 17)):
            src = self.mount.parent / f"track{i}.m4a"
            src.write_bytes(bytes([i]) * size)
            rows.append(dict(self.row, id=str(i + 1), path=str(src), art=""))
        token = self.review()
        before = self.db.read_bytes()
        self.manifest.write_text(json.dumps(dict(token=token, tracks=rows)))
        result = subprocess.run([CLI, "add", self.mount, self.manifest], capture_output=True,
                                preexec_fn=limit_writes, timeout=120)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(os.strerror(errno.EFBIG).encode(), result.stderr)
        self.assertEqual(before, self.db.read_bytes())
        reviewed = self.review()
        self.assertNotEqual(token, reviewed)
        self.assertFalse((self.control / ".plex-sync-pending").exists())
        self.assertFalse((self.control / BACKUP).exists())
        self.assertFalse(self.db.with_name("PlexSync.json").exists())
        self.assertFalse(list((self.control / "Music").rglob("*.m4a")))

        # Recovery rotates the generation. Retry with a fresh review.
        self.cli("add", rows, token=reviewed)
        tracks = self.cli("inspect")
        self.assertEqual(len(tracks), len(rows))
        for row, track in zip(rows, tracks):
            self.assertEqual(track["id"], row["id"])
            dst = self.mount / track["location"].replace(":", "/").lstrip("/")
            self.assertEqual(dst.read_bytes(), Path(row["path"]).read_bytes())

    def test_manage_refuses_non_audio(self):
        path = self.unmanaged_fixture(non_audio=True)
        library = self.cli("library")
        uid = library["tracks"][0]["uid"]
        request = dict(token=library["token"], remove=[uid], name="")
        self.assertIn("Unsupported audio extension", self.cli("manage", request, fails=True))
        self.assertEqual(path.read_bytes(), Path(self.row["path"]).read_bytes())
        self.assertEqual(library, self.cli("library"))
        self.assertFalse((self.control / ".plex-sync-pending").exists())

    def playlist_fault_cli(self):
        # Intercept only the staged readback. The live and staged databases
        # are still created, edited and parsed by the real bridge.
        cli = self.mount.parent / "ipod"
        shutil.copy2(CLI, cli)
        shim = cli.with_name("bridge")
        shim.write_text(f"""#!{sys.executable}
import json, os, subprocess, sys
args = [{str(CLI.with_name('bridge'))!r}, *sys.argv[1:]]
if sys.argv[1] != 'inspect' or not sys.argv[2].endswith('/.plex-sync-pending'):
    os.execv(args[0], args)
data = json.loads(subprocess.check_output(args))
lists = data['playlists']
fault = os.environ['PLAYLIST_FAULT']
if fault == 'title': lists[0]['title'] += '!'
if fault == 'order': lists.reverse()
if fault == 'missing': lists.pop()
if fault == 'members': lists[0]['ids'].reverse()
if fault == 'duplicate': lists[1]['ids'].pop()
if fault == 'extra': lists[0]['ids'].append(lists[0]['ids'][0])
print(json.dumps(data))
""")
        shim.chmod(0o700)
        return cli

    def test_stream_rejects_staged_playlist_changes(self):
        self.unmanaged_fixture()
        cli = self.playlist_fault_cli()
        before = self.db.read_bytes()
        backup = (self.control / BACKUP).stat().st_ino
        edits = [dict(title="Favorites", ids=["2", "3", "3"], replace=True)]
        for fault in ("title", "order", "missing", "members", "duplicate", "extra"):
            with self.subTest(fault=fault):
                args = self.stream_args([], self.review(), playlists=edits)
                result = subprocess.run([cli, *args[1:]], input=b"commit\n", capture_output=True,
                                        env=dict(os.environ, PLAYLIST_FAULT=fault), timeout=30)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(b"Staged playlist", result.stderr)
                self.assertEqual(before, self.db.read_bytes())
                self.assertEqual(backup, (self.control / BACKUP).stat().st_ino)
                self.assertFalse((self.control / ".plex-sync-pending").exists())

    def test_manage_rejects_staged_playlist_changes(self):
        audio = self.unmanaged_fixture()
        cli = self.playlist_fault_cli()
        before = self.db.read_bytes()
        backup = (self.control / BACKUP).stat().st_ino
        for fault in ("title", "order", "missing", "members", "duplicate", "extra"):
            with self.subTest(fault=fault):
                library = self.cli("library")
                request = dict(token=library["token"], remove=[library["tracks"][0]["uid"]], name="")
                self.manifest.write_text(json.dumps(request))
                result = subprocess.run([cli, "manage", self.mount, self.manifest], capture_output=True,
                                        env=dict(os.environ, PLAYLIST_FAULT=fault))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(b"Staged playlist", result.stderr)
                self.assertEqual(before, self.db.read_bytes())
                self.assertEqual(backup, (self.control / BACKUP).stat().st_ino)
                self.assertTrue(audio.is_file())
                self.assertFalse((self.control / ".plex-sync-pending").exists())

    def test_manage_and_rollback(self):
        new = self.unmanaged_fixture()
        sidecar = self.db.with_name("PlexSync.json")
        library = self.cli("library")
        before = self.db.read_bytes()
        owners = json.loads(sidecar.read_bytes())
        tracks = {t["id"]: t for t in library["tracks"]}
        unmanaged = tracks[""]["uid"]
        ids = [t["uid"] for t in library["tracks"]]
        self.assertEqual(library["playlists"], [dict(title="Favorites", ids=ids, editable=True),
            dict(title="Repeat", ids=[u for u in reversed(ids) for _ in range(2)], editable=True)])
        dest = self.mount.parent / "unmanaged"
        subprocess.run([CLI, "audio", self.mount, unmanaged, dest], check=True)
        self.assertEqual(dest.read_bytes(), new.read_bytes())
        request = dict(token=library["token"], remove=[unmanaged, tracks["2"]["uid"]], name="Café")
        for invalid in (dict(token=""), dict(remove=["bad"]), dict(remove=[unmanaged, unmanaged])):
            self.cli("manage", dict(request, **invalid), fails=True)
        self.assertEqual(before, self.db.read_bytes())
        self.cli("manage", request)
        current = self.cli("library")
        self.assertEqual(current["name"], "Café")
        self.assertEqual(current["tracks"], [tracks["3"]])
        uid = tracks["3"]["uid"]
        self.assertEqual(current["playlists"], [dict(title="Favorites", ids=[uid], editable=True),
                                               dict(title="Repeat", ids=[uid, uid], editable=True)])
        self.assertEqual(json.loads(sidecar.read_bytes()), {uid: owners[uid]})
        self.cli("manage", request, fails=True)
        backup = self.control / BACKUP
        for key in ("", "2"):
            relative = tracks[key]["location"].split(":", 2)[2].replace(":", "/")
            self.assertFalse((self.control / relative).exists())
            self.assertTrue((backup / "old" / relative).is_file())
        backup.rename(self.control / ".plex-sync-pending")
        self.cli("recover")
        self.assertEqual(before, self.db.read_bytes())
        self.assertEqual(library["tracks"], self.cli("library")["tracks"])

    def test_review_required_under_lock(self):
        first = self.review()
        self.assertEqual(first, subprocess.check_output([CLI, "identity", self.mount], text=True))
        for invalid in ([self.row], [], {"tracks": [self.row]}, {"token": first}):
            self.manifest.write_text(json.dumps(invalid))
            result = subprocess.run([CLI, "sync", self.mount, self.manifest], capture_output=True)
            self.assertNotEqual(result.returncode, 0)
        self.assertEqual(first, self.review())
        self.assertFalse(list(self.control.glob(".plex-sync-*")))
        self.cli("sync", [self.row], token=first)
        current = self.review()
        before = self.db.read_bytes()
        sidecar = self.db.with_name("PlexSync.json")
        backup = self.control / BACKUP
        inode = backup.stat().st_ino
        for token in (first, "wrong:" + current.split(":", 1)[1], ""):
            self.assertIn("Review", self.cli("sync", [], fails=True, token=token))
        sidecar.write_bytes(sidecar.read_bytes() + b"\n")
        self.assertIn("Review", self.cli("sync", [], fails=True, token=current))
        self.manifest.write_text("[]")
        self.assertNotEqual(subprocess.run([CLI, "sync", self.mount, self.manifest],
                                           capture_output=True).returncode, 0)
        self.assertEqual(before, self.db.read_bytes())
        self.assertEqual(inode, backup.stat().st_ino)
        self.assertFalse((self.control / ".plex-sync-pending").exists())

    def test_bounded_and_substituted_inputs(self):
        original = self.db.read_bytes()
        token = self.review()
        request = json.dumps(dict(token=token, tracks=[self.row]))

        def rejected(*args):
            result = subprocess.run(args, capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 1, result.stderr)

        def oversized(path, mib):
            with path.open("wb") as stream:
                stream.truncate(mib * 1024 * 1024 + 1)

        target = self.mount / "target"
        target.write_text(request)
        sync = [CLI, "sync", self.mount, self.manifest]
        write = [CLI.with_name("bridge"), "write", self.mount, self.manifest]
        for kind in ("link", "fifo", "oversized"):
            if kind == "link":
                self.manifest.symlink_to(target)
            elif kind == "fifo":
                os.mkfifo(self.manifest)
            else:
                oversized(self.manifest, 64)
            rejected(*sync)
            rejected(*write)
            self.manifest.unlink()
        self.assertEqual(target.read_text(), request)
        art = self.mount / "art.jpg"
        art.symlink_to(self.row["art"])
        self.cli("sync", [dict(self.row, art=str(art))], fails=True, token=token)
        art.unlink()
        oversized(art, 32)
        self.cli("sync", [dict(self.row, art=str(art))], fails=True, token=token)
        sidecar = self.db.with_name("PlexSync.json")
        oversized(sidecar, 64)
        rejected(CLI, "identity", self.mount)
        rejected(CLI, "inspect", self.mount)
        sidecar.unlink()
        self.assertEqual(self.db.read_bytes(), original)
        self.assertFalse(list(self.control.glob(".plex-sync-*")))
        # More than two hashing buffers and a short tail.
        data = original + bytes(524289)
        self.db.write_bytes(data)
        token = subprocess.check_output([CLI, "identity", self.mount], text=True)
        self.assertEqual(token.split(":")[1], hashlib.sha256(data).hexdigest())
        oversized(self.db, 512)
        rejected(CLI, "identity", self.mount)
        rejected(CLI, "inspect", self.mount)

    def test_bounded_recovery_inputs(self):
        pending = self.control / ".plex-sync-pending"
        pending.mkdir()
        marker = pending / "format"
        marker.write_text("plex-sync-1x")
        self.cli("recover", fails=True)
        marker.write_text("plex-sync-1")
        journal = pending / "journal.json"
        with journal.open("wb") as stream:
            stream.truncate(64 * 1024 * 1024 + 1)
        self.cli("recover", fails=True)
        self.assertTrue(journal.exists())
        journal.unlink()
        generation = self.control / ".plex-sync-generation"
        generation.write_text("plex-sync-1:" + "0" * 65)
        self.cli("recover", fails=True)
        self.assertEqual(generation.stat().st_size, 77)
        self.assertTrue(marker.exists())

    def test_marker_write_failure(self):
        def fail_writes():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (4, 4))

        token = self.review()
        self.manifest.write_text(json.dumps(dict(token=token, tracks=[self.row])))
        result = subprocess.run([CLI, "sync", self.mount, self.manifest], capture_output=True,
                                preexec_fn=fail_writes)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(os.strerror(errno.EFBIG).encode(), result.stderr)
        self.assertFalse(list(self.control.glob(".plex-sync-*")))
        self.assertEqual(token, self.review())
        self.cli("sync", [self.row], token=token)

    def test_rotation_interruptions(self):
        self.cli("sync", [self.row])
        token = self.review()
        original = self.db.read_bytes()
        backup = self.control / BACKUP
        previous = self.mount / "previous"
        shutil.copytree(backup, previous)
        self.cli("sync", [])
        # Interrupt just after stashing the old backup, before commit.
        pending = self.control / ".plex-sync-pending"
        backup.rename(pending)
        previous.rename(pending / "previous")
        old = (pending / "previous/old/iTunes/iTunesDB").read_bytes()
        self.assertIn("recover", self.cli("sync", [], fails=True, token=token))
        self.assertTrue(pending.exists())
        self.cli("recover")
        self.assertEqual(original, self.db.read_bytes())
        self.assertEqual(old, (backup / "old/iTunes/iTunesDB").read_bytes())
        self.assertNotEqual(token, self.review())
        self.assertIn("Review", self.cli("sync", [], fails=True, token=token))
        # The new backup remains valid if pruning dies after unlinking format.
        shutil.copytree(backup, previous)
        self.cli("sync", [])
        previous.rename(backup / "previous")
        (backup / "previous/format").unlink()
        self.cli("sync", [self.row])
        self.assertFalse((backup / "previous").exists())
        self.assertEqual(self.cli("inspect")[0]["id"], "42")

    def test_roundtrip(self):
        self.assertEqual(self.cli("inspect"), [])
        self.cli("sync", [self.row])
        t, = self.cli("inspect")
        self.assertTrue(t["artwork"])
        self.assertTrue(list((self.control / "Artwork").glob("*.ithmb")))
        for k in self.row.keys() - {"path", "art"}:
            self.assertEqual(t[k], self.row[k])
        audio = self.mount / t["location"].replace(":", "/").lstrip("/")
        inode = audio.stat().st_ino
        before = self.db.stat().st_ino
        del self.row["path"]
        self.cli("sync", [self.row])
        self.assertEqual(before, self.db.stat().st_ino)
        self.row.update(title="New title", art="")
        self.cli("sync", [self.row])
        self.assertEqual(inode, audio.stat().st_ino)
        self.assertEqual("New title", self.cli("inspect")[0]["title"])
        self.cli("sync", [])
        self.assertFalse(audio.exists())
        self.assertEqual([], self.cli("inspect"))
        backup = self.control / BACKUP / "old"
        self.assertTrue((backup / audio.relative_to(self.control)).is_file())
        self.assertTrue((backup / "iTunes/iTunesDB").is_file())

    def test_unmanaged_and_rejection(self):
        self.cli("sync", [self.row])
        (self.control / "iTunes/PlexSync.json").unlink()
        self.cli("sync", [dict(self.row, id="2", art="")])
        self.cli("sync", [])
        t, = self.cli("inspect")
        self.assertEqual(t["id"], "")
        self.assertTrue(t["artwork"])
        before = self.db.read_bytes()
        for rows in [[self.row, self.row], [dict(self.row, path="")],
                     [dict(self.row, art=self.row["path"])], {}]:
            self.cli("sync", rows, fails=True)
            self.assertEqual(before, self.db.read_bytes())
        (self.control / "Device/SysInfo").write_text("ModelNumStr: MA002\n")
        self.cli("sync", [], fails=True)

    def test_crash_recovery(self):
        self.cli("sync", [self.row])
        before = self.db.read_bytes()
        self.cli("sync", [dict(self.row, id="43")])
        # Reverse only the commit rename, recreating the exact on-disk state
        # after all live moves and before the transaction was committed.
        (self.control / BACKUP).rename(self.control / ".plex-sync-pending")
        self.cli("inspect", fails=True)
        self.cli("recover")
        self.cli("recover")
        self.assertEqual(before, self.db.read_bytes())
        self.assertEqual(["42"], [t["id"] for t in self.cli("inspect")])
        self.assertEqual(1, len(list(self.control.glob("Music/*/*.m4a"))))

    def test_recovery_validates_audio_ownership_before_moving(self):
        self.cli("sync", [self.row])
        original = self.db.read_bytes()
        self.cli("sync", [dict(self.row, id="43")])
        installed = self.db.read_bytes()
        pending = self.control / ".plex-sync-pending"
        (self.control / BACKUP).rename(pending)
        journal = pending / "journal.json"
        plan = json.loads(journal.read_bytes())
        unrelated = self.control / "Music/F00/P1234567.mp3"
        unrelated.parent.mkdir(exist_ok=True)
        unrelated.write_bytes(b"unmanaged")
        journal.write_text(json.dumps(dict(plan, add=["Music/F00/P1234567.mp3"])))
        self.cli("recover", fails=True)
        self.assertEqual(unrelated.read_bytes(), b"unmanaged")
        self.assertEqual(installed, self.db.read_bytes())
        journal.unlink()
        self.cli("recover", fails=True)
        self.assertTrue((pending / "old/iTunes/iTunesDB").exists())
        # A legacy journal and a rollback already partway through directory
        # restoration must both remain recoverable.
        plan.pop("hadArtwork", None)
        journal.write_text(json.dumps(plan))
        (self.control / "iTunes").rename(pending / "iPod_Control/iTunes")
        self.cli("recover")
        self.assertEqual(original, self.db.read_bytes())
        self.assertEqual(unrelated.read_bytes(), b"unmanaged")

    def test_stale_or_duplicate_sidecar(self):
        self.cli("sync", [self.row, dict(self.row, id="43", art="")])
        before = self.db.read_bytes()
        sidecar = self.control / "iTunes/PlexSync.json"
        records = json.loads(sidecar.read_bytes())
        uid, other = records
        stale = dict(records)
        stale["0"] = stale.pop(uid)
        duplicate = dict(records)
        duplicate[uid] = dict(records[uid], id=records[other]["id"])
        for data in (stale, duplicate):
            sidecar.write_text(json.dumps(data))
            self.cli("inspect", fails=True)
            self.cli("sync", [], fails=True)
            self.assertEqual(self.db.read_bytes(), before)
            self.assertFalse((self.control / ".plex-sync-pending").exists())
            self.assertEqual(2, len(list(self.control.glob("Music/*/*.m4a"))))

    def test_read_only_and_lock(self):
        (self.control / "Artwork").rename(self.mount / "saved")
        self.assertEqual(self.cli("inspect"), [])
        self.assertFalse((self.control / "Artwork").exists())
        fd = os.open(self.control, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            self.cli("sync", [self.row], fails=True)
        finally:
            os.close(fd)
        (self.control / "Artwork").symlink_to(self.mount / "saved")
        self.cli("sync", [self.row], fails=True)

    def test_manifest_types_and_ownership(self):
        self.cli("sync", [self.row])
        before = self.db.read_bytes()
        for key, value in [("title", "\0"), ("artist", None), ("id", " "),
                           ("disc", -1), ("duration", 2**31), ("year", True),
                           ("number", 1.75)]:
            self.cli("sync", [dict(self.row, **{key: value})], fails=True)
        t, = self.cli("inspect")
        audio = self.mount / t["location"].replace(":", "/").lstrip("/")
        audio.write_bytes(b"short")
        self.cli("sync", [], fails=True)
        sidecar = self.control / "iTunes/PlexSync.json"
        index = json.loads(sidecar.read_bytes())
        index[t["uid"]]["location"] = ":another:path"
        sidecar.write_text(json.dumps(index))
        self.cli("inspect", fails=True)
        self.assertEqual(before, self.db.read_bytes())

    def test_recovery_refuses_unknown_or_unsafe_data(self):
        pending = self.control / ".plex-sync-pending"
        pending.mkdir()
        marker = pending / "format"
        marker.write_text("unknown")
        self.cli("recover", fails=True)
        self.assertTrue(marker.exists())
        marker.write_text("plex-sync-1")
        before = self.db.read_bytes()
        old = pending / "old"
        old.mkdir()
        impostor = old / "._Music"
        impostor.write_bytes(b"unrestored user file")
        self.cli("recover", fails=True)
        self.assertTrue(impostor.exists())
        impostor.unlink()
        (pending / "journal.json").write_text('{"add":[],"remove":[]}')
        self.cli("recover", fails=True)
        self.assertEqual(before, self.db.read_bytes())
        (pending / "iPod_Control/Device").mkdir(parents=True)
        (pending / "iPod_Control/iTunes").mkdir()
        (pending / "iPod_Control/iTunes/iTunesDB").write_bytes(before)
        (pending / "journal.json").write_text(json.dumps({
            "add": [], "remove": ["../../iTunes/iTunesDB"]}))
        self.cli("recover", fails=True)
        self.assertEqual(before, self.db.read_bytes())
        self.assertTrue(marker.exists())

    def test_rollback_and_backup_guard(self):
        backup = self.control / BACKUP
        backup.mkdir()
        marker = backup / "format"
        marker.write_text("unrelated folder")
        before = self.db.read_bytes()
        self.cli("sync", [self.row], fails=True)
        self.assertEqual(marker.read_text(), "unrelated folder")
        self.assertEqual(before, self.db.read_bytes())
        self.assertFalse((self.control / ".plex-sync-pending").exists())
        self.assertFalse(list(self.control.glob("Music/*/*.m4a")))


if __name__ == "__main__":
    unittest.main()
