"""Drive a copy of convert with pipes and local fixtures, without a plex executable."""
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys


def main(work):
    root = work / "broker cache"
    root.mkdir()
    track = work / "broker track.json"
    command = [work / "convert", "prepare", track, root]
    env = dict(os.environ, POCKET_BROKER="1")
    data = {"id": 'track "A"\n', "art": "café", "title": "private title"}
    track.write_text(json.dumps(data))
    with subprocess.Popen(command, env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            for kind, key, fixture in [("cover", "art", "art.jpg"), ("audio", "id", "source")]:
                assert select.select([child.stderr], [], [], 5)[0], "request was not flushed"
                line = child.stderr.readline()
                prefix = b"POCKET_FETCH:"
                assert line.startswith(prefix) and line.endswith(b"\n"), line
                action, identifier, dest = json.loads(line[len(prefix):].decode("utf-8"))
                assert (action, identifier) == (kind, data[key])
                assert root.resolve() in Path(dest).resolve().parents
                shutil.copyfile(work / fixture, dest)
                child.stdin.write(b"1\n")
                child.stdin.flush()
            out, err = child.communicate(timeout=10)
            assert child.returncode == 0 and not err, err
        finally:
            if child.poll() is None:
                child.kill()
    ready = json.loads(out)
    assert Path(ready["path"]).is_file() and Path(ready["art"]).is_file()
    hit = subprocess.run(command, env=env, input=b"", capture_output=True, timeout=5, check=True)
    assert not hit.stderr and json.loads(hit.stdout) == ready

    track.write_text('{"id":"failed"}')
    for response, error in [(b"0\n", b"fetch failed"), (b"1", b"closed stdin"),
                            (b"x\n", b"invalid fetch broker reply"), (b"1\n", b"empty audio")]:
        result = subprocess.run(command, env=env, input=response, capture_output=True, timeout=5)
        assert result.returncode and not result.stdout
        assert result.stderr.startswith(b'POCKET_FETCH:["audio","failed",')
        assert error in result.stderr, result.stderr
    assert len(list(root.rglob("index.json"))) == 1


if __name__ == "__main__":
    main(Path(sys.argv[1]))
