#pragma once
#include "pe_loader.hpp"
#include <capstone/capstone.h>
#include <cstdint>
#include <vector>
#include <set>
#include <unordered_map>
#include <unordered_set>

struct DecodedInsn {
    uint32_t va = 0;
    uint8_t size = 0;
    uint32_t id = 0; // x86_insn
    cs_x86 detail;
    std::string mnemonic;
    std::string op_str;
};

struct FunctionCFG {
    uint32_t entry_va = 0;
    std::vector<DecodedInsn> insns; // Sorted by VA
    std::unordered_set<uint32_t> label_vas; // VAs inside this function that need C labels
    // Jump tables owned by indirect jmp instructions in this function: jmp_va -> list of target VAs
    std::unordered_map<uint32_t, std::vector<uint32_t>> jump_tables;
};

struct ModuleCFG {
    const LoadedModule* mod = nullptr;
    std::vector<FunctionCFG> functions; // Sorted by entry_va
    std::unordered_set<uint32_t> func_entry_set;
    // Statistics
    size_t total_insns = 0;
    size_t total_jump_tables = 0;
};

bool analyze_module_cfg(const LoadedModule& mod, csh cs_handle, ModuleCFG& out);
