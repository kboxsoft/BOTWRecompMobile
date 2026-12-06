// Linear render-target write-back helpers (renderer.m, tools/test_linear_wb.c): the guest row pitch for NVN's
// LINEAR (0x10, the texture's stride) and LINEAR_RENDER_TARGET (0x40, nvn_linear_rt_pitch) flags, and the row copy.
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

static inline uint64_t metal_linear_pitch(uint32_t flags, uint64_t stride, uint64_t aligned_pitch) {
    if (flags & 0x10) return stride;
    if (flags & 0x40) return aligned_pitch;
    return 0;
}

static inline bool metal_linear_rows_copy(void *dst, uint64_t pitch, const void *src, uint64_t row, uint32_t rows) {
    if (!dst || !src || !row || !pitch || pitch < row) return false;
    for (uint32_t y = 0; y < rows; y++)
        memcpy((uint8_t *)dst + (uint64_t)y * pitch, (const uint8_t *)src + (uint64_t)y * row, row);
    return true;
}
