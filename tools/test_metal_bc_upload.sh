#!/bin/bash
# Metal-level BC fallback test (tools/test_metal_bc_upload.m): BC1 -> ASTC 4x4 and BC5_UNORM -> ASTC 4x4 LA uploaded
# and sampled exactly as runtime/nvn/metal/metal.m does (descriptor swizzle and a game-style view swizzle).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$ROOT/build"
xcrun clang -fobjc-arc -O1 -Wall -Wno-unused-function -I"$ROOT/runtime/nvn" \
    "$ROOT/tools/test_metal_bc_upload.m" "$ROOT/runtime/nvn/bc1_astc.c" \
    -framework Metal -framework Foundation -o "$ROOT/build/test-metal-bc-upload"
"$ROOT/build/test-metal-bc-upload"
