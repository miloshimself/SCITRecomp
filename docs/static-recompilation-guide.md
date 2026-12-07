# How *Santa Claus in Trouble HD* Was Statically Recompiled to Native Apple Silicon

> **Audience**: Any software developer with basic programming experience (variables, functions, pointers, compiling C/C++). Every low-level systems concept—from PE32 executables and x86 registers to virtual memory, vtables, COM objects, and GPU shader translation—is explained from scratch.

---

## Table of Contents

1. [The Goal & Big Picture](#1-the-goal--big-picture)
2. [Core Concepts Explained From Scratch](#2-core-concepts-explained-from-scratch)
3. [Why 6 PE32 Binaries Worked Without DRM Hacks or a JIT](#3-why-6-pe32-binaries-worked-without-drm-hacks-or-a-jit)
4. [Phase 1 (Offline): The Static Recompiler (`recompiler/`)](#4-phase-1-offline-the-static-recompiler-recompiler)
5. [Phase 2 (Runtime): The 4 GB Guest Memory Sandbox](#5-phase-2-runtime-the-4-gb-guest-memory-sandbox)
6. [Phase 2 (Runtime): Calling Between Lifted Code and Native macOS Code](#6-phase-2-runtime-calling-between-lifted-code-and-native-macos-code)
7. [Phase 2 (Runtime): Replacing Windows APIs With Native macOS Backends](#7-phase-2-runtime-replacing-windows-apis-with-native-macos-backends)
8. [Step-by-Step Boot Trace: From Double-Click to 60 FPS](#8-step-by-step-boot-trace-from-double-click-to-60-fps)
9. [Packaging a Standalone macOS `.app` Bundle](#9-packaging-a-standalone-macos-app-bundle)
10. [Codebase Map & Glossary](#10-codebase-map--glossary)

---

## 1. The Goal & Big Picture

*Santa Claus in Trouble HD* (2020) was originally compiled for **32-bit Windows on x86 CPUs** using Direct3D 9 for graphics, FMOD for audio, NVIDIA PhysX for physics, DirectInput/XInput for controls, and Steam for platform services.

`SCITRecomp` runs this game **natively on 64-bit Apple Silicon (ARM64) macOS**:
- **No Windows OS or Virtual Machine**
- **No Wine / CrossOver / Rosetta 2**
- **No dynamic JIT (Just-In-Time) binary translator**
- **No modifications to the original game files or `.pak` assets**

### Static Recompilation vs. Other Approaches

| Approach | How It Works | Pros | Cons |
| :--- | :--- | :--- | :--- |
| **Interpreter** | Reads one x86 instruction at a time in a loop and simulates it in software. | Simple to build. | Very slow (10x–100x slower than native). |
| **Dynamic JIT** (e.g. Rosetta 2, QEMU, Box64) | Translates small chunks of x86 instructions into ARM64 *while the program is running*. | Works even on self-modifying or encrypted code. | Complex runtime compiler; warmup stutters; requires JIT memory permissions. |
| **Compatibility Layer** (e.g. Wine + DXVK/MoltenVK) | Runs x86 code (via JIT/Rosetta) and translates Windows OS & DirectX calls at runtime. | Generic—works on many games. | Extra translation layers, higher overhead, harder to integrate natively with macOS. |
| **Static Recompilation (`SCITRecomp`)** | Translates **100% of the x86 machine code into C source code once, offline**, then compiles that C code with `clang -O2` into a real ARM64 macOS executable. | **Zero JIT overhead**, full LLVM ARM64 optimization, debuggable C output, native Metal/CoreAudio/Cocoa integration, easy non-invasive modding. | Only works when the original binaries are unobfuscated and all executable code can be discovered ahead of time. |

### The Two-Phase Pipeline

```mermaid
flowchart TD
    subgraph P1["Phase 1: Offline Build Time (Runs Once)"]
        A["6 Original Windows PE32 Binaries\n(.exe + 5 .dll files)"] --> B["PE Loader & Relocator\n(pe_loader.cpp)"]
        B --> C["CFG & Jump-Table Analyzer\n(cfg_analyzer.cpp + Capstone)"]
        C --> D["x86-32 to C11 Lifter\n(x86_lifter.cpp)"]
        D --> E["70 Generated C Shards\n(27,767 functions) +\nrecomp_registry.c"]
        E --> F["clang -O2\nNative ARM64 Compilation"]
    end

    subgraph P2["Phase 2: Native macOS Runtime (Every Launch)"]
        F --> G["Single Native ARM64 Binary\n(SantaClausInTrouble_arm64)"]
        H["Hand-Written macOS Runtime\n(Metal, CoreAudio, SDL2, Win32)"] --> G
        G --> I["4 GB Guest Memory Sandbox\n(Loads raw data/.rdata/.data from PE32s)"]
        I --> J["Runs Lifted Game + PhysX\nDirectly on Apple Silicon CPU & Metal GPU"]
    end
```

Notice the key insight: **Phase 1 translates the *code*** (turning x86 instructions into ARM64 instructions via C), while **Phase 2 still loads the original PE32 files' *data*** (strings, floating-point constants, vtables, global variables) plus the `.pak` assets into a 4 GB memory sandbox.

---

## 2. Core Concepts Explained From Scratch

If you have never built an emulator, compiler, or reverse-engineering tool before, these six concepts explain everything that follows.

### 2.1 CPU Architectures: x86-32 vs. ARM64
A CPU executes tiny binary instructions (add two numbers, compare values, load from memory, jump to another instruction).
- **x86-32** (32-bit Intel/AMD, used by older Windows games) has:
  - 8 general-purpose 32-bit integer registers: `eax`, `ecx`, `edx`, `ebx`, `esp` (stack pointer), `ebp` (frame pointer), `esi`, `edi`.
  - A flags register (`EFLAGS`) storing single-bit results of math/comparisons: Carry (`CF`), Zero (`ZF`), Sign (`SF`), Overflow (`OF`), Parity (`PF`), Direction (`DF`).
  - An **x87 FPU** (a legacy 8-slot floating-point stack `ST(0)..ST(7)`).
  - **SSE/SSE2** vector registers (`xmm0..xmm7`, 128 bits each) used for fast float/double math.
  - **MMX** registers (`mm0..mm7`, 64 bits each).
- **ARM64** (Apple Silicon M1–M4) speaks a completely different machine language with 31 64-bit registers (`x0..x30`) and NEON vector registers. An ARM64 CPU cannot natively execute x86 bytes.

### 2.2 What Is a PE32 File (`.exe` / `.dll`)?
**PE32** (*Portable Executable, 32-bit*) is Windows's file format for executables (`.exe`) and shared libraries (`.dll`). Think of a PE32 file as a structured container divided into **sections**:
- **`.text`** — The compiled x86 machine code (functions).
- **`.rdata`** — Read-only data: string literals, floating-point constants, C++ vtables, and switch jump tables.
- **`.data`** — Writable global and static variables.
- **`.reloc`** — The **Base Relocation Table**. When a 32-bit binary assumes it will be loaded at memory address `0x10000000`, many instructions and data pointers hardcode addresses like `0x10045A20`. If the OS has to load that DLL at `0x14000000` instead, `.reloc` lists *every single 4-byte address in the file* that needs `+0x04000000` added to it!
- **Import Table & IAT (Import Address Table)** — Lists every external function the binary calls from *other* DLLs (e.g., `kernel32.dll!CreateFileA`, `d3d9.dll!Direct3DCreate9`). When Windows loads the binary, it fills each IAT slot with the real memory address of that function.
- **Export Table (EAT)** — Lists functions that a DLL makes available for other binaries to call (by name or numeric *ordinal*).

### 2.3 Virtual Memory & Pointer Width (32-bit vs. 64-bit)
In a 32-bit Windows game, **every pointer is 4 bytes (`uint32_t`)** and addresses range from `0x00000000` to `0xFFFFFFFF` (4 GB total). The game's compiled code bakes `sizeof(void*) == 4` into every struct offset, array stride, and linked list.

On 64-bit macOS, native pointers are **8 bytes (`uint64_t`)**. You cannot simply replace 32-bit pointers with 64-bit pointers without breaking every struct layout in the binary. Instead, we reserve a 4 GB block of memory at a 64-bit host address `g_mem_base`, and represent every guest 32-bit address `va` as:

```c
host_address = g_mem_base + (uint64_t)(uint32_t)va;
```

To the game, pointers are still 4-byte `uint32_t` integers—every struct layout stays **100% identical**!

### 2.4 Calling Conventions & the Call Stack
When function `A` calls function `B` in x86-32, both must agree on where arguments go, where the return value goes, and who cleans up the stack (`esp`):
- **`__cdecl`** (C default): Arguments are pushed right-to-left onto the stack (`esp` decreases by 4 per argument). Return value goes in `eax`. The **caller** adds back to `esp` after `B` returns.
- **`__stdcall`** (Win32 APIs & COM): Same stack layout, return value in `eax`, except the **callee** (`B`) pops its own arguments on return (`ret N`).
- **`__thiscall`** (MSVC C++ methods): The `this` object pointer goes in `ecx`, remaining arguments go on the stack, and the callee cleans the stack.

### 2.5 C++ Vtables & COM Objects
In C++, if a class has `virtual` methods, each object's very first 4 bytes (`[obj + 0]`) store a pointer to a **vtable**—a read-only array of function pointers. Calling `obj->Update()` compiles to:
1. Read `vtable = *(uint32_t*)obj`
2. Read `fn_ptr = *(uint32_t*)(vtable + slot * 4)`
3. Indirect call: `call fn_ptr` (with `ecx = obj`).

Microsoft's **COM** (*Component Object Model*)—used by Direct3D 9 (`IDirect3DDevice9`) and DirectInput 8 (`IDirectInputDevice8A`)—is literally just C++ objects whose interfaces are defined by a fixed vtable layout! That makes them surprisingly easy to implement natively in macOS C++ (see [Section 6.3](#63-synthetic-com-objects--vtables)).

### 2.6 Thunks & Shims
When lifted game code tries to call a Windows function like `kernel32.dll!CreateFileA`, we don't want to run Windows's kernel—we want to run our own macOS C++ function that opens a POSIX file. A **thunk** is a tiny bridge function that:
1. Reads the x86 guest arguments off `ctx->esp` (inside the 4 GB sandbox).
2. Executes native macOS code (POSIX, Metal, CoreAudio, SDL2).
3. Writes the return value into `ctx->eax` and advances `ctx->esp` according to the x86 calling convention.

---

## 3. Why 6 PE32 Binaries Worked Without DRM Hacks or a JIT

A natural question is: *why didn't this require breaking DRM or building a dynamic JIT?*

### 3.1 Clean, Unpacked, Unobfuscated Binaries
Many modern PC games wrap their `.exe` in packers or anti-tamper DRM (like Denuvo, VMProtect, or encrypted SteamStub) that decrypt machine code into RAM at runtime. Static recompilation cannot see code that doesn't exist until runtime.

*Santa Claus in Trouble HD*, however, ships as **six completely standard, unencrypted 32-bit MSVC PE32 binaries**:

| Module | Original Base | Relocated Guest Base | Image Size | Lifted Functions | Role |
| :--- | :--- | :--- | ---: | ---: | :--- |
| `SantaClausInTrouble.exe` | `0x00400000` | `0x00400000` | 3,824 KB (`0x3BC000`) | 11,505 | Main game engine, gameplay, AI, UI, rendering logic, audio manager |
| `shaderMagic.dll` | `0x10000000` | `0x10000000` | 2,424 KB (`0x25E000`) | 1,096 | Joymania's shader/material parser & effect system |
| `PhysXFoundation_32.dll` | `0x10000000` | `0x11000000` | 240 KB (`0x03C000`) | 1,095 | NVIDIA PhysX 3.x base allocators & math |
| `PhysXCommon_32.dll` | `0x10000000` | `0x12000000` | 1,920 KB (`0x1E0000`) | 3,462 | NVIDIA PhysX 3.x shared geometry & serialization |
| `PhysXCooking_32.dll` | `0x10000000` | `0x13000000` | 412 KB (`0x067000`) | 1,430 | NVIDIA PhysX 3.x collision mesh cooking |
| `PhysX_32.dll` | `0x10000000` | `0x14000000` | 2,340 KB (`0x249000`) | 9,179 | NVIDIA PhysX 3.x rigid-body & character physics engine |
| **Total** | | | **11,160 KB** | **27,767** | **100% statically lifted into native ARM64** |

Key properties that made static lifting possible:
1. **No self-modifying code**: Every executable instruction lives permanently in `.text`.
2. **Intact `.reloc` tables**: Every DLL (and even the `.exe`) preserved its base relocation table, allowing us to safely move the 5 DLLs (which all defaulted to `0x10000000`!) to non-overlapping addresses *and* giving us an exact roadmap of code pointers inside data sections.
3. **No SteamStub DRM**: The executable is not encrypted by Steam. It simply imports 11 regular C functions from `steam_api.dll` (e.g., `SteamAPI_Init`, `SteamInternal_ContextInit`, `SteamAPI_RunCallbacks`), which we replace cleanly with an offline native stub (`runtime/steam_stub.cpp`).

### 3.2 Choosing the Lifting Boundary (What We Lifted vs. What We Replaced)
You *never* want to lift Windows itself (`kernel32.dll`, `d3d9.dll`, `fmod.dll`) because those DLLs talk directly to Windows kernel drivers and hardware. Instead, you draw a crisp boundary:
- **Lift** game-specific and self-contained CPU libraries: the main `.exe`, `shaderMagic.dll`, and the 4 NVIDIA PhysX DLLs (which are pure C++ math/collision code with no GPU/audio dependencies).
- **Replace natively** every OS and hardware middleware DLL. Across all 6 lifted binaries, there are only **293 unique external imports** across 15 DLLs:

| External Windows DLL | Imports Used | Native macOS Replacement |
| :--- | ---: | :--- |
| `kernel32.dll` | 144 | POSIX files/threads/mutexes/timing + guest heap (`runtime/win32_kernel.cpp`) |
| `fmod.dll` + `fmodstudio.dll` | 57 | Custom 44.1 kHz 3D software mixer on CoreAudio (`runtime/fmod_coreaudio.mm`) |
| `user32.dll` + `gdi32.dll` + `shell32.dll` + `ole32.dll` + `userenv.dll` | 32 | SDL2 windowing/events + Cocoa menu bar (`runtime/win32_user.cpp`) |
| `ws2_32.dll` | 20 | Lightweight Winsock offline stubs (`runtime/win32_kernel.cpp`) |
| `d3dx9_43.dll` + `d3d9.dll` | 20 | Native Metal renderer + D3D9→MSL shader translator (`runtime/d3d9_metal.mm`, `d3dx9.mm`) |
| `steam_api.dll` | 11 | Offline native Steam API + user/stats stub (`runtime/steam_stub.cpp`) |
| `advapi32.dll` | 5 | Registry persisted to macOS `settings.ini` (`runtime/win32_user.cpp`) |
| `xinput1_3.dll` + `dinput8.dll` | 4 | SDL2 keyboard, mouse, and game controller (`runtime/input_sdl.cpp`) |
| **Total** | **293** | **100% bound (0 unbound)** |

Notice how remarkably compact the graphics API surface is: `d3d9.dll` has only **3** DLL exports imported (like `Direct3DCreate9`)—everything else flows through COM vtables on the returned `IDirect3D9` / `IDirect3DDevice9` objects!

---

## 4. Phase 1 (Offline): The Static Recompiler (`recompiler/`)

Running `make lift` builds `./build/scit_recomp` (~2,700 lines of C++17 using the [Capstone](https://www.capstone-engine.org/) x86 disassembly library) and executes four stages offline.

### 4.1 Stage 1 — PE32 Loading, Relocation & Import Patching (`recompiler/pe_loader.cpp`, `recompiler/main.cpp`)
1. **Virtual Image Layout**: For each of the 6 binaries, `load_pe_module()` parses the MZ/PE headers and copies every section (`.text`, `.rdata`, `.data`, etc.) into a memory buffer at its exact `VirtualAddress` offset.
2. **Base Relocation**: Notice in Section 3.1 that all 5 DLLs originally wanted base address `0x10000000`. If loaded together, they would collide! Because each DLL has a `.reloc` table, `pe_loader.cpp` relocates them to fixed, non-overlapping bases (`0x10000000`, `0x11000000`, `0x12000000`, `0x13000000`, `0x14000000`) by adding `delta = target_base - original_base` to every `IMAGE_REL_BASED_HIGHLOW` entry.
3. **Resolving Imports (`1,033` IAT slots patched)**:
   - **Cross-module imports** (e.g., `SantaClausInTrouble.exe` calling `PhysX_32.dll!PxCreateBasePhysics`): the recompiler looks up the target DLL's Export Table and writes the target function's exact relocated 32-bit VA (like `0x140A1230`) directly into the caller's IAT! At runtime, cross-DLL calls become plain, direct function calls.
   - **External OS/middleware imports** (the 293 Win32/D3D9/FMOD/Steam imports): the recompiler assigns each unique `dll!func` a **synthetic thunk address** starting at `0x7F000000` (`va = 0x7F000000 + id * 4`) and writes that synthetic VA into the IAT.
   - All 1,033 `(iat_va, resolved_va)` pairs are recorded in `generated/recomp_registry.c` so the runtime applies the exact same IAT patches when loading the raw PE32 images.

### 4.2 Stage 2 — Function Discovery & Control-Flow Graph Recovery (`recompiler/cfg_analyzer.cpp`)
This is the hardest challenge in static recompilation without a JIT: **you must find every single function and every switch-statement target *before* the game ever runs.** If you miss even one virtual method or callback, an indirect call at runtime will jump to an unknown address and crash.

How `cfg_analyzer.cpp` finds all **27,767 functions** reliably:

1. **Seed Entry Points**:
   - Each module's PE `AddressOfEntryPoint` (`WinMainCRTStartup` / `DllMain`).
   - Every function listed in each DLL's Export Table (`.edata`).
   - **Relocation-Guided Code Pointer Scan** (the secret weapon!): Every time MSVC stores a function pointer in a C++ vtable, a `static` callback table, a `try/catch` SEH handler, or a `crt` initializer array inside `.rdata`/`.data`, the linker emits a `.reloc` entry for that 4-byte slot. By scanning every relocated 32-bit value pointing inside `.text` (and checking that it points to a valid instruction/function prologue rather than the middle of an instruction), we discover virtually every vtable method and callback automatically!
2. **Recursive Disassembly Worklist**:
   - Starting from the seeds, Capstone disassembles basic blocks linearly until a terminator (`ret`, unconditional `jmp`, `int3`, `ud2`).
   - Every direct `call 0xXXXXXXXX` adds a new function seed to the worklist.
   - Every conditional jump (`je`, `jne`, `jl`, etc.) or internal `jmp` adds a basic block within the current function; a tail-call `jmp` to another function's entry is recognized and emitted as a tail call.
3. **Switch Jump-Table Recovery (`try_extract_jump_table`)**:
   - Compiled `switch` statements use indirect jumps like `jmp dword ptr [eax*4 + 0x0051A200]`.
   - `cfg_analyzer.cpp` detects this pattern, inspects the preceding `cmp reg, N` instruction to bound the table size, and validates each slot in `.rdata`/`.text` (requiring a valid `.reloc` entry pointing to code nearby).
   - It even handles MSVC's trickiest `memcpy`/`memset` tables: **0-based tables**, **1-based tables** (`eax = 1..3`), and **negative-indexed backward tables** (`ecx = -4..-1`)!
   - When lifting `jmp [reg*4 + table]`, the lifter emits a native C `switch (target_va)` jumping to `goto L_XXXXXXXX` labels inside the function—super fast and cleanly optimized by Clang!

### 4.3 Stage 3 — Lifting x86-32 Machine Code into C11 (`recompiler/x86_lifter.cpp`)
Instead of writing a custom ARM64 machine-code generator from scratch, `x86_lifter.cpp` translates every x86 instruction into **portable C11**. This gives us LLVM/Clang's entire world-class ARM64 optimizer (register allocation, dead flag elimination, inlining, instruction scheduling) for free!

Every lifted function takes a pointer to a `CpuCtx` struct (`runtime/cpu_ctx.hpp`):

```c
typedef struct CpuCtx {
    uint32_t eax, ecx, edx, ebx, esp, ebp, esi, edi; // 32-bit GPRs
    uint8_t  cf, zf, sf, of, pf, af, df;             // EFLAGS bits
    uint32_t fs_base;                                // Win32 TEB (FS:[0])
    double   fpu_st[8]; uint8_t fpu_top;             // x87 FPU stack
    uint16_t fpu_cw, fpu_sw;
    XmmReg   xmm[8];    uint32_t mxcsr;              // 128-bit SSE/SSE2
    uint64_t mm[8];                                  // 64-bit MMX
    uint32_t last_va;                                // Diagnostics
} CpuCtx;
```

#### Concrete Lifting Example (x86-32 → C11)
Here is how a typical 5-instruction x86 snippet is lifted into `generated/shard_*.c`:

**Original x86-32 assembly:**
```asm
push ebp
mov  ebp, esp
mov  eax, [ebp + 8]
add  eax, [ecx + 0x14]
pop  ebp
ret  4
```

**Generated C11 emitted by `x86_lifter.cpp`:**
```c
void sub_00412340(CpuCtx* ctx) {
    push32(ctx, ctx->ebp);
    ctx->ebp = ctx->esp;
    ctx->eax = MEM32(ctx->ebp + 0x00000008u);
    ctx->eax = op_add32(ctx, ctx->eax, MEM32(ctx->ecx + 0x00000014u));
    ctx->ebp = pop32(ctx);
    ctx->esp += 8u; // pop 4-byte return address + ret 4
    return;
}
```

Important subtleties handled by `cpu_ctx.hpp` and `x86_lifter.cpp`:
- **Unaligned Memory Access**: x86 allows reading a 32-bit `float` or `int` at any byte offset; ARM64/C UB rules require care. `cpu_ctx.hpp` defines `typedef uint32_t u32_u __attribute__((aligned(1)));` so Clang generates safe unaligned ARM64 loads/stores with zero overhead.
- **Exact Flag Semantics**: Helper functions (`op_add32`, `op_sub32`, `op_logic32`, `sse_comiss`, etc.) update `cf/zf/sf/of/pf` identically to x86. Because they are `static inline`, Clang's dead-store elimination automatically deletes every flag computation whose result isn't read before being overwritten!
- **x87 FPU & SSE/SSE2**: x87 stack pushes/pops (`fpu_push`, `fpu_pop`, `fsincos`, `fcomip`) map to `ctx->fpu_st[(fpu_top + i) & 7]`; SSE/SSE2 instructions map cleanly to operations on the `XmmReg` union.
- **Direct Calls vs. Indirect Calls**:
  - A direct call (`call 0x00409E80`) emits a plain C call: `push32(ctx, return_va); sub_00409E80(ctx);`.
  - A call to an IAT import slot (`call [0x0060A120]`) emits a direct thunk dispatch: `push32(ctx, return_va); recomp_thunk(ctx, thunk_id);`.
  - An indirect call (`call eax`, `call [edx + 0x10]`) emits: `push32(ctx, return_va); recomp_icall(ctx, target_va);`.
- **Sharding for Fast Parallel Builds**: All 27,767 functions are split evenly across **70 C files** (`generated/shard_000.c` through `generated/shard_069.c`) plus `generated/recomp_registry.c` so `make -j8` compiles them in parallel across all Apple Silicon cores.
  - *Real-world compiler note*: `shard_031.c` contains a 4.9 MB generated shader parser function from `shaderMagic.dll` whose huge basic-block graph triggers an LLVM `-O2` compile-time blowup; the `Makefile` compiles just `shard_031.o` at `-O1`, keeping full clean builds fast while all other 69 shards compile at `-O2 -fno-strict-aliasing`.

---

## 5. Phase 2 (Runtime): The 4 GB Guest Memory Sandbox

When the compiled ARM64 binary launches, `guest_mem_init()` (`runtime/guest_mem.cpp`) reserves a single contiguous **4 GB virtual address window** from macOS:

```c
void* base = mmap(nullptr, 4ULL << 30, PROT_NONE,
                  MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
g_mem_base = (uint8_t*)base;
```

Because `PROT_NONE` + `MAP_NORESERVE` only reserves *virtual address space* (not physical RAM), macOS allocates physical 16 KB pages lazily only for the slices we actually commit via `mprotect(..., PROT_READ | PROT_WRITE)`.

### Complete 4 GB Guest Memory Map

| Guest Virtual Address Range | Size | Purpose |
| :--- | :--- | :--- |
| `0x00000000 – 0x003FFFFF` | 4 MB | Unmapped guard zone (catches `NULL` pointer dereferences cleanly) |
| `0x00400000 – 0x007BC000` | 3.7 MB | `SantaClausInTrouble.exe` raw PE32 image (`.rdata`, `.data`, patched IAT) |
| `0x10000000 – 0x1025E000` | 2.4 MB | `shaderMagic.dll` relocated image |
| `0x11000000 – 0x1103C000` | 240 KB | `PhysXFoundation_32.dll` relocated image |
| `0x12000000 – 0x121E0000` | 1.9 MB | `PhysXCommon_32.dll` relocated image |
| `0x13000000 – 0x13067000` | 412 KB | `PhysXCooking_32.dll` relocated image |
| `0x14000000 – 0x14249000` | 2.3 MB | `PhysX_32.dll` relocated image |
| `0x20000000 – 0x5FFFFFFF` | 1 GB | **Guest Heap** (`HeapAlloc`, `VirtualAlloc`, `malloc`/`new` inside lifted CRT) |
| `0x60000000 – 0x7DFFFFFF` | ~480 MB | **Guest Thread Stacks & TEBs** (each thread gets its own 2 MB stack + 4 KB `FS:[0]` TEB) |
| `0x7E000000 – 0x7E3FFFFF` | 4 MB | **Static Guest Objects** (synthetic COM objects, COM vtables, scratch buffers) |
| `0x7F000000 – 0x7F7FFFFF` | 8 MB | **Static Import Thunk VAs** (`0x7F000000 + thunk_id * 4` for the 293 DLL imports) |
| `0x7F800000 – 0x7FFFFFFF` | 8 MB | **Dynamic Thunk VAs** (COM vtable methods & `GetProcAddress` thunks) |

### Why This Layout Works So Seamlessly
1. **Zero Pointer Translation Overhead**: Every memory read `MEM32(addr)` compiles on ARM64 to a single indexed load `[g_mem_base + w_addr]`—often just 1–2 CPU instructions.
2. **Fast O(1) Guest Heap Allocator**: PhysX and the game engine allocate/free thousands of small objects per second. `guest_mem.cpp` implements a thread-safe allocator with 16-byte inline headers (`HeapBlockHeader`) and power-of-2 size-class free lists up to 64 KB so allocations are O(1) without ever leaving the 32-bit address space.
3. **Real Windows Multithreading & `FS:[0]` TEB**: When the game calls `CreateThread`, `win32_kernel.cpp` spawns a real macOS `pthread`, allocates a fresh 2 MB guest stack + a 4 KB Thread Environment Block (TEB) in `0x60000000+`, initializes a thread-local `CpuCtx` with `ctx.fs_base = teb_va`, and enters the lifted guest thread function! MSVC Structured Exception Handling (`FS:[0]`) and Thread-Local Storage (`FS:[0x18]`) work out of the box.

---

## 6. Phase 2 (Runtime): Calling Between Lifted Code and Native macOS Code

### 6.1 O(1) Indirect Call Dispatch (`recomp_icall`)
In `runtime/thunk_bridge.cpp`, at startup we build one flat pointer array `RecompFn table[module.size]` per lifted module, mapping every function's entry VA directly to its compiled ARM64 C function pointer `sub_XXXXXXXX`.

Whenever lifted code executes an indirect call (`call eax`, a C++ virtual method, or a callback), `recomp_icall(ctx, target_va)` routes it in O(1) time based on the address range:

```mermaid
flowchart LR
    A["recomp_icall(ctx, target_va)"] --> B{"target_va range?"}
    B -- "< 0x7F000000\n(Inside 6 PE32 modules)" --> C["Flat table lookup:\nmd.table[va - md.base](ctx)\n-> Native ARM64 sub_XXXXXXXX"]
    B -- "0x7F000000 .. 0x7F7FFFFF\n(Static DLL Import)" --> D["recomp_thunk(ctx, id)\n-> Native macOS Win32/D3D9/FMOD/Steam stub"]
    B -- "0x7F800000 .. 0x7FFFFFFF\n(Dynamic COM / GetProcAddress)" --> E["g_dyn_handlers[idx](ctx)\n-> Native COM Method Handler"]
```

### 6.2 Host-to-Guest Callbacks
Sometimes *native macOS code* needs to call back *into* lifted x86 game code—for example:
- Calling `DllMain` for each of the 5 DLLs at boot
- Calling `WinMainCRTStartup` to start the game
- Calling the game's `WndProc` window callback
- Calling the game's custom PAK filesystem callbacks (`open`, `read`, `close`) from our CoreAudio FMOD engine, or `CALLBACK_END` when a sound finishes

`call_guest_stdcall(ctx, fn_va, args)` and `call_guest_cdecl(ctx, fn_va, args)` simply push the arguments onto `ctx->esp`, push a sentinel return address (`0xDEADC0DE`), and invoke `recomp_icall(ctx, fn_va)`! When the lifted function executes `return`, control returns cleanly back to our C++ host code.

### 6.3 Synthetic COM Objects & Vtables
How does lifted x86 code call `device->DrawIndexedPrimitive(...)` on our native Metal renderer?
1. `build_com_vtable("IDirect3DDevice9", methods)` allocates a guest vtable array in `0x7E000000+` and fills each slot with a dynamic thunk VA (`0x7F800000+`) bound to our native Objective-C++ handler (`d3d9_metal.mm`).
2. `alloc_com_object(vtable_va, host_ptr)` allocates a tiny 16-byte struct in guest memory:
   - `[obj + 0..3]` = `vtable_va` (32-bit guest pointer to the vtable)
   - `[obj + 4..11]` = `host_ptr` (our real 64-bit C++/Objective-C++ object pointer!)
3. When the lifted game calls `device->DrawIndexedPrimitive(...)`, it reads `[obj + 0]` (the vtable), jumps to slot `82`, hits `recomp_icall` → our Metal handler, calls `com_get_host_ptr(this_va)` to retrieve the real 64-bit `MetalD3D9Device*`, and encodes a native Metal draw call!

### 6.4 Bonus Superpower: Non-Invasive Guest Hooking (`thunk_hook_guest_fn`)
Because every virtual call and indirect call goes through the flat dispatch table `md.table[va - md.base]`, `thunk_hook_guest_fn(va, wrapper, &out_orig)` can intercept *any* virtual function in the original game in one line of code—without editing a single byte of the original `.exe`!

We used this exact mechanism for runtime fixes and mods:
1. **Fixing an Original Game Audio Bug** (`runtime/fmod_coreaudio.mm`): Hooked `Voice::Stop` (`0x005276D0`) to decrement `SoundResource::active_instances` so sound slots stop leaking across level loads and deaths.
2. **Non-Invasive Runtime Mods** (such as the experimental `first_person_pov` branch): Hooking `CGame::Update` (`0x00407C10`), `CameraTransform::GetMatrix` (`0x004576E0`), and `CGame::Render` (`0x004075D0`) lets us override the camera and hide Santa's 3D mesh without modifying a single byte of the original executable.

---

## 7. Phase 2 (Runtime): Replacing Windows APIs With Native macOS Backends

With the CPU instructions lifted to ARM64 and memory/calls bridged, all that remains is implementing the 5 OS/hardware subsystems natively on macOS.

### 7.1 Graphics: Direct3D 9 → Apple Metal (`d3d9_metal.mm`, `d3d9_shader_msl.cpp`, `d3dx9.mm`)
This is the largest subsystem (~4,750 lines):
- **D3D9 Binary Shader Bytecode → Metal Shading Language (MSL)**: Direct3D 9 games ship precompiled binary shaders (`vs_2_0`/`vs_3_0` and `ps_2_0`/`ps_3_0` token streams, plus `shaderMagic.dll` compiling effects via `D3DX`). `d3d9_shader_msl.cpp` parses every D3D9 shader opcode (`MOV`, `MAD`, `DP3`, `DP4`, `TEX`, `CMP`, `SLT`, `SINCOS`, `IF/ELSE/ENDIF`, etc.) and emits equivalent **Metal Shading Language (MSL)** vertex and fragment shaders!
- **Shader & Pipeline Caching + Early Pre-Warming**: Compiling MSL pipelines at runtime could cause first-frame hitches. `d3d9_metal.mm` persists compiled Metal binary PSOs to `~/Library/Caches/SantaClausInTroubleRecomp/pso_cache.metallib` and pre-warms cached MSL shaders in parallel on background threads *before* the game even boots (`d3d9_prewarm_shaders_early()`).
- **Textures, Geometry & Render States**: Implements D3D9 vertex buffers, index buffers, dynamic ring buffers, depth/stencil/blend/cull states, render-to-texture shadow/effect targets, and DDS/DXT1/DXT3/DXT5 texture formats natively on Metal.
- **Retina HiDPI UI Scaling**: Automatically scales the game's internal `UIDesktop` coordinates so menus, HUD counters, and logos stay crisp and properly proportioned at 4K/Retina resolutions while 3D rendering runs at full native pixel resolution.

### 7.2 Audio: FMOD 5 / Studio → CoreAudio (`fmod_coreaudio.mm`)
- Implements all 57 imported FMOD Core & FMOD Studio functions (`System`, `Sound`, `Channel`, `ChannelGroup`, `Studio::System`, etc.).
- **Guest PAK Integration**: The game does not load audio from loose files—it registers custom `open`/`read`/`close` callbacks (`FMOD_System_SetFileSystem`) that decompress assets out of `data_audio_win32.pak`. Our FMOD shim invokes those lifted guest callbacks via `call_guest_cdecl()` to read all 247 audio assets straight from the original `.pak`!
- **Native CoreAudio Mixer**: Decodes all 246 PCM WAV sound effects synchronously inline and decodes background music (`playlist01.mp3`) on a streaming AudioToolbox worker thread, mixing all active voices in real time into a 44.1 kHz stereo `float32` CoreAudio `AudioQueue` with full 3D stereo panning, linear/inverse distance rolloff, and channel-group volume control.

### 7.3 Input & Windowing: Win32 / DirectInput 8 / XInput → SDL2 & Cocoa (`win32_user.cpp`, `input_sdl.cpp`)
- **Window & Events**: Creates a native Metal-backed `SDL_Window` supporting macOS Fullscreen Spaces (activating macOS Game Mode automatically) and pumps SDL events into a simulated Win32 `PeekMessageA`/`GetMessageA` queue.
- **DirectInput 8 & XInput**: Translates SDL scancodes into DirectInput `DIK_*` key bytes, mouse motion into `DIMOUSESTATE` deltas, and SDL game controllers into XInput 1.3 structs.
- **Settings Persistence**: Intercepts `advapi32.dll` Windows Registry reads/writes (`RegQueryValueExA` / `RegSetValueExA`) and stores them in a human-readable file at `~/Library/Application Support/SantaClausInTrouble/settings.ini`.

### 7.4 Win32 Kernel & Filesystem (`win32_kernel.cpp`)
- Implements 144 `kernel32.dll` functions: file I/O (`CreateFileA`, `ReadFile`, `WriteFile`, `SetFilePointer`), directory enumeration (`FindFirstFileA`/`FindNextFileA`), timing (`QueryPerformanceCounter`, `timeGetTime`), memory (`VirtualAlloc`, `HeapAlloc`), threads, critical sections, events, and DLL/resource helpers.
- **Case-Insensitive Path Translation**: Windows paths are case-insensitive and use backslashes (`C:.\data_win32.pak`), whereas macOS paths use forward slashes and may be case-sensitive. `guest_mem.cpp` resolves Windows paths cleanly against `GameData` (read-only) and redirects writable files like `log.txt` and saves to `~/Library/Application Support/SantaClausInTrouble/`.

### 7.5 Steam API Stub (`steam_stub.cpp`)
- Implements the 11 `steam_api.dll` imports (`SteamAPI_Init`, `SteamAPI_RunCallbacks`, `SteamInternal_ContextInit`, etc.) and returns synthetic COM-style vtables for versioned Steam interfaces (`SteamClient020`, `SteamApps008`, `SteamUser021`, `SteamFriends017`, `SteamUserStats012`, `SteamUtils010`, `SteamRemoteStorage014`, `SteamNetworking006`), providing the local macOS username and English language mapping cleanly in offline mode.

---

## 8. Step-by-Step Boot Trace: From Double-Click to 60 FPS

Here is the exact sequence executed by `runtime/main.mm` every time you launch the app:

1. **Install Crash Diagnostics & Pre-Warm Shaders**: Sets up `SIGSEGV`/`SIGBUS` handlers (printing exact guest offsets) and kicks off background MSL shader pre-warming.
2. **Locate Original Game Assets**: Checks `Contents/Resources/GameData` inside the `.app` bundle (for standalone builds), `NSUserDefaults`, relative folders, or opens a native macOS `NSOpenPanel` folder picker.
3. **Reserve 4 GB Guest Memory & Load All 6 PE32 Modules**: `guest_mem_init()` reserves the 4 GB window; `guest_load_all_modules()` maps all 6 PE32 binaries to their relocated bases (`0x00400000`, `0x10000000..0x14000000`) and applies all **1,033 IAT patches**.
4. **Build Dispatch Tables & Bind 293 Imports**:
   - `thunk_bridge_init()` indexes all **27,767** lifted ARM64 functions into O(1) flat tables.
   - Each subsystem (`register_win32_kernel`, `win32_user`, `steam`, `input`, `d3d9`, `d3dx9`, `fmod`) registers its native C++/ObjC++ handlers and guest hooks.
   - `thunk_bind_all_imports()` binds **293 / 293** external imports (`0 unbound`).
5. **Allocate Main Guest Stack & `CpuCtx`**: Allocates a 2 MB guest stack + TEB in `0x60000000+` and initializes `CpuCtx` with x87/SSE defaults (`fpu_cw = 0x027F`, `mxcsr = 0x1F80`).
6. **Initialize All 5 Lifted DLLs (`DllMain` with `DLL_PROCESS_ATTACH = 1`)**:
   In strict dependency order:
   1. `PhysXFoundation_32.dll`
   2. `PhysXCommon_32.dll`
   3. `PhysXCooking_32.dll`
   4. `PhysX_32.dll`
   5. `shaderMagic.dll`
7. **Enter the Game**: Calls `SantaClausInTrouble.exe`'s entry point (`0x005C7133`, `WinMainCRTStartup`). From here, the game runs its own original C++ main loop—calling into lifted PhysX and `shaderMagic` at full native ARM64 speed, rendering via Metal, playing 3D audio via CoreAudio, and reading input via SDL2 at a locked 60 FPS!

---

## 9. Packaging a Standalone macOS `.app` Bundle

Running `make app-standalone` executes `scripts/build_app.sh` to turn the compiled executable into a self-contained double-clickable macOS application (`build/Santa Claus in Trouble HD.app`):

1. **Bundle Structure**: Creates `Contents/MacOS/`, `Contents/Frameworks/`, `Contents/Resources/`, and `Info.plist` (`NSHighResolutionCapable = true` for native Retina sharpness).
2. **Self-Contained Dylib Bundling**: Copies Homebrew's `libSDL2-2.0.0.dylib` and `libSDL3.dylib` into `Contents/Frameworks/` and rewrites their load paths using `install_name_tool` to `@executable_path/../Frameworks/...` so the `.app` works on any Apple Silicon Mac without Homebrew installed.
3. **Native macOS Icon Extraction (`scripts/extract_icon.py`)**: Parses the Windows PE32 `.rsrc` resource section inside `SantaClausInTrouble.exe` directly, extracts the original embedded Windows `.ico` icons, scales up to 1024×1024, and builds a native macOS `AppIcon.icns`.
4. **Game Data & Code Signing**: Copies the unmodified game files into `Contents/Resources/GameData` and ad-hoc signs the bundle with `codesign --force --deep --sign -` (verified with `codesign --verify --deep --strict`).

---

## 10. Codebase Map & Glossary

### Repository Map (`SCITRecomp/`)

| File | Lines | Responsibility |
| :--- | ---: | :--- |
| `recompiler/pe_loader.{hpp,cpp}` | 389 | Parses PE32 headers, sections, exports, imports, and applies `.reloc` base relocations |
| `recompiler/cfg_analyzer.{hpp,cpp}` | 496 | Discovers all 27,767 functions via Capstone + `.reloc` scanning + switch jump-table recovery |
| `recompiler/x86_lifter.{hpp,cpp}` | 1,673 | Lifts x86-32 / x87 / SSE / MMX instructions into portable C11 functions |
| `recompiler/main.cpp` | 260 | Orchestrates loading all 6 PE32s, resolving imports, and emitting 70 C shards + registry |
| `runtime/cpu_ctx.hpp` | 647 | `CpuCtx` struct, unaligned `MEM*` macros, flag helpers, x87/SSE/MMX inline operations |
| `runtime/guest_mem.{hpp,cpp}` | 642 | 4 GB `mmap` guest sandbox, O(1) size-class heap, thread stacks/TEBs, PE data loader, path mapping |
| `runtime/thunk_bridge.{hpp,cpp}` | 420 | O(1) `recomp_icall` dispatch, 293 import thunks, synthetic COM vtables, host→guest callbacks, guest hooks |
| `runtime/win32_kernel.cpp` | 1,513 | `kernel32.dll` (144 imports) & `ws2_32.dll` (20 imports) on POSIX/pthreads |
| `runtime/win32_user.cpp` | 605 | `user32`/`advapi32`/`gdi32`/`ole32`/`shell32` on SDL2 + persisted `settings.ini` |
| `runtime/d3d9_metal.mm` | 3,129 | Direct3D 9 COM device & rendering backend on Apple Metal + binary PSO cache + HiDPI UI scaling |
| `runtime/d3d9_shader_msl.cpp` | 1,170 | Direct3D 9 Shader Model 2/3 binary bytecode → Metal Shading Language (MSL) compiler |
| `runtime/d3dx9.mm` | 458 | `d3dx9_43.dll` math, texture loading (DDS/PNG/TGA/JPG), and shader assembly helpers |
| `runtime/fmod_coreaudio.mm` | 1,580 | FMOD 5 / Studio 3D mixer, PAK streaming, and `Voice::Stop` leak fix on CoreAudio / AudioToolbox |
| `runtime/input_sdl.cpp` | 310 | DirectInput 8 (keyboard/mouse) and XInput 1.3 (gamepad) on SDL2 |
| `runtime/steam_stub.cpp` | 558 | Offline native stub for `steam_api.dll` and versioned Steam interfaces |
| `runtime/main.mm` | 163 | Entry point: shader pre-warming, module loading, `DllMain` init, and `WinMainCRTStartup` |
| `scripts/build_app.sh` & `extract_icon.py` | 326 | Standalone macOS `.app` packager, dylib relocator, PE icon extractor, and code signer |

### Glossary

- **AOT (Ahead-Of-Time) Compilation**: Translating code completely during the build step before running the program, as opposed to JIT (translating during execution).
- **Base Relocation (`.reloc`)**: A table inside a PE file listing every hardcoded memory address that must be shifted when the binary is loaded at a different base address.
- **CFG (Control-Flow Graph)**: A map of all basic blocks (straight-line instruction sequences) and branches/jumps/calls inside a function.
- **COM (Component Object Model)**: Microsoft's binary interface standard where objects expose methods strictly through a C++ vtable pointer at offset `+0`.
- **IAT / EAT (Import / Export Address Table)**: PE tables listing the functions a binary imports from other DLLs (IAT) or exports for other binaries to call (EAT).
- **Lifting**: Translating low-level machine instructions (x86-32) upward into a higher-level intermediate representation (here, C11 source code).
- **MSL (Metal Shading Language)**: Apple's C++-based GPU shader language executed by Apple Silicon GPUs.
- **PE32**: 32-bit Windows Portable Executable format used by `.exe` and `.dll` files.
- **PSO (Pipeline State Object)**: A compiled Metal GPU render pipeline combining a vertex shader, fragment shader, and blend/depth state.
- **TEB (Thread Environment Block)**: A per-thread Windows structure pointed to by x86 segment register `FS:[0]`, used for exception handling (`SEH`) and thread-local storage.
- **Thunk**: A small adapter function bridging two different calling conventions or execution worlds (here, lifted 32-bit x86 guest code and native 64-bit ARM64 macOS host code).
- **VA (Virtual Address)**: A 32-bit memory address as seen by the guest program (e.g., `0x00407C10`).
- **Vtable (Virtual Method Table)**: A read-only array of function pointers used by C++ and COM to dispatch virtual method calls at runtime.
