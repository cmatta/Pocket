#!/bin/sh
set -eu
unset POCKET_BROKER
# Match the converter's physical output path when TMPDIR starts with /var.
cd -P "$(dirname "$0")"
d=$(mktemp -d .test.XXXXXXXX)
trap 'rm -rf "$d"' EXIT
cp fixtures/art.jpg "$d/art.jpg"
for bin in ffmpeg ffprobe; do
    test "$(./"$bin" -hide_banner -protocols | awk '/^  / {print $1}' | sort -u)" = file
done
cat > "$d/track" <<EOF
{"id":"1","title":"Silence & café","artist":"Test","album":"Album","albumArtist":"Various","genre":"Test","year":2026,"disc":1,"number":3,"duration":2000,"art":"$d/art.jpg"}
EOF
ln -s track "$d/linked"
cp "$d/track" "$d/oversize"
dd if=/dev/zero bs=1048576 count=1 2>/dev/null | tr '\000' ' ' >> "$d/oversize"
for bad in linked oversize; do
    if ./convert fixtures/silence.m4a "$d/$bad" "$d/rejected" 2>"$d/error"; then exit 1; fi
    grep -F "I/O error: " "$d/error" >/dev/null
done
hash_audio() {
    ./ffmpeg -v error -i "$1" -map 0:a:0 -c copy -f hash "$d/hash" -y
    cat "$d/hash"
}
for sample in fixtures/silence.* fixtures/alac.m4a; do
    cp "$sample" "$d/source"
    result=$(PATH=/usr/bin:/bin:/usr/sbin:/sbin ./convert "$d/source" "$d/track" "$d/out dir")
    file=$(echo "$result" | jq -er '.path')
    case "$file" in
        "$PWD/$d/out dir/"*) ;;
        *) exit 1 ;;
    esac
    expected=aac
    if [ "$sample" = fixtures/silence.mp3 ]; then expected=mp3; fi
    ./ffprobe -v error -show_streams -show_format -of json "$file" |
        jq -e --arg codec "$expected" '
        .streams[0].codec_name == $codec and .streams[1].disposition.attached_pic == 1 and
        (.format.tags | (.title == "Silence & café" or .title == "Silence & cafe\u0301") and .album_artist == "Various" and
        .date == "2026" and .disc == "1" and .track == "3" and .artist == "Test" and
        .genre == "Test" and .album == "Album")'
    if [ "$sample" = fixtures/silence.mp3 ] || [ "$sample" = fixtures/silence.m4a ]; then
        before=$(hash_audio "$d/source")
        after=$(hash_audio "$file")
        test -n "$before"
        test "$before" = "$after"
    fi
done
echo '{"art":""}' > "$d/track"
./convert "$d/source" "$d/track" "$d" | jq -e '.path | endswith(".m4a")'
if ./convert "$d/track" "$d/track" "$d" > "$d/stdout" 2> "$d/stderr"; then exit 1; fi
test ! -s "$d/stdout"
test -s "$d/stderr"

# A local playlist must not enable HTTP for nested media.
cat > "$d/playlist.m3u8" <<EOF
#EXTM3U
#EXT-X-TARGETDURATION:2
#EXT-X-MEDIA-SEQUENCE:0
#EXTINF:2,
http://127.0.0.1:1/segment.aac
#EXT-X-ENDLIST
EOF
if ./convert "$d/playlist.m3u8" "$d/track" "$d" > "$d/stdout" 2> "$d/stderr"; then exit 1; fi
test ! -s "$d/stdout"
test -s "$d/stderr"

