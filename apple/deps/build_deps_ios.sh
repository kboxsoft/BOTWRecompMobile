#!/bin/bash
# make deps-ios: SDL3 (static) and LGPL FFmpeg (dynamic, the same subset as macOS: the game's movies) for iOS
# (arm64, IOS_MIN), from the sources pinned in apple/deps/build_deps_macos.sh, into build/deps-ios.
# SDL3 static: the app needs no SDL framework to sign. FFmpeg dynamic: LGPL compliance with replaceable libraries,
# embedded by apple/ios/bundle_ios.sh as Frameworks/libav*.framework.
# CHECK=1 only fetches and verifies the pinned sources (CI / a quick environment check).
# Needs: Xcode (iOS SDK), cmake and ninja (brew).
set -euo pipefail
cd "$(dirname "$0")/../.."
MIN=${IOS_MIN:-16.4}
SDKNAME=iphoneos
P=${DEPS:-$PWD/build/deps-ios}
S=$PWD/build/deps-src
mkdir -p "$S" "$P/lib" "$P/licenses"
SDK=$(xcrun --sdk $SDKNAME --show-sdk-path)
JOBS=$(sysctl -n hw.ncpu)
MAPFLAGS="-ffile-prefix-map=$S=deps-src"

fetch() {  # url sha256 file
    if [ ! -f "$S/$3" ]; then
        curl -fsSL --retry 3 -o "$S/$3.part" "$1"
        mv "$S/$3.part" "$S/$3"
    fi
    echo "$2  $S/$3" | shasum -a 256 -c --quiet
}
unpack() { rm -rf "$S/$2" && mkdir -p "$S/$2" && tar -xf "$S/$1" -C "$S/$2" --strip-components 1; }

fetch https://github.com/libsdl-org/SDL/releases/download/release-3.4.18/SDL3-3.4.18.tar.gz \
      9c75cf16330322c217dedd2e0609f1124f1b54b8633e763467b4684d0f4334a3 SDL3-3.4.18.tar.gz
fetch https://ffmpeg.org/releases/ffmpeg-9.0.2.tar.xz \
      8c3850283eb25fa026482078a04051e0be17347b09ef81a0849bec15a96e002e ffmpeg-9.0.2.tar.xz

if [ "${CHECK:-0}" = 1 ]; then
    echo "deps sources verified in $S (SDL3 3.4.18, FFmpeg 9.0.2)"
    exit 0
fi

if [ ! -f "$P/lib/libSDL3.a" ]; then
    unpack SDL3-3.4.18.tar.gz sdl-ios
    # iOS 27: the window's view kept a portrait frame after the rotation to landscape (SDL issue 16436); SDL's own
    # fixes from release-3.4.x (commits ca97578, 2ee7eb6), as LASRecomp ships them.
    patch -s -p1 -d "$S/sdl-ios" < apple/deps/patches/SDL3-3.4.18-ios27-orientation.patch
    cmake -S "$S/sdl-ios" -B "$S/sdl-ios/build" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$P" \
          -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=$SDKNAME -DCMAKE_OSX_ARCHITECTURES=arm64 \
          -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN" -DSDL_SHARED=OFF -DSDL_STATIC=ON \
          -DCMAKE_C_FLAGS="$MAPFLAGS" -DCMAKE_OBJC_FLAGS="$MAPFLAGS" -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF -DSDL_INSTALL_DOCS=OFF
    cmake --build "$S/sdl-ios/build" -j"$JOBS" && cmake --install "$S/sdl-ios/build"
fi

if [ ! -f "$P/lib/libavcodec.dylib" ]; then
    unpack ffmpeg-9.0.2.tar.xz ffmpeg-ios
    (cd "$S/ffmpeg-ios" && ./configure --prefix="$P" --enable-cross-compile --target-os=darwin --arch=arm64 \
        --cc="xcrun -sdk $SDKNAME clang" --as="xcrun -sdk $SDKNAME clang" \
        --sysroot="$SDK" --extra-cflags="-arch arm64 -mios-version-min=$MIN" \
        --extra-ldflags="-arch arm64 -mios-version-min=$MIN" \
        --enable-shared --disable-static --enable-pic --install-name-dir='@rpath' \
        --disable-autodetect --disable-programs --disable-doc --disable-network --disable-avdevice --disable-avfilter \
        --disable-swresample --disable-everything \
        --enable-protocol=file --enable-demuxer=matroska,mov \
        --enable-decoder=vp9,vp8,vorbis,opus,h264,aac --enable-parser=vp9,vp8,vorbis,opus,h264,aac \
        && make -j"$JOBS" && make install)
fi

cp "$S/sdl-ios/LICENSE.txt" "$P/licenses/SDL3-LICENSE.txt" 2>/dev/null || true
cp "$S/ffmpeg-ios/COPYING.LGPLv2.1" "$P/licenses/FFmpeg-COPYING.LGPLv2.1.txt" 2>/dev/null || true

echo "build/deps-ios ready (iphoneos $MIN):"
ls -la "$P"/lib/libSDL3.a "$P"/lib/libav*.dylib 2>/dev/null || true
