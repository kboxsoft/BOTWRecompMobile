#!/bin/bash
# iOS platform-layer compile check (docs/APPLE-PORT-PLAN.md M2a-1): ios.c + the UIKit glue, against the iPhoneOS SDK.
# The game code/Metal backend are M2b; this checks the host layer only.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
TARGET="${1:-arm64-apple-ios16.4}"
INC=(-I"$ROOT/runtime" -I"$ROOT/runtime/nvn" -I"$ROOT/third_party/imgui" -I"$ROOT/third_party/imgui/backends" \
     -I/opt/homebrew/opt/sdl3/include -isysroot "$SDK")
CFLAGS=(-target "$TARGET" -x objective-c -std=gnu11 -fsyntax-only -fobjc-arc -Wall -Wno-unused-function -Wno-format)
fail=0
n=0
for f in "$ROOT"/runtime/platform/ios.c "$ROOT"/runtime/paths.c "$ROOT"/runtime/main.c "$ROOT"/tools/test_ios_layout.c \
         "$ROOT"/runtime/nvn/bc1_astc.c "$ROOT"/tools/test_bc_fallback.c; do
    n=$((n + 1))
    if ! out=$(clang "${CFLAGS[@]}" -x c "${INC[@]}" "$f" 2>&1); then echo "FAIL $f"; echo "$out"; fail=1; fi
done
for f in "$ROOT"/runtime/platform/ios_glue.m "$ROOT"/runtime/platform/ios_bookmark.m \
         "$ROOT"/runtime/platform/ios_picker.m "$ROOT"/runtime/platform/ios_prompt.m; do
    n=$((n + 1))
    if ! out=$(clang "${CFLAGS[@]}" "${INC[@]}" "$f" 2>&1); then echo "FAIL $f"; echo "$out"; fail=1; fi
done
# Co-op on iOS (docs/APPLE-PORT-PLAN.md section 6): the shared game/network sources and the Multiplayer UI compile
# against the iPhoneOS SDK; voice chat stays Android-only (BOTW_VOICE_CHAT=0, coop_net.c guards its JNI/DTLS parts).
for f in "$ROOT"/runtime/coop.c "$ROOT"/runtime/coop_net.c "$ROOT"/runtime/coop_session.c \
         "$ROOT"/runtime/coop_save.c "$ROOT"/runtime/coop_overlay.c; do
    n=$((n + 1))
    if ! out=$(clang "${CFLAGS[@]}" -x c "${INC[@]}" "$f" 2>&1); then echo "FAIL $f"; echo "$out"; fail=1; fi
done
for f in "$ROOT"/runtime/ui/coop_menu.mm "$ROOT"/runtime/ui/coop_draw.mm; do
    n=$((n + 1))
    if ! out=$(clang++ -target "$TARGET" -x objective-c++ -std=c++17 -fsyntax-only -fobjc-arc -Wno-unused-function \
             -Wno-format "${INC[@]}" "$f" 2>&1); then echo "FAIL $f"; echo "$out"; fail=1; fi
done
if [ "$fail" = 0 ]; then echo "IOS COMPILE CHECK OK: $n sources ($TARGET)"; else echo "IOS COMPILE CHECK FAILED"; exit 1; fi
