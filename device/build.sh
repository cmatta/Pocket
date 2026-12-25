#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=26.0
python3 deps.py
mkdir -p .build
cd .build
if [[ ! -f libgpod.tar.bz2 ]]; then
  curl -fLsS https://deb.debian.org/debian/pool/main/libg/libgpod/libgpod_0.8.3.orig.tar.bz2 -o download
  mv download libgpod.tar.bz2
fi
echo '638a7959d04e95f1e62abad02bd33702e4e8dfef98485ac7d9d50395c37e955d  libgpod.tar.bz2' | shasum -a 256 -c -
work=$(mktemp -d ./source.XXXXXX)
trap 'rm -rf "$work"' EXIT
tar xjf libgpod.tar.bz2 -C "$work"
src=$work/libgpod-0.8.3/src
cat > config.h <<'EOF'
#define GETTEXT_PACKAGE "libgpod"
#define HAVE_UNISTD_H 1
#define HAVE_STRUCT_TM_TM_GMTOFF 1
#define HAVE_GDKPIXBUF 1
#define HAVE_G_CHECKSUM_RESET 1
#define HAVE_G_INT64_EQUAL 1
#define HAVE_G_INT64_HASH 1
#define HAVE_G_MAPPED_FILE_UNREF 1
#define HAVE_LIBXML 1
#define LIBGPOD_BLOB_DIR "/nonexistent"
EOF
# No SQLite/mobile-device support on Video. Propagate artwork write failures.
sed -i '' 's/^        ipod_write_artwork_db (itdb);/        if (ipod_write_artwork_db (itdb) != 0) return FALSE;/' "$src/itdb_itunesdb.c"
# The upstream lookup helper creates an Artwork directory even during reads.
sed -i '' 's/filename = ipod_db_get_artwork_db_path (itdb_get_mountpoint/filename = itdb_get_artworkdb_path (itdb_get_mountpoint/' "$src/db-artwork-parser.c"
# Only use the validated control directory. Avoid enumerating the FAT root
# looking for alternate mobile device layouts (can block on FSKit).
sed -i '' 's/{p_iphone, p_ipod, p_mobile, NULL}/{p_ipod, NULL}/' "$src/itdb_itunesdb.c"
# Album thumbnails must be direct children of Artwork, never photo paths.
sed -i '' '/if (strlen (item->filename) < 2)/i\
    if (!item->filename || !g_regex_match_simple ("^:F[0-9]+_[0-9]+[.]ithmb$", item->filename, G_REGEX_CASELESS, 0)) return NULL;
 /\/\* FIXME: Hack \*\//,/^    return filename;/c\
    return filename;
' "$src/itdb_thumb.c"
sources=()
for f in "$src"/*.c; do
  [[ $f == */itdb_sqlite.c ]] || sources+=("$f")
done
clang -O2 -Wno-deprecated-declarations -Wno-\#pragma-messages -Wno-incompatible-pointer-types \
  ${TEST_FIXTURE:+-DTEST_FIXTURE} -DHAVE_CONFIG_H=1 -I. -I"$src" \
  "${sources[@]}" ../bridge.m -framework Foundation -lz -lxml2 \
  -I"$(xcrun --show-sdk-path)/usr/include/libxml2" \
  -Itahoe/glib/include/glib-2.0 -Itahoe/glib/lib/glib-2.0/include \
  -Itahoe/gdk-pixbuf/include/gdk-pixbuf-2.0 -Itahoe/gettext/include \
  -Ltahoe/glib/lib -Ltahoe/gettext/lib -Ltahoe/gdk-pixbuf/lib \
  -lgdk_pixbuf-2.0 -lgmodule-2.0 -lgobject-2.0 -lglib-2.0 -lintl \
  -Wl,-headerpad_max_install_names -o "bridge${TEST_FIXTURE:+-test}"
python3 ../deps.py stage "bridge${TEST_FIXTURE:+-test}"
if [[ -z ${TEST_FIXTURE:-} ]]; then
  mkdir -p candidate
  cp bridge candidate/
  ditto Frameworks candidate/Frameworks
  (cd .. && blood build -o .build/candidate/ipod)
  if [[ -z ${IPOD_STAGE_ONLY:-} ]]; then
    # Publish the coordinator last. A failed compile leaves the old CLI intact.
    ditto Frameworks ../Frameworks
    for file in bridge ipod; do
      if [[ -f candidate/$file ]]; then
        cp "candidate/$file" "$work/$file"
        mv -f "$work/$file" "../$file"
      fi
    done
  fi
fi
