#include <sys/mman.h>
#include <math.h>
#include "paths.h"
#include "settings.h"
#include "ui/menu.h"
// Metal renderer for the NVN layer: window, textures, command execution, presentation.
#include <sys/stat.h>
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include "output_scale.h"
#import <QuartzCore/CAMetalLayer.h>
#include <SDL3/SDL.h>
#include <SDL3/SDL_metal.h>
#include <stdatomic.h>

#include "nvn.h"
#include "rqueue.h"
#include "scale_group.h"
#include "pack16.h"
#include "renderer.h"
#include "texpatch.h"
#define BCF_IMPLEMENTATION
#include "bc_fallback.h"

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static CAMetalLayer *layer;
static SDL_Window *window;
static atomic_bool ui_ready;
static atomic_bool g_low_memory;
static bool low_memory_watch(void *userdata, SDL_Event *e) {
    (void)userdata;
    if (e->type == SDL_EVENT_LOW_MEMORY) atomic_store(&g_low_memory, true);
    extern void renderer_save_pipelines(void);
    if (e->type == SDL_EVENT_WILL_ENTER_BACKGROUND || e->type == SDL_EVENT_TERMINATING || e->type == SDL_EVENT_QUIT)
        renderer_save_pipelines();
    return true;
}
static id<MTLRenderPipelineState> present_pipe;
static id<MTLSamplerState> present_sampler;
id<MTLBuffer> g_guest_buffer;  // wraps the guest heap so GPU addresses map to buffer offsets
uint64_t g_guest_buffer_base;

// ================================================================== formats
typedef struct { MTLPixelFormat pf; uint8_t expand_rgb; uint8_t force_alpha_one; uint8_t expand16; } MtlFormat;

static MtlFormat mtl_format(uint32_t f) {
    switch (f) {
    case 0x01: return (MtlFormat){MTLPixelFormatR8Unorm};
    case 0x02: return (MtlFormat){MTLPixelFormatR8Snorm};
    case 0x03: return (MtlFormat){MTLPixelFormatR8Uint};
    case 0x04: return (MtlFormat){MTLPixelFormatR8Sint};
    case 0x05: return (MtlFormat){MTLPixelFormatR16Float};
    case 0x06: return (MtlFormat){MTLPixelFormatR16Unorm};
    case 0x07: return (MtlFormat){MTLPixelFormatR16Snorm};
    case 0x08: return (MtlFormat){MTLPixelFormatR16Uint};
    case 0x09: return (MtlFormat){MTLPixelFormatR16Sint};
    case 0x0A: return (MtlFormat){MTLPixelFormatR32Float};
    case 0x0B: return (MtlFormat){MTLPixelFormatR32Uint};
    case 0x0C: return (MtlFormat){MTLPixelFormatR32Sint};
    case 0x0D: return (MtlFormat){MTLPixelFormatRG8Unorm};
    case 0x0E: return (MtlFormat){MTLPixelFormatRG8Snorm};
    case 0x0F: return (MtlFormat){MTLPixelFormatRG8Uint};
    case 0x10: return (MtlFormat){MTLPixelFormatRG8Sint};
    case 0x11: return (MtlFormat){MTLPixelFormatRG16Float};
    case 0x12: return (MtlFormat){MTLPixelFormatRG16Unorm};
    case 0x13: return (MtlFormat){MTLPixelFormatRG16Snorm};
    case 0x14: return (MtlFormat){MTLPixelFormatRG16Uint};
    case 0x15: return (MtlFormat){MTLPixelFormatRG16Sint};
    case 0x16: return (MtlFormat){MTLPixelFormatRG32Float};
    case 0x17: return (MtlFormat){MTLPixelFormatRG32Uint};
    case 0x18: return (MtlFormat){MTLPixelFormatRG32Sint};
    case 0x19: return (MtlFormat){MTLPixelFormatRGBA8Unorm, 1, 1};
    case 0x25: return (MtlFormat){MTLPixelFormatRGBA8Unorm};
    case 0x26: return (MtlFormat){MTLPixelFormatRGBA8Snorm};
    case 0x27: return (MtlFormat){MTLPixelFormatRGBA8Uint};
    case 0x28: return (MtlFormat){MTLPixelFormatRGBA8Sint};
    case 0x29: return (MtlFormat){MTLPixelFormatRGBA16Float};
    case 0x2A: return (MtlFormat){MTLPixelFormatRGBA16Unorm};
    case 0x2B: return (MtlFormat){MTLPixelFormatRGBA16Snorm};
    case 0x2C: return (MtlFormat){MTLPixelFormatRGBA16Uint};
    case 0x2D: return (MtlFormat){MTLPixelFormatRGBA16Sint};
    case 0x2E: return (MtlFormat){MTLPixelFormatRGBA32Float};
    case 0x2F: return (MtlFormat){MTLPixelFormatRGBA32Uint};
    case 0x30: return (MtlFormat){MTLPixelFormatRGBA32Sint};
    case 0x31: return (MtlFormat){MTLPixelFormatStencil8};
    // Guest D16: default to Depth32Float + shader unorm16 quantize (renderer depth16_quant).
    // Apple TBDR Depth16Unorm + Equal/NotEqual material-ID routing produced 16x16/32x32 tile blocks.
    // LARECOMP_D16_NATIVE=1 keeps real Depth16Unorm for A/B.
    case 0x32: return (MtlFormat){getenv("LARECOMP_D16_NATIVE") ? MTLPixelFormatDepth16Unorm : MTLPixelFormatDepth32Float};
    case 0x33: return (MtlFormat){MTLPixelFormatDepth32Float};
    case 0x34: return (MtlFormat){MTLPixelFormatDepth32Float};
    case 0x35: return (MtlFormat){MTLPixelFormatDepth32Float_Stencil8};
    case 0x36: return (MtlFormat){MTLPixelFormatDepth32Float_Stencil8};
    case 0x37: return (MtlFormat){MTLPixelFormatRGBA8Unorm_sRGB, 0, 1};
    case 0x38: return (MtlFormat){MTLPixelFormatRGBA8Unorm_sRGB};
#if TARGET_OS_OSX
    // macOS Metal has no ABGR4 / B5G6R5 / A1BGR5: expand to RGBA8 on upload (pack16.h)
    case 0x39: return (MtlFormat){MTLPixelFormatRGBA8Unorm, 0, 0, METAL_PACK16_ABGR4};
    case 0x3A: return (MtlFormat){MTLPixelFormatRGBA8Unorm, 0, 0, METAL_PACK16_B5G6R5};
    case 0x3B: return (MtlFormat){MTLPixelFormatRGBA8Unorm, 0, 0, METAL_PACK16_A1BGR5};
    case 0x3C: return (MtlFormat){MTLPixelFormatRGBA8Unorm, 0, 0, METAL_PACK16_B5G6R5};
#else
    case 0x39: return (MtlFormat){MTLPixelFormatABGR4Unorm};
    case 0x3A: return (MtlFormat){MTLPixelFormatB5G6R5Unorm};
    case 0x3B: return (MtlFormat){MTLPixelFormatA1BGR5Unorm};
    case 0x3C: return (MtlFormat){MTLPixelFormatB5G6R5Unorm};
#endif
    case 0x3D: return (MtlFormat){MTLPixelFormatRGB10A2Unorm};
    case 0x3E: return (MtlFormat){MTLPixelFormatRGB10A2Uint};
    case 0x3F: return (MtlFormat){MTLPixelFormatRG11B10Float};
    case 0x40: return (MtlFormat){MTLPixelFormatRGB9E5Float};
    case 0x41: case 0x42: return (MtlFormat){MTLPixelFormatBC1_RGBA};
    case 0x43: return (MtlFormat){MTLPixelFormatBC2_RGBA};
    case 0x44: return (MtlFormat){MTLPixelFormatBC3_RGBA};
    case 0x45: case 0x46: return (MtlFormat){MTLPixelFormatBC1_RGBA_sRGB};
    case 0x47: return (MtlFormat){MTLPixelFormatBC2_RGBA_sRGB};
    case 0x48: return (MtlFormat){MTLPixelFormatBC3_RGBA_sRGB};
    case 0x49: return (MtlFormat){MTLPixelFormatBC4_RUnorm};
    case 0x4A: return (MtlFormat){MTLPixelFormatBC4_RSnorm};
    case 0x4B: return (MtlFormat){MTLPixelFormatBC5_RGUnorm};
    // 0x4C = signed RGTC2 (interior normal maps break if decoded unsigned). LARECOMP_BC5_UNORM=1 decodes it
    // unsigned: that removes the overworld grass hatch/moire (see notes/PLAN.md) but wrecks interiors.
    case 0x4C: return (MtlFormat){getenv("LARECOMP_BC5_UNORM") ? MTLPixelFormatBC5_RGUnorm : MTLPixelFormatBC5_RGSnorm};
    case 0x4D: return (MtlFormat){MTLPixelFormatBC7_RGBAUnorm};
    case 0x4E: return (MtlFormat){MTLPixelFormatBC7_RGBAUnorm_sRGB};
    case 0x4F: return (MtlFormat){MTLPixelFormatBC6H_RGBFloat};
    case 0x50: return (MtlFormat){MTLPixelFormatBC6H_RGBUfloat};
    case 0x6D: return (MtlFormat){MTLPixelFormatRGBA8Unorm, 0, 1};
    case 0x71: return (MtlFormat){MTLPixelFormatRGBA16Float, 0, 1};
    case 0x76: return (MtlFormat){MTLPixelFormatRGBA32Float, 0, 1};
    case 0x79: return (MtlFormat){MTLPixelFormatASTC_4x4_LDR};
    case 0x7A: return (MtlFormat){MTLPixelFormatASTC_5x4_LDR};
    case 0x7B: return (MtlFormat){MTLPixelFormatASTC_5x5_LDR};
    case 0x7C: return (MtlFormat){MTLPixelFormatASTC_6x5_LDR};
    case 0x7D: return (MtlFormat){MTLPixelFormatASTC_6x6_LDR};
    case 0x7E: return (MtlFormat){MTLPixelFormatASTC_8x5_LDR};
    case 0x7F: return (MtlFormat){MTLPixelFormatASTC_8x6_LDR};
    case 0x80: return (MtlFormat){MTLPixelFormatASTC_8x8_LDR};
    case 0x81: return (MtlFormat){MTLPixelFormatASTC_10x5_LDR};
    case 0x82: return (MtlFormat){MTLPixelFormatASTC_10x6_LDR};
    case 0x83: return (MtlFormat){MTLPixelFormatASTC_10x8_LDR};
    case 0x84: return (MtlFormat){MTLPixelFormatASTC_10x10_LDR};
    case 0x85: return (MtlFormat){MTLPixelFormatASTC_12x10_LDR};
    case 0x86: return (MtlFormat){MTLPixelFormatASTC_12x12_LDR};
    case 0x87: return (MtlFormat){MTLPixelFormatASTC_4x4_sRGB};
    case 0x88: return (MtlFormat){MTLPixelFormatASTC_5x4_sRGB};
    case 0x89: return (MtlFormat){MTLPixelFormatASTC_5x5_sRGB};
    case 0x8A: return (MtlFormat){MTLPixelFormatASTC_6x5_sRGB};
    case 0x8B: return (MtlFormat){MTLPixelFormatASTC_6x6_sRGB};
    case 0x8C: return (MtlFormat){MTLPixelFormatASTC_8x5_sRGB};
    case 0x8D: return (MtlFormat){MTLPixelFormatASTC_8x6_sRGB};
    case 0x8E: return (MtlFormat){MTLPixelFormatASTC_8x8_sRGB};
    case 0x8F: return (MtlFormat){MTLPixelFormatASTC_10x5_sRGB};
    case 0x90: return (MtlFormat){MTLPixelFormatASTC_10x6_sRGB};
    case 0x91: return (MtlFormat){MTLPixelFormatASTC_10x8_sRGB};
    case 0x92: return (MtlFormat){MTLPixelFormatASTC_10x10_sRGB};
    case 0x93: return (MtlFormat){MTLPixelFormatASTC_12x10_sRGB};
    case 0x94: return (MtlFormat){MTLPixelFormatASTC_12x12_sRGB};
#if TARGET_OS_OSX
    case 0x95: case 0x96: case 0x97: return (MtlFormat){MTLPixelFormatRGBA8Unorm, 0, 0, METAL_PACK16_A1BGR5};
#else
    case 0x95: case 0x97: return (MtlFormat){MTLPixelFormatA1BGR5Unorm};
    case 0x96: return (MtlFormat){MTLPixelFormatA1BGR5Unorm};
#endif
    case 0x98: return (MtlFormat){MTLPixelFormatBGRA8Unorm, 0, 1};
    case 0x99: return (MtlFormat){MTLPixelFormatBGRA8Unorm};
    case 0x9A: return (MtlFormat){MTLPixelFormatBGRA8Unorm_sRGB, 0, 1};
    case 0x9B: return (MtlFormat){MTLPixelFormatBGRA8Unorm_sRGB};
    default:
        return (MtlFormat){MTLPixelFormatRGBA8Unorm};
    }
}

bool renderer_format_is_depth(uint32_t f) { return f >= 0x31 && f <= 0x36; }
bool renderer_format_has_stencil(uint32_t f) { return f == 0x31 || f == 0x35 || f == 0x36; }
// Guest D16 (0x32): shadow maps (square 896x896x3, Less/LessEqual) stay native Depth16Unorm (half bandwidth, no
// depth16_quant); 16:9 material-ID targets stay Depth32Float + unorm16 quantize to avoid TBDR Equal tile blocks.
// LARECOMP_D16_NATIVE=1 forces native D16 everywhere; LARECOMP_D16_SHADOW_D32=1 reverts shadow maps to D32.
bool renderer_depth16_is_native(const NvnTexture *t) {
    static int mode = -1;
    if (mode < 0) {
        if (getenv("LARECOMP_D16_NATIVE")) mode = 2;
        else if (getenv("LARECOMP_D16_SHADOW_D32")) mode = 0;
        else mode = 1;
    }
    if (!t || t->format != 0x32) return false;
    if (mode == 2) return true;
    return mode == 1 && t->width == t->height;
}
// Hardware BC formats: every Apple Silicon Mac and Apple9+ iPhone/iPad. Set in backend_init; LARECOMP_NO_BC=1 forces
// the CPU/fallback path on a Mac (testing), LARECOMP_BC_NATIVE=1 the native one where the device is not queried.
bool g_bc_native = true;
bool renderer_bc_native(void) { return g_bc_native; }

// The Metal format a texture is allocated in (BC formats stay BC where the GPU has them; elsewhere the upload decodes
// the blocks into this format, runtime/nvn/metal/bc_fallback.h).
static MtlFormat mtl_storage_format(uint32_t f) {
    if (g_bc_native || !bcf_is_bc(f)) return mtl_format(f);
    switch (bcf_target(f)) {
    case BCF_ASTC_RGBA: return (MtlFormat){bcf_target_srgb(f) ? MTLPixelFormatASTC_4x4_sRGB : MTLPixelFormatASTC_4x4_LDR};
    case BCF_ASTC_LA: return (MtlFormat){MTLPixelFormatASTC_4x4_LDR};
    case BCF_R8: return (MtlFormat){MTLPixelFormatR8Unorm};
    case BCF_R8_SNORM: return (MtlFormat){MTLPixelFormatR8Snorm};
    case BCF_RG8_SNORM: return (MtlFormat){MTLPixelFormatRG8Snorm};
    case BCF_RGBA8: return (MtlFormat){bcf_target_srgb(f) ? MTLPixelFormatRGBA8Unorm_sRGB : MTLPixelFormatRGBA8Unorm};
    case BCF_RGBA16F: return (MtlFormat){MTLPixelFormatRGBA16Float};
    default: return mtl_format(f);
    }
}

