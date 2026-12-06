#!/bin/bash
# macOS release disk image: build/dist/BOTW Recomp-<version>-macOS.dmg holding "BOTW Recomp.app" next to an
# Applications shortcut (drag the app onto it to install). Run after `make app`.
# Ported from LASRecomp v0.6.2 tools/make_dmg.sh (MIT, Copyright (c) 2026 Peiikai).
set -e
cd "$(dirname "$0")/../.."
APP="build/BOTW Recomp.app"
[ -d "$APP" ] || { echo "no $APP - run make app first" >&2; exit 1; }
TAG=$(sed -n 's/^#define LARECOMP_VERSION "\(.*\)"/\1/p' runtime/ui/launcher.mm)
[ -n "$TAG" ] || TAG=0.6.4-beta
case "$TAG" in alpha_*) TAG=0.6.4-beta;; esac  # (the launcher's placeholder until the release tag is set)
VERSION=$(printf '%s' "$TAG" | sed 's/^v//')
OUT="build/dist/BOTW Recomp-$VERSION-macOS.dmg"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/BOTW Recomp.app"
ln -s /Applications "$STAGE/Applications"
cp LICENSE NOTICE.md "$STAGE/"
mkdir -p build/dist
rm -f "$OUT"
hdiutil create -volname "BOTW Recomp $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 \
    -ov "$OUT" >/dev/null
echo "$OUT ($(du -h "$OUT" | cut -f1))"
