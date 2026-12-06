#!/bin/bash
# apple/ios/build_ios.sh [exefs folder]: BOTWGame.framework for iOS (arm64 device) from the player's own game files.
# Generates the game code with gen.py --simd asm --dyn-base (the 5.25 GB moving guest window, runtime/rt.h), compiles
# it with the iPhoneOS SDK into build/ios/BOTWGame.framework/BOTWGame, and writes the framework's Info.plist + .id.
# The app executable itself is built by the Makefile's iOS target (M2b); apple/ios/bundle_ios.sh assembles/signs the app.
# Nothing from the game is committed: the framework is built locally and signed into the player's own .ipa.
#
# Usage: apple/ios/build_ios.sh <exefs folder>     (main/sdk/... from the player's dump)
#        IOS_MIN=16.4 GAMELIB_GEN=generated-ios-dyn apple/ios/build_ios.sh <exefs>
set -euo pipefail
cd "$(dirname "$0")/../.."
R=$PWD
EXEFS=${1:?usage: apple/ios/build_ios.sh <exefs folder (main, sdk, ...)>}
EXEFS=$(cd "$EXEFS" 2>/dev/null && pwd) || { echo "no exefs folder $1"; exit 1; }
MIN=${IOS_MIN:-16.4}
GEN=${GAMELIB_GEN:-$R/generated-ios-dyn}
OUT=${GAMELIB_OUT:-$R/build/ios}
FW=$OUT/BOTWGame.framework
SKIP_GEN=${SKIP_GEN:-}
if [ -z "$SKIP_GEN" ]; then
    [ -f "$EXEFS/main" ] || { echo "no $EXEFS/main (the player's own game files)"; exit 1; }
    [ -f "$EXEFS/sdk" ] || { echo "no $EXEFS/sdk (the player's own game files)"; exit 1; }
    PY=$(command -v python3)
    [ -x "$R/tools/venv/bin/python" ] && PY=$R/tools/venv/bin/python
    if [ ! -f "$GEN/main/main_table.c" ] || [ ! -f "$GEN/sdk/sdk_table.c" ]; then
        echo "generating the iOS game code into $GEN (this takes a while)"
        (cd tools && "$PY" gen.py sdk "$EXEFS/sdk" 0x7004000000 "$GEN/sdk" --hle ../runtime/hle/hle_symbols.txt --simd asm --dyn-base)
        (cd tools && "$PY" gen.py main "$EXEFS/main" 0x7000000000 "$GEN/main" --simd asm --dyn-base)
    fi
fi
[ -f "$GEN/main/main_table.c" ] && [ -f "$GEN/sdk/sdk_table.c" ] || { echo "no generated game code in $GEN"; exit 1; }

# The files whose largest function has over 15,000 labels: -O0 (as the macOS/Android builds).
(cd "$GEN" && for f in main/*.c sdk/*.c subsdk*/*.c; do
    [ -f "$f" ] || continue
    awk -v f="$f" '/^[a-zA-Z].* f_[0-9a-f]+\(.*\) \{$/ {n = 0} /^L_[0-9a-f]+:/ {if (++n > 15000) {print f; exit}}' "$f"
done) > "$GEN/heavy.txt"

GENFLAGS="-target arm64-apple-ios$MIN -isysroot $(xcrun --sdk iphoneos --show-sdk-path) -O1 -g0 -fno-strict-aliasing \
 -Wno-return-type -Wno-unused-label -fvisibility=hidden -mllvm -disable-licm-promotion -Iruntime"
GAMELIB_SRCS="tools/gen.py tools/lifter.py tools/analyze.py tools/nso.py tools/passes.py tools/patches.py tools/simd_c.py \
 tools/gamelib_entry.c runtime/hle/hle_symbols.txt runtime/cpu.h runtime/simd.h runtime/simd_fp.h runtime/gamelib.h"
GAMELIB_ID=$( (cat $GAMELIB_SRCS; echo "$GENFLAGS --simd asm --dyn-base") | shasum -a 256 | cut -c1-16)
GAMELIB_BUILD=$(cut -c1-16 "$GEN/main/main_build_id.txt" 2>/dev/null || true)
FULL_ID="$GAMELIB_ID-${GAMELIB_BUILD:-unknown}"

rm -rf "$FW"
mkdir -p "$FW"
OBJ=$(mktemp -d "$OUT/obj.XXXXXX")
trap 'rm -rf "$OBJ"' EXIT
HEAVY=$(cat "$GEN/heavy.txt")
i=0
for f in "$GEN"/main/*.c "$GEN"/sdk/*.c "$GEN"/subsdk*/*.c; do
    [ -f "$f" ] || continue
    rel=${f#"$GEN"/}
    opt=-O1
    case " $HEAVY " in *" $rel "*) opt=-O0;; esac
    xcrun --sdk iphoneos clang $GENFLAGS $opt -c "$f" -o "$OBJ/$i.o"
    i=$((i + 1))
done
xcrun --sdk iphoneos clang $GENFLAGS -DGAMELIB_ID="\"$FULL_ID\"" -c tools/gamelib_entry.c -o "$OBJ/entry.o"
xcrun --sdk iphoneos clang -target arm64-apple-ios$MIN -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
    -dynamiclib -undefined dynamic_lookup -install_name @rpath/BOTWGame.framework/BOTWGame \
    -o "$FW/BOTWGame" "$OBJ"/*.o
echo "$FULL_ID" > "$FW/BOTWGame.id"
cat > "$FW/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>BOTWGame</string>
	<key>CFBundleIdentifier</key><string>com.mamcjr.botwrecompandroid.game</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>BOTWGame</string>
	<key>CFBundlePackageType</key><string>FMWK</string>
	<key>CFBundleShortVersionString</key><string>0.6.4</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
	<key>MinimumOSVersion</key><string>$MIN</string>
</dict>
</plist>
EOF
ls -la "$FW"
