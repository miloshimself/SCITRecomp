#include "d3d9_shader_msl.hpp"
#include <cstdio>
#include <cstring>
#include <cmath>
#include <sstream>
#include <iomanip>
#include <unordered_map>
#include <set>
#include <algorithm>

// D3D9 shader opcodes
enum {
    D3DSIO_NOP = 0, D3DSIO_MOV = 1, D3DSIO_ADD = 2, D3DSIO_SUB = 3,
    D3DSIO_MAD = 4, D3DSIO_MUL = 5, D3DSIO_RCP = 6, D3DSIO_RSQ = 7,
    D3DSIO_DP3 = 8, D3DSIO_DP4 = 9, D3DSIO_MIN = 10, D3DSIO_MAX = 11,
    D3DSIO_SLT = 12, D3DSIO_SGE = 13, D3DSIO_EXP = 14, D3DSIO_LOG = 15,
    D3DSIO_LIT = 16, D3DSIO_DST = 17, D3DSIO_LRP = 18, D3DSIO_FRC = 19,
    D3DSIO_M4x4 = 20, D3DSIO_M4x3 = 21, D3DSIO_M3x4 = 22, D3DSIO_M3x3 = 23, D3DSIO_M3x2 = 24,
    D3DSIO_CALL = 25, D3DSIO_CALLNZ = 26, D3DSIO_LOOP = 27, D3DSIO_RET = 28, D3DSIO_ENDLOOP = 29,
    D3DSIO_LABEL = 30, D3DSIO_DCL = 31, D3DSIO_POW = 32, D3DSIO_CRS = 33, D3DSIO_SGN = 34,
    D3DSIO_ABS = 35, D3DSIO_NRM = 36, D3DSIO_SINCOS = 37, D3DSIO_REP = 38, D3DSIO_ENDREP = 39,
    D3DSIO_IF = 40, D3DSIO_IFC = 41, D3DSIO_ELSE = 42, D3DSIO_ENDIF = 43,
    D3DSIO_BREAK = 44, D3DSIO_BREAKC = 45, D3DSIO_MOVA = 46, D3DSIO_DEFB = 47, D3DSIO_DEFI = 48,
    D3DSIO_TEXCOORD = 64, D3DSIO_TEXKILL = 65, D3DSIO_TEX = 66,
    D3DSIO_TEXM3x2PAD = 71, D3DSIO_TEXM3x2TEX = 72,
    D3DSIO_TEXM3x3PAD = 73, D3DSIO_TEXM3x3TEX = 74, D3DSIO_TEXM3x3VSPEC = 76,
    D3DSIO_EXPP = 77, D3DSIO_LOGP = 78, D3DSIO_CND = 79, D3DSIO_DEF = 81,
    D3DSIO_TEXREG2RGB = 82, D3DSIO_TEXDP3TEX = 83, D3DSIO_TEXM3x2DEPTH = 84,
    D3DSIO_TEXDP3 = 85, D3DSIO_TEXM3x3 = 86, D3DSIO_TEXDEPTH = 87, D3DSIO_CMP = 88,
    D3DSIO_BEM = 89, D3DSIO_DP2ADD = 90, D3DSIO_DSX = 91, D3DSIO_DSY = 92,
    D3DSIO_TEXLDD = 93, D3DSIO_SETP = 94, D3DSIO_TEXLDL = 95, D3DSIO_BREAKP = 96,
    D3DSIO_PHASE = 0xFFFD, D3DSIO_COMMENT = 0xFFFE, D3DSIO_END = 0xFFFF
};

// Register types
enum {
    R_TEMP = 0, R_INPUT = 1, R_CONST = 2, R_ADDR_TEX = 3,
    R_RASTOUT = 4, R_ATTROUT = 5, R_TEXCRDOUT_OUT = 6,
    R_CONSTINT = 7, R_COLOROUT = 8, R_DEPTHOUT = 9, R_SAMPLER = 10,
    R_CONST2 = 11, R_CONST3 = 12, R_CONST4 = 13, R_CONSTBOOL = 14,
    R_LOOP = 15, R_TEMPFLOAT16 = 16, R_MISCTYPE = 17, R_LABEL = 18, R_PREDICATE = 19
};

int d3d9_usage_to_metal_attr(uint8_t usage, uint8_t idx) {
    switch (usage) {
        case 0:  return (idx < 2) ? idx : 0;         // POSITION
        case 1:  return 2;                           // BLENDWEIGHT
        case 2:  return 3;                           // BLENDINDICES
        case 3:  return 4 + (idx < 2 ? idx : 0);     // NORMAL
        case 4:  return 6;                           // PSIZE
        case 5:  return 8 + (idx < 8 ? idx : 7);     // TEXCOORD0..7
        case 6:  return 16;                          // TANGENT
        case 7:  return 17;                          // BINORMAL
        case 9:  return 0;                           // POSITIONT
        case 10: return 18 + (idx < 2 ? idx : 0);    // COLOR0..1
        default: return 7;
    }
}

static std::string varying_field_for_usage(uint8_t usage, uint8_t idx) {
    switch (usage) {
        case 0: case 9: return "position"; // POSITION / POSITIONT
        case 5: return "tc" + std::to_string(std::min<int>(idx, 9)); // TEXCOORD0..9
        case 10: return "col" + std::to_string(std::min<int>(idx, 1)); // COLOR0..1
        case 11: return "fog"; // FOG
        case 4:  return "fog"; // PSIZE
        case 3:  return "tc8"; // NORMAL passed as varying
        case 6:  return "tc9"; // TANGENT
        default: return "tc" + std::to_string(std::min<int>(idx, 9));
    }
}

static uint32_t get_reg_type(uint32_t tok) {
    return ((tok >> 28) & 0x7u) | ((tok >> 8) & 0x18u);
}

static uint32_t get_reg_num(uint32_t tok) {
    return tok & 0x7FFu;
}

static std::string swizzle_str(uint32_t tok, uint32_t mask = 0xF) {
    static const char ch[4] = {'x', 'y', 'z', 'w'};
    uint32_t sw = (tok >> 16) & 0xFFu;
    std::string s;
    for (int i = 0; i < 4; i++) {
        if (mask & (1u << i)) s.push_back(ch[(sw >> (i * 2)) & 3u]);
    }
    return s;
}

static std::string writemask_str(uint32_t tok, int& out_cnt) {
    static const char ch[4] = {'x', 'y', 'z', 'w'};
    uint32_t wm = (tok >> 16) & 0xFu;
    if (wm == 0) wm = 0xFu;
    std::string s;
    out_cnt = 0;
    for (int i = 0; i < 4; i++) {
        if (wm & (1u << i)) { s.push_back(ch[i]); out_cnt++; }
    }
    return s;
}

static std::string fmt_float(float f) {
    if (std::isnan(f) || std::isinf(f)) return "0.0f";
    char buf[64];
    std::snprintf(buf, sizeof(buf), "%.9g", f);
    std::string s(buf);
    if (s.find('.') == std::string::npos && s.find('e') == std::string::npos && s.find('E') == std::string::npos) {
        s += ".0";
    }
    s += "f";
    return s;
}

struct ShaderParam {
    uint32_t tok = 0;
    bool has_rel = false;
    uint32_t rel_tok = 0;
};

struct ShaderInsn {
    uint32_t op = 0;
    uint32_t op_tok = 0;
    std::vector<uint32_t> raw_params;
    std::vector<ShaderParam> params;
};

