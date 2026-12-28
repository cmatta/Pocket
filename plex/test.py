"""Exercise the helper as a subprocess with fake Plex responses only."""
import base64
import fcntl
import json
import os
import select
import shutil
import struct
from contextlib import contextmanager, ExitStack
from pathlib import Path
import subprocess
import tempfile
import time
import urllib.parse
import zlib
import wave

here = Path(__file__).resolve().parent
server = "https://pms.example:32400"
user = '<user id="42" authenticationToken="switched"/>'
art = "/library/metadata/9/thumb/123"
part = "/library/parts/99/123/file.flac"
original = part + "?stripTags=0"
track = dict(type="track", ratingKey="12", title="Test", grandparentTitle="Band",
             parentTitle="Record", parentRatingKey="10", originalTitle="Singer", parentYear=2020, parentIndex=1,
             index=2, duration=189000, Genre=[dict(tag="Rock")], parentThumb=art,
             librarySectionID=7, Media=[dict(Part=[dict(key=part)])])
routes = {
    "POST https://plex.tv/api/v2/pins?strong=true -": dict(id=1, code="abc"),
    "GET https://plex.tv/api/v2/pins/1?code=abc -": dict(authToken="admin"),
    "GET https://plex.tv/api/home/users admin": '<MediaContainer><User id="42" title="Home" protected="1"/></MediaContainer>',
    "POST https://plex.tv/api/home/users/42/switch?pin=0000 admin": user,
    "POST https://plex.tv/api/home/users/42/switch admin": user,
    "GET https://plex.tv/api/v2/resources?includeHttps=1&includeRelay=1 switched": [
        dict(provides="server", name="NAS", clientIdentifier="machine", accessToken="access",
             connections=[dict(uri="http://unsafe"), dict(uri="https://offline"), dict(uri=server)])],
    f"GET {server}/library/sections access": dict(MediaContainer=dict(Directory=[
        dict(type="movie", key=1), dict(type="artist", key=7, title="Music"),
        dict(type="artist", key=8, title="Other")])),
    f"GET {server}/library/metadata/12 access": dict(MediaContainer=dict(Metadata=[track])),
    f"GET {server}{part} access": "original",
    f"GET {server}{original} access": "original",
    f"GET {server}{art} access": dict(base64="iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="),
}


def page(path, rows, start=0, total=None):
    sep = "&" if "?" in path else "?"
    url = f"{server}{path}{sep}X-Plex-Container-Start={start}&X-Plex-Container-Size=500"
    routes[f"GET {url} access"] = dict(MediaContainer=dict(
        Metadata=rows, offset=start, totalSize=total or len(rows)))
    return f"GET {url} access"


album_route = page("/library/sections/7/all?type=9", [
    dict(ratingKey=9, year=2003, thumb=art, Genre=[dict(tag="Jazz")])])
path = "/library/sections/7/all?type=10&includeGuids=0"
track_route = page(path, [track], total=3)
artist_thumb = "/library/metadata/7/thumb"
routes[f"GET {server}{artist_thumb} access"] = routes[f"GET {server}{art} access"]
page(path, [dict(type="track", ratingKey="15", parentRatingKey=9, parentTitle="Record"),
            dict(type="track", ratingKey="16", grandparentThumb=artist_thumb,
                 thumb="https://untrusted.example/foo")], start=1, total=3)
playlist_route = page("/playlists?playlistType=audio", [
    dict(playlistType="audio", ratingKey=6, title="Mix", composite="/playlists/6/composite/1"),
    dict(playlistType="audio", ratingKey=7, title="Private")])
items_route = page("/playlists/6/items", [dict(type="track", ratingKey=k) for k in [15, 12, 999, 12]])
private_route = page("/playlists/7/items", [])
routes[private_route] = dict(httpStatus=403)


def run(*args, line="", fail=False, progress=None, timeout=10):
    p = subprocess.run([here / "plex-mock", *args], input=line, text=True,
                       capture_output=True, env=dict(os.environ, MOCK_DIR=str(root),
                       POCKET_PROGRESS="1" if progress is not None else "0"), timeout=timeout)
    assert (p.returncode == 1 if fail else p.returncode == 0), (args, p.stderr)
    assert all(secret not in p.stdout + p.stderr for secret in ["admin", "switched", "0000", "9999"])
    updates = [s.removeprefix("POCKET_PROGRESS:") for s in p.stderr.splitlines() if s.startswith("POCKET_PROGRESS:")]
    if progress is None:
        assert not updates
    else:
        progress.extend(updates)
    if fail:
        assert p.stderr and not p.stdout
    elif p.stdout:
        return json.loads(p.stdout)


def fixtures(overrides=None):
    (root / "routes").write_text(json.dumps({**routes, **(overrides or {})}))


def scoped_id(key, scope=("42", "machine", "7")):
    return base64.urlsafe_b64encode(
        json.dumps([*scope, str(key)], separators=(",", ":")).encode()).decode()


def playlist_metadata(title, count, rating_key="66"):
    return dict(MediaContainer=dict(size=1, Metadata=[dict(
        ratingKey=rating_key, type="playlist", playlistType="audio",
        title=title, smart=False, leafCount=count)]))


def playlist_routes(title, keys, response):
    uri = "server://machine/com.plexapp.plugins.library/library/metadata/" + ",".join(keys)
    query = (f"type=audio&smart=0&title={urllib.parse.quote(title, safe='')}"
             f"&uri={urllib.parse.quote(uri, safe='')}")
    return {f"POST {server}/playlists?{query} access": response}


def playlist_lookup(keys, rows, **container):
    return {f"GET {server}/library/metadata/{','.join(keys)} access":
            dict(MediaContainer=dict(Metadata=rows, **container))}


def concurrent_sessions(track_id):
    # Hold both jobs at each request, including the retry and open range.
    url = server + original
    fixtures({f"GET {url} access": dict(interrupted=True, rangeReply=dict(
        base64="YQ==", length=1, contentRange="bytes 0-0/1"))})
    client = json.loads((root / "state").read_text())["client"].encode()
    env = dict(os.environ, MOCK_DIR=str(root), MOCK_HOLD=url, MOCK_TRACE_SESSIONS="1")
    with ExitStack() as stack:
        jobs = [stack.enter_context(subprocess.Popen(
            [here / "plex-mock", "audio", track_id, root / f"session-{i}"],
            stdin=subprocess.PIPE, stderr=subprocess.PIPE, env=env, bufsize=0)) for i in range(2)]
        try:
            sessions = {}
            for _ in range(3):
                for job in jobs:
                    assert select.select([job.stderr], [], [], 10)[0]
                    label, device, playback = job.stderr.readline().split()
                    assert label == b"session" and device == client
                    assert sessions.setdefault(job, playback) == playback
                    assert job.stderr.readline() == b"paused\n"
                assert len(set(sessions.values())) == 2
                for job in jobs:
                    job.stdin.write(b"\n")
            for i, job in enumerate(jobs):
                assert job.wait(timeout=10) == 0
                assert (root / f"session-{i}").read_bytes() == b"a"
        finally:
            for job in jobs:
                if job.poll() is None:
                    job.kill()
    fixtures()


