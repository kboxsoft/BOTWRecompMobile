// Unit test for the linear render-target row/pitch rules (runtime/nvn/metal/linear_wb.h): NVN flag 0x40 uses the
// device's aligned pitch (128 bytes in BOTW's devinfo), 0x10 the texture's own stride, and rows copy without
// crossing into the next row's guest memory.
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "../runtime/nvn/metal/linear_wb.h"

int main(void) {
    assert(metal_linear_pitch(0x40, 0, 512) == 512);      // 256 x R16 = 512, already 128-aligned
    assert(metal_linear_pitch(0x40, 0, 512) == 512);      // nvn_linear_rt_pitch's already-aligned value
    assert(metal_linear_pitch(0x10, 640, 512) == 640);    // LINEAR: the texture's stride
    assert(metal_linear_pitch(0, 640, 512) == 0);         // not a linear target
    uint8_t src[4 * 6] = {0}, dst[4 * 12];
    for (int i = 0; i < 4 * 6; i++) src[i] = (uint8_t)(i + 1);
    memset(dst, 0xEE, sizeof dst);
    assert(metal_linear_rows_copy(dst, 12, src, 6, 4));
    for (int y = 0; y < 4; y++) {
        for (int x = 0; x < 6; x++) assert(dst[y * 12 + x] == src[y * 6 + x]);
        for (int x = 6; x < 12; x++) assert(dst[y * 12 + x] == 0xEE);  // the gap between rows untouched
    }
    assert(!metal_linear_rows_copy(dst, 4, src, 6, 4));  // pitch smaller than the row: refused
    printf("linear_wb: OK\n");
    return 0;
}
