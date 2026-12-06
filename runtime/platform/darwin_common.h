// What the macOS and iOS host layers share (runtime/platform.h): the Mach / POSIX pieces that are the same on both.
// Included once by each one's host layer (macos.c, ios.c), as posix_log.h is by macos.c and linux.c.
//
// Ported from LASRecomp v0.6.2 (runtime/platform/darwin_common.h), MIT License, Copyright (c) 2026 Peiikai
// (https://github.com/peiikai/LASRecomp). BOTWRecompMobile changes: the null-page read/call fault handling of
// runtime/platform/android.c ported to Darwin's mcontext64 (SIGSEGV | SIGBUS, __es.__esr WnR), per-thread signal
// stacks reclaimed on thread exit, and plat_write_tracking_* no-ops (docs/APPLE-PORT-PLAN.md 3.3 #5, M1a-1).
#pragma once
#include <dlfcn.h>
#include <errno.h>
#include <execinfo.h>
#include <ftw.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/ucontext.h>
#include <time.h>

#include "../platform.h"
#include "../rt.h"  // GUEST_LO / GUEST_HI (the null-page read only answers inside the game's code)

static mach_timebase_info_data_t tb;

static void sysctl_str(const char *name, char *out, size_t n) {
    size_t len = n;
    if (sysctlbyname(name, out, &len, NULL, 0) != 0) out[0] = 0;
    else out[n - 1] = 0;
}
static int64_t sysctl_int(const char *name) {
    int64_t v = 0;  // (hw.memsize is 64-bit, the counts 32-bit: little-endian, so either fits)
    size_t len = sizeof v;
    return sysctlbyname(name, &v, &len, NULL, 0) == 0 ? v : 0;
}

// plat_system_info's cores and memory
static void system_info_cores_ram(PlatSysInfo *si) {
    si->cores = (int)sysctl_int("hw.physicalcpu");
    si->threads = (int)sysctl_int("hw.logicalcpu");
    int64_t p = sysctl_int("hw.perflevel0.physicalcpu"), e = sysctl_int("hw.perflevel1.physicalcpu");
    if (p && e) snprintf(si->cores_detail, sizeof si->cores_detail, "%dP + %dE", (int)p, (int)e);
    si->ram = (uint64_t)sysctl_int("hw.memsize");
}

void plat_commit(uint64_t addr, uint64_t size) { (void)addr; (void)size; }

int plat_written_pages(uint64_t addr, uint64_t size, uint64_t *pages, int max, uint64_t *page) {  // (no write tracking)
    (void)addr; (void)size; (void)pages; (void)max; (void)page;
    return -1;
}

// Android's page-protection write tracking; the whole guest window is already writable here (docs 3.3 #5).
void plat_write_tracking_enable(uint64_t lo, uint64_t hi) { (void)lo; (void)hi; }
void plat_write_prepare(uint64_t addr, uint64_t size) { (void)addr; (void)size; }

int plat_protect(uint64_t addr, uint64_t size, int prot) {
    int p = prot == PLAT_PROT_NONE ? PROT_NONE : prot == PLAT_PROT_READ ? PROT_READ : PROT_READ | PROT_WRITE;
    return mprotect((void *)(uintptr_t)addr, size, p);
}

uint64_t plat_now_ns(void) {
    if (!tb.denom) mach_timebase_info(&tb);
    return mach_absolute_time() * tb.numer / tb.denom;
}

uint64_t plat_mem_used_bytes(void) {  // (the footprint Activity Monitor shows as Memory)
    struct task_vm_info vmi;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmi, &n) == KERN_SUCCESS ? vmi.phys_footprint : 0;
}

uint64_t plat_thread_cpu_ns(void) {
    struct timespec ts;
    return clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts) == 0 ? (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec : 0;
}

void plat_sleep_until_ns(uint64_t t) {
    if (!tb.denom) mach_timebase_info(&tb);
    mach_wait_until(t * tb.denom / tb.numer);
}

// Real-time (time-constraint) thread: exempt from the timer coalescing macOS applies to ordinary threads when the app
// isn't frontmost, which otherwise stretches 16 ms waits to ~100 ms.
void plat_thread_realtime(uint64_t period_ns) {
    if (!tb.denom) mach_timebase_info(&tb);
    uint64_t period = period_ns * tb.denom / tb.numer;
    thread_time_constraint_policy_data_t pol = {
        .period = (uint32_t)period,
        .computation = (uint32_t)(period / 20),
        .constraint = (uint32_t)(period / 4),
        .preemptible = 1,
    };
    kern_return_t kr = thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY,
                                         (thread_policy_t)&pol, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    if (kr != KERN_SUCCESS) fprintf(stderr, "[plat] real-time thread policy refused: %d\n", (int)kr);
}

