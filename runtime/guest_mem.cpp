#include "guest_mem.hpp"
#include "recomp_registry.h"
#include <sys/mman.h>
#include <sys/stat.h>
#include <dirent.h>
#include <unistd.h>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <mutex>
#include <unordered_map>
#include <vector>
#include <algorithm>
#include <cctype>

uint8_t* g_mem_base = nullptr;
std::string g_game_dir;
std::string g_save_dir;

// Thread-safe bump + free-list allocator for guest heap (0x20000000 .. 0x5FFFFFFF)
static std::mutex g_heap_mtx;
static constexpr uint32_t kHeapBase  = 0x20000000u;
static constexpr uint32_t kHeapLimit = 0x60000000u;
static uint32_t g_heap_committed_end = kHeapBase;
static uint32_t g_heap_cursor        = kHeapBase;

struct AllocBlock {
    uint32_t size;
    uint32_t cap;
    bool free;
};
static std::unordered_map<uint32_t, AllocBlock> g_allocs;
// O(1) power-of-2 size-class free buckets for blocks up to 64 KB + small large-block list
static constexpr int kMaxBucket = 16; // up to 2^16 = 65536 bytes
static std::vector<uint32_t> g_free_buckets[kMaxBucket + 1];
static std::vector<std::pair<uint32_t, uint32_t>> g_large_free; // (cap, va)

static int bucket_for_cap(uint32_t cap) {
    if (cap <= 16) return 4;
    if (cap > (1u << kMaxBucket)) return -1;
    int b = 32 - __builtin_clz(cap - 1u);
    return (b < 4) ? 4 : b;
}

static std::mutex g_stack_mtx;
static uint32_t g_next_stack_va = 0x60000000u;

static std::mutex g_static_mtx;
static uint32_t g_static_cursor = 0x7E000000u;
static uint32_t g_static_committed = 0x7E000000u;

static bool commit_region(uint32_t va, uint32_t size) {
    uint32_t page_start = va & ~0x3FFFu; // 16KB Apple Silicon pages
    uint32_t page_end = (va + size + 0x3FFFu) & ~0x3FFFu;
    if (mprotect(g_mem_base + page_start, page_end - page_start, PROT_READ | PROT_WRITE) != 0) {
        std::perror("[guest_mem] mprotect failed");
        return false;
    }
    return true;
}