# Keep the mock and its copy of convert isolated from the real sibling helper.
export MOCK="$PWD/$d"
cache="$MOCK/cache root"
mkdir "$cache"
cp ./convert "$d/convert"
if "$d/convert" "$d/source" "$d/track" "$d" > "$d/stdout" 2> "$d/stderr"; then exit 1; fi
grep -q 'missing ffprobe helper' "$d/stderr"
cp ./ffmpeg ./ffprobe "$d/"
prepare() {
    "$d/convert" prepare "$d/track" "$cache"
}
reject() {
    if prepare > "$d/stdout" 2> "$d/stderr"; then exit 1; fi
    test ! -s "$d/stdout"
    grep -q "$1" "$d/stderr" || { cat "$d/stderr" >&2; exit 1; }
}
echo '{"id":"one","title":"silent","art":"cover ID","extra":[1]}' > "$d/track"
reject 'missing plex helper'
/usr/bin/python3 test_broker.py "$MOCK"
cat > "$d/plex" <<'EOF'
#!/bin/sh
set -eu
test "$#" -eq 3
echo "$1 $2" >> "$MOCK/calls"
case "$1:$2" in
    'cover:cover ID') cp "$MOCK/art.jpg" "$3" ;;
    cover:bad) echo junk > "$3" ;;
    audio:bad) echo junk > "$3" ;;
    audio:interrupt) echo partial > "$3"; kill -TERM $$ ;;
    audio:*) cp "$MOCK/source" "$3" ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$d/plex"
prepare > "$d/result"
path=$(jq -er '.path' "$d/result")
art=$(jq -er '.art' "$d/result")
test -s "$art"
test -s "$path"
jq -e '.extra == [1] and .title == "silent" and .id == "one"' "$d/result"
folder=$(dirname "$path")
index="$folder/index.json"
test "$(basename "$folder" | wc -c)" -eq 65
echo '{"extra":[1],"title":"silent","id":"one","art":"cover ID"}' > "$d/track"
test "$(prepare | jq -er .path)" = "$path"
test "$(wc -l < "$d/calls")" -eq 2
# Flip one byte without changing the length or index.
/usr/bin/python3 - "$path" "$index" <<'PY'
import hashlib, json, pathlib, sys
path = pathlib.Path(sys.argv[1])
index = json.loads(pathlib.Path(sys.argv[2]).read_text())
data = bytearray(path.read_bytes())
assert hashlib.sha256(data).hexdigest() == index["sha256"]
data[len(data) // 2] ^= 1
assert path.write_bytes(data) == index["bytes"]
PY
old="$path"
path=$(prepare | jq -er .path)
test "$path" != "$old"
test "$(grep -c '^audio one$' "$d/calls")" = 2
test "$(prepare | jq -er .path)" = "$path"
# An older index has no trustworthy digest. Rebuild once.
jq 'del(.sha256)' "$index" > "$d/legacy"
mv "$d/legacy" "$index"
old="$path"
path=$(prepare | jq -er .path)
test "$path" != "$old"
test "$(prepare | jq -er .path)" = "$path"
echo '{"id":"two","art":"cover ID"}' > "$d/track"
test "$(prepare | jq -er .art)" = "$art"
test "$(grep -c '^cover ' "$d/calls")" = 1
echo '{"extra":[1],"title":"silent","id":"one","art":"cover ID"}' > "$d/track"
echo truncated > "$path"
prepare > "$d/result"
test "$(jq -er .path "$d/result")" != "$path"
echo '{' > "$index"
prepare > "$d/result"
path=$(jq -er .path "$d/result")
cp "$path" "$d/outside.m4a"
rm "$path"
ln -s "$MOCK/outside.m4a" "$path"
test "$(prepare | jq -er .path)" != "$path"
jq --arg path "$MOCK/outside.m4a" '.path=$path' "$index" > "$d/tampered"
mv "$d/tampered" "$index"
test "$(prepare | jq -er .path)" != "$MOCK/outside.m4a"
rm "$art"
previous=$(jq -er .path "$index")
prepare > "$d/result"
test -s "$art"
test "$(jq -er .path "$d/result")" != "$previous"
test "$(grep -c '^cover ' "$d/calls")" = 2
count=$(find "$cache" -name index.json | wc -l)
echo '{"id":"interrupt"}' > "$d/track"
reject 'plex audio failed'
echo '{"id":"bad"}' > "$d/track"
reject 'cannot read audio'
echo '{"id":"one","art":"bad"}' > "$d/track"
reject 'invalid cover'
test "$(find "$cache" -name index.json | wc -l)" -eq "$count"
test -z "$(find "$cache" -type f ! -name '*.*' -print)"
echo '{"id":"no art"}' > "$d/track"
prepare | jq -e '.art == "" and (.path | endswith(".m4a"))'