MTLPixelFormat renderer_pixel_format(uint32_t f) {
    if (!g_bc_native && bcf_is_bc(f)) return mtl_storage_format(f).pf;  // (a view of a decoded texture keeps its format)
    return mtl_format(f).pf;
}
bool renderer_format_alpha_one(uint32_t f) { return mtl_format(f).force_alpha_one; }

// ================================================================== textures
typedef struct {
    __unsafe_unretained id<MTLTexture> tex;  // retained manually (CFBridgingRetain)
    bool gpu_owned;     // written by the GPU (render target / copy dest): never re-uploaded
    bool uploaded;
    bool dynamic;        // contents changed after the first upload: verify fully every frame
    uint64_t data_hash, sample_hash;
    uint64_t checked_frame, full_frame;
    bool scalable;       // screen-shaped render target: allocated at its group's resolution
    uint8_t rs_group;    // 0 none, 1 RS_OUT, 2 RS_SCENE
    bool presented;      // has been shown by backend_present (a swapchain image)
    uint64_t touched_frame;  // last frame it was written (cleared at the first write of a frame when reshaped)
    uint32_t level_gen;      // g_level_gen when last used as a render target
    uint64_t frame_cleared;  // LARECOMP_FRAME_CLEAR: frame it was last cleared at first use
    float sx, sy;        // allocation scale relative to the guest's size
    int reg;             // slot in g_reg (live textures, for the "largest textures" dump) + 1
    int tp;              // runtime/nvn/texpatch.c: 0 not checked yet, -1 none, else known UI texture + 1
    uint32_t tp_gen;     // texpatch_generation() it was last uploaded with
    // 3-tier LRU resolution pool for scalable RTs: Dynamic resolution stepping between adjacent scales
    // swaps pre-allocated MTLTextures in O(1) instead of destroying/reallocating every target mid-play.
    struct { __unsafe_unretained id<MTLTexture> tex; float sx, sy; } tier_pool[3];
} TexBackend;

// Live textures (diagnostics: the overworld slowdown at 32:9 - the same textures used 870 MB and 4x the GPU time
// until a window resize reallocated them; user 2026-10-09). Dumped when the frame rate stays low.
static NvnTexture *g_reg[16384];
static int g_reg_n;
static void reg_add(NvnTexture *t, TexBackend *b) {
    if (b->reg || g_reg_n >= 16384) return;
    g_reg[g_reg_n++] = t;
    b->reg = g_reg_n;
}
static void reg_remove(TexBackend *b) {
    if (!b->reg) return;
    int i = b->reg - 1;
    NvnTexture *last = g_reg[--g_reg_n];
    g_reg[i] = last;
    if (last && last->backend) ((TexBackend *)last->backend)->reg = i + 1;
    b->reg = 0;
}
static void dump_largest_textures(const char *why) {
    int idx[16];
    uint64_t sz[16];
    int n = 0;
    for (int i = 0; i < g_reg_n; i++) {
        TexBackend *b = g_reg[i] ? (TexBackend *)g_reg[i]->backend : NULL;
        if (!b || !b->tex) continue;
        uint64_t a = b->tex.allocatedSize;
        int k = n < 16 ? n++ : 15;
        if (k == 15 && n == 16 && a <= sz[15]) continue;
        while (k > 0 && sz[k - 1] < a) { sz[k] = sz[k - 1]; idx[k] = idx[k - 1]; k--; }
        sz[k] = a; idx[k] = i;
    }
    LOG("[texdump] %s: %d live textures, largest:\n", why, g_reg_n);
    for (int k = 0; k < n; k++) {
        NvnTexture *t = g_reg[idx[k]];
        TexBackend *b = (TexBackend *)t->backend;
        LOG("[texdump]   %6.1f MB  guest %ux%u f%#x tgt %u lv %u | mtl %lux%lu lv %lu | scalable %d scale %.2fx%.2f %s\n",
            sz[k] / 1048576.0, t->width, t->height, t->format, t->target, t->levels, (unsigned long)b->tex.width,
            (unsigned long)b->tex.height, (unsigned long)b->tex.mipmapLevelCount, b->scalable, b->sx, b->sy, t->label);
    }
}

static uint64_t frames, total_frames;
uint64_t renderer_present_count(void) { return total_frames; }

// Output resolution: render targets the game sizes for the 1920x1080 screen are allocated at
// (sx, sy) times their guest size. Shaders and the renderer keep working in guest ("logical") units.
// Two scales (runtime/nvn/output_scale.c): the final image (RS_OUT: HUD/menus at the window's resolution) and the 3D
// scene (RS_SCENE: the internal resolution). enum in renderer.m/metal.m: 0 none, 1 out, 2 scene.
static float g_rs[3][2] = {{1, 1}, {1, 1}, {1, 1}};
static void g_rs_init_from_env(void) {
    static int once;
    if (once++) return;
    // So textures created before the first present already see LARECOMP_SCALE (up_fix needs pass_sx>1).
    const char *e = getenv("LARECOMP_SCALE");
    if (e && atof(e) > 0) {
        float s = (float)atof(e);
        g_rs[2][0] = g_rs[2][1] = s;
        LOG("[scale] prefill scene scale %.3f from LARECOMP_SCALE\n", s);
    }
}
void renderer_get_scale(float *sx, float *sy) { *sx = g_rs[1][0]; *sy = g_rs[1][1]; }
void renderer_set_scale(float sx, float sy) { g_rs[1][0] = sx; g_rs[1][1] = sy; }
void renderer_get_scene_scale(float *sx, float *sy) { *sx = g_rs[2][0]; *sy = g_rs[2][1]; }
void renderer_set_scene_scale(float sx, float sy) { g_rs[2][0] = sx; g_rs[2][1] = sy; }

// Which scale a texture takes (runtime/nvn/vulkan/textures.c tex_scale_group, same rules): the game's screen-sized
// targets (16:9 2D / 2D array, compressible render target or display flag) are RS_OUT at 1920x1080 and its halves; the
// rest are RS_SCENE (1600x900 and the game's dynamic sizes down to 1280x720, their fractions).
static uint8_t tex_scale_group(const NvnTexture *t) {
    static int on = -1;
    if (on < 0) on = getenv("LARECOMP_NO_SCALE") == NULL;
    g_rs_init_from_env();
    return (uint8_t)metal_scale_group(t->target, t->samples, t->flags, t->width, t->height, !on);
}

// First write this frame to a presented image while the output is reshaped: returns true once per frame.
bool renderer_texture_first_write(NvnTexture *t) {
    TexBackend *b = t ? (TexBackend *)t->backend : NULL;
    extern bool g_debug_frame;
    if (g_debug_frame && b && b->presented)
        LOG("[fw] tex %p %ux%u f%#x sx %.2f sy %.2f touched %llu now %llu\n", (void *)t, t->width, t->height, t->format,
            b->sx, b->sy, (unsigned long long)b->touched_frame, (unsigned long long)total_frames + 1);
    if (!b || !b->presented || (b->sx == b->sy) || b->touched_frame == total_frames + 1) return false;
    b->touched_frame = total_frames + 1;
    return true;
}

// A new level gets fresh render-target memory on the Switch (black); ours keep the previous level's pixels, which
// show wherever a level never draws (the phone booth's surroundings). Render targets are cleared at their first
// use after a level change (LARECOMP_KEEP_TARGETS=1 disables).
static uint32_t g_level_gen = 1;
static void level_change_check(void) {
    extern const char *game_level_name(void);
    static char last[64];
    const char *lv = game_level_name();
    if (strncmp(lv, last, sizeof last - 1) != 0) {
        strlcpy(last, lv, sizeof last);
        // only levels that never draw their surroundings: clearing everywhere also wipes targets other rooms
        // carry over (a house lost a band of its walls)
        if (!strncmp(lv, "TelephoneBox", 12) || getenv("LARECOMP_CLEAR_ALL_LEVELS")) g_level_gen++;
    }
}
// Scene render targets are cleared to transparent black at their first use in each frame (LARECOMP_NO_FRAME_CLEAR=1
// disables): pixels a frame never draws (inside pits, around generated rooms) otherwise keep older frames' content
// and smear (moving enemies over a pit left trails, the pit rim repeated downwards). Verified 2026-10-08 on
// rando/DevGen3 Tail Cave 07D: clean dark pit, no trails; overworld / dungeon rooms otherwise unchanged.
bool renderer_texture_frame_fresh(NvnTexture *t) {
    static int on = -1;
    if (on < 0) on = getenv("LARECOMP_NO_FRAME_CLEAR") == NULL;
    TexBackend *b = t ? (TexBackend *)t->backend : NULL;
    if (!on || !b || !b->scalable || b->frame_cleared == total_frames + 1) return false;
    b->frame_cleared = total_frames + 1;
    return true;
}

// Depth targets (incl. non-scalable material-ID D16): clear on first bind each frame so Equal tests never
// see Apple TBDR tile garbage. Separate from colour frame_fresh (which is scalable-only).
bool renderer_depth_frame_fresh(NvnTexture *t) {
    static int on = -1;
    if (on < 0) on = getenv("LARECOMP_NO_DEPTH_FRAME_CLEAR") == NULL;
    TexBackend *b = t ? (TexBackend *)t->backend : NULL;
    if (!on || !b || b->frame_cleared == total_frames + 1) return false;
    b->frame_cleared = total_frames + 1;
    return true;
}

bool renderer_texture_level_fresh(NvnTexture *t) {
    TexBackend *b = t ? (TexBackend *)t->backend : NULL;
    static int keep = -1;
    if (keep < 0) keep = getenv("LARECOMP_KEEP_TARGETS") != NULL;
    if (!b || keep || b->level_gen == g_level_gen) return false;
    if (!b->scalable) { b->level_gen = g_level_gen; return false; }  // scene buffers only: UI textures the game draws once
                                                                       // and reuses (rupee counter) must keep their contents
    bool fresh = b->level_gen != 0;  // first use ever: nothing stale to hide
    b->level_gen = g_level_gen;
    if (fresh && getenv("LARECOMP_LOG_LEVELCLEAR"))
        LOG("[levelclear] gen %u frame %llu tex %p %ux%u fmt %#x addr %llx\n", g_level_gen, (unsigned long long)total_frames, (void *)t,
            t->width, t->height, t->format, (unsigned long long)t->addr);
    return fresh;
}

void renderer_texture_mark_presented(NvnTexture *t) {
    TexBackend *b = t ? (TexBackend *)t->backend : NULL;
    if (b) b->presented = true;
}

bool renderer_texture_presented(NvnTexture *t) {
    TexBackend *b = t ? (TexBackend *)t->backend : NULL;
    return b && b->presented;
}

int renderer_texture_group(NvnTexture *t) {
    TexBackend *b = t ? (TexBackend *)t->backend : NULL;
    return b ? b->rs_group : 0;
}

void renderer_texture_scale(NvnTexture *t, float *sx, float *sy) {
    TexBackend *b = t ? (TexBackend *)t->backend : NULL;
    if (b && b->scalable) { *sx = b->sx; *sy = b->sy; }
    else { *sx = 1; *sy = 1; }
}

static MTLTextureType mtl_tex_type(uint32_t target, uint32_t samples) {
    switch (target) {
    case 0: return MTLTextureType1D;
    case 2: return MTLTextureType3D;
    case 3: return MTLTextureType1DArray;
    case 4: return MTLTextureType2DArray;
    case 5: return MTLTextureType2DMultisample;
    case 6: return MTLTextureType2DMultisampleArray;
    case 8: return MTLTextureTypeCube;
    case 9: return MTLTextureTypeCubeArray;
    default: return samples > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
    }
}

static void create_backend_texture(NvnTexture *t, TexBackend *b);
static void release_backend_texture(NvnTexture *t, TexBackend *b);
int g_tex_live;              // (stats: Metal textures alive and their size)
uint64_t g_tex_live_bytes;
void renderer_texture_gone(void *nvn_tex, void *mtl_tex);  // renderer.m

static void release_one_mtl_tex(__unsafe_unretained id<MTLTexture> mt) {
    if (!mt) return;
    renderer_texture_gone(NULL, (__bridge void *)mt);
    g_tex_live--;
    g_tex_live_bytes -= mt.allocatedSize;
    CFBridgingRelease((__bridge CFTypeRef)mt);
}

static void tier_pool_clear(TexBackend *b) {
    for (int i = 0; i < 3; i++) {
        if (b->tier_pool[i].tex) {
            release_one_mtl_tex(b->tier_pool[i].tex);
            b->tier_pool[i].tex = nil;
            b->tier_pool[i].sx = b->tier_pool[i].sy = 0;
        }
    }
}

static void metal_purge_tier_pools(void) {
    for (int i = 0; i < g_reg_n; i++) {
        TexBackend *b = g_reg[i] ? (TexBackend *)g_reg[i]->backend : NULL;
        if (b) tier_pool_clear(b);
    }
}

static void switch_scalable_tier(NvnTexture *t, TexBackend *b, float want_sx, float want_sy) {
    static int no_pool = -1;
    if (no_pool < 0) no_pool = getenv("LARECOMP_NO_RT_POOL") != NULL;
    if (no_pool) {
        release_backend_texture(t, b);
        create_backend_texture(t, b);
        return;
    }
    int hit = -1;
    for (int i = 0; i < 3; i++) {
        if (b->tier_pool[i].tex && fabsf(b->tier_pool[i].sx - want_sx) < 1e-4f && fabsf(b->tier_pool[i].sy - want_sy) < 1e-4f) {
            hit = i;
            break;
        }
    }
    __unsafe_unretained id<MTLTexture> old_tex = b->tex;
    float old_sx = b->sx, old_sy = b->sy;
    if (hit >= 0) {
        __unsafe_unretained id<MTLTexture> found = b->tier_pool[hit].tex;
        for (int i = hit; i > 0; i--) b->tier_pool[i] = b->tier_pool[i - 1];
        b->tier_pool[0].tex = old_tex;
        b->tier_pool[0].sx = old_sx;
        b->tier_pool[0].sy = old_sy;
        b->tex = found;
        b->sx = want_sx;
        b->sy = want_sy;
        b->frame_cleared = 0;
        b->touched_frame = 0;
        return;
    }
    if (b->tier_pool[2].tex) release_one_mtl_tex(b->tier_pool[2].tex);
    b->tier_pool[2] = b->tier_pool[1];
    b->tier_pool[1] = b->tier_pool[0];
    b->tier_pool[0].tex = old_tex;
    b->tier_pool[0].sx = old_sx;
    b->tier_pool[0].sy = old_sy;
    b->tex = nil;
    create_backend_texture(t, b);
    b->frame_cleared = 0;
    b->touched_frame = 0;
}

static TexBackend *tex_backend(NvnTexture *t) {
    if (t->backend) {
        TexBackend *b = (TexBackend *)t->backend;
        if (b->scalable && (b->sx != g_rs[b->rs_group][0] || b->sy != g_rs[b->rs_group][1])) {
            switch_scalable_tier(t, b, g_rs[b->rs_group][0], g_rs[b->rs_group][1]);
        }
        return b;
    }
    TexBackend *b = calloc(1, sizeof *b);
    b->rs_group = tex_scale_group(t);
    b->scalable = b->rs_group != 0;
    if (t->width == 1920 && t->height == 1080 && getenv("LARECOMP_LOG_SCALABLE"))
        LOG("[scale] 1920x1080 tex %p f%#x flags %#x target %u samples %u levels %u -> scalable %d (%s)\n", (void *)t, t->format,
            t->flags, t->target, t->samples, t->levels, b->scalable, t->label);
    create_backend_texture(t, b);
    t->backend = b;
    reg_add(t, b);
    return b;
}


