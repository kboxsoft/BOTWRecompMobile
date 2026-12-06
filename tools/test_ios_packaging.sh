#!/bin/bash
# iOS AOT framework + .app packaging test without game files: a synthetic generated game library (two function
# tables), build_ios.sh's compile/link/framework path, a probe app executable, and bundle_ios.sh's game framework +
# dynamic FFmpeg embedding (when build/deps-ios has them), Info.plist and codesign.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/ios-test"
GEN="$OUT/gen"
rm -rf "$OUT"
mkdir -p "$GEN/main" "$GEN/sdk" "$OUT/exefs/main" "$OUT/exefs/sdk"
cat > "$GEN/main/main_table.c" <<'C'
#include "cpu.h"
#include "gamelib.h"
void f_7000000000(Cpu *c) { (void)c; }
const uint64_t main_fn_addrs[] = {0x7000000000ull};
const GuestFn main_fn_ptrs[] = {f_7000000000};
const uint64_t main_fn_count = 1;
C
cat > "$GEN/sdk/sdk_table.c" <<'C'
#include "cpu.h"
#include "gamelib.h"
void f_7004000000(Cpu *c) { (void)c; }
const uint64_t sdk_fn_addrs[] = {0x7004000000ull};
const GuestFn sdk_fn_ptrs[] = {f_7004000000};
const uint64_t sdk_fn_count = 1;
C
echo 0123456789abcdef > "$GEN/main/main_build_id.txt"
SKIP_GEN=1 GAMELIB_GEN="$GEN" GAMELIB_OUT="$OUT/fw" IOS_MIN=16.4 "$ROOT/apple/ios/build_ios.sh" "$OUT/exefs"
[ -f "$OUT/fw/BOTWGame.framework/BOTWGame" ] || { echo "no framework binary"; exit 1; }
cat > "$OUT/probe.c" <<'C'
#include <libavformat/avformat.h>
int main(void) { return avformat_version() == 0; }
C
PROBE_LIBS=""
if [ -e "$ROOT/build/deps-ios/lib/libavformat.dylib" ]; then
    PROBE_LIBS="-L$ROOT/build/deps-ios/lib -lavformat -lavcodec -lavutil -lswscale -Wl,-rpath,@executable_path/Frameworks"
fi
xcrun --sdk iphoneos clang -target arm64-apple-ios16.4 -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
    -I"$ROOT/build/deps-ios/include" "$OUT/probe.c" $PROBE_LIBS -o "$OUT/botwrecomp"
APP="$OUT/BOTW Recomp.app"
APP="$APP" DIST="$OUT/dist" IOS_MIN=16.4 DEPS="${DEPS:-$ROOT/build/deps-ios}" \
    "$ROOT/apple/ios/bundle_ios.sh" "$OUT/botwrecomp" "$OUT/fw/BOTWGame.framework"
[ -f "$APP/Frameworks/BOTWGame.framework/BOTWGame" ] || { echo "game framework not embedded"; exit 1; }
[ -f "$APP/Info.plist" ] || { echo "no Info.plist"; exit 1; }
plutil -lint "$APP/Info.plist" >/dev/null
codesign --verify --strict "$APP"
if [ -e "$ROOT/build/deps-ios/lib/libavcodec.dylib" ]; then
    [ -f "$APP/Frameworks/libavcodec.framework/libavcodec" ] || { echo "FFmpeg framework not embedded"; exit 1; }
    otool -L "$APP/botwrecomp" | grep -q "@rpath/libavformat.framework/libavformat" || { echo "app not remapped to libavformat.framework"; exit 1; }
fi
echo "ios packaging: OK ($(ls "$APP/Frameworks" | wc -l | tr -d ' ') frameworks)"
