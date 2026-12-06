// Render-backend neutral contract (docs/APPLE-PORT-PLAN.md 3.2).
//
// The NVN front end (nvn.h, objects.c, cmdbuf.c, tegra.c, maxwell/) and the HLE/UI layers talk to the GPU through
// these names only. runtime/nvn/vulkan/ implements them for Android (thin forwards over the vk_* functions);
// runtime/nvn/metal/ implements them for macOS and iOS. A backend-specific symbol must not be called from common
// code: put the neutral name here and forward it on each backend.
#pragma once
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---- lifecycle and execution (nvn.h declares the NVN-facing subset; these are the extra neutral entry points)
void backend_reset(void);
void backend_guest_memory_reset(void);
void backend_clear_window(void);
void backend_represent(void);

// ---- neutral queries shared by the menus, HLE and pacing
const char *gfx_gpu_name(void);
const char *gfx_gpu_desc(void);
bool gfx_rendering_active(void);
uint64_t gfx_scene_frame(void);          // the last presented frame that drew the 3D scene (0: none)
bool gfx_low_ram(void);                  // RAM saving (Android: vulkan/exec.c vk_low_ram; Apple: false)
bool gfx_low_ram_auto(long *total_mb);   // what Automatic picks on this device
int gfx_between_fps(void);               // 40/45 whichever the display shows evenly
double gfx_display_hz(void);
double gfx_frame_gpu_ms(void);
double gfx_frame_work_ms(void);
void gfx_pace_frame(void);
uint64_t gfx_compiles_total(void);
uint64_t gfx_skipped_total(void);
uint64_t gfx_skipped_building_total(void);
uint64_t gfx_last_gmem_store_seq(void);
uint64_t gfx_last_writeback_seq(void);
void gfx_ubo_inline_mark(uint64_t addr, uint64_t size);

// ---- asynchronous render queue (Android Vulkan today; Metal's rqueue.c in M1b)
bool gfx_async_on(void);
void gfx_async_drain(void);
void gfx_async_call(void (*fn)(void *), void *arg);
uint64_t gfx_async_fence(uint64_t guest_sync);
void gfx_async_wait_id(uint64_t id);
bool gfx_slot_async_default(void);

// ---- ImGui textures (launcher, menu, touch controls, ui_theme): RGBA8 pixels -> backend texture id
uint64_t gfx_imgui_texture_rgba(const void *rgba, int w, int h);

#ifdef __cplusplus
}
#endif
