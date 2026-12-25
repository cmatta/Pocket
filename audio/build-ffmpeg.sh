#!/bin/sh
set -eu
cd "$(dirname "$0")"
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export MACOSX_DEPLOYMENT_TARGET=26.0
unset CFLAGS CPPFLAGS CXXFLAGS LDFLAGS CPATH LIBRARY_PATH PKG_CONFIG_PATH
test "$(uname -m)" = arm64 || { echo "Build on Apple silicon" >&2; exit 1; }

version=8.1.4
sha=8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac
archive=ffmpeg-$version.tar.xz
key=$(shasum -a 256 build-ffmpeg.sh | cut -d' ' -f1)
mkdir -p .build
cd .build
if [ ! -f "$archive" ]; then
    curl --fail --location --proto '=https' --retry 3 -o "$archive.part" "https://ffmpeg.org/releases/$archive"
    echo "$sha  $archive.part" | shasum -a 256 -c -
    mv "$archive.part" "$archive"
fi
echo "$sha  $archive" | shasum -a 256 -c -
if [ ! -f "$key/complete" ] || [ ! -f "$key/ffmpeg" ] || [ ! -f "$key/ffprobe" ]; then
    mkdir -p "$key"
    (
        cd "$key"
        tar -xf "../$archive" --strip-components 1
        ./configure --arch=arm64 --cc=clang --disable-autodetect --disable-network \
            --extra-cflags=-mmacosx-version-min=26.0 --extra-ldflags=-mmacosx-version-min=26.0 \
            --enable-static --disable-shared --disable-debug --disable-doc --enable-small \
            --disable-gpl --disable-nonfree --disable-version3 --disable-everything \
            --disable-ffplay --disable-avdevice --disable-swscale --enable-audiotoolbox \
            --enable-protocol=file \
            --enable-demuxer=aac,aiff,flac,mov,mp3,ogg,wav,mjpeg,image2,image_jpeg_pipe \
            --enable-parser=aac,flac,mpegaudio,opus,vorbis,mjpeg \
            --enable-decoder=aac,aac_fixed,alac,flac,mp3,mp3float,vorbis,opus,mjpeg \
            --enable-decoder='pcm_*' --enable-encoder=aac_at,wrapped_avframe,pcm_s16le \
            --enable-muxer=ipod,mp3,null,hash --enable-bsf=aac_adtstoasc \
            --enable-filter=aresample,aformat,anull,null,format,trim,atrim > configure.log
        make -j"$(sysctl -n hw.ncpu)" ffmpeg ffprobe > build.log 2>&1 || {
            tail -50 build.log >&2
            exit 1
        }
        touch complete
    )
fi
for bin in ffmpeg ffprobe; do
    file="$key/$bin"
    grep -qx '#define CONFIG_NETWORK 0' "$key/config.h"
    "$file" -L 2>&1 | grep -q 'GNU Lesser General Public'
    vtool -show-build "$file" | grep -Eq 'minos 26\.0$'
    test "$(lipo -archs "$file")" = arm64
    if otool -L "$file" | tail -n +2 | grep -Ev '^[[:space:]]+/(usr/lib|System/Library)/'; then
        echo "Unexpected dependency: $bin" >&2
        exit 1
    fi
    cp "$file" "../$bin"
done
../ffmpeg -hide_banner -encoders | grep -q ' aac_at '
