#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/pocket-traps.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/src"
cp package.blood "$work/"
cp src/grid.blood src/jobs.blood "$work/src/"
cat >"$work/src/entry.blood" <<'EOF'
namespace pocket
@export("pocket_main")
pub fn probe_main() -> u8 {
    assert false
    0
}
EOF
(cd "$work" && blood build pocket --emit staticlib --emit-header pocket.h -o pocket.a)

cat >"$work/probe.m" <<'EOF'
#import "Jobs.m"
#include <assert.h>

// Exercise the native digest failure path with an invalid nonempty slice.
@interface InvalidData : NSData
@end
@implementation InvalidData
- (NSUInteger)length { return 1; }
- (const void *)bytes { return NULL; }
@end

int main(void) {
    @autoreleasepool {
        assert(!digest([InvalidData new]));
        assert(blood_last_trap_code() && *blood_last_trap_msg());
        assert([digest([NSData data]) isEqual:@"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"]);
        assert(!blood_last_trap_code());

        // Both refusal and a valid offset of zero return zero.
        assert(!pocket_grid_target(0,1,1,10,0,1,NULL,1,10));
        assert(blood_last_trap_code());
        assert(!pocket_grid_target(0,1,1,10,0,1,NULL,0,10));
        assert(!blood_last_trap_code());
        assert(!pocket_browse_request(NULL,0,UINT64_MAX).limit);
        assert(!blood_last_trap_code());
        pocket_GridSlots slots = pocket_grid_slots(0,1,UINT64_MAX,42,2,1);
        assert(!blood_last_trap_code() && slots.first == 42 && slots.end == 42);
        slots = pocket_grid_slots(0,1,3,42,0,1e100);
        assert(!blood_last_trap_code() && slots.first == 0 && slots.end == 42);
        assert(!pocket_grid_evict(NULL,0,0,UINT64_MAX));
        assert(!blood_last_trap_code());
    }
}
EOF
xcrun clang -Wall -Wextra -Werror -fobjc-arc -DPOCKET_TEST -Inative -I"$work" "$work/probe.m" \
    "$work/pocket.a" -framework Foundation -o "$work/probe"
MOCK_DIR="$work" "$work/probe"
xcrun clang -Wall -Wextra -Werror -I"$work" native/Entry.c "$work/pocket.a" -o "$work/entry"
status=0
"$work/entry" 2>"$work/error" || status=$?
test "$status" = 1
grep -q '^Pocket: .*probe_main' "$work/error"
