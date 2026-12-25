#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ $(uname -m) == arm64 ]] || { echo "Build on Apple silicon" >&2; exit 1; }
case "${1:-}" in
  --ui) export POCKET_USE_BUILT_DEVICE=1 ;;
  "") sh audio/build-ffmpeg.sh ;;
  *) echo 'Usage: ./build.sh [--ui]' >&2; exit 1 ;;
esac
export POCKET_UI_TARGET="$PWD/build/Pocket.app"
exec bash ui/build.sh --release
