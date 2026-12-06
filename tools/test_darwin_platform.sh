#!/bin/bash
# Darwin platform-layer smoke test (runtime/platform/macos.c + darwin_common.h): guest window, clock, system info,
# child processes, tree removal, crash-handler fault path. macOS only.
# Usage: tools/test_darwin_platform.sh
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/darwin_platform_test"
mkdir -p "$OUT"
CC="${CC:-clang}"
$CC -std=gnu11 -O1 -g -Wall -Wextra -Wno-unused-function -Wno-format -I"$ROOT/runtime" -I"$ROOT/runtime/nvn" \
    -framework CoreFoundation -framework Foundation \
    "$ROOT/tools/test_darwin_platform.c" "$ROOT/runtime/platform/macos.c" -o "$OUT/test_darwin_platform"
# (the dylib's name matters: Darwin null_read() recognises the game's code by "botwgame" in the module path)
$CC -std=gnu11 -O1 -dynamiclib -install_name @rpath/botwgame_test.dylib "$ROOT/tools/test_null_read_lib.c" \
    -o "$OUT/botwgame_test.dylib"
BOTW_NULL_READ_LIB="$OUT/botwgame_test.dylib" "$OUT/test_darwin_platform"
