#include "thunk_bridge.hpp"
#include "guest_mem.hpp"
#include <mach/mach_time.h>
#include <execinfo.h>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <cctype>
#include <mutex>
#include <unordered_map>
#include <vector>

static std::string lower_s(const char* s) {
    if (!s) return "";
    std::string r(s);
    for (char& c : r) c = (char)std::tolower((unsigned char)c);
    return r;
}

// Fast flat dispatch tables per module
struct ModuleDispatch {
    uint32_t base;
    uint32_t size;
    std::vector<RecompFn> table;
};
static std::vector<ModuleDispatch> g_mod_dispatch;

// Import thunk dispatch (1-based thunk_id -> handler)
static std::vector<ThunkHandler> g_import_handlers;
static std::vector<std::string>  g_import_names;

// Dynamic thunk dispatch (0x7F800000 + idx*4 -> handler)
static constexpr uint32_t kDynThunkBase = 0x7F800000u;
static std::mutex g_dyn_mtx;
static std::vector<ThunkHandler> g_dyn_handlers;
static std::vector<std::string>  g_dyn_names;

// Registered import maps
static std::unordered_map<std::string, ThunkHandler> g_reg_by_name;
static std::unordered_map<std::string, ThunkHandler> g_reg_by_ord;
static std::unordered_map<std::string, uint32_t>     g_dynamic_import_va;

static void default_unimpl_thunk(CpuCtx* ctx, uint32_t id) {
    static std::mutex log_mtx;
    static std::unordered_map<uint32_t, int> logged;
    std::lock_guard<std::mutex> lk(log_mtx);
    if (logged[id]++ < 3) {
        const char* nm = (id < g_import_names.size()) ? g_import_names[id].c_str() : "?";
        std::fprintf(stderr, "[UNIMPL IMPORT] id=%u %s (esp=0x%08x ret=0x%08x)\n",
                     id, nm, ctx->esp, MEM32(ctx->esp));
    }
    ret_stdcall(ctx, 0, 0);
}

void thunk_bridge_init() {
    g_mod_dispatch.resize(g_recomp_module_count);
    for (uint32_t i = 0; i < g_recomp_module_count; i++) {
        g_mod_dispatch[i].base = g_recomp_modules[i].target_base;
        g_mod_dispatch[i].size = g_recomp_modules[i].size_of_image;
        g_mod_dispatch[i].table.assign(g_recomp_modules[i].size_of_image, nullptr);
    }
    size_t mapped = 0;
    for (uint32_t i = 0; i < g_recomp_func_count; i++) {
        uint32_t va = g_recomp_funcs[i].va;
        for (auto& md : g_mod_dispatch) {
            if (va >= md.base && va < md.base + md.size) {
                md.table[va - md.base] = g_recomp_funcs[i].fn;
                mapped++;
                break;
            }
        }
    }
    std::printf("[bridge] Indexed %zu functions across %u modules\n", mapped, g_recomp_module_count);

    g_import_handlers.assign(g_recomp_thunk_count + 1, nullptr);
    g_import_names.resize(g_recomp_thunk_count + 1);
    g_dyn_handlers.reserve(4096);
    g_dyn_names.reserve(4096);
    for (uint32_t i = 0; i < g_recomp_thunk_count; i++) {
        const auto& t = g_recomp_thunks[i];
        std::string label = std::string(t.dll_name) + "!" +
            (t.is_ordinal ? ("#" + std::to_string(t.ordinal)) : std::string(t.func_name));
        g_import_names[t.id] = label;
    }
}

bool thunk_hook_guest_fn(uint32_t va, RecompFn wrapper, RecompFn* out_orig) {
    for (auto& md : g_mod_dispatch) {
        if (va >= md.base && va < md.base + md.size) {
            RecompFn prev = md.table[va - md.base];
            if (!prev) return false;
            if (out_orig) *out_orig = prev;
            md.table[va - md.base] = wrapper;
            return true;
        }
    }
    return false;
}

void register_import(const char* dll_lower, const char* func_name, ThunkHandler fn) {
    std::string key = lower_s(dll_lower) + "!" + std::string(func_name);
    g_reg_by_name[key] = fn;
}

void register_import_ord(const char* dll_lower, uint16_t ordinal, ThunkHandler fn) {
    std::string key = lower_s(dll_lower) + "!#" + std::to_string(ordinal);
    g_reg_by_ord[key] = fn;
}

