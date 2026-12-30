// Runtime-internal declarations.
#pragma once
#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>

#include "cpu.h"
#include "platform.h"

#define LOG(...) fprintf(stderr, __VA_ARGS__)
#ifdef __ANDROID__
void rt_fatal_message(const char *format, ...) __attribute__((noreturn, format(printf, 1, 2)));
#define FATAL(...) rt_fatal_message(__VA_ARGS__)
#else
#define FATAL(...) (fprintf(stderr, "FATAL: " __VA_ARGS__), rt_fatal_trace())
#endif

// ---- address space layout (guest addresses == host addresses)
// macOS reserves 0x2_0000_0000-0x70_0000_0000, and guest addresses must fit in 39 bits, so the guest lives in a
// 12.5 GB window at 0x70_0000_0000 claimed at startup (see main.c). LARECOMP_DYN_BASE (Android/iOS, or DYN_BASE=1 on
// the desktop): the window starts where the process has room, picked at startup; the offsets inside it are constants.
// iOS packs the same regions into 5.25 GB: an iOS process has 58 GB of address space but only a few gaps of a few GB,
// and where they are differs by device and version (runtime/platform/ios.c plat_place_guest).
#define GUEST_CANON  0x7000000000ull   // where the desktop's window starts (the game code's own addresses)
#if LARECOMP_DYN_BASE
extern uint64_t g_guest_lo;
#define GUEST_LO     g_guest_lo
#else
#define GUEST_LO     GUEST_CANON
#endif
#if PLAT_IOS
#define GUEST_SIZE       0x0150000000ull                 // 5.25 GB
#define HLE_OFF          0x0008000000ull
#define TLS_OFF          (HLE_OFF + 0x0001000000ull)
#define HLE_HEAP_OFF     (HLE_OFF + 0x0002000000ull)
#define HEAP_OFF         0x0018000000ull
#define GUEST_STACK_OFF  0x00E8000000ull
#define ALIAS_SIZE       0x0020000000ull                 // 512 MB
#define ALIAS_OFF        (GUEST_SIZE - ALIAS_SIZE)        // after the stacks
#else
#define GUEST_SIZE       0x0320000000ull                 // 12.5 GB, the Switch's spacing
#define HLE_OFF          0x0080000000ull
#define TLS_OFF          0x0090000000ull
#define HLE_HEAP_OFF     0x0092000000ull
#define HEAP_OFF         0x0240000000ull
#define GUEST_STACK_OFF  0x0200000000ull
#define ALIAS_SIZE       0x0100000000ull
#define ALIAS_OFF        0x0100000000ull                 // between HLE and the stacks
#endif
#define GUEST_HI         (GUEST_LO + GUEST_SIZE)
#define MAIN_BASE        (GUEST_LO + 0x0000000000ull)
#define SDK_BASE         (GUEST_LO + 0x0004000000ull)
#define HLE_BASE         (GUEST_LO + HLE_OFF)            // fake addresses for host-implemented functions
#define HLE_SIZE         0x0000100000ull
#define TLS_BASE         (GUEST_LO + TLS_OFF)
#define TLS_SIZE         0x0000100000ull
#define HLE_HEAP         (GUEST_LO + HLE_HEAP_OFF)       // guest-visible memory owned by host code
#define HLE_HEAP_SIZE    0x000E000000ull
#define ALIAS_BASE       (GUEST_LO + ALIAS_OFF)          // alias region (svcMapMemory targets)
#define HEAP_BASE        (GUEST_LO + HEAP_OFF)
#define GUEST_STACK_BASE (GUEST_LO + GUEST_STACK_OFF)
#define HEAP_MAX         0x00D0000000ull                 // 3.25 GB
// (no region over another; the stacks' end is kernel.h's STACK_SIZE)
_Static_assert(HLE_OFF + HLE_SIZE <= TLS_OFF && TLS_OFF + TLS_SIZE <= HLE_HEAP_OFF &&
               HLE_HEAP_OFF + HLE_HEAP_SIZE <= HEAP_OFF, "the HLE regions overlap");
_Static_assert(ALIAS_OFF >= HEAP_OFF + HEAP_MAX || ALIAS_OFF + ALIAS_SIZE <= HEAP_OFF, "the alias region runs into the heap");
_Static_assert(HEAP_OFF + HEAP_MAX <= GUEST_STACK_OFF || GUEST_STACK_OFF + 0x0040000000ull <= HEAP_OFF,
               "the heap runs into the stacks");
_Static_assert(ALIAS_OFF + ALIAS_SIZE <= GUEST_SIZE && HEAP_OFF + HEAP_MAX <= GUEST_SIZE, "past the window's end");
#if PLAT_IOS
// The host-owned unit-heap buffers go in the 128 MB gap between the stacks (end 0x1280_0000) and the alias region.
#define GUEST_ARENA_BASE (GUEST_LO + 0x128000000ull)
#define GUEST_ARENA_SIZE 0x00800000ull
#else
#define GUEST_ARENA_BASE (HEAP_BASE + HEAP_MAX)
#define GUEST_ARENA_SIZE (GUEST_HI - GUEST_ARENA_BASE)
#endif

