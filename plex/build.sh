#!/bin/sh
set -eu
export MACOSX_DEPLOYMENT_TARGET=26.0
cd "$(dirname "$0")"
target=plex
case "${1:-}" in
  "") ;;
  --mock) target=plex-mock; set -- -DMOCK ;;
  --preview) set -- -DPOCKET_PREVIEW ;;
  --broker) set -- -DPOCKET_PREVIEW -DPOCKET_BROKER ;;
  --broker-mock) target=plex-mock; set -- -DPOCKET_PREVIEW -DPOCKET_BROKER -DMOCK ;;
  --preview-mock) target=plex-mock; set -- -DPOCKET_PREVIEW -DMOCK ;;
  *) exit 2 ;;
esac
out=".blood/$target-build"
mkdir -p "$out"
blood build plexcatalog --emit staticlib --emit-header "$out/catalog.h" -o "$out/catalog.a" >&2
xcrun clang -fobjc-arc -O2 -Wall -Wextra -Werror "$@" -I"$out" main.m "$out/catalog.a" \
  -framework Foundation -framework AppKit -framework Security \
  -framework ImageIO -framework CoreGraphics -framework AVFoundation -framework CoreMedia \
  -framework UniformTypeIdentifiers -o "$target"
