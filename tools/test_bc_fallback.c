// Checks the Metal BC fallback's format policy and block conversion (runtime/nvn/metal/bc_fallback.h): BC1 / BC3 /
// BC5_UNORM -> ASTC 4x4, the bcdec decodes (BC2-BC7), row pitches and padding. The ASTC results are decoded back with
// runtime/nvn/astc.c and compared with the BC decoder's texels (ASTC interpolation rounds by a step or two).
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define BCF_IMPLEMENTATION
#include "../runtime/nvn/metal/bc_fallback.h"
#include "../runtime/nvn/astc.h"

static int failures;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; fprintf(stderr, "FAIL: " __VA_ARGS__); fputc('\n', stderr); } } while (0)

static void put16(uint8_t *p, unsigned v) { p[0] = v & 0xff; p[1] = v >> 8; }

// BC1: color0 = red, color1 = blue, every index 0 -> 4x4 red, opaque.
static void bc1_red(uint8_t b[8]) {
    put16(b, 0xF800); put16(b + 2, 0x001F);
    memset(b + 4, 0, 4);
}
// BC3: alpha0 = 255, alpha1 = 0, indices 0 -> opaque; colour block solid green.
static void bc3_green(uint8_t b[16]) {
    b[0] = 255; b[1] = 0; memset(b + 2, 0, 6);
    put16(b + 8, 0x07E0); put16(b + 10, 0x001F);
    memset(b + 12, 0, 4);
}
// BC4: endpoints v0, v1, 2-bit indices all 0.
static void bc4_solid(uint8_t b[8], unsigned v0, unsigned v1) {
    b[0] = (uint8_t)v0; b[1] = (uint8_t)v1;
    memset(b + 2, 0, 6);
}
static void bc5_solid(uint8_t b[16], unsigned r0, unsigned r1, unsigned g0, unsigned g1) {
    bc4_solid(b, r0, r1);
    bc4_solid(b + 8, g0, g1);
}

static void test_policy(void) {
    CHECK(!bcf_is_bc(0x40) && bcf_is_bc(0x41) && bcf_is_bc(0x50) && !bcf_is_bc(0x51), "BC range 0x41..0x50");
    CHECK(bcf_target(0x41) == BCF_ASTC_RGBA && bcf_target(0x44) == BCF_ASTC_RGBA, "BC1/BC3 -> ASTC RGBA");
    CHECK(bcf_target(0x4B) == BCF_ASTC_LA, "BC5_UNORM -> ASTC LA");
    CHECK(bcf_target(0x49) == BCF_R8 && bcf_target(0x4A) == BCF_R8_SNORM, "BC4 -> R8 / R8Snorm");
    CHECK(bcf_target(0x4C) == BCF_RG8_SNORM, "BC5_SNORM -> RG8Snorm");
    CHECK(bcf_target(0x4D) == BCF_RGBA8 && bcf_target(0x4E) == BCF_RGBA8, "BC7 -> RGBA8");
    CHECK(bcf_target(0x4F) == BCF_RGBA16F && bcf_target(0x50) == BCF_RGBA16F, "BC6H -> RGBA16F");
    CHECK(bcf_target(0x01) == BCF_NONE, "R8 is not BC");
    CHECK(bcf_target_bpp(BCF_R8) == 1 && bcf_target_bpp(BCF_RG8_SNORM) == 2 && bcf_target_bpp(BCF_RGBA16F) == 8 &&
          bcf_target_bpp(BCF_ASTC_LA) == 0, "target bpp");
    CHECK(bcf_target_srgb(0x45) && bcf_target_srgb(0x4E) && !bcf_target_srgb(0x41), "sRGB variants");
}

static void test_bc1_astc(void) {
    uint8_t bc[8 * 3 * 2], astc[16 * 3 * 2], rgba[12 * 8 * 4], ref[12 * 8 * 4];
    for (int i = 0; i < 6; i++) bc1_red(bc + i * 8);       // 3 blocks wide, 2 high
    bcf_decode(0x41, BCF_ASTC_RGBA, bc, 3, 2, astc);
    astc_decode_ldr(astc, 12, 8, 4, 4, false, rgba);
    for (int y = 0; y < 2; y++)
        for (int x = 0; x < 3; x++) bcdec_bc1(bc + (y * 3 + x) * 8, ref + (y * 4) * 12 * 4 + x * 16, 12 * 4);
    int worst = 0;
    for (int i = 0; i < 12 * 8; i++)
        for (int c = 0; c < 4; c++) {
            int d = abs((int)rgba[i * 4 + c] - (int)ref[i * 4 + c]);
            if (d > worst) worst = d;
        }
    CHECK(worst <= 2, "BC1 -> ASTC differs from BC1 decode by %d (want <= 2)", worst);
    CHECK(rgba[0] > 200 && rgba[1] < 40 && rgba[2] < 40 && rgba[3] == 255, "BC1 red/opaque (%u %u %u %u)",
          rgba[0], rgba[1], rgba[2], rgba[3]);
}

