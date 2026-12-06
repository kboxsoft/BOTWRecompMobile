#!/bin/bash
# make app: build/BOTW Recomp.app from <exe> (default build/mac15/botwrecomp). Contents/MacOS: the executable;
# Contents/Frameworks: every non-system dylib it loads (SDL3, FFmpeg; from build/deps-macos, else Homebrew), load
# paths rewritten to @rpath; Contents/Resources: the icon, fonts and the licence/notice texts. Ad-hoc signed.
# No game files or game code: the app keeps those in ~/Library/Application Support/<bundle id> (runtime/paths.c) and
# loads the player's own botwgame.dylib from the data folder (runtime/gamelib.c) - the copyright red line.
# MACOS_MIN=<x.y>: LSMinimumSystemVersion; every Mach-O inside must be built for it or older (else it fails and lists
# them). Without it the newest minimum found inside is used.
#
# Ported from LASRecomp v0.6.2 tools/bundle_macos.sh (MIT, Copyright (c) 2026 Peiikai), without the seed generator,
# the in-app compiler and the embedded Python that BOTWRecompMobile does not ship.
set -euo pipefail
cd "$(dirname "$0")/../.."
EXE=${1:-build/mac15/botwrecomp}
APP="build/BOTW Recomp.app"
DEPS=${DEPS:-$PWD/build/deps-macos}
BUNDLE_ID=$(sed -n 's/^#define RT_BUNDLE_ID "\(.*\)"/\1/p' runtime/paths.h)
[ -n "$BUNDLE_ID" ] || { echo "no RT_BUNDLE_ID in runtime/paths.h"; exit 1; }
TAG=$(sed -n 's/^#define LARECOMP_VERSION "\(.*\)"/\1/p' runtime/ui/launcher.mm)
[ -n "$TAG" ] || TAG=0.6.4-beta
case "$TAG" in alpha_*) TAG=0.6.4-beta;; esac  # (the launcher's placeholder until the release tag is set)
# CFBundleShortVersionString: the release tag without a leading "v"; CFBundleVersion: a number that goes up.
VERSION=$(printf '%s' "$TAG" | sed 's/^v//')
BUILD_NUMBER=$(printf '%s' "$TAG" | tr -cd '0-9' | cut -c1-9)
[ -n "$BUILD_NUMBER" ] || BUILD_NUMBER=1
[ "$BUILD_NUMBER" = 0 ] && BUILD_NUMBER=1
[ -x "$EXE" ] || { echo "no $EXE"; exit 1; }
# The app must hold no game code: that is built from the player's files and loaded from the data folder.
if nm "$EXE" | grep ' _f_70' >/dev/null; then echo "$EXE has game code linked in"; exit 1; fi

rm -rf "$APP"
C="$APP/Contents"
mkdir -p "$C/MacOS" "$C/Frameworks" "$C/Resources"
cp "$EXE" "$C/MacOS/botwrecomp"
strip -S "$C/MacOS/botwrecomp"  # (debug-map entries only; symbols crash reports name functions by stay)

# ---- resources: icon, fonts, licence/notice texts (the ones that exist in this tree)
if [ -f docs/icon/icon_1024.png ]; then
    cp docs/icon/icon_1024.png "$C/Resources/icon.png"
    ICONSET="$C/Resources/icon.iconset"
    mkdir -p "$ICONSET"
    for s in 16 32 64 128 256 512; do
        sips -z $s $s docs/icon/icon_1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
        d=$((s * 2))
        [ $d -le 1024 ] && sips -z $d $d docs/icon/icon_1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
    done
    if command -v iconutil >/dev/null; then
        iconutil -c icns "$ICONSET" -o "$C/Resources/icon.icns" 2>/dev/null || true
    fi
    rm -rf "$ICONSET"
fi
[ -f third_party/fonts/Baloo2/Baloo2-SemiBold.ttf ] && cp third_party/fonts/Baloo2/Baloo2-SemiBold.ttf "$C/Resources/Baloo2-SemiBold.ttf"
[ -f third_party/fonts/Baloo2/OFL.txt ] && cp third_party/fonts/Baloo2/OFL.txt "$C/Resources/Baloo2-OFL.txt"
cp LICENSE "$C/Resources/LICENSE"
cp NOTICE.md "$C/Resources/NOTICE.md"
mkdir -p "$C/Resources/gamelib-src"
cp runtime/cpu.h runtime/simd.h runtime/simd_fp.h runtime/gamelib.h tools/gamelib_entry.c runtime/hle/hle_symbols.txt \
   "$C/Resources/gamelib-src/" 2>/dev/null || true

