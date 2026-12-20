#pragma once
#include "cpu_ctx.hpp"
#include "recomp_registry.h"
#include <cstdint>
#include <string>
#include <vector>

using ThunkHandler = void(*)(CpuCtx* ctx);

void thunk_bridge_init();
void register_import(const char* dll_lower, const char* func_name, ThunkHandler fn);
void register_import_ord(const char* dll_lower, uint16_t ordinal, ThunkHandler fn);
void thunk_bind_all_imports();
bool thunk_hook_guest_fn(uint32_t va, RecompFn wrapper, RecompFn* out_orig);

// Allocate a dynamic synthetic thunk VA (0x7F800000+) for COM vtable methods or GetProcAddress
uint32_t alloc_dynamic_thunk(const char* label, ThunkHandler fn);

// Build a guest COM vtable from a list of host method handlers
struct ComMethodDef {
    const char* name;
    ThunkHandler fn;
};
uint32_t build_com_vtable(const char* iface_name, const std::vector<ComMethodDef>& methods);

// Allocate a 16-byte guest COM object: [0]=vtable_va, [4..11]=host_ptr (64-bit)
uint32_t alloc_com_object(uint32_t vtable_va, void* host_ptr);
void*    com_get_host_ptr(uint32_t obj_va);

// Resolve a guest export or dynamic thunk for GetProcAddress
uint32_t runtime_get_proc_address(uint32_t hmodule, const char* name, uint16_t ordinal, bool is_ord);
uint32_t runtime_get_module_handle(const char* name_or_null);

// Calling convention helpers for thunk implementations
static inline uint32_t stack_arg(const CpuCtx* ctx, int idx) {
    return MEM32(ctx->esp + 4u + (uint32_t)(idx * 4));
}
static inline float stack_arg_f32(const CpuCtx* ctx, int idx) {
    return MEMF32(ctx->esp + 4u + (uint32_t)(idx * 4));
}
static inline uint64_t stack_arg_u64(const CpuCtx* ctx, int idx) {
    return MEM64(ctx->esp + 4u + (uint32_t)(idx * 4));
}
static inline void ret_stdcall(CpuCtx* ctx, int nargs, uint32_t eax_val) {
    ctx->eax = eax_val;
    ctx->esp += 4u + (uint32_t)(nargs * 4);
}
static inline void ret_cdecl(CpuCtx* ctx, uint32_t eax_val) {
    ctx->eax = eax_val;
    ctx->esp += 4u;
}

// Host -> Guest callback invocation helpers
uint32_t call_guest_stdcall(CpuCtx* ctx, uint32_t fn_va, const std::vector<uint32_t>& args);
uint32_t call_guest_cdecl(CpuCtx* ctx, uint32_t fn_va, const std::vector<uint32_t>& args);
uint32_t call_guest_thiscall(CpuCtx* ctx, uint32_t fn_va, uint32_t this_va, const std::vector<uint32_t>& args);

// Subsystem registration entry points
void register_win32_kernel();
void register_win32_user();
void register_steam_stubs();
void register_input_stubs();
void register_d3d9_stubs();
void register_d3dx9_stubs();
void register_fmod_stubs();
void register_mods_hooks();
void mods_install_macos_menu();
