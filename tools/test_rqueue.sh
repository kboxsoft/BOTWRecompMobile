#!/bin/bash
# Unit test for the Metal render queue (runtime/nvn/metal/rqueue.c) with stubbed backend calls.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/rqueue_test"
mkdir -p "$OUT"
CC="${CC:-clang}"
$CC -std=gnu11 -O1 -g -Wall -Wextra -Wno-unused-function -Wno-format -I"$ROOT/runtime" -I"$ROOT/runtime/nvn" \
    "$ROOT/tools/test_rqueue.c" "$ROOT/runtime/nvn/metal/rqueue.c" -o "$OUT/test_rqueue" -lpthread
"$OUT/test_rqueue"
