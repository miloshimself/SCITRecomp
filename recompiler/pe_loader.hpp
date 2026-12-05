#pragma once
#include <cstdint>
#include <string>
#include <vector>
#include <unordered_map>
#include <unordered_set>

struct PeSection {
    std::string name;
    uint32_t virtual_size;
    uint32_t virtual_address; // RVA
    uint32_t raw_size;
    uint32_t raw_ptr;
    uint32_t characteristics;

    bool is_executable() const { return (characteristics & 0x20000000u) != 0; }
};

struct ImportEntry {
    uint32_t iat_va;
    std::string dll_name; // lowercased
    std::string func_name; // empty if by ordinal
    uint16_t ordinal = 0;
    bool is_ordinal = false;
    bool is_delay = false;
    // Resolved target VA (either another recompiled module's export VA, or a synthetic thunk VA)
    uint32_t resolved_va = 0;
};

struct ExportEntry {
    std::string name;
    uint16_t ordinal;
    uint32_t va;
};

struct LoadedModule {
    std::string name;       // e.g., "santaclausintrouble.exe" (lowercased)
    std::string file_path;
    uint32_t orig_image_base = 0;
    uint32_t target_base = 0;
    uint32_t size_of_image = 0;
    uint32_t entry_va = 0;  // 0 if no entry point
    bool is_dll = false;

    std::vector<uint8_t> image; // Full flat virtual image (size_of_image bytes), relocated to target_base
    std::vector<PeSection> sections;

    // Code ranges (target_base + rva, target_base + rva + size)
    std::vector<std::pair<uint32_t, uint32_t>> code_ranges;

    std::vector<ExportEntry> exports;
    std::unordered_map<std::string, uint32_t> export_by_name;
    std::unordered_map<uint16_t, uint32_t> export_by_ordinal;

    std::vector<ImportEntry> imports;
    std::unordered_map<uint32_t, size_t> iat_va_to_import; // iat_va -> index in imports

    // Relocations:
    // reloc_sites: VAs where a 32-bit relocated pointer is stored in the image
    std::unordered_set<uint32_t> reloc_sites;
    // reloc_code_targets: all relocated 32-bit values in data/rdata/text that point into code_ranges
    std::vector<uint32_t> reloc_code_targets;
    // SafeSEH handlers from LoadConfig
    std::vector<uint32_t> seh_handlers;

    bool is_in_image(uint32_t va) const {
        return va >= target_base && va < target_base + size_of_image;
    }

    bool is_code_va(uint32_t va) const {
        for (const auto& r : code_ranges) {
            if (va >= r.first && va < r.second) return true;
        }
        return false;
    }

    const uint8_t* ptr_at(uint32_t va) const {
        if (!is_in_image(va)) return nullptr;
        return image.data() + (va - target_base);
    }

    uint32_t read_u32(uint32_t va) const {
        if (!is_in_image(va) || va + 4 > target_base + size_of_image) return 0;
        uint32_t v;
        std::memcpy(&v, image.data() + (va - target_base), 4);
        return v;
    }

    void write_u32(uint32_t va, uint32_t val) {
        if (!is_in_image(va) || va + 4 > target_base + size_of_image) return;
        std::memcpy(image.data() + (va - target_base), &val, 4);
    }
};

bool load_pe_module(const std::string& path, uint32_t target_base, LoadedModule& out);
std::string to_lower_str(const std::string& s);
