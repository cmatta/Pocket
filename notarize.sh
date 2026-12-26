#!/bin/bash
# Run after a Developer ID build has passed ./verify.sh.
set -euo pipefail
cd "$(dirname "$0")/build"
profile=${POCKET_NOTARY_PROFILE:-Pocket}
work=$(mktemp -d ./notary.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
ditto -x -k Pocket.zip "$work"
app="$work/Pocket.app"
codesign --verify --strict --deep -R '=anchor apple generic and identifier "com.cmatta.Pocket" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app"
xcrun notarytool submit Pocket.zip --keychain-profile "$profile" --wait --no-progress \
    --output-format json > "$work/result.json" || { cat "$work/result.json"; exit 1; }
cat "$work/result.json"
[[ $(plutil -extract status raw "$work/result.json") == Accepted ]] || exit 1
xcrun stapler staple "$app"
ditto -c -k --keepParent "$app" "$work/Pocket.zip"
ditto -x -k "$work/Pocket.zip" "$work/check"
check="$work/check/Pocket.app"
xcrun stapler validate "$check"
codesign --verify --deep --strict "$check"
spctl --assess --type execute --verbose=2 "$check"
mv "$work/Pocket.zip" Pocket.zip
shasum -a 256 Pocket.zip Pocket-sources.zip > SHA256SUMS.txt