static void create_backend_texture(NvnTexture *t, TexBackend *b) {
    MtlFormat mf = mtl_storage_format(t->format);
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = mtl_tex_type(t->target, t->samples);
    d.pixelFormat = renderer_depth16_is_native(t) ? MTLPixelFormatDepth16Unorm : mf.pf;
    b->sx = b->scalable ? g_rs[b->rs_group][0] : 1;
    b->sy = b->scalable ? g_rs[b->rs_group][1] : 1;
    uint32_t tw = t->width ? t->width : 1, th = t->height ? t->height : 1;
    if (b->scalable) {
        tw = (uint32_t)lroundf(tw * b->sx); th = (uint32_t)lroundf(th * b->sy);
        if (tw < 1) tw = 1;
        if (th < 1) th = 1;
    }
    d.width = tw;
    d.height = (t->target == 0 || t->target == 3) ? 1 : th;
    d.depth = t->target == 2 ? (t->depth ? t->depth : 1) : 1;
    if (t->target == 3) d.arrayLength = t->height ? t->height : 1;
    else if (t->target == 4 || t->target == 6) d.arrayLength = t->depth ? t->depth : 1;
    else if (t->target == 9) d.arrayLength = (t->depth ? t->depth : 6) / 6;
    d.mipmapLevelCount = t->levels ? t->levels : 1;
    if (b->scalable) {
        uint32_t m = 1, sz = tw > th ? tw : th;
        while (sz > 1) { sz >>= 1; m++; }
        if (d.mipmapLevelCount > m) d.mipmapLevelCount = m;
    }
    if (t->samples > 1) { d.sampleCount = t->samples; d.mipmapLevelCount = 1; }
    // ASTC (the BC1/BC3/BC5 fallback) cannot be a render target or a shader write target: a BC target on such a GPU
    // goes through a block-grid shadow (renderer.m). R8/RG8/RGBA8/RGBA16F keep every use.
    bool astc_fallback = !g_bc_native && bcf_target_is_astc(bcf_target(t->format));
    d.usage = astc_fallback ? MTLTextureUsageShaderRead
                            : (MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView | MTLTextureUsageRenderTarget |
                               MTLTextureUsageShaderWrite);
    d.storageMode = MTLStorageModePrivate;
    // Shaders sample depth through ordinary texture2d bindings (Maxwell has no separate depth type);
    // keep depth uncompressed so those reads see the stored values. LARECOMP_OPT_DEPTH=1 allows compression (A/B).
    // HDR color RTs stay GPU-optimized by default (disabling them dropped shrine fps ~35->5). Opt out with
    // LARECOMP_NO_OPT_HDR=1 (RGBA16F/RG11B10/…) or LARECOMP_NO_OPT_COLOR_ALL=1 for A/B on TBDR color blocks.
    if (renderer_format_is_depth(t->format)) {
        if (!getenv("LARECOMP_OPT_DEPTH")) d.allowGPUOptimizedContents = NO;
    } else if (getenv("LARECOMP_NO_OPT_COLOR_ALL") ||
               (getenv("LARECOMP_NO_OPT_HDR") &&
                (t->format == 0x29 || t->format == 0x3f || t->format == 0x2e || t->format == 0x2a ||
                 t->format == 0x2b || t->format == 0x2c))) {
        d.allowGPUOptimizedContents = NO;
    } else if (getenv("LARECOMP_NO_OPT_RGBA8") &&
               (t->format == 0x25 || t->format == 0x3d || t->format == 0x38 || t->format == 0x37) &&
               t->width >= 640 && t->height >= 360) {
        // Opt-out for TBDR lossless compression on scene/display RGBA8 (default ON since duplicate MRT fix resolved
        // the 32x32 black tiles). Set LARECOMP_NO_OPT_RGBA8=1 to revert for A/B.
        d.allowGPUOptimizedContents = NO;
        static int once;
        if (!once++) LOG("[metal] NO_OPT RGBA8 scene/display RTs (LARECOMP_NO_OPT_RGBA8=1)\n");
    }
    if (mf.force_alpha_one)
        d.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen,
                                                  MTLTextureSwizzleBlue, MTLTextureSwizzleOne);
    else if (!g_bc_native && bcf_target(t->format) == BCF_ASTC_LA)
        d.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleAlpha,  // BC5 (R,G) in (L,A)
                                                  MTLTextureSwizzleZero, MTLTextureSwizzleOne);
    id<MTLTexture> tex = [dev newTextureWithDescriptor:d];
    if (!tex) {
        LOG("[metal] texture creation failed: fmt %#x %ux%ux%u target %u\n", t->format, t->width, t->height, t->depth,
            t->target);
        d.pixelFormat = MTLPixelFormatRGBA8Unorm;
        tex = [dev newTextureWithDescriptor:d];
    }
    tex.label = [NSString stringWithFormat:@"%s fmt%#x", t->label[0] ? t->label : "tex", t->format];
    b->tex = tex;
    CFBridgingRetain(tex);
    g_tex_live++;
    g_tex_live_bytes += tex.allocatedSize;
}

static void release_backend_texture(NvnTexture *t, TexBackend *b) {  // (also drops the renderer's views of it)
    tier_pool_clear(b);
    if (b->tex) {
        release_one_mtl_tex(b->tex);
        b->tex = nil;
    }
    (void)t;
}

void backend_texture_destroyed(NvnTexture *t) {
    TexBackend *b = t->backend;
    renderer_texture_gone(t, NULL);  // its snapshot copy
    if (b) { reg_remove(b); release_backend_texture(t, b); free(b); }
    t->backend = NULL;
}

static uint64_t g_frame_counter;  // presents so far (texture change detection runs once per frame)
static uint64_t full_hash_budget, full_hash_budget_frame;

static uint64_t hash_full(const uint8_t *p, uint64_t n) {
    uint64_t h0 = 0x9E3779B97F4A7C15ull ^ n;
    uint64_t h1 = 0xBF58476D1CE4E5B9ull ^ (n << 1);
    uint64_t h2 = 0x94D049BB133111EBull ^ (n >> 1);
    uint64_t h3 = 0xD6E8FEB86659FD93ull ^ n;
    uint64_t i = 0;
    for (; i + 32 <= n; i += 32) {
        uint64_t v0, v1, v2, v3;
        memcpy(&v0, p + i, 8);
        memcpy(&v1, p + i + 8, 8);
        memcpy(&v2, p + i + 16, 8);
        memcpy(&v3, p + i + 24, 8);
        h0 = (h0 ^ v0) * 0x100000001B3ull;
        h1 = (h1 ^ v1) * 0x100000001B3ull;
        h2 = (h2 ^ v2) * 0x100000001B3ull;
        h3 = (h3 ^ v3) * 0x100000001B3ull;
    }
    uint64_t h = (h0 ^ (h1 >> 17) ^ (h2 << 13) ^ (h3 >> 29));
    for (; i + 8 <= n; i += 8) {
        uint64_t v;
        memcpy(&v, p + i, 8);
        h = (h ^ v) * 0x100000001B3ull;
        h ^= h >> 29;
    }
    for (; i < n; i++) h = (h ^ p[i]) * 0x100000001B3ull;
    return h ^ (h >> 33);
}

static uint64_t fnv_sample(const uint8_t *p, uint64_t n) {
    // cheap change detector: hash a strided 64-bit sample of the data (up to 256 x 8B = 2 KB sampled)
    uint64_t h = 1469598103934665603ull ^ n;
    if (n < 8) {
        for (uint64_t i = 0; i < n; i++) { h ^= p[i]; h *= 1099511628211ull; }
        return h;
    }
    uint64_t step = n > 2048 ? ((n / 256) & ~7ull) : 8;
    if (step < 8) step = 8;
    for (uint64_t i = 0; i + 8 <= n; i += step) {
        uint64_t v;
        memcpy(&v, p + i, 8);
        h = (h ^ v) * 1099511628211ull;
    }
    return h ^ (h >> 29);
}

// Persistent 64 MB shared staging ring + batched upload command buffer:
// deswizzles directly into GPU-visible shared ring memory (zero per-mip malloc / newBufferWithBytes:)
// and batches all texture uploads of a submission into a single command buffer committed right before
// renderer_submit()'s render command buffer (preserving Metal queue order without breaking render passes).
#define UPLOAD_RING_SIZE (64u << 20)
static id<MTLBuffer> g_up_ring;
static uint8_t *g_up_ring_ptr;
static uint64_t g_up_ring_off;
static id<MTLCommandBuffer> g_up_cb;
static id<MTLBlitCommandEncoder> g_up_blit;
static uint8_t *g_up_scratch;
static size_t g_up_scratch_cap;

static uint8_t *up_scratch_get(size_t sz) {
    if (sz > g_up_scratch_cap) {
        size_t ncap = g_up_scratch_cap ? g_up_scratch_cap : (1u << 20);
        while (ncap < sz) ncap <<= 1;
        g_up_scratch = realloc(g_up_scratch, ncap);
        g_up_scratch_cap = ncap;
    }
    return g_up_scratch;
}

static id<MTLBuffer> up_ring_alloc(uint64_t sz, uint64_t *out_off, uint8_t **out_ptr) {
    uint64_t aligned = (g_up_ring_off + 255ull) & ~255ull;
    if (!g_up_ring || aligned + sz > g_up_ring.length) {
        uint64_t cap = sz > UPLOAD_RING_SIZE ? ((sz + 4095ull) & ~4095ull) : UPLOAD_RING_SIZE;
        g_up_ring = [dev newBufferWithLength:(NSUInteger)cap options:MTLResourceStorageModeShared];
        g_up_ring_ptr = (uint8_t *)g_up_ring.contents;
        aligned = 0;
    }
    g_up_ring_off = aligned + sz;
    *out_off = aligned;
    *out_ptr = g_up_ring_ptr + aligned;
    return g_up_ring;
}

void renderer_note_gpu_interval(double t0, double t1);

id<MTLCommandBuffer> renderer_flush_uploads(void) {
    if (g_up_blit) { [g_up_blit endEncoding]; g_up_blit = nil; }
    id<MTLCommandBuffer> u = g_up_cb;
    g_up_cb = nil;
    if (u) {
        [u addCompletedHandler:^(id<MTLCommandBuffer> done) { renderer_note_gpu_interval(done.GPUStartTime, done.GPUEndTime); }];
        [u commit];
    }
    return u;
}

