// Smoke test for the Darwin platform layer (runtime/platform/macos.c + darwin_common.h): guest window claim/reset,
// monotonic clock, system info, child processes, tree removal, and the crash handler's fault path.
// Build/run: tools/test_darwin_platform.sh (macOS only).
#include <dlfcn.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include "../runtime/platform.h"
#include "../runtime/rt.h"

// The runtime's fault plumbing (dispatch.c normally): the handler calls these.
int g_fault_wnr = -1;  // (runtime/dispatch.c: what the handler learned about the fault)
bool rt_fault_watch(uint64_t fa, uint64_t pc) { (void)fa; (void)pc; return false; }
void rt_fault_report(const char *what, uint64_t fa, uint64_t pc, uint64_t lr) {
    (void)what; (void)fa; (void)pc; (void)lr;
    _exit(42);
}

int main(void) {
    // Claim a slice of the guest window exactly, write/read it, then reset it (as an in-place reboot does).
    const uint64_t lo = GUEST_LO + 0x300000000ull;  // (a part of the window the game's own layout doesn't map)
    const uint64_t size = 1ull << 20;
    if (!plat_reserve_guest(lo, lo + size)) { fprintf(stderr, "reserve failed\n"); return 1; }
    volatile uint64_t *p = (volatile uint64_t *)(uintptr_t)lo;
    p[0] = 0x123456789abcdef0ull;
    if (p[0] != 0x123456789abcdef0ull) { fprintf(stderr, "guest window not writable\n"); return 1; }
    if (!plat_reset_guest(lo, lo + size)) { fprintf(stderr, "reset failed\n"); return 1; }
    if (p[0] != 0) { fprintf(stderr, "guest window not zero after reset\n"); return 1; }

    uint64_t t0 = plat_now_ns();
    plat_sleep_until_ns(t0 + 2000000);
    uint64_t t1 = plat_now_ns();
    if (t1 < t0 + 1000000) { fprintf(stderr, "plat_now_ns/sleep off: %llu -> %llu\n",
                                     (unsigned long long)t0, (unsigned long long)t1); return 1; }

    PlatSysInfo si = {0};
    plat_system_info(&si);
    if (!si.os[0] || !si.cpu[0] || si.cores <= 0 || !si.ram) {
        fprintf(stderr, "system info incomplete: '%s' '%s' %d %llu\n", si.os, si.cpu, si.cores,
                (unsigned long long)si.ram);
        return 1;
    }
    printf("system: %s, %s, %d cores, %llu MB, %s\n", si.os, si.cpu, si.cores,
           (unsigned long long)(si.ram >> 20), si.package ? si.package : "folder");

    // A child process, its exit code (as the game code builder waits for it), and a process group kill.
    char *const argv[] = {(char *)"/bin/sh", (char *)"-c", (char *)"exit 7", NULL};
    PlatProc proc = plat_spawn((const char *const *)argv, NULL, false);
    if (!proc) { fprintf(stderr, "spawn failed\n"); return 1; }
    if (plat_proc_wait(proc, true) != 7) { fprintf(stderr, "child exit code not 7\n"); return 1; }

    char *const sleeper[] = {(char *)"/bin/sh", (char *)"-c", (char *)"sleep 30", NULL};
    proc = plat_spawn((const char *const *)sleeper, NULL, false);
    if (!proc) { fprintf(stderr, "spawn (sleep) failed\n"); return 1; }
    plat_proc_kill(proc);

    // plat_remove_tree, as the setup's cleanup uses it.
    char dir[] = "/tmp/botw_platform_test_XXXXXX";
    if (!mkdtemp(dir)) { perror("mkdtemp"); return 1; }
    char sub[256], file[256];
    snprintf(sub, sizeof sub, "%s/a/b", dir);
    snprintf(file, sizeof file, "%s/a/b/f", dir);
    char mk[512];
    snprintf(mk, sizeof mk, "mkdir -p '%s' && : > '%s'", sub, file);
    if (system(mk) != 0 || !plat_remove_tree(dir)) { fprintf(stderr, "remove_tree failed\n"); return 1; }

    // BOTW's null-page read: a plain LDR from address 0 in the game's own module answers 0 and goes on (the Slate
    // camera / rune target tag, docs 3.3 #5). The helper dylib's name contains "botwgame".
    plat_crash_handler_install();
    const char *lib = getenv("BOTW_NULL_READ_LIB");
    if (lib && *lib) {
        void *h = dlopen(lib, RTLD_NOW | RTLD_LOCAL);
        if (!h) { fprintf(stderr, "dlopen(%s): %s\n", lib, dlerror()); return 1; }
        int (*read_null)(const void *) = (int (*)(const void *))dlsym(h, "test_read_null");
        if (!read_null) { fprintf(stderr, "dlsym(test_read_null) failed\n"); return 1; }
        int v = read_null(NULL);
        if (v != 0) { fprintf(stderr, "null read answered %d, not 0\n", v); return 1; }
    } else {
        fprintf(stderr, "BOTW_NULL_READ_LIB not set: skipping the null-read path\n");
    }

    // The crash handler: a plain fault reaches rt_fault_report (exit 42). In a child, so this process lives on.
    pid_t child = fork();
    if (child == 0) {
        plat_crash_handler_install();
        *(volatile int *)(uintptr_t)0x10 = 1;
        _exit(0);
    }
    int st = 0;
    waitpid(child, &st, 0);
    if (!WIFEXITED(st) || WEXITSTATUS(st) != 42) {
        fprintf(stderr, "crash handler did not reach rt_fault_report (status %#x)\n", st);
        return 1;
    }

    printf("darwin platform: OK\n");
    return 0;
}
