#!/bin/sh
# Run from the package root; offline tests build from disposable source copies.
set -eu
output=$1
shift
work=$(mktemp -d "${TMPDIR:-/tmp}/Pocket-core.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export MACOSX_DEPLOYMENT_TARGET=26.0
blood build pocket --emit staticlib --emit-header "$work/pocket.h" -o "$work/pocket.a"
xcrun clang -O2 -fobjc-arc -Wall -Wextra -Werror "$@" -I"$work" \
    native/Entry.c native/Mac.m native/Media.m native/Jobs.m "$work/pocket.a" \
    -framework AppKit -framework AVFoundation -framework Foundation -o "$output"
