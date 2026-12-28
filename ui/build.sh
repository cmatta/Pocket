#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
target="${POCKET_UI_TARGET:-$PWD/build/Pocket.app}"
identity=${POCKET_SIGN_IDENTITY:--}
if [[ "$identity" != - && -z ${POCKET_PROFILE:-} ]]; then
    echo 'Set POCKET_PROFILE to the Developer ID profile for com.cmatta.Pocket.' >&2
    exit 1
fi
root=$PWD
bundle_id=$(plutil -extract CFBundleIdentifier raw native/Info.plist)
check_target() {
    if [[ "$target" != /*.app || -L "$target" ]]; then
        echo 'Expected an absolute, non-symlink .app path.' >&2
        exit 1
    fi
    if [[ -e "$target" ]]; then
        local id
        id=$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist" 2>/dev/null || true)
        if [[ "$id" != "$bundle_id" && "$id" != local.pocket.blood-preview &&
              ! ( "$target" == "$root/build/Pocket.app" && "$id" == local.pocket.plex-ipod ) ]]; then
            echo 'Refusing to replace an unrelated app.' >&2
            exit 1
        fi
        if ps -axo comm= | grep -Fx "$target/Contents/MacOS/Pocket" >/dev/null; then
            echo 'Close Pocket before replacing it.' >&2
            exit 1
        fi
    fi
}
check_target
work=$(mktemp -d "${TMPDIR:-/tmp}/Pocket-ui.XXXXXXXX")
cleanup() {
    if [[ -e "$work/previous.app" && ! -e "$target" ]]; then
        mv "$work/previous.app" "$target" || { echo "Original app retained in $work" >&2; return 1; }
    fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/src" build
cp ui/package.{blood,lock} "$work/"
# The root suite tests the AppKit entry and its helpers. Here test the Blood
# window against the shared runtime without linking the AppKit entry point.
for source in src/*.blood; do
    [[ "$source" == *_tests.blood ]] || cp "$source" "$work/src/"
done
cp ui/src/*.blood ui/src/{Keychain,About,PlaylistInput,Player,AirPlay,ResourceLoader,NowPlaying}.m "$work/src/"
export MACOSX_DEPLOYMENT_TARGET=26.0
app="$work/Pocket.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp native/Info.plist "$app/Contents/"
install -m 644 CHANGELOG.md "$app/Contents/Resources/"
mkdir "$work/Pocket.iconset"
clang -fobjc-arc native/Icon.m -framework AppKit -o "$work/icon"
"$work/icon" "$work/master.png"
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        suffix=""
        if [[ $scale == 2 ]]; then suffix="@2x"; fi
        sips -Z "$((size * scale))" "$work/master.png" \
            --out "$work/Pocket.iconset/icon_${size}x${size}${suffix}.png" >/dev/null
    done
done
iconutil -c icns "$work/Pocket.iconset" -o "$app/Contents/Resources/Pocket.icns"
mkdir "$work/plex"
clang -Wall -Wextra -Werror -fobjc-arc -framework AppKit -framework IOKit ui/volumes.m -o "$app/Contents/MacOS/volumes"
if [[ ${POCKET_USE_BUILT_DEVICE:-0} != 1 ]]; then device/build.sh; fi
cp device/ipod device/bridge "$app/Contents/MacOS/"
python3 device/deps.py bundle "$app/Contents"
licenses="$app/Contents/Resources/Licenses"
install -m 644 LICENSE "$licenses/Pocket.txt"
cp -R licenses/Blood "$licenses/"
cp -R audio/notices "$licenses/FFmpeg"
if [[ ! -x audio/ffmpeg || ! -x audio/ffprobe ]]; then sh audio/build-ffmpeg.sh; fi
mkdir "$work/audio"
cp -R audio/{src,package.blood} "$work/audio/"
(cd "$work/audio" && blood build -o "$app/Contents/MacOS/convert")
cp audio/{ffmpeg,ffprobe} "$app/Contents/MacOS/"
cp -R audio/notices "$app/Contents/Resources/FFmpeg"
install -m 644 audio/build-ffmpeg.sh "$app/Contents/Resources/FFmpeg/"
cp -R plex/{src,build.sh,package.blood,main.m,worker.inc,stream.inc} "$work/plex/"
if [[ -n ${POCKET_PROFILE:-} ]]; then
    [[ "$identity" != - ]] || { echo "Developer ID required for a profile" >&2; exit 1; }
    security cms -D -i "$POCKET_PROFILE" -o "$work/profile.plist"
    python3 ui/provision.py "$work/profile.plist" "$app/Contents/Info.plist" "$work/entitlements.plist"
    cp "$POCKET_PROFILE" "$app/Contents/embedded.provisionprofile"
    sh "$work/plex/build.sh" --broker
else
    sh "$work/plex/build.sh" --preview
fi
cp "$work/plex/plex" "$app/Contents/MacOS/"
cd "$work"
blood check
if [[ ${POCKET_UI_TEST:-0} == 1 ]]; then
    blood lint
    blood test --release --guard
fi
blood build -o "$app/Contents/MacOS/Pocket"
sign=(codesign --force --sign "$identity")
if [[ "$identity" != - ]]; then
    sign+=(--options runtime --timestamp)
fi
for file in "$app"/Contents/Frameworks/*.dylib "$app"/Contents/MacOS/*; do
    [[ $(lipo -archs "$file") == arm64 ]] || { echo "Expected arm64: $file" >&2; exit 1; }
    # Signing the bundle below signs its main executable.
    if [[ "$file" == "$app/Contents/MacOS/Pocket" ]]; then continue; fi
    if [[ "$file" == "$app/Contents/MacOS/plex" ]]; then
        "${sign[@]}" -i "$bundle_id.plex" "$file"
    else
        "${sign[@]}" "$file"
    fi
done
if [[ -n ${POCKET_PROFILE:-} ]]; then
    hash=$(codesign -dvvv "$app/Contents/MacOS/plex" 2>&1 | sed -n 's/^CDHash=//p')
    [[ ${#hash} == 40 ]] || exit 1
    plutil -insert PocketPlexCDHash -string "$hash" "$app/Contents/Info.plist"
    sign+=(--entitlements "$work/entitlements.plist")
fi
"${sign[@]}" "$app"
codesign --verify --strict --deep "$app"
cd "$root"
if [[ ${1:-} == --release ]]; then
    ditto -c -k --keepParent "$app" "$work/Pocket.zip"
    # Include the source used for this build, even outside a Git checkout.
    # Never archive the working directory, signing material or test data.
    zip -q -MM "$work/Pocket-sources.zip" \
        LICENSE README.md CHANGELOG.md AGENTS.md BLOOD_GUIDE.md licenses/README.md licenses/Blood/{LICENSE,THIRD-PARTY-NOTICES.md,UNICODE-LICENSE.txt} \
        build.sh verify.sh notarize.sh package.{blood,lock} src/*.blood src/appkit/*.blood \
        {ui,audio,device,plex}/{README.md,package.blood,build.sh,src/*.blood} {ui,device,plex}/test.py \
        ui/{package.lock,flow.blood,provision.py,volumes.m,src/Keychain.m,src/About.m,src/PlaylistInput.m,src/Player.m,src/AirPlay.m,src/ResourceLoader.m,src/NowPlaying.m} \
        native/*.{c,m,h,plist,sh} plex/{main.m,stream.inc,worker.inc} \
        audio/.build/ffmpeg-8.1.4.tar.xz audio/{build-ffmpeg.sh,test.sh,test_broker.py} \
        audio/notices/{COPYING.LGPLv2.1,FFmpeg.txt} audio/fixtures/{alac.m4a,art.jpg,silence.{aac,aiff,flac,m4a,mp3,ogg,opus,wav}} \
        device/.build/libgpod.tar.bz2 device/{bridge.m,deps.py,platform.m,test.sh,test-images.sh,test_images.py} \
        tests/*.{h,inc,m,py,sh} docs/{*.md,album-transfer.png}
fi
check_target
if [[ -e "$target" ]]; then
    mv "$target" "$work/previous.app"
fi
mv "$app" "$target"
if [[ ${1:-} == --release ]]; then
    mv "$work/Pocket.zip" "$work/Pocket-sources.zip" build/
fi