bool translate_d3d9_shader_to_msl(const uint32_t* tokens, CompiledMslShader& out, std::string& err_out) {
    if (!tokens) { err_out = "null tokens"; return false; }

    uint32_t ver = tokens[0];
    uint16_t type = (uint16_t)(ver >> 16);
    out.is_pixel  = (type == 0xFFFFu);
    out.major_ver = (uint8_t)((ver >> 8) & 0xFFu);
    out.minor_ver = (uint8_t)(ver & 0xFFu);
    if (type != 0xFFFEu && type != 0xFFFFu) {
        err_out = "invalid shader version token";
        return false;
    }

    // Parse all instructions
    std::vector<ShaderInsn> insns;
    size_t pos = 1;
    while (true) {
        uint32_t tok = tokens[pos++];
        uint32_t op = tok & 0xFFFFu;
        if (op == D3DSIO_END) break;
        if (op == D3DSIO_COMMENT) {
            uint32_t cnt = (tok >> 16) & 0x7FFFu;
            pos += cnt;
            continue;
        }
        if (op == D3DSIO_PHASE) continue;

        ShaderInsn si;
        si.op = op;
        si.op_tok = tok;

        uint32_t len = 0;
        if (out.major_ver >= 2) {
            len = (tok >> 24) & 0xFu;
        } else {
            // SM 1.x implicit lengths
            switch (op) {
                case D3DSIO_NOP: case D3DSIO_RET: case D3DSIO_ENDLOOP: case D3DSIO_ENDREP:
                case D3DSIO_ELSE: case D3DSIO_ENDIF: case D3DSIO_BREAK: len = 0; break;
                case D3DSIO_TEXKILL: case D3DSIO_TEXCOORD: case D3DSIO_TEX: case D3DSIO_LABEL:
                case D3DSIO_CALL: case D3DSIO_IF: case D3DSIO_REP: len = 1; break;
                case D3DSIO_DCL: case D3DSIO_MOV: case D3DSIO_RCP: case D3DSIO_RSQ:
                case D3DSIO_EXP: case D3DSIO_LOG: case D3DSIO_LIT: case D3DSIO_FRC:
                case D3DSIO_ABS: case D3DSIO_NRM: case D3DSIO_MOVA: case D3DSIO_DSX:
                case D3DSIO_DSY: case D3DSIO_EXPP: case D3DSIO_LOGP: case D3DSIO_CALLNZ:
                case D3DSIO_LOOP: case D3DSIO_IFC: case D3DSIO_BREAKC: case D3DSIO_DEFB: len = 2; break;
                case D3DSIO_MAD: case D3DSIO_LRP: case D3DSIO_CND: case D3DSIO_CMP:
                case D3DSIO_DP2ADD: case D3DSIO_SINCOS: len = 4; break;
                case D3DSIO_DEF: case D3DSIO_DEFI: len = 5; break;
                default: len = 3; break;
            }
        }

        for (uint32_t i = 0; i < len; i++) {
            si.raw_params.push_back(tokens[pos++]);
        }

        // Parse params (handling relative addressing tokens)
        if (op == D3DSIO_DEF || op == D3DSIO_DEFI || op == D3DSIO_DEFB || op == D3DSIO_DCL) {
            for (uint32_t rp : si.raw_params) si.params.push_back({rp, false, 0});
        } else {
            for (size_t i = 0; i < si.raw_params.size(); ) {
                ShaderParam sp;
                sp.tok = si.raw_params[i++];
                if ((sp.tok & (1u << 13)) && i < si.raw_params.size()) {
                    sp.has_rel = true;
                    sp.rel_tok = si.raw_params[i++];
                }
                si.params.push_back(sp);
            }
        }
        insns.push_back(std::move(si));
    }

    // Collect declarations, defs, used temps, samplers, inputs/outputs
    struct DefF { uint32_t reg; float v[4]; };
    struct DefI { uint32_t reg; int32_t v[4]; };
    struct DefB { uint32_t reg; bool v; };
    std::vector<DefF> def_fs;
    std::vector<DefI> def_is;
    std::vector<DefB> def_bs;
    std::unordered_map<uint32_t, float[4]> def_f_map;
    std::set<uint32_t> def_f_regs;

    // VS input declarations: vN -> (usage, usage_index, metal_attr)
    struct VsInputDecl { uint32_t reg; uint8_t usage; uint8_t idx; int attr; };
    std::unordered_map<uint32_t, VsInputDecl> vs_inputs;

    // VS output declarations (SM 3.0): oN -> field name in VSOut
    std::unordered_map<uint32_t, std::string> vs_out_map;
    // PS input declarations (SM 3.0): vN -> field name in VSOut
    std::unordered_map<uint32_t, std::string> ps_in_map;

    int max_temp = 0;
    int max_color_out = 0;
    uint32_t max_const_f = 0;
    bool uses_rel_const = false;
    bool uses_a0 = false;
    bool uses_vpos = false;
    bool uses_vface = false;

    for (const auto& si : insns) {
        if (si.op == D3DSIO_DEF && si.raw_params.size() >= 5) {
            DefF df;
            df.reg = get_reg_num(si.raw_params[0]);
            for (int k = 0; k < 4; k++) std::memcpy(&df.v[k], &si.raw_params[1 + k], 4);
            def_fs.push_back(df);
            def_f_regs.insert(df.reg);
            continue;
        }
        if (si.op == D3DSIO_DEFI && si.raw_params.size() >= 5) {
            DefI di;
            di.reg = get_reg_num(si.raw_params[0]);
            for (int k = 0; k < 4; k++) di.v[k] = (int32_t)si.raw_params[1 + k];
            def_is.push_back(di);
            continue;
        }
        if (si.op == D3DSIO_DEFB && si.raw_params.size() >= 2) {
            def_bs.push_back({get_reg_num(si.raw_params[0]), si.raw_params[1] != 0});
            continue;
        }
        if (si.op == D3DSIO_DCL && si.raw_params.size() >= 2) {
            uint32_t dcl_tok = si.raw_params[0];
            uint32_t reg_tok = si.raw_params[1];
            uint32_t rtype = get_reg_type(reg_tok);
            uint32_t rnum  = get_reg_num(reg_tok);
            uint8_t usage  = (uint8_t)(dcl_tok & 0x1Fu);
            uint8_t uidx   = (uint8_t)((dcl_tok >> 16) & 0xFu);

            if (rtype == R_SAMPLER && rnum < 16) {
                uint32_t stype = (dcl_tok >> 27) & 0xFu;
                out.sampler_kinds[rnum] = (stype == 3) ? SAMP_CUBE : (stype == 4) ? SAMP_VOLUME : SAMP_2D;
                out.sampler_mask |= (1u << rnum);
            } else if (!out.is_pixel && rtype == R_INPUT) {
                vs_inputs[rnum] = {rnum, usage, uidx, d3d9_usage_to_metal_attr(usage, uidx)};
            } else if (!out.is_pixel && rtype == R_TEXCRDOUT_OUT) {
                vs_out_map[rnum] = varying_field_for_usage(usage, uidx);
            } else if (out.is_pixel && rtype == R_INPUT) {
                ps_in_map[rnum] = varying_field_for_usage(usage, uidx);
            } else if (out.is_pixel && rtype == R_MISCTYPE) {
                if (rnum == 0) uses_vpos = true;
                if (rnum == 1) uses_vface = true;
            }
            continue;
        }

        // Scan operands for max temp, color out, samplers, etc.
        for (size_t i = 0; i < si.params.size(); i++) {
            uint32_t rt = get_reg_type(si.params[i].tok);
            uint32_t rn = get_reg_num(si.params[i].tok);
            if (rt == R_TEMP) max_temp = std::max(max_temp, (int)rn + 1);
            if (rt == R_CONST || rt == R_CONST2 || rt == R_CONST3 || rt == R_CONST4) {
                uint32_t cidx = rn;
                if (rt == R_CONST2) cidx += 2048;
                else if (rt == R_CONST3) cidx += 4096;
                else if (rt == R_CONST4) cidx += 6144;
                if (si.params[i].has_rel) {
                    uses_rel_const = true;
                } else if (!def_f_regs.count(cidx)) {
                    max_const_f = std::max(max_const_f, std::min<uint32_t>(cidx, 255u) + 1u);
                }
            }
            if (rt == R_COLOROUT) {
                max_color_out = std::max(max_color_out, (int)rn + 1);
                if (rn > 0) out.uses_mrt = true;
            }
            if (rt == R_DEPTHOUT) out.writes_depth = true;
            if (!out.is_pixel && rt == R_ADDR_TEX) uses_a0 = true;
            if (si.params[i].has_rel) uses_a0 = true;
            if (rt == R_SAMPLER && rn < 16 && out.sampler_kinds[rn] == SAMP_UNKNOWN) {
                out.sampler_kinds[rn] = SAMP_2D;
                out.sampler_mask |= (1u << rn);
            }
            if (out.is_pixel && rt == R_MISCTYPE) {
                if (rn == 0) uses_vpos = true;
                if (rn == 1) uses_vface = true;
            }
        }
    }
    if (max_temp < 16) max_temp = 16;
    if (max_color_out < 1) max_color_out = 1;
    out.num_color_outputs = max_color_out;
    out.max_const_f = uses_rel_const ? 256u : std::clamp<uint32_t>(max_const_f, 4u, 256u);

    // Compute a deterministic 64-bit hash of the D3D9 bytecode so each shader gets a unique
    // Metal entry point name (preventing MTLBinaryArchive function-name collisions).
    uint64_t bc_hash = 14695981039346656037ull;
    const uint8_t* bc_bytes = (const uint8_t*)tokens;
    for (size_t i = 0; i < pos * sizeof(uint32_t); i++) {
        bc_hash ^= bc_bytes[i];
        bc_hash *= 1099511628211ull;
    }
    char unique_entry[48];
    std::snprintf(unique_entry, sizeof(unique_entry), "%s_%016llx",
                  out.is_pixel ? "ps" : "vs", (unsigned long long)bc_hash);

    // Emit MSL header + structs
    std::ostringstream os;
    os << "#include <metal_stdlib>\nusing namespace metal;\n\n";
    os << "struct VSOut {\n";
    os << "    float4 position [[position]];\n";
    for (int i = 0; i < 10; i++) os << "    float4 tc" << i << " [[user(tc" << i << ")]];\n";
    os << "    float4 col0 [[user(col0)]];\n";
    os << "    float4 col1 [[user(col1)]];\n";
    os << "    float4 fog  [[user(fog)]];\n";
    os << "};\n\n";

    if (!out.is_pixel) {
        out.entry_name = unique_entry;
        std::string in_struct = "VSIn_" + out.entry_name;
        os << "// --- SCIT_SHADER_BODY ---\n";
        os << "struct " << in_struct << " {\n";
        std::set<int> used_attrs;
        for (const auto& kv : vs_inputs) {
            int attr = kv.second.attr;
            while (used_attrs.count(attr)) attr++;
            used_attrs.insert(attr);
            if (attr >= 0 && attr < 32) out.vs_attr_mask |= (1u << attr);
            os << "    float4 v" << kv.second.reg << " [[attribute(" << attr << ")]];\n";
        }
        os << "};\n\n";

        os << "vertex VSOut " << out.entry_name << "(" << in_struct << " vin [[stage_in]],\n";
        os << "    constant float4* c [[buffer(0)]],\n";
        os << "    constant int4* ci [[buffer(1)]],\n";
        os << "    constant uint* cb [[buffer(2)]]";
        for (int s = 0; s < 4; s++) {
            if (out.sampler_mask & (1u << s)) {
                const char* ttype = (out.sampler_kinds[s] == SAMP_CUBE) ? "texturecube<float>"
                                  : (out.sampler_kinds[s] == SAMP_VOLUME) ? "texture3d<float>" : "texture2d<float>";
                os << ",\n    " << ttype << " tex_" << s << " [[texture(" << s << ")]],\n";
                os << "    sampler samp_" << s << " [[sampler(" << s << ")]]";
            }
        }
        os << ") {\n";
        os << "    (void)c; (void)ci; (void)cb;\n";
        os << "    VSOut vout = {};\n";
        os << "    vout.position = float4(0.0f, 0.0f, 0.0f, 1.0f);\n";
        os << "    vout.col0 = float4(1.0f); vout.col1 = float4(0.0f);\n";
        for (int i = 0; i < 16; i++) {
            if (vs_inputs.count(i)) os << "    float4 v_" << i << " = vin.v" << i << ";\n";
        }
    } else {
        out.entry_name = unique_entry;
        std::string out_struct = "PSOut_" + out.entry_name;
        os << "// --- SCIT_SHADER_BODY ---\n";
        os << "struct " << out_struct << " {\n";
        for (int i = 0; i < max_color_out; i++) {
            os << "    float4 c" << i << " [[color(" << i << ")]];\n";
        }
        if (out.writes_depth) os << "    float depth [[depth(any)]];\n";
        os << "};\n\n";

        os << "fragment " << out_struct << " " << out.entry_name << "(VSOut pin [[stage_in]],\n";
        os << "    bool is_front [[front_facing]],\n";
        os << "    constant float4* c [[buffer(0)]],\n";
        os << "    constant int4* ci [[buffer(1)]],\n";
        os << "    constant uint* cb [[buffer(2)]],\n";
        os << "    constant float4& alpha_test [[buffer(3)]]";
        for (int s = 0; s < 16; s++) {
            if (out.sampler_mask & (1u << s)) {
                const char* ttype = (out.sampler_kinds[s] == SAMP_CUBE) ? "texturecube<float>"
                                  : (out.sampler_kinds[s] == SAMP_VOLUME) ? "texture3d<float>" : "texture2d<float>";
                os << ",\n    " << ttype << " tex_" << s << " [[texture(" << s << ")]],\n";
                os << "    sampler samp_" << s << " [[sampler(" << s << ")]]";
            }
        }
        os << ") {\n";
        os << "    (void)is_front; (void)c; (void)ci; (void)cb;\n";
        os << "    " << out_struct << " pout = {};\n";
        os << "    float4 oC[4] = { float4(0.0f), float4(0.0f), float4(0.0f), float4(0.0f) };\n";
        os << "    float oDepth = pin.position.z;\n";
        (void)uses_vpos; (void)uses_vface;
    }

    // Declare temps, address reg, loop counter, local def constants
    os << "    float4 r[" << max_temp << "];\n";
    os << "    for (int _i = 0; _i < " << max_temp << "; _i++) r[_i] = float4(0.0f);\n";
    if (uses_a0) os << "    int4 a0 = int4(0);\n";
    os << "    int aL = 0; (void)aL;\n";

    for (const auto& df : def_fs) {
        os << "    const float4 def_c" << df.reg << " = float4("
           << fmt_float(df.v[0]) << ", " << fmt_float(df.v[1]) << ", "
           << fmt_float(df.v[2]) << ", " << fmt_float(df.v[3]) << ");\n";
    }
    std::set<uint32_t> def_i_regs, def_b_regs;
    for (const auto& di : def_is) {
        def_i_regs.insert(di.reg);
        os << "    const int4 def_i" << di.reg << " = int4("
           << di.v[0] << ", " << di.v[1] << ", " << di.v[2] << ", " << di.v[3] << ");\n";
    }
    for (const auto& db : def_bs) {
        def_b_regs.insert(db.reg);
        os << "    const bool def_b" << db.reg << " = " << (db.v ? "true" : "false") << ";\n";
    }

    // Helper lambdas to format register names
    auto reg_base_expr = [&](const ShaderParam& sp, bool is_dst) -> std::string {
        uint32_t rt = get_reg_type(sp.tok);
        uint32_t rn = get_reg_num(sp.tok);
        if (rt == R_CONST2) { rt = R_CONST; rn += 2048; }
        else if (rt == R_CONST3) { rt = R_CONST; rn += 4096; }
        else if (rt == R_CONST4) { rt = R_CONST; rn += 6144; }

        switch (rt) {
            case R_TEMP: return "r[" + std::to_string(std::min<int>((int)rn, max_temp - 1)) + "]";
            case R_CONST: {
                if (sp.has_rel) {
                    uint32_t rrt = get_reg_type(sp.rel_tok);
                    std::string idx_expr;
                    if (rrt == R_LOOP) idx_expr = "aL";
                    else {
                        static const char ch[4] = {'x','y','z','w'};
                        idx_expr = std::string("a0.") + ch[(sp.rel_tok >> 16) & 3u];
                    }
                    return "c[clamp(" + idx_expr + " + " + std::to_string(rn) + ", 0, 255)]";
                }
                if (def_f_regs.count(rn)) return "def_c" + std::to_string(rn);
                return "c[" + std::to_string(std::min<uint32_t>(rn, 255u)) + "]";
            }
            case R_CONSTINT:
                if (def_i_regs.count(rn)) return "def_i" + std::to_string(rn);
                return "ci[" + std::to_string(std::min<uint32_t>(rn, 15u)) + "]";
            case R_CONSTBOOL:
                if (def_b_regs.count(rn)) return "def_b" + std::to_string(rn);
                return "(cb[" + std::to_string(std::min<uint32_t>(rn, 15u)) + "] != 0u)";
            case R_INPUT:
                if (!out.is_pixel) {
                    if (vs_inputs.count(rn)) return "v_" + std::to_string(rn);
                    return "float4(0.0f)";
                } else {
                    if (out.major_ver >= 3) {
                        auto it = ps_in_map.find(rn);
                        if (it != ps_in_map.end()) return "pin." + it->second;
                        return "pin.tc" + std::to_string(std::min<uint32_t>(rn, 9u));
                    } else {
                        return (rn == 0) ? "pin.col0" : "pin.col1";
                    }
                }
            case R_ADDR_TEX:
                if (!out.is_pixel) return "a0";
                else return "pin.tc" + std::to_string(std::min<uint32_t>(rn, 9u));
            case R_RASTOUT:
                if (rn == 0) return "vout.position";
                if (rn == 1) return "vout.fog";
                return "vout.fog";
            case R_ATTROUT:
                return (rn == 0) ? "vout.col0" : "vout.col1";
            case R_TEXCRDOUT_OUT:
                if (!out.is_pixel) {
                    if (out.major_ver >= 3) {
                        auto it = vs_out_map.find(rn);
                        if (it != vs_out_map.end()) return "vout." + it->second;
                    }
                    return "vout.tc" + std::to_string(std::min<uint32_t>(rn, 9u));
                }
                return "r[0]";
            case R_COLOROUT:
                return "oC[" + std::to_string(std::min<uint32_t>(rn, 3u)) + "]";
            case R_DEPTHOUT:
                return "oDepth";
            case R_MISCTYPE:
                if (rn == 0) return "float4(pin.position.xy, 0.0f, 0.0f)";
                return "float4(is_front ? 1.0f : -1.0f)";
            case R_LOOP:
                return "float4(float(aL))";
            default:
                return is_dst ? "r[0]" : "float4(0.0f)";
        }
    };

    auto src_expr = [&](const ShaderParam& sp, uint32_t mask = 0xF) -> std::string {
        std::string base = reg_base_expr(sp, false);
        std::string sw = swizzle_str(sp.tok, mask);
        std::string e = base + "." + sw;
        uint32_t mod = (sp.tok >> 24) & 0xFu;
        switch (mod) {
            case 1: e = "(-(" + e + "))"; break;                          // NEG
            case 2: e = "((" + e + ") - 0.5f)"; break;                     // BIAS
            case 3: e = "(-((" + e + ") - 0.5f))"; break;                  // BIASNEG
            case 4: e = "(((" + e + ") - 0.5f) * 2.0f)"; break;            // SIGN / BX2
            case 5: e = "(-(((" + e + ") - 0.5f) * 2.0f))"; break;         // SIGNNEG
            case 6: e = "(1.0f - (" + e + "))"; break;                     // COMP
            case 7: e = "((" + e + ") * 2.0f)"; break;                     // X2
            case 8: e = "(-((" + e + ") * 2.0f))"; break;                  // X2NEG
            case 11: e = "abs(" + e + ")"; break;                          // ABS
            case 12: e = "(-abs(" + e + "))"; break;                       // ABSNEG
            case 13: e = "(!(" + e + "))"; break;                          // NOT
            default: break;
        }
        return e;
    };

    auto emit_assign = [&](const ShaderParam& dst, const std::string& rhs_float4, std::string indent = "    ") {
        uint32_t rt = get_reg_type(dst.tok);
        std::string base = reg_base_expr(dst, true);
        uint32_t dmod = (dst.tok >> 20) & 0xFu;
        bool sat = (dmod & 1u) != 0;
        std::string val = sat ? ("saturate(" + rhs_float4 + ")") : rhs_float4;

        if (rt == R_DEPTHOUT) {
            os << indent << "oDepth = (" << val << ").x;\n";
            return;
        }
        if (rt == R_ADDR_TEX && !out.is_pixel) {
            int cnt = 0; std::string wm = writemask_str(dst.tok, cnt);
            os << indent << "a0." << wm << " = int" << (cnt > 1 ? std::to_string(cnt) : "")
               << "(round((" << val << ")." << wm << "));\n";
            return;
        }
        int cnt = 0;
        std::string wm = writemask_str(dst.tok, cnt);
        if (cnt == 4) {
            os << indent << base << " = " << val << ";\n";
        } else {
            os << indent << base << "." << wm << " = (" << val << ")." << wm << ";\n";
        }
    };

    int loop_depth = 0;
    std::string indent = "    ";

    for (const auto& si : insns) {
        if (si.op == D3DSIO_DCL || si.op == D3DSIO_DEF || si.op == D3DSIO_DEFI ||
            si.op == D3DSIO_DEFB || si.op == D3DSIO_NOP) continue;

        const auto& p = si.params;
        switch (si.op) {
            case D3DSIO_MOV:
                emit_assign(p[0], src_expr(p[1]), indent);
                break;
            case D3DSIO_MOVA:
                emit_assign(p[0], src_expr(p[1]), indent);
                break;
            case D3DSIO_ADD:
                emit_assign(p[0], "(" + src_expr(p[1]) + " + " + src_expr(p[2]) + ")", indent);
                break;
            case D3DSIO_SUB:
                emit_assign(p[0], "(" + src_expr(p[1]) + " - " + src_expr(p[2]) + ")", indent);
                break;
            case D3DSIO_MUL:
                emit_assign(p[0], "(" + src_expr(p[1]) + " * " + src_expr(p[2]) + ")", indent);
                break;
            case D3DSIO_MAD:
                emit_assign(p[0], "fma(" + src_expr(p[1]) + ", " + src_expr(p[2]) + ", " + src_expr(p[3]) + ")", indent);
                break;
            case D3DSIO_MIN:
                emit_assign(p[0], "min(" + src_expr(p[1]) + ", " + src_expr(p[2]) + ")", indent);
                break;
            case D3DSIO_MAX:
                emit_assign(p[0], "max(" + src_expr(p[1]) + ", " + src_expr(p[2]) + ")", indent);
                break;
            case D3DSIO_FRC:
                emit_assign(p[0], "fract(" + src_expr(p[1]) + ")", indent);
                break;
            case D3DSIO_ABS:
                emit_assign(p[0], "abs(" + src_expr(p[1]) + ")", indent);
                break;
            case D3DSIO_RCP:
                emit_assign(p[0], "float4(1.0f / (" + src_expr(p[1], 1) + "))", indent);
                break;
            case D3DSIO_RSQ:
                emit_assign(p[0], "float4(rsqrt(max(abs(" + src_expr(p[1], 1) + "), 1e-20f)))", indent);
                break;
            case D3DSIO_EXP: case D3DSIO_EXPP:
                emit_assign(p[0], "float4(exp2(" + src_expr(p[1], 1) + "))", indent);
                break;
            case D3DSIO_LOG: case D3DSIO_LOGP:
                emit_assign(p[0], "float4(log2(max(abs(" + src_expr(p[1], 1) + "), 1e-20f)))", indent);
                break;
            case D3DSIO_POW:
                emit_assign(p[0], "float4(pow(max(abs(" + src_expr(p[1], 1) + "), 1e-20f), " + src_expr(p[2], 1) + "))", indent);
                break;
            case D3DSIO_DP3:
                emit_assign(p[0], "float4(dot((" + src_expr(p[1]) + ").xyz, (" + src_expr(p[2]) + ").xyz))", indent);
                break;
            case D3DSIO_DP4:
                emit_assign(p[0], "float4(dot(" + src_expr(p[1]) + ", " + src_expr(p[2]) + "))", indent);
                break;
            case D3DSIO_DP2ADD:
                emit_assign(p[0], "float4(dot((" + src_expr(p[1]) + ").xy, (" + src_expr(p[2]) + ").xy) + (" + src_expr(p[3], 1) + "))", indent);
                break;
            case D3DSIO_SLT:
                emit_assign(p[0], "select(float4(0.0f), float4(1.0f), " + src_expr(p[1]) + " < " + src_expr(p[2]) + ")", indent);
                break;
            case D3DSIO_SGE:
                emit_assign(p[0], "select(float4(0.0f), float4(1.0f), " + src_expr(p[1]) + " >= " + src_expr(p[2]) + ")", indent);
                break;
            case D3DSIO_CMP:
                emit_assign(p[0], "select(" + src_expr(p[3]) + ", " + src_expr(p[2]) + ", " + src_expr(p[1]) + " >= float4(0.0f))", indent);
                break;
            case D3DSIO_CND:
                emit_assign(p[0], "select(" + src_expr(p[3]) + ", " + src_expr(p[2]) + ", " + src_expr(p[1]) + " > float4(0.5f))", indent);
                break;
            case D3DSIO_LRP:
                emit_assign(p[0], "mix(" + src_expr(p[3]) + ", " + src_expr(p[2]) + ", " + src_expr(p[1]) + ")", indent);
                break;
            case D3DSIO_NRM:
                emit_assign(p[0], "float4(normalize((" + src_expr(p[1]) + ").xyz + float3(1e-20f)), 0.0f)", indent);
                break;
            case D3DSIO_CRS:
                emit_assign(p[0], "float4(cross((" + src_expr(p[1]) + ").xyz, (" + src_expr(p[2]) + ").xyz), 0.0f)", indent);
                break;
            case D3DSIO_SGN:
                emit_assign(p[0], "sign(" + src_expr(p[1]) + ")", indent);
                break;
            case D3DSIO_SINCOS: {
                std::string ang = src_expr(p[1], 1);
                emit_assign(p[0], "float4(cos(" + ang + "), sin(" + ang + "), 0.0f, 1.0f)", indent);
                break;
            }
            case D3DSIO_LIT: {
                os << indent << "{ float4 _l = " << src_expr(p[1]) << "; float _sp = (_l.x > 0.0f && _l.y > 0.0f) ? pow(_l.y, clamp(_l.w, -128.0f, 128.0f)) : 0.0f; ";
                emit_assign(p[0], "float4(1.0f, max(_l.x, 0.0f), _sp, 1.0f)", "");
                os << indent << "}\n";
                break;
            }
            case D3DSIO_DST: {
                os << indent << "{ float4 _a = " << src_expr(p[1]) << ", _b = " << src_expr(p[2]) << "; ";
                emit_assign(p[0], "float4(1.0f, _a.y * _b.y, _a.z, _b.w)", "");
                os << indent << "}\n";
                break;
            }
            case D3DSIO_M4x4: case D3DSIO_M4x3: case D3DSIO_M3x4: case D3DSIO_M3x3: case D3DSIO_M3x2: {
                int rows = (si.op == D3DSIO_M4x4 || si.op == D3DSIO_M3x4) ? 4 : (si.op == D3DSIO_M3x2) ? 2 : 3;
                bool is4 = (si.op == D3DSIO_M4x4 || si.op == D3DSIO_M4x3);
                os << indent << "{ float4 _v = " << src_expr(p[1]) << "; float4 _res = float4(0.0f); ";
                for (int r = 0; r < rows; r++) {
                    ShaderParam rowp = p[2];
                    rowp.tok = (rowp.tok & ~0x7FFu) | ((get_reg_num(rowp.tok) + r) & 0x7FFu);
                    if (is4) os << "_res[" << r << "] = dot(_v, " << src_expr(rowp) << "); ";
                    else     os << "_res[" << r << "] = dot(_v.xyz, (" << src_expr(rowp) << ").xyz); ";
                }
                emit_assign(p[0], "_res", "");
                os << indent << "}\n";
                break;
            }
            case D3DSIO_DSX:
                emit_assign(p[0], "dfdx(" + src_expr(p[1]) + ")", indent);
                break;
            case D3DSIO_DSY:
                emit_assign(p[0], "dfdy(" + src_expr(p[1]) + ")", indent);
                break;
            case D3DSIO_TEXKILL:
                os << indent << "if (any((" << src_expr(p[0]) << ").xyz < float3(0.0f))) discard_fragment();\n";
                break;
            case D3DSIO_TEX: case D3DSIO_TEXLDL: case D3DSIO_TEXLDD: {
                if (p.size() == 1) {
                    // SM 1.x: tex tN -> sample tex_N at pin.tcN
                    uint32_t sn = get_reg_num(p[0].tok);
                    emit_assign(p[0], "tex_" + std::to_string(sn) + ".sample(samp_" + std::to_string(sn) + ", pin.tc" + std::to_string(sn) + ".xy)", indent);
                } else {
                    uint32_t sn = get_reg_num(p[2].tok);
                    D3D9SamplerKind sk = (sn < 16) ? out.sampler_kinds[sn] : SAMP_2D;
                    uint32_t ctrl = (si.op_tok >> 16) & 0xFFu;
                    bool is_proj = (si.op == D3DSIO_TEX && ctrl == 1);
                    bool is_bias = (si.op == D3DSIO_TEX && ctrl == 2);
                    std::string uv = src_expr(p[1]);
                    std::string tname = "tex_" + std::to_string(sn);
                    std::string sname = "samp_" + std::to_string(sn);
                    std::string call;
                    if (sk == SAMP_CUBE) {
                        std::string c = "(" + uv + ").xyz";
                        if (si.op == D3DSIO_TEXLDL) call = tname + ".sample(" + sname + ", " + c + ", level((" + uv + ").w))";
                        else if (is_bias) call = tname + ".sample(" + sname + ", " + c + ", bias((" + uv + ").w))";
                        else call = tname + ".sample(" + sname + ", " + c + ")";
                    } else if (sk == SAMP_VOLUME) {
                        std::string c = "(" + uv + ").xyz";
                        if (si.op == D3DSIO_TEXLDL) call = tname + ".sample(" + sname + ", " + c + ", level((" + uv + ").w))";
                        else call = tname + ".sample(" + sname + ", " + c + ")";
                    } else {
                        if (is_proj) call = tname + ".sample(" + sname + ", ((" + uv + ").xy / max((" + uv + ").w, 1e-20f)))";
                        else if (is_bias) call = tname + ".sample(" + sname + ", (" + uv + ").xy, bias((" + uv + ").w))";
                        else if (si.op == D3DSIO_TEXLDL) call = tname + ".sample(" + sname + ", (" + uv + ").xy, level((" + uv + ").w))";
                        else if (si.op == D3DSIO_TEXLDD && p.size() >= 5) {
                            call = tname + ".sample(" + sname + ", (" + uv + ").xy, gradient2d((" + src_expr(p[3]) + ").xy, (" + src_expr(p[4]) + ").xy))";
                        } else {
                            call = tname + ".sample(" + sname + ", (" + uv + ").xy)";
                        }
                    }
                    emit_assign(p[0], call, indent);
                }
                break;
            }
            case D3DSIO_IF: {
                os << indent << "if (" << reg_base_expr(p[0], false) << ") {\n";
                indent += "    ";
                break;
            }
            case D3DSIO_IFC: {
                uint32_t cmp = (si.op_tok >> 16) & 0x7u;
                const char* ops[] = {"==", ">", "==", ">=", "<", "!=", "<=", "=="};
                os << indent << "if ((" << src_expr(p[0], 1) << ") " << ops[cmp] << " (" << src_expr(p[1], 1) << ")) {\n";
                indent += "    ";
                break;
            }
            case D3DSIO_ELSE: {
                if (indent.size() >= 4) indent.resize(indent.size() - 4);
                os << indent << "} else {\n";
                indent += "    ";
                break;
            }
            case D3DSIO_ENDIF: {
                if (indent.size() >= 4) indent.resize(indent.size() - 4);
                os << indent << "}\n";
                break;
            }
            case D3DSIO_REP: {
                std::string lv = "_rep" + std::to_string(loop_depth++);
                os << indent << "for (int " << lv << " = 0; " << lv << " < clamp((" << reg_base_expr(p[0], false) << ").x, 0, 255); " << lv << "++) {\n";
                indent += "    ";
                break;
            }
            case D3DSIO_ENDREP: {
                if (indent.size() >= 4) indent.resize(indent.size() - 4);
                os << indent << "}\n";
                break;
            }
            case D3DSIO_LOOP: {
                std::string lv = "_lp" + std::to_string(loop_depth++);
                std::string iv = reg_base_expr(p[1], false);
                os << indent << "for (int " << lv << " = 0, _aL_prev" << loop_depth << " = aL; " << lv << " < clamp((" << iv << ").x, 0, 255); " << lv << "++) {\n";
                indent += "    ";
                os << indent << "aL = (" << iv << ").y + " << lv << " * (" << iv << ").z;\n";
                break;
            }
            case D3DSIO_ENDLOOP: {
                if (indent.size() >= 4) indent.resize(indent.size() - 4);
                os << indent << "}\n";
                break;
            }
            case D3DSIO_BREAK:
                os << indent << "break;\n";
                break;
            case D3DSIO_BREAKC: {
                uint32_t cmp = (si.op_tok >> 16) & 0x7u;
                const char* ops[] = {"==", ">", "==", ">=", "<", "!=", "<=", "=="};
                os << indent << "if ((" << src_expr(p[0], 1) << ") " << ops[cmp] << " (" << src_expr(p[1], 1) << ")) break;\n";
                break;
            }
            default:
                os << indent << "// unhandled D3D9 shader op " << si.op << "\n";
                break;
        }
    }

    if (!out.is_pixel) {
        os << "    return vout;\n}\n";
    } else {
        os << "    if (alpha_test.x > 0.5f) {\n"
           << "        float _a = oC[0].w, _ref = alpha_test.y; int _fn = int(alpha_test.z);\n"
           << "        bool _pass = (_fn == 8) || (_fn == 2 && _a < _ref) || (_fn == 3 && _a == _ref) ||\n"
           << "                     (_fn == 4 && _a <= _ref) || (_fn == 5 && _a > _ref) ||\n"
           << "                     (_fn == 6 && _a != _ref) || (_fn == 7 && _a >= _ref);\n"
           << "        if (!_pass) discard_fragment();\n"
           << "    }\n";
        for (int i = 0; i < max_color_out; i++) {
            os << "    pout.c" << i << " = oC[" << i << "];\n";
        }
        if (out.writes_depth) os << "    pout.depth = oDepth;\n";
        os << "    return pout;\n}\n";
    }

    out.msl_source = os.str();
    return true;
}

