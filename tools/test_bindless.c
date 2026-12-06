// Unit test for renderer.m's texture-handle resolution (runtime/nvn/metal/bindless.h).
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include "../runtime/nvn/metal/bindless.h"
int main(void) {
    uint64_t tex[32] = {0};
    tex[0] = 0x1111222233334444ull;
    tex[5] = 0xAAAABBBBCCCCDDDDull;
    // normal bind: handle_offset 0x20 is slot 0, 0x48 is slot 5
    assert(metal_texture_handle(false, 0x20, 0, 0, 0, tex, 32) == tex[0]);
    assert(metal_texture_handle(false, 0x48, 0, 0, 0, tex, 32) == tex[5]);
    assert(metal_texture_handle(false, 0x20 + 8 * 40, 0, 0, 0, tex, 32) == 0);  // past the pool
    // bindless: the 32-bit handle at ubuf + offset (0xDEADBEEF)
    uint32_t ubuf[4] = {0x11223344, 0xDEADBEEF, 0x55667788, 0};
    assert(metal_texture_handle(true, 0, (uint64_t)(uintptr_t)ubuf, sizeof ubuf, 4, tex, 32) == 0xDEADBEEF);
    assert(metal_texture_handle(true, 0, (uint64_t)(uintptr_t)ubuf, sizeof ubuf, 16, tex, 32) == 0);  // out of range
    assert(metal_texture_handle(true, 0, 0, sizeof ubuf, 4, tex, 32) == 0);                            // no buffer
    printf("bindless: OK\n");
    return 0;
}
