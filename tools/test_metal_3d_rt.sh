#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/metal_3d_rt_test"
mkdir -p "$OUT"
clang -fobjc-arc -O1 -framework Metal -framework Foundation "$ROOT/tools/test_metal_3d_rt.m" -o "$OUT/test_metal_3d_rt"
"$OUT/test_metal_3d_rt"
