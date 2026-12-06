#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/metalfx_scene_test"
mkdir -p "$OUT"
clang -fobjc-arc -O1 -framework Metal -framework MetalFX -framework Foundation "$ROOT/tools/test_metalfx_scene.m" -o "$OUT/test_metalfx_scene"
"$OUT/test_metalfx_scene"
