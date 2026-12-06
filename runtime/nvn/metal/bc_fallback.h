// BC1-BC7 textures on a Metal GPU without hardware BC (iPhone A14/A15/A16, the Simulator): the upload decodes or
// transcodes every block into a format the GPU samples. Apple9+ (A17 Pro, M1 and newer) has BC natively, so this path
// is only taken when MTLDevice.supportsBCTextureCompression is NO (runtime/nvn/metal/metal.m g_bc_native).
//
// Targets (same choices as the Vulkan backend's BC fallback, runtime/nvn/vulkan/textures.c):
//   BC1 -> ASTC 4x4        2x the block bytes instead of 8x RGBA8
//   BC3 -> ASTC 4x4        same bytes
//   BC5_UNORM -> ASTC 4x4 LA (CEM 4, L in R/G/B, G in A; sampled through a (R,A,0,1) swizzle)
//   BC4 -> R8 / R8Snorm, BC5_SNORM -> RG8/RG8Snorm, BC2/BC7 -> RGBA8, BC6H -> RGBA16F
// BC2 / BC4 / BC5_SNORM / BC6H / BC7 use bcdec (runtime/nvn/bcdec.h); BC1 / BC3 / BC5_UNORM use the analytical
// BC->ASTC transcoder (runtime/nvn/bc1_astc.c). Decoding is texel-exact to what the GPU's BC sampler returns, within
// rounding; BC5 normal maps need BCDEC_BC4BC5_PRECISE (the game's interiors).
#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef enum {
    BCF_NONE = 0,
    BCF_ASTC_RGBA,   // 16 bytes a 4x4 block: BC1 / BC3
    BCF_ASTC_LA,     // 16 bytes a 4x4 block: BC5_UNORM, logical (R,G) stored in (L,A)
    BCF_R8,          // 1 byte a texel: BC4_UNORM
    BCF_R8_SNORM,    // BC4_SNORM
    BCF_RG8,         // 2 bytes a texel: BC5_SNORM is the only user (snorm below)
    BCF_RG8_SNORM,
    BCF_RGBA8,
    BCF_RGBA8_SRGB,
    BCF_RGBA16F,
} BcfTarget;

static inline bool bcf_is_bc(uint32_t f) { return f >= 0x41 && f <= 0x50; }

// The fallback target for an NVN BC format, BCF_NONE for every other format.
static inline BcfTarget bcf_target(uint32_t f) {
    switch (f) {
    case 0x41: case 0x42: case 0x45: case 0x46: return BCF_ASTC_RGBA;  // BC1 (+sRGB)
    case 0x43: case 0x47: return BCF_RGBA8;                           // BC2 (+sRGB)
    case 0x44: case 0x48: return BCF_ASTC_RGBA;                       // BC3 (+sRGB)
    case 0x49: return BCF_R8;
    case 0x4A: return BCF_R8_SNORM;
    case 0x4B: return BCF_ASTC_LA;
    case 0x4C: return BCF_RG8_SNORM;
    case 0x4D: case 0x4E: return BCF_RGBA8;                           // BC7 (+sRGB)
    case 0x4F: case 0x50: return BCF_RGBA16F;                         // BC6H (+signed)
    default: return BCF_NONE;
    }
}

static inline bool bcf_target_is_astc(BcfTarget t) { return t == BCF_ASTC_RGBA || t == BCF_ASTC_LA; }
static inline uint32_t bcf_target_bpp(BcfTarget t) {  // bytes a texel; 0 for ASTC (16 bytes a 4x4 block)
    switch (t) {
    case BCF_ASTC_RGBA: case BCF_ASTC_LA: return 0;
    case BCF_R8: case BCF_R8_SNORM: return 1;
    case BCF_RG8: case BCF_RG8_SNORM: return 2;
    case BCF_RGBA16F: return 8;
    default: return 4;
    }
}
// sRGB storage (BC1/BC2/BC3/BC7 sRGB variants): the sampled value goes through the sRGB curve in hardware.
static inline bool bcf_target_srgb(uint32_t f) { return f == 0x45 || f == 0x46 || f == 0x47 || f == 0x48 || f == 0x4E; }

#ifdef BCF_IMPLEMENTATION
#include <stdlib.h>
#include <string.h>

#define BCDEC_STATIC
#define BCDEC_IMPLEMENTATION
#define BCDEC_BC4BC5_PRECISE
#include "../bcdec.h"
#include "../bc1_astc.h"

// wb x hb blocks (row-major, contiguous) -> out, rows of wb * 4 texels of bcf_target_bpp(target) bytes (or wb ASTC
// blocks of 16 bytes). Parallelism is the caller's (the Metal upload runs on the render thread, where a texture
// load's decode is a few ms at most).
static void bcf_decode(uint32_t nvn_format, BcfTarget target, const uint8_t *blocks, uint32_t wb, uint32_t hb,
                       uint8_t *out) {
    if (!wb || !hb) return;
    switch (target) {
    case BCF_ASTC_RGBA:
        if (nvn_format == 0x41 || nvn_format == 0x42 || nvn_format == 0x45 || nvn_format == 0x46)
            bc1_to_astc(blocks, out, (uint64_t)wb * hb);
        else
            bc3_to_astc(blocks, out, (uint64_t)wb * hb);
        return;
    case BCF_ASTC_LA:
        bc5_unorm_to_astc_la(blocks, out, (uint64_t)wb * hb);
        return;
    default: break;
    }
    uint32_t bpp = bcf_target_bpp(target);
    uint64_t pitch64 = (uint64_t)wb * 4 * bpp;
    if (pitch64 > 0x7fffffffull) return;  // (a 4 GB row cannot come from a texture the guest can hold)
    int pitch = (int)pitch64;
    // all BC formats here are 4x4 blocks of 8 (BC1/BC4) or 16 bytes
    uint32_t bsize = (nvn_format == 0x41 || nvn_format == 0x42 || nvn_format == 0x45 || nvn_format == 0x46 ||
                      nvn_format == 0x49 || nvn_format == 0x4A) ? 8 : 16;
    for (uint32_t y = 0; y < hb; y++)
        for (uint32_t x = 0; x < wb; x++) {
            const uint8_t *b = blocks + ((uint64_t)y * wb + x) * bsize;
            uint8_t *o = out + (uint64_t)y * 4 * pitch64 + (uint64_t)x * 4 * bpp;
            switch (nvn_format) {
            case 0x43: case 0x47: bcdec_bc2(b, o, pitch); break;
            case 0x49: bcdec_bc4(b, o, pitch, 0); break;
            case 0x4A: bcdec_bc4(b, o, pitch, 1); break;
            case 0x4C: bcdec_bc5(b, o, pitch, 1); break;
            case 0x4F: case 0x50: {  // RGB16F halves -> RGBA16F, alpha 1.0
                uint16_t rgb[16 * 3];
                bcdec_bc6h_half(b, rgb, 4 * 3, nvn_format == 0x50);
                for (int py = 0; py < 4; py++) {
                    uint16_t *d = (uint16_t *)(o + (uint64_t)py * pitch64);
                    for (int px = 0; px < 4; px++) {
                        d[px * 4 + 0] = rgb[(py * 4 + px) * 3 + 0];
                        d[px * 4 + 1] = rgb[(py * 4 + px) * 3 + 1];
                        d[px * 4 + 2] = rgb[(py * 4 + px) * 3 + 2];
                        d[px * 4 + 3] = 0x3C00;
                    }
                }
                break;
            }
            default: bcdec_bc7(b, o, pitch); break;  // (BC7 unorm and sRGB; BC2 sRGB too)
            }
        }
}
#endif