// --- D3D9 Shader Assembly Text -> Binary Bytecode Assembler ---
static uint32_t encode_reg_type_num(uint32_t rt, uint32_t rn) {
    return (1u << 31) | ((rt & 0x7u) << 28) | (((rt >> 3) & 0x3u) << 11) | (rn & 0x7FFu);
}

static int parse_comp_idx(char c) {
    switch (c) {
        case 'x': case 'r': return 0;
        case 'y': case 'g': return 1;
        case 'z': case 'b': return 2;
        case 'w': case 'a': return 3;
        default: return -1;
    }
}

static bool parse_reg_name(const std::string& s, uint32_t& out_rt, uint32_t& out_rn) {
    if (s.empty()) return false;
    if (s == "oPos")   { out_rt = R_RASTOUT; out_rn = 0; return true; }
    if (s == "oFog")   { out_rt = R_RASTOUT; out_rn = 1; return true; }
    if (s == "oPts")   { out_rt = R_RASTOUT; out_rn = 2; return true; }
    if (s == "oDepth") { out_rt = R_DEPTHOUT; out_rn = 0; return true; }
    if (s == "vPos")   { out_rt = R_MISCTYPE; out_rn = 0; return true; }
    if (s == "vFace")  { out_rt = R_MISCTYPE; out_rn = 1; return true; }
    if (s == "aL")     { out_rt = R_LOOP; out_rn = 0; return true; }
    if (s.size() >= 3 && s[0] == 'o' && (s[1] == 'C' || s[1] == 'c')) {
        out_rt = R_COLOROUT; out_rn = (uint32_t)std::strtoul(s.c_str() + 2, nullptr, 10); return true;
    }
    if (s.size() >= 3 && s[0] == 'o' && (s[1] == 'D' || s[1] == 'd')) {
        out_rt = R_ATTROUT; out_rn = (uint32_t)std::strtoul(s.c_str() + 2, nullptr, 10); return true;
    }
    if (s.size() >= 3 && s[0] == 'o' && (s[1] == 'T' || s[1] == 't')) {
        out_rt = R_TEXCRDOUT_OUT; out_rn = (uint32_t)std::strtoul(s.c_str() + 2, nullptr, 10); return true;
    }
    if (s.size() >= 2 && std::isdigit((unsigned char)s[1])) {
        out_rn = (uint32_t)std::strtoul(s.c_str() + 1, nullptr, 10);
        switch (s[0]) {
            case 'r': out_rt = R_TEMP; return true;
            case 'v': out_rt = R_INPUT; return true;
            case 'c': out_rt = R_CONST; return true;
            case 'i': out_rt = R_CONSTINT; return true;
            case 'b': out_rt = R_CONSTBOOL; return true;
            case 's': out_rt = R_SAMPLER; return true;
            case 'a': out_rt = R_ADDR_TEX; return true;
            case 't': out_rt = R_ADDR_TEX; return true;
            case 'o': out_rt = R_TEXCRDOUT_OUT; return true;
            case 'p': out_rt = R_PREDICATE; return true;
            case 'l': out_rt = R_LABEL; return true;
            default: return false;
        }
    }
    return false;
}