// After a late wait: is the time-constraint policy still in effect for this thread? The kernel drops it (back to
// timeshare, timers coalesced to ~100 ms when the app isn't frontmost) for a thread that overruns its computation
// budget; set again when found gone. Called only on the late path: no cost otherwise.
int plat_thread_realtime_check(uint64_t period_ns) {
    thread_time_constraint_policy_data_t pol;
    mach_msg_type_number_t count = THREAD_TIME_CONSTRAINT_POLICY_COUNT;
    boolean_t def = FALSE;
    kern_return_t kr = thread_policy_get(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY,
                                         (thread_policy_t)&pol, &count, &def);
    if (kr != KERN_SUCCESS) return -1;
    if (!def) return 0;
    plat_thread_realtime(period_ns);
    return 1;
}

// Guest threads start at the default QoS, and on a Mac with efficiency cores (an M1 Air: 4 + 4) the scheduler may run
// the game's frame-critical threads there - the main thread (priority 44) builds and submits every frame. Priorities
// 44 and more urgent get user-interactive (performance cores first), the rest user-initiated.
// LARECOMP_THREAD_QOS=0: the default class as before.
int plat_cpu_count(void) { return 0; }  // (no affinity masks here: the caller uses the machine's count)

void plat_thread_guest(int prio) {
    static int on = -1;
    if (on < 0) on = !getenv("LARECOMP_THREAD_QOS") || atoi(getenv("LARECOMP_THREAD_QOS")) != 0;
    if (on) pthread_set_qos_class_self_np(prio <= 44 ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_USER_INITIATED, 0);
}

bool plat_exe_path(char *buf, size_t size) {
    uint32_t len = (uint32_t)size;
    return _NSGetExecutablePath(buf, &len) == 0;
}

const char *plat_symbol(uint64_t pc, uint64_t *offset) {
    Dl_info di = {0};
    if (!dladdr((void *)(uintptr_t)pc, &di) || !di.dli_sname) return NULL;
    if (offset) *offset = pc - (uint64_t)(uintptr_t)di.dli_saddr;
    return di.dli_sname;
}

bool plat_module_name(uint64_t pc, char *out, size_t n) {
    Dl_info di = {0};
    if (!dladdr((void *)(uintptr_t)pc, &di) || !di.dli_fname) return false;
    snprintf(out, n, "%s", di.dli_fname);
    return true;
}

void plat_print_backtrace(void) {
    void *bt[64];
    int n = backtrace(bt, 64);
    char **syms = backtrace_symbols(bt, n);
    for (int i = 0; i < n; i++) fprintf(stderr, "  %s\n", syms[i]);
}

// ------------------------------------------------------------------ fault handling
// The game's code reading the null page (an address under 64 KB): the load answers zero and the code goes on. The game
// checks some pointers that are still being set up only by what they point to - the Slate camera's / a rune's target
// tag (0x88 off a null or -1 pointer) and crashed there. Plain loads into general registers (LDR / LDRB / LDRH / LDRS*,
// LDP) without a base write-back; in the game's code only. Each place logged once. LARECOMP_NO_NULL_READS=1: off.
// (ported from runtime/platform/android.c for Darwin's mcontext64)
static bool null_read(ucontext_t *uc, uint64_t fa, uint64_t pc) {
    static int off = -1;
    if (off < 0) off = getenv("LARECOMP_NO_NULL_READS") != NULL;
    if (off || fa >= 0x10000 || (pc & 3)) return false;
    bool game = pc >= GUEST_LO && pc < GUEST_HI;
    if (!game) {
        Dl_info di = {0};
        game = dladdr((void *)(uintptr_t)pc, &di) && di.dli_fname && strstr(di.dli_fname, "botwgame");
    }
    if (!game) return false;
    uint32_t in = *(const uint32_t *)(uintptr_t)pc;
    int rt = in & 31, rt2 = -1;
    if ((in & 0x3B000000u) == 0x39000000u) {  // (LDR* unsigned offset: opc 01, or 10 / 11 sign-extending but PRFM)
        int opc = (in >> 22) & 3, size = in >> 30;
        if (opc == 0 || (opc == 2 && size == 3)) return false;
    } else if ((in & 0x3B200C00u) == 0x38000000u || (in & 0x3B200C00u) == 0x38200800u) {  // (unscaled; register offset)
        int opc = (in >> 22) & 3, size = in >> 30;
        if (opc == 0 || (opc == 2 && size == 3)) return false;
    } else if ((in & 0x3BC00000u) == 0x29400000u) {  // (LDP / LDPSW, signed offset: no write-back)
        rt2 = (in >> 10) & 31;
    } else return false;
    if (rt < 31) uc->uc_mcontext->__ss.__x[rt] = 0;
    if (rt2 >= 0 && rt2 < 31) uc->uc_mcontext->__ss.__x[rt2] = 0;
    uc->uc_mcontext->__ss.__pc = pc + 4;
    static uint64_t seen[32];
    static int nseen;
    bool known = false;
    for (int i = 0; i < nseen && !known; i++) known = seen[i] == pc;
    if (!known && nseen < 32) {
        seen[nseen++] = pc;
        Dl_info di = {0};
        uint64_t mo = dladdr((void *)(uintptr_t)pc, &di) ? pc - (uint64_t)(uintptr_t)di.dli_fbase : pc;
        fprintf(stderr, "[darwin] the game's code read address %#llx: zero, and on (%s+%llx, lr %llx)\n",
                (unsigned long long)fa, pc >= GUEST_LO && pc < GUEST_HI ? "guest" : "botwgame",
                (unsigned long long)mo, (unsigned long long)uc->uc_mcontext->__ss.__lr);
    }
    return true;
}