// Upload all levels/layers from block-linear guest memory.
static void upload_texture(NvnTexture *t, TexBackend *b, id<MTLBlitCommandEncoder> blit) {
    if (!t->addr || t->target == 10) return;
    if (b->uploaded && b->checked_frame == g_frame_counter) return;  // (fast exits before any layout math)
    static uint64_t check_mask = 0;
    static int cm_init;
    if (!cm_init) { cm_init = 1; const char *e = getenv("LARECOMP_TEX_CHECK_MASK"); check_mask = e ? strtoull(e, NULL, 0) : 31ull; }
    // Textures that have never changed since upload (almost all: loaded from files) are re-checked every 32nd
    // frame, staggered per texture; ones seen changing (glyph caches, video...) every frame.
    if (b->uploaded && !b->dynamic && ((g_frame_counter + ((uintptr_t)b >> 6)) & check_mask)) return;
    const FormatInfo *fi = t->layout.fmt;
    MtlFormat mf = mtl_storage_format(t->format);
    uint64_t total = tegra_total_size(&t->layout);
    b->checked_frame = g_frame_counter;
    // linear textures are the CPU-written kind (the font glyph cache, 1024x2048 R8, video): checked in full every
    // frame from the start - a strided sample missed newly rasterized glyphs, so characters of new text popped in
    // seconds later (user 2026-10-08: file select "P ease se e t a i e.")
    if (t->flags & 0x10) b->dynamic = true;
    if (full_hash_budget_frame != g_frame_counter) { full_hash_budget_frame = g_frame_counter; full_hash_budget = 4 << 20; }
    const uint8_t *mem = (const uint8_t *)(uintptr_t)t->addr;
    static int always_full = -1;
    if (always_full < 0) always_full = getenv("LARECOMP_TEX_FULLHASH") ? 1 : 0;
    bool full = b->dynamic || !b->uploaded || always_full;
    if (!full && g_frame_counter - b->full_frame >= 120 && full_hash_budget >= total) { full = true; full_hash_budget -= total; }
    if (!b->tp) b->tp = texpatch_identify(t) + 1;  // (button prompts / Hero Mode icon: re-uploaded when their look changes)
    bool restyle = b->tp > 0 && b->uploaded && b->tp_gen != texpatch_generation();
    if (!full && !restyle) {
        uint64_t sh = fnv_sample(mem, total);
        if (sh == b->sample_hash) return;
    }
    uint64_t h = hash_full(mem, total);
    b->full_frame = g_frame_counter;
    b->sample_hash = fnv_sample(mem, total);
    if (b->uploaded && h == b->data_hash && !restyle) return;
    if (b->uploaded && h != b->data_hash) b->dynamic = true;
    if (b->tp > 0) b->tp_gen = texpatch_generation();
    b->data_hash = h;
    b->uploaded = true;
    // Callers without an encoder share one batched upload command buffer committed before renderer_submit()'s CB.
    static int no_batch = -1;
    if (no_batch < 0) no_batch = getenv("LARECOMP_NO_UPLOAD_BATCH") != NULL;
    id<MTLCommandBuffer> own_cb = nil;
    if (!blit) {
        if (no_batch) {
            own_cb = [queue commandBuffer];
            blit = [own_cb blitCommandEncoder];
        } else {
            if (!g_up_cb) g_up_cb = [queue commandBuffer];
            if (!g_up_blit) g_up_blit = [g_up_cb blitCommandEncoder];
            blit = g_up_blit;
        }
    }
    uint32_t layers = t->layout.layers ? t->layout.layers : 1;
    uint64_t layer_size = tegra_layer_size(&t->layout);
    bool linear = (t->flags & 0x10) != 0 || (t->flags & 0x40) != 0;
    bool need_rgb = mf.expand_rgb && fi->bpb == 3;
    bool need_16 = mf.expand16 != 0;
    BcfTarget bt = !g_bc_native ? bcf_target(t->format) : BCF_NONE;
    bool direct_to_ring = !need_rgb && !need_16 && bt == BCF_NONE;
    extern uint64_t nvn_linear_rt_pitch(uint64_t row_bytes);
    for (uint32_t layer = 0; layer < layers; layer++) {
        for (uint32_t lv = 0; lv < t->layout.levels; lv++) {
            LevelLayout l = tegra_level(&t->layout, lv);
            uint32_t row = l.wb * fi->bpb;
            uint64_t sz = (uint64_t)row * l.hb * l.d;
            uint64_t ring_off = 0;
            uint8_t *ring_dst = NULL;
            id<MTLBuffer> staging = nil;
            uint8_t *lin = NULL;
            if (direct_to_ring) {
                staging = up_ring_alloc(sz ? sz : 16, &ring_off, &ring_dst);
                lin = ring_dst;
            } else {
                lin = up_scratch_get((size_t)(sz ? sz : 16));
            }
            const uint8_t *src = (const uint8_t *)(uintptr_t)t->addr + layer * layer_size + l.offset;
            if (linear) {
                // 0x10: rows t->stride apart; 0x40 (BOTW's CPU-filled height tiles): packed at their width, as the
                // Vulkan upload reads them (runtime/nvn/vulkan/textures.c LIN_STRIDE) - nvn_linear_rt_pitch rounds up
                // to the render-target alignment and would shift every row (striped/blocky tiles).
                uint64_t src_pitch = (t->flags & 0x10) ? t->stride
                                   : (t->flags & 0x40) ? (uint64_t)l.wb * fi->bpb
                                   : nvn_linear_rt_pitch((uint64_t)l.wb * fi->bpb);
                if (src_pitch == row) memcpy(lin, src, sz);
                else for (uint32_t y = 0; y < l.hb; y++) memcpy(lin + (uint64_t)y * row, src + (uint64_t)y * src_pitch, row);
            } else {
                tegra_deswizzle(src, lin, l.wb, l.hb, l.d, fi->bpb, l.block_height_log2, l.block_depth_log2);
            }
            if (b->tp > 0 && layer == 0) texpatch_apply(b->tp - 1, lv, lin, l.w, l.h, row);
            uint32_t out_row = row;
            uint64_t out_slice = (uint64_t)out_row * l.hb;
            uint64_t out_sz = out_slice * l.d;
            static int bc5log;  // LARECOMP_LOG_BC5: endpoint bytes of BC5 (0x4B/0x4C) textures (unorm ~128 vs snorm ~0)
            if ((t->format == 0x4B || t->format == 0x4C) && lv == 0 && bc5log < 12 && getenv("LARECOMP_LOG_BC5")) {
                bc5log++;
                int hist[4] = {0};
                for (uint64_t i = 0; i + 16 <= sz; i += 16) { hist[lin[i] >> 6]++; hist[lin[i + 8] >> 6]++; }
                LOG("[bc5] fmt %#x %ux%u endpoint0 quartiles (0-63,64-127,128-191,192-255): %d %d %d %d\n", t->format, l.w, l.h,
                    hist[0], hist[1], hist[2], hist[3]);
            }
            if (!direct_to_ring) {
                if (need_rgb) {  // RGB8 -> RGBA8 directly into upload ring
                    uint64_t n = (uint64_t)l.wb * l.hb * l.d;
                    out_row = l.wb * 4;
                    out_slice = (uint64_t)out_row * l.hb;
                    out_sz = out_slice * l.d;
                    staging = up_ring_alloc(out_sz ? out_sz : 16, &ring_off, &ring_dst);
                    for (uint64_t i = 0; i < n; i++) {
                        ring_dst[i * 4] = lin[i * 3]; ring_dst[i * 4 + 1] = lin[i * 3 + 1];
                        ring_dst[i * 4 + 2] = lin[i * 3 + 2]; ring_dst[i * 4 + 3] = 255;
                    }
                } else if (need_16) {  // 16-bit packed texels -> RGBA8 directly into upload ring
                    uint64_t n = (uint64_t)l.wb * l.hb * l.d;
                    out_row = l.wb * 4;
                    out_slice = (uint64_t)out_row * l.hb;
                    out_sz = out_slice * l.d;
                    staging = up_ring_alloc(out_sz ? out_sz : 16, &ring_off, &ring_dst);
                    const uint16_t *s16 = (const uint16_t *)lin;
                    for (uint64_t i = 0; i < n; i++) metal_unpack16(mf.expand16, s16[i], ring_dst + i * 4);
                } else if (bt != BCF_NONE) {  // BC fallback -> decode directly into upload ring
                    static int bc_log;
                    uint32_t bpp = bcf_target_bpp(bt);
                    bool astc = bcf_target_is_astc(bt);
                    out_row = astc ? (uint64_t)l.wb * 16 : (uint64_t)l.wb * 4 * bpp;
                    out_slice = astc ? (uint64_t)out_row * l.hb : (uint64_t)out_row * l.hb * 4;
                    out_sz = out_slice * l.d;
                    staging = up_ring_alloc(out_sz ? out_sz : 16, &ring_off, &ring_dst);
                    for (uint32_t z = 0; z < l.d; z++)
                        bcf_decode(t->format, bt, lin + (uint64_t)z * l.wb * l.hb * fi->bpb, l.wb, l.hb,
                                   ring_dst + (uint64_t)z * out_slice);
                    if (bc_log < 8 && getenv("LARECOMP_LOG_BC_FALLBACK")) {
                        bc_log++;
                        LOG("[metal] BC fallback: %ux%ux%u fmt %#x -> %s (%u bytes a row, level %u)\n", l.w, l.h, l.d,
                            t->format, astc ? (bt == BCF_ASTC_LA ? "ASTC 4x4 LA" : "ASTC 4x4") : "decoded texels",
                            (unsigned)out_row, lv);
                    }
                }
            }
            // the copy stays inside the texture's level: one allocated at the internal resolution (16:9, render
            // target sized - the save slots' screenshots on the title screen) can still be filled from the CPU, and its
            // full-size data overran the scaled texture (a GPU fault on Windows: runtime/nvn/vulkan/textures.c)
            NSUInteger lw = MAX(b->tex.width >> lv, 1), lh = MAX(b->tex.height >> lv, 1), ld = MAX(b->tex.depth >> lv, 1);
            MTLSize size = MTLSizeMake(MIN((NSUInteger)l.w, lw), MIN((NSUInteger)l.h, lh), MIN((NSUInteger)l.d, ld));
            NSUInteger slice = layer;
            [blit copyFromBuffer:staging sourceOffset:(NSUInteger)ring_off sourceBytesPerRow:out_row
                 sourceBytesPerImage:(NSUInteger)out_slice sourceSize:size toTexture:b->tex
                    destinationSlice:slice destinationLevel:lv destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
    }
    if (own_cb) { [blit endEncoding]; [own_cb commit]; }
}

void renderer_promote_rt_scale(NvnTexture *t) {
    if (!t) return;
    TexBackend *b = tex_backend(t);
    if (b->scalable) return;
    static int on = -1;
    if (on < 0) on = getenv("LARECOMP_NO_SCALE") == NULL;
    g_rs_init_from_env();
    uint8_t grp = (uint8_t)metal_scale_group(t->target, t->samples, t->flags | 8, t->width, t->height, !on);
    if (!grp) return;
    b->rs_group = grp;
    b->scalable = true;
    if (b->sx != g_rs[grp][0] || b->sy != g_rs[grp][1]) {
        release_backend_texture(t, b);
        create_backend_texture(t, b);
        b->uploaded = false;
        static int log_prom = -1;
        if (log_prom < 0) log_prom = getenv("LARECOMP_LOG_SCALE") != NULL;
        static int nprom;
        if (log_prom && nprom++ < 16)
            LOG("[scale] promote fl=%#x %ux%u f%#x -> grp=%u %.3fx%.3f\n",
                t->flags, t->width, t->height, t->format, grp, b->sx, b->sy);
    }
}

id<MTLTexture> renderer_texture(NvnTexture *t, id<MTLBlitCommandEncoder> blit, bool for_render) {
    if (for_render) renderer_promote_rt_scale(t);
    TexBackend *b = tex_backend(t);
    if (for_render) b->gpu_owned = true;
    else if (!b->gpu_owned) upload_texture(t, b, blit);
    return b->tex;
}

void renderer_mark_gpu_owned(NvnTexture *t) { tex_backend(t)->gpu_owned = true; }
bool renderer_is_gpu_owned(NvnTexture *t) { return tex_backend(t)->gpu_owned; }

// A linear render target whose Metal texels are the guest's bytes exactly (no RGB expansion, same bytes per texel):
// what renderer.m's write-back may copy straight to guest memory.
bool renderer_format_guest_copy(uint32_t f, uint32_t bpb) {
    MtlFormat m = mtl_format(f);
    if (m.expand_rgb || m.expand16 || m.pf == MTLPixelFormatInvalid) return false;
    uint32_t mbpp;
    switch (m.pf) {
    case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Snorm: case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint: mbpp = 1; break;
    case MTLPixelFormatR16Float: case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Snorm: case MTLPixelFormatR16Uint:
    case MTLPixelFormatR16Sint: case MTLPixelFormatRG8Unorm: case MTLPixelFormatRG8Snorm: case MTLPixelFormatRG8Uint:
    case MTLPixelFormatRG8Sint: mbpp = 2; break;
    case MTLPixelFormatR32Float: case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: case MTLPixelFormatRG16Float:
    case MTLPixelFormatRG16Unorm: case MTLPixelFormatRG16Snorm: case MTLPixelFormatRG16Uint: case MTLPixelFormatRG16Sint:
    case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatRGBA8Snorm:
    case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGBA8Sint: mbpp = 4; break;
    case MTLPixelFormatRG32Float: case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRGBA16Snorm: case MTLPixelFormatRGBA16Uint:
    case MTLPixelFormatRGBA16Sint: mbpp = 8; break;
    case MTLPixelFormatRGBA32Float: case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: mbpp = 16; break;
    default: return false;
    }
    return mbpp == bpb;
}

void backend_pool_written(uint64_t addr, uint64_t size) { (void)addr; (void)size; }

// Host-produced texel data (decoded video): upload straight into the Metal texture. From a game thread with the
// render queue on, the copy is queued instead (the render thread does the upload in order with the lists).
void renderer_upload_rgba(NvnTexture *t, const void *rgba, uint32_t w, uint32_t h, uint32_t stride) {
    if (rq_on() && !rq_current_item()) {
        size_t bytes = (size_t)stride * h;
        void *copy = malloc(bytes ? bytes : 1);
        if (!copy) return;
        memcpy(copy, rgba, bytes);
        rq_upload(t, RQ_UPLOAD_RGBA, copy, w, h, stride, 0);
        return;
    }
    TexBackend *b = tex_backend(t);
    b->gpu_owned = true;
    @autoreleasepool {
        id<MTLBuffer> staging = [dev newBufferWithBytes:rgba length:(NSUInteger)stride * h options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:stride sourceBytesPerImage:(NSUInteger)stride * h
                  sourceSize:MTLSizeMake(MIN(w, b->tex.width), MIN(h, b->tex.height), 1) toTexture:b->tex
            destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        [cb commit];
    }
}

// ================================================================== init / window
static id<MTLSamplerState> present_sampler_nearest;
static const char *present_src =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct V { float4 pos [[position]]; float2 uv; };\n"
    "vertex V vs(uint vid [[vertex_id]], constant float4 *pv [[buffer(0)]]) {\n"
    "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
    "  V o; o.pos = float4(p * 2.0 - 1.0, 0, 1);\n"
    "  float2 uv = float2(p.x, pv[0].x > 0.5 ? p.y : 1.0 - p.y); o.uv = pv[1].xy + uv * pv[1].zw; return o; }\n"
    "fragment float4 fs(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
    "  return float4(t.sample(s, in.uv).rgb, 1.0); }\n"
    "fragment float4 present_fs(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]],\n"
    "                           constant float4 *pf [[buffer(0)]]) {\n"
    "  float3 rgb;\n"
    "  if (pf[0].y > 0.5) {\n"
    "    float2 size = pf[0].zw, inv = 1.0 / size;\n"
    "    float2 p = in.uv * size - 0.5, c = floor(p), f = p - c;\n"
    "    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));\n"
    "    float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);\n"
    "    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));\n"
    "    float2 w3 = f * f * (-0.5 + 0.5 * f);\n"
    "    float2 w12 = w1 + w2;\n"
    "    float2 a = (c - 0.5) * inv, m = (c + 0.5 + w2 / w12) * inv, b = (c + 2.5) * inv;\n"
    "    auto rd = [&](float x, float y) { return t.sample(s, float2(x, y), level(0.0)).rgb; };\n"
    "    float3 r = (rd(a.x, a.y) * w0.x + rd(m.x, a.y) * w12.x + rd(b.x, a.y) * w3.x) * w0.y\n"
    "             + (rd(a.x, m.y) * w0.x + rd(m.x, m.y) * w12.x + rd(b.x, m.y) * w3.x) * w12.y\n"
    "             + (rd(a.x, b.y) * w0.x + rd(m.x, b.y) * w12.x + rd(b.x, b.y) * w3.x) * w3.y;\n"
    "    float2 hi = size - 1.0;\n"
    "    float2 c0 = (clamp(c, float2(0.0), hi) + 0.5) * inv;\n"
    "    float2 c1 = (clamp(c + 1.0, float2(0.0), hi) + 0.5) * inv;\n"
    "    float3 t00 = rd(c0.x, c0.y), t10 = rd(c1.x, c0.y), t01 = rd(c0.x, c1.y), t11 = rd(c1.x, c1.y);\n"
    "    rgb = clamp(r, min(min(t00, t10), min(t01, t11)), max(max(t00, t10), max(t01, t11)));\n"
    "  } else {\n"
    "    rgb = t.sample(s, in.uv).rgb;\n"
    "  }\n"
    "  if (pf[1].w > 0.5) {\n"
    "    float l = dot(rgb, float3(0.2126, 0.7152, 0.0722));\n"
    "    float3 x = mix(float3(l), rgb, pf[1].x);\n"
    "    x = (x - 0.5) * pf[1].y + 0.5;\n"
    "    rgb = pow(clamp(x, 0.0, 1.0), float3(pf[1].z));\n"
    "  }\n"
    "  return float4(rgb, 1.0);\n"
    "}\n";

void backend_init(void) {
    while (!atomic_load(&ui_ready)) usleep(1000);
    if (getenv("LARECOMP_PURGE_TEST")) {  // (the low-memory path, tested from a launcher run)
        extern void renderer_purge_caches(void);
        renderer_purge_caches();
    }
    queue = [dev newCommandQueue];
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@(present_src) options:nil error:&err];
    if (!lib) FATAL("present shader: %s\n", err.localizedDescription.UTF8String);
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"present_fs"];
    pd.colorAttachments[0].pixelFormat = layer.pixelFormat;
    present_pipe = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    present_sampler = [dev newSamplerStateWithDescriptor:sd];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
    present_sampler_nearest = [dev newSamplerStateWithDescriptor:sd];
    // Wrap the guest heap: memory pools live there, and GPU addresses are guest addresses.
    g_guest_buffer_base = HEAP_BASE;
    if ((uint64_t)dev.maxBufferLength < HEAP_MAX)
        LOG("[metal] WARNING: the guest heap (%llu MB) is larger than the device's maxBufferLength (%llu MB); the single "
            "no-copy buffer cannot hold it (guest addresses are shader buffer offsets)\n",
            (unsigned long long)(HEAP_MAX >> 20), (unsigned long long)((uint64_t)dev.maxBufferLength >> 20));
    g_guest_buffer = [dev newBufferWithBytesNoCopy:(void *)HEAP_BASE length:HEAP_MAX
                                           options:MTLResourceStorageModeShared deallocator:nil];
    if (!g_guest_buffer) FATAL("cannot wrap guest heap in a Metal buffer (%llu MB; device max %llu MB)\n",
                               (unsigned long long)(HEAP_MAX >> 20), (unsigned long long)((uint64_t)dev.maxBufferLength >> 20));
    renderer_init(dev);
    if (getenv("LARECOMP_ASPECT_TEST")) {  // experiment: widen the game's 16:9 aspect constant
        float *k = (float *)(uintptr_t)0x70016afba4ull;
        mprotect((void *)((uintptr_t)k & ~0x3fffull), 0x4000, PROT_READ | PROT_WRITE);
        LOG("[aspect] constant %f -> %f\n", *k, (float)atof(getenv("LARECOMP_ASPECT_TEST")));
        *k = (float)atof(getenv("LARECOMP_ASPECT_TEST"));
    }
    LOG("[metal] %s, heap buffer %llu MB\n", dev.name.UTF8String, (uint64_t)HEAP_MAX >> 20);
}

id<MTLCommandQueue> renderer_queue(void) { return queue; }

// ---- in-place reboot (runtime/main.c teardown; main thread, guest threads stopped)
static NvnTexture *g_last_presented;
// Every game texture goes (the NvnTexture structs themselves are leaked: guest memory pointed at them), the
// renderer drops what is keyed by guest addresses / objects, and the heap wrapper is let go: guest memory is
// about to be replaced (backend_guest_memory_reset wraps the new pages).
void backend_reset(void) {
    if (!queue) return;  // the game never initialised NVN
    extern void renderer_reset(void);
    extern void renderer_flush(void);
    (void)renderer_flush_uploads();
    renderer_flush();  // (everything submitted has completed)
    int n = g_reg_n;
    while (g_reg_n > 0) backend_texture_destroyed(g_reg[g_reg_n - 1]);
    renderer_reset();
    g_last_presented = NULL;
    g_guest_buffer = nil;
    LOG("[metal] reboot: %d textures released (%d left alive, %.0f MB)\n", n, g_tex_live, g_tex_live_bytes / 1048576.0);
}

void backend_guest_memory_reset(void) {
    if (!queue) return;
    g_guest_buffer = [dev newBufferWithBytesNoCopy:(void *)HEAP_BASE length:HEAP_MAX
                                           options:MTLResourceStorageModeShared deallocator:nil];
    if (!g_guest_buffer) FATAL("cannot wrap guest heap in a Metal buffer\n");
}

// The window goes black while the game is down (instead of holding its last frame).
void backend_clear_window(void) {
    if (!layer || !dev) return;
    @autoreleasepool {
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable) return;
        id<MTLCommandQueue> q = queue ? queue : [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = drawable.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
        static int use_deadline = -1;
        if (use_deadline < 0) use_deadline = getenv("LARECOMP_NO_PRESENT_DEADLINE") == NULL;
        extern int framepace_target(void);
        if (use_deadline && framepace_target() >= 60)
            [cb presentDrawable:drawable atTime:CACurrentMediaTime() + 1.0 / 60.0];
        else
            [cb presentDrawable:drawable];
        [cb commit];
        [cb waitUntilCompleted];
    }
}

// ================================================================== screenshots
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

void renderer_save_texture(id<MTLTexture> tex, const char *path);
bool renderer_scene_upscaled(void);  // (renderer.m: this frame's composite already ran the scene scaler)
void renderer_set_display_ratio(float r);
void renderer_note_gpu_interval(double t0, double t1);

// Scanout shows the bytes the game wrote: sample sRGB textures through a non-sRGB view so the
// present/screenshot shaders pass them through instead of decoding to linear.
static id<MTLTexture> raw_view(id<MTLTexture> t) {
    MTLPixelFormat pf = t.pixelFormat;
    MTLPixelFormat raw = pf == MTLPixelFormatRGBA8Unorm_sRGB ? MTLPixelFormatRGBA8Unorm
                       : pf == MTLPixelFormatBGRA8Unorm_sRGB ? MTLPixelFormatBGRA8Unorm : pf;
    if (raw == pf) return t;
    id<MTLTexture> v = [t newTextureViewWithPixelFormat:raw];
    return v ? v : t;
}

static void save_png(id<MTLTexture> tex, const char *path) { renderer_save_texture(tex, path); }

// MetalFX spatial upscaling (Video tab "Upscaler" = MetalFX). metalfx_upscale() decides (and sets up the scaler for
// this input / output size); metalfx_encode() runs it and returns the upscaled image.
static id<MTLFXSpatialScaler> g_fx;
static id<MTLTexture> g_fx_out;
static NSUInteger g_fx_iw, g_fx_ih, g_fx_ow, g_fx_oh;
static MTLPixelFormat g_fx_fmt;
static id<MTLTexture> metalfx_upscale(id<MTLCommandBuffer> cb, id<MTLTexture> in, double ow_d, double oh_d) {
    (void)cb;
    if (g_settings.upscaler != UPSCALE_METALFX) return nil;
    static int supported = -1;
    if (supported < 0) {
        supported = [MTLFXSpatialScalerDescriptor supportsDevice:dev] ? 1 : 0;
        if (!supported || getenv("LARECOMP_LOG_METALFX") || getenv("LARECOMP_LOG_SCENE_OUT"))
            LOG("[metalfx] spatial scaler %s\n", supported ? "available" : "not supported on this GPU");
    }
    if (!supported) return nil;
    NSUInteger ow = (NSUInteger)lround(ow_d), oh = (NSUInteger)lround(oh_d);
    if (ow <= in.width + 1 && oh <= in.height + 1) return nil;  // not an upscale: plain sampling is right
    if (ow > 16384) ow = 16384;
    if (oh > 16384) oh = 16384;
    if (!g_fx || g_fx_iw != in.width || g_fx_ih != in.height || g_fx_ow != ow || g_fx_oh != oh || g_fx_fmt != in.pixelFormat) {
        MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
        d.inputWidth = in.width; d.inputHeight = in.height;
        d.outputWidth = ow; d.outputHeight = oh;
        d.colorTextureFormat = in.pixelFormat;
        d.outputTextureFormat = in.pixelFormat;
        d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;  // (gamma-encoded 8-bit image)
        g_fx = [d newSpatialScalerWithDevice:dev];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:in.pixelFormat width:ow height:oh mipmapped:NO];
        td.usage = g_fx ? g_fx.outputTextureUsage | MTLTextureUsageShaderRead : MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        g_fx_out = [dev newTextureWithDescriptor:td];
        g_fx_iw = in.width; g_fx_ih = in.height; g_fx_ow = ow; g_fx_oh = oh; g_fx_fmt = in.pixelFormat;
        if (!g_fx || getenv("LARECOMP_LOG_METALFX") || getenv("LARECOMP_LOG_SCENE_OUT"))
            LOG("[metalfx] %lux%lu -> %lux%lu (%s)\n", (unsigned long)in.width, (unsigned long)in.height, (unsigned long)ow,
                (unsigned long)oh, g_fx ? "ok" : "FAILED");
    }
    return g_fx && g_fx_out ? g_fx_out : nil;
}
// SMAA 1x (Video tab "Anti-aliasing"; third_party/smaa, MIT; as runtime/nvn/vulkan/shaders.c / exec.c): luma edges ->
// blending weights -> neighbourhood blending, at the game image's size, before the present / MetalFX.
// RT metrics are passed via buffer(0) rather than baked as literals so Dynamic resolution never recompiles SMAA.
static NSString *smaa_msl(void) {
    extern const char smaa_hlsl_src[];
    NSMutableString *s = [NSMutableString stringWithUTF8String:smaa_hlsl_src];
    struct { const char *from, *to; } fix[] = {
        {"inout float2 variable", "thread float2 &variable"},
        {"inout float4 variable", "thread float4 &variable"},
        {"SMAAMovc(cond.xy, variable.xy, value.xy);", "variable = select(variable, value, cond);"},
        {"SMAAMovc(cond.zw, variable.zw, value.zw);", ""},
        {"out float4 offset[3]", "thread float4 (&offset)[3]"},
        {"float4 offset[3]", "thread float4 (&offset)[3]"},
        {"thread thread float4 (&offset)[3]", "thread float4 (&offset)[3]"},
        {"out float2 pixcoord", "thread float2 &pixcoord"},
        {"out float4 offset)", "thread float4 &offset)"},
        {"out float2 e)", "thread float2 &e)"},
        {"inout float2 weights", "thread float2 &weights"},
        {"SMAADetectHorizontalCornerPattern(SMAATexturePass2D(edgesTex), weights.rg, coords.xyzy, d);",
         "{ float2 w_ = weights.rg; SMAADetectHorizontalCornerPattern(SMAATexturePass2D(edgesTex), w_, coords.xyzy, d); weights.rg = w_; }"},
        {"SMAADetectVerticalCornerPattern(SMAATexturePass2D(edgesTex), weights.ba, coords.xyxz, d);",
         "{ float2 w_ = weights.ba; SMAADetectVerticalCornerPattern(SMAATexturePass2D(edgesTex), w_, coords.xyxz, d); weights.ba = w_; }"},
        {"        discard;", "        return float2(0.0, 0.0);"},
    };
    for (size_t i = 0; i < sizeof fix / sizeof fix[0]; i++)
        [s replaceOccurrencesOfString:@(fix[i].from) withString:@(fix[i].to) options:0 range:NSMakeRange(0, s.length)];
    // Thread-scope metric propagation without changing SMAA function signatures:
    // replace SMAA_RT_METRICS inside helpers with a parameter or wrap SMAA in a struct holding rt_metrics!
    [s replaceOccurrencesOfString:@"SMAA_RT_METRICS" withString:@"smaa_rtm" options:0 range:NSMakeRange(0, s.length)];
    NSString *head =
        @"#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "#define SMAA_CUSTOM_SL\n"
        "#define SMAA_PRESET_HIGH\n"
        "constexpr sampler LinearSampler(filter::linear, address::clamp_to_edge);\n"
        "constexpr sampler PointSampler(filter::nearest, address::clamp_to_edge);\n"
        "#define SMAATexture2D(tex) texture2d<float> tex\n"
        "#define SMAATexturePass2D(tex) tex\n"
        "#define SMAASampleLevelZero(tex, coord) tex.sample(LinearSampler, coord, level(0.0))\n"
        "#define SMAASampleLevelZeroPoint(tex, coord) tex.sample(PointSampler, coord, level(0.0))\n"
        "#define SMAASampleLevelZeroOffset(tex, coord, offset) tex.sample(LinearSampler, coord, level(0.0), offset)\n"
        "#define SMAASample(tex, coord) tex.sample(LinearSampler, coord)\n"
        "#define SMAASamplePoint(tex, coord) tex.sample(PointSampler, coord)\n"
        "#define SMAASampleOffset(tex, coord, offset) tex.sample(LinearSampler, coord, offset)\n"
        "#define SMAA_FLATTEN\n"
        "#define SMAA_BRANCH\n"
        "#define lerp(a, b, t) mix(a, b, t)\n"
        "#define mad(a, b, c) fma(a, b, c)\n"
        "struct SmaaCtx { float4 smaa_rtm;\n";
    NSString *tail =
        @"};\n"
        "struct V { float4 pos [[position]]; };\n"
        "vertex V smaa_vs(uint vid [[vertex_id]]) {\n"
        "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
        "  V o; o.pos = float4(p * 2.0 - 1.0, 0, 1); return o; }\n"
        "fragment float4 smaa_edge(V in [[stage_in]], texture2d<float> t0 [[texture(0)]], constant float4 &rtm [[buffer(0)]]) {\n"
        "  SmaaCtx cx{rtm};\n"
        "  float2 uv = in.pos.xy * rtm.xy;\n"
        "  float4 off[3];\n"
        "  cx.SMAAEdgeDetectionVS(uv, off);\n"
        "  return float4(cx.SMAALumaEdgeDetectionPS(uv, off, t0), 0.0, 0.0); }\n"
        "fragment float4 smaa_weight(V in [[stage_in]], texture2d<float> t0 [[texture(0)]], texture2d<float> t1 [[texture(1)]],\n"
        "                            texture2d<float> t2 [[texture(2)]], constant float4 &rtm [[buffer(0)]]) {\n"
        "  SmaaCtx cx{rtm};\n"
        "  float2 uv = in.pos.xy * rtm.xy, pix;\n"
        "  float4 off[3];\n"
        "  cx.SMAABlendingWeightCalculationVS(uv, pix, off);\n"
        "  return cx.SMAABlendingWeightCalculationPS(uv, pix, off, t0, t1, t2, float4(0.0)); }\n"
        "fragment float4 smaa_blend(V in [[stage_in]], texture2d<float> t0 [[texture(0)]], texture2d<float> t1 [[texture(1)]],\n"
        "                           constant float4 &rtm [[buffer(0)]]) {\n"
        "  SmaaCtx cx{rtm};\n"
        "  float2 uv = in.pos.xy * rtm.xy;\n"
        "  float4 off;\n"
        "  cx.SMAANeighborhoodBlendingVS(uv, off);\n"
        "  return float4(cx.SMAANeighborhoodBlendingPS(uv, off, t0, t1).rgb, 1.0); }\n";
    return [NSString stringWithFormat:@"%@%@%@", head, s, tail];
}

