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

## Requirements

- macOS on Apple Silicon (`arm64`) with Xcode Command Line Tools (`clang` / `clang++`)
- [Homebrew](https://brew.sh/) packages: `capstone` and `sdl2`

```bash
brew install capstone sdl2
```

---

## Build & Run

Place your original Windows game folder (`Santa Claus in Trouble/`) next to this repository (or pass its path via `GAME_DIR` / command-line argument):

```text
parent-dir/
├── Santa Claus in Trouble/   # Original Windows game files (read-only)
└── SCITRecomp/               # This repository
```

Then build and launch:

```bash
cd SCITRecomp

# 1. Build the static recompiler
make recompiler

# 2. Lift all 6 x86-32 PE binaries into C11 shards under generated/
make lift

# 3. Compile lifted shards (-O1) + native runtime (-O2) and link ARM64 Mach-O binary
make -j10 link

# 4. Run natively on Apple Silicon Metal!
make run
```

You can also run the built binary directly from anywhere inside the repo — it auto-detects `Santa Claus in Trouble/`, or accepts an explicit path:

```bash
./build/SantaClausInTrouble_arm64
./build/SantaClausInTrouble_arm64 "/path/to/Santa Claus in Trouble"
```

> **Tip:** For fast runtime-only iteration while hacking on `recompiler/`, pass `GEN_OPT=-O0` to `make -j10 GEN_OPT=-O0 link` (compiles the 70 lifted C shards in ~15 seconds instead of ~5 minutes at `-O1`).

---

## Caches & Save Data

- **Metal PSO Cache**: `~/Library/Caches/SantaClausInTroubleRecomp/pso_cache.metallib` (automatically saved and reused across runs to eliminate shader/PSO compilation stutters).
- **Save Data**: Stored inside the mapped local save directory without modifying original game `.pak` archives.
