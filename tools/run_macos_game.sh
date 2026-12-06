#!/bin/bash
# Runs the macOS build from this checkout (the data root is the repo: extracted/ + v190/).
#
#   tools/run_macos_game.sh                 start screen
#   tools/run_macos_game.sh --play          straight into the game (v1.9.0)
#   tools/run_macos_game.sh --play --shot 1800
#                                           save build/macos-shot-1800.png at presented frame 1800, then exit
#   tools/run_macos_game.sh --input "3000:A:2,6000:A:2,9000:shot:world"
#                                           scripted input (boots straight in; frame:BUTTON:frames / frame:shot:name)
#   tools/run_macos_game.sh --check         verify the game files and exit
#   tools/run_macos_game.sh --play --timeout 300
#                                           stop the game after 5 minutes even if it hangs
#
# Game assets (from your own dump; never committed):
#   <repo>/game_version.txt                   190
#   <repo>/v190/extracted/exefs/              main sdk main.npdm rtld subsdk0
#   <repo>/v190/extracted/romfs/              decrypted RomFS (base + update), ~14 GB
#   <repo>/v190/extracted/romfs.link          absolute path of that romfs/ (or romfs.bin)
#   <repo>/v190/extracted/botwgame.dylib(.id) from apple/macos/build_gamelib.sh <exefs>
#   <repo>/v190/save/save_0/                  the game's saves (LARECOMP_SAVE_DIR overrides)
# The local source used here is /Volumes/MacOS_External_SSD/Downloads/BOTW/publish (XCI, extracted with nstool);
# see docs/MACOS-RUN.md section 3 for the extraction commands.
#
# The bundled build/BOTW Recomp.app keeps its data in ~/Library/Application Support/com.mamcjr.botwrecompandroid;
# this script runs the dev executable, whose data root is this checkout.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

EXE="${MACOS_EXE:-$ROOT/build/mac15/botwrecomp}"
PLAY=0
HIDDEN=0
SHOT=""
SHOT_PATH=""
INPUT=""
CHECK=0
LOG=""
TIMEOUT=""

usage() {
    sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
    --play) PLAY=1 ;;
    --hidden) HIDDEN=1 ;;
    --visible) HIDDEN=0 ;;
    --shot) SHOT="${2:?--shot needs a frame number}"; shift ;;
    --out) SHOT_PATH="${2:?--out needs a path}"; shift ;;
    --input) INPUT="${2:?--input needs a script}"; shift ;;
    --check) CHECK=1 ;;
    --log) LOG="${2:?--log needs a path}"; shift ;;
    --timeout) TIMEOUT="${2:?--timeout needs seconds}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

fail() { echo "ERROR: $*" >&2; exit 1; }

[ -x "$EXE" ] || fail "no $EXE — build it with: make deps-macos && make app"
[ -f "$ROOT/game_version.txt" ] || fail "no game_version.txt (this checkout uses v1.9.0: echo 190 > game_version.txt)"
VERSION="$(tr -dc '0-9' < "$ROOT/game_version.txt" | head -c 3)"
[ -n "$VERSION" ] || fail "game_version.txt has no version"
[ "$VERSION" = "100" ] || [ "$VERSION" = "160" ] || [ "$VERSION" = "182" ] || [ "$VERSION" = "190" ] ||
    fail "game_version.txt: unsupported version '$VERSION' (100/160/182/190)"
DIR="$ROOT/v$VERSION/extracted"
[ "$VERSION" = "100" ] && DIR="$ROOT/extracted"
[ -d "$DIR/exefs" ] || fail "no $DIR/exefs — the player's own game files (see docs/MACOS-RUN.md)"
[ -f "$DIR/botwgame.dylib" ] && [ -f "$DIR/botwgame.dylib.id" ] ||
    fail "no $DIR/botwgame.dylib(.id) — build with: apple/macos/build_gamelib.sh <exefs>"
if [ -f "$DIR/romfs.bin" ]; then
    :
elif [ -f "$DIR/romfs.link" ] && [ -e "$(cat "$DIR/romfs.link")" ]; then
    :
elif [ -d "$DIR/romfs" ]; then
    fail "no $DIR/romfs.link (one line: the absolute path of $DIR/romfs) or romfs.bin"
else
    fail "no $DIR/romfs.bin, romfs.link or romfs/ — the player's own game data"
fi

echo "BOTW Recomp macOS: v$VERSION, data $ROOT, executable $EXE"
if [ "$CHECK" = 1 ]; then
    SAVE="$ROOT/v$VERSION/save"; [ "$VERSION" = "100" ] && SAVE="$ROOT/save"
    echo "  exefs:   $DIR/exefs"
    if [ -d "$DIR/romfs" ]; then echo "  romfs:   $DIR/romfs"
    elif [ -f "$DIR/romfs.link" ]; then echo "  romfs:   $(cat "$DIR/romfs.link")"
    else echo "  romfs:   $DIR/romfs.bin"; fi
    echo "  gamelib: $DIR/botwgame.dylib (+ .id)"
    echo "  saves:   ${LARECOMP_SAVE_DIR:-$SAVE}/save_0"
    echo "Game files ready."
    exit 0
fi

if [ -n "$INPUT" ]; then
    export LARECOMP_INPUT="$INPUT"
    export LARECOMP_NO_USER_INPUT="${LARECOMP_NO_USER_INPUT:-1}"
fi
if [ "$PLAY" = 1 ]; then export LARECOMP_LAUNCHER_AUTOPLAY=1; fi
if [ -n "$SHOT" ]; then
    export LARECOMP_WINDOW_SHOT="$SHOT" LARECOMP_EXIT_AFTER_SHOT=1
    if [ -z "$SHOT_PATH" ]; then SHOT_PATH="$ROOT/build/macos-shot-$SHOT.png"; fi
fi
if [ -n "$SHOT_PATH" ]; then export LARECOMP_SHOT_PATH="$SHOT_PATH"; fi
# test runs stay off screen so they do not take the focus; a normal run is a real window
if [ -n "$SHOT" ] && [ "$HIDDEN" = 0 ] && [ -z "${LARECOMP_VISIBLE:-}" ]; then HIDDEN=1; fi
if [ "$HIDDEN" = 1 ]; then export LARECOMP_HIDDEN=1; fi

if [ -n "$LOG" ]; then
    echo "log: $LOG"
    exec >"$LOG" 2>&1
fi
if [ -n "$TIMEOUT" ]; then
    echo "timeout: ${TIMEOUT}s (the game is stopped if it is still running)"
    "$EXE" & pid=$!
    ( sleep "$TIMEOUT"; kill "$pid" 2>/dev/null ) & watcher=$!
    wait "$pid"; status=$?
    kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null
else
    "$EXE"; status=$?
fi
if [ -n "$SHOT_PATH" ] && [ -f "$SHOT_PATH" ]; then echo "screenshot: $SHOT_PATH"; fi
exit "$status"
