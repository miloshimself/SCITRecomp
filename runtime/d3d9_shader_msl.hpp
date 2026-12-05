#pragma once
#include <cstdint>
#include <string>
#include <vector>

enum D3D9SamplerKind {
    SAMP_UNKNOWN = 0,
    SAMP_2D      = 2,
    SAMP_CUBE    = 3,
    SAMP_VOLUME  = 4,
};

struct CompiledMslShader {
    bool is_pixel = false;
    uint8_t major_ver = 0;
    uint8_t minor_ver = 0;
    std::string msl_source;
    std::string entry_name;
    // Sampler types declared by this shader (slots 0..15)
    D3D9SamplerKind sampler_kinds[16] = {};
    uint32_t sampler_mask = 0;
    uint32_t vs_attr_mask = 0; // bitmask of Metal [[attribute(N)]] slots used by VSIn
    uint32_t max_const_f = 256;
    bool writes_depth = false;
    bool uses_mrt = false;
    int num_color_outputs = 1;
};

// Map D3D9 (D3DDECLUSAGE, usage_index) -> canonical Metal vertex [[attribute(slot)]]
int d3d9_usage_to_metal_attr(uint8_t usage, uint8_t usage_index);

// Translate D3D9 binary shader bytecode (SM 1.1 / 2.0 / 3.0) into Metal Shading Language
bool translate_d3d9_shader_to_msl(const uint32_t* tokens, CompiledMslShader& out, std::string& err_out);

// Assemble D3D9 text shader assembly (vs_1_1..vs_3_0 / ps_1_1..ps_3_0) into D3D9 binary bytecode tokens
bool assemble_d3d9_shader_text(const char* src, size_t len, std::vector<uint32_t>& out_tokens, std::string& err_out);
