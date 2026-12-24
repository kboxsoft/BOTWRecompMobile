// Executes recorded NVN command lists with Metal.
#include <pthread.h>
#include <dirent.h>
#include <unistd.h>
#import <Metal/Metal.h>
#include <mach/mach_time.h>
#include <stdlib.h>
#include <string.h>
#include <float.h>
#include <math.h>
#include <sys/stat.h>
#include <SDL3/SDL_timer.h>

#include "maxwell/shader.h"
#include "nvn.h"
#include "renderer.h"
#include "linear_wb.h"
#include "bindless.h"
#define BCF_IMPLEMENTATION
#include "bc_fallback.h"
#include "msl_fb_fetch.h"
#include "vulkan/effects.h"
#include "../settings.h"

// runtime/nvn/metal/metal.m: hardware BC format sampling (false on A14-A16 iPhones/iPads and the Simulator).
extern bool renderer_bc_native(void);
extern bool renderer_depth16_is_native(const NvnTexture *t);
static void bc_shadows_resolve(void);
static void bc_slot_remove(NvnTexture *t);

id<MTLTexture> renderer_metalfx_scene(id<MTLCommandBuffer> cb, id<MTLTexture> in, NSUInteger ow, NSUInteger oh);
int renderer_texture_group(NvnTexture *t);

static id<MTLDevice> dev;
static id<MTLCommandBuffer> cmdbuf;
static id<MTLRenderCommandEncoder> enc;
static id<MTLRenderPipelineState> clear_pipes[64];
static NSMutableDictionary<NSString *, id> *cache;
// (stats) GPU wait time by cause: 0 = guest fence (nvnSyncWait), 1 = full flush (CPU reads GPU results / ring), 2 = sync all
static uint64_t stat_wait_by[3], stat_wait_n[3];
static uint64_t stat_draws, stat_skipped, stat_passes, stat_dispatches, stat_wait_ns, stat_flushes, stat_feedback_copies;
static uint64_t stat_feedback_px;  // pixels copied for feedback snapshots (the average size says whether a pass break is 14 MB or 64 KB)
static uint64_t stat_fb_detour;   // feedback depth reads served by the attachment-free detour pass (no blit)
static uint64_t stat_fb_fetch;    // feedback color reads served in-tile via Metal [[color(K)]] (no blit, no pass break)
static double stat_gpu_s;
uint64_t g_gpu_total_ns;  // GPU time of all completed command buffers (dynamic resolution: output_scale.c)
// Union of completed renderer command buffers' [GPUStart, GPUEnd] intervals this stats window: the summed
// durations above double-count buffers the queue ran overlapping (submitted ahead under sync lag), so at a
// locked 60 fps the sum reads ~2x the frame time; the merged union is the GPU's actual busy time.
#define GPU_IV_MAX 8192
static double gpu_iv[GPU_IV_MAX][2];
static int gpu_iv_n;
static int gpu_iv_cmp(const void *a, const void *b) { double x = ((const double *)a)[0] - ((const double *)b)[0]; return x < 0 ? -1 : x > 0; }
// Record one completed command buffer's GPU interval (renderer_submit's buffers, upload batches, and from metal.m
// the present buffer: SMAA + MetalFX + present draw run there, and excluding them understated their cost).
void renderer_note_gpu_interval(double t0, double t1) {
    if (!(t1 > t0)) return;
    stat_gpu_s += t1 - t0;
    int iv = __atomic_fetch_add(&gpu_iv_n, 1, __ATOMIC_RELAXED);
    if (iv < GPU_IV_MAX) { gpu_iv[iv][0] = t0; gpu_iv[iv][1] = t1; }
}
static double gpu_union_s(void) {
    int n = gpu_iv_n;
    if (n > GPU_IV_MAX) n = GPU_IV_MAX;
    if (n <= 0) return 0;
    static double iv[GPU_IV_MAX][2];
    memcpy(iv, gpu_iv, sizeof(double) * 2 * (size_t)n);
    qsort(iv, (size_t)n, sizeof iv[0], gpu_iv_cmp);
    double total = 0, cs = iv[0][0], ce = iv[0][1];
    for (int i = 1; i < n; i++) {
        if (iv[i][0] > ce) { total += ce - cs; cs = iv[i][0]; ce = iv[i][1]; }
        else if (iv[i][1] > ce) ce = iv[i][1];
    }
    return total + (ce - cs);
}
// (forward: texture-lifetime cleanup and stats, defined further down)
static int g_views_live;
static uint32_t g_pass_written;  // attachments the current pass has written (renderer.m begin_pass/resolve_feedback)
static uint8_t g_pend_col_clear;
static MTLClearColor g_pend_col_val[8];
static bool g_pend_depth_clear;
static double g_pend_depth_val;
static bool g_pend_stencil_clear;
static uint32_t g_pend_stencil_val;
enum { UBO_INLINE_SLOTS = 1 << 16 };
static uint64_t ubo_inline[UBO_INLINE_SLOTS];  // block index + 1 (open addressing)
static uint32_t ubo_inline_count;
static uint64_t ubo_inline_min_blk = ~0ull, ubo_inline_max_blk = 0;
static void views_forget(void *base);
static void snapshot_views_forget(id<MTLTexture> c);
static NSMutableDictionary *g_snap_copies;
static NvnTexture *snap_tex[8];
static bool snap_ok[8];
static bool snap_fb_dirty[8];
static int snap_sc[8][4];  // [x0, y0, x1, y1] physical rect copied into snap_tex[i] (0,0,w,h = full)
static uint64_t op_counts[CMD_COUNT];
bool g_debug_frame;
void renderer_save_texture(id<MTLTexture> tex, const char *path);
void renderer_save_texture_alpha(id<MTLTexture> tex, const char *path);
static char stats_text[320];

// ------------------------------------------------------------------ state
typedef struct {
    NvnTexture *color[8];
    NvnTextureView cview[8];
    uint8_t has_cview[8];
    int ncolor;
    NvnTexture *depth;
    NvnTextureView dview;
    uint8_t has_dview;
} RtState;

typedef struct { uint64_t addr, size; } Range;

static struct {
    RtState rt;
    bool rt_dirty;
    NvnProgram *program;
    uint8_t blend[8][8];
    uint32_t channel_mask;
    uint8_t color_state[4], ds[8], ms[0x18], poly[4];
    bool depth_clamp;  // nvnCommandBufferSetDepthClamp: clamp instead of Metal's default clip
    float poly_offset[3];  // factor, units, clamp (nvnCommandBufferSetPolygonOffsetClamp)
    uint32_t attrib[16];
    int nattrib;
    uint32_t stream[16][2];
    int nstream;
    Range vbuf[16], ubuf[6][18], sbuf[6][16];
    uint64_t tex[6][32], img[6][8];
    NvnDescPool *tpool, *spool;
    float viewport[16][4];
    int32_t scissor[16][4];
    float depth_range[16][2];
    float blend_color[4];
    uint32_t stencil_ref[2], stencil_mask[2], stencil_vmask[2];
    bool prim_restart;
    uint32_t restart_index;
    uint64_t copy_row_stride, copy_image_stride;
} st;

extern uint32_t g_window_origin_lower_left_hack;
uint32_t nvn_window_origin(void);
bool renderer_origin_lower_left(void) { return nvn_window_origin() == 0; }

static double stat_compile_ms;  // time spent building shaders/pipelines (first-use stutter)
static int stat_compiles;
static inline double now_ms(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }
#define TIMED_COMPILE(expr) ({ double t0_ = now_ms(); __auto_type r_ = (expr); stat_compile_ms += now_ms() - t0_; stat_compiles++; r_; })

static void hitch_rebase_after_stats(void);

const char *renderer_stats(void) {
    static int dumps;
    if (dumps++ < 3) {
        LOG("[metal] command counts:");
        for (int i = 0; i < CMD_COUNT; i++) if (op_counts[i]) LOG(" %d:%llu", i, op_counts[i]);
        LOG("\n");
    }
    extern int g_tex_live;
    extern uint64_t g_tex_live_bytes;
    struct task_vm_info vmi;
    mach_msg_type_number_t vn = TASK_VM_INFO_COUNT;
    uint64_t foot = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmi, &vn) == KERN_SUCCESS ? vmi.phys_footprint : 0;
    double gpu_union = gpu_union_s() * 1000.0;
    gpu_iv_n = 0;
    snprintf(stats_text, sizeof stats_text, "%llu draws, %llu skipped, %llu passes, %llu dispatches, %llu flushes, gpu %.0fms gpuU %.0fms, wait %.0fms, compile %d/%.0fms, fbcopy %llu (%.2f MP avg) fbdet %llu fbfetch %llu | tex %d (%.0f MB) views %d snaps %lu mem %.0f MB | waits fence %.0fms/%llu flush %.0fms/%llu all %.0fms/%llu", stat_draws, stat_skipped,
             stat_passes, stat_dispatches, stat_flushes, stat_gpu_s * 1000.0, gpu_union, (double)stat_wait_ns / 1e6 * 125.0 / 3.0, stat_compiles, stat_compile_ms, stat_feedback_copies,
             stat_feedback_copies ? (double)stat_feedback_px / (double)stat_feedback_copies / 1e6 : 0.0, stat_fb_detour, stat_fb_fetch, g_tex_live, g_tex_live_bytes / 1048576.0, g_views_live, (unsigned long)(g_snap_copies ? g_snap_copies.count : 0), foot / 1048576.0, stat_wait_by[0] / 24e3, (unsigned long long)stat_wait_n[0], stat_wait_by[1] / 24e3, (unsigned long long)stat_wait_n[1], stat_wait_by[2] / 24e3, (unsigned long long)stat_wait_n[2]);
    stat_compiles = 0;
    stat_fb_detour = 0;
    stat_fb_fetch = 0;
    stat_feedback_copies = 0;
    stat_feedback_px = 0;
    stat_compile_ms = 0;
    stat_draws = stat_skipped = stat_passes = stat_dispatches = stat_flushes = stat_wait_ns = 0;
    memset(stat_wait_by, 0, sizeof stat_wait_by); memset(stat_wait_n, 0, sizeof stat_wait_n);
    stat_gpu_s = 0;
    hitch_rebase_after_stats();
    return stats_text;
}

static void st_defaults(void) {
    memset(&st, 0, sizeof st);
    for (int i = 0; i < 16; i++) {
        st.viewport[i][2] = 1280; st.viewport[i][3] = 720;
        st.scissor[i][2] = 16384; st.scissor[i][3] = 16384;
        st.depth_range[i][1] = 1.0f;
    }
    st.channel_mask = 0xFFFFFFFF;
    st.stencil_mask[0] = st.stencil_mask[1] = 0xFF;
    st.stencil_vmask[0] = st.stencil_vmask[1] = 0xFF;
    st.ds[1] = 1; st.ds[2] = 2;
    st.poly[1] = 1; st.poly[2] = 2;
    for (int i = 0; i < 8; i++) { st.blend[i][1] = 2; st.blend[i][2] = 1; st.blend[i][3] = 2; st.blend[i][4] = 1; st.blend[i][5] = 1; st.blend[i][6] = 1; }
}

void renderer_init(id<MTLDevice> d) {
    dev = d;
    cache = [NSMutableDictionary new];
    g_pass_written = 0;
    g_pend_col_clear = 0;
    g_pend_depth_clear = false;
    g_pend_stencil_clear = false;
    memset(ubo_inline, 0, sizeof ubo_inline);
    ubo_inline_count = 0; ubo_inline_min_blk = ~0ull; ubo_inline_max_blk = 0;
    st_defaults();
}

static int g_passes_in_cb;  // render passes encoded into the open command buffer (chunked commits)
static id<MTLCommandBuffer> cb(void) {
    if (!cmdbuf) cmdbuf = [renderer_queue() commandBuffer];
    return cmdbuf;
}

void renderer_texture_scale(NvnTexture *t, float *sx, float *sy);
void renderer_get_scale(float *sx, float *sy);
static float pass_sx = 1, pass_sy = 1;  // allocation scale of the current pass's attachments
bool renderer_texture_presented(NvnTexture *t);
// Widescreen UI: 2D draws into the swapchain image use a centred 16:9 region (uniform scale) instead of
// the stretched wide mapping. vp_* is the mapping for the current draw: physical = guest * s + off.
static float vp_sx = 1, vp_sy = 1, vp_ox = 0, vp_oy = 0;
static float tex_sc[2][64][2];          // per bound texture slot: allocation scale (for shaders' texel math)
static float tex_bias[2][64];           // per bound texture slot: the guest sampler's lod_bias (0: none/default sampler)
// LOD bias (item: restore guest bias + compensate the internal->display upscale). Metal samplers have no
// lodBias (Vulkan's mipLodBias carries the guest's), so translated fragment shaders add bias(rscale[i].z)
// to implicit samples, rscale[i].z = guest bias + upscale offset, rscale[i].w = the offset alone (added to
// explicit TEX bias). The offset is -log2(display/internal scene lines) for scene passes only: at 1x on a
// 1440p window the ratio is 1.6, i.e. -0.68. LARECOMP_LOD_BIAS_OFFSET=<f> overrides it (scene passes);
// LARECOMP_NO_LOD_BIAS=1 turns the shader-side bias() off entirely (translator).
static float g_display_ratio = 1.0f;    // drawable lines / internal scene lines (set per present by metal.m)
void renderer_set_display_ratio(float r) { if (r > 0.25f && r < 8.0f) g_display_ratio = r; }
static float lod_upscale_offset(void) {
    static int init;
    static float env_off;
    static bool env_set;
    if (!init) { init = 1; const char *e = getenv("LARECOMP_LOD_BIAS_OFFSET"); env_set = e != NULL; env_off = e ? (float)atof(e) : 0.0f; }
    if (env_set) return env_off;
    if (g_display_ratio <= 1.0f) return 0.0f;
    float o = -log2f(g_display_ratio);
    return o < -0.85f ? -0.85f : o;
}
// The scene composite's MetalFX output (scene_upscale_draw below; declared here for bind_textures).
static NvnTexture *scene_up_tex;
static id<MTLTexture> scene_up_img;
static uint64_t scene_up_frame;  // frame in which scene_up_img was last set (present-time latch, below)
static float scene_up_sx = 1, scene_up_sy = 1;
static int scene_up_out_gw, scene_up_out_gh;  // RS_OUT guest size tagged with out-sc
static uint32_t scene_up_bound_mask;  // frag slots that actually sampled scene_up_img this draw
static int scene_up_same_size;  // 1: same-size upblit (Match); 0: MetalFX upscale
static NSUInteger scene_up_in_w, scene_up_in_h, scene_up_out_w, scene_up_out_h;
static int scene_out_cbuf_patch;  // Match/light-FX: rewrite docked 1600 res cbuf → out 1920
static uint32_t tex_wh[2][64][2];       // per bound texture slot: guest size
#define RSCALE_BUFFER_INDEX 18

static int debug_pass_no;
static id<MTLTexture> debug_pass_tex;
static id<MTLTexture> debug_pass_depth;
static uint32_t debug_pass_dfmt;
void renderer_submit(void);
extern bool renderer_format_guest_copy(uint32_t f, uint32_t bpb);
static bool linear_wb_on(void) {
    static int on = -1;
    if (on < 0) on = getenv("LARECOMP_NO_WRITEBACK") == NULL &&
                    (!getenv("LARECOMP_WB_LINEAR") || atoi(getenv("LARECOMP_WB_LINEAR")) != 0);
    return on;
}
static bool linear_wb_eligible(NvnTexture *t) {
    if (!linear_wb_on() || !t || !t->addr || !(t->flags & 0x50)) return false;
    if (t->levels > 1 || t->layout.layers > 1 || t->samples > 1 || t->depth > 1) return false;
    const FormatInfo *fi = t->layout.fmt;
    if (!fi || !fi->bpb || fi->bw != 1 || fi->bh != 1 || fi->bpb == 3) return false;
    return renderer_format_guest_copy(t->format, fi->bpb);
}
static uint64_t linear_rt_pitch(NvnTexture *t, uint64_t row) {
    extern uint64_t nvn_linear_rt_pitch(uint64_t row_bytes);
    return metal_linear_pitch(t->flags, t->stride, nvn_linear_rt_pitch(row));
}
static void linear_writeback(void) {
    NvnTexture *wb[9];
    int n = 0;
    for (int i = 0; i < st.rt.ncolor && i < 8; i++)
        if (linear_wb_eligible(st.rt.color[i])) wb[n++] = st.rt.color[i];
    if (linear_wb_eligible(st.rt.depth)) wb[n++] = st.rt.depth;
    if (!n) return;
    static int wb_sync = -1;
    if (wb_sync < 0) wb_sync = getenv("LARECOMP_WB_SYNC") != NULL;
    static int log_n = -1;
    if (log_n < 0) log_n = getenv("LARECOMP_LOG_WRITEBACK") ? atoi(getenv("LARECOMP_LOG_WRITEBACK")) : 0;
    id<MTLCommandBuffer> c = cb();
    id<MTLBlitCommandEncoder> blit = [c blitCommandEncoder];
    struct { NvnTexture *t; uint64_t addr; id<MTLBuffer> buf; uint32_t row, h; uint64_t pitch, size; } e[9];
    memset(e, 0, sizeof e);
    int n_staged = 0;
    for (int k = 0; k < n; k++) {
        NvnTexture *t = wb[k];
        const FormatInfo *fi = t->layout.fmt;
        LevelLayout l = tegra_level(&t->layout, 0);
        uint32_t row = l.wb * fi->bpb;
        uint64_t pitch = linear_rt_pitch(t, row);
        uint64_t size = (uint64_t)row * l.hb;
        if (!pitch || pitch < row) continue;
        id<MTLTexture> tex = renderer_texture(t, nil, true);
        NSUInteger cw = MIN((NSUInteger)t->width, tex.width), ch = MIN((NSUInteger)t->height, tex.height);
        uint64_t align = fi->bpb > 4 ? fi->bpb : 4;
        uint64_t total_dst = pitch * (uint64_t)ch;
        bool direct = !wb_sync && g_guest_buffer && t->addr >= HEAP_BASE &&
                      t->addr + total_dst <= HEAP_BASE + HEAP_MAX &&
                      ((t->addr - HEAP_BASE) % align) == 0 && (pitch % align) == 0 &&
                      pitch <= 0x7FFFFFFFull && total_dst <= 0x7FFFFFFFull;
        if (direct) {
            [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                        sourceSize:MTLSizeMake(cw, ch, 1)
                          toBuffer:g_guest_buffer destinationOffset:(NSUInteger)(t->addr - HEAP_BASE)
                destinationBytesPerRow:(NSUInteger)pitch destinationBytesPerImage:(NSUInteger)total_dst];
            if (log_n > 0 && log_n-- > 0)
                LOG("[metal] linear write-back (direct) %ux%u f%#x flags %#x at %llx (%u bytes/row, pitch %llu)\n",
                    t->width, t->height, t->format, t->flags, (unsigned long long)t->addr, row, (unsigned long long)pitch);
            continue;
        }
        e[n_staged].t = t; e[n_staged].addr = t->addr; e[n_staged].row = row; e[n_staged].h = (uint32_t)ch;
        e[n_staged].pitch = pitch; e[n_staged].size = size;
        e[n_staged].buf = [dev newBufferWithLength:(NSUInteger)size options:MTLResourceStorageModeShared];
        [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                    sourceSize:MTLSizeMake(cw, ch, 1)
                      toBuffer:e[n_staged].buf destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:size];
        n_staged++;
    }
    [blit endEncoding];
    if (!n_staged) return;  // all direct GPU blits into g_guest_buffer: zero flush, zero waitUntilCompleted!
    if (wb_sync) {
        renderer_submit();
        [c waitUntilCompleted];
        for (int k = 0; k < n_staged; k++) {
            if (!e[k].addr || !e[k].buf) continue;
            uint8_t *dst = (uint8_t *)(uintptr_t)e[k].addr;
            const uint8_t *src = (const uint8_t *)e[k].buf.contents;
            if (!metal_linear_rows_copy(dst, e[k].pitch, src, e[k].row, e[k].h)) continue;
            if (log_n > 0 && log_n-- > 0)
                LOG("[metal] linear write-back %ux%u f%#x flags %#x at %llx (%u bytes/row, pitch %llu)\n",
                    e[k].t->width, e[k].t->height, e[k].t->format, e[k].t->flags, (unsigned long long)e[k].addr,
                    e[k].row, (unsigned long long)e[k].pitch);
        }
    } else {
        // Async staging copy on GPU completion: avoids stalling the render thread.
        for (int k = 0; k < n_staged; k++) {
            uint64_t daddr = e[k].addr, pitch = e[k].pitch;
            uint32_t row = e[k].row, h = e[k].h;
            id<MTLBuffer> sbuf = e[k].buf;
            if (!daddr || !sbuf) continue;
            [c addCompletedHandler:^(id<MTLCommandBuffer> done) {
                (void)done;
                metal_linear_rows_copy((uint8_t *)(uintptr_t)daddr, pitch, (const uint8_t *)sbuf.contents, row, h);
            }];
        }
    }
}

static id<MTLTexture> g_depth_decomp_tmp;
// Depth attached to the live encoder (st.rt.depth at end_pass may already be the *next* RT after SET_RENDER_TARGETS).
static NvnTexture *g_enc_depth;
static uint32_t g_enc_depth_fmt;
static bool g_enc_depth_wrote;
// Scene 0x34 was Store'd this frame (enc-split/barrier). Subsequent LE can see TBDR depth
// slightly closer than the regenerating frag Z and reject — see gbuf LE bias below.
static bool g_scene_depth_stored;
static NvnTexture *g_enc_colors[8];
static int g_enc_ncolor;
static NvnTexture *g_light_wrt[8];
static uint64_t g_cur_fs_hash;  // last bound FS hash (draw)

// ---- Hitch log. A present that comes LARECOMP_HITCH_MS (default 50; 0: off) or more after the last one logs what the
// renderer did in that frame, in the frame before (the baseline) and in the frame after (GPU time is counted when a
// command buffer completes, so the hitch frame's own GPU work mostly lands there): draws, passes and the big ones (>= 1
// MP: on a tile GPU each one stores its attachments and, with Load, reads them back), feedback copies and depth
// detours with the FS that caused them, compiles, CPU waits on the GPU, GPU time, textures created. Compare the
// "before" and "HITCH" rows: what the hit adds shows as extra rows / larger counts.
#define HITCH_FB 10
#define HITCH_BP 24
typedef struct {
    uint64_t frame;
    double gap_ms;
    uint64_t draws, skipped, passes, dispatches, flushes, fbcopies, fbpx, fbdet, wait_ticks;
    int compiles, tex_new, bigpasses, nfb, nbp;
    double compile_ms, gpu_ms;
    struct { uint64_t fs; uint32_t w, h, px; uint8_t depth, detour; } fb[HITCH_FB];
    struct { uint64_t fs; uint32_t w, h; uint8_t loads, ncol; } bp[HITCH_BP];
} HitchRow;
static HitchRow hitch_cur, hitch_prev;
static struct {
    uint64_t draws, skipped, passes, dispatches, flushes, fbcopies, fbpx, fbdet, wait_ticks;
    int compiles, tex;
    double compile_ms, gpu_s;
} hitch_base;

static void hitch_note_fb(NvnTexture *t, uint64_t px, bool depth, bool detour) {
    HitchRow *r = &hitch_cur;
    if (r->nfb >= HITCH_FB) return;
    r->fb[r->nfb].fs = g_cur_fs_hash;
    r->fb[r->nfb].w = t ? t->width : 0;
    r->fb[r->nfb].h = t ? t->height : 0;
    r->fb[r->nfb].px = (uint32_t)px;
    r->fb[r->nfb].depth = depth;
    r->fb[r->nfb].detour = detour;
    r->nfb++;
}

static void hitch_note_pass(MTLRenderPassDescriptor *rp, int pw, int ph) {
    if ((int64_t)pw * ph < 1000000) return;
    HitchRow *r = &hitch_cur;
    r->bigpasses++;
    if (r->nbp >= HITCH_BP) return;
    int loads = 0, ncol = 0;
    for (int i = 0; i < 8; i++) {
        if (!rp.colorAttachments[i].texture) continue;
        ncol++;
        if (rp.colorAttachments[i].loadAction == MTLLoadActionLoad) loads++;
    }
    if (rp.depthAttachment.texture && rp.depthAttachment.loadAction == MTLLoadActionLoad) loads++;
    if (rp.stencilAttachment.texture && rp.stencilAttachment.loadAction == MTLLoadActionLoad) loads++;
    r->bp[r->nbp].fs = g_cur_fs_hash;
    r->bp[r->nbp].w = (uint32_t)pw;
    r->bp[r->nbp].h = (uint32_t)ph;
    r->bp[r->nbp].loads = (uint8_t)loads;
    r->bp[r->nbp].ncol = (uint8_t)ncol;
    r->nbp++;
}

// renderer_stats zeroed the window counters: the next frame's deltas start from 0
static void hitch_rebase_after_stats(void) {
    hitch_base.draws = hitch_base.skipped = hitch_base.passes = hitch_base.dispatches = hitch_base.flushes = 0;
    hitch_base.fbcopies = hitch_base.fbpx = hitch_base.fbdet = hitch_base.wait_ticks = 0;
    hitch_base.compiles = 0;
    hitch_base.compile_ms = 0;
    hitch_base.gpu_s = 0;
}

static void hitch_print(const char *tag, const HitchRow *r) {
    LOG("[hitch] %-6s frame %llu gap %.0f ms | draws %llu skipped %llu passes %llu (big %d) dispatches %llu flushes %llu | "
        "fbcopy %llu (%.2f MP) detour %llu | compile %d/%.0f ms | cpu wait %.1f ms | gpu %.1f ms | tex %+d\n",
        tag, (unsigned long long)r->frame, r->gap_ms, (unsigned long long)r->draws, (unsigned long long)r->skipped,
        (unsigned long long)r->passes, r->bigpasses, (unsigned long long)r->dispatches, (unsigned long long)r->flushes,
        (unsigned long long)r->fbcopies, r->fbpx / 1e6, (unsigned long long)r->fbdet, r->compiles, r->compile_ms,
        r->wait_ticks / 1e6 * 125.0 / 3.0, r->gpu_ms, r->tex_new);
    for (int i = 0; i < r->nfb; i++)
        LOG("[hitch]          %s %s %ux%u %.2f MP fs %016llx\n", r->fb[i].detour ? "detour" : "fbcopy",
            r->fb[i].depth ? "DEPTH" : "COLOR", r->fb[i].w, r->fb[i].h, r->fb[i].px / 1e6, (unsigned long long)r->fb[i].fs);
    for (int i = 0; i < r->nbp; i++)
        LOG("[hitch]          pass %ux%u %d color, %d loaded, fs %016llx\n", r->bp[i].w, r->bp[i].h, r->bp[i].ncol,
            r->bp[i].loads, (unsigned long long)r->bp[i].fs);
}

// Called by metal.m at each present (render thread) with the time since the previous present.
void renderer_hitch_frame(uint64_t frame, double gap_ms) {
    // (unset: 2.5 frame periods at the current target, at least 40 ms - two dropped frames at 60 fps, one at 30)
    static int env_thr = -2;
    if (env_thr == -2) { const char *e = getenv("LARECOMP_HITCH_MS"); env_thr = e ? atoi(e) : -1; }
    int thr = env_thr;
    if (thr < 0) {
        extern uint64_t framepace_period_ns(void);
        thr = (int)(framepace_period_ns() * 2.5 / 1e6);
        if (thr < 40) thr = 40;
    }
    extern int g_tex_live;
    HitchRow *r = &hitch_cur;
    int compiles = __atomic_load_n(&stat_compiles, __ATOMIC_RELAXED);
    double compile_ms = stat_compile_ms, gpu_s = stat_gpu_s;
    r->frame = frame;
    r->gap_ms = gap_ms;
    r->draws = stat_draws - hitch_base.draws;
    r->skipped = stat_skipped - hitch_base.skipped;
    r->passes = stat_passes - hitch_base.passes;
    r->dispatches = stat_dispatches - hitch_base.dispatches;
    r->flushes = stat_flushes - hitch_base.flushes;
    r->fbcopies = stat_feedback_copies - hitch_base.fbcopies;
    r->fbpx = stat_feedback_px - hitch_base.fbpx;
    r->fbdet = stat_fb_detour - hitch_base.fbdet;
    r->wait_ticks = stat_wait_ns - hitch_base.wait_ticks;
    r->compiles = compiles - hitch_base.compiles;
    r->compile_ms = compile_ms - hitch_base.compile_ms;
    r->gpu_ms = (gpu_s - hitch_base.gpu_s) * 1000.0;
    r->tex_new = g_tex_live - hitch_base.tex;
    if (r->compiles < 0) r->compiles = 0;
    if (r->compile_ms < 0) r->compile_ms = 0;
    if (r->gpu_ms < 0) r->gpu_ms = 0;
    hitch_base.draws = stat_draws;
    hitch_base.skipped = stat_skipped;
    hitch_base.passes = stat_passes;
    hitch_base.dispatches = stat_dispatches;
    hitch_base.flushes = stat_flushes;
    hitch_base.fbcopies = stat_feedback_copies;
    hitch_base.fbpx = stat_feedback_px;
    hitch_base.fbdet = stat_fb_detour;
    hitch_base.wait_ticks = stat_wait_ns;
    hitch_base.compiles = compiles;
    hitch_base.compile_ms = compile_ms;
    hitch_base.gpu_s = gpu_s;
    hitch_base.tex = g_tex_live;
    static bool after;
    static int nlogged;
    static uint64_t last_logged;
    if (thr > 0) {
        if (after) {
            hitch_print("after", r);
            after = false;
        } else if (gap_ms >= thr && frame > 300 && nlogged < 1000 && frame - last_logged >= 30) {
            nlogged++;
            last_logged = frame;
            extern const char *game_level_name(void);
            LOG("[hitch] ---- %.0f ms frame (threshold %d ms), level %s ----\n", gap_ms, thr, game_level_name());
            hitch_print("before", &hitch_prev);
            hitch_print("HITCH", r);
            after = true;
        }
    }
    hitch_prev = *r;
    memset(&hitch_cur, 0, sizeof hitch_cur);
}
static uint64_t g_depth_write_seq;  // bumped whenever any depth attachment/texture is written or cleared
uint64_t renderer_present_count(void);  // metal.m total_frames
// Guest color slot -> metal attachment index for sticky encoder (identity: g_rt_remap[i]=i).
static uint8_t g_rt_remap[8] = {0, 1, 2, 3, 4, 5, 6, 7};
static void rt_remap_identity(void) {
    for (int i = 0; i < 8; i++) g_rt_remap[i] = (uint8_t)i;
}



// Count pure-black 32×32 tiles (mean RGB < 1/255) on an RGBA8/similar texture — TBDR hole detector.
// Content bbox of non-near-black pixels (metal pixels). Uses same blit path as count_black32.
static void metal_content_bbox(id<MTLTexture> src, int *x0, int *y0, int *x1, int *y1, float *mean_out) {
    *x0 = *y0 = 0; *x1 = *y1 = -1; if (mean_out) *mean_out = 0;
    if (!src) return;
    NSUInteger w = src.width, h = src.height;
    if (w < 32 || h < 32 || w * h > 4096ull * 4096ull) return;
    MTLPixelFormat pf = src.pixelFormat;
    if (pf != MTLPixelFormatRGBA8Unorm && pf != MTLPixelFormatRGBA8Unorm_sRGB &&
        pf != MTLPixelFormatBGRA8Unorm && pf != MTLPixelFormatBGRA8Unorm_sRGB)
        return;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> tmp = [dev newTextureWithDescriptor:d];
    if (!tmp) return;
    id<MTLCommandBuffer> c = [renderer_queue() commandBuffer];
    id<MTLBlitCommandEncoder> bl = [c blitCommandEncoder];
    [bl copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(w, h, 1) toTexture:tmp destinationSlice:0 destinationLevel:0
     destinationOrigin:MTLOriginMake(0, 0, 0)];
    [bl endEncoding];
    [c commit];
    [c waitUntilCompleted];
    NSUInteger bpr = w * 4;
    uint8_t *px = (uint8_t *)malloc(bpr * h);
    if (!px) return;
    [tmp getBytes:px bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    const int tw = 32, th = 32;
    int nx = (int)((w + tw - 1) / tw), ny = (int)((h + th - 1) / th);
    double sum = 0;
    int minx = nx, miny = ny, maxx = -1, maxy = -1;
    for (int ty = 0; ty < ny; ty++) {
        for (int tx = 0; tx < nx; tx++) {
            NSUInteger x = (NSUInteger)tx * tw, y = (NSUInteger)ty * th;
            NSUInteger x2 = x + tw; if (x2 > w) x2 = w;
            NSUInteger y2 = y + th; if (y2 > h) y2 = h;
            unsigned long acc = 0; int n = 0;
            for (NSUInteger yy = y; yy < y2; yy++)
                for (NSUInteger xx = x; xx < x2; xx++) {
                    uint8_t *p = px + yy * bpr + xx * 4;
                    acc += p[0] + p[1] + p[2]; n++;
                }
            float m = n ? (float)acc / (float)(n * 3) : 0;
            sum += m;
            if (m > 12.f) {
                if (tx < minx) minx = tx; if (ty < miny) miny = ty;
                if (tx > maxx) maxx = tx; if (ty > maxy) maxy = ty;
            }
        }
    }
    free(px);
    if (mean_out) *mean_out = (float)(sum / (nx * ny));
    if (maxx >= 0) {
        *x0 = minx * tw; *y0 = miny * th;
        *x1 = (maxx + 1) * tw - 1; if (*x1 >= (int)w) *x1 = (int)w - 1;
        *y1 = (maxy + 1) * th - 1; if (*y1 >= (int)h) *y1 = (int)h - 1;
    }
}

static int count_black32(id<MTLTexture> src) {
    if (!src || src.width < 32 || src.height < 32) return -1;
    NSUInteger w = src.width, h = src.height;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                 width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> tmp = [dev newTextureWithDescriptor:d];
    id<MTLCommandBuffer> c = [renderer_queue() commandBuffer];
    id<MTLBlitCommandEncoder> b = [c blitCommandEncoder];
    [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
            sourceSize:MTLSizeMake(w, h, 1) toTexture:tmp destinationSlice:0 destinationLevel:0
     destinationOrigin:MTLOriginMake(0, 0, 0)];
    [b endEncoding];
    [c commit];
    [c waitUntilCompleted];
    NSUInteger bpr = w * 4;
    uint8_t *px = (uint8_t *)malloc(bpr * h);
    if (!px) return -1;
    [tmp getBytes:px bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    int holes = 0;
    for (NSUInteger y = 0; y + 32 <= h; y += 32) {
        for (NSUInteger x = 0; x + 32 <= w; x += 32) {
            uint32_t sum = 0;
            for (NSUInteger j = 0; j < 32; j++)
                for (NSUInteger i = 0; i < 32; i++) {
                    uint8_t *p = px + (y + j) * bpr + (x + i) * 4;
                    sum += p[0] + p[1] + p[2];
                }
            if (sum < 32 * 32) holes++;  // essentially all zeros
        }
    }
    free(px);
    return holes;
}

// Blit HDR/unorm half-res light to shared RGBA32Float, write .f32 raw + auto-exposed PNG.
static bool dump_light_float(id<MTLTexture> src, const char *dir, int idx, uint32_t gw, uint32_t gh, uint32_t gfmt) {
    if (!src || !dir) return false;
    NSUInteger w = src.width, h = src.height;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float
                                                                                 width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> dst = [dev newTextureWithDescriptor:d];
    id<MTLCommandBuffer> cbb = [renderer_queue() commandBuffer];
    // Fullscreen copy via present-like pipeline but float target
    static id<MTLRenderPipelineState> fpipe;
    static id<MTLLibrary> flib;
    if (!fpipe) {
        const char *src_msl =
            "#include <metal_stdlib>\nusing namespace metal;\n"
            "struct VOut { float4 p [[position]]; float2 uv; };\n"
            "vertex VOut vs(uint vid [[vertex_id]]) {\n"
            "  float2 uv = float2((vid << 1) & 2, vid & 2); VOut o; o.uv = uv; o.p = float4(uv * 2 - 1, 0, 1); o.p.y *= -1; return o; }\n"
            "fragment float4 fs(VOut i [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {\n"
            "  return float4(tex.sample(s, i.uv));\n}\n";
        flib = [dev newLibraryWithSource:@(src_msl) options:nil error:nil];
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [flib newFunctionWithName:@"vs"];
        pd.fragmentFunction = [flib newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
        fpipe = [dev newRenderPipelineStateWithDescriptor:pd error:nil];
    }
    static id<MTLSamplerState> near_s;
    if (!near_s) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        near_s = [dev newSamplerStateWithDescriptor:sd];
    }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cbb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:fpipe];
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentSamplerState:near_s atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    [cbb commit];
    [cbb waitUntilCompleted];
    size_t n = (size_t)w * h * 4;
    float *px = (float *)malloc(n * sizeof(float));
    [dst getBytes:px bytesPerRow:w * 16 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    float mx = 0, sum = 0; size_t nnz = 0;
    for (size_t i = 0; i < (size_t)w * h; i++) {
        float r = px[i * 4], g = px[i * 4 + 1], b = px[i * 4 + 2];
        float m = r > g ? (r > b ? r : b) : (g > b ? g : b);
        if (m > mx) mx = m;
        if (r != 0 || g != 0 || b != 0) { sum += r + g + b; nnz++; }
    }
    if (mx < 1e-7f && nnz == 0) {
        free(px);
        LOG("[dump-light] skip empty %ux%u f%#x #%d\n", gw, gh, gfmt, idx);
        return false;
    }
    char rawp[256], ppmp[256];
    snprintf(rawp, sizeof rawp, "%s/light_wrt_%ux%u_f%#x_%d.f32", dir, gw, gh, gfmt, idx);
    snprintf(ppmp, sizeof ppmp, "%s/light_wrt_%ux%u_f%#x_%d.ppm", dir, gw, gh, gfmt, idx);
    FILE *rf = fopen(rawp, "wb");
    if (rf) { fwrite(px, 4, n, rf); fclose(rf); }
    float scale = mx > 1e-6f ? (1.0f / mx) : 1.0f;
    if (scale > 100.f) scale = 100.f;
    FILE *pf = fopen(ppmp, "wb");
    if (pf) {
        fprintf(pf, "P6\n%zu %zu\n255\n", (size_t)w, (size_t)h);
        for (size_t i = 0, pxi = 0; i < (size_t)w * h; i++, pxi += 4) {
            float r = px[pxi] * scale, g = px[pxi + 1] * scale, b = px[pxi + 2] * scale;
            if (r < 0) r = 0; if (g < 0) g = 0; if (b < 0) b = 0;
            if (r > 1) r = 1; if (g > 1) g = 1; if (b > 1) b = 1;
            uint8_t rgb[3] = {(uint8_t)(r * 255.f), (uint8_t)(g * 255.f), (uint8_t)(b * 255.f)};
            fwrite(rgb, 1, 3, pf);
        }
        fclose(pf);
    }
    free(px);
    LOG("[dump-light] wrt %s max=%.5g nnz=%zu/%zu expose=%.4g raw=%s\n", ppmp, mx, nnz, (size_t)w * h, scale, rawp);
    return true;
}


// Fill pure-black 32×32 tiles in scene gbuf RGBA8 by copying mean RGB from a 4-neighbor.
// CPU path: Metal read_write on RGBA8Unorm did not update tiles (black32 unchanged). Sync cost only on holey Stores.
// LARECOMP_NO_GBUF_HOLE_FILL=1 disables the caller.
static void gbuf_hole_fill(id<MTLTexture> src) {
    if (!src) return;
    NSUInteger w = src.width, h = src.height;
    if (w < 64 || h < 64) return;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                 width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> tmp = [dev newTextureWithDescriptor:d];
    id<MTLCommandBuffer> c = [renderer_queue() commandBuffer];
    id<MTLBlitCommandEncoder> b = [c blitCommandEncoder];
    [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
            sourceSize:MTLSizeMake(w, h, 1) toTexture:tmp destinationSlice:0 destinationLevel:0
     destinationOrigin:MTLOriginMake(0, 0, 0)];
    [b endEncoding];
    [c commit];
    [c waitUntilCompleted];
    NSUInteger bpr = w * 4;
    uint8_t *px = (uint8_t *)malloc(bpr * h);
    if (!px) return;
    [tmp getBytes:px bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    int tw = (int)(w / 32), th = (int)(h / 32);
    uint8_t *hole = (uint8_t *)calloc((size_t)tw * th, 1);
    uint32_t *mean = (uint32_t *)calloc((size_t)tw * th, sizeof(uint32_t));  // packed RGB mean
    if (!hole || !mean) { free(px); free(hole); free(mean); return; }
    for (int ty = 0; ty < th; ty++) {
        for (int tx = 0; tx < tw; tx++) {
            uint32_t s0 = 0, s1 = 0, s2 = 0;
            int black = 1;
            for (int j = 0; j < 32; j++)
                for (int i = 0; i < 32; i++) {
                    uint8_t *p = px + (size_t)(ty * 32 + j) * bpr + (size_t)(tx * 32 + i) * 4;
                    s0 += p[0]; s1 += p[1]; s2 += p[2];
                    if (p[0] | p[1] | p[2]) black = 0;
                }
            hole[ty * tw + tx] = (uint8_t)black;
            mean[ty * tw + tx] = ((s0 / 1024) << 16) | ((s1 / 1024) << 8) | (s2 / 1024);
        }
    }
    int filled = 0;
    int dirs[4][2] = {{-1, 0}, {1, 0}, {0, -1}, {0, 1}};
    for (int ty = 0; ty < th; ty++) {
        for (int tx = 0; tx < tw; tx++) {
            if (!hole[ty * tw + tx]) continue;
            uint32_t m = 0;
            int got = 0;
            for (int d = 0; d < 4 && !got; d++) {
                int nx = tx + dirs[d][0], ny = ty + dirs[d][1];
                if (nx < 0 || ny < 0 || nx >= tw || ny >= th) continue;
                if (hole[ny * tw + nx]) continue;
                m = mean[ny * tw + nx];
                got = 1;
            }
            if (!got) continue;
            uint8_t r = (m >> 16) & 255, g = (m >> 8) & 255, b8 = m & 255;
            for (int j = 0; j < 32; j++)
                for (int i = 0; i < 32; i++) {
                    uint8_t *p = px + (size_t)(ty * 32 + j) * bpr + (size_t)(tx * 32 + i) * 4;
                    p[0] = r; p[1] = g; p[2] = b8; p[3] = 255;
                }
            hole[ty * tw + tx] = 0;
            mean[ty * tw + tx] = m;
            filled++;
        }
    }
    if (filled > 0) {
        [tmp replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px bytesPerRow:bpr];
        id<MTLCommandBuffer> c2 = [renderer_queue() commandBuffer];
        id<MTLBlitCommandEncoder> b2 = [c2 blitCommandEncoder];
        [b2 copyFromTexture:tmp sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                sourceSize:MTLSizeMake(w, h, 1) toTexture:src destinationSlice:0 destinationLevel:0
         destinationOrigin:MTLOriginMake(0, 0, 0)];
        [b2 endEncoding];
        [c2 commit];
        [c2 waitUntilCompleted];
    }
    free(px); free(hole); free(mean);
}

static void begin_pass(void);
static inline void flush_pending_clears(void) {
    if (g_pend_col_clear || g_pend_depth_clear || g_pend_stencil_clear) begin_pass();
}

static bool g_barrier_in_pass;     // CMD_BARRIER deferred after an in-tile fb-fetch draw
static bool g_last_draw_fb_fetch;  // true only when the immediately preceding draw in this pass used fb-fetch

static void end_pass(void) {
    g_barrier_in_pass = false;
    g_last_draw_fb_fetch = false;
    flush_pending_clears();
    // Decompress the depth that belonged to the encoder being closed — not st.rt.depth (often already retargeted).
    NvnTexture *dtex = (g_enc_depth_wrote && g_enc_depth_fmt == 0x34) ? g_enc_depth : NULL;
    static int decomp = -1;
    if (decomp < 0) {
        // When allowGPUOptimizedContents=NO on depth (default), depth is already uncompressed: a double-blit
        // roundtrip on small 0x34 targets is pure overhead. Enable with LARECOMP_DEPTH_DECOMPRESS=1 or OPT_DEPTH=1.
        if (getenv("LARECOMP_NO_DEPTH_DECOMPRESS")) decomp = 0;
        else decomp = (getenv("LARECOMP_OPT_DEPTH") != NULL || getenv("LARECOMP_DEPTH_DECOMPRESS") != NULL) ? 1 : 0;
    }
    if (enc) {
        [enc endEncoding];
        enc = nil;
        if (decomp && dtex) {
            id<MTLTexture> src = renderer_texture(dtex, nil, true);
            // Bit-exact Depth32→Depth32 via a private depth temp (R32 roundtrip can quantize and hurt Equal).
            if (src && src.pixelFormat == MTLPixelFormatDepth32Float) {
                // Scene-sized 0x34: mid-gbuf enc-split roundtrip *amplified* 32×32 slot3 holes under
                // scene scale (51 vs 15 with decomp off). Soft Equal has its own snapshot blit.
                // Opt in with LARECOMP_DEPTH_DECOMPRESS_SCENE=1. Small depths still decomp by default.
                bool scene = src.width >= 640 && src.height >= 360;
                static int scene_decomp = -1;
                if (scene_decomp < 0) scene_decomp = getenv("LARECOMP_DEPTH_DECOMPRESS_SCENE") != NULL;
                if (scene && !scene_decomp) {
                    static int skiplog;
                    if (skiplog < 8) {
                        skiplog++;
                        LOG("[depth-decomp] skip scene %ux%u (set DEPTH_DECOMPRESS_SCENE=1 to force)\n",
                            (unsigned)src.width, (unsigned)src.height);
                    }
                } else {
                if (!g_depth_decomp_tmp || g_depth_decomp_tmp.width != src.width || g_depth_decomp_tmp.height != src.height
                    || g_depth_decomp_tmp.pixelFormat != MTLPixelFormatDepth32Float) {
                    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                                 width:src.width height:src.height mipmapped:NO];
                    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                    d.storageMode = MTLStorageModePrivate;
                    d.allowGPUOptimizedContents = NO;
                    g_depth_decomp_tmp = [dev newTextureWithDescriptor:d];
                }
                id<MTLBlitCommandEncoder> b = [cb() blitCommandEncoder];
                [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                        sourceSize:MTLSizeMake(src.width, src.height, 1) toTexture:g_depth_decomp_tmp destinationSlice:0
                 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [b copyFromTexture:g_depth_decomp_tmp sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                        sourceSize:MTLSizeMake(src.width, src.height, 1) toTexture:src destinationSlice:0
                 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [b endEncoding];
                static int dlog, dlog_big;
                if (src.width >= 640) {
                    if (dlog_big < 24) {
                        dlog_big++;
                        LOG("[depth-decomp] %ux%u 0x34 scene roundtrip\n", (unsigned)src.width, (unsigned)src.height);
                    }
                } else if (dlog < 4) {
                    dlog++;
                    LOG("[depth-decomp] %ux%u 0x34 roundtrip\n", (unsigned)src.width, (unsigned)src.height);
                }
                }
            }
        }
        // Color decompress half-res light RTs after Store (TBDR color compression → blocky upsample). Opt-in: the
        // blocks came from duplicate MRT attachments (deduplicated in begin_pass), and a copy-and-back of every
        // half-res target per pass costs a large share of the frame.
        static int cdecomp = -1;
        if (cdecomp < 0) cdecomp = getenv("LARECOMP_COLOR_DECOMPRESS") ? 1 : 0;
        if (cdecomp) {
            static id<MTLTexture> ctmp;
            NvnTexture *list[16];
            int nlist = 0;
            for (int i = 0; i < g_enc_ncolor && nlist < 16; i++)
                if (g_enc_colors[i] && (g_pass_written & (1u << i))) list[nlist++] = g_enc_colors[i];
            for (int i = 0; i < 8 && nlist < 16; i++)
                if (g_light_wrt[i]) list[nlist++] = g_light_wrt[i];
            for (int i = 0; i < nlist; i++) {
                NvnTexture *ct = list[i];
                if (!ct) continue;
                bool half = (ct->width == 640 && ct->height == 360) || (ct->width == 800 && ct->height == 450) ||
                            (ct->width == 320 && ct->height == 180);
                bool full_gbuf = g_enc_ncolor >= 6 &&
                    ((ct->width == 1600 && ct->height == 900) || (ct->width == 1280 && ct->height == 720));
                bool hdr = ct->format == 0x29 || ct->format == 0x3f || ct->format == 0x2e || ct->format == 0x25 ||
                           ct->format == 0x38;
                // Half-res always; full-res only when closing a wide G-buffer encoder (6→1 Store path).
                // (Tried scene RGBA8 always-decomp: fps~10 and present source went black — reverted.)
                bool opt_rgba8 = getenv("LARECOMP_OPT_RGBA8") != NULL;
                bool rgba_unopt = !opt_rgba8 && (ct->format == 0x25 || ct->format == 0x38) && ct->width >= 640 && ct->height >= 360;
                if (!(half || full_gbuf) || !hdr || rgba_unopt) continue;
                id<MTLTexture> src = renderer_texture(ct, nil, true);
                if (!src) continue;
                if (full_gbuf) {
                    static int fglog;
                    if (fglog < 12) {
                        fglog++;
                        LOG("[color-decomp] FULL try %ux%u f%#x ncolor=%d metal %lux%lu\n",
                            ct->width, ct->height, ct->format, g_enc_ncolor,
                            (unsigned long)src.width, (unsigned long)src.height);
                    }
                }
                if (!ctmp || ctmp.width != src.width || ctmp.height != src.height || ctmp.pixelFormat != src.pixelFormat) {
                    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat
                                                                                                 width:src.width height:src.height mipmapped:NO];
                    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
                    d.storageMode = MTLStorageModePrivate;
                    d.allowGPUOptimizedContents = NO;
                    ctmp = [dev newTextureWithDescriptor:d];
                }
                id<MTLBlitCommandEncoder> b = [cb() blitCommandEncoder];
                [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                        sourceSize:MTLSizeMake(src.width, src.height, 1) toTexture:ctmp destinationSlice:0
                 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [b copyFromTexture:ctmp sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                        sourceSize:MTLSizeMake(src.width, src.height, 1) toTexture:src destinationSlice:0
                 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [b endEncoding];
                static int clog;
                if (clog < 48) {
                    clog++;
                    LOG("[color-decomp] %ux%u f%#x ncolor=%d roundtrip\n", ct->width, ct->height, ct->format, g_enc_ncolor);
                }
            }
        }
        // Opt-in fallback: fill sparse 32x32 black holes if ever needed via LARECOMP_GBUF_HOLE_FILL=1.
        {
            static int hole_fill = -1;
            if (hole_fill < 0) hole_fill = getenv("LARECOMP_GBUF_HOLE_FILL") != NULL;
            if (hole_fill && g_enc_ncolor >= 6 && g_enc_depth_fmt == 0x34) {
                int nfill = 0;
                for (int i = 0; i < g_enc_ncolor && i < 8; i++) {
                    NvnTexture *ct = g_enc_colors[i];
                    if (!ct || !(g_pass_written & (1u << i))) continue;
                    if (ct->format != 0x25) continue;
                    if (!((ct->width == 1600 && ct->height == 900) || (ct->width == 1280 && ct->height == 720))) continue;
                    // Slot3 is the LE-reject hole magnet; slot0 is often mostly clear early — skip empty buffers.
                    if (i != 3 && i != 1 && i != 5) continue;
                    id<MTLTexture> mt = renderer_texture(ct, nil, true);
                    if (!mt) continue;
                    int before = count_black32(mt);
                    // Only patch sparse TBDR holes. Mass fills (scale>1 often 100+) look like present
                    // "crop"/fog corruption (fin39). Cap keeps fin38-style 5–40 tile fixes.
                    if (before <= 0 || before > 64) {
                        static int log_hole = -1;
                        if (log_hole < 0) log_hole = getenv("LARECOMP_LOG_HOLE_FILL") != NULL;
                        static int skiplog;
                        if (log_hole && before > 64 && skiplog < 8) {
                            skiplog++;
                            LOG("[gbuf-hole-fill] skip slot=%d %ux%u black32=%d (cap 64)\n",
                                i, ct->width, ct->height, before);
                        }
                        continue;
                    }
                    gbuf_hole_fill(mt);
                    int after = -1;
                    after = count_black32(mt);
                    nfill++;
                    {
                        static int log_hole2 = -1;
                        if (log_hole2 < 0) log_hole2 = getenv("LARECOMP_LOG_HOLE_FILL") != NULL;
                        if (log_hole2 && nfill <= 12)
                            LOG("[gbuf-hole-fill] slot=%d %ux%u black32 %d -> %d\n", i, ct->width, ct->height, before, after);
                    }
                }
            }
        }

        // Early hole probe: any written 1280/1600 f0x25 in a wide encoder (gbuf).
        static int dump_light_ep = -1;
        if (dump_light_ep < 0) dump_light_ep = getenv("LARECOMP_DUMP_LIGHT") != NULL;
        if (dump_light_ep && g_enc_ncolor >= 3 && renderer_present_count() >= 900) {
            static int nprobe;
            for (int i = 0; i < g_enc_ncolor && nprobe < 12; i++) {
                NvnTexture *ct = g_enc_colors[i];
                if (!ct || !(g_pass_written & (1u << i))) continue;
                if (ct->format != 0x25 && ct->format != 0x38) continue;
                if (!((ct->width == 1280 && ct->height == 720) || (ct->width == 1600 && ct->height == 900))) continue;
                renderer_flush();
                id<MTLTexture> mt = renderer_texture(ct, nil, true);
                if (!mt) continue;
                int bh = count_black32(mt);
                nprobe++;
                LOG("[hole-probe] after Store ncolor=%d slot=%d %ux%u f%#x black32=%d wrote=0x%x fs=%016llx\n",
                    g_enc_ncolor, i, ct->width, ct->height, ct->format, bh, g_pass_written, g_cur_fs_hash);
                {
                    static int nbb;
                    float sx, sy; renderer_texture_scale(ct, &sx, &sy);
                    bool scaled = sx > 1.01f || sy > 1.01f;
                    int grp = renderer_texture_group(ct);
                    if (scaled && (grp == 2 || ct->width >= 1280) && nbb < 8) {
                        int bx0, by0, bx1, by1; float meanv;
                        metal_content_bbox(mt, &bx0, &by0, &bx1, &by1, &meanv);
                        nbb++;
                        LOG("[metal-bbox] slot=%d guest %ux%u metal %lux%lu sc=%.3f grp=%d bbox=%d,%d-%d,%d mean=%.1f (expect full ~0,0-%lu,%lu)\n",
                            i, ct->width, ct->height, (unsigned long)mt.width, (unsigned long)mt.height,
                            sx, grp, bx0, by0, bx1, by1, meanv,
                            (unsigned long)(mt.width ? mt.width - 1 : 0), (unsigned long)(mt.height ? mt.height - 1 : 0));
                    }
                }
            }
        }
        // Dump textures written THIS encoder (intersection with g_light_wrt), right after Store —
        // before a later clear can wipe them (previous dumps were post-cclear (0,0,0,1)).
        static int dump_light = -1, ndump;
        if (dump_light < 0) dump_light = getenv("LARECOMP_DUMP_LIGHT") != NULL;
        if (dump_light && ndump < 12 && renderer_present_count() >= 900) {
            const char *dir = getenv("LARECOMP_SHOT_DIR") ? getenv("LARECOMP_SHOT_DIR") : "build/shots";
            NvnTexture *dump_list[16];
            int ndl = 0;
            for (int i = 0; i < g_enc_ncolor && ndl < 16; i++) {
                NvnTexture *ct = g_enc_colors[i];
                if (!ct || !(g_pass_written & (1u << i))) continue;
                bool tracked = false;
                for (int k = 0; k < 8; k++) if (g_light_wrt[k] == ct) { tracked = true; break; }
                if (!tracked) {
                    bool half = (ct->width == 640 && ct->height == 360) || (ct->width == 800 && ct->height == 450);
                    bool scene = (ct->format == 0x25 || ct->format == 0x38) && ((ct->width == 1600 && ct->height == 900) || (ct->width == 1280 && ct->height == 720));
                    bool out = ct->format == 0x3d && ct->width == 1920 && ct->height == 1080;
                    bool r32 = ct->format == 0x0a && ((ct->width == 1600 && ct->height == 900) || (ct->width == 1280 && ct->height == 720));
                    bool hdr = (ct->format == 0x29 || ct->format == 0x3f || ct->format == 0x2e) &&
                               (ct->width == 1600 || ct->width == 800);
                    if (!(scene || out || r32 || (half && hdr) || hdr)) continue;
                }
                dump_list[ndl++] = ct;
            }
            // Also dump sticky g_light_wrt that match a written enc color
            for (int k = 0; k < 8 && ndl < 16; k++) {
                NvnTexture *ct = g_light_wrt[k];
                if (!ct) continue;
                bool in_enc = false;
                for (int i = 0; i < g_enc_ncolor; i++)
                    if (g_enc_colors[i] == ct && (g_pass_written & (1u << i))) { in_enc = true; break; }
                if (!in_enc) continue;
                bool dup = false;
                for (int j = 0; j < ndl; j++) if (dump_list[j] == ct) { dup = true; break; }
                if (!dup) dump_list[ndl++] = ct;
            }
            static int nattempt, got_scene25, got_out3d, got_hdr, got_r32;
            uint64_t pframe = renderer_present_count();
            if (ndl > 0 && nattempt < 80) {
                renderer_flush();
                // Priority: rich f0x25@1600, late f0x3d@1920 (may dump twice: early+late), 6→1 R32, HDR.
                for (int pass = 0; pass < 4 && ndump < 12 && nattempt < 80; pass++) {
                    for (int i = 0; i < ndl && ndump < 12 && nattempt < 80; i++) {
                        NvnTexture *ct = dump_list[i];
                        bool is25 = ct->format == 0x25 && ((ct->width == 1600 && ct->height == 900) || (ct->width == 1280 && ct->height == 720));
                        bool is3d = ct->format == 0x3d && ct->width == 1920 && ct->height == 1080;
                        bool is_r32 = ct->format == 0x0a && ((ct->width == 1600 && ct->height == 900) || (ct->width == 1280 && ct->height == 720));
                        bool hdr = ct->format == 0x29 || ct->format == 0x3f || ct->format == 0x2e;
                        if (pass == 0 && !(is25 && got_scene25 < 2)) continue;
                        if (pass == 1 && !(is3d && got_out3d < (pframe >= 960 ? 2 : 1))) continue;
                        if (pass == 2 && !(is_r32 && !got_r32)) continue;
                        if (pass == 3 && !(hdr && got_hdr < 2)) continue;
                        if (pass == 3 && (is25 || is3d || is_r32)) continue;
                        id<MTLTexture> mt = renderer_texture(ct, nil, true);
                        if (!mt) continue;
                        nattempt++;
                        if (dump_light_float(mt, dir, ndump, ct->width, ct->height, ct->format)) {
                            // Skip near-empty scene25 so we keep budget for a rich late dump.
                            // dump_light_float already logged nnz; re-check via a cheap CPU peek not available —
                            // instead: if first scene25 and pframe < 960, still count but allow a second later.
                            char pngp[512];
                            snprintf(pngp, sizeof pngp, "%s/comp_wrt_%ux%u_f%#x_%d_mtl%lux%lu.png", dir, ct->width, ct->height, ct->format, ndump,
                                     (unsigned long)mt.width, (unsigned long)mt.height);
                            renderer_save_texture(mt, pngp);
                            LOG("[dump-composite] wrote-png %s frame=%llu metal %lux%lu\n", pngp, (unsigned long long)pframe,
                                (unsigned long)mt.width, (unsigned long)mt.height);
                            {
                                int bx0, by0, bx1, by1; float meanv;
                                metal_content_bbox(mt, &bx0, &by0, &bx1, &by1, &meanv);
                                float sx, sy; renderer_texture_scale(ct, &sx, &sy);
                                LOG("[metal-bbox] dump guest %ux%u metal %lux%lu sc=%.3f bbox=%d,%d-%d,%d mean=%.1f\n",
                                    ct->width, ct->height, (unsigned long)mt.width, (unsigned long)mt.height,
                                    sx, bx0, by0, bx1, by1, meanv);
                            }
                            if (is25) {
                                int bh = count_black32(mt);
                                LOG("[dump-holes] f0x25 %ux%u black32=%d ncolor=%d fs=%016llx\n",
                                    ct->width, ct->height, bh, g_enc_ncolor, g_cur_fs_hash);
                                got_scene25++;
                            }
                            if (is3d) got_out3d++;
                            if (is_r32) got_r32 = 1;
                            if (hdr) got_hdr++;
                            ndump++;
                        }
                    }
                }
            }
        }
        // Drop notes each end_pass (post-clear re-dumps, and color-decomp of targets this pass didn't write).
        for (int k = 0; k < 8; k++) g_light_wrt[k] = NULL;
        // Late RS_OUT: dump once per unique fs that wrote 1920 f0x3d (pin which composite introduces blocks).
        if (dump_light_ep && renderer_present_count() >= 960) {
            static uint64_t dumped_fs[32];
            static int ndfs;
            for (int i = 0; i < g_enc_ncolor; i++) {
                NvnTexture *ct = g_enc_colors[i];
                if (!ct || !(g_pass_written & (1u << i))) continue;
                if (!(ct->format == 0x3d && ct->width == 1920 && ct->height == 1080)) continue;
                int seen = 0;
                for (int k = 0; k < ndfs; k++) if (dumped_fs[k] == g_cur_fs_hash) seen = 1;
                if (seen || ndfs >= 32) continue;
                renderer_flush();
                id<MTLTexture> mt = renderer_texture(ct, nil, true);
                if (!mt) continue;
                const char *dir = getenv("LARECOMP_SHOT_DIR") ? getenv("LARECOMP_SHOT_DIR") : "build/shots";
                char pngp[512];
                snprintf(pngp, sizeof pngp, "%s/rsout_fs_%016llx.png", dir, g_cur_fs_hash);
                renderer_save_texture(mt, pngp);
                dumped_fs[ndfs++] = g_cur_fs_hash;
                LOG("[dump-rsout-fs] %s ncolor=%d\n", pngp, g_enc_ncolor);
            }
        }
        if (g_enc_depth_wrote && g_enc_depth_fmt == 0x34 && g_enc_depth &&
            g_enc_depth->width >= 640 && g_enc_depth->height >= 360)
            g_scene_depth_stored = true;
        g_enc_depth = NULL;
        g_enc_depth_fmt = 0;
        g_enc_depth_wrote = false;
        g_enc_ncolor = 0;
        for (int i = 0; i < 8; i++) g_enc_colors[i] = NULL;
        rt_remap_identity();
        linear_writeback();
        bc_shadows_resolve();  // (BC targets drawn through block-grid views, no hardware BC)
        if (g_debug_frame && (debug_pass_tex || (getenv("LARECOMP_DUMP_DEPTH") && debug_pass_depth))) {
            id<MTLTexture> t = debug_pass_tex;
            id<MTLTexture> dt = getenv("LARECOMP_DUMP_DEPTH") ? debug_pass_depth : nil;
            uint32_t dfmt = debug_pass_dfmt;
            debug_pass_tex = nil;
            debug_pass_depth = nil;
            id<MTLCommandBuffer> c = cmdbuf;
            cmdbuf = nil;
            [c commit];
            [c waitUntilCompleted];
            char path[256];
            if (dt && (dt.pixelFormat == MTLPixelFormatDepth32Float || dt.pixelFormat == MTLPixelFormatDepth16Unorm)) {
                NSUInteger bpp = dt.pixelFormat == MTLPixelFormatDepth32Float ? 4 : 2;
                NSUInteger bpr = dt.width * bpp;
                id<MTLBuffer> rb = [dev newBufferWithLength:bpr * dt.height options:MTLResourceStorageModeShared];
                id<MTLCommandBuffer> dc = [c.commandQueue commandBuffer];
                id<MTLBlitCommandEncoder> bb = [dc blitCommandEncoder];
                [bb copyFromTexture:dt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                         sourceSize:MTLSizeMake(dt.width, dt.height, 1) toBuffer:rb destinationOffset:0
                   destinationBytesPerRow:bpr destinationBytesPerImage:bpr * dt.height];
                [bb endEncoding];
                [dc commit];
                [dc waitUntilCompleted];
                snprintf(path, sizeof path, "build/depth_%03d_%lux%lu_f%x.raw", debug_pass_no,
                         (unsigned long)dt.width, (unsigned long)dt.height, dfmt);
                FILE *dfp = fopen(path, "wb");
                if (dfp) { fwrite(rb.contents, 1, bpr * dt.height, dfp); fclose(dfp); }
            }
            if (t) {
                snprintf(path, sizeof path, "build/pass_%03d.png", debug_pass_no);
                renderer_save_texture(t, path);
                snprintf(path, sizeof path, "build/pass_%03d_a.png", debug_pass_no++);
                renderer_save_texture_alpha(t, path);
            }
        }
    }
}

static void ring_reset(void);
// Submitted work runs asynchronously; last_cb is the most recently committed command buffer (the queue
// executes in order, so waiting for it waits for everything before it). Other guest threads (nvnSyncWait)
// read last_cb, so it is guarded by cb_lock; everything else here runs on the submitting thread.
static id<MTLCommandBuffer> last_cb;
static pthread_mutex_t cb_lock = PTHREAD_MUTEX_INITIALIZER;
// Fences: each committed command buffer gets a sequence number; a fence remembers the number of the submission
// that contains it, and nvnSyncWait waits only for that one (not for everything submitted since), so the game's
// CPU work on frame N+1 overlaps the GPU's frame N as on the Switch.
#define CB_HIST 256
static uint64_t submit_seq;
static id<MTLCommandBuffer> cb_hist[CB_HIST];

static int g_wait_kind;
static void wait_cb(id<MTLCommandBuffer> c) {
    if (!c) return;
    uint64_t t0 = mach_absolute_time();
    [c waitUntilCompleted];
    uint64_t d = mach_absolute_time() - t0;
    stat_wait_ns += d;
    stat_wait_by[g_wait_kind] += d;
    if (d > 24000) stat_wait_n[g_wait_kind]++;  // (> ~1 ms counts as a real wait)
}

// Textures the game destroyed (any thread): their cached views and snapshot copies are dropped on the render thread.
static pthread_mutex_t gone_lock = PTHREAD_MUTEX_INITIALIZER;
static struct { void *nvn, *mtl; } gone[4096];
static int ngone;
void renderer_texture_gone(void *nvn_tex, void *mtl_tex) {
    pthread_mutex_lock(&gone_lock);
    if (ngone < 4096) { gone[ngone].nvn = nvn_tex; gone[ngone].mtl = mtl_tex; ngone++; }
    pthread_mutex_unlock(&gone_lock);
}
static void drain_gone(void) {
    pthread_mutex_lock(&gone_lock);
    int n = ngone;
    static struct { void *nvn, *mtl; } local[4096];
    memcpy(local, gone, sizeof local[0] * n);
    ngone = 0;
    pthread_mutex_unlock(&gone_lock);
    for (int i = 0; i < n; i++) {
        if (local[i].mtl) views_forget(local[i].mtl);
        if (local[i].nvn) {
            bc_slot_remove((NvnTexture *)local[i].nvn);
            if (g_snap_copies) {
                NSValue *key = [NSValue valueWithPointer:local[i].nvn];
                snapshot_views_forget(g_snap_copies[key]);
                [g_snap_copies removeObjectForKey:key];
            }
            for (int k = 0; k < 8; k++) if (snap_tex[k] == local[i].nvn) { snap_tex[k] = NULL; snap_ok[k] = false; snap_fb_dirty[k] = false; }
        }
    }
}

// Commit recorded work without waiting.
extern id<MTLCommandBuffer> renderer_flush_uploads(void);
void renderer_submit(void) {
    end_pass();
    drain_gone();
    id<MTLCommandBuffer> ucb = renderer_flush_uploads();  // commits before cmdbuf so texture uploads finish first
    if (cmdbuf) {
        id<MTLCommandBuffer> c = cmdbuf;
        cmdbuf = nil;
        [c addCompletedHandler:^(id<MTLCommandBuffer> done) {
            renderer_note_gpu_interval(done.GPUStartTime, done.GPUEndTime);
            __atomic_add_fetch(&g_gpu_total_ns, (uint64_t)((done.GPUEndTime - done.GPUStartTime) * 1e9), __ATOMIC_RELAXED);
            if (done.error) LOG("[metal] command buffer error: %s\n", done.error.localizedDescription.UTF8String);
        }];
        [c commit];
        g_passes_in_cb = 0;
        pthread_mutex_lock(&cb_lock);
        last_cb = c;
        submit_seq++;
        cb_hist[submit_seq % CB_HIST] = c;
        pthread_mutex_unlock(&cb_lock);
        stat_flushes++;
    } else if (ucb) {
        pthread_mutex_lock(&cb_lock);
        last_cb = ucb;
        submit_seq++;
        cb_hist[submit_seq % CB_HIST] = ucb;
        pthread_mutex_unlock(&cb_lock);
    }
}

// Finish all recorded GPU work (the CPU is about to read GPU results, or reuse the ring).
void renderer_flush(void) {
    renderer_submit();
    pthread_mutex_lock(&cb_lock);
    id<MTLCommandBuffer> c = last_cb;
    pthread_mutex_unlock(&cb_lock);
    g_wait_kind = 1;
    wait_cb(c);
    g_wait_kind = 0;
    ring_reset();
}

// Wait for submitted work without committing anything new (nvnSyncWait / QueueFinish).
// Callable from any thread: everything submitted so far was committed by renderer_submit.
void renderer_sync(void) {
    pthread_mutex_lock(&cb_lock);
    id<MTLCommandBuffer> c = last_cb;
    pthread_mutex_unlock(&cb_lock);
    g_wait_kind = 2;
    wait_cb(c);
    g_wait_kind = 0;
}

// Sequence number a fence placed now belongs to: the pending (uncommitted) work's submission, else the last one.
uint64_t renderer_fence_seq(void) {
    pthread_mutex_lock(&cb_lock);
    uint64_t q = submit_seq + (cmdbuf ? 1 : 0);
    pthread_mutex_unlock(&cb_lock);
    return q;
}

// rqueue.c: the backend's latest submission (both are in-order on one queue, so these are the same number).
uint64_t renderer_submit_seq(void) { return renderer_fence_seq(); }
uint64_t renderer_issued_seq(void) { return renderer_fence_seq(); }

// Wait until submission `seq` has completed (0 = nothing to wait for).
void renderer_wait_seq(uint64_t seq) {
    if (!seq) return;
    if (ENV("LARECOMP_LOG_FENCES")) {  // (debug) how far behind the newest submission the waited fence is
        static uint64_t f0, hist[6], frames_seen;
        uint64_t f = renderer_present_count();
        uint64_t pend = submit_seq + (cmdbuf ? 1 : 0);
        uint64_t age = pend > seq ? pend - seq : 0;
        bool done_already = false;
        pthread_mutex_lock(&cb_lock);
        if (seq <= submit_seq && submit_seq - seq < CB_HIST && cb_hist[seq % CB_HIST])
            done_already = cb_hist[seq % CB_HIST].status >= MTLCommandBufferStatusCompleted;
        pthread_mutex_unlock(&cb_lock);
        hist[age > 4 ? 4 : age]++;
        if (done_already) hist[5]++;
        if (f - f0 >= 300) {
            frames_seen = f - f0;
            LOG("[fences] per %llu frames: waits by age (submissions behind newest) 0:%llu 1:%llu 2:%llu 3:%llu 4+:%llu, already done %llu; submissions now %llu\n",
                (unsigned long long)frames_seen, hist[0], hist[1], hist[2], hist[3], hist[4], hist[5], (unsigned long long)submit_seq);
            memset(hist, 0, sizeof hist);
            f0 = f;
        }
    }
    pthread_mutex_lock(&cb_lock);
    id<MTLCommandBuffer> c = nil;
    if (seq > submit_seq) c = last_cb;  // not committed yet (other thread): wait for everything committed so far
    else if (submit_seq - seq < CB_HIST) c = cb_hist[seq % CB_HIST];
    pthread_mutex_unlock(&cb_lock);
    wait_cb(c);
}

// ------------------------------------------------------------------ textures with views
// Texture view cache: views are made per bind otherwise (an allocation per draw). Keyed by the base texture and
// the view parameters; a cached view retains its base, so a key's base pointer can't be reused while cached.
#define VIEW_TAB 16384
static struct { uint64_t key; void *base; void *view; } view_tab[VIEW_TAB];

// Views keep their base texture alive: when the game frees a texture its views must go too (they piled up -
// render targets of a 32:9 window held long after the game dropped them - and a new texture at the same address
// could get a stale view). Entries are tombstoned (key ~0) so probe chains stay intact.
static void views_forget(void *base) {
    for (int i = 0; i < VIEW_TAB; i++)
        if (view_tab[i].base == base && view_tab[i].view) {
            CFRelease(view_tab[i].view);
            view_tab[i].view = NULL;
            view_tab[i].base = NULL;
            view_tab[i].key = ~0ull;
            g_views_live--;
        }
}
// A feedback snapshot's views are two deep (format view, then a swizzle view of that).
static void snapshot_views_forget(id<MTLTexture> c) {
    if (!c) return;
    void *base = (__bridge void *)c;
    for (int i = 0; i < VIEW_TAB; i++)
        if (view_tab[i].base == base && view_tab[i].view) views_forget(view_tab[i].view);
    views_forget(base);
}

static id<MTLTexture> view_cached(id<MTLTexture> base, uint64_t params, id<MTLTexture> (^make)(void)) {
    uint64_t k = ((uint64_t)(uintptr_t)(__bridge void *)base * 0x9E3779B97F4A7C15ull) ^ (params * 0xC2B2AE3D27D4EB4Full);
    if (!k) k = 1;
    if (k == ~0ull) k = 2;
    // up to 8 probes; a miss is stored in the first free or tombstoned slot of those, else over the first one.
    // (It used to go to the slot past the 8 probes - never found again - and tombstones were never reused: on the
    // overworld, where textures stream in and out, more and more binds made a new view every time, the slowdown
    // that grew with play time until a level change - user report 2026-10-08, 32:9.)
    uint32_t start = (uint32_t)(k ^ (k >> 32)) & (VIEW_TAB - 1), slot = start;
    int free_slot = -1;
    for (int probe = 0; probe < 8; probe++, slot = (slot + 1) & (VIEW_TAB - 1)) {
        if (view_tab[slot].key == k && view_tab[slot].base == (__bridge void *)base) return (__bridge id<MTLTexture>)view_tab[slot].view;
        if (!view_tab[slot].key || view_tab[slot].key == ~0ull) {
            if (free_slot < 0) free_slot = (int)slot;
            if (!view_tab[slot].key) break;  // (end of the chain)
        }
    }
    slot = free_slot >= 0 ? (uint32_t)free_slot : start;
    id<MTLTexture> v = make();
    if (!v) return base;
    if (ENV("LARECOMP_LOG_VIEWCREATE")) {  // (debug: what keeps making new views - overworld soak, views pile up)
        static int n;
        if (renderer_present_count() > (uint64_t)atol(ENV("LARECOMP_LOG_VIEWCREATE")) && n++ < 400)
            LOG("[viewnew] f%llu base %p %s %lux%lu fmt %lu type %lu params %#llx live %d\n", (unsigned long long)renderer_present_count(),
                (__bridge void *)base, base.label.UTF8String, (unsigned long)base.width, (unsigned long)base.height,
                (unsigned long)base.pixelFormat, (unsigned long)base.textureType, (unsigned long long)params, g_views_live);
    }
    if (view_tab[slot].view) { CFRelease(view_tab[slot].view); g_views_live--; }  // evict (8 probes all taken)
    g_views_live++;
    view_tab[slot].key = k;
    view_tab[slot].base = (__bridge void *)base;
    view_tab[slot].view = (void *)CFBridgingRetain(v);
    return v;
}

// The view of `base` (t's Metal texture, or a same-shaped copy of it) that the NVN view selects.
// Block-compressed (BC/PVRTC/ETC/EAC/ASTC) Metal formats: a view may not switch between these and uncompressed.
static inline bool mtl_pf_compressed(MTLPixelFormat pf) { return pf >= 130 && pf <= 235; }

static id<MTLTexture> view_of(id<MTLTexture> base, NvnTexture *t, const NvnTextureView *v, bool has_view, bool render) {
    if (!has_view || !v->setmask) return base;
    MTLPixelFormat pf = (v->setmask & 4) ? ((t && v->format == t->format) ? base.pixelFormat : renderer_pixel_format(v->format)) : base.pixelFormat;
    if (pf != base.pixelFormat && mtl_pf_compressed(pf) != mtl_pf_compressed(base.pixelFormat)) {
        // Metal aborts on such a view (e.g. BC4_RUnorm as RGBA16Uint, the game's block-grid draws). Keep the base's
        // format: sampling reads the texture as it is; a render target of it is dropped (not renderable anyway).
        static int nlog;
        if (nlog++ < 10) LOG("[view] incompatible %lu -> %lu (nvn %#x -> %#x)%s\n", (unsigned long)base.pixelFormat,
                             (unsigned long)pf, t ? t->format : 0, v->format, render ? ", render target dropped" : "");
        if (render && mtl_pf_compressed(base.pixelFormat)) return nil;
        pf = base.pixelFormat;
    }
    NSUInteger lv0 = (v->setmask & 1) ? v->base_level : 0;
    NSUInteger nlv = (v->setmask & 1) && v->num_levels ? v->num_levels : base.mipmapLevelCount - lv0;
    NSUInteger ly0 = (v->setmask & 2) ? v->min_layer : 0;
    NSUInteger nly = (v->setmask & 2) && v->num_layers ? v->num_layers : base.arrayLength - ly0;
    MTLTextureType type = base.textureType;
    if (render && (type == MTLTextureType2DArray || type == MTLTextureTypeCube) && nly == 1) type = MTLTextureType2D;
    // Slice range: a cube view is its 6 faces (a layer offset can only select one face of a 2D view), and no view
    // may run past the base's last slice (a cube array's slices are arrayLength * 6 faces).
    NSUInteger total_slices = base.textureType == MTLTextureTypeCube ? 6
        : base.textureType == MTLTextureTypeCubeArray ? base.arrayLength * 6 : base.arrayLength;
    if (type == MTLTextureTypeCube || type == MTLTextureTypeCubeArray) ly0 = 0;
    if (ly0 >= total_slices) ly0 = 0;
    if (ly0 + nly > total_slices) nly = total_slices - ly0;
    if (!nly) nly = 1;
    if (lv0 + nlv > base.mipmapLevelCount) nlv = base.mipmapLevelCount - lv0;
    if (pf == base.pixelFormat && lv0 == 0 && nlv == base.mipmapLevelCount && ly0 == 0 && type == base.textureType)
        return base;
    static int vlog;  // LARECOMP_LOG_VIEWS: texture views that change the pixel format
    if (pf != base.pixelFormat && vlog < 20 && getenv("LARECOMP_LOG_VIEWS")) {
        vlog++;
        LOG("[view] tex fmt %#x (mtl %lu) viewed as nvn %#x (mtl %lu)\n", t->format, (unsigned long)base.pixelFormat, v->format, (unsigned long)pf);
    }
    NSUInteger ns = type == MTLTextureType2D ? 1 : nly;
    uint64_t params = (uint64_t)pf | (uint64_t)type << 16 | (uint64_t)lv0 << 24 | (uint64_t)nlv << 32 | (uint64_t)ly0 << 40 | (uint64_t)ns << 52;
    id<MTLTexture> got = view_cached(base, params, ^{
        return [base newTextureViewWithPixelFormat:pf textureType:type levels:NSMakeRange(lv0, nlv) slices:NSMakeRange(ly0, ns)];
    });
    if (got == base && pf != base.pixelFormat) {
        static int nfail;
        if (nfail++ < 10) LOG("[view] FAILED %lu -> %lu (nvn %#x -> %#x)\n", (unsigned long)base.pixelFormat, (unsigned long)pf, t->format, v->format);
    }
    return got;
}

static id<MTLTexture> view_texture(NvnTexture *t, const NvnTextureView *v, bool has_view, bool render,
                                   id<MTLBlitCommandEncoder> blit) {
    return view_of(renderer_texture(t, blit, render), t, v, has_view, render);
}

// ------------------------------------------------------------------ BC render targets without hardware BC
// BOTW compresses its 32x32x32 noise volume (and, on other content, textures used as render targets) by drawing the
// BC blocks themselves: each mip through a view whose texel is a whole block (e.g. RG32Uint for an 8-byte BC4 block)
// at the block grid. A GPU without BC cannot render into the decoded ASTC/R8 image that way. Such draws go into a
// shadow texture at the block grid, in the view's own format; after the pass the blocks come back to the CPU, are
// decoded (bc_fallback.h) and copied into the texture the game samples. Same approach as the Vulkan backend's
// BcShadow (runtime/nvn/vulkan/textures.c), and just as rare (BOTW does it once, while loading).
typedef struct {
    NvnTexture *t;
    __unsafe_unretained id<MTLTexture> tex;  // block-grid shadow the pass draws into
    __unsafe_unretained id<MTLTexture> dst;  // the decoded texture the game samples (retained: the base may be destroyed first)
    uint32_t bsize;
    uint32_t pf;
    uint16_t dirty;  // bit per level: blocks drawn since the last resolve
} BcShadowSlot;
static BcShadowSlot bc_slots[8];

static void bc_slot_drop(BcShadowSlot *s) {
    if (s->tex) CFBridgingRelease((__bridge CFTypeRef)s->tex);
    if (s->dst) CFBridgingRelease((__bridge CFTypeRef)s->dst);
    memset(s, 0, sizeof *s);
}
static void bc_slots_reset(void) {
    for (int i = 0; i < 8; i++) bc_slot_drop(&bc_slots[i]);
}
static BcShadowSlot *bc_slot_find(NvnTexture *t) {
    for (int i = 0; i < 8; i++)
        if (bc_slots[i].t == t && bc_slots[i].tex) return &bc_slots[i];
    return NULL;
}
static void bc_slot_remove(NvnTexture *t) {
    BcShadowSlot *s = bc_slot_find(t);
    if (s) bc_slot_drop(s);
}

static uint32_t bc_blocks_of(uint32_t v) { return ((v ? v : 1) + 3) / 4; }

// A shadow's level-0 width/height: enough that every mip level holds that level's block count (a 20-texel side is 5
// blocks at level 0, 3 at level 1, which a 5-wide mip chain cannot hold - round up to 8; Vulkan's bc_shadow_create).
static uint32_t bc_shadow_dim(uint32_t texels, uint32_t levels) {
    uint32_t w = 1;
    for (uint32_t lv = 0; lv < levels && lv < 16; lv++) {
        uint32_t b = bc_blocks_of(texels >> (lv < 32 ? lv : 31));
        if (b > 1 && (b << lv) > w) w = b << lv;
    }
    if (levels && w < (1u << (levels - 1))) w = 1u << (levels - 1);
    return w;
}

// The shadow's pixel format for a render target view of t, 0 when this is not a block-grid draw (Vulkan's
// bc_shadow_format conditions: a plain view format of exactly the block's byte size).
static uint32_t bc_shadow_pf(NvnTexture *t, const NvnTextureView *v) {
    // Metal does not allow uncompressed integer render-target views over BC textures even on macOS
    // with native BC sampling, so block-grid draws always go through a shadow texture.
    if (!t || !bcf_is_bc(t->format) || t->samples > 1) return 0;
    if (!v || !(v->setmask & 4) || (t->target != 1 && t->target != 2 && t->target != 4)) return 0;
    const FormatInfo *bf = t->layout.fmt, *vf = nvn_format_info(v->format);
    if (!bf || !vf || bf->bw != 4 || bf->bh != 4 || vf->bw != 1 || vf->bh != 1 || vf->bpb != bf->bpb) return 0;
    if (vf->kind != FMT_COLOR) return 0;
    uint32_t lv = (v->setmask & 1) ? v->base_level : 0;
    if (lv >= t->levels || lv >= 16) return 0;
    return (uint32_t)renderer_pixel_format(v->format);
}

static uint32_t bc_shadow_slices(const NvnTexture *t, uint32_t lv) {
    if (t->target == 2) {
        uint32_t d = t->depth ? t->depth : 1;
        d >>= lv < 32 ? lv : 31;
        return d ? d : 1;
    }
    return t->target == 4 ? (t->layout.layers ? t->layout.layers : 1) : 1;
}

// A new shadow starts with the blocks that are already in guest memory (the game may draw only a part of a level).
static void bc_shadow_fill(NvnTexture *t, BcShadowSlot *s) {
    if (!t->addr) return;
    uint32_t layers = t->target == 2 ? 1 : (t->layout.layers ? t->layout.layers : 1);
    uint32_t levels = t->layout.levels < s->tex.mipmapLevelCount ? t->layout.levels : (uint32_t)s->tex.mipmapLevelCount;
    uint64_t layer_size = tegra_layer_size(&t->layout);
    id<MTLCommandBuffer> c = cb();
    id<MTLBlitCommandEncoder> blit = [c blitCommandEncoder];
    for (uint32_t layer = 0; layer < layers; layer++)
        for (uint32_t lv = 0; lv < levels; lv++) {
            LevelLayout l = tegra_level(&t->layout, lv);
            uint32_t d = t->target == 2 ? l.d : 1;
            uint32_t wb = MIN(l.wb, (uint32_t)MAX(s->tex.width >> lv, (NSUInteger)1));
            uint32_t hb = MIN(l.hb, (uint32_t)MAX(s->tex.height >> lv, (NSUInteger)1));
            if (!wb || !hb || !d) continue;
            uint64_t row = (uint64_t)wb * s->bsize, sz = row * hb * d;
            if (sz > (1ull << 30)) continue;  // (a block-grid level this large cannot be a game texture)
            id<MTLBuffer> buf = [dev newBufferWithLength:(NSUInteger)sz options:MTLResourceStorageModeShared];
            if (!buf) continue;
            const uint8_t *src = (const uint8_t *)(uintptr_t)t->addr + layer * layer_size + l.offset;
            if (t->flags & 0x50) {  // linear (as upload_texture)
                uint64_t sp = (t->flags & 0x10) ? t->stride : row;
                for (uint32_t y = 0; y < hb * d; y++) memcpy((uint8_t *)buf.contents + y * row, src + y * sp, row);
            } else tegra_deswizzle(src, buf.contents, l.wb, l.hb, d, s->bsize, l.block_height_log2, l.block_depth_log2);
            if (t->target == 2)
                [blit copyFromBuffer:buf sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:row * hb
                          sourceSize:MTLSizeMake(wb, hb, d) toTexture:s->tex destinationSlice:0 destinationLevel:lv
                    destinationOrigin:MTLOriginMake(0, 0, 0)];
            else
                [blit copyFromBuffer:buf sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:row * hb
                          sourceSize:MTLSizeMake(wb, hb, 1) toTexture:s->tex destinationSlice:layer destinationLevel:lv
                    destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
    [blit endEncoding];
}

static BcShadowSlot *bc_slot_get(NvnTexture *t, uint32_t pf, uint32_t bsize) {
    BcShadowSlot *s = bc_slot_find(t);
    if (s && s->pf != pf) {
        if (s->dirty) return NULL;  // (resolved at the end of the pass; a different format waits for the next draw)
        bc_slot_drop(s);
        s = NULL;
    }
    if (s) return s;
    int free_i = -1;
    for (int i = 0; i < 8; i++) if (!bc_slots[i].tex) { free_i = i; break; }
    if (free_i < 0) {
        // All slots taken: evict a resolved one (round robin). Slots used to live until their texture was destroyed,
        // so after 8 different BC targets every further block-grid draw fell through to an uncompressed view of the
        // BC texture, which Metal rejects with an abort (BC4_RUnorm viewed as RGBA16Uint, after ~25 min of play).
        static int next_evict;
        for (int k = 0; k < 8; k++) {
            int i = (next_evict + k) & 7;
            if (!bc_slots[i].dirty) { free_i = i; next_evict = (i + 1) & 7; break; }
        }
        if (free_i < 0) return NULL;
        bc_slot_drop(&bc_slots[free_i]);
    }
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = t->target == 2 ? MTLTextureType3D : t->target == 4 ? MTLTextureType2DArray : MTLTextureType2D;
    d.pixelFormat = (MTLPixelFormat)pf;
    uint32_t levels = t->levels ? t->levels : 1;
    d.width = MAX(bc_shadow_dim(t->width, levels), 1u);
    d.height = MAX(bc_shadow_dim(t->height, levels), 1u);
    d.depth = t->target == 2 ? MAX(t->depth ? t->depth : 1, 1u) : 1;
    d.arrayLength = t->target == 4 ? MAX(t->layout.layers ? t->layout.layers : 1, 1u) : 1;
    d.mipmapLevelCount = t->levels ? t->levels : 1;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:d];
    if (!tex) {
        static int nlog;
        if (nlog++ < 4) LOG("[metal] BC target %ux%ux%u fmt %#x: no shadow in format %lu\n", t->width, t->height, t->depth,
                            t->format, (unsigned long)pf);
        return NULL;
    }
    s = &bc_slots[free_i];
    s->t = t;
    s->tex = tex;
    CFBridgingRetain(tex);
    s->dst = renderer_texture(t, nil, false);  // (the decoded texture, uploaded from guest memory first)
    if (s->dst) CFBridgingRetain(s->dst);
    s->pf = pf;
    s->bsize = bsize;
    s->dirty = 0;
    bc_shadow_fill(t, s);
    static int nlog;
    if (nlog++ < 4) LOG("[metal] BC texture %ux%ux%u (nvn %#x) drawn into: block-grid shadow %lux%lu fmt %lu\n", t->width,
                        t->height, t->depth, t->format, (unsigned long)tex.width, (unsigned long)tex.height, (unsigned long)pf);
    return s;
}

// The blocks drawn into a shadow, back on the CPU, decoded and copied into the texture the game samples.
static void bc_slot_resolve(BcShadowSlot *s) {
    NvnTexture *t = s->t;
    if (!t || !s->dirty) return;
    if (renderer_bc_native()) {
        // Native BC texture: copy raw BC blocks GPU-to-GPU via temporary private buffer (zero flush, zero CPU decode).
        id<MTLCommandBuffer> c = cb();
        id<MTLBlitCommandEncoder> blit = [c blitCommandEncoder];
        for (uint32_t lv = 0; lv < 16; lv++) {
            if (!(s->dirty & (1u << lv))) continue;
            uint32_t wb = MIN(bc_blocks_of(MAX(t->width >> lv, 1u)), (uint32_t)MAX(s->tex.width >> lv, (NSUInteger)1));
            uint32_t hb = MIN(bc_blocks_of(MAX(t->height >> lv, 1u)), (uint32_t)MAX(s->tex.height >> lv, (NSUInteger)1));
            uint32_t d = bc_shadow_slices(t, lv);
            if (d > MAX(s->tex.depth >> lv, (NSUInteger)1)) d = (uint32_t)MAX(s->tex.depth >> lv, (NSUInteger)1);
            uint64_t row = (uint64_t)wb * s->bsize, slice = row * hb, sz = slice * d;
            if (!wb || !hb || !d || sz > (1ull << 30)) { s->dirty &= (uint16_t)~(1u << lv); continue; }
            id<MTLBuffer> tmp = [dev newBufferWithLength:(NSUInteger)sz options:MTLResourceStorageModePrivate];
            if (!tmp || !s->dst) { s->dirty &= (uint16_t)~(1u << lv); continue; }
            NSUInteger w0 = MAX(t->width >> lv, 1u), h0 = MAX(t->height >> lv, 1u), d0 = MAX(t->depth >> lv, 1u);
            MTLSize dst_sz = MTLSizeMake(MIN((NSUInteger)wb * 4, w0), MIN((NSUInteger)hb * 4, h0), MIN((NSUInteger)d, d0));
            if (t->target == 2) {
                [blit copyFromTexture:s->tex sourceSlice:0 sourceLevel:lv sourceOrigin:MTLOriginMake(0, 0, 0)
                           sourceSize:MTLSizeMake(wb, hb, d) toBuffer:tmp destinationOffset:0
                    destinationBytesPerRow:row destinationBytesPerImage:slice];
                [blit copyFromBuffer:tmp sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:slice
                          sourceSize:dst_sz toTexture:s->dst destinationSlice:0 destinationLevel:lv
                   destinationOrigin:MTLOriginMake(0, 0, 0)];
            } else {
                for (uint32_t z = 0; z < d; z++) {
                    [blit copyFromTexture:s->tex sourceSlice:z sourceLevel:lv sourceOrigin:MTLOriginMake(0, 0, 0)
                               sourceSize:MTLSizeMake(wb, hb, 1) toBuffer:tmp destinationOffset:z * slice
                        destinationBytesPerRow:row destinationBytesPerImage:slice];
                    [blit copyFromBuffer:tmp sourceOffset:z * slice sourceBytesPerRow:row sourceBytesPerImage:slice
                              sourceSize:MTLSizeMake(dst_sz.width, dst_sz.height, 1) toTexture:s->dst destinationSlice:z
                        destinationLevel:lv destinationOrigin:MTLOriginMake(0, 0, 0)];
                }
            }
            s->dirty &= (uint16_t)~(1u << lv);
        }
        [blit endEncoding];
        return;
    }
    struct { id<MTLBuffer> buf; uint64_t sz; uint32_t wb, hb, d; } rb[16];
    memset(rb, 0, sizeof rb);
    id<MTLCommandBuffer> c = cb();
    id<MTLBlitCommandEncoder> blit = [c blitCommandEncoder];
    for (uint32_t lv = 0; lv < 16; lv++) {
        if (!(s->dirty & (1u << lv))) continue;
        uint32_t wb = MIN(bc_blocks_of(MAX(t->width >> lv, 1u)), (uint32_t)MAX(s->tex.width >> lv, (NSUInteger)1));
        uint32_t hb = MIN(bc_blocks_of(MAX(t->height >> lv, 1u)), (uint32_t)MAX(s->tex.height >> lv, (NSUInteger)1));
        uint32_t d = bc_shadow_slices(t, lv);
        if (d > MAX(s->tex.depth >> lv, (NSUInteger)1)) d = (uint32_t)MAX(s->tex.depth >> lv, (NSUInteger)1);
        uint64_t row = (uint64_t)wb * s->bsize, sz = row * hb * d;
        if (!wb || !hb || !d || sz > (1ull << 30)) continue;
        rb[lv].buf = [dev newBufferWithLength:(NSUInteger)sz options:MTLResourceStorageModeShared];
        if (!rb[lv].buf) continue;
        rb[lv].sz = sz; rb[lv].wb = wb; rb[lv].hb = hb; rb[lv].d = d;
        if (t->target == 2)
            [blit copyFromTexture:s->tex sourceSlice:0 sourceLevel:lv sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(wb, hb, d) toBuffer:rb[lv].buf destinationOffset:0
                destinationBytesPerRow:row destinationBytesPerImage:row * hb];
        else
            for (uint32_t z = 0; z < d; z++)
                [blit copyFromTexture:s->tex sourceSlice:z sourceLevel:lv sourceOrigin:MTLOriginMake(0, 0, 0)
                           sourceSize:MTLSizeMake(wb, hb, 1) toBuffer:rb[lv].buf destinationOffset:z * row * hb
                    destinationBytesPerRow:row destinationBytesPerImage:row * hb];
    }
    [blit endEncoding];
    renderer_flush();  // (blocks on the CPU right after; once per game level load)
    id<MTLCommandBuffer> c2 = cb();
    id<MTLBlitCommandEncoder> w = [c2 blitCommandEncoder];
    BcfTarget bt = bcf_target(t->format);
    for (uint32_t lv = 0; lv < 16; lv++) {
        if (!rb[lv].buf) { s->dirty &= (uint16_t)~(1u << lv); continue; }
        uint32_t wb = rb[lv].wb, hb = rb[lv].hb, d = rb[lv].d;
        if (!bt) { s->dirty &= (uint16_t)~(1u << lv); continue; }
        uint32_t bpp = bcf_target_bpp(bt);
        bool astc = bcf_target_is_astc(bt);
        uint64_t row = astc ? (uint64_t)wb * 16 : (uint64_t)wb * 4 * bpp;
        uint64_t slice = astc ? row * hb : row * hb * 4;
        uint64_t sz = slice * d;
        if (sz > (1ull << 31)) { s->dirty &= (uint16_t)~(1u << lv); continue; }
        uint8_t *data = malloc(sz);
        if (!data) { s->dirty &= (uint16_t)~(1u << lv); continue; }
        for (uint32_t z = 0; z < d; z++)
            bcf_decode(t->format, bt, (const uint8_t *)rb[lv].buf.contents + (uint64_t)z * wb * hb * s->bsize, wb, hb,
                       data + (uint64_t)z * slice);
        id<MTLBuffer> st = [dev newBufferWithBytes:data length:(NSUInteger)sz options:MTLResourceStorageModeShared];
        free(data);
        NSUInteger w0 = MAX(t->width >> lv, 1u), h0 = MAX(t->height >> lv, 1u), d0 = MAX(t->depth >> lv, 1u);
        MTLSize size = MTLSizeMake(MIN(wb * 4, w0), MIN(hb * 4, h0), MIN(d, d0));
        id<MTLTexture> dst = s->dst;
        if (st && dst)
            [w copyFromBuffer:st sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:slice sourceSize:size
                    toTexture:dst destinationSlice:0 destinationLevel:lv destinationOrigin:MTLOriginMake(0, 0, 0)];
        s->dirty &= (uint16_t)~(1u << lv);
    }
    [w endEncoding];
}

// Resolve every shadow drawn into since the last pass (called from end_pass, after the pass was encoded).
static void bc_shadows_resolve(void) {
    for (int i = 0; i < 8; i++)
        if (bc_slots[i].tex && bc_slots[i].dirty) bc_slot_resolve(&bc_slots[i]);
}

// ------------------------------------------------------------------ render passes
static __unsafe_unretained id last_bias_enc;  // encoder the depth bias was last set on

static int g_enc_pw, g_enc_ph;
static bool g_enc_col_active[8];
static uint8_t g_enc_col_alias[8];

// Per-encoder Metal state cache: avoids ~100k/frame redundant ObjC set* calls on identical state.
// LARECOMP_NO_ENC_CACHE=1 disables for A/B testing.
static struct {
    void *pipe, *dss;
    uint8_t depth_clip, cull, winding, fill;
    bool sref_set, blend_set, vp_set, sc_set;
    uint32_t sref_f, sref_b;
    float blend_c[4];
    MTLViewport vp;
    MTLScissorRect sc;
    void *tex[2][32];
    void *smp[2][16];
    void *buf[2][31];
    uint64_t boff[2][31];
} ec;
static int g_enc_cache_on = -1;
static inline bool enc_cache_enabled(void) {
    if (__builtin_expect(g_enc_cache_on < 0, 0)) g_enc_cache_on = getenv("LARECOMP_NO_ENC_CACHE") == NULL;
    return g_enc_cache_on != 0;
}
static inline void enc_cache_reset(void) {
    memset(&ec, 0, sizeof ec);
    ec.depth_clip = ec.cull = ec.winding = ec.fill = 0xFF;
}
static inline void enc_set_buf(id<MTLRenderCommandEncoder> e, int stage, id<MTLBuffer> b, uint64_t off, int idx) {
    void *bp = (__bridge void *)b;
    if (enc_cache_enabled() && idx >= 0 && idx < 31 && ec.buf[stage][idx] == bp && ec.boff[stage][idx] == off) return;
    if (idx >= 0 && idx < 31) { ec.buf[stage][idx] = bp; ec.boff[stage][idx] = off; }
    if (stage == 0) [e setVertexBuffer:b offset:off atIndex:(NSUInteger)idx];
    else [e setFragmentBuffer:b offset:off atIndex:(NSUInteger)idx];
}
static inline void enc_set_bytes(id<MTLRenderCommandEncoder> e, int stage, const void *p, NSUInteger len, int idx) {
    if (idx >= 0 && idx < 31) ec.buf[stage][idx] = NULL;
    if (stage == 0) [e setVertexBytes:p length:len atIndex:(NSUInteger)idx];
    else [e setFragmentBytes:p length:len atIndex:(NSUInteger)idx];
}
static inline void enc_set_tex(id<MTLRenderCommandEncoder> e, int stage, id<MTLTexture> t, int idx) {
    void *tp = (__bridge void *)t;
    if (enc_cache_enabled() && idx >= 0 && idx < 32 && ec.tex[stage][idx] == tp) return;
    if (idx >= 0 && idx < 32) ec.tex[stage][idx] = tp;
    if (stage == 0) [e setVertexTexture:t atIndex:(NSUInteger)idx];
    else [e setFragmentTexture:t atIndex:(NSUInteger)idx];
}
static inline void enc_set_smp(id<MTLRenderCommandEncoder> e, int stage, id<MTLSamplerState> s, int idx) {
    void *sp = (__bridge void *)s;
    if (enc_cache_enabled() && idx >= 0 && idx < 16 && ec.smp[stage][idx] == sp) return;
    if (idx >= 0 && idx < 16) ec.smp[stage][idx] = sp;
    if (stage == 0) [e setVertexSamplerState:s atIndex:(NSUInteger)idx];
    else [e setFragmentSamplerState:s atIndex:(NSUInteger)idx];
}

// Inline-updated UBO tracking (256-byte blocks written by CMD_UPDATE_UNIFORM_BUFFER): those stay copied into ring;
// all other heap UBOs bind zero-copy through g_guest_buffer (Vulkan exec.c ubo_inline parity).
void renderer_ubo_inline_mark(uint64_t addr, uint64_t size) {
    if (!size) return;
    uint64_t b0 = addr >> 8, b1 = (addr + size - 1) >> 8;
    for (uint64_t blk = b0; blk <= b1; blk++) {
        for (uint32_t i = (uint32_t)(blk * 0x9E3779B97F4A7C15ull >> 48), n = 0; n < UBO_INLINE_SLOTS;
             i = (i + 1) & (UBO_INLINE_SLOTS - 1), n++) {
            uint64_t v = __atomic_load_n(&ubo_inline[i], __ATOMIC_ACQUIRE);
            if (v == blk + 1) break;
            uint64_t z = 0;
            if (!v && __atomic_compare_exchange_n(&ubo_inline[i], &z, blk + 1, false, __ATOMIC_RELEASE, __ATOMIC_ACQUIRE)) {
                uint64_t cur_min = __atomic_load_n(&ubo_inline_min_blk, __ATOMIC_RELAXED);
                while (blk < cur_min && !__atomic_compare_exchange_n(&ubo_inline_min_blk, &cur_min, blk, true, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
                uint64_t cur_max = __atomic_load_n(&ubo_inline_max_blk, __ATOMIC_RELAXED);
                while (blk > cur_max && !__atomic_compare_exchange_n(&ubo_inline_max_blk, &cur_max, blk, true, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
                __atomic_fetch_add(&ubo_inline_count, 1, __ATOMIC_RELEASE);
                break;
            }
            if (z == blk + 1) break;
        }
    }
}
static bool ubo_range_inlined(uint64_t addr, uint64_t size) {
    if (!size || !__atomic_load_n(&ubo_inline_count, __ATOMIC_ACQUIRE)) return false;
    uint64_t b0 = addr >> 8, b1 = (addr + size - 1) >> 8;
    if (b1 < __atomic_load_n(&ubo_inline_min_blk, __ATOMIC_RELAXED) ||
        b0 > __atomic_load_n(&ubo_inline_max_blk, __ATOMIC_RELAXED))
        return false;
    for (uint64_t blk = b0; blk <= b1; blk++) {
        uint32_t i = (uint32_t)(blk * 0x9E3779B97F4A7C15ull >> 48);
        for (uint32_t n = 0; n < UBO_INLINE_SLOTS; i = (i + 1) & (UBO_INLINE_SLOTS - 1), n++) {
            uint64_t v = __atomic_load_n(&ubo_inline[i], __ATOMIC_ACQUIRE);
            if (!v) break;
            if (v == blk + 1) return true;
            if (n == UBO_INLINE_SLOTS - 1) return true;  // table full: conservative copy
        }
    }
    return false;
}
static void begin_pass(void) {
    if (enc && !st.rt_dirty) return;
    if (enc) end_pass();
    uint8_t pend_col = g_pend_col_clear;
    MTLClearColor pend_cval[8];
    if (pend_col) memcpy(pend_cval, g_pend_col_val, sizeof pend_cval);
    bool pend_depth = g_pend_depth_clear;
    double pend_dval = g_pend_depth_val;
    bool pend_stencil = g_pend_stencil_clear;
    uint32_t pend_sval = g_pend_stencil_val;
    g_pend_col_clear = 0;
    g_pend_depth_clear = false;
    g_pend_stencil_clear = false;
    g_pass_written = 0;
    g_barrier_in_pass = false;
    g_last_draw_fb_fetch = false;
    st.rt_dirty = false;
    memset(g_enc_col_active, 0, sizeof g_enc_col_active);
    for (int i = 0; i < 8; i++) g_enc_col_alias[i] = (uint8_t)i;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    int w = 0, h = 0, pw_min = 0, ph_min = 0;
    for (int i = 0; i < st.rt.ncolor; i++) {
        NvnTexture *t = st.rt.color[i];
        if (!t) continue;
        uint32_t spf = bc_shadow_pf(t, st.rt.has_cview[i] ? &st.rt.cview[i] : NULL);
        if (spf) {
            BcShadowSlot *sh = bc_slot_get(t, spf, t->layout.fmt ? t->layout.fmt->bpb : 0);
            if (sh) {
                uint32_t lv = (st.rt.has_cview[i] && (st.rt.cview[i].setmask & 1)) ? st.rt.cview[i].base_level : 0;
                uint32_t z = (st.rt.has_cview[i] && (st.rt.cview[i].setmask & 2)) ? st.rt.cview[i].min_layer : 0;
                rp.colorAttachments[i].texture = sh->tex;
                rp.colorAttachments[i].level = lv;
                if (t->target == 2) rp.colorAttachments[i].depthPlane = z;
                else rp.colorAttachments[i].slice = z;
                rp.colorAttachments[i].loadAction = MTLLoadActionLoad;
                rp.colorAttachments[i].storeAction = MTLStoreActionStore;
                sh->dirty |= (uint16_t)(1u << lv);
                if (!w) { renderer_texture_scale(t, &pass_sx, &pass_sy); w = (int)sh->tex.width; h = (int)sh->tex.height; }
                continue;
            }
            // No shadow: a block-sized view of the BC texture is not allowed in Metal - drop the attachment.
            static int nlog;
            if (nlog++ < 4) LOG("[metal] BC target fmt %#x: no block-grid shadow, attachment %d skipped\n", t->format, i);
            continue;
        }
        if (t->target == 2) {
            // 3D target: the CPU may have filled the volume (BOTW's 32x32x32 noise) before drawing its mips - upload
            // it first, then select the slice with the attachment's depthPlane (and the mip with level).
            if (!renderer_is_gpu_owned(t)) renderer_texture(t, nil, false);
            id<MTLTexture> tex3;
            if (st.rt.has_cview[i] && (st.rt.cview[i].setmask & 4)) {
                NvnTextureView v = st.rt.cview[i];
                v.setmask &= (uint8_t)~(1 | 2);  // (mip and slice are the attachment's level/depthPlane, not a view)
                tex3 = view_texture(t, &v, 1, true, nil);
            } else {
                tex3 = renderer_texture(t, nil, true);
            }
            NSUInteger lv = st.rt.has_cview[i] && (st.rt.cview[i].setmask & 1) ? st.rt.cview[i].base_level : 0;
            NSUInteger d = (NSUInteger)(t->depth ? t->depth : 1) >> (lv < 32 ? lv : 31);
            NSUInteger z = st.rt.has_cview[i] && (st.rt.cview[i].setmask & 2) ? st.rt.cview[i].min_layer : 0;
            if (!d) d = 1;
            if (z >= d) z = d - 1;
            rp.colorAttachments[i].texture = tex3;
            rp.colorAttachments[i].level = lv;
            rp.colorAttachments[i].depthPlane = z;
            rp.colorAttachments[i].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[i].storeAction = MTLStoreActionStore;
            if (!w) renderer_texture_scale(t, &pass_sx, &pass_sy);
            w = (int)tex3.width; h = (int)tex3.height;
            continue;
        }
        if (linear_wb_eligible(t) && !renderer_is_gpu_owned(t)) renderer_texture(t, nil, false);  // guest -> GPU first
        renderer_mark_gpu_owned(t);
        id<MTLTexture> tex = view_texture(t, &st.rt.cview[i], st.rt.has_cview[i], true, nil);
        rp.colorAttachments[i].texture = tex;
        rp.colorAttachments[i].loadAction = MTLLoadActionLoad;
        // reshaped output: areas outside the game's 16:9 drawing (interiors, fades) start black each frame
        extern bool renderer_texture_first_write(NvnTexture *t);
        extern bool renderer_texture_level_fresh(NvnTexture *t);
        extern bool renderer_texture_frame_fresh(NvnTexture *t);
        bool fresh = renderer_texture_level_fresh(t) | renderer_texture_frame_fresh(t);
        bool first_w = renderer_texture_first_write(t);
        if (pend_col & (1u << i)) {
            rp.colorAttachments[i].loadAction = MTLLoadActionClear;
            rp.colorAttachments[i].clearColor = pend_cval[i];
        } else if (first_w || fresh) {
            rp.colorAttachments[i].loadAction = MTLLoadActionClear;
            rp.colorAttachments[i].clearColor = MTLClearColorMake(0, 0, 0, fresh ? 0 : 1);
        }
        rp.colorAttachments[i].storeAction = MTLStoreActionStore;
        if (!w) renderer_texture_scale(t, &pass_sx, &pass_sy);
        w = (int)tex.width; h = (int)tex.height;
    }
    for (int i = 0; i < st.rt.ncolor && i < 8; i++) {
        id<MTLTexture> t = rp.colorAttachments[i].texture;
        if (!t) continue;
        int dup = -1;
        for (int j = 0; j < i; j++) {
            if (!g_enc_col_active[j]) continue;
            if (rp.colorAttachments[j].texture == t &&
                rp.colorAttachments[j].level == rp.colorAttachments[i].level &&
                rp.colorAttachments[j].slice == rp.colorAttachments[i].slice &&
                rp.colorAttachments[j].depthPlane == rp.colorAttachments[i].depthPlane) {
                dup = j;
                break;
            }
        }
        if (dup >= 0) {
            if (pend_col & (1u << i)) {
                rp.colorAttachments[dup].loadAction = MTLLoadActionClear;
                rp.colorAttachments[dup].clearColor = pend_cval[i];
            }
            rp.colorAttachments[i].texture = nil;
            rp.colorAttachments[i].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[i].storeAction = MTLStoreActionDontCare;
            g_enc_col_active[i] = false;
            g_enc_col_alias[i] = (uint8_t)dup;
        } else {
            g_enc_col_active[i] = true;
            g_enc_col_alias[i] = (uint8_t)i;
        }
    }
    if (st.rt.depth) {
        id<MTLTexture> tex;
        if (st.rt.depth->target == 2) {
            if (!renderer_is_gpu_owned(st.rt.depth)) renderer_texture(st.rt.depth, nil, false);
            if (st.rt.has_dview && (st.rt.dview.setmask & 4)) {
                NvnTextureView v = st.rt.dview;
                v.setmask &= (uint8_t)~(1 | 2);
                tex = view_texture(st.rt.depth, &v, 1, true, nil);
            } else {
                tex = renderer_texture(st.rt.depth, nil, true);
            }
        } else {
            if (linear_wb_eligible(st.rt.depth) && !renderer_is_gpu_owned(st.rt.depth))
                renderer_texture(st.rt.depth, nil, false);
            tex = view_texture(st.rt.depth, &st.rt.dview, st.rt.has_dview, true, nil);
        }
        renderer_mark_gpu_owned(st.rt.depth);
        if (st.rt.depth->target == 2) {
            NSUInteger lv = st.rt.has_dview && (st.rt.dview.setmask & 1) ? st.rt.dview.base_level : 0;
            NSUInteger d = (NSUInteger)(st.rt.depth->depth ? st.rt.depth->depth : 1) >> (lv < 32 ? lv : 31);
            NSUInteger z = st.rt.has_dview && (st.rt.dview.setmask & 2) ? st.rt.dview.min_layer : 0;
            if (!d) d = 1;
            if (z >= d) z = d - 1;
            rp.depthAttachment.level = lv;
            rp.depthAttachment.depthPlane = z;
            rp.stencilAttachment.level = lv;
            rp.stencilAttachment.depthPlane = z;
        }
        if (renderer_format_is_depth(st.rt.depth->format) && st.rt.depth->format != 0x31) {
            rp.depthAttachment.texture = tex;
            rp.depthAttachment.loadAction = MTLLoadActionLoad;
            // First use of a depth target this frame: clear so Equal material-ID routing never sees TBDR garbage tiles.
            // Guest often clears itself; this covers the 1600x900 d0x32 path that logs showed uncleared.
            extern bool renderer_depth_frame_fresh(NvnTexture *t);
            bool dfresh = renderer_depth_frame_fresh(st.rt.depth);
            if (pend_depth) {
                rp.depthAttachment.loadAction = MTLLoadActionClear;
                rp.depthAttachment.clearDepth = pend_dval;
                if (st.rt.depth->format == 0x34) g_scene_depth_stored = false;
            } else if (dfresh) {
                rp.depthAttachment.loadAction = MTLLoadActionClear;
                rp.depthAttachment.clearDepth = 1.0;
                if (st.rt.depth->format == 0x34) g_scene_depth_stored = false;
            }
            rp.depthAttachment.storeAction = MTLStoreActionStore;
        }
        if (renderer_format_has_stencil(st.rt.depth->format)) {
            rp.stencilAttachment.texture = tex;
            if (pend_stencil) {
                rp.stencilAttachment.loadAction = MTLLoadActionClear;
                rp.stencilAttachment.clearStencil = pend_sval;
            } else {
                rp.stencilAttachment.loadAction = MTLLoadActionLoad;
            }
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
        }
        if (!w) { renderer_texture_scale(st.rt.depth, &pass_sx, &pass_sy); w = (int)tex.width; h = (int)tex.height; }
    }
    if (!w) {
        pass_sx = pass_sy = 1;
        rp.renderTargetWidth = 16; rp.renderTargetHeight = 16;
        rp.defaultRasterSampleCount = 1;
    }
    // Commit the frame in chunks: the GPU starts on the first passes while the CPU still encodes the rest. The
    // game waits for its previous frame before it submits the next one, so with one command buffer per frame the
    // GPU sat idle during our encoding and a frame cost GPU + encoding time (5120x1440 with the GPU clocked down:
    // ~15.5 + a few ms -> missed vsync -> 30 fps). LARECOMP_CHUNK_PASSES=<n> (0 = one buffer per frame).
    static int chunk = -1;
    if (chunk < 0) { const char *e = ENV("LARECOMP_CHUNK_PASSES"); chunk = e ? atoi(e) : 24; }
    if (chunk > 0 && cmdbuf && ++g_passes_in_cb >= chunk) {
        // Submitting mid-frame forces depth Store/Load across CBs. Defer while 0x34 scene depth is bound so
        // G-buffer → Equal lighting more often stay in one CB (still separate encoders when colors change).
        static int chunk_break_d34 = -1;
        if (chunk_break_d34 < 0) chunk_break_d34 = getenv("LARECOMP_CHUNK_BREAK_D34") != NULL;
        bool keep = st.rt.depth && st.rt.depth->format == 0x34 && !chunk_break_d34;
        if (!keep) renderer_submit();
        else g_passes_in_cb = chunk - 1;  // retry next pass
    }
    for (int i = 0; i < 8; i++) {
        id<MTLTexture> at = rp.colorAttachments[i].texture;
        if (!at) continue;
        NSUInteger lv = rp.colorAttachments[i].level;
        int aw = (int)(at.width >> (lv < 32 ? lv : 31)); if (aw < 1) aw = 1;
        int ah = (int)(at.height >> (lv < 32 ? lv : 31)); if (ah < 1) ah = 1;
        if (!pw_min || aw < pw_min) pw_min = aw;
        if (!ph_min || ah < ph_min) ph_min = ah;
    }
    if (rp.depthAttachment.texture) {
        NSUInteger lv = rp.depthAttachment.level;
        int aw = (int)(rp.depthAttachment.texture.width >> (lv < 32 ? lv : 31)); if (aw < 1) aw = 1;
        int ah = (int)(rp.depthAttachment.texture.height >> (lv < 32 ? lv : 31)); if (ah < 1) ah = 1;
        if (!pw_min || aw < pw_min) pw_min = aw;
        if (!ph_min || ah < ph_min) ph_min = ah;
    }
    g_enc_pw = pw_min; g_enc_ph = ph_min;
    hitch_note_pass(rp, pw_min, ph_min);
    enc = [cb() renderCommandEncoderWithDescriptor:rp];
    enc_cache_reset();
    g_enc_depth = st.rt.depth;
    g_enc_depth_fmt = st.rt.depth ? st.rt.depth->format : 0;
    g_enc_depth_wrote = false;
    g_enc_ncolor = st.rt.ncolor < 8 ? st.rt.ncolor : 8;
    for (int i = 0; i < 8; i++) g_enc_colors[i] = (i < g_enc_ncolor && g_enc_col_active[i]) ? st.rt.color[i] : NULL;
    debug_pass_tex = (g_debug_frame && st.rt.ncolor && st.rt.color[0] && st.rt.color[0]->backend)
                         ? renderer_texture(st.rt.color[0], nil, true) : nil;
    debug_pass_depth = (g_debug_frame && st.rt.depth && st.rt.depth->backend)
                           ? renderer_texture(st.rt.depth, nil, true) : nil;
    debug_pass_dfmt = st.rt.depth ? st.rt.depth->format : 0;
    vp_sx = pass_sx; vp_sy = pass_sy; vp_ox = 0; vp_oy = 0;
    stat_passes++;
}

// Physical size of the current pass (guest size times the attachments' allocation scale).
static void pass_size(int *w, int *h) {
    if (enc && g_enc_pw > 0 && g_enc_ph > 0) { *w = g_enc_pw; *h = g_enc_ph; return; }
    *w = *h = 0;
    for (int i = 0; i < st.rt.ncolor && !*w; i++)
        if (st.rt.color[i]) { *w = (int)st.rt.color[i]->width; *h = (int)st.rt.color[i]->height; }
    if (!*w && st.rt.depth) { *w = (int)st.rt.depth->width; *h = (int)st.rt.depth->height; }
    *w = (int)lroundf(*w * pass_sx);
    *h = (int)lroundf(*h * pass_sy);
}

static void apply_scissor(void) {
    int w, h;
    pass_size(&w, &h);
    if (!w) return;
    int x = st.scissor[0][0], y = st.scissor[0][1], sw = st.scissor[0][2], sh = st.scissor[0][3];
    if (vp_sx != 1 || vp_sy != 1 || vp_ox != 0 || vp_oy != 0) {
        double x0 = floor(x * (double)vp_sx + vp_ox), y0 = floor(y * (double)vp_sy + vp_oy);
        double x1 = ceil(((double)x + sw) * vp_sx + vp_ox), y1 = ceil(((double)y + sh) * vp_sy + vp_oy);
        if (sw >= 16384) x1 = 1e9;  // "unbounded" scissors stay unbounded
        if (sh >= 16384) y1 = 1e9;
        if (x1 > 1e9) x1 = 1e9;
        if (y1 > 1e9) y1 = 1e9;
        x = (int)x0; y = (int)y0; sw = (int)(x1 - x0); sh = (int)(y1 - y0);
    }
    if (x < 0) { sw += x; x = 0; }
    if (y < 0) { sh += y; y = 0; }
    if (x >= w || y >= h) { x = y = 0; sw = sh = 0; }
    if (x + sw > w) sw = w - x;
    if (y + sh > h) sh = h - y;
    if (sw < 0) sw = 0;
    if (sh < 0) sh = 0;
    MTLScissorRect sr = {(NSUInteger)x, (NSUInteger)y, (NSUInteger)sw, (NSUInteger)sh};
    if (!enc_cache_enabled() || !ec.sc_set || memcmp(&ec.sc, &sr, sizeof sr) != 0) {
        [enc setScissorRect:sr];
        ec.sc = sr;
        ec.sc_set = true;
    }
}

// ------------------------------------------------------------------ clears (full-screen triangle)
static const char *clear_src =
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 pos [[position]]; };\n"
    "vertex V vs(uint vid [[vertex_id]], constant float4 &d [[buffer(0)]]) {\n"
    "  float2 p = float2((vid << 1) & 2, vid & 2); V o; o.pos = float4(p * 2.0 - 1.0, d.x, 1); return o; }\n"
    "struct OF { float4 c [[color(INDEX)]]; };\n"
    "fragment OF fs_f(V in [[stage_in]], constant float4 &c [[buffer(0)]]) { OF o; o.c = c; return o; }\n"
    "struct OI { int4 c [[color(INDEX)]]; };\n"
    "fragment OI fs_i(V in [[stage_in]], constant int4 &c [[buffer(0)]]) { OI o; o.c = c; return o; }\n"
    "struct OU { uint4 c [[color(INDEX)]]; };\n"
    "fragment OU fs_u(V in [[stage_in]], constant uint4 &c [[buffer(0)]]) { OU o; o.c = c; return o; }\n"
    "fragment void fs_none(V in [[stage_in]]) {}\n";

static id<MTLLibrary> clear_lib(int index) {
    static id<MTLLibrary> libs[8];
    if (!libs[index]) {
        NSString *src = [@(clear_src) stringByReplacingOccurrencesOfString:@"INDEX" withString:[NSString stringWithFormat:@"%d", index]];
        NSError *err;
        libs[index] = TIMED_COMPILE([dev newLibraryWithSource:src options:nil error:&err]);
        if (!libs[index]) FATAL("clear shader: %s\n", err.localizedDescription.UTF8String);
    }
    return libs[index];
}

static MTLPixelFormat rt_color_format(int i) {
    NvnTexture *t = st.rt.color[i];
    if (!t) return MTLPixelFormatInvalid;
    uint32_t spf = bc_shadow_pf(t, st.rt.has_cview[i] ? &st.rt.cview[i] : NULL);
    if (spf) return (MTLPixelFormat)spf;
    if (t->target == 2)  // 3D: no slice view is made (the attachment's depthPlane selects the slice)
        return renderer_pixel_format(st.rt.has_cview[i] && (st.rt.cview[i].setmask & 4) ? st.rt.cview[i].format : t->format);
    return view_texture(t, &st.rt.cview[i], st.rt.has_cview[i], true, nil).pixelFormat;
}
static MTLPixelFormat rt_depth_format(void) {
    NvnTexture *t = st.rt.depth;
    if (!t) return MTLPixelFormatInvalid;
    if (renderer_depth16_is_native(t) && !(st.rt.has_dview && (st.rt.dview.setmask & 4) && st.rt.dview.format != t->format))
        return MTLPixelFormatDepth16Unorm;
    if (t->target == 2)
        return renderer_pixel_format(st.rt.has_dview && (st.rt.dview.setmask & 4) ? st.rt.dview.format : t->format);
    return renderer_pixel_format(t->format);
}
static void attachment_formats(MTLRenderPipelineDescriptor *pd) {
    for (int i = 0; i < st.rt.ncolor && i < 8; i++)
        if (st.rt.color[i] && (!enc || g_enc_col_active[i])) pd.colorAttachments[i].pixelFormat = rt_color_format(i);
    if (st.rt.depth) {
        MTLPixelFormat pf = rt_depth_format();
        if (renderer_format_is_depth(st.rt.depth->format) && st.rt.depth->format != 0x31) pd.depthAttachmentPixelFormat = pf;
        if (renderer_format_has_stencil(st.rt.depth->format)) pd.stencilAttachmentPixelFormat = pf;
    }
    for (int i = 0; i < st.rt.ncolor; i++)
        if (st.rt.color[i] && st.rt.color[i]->samples > 1) pd.rasterSampleCount = st.rt.color[i]->samples;
}

static void clear(int index, int kind, const void *color, uint32_t mask, bool depth, float dval, bool stencil,
                  uint32_t sval, uint32_t smask) {
    if (depth && st.rt.depth && st.rt.depth->format == 0x34) g_scene_depth_stored = false;
    if (depth && st.rt.depth) g_depth_write_seq++;
    begin_pass();
    g_last_draw_fb_fetch = false;
    if (index >= 0 && index < 8 && !g_enc_col_active[index]) index = g_enc_col_alias[index];
    if (g_debug_frame) {
        int pw, ph;
        pass_size(&pw, &ph);
        LOG("[clear] pass %d idx %d depth %d (%g) stencil %d | pass %dx%d scissor %d,%d %dx%d\n", debug_pass_no, index, depth,
            dval, stencil, pw, ph, st.scissor[0][0], st.scissor[0][1], st.scissor[0][2], st.scissor[0][3]);
    }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    id<MTLLibrary> lib = clear_lib(index < 0 ? 0 : index);
    pd.vertexFunction = [lib newFunctionWithName:@"vs"];
    static NSString *const fs[] = {@"fs_f", @"fs_i", @"fs_u"};
    pd.fragmentFunction = [lib newFunctionWithName:index >= 0 ? fs[kind] : @"fs_none"];
    attachment_formats(pd);
    for (int i = 0; i < 8; i++) pd.colorAttachments[i].writeMask = MTLColorWriteMaskNone;
    if (index >= 0) {
        MTLColorWriteMask m = 0;
        if (mask & 1) m |= MTLColorWriteMaskRed;
        if (mask & 2) m |= MTLColorWriteMaskGreen;
        if (mask & 4) m |= MTLColorWriteMaskBlue;
        if (mask & 8) m |= MTLColorWriteMaskAlpha;
        pd.colorAttachments[index].writeMask = m;
    }
    NSError *err;
    NSString *key = [NSString stringWithFormat:@"clear %d %d %u %d %d %lu %lu %lu/%lu/%lu/%lu/%lu/%lu/%lu/%lu/%lu",
                     index, kind, mask, depth, stencil,
                     (unsigned long)pd.depthAttachmentPixelFormat, (unsigned long)pd.stencilAttachmentPixelFormat,
                     (unsigned long)pd.rasterSampleCount,
                     (unsigned long)pd.colorAttachments[0].pixelFormat, (unsigned long)pd.colorAttachments[1].pixelFormat,
                     (unsigned long)pd.colorAttachments[2].pixelFormat, (unsigned long)pd.colorAttachments[3].pixelFormat,
                     (unsigned long)pd.colorAttachments[4].pixelFormat, (unsigned long)pd.colorAttachments[5].pixelFormat,
                     (unsigned long)pd.colorAttachments[6].pixelFormat, (unsigned long)pd.colorAttachments[7].pixelFormat];
    id<MTLRenderPipelineState> pipe = cache[key];
    if (!pipe) {
        pipe = TIMED_COMPILE([dev newRenderPipelineStateWithDescriptor:pd error:&err]);
        if (!pipe) { LOG("[metal] clear pipeline: %s\n", err.localizedDescription.UTF8String); return; }
        cache[key] = pipe;
    }
    uint32_t cdss_key = (depth ? 1u : 0u) | (stencil ? 2u : 0u) | ((stencil ? (smask & 0xFFu) : 0u) << 2);
    static struct { uint32_t key; void *dss; } cdss_tab[32];
    id<MTLDepthStencilState> cdss = nil;
    for (int i = 0; i < 32; i++) {
        if (cdss_tab[i].dss && cdss_tab[i].key == cdss_key) { cdss = (__bridge id<MTLDepthStencilState>)cdss_tab[i].dss; break; }
    }
    if (!cdss) {
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionAlways;
        dd.depthWriteEnabled = depth;
        if (stencil) {
            MTLStencilDescriptor *sd = [MTLStencilDescriptor new];
            sd.stencilCompareFunction = MTLCompareFunctionAlways;
            sd.depthStencilPassOperation = MTLStencilOperationReplace;
            sd.writeMask = smask;
            dd.frontFaceStencil = sd;
            dd.backFaceStencil = sd;
        }
        cdss = [dev newDepthStencilStateWithDescriptor:dd];
        for (int i = 0; i < 32; i++) {
            if (!cdss_tab[i].dss) { cdss_tab[i].key = cdss_key; cdss_tab[i].dss = (void *)CFBridgingRetain(cdss); break; }
        }
    }
    [enc setRenderPipelineState:pipe];
    [enc setDepthStencilState:cdss];
    [enc setStencilReferenceValue:sval];
    [enc setCullMode:MTLCullModeNone];
    int w, h;
    pass_size(&w, &h);
    [enc setViewport:(MTLViewport){0, 0, w, h, 0, 1}];
    vp_sx = pass_sx; vp_sy = pass_sy; vp_ox = 0; vp_oy = 0;
    apply_scissor();
    float d4[4] = {dval, 0, 0, 0};
    [enc setVertexBytes:d4 length:16 atIndex:0];
    if (index >= 0) [enc setFragmentBytes:color length:16 atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    enc_cache_reset();
}

// ------------------------------------------------------------------ shaders (debug dump)
static void dump_program(NvnProgram *p) {
    if (!getenv("LARECOMP_DUMP_SHADERS")) return;
    static int n;
    mkdir("build/shaders", 0755);
    for (int s = 0; s < 6; s++) {
        if (!(p->stage_mask & (1u << s))) continue;
        char path[256];
        snprintf(path, sizeof path, "build/shaders/%llx_s%d_code.bin", p->stages[s].code_addr, s);
        FILE *f = fopen(path, "wb");
        fwrite((void *)(uintptr_t)p->stages[s].code_addr, 1, 0x10000, f);
        fclose(f);
        snprintf(path, sizeof path, "build/shaders/%llx_s%d_ctrl.bin", p->stages[s].code_addr, s);
        f = fopen(path, "wb");
        fwrite(p->stages[s].control, 1, 0x4000, f);
        fclose(f);
    }
    n++;
}

// ------------------------------------------------------------------ draw support
uint32_t nvn_window_origin(void);
uint32_t nvn_depth_mode(void);
static int cbuf_base = 3, tex_base = 8;

@interface Prog : NSObject {
@public
    id<MTLFunction> vs, fs;
    ShaderInfo *vi, *fi;
    bool failed;
    bool ready;  // functions compiled (async compile: draws are skipped until then; accessed via __atomic_*)
    uint8_t fs_gather;   // up_fix: 1=none; 2+slot = first FS .gather texture (Vulkan parity)
    uint8_t fetch_n, fetch_slot[4], fetch_att[4];  // Metal Framebuffer Fetch variant ([[color(K)]])
    uint64_t fetch_mask;  // bitmask of fragment texture slots replaced by [[color(K)]]
}
@end
@implementation Prog
@end

static id<MTLBuffer> ring;
static uint8_t *ring_ptr;
static uint64_t ring_off;
#define RING_SIZE (64u << 20)

// Per-submission deduplicated UBO snapshot cache into ring (Vulkan exec.c guest_copy parity):
// safely snapshots mutable guest UBOs at encode time (immune to CPU/GPU races on g_guest_buffer)
// while avoiding repeated memcpy + ring bloat when many draws share the same UBO range.
#define GCOPY_TAB 1024
static struct { uint64_t gen, addr, copy_sz, alloc_sz, off; } gcopy_tab[GCOPY_TAB];
static uint64_t gcopy_gen = 1;
static inline void gcopy_invalidate_all(void) { gcopy_gen++; }

static inline uint64_t ring_alloc_raw(uint64_t size) {
    if (!ring) {
        ring = [dev newBufferWithLength:RING_SIZE options:MTLResourceStorageModeShared];
        ring_ptr = (uint8_t *)ring.contents;
        gcopy_invalidate_all();
    }
    uint64_t aligned = (ring_off + 255) & ~255ull;
    if (aligned + size > RING_SIZE) {
        // Start a fresh ring; command buffers in flight keep the old one alive until they complete.
        ring = [dev newBufferWithLength:(size > RING_SIZE ? size : RING_SIZE) options:MTLResourceStorageModeShared];
        ring_ptr = (uint8_t *)ring.contents;
        aligned = 0;
        gcopy_invalidate_all();
    }
    ring_off = aligned + size;
    return aligned;
}

static uint64_t ring_alloc(const void *data, uint64_t size) {
    uint64_t aligned = ring_alloc_raw(size);
    if (data) memcpy(ring_ptr + aligned, data, size);
    else memset(ring_ptr + aligned, 0, size);
    return aligned;
}

static void ring_reset(void) { ring_off = 0; gcopy_invalidate_all(); }

static inline uint64_t ubo_ring_snap(uint64_t addr, uint64_t ncopy, uint64_t alloc_sz) {
    uint64_t h = (addr * 0x9E3779B97F4A7C15ull) ^ (ncopy * 0xC2B2AE3D27D4EB4Full) ^ (alloc_sz * 0x94D049BB133111EBull);
    uint32_t slot = (uint32_t)(h ^ (h >> 32)) & (GCOPY_TAB - 1);
    if (gcopy_tab[slot].gen == gcopy_gen && gcopy_tab[slot].addr == addr &&
        gcopy_tab[slot].copy_sz == ncopy && gcopy_tab[slot].alloc_sz == alloc_sz)
        return gcopy_tab[slot].off;
    uint64_t off = ring_alloc_raw(alloc_sz);
    uint8_t *dst = ring_ptr + off;
    memcpy(dst, (void *)(uintptr_t)addr, ncopy);
    if (alloc_sz > ncopy) memset(dst + ncopy, 0, alloc_sz - ncopy);
    gcopy_tab[slot].gen = gcopy_gen;
    gcopy_tab[slot].addr = addr;
    gcopy_tab[slot].copy_sz = ncopy;
    gcopy_tab[slot].alloc_sz = alloc_sz;
    gcopy_tab[slot].off = off;
    return off;
}

// Bind guest memory [addr, addr+size) as a buffer: zero-copy inside the heap, copied otherwise.
static void bind_guest(id<MTLRenderCommandEncoder> e, bool vertex_stage, uint64_t addr, uint64_t size, int index) {
    int stage = vertex_stage ? 0 : 1;
    if (addr >= HEAP_BASE && addr + size <= HEAP_BASE + HEAP_MAX && (addr & 3) == 0) {
        enc_set_buf(e, stage, g_guest_buffer, addr - HEAP_BASE, index);
        return;
    }
    uint64_t off = ring_alloc((void *)(uintptr_t)addr, size);
    enc_set_buf(e, stage, ring, off, index);
}

static int attr_kind(uint32_t fmt) {
    switch (fmt) {
    case 0x03: case 0x08: case 0x0B: case 0x0F: case 0x14: case 0x17: case 0x1B: case 0x20: case 0x23:
    case 0x27: case 0x2C: case 0x2F: case 0x3E:
        return 2;
    case 0x04: case 0x09: case 0x0C: case 0x10: case 0x15: case 0x18: case 0x1C: case 0x21: case 0x24:
    case 0x28: case 0x2D: case 0x30:
        return 1;
    case 0x51: case 0x53: case 0x55: case 0x57: case 0x59: case 0x5B:
    case 0x5D: case 0x5F: case 0x61: case 0x63: case 0x65: case 0x67:
        return 4;
    case 0x52: case 0x54: case 0x56: case 0x58: case 0x5A: case 0x5C:
    case 0x5E: case 0x60: case 0x62: case 0x64: case 0x66: case 0x68:
        return 3;
    default: return 0;
    }
}

static MTLVertexFormat vertex_format(uint32_t f) {
    switch (f) {
    case 0x01: return MTLVertexFormatUCharNormalized;
    case 0x02: return MTLVertexFormatCharNormalized;
    case 0x03: return MTLVertexFormatUChar;
    case 0x04: return MTLVertexFormatChar;
    case 0x05: return MTLVertexFormatHalf;
    case 0x06: return MTLVertexFormatUShortNormalized;
    case 0x07: return MTLVertexFormatShortNormalized;
    case 0x08: return MTLVertexFormatUShort;
    case 0x09: return MTLVertexFormatShort;
    case 0x0A: return MTLVertexFormatFloat;
    case 0x0B: return MTLVertexFormatUInt;
    case 0x0C: return MTLVertexFormatInt;
    case 0x0D: return MTLVertexFormatUChar2Normalized;
    case 0x0E: return MTLVertexFormatChar2Normalized;
    case 0x0F: return MTLVertexFormatUChar2;
    case 0x10: return MTLVertexFormatChar2;
    case 0x11: return MTLVertexFormatHalf2;
    case 0x12: return MTLVertexFormatUShort2Normalized;
    case 0x13: return MTLVertexFormatShort2Normalized;
    case 0x14: return MTLVertexFormatUShort2;
    case 0x15: return MTLVertexFormatShort2;
    case 0x16: return MTLVertexFormatFloat2;
    case 0x17: return MTLVertexFormatUInt2;
    case 0x18: return MTLVertexFormatInt2;
    case 0x19: return MTLVertexFormatUChar3Normalized;
    case 0x1A: return MTLVertexFormatChar3Normalized;
    case 0x1B: return MTLVertexFormatUChar3;
    case 0x1C: return MTLVertexFormatChar3;
    case 0x1D: return MTLVertexFormatHalf3;
    case 0x1E: return MTLVertexFormatUShort3Normalized;
    case 0x1F: return MTLVertexFormatShort3Normalized;
    case 0x20: return MTLVertexFormatUShort3;
    case 0x21: return MTLVertexFormatShort3;
    case 0x22: return MTLVertexFormatFloat3;
    case 0x23: return MTLVertexFormatUInt3;
    case 0x24: return MTLVertexFormatInt3;
    case 0x25: return MTLVertexFormatUChar4Normalized;
    case 0x26: return MTLVertexFormatChar4Normalized;
    case 0x27: return MTLVertexFormatUChar4;
    case 0x28: return MTLVertexFormatChar4;
    case 0x29: return MTLVertexFormatHalf4;
    case 0x2A: return MTLVertexFormatUShort4Normalized;
    case 0x2B: return MTLVertexFormatShort4Normalized;
    case 0x2C: return MTLVertexFormatUShort4;
    case 0x2D: return MTLVertexFormatShort4;
    case 0x2E: return MTLVertexFormatFloat4;
    case 0x2F: return MTLVertexFormatUInt4;
    case 0x30: return MTLVertexFormatInt4;
    case 0x3D: return MTLVertexFormatUInt1010102Normalized;
    case 0x69: return MTLVertexFormatInt1010102Normalized;
    case 0x3F: return MTLVertexFormatFloatRG11B10;
    case 0x40: return MTLVertexFormatFloatRGB9E5;
    // integer-to-float ("I2F") formats: read as raw integers, converted to float in MSL vertex fetch
    case 0x51: return MTLVertexFormatUChar;
    case 0x52: return MTLVertexFormatChar;
    case 0x53: return MTLVertexFormatUShort;
    case 0x54: return MTLVertexFormatShort;
    case 0x55: return MTLVertexFormatUInt;
    case 0x56: return MTLVertexFormatInt;
    case 0x57: return MTLVertexFormatUChar2;
    case 0x58: return MTLVertexFormatChar2;
    case 0x59: return MTLVertexFormatUShort2;
    case 0x5A: return MTLVertexFormatShort2;
    case 0x5B: return MTLVertexFormatUInt2;
    case 0x5C: return MTLVertexFormatInt2;
    case 0x5D: return MTLVertexFormatUChar3;
    case 0x5E: return MTLVertexFormatChar3;
    case 0x5F: return MTLVertexFormatUShort3;
    case 0x60: return MTLVertexFormatShort3;
    case 0x61: return MTLVertexFormatUInt3;
    case 0x62: return MTLVertexFormatInt3;
    case 0x63: return MTLVertexFormatUChar4;
    case 0x64: return MTLVertexFormatChar4;
    case 0x65: return MTLVertexFormatUShort4;
    case 0x66: return MTLVertexFormatShort4;
    case 0x67: return MTLVertexFormatUInt4;
    case 0x68: return MTLVertexFormatInt4;
    default:
        return MTLVertexFormatFloat4;
    }
}

static bool is_int_format(uint32_t f) { return attr_kind(f) != 0; }

static MTLBlendFactor blend_factor(uint8_t f) {
    switch (f) {
    case 1: return MTLBlendFactorZero;
    case 2: return MTLBlendFactorOne;
    case 3: return MTLBlendFactorSourceColor;
    case 4: return MTLBlendFactorOneMinusSourceColor;
    case 5: return MTLBlendFactorSourceAlpha;
    case 6: return MTLBlendFactorOneMinusSourceAlpha;
    case 7: return MTLBlendFactorDestinationAlpha;
    case 8: return MTLBlendFactorOneMinusDestinationAlpha;
    case 9: return MTLBlendFactorDestinationColor;
    case 10: return MTLBlendFactorOneMinusDestinationColor;
    case 11: return MTLBlendFactorSourceAlphaSaturated;
    case 0x10: return MTLBlendFactorSource1Color;
    case 0x11: return MTLBlendFactorOneMinusSource1Color;
    case 0x12: return MTLBlendFactorSource1Alpha;
    case 0x13: return MTLBlendFactorOneMinusSource1Alpha;
    case 0x61: return MTLBlendFactorBlendColor;
    case 0x62: return MTLBlendFactorOneMinusBlendColor;
    case 0x63: return MTLBlendFactorBlendAlpha;
    case 0x64: return MTLBlendFactorOneMinusBlendAlpha;
    default: {
        static uint8_t warned[256];
        if (!warned[f]++) LOG("[metal] unknown blend factor %#x\n", f);
        return MTLBlendFactorOne;
    }
    }
}

static MTLBlendOperation blend_op(uint8_t e) {
    switch (e) {
    case 2: return MTLBlendOperationSubtract;
    case 3: return MTLBlendOperationReverseSubtract;
    case 4: return MTLBlendOperationMin;
    case 5: return MTLBlendOperationMax;
    default: return MTLBlendOperationAdd;
    }
}

static MTLCompareFunction compare_fn(uint8_t f) {
    switch (f) {
    case 1: return MTLCompareFunctionNever;
    case 2: return MTLCompareFunctionLess;
    case 3: return MTLCompareFunctionEqual;
    case 4: return MTLCompareFunctionLessEqual;
    case 5: return MTLCompareFunctionGreater;
    case 6: return MTLCompareFunctionNotEqual;
    case 7: return MTLCompareFunctionGreaterEqual;
    default: return MTLCompareFunctionAlways;
    }
}

static MTLStencilOperation stencil_op(uint8_t o) {
    switch (o) {
    case 2: return MTLStencilOperationZero;
    case 3: return MTLStencilOperationReplace;
    case 4: return MTLStencilOperationIncrementClamp;
    case 5: return MTLStencilOperationDecrementClamp;
    case 6: return MTLStencilOperationInvert;
    case 7: return MTLStencilOperationIncrementWrap;
    case 8: return MTLStencilOperationDecrementWrap;
    default: return MTLStencilOperationKeep;
    }
}

static int rt_kind(uint32_t f) {
    switch (f) {
    case 0x03: case 0x08: case 0x0B: case 0x0F: case 0x14: case 0x17: case 0x27: case 0x2C: case 0x2F: case 0x3E: return 2;
    case 0x04: case 0x09: case 0x0C: case 0x10: case 0x15: case 0x18: case 0x28: case 0x2D: case 0x30: return 1;
    default: return 0;
    }
}

#define PROG_TAB 4096
static struct { uint64_t key; void *prog; } prog_tab[PROG_TAB];

// Shader warm-up cache: every translated shader's MSL is kept in cache/shaders/ (v_/f_/c_<hash>.metal). At startup
// they're all compiled once on a background queue, which fills Metal's own on-disk shader cache so that a later
// first use in-game costs ~0.1 ms instead of ~40 ms. Delete cache/ to reset it.
static uint64_t fnv64(const char *t) {
    uint64_t h = 0xcbf29ce484222325ull;
    for (; *t; t++) { h ^= (uint8_t)*t; h *= 0x100000001B3ull; }
    return h;
}

static void shader_cache_note_stage(char kind, const char *msl) {
    if (!msl) return;
    static dispatch_once_t made_once;
    dispatch_once(&made_once, ^{ mkdir("cache", 0755); mkdir("cache/shaders", 0755); });
    char path[96];
    snprintf(path, sizeof path, "cache/shaders/%c_%016llx.metal", kind, (unsigned long long)fnv64(msl));
    if (access(path, F_OK) == 0) return;
    FILE *f = fopen(path, "w");
    if (f) { fputs(msl, f); fclose(f); }
}

static void shader_cache_note(const char *vs, const char *fs) {
    shader_cache_note_stage('v', vs);
    shader_cache_note_stage('f', fs);
}

static pthread_mutex_t g_translate_lock = PTHREAD_MUTEX_INITIALIZER;  // guards non-reentrant maxwell_translate
static dispatch_queue_t g_shader_q;

// (At the submitting render thread's QoS: get_program's synchronous bakes poll for a program already queued here, so a
// lower class left the render thread waiting behind the game's threads.)
static dispatch_queue_t shader_build_queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ g_shader_q = dispatch_queue_create("larecomp.shaders", DISPATCH_QUEUE_CONCURRENT); });
    return g_shader_q;
}

void shader_cache_warm(void) {
    static int started;
    if (__atomic_exchange_n(&started, 1, __ATOMIC_ACQ_REL) || getenv("LARECOMP_NO_SHADER_WARM")) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        DIR *d = opendir("cache/shaders");
        if (!d) return;
        MTLCompileOptions *vopts = [MTLCompileOptions new];
        vopts.preserveInvariance = YES;
        double t0 = now_ms();
        int n = 0;
        struct dirent *e;
        while ((e = readdir(d))) {
            char kind = e->d_name[0];
            if (kind != 'v' && kind != 'f' && kind != 'c') continue;
            char path[300];
            snprintf(path, sizeof path, "cache/shaders/%s", e->d_name);
            NSString *src = [NSString stringWithContentsOfFile:@(path) encoding:NSUTF8StringEncoding error:nil];
            if (!src) continue;
            @autoreleasepool {
                id<MTLLibrary> lib = [dev newLibraryWithSource:src options:kind == 'v' ? vopts : nil error:nil];
                if (kind == 'c' && lib) {
                    id<MTLFunction> fn = [lib newFunctionWithName:@"main0"];
                    if (fn) (void)[dev newComputePipelineStateWithFunction:fn error:nil];
                }
            }
            n++;
        }
        closedir(d);
        LOG("[shader] warm-up: %d cached shaders compiled in %.0f ms\n", n, now_ms() - t0);
    });
}

static bool sync_shaders(void) {  // LARECOMP_SYNC_SHADERS: compile on first use, blocking (deterministic tests)
    static int v = -1;
    if (v < 0) v = getenv("LARECOMP_SYNC_SHADERS") != NULL;
    return v;
}

static void compile_program(Prog *pr) {
    NSError *err = nil;
    static MTLCompileOptions *vopts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ vopts = [MTLCompileOptions new]; vopts.preserveInvariance = YES; });
    double t0 = now_ms();
    // LARECOMP_SHADER_SALT=<text>: tag sources so Metal's disk cache misses (measure cold first-use compiles)
    NSString *salt = getenv("LARECOMP_SHADER_SALT") ? [NSString stringWithFormat:@"\n// %s\n", getenv("LARECOMP_SHADER_SALT")] : @"";
    id<MTLLibrary> vl = [dev newLibraryWithSource:[@(pr->vi->msl) stringByAppendingString:salt] options:vopts error:&err];
    if (!vl) { LOG("[shader] VS compile failed: %s\n%s\n", err.localizedDescription.UTF8String, pr->vi->msl); __atomic_store_n(&pr->failed, true, __ATOMIC_RELEASE); return; }
    id<MTLLibrary> fl = [dev newLibraryWithSource:[@(pr->fi->msl) stringByAppendingString:salt] options:nil error:&err];
    if (!fl) { LOG("[shader] FS compile failed: %s\n%s\n", err.localizedDescription.UTF8String, pr->fi->msl); __atomic_store_n(&pr->failed, true, __ATOMIC_RELEASE); return; }
    pr->vs = [vl newFunctionWithName:@"main0"];
    pr->fs = [fl newFunctionWithName:@"main0"];
    __atomic_fetch_add(&stat_compiles, 1, __ATOMIC_RELAXED);
    double dt = now_ms() - t0;
    @synchronized(cache) { stat_compile_ms += dt; }
    __atomic_store_n(&pr->ready, true, __ATOMIC_RELEASE);
}

static void translate_and_compile_program(Prog *pr, uint64_t vaddr, size_t vmax, uint64_t faddr, size_t fmax,
                                          ShaderKey vk, ShaderKey fk, bool save_msl) {
    pthread_mutex_lock(&g_translate_lock);
    maxwell_gmem_base = HEAP_BASE;
    maxwell_gmem_size = HEAP_MAX;
    {
        static int parsed;
        static unsigned long long dbg_addr;
        static unsigned dbg_pc;
        static int dbg_reg;
        if (!parsed) { parsed = 1; const char *e = getenv("LARECOMP_DBG_FS"); if (e) sscanf(e, "%llx:%x:%d", &dbg_addr, &dbg_pc, &dbg_reg); }
        maxwell_dbg_code = dbg_addr ? (const uint8_t *)(uintptr_t)dbg_addr : NULL;
        static unsigned long long dbg_vs;
        static int vparsed;
        if (!vparsed) { vparsed = 1; const char *e = getenv("LARECOMP_DBG_VS"); if (e) dbg_vs = strtoull(e, NULL, 16); }
        maxwell_dbg_vs = dbg_vs ? (const uint8_t *)(uintptr_t)dbg_vs : NULL;
        maxwell_dbg_pc = dbg_pc;
        maxwell_dbg_reg = dbg_reg;
    }
    ShaderInfo *vi = maxwell_translate((const uint8_t *)(uintptr_t)vaddr, vmax, STAGE_VERTEX, &vk);
    if (!vi->msl) {
        LOG("[shader] VS translate failed: %s (code %llx)\n", vi->error, (unsigned long long)vaddr);
        char path[128];
        snprintf(path, sizeof path, "build/shaders/fail_%llx_s0_code.bin", (unsigned long long)vaddr);
        FILE *f = fopen(path, "wb");
        if (f) { fwrite((void *)(uintptr_t)vaddr, 1, 0x4000, f); fclose(f); }
        pr->vi = vi;
        pthread_mutex_unlock(&g_translate_lock);
        __atomic_store_n(&pr->failed, true, __ATOMIC_RELEASE);
        return;
    }
    fk.vs_out_mask = vi->out_mask;
    ShaderInfo *fi = maxwell_translate((const uint8_t *)(uintptr_t)faddr, fmax, STAGE_FRAGMENT, &fk);
    pthread_mutex_unlock(&g_translate_lock);
    pr->vi = vi;
    pr->fi = fi;
    if (!fi->msl) {
        LOG("[shader] FS translate failed: %s\n", fi->error);
        __atomic_store_n(&pr->failed, true, __ATOMIC_RELEASE);
        return;
    }
    {   // Vulkan up_fix uses textureGather(tN); MSL emits tN.gather( / .gather_compare(
        const char *msl = fi->msl, *g = strstr(msl, ".gather");
        int slot = -1;
        while (g) {
            const char *q = g;
            while (q > msl && (q[-1] == ' ' || q[-1] == '\n' || q[-1] == '\t')) q--;
            if (q > msl && q[-1] >= '0' && q[-1] <= '9') {
                const char *d = q - 1;
                while (d > msl && d[-1] >= '0' && d[-1] <= '9') d--;
                if (d > msl && d[-1] == 't') { slot = atoi(d + 1); break; }
            }
            g = strstr(g + 7, ".gather");
        }
        pr->fs_gather = (slot >= 0 && slot < fi->ntex && slot < 64) ? (uint8_t)(2 + slot) : 1;
    }
    if (save_msl) {
        mkdir("build/msl", 0755);
        char path[256];
        snprintf(path, sizeof path, "build/msl/%llx_vs.metal", (unsigned long long)vaddr);
        FILE *f = fopen(path, "w"); if (f) { fputs(vi->msl, f); fclose(f); }
        snprintf(path, sizeof path, "build/msl/%llx_fs.metal", (unsigned long long)faddr);
        f = fopen(path, "w"); if (f) { fputs(fi->msl, f); fclose(f); }
    }
    shader_cache_note(vi->msl, fi->msl);
    compile_program(pr);
}

static Prog *get_program(NvnProgram *p, ShaderKey *vkey, ShaderKey *fkey, bool force_sync) {
    shader_cache_warm();
    if (!(p->stage_mask & 1) || !(p->stage_mask & 2)) return nil;
    // fast path: hash of the code addresses and keys
    uint64_t h = 0xcbf29ce484222325ull;
    for (int i = 0; i < 2; i++) { uint64_t a = p->stages[i].code_addr; for (int k = 0; k < 8; k++) { h ^= (a >> (k * 8)) & 0xFF; h *= 0x100000001B3ull; } }
    const uint8_t *vb = (const uint8_t *)vkey;
    for (size_t i = 0; i < sizeof *vkey; i++) { h ^= vb[i]; h *= 0x100000001B3ull; }
    for (int i = 0; i < 8; i++) { h ^= fkey->rt_kind[i]; h *= 0x100000001B3ull; }
    // soft_depth_cmp/raw + depth16_quant + color_remap change generated MSL — must be in the key
    // or passes with different sticky-encoder color_remap (e.g. 64x64 cubemap slot 0 vs 1600x900
    // G-buffer slot 5) reuse the wrong [[color(N)]] slot and drop the sky dome into the wrong RT.
    h ^= fkey->soft_depth_cmp; h *= 0x100000001B3ull;
    h ^= (uint8_t)fkey->soft_depth_mode; h *= 0x100000001B3ull;
    h ^= (uint8_t)fkey->depth16_quant; h *= 0x100000001B3ull;
    h ^= (uint8_t)fkey->depth24_quant; h *= 0x100000001B3ull;
    for (int i = 0; i < 8; i++) { h ^= fkey->color_remap[i]; h *= 0x100000001B3ull; }
    if (!h) h = 1;
    uint32_t slot = (uint32_t)(h ^ (h >> 31)) & (PROG_TAB - 1);
    while (prog_tab[slot].key && prog_tab[slot].key != h) slot = (slot + 1) & (PROG_TAB - 1);
    if (prog_tab[slot].key) {
        Prog *fp = (__bridge Prog *)prog_tab[slot].prog;
        if ((force_sync || sync_shaders()) && !__atomic_load_n(&fp->ready, __ATOMIC_ACQUIRE) && !__atomic_load_n(&fp->failed, __ATOMIC_ACQUIRE)) {
            while (!__atomic_load_n(&fp->ready, __ATOMIC_ACQUIRE) && !__atomic_load_n(&fp->failed, __ATOMIC_ACQUIRE)) usleep(200);
        }
        return __atomic_load_n(&fp->failed, __ATOMIC_ACQUIRE) ? nil : fp;
    }
    NSString *key = [NSString stringWithFormat:@"%llx/%llx/%@/%@/s%u r%u q%u q24%u rm%02x%02x%02x%02x%02x%02x%02x%02x%s",
                     p->stages[0].code_addr, p->stages[1].code_addr,
                     [NSData dataWithBytes:vkey length:sizeof *vkey], [NSData dataWithBytes:fkey->rt_kind length:8],
                     fkey->soft_depth_cmp, (unsigned)fkey->soft_depth_mode, fkey->depth16_quant ? 1u : 0u, fkey->depth24_quant ? 1u : 0u,
                     fkey->color_remap[0], fkey->color_remap[1], fkey->color_remap[2], fkey->color_remap[3],
                     fkey->color_remap[4], fkey->color_remap[5], fkey->color_remap[6], fkey->color_remap[7],
                     vkey->flip_x ? "/mirror" : ""];  // (NSData's description elides the middle of the key's bytes)
    Prog *pr = cache[key];
    if (pr) {
        prog_tab[slot].key = h;
        prog_tab[slot].prog = (__bridge void *)pr;
        if ((force_sync || sync_shaders()) && !__atomic_load_n(&pr->ready, __ATOMIC_ACQUIRE) && !__atomic_load_n(&pr->failed, __ATOMIC_ACQUIRE)) {
            while (!__atomic_load_n(&pr->ready, __ATOMIC_ACQUIRE) && !__atomic_load_n(&pr->failed, __ATOMIC_ACQUIRE)) usleep(200);
        }
        return __atomic_load_n(&pr->failed, __ATOMIC_ACQUIRE) ? nil : pr;
    }
    pr = [Prog new];
    cache[key] = pr;
    prog_tab[slot].key = h;
    prog_tab[slot].prog = (__bridge void *)pr;  // retained by the cache dictionary
    dump_program(p);
    uint64_t vaddr = p->stages[0].code_addr, faddr = p->stages[1].code_addr;
    size_t vmax = p->stages[0].const_offset ? p->stages[0].const_offset : 0x10000;
    size_t fmax = p->stages[1].const_offset ? p->stages[1].const_offset : 0x10000;
    ShaderKey vk = *vkey, fk = *fkey;
    static int save_msl = -1, sync_tr = -1;
    if (save_msl < 0) save_msl = getenv("LARECOMP_SAVE_MSL") != NULL;
    if (sync_tr < 0) sync_tr = getenv("LARECOMP_SYNC_TRANSLATE") != NULL;
    if (force_sync || sync_shaders() || sync_tr) {
        translate_and_compile_program(pr, vaddr, vmax, faddr, fmax, vk, fk, save_msl != 0);
        return __atomic_load_n(&pr->failed, __ATOMIC_ACQUIRE) ? nil : pr;
    }
    // Translate Maxwell->MSL, write shader cache, and compile off the render thread (eliminates ~20-90 ms
    // render-thread stalls when entering new areas; draws using this program skip until ready).
    dispatch_async(shader_build_queue(), ^{
        @autoreleasepool {
            translate_and_compile_program(pr, vaddr, vmax, faddr, fmax, vk, fk, save_msl != 0);
        }
    });
    return pr;
}

static bool fb_fetch_enabled(void) {
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("LARECOMP_FB_FETCH");
        bool env_ok = !(e && !strcmp(e, "0"));
        // Metal Framebuffer Fetch ([[color(K)]] fragment input) is supported on all Apple Silicon GPUs (Apple4+).
        on = env_ok && [dev supportsFamily:MTLGPUFamilyApple4] ? 1 : 0;
    }
    return on != 0;
}

#define FETCH_TAB 1024
static struct { uint64_t key; void *prog; } fetch_tab[FETCH_TAB];
static NSMutableArray<Prog *> *g_fetch_progs;

// Return (or asynchronously compile) a Framebuffer Fetch variant of `base` that reads fragment texture
// slots `slot[0..n)` directly from tile-memory color attachments `att[0..n)` via `[[color(K)]]`.
// While compiling in background, callers keep `base` and fall back to normal fbcopy (zero skipped draws).
static Prog *get_program_fetch(Prog *base, const uint8_t slot[4], const uint8_t att[4], int n) {
    if (!base || !base->fi || !base->fi->msl || n <= 0 || n > 4) return nil;
    uint64_t h = 0xcbf29ce484222325ull;
    uintptr_t bp = (uintptr_t)(__bridge void *)base;
    for (int k = 0; k < 8; k++) { h ^= (bp >> (k * 8)) & 0xFF; h *= 0x100000001B3ull; }
    for (int i = 0; i < n; i++) {
        h ^= (uint64_t)slot[i] | ((uint64_t)att[i] << 8) | ((uint64_t)(i + 1) << 16);
        h *= 0x100000001B3ull;
    }
    if (!h) h = 1;
    uint32_t idx = (uint32_t)(h ^ (h >> 27)) & (FETCH_TAB - 1);
    while (fetch_tab[idx].key && fetch_tab[idx].key != h) idx = (idx + 1) & (FETCH_TAB - 1);
    if (fetch_tab[idx].key) {
        Prog *hit = (__bridge Prog *)fetch_tab[idx].prog;
        if (hit->fetch_n != (uint8_t)n || memcmp(hit->fetch_slot, slot, (size_t)n) ||
            memcmp(hit->fetch_att, att, (size_t)n))
            return nil;
        return __atomic_load_n(&hit->failed, __ATOMIC_ACQUIRE) ? nil : hit;
    }
    if (!g_fetch_progs) g_fetch_progs = [NSMutableArray new];
    Prog *v = [Prog new];
    v->vs = base->vs;
    v->vi = base->vi;
    v->fi = base->fi;
    v->fs_gather = base->fs_gather;
    v->fetch_n = (uint8_t)n;
    memcpy(v->fetch_slot, slot, (size_t)n);
    memcpy(v->fetch_att, att, (size_t)n);
    uint64_t mask = 0;
    for (int i = 0; i < n; i++) if (slot[i] < 64) mask |= 1ull << slot[i];
    v->fetch_mask = mask;
    [g_fetch_progs addObject:v];
    fetch_tab[idx].key = h;
    fetch_tab[idx].prog = (__bridge void *)v;

    char why[192] = "";
    char *rewritten = msl_fb_fetch(base->fi->msl, slot, att, n, why, sizeof why);
    if (!rewritten) {
        __atomic_store_n(&v->failed, true, __ATOMIC_RELEASE);
        static uint64_t refused[16];
        static int nrefused;
        bool seen = false;
        for (int q = 0; q < nrefused; q++) seen |= refused[q] == g_cur_fs_hash;
        if (!seen && nrefused < 16) {
            refused[nrefused++] = g_cur_fs_hash;
            LOG("[fb-fetch] fs %016llx refused: %s\n", (unsigned long long)g_cur_fs_hash, why);
        }
        return nil;
    }
    shader_cache_note_stage('f', rewritten);
    char pairs[64] = "";
    for (int i = 0, l = 0; i < n && l < (int)sizeof pairs; i++)
        l += snprintf(pairs + l, sizeof pairs - (size_t)l, "%s%u->c%u", i ? ", " : "", slot[i], att[i]);
    LOG("[fb-fetch] fs %016llx: compiling variant (%d slot->color: %s)\n",
        (unsigned long long)g_cur_fs_hash, n, pairs);

    NSString *msl_str = [NSString stringWithUTF8String:rewritten];
    free(rewritten);
    void (^compile_fetch)(void) = ^{
        NSError *err = nil;
        double t0 = now_ms();
        NSString *salt = getenv("LARECOMP_SHADER_SALT") ? [NSString stringWithFormat:@"\n// %s\n", getenv("LARECOMP_SHADER_SALT")] : @"";
        id<MTLLibrary> fl = [dev newLibraryWithSource:[msl_str stringByAppendingString:salt] options:nil error:&err];
        if (!fl) {
            LOG("[fb-fetch] FS compile failed: %s\n", err.localizedDescription.UTF8String);
            __atomic_store_n(&v->failed, true, __ATOMIC_RELEASE);
            return;
        }
        v->fs = [fl newFunctionWithName:@"main0"];
        __atomic_fetch_add(&stat_compiles, 1, __ATOMIC_RELAXED);
        double dt = now_ms() - t0;
        @synchronized(cache) { stat_compile_ms += dt; }
        __atomic_store_n(&v->ready, true, __ATOMIC_RELEASE);
    };
    if (sync_shaders()) {
        compile_fetch();
        return __atomic_load_n(&v->failed, __ATOMIC_ACQUIRE) ? nil : v;
    }
    dispatch_async(shader_build_queue(), ^{ @autoreleasepool { compile_fetch(); } });
    return v;
}

static id<MTLSamplerState> sampler_for(NvnSamplerDesc *d) {
    if (d->backend) return (__bridge id<MTLSamplerState>)d->backend;
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.magFilter = d->mag_filter == 1 ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    uint32_t mf = d->min_filter;
    sd.minFilter = (mf == 1 || mf == 3 || mf == 5) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    sd.mipFilter = mf <= 1 ? MTLSamplerMipFilterNotMipmapped : (mf == 2 || mf == 3) ? MTLSamplerMipFilterNearest : MTLSamplerMipFilterLinear;
    MTLSamplerAddressMode modes[3];
    for (int i = 0; i < 3; i++) {
        switch (d->wrap[i]) {
        case 0: case 7: modes[i] = MTLSamplerAddressModeClampToEdge; break;
        case 1: modes[i] = MTLSamplerAddressModeRepeat; break;
        case 2: case 3: modes[i] = MTLSamplerAddressModeMirrorClampToEdge; break;
        case 4: case 5: modes[i] = MTLSamplerAddressModeClampToBorderColor; break;
        case 6: modes[i] = MTLSamplerAddressModeMirrorRepeat; break;
        default: modes[i] = MTLSamplerAddressModeRepeat;
        }
    }
    sd.sAddressMode = modes[0]; sd.tAddressMode = modes[1]; sd.rAddressMode = modes[2];
    if (modes[0] == MTLSamplerAddressModeClampToBorderColor || modes[1] == MTLSamplerAddressModeClampToBorderColor ||
        modes[2] == MTLSamplerAddressModeClampToBorderColor) {
        // The guest's border colour (Metal has only these three; others to the nearest - a compare sampler by its red,
        // the depth compared). Left at Metal's transparent black, the sun's shadow lookups beyond a cascade's map
        // compared against depth 0: in shadow - BOTW multiplies the next cascade's result into a partly lit one there,
        // and the mid-distance grass showed flickering black specks.
        const float *c = d->border;
        if (c[0] == 0 && c[1] == 0 && c[2] == 0 && c[3] == 0) sd.borderColor = MTLSamplerBorderColorTransparentBlack;
        else if (c[0] == 0 && c[1] == 0 && c[2] == 0 && c[3] == 1) sd.borderColor = MTLSamplerBorderColorOpaqueBlack;
        else if (c[0] == 1 && c[1] == 1 && c[2] == 1 && c[3] == 1) sd.borderColor = MTLSamplerBorderColorOpaqueWhite;
        else if (d->compare_mode) sd.borderColor = c[0] >= 0.5f ? MTLSamplerBorderColorOpaqueWhite : MTLSamplerBorderColorOpaqueBlack;
        else sd.borderColor = (c[0] + c[1] + c[2]) >= 1.5f ? MTLSamplerBorderColorOpaqueWhite
                              : c[3] >= 0.5f ? MTLSamplerBorderColorOpaqueBlack : MTLSamplerBorderColorTransparentBlack;
        static int nlog;
        if (d->compare_mode && nlog < 4 && getenv("LARECOMP_LOG_BORDER")) {
            nlog++;
            LOG("[sampler] compare border %g %g %g %g\n", c[0], c[1], c[2], c[3]);
        }
    }
    sd.lodMinClamp = d->lod_min;
    sd.lodMaxClamp = d->lod_max > 1000 ? FLT_MAX : d->lod_max;
    if (d->max_aniso > 1) sd.maxAnisotropy = (NSUInteger)fminf(d->max_aniso, 16);
    // BOTW asks for 1x anisotropy nearly everywhere, so terrain at grazing angles blurs and shimmers.
    // Apple GPUs filter anisotropically almost for free (16x measured ~0 fps on an M4, 2026-12-10),
    // so floor mipmapped colour samplers at 16x; the guest's LOD clamps stay untouched, and shadow
    // (compare) samplers keep the guest's value. LARECOMP_ANISO=<n> sets the floor (0: the guest's).
    static int aniso_floor = -1;
    if (aniso_floor < 0) { const char *e = getenv("LARECOMP_ANISO"); aniso_floor = e ? atoi(e) : 16; }
    if (mf > 1 && !d->compare_mode && aniso_floor > 0)
        sd.maxAnisotropy = MAX((NSUInteger)sd.maxAnisotropy, (NSUInteger)MIN(aniso_floor, 16));
    if (d->lod_bias != 0 && getenv("LARECOMP_LOG_BIAS"))
        LOG("[sampler] lod bias %g (min filter %u, aniso %g)\n", d->lod_bias, mf, d->max_aniso);
    static float lodmin = -1;  // LARECOMP_LOD_MIN=<n>: skip the n sharpest mips everywhere (aliasing experiments)
    if (lodmin < 0) lodmin = getenv("LARECOMP_LOD_MIN") ? (float)atof(getenv("LARECOMP_LOD_MIN")) : 0;
    if (lodmin > 0 && mf > 1) sd.lodMinClamp = fmaxf(sd.lodMinClamp, lodmin);
    static int stest = -1;  // LARECOMP_SAMPLER_TEST: full mip range + 16x aniso on mipmapped samplers (moire test)
    if (stest < 0) stest = getenv("LARECOMP_SAMPLER_TEST") != NULL;
    if (stest && mf > 1) { sd.lodMinClamp = 0; sd.lodMaxClamp = FLT_MAX; sd.maxAnisotropy = 16; }
    if (getenv("LARECOMP_LOG_SAMPLERS"))
        LOG("[sampler] min %u mag %u lod %g..%g aniso %g wrap %u %u\n", mf, d->mag_filter, d->lod_min, d->lod_max, d->max_aniso,
            d->wrap[0], d->wrap[1]);
    if (d->compare_mode) sd.compareFunction = getenv("LARECOMP_NO_SHADOW") ? MTLCompareFunctionAlways : compare_fn((uint8_t)d->compare_func);
    sd.supportArgumentBuffers = NO;
    id<MTLSamplerState> s = [dev newSamplerStateWithDescriptor:sd];
    d->backend = (void *)CFBridgingRetain(s);
    return s;
}

static id<MTLSamplerState> default_sampler(void) {
    static id<MTLSamplerState> s;
    if (!s) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
        s = [dev newSamplerStateWithDescriptor:sd];
    }
    return s;
}

static id<MTLTexture> dummy_texture(int type) {
    static id<MTLTexture> t[10];
    if (!t[type]) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor new];
        d.pixelFormat = MTLPixelFormatRGBA8Unorm;
        d.width = d.height = 1;
        d.textureType = type == TEXTYPE_CUBE ? MTLTextureTypeCube : type == TEXTYPE_3D ? MTLTextureType3D
                      : type == TEXTYPE_2D_ARRAY ? MTLTextureType2DArray : type == TEXTYPE_1D ? MTLTextureType1D
                      : MTLTextureType2D;
        t[type] = [dev newTextureWithDescriptor:d];
    }
    return t[type];
}

static MTLTextureType mtl_type_for(int t) {
    switch (t) {
    case TEXTYPE_1D: return MTLTextureType1D;
    case TEXTYPE_3D: return MTLTextureType3D;
    case TEXTYPE_CUBE: return MTLTextureTypeCube;
    case TEXTYPE_2D_ARRAY: return MTLTextureType2DArray;
    case TEXTYPE_CUBE_ARRAY: return MTLTextureTypeCubeArray;
    case TEXTYPE_1D_ARRAY: return MTLTextureType1DArray;
    default: return MTLTextureType2D;
    }
}

// NVN texture/view component swizzle (same enum values as MTLTextureSwizzle), applied as a view.
static id<MTLTexture> apply_swizzle(id<MTLTexture> tex, NvnTexture *t, const NvnTextureView *v, bool has_view) {
    const uint8_t *sw = (has_view && (v->setmask & 8)) ? v->swizzle : t->swizzle;
    uint8_t c[4];
    for (int i = 0; i < 4; i++) c[i] = sw[i] <= 5 ? sw[i] : (uint8_t)(2 + i);
    if (!c[0] && !c[1] && !c[2] && !c[3]) return tex;  // never set: identity (a BC5->ASTC LA texture has a descriptor swizzle)
    if (!renderer_bc_native() && bcf_target(t->format) == BCF_ASTC_LA) {
        // The LA block holds logical (R,G) in (L,A): a view's (R,G,B,A) channels become (R,A,0,1).
        static const uint8_t remap[6] = {0, 3, 4, 5, 4, 5};  // R G B A Zero One -> R A Zero One Zero One
        for (int i = 0; i < 4; i++) c[i] = remap[c[i]];
    }
    if (renderer_format_alpha_one(t->format))
        for (int i = 0; i < 4; i++) if (c[i] == MTLTextureSwizzleAlpha) c[i] = MTLTextureSwizzleOne;
    if (c[0] == 2 && c[1] == 3 && c[2] == 4 && c[3] == (renderer_format_alpha_one(t->format) ? 1 : 5)) return tex;
    if (tex.sampleCount > 1 || renderer_format_is_depth(t->format)) return tex;
    uint32_t swz = c[0] | c[1] << 8 | c[2] << 16 | (uint32_t)c[3] << 24;
    MTLTextureSwizzleChannels chans = MTLTextureSwizzleChannelsMake(c[0], c[1], c[2], c[3]);
    id<MTLTexture> view = view_cached(tex, 0x5000000000000000ull | swz, ^{
        NSUInteger slices = tex.textureType == MTLTextureType3D ? 1 : tex.arrayLength * (tex.textureType == MTLTextureTypeCube || tex.textureType == MTLTextureTypeCubeArray ? 6 : 1);
        return [tex newTextureViewWithPixelFormat:tex.pixelFormat textureType:tex.textureType
                                           levels:NSMakeRange(0, tex.mipmapLevelCount) slices:NSMakeRange(0, slices)
                                          swizzle:chans];
    });
    return view;
}

// Upload helper: a separate command buffer, committed now so it runs before the current pass.
// What a shader samples: the view, swizzle and texture type of `base` (t's texture or a same-shaped snapshot of it).
static id<MTLTexture> sampled_view(id<MTLTexture> base, NvnTexture *t, const NvnTextureView *v, bool has_view, int want_type) {
    id<MTLTexture> tex = view_of(base, t, v, has_view, false);
    tex = apply_swizzle(tex, t, v, has_view);
    MTLTextureType want = mtl_type_for(want_type);
    if (tex.textureType != want && tex.textureType != MTLTextureType2DMultisample) {
        id<MTLTexture> src = tex;
        if (want == MTLTextureType2D && (tex.textureType == MTLTextureType2DArray || tex.textureType == MTLTextureTypeCube))
            tex = view_cached(src, 0x6000000000000000ull | 1, ^{ return [src newTextureViewWithPixelFormat:src.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(0, src.mipmapLevelCount) slices:NSMakeRange(0, 1)]; });
        else if (want == MTLTextureType2DArray && tex.textureType == MTLTextureType2D)
            tex = view_cached(src, 0x6000000000000000ull | 2, ^{ return [src newTextureViewWithPixelFormat:src.pixelFormat textureType:MTLTextureType2DArray levels:NSMakeRange(0, src.mipmapLevelCount) slices:NSMakeRange(0, 1)]; });
        else if (want == MTLTextureTypeCube && tex.textureType == MTLTextureType2DArray && tex.arrayLength >= 6)
            tex = view_cached(src, 0x6000000000000000ull | 3, ^{ return [src newTextureViewWithPixelFormat:src.pixelFormat textureType:MTLTextureTypeCube levels:NSMakeRange(0, src.mipmapLevelCount) slices:NSMakeRange(0, 6)]; });
        else if (want == MTLTextureTypeCubeArray && tex.textureType == MTLTextureTypeCube)
            tex = view_cached(src, 0x6000000000000000ull | 4, ^{ return [src newTextureViewWithPixelFormat:src.pixelFormat textureType:MTLTextureTypeCubeArray levels:NSMakeRange(0, src.mipmapLevelCount) slices:NSMakeRange(0, 6)]; });
        else if (want == MTLTextureTypeCube && tex.textureType == MTLTextureTypeCubeArray && tex.arrayLength >= 1)
            tex = view_cached(src, 0x6000000000000000ull | 5, ^{ return [src newTextureViewWithPixelFormat:src.pixelFormat textureType:MTLTextureTypeCube levels:NSMakeRange(0, src.mipmapLevelCount) slices:NSMakeRange(0, 6)]; });
        else {
            static int nlog;
            if (nlog++ < 30) LOG("[tex] type mismatch: want %lu have %lu (%ux%ux%u target %u fmt %#x arr %lu)\n", (unsigned long)want,
                                 (unsigned long)tex.textureType, t->width, t->height, t->depth, t->target, t->format, (unsigned long)tex.arrayLength);
            return dummy_texture(want_type);
        }
    }
    return tex;
}

static id<MTLTexture> sampled_texture(NvnTexture *t, const NvnTextureView *v, bool has_view, int want_type) {
    // uploads (if the CPU-side contents changed) go into their own command buffer, committed before
    // the current one so they land first
    return sampled_view(renderer_texture(t, nil, false), t, v, has_view, want_type);
}


// ---- render-target feedback: a draw that samples one of the pass's own attachments (e.g. depth
// bound for testing while the shader reads it) gets a snapshot copy, as sampling an attachment of the
// current Metal pass is undefined.
static NvnTexture *feedback_tex[4];
static id<MTLTexture> feedback_copy[4];
static int nfeedback;
static id<MTLTexture> g_soft_depth_copy;  // blit snapshot for soft Equal/NotEqual (never sample live attachment)
static NvnTexture *g_soft_depth_src;
static id<MTLTexture> g_soft_depth_mtl;
static uint64_t g_soft_depth_seq;
static uint64_t g_soft_depth_copied_seq;
static uint64_t g_depth_store_seq;  // bumped when material-ID depth is stored
// Snapshots stay valid until their texture is written again (a draw writing that attachment, a clear, copy or
// compute). Soft particles (grass-cut leaves, smoke) sample the depth buffer they're tested against but don't
// write it, so a burst of them shares one snapshot instead of a pass break + full-screen copy per draw.
static const char *snap_why[8];
static const char *snap_reason = "?";
static void snapshots_invalidate(NvnTexture *t) {  // NULL = all
    for (int i = 0; i < 8; i++) if ((!t || snap_tex[i] == t) && snap_ok[i]) { snap_ok[i] = false; snap_fb_dirty[i] = false; snap_why[i] = snap_reason; }
}
static void snapshots_mark_fb_dirty(NvnTexture *t) {
    for (int i = 0; i < 8; i++) if (snap_tex[i] == t && snap_ok[i]) snap_fb_dirty[i] = true;
}
static void snapshots_flush_fb_dirty(const char *why) {
    for (int i = 0; i < 8; i++)
        if (snap_fb_dirty[i]) { snap_fb_dirty[i] = false; if (snap_ok[i]) { snap_ok[i] = false; snap_why[i] = why; } }
}

// The bound texture's handle: the texture-pool slot's, or a bindless access's 32-bit handle from a uniform buffer
// (vulkan/exec.c shader_texture_handle).
static uint64_t shader_texture_handle(int stage, const ShaderTexture *st_) {
    const Range *u = NULL;
    if (st_->bindless)
        u = st_->bindless_cbuf >= (uint32_t)cbuf_base && st_->bindless_cbuf < (uint32_t)cbuf_base + 18
                ? &st.ubuf[stage][st_->bindless_cbuf - (uint32_t)cbuf_base] : NULL;
    return metal_texture_handle(st_->bindless, st_->handle_offset, u ? u->addr : 0, u ? u->size : 0,
                                st_->bindless_offset, st.tex[stage], 32);
}

static NvnTexture *shader_texture_object(int stage, ShaderTexture *st_) {
    uint64_t h = shader_texture_handle(stage, st_);
    uint32_t tic = h & 0xFFFFF;
    if (!h || !st.tpool || tic >= (uint32_t)st.tpool->count) return NULL;
    return ((NvnTexEntry *)st.tpool->entries)[tic].tex;
}

static bool is_attachment(NvnTexture *t) {
    if (!t) return false;
    if (t == st.rt.depth) return true;
    for (int i = 0; i < st.rt.ncolor; i++) if (t == st.rt.color[i]) return true;
    return false;
}

// Attachments the current pass has written (bit 8: depth, bits 0-7: colour slots). A draw may sample an attachment
// that is bound but has not been written since the pass started: Metal validation allows the read, and its contents
// are still exactly what the pass loaded, so no snapshot copy or pass break is needed (the soft-particle depth reads,
// and MRT targets a pass only reads). This is the one in-place case that is unconditionally safe; after a write the
// current code still copies.
static uint32_t attachment_bit(NvnTexture *t) {
    if (!t) return 0;
    if (t == st.rt.depth) return 1u << 8;
    for (int i = 0; i < st.rt.ncolor && i < 8; i++) if (t == st.rt.color[i]) return 1u << i;
    return 0;
}
static bool attachment_written_now(NvnTexture *t, Prog *pr) {
    if (!t) return false;
    if (t == st.rt.depth) return st.ds[0] && st.ds[1];  // depth test + depth write
    for (int i = 0; i < st.rt.ncolor && i < 8; i++)
        if (t == st.rt.color[i])
            return ((st.channel_mask >> (i * 4)) & 0xF) != 0 &&
                   (!pr || !pr->fi || ((pr->fi->out_mask >> (i * 4)) & 0xF) != 0);
    return false;
}

// A pass may render one mip or layer of a texture while sampling its others (BOTW's post-process chains): that is no
// hazard, so it needs no snapshot and no pass break. Anything this can't tell apart counts as overlapping.
static bool view_range_has(const NvnTextureView *v, bool has_view, uint32_t level, uint32_t layer, bool layers) {
    if (has_view && (v->setmask & 1)) {
        if (level < v->base_level) return false;
        if (v->num_levels && level >= (uint32_t)v->base_level + v->num_levels) return false;
    }
    if (layers && has_view && (v->setmask & 2)) {
        if (layer < v->min_layer) return false;
        if (v->num_layers && layer >= (uint32_t)v->min_layer + v->num_layers) return false;
    }
    return true;
}
static bool sample_overlaps_attachment(int stage, ShaderTexture *st_, NvnTexture *t) {
    uint64_t h = shader_texture_handle(stage, st_);
    uint32_t tic = h & 0xFFFFF;
    if (!h || !st.tpool || tic >= (uint32_t)st.tpool->count) return true;
    NvnTexEntry *e = &((NvnTexEntry *)st.tpool->entries)[tic];
    if (e->tex != t || t->target == 2) return true;  // (3D: an attachment is one depth plane of what is sampled)
    bool layers = st_->type != TEXTYPE_CUBE && st_->type != TEXTYPE_CUBE_ARRAY;
    if (t == st.rt.depth) {
        uint32_t lv = st.rt.has_dview && (st.rt.dview.setmask & 1) ? st.rt.dview.base_level : 0;
        uint32_t ly = st.rt.has_dview && (st.rt.dview.setmask & 2) ? st.rt.dview.min_layer : 0;
        if (view_range_has(&e->view, e->has_view, lv, ly, layers)) return true;
    }
    for (int i = 0; i < st.rt.ncolor && i < 8; i++) {
        if (st.rt.color[i] != t) continue;
        uint32_t lv = st.rt.has_cview[i] && (st.rt.cview[i].setmask & 1) ? st.rt.cview[i].base_level : 0;
        uint32_t ly = st.rt.has_cview[i] && (st.rt.cview[i].setmask & 2) ? st.rt.cview[i].min_layer : 0;
        if (view_range_has(&e->view, e->has_view, lv, ly, layers)) return true;
    }
    return false;
}

// Depth detour pass (feedback without the snapshot blit): a draw whose vertex shader samples the pass's
// depth attachment while depth test/write are off (BOTW's terrain-height fetch, fs 12830618: ds 0/0) can
// render in a pass that simply omits the depth attachment: end the current pass (depth stores, becoming
// sampleable), clear st.rt.depth for this draw only, sample the live depth texture, restore after the draw.
// Saves the scissored depth blit (and its reload) on every such draw; costs the pass break the blit already
// forced. LARECOMP_FB_DEPTH_DETOUR=0 keeps the snapshot copy for every draw.
static RtState fb_detour_saved_rt;
static bool fb_detour_active;
static void fb_detour_restore(void) {
    if (!fb_detour_active) return;
    st.rt = fb_detour_saved_rt;
    st.rt_dirty = true;
    fb_detour_active = false;
}

static void resolve_feedback(Prog **ppr, bool soft_depth) {
    Prog *pr = *ppr;
    if (fb_detour_active) {  // (leaked past a draw exit: restore rather than lose the guest's RT set)
        static int warned;
        if (warned++ < 4) LOG("[feedback] detour state leaked past draw end, restoring\n");
        fb_detour_restore();
    }
    nfeedback = 0;
    static int off = -1;
    if (off < 0) off = getenv("LARECOMP_NO_FEEDBACK") != NULL;
    if (off) return;
    ShaderInfo *infos[2] = {pr->vi, pr->fi};
    // Metal Framebuffer Fetch: rewrite fragment color-attachment feedback reads into [[color(K)]]
    // so decal/blend draws stay in Apple Silicon TBDR tile memory with zero fbcopy and zero pass breaks.
    uint64_t fa_mask = 0;
    if (fb_fetch_enabled() && !pr->fetch_n && st.rt.ncolor >= 2 && st.rt.ncolor <= 6 && !(st.ds[0] && st.ds[1])) {
        uint8_t fa_slot[4], fa_att[4];
        int fa_n = 0;
        bool fa_ok = true;
        for (int sg = 0; sg < 2 && fa_ok; sg++)
            for (int i = 0; i < infos[sg]->ntex && fa_ok; i++) {
                uint64_t h = shader_texture_handle(sg, &infos[sg]->tex[i]);
                uint32_t tic = h & 0xFFFFF;
                if (!h || !st.tpool || tic >= (uint32_t)st.tpool->count) continue;
                NvnTexEntry *e = &((NvnTexEntry *)st.tpool->entries)[tic];
                NvnTexture *t = e->tex;
                if (!is_attachment(t)) continue;
                uint32_t abit = attachment_bit(t);
                if (abit && !attachment_written_now(t, pr) && !(g_pass_written & abit)) continue;
                if (!sample_overlaps_attachment(sg, &infos[sg]->tex[i], t)) continue;
                if (sg != 1 || t == st.rt.depth) { fa_ok = false; break; }
                int k = -1;
                for (int c = 0; c < st.rt.ncolor && c < 8; c++) if (st.rt.color[c] == t) { k = c; break; }
                if (k < 0) { fa_ok = false; break; }
                const ShaderTexture *tx = &infos[sg]->tex[i];
                uint32_t att_fmt = (st.rt.has_cview[k] && (st.rt.cview[k].setmask & 4)) ? st.rt.cview[k].format : t->format;
                uint32_t samp_fmt = (e->has_view && (e->view.setmask & 4)) ? e->view.format : t->format;
                const uint8_t *sw = (e->has_view && (e->view.setmask & 8)) ? e->view.swizzle : t->swizzle;
                bool sw_id = (!sw[0] && !sw[1] && !sw[2] && !sw[3]) ||
                             (sw[0] == 2 && sw[1] == 3 && sw[2] == 4 && sw[3] == 5);
                bool att_blend = false;
                for (int gi = 0; gi < 8; gi++)
                    if (g_rt_remap[gi] == (uint8_t)k && ((st.color_state[0] >> gi) & 1)) { att_blend = true; break; }
                const char *why = fa_n >= 4 ? "more than 4" :
                                  i >= 64 ? "slot >= 64" :
                                  (tx->type != TEXTYPE_2D || tx->shadow || tx->is_array || tx->is_image) ? "not plain 2D" :
                                  t->samples > 1 ? "MSAA" :
                                  rt_kind(att_fmt) != 0 ? "integer RT" :
                                  samp_fmt != att_fmt ? "view format mismatch" :
                                  !sw_id ? "non-identity swizzle" :
                                  att_blend ? "hardware blend enabled" : NULL;
                if (why) {
                    fa_ok = false;
                    static uint64_t told[16];
                    static int ntold;
                    bool seen = false;
                    for (int q = 0; q < ntold; q++) seen |= told[q] == g_cur_fs_hash;
                    if (!seen && ntold < 16) {
                        told[ntold++] = g_cur_fs_hash;
                        LOG("[fb-fetch] fs %016llx ineligible (slot %d -> c%d: %s)\n",
                            (unsigned long long)g_cur_fs_hash, i, k, why);
                    }
                    break;
                }
                fa_slot[fa_n] = (uint8_t)i;
                fa_att[fa_n] = (uint8_t)k;
                fa_n++;
            }
        if (fa_ok && fa_n > 0) {
            Prog *v = get_program_fetch(pr, fa_slot, fa_att, fa_n);
            if (v && __atomic_load_n(&v->ready, __ATOMIC_ACQUIRE)) {
                fa_mask = v->fetch_mask;
                *ppr = v;
                pr = v;
                stat_fb_fetch++;
            }
        }
    }
    for (int sg = 0; sg < 2; sg++)
        for (int i = 0; i < infos[sg]->ntex; i++) {
            if (sg == 1 && i < 64 && (fa_mask & (1ull << i))) continue;  // served in-tile via [[color(K)]]
            NvnTexture *t = shader_texture_object(sg, &infos[sg]->tex[i]);
            if (!is_attachment(t)) continue;
            uint32_t abit = attachment_bit(t);
            if (abit && !attachment_written_now(t, pr) && !(g_pass_written & abit)) continue;  // read in place
            if (!sample_overlaps_attachment(sg, &infos[sg]->tex[i], t)) continue;  // other mips/layers: read in place
            bool have = false;
            for (int k = 0; k < nfeedback; k++) have |= feedback_tex[k] == t;
            if (have || nfeedback == 4) continue;
            if (!g_snap_copies) g_snap_copies = [NSMutableDictionary new];
            NSMutableDictionary *copies = g_snap_copies;
            NSValue *key = [NSValue valueWithPointer:t];
            static int nosnap = -1;
            if (nosnap < 0) nosnap = getenv("LARECOMP_NO_SNAPSHOT_REUSE") != NULL;
            int si = -1;
            for (int k = 0; k < 8; k++) if (snap_tex[k] == t) si = k;
            // Compute physical scissor rect for 2D single-mip/slice feedback copies (avoids full-screen blit on local decals).
            id<MTLTexture> cur_src = renderer_texture(t, nil, true);
            static int no_fb_sc = -1;
            if (no_fb_sc < 0) no_fb_sc = getenv("LARECOMP_NO_FB_SCISSOR") != NULL;
            bool can_sc = !no_fb_sc && cur_src && cur_src.textureType == MTLTextureType2D &&
                          cur_src.mipmapLevelCount == 1 && cur_src.arrayLength == 1 && cur_src.sampleCount == 1;
            int rx0 = 0, ry0 = 0, rx1 = cur_src ? (int)cur_src.width : 0, ry1 = cur_src ? (int)cur_src.height : 0;
            if (can_sc) {
                float sx, sy;
                renderer_texture_scale(t, &sx, &sy);
                int sx0 = (int)floor(st.scissor[0][0] * (double)sx);
                int sy0 = (int)floor(st.scissor[0][1] * (double)sy);
                int sx1 = st.scissor[0][2] >= 16384 ? rx1 : (int)ceil(((double)st.scissor[0][0] + st.scissor[0][2]) * sx);
                int sy1 = st.scissor[0][3] >= 16384 ? ry1 : (int)ceil(((double)st.scissor[0][1] + st.scissor[0][3]) * sy);
                if (sx0 < 0) sx0 = 0;
                if (sy0 < 0) sy0 = 0;
                if (sx1 > rx1) sx1 = rx1;
                if (sy1 > ry1) sy1 = ry1;
                if (sx1 > sx0 && sy1 > sy0) { rx0 = sx0; ry0 = sy0; rx1 = sx1; ry1 = sy1; }
            }
            // A draw that writes the same depth buffer it samples can't depend on what it reads (that is undefined on the
            // Switch too): seen in the shadow-map pass, whose material shader still declares the shadow map from the
            // main pass. Any earlier snapshot does; no copy, no pass break.
            bool self_write = t == st.rt.depth && st.ds[0] && st.ds[1];
            bool rect_ok = !can_sc || (si >= 0 && snap_sc[si][0] <= rx0 && snap_sc[si][1] <= ry0 &&
                                       snap_sc[si][2] >= rx1 && snap_sc[si][3] >= ry1);
            if (!nosnap && si >= 0 && ((snap_ok[si] && rect_ok) || self_write) && copies[key]) {  // unchanged since the last snapshot
                feedback_tex[nfeedback] = t;
                feedback_copy[nfeedback++] = copies[key];
                continue;
            }
            // Depth detour (see fb_detour_saved_rt above): replace this copy with an attachment-free pass.
            {
                static int detour_on = -1;
                if (detour_on < 0) { const char *e = getenv("LARECOMP_FB_DEPTH_DETOUR"); detour_on = !(e && !strcmp(e, "0")); }
                if (detour_on && !fb_detour_active && t == st.rt.depth && sg == 0 && !soft_depth && !st.ds[0] && !st.ds[1] &&
                    pr->fi && !pr->fi->writes_depth && !renderer_format_has_stencil(t->format)) {
                    end_pass();  // store the pass: the depth texture is now complete and sampleable live
                    fb_detour_saved_rt = st.rt;
                    st.rt.depth = NULL;
                    st.rt.has_dview = 0;
                    st.rt_dirty = true;
                    fb_detour_active = true;
                    stat_fb_detour++;
                    hitch_note_fb(t, 0, true, true);
                    static int nlog;
                    if (getenv("LARECOMP_LOG_FEEDBACK") && nlog++ < 12)
                        LOG("[feedback] depth detour (no copy) fs %016llx %ux%u fmt %#x\n", (unsigned long long)g_cur_fs_hash,
                            t->width, t->height, t->format);
                    continue;
                }
            }
            stat_feedback_copies++;
            static int logfb = -1;
            if (logfb < 0) logfb = getenv("LARECOMP_LOG_FEEDBACK") != NULL;
            if (logfb && stat_feedback_copies % 50 == 1)
                LOG("[feedback] copy %s %ux%u fmt %#x stage %d fs %016llx (last invalidated by %s) ds %d/%d/%d stencil %d ncolor %d c0 %ux%u fmt %#x mask %x\n", t == st.rt.depth ? "DEPTH" : "COLOR",
                    t->width, t->height, t->format, sg, (unsigned long long)g_cur_fs_hash, si >= 0 ? snap_why[si] : "new",
                    st.ds[0], st.ds[1], st.ds[2], st.ds[3], st.rt.ncolor, st.rt.ncolor && st.rt.color[0] ? st.rt.color[0]->width : 0,
                    st.rt.ncolor && st.rt.color[0] ? st.rt.color[0]->height : 0, st.rt.ncolor && st.rt.color[0] ? st.rt.color[0]->format : 0, st.channel_mask);
            end_pass();
            id<MTLTexture> src = renderer_texture(t, nil, true);
            // The snapshot has the texture's whole shape (all mips and slices): the shader samples it through the same
            // view as the live texture, which may select another mip or layer than level 0 / slice 0.
            id<MTLTexture> dst = copies[key];
            if (!dst || dst.width != src.width || dst.height != src.height || dst.depth != src.depth
                || dst.pixelFormat != src.pixelFormat || dst.textureType != src.textureType
                || dst.mipmapLevelCount != src.mipmapLevelCount || dst.arrayLength != src.arrayLength
                || dst.sampleCount != src.sampleCount) {
                MTLTextureDescriptor *d = [MTLTextureDescriptor new];
                d.textureType = src.textureType;
                d.pixelFormat = src.pixelFormat;
                d.width = src.width; d.height = src.height; d.depth = src.depth;
                d.mipmapLevelCount = src.mipmapLevelCount;
                d.arrayLength = src.arrayLength;
                d.sampleCount = src.sampleCount;
                d.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
                d.storageMode = MTLStorageModePrivate;
                snapshot_views_forget(dst);
                dst = [dev newTextureWithDescriptor:d];
                copies[key] = dst;
            }
            id<MTLBlitCommandEncoder> b = [cb() blitCommandEncoder];
            if (can_sc && (rx0 > 0 || ry0 > 0 || rx1 < (int)src.width || ry1 < (int)src.height)) {
                NSUInteger cw = (NSUInteger)(rx1 - rx0), ch = (NSUInteger)(ry1 - ry0);
                [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake((NSUInteger)rx0, (NSUInteger)ry0, 0)
                        sourceSize:MTLSizeMake(cw, ch, 1) toTexture:dst destinationSlice:0 destinationLevel:0
                 destinationOrigin:MTLOriginMake((NSUInteger)rx0, (NSUInteger)ry0, 0)];
                stat_feedback_px += (uint64_t)cw * ch;
                hitch_note_fb(t, (uint64_t)cw * ch, t == st.rt.depth, false);
            } else {
                [b copyFromTexture:src toTexture:dst];
                if (src) stat_feedback_px += (uint64_t)src.width * src.height;
                hitch_note_fb(t, src ? (uint64_t)src.width * src.height : 0, t == st.rt.depth, false);
                rx0 = 0; ry0 = 0; rx1 = src ? (int)src.width : 0; ry1 = src ? (int)src.height : 0;
            }
            [b endEncoding];
            feedback_tex[nfeedback] = t;
            feedback_copy[nfeedback++] = dst;
            if (si < 0) { static int rr; si = rr++ & 7; snap_tex[si] = t; }
            snap_ok[si] = true;
            snap_fb_dirty[si] = false;
            snap_sc[si][0] = rx0; snap_sc[si][1] = ry0; snap_sc[si][2] = rx1; snap_sc[si][3] = ry1;
            st.rt_dirty = true;  // the pass resumes (loading) after the copy
        }
}

static void bind_textures(int stage, ShaderInfo *si, uint64_t fetch_mask) {
    if (stage == 1) scene_up_bound_mask = 0;
    id<MTLSamplerState> smap_states[MSL_MAX_SAMPLERS];
    uint32_t smap[64] = {0};
    int smap_n = 0;
    bool smap_more = false;
    for (int i = 0; i < si->ntex; i++) {
        ShaderTexture *st_ = &si->tex[i];
        if (stage == 1 && i < 64 && (fetch_mask & (1ull << i))) {
            tex_sc[stage][i][0] = tex_sc[stage][i][1] = 1;
            tex_wh[stage][i][0] = tex_wh[stage][i][1] = 0;
            tex_bias[stage][i] = 0;
            enc_set_tex(enc, stage, dummy_texture(st_->type), i);
            if (si->ntex <= MSL_MAX_SAMPLERS) enc_set_smp(enc, stage, default_sampler(), i);
            continue;
        }
        uint64_t h = shader_texture_handle(stage, st_);
        id<MTLTexture> tex = nil;
        id<MTLSamplerState> smp = nil;
        uint32_t tic = h & 0xFFFFF, tsc = (uint32_t)(h >> 20) & 0xFFF;
        tex_sc[stage][i][0] = tex_sc[stage][i][1] = 1;
        float guest_bias = 0.0f;
        if (i < 64) { tex_wh[stage][i][0] = tex_wh[stage][i][1] = 0; tex_bias[stage][i] = 0; }
        if (h && st.tpool && tic < (uint32_t)st.tpool->count) {
            NvnTexEntry *e = &((NvnTexEntry *)st.tpool->entries)[tic];
            if (e->tex) tex = sampled_texture(e->tex, &e->view, e->has_view, st_->type);
            if (e->tex && i < 64) {
                renderer_texture_scale(e->tex, &tex_sc[stage][i][0], &tex_sc[stage][i][1]);
                tex_wh[stage][i][0] = e->tex->width; tex_wh[stage][i][1] = e->tex->height;
            }
            for (int k = 0; k < nfeedback; k++)
                if (e->tex == feedback_tex[k])
                    tex = sampled_view(feedback_copy[k], e->tex, &e->view, e->has_view, st_->type);
            if (stage == 1 && scene_up_tex && e->tex == scene_up_tex && scene_up_img) {
                tex = scene_up_img;
                if (i < 64) {
                    tex_sc[1][i][0] = scene_up_sx; tex_sc[1][i][1] = scene_up_sy;
                    // out-sc: report out guest size so composite UV/coverage matches 1920, not 1600
                    if (scene_up_out_gw > 0) {
                        tex_wh[1][i][0] = (uint32_t)scene_up_out_gw;
                        tex_wh[1][i][1] = (uint32_t)scene_up_out_gh;
                    }
                    scene_up_bound_mask |= (1u << i);
                }
            }
            if (g_debug_frame && !getenv("LARECOMP_NO_DTEX") && e->tex && e->tex->addr) {
                uint64_t total = tegra_total_size(&e->tex->layout), nz = 0;
                const uint8_t *p = (const uint8_t *)(uintptr_t)e->tex->addr;
                for (uint64_t k = 0; k < total; k++) nz += p[k] != 0;
                if (e->tex->width == 1024 && e->tex->height == 2048) {
                    static int once;
                    if (!once++ || g_debug_frame) {
                        id<MTLTexture> base = renderer_texture(e->tex, nil, false);
                        LOG("[dtex] glyph cache target %u depth %u layers %u levels %u stride %u flags %#x base type %lu arrlen %lu\n",
                            e->tex->target, e->tex->depth, e->tex->layout.layers, e->tex->levels, e->tex->stride, e->tex->flags,
                            (unsigned long)base.textureType, (unsigned long)base.arrayLength);
                        LOG("[dtex] glyph view: has %d mask %#x levels %u+%u layers %u+%u fmt %#x target %u\n", e->has_view, e->view.setmask,
                            e->view.base_level, e->view.num_levels, e->view.min_layer, e->view.num_layers, e->view.format, e->view.target);
                        LOG("[dtex] glyph cache: mtl fmt %lu type %lu swizzle tex %d %d %d %d view(%d) %d %d %d %d, tex.swz %08x\n",
                            (unsigned long)base.pixelFormat, (unsigned long)tex.textureType, e->tex->swizzle[0], e->tex->swizzle[1],
                            e->tex->swizzle[2], e->tex->swizzle[3], e->has_view && (e->view.setmask & 8), e->view.swizzle[0],
                            e->view.swizzle[1], e->view.swizzle[2], e->view.swizzle[3],
                            (unsigned)(tex.swizzle.red | tex.swizzle.green << 8 | tex.swizzle.blue << 16 | tex.swizzle.alpha << 24));
                        renderer_save_texture(base, "build/glyph_gpu.png");
                        NvnSamplerDesc *sd = (h && st.spool && tsc < (uint32_t)st.spool->count) ? &((NvnSamplerDesc *)st.spool->entries)[tsc] : NULL;
                        if (sd) { const uint32_t *w = (const uint32_t *)sd; LOG("[dtex] glyph sampler words %08x %08x %08x %08x %08x %08x %08x %08x\n", w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]); }
                    }
                }
                if (e->tex->width == 2 && e->tex->height == 2 && e->tex->depth == 6) {
                    static int once2;
                    if (!once2++) {
                        FILE *rf = fopen("build/raw_cube2.bin", "wb");
                        if (rf) { fwrite(p, 1, total, rf); fclose(rf); }
                        LOG("[dtex] cube2 levels %u layers %u bh %u layer_size %llu\n", e->tex->levels, e->tex->layout.layers,
                            e->tex->layout.block_height_log2, tegra_layer_size(&e->tex->layout));
                    }
                }
                if ((e->tex->flags & 0x10) && !getenv("NO_RAW")) {
                    static int nraw;
                    if (nraw++ < 2) {
                        char rp[64];
                        snprintf(rp, sizeof rp, "build/raw_%llx.bin", e->tex->addr);
                        FILE *rf = fopen(rp, "wb");
                        if (rf) { fwrite(p, 1, total, rf); fclose(rf); }
                        LOG("[dtex] linear texture stride %u -> %s\n", e->tex->stride, rp);
                    }
                }
                LOG("[dtex] slot %d tex %ux%u f%#x addr %llx size %llu nonzero %llu gpu_owned %d\n", i, e->tex->width,
                    e->tex->height, e->tex->format, e->tex->addr, total, nz, renderer_is_gpu_owned(e->tex));
            }
        }
        if (h && st.spool && tsc < (uint32_t)st.spool->count) {
            NvnSamplerDesc *sdsc = &((NvnSamplerDesc *)st.spool->entries)[tsc];
            smp = sampler_for(sdsc);
            if (!sdsc->compare_mode) guest_bias = sdsc->lod_bias;
        }
        if (!tex) tex = dummy_texture(st_->type);
        if (!smp) smp = default_sampler();
        if (stage == 1 && i < 64 && tex_wh[1][i][0] && st.rt.ncolor && st.rt.color[0] && !st_->shadow) {
            static int half_lin = -1;
            if (half_lin < 0) half_lin = getenv("LARECOMP_NO_HALF_LINEAR") == NULL;
            uint32_t rw = st.rt.color[0]->width, rh = st.rt.color[0]->height;
            uint32_t tw = tex_wh[1][i][0], th = tex_wh[1][i][1];
            uint32_t fmt = (h && st.tpool && tic < (uint32_t)st.tpool->count && ((NvnTexEntry *)st.tpool->entries)[tic].tex)
                               ? ((NvnTexEntry *)st.tpool->entries)[tic].tex->format : 0;
            bool half_of_rt = rw >= 640 && tw * 2 + 8 >= rw && tw * 2 <= rw + 8 && th * 2 + 8 >= rh && th * 2 <= rh + 8;
            // Known guest light-buffer sizes even when RT is full scene (640x360 of 1600, etc.)
            bool known_light = (tw == 640 && th == 360) || (tw == 800 && th == 450) || (tw == 320 && th == 180);
            if (half_lin && (half_of_rt || known_light) && !renderer_format_is_depth(fmt)) {
                smp = default_sampler();
                guest_bias = 0;  // (the stand-in sampler carries no guest lod bias)
            }
            // One-shot dump of half-res light when sampled (content-side block check).
            static int dump_samp = -1, nsamp;
            if (dump_samp < 0) dump_samp = getenv("LARECOMP_DUMP_LIGHT") != NULL;
            bool samp_sz = (tw == 640 && th == 360) || (tw == 800 && th == 450);
            if (dump_samp && samp_sz && nsamp < 8 && renderer_present_count() >= 750 && h && st.tpool &&
                tic < (uint32_t)st.tpool->count) {
                NvnTexture *lt = ((NvnTexEntry *)st.tpool->entries)[tic].tex;
                id<MTLTexture> mt = lt ? renderer_texture(lt, nil, true) : nil;
                if (mt) {
                    char path[160];
                    snprintf(path, sizeof path, "%s/light_samp_%ux%u_%d.png",
                             getenv("LARECOMP_SHOT_DIR") ? getenv("LARECOMP_SHOT_DIR") : "build/shots",
                             tw, th, nsamp);
                    renderer_flush();
                    renderer_save_texture(mt, path);
                    LOG("[dump-light] sampled %s\n", path);
                    nsamp++;
                }
            }
        }
        if (g_debug_frame && !getenv("LARECOMP_NO_DTEX") && tex.textureType == MTLTextureType2D && stage == 1) {
            static int dn;
            char path[128];
            snprintf(path, sizeof path, "build/dtex_%03d_%d.png", dn++, i);
            renderer_save_texture(tex, path);
            snprintf(path, sizeof path, "build/dtex_%03d_%d_a.png", dn - 1, i);
            renderer_save_texture_alpha(tex, path);
        }
        if (i < 64) tex_bias[stage][i] = guest_bias;
        enc_set_tex(enc, stage, tex, i);
        smp = smp ? smp : default_sampler();
        if (si->ntex <= MSL_MAX_SAMPLERS) {  // one sampler slot per texture
            enc_set_smp(enc, stage, smp, i);
        } else if (stage != 0) {  // (vertex shaders with >16 textures are refused by the translator)
            // The shader's samplers come as array<sampler, 16> ss and the slot of each texture from buffer 22. Distinct
            // sampler states get a slot each (id<MTLSamplerState> is the cache's object: equal descriptors are equal):
            // BOTW's 17-texture cave shader has fewer than 16 distinct states.
            int slot = -1;
            for (int k = 0; k < smap_n; k++) if (smap_states[k] == smp) { slot = k; break; }
            if (slot < 0) {
                if (smap_n < MSL_MAX_SAMPLERS) { slot = smap_n; smap_states[smap_n++] = smp; }
                else slot = MSL_MAX_SAMPLERS - 1;  // (pathological: share the last slot rather than fail the draw)
            }
            smap[i] = (uint32_t)slot;
            smap_more = true;
        }
    }
    if (smap_more) {
        for (int k = 0; k < smap_n; k++) enc_set_smp(enc, 1, smap_states[k], k);
        enc_set_bytes(enc, 1, smap, (NSUInteger)(si->ntex < 64 ? si->ntex : 64) * sizeof(uint32_t), SMAP_BUFFER_INDEX);
    }

}


// BOTW half-size lighting/shadow-mask upsample on a host-scaled scene (Vulkan exec.c up_fix).
// LARECOMP_NO_UPSAMPLE_FIX=1 disables. At 1:1 allocation scale this is a no-op.
static struct { uint32_t gw, gh; float sx, sy; uint32_t tw, th, aw, ah; } up_fix;

static bool up_patch_buf(float *buf, uint64_t nw, int stage) {
    if (up_fix.sx <= 0) return false;
    bool found = false;
    if (stage == 0) {
        // Metal always scales the viewport by pass_sx. Guest pixel verts + guest inv(res)
        // already map through that viewport to the metal RT. Patching res to metal size here
        // double-scales and crops to the top-left (fin39 at scene≈1.6: 1600/2560≈0.625).
        // Fragment texel-size patch (stage 1) still runs. Opt back in: LARECOMP_UPSAMPLE_VPATCH=1.
        static int vpatch = -1;
        if (vpatch < 0) vpatch = getenv("LARECOMP_UPSAMPLE_VPATCH") != NULL;
        bool vp_scaled = pass_sx < 0.99f || pass_sx > 1.01f || pass_sy < 0.99f || pass_sy > 1.01f;
        if (vp_scaled && !vpatch) return false;
        for (uint64_t i = 0; i + 3 < nw; i += 4) {
            float w = buf[i], h = buf[i + 1];
            if (!(w >= 16 && h >= 16) || fabsf(w * buf[i + 2] - 1) > 1e-5f || fabsf(h * buf[i + 3] - 1) > 1e-5f) continue;
            bool match = false;
            for (int k = -2; k <= 2 && !match; k++) {
                float f = k < 0 ? 1.0f / (float)(1 << -k) : (float)(1 << k);
                match = w == (float)up_fix.gw * f && h == (float)up_fix.gh * f;
            }
            if (!match) continue;
            found = true;
            float ox = buf[i + 2], oy = buf[i + 3];
            buf[i] = w * up_fix.sx; buf[i + 1] = h * up_fix.sy;
            buf[i + 2] = ox / up_fix.sx; buf[i + 3] = oy / up_fix.sy;
        }
    } else {
        if (!up_fix.tw || !up_fix.th || (up_fix.tw == up_fix.aw && up_fix.th == up_fix.ah)) return false;
        float tx = 1.0f / (float)up_fix.tw, ty = 1.0f / (float)up_fix.th;
        for (uint64_t i = 0; i + 1 < nw; i += 2) {
            if (fabsf(buf[i] - tx) > tx * 1e-5f || fabsf(buf[i + 1] - ty) > ty * 1e-5f) continue;
            found = true;
            buf[i] = 1.0f / (float)up_fix.aw; buf[i + 1] = 1.0f / (float)up_fix.ah;
        }
    }
    return found;
}

static void up_fix_setup(Prog *pr) {
    up_fix.sx = 0;
    static int off = -1, logu = -1;
    if (off < 0) off = getenv("LARECOMP_NO_UPSAMPLE_FIX") != NULL;
    if (logu < 0) logu = getenv("LARECOMP_LOG_UPSAMPLE") != NULL;
    if (off) return;  // fully disable (was only gating host_scaled>1; scale≠1 still patched via alloc≠guest)
    bool host_scaled = st.rt.ncolor && st.rt.color[0] && (pass_sx > 1.001f || pass_sy > 1.001f);
    int gs = (pr->fs_gather >= 2) ? (int)pr->fs_gather - 2 : -1;
    if (logu) {
        static int nmiss;
        if (nmiss < 16 && (host_scaled || gs >= 0)) {
            nmiss++;
            LOG("[upsample] try pass %.3fx%.3f gather=%u gs=%d host_scaled=%d\n", pass_sx, pass_sy, pr->fs_gather, gs,
                host_scaled ? 1 : 0);
        }
    }
    // Host scale>1 (Vulkan path), or gather tex allocated larger than guest (same).
    if (gs < 0 || !pr->fi || gs >= pr->fi->ntex || gs >= 64 || !st.rt.ncolor || !st.rt.color[0]) return;
    if (host_scaled) {
        if (fabsf(tex_sc[1][gs][0] - pass_sx) > 0.01f * pass_sx || fabsf(tex_sc[1][gs][1] - pass_sy) > 0.01f * pass_sy)
            return;
    }
    NvnTexture *gt = shader_texture_object(1, &pr->fi->tex[gs]);
    if (!gt || !gt->width || !gt->height) return;
    float sx, sy; renderer_texture_scale(gt, &sx, &sy);
    uint32_t aw = (uint32_t)lroundf((float)gt->width * sx), ah = (uint32_t)lroundf((float)gt->height * sy);
    if (aw < 1) aw = 1; if (ah < 1) ah = 1;
    if (!host_scaled && aw == gt->width && ah == gt->height) return;  // 1:1 alloc: nothing to patch
    up_fix.gw = st.rt.color[0]->width; up_fix.gh = st.rt.color[0]->height;
    up_fix.sx = (float)aw / (float)gt->width; up_fix.sy = (float)ah / (float)gt->height;
    up_fix.tw = gt->width; up_fix.th = gt->height; up_fix.aw = aw; up_fix.ah = ah;
    static int nlog;
    if (nlog < 12) {
        nlog++;
        bool vp_scaled = pass_sx < 0.99f || pass_sx > 1.01f || pass_sy < 0.99f || pass_sy > 1.01f;
        LOG("[upsample] metal %ux%u tgt scale %.3fx%.3f gather t%d guest %ux%u alloc %ux%u vpatch=%d\n",
            up_fix.gw, up_fix.gh, up_fix.sx, up_fix.sy, gs, up_fix.tw, up_fix.th, up_fix.aw, up_fix.ah,
            (vp_scaled && !getenv("LARECOMP_UPSAMPLE_VPATCH")) ? 0 : 1);
    }
}


// Match Retina: composite still emits a docked 1600×900 quad (cbuf) into RS_OUT even after
// scene_up out-sc makes TXQ report 1920. Geom viewport ×(1920/1600) only grew coverage to
// metal 1920 (fin68 hard edge) — guest out width, not full 2560. Patching the res constant to
// 1920×1080 makes the game emit a full-out quad; pass_sx then maps it to the full metal RT.
// Only for same-size / light MetalFX (up_ratio<1.45). SCALE=0.8 true upscale must not patch
// (fin69≈fin51). Does not touch rscale.
static bool scene_out_patch_buf(float *buf, uint64_t nw) {
    if (!scene_out_cbuf_patch || !st.rt.ncolor || !st.rt.color[0]) return false;
    float ow = (float)st.rt.color[0]->width, oh = (float)st.rt.color[0]->height;  // out guest
    if (ow < 1280.f || oh < 720.f) return false;
    bool found = false;
    static int log_sout = -1;
    if (log_sout < 0) log_sout = getenv("LARECOMP_LOG_SCENE_OUT") != NULL;
    static int ndump;
    for (uint64_t i = 0; i + 3 < nw; i += 4) {
        float w = buf[i], h = buf[i + 1];
        // Diagnose: any plausible res pair
        if (log_sout && ndump < 8 && w >= 600.f && w <= 2000.f && h >= 350.f && h <= 1200.f)
            LOG("[scene-out-cbuf] cand i=%llu w=%.1f h=%.1f inv=(%.6f,%.6f) product=(%.4f,%.4f)\n",
                (unsigned long long)i, w, h, buf[i+2], buf[i+3], w*buf[i+2], h*buf[i+3]);
        if (!(w >= 640.f && h >= 360.f) || fabsf(w * buf[i + 2] - 1.f) > 1e-3f || fabsf(h * buf[i + 3] - 1.f) > 1e-3f)
            continue;
        if (w > ow * 0.95f) continue;
        if (w < 1280.f || w > 1600.f + 1.f) continue;
        if (fabsf(h / w - oh / ow) > 0.02f && fabsf(h / w - 900.f / 1600.f) > 0.02f) continue;
        buf[i] = ow; buf[i + 1] = oh;
        buf[i + 2] = 1.f / ow; buf[i + 3] = 1.f / oh;
        found = true;
    }
    if (log_sout && !found) {
        for (uint64_t i = 0; i + 1 < nw && ndump < 8; i++) {
            float w = buf[i], h = buf[i + 1];
            if ((w == 1600.f && h == 900.f) || (w == 1280.f && h == 720.f) || (w == 1920.f && h == 1080.f))
                LOG("[scene-out-cbuf] hit-any i=%llu %.1fx%.1f next=(%.6f,%.6f)\n",
                    (unsigned long long)i, w, h, i + 2 < nw ? buf[i + 2] : 0.f, i + 3 < nw ? buf[i + 3] : 0.f);
        }
    }
    if (log_sout && ndump < 8) { ndump++; LOG("[scene-out-cbuf] scan nw=%llu found=%d out=%.0fx%.0f\n", (unsigned long long)nw, found?1:0, ow, oh); }
    return found;
}

static void bind_cbufs(int stage, ShaderInfo *si) {
    // Mutable guest UBOs are snapshotted into ring (deduplicated per submission via ubo_ring_snap)
    // so CPU writes on subsequent frames cannot race with in-flight GPU reads (Vulkan exec.c parity).
    // Compiler constants (k==1) live in immutable shader memory and stay zero-copy on g_guest_buffer.
    // LARECOMP_UBO_DIRECT=1 opts back into live g_guest_buffer UBO binding for experiments.
    static int ubo_direct = -1;
    if (ubo_direct < 0) ubo_direct = getenv("LARECOMP_UBO_DIRECT") && atoi(getenv("LARECOMP_UBO_DIRECT"));
    static id<MTLBuffer> zero_buf;
    for (int k = 0; k < 18; k++) {
        if (!(si->cbuf_mask & (1u << k))) continue;
        if (k == 0) {
            // driver constants: storage buffer bindings {addr_lo, addr_hi, size, 0} in a 0x100-byte table
            // per hardware stage at 0x110 + 0x100 * stage (vertex 0, fragment 4)
            uint32_t drv[0x800 / 4] = {0};
            uint32_t base = 0x110 + 0x100 * (stage == 1 ? 4 : 0);
            for (int i = 0; i < 16; i++) {
                uint32_t *e = &drv[(base + 16 * i) / 4];
                e[0] = (uint32_t)st.sbuf[stage][i].addr;
                e[1] = (uint32_t)(st.sbuf[stage][i].addr >> 32);
                e[2] = (uint32_t)st.sbuf[stage][i].size;
            }
            uint64_t size = si->cbuf_size[0] > sizeof drv ? sizeof drv : (si->cbuf_size[0] ? si->cbuf_size[0] : 256);
            uint64_t off = ring_alloc(drv, size);
            enc_set_buf(enc, stage, ring, off, 0);
            continue;
        }
        if (k == 1) {  // compiler constants stored after the shader code (immutable in guest heap)
            NvnShaderStage *ss = &st.program->stages[stage];
            uint64_t caddr = ss->code_addr + ss->const_offset;
            uint64_t size = ss->const_size ? ss->const_size : 16;
            if (size < si->cbuf_size[1]) size = si->cbuf_size[1];
            if (caddr >= HEAP_BASE && caddr + size <= HEAP_BASE + HEAP_MAX && (caddr & 3) == 0) {
                enc_set_buf(enc, stage, g_guest_buffer, caddr - HEAP_BASE, 1);
            } else {
                uint64_t off = ring_alloc((void *)(uintptr_t)caddr, size);
                enc_set_buf(enc, stage, ring, off, 1);
            }
            continue;
        }
        int idx = k - cbuf_base;
        Range r = (idx >= 0 && idx < 18) ? st.ubuf[stage][idx] : (Range){0, 0};
        uint64_t size = si->cbuf_size[k];
        if (!r.addr) {
            if (!zero_buf) zero_buf = [dev newBufferWithLength:0x10000 options:MTLResourceStorageModeShared];
            enc_set_buf(enc, stage, zero_buf, 0, k);
            continue;
        }
        uint64_t copy_sz = size;
        bool is_dyn = (si->cbuf_dynamic & (1u << k)) != 0;
        if (is_dyn && r.size) copy_sz = r.size > 0x10000 ? 0x10000 : r.size;  // indexed: whole buffer
        if (copy_sz > r.size && r.size) copy_sz = r.size;
        if (copy_sz < 16) copy_sz = 16;
        uint64_t alloc_sz = (is_dyn && copy_sz < 0x4000) ? 0x4000 : copy_sz;
        bool can_direct = ubo_direct && up_fix.sx <= 0 && !scene_out_cbuf_patch &&
                          (!is_dyn || (r.size >= 0x4000 && copy_sz >= 0x4000)) &&
                          r.addr >= HEAP_BASE && r.addr + alloc_sz <= HEAP_BASE + HEAP_MAX &&
                          (r.addr & 15) == 0 && !ubo_range_inlined(r.addr, copy_sz);
        if (can_direct) {
            enc_set_buf(enc, stage, g_guest_buffer, r.addr - HEAP_BASE, k);
            continue;
        }
        uint64_t ncopy = copy_sz <= r.size || !r.size ? copy_sz : r.size;
        if (up_fix.sx <= 0 && !scene_out_cbuf_patch) {
            uint64_t off = ubo_ring_snap(r.addr, ncopy, alloc_sz);
            enc_set_buf(enc, stage, ring, off, k);
            continue;
        }
        uint64_t off = ring_alloc_raw(alloc_sz);
        uint8_t *dst = ring_ptr + off;
        memcpy(dst, (void *)(uintptr_t)r.addr, ncopy);
        if (alloc_sz > ncopy) memset(dst + ncopy, 0, alloc_sz - ncopy);  // zero tail only (guards OOB dynamic indexing)
        if (up_fix.sx > 0 && ncopy >= 16)
            up_patch_buf((float *)dst, ncopy / 4, stage);
        if (scene_out_cbuf_patch && ncopy >= 16) {
            static int log_sout_p = -1;
            if (log_sout_p < 0) log_sout_p = getenv("LARECOMP_LOG_SCENE_OUT") != NULL;
            static int npat;
            bool did = scene_out_patch_buf((float *)dst, ncopy / 4);
            if (log_sout_p && did && npat++ < 12)
                LOG("[scene-out-cbuf] patched stage=%d cbuf=%d -> out %ux%u\n", stage, k,
                    st.rt.color[0]->width, st.rt.color[0]->height);
        }
        enc_set_buf(enc, stage, ring, off, k);
    }
}


// ------------------------------------------------------------------ compute
// Compute driver constants (c0): 0x200 work group counts, 0x210 + 16*i uniform buffers (compute has
// few hardware cbuf slots, so the compiler reads the rest through global memory), 0x310 + 16*i
// storage buffers; each table entry is {addr_lo, addr_hi, size, 0}.
@interface CsProg : NSObject {
@public
    id<MTLComputePipelineState> pipe;
    ShaderInfo *si;
    uint32_t local[3];
    bool failed;
    bool ready;  // pipeline compiled (async compile: dispatches skip until then; accessed via __atomic_*)
}
@end
@implementation CsProg
@end

static NSMutableDictionary *g_cs_progs;  // code address -> CsProg

static void translate_and_compile_compute(CsProg *cp, uint64_t code_addr, size_t cmax) {
    pthread_mutex_lock(&g_translate_lock);
    maxwell_gmem_base = HEAP_BASE;
    maxwell_gmem_size = HEAP_MAX;
    ShaderKey k = {0};
    ShaderInfo *si = maxwell_translate((const uint8_t *)(uintptr_t)code_addr, cmax, STAGE_COMPUTE, &k);
    pthread_mutex_unlock(&g_translate_lock);
    cp->si = si;
    if (!si->msl) {
        LOG("[compute] translate failed: %s (code %llx)\n", si->error, (unsigned long long)code_addr);
        __atomic_store_n(&cp->failed, true, __ATOMIC_RELEASE);
        return;
    }
    shader_cache_note_stage('c', si->msl);
    NSError *err = nil;
    double t0 = now_ms();
    NSString *salt = getenv("LARECOMP_SHADER_SALT") ? [NSString stringWithFormat:@"\n// %s\n", getenv("LARECOMP_SHADER_SALT")] : @"";
    id<MTLLibrary> lib = [dev newLibraryWithSource:[@(si->msl) stringByAppendingString:salt] options:nil error:&err];
    id<MTLFunction> f = lib ? [lib newFunctionWithName:@"main0"] : nil;
    id<MTLComputePipelineState> pipe = f ? [dev newComputePipelineStateWithFunction:f error:&err] : nil;
    double dt = now_ms() - t0;
    __atomic_fetch_add(&stat_compiles, 1, __ATOMIC_RELAXED);
    @synchronized(cache) { stat_compile_ms += dt; }
    if (!pipe) {
        LOG("[compute] compile failed: %s\n%s\n", err.localizedDescription.UTF8String, si->msl);
        __atomic_store_n(&cp->failed, true, __ATOMIC_RELEASE);
        return;
    }
    cp->pipe = pipe;
    LOG("[compute] program %llx: local size %ux%ux%u, %d cbufs mask %#x (%.1f ms)\n",
        (unsigned long long)code_addr, cp->local[0], cp->local[1], cp->local[2], 0, si->cbuf_mask, dt);
    __atomic_store_n(&cp->ready, true, __ATOMIC_RELEASE);
}

static CsProg *compute_program(NvnProgram *p) {
    shader_cache_warm();
    NvnShaderStage *ss = &p->stages[5];
    if (!ss->code_addr) return nil;
    static int sync_cs = -1, sync_tr = -1;
    if (sync_cs < 0) sync_cs = getenv("LARECOMP_SYNC_COMPUTE") != NULL;
    if (sync_tr < 0) sync_tr = getenv("LARECOMP_SYNC_TRANSLATE") != NULL;
    bool force_sync = sync_shaders() || sync_cs || sync_tr;
    NSValue *key = [NSValue valueWithPointer:(void *)(uintptr_t)ss->code_addr];
    NSMutableDictionary *progs = g_cs_progs;
    if (!progs) progs = g_cs_progs = [NSMutableDictionary new];
    CsProg *cp = progs[key];
    if (cp) {
        if (force_sync && !__atomic_load_n(&cp->ready, __ATOMIC_ACQUIRE) && !__atomic_load_n(&cp->failed, __ATOMIC_ACQUIRE)) {
            while (!__atomic_load_n(&cp->ready, __ATOMIC_ACQUIRE) && !__atomic_load_n(&cp->failed, __ATOMIC_ACQUIRE)) usleep(200);
        }
        return __atomic_load_n(&cp->failed, __ATOMIC_ACQUIRE) ? nil : cp;
    }
    cp = [CsProg new];
    for (int i = 0; i < 3; i++) {
        cp->local[i] = ss->control ? *(const uint32_t *)(ss->control + 0x748 + 4 * i) : 1;
        if (!cp->local[i]) cp->local[i] = 1;
    }
    progs[key] = cp;
    uint64_t code_addr = ss->code_addr;
    size_t cmax = ss->const_offset ? ss->const_offset : 0x10000;
    if (force_sync) {
        translate_and_compile_compute(cp, code_addr, cmax);
        return __atomic_load_n(&cp->failed, __ATOMIC_ACQUIRE) ? nil : cp;
    }
    // Translate Maxwell->MSL, write shader cache, and build compute PSO off the render thread
    // (dispatches using this program skip until ready, matching graphics shader compilation).
    dispatch_async(shader_build_queue(), ^{
        @autoreleasepool {
            translate_and_compile_compute(cp, code_addr, cmax);
        }
    });
    return cp;
}

// Compute feedback-snapshot invalidation, narrowed: a dispatch used to invalidate every snapshot (and bump
// the depth-write sequence), so the next depth-sampling draw re-copied the full depth texture even when the
// compute pass only rewrote terrain heightmaps. The translator emits no texture image stores, so a compute
// shader can only change snapshot sources through STG into guest memory, and its writable ranges are the
// ssbo/ubuf binds the driver table is built from (dispatch_compute below). Invalidate only snapshots whose
// guest range overlaps those; no STG at all -> nothing to invalidate. LARECOMP_COMPUTE_SNAP_NARROW=0
// restores the invalidate-everything behaviour. Returns whether a depth snapshot was invalidated.
static bool compute_snap_invalidate(void) {
    bool depth_touched = false;
    snap_reason = "compute-range";
    for (int i = 0; i < 8; i++) {
        NvnTexture *t = snap_ok[i] ? snap_tex[i] : NULL;
        if (!t) continue;
        uint64_t a0 = t->addr, a1 = a0 + tegra_total_size(&t->layout);
        bool ov = !a0;  // (unknown guest range: stay conservative)
        for (int k = 0; k < 16 && !ov; k++) {
            const Range *rs[2] = {&st.sbuf[5][k], &st.ubuf[5][k]};
            for (int j = 0; j < 2 && !ov; j++)
                if (rs[j]->addr && rs[j]->size && a0 < rs[j]->addr + rs[j]->size && rs[j]->addr < a1) ov = true;
        }
        if (ov) {
            snapshots_invalidate(t);
            if (renderer_format_is_depth(t->format)) depth_touched = true;
        }
    }
    return depth_touched;
}

static void dispatch_compute(uint32_t gx, uint32_t gy, uint32_t gz) {
    static int snap_narrow = -1;
    if (snap_narrow < 0) { const char *e = getenv("LARECOMP_COMPUTE_SNAP_NARROW"); snap_narrow = !(e && !strcmp(e, "0")); }
    if (!st.program || !gx || !gy || !gz) {
        snap_reason = "compute";
        snapshots_invalidate(NULL);
        g_depth_write_seq++;
        return;
    }
    CsProg *cp = compute_program(st.program);
    if (!cp || !__atomic_load_n(&cp->ready, __ATOMIC_ACQUIRE)) { stat_skipped++; return; }
    bool depth_touched = true;
    if (snap_narrow) {
        if (!cp->si->uses_gmem_store) depth_touched = false;  // read-only compute: sources unchanged
        else depth_touched = compute_snap_invalidate();
    } else {
        snap_reason = "compute";
        snapshots_invalidate(NULL);
    }
    if (depth_touched) g_depth_write_seq++;
    static int trace = -1;
    if (trace < 0) trace = getenv("LARECOMP_TRACE_CS") != NULL;
#define CST(x) do { if (trace) { fprintf(stderr, "[cs] %s\n", x); fflush(stderr); } } while (0)
    CST("end_pass");
    end_pass();
    CST("encoder");
    id<MTLComputeCommandEncoder> ce = [cb() computeCommandEncoder];
    CST("pipeline");
    [ce setComputePipelineState:cp->pipe];
    ShaderInfo *si = cp->si;
    for (int k = 0; k < 18; k++) {
        if (!(si->cbuf_mask & (1u << k))) continue;
        uint64_t off;
        if (k == 0) {
            uint32_t drv[0x500 / 4] = {0};  // tables end at 0x310 + 16 * 16
            drv[0x200 / 4] = gx; drv[0x204 / 4] = gy; drv[0x208 / 4] = gz;
            for (int i = 0; i < 16; i++) {
                uint32_t *u = &drv[(0x210 + 16 * i) / 4];
                if (i < 18) { u[0] = (uint32_t)st.ubuf[5][i].addr; u[1] = (uint32_t)(st.ubuf[5][i].addr >> 32); u[2] = (uint32_t)st.ubuf[5][i].size; }
                uint32_t *e = &drv[(0x310 + 16 * i) / 4];
                e[0] = (uint32_t)st.sbuf[5][i].addr; e[1] = (uint32_t)(st.sbuf[5][i].addr >> 32); e[2] = (uint32_t)st.sbuf[5][i].size;
            }
            off = ring_alloc(drv, sizeof drv);
        } else if (k == 1) {
            NvnShaderStage *ss = &st.program->stages[5];
            uint64_t size = ss->const_size ? ss->const_size : 16;
            if (size < si->cbuf_size[1]) size = si->cbuf_size[1];
            off = ring_alloc((void *)(uintptr_t)(ss->code_addr + ss->const_offset), size);
        } else {
            int idx = k - cbuf_base;
            Range r = (idx >= 0 && idx < 18) ? st.ubuf[5][idx] : (Range){0, 0};
            uint64_t size = si->cbuf_size[k] ? si->cbuf_size[k] : 256;
            if (r.addr) {
                if ((si->cbuf_dynamic & (1u << k)) && r.size) size = r.size > 0x10000 ? 0x10000 : r.size;
                if (size > r.size && r.size) size = r.size;
                if (size < 16) size = 16;
                off = ring_alloc((void *)(uintptr_t)r.addr, size);
            } else {
                static const uint8_t zeros[0x10000];
                off = ring_alloc(zeros, size);
            }
        }
        [ce setBuffer:ring offset:off atIndex:k];
    }
    CST("gmem");
    if (si->uses_gmem) [ce setBuffer:g_guest_buffer offset:0 atIndex:GMEM_BUFFER_INDEX];
    CST("textures");
    id<MTLSamplerState> csmap_states[MSL_MAX_SAMPLERS];
    uint32_t csmap[64] = {0};
    int csmap_n = 0;
    bool csmap_more = false;
    for (int i = 0; i < si->ntex; i++) {
        ShaderTexture *st_ = &si->tex[i];
        uint64_t h = shader_texture_handle(5, st_);
        id<MTLTexture> tex = nil;
        id<MTLSamplerState> smp = nil;
        uint32_t tic = h & 0xFFFFF, tsc = (uint32_t)(h >> 20) & 0xFFF;
        tex_sc[0][i][0] = tex_sc[0][i][1] = 1;
        if (h && st.tpool && tic < (uint32_t)st.tpool->count) {
            NvnTexEntry *e = &((NvnTexEntry *)st.tpool->entries)[tic];
            if (e->tex) tex = sampled_texture(e->tex, &e->view, e->has_view, st_->type);
            if (e->tex && i < 64) renderer_texture_scale(e->tex, &tex_sc[0][i][0], &tex_sc[0][i][1]);
            for (int k = 0; k < nfeedback; k++)
                if (e->tex == feedback_tex[k])
                    tex = sampled_view(feedback_copy[k], e->tex, &e->view, e->has_view, st_->type);
        }
        if (h && st.spool && tsc < (uint32_t)st.spool->count) smp = sampler_for(&((NvnSamplerDesc *)st.spool->entries)[tsc]);
        [ce setTexture:tex ? tex : dummy_texture(st_->type) atIndex:i];
        smp = smp ? smp : default_sampler();
        if (si->ntex <= MSL_MAX_SAMPLERS) {
            [ce setSamplerState:smp atIndex:i];
        } else {  // (the same sampler table as the fragment path: buffer 22)
            int sslot = -1;
            for (int k = 0; k < csmap_n; k++) if (csmap_states[k] == smp) { sslot = k; break; }
            if (sslot < 0) {
                if (csmap_n < MSL_MAX_SAMPLERS) { sslot = csmap_n; csmap_states[csmap_n++] = smp; }
                else sslot = MSL_MAX_SAMPLERS - 1;
            }
            csmap[i] = (uint32_t)sslot;
            csmap_more = true;
        }
    }
    if (csmap_more) {
        for (int k = 0; k < csmap_n; k++) [ce setSamplerState:csmap_states[k] atIndex:(NSUInteger)k];
        [ce setBytes:csmap length:(NSUInteger)(si->ntex < 64 ? si->ntex : 64) * sizeof(uint32_t) atIndex:SMAP_BUFFER_INDEX];
    }
    if (si->uses_rscale) {
        float rs[65][4] = {{1, 1, 0, 0}};
        for (int i = 0; i < si->ntex && i < 64; i++) { rs[1 + i][0] = tex_sc[0][i][0]; rs[1 + i][1] = tex_sc[0][i][1]; }
        [ce setBytes:rs length:(NSUInteger)(1 + si->ntex) * 16 atIndex:RSCALE_BUFFER_INDEX];
    }
    CST("dispatch");
    extern bool g_debug_frame;
    if (g_debug_frame) {
        LOG("[dispatch] cs=%llx groups %ux%ux%u ssbo:", st.program->stages[5].code_addr, gx, gy, gz);
        for (int i = 0; i < 16; i++) if (st.sbuf[5][i].addr) LOG(" %d(%llx,%llu)", i, st.sbuf[5][i].addr, st.sbuf[5][i].size);
        LOG(" ubo:");
        for (int i = 0; i < 18; i++) if (st.ubuf[5][i].addr) LOG(" %d(%llx,%llu)", i, st.ubuf[5][i].addr, st.ubuf[5][i].size);
        LOG(" gmem %d\n", si->uses_gmem);
    }
    [ce dispatchThreadgroups:MTLSizeMake(gx, gy, gz) threadsPerThreadgroup:MTLSizeMake(cp->local[0], cp->local[1], cp->local[2])];
    [ce endEncoding];
    CST("done");
    stat_dispatches++;
}

static MTLPrimitiveType prim_type(uint32_t mode, bool *ok) {
    *ok = true;
    switch (mode) {
    case 0: return MTLPrimitiveTypePoint;
    case 1: return MTLPrimitiveTypeLine;
    case 3: return MTLPrimitiveTypeLineStrip;
    case 4: return MTLPrimitiveTypeTriangle;
    case 5: return MTLPrimitiveTypeTriangleStrip;
    default: *ok = false; return MTLPrimitiveTypeTriangle;
    }
}

// Expand quads/fans/polygons into a triangle index list (32-bit) referencing the original vertices.
static id<MTLBuffer> expand_indices(uint32_t mode, uint32_t count, const void *indices, int itype, uint32_t first,
                                    uint32_t *out_count) {
    uint32_t tris = mode == 7 ? count / 4 * 2 : count >= 3 ? count - 2 : 0;
    uint32_t *out = malloc(tris * 3 * 4 + 4);
    uint32_t n = 0;
#define IDX(i) (indices ? (itype == 0 ? ((const uint8_t *)indices)[i] : itype == 1 ? ((const uint16_t *)indices)[i] : ((const uint32_t *)indices)[i]) : first + (i))
    if (mode == 7) {  // quads
        for (uint32_t q = 0; q + 3 < count; q += 4) {
            out[n++] = IDX(q); out[n++] = IDX(q + 1); out[n++] = IDX(q + 2);
            out[n++] = IDX(q); out[n++] = IDX(q + 2); out[n++] = IDX(q + 3);
        }
    } else {  // fan / polygon
        for (uint32_t i = 1; i + 1 < count; i++) { out[n++] = IDX(0); out[n++] = IDX(i); out[n++] = IDX(i + 1); }
    }
#undef IDX
    *out_count = n;
    id<MTLBuffer> b = [dev newBufferWithBytes:out length:n * 4 + 4 options:MTLResourceStorageModeShared];
    free(out);
    return b;
}

static void debug_draw(Prog *pr, CmdRec *r, bool indexed) {
    static uint64_t dump_fs = 1;
    if (dump_fs == 1) { const char *e = getenv("LARECOMP_DUMP_UBO"); dump_fs = e ? strtoull(e, NULL, 16) : 0; }
    if (dump_fs && st.program && st.program->stages[1].code_addr == dump_fs) {
        for (int i = 0; i < 18; i++) {
            if (!st.ubuf[1][i].addr) continue;
            const float *f = (const float *)(uintptr_t)st.ubuf[1][i].addr;
            LOG("[ubo] f%d (%llu):", i, st.ubuf[1][i].size);
            for (uint64_t k = 0; k < st.ubuf[1][i].size / 4 && k < 1200; k++) LOG(" %g", f[k]);
            LOG("\n");
        }
    }
    static int dump_vs = -1;  // LARECOMP_DUMP_VSUBO: every vertex-stage UBO (first 48 floats) of debug-frame draws
    if (dump_vs < 0) dump_vs = getenv("LARECOMP_DUMP_VSUBO") != NULL;
    for (int i = 0; dump_vs && i < 18; i++) {
        if (!st.ubuf[0][i].addr) continue;
        const float *f = (const float *)(uintptr_t)st.ubuf[0][i].addr;
        LOG("[vsubo] v%d (%llu):", i, st.ubuf[0][i].size);
        for (uint64_t k = 0; k < st.ubuf[0][i].size / 4 && k < 48; k++) LOG(" %g", f[k]);
        LOG("\n");
    }
    if (st.sbuf[0][0].addr && st.sbuf[0][0].size >= 64 && st.sbuf[0][0].size <= 8192) {
        int recw = (st.sbuf[0][0].size % 96 == 0 && st.sbuf[0][0].size % 64 != 0) ? 24 : 16;
        const float *f = (const float *)(uintptr_t)st.sbuf[0][0].addr;
        const uint32_t *u = (const uint32_t *)f;
        for (int g = 0; g < (int)(st.sbuf[0][0].size / (recw * 4)) && g < 6; g++) {
            LOG("[ssbo] rec%d:", g);
            for (int k = 0; k < recw; k++) LOG(" %g(%08x)", f[g * recw + k], u[g * recw + k]);
            LOG("\n");
        }
    }
    LOG("[draw] %s inst %llu", indexed ? "e" : "a", indexed ? r->x[6] : r->x[4]);
    LOG(" %s mode %llu count %llu prog vs=%llx fs=%llx | vs cb %#x fs cb %#x | ubufs:",
        indexed ? "elems" : "arrays", r->x[0], r->x[2], st.program->stages[0].code_addr, st.program->stages[1].code_addr,
        pr->vi->cbuf_mask, pr->fi->cbuf_mask);
    for (int s = 0; s < 2; s++)
        for (int i = 0; i < 18; i++)
            if (st.ubuf[s][i].addr) LOG(" %c%d(%llx,%llu)", s ? 'f' : 'v', i, st.ubuf[s][i].addr, st.ubuf[s][i].size);
    LOG(" | fubo0:");
    for (int i = 0; i < 6; i++)
        if (st.ubuf[1][i].addr) { const float *f = (const float *)(uintptr_t)st.ubuf[1][i].addr; LOG(" f%d=[%g %g %g %g]", i, f[0], f[1], f[2], f[3]); }
    LOG(" | ssbo:");
    for (int sg = 0; sg < 2; sg++)
        for (int i = 0; i < 16; i++)
            if (st.sbuf[sg][i].addr) LOG(" %c%d(%llx,%llu)", sg ? 'f' : 'v', i, st.sbuf[sg][i].addr, st.sbuf[sg][i].size);
    LOG(" | tex:");
    for (int i = 0; i < pr->fi->ntex; i++) LOG(" off%u", pr->fi->tex[i].handle_offset);
    LOG(" bound:");
    for (int i = 0; i < 32; i++) {
        if (!st.tex[1][i]) continue;
        uint32_t tic = st.tex[1][i] & 0xFFFFF;
        NvnTexture *t = st.tpool && tic < (uint32_t)st.tpool->count ? ((NvnTexEntry *)st.tpool->entries)[tic].tex : NULL;
        if (t) LOG(" %d=[%ux%ux%u t%u f%#x fl%#x %s]", i, t->width, t->height, t->depth, t->target, t->format, t->flags, t->label);
        else LOG(" %d=%llx", i, st.tex[1][i]);
    }
    LOG(" | rt %d", st.rt.ncolor);
    for (int i = 0; i < st.rt.ncolor; i++) if (st.rt.color[i]) LOG(" %ux%u/f%#x", st.rt.color[i]->width, st.rt.color[i]->height, st.rt.color[i]->format);
    if (st.rt.depth) LOG(" d%#x", st.rt.depth->format);
    LOG(" | vp %.0f %.0f %.0f %.0f | attrs %#x streams:", st.viewport[0][0], st.viewport[0][1], st.viewport[0][2], st.viewport[0][3], pr->vi->attr_mask);
    for (int i = 0; i < st.nattrib; i++) LOG(" a%d(f%#x s%u o%u)", i, st.attrib[i] & 0xFF, (st.attrib[i] >> 8) & 0x1F, st.attrib[i] >> 13);
    for (int i = 0; i < 12; i++) if (st.vbuf[i].addr) LOG(" vb%d(%llx,%llu,stride %u div %u)", i, st.vbuf[i].addr, st.vbuf[i].size, st.stream[i][0], st.stream[i][1]);
    if (st.ubuf[0][0].addr && st.ubuf[0][0].size == 560) {
        const float *f = (const float *)(uintptr_t)st.ubuf[0][0].addr;
        LOG("\n  vs ubo0:");
        for (int i = 0; i < 36; i++) LOG("%s[%d] %g %g %g %g", i % 2 ? " " : "\n   ", i, f[i*4], f[i*4+1], f[i*4+2], f[i*4+3]);
    }
    LOG(" blend %#x ds %02x%02x%02x poly %02x%02x scissor %d,%d %dx%d chmask %08x stencil %02x%02x%02x%02x%02x ref %u/%u wm %x vm %x bf %d,%d,%d,%d,%d,%d\n", st.color_state[0], st.ds[0], st.ds[1], st.ds[2], st.poly[0], st.poly[1],
        st.scissor[0][0], st.scissor[0][1], st.scissor[0][2], st.scissor[0][3], st.channel_mask, st.ds[3], st.ds[4], st.ds[5], st.ds[6],
        st.ds[7], st.stencil_ref[0], st.stencil_ref[1], st.stencil_mask[0], st.stencil_vmask[0], st.blend[0][1], st.blend[0][2],
        st.blend[0][3], st.blend[0][4], st.blend[0][5], st.blend[0][6]);
}


// ---- pipeline cache keyed by a hash of the raw state that shapes the pipeline (avoids building a
// descriptor and a string key per draw)
// Pipelines are keyed by their shader functions' addresses: a reboot frees the old functions, so keys carry the
// boot generation (a build still in flight can't land on a new function at a reused address).
static unsigned g_boot_gen;
static NSMutableDictionary *g_ready_pipes;

static uint64_t hmix(uint64_t h, const void *p, size_t n) {
    const uint8_t *b = p;
    for (size_t i = 0; i < n; i++) { h ^= b[i]; h *= 0x100000001B3ull; }
    return h;
}
static inline uint64_t hmix64(uint64_t h, const void *p, size_t n) {
    const uint8_t *b = (const uint8_t *)p;
    size_t i = 0;
    for (; i + 8 <= n; i += 8) {
        uint64_t v;
        memcpy(&v, b + i, 8);
        h = (h ^ v) * 0x100000001B3ull;
        h ^= h >> 29;
    }
    for (; i < n; i++) { h ^= b[i]; h *= 0x100000001B3ull; }
    return h;
}
#define PIPE_TAB 8192
static struct { uint64_t key; void *pipe; } pipe_tab[PIPE_TAB];

static uint64_t pipeline_state_hash(Prog *pr) {
    uint64_t h = 0xcbf29ce484222325ull;
    h = hmix64(h, &pr, sizeof pr);
    h = hmix64(h, &st.rt.ncolor, sizeof st.rt.ncolor);
    for (int i = 0; i < st.rt.ncolor && i < 8; i++) {
        NvnTexture *t = st.rt.color[i];
        uint32_t v[4] = {t ? t->format : 0, t ? t->samples : 0, st.rt.has_cview[i], st.rt.has_cview[i] ? st.rt.cview[i].format | (st.rt.cview[i].setmask << 16) : 0};
        h = hmix64(h, v, sizeof v);
        h = hmix64(h, st.blend[i], 8);
    }
    uint32_t dfmt = st.rt.depth ? st.rt.depth->format : 0;
    h = hmix64(h, &dfmt, 4);
    h = hmix64(h, &st.nattrib, sizeof st.nattrib);
    h = hmix64(h, st.attrib, sizeof st.attrib[0] * (size_t)(st.nattrib < 32 ? st.nattrib : 32));
    h = hmix64(h, &st.nstream, sizeof st.nstream);
    h = hmix64(h, st.stream, sizeof st.stream[0] * (size_t)(st.nstream < 16 ? st.nstream : 16));
    h = hmix64(h, &st.channel_mask, sizeof st.channel_mask);
    h = hmix64(h, &st.color_state[0], sizeof st.color_state[0]);
    h = hmix64(h, &st.ms[0xC], 1);
    h = hmix64(h, g_rt_remap, sizeof g_rt_remap);
    h = hmix64(h, g_enc_col_active, sizeof g_enc_col_active);
    return h ? h : 1;
}

// The 3D scene upscaled for the composite draw (RS_SCENE -> RS_OUT; runtime/nvn/vulkan/exec.c scene_upscale's
// MetalFX counterpart). BOTW's scene targets are at the internal resolution, the final image at the output's; the
// game's composite would scale bilinearly. Before that draw, MetalFX brings the scene to its size in the final image
// and the composite samples that at 1:1, while HUD, subtitles and the minimap stay at the output resolution.
static void draw_copy(id<MTLTexture> s, int sx0, int sy0, int sw, int sh, id<MTLTexture> d, int dx0, int dy0, int dw, int dh,
                      bool linear);

static void scene_upscale_draw(Prog *pr, CmdRec *r) {
    scene_up_tex = NULL;
    scene_up_img = nil;
    scene_up_sx = scene_up_sy = 1;
    scene_up_out_gw = scene_up_out_gh = 0;
    scene_up_bound_mask = 0;
    scene_up_same_size = 0;
    scene_up_in_w = scene_up_in_h = scene_up_out_w = scene_up_out_h = 0;
    static int on = -1;
    if (on < 0) on = getenv("LARECOMP_SCENE_UPSCALE") ? atoi(getenv("LARECOMP_SCENE_UPSCALE")) : 1;
    if (!on || g_settings.upscaler != UPSCALE_METALFX) return;
    NvnTexture *rt = st.rt.ncolor ? st.rt.color[0] : NULL;
    if (!rt || r->x[2] > 6 || !pr->fi->ntex || renderer_texture_group(rt) != 1) return;
    const float *vp = st.viewport[0];
    if (vp[2] < rt->width * 0.5f || vp[3] < rt->height * 0.5f) return;  // (a composite fills most of the image)
    float osx, osy;
    renderer_texture_scale(rt, &osx, &osy);
    NSUInteger ow = (NSUInteger)lroundf(vp[2] * osx), oh = (NSUInteger)lroundf(vp[3] * osy);
    if (!ow || !oh || ow > 16384 || oh > 16384) return;
    for (int i = 0; i < pr->fi->ntex && i < 64; i++) {
        ShaderTexture *stx = &pr->fi->tex[i];
        uint64_t h = shader_texture_handle(1, stx);
        uint32_t tic = h & 0xFFFFF;
        NvnTexEntry *e = (h && st.tpool && tic < (uint32_t)st.tpool->count) ? &((NvnTexEntry *)st.tpool->entries)[tic] : NULL;
        NvnTexture *t = e ? e->tex : NULL;
        // the scene: a full-size RS_SCENE target (not one of its reduced bloom/blur steps)
        if (!t || t->target != 1 || renderer_texture_group(t) != 2 || t->width * 2 < vp[2] || t->height * 2 < vp[3]) continue;
        if (t->samples > 1 || t->depth > 1) continue;
        if (e->has_view && (e->view.setmask & (4 | 8))) continue;  // (a format / swizzle view: the game's own sampling)
        id<MTLTexture> in = renderer_texture(t, nil, false);
        if (!in) continue;
        {
            static int log_bbox = -1;
            if (log_bbox < 0) log_bbox = getenv("LARECOMP_LOG_SCENE_OUT") != NULL;
            static int nib;
            if (log_bbox && nib < 6 && (in.pixelFormat == MTLPixelFormatRGBA8Unorm || in.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB ||
                            in.pixelFormat == MTLPixelFormatBGRA8Unorm || in.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB)) {
                end_pass(); // flush before readback
                int bx0, by0, bx1, by1; float meanv;
                metal_content_bbox(in, &bx0, &by0, &bx1, &by1, &meanv);
                nib++;
                LOG("[scene-in-bbox] guest %ux%u metal %lux%lu -> out %lux%lu bbox=%d,%d-%d,%d mean=%.1f\n",
                    t->width, t->height, (unsigned long)in.width, (unsigned long)in.height,
                    (unsigned long)ow, (unsigned long)oh, bx0, by0, bx1, by1, meanv);
                st.rt_dirty = true;
            }
        }
        if (ow <= in.width + 1 && oh <= in.height + 1) {
            // Same metal size (Match Retina: scene 1600*1.6 == out 1920*1.333 == 2560).
            // Tagging the stand-in with scene sx (ow/1600=1.6) makes composite place a
            // scene-sized quad into the out RT (RS_OUT metal bbox ~1600×900 — fin39/50).
            // Instead: fullscreen UV blit into an out-sized texture and tag sx=ow/out_guest
            // so sampling matches an out-scaled buffer (same as present MetalFX path).
            end_pass();
            static id<MTLTexture> same_up;
            static NSUInteger same_w, same_h;
            static MTLPixelFormat same_pf;
            if (!same_up || same_w != ow || same_h != oh || same_pf != in.pixelFormat) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:in.pixelFormat
                    width:ow height:oh mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                td.storageMode = MTLStorageModePrivate;
                same_up = [dev newTextureWithDescriptor:td];
                same_w = ow; same_h = oh; same_pf = in.pixelFormat;
            }
            // Fullscreen sample blit (UV 0..1): scales whatever is in `in` to fill `same_up`.
            draw_copy(in, 0, 0, (int)in.width, (int)in.height, same_up, 0, 0, (int)ow, (int)oh, true);
            st.rt_dirty = true;
            scene_up_tex = t;
            scene_up_img = same_up;
            scene_up_frame = renderer_present_count();
            scene_up_same_size = 1;
            scene_up_in_w = in.width; scene_up_in_h = in.height;
            scene_up_out_w = ow; scene_up_out_h = oh;
            // Out-relative scale (not scene guest): composite texel math uses out guest size.
            scene_up_sx = (float)ow / (float)rt->width;
            scene_up_sy = (float)oh / (float)rt->height;
            scene_up_out_gw = (int)rt->width; scene_up_out_gh = (int)rt->height;

            // Match/light-FX: prefill full metal RS_OUT from the stand-in. Guest composite verts
            // still only cover ~1920 metal (fin68/72) even with viewport 3072; BR would stay void.
            // 0.8 true upscale leaves up_ratio>=1.45 / no same_size — skip (keep fin69).
            // Consume frame_fresh so begin_pass LoadActionLoad keeps this prefill (else Clear wipes it).
            {
                float ur = scene_up_in_w ? (float)scene_up_out_w / (float)scene_up_in_w : 99.f;
                if (scene_up_same_size || ur < 1.45f) {
                    id<MTLTexture> dst = renderer_texture(rt, nil, true);
                    if (dst && scene_up_img && dst.width > scene_up_img.width * 0.9) {
                        draw_copy(scene_up_img, 0, 0, (int)scene_up_img.width, (int)scene_up_img.height,
                                  dst, 0, 0, (int)dst.width, (int)dst.height, true);
                        extern bool renderer_texture_first_write(NvnTexture *t);
                        extern bool renderer_texture_level_fresh(NvnTexture *t);
                        extern bool renderer_texture_frame_fresh(NvnTexture *t);
                        renderer_texture_first_write(rt);
                        renderer_texture_level_fresh(rt);
                        renderer_texture_frame_fresh(rt);
                        static int log_sout_pf = -1;
                        if (log_sout_pf < 0) log_sout_pf = getenv("LARECOMP_LOG_SCENE_OUT") != NULL;
                        static int npref;
                        if (log_sout_pf && npref++ < 8)
                            LOG("[scene-out-prefill] stand-in %lux%lu -> RS_OUT %lux%lu (same=%d ur=%.3f)\n",
                                (unsigned long)scene_up_img.width, (unsigned long)scene_up_img.height,
                                (unsigned long)dst.width, (unsigned long)dst.height, scene_up_same_size, ur);
                    }
                }
            }

            static int log_mfx = -1;
            if (log_mfx < 0) log_mfx = getenv("LARECOMP_LOG_SCENE_OUT") != NULL || getenv("LARECOMP_LOG_METALFX") != NULL;
            static int nsame;
            if (log_mfx && nsame++ < 8) {
                LOG("[metalfx] scene same-size upblit %ux%u -> %ux%u out-sc %.3f (scene guest %ux%u nvn %#x)\n",
                    (unsigned)in.width, (unsigned)in.height, (unsigned)ow, (unsigned)oh,
                    scene_up_sx, t->width, t->height, t->format);
                if (nsame <= 2 && getenv("LARECOMP_DUMP_SCENE_IN")) {
                    const char *dir = getenv("LARECOMP_SHOT_DIR") ? getenv("LARECOMP_SHOT_DIR") : "build/shots";
                    char path[512];
                    snprintf(path, sizeof path, "%s/scene_in_%lux%lu.png", dir, (unsigned long)in.width, (unsigned long)in.height);
                    renderer_save_texture(in, path);
                    LOG("[metalfx] saved scene-in %s\n", path);
                }
            }
            return;
        }
        end_pass();  // the scaler is its own pass; the composite's pass reloads after it
        id<MTLTexture> up = renderer_metalfx_scene(cb(), in, ow, oh);
        if (!up) return;
        st.rt_dirty = true;
        scene_up_tex = t;
        scene_up_img = up;
        scene_up_frame = renderer_present_count();
        scene_up_same_size = 0;
        scene_up_in_w = in.width; scene_up_in_h = in.height;
        scene_up_out_w = ow; scene_up_out_h = oh;
        // Out-relative scale (same as same-size upblit above). MetalFX output is ow×oh = composite
        // viewport × out scale ≈ full RS_OUT metal. Tagging with scene guest (ow/1600=1.6) makes
        // TXQ report 1600, so the composite still draws a scene-sized quad into 1920 out → metal
        // coverage 1600×pass_sx (fin50/57 crop at ~1600 or ~2133). Out-relative (ow/1920=pass_sx)
        // makes TXQ report 1920 → 1:1 fullscreen composite (Vulkan comment "samples at 1:1").
        scene_up_sx = (float)ow / (float)rt->width;
        scene_up_sy = (float)oh / (float)rt->height;
        scene_up_out_gw = (int)rt->width; scene_up_out_gh = (int)rt->height;

        // Match/light-FX: prefill full metal RS_OUT from the stand-in. Guest composite verts
        // still only cover ~1920 metal (fin68/72) even with viewport 3072; BR would stay void.
        // 0.8 true upscale leaves up_ratio>=1.45 / no same_size — skip (keep fin69).
        // Consume frame_fresh so begin_pass LoadActionLoad keeps this prefill (else Clear wipes it).
        {
            float ur = scene_up_in_w ? (float)scene_up_out_w / (float)scene_up_in_w : 99.f;
            if (scene_up_same_size || ur < 1.45f) {
                id<MTLTexture> dst = renderer_texture(rt, nil, true);
                if (dst && scene_up_img && dst.width > scene_up_img.width * 0.9) {
                draw_copy(scene_up_img, 0, 0, (int)scene_up_img.width, (int)scene_up_img.height,
                          dst, 0, 0, (int)dst.width, (int)dst.height, true);
                extern bool renderer_texture_first_write(NvnTexture *t);
                extern bool renderer_texture_level_fresh(NvnTexture *t);
                extern bool renderer_texture_frame_fresh(NvnTexture *t);
                renderer_texture_first_write(rt);
                renderer_texture_level_fresh(rt);
                renderer_texture_frame_fresh(rt);
                static int log_sout_pf2 = -1;
                if (log_sout_pf2 < 0) log_sout_pf2 = getenv("LARECOMP_LOG_SCENE_OUT") != NULL;
                static int npref;
                if (log_sout_pf2 && npref++ < 8)
                    LOG("[scene-out-prefill] stand-in %lux%lu -> RS_OUT %lux%lu (same=%d ur=%.3f)\n",
                        (unsigned long)scene_up_img.width, (unsigned long)scene_up_img.height,
                        (unsigned long)dst.width, (unsigned long)dst.height, scene_up_same_size, ur);
                }
            }
        }

        static NSUInteger lw, lh, low, loh;
        static float lsx;
        if (in.width != lw || in.height != lh || ow != low || oh != loh || scene_up_sx != lsx) {
            static int log_mfx_comp = -1;
            if (log_mfx_comp < 0) log_mfx_comp = getenv("LARECOMP_LOG_METALFX") != NULL || getenv("LARECOMP_LOG_SCENE_OUT") != NULL;
            if (log_mfx_comp)
                LOG("[metalfx] scene composite %ux%u -> %ux%u out-sc %.3f (scene guest %ux%u nvn %#x)\n",
                    (unsigned)in.width, (unsigned)in.height, (unsigned)ow, (unsigned)oh,
                    scene_up_sx, t->width, t->height, t->format);
            lw = in.width; lh = in.height; low = ow; loh = oh; lsx = scene_up_sx;
        }
        return;
    }
}

// metal.m present: did this frame's composite already upscale the scene with MetalFX (so the present
// path must neither SMAA nor CAS a second time)? scene_up_img is reset by every draw's
// scene_upscale_draw, so latch the frame it was last set in instead.
bool renderer_scene_upscaled(void) { return scene_up_frame == renderer_present_count() && scene_up_frame != 0; }

static void draw(CmdRec *r, bool indexed) {
    if (!st.program) { stat_skipped++; return; }
    {   // Video > Shadows off (g_settings.shadows; LARECOMP_SHADOWS=0/1): skip depth-only non-scene shadow passes.
        static int env_sh = -2;
        if (env_sh == -2) env_sh = getenv("LARECOMP_SHADOWS") ? atoi(getenv("LARECOMP_SHADOWS")) != 0 : -1;
        if (!(env_sh >= 0 ? env_sh : g_settings.shadows) && st.rt.ncolor == 0 && st.rt.depth &&
            renderer_texture_group(st.rt.depth) != 2) {
            stat_skipped++;
            return;
        }
    }
    static bool logged_modes;
    if (!logged_modes) {
        logged_modes = true;
        const char *cb = getenv("LARECOMP_CBUF_BASE"), *tb = getenv("LARECOMP_TEX_BASE");
        if (cb) cbuf_base = atoi(cb);
        if (tb) tex_base = atoi(tb);
    }
    ShaderKey vkey = {0}, fkey = {0};
    vkey.flip_y = fkey.flip_y = nvn_window_origin() == 0;
    vkey.depth_minus_one = nvn_depth_mode() == 0;
    for (int i = 0; i < 8; i++) fkey.color_remap[i] = g_rt_remap[i];
    for (int i = 0; i < st.nattrib; i++) vkey.attr_kind[i] = (uint8_t)attr_kind(st.attrib[i] & 0xFF);
    // Guest output i writes metal slot remap[i]: rt_kind[i] must match that metal attachment's effective format.
    for (int i = 0; i < 8; i++) {
        uint8_t m = g_rt_remap[i];
        if (m < 8 && m < (uint8_t)st.rt.ncolor && st.rt.color[m]) {
            uint32_t cf = (st.rt.has_cview[m] && (st.rt.cview[m].setmask & 4)) ? st.rt.cview[m].format : st.rt.color[m]->format;
            fkey.rt_kind[i] = (uint8_t)rt_kind(cf);
        }
    }
    {   // Guest D16 as Metal D32: quantize clip/frag depth to unorm16 so Equal material IDs still match.
        bool q = st.rt.depth && st.rt.depth->format == 0x32 && !renderer_depth16_is_native(st.rt.depth);
        vkey.depth16_quant = fkey.depth16_quant = q;
        // Scene D32 (0x34): snap to 24-bit levels (opt-in only; shifts look without clearing blocks).
        // LARECOMP_DEPTH24_QUANT=1 or LARECOMP_SOFT_DEPTH_D34_U24=1 enables. LARECOMP_NO_DEPTH24_QUANT=1 forces off.
        static int d24 = -1;
        if (d24 < 0) {
            if (getenv("LARECOMP_NO_DEPTH24_QUANT")) d24 = 0;
            else d24 = getenv("LARECOMP_DEPTH24_QUANT") != NULL || getenv("LARECOMP_SOFT_DEPTH_D34_U24") != NULL;
        }
        bool q24 = d24 && st.rt.depth && st.rt.depth->format == 0x34;
        vkey.depth24_quant = fkey.depth24_quant = q24 ? 1 : 0;
    }
    {   // Soft Equal/NotEqual on material-ID depth (0x32): opt-in fallback (LARECOMP_SOFT_DEPTH=1).
        // Default OFF: hardware Depth32Float Equal/NotEqual + depth16_quant keeps Early-Z enabled and avoids
        // the per-write pass break + R32Float snapshot blit (verified clean at 5K Great Plateau + shrine).
        static int use_soft = -1;
        if (use_soft < 0) {
            if (getenv("LARECOMP_NO_SOFT_DEPTH")) use_soft = 0;
            else use_soft = (getenv("LARECOMP_SOFT_DEPTH") != NULL || getenv("LARECOMP_SOFT_DEPTH_D34") != NULL) ? 1 : 0;
        }
        static uint64_t soft_only = 1;
        if (soft_only == 1) {
            const char *e = getenv("LARECOMP_SOFT_DEPTH_HASH");
            soft_only = e ? strtoull(e, NULL, 16) : 0;  // 0 = all Equal/NotEqual
        }
        uint8_t soft = 0;
        if (use_soft && st.rt.depth && st.ds[0] && !st.ds[1] && (st.ds[2] == 3 || st.ds[2] == 6)) {
            uint64_t fs = st.program && st.program->stages[1].code_addr ? st.program->stages[1].code_addr : 0;
            uint64_t fsh = fs ? hmix(1469598103934665603ull, (const void *)(uintptr_t)(fs + 0x30), 0x200) : 0;
            uint32_t fmt = st.rt.depth->format;
            uint32_t dw = st.rt.depth->width, dh = st.rt.depth->height;
            // Histogram Equal/NotEqual depth targets (printed every 2k). Default silent.
            // Opt in: LARECOMP_LOG_EQ_HIST=1
            static int log_eqh = -1;
            if (log_eqh < 0) log_eqh = getenv("LARECOMP_LOG_EQ_HIST") != NULL;
            if (log_eqh) {
                static uint64_t eq_hist[16]; static uint32_t eq_fmt[16], eq_w[16], eq_h[16], eq_cmp[16]; static int eq_n;
                static uint64_t eq_total;
                eq_total++;
                int slot = -1;
                for (int i = 0; i < eq_n; i++) if (eq_fmt[i]==fmt && eq_w[i]==dw && eq_h[i]==dh && eq_cmp[i]==st.ds[2]) { slot=i; break; }
                if (slot < 0 && eq_n < 16) { slot = eq_n++; eq_fmt[slot]=fmt; eq_w[slot]=dw; eq_h[slot]=dh; eq_cmp[slot]=st.ds[2]; }
                if (slot >= 0) eq_hist[slot]++;
                if ((eq_total & 0x7ffull) == 0) {
                    LOG("[eq-hist] total=%llu\n", (unsigned long long)eq_total);
                    for (int i = 0; i < eq_n; i++)
                        LOG("[eq-hist]  fmt=0x%x %ux%u cmp=%u n=%llu\n", eq_fmt[i], eq_w[i], eq_h[i], eq_cmp[i], (unsigned long long)eq_hist[i]);
                }
            }
            // Soft bypass: guest D16 material-ID (0x32) always; scene depth 0x34 Equal/NotEqual too.
            // eq-hist shows ~20x more Equal on 0x34 than 0x32; exact 800/1600 checks missed dynres (1520/760…).
            // Blit snapshot (g_soft_depth_copy) makes sampling safe. LARECOMP_NO_SOFT_DEPTH_D34=1 disables 0x34.
            static int soft_d34 = -1;
            // Default OFF: bit-exact soft Equal on scene D32 discards nearly all lighting (black frame).
            // Opt in with LARECOMP_SOFT_DEPTH_D34=1 once a tolerant compare lands.
            if (soft_d34 < 0) {
                soft_d34 = getenv("LARECOMP_SOFT_DEPTH_D34") != NULL;
                LOG("[soft-d34] enabled=%d (env SOFT_DEPTH_D34)\n", soft_d34);
            }
            bool d34_ok = soft_d34 && fmt == 0x34 && dw >= 640 && dh >= 360;
            bool fmt_ok = (fmt == 0x32) || d34_ok;
            if (fmt_ok && (!soft_only || fsh == soft_only)) {
                soft = st.ds[2];
                // 0x32 matid: unorm16 (mode 0). 0x34 scene: tolerant abs+fwidth (mode 2) by default when enabled.
                // Opt into proven-worse modes only for A/B: RAW=bit-exact, U16=unorm16.
                if (fmt == 0x34) {
                    // Modes: 0=u16, 1=bitexact, 2=rel, 3=ULP, 4=fwidth (default), 5=u24 (+DEPTH24 / U24 env).
                    static int d34_mode = -1;
                    if (d34_mode < 0) {
                        if (getenv("LARECOMP_SOFT_DEPTH_D34_RAW")) d34_mode = 1;
                        else if (getenv("LARECOMP_SOFT_DEPTH_D34_U16")) d34_mode = 0;
                        else if (getenv("LARECOMP_SOFT_DEPTH_D34_REL")) d34_mode = 2;
                        else if (getenv("LARECOMP_SOFT_DEPTH_D34_ULP")) d34_mode = 3;
                        else if (getenv("LARECOMP_SOFT_DEPTH_D34_U24")) d34_mode = 5;
                        else d34_mode = 4;  // fwidth; LARECOMP_SOFT_DEPTH_D34_FW=<k> default 1.0
                    }
                    fkey.soft_depth_mode = (uint8_t)d34_mode;
                } else {
                    fkey.soft_depth_mode = 0;
                }
            }
            static int log_soft = -1;
            if (log_soft < 0) log_soft = getenv("LARECOMP_LOG_SOFT_DEPTH") != NULL;
            static int eq_log, eq34_rt_log;
            if (log_soft && soft && eq_log < 64) {
                eq_log++;
                LOG("[soft-cand] fmt=0x%x ds=%02x%02x%02x soft=%u hash=%016llx %ux%u\n",
                    fmt, st.ds[0], st.ds[1], st.ds[2], soft, fsh, dw, dh);
            }
            // Fingerprint color RTs on scene-depth Equal (coalesce opportunity: same slots as G-buf?).
            if (log_soft && fmt == 0x34 && dw >= 640 && eq34_rt_log < 12) {
                eq34_rt_log++;
                LOG("[eq34-rt] ncolor=%d", st.rt.ncolor);
                for (int i = 0; i < st.rt.ncolor && i < 8; i++)
                    LOG(" c%d=%llx/%ux%u/f%#x", i, st.rt.color[i] ? (unsigned long long)st.rt.color[i]->addr : 0ull,
                        st.rt.color[i] ? st.rt.color[i]->width : 0, st.rt.color[i] ? st.rt.color[i]->height : 0,
                        st.rt.color[i] ? st.rt.color[i]->format : 0);
                LOG(" depth=%llx chmask=%08x\n", st.rt.depth ? (unsigned long long)st.rt.depth->addr : 0ull, st.channel_mask);
            }
        }
        fkey.soft_depth_cmp = soft;
    }
    // Offscreen persistent bake targets (3D noise/LUTs, 2D array, cubemap, cubemap array): compile
    // synchronously so one-shot load-time bakes are never skipped (prevents stuck black/brown/grey sky).
    // Small 2D offscreen targets (<=512) are excluded by default because combat VFX/UI buffers hit them
    // and caused render-thread hitches; set LARECOMP_SYNC_BAKE_SMALL=1 to restore the old broad check.
    static int no_sync_bake = -1, sync_bake_small = -1;
    if (no_sync_bake < 0) no_sync_bake = getenv("LARECOMP_NO_SYNC_BAKE") != NULL;
    if (sync_bake_small < 0) sync_bake_small = getenv("LARECOMP_SYNC_BAKE_SMALL") != NULL;
    bool sync_bake = false;
    if (!no_sync_bake) {
        for (int i = 0; i < st.rt.ncolor && i < 8; i++) {
            NvnTexture *t = st.rt.color[i];
            if (!t) continue;
            if (t->target == 2 || t->target == 4 || t->target == 8 || t->target == 9 ||
                (sync_bake_small && t->width <= 512 && t->height <= 512 && renderer_texture_group(t) == 0)) {
                sync_bake = true;
                break;
            }
        }
    }
    Prog *pr = get_program(st.program, &vkey, &fkey, sync_bake);
    if (!pr || !__atomic_load_n(&pr->ready, __ATOMIC_ACQUIRE)) { stat_skipped++; return; }
    {   // Interiors/dungeons draw a 16:9 backdrop quad over the still-rendered overworld: frames that
        // draw it are presented cropped to 16:9 (see backend_present).
        static uint64_t last_fs, last_hash;
        uint64_t fs = st.program->stages[1].code_addr;
        if (fs != last_fs) {
            last_fs = fs;
            last_hash = fs ? hmix(1469598103934665603ull, (const void *)(uintptr_t)(fs + 0x30), 0x200) : 0;
        }
        static uint64_t log_hash = 1;
        if (log_hash == 1) log_hash = getenv("LARECOMP_LOG_FSHASH") ? 0 : 2;
        if (!log_hash && g_debug_frame) LOG("[fshash] fs=%llx hash %016llx\n", fs, last_hash);
        {   // LARECOMP_SKIP_FSHASH=h1,h2,...: drop draws using these fragment shaders (find which draw makes what)
            static uint64_t skip[16];
            static int nskip = -1;
            if (nskip < 0) {
                nskip = 0;
                for (const char *p = getenv("LARECOMP_SKIP_FSHASH"); p && *p && nskip < 16;) {
                    skip[nskip++] = strtoull(p, (char **)&p, 16);
                    while (*p == ',') p++;
                }
            }
            for (int i = 0; i < nskip; i++) if (last_hash == skip[i]) { stat_skipped++; return; }
        }
        g_cur_fs_hash = last_hash;
        {   // Video > Effects (settings.h; vulkan/effects.h): skip disabled post-FX draws (and clear bloom/AO outputs).
            const uint64_t h = last_hash;
            static unsigned fx_seen;
#define MTL_FX_SEEN(bit, name) \
    do { if (!(fx_seen & (bit))) { fx_seen |= (bit); LOG("[fx] %s: its draws found (fs %016llx)\n", name, (unsigned long long)h); } } while (0)
            if (!g_settings.bloom) {
                bool bloom = false;
                for (int i = 0; i < st.rt.ncolor && i < 8; i++) {
                    NvnTexture *t = st.rt.color[i];
                    if (t && fx_bloom_target(h, t->target, t->format, t->width, t->height, t->samples)) {
                        static const float zero[4];
                        clear(i, 0, zero, 0xF, false, 0, false, 0, 0);
                        bloom = true;
                    }
                }
                if (bloom) { MTL_FX_SEEN(1, "bloom"); stat_skipped++; return; }
            }
            if (!g_settings.depth_of_field && h == FX_DOF_BLUR) {
                MTL_FX_SEEN(2, "depth of field");
                stat_skipped++;
                return;
            }
            if (!g_settings.ambient_occlusion && (h == FX_AO_DRAW || h == FX_AO_BLUR || h == FX_AO_LAST)) {
                MTL_FX_SEEN(4, "ambient occlusion");
                if (h == FX_AO_LAST && st.rt.ncolor > 0 && st.rt.color[0]) {
                    static const float one[4] = {1.0f, 1.0f, 1.0f, 1.0f};
                    clear(0, 0, one, 0xF, false, 0, false, 0, 0);
                }
                stat_skipped++;
                return;
            }
            if (!g_settings.local_lights && h == FX_LOCAL_LIGHTS) {
                MTL_FX_SEEN(8, "lamp and torch light");
                stat_skipped++;
                return;
            }
            if (!g_settings.light_shafts && h == FX_LIGHT_SHAFTS) {
                MTL_FX_SEEN(16, "light shafts");
                stat_skipped++;
                return;
            }
#undef MTL_FX_SEEN
        }
        extern void widescreen_backdrop_seen(uint64_t hash);
        if (last_hash) widescreen_backdrop_seen(last_hash);
        extern void widescreen_scene_ubo(const float *u, uint64_t size);  // (the camera's view-projection)
        if (st.ubuf[0][5].addr) widescreen_scene_ubo((const float *)(uintptr_t)st.ubuf[0][5].addr, st.ubuf[0][5].size);
        if (last_hash == 0x71fe31bbf03c3515ull && getenv("LARECOMP_LOG_INDOOR")) {
            static uint64_t lf;
                if (renderer_present_count() != lf) {
                lf = renderer_present_count();
                LOG("[backdrop] frame %llu count %llu rt %ux%u vp %.0f %.0f %.0f %.0f scissor %d %d %d %d\n", (unsigned long long)lf, r->x[2],
                    st.rt.ncolor && st.rt.color[0] ? st.rt.color[0]->width : 0, st.rt.ncolor && st.rt.color[0] ? st.rt.color[0]->height : 0,
                    st.viewport[0][0], st.viewport[0][1], st.viewport[0][2], st.viewport[0][3], st.scissor[0][0], st.scissor[0][1],
                    st.scissor[0][2], st.scissor[0][3]);
            }
        }
    }
    static int log_rt_w = -1, log_rt_h;
    if (log_rt_w < 0) { const char *e = getenv("LARECOMP_LOG_RT"); log_rt_w = 0; if (e) sscanf(e, "%dx%d", &log_rt_w, &log_rt_h); }
    static uint64_t log_rt_addr = 1;
    if (log_rt_addr == 1) { const char *e = getenv("LARECOMP_LOG_RT_ADDR"); log_rt_addr = e ? strtoull(e, NULL, 16) : 0; }
    bool addr_hit = false;
    for (int i = 0; log_rt_addr && i < st.rt.ncolor; i++)
        if (st.rt.color[i] && st.rt.color[i]->addr <= log_rt_addr + 0x40000 && st.rt.color[i]->addr + 0x40000 >= log_rt_addr) addr_hit = true;
    if (addr_hit) LOG("[rtaddr] rt0 addr %llx\n", st.rt.color[0] ? st.rt.color[0]->addr : 0);
    if (g_debug_frame || addr_hit || (log_rt_w && st.rt.ncolor && st.rt.color[0] && (int)st.rt.color[0]->width == log_rt_w &&
                          (int)st.rt.color[0]->height == log_rt_h))
        debug_draw(pr, r, indexed);
    resolve_feedback(&pr, fkey.soft_depth_cmp != 0);
    if (g_barrier_in_pass) {
        if (pr->fetch_n) g_barrier_in_pass = false;  // consecutive in-tile fb-fetch stays coherent without breaking the pass
        else if (enc) { end_pass(); st.rt_dirty = true; }
    }
    scene_upscale_draw(pr, r);
    // this draw's writes make snapshots of its attachments stale (only slots the FS actually writes)
    uint32_t draw_w = 0;
    if (st.rt.depth && ((st.ds[0] && st.ds[1]) || (pr->fi && pr->fi->writes_depth))) draw_w |= 1u << 8;
    if (st.rt.depth && (st.ds[0] && st.ds[1]) && st.rt.depth->width == 1600 && st.rt.depth->format == 0x34) {
        static int zlog; if (zlog < 24) { zlog++;
            LOG("[zpass] fs=%016llx ds=%02x%02x%02x color_n=%d chmask=%08x depth f0x%x\n",
                g_cur_fs_hash, st.ds[0], st.ds[1], st.ds[2], st.rt.ncolor, st.channel_mask, st.rt.depth->format);
        }
    }
    for (int i = 0; i < st.rt.ncolor && i < 8; i++)
        if (st.rt.color[i] && pr->fi && ((pr->fi->out_mask >> (i * 4)) & 0xF) && ((st.channel_mask >> (i * 4)) & 0xF))
            draw_w |= 1u << i;
    snap_reason = "draw-depthwrite";
    if (draw_w & (1u << 8)) {
        bool fb = false;
        for (int k = 0; k < nfeedback; k++) fb |= feedback_tex[k] == st.rt.depth;
        if (fb) snapshots_mark_fb_dirty(st.rt.depth);
        else snapshots_invalidate(st.rt.depth);
        g_pass_written |= 1u << 8;
    }
    snap_reason = "draw-colorwrite";
    for (int i = 0; i < st.rt.ncolor && i < 8; i++)
        if (draw_w & (1u << i)) {
            bool fb = false;
            for (int k = 0; k < nfeedback; k++) fb |= feedback_tex[k] == st.rt.color[i];
            if (fb) snapshots_mark_fb_dirty(st.rt.color[i]);
            else snapshots_invalidate(st.rt.color[i]);
            g_pass_written |= 1u << i;
            NvnTexture *ct = st.rt.color[i];
            // Track writers of the buffers matid samples (1600x900 / 1280x720 family) — any format.
            if (ct && ct->format == 0x25 && ct->width >= 640 && ct->height >= 360) {
                static int log_gbuf = -1;
                if (log_gbuf < 0) log_gbuf = getenv("LARECOMP_LOG_GBUF") != NULL || getenv("LARECOMP_DUMP_DEPTH") != NULL;
                if (log_gbuf) {
                    static uint64_t seen[32]; static int nseen;
                    uint64_t key = g_cur_fs_hash ^ ((uint64_t)ct->width << 32) ^ ((uint64_t)ct->format << 16) ^ (uint64_t)i;
                    int dup = 0; for (int k = 0; k < nseen; k++) if (seen[k] == key) { dup = 1; break; }
                    if (!dup && nseen < 32) {
                        seen[nseen++] = key;
                        uint64_t fsa = st.program && st.program->stages[1].code_addr ? st.program->stages[1].code_addr : 0;
                        LOG("[gbuf-write] fs=%016llx code=%llx rt%u %ux%u f0x%x tex=%llx ds=%02x%02x%02x chmask=%08x out=%08x depth=%s %ux%u f0x%x\n",
                            g_cur_fs_hash, (unsigned long long)fsa, i, ct->width, ct->height, ct->format, (unsigned long long)ct->addr,
                            st.ds[0], st.ds[1], st.ds[2], st.channel_mask, pr->fi ? pr->fi->out_mask : 0,
                            st.rt.depth ? "yes" : "NIL",
                            st.rt.depth ? st.rt.depth->width : 0, st.rt.depth ? st.rt.depth->height : 0,
                            st.rt.depth ? st.rt.depth->format : 0);
                    }
                }
            }
        }
    // Isolate fragment-depth writers so the next end_pass stores them before soft Equal samples.
    // 0x32 (matid) always: soft path needs a stable blit. 0x34 (scene): default OFF — splitting the
    // Metal pass forces TBDR Store/Load and is a prime suspect for HW Equal tile misses; opt in with
    // LARECOMP_ISOLATE_D34=1 (needed if soft D34 blit must see a committed writer).
    static int no_dstore = -1, iso_d34 = -1;
    if (no_dstore < 0) no_dstore = getenv("LARECOMP_NO_DEPTH_STORE") != NULL;
    if (iso_d34 < 0) {
        // Soft D34 needs committed depth for the R32 blit; HW-only path keeps 0x34 in-tile.
        iso_d34 = getenv("LARECOMP_ISOLATE_D34") != NULL || getenv("LARECOMP_SOFT_DEPTH_D34") != NULL;
    }
    // Isolate writers only if we are still in a live pass that will keep the same RT (otherwise begin_pass
    // ends once). Extra end_pass here double-Stores 0x34 when rt_dirty is already set for a color change.
    if (!no_dstore && !st.rt_dirty && pr->fi && pr->fi->writes_depth && st.rt.depth &&
        (st.rt.depth->format == 0x32 || (iso_d34 && st.rt.depth->format == 0x34)))
        end_pass();
    // Soft Equal/Notequal: blit a sampleable depth snapshot only when depth changed or source texture changed.
    if (fkey.soft_depth_cmp && st.rt.depth) {
        id<MTLTexture> cur_src = renderer_texture(st.rt.depth, nil, true);
        bool need_snap = cur_src && (!g_soft_depth_copy || g_soft_depth_src != st.rt.depth ||
                                     g_soft_depth_mtl != cur_src || g_soft_depth_copied_seq != g_depth_write_seq ||
                                     g_soft_depth_copy.width != cur_src.width || g_soft_depth_copy.height != cur_src.height ||
                                     g_soft_depth_copy.pixelFormat != MTLPixelFormatR32Float);
        if (need_snap) {
            // Cannot blit a live depth attachment; end first so previous depth writes store cleanly.
            bool closed = enc != nil;
            if (closed) end_pass();
            id<MTLTexture> src = renderer_texture(st.rt.depth, nil, true);
            if (src) {
                bool rebuilt = !g_soft_depth_copy || g_soft_depth_copy.width != src.width || g_soft_depth_copy.height != src.height
                    || g_soft_depth_copy.pixelFormat != MTLPixelFormatR32Float || g_soft_depth_src != st.rt.depth;
                if (rebuilt) {
                    // R32Float copy: sample as texture2d<float> reliably. Blitting Depth32->R32Float is supported
                    // and avoids depth2d/texture2d binding ambiguity that made soft Equal over/under accept.
                    MTLPixelFormat pf = MTLPixelFormatR32Float;
                    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf
                                                                                                 width:src.width height:src.height mipmapped:NO];
                    d.usage = MTLTextureUsageShaderRead;
                    d.storageMode = MTLStorageModePrivate;
                    g_soft_depth_copy = [dev newTextureWithDescriptor:d];
                    g_soft_depth_src = st.rt.depth;
                }
                id<MTLBlitCommandEncoder> b = [cb() blitCommandEncoder];
                [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                        sourceSize:MTLSizeMake(src.width, src.height, 1) toTexture:g_soft_depth_copy destinationSlice:0
                 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [b endEncoding];
                g_soft_depth_mtl = src;
                g_soft_depth_copied_seq = g_depth_write_seq;
                g_soft_depth_seq++;
                static int log_soft_blit = -1;
                if (log_soft_blit < 0) log_soft_blit = getenv("LARECOMP_LOG_SOFT_DEPTH") != NULL;
                static int blog;
                if (log_soft_blit && blog < 24) {
                    blog++;
                    LOG("[soft-depth] blit snapshot %ux%u fmt=%lu seq=%llu rebuilt=%d\n", (unsigned)src.width, (unsigned)src.height,
                        (unsigned long)src.pixelFormat, (unsigned long long)g_soft_depth_seq, rebuilt ? 1 : 0);
                }
            }
            if (closed) st.rt_dirty = true;
        }
    }
    begin_pass();
    // Re-apply write mask after begin_pass cleared g_pass_written; mark encoder depth for decomp.
    g_pass_written |= draw_w;
    g_last_draw_fb_fetch = pr->fetch_n != 0;
    // Trace Equal (or soft-Equal) draws into scene gbuf color0 — suspect of leaving 32×32 holes.
    {
        static int log_gbuf_eq = -1;
        if (log_gbuf_eq < 0) log_gbuf_eq = getenv("LARECOMP_LOG_GBUF") != NULL || getenv("LARECOMP_DUMP_DEPTH") != NULL;
        if (log_gbuf_eq && st.rt.ncolor >= 6 && st.rt.color[0] && st.rt.color[0]->format == 0x25 &&
            (st.rt.color[0]->width == 1280 || st.rt.color[0]->width == 1600) &&
            st.rt.depth && st.rt.depth->format == 0x34 && renderer_present_count() >= 850) {
            bool is_eq = (st.ds[0] && st.ds[2] == 3) || fkey.soft_depth_cmp;
            if (is_eq) {
                static int neq;
                if (neq < 24) {
                    neq++;
                    LOG("[gbuf-eq] fs=%016llx soft=%d ds=%02x%02x%02x ncolor=%d %ux%u zw=%d mask=%x\n",
                        g_cur_fs_hash, fkey.soft_depth_cmp ? 1 : 0, st.ds[0], st.ds[1], st.ds[2],
                        st.rt.ncolor, st.rt.color[0]->width, st.rt.color[0]->height, st.ds[1] ? 1 : 0,
                        st.channel_mask);
                }
            }
        }
    }
    if (draw_w & (1u << 8)) { g_enc_depth_wrote = true; g_depth_write_seq++; }
    if (draw_w & 0xFF) {
        // draw_w bits index st.rt.color[] (metal slots after remap already applied to st.rt).
        for (int mi = 0; mi < 8; mi++) {
            if (!((draw_w >> mi) & 1)) continue;
            if (mi >= st.rt.ncolor || !st.rt.color[mi]) continue;
            NvnTexture *ct = st.rt.color[mi];
            bool half = (ct->width == 640 && ct->height == 360) || (ct->width == 800 && ct->height == 450) ||
                        (ct->width == 320 && ct->height == 180);
            bool full = (ct->width == 1600 && ct->height == 900) || (ct->width == 1280 && ct->height == 720) ||
                        (ct->width == 1920 && ct->height == 1080);
            bool hdr = ct->format == 0x29 || ct->format == 0x3f || ct->format == 0x2e;
            bool rgba = ct->format == 0x25 || ct->format == 0x3d;
            // Half-res color + full-res HDR/scene RGBA + RS_OUT composite (1920×1080 f0x3d).
            if (!((half && (hdr || rgba)) || (full && (hdr || rgba || ct->format == 0x3d)))) continue;
            for (int k = 0; k < 8; k++) {
                if (g_light_wrt[k] == ct) break;
                if (!g_light_wrt[k]) {
                    g_light_wrt[k] = ct;
                    static int log_rs = -1;
                    if (log_rs < 0) log_rs = getenv("LARECOMP_DUMP_LIGHT") != NULL || getenv("LARECOMP_LOG_RS") != NULL;
                    static int nnote;
                    if (log_rs && nnote < 32 && (hdr || ct->format == 0x25 || ct->format == 0x3d) &&
                        (ct->width >= 1600 || ct->width == 1920)) {
                        nnote++;
                        LOG("[light-wrt] note %ux%u f%#x fs=%016llx ncolor=%d\n",
                            ct->width, ct->height, ct->format, g_cur_fs_hash, st.rt.ncolor);
                    }
                    break;
                }
            }
            // (detailed sample sizes logged post-bind as [rs-samp])
            {
                static int log_rs2 = -1;
                if (log_rs2 < 0) log_rs2 = getenv("LARECOMP_DUMP_LIGHT") != NULL || getenv("LARECOMP_LOG_RS") != NULL;
                if (log_rs2 && renderer_present_count() >= 850 &&
                    ((ct->format == 0x3d && (ct->width == 1920 || ct->width == 1280)) || (ct->format == 0x25 && (ct->width == 1600 || ct->width == 1280) && st.rt.ncolor <= 2))) {
                    static int nrs;
                    if (nrs < 24) {
                        nrs++;
                        LOG("[rs-write] %ux%u f%#x fs=%016llx ncolor=%d\n",
                            ct->width, ct->height, ct->format, g_cur_fs_hash, st.rt.ncolor);
                    }
                }
            }
        }
    }

    // vertex streams this draw reads (also computed inside the pipeline build on a cache miss)
    uint32_t used_streams = 0;
    for (int i = 0; i < 32; i++) {
        if (!(pr->vi->attr_mask & (1u << i))) continue;
        uint32_t a = i < st.nattrib ? st.attrib[i] : 0x2E;
        if (i >= st.nattrib || (a & 0xFF) == 0) used_streams |= 1u << 31;
        else used_streams |= 1u << ((a >> 8) & 0x1F);
    }
    // pipeline
    uint64_t phash = pipeline_state_hash(pr);
    uint32_t pslot = (uint32_t)(phash ^ (phash >> 29)) & (PIPE_TAB - 1);
    while (pipe_tab[pslot].key && pipe_tab[pslot].key != phash) pslot = (pslot + 1) & (PIPE_TAB - 1);
    id<MTLRenderPipelineState> pipe = pipe_tab[pslot].key ? (__bridge id<MTLRenderPipelineState>)pipe_tab[pslot].pipe : nil;
    if (!pipe) {
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = pr->vs;
    pd.fragmentFunction = pr->fs;
    attachment_formats(pd);
    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    for (int i = 0; i < 32; i++) {
        if (!(pr->vi->attr_mask & (1u << i))) continue;
        uint32_t a = i < st.nattrib ? st.attrib[i] : 0x2E;
        uint32_t fmt = a & 0xFF, stream = (a >> 8) & 0x1F, off = a >> 13;
        if (i >= st.nattrib || fmt == 0) {
            // unbound attribute: read zeros from a constant stream
            vd.attributes[i].format = MTLVertexFormatFloat4;
            vd.attributes[i].offset = 0;
            vd.attributes[i].bufferIndex = 30;
            vd.layouts[30].stepFunction = MTLVertexStepFunctionConstant;
            vd.layouts[30].stepRate = 0;
            vd.layouts[30].stride = 16;
            used_streams |= 1u << 31;
            continue;
        }
        vd.attributes[i].format = vertex_format(fmt);
        vd.attributes[i].offset = off;
        vd.attributes[i].bufferIndex = 18 + stream;
        used_streams |= 1u << stream;
        (void)is_int_format;
    }
    for (int s = 0; s < 12; s++) {
        if (!(used_streams & (1u << s))) continue;
        uint32_t stride = s < st.nstream ? st.stream[s][0] : 0, div = s < st.nstream ? st.stream[s][1] : 0;
        if (stride == 0) { vd.layouts[18 + s].stepFunction = MTLVertexStepFunctionConstant; vd.layouts[18 + s].stepRate = 0; vd.layouts[18 + s].stride = 16; }
        else {
            vd.layouts[18 + s].stride = (stride + 3) & ~3u;
            if (div) { vd.layouts[18 + s].stepFunction = MTLVertexStepFunctionPerInstance; vd.layouts[18 + s].stepRate = div; }
        }
    }
    pd.vertexDescriptor = vd;
    // Clear write masks then apply guest channel_mask / blend through g_rt_remap (sticky encoder).
    for (int i = 0; i < st.rt.ncolor && i < 8; i++) {
        if (!st.rt.color[i] || !g_enc_col_active[i]) continue;
        pd.colorAttachments[i].writeMask = MTLColorWriteMaskNone;
        pd.colorAttachments[i].blendingEnabled = NO;
    }
    for (int gi = 0; gi < 8; gi++) {
        uint8_t mi = g_rt_remap[gi];
        if (mi >= 8 || mi >= (uint8_t)st.rt.ncolor || !st.rt.color[mi]) continue;
        uint32_t m = (st.channel_mask >> (gi * 4)) & 0xF;
        if (!g_enc_col_active[mi]) {
            static int alog;
            if (m && alog++ < 8) LOG("[alias-write] gi=%d -> mi=%u (canon=%u) mask=%x fs=%016llx\n",
                                     gi, mi, g_enc_col_alias[mi], m, g_cur_fs_hash);
            continue;
        }
        MTLRenderPipelineColorAttachmentDescriptor *ca = pd.colorAttachments[mi];
        ca.writeMask |= (m & 1 ? MTLColorWriteMaskRed : 0) | (m & 2 ? MTLColorWriteMaskGreen : 0) |
                        (m & 4 ? MTLColorWriteMaskBlue : 0) | (m & 8 ? MTLColorWriteMaskAlpha : 0);
        bool blend_on = (st.color_state[0] >> gi) & 1;
        uint32_t cf = (st.rt.has_cview[mi] && (st.rt.cview[mi].setmask & 4)) ? st.rt.cview[mi].format : st.rt.color[mi]->format;
        if (blend_on && !rt_kind(cf)) {
            uint8_t *b = st.blend[gi < 8 ? gi : 0];
            ca.blendingEnabled = YES;
            ca.sourceRGBBlendFactor = blend_factor(b[1]);
            ca.destinationRGBBlendFactor = blend_factor(b[2]);
            ca.sourceAlphaBlendFactor = blend_factor(b[3]);
            ca.destinationAlphaBlendFactor = blend_factor(b[4]);
            ca.rgbBlendOperation = blend_op(b[5]);
            ca.alphaBlendOperation = blend_op(b[6]);
        }
    }
    pd.alphaToCoverageEnabled = st.ms[0xC] != 0;
    NSMutableString *pk = [NSMutableString stringWithFormat:@"%u %p %p %lu %lu", g_boot_gen, pr->vs, pr->fs,
                           (unsigned long)pd.depthAttachmentPixelFormat, (unsigned long)pd.stencilAttachmentPixelFormat];
    for (int i = 0; i < 8; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *ca = pd.colorAttachments[i];
        [pk appendFormat:@" %lu/%lu/%d/%lu/%lu/%lu/%lu/%lu/%lu", (unsigned long)ca.pixelFormat, (unsigned long)ca.writeMask,
                         ca.blendingEnabled, (unsigned long)ca.sourceRGBBlendFactor, (unsigned long)ca.destinationRGBBlendFactor,
                         (unsigned long)ca.sourceAlphaBlendFactor, (unsigned long)ca.destinationAlphaBlendFactor,
                         (unsigned long)ca.rgbBlendOperation, (unsigned long)ca.alphaBlendOperation];
    }
    for (int i = 0; i < 32; i++)
        if (pr->vi->attr_mask & (1u << i))
            [pk appendFormat:@" a%d:%lu/%lu/%lu", i, (unsigned long)vd.attributes[i].format, (unsigned long)vd.attributes[i].offset, (unsigned long)vd.attributes[i].bufferIndex];
    for (int s = 18; s < 31; s++)
        [pk appendFormat:@" l%lu/%lu/%lu", (unsigned long)vd.layouts[s].stride, (unsigned long)vd.layouts[s].stepFunction, (unsigned long)vd.layouts[s].stepRate];
    [pk appendFormat:@" s%lu a%d", (unsigned long)pd.rasterSampleCount, pd.alphaToCoverageEnabled];
    id pobj = cache[pk];
    NSMutableDictionary *ready_pipes = g_ready_pipes;  // async pipeline builds finished on Metal's threads
    static id pending;
    if (!ready_pipes) { ready_pipes = g_ready_pipes = [NSMutableDictionary new]; pending = [NSObject new]; }
    if (pobj == pending) {
        @synchronized(ready_pipes) {
            id done = ready_pipes[pk];
            if (done) { [ready_pipes removeObjectForKey:pk]; cache[pk] = done; pobj = done; }
        }
        if (pobj == pending) {
            if (sync_bake || sync_shaders()) pobj = nil;  // compile synchronously below rather than skipping bake
            else { stat_skipped++; fb_detour_restore(); return; }
        }
    }
    if (!pobj) {
        if (sync_bake || sync_shaders()) {
            NSError *err;
            pobj = TIMED_COMPILE([dev newRenderPipelineStateWithDescriptor:pd error:&err]);
            if (!pobj) {
                static int n;
                if (n++ < 10) LOG("[metal] pipeline failed: %s\n", err.localizedDescription.UTF8String);
                pobj = [NSNull null];
            }
            cache[pk] = pobj;
        } else {
            cache[pk] = pending;
            NSString *k = [pk copy];
            double t0 = now_ms();
            [dev newRenderPipelineStateWithDescriptor:pd completionHandler:^(id<MTLRenderPipelineState> ps, NSError *e) {
                if (!ps) { static int n; if (n++ < 10) LOG("[metal] pipeline failed: %s\n", e.localizedDescription.UTF8String); }
                @synchronized(ready_pipes) { ready_pipes[k] = ps ? (id)ps : (id)[NSNull null]; }
                @synchronized(cache) { stat_compile_ms += now_ms() - t0; }
                __atomic_fetch_add(&stat_compiles, 1, __ATOMIC_RELAXED);
            }];
            stat_skipped++;
            fb_detour_restore();
            return;
        }
    }
    if (pobj == [NSNull null]) { stat_skipped++; fb_detour_restore(); return; }
    pipe = pobj;
    pipe_tab[pslot].key = phash;
    pipe_tab[pslot].pipe = (__bridge void *)pipe;  // retained by the cache dictionary
    }
    if (!enc_cache_enabled() || ec.pipe != (__bridge void *)pipe) {
        [enc setRenderPipelineState:pipe];
        ec.pipe = (__bridge void *)pipe;
    }
    uint8_t dc = st.depth_clamp ? 1 : 0;
    if (!enc_cache_enabled() || ec.depth_clip != dc) {
        [enc setDepthClipMode:dc ? MTLDepthClipModeClamp : MTLDepthClipModeClip];
        ec.depth_clip = dc;
    }

    // depth / stencil
    static uint64_t last_dsk;
    static id<MTLDepthStencilState> last_dss;
    bool soft_depth = fkey.soft_depth_cmp != 0;
    // Metal: fragment [[depth(any)]] is only stored when depthWriteEnabled is YES. Guest material-ID writers
    // (72cb6d6200) export o.depth even when the bound NVN depth-stencil state has write disabled — force write on.
    bool force_zw = pr->fi && pr->fi->writes_depth && !soft_depth;
    // Scene gbuf Equal/Notequal on TBDR: HW Depth32 Equal leaves 32×32 pure-black holes in MRT
    // slot3 (and similar). Skip depth test for those fills only — NOT for Less opaque writers
    // (old GBUF_DEPTH_ALWAYS applied Always to all gbuf draws and washed the shrine).
    // Default ON for this narrow case; LARECOMP_NO_GBUF_EQUAL_ALWAYS=1 disables.
    // LARECOMP_GBUF_DEPTH_ALWAYS=1 keeps the old broad Always (debug only).
    static int gbuf_eq_always = -1, gbuf_always_broad = -1;
    // Opt-in: Equal-only Always did not clear slot3 holes (LE+zw writers are the main fillers).
    if (gbuf_eq_always < 0) gbuf_eq_always = getenv("LARECOMP_GBUF_EQUAL_ALWAYS") != NULL;
    if (gbuf_always_broad < 0) gbuf_always_broad = getenv("LARECOMP_GBUF_DEPTH_ALWAYS") != NULL;
    bool gbuf_eq = st.ds[0] && !st.ds[1] && (st.ds[2] == 3 || st.ds[2] == 6);
    bool gbuf_mrt = !soft_depth && st.rt.depth && st.rt.depth->format == 0x34 && st.rt.ncolor >= 3
        && st.rt.color[0] && st.rt.color[0]->format == 0x25 && st.rt.color[0]->width >= 640
        && (gbuf_always_broad || (gbuf_eq_always && gbuf_eq));
    static int no_less_le_key = -1;
    if (no_less_le_key < 0) no_less_le_key = getenv("LARECOMP_GBUF_LESS_AS_LE") == NULL;  // opt-in
    bool gbuf_less_as_le = !no_less_le_key && !soft_depth && !gbuf_mrt && st.ds[2] == 2
        && st.rt.depth && st.rt.depth->format == 0x34 && st.rt.ncolor >= 3
        && st.rt.color[0] && st.rt.color[0]->format == 0x25 && st.rt.color[0]->width >= 640;
    uint8_t dsk_extra[4] = { soft_depth ? 1 : 0, force_zw ? 1 : 0, gbuf_mrt ? 1 : 0, gbuf_less_as_le ? 1 : 0 };
    uint64_t dsk = hmix(hmix(hmix(hmix(0xcbf29ce484222325ull, st.ds, 8), st.stencil_mask, sizeof st.stencil_mask), st.stencil_vmask, sizeof st.stencil_vmask), dsk_extra, 4);
    id<MTLDepthStencilState> dss = dsk == last_dsk ? last_dss : nil;
    NSString *dk = nil;
    if (!dss) {
        dk = [NSString stringWithFormat:@"ds %02x%02x%02x%02x%02x%02x%02x%02x %x %x %x %x soft%d zw%d gbuf%d lessle%d", st.ds[0], st.ds[1], st.ds[2], st.ds[3],
                    st.ds[4], st.ds[5], st.ds[6], st.ds[7], st.stencil_mask[0], st.stencil_vmask[0], st.stencil_mask[1], st.stencil_vmask[1], soft_depth ? 1 : 0, force_zw ? 1 : 0, gbuf_mrt ? 1 : 0, gbuf_less_as_le ? 1 : 0];
        dss = cache[dk];
    }
    if (!dss) {
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        static int nodt = -1;
        if (nodt < 0) nodt = getenv("LARECOMP_NO_DEPTH_TEST") != NULL;
        if (soft_depth || nodt || !st.ds[0]) { dd.depthCompareFunction = MTLCompareFunctionAlways; dd.depthWriteEnabled = NO; }
        else if (gbuf_mrt) {
            dd.depthCompareFunction = MTLCompareFunctionAlways;
            dd.depthWriteEnabled = st.ds[1] != 0 || force_zw;
            static int gblog; if (gblog++ < 16)
                LOG("[gbuf-depth-always] fs=%016llx %ux%u ds=%02x%02x%02x ncolor=%d\n", g_cur_fs_hash,
                    st.rt.color[0]->width, st.rt.color[0]->height, st.ds[0], st.ds[1], st.ds[2], st.rt.ncolor);
        } else {
            MTLCompareFunction cf = compare_fn(st.ds[2]);
            // LARECOMP_D34_LE / EQUAL_AS_LE: scene-depth Equal→LessEqual when not writing depth
            // (deferred lighting). LASRecomp uses the same idea for decals; here it is opt-in for 0x34.
            static int eq_le = -1;
            if (eq_le < 0) eq_le = getenv("LARECOMP_D34_LE") != NULL || getenv("LARECOMP_EQUAL_AS_LE") != NULL;
            if (eq_le && st.rt.depth && st.rt.depth->format == 0x34 && st.ds[2] == 3 && !st.ds[1] && !force_zw)
                cf = MTLCompareFunctionLessEqual;
            // Auto Equal→LE on scene gbuf when host scale≠1 (TBDR Equal after scaled Store is flaky).
            // Opt out: LARECOMP_NO_GBUF_EQUAL_AS_LE=1. Broader EQUAL_AS_LE stays opt-in.
            {
                static int no_auto = -1;
                if (no_auto < 0) no_auto = getenv("LARECOMP_NO_GBUF_EQUAL_AS_LE") != NULL;
                bool scaled = pass_sx < 0.99f || pass_sx > 1.01f || pass_sy < 0.99f || pass_sy > 1.01f;
                bool gbuf = st.rt.depth && st.rt.depth->format == 0x34 && st.rt.ncolor >= 3
                    && st.rt.color[0] && st.rt.color[0]->format == 0x25 && st.rt.color[0]->width >= 640;
                if (!no_auto && !eq_le && scaled && gbuf && st.ds[2] == 3 && !st.ds[1] && !force_zw) {
                    cf = MTLCompareFunctionLessEqual;
                    static int elog;
                    if (elog < 8) {
                        elog++;
                        LOG("[gbuf-equal-as-le] scale=%.3fx%.3f fs=%016llx\n", pass_sx, pass_sy, g_cur_fs_hash);
                    }
                }
            }
            // Scene gbuf Less→LE (see gbuf_less_as_le above): z-prepass then same-Z colour.
            if (gbuf_less_as_le) {
                cf = MTLCompareFunctionLessEqual;
                static int llog;
                if (llog < 12) {
                    llog++;
                    LOG("[gbuf-less-as-le] fs=%016llx %ux%u zw=%d scale=%.3f\n", g_cur_fs_hash,
                        st.rt.color[0]->width, st.rt.color[0]->height, st.ds[1] ? 1 : 0, pass_sx);
                }
            }
            dd.depthCompareFunction = cf;
            dd.depthWriteEnabled = st.ds[1] != 0 || force_zw;
        }
        static int zlog;
        if (force_zw && zlog < 16) {
            zlog++;
            LOG("[depth-write] force zw=1 guest ds=%02x%02x%02x fs=%016llx\n", st.ds[0], st.ds[1], st.ds[2], g_cur_fs_hash);
        }
        if (st.ds[3]) {
            uint32_t ops = st.ds[5] | st.ds[6] << 8 | st.ds[7] << 16;
            for (int f = 0; f < 2; f++) {
                MTLStencilDescriptor *sd = [MTLStencilDescriptor new];
                sd.stencilCompareFunction = compare_fn(f ? st.ds[4] >> 4 : st.ds[4] & 0xF);
                uint32_t o = f ? ops >> 12 : ops;
                sd.stencilFailureOperation = stencil_op(o & 0xF);
                sd.depthFailureOperation = stencil_op((o >> 4) & 0xF);
                sd.depthStencilPassOperation = stencil_op((o >> 8) & 0xF);
                sd.readMask = st.stencil_vmask[f] & 0xFF;
                sd.writeMask = st.stencil_mask[f] & 0xFF;
                if (f) dd.backFaceStencil = sd; else dd.frontFaceStencil = sd;
            }
        }
        dss = [dev newDepthStencilStateWithDescriptor:dd];
        cache[dk] = dss;
    }
    if (!enc_cache_enabled() || ec.dss != (__bridge void *)dss) {
        [enc setDepthStencilState:dss];
        ec.dss = (__bridge void *)dss;
    }
    last_dsk = dsk;
    last_dss = dss;
    if (!enc_cache_enabled() || !ec.sref_set || ec.sref_f != st.stencil_ref[0] || ec.sref_b != st.stencil_ref[1]) {
        [enc setStencilFrontReferenceValue:st.stencil_ref[0] backReferenceValue:st.stencil_ref[1]];
        ec.sref_f = st.stencil_ref[0]; ec.sref_b = st.stencil_ref[1]; ec.sref_set = true;
    }
    if (!enc_cache_enabled() || !ec.blend_set || memcmp(ec.blend_c, st.blend_color, sizeof ec.blend_c) != 0) {
        [enc setBlendColorRed:st.blend_color[0] green:st.blend_color[1] blue:st.blend_color[2] alpha:st.blend_color[3]];
        memcpy(ec.blend_c, st.blend_color, sizeof ec.blend_c); ec.blend_set = true;
    }

    // rasterizer
    uint8_t cull = st.poly[0];
    if (vkey.flip_x) cull = 0;  // (mirror mode's composite: one full-screen quad, either winding)
    uint8_t cm = cull == 1 ? 1 : cull == 2 ? 2 : 0;
    if (!enc_cache_enabled() || ec.cull != cm) {
        [enc setCullMode:cm == 1 ? MTLCullModeFront : cm == 2 ? MTLCullModeBack : MTLCullModeNone];
        ec.cull = cm;
    }
    bool ccw = st.poly[1] == 1;
    uint8_t wn = (ccw != vkey.flip_y) ? 1 : 0;
    if (!enc_cache_enabled() || ec.winding != wn) {
        [enc setFrontFacingWinding:wn ? MTLWindingCounterClockwise : MTLWindingClockwise];
        ec.winding = wn;
    }
    uint8_t fm = st.poly[2] == 1 ? 1 : 0;
    if (!enc_cache_enabled() || ec.fill != fm) {
        [enc setTriangleFillMode:fm ? MTLTriangleFillModeLines : MTLTriangleFillModeFill];
        ec.fill = fm;
    }
    {   // polygon offset (decals on floors: without it they z-fight). Enables: bit 2 = fill (NVN PolygonOffsetEnable)
        static float last[3] = {0, 0, 0};
        float f[3] = {0, 0, 0};
        static int off = -1;  // LARECOMP_NO_DEPTH_BIAS: ignore the game's polygon offset (A/B tests)
        if (off < 0) off = getenv("LARECOMP_NO_DEPTH_BIAS") != NULL;
        if ((st.poly[3] & 4) && !off) memcpy(f, st.poly_offset, sizeof f);
        {   // Guest D16 stored as D32: polygon-offset units are in D16 ulps; D32's unit is ~256x finer (see Vulkan LARECOMP_DEPTH16_BIAS).
            static float kw = -1;
            if (kw < 0) kw = getenv("LARECOMP_DEPTH16_BIAS") ? (float)atof(getenv("LARECOMP_DEPTH16_BIAS")) : 256.0f;
            if (st.rt.depth && st.rt.depth->format == 0x32 && !renderer_depth16_is_native(st.rt.depth)) f[1] *= kw;
        }
        // Scene gbuf Less/LessEqual/Equal: after TBDR Store/Load the stored depth can sit slightly
        // *closer* than the regenerating fragment Z, so LE rejects and leaves 32×32 Clear-black holes
        // in MRT slot3. A small constant bias toward the camera bridges that without Always-wash.
        // Amplified under scene scale≠1 and after g_scene_depth_stored. Default ON.
        // LARECOMP_NO_GBUF_LE_BIAS=1 disables; LARECOMP_GBUF_LE_BIAS=<units> overrides base (negative).
        {
            static int no_le_bias = -1;
            static float le_bias_base = 0;
            if (no_le_bias < 0) {
                // Opt-in only: units bias did not clear holes in A/B; hole-fill is the default fix.
                const char *e = getenv("LARECOMP_GBUF_LE_BIAS");
                no_le_bias = e == NULL;
                le_bias_base = e ? (float)atof(e) : -64.f;
            }
            bool gbuf_le = !no_le_bias && !soft_depth && st.ds[0] && st.rt.depth && st.rt.depth->format == 0x34
                && st.rt.ncolor >= 3 && st.rt.color[0] && st.rt.color[0]->format == 0x25
                && st.rt.color[0]->width >= 640
                && (st.ds[2] == 2 || st.ds[2] == 3 || st.ds[2] == 4);  // Less / Equal / LessEqual
            if (gbuf_le) {
                float b = le_bias_base;
                if (g_scene_depth_stored) b *= 2.f;
                if (pass_sx < 0.99f || pass_sx > 1.01f || pass_sy < 0.99f || pass_sy > 1.01f) b *= 2.f;
                f[1] += b;
                static int blog;
                if (blog < 12) {
                    blog++;
                    LOG("[gbuf-le-bias] units=%g (base=%g stored=%d scale=%.3fx%.3f) ds=%02x%02x%02x\n",
                        f[1], le_bias_base, g_scene_depth_stored ? 1 : 0, pass_sx, pass_sy,
                        st.ds[0], st.ds[1], st.ds[2]);
                }
            }
        }
        static int nlog;
        if ((st.poly[3] & 4) && nlog < 3 && getenv("LARECOMP_LOG_BIAS")) { nlog++; LOG("[bias] factor %g units %g clamp %g\n", st.poly_offset[0], st.poly_offset[1], st.poly_offset[2]); }
        if (memcmp(f, last, sizeof f) || enc != last_bias_enc) {
            [enc setDepthBias:f[1] slopeScale:f[0] clamp:f[2]];
            memcpy(last, f, sizeof f);
            last_bias_enc = enc;
        }
    }
    float *vp = st.viewport[0];
    float zn = st.depth_range[0][0], zf = st.depth_range[0][1];

    // resources — textures first so up_fix can read gather slot scales, then patched cbufs
    bind_textures(0, pr->vi, 0);
    bind_textures(1, pr->fi, pr->fetch_mask);
    // After textures bound: log RS_OUT / scene composite samples (half-res fog → present?).
    if (st.rt.ncolor && st.rt.color[0] && pr->fi && renderer_present_count() >= 850) {
        NvnTexture *rt0 = st.rt.color[0];
        bool rs_out = rt0->format == 0x3d && (rt0->width == 1920 || rt0->width == 1280);
        bool scene_c = rt0->format == 0x25 && (rt0->width == 1600 || rt0->width == 1280) && st.rt.ncolor <= 2;
        if (rs_out || scene_c) {
            static int log_rs_samp = -1;
            if (log_rs_samp < 0) log_rs_samp = getenv("LARECOMP_DUMP_LIGHT") != NULL || getenv("LARECOMP_LOG_RS") != NULL;
            static uint64_t seen[48];
            static int nseen, nlog;
            int known = 0;
            for (int i = 0; i < nseen; i++) if (seen[i] == g_cur_fs_hash) known = 1;
            if (!known && nseen < 48) seen[nseen++] = g_cur_fs_hash;
            if (log_rs_samp && (!known || nlog < 6) && nlog < 36) {
                nlog++;
                LOG("[rs-samp] dst %ux%u f%#x fs=%016llx ntex=%d",
                    rt0->width, rt0->height, rt0->format, g_cur_fs_hash, pr->fi->ntex);
                for (int i = 0; i < pr->fi->ntex && i < 6; i++)
                    LOG(" t%d=%dx%d/f sc=%.2f", i, tex_wh[1][i][0], tex_wh[1][i][1], tex_sc[1][i][0]);
                LOG("\n");
                // Dump scene-sized sample once (the 1280/1600 source into RS_OUT composite).
                if (rs_out && pr->fi->ntex >= 1 && tex_wh[1][0][0] >= 1280 && tex_wh[1][0][1] >= 720) {
                    static int nsampdump;
                    if (nsampdump < 3 && getenv("LARECOMP_DUMP_LIGHT")) {
                        NvnTexture *stex = shader_texture_object(1, &pr->fi->tex[0]);
                        id<MTLTexture> mt = stex ? renderer_texture(stex, nil, false) : nil;
                        if (mt) {
                            const char *dir = getenv("LARECOMP_SHOT_DIR") ? getenv("LARECOMP_SHOT_DIR") : "build/shots";
                            char pngp[512];
                            snprintf(pngp, sizeof pngp, "%s/rs_samp_src_%dx%d_fs%016llx.png", dir,
                                     tex_wh[1][0][0], tex_wh[1][0][1], g_cur_fs_hash);
                            // Source is prior-pass RS_SCENE (not current RT); save without ending the RS_OUT pass.
                            renderer_flush();
                            renderer_save_texture(mt, pngp);
                            LOG("[dump-rs-samp] %s f%#x\n", pngp, stex ? stex->format : 0);
                            nsampdump++;
                        }
                    }
                }
            }
        }
    }
    scene_out_cbuf_patch = 0;
    {
        // Enable 1600→1920 cbuf patch when scene_up stand-in is same-size or light MetalFX.
        bool out_rt = st.rt.ncolor && st.rt.color[0] && renderer_texture_group(st.rt.color[0]) == 1
            && st.rt.color[0]->width >= 1280;
        bool scaled = pass_sx > 1.01f || pass_sy > 1.01f;
        bool samples_up = false;
        // Bound-mask only: sc==scene_up_sx also matches ordinary out-scaled 1280 buffers (fin74).
        if (out_rt && scaled && scene_up_tex && scene_up_bound_mask)
            samples_up = true;
        if (samples_up) {
            float up_ratio = scene_up_in_w > 0 ? (float)scene_up_out_w / (float)scene_up_in_w : 99.f;
            if (scene_up_same_size || up_ratio < 1.45f)
                scene_out_cbuf_patch = 1;
        }
    }
    up_fix_setup(pr);
    bind_cbufs(0, pr->vi);
    bind_cbufs(1, pr->fi);
    if (pr->vi->uses_gmem) enc_set_buf(enc, 0, g_guest_buffer, 0, GMEM_BUFFER_INDEX);
    static id<MTLBuffer> dbgvs;
    bool dbg_this = maxwell_dbg_vs && (const uint8_t *)(uintptr_t)st.program->stages[0].code_addr == maxwell_dbg_vs;
    if (dbg_this) {
        if (!dbgvs) dbgvs = [dev newBufferWithLength:2 * 64 * 8 * 16 options:MTLResourceStorageModeShared];
        memset(dbgvs.contents, 0xff, 2 * 64 * 8 * 16);
        enc_set_buf(enc, 0, dbgvs, 0, DBG_VS_BUFFER_INDEX);
    }
    if (pr->fi->uses_gmem) enc_set_buf(enc, 1, g_guest_buffer, 0, GMEM_BUFFER_INDEX);
    if (g_cur_fs_hash == 0x2be2b4c654bc45c0ull) {
        static int mlog;
        NvnTexture *vtex = pr->vi->ntex > 0 ? shader_texture_object(0, &pr->vi->tex[0]) : NULL;
        NvnTexture *ftex = pr->fi->ntex > 0 ? shader_texture_object(1, &pr->fi->tex[0]) : NULL;
        // Maxwell cb3 -> ubuf[stage][0] (cbuf_base=3). cb1 = compiler consts at code+const_offset.
        float v_cb3y = 0, v_cb10 = 0, f_cb3y = 0, f_cb10 = 0;
        if (st.ubuf[0][0].addr && st.ubuf[0][0].size >= 32)
            v_cb3y = ((const float *)(uintptr_t)st.ubuf[0][0].addr)[5];  // cb3[1][1]
        if (st.program && st.program->stages[0].code_addr && st.program->stages[0].const_size >= 4)
            v_cb10 = ((const float *)(uintptr_t)(st.program->stages[0].code_addr + st.program->stages[0].const_offset))[0];
        if (st.ubuf[1][0].addr && st.ubuf[1][0].size >= 32)
            f_cb3y = ((const float *)(uintptr_t)st.ubuf[1][0].addr)[5];
        if (st.program && st.program->stages[1].code_addr && st.program->stages[1].const_size >= 4)
            f_cb10 = ((const float *)(uintptr_t)(st.program->stages[1].code_addr + st.program->stages[1].const_offset))[0];
        static int log_matid = -1;
        if (log_matid < 0) log_matid = getenv("LARECOMP_DUMP_DEPTH") != NULL || getenv("LARECOMP_LOG_MATID") != NULL;
        if (log_matid && mlog < 48) {
            mlog++;
            LOG("[matid-in] rt %ux%u d0x%x vp %.0f,%.0f %.0fx%.0f sc %d,%d %dx%d pass_s %.3f,%.3f\n",
                st.rt.depth ? st.rt.depth->width : 0, st.rt.depth ? st.rt.depth->height : 0,
                st.rt.depth ? st.rt.depth->format : 0,
                st.viewport[0][0], st.viewport[0][1], st.viewport[0][2], st.viewport[0][3],
                st.scissor[0][0], st.scissor[0][1], st.scissor[0][2], st.scissor[0][3],
                pass_sx, pass_sy);
            LOG("[matid-in]  vs_tex0 %s %ux%u | fs_tex0 %s %ux%u f0x%x addr=%llx gpu=%d | VS cb1[0][0]=%g cb3[1][1]=%g | FS cb1[0][0]=%g cb3[1][1]=%g\n",
                vtex ? "yes" : "NIL", vtex ? vtex->width : 0, vtex ? vtex->height : 0,
                ftex ? "yes" : "NIL", ftex ? ftex->width : 0, ftex ? ftex->height : 0,
                ftex ? ftex->format : 0, ftex ? (unsigned long long)ftex->addr : 0ull, ftex ? (int)renderer_is_gpu_owned(ftex) : -1,
                v_cb10, v_cb3y, f_cb10, f_cb3y);
        }
        // Dump FS t0 once per unique size when DUMP_DEPTH set. Do NOT end_pass/flush here — that
        // aborts the in-flight matid encode (left depth at clear=1). Source was stored by a prior pass.
        if (getenv("LARECOMP_DUMP_DEPTH") && ftex && mlog <= 24) {
            id<MTLTexture> ft = renderer_texture(ftex, nil, false);
            if (ft && ft.textureType == MTLTextureType2D) {
                char path[256];
                snprintf(path, sizeof path, "build/matid_src_%ux%u_f%x.png", ftex->width, ftex->height, ftex->format);
                renderer_save_texture(ft, path);
                LOG("[matid-in] dumped src %s\n", path);
            }
        }
    }
    if (soft_depth && st.rt.depth) {
        // Prefer blit snapshot (defined sample); fall back to live attachment if snapshot missing.
        id<MTLTexture> soft_dt = g_soft_depth_copy ? g_soft_depth_copy : renderer_texture(st.rt.depth, nil, true);
        if (soft_dt) enc_set_tex(enc, 1, soft_dt, SOFT_DEPTH_TEX_INDEX);
        static uint64_t soft_hits; soft_hits++;
        {
            static int log_soft_hits = -1;
            if (log_soft_hits < 0) log_soft_hits = getenv("LARECOMP_LOG_SOFT_DEPTH") != NULL;
            if (log_soft_hits && (soft_hits == 1 || (soft_hits & 0xfffull) == 0))
                LOG("[soft-depth] hits=%llu cmp=%u %ux%u\n", (unsigned long long)soft_hits, fkey.soft_depth_cmp,
                    st.rt.depth->width, st.rt.depth->height);
        }
    }
    if (pr->vi->uses_rscale) {  // (M1a-3.4: MSL vertex shaders bind rscale too; guest texel math for scaled targets)
        float rs[66][4] = {{pass_sx, pass_sy, 0, 0}};
        for (int i = 0; i < pr->vi->ntex && i < 64; i++) { rs[1 + i][0] = tex_sc[0][i][0]; rs[1 + i][1] = tex_sc[0][i][1]; }
        if (vkey.flip_x) rs[65][0] = st.rt.ncolor ? (float)st.rt.color[0]->width : 0;  // (mirror mode's composite width)
        int slot = pr->vi->vs_rscale_slot >= 0 ? pr->vi->vs_rscale_slot : 2;
        enc_set_bytes(enc, 0, rs, (NSUInteger)(vkey.flip_x ? 66 : 1 + pr->vi->ntex) * 16, slot);
    }
    vp_sx = pass_sx; vp_sy = pass_sy; vp_ox = 0; vp_oy = 0;
    float rscale_sx = pass_sx, rscale_sy = pass_sy;  // FS fragcoord; geom stretch must not inflate
    if (fabsf(pass_sx - pass_sy) > 0.01f * pass_sy && st.rt.ncolor && renderer_texture_presented(st.rt.color[0])) {
        // Draws into the swapchain image: draws that sample the full-size reshaped scene (the final
        // composite, blurred menu backgrounds) and untextured full-screen fades fill the window; everything
        // else (HUD, text, menus, movie frames) goes into a centred 16:9 box.
        bool reads_scene = false;  // samples a reshaped texture the size of the framebuffer (the scene itself)
        for (int i = 0; i < pr->fi->ntex && i < 64; i++)
            if ((tex_sc[1][i][0] != 1 || tex_sc[1][i][1] != 1) && tex_wh[1][i][0] == st.rt.color[0]->width &&
                tex_wh[1][i][1] == st.rt.color[0]->height)
                reads_scene = true;
        // Full-screen overlays without textures (fades, flashes) cover the whole window too.
        bool fullscreen_quad = r->x[2] <= 6 && st.viewport[0][0] == 0 && st.viewport[0][1] == 0 &&
                               st.viewport[0][2] >= st.rt.color[0]->width && st.viewport[0][3] >= st.rt.color[0]->height;
        bool fullscreen_fill = pr->fi->ntex == 0 && fullscreen_quad;
        // A full-screen quad sampling a reshaped (screen-shaped) texture is a scene background too, even a
        // downscaled one: the blurred scene behind the pause menu reads a 192x108 copy.
        // (single-texture draws only: the menu's frosted panels sample the same blurred copy but are UI pieces)
        if (fullscreen_quad && !reads_scene && pr->fi->ntex == 1 && (tex_sc[1][0][0] != 1 || tex_sc[1][0][1] != 1))
            reads_scene = true;
        static uint64_t wide_frame = ~0ull;  // the latest draw this frame filled the window (nothing boxed since)
        if (reads_scene) wide_frame = renderer_present_count();
        // Black or white fills are fades and flashes: always the whole window. Coloured ones (the file-select
        // tint) stay boxed unless they directly follow the composite. Colour = first fragment cbuf (rgb).
        bool fade_fill = false;
        if (fullscreen_fill && st.ubuf[1][0].addr && st.ubuf[1][0].size >= 12) {
            const float *c = (const float *)(uintptr_t)st.ubuf[1][0].addr;
            bool black = c[0] < 0.01f && c[1] < 0.01f && c[2] < 0.01f, white = c[0] > 0.99f && c[1] > 0.99f && c[2] > 0.99f;
            fade_fill = black || white;
        }
        bool composite = reads_scene || fade_fill || (fullscreen_fill && wide_frame == renderer_present_count());
        if (!composite) wide_frame = ~0ull;
        static int log_fills = -1;  // LARECOMP_LOG_FILLS: every full-screen untextured fill (fs hash, colour cbuf, decision)
        if (log_fills < 0) log_fills = getenv("LARECOMP_LOG_FILLS") != NULL;
        if (log_fills && fullscreen_fill) {
            static uint64_t lastf; static int nthis;
            uint64_t f = renderer_present_count();
            if (f != lastf) { lastf = f; nthis = 0; }
            if (nthis++ < 4 && f % 6 == 0) {
                const float *c = st.ubuf[1][0].addr ? (const float *)(uintptr_t)st.ubuf[1][0].addr : NULL;
                LOG("[fill] frame %llu fs=%llx composite %d cb0 %g %g %g %g | %g %g %g %g\n", (unsigned long long)f,
                    st.program->stages[1].code_addr, composite, c ? c[0] : -1, c ? c[1] : -1, c ? c[2] : -1, c ? c[3] : -1,
                    c ? c[4] : -1, c ? c[5] : -1, c ? c[6] : -1, c ? c[7] : -1);
            }
        }
        if (g_debug_frame && getenv("LARECOMP_LOG_UI")) {
            LOG("[ui2] fs=%llx count %llu ntex %d reads_scene %d fill %d quad %d -> %d |", st.program->stages[1].code_addr, r->x[2],
                pr->fi->ntex, reads_scene, fullscreen_fill, fullscreen_quad, composite);
            for (int i = 0; i < pr->fi->ntex && i < 4; i++)
                LOG(" t%d %dx%d sc %.2f,%.2f", i, tex_wh[1][i][0], tex_wh[1][i][1], tex_sc[1][i][0], tex_sc[1][i][1]);
            LOG(" | rt %ux%u vp %.0f,%.0f %.0fx%.0f\n", st.rt.color[0]->width, st.rt.color[0]->height, st.viewport[0][0],
                st.viewport[0][1], st.viewport[0][2], st.viewport[0][3]);
        }
        if (!composite) {  // centred 16:9 region with a uniform scale
            int pw, ph;
            pass_size(&pw, &ph);
            float u = fminf(pass_sx, pass_sy);
            vp_sx = vp_sy = u;
            rscale_sx = rscale_sy = u;  // UI boxed: fragcoord matches boxed viewport
            vp_ox = (pw - st.rt.color[0]->width * u) * 0.5f;
            vp_oy = (ph - st.rt.color[0]->height * u) * 0.5f;
        }
    }
    // Scene→out composite: game often emits a scene-sized quad (1600) into RS_OUT (1920). With
    // host scale>1 that becomes a TL crop (fin50: edge≈1600 metal; fin57: ≈1600×out_sx). MetalFX
    // stand-in is already out-sized; stretch the viewport so the scene quad fills the out RT.
    // Opt out: LARECOMP_NO_SCENE_OUT_STRETCH=1.
    {
        static int no_stretch = -1;
        if (no_stretch < 0) no_stretch = getenv("LARECOMP_NO_SCENE_OUT_STRETCH") != NULL;
        bool out_rt = st.rt.ncolor && st.rt.color[0] && renderer_texture_group(st.rt.color[0]) == 1
            && st.rt.color[0]->width >= 1280;
        bool scaled = pass_sx > 1.01f || pass_sy > 1.01f;
        bool samples_scene_up = false;
        bool samples_scene = false;
        int scene_tw = 0, scene_th = 0;
        if (!no_stretch && scaled && out_rt && pr->fi && vp[2] >= 640.f && vp[3] >= 360.f) {
            for (int i = 0; i < pr->fi->ntex && i < 64; i++) {
                bool is_up = (scene_up_bound_mask & (1u << i)) != 0;
                if (is_up) { samples_scene_up = true; scene_tw = tex_wh[1][i][0]; scene_th = tex_wh[1][i][1]; }
                if (tex_wh[1][i][0] >= 640 && tex_wh[1][i][1] >= 360
                    && (tex_sc[1][i][0] > 1.01f || tex_sc[1][i][1] > 1.01f || is_up)
                    && tex_wh[1][i][0] <= 1920 && tex_wh[1][i][1] <= 1080) {
                    samples_scene = true;
                    if (!scene_tw) { scene_tw = tex_wh[1][i][0]; scene_th = tex_wh[1][i][1]; }
                }
            }
        }
        // Geometry-only stretch for scene→out. out-sc makes TXQ report out size, but verts are still
        // a docked 1600×900 quad (cbuf) — without viewport stretch Match crops (fin50/fin65).
        // Inflating rscale[0] with that stretch made fragcoord/UV think the FB is 1600-wide → ~1.2×
        // zoom (fin60/61 vs fin51). So: stretch Metal viewport only; keep rs_sx/rs_sy = pass for FS.
        // Ref is always docked 1600×900 (never dynres tex_wh). Opt out: NO_SCENE_OUT_STRETCH=1.
        bool scene_vp = out_rt && vp[2] <= (float)st.rt.color[0]->width * 0.95f
            && vp[3] <= (float)st.rt.color[0]->height * 0.95f;
        const float dock_w = 1600.f, dock_h = 900.f;
        // rscale_sx/sy already = pass; geom stretch below leaves them alone
        // Match/light-FX: map docked 1600 quad onto FULL metal RT (not merely out guest 1920).
        // fin68 used stx=out_guest/dock → metal edge 1600×1.2=1920. Use metal_w/dock instead
        // so 1600×(2560/1600)=2560. rscale stays pass (no UV zoom). 0.8 true upscale: no stretch.
        float up_ratio = (samples_scene_up && scene_up_in_w > 0)
            ? (float)scene_up_out_w / (float)scene_up_in_w : 99.f;
        bool need_up = samples_scene_up && (scene_up_same_size || up_ratio < 1.45f);
        bool need_fb = !samples_scene_up && samples_scene && scene_vp;
        bool need = !no_stretch && scaled && out_rt && (need_up || need_fb);
        int force_mw = 0, force_mh = 0;
        if (need) {
            int pw = 0, ph = 0;
            pass_size(&pw, &ph);
            // Prefer live Metal texture size (authoritative host pixels)
            id<MTLTexture> rtm = renderer_texture(st.rt.color[0], nil, true);
            if (rtm) { pw = (int)rtm.width; ph = (int)rtm.height; }
            float stx, sty;
            if (need_up) {
                // Absolute geom scale: docked scene guest → full metal
                vp_sx = (float)pw / dock_w;
                vp_sy = (float)ph / dock_h;
                stx = vp_sx / (pass_sx > 1e-6f ? pass_sx : 1.f);
                sty = vp_sy / (pass_sy > 1e-6f ? pass_sy : 1.f);
                force_mw = pw; force_mh = ph;  // scissor full RT below
            } else {
                stx = (float)st.rt.color[0]->width / vp[2];
                sty = (float)st.rt.color[0]->height / vp[3];
                vp_sx *= stx; vp_sy *= sty;
            }
            static int log_sout = -1;
            if (log_sout < 0) log_sout = getenv("LARECOMP_LOG_SCENE_OUT") != NULL;
            static int nst;
            if (log_sout && nst++ < 16)
                LOG("[scene-out-stretch] geom-only guest vp %.0fx%.0f out %ux%u pass %.3f metal %dx%d same=%d up_ratio=%.3f -> geom %.3f rs %.3f (×%.3f)\n",
                    vp[2], vp[3], st.rt.color[0]->width, st.rt.color[0]->height, pass_sx, pw, ph,
                    scene_up_same_size, up_ratio, vp_sx, rscale_sx, stx);
        }
    }
    {   // camera-attached effects sized for 16:9 are widened with the view (runtime/hle/widescreen.c)
        extern float widescreen_effect_stretch(uint64_t fs_hash);
        float k = widescreen_effect_stretch(g_cur_fs_hash);
        double vx = vp[0] * vp_sx + vp_ox, vw = vp[2] * vp_sx;
        double vy = vp[1] * vp_sy + vp_oy, vh = vp[3] * vp_sy;
        if (k > 1.0f) { vx -= vw * (k - 1) / 2; vw *= k; }
        // scene_up Match: place docked quad via geom scale; if guest vp is already out-sized,
        // remap as if vp were dock so metal coverage is full RT (1600*metal/1600).
        if (scene_out_cbuf_patch && st.rt.ncolor && st.rt.color[0]) {
            id<MTLTexture> rtm = renderer_texture(st.rt.color[0], nil, true);
            if (rtm && rtm.width > 0) {
                // Always pin to exact metal RT. out-sc makes TXQ/tex_wh out-sized so verts are
                // fullscreen in guest vp; geom metal/dock made vw=3072 (1.2× zoom). Exact metal
                // + fullscreen verts → 1:1 fill. Docked-vert leftovers still covered by postfill.
                vx = 0; vy = 0; vw = (double)rtm.width; vh = (double)rtm.height;
            }
        }
        MTLViewport mvp = {vx, vy, vw, vh, zn, zf};
        if (!enc_cache_enabled() || !ec.vp_set || memcmp(&ec.vp, &mvp, sizeof mvp) != 0) {
            [enc setViewport:mvp];
            ec.vp = mvp;
            ec.vp_set = true;
        }
        if (scene_out_cbuf_patch) {
            static int log_sout_vp = -1;
            if (log_sout_vp < 0) log_sout_vp = getenv("LARECOMP_LOG_SCENE_OUT") != NULL;
            static int nvl;
            if (log_sout_vp && nvl++ < 10)
                LOG("[scene-out-vp] metal viewport %.1f,%.1f %.1fx%.1f geom=%.3f rs=%.3f guest_vp %.0fx%.0f\n",
                    vx, vy, vw, vh, vp_sx, rscale_sx, vp[2], vp[3]);
        }
        {
            static int log_vp = -1, vplog;
            if (log_vp < 0) log_vp = getenv("LARECOMP_LOG_VP") != NULL;
            bool scaled = pass_sx > 1.01f || pass_sy > 1.01f || pass_sx < 0.99f || pass_sy < 0.99f;
            bool big = st.rt.ncolor && st.rt.color[0] && st.rt.color[0]->width >= 640;
            int grp = big ? renderer_texture_group(st.rt.color[0]) : -1;
            bool presented = big && renderer_texture_presented(st.rt.color[0]);
            // Opt-in LARECOMP_LOG_VP=1; also always log the bug signature: metal vw≈guest w while scaled.
            bool bug_sig = scaled && big && fabsf(vw - vp[2]) < 2.f && vp[2] >= 640.f;
            if ((log_vp || bug_sig) && scaled && big && (grp == 2 || presented || grp == 1 || bug_sig) && vplog < 60) {
                // Dedup by guest vp + rt size + pass scale bucket
                static uint32_t last_key; uint32_t key = ((uint32_t)vp[2] << 16) ^ (uint32_t)vp[3] ^ ((uint32_t)(pass_sx*100)<<8) ^ (grp<<4) ^ (presented?1:0);
                if (key != last_key || vplog < 8) {
                    last_key = key; vplog++;
                    int pw, ph; pass_size(&pw, &ph);
                    LOG("[vp-scale] guest vp %.0f,%.0f %.0fx%.0f -> metal %.0f,%.0f %.0fx%.0f | pass %.3fx%.3f rtguest %ux%u pass_size %dx%d grp %d presented %d ntex %d\n",
                        vp[0], vp[1], vp[2], vp[3], vx, vy, vw, vh,
                        pass_sx, pass_sy, st.rt.color[0]->width, st.rt.color[0]->height, pw, ph,
                        grp, presented ? 1 : 0, pr->fi ? pr->fi->ntex : -1);
                }
            }
        }
    }
    apply_scissor();
    // Match scene_up: ensure scissor is the full metal RT (guest scissor may be 1600/1920).
    if (scene_out_cbuf_patch && st.rt.ncolor && st.rt.color[0]) {
        id<MTLTexture> rtm = renderer_texture(st.rt.color[0], nil, true);
        if (rtm && rtm.width > 0 && rtm.height > 0) {
            MTLScissorRect fsr = {0, 0, rtm.width, rtm.height};
            [enc setScissorRect:fsr];
            ec.sc = fsr;
            ec.sc_set = true;
        }
    }
    if (pr->fi->uses_rscale) {  // [0] = render target scale, [1 + i] = scale of texture i (+ lod bias in .zw)
        float rs[66][4] = {{rscale_sx, rscale_sy, vp_ox, vp_oy}};
        // The upscale offset applies while rendering into the scene targets (their pixels are magnified to
        // the display); samples in passes into the final image are already at display scale.
        float bias_off = (st.rt.ncolor && renderer_texture_group(st.rt.color[0]) == 2) ? lod_upscale_offset() : 0.0f;
        for (int i = 0; i < pr->fi->ntex && i < 64; i++) {
            rs[1 + i][0] = tex_sc[1][i][0]; rs[1 + i][1] = tex_sc[1][i][1];
            float b = tex_bias[1][i] + bias_off;
            rs[1 + i][2] = b < -4.0f ? -4.0f : b > 4.0f ? 4.0f : b;
            rs[1 + i][3] = bias_off;
        }
        if (fkey.flip_x) rs[65][0] = (float)st.rt.color[0]->width;  // (mirror mode: the composite's width, guest pixels)
        enc_set_bytes(enc, 1, rs, (NSUInteger)(fkey.flip_x ? 66 : 1 + pr->fi->ntex) * 16, RSCALE_BUFFER_INDEX);
    }
    if (pr->fi->uses_tint) {  // per-draw tint (strength 0: untouched): no game feature sets one yet
        float tint[8] = {0};
        enc_set_bytes(enc, 1, tint, sizeof tint, 19);
    }
    for (int s = 0; s < 12; s++) {
        if (!(used_streams & (1u << s))) continue;
        Range v = st.vbuf[s];
        uint32_t stride = s < st.nstream ? st.stream[s][0] : 0;
        if (v.addr && stride > 0 && (stride & 3u) && v.size >= stride) {
            // Metal requires vertex buffer strides to be multiples of 4; widen unaligned streams into the ring.
            uint32_t pstride = (stride + 3) & ~3u;
            uint64_t nv = v.size / stride;
            uint64_t need = nv * pstride;
            uint64_t off = ring_alloc(NULL, need ? need : 16);
            const uint8_t *src = (const uint8_t *)(uintptr_t)v.addr;
            uint8_t *dst = (uint8_t *)ring.contents + off;
            for (uint64_t vi = 0; vi < nv; vi++) memcpy(dst + vi * pstride, src + vi * stride, stride);
            enc_set_buf(enc, 0, ring, off, 18 + s);
        } else if (v.addr) {
            bind_guest(enc, true, v.addr, v.size ? v.size : 16, 18 + s);
        } else {
            static const float zero[4];
            enc_set_bytes(enc, 0, zero, 16, 18 + s);
        }
    }
    if (used_streams & (1u << 31)) { static const float zero[4] = {0, 0, 0, 1}; enc_set_bytes(enc, 0, zero, 16, 30); }

    // (one run of instances: LAS Recomp split instanced draws into runs, to tint some instances)
    uint32_t inst_all = indexed ? (uint32_t)r->x[6] : (uint32_t)r->x[4], base_all = indexed ? (uint32_t)r->x[5] : (uint32_t)r->x[3];
    if (!inst_all) inst_all = 1;
    uint32_t run_at[1] = {0}, run_n[1] = {inst_all};
    int nruns = 1;
    for (int ri = 0; ri < nruns; ri++) {
    // draw
    bool native;
    uint32_t mode = (uint32_t)r->x[0];
    MTLPrimitiveType pt = prim_type(mode, &native);
    if (!indexed) {
        uint32_t first = (uint32_t)r->x[1], count = (uint32_t)r->x[2], base_inst = base_all + run_at[ri], inst = run_n[ri];
        if (native) {
            [enc drawPrimitives:pt vertexStart:first vertexCount:count instanceCount:inst baseInstance:base_inst];
        } else if (mode == 6 || mode == 7 || mode == 9) {
            uint32_t n;
            id<MTLBuffer> ib = expand_indices(mode, count, NULL, 0, first, &n);
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:n indexType:MTLIndexTypeUInt32 indexBuffer:ib
                     indexBufferOffset:0 instanceCount:inst baseVertex:0 baseInstance:base_inst];
        } else { stat_skipped++; fb_detour_restore(); return; }
    } else {
        uint32_t itype = (uint32_t)r->x[1], count = (uint32_t)r->x[2];
        uint64_t iaddr = r->x[3];
        int32_t base_vertex = (int32_t)r->x[4];
        uint32_t base_inst = base_all + run_at[ri], inst = run_n[ri];
        if (native && itype != 0) {
            MTLIndexType it = itype == 1 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32;
            uint32_t isz = itype == 1 ? 2 : 4;
            id<MTLBuffer> ib;
            uint64_t ioff;
            if (iaddr >= HEAP_BASE && iaddr + (uint64_t)count * isz <= HEAP_BASE + HEAP_MAX && (iaddr % isz) == 0) {
                ib = g_guest_buffer; ioff = iaddr - HEAP_BASE;
            } else {
                ioff = ring_alloc((void *)(uintptr_t)iaddr, (uint64_t)count * isz); ib = ring;
            }
            [enc drawIndexedPrimitives:pt indexCount:count indexType:it indexBuffer:ib indexBufferOffset:ioff
                         instanceCount:inst baseVertex:base_vertex baseInstance:base_inst];
        } else {
            uint32_t n;
            id<MTLBuffer> ib;
            if (native) {  // 8-bit indices: widen
                uint32_t *w = malloc(count * 4 + 4);
                for (uint32_t i = 0; i < count; i++) w[i] = ((const uint8_t *)(uintptr_t)iaddr)[i];
                ib = [dev newBufferWithBytes:w length:count * 4 + 4 options:MTLResourceStorageModeShared];
                free(w);
                n = count;
            } else {
                ib = expand_indices(mode, count, (const void *)(uintptr_t)iaddr, (int)itype, 0, &n);
                pt = MTLPrimitiveTypeTriangle;
            }
            [enc drawIndexedPrimitives:pt indexCount:n indexType:MTLIndexTypeUInt32 indexBuffer:ib indexBufferOffset:0
                         instanceCount:inst baseVertex:base_vertex baseInstance:base_inst];
        }
    }
    }  // runs
    stat_draws++;
    static int dump_depth_draw = -1;
    if (dump_depth_draw < 0) dump_depth_draw = getenv("LARECOMP_DUMP_DEPTH") != NULL;
    if (dump_depth_draw) {
        for (int i = 0; i < st.rt.ncolor && i < 8; i++) {
            NvnTexture *ct = st.rt.color[i];
            if (!ct || ct->width != 1600 || ct->height != 900 || ct->format != 0x25) continue;
            if (!(draw_w & (1u << i))) continue;
            static uint64_t dumped_hash[8]; static int ndh;
            int seen = 0; for (int k = 0; k < ndh; k++) if (dumped_hash[k] == g_cur_fs_hash) seen = 1;
            if (seen || ndh >= 8) continue;
            dumped_hash[ndh++] = g_cur_fs_hash;
            end_pass();
            id<MTLTexture> mt = renderer_texture(ct, nil, true);
            if (mt) {
                char path[256];
                snprintf(path, sizeof path, "build/gbuf1600_%016llx.png", g_cur_fs_hash);
                renderer_save_texture(mt, path);
                LOG("[gbuf-dump] %s chmask=%08x\n", path, st.channel_mask);
            }
        }
    }
    // After encoding a material-ID depth writer: force store + optional raw dump (post-encode, not pre).
    if (!no_dstore && pr->fi && pr->fi->writes_depth && st.rt.depth && st.rt.depth->format == 0x32) {
        end_pass();
        g_depth_store_seq++;
        if (getenv("LARECOMP_DUMP_DEPTH") && (g_cur_fs_hash == 0x2be2b4c654bc45c0ull || getenv("LARECOMP_DUMP_ANY_MATID"))) {
            id<MTLTexture> dt = renderer_texture(st.rt.depth, nil, true);
            if (dt && dt.pixelFormat == MTLPixelFormatDepth32Float) {
                NSUInteger bpr = dt.width * 4;
                id<MTLBuffer> rb = [dev newBufferWithLength:bpr * dt.height options:MTLResourceStorageModeShared];
                id<MTLBlitCommandEncoder> bb = [cb() blitCommandEncoder];
                [bb copyFromTexture:dt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                         sourceSize:MTLSizeMake(dt.width, dt.height, 1) toBuffer:rb destinationOffset:0
                   destinationBytesPerRow:bpr destinationBytesPerImage:bpr * dt.height];
                [bb endEncoding];
                renderer_flush();
                char path[256];
                snprintf(path, sizeof path, "build/matid_depth_%ux%u_f%x.raw", st.rt.depth->width, st.rt.depth->height, st.rt.depth->format);
                FILE *dfp = fopen(path, "wb");
                if (dfp) { fwrite(rb.contents, 1, bpr * dt.height, dfp); fclose(dfp); }
                const float *f = (const float *)rb.contents;
                float mn = f[0], mx = f[0];
                for (NSUInteger i = 1; i < dt.width * dt.height; i++) { if (f[i] < mn) mn = f[i]; if (f[i] > mx) mx = f[i]; }
                double on = 0, off = 0; int non = 0, noff = 0;
                for (NSUInteger y = 1; y < dt.height; y++)
                    for (NSUInteger x = 0; x < dt.width; x++) {
                        float d = fabsf(f[y * dt.width + x] - f[(y - 1) * dt.width + x]);
                        if ((y & 15) == 0) { on += d; non++; } else { off += d; noff++; }
                    }
                LOG("[matid-post] hash=%016llx ds=%02x%02x%02x %ux%u min=%g max=%g tile16 on=%.6g off=%.6g ratio=%.3f zw=%d\n",
                    g_cur_fs_hash, st.ds[0], st.ds[1], st.ds[2], st.rt.depth->width, st.rt.depth->height, mn, mx,
                    on / (non + 1e-9), off / (noff + 1e-9), (on / (non + 1e-9)) / (off / (noff + 1e-9) + 1e-12),
                    (st.ds[1] != 0 || (pr->fi && pr->fi->writes_depth)) ? 1 : 0);
            }
        }
    }
    if (dbg_this) {
        static int nlog;
        if (nlog++ < 4) {
            renderer_flush();
            const float *f = dbgvs.contents;
            LOG("[dbgvs] draw %d:", nlog);
            for (int i = 0; i < 2; i++)
                for (int v = 0; v < 4; v++) LOG(" i%d v%d (%g %g %g %g) uv(%g %g %g)", i, v, f[(i * 8 + v) * 4], f[(i * 8 + v) * 4 + 1], f[(i * 8 + v) * 4 + 2], f[(i * 8 + v) * 4 + 3],
                                                f[(512 + i * 8 + v) * 4], f[(512 + i * 8 + v) * 4 + 1], f[(512 + i * 8 + v) * 4 + 2]);
            LOG("\n");
        }
    }
    // Match/light-FX: after scene_up composite, blit stand-in over full metal RS_OUT.
    // Prefill can still be cleared by a guest Clear; guest verts may only cover ~1920 metal
    // (fin68/74 hard edge). Postfill guarantees 2560 coverage. Skip 0.8 true upscale (keep fin69).
    if (scene_out_cbuf_patch && scene_up_img && st.rt.ncolor && st.rt.color[0]) {
        float ur = scene_up_in_w > 0 ? (float)scene_up_out_w / (float)scene_up_in_w : 99.f;
        if (scene_up_same_size || ur < 1.45f) {
            end_pass();
            id<MTLTexture> dst = renderer_texture(st.rt.color[0], nil, true);
            if (dst && dst.width == scene_up_img.width && dst.height == scene_up_img.height) {
                draw_copy(scene_up_img, 0, 0, (int)scene_up_img.width, (int)scene_up_img.height,
                          dst, 0, 0, (int)dst.width, (int)dst.height, true);
                extern bool renderer_texture_first_write(NvnTexture *t);
                extern bool renderer_texture_level_fresh(NvnTexture *t);
                extern bool renderer_texture_frame_fresh(NvnTexture *t);
                renderer_texture_first_write(st.rt.color[0]);
                renderer_texture_level_fresh(st.rt.color[0]);
                renderer_texture_frame_fresh(st.rt.color[0]);
                static int log_sout_post = -1;
                if (log_sout_post < 0) log_sout_post = getenv("LARECOMP_LOG_SCENE_OUT") != NULL;
                static int npost;
                if (log_sout_post && npost++ < 6)
                    LOG("[scene-out-postfill] stand-in %lux%lu -> RS_OUT (same=%d ur=%.3f)\n",
                        (unsigned long)scene_up_img.width, (unsigned long)scene_up_img.height,
                        scene_up_same_size, ur);
            }
            st.rt_dirty = true;
        }
    }
    fb_detour_restore();  // (depth detour: hand the guest's RT set back intact)
}

// ------------------------------------------------------------------ texture copies
typedef struct { uint64_t tex; NvnTextureView view; uint8_t has_view; int32_t region[6]; } TexRefRec;

static const char *copy_src =
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 pos [[position]]; float2 uv; };\n"
    "vertex V vs(uint vid [[vertex_id]], constant float4 &r [[buffer(0)]]) {\n"
    "  float2 p = float2((vid << 1) & 2, vid & 2); V o; o.pos = float4(p.x * 2 - 1, 1 - p.y * 2, 0, 1);\n"
    "  o.uv = r.xy + p * r.zw; return o; }\n"
    "fragment float4 fs(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
    "  return t.sample(s, in.uv); }\n"
    "struct D { float d [[depth(any)]]; };\n"
    "fragment D fs_depth(V in [[stage_in]], depth2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
    "  D o; o.d = t.sample(s, in.uv); return o; }\n";

// Bytes per block of the Metal texture backing an NVN format (RGB8 is expanded to RGBA8 on the host).
static uint64_t renderer_pixel_format_bytes(MTLPixelFormat pf, uint64_t nvn_bpb) {
    (void)pf;
    return nvn_bpb == 3 ? 4 : nvn_bpb;
}

// Linear guest memory <-> texture region. Row/image strides of 0 mean tightly packed.
static void copy_region_dims(NvnTexture *t, const TexRefRec *ref, const FormatInfo **fi, int32_t rg[6], int *level,
                             uint64_t *row, uint64_t *img) {
    *fi = nvn_format_info(t->format);
    memcpy(rg, ref->region, sizeof ref->region);
    if (!rg[3]) rg[3] = (int32_t)t->width;
    if (!rg[4]) rg[4] = (int32_t)t->height;
    if (!rg[5]) rg[5] = 1;
    *level = ref->has_view && (ref->view.setmask & 1) ? ref->view.base_level : 0;
    uint32_t wb = ((uint32_t)rg[3] + (*fi)->bw - 1) / (*fi)->bw, hb = ((uint32_t)rg[4] + (*fi)->bh - 1) / (*fi)->bh;
    *row = st.copy_row_stride ? st.copy_row_stride : (uint64_t)wb * (*fi)->bpb;
    *img = st.copy_image_stride ? st.copy_image_stride : *row * hb;
}

static void copy_buffer_to_texture(uint64_t src, const TexRefRec *dst) {
    NvnTexture *t = (NvnTexture *)(uintptr_t)dst->tex;
    if (!t || !src) return;
    snap_reason = "buf2tex"; snapshots_invalidate(t);
    if (renderer_format_is_depth(t->format)) g_depth_write_seq++;
    end_pass();
    const FormatInfo *fi;
    int32_t rg[6];
    int level;
    uint64_t row, img;
    copy_region_dims(t, dst, &fi, rg, &level, &row, &img);
    if (!fi || !fi->bpb) return;
    static int nlog;
    if (nlog++ < 20) LOG("[copy] buf %llx -> tex %ux%u f%#x region %d,%d,%d %dx%dx%d row %llu lvl %d\n", src, t->width, t->height, t->format, rg[0], rg[1], rg[2], rg[3], rg[4], rg[5], row, level);
    id<MTLBlitCommandEncoder> b = [cb() blitCommandEncoder];
    id<MTLTexture> tex = renderer_texture(t, b, false);  // make sure prior CPU contents are uploaded first
    renderer_mark_gpu_owned(t);
    bool array = tex.textureType == MTLTextureType2DArray || tex.textureType == MTLTextureTypeCube;
    uint32_t hb = ((uint32_t)rg[4] + fi->bh - 1) / fi->bh, wb = ((uint32_t)rg[3] + fi->bw - 1) / fi->bw;
    uint64_t mtl_bpb = renderer_pixel_format_bytes(tex.pixelFormat, fi->bpb);
    for (int z = 0; z < (array ? rg[5] : 1); z++) {
        const uint8_t *s = (const uint8_t *)(uintptr_t)(src + (uint64_t)z * img);
        uint64_t out_row = (uint64_t)wb * mtl_bpb;
        uint8_t *data = malloc(out_row * hb * (array ? 1 : rg[5]));
        for (int d = 0; d < (array ? 1 : rg[5]); d++)
            for (uint32_t y = 0; y < hb; y++) {
                const uint8_t *sr = s + (uint64_t)d * img + (uint64_t)y * row;
                uint8_t *dr = data + ((uint64_t)d * hb + y) * out_row;
                if (mtl_bpb == fi->bpb) memcpy(dr, sr, out_row);
                else if (fi->bpb == 3 && mtl_bpb == 4)
                    for (uint32_t x = 0; x < wb; x++) { memcpy(dr + x * 4, sr + x * 3, 3); dr[x * 4 + 3] = 255; }
                else memset(dr, 0, out_row);
            }
        id<MTLBuffer> staging = [dev newBufferWithBytes:data length:out_row * hb * (array ? 1 : rg[5])
                                                options:MTLResourceStorageModeShared];
        free(data);
        [b copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:out_row sourceBytesPerImage:out_row * hb
               sourceSize:MTLSizeMake(rg[3], rg[4], array ? 1 : rg[5]) toTexture:tex
         destinationSlice:array ? rg[2] + z : 0 destinationLevel:level
        destinationOrigin:MTLOriginMake(rg[0], rg[1], array ? 0 : rg[2])];
    }
    [b endEncoding];
}

// Color copy with scaling: draw src rect into dst rect (physical texels).
static id<MTLTexture> copy_raw_view(id<MTLTexture> t) {
    MTLPixelFormat pf = t.pixelFormat;
    MTLPixelFormat raw = pf == MTLPixelFormatRGBA8Unorm_sRGB ? MTLPixelFormatRGBA8Unorm
                       : pf == MTLPixelFormatBGRA8Unorm_sRGB ? MTLPixelFormatBGRA8Unorm : pf;
    if (raw == pf) return t;
    id<MTLTexture> v = [t newTextureViewWithPixelFormat:raw];
    return v ? v : t;
}

static void draw_copy(id<MTLTexture> s, int sx0, int sy0, int sw, int sh, id<MTLTexture> d, int dx0, int dy0, int dw, int dh,
                      bool linear) {
    static int raw = -1;  // LARECOMP_COPY_RAW_SRGB: copies move values unchanged (no sRGB decode/encode on either side)
    if (raw < 0) raw = getenv("LARECOMP_COPY_RAW_SRGB") != NULL;
    if (raw) { s = copy_raw_view(s); d = copy_raw_view(d); }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = d;
    bool full_dst = dx0 <= 0 && dy0 <= 0 && dw >= (int)d.width && dh >= (int)d.height;
    rp.colorAttachments[0].loadAction = full_dst ? MTLLoadActionDontCare : MTLLoadActionLoad;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb() renderCommandEncoderWithDescriptor:rp];
    NSString *key = [NSString stringWithFormat:@"copy %lu", (unsigned long)d.pixelFormat];
    id<MTLRenderPipelineState> pipe = cache[key];
    if (!pipe) {
        static id<MTLLibrary> lib;
        if (!lib) lib = TIMED_COMPILE([dev newLibraryWithSource:@(copy_src) options:nil error:nil]);
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat = d.pixelFormat;
        pipe = TIMED_COMPILE([dev newRenderPipelineStateWithDescriptor:pd error:nil]);
        cache[key] = pipe;
    }
    static id<MTLSamplerState> lin, near;
    if (!lin) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        near = [dev newSamplerStateWithDescriptor:sd];
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
        lin = [dev newSamplerStateWithDescriptor:sd];
    }
    float r[4] = {(float)sx0 / s.width, (float)sy0 / s.height, (float)sw / s.width, (float)sh / s.height};
    [e setRenderPipelineState:pipe];
    [e setViewport:(MTLViewport){dx0, dy0, dw, dh, 0, 1}];
    [e setVertexBytes:r length:16 atIndex:0];
    [e setFragmentTexture:s atIndex:0];
    [e setFragmentSamplerState:linear ? lin : near atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    stat_passes++;
}

static void copy_texture_to_buffer(const TexRefRec *src, uint64_t dst) {
    NvnTexture *t = (NvnTexture *)(uintptr_t)src->tex;
    if (!t || !dst || dst < HEAP_BASE) return;
    end_pass();
    const FormatInfo *fi;
    int32_t rg[6];
    int level;
    uint64_t row, img;
    copy_region_dims(t, src, &fi, rg, &level, &row, &img);
    if (!fi || !fi->bpb) return;
    {
        static int nlog;
        if (nlog++ < 12 || getenv("LARECOMP_LOG_READBACK"))
            LOG("[readback] tex %ux%u f%#x level %d region %d,%d %dx%d -> %llx row %llu\n", t->width, t->height,
                t->format, level, rg[0], rg[1], rg[3], rg[4], dst, row);
    }
    id<MTLTexture> tex = renderer_texture(t, nil, false);
    float tsx, tsy;
    renderer_texture_scale(t, &tsx, &tsy);
    if ((tsx != 1 || tsy != 1) && level == 0 && !renderer_format_is_depth(t->format)) {
        // the CPU expects guest-sized texels: filter the scaled allocation down first
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:tex.pixelFormat width:t->width
                                                                                      height:t->height mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> small = [dev newTextureWithDescriptor:td];
        draw_copy(tex, 0, 0, tex.width, tex.height, small, 0, 0, t->width, t->height, true);
        tex = small;
    }
    id<MTLBlitCommandEncoder> b = [cb() blitCommandEncoder];
    if (renderer_pixel_format_bytes(tex.pixelFormat, fi->bpb) != fi->bpb) { [b endEncoding]; return; }
    bool array = tex.textureType == MTLTextureType2DArray || tex.textureType == MTLTextureTypeCube;
    for (int z = 0; z < (array ? rg[5] : 1); z++)
        [b copyFromTexture:tex sourceSlice:array ? rg[2] + z : 0 sourceLevel:level
              sourceOrigin:MTLOriginMake(rg[0], rg[1], array ? 0 : rg[2])
                sourceSize:MTLSizeMake(rg[3], rg[4], array ? 1 : rg[5]) toBuffer:g_guest_buffer
         destinationOffset:dst - HEAP_BASE + (uint64_t)z * img destinationBytesPerRow:row destinationBytesPerImage:img];
    [b endEncoding];
    renderer_flush();  // the CPU may read the result right after the fence
}

static void copy_texture(const TexRefRec *src, const TexRefRec *dst, uint64_t flags) {
    NvnTexture *st_ = (NvnTexture *)(uintptr_t)src->tex, *dt = (NvnTexture *)(uintptr_t)dst->tex;
    if (!st_ || !dt) return;
    snap_reason = "tex2tex"; snapshots_invalidate(dt);
    if (renderer_format_is_depth(dt->format)) g_depth_write_seq++;
    end_pass();
    id<MTLTexture> s = sampled_texture(st_, &src->view, src->has_view, TEXTYPE_2D);
    renderer_mark_gpu_owned(dt);
    id<MTLTexture> d = view_texture(dt, &dst->view, dst->has_view, true, nil);
    // a full copy into a swapchain image: the source is the frame's final framebuffer (UI is drawn there)
    extern void renderer_texture_mark_presented(NvnTexture *t);
    if (renderer_texture_presented(dt) && st_->width == dt->width && st_->height == dt->height)
        renderer_texture_mark_presented(st_);
    extern bool renderer_texture_first_write(NvnTexture *t);
    renderer_texture_first_write(dt);  // a copy fills the image: no clear afterwards this frame
    extern bool renderer_texture_level_fresh(NvnTexture *t);
    renderer_texture_level_fresh(dt);  // nor a level-change clear
    const int32_t *sr = src->region, *dr = dst->region;
    if (g_debug_frame) {
        static int log_copy = -1;
        if (log_copy < 0) log_copy = getenv("LARECOMP_LOG_COPYTEX") != NULL || g_debug_frame;
        static int nl;
        uint64_t total = tegra_total_size(&st_->layout), nz = 0;
        if (log_copy) {
            for (uint64_t k = 0; k < total && st_->addr; k++) nz += ((const uint8_t *)(uintptr_t)st_->addr)[k] != 0;
            if (nl < 40) LOG("[copytex] src addr %llx size %llu nonzero %llu tflags %#x stride %u bh %u\n", st_->addr, total, nz, st_->flags, st_->stride, st_->layout.block_height_log2);
        }
        if (log_copy && nl++ < 40) LOG("[copytex] %ux%u f%#x (%d,%d %dx%d) -> %ux%u f%#x (%d,%d %dx%d) flags %llx src_gpu %d\n", st_->width, st_->height, st_->format,
            sr[0], sr[1], sr[3], sr[4], dt->width, dt->height, dt->format, dr[0], dr[1], dr[3], dr[4], flags, renderer_is_gpu_owned(st_));
    }
    // regions are in guest texels; scaled allocations (output resolution) need physical texels
    float ssx, ssy, dsx, dsy;
    renderer_texture_scale(st_, &ssx, &ssy);
    renderer_texture_scale(dt, &dsx, &dsy);
    int sx0 = (int)lroundf(sr[0] * ssx), sy0 = (int)lroundf(sr[1] * ssy);
    int dx0 = (int)lroundf(dr[0] * dsx), dy0 = (int)lroundf(dr[1] * dsy);
    int sw = sr[3] ? (int)lroundf(sr[3] * ssx) : (int)s.width, sh = sr[4] ? (int)lroundf(sr[4] * ssy) : (int)s.height;
    int dw = dr[3] ? (int)lroundf(dr[3] * dsx) : (int)d.width, dh = dr[4] ? (int)lroundf(dr[4] * dsy) : (int)d.height;
    static int no_depth_scale = -1;
    if (no_depth_scale < 0) no_depth_scale = getenv("LARECOMP_NO_DEPTH_SCALE") != NULL;
    if (!no_depth_scale && renderer_format_is_depth(dt->format) && (sw != dw || sh != dh) && s.sampleCount == 1 && dt->format != 0x31) {
        // scaled depth copy (the game builds its depth pyramid this way): draw, writing fragment depth
        MTLRenderPassDescriptor *drp = [MTLRenderPassDescriptor renderPassDescriptor];
        drp.depthAttachment.texture = d;
        drp.depthAttachment.loadAction = MTLLoadActionLoad;
        drp.depthAttachment.storeAction = MTLStoreActionStore;
        if (renderer_format_has_stencil(dt->format)) {
            drp.stencilAttachment.texture = d;
            drp.stencilAttachment.loadAction = MTLLoadActionLoad;
            drp.stencilAttachment.storeAction = MTLStoreActionStore;
        }
        id<MTLRenderCommandEncoder> e = [cb() renderCommandEncoderWithDescriptor:drp];
        NSString *key = [NSString stringWithFormat:@"copydepth %lu", (unsigned long)d.pixelFormat];
        id<MTLRenderPipelineState> pipe = cache[key];
        if (!pipe) {
            static id<MTLLibrary> dlib;
            NSError *derr = nil;
            if (!dlib) dlib = TIMED_COMPILE([dev newLibraryWithSource:@(copy_src) options:nil error:&derr]);
            if (!dlib) LOG("[copy] depth copy library: %s\n", derr.localizedDescription.UTF8String);
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [dlib newFunctionWithName:@"vs"];
            pd.fragmentFunction = [dlib newFunctionWithName:@"fs_depth"];
            pd.depthAttachmentPixelFormat = d.pixelFormat;
            if (renderer_format_has_stencil(dt->format)) pd.stencilAttachmentPixelFormat = d.pixelFormat;
            NSError *perr = nil;
            pipe = TIMED_COMPILE([dev newRenderPipelineStateWithDescriptor:pd error:&perr]);
            if (!pipe) { LOG("[copy] depth copy pipeline: %s\n", perr.localizedDescription.UTF8String); return; }
            cache[key] = pipe;
        }
        static id<MTLDepthStencilState> always;
        if (!always) {
            MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
            dd.depthCompareFunction = MTLCompareFunctionAlways;
            dd.depthWriteEnabled = YES;
            always = [dev newDepthStencilStateWithDescriptor:dd];
        }
        static id<MTLSamplerState> dnear;
        if (!dnear) dnear = [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        id<MTLTexture> sdepth = s;
        if (s.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 || s.pixelFormat == MTLPixelFormatDepth24Unorm_Stencil8)
            sdepth = [s newTextureViewWithPixelFormat:s.pixelFormat];
        float r[4] = {(float)sx0 / s.width, (float)sy0 / s.height, (float)sw / s.width, (float)sh / s.height};
        [e setRenderPipelineState:pipe];
        [e setDepthStencilState:always];
        [e setViewport:(MTLViewport){dx0, dy0, dw, dh, 0, 1}];
        [e setVertexBytes:r length:16 atIndex:0];
        [e setFragmentTexture:sdepth atIndex:0];
        [e setFragmentSamplerState:dnear atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
        stat_passes++;
        static int dbgc = -1;
        if (dbgc < 0) dbgc = getenv("LARECOMP_DEBUG_DEPTHCOPY") != NULL;
        if (dbgc) {
            static int nlog;
            if (nlog++ < 6) {
                id<MTLBuffer> rb = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
                id<MTLBlitCommandEncoder> bb = [cb() blitCommandEncoder];
                MTLBlitOption opt = (s.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone;
                [bb copyFromTexture:s sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(s.width / 2, s.height / 2, 0)
                         sourceSize:MTLSizeMake(1, 1, 1) toBuffer:rb destinationOffset:0 destinationBytesPerRow:4 destinationBytesPerImage:4 options:opt];
                opt = (d.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone;
                [bb copyFromTexture:d sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(d.width / 2, d.height / 2, 0)
                         sourceSize:MTLSizeMake(1, 1, 1) toBuffer:rb destinationOffset:16 destinationBytesPerRow:4 destinationBytesPerImage:4 options:opt];
                [bb endEncoding];
                renderer_flush();
                const float *f = rb.contents;
                LOG("[copy] depth %lux%lu fmt %lu -> %lux%lu fmt %lu: centre src %g dst %g\n", (unsigned long)s.width, (unsigned long)s.height,
                    (unsigned long)s.pixelFormat, (unsigned long)d.width, (unsigned long)d.height, (unsigned long)d.pixelFormat, f[0], f[4]);
            }
        }
        return;
    }
    if (renderer_format_is_depth(dt->format) || (s.pixelFormat == d.pixelFormat && sw == dw && sh == dh && s.sampleCount == d.sampleCount)) {
        id<MTLBlitCommandEncoder> b = [cb() blitCommandEncoder];
        [b copyFromTexture:s sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(sx0, sy0, 0)
                sourceSize:MTLSizeMake(MIN(sw, dw), MIN(sh, dh), 1) toTexture:d destinationSlice:0 destinationLevel:0
         destinationOrigin:MTLOriginMake(dx0, dy0, 0)];
        [b endEncoding];
        return;
    }
    draw_copy(s, sx0, sy0, sw, sh, d, dx0, dy0, dw, dh, flags & 1);
}

// ------------------------------------------------------------------ executor
// Peek upcoming SET_RENDER_TARGETS that share depth D: if a wider color set appears before a depth clear /
// barrier / different depth, prefer it now so G-buf (often 5) and Equal (6, same textures) share one encoder.
// True if every colors[0..ncolor) appears in wide[0..wn) (multiset by pointer).
static bool rt_tex_subset(NvnTexture *const *colors, int ncolor, const uint64_t *wide, int wn) {
    uint8_t used = 0;
    for (int i = 0; i < ncolor; i++) {
        if (!colors[i]) continue;
        bool found = false;
        for (int j = 0; j < wn; j++) {
            if ((used & (1u << j)) || (NvnTexture *)(uintptr_t)wide[j] != colors[i]) continue;
            used |= (uint8_t)(1u << j);
            found = true;
            break;
        }
        if (!found) return false;
    }
    return true;
}

// Map guest colors[0..ng) onto live/wide slots[0..nslot); -1 on failure.
static bool rt_build_remap(NvnTexture *const *guest, int ng, NvnTexture *const *slots, int nslot, uint8_t out[8]) {
    uint8_t used = 0;
    for (int i = 0; i < 8; i++) out[i] = (uint8_t)i;
    for (int i = 0; i < ng; i++) {
        if (!guest[i]) { out[i] = 0xFF; continue; }
        int found = -1;
        for (int j = 0; j < nslot; j++) {
            if ((used & (1u << j)) || slots[j] != guest[i]) continue;
            found = j;
            used |= (uint8_t)(1u << j);
            break;
        }
        if (found < 0) return false;
        out[i] = (uint8_t)found;
    }
    for (int i = ng; i < 8; i++) out[i] = 0xFF;
    return true;
}

static int peek_wider_rt(uint64_t p, NvnTexture *depth, int ncolor, NvnTexture *colors[8],
                         const NvnTextureView **views_out, const uint8_t **has_view_out) {
    if (!depth || depth->format != 0x34) return ncolor;
    static int off = -1;
    if (off < 0) off = getenv("LARECOMP_NO_ENC_COALESCE") != NULL;
    if (off) return ncolor;
    int best_n = ncolor;
    const void *best_extra = NULL;
    for (int guard = 0; guard < 4000; guard++) {
        CmdRec *r = (CmdRec *)(uintptr_t)p;
        if (!r || r->op == CMD_END) break;
        if (r->op == CMD_JUMP) { p = r->x[0]; continue; }
        if (r->op == CMD_CALL) break;
        if ((r->op == CMD_BARRIER && r->x[0]) || r->op == CMD_CLEAR_DEPTH_STENCIL || r->op == CMD_DISPATCH) break;
        if (r->op == CMD_COPY_BUFFER_TO_TEXTURE || r->op == CMD_COPY_TEXTURE_TO_TEXTURE ||
            r->op == CMD_COPY_TEXTURE_TO_BUFFER || r->op == CMD_COPY_BUFFER_TO_BUFFER) break;
        if (r->op == CMD_SET_RENDER_TARGETS) {
            const struct { uint64_t tex[8]; NvnTextureView views[8]; uint8_t has_view[8]; uint64_t depth;
                           NvnTextureView dview; uint8_t has_dview; } *rt = r->extra;
            NvnTexture *nd = (NvnTexture *)(uintptr_t)rt->depth;
            if (nd != depth) break;
            int n = (int)r->x[0];
            // Cap at 6: Equal/G-buf bank. Avoid 1->8 grabs of unrelated MRT layouts.
            if (n > best_n && n <= 6 && ncolor >= 1 && rt_tex_subset(colors, ncolor, rt->tex, n)) {
                // Prefer jumping to a full 6-slot bank; ignore tiny widen steps when a 6 exists later.
                best_n = n;
                best_extra = r->extra;
            }
        }
        if (r->size < sizeof(CmdRec)) break;
        p += r->size;
    }
    if (best_n > ncolor && best_extra) {
        const struct { uint64_t tex[8]; NvnTextureView views[8]; uint8_t has_view[8]; uint64_t depth;
                       NvnTextureView dview; uint8_t has_dview; } *rt = best_extra;
        for (int i = 0; i < best_n; i++) colors[i] = (NvnTexture *)(uintptr_t)rt->tex[i];
        if (views_out) *views_out = rt->views;
        if (has_view_out) *has_view_out = rt->has_view;
        static int log_enc = -1;
        if (log_enc < 0) log_enc = getenv("LARECOMP_LOG_ENC") != NULL;
        static int nexp;
        if (log_enc && nexp < 16) {
            nexp++;
            LOG("[enc-expand] 0x34 %ux%u colors %d -> %d (tex-subset look-ahead)\n",
                depth->width, depth->height, ncolor, best_n);
        }
        return best_n;
    }
    return ncolor;
}

static void exec_list(uint64_t handle, int depth) {
    uint64_t p = handle;
    for (int guard = 0; guard < 10000000; guard++) {
        CmdRec *r = (CmdRec *)(uintptr_t)p;
        void *x = r->extra;
        if (r->op < CMD_COUNT) op_counts[r->op]++;
        switch (r->op) {
        case CMD_END: return;
        case CMD_JUMP: p = r->x[0]; continue;
        case CMD_CALL: {
            const uint64_t *h = x;
            for (uint64_t i = 0; i < r->x[0] && depth < 8; i++) exec_list(h[i], depth + 1);
            break;
        }
        case CMD_BIND_PROGRAM: st.program = (NvnProgram *)(uintptr_t)r->x[0]; break;
        case CMD_BIND_BLEND: { uint8_t *b = x; memcpy(st.blend[b[0] & 7], b, 8); break; }
        case CMD_BIND_CHANNEL_MASK: memcpy(&st.channel_mask, x, 4); break;
        case CMD_BIND_COLOR: memcpy(st.color_state, x, 4); break;
        case CMD_BIND_DEPTH_STENCIL: memcpy(st.ds, x, 8); break;
        case CMD_BIND_MULTISAMPLE: memcpy(st.ms, x, 0x18); break;
        case CMD_BIND_POLYGON: memcpy(st.poly, x, 4); break;
        case CMD_BIND_VERTEX_ATTRIB:
            st.nattrib = (int)r->x[0] > 16 ? 16 : (int)r->x[0];
            memcpy(st.attrib, x, st.nattrib * 4);
            break;
        case CMD_BIND_VERTEX_STREAM:
            st.nstream = (int)r->x[0] > 16 ? 16 : (int)r->x[0];
            memcpy(st.stream, x, st.nstream * 8);
            break;
        case CMD_BIND_VERTEX_BUFFERS:
            for (uint64_t i = 0; i < r->x[1] && r->x[0] + i < 16; i++) memcpy(&st.vbuf[r->x[0] + i], (uint8_t *)x + i * 16, 16);
            break;
        case CMD_BIND_UNIFORM_BUFFERS:
            for (uint64_t i = 0; i < r->x[2] && r->x[1] + i < 18 && r->x[0] < 6; i++)
                memcpy(&st.ubuf[r->x[0]][r->x[1] + i], (uint8_t *)x + i * 16, 16);
            break;
        case CMD_BIND_STORAGE_BUFFERS:
            for (uint64_t i = 0; i < r->x[2] && r->x[1] + i < 16 && r->x[0] < 6; i++)
                memcpy(&st.sbuf[r->x[0]][r->x[1] + i], (uint8_t *)x + i * 16, 16);
            break;
        case CMD_BIND_TEXTURES:
            for (uint64_t i = 0; i < r->x[2] && r->x[1] + i < 32 && r->x[0] < 6; i++)
                memcpy(&st.tex[r->x[0]][r->x[1] + i], (uint8_t *)x + i * 8, 8);
            break;
        case CMD_BIND_TEXTURES_DEFERRED:  // (stage, first, count, handles): the handles as they are when the list runs
            if (r->x[3] >= GUEST_LO && r->x[3] + r->x[2] * 8 <= GUEST_HI)
                for (uint64_t i = 0; i < r->x[2] && r->x[1] + i < 32 && r->x[0] < 6; i++)
                    memcpy(&st.tex[r->x[0]][r->x[1] + i], (const uint8_t *)(uintptr_t)r->x[3] + i * 8, 8);
            break;
        case CMD_SET_DEPTH_CLAMP:
            st.depth_clamp = r->x[0] != 0;
            break;
        case CMD_BARRIER:
            // nvnCommandBufferBeginRecording places a dummy CMD_BARRIER with r->x[0] == 0 as the list-start
            // sentinel (cmdbuf.c:208); do not break the active pass or flush feedback snapshots on it.
            if (!r->x[0]) break;
            snapshots_flush_fb_dirty("barrier");
            // Only defer end_pass() when the immediately preceding draw in this pass was an in-tile
            // fb-fetch draw (e.g. consecutive G-buffer decals). All other passes (water, lighting,
            // terrain-to-decal transition, etc.) end the pass immediately.
            {
                static int bar_end = -1;
                if (bar_end < 0) bar_end = getenv("LARECOMP_BARRIER_END_PASS") != NULL;
                if (!bar_end && enc && !st.rt_dirty && g_last_draw_fb_fetch &&
                    !g_pend_col_clear && !g_pend_depth_clear && !g_pend_stencil_clear) {
                    g_barrier_in_pass = true;
                } else {
                    end_pass();
                }
            }
            break;
        case CMD_SET_LINE_WIDTH:
        case CMD_SET_POINT_SIZE: {
            static int lg = -1;
            if (lg < 0) lg = getenv("LARECOMP_LOG_LINES") != NULL;
            if (lg && r->op == CMD_SET_LINE_WIDTH) LOG("[lines] %.3f\n", r->f[0]);
            break;
        }
        case CMD_BIND_IMAGES:
            for (uint64_t i = 0; i < r->x[2] && r->x[1] + i < 8 && r->x[0] < 6; i++)
                memcpy(&st.img[r->x[0]][r->x[1] + i], (uint8_t *)x + i * 8, 8);
            break;
        case CMD_SET_TEXTURE_POOL: st.tpool = (NvnDescPool *)(uintptr_t)r->x[0]; break;
        case CMD_SET_SAMPLER_POOL: st.spool = (NvnDescPool *)(uintptr_t)r->x[0]; break;
        case CMD_SET_RENDER_TARGETS: {
            if (g_barrier_in_pass) end_pass();
            if (g_pend_col_clear || g_pend_depth_clear || g_pend_stencil_clear) {
                begin_pass();
                end_pass();
            }
            {
                const uint64_t *tx = x;
                for (int i = 0; i < (int)r->x[0] && i < 8; i++) {
                    NvnTexture *t = (NvnTexture *)(uintptr_t)tx[i];
                    static int nlog;
                    if (t && (t->flags & 2) && nlog++ < 5) LOG("[metal] video texture %p used as render target\n", t);
                }
            }
            const struct { uint64_t tex[8]; NvnTextureView views[8]; uint8_t has_view[8]; uint64_t depth;
                           NvnTextureView dview; uint8_t has_dview; } *rt = x;
            int ncolor = (int)r->x[0];
            NvnTexture *ndepth = (NvnTexture *)(uintptr_t)rt->depth;
            NvnTexture *guest_cols[8] = {0};
            extern void renderer_promote_rt_scale(NvnTexture *t);
            for (int i = 0; i < ncolor && i < 8; i++) {
                guest_cols[i] = (NvnTexture *)(uintptr_t)rt->tex[i];
                renderer_promote_rt_scale(guest_cols[i]);
            }
            renderer_promote_rt_scale(ndepth);
            // Live encoder same depth 0x34: keep tile if guest colors are a (possibly reordered) subset.
            if (enc && !st.rt_dirty && !g_barrier_in_pass && ndepth && ndepth == st.rt.depth && ndepth->format == 0x34 && ncolor <= st.rt.ncolor) {
                uint8_t remap[8];
                bool prefix = ncolor <= st.rt.ncolor;
                for (int i = 0; prefix && i < ncolor; i++) prefix = st.rt.color[i] == guest_cols[i];
                if (prefix || rt_build_remap(guest_cols, ncolor, st.rt.color, st.rt.ncolor, remap)) {
                    if (prefix) rt_remap_identity();
                    else {
                        memcpy(g_rt_remap, remap, sizeof g_rt_remap);
                        static int log_enc_k = -1;
                        if (log_enc_k < 0) log_enc_k = getenv("LARECOMP_LOG_ENC") != NULL;
                        static int nremap;
                        if (log_enc_k && nremap < 16) {
                            nremap++;
                            LOG("[enc-keep] remap RT %d/%d depth %ux%u 0x34 (tile kept)", ncolor, st.rt.ncolor, ndepth->width, ndepth->height);
                            for (int i = 0; i < ncolor && i < 6; i++) LOG(" g%d->m%u", i, g_rt_remap[i]);
                            LOG("\n");
                        }
                    }
                    for (int i = 0; i < ncolor; i++) {
                        // Views follow metal slots when prefix; on remap keep metal views already set.
                        if (prefix) {
                            st.rt.cview[i] = rt->views[i];
                            st.rt.has_cview[i] = rt->has_view[i];
                        }
                    }
                    st.rt.dview = rt->dview;
                    st.rt.has_dview = rt->has_dview;
                    static int log_enc_s = -1;
                    if (log_enc_s < 0) log_enc_s = getenv("LARECOMP_LOG_ENC") != NULL;
                    static int nkeep;
                    if (log_enc_s && prefix && nkeep < 12)
                        { nkeep++; LOG("[enc-keep] subset RT %d/%d color depth %ux%u 0x34 (tile kept)\n", ncolor, st.rt.ncolor, ndepth->width, ndepth->height); }
                    break;
                }
            }
            // Cross-bank / non-subset: must Store/Load; flush deferred feedback dirty flags on real RT transitions.
            snapshots_flush_fb_dirty("rt-change");
            // Peek may still expand guest set to a wider Equal layout.
            static int log_enc_sp = -1;
            if (log_enc_sp < 0) log_enc_sp = getenv("LARECOMP_LOG_ENC") != NULL;
            static int nsplit;
            if (nsplit < 24 && enc && g_enc_depth && ndepth == g_enc_depth && ndepth && ndepth->format == 0x34) {
                nsplit++;
                if (log_enc_sp) {
                LOG("[enc-split] same depth 0x34 %ux%u colors %d -> %d wrote=%d; Store/Load",
                    ndepth->width, ndepth->height, st.rt.ncolor, ncolor, g_enc_depth_wrote ? 1 : 0);
                if (ncolor > 0 && nsplit <= 10) {
                    for (int i = 0; i < ncolor && i < 4; i++)
                        LOG(" [%d]%llx->%llx", i,
                            st.rt.color[i] ? (unsigned long long)st.rt.color[i]->addr : 0ull,
                            guest_cols[i] ? (unsigned long long)guest_cols[i]->addr : 0ull);
                }
                LOG("\n");
                }
                // After 6→1 the 1-color dest may carry fog/lighting into later composite — track it.
                if (ncolor == 1 && guest_cols[0] && ndepth->width >= 1280) {
                    NvnTexture *dst = guest_cols[0];
                    for (int k = 0; k < 8; k++) {
                        if (g_light_wrt[k] == dst) break;
                        if (!g_light_wrt[k]) {
                            g_light_wrt[k] = dst;
                            if (log_enc_sp)
                            LOG("[enc-split] track 1-color dest %ux%u f%#x addr=%llx\n",
                                dst->width, dst->height, dst->format, (unsigned long long)dst->addr);
                            break;
                        }
                    }
                }
            }
            NvnTexture *cols[8] = {0};
            for (int i = 0; i < ncolor && i < 8; i++) cols[i] = guest_cols[i];
            const NvnTextureView *peek_views = rt->views;
            const uint8_t *peek_has = rt->has_view;
            int wide = peek_wider_rt(p + r->size, ndepth, ncolor, cols, &peek_views, &peek_has);
            memset(&st.rt, 0, sizeof st.rt);
            st.rt.ncolor = wide;
            for (int i = 0; i < st.rt.ncolor; i++) {
                st.rt.color[i] = cols[i];
                st.rt.cview[i] = peek_views[i];
                st.rt.has_cview[i] = peek_has[i];
            }
            st.rt.depth = ndepth;
            st.rt.dview = rt->dview;
            st.rt.has_dview = rt->has_dview;
            // If look-ahead expanded past guest ncolor, remap guest slots onto the wider metal layout.
            if (wide > ncolor) {
                uint8_t remap[8];
                if (rt_build_remap(guest_cols, ncolor, cols, wide, remap)) memcpy(g_rt_remap, remap, sizeof g_rt_remap);
                else rt_remap_identity();
            } else {
                rt_remap_identity();
            }
            st.rt_dirty = true;
            break;
        }
        case CMD_SET_VIEWPORTS:
            for (uint64_t i = 0; i < r->x[1] && r->x[0] + i < 16; i++) memcpy(st.viewport[r->x[0] + i], (uint8_t *)x + i * 16, 16);
            break;
        case CMD_SET_SCISSORS:
            for (uint64_t i = 0; i < r->x[1] && r->x[0] + i < 16; i++) memcpy(st.scissor[r->x[0] + i], (uint8_t *)x + i * 16, 16);
            break;
        case CMD_SET_DEPTH_RANGES:
            for (uint64_t i = 0; i < r->x[1] && r->x[0] + i < 16; i++) memcpy(st.depth_range[r->x[0] + i], (uint8_t *)x + i * 8, 8);
            break;
        case CMD_SET_BLEND_COLOR: memcpy(st.blend_color, x, 16); break;
        case CMD_SET_STENCIL: {
            int face = (int)r->x[0];
            for (int f = 0; f < 2; f++) {
                if (!(face & (1 << f))) continue;
                if (r->x[6] == 0) st.stencil_ref[f] = (uint32_t)r->x[1];
                else if (r->x[6] == 1) st.stencil_mask[f] = (uint32_t)r->x[1];
                else st.stencil_vmask[f] = (uint32_t)r->x[1];
            }
            break;
        }
        case CMD_SET_POLYGON_OFFSET: memcpy(st.poly_offset, r->f, sizeof st.poly_offset); break;
        case CMD_SET_PRIMITIVE_RESTART: st.prim_restart = r->x[0] != 0; st.restart_index = (uint32_t)r->x[1]; break;
        case CMD_SET_COPY_STRIDES: st.copy_row_stride = r->x[0]; st.copy_image_stride = r->x[1]; break;
        case CMD_CLEAR_COLOR: {
            if (g_barrier_in_pass) end_pass();
            int index = (int)r->x[0];
            static int log_clears = -1;  // LARECOMP_LOG_CLEARS: every colour clear (frame, target size, mask, scissor)
            if (log_clears < 0) log_clears = getenv("LARECOMP_LOG_CLEARS") != NULL;
            if (index < st.rt.ncolor && st.rt.color[index]) {
                NvnTexture *ct = st.rt.color[index];
                snap_reason = "clear-color"; snapshots_invalidate(ct);
                // Cleared → drop from write-dump notes (avoid dumping post-clear empties).
                for (int k = 0; k < 8; k++) if (g_light_wrt[k] == ct) g_light_wrt[k] = NULL;
                const float *cv = (const float *)x;
                if (log_clears)
                    LOG("[cclear] frame %llu idx %d %ux%u f%#x mask %#x col %g %g %g %g scissor %d,%d %dx%d\n",
                        (unsigned long long)renderer_present_count(), index, ct->width, ct->height, ct->format, (uint32_t)r->x[2],
                        cv[0], cv[1], cv[2], cv[3], st.scissor[0][0], st.scissor[0][1], st.scissor[0][2], st.scissor[0][3]);
                static int no_lc = -1;
                if (no_lc < 0) no_lc = getenv("LARECOMP_NO_LOAD_CLEAR") != NULL;
                int mi = (index >= 0 && index < 8) ? g_rt_remap[index] : -1;
                bool whole_sc = st.scissor[0][0] <= 0 && st.scissor[0][1] <= 0 &&
                                st.scissor[0][2] >= (int32_t)ct->width && st.scissor[0][3] >= (int32_t)ct->height;
                if (!no_lc && (!enc || st.rt_dirty) && (int)r->x[5] == 0 && !rt_kind(ct->format) && ((uint32_t)r->x[2] & 0xF) == 0xF &&
                    whole_sc && mi >= 0 && mi < 8 && !bc_shadow_pf(ct, st.rt.has_cview[mi] ? &st.rt.cview[mi] : NULL)) {
                    if (enc) end_pass();
                    g_pend_col_clear |= (uint8_t)(1u << mi);
                    g_pend_col_val[mi] = MTLClearColorMake(cv[0], cv[1], cv[2], cv[3]);
                } else {
                    clear(index, (int)r->x[5], x, (uint32_t)r->x[2], false, 0, false, 0, 0);
                }
            } else if (log_clears) LOG("[cclear] frame %llu idx %d: no target bound (ncolor %d)\n", (unsigned long long)renderer_present_count(), index, st.rt.ncolor);
            break;
        }
        case CMD_CLEAR_TEXTURE: {
            // ClearTexture(cmd, texture, view, region, color, mask) (runtime/nvn/cmdbuf.c clear_texture). Was never
            // executed: the game clears its text-box textures this way before drawing a new message, so the old
            // text stayed behind the new one (user 2026-10-08: "Load this file?" over "Please select a file.").
            // Done as a render-target clear: bind the texture alone, scissor = region, clear(), restore.
            const struct { uint64_t tex; NvnTextureView view; uint8_t has_view; int32_t region[6]; float color[4]; } *ct = x;
            NvnTexture *t = (NvnTexture *)(uintptr_t)ct->tex;
            if (!t) break;
            snap_reason = "clear-texture"; snapshots_invalidate(t);
            if (renderer_format_is_depth(t->format)) g_depth_write_seq++;
            RtState saved = st.rt;
            int32_t sc[4];
            memcpy(sc, st.scissor[0], sizeof sc);
            end_pass();
            memset(&st.rt, 0, sizeof st.rt);
            st.rt.ncolor = 1;
            st.rt.color[0] = t;
            if (ct->has_view) { st.rt.cview[0] = ct->view; st.rt.has_cview[0] = 1; }
            st.rt_dirty = true;
            const int32_t *rg = ct->region;
            if (rg[3] > 0 && rg[4] > 0) { st.scissor[0][0] = rg[0]; st.scissor[0][1] = rg[1]; st.scissor[0][2] = rg[3]; st.scissor[0][3] = rg[4]; }
            else { st.scissor[0][0] = st.scissor[0][1] = 0; st.scissor[0][2] = st.scissor[0][3] = 16384; }
            static int nlog;
            if (nlog++ < 8 || g_debug_frame)
                LOG("[cleartex] %ux%u f%#x region %d,%d %dx%d color %g %g %g %g mask %#llx kind %llu\n", t->width, t->height, t->format,
                    rg[0], rg[1], rg[3], rg[4], ct->color[0], ct->color[1], ct->color[2], ct->color[3], r->x[4], r->x[6]);
            clear(0, (int)r->x[6], ct->color, (uint32_t)r->x[4] ? (uint32_t)r->x[4] : 0xF, false, 0, false, 0, 0);
            end_pass();
            st.rt = saved;
            memcpy(st.scissor[0], sc, sizeof sc);
            st.rt_dirty = true;
            break;
        }
        case CMD_CLEAR_DEPTH_STENCIL:
            if (g_barrier_in_pass) end_pass();
            if (st.rt.depth) {
                snap_reason = "clear-depth"; snapshots_invalidate(st.rt.depth);
                {
                    static int log_dclears = -1;
                    if (log_dclears < 0) log_dclears = getenv("LARECOMP_LOG_CLEARS") != NULL;
                    if (log_dclears)
                        LOG("[dclear] %ux%u f0x%x depth=%g mask=%llu\n", st.rt.depth->width, st.rt.depth->height,
                            st.rt.depth->format, r->f[0], r->x[0]);
                }
                bool has_stencil = renderer_format_has_stencil(st.rt.depth->format);
                bool do_d = r->x[0] != 0;
                bool do_s = has_stencil && r->x[2] != 0;
                static int no_lc_d = -1;
                if (no_lc_d < 0) no_lc_d = getenv("LARECOMP_NO_LOAD_CLEAR") != NULL;
                bool whole_sc = st.scissor[0][0] <= 0 && st.scissor[0][1] <= 0 &&
                                st.scissor[0][2] >= (int32_t)st.rt.depth->width && st.scissor[0][3] >= (int32_t)st.rt.depth->height;
                if (!no_lc_d && (!enc || st.rt_dirty) && whole_sc && (!do_s || (r->x[2] & 0xFF) == 0xFF)) {
                    if (enc) end_pass();
                    if (do_d) {
                        if (st.rt.depth->format == 0x34) g_scene_depth_stored = false;
                        g_depth_write_seq++;
                        g_pend_depth_clear = true;
                        g_pend_depth_val = (double)r->f[0];
                    }
                    if (do_s) {
                        g_pend_stencil_clear = true;
                        g_pend_stencil_val = (uint32_t)r->x[1];
                    }
                } else {
                    clear(-1, 0, NULL, 0, do_d, r->f[0], do_s, (uint32_t)r->x[1], (uint32_t)r->x[2]);
                }
            }
            break;
        case CMD_DISPATCH:
            dispatch_compute((uint32_t)r->x[0], (uint32_t)r->x[1], (uint32_t)r->x[2]);
            gcopy_invalidate_all();
            if (st.program) {
                static uint64_t seen[16];
                static int nseen;
                uint64_t cs = st.program->stages[5].code_addr;
                bool known = false;
                for (int i = 0; i < nseen; i++) known |= seen[i] == cs;
                if (!known && nseen < 16) {
                    seen[nseen++] = cs;
                    char path[64];
                    snprintf(path, sizeof path, "build/cs_%d.bin", nseen - 1);
                    FILE *f = fopen(path, "wb");  // (no build/ outside a source checkout: the app's data root)
                    if (f) fwrite((void *)(uintptr_t)cs, 1, 0x4000, f), fclose(f);
                    LOG("[dispatch] new compute program %d: cs %llx groups %llu %llu %llu images:", nseen - 1, cs, r->x[0], r->x[1], r->x[2]);
                    for (int i = 0; i < 8; i++) if (st.img[5][i]) LOG(" %d=%llx", i, st.img[5][i]);
                    LOG(" tex:");
                    for (int i = 0; i < 8; i++) if (st.tex[5][i]) LOG(" %d=%llx", i, st.tex[5][i]);
                    LOG(" ubuf:");
                    for (int i = 0; i < 8; i++) if (st.ubuf[5][i].addr) LOG(" %d=%llx/%llu", i, st.ubuf[5][i].addr, st.ubuf[5][i].size);
                    LOG(" ssbo:");
                    for (int i = 0; i < 8; i++) if (st.sbuf[5][i].addr) LOG(" %d=%llx/%llu", i, st.sbuf[5][i].addr, st.sbuf[5][i].size);
                    LOG("\n");
                }
            }
            if (g_debug_frame && st.program) {
                LOG("[dispatch] %llu %llu %llu prog %p cs %llx\n", r->x[0], r->x[1], r->x[2], st.program, st.program->stages[5].code_addr);
                FILE *f = fopen("build/cs_code.bin", "wb");
                if (f) fwrite((void *)(uintptr_t)st.program->stages[5].code_addr, 1, 0x4000, f), fclose(f);
                f = fopen("build/cs_ctrl.bin", "wb");
                if (f) fwrite(st.program->stages[5].control, 1, 0x900, f), fclose(f);
                LOG("[dispatch] images:");
                for (int i = 0; i < 8; i++) if (st.img[5][i]) LOG(" %d=%llx", i, st.img[5][i]);
                LOG(" tex:");
                for (int i = 0; i < 8; i++) if (st.tex[5][i]) LOG(" %d=%llx", i, st.tex[5][i]);
                LOG(" ubuf:");
                for (int i = 0; i < 8; i++) if (st.ubuf[5][i].addr) LOG(" %d=%llx/%llu", i, st.ubuf[5][i].addr, st.ubuf[5][i].size);
                LOG("\n");
            }
            break;
        case CMD_DRAW_ARRAYS: draw(r, false); break;
        case CMD_DRAW_ELEMENTS: draw(r, true); break;
        case CMD_UPDATE_UNIFORM_BUFFER:
            // (buffer, size, offset, dataSize, data): apply the update in command order
            memcpy((void *)(uintptr_t)(r->x[0] + r->x[2]), x, r->x[3]);
            gcopy_invalidate_all();
            break;
        case CMD_FENCE_SYNC: {
            // The CPU may read GPU-written memory (compute results) once the fence is signaled.
            static int fence_flush = -1;
            if (fence_flush < 0) fence_flush = getenv("LARECOMP_FENCE_FLUSH") ? 1 : 0;
            if (fence_flush) renderer_flush();
            extern void nvn_sync_set_seq(uint64_t guest, uint64_t seq);
            if (r->x[1]) nvn_sync_set_seq(r->x[1], renderer_fence_seq());
            break;
        }
        case CMD_REPORT_COUNTER: {
            uint64_t *out = (uint64_t *)(uintptr_t)r->x[1];
            static uint32_t seen;
            uint32_t type = (uint32_t)r->x[0];
            if (type < 32 && !(seen & (1u << type))) { seen |= 1u << type; LOG("[nvn] ReportCounter type %u\n", type); }
            // (Switch GPU ticks, 614.4 MHz: the game converts the difference to ns itself - see the Vulkan exec.c)
            if (out) { out[0] = 0; out[1] = (uint64_t)((unsigned __int128)plat_now_ns() * 384 / 625); }
            break;
        }
        case CMD_COPY_TEXTURE_TO_TEXTURE: {
            const TexRefRec *t = x;
            copy_texture(&t[0], &t[1], r->x[6]);
            break;
        }
        case CMD_DOWNSAMPLE: {
            const TexRefRec *t = x;
            copy_texture(&t[0], &t[1], 1);
            break;
        }
        case CMD_COPY_BUFFER_TO_TEXTURE: copy_buffer_to_texture(r->x[0], x); break;
        case CMD_COPY_TEXTURE_TO_BUFFER: copy_texture_to_buffer(x, r->x[3]); break;
        case CMD_COPY_BUFFER_TO_BUFFER:
            renderer_flush();
            memmove((void *)(uintptr_t)r->x[1], (void *)(uintptr_t)r->x[0], r->x[2]);
            gcopy_invalidate_all();
            break;
        default: break;
        }
        p += r->size;
    }
}

// In-place reboot (runtime/nvn/metal.m backend_reset; GPU idle, the game's textures already destroyed): drop
// everything keyed by guest addresses or guest-owned objects - programs (by code address), pipelines (by program),
// views, snapshots, bound state - so the next boot can't hit a stale entry. Metal's own shader cache stays warm.
// Low-memory notification (SDL_EVENT_LOW_MEMORY, iOS): the snapshot copies of sampled render targets are recreated on
// demand, so they are the first thing to give back. Live game textures are the game's: never dropped here.
void renderer_purge_caches(void) {
    uint64_t freed = 0;
    if (g_snap_copies) {
        for (NSValue *k in g_snap_copies) {
            id<MTLTexture> t = g_snap_copies[k];
            if (t) freed += t.allocatedSize;
            snapshot_views_forget(t);
        }
        [g_snap_copies removeAllObjects];
    }
    memset(snap_tex, 0, sizeof snap_tex);
    memset(snap_ok, 0, sizeof snap_ok);
    memset(snap_fb_dirty, 0, sizeof snap_fb_dirty);
    for (int i = 0; i < 4; i++) { feedback_copy[i] = nil; feedback_tex[i] = NULL; }
    nfeedback = 0;
    LOG("[metal] low memory: %.1f MB of render-target snapshots released\n", freed / 1048576.0);
}

void renderer_reset(void) {
    if (g_shader_q) dispatch_barrier_sync(g_shader_q, ^{});
    renderer_flush();
    bc_slots_reset();
    pthread_mutex_lock(&gone_lock);
    ngone = 0;
    pthread_mutex_unlock(&gone_lock);
    for (int i = 0; i < VIEW_TAB; i++) {
        if (view_tab[i].view) CFRelease(view_tab[i].view);
        view_tab[i].view = view_tab[i].base = NULL;
        view_tab[i].key = 0;
    }
    g_views_live = 0;
    memset(prog_tab, 0, sizeof prog_tab);
    memset(pipe_tab, 0, sizeof pipe_tab);
    [cache removeAllObjects];
    [g_cs_progs removeAllObjects];
    @synchronized(g_ready_pipes) { [g_ready_pipes removeAllObjects]; }
    g_boot_gen++;
    [g_snap_copies removeAllObjects];
    memset(snap_tex, 0, sizeof snap_tex);
    memset(snap_ok, 0, sizeof snap_ok);
    memset(snap_fb_dirty, 0, sizeof snap_fb_dirty);
    for (int i = 0; i < 4; i++) { feedback_tex[i] = NULL; feedback_copy[i] = nil; }
    nfeedback = 0;
    g_cur_fs_hash = 0;
    last_bias_enc = nil;
    pthread_mutex_lock(&cb_lock);
    last_cb = nil;
    for (int i = 0; i < CB_HIST; i++) cb_hist[i] = nil;  // (they retain the old guest heap buffer)
    pthread_mutex_unlock(&cb_lock);
    g_pass_written = 0;
    g_pend_col_clear = 0;
    g_pend_depth_clear = false;
    g_pend_stencil_clear = false;
    memset(ubo_inline, 0, sizeof ubo_inline);
    ubo_inline_count = 0; ubo_inline_min_blk = ~0ull; ubo_inline_max_blk = 0;
    st_defaults();
}

void backend_execute(uint64_t handle) {
    @autoreleasepool {
        gcopy_invalidate_all();
        exec_list(handle, 0);
        static int sync_submit = -1;
        if (sync_submit < 0) sync_submit = getenv("LARECOMP_SYNC_SUBMIT") ? 1 : 0;
        if (sync_submit) renderer_flush();  // old behaviour: finish the GPU work before returning
        else renderer_submit();  // the guest fences (nvnSyncWait) before reusing memory the GPU reads
    }
}
