// Host OS interface for the runtime (runtime/platform/<platform>.c).
// Compatibility headers below also support isolated development harnesses on the host.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif

// ------------------------------------------------------------------ platform / feature matrix
// docs/APPLE-PORT-PLAN.md section 3.1. Feature macros replace broad `#ifdef __ANDROID__` checks: the mobile touch
// layer, the recompiled/native exec split and the render backend are separate axes, and each Apple target gets what
// it supports. Every macro may be overridden on the compiler's command line (e.g. -DLARECOMP_DYN_BASE=1).
#if defined(__ANDROID__)
#define BOTW_BACKEND_VULKAN 1
#define BOTW_BACKEND_METAL 0
#ifndef LARECOMP_DYN_BASE
#define LARECOMP_DYN_BASE 1     // the app process chooses the guest window at startup (android/common/guest_window.c)
#endif
#define PLAT_IOS 0
#define PLAT_TOUCH 1
#define BOTW_NATIVE_EXEC 1      // runtime/native.c + native_gate.S (Android only)
#define BOTW_ON_DEVICE_BUILD 1  // gamebuild.c: build game code on the device
#define BOTW_BC_TRANSCODE 1     // BCn -> ASTC/RGBA decode where the GPU lacks BC formats
#define BOTW_CORE_TURNS 1       // Switch-style core ownership (kernel.c): core 0 turns on by default
#define BOTW_VOICE_CHAT 1
#ifndef BOTW_LSFG
#define BOTW_LSFG 1             // GPL-3.0-or-later frame generation (vulkan/lsfg): Android only, build-time switch
#endif
#elif defined(__APPLE__) && TARGET_OS_IPHONE
#define BOTW_BACKEND_VULKAN 0
#define BOTW_BACKEND_METAL 1
#ifndef LARECOMP_DYN_BASE
#define LARECOMP_DYN_BASE 1     // iOS: 5.25 GB compact window placed at startup (docs section 5.1)
#endif
#define PLAT_IOS 1
#define PLAT_TOUCH 1
#define BOTW_NATIVE_EXEC 0
#define BOTW_ON_DEVICE_BUILD 0  // the game code is AOT-built on a Mac and signed into the app
#define BOTW_BC_TRANSCODE 1     // runtime choice: native BC on Apple9+ 8 GB, BC->ASTC on 6 GB A15/A16
#define BOTW_CORE_TURNS 1
#define BOTW_VOICE_CHAT 0
#define BOTW_LSFG 0
#elif defined(__APPLE__)
#define BOTW_BACKEND_VULKAN 0
#define BOTW_BACKEND_METAL 1
#ifndef LARECOMP_DYN_BASE
#define LARECOMP_DYN_BASE 0     // desktop keeps the fixed 0x70_0000_0000 window; DYN_BASE=1 for testing
#endif
#define PLAT_IOS 0
#define PLAT_TOUCH 0
#define BOTW_NATIVE_EXEC 0
#ifndef BOTW_ON_DEVICE_BUILD
#define BOTW_ON_DEVICE_BUILD 1  // optional on macOS: build botwgame.dylib locally from the player's files
#endif
#define BOTW_BC_TRANSCODE 0     // Apple Silicon Metal has native BC1-BC7
#define BOTW_CORE_TURNS 1
#define BOTW_VOICE_CHAT 0
#define BOTW_LSFG 0
#else
// (the Windows / Linux desktop harnesses: Vulkan or no backend, no touch, no on-device build)
#define BOTW_BACKEND_VULKAN 1
#define BOTW_BACKEND_METAL 0
#ifndef LARECOMP_DYN_BASE
#define LARECOMP_DYN_BASE 0
#endif
#define PLAT_IOS 0
#define PLAT_TOUCH 0
#define BOTW_NATIVE_EXEC 0
#define BOTW_ON_DEVICE_BUILD 1
#define BOTW_BC_TRANSCODE 0
#define BOTW_CORE_TURNS 1
#define BOTW_VOICE_CHAT 0
#define BOTW_LSFG 0
#endif

// Host thread stack for guest threads: recompiled guest recursion runs on it. BOTW's ~45 threads x 256 MB is 11.5 GB
// of address space - fatal on iOS. Android keeps its tuning; Apple gets what its address space allows.
#if defined(__ANDROID__)
#define BOTW_HOST_THREAD_STACK (256ull << 20)
#elif defined(__APPLE__) && TARGET_OS_IPHONE
#define BOTW_HOST_THREAD_STACK (6ull << 20)
#elif defined(__APPLE__)
#define BOTW_HOST_THREAD_STACK (24ull << 20)
#else
#define BOTW_HOST_THREAD_STACK (256ull << 20)
#endif

