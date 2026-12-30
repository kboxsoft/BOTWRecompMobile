// The built-in benchmark is Android + game 1.9.0 only (runtime/hle/benchmark.c, excluded off Android). The common
// callers (main.c, input.c, framepace.c) link against these no-ops on macOS/iOS.
#ifndef __ANDROID__
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

bool g_benchmark = false;
void benchmark_init(void) {}
void benchmark_boot(void) {}
void benchmark_vfr(void) {}
void benchmark_input(uint64_t *b, int32_t *lx, int32_t *ly, int32_t *rx, int32_t *ry) {
    (void)b; (void)lx; (void)ly; (void)rx; (void)ry;
}
const char *benchmark_save_dir(void) { return NULL; }
#endif
