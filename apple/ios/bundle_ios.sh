#!/bin/bash
# apple/ios/bundle_ios.sh [exe] [BOTWGame.framework]: build/ios/BOTW Recomp.app and, when signed, the .ipa.
# Layout: the executable holds no game code; Frameworks/BOTWGame.framework is the AOT-built game code
# (apple/ios/build_ios.sh), embedded and signed with the app. Frameworks/libav*.framework are the dynamic LGPL FFmpeg
# libraries from build/deps-ios. The data folder is the app's Documents (UIFileSharingEnabled): put extracted/
# (exefs + romfs) there; saves and botwrecomp.log live there too.
#
#   TEAM_ID=<id>                 Apple Developer team (free personal team works: increased-memory-limit is free)
#   PROFILE=<.mobileprovision>   development profile for BUNDLE_ID with this device
#   BUNDLE_ID=...                default com.mamcjr.botwrecompandroid
#   SIGN="Apple Development: ..."  signing identity (default: profile's, else first Apple Development)
#   DEVICE=<devicectl id>        install and launch on that device
#   SKELETON=1                   no game framework; ad-hoc signature carrying runtime/platform/ios.entitlements
set -euo pipefail
cd "$(dirname "$0")/../.."
EXE=${1:-build/ios/botwrecomp}
LIB=${2:-build/ios/BOTWGame.framework}
SKELETON=${SKELETON:-}
APP=${APP:-build/ios/BOTW Recomp.app}
BUNDLE_ID=${BUNDLE_ID:-com.mamcjr.botwrecompandroid}
IOS_MIN=${IOS_MIN:-16.4}
DEPS=${DEPS:-$PWD/build/deps-ios}
[ -x "$EXE" ] || { echo "no $EXE (make PLATFORM=ios; the iOS backend is M2b)"; exit 1; }
if [ -z "$SKELETON" ]; then
    [ -f "$LIB/BOTWGame" ] && [ -f "$LIB/BOTWGame.id" ] || { echo "no $LIB/BOTWGame (apple/ios/build_ios.sh <exefs>)"; exit 1; }
fi
if nm "$EXE" | grep ' _f_70' >/dev/null; then echo "$EXE has game code linked in"; exit 1; fi

VERSION=$(sed -n 's/^#define LARECOMP_VERSION "\(.*\)"/\1/p' runtime/ui/launcher.mm)
case "$VERSION" in alpha_*|"") VERSION=0.6.4;; esac
VERSION=$(printf '%s' "$VERSION" | sed 's/^v//')
rm -rf "$APP"
mkdir -p "$APP/Frameworks"
cp "$EXE" "$APP/botwrecomp"
strip -S "$APP/botwrecomp"

if [ -z "$SKELETON" ]; then
    cp -R "$LIB" "$APP/Frameworks/BOTWGame.framework"
    strip -S -x "$APP/Frameworks/BOTWGame.framework/BOTWGame"
fi

# ---- dynamic LGPL FFmpeg: libav*.dylib -> Frameworks/libav*.framework
ff_names=""
if [ -d "$DEPS/lib" ]; then
    for n in avcodec avformat avutil swscale; do
        src="$DEPS/lib/lib$n.dylib"
        [ -e "$src" ] || continue
        fw="$APP/Frameworks/lib$n.framework"
        mkdir -p "$fw"
        cp -L "$src" "$fw/lib$n"
        chmod u+w "$fw/lib$n"
        cat > "$fw/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>CFBundleExecutable</key><string>lib$n</string>
	<key>CFBundleIdentifier</key><string>$BUNDLE_ID.ffmpeg.$n</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>lib$n</string>
	<key>CFBundlePackageType</key><string>FMWK</string>
	<key>CFBundleShortVersionString</key><string>9.0.2</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
	<key>MinimumOSVersion</key><string>$IOS_MIN</string>
</dict></plist>
EOF
        install_name_tool -id "@rpath/lib$n.framework/lib$n" "$fw/lib$n"
        ff_names="$ff_names $n"
    done
