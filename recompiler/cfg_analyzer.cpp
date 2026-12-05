#include "cfg_analyzer.hpp"
#include <cstdio>
#include <cstring>
#include <algorithm>
#include <queue>

static bool is_uncond_jmp(uint32_t id) {
    return id == X86_INS_JMP;
}

static bool is_cond_jmp(uint32_t id) {
    switch (id) {
        case X86_INS_JA: case X86_INS_JAE: case X86_INS_JB: case X86_INS_JBE:
        case X86_INS_JE: case X86_INS_JNE: case X86_INS_JG: case X86_INS_JGE:
        case X86_INS_JL: case X86_INS_JLE: case X86_INS_JO: case X86_INS_JNO:
        case X86_INS_JP: case X86_INS_JNP: case X86_INS_JS: case X86_INS_JNS:
        case X86_INS_JCXZ: case X86_INS_JECXZ:
        case X86_INS_LOOP: case X86_INS_LOOPE: case X86_INS_LOOPNE:
            return true;
        default:
            return false;
    }
}

static bool is_ret(uint32_t id) {
    return id == X86_INS_RET || id == X86_INS_RETF || id == X86_INS_RETFQ || id == X86_INS_IRET || id == X86_INS_IRETD;
}

static bool is_terminator(uint32_t id) {
    return is_ret(id) || is_uncond_jmp(id) || id == X86_INS_INT3 || id == X86_INS_UD2 || id == X86_INS_HLT;
}

// Try to extract jump table entries for `jmp dword ptr [reg*4 + disp32]`
static bool try_extract_jump_table(
    const LoadedModule& mod,
    uint32_t func_entry,
    uint32_t jmp_va,
    const cs_x86& x86,
    int32_t hint_max_entries,
    const std::unordered_set<uint32_t>& known_call_targets,
    std::vector<uint32_t>& out_targets,
    std::unordered_set<uint32_t>& out_table_slots)
{
    if (x86.op_count != 1 || x86.operands[0].type != X86_OP_MEM) return false;
    const auto& mem = x86.operands[0].mem;
    if (mem.scale != 4 || mem.index == X86_REG_INVALID || mem.base != X86_REG_INVALID) return false;

    uint32_t table_va = (uint32_t)mem.disp;
    if (!mod.is_in_image(table_va)) return false;
    // Do not confuse an IAT slot with a jump table
    if (mod.iat_va_to_import.count(table_va)) return false;

    std::vector<uint32_t> targets;
    int max_cap = (hint_max_entries > 0 && hint_max_entries <= 1024) ? hint_max_entries : 512;

    auto is_valid_slot = [&](uint32_t slot, uint32_t& out_tgt) -> bool {
        if (!mod.is_in_image(slot) || slot + 4 > mod.target_base + mod.size_of_image) return false;
        if (!mod.reloc_sites.empty() && !mod.reloc_sites.count(slot)) return false;
        uint32_t tgt = mod.read_u32(slot);
        if (!mod.is_code_va(tgt)) return false;
        int64_t dist = (int64_t)tgt - (int64_t)jmp_va;
        if (dist < -0x10000 || dist > 0x40000) return false;
        if (tgt != func_entry && known_call_targets.count(tgt)) return false;
        out_tgt = tgt;
        return true;
    };

    std::vector<uint32_t> used_slots;
    // 1. Standard 0-based forward scan (i = 0, 1, 2, ...)
    for (int i = 0; i < max_cap; i++) {
        uint32_t slot = table_va + (uint32_t)(i * 4);
        uint32_t tgt = 0;
        if (!is_valid_slot(slot, tgt)) break;
        targets.push_back(tgt);
        used_slots.push_back(slot);
    }

    // 2. 1-based forward scan (e.g. MSVC memcpy align table: jmp [eax*4 + base-4] for eax=1..3)
    if (targets.size() < 2) {
        targets.clear(); used_slots.clear();
        for (int i = 1; i <= std::min(max_cap, 64); i++) {
            uint32_t slot = table_va + (uint32_t)(i * 4);
            uint32_t tgt = 0;
            if (!is_valid_slot(slot, tgt)) break;
            targets.push_back(tgt);
            used_slots.push_back(slot);
        }
    }

    // 3. Negative-indexed backward scan (e.g. MSVC memcpy tail: jmp [ecx*4 + table_end] for ecx=-4..-1)
    if (targets.size() < 2) {
        targets.clear(); used_slots.clear();
        for (int i = 1; i <= 16; i++) {
            uint32_t slot = table_va - (uint32_t)(i * 4);
            uint32_t tgt = 0;
            if (!is_valid_slot(slot, tgt)) break;
            targets.push_back(tgt);
            used_slots.push_back(slot);
        }
    }

    if (targets.size() < 2) return false;

    for (uint32_t s : used_slots) out_table_slots.insert(s);
    out_targets = std::move(targets);
    return true;
}

