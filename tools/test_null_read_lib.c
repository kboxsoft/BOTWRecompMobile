// Helper dylib for tools/test_darwin_platform.c: a plain LDR from the null page, as BOTW's Slate camera / rune code
// does when it follows a pointer that is still being set up. The dylib's file name contains "botwgame", which is how
// the Darwin null_read() recognises the game's own code (as the Android handler does by module name).
__attribute__((noinline, visibility("default"))) int test_read_null(const void *p) {
    int v;
    __asm__ volatile("ldr %w0, [%1]" : "=r"(v) : "r"(p));
    return v;
}
