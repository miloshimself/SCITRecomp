#include "x86_lifter.hpp"
#include <cstdio>
#include <cstring>
#include <sstream>
#include <iomanip>
#include <algorithm>

static std::string hex32(uint32_t v) {
    char buf[16];
    std::snprintf(buf, sizeof(buf), "0x%08Xu", v);
    return buf;
}

static std::string fn_name(uint32_t va) {
    char buf[24];
    std::snprintf(buf, sizeof(buf), "sub_%08X", va);
    return buf;
}

static std::string lbl_name(uint32_t va) {
    char buf[24];
    std::snprintf(buf, sizeof(buf), "L_%08X", va);
    return buf;
}

static int xmm_index(x86_reg r) {
    if (r >= X86_REG_XMM0 && r <= X86_REG_XMM7) return r - X86_REG_XMM0;
    return -1;
}

static int mm_index(x86_reg r) {
    if (r >= X86_REG_MM0 && r <= X86_REG_MM7) return r - X86_REG_MM0;
    return -1;
}

static int st_index(x86_reg r) {
    if (r >= X86_REG_ST0 && r <= X86_REG_ST7) return r - X86_REG_ST0;
    return -1;
}

static std::string gpr32_field(x86_reg r) {
    switch (r) {
        case X86_REG_EAX: return "ctx->eax";
        case X86_REG_ECX: return "ctx->ecx";
        case X86_REG_EDX: return "ctx->edx";
        case X86_REG_EBX: return "ctx->ebx";
        case X86_REG_ESP: return "ctx->esp";
        case X86_REG_EBP: return "ctx->ebp";
        case X86_REG_ESI: return "ctx->esi";
        case X86_REG_EDI: return "ctx->edi";
        default: return "";
    }
}

static std::string reg_read(x86_reg r) {
    switch (r) {
        case X86_REG_EAX: return "ctx->eax";
        case X86_REG_ECX: return "ctx->ecx";
        case X86_REG_EDX: return "ctx->edx";
        case X86_REG_EBX: return "ctx->ebx";
        case X86_REG_ESP: return "ctx->esp";
        case X86_REG_EBP: return "ctx->ebp";
        case X86_REG_ESI: return "ctx->esi";
        case X86_REG_EDI: return "ctx->edi";

        case X86_REG_AX: return "r16_get(ctx->eax)";
        case X86_REG_CX: return "r16_get(ctx->ecx)";
        case X86_REG_DX: return "r16_get(ctx->edx)";
        case X86_REG_BX: return "r16_get(ctx->ebx)";
        case X86_REG_SP: return "r16_get(ctx->esp)";
        case X86_REG_BP: return "r16_get(ctx->ebp)";
        case X86_REG_SI: return "r16_get(ctx->esi)";
        case X86_REG_DI: return "r16_get(ctx->edi)";

        case X86_REG_AL: return "r8l_get(ctx->eax)";
        case X86_REG_CL: return "r8l_get(ctx->ecx)";
        case X86_REG_DL: return "r8l_get(ctx->edx)";
        case X86_REG_BL: return "r8l_get(ctx->ebx)";

        case X86_REG_AH: return "r8h_get(ctx->eax)";
        case X86_REG_CH: return "r8h_get(ctx->ecx)";
        case X86_REG_DH: return "r8h_get(ctx->edx)";
        case X86_REG_BH: return "r8h_get(ctx->ebx)";

        // Segment registers (rarely read; flat model returns 0)
        case X86_REG_CS: case X86_REG_DS: case X86_REG_ES:
        case X86_REG_SS: case X86_REG_FS: case X86_REG_GS:
            return "0u";
        default: return "0u";
    }
}

static std::string reg_write(x86_reg r, const std::string& val) {
    switch (r) {
        case X86_REG_EAX: return "ctx->eax = (uint32_t)(" + val + ");";
        case X86_REG_ECX: return "ctx->ecx = (uint32_t)(" + val + ");";
        case X86_REG_EDX: return "ctx->edx = (uint32_t)(" + val + ");";
        case X86_REG_EBX: return "ctx->ebx = (uint32_t)(" + val + ");";
        case X86_REG_ESP: return "ctx->esp = (uint32_t)(" + val + ");";
        case X86_REG_EBP: return "ctx->ebp = (uint32_t)(" + val + ");";
        case X86_REG_ESI: return "ctx->esi = (uint32_t)(" + val + ");";
        case X86_REG_EDI: return "ctx->edi = (uint32_t)(" + val + ");";

        case X86_REG_AX: return "r16_set(&ctx->eax, (uint16_t)(" + val + "));";
        case X86_REG_CX: return "r16_set(&ctx->ecx, (uint16_t)(" + val + "));";
        case X86_REG_DX: return "r16_set(&ctx->edx, (uint16_t)(" + val + "));";
        case X86_REG_BX: return "r16_set(&ctx->ebx, (uint16_t)(" + val + "));";
        case X86_REG_SP: return "r16_set(&ctx->esp, (uint16_t)(" + val + "));";
        case X86_REG_BP: return "r16_set(&ctx->ebp, (uint16_t)(" + val + "));";
        case X86_REG_SI: return "r16_set(&ctx->esi, (uint16_t)(" + val + "));";
        case X86_REG_DI: return "r16_set(&ctx->edi, (uint16_t)(" + val + "));";

        case X86_REG_AL: return "r8l_set(&ctx->eax, (uint8_t)(" + val + "));";
        case X86_REG_CL: return "r8l_set(&ctx->ecx, (uint8_t)(" + val + "));";
        case X86_REG_DL: return "r8l_set(&ctx->edx, (uint8_t)(" + val + "));";
        case X86_REG_BL: return "r8l_set(&ctx->ebx, (uint8_t)(" + val + "));";

        case X86_REG_AH: return "r8h_set(&ctx->eax, (uint8_t)(" + val + "));";
        case X86_REG_CH: return "r8h_set(&ctx->ecx, (uint8_t)(" + val + "));";
        case X86_REG_DH: return "r8h_set(&ctx->edx, (uint8_t)(" + val + "));";
        case X86_REG_BH: return "r8h_set(&ctx->ebx, (uint8_t)(" + val + "));";
        default: return "/* ign reg write */";
    }
}

static std::string mem_addr_expr(const x86_op_mem& m) {
    std::string expr;
    auto add_term = [&](const std::string& t) {
        if (expr.empty()) expr = t;
        else expr += " + " + t;
    };
    if (m.segment == X86_REG_FS) {
        add_term("ctx->fs_base");
    }
    if (m.base != X86_REG_INVALID) {
        add_term(reg_read(m.base));
    }
    if (m.index != X86_REG_INVALID) {
        if (m.scale == 1) add_term(reg_read(m.index));
        else add_term("(" + reg_read(m.index) + " * " + std::to_string(m.scale) + "u)");
    }
    if (m.disp != 0 || expr.empty()) {
        add_term(hex32((uint32_t)m.disp));
    }
    return "(uint32_t)(" + expr + ")";
}

static std::string op_read(const cs_x86_op& op, uint8_t force_sz = 0) {
    uint8_t sz = force_sz ? force_sz : op.size;
    if (op.type == X86_OP_REG) {
        return reg_read(op.reg);
    } else if (op.type == X86_OP_IMM) {
        uint32_t v = (uint32_t)op.imm;
        if (sz == 1) return "(uint8_t)" + hex32(v & 0xFFu);
        if (sz == 2) return "(uint16_t)" + hex32(v & 0xFFFFu);
        return hex32(v);
    } else if (op.type == X86_OP_MEM) {
        std::string a = mem_addr_expr(op.mem);
        if (sz == 1) return "MEM8(" + a + ")";
        if (sz == 2) return "MEM16(" + a + ")";
        if (sz == 8) return "MEM64(" + a + ")";
        return "MEM32(" + a + ")";
    }
    return "0u";
}

static std::string op_write(const cs_x86_op& op, const std::string& val, uint8_t force_sz = 0) {
    uint8_t sz = force_sz ? force_sz : op.size;
    if (op.type == X86_OP_REG) {
        return reg_write(op.reg, val);
    } else if (op.type == X86_OP_MEM) {
        std::string a = mem_addr_expr(op.mem);
        if (sz == 1) return "MEM8(" + a + ") = (uint8_t)(" + val + ");";
        if (sz == 2) return "MEM16(" + a + ") = (uint16_t)(" + val + ");";
        if (sz == 8) return "MEM64(" + a + ") = (uint64_t)(" + val + ");";
        return "MEM32(" + a + ") = (uint32_t)(" + val + ");";
    }
    return "";
}

static std::string xmm_read_expr(const cs_x86_op& op) {
    if (op.type == X86_OP_REG) {
        int i = xmm_index(op.reg);
        if (i >= 0) return "ctx->xmm[" + std::to_string(i) + "]";
    }
    return "mem_read_xmm(" + mem_addr_expr(op.mem) + ")";
}

static std::string xmm_read_f32(const cs_x86_op& op) {
    if (op.type == X86_OP_REG) {
        int i = xmm_index(op.reg);
        if (i >= 0) return "ctx->xmm[" + std::to_string(i) + "].f[0]";
    }
    return "MEMF32(" + mem_addr_expr(op.mem) + ")";
}

static std::string xmm_read_f64(const cs_x86_op& op) {
    if (op.type == X86_OP_REG) {
        int i = xmm_index(op.reg);
        if (i >= 0) return "ctx->xmm[" + std::to_string(i) + "].d[0]";
    }
    return "MEMF64(" + mem_addr_expr(op.mem) + ")";
}

static std::string cc_for_suffix(uint32_t id) {
    switch (id) {
        case X86_INS_JO:  case X86_INS_SETO:  case X86_INS_CMOVO:  return "CC_O(ctx)";
        case X86_INS_JNO: case X86_INS_SETNO: case X86_INS_CMOVNO: return "CC_NO(ctx)";
        case X86_INS_JB:  case X86_INS_SETB:  case X86_INS_CMOVB:  return "CC_B(ctx)";
        case X86_INS_JAE: case X86_INS_SETAE: case X86_INS_CMOVAE: return "CC_AE(ctx)";
        case X86_INS_JE:  case X86_INS_SETE:  case X86_INS_CMOVE:  return "CC_E(ctx)";
        case X86_INS_JNE: case X86_INS_SETNE: case X86_INS_CMOVNE: return "CC_NE(ctx)";
        case X86_INS_JBE: case X86_INS_SETBE: case X86_INS_CMOVBE: return "CC_BE(ctx)";
        case X86_INS_JA:  case X86_INS_SETA:  case X86_INS_CMOVA:  return "CC_A(ctx)";
        case X86_INS_JS:  case X86_INS_SETS:  case X86_INS_CMOVS:  return "CC_S(ctx)";
        case X86_INS_JNS: case X86_INS_SETNS: case X86_INS_CMOVNS: return "CC_NS(ctx)";
        case X86_INS_JP:  case X86_INS_SETP:  case X86_INS_CMOVP:  return "CC_P(ctx)";
        case X86_INS_JNP: case X86_INS_SETNP: case X86_INS_CMOVNP: return "CC_NP(ctx)";
        case X86_INS_JL:  case X86_INS_SETL:  case X86_INS_CMOVL:  return "CC_L(ctx)";
        case X86_INS_JGE: case X86_INS_SETGE: case X86_INS_CMOVGE: return "CC_GE(ctx)";
        case X86_INS_JLE: case X86_INS_SETLE: case X86_INS_CMOVLE: return "CC_LE(ctx)";
        case X86_INS_JG:  case X86_INS_SETG:  case X86_INS_CMOVG:  return "CC_G(ctx)";
        default: return "0";
    }
}

static std::string fpu_read_mem(const cs_x86_op& op) {
    std::string a = mem_addr_expr(op.mem);
    if (op.size == 4) return "(double)MEMF32(" + a + ")";
    if (op.size == 8) return "MEMF64(" + a + ")";
    if (op.size == 10) {
        // 80-bit extended float -> IEEE double helper
        return "fpu_load80(" + a + ")";
    }
    return "(double)MEMF32(" + a + ")";
}

static std::string fpu_int_read_mem(const cs_x86_op& op) {
    std::string a = mem_addr_expr(op.mem);
    if (op.size == 2) return "(double)(int16_t)MEM16(" + a + ")";
    if (op.size == 4) return "(double)(int32_t)MEM32(" + a + ")";
    if (op.size == 8) return "(double)(int64_t)MEM64(" + a + ")";
    return "(double)(int32_t)MEM32(" + a + ")";
}

static std::string fpu_write_mem(const cs_x86_op& op, const std::string& val) {
    std::string a = mem_addr_expr(op.mem);
    if (op.size == 4) return "MEMF32(" + a + ") = (float)(" + val + ");";
    if (op.size == 8) return "MEMF64(" + a + ") = (double)(" + val + ");";
    return "MEMF32(" + a + ") = (float)(" + val + ");";
}

static std::string fpu_int_write_mem(const cs_x86_op& op, const std::string& val_int64) {
    std::string a = mem_addr_expr(op.mem);
    if (op.size == 2) return "MEM16(" + a + ") = (uint16_t)(int16_t)(" + val_int64 + ");";
    if (op.size == 4) return "MEM32(" + a + ") = (uint32_t)(int32_t)(" + val_int64 + ");";
    if (op.size == 8) return "MEM64(" + a + ") = (uint64_t)(int64_t)(" + val_int64 + ");";
    return "MEM32(" + a + ") = (uint32_t)(int32_t)(" + val_int64 + ");";
}

// Helper to emit a direct or thunk call
static void emit_target_call(std::ostringstream& os, uint32_t target_va, bool is_tail, const LiftContext& lctx) {
    auto tit = lctx.thunk_va_to_id.find(target_va);
    if (tit != lctx.thunk_va_to_id.end()) {
        os << "recomp_thunk(ctx, " << tit->second << "u);";
        if (is_tail) os << " return;";
    } else if (lctx.all_func_entries.count(target_va)) {
        os << fn_name(target_va) << "(ctx);";
        if (is_tail) os << " return;";
    } else {
        os << "recomp_icall(ctx, " << hex32(target_va) << ");";
        if (is_tail) os << " return;";
    }
}

