// Unit test for runtime/hle/guest_arena.c: guest-window placement, alignment, exhaustion and reboot reset.
// Build/run: tools/test_guest_arena.sh (or clang tools/test_guest_arena.c runtime/hle/guest_arena.c).
#include <assert.h>
#include <stdint.h>
#include <stdio.h>

#include "../runtime/hle/guest_arena.h"
#include "../runtime/rt.h"

// The arena calls plat_commit before returning (a no-op on macOS/Android; a real commit on Windows).
void plat_commit(uint64_t addr, uint64_t size) { (void)addr; (void)size; }

int main(void) {
    hle_guest_arena_reset();
    assert(hle_guest_arena_used() == 0);

    void *a = hle_guest_arena_alloc(0x1000, 0);
    assert(a && (uintptr_t)a == GUEST_ARENA_BASE);
    assert(hle_guest_arena_used() == 0x1000);

    void *b = hle_guest_arena_alloc(0x2001, 0);
    assert(b && (uintptr_t)b >= (uintptr_t)a + 0x1000);
    assert(((uintptr_t)b & 0xfff) == 0);
    assert(hle_guest_arena_used() >= 0x3001);

    void *c = hle_guest_arena_alloc(0x1000, 0x10000);  // 64 KB alignment
    assert(c && ((uintptr_t)c & 0xffff) == 0);
    assert((uintptr_t)c >= (uintptr_t)b + 0x2001);

    // A request larger than the whole arena fails without moving the bump pointer.
    uint64_t used = hle_guest_arena_used();
    assert(hle_guest_arena_alloc(GUEST_ARENA_SIZE, 0) == NULL);
    assert(hle_guest_arena_alloc(0, 0) == NULL);
    assert(hle_guest_arena_used() == used);

    // Filling the rest wholesale is allowed, then no further small allocation fits.
    assert(hle_guest_arena_alloc(GUEST_ARENA_SIZE - used, 0) != NULL);
    assert(hle_guest_arena_alloc(0x1000, 0) == NULL);

    // A reboot wipes the guest window: the arena starts over at its base.
    hle_guest_arena_reset();
    assert(hle_guest_arena_used() == 0);
    void *again = hle_guest_arena_alloc(0x1000, 0);
    assert(again && (uintptr_t)again == GUEST_ARENA_BASE);

    printf("guest_arena: OK (base %#llx, size %llu MB)\n", (unsigned long long)GUEST_ARENA_BASE,
           (unsigned long long)(GUEST_ARENA_SIZE >> 20));
    return 0;
}
