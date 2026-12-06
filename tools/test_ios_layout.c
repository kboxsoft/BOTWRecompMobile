// Compile-time check of the iOS 5.25 GB compact guest window (runtime/rt.h, docs section 5.1). Built for iOS only:
// tools/test_ios_compile.sh.
#include "../runtime/rt.h"

_Static_assert(GUEST_SIZE == 0x0150000000ull, "iOS window is 5.25 GB");
_Static_assert(HLE_OFF == 0x0008000000ull, "HLE at +128 MB");
_Static_assert(TLS_OFF == 0x0009000000ull, "TLS after HLE");
_Static_assert(HLE_HEAP_OFF == 0x000A000000ull, "HLE heap at +160 MB");
_Static_assert(HEAP_OFF == 0x0018000000ull, "game heap at +384 MB");
_Static_assert(HEAP_OFF + HEAP_MAX == 0x00E8000000ull, "heap ends where the stacks begin");
_Static_assert(GUEST_STACK_OFF == 0x00E8000000ull, "stacks at +3.625 GB");
_Static_assert(GUEST_STACK_OFF + 0x0040000000ull == 0x0128000000ull, "1 GB of stacks");
_Static_assert(ALIAS_OFF == 0x0130000000ull, "512 MB alias region at the top");
_Static_assert(ALIAS_OFF + ALIAS_SIZE == GUEST_SIZE, "alias reaches the window's end");
// (GUEST_ARENA_BASE is GUEST_LO + 0x1280_0000: inside the 128 MB gap before the alias region)
_Static_assert(GUEST_ARENA_SIZE == 0x00800000ull, "128 MB host-owned arena");

int main(void) { return 0; }
