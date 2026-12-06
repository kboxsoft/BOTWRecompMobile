// Host-owned guest memory: the gap above HEAP_MAX inside the guest window (runtime/rt.h GUEST_ARENA_*).
// The game dereferences these buffers as guest pointers and checks them against its 39-bit window; on macOS a host
// malloc/posix_memalign answer (47-bit) fails those checks, so anything the game reads directly must be allocated
// here. Allocations are 4 KB-aligned by default, zeroed, and live until the process ends (a reboot wipes the window).
#pragma once
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void *hle_guest_arena_alloc(uint64_t size, uint64_t align);  // NULL when the arena is full
void hle_guest_arena_reset(void);                             // (tests: a fresh boot starts from GUEST_ARENA_BASE)
uint64_t hle_guest_arena_used(void);

#ifdef __cplusplus
}
#endif
