#pragma once
#include "cpu_ctx.hpp"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RecompModuleDesc {
    const char* name;
    const char* filename;
    uint32_t orig_image_base;
    uint32_t target_base;
    uint32_t size_of_image;
    uint32_t entry_va;
    int is_dll;
} RecompModuleDesc;

typedef struct RecompExportDesc {
    const char* module_name;
    const char* func_name;
    uint16_t ordinal;
    uint32_t va;
} RecompExportDesc;

typedef struct RecompThunkDesc {
    uint32_t id;
    uint32_t va;
    const char* dll_name;
    const char* func_name;
    uint16_t ordinal;
    int is_ordinal;
} RecompThunkDesc;

typedef struct RecompIatPatch {
    uint32_t iat_va;
    uint32_t resolved_va;
} RecompIatPatch;

typedef struct RecompFuncEntry {
    uint32_t va;
    RecompFn fn;
} RecompFuncEntry;

extern const RecompModuleDesc g_recomp_modules[];
extern const uint32_t g_recomp_module_count;

extern const RecompExportDesc g_recomp_exports[];
extern const uint32_t g_recomp_export_count;

extern const RecompThunkDesc g_recomp_thunks[];
extern const uint32_t g_recomp_thunk_count;

extern const RecompIatPatch g_recomp_iat_patches[];
extern const uint32_t g_recomp_iat_patch_count;

extern const RecompFuncEntry g_recomp_funcs[];
extern const uint32_t g_recomp_func_count;

#ifdef __cplusplus
}
#endif
