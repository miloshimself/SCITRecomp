# SCITRecomp

Static recompilation of *Santa Claus in Trouble HD* (2020) running natively on Apple Silicon macOS with **Apple Metal**, **CoreAudio**, and **SDL2** — no Wine, CrossOver, Rosetta 2, or JIT.

![Santa Claus in Trouble HD running natively on Apple Silicon with Metal](docs/gameplay.png)

> **Bring Your Own Copy (BYOC):** This repository contains **zero** copyrighted game assets, binaries, or lifted C output. You must supply your own legal copy of the 2020 Windows release of *Santa Claus in Trouble HD*.

---

## Architecture

| Component | Path | Description |
| --- | --- | --- |
| **Static x86-32 → C Recompiler** | `recompiler/` | PE32 loader & relocator, CFG + MSVC jump-table analyzer, x86-32 / x87 FPU / MMX / SSE / SSE2 → C11 lifter (`27,767` functions across `SantaClausInTrouble.exe`, `shaderMagic.dll`, and 4 PhysX 3.x DLLs). |
| **Guest Memory & Call Bridge** | `runtime/guest_mem.cpp`, `runtime/thunk_bridge.cpp`, `runtime/cpu_ctx.hpp` | 4 GB flat guest address window, O(1) power-of-2 bucketed guest heap, per-thread stacks/TEBs, PE runtime loader & IAT patcher, O(1) flat indirect-call dispatch & COM vtable thunks. |
| **Direct3D 9 & D3DX9 → Metal** | `runtime/d3d9_metal.mm`, `runtime/d3d9_shader_msl.cpp`, `runtime/d3dx9.mm` | Full `IDirect3D9` / `IDirect3DDevice9` implementation on `CAMetalLayer`, SM 1.1/2.0/3.0 binary bytecode → MSL compiler, runtime D3D9 shader text assembler (`D3DXAssembleShader` for `shaderMagic.dll`), DDS/BC1–BC3 upload, alpha test, separate alpha blend, and persistent on-disk `MTLBinaryArchive` PSO cache. |
| **FMOD → CoreAudio** | `runtime/fmod_coreaudio.mm` | Native 44.1 kHz stereo float32 `AudioQueue` mixer, fast PCM WAV path, and async background streaming decoder for `FMOD_CREATESTREAM` / MP3 tracks wired to the game's `.pak` filesystem callbacks. |
| **Win32, Input & Steamworks** | `runtime/win32_kernel.cpp`, `runtime/win32_user.cpp`, `runtime/input_sdl.cpp`, `runtime/steam_stub.cpp` | POSIX file I/O & threading, SDL2 Metal windowing with display-fit & mouse scaling, DirectInput8 + XInput 1.3 via SDL2, and offline Steamworks COM interfaces. |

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

# 3. Compile lifted shards (-O1) + native runtime (-O2) and link ARM64 Mach-O binary
make -j$(sysctl -n hw.ncpu) link

# 4. Run directly or package into a macOS .app bundle
make run
make app               # Lightweight BYOC .app (~45 MB; auto-finds game folder or opens a folder picker)
make app-standalone    # Self-contained .app with game data bundled inside Contents/Resources/GameData/
```

> **Tip:** For fast iteration while hacking on `recompiler/`, pass `GEN_OPT=-O0` to `make -j$(sysctl -n hw.ncpu) GEN_OPT=-O0 link`.

---

## Caches, Logs & Save Data

- **Save Data & Settings**: `~/Library/Application Support/SantaClausInTrouble/` (`savegame*.bin`, `useroptions.bin`) — stored outside the `.app` so saves survive rebuilds and signed bundles stay read-only.
- **Runtime Log**: `~/Library/Application Support/SantaClausInTrouble/log.txt` (overwritten fresh on each launch).
- **Custom Player Name** *(optional)*: Defaults to your macOS account name; to override it, create `~/Library/Application Support/SantaClausInTrouble/player_name.txt` with your desired name (or set `SCIT_PLAYER_NAME`).
- **Metal PSO Cache**: `~/Library/Caches/SantaClausInTroubleRecomp/pso_cache.metallib` (automatically saved and reused across runs to eliminate shader/PSO compilation stutters).