void thunk_bind_all_imports() {
    size_t bound = 0, unbound = 0;
    for (uint32_t i = 0; i < g_recomp_thunk_count; i++) {
        const auto& t = g_recomp_thunks[i];
        ThunkHandler h = nullptr;
        if (t.is_ordinal) {
            std::string key = std::string(t.dll_name) + "!#" + std::to_string(t.ordinal);
            auto it = g_reg_by_ord.find(key);
            if (it != g_reg_by_ord.end()) h = it->second;
        } else {
            std::string key = std::string(t.dll_name) + "!" + std::string(t.func_name);
            auto it = g_reg_by_name.find(key);
            if (it != g_reg_by_name.end()) h = it->second;
        }
        g_import_handlers[t.id] = h;
        if (h) bound++;
        else {
            unbound++;
            std::fprintf(stderr, "[bridge] UNBOUND import #%u: %s\n", t.id, g_import_names[t.id].c_str());
        }
    }
    std::printf("[bridge] Bound %zu / %u external imports (%zu unbound)\n", bound, g_recomp_thunk_count, unbound);
}

uint32_t alloc_dynamic_thunk(const char* label, ThunkHandler fn) {
    std::lock_guard<std::mutex> lk(g_dyn_mtx);
    uint32_t idx = (uint32_t)g_dyn_handlers.size();
    g_dyn_handlers.push_back(fn);
    g_dyn_names.push_back(label ? label : "dyn");
    return kDynThunkBase + idx * 4u;
}

uint32_t build_com_vtable(const char* iface_name, const std::vector<ComMethodDef>& methods) {
    uint32_t vt_va = guest_alloc_static((uint32_t)(methods.size() * 4u), 16);
    for (size_t i = 0; i < methods.size(); i++) {
        std::string lbl = std::string(iface_name) + "::" + methods[i].name;
        uint32_t tva = alloc_dynamic_thunk(lbl.c_str(), methods[i].fn);
        MEM32(vt_va + (uint32_t)(i * 4u)) = tva;
    }
    return vt_va;
}

uint32_t alloc_com_object(uint32_t vtable_va, void* host_ptr) {
    uint32_t obj_va = guest_alloc_static(16, 16);
    MEM32(obj_va) = vtable_va;
    uint64_t hp = (uint64_t)(uintptr_t)host_ptr;
    MEM64(obj_va + 4u) = hp;
    return obj_va;
}

void* com_get_host_ptr(uint32_t obj_va) {
    if (!obj_va) return nullptr;
    uint64_t hp = MEM64(obj_va + 4u);
    return (void*)(uintptr_t)hp;
}

uint32_t runtime_get_module_handle(const char* name_or_null) {
    if (!name_or_null || name_or_null[0] == '\0') {
        return g_recomp_modules[0].target_base; // main exe
    }
    std::string low = lower_s(name_or_null);
    // Strip path if any
    size_t sl = low.find_last_of("/\\");
    if (sl != std::string::npos) low = low.substr(sl + 1);
    if (low.find('.') == std::string::npos) low += ".dll";

    for (uint32_t i = 0; i < g_recomp_module_count; i++) {
        if (low == g_recomp_modules[i].name) return g_recomp_modules[i].target_base;
    }
    // Synthetic handles for host-shimmed DLLs
    static std::unordered_map<std::string, uint32_t> kFakeMods = {
        {"kernel32.dll", 0x70010000u},
        {"user32.dll",   0x70020000u},
        {"gdi32.dll",    0x70030000u},
        {"advapi32.dll", 0x70040000u},
        {"shell32.dll",  0x70050000u},
        {"ole32.dll",    0x70060000u},
        {"d3d9.dll",     0x70070000u},
        {"d3dx9_43.dll", 0x70080000u},
        {"dinput8.dll",  0x70090000u},
        {"xinput1_3.dll",0x700A0000u},
        {"fmod.dll",     0x700B0000u},
        {"fmodstudio.dll",0x700C0000u},
        {"steam_api.dll",0x700D0000u},
        {"ntdll.dll",    0x700E0000u},
        {"ws2_32.dll",   0x700F0000u},
        {"winmm.dll",    0x70100000u},
    };
    auto it = kFakeMods.find(low);
    if (it != kFakeMods.end()) return it->second;
    return 0;
}

