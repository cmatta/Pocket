#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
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
tests/playback.sh
(
  work=$(mktemp -d "${TMPDIR:-/tmp}/Pocket-about.XXXXXXXX")
  trap 'rm -rf "$work"' EXIT
  clang -fobjc-arc -Wall -Wextra -Werror tests/about.m ui/src/About.m -framework AppKit -o "$work/about"
  "$work/about"
  echo "About Pocket menu and links passed."
)
python3 tests/pipeline.py
if [[ ${POCKET_VISIBLE_TESTS:-0} == 1 ]]; then
  python3 tests/qa_appkit.py
  python3 tests/pipeline.py --app
else
  echo "Offscreen verification complete. GitHub Actions also runs visible AppKit tests (POCKET_VISIBLE_TESTS=1)."
fi