#ifdef _WIN32
#include "platform/win_compat.h"
#elif defined(__linux__) && !defined(__ANDROID__)  // (Bionic has strlcpy and arc4random)
#include "platform/linux_compat.h"
#endif

#ifdef __cplusplus
extern "C" {
#endif

// ---- guest address space
// Claim [lo, hi) for the guest at exactly that address, readable/writable (pages may be backed lazily).
bool plat_reserve_guest(uint64_t lo, uint64_t hi);
// Make sure [addr, addr+size) inside the guest window is backed (before the OS itself writes there, e.g.
// file reads); a no-op where the whole window is backed from the start.
void plat_commit(uint64_t addr, uint64_t size);
// In-place reboot: every page of [lo, hi) back to zero (and unbacked), the window still claimed.
bool plat_reset_guest(uint64_t lo, uint64_t hi);
// Pages of [addr, addr+size) in the guest window the CPU wrote since the last call over them (write tracking: Windows
// MEM_WRITE_WATCH), their addresses into pages[] (at most max), and the tracking reset for the range. Returns the
// count (max: maybe more), or -1 where there is no tracking (macOS, Linux). Page size: *page.
int plat_written_pages(uint64_t addr, uint64_t size, uint64_t *pages, int max, uint64_t *page);
// Android: write tracking made by protecting pages (none until enabled, for the guest range [lo, hi)), and the pages
// of [addr, addr+size) made writable before the OS itself writes there (a read into guest memory can't fault: EFAULT).
// No-ops elsewhere (Windows tracks writes itself).
void plat_write_tracking_enable(uint64_t lo, uint64_t hi);
void plat_write_prepare(uint64_t addr, uint64_t size);
enum { PLAT_PROT_NONE = 0, PLAT_PROT_READ = 1, PLAT_PROT_RW = 3 };
int plat_protect(uint64_t addr, uint64_t size, int prot);  // 0 on success
#define PLAT_PAGE 0x4000ull  // largest page size we deal with (macOS 16K; multiple of Windows' 4K)

// ---- time
uint64_t plat_now_ns(void);                // monotonic
void plat_sleep_until_ns(uint64_t t);      // precise wait for plat_now_ns() >= t
void plat_thread_realtime(uint64_t period_ns);  // periodic timing thread (vsync): don't coalesce its timers

// ---- process
void plat_init(void);                                // first thing in main()
bool plat_exe_path(char *buf, size_t size);
void plat_exec(char *const argv[]);  // replace the process (NULL = same command line); returns only on failure
#if defined(_WIN32) || defined(__linux__)
void plat_terminate(void);  // end the process now, skipping DLL teardown (exit status 0)
#endif

// Child processes (game code generator, game-file extraction). stdout + stderr go to log_path (NULL = /dev/null).
typedef intptr_t PlatProc;  // 0 = failed to start
#define PLAT_PROC_SIGNALED 256  // + N: ended by signal N instead of exiting
PlatProc plat_spawn(const char *const argv[], const char *log_path, bool append_log);
int plat_proc_wait(PlatProc p, bool block);  // exit code (128+n: stopped by signal n), or -1 while still running (block = false)
void plat_proc_kill(PlatProc p);             // end it and what it started (then it's gone: no wait)
bool plat_remove_tree(const char *dir);      // rm -rf
#ifdef _WIN32
#define PLAT_EXE_SUFFIX ".exe"
#define PLAT_VENV_PYTHON "venv/Scripts/python.exe"  // relative to the venv's parent
#else
#define PLAT_EXE_SUFFIX ""
#define PLAT_VENV_PYTHON "venv/bin/python"
#endif

// ---- Darwin host layer (runtime/platform/macos.c + darwin_common.h, ported from LASRecomp v0.6.2, MIT)
#if defined(__APPLE__)
// Claim `size` bytes for the guest wherever the process has room below 2^39 (iOS, LARECOMP_DYN_BASE): the start
// address, or 0 when nowhere fits (the log says where the process's room is).
uint64_t plat_place_guest(uint64_t size);
int plat_thread_realtime_check(uint64_t period_ns);  // after a late wait: 0 the policy holds, 1 set again, -1 unknown
int plat_cpu_count(void);                             // logical cores this process may run on; 0 if unknown
void plat_thread_guest(int prio);                     // a guest thread's host QoS from its Switch priority
uint64_t plat_thread_cpu_ns(void);                    // the calling thread's CPU time (diagnostics)
uint64_t plat_mem_used_bytes(void);                   // this process's phys_footprint (diagnostics)
bool plat_module_name(uint64_t pc, char *out, size_t n);  // the file (exe / dylib) holding pc
const char *plat_cloud_synced(const char *dir);      // always NULL on macOS (docs section 6)
typedef struct {
    char os[128];          // "macOS 15.4 (arm64)"
    char cpu[128];         // "Apple M3 Max"
    char cores_detail[48]; // optional, after the core count: "12P + 4E"
    int cores, threads;    // physical cores, hardware threads
    uint64_t ram;          // bytes
    const char *package;   // ".app", NULL: run from a folder / terminal
} PlatSysInfo;
void plat_system_info(PlatSysInfo *si);
#endif

#if PLAT_IOS
// ---- iOS host layer (runtime/platform/ios.c + ios_*.m)
const char *plat_ios_documents(void);     // the app's Documents folder (Files > On My iPhone > BOTW Recomp)
const char *plat_ios_bundle_dir(void);    // the .app folder (shipped resources)
int plat_ios_memory_entitled(void);       // 1 / 0: the signature has / lacks increased-memory-limit; -1 unreadable
bool plat_ios_bookmark_make(const char *path, char *out, size_t n);   // folder -> base64 bookmark
int plat_ios_bookmark_resolve(const char *b64, char *path, size_t n); // 1 resolved, 0 gone, -1 stale
bool plat_ios_cloud_offloaded(const char *dir);  // an iCloud file under dir isn't on the device
bool plat_ios_folder_place(const char *path, char *root, size_t rn, char *rest, size_t restn);
#endif

// ---- diagnostics
// Name of the host function containing pc (guest functions are f_<addr>), NULL if unknown.
const char *plat_symbol(uint64_t pc, uint64_t *offset);
void plat_print_backtrace(void);
void plat_fatal_notice(void);  // a fatal error is about to end the process: tell the user (Windows release: message box)
void plat_crash_handler_install(void);  // per thread where the OS needs it (alternate signal stack)
// Called by the crash handler (runtime/dispatch.c): true = fault handled (watchpoint), resume.
bool rt_fault_watch(uint64_t fault_addr, uint64_t host_pc);
void rt_fault_report(const char *what, uint64_t fault_addr, uint64_t host_pc, uint64_t host_lr) __attribute__((noreturn));

#ifdef __ANDROID__
// ---- device state for the performance overlay (runtime/ui/perf_overlay.mm); -1 / 0 where unknown
typedef struct {
    int ncluster;                  // CPU clusters (cpufreq policies)
    uint32_t cluster_mhz[8];
    float cpu_pct;                 // this process's CPU time, as a share of all cores
    uint32_t rss_mb, avail_mb;     // this process's memory, the system's available memory
    float soc_temp_c;              // a thermal zone the app may read
    float batt_temp_c, batt_pct, watts;  // from the activity (BatteryManager)
    int thermal;                   // PowerManager thermal status: 0 none ... 6 shutdown
    float headroom;                // PowerManager thermal headroom (1.0 = throttling begins)
    int plugged;                   // BatteryManager's EXTRA_PLUGGED: 0 on battery, else the charger's kind
} PlatDeviceStats;
void plat_device_stats(PlatDeviceStats *out);
// ADPF: the calling thread's work for a frame (busy, ns) and its target (the frame time it must fit)
void plat_frame_work(uint64_t work_ns, uint64_t target_ns);
// (the presenting thread: cpu_ns is the frame's critical path - the longer of its own and the render thread's work -,
// game_ns its own part, for the overlay; the GPU's time too, API 35+)
void plat_frame_work_gpu(uint64_t cpu_ns, uint64_t gpu_ns, uint64_t target_ns, uint64_t game_ns);
// ADPF state for the performance overlay (platform/android.c)
typedef struct {
    int state;                 // -2 disabled via env, -1 not available, 0 not yet, 1 on
    int sessions;              // 1: one session for both threads (default), 2: one per thread (LARECOMP_ADPF_SPLIT=1)
    int threads;               // threads in the session
    int errors;                // failed reports
    int last_error;            // last error code
    int recreated;             // sessions created / updated
    float target_ms, work_ms;  // the last target and reported work (the frame's critical path)
    float game_ms, render_ms;  // each thread's work per frame, moving average
    int game_cpu, render_cpu;  // the core each last ran on (-1: unknown)
} PlatAdpfStats;
void plat_adpf_stats(PlatAdpfStats *out);
#ifdef __ANDROID__
// A new thread back on every core: threads inherit the creating thread's affinity, and the presenting thread is
// pinned to the fastest cores (platform/android.c)
void plat_thread_unpin(void);
#endif
#endif

#ifdef __cplusplus
}
#endif
