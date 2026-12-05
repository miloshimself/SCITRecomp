#include "pe_loader.hpp"
#include <cstdio>
#include <cstring>
#include <algorithm>
#include <cctype>

std::string to_lower_str(const std::string& s) {
    std::string r = s;
    for (char& c : r) c = (char)std::tolower((unsigned char)c);
    return r;
}

static uint16_t rd16(const uint8_t* p) {
    uint16_t v;
    std::memcpy(&v, p, 2);
    return v;
}

static uint32_t rd32(const uint8_t* p) {
    uint32_t v;
    std::memcpy(&v, p, 4);
    return v;
}

static void wr32(uint8_t* p, uint32_t v) {
    std::memcpy(p, &v, 4);
}

static std::string read_cstr_img(const std::vector<uint8_t>& img, uint32_t rva) {
    if (rva >= img.size()) return "";
    size_t end = rva;
    while (end < img.size() && img[end] != 0) end++;
    return std::string((const char*)img.data() + rva, end - rva);
}

bool load_pe_module(const std::string& path, uint32_t target_base, LoadedModule& out) {
    FILE* f = std::fopen(path.c_str(), "rb");
    if (!f) {
        std::fprintf(stderr, "[pe_loader] Failed to open %s\n", path.c_str());
        return false;
    }
    std::fseek(f, 0, SEEK_END);
    size_t file_sz = (size_t)std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    std::vector<uint8_t> raw(file_sz);
    if (std::fread(raw.data(), 1, file_sz, f) != file_sz) {
        std::fclose(f);
        return false;
    }
    std::fclose(f);

    if (file_sz < 0x100 || raw[0] != 'M' || raw[1] != 'Z') {
        std::fprintf(stderr, "[pe_loader] Invalid MZ header in %s\n", path.c_str());
        return false;
    }

    // Extract basename
    size_t slash = path.find_last_of("/\\");
    out.name = to_lower_str(slash == std::string::npos ? path : path.substr(slash + 1));
    out.file_path = path;

    uint32_t pe_off = rd32(raw.data() + 0x3c);
    if (pe_off + 24 > file_sz || std::memcmp(raw.data() + pe_off, "PE\0\0", 4) != 0) {
        std::fprintf(stderr, "[pe_loader] Invalid PE signature in %s\n", path.c_str());
        return false;
    }

    uint16_t num_sec = rd16(raw.data() + pe_off + 6);
    uint16_t opt_sz = rd16(raw.data() + pe_off + 20);
    uint16_t chars = rd16(raw.data() + pe_off + 22);
    out.is_dll = (chars & 0x2000) != 0;

    uint32_t opt_off = pe_off + 24;
    uint16_t magic = rd16(raw.data() + opt_off);
    if (magic != 0x10b) {
        std::fprintf(stderr, "[pe_loader] Not PE32 (magic=0x%x) in %s\n", magic, path.c_str());
        return false;
    }

    uint32_t entry_rva = rd32(raw.data() + opt_off + 16);
    out.orig_image_base = rd32(raw.data() + opt_off + 28);
    out.target_base = target_base;
    out.size_of_image = rd32(raw.data() + opt_off + 56);
    uint32_t size_of_headers = rd32(raw.data() + opt_off + 60);
    uint32_t num_rva = rd32(raw.data() + opt_off + 92);

    out.entry_va = entry_rva ? (target_base + entry_rva) : 0;

    struct DataDir { uint32_t rva, size; };
    DataDir dd[16] = {};
    for (uint32_t i = 0; i < std::min(num_rva, 16u); i++) {
        dd[i].rva = rd32(raw.data() + opt_off + 96 + i * 8);
        dd[i].size = rd32(raw.data() + opt_off + 96 + i * 8 + 4);
    }

    // Allocate flat image and copy headers + sections
    out.image.assign(out.size_of_image, 0);
    std::memcpy(out.image.data(), raw.data(), std::min<size_t>(size_of_headers, std::min<size_t>(file_sz, out.size_of_image)));

    uint32_t sec_off = opt_off + opt_sz;
    for (uint16_t i = 0; i < num_sec; i++) {
        const uint8_t* s = raw.data() + sec_off + i * 40;
        PeSection sec;
        char nbuf[9] = {};
        std::memcpy(nbuf, s, 8);
        sec.name = nbuf;
        sec.virtual_size = rd32(s + 8);
        sec.virtual_address = rd32(s + 12);
        sec.raw_size = rd32(s + 16);
        sec.raw_ptr = rd32(s + 20);
        sec.characteristics = rd32(s + 36);
        out.sections.push_back(sec);

        if (sec.raw_size > 0 && sec.raw_ptr < file_sz && sec.virtual_address < out.size_of_image) {
            size_t copy_sz = std::min<size_t>(sec.raw_size, file_sz - sec.raw_ptr);
            copy_sz = std::min<size_t>(copy_sz, out.size_of_image - sec.virtual_address);
            std::memcpy(out.image.data() + sec.virtual_address, raw.data() + sec.raw_ptr, copy_sz);
        }

        if (sec.is_executable()) {
            uint32_t csize = sec.virtual_size ? sec.virtual_size : sec.raw_size;
            if (sec.virtual_address + csize > out.size_of_image) {
                csize = out.size_of_image - sec.virtual_address;
            }
            out.code_ranges.push_back({target_base + sec.virtual_address, target_base + sec.virtual_address + csize});
        }
    }

    // Update ImageBase in mapped PE header to target_base (in case runtime inspects PE header)
    wr32(out.image.data() + opt_off + 28, target_base);

    // Apply base relocations (DataDir[5]) and record all reloc sites
    int32_t delta = (int32_t)(target_base - out.orig_image_base);
    if (dd[5].rva && dd[5].size) {
        uint32_t cur = dd[5].rva;
        uint32_t end = dd[5].rva + dd[5].size;
        while (cur + 8 <= end && cur + 8 <= out.size_of_image) {
            uint32_t page_rva = rd32(out.image.data() + cur);
            uint32_t block_sz = rd32(out.image.data() + cur + 4);
            if (block_sz < 8) break;
            uint32_t count = (block_sz - 8) / 2;
            for (uint32_t i = 0; i < count; i++) {
                uint16_t entry = rd16(out.image.data() + cur + 8 + i * 2);
                uint16_t type = entry >> 12;
                uint16_t off = entry & 0x0FFF;
                if (type == 3) { // IMAGE_REL_BASED_HIGHLOW
                    uint32_t rva = page_rva + off;
                    if (rva + 4 <= out.size_of_image) {
                        uint32_t val = rd32(out.image.data() + rva);
                        val = (uint32_t)((int32_t)val + delta);
                        wr32(out.image.data() + rva, val);
                        out.reloc_sites.insert(target_base + rva);
                        if (out.is_code_va(val)) {
                            out.reloc_code_targets.push_back(val);
                        }
                    }
                }
            }
            cur += block_sz;
        }
    }

    // Parse Exports (DataDir[0])
    if (dd[0].rva && dd[0].rva + 40 <= out.size_of_image) {
        const uint8_t* exp = out.image.data() + dd[0].rva;
        uint32_t ord_base = rd32(exp + 16);
        uint32_t num_funcs = rd32(exp + 20);
        uint32_t num_names = rd32(exp + 24);
        uint32_t funcs_rva = rd32(exp + 28);
        uint32_t names_rva = rd32(exp + 32);
        uint32_t ords_rva = rd32(exp + 36);

        std::unordered_map<uint32_t, std::string> idx_to_name;
        for (uint32_t i = 0; i < num_names; i++) {
            uint32_t nrva = rd32(out.image.data() + names_rva + i * 4);
            uint16_t ord_idx = rd16(out.image.data() + ords_rva + i * 2);
            idx_to_name[ord_idx] = read_cstr_img(out.image, nrva);
        }

        for (uint32_t i = 0; i < num_funcs; i++) {
            uint32_t frva = rd32(out.image.data() + funcs_rva + i * 4);
            if (frva == 0) continue;
            // Skip forwarded exports (pointing inside export directory)
            if (frva >= dd[0].rva && frva < dd[0].rva + dd[0].size) continue;
            ExportEntry e;
            e.ordinal = (uint16_t)(ord_base + i);
            e.va = target_base + frva;
            auto it = idx_to_name.find(i);
            if (it != idx_to_name.end()) {
                e.name = it->second;
                out.export_by_name[e.name] = e.va;
            }
            out.export_by_ordinal[e.ordinal] = e.va;
            out.exports.push_back(e);
        }
    }

    // Parse Imports (DataDir[1])
    if (dd[1].rva) {
        uint32_t off = dd[1].rva;
        while (off + 20 <= out.size_of_image) {
            uint32_t oft = rd32(out.image.data() + off + 0);
            uint32_t name_rva = rd32(out.image.data() + off + 12);
            uint32_t ft = rd32(out.image.data() + off + 16);
            if (name_rva == 0 && ft == 0) break;
            std::string dll = to_lower_str(read_cstr_img(out.image, name_rva));
            uint32_t lookup_rva = oft ? oft : ft;
            uint32_t idx = 0;
            while (lookup_rva + idx * 4 + 4 <= out.size_of_image) {
                uint32_t thunk = rd32(out.image.data() + lookup_rva + idx * 4);
                if (thunk == 0) break;
                ImportEntry imp;
                imp.iat_va = target_base + ft + idx * 4;
                imp.dll_name = dll;
                imp.is_delay = false;
                if (thunk & 0x80000000u) {
                    imp.is_ordinal = true;
                    imp.ordinal = (uint16_t)(thunk & 0xFFFFu);
                } else {
                    imp.is_ordinal = false;
                    imp.func_name = read_cstr_img(out.image, thunk + 2);
                }
                out.iat_va_to_import[imp.iat_va] = out.imports.size();
                out.imports.push_back(std::move(imp));
                idx++;
            }
            off += 20;
        }
    }

    // Parse Delay Imports (DataDir[13])
    if (dd[13].rva) {
        uint32_t off = dd[13].rva;
        while (off + 32 <= out.size_of_image) {
            uint32_t attrs = rd32(out.image.data() + off + 0);
            uint32_t name_rva = rd32(out.image.data() + off + 4);
            uint32_t iat_rva = rd32(out.image.data() + off + 12);
            uint32_t int_rva = rd32(out.image.data() + off + 16);
            if (name_rva == 0) break;
            if ((attrs & 1) == 0) {
                // Old-style VA (already relocated if reloc applied)
                name_rva -= target_base;
                iat_rva -= target_base;
                int_rva -= target_base;
            }
            std::string dll = to_lower_str(read_cstr_img(out.image, name_rva));
            uint32_t idx = 0;
            while (int_rva + idx * 4 + 4 <= out.size_of_image) {
                uint32_t thunk = rd32(out.image.data() + int_rva + idx * 4);
                if (thunk == 0) break;
                ImportEntry imp;
                imp.iat_va = target_base + iat_rva + idx * 4;
                imp.dll_name = dll;
                imp.is_delay = true;
                if (thunk & 0x80000000u) {
                    imp.is_ordinal = true;
                    imp.ordinal = (uint16_t)(thunk & 0xFFFFu);
                } else {
                    uint32_t nrva = ((attrs & 1) == 0) ? (thunk - target_base) : thunk;
                    imp.is_ordinal = false;
                    imp.func_name = read_cstr_img(out.image, nrva + 2);
                }
                out.iat_va_to_import[imp.iat_va] = out.imports.size();
                out.imports.push_back(std::move(imp));
                idx++;
            }
            off += 32;
        }
    }

    // Parse LoadConfig SafeSEH table (DataDir[10])
    if (dd[10].rva && dd[10].rva + 0x48 <= out.size_of_image) {
        uint32_t lc_sz = rd32(out.image.data() + dd[10].rva);
        if (lc_sz >= 0x48) {
            uint32_t seh_table_va = rd32(out.image.data() + dd[10].rva + 0x40);
            uint32_t seh_count = rd32(out.image.data() + dd[10].rva + 0x44);
            if (seh_table_va && out.is_in_image(seh_table_va)) {
                for (uint32_t i = 0; i < seh_count; i++) {
                    uint32_t hrva = out.read_u32(seh_table_va + i * 4);
                    uint32_t hva = target_base + hrva;
                    if (out.is_code_va(hva)) {
                        out.seh_handlers.push_back(hva);
                    }
                }
            }
        }
    }

    std::printf("[pe_loader] Loaded %-25s base=0x%08x img=0x%06x entry=0x%08x exports=%zu imports=%zu reloc_code=%zu seh=%zu\n",
                out.name.c_str(), out.target_base, out.size_of_image, out.entry_va,
                out.exports.size(), out.imports.size(), out.reloc_code_targets.size(), out.seh_handlers.size());
    return true;
}