uint32_t runtime_get_proc_address(uint32_t hmodule, const char* name, uint16_t ordinal, bool is_ord) {
    // 1. Check recompiled module exports
    for (uint32_t i = 0; i < g_recomp_module_count; i++) {
        if (g_recomp_modules[i].target_base == hmodule) {
            const char* mname = g_recomp_modules[i].name;
            for (uint32_t e = 0; e < g_recomp_export_count; e++) {
                if (std::strcmp(g_recomp_exports[e].module_name, mname) != 0) continue;
                if (is_ord && g_recomp_exports[e].ordinal == ordinal) return g_recomp_exports[e].va;
                if (!is_ord && name && std::strcmp(g_recomp_exports[e].func_name, name) == 0) return g_recomp_exports[e].va;
            }
            return 0;
        }
    }
    // 2. Check registered host-shimmed DLLs
    const char* dll = nullptr;
    switch (hmodule) {
        case 0x70010000u: dll = "kernel32.dll"; break;
        case 0x70020000u: dll = "user32.dll"; break;
        case 0x70030000u: dll = "gdi32.dll"; break;
        case 0x70040000u: dll = "advapi32.dll"; break;
        case 0x70050000u: dll = "shell32.dll"; break;
        case 0x70060000u: dll = "ole32.dll"; break;
        case 0x70070000u: dll = "d3d9.dll"; break;
        case 0x70080000u: dll = "d3dx9_43.dll"; break;
        case 0x70090000u: dll = "dinput8.dll"; break;
        case 0x700A0000u: dll = "xinput1_3.dll"; break;
        case 0x700B0000u: dll = "fmod.dll"; break;
        case 0x700C0000u: dll = "fmodstudio.dll"; break;
        case 0x700D0000u: dll = "steam_api.dll"; break;
        case 0x700E0000u: dll = "ntdll.dll"; break;
        case 0x700F0000u: dll = "ws2_32.dll"; break;
        case 0x70100000u: dll = "winmm.dll"; break;
        default: return 0;
    }
    std::string key = std::string(dll) + "!" + (is_ord ? ("#" + std::to_string(ordinal)) : std::string(name ? name : ""));
    auto dit = g_dynamic_import_va.find(key);
    if (dit != g_dynamic_import_va.end()) return dit->second;

    ThunkHandler h = nullptr;
    if (is_ord) {
        auto it = g_reg_by_ord.find(key);
        if (it != g_reg_by_ord.end()) h = it->second;
    } else {
        auto it = g_reg_by_name.find(key);
        if (it != g_reg_by_name.end()) h = it->second;
    }
    if (!h) {
        std::fprintf(stderr, "[GetProcAddress] Not found: %s\n", key.c_str());
        return 0;
    }
    uint32_t va = alloc_dynamic_thunk(key.c_str(), h);
    g_dynamic_import_va[key] = va;
    return va;
}

extern "C" void recomp_thunk(CpuCtx* ctx, uint32_t thunk_id) {
    if (thunk_id < g_import_handlers.size() && g_import_handlers[thunk_id]) {
        g_import_handlers[thunk_id](ctx);
    } else {
        default_unimpl_thunk(ctx, thunk_id);
    }
}

extern "C" void recomp_icall(CpuCtx* ctx, uint32_t target_va) {
    if (__builtin_expect(target_va == 0, 0)) {
        std::fprintf(stderr, "[FATAL] Indirect call to NULL (esp=0x%08x ret=0x%08x)\n", ctx->esp, MEM32(ctx->esp));
        std::abort();
    }
    // Fast path 1: Recompiled module function lookup (O(1) flat table)
    if (target_va < 0x7F000000u) {
        for (const auto& md : g_mod_dispatch) {
            if (target_va >= md.base && target_va < md.base + md.size) {
                RecompFn fn = md.table[target_va - md.base];
                if (__builtin_expect(fn != nullptr, 1)) {
                    fn(ctx);
                    return;
                }
                break;
            }
        }
    } else if (target_va >= kDynThunkBase && target_va < 0x80000000u) {
        // 2. Dynamic COM/GetProcAddress thunk (0x7F800000+)
        uint32_t idx = (target_va - kDynThunkBase) >> 2;
        if (__builtin_expect(idx < g_dyn_handlers.size() && g_dyn_handlers[idx] != nullptr, 1)) {
            g_dyn_handlers[idx](ctx);
            return;
        }
    } else if (target_va < kDynThunkBase) {
        // 3. Import thunk VA (0x7F000000 .. 0x7F7FFFFF)
        uint32_t id = (target_va - 0x7F000000u) >> 2;
        recomp_thunk(ctx, id);
        return;
    }
    std::fprintf(stderr, "[FATAL] Indirect call to unknown address 0x%08X (esp=0x%08x ret=0x%08x eax=0x%08x)\n",
                 target_va, ctx->esp, MEM32(ctx->esp), ctx->eax);
    void* frames[24];
    int n = backtrace(frames, 24);
    backtrace_symbols_fd(frames, n, 2);
    std::abort();
}

