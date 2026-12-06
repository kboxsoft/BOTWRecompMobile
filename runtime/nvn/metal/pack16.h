// macOS Metal has no ABGR4Unorm / B5G6R5Unorm / A1BGR5Unorm: those guest texels are expanded to RGBA8 on upload
// (metal.m). test: tools/test_pack16.c.
#pragma once
#include <stdint.h>

enum { METAL_PACK16_ABGR4 = 1, METAL_PACK16_B5G6R5 = 2, METAL_PACK16_A1BGR5 = 3 };

static inline uint8_t metal_pack16_scale(uint32_t v, uint32_t max) { return (uint8_t)((v * 255u + max / 2u) / max); }

static inline void metal_unpack16(int kind, uint16_t v, uint8_t out[4]) {
    switch (kind) {
    case METAL_PACK16_ABGR4:  // A4B4G4R4
        out[0] = (uint8_t)((v & 0xF) * 17);
        out[1] = (uint8_t)(((v >> 4) & 0xF) * 17);
        out[2] = (uint8_t)(((v >> 8) & 0xF) * 17);
        out[3] = (uint8_t)(((v >> 12) & 0xF) * 17);
        break;
    case METAL_PACK16_B5G6R5:  // B5G6R5
        out[0] = metal_pack16_scale((v >> 11) & 0x1F, 31);
        out[1] = metal_pack16_scale((v >> 5) & 0x3F, 63);
        out[2] = metal_pack16_scale(v & 0x1F, 31);
        out[3] = 255;
        break;
    case METAL_PACK16_A1BGR5:  // A1BGR5
        out[0] = metal_pack16_scale(v & 0x1F, 31);
        out[1] = metal_pack16_scale((v >> 5) & 0x1F, 31);
        out[2] = metal_pack16_scale((v >> 10) & 0x1F, 31);
        out[3] = (v & 0x8000) ? 255 : 0;
        break;
    default:
        out[0] = out[1] = out[2] = out[3] = 0;
    }
}
