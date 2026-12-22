#include "pe_loader.hpp"
#include "cfg_analyzer.hpp"
#include "x86_lifter.hpp"
#include <capstone/capstone.h>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <sstream>
#include <vector>
#include <string>
#include <unordered_map>
#include <algorithm>
#include <filesystem>

namespace fs = std::filesystem;

struct ThunkInfo {
    uint32_t id;
    uint32_t va;
    std::string dll_name;
    std::string func_name;
    uint16_t ordinal;
    bool is_ordinal;
};

struct ModuleSpec {
    const char* filename;
    uint32_t target_base;
};

static const ModuleSpec kModules[] = {
    { "SantaClausInTrouble.exe", 0x00400000u },
    { "shaderMagic.dll",         0x10000000u },
    { "PhysXFoundation_32.dll",  0x11000000u },
    { "PhysXCommon_32.dll",      0x12000000u },
    { "PhysXCooking_32.dll",     0x13000000u },
    { "PhysX_32.dll",            0x14000000u },
};

static std::string c_escape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 4);
    for (char c : s) {
        if (c == '\\') out += "\\\\";
        else if (c == '"') out += "\\\"";
        else out += c;
    }
    return out;
}

static bool write_file_if_changed(const std::string& path, const std::string& content) {
    std::ifstream in(path, std::ios::binary);
    if (in) {
        std::ostringstream existing;
        existing << in.rdbuf();
        if (existing.str() == content) {
            return false;
        }
    }
    FILE* f = std::fopen(path.c_str(), "wb");
    if (!f) {
        std::fprintf(stderr, "FATAL: failed to write %s\n", path.c_str());
        return false;
    }
    if (!content.empty()) {
        std::fwrite(content.data(), 1, content.size(), f);
    }
    std::fclose(f);
    return true;
}