static id<MTLTexture> smaa_target_pool(int kind, NSUInteger w, NSUInteger h, MTLPixelFormat f) {
    static id<MTLTexture> pool[3][3];  // [kind: edges/weights/out][tier 0..2]
    for (int i = 0; i < 3; i++) {
        id<MTLTexture> t = pool[kind][i];
        if (t && t.width == w && t.height == h && t.pixelFormat == f) {
            for (int k = i; k > 0; k--) pool[kind][k] = pool[kind][k - 1];
            pool[kind][0] = t;
            return t;
        }
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = [dev newTextureWithDescriptor:td];
    pool[kind][2] = pool[kind][1];
    pool[kind][1] = pool[kind][0];
    pool[kind][0] = t;
    return t;
}

static void smaa_pass(id<MTLCommandBuffer> cb, id<MTLRenderPipelineState> p, id<MTLTexture> dst, bool clear,
                      id<MTLTexture> t0, id<MTLTexture> t1, id<MTLTexture> t2, const float rtm[4]) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = clear ? MTLLoadActionClear : MTLLoadActionDontCare;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:p];
    [e setFragmentBytes:rtm length:16 atIndex:0];
    [e setFragmentTexture:t0 atIndex:0];
    if (t1) [e setFragmentTexture:t1 atIndex:1];
    if (t2) [e setFragmentTexture:t2 atIndex:2];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

static id<MTLTexture> smaa_encode(id<MTLCommandBuffer> cb, id<MTLTexture> in) {
    static bool failed;  // (shader / pipeline error: logged once, SMAA stays off)
    static MTLPixelFormat lf;
    static id<MTLLibrary> smaa_lib;
    static id<MTLRenderPipelineState> pe, pw, pb;
    static id<MTLTexture> area, search;
    if (failed) return in;
    if (!area) {  // the lookup textures (runtime/nvn/smaa_data.c), uploaded once
        extern const unsigned char *smaa_area_tex(void);
        extern const unsigned char *smaa_search_tex(void);
        MTLTextureDescriptor *ad = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm width:160 height:560 mipmapped:NO];
        area = [dev newTextureWithDescriptor:ad];
        [area replaceRegion:MTLRegionMake2D(0, 0, 160, 560) mipmapLevel:0 withBytes:smaa_area_tex() bytesPerRow:160 * 2];
        MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:64 height:16 mipmapped:NO];
        search = [dev newTextureWithDescriptor:sd];
        [search replaceRegion:MTLRegionMake2D(0, 0, 64, 16) mipmapLevel:0 withBytes:smaa_search_tex() bytesPerRow:64];
    }
    if (!smaa_lib) {
        NSError *err = nil;
        smaa_lib = [dev newLibraryWithSource:smaa_msl() options:nil error:&err];
        if (!smaa_lib) { LOG("[smaa] shader: %s\n", err.localizedDescription.UTF8String); failed = true; return in; }
    }
    if (!pe || lf != in.pixelFormat) {
        NSError *err = nil;
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [smaa_lib newFunctionWithName:@"smaa_vs"];
        if (!pe) {
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            pd.fragmentFunction = [smaa_lib newFunctionWithName:@"smaa_edge"];
            pe = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
            pd.fragmentFunction = [smaa_lib newFunctionWithName:@"smaa_weight"];
            pw = pe ? [dev newRenderPipelineStateWithDescriptor:pd error:&err] : nil;
        }
        pd.fragmentFunction = [smaa_lib newFunctionWithName:@"smaa_blend"];
        pd.colorAttachments[0].pixelFormat = in.pixelFormat;
        pb = pw ? [dev newRenderPipelineStateWithDescriptor:pd error:&err] : nil;
        if (!pb) { LOG("[smaa] pipeline: %s\n", err.localizedDescription.UTF8String); failed = true; return in; }
        lf = in.pixelFormat;
        LOG("[smaa] ready (%lux%lu)\n", (unsigned long)in.width, (unsigned long)in.height);
    }
    id<MTLTexture> edges = smaa_target_pool(0, in.width, in.height, MTLPixelFormatRGBA8Unorm);
    id<MTLTexture> weights = smaa_target_pool(1, in.width, in.height, MTLPixelFormatRGBA8Unorm);
    id<MTLTexture> out = smaa_target_pool(2, in.width, in.height, in.pixelFormat);
    float rtm[4] = {1.0f / (float)in.width, 1.0f / (float)in.height, (float)in.width, (float)in.height};
    smaa_pass(cb, pe, edges, true, in, nil, nil, rtm);
    smaa_pass(cb, pw, weights, true, edges, area, search, rtm);
    smaa_pass(cb, pb, out, false, in, weights, nil, rtm);
    return out;
}

