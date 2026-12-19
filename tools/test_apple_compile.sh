#!/bin/bash
# Apple clang compile check for the cross-platform core (docs/APPLE-PORT-PLAN.md M0-6).
# Compiles every runtime source that the macOS/iOS targets share with `-fsyntax-only` (no linking: the Metal backend
# and the Apple platform layer arrive in M1). Android-only benchmark scenes and the generated SMAA C string are left
# out; they are built on Android from generated inputs.
#
# Usage: tools/test_apple_compile.sh [target]        (default: arm64-apple-macos26.0)
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET="${1:-arm64-apple-macos26.0}"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
INC=(-I"$ROOT/runtime" -I"$ROOT/runtime/nvn" -I"$ROOT/third_party/imgui" -I"$ROOT/third_party/imgui/backends"
     -I"$ROOT/third_party/smaa/Textures" -I"$ROOT/third_party/lzma" -I/opt/homebrew/opt/sdl3/include
     -I/opt/homebrew/opt/ffmpeg/include -isysroot "$SDK")
CFLAGS=(-target "$TARGET" -std=gnu11 -fsyntax-only -Wno-unused-function -Wno-format -Wno-deprecated-declarations)
CXXFLAGS=(-target "$TARGET" -x objective-c++ -std=c++17 -fsyntax-only -Wno-unused-function -Wno-format
          -Wno-deprecated-declarations -fobjc-arc)
fail=0
n=0
for f in "$ROOT"/runtime/*.c "$ROOT"/runtime/hle/*.c "$ROOT"/runtime/services/*.c "$ROOT"/runtime/nvn/*.c \
         "$ROOT"/runtime/nvn/maxwell/*.c "$ROOT"/runtime/nvn/metal/rqueue.c "$ROOT"/runtime/platform/macos.c; do
    case "$f" in *benchmark.c|*benchmark_trace.c|*smaa_data.c) continue;; esac
    n=$((n + 1))
    if ! out=$(clang "${CFLAGS[@]}" "${INC[@]}" "$f" 2>&1); then
        echo "FAIL $f"; echo "$out"; fail=1
    fi
done
for f in "$ROOT"/runtime/ui/*.mm; do
    n=$((n + 1))
    if ! out=$(clang++ "${CXXFLAGS[@]}" "${INC[@]}" "$f" 2>&1); then
        echo "FAIL $f"; echo "$out"; fail=1
    fi
done
if [ "$fail" = 0 ]; then
    echo "APPLE COMPILE CHECK OK: $n sources ($TARGET)"
else
    echo "APPLE COMPILE CHECK FAILED"; exit 1
fi
