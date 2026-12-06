#!/bin/bash
# Guest-window arena test (runtime/hle/guest_arena.c): placement, alignment, exhaustion, reboot reset.
# Usage: tools/test_guest_arena.sh
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/guest_arena_test"
mkdir -p "$OUT"
CC="${CC:-clang}"
$CC -std=gnu11 -O2 -Wall -Wextra -Wno-unused-function -I"$ROOT/runtime" -I"$ROOT/runtime/nvn" \
    "$ROOT/tools/test_guest_arena.c" "$ROOT/runtime/hle/guest_arena.c" -o "$OUT/test_guest_arena"
"$OUT/test_guest_arena"