// Single-pass FXAA 3.11 fast preset 12 (ported from runtime/nvn/vulkan/shaders.c fxaa.frag):
// ~3x lighter than SMAA's 3 passes, resolution-independent via buffer(0), with a 3-slot target pool.
static id<MTLTexture> fxaa_encode(id<MTLCommandBuffer> cb, id<MTLTexture> in) {
    static bool failed;
    if (failed || !in || !dev) return in;
    static id<MTLLibrary> fxaa_lib;
    static id<MTLRenderPipelineState> pipe;
    static MTLPixelFormat pipe_fmt;
    static id<MTLTexture> pool[3];
    if (!fxaa_lib) {
        NSString *src =
            @"#include <metal_stdlib>\n"
            "using namespace metal;\n"
            "constexpr sampler LinearSampler(filter::linear, address::clamp_to_edge);\n"
            "struct V { float4 pos [[position]]; };\n"
            "vertex V fxaa_vs(uint vid [[vertex_id]]) {\n"
            "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
            "  V o; o.pos = float4(p * 2.0 - 1.0, 0, 1); return o; }\n"
            "static inline half lu(half3 c) { return dot(c, half3(0.299h, 0.587h, 0.114h)); }\n"
            "static inline half3 at(texture2d<float> t0, float2 uv) { return half3(t0.sample(LinearSampler, uv, level(0.0)).rgb); }\n"
            "static inline half la(texture2d<float> t0, float2 uv) { return lu(at(t0, uv)); }\n"
            "constant float steps[5] = {1.0f, 1.5f, 2.0f, 4.0f, 12.0f};\n"
            "fragment float4 fxaa_fs(V in [[stage_in]], texture2d<float> t0 [[texture(0)]], constant float4 &metrics [[buffer(0)]]) {\n"
            "  float2 px = metrics.xy, uv = in.pos.xy * px;\n"
            "  half3 cM = at(t0, uv);\n"
            "  half lM = lu(cM), lN = la(t0, uv + float2(0.0f, -px.y)), lS = la(t0, uv + float2(0.0f, px.y));\n"
            "  half lE = la(t0, uv + float2(px.x, 0.0f)), lW = la(t0, uv + float2(-px.x, 0.0f));\n"
            "  half mx = max(lM, max(max(lN, lS), max(lE, lW))), mn = min(lM, min(min(lN, lS), min(lE, lW)));\n"
            "  half range = mx - mn;\n"
            "  if (range < max(0.0625h, mx * 0.125h)) return float4(float3(cM), 1.0f);\n"
            "  half lNW = la(t0, uv - px), lSE = la(t0, uv + px);\n"
            "  half lNE = la(t0, uv + float2(px.x, -px.y)), lSW = la(t0, uv + float2(-px.x, px.y));\n"
            "  half sub = (2.0h * (lN + lS + lE + lW) + lNW + lNE + lSW + lSE) / 12.0h;\n"
            "  half subBlend = smoothstep(0.0h, 1.0h, clamp(abs(sub - lM) / range, 0.0h, 1.0h));\n"
            "  subBlend = subBlend * subBlend * 0.75h;\n"
            "  half hor = 2.0h * abs(lN + lS - 2.0h * lM) + abs(lNE + lSE - 2.0h * lE) + abs(lNW + lSW - 2.0h * lW);\n"
            "  half ver = 2.0h * abs(lE + lW - 2.0h * lM) + abs(lNE + lNW - 2.0h * lN) + abs(lSE + lSW - 2.0h * lS);\n"
            "  bool isH = hor >= ver;\n"
            "  half pL = isH ? lS : lE, nL = isH ? lN : lW;\n"
            "  half pG = abs(pL - lM), nG = abs(nL - lM);\n"
            "  float stepLen = isH ? px.y : px.x;\n"
            "  half opp = pL, grad = pG;\n"
            "  if (pG < nG) { stepLen = -stepLen; opp = nL; grad = nG; }\n"
            "  float2 uvE = uv + (isH ? float2(0.0f, stepLen * 0.5f) : float2(stepLen * 0.5f, 0.0f));\n"
            "  float2 es = isH ? float2(px.x, 0.0f) : float2(0.0f, px.y);\n"
            "  half edgeL = (lM + opp) * 0.5h, thr = grad * 0.25h;\n"
            "  float2 puv = uvE + es, nuv = uvE - es;\n"
            "  half pD = la(t0, puv) - edgeL, nD = la(t0, nuv) - edgeL;\n"
            "  bool pEnd = abs(pD) >= thr, nEnd = abs(nD) >= thr;\n"
            "  for (int i = 1; i < 5 && !(pEnd && nEnd); i++) {\n"
            "    if (!pEnd) { puv += es * steps[i]; pD = la(t0, puv) - edgeL; pEnd = abs(pD) >= thr; }\n"
            "    if (!nEnd) { nuv -= es * steps[i]; nD = la(t0, nuv) - edgeL; nEnd = abs(nD) >= thr; }\n"
            "  }\n"
            "  float pDist = isH ? puv.x - uv.x : puv.y - uv.y, nDist = isH ? uv.x - nuv.x : uv.y - nuv.y;\n"
            "  float shortest = min(pDist, nDist);\n"
            "  bool sgn = pDist <= nDist ? pD >= 0.0h : nD >= 0.0h;\n"
            "  float edgeBlend = sgn == (lM - edgeL >= 0.0h) ? 0.0f : (0.5f - shortest / (pDist + nDist));\n"
            "  float f = max((float)subBlend, edgeBlend);\n"
            "  return float4(float3(at(t0, uv + (isH ? float2(0.0f, stepLen * f) : float2(stepLen * f, 0.0f)))), 1.0f);\n"
            "}\n";
        NSError *err = nil;
        fxaa_lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!fxaa_lib) { LOG("[fxaa] shader: %s\n", err.localizedDescription.UTF8String); failed = true; return in; }
    }
    if (!pipe || pipe_fmt != in.pixelFormat) {
        NSError *err = nil;
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [fxaa_lib newFunctionWithName:@"fxaa_vs"];
        pd.fragmentFunction = [fxaa_lib newFunctionWithName:@"fxaa_fs"];
        pd.colorAttachments[0].pixelFormat = in.pixelFormat;
        pipe = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pipe) { LOG("[fxaa] pipeline: %s\n", err.localizedDescription.UTF8String); failed = true; return in; }
        pipe_fmt = in.pixelFormat;
        LOG("[fxaa] ready (%lux%lu)\n", (unsigned long)in.width, (unsigned long)in.height);
    }
    id<MTLTexture> out = nil;
    for (int i = 0; i < 3; i++) {
        if (pool[i] && pool[i].width == in.width && pool[i].height == in.height && pool[i].pixelFormat == in.pixelFormat) {
            out = pool[i];
            for (int k = i; k > 0; k--) pool[k] = pool[k - 1];
            pool[0] = out;
            break;
        }
    }
    if (!out) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:in.pixelFormat width:in.width height:in.height mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        out = [dev newTextureWithDescriptor:td];
        if (!out) return in;
        pool[2] = pool[1]; pool[1] = pool[0]; pool[0] = out;
    }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = out;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:pipe];
    float m[4] = {1.0f / (float)in.width, 1.0f / (float)in.height, (float)in.width, (float)in.height};
    [e setFragmentBytes:m length:16 atIndex:0];
    [e setFragmentTexture:in atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    return out;
}

// FSR1 RCAS after the MetalFX spatial scaler (the Vulkan path sharpens EASU the same way, shaders.c rcas):
// compensates the spatial upscale's softness for <0.3 ms at 1440p. Strength comes from LARECOMP_CAS_STOPS
// (AMD's convention: sharpness = exp2(-stops); default 0.2 stops as in vulkan/exec.c, 0 = strongest) and
// LARECOMP_NO_CAS=1 / LARECOMP_CAS=off turns it off. One output texture per caller (0 scene, 1 present):
// both may be live in one frame. A format the pipeline cannot render to falls back to the input.
static float cas_sharpness(void) {
    static float sharp = -1;
    if (sharp >= 0) return sharp;
    sharp = 0;
    const char *off = getenv("LARECOMP_NO_CAS");
    const char *ce = getenv("LARECOMP_CAS");
    if ((off && strcmp(off, "0")) || (ce && !strcmp(ce, "off"))) return sharp;
    const char *se = getenv("LARECOMP_CAS_STOPS");
    double stops = se ? atof(se) : ce ? atof(ce) : 0.2;
    if (stops < 0) stops = 0;
    if (stops > 4) stops = 4;
    sharp = (float)exp2(-stops);
    return sharp;
}

static id<MTLTexture> cas_encode(id<MTLCommandBuffer> cb, id<MTLTexture> in, int slot) {
    float sharp = cas_sharpness();
    if (sharp <= 0 || !in || !dev) return nil;
    static bool failed;
    if (failed) return nil;
    static id<MTLRenderPipelineState> pipe;
    static MTLPixelFormat pipe_fmt;
    static id<MTLTexture> out_tex[2];
    if (!pipe || pipe_fmt != in.pixelFormat) {
        static NSString *src;
        if (!src) src =
            @"#include <metal_stdlib>\n"
            "using namespace metal;\n"
            "struct V { float4 pos [[position]]; };\n"
            "vertex V cas_vs(uint vid [[vertex_id]]) {\n"
            "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
            "  V o; o.pos = float4(p * 2.0 - 1.0, 0, 1); return o; }\n"
            "struct P { float sharp; float w; float h; float pad; };\n"
            "fragment float4 cas_fs(V in [[stage_in]], texture2d<float> t [[texture(0)]], constant P &pc [[buffer(0)]]) {\n"
            "  int2 sz = int2((int)pc.w, (int)pc.h);\n"
            "  int2 ip = clamp(int2(in.pos.xy), int2(0), sz - 1);\n"
            "  auto tap = [&](int2 p) { return t.read(uint2(clamp(p, int2(0), sz - 1))).rgb; };\n"
            "  float3 b = tap(ip + int2(0, -1)), d = tap(ip + int2(-1, 0)), e = tap(ip), f = tap(ip + int2(1, 0)), h = tap(ip + int2(0, 1));\n"
            "  auto lum = [](float3 c) { return c.g + 0.5f * (c.r + c.b); };\n"
            "  float bL = lum(b), dL = lum(d), eL = lum(e), fL = lum(f), hL = lum(h);\n"
            "  float nz = 0.25f * (bL + dL + fL + hL) - eL;\n"
            "  float rng = max(max(max(bL, dL), max(eL, fL)), hL) - min(min(min(bL, dL), min(eL, fL)), hL);\n"
            "  nz = 1.0f - 0.5f * clamp(abs(nz) / max(rng, 1.0f / 65536.0f), 0.0f, 1.0f);\n"
            "  float3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));\n"
            "  float3 hitMin = min(mn4, e) / max(4.0f * mx4, float3(1.0f / 65536.0f));\n"
            "  float3 hitMax = (1.0f - max(mx4, e)) / min(4.0f * mn4 - 4.0f, float3(-1.0f / 65536.0f));\n"
            "  float3 lobeRGB = max(-hitMin, hitMax);\n"
            "  float lobe = clamp(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), -0.1875f, 0.0f) * pc.sharp * nz;\n"
            "  float a = t.read(uint2(ip)).a;\n"
            "  return float4((lobe * (b + d + f + h) + e) / (4.0f * lobe + 1.0f), a); }\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) { LOG("[cas] shader: %s\n", err.localizedDescription.UTF8String); failed = true; return nil; }
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"cas_vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"cas_fs"];
        pd.colorAttachments[0].pixelFormat = in.pixelFormat;
        pipe = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pipe) { LOG("[cas] pipeline (%lu): %s\n", (unsigned long)in.pixelFormat, err.localizedDescription.UTF8String); failed = true; return nil; }
        pipe_fmt = in.pixelFormat;
        static int logged;
        if (!logged++) LOG("[cas] RCAS after MetalFX (stops %.2f)\n", -log2f(sharp));
    }
    id<MTLTexture> out = out_tex[slot];
    if (!out || out.width != in.width || out.height != in.height || out.pixelFormat != in.pixelFormat) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:in.pixelFormat width:in.width height:in.height mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        out = [dev newTextureWithDescriptor:td];
        if (!out) { failed = true; return nil; }
        out_tex[slot] = out;
    }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = out;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:pipe];
    [e setFragmentTexture:in atIndex:0];
    float pc[4] = {sharp, (float)in.width, (float)in.height, 0};
    [e setFragmentBytes:pc length:sizeof pc atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    return out;
}

// Video-tab Anti-aliasing = Off / SMAA / FXAA (or LARECOMP_AA=off|smaa|fxaa): run at the scene's own
// size before the scene MetalFX scaler (the scaler expects an anti-aliased input; AA at 1600x900 is
// far cheaper than at the output size, and the present's copy then skips its turn).
static int aa_mode_wanted(void) {
    static int aa_env = -2;
    if (aa_env == -2) {
        const char *e = getenv("LARECOMP_AA");
        if (!e) aa_env = -1;
        else if (!strcmp(e, "off") || !strcmp(e, "0")) aa_env = AA_OFF;
        else if (!strcmp(e, "fxaa") || !strcmp(e, "2")) aa_env = AA_FXAA;
        else aa_env = AA_SMAA;
    }
    return aa_env >= 0 ? aa_env : g_settings.antialias;
}
static bool scene_smaa_on(void) {  // LARECOMP_SMAA_SCENE=0: legacy (AA only at present size)
    static int on = -1;
    if (on < 0) on = !(getenv("LARECOMP_SMAA_SCENE") && !strcmp(getenv("LARECOMP_SMAA_SCENE"), "0"));
    return on;
}

static id<MTLTexture> metalfx_encode(id<MTLCommandBuffer> cb, id<MTLTexture> in) {
    g_fx.colorTexture = in;
    g_fx.inputContentWidth = in.width;
    g_fx.inputContentHeight = in.height;
    g_fx.outputTexture = g_fx_out;
    [g_fx encodeToCommandBuffer:cb];
    if (renderer_scene_upscaled()) return g_fx_out;  // (the scene scaler already sharpened its output)
    id<MTLTexture> sharp = cas_encode(cb, g_fx_out, 1);
    return sharp ? sharp : g_fx_out;
}

// The scene -> final image composite's upscaler (renderer.m scene_upscale): 3D scene at the internal resolution -> the
// size it takes in the final image, so the HUD/menus stay at the output resolution. 4-slot LRU cache avoids recreating
// MTLFXSpatialScaler and output textures when Dynamic resolution steps between adjacent tiers.
typedef struct {
    id<MTLFXSpatialScaler> fx;
    id<MTLTexture> out;
    NSUInteger iw, ih, ow, oh;
    MTLPixelFormat fmt;
} SceneFxSlot;
static SceneFxSlot g_sfx_pool[4];

