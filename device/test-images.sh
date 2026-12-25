#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ $# == 0 && $EUID != 0 && $(uname -s) == Darwin ]] || {
  echo "Run as an ordinary macOS user without arguments" >&2
  exit 1
}
IPOD_STAGE_ONLY=1 ./build.sh
TEST_FIXTURE=1 ./build.sh
python3 test_images.py