// Native mode: the game's code calling a null function pointer (often one null_read just gave as zero) - the CPU jumps
// to an address under 64 KB and faults there. Back to the caller with 0, as Recompiled mode does (dispatch.c
// null_call). Only when the return address is the game's code. LARECOMP_NO_NULL_CALLS=1: off.
static bool null_call_native(ucontext_t *uc, uint64_t pc) {
#if BOTW_NATIVE_EXEC
    static int off = -1;
    if (off < 0) off = getenv("LARECOMP_NO_NULL_CALLS") != NULL;
    uint64_t lr = uc->uc_mcontext->__ss.__lr;
    if (off || pc >= 0x10000 || lr < GUEST_LO || lr >= GUEST_HI || (lr & 3)) return false;
    uc->uc_mcontext->__ss.__x[0] = 0;
    uc->uc_mcontext->__ss.__pc = lr;
    static int n;
    if (n++ < 10) fprintf(stderr, "[darwin] the game's code called address %#llx: returned 0 (lr %llx)\n",
                          (unsigned long long)pc, (unsigned long long)lr);
    return true;
#else
    (void)uc; (void)pc;
    return false;
#endif
}

// Per-thread signal stacks are 1 MB; a game spawns ~45 threads per boot and reboots in place, so each thread's stack
// is freed when it exits (docs 3.3 #5: LASRecomp kept them forever).
static pthread_key_t g_altstack_key;
static pthread_once_t g_altstack_once = PTHREAD_ONCE_INIT;
static void altstack_free(void *p) { free(p); }
static void altstack_key_init(void) { pthread_key_create(&g_altstack_key, altstack_free); }

static void crash_handler(int sig, siginfo_t *si, void *ctx) {
    ucontext_t *uc = ctx;
    static volatile int depth;
    if (sig == SIGABRT && depth++ > 0) {  // (nested: just die - the report itself aborting would loop)
        signal(SIGABRT, SIG_DFL);
        abort();
    }
    uint64_t fa = (uint64_t)(uintptr_t)si->si_addr;
    uint64_t pc = uc->uc_mcontext->__ss.__pc, lr = uc->uc_mcontext->__ss.__lr;
    {   // (the fault's ESR: WnR, bit 6 - Darwin keeps it in the exception state)
        extern int g_fault_wnr;
        g_fault_wnr = (int)((uc->uc_mcontext->__es.__esr >> 6) & 1);
    }
    if (rt_fault_watch(fa, pc)) return;
    if (sig == SIGSEGV && pc < 0x10000 && null_call_native(uc, pc)) return;
    {
        extern int g_fault_wnr;
        if ((sig == SIGSEGV || sig == SIGBUS) && g_fault_wnr != 1 && null_read(uc, fa, pc)) return;
    }
    char what[32];
    snprintf(what, sizeof what, "signal %d", sig);
    rt_fault_report(what, fa, pc, lr);
}

void plat_crash_handler_install(void) {
    pthread_once(&g_altstack_once, altstack_key_init);
    if (!pthread_getspecific(g_altstack_key)) {
        void *sp = malloc(1 << 20);
        if (sp) {
            stack_t ss = {.ss_sp = sp, .ss_size = 1 << 20};
            if (sigaltstack(&ss, NULL) == 0) pthread_setspecific(g_altstack_key, sp);
            else free(sp);
        }
    }
    struct sigaction sa = {0};
    sa.sa_sigaction = crash_handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGILL, &sa, NULL);
    sigaction(SIGABRT, &sa, NULL);
}

static int rm_entry(const char *path, const struct stat *sb, int flag, struct FTW *ftw) {
    (void)sb, (void)flag, (void)ftw;
    return remove(path) == 0 || errno == ENOENT ? 0 : -1;  // (gone already: e.g. a ._ file macOS removed with its folder)
}
bool plat_remove_tree(const char *dir) { return nftw(dir, rm_entry, 16, FTW_DEPTH | FTW_PHYS) == 0; }
