# Apple builds (macOS now, iOS in M2)

The Android build is untouched: it stays in `android/` (Gradle + NDK). These scripts drive the macOS port from the
repository root; see `docs/APPLE-PORT-PLAN.md` (section 10 is the live relay ledger) and **`docs/MACOS-RUN.md`** for
running the game and preparing the player's own files.

```sh
make deps-macos       # SDL3 3.4.18 + LGPL FFmpeg 9.0.2 into build/deps-macos (for the shipped .app)
CHECK=1 make deps-macos   # only fetch + verify the pinned sources
make app              # build/mac15/botwrecomp + build/BOTW Recomp.app

# Game code (the player's own files; never shipped). Local XCI source:
#   /Volumes/MacOS_External_SSD/Downloads/BOTW/publish -> v190/extracted/{exefs,romfs,...}
#   game_version.txt = 190, saves in v190/save/save_0
apple/macos/build_gamelib.sh v190/extracted/exefs     # -> build/macos/botwgame.dylib(.id)
cp build/macos/botwgame.dylib build/macos/botwgame.dylib.id v190/extracted/

tools/run_macos_game.sh           # start screen (data root: this checkout)
tools/run_macos_game.sh --play    # straight into v1.9.0
tools/run_macos_game.sh --check   # verify exefs/romfs/gamelib
```

Dev builds use Homebrew's SDL3/FFmpeg; `DEPS=<prefix>` selects the pinned libraries instead. The app is ad-hoc
signed and reads game files from `~/Library/Application Support/com.mamcjr.botwrecompandroid` (runtime/paths.c),
or from `LARECOMP_DATA_ROOT` / a source checkout's `extracted/` (and `v160/`, `v182/`, `v190/`).

Licences: the Apple platform layer is ported from [LASRecomp](https://github.com/peiikai/LASRecomp) v0.6.2 (MIT,
Copyright (c) 2026 Peiikai); FFmpeg is LGPL-2.1 and stays dynamic; no game code or game files are part of any build
output here.

## iOS (M2a-3)

```sh
make deps-ios                       # SDL3 static + dynamic LGPL FFmpeg into build/deps-ios
make ios-gamelib EXEFS=<exefs>      # gen.py --simd asm --dyn-base -> build/ios/BOTWGame.framework
make ipa                            # build/ios/BOTW Recomp.app (+ .ipa when TEAM_ID/PROFILE or SKELETON=1)
```

`TEAM_ID=<id> PROFILE=<.mobileprovision> make ipa` signs with a development identity; `SKELETON=1 make ipa` builds
the app without game code and ad-hoc signs it with `runtime/platform/ios.entitlements` (sideloading tools re-sign it).
The iOS app executable itself comes from the Makefile's `PLATFORM=ios` target (M2b); until then `bundle_ios.sh` can be
verified with a probe executable (`SKELETON=1`).
