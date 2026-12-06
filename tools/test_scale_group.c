// Unit test for Metal's RS_OUT / RS_SCENE classification (runtime/nvn/metal/scale_group.h), matching Vulkan.
#include <assert.h>
#include <stdio.h>
#include "../runtime/nvn/metal/scale_group.h"
int main(void) {
    assert(metal_scale_group(1, 1, 8, 1600, 900, false) == METAL_RS_SCENE);   // BOTW's docked scene
    assert(metal_scale_group(1, 1, 8, 1280, 720, false) == METAL_RS_SCENE);   // dynamic resolution floor
    assert(metal_scale_group(4, 1, 8, 800, 450, false) == METAL_RS_SCENE);    // half-size scene array
    assert(metal_scale_group(1, 1, 8, 1920, 1080, false) == METAL_RS_OUT);    // final image
    assert(metal_scale_group(1, 1, 8, 960, 540, false) == METAL_RS_OUT);      // its half
    assert(metal_scale_group(1, 1, 1, 1600, 900, false) == METAL_RS_OUT);     // display flag
    assert(metal_scale_group(1, 1, 0, 1600, 900, false) == METAL_RS_NONE);    // not a render target
    assert(metal_scale_group(1, 1, 8, 512, 512, false) == METAL_RS_NONE);     // not 16:9
    assert(metal_scale_group(1, 1, 8, 1600, 900, true) == METAL_RS_NONE);     // LARECOMP_NO_SCALE
    printf("scale_group: OK\n");
    return 0;
}
