// Entry of the game code library (runtime/gamelib.h), compiled into it with the generated code: the function
// tables, found by name when the app loads the library. Everything else in it stays hidden.
#include "gamelib.h"

extern const uint64_t main_fn_addrs[], sdk_fn_addrs[], main_fn_count, sdk_fn_count;
extern const GuestFn main_fn_ptrs[], sdk_fn_ptrs[];

// Code mods' modules (runtime/codemods.h): generated only when a mod brings one. ELF resolves an undefined weak
// data reference to 0, but Mach-O's ld64 refuses to link one at all ("_subsdk1_fn_addrs ... symbol(s) not found").
// So each optional module gets a weak zero definition here; the generated module's strong definitions override
// them on both formats (verified on arm64-apple-macos with and without a module). The count is 0 when absent.
#define EXTRA_DEF(n)                                                             \
    __attribute__((weak)) const uint64_t subsdk##n##_fn_count = 0;              \
    __attribute__((weak)) const uint64_t subsdk##n##_fn_addrs[] = {0};          \
    __attribute__((weak)) const GuestFn subsdk##n##_fn_ptrs[] = {0};
#define EXTRA(n)                                                                                        \
    extern const uint64_t subsdk##n##_fn_addrs[], subsdk##n##_fn_count;                                 \
    extern const GuestFn subsdk##n##_fn_ptrs[];
EXTRA_DEF(1) EXTRA_DEF(2) EXTRA_DEF(3) EXTRA_DEF(4) EXTRA_DEF(5) EXTRA_DEF(6) EXTRA_DEF(7) EXTRA_DEF(8) EXTRA_DEF(9)
EXTRA(1) EXTRA(2) EXTRA(3) EXTRA(4) EXTRA(5) EXTRA(6) EXTRA(7) EXTRA(8) EXTRA(9)
#undef EXTRA
#undef EXTRA_DEF

GAMELIB_EXPORT const GameLibTables *botwgame_tables(void) {
    static GameLibTables t = {GAMELIB_ABI,  GAMELIB_ID,   main_fn_addrs,  sdk_fn_addrs,
                              main_fn_ptrs, sdk_fn_ptrs,  &main_fn_count, &sdk_fn_count};
    static int done;
    if (!done) {
        done = 1;
#define EXTRA(n)                                                                                         \
        if (subsdk##n##_fn_count)                                                                        \
            t.extra[t.nextra++] = (GameLibModule){"subsdk" #n, subsdk##n##_fn_addrs, subsdk##n##_fn_ptrs, \
                                                  &subsdk##n##_fn_count};
        EXTRA(1) EXTRA(2) EXTRA(3) EXTRA(4) EXTRA(5) EXTRA(6) EXTRA(7) EXTRA(8) EXTRA(9)
#undef EXTRA
    }
    return &t;
}
