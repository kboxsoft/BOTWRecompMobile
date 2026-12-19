# BOTWRecompMobile — macOS (Apple Silicon) build entry point.
#
# The Android build stays in android/ (Gradle + NDK); this Makefile never touches it. macOS and iOS share the
# cross-platform core; the Apple platform layer is runtime/platform/macos.c (+ darwin_common.h, posix_log.h) and the
# Metal backend arrives under runtime/nvn/metal/ in M1b. Until then `make` builds the runtime objects only.
#
#   make                     runtime objects for this Mac (Homebrew SDL3 / FFmpeg)
#   make runtime-objs        the same, explicitly
#   make deps-macos          SDL3 3.4.18 + LGPL FFmpeg 9.0.2 into build/deps-macos (for the shipped .app)
#   make app                 build the app (needs the Metal backend, M1b) and bundle it
#   make dmg                 build/dist/BOTW Recomp-<version>-macOS.dmg
#   make gen                 generate the game code from extracted/exefs (the player's own files)
#   make gamelib             botwgame.dylib from the generated code (no game code ships with the app)
#   make test-apple          Apple clang syntax check of every cross-platform source
#
# Ported from LASRecomp v0.6.2's Makefile (MIT, Copyright (c) 2026 Peiikai), keeping BOTWRecompMobile's file names,
# botwgame.dylib and the Android-first runtime's source list.
UNAME := $(shell uname -s)
ifeq ($(UNAME),Darwin)
PLATFORM ?= macos
else
PLATFORM ?= macos
endif

MACOS_MIN ?= 15.0
B         ?= build/macos
GEN       ?= generated
DEPS      ?=
MINFLAG   := $(if $(MACOS_MIN),-mmacosx-version-min=$(MACOS_MIN))
CC        := clang $(MINFLAG)
CXX       := clang++ $(MINFLAG)
IMGUI     := third_party/imgui
# BCML mods (.bnp, 7z archives: runtime/bnp_7z.c): the LZMA SDK's 7z reader (third_party/lzma, public domain), as
# android/botwrecompandroid/app/src/main/cpp/CMakeLists.txt builds it
LZMA      := third_party/lzma
LZMA_SRC  := $(addprefix $(LZMA)/,7zAlloc.c 7zArcIn.c 7zBuf.c 7zCrc.c 7zCrcOpt.c 7zDec.c 7zFile.c 7zStream.c \
                                    Bcj2.c Bra.c Bra86.c BraIA64.c CpuArch.c Delta.c Lzma2Dec.c LzmaDec.c)

# Homebrew for development builds; DEPS=<prefix> for the pinned libraries `make deps-macos` builds.
SDL       := $(or $(DEPS),/opt/homebrew/opt/sdl3)
FFMPEG    := $(or $(DEPS),/opt/homebrew/opt/ffmpeg)
EXE       := $(B)/botwrecomp
DEPINC    := -I$(SDL)/include -I$(FFMPEG)/include
LDFLAGS   := -L$(SDL)/lib -lSDL3 -Wl,-rpath,$(SDL)/lib -L$(FFMPEG)/lib -lavformat -lavcodec -lavutil -lswscale \
             -Wl,-rpath,$(FFMPEG)/lib -framework CoreFoundation -framework Foundation -framework Metal -framework MetalFX \
             -framework QuartzCore -framework AppKit -framework ImageIO -framework CoreGraphics \
             -framework UniformTypeIdentifiers -framework Security -framework CoreMedia -framework CoreVideo

GENFLAGS_BASE := -O2 -g0 -fno-strict-aliasing -Wno-return-type -Wno-unused-label -fvisibility=hidden \
                 -mllvm -disable-licm-promotion -Iruntime
GENFLAGS := $(GENFLAGS_BASE)

# The game code (built from the player's own files with `make gen`) is its own dylib, loaded at run time. It is never
# linked into the app (runtime/gamelib.h); the id keeps a stale library from loading.
GAMELIB   := $(B)/botwgame.dylib
GAMELIB_SRCS := tools/gen.py tools/lifter.py tools/analyze.py tools/nso.py tools/passes.py tools/patches.py \
                tools/simd_c.py tools/gamelib_entry.c runtime/hle/hle_symbols.txt \
                runtime/cpu.h runtime/simd.h runtime/simd_fp.h runtime/gamelib.h
