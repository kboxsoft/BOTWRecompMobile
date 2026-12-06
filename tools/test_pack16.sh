#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/pack16_test"
mkdir -p "$OUT"
${CC:-clang} -std=gnu11 -O1 -Wall -Wextra -I"$ROOT/runtime" "$ROOT/tools/test_pack16.c" -o "$OUT/test_pack16"
"$OUT/test_pack16"