static bool encode_asm_operand(const std::string& raw, bool is_dst, bool dst_sat,
                               std::vector<uint32_t>& out_dwords) {
    std::string s = raw;
    // Strip leading/trailing whitespace
    while (!s.empty() && std::isspace((unsigned char)s.front())) s.erase(s.begin());
    while (!s.empty() && std::isspace((unsigned char)s.back())) s.pop_back();
    if (s.empty()) return false;

    bool neg = false, one_minus = false, log_not = false;
    if (!is_dst) {
        if (s.rfind("1-", 0) == 0) { one_minus = true; s = s.substr(2); }
        else if (s[0] == '-') { neg = true; s = s.substr(1); }
        else if (s[0] == '!') { log_not = true; s = s.substr(1); }
    }

    // Separate optional relative addressing [a0.x] or [aL]
    std::string rel_part;
    size_t lb = s.find('[');
    if (lb != std::string::npos) {
        size_t rb = s.find(']', lb);
        if (rb == std::string::npos) return false;
        rel_part = s.substr(lb + 1, rb - lb - 1);
        s = s.substr(0, lb) + s.substr(rb + 1);
    }

    // Separate swizzle / writemask after '.'
    std::string sw_part;
    size_t dot = s.find('.');
    if (dot != std::string::npos) {
        sw_part = s.substr(dot + 1);
        s = s.substr(0, dot);
    }

    // Separate source suffix modifiers (_abs, _bx2, _bias, _x2)
    uint32_t src_mod = 0;
    if (!is_dst) {
        bool is_abs = false, is_bx2 = false, is_bias = false, is_x2 = false;
        size_t us = s.find('_');
        if (us != std::string::npos) {
            std::string suf = s.substr(us + 1);
            s = s.substr(0, us);
            if (suf == "abs") is_abs = true;
            else if (suf == "bx2") is_bx2 = true;
            else if (suf == "bias") is_bias = true;
            else if (suf == "x2") is_x2 = true;
        }
        if (is_abs)       src_mod = neg ? 12u : 11u;
        else if (is_bx2)  src_mod = neg ? 5u  : 4u;
        else if (is_bias) src_mod = neg ? 3u  : 2u;
        else if (is_x2)   src_mod = neg ? 8u  : 7u;
        else if (one_minus) src_mod = 6u;
        else if (log_not)   src_mod = 13u;
        else if (neg)       src_mod = 1u;
    }

    uint32_t rt = 0, rn = 0;
    if (!parse_reg_name(s, rt, rn)) return false;

    uint32_t tok = encode_reg_type_num(rt, rn);
    if (is_dst) {
        uint32_t wm = 0;
        if (sw_part.empty()) {
            wm = 0xFu;
        } else {
            for (char c : sw_part) {
                int ci = parse_comp_idx(c);
                if (ci >= 0) wm |= (1u << ci);
            }
            if (wm == 0) wm = 0xFu;
        }
        tok |= (wm << 16);
        if (dst_sat) tok |= (1u << 20);
    } else {
        uint32_t sw = 0;
        if (sw_part.empty()) {
            sw = 0xE4u; // .xyzw
        } else {
            int last = 0;
            for (int i = 0; i < 4; i++) {
                if (i < (int)sw_part.size()) {
                    int ci = parse_comp_idx(sw_part[i]);
                    if (ci >= 0) last = ci;
                }
                sw |= ((uint32_t)last << (i * 2));
            }
        }
        tok |= (sw << 16) | (src_mod << 24);
    }

    uint32_t rel_tok = 0;
    bool has_rel = false;
    if (!rel_part.empty()) {
        std::vector<uint32_t> tmp;
        if (encode_asm_operand(rel_part, false, false, tmp) && !tmp.empty()) {
            tok |= (1u << 13);
            rel_tok = tmp[0];
            has_rel = true;
        }
    }

    out_dwords.push_back(tok);
    if (has_rel) out_dwords.push_back(rel_tok);
    return true;
}

