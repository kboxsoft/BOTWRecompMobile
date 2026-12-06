// Guest-window arena (runtime/hle/guest_arena.h): see docs/APPLE-PORT-PLAN.md 3.3 #3.
#include <pthread.h>

#include "../hle.h"
#include "../platform.h"
#include "../rt.h"
#include "guest_arena.h"

static uint64_t g_next;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

void *hle_guest_arena_alloc(uint64_t size, uint64_t align) {
    if (align < 0x1000) align = 0x1000;
    if (!size || size > GUEST_ARENA_SIZE) return NULL;
    pthread_mutex_lock(&g_lock);
    if (!g_next) g_next = GUEST_ARENA_BASE;
    uint64_t a = (g_next + align - 1) & ~(align - 1);
    bool fits = a >= g_next && a - GUEST_ARENA_BASE <= GUEST_ARENA_SIZE && size <= GUEST_ARENA_SIZE - (a - GUEST_ARENA_BASE);
    if (fits) g_next = a + size;
    pthread_mutex_unlock(&g_lock);
    if (!fits) return NULL;
    plat_commit(a, size);
    return (void *)(uintptr_t)a;
}

void hle_guest_arena_reset(void) {
    pthread_mutex_lock(&g_lock);
    g_next = GUEST_ARENA_BASE;
    pthread_mutex_unlock(&g_lock);
}

// In-place reboot: the window is wiped, so every arena buffer is gone; start again from its base (the game's next
// boot re-creates its heaps). Without this the bump pointer would walk past the window after enough reboots.
RT_ON_RESET(guest_arena_reboot) { hle_guest_arena_reset(); }

uint64_t hle_guest_arena_used(void) {
    pthread_mutex_lock(&g_lock);
    uint64_t n = g_next ? g_next - GUEST_ARENA_BASE : 0;
    pthread_mutex_unlock(&g_lock);
    return n;
}
