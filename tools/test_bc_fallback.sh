#!/bin/bash
# Unit test of the Metal BC fallback (runtime/nvn/metal/bc_fallback.h): format policy, BC->ASTC transcodes and the
# bcdec decodes, on the host (no Metal device needed).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/test-bc-fallback"
mkdir -p "$ROOT/build"
xcrun clang -std=gnu11 -O2 -Wall -Wextra -Wno-unused-function -Wno-unused-parameter \
    -I"$ROOT/runtime/nvn" \
    "$ROOT/tools/test_bc_fallback.c" "$ROOT/runtime/nvn/bc1_astc.c" "$ROOT/runtime/nvn/astc.c" \
    -o "$OUT"
"$OUT"