id<MTLTexture> renderer_metalfx_scene(id<MTLCommandBuffer> cb, id<MTLTexture> in, NSUInteger ow, NSUInteger oh) {
    if (!in || g_settings.upscaler != UPSCALE_METALFX) return nil;
    static int supported = -1;
    if (supported < 0) {
        supported = [MTLFXSpatialScalerDescriptor supportsDevice:dev] ? 1 : 0;
        if (!supported || getenv("LARECOMP_LOG_METALFX") || getenv("LARECOMP_LOG_SCENE_OUT"))
            LOG("[metalfx] scene spatial scaler %s\n", supported ? "available" : "not supported on this GPU");
    }
    if (!supported || !ow || !oh) return nil;
    if (ow <= in.width + 1 && oh <= in.height + 1) return nil;
    if (ow > 16384) ow = 16384;
    if (oh > 16384) oh = 16384;
    SceneFxSlot cur = {nil, nil, 0, 0, 0, 0, MTLPixelFormatInvalid};
    int hit = -1;
    for (int i = 0; i < 4; i++) {
        if (g_sfx_pool[i].fx && g_sfx_pool[i].iw == in.width && g_sfx_pool[i].ih == in.height &&
            g_sfx_pool[i].ow == ow && g_sfx_pool[i].oh == oh && g_sfx_pool[i].fmt == in.pixelFormat) {
            hit = i;
            cur = g_sfx_pool[i];
            break;
        }
    }
    if (hit >= 0) {
        for (int i = hit; i > 0; i--) g_sfx_pool[i] = g_sfx_pool[i - 1];
        g_sfx_pool[0] = cur;
    } else {
        MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
        d.inputWidth = in.width; d.inputHeight = in.height;
        d.outputWidth = ow; d.outputHeight = oh;
        d.colorTextureFormat = in.pixelFormat;
        d.outputTextureFormat = in.pixelFormat;
        bool srgbish = in.pixelFormat == MTLPixelFormatRGBA8Unorm || in.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB ||
                       in.pixelFormat == MTLPixelFormatBGRA8Unorm || in.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB;
        d.colorProcessingMode = srgbish ? MTLFXSpatialScalerColorProcessingModePerceptual
                                       : MTLFXSpatialScalerColorProcessingModeLinear;
        cur.fx = [d newSpatialScalerWithDevice:dev];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:in.pixelFormat width:ow height:oh mipmapped:NO];
        td.usage = cur.fx ? cur.fx.outputTextureUsage | MTLTextureUsageShaderRead : MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        cur.out = [dev newTextureWithDescriptor:td];
        cur.iw = in.width; cur.ih = in.height; cur.ow = ow; cur.oh = oh; cur.fmt = in.pixelFormat;
        for (int i = 3; i > 0; i--) g_sfx_pool[i] = g_sfx_pool[i - 1];
        g_sfx_pool[0] = cur;
        if (!cur.fx || getenv("LARECOMP_LOG_METALFX") || getenv("LARECOMP_LOG_SCENE_OUT"))
            LOG("[metalfx] scene %lux%lu -> %lux%lu (%s)\n", (unsigned long)in.width, (unsigned long)in.height,
                (unsigned long)ow, (unsigned long)oh, cur.fx ? "ok" : "FAILED");
    }
    if (!cur.fx || !cur.out) return nil;
    id<MTLTexture> aa_in = in;
    if (scene_smaa_on()) {
        int aam = aa_mode_wanted();
        if (aam == AA_SMAA) aa_in = smaa_encode(cb, in);
        else if (aam == AA_FXAA) aa_in = fxaa_encode(cb, in);
    }
    cur.fx.colorTexture = aa_in;
    cur.fx.inputContentWidth = aa_in.width;
    cur.fx.inputContentHeight = aa_in.height;
    cur.fx.outputTexture = cur.out;
    [cur.fx encodeToCommandBuffer:cb];
    id<MTLTexture> sharp = cas_encode(cb, cur.out, 0);
    return sharp ? sharp : cur.out;
}



