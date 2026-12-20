// Targeted test for the M1a-3 Metal paths of runtime/nvn/maxwell/translate.c: the >16-texture sampler table,
// TMML's calculate_*_lod, the vertex-stage 1/256 texel snap with rscale, scaled TXQ, and the gather 1/256 + 0.25
// nudge. Each synthesized Maxwell program is translated and its MSL written to <dir>/<name>.metal; the shell wrapper
// then compiles every file with `xcrun metal`.
//
// usage: test_msl_paths <output dir>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../runtime/nvn/maxwell/shader.h"

typedef struct { uint64_t w[512]; int n; } Prog;

static void put(Prog *p, int group, uint64_t w) { (void)group; p->w[p->n++] = w; }
static uint64_t tex2d(int d, int a, int b, int index, int lod_mode) {
    return 0xc038000000000000ull | (uint64_t)d | (uint64_t)a << 8 | (uint64_t)b << 20 | 1ull << 29 |
           0xFull << 31 | (uint64_t)index << 36 | (uint64_t)lod_mode << 55;
}
static uint64_t tmml(int d, int a, int b, int index) {
    return 0xdf58000000000000ull | (uint64_t)d | (uint64_t)a << 8 | (uint64_t)b << 20 | 1ull << 29 |
           0xFull << 31 | (uint64_t)index << 36;
}
static uint64_t tex3d(int d, int a, int b, int index, int lod_mode) {
    return tex2d(d, a, b, index, lod_mode) | (2ull << 29);  // target 3D
}
static uint64_t tmml3d(int d, int a, int b, int index) { return tmml(d, a, b, index) | (2ull << 29); }
static uint64_t texcube(int d, int a, int b, int index, int lod_mode) {
    return tex2d(d, a, b, index, lod_mode) | (3ull << 29);  // target CUBE
}
static uint64_t tmmlcube(int d, int a, int b, int index) { return tmml(d, a, b, index) | (3ull << 29); }
static uint64_t tmml_arr(int d, int a, int b, int index) {
    return tmml(d, a, b, index) | (1ull << 28);  // array texture
}
static uint64_t tex2d_arr(int d, int a, int b, int index, int lod_mode) {
    return tex2d(d, a, b, index, lod_mode) | (1ull << 28);
}
static uint64_t tld4(int d, int a, int b, int index) {
    return 0xc838000000000000ull | (uint64_t)d | (uint64_t)a << 8 | (uint64_t)b << 20 | 1ull << 29 |
           0xFull << 31 | (uint64_t)index << 36;
}
static uint64_t tld4s(int d0, int a, int b, int d1, int comp) {
    return 0xdf00000000000000ull | (uint64_t)d0 | (uint64_t)a << 8 | (uint64_t)b << 20 | (uint64_t)d1 << 28 |
           (uint64_t)comp << 52;
}
static uint64_t bra(int off_bytes) { return 0xe240000000000000ull | ((uint64_t)(off_bytes & 0xFFFFFF) << 20); }
static uint64_t txq(int d, int a, int qt, int index) {
    return 0xdf48000000000000ull | (uint64_t)d | (uint64_t)a << 8 | (uint64_t)qt << 22 | 0xFull << 31 |
           (uint64_t)index << 36;
}

static size_t make(const Prog *p, uint8_t *buf, int stage) {
    memset(buf, 0, 0x80 + 512 * 8 + 128);
    size_t hdr = stage == STAGE_COMPUTE ? 0 : 0x80;
    if (stage == STAGE_FRAGMENT) {
        uint32_t omap = 0xF;
        memcpy(buf + 0x78, &omap, 4);  // (the fragment output map, as tools/test_translate.c writes it)
    }
    uint64_t *q = (uint64_t *)(buf + hdr);
    int groups = (p->n + 2) / 3;
    int total = groups + 1;
    memset(q, 0, (size_t)(total * 4 + 4) * 8);
    for (int g = 0, k = 0; g < groups; g++, k += 3)
        for (int i = 0; i < 3; i++) q[g * 4 + 1 + i] = k + i < p->n ? p->w[k + i] : p->w[p->n - 1];
    int i = total * 4;
    q[i++] = 0x001f8000fc0007e0ull;
    q[i++] = 0xe30000000007000full;   // EXIT
    q[i++] = 0xe2400fffff87000full;   // BRA self
    q[i++] = 0xe2400fffff87000full;
    return hdr + (size_t)i * 8 + 64;
}

static int failures;
static void expect(const char *name, const char *msl, const char *needle) {
    if (!msl || !strstr(msl, needle)) {
        fprintf(stderr, "%s: missing \"%s\"\n", name, needle);
        failures++;
    }
}

static void dump(const char *dir, const char *name, const char *msl) {
    char path[1024];
    snprintf(path, sizeof path, "%s/%s.metal", dir, name);
    FILE *f = fopen(path, "wb");
    if (!f) { perror(path); exit(1); }
    fputs(msl, f);
    fclose(f);
}

