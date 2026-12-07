// Render-backend neutral contract (runtime/nvn/backend.h) for the Metal backend, plus the few pieces the restored
// BOTW-native Metal executor does not provide yet (M1b-1). The synchronous backend has no render queue: the async
// gfx_* calls run on the caller's thread, as the Vulkan backend does with LARECOMP_VK_ASYNC=0.
#import <Metal/Metal.h>
#include <SDL3/SDL.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "../backend.h"
#include "../nvn.h"
#include "../renderer.h"

void *ui_metal_device(void);
SDL_Window *ui_window(void);
uint64_t renderer_present_count(void);
uint64_t renderer_fence_seq(void);
void renderer_wait_seq(uint64_t seq);
void renderer_get_scale(float *sx, float *sy);
void renderer_set_scale(float sx, float sy);

const char *gfx_gpu_name(void) {
    static char name[128];
    if (!name[0]) {
        id<MTLDevice> d = (__bridge id<MTLDevice>)ui_metal_device();
        snprintf(name, sizeof name, "%s", d && d.name ? d.name.UTF8String : "Metal");
    }
    return name;
}

const char *gfx_gpu_desc(void) {
    static char desc[192];
    if (!desc[0]) {
        id<MTLDevice> d = (__bridge id<MTLDevice>)ui_metal_device();
        snprintf(desc, sizeof desc, "%s - Metal", d && d.name ? d.name.UTF8String : "Apple GPU");
    }
    return desc;
}

bool gfx_rendering_active(void) { return false; }  // (the UI draws into the present pass on Apple)
uint64_t gfx_scene_frame(void) { return renderer_present_count(); }  // (M1b-2: track passes that read the scene)
bool gfx_low_ram(void) { return false; }
bool gfx_low_ram_auto(long *total_mb) { (void)total_mb; return false; }

int gfx_between_fps(void) { return gfx_display_hz() >= 100.0 ? 40 : 45; }
double gfx_display_hz(void) {
    SDL_Window *w = ui_window();
    if (!w) return 60.0;
    const SDL_DisplayMode *m = SDL_GetCurrentDisplayMode(SDL_GetDisplayForWindow(w));
    return m && m->refresh_rate > 0.0f ? (double)m->refresh_rate : 60.0;
}
static double g_smooth_gpu_ms = -1, g_smooth_work_ms = -1;
void metal_note_frame_timing(double gpu_ms, double dt_ms) {
    if (gpu_ms >= 0 && gpu_ms < 250.0)
        g_smooth_gpu_ms = g_smooth_gpu_ms < 0 ? gpu_ms : g_smooth_gpu_ms + (gpu_ms - g_smooth_gpu_ms) * 0.2;
    if (dt_ms > 0 && dt_ms < 100.0) {
        double w = (gpu_ms >= 0 && gpu_ms < 100.0 && gpu_ms > dt_ms) ? gpu_ms : dt_ms;
        g_smooth_work_ms = g_smooth_work_ms < 0 ? w : g_smooth_work_ms + (w - g_smooth_work_ms) * 0.2;
    }
}
double gfx_frame_gpu_ms(void) { return g_smooth_gpu_ms; }
double gfx_frame_work_ms(void) { return g_smooth_work_ms; }
void gfx_pace_frame(void) {}
uint64_t gfx_compiles_total(void) { return 0; }
uint64_t gfx_skipped_total(void) { return 0; }
uint64_t gfx_skipped_building_total(void) { return 0; }
uint64_t gfx_last_gmem_store_seq(void) { return 0; }
uint64_t gfx_last_writeback_seq(void) { return 0; }
extern void renderer_ubo_inline_mark(uint64_t addr, uint64_t size);
void gfx_ubo_inline_mark(uint64_t addr, uint64_t size) { renderer_ubo_inline_mark(addr, size); }

bool gfx_async_on(void) { return false; }
void gfx_async_drain(void) {}
void gfx_async_call(void (*fn)(void *), void *arg) { if (fn) fn(arg); }
uint64_t gfx_async_fence(uint64_t guest_sync) { (void)guest_sync; return renderer_fence_seq(); }
void gfx_async_wait_id(uint64_t id) { renderer_wait_seq(id); }
bool gfx_slot_async_default(void) { return false; }

uint64_t gfx_imgui_texture_rgba(const void *rgba, int w, int h) {
    if (!rgba || w <= 0 || h <= 0) return 0;
    id<MTLDevice> d = (__bridge id<MTLDevice>)ui_metal_device();
    if (!d) return 0;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:(NSUInteger)w
                                                                                 height:(NSUInteger)h
                                                                              mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [d newTextureWithDescriptor:td];
    if (!tex) return 0;
    [tex replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)w, (NSUInteger)h) mipmapLevel:0
             withBytes:rgba bytesPerRow:(NSUInteger)w * 4];
    return (uint64_t)(uintptr_t)(__bridge_retained void *)tex;
}

// The frame pacer's display phase: the synchronous backend has none (the present is paced by output_scale/framepace).
bool backend_vsync_offset(uint64_t t, uint64_t grid, int64_t *off, uint64_t *period) {
    (void)t; (void)grid; (void)off; (void)period;
    return false;
}
