// Render-backend neutral contract (runtime/nvn/backend.h) for the Vulkan backend: thin forwards over the vk_*
// functions, so common code (HLE, UI, pacing) never names a Vulkan symbol. Android keeps its existing behaviour.
#include "../../platform.h"
#if BOTW_BACKEND_VULKAN

#include "../backend.h"
#include "vk.h"

// (declared where they are defined; only this file needs the neutral forwards)
const char *vk_gpu_name(void), *vk_gpu_desc(void);
uint64_t vk_scene_frame(void), vk_compiles_total(void), vk_skipped_total(void), vk_skipped_building_total(void);
uint64_t vk_last_gmem_store_seq(void), vk_last_writeback_seq(void), vk_imgui_texture_rgba(const void *, int, int);
double vk_display_hz(void), vk_frame_gpu_ms(void), vk_frame_work_ms(void);
int vk_between_fps(void);
bool vk_low_ram(void), vk_low_ram_auto(long *), vk_async_on(void), vk_slot_async_default(void);
void vk_pace_frame(void), vk_ubo_inline_mark(uint64_t, uint64_t), vk_async_drain(void);
void vk_async_call(void (*)(void *), void *);
uint64_t vk_async_fence(uint64_t);
void vk_async_wait_id(uint64_t);

const char *gfx_gpu_name(void) { return vk_gpu_name(); }
const char *gfx_gpu_desc(void) { return vk_gpu_desc(); }
bool gfx_rendering_active(void) { return vk_rendering_active(); }
uint64_t gfx_scene_frame(void) { return vk_scene_frame(); }
bool gfx_low_ram(void) { return vk_low_ram(); }
bool gfx_low_ram_auto(long *total_mb) { return vk_low_ram_auto(total_mb); }
int gfx_between_fps(void) { return vk_between_fps(); }
double gfx_display_hz(void) { return vk_display_hz(); }
double gfx_frame_gpu_ms(void) { return vk_frame_gpu_ms(); }
double gfx_frame_work_ms(void) { return vk_frame_work_ms(); }
void gfx_pace_frame(void) { vk_pace_frame(); }
uint64_t gfx_compiles_total(void) { return vk_compiles_total(); }
uint64_t gfx_skipped_total(void) { return vk_skipped_total(); }
uint64_t gfx_skipped_building_total(void) { return vk_skipped_building_total(); }
uint64_t gfx_last_gmem_store_seq(void) { return vk_last_gmem_store_seq(); }
uint64_t gfx_last_writeback_seq(void) { return vk_last_writeback_seq(); }
void gfx_ubo_inline_mark(uint64_t addr, uint64_t size) { vk_ubo_inline_mark(addr, size); }

bool gfx_async_on(void) { return vk_async_on(); }
void gfx_async_drain(void) { vk_async_drain(); }
void gfx_async_call(void (*fn)(void *), void *arg) { vk_async_call(fn, arg); }
uint64_t gfx_async_fence(uint64_t guest_sync) { return vk_async_fence(guest_sync); }
void gfx_async_wait_id(uint64_t id) { vk_async_wait_id(id); }
bool gfx_slot_async_default(void) { return vk_slot_async_default(); }

uint64_t gfx_imgui_texture_rgba(const void *rgba, int w, int h) { return vk_imgui_texture_rgba(rgba, w, h); }

#endif  // BOTW_BACKEND_VULKAN