# ---- dylibs: copy every non-system dependency, recursively; point all references at @rpath/<name>
is_system() { case "$1" in /usr/lib/*|/System/*) return 0;; esac; return 1; }
find_dep() {  # dep as referenced by (the original of) $2 -> a real file
    case "$1" in
    @rpath/*|@loader_path/*)
        local n=${1##*/}
        for d in "$(dirname "$2")" "$DEPS/lib" /opt/homebrew/lib /usr/local/lib; do [ -e "$d/$n" ] && { echo "$d/$n"; return; }; done
        echo "cannot resolve $1 (from $2)" >&2; exit 1;;
    *) echo "$1";;
    esac
}
deps_of() { otool -L "$1" | tail -n +2 | awk '{print $1}' | grep -v "^$(otool -D "$1" | tail -n +2 | head -1)\$" || true; }
origin() { local s; s="$(dirname "$1")/.$(basename "$1").src"; if [ -f "$s" ]; then cat "$s"; else echo "$1"; fi; }
queue="$C/MacOS/botwrecomp"
copied=" "
while [ -n "$queue" ]; do
    f=${queue%%|*}; [ "$queue" = "$f" ] && queue= || queue=${queue#*|}
    for dep in $(deps_of "$f"); do
        is_system "$dep" && continue
        name=$(basename "$dep")
        if [[ "$copied" != *" $name "* ]]; then
            real=$(find_dep "$dep" "$(origin "$f")")
            cp -L "$real" "$C/Frameworks/$name"
            chmod u+w "$C/Frameworks/$name"
            install_name_tool -id "@rpath/$name" "$C/Frameworks/$name" 2>/dev/null
            echo "$real" > "$C/Frameworks/.$name.src"
            copied+="$name "
            queue=${queue:+$queue|}$C/Frameworks/$name
        fi
        [ "$dep" = "@rpath/$name" ] || install_name_tool -change "$dep" "@rpath/$name" "$f" 2>/dev/null
    done
done
rm -f "$C/Frameworks"/.*.src
rpaths() { otool -l "$1" | awk '/LC_RPATH/ {getline; getline; print $2}'; }
for r in $(rpaths "$C/MacOS/botwrecomp"); do install_name_tool -delete_rpath "$r" "$C/MacOS/botwrecomp"; done
install_name_tool -add_rpath "@executable_path/../Frameworks" "$C/MacOS/botwrecomp"
for f in "$C/Frameworks"/*.dylib; do  # (their own build rpaths, if any: point them at the bundle instead)
    for r in $(rpaths "$f"); do install_name_tool -delete_rpath "$r" "$f"; done
    install_name_tool -add_rpath "@loader_path" "$f" 2>/dev/null || true
done

# ---- every Mach-O inside, its minimum macOS
machos() { find "$APP" -type f -perm +111 -o -type f -name '*.dylib' -o -type f -name '*.so' | while read -r f; do
    file -b "$f" | grep -q Mach-O && echo "$f"; done | sort -u; }
minos() { otool -l "$1" 2>/dev/null | awk '/LC_BUILD_VERSION/ {b=1} b && /minos/ {print $2; exit}
                                          /LC_VERSION_MIN_MACOSX/ {v=1} v && /version/ {print $2; exit}'; }
newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]; }
MIN=${MACOS_MIN:-}
TOO_NEW=""
NEWEST=11.0
while read -r f; do
    m=$(minos "$f"); [ -n "$m" ] || continue
    newer "$m" "$NEWEST" && NEWEST=$m
    [ -n "$MIN" ] && newer "$m" "$MIN" && TOO_NEW+="  ${f#$APP/} (macOS $m)"$'\n'
done < <(machos)
if [ -n "$TOO_NEW" ]; then printf 'built for newer than macOS %s:\n%s' "$MIN" "$TOO_NEW"; exit 1; fi
MIN=${MIN:-$NEWEST}

cat > "$C/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>botwrecomp</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleName</key><string>BOTW Recomp</string>
    <key>CFBundleDisplayName</key><string>BOTW Recomp</string>
    <key>CFBundleIconFile</key><string>$([ -f "$C/Resources/icon.icns" ] && echo icon)</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>$MIN</string>
    <key>LSArchitecturePriority</key><array><string>arm64</string></array>
    <key>LSApplicationCategoryType</key><string>public.app-category.games</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSLocalNetworkUsageDescription</key><string>BOTW Recomp uses the local network for Co-op sessions.</string>
</dict>
</plist>
EOF
printf 'APPL????' > "$C/PkgInfo"

# ---- ad-hoc signature (Apple Silicon refuses to run unsigned code; the rewrites above invalidated the originals)
while read -r f; do [ "$f" = "$C/MacOS/botwrecomp" ] || codesign -f -s - "$f" 2>/dev/null; done < <(machos)
codesign -f -s - "$APP"
codesign --verify --strict "$APP"
if find "$APP" -name 'botwgame*' | grep . >/dev/null; then echo "game code inside $APP"; exit 1; fi
# no path of this machine inside (debug paths). Not on CI: its paths name no one.
if [ "${CI:-}" != true ]; then
    case "$(basename "$HOME")" in runner|runneradmin) home=() ;; *) home=(-e "$HOME") ;; esac
    if grep -rlaF -e "$PWD" ${home[@]+"${home[@]}"} "$APP"; then echo "^ these hold a path of this machine"; exit 1; fi
fi
echo "$APP: $(du -sh "$APP" | cut -f1), $(ls "$C/Frameworks" | wc -l | tr -d ' ') dylibs, macOS $MIN+"