def segmented_audio(track_id, dest):
    key = f"GET {server}{original} access"
    metadata = f"GET {server}/library/metadata/12 access"
    unit = 65536
    payload = bytes(i % 251 for i in range(9 * unit + 17))
    total = len(payload)
    sized = dict(track, Media=[dict(Part=[dict(key=part, size=str(total))])])
    lookup = dict(MediaContainer=dict(Metadata=[sized]))
    drop = dict(interrupted=True)
    segments = {}
    # A connection-lost error can arrive without a retained HTTP response.
    fixtures({key: dict(drop, noHeaders=True, retryReply=dict(base64="YQ=="),
                        rangeReply=dict(httpStatus=403))})
    run("audio", track_id, dest)
    assert dest.read_bytes() == b"a"

    def segment(start, end):
        reply = dict(contentRange=f"bytes {start}-{end-1}/{total}", length=end-start,
                     base64=base64.b64encode(payload[start:end]).decode(), etag='"v1"')
        if start:
            reply["ifRange"] = '"v1"'
        segments[f"bytes={start}-{end-1}"] = reply
        return reply

    segment(0, 2 * unit)
    # The interrupted second segment is retried at the same offset with
    # half the width. After four successes, the window grows again.
    segments[f"bytes={2*unit}-{4*unit-1}"] = dict(drop, ifRange='"v1"')
    for i in range(2, 6):
        segment(i * unit, (i+1) * unit)
    segment(6 * unit, 8 * unit)
    last = segment(8 * unit, total)
    media = dict(drop, rangeReply=drop, segments=segments)
    for info in (lookup, routes[metadata]):
        fixtures({key: media, metadata: info})
        run("audio", track_id, dest)
        assert dest.read_bytes() == payload
        assert not list(root.glob(".pocket-*"))

    # Cancelled ranges can also complete after the smaller replacement.
    late = dict(base64=base64.b64encode(b"z" * (2*unit)).decode(), etag='"v1"',
                contentRange=f"bytes {2*unit}-{4*unit-1}/{total}", mockBytes=[0]*10)
    fixtures({key: dict(media, segments={**segments, f"bytes={2*unit}-{4*unit-1}": late})})
    run("audio", track_id, dest)
    assert dest.read_bytes() == payload
    assert not list(root.glob(".pocket-*"))

    dest.write_bytes(b"keep")
    for change in (dict(etag='"v2"'), dict(etag=None), dict(length=1),
                   dict(base64=base64.b64encode(payload[8*unit:-1]).decode()),
                   dict(contentRange=f"bytes {8*unit+1}-{total-1}/{total}"),
                   dict(contentRange=f"bytes {8*unit}-{total-1}/{total+1}"),
                   dict(contentRange=last["contentRange"] + " junk")):
        bad = {**last, **change}
        if bad["etag"] is None:
            del bad["etag"]
        fixtures({key: dict(media, segments={**segments, f"bytes={8*unit}-{total-1}": bad}),
                  metadata: lookup})
        run("audio", track_id, dest, fail=True)
        assert dest.read_bytes() == b"keep"
        assert not list(root.glob(".pocket-*"))
    # Locally self-consistent but shorter than Plex's Part.size.
    short = dict(base64="YQ==", length=1)
    fixtures({metadata: lookup, key: dict(short, rangeReply=dict(short, contentRange="bytes 0-0/1"),
              segments={"bytes=0-131071": dict(short, contentRange="bytes 0-0/1")})})
    run("audio", track_id, dest, fail=True)
    assert dest.read_bytes() == b"keep"

    # If-Range can yield an entirely new 200. Replace, never concatenate.
    replacement = b"x" * total
    complete = dict(base64=base64.b64encode(replacement).decode(), etag='"v2"')
    fixtures({metadata: lookup, key: dict(media, segments={**segments, f"bytes={8*unit}-{total-1}": complete})})
    run("audio", track_id, dest)
    assert dest.read_bytes() == replacement
    assert not list(root.glob(".pocket-*"))

    state = root / "state"
    saved = state.read_bytes()
    session = json.loads(saved)
    hosts = [f"https://slow{i}.example" for i in range(6)]
    session["server"].update(urls=hosts, diverse=True)
    stalled = {key.replace(server, host): dict(short, mockBytes=[0] * 20,
               rangeReply=short) for host in hosts}
    # Four two-second probes fit. A fifth must never start, and a silent
    # alternate must never get its successful range retry.
    for index in (4, 3):
        state.write_text(json.dumps(session))
        fixtures({key: dict(httpStatus=502), **stalled,
                  key.replace(server, hosts[index]): dict(short, mockBytes=[1] * 10)})
        run("audio", track_id, dest, fail=index == 4)
        assert dest.read_bytes() == (replacement if index == 4 else b"a")
        assert not list(root.glob(".pocket-*"))
    state.write_bytes(saved)


def signin_test(preview):
    fixtures()
    state = root / "state"
    lock = root / "lock"
    loads = root / "state.loads"

    def snapshot():
        return state.read_bytes(), struct.unpack("=Q", lock.read_bytes())[0]

    def receive(p):
        assert select.select([p.stdout], [], [], 5)[0], "sign-in phase did not flush"
        line = p.stdout.readline()
        assert line.endswith(b"\n") and b"admin" not in line and b"switched" not in line
        return json.loads(line)

    @contextmanager
    def start(helper=here / "plex-mock"):
        with subprocess.Popen([helper, "signin"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=dict(os.environ, MOCK_DIR=str(root), MOCK_COUNT_LOADS="1")) as p:
            try:
                assert receive(p) == [dict(id="42", title="Home", protected=True)]
                yield p
            finally:
                if p.poll() is None:
                    p.kill()

    def libraries(p):
        p.stdin.write(b"42\n0000\n")
        p.stdin.flush()
        rows = receive(p)
        assert [r["title"] for r in rows] == ["Music — NAS", "Other — NAS"]
        return [r["id"].encode() + b"\n" for r in rows]

    def finish(p, data, success=False):
        out, err = p.communicate(data, timeout=5)
        assert p.returncode == (0 if success else 1), err
        assert not out and all(s not in err for s in (b"admin", b"switched", b"0000", b"9999"))

    run("login")
    run("library", run("profile", "42", line="\n")[0]["id"])
    saved = snapshot()
    with start():
        assert snapshot() == saved
    for data in (b"", b"42\n9999\n", b"42\n00000\n", b"42\n0000", b"42\0\n", b"42\r\n",
                 b"9" * 65 + b"\n", b"123\n"):
        with start() as p:
            finish(p, data)
        assert snapshot() == saved
    for data in (b"", b"bad\n", b"a" * 4097 + b"\n"):
        with start() as p:
            libraries(p)
            assert snapshot() == saved
            finish(p, data)
        assert snapshot() == saved
    with start() as stale, start() as current:
        first, second = libraries(current)
        assert libraries(stale) == [first, second] and snapshot() == saved
        finish(current, second, True)
        updated = snapshot()
        assert updated[1] == saved[1] + 1
        session = json.loads(updated[0])
        assert session["scope"] == ["42", "machine", "8"]
        assert not {"login", "standalone", "servers", "libraries"} & session.keys()
        finish(stale, first)
        assert snapshot() == updated
    with start() as p:
        libraries(p)
        run("logout")
        finish(p, first)
        assert not state.exists()
    assert not loads.exists()

    # A preview transaction can span a legacy login. Neither generation
    # invalidates the other and the two workers see different library scopes.
    env = dict(os.environ, MOCK_DIR=str(root), MOCK_COUNT_LOADS="1")
    with start(preview) as p:
        _, other = libraries(p)
        run("login")
        run("library", run("profile", "42", line="\n")[0]["id"])
        legacy = snapshot()
        finish(p, other, True)
    assert snapshot() == legacy
    directory = root / "preview"
    assert struct.unpack("=Q", (directory / "lock").read_bytes())[0] == 1
    assert not (directory / "state.loads").exists()
    for helper, section in ((here / "plex-mock", "7"), (preview, "8")):
        reply = subprocess.check_output([helper, "worker"], input=b'{"id":1,"args":["scope"]}\n',
                                        env=env, timeout=5)
        assert json.loads(base64.urlsafe_b64decode(json.loads(reply)["data"])) == ["42", "machine", section]
    assert loads.read_bytes() == (directory / "state.loads").read_bytes() == b"."
    loads.unlink()
    subprocess.run([preview, "logout"], env=env, timeout=5, check=True)
    assert not (directory / "state").exists() and snapshot() == legacy
    run("logout")


def discovery_test():
    resource = "GET https://plex.tv/api/v2/resources?includeHttps=1&includeRelay=1 switched"
    extra = {resource: []}
    for i in range(6):
        host = f"https://local{i}.example"
        extra[resource].append(dict(provides="server", name=f"Secret {i}", clientIdentifier=f"server{i}",
            accessToken=f"token{i}", connections=[dict(uri="http://unsafe", local=True),
                dict(uri="https://user:password@unsafe.example", local=True),
                dict(uri="https://unsafe.example?query=1"),
                dict(uri="https://relay.example", relay=True, local=True), dict(uri=server),
                dict(uri=host, local=True), dict(uri=host + "/", local=True),
                dict(uri="https://second-lan.example", local=True),
                dict(uri=host, relay=True), dict(uri="https://second-direct.example"),
                dict(uri="https://second-relay.example", relay=True)]))
        extra[f"GET {host}/library/sections token{i}"] = dict(mockDelay=.45 - .03*i,
            MediaContainer=dict(Directory=[dict(type="artist", key=7, title="Music")]))
        extra[f"GET {server}/library/sections token{i}"] = dict(MediaContainer=dict(Directory=[]))
    fixtures(extra)
    run("login")
    updates = []
    before = time.monotonic()
    found = run("profile", "42", line="\n", progress=updates)
    assert time.monotonic() - before < 1.9  # sequential delays alone add up to 2.25 s
    assert [r["title"] for r in found] == [f"Music — Secret {i}" for i in range(6)]
    saved = json.loads((root / "state").read_text())["servers"]["server0"]
    assert saved["urls"] == ["https://local0.example", server, "https://relay.example",
                             "https://second-lan.example", "https://second-direct.example",
                             "https://second-relay.example"]
    assert updates == ["Opening Plex profile…", "Finding music servers…"] + [
        f"Checking music servers ({i} of 6)…" for i in range(7)] + ["Preparing music libraries…"]
    run("logout")


def latency_test():
    state = root / "state"
    saved = state.read_bytes()
    args = ("browse", "albums", "", "0", "500", "")
    backup = album_route.replace(server, "https://offline")
    def response(title, delay):
        return dict(mockDelay=delay, MediaContainer=dict(Metadata=[
            dict(type="album", ratingKey=9, title=title)]))

    # A hedge must not abandon a valid preferred response.
    fixtures({album_route: response("Preferred", 1.1), backup: response("Late", 4)})
    updates = []
    assert run(*args, progress=updates)["rows"][0]["title"] == "Preferred"
    assert "Trying another secure Plex connection…" in updates
    assert state.read_bytes() == saved

    # Permission errors are terminal, even with a working alternative.
    fixtures({album_route: dict(httpStatus=403), backup: response("Alternate", 0)})
    run(*args, fail=True)
    fixtures({album_route: response("Slow", 6), backup: response("Alternate", .05)})
    before = time.monotonic()
    assert run(*args)["rows"][0]["title"] == "Alternate"
    assert time.monotonic() - before < 2.5
    assert json.loads(state.read_text())["server"]["url"] == "https://offline"
    state.write_bytes(saved)

    # One budget per page, even when every advertised connection stalls.
    session = json.loads(saved)
    hosts = [f"https://slow{i}.example" for i in range(12)]
    session["server"]["urls"] = hosts
    session["server"].pop("diverse", None)
    state.write_text(json.dumps(session))
    delayed = {album_route.replace(server, host): response("Late", 30) for host in [server, *hosts]}
    fixtures({**delayed, album_route.replace(server, hosts[-1]): response("Last", .05)})
    before = time.monotonic()
    assert run(*args)["rows"][0]["title"] == "Last"
    assert time.monotonic() - before < 2.5
    state.write_text(json.dumps(session))
    fixtures(delayed)
    before = time.monotonic()
    run(*args, fail=True, timeout=14)
    assert 9 <= time.monotonic() - before < 13
    state.write_bytes(saved)


def thumbnail_test(first):
    original = f"GET {server}{art} access"
    resize = (f"GET {server}/photo/:/transcode?width=400&height=400&minSize=0&upscale=0"
              "&url=%2Flibrary%2Fmetadata%2F9%2Fthumb%2F123 access")
    dest = root / "small.jpg"
    args = ("thumbnail", first["art"], dest)
    # A server-sized JPEG should pass through unchanged.
    jpg = (root / "jpg").read_bytes()
    fixtures({resize: dict(base64=base64.b64encode(jpg).decode()), original: dict(httpStatus=403)})
    run(*args)
    assert dest.read_bytes() == jpg

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 800, 400, 8, 0, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(bytes(801 * 400))) + chunk(b"IEND", b""))
    large = dict(base64=base64.b64encode(png).decode())
    for result in [dict(httpStatus=404), "unsupported", large]:
        fixtures({resize: result, original: large})
        run(*args)
        data = dest.read_bytes()
        assert struct.unpack_from(">HH", data, data.index(b"\xff\xc0") + 5) == (200, 400)
    fixtures({resize: dict(httpStatus=403), original: large})
    run(*args, fail=True)
    assert dest.read_bytes() == data
    # Oversized responses must not trigger a second, full-size fetch.
    fixtures({resize: "x" * (16 * 1024 * 1024 + 1), original: large})
    run(*args, fail=True)
    assert dest.read_bytes() == data
    fixtures({resize: dict(httpStatus=403), original: large})
    run("cover", first["art"], dest)
    data = dest.read_bytes()
    assert struct.unpack_from(">HH", data, data.index(b"\xff\xc0") + 5) == (400, 800)
    for path in ["https://evil.example/image", art + "?x=1", art + "/../1", "//evil.example"]:
        opaque = base64.urlsafe_b64encode(json.dumps(["42", "machine", "7", path]).encode()).decode()
        run("thumbnail", opaque, dest, fail=True)
    assert dest.read_bytes() == data
    fixtures()


