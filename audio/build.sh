#!/bin/sh
set -eu
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=26.0
sh ./build-ffmpeg.sh
blood build -o convert