// ---- loader.c
// The game's version, from main's build id (loader_load): 100 for v1.0.0, 160 for v1.6.0, 182 / 190 for v1.8.2 / v1.9.0, 0 unknown. What differs
// between them in the runtime keys on this (1.6.0 is on SDK 7.3.2 with NVN 53, 1.0.0 on SDK 0.12.14 with NVN 52).
extern int g_game_version;
extern uint8_t g_main_build_id[8];  // main's build id, first 8 bytes (cheat files are named after it: runtime/cheatvm.c)
// The version for a main build id (its NSO header's bytes 0x40-0x47; 0: unknown) - runtime/gamebuild.c too
int game_version_of_build(const uint8_t id[8]);
bool game_build_id_of_version(int version, uint8_t id[8]);  // (the table the line above reads; runtime/cheatvm.c)
typedef struct Module {
    const char *name;
    uint64_t base, size;
    uint64_t text_off, text_size, ro_off, ro_size, data_off, data_size;
    uint64_t dynamic, init, fini, init_array, init_array_sz, fini_array, fini_array_sz;
    uint64_t symtab, strtab, nsyms;
} Module;

extern Module g_modules[4];
extern int g_nmodules;
void loader_load(const char *exefs_dir);  // (again after a reboot: modules are reloaded into wiped memory)
uint64_t loader_find_symbol(const char *name);
const char *loader_symbol_at(uint64_t addr, uint64_t *offset);

// ---- dispatch.c
typedef void (*HostFn)(Cpu *c);
void dispatch_init(void);
GuestFn dispatch_lookup(uint64_t addr);
uint64_t hle_register(const char *name, HostFn fn);  // returns fake guest address
HostFn hle_lookup_impl(const char *name);
void hle_override(uint64_t guest_addr, HostFn fn, const char *name);
void rt_fatal_trace(void) __attribute__((noreturn));
void crash_handler_install(void);  // per thread (alternate signal stack)

// ---- kernel.c
typedef struct KThread KThread;
void kernel_init(void);
void kernel_stop_threads(void (*idle)(void));  // reboot: unwind every guest thread and join it (idle: called while waiting)
void kernel_reset(void);                       // reboot: empty handle table, memory map, thread list
KThread *kernel_create_main_thread(uint64_t entry, uint64_t stack_size, int prio);
void kernel_run_main(KThread *t, uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3, uint64_t x4);
uint32_t kernel_current_thread_handle(void);
Cpu *kernel_current_cpu(void);

// ---- ipc.c
typedef struct Service Service;
int ipc_handle_request(Cpu *c, uint32_t handle);
uint32_t ipc_connect_named_port(const char *name);

// ---- in-place reboot (main.c): restart the game or go back to the start screen without leaving the process
enum { RT_REBOOT_NONE, RT_REBOOT_GAME, RT_REBOOT_TITLE };  // GAME: boot again at once; TITLE: start screen
void rt_request_reboot(int kind);  // any thread; the window loop (ui_run) returns it and main() carries it out
int rt_reboot_requested(void);
extern volatile int g_rt_unwind;   // set while guest threads are being stopped (kernel.c)
void rt_unwind_point(void);        // guest threads: unwind to thread_main if a reboot is stopping them

// ---- ui (runtime/nvn/metal.m)
int ui_run(void);  // window loop; returns the reboot kind requested (the window stays open)

// ---- helpers
void guest_call(Cpu *c, uint64_t addr);   // call guest function at addr (saves/restores x30)
// ---- the game's own code on the CPU (LARECOMP_NATIVE=1, runtime/native.c: a prototype)
bool native_wanted(void);                 // (the setting, or LARECOMP_NATIVE)
void native_begin_boot(void);             // native_on() for this boot
bool native_on(void);
uint64_t native_boot_count(void);         // how many times the game's code was made ready (Native mode; 0 never)
struct CheatWord;
bool native_code_write(const struct CheatWord *w, int n);  // instructions of main changed while it runs (runtime/cheatvm.c)
void native_prepare(void);                // the loaded modules rewritten and made executable
void native_call(Cpu *c, uint64_t addr);  // guest_call's native path
void native_thread_end(void);
uint64_t native_ticks(void);
uint64_t guest_sym(const char *name);     // cached loader_find_symbol, fatal if missing
void *hle_alloc(uint64_t size);           // zeroed guest-visible memory (never freed)
extern const char *g_romfs_dir;
extern const char *g_romfs_link;  // the player's own romfs/ used in place (<root>/romfs.link names it): NULL - romfs.bin
