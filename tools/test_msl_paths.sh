#!/bin/bash
# M1a-3 Metal-path test: synthesize Maxwell programs, translate them with runtime/nvn/maxwell/translate.c, assert the
# new MSL constructs, and compile every output with `xcrun metal`. Covers the >16-texture sampler table, TMML's
# calculate_*_lod, the vertex 1/256 texel snap + rscale, scaled TXQ, the gather 1/256 + 0.25 nudge, and structured
# control flow.
# Usage: tools/test_msl_paths.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/msl_paths"
mkdir -p "$OUT"
CC="${CC:-clang}"
$CC -std=gnu11 -O1 -g -Wall -Wextra -Wno-unused-function -Wno-format -I"$ROOT/runtime" -I"$ROOT/runtime/nvn" \
    "$ROOT/tools/test_msl_paths.c" "$ROOT/runtime/nvn/maxwell/translate.c" -o "$OUT/test_msl_paths"
"$OUT/test_msl_paths" "$OUT"
compiled=0
for f in "$OUT"/*.metal; do
    xcrun -sdk macosx metal -mmacosx-version-min=15.0 -c "$f" -o "${f%.metal}.air" 2>"$OUT/metal.err"
    if grep -q "error:" "$OUT/metal.err"; then
        echo "METAL COMPILE FAIL: $f"
        grep "error:" "$OUT/metal.err" | head -10
        exit 1
    fi
    compiled=$((compiled + 1))
done
echo "MSL paths: $compiled metal files compiled with xcrun metal"