bool guest_mem_init() {
    // Reserve 4 GB contiguous virtual space
    void* base = mmap(nullptr, 4ULL << 30, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
    if (base == MAP_FAILED) {
        std::perror("[guest_mem] mmap 4GB failed");
        return false;
    }
    g_mem_base = (uint8_t*)base;

    // Pre-commit initial 64MB heap + 4MB static COM/thunk region
    commit_region(kHeapBase, 64u << 20);
    g_heap_committed_end = kHeapBase + (64u << 20);

    commit_region(0x7E000000u, 4u << 20);
    g_static_committed = 0x7E000000u + (4u << 20);

    // Also commit synthetic thunk VA page 0x7F000000..0x7F100000 just in case guest reads thunk slots
    commit_region(0x7F000000u, 1u << 20);

    std::printf("[guest_mem] Reserved 4GB guest window at host %p\n", (void*)g_mem_base);
    return true;
}

uint32_t guest_alloc(uint32_t size, uint32_t align) {
    if (size == 0) size = 16;
    if (align < 16) align = 16;
    uint32_t aligned_sz = (size + 15u) & ~15u;
    int b = bucket_for_cap(aligned_sz);
    uint32_t cap = (b >= 0) ? (1u << b) : aligned_sz;

    std::lock_guard<std::mutex> lk(g_heap_mtx);

    if (b >= 0) {
        auto& vec = g_free_buckets[b];
        // Check from back (O(1) for standard 16-byte align, bounded scan for over-aligned)
        size_t limit = std::min<size_t>(vec.size(), 16);
        for (size_t k = 0; k < limit; k++) {
            size_t idx = vec.size() - 1 - k;
            uint32_t va = vec[idx];
            if ((va & (align - 1u)) == 0) {
                vec[idx] = vec.back();
                vec.pop_back();
                auto& blk = g_allocs[va];
                blk.size = size;
                blk.free = false;
                std::memset(g_mem_base + va, 0, aligned_sz);
                return va;
            }
        }
    } else {
        size_t limit = std::min<size_t>(g_large_free.size(), 64);
        for (size_t k = 0; k < limit; k++) {
            size_t idx = g_large_free.size() - 1 - k;
            uint32_t lcap = g_large_free[idx].first;
            uint32_t va   = g_large_free[idx].second;
            if (lcap >= aligned_sz && lcap <= aligned_sz * 2 + 4096 && (va & (align - 1u)) == 0) {
                g_large_free[idx] = g_large_free.back();
                g_large_free.pop_back();
                auto& blk = g_allocs[va];
                blk.size = size;
                blk.free = false;
                std::memset(g_mem_base + va, 0, aligned_sz);
                return va;
            }
        }
    }

    uint32_t va = (g_heap_cursor + align - 1u) & ~(align - 1u);
    uint32_t end = va + cap;
    if (end > kHeapLimit) {
        std::fprintf(stderr, "[guest_mem] OUT OF GUEST HEAP (req=%u)\n", size);
        return 0;
    }
    if (end > g_heap_committed_end) {
        uint32_t grow = std::max<uint32_t>(end - g_heap_committed_end, 32u << 20);
        if (g_heap_committed_end + grow > kHeapLimit) grow = kHeapLimit - g_heap_committed_end;
        if (!commit_region(g_heap_committed_end, grow)) return 0;
        g_heap_committed_end += grow;
    }
    g_heap_cursor = end;
    g_allocs[va] = {size, cap, false};
    std::memset(g_mem_base + va, 0, aligned_sz);
    return va;
}

uint32_t guest_realloc(uint32_t ptr, uint32_t new_size) {
    if (ptr == 0) return guest_alloc(new_size);
    if (new_size == 0) { guest_free(ptr); return 0; }
    uint32_t old_sz = 0;
    {
        std::lock_guard<std::mutex> lk(g_heap_mtx);
        auto it = g_allocs.find(ptr);
        if (it != g_allocs.end()) {
            if (new_size <= it->second.cap) {
                it->second.size = new_size;
                return ptr;
            }
            old_sz = it->second.size;
        }
    }
    uint32_t nptr = guest_alloc(new_size);
    if (!nptr) return 0;
    if (old_sz > 0) {
        std::memcpy(g_mem_base + nptr, g_mem_base + ptr, std::min(old_sz, new_size));
    }
    guest_free(ptr);
    return nptr;
}

void guest_free(uint32_t ptr) {
    if (ptr == 0) return;
    std::lock_guard<std::mutex> lk(g_heap_mtx);
    auto it = g_allocs.find(ptr);
    if (it == g_allocs.end() || it->second.free) return;
    it->second.free = true;
    uint32_t cap = it->second.cap;
    int b = bucket_for_cap(cap);
    if (b >= 0 && cap == (1u << b)) {
        g_free_buckets[b].push_back(ptr);
    } else {
        g_large_free.push_back({cap, ptr});
    }
}

uint32_t guest_alloc_size(uint32_t ptr) {
    std::lock_guard<std::mutex> lk(g_heap_mtx);
    auto it = g_allocs.find(ptr);
    return (it != g_allocs.end()) ? it->second.size : 0;
}

bool guest_alloc_thread_stack(uint32_t& out_stack_top, uint32_t& out_teb_va, uint32_t tid) {
    std::lock_guard<std::mutex> lk(g_stack_mtx);
    // 2 MB stack + 64 KB TEB + 64 KB guard
    uint32_t base = g_next_stack_va;
    uint32_t stack_sz = 2u << 20;
    uint32_t teb_va = base + stack_sz;
    g_next_stack_va += stack_sz + 0x20000u;

    if (!commit_region(base, stack_sz + 0x10000u)) return false;

    out_stack_top = base + stack_sz - 0x100u;
    out_teb_va = teb_va;

    // Initialize Windows TEB fields
    MEM32(teb_va + 0x00) = 0xFFFFFFFFu;   // SEH chain head
    MEM32(teb_va + 0x04) = out_stack_top; // StackBase
    MEM32(teb_va + 0x08) = base;          // StackLimit
    MEM32(teb_va + 0x18) = teb_va;        // Self pointer
    MEM32(teb_va + 0x20) = 0x1234u;       // PID
    MEM32(teb_va + 0x24) = tid;           // TID
    MEM32(teb_va + 0x30) = teb_va + 0x2000u; // PEB pointer
    return true;
}

uint32_t guest_alloc_static(uint32_t size, uint32_t align) {
    if (align < 16) align = 16;
    std::lock_guard<std::mutex> lk(g_static_mtx);
    uint32_t va = (g_static_cursor + align - 1u) & ~(align - 1u);
    uint32_t end = va + size;
    if (end > g_static_committed) {
        uint32_t grow = std::max<uint32_t>(end - g_static_committed, 1u << 20);
        commit_region(g_static_committed, grow);
        g_static_committed += grow;
    }
    g_static_cursor = end;
    std::memset(g_mem_base + va, 0, size);
    return va;
}

static uint16_t r16(const uint8_t* p) { uint16_t v; std::memcpy(&v, p, 2); return v; }
static uint32_t r32(const uint8_t* p) { uint32_t v; std::memcpy(&v, p, 4); return v; }
static void w32(uint8_t* p, uint32_t v) { std::memcpy(p, &v, 4); }

bool guest_load_all_modules(const std::string& game_dir) {
    g_game_dir = game_dir;
    const char* home = std::getenv("HOME");
    g_save_dir = std::string(home ? home : "/tmp") + "/Library/Application Support/SantaClausInTrouble";
    mkdir(g_save_dir.c_str(), 0755);

    for (uint32_t i = 0; i < g_recomp_module_count; i++) {
        const auto& m = g_recomp_modules[i];
        std::string full_path = game_dir + "/" + m.filename;
        FILE* f = std::fopen(full_path.c_str(), "rb");
        if (!f) {
            std::fprintf(stderr, "[guest_mem] Cannot open PE %s\n", full_path.c_str());
            return false;
        }
        std::fseek(f, 0, SEEK_END);
        size_t fsz = (size_t)std::ftell(f);
        std::fseek(f, 0, SEEK_SET);
        std::vector<uint8_t> raw(fsz);
        std::fread(raw.data(), 1, fsz, f);
        std::fclose(f);

        if (!commit_region(m.target_base, m.size_of_image)) return false;
        uint8_t* dst = g_mem_base + m.target_base;
        std::memset(dst, 0, m.size_of_image);

        uint32_t pe = r32(raw.data() + 0x3c);
        uint16_t nsec = r16(raw.data() + pe + 6);
        uint16_t optsz = r16(raw.data() + pe + 20);
        uint32_t opt_off = pe + 24;
        uint32_t hdr_sz = r32(raw.data() + opt_off + 60);
        std::memcpy(dst, raw.data(), std::min<size_t>(hdr_sz, std::min<size_t>(fsz, m.size_of_image)));

        uint32_t sec_off = opt_off + optsz;
        for (uint16_t s = 0; s < nsec; s++) {
            const uint8_t* sh = raw.data() + sec_off + s * 40;
            uint32_t vrva = r32(sh + 12);
            uint32_t rsz  = r32(sh + 16);
            uint32_t rptr = r32(sh + 20);
            if (rsz && rptr < fsz && vrva < m.size_of_image) {
                size_t csz = std::min<size_t>(rsz, std::min<size_t>(fsz - rptr, m.size_of_image - vrva));
                std::memcpy(dst + vrva, raw.data() + rptr, csz);
            }
        }
        w32(dst + opt_off + 28, m.target_base);

        // Apply base relocations
        uint32_t reloc_rva = r32(raw.data() + opt_off + 96 + 5 * 8);
        uint32_t reloc_sz  = r32(raw.data() + opt_off + 96 + 5 * 8 + 4);
        int32_t delta = (int32_t)(m.target_base - m.orig_image_base);
        if (delta != 0 && reloc_rva && reloc_sz) {
            uint32_t cur = reloc_rva, end = reloc_rva + reloc_sz;
            while (cur + 8 <= end && cur + 8 <= m.size_of_image) {
                uint32_t page = r32(dst + cur);
                uint32_t bsz  = r32(dst + cur + 4);
                if (bsz < 8) break;
                uint32_t cnt = (bsz - 8) / 2;
                for (uint32_t k = 0; k < cnt; k++) {
                    uint16_t e = r16(dst + cur + 8 + k * 2);
                    if ((e >> 12) == 3) {
                        uint32_t rva = page + (e & 0x0FFFu);
                        if (rva + 4 <= m.size_of_image) {
                            w32(dst + rva, (uint32_t)((int32_t)r32(dst + rva) + delta));
                        }
                    }
                }
                cur += bsz;
            }
        }
        std::printf("[guest_mem] Mapped %-25s at 0x%08x (size 0x%x)\n", m.filename, m.target_base, m.size_of_image);
    }

    // Apply all IAT patches
    for (uint32_t i = 0; i < g_recomp_iat_patch_count; i++) {
        MEM32(g_recomp_iat_patches[i].iat_va) = g_recomp_iat_patches[i].resolved_va;
    }
    std::printf("[guest_mem] Applied %u IAT patches\n", g_recomp_iat_patch_count);
    return true;
}

std::string guest_read_cstr(uint32_t va) {
    if (va == 0) return "";
    const char* p = (const char*)MEM_PTR(va);
    return std::string(p);
}

std::string guest_read_wstr_utf8(uint32_t va) {
    if (va == 0) return "";
    std::string out;
    const uint16_t* p = (const uint16_t*)MEM_PTR(va);
    while (*p) {
        uint16_t ch = *p++;
        if (ch < 0x80) out.push_back((char)ch);
        else if (ch < 0x800) {
            out.push_back((char)(0xC0 | (ch >> 6)));
            out.push_back((char)(0x80 | (ch & 0x3F)));
        } else {
            out.push_back((char)(0xE0 | (ch >> 12)));
            out.push_back((char)(0x80 | ((ch >> 6) & 0x3F)));
            out.push_back((char)(0x80 | (ch & 0x3F)));
        }
    }
    return out;
}

uint32_t guest_write_cstr(uint32_t dst_va, uint32_t max_chars, const std::string& s) {
    if (!dst_va || max_chars == 0) return 0;
    uint32_t n = std::min<uint32_t>((uint32_t)s.size(), max_chars - 1);
    std::memcpy(MEM_PTR(dst_va), s.data(), n);
    MEM8(dst_va + n) = 0;
    return n;
}

uint32_t guest_write_wstr(uint32_t dst_va, uint32_t max_chars, const std::string& s) {
    if (!dst_va || max_chars == 0) return 0;
    uint32_t n = std::min<uint32_t>((uint32_t)s.size(), max_chars - 1);
    for (uint32_t i = 0; i < n; i++) {
        MEM16(dst_va + i * 2) = (uint8_t)s[i];
    }
    MEM16(dst_va + n * 2) = 0;
    return n;
}

// Cached lowercase directory listings for read-only game asset directories
static std::mutex g_dir_cache_mtx;
static std::unordered_map<std::string, std::unordered_map<std::string, std::string>> g_dir_cache;

static bool lookup_dir_cached(const std::string& dir, const std::string& comp_low, std::string& out_exact) {
    std::lock_guard<std::mutex> lk(g_dir_cache_mtx);
    auto it = g_dir_cache.find(dir);
    if (it == g_dir_cache.end()) {
        std::unordered_map<std::string, std::string> entries;
        if (DIR* d = opendir(dir.c_str())) {
            while (struct dirent* ent = readdir(d)) {
                std::string ename = ent->d_name;
                std::string elow = ename;
                for (char& c : elow) c = (char)std::tolower((unsigned char)c);
                entries.emplace(std::move(elow), std::move(ename));
            }
            closedir(d);
        }
        it = g_dir_cache.emplace(dir, std::move(entries)).first;
    }
    auto eit = it->second.find(comp_low);
    if (eit != it->second.end()) {
        out_exact = eit->second;
        return true;
    }
    return false;
}

// Case-insensitive path resolution inside a directory
static std::string resolve_case_insensitive(const std::string& base, const std::string& rel) {
    bool use_cache = (!g_game_dir.empty() && base == g_game_dir);
    std::string cur = base;
    size_t pos = 0;
    while (pos < rel.size()) {
        while (pos < rel.size() && (rel[pos] == '/' || rel[pos] == '\\')) pos++;
        if (pos >= rel.size()) break;
        size_t next = rel.find_first_of("/\\", pos);
        std::string comp = (next == std::string::npos) ? rel.substr(pos) : rel.substr(pos, next - pos);
        pos = (next == std::string::npos) ? rel.size() : next + 1;
        if (comp == ".") continue;
        if (comp == "..") {
            size_t sl = cur.find_last_of('/');
            if (sl != std::string::npos && sl > 0) cur = cur.substr(0, sl);
            continue;
        }
        if (use_cache) {
            std::string comp_low = comp;
            for (char& c : comp_low) c = (char)std::tolower((unsigned char)c);
            std::string matched;
            if (lookup_dir_cached(cur, comp_low, matched)) {
                cur = cur + "/" + matched;
            } else {
                // Missing component in read-only game dir; return direct path immediately
                cur = cur + "/" + comp;
                if (pos < rel.size()) cur += "/" + rel.substr(pos);
                return cur;
            }
            continue;
        }
        std::string exact = cur + "/" + comp;
        struct stat st;
        if (stat(exact.c_str(), &st) == 0) {
            cur = exact;
            continue;
        }
        // Try case-insensitive match
        DIR* d = opendir(cur.c_str());
        bool found = false;
        if (d) {
            std::string comp_low = comp;
            for (char& c : comp_low) c = (char)std::tolower((unsigned char)c);
            while (struct dirent* ent = readdir(d)) {
                std::string ename = ent->d_name;
                std::string elow = ename;
                for (char& c : elow) c = (char)std::tolower((unsigned char)c);
                if (elow == comp_low) {
                    cur = cur + "/" + ename;
                    found = true;
                    break;
                }
            }
            closedir(d);
        }
        if (!found) {
            cur = exact;
        }
    }
    return cur;
}

std::string win_path_to_host(const std::string& win_path) {
    std::string p = win_path;
    for (char& c : p) if (c == '\\') c = '/';
    // Route writable runtime files (log.txt, useroptions.bin, savegame*.bin) into
    // ~/Library/Application Support/SantaClausInTrouble so signed .app bundles stay immutable
    // and saves survive app rebuilds.
    {
        std::string tail = p;
        if (tail.size() >= 2 && std::isalpha((unsigned char)tail[0]) && tail[1] == ':') {
            tail = tail.substr(2);
        }
        size_t slash = tail.rfind('/');
        std::string base = (slash == std::string::npos) ? tail : tail.substr(slash + 1);
        std::string low = base;
        for (char& c : low) c = (char)std::tolower((unsigned char)c);
        bool is_log  = (low == "log.txt");
        bool is_opts = (low == "useroptions.bin");
        bool is_save = (low.size() >= 12 && low.rfind("savegame", 0) == 0 &&
                        low.compare(low.size() - 4, 4, ".bin") == 0);
        if (is_log || is_opts || is_save) {
            std::string dst = g_save_dir + "/" + base;
            // One-time migration if user already has a save/options file in g_game_dir
            if (!is_log && !g_game_dir.empty()) {
                struct stat st_dst;
                if (stat(dst.c_str(), &st_dst) != 0) {
                    std::string src = resolve_case_insensitive(g_game_dir, base);
                    struct stat st_src;
                    if (stat(src.c_str(), &st_src) == 0 && S_ISREG(st_src.st_mode)) {
                        FILE* fi = std::fopen(src.c_str(), "rb");
                        FILE* fo = fi ? std::fopen(dst.c_str(), "wb") : nullptr;
                        if (fi && fo) {
                            char buf[4096];
                            size_t n;
                            while ((n = std::fread(buf, 1, sizeof(buf), fi)) > 0) {
                                std::fwrite(buf, 1, n, fo);
                            }
                        }
                        if (fo) std::fclose(fo);
                        if (fi) std::fclose(fi);
                    }
                }
            }
            return dst;
        }
    }
    // Strip any Windows drive prefix like "C:" or "D:" (handles "C:/game/...", "C:./...", "C:data.pak")
    if (p.size() >= 2 && std::isalpha((unsigned char)p[0]) && p[1] == ':') {
        std::string rest = p.substr(2);
        while (!rest.empty() && rest[0] == '/') rest.erase(rest.begin());
        if (rest == "save") return g_save_dir;
        if (rest.rfind("save/", 0) == 0) return resolve_case_insensitive(g_save_dir, rest.substr(5));
        if (rest == "game") return g_game_dir;
        if (rest.rfind("game/", 0) == 0) return resolve_case_insensitive(g_game_dir, rest.substr(5));
        return resolve_case_insensitive(g_game_dir, rest);
    }
    if (!p.empty() && p[0] == '/') {
        struct stat st;
        if (p.rfind("/Users/", 0) == 0 || p.rfind("/tmp/", 0) == 0 || stat(p.c_str(), &st) == 0) {
            return p;
        }
        return resolve_case_insensitive(g_game_dir, p.substr(1));
    }
    return resolve_case_insensitive(g_game_dir, p);
}
