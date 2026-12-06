// Unit test for macOS's 16-bit packed texture expansion (runtime/nvn/metal/pack16.h).
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include "../runtime/nvn/metal/pack16.h"
int main(void) {
    uint8_t o[4];
    metal_unpack16(METAL_PACK16_ABGR4, 0xFFFF, o);
    assert(o[0] == 255 && o[1] == 255 && o[2] == 255 && o[3] == 255);
    metal_unpack16(METAL_PACK16_ABGR4, 0x0000, o);
    assert(o[0] == 0 && o[1] == 0 && o[2] == 0 && o[3] == 0);
    metal_unpack16(METAL_PACK16_ABGR4, 0x1234, o);  // A=1, B=2, G=3, R=4 (4-bit)
    assert(o[0] == 68 && o[1] == 51 && o[2] == 34 && o[3] == 17);
    metal_unpack16(METAL_PACK16_B5G6R5, 0xF800, o);  // R=31, G=0, B=0, A=1
    assert(o[0] == 255 && o[1] == 0 && o[2] == 0 && o[3] == 255);
    metal_unpack16(METAL_PACK16_B5G6R5, 0x07E0, o);  // G=63
    assert(o[1] == 255);
    metal_unpack16(METAL_PACK16_A1BGR5, 0x8000, o);  // A=1, RGB=0
    assert(o[0] == 0 && o[1] == 0 && o[2] == 0 && o[3] == 255);
    metal_unpack16(METAL_PACK16_A1BGR5, 0x001F, o);  // R=31
    assert(o[0] == 255 && o[3] == 0);
    printf("pack16: OK\n");
    return 0;
}