def browse_test(first):
    # Supply only the requested page. A full import or per-track enrichment
    # would hit an unregistered route and fail.
    def only(path, rows, *, start=0, limit=2, total=None, directory=False, ignored=False):
        sep = "&" if "?" in path else "?"
        key = f"GET {server}{path}{sep}X-Plex-Container-Start={start}&X-Plex-Container-Size={limit} access"
        body = {"Directory" if directory else "Metadata": rows}
        if not ignored:
            body.update(totalSize=total if total is not None else len(rows), offset=start)
        return {key: dict(MediaContainer=body)}

    def browse(kind, responses, parent="", start=0, query=""):
        (root / "routes").write_text(json.dumps(responses))
        return run("browse", kind, parent, str(start), "2", query)

    artist_row = dict(type="artist", ratingKey=123, title="Band", leafCount=4)
    artists = browse("artists", only("/library/sections/7/all?type=8", [artist_row]))
    artist = artists["rows"][0]
    assert artist["kind"] == "artist" and artist["count"] == 4 and artist["albumId"] == ""
    album_row = dict(type="album", ratingKey=10, title="Record", parentTitle="Band", thumb=art)
    album = browse("albums", only("/library/sections/7/all?type=9", [album_row]))["rows"][0]
    assert album["albumId"] == "10" and album["art"] == first["art"] and album["subtitle"] == "Band"
    assert browse("artist", only("/library/metadata/123/children", [album_row]), artist["id"])["rows"] == [album]
    songs = browse("songs", only("/library/sections/7/all?type=10&title=A%26B%20%2B%20%C3%A9",
        [track], start=500, total=501), start=500, query="A&B + é")
    assert songs == dict(total=501, nextOffset=501, tracks=[first], rows=[])
    assert browse("album", only("/library/metadata/10/children", [track]), album["id"])["tracks"] == [first]
    genres = [dict(key=i, title=f"Genre {i}") for i in range(5)]
    page = browse("genres", only("/library/sections/7/genre?type=10", genres, start=2,
                                 directory=True, ignored=True), start=2)
    assert page["total"] == 5 and [r["title"] for r in page["rows"]] == ["Genre 2", "Genre 3"]
    assert [r["slot"] for r in page["rows"]] == [2, 3]
    # Only register unfiltered URLs. Search must scan beyond a full result
    # window, even when Plex caps the source pages or ignores paging entirely.
    directory = "/library/sections/7/genre?type=10"
    query = "r&B + é"
    entries = [dict(key=1, title="Jazz"), dict(key=2, title="R&B + Électro"),
               dict(key="bad", title=query), dict(key=3, title="Old R&B + é"),
               dict(key=4, title=query, librarySectionID=8), dict(key=5, title=query)]
    pages = {}
    for start in range(0, len(entries), 2):
        pages.update(only(directory, entries[start:start+2], start=start, total=len(entries),
                          limit=500, directory=True))
    matches = browse("genres", pages, query=query)
    assert (matches["total"], matches["nextOffset"]) == (3, 2)
    assert [(r["slot"], r["title"]) for r in matches["rows"]] == [
        (0, "R&B + Électro"), (1, "Old R&B + é")]
    assert matches["rows"][0]["id"] == page["rows"][0]["id"]
    for routes in [pages, only(directory, entries, limit=500, ignored=True, directory=True),
                   only(directory, entries, limit=500)]:
        last = browse("genres", routes, query=query, start=2)
        assert (last["total"], last["nextOffset"]) == (3, 3)
        assert [(r["slot"], r["title"]) for r in last["rows"]] == [(2, query)]
    assert browse("genres", pages, query="missing") == dict(total=0, nextOffset=0, rows=[], tracks=[])
    assert browse("genres", pages, query=query, start=4) == dict(total=3, nextOffset=3, rows=[], tracks=[])
    (root / "routes").write_text(json.dumps(only(directory, entries[:2], limit=500,
                                                 total=10000001, directory=True)))
    run("browse", "genres", "", "0", "2", query, fail=True)
    path = "/playlists?playlistType=audio"
    pages = only(path, [dict(playlistType="video", ratingKey=4)], start=48, total=50)
    pages.update(only(path, [dict(playlistType="audio", ratingKey=5, title="Mix")],
                      start=49, limit=1, total=50))
    filtered = browse("playlists", pages, start=48)
    assert filtered["nextOffset"] == 50 and [r["slot"] for r in filtered["rows"]] == [49]
    genre = page["rows"][0]
    genre_path = "/library/sections/7/all?type=10&genre=2"
    assert browse("genre", only(genre_path, [track]), genre["id"])["tracks"] == [first]
    playlist = browse("playlists", only("/playlists?playlistType=audio",
        [dict(playlistType="audio", title="Mix", ratingKey=6, composite="/playlists/6/composite/1")]))["rows"][0]
    bad = dict(track, librarySectionID=8)
    unknown = {k: v for k, v in track.items() if k != "librarySectionID"}
    playlist_path = "/playlists/6/items"
    mixed = browse("playlist", only(playlist_path, [bad, unknown], total=4), playlist["id"])
    assert mixed == dict(total=4, nextOffset=2, tracks=[], rows=[])
    assert browse("playlist", only(playlist_path, [track, track], start=2, total=4),
                  playlist["id"], start=2)["tracks"] == [first, first]
    for group, path in [(artist, "/library/metadata/123/allLeaves"), (album, "/library/metadata/10/children"),
                        (playlist, playlist_path), (genre, genre_path)]:
        pages = only(path, [track, bad], total=3, limit=500)
        pages.update(only(path, [track], start=2, total=3, limit=500))
        (root / "routes").write_text(json.dumps(pages))
        assert run("members", group["kind"], group["id"]) == [first, first]
    large = {}
    for start in range(0, 1001, 500):
        rows = [dict(type="track", ratingKey=i, index=i, parentRatingKey=10)
                for i in range(start, min(start + 500, 1001))]
        large.update(only("/library/metadata/123/allLeaves", rows, start=start, limit=500, total=1001))
    (root / "routes").write_text(json.dumps(large))
    updates = []
    selected = run("members", "artist", artist["id"], progress=updates)
    assert [t["number"] for t in selected] == list(range(1001))
    assert all(t["albumId"] == "10" for t in selected)
    assert updates == ["Loading selected songs…", "Loading selected songs (500 of 1001)…",
                       "Loading selected songs (1000 of 1001)…"]
    run("members", "artist", album["id"], fail=True)
    run("browse", "songs", "", "-1", "2", "", fail=True)
    run("browse", "album", first["id"], "0", "2", "", fail=True)
    fixtures()
    return album["id"]