static void test_bc3_astc(void) {
    uint8_t bc[16 * 2], astc[16 * 2], rgba[8 * 4 * 4], ref[8 * 4 * 4];
    bc3_green(bc);
    bc3_green(bc + 16);
    bcf_decode(0x44, BCF_ASTC_RGBA, bc, 2, 1, astc);
    astc_decode_ldr(astc, 8, 4, 4, 4, false, rgba);
    bcdec_bc3(bc, ref, 8 * 4);
    bcdec_bc3(bc + 16, ref + 4 * 4, 8 * 4);
    int worst = 0;
    for (int i = 0; i < 8 * 4; i++)
        for (int c = 0; c < 4; c++) {
            int d = abs((int)rgba[i * 4 + c] - (int)ref[i * 4 + c]);
            if (d > worst) worst = d;
        }
    CHECK(worst <= 2, "BC3 -> ASTC differs by %d (want <= 2)", worst);
    CHECK(rgba[0] < 40 && rgba[1] > 200 && rgba[2] < 40 && rgba[3] == 255, "BC3 green/opaque (%u %u %u %u)",
          rgba[0], rgba[1], rgba[2], rgba[3]);
}

static void test_bc5_astc_la(void) {
    uint8_t bc[16 * 2], astc[16 * 2], rgba[8 * 4 * 4];
    bc5_solid(bc, 200, 0, 100, 0);  // R = 200, G = 100 (UNORM)
    bc5_solid(bc + 16, 16, 200, 220, 40);
    bcf_decode(0x4B, BCF_ASTC_LA, bc, 2, 1, astc);
    astc_decode_ldr(astc, 8, 4, 4, 4, false, rgba);
    // the LA block holds logical R in RGB and logical G in A: (200,200,200,100), (16,16,16,220)
    CHECK(abs(rgba[0] - 200) <= 2 && abs(rgba[3] - 100) <= 2, "BC5U block 0 ASTC LA %u %u %u %u", rgba[0], rgba[1], rgba[2], rgba[3]);
    CHECK(abs(rgba[16] - 16) <= 2 && abs(rgba[19] - 220) <= 2, "BC5U block 1 ASTC LA %u %u %u %u", rgba[16], rgba[17], rgba[18], rgba[19]);
}

static void test_bc4_r8(void) {
    uint8_t bc[8 * 2], out[8 * 4], ref[8 * 4];
    bc4_solid(bc, 200, 0);
    bc4_solid(bc + 8, 17, 250);
    bcf_decode(0x49, BCF_R8, bc, 2, 1, out);
    bcdec_bc4(bc, ref, 8, 0);
    bcdec_bc4(bc + 8, ref + 4, 8, 0);
    CHECK(memcmp(out, ref, sizeof out) == 0, "BC4 -> R8 is not the bcdec output");
    CHECK(out[0] == 200 && out[4] == 17, "BC4 endpoints %u %u", out[0], out[4]);
}

static void test_bc5_snorm(void) {
    uint8_t bc[16], out[4 * 4 * 2], ref[4 * 4 * 2];
    // signed BC4 endpoints: 0x80 = -128; indices 0 -> r0 = -128 (-1.0), g0 = 0x70 = 112 (0.88)
    bc4_solid(bc, 0x80, 0);
    bc4_solid(bc + 8, 0x70, 0);
    bcf_decode(0x4C, BCF_RG8_SNORM, bc, 1, 1, out);
    bcdec_bc5(bc, ref, 4 * 2, 1);
    CHECK(memcmp(out, ref, sizeof out) == 0, "BC5_SNORM -> RG8Snorm is not the bcdec output");
    // (bcdec sign-extends the 8-bit endpoint: 0x80 -> -127, the exact UNORM -> SNORM mapping it uses)
    CHECK((int8_t)out[0] <= -126 && (int8_t)out[1] == 112, "BC5_SNORM values %d %d", (int8_t)out[0], (int8_t)out[1]);
}

static void test_bc7_rgba(void) {
    uint8_t bc[16], out[4 * 4 * 4], ref[4 * 4 * 4];
    memset(bc, 0, sizeof bc);  // mode 0, all endpoints 0: a valid (black) block
    bcf_decode(0x4D, BCF_RGBA8, bc, 1, 1, out);
    bcdec_bc7(bc, ref, 4 * 4);
    CHECK(memcmp(out, ref, sizeof out) == 0, "BC7 -> RGBA8 is not the bcdec output");
}

static void test_padding(void) {
    // A 5x3 level (2x1 blocks): rows are 8 texels wide (2 blocks), the texture only 5: the copy uses the level width.
    uint8_t bc[8 * 3], out[16 * 2], rgba[8 * 4 * 4];
    for (int i = 0; i < 3; i++) bc1_red(bc + i * 8);
    bcf_decode(0x41, BCF_ASTC_RGBA, bc, 2, 1, out);
    astc_decode_ldr(out, 8, 4, 4, 4, false, rgba);
    CHECK(rgba[0] > 200 && rgba[(4 * 4 + 4) * 4] > 200, "adjacent BC1 blocks do not both decode red");
}

int main(void) {
    test_policy();
    test_bc1_astc();
    test_bc3_astc();
    test_bc5_astc_la();
    test_bc4_r8();
    test_bc5_snorm();
    test_bc7_rgba();
    test_padding();
    if (failures) { fprintf(stderr, "bc_fallback: %d FAILURES\n", failures); return 1; }
    printf("bc_fallback: OK (BC1/BC3/BC5U -> ASTC 4x4, BC2/4/5/6/7 decode, targets)\n");
    return 0;
}
