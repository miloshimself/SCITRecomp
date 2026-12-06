# SCITRecomp

Static recompilation of *Santa Claus in Trouble HD* (2020) running natively on Apple Silicon macOS with **Apple Metal**, **CoreAudio**, and **SDL2** — no Wine, CrossOver, Rosetta 2, or JIT.

![Santa Claus in Trouble HD running natively on Apple Silicon with Metal](docs/gameplay.png)

> **Bring Your Own Copy (BYOC):** This repository contains **zero** copyrighted game assets, binaries, or lifted C output. You must supply your own legal copy of the 2020 Windows release of *Santa Claus in Trouble HD*.

---

## Highlights

- **Native Apple Silicon Metal Renderer**: Runs at full **Retina resolution** (e.g. `3456×2234` / `3024×1964`) and **120 FPS ProMotion** (auto-matching your display's native pixel dimensions and refresh rate) with triple-buffered Metal VSync.
- **macOS Fullscreen & Game Mode**: Launches directly into a native macOS Fullscreen Space (with hover-accessible menu bar) when fullscreen is enabled, and opts into **macOS Game Mode** (`LSSupportsGameMode`) so CPU/GPU prioritization engages immediately.
- **Persistent In-Game Options**: Resolution, fullscreen, VSync, and audio volume choices in the in-game Options menu persist across restarts (`settings.ini`), alongside savegames (`savegame*.bin`) and user options (`useroptions.bin`).
- **Stutter-Free Performance**: Early parallel MSL shader pre-warming, persistent `MTLBinaryArchive` PSO & MSL disk caches, read-only `mmap` `.pak` I/O, lock-free `CRITICAL_SECTION` pooling, O(1) inline guest heap, `-O2` lifted code with native ARM64 CRT fast paths, and zero-copy background audio streaming.

---

## Architecture

| Component | Path | Description |
| --- | --- | --- |
| **Static x86-32 → C Recompiler** | `recompiler/` | PE32 loader & relocator, CFG + MSVC jump-table analyzer, x86-32 / x87 FPU / MMX / SSE / SSE2 → C11 lifter (`27,767` functions across `SantaClausInTrouble.exe`, `shaderMagic.dll`, and 4 PhysX 3.x DLLs) compiled at `-O2` with native ARM64 fast paths for hot CRT routines. |
| **Guest Memory & Call Bridge** | `runtime/guest_mem.cpp`, `runtime/thunk_bridge.cpp`, `runtime/cpu_ctx.hpp` | 4 GB flat guest address window, O(1) inline-header guest heap, cached read-only path stats, per-thread stacks/TEBs, PE runtime loader & IAT patcher, O(1) flat indirect-call dispatch & COM vtable thunks. |
| **Direct3D 9 & D3DX9 → Metal** | `runtime/d3d9_metal.mm`, `runtime/d3d9_shader_msl.cpp`, `runtime/d3dx9.mm` | Full `IDirect3D9` / `IDirect3DDevice9` implementation on HiDPI `CAMetalLayer`, automatic Retina resolution & high-refresh-rate (120 Hz+) mode detection, SM 1.1/2.0/3.0 bytecode → MSL compiler, runtime `D3DXAssembleShader`, header-only image probing, early parallel shader pre-warming, and persistent on-disk MSL + `MTLBinaryArchive` PSO caches. |
| **FMOD → CoreAudio** | `runtime/fmod_coreaudio.mm` | Native 44.1 kHz stereo float32 `AudioQueue` mixer, fast PCM WAV path, and persistent background audio worker with zero-copy guest handoff for `FMOD_CREATESTREAM` / MP3 tracks wired to the game's `.pak` filesystem callbacks. |
| **Win32, Input & Steamworks** | `runtime/win32_kernel.cpp`, `runtime/win32_user.cpp`, `runtime/input_sdl.cpp`, `runtime/steam_stub.cpp` | `mmap`-backed `.pak` file I/O, lock-free `CRITICAL_SECTION` pooling, exact 24 MHz QPC timing, native macOS Fullscreen Spaces & Game Mode windowing, disk-backed registry (`settings.ini`), DirectInput8 + XInput 1.3 via SDL2, and offline Steamworks COM interfaces (profile name, avatar, leaderboards). |

---

## Quick Install

You only need macOS on Apple Silicon (`arm64`), [Homebrew](https://brew.sh/), and your own copy of the 2020 Windows release of *Santa Claus in Trouble HD*.

```bash
git clone https://github.com/miloshimself/SCITRecomp.git
cd SCITRecomp
./install.sh
```

`install.sh` handles everything automatically:
1. Checks for Xcode Command Line Tools and installs `capstone` + `sdl2` via Homebrew if missing.
2. Auto-detects your `Santa Claus in Trouble` folder — or opens a native macOS Finder picker so you can select it.
3. Lifts the Windows binaries into native Apple Silicon code and builds **`Santa Claus in Trouble HD.app`** (complete with the original icon and bundled SDL2/SDL3 libraries — zero Homebrew runtime dependency).
4. Optionally bundles the game data inside the `.app` (fully self-contained) and installs it straight into `/Applications`.

You can also pass your game folder directly:

```bash
./install.sh "/path/to/Santa Claus in Trouble"
```

---

## Manual Build (Developers)

If you prefer running each build step yourself:

```bash
brew install capstone sdl2
cd SCITRecomp

# 1. Build the static recompiler
make recompiler

# 2. Lift all 6 x86-32 PE binaries into C11 shards under generated/
make lift GAME_DIR="/path/to/Santa Claus in Trouble"

# 3. Compile lifted shards (-O2) + native runtime (-O2) and link ARM64 Mach-O binary
make -j$(sysctl -n hw.ncpu) link

# 4. Run directly or package into a macOS .app bundle
make run
make app               # Lightweight BYOC .app (~45 MB; auto-finds game folder or opens a folder picker)
make app-standalone    # Self-contained .app with game data bundled inside Contents/Resources/GameData/
```

> **Tip:** For fast iteration while hacking on `recompiler/`, pass `GEN_OPT=-O0` to `make -j$(sysctl -n hw.ncpu) GEN_OPT=-O0 link`.

---

## Caches, Logs & Save Data

- **Save Data & Settings**: `~/Library/Application Support/SantaClausInTrouble/` (`savegame*.bin`, `useroptions.bin`, and `settings.ini` for persisted in-game Options) — stored outside the `.app` so saves and preferences survive rebuilds and signed bundles stay read-only.
- **Runtime Log**: `~/Library/Application Support/SantaClausInTrouble/log.txt` (overwritten fresh on each launch).
- **Custom Player Name** *(optional)*: Defaults to your macOS account name; to override it, create `~/Library/Application Support/SantaClausInTrouble/player_name.txt` with your desired name (or set `SCIT_PLAYER_NAME`).
- **Metal Shader & PSO Caches**: `~/Library/Caches/SantaClausInTroubleRecomp/` (`pso_cache.metallib` and `shaders_cache.metal`) — pre-warmed in parallel on startup and reused across runs to eliminate shader/PSO compilation stutters.

---

## Optional Environment Overrides

| Variable | Example | Description |
| --- | --- | --- |
| `SCIT_RES` | `SCIT_RES=2560x1600` | Override render resolution (defaults to native Retina display pixels, or your saved Options resolution). |
| `SCIT_UI_SCALE` | `SCIT_UI_SCALE=2.0` | Override 2D HUD/menu scale factor (`0.5`–`4.0`; defaults to automatic `2×` Retina/4K or `1080p`-proportioned scaling). |
| `SCIT_MAX_FPS` | `SCIT_MAX_FPS=120` | Override target FPS (`0` for uncapped; defaults to your display's native refresh rate). |
| `SCIT_VSYNC` | `SCIT_VSYNC=0` | Force Metal VSync (`displaySyncEnabled`) off (`0`) or on (`1`). |
| `SCIT_WINDOWED` | `SCIT_WINDOWED=1` | Force windowed mode at startup even if fullscreen is enabled. |
| `SCIT_PLAYER_NAME` | `SCIT_PLAYER_NAME="Santa"` | Override the displayed player profile name. |
| `SCIT_PROFILE_FRAMES` | `SCIT_PROFILE_FRAMES=1` | Print per-frame timing breakdowns for any frame over 20 ms to stderr. |