bool analyze_module_cfg(const LoadedModule& mod, csh cs_handle, ModuleCFG& out) {
    out.mod = &mod;
    out.functions.clear();
    out.func_entry_set.clear();
    out.total_insns = 0;
    out.total_jump_tables = 0;

    std::set<uint32_t> seeds;
    std::unordered_set<uint32_t> known_call_targets;
    std::unordered_set<uint32_t> jump_table_slots;
    std::unordered_set<uint32_t> jump_table_targets;

    if (mod.entry_va && mod.is_code_va(mod.entry_va)) {
        seeds.insert(mod.entry_va);
        known_call_targets.insert(mod.entry_va);
    }
    for (const auto& exp : mod.exports) {
        if (mod.is_code_va(exp.va)) {
            seeds.insert(exp.va);
            known_call_targets.insert(exp.va);
        }
    }
    for (uint32_t hva : mod.seh_handlers) {
        if (mod.is_code_va(hva)) {
            seeds.insert(hva);
            known_call_targets.insert(hva);
        }
    }

    // Track bytes belonging to decoded instructions (bit 0 = insn start, bit 1 = insn interior)
    std::vector<uint8_t> code_map(mod.size_of_image, 0);
    std::unordered_set<uint32_t> visited_blocks;
    std::queue<uint32_t> workq;

    auto enqueue_func = [&](uint32_t va, bool is_call_tgt) {
        if (!mod.is_code_va(va)) return;
        if (is_call_tgt) known_call_targets.insert(va);
        if (seeds.insert(va).second) {
            workq.push(va);
        }
    };

    for (uint32_t s : seeds) workq.push(s);

    cs_insn* insn = cs_malloc(cs_handle);

    auto run_discovery = [&]() {
        while (!workq.empty()) {
            uint32_t cur_va = workq.front();
            workq.pop();
            if (!mod.is_code_va(cur_va)) continue;
            if (!visited_blocks.insert(cur_va).second) continue;

            uint32_t va = cur_va;
            int32_t recent_cmp_imm = -1;
            int steps_since_cmp = 99;

            while (mod.is_code_va(va)) {
                uint32_t rva = va - mod.target_base;
                const uint8_t* ptr = mod.image.data() + rva;
                // Bound to end of containing code range
                size_t rem = 0;
                for (const auto& r : mod.code_ranges) {
                    if (va >= r.first && va < r.second) {
                        rem = r.second - va;
                        break;
                    }
                }
                if (rem == 0) break;

                uint64_t addr64 = va;
                if (!cs_disasm_iter(cs_handle, &ptr, &rem, &addr64, insn)) {
                    break;
                }

                uint32_t insn_va = (uint32_t)insn->address;
                uint8_t insn_sz = (uint8_t)insn->size;
                uint32_t next_va = insn_va + insn_sz;

                if (rva < code_map.size()) {
                    code_map[rva] |= 1;
                    for (uint8_t b = 1; b < insn_sz && rva + b < code_map.size(); b++) {
                        code_map[rva + b] |= 2;
                    }
                }

                const cs_x86& x86 = insn->detail->x86;
                uint32_t id = insn->id;

                // Track recent `cmp reg, imm` for jump-table size hints
                if (id == X86_INS_CMP && x86.op_count == 2 && x86.operands[1].type == X86_OP_IMM) {
                    int64_t imm = x86.operands[1].imm;
                    if (imm > 0 && imm < 512) {
                        recent_cmp_imm = (int32_t)imm + 1;
                        steps_since_cmp = 0;
                    }
                } else {
                    steps_since_cmp++;
                }

                if (id == X86_INS_CALL) {
                    if (x86.op_count == 1 && x86.operands[0].type == X86_OP_IMM) {
                        uint32_t tgt = (uint32_t)x86.operands[0].imm;
                        enqueue_func(tgt, true);
                    }
                } else if (is_cond_jmp(id)) {
                    if (x86.op_count == 1 && x86.operands[0].type == X86_OP_IMM) {
                        uint32_t tgt = (uint32_t)x86.operands[0].imm;
                        if (mod.is_code_va(tgt) && !visited_blocks.count(tgt)) {
                            workq.push(tgt);
                        }
                    }
                } else if (is_uncond_jmp(id)) {
                    if (x86.op_count == 1 && x86.operands[0].type == X86_OP_IMM) {
                        uint32_t tgt = (uint32_t)x86.operands[0].imm;
                        if (mod.is_code_va(tgt) && !visited_blocks.count(tgt)) {
                            workq.push(tgt);
                        }
                    } else if (x86.op_count == 1 && x86.operands[0].type == X86_OP_MEM) {
                        std::vector<uint32_t> jtargets;
                        int32_t hint = (steps_since_cmp <= 6) ? recent_cmp_imm : -1;
                        if (try_extract_jump_table(mod, cur_va, insn_va, x86, hint, known_call_targets, jtargets, jump_table_slots)) {
                            for (uint32_t jt : jtargets) {
                                jump_table_targets.insert(jt);
                                if (!visited_blocks.count(jt)) workq.push(jt);
                            }
                        }
                    }
                    break;
                } else if (is_terminator(id)) {
                    break;
                }

                // Stop falling through into already-visited block
                if (visited_blocks.count(next_va)) break;
                va = next_va;
            }
        }
    };

    // Pass 1: Recursive discovery from entry + exports + SafeSEH
    run_discovery();

    // Pass 2: Seed from .reloc sites pointing into code (vtables, callbacks, CRT tables)
    // Run iteratively until fixed point so newly discovered jump tables exclude their own slots.
    for (int iter = 0; iter < 4; iter++) {
        size_t before = seeds.size();
        for (uint32_t site : mod.reloc_sites) {
            if (jump_table_slots.count(site)) continue;
            uint32_t tgt = mod.read_u32(site);
            if (!mod.is_code_va(tgt)) continue;
            if (jump_table_targets.count(tgt)) continue;
            uint32_t trva = tgt - mod.target_base;
            bool in_data_section = !mod.is_code_va(site);
            // Don't seed mid-instruction for code-embedded immediates,
            // BUT always trust pointers in .rdata/.data (vtables, CRT init tables, callbacks)!
            if (!in_data_section && (code_map[trva] & 2)) continue;
            if (jump_table_slots.count(tgt)) continue;
            uint8_t b0 = mod.image[trva];
            if (b0 == 0xCC || b0 == 0x00) continue;
            enqueue_func(tgt, in_data_section);
        }
        run_discovery();
        if (seeds.size() == before) break;
    }

    // Pass 3: Linear gap sweep for any remaining aligned MSVC functions in .text
    for (const auto& range : mod.code_ranges) {
        uint32_t va = range.first;
        while (va < range.second) {
            uint32_t rva = va - mod.target_base;
            if (code_map[rva] != 0 || jump_table_slots.count(va)) {
                va++;
                continue;
            }
            uint8_t b0 = mod.image[rva];
            // Skip padding bytes (int3, nop, zero)
            if (b0 == 0xCC || b0 == 0x90 || b0 == 0x00) {
                va++;
                continue;
            }
            // Check if preceded by padding or aligned on 16-byte boundary and starts like a standard MSVC function
            bool aligned = (va % 16) == 0;
            bool after_pad = (rva > 0 && (mod.image[rva - 1] == 0xCC || mod.image[rva - 1] == 0x90 || mod.image[rva - 1] == 0xC3));
            bool looks_prologue = false;
            if (rva + 3 < mod.size_of_image) {
                uint8_t b1 = mod.image[rva + 1];
                uint8_t b2 = mod.image[rva + 2];
                // push ebp; mov ebp, esp
                if (b0 == 0x55 && b1 == 0x8B && b2 == 0xEC) looks_prologue = true;
                // mov edi, edi; push ebp; mov ebp, esp
                else if (b0 == 0x8B && b1 == 0xFF && b2 == 0x55) looks_prologue = true;
                // sub esp, imm8/imm32
                else if (b0 == 0x83 && b1 == 0xEC) looks_prologue = true;
                else if (b0 == 0x81 && b1 == 0xEC) looks_prologue = true;
                // push ebx/esi/edi/ecx + push/mov/sub
                else if (aligned && (b0 == 0x53 || b0 == 0x56 || b0 == 0x57 || b0 == 0x51 || b0 == 0x6A || b0 == 0xA1)) looks_prologue = true;
                // jmp [iat] thunk: FF 25
                else if (b0 == 0xFF && b1 == 0x25 && mod.iat_va_to_import.count(mod.read_u32(va + 2))) looks_prologue = true;
            }
            if ((aligned || after_pad) && looks_prologue) {
                enqueue_func(va, false);
                run_discovery();
                // Advance past what we just decoded
                while (va < range.second && code_map[va - mod.target_base] != 0) va++;
            } else {
                va++;
            }
        }
    }

    // Filter out any seed that turned out to be inside a jump table or mid-instruction
    // NEVER filter out known_call_targets (direct call targets, exports, entry points, SEH handlers)!
    std::vector<uint32_t> final_entries;
    for (uint32_t s : seeds) {
        if (!known_call_targets.count(s)) {
            if (jump_table_slots.count(s)) continue;
            if (jump_table_targets.count(s)) continue;
            uint32_t rva = s - mod.target_base;
            if (code_map[rva] & 2) continue; // mid-instruction
        }
        final_entries.push_back(s);
    }
    std::sort(final_entries.begin(), final_entries.end());
    for (uint32_t e : final_entries) out.func_entry_set.insert(e);

    // Pass 4: Build clean per-function CFGs (per-function reachable closure)
    out.functions.reserve(final_entries.size());
    for (uint32_t entry : final_entries) {
        FunctionCFG fcfg;
        fcfg.entry_va = entry;

        std::unordered_map<uint32_t, DecodedInsn> insn_map;
        std::unordered_set<uint32_t> blk_visited;
        std::queue<uint32_t> bq;
        bq.push(entry);

        while (!bq.empty()) {
            uint32_t bva = bq.front();
            bq.pop();
            if (!mod.is_code_va(bva) || !blk_visited.insert(bva).second) continue;

            uint32_t va = bva;
            int32_t recent_cmp_imm = -1;
            int steps_since_cmp = 99;

            while (mod.is_code_va(va)) {
                if (insn_map.count(va)) break;

                uint32_t rva = va - mod.target_base;
                const uint8_t* ptr = mod.image.data() + rva;
                size_t rem = 0;
                for (const auto& r : mod.code_ranges) {
                    if (va >= r.first && va < r.second) {
                        rem = r.second - va;
                        break;
                    }
                }
                if (rem == 0) break;

                uint64_t addr64 = va;
                if (!cs_disasm_iter(cs_handle, &ptr, &rem, &addr64, insn)) break;

                DecodedInsn di;
                di.va = (uint32_t)insn->address;
                di.size = (uint8_t)insn->size;
                di.id = insn->id;
                di.detail = insn->detail->x86;
                di.mnemonic = insn->mnemonic;
                di.op_str = insn->op_str;
                uint32_t next_va = di.va + di.size;

                const cs_x86& x86 = di.detail;
                uint32_t id = di.id;

                if (id == X86_INS_CMP && x86.op_count == 2 && x86.operands[1].type == X86_OP_IMM) {
                    int64_t imm = x86.operands[1].imm;
                    if (imm > 0 && imm < 512) {
                        recent_cmp_imm = (int32_t)imm + 1;
                        steps_since_cmp = 0;
                    }
                } else {
                    steps_since_cmp++;
                }

                insn_map.emplace(di.va, std::move(di));

                if (is_cond_jmp(id)) {
                    if (x86.op_count == 1 && x86.operands[0].type == X86_OP_IMM) {
                        uint32_t tgt = (uint32_t)x86.operands[0].imm;
                        // If conditional jump targets a different known function entry, emit tail call, else intra-function branch
                        if (tgt == entry || !out.func_entry_set.count(tgt)) {
                            if (mod.is_code_va(tgt)) {
                                fcfg.label_vas.insert(tgt);
                                if (!blk_visited.count(tgt)) bq.push(tgt);
                            }
                        }
                    }
                } else if (is_uncond_jmp(id)) {
                    if (x86.op_count == 1 && x86.operands[0].type == X86_OP_IMM) {
                        uint32_t tgt = (uint32_t)x86.operands[0].imm;
                        // Only follow as intra-function branch if tgt is NOT another known function entry!
                        if (tgt == entry || !out.func_entry_set.count(tgt)) {
                            if (mod.is_code_va(tgt)) {
                                fcfg.label_vas.insert(tgt);
                                if (!blk_visited.count(tgt)) bq.push(tgt);
                            }
                        }
                    } else if (x86.op_count == 1 && x86.operands[0].type == X86_OP_MEM) {
                        std::vector<uint32_t> jtargets;
                        std::unordered_set<uint32_t> dummy_slots;
                        int32_t hint = (steps_since_cmp <= 6) ? recent_cmp_imm : -1;
                        if (try_extract_jump_table(mod, entry, va, x86, hint, known_call_targets, jtargets, dummy_slots)) {
                            for (uint32_t jt : jtargets) {
                                fcfg.label_vas.insert(jt);
                                if (!blk_visited.count(jt)) bq.push(jt);
                            }
                            fcfg.jump_tables[va] = std::move(jtargets);
                            out.total_jump_tables++;
                        }
                    }
                    break;
                } else if (is_terminator(id)) {
                    break;
                }

                // If next_va is another known function entry, stop fallthrough (emit tail call in lifter!)
                if (next_va != entry && out.func_entry_set.count(next_va)) {
                    break;
                }
                va = next_va;
            }
        }

        if (insn_map.empty()) continue;

        fcfg.insns.reserve(insn_map.size());
        for (auto& kv : insn_map) fcfg.insns.push_back(std::move(kv.second));
        std::sort(fcfg.insns.begin(), fcfg.insns.end(), [](const DecodedInsn& a, const DecodedInsn& b) {
            return a.va < b.va;
        });

        out.total_insns += fcfg.insns.size();
        out.functions.push_back(std::move(fcfg));
    }

    cs_free(insn, 1);

    std::printf("[cfg] %-25s functions=%zu insns=%zu jump_tables=%zu\n",
                mod.name.c_str(), out.functions.size(), out.total_insns, out.total_jump_tables);
    return true;
}