@contextmanager
def launch(*args, hold=""):
    with subprocess.Popen([here / "plex-mock", *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, env=dict(os.environ, MOCK_DIR=str(root), MOCK_HOLD=hold)) as p:
        try:
            if hold:
                assert select.select([p.stderr], [], [], 10)[0], args
                assert p.stderr.readline() == b"paused\n", args
            yield p
        finally:
            if p.poll() is None:
                p.kill()


def finish(p, expected=0):
    stdout, stderr = p.communicate(b"\n", timeout=15)
    assert p.returncode == expected, (stdout, stderr)


def resource_test():
    fixtures()
    run("login")
    run("library", run("profile", "42", line="\n")[0]["id"])
    lookup = f"GET {server}/library/metadata/12 access"
    media = f"GET {server}{part} access"
    stale = dict(track, Media=[dict(Part=[dict(key=part, size=1)])])
    date = "Wed, 21 Oct 2015 07:28:00 GMT"
    tag = '"version-one"'
    gate = root / "failure-gate"
    key = 0
    with subprocess.Popen([here / "plex-mock", "worker"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=0, env=dict(os.environ, MOCK_DIR=str(root),
                          MOCK_COUNT_LOADS="1", MOCK_RANGE_FAILURE_GATE=str(gate))) as p:
        def send(**msg):
            p.stdin.write(json.dumps(msg).encode() + b"\n")

        def receive(ok=True, event_id=None):
            assert select.select([p.stdout], [], [], 5)[0], key
            raw = p.stdout.readline(192*1024)
            assert raw.endswith(b"\n") and not any(s in raw for s in
                [b"https:", b"access", b"switched", b"endpoint", b"version-one", b"library/parts"])
            event = json.loads(raw)
            assert event["id"] == (key if event_id is None else event_id) and event["ok"] is ok, event
            return event["data"] if ok else event

        def start(total=8, **params):
            nonlocal key
            key += 1
            fixtures({lookup: dict(MediaContainer=dict(Metadata=[stale])),
                      media: dict({"base64": "b3JpZ2luYWw="}, **params),
                      f"GET {server}{original} access": dict(httpStatus=403)})
            send(id=key, args=["resource", scoped_id(12)])
            assert receive() == dict(stream="ready", ext="flac", total=total)

        def read(seq, offset=0, length=3):
            send(read=key, seq=seq, offset=offset, length=length)

        def expect(seq, offset, data):
            event = receive()
            assert base64.b64decode(event.pop("bytes"), validate=True) == data
            assert event == dict(stream="bytes", seq=seq, offset=offset, length=len(data))

        def cancel():
            send(cancel=key)
            assert receive(False)["error"] == "Cancelled."

        try:
            send(id=0, args=["resource", scoped_id(12)])
            assert receive(False)["error"]
            key += 1
            send(id=key, args=["resource", scoped_id(12, ("42", "machine", "8"))])
            assert receive(False)["error"]
            key += 1
            unsupported = dict(track, Media=[dict(Part=[dict(key=part.replace(".flac", ".xyz"))])])
            fixtures({lookup: dict(MediaContainer=dict(Metadata=[unsupported]))})
            send(id=key, args=["resource", scoped_id(12)])
            assert receive() == dict(stream="fallback")

            # Long-lived resources and legacy streams share two slots. A
            # saturated playback queue must still allow finite worker jobs.
            start()
            idle = key
            start()
            for i, command in enumerate(["resource"]*8 + ["stream"], 600):
                send(id=i, args=[command, scoped_id(12)])
                assert receive(False, i)["error"] == "Too many active playback requests."
            send(id=610, args=["scope"])
            assert json.loads(base64.urlsafe_b64decode(receive(event_id=610))) == ["42", "machine", "7"]
            cancel()
            start()
            cancel()
            send(cancel=idle)
            assert receive(False, idle)["error"] == "Cancelled."

            # A worst-case base64 slash run still fits a bounded frame.
            limit = 128*1024
            payload = b"\xff"*limit + b"\0\x80\x01"
            start(len(payload), base64=base64.b64encode(payload).decode(), firstStatus=500)
            read(1, 0, limit)
            expect(1, 0, payload[:limit])
            read(2, limit, 3)
            expect(2, limit, payload[limit:])
            read(3, 2, 1)
            expect(3, 2, payload[2:3])
            cancel()

            # Drop the slow read, seek, then let its uncancellable mock
            # completion arrive. A stale drop cannot retire the new read.
            start(ranges={"bytes=0-2": dict(base64="b3JpZ2luYWw=", mockDelay=.6)})
            read(1)
            send(drop=key, seq=1)
            read(2, 5)
            send(drop=key, seq=1)
            expect(2, 5, b"nal")
            assert not select.select([p.stdout], [], [], .8)[0]
            read(3, 1)
            expect(3, 1, b"rig")
            cancel()
            start(ranges={"bytes=0-2": dict(httpStatus=503)})
            read(1)
            assert not select.select([p.stdout], [], [], .1)[0]
            send(drop=key, seq=1)
            read(2, 4)
            expect(2, 4, b"ina")
            assert not select.select([p.stdout], [], [], .4)[0]
            cancel()

            # The failed event has left the child. Hold it before admission,
            # then use scope as a barrier behind both controls on broker stdin.
            for failure in [dict(response=200, base64="b3JpZ2luYWw="), dict(httpStatus=403),
                            dict(stall=True, base64="b3JpZ2luYWw=")]:
                start(ranges={"bytes=0-2": failure})
                with gate.open("w") as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    read(1)
                    assert select.select([p.stderr], [], [], 12 if failure.get("stall") else 5)[0]
                    assert p.stderr.readline() == b"range failure pending\n"
                    send(drop=key, seq=1)
                    read(2, 5)
                    send(id=620, args=["scope"])
                    assert receive(event_id=620)
                gate.unlink()
                expect(2, 5, b"nal")
                read(3, 1)
                expect(3, 1, b"rig")
                cancel()

            # Preserve both validators even when only one can be used for If-Range.
            for etag, validator in [(tag, tag), ('W/"weak"', date)]:
                start(etag=etag, modified=date, ifRange="")
                fixtures({media: dict(base64="b3JpZ2luYWw=", etag=etag, modified=date, ifRange=validator)})
                read(1)
                expect(1, 0, b"ori")
                cancel()
            for change in [dict(etag='"new"'), dict(modified="Wed, 21 Oct 2015 07:28:01 GMT"),
                           dict(etag=None), dict(modified=None), dict(base64="b3JpZ2luYWwh", traceRange=True),
                           dict(contentRange="bytes 1-3/8"), dict(response=200),
                           dict(response=302, redirect="https://other.example/part"),
                           dict(encoding="gzip"), dict(type="multipart/byteranges"), dict(length=99),
                           dict(overflow=True), dict(short=True)]:
                start(etag=tag, modified=date)
                replacement = dict(base64="b3JpZ2luYWw=", etag=tag, modified=date, ifRange=tag)
                replacement.update(change)
                fixtures({media: {k: v for k, v in replacement.items() if v is not None}})
                read(1)
                assert receive() == dict(stream="fallback"), change
                if change.get("traceRange"):
                    # Exactly one response, rejected by the production
                    # delegate at headers, with no interrupted-body retries.
                    assert (root / "range-status").read_text() == "-4\n"
            # The desktop must see denials at every stage, including before
            # ready, so it never retries a forbidden stream as a download.
            for status in (401, 403):
                for route in (lookup, media):
                    key += 1
                    fixtures({route: dict(httpStatus=status)})
                    send(id=key, args=["resource", scoped_id(12)])
                    assert receive(False)["requestStatus"] == status
                start()
                fixtures({media: dict(httpStatus=status)})
                read(1)
                assert receive(False)["requestStatus"] == status

            for seq, offset, length in [(0, 0, 1), (True, 0, 1), (1.5, 0, 1), (1, -1, 1),
                                        (1, 8, 1), (1, 7, 2), (1, 2**64-1, 2), (1, 0, 0),
                                        (1, 0, "3"), (1, 0, limit+1)]:
                start()
                read(seq, offset, length)
                assert receive(False)["error"] == "Invalid playback range."
            start()
            read(1)
            expect(1, 0, b"ori")
            read(1)
            assert receive(False)["error"] == "Invalid playback range."
            start(ranges={"bytes=0-2": dict(base64="b3JpZ2luYWw=", mockDelay=2)})
            read(1)
            read(2)
            assert receive(False)["error"] == "Invalid playback range."
            start(ranges={"bytes=0-2": dict(base64="b3JpZ2luYWw=", mockDelay=2)})
            read(1)
            send(id=500, args=["scope"])
            assert receive(event_id=500)
            cancel()

            start()
            eof_job = key
            start(ranges={"bytes=0-2": dict(base64="b3JpZ2luYWw=", mockDelay=.8)})
            read(1)
            assert not select.select([p.stdout], [], [], .1)[0]
            run("logout")
            assert "Session changed" in receive(False)["error"]
            assert (root / "state.loads").read_bytes() == b"."
            stdout, stderr = p.communicate(timeout=5)
            assert not stderr and p.returncode == 0
            assert json.loads(stdout) == dict(id=eof_job, ok=False, error="Cancelled.")
        finally:
            if p.poll() is None:
                p.kill()


def worker_test(first, album):
    loads = root / "state.loads"
    saved = (root / "state").read_bytes()
    browse = ["browse", "albums", "", "0", "500", ""]
    small = ["thumbnail", first["art"], str(root / "worker.jpg")]
    resize = (f"GET {server}/photo/:/transcode?width=400&height=400&minSize=0&upscale=0"
              "&url=%2Flibrary%2Fmetadata%2F9%2Fthumb%2F123 access")
    members = f"GET {server}/library/metadata/10/children?X-Plex-Container-Start=0&X-Plex-Container-Size=500 access"
    media = {resize: routes[f"GET {server}{art} access"], members: dict(MediaContainer=dict(Metadata=[track]))}
    fixtures(media)
    expected = run(*browse)
    with subprocess.Popen([here / "plex-mock", "worker"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=0, env=dict(os.environ, MOCK_DIR=str(root),
                          MOCK_COUNT_LOADS="1", POCKET_PROGRESS="1")) as p:
        def send(key, args=None):
            msg = dict(id=key, args=args) if args is not None else dict(cancel=key)
            p.stdin.write(json.dumps(msg).encode() + b"\n")

        def receive(key, ok=True, status=None):
            assert select.select([p.stdout], [], [], 5)[0], key
            raw = p.stdout.readline()
            assert raw and all(secret not in raw for secret in [b"access", b"switched", b"https://", b"endpoint"])
            result = json.loads(raw)
            assert result["id"] == key and result["ok"] is ok, result
            if status is not None:
                assert not ok and result.pop("requestStatus") == status
            assert set(result) == {"id", "ok", "data" if ok else "error"}
            return result["data" if ok else "error"]

        try:
            assert not select.select([p.stdout], [], [], .1)[0]
            for i, args in enumerate([["logout"], ["worker"], ["catalog"], ["--worker-child"], ["browse", 42]]):
                send(i, args)
                assert receive(i, False)
            assert not loads.exists()
            send(9, ["scope"])
            assert json.loads(base64.urlsafe_b64decode(receive(9))) == json.loads(base64.urlsafe_b64decode(first["id"]))[:3]
            for i in [10, 12]:
                send(i, browse)
                assert receive(i) == expected
                send(i+1, small)
                assert receive(i+1) is None and (root / "worker.jpg").read_bytes().startswith(b"\xff\xd8")
            send(14, ["members", "album", album])
            assert receive(14) == [first]
            send(15, ["audio", first["id"], str(root / "worker.flac")])
            assert receive(15) is None and (root / "worker.flac").read_bytes() == b"original"
            send(16, ["cover", first["art"], str(root / "worker-cover.jpg")])
            assert receive(16) is None and (root / "worker-cover.jpg").exists()
            send(17, ["thumbnail", first["id"], small[2]])
            assert receive(17, False)
            lookup = f"GET {server}/library/metadata/12 access"
            song_album = ["browse", "songAlbum", first["id"], "0", "1", ""]
            song_artist = ["browse", "songArtist", first["id"], "0", "1", ""]
            send(100, song_album)
            assert receive(100) == dict(total=1, nextOffset=1, tracks=[], rows=[dict(
                id=album, kind="album", title="Record", subtitle="Band", albumId="10",
                art=first["art"], year=2020, count=0, slot=0, release="", copyright="", duration=0)])
            send(101, song_artist)
            assert receive(101, False) == "Song group unavailable."
            song = dict(track, grandparentRatingKey=123, grandparentThumb=artist_thumb)
            del song["librarySectionID"]
            fixtures({lookup: dict(MediaContainer=dict(librarySectionID="7", Metadata=[song]))})
            send(102, song_artist)
            result = receive(102)
            thumb = result["rows"][0].pop("art")
            assert json.loads(base64.urlsafe_b64decode(thumb)) == ["42", "machine", "7", artist_thumb]
            assert result == dict(total=1, nextOffset=1, tracks=[], rows=[dict(
                id=scoped_id("artist:123"), kind="artist", title="Band", subtitle="", albumId="",
                year=0, count=0, slot=0, release="", copyright="", duration=0)])
            for parent, offset, limit, query in [
                    (album, "0", "1", ""), (scoped_id(12, ("42", "machine", "8")), "0", "1", ""),
                    (first["id"], "1", "1", ""), (first["id"], "0", "2", ""), (first["id"], "0", "1", "x")]:
                send(103, ["browse", "songAlbum", parent, offset, limit, query])
                assert receive(103, False)
            for rows in [[song], [track, track], [dict(track, librarySectionID=8)],
                         [dict(track, librarySectionKey="/library/sections/8")],
                         [dict(track, ratingKey=13)], [dict(track, type="album")]]:
                fixtures({lookup: dict(MediaContainer=dict(Metadata=rows))})
                send(104, song_album)
                assert receive(104, False) == "Invalid or incomplete browse response."
            for rows in [[], [dict(track, parentRatingKey=True)], [dict(track, parentRatingKey="../10")],
                         [dict(track, parentTitle=" ")]]:
                fixtures({lookup: dict(MediaContainer=dict(Metadata=rows))})
                send(105, song_album)
                assert receive(105, False) == "Song group unavailable."
            fixtures(media)
            # Only random-access reads are available. The middle of the file
            # takes nine seconds, longer than the entire startup deadline.
            with wave.open(str(root / "stream.wav"), "wb") as wav:
                wav.setparams((2, 2, 44100, 0, "NONE", ""))
                wav.writeframes(bytes(44100 * 4 * 60))
            path = part.replace(".flac", ".wav")
            stale = dict(track, Media=[dict(Part=[dict(key=path, size=123)])])
            # Both the initial track lookup and first byte request fail once.
            fixtures({f"GET {server}/library/metadata/12 access": dict(firstStatus=500, MediaContainer=dict(Metadata=[stale])),
                      f"GET {server}{path} access": dict(firstStatus=500, silentStream=True)})
            start = time.monotonic()
            send(18, ["stream", first["id"]])
            clock = receive(18)
            assert clock["stream"] == "clock" and clock["total"] == 60000, clock
            p.stdin.write(b'{"control":18,"play":1,"seek":0}\n')
            while clock["elapsed"] < 100:
                assert time.monotonic()-start < 6, clock
                clock = receive(18)
            print(f"Streaming before full download: {time.monotonic()-start:.2f}s", flush=True)
            send(18)
            while True:
                assert select.select([p.stdout], [], [], 5)[0]
                event = json.loads(p.stdout.readline())
                assert event["id"] == 18
                if not event["ok"]:
                    assert event["error"] == "Cancelled."
                    break
            # Slow metadata must leave room for thumbnails. Cancel a queued
            # request first, then drain both running and waiting requests.
            fixtures({**media, album_route: dict(routes[album_route], mockDelay=8)})
            for i in range(100, 109):
                send(i, browse)
            send(23, small)
            assert receive(23) is None
            send(24, browse)
            send(25, browse)
            send(25)
            assert receive(25, False) == "Cancelled."
            for i in (*range(100, 109), 24):
                send(i)
                assert receive(i, False) == "Cancelled."
            send(100)  # Late cancellation has no separate reply.

            # Simulate a full copy batch. Browse must still work, then two
            # overlapping resources must start even with slow browses pending.
            fixtures({album_route: dict(routes[album_route], mockDelay=8),
                      f"GET {server}{original} access": dict(base64="b3JpZ2luYWw=", mockDelay=8),
                      f"GET {server}{part} access": dict(base64="b3JpZ2luYWw=")})
            for i in range(200, 208):
                send(i, ["audio", first["id"], str(root / f"copy-{i}")])
            send(208, ["browse", "songAlbum", first["id"], "0", "1", ""])
            assert receive(208)["rows"]
            for i in (209, 210):
                send(i, browse)
            deadline = time.monotonic() + 2
            while True:
                children = subprocess.run(["pgrep", "-P", str(p.pid)], capture_output=True)
                if len(children.stdout.split()) >= 8:
                    break
                assert time.monotonic() < deadline, "background requests did not start"
                time.sleep(.02)
            start = time.monotonic()
            for i in (211, 212):
                send(i, ["resource", first["id"]])
            ready = set()
            for _ in range(2):
                assert select.select([p.stdout], [], [], max(0, 2-(time.monotonic()-start)))[0]
                event = json.loads(p.stdout.readline())
                assert event.get("data") == dict(stream="ready", ext="flac", total=8), event
                ready.add(event["id"])
            assert ready == {211, 212}
            for i in (211, 212, 207, *range(200, 207), 209, 210):
                send(i)
                assert receive(i, False) == "Cancelled."

            # A failed request must not poison the broker. A successful
            # alternate must be preferred in memory without updating storage.
            fixtures({album_route: dict(httpStatus=403)})
            send(30, browse)
            assert "denied" in receive(30, False, status=403)
            backup = album_route.replace(server, "https://offline")
            fixtures({album_route: dict(httpStatus=502), backup: routes[album_route]})
            send(31, browse)
            assert receive(31) == expected
            fixtures({album_route: dict(httpStatus=403), backup: routes[album_route]})
            send(32, browse)
            assert receive(32) == expected
            assert (root / "state").read_bytes() == saved
            run("logout")
            send(33, browse)
            assert "Session changed" in receive(33, False)
            assert not (root / "state").exists()
            assert loads.read_bytes() == b"."
            assert p.communicate(timeout=5) == (b"", b"") and p.returncode == 0
        finally:
            if p.poll() is None:
                p.kill()
    fixtures()
    run("login")
    run("library", run("profile", "42", line="\n")[0]["id"])


def playlist_worker_test():
    saved = (root / "state").read_bytes()
    posts = root / "playlist.writes"
    title = "Road & Trip + é 🎷 / 100%"
    ordered = [scoped_id(15), scoped_id(12), scoped_id(15)]
    fifteen = dict(type="track", ratingKey="15")
    sixteen = dict(type="track", ratingKey=16)
    fixtures({**playlist_routes(title, ["15", "12", "15"], playlist_metadata(title, 3)),
              **playlist_lookup(["15", "12"], [track, fifteen], librarySectionID="7")})
    with subprocess.Popen([here / "plex-mock", "worker"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, bufsize=0,
                           env=dict(os.environ, MOCK_DIR=str(root), MOCK_TRACE_PLAYLIST="1")) as p:
        def send(key, args):
            p.stdin.write(json.dumps(dict(id=key, args=args)).encode() + b"\n")

        def receive(key, ok=True, status=None):
            assert select.select([p.stdout], [], [], 5)[0], key
            raw = p.stdout.readline()
            assert raw and all(secret not in raw for secret in [b"access", b"switched", b"https://", b"endpoint"])
            result = json.loads(raw)
            assert result["id"] == key and result["ok"] is ok, result
            if status is not None:
                assert not ok and result.pop("requestStatus") == status
            assert set(result) == {"id", "ok", "data" if ok else "error"}
            return result["data" if ok else "error"]

        try:
            # Read each distinct key in a batch. The reply can use a different
            # order; duplicates retain submission order in the playlist URI.
            send(1, ["createPlaylist", title, json.dumps(ordered)])
            assert receive(1) == {"created": True, "id": scoped_id("playlist:66")}
            assert posts.read_bytes() == b"."

            # Query-encoded titles and punctuation round-trip through the worker.
            special = "Déjà Vu_1.0 (Live) ~ A&B + C?"
            fixtures(playlist_routes(special, ["12"], playlist_metadata(special, 1)))
            send(2, ["createPlaylist", special, json.dumps([scoped_id(12)])])
            assert receive(2) == {"created": True, "id": scoped_id("playlist:66")}

            # A shorter server playlist is an uncertain outcome, never success.
            partial = "Partial Mix"
            fixtures({**playlist_routes(partial, ["12", "15", "16"], playlist_metadata(partial, 2)),
                      **playlist_lookup(["12", "15", "16"], [track, fifteen, sixteen], librarySectionID=7)})
            send(3, ["createPlaylist", partial, json.dumps([scoped_id(12), scoped_id(15), scoped_id(16)])])
            error = receive(3, False, status=200)
            assert "different track count (2 instead of 3)" in error and "Check Plex" in error

            malformed = "Malformed Response"
            fixtures(playlist_routes(malformed, ["12"], playlist_metadata("Other", 1)))
            send(4, ["createPlaylist", malformed, json.dumps([scoped_id(12)])])
            error = receive(4, False, status=200)
            assert "invalid playlist response" in error and "may have been created" in error

            fixtures(playlist_routes("Denied", ["12"], {"httpStatus": 403}))
            send(5, ["createPlaylist", "Denied", json.dumps([scoped_id(12)])])
            assert receive(5, False, status=403) == (
                "Access denied (HTTP 403). Check profile permissions, PIN or login.")

            fixtures(playlist_routes("Rejected", ["12"], {"httpStatus": 400}))
            send(6, ["createPlaylist", "Rejected", json.dumps([scoped_id(12)])])
            error = receive(6, False, status=400)
            assert "Plex rejected the playlist request (HTTP 400)." in error and "not created" in error

            fixtures(playlist_routes("Uncertain", ["12"], {"httpStatus": 500}))
            send(7, ["createPlaylist", "Uncertain", json.dumps([scoped_id(12)])])
            error = receive(7, False, status=500)
            assert "outcome is uncertain (HTTP 500)" in error and "may have been created" in error

            fixtures()
            send(8, ["createPlaylist", "Offline", json.dumps([scoped_id(12)])])
            error = receive(8, False, status=0)
            assert "server did not respond" in error and "may have been created" in error

            # Invalid scoped identifiers and malformed lists fail before POST.
            fixtures()
            wrong_shape = base64.urlsafe_b64encode(json.dumps(["42", "machine", "7"]).encode()).decode()
            invalid = [
                (9, "Malformed", "{", "Invalid playlist track list."),
                (10, "Non-string", '[1]', "Invalid playlist track list."),
                (11, "Empty", "[]", "Playlist must contain at least one song."),
                (12, "Blank", json.dumps([""]), "Invalid track identifier."),
                (13, "Bad key", json.dumps([scoped_id("bad")]), "Invalid track identifier."),
                (14, "Cross scope", json.dumps([scoped_id(12, ("42", "machine", "8"))]),
                 "Identifier belongs to another library."),
                (15, "Wrong shape", json.dumps([wrong_shape]), "Invalid identifier."),
            ]
            for key, name, raw, expected in invalid:
                send(key, ["createPlaylist", name, raw])
                assert receive(key, False) == expected, name

            for key, bad_title, expected in [
                (16, "   ", "Playlist title is required."),
                (17, "Bad\nTitle", "Playlist title contains unsupported characters."),
                (18, "x" * 256, "Playlist title is too long."),
            ]:
                send(key, ["createPlaylist", bad_title, json.dumps([scoped_id(12)])])
                assert receive(key, False) == expected

            # Forged or stale IDs still carry the correct tuple. A missing,
            # foreign, non-track or malformed metadata row must stop the POST.
            sent = posts.read_bytes()
            assert sent == b"." * 8
            batch = ["15", "12"]
            lookup = f"GET {server}/library/metadata/15,12 access"
            rejected = playlist_routes(title, ["15", "12", "15"], playlist_metadata(title, 3))
            for key, rows, section in [
                (20, [fifteen, dict(track, librarySectionID=8)], 7),
                (21, [fifteen, track], 8),
                (22, [dict(fifteen, type="album"), track], 7),
                (23, [track], 7),
                (24, [track, track], 7),
                (25, [dict(fifteen, ratingKey="999"), track], 7),
                (26, [fifteen, track], None),
            ]:
                fixtures({**rejected, **playlist_lookup(batch, rows, librarySectionID=section)})
                send(key, ["createPlaylist", title, json.dumps(ordered)])
                assert "not created" in receive(key, False, status=200)
                assert posts.read_bytes() == sent

            # A functional alternate does not rescue a failed selected origin.
            backup = lookup.replace(server, "https://offline")
            for key, status in enumerate((0, 302, 403, 404, 500), start=30):
                fixtures({**rejected, lookup: dict(httpStatus=status),
                          backup: playlist_lookup(batch, [fifteen, track], librarySectionID=7)[lookup]})
                send(key, ["createPlaylist", title, json.dumps(ordered)])
                assert "not created" in receive(key, False, status=status)
                assert posts.read_bytes() == sent

            # All batches must pass before a single POST, even if a duplicate
            # repeats across a batch boundary in the submitted playlist.
            unique = [str(i) for i in range(100, 151)]
            submitted = unique + [unique[0]]
            large = "Long Mix"
            args = ["createPlaylist", large, json.dumps([scoped_id(i) for i in submitted])]
            first = playlist_lookup(unique[:50], [
                dict(type="track", ratingKey=k, librarySectionID="7") for k in unique[:50]])
            last = playlist_lookup(unique[50:], [dict(sixteen, ratingKey=150)], librarySectionID=7)
            write = playlist_routes(large, submitted, playlist_metadata(large, len(submitted)))
            fixtures({**write, **first})
            send(35, args)
            assert "not created" in receive(35, False, status=0)
            assert posts.read_bytes() == sent
            fixtures({**write, **first, **last})
            send(36, args)
            assert receive(36) == {"created": True, "id": scoped_id("playlist:66")}
            assert posts.read_bytes() == sent + b"."

            # Source offsets count all rows, even when a page consists of
            # ineligible targets. Section membership applies to the song.
            second_page = playlist_route.replace("Start=0", "Start=2")
            third_page = playlist_route.replace("Start=0", "Start=4")
            good = playlist_metadata("Empty Mix", 0, "6")
            row = good["MediaContainer"]["Metadata"][0]
            fixtures({
                playlist_route: dict(MediaContainer=dict(offset=0, totalSize=5, Metadata=[
                    dict(row, ratingKey=101, smart=True), dict(row, ratingKey=102, playlistType="video")])),
                second_page: dict(MediaContainer=dict(offset=2, totalSize=5, Metadata=[
                    dict(row, ratingKey=6, addedAt=1700000000, updatedAt="1700000001"),
                    dict(row, ratingKey=7, title="Older", addedAt=1600000000, updatedAt=1500000000,
                         librarySectionID="8")])),
                third_page: dict(MediaContainer=dict(offset=4, totalSize=5, Metadata=[
                    dict(row, ratingKey="9", title="Unknown", addedAt=-1, updatedAt=True)])),
            })
            send(40, ["playlistTargets"])
            assert receive(40) == [
                dict(id=scoped_id("playlist:6"), title="Empty Mix", addedAt=1700000001),
                dict(id=scoped_id("playlist:7"), title="Older", addedAt=1600000000),
                dict(id=scoped_id("playlist:9"), title="Unknown", addedAt=0),
            ]
            fixtures({playlist_route: dict(httpStatus=403)})
            send(41, ["playlistTargets"])
            assert "Access denied" in receive(41, False, status=403)

            put_uri = "server://machine/com.plexapp.plugins.library/library/metadata/12"
            put = f"PUT {server}/playlists/6/items?uri={urllib.parse.quote(put_uri, safe='')} access"
            target = f"GET {server}/playlists/6 access"
            existing = playlist_metadata("Empty Mix", "8", "6")
            valid = playlist_metadata("Empty Mix", 9, "6")
            append = ["appendPlaylist", scoped_id("playlist:6"), scoped_id(12)]
            sent = posts.read_bytes()
            fixtures({target: existing, put: valid})
            send(42, append)
            assert receive(42) == {"added": True}
            assert posts.read_bytes() == sent + b"."
            sent += b"."
            for i, playlist_id, song, expected in [
                (43, scoped_id("playlist:6", ("1", "machine", "7")), scoped_id(12), "another library"),
                (44, scoped_id("playlist:6"), scoped_id(12, ("42", "machine", "8")), "another library"),
                (45, scoped_id("album:6"), scoped_id(12), "Invalid playlist identifier"),
                (46, scoped_id(6), scoped_id(12), "Invalid playlist identifier"),
                (47, scoped_id("playlist:6"), scoped_id("playlist:12"), "Invalid track identifier"),
            ]:
                send(i, ["appendPlaylist", playlist_id, song])
                assert expected in receive(i, False)
                assert posts.read_bytes() == sent
            for i, invalid_row in enumerate([
                dict(row, smart=True), dict(row, smart=None), dict(row, playlistType="video"),
                dict(row, ratingKey=7), dict(row, leafCount=None),
                dict(row, leafCount="18446744073709551615"),
            ], 60):
                fixtures({target: dict(MediaContainer=dict(Metadata=[invalid_row])), put: valid})
                send(i, append)
                assert "not added" in receive(i, False, status=200)
                assert posts.read_bytes() == sent
            fixtures({target: good, put: valid, **playlist_lookup(
                ["12"], [dict(track, librarySectionID=8)])})
            send(54, append)
            assert "not added" in receive(54, False, status=200)
            assert posts.read_bytes() == sent
            alternate = put.replace(server, "https://offline")
            for i, status, response, expected in [
                (55, 302, dict(httpStatus=302), "may have been added"),
                (56, 500, dict(httpStatus=500), "may have been added"),
                (57, 200, playlist_metadata("Another Mix", 1, "7"), "may have been added"),
                (58, 403, dict(httpStatus=403), "Access denied"),
                (59, 0, dict(httpStatus=0), "may have been added"),
            ]:
                fixtures({target: existing, put: response, alternate: valid})
                send(i, append)
                assert expected in receive(i, False, status=status)
                sent += b"."
                assert posts.read_bytes() == sent

            # Plex can return 200 while silently skipping an inaccessible song.
            for i, count, expected in [
                (66, 8, "8 instead of 9"), (67, 10, "10 instead of 9"),
                (68, None, "invalid playlist response"), (69, True, "invalid playlist response"),
            ]:
                fixtures({target: existing, put: playlist_metadata("Empty Mix", count, "6"),
                          alternate: valid})
                send(i, append)
                error = receive(i, False, status=200)
                assert expected in error and "Check Plex before trying again" in error
                sent += b"."
                assert posts.read_bytes() == sent

            assert p.communicate(timeout=5) == (b"", b"") and p.returncode == 0
        finally:
            if p.poll() is None:
                p.kill()
    fixtures()
    assert (root / "state").read_bytes() == saved


def suite():
    state = root / "state"
    discovery_test()
    fixtures()
    assert run("login") == [dict(id="42", title="Home", protected=True)]
    run("profile", "42", fail=True)
    run("profile", "42", line="9999\n", fail=True)
    libs = run("profile", "42", line="0000\n")
    assert len(libs) == 2 and libs[0]["title"] == "Music — NAS"
    assert "admin" not in state.read_text() and "switched" not in state.read_text()
    run("library", "bogus", fail=True)
    run("library", libs[0]["id"])
    updates = []
    result = run("catalog", progress=updates)
    assert "Loading songs (1 of 3)…" in updates
    first, second, third = result["tracks"]
    album_parent = browse_test(first)
    latency_test()
    fixtures()
    assert [t["albumId"] for t in result["tracks"]] == ["10", "9", ""]
    assert second["art"] == first["art"] and third["art"]
    run("cover", third["art"], root / "artist.jpg")
    assert second["genre"] == "Jazz" and second["year"] == 2003
    assert first == dict(id=first["id"], title="Test", album="Record", albumArtist="Band", albumId="10",
                         artist="Singer", year=2020, disc=1, number=2, genre="Rock",
                         duration=189000, art=first["art"])
    assert len(result["playlists"]) == 1
    assert result["playlists"][0]["ids"] == [second["id"], first["id"], first["id"]]
    assert json.loads(base64.urlsafe_b64decode(first["id"])) == ["42", "machine", "7", "12"]
    assert json.loads(base64.urlsafe_b64decode(first["art"])) == ["42", "machine", "7", art]
    # A repeated key must not replace the original track or duplicate it.
    rows = [dict(track, title="Música 🎷", year=" 1998-04-02", index="3/12", parentIndex=-1),
            dict(track, title="Duplicate"), dict(track, type="movie", ratingKey=13),
            dict(track, ratingKey="bad-key")]
    fixtures({track_route: dict(MediaContainer=dict(Metadata=rows))})
    assert run("catalog")["tracks"] == [dict(first, title="Música 🎷", year=1998, number=3, disc=0)]
    fixtures({track_route: dict(MediaContainer=dict(offset=1, Metadata=[track]))})
    run("catalog", fail=True)
    fixtures({track_route: dict(MediaContainer=dict(totalSize=1, Metadata=[]))})
    run("catalog", fail=True)
    fixtures({items_route: dict(MediaContainer=dict(totalSize=2, Metadata=[track])),
              items_route.replace("Start=0", "Start=1"): dict(httpStatus=403)})
    assert run("catalog")["playlists"] == []
    for key in [playlist_route, items_route, album_route]:
        fixtures({key: dict(httpStatus=403)})
        partial = run("catalog")
        assert len(partial["tracks"]) == 3
        if key != album_route:
            assert partial["playlists"] == []
    fixtures({track_route: dict(httpStatus=403)})
    run("catalog", fail=True)
    # Plex can omit ID3 from the default response while Part.size includes it.
    mp3 = part.replace(".flac", ".mp3")
    frames = b"\xff\xfb\x90\x00" + bytes(413)
    tagged = b"ID3\x03\x00\x00\x00\x00\x02\x0a" + bytes(266) + frames
    row = dict(track, Media=[dict(Part=[dict(key=mp3, size=len(tagged))])])
    tagged_key = f"GET {server}{mp3}?stripTags=0 access"
    mp3_routes = {
        f"GET {server}/library/metadata/12 access": dict(MediaContainer=dict(Metadata=[row])),
        f"GET {server}{mp3} access": dict(base64=base64.b64encode(frames).decode(), length=len(frames)),
    }
    whole = dict(base64=base64.b64encode(tagged).decode(), length=len(tagged))
    for reply in (whole, dict(interrupted=True, rangeReply=dict(
            whole, contentRange=f"bytes 0-{len(tagged)-1}/{len(tagged)}"))):
        fixtures({**mp3_routes, tagged_key: reply})
        run("audio", first["id"], root / "tagged")
        assert (root / "tagged").read_bytes() == tagged
    binary = b"fLaC\x00\xff\xfe"
    fixtures({f"GET {server}{original} access": dict(base64=base64.b64encode(binary).decode())})
    run("audio", first["id"], root / "binary")
    assert (root / "binary").read_bytes() == binary
    # HTTP 200 headers can arrive before the connection drops. Exercise
    # the same classification as NSURLSession, including a full 206 retry.
    media_key = f"GET {server}{original} access"
    full = dict(base64=base64.b64encode(binary).decode(), contentRange="bytes 0-6/7")
    # Each sample advances the mock clock one second. Cancelled requests
    # deliver a valid but stale file after the replacement has finished.
    stale = dict(base64=base64.b64encode(b"stale").decode())
    retried = root / "retried"
    for samples in ([0] * 17, [1, 2, 3] + [3] * 17):
        fixtures({media_key: dict(stale, mockBytes=samples, rangeReply=full)})
        run("audio", first["id"], retried)
        assert retried.read_bytes() == binary
        assert not list(root.glob(".pocket-*"))
    # Regular progress extends the idle deadline beyond the request timeout.
    progressing = [1 + n // 10 for n in range(100)]
    fixtures({media_key: dict(stale, mockBytes=progressing)})
    run("audio", first["id"], retried)
    assert retried.read_bytes() == b"stale"
    # Two interrupted attempts consume 202 seconds. Even steady progress
    # on the range retry cannot extend the original 240-second budget.
    dropped = dict(interrupted=True, mockBytes=progressing)
    fixtures({media_key: dict(dropped, rangeReply=dropped),
              media_key.replace(server, "https://offline"):
                  dict(base64=full["base64"], mockBytes=progressing)})
    run("audio", first["id"], retried, fail=True)
    assert retried.read_bytes() == b"stale"
    assert not list(root.glob(".pocket-*"))
    fixtures({media_key: dict(interrupted=True, rangeReply=full)})
    run("audio", first["id"], root / "retried")
    assert (root / "retried").read_bytes() == binary
    for bad in (dict(full,contentRange="bytes 0-6/8"), dict(full,contentRange="bytes 1-7/8"),
                dict(full,length=8), dict(interrupted=True)):
        fixtures({media_key: dict(interrupted=True,rangeReply=bad)})
        run("audio", first["id"], root / "retried", fail=True)
        assert (root / "retried").read_bytes() == binary
    fixtures({media_key: dict(interrupted=True,rangeReply=dict(base64=full["base64"]))})
    run("audio", first["id"], root / "retried")
    run("audio", first["id"], root / "missing" / "download", fail=True)
    # A stale preferred route must lose to the attached subnet. An audio
    # error there must not silently switch to a different interface.
    before = state.read_bytes()
    saved_session = json.loads(before)
    lan = "https://192-0-2-2.test.plex.direct:32400"
    other = "https://172-18-0-1.test.plex.direct:32400"
    saved_session["server"].update(url=other, urls=[other, server, lan], diverse=True)
    state.write_text(json.dumps(saved_session))
    lookup = f"GET {server}/library/metadata/12 access"
    local = {lookup.replace(server, lan): routes[lookup],
             media_key.replace(server, lan): "local", media_key.replace(server, other): "other"}
    fixtures(local)
    target = root / "local-audio"
    run("audio", first["id"], target)
    assert target.read_bytes() == b"local"
    fixtures({**local, media_key.replace(server, lan): dict(httpStatus=503)})
    run("audio", first["id"], target, fail=True)
    assert target.read_bytes() == b"local"
    fixtures({**local, lookup.replace(server, lan): dict(httpStatus=503)})
    run("audio", first["id"], target)
    assert target.read_bytes() == b"original"
    state.write_bytes(before)
    fixtures()
    concurrent_sessions(first["id"])
    segmented_audio(first["id"], root / "segmented")
    fixtures()
    run("audio", first["id"], root / "audio")
    assert (root / "audio").read_bytes() == b"original"
    run("cover", first["art"], root / "jpg")
    assert (root / "jpg").read_bytes().startswith(b"\xff\xd8")
    thumbnail_test(first)
    worker_test(first, album_parent)
    playlist_worker_test()
    run("cover", first["id"], root / "jpg", fail=True)
    run("audio", second["id"], root / "audio", fail=True)
    assert (root / "audio").read_bytes() == b"original"
    # The preferred server is stale. An alternate from the same Plex resource
    # becomes the preferred URL for subsequent helper invocations.
    backup = "https://offline"
    fixtures({**{k.replace(server, backup): v for k, v in routes.items() if server in k},
              album_route: dict(httpStatus=502)})
    assert run("catalog") == result
    assert json.loads(state.read_text())["server"]["url"] == backup
    fixtures()
    run("audio", first["id"], root / "fallback")
    assert json.loads(state.read_text())["server"]["url"] == server
    # Saturate all cover slots before launching 44 more covers, and leave a
    # download paused until a second audio command and catalog both finish.
    with ExitStack() as stack:
        batch = [stack.enter_context(launch("cover", first["art"], root / f"{i}.jpg",
                                            hold=server + art if i < 4 else "")) for i in range(48)]
        download = stack.enter_context(launch("audio", first["id"], root / "download", hold=server + original))
        run("audio", first["id"], root / "playback")
        assert run("catalog") == result
        assert not any(p.poll() is not None for p in batch)
        for p in batch:
            finish(p)
        assert all((root / f"{i}.jpg").read_bytes().startswith(b"\xff\xd8") for i in range(48))
        # Force a delayed endpoint promotion to race logout as well.
        fixtures({f"GET {server}{art} access": dict(httpStatus=503),
                  f"GET {backup}{art} access": routes[f"GET {server}{art} access"]})
        with launch("cover", first["art"], root / "pending", hold=backup + art) as pending:
            with launch("login", hold="https://plex.tv/api/v2/pins?strong=true") as login:
                run("logout")
                finish(login, expected=1)
            finish(pending)
        finish(download)
        assert not state.exists()
    fixtures({"GET https://plex.tv/api/home/users admin": dict(httpStatus=404),
              "GET https://plex.tv/api/v2/home/users admin": dict(id=123, users=[dict(id=42, friendlyName="Home", protected=True)]),
              "POST https://plex.tv/api/home/users/42/switch admin": dict(id=42, authToken="switched")})
    assert run("login") == [dict(id="42", title="Home", protected=True)]
    run("profile", "42", line="\n")
    fixtures()
    run("library", libs[0]["id"])
    assert run("catalog") == result
    run("login")
    run("profile", "42", line="\n")
    run("library", libs[1]["id"])
    run("audio", first["id"], root / "audio", fail=True)
    run("thumbnail", first["art"], root / "small.jpg", fail=True)
    run("members", "album", album_parent, fail=True)
    run("logout")
    assert not state.exists()
    run("catalog", fail=True)
    resource_route = "GET https://plex.tv/api/v2/resources?includeHttps=1&includeRelay=1 switched"
    standalone = {"GET https://plex.tv/api/home/users admin": dict(httpStatus=403),
                  "GET https://plex.tv/api/v2/home/users admin": dict(httpStatus=404),
                  resource_route.replace("switched", "admin"): routes[resource_route]}
    for account in [dict(home=True), dict(home=False, restricted=True), dict(home=False, protected=True), {}]:
        fixtures({**standalone, "GET https://plex.tv/api/v2/user admin": dict(id=42, **account)})
        run("login", fail=True)
        assert not state.exists()
    fixtures({**standalone, "GET https://plex.tv/api/v2/user admin": dict(id=42, username="Solo", home=False)})
    assert run("login") == [dict(id="42", title="Solo", protected=False)]
    run("profile", "43", line="\n", fail=True)
    assert run("profile", "42", line="\n") == libs
    assert "admin" not in state.read_text()
    fixtures()
    run("login")
    missing_resource = {key: value for key, value in routes.items() if key != resource_route}
    (root / "routes").write_text(json.dumps(missing_resource))
    run("profile", "42", line="0000\n", fail=True)
    assert not state.exists()
if __name__ == "__main__":
    subprocess.run([here / "build.sh", "--mock"], check=True)
    with tempfile.TemporaryDirectory(dir=here / ".blood") as tmp:
        root = Path(tmp)
        resource_test()
    with tempfile.TemporaryDirectory(dir=here / ".blood") as tmp:
        root = Path(tmp)
        preview = root / "preview-build"
        shutil.copytree(here, preview, ignore=shutil.ignore_patterns(".blood", "plex", "plex-mock"))
        subprocess.run([preview / "build.sh", "--preview-mock"], check=True)
        signin_test(preview / "plex-mock")
        suite()
    print("Plex mock CLI tests passed")