extern "C" void recomp_unhandled(CpuCtx* ctx, uint32_t va, const char* msg) {
    std::fprintf(stderr, "[UNHANDLED INSN] VA=0x%08X: %s (eax=0x%08x esp=0x%08x)\n",
                 va, msg ? msg : "?", ctx->eax, ctx->esp);
}

extern "C" void recomp_cpuid(CpuCtx* ctx) {
    uint32_t leaf = ctx->eax;
    if (leaf == 0) {
        ctx->eax = 1; // max basic leaf
        ctx->ebx = 0x756E6547u; // "Genu"
        ctx->edx = 0x49656E69u; // "ineI"
        ctx->ecx = 0x6C65746Eu; // "ntel"
    } else if (leaf == 1) {
        ctx->eax = 0x000206A7u; // Sandy Bridge family
        ctx->ebx = 0x00040800u; // 4 logical processors, 64B cache line
        ctx->ecx = (1u << 0) | (1u << 9); // SSE3 + SSSE3 (no AVX)
        // FPU, TSC, CX8, CMOV, MMX, FXSR, SSE, SSE2
        ctx->edx = (1u << 0) | (1u << 4) | (1u << 8) | (1u << 15) | (1u << 23) | (1u << 24) | (1u << 25) | (1u << 26);
    } else if (leaf == 0x80000000u) {
        ctx->eax = 0x80000001u;
        ctx->ebx = ctx->ecx = ctx->edx = 0;
    } else if (leaf == 0x80000001u) {
        ctx->eax = ctx->ebx = ctx->ecx = 0;
        ctx->edx = 0; // No 3DNow!
    } else {
        ctx->eax = ctx->ebx = ctx->ecx = ctx->edx = 0;
    }
}

extern "C" uint64_t recomp_rdtsc(void) {
    return mach_absolute_time();
}

uint32_t call_guest_stdcall(CpuCtx* ctx, uint32_t fn_va, const std::vector<uint32_t>& args) {
    // Push arguments right-to-left
    for (int i = (int)args.size() - 1; i >= 0; i--) {
        push32(ctx, args[i]);
    }
    push32(ctx, 0xDEADC0DEu); // synthetic return address
    recomp_icall(ctx, fn_va);
    return ctx->eax;
}

uint32_t call_guest_cdecl(CpuCtx* ctx, uint32_t fn_va, const std::vector<uint32_t>& args) {
    uint32_t saved_esp = ctx->esp;
    for (int i = (int)args.size() - 1; i >= 0; i--) {
        push32(ctx, args[i]);
    }
    push32(ctx, 0xDEADC0DEu);
    recomp_icall(ctx, fn_va);
    ctx->esp = saved_esp;
    return ctx->eax;
}

uint32_t call_guest_thiscall(CpuCtx* ctx, uint32_t fn_va, uint32_t this_va, const std::vector<uint32_t>& args) {
    uint32_t saved_ebx = ctx->ebx;
    uint32_t saved_esi = ctx->esi;
    uint32_t saved_edi = ctx->edi;
    uint32_t saved_ebp = ctx->ebp;
    uint32_t saved_esp = ctx->esp;
    ctx->ecx = this_va;
    for (int i = (int)args.size() - 1; i >= 0; i--) {
        push32(ctx, args[i]);
    }
    push32(ctx, 0xDEADC0DEu);
    recomp_icall(ctx, fn_va);
    uint32_t ret = ctx->eax;
    ctx->esp = saved_esp;
    ctx->ebx = saved_ebx;
    ctx->esi = saved_esi;
    ctx->edi = saved_edi;
    ctx->ebp = saved_ebp;
    return ret;
}
