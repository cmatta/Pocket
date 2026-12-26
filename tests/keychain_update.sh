#!/bin/bash
# Developer ID only. Exercise the real Keychain using two disposable service
# names and a mock server. Never read or write Pocket's actual session.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${POCKET_PROFILE:?Set a Developer ID profile}"
: "${POCKET_SIGN_IDENTITY:?Set a Developer ID identity}"
work=$(mktemp -d "${TMPDIR:-/tmp}/Pocket-keychain.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/Pocket.app"
bin="$app/Contents/MacOS"
mkdir -p "$bin"
cp native/Info.plist "$app/Contents/"
cp "$POCKET_PROFILE" "$app/Contents/embedded.provisionprofile"
security cms -D -i "$POCKET_PROFILE" -o "$work/profile.plist"
python3 ui/provision.py "$work/profile.plist" native/Info.plist "$work/entitlements.plist"
python3 - "$work/Keychain.m" <<'PY'
import sys, uuid
from pathlib import Path
source = Path("ui/src/Keychain.m").read_text()
for name in ("com.cmatta.Pocket.plex.session", "org.plex-ipod-sync.plex.preview"):
    if source.count(name) != 1:
        raise SystemExit("Review test Keychain isolation before running")
    source = source.replace(name, "com.cmatta.Pocket.test." + str(uuid.uuid4()))
Path(sys.argv[1]).write_text(source)
PY
cat >> "$work/Keychain.m" <<'EOF'

int main(int argc, char **argv) {
    @autoreleasepool {
        int32_t mode = pocket_session_dispatch();
        if (mode >= 0) return mode;
        if (argc != 2 || mode != -2) return 1;
        NSString *action = [NSString stringWithUTF8String:argv[1]];
        NSTask *child = [NSTask new];
        child.executableURL = NSBundle.mainBundle.executableURL;
        child.arguments = @[[action substringFromIndex:5]];
        if (![child launchAndReturnError:nil]) return 1;
        [child waitUntilExit];
        printf("Build %d: %s exit %d\n", BUILD_NUMBER, argv[1], child.terminationStatus);
        return child.terminationStatus;
    }
}
EOF
# Only the private socket carries the mock session. Each invocation also
# checks that the app verified the peer before serving that request.
cat > "$work/helper.c" <<'EOF'
#include <sys/socket.h>
#include <stdint.h>
#include <string.h>
int main(int argc, char **argv) {
    if (argc != 2) return 1;
    char data[] = "{\"client\":\"mock\",\"scope\":[1,2,3],\"server\":{\"token\":\"fixture\"}}";
    uint32_t size = !strcmp(argv[1], "signin") ? sizeof data - 1 : 0;
    int32_t status;
    if (send(3, &size, 4, 0) != 4 || (size && send(3, data, size, 0) != size) ||
        recv(3, &status, 4, MSG_WAITALL) != 4 || status ||
        recv(3, &size, 4, MSG_WAITALL) != 4) return 2;
    if (strcmp(argv[1], "worker")) return size != 0;
    char reply[512] = {0};
    return size >= sizeof reply || recv(3, reply, size, MSG_WAITALL) != size ||
           !strstr(reply, "\"token\":\"fixture\"");
}
EOF
sign=(codesign -fs "$POCKET_SIGN_IDENTITY" --options runtime --timestamp=none)
clang "$work/helper.c" -o "$bin/plex"
"${sign[@]}" -i com.cmatta.Pocket.plex "$bin/plex"
hash() { codesign -dvvv "$1" 2>&1 | sed -n 's/^CDHash=//p'; }
plutil -insert PocketPlexCDHash -string "$(hash "$bin/plex")" "$app/Contents/Info.plist"
build() {
    clang -DBUILD_NUMBER="$1" -fobjc-arc -framework Foundation -framework Security \
        "$work/Keychain.m" -o "$work/main"
    mv "$work/main" "$bin/Pocket"
    "${sign[@]}" --entitlements "$work/entitlements.plist" "$app"
}
build 1
old=$(hash "$app")
"$bin/Pocket" test-signin
trap '"$bin/Pocket" test-logout; rm -rf "$work"' EXIT
build 2
[[ -n "$old" && "$old" != "$(hash "$app")" ]]
"$bin/Pocket" test-worker
