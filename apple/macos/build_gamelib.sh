#!/bin/bash
# apple/macos/build_gamelib.sh [exefs folder]: botwgame.dylib for macOS from the player's own game files.
# Generates the game code (gen.py --simd asm, fixed 0x70_0000_0000 guest window - no --dyn-base on macOS) into
# GAMELIB_GEN (default generated/), marks the giant files for -O0 (heavy.txt, as android/build_gamelib.sh), and
# builds build/macos/botwgame.dylib + botwgame.dylib.id with the top-level Makefile. Nothing from the game is
# committed or shipped: the app loads this library from <data root>/extracted/ at run time.
#
# The local game files live in v190/extracted/exefs (from the player's XCI, source below); the generated library is
# copied to v190/extracted/botwgame.dylib(.id) so tools/run_macos_game.sh finds it. XCI source used here:
# /Volumes/MacOS_External_SSD/Downloads/BOTW/publish (see docs/MACOS-RUN.md section 3).
#
# Usage: apple/macos/build_gamelib.sh [exefs folder]   (default: extracted/exefs)
#        GAMELIB_GEN=generated-160 GAMELIB_OUT=build/macos-160 apple/macos/build_gamelib.sh extracted-160/exefs
set -euo pipefail
cd "$(dirname "$0")/../.."
R=$PWD
EXEFS=${1:-$R/extracted/exefs}
EXEFS=$(cd "$EXEFS" 2>/dev/null && pwd) || { echo "no exefs folder $1"; exit 1; }
GEN=${GAMELIB_GEN:-$R/generated}
OUT=${GAMELIB_OUT:-$R/build/macos}
[ -f "$EXEFS/main" ] || { echo "no $EXEFS/main (the player's own game files)"; exit 1; }
[ -f "$EXEFS/sdk" ] || { echo "no $EXEFS/sdk (the player's own game files)"; exit 1; }

PY=$(command -v python3)
[ -x "$R/tools/venv/bin/python" ] && PY=$R/tools/venv/bin/python
if [ ! -f "$GEN/main/main_table.c" ] || [ ! -f "$GEN/sdk/sdk_table.c" ]; then
    echo "generating the game code into $GEN (this takes a while)"
    (cd tools && "$PY" gen.py sdk "$EXEFS/sdk" 0x7004000000 "$GEN/sdk" --hle ../runtime/hle/hle_symbols.txt --simd asm)
    (cd tools && "$PY" gen.py main "$EXEFS/main" 0x7000000000 "$GEN/main" --simd asm)
fi

# The files whose largest function has over 15,000 labels: compiled at -O0 by the Makefile (v1.6.0's four giant files
# took clang hours at -O1/-O2; the largest under it, 14.5k, compiles normally).
(cd "$GEN" && for f in main/*.c sdk/*.c subsdk*/*.c; do
    [ -f "$f" ] || continue
    awk -v f="$f" '/^[a-zA-Z].* f_[0-9a-f]+\(.*\) \{$/ {n = 0} /^L_[0-9a-f]+:/ {if (++n > 15000) {print f; exit}}' "$f"
done) > "$GEN/heavy.txt"
echo "heavy (at -O0): $(tr '\n' ' ' < "$GEN/heavy.txt")"

make B="$OUT" GEN="$GEN" gamelib
ls -la "$OUT/botwgame.dylib" "$OUT/botwgame.dylib.id"
