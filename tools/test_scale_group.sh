#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/scale_group_test"
mkdir -p "$OUT"
${CC:-clang} -std=gnu11 -O1 -Wall -Wextra -I"$ROOT/runtime" "$ROOT/tools/test_scale_group.c" -o "$OUT/test_scale_group"
"$OUT/test_scale_group"
