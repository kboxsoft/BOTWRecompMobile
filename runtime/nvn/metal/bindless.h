// A shader texture's NVN handle (renderer.m bind_textures / shader_texture_object; test in tools/test_bindless.c):
// normally the 64-bit handle bound in the texture pool at the texture's slot; for a bindless access, the 32-bit handle
// the shader reads from a constant buffer (translate.c's bindless_cbuf / bindless_offset).
#pragma once
#include <stdbool.h>
#include <stdint.h>

static inline uint64_t metal_texture_handle(bool bindless, uint32_t handle_offset, uint64_t ubuf_addr, uint64_t ubuf_size,
                                            uint32_t bindless_offset, const uint64_t *tex, int ntex) {
    if (bindless) {
        if (!ubuf_addr || (uint64_t)bindless_offset + 4 > ubuf_size) return 0;
        return *(const uint32_t *)(uintptr_t)(ubuf_addr + bindless_offset);
    }
    int slot = ((int)handle_offset - 0x20) / 8;
    return slot >= 0 && slot < ntex ? tex[slot] : 0;
}