std::string lift_function_to_c(const LoadedModule& mod, const FunctionCFG& fcfg, LiftContext& lctx) {
    std::ostringstream os;
    os << "void " << fn_name(fcfg.entry_va) << "(CpuCtx* ctx) {\n";
    // Native ARM64 fast paths for hot MSVC CRT routines in SantaClausInTrouble.exe
    if (fcfg.entry_va == 0x005C71C0u || fcfg.entry_va == 0x005C6320u) {
        // cdecl memmove / memcpy(dst, src, n)
        os << "    uint32_t dst = MEM32(ctx->esp + 4u);\n";
        os << "    uint32_t src = MEM32(ctx->esp + 8u);\n";
        os << "    uint32_t n   = MEM32(ctx->esp + 12u);\n";
        os << "    if (n) memmove(MEM_PTR(dst), MEM_PTR(src), n);\n";
        os << "    ctx->eax = dst;\n";
        os << "    ctx->esp += 4u; return;\n";
        os << "}\n";
        return os.str();
    }
    if (fcfg.entry_va == 0x005C7746u) {
        // cdecl tolower(int c) - bypasses MSVC per-char _LocaleUpdate/TlsGetValue overhead
        os << "    uint32_t c = MEM32(ctx->esp + 4u);\n";
        os << "    ctx->eax = (c >= 0x41u && c <= 0x5Au) ? (c + 0x20u) : c;\n";
        os << "    ctx->esp += 4u; return;\n";
        os << "}\n";
        return os.str();
    }
    if (fcfg.entry_va == 0x005C8170u) {
        // cdecl memchr(ptr, ch, count)
        os << "    uint32_t ptr = MEM32(ctx->esp + 4u);\n";
        os << "    int ch       = (int)(MEM32(ctx->esp + 8u) & 0xFFu);\n";
        os << "    uint32_t n   = MEM32(ctx->esp + 12u);\n";
        os << "    void* r = n ? memchr(MEM_PTR(ptr), ch, n) : NULL;\n";
        os << "    ctx->eax = r ? (uint32_t)((const uint8_t*)r - g_mem_base) : 0u;\n";
        os << "    ctx->esp += 4u; return;\n";
        os << "}\n";
        return os.str();
    }
    os << "    const uint32_t _entry_ret = MEM32(ctx->esp);\n";
    os << "    (void)_entry_ret;\n";
    bool need_entry_goto = (!fcfg.insns.empty() && fcfg.insns[0].va != fcfg.entry_va);
    if (need_entry_goto) {
        os << "    goto " << lbl_name(fcfg.entry_va) << ";\n";
    }

    std::unordered_set<uint32_t> present_insns;
    for (const auto& di : fcfg.insns) present_insns.insert(di.va);

    for (size_t idx = 0; idx < fcfg.insns.size(); idx++) {
        const DecodedInsn& di = fcfg.insns[idx];
        const cs_x86& x86 = di.detail;
        const cs_x86_op* ops = x86.operands;
        uint8_t nops = x86.op_count;
        uint32_t id = di.id;
        uint32_t va = di.va;
        uint32_t next_va = va + di.size;

        bool has_lock = (x86.prefix[0] == X86_PREFIX_LOCK);
        bool has_rep  = (x86.prefix[0] == X86_PREFIX_REP);
        bool has_repne = (x86.prefix[0] == X86_PREFIX_REPNE);

        if (fcfg.label_vas.count(va) || (need_entry_goto && va == fcfg.entry_va)) {
            os << lbl_name(va) << ":\n";
        }

        os << "    ";
        lctx.total_lifted_insns++;

        // High-FPS fix for SelfMoving::Update (0x0041D830, Buffer / Pusher_A..C):
        // The original instruction at 0x0041D922 loads a hardcoded 0.001f per-frame
        // displacement threshold and zeros speed whenever |new_pos - old_pos| < 0.001f.
        // Because first-frame acceleration from rest travels O(dt^2), Buffer stalls
        // above 111.8 FPS (e.g. 120Hz ProMotion), Pusher_A/B above 138.7 FPS, and
        // Pusher_C above 182.6 FPS. Zero speed only when actually hitting a joint stop.
        if (va == 0x0041D922u && fcfg.entry_va == 0x0041D830u) {
            os << "{ float _spd = MEMF32(ctx->esi + 0x58u); "
               << "double _raw = (double)ctx->xmm[3].f[0] + (double)_spd * (double)MEMF32(ctx->ebp + 0x08u); "
               << "float _jmin = MEMF32(ctx->eax + 0x10u); float _jmax = MEMF32(ctx->eax + 0x14u); "
               << "int _at_stop = (_raw <= (double)_jmin && _spd < 0.0f) || (_raw >= (double)_jmax && _spd > 0.0f); "
               << "XmmReg _z = {0}; _z.f[0] = _at_stop ? 1e30f : -1.0f; ctx->xmm[0] = _z; }\n";
            continue;
        }

        auto emit_alu_bin = [&](const char* fn8, const char* fn16, const char* fn32) {
            uint8_t sz = ops[0].size;
            const char* fn = (sz == 1) ? fn8 : (sz == 2) ? fn16 : fn32;
            std::string a = op_read(ops[0], sz);
            std::string b = op_read(ops[1], sz);
            os << op_write(ops[0], std::string(fn) + "(ctx, " + a + ", " + b + ")", sz);
        };

        auto emit_logic_bin = [&](const char* op_sym) {
            uint8_t sz = ops[0].size;
            const char* fn = (sz == 1) ? "op_logic8" : (sz == 2) ? "op_logic16" : "op_logic32";
            std::string a = op_read(ops[0], sz);
            std::string b = op_read(ops[1], sz);
            os << op_write(ops[0], std::string(fn) + "(ctx, (" + a + ") " + op_sym + " (" + b + "))", sz);
        };

        auto emit_shift = [&](const char* fn8, const char* fn16, const char* fn32) {
            uint8_t sz = ops[0].size;
            const char* fn = (sz == 1) ? fn8 : (sz == 2) ? fn16 : fn32;
            std::string a = op_read(ops[0], sz);
            std::string cnt = (nops >= 2) ? op_read(ops[1], 1) : "1u";
            os << op_write(ops[0], std::string(fn) + "(ctx, " + a + ", (uint8_t)(" + cnt + "))", sz);
        };

        bool handled = true;

        // Workaround for Capstone 5.0.x bug where SSE cmp<cc><ps|ss|pd|sd> pseudo-mnemonics map to wrong enum IDs (e.g. cmpleps -> X86_INS_CMPSB)!
        auto try_lift_sse_cmp_mnem = [&]() -> bool {
            const std::string& m = di.mnemonic;
            if (m.size() < 7 || m.rfind("cmp", 0) != 0) return false;
            std::string suf = m.substr(m.size() - 2);
            if (suf != "ps" && suf != "ss" && suf != "pd" && suf != "sd") return false;
            std::string cc = m.substr(3, m.size() - 5);
            int pred = -1;
            if (cc == "eq") pred = 0;
            else if (cc == "lt") pred = 1;
            else if (cc == "le") pred = 2;
            else if (cc == "unord") pred = 3;
            else if (cc == "neq") pred = 4;
            else if (cc == "nlt") pred = 5;
            else if (cc == "nle") pred = 6;
            else if (cc == "ord") pred = 7;
            if (pred < 0 || nops < 2 || ops[0].type != X86_OP_REG) return false;
            int d = xmm_index(ops[0].reg);
            if (d < 0) return false;
            if (suf == "ps") {
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].u32[_i] = sse_cmp_f32(ctx->xmm[" << d << "].f[_i], _s.f[_i], " << pred << "); }";
            } else if (suf == "ss") {
                os << "ctx->xmm[" << d << "].u32[0] = sse_cmp_f32(ctx->xmm[" << d << "].f[0], " << xmm_read_f32(ops[1]) << ", " << pred << ");";
            } else if (suf == "pd") {
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<2; _i++) ctx->xmm[" << d << "].u64[_i] = sse_cmp_f64(ctx->xmm[" << d << "].d[_i], _s.d[_i], " << pred << "); }";
            } else {
                os << "ctx->xmm[" << d << "].u64[0] = sse_cmp_f64(ctx->xmm[" << d << "].d[0], " << xmm_read_f64(ops[1]) << ", " << pred << ");";
            }
            return true;
        };

        if (try_lift_sse_cmp_mnem()) {
            os << "\n";
            continue;
        }

        switch (id) {
            // --- NOP / Hints / Barriers ---
            case X86_INS_NOP: case X86_INS_FNOP: case X86_INS_WAIT:
            case X86_INS_PREFETCH: case X86_INS_PREFETCHNTA: case X86_INS_PREFETCHT0: case X86_INS_PREFETCHT1:
            case X86_INS_PREFETCHT2: case X86_INS_PREFETCHW: case X86_INS_PAUSE:
            case X86_INS_CLFLUSH: case X86_INS_EMMS: case X86_INS_FEMMS:
                os << "; /* " << di.mnemonic << " */";
                break;
            case X86_INS_MOVNTQ:
                os << "MEM64(" << mem_addr_expr(ops[0].mem) << ") = ctx->mm[" << mm_index(ops[1].reg) << "];";
                break;
            case X86_INS_SFENCE: case X86_INS_LFENCE: case X86_INS_MFENCE:
                os << "__atomic_thread_fence(__ATOMIC_SEQ_CST);";
                break;
            case X86_INS_INT3:
                os << "recomp_unhandled(ctx, " << hex32(va) << ", \"int3\"); return;";
                break;
            case X86_INS_UD2:
                os << "recomp_unhandled(ctx, " << hex32(va) << ", \"ud2\"); return;";
                break;

            // --- Data Movement ---
            case X86_INS_MOV:
                if (ops[0].type == X86_OP_REG && (ops[0].reg == X86_REG_CS || ops[0].reg == X86_REG_DS ||
                    ops[0].reg == X86_REG_ES || ops[0].reg == X86_REG_FS || ops[0].reg == X86_REG_GS ||
                    ops[0].reg == X86_REG_SS)) {
                    os << "; /* mov seg */";
                } else {
                    os << op_write(ops[0], op_read(ops[1], ops[0].size), ops[0].size);
                }
                break;
            case X86_INS_MOVZX: {
                uint8_t src_sz = ops[1].size;
                std::string s = op_read(ops[1], src_sz);
                os << op_write(ops[0], "(uint32_t)(" + s + ")", ops[0].size);
                break;
            }
            case X86_INS_MOVSX: {
                uint8_t src_sz = ops[1].size;
                std::string s = op_read(ops[1], src_sz);
                std::string cast = (src_sz == 1) ? "(uint32_t)(int32_t)(int8_t)" : "(uint32_t)(int32_t)(int16_t)";
                os << op_write(ops[0], cast + "(" + s + ")", ops[0].size);
                break;
            }
            case X86_INS_LEA:
                os << op_write(ops[0], mem_addr_expr(ops[1].mem), ops[0].size);
                break;
            case X86_INS_XCHG: {
                uint8_t sz = ops[0].size;
                if (ops[0].type == X86_OP_MEM || ops[1].type == X86_OP_MEM) {
                    const auto& mop = (ops[0].type == X86_OP_MEM) ? ops[0] : ops[1];
                    const auto& rop = (ops[0].type == X86_OP_MEM) ? ops[1] : ops[0];
                    std::string ma = mem_addr_expr(mop.mem);
                    if (sz == 4) {
                        os << "{ uint32_t _v = " << op_read(rop, 4) << "; uint32_t _old = __atomic_exchange_n((uint32_t*)MEM_PTR(" << ma << "), _v, __ATOMIC_SEQ_CST); " << op_write(rop, "_old", 4) << " }";
                    } else if (sz == 2) {
                        os << "{ uint16_t _v = " << op_read(rop, 2) << "; uint16_t _old = __atomic_exchange_n((uint16_t*)MEM_PTR(" << ma << "), _v, __ATOMIC_SEQ_CST); " << op_write(rop, "_old", 2) << " }";
                    } else {
                        os << "{ uint8_t _v = " << op_read(rop, 1) << "; uint8_t _old = __atomic_exchange_n((uint8_t*)MEM_PTR(" << ma << "), _v, __ATOMIC_SEQ_CST); " << op_write(rop, "_old", 1) << " }";
                    }
                } else {
                    os << "{ uint32_t _t = " << op_read(ops[0], sz) << "; " << op_write(ops[0], op_read(ops[1], sz), sz) << " " << op_write(ops[1], "_t", sz) << " }";
                }
                break;
            }
            case X86_INS_CMPXCHG: {
                uint8_t sz = ops[0].size;
                std::string acc = (sz == 1) ? "r8l_get(ctx->eax)" : (sz == 2) ? "r16_get(ctx->eax)" : "ctx->eax";
                std::string acc_set = (sz == 1) ? "r8l_set(&ctx->eax, _exp);" : (sz == 2) ? "r16_set(&ctx->eax, _exp);" : "ctx->eax = _exp;";
                const char* utype = (sz == 1) ? "uint8_t" : (sz == 2) ? "uint16_t" : "uint32_t";
                const char* subfn = (sz == 1) ? "op_sub8" : (sz == 2) ? "op_sub16" : "op_sub32";
                if (ops[0].type == X86_OP_MEM) {
                    std::string ma = mem_addr_expr(ops[0].mem);
                    os << "{ " << utype << " _exp = " << acc << ", _des = (" << utype << ")" << op_read(ops[1], sz) << "; "
                       << "bool _ok = __atomic_compare_exchange_n((" << utype << "*)MEM_PTR(" << ma << "), &_exp, _des, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); "
                       << "(void)" << subfn << "(ctx, " << acc << ", _exp); if (!_ok) { " << acc_set << " } }";
                } else {
                    os << "{ " << utype << " _dst = (" << utype << ")" << op_read(ops[0], sz) << ", _exp = " << acc << "; "
                       << "(void)" << subfn << "(ctx, _exp, _dst); if (_exp == _dst) { " << op_write(ops[0], op_read(ops[1], sz), sz) << " } else { " << acc_set << " } }";
                }
                break;
            }
            case X86_INS_CMPXCHG8B: {
                std::string ma = mem_addr_expr(ops[0].mem);
                os << "{ uint64_t _exp = ((uint64_t)ctx->edx << 32) | ctx->eax; "
                   << "uint64_t _des = ((uint64_t)ctx->ecx << 32) | ctx->ebx; "
                   << "if (__atomic_compare_exchange_n((uint64_t*)MEM_PTR(" << ma << "), &_exp, _des, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) { ctx->zf = 1; } "
                   << "else { ctx->zf = 0; ctx->eax = (uint32_t)_exp; ctx->edx = (uint32_t)(_exp >> 32); } }";
                break;
            }
            case X86_INS_XADD: {
                uint8_t sz = ops[0].size;
                const char* utype = (sz == 1) ? "uint8_t" : (sz == 2) ? "uint16_t" : "uint32_t";
                const char* addfn = (sz == 1) ? "op_add8" : (sz == 2) ? "op_add16" : "op_add32";
                if (ops[0].type == X86_OP_MEM && has_lock) {
                    std::string ma = mem_addr_expr(ops[0].mem);
                    os << "{ " << utype << " _inc = (" << utype << ")" << op_read(ops[1], sz) << "; "
                       << utype << " _old = __atomic_fetch_add((" << utype << "*)MEM_PTR(" << ma << "), _inc, __ATOMIC_SEQ_CST); "
                       << "(void)" << addfn << "(ctx, _old, _inc); " << op_write(ops[1], "_old", sz) << " }";
                } else {
                    os << "{ " << utype << " _a = (" << utype << ")" << op_read(ops[0], sz) << ", _b = (" << utype << ")" << op_read(ops[1], sz) << "; "
                       << utype << " _r = " << addfn << "(ctx, _a, _b); " << op_write(ops[0], "_r", sz) << " " << op_write(ops[1], "_a", sz) << " }";
                }
                break;
            }
            case X86_INS_BSWAP:
                os << op_write(ops[0], "__builtin_bswap32(" + op_read(ops[0], 4) + ")", 4);
                break;

            // --- Stack ---
            case X86_INS_PUSH:
                if (ops[0].size == 2) os << "push16(ctx, (uint16_t)(" << op_read(ops[0], 2) << "));";
                else os << "push32(ctx, (uint32_t)(" << op_read(ops[0], 4) << "));";
                break;
            case X86_INS_POP:
                if (ops[0].size == 2) os << "{ uint16_t _p = pop16(ctx); " << op_write(ops[0], "_p", 2) << " }";
                else os << "{ uint32_t _p = pop32(ctx); " << op_write(ops[0], "_p", 4) << " }";
                break;
            case X86_INS_PUSHAL:
                os << "{ uint32_t _sp = ctx->esp; push32(ctx, ctx->eax); push32(ctx, ctx->ecx); push32(ctx, ctx->edx); push32(ctx, ctx->ebx); push32(ctx, _sp); push32(ctx, ctx->ebp); push32(ctx, ctx->esi); push32(ctx, ctx->edi); }";
                break;
            case X86_INS_POPAL:
                os << "{ ctx->edi = pop32(ctx); ctx->esi = pop32(ctx); ctx->ebp = pop32(ctx); (void)pop32(ctx); ctx->ebx = pop32(ctx); ctx->edx = pop32(ctx); ctx->ecx = pop32(ctx); ctx->eax = pop32(ctx); }";
                break;
            case X86_INS_PUSHFD:
                os << "push32(ctx, get_eflags(ctx));";
                break;
            case X86_INS_POPFD:
                os << "set_eflags(ctx, pop32(ctx));";
                break;
            case X86_INS_LEAVE:
                os << "{ ctx->esp = ctx->ebp; ctx->ebp = pop32(ctx); }";
                break;
            case X86_INS_ENTER: {
                uint32_t alloc_sz = (uint32_t)ops[0].imm;
                os << "{ push32(ctx, ctx->ebp); ctx->ebp = ctx->esp; ctx->esp -= " << hex32(alloc_sz) << "; }";
                break;
            }

            // --- Sign extension ---
            case X86_INS_CDQ:
                os << "ctx->edx = ((int32_t)ctx->eax < 0) ? 0xFFFFFFFFu : 0u;";
                break;
            case X86_INS_CWD:
                os << "r16_set(&ctx->edx, ((int16_t)r16_get(ctx->eax) < 0) ? 0xFFFFu : 0u);";
                break;
            case X86_INS_CWDE:
                os << "ctx->eax = (uint32_t)(int32_t)(int16_t)r16_get(ctx->eax);";
                break;
            case X86_INS_CBW:
                os << "r16_set(&ctx->eax, (uint16_t)(int16_t)(int8_t)r8l_get(ctx->eax));";
                break;

            // --- Flags ---
            case X86_INS_LAHF: os << "op_lahf(ctx);"; break;
            case X86_INS_SAHF: os << "op_sahf(ctx);"; break;
            case X86_INS_CLC:  os << "ctx->cf = 0;"; break;
            case X86_INS_STC:  os << "ctx->cf = 1;"; break;
            case X86_INS_CMC:  os << "ctx->cf ^= 1;"; break;
            case X86_INS_CLD:  os << "ctx->df = 0;"; break;
            case X86_INS_STD:  os << "ctx->df = 1;"; break;
            case X86_INS_SALC: os << "r8l_set(&ctx->eax, ctx->cf ? 0xFFu : 0u);"; break;

            // --- ALU ---
            case X86_INS_ADD:
                if (has_lock && ops[0].type == X86_OP_MEM && ops[0].size == 4) {
                    std::string ma = mem_addr_expr(ops[0].mem);
                    os << "{ uint32_t _b = " << op_read(ops[1], 4) << "; uint32_t _old = __atomic_fetch_add((uint32_t*)MEM_PTR(" << ma << "), _b, __ATOMIC_SEQ_CST); (void)op_add32(ctx, _old, _b); }";
                } else emit_alu_bin("op_add8", "op_add16", "op_add32");
                break;
            case X86_INS_ADC: emit_alu_bin("op_adc8", "op_adc16", "op_adc32"); break;
            case X86_INS_SUB:
                if (has_lock && ops[0].type == X86_OP_MEM && ops[0].size == 4) {
                    std::string ma = mem_addr_expr(ops[0].mem);
                    os << "{ uint32_t _b = " << op_read(ops[1], 4) << "; uint32_t _old = __atomic_fetch_sub((uint32_t*)MEM_PTR(" << ma << "), _b, __ATOMIC_SEQ_CST); (void)op_sub32(ctx, _old, _b); }";
                } else emit_alu_bin("op_sub8", "op_sub16", "op_sub32");
                break;
            case X86_INS_SBB: emit_alu_bin("op_sbb8", "op_sbb16", "op_sbb32"); break;
            case X86_INS_CMP: {
                uint8_t sz = ops[0].size;
                const char* fn = (sz == 1) ? "op_sub8" : (sz == 2) ? "op_sub16" : "op_sub32";
                os << "(void)" << fn << "(ctx, " << op_read(ops[0], sz) << ", " << op_read(ops[1], sz) << ");";
                break;
            }
            case X86_INS_INC: {
                uint8_t sz = ops[0].size;
                if (has_lock && ops[0].type == X86_OP_MEM && sz == 4) {
                    std::string ma = mem_addr_expr(ops[0].mem);
                    os << "{ uint32_t _old = __atomic_fetch_add((uint32_t*)MEM_PTR(" << ma << "), 1u, __ATOMIC_SEQ_CST); (void)op_inc32(ctx, _old); }";
                } else {
                    const char* fn = (sz == 1) ? "op_inc8" : (sz == 2) ? "op_inc16" : "op_inc32";
                    os << op_write(ops[0], std::string(fn) + "(ctx, " + op_read(ops[0], sz) + ")", sz);
                }
                break;
            }
            case X86_INS_DEC: {
                uint8_t sz = ops[0].size;
                if (has_lock && ops[0].type == X86_OP_MEM && sz == 4) {
                    std::string ma = mem_addr_expr(ops[0].mem);
                    os << "{ uint32_t _old = __atomic_fetch_sub((uint32_t*)MEM_PTR(" << ma << "), 1u, __ATOMIC_SEQ_CST); (void)op_dec32(ctx, _old); }";
                } else {
                    const char* fn = (sz == 1) ? "op_dec8" : (sz == 2) ? "op_dec16" : "op_dec32";
                    os << op_write(ops[0], std::string(fn) + "(ctx, " + op_read(ops[0], sz) + ")", sz);
                }
                break;
            }
            case X86_INS_NEG: {
                uint8_t sz = ops[0].size;
                const char* fn = (sz == 1) ? "op_neg8" : (sz == 2) ? "op_neg16" : "op_neg32";
                os << op_write(ops[0], std::string(fn) + "(ctx, " + op_read(ops[0], sz) + ")", sz);
                break;
            }
            case X86_INS_NOT: {
                uint8_t sz = ops[0].size;
                os << op_write(ops[0], "~(" + op_read(ops[0], sz) + ")", sz);
                break;
            }
            case X86_INS_AND:
                if (has_lock && ops[0].type == X86_OP_MEM && ops[0].size == 4) {
                    std::string ma = mem_addr_expr(ops[0].mem);
                    os << "{ uint32_t _b = " << op_read(ops[1], 4) << "; uint32_t _old = __atomic_fetch_and((uint32_t*)MEM_PTR(" << ma << "), _b, __ATOMIC_SEQ_CST); (void)op_logic32(ctx, _old & _b); }";
                } else emit_logic_bin("&");
                break;
            case X86_INS_OR:
                if (has_lock && ops[0].type == X86_OP_MEM && ops[0].size == 4) {
                    std::string ma = mem_addr_expr(ops[0].mem);
                    os << "{ uint32_t _b = " << op_read(ops[1], 4) << "; uint32_t _old = __atomic_fetch_or((uint32_t*)MEM_PTR(" << ma << "), _b, __ATOMIC_SEQ_CST); (void)op_logic32(ctx, _old | _b); }";
                } else emit_logic_bin("|");
                break;
            case X86_INS_XOR:
                if (ops[0].type == X86_OP_REG && ops[1].type == X86_OP_REG && ops[0].reg == ops[1].reg) {
                    os << op_write(ops[0], "0u", ops[0].size) << " ctx->cf=0; ctx->of=0; ctx->sf=0; ctx->zf=1; ctx->pf=1;";
                } else emit_logic_bin("^");
                break;
            case X86_INS_TEST: {
                uint8_t sz = ops[0].size;
                const char* fn = (sz == 1) ? "op_logic8" : (sz == 2) ? "op_logic16" : "op_logic32";
                os << "(void)" << fn << "(ctx, (" << op_read(ops[0], sz) << ") & (" << op_read(ops[1], sz) << "));";
                break;
            }

            // --- Multiply / Divide ---
            case X86_INS_MUL: {
                uint8_t sz = ops[0].size;
                if (sz == 1) {
                    os << "{ uint16_t _r = (uint16_t)r8l_get(ctx->eax) * (uint16_t)" << op_read(ops[0], 1) << "; r16_set(&ctx->eax, _r); ctx->cf = ctx->of = ((_r >> 8) != 0); }";
                } else if (sz == 2) {
                    os << "{ uint32_t _r = (uint32_t)r16_get(ctx->eax) * (uint32_t)" << op_read(ops[0], 2) << "; r16_set(&ctx->eax, (uint16_t)_r); r16_set(&ctx->edx, (uint16_t)(_r >> 16)); ctx->cf = ctx->of = ((_r >> 16) != 0); }";
                } else {
                    os << "{ uint64_t _r = (uint64_t)ctx->eax * (uint64_t)" << op_read(ops[0], 4) << "; ctx->eax = (uint32_t)_r; ctx->edx = (uint32_t)(_r >> 32); ctx->cf = ctx->of = (ctx->edx != 0); }";
                }
                break;
            }
            case X86_INS_IMUL: {
                uint8_t sz = ops[0].size;
                if (nops == 1) {
                    if (sz == 1) {
                        os << "{ int16_t _r = (int16_t)(int8_t)r8l_get(ctx->eax) * (int16_t)(int8_t)" << op_read(ops[0], 1) << "; r16_set(&ctx->eax, (uint16_t)_r); ctx->cf = ctx->of = ((int16_t)(int8_t)_r != _r); }";
                    } else if (sz == 2) {
                        os << "{ int32_t _r = (int32_t)(int16_t)r16_get(ctx->eax) * (int32_t)(int16_t)" << op_read(ops[0], 2) << "; r16_set(&ctx->eax, (uint16_t)_r); r16_set(&ctx->edx, (uint16_t)(_r >> 16)); ctx->cf = ctx->of = ((int32_t)(int16_t)_r != _r); }";
                    } else {
                        os << "{ int64_t _r = (int64_t)(int32_t)ctx->eax * (int64_t)(int32_t)" << op_read(ops[0], 4) << "; ctx->eax = (uint32_t)_r; ctx->edx = (uint32_t)((uint64_t)_r >> 32); ctx->cf = ctx->of = ((int64_t)(int32_t)_r != _r); }";
                    }
                } else if (nops == 2) {
                    if (sz == 2) os << op_write(ops[0], "op_imul16(ctx, (int16_t)(" + op_read(ops[0], 2) + "), (int16_t)(" + op_read(ops[1], 2) + "))", 2);
                    else os << op_write(ops[0], "op_imul32(ctx, (int32_t)(" + op_read(ops[0], 4) + "), (int32_t)(" + op_read(ops[1], 4) + "))", 4);
                } else if (nops == 3) {
                    if (sz == 2) os << op_write(ops[0], "op_imul16(ctx, (int16_t)(" + op_read(ops[1], 2) + "), (int16_t)(" + op_read(ops[2], 2) + "))", 2);
                    else os << op_write(ops[0], "op_imul32(ctx, (int32_t)(" + op_read(ops[1], 4) + "), (int32_t)(" + op_read(ops[2], 4) + "))", 4);
                }
                break;
            }
            case X86_INS_DIV: {
                uint8_t sz = ops[0].size;
                if (sz == 1) {
                    os << "{ uint16_t _n = r16_get(ctx->eax); uint8_t _d = " << op_read(ops[0], 1) << "; r8l_set(&ctx->eax, (uint8_t)(_n / _d)); r8h_set(&ctx->eax, (uint8_t)(_n % _d)); }";
                } else if (sz == 2) {
                    os << "{ uint32_t _n = ((uint32_t)r16_get(ctx->edx) << 16) | r16_get(ctx->eax); uint16_t _d = " << op_read(ops[0], 2) << "; r16_set(&ctx->eax, (uint16_t)(_n / _d)); r16_set(&ctx->edx, (uint16_t)(_n % _d)); }";
                } else {
                    os << "{ uint64_t _n = ((uint64_t)ctx->edx << 32) | ctx->eax; uint32_t _d = " << op_read(ops[0], 4) << "; ctx->eax = (uint32_t)(_n / _d); ctx->edx = (uint32_t)(_n % _d); }";
                }
                break;
            }
            case X86_INS_IDIV: {
                uint8_t sz = ops[0].size;
                if (sz == 1) {
                    os << "{ int16_t _n = (int16_t)r16_get(ctx->eax); int8_t _d = (int8_t)" << op_read(ops[0], 1) << "; r8l_set(&ctx->eax, (uint8_t)(int8_t)(_n / _d)); r8h_set(&ctx->eax, (uint8_t)(int8_t)(_n % _d)); }";
                } else if (sz == 2) {
                    os << "{ int32_t _n = (int32_t)(((uint32_t)r16_get(ctx->edx) << 16) | r16_get(ctx->eax)); int16_t _d = (int16_t)" << op_read(ops[0], 2) << "; r16_set(&ctx->eax, (uint16_t)(int16_t)(_n / _d)); r16_set(&ctx->edx, (uint16_t)(int16_t)(_n % _d)); }";
                } else {
                    os << "{ int64_t _n = (int64_t)(((uint64_t)ctx->edx << 32) | ctx->eax); int32_t _d = (int32_t)" << op_read(ops[0], 4) << "; ctx->eax = (uint32_t)(int32_t)(_n / _d); ctx->edx = (uint32_t)(int32_t)(_n % _d); }";
                }
                break;
            }

            // --- Shifts / Rotates ---
            case X86_INS_SHL: case X86_INS_SAL: emit_shift("op_shl8", "op_shl16", "op_shl32"); break;
            case X86_INS_SHR: emit_shift("op_shr8", "op_shr16", "op_shr32"); break;
            case X86_INS_SAR: emit_shift("op_sar8", "op_sar16", "op_sar32"); break;
            case X86_INS_ROL: emit_shift("op_rol8", "op_rol16", "op_rol32"); break;
            case X86_INS_ROR: emit_shift("op_ror8", "op_ror16", "op_ror32"); break;
            case X86_INS_RCL: emit_shift("op_rcl8", "op_rcl32", "op_rcl32"); break;
            case X86_INS_RCR: emit_shift("op_rcr8", "op_rcr32", "op_rcr32"); break;
            case X86_INS_SHLD: {
                uint8_t sz = ops[0].size;
                const char* fn = (sz == 2) ? "op_shld16" : "op_shld32";
                os << op_write(ops[0], std::string(fn) + "(ctx, " + op_read(ops[0], sz) + ", " + op_read(ops[1], sz) + ", (uint8_t)(" + op_read(ops[2], 1) + "))", sz);
                break;
            }
            case X86_INS_SHRD: {
                uint8_t sz = ops[0].size;
                const char* fn = (sz == 2) ? "op_shrd16" : "op_shrd32";
                os << op_write(ops[0], std::string(fn) + "(ctx, " + op_read(ops[0], sz) + ", " + op_read(ops[1], sz) + ", (uint8_t)(" + op_read(ops[2], 1) + "))", sz);
                break;
            }

            // --- Bit Test & Scan ---
            case X86_INS_BT: case X86_INS_BTS: case X86_INS_BTR: case X86_INS_BTC: {
                uint8_t sz = ops[0].size;
                uint32_t bits = sz * 8u;
                std::string bit = op_read(ops[1], sz);
                if (ops[0].type == X86_OP_REG) {
                    os << "{ uint32_t _b = (" << bit << ") & " << (bits - 1) << "u; uint32_t _v = " << op_read(ops[0], sz) << "; ctx->cf = (_v >> _b) & 1u;";
                    if (id == X86_INS_BTS) os << " " << op_write(ops[0], "_v | (1u << _b)", sz);
                    else if (id == X86_INS_BTR) os << " " << op_write(ops[0], "_v & ~(1u << _b)", sz);
                    else if (id == X86_INS_BTC) os << " " << op_write(ops[0], "_v ^ (1u << _b)", sz);
                    os << " }";
                } else {
                    std::string ma = mem_addr_expr(ops[0].mem);
                    // Memory BT with register offset can span beyond 32 bits!
                    if (ops[1].type == X86_OP_IMM) {
                        os << "{ uint32_t _b = (" << bit << ") & " << (bits - 1) << "u; uint32_t _a = " << ma << "; uint32_t _v = MEM32(_a); ctx->cf = (_v >> _b) & 1u;";
                    } else {
                        os << "{ int32_t _sb = (int32_t)(" << bit << "); uint32_t _a = " << ma << " + (uint32_t)((_sb >> 5) * 4); uint32_t _b = (uint32_t)(_sb & 31); uint32_t _v = MEM32(_a); ctx->cf = (_v >> _b) & 1u;";
                    }
                    if (id == X86_INS_BTS) os << " MEM32(_a) = _v | (1u << _b);";
                    else if (id == X86_INS_BTR) os << " MEM32(_a) = _v & ~(1u << _b);";
                    else if (id == X86_INS_BTC) os << " MEM32(_a) = _v ^ (1u << _b);";
                    os << " }";
                }
                break;
            }
            case X86_INS_BSF:
                os << op_write(ops[0], "op_bsf32(ctx, " + op_read(ops[0], 4) + ", " + op_read(ops[1], 4) + ")", ops[0].size);
                break;
            case X86_INS_BSR:
                os << op_write(ops[0], "op_bsr32(ctx, " + op_read(ops[0], 4) + ", " + op_read(ops[1], 4) + ")", ops[0].size);
                break;

            // --- SETcc / CMOVcc ---
            case X86_INS_SETO: case X86_INS_SETNO: case X86_INS_SETB: case X86_INS_SETAE:
            case X86_INS_SETE: case X86_INS_SETNE: case X86_INS_SETBE: case X86_INS_SETA:
            case X86_INS_SETS: case X86_INS_SETNS: case X86_INS_SETP: case X86_INS_SETNP:
            case X86_INS_SETL: case X86_INS_SETGE: case X86_INS_SETLE: case X86_INS_SETG:
                os << op_write(ops[0], "(" + cc_for_suffix(id) + ") ? 1u : 0u", 1);
                break;
            case X86_INS_CMOVO: case X86_INS_CMOVNO: case X86_INS_CMOVB: case X86_INS_CMOVAE:
            case X86_INS_CMOVE: case X86_INS_CMOVNE: case X86_INS_CMOVBE: case X86_INS_CMOVA:
            case X86_INS_CMOVS: case X86_INS_CMOVNS: case X86_INS_CMOVP: case X86_INS_CMOVNP:
            case X86_INS_CMOVL: case X86_INS_CMOVGE: case X86_INS_CMOVLE: case X86_INS_CMOVG:
                os << "if (" << cc_for_suffix(id) << ") { " << op_write(ops[0], op_read(ops[1], ops[0].size), ops[0].size) << " }";
                break;

            // --- String Ops ---
            case X86_INS_MOVSB: case X86_INS_MOVSW: case X86_INS_MOVSD: {
                // Note: Capstone uses X86_INS_MOVSD for BOTH string movsd (0 ops or mem/mem) and SSE movsd (xmm)!
                bool is_sse = (nops == 2 && (ops[0].type == X86_OP_REG || ops[1].type == X86_OP_REG));
                if (id == X86_INS_MOVSD && is_sse) {
                    if (ops[0].type == X86_OP_REG && ops[1].type == X86_OP_REG) {
                        os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].u64[0] = ctx->xmm[" << xmm_index(ops[1].reg) << "].u64[0];";
                    } else if (ops[0].type == X86_OP_REG && ops[1].type == X86_OP_MEM) {
                        int d = xmm_index(ops[0].reg);
                        os << "{ ctx->xmm[" << d << "].u64[0] = MEM64(" << mem_addr_expr(ops[1].mem) << "); ctx->xmm[" << d << "].u64[1] = 0ull; }";
                    } else {
                        os << "MEM64(" << mem_addr_expr(ops[0].mem) << ") = ctx->xmm[" << xmm_index(ops[1].reg) << "].u64[0];";
                    }
                    break;
                }
                int step = (id == X86_INS_MOVSB) ? 1 : (id == X86_INS_MOVSW) ? 2 : 4;
                const char* m = (step == 1) ? "MEM8" : (step == 2) ? "MEM16" : "MEM32";
                if (has_rep) {
                    os << "{ int32_t _d = ctx->df ? -" << step << " : " << step << "; while (ctx->ecx) { " << m << "(ctx->edi) = " << m << "(ctx->esi); ctx->esi += (uint32_t)_d; ctx->edi += (uint32_t)_d; ctx->ecx--; } }";
                } else {
                    os << "{ int32_t _d = ctx->df ? -" << step << " : " << step << "; " << m << "(ctx->edi) = " << m << "(ctx->esi); ctx->esi += (uint32_t)_d; ctx->edi += (uint32_t)_d; }";
                }
                break;
            }
            case X86_INS_STOSB: case X86_INS_STOSW: case X86_INS_STOSD: {
                int step = (id == X86_INS_STOSB) ? 1 : (id == X86_INS_STOSW) ? 2 : 4;
                const char* m = (step == 1) ? "MEM8" : (step == 2) ? "MEM16" : "MEM32";
                const char* val = (step == 1) ? "r8l_get(ctx->eax)" : (step == 2) ? "r16_get(ctx->eax)" : "ctx->eax";
                if (has_rep) {
                    os << "{ int32_t _d = ctx->df ? -" << step << " : " << step << "; while (ctx->ecx) { " << m << "(ctx->edi) = " << val << "; ctx->edi += (uint32_t)_d; ctx->ecx--; } }";
                } else {
                    os << "{ int32_t _d = ctx->df ? -" << step << " : " << step << "; " << m << "(ctx->edi) = " << val << "; ctx->edi += (uint32_t)_d; }";
                }
                break;
            }
            case X86_INS_LODSB: case X86_INS_LODSW: case X86_INS_LODSD: {
                int step = (id == X86_INS_LODSB) ? 1 : (id == X86_INS_LODSW) ? 2 : 4;
                const char* body = (step == 1) ? "r8l_set(&ctx->eax, MEM8(ctx->esi));"
                                 : (step == 2) ? "r16_set(&ctx->eax, MEM16(ctx->esi));"
                                               : "ctx->eax = MEM32(ctx->esi);";
                if (has_rep) {
                    os << "{ int32_t _d = ctx->df ? -" << step << " : " << step << "; while (ctx->ecx) { " << body << " ctx->esi += (uint32_t)_d; ctx->ecx--; } }";
                } else {
                    os << "{ int32_t _d = ctx->df ? -" << step << " : " << step << "; " << body << " ctx->esi += (uint32_t)_d; }";
                }
                break;
            }
            case X86_INS_SCASB: case X86_INS_SCASW: case X86_INS_SCASD: {
                int step = (id == X86_INS_SCASB) ? 1 : (id == X86_INS_SCASW) ? 2 : 4;
                const char* fn = (step == 1) ? "op_sub8(ctx, r8l_get(ctx->eax), MEM8(ctx->edi))"
                               : (step == 2) ? "op_sub16(ctx, r16_get(ctx->eax), MEM16(ctx->edi))"
                                             : "op_sub32(ctx, ctx->eax, MEM32(ctx->edi))";
                if (has_rep || has_repne) {
                    const char* cond = has_rep ? "ctx->zf" : "!ctx->zf";
                    os << "{ int32_t _d = ctx->df ? -" << step << " : " << step << "; while (ctx->ecx) { (void)" << fn << "; ctx->edi += (uint32_t)_d; ctx->ecx--; if (!(" << cond << ")) break; } }";
                } else {
                    os << "{ int32_t _d = ctx->df ? -" << step << " : " << step << "; (void)" << fn << "; ctx->edi += (uint32_t)_d; }";
                }
                break;
            }
            case X86_INS_CMPSB: case X86_INS_CMPSW: case X86_INS_CMPSD: {
                // Note: Capstone uses X86_INS_CMPSD for BOTH string cmpsd and SSE cmpsd!
                bool is_sse = (nops >= 2 && ops[0].type == X86_OP_REG);
                if (id == X86_INS_CMPSD && is_sse) {
                    int d = xmm_index(ops[0].reg);
                    int pred = (x86.sse_cc != X86_SSE_CC_INVALID) ? ((int)x86.sse_cc - 1) : ((nops >= 3) ? (int)ops[2].imm : 0);
                    os << "ctx->xmm[" << d << "].u64[0] = sse_cmp_f64(ctx->xmm[" << d << "].d[0], " << xmm_read_f64(ops[1]) << ", " << pred << ");";
                    break;
                }
                int step = (id == X86_INS_CMPSB) ? 1 : (id == X86_INS_CMPSW) ? 2 : 4;
                const char* fn = (step == 1) ? "op_sub8(ctx, MEM8(ctx->esi), MEM8(ctx->edi))"
                               : (step == 2) ? "op_sub16(ctx, MEM16(ctx->esi), MEM16(ctx->edi))"
                                             : "op_sub32(ctx, MEM32(ctx->esi), MEM32(ctx->edi))";
                if (has_rep || has_repne) {
                    const char* cond = has_rep ? "ctx->zf" : "!ctx->zf";
                    os << "{ int32_t _d = ctx->df ? -" << step << " : " << step << "; while (ctx->ecx) { (void)" << fn << "; ctx->esi += (uint32_t)_d; ctx->edi += (uint32_t)_d; ctx->ecx--; if (!(" << cond << ")) break; } }";
                } else {
                    os << "{ int32_t _d = ctx->df ? -" << step << " : " << step << "; (void)" << fn << "; ctx->esi += (uint32_t)_d; ctx->edi += (uint32_t)_d; }";
                }
                break;
            }
            case X86_INS_XLATB:
                os << "r8l_set(&ctx->eax, MEM8(ctx->ebx + (uint32_t)r8l_get(ctx->eax)));";
                break;

            // --- Control Flow ---
            case X86_INS_CALL: {
                if (ops[0].type == X86_OP_IMM) {
                    uint32_t tgt = (uint32_t)ops[0].imm;
                    if (tgt == next_va) {
                        // PIC get-EIP idiom: call +5; pop reg
                        os << "push32(ctx, " << hex32(next_va) << ");";
                    } else {
                        os << "push32(ctx, " << hex32(next_va) << "); ";
                        emit_target_call(os, tgt, false, lctx);
                    }
                } else if (ops[0].type == X86_OP_MEM && ops[0].mem.base == X86_REG_INVALID && ops[0].mem.index == X86_REG_INVALID) {
                    uint32_t slot = (uint32_t)ops[0].mem.disp;
                    auto it = mod.iat_va_to_import.find(slot);
                    if (it != mod.iat_va_to_import.end() && mod.imports[it->second].resolved_va != 0) {
                        os << "push32(ctx, " << hex32(next_va) << "); ";
                        emit_target_call(os, mod.imports[it->second].resolved_va, false, lctx);
                    } else {
                        os << "{ uint32_t _t = " << op_read(ops[0], 4) << "; push32(ctx, " << hex32(next_va) << "); recomp_icall(ctx, _t); }";
                    }
                } else {
                    os << "{ uint32_t _t = " << op_read(ops[0], 4) << "; push32(ctx, " << hex32(next_va) << "); recomp_icall(ctx, _t); }";
                }
                break;
            }
            case X86_INS_JMP: {
                if (ops[0].type == X86_OP_IMM) {
                    uint32_t tgt = (uint32_t)ops[0].imm;
                    if (fcfg.label_vas.count(tgt)) {
                        os << "goto " << lbl_name(tgt) << ";";
                    } else {
                        emit_target_call(os, tgt, true, lctx);
                    }
                } else {
                    auto jtit = fcfg.jump_tables.find(va);
                    if (jtit != fcfg.jump_tables.end()) {
                        os << "{ uint32_t _jt = " << op_read(ops[0], 4) << "; switch (_jt) {\n";
                        std::unordered_set<uint32_t> seen_cases;
                        for (uint32_t tgt : jtit->second) {
                            if (seen_cases.insert(tgt).second && fcfg.label_vas.count(tgt)) {
                                os << "        case " << hex32(tgt) << ": goto " << lbl_name(tgt) << ";\n";
                            }
                        }
                        os << "        default: if (_jt == _entry_ret) return; recomp_icall(ctx, _jt); return; } }";
                    } else if (ops[0].type == X86_OP_MEM && ops[0].mem.base == X86_REG_INVALID && ops[0].mem.index == X86_REG_INVALID) {
                        uint32_t slot = (uint32_t)ops[0].mem.disp;
                        auto it = mod.iat_va_to_import.find(slot);
                        if (it != mod.iat_va_to_import.end() && mod.imports[it->second].resolved_va != 0) {
                            emit_target_call(os, mod.imports[it->second].resolved_va, true, lctx);
                        } else {
                            os << "{ uint32_t _jt = " << op_read(ops[0], 4) << "; if (_jt == _entry_ret) return; recomp_icall(ctx, _jt); return; }";
                        }
                    } else {
                        os << "{ uint32_t _jt = " << op_read(ops[0], 4) << "; if (_jt == _entry_ret) return; recomp_icall(ctx, _jt); return; }";
                    }
                }
                break;
            }
            case X86_INS_JO: case X86_INS_JNO: case X86_INS_JB: case X86_INS_JAE:
            case X86_INS_JE: case X86_INS_JNE: case X86_INS_JBE: case X86_INS_JA:
            case X86_INS_JS: case X86_INS_JNS: case X86_INS_JP: case X86_INS_JNP:
            case X86_INS_JL: case X86_INS_JGE: case X86_INS_JLE: case X86_INS_JG: {
                uint32_t tgt = (uint32_t)ops[0].imm;
                os << "if (" << cc_for_suffix(id) << ") { ";
                if (fcfg.label_vas.count(tgt)) os << "goto " << lbl_name(tgt) << "; }";
                else { emit_target_call(os, tgt, true, lctx); os << " }"; }
                break;
            }
            case X86_INS_JECXZ: case X86_INS_JCXZ: {
                uint32_t tgt = (uint32_t)ops[0].imm;
                const char* cond = (id == X86_INS_JECXZ) ? "ctx->ecx == 0" : "r16_get(ctx->ecx) == 0";
                os << "if (" << cond << ") { ";
                if (fcfg.label_vas.count(tgt)) os << "goto " << lbl_name(tgt) << "; }";
                else { emit_target_call(os, tgt, true, lctx); os << " }"; }
                break;
            }
            case X86_INS_LOOP: case X86_INS_LOOPE: case X86_INS_LOOPNE: {
                uint32_t tgt = (uint32_t)ops[0].imm;
                const char* extra = (id == X86_INS_LOOP) ? "" : (id == X86_INS_LOOPE) ? " && ctx->zf" : " && !ctx->zf";
                os << "if (--ctx->ecx != 0" << extra << ") { ";
                if (fcfg.label_vas.count(tgt)) os << "goto " << lbl_name(tgt) << "; }";
                else { emit_target_call(os, tgt, true, lctx); os << " }"; }
                break;
            }
            case X86_INS_RET: {
                uint32_t imm = (nops >= 1 && ops[0].type == X86_OP_IMM) ? (uint32_t)ops[0].imm : 0u;
                os << "{ ctx->esp += " << (4u + imm) << "u; return; }";
                break;
            }

            // --- System ---
            case X86_INS_CPUID:
                os << "recomp_cpuid(ctx);";
                break;
            case X86_INS_RDTSC:
                os << "{ uint64_t _t = recomp_rdtsc(); ctx->eax = (uint32_t)_t; ctx->edx = (uint32_t)(_t >> 32); }";
                break;

            // --- x87 FPU ---
            case X86_INS_FLD:
                if (ops[0].type == X86_OP_REG) os << "fpu_push(ctx, FPU_ST(ctx, " << st_index(ops[0].reg) << "));";
                else os << "fpu_push(ctx, " << fpu_read_mem(ops[0]) << ");";
                break;
            case X86_INS_FILD:
                os << "fpu_push(ctx, " << fpu_int_read_mem(ops[0]) << ");";
                break;
            case X86_INS_FLDZ:   os << "fpu_push(ctx, 0.0);"; break;
            case X86_INS_FLD1:   os << "fpu_push(ctx, 1.0);"; break;
            case X86_INS_FLDPI:  os << "fpu_push(ctx, 3.14159265358979323846);"; break;
            case X86_INS_FLDL2E: os << "fpu_push(ctx, 1.44269504088896340736);"; break;
            case X86_INS_FLDL2T: os << "fpu_push(ctx, 3.32192809488736234787);"; break;
            case X86_INS_FLDLG2: os << "fpu_push(ctx, 0.30102999566398119521);"; break;
            case X86_INS_FLDLN2: os << "fpu_push(ctx, 0.69314718055994530942);"; break;

            case X86_INS_FST:
                if (ops[0].type == X86_OP_REG) os << "FPU_ST(ctx, " << st_index(ops[0].reg) << ") = FPU_ST(ctx, 0);";
                else os << fpu_write_mem(ops[0], "FPU_ST(ctx, 0)");
                break;
            case X86_INS_FSTP:
                if (ops[0].type == X86_OP_REG) os << "{ double _v = FPU_ST(ctx, 0); FPU_ST(ctx, " << st_index(ops[0].reg) << ") = _v; (void)fpu_pop(ctx); }";
                else os << "{ double _v = fpu_pop(ctx); " << fpu_write_mem(ops[0], "_v") << " }";
                break;
            case X86_INS_FIST:
                os << fpu_int_write_mem(ops[0], "fpu_round_to_int(ctx, FPU_ST(ctx, 0))");
                break;
            case X86_INS_FISTP:
                os << "{ double _v = fpu_pop(ctx); " << fpu_int_write_mem(ops[0], "fpu_round_to_int(ctx, _v)") << " }";
                break;
            case X86_INS_FISTTP:
                os << "{ double _v = fpu_pop(ctx); " << fpu_int_write_mem(ops[0], "(int64_t)trunc(_v)") << " }";
                break;

            case X86_INS_FADD: case X86_INS_FIADD: {
                bool pop = (di.mnemonic == "faddp");
                if (nops == 0) os << "{ double _v = fpu_pop(ctx); FPU_ST(ctx, 0) += _v; }";
                else if (nops == 1 && ops[0].type == X86_OP_MEM) os << "FPU_ST(ctx, 0) += " << ((id == X86_INS_FIADD) ? fpu_int_read_mem(ops[0]) : fpu_read_mem(ops[0])) << ";";
                else if (nops == 1 && ops[0].type == X86_OP_REG) {
                    if (pop) os << "{ FPU_ST(ctx, " << st_index(ops[0].reg) << ") += FPU_ST(ctx, 0); (void)fpu_pop(ctx); }";
                    else     os << "FPU_ST(ctx, 0) += FPU_ST(ctx, " << st_index(ops[0].reg) << ");";
                }
                else os << "{ FPU_ST(ctx, " << st_index(ops[0].reg) << ") += FPU_ST(ctx, " << st_index(ops[1].reg) << ");" << (pop ? " (void)fpu_pop(ctx);" : "") << " }";
                break;
            }
            case X86_INS_FMUL: case X86_INS_FMULP: case X86_INS_FIMUL: {
                bool pop = (id == X86_INS_FMULP || di.mnemonic == "fmulp");
                if (nops == 0) os << "{ double _v = fpu_pop(ctx); FPU_ST(ctx, 0) *= _v; }";
                else if (nops == 1 && ops[0].type == X86_OP_MEM) os << "FPU_ST(ctx, 0) *= " << ((id == X86_INS_FIMUL) ? fpu_int_read_mem(ops[0]) : fpu_read_mem(ops[0])) << ";";
                else if (nops == 1 && ops[0].type == X86_OP_REG) {
                    if (pop) os << "{ FPU_ST(ctx, " << st_index(ops[0].reg) << ") *= FPU_ST(ctx, 0); (void)fpu_pop(ctx); }";
                    else     os << "FPU_ST(ctx, 0) *= FPU_ST(ctx, " << st_index(ops[0].reg) << ");";
                }
                else os << "{ FPU_ST(ctx, " << st_index(ops[0].reg) << ") *= FPU_ST(ctx, " << st_index(ops[1].reg) << ");" << (pop ? " (void)fpu_pop(ctx);" : "") << " }";
                break;
            }
            case X86_INS_FSUB: case X86_INS_FSUBP: case X86_INS_FISUB: {
                bool pop = (id == X86_INS_FSUBP || di.mnemonic == "fsubp");
                if (nops == 0) os << "{ double _v = fpu_pop(ctx); FPU_ST(ctx, 0) -= _v; }";
                else if (nops == 1 && ops[0].type == X86_OP_MEM) os << "FPU_ST(ctx, 0) -= " << ((id == X86_INS_FISUB) ? fpu_int_read_mem(ops[0]) : fpu_read_mem(ops[0])) << ";";
                else if (nops == 1 && ops[0].type == X86_OP_REG) {
                    if (pop) os << "{ FPU_ST(ctx, " << st_index(ops[0].reg) << ") -= FPU_ST(ctx, 0); (void)fpu_pop(ctx); }";
                    else     os << "FPU_ST(ctx, 0) -= FPU_ST(ctx, " << st_index(ops[0].reg) << ");";
                }
                else os << "{ FPU_ST(ctx, " << st_index(ops[0].reg) << ") -= FPU_ST(ctx, " << st_index(ops[1].reg) << ");" << (pop ? " (void)fpu_pop(ctx);" : "") << " }";
                break;
            }
            case X86_INS_FSUBR: case X86_INS_FSUBRP: case X86_INS_FISUBR: {
                bool pop = (id == X86_INS_FSUBRP || di.mnemonic == "fsubrp");
                if (nops == 0) os << "{ double _v = fpu_pop(ctx); FPU_ST(ctx, 0) = _v - FPU_ST(ctx, 0); }";
                else if (nops == 1 && ops[0].type == X86_OP_MEM) os << "FPU_ST(ctx, 0) = " << ((id == X86_INS_FISUBR) ? fpu_int_read_mem(ops[0]) : fpu_read_mem(ops[0])) << " - FPU_ST(ctx, 0);";
                else if (nops == 1 && ops[0].type == X86_OP_REG) {
                    if (pop) os << "{ FPU_ST(ctx, " << st_index(ops[0].reg) << ") = FPU_ST(ctx, 0) - FPU_ST(ctx, " << st_index(ops[0].reg) << "); (void)fpu_pop(ctx); }";
                    else     os << "FPU_ST(ctx, 0) = FPU_ST(ctx, " << st_index(ops[0].reg) << ") - FPU_ST(ctx, 0);";
                }
                else os << "{ FPU_ST(ctx, " << st_index(ops[0].reg) << ") = FPU_ST(ctx, " << st_index(ops[1].reg) << ") - FPU_ST(ctx, " << st_index(ops[0].reg) << ");" << (pop ? " (void)fpu_pop(ctx);" : "") << " }";
                break;
            }
            case X86_INS_FDIV: case X86_INS_FDIVP: case X86_INS_FIDIV: {
                bool pop = (id == X86_INS_FDIVP || di.mnemonic == "fdivp");
                if (nops == 0) os << "{ double _v = fpu_pop(ctx); FPU_ST(ctx, 0) /= _v; }";
                else if (nops == 1 && ops[0].type == X86_OP_MEM) os << "FPU_ST(ctx, 0) /= " << ((id == X86_INS_FIDIV) ? fpu_int_read_mem(ops[0]) : fpu_read_mem(ops[0])) << ";";
                else if (nops == 1 && ops[0].type == X86_OP_REG) {
                    if (pop) os << "{ FPU_ST(ctx, " << st_index(ops[0].reg) << ") /= FPU_ST(ctx, 0); (void)fpu_pop(ctx); }";
                    else     os << "FPU_ST(ctx, 0) /= FPU_ST(ctx, " << st_index(ops[0].reg) << ");";
                }
                else os << "{ FPU_ST(ctx, " << st_index(ops[0].reg) << ") /= FPU_ST(ctx, " << st_index(ops[1].reg) << ");" << (pop ? " (void)fpu_pop(ctx);" : "") << " }";
                break;
            }
            case X86_INS_FDIVR: case X86_INS_FDIVRP: case X86_INS_FIDIVR: {
                bool pop = (id == X86_INS_FDIVRP || di.mnemonic == "fdivrp");
                if (nops == 0) os << "{ double _v = fpu_pop(ctx); FPU_ST(ctx, 0) = _v / FPU_ST(ctx, 0); }";
                else if (nops == 1 && ops[0].type == X86_OP_MEM) os << "FPU_ST(ctx, 0) = " << ((id == X86_INS_FIDIVR) ? fpu_int_read_mem(ops[0]) : fpu_read_mem(ops[0])) << " / FPU_ST(ctx, 0);";
                else if (nops == 1 && ops[0].type == X86_OP_REG) {
                    if (pop) os << "{ FPU_ST(ctx, " << st_index(ops[0].reg) << ") = FPU_ST(ctx, 0) / FPU_ST(ctx, " << st_index(ops[0].reg) << "); (void)fpu_pop(ctx); }";
                    else     os << "FPU_ST(ctx, 0) = FPU_ST(ctx, " << st_index(ops[0].reg) << ") / FPU_ST(ctx, 0);";
                }
                else os << "{ FPU_ST(ctx, " << st_index(ops[0].reg) << ") = FPU_ST(ctx, " << st_index(ops[1].reg) << ") / FPU_ST(ctx, " << st_index(ops[0].reg) << ");" << (pop ? " (void)fpu_pop(ctx);" : "") << " }";
                break;
            }
            case X86_INS_FCHS:    os << "FPU_ST(ctx, 0) = -FPU_ST(ctx, 0);"; break;
            case X86_INS_FABS:    os << "FPU_ST(ctx, 0) = fabs(FPU_ST(ctx, 0));"; break;
            case X86_INS_FSQRT:   os << "FPU_ST(ctx, 0) = sqrt(FPU_ST(ctx, 0));"; break;
            case X86_INS_FSIN:    os << "FPU_ST(ctx, 0) = sin(FPU_ST(ctx, 0));"; break;
            case X86_INS_FCOS:    os << "FPU_ST(ctx, 0) = cos(FPU_ST(ctx, 0));"; break;
            case X86_INS_FSINCOS: os << "{ double _a = FPU_ST(ctx, 0); FPU_ST(ctx, 0) = sin(_a); fpu_push(ctx, cos(_a)); }"; break;
            case X86_INS_FPTAN:   os << "{ FPU_ST(ctx, 0) = tan(FPU_ST(ctx, 0)); fpu_push(ctx, 1.0); }"; break;
            case X86_INS_FPATAN:  os << "{ double _x = fpu_pop(ctx); FPU_ST(ctx, 0) = atan2(FPU_ST(ctx, 0), _x); }"; break;
            case X86_INS_F2XM1:   os << "FPU_ST(ctx, 0) = exp2(FPU_ST(ctx, 0)) - 1.0;"; break;
            case X86_INS_FYL2X:   os << "{ double _x = fpu_pop(ctx); FPU_ST(ctx, 0) = FPU_ST(ctx, 0) * log2(_x); }"; break;
            case X86_INS_FYL2XP1: os << "{ double _x = fpu_pop(ctx); FPU_ST(ctx, 0) = FPU_ST(ctx, 0) * log2(_x + 1.0); }"; break;
            case X86_INS_FSCALE:  os << "FPU_ST(ctx, 0) = ldexp(FPU_ST(ctx, 0), (int)trunc(FPU_ST(ctx, 1)));"; break;
            case X86_INS_FRNDINT: os << "FPU_ST(ctx, 0) = fpu_round_double(ctx, FPU_ST(ctx, 0));"; break;
            case X86_INS_FPREM:   os << "{ FPU_ST(ctx, 0) = fmod(FPU_ST(ctx, 0), FPU_ST(ctx, 1)); fpu_set_sw_cc(ctx, 0, 0, 0); }"; break;
            case X86_INS_FPREM1:  os << "{ FPU_ST(ctx, 0) = remainder(FPU_ST(ctx, 0), FPU_ST(ctx, 1)); fpu_set_sw_cc(ctx, 0, 0, 0); }"; break;
            case X86_INS_FXCH: {
                int i = 1;
                if (nops >= 2 && ops[1].type == X86_OP_REG) i = st_index(ops[1].reg);
                else if (nops == 1 && ops[0].type == X86_OP_REG) i = st_index(ops[0].reg);
                os << "{ double _t = FPU_ST(ctx, 0); FPU_ST(ctx, 0) = FPU_ST(ctx, " << i << "); FPU_ST(ctx, " << i << ") = _t; }";
                break;
            }
            case X86_INS_FCOM: case X86_INS_FUCOM: case X86_INS_FICOM:
            case X86_INS_FCOMP: case X86_INS_FUCOMP: case X86_INS_FICOMP:
            case X86_INS_FCOMPP: case X86_INS_FUCOMPP: {
                bool is_int = (id == X86_INS_FICOM || id == X86_INS_FICOMP);
                int pops = (id == X86_INS_FCOMPP || id == X86_INS_FUCOMPP) ? 2 :
                           (id == X86_INS_FCOMP || id == X86_INS_FUCOMP || id == X86_INS_FICOMP) ? 1 : 0;
                std::string rhs;
                if (nops == 0) rhs = "FPU_ST(ctx, 1)";
                else if (ops[0].type == X86_OP_REG) rhs = "FPU_ST(ctx, " + std::to_string(st_index(ops[0].reg)) + ")";
                else rhs = is_int ? fpu_int_read_mem(ops[0]) : fpu_read_mem(ops[0]);
                os << "{ fpu_cmp(ctx, FPU_ST(ctx, 0), " << rhs << ");";
                for (int p = 0; p < pops; p++) os << " (void)fpu_pop(ctx);";
                os << " }";
                break;
            }
            case X86_INS_FCOMI: case X86_INS_FUCOMI: case X86_INS_FCOMPI: case X86_INS_FUCOMPI: {
                bool pop = (id == X86_INS_FCOMPI || id == X86_INS_FUCOMPI);
                int i = (nops >= 1 && ops[0].type == X86_OP_REG) ? st_index(ops[0].reg) : 1;
                if (nops == 2 && ops[1].type == X86_OP_REG) i = st_index(ops[1].reg);
                os << "{ fpu_cmpi(ctx, FPU_ST(ctx, 0), FPU_ST(ctx, " << i << "));" << (pop ? " (void)fpu_pop(ctx);" : "") << " }";
                break;
            }
            case X86_INS_FTST: os << "fpu_cmp(ctx, FPU_ST(ctx, 0), 0.0);"; break;
            case X86_INS_FXAM:
                os << "{ double _v = FPU_ST(ctx, 0); int _s = signbit(_v) ? 1 : 0; "
                   << "if (isnan(_v)) fpu_set_sw_cc(ctx, 0, 0, 1); else if (isinf(_v)) fpu_set_sw_cc(ctx, 0, 1, 1); "
                   << "else if (_v == 0.0) fpu_set_sw_cc(ctx, 1, 0, 0); else fpu_set_sw_cc(ctx, 0, 1, 0); "
                   << "ctx->fpu_sw = (uint16_t)((ctx->fpu_sw & ~0x0200u) | (_s << 9)); }";
                break;
            case X86_INS_FCMOVB: case X86_INS_FCMOVE: case X86_INS_FCMOVBE: case X86_INS_FCMOVU:
            case X86_INS_FCMOVNB: case X86_INS_FCMOVNE: case X86_INS_FCMOVNBE: case X86_INS_FCMOVNU: {
                const char* cond = "0";
                if (id == X86_INS_FCMOVB) cond = "CC_B(ctx)";
                else if (id == X86_INS_FCMOVE) cond = "CC_E(ctx)";
                else if (id == X86_INS_FCMOVBE) cond = "CC_BE(ctx)";
                else if (id == X86_INS_FCMOVU) cond = "CC_P(ctx)";
                else if (id == X86_INS_FCMOVNB) cond = "CC_AE(ctx)";
                else if (id == X86_INS_FCMOVNE) cond = "CC_NE(ctx)";
                else if (id == X86_INS_FCMOVNBE) cond = "CC_A(ctx)";
                else if (id == X86_INS_FCMOVNU) cond = "CC_NP(ctx)";
                int si = (nops >= 2) ? st_index(ops[1].reg) : st_index(ops[0].reg);
                os << "if (" << cond << ") FPU_ST(ctx, 0) = FPU_ST(ctx, " << si << ");";
                break;
            }
            case X86_INS_FNSTSW:
                os << op_write(ops[0], "(uint16_t)((ctx->fpu_sw & ~0x3800u) | ((ctx->fpu_top & 7u) << 11))", 2);
                break;
            case X86_INS_FNSTCW:
                os << op_write(ops[0], "ctx->fpu_cw", 2);
                break;
            case X86_INS_FLDCW:
                os << "ctx->fpu_cw = " << op_read(ops[0], 2) << ";";
                break;
            case X86_INS_FNINIT:
                os << "{ ctx->fpu_cw = 0x037Fu; ctx->fpu_sw = 0; ctx->fpu_top = 0; }";
                break;
            case X86_INS_FNCLEX:
                os << "ctx->fpu_sw &= 0x7F00u;";
                break;
            case X86_INS_FFREE:   os << "; /* ffree */"; break;
            case X86_INS_FDECSTP: os << "ctx->fpu_top = (uint8_t)((ctx->fpu_top - 1u) & 7u);"; break;
            case X86_INS_FINCSTP: os << "ctx->fpu_top = (uint8_t)((ctx->fpu_top + 1u) & 7u);"; break;

            // --- SSE / SSE2 Moves ---
            case X86_INS_MOVSS:
                if (ops[0].type == X86_OP_REG && ops[1].type == X86_OP_REG) {
                    os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].u32[0] = ctx->xmm[" << xmm_index(ops[1].reg) << "].u32[0];";
                } else if (ops[0].type == X86_OP_REG && ops[1].type == X86_OP_MEM) {
                    int d = xmm_index(ops[0].reg);
                    os << "{ XmmReg _z = {0}; _z.u32[0] = MEM32(" << mem_addr_expr(ops[1].mem) << "); ctx->xmm[" << d << "] = _z; }";
                } else {
                    os << "MEM32(" << mem_addr_expr(ops[0].mem) << ") = ctx->xmm[" << xmm_index(ops[1].reg) << "].u32[0];";
                }
                break;
            case X86_INS_MOVAPS: case X86_INS_MOVUPS: case X86_INS_MOVAPD: case X86_INS_MOVUPD:
            case X86_INS_MOVDQA: case X86_INS_MOVDQU: case X86_INS_MOVNTPS: case X86_INS_MOVNTPD:
            case X86_INS_MOVNTDQ: case X86_INS_LDDQU:
                if (ops[0].type == X86_OP_REG) {
                    os << "ctx->xmm[" << xmm_index(ops[0].reg) << "] = " << xmm_read_expr(ops[1]) << ";";
                } else {
                    os << "mem_write_xmm(" << mem_addr_expr(ops[0].mem) << ", ctx->xmm[" << xmm_index(ops[1].reg) << "]);";
                }
                break;
            case X86_INS_MOVNTI:
                os << op_write(ops[0], op_read(ops[1], 4), 4);
                break;
            case X86_INS_MOVD: {
                if (ops[0].type == X86_OP_REG && xmm_index(ops[0].reg) >= 0) {
                    int d = xmm_index(ops[0].reg);
                    os << "{ XmmReg _z = {0}; _z.u32[0] = " << op_read(ops[1], 4) << "; ctx->xmm[" << d << "] = _z; }";
                } else if (ops[0].type == X86_OP_REG && mm_index(ops[0].reg) >= 0) {
                    os << "ctx->mm[" << mm_index(ops[0].reg) << "] = (uint64_t)" << op_read(ops[1], 4) << ";";
                } else if (ops[1].type == X86_OP_REG && xmm_index(ops[1].reg) >= 0) {
                    os << op_write(ops[0], "ctx->xmm[" + std::to_string(xmm_index(ops[1].reg)) + "].u32[0]", 4);
                } else if (ops[1].type == X86_OP_REG && mm_index(ops[1].reg) >= 0) {
                    os << op_write(ops[0], "(uint32_t)ctx->mm[" + std::to_string(mm_index(ops[1].reg)) + "]", 4);
                }
                break;
            }
            case X86_INS_MOVQ: {
                if (ops[0].type == X86_OP_REG && xmm_index(ops[0].reg) >= 0) {
                    int d = xmm_index(ops[0].reg);
                    if (ops[1].type == X86_OP_REG && xmm_index(ops[1].reg) >= 0) {
                        os << "{ uint64_t _q = ctx->xmm[" << xmm_index(ops[1].reg) << "].u64[0]; ctx->xmm[" << d << "].u64[0] = _q; ctx->xmm[" << d << "].u64[1] = 0ull; }";
                    } else {
                        os << "{ ctx->xmm[" << d << "].u64[0] = MEM64(" << mem_addr_expr(ops[1].mem) << "); ctx->xmm[" << d << "].u64[1] = 0ull; }";
                    }
                } else if (ops[0].type == X86_OP_REG && mm_index(ops[0].reg) >= 0) {
                    int d = mm_index(ops[0].reg);
                    if (ops[1].type == X86_OP_REG && mm_index(ops[1].reg) >= 0) os << "ctx->mm[" << d << "] = ctx->mm[" << mm_index(ops[1].reg) << "];";
                    else os << "ctx->mm[" << d << "] = MEM64(" << mem_addr_expr(ops[1].mem) << ");";
                } else if (ops[1].type == X86_OP_REG && xmm_index(ops[1].reg) >= 0) {
                    os << "MEM64(" << mem_addr_expr(ops[0].mem) << ") = ctx->xmm[" << xmm_index(ops[1].reg) << "].u64[0];";
                } else if (ops[1].type == X86_OP_REG && mm_index(ops[1].reg) >= 0) {
                    os << "MEM64(" << mem_addr_expr(ops[0].mem) << ") = ctx->mm[" << mm_index(ops[1].reg) << "];";
                }
                break;
            }
            case X86_INS_MOVLPS: case X86_INS_MOVLPD:
                if (ops[0].type == X86_OP_REG) os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].u64[0] = MEM64(" << mem_addr_expr(ops[1].mem) << ");";
                else os << "MEM64(" << mem_addr_expr(ops[0].mem) << ") = ctx->xmm[" << xmm_index(ops[1].reg) << "].u64[0];";
                break;
            case X86_INS_MOVHPS: case X86_INS_MOVHPD:
                if (ops[0].type == X86_OP_REG) os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].u64[1] = MEM64(" << mem_addr_expr(ops[1].mem) << ");";
                else os << "MEM64(" << mem_addr_expr(ops[0].mem) << ") = ctx->xmm[" << xmm_index(ops[1].reg) << "].u64[1];";
                break;
            case X86_INS_MOVLHPS:
                os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].u64[1] = ctx->xmm[" << xmm_index(ops[1].reg) << "].u64[0];";
                break;
            case X86_INS_MOVHLPS:
                os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].u64[0] = ctx->xmm[" << xmm_index(ops[1].reg) << "].u64[1];";
                break;
            case X86_INS_MOVDDUP: {
                int d = xmm_index(ops[0].reg);
                os << "{ double _v = " << xmm_read_f64(ops[1]) << "; ctx->xmm[" << d << "].d[0] = _v; ctx->xmm[" << d << "].d[1] = _v; }";
                break;
            }
            case X86_INS_MOVSLDUP: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; ctx->xmm[" << d << "].u32[0]=_s.u32[0]; ctx->xmm[" << d << "].u32[1]=_s.u32[0]; ctx->xmm[" << d << "].u32[2]=_s.u32[2]; ctx->xmm[" << d << "].u32[3]=_s.u32[2]; }";
                break;
            }
            case X86_INS_MOVSHDUP: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; ctx->xmm[" << d << "].u32[0]=_s.u32[1]; ctx->xmm[" << d << "].u32[1]=_s.u32[1]; ctx->xmm[" << d << "].u32[2]=_s.u32[3]; ctx->xmm[" << d << "].u32[3]=_s.u32[3]; }";
                break;
            }
            case X86_INS_MOVMSKPS: {
                int s = xmm_index(ops[1].reg);
                os << "{ const XmmReg* _s = &ctx->xmm[" << s << "]; uint32_t _m = ((_s->u32[0]>>31)&1u) | (((_s->u32[1]>>31)&1u)<<1) | (((_s->u32[2]>>31)&1u)<<2) | (((_s->u32[3]>>31)&1u)<<3); " << op_write(ops[0], "_m", 4) << " }";
                break;
            }
            case X86_INS_MOVMSKPD: {
                int s = xmm_index(ops[1].reg);
                os << "{ const XmmReg* _s = &ctx->xmm[" << s << "]; uint32_t _m = (uint32_t)(((_s->u64[0]>>63)&1u) | (((_s->u64[1]>>63)&1u)<<1)); " << op_write(ops[0], "_m", 4) << " }";
                break;
            }
            case X86_INS_PMOVMSKB: {
                int s = xmm_index(ops[1].reg);
                if (s >= 0) {
                    os << "{ uint32_t _m = 0; for (int _i = 0; _i < 16; _i++) _m |= ((uint32_t)(ctx->xmm[" << s << "].u8[_i] >> 7) << _i); " << op_write(ops[0], "_m", 4) << " }";
                } else {
                    int m = mm_index(ops[1].reg);
                    os << "{ uint32_t _m = 0; uint64_t _v = ctx->mm[" << m << "]; for (int _i = 0; _i < 8; _i++) _m |= ((uint32_t)(((_v >> (_i*8)) >> 7) & 1u) << _i); " << op_write(ops[0], "_m", 4) << " }";
                }
                break;
            }

            // --- SSE Scalar & Packed Float ALU ---
            case X86_INS_ADDSS: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].f[0] += " << xmm_read_f32(ops[1]) << ";"; break;
            case X86_INS_SUBSS: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].f[0] -= " << xmm_read_f32(ops[1]) << ";"; break;
            case X86_INS_MULSS: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].f[0] *= " << xmm_read_f32(ops[1]) << ";"; break;
            case X86_INS_DIVSS: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].f[0] /= " << xmm_read_f32(ops[1]) << ";"; break;
            case X86_INS_SQRTSS: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].f[0] = sqrtf(" << xmm_read_f32(ops[1]) << ");"; break;
            case X86_INS_RCPSS:  os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].f[0] = 1.0f / (" << xmm_read_f32(ops[1]) << ");"; break;
            case X86_INS_RSQRTSS: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].f[0] = 1.0f / sqrtf(" << xmm_read_f32(ops[1]) << ");"; break;
            case X86_INS_MINSS: { int d = xmm_index(ops[0].reg); os << "{ float _a = ctx->xmm[" << d << "].f[0], _b = " << xmm_read_f32(ops[1]) << "; ctx->xmm[" << d << "].f[0] = (_a < _b) ? _a : _b; }"; break; }
            case X86_INS_MAXSS: { int d = xmm_index(ops[0].reg); os << "{ float _a = ctx->xmm[" << d << "].f[0], _b = " << xmm_read_f32(ops[1]) << "; ctx->xmm[" << d << "].f[0] = (_a > _b) ? _a : _b; }"; break; }

            case X86_INS_ADDSD: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].d[0] += " << xmm_read_f64(ops[1]) << ";"; break;
            case X86_INS_SUBSD: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].d[0] -= " << xmm_read_f64(ops[1]) << ";"; break;
            case X86_INS_MULSD: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].d[0] *= " << xmm_read_f64(ops[1]) << ";"; break;
            case X86_INS_DIVSD: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].d[0] /= " << xmm_read_f64(ops[1]) << ";"; break;
            case X86_INS_SQRTSD: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].d[0] = sqrt(" << xmm_read_f64(ops[1]) << ");"; break;
            case X86_INS_MINSD: { int d = xmm_index(ops[0].reg); os << "{ double _a = ctx->xmm[" << d << "].d[0], _b = " << xmm_read_f64(ops[1]) << "; ctx->xmm[" << d << "].d[0] = (_a < _b) ? _a : _b; }"; break; }
            case X86_INS_MAXSD: { int d = xmm_index(ops[0].reg); os << "{ double _a = ctx->xmm[" << d << "].d[0], _b = " << xmm_read_f64(ops[1]) << "; ctx->xmm[" << d << "].d[0] = (_a > _b) ? _a : _b; }"; break; }

            case X86_INS_ADDPS: case X86_INS_SUBPS: case X86_INS_MULPS: case X86_INS_DIVPS: {
                int d = xmm_index(ops[0].reg);
                const char* op = (id == X86_INS_ADDPS) ? "+" : (id == X86_INS_SUBPS) ? "-" : (id == X86_INS_MULPS) ? "*" : "/";
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].f[_i] = ctx->xmm[" << d << "].f[_i] " << op << " _s.f[_i]; }";
                break;
            }
            case X86_INS_SQRTPS:  { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].f[_i] = sqrtf(_s.f[_i]); }"; break; }
            case X86_INS_RCPPS:   { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].f[_i] = 1.0f / _s.f[_i]; }"; break; }
            case X86_INS_RSQRTPS: { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].f[_i] = 1.0f / sqrtf(_s.f[_i]); }"; break; }
            case X86_INS_MINPS:   { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].f[_i] = (ctx->xmm[" << d << "].f[_i] < _s.f[_i]) ? ctx->xmm[" << d << "].f[_i] : _s.f[_i]; }"; break; }
            case X86_INS_MAXPS:   { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].f[_i] = (ctx->xmm[" << d << "].f[_i] > _s.f[_i]) ? ctx->xmm[" << d << "].f[_i] : _s.f[_i]; }"; break; }

            case X86_INS_ADDPD: case X86_INS_SUBPD: case X86_INS_MULPD: case X86_INS_DIVPD: {
                int d = xmm_index(ops[0].reg);
                const char* op = (id == X86_INS_ADDPD) ? "+" : (id == X86_INS_SUBPD) ? "-" : (id == X86_INS_MULPD) ? "*" : "/";
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<2; _i++) ctx->xmm[" << d << "].d[_i] = ctx->xmm[" << d << "].d[_i] " << op << " _s.d[_i]; }";
                break;
            }
            case X86_INS_SQRTPD: { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<2; _i++) ctx->xmm[" << d << "].d[_i] = sqrt(_s.d[_i]); }"; break; }
            case X86_INS_MINPD:  { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<2; _i++) ctx->xmm[" << d << "].d[_i] = (ctx->xmm[" << d << "].d[_i] < _s.d[_i]) ? ctx->xmm[" << d << "].d[_i] : _s.d[_i]; }"; break; }
            case X86_INS_MAXPD:  { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<2; _i++) ctx->xmm[" << d << "].d[_i] = (ctx->xmm[" << d << "].d[_i] > _s.d[_i]) ? ctx->xmm[" << d << "].d[_i] : _s.d[_i]; }"; break; }

            // --- SSE Bitwise ---
            case X86_INS_XORPS: case X86_INS_XORPD: case X86_INS_PXOR:
            case X86_INS_ANDPS: case X86_INS_ANDPD: case X86_INS_PAND:
            case X86_INS_ORPS:  case X86_INS_ORPD:  case X86_INS_POR:
            case X86_INS_ANDNPS: case X86_INS_ANDNPD: case X86_INS_PANDN: {
                int d = xmm_index(ops[0].reg);
                if (d >= 0) {
                    if ((id == X86_INS_XORPS || id == X86_INS_XORPD || id == X86_INS_PXOR) && ops[1].type == X86_OP_REG && ops[0].reg == ops[1].reg) {
                        os << "{ ctx->xmm[" << d << "].u64[0] = 0ull; ctx->xmm[" << d << "].u64[1] = 0ull; }";
                    } else if (id == X86_INS_ANDNPS || id == X86_INS_ANDNPD || id == X86_INS_PANDN) {
                        os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; ctx->xmm[" << d << "].u64[0] = (~ctx->xmm[" << d << "].u64[0]) & _s.u64[0]; ctx->xmm[" << d << "].u64[1] = (~ctx->xmm[" << d << "].u64[1]) & _s.u64[1]; }";
                    } else {
                        const char* sym = (id == X86_INS_XORPS || id == X86_INS_XORPD || id == X86_INS_PXOR) ? "^="
                                        : (id == X86_INS_ANDPS || id == X86_INS_ANDPD || id == X86_INS_PAND) ? "&=" : "|=";
                        os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; ctx->xmm[" << d << "].u64[0] " << sym << " _s.u64[0]; ctx->xmm[" << d << "].u64[1] " << sym << " _s.u64[1]; }";
                    }
                } else {
                    int m = mm_index(ops[0].reg);
                    std::string s = (ops[1].type == X86_OP_REG) ? ("ctx->mm[" + std::to_string(mm_index(ops[1].reg)) + "]") : ("MEM64(" + mem_addr_expr(ops[1].mem) + ")");
                    if (id == X86_INS_PANDN) os << "ctx->mm[" << m << "] = (~ctx->mm[" << m << "]) & (" << s << ");";
                    else if (id == X86_INS_PXOR) os << "ctx->mm[" << m << "] ^= (" << s << ");";
                    else if (id == X86_INS_PAND) os << "ctx->mm[" << m << "] &= (" << s << ");";
                    else os << "ctx->mm[" << m << "] |= (" << s << ");";
                }
                break;
            }

            // --- SSE Comparisons ---
            case X86_INS_COMISS: case X86_INS_UCOMISS:
                os << "sse_comiss(ctx, ctx->xmm[" << xmm_index(ops[0].reg) << "].f[0], " << xmm_read_f32(ops[1]) << ");";
                break;
            case X86_INS_COMISD: case X86_INS_UCOMISD:
                os << "sse_comisd(ctx, ctx->xmm[" << xmm_index(ops[0].reg) << "].d[0], " << xmm_read_f64(ops[1]) << ");";
                break;
            case X86_INS_CMPSS: {
                int d = xmm_index(ops[0].reg);
                int pred = (x86.sse_cc != X86_SSE_CC_INVALID) ? ((int)x86.sse_cc - 1) : ((nops >= 3) ? (int)ops[2].imm : 0);
                os << "ctx->xmm[" << d << "].u32[0] = sse_cmp_f32(ctx->xmm[" << d << "].f[0], " << xmm_read_f32(ops[1]) << ", " << pred << ");";
                break;
            }
            case X86_INS_CMPPS: {
                int d = xmm_index(ops[0].reg);
                int pred = (x86.sse_cc != X86_SSE_CC_INVALID) ? ((int)x86.sse_cc - 1) : ((nops >= 3) ? (int)ops[2].imm : 0);
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].u32[_i] = sse_cmp_f32(ctx->xmm[" << d << "].f[_i], _s.f[_i], " << pred << "); }";
                break;
            }
            case X86_INS_CMPPD: {
                int d = xmm_index(ops[0].reg);
                int pred = (x86.sse_cc != X86_SSE_CC_INVALID) ? ((int)x86.sse_cc - 1) : ((nops >= 3) ? (int)ops[2].imm : 0);
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<2; _i++) ctx->xmm[" << d << "].u64[_i] = sse_cmp_f64(ctx->xmm[" << d << "].d[_i], _s.d[_i], " << pred << "); }";
                break;
            }

            // --- SSE Conversions ---
            case X86_INS_CVTSI2SS: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].f[0] = (float)(int32_t)(" << op_read(ops[1], 4) << ");"; break;
            case X86_INS_CVTSI2SD: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].d[0] = (double)(int32_t)(" << op_read(ops[1], 4) << ");"; break;
            case X86_INS_CVTSS2SD: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].d[0] = (double)(" << xmm_read_f32(ops[1]) << ");"; break;
            case X86_INS_CVTSD2SS: os << "ctx->xmm[" << xmm_index(ops[0].reg) << "].f[0] = (float)(" << xmm_read_f64(ops[1]) << ");"; break;
            case X86_INS_CVTTSS2SI: os << op_write(ops[0], "(uint32_t)(int32_t)truncf(" + xmm_read_f32(ops[1]) + ")", 4); break;
            case X86_INS_CVTSS2SI:  os << op_write(ops[0], "(uint32_t)sse_round_f32(ctx, " + xmm_read_f32(ops[1]) + ")", 4); break;
            case X86_INS_CVTTSD2SI: os << op_write(ops[0], "(uint32_t)(int32_t)trunc(" + xmm_read_f64(ops[1]) + ")", 4); break;
            case X86_INS_CVTSD2SI:  os << op_write(ops[0], "(uint32_t)sse_round_f64(ctx, " + xmm_read_f64(ops[1]) + ")", 4); break;
            case X86_INS_CVTPS2PD: {
                int d = xmm_index(ops[0].reg);
                if (ops[1].type == X86_OP_REG) {
                    int s = xmm_index(ops[1].reg);
                    os << "{ float _f0 = ctx->xmm[" << s << "].f[0], _f1 = ctx->xmm[" << s << "].f[1]; ctx->xmm[" << d << "].d[0] = (double)_f0; ctx->xmm[" << d << "].d[1] = (double)_f1; }";
                } else {
                    std::string ma = mem_addr_expr(ops[1].mem);
                    os << "{ uint32_t _a = " << ma << "; ctx->xmm[" << d << "].d[0] = (double)MEMF32(_a); ctx->xmm[" << d << "].d[1] = (double)MEMF32(_a + 4u); }";
                }
                break;
            }
            case X86_INS_CVTPD2PS: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; ctx->xmm[" << d << "].f[0] = (float)_s.d[0]; ctx->xmm[" << d << "].f[1] = (float)_s.d[1]; ctx->xmm[" << d << "].u64[1] = 0ull; }";
                break;
            }
            case X86_INS_CVTDQ2PS: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].f[_i] = (float)_s.i32[_i]; }";
                break;
            }
            case X86_INS_CVTDQ2PD: {
                int d = xmm_index(ops[0].reg);
                if (ops[1].type == X86_OP_REG) {
                    int s = xmm_index(ops[1].reg);
                    os << "{ int32_t _i0 = ctx->xmm[" << s << "].i32[0], _i1 = ctx->xmm[" << s << "].i32[1]; ctx->xmm[" << d << "].d[0] = (double)_i0; ctx->xmm[" << d << "].d[1] = (double)_i1; }";
                } else {
                    std::string ma = mem_addr_expr(ops[1].mem);
                    os << "{ uint32_t _a = " << ma << "; ctx->xmm[" << d << "].d[0] = (double)(int32_t)MEM32(_a); ctx->xmm[" << d << "].d[1] = (double)(int32_t)MEM32(_a + 4u); }";
                }
                break;
            }
            case X86_INS_CVTPS2DQ: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].i32[_i] = sse_round_f32(ctx, _s.f[_i]); }";
                break;
            }
            case X86_INS_CVTTPS2DQ: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].i32[_i] = (int32_t)truncf(_s.f[_i]); }";
                break;
            }
            case X86_INS_CVTPD2DQ: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; ctx->xmm[" << d << "].i32[0] = sse_round_f64(ctx, _s.d[0]); ctx->xmm[" << d << "].i32[1] = sse_round_f64(ctx, _s.d[1]); ctx->xmm[" << d << "].u64[1] = 0ull; }";
                break;
            }
            case X86_INS_CVTTPD2DQ: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; ctx->xmm[" << d << "].i32[0] = (int32_t)trunc(_s.d[0]); ctx->xmm[" << d << "].i32[1] = (int32_t)trunc(_s.d[1]); ctx->xmm[" << d << "].u64[1] = 0ull; }";
                break;
            }

            // --- SSE Shuffles & Unpacks ---
            case X86_INS_SHUFPS: {
                int d = xmm_index(ops[0].reg);
                uint8_t imm = (uint8_t)ops[2].imm;
                os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; "
                   << "ctx->xmm[" << d << "].u32[0] = _a.u32[" << (imm & 3) << "]; "
                   << "ctx->xmm[" << d << "].u32[1] = _a.u32[" << ((imm >> 2) & 3) << "]; "
                   << "ctx->xmm[" << d << "].u32[2] = _b.u32[" << ((imm >> 4) & 3) << "]; "
                   << "ctx->xmm[" << d << "].u32[3] = _b.u32[" << ((imm >> 6) & 3) << "]; }";
                break;
            }
            case X86_INS_SHUFPD: {
                int d = xmm_index(ops[0].reg);
                uint8_t imm = (uint8_t)ops[2].imm;
                os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; "
                   << "ctx->xmm[" << d << "].u64[0] = _a.u64[" << (imm & 1) << "]; "
                   << "ctx->xmm[" << d << "].u64[1] = _b.u64[" << ((imm >> 1) & 1) << "]; }";
                break;
            }
            case X86_INS_PSHUFD: {
                int d = xmm_index(ops[0].reg);
                uint8_t imm = (uint8_t)ops[2].imm;
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; "
                   << "ctx->xmm[" << d << "].u32[0] = _s.u32[" << (imm & 3) << "]; "
                   << "ctx->xmm[" << d << "].u32[1] = _s.u32[" << ((imm >> 2) & 3) << "]; "
                   << "ctx->xmm[" << d << "].u32[2] = _s.u32[" << ((imm >> 4) & 3) << "]; "
                   << "ctx->xmm[" << d << "].u32[3] = _s.u32[" << ((imm >> 6) & 3) << "]; }";
                break;
            }
            case X86_INS_PSHUFLW: {
                int d = xmm_index(ops[0].reg);
                uint8_t imm = (uint8_t)ops[2].imm;
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; ctx->xmm[" << d << "] = _s; "
                   << "ctx->xmm[" << d << "].u16[0] = _s.u16[" << (imm & 3) << "]; "
                   << "ctx->xmm[" << d << "].u16[1] = _s.u16[" << ((imm >> 2) & 3) << "]; "
                   << "ctx->xmm[" << d << "].u16[2] = _s.u16[" << ((imm >> 4) & 3) << "]; "
                   << "ctx->xmm[" << d << "].u16[3] = _s.u16[" << ((imm >> 6) & 3) << "]; }";
                break;
            }
            case X86_INS_PSHUFHW: {
                int d = xmm_index(ops[0].reg);
                uint8_t imm = (uint8_t)ops[2].imm;
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; ctx->xmm[" << d << "] = _s; "
                   << "ctx->xmm[" << d << "].u16[4] = _s.u16[" << (4 + (imm & 3)) << "]; "
                   << "ctx->xmm[" << d << "].u16[5] = _s.u16[" << (4 + ((imm >> 2) & 3)) << "]; "
                   << "ctx->xmm[" << d << "].u16[6] = _s.u16[" << (4 + ((imm >> 4) & 3)) << "]; "
                   << "ctx->xmm[" << d << "].u16[7] = _s.u16[" << (4 + ((imm >> 6) & 3)) << "]; }";
                break;
            }
            case X86_INS_UNPCKLPS: case X86_INS_PUNPCKLDQ: {
                int d = xmm_index(ops[0].reg);
                if (d >= 0) {
                    os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; "
                       << "ctx->xmm[" << d << "].u32[0]=_a.u32[0]; ctx->xmm[" << d << "].u32[1]=_b.u32[0]; "
                       << "ctx->xmm[" << d << "].u32[2]=_a.u32[1]; ctx->xmm[" << d << "].u32[3]=_b.u32[1]; }";
                } else {
                    int m = mm_index(ops[0].reg);
                    std::string s = (ops[1].type == X86_OP_REG) ? ("ctx->mm[" + std::to_string(mm_index(ops[1].reg)) + "]") : ("MEM64(" + mem_addr_expr(ops[1].mem) + ")");
                    os << "{ uint64_t _a = ctx->mm[" << m << "], _b = " << s << "; ctx->mm[" << m << "] = (_a & 0xFFFFFFFFull) | ((_b & 0xFFFFFFFFull) << 32); }";
                }
                break;
            }
            case X86_INS_UNPCKHPS: case X86_INS_PUNPCKHDQ: {
                int d = xmm_index(ops[0].reg);
                if (d >= 0) {
                    os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; "
                       << "ctx->xmm[" << d << "].u32[0]=_a.u32[2]; ctx->xmm[" << d << "].u32[1]=_b.u32[2]; "
                       << "ctx->xmm[" << d << "].u32[2]=_a.u32[3]; ctx->xmm[" << d << "].u32[3]=_b.u32[3]; }";
                } else {
                    int m = mm_index(ops[0].reg);
                    std::string s = (ops[1].type == X86_OP_REG) ? ("ctx->mm[" + std::to_string(mm_index(ops[1].reg)) + "]") : ("MEM64(" + mem_addr_expr(ops[1].mem) + ")");
                    os << "{ uint64_t _a = ctx->mm[" << m << "], _b = " << s << "; ctx->mm[" << m << "] = (_a >> 32) | (_b & 0xFFFFFFFF00000000ull); }";
                }
                break;
            }
            case X86_INS_UNPCKLPD: case X86_INS_PUNPCKLQDQ: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _b = " << xmm_read_expr(ops[1]) << "; ctx->xmm[" << d << "].u64[1] = _b.u64[0]; }";
                break;
            }
            case X86_INS_UNPCKHPD: case X86_INS_PUNPCKHQDQ: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; ctx->xmm[" << d << "].u64[0] = _a.u64[1]; ctx->xmm[" << d << "].u64[1] = _b.u64[1]; }";
                break;
            }
            case X86_INS_PUNPCKLBW: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<8; _i++) { ctx->xmm[" << d << "].u8[_i*2]=_a.u8[_i]; ctx->xmm[" << d << "].u8[_i*2+1]=_b.u8[_i]; } }";
                break;
            }
            case X86_INS_PUNPCKHBW: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<8; _i++) { ctx->xmm[" << d << "].u8[_i*2]=_a.u8[_i+8]; ctx->xmm[" << d << "].u8[_i*2+1]=_b.u8[_i+8]; } }";
                break;
            }
            case X86_INS_PUNPCKLWD: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) { ctx->xmm[" << d << "].u16[_i*2]=_a.u16[_i]; ctx->xmm[" << d << "].u16[_i*2+1]=_b.u16[_i]; } }";
                break;
            }
            case X86_INS_PUNPCKHWD: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) { ctx->xmm[" << d << "].u16[_i*2]=_a.u16[_i+4]; ctx->xmm[" << d << "].u16[_i*2+1]=_b.u16[_i+4]; } }";
                break;
            }
            case X86_INS_PACKUSWB: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; "
                   << "for (int _i=0; _i<8; _i++) { int16_t _v = _a.i16[_i]; ctx->xmm[" << d << "].u8[_i] = (_v<0)?0u:(_v>255)?255u:(uint8_t)_v; } "
                   << "for (int _i=0; _i<8; _i++) { int16_t _v = _b.i16[_i]; ctx->xmm[" << d << "].u8[_i+8] = (_v<0)?0u:(_v>255)?255u:(uint8_t)_v; } }";
                break;
            }
            case X86_INS_PACKSSDW: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; "
                   << "for (int _i=0; _i<4; _i++) { int32_t _v = _a.i32[_i]; ctx->xmm[" << d << "].i16[_i] = (_v<-32768)?-32768:(_v>32767)?32767:(int16_t)_v; } "
                   << "for (int _i=0; _i<4; _i++) { int32_t _v = _b.i32[_i]; ctx->xmm[" << d << "].i16[_i+4] = (_v<-32768)?-32768:(_v>32767)?32767:(int16_t)_v; } }";
                break;
            }
            case X86_INS_PACKSSWB: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; "
                   << "for (int _i=0; _i<8; _i++) { int16_t _v = _a.i16[_i]; ctx->xmm[" << d << "].i8[_i] = (_v<-128)?-128:(_v>127)?127:(int8_t)_v; } "
                   << "for (int _i=0; _i<8; _i++) { int16_t _v = _b.i16[_i]; ctx->xmm[" << d << "].i8[_i+8] = (_v<-128)?-128:(_v>127)?127:(int8_t)_v; } }";
                break;
            }
            case X86_INS_PEXTRW: {
                int s = xmm_index(ops[1].reg);
                uint8_t lane = (uint8_t)(ops[2].imm & 7);
                if (s >= 0) os << op_write(ops[0], "(uint32_t)ctx->xmm[" + std::to_string(s) + "].u16[" + std::to_string(lane) + "]", ops[0].size);
                else os << op_write(ops[0], "(uint32_t)((ctx->mm[" + std::to_string(mm_index(ops[1].reg)) + "] >> " + std::to_string((lane & 3) * 16) + ") & 0xFFFFu)", ops[0].size);
                break;
            }
            case X86_INS_PINSRW: {
                int d = xmm_index(ops[0].reg);
                uint8_t lane = (uint8_t)(ops[2].imm & 7);
                os << "ctx->xmm[" << d << "].u16[" << (int)lane << "] = (uint16_t)(" << op_read(ops[1], 2) << ");";
                break;
            }

            // --- SSE2 Integer SIMD ---
            case X86_INS_PADDB: case X86_INS_PSUBB: {
                int d = xmm_index(ops[0].reg); const char* op = (id == X86_INS_PADDB) ? "+=" : "-=";
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<16; _i++) ctx->xmm[" << d << "].u8[_i] " << op << " _s.u8[_i]; }";
                break;
            }
            case X86_INS_PADDW: case X86_INS_PSUBW: {
                int d = xmm_index(ops[0].reg); const char* op = (id == X86_INS_PADDW) ? "+=" : "-=";
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<8; _i++) ctx->xmm[" << d << "].u16[_i] " << op << " _s.u16[_i]; }";
                break;
            }
            case X86_INS_PADDD: case X86_INS_PSUBD: {
                int d = xmm_index(ops[0].reg); const char* op = (id == X86_INS_PADDD) ? "+=" : "-=";
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].u32[_i] " << op << " _s.u32[_i]; }";
                break;
            }
            case X86_INS_PADDQ: case X86_INS_PSUBQ: {
                int d = xmm_index(ops[0].reg); const char* op = (id == X86_INS_PADDQ) ? "+=" : "-=";
                os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<2; _i++) ctx->xmm[" << d << "].u64[_i] " << op << " _s.u64[_i]; }";
                break;
            }
            case X86_INS_PMULLW: { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<8; _i++) ctx->xmm[" << d << "].i16[_i] = (int16_t)(ctx->xmm[" << d << "].i16[_i] * _s.i16[_i]); }"; break; }
            case X86_INS_PMULHW: { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<8; _i++) ctx->xmm[" << d << "].i16[_i] = (int16_t)(((int32_t)ctx->xmm[" << d << "].i16[_i] * (int32_t)_s.i16[_i]) >> 16); }"; break; }
            case X86_INS_PMULHUW:{ int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<8; _i++) ctx->xmm[" << d << "].u16[_i] = (uint16_t)(((uint32_t)ctx->xmm[" << d << "].u16[_i] * (uint32_t)_s.u16[_i]) >> 16); }"; break; }
            case X86_INS_PMULUDQ:{ int d = xmm_index(ops[0].reg); os << "{ XmmReg _a = ctx->xmm[" << d << "], _s = " << xmm_read_expr(ops[1]) << "; ctx->xmm[" << d << "].u64[0] = (uint64_t)_a.u32[0] * _s.u32[0]; ctx->xmm[" << d << "].u64[1] = (uint64_t)_a.u32[2] * _s.u32[2]; }"; break; }
            case X86_INS_PMADDWD:{ int d = xmm_index(ops[0].reg); os << "{ XmmReg _a = ctx->xmm[" << d << "], _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].i32[_i] = (int32_t)_a.i16[_i*2]*_s.i16[_i*2] + (int32_t)_a.i16[_i*2+1]*_s.i16[_i*2+1]; }"; break; }
            case X86_INS_PCMPEQB:{ int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<16; _i++) ctx->xmm[" << d << "].u8[_i] = (ctx->xmm[" << d << "].u8[_i] == _s.u8[_i]) ? 0xFFu : 0u; }"; break; }
            case X86_INS_PCMPEQW:{ int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<8; _i++) ctx->xmm[" << d << "].u16[_i] = (ctx->xmm[" << d << "].u16[_i] == _s.u16[_i]) ? 0xFFFFu : 0u; }"; break; }
            case X86_INS_PCMPEQD:{ int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].u32[_i] = (ctx->xmm[" << d << "].u32[_i] == _s.u32[_i]) ? 0xFFFFFFFFu : 0u; }"; break; }
            case X86_INS_PCMPGTB:{ int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<16; _i++) ctx->xmm[" << d << "].u8[_i] = (ctx->xmm[" << d << "].i8[_i] > _s.i8[_i]) ? 0xFFu : 0u; }"; break; }
            case X86_INS_PCMPGTW:{ int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<8; _i++) ctx->xmm[" << d << "].u16[_i] = (ctx->xmm[" << d << "].i16[_i] > _s.i16[_i]) ? 0xFFFFu : 0u; }"; break; }
            case X86_INS_PCMPGTD:{ int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<4; _i++) ctx->xmm[" << d << "].u32[_i] = (ctx->xmm[" << d << "].i32[_i] > _s.i32[_i]) ? 0xFFFFFFFFu : 0u; }"; break; }
            case X86_INS_PMINUB: { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<16; _i++) if (_s.u8[_i] < ctx->xmm[" << d << "].u8[_i]) ctx->xmm[" << d << "].u8[_i] = _s.u8[_i]; }"; break; }
            case X86_INS_PMAXUB: { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<16; _i++) if (_s.u8[_i] > ctx->xmm[" << d << "].u8[_i]) ctx->xmm[" << d << "].u8[_i] = _s.u8[_i]; }"; break; }
            case X86_INS_PMINSW: { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<8; _i++) if (_s.i16[_i] < ctx->xmm[" << d << "].i16[_i]) ctx->xmm[" << d << "].i16[_i] = _s.i16[_i]; }"; break; }
            case X86_INS_PMAXSW: { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<8; _i++) if (_s.i16[_i] > ctx->xmm[" << d << "].i16[_i]) ctx->xmm[" << d << "].i16[_i] = _s.i16[_i]; }"; break; }
            case X86_INS_PAVGB:  { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<16; _i++) ctx->xmm[" << d << "].u8[_i] = (uint8_t)(((uint16_t)ctx->xmm[" << d << "].u8[_i] + _s.u8[_i] + 1u) >> 1); }"; break; }
            case X86_INS_PAVGW:  { int d = xmm_index(ops[0].reg); os << "{ XmmReg _s = " << xmm_read_expr(ops[1]) << "; for (int _i=0; _i<8; _i++) ctx->xmm[" << d << "].u16[_i] = (uint16_t)(((uint32_t)ctx->xmm[" << d << "].u16[_i] + _s.u16[_i] + 1u) >> 1); }"; break; }

            case X86_INS_PSLLW: case X86_INS_PSRLW: case X86_INS_PSRAW: {
                int d = xmm_index(ops[0].reg);
                std::string cnt = (ops[1].type == X86_OP_IMM) ? std::to_string((uint32_t)ops[1].imm) : ("(" + xmm_read_expr(ops[1]) + ").u64[0]");
                os << "{ uint64_t _c = " << cnt << "; for (int _i=0; _i<8; _i++) ";
                if (id == X86_INS_PSLLW) os << "ctx->xmm[" << d << "].u16[_i] = (_c>=16)?0u:(uint16_t)(ctx->xmm[" << d << "].u16[_i]<<_c); }";
                else if (id == X86_INS_PSRLW) os << "ctx->xmm[" << d << "].u16[_i] = (_c>=16)?0u:(uint16_t)(ctx->xmm[" << d << "].u16[_i]>>_c); }";
                else os << "ctx->xmm[" << d << "].i16[_i] = (_c>=16)?(ctx->xmm[" << d << "].i16[_i]>>15):(int16_t)(ctx->xmm[" << d << "].i16[_i]>>_c); }";
                break;
            }
            case X86_INS_PSLLD: case X86_INS_PSRLD: case X86_INS_PSRAD: {
                int d = xmm_index(ops[0].reg);
                std::string cnt = (ops[1].type == X86_OP_IMM) ? std::to_string((uint32_t)ops[1].imm) : ("(" + xmm_read_expr(ops[1]) + ").u64[0]");
                os << "{ uint64_t _c = " << cnt << "; for (int _i=0; _i<4; _i++) ";
                if (id == X86_INS_PSLLD) os << "ctx->xmm[" << d << "].u32[_i] = (_c>=32)?0u:(ctx->xmm[" << d << "].u32[_i]<<_c); }";
                else if (id == X86_INS_PSRLD) os << "ctx->xmm[" << d << "].u32[_i] = (_c>=32)?0u:(ctx->xmm[" << d << "].u32[_i]>>_c); }";
                else os << "ctx->xmm[" << d << "].i32[_i] = (_c>=32)?(ctx->xmm[" << d << "].i32[_i]>>31):(ctx->xmm[" << d << "].i32[_i]>>_c); }";
                break;
            }
            case X86_INS_PSLLQ: case X86_INS_PSRLQ: {
                int d = xmm_index(ops[0].reg);
                std::string cnt = (ops[1].type == X86_OP_IMM) ? std::to_string((uint32_t)ops[1].imm) : ("(" + xmm_read_expr(ops[1]) + ").u64[0]");
                os << "{ uint64_t _c = " << cnt << "; for (int _i=0; _i<2; _i++) ";
                if (id == X86_INS_PSLLQ) os << "ctx->xmm[" << d << "].u64[_i] = (_c>=64)?0ull:(ctx->xmm[" << d << "].u64[_i]<<_c); }";
                else os << "ctx->xmm[" << d << "].u64[_i] = (_c>=64)?0ull:(ctx->xmm[" << d << "].u64[_i]>>_c); }";
                break;
            }
            case X86_INS_PSLLDQ: {
                int d = xmm_index(ops[0].reg);
                uint32_t s = std::min<uint32_t>((uint32_t)ops[1].imm, 16u);
                os << "{ XmmReg _r = {0}; for (int _i=" << s << "; _i<16; _i++) _r.u8[_i] = ctx->xmm[" << d << "].u8[_i-" << s << "]; ctx->xmm[" << d << "] = _r; }";
                break;
            }
            case X86_INS_PSRLDQ: {
                int d = xmm_index(ops[0].reg);
                uint32_t s = std::min<uint32_t>((uint32_t)ops[1].imm, 16u);
                os << "{ XmmReg _r = {0}; for (int _i=0; _i<" << (16 - s) << "; _i++) _r.u8[_i] = ctx->xmm[" << d << "].u8[_i+" << s << "]; ctx->xmm[" << d << "] = _r; }";
                break;
            }
            case X86_INS_LDMXCSR: os << "ctx->mxcsr = " << op_read(ops[0], 4) << ";"; break;
            case X86_INS_STMXCSR: os << op_write(ops[0], "ctx->mxcsr", 4); break;

            // --- SSE3 / SSSE3 / SSE4 ---
            case X86_INS_HADDPS: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _a = ctx->xmm[" << d << "], _b = " << xmm_read_expr(ops[1]) << "; "
                   << "ctx->xmm[" << d << "].f[0]=_a.f[0]+_a.f[1]; ctx->xmm[" << d << "].f[1]=_a.f[2]+_a.f[3]; "
                   << "ctx->xmm[" << d << "].f[2]=_b.f[0]+_b.f[1]; ctx->xmm[" << d << "].f[3]=_b.f[2]+_b.f[3]; }";
                break;
            }
            case X86_INS_PSHUFB: {
                int d = xmm_index(ops[0].reg);
                os << "{ XmmReg _a = ctx->xmm[" << d << "], _m = " << xmm_read_expr(ops[1]) << "; "
                   << "for (int _i=0; _i<16; _i++) ctx->xmm[" << d << "].u8[_i] = (_m.u8[_i] & 0x80u) ? 0u : _a.u8[_m.u8[_i] & 15u]; }";
                break;
            }

            default:
                handled = false;
                break;
        }

        if (!handled) {
            lctx.total_unhandled_insns++;
            lctx.unhandled_mnemonics[di.mnemonic]++;
            os << "recomp_unhandled(ctx, " << hex32(va) << ", \"" << di.mnemonic << " " << di.op_str << "\");";
        }
        os << "\n";

        // Handle fallthrough into a known separate function entry (when next_va is NOT in this function)
        bool is_term = (id == X86_INS_RET || id == X86_INS_JMP || id == X86_INS_INT3 || id == X86_INS_UD2);
        if (!is_term && !present_insns.count(next_va)) {
            if (lctx.all_func_entries.count(next_va)) {
                os << "    ";
                emit_target_call(os, next_va, true, lctx);
                os << "\n";
            }
        }
    }

    os << "}\n";
    return os.str();
}