fi
# point the executable and every embedded binary at the framework paths
for f in "$APP/botwrecomp" "$APP"/Frameworks/*.framework/*; do
    [ -f "$f" ] || continue
    for n in $ff_names; do
        for dep in $(otool -L "$f" | awk '{print $1}' | grep -E "@rpath/lib$n(\.[0-9]+)*\.dylib$"); do
            install_name_tool -change "$dep" "@rpath/lib$n.framework/lib$n" "$f" 2>/dev/null || true
        done
    done
done
# rpath: the app looks in Contents-equivalent Frameworks; embedded frameworks at @loader_path
install_name_tool -add_rpath "@executable_path/Frameworks" "$APP/botwrecomp" 2>/dev/null || true
for f in "$APP"/Frameworks/libav*.framework/lib*; do
    [ -f "$f" ] && install_name_tool -add_rpath "@loader_path/.." "$f" 2>/dev/null || true
done

[ -f docs/icon/icon_1024.png ] && cp docs/icon/icon_1024.png "$APP/icon.png"
[ -f third_party/fonts/Baloo2/Baloo2-SemiBold.ttf ] && cp third_party/fonts/Baloo2/Baloo2-SemiBold.ttf "$APP/"
[ -f third_party/fonts/Baloo2/OFL.txt ] && cp third_party/fonts/Baloo2/OFL.txt "$APP/Baloo2-OFL.txt"
mkdir -p "$APP/LICENSES"
cp LICENSE "$APP/LICENSES/LICENSE"
cp NOTICE.md "$APP/LICENSES/NOTICE.md"
[ -d "$DEPS/licenses" ] && cp "$DEPS"/licenses/* "$APP/LICENSES/" 2>/dev/null || true

cat > "$APP/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleDisplayName</key><string>BOTW Recomp</string>
	<key>CFBundleExecutable</key><string>botwrecomp</string>
	<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>BOTW Recomp</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
	<key>DTPlatformName</key><string>iphoneos</string>
	<key>DTSDKName</key><string>iphoneos</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.games</string>
	<key>LSRequiresIPhoneOS</key><true/>
	<key>MinimumOSVersion</key><string>$IOS_MIN</string>
	<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
	<key>UIFileSharingEnabled</key><true/>
	<key>LSSupportsOpeningDocumentsInPlace</key><true/>
	<key>UILaunchScreen</key><dict/>
	<key>UIRequiresFullScreen</key><true/>
	<key>UIStatusBarHidden</key><true/>
	<key>UIViewControllerBasedStatusBarAppearance</key><false/>
	<key>CADisableMinimumFrameDurationOnPhone</key><true/>
	<key>UIRequiredDeviceCapabilities</key><array><string>arm64</string><string>metal</string></array>
	<key>UISupportedInterfaceOrientations</key>
	<array><string>UIInterfaceOrientationLandscapeLeft</string><string>UIInterfaceOrientationLandscapeRight</string></array>
	<key>UISupportedInterfaceOrientations~ipad</key>
	<array><string>UIInterfaceOrientationLandscapeLeft</string><string>UIInterfaceOrientationLandscapeRight</string></array>
	<key>GCSupportsControllerUserInteraction</key><true/>
	<key>GCSupportsGameMode</key><true/>
	<key>LSSupportsGameMode</key><true/>
	<key>UIApplicationSupportsIndirectInputEvents</key><true/>
	<key>ITSAppUsesNonExemptEncryption</key><false/>
	<key>NSLocalNetworkUsageDescription</key><string>BOTW Recomp uses the local network for Co-op sessions.</string>
	<key>UIApplicationShortcutItems</key><array><dict>
		<key>UIApplicationShortcutItemType</key><string>metal-hud</string>
		<key>UIApplicationShortcutItemTitle</key><string>Metal HUD</string>
		<key>UIApplicationShortcutItemIconSymbolName</key><string>gauge.with.dots.needle.67percent</string>
	</dict></array>
</dict></plist>
EOF
plutil -lint "$APP/Info.plist" >/dev/null

# ---- signing
if [ -n "${PROFILE:-}" ]; then
    cp "$PROFILE" "$APP/embedded.mobileprovision"
    TEAM_ID=${TEAM_ID:-$(security cms -D -i "$PROFILE" | plutil -extract TeamIdentifier.0 raw -o - -)}
fi
if [ -n "${TEAM_ID:-}" ]; then
    SIGN=${SIGN:-$(security find-identity -v -p codesigning | grep "Apple Development" | head -1 | sed 's/.*"\(.*\)".*/\1/')}
    [ -n "$SIGN" ] || { echo "no 'Apple Development' identity (SIGN=...)"; exit 1; }
    ENT=build/ios/entitlements.plist
    python3 - runtime/platform/ios.entitlements "$ENT" "$TEAM_ID" "$BUNDLE_ID" <<'EOF'
import plistlib, sys
with open(sys.argv[1], 'rb') as f: e = plistlib.load(f)
e['application-identifier'] = f'{sys.argv[3]}.{sys.argv[4]}'
e['com.apple.developer.team-identifier'] = sys.argv[3]
e['get-task-allow'] = True
with open(sys.argv[2], 'wb') as f: plistlib.dump(e, f)
EOF
    for f in "$APP"/Frameworks/libav*.framework; do
        [ -d "$f" ] && codesign --force --sign "$SIGN" --timestamp=none "$f"
    done
    [ -d "$APP/Frameworks/BOTWGame.framework" ] && codesign --force --sign "$SIGN" --timestamp=none "$APP/Frameworks/BOTWGame.framework"
    codesign --force --sign "$SIGN" --entitlements "$ENT" --timestamp=none "$APP"
else
    # ad-hoc: the skeleton's signature carries the entitlements sideloading tools ask Apple for
    for f in "$APP"/Frameworks/*.framework; do [ -d "$f" ] && codesign --force --sign - --timestamp=none "$f"; done
    if [ -n "$SKELETON" ]; then
        codesign --force --sign - --entitlements runtime/platform/ios.entitlements --timestamp=none "$APP"
    else
        codesign --force --sign - --timestamp=none "$APP"
    fi
fi
codesign --verify --strict "$APP"
echo "$APP: $(du -sh "$APP" | cut -f1), $(ls "$APP/Frameworks" | wc -l | tr -d ' ') frameworks, signed"

# ---- .ipa, when signed with a team (or the skeleton, which sideloading tools re-sign)
if [ -n "${TEAM_ID:-}" ] || [ -n "$SKELETON" ]; then
    DIST=${DIST:-build/dist}
    mkdir -p "$DIST"
    DIST_ABS=$(cd "$DIST" && pwd)
    IPA="$DIST_ABS/BOTW Recomp-$VERSION-iOS.ipa"
    rm -f "$IPA"
    rm -rf build/ios/Payload && mkdir -p build/ios/Payload
    cp -R "$APP" build/ios/Payload/
    (cd build/ios && zip -qr "$IPA" Payload)
    rm -rf build/ios/Payload
    echo "$IPA ($(du -h "$IPA" | cut -f1))"
fi
if [ -n "${DEVICE:-}" ]; then
    xcrun devicectl device install app --device "$DEVICE" "$APP"
    BUNDLE_ID=$BUNDLE_ID xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE_ID"
fi