int main(int argc, char** argv) {
    std::string game_dir = "../Santa Claus in Trouble";
    std::string out_dir  = "generated";
    if (argc >= 2) game_dir = argv[1];
    if (argc >= 3) out_dir  = argv[2];

    fs::create_directories(out_dir);

    // 1. Load & relocate all 6 PE modules
    std::vector<LoadedModule> modules(std::size(kModules));
    std::unordered_map<std::string, size_t> mod_by_name;
    for (size_t i = 0; i < std::size(kModules); i++) {
        std::string full_path = game_dir + "/" + kModules[i].filename;
        if (!load_pe_module(full_path, kModules[i].target_base, modules[i])) {
            std::fprintf(stderr, "FATAL: failed to load %s\n", full_path.c_str());
            return 1;
        }
        mod_by_name[modules[i].name] = i;
    }

    // 2. Resolve imports & delay-imports across modules + assign synthetic thunks
    std::vector<ThunkInfo> thunks;
    std::unordered_map<std::string, uint32_t> thunk_key_to_va;
    std::unordered_map<uint32_t, uint32_t> thunk_va_to_id;
    std::vector<std::pair<uint32_t, uint32_t>> all_iat_patches;

    auto get_or_create_thunk = [&](const std::string& dll, const std::string& func, uint16_t ord, bool is_ord) -> uint32_t {
        std::string key = dll + "!" + (is_ord ? ("#" + std::to_string(ord)) : func);
        auto it = thunk_key_to_va.find(key);
        if (it != thunk_key_to_va.end()) return it->second;
        uint32_t id = (uint32_t)thunks.size() + 1u;
        uint32_t va = 0x7F000000u + id * 4u;
        thunks.push_back({id, va, dll, func, ord, is_ord});
        thunk_key_to_va[key] = va;
        thunk_va_to_id[va] = id;
        return va;
    };

    size_t resolved_internal = 0, resolved_external = 0;
    for (auto& mod : modules) {
        for (auto& imp : mod.imports) {
            auto mit = mod_by_name.find(imp.dll_name);
            if (mit != mod_by_name.end()) {
                const auto& target_mod = modules[mit->second];
                uint32_t eva = 0;
                if (imp.is_ordinal) {
                    auto eit = target_mod.export_by_ordinal.find(imp.ordinal);
                    if (eit != target_mod.export_by_ordinal.end()) eva = eit->second;
                } else {
                    auto eit = target_mod.export_by_name.find(imp.func_name);
                    if (eit != target_mod.export_by_name.end()) eva = eit->second;
                }
                if (eva == 0) {
                    std::fprintf(stderr, "WARN: unresolved internal import %s!%s (ord %u) from %s\n",
                                 imp.dll_name.c_str(), imp.func_name.c_str(), imp.ordinal, mod.name.c_str());
                    eva = get_or_create_thunk(imp.dll_name, imp.func_name, imp.ordinal, imp.is_ordinal);
                    resolved_external++;
                } else {
                    resolved_internal++;
                }
                imp.resolved_va = eva;
            } else {
                imp.resolved_va = get_or_create_thunk(imp.dll_name, imp.func_name, imp.ordinal, imp.is_ordinal);
                resolved_external++;
            }
            mod.write_u32(imp.iat_va, imp.resolved_va);
            all_iat_patches.push_back({imp.iat_va, imp.resolved_va});
        }
    }

    std::printf("[recomp] Imports resolved: %zu cross-module, %zu external (%zu unique thunks)\n",
                resolved_internal, resolved_external, thunks.size());

    // 3. Disassemble & analyze CFG for all 6 modules
    csh cs_handle;
    if (cs_open(CS_ARCH_X86, CS_MODE_32, &cs_handle) != CS_ERR_OK) {
        std::fprintf(stderr, "FATAL: cs_open failed\n");
        return 1;
    }
    cs_option(cs_handle, CS_OPT_DETAIL, CS_OPT_ON);

    std::vector<ModuleCFG> cfgs(modules.size());
    LiftContext lctx;
    lctx.thunk_va_to_id = thunk_va_to_id;

    size_t total_funcs = 0;
    for (size_t i = 0; i < modules.size(); i++) {
        analyze_module_cfg(modules[i], cs_handle, cfgs[i]);
        for (uint32_t e : cfgs[i].func_entry_set) {
            lctx.all_func_entries.insert(e);
        }
        total_funcs += cfgs[i].functions.size();
    }
    cs_close(&cs_handle);

    std::printf("[recomp] Total discovered functions across all 6 modules: %zu\n", total_funcs);

    // 4. Write recomp_decls.h
    {
        std::string buf = "#pragma once\n#include \"../runtime/cpu_ctx.hpp\"\n\n";
        std::vector<uint32_t> sorted_entries(lctx.all_func_entries.begin(), lctx.all_func_entries.end());
        std::sort(sorted_entries.begin(), sorted_entries.end());
        char line[64];
        for (uint32_t va : sorted_entries) {
            std::snprintf(line, sizeof(line), "void sub_%08X(CpuCtx* ctx);\n", va);
            buf += line;
        }
        write_file_if_changed(out_dir + "/recomp_decls.h", buf);
    }

    // 5. Lift functions into sharded .c files (~400 functions per shard)
    const size_t kFuncsPerShard = 400;
    size_t shard_idx = 0;
    size_t cur_in_shard = 0;
    size_t written_shards = 0;
    std::string cur_shard_path;
    std::string cur_shard_buf;

    auto flush_shard = [&]() {
        if (!cur_shard_path.empty()) {
            if (write_file_if_changed(cur_shard_path, cur_shard_buf)) {
                written_shards++;
            }
            cur_shard_path.clear();
            cur_shard_buf.clear();
        }
    };

    auto open_next_shard = [&]() {
        flush_shard();
        char sname[64];
        std::snprintf(sname, sizeof(sname), "%s/shard_%03zu.c", out_dir.c_str(), shard_idx++);
        cur_shard_path = sname;
        cur_shard_buf = "#include \"recomp_decls.h\"\n\n";
        cur_in_shard = 0;
    };

    std::vector<uint32_t> all_emitted_vas;
    all_emitted_vas.reserve(total_funcs);

    for (size_t mi = 0; mi < modules.size(); mi++) {
        for (const auto& fcfg : cfgs[mi].functions) {
            if (cur_shard_path.empty() || cur_in_shard >= kFuncsPerShard) {
                open_next_shard();
            }
            std::string code = lift_function_to_c(modules[mi], fcfg, lctx);
            cur_shard_buf += code;
            cur_shard_buf += '\n';
            all_emitted_vas.push_back(fcfg.entry_va);
            cur_in_shard++;
        }
    }
    flush_shard();

    std::printf("[recomp] Emitted %zu shards (%zu updated, %zu functions), lifted %llu insns, unhandled %llu insns\n",
                shard_idx, written_shards, all_emitted_vas.size(),
                (unsigned long long)lctx.total_lifted_insns,
                (unsigned long long)lctx.total_unhandled_insns);

    if (!lctx.unhandled_mnemonics.empty()) {
        std::printf("[recomp] Unhandled mnemonics:\n");
        std::vector<std::pair<uint64_t, std::string>> uh;
        for (auto& kv : lctx.unhandled_mnemonics) uh.push_back({kv.second, kv.first});
        std::sort(uh.rbegin(), uh.rend());
        for (auto& p : uh) {
            std::printf("  %-16s %llu\n", p.second.c_str(), (unsigned long long)p.first);
        }
    }

    // 6. Write recomp_registry.c (module descriptors, exports, IAT patches, thunks, function dispatch table)
    {
        std::ostringstream reg;
        char line[512];
        reg << "#include \"recomp_decls.h\"\n#include \"../runtime/recomp_registry.h\"\n\n";

        // Modules
        reg << "const RecompModuleDesc g_recomp_modules[] = {\n";
        for (size_t i = 0; i < modules.size(); i++) {
            const auto& m = modules[i];
            std::snprintf(line, sizeof(line), "    { \"%s\", \"%s\", 0x%08Xu, 0x%08Xu, 0x%08Xu, 0x%08Xu, %d },\n",
                         c_escape(m.name).c_str(), c_escape(kModules[i].filename).c_str(),
                         m.orig_image_base, m.target_base, m.size_of_image, m.entry_va, m.is_dll ? 1 : 0);
            reg << line;
        }
        reg << "};\nconst uint32_t g_recomp_module_count = " << modules.size() << "u;\n\n";

        // Exports
        reg << "const RecompExportDesc g_recomp_exports[] = {\n";
        size_t total_exports = 0;
        for (const auto& m : modules) {
            for (const auto& e : m.exports) {
                std::snprintf(line, sizeof(line), "    { \"%s\", \"%s\", %uu, 0x%08Xu },\n",
                             c_escape(m.name).c_str(), c_escape(e.name).c_str(), e.ordinal, e.va);
                reg << line;
                total_exports++;
            }
        }
        reg << "};\nconst uint32_t g_recomp_export_count = " << total_exports << "u;\n\n";

        // Thunks
        reg << "const RecompThunkDesc g_recomp_thunks[] = {\n";
        for (const auto& t : thunks) {
            std::snprintf(line, sizeof(line), "    { %uu, 0x%08Xu, \"%s\", \"%s\", %uu, %d },\n",
                         t.id, t.va, c_escape(t.dll_name).c_str(), c_escape(t.func_name).c_str(),
                         t.ordinal, t.is_ordinal ? 1 : 0);
            reg << line;
        }
        reg << "};\nconst uint32_t g_recomp_thunk_count = " << thunks.size() << "u;\n\n";

        // IAT patches
        reg << "const RecompIatPatch g_recomp_iat_patches[] = {\n";
        for (const auto& p : all_iat_patches) {
            std::snprintf(line, sizeof(line), "    { 0x%08Xu, 0x%08Xu },\n", p.first, p.second);
            reg << line;
        }
        reg << "};\nconst uint32_t g_recomp_iat_patch_count = " << all_iat_patches.size() << "u;\n\n";

        // Function dispatch table (sorted by VA)
        std::sort(all_emitted_vas.begin(), all_emitted_vas.end());
        reg << "const RecompFuncEntry g_recomp_funcs[] = {\n";
        for (uint32_t va : all_emitted_vas) {
            std::snprintf(line, sizeof(line), "    { 0x%08Xu, sub_%08X },\n", va, va);
            reg << line;
        }
        reg << "};\nconst uint32_t g_recomp_func_count = " << all_emitted_vas.size() << "u;\n";

        write_file_if_changed(out_dir + "/recomp_registry.c", reg.str());
    }

    return 0;
}