bool assemble_d3d9_shader_text(const char* src, size_t len, std::vector<uint32_t>& out_tokens, std::string& err_out) {
    out_tokens.clear();
    if (!src || len == 0) { err_out = "empty shader assembly"; return false; }

    static const std::unordered_map<std::string, uint32_t> kOpcodes = {
        {"nop", D3DSIO_NOP}, {"mov", D3DSIO_MOV}, {"add", D3DSIO_ADD}, {"sub", D3DSIO_SUB},
        {"mad", D3DSIO_MAD}, {"mul", D3DSIO_MUL}, {"rcp", D3DSIO_RCP}, {"rsq", D3DSIO_RSQ},
        {"dp3", D3DSIO_DP3}, {"dp4", D3DSIO_DP4}, {"min", D3DSIO_MIN}, {"max", D3DSIO_MAX},
        {"slt", D3DSIO_SLT}, {"sge", D3DSIO_SGE}, {"exp", D3DSIO_EXP}, {"expp", D3DSIO_EXPP},
        {"log", D3DSIO_LOG}, {"logp", D3DSIO_LOGP}, {"lit", D3DSIO_LIT}, {"dst", D3DSIO_DST},
        {"lrp", D3DSIO_LRP}, {"frc", D3DSIO_FRC}, {"m4x4", D3DSIO_M4x4}, {"m4x3", D3DSIO_M4x3},
        {"m3x4", D3DSIO_M3x4}, {"m3x3", D3DSIO_M3x3}, {"m3x2", D3DSIO_M3x2},
        {"pow", D3DSIO_POW}, {"crs", D3DSIO_CRS}, {"sgn", D3DSIO_SGN}, {"abs", D3DSIO_ABS},
        {"nrm", D3DSIO_NRM}, {"sincos", D3DSIO_SINCOS}, {"rep", D3DSIO_REP}, {"endrep", D3DSIO_ENDREP},
        {"loop", D3DSIO_LOOP}, {"endloop", D3DSIO_ENDLOOP}, {"if", D3DSIO_IF}, {"else", D3DSIO_ELSE},
        {"endif", D3DSIO_ENDIF}, {"break", D3DSIO_BREAK}, {"mova", D3DSIO_MOVA},
        {"texkill", D3DSIO_TEXKILL}, {"texld", D3DSIO_TEX}, {"tex", D3DSIO_TEX},
        {"texldl", D3DSIO_TEXLDL}, {"texldd", D3DSIO_TEXLDD}, {"cnd", D3DSIO_CND},
        {"cmp", D3DSIO_CMP}, {"dp2add", D3DSIO_DP2ADD}, {"dsx", D3DSIO_DSX}, {"dsy", D3DSIO_DSY},
    };

    static const std::unordered_map<std::string, uint8_t> kDclUsage = {
        {"position", 0}, {"blendweight", 1}, {"blendindices", 2}, {"normal", 3},
        {"psize", 4}, {"texcoord", 5}, {"tangent", 6}, {"binormal", 7},
        {"tessfactor", 8}, {"positiont", 9}, {"color", 10}, {"fog", 11},
        {"depth", 12}, {"sample", 13},
    };

    std::string text(src, len);
    std::istringstream iss(text);
    std::string line;
    bool got_version = false;

    while (std::getline(iss, line)) {
        // Strip comments (// or ;)
        size_t cpos = line.find("//");
        if (cpos != std::string::npos) line.resize(cpos);
        cpos = line.find(';');
        if (cpos != std::string::npos) line.resize(cpos);

        // Trim
        size_t a = 0;
        while (a < line.size() && std::isspace((unsigned char)line[a])) a++;
        size_t b = line.size();
        while (b > a && std::isspace((unsigned char)line[b - 1])) b--;
        if (a >= b) continue;
        line = line.substr(a, b - a);

        // Split opcode and rest
        size_t sp = 0;
        while (sp < line.size() && !std::isspace((unsigned char)line[sp])) sp++;
        std::string mnem = line.substr(0, sp);
        std::string rest = (sp < line.size()) ? line.substr(sp) : "";

        // Version line: vs_M_m / ps_M_m
        if (!got_version && mnem.size() >= 6 &&
            ((mnem[0] == 'v' && mnem[1] == 's') || (mnem[0] == 'p' && mnem[1] == 's')) &&
            mnem[2] == '_' && mnem[4] == '_') {
            bool is_ps = (mnem[0] == 'p');
            uint32_t maj = (uint32_t)(mnem[3] - '0');
            uint32_t min = (uint32_t)(mnem[5] - '0');
            out_tokens.push_back((is_ps ? 0xFFFF0000u : 0xFFFE0000u) | (maj << 8) | min);
            got_version = true;
            continue;
        }
        if (!got_version) continue;

        // Split comma-separated args
        std::vector<std::string> args;
        std::string cur;
        for (char c : rest) {
            if (c == ',') {
                size_t l = 0, r = cur.size();
                while (l < r && std::isspace((unsigned char)cur[l])) l++;
                while (r > l && std::isspace((unsigned char)cur[r - 1])) r--;
                if (r > l) args.push_back(cur.substr(l, r - l));
                cur.clear();
            } else {
                cur.push_back(c);
            }
        }
        {
            size_t l = 0, r = cur.size();
            while (l < r && std::isspace((unsigned char)cur[l])) l++;
            while (r > l && std::isspace((unsigned char)cur[r - 1])) r--;
            if (r > l) args.push_back(cur.substr(l, r - l));
        }

        // Declarations: dcl_*
        if (mnem == "dcl" || mnem.rfind("dcl_", 0) == 0) {
            if (args.empty()) continue;
            std::string d = (mnem.size() > 4) ? mnem.substr(4) : "";
            // Strip _centroid / _pp
            size_t u = d.find("_centroid");
            if (u != std::string::npos) d.erase(u, 9);
            u = d.find("_pp");
            if (u != std::string::npos) d.erase(u, 3);

            uint32_t dcl_tok = (1u << 31);
            if (d == "2d")          dcl_tok |= (2u << 27);
            else if (d == "cube")   dcl_tok |= (3u << 27);
            else if (d == "volume") dcl_tok |= (4u << 27);
            else if (!d.empty()) {
                // Separate trailing usage index digit(s) e.g. texcoord1, color1
                size_t k = d.size();
                while (k > 0 && std::isdigit((unsigned char)d[k - 1])) k--;
                std::string uname = d.substr(0, k);
                uint32_t uidx = (k < d.size()) ? (uint32_t)std::strtoul(d.c_str() + k, nullptr, 10) : 0u;
                auto it = kDclUsage.find(uname);
                uint8_t usage = (it != kDclUsage.end()) ? it->second : 5u;
                dcl_tok |= (uint32_t)usage | ((uidx & 0xFu) << 16);
            }
            std::vector<uint32_t> reg_dw;
            if (!encode_asm_operand(args[0], true, false, reg_dw) || reg_dw.empty()) continue;
            out_tokens.push_back(D3DSIO_DCL | (2u << 24));
            out_tokens.push_back(dcl_tok);
            out_tokens.push_back(reg_dw[0]);
            continue;
        }

        // def / defi / defb
        if (mnem == "def" && args.size() >= 5) {
            std::vector<uint32_t> dst_dw;
            if (encode_asm_operand(args[0], true, false, dst_dw) && !dst_dw.empty()) {
                out_tokens.push_back(D3DSIO_DEF | (5u << 24));
                out_tokens.push_back(dst_dw[0]);
                for (int k = 0; k < 4; k++) {
                    float f = std::strtof(args[1 + k].c_str(), nullptr);
                    uint32_t u; std::memcpy(&u, &f, 4);
                    out_tokens.push_back(u);
                }
            }
            continue;
        }
        if (mnem == "defi" && args.size() >= 5) {
            std::vector<uint32_t> dst_dw;
            if (encode_asm_operand(args[0], true, false, dst_dw) && !dst_dw.empty()) {
                out_tokens.push_back(D3DSIO_DEFI | (5u << 24));
                out_tokens.push_back(dst_dw[0]);
                for (int k = 0; k < 4; k++) out_tokens.push_back((uint32_t)std::strtol(args[1 + k].c_str(), nullptr, 10));
            }
            continue;
        }
        if (mnem == "defb" && args.size() >= 2) {
            std::vector<uint32_t> dst_dw;
            if (encode_asm_operand(args[0], true, false, dst_dw) && !dst_dw.empty()) {
                out_tokens.push_back(D3DSIO_DEFB | (2u << 24));
                out_tokens.push_back(dst_dw[0]);
                out_tokens.push_back((args[1] == "true" || args[1] == "1") ? 1u : 0u);
            }
            continue;
        }

        // Parse modifiers (_sat, _pp) and special controls (texldp, texldb, if_*, break_*)
        bool dst_sat = false;
        uint32_t ctrl = 0;
        std::string base_mnem = mnem;
        auto strip_suffix = [&](const char* suf) -> bool {
            size_t sl = std::strlen(suf);
            if (base_mnem.size() > sl && base_mnem.compare(base_mnem.size() - sl, sl, suf) == 0) {
                base_mnem.resize(base_mnem.size() - sl);
                return true;
            }
            return false;
        };
        if (strip_suffix("_pp")) {}
        if (strip_suffix("_sat")) dst_sat = true;
        if (strip_suffix("_pp")) {}

        uint32_t op = D3DSIO_NOP;
        bool has_dst = true;
        if (base_mnem == "texldp") { op = D3DSIO_TEX; ctrl = 1; }
        else if (base_mnem == "texldb") { op = D3DSIO_TEX; ctrl = 2; }
        else if (base_mnem.rfind("if_", 0) == 0 || base_mnem.rfind("break_", 0) == 0) {
            bool is_brk = (base_mnem[0] == 'b');
            op = is_brk ? D3DSIO_BREAKC : D3DSIO_IFC;
            has_dst = false;
            std::string cmp = base_mnem.substr(is_brk ? 6 : 3);
            if (cmp == "gt") ctrl = 1;
            else if (cmp == "eq") ctrl = 2;
            else if (cmp == "ge") ctrl = 3;
            else if (cmp == "lt") ctrl = 4;
            else if (cmp == "ne") ctrl = 5;
            else if (cmp == "le") ctrl = 6;
        } else {
            auto it = kOpcodes.find(base_mnem);
            if (it == kOpcodes.end()) {
                err_out = "unknown shader asm opcode: " + mnem;
                return false;
            }
            op = it->second;
            if (op == D3DSIO_IF || op == D3DSIO_REP || op == D3DSIO_LOOP ||
                op == D3DSIO_ELSE || op == D3DSIO_ENDIF || op == D3DSIO_ENDREP ||
                op == D3DSIO_ENDLOOP || op == D3DSIO_BREAK || op == D3DSIO_TEXKILL || op == D3DSIO_NOP) {
                has_dst = false;
            }
        }

        std::vector<uint32_t> op_dwords;
        for (size_t i = 0; i < args.size(); i++) {
            bool arg_is_dst = (i == 0 && has_dst);
            if (!encode_asm_operand(args[i], arg_is_dst, arg_is_dst && dst_sat, op_dwords)) {
                err_out = "failed to encode operand '" + args[i] + "' in line: " + line;
                return false;
            }
        }
        out_tokens.push_back(op | ((uint32_t)op_dwords.size() << 24) | (ctrl << 16));
        for (uint32_t dw : op_dwords) out_tokens.push_back(dw);
    }

    if (!got_version) {
        err_out = "missing vs_X_Y / ps_X_Y version directive";
        return false;
    }
    out_tokens.push_back(D3DSIO_END);
    return true;
}
