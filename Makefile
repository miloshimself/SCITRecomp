CXX      = clang++
CC       = clang
BREW_PREFIX ?= $(shell brew --prefix 2>/dev/null || echo /opt/homebrew)
CAPSTONE_CFLAGS = -I$(BREW_PREFIX)/opt/capstone/include -I$(BREW_PREFIX)/include
CAPSTONE_LIBS   = -L$(BREW_PREFIX)/opt/capstone/lib -L$(BREW_PREFIX)/lib -lcapstone
SDL2_CFLAGS     = -I$(BREW_PREFIX)/include/SDL2 -I$(BREW_PREFIX)/opt/sdl2/include/SDL2 -I$(BREW_PREFIX)/opt/sdl2-compat/include/SDL2 -D_THREAD_SAFE
SDL2_LIBS       = -L$(BREW_PREFIX)/lib -lSDL2

FRAMEWORKS = -framework Cocoa -framework Metal -framework QuartzCore -framework AudioToolbox -framework CoreAudio -framework ImageIO -framework CoreGraphics -framework CoreFoundation

GAME_DIR ?= ../Santa Claus in Trouble

RECOMP_SRCS = recompiler/pe_loader.cpp recompiler/cfg_analyzer.cpp recompiler/x86_lifter.cpp recompiler/main.cpp
RT_CPP_SRCS = runtime/guest_mem.cpp runtime/thunk_bridge.cpp runtime/win32_kernel.cpp runtime/win32_user.cpp runtime/steam_stub.cpp runtime/input_sdl.cpp runtime/d3d9_shader_msl.cpp
RT_MM_SRCS  = runtime/d3d9_metal.mm runtime/d3dx9.mm runtime/fmod_coreaudio.mm runtime/main.mm

RT_OBJS = $(patsubst runtime/%.cpp,build/rt_obj/%.o,$(RT_CPP_SRCS)) $(patsubst runtime/%.mm,build/rt_obj/%.o,$(RT_MM_SRCS))
GEN_SRCS = $(wildcard generated/shard_*.c) generated/recomp_registry.c
GEN_OBJS = $(patsubst generated/%.c,build/gen_obj/%.o,$(GEN_SRCS))

.PHONY: all recompiler lift runtime link run app app-standalone ios-project ios clean

all: link

recompiler: build/scit_recomp

build/scit_recomp: $(RECOMP_SRCS)
	@mkdir -p build
	$(CXX) -O2 -std=c++17 -Wall -Wextra -Wno-unused-parameter -Wno-unused-function $(RECOMP_SRCS) $(CAPSTONE_CFLAGS) $(CAPSTONE_LIBS) -o $@

lift: build/scit_recomp
	./build/scit_recomp "$(GAME_DIR)" generated

RT_HDRS = $(wildcard runtime/*.hpp runtime/*.h)

build/rt_obj/%.o: runtime/%.cpp $(RT_HDRS)
	@mkdir -p build/rt_obj
	$(CXX) -O2 -std=c++17 -Wall -Wextra -Wno-unused-parameter $(SDL2_CFLAGS) -c $< -o $@

build/rt_obj/%.o: runtime/%.mm $(RT_HDRS)
	@mkdir -p build/rt_obj
	$(CXX) -O2 -std=c++17 -fobjc-arc -Wall -Wextra -Wno-unused-parameter $(SDL2_CFLAGS) -c $< -o $@

GEN_OPT ?= -O2 -fno-strict-aliasing

# shard_031.c contains a 4.9MB generated parser from shaderMagic.dll that hits an LLVM -O2 compile-time blowup
build/gen_obj/shard_031.o: GEN_OPT = -O1 -fno-strict-aliasing

build/gen_obj/%.o: generated/%.c
	@mkdir -p build/gen_obj
	$(CC) $(GEN_OPT) -std=c11 -Wno-unused-label -Wno-unused-variable -c $< -o $@

link: build/SantaClausInTrouble_arm64

build/SantaClausInTrouble_arm64: $(RT_OBJS) $(GEN_OBJS)
	@mkdir -p build
	$(CXX) -O2 $(RT_OBJS) $(GEN_OBJS) $(SDL2_LIBS) $(FRAMEWORKS) -lpthread -o $@

run: build/SantaClausInTrouble_arm64
	./build/SantaClausInTrouble_arm64 "$(GAME_DIR)"

app: build/SantaClausInTrouble_arm64
	./scripts/build_app.sh build/SantaClausInTrouble_arm64 "$(GAME_DIR)" "build/Santa Claus in Trouble HD.app"

app-standalone: build/SantaClausInTrouble_arm64
	./scripts/build_app.sh build/SantaClausInTrouble_arm64 "$(GAME_DIR)" "build/Santa Claus in Trouble HD.app" --standalone

ios-project:
	python3 scripts/generate_ios_xcodeproj.py

ios: ios-project
	DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
		-project ios/SCITRecomp.xcodeproj \
		-scheme SCITRecomp \
		-sdk iphoneos \
		-configuration Release \
		-derivedDataPath build/ios_derived \
		CODE_SIGNING_ALLOWED=NO \
		build

clean:
	rm -rf build generated