GAMELIB_ID := $(shell (cat $(GAMELIB_SRCS); echo '$(GENFLAGS) --simd asm') | \
                    (shasum -a 256 2>/dev/null || sha256sum) | cut -c1-16)
# The id the app checks (runtime/gamelib.c: strcmp(t->id, GAMELIB_ID)) is the generator/flags hash alone: the game
# build must not suffix it, or every library would be rejected as "built for another version".
GAMELIB_FULL_ID := $(GAMELIB_ID)

GEN_SRC  := $(strip $(wildcard $(GEN)/main/*.c) $(wildcard $(GEN)/sdk/*.c) $(wildcard $(GEN)/subsdk*/*.c))
GEN_OBJ  := $(patsubst %.c,$(B)/obj/%.o,$(patsubst $(GEN)/%,%,$(GEN_SRC))) $(B)/obj/tools/gamelib_entry.o

# Benchmark scenes are Android/game 1.9.0 only (runtime/hle/benchmark*.c); the Metal backend is M1b.
RT_SRC   := $(wildcard runtime/*.c) $(wildcard runtime/hle/*.c) $(wildcard runtime/services/*.c) \
            $(wildcard runtime/nvn/*.c) $(wildcard runtime/nvn/maxwell/*.c) runtime/platform/macos.c
RT_SRC   := $(filter-out runtime/hle/benchmark.c runtime/hle/benchmark_trace.c,$(RT_SRC))
RT_HDRS  := $(wildcard runtime/*.h runtime/platform/*.h runtime/nvn/*.h runtime/nvn/maxwell/*.h runtime/nvn/metal/*.h \
                         runtime/hle/*.h runtime/services/*.h runtime/ui/*.h)
UI_SRC   := $(wildcard runtime/ui/*.mm)
BACKEND_SRC := $(wildcard runtime/nvn/metal/*.m)
RT_SRC += $(if $(BACKEND_SRC),runtime/nvn/metal/rqueue.c)
METAL_READY := $(if $(BACKEND_SRC),1,)

RT_OBJ      := $(patsubst runtime/%.cpp,$(B)/rt/%.o,$(patsubst runtime/%.c,$(B)/rt/%.o,$(RT_SRC)))
BACKEND_OBJ := $(patsubst runtime/%.m,$(B)/rt/%.o,$(BACKEND_SRC))
UI_OBJ      := $(patsubst runtime/%.mm,$(B)/rt/%.o,$(UI_SRC))
IMGUI_SRC   := $(IMGUI)/imgui.cpp $(IMGUI)/imgui_draw.cpp $(IMGUI)/imgui_tables.cpp $(IMGUI)/imgui_widgets.cpp \
               $(IMGUI)/backends/imgui_impl_sdl3.cpp
IMGUI_OBJ   := $(patsubst $(IMGUI)/%.cpp,$(B)/imgui/%.o,$(IMGUI_SRC)) $(B)/imgui/imgui_impl_metal.o
LZMA_OBJ    := $(patsubst $(LZMA)/%.c,$(B)/lzma/%.o,$(LZMA_SRC))
ifneq ($(METAL_READY),)
IMGUI_OBJ +=
endif

# no path of this machine in what ships: debug info and __FILE__ name the checkout as "."
PATHMAP := -ffile-prefix-map=$(CURDIR)=.
RTFLAGS := -O2 -g -fno-strict-aliasing -Wall -Wno-unused-function -Iruntime -Iruntime/nvn $(DEPINC) $(PATHMAP)
CXXFLAGS := -O2 -g -std=c++17 -I$(IMGUI) -I$(IMGUI)/backends -Iruntime -Iruntime/nvn $(DEPINC) $(PATHMAP)
UIFLAGS := -fobjc-arc

ifeq ($(METAL_READY),)
# M1b: runtime/nvn/metal/metal.m + renderer.m + rqueue.c are not ported yet. Compile-only until then.
all: runtime-objs
else
all: $(EXE) $(if $(GEN_SRC),$(GAMELIB))
endif

$(B)/obj/%.o: $(GEN)/%.c runtime/cpu.h runtime/simd.h runtime/simd_fp.h
	@mkdir -p $(dir $@)
	@$(CC) $(GENFLAGS) -c $< -o $@

# Files whose largest function has over 15,000 labels (the generator's heavy.txt, as android/build_gamelib.sh):
# -O0, as -O1/-O2 spent hours on them.
define HEAVY_O0
$(B)/obj/$(patsubst %.c,%.o,$(1)): GENFLAGS += -O0
endef
$(foreach f,$(shell cat $(GEN)/heavy.txt 2>/dev/null),$(eval $(call HEAVY_O0,$(f))))

$(B)/obj/tools/gamelib_entry.o: tools/gamelib_entry.c $(GAMELIB_SRCS) $(wildcard $(GEN)/main/main_build_id.txt)
	@mkdir -p $(dir $@)
	$(CC) $(GENFLAGS) -DGAMELIB_ID='"$(GAMELIB_FULL_ID)"' -c $< -o $@

$(B)/rt/gamelib.o: $(GAMELIB_SRCS)
$(B)/rt/gamelib.o: RTFLAGS += -DGAMELIB_ID='"$(GAMELIB_ID)"'
# The start screen's in-process build of the game code (runtime/gamebuild.c) needs the same flags as this Makefile.
$(B)/rt/gamebuild.o: $(GAMELIB_SRCS) Makefile
$(B)/rt/gamebuild.o: RTFLAGS += -DGAMELIB_ID='"$(GAMELIB_ID)"' \
                               -DGAMELIB_CFLAGS='"$(strip $(filter-out -Iruntime,$(GENFLAGS)))"' \
                               -DGAMELIB_SHARED='"-dynamiclib -undefined dynamic_lookup"'

$(B)/rt/%.o: runtime/%.c $(RT_HDRS)
	@mkdir -p $(dir $@)
	$(CC) $(RTFLAGS) -c $< -o $@

$(B)/rt/bnp_7z.o: RTFLAGS += -I$(LZMA)

$(B)/lzma/%.o: $(LZMA)/%.c
	@mkdir -p $(dir $@)
	$(CC) $(RTFLAGS) -I$(LZMA) -c $< -o $@

# SMAA (third_party/smaa, MIT): the reference shader as a C string for runtime/nvn/smaa_data.c.
$(B)/inc/smaa_hlsl.inc: third_party/smaa/SMAA.hlsl
	@mkdir -p $(dir $@)
	LC_ALL=C tr -d '\r' < $< | LC_ALL=C tr '\200-\377' '?' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/^/"/' -e 's/$$/\\n"/' > $@
$(B)/rt/nvn/smaa_data.o: $(B)/inc/smaa_hlsl.inc
$(B)/rt/nvn/smaa_data.o: RTFLAGS += -I$(B)/inc -Ithird_party/smaa/Textures

$(B)/rt/%.o: runtime/%.cpp $(RT_HDRS)
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(B)/rt/%.o: runtime/%.m $(RT_HDRS)
	@mkdir -p $(dir $@)
	$(CC) $(RTFLAGS) -fobjc-arc -c $< -o $@

$(B)/rt/ui/%.o: runtime/ui/%.mm $(RT_HDRS)
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) $(UIFLAGS) -c $< -o $@

$(B)/imgui/%.o: $(IMGUI)/%.cpp
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(B)/imgui/imgui_impl_metal.o: $(IMGUI)/backends/imgui_impl_metal.mm
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) $(UIFLAGS) -c $< -o $@

# linked to a temp file, then renamed over: a copy of the game still running keeps its (old) file.
$(EXE): $(RT_OBJ) $(BACKEND_OBJ) $(UI_OBJ) $(IMGUI_OBJ) $(LZMA_OBJ)
	@mkdir -p $(dir $@)link
	$(CXX) -o $(dir $@)link/$(notdir $@) $^ $(LDFLAGS)
	mv -f $(dir $@)link/$(notdir $@) $@

GAMELIB_LDFLAGS := -dynamiclib -undefined dynamic_lookup -install_name @rpath/botwgame.dylib
# The library needs no runtime symbols at link time (-undefined dynamic_lookup): it can be built before the app.
$(GAMELIB): $(GEN_OBJ)
	$(CC) $(GAMELIB_LDFLAGS) -o $@.tmp $^
	mv -f $@.tmp $@
	echo $(GAMELIB_FULL_ID) > $@.id

PY := $(firstword $(wildcard tools/venv/bin/python) $(wildcard tools/venv/bin/python3) $(shell command -v python3 2>/dev/null))
gen:
	@[ -f extracted/exefs/sdk ] || { echo "no extracted/exefs (game files) — copy the player's own dump first"; exit 1; }
	cd tools && ../$(PY) gen.py sdk ../extracted/exefs/sdk 0x7004000000 ../$(GEN)/sdk --hle ../runtime/hle/hle_symbols.txt --simd asm
	cd tools && ../$(PY) gen.py main ../extracted/exefs/main 0x7000000000 ../$(GEN)/main --simd asm

# Runtime objects only (no generated game code, no link): the M1a-2 compile check. `METAL_READY` empty today.
runtime-objs: $(RT_OBJ) $(BACKEND_OBJ) $(UI_OBJ) $(LZMA_OBJ)

deps-macos:
	MACOS_MIN=$(MACOS_MIN) DEPS=$(CURDIR)/build/deps-macos apple/deps/build_deps_macos.sh

IOS_MIN ?= 16.4
deps-ios:
	IOS_MIN=$(IOS_MIN) apple/deps/build_deps_ios.sh

# apple/ios/build_ios.sh EXEFS=<folder with main/sdk/...>  (the player's own game files)
ios-gamelib:
	@[ -n "$(EXEFS)" ] || { echo "EXEFS=<exefs folder> (main/sdk/...)"; exit 1; }
	IOS_MIN=$(IOS_MIN) apple/ios/build_ios.sh "$(EXEFS)"

ipa:
	IOS_MIN=$(IOS_MIN) apple/ios/bundle_ios.sh

APP_B := build/mac15
app:
	@[ -f build/deps-macos/lib/libSDL3.0.dylib ] || { echo "make deps-macos first"; exit 1; }
	@[ -n "$(METAL_READY)" ] || { echo "the Metal backend is not ported yet (M1b: runtime/nvn/metal/)"; exit 1; }
	$(MAKE) B=$(APP_B) DEPS=$(CURDIR)/build/deps-macos $(APP_B)/botwrecomp
	MACOS_MIN=$(MACOS_MIN) DEPS=$(CURDIR)/build/deps-macos apple/macos/bundle_macos.sh $(APP_B)/botwrecomp

dmg: app
	apple/macos/make_dmg.sh

ifeq ($(GEN_SRC),)
gamelib:
	@echo "no generated game code in $(GEN) — run apple/macos/build_gamelib.sh <exefs folder>"; false
else
gamelib: $(GAMELIB)
endif

# Run from this checkout (docs/MACOS-RUN.md): the game files live in v<version>/extracted/.
run:
	tools/run_macos_game.sh

run-play:
	tools/run_macos_game.sh --play

test-apple:
	tools/test_apple_compile.sh

test-msl:
	tools/test_msl_paths.sh

test-ios:
	tools/test_ios_compile.sh

test-ios-packaging:
	tools/test_ios_packaging.sh

# M2b-1: BC1-BC7 -> ASTC/plain texture fallback for GPUs without hardware BC (A14-A16 iPhone/iPad).
test-bc:
	tools/test_bc_fallback.sh
	tools/test_metal_bc_upload.sh

.PHONY: all gen gamelib runtime-objs deps-macos app dmg run run-play test-apple test-msl test-ios test-ios-packaging test-bc deps-ios ios-gamelib ipa
