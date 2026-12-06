#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/linear_wb_test"
mkdir -p "$OUT"
${CC:-clang} -std=gnu11 -O1 -Wall -Wextra -I"$ROOT/runtime" "$ROOT/tools/test_linear_wb.c" -o "$OUT/test_linear_wb"
"$OUT/test_linear_wb"
