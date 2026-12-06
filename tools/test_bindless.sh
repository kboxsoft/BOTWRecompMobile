#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/bindless_test"
mkdir -p "$OUT"
${CC:-clang} -std=gnu11 -O1 -Wall -Wextra -I"$ROOT/runtime" "$ROOT/tools/test_bindless.c" -o "$OUT/test_bindless"
"$OUT/test_bindless"
