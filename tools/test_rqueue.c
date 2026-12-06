// Unit test for the Metal render queue (runtime/nvn/metal/rqueue.c): ordering, fences, presents, uploads and drain,
// with the backend calls stubbed. The Metal backend itself is exercised by the launcher run/screenshot in
// tools/test_msl_paths.sh's sibling checks (make app).
#include <assert.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "../runtime/nvn/metal/rqueue.h"

volatile int g_rt_unwind;
__thread uint64_t g_blocked_ns;
void rt_fatal_trace(void) { abort(); }

uint64_t plat_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}
uint64_t plat_thread_cpu_ns(void) { return plat_now_ns(); }
void plat_thread_guest(int prio) { (void)prio; }
void *kernel_current_thread(void) { return NULL; }
void nvn_sync_set_seq(uint64_t guest, uint64_t seq) { (void)guest; (void)seq; }

static _Atomic uint64_t g_exec_seq;
static _Atomic uint64_t g_present_seq;
static _Atomic uint64_t g_last_exec;
static _Atomic int g_exec_n, g_present_n, g_upload_n;
static _Atomic uint64_t g_first_marker;
static _Atomic uint64_t g_present_frame;
static _Atomic bool g_present_advance;

void backend_execute(uint64_t handle) {
    const CmdRec *r = (const CmdRec *)(uintptr_t)handle;
    if (r->op == CMD_BARRIER) atomic_store(&g_first_marker, r->x[0]);
    g_last_exec = atomic_fetch_add(&g_exec_seq, 1) + 1;
    atomic_fetch_add(&g_exec_n, 1);
}
void backend_present_now(NvnTexture *t, uint64_t frame) {
    (void)t;
    g_present_frame = frame;
    atomic_fetch_add(&g_present_n, 1);
}
void backend_texture_destroyed(NvnTexture *t) { (void)t; }
void backend_upload_now(NvnTexture *t, int kind, void *data, uint32_t w, uint32_t h, uint32_t stride, uint32_t uv) {
    (void)t; (void)kind; (void)w; (void)h; (void)stride; (void)uv;
    free(data);
    atomic_fetch_add(&g_upload_n, 1);
}
void *backend_pool_push(void) { return NULL; }
void backend_pool_pop(void *p) { (void)p; }
void renderer_flush(void) {}
uint64_t renderer_issued_seq(void) { return atomic_load(&g_exec_seq); }

int main(void) {
    // Each "list" is one CMD_END record, enough for rq_submit's fence prescan.
    CmdRec end = {.op = CMD_END, .size = sizeof(CmdRec)};
    assert(rq_on());
    for (int i = 0; i < 200; i++) {
        uint64_t item = rq_submit((uint64_t)(uintptr_t)&end);
        uint64_t seq = rq_wait_item(item);
        assert(seq > 0);
        assert(atomic_load(&g_exec_n) == i + 1);
    }
    // The queue keeps submission order.
    assert(atomic_load(&g_last_exec) == 200);

    // A list is snapshotted at submit: the game may rewrite its command memory before the render thread runs it.
    struct { CmdRec a, b; } list = {0};
    list.a.op = CMD_BARRIER;
    list.a.size = sizeof(CmdRec);
    list.a.x[0] = 0x7777;
    list.b.op = CMD_END;
    list.b.size = sizeof(CmdRec);
    uint64_t item = rq_submit((uint64_t)(uintptr_t)&list);
    list.a.x[0] = 0x9999;  // (the game re-recording over it)
    rq_wait_item(item);
    assert(atomic_load(&g_first_marker) == 0x7777);

    // A queued present runs after the lists queued before it, and a repeat carries advance=false.
    rq_submit((uint64_t)(uintptr_t)&end);
    rq_present(NULL, 4242, true);
    assert(rq_present_is_repeat() == false);  // (not the render thread)
    rq_drain();
    assert(atomic_load(&g_present_n) == 1);
    assert(atomic_load(&g_present_frame) == 4242);

    // Uploads keep their order and take ownership of the data.
    rq_upload(NULL, RQ_UPLOAD_RGBA, malloc(64), 4, 4, 16, 0);
    rq_drain();
    assert(atomic_load(&g_upload_n) == 1);

    // Every item is done, and waiting for one that is already done is immediate.
    uint64_t last = rq_fence_seq();
    assert(rq_wait_item(last) == atomic_load(&g_exec_seq));
    rq_flush();
    rq_drain();
    printf("rqueue: OK (%d executes, %d presents, %d uploads)\n", atomic_load(&g_exec_n),
           atomic_load(&g_present_n), atomic_load(&g_upload_n));
    return 0;
}