static void run(const char *dir, const char *name, Prog *p, int stage, ShaderKey *key) {
    static uint8_t buf[0x80 + 512 * 8 + 128];
    size_t n = make(p, buf, stage);
    ShaderInfo *s = maxwell_translate(buf, n, stage, key);
    if (!s->msl) {
        fprintf(stderr, "%s: translation failed: %s\n", name, s->error);
        failures++;
        maxwell_free(s);
        return;
    }
    dump(dir, name, s->msl);
    if (!strcmp(name, "frag_smap")) {
        expect(name, s->msl, "array<sampler, 16> ss [[sampler(0)]]");
        expect(name, s->msl, "buffer(22)");
        expect(name, s->msl, "sampler s16 = ss[smap[16]]");
    } else if (!strcmp(name, "frag_tmml")) {
        expect(name, s->msl, "calculate_clamped_lod");
        expect(name, s->msl, "calculate_unclamped_lod");
        expect(name, s->msl, "lod.x * 256.0f");
    } else if (!strcmp(name, "frag_tmml_array")) {
        expect(name, s->msl, "calculate_clamped_lod");
        expect(name, s->msl, "calculate_clamped_lod(s0, float2");
    } else if (!strcmp(name, "frag_tmml_3d") || !strcmp(name, "frag_tmml_cube")) {
        expect(name, s->msl, "calculate_clamped_lod");
    } else if (!strcmp(name, "vert_snap")) {
        expect(name, s->msl, "snap_vs2");
        // (the vertex stage picks the first cbuf slot the shader does not use: 18 is the streams' base)
        expect(name, s->msl, "float4 *rscale [[buffer(2)]]");
        expect(name, s->msl, "get_width(lv)) / rscale");
    } else if (!strcmp(name, "frag_struct")) {
        expect(name, s->msl, "do {");
    } else if (!strcmp(name, "frag_gather")) {
        expect(name, s->msl, "snap_gather2");
        expect(name, s->msl, "+ 0.25f");
        // (rounded on the allocation's texels, as glsl_gather: the guest grid of a scaled target took the 2x2 before)
        expect(name, s->msl, "snap_gather2(float2 uv, T t) { float2 sz = float2(t.get_width(0), t.get_height(0)); return");
    }
    printf("%s: translated (%zu bytes MSL)\n", name, strlen(s->msl));
    maxwell_free(s);
}

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: %s <output dir>\n", argv[0]); return 2; }
    ShaderKey key;
    memset(&key, 0, sizeof key);
    key.flip_y = true;

    Prog p;
    // (M1a-3.5) static stacks + structured control flow in MSL: a forward BRA over one texture lookup.
    maxwell_static_stacks = true;
    maxwell_structured = true;
    memset(&p, 0, sizeof p);
    put(&p, 0, bra(8));                 // pc 8 -> pc 24
    put(&p, 0, tex2d(0, 0, 1, 0, 1));   // pc 16 (skipped)
    put(&p, 0, tex2d(0, 0, 1, 0, 1));   // pc 24
    run(argv[1], "frag_struct", &p, STAGE_FRAGMENT, &key);
    maxwell_static_stacks = maxwell_structured = false;

    memset(&p, 0, sizeof p);
    for (int i = 0; i < 17; i++) put(&p, 0, tex2d(0, 0, 1, i, 1));
    run(argv[1], "frag_smap", &p, STAGE_FRAGMENT, &key);

    memset(&p, 0, sizeof p);
    put(&p, 0, tex2d(0, 0, 1, 0, 1));
    put(&p, 0, tmml(0, 0, 2, 0));
    run(argv[1], "frag_tmml", &p, STAGE_FRAGMENT, &key);

    memset(&p, 0, sizeof p);
    put(&p, 0, tex3d(0, 0, 3, 0, 1));
    put(&p, 0, tmml3d(0, 0, 3, 0));
    run(argv[1], "frag_tmml_3d", &p, STAGE_FRAGMENT, &key);

    memset(&p, 0, sizeof p);
    put(&p, 0, texcube(0, 0, 3, 0, 1));
    put(&p, 0, tmmlcube(0, 0, 3, 0));
    run(argv[1], "frag_tmml_cube", &p, STAGE_FRAGMENT, &key);

    memset(&p, 0, sizeof p);
    put(&p, 0, tex2d_arr(0, 0, 2, 0, 1));  // 2D array: coords r1, layer r0
    put(&p, 0, tmml_arr(0, 0, 2, 0));
    run(argv[1], "frag_tmml_array", &p, STAGE_FRAGMENT, &key);

    memset(&p, 0, sizeof p);
    put(&p, 0, tex2d(0, 0, 1, 0, 3));  // explicit LOD in r1
    put(&p, 0, txq(0, 1, 1, 0));       // scaled dimension query
    run(argv[1], "vert_snap", &p, STAGE_VERTEX, &key);

    memset(&p, 0, sizeof p);
    put(&p, 0, tex2d(0, 0, 1, 0, 1));  // establish the slot's type
    put(&p, 0, tld4(0, 0, 2, 0));
    put(&p, 0, tld4s(4, 0, 3, 6, 0));
    run(argv[1], "frag_gather", &p, STAGE_FRAGMENT, &key);

    if (failures) { fprintf(stderr, "MSL path test: %d failure(s)\n", failures); return 1; }
    printf("MSL path test: OK\n");
    return 0;
}
