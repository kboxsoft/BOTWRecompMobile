// Render-target scale classification (metal.m, tools/test_scale_group.c), the same rules as Vulkan's tex_scale_group:
// 0 = not scaled, 1 = RS_OUT (1920x1080 and its halves, or a display image), 2 = RS_SCENE (1600x900 and the game's
// dynamic sizes down to 1280x720, their fractions). A texture is 16:9 2D / 2D array, single-sample, at least 32x16,
// and flagged as a compressible render target (8) or a display image (1).
#pragma once
#include <stdbool.h>
#include <stdint.h>

enum { METAL_RS_NONE = 0, METAL_RS_OUT = 1, METAL_RS_SCENE = 2 };

static inline int metal_scale_group(uint32_t target, uint32_t samples, uint32_t flags, uint32_t width, uint32_t height,
                                    bool disabled) {
    if (disabled) return METAL_RS_NONE;
    if ((target != 1 && target != 4) || samples > 1 || !(flags & 9) || width < 32 || height < 16) return METAL_RS_NONE;
    float a = (float)width / (float)height;
    if (a < 1.74f || a > 1.81f) return METAL_RS_NONE;
    if (flags & 1) return METAL_RS_OUT;  // NVN_TEXTURE_FLAGS_DISPLAY
    for (int k = 0; k < 4; k++) {
        if ((width == 1920u >> k || width == (1920u + (1u << k) - 1) >> k) &&
            (height == 1080u >> k || height == (1080u + (1u << k) - 1) >> k))
            return METAL_RS_OUT;
    }
    return METAL_RS_SCENE;
}
