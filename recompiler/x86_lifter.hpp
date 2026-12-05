#pragma once
#include "cfg_analyzer.hpp"
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <map>

struct LiftContext {
    // Global map of all known function entry VAs across all recompiled modules
    std::unordered_set<uint32_t> all_func_entries;
    // Map of synthetic thunk VA (0x7F000000 + id) -> thunk_id
    std::unordered_map<uint32_t, uint32_t> thunk_va_to_id;
    // Map of unhandled instruction mnemonics -> count
    std::map<std::string, uint64_t> unhandled_mnemonics;
    uint64_t total_lifted_insns = 0;
    uint64_t total_unhandled_insns = 0;
};

std::string lift_function_to_c(const LoadedModule& mod, const FunctionCFG& fcfg, LiftContext& lctx);
