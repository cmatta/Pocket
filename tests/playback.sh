#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/pocket-playback.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
# Leave enough time to test pausing and out-of-order artwork delivery.
python3 - "$work/silent.wav" <<'PY'
import sys, wave
with wave.open(sys.argv[1], "wb") as wav:
    wav.setparams((2, 2, 44100, 0, "NONE", ""))
    wav.writeframes(bytes(44100 * 4 * 2))
PY
afconvert -f flac -d flac "$work/silent.wav" "$work/silent.flac"
sips -z 300 600 audio/fixtures/art.jpg --out "$work/current.jpg" >/dev/null
sips -z 600 300 audio/fixtures/art.jpg --out "$work/old.jpg" >/dev/null
# Link only the media exports, leaving the app entry point and real Plex tools out.
mkdir -p "$work/core/src"
cp src/media*.blood "$work/core/src/"
cp package.blood "$work/core/"
(cd "$work/core" && blood build pocket --emit staticlib --emit-header pocket.h -o media.a)
clang -fobjc-arc -Wall -Werror -Inative -I"$work/core" tests/playback.m native/Media.m \
    "$work/core/media.a" -framework AppKit -framework AVFoundation -o "$work/playback"
"$work/playback" "$work"
python3 - "$work/thumbnails" <<'PY'
import hashlib, pathlib, sys
cover = pathlib.Path(sys.argv[1]) / hashlib.sha256(b"current").hexdigest()
assert 0 < cover.stat().st_size <= 256 * 1024, "missing or oversized cached cover"
PY
