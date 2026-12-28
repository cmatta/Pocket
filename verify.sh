#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

verify_playback() {
  # Use only the desktop's mock devices. Keep the release app and archives
  # intact, even when this check runs beside a full verification.
  export POCKET_VISIBLE_TESTS=0
  unset POCKET_DEVICE_APP POCKET_STRESS_COPY
  if [[ ! -x device/ipod || ! -x device/bridge || ! -d device/Frameworks || ! -d device/.build/tahoe ]]; then
    echo 'Run ./verify.sh once to build the cached device helpers.' >&2
    exit 1
  fi
  echo 'Playback: mock Plex, silent streaming, seeking and fallback'
  python3 ui/test.py
  echo 'Playback: desktop suite and isolated app build'
  mkdir -p build/playback
  POCKET_UI_TARGET="$PWD/build/playback/Pocket.app" POCKET_USE_BUILT_DEVICE=1 POCKET_UI_TEST=1 bash ui/build.sh
}

if [[ $# == 0 ]]; then
  python3 tests/effects.py
  tests/traps.sh
  POCKET_UI_TEST=1 ./build.sh
  TEST_FIXTURE=1 device/build.sh
  POCKET_DEVICE_APP="$PWD/build/Pocket.app" python3 ui/test.py
  for package in . plex device audio; do
    (
      cd "$package"
      blood check
      blood lint
      case "$package" in
        .|plex|audio) blood test --release --guard ;;
      esac
    )
  done
  audio/build.sh
  plex/build.sh
  python3 plex/test.py
  audio/test.sh
  device/test.sh
  python3 tests/qa_portable.py
elif [[ $# == 1 && $1 == --playback ]]; then
  verify_playback
else
  echo 'Usage: ./verify.sh [--playback]' >&2
  exit 2
fi
tests/playback.sh
(
  work=$(mktemp -d "${TMPDIR:-/tmp}/Pocket-appkit.XXXXXXXX")
  trap 'rm -rf "$work"' EXIT
  clang -fobjc-arc -Wall -Wextra -Werror tests/about.m ui/src/About.m -framework AppKit -o "$work/about"
  "$work/about"
  echo "About Pocket menu and links passed."
  clang -fobjc-arc -Wall -Wextra -Werror tests/playlist_input.m ui/src/PlaylistInput.m -framework AppKit -o "$work/playlist-input"
  "$work/playlist-input"
  echo "Playlist secondary-click routing passed."
  clang -mmacosx-version-min=26.0 -DPOCKET_PLAYER_TEST -fobjc-arc -Wall -Wextra -Werror ui/src/Player.m tests/player.m \
    -framework Foundation -framework AVFoundation -framework CoreMedia -o "$work/player"
  TMPDIR="$work/" "$work/player"
  echo "Silent AVPlayer item replacement, interruption and seek checks passed."
  clang -mmacosx-version-min=26.0 -fobjc-arc -Wall -Wextra -Werror ui/src/AirPlay.m tests/airplay.m \
    -framework AppKit -framework Foundation -framework AVKit -framework AVFoundation -o "$work/airplay"
  "$work/airplay"
  echo "Offscreen AirPlay picker binding, hit testing and resize checks passed."
  clang -mmacosx-version-min=26.0 -fobjc-arc -Wall -Wextra -Werror ui/src/ResourceLoader.m tests/resource_loader.m \
    -framework AVFoundation -framework Foundation -framework CoreMedia -framework UniformTypeIdentifiers -o "$work/resource-loader"
  "$work/resource-loader"
  echo "Silent AVFoundation resource loading and cancellation checks passed."
  clang -mmacosx-version-min=26.0 -fobjc-arc -Wall -Wextra -Werror -Iui/src tests/now_playing.m \
    -framework Foundation -framework MediaPlayer -o "$work/now-playing"
  "$work/now-playing"
  echo "Mock Now Playing metadata and remote command checks passed."
)
if [[ ${1:-} == --playback ]]; then
  echo 'Playback checks passed: build/playback/Pocket.app. Run ./verify.sh before release.'
  exit 0
fi
python3 tests/pipeline.py
if [[ ${POCKET_VISIBLE_TESTS:-0} == 1 ]]; then
  python3 tests/qa_appkit.py
  python3 tests/pipeline.py --app
else
  echo "Offscreen verification complete. GitHub Actions also runs visible AppKit tests (POCKET_VISIBLE_TESTS=1)."
fi
