// macOS host layer (runtime/platform.h).
//
// Ported from LASRecomp v0.6.2 (runtime/platform/macos.c), MIT License, Copyright (c) 2026 Peiikai
// (https://github.com/peiikai/LASRecomp). BOTWRecompMobile changes: the data folder is runtime/paths.c's rule (an
// early copy here, before rt_paths_init), the log is botwrecomp.log, and the fatal dialog carries the log's tail
// instead of LASRecomp's crash explainer (runtime/crash_explain.c is not ported yet).
#include <CoreFoundation/CoreFoundation.h>
#include <crt_externs.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <unistd.h>

#include "../paths.h"
#include "../platform.h"
#include "darwin_common.h"
#include "posix_log.h"

extern char **environ;

static char g_log_path[1024];

// runtime/paths.c's data root, before rt_paths_init runs: the same three rules (LARECOMP_DATA_ROOT, a source
// checkout's extracted/, ~/Library/Application Support/<bundle id>). Kept in step with paths.c.
static bool data_root_early(char *out, size_t n) {
    const char *env = getenv("LARECOMP_DATA_ROOT");
    if (env && *env) return (size_t)snprintf(out, n, "%s", env) < n;
    struct stat st;
    if (stat("extracted", &st) == 0 && S_ISDIR(st.st_mode)) {
        char cwd[1024];
        return getcwd(cwd, sizeof cwd) && (size_t)snprintf(out, n, "%s", cwd) < n;
    }
    const char *home = getenv("HOME");
    return (size_t)snprintf(out, n, "%s/Library/Application Support/%s", home && *home ? home : "/tmp", RT_BUNDLE_ID) < n;
}

// Started as the app (Finder, Dock: no terminal): stdout / stderr go to botwrecomp.log in the data folder, with five
// backups (posix_log.h), and a fatal error is explained in an alert instead of the app vanishing. Runs from a
// terminal or a test script (not the .app's executable) keep their own output unless LARECOMP_LOG_FILE=1.
static void log_to_file_in_app(void) {
    char exe[1024];
    uint32_t sz = sizeof exe;
    bool app = _NSGetExecutablePath(exe, &sz) == 0 && strstr(exe, ".app/Contents/MacOS/");
    if (!app && !getenv("LARECOMP_LOG_FILE")) return;
    if (isatty(STDERR_FILENO) && !getenv("LARECOMP_LOG_FILE")) return;
    char dir[900];
    if (!data_root_early(dir, sizeof dir)) return;
    mkdir(dir, 0755);
    session_log_open(dir, g_log_path, sizeof g_log_path);
}

void plat_system_info(PlatSysInfo *si) {
    char ver[32], machine[32] = "";
    sysctl_str("kern.osproductversion", ver, sizeof ver);
    struct utsname u;
    if (uname(&u) == 0) snprintf(machine, sizeof machine, "%s", u.machine);
    bool rosetta = sysctl_int("sysctl.proc_translated") == 1;
    snprintf(si->os, sizeof si->os, "macOS %s (%s%s)", ver[0] ? ver : "?", machine, rosetta ? ", Rosetta" : "");
    sysctl_str("machdep.cpu.brand_string", si->cpu, sizeof si->cpu);
    system_info_cores_ram(si);
    char exe[1024];
    uint32_t sz = sizeof exe;
    si->package = _NSGetExecutablePath(exe, &sz) == 0 && strstr(exe, ".app/Contents/MacOS/") ? ".app" : NULL;
}

void plat_init(void) {
    log_to_file_in_app();
    raise_open_file_limit();
}

bool plat_reserve_guest(uint64_t lo, uint64_t hi) {
    // Everything readable/writable: macOS pages are 16K but the guest maps at 4K granularity.
    // Untouched pages cost nothing.
    mach_vm_address_t a = lo;
    return mach_vm_allocate(mach_task_self(), &a, hi - lo, VM_FLAGS_FIXED) == KERN_SUCCESS;
}

// Fresh zero pages over the whole window (the old ones are released at once).
bool plat_reset_guest(uint64_t lo, uint64_t hi) {
    mach_vm_address_t a = lo;
    return mach_vm_allocate(mach_task_self(), &a, hi - lo, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE) == KERN_SUCCESS;
}

void plat_exec(char *const argv[]) {
    if (argv) { execv(argv[0], argv); return; }
    char path[4096];
    if (plat_exe_path(path, sizeof path)) execv(path, *_NSGetArgv());
}

// Fatal error: the log's tail in an alert when running as the app (the terminal shows the log otherwise).
// CFUserNotification: safe from any thread, no run loop needed.
void plat_fatal_notice(void) {
    if (!g_log_path[0]) return;
    fflush(stderr);
    char tail[1200] = "";
    FILE *f = fopen(g_log_path, "rb");
    if (f) {
        if (fseek(f, 0, SEEK_END) == 0) {
            long n = ftell(f);
            long want = 1000;
            if (n > want && fseek(f, n - want, SEEK_SET) == 0) {
                size_t got = fread(tail, 1, sizeof tail - 1, f);
                tail[got] = 0;
            }
        }
        fclose(f);
    }
    char text[1600];
    snprintf(text, sizeof text,
             "BOTW Recomp stopped because of an error.\n\n%s\n\nPlease include this message and the log (%s) in your "
             "bug report.",
             tail[0] ? tail : "The runtime encountered a fatal error.", g_log_path);
    CFStringRef msg = CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
    CFUserNotificationDisplayAlert(0, kCFUserNotificationStopAlertLevel, NULL, NULL, NULL, CFSTR("BOTW Recomp"), msg,
                                   CFSTR("OK"), NULL, NULL, NULL);
    if (msg) CFRelease(msg);
}

// ---- child processes (the game code generator, game-file extraction)
PlatProc plat_spawn(const char *const argv[], const char *log_path, bool append_log) {
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 1, log_path ? log_path : "/dev/null",
                                     O_WRONLY | O_CREAT | (append_log ? O_APPEND : O_TRUNC), 0644);
    posix_spawn_file_actions_adddup2(&fa, 1, 2);
    posix_spawnattr_t at;  // (its own process group: plat_proc_kill ends what it starts, e.g. a compiler's own child)
    posix_spawnattr_init(&at);
    posix_spawnattr_setflags(&at, POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&at, 0);
    pid_t pid;
    int rc = posix_spawn(&pid, argv[0], &fa, &at, (char *const *)argv, environ);
    posix_spawnattr_destroy(&at);
    posix_spawn_file_actions_destroy(&fa);
    return rc ? 0 : (PlatProc)pid;
}

void plat_proc_kill(PlatProc p) {
    kill(-(pid_t)p, SIGKILL);
    waitpid((pid_t)p, NULL, 0);
}

int plat_proc_wait(PlatProc p, bool block) {
    int st = 0;
    pid_t r = waitpid((pid_t)p, &st, block ? 0 : WNOHANG);
    if (r == 0) return -1;
    if (r < 0) return 255;
    return WIFEXITED(st) ? WEXITSTATUS(st) : WIFSIGNALED(st) ? PLAT_PROC_SIGNALED + WTERMSIG(st) : 255;
}

const char *plat_cloud_synced(const char *dir) { (void)dir; return NULL; }