// Debug: dump an 8-bit-per-channel 2D texture's raw bytes (alpha kept, written as a separate grey PNG).
void renderer_save_texture_alpha(id<MTLTexture> tex, const char *path) {
    if (tex.pixelFormat != MTLPixelFormatRGBA8Unorm && tex.pixelFormat != MTLPixelFormatRGBA8Unorm_sRGB &&
        tex.pixelFormat != MTLPixelFormatBGRA8Unorm)
        return;
    NSUInteger w = tex.width, h = tex.height;
    id<MTLBuffer> buf = [dev newBufferWithLength:w * h * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
              toBuffer:buf destinationOffset:0 destinationBytesPerRow:w * 4 destinationBytesPerImage:w * h * 4];
    [b endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    const uint8_t *px = buf.contents;
    uint8_t *a = malloc(w * h);
    unsigned amax = 0;
    for (NSUInteger i = 0; i < w * h; i++) { a[i] = px[i * 4 + 3]; if (a[i] > amax) amax = a[i]; }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
    CGContextRef ctx = CGBitmapContextCreate(a, w, h, 8, w, cs, kCGImageAlphaNone);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, strlen(path), false);
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(url, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    if (dest) {  // (NULL: the folder isn't there)
        CGImageDestinationAddImage(dest, img, NULL);
        CGImageDestinationFinalize(dest);
        CFRelease(dest);
    }
    CFRelease(url); CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs);
    free(a);
    LOG("[metal] saved alpha %s (%lux%lu, max %u)\n", path, (unsigned long)w, (unsigned long)h, amax);
}
static float g_shot_crop[4] = {0, 0, 1, 1};  // presented crop of the current frame (screenshots match it)
static bool g_save_upright;  // (set around saves of the window image: test shots under any name)
void renderer_save_texture(id<MTLTexture> tex, const char *path) {
    NSUInteger w = tex.width, h = tex.height;
    float shot_crop[4] = {0, 0, 1, 1};
    if (strstr(path, "frame_")) {
        memcpy(shot_crop, g_shot_crop, sizeof shot_crop);
        w = (NSUInteger)(w * shot_crop[2]); h = (NSUInteger)(h * shot_crop[3]);
    }
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                 width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> dst = [dev newTextureWithDescriptor:d];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    static id<MTLRenderPipelineState> pipe;
    if (!pipe) {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        id<MTLLibrary> lib = [dev newLibraryWithSource:@(present_src) options:nil error:nil];
        pd.vertexFunction = [lib newFunctionWithName:@"vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        pipe = [dev newRenderPipelineStateWithDescriptor:pd error:nil];
    }
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    float flip = renderer_origin_lower_left() ? 1.0f : 0.0f;
    [e setRenderPipelineState:pipe];
    if (g_save_upright || strstr(path, "window")) flip = 0;  // the window image is already upright
    float pv[8] = {flip, 0, 0, 0, shot_crop[0], shot_crop[1], shot_crop[2], shot_crop[3]};
    [e setVertexBytes:pv length:sizeof pv atIndex:0];
    [e setFragmentTexture:raw_view(tex) atIndex:0];
    [e setFragmentSamplerState:present_sampler atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    uint8_t *px = malloc(w * h * 4);
    [dst getBytes:px bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, strlen(path), false);
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(url, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    if (dest) {  // (NULL: the folder isn't there)
        CGImageDestinationAddImage(dest, img, NULL);
        CGImageDestinationFinalize(dest);
        CFRelease(dest);
    }
    CFRelease(url); CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs);
    free(px);
    LOG("[metal] saved %s (%lux%lu)\n", path, (unsigned long)w, (unsigned long)h);
}

// ================================================================== present

static double last_fps_time;

void backend_present(NvnTexture *t);
// Present the last frame again (the game thread waits in a host dialog, e.g. the software keyboard): the overlay
// keeps drawing and taking input.
void backend_represent(void) {
    if (!g_last_presented) { SDL_Delay(16); return; }
    if (rq_on()) { rq_present(g_last_presented, total_frames, false); return; }
    backend_present(g_last_presented);
}

// The render thread's present (rqueue.c IT_PRESENT); backend_present below is the game thread's entry.
void backend_present_now(NvnTexture *t, uint64_t frame) {
    extern void renderer_purge_caches(void);
    if (getenv("LARECOMP_LOG_EVENT") && (total_frames % 120) == 1) {  // (the 1.9.0 event/cutscene state, hle/framepace.c)
        extern bool framepace_in_event(void);
        extern const char *framepace_event_name(void);
        uint64_t pi = *(uint64_t *)(uintptr_t)0x7001e13ed0ull;  // 1.9.0 PlayerInfo (runtime/coop.c: A_PLAYER_INFO)
        float px = 0, py = 0, pz = 0;
        if (pi >= GUEST_LO && pi < GUEST_HI) memcpy(&px, (void *)(uintptr_t)(pi + 0x88), 4),
            memcpy(&py, (void *)(uintptr_t)(pi + 0x8c), 4), memcpy(&pz, (void *)(uintptr_t)(pi + 0x90), 4);
        uint64_t pa = 0;
        float ax = 0, ay = 0, az = 0;
        if (pi >= GUEST_LO && pi < GUEST_HI) {
            pa = *(uint64_t *)(uintptr_t)(pi + 0x60);
            if (pa >= GUEST_LO && pa < GUEST_HI) {
                float m[12];
                memcpy(m, (void *)(uintptr_t)(pa + 0x398), sizeof m);
                ax = m[3], ay = m[7], az = m[11];
            }
        }
        LOG("[event] frame %llu in_event %d name '%s' pi %llx pos %.2f %.2f %.2f actor %llx mtx %.2f %.2f %.2f\n",
            (unsigned long long)total_frames, framepace_in_event() ? 1 : 0, framepace_event_name(), (unsigned long long)pi,
            px, py, pz, (unsigned long long)pa, ax, ay, az);
        if (getenv("LARECOMP_LOG_PINFO") && pi >= GUEST_LO && pi < GUEST_HI &&
            (total_frames % 240) == 1) {
            int shown = 0;
            for (uint32_t off = 0; off < 0x400 && shown < 20; off += 8) {
                uint64_t q = *(uint64_t *)(uintptr_t)(pi + off);
                if (q < GUEST_LO || q >= GUEST_HI) continue;
                char nm[64] = "";
                memcpy(nm, (void *)(uintptr_t)(q + 0x1c), 63);
                int ok = nm[0] != 0;
                for (int k = 0; k < 63 && nm[k]; k++) if ((unsigned char)nm[k] < 0x20 || (unsigned char)nm[k] > 0x7e) { ok = 0; break; }
                if (ok) { LOG("[pinfo] +%#x -> %llx '%s'\n", off, (unsigned long long)q, nm); shown++; }
            }
        }
    }
    if (atomic_exchange(&g_low_memory, false)) { metal_purge_tier_pools(); renderer_purge_caches(); }
    (void)frame;
    g_last_presented = t;
    extern void renderer_submit(void);
    renderer_submit();  // same queue: the present pass runs after the frame's work
    TexBackend *b = t->backend;
    if (b) b->presented = true;
    @autoreleasepool {
        uint64_t nd0 = SDL_GetTicksNS();
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        uint64_t nd = SDL_GetTicksNS() - nd0;
        if (nd > 30000000) {
            static int warned;
            if (warned++ < 20) LOG("[metal] nextDrawable blocked %llums\n", (unsigned long long)(nd / 1000000));
        }
        if (!drawable) return;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = drawable.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        // Next frame's render resolution follows the window: the 1920x1080 image scaled to fit.
        double dw = drawable.texture.width, dh = drawable.texture.height;
        extern void widescreen_frame_end(uint64_t frame);
        widescreen_frame_end(total_frames);
        extern void widescreen_set_factor(float f);
        extern bool widescreen_allowed(void);
        // render scale + placement in the window: runtime/nvn/output_scale.c (Video tab "Internal resolution")
        // Use g_gpu_union_ns (merged non-overlapping GPU busy intervals) rather than summed CB durations so
        // overlapping sync-lag submissions are never double-counted.
        extern uint64_t g_gpu_union_ns;
        static uint64_t gpu_prev, work_prev_ns;
        uint64_t gpu_now = __atomic_load_n(&g_gpu_union_ns, __ATOMIC_RELAXED);
        double gpu_ms = gpu_prev ? (gpu_now - gpu_prev) / 1e6 : -1;
        gpu_prev = gpu_now;
        uint64_t now_ns = SDL_GetTicksNS();
        double dt_ms = work_prev_ns && now_ns > work_prev_ns ? (now_ns - work_prev_ns) / 1e6 : -1;
        work_prev_ns = now_ns;
        extern void metal_note_frame_timing(double gpu_ms, double dt_ms);
        metal_note_frame_timing(gpu_ms, dt_ms);
        OutScale os;
        output_scale(dw, dh, widescreen_allowed(), now_ns / 1e9, gpu_ms, &os);
        // Internal->display magnification of the scene (renderer.m's LOD-bias upscale offset):
        // 1x on a 1440-line drawable is 1440/900 = 1.6, Match is 1.
        if (os.scene_sy > 0.1) renderer_set_display_ratio((float)(dh / (900.0 * os.scene_sy)));
        double sx = os.sx, sy = os.sy, vx = os.vx, vy = os.vy, vw = os.vw, vh = os.vh, shape = os.shape;
        bool reshape = shape != 1.0;
        // interiors / dungeons: their 16:9 centre, or the part inside a room wider than one screen
        extern void widescreen_present_crop(uint64_t, double, float *, double *, double *, double *, double *);
        float crop[4];  // uv origin and size
        widescreen_present_crop(total_frames, shape, crop, &vx, &vy, &vw, &vh);
        widescreen_set_factor((float)shape);
        {   // (diagnostics) log output scale / drawable changes
            static double psx, psy, pdw, pdh;
            static int nlog;
            if ((sx != psx || sy != psy || dw != pdw || dh != pdh) && nlog++ < 200)
                LOG("[scale] frame %llu drawable %.0fx%.0f -> render scale %.3fx%.3f scene %.3fx%.3f (reshape %d)\n",
                    (unsigned long long)total_frames, dw, dh, sx, sy, os.scene_sx, os.scene_sy, reshape);
            psx = sx, psy = sy, pdw = dw, pdh = dh;
        }
        renderer_set_scale((float)sx, (float)sy);
        renderer_set_scene_scale((float)os.scene_sx, (float)os.scene_sy);
        {   // the earlier tiers switch_scalable_tier keeps while Dynamic resolution steps are let go once the scales hold
            // 20 s: each is a full set of render targets (a phone's memory warning would purge them mid-play instead)
            static double lsx, lsy, lssx, lssy, changed_at;
            static bool pooled;
            double t = now_ns / 1e9;
            if (sx != lsx || sy != lsy || os.scene_sx != lssx || os.scene_sy != lssy) {
                pooled = lsx > 0;
                lsx = sx, lsy = sy, lssx = os.scene_sx, lssy = os.scene_sy, changed_at = t;
            } else if (pooled && t - changed_at > 20.0) {
                metal_purge_tier_pools();
                pooled = false;
            }
        }
        if (b && b->tex) {
            id<MTLTexture> src = raw_view(b->tex);
            // Anti-aliasing (SMAA / FXAA): at the game image's size before MetalFX - unless the composite
            // already anti-aliased the scene at its internal size and upscaled it for us (renderer_metalfx_scene).
            int aam = aa_mode_wanted();
            if ((aam == AA_SMAA || aam == AA_FXAA) && !(scene_smaa_on() && renderer_scene_upscaled())) {
                [enc endEncoding];
                src = (aam == AA_SMAA) ? smaa_encode(cb, src) : fxaa_encode(cb, src);
                MTLRenderPassDescriptor *rp2 = [MTLRenderPassDescriptor renderPassDescriptor];
                rp2.colorAttachments[0].texture = drawable.texture;
                rp2.colorAttachments[0].loadAction = MTLLoadActionLoad;
                rp2.colorAttachments[0].storeAction = MTLStoreActionStore;
                enc = [cb renderCommandEncoderWithDescriptor:rp2];
            }
            // MetalFX (Video tab "Upscaler"): when the game image is smaller than its place in the window, Apple's
            // spatial upscaler brings it to the window's size first (the whole image, so the interior crop below
            // still applies); the present pass then samples it about 1:1. Its own pass: the drawable's pass is
            // ended and resumed (load) around it.
            // One-shot dump of present source (pre-MetalFX) to locate composite-side blocks.
            static int dump_comp = -1, ndump_comp;
            if (dump_comp < 0) dump_comp = getenv("LARECOMP_DUMP_COMPOSITE") != NULL || getenv("LARECOMP_DUMP_LIGHT") != NULL;
            if (dump_comp && ndump_comp < 2 && total_frames >= 980 && src) {
                const char *dir = getenv("LARECOMP_SHOT_DIR") ? getenv("LARECOMP_SHOT_DIR") : "build/shots";
                char path[512];
                snprintf(path, sizeof path, "%s/present_src_%lux%lu_f%u.png", dir,
                         (unsigned long)src.width, (unsigned long)src.height, (unsigned)src.pixelFormat);
                // End drawable pass briefly so blit/save can flush; resume with Load.
                [enc endEncoding];
                renderer_save_texture(src, path);
                LOG("[dump-composite] present-src %s\n", path);
                ndump_comp++;
                MTLRenderPassDescriptor *rp_r = [MTLRenderPassDescriptor renderPassDescriptor];
                rp_r.colorAttachments[0].texture = drawable.texture;
                rp_r.colorAttachments[0].loadAction = MTLLoadActionLoad;
                rp_r.colorAttachments[0].storeAction = MTLStoreActionStore;
                enc = [cb renderCommandEncoderWithDescriptor:rp_r];
            }
            id<MTLTexture> up = metalfx_upscale(cb, src, vw / crop[2], vh / crop[3]);
            if (up) {
                [enc endEncoding];
                up = metalfx_encode(cb, src);
                MTLRenderPassDescriptor *rp2 = [MTLRenderPassDescriptor renderPassDescriptor];
                rp2.colorAttachments[0].texture = drawable.texture;
                rp2.colorAttachments[0].loadAction = MTLLoadActionLoad;
                rp2.colorAttachments[0].storeAction = MTLStoreActionStore;
                enc = [cb renderCommandEncoderWithDescriptor:rp2];
                src = up;
            } else if (g_settings.scale_filter == SCALE_FILTER_FSR1 &&
                       (vw / crop[2] > src.width + 1 || vh / crop[3] > src.height + 1)) {
                [enc endEncoding];
                id<MTLTexture> sharp = cas_encode(cb, src, 1);
                if (sharp) src = sharp;
                MTLRenderPassDescriptor *rp2 = [MTLRenderPassDescriptor renderPassDescriptor];
                rp2.colorAttachments[0].texture = drawable.texture;
                rp2.colorAttachments[0].loadAction = MTLLoadActionLoad;
                rp2.colorAttachments[0].storeAction = MTLStoreActionStore;
                enc = [cb renderCommandEncoderWithDescriptor:rp2];
            }
            float flip = renderer_origin_lower_left() ? 1.0f : 0.0f;
            bool is_upscaled = (vw / crop[2] > src.width + 1 || vh / crop[3] > src.height + 1);
            bool bicubic = is_upscaled && (g_settings.scale_filter == SCALE_FILTER_BICUBIC || g_settings.scale_filter == SCALE_FILTER_FSR1);
            bool nearest = is_upscaled && g_settings.scale_filter == SCALE_FILTER_NEAREST;
            bool color_on = g_settings.color_saturation != 1.0f || g_settings.color_contrast != 1.0f || g_settings.color_brightness != 1.0f;
            float inv_br = g_settings.color_brightness > 0.05f ? 1.0f / g_settings.color_brightness : 1.0f;
            [enc setViewport:(MTLViewport){vx, vy, vw, vh, 0, 1}];
            [enc setRenderPipelineState:present_pipe];
            float pv[8] = {flip, 0, 0, 0, crop[0], crop[1], crop[2], crop[3]};
            float pf[8] = {0, bicubic ? 1.0f : 0.0f, (float)src.width, (float)src.height,
                           g_settings.color_saturation, g_settings.color_contrast, inv_br, color_on ? 1.0f : 0.0f};
            memcpy(g_shot_crop, crop, sizeof crop);
            [enc setVertexBytes:pv length:sizeof pv atIndex:0];
            [enc setFragmentBytes:pf length:sizeof pf atIndex:0];
            [enc setFragmentTexture:src atIndex:0];
            [enc setFragmentSamplerState:nearest ? present_sampler_nearest : present_sampler atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        [enc endEncoding];
        static long menu_at = -1;  // test hook: open the menu at this frame (LARECOMP_MENU_AT)
        if (menu_at < 0) menu_at = getenv("LARECOMP_MENU_AT") ? atol(getenv("LARECOMP_MENU_AT")) : 0;
        if (menu_at && (long)total_frames + 1 == menu_at) { extern void menu_test_open(void); menu_test_open(); }
        menu_render(dev, cb, drawable.texture);
        static long win_shot = -1;  // LARECOMP_WINDOW_SHOT=<frame>: save the final window image (game + menu)
        if (win_shot < 0) win_shot = getenv("LARECOMP_WINDOW_SHOT") ? atol(getenv("LARECOMP_WINDOW_SHOT")) : 0;
        id<MTLTexture> shot_tex = nil;
        extern char g_window_shot_request[256];  // test hooks (runtime/hle/input.c): save the next frame here
        if ((win_shot && (long)total_frames + 1 == win_shot) || g_window_shot_request[0]) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:drawable.texture.pixelFormat
                                         width:drawable.texture.width height:drawable.texture.height mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead;
            shot_tex = [dev newTextureWithDescriptor:td];
            id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
            [bl copyFromTexture:drawable.texture toTexture:shot_tex];
            [bl endEncoding];
        }
        static int use_deadline = -1;
        if (use_deadline < 0) use_deadline = getenv("LARECOMP_NO_PRESENT_DEADLINE") == NULL;
        extern int framepace_target(void);
        if (use_deadline && framepace_target() >= 60)
            [cb presentDrawable:drawable atTime:CACurrentMediaTime() + 1.0 / 60.0];
        else
            [cb presentDrawable:drawable];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { renderer_note_gpu_interval(done.GPUStartTime, done.GPUEndTime); }];
        [cb commit];
        if (shot_tex) {
            [cb waitUntilCompleted];
            // LARECOMP_SHOT_PATH: where (parallel test runs each write their own; default build/window.png)
            g_save_upright = true;
            if (g_window_shot_request[0]) {
                renderer_save_texture(shot_tex, g_window_shot_request);
                g_window_shot_request[0] = 0;
            } else {
                renderer_save_texture(shot_tex, getenv("LARECOMP_SHOT_PATH") ? getenv("LARECOMP_SHOT_PATH") : "build/window.png");
                if (getenv("LARECOMP_EXIT_AFTER_SHOT")) { fflush(stderr); _exit(0); }
            }
            g_save_upright = false;
        }
    }
    frames++;
    total_frames++;
    g_frame_counter++;
    extern void input_frame(uint64_t frame);
    input_frame(total_frames);
    static long slow_ms = -1;  // LARECOMP_SLOW_FRAME_MS=<ms>: sleep per presented frame (simulate a slow machine)
    if (slow_ms < 0) slow_ms = getenv("LARECOMP_SLOW_FRAME_MS") ? atol(getenv("LARECOMP_SLOW_FRAME_MS")) : 0;
    if (slow_ms > 0 && total_frames > 2600) usleep((useconds_t)slow_ms * 1000);
    extern void fnprof_frame(uint64_t frame);
    fnprof_frame(total_frames);
    extern void reboot_test_frame(uint64_t frame);  // runtime/main.c (LARECOMP_REBOOT_AT)
    reboot_test_frame(total_frames);
    static long shot_every = -1;
    if (shot_every < 0) { const char *e = getenv("LARECOMP_SCREENSHOT_EVERY"); shot_every = e ? atol(e) : 0; }
    extern bool g_debug_frame;
    static long debug_at = -1;
    if (debug_at < 0) { const char *e = getenv("LARECOMP_DEBUG_FRAME"); debug_at = e ? atol(e) : 0; }
    level_change_check();
    extern volatile int g_debug_frame_request;
    if (g_debug_frame_request) { g_debug_frame_request = 0; debug_at = (long)total_frames + 1; }
    g_debug_frame = debug_at && total_frames == (uint64_t)debug_at;
    if (g_debug_frame) LOG("===== debug frame %llu =====\n", total_frames);
    static long shot_from = -1;  // LARECOMP_SCREENSHOT_FROM=<frame>: periodic shots start there (into build/frames/)
    if (shot_from < 0) { const char *e = getenv("LARECOMP_SCREENSHOT_FROM"); shot_from = e ? atol(e) : 0; }
    if (shot_every && b && b->tex && total_frames % shot_every == 0 && (long)total_frames >= shot_from) {
        char path[256];
        if (shot_from) mkdir("build/frames", 0755);
        snprintf(path, sizeof path, shot_from ? "build/frames/frame_%05llu.png" : "build/frame_%05llu.png", total_frames);
        save_png(b->tex, path);
        if (getenv("LARECOMP_EXIT_AFTER_SHOT")) { fflush(stderr); _exit(0); }
    }
    double now = SDL_GetTicks() / 1000.0;
    static double fps_iv = -1, prev_present, max_gap;  // LARECOMP_FPS_INTERVAL=<s>: fps line period (default 2)
    if (fps_iv < 0) fps_iv = getenv("LARECOMP_FPS_INTERVAL") ? atof(getenv("LARECOMP_FPS_INTERVAL")) : 2.0;
    if (prev_present > 0 && now - prev_present > max_gap) max_gap = now - prev_present;
    prev_present = now;
    if (now - last_fps_time >= fps_iv) {
        extern const char *game_level_name(void);
        if (last_fps_time > 0) LOG("[metal] t=%.1f frame %llu %.1f fps max %.0fms level %s (%s)\n", now, (unsigned long long)total_frames,
                                   frames / (now - last_fps_time), max_gap * 1000.0, game_level_name(), renderer_stats());
        {   // (diagnostics) frame rate low for two periods in a row: what's allocated (at most once a minute)
            static int slow;
            static double last_dump = -100;
            double fps = last_fps_time > 0 ? frames / (now - last_fps_time) : 60;
            slow = fps < 40 ? slow + 1 : 0;
            if (slow >= 2 && now - last_dump > 60) { last_dump = now; dump_largest_textures("low frame rate"); }
            if (now - last_dump > 300 && now > 30) { last_dump = now; dump_largest_textures("periodic"); }
        }
        max_gap = 0;
        frames = 0;
        last_fps_time = now;
    }
}

// The game thread's present: with the render thread, queued in order (rqueue.c); without it, the same function.
void backend_present(NvnTexture *t) {
    if (rq_on()) { rq_present(t, total_frames, true); return; }
    backend_present_now(t, total_frames);
}

// rqueue hooks: the synchronous Metal backend keeps its own autorelease pools per item.
void backend_upload_now(NvnTexture *t, int kind, void *data, uint32_t w, uint32_t h, uint32_t stride, uint32_t uv_off) {
    (void)kind; (void)uv_off;
    if (data && kind == RQ_UPLOAD_RGBA) renderer_upload_rgba(t, data, w, h, stride);
    free(data);
}
void *backend_pool_push(void) { return NULL; }
void backend_pool_pop(void *p) { (void)p; }

// ================================================================== UI thread
// The window + Metal layer, created once: by the launcher (runtime/ui/launcher.mm, start screen before the game
// boots) or by ui_run; the game reuses the launcher's window.
void ui_window_init(void) {
    if (window) return;
    // (no SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS here: on macOS reading controllers in the background opens them
    // as HID devices, for which the system asks for Input Monitoring - "receive keystrokes from any application")
    settings_load();
    if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_GAMEPAD)) FATAL("SDL_Init: %s\n", SDL_GetError());
    int win_w = 1280, win_h = 720;
    if (getenv("LARECOMP_WINDOW")) sscanf(getenv("LARECOMP_WINDOW"), "%dx%d", &win_w, &win_h);
    // LARECOMP_HIDDEN=1: never shown (automated test runs render off screen without taking the user's focus)
    SDL_WindowFlags wflags = SDL_WINDOW_METAL | SDL_WINDOW_RESIZABLE | SDL_WINDOW_HIGH_PIXEL_DENSITY;
    if (getenv("LARECOMP_HIDDEN")) wflags |= SDL_WINDOW_HIDDEN;
    window = SDL_CreateWindow("BOTW Recomp", win_w, win_h, wflags);
    // iOS sends SDL_EVENT_LOW_MEMORY on UIApplicationDidReceiveMemoryWarningNotification; the render thread purges
    // the snapshot copies at its next present (renderer_purge_caches). Installed once, before the game runs.
    SDL_AddEventWatch(low_memory_watch, NULL);
    if (!window) FATAL("SDL_CreateWindow: %s\n", SDL_GetError());
    rt_window_icon(window);
    // the Fullscreen setting applies from the start screen on (not only once the game runs); test windows stay windows
    if (g_settings.fullscreen && !getenv("LARECOMP_WINDOW") && !getenv("LARECOMP_HIDDEN")) SDL_SetWindowFullscreen(window, true);
    SDL_MetalView view = SDL_Metal_CreateView(window);
    layer = (__bridge CAMetalLayer *)SDL_Metal_GetLayer(view);
    dev = MTLCreateSystemDefaultDevice();
    // Hardware BC (BC1-BC7) sampling: Apple9+ (A17 Pro, M1 and newer). Older iPhones/iPads decode the blocks at
    // upload into ASTC / plain formats (runtime/nvn/metal/bc_fallback.h): RGBA8 everywhere is 2-8x their size, which a
    // 6 GB phone cannot hold. Every Apple Silicon Mac has BC. LARECOMP_NO_BC=1 tests the fallback on a Mac.
    g_bc_native = dev.supportsBCTextureCompression ? true : false;
    if (getenv("LARECOMP_NO_BC")) g_bc_native = false;
    if (getenv("LARECOMP_BC_NATIVE")) g_bc_native = atoi(getenv("LARECOMP_BC_NATIVE")) != 0;
    LOG("[metal] %s: BC textures %s\n", dev.name.UTF8String, g_bc_native ? "native" : "decoded at upload (no hardware BC)");
    layer.device = dev;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = getenv("LARECOMP_WINDOW_SHOT") ? NO : YES;
}

SDL_Window *ui_window(void) { return window; }
void *ui_metal_layer(void) { return (__bridge void *)layer; }
void *ui_metal_device(void) { return (__bridge void *)dev; }

int ui_run(void) {
    // The emulated vsync/timer threads need precise sleeps; App Nap timer coalescing
    // otherwise stretches 16ms sleeps to ~100ms whenever the window isn't frontmost.
    static id activity;
    if (!activity)
        activity = [[NSProcessInfo processInfo]
            beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical
                              reason:@"Game emulation"];
    ui_window_init();
    atomic_store(&ui_ready, true);
    for (;;) {
        if (rt_reboot_requested()) return rt_reboot_requested();  // (runtime/main.c tears the game down)
        SDL_Event e;
        while (SDL_WaitEventTimeout(&e, 16)) {
            if (e.type == SDL_EVENT_QUIT) { LOG("window closed\n"); exit(0); }
            if (input_user_blocked(&e)) continue;  // scripted test runs: the real keyboard / mouse / pads do nothing
            if (menu_handle_event(&e)) continue;
            input_handle_event(&e);
        }
        menu_apply_window_requests(window);
        int w, h;
        SDL_GetWindowSizeInPixels(window, &w, &h);
        layer.drawableSize = CGSizeMake(w, h);
    }
}
