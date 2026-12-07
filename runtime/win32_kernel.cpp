#include "thunk_bridge.hpp"
#include "guest_mem.hpp"
#include "ios_platform.hpp"
#include <pthread.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <sys/time.h>
#include <dirent.h>
#include <mach/mach_time.h>
#include <execinfo.h>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <cerrno>
#include <ctime>
#include <cctype>
#include <mutex>
#include <condition_variable>
#include <unordered_map>
#include <vector>
#include <atomic>
#include <algorithm>
#include <string>

extern bool g_scit_prof_frames;
extern std::atomic<uint64_t> g_scit_prof_sleep_ns;
extern std::atomic<uint64_t> g_scit_prof_wait_ns;
extern void d3d9_get_target_resolution(uint32_t& out_w, uint32_t& out_h);
extern uint32_t d3d9_get_config_refresh_hz();
extern bool d3d9_want_vsync(uint32_t present_interval);

static thread_local uint32_t g_last_error = 0;
static thread_local uint32_t g_current_tid = 1;
static std::atomic<uint32_t> g_next_tid{2};

// Handle table for files, events, threads, find handles, file mappings
enum HandleKind { HK_NONE, HK_FILE, HK_EVENT, HK_THREAD, HK_FIND, HK_MAPPING };

struct WinEvent {
    std::mutex mtx;
    std::condition_variable cv;
    bool manual_reset = false;
    bool signaled = false;
};

struct WinThread {
    pthread_t pt{};
    uint32_t tid = 0;
    uint32_t entry_va = 0;
    uint32_t param = 0;
    uint32_t exit_code = 0;
    std::mutex mtx;
    std::condition_variable cv;
    bool started = false;
    bool suspended = false;
    bool finished = false;
};

struct WinFind {
    std::string dir_path;
    std::string pattern;
    std::vector<std::string> entries;
    size_t idx = 0;
};

struct WinMmapFile {
    const uint8_t* ptr = nullptr;
    size_t size = 0;
    std::atomic<uint64_t> pos{0};
    std::vector<uint8_t> owned_buf;
};

struct WinHandle {
    HandleKind kind = HK_NONE;
    int fd = -1;
    std::string path;
    WinMmapFile* mmap_file = nullptr;
    WinEvent* ev = nullptr;
    WinThread* thr = nullptr;
    WinFind* find = nullptr;
    uint32_t map_size = 0;
};

static std::mutex g_handle_mtx;
static std::unordered_map<uint32_t, WinHandle> g_handles;
static uint32_t g_next_handle = 0x1000u;

static uint32_t alloc_handle(WinHandle h) {
    std::lock_guard<std::mutex> lk(g_handle_mtx);
    uint32_t id = g_next_handle;
    g_next_handle += 4u;
    g_handles[id] = std::move(h);
    return id;
}

static WinHandle* get_handle(uint32_t h) {
    auto it = g_handles.find(h);
    return (it != g_handles.end()) ? &it->second : nullptr;
}

// Critical Sections: lock-free inline slot table (embedded in guest CRITICAL_SECTION+16/+20)
// backed by a flat pool array so Enter/LeaveCriticalSection never touch a global mutex or hash map.
static constexpr uint32_t kCsMagic    = 0x53434954u; // "SCIT"
static constexpr uint32_t kMaxCsSlots = 8192u;
static std::mutex g_cs_map_mtx;
static std::unordered_map<uint32_t, std::pair<pthread_mutex_t*, uint32_t>> g_cs_map;
static std::atomic<pthread_mutex_t*> g_cs_pool[kMaxCsSlots];
static uint32_t g_cs_next_slot = 1u;
static std::vector<uint32_t> g_cs_free_slots;

static pthread_mutex_t* get_or_create_cs_slow(uint32_t cs_va, bool force_init) {
    std::lock_guard<std::mutex> lk(g_cs_map_mtx);
    auto it = g_cs_map.find(cs_va);
    if (it != g_cs_map.end()) {
        pthread_mutex_t* m = it->second.first;
        uint32_t slot = it->second.second;
        if (cs_va && slot > 0 && slot < kMaxCsSlots) {
            MEM32(cs_va + 16) = slot;
            __atomic_store_n((uint32_t*)MEM_PTR(cs_va + 20), kCsMagic, __ATOMIC_RELEASE);
        }
        return m;
    }
    (void)force_init;
    pthread_mutex_t* m = new pthread_mutex_t();
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(m, &attr);
    pthread_mutexattr_destroy(&attr);

    uint32_t slot = 0;
    if (!g_cs_free_slots.empty()) {
        slot = g_cs_free_slots.back();
        g_cs_free_slots.pop_back();
    } else if (g_cs_next_slot < kMaxCsSlots) {
        slot = g_cs_next_slot++;
    }
    if (slot > 0) {
        g_cs_pool[slot].store(m, std::memory_order_release);
    }
    g_cs_map[cs_va] = {m, slot};
    if (cs_va && slot > 0) {
        MEM32(cs_va + 16) = slot;
        __atomic_store_n((uint32_t*)MEM_PTR(cs_va + 20), kCsMagic, __ATOMIC_RELEASE);
    }
    return m;
}

static inline pthread_mutex_t* get_or_create_cs(uint32_t cs_va) {
    if (__builtin_expect(cs_va != 0, 1)) {
        uint32_t magic = __atomic_load_n((uint32_t*)MEM_PTR(cs_va + 20), __ATOMIC_ACQUIRE);
        if (__builtin_expect(magic == kCsMagic, 1)) {
            uint32_t slot = MEM32(cs_va + 16);
            if (__builtin_expect(slot > 0 && slot < kMaxCsSlots, 1)) {
                pthread_mutex_t* m = g_cs_pool[slot].load(std::memory_order_relaxed);
                if (__builtin_expect(m != nullptr, 1)) return m;
            }
        }
    }
    return get_or_create_cs_slow(cs_va, false);
}

// TLS slots
static std::mutex g_tls_mtx;
static bool g_tls_used[256] = {};
static thread_local uint32_t g_tls_vals[256] = {};

// --- Memory / Heap ---
static void k32_GetProcessHeap(CpuCtx* ctx) { ret_stdcall(ctx, 0, 0x00010000u); }
static void k32_HeapCreate(CpuCtx* ctx)     { ret_stdcall(ctx, 3, 0x00010000u); }
static void k32_HeapDestroy(CpuCtx* ctx)    { ret_stdcall(ctx, 1, 1); }
static void k32_HeapSetInformation(CpuCtx* ctx) { ret_stdcall(ctx, 4, 1); }

static void k32_HeapAlloc(CpuCtx* ctx) {
    uint32_t flags = stack_arg(ctx, 1);
    uint32_t bytes = stack_arg(ctx, 2);
    uint32_t ptr = guest_alloc(bytes, 16, (flags & 0x08u) != 0);
    ret_stdcall(ctx, 3, ptr);
}
static void k32_HeapReAlloc(CpuCtx* ctx) {
    uint32_t flags = stack_arg(ctx, 1);
    uint32_t ptr   = stack_arg(ctx, 2);
    uint32_t bytes = stack_arg(ctx, 3);
    ret_stdcall(ctx, 4, guest_realloc(ptr, bytes, (flags & 0x08u) != 0));
}
static void k32_HeapFree(CpuCtx* ctx) {
    guest_free(stack_arg(ctx, 2));
    ret_stdcall(ctx, 3, 1);
}
static void k32_HeapSize(CpuCtx* ctx) {
    ret_stdcall(ctx, 3, guest_alloc_size(stack_arg(ctx, 2)));
}
static void k32_LocalAlloc(CpuCtx* ctx) {
    uint32_t flags = stack_arg(ctx, 0);
    uint32_t bytes = stack_arg(ctx, 1);
    uint32_t ptr = guest_alloc(bytes, 16, (flags & 0x40u) != 0);
    ret_stdcall(ctx, 2, ptr);
}
static void k32_LocalFree(CpuCtx* ctx) {
    guest_free(stack_arg(ctx, 0));
    ret_stdcall(ctx, 1, 0);
}
static void k32_VirtualAlloc(CpuCtx* ctx) {
    uint32_t addr  = stack_arg(ctx, 0);
    uint32_t size  = stack_arg(ctx, 1);
    uint32_t fltype = stack_arg(ctx, 2);
    if (addr != 0 && !(fltype & 0x2000u)) {
        // MEM_COMMIT on existing reservation
        ret_stdcall(ctx, 4, addr);
        return;
    }
    uint32_t ptr = guest_alloc(size, 4096);
    ret_stdcall(ctx, 4, ptr);
}
static void k32_VirtualFree(CpuCtx* ctx) {
    uint32_t addr = stack_arg(ctx, 0);
    uint32_t type = stack_arg(ctx, 2);
    if (type & 0x8000u) guest_free(addr); // MEM_RELEASE
    ret_stdcall(ctx, 3, 1);
}
static void k32_VirtualQuery(CpuCtx* ctx) {
    uint32_t addr = stack_arg(ctx, 0);
    uint32_t buf  = stack_arg(ctx, 1);
    uint32_t len  = stack_arg(ctx, 2);
    if (buf && len >= 28) {
        MEM32(buf + 0)  = addr & ~0xFFFu; // BaseAddress
        MEM32(buf + 4)  = addr & ~0xFFFFu; // AllocationBase
        MEM32(buf + 8)  = 0x04u; // PAGE_READWRITE
        MEM32(buf + 12) = 0x100000u; // RegionSize
        MEM32(buf + 16) = 0x1000u; // MEM_COMMIT
        MEM32(buf + 20) = 0x04u; // PAGE_READWRITE
        MEM32(buf + 24) = 0x20000u; // MEM_PRIVATE
        ret_stdcall(ctx, 3, 28);
    } else {
        ret_stdcall(ctx, 3, 0);
    }
}

// --- Error / Pointer Encoding ---
static void k32_GetLastError(CpuCtx* ctx) { ret_stdcall(ctx, 0, g_last_error); }
static void k32_SetLastError(CpuCtx* ctx) { g_last_error = stack_arg(ctx, 0); ret_stdcall(ctx, 1, 0); }
static void k32_EncodePointer(CpuCtx* ctx) { ret_stdcall(ctx, 1, stack_arg(ctx, 0) ^ 0x5A3C9E17u); }
static void k32_DecodePointer(CpuCtx* ctx) { ret_stdcall(ctx, 1, stack_arg(ctx, 0) ^ 0x5A3C9E17u); }

// --- Process / Modules / CommandLine / Env ---
static uint32_t g_cmdline_va = 0;
static uint32_t g_envw_va = 0;

static void k32_GetCommandLineA(CpuCtx* ctx) {
    if (!g_cmdline_va) {
        g_cmdline_va = guest_alloc_static(256);
        guest_write_cstr(g_cmdline_va, 256, "\"C:\\game\\SantaClausInTrouble.exe\"");
    }
    ret_stdcall(ctx, 0, g_cmdline_va);
}
static void k32_GetEnvironmentStringsW(CpuCtx* ctx) {
    if (!g_envw_va) {
        g_envw_va = guest_alloc_static(64);
        // Empty double-null terminated WSTR
        MEM32(g_envw_va) = 0;
    }
    ret_stdcall(ctx, 0, g_envw_va);
}
static void k32_FreeEnvironmentStringsW(CpuCtx* ctx) { ret_stdcall(ctx, 1, 1); }
static void k32_SetEnvironmentVariableA(CpuCtx* ctx) { ret_stdcall(ctx, 2, 1); }

static void k32_GetStartupInfoW(CpuCtx* ctx) {
    uint32_t p = stack_arg(ctx, 0);
    if (p) {
        std::memset(MEM_PTR(p), 0, 68);
        MEM32(p) = 68;
    }
    ret_stdcall(ctx, 1, 0);
}
static void k32_GetCurrentProcess(CpuCtx* ctx)   { ret_stdcall(ctx, 0, 0xFFFFFFFFu); }
static void k32_GetCurrentProcessId(CpuCtx* ctx) { ret_stdcall(ctx, 0, 0x1234u); }
static void k32_GetCurrentThread(CpuCtx* ctx)    { ret_stdcall(ctx, 0, 0xFFFFFFFEu); }
static void k32_GetCurrentThreadId(CpuCtx* ctx)  { ret_stdcall(ctx, 0, g_current_tid); }
static void k32_IsDebuggerPresent(CpuCtx* ctx)   { ret_stdcall(ctx, 0, 0); }
static void k32_IsProcessorFeaturePresent(CpuCtx* ctx) {
    uint32_t feat = stack_arg(ctx, 0);
    // PF_XMMI_INSTRUCTIONS_AVAILABLE (6), PF_XMMI64_INSTRUCTIONS_AVAILABLE (10), PF_COMPARE_EXCHANGE_DOUBLE (2), PF_RDTSC_INSTRUCTION_AVAILABLE (8)
    uint32_t ok = (feat == 2 || feat == 6 || feat == 8 || feat == 10 || feat == 13) ? 1u : 0u;
    ret_stdcall(ctx, 1, ok);
}
static void k32_GetVersionExA(CpuCtx* ctx) {
    uint32_t p = stack_arg(ctx, 0);
    if (p) {
        MEM32(p + 4)  = 6; // Major (Windows 7)
        MEM32(p + 8)  = 1; // Minor
        MEM32(p + 12) = 7601; // Build
        MEM32(p + 16) = 2; // VER_PLATFORM_WIN32_NT
        MEM8(p + 20)  = 0;
    }
    ret_stdcall(ctx, 1, 1);
}
static void k32_GetModuleHandleA(CpuCtx* ctx) {
    uint32_t n = stack_arg(ctx, 0);
    std::string s = n ? guest_read_cstr(n) : "";
    ret_stdcall(ctx, 1, runtime_get_module_handle(n ? s.c_str() : nullptr));
}
static void k32_GetModuleHandleW(CpuCtx* ctx) {
    uint32_t n = stack_arg(ctx, 0);
    std::string s = n ? guest_read_wstr_utf8(n) : "";
    ret_stdcall(ctx, 1, runtime_get_module_handle(n ? s.c_str() : nullptr));
}
static void k32_LoadLibraryA(CpuCtx* ctx) {
    std::string s = guest_read_cstr(stack_arg(ctx, 0));
    uint32_t h = runtime_get_module_handle(s.c_str());
    if (!h) g_last_error = 126;
    ret_stdcall(ctx, 1, h);
}
static void k32_LoadLibraryW(CpuCtx* ctx) {
    std::string s = guest_read_wstr_utf8(stack_arg(ctx, 0));
    uint32_t h = runtime_get_module_handle(s.c_str());
    if (!h) g_last_error = 126;
    ret_stdcall(ctx, 1, h);
}
static void k32_FreeLibrary(CpuCtx* ctx) { ret_stdcall(ctx, 1, 1); }
static void k32_GetProcAddress(CpuCtx* ctx) {
    uint32_t hmod = stack_arg(ctx, 0);
    uint32_t proc = stack_arg(ctx, 1);
    uint32_t res = 0;
    if (proc < 0x10000u) {
        res = runtime_get_proc_address(hmod, nullptr, (uint16_t)proc, true);
    } else {
        std::string nm = guest_read_cstr(proc);
        res = runtime_get_proc_address(hmod, nm.c_str(), 0, false);
    }
    ret_stdcall(ctx, 2, res);
}
static void k32_GetModuleFileNameA(CpuCtx* ctx) {
    uint32_t buf = stack_arg(ctx, 1);
    uint32_t sz  = stack_arg(ctx, 2);
    uint32_t n = guest_write_cstr(buf, sz, "C:\\game\\SantaClausInTrouble.exe");
    ret_stdcall(ctx, 3, n);
}
static void k32_GetModuleFileNameW(CpuCtx* ctx) {
    uint32_t buf = stack_arg(ctx, 1);
    uint32_t sz  = stack_arg(ctx, 2);
    uint32_t n = guest_write_wstr(buf, sz, "C:\\game\\SantaClausInTrouble.exe");
    ret_stdcall(ctx, 3, n);
}
static void k32_GetCurrentDirectoryA(CpuCtx* ctx) {
    uint32_t len = stack_arg(ctx, 0);
    uint32_t buf = stack_arg(ctx, 1);
    std::string d = "C:\\game";
    if (buf && len > d.size()) { guest_write_cstr(buf, len, d); ret_stdcall(ctx, 2, (uint32_t)d.size()); }
    else ret_stdcall(ctx, 2, (uint32_t)d.size() + 1);
}
static void k32_GetCurrentDirectoryW(CpuCtx* ctx) {
    uint32_t len = stack_arg(ctx, 0);
    uint32_t buf = stack_arg(ctx, 1);
    std::string d = "C:\\game";
    if (buf && len > d.size()) { guest_write_wstr(buf, len, d); ret_stdcall(ctx, 2, (uint32_t)d.size()); }
    else ret_stdcall(ctx, 2, (uint32_t)d.size() + 1);
}
static void k32_SetCurrentDirectoryA(CpuCtx* ctx) { ret_stdcall(ctx, 1, 1); }
static void k32_GetFullPathNameA(CpuCtx* ctx) {
    std::string fn = guest_read_cstr(stack_arg(ctx, 0));
    uint32_t blen = stack_arg(ctx, 1);
    uint32_t buf  = stack_arg(ctx, 2);
    uint32_t fpart = stack_arg(ctx, 3);
    std::string full = fn;
    if (full.size() < 2 || full[1] != ':') full = "C:\\game\\" + full;
    uint32_t n = guest_write_cstr(buf, blen, full);
    if (fpart) {
        size_t sl = full.find_last_of("\\/");
        MEM32(fpart) = buf + (uint32_t)(sl == std::string::npos ? 0 : sl + 1);
    }
    ret_stdcall(ctx, 4, n);
}
static void k32_GetDriveTypeW(CpuCtx* ctx) { ret_stdcall(ctx, 1, 3); } // DRIVE_FIXED
static void k32_GetDiskFreeSpaceA(CpuCtx* ctx) {
    uint32_t spc = stack_arg(ctx, 1), bps = stack_arg(ctx, 2), fc = stack_arg(ctx, 3), tc = stack_arg(ctx, 4);
    if (spc) MEM32(spc) = 8;
    if (bps) MEM32(bps) = 512;
    if (fc)  MEM32(fc)  = 1000000;
    if (tc)  MEM32(tc)  = 2000000;
    ret_stdcall(ctx, 5, 1);
}
extern void d3d9_flush_shader_cache();

static void k32_ExitProcess(CpuCtx* ctx) {
    uint32_t code = stack_arg(ctx, 0);
    d3d9_flush_shader_cache();
    std::printf("[kernel32] ExitProcess(%u)\n", code);
    std::fflush(stdout);
    std::fflush(stderr);
    _exit((int)code);
}
static void k32_TerminateProcess(CpuCtx* ctx) {
    uint32_t code = stack_arg(ctx, 1);
    std::printf("[kernel32] TerminateProcess(0x%08X)\n", code);
    void* frames[20];
    int n = backtrace(frames, 20);
    backtrace_symbols_fd(frames, n, 2);
    std::exit((int)code);
}
static void k32_FatalAppExitA(CpuCtx* ctx) {
    std::string msg = guest_read_cstr(stack_arg(ctx, 1));
    std::fprintf(stderr, "[FATAL APP EXIT] %s\n", msg.c_str());
    std::exit(1);
}
static void k32_OutputDebugStringA(CpuCtx* ctx) {
    std::string s = guest_read_cstr(stack_arg(ctx, 0));
    std::fprintf(stderr, "[OutputDebugString] %s", s.c_str());
    if (!s.empty() && s.back() != '\n') std::fputc('\n', stderr);
    ret_stdcall(ctx, 1, 0);
}
static void k32_DebugBreak(CpuCtx* ctx) {
    std::fprintf(stderr, "[kernel32] DebugBreak() ignored\n");
    ret_stdcall(ctx, 0, 0);
}
static void k32_SetUnhandledExceptionFilter(CpuCtx* ctx) { ret_stdcall(ctx, 1, 0); }
static void k32_UnhandledExceptionFilter(CpuCtx* ctx)    { ret_stdcall(ctx, 1, 0); }
static void k32_SetConsoleCtrlHandler(CpuCtx* ctx)       { ret_stdcall(ctx, 2, 1); }
static void k32_RaiseException(CpuCtx* ctx) {
    uint32_t code = stack_arg(ctx, 0);
    std::fprintf(stderr, "[kernel32] RaiseException(code=0x%08X)\n", code);
    ret_stdcall(ctx, 4, 0);
}
static void k32_RtlUnwind(CpuCtx* ctx) { ret_stdcall(ctx, 4, 0); }

// --- File I/O ---
static uint32_t open_file_common(const std::string& wpath, uint32_t access, uint32_t disp) {
    std::string hpath = win_path_to_host(wpath);
    int flags = 0;
    bool wr = (access & 0x40000000u) != 0; // GENERIC_WRITE
    bool rd = (access & 0x80000000u) != 0; // GENERIC_READ
    if (rd && wr) flags = O_RDWR;
    else if (wr)  flags = O_WRONLY;
    else          flags = O_RDONLY;

    switch (disp) {
        case 1: flags |= O_CREAT | O_EXCL; break;  // CREATE_NEW
        case 2: flags |= O_CREAT | O_TRUNC; break; // CREATE_ALWAYS
        case 3: break;                             // OPEN_EXISTING
        case 4: flags |= O_CREAT; break;           // OPEN_ALWAYS
        case 5: flags |= O_TRUNC; break;           // TRUNCATE_EXISTING
    }

    int fd = open(hpath.c_str(), flags, 0644);
    if (fd < 0) {
        g_last_error = (errno == ENOENT) ? 2u : (errno == EACCES) ? 5u : 3u;
        return 0xFFFFFFFFu; // INVALID_HANDLE_VALUE
    }
    WinHandle wh;
    wh.kind = HK_FILE;
    wh.fd = fd;
    wh.path = hpath;
    // Memory-map read-only regular files (such as .pak archives) so SetFilePointer + ReadFile
    // run with zero kernel syscalls (pure atomic offset + memcpy from OS page cache).
    if ((flags & O_ACCMODE) == O_RDONLY && !(flags & (O_CREAT | O_TRUNC))) {
        struct stat st;
        if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0 && st.st_size <= (1024LL << 20)) {
            // Dynamically patch config.txt refresh_rate / wait_vsynch in memory to match the Mac display
            // (or SCIT_MAX_FPS / SCIT_VSYNC) without modifying the original read-only game files.
            std::string lower_path = hpath;
            for (char& c : lower_path) c = (char)std::tolower((unsigned char)c);
            bool is_cfg = (lower_path.size() >= 10 &&
                           lower_path.compare(lower_path.size() - 10, 10, "config.txt") == 0 &&
                           (lower_path.size() == 10 || lower_path[lower_path.size() - 11] == '/'));
            if (is_cfg && st.st_size < 65536) {
                uint32_t target_w = 1920, target_h = 1080;
                d3d9_get_target_resolution(target_w, target_h);
                uint32_t target_hz = d3d9_get_config_refresh_hz();
                bool want_vsync = d3d9_want_vsync(1u);
                if (target_w != 1920u || target_h != 1080u || target_hz != 60u || !want_vsync) {
                    std::string txt((size_t)st.st_size, '\0');
                    ssize_t r = pread(fd, txt.data(), txt.size(), 0);
                    if (r > 0) {
                        txt.resize((size_t)r);
                        auto replace_token = [&](const std::string& key, const std::string& val) {
                            size_t pos = txt.find(key);
                            if (pos != std::string::npos) {
                                size_t eol = txt.find_first_of("\r\n", pos);
                                if (eol == std::string::npos) eol = txt.size();
                                txt.replace(pos, eol - pos, key + val);
                            }
                        };
                        replace_token("resolution ", std::to_string(target_w) + " " + std::to_string(target_h));
                        replace_token("refresh_rate ", std::to_string(target_hz));
                        if (!want_vsync) replace_token("wait_vsynch ", "false");
                        WinMmapFile* mf = new WinMmapFile();
                        mf->owned_buf.assign(txt.begin(), txt.end());
                        mf->ptr = mf->owned_buf.data();
                        mf->size = mf->owned_buf.size();
                        mf->pos.store(0, std::memory_order_relaxed);
                        wh.mmap_file = mf;
                        std::printf("[kernel32] config.txt override: resolution=%ux%u refresh_rate=%u wait_vsynch=%s\n",
                                    target_w, target_h, target_hz, want_vsync ? "true" : "false");
                    }
                }
            }
            if (!wh.mmap_file) {
                void* p = mmap(nullptr, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
                if (p != MAP_FAILED) {
                    WinMmapFile* mf = new WinMmapFile();
                    mf->ptr = (const uint8_t*)p;
                    mf->size = (size_t)st.st_size;
                    mf->pos.store(0, std::memory_order_relaxed);
                    wh.mmap_file = mf;
                }
            }
        }
    }
    g_last_error = 0;
    return alloc_handle(std::move(wh));
}

static void k32_CreateFileA(CpuCtx* ctx) {
    std::string p = guest_read_cstr(stack_arg(ctx, 0));
    uint32_t access = stack_arg(ctx, 1);
    uint32_t disp   = stack_arg(ctx, 4);
    uint32_t h = open_file_common(p, access, disp);
    ret_stdcall(ctx, 7, h);
}
static void k32_CreateFileW(CpuCtx* ctx) {
    std::string p = guest_read_wstr_utf8(stack_arg(ctx, 0));
    uint32_t access = stack_arg(ctx, 1);
    uint32_t disp   = stack_arg(ctx, 4);
    uint32_t h = open_file_common(p, access, disp);
    ret_stdcall(ctx, 7, h);
}
static void k32_ReadFile(CpuCtx* ctx) {
    uint32_t h      = stack_arg(ctx, 0);
    uint32_t buf    = stack_arg(ctx, 1);
    uint32_t to_rd  = stack_arg(ctx, 2);
    uint32_t rd_ptr = stack_arg(ctx, 3);
    uint32_t ov_ptr = stack_arg(ctx, 4);
    int fd = -1;
    WinMmapFile* mf = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_handle_mtx);
        WinHandle* wh = get_handle(h);
        if (wh && wh->kind == HK_FILE) { fd = wh->fd; mf = wh->mmap_file; }
    }
    if (fd < 0) { g_last_error = 6; ret_stdcall(ctx, 5, 0); return; }
    if (mf) {
        size_t n = 0;
        if (ov_ptr) {
            uint64_t off = ((uint64_t)MEM32(ov_ptr + 12) << 32) | MEM32(ov_ptr + 8);
            size_t avail = (off < mf->size) ? (mf->size - (size_t)off) : 0u;
            n = std::min<size_t>(to_rd, avail);
            if (n) std::memcpy(MEM_PTR(buf), mf->ptr + off, n);
            MEM32(ov_ptr + 0) = 0;
            MEM32(ov_ptr + 4) = (uint32_t)n;
        } else {
            uint64_t pos = mf->pos.load(std::memory_order_relaxed);
            size_t avail = (pos < mf->size) ? (mf->size - (size_t)pos) : 0u;
            n = std::min<size_t>(to_rd, avail);
            if (n) std::memcpy(MEM_PTR(buf), mf->ptr + pos, n);
            mf->pos.store(pos + n, std::memory_order_relaxed);
        }
        if (rd_ptr) MEM32(rd_ptr) = (uint32_t)n;
        g_last_error = 0;
        ret_stdcall(ctx, 5, 1);
        return;
    }
    ssize_t n;
    if (ov_ptr) {
        off_t off = (off_t)(((uint64_t)MEM32(ov_ptr + 12) << 32) | MEM32(ov_ptr + 8));
        n = pread(fd, MEM_PTR(buf), to_rd, off);
        if (n >= 0) {
            MEM32(ov_ptr + 0) = 0; // Internal
            MEM32(ov_ptr + 4) = (uint32_t)n; // InternalHigh (bytes transferred)
        }
    } else {
        n = read(fd, MEM_PTR(buf), to_rd);
    }
    if (n < 0) { g_last_error = 5; ret_stdcall(ctx, 5, 0); return; }
    if (rd_ptr) MEM32(rd_ptr) = (uint32_t)n;
    g_last_error = 0;
    ret_stdcall(ctx, 5, 1);
}
static void k32_WriteFile(CpuCtx* ctx) {
    uint32_t h      = stack_arg(ctx, 0);
    uint32_t buf    = stack_arg(ctx, 1);
    uint32_t to_wr  = stack_arg(ctx, 2);
    uint32_t wr_ptr = stack_arg(ctx, 3);
    if (h == 0xFFFFFFF5u || h == 0xFFFFFFF4u || h == 1 || h == 2) {
        // stdout / stderr
        std::fwrite(MEM_PTR(buf), 1, to_wr, (h == 0xFFFFFFF4u || h == 2) ? stderr : stdout);
        if (wr_ptr) MEM32(wr_ptr) = to_wr;
        ret_stdcall(ctx, 5, 1);
        return;
    }
    int fd = -1;
    {
        std::lock_guard<std::mutex> lk(g_handle_mtx);
        WinHandle* wh = get_handle(h);
        if (wh && wh->kind == HK_FILE) fd = wh->fd;
    }
    if (fd < 0) { g_last_error = 6; ret_stdcall(ctx, 5, 0); return; }
    ssize_t n = write(fd, MEM_PTR(buf), to_wr);
    if (n < 0) { g_last_error = 5; ret_stdcall(ctx, 5, 0); return; }
    if (wr_ptr) MEM32(wr_ptr) = (uint32_t)n;
    ret_stdcall(ctx, 5, 1);
}
static void k32_SetFilePointer(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    int32_t  lo = (int32_t)stack_arg(ctx, 1);
    uint32_t hi_ptr = stack_arg(ctx, 2);
    uint32_t method = stack_arg(ctx, 3);
    int fd = -1;
    WinMmapFile* mf = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_handle_mtx);
        WinHandle* wh = get_handle(h);
        if (wh && wh->kind == HK_FILE) { fd = wh->fd; mf = wh->mmap_file; }
    }
    if (fd < 0) { g_last_error = 6; ret_stdcall(ctx, 4, 0xFFFFFFFFu); return; }
    int64_t dist = lo;
    if (hi_ptr) {
        int32_t hi = (int32_t)MEM32(hi_ptr);
        dist = ((int64_t)hi << 32) | (uint32_t)lo;
    }
    if (mf) {
        int64_t base = (method == 1) ? (int64_t)mf->pos.load(std::memory_order_relaxed)
                     : (method == 2) ? (int64_t)mf->size : 0;
        int64_t pos = base + dist;
        if (pos < 0) { g_last_error = 87; ret_stdcall(ctx, 4, 0xFFFFFFFFu); return; }
        mf->pos.store((uint64_t)pos, std::memory_order_relaxed);
        if (hi_ptr) MEM32(hi_ptr) = (uint32_t)((uint64_t)pos >> 32);
        g_last_error = 0;
        ret_stdcall(ctx, 4, (uint32_t)pos);
        return;
    }
    int whence = (method == 1) ? SEEK_CUR : (method == 2) ? SEEK_END : SEEK_SET;
    off_t pos = lseek(fd, (off_t)dist, whence);
    if (pos < 0) { g_last_error = 87; ret_stdcall(ctx, 4, 0xFFFFFFFFu); return; }
    if (hi_ptr) MEM32(hi_ptr) = (uint32_t)((uint64_t)pos >> 32);
    g_last_error = 0;
    ret_stdcall(ctx, 4, (uint32_t)pos);
}
static void k32_GetFileSize(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    uint32_t hi_ptr = stack_arg(ctx, 1);
    int fd = -1;
    WinMmapFile* mf = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_handle_mtx);
        WinHandle* wh = get_handle(h);
        if (wh && wh->kind == HK_FILE) { fd = wh->fd; mf = wh->mmap_file; }
    }
    if (fd < 0) { g_last_error = 6; ret_stdcall(ctx, 2, 0xFFFFFFFFu); return; }
    if (mf) {
        if (hi_ptr) MEM32(hi_ptr) = (uint32_t)((uint64_t)mf->size >> 32);
        ret_stdcall(ctx, 2, (uint32_t)mf->size);
        return;
    }
    struct stat st;
    if (fstat(fd, &st) != 0) { g_last_error = 6; ret_stdcall(ctx, 2, 0xFFFFFFFFu); return; }
    if (hi_ptr) MEM32(hi_ptr) = (uint32_t)((uint64_t)st.st_size >> 32);
    ret_stdcall(ctx, 2, (uint32_t)st.st_size);
}
static void k32_SetEndOfFile(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    int fd = -1;
    {
        std::lock_guard<std::mutex> lk(g_handle_mtx);
        WinHandle* wh = get_handle(h);
        if (wh && wh->kind == HK_FILE) fd = wh->fd;
    }
    if (fd < 0) { ret_stdcall(ctx, 1, 0); return; }
    off_t pos = lseek(fd, 0, SEEK_CUR);
    ret_stdcall(ctx, 1, (pos >= 0 && ftruncate(fd, pos) == 0) ? 1u : 0u);
}
static void k32_FlushFileBuffers(CpuCtx* ctx) { ret_stdcall(ctx, 1, 1); }
static void k32_CancelIo(CpuCtx* ctx) { ret_stdcall(ctx, 1, 1); }
static void k32_GetOverlappedResult(CpuCtx* ctx) {
    uint32_t ov = stack_arg(ctx, 1);
    uint32_t xfer = stack_arg(ctx, 2);
    if (xfer && ov) MEM32(xfer) = MEM32(ov + 4);
    ret_stdcall(ctx, 4, 1);
}
static void k32_GetFileType(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    if (h == 0xFFFFFFF5u || h == 0xFFFFFFF4u || h == 0xFFFFFFF6u) { ret_stdcall(ctx, 1, 2); return; } // FILE_TYPE_CHAR
    ret_stdcall(ctx, 1, 1); // FILE_TYPE_DISK
}
static void k32_GetFileAttributesA(CpuCtx* ctx) {
    bool is_dir = false; uint64_t sz = 0;
    if (!win_path_stat_cached(guest_read_cstr(stack_arg(ctx, 0)), is_dir, sz)) {
        g_last_error = 2; ret_stdcall(ctx, 1, 0xFFFFFFFFu); return;
    }
    ret_stdcall(ctx, 1, is_dir ? 0x10u : 0x80u);
}
static void k32_GetFileAttributesW(CpuCtx* ctx) {
    bool is_dir = false; uint64_t sz = 0;
    if (!win_path_stat_cached(guest_read_wstr_utf8(stack_arg(ctx, 0)), is_dir, sz)) {
        g_last_error = 2; ret_stdcall(ctx, 1, 0xFFFFFFFFu); return;
    }
    ret_stdcall(ctx, 1, is_dir ? 0x10u : 0x80u);
}
static void k32_GetFileAttributesExA(CpuCtx* ctx) {
    uint32_t out = stack_arg(ctx, 2);
    bool is_dir = false; uint64_t sz = 0;
    if (!out || !win_path_stat_cached(guest_read_cstr(stack_arg(ctx, 0)), is_dir, sz)) {
        g_last_error = 2; ret_stdcall(ctx, 3, 0); return;
    }
    std::memset(MEM_PTR(out), 0, 36);
    MEM32(out + 0)  = is_dir ? 0x10u : 0x80u;
    MEM32(out + 28) = (uint32_t)(sz >> 32);
    MEM32(out + 32) = (uint32_t)sz;
    ret_stdcall(ctx, 3, 1);
}
static void k32_CreateDirectoryA(CpuCtx* ctx) {
    std::string hp = win_path_to_host(guest_read_cstr(stack_arg(ctx, 0)));
    int r = mkdir(hp.c_str(), 0755);
    if (r != 0 && errno == EEXIST) { g_last_error = 183; ret_stdcall(ctx, 2, 0); return; }
    ret_stdcall(ctx, 2, r == 0 ? 1u : 0u);
}
static void k32_DeleteFileA(CpuCtx* ctx) {
    std::string hp = win_path_to_host(guest_read_cstr(stack_arg(ctx, 0)));
    ret_stdcall(ctx, 1, unlink(hp.c_str()) == 0 ? 1u : 0u);
}

// Wildcard matching for FindFirstFile
static bool wildcard_match(const char* pat, const char* str) {
    while (*pat) {
        if (*pat == '*') {
            pat++;
            if (!*pat) return true;
            while (*str) { if (wildcard_match(pat, str)) return true; str++; }
            return false;
        } else if (*pat == '?' || std::tolower((unsigned char)*pat) == std::tolower((unsigned char)*str)) {
            if (!*str) return false;
            pat++; str++;
        } else return false;
    }
    return *str == 0;
}

static void fill_find_data_a(uint32_t va, const std::string& dir, const std::string& name) {
    std::memset(MEM_PTR(va), 0, 320);
    struct stat st;
    if (stat((dir + "/" + name).c_str(), &st) == 0) {
        MEM32(va + 0)  = S_ISDIR(st.st_mode) ? 0x10u : 0x80u;
        MEM32(va + 28) = (uint32_t)((uint64_t)st.st_size >> 32);
        MEM32(va + 32) = (uint32_t)st.st_size;
    }
    guest_write_cstr(va + 44, 260, name);
}
static void fill_find_data_w(uint32_t va, const std::string& dir, const std::string& name) {
    std::memset(MEM_PTR(va), 0, 592);
    struct stat st;
    if (stat((dir + "/" + name).c_str(), &st) == 0) {
        MEM32(va + 0)  = S_ISDIR(st.st_mode) ? 0x10u : 0x80u;
        MEM32(va + 28) = (uint32_t)((uint64_t)st.st_size >> 32);
        MEM32(va + 32) = (uint32_t)st.st_size;
    }
    guest_write_wstr(va + 44, 260, name);
}

static uint32_t find_first_common(const std::string& wpat, uint32_t out_va, bool wide) {
    std::string p = wpat;
    for (char& c : p) if (c == '\\') c = '/';
    size_t sl = p.find_last_of('/');
    std::string dir_win = (sl == std::string::npos) ? "." : p.substr(0, sl);
    std::string pat     = (sl == std::string::npos) ? p : p.substr(sl + 1);
    std::string hdir    = win_path_to_host(dir_win);

    DIR* d = opendir(hdir.c_str());
    if (!d) { g_last_error = 2; return 0xFFFFFFFFu; }
    WinFind* wf = new WinFind();
    wf->dir_path = hdir;
    wf->pattern = pat;
    while (struct dirent* ent = readdir(d)) {
        if (wildcard_match(pat.c_str(), ent->d_name)) wf->entries.push_back(ent->d_name);
    }
    closedir(d);
    if (wf->entries.empty()) { delete wf; g_last_error = 2; return 0xFFFFFFFFu; }

    if (wide) fill_find_data_w(out_va, wf->dir_path, wf->entries[0]);
    else      fill_find_data_a(out_va, wf->dir_path, wf->entries[0]);
    wf->idx = 1;

    WinHandle wh;
    wh.kind = HK_FIND;
    wh.find = wf;
    return alloc_handle(std::move(wh));
}

static void k32_FindFirstFileExA(CpuCtx* ctx) {
    std::string p = guest_read_cstr(stack_arg(ctx, 0));
    uint32_t out  = stack_arg(ctx, 2);
    ret_stdcall(ctx, 6, find_first_common(p, out, false));
}
static void k32_FindFirstFileW(CpuCtx* ctx) {
    std::string p = guest_read_wstr_utf8(stack_arg(ctx, 0));
    uint32_t out  = stack_arg(ctx, 1);
    ret_stdcall(ctx, 2, find_first_common(p, out, true));
}
static void k32_FindNextFileA(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), out = stack_arg(ctx, 1);
    std::lock_guard<std::mutex> lk(g_handle_mtx);
    WinHandle* wh = get_handle(h);
    if (!wh || wh->kind != HK_FIND || wh->find->idx >= wh->find->entries.size()) { g_last_error = 18; ret_stdcall(ctx, 2, 0); return; }
    fill_find_data_a(out, wh->find->dir_path, wh->find->entries[wh->find->idx++]);
    ret_stdcall(ctx, 2, 1);
}
static void k32_FindNextFileW(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), out = stack_arg(ctx, 1);
    std::lock_guard<std::mutex> lk(g_handle_mtx);
    WinHandle* wh = get_handle(h);
    if (!wh || wh->kind != HK_FIND || wh->find->idx >= wh->find->entries.size()) { g_last_error = 18; ret_stdcall(ctx, 2, 0); return; }
    fill_find_data_w(out, wh->find->dir_path, wh->find->entries[wh->find->idx++]);
    ret_stdcall(ctx, 2, 1);
}
static void k32_FindClose(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    std::lock_guard<std::mutex> lk(g_handle_mtx);
    auto it = g_handles.find(h);
    if (it != g_handles.end()) {
        if (it->second.find) delete it->second.find;
        g_handles.erase(it);
    }
    ret_stdcall(ctx, 1, 1);
}

static void k32_CreateFileMappingA(CpuCtx* ctx) {
    uint32_t hfile = stack_arg(ctx, 0);
    uint32_t sz_lo = stack_arg(ctx, 4);
    WinHandle wh;
    wh.kind = HK_MAPPING;
    wh.fd = -1;
    wh.map_size = sz_lo ? sz_lo : 65536u;
    if (hfile != 0xFFFFFFFFu) {
        std::lock_guard<std::mutex> lk(g_handle_mtx);
        WinHandle* f = get_handle(hfile);
        if (f && f->kind == HK_FILE) {
            wh.fd = dup(f->fd);
            struct stat st;
            if (sz_lo == 0 && fstat(f->fd, &st) == 0) wh.map_size = (uint32_t)st.st_size;
        }
    }
    ret_stdcall(ctx, 6, alloc_handle(std::move(wh)));
}
static void k32_MapViewOfFile(CpuCtx* ctx) {
    uint32_t hmap = stack_arg(ctx, 0);
    uint32_t off_lo = stack_arg(ctx, 3);
    uint32_t bytes = stack_arg(ctx, 4);
    std::lock_guard<std::mutex> lk(g_handle_mtx);
    WinHandle* wh = get_handle(hmap);
    if (!wh || wh->kind != HK_MAPPING) { ret_stdcall(ctx, 5, 0); return; }
    uint32_t sz = bytes ? bytes : wh->map_size;
    uint32_t va = guest_alloc(sz, 4096);
    if (va && wh->fd >= 0) pread(wh->fd, MEM_PTR(va), sz, off_lo);
    ret_stdcall(ctx, 5, va);
}
static void k32_UnmapViewOfFile(CpuCtx* ctx) {
    guest_free(stack_arg(ctx, 0));
    ret_stdcall(ctx, 1, 1);
}

static void k32_CloseHandle(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    std::lock_guard<std::mutex> lk(g_handle_mtx);
    auto it = g_handles.find(h);
    if (it != g_handles.end()) {
        if (it->second.kind == HK_FILE) {
            if (it->second.mmap_file) {
                if (it->second.mmap_file->owned_buf.empty() && it->second.mmap_file->ptr) {
                    munmap((void*)it->second.mmap_file->ptr, it->second.mmap_file->size);
                }
                delete it->second.mmap_file;
            }
            if (it->second.fd >= 0) close(it->second.fd);
        }
        else if (it->second.kind == HK_MAPPING && it->second.fd >= 0) close(it->second.fd);
        else if (it->second.kind == HK_EVENT && it->second.ev) delete it->second.ev;
        else if (it->second.kind == HK_FIND && it->second.find) delete it->second.find;
        g_handles.erase(it);
    }
    ret_stdcall(ctx, 1, 1);
}
static void k32_DuplicateHandle(CpuCtx* ctx) {
    uint32_t src = stack_arg(ctx, 1);
    uint32_t dst_ptr = stack_arg(ctx, 3);
    if (dst_ptr) MEM32(dst_ptr) = src;
    ret_stdcall(ctx, 7, 1);
}

// --- Console / Std Handles ---
static void k32_GetStdHandle(CpuCtx* ctx)  { ret_stdcall(ctx, 1, stack_arg(ctx, 0)); }
static void k32_SetStdHandle(CpuCtx* ctx)  { ret_stdcall(ctx, 2, 1); }
static void k32_SetHandleCount(CpuCtx* ctx){ ret_stdcall(ctx, 1, stack_arg(ctx, 0)); }
static void k32_GetConsoleCP(CpuCtx* ctx)  { ret_stdcall(ctx, 0, 65001); }
static void k32_GetConsoleMode(CpuCtx* ctx){ uint32_t p = stack_arg(ctx, 1); if (p) MEM32(p) = 0; ret_stdcall(ctx, 2, 1); }
static void k32_WriteConsoleW(CpuCtx* ctx) {
    std::string s = guest_read_wstr_utf8(stack_arg(ctx, 1));
    uint32_t n = stack_arg(ctx, 2);
    uint32_t wr = stack_arg(ctx, 3);
    std::fwrite(s.data(), 1, s.size(), stdout);
    if (wr) MEM32(wr) = n;
    ret_stdcall(ctx, 5, 1);
}

// --- Synchronization & Threading ---
static void k32_InitializeCriticalSection(CpuCtx* ctx) {
    get_or_create_cs_slow(stack_arg(ctx, 0), true);
    ret_stdcall(ctx, 1, 0);
}
static void k32_InitializeCriticalSectionAndSpinCount(CpuCtx* ctx) {
    get_or_create_cs_slow(stack_arg(ctx, 0), true);
    ret_stdcall(ctx, 2, 1);
}
static void k32_DeleteCriticalSection(CpuCtx* ctx) {
    uint32_t va = stack_arg(ctx, 0);
    std::lock_guard<std::mutex> lk(g_cs_map_mtx);
    auto it = g_cs_map.find(va);
    if (it != g_cs_map.end()) {
        if (va) {
            __atomic_store_n((uint32_t*)MEM_PTR(va + 20), 0u, __ATOMIC_RELEASE);
            MEM32(va + 16) = 0;
        }
        uint32_t slot = it->second.second;
        if (slot > 0 && slot < kMaxCsSlots) {
            g_cs_pool[slot].store(nullptr, std::memory_order_release);
            g_cs_free_slots.push_back(slot);
        }
        pthread_mutex_destroy(it->second.first);
        delete it->second.first;
        g_cs_map.erase(it);
    }
    ret_stdcall(ctx, 1, 0);
}
static void k32_EnterCriticalSection(CpuCtx* ctx) {
    pthread_mutex_lock(get_or_create_cs(stack_arg(ctx, 0)));
    ret_stdcall(ctx, 1, 0);
}
static void k32_TryEnterCriticalSection(CpuCtx* ctx) {
    int r = pthread_mutex_trylock(get_or_create_cs(stack_arg(ctx, 0)));
    ret_stdcall(ctx, 1, r == 0 ? 1u : 0u);
}
static void k32_LeaveCriticalSection(CpuCtx* ctx) {
    pthread_mutex_unlock(get_or_create_cs(stack_arg(ctx, 0)));
    ret_stdcall(ctx, 1, 0);
}

// SList (used by PhysX!)
static std::mutex g_slist_mtx;
static void k32_InitializeSListHead(CpuCtx* ctx) {
    uint32_t head = stack_arg(ctx, 0);
    MEM64(head) = 0;
    ret_stdcall(ctx, 1, 0);
}
static void k32_InterlockedPushEntrySList(CpuCtx* ctx) {
    uint32_t head = stack_arg(ctx, 0);
    uint32_t entry = stack_arg(ctx, 1);
    std::lock_guard<std::mutex> lk(g_slist_mtx);
    uint32_t first = MEM32(head);
    MEM32(entry) = first;
    MEM32(head) = entry;
    MEM16(head + 4) = (uint16_t)(MEM16(head + 4) + 1);
    ret_stdcall(ctx, 2, first);
}
static void k32_InterlockedPopEntrySList(CpuCtx* ctx) {
    uint32_t head = stack_arg(ctx, 0);
    std::lock_guard<std::mutex> lk(g_slist_mtx);
    uint32_t first = MEM32(head);
    if (first) {
        MEM32(head) = MEM32(first);
        MEM16(head + 4) = (uint16_t)(MEM16(head + 4) - 1);
    }
    ret_stdcall(ctx, 1, first);
}
static void k32_InterlockedFlushSList(CpuCtx* ctx) {
    uint32_t head = stack_arg(ctx, 0);
    std::lock_guard<std::mutex> lk(g_slist_mtx);
    uint32_t first = MEM32(head);
    MEM32(head) = 0;
    MEM16(head + 4) = 0;
    ret_stdcall(ctx, 1, first);
}

static void k32_InterlockedIncrement(CpuCtx* ctx) {
    uint32_t p = stack_arg(ctx, 0);
    uint32_t r = __atomic_add_fetch((uint32_t*)MEM_PTR(p), 1u, __ATOMIC_SEQ_CST);
    ret_stdcall(ctx, 1, r);
}
static void k32_InterlockedDecrement(CpuCtx* ctx) {
    uint32_t p = stack_arg(ctx, 0);
    uint32_t r = __atomic_sub_fetch((uint32_t*)MEM_PTR(p), 1u, __ATOMIC_SEQ_CST);
    ret_stdcall(ctx, 1, r);
}
static void k32_InterlockedExchange(CpuCtx* ctx) {
    uint32_t p = stack_arg(ctx, 0), val = stack_arg(ctx, 1);
    uint32_t r = __atomic_exchange_n((uint32_t*)MEM_PTR(p), val, __ATOMIC_SEQ_CST);
    ret_stdcall(ctx, 2, r);
}
static void k32_InterlockedCompareExchange(CpuCtx* ctx) {
    uint32_t p = stack_arg(ctx, 0), exch = stack_arg(ctx, 1), comp = stack_arg(ctx, 2);
    uint32_t expected = comp;
    __atomic_compare_exchange_n((uint32_t*)MEM_PTR(p), &expected, exch, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    ret_stdcall(ctx, 3, expected);
}

// Events
static void k32_CreateEventA(CpuCtx* ctx) {
    WinEvent* ev = new WinEvent();
    ev->manual_reset = stack_arg(ctx, 1) != 0;
    ev->signaled     = stack_arg(ctx, 2) != 0;
    WinHandle wh; wh.kind = HK_EVENT; wh.ev = ev;
    ret_stdcall(ctx, 4, alloc_handle(std::move(wh)));
}
static void k32_SetEvent(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    WinEvent* ev = nullptr;
    { std::lock_guard<std::mutex> lk(g_handle_mtx); WinHandle* wh = get_handle(h); if (wh && wh->kind == HK_EVENT) ev = wh->ev; }
    if (ev) {
        std::lock_guard<std::mutex> lk(ev->mtx);
        ev->signaled = true;
        if (ev->manual_reset) ev->cv.notify_all();
        else ev->cv.notify_one();
    }
    ret_stdcall(ctx, 1, ev ? 1u : 0u);
}
static void k32_ResetEvent(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    WinEvent* ev = nullptr;
    { std::lock_guard<std::mutex> lk(g_handle_mtx); WinHandle* wh = get_handle(h); if (wh && wh->kind == HK_EVENT) ev = wh->ev; }
    if (ev) { std::lock_guard<std::mutex> lk(ev->mtx); ev->signaled = false; }
    ret_stdcall(ctx, 1, ev ? 1u : 0u);
}

static uint32_t wait_single_impl(uint32_t h, uint32_t ms) {
    WinEvent* ev = nullptr;
    WinThread* thr = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_handle_mtx);
        WinHandle* wh = get_handle(h);
        if (!wh) return 0; // WAIT_OBJECT_0
        if (wh->kind == HK_EVENT) ev = wh->ev;
        else if (wh->kind == HK_THREAD) thr = wh->thr;
        else return 0;
    }
    if (ev) {
        std::unique_lock<std::mutex> lk(ev->mtx);
        if (ms == 0xFFFFFFFFu) {
            ev->cv.wait(lk, [&]{ return ev->signaled; });
            if (!ev->manual_reset) ev->signaled = false;
            return 0;
        } else {
            bool ok = ev->cv.wait_for(lk, std::chrono::milliseconds(ms), [&]{ return ev->signaled; });
            if (ok) { if (!ev->manual_reset) ev->signaled = false; return 0; }
            return 0x102u; // WAIT_TIMEOUT
        }
    }
    if (thr) {
        std::unique_lock<std::mutex> lk(thr->mtx);
        if (ms == 0xFFFFFFFFu) {
            thr->cv.wait(lk, [&]{ return thr->finished; });
            return 0;
        } else {
            bool ok = thr->cv.wait_for(lk, std::chrono::milliseconds(ms), [&]{ return thr->finished; });
            return ok ? 0u : 0x102u;
        }
    }
    return 0;
}

static void k32_WaitForSingleObject(CpuCtx* ctx) {
    uint64_t t0 = (g_scit_prof_frames && g_current_tid == 1) ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    uint32_t r = wait_single_impl(stack_arg(ctx, 0), stack_arg(ctx, 1));
    if (t0) g_scit_prof_wait_ns.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0, std::memory_order_relaxed);
    ret_stdcall(ctx, 2, r);
}
static void k32_WaitForMultipleObjects(CpuCtx* ctx) {
    uint32_t cnt = stack_arg(ctx, 0);
    uint32_t arr = stack_arg(ctx, 1);
    uint32_t wait_all = stack_arg(ctx, 2);
    uint32_t ms = stack_arg(ctx, 3);
    if (cnt == 0) { ret_stdcall(ctx, 4, 0); return; }
    if (cnt == 1) { ret_stdcall(ctx, 4, wait_single_impl(MEM32(arr), ms)); return; }
    if (wait_all) {
        for (uint32_t i = 0; i < cnt; i++) wait_single_impl(MEM32(arr + i * 4), ms);
        ret_stdcall(ctx, 4, 0);
        return;
    }
    // Poll events cleanly with 1ms sleep
    auto start = std::chrono::steady_clock::now();
    while (true) {
        for (uint32_t i = 0; i < cnt; i++) {
            if (wait_single_impl(MEM32(arr + i * 4), 0) == 0) {
                ret_stdcall(ctx, 4, i);
                return;
            }
        }
        if (ms != 0xFFFFFFFFu) {
            auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count();
            if (elapsed >= ms) { ret_stdcall(ctx, 4, 0x102u); return; }
        }
        usleep(500);
    }
}

// Guest worker thread entry
static void* guest_thread_trampoline(void* arg) {
    WinThread* thr = (WinThread*)arg;
    g_current_tid = thr->tid;
    {
        std::unique_lock<std::mutex> lk(thr->mtx);
        thr->cv.wait(lk, [&]{ return !thr->suspended; });
    }
    uint32_t stack_top = 0, teb_va = 0;
    if (guest_alloc_thread_stack(stack_top, teb_va, thr->tid)) {
        CpuCtx ctx;
        cpu_ctx_init(&ctx, stack_top, teb_va);
        thr->exit_code = call_guest_stdcall(&ctx, thr->entry_va, {thr->param});
    }
    {
        std::lock_guard<std::mutex> lk(thr->mtx);
        thr->finished = true;
        thr->cv.notify_all();
    }
    return nullptr;
}

static void k32_CreateThread(CpuCtx* ctx) {
    uint32_t entry = stack_arg(ctx, 2);
    uint32_t param = stack_arg(ctx, 3);
    uint32_t flags = stack_arg(ctx, 4);
    uint32_t tid_ptr = stack_arg(ctx, 5);

    WinThread* thr = new WinThread();
    thr->tid = g_next_tid.fetch_add(1);
    thr->entry_va = entry;
    thr->param = param;
    thr->suspended = (flags & 0x04u) != 0; // CREATE_SUSPENDED
    if (tid_ptr) MEM32(tid_ptr) = thr->tid;

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 4u << 20);
    pthread_create(&thr->pt, &attr, guest_thread_trampoline, thr);
    pthread_attr_destroy(&attr);
    pthread_detach(thr->pt);

    WinHandle wh; wh.kind = HK_THREAD; wh.thr = thr;
    ret_stdcall(ctx, 6, alloc_handle(std::move(wh)));
}
static void k32_ResumeThread(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    WinThread* thr = nullptr;
    { std::lock_guard<std::mutex> lk(g_handle_mtx); WinHandle* wh = get_handle(h); if (wh && wh->kind == HK_THREAD) thr = wh->thr; }
    if (thr) {
        std::lock_guard<std::mutex> lk(thr->mtx);
        thr->suspended = false;
        thr->cv.notify_all();
    }
    ret_stdcall(ctx, 1, 1);
}
static void k32_SuspendThread(CpuCtx* ctx)   { ret_stdcall(ctx, 1, 0); }
static void k32_ExitThread(CpuCtx* ctx)      { pthread_exit(nullptr); }
static void k32_TerminateThread(CpuCtx* ctx) { ret_stdcall(ctx, 2, 1); }
static void k32_GetThreadPriority(CpuCtx* ctx)       { ret_stdcall(ctx, 1, 0); }
static void k32_SetThreadPriority(CpuCtx* ctx)       { ret_stdcall(ctx, 2, 1); }
static void k32_SetThreadAffinityMask(CpuCtx* ctx)   { ret_stdcall(ctx, 2, 1); }
static void k32_SetThreadIdealProcessor(CpuCtx* ctx) { ret_stdcall(ctx, 2, 0); }
static void k32_GetProcessAffinityMask(CpuCtx* ctx) {
    uint32_t pm = stack_arg(ctx, 1), sm = stack_arg(ctx, 2);
    if (pm) MEM32(pm) = 0xFu; // 4 cores
    if (sm) MEM32(sm) = 0xFu;
    ret_stdcall(ctx, 3, 1);
}
static void k32_Sleep(CpuCtx* ctx) {
    uint64_t t0 = (g_scit_prof_frames && g_current_tid == 1) ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    uint32_t ms = stack_arg(ctx, 0);
    if (ms == 0) sched_yield();
    else usleep(ms * 1000u);
    if (t0) g_scit_prof_sleep_ns.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0, std::memory_order_relaxed);
    ret_stdcall(ctx, 1, 0);
}
static void k32_SwitchToThread(CpuCtx* ctx) { sched_yield(); ret_stdcall(ctx, 0, 1); }

// TLS
static void k32_TlsAlloc(CpuCtx* ctx) {
    std::lock_guard<std::mutex> lk(g_tls_mtx);
    for (uint32_t i = 0; i < 256; i++) {
        if (!g_tls_used[i]) { g_tls_used[i] = true; ret_stdcall(ctx, 0, i); return; }
    }
    ret_stdcall(ctx, 0, 0xFFFFFFFFu);
}
static void k32_TlsFree(CpuCtx* ctx) {
    uint32_t i = stack_arg(ctx, 0);
    std::lock_guard<std::mutex> lk(g_tls_mtx);
    if (i < 256) g_tls_used[i] = false;
    ret_stdcall(ctx, 1, 1);
}
static void k32_TlsGetValue(CpuCtx* ctx) {
    uint32_t i = stack_arg(ctx, 0);
    g_last_error = 0;
    ret_stdcall(ctx, 1, (i < 256) ? g_tls_vals[i] : 0u);
}
static void k32_TlsSetValue(CpuCtx* ctx) {
    uint32_t i = stack_arg(ctx, 0), v = stack_arg(ctx, 1);
    if (i < 256) g_tls_vals[i] = v;
    ret_stdcall(ctx, 2, 1);
}
static void k32_FlsAlloc(CpuCtx* ctx) {
    // FlsAlloc(PFLS_CALLBACK_FUNCTION) -> 1 arg
    std::lock_guard<std::mutex> lk(g_tls_mtx);
    for (uint32_t i = 0; i < 256; i++) {
        if (!g_tls_used[i]) { g_tls_used[i] = true; ret_stdcall(ctx, 1, i); return; }
    }
    ret_stdcall(ctx, 1, 0xFFFFFFFFu);
}

// --- Timing ---
static mach_timebase_info_data_t g_tb = {1, 1};
static uint64_t g_qpf = 1000000000ull;
static bool g_qpc_raw_ticks = false;

static void init_timing_once() {
    mach_timebase_info(&g_tb);
    if (g_tb.numer == 0) g_tb.numer = 1;
    if (g_tb.denom == 0) g_tb.denom = 1;
    // On Apple Silicon, numer=125, denom=3 -> exact 24,000,000 Hz raw counter (zero mul/div per QPC call!)
    if ((1000000000ull * (uint64_t)g_tb.denom) % (uint64_t)g_tb.numer == 0) {
        g_qpf = (1000000000ull * (uint64_t)g_tb.denom) / (uint64_t)g_tb.numer;
        g_qpc_raw_ticks = true;
    } else {
        g_qpf = 1000000000ull;
        g_qpc_raw_ticks = false;
    }
}

static void k32_QueryPerformanceFrequency(CpuCtx* ctx) {
    uint32_t p = stack_arg(ctx, 0);
    if (p) MEM64(p) = g_qpf;
    ret_stdcall(ctx, 1, 1);
}
static inline uint64_t scit_monotonic_ticks() {
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    return ios_get_monotonic_mach_ticks();
#else
    return mach_absolute_time();
#endif
}

static void k32_QueryPerformanceCounter(CpuCtx* ctx) {
    uint64_t v = scit_monotonic_ticks();
    if (__builtin_expect(!g_qpc_raw_ticks, 0)) {
        v = (v * (uint64_t)g_tb.numer) / (uint64_t)g_tb.denom;
    }
    uint32_t p = stack_arg(ctx, 0);
    if (p) MEM64(p) = v;
    ret_stdcall(ctx, 1, 1);
}
static void k32_GetTickCount(CpuCtx* ctx) {
    uint64_t ms = ((scit_monotonic_ticks() * (uint64_t)g_tb.numer) / (uint64_t)g_tb.denom) / 1000000ull;
    ret_stdcall(ctx, 0, (uint32_t)ms);
}
static uint64_t unix_to_filetime(time_t sec, uint32_t usec) {
    return ((uint64_t)sec + 11644473600ull) * 10000000ull + (uint64_t)usec * 10ull;
}
static void k32_GetSystemTimeAsFileTime(CpuCtx* ctx) {
    struct timeval tv; gettimeofday(&tv, nullptr);
    uint64_t ft = unix_to_filetime(tv.tv_sec, (uint32_t)tv.tv_usec);
    uint32_t p = stack_arg(ctx, 0);
    if (p) MEM64(p) = ft;
    ret_stdcall(ctx, 1, 0);
}
static void k32_GetSystemTime(CpuCtx* ctx) {
    struct timeval tv; gettimeofday(&tv, nullptr);
    struct tm t; gmtime_r(&tv.tv_sec, &t);
    uint32_t p = stack_arg(ctx, 0);
    if (p) {
        MEM16(p + 0)  = (uint16_t)(t.tm_year + 1900);
        MEM16(p + 2)  = (uint16_t)(t.tm_mon + 1);
        MEM16(p + 4)  = (uint16_t)t.tm_wday;
        MEM16(p + 6)  = (uint16_t)t.tm_mday;
        MEM16(p + 8)  = (uint16_t)t.tm_hour;
        MEM16(p + 10) = (uint16_t)t.tm_min;
        MEM16(p + 12) = (uint16_t)t.tm_sec;
        MEM16(p + 14) = (uint16_t)(tv.tv_usec / 1000);
    }
    ret_stdcall(ctx, 1, 0);
}
static void k32_SystemTimeToFileTime(CpuCtx* ctx) {
    uint32_t st = stack_arg(ctx, 0), ft = stack_arg(ctx, 1);
    struct tm t = {};
    t.tm_year = MEM16(st + 0) - 1900;
    t.tm_mon  = MEM16(st + 2) - 1;
    t.tm_mday = MEM16(st + 6);
    t.tm_hour = MEM16(st + 8);
    t.tm_min  = MEM16(st + 10);
    t.tm_sec  = MEM16(st + 12);
    time_t sec = timegm(&t);
    if (ft) MEM64(ft) = unix_to_filetime(sec, MEM16(st + 14) * 1000u);
    ret_stdcall(ctx, 2, 1);
}
static void k32_FileTimeToLocalFileTime(CpuCtx* ctx) {
    uint32_t src = stack_arg(ctx, 0), dst = stack_arg(ctx, 1);
    if (src && dst) MEM64(dst) = MEM64(src);
    ret_stdcall(ctx, 2, 1);
}
static void k32_FileTimeToSystemTime(CpuCtx* ctx) {
    uint32_t ft_p = stack_arg(ctx, 0), st = stack_arg(ctx, 1);
    uint64_t ft = MEM64(ft_p);
    time_t sec = (time_t)(ft / 10000000ull - 11644473600ull);
    struct tm t; gmtime_r(&sec, &t);
    if (st) {
        MEM16(st + 0) = (uint16_t)(t.tm_year + 1900);
        MEM16(st + 2) = (uint16_t)(t.tm_mon + 1);
        MEM16(st + 4) = (uint16_t)t.tm_wday;
        MEM16(st + 6) = (uint16_t)t.tm_mday;
        MEM16(st + 8) = (uint16_t)t.tm_hour;
        MEM16(st + 10) = (uint16_t)t.tm_min;
        MEM16(st + 12) = (uint16_t)t.tm_sec;
        MEM16(st + 14) = (uint16_t)((ft / 10000ull) % 1000ull);
    }
    ret_stdcall(ctx, 2, 1);
}
static void k32_GetTimeZoneInformation(CpuCtx* ctx) {
    uint32_t p = stack_arg(ctx, 0);
    if (p) std::memset(MEM_PTR(p), 0, 172);
    ret_stdcall(ctx, 1, 0);
}

// --- Locale / String Conversion ---
static void k32_GetACP(CpuCtx* ctx)   { ret_stdcall(ctx, 0, 1252); }
static void k32_GetOEMCP(CpuCtx* ctx) { ret_stdcall(ctx, 0, 437); }
static void k32_IsValidCodePage(CpuCtx* ctx) { ret_stdcall(ctx, 1, 1); }
static void k32_IsValidLocale(CpuCtx* ctx)   { ret_stdcall(ctx, 2, 1); }
static void k32_GetUserDefaultLCID(CpuCtx* ctx) { ret_stdcall(ctx, 0, 0x0409u); }
static void k32_GetSystemDefaultUILanguage(CpuCtx* ctx) { ret_stdcall(ctx, 0, 0x0409u); }
static void k32_EnumSystemLocalesA(CpuCtx* ctx) { ret_stdcall(ctx, 2, 1); }
static void k32_GetCPInfo(CpuCtx* ctx) {
    uint32_t p = stack_arg(ctx, 1);
    if (p) { std::memset(MEM_PTR(p), 0, 20); MEM32(p) = 1; MEM8(p + 4) = '?'; }
    ret_stdcall(ctx, 2, 1);
}
static void k32_GetLocaleInfoA(CpuCtx* ctx) {
    uint32_t buf = stack_arg(ctx, 2), cap = stack_arg(ctx, 3);
    const char* s = "en-US";
    if (buf && cap > 0) { guest_write_cstr(buf, cap, s); ret_stdcall(ctx, 4, (uint32_t)std::strlen(s) + 1); }
    else ret_stdcall(ctx, 4, (uint32_t)std::strlen(s) + 1);
}
static void k32_GetLocaleInfoW(CpuCtx* ctx) {
    uint32_t buf = stack_arg(ctx, 2), cap = stack_arg(ctx, 3);
    const char* s = "en-US";
    if (buf && cap > 0) { guest_write_wstr(buf, cap, s); ret_stdcall(ctx, 4, (uint32_t)std::strlen(s) + 1); }
    else ret_stdcall(ctx, 4, (uint32_t)std::strlen(s) + 1);
}
static void k32_MultiByteToWideChar(CpuCtx* ctx) {
    uint32_t src = stack_arg(ctx, 2);
    int32_t  srclen = (int32_t)stack_arg(ctx, 3);
    uint32_t dst = stack_arg(ctx, 4);
    int32_t  dstlen = (int32_t)stack_arg(ctx, 5);
    const uint8_t* p = (const uint8_t*)MEM_PTR(src);
    if (srclen < 0) srclen = (int32_t)std::strlen((const char*)p) + 1;
    if (dstlen == 0) { ret_stdcall(ctx, 6, (uint32_t)srclen); return; }
    int32_t n = std::min(srclen, dstlen);
    for (int32_t i = 0; i < n; i++) MEM16(dst + (uint32_t)(i * 2)) = (uint16_t)p[i];
    ret_stdcall(ctx, 6, (uint32_t)n);
}
static void k32_WideCharToMultiByte(CpuCtx* ctx) {
    uint32_t src = stack_arg(ctx, 2);
    int32_t  srclen = (int32_t)stack_arg(ctx, 3);
    uint32_t dst = stack_arg(ctx, 4);
    int32_t  dstlen = (int32_t)stack_arg(ctx, 5);
    if (srclen < 0) {
        srclen = 0;
        while (MEM16(src + (uint32_t)(srclen * 2)) != 0) srclen++;
        srclen++;
    }
    if (dstlen == 0) { ret_stdcall(ctx, 8, (uint32_t)srclen); return; }
    int32_t n = std::min(srclen, dstlen);
    for (int32_t i = 0; i < n; i++) {
        uint16_t ch = MEM16(src + (uint32_t)(i * 2));
        MEM8(dst + (uint32_t)i) = (ch < 256) ? (uint8_t)ch : '?';
    }
    ret_stdcall(ctx, 8, (uint32_t)n);
}
static void k32_GetStringTypeW(CpuCtx* ctx) {
    uint32_t src = stack_arg(ctx, 1);
    int32_t  cnt = (int32_t)stack_arg(ctx, 2);
    uint32_t out = stack_arg(ctx, 3);
    if (cnt < 0) { cnt = 0; while (MEM16(src + (uint32_t)(cnt * 2))) cnt++; cnt++; }
    for (int32_t i = 0; i < cnt; i++) {
        uint16_t ch = MEM16(src + (uint32_t)(i * 2));
        uint16_t f = 0;
        if (ch < 128) {
            if (std::isupper(ch)) f |= 0x0001;
            if (std::islower(ch)) f |= 0x0002;
            if (std::isdigit(ch)) f |= 0x0004;
            if (std::isspace(ch)) f |= 0x0008;
            if (std::ispunct(ch)) f |= 0x0010;
            if (std::iscntrl(ch)) f |= 0x0020;
            if (ch == ' ' || ch == '\t') f |= 0x0040;
            if (std::isxdigit(ch)) f |= 0x0080;
            if (std::isalpha(ch)) f |= 0x0100;
        }
        MEM16(out + (uint32_t)(i * 2)) = f;
    }
    ret_stdcall(ctx, 4, 1);
}
static void k32_LCMapStringW(CpuCtx* ctx) {
    uint32_t flags = stack_arg(ctx, 1);
    uint32_t src = stack_arg(ctx, 2);
    int32_t  srclen = (int32_t)stack_arg(ctx, 3);
    uint32_t dst = stack_arg(ctx, 4);
    int32_t  dstlen = (int32_t)stack_arg(ctx, 5);
    if (srclen < 0) { srclen = 0; while (MEM16(src + (uint32_t)(srclen * 2))) srclen++; srclen++; }
    if (dstlen == 0) { ret_stdcall(ctx, 6, (uint32_t)srclen); return; }
    int32_t n = std::min(srclen, dstlen);
    for (int32_t i = 0; i < n; i++) {
        uint16_t ch = MEM16(src + (uint32_t)(i * 2));
        if (ch < 128) {
            if (flags & 0x0100u) ch = (uint16_t)std::tolower(ch);
            if (flags & 0x0200u) ch = (uint16_t)std::toupper(ch);
        }
        MEM16(dst + (uint32_t)(i * 2)) = ch;
    }
    ret_stdcall(ctx, 6, (uint32_t)n);
}
static void k32_CompareStringW(CpuCtx* ctx) {
    uint32_t flags = stack_arg(ctx, 1);
    uint32_t s1 = stack_arg(ctx, 2); int32_t c1 = (int32_t)stack_arg(ctx, 3);
    uint32_t s2 = stack_arg(ctx, 4); int32_t c2 = (int32_t)stack_arg(ctx, 5);
    if (c1 < 0) { c1 = 0; while (MEM16(s1 + (uint32_t)(c1 * 2))) c1++; }
    if (c2 < 0) { c2 = 0; while (MEM16(s2 + (uint32_t)(c2 * 2))) c2++; }
    int32_t m = std::min(c1, c2);
    for (int32_t i = 0; i < m; i++) {
        uint16_t a = MEM16(s1 + (uint32_t)(i * 2)), b = MEM16(s2 + (uint32_t)(i * 2));
        if (flags & 1) { if (a < 128) a = (uint16_t)std::tolower(a); if (b < 128) b = (uint16_t)std::tolower(b); }
        if (a < b) { ret_stdcall(ctx, 6, 1); return; } // CSTR_LESS_THAN
        if (a > b) { ret_stdcall(ctx, 6, 3); return; } // CSTR_GREATER_THAN
    }
    ret_stdcall(ctx, 6, (c1 < c2) ? 1u : (c1 > c2) ? 3u : 2u); // CSTR_EQUAL = 2
}

// --- WS2_32 stubs (PhysXFoundation PVD networking - offline stub) ---
static void ws2_fail_0(CpuCtx* ctx) { ret_stdcall(ctx, 0, 0); }
static void ws2_fail_1(CpuCtx* ctx) { ret_stdcall(ctx, 1, 0xFFFFFFFFu); }
static void ws2_fail_2(CpuCtx* ctx) { ret_stdcall(ctx, 2, 0xFFFFFFFFu); }
static void ws2_fail_3(CpuCtx* ctx) { ret_stdcall(ctx, 3, 0xFFFFFFFFu); }
static void ws2_fail_4(CpuCtx* ctx) { ret_stdcall(ctx, 4, 0xFFFFFFFFu); }
static void ws2_fail_5(CpuCtx* ctx) { ret_stdcall(ctx, 5, 0xFFFFFFFFu); }
static void ws2_htons(CpuCtx* ctx)  { uint16_t v = (uint16_t)stack_arg(ctx, 0); ret_stdcall(ctx, 1, (uint16_t)((v >> 8) | (v << 8))); }
static void ws2_htonl(CpuCtx* ctx)  { ret_stdcall(ctx, 1, __builtin_bswap32(stack_arg(ctx, 0))); }
static void ws2_startup(CpuCtx* ctx){ ret_stdcall(ctx, 2, 0); } // WSAStartup succeeds

void register_win32_kernel() {
    init_timing_once();
    #define K(name) register_import("kernel32.dll", #name, k32_##name)
    K(CancelIo); K(CloseHandle); K(CompareStringW); K(CreateDirectoryA);
    K(CreateEventA); K(CreateFileA); K(CreateFileMappingA); K(CreateFileW);
    K(CreateThread); K(DebugBreak); K(DecodePointer); K(DeleteCriticalSection);
    K(DeleteFileA); K(DuplicateHandle); K(EncodePointer); K(EnterCriticalSection);
    K(EnumSystemLocalesA); K(ExitProcess); K(ExitThread); K(FatalAppExitA);
    K(FileTimeToLocalFileTime); K(FileTimeToSystemTime); K(FindClose);
    K(FindFirstFileExA); K(FindFirstFileW); K(FindNextFileA); K(FindNextFileW);
    K(FlushFileBuffers); K(FreeEnvironmentStringsW); K(FreeLibrary);
    K(GetACP); K(GetCPInfo); K(GetCommandLineA); K(GetConsoleCP); K(GetConsoleMode);
    K(GetCurrentDirectoryA); K(GetCurrentDirectoryW); K(GetCurrentProcess);
    K(GetCurrentProcessId); K(GetCurrentThread); K(GetCurrentThreadId);
    K(GetDiskFreeSpaceA); K(GetDriveTypeW); K(GetEnvironmentStringsW);
    K(GetFileAttributesA); K(GetFileAttributesExA); K(GetFileAttributesW);
    K(GetFileSize); K(GetFileType); K(GetFullPathNameA); K(GetLastError);
    K(GetLocaleInfoA); K(GetLocaleInfoW); K(GetModuleFileNameA); K(GetModuleFileNameW);
    K(GetModuleHandleA); K(GetModuleHandleW); K(GetOEMCP); K(GetOverlappedResult);
    K(GetProcAddress); K(GetProcessAffinityMask); K(GetProcessHeap);
    K(GetStartupInfoW); K(GetStdHandle); K(GetStringTypeW);
    K(GetSystemDefaultUILanguage); K(GetSystemTime); K(GetSystemTimeAsFileTime);
    K(GetThreadPriority); K(GetTickCount); K(GetTimeZoneInformation);
    K(GetUserDefaultLCID); K(GetVersionExA); K(HeapAlloc); K(HeapCreate);
    K(HeapDestroy); K(HeapFree); K(HeapReAlloc); K(HeapSetInformation); K(HeapSize);
    K(InitializeCriticalSection); K(InitializeCriticalSectionAndSpinCount);
    K(InitializeSListHead); K(InterlockedCompareExchange); K(InterlockedDecrement);
    K(InterlockedExchange); K(InterlockedFlushSList); K(InterlockedIncrement);
    K(InterlockedPopEntrySList); K(InterlockedPushEntrySList);
    K(IsDebuggerPresent); K(IsProcessorFeaturePresent); K(IsValidCodePage);
    K(IsValidLocale); K(LCMapStringW); K(LeaveCriticalSection);
    K(LoadLibraryA); K(LoadLibraryW); K(LocalAlloc); K(LocalFree);
    K(MapViewOfFile); K(MultiByteToWideChar); K(OutputDebugStringA);
    K(QueryPerformanceCounter); K(QueryPerformanceFrequency); K(RaiseException);
    K(ReadFile); K(ResetEvent); K(ResumeThread); K(RtlUnwind);
    K(SetConsoleCtrlHandler); K(SetCurrentDirectoryA); K(SetEndOfFile);
    K(SetEnvironmentVariableA); K(SetEvent); K(SetFilePointer); K(SetHandleCount);
    K(SetLastError); K(SetStdHandle); K(SetThreadAffinityMask);
    K(SetThreadIdealProcessor); K(SetThreadPriority); K(SetUnhandledExceptionFilter);
    K(Sleep); K(SuspendThread); K(SwitchToThread); K(SystemTimeToFileTime);
    K(TerminateProcess); K(TerminateThread); K(TlsAlloc); K(TlsFree);
    K(TlsGetValue); K(TlsSetValue); K(TryEnterCriticalSection);
    register_import("kernel32.dll", "FlsAlloc",    k32_FlsAlloc);
    register_import("kernel32.dll", "FlsFree",     k32_TlsFree);
    register_import("kernel32.dll", "FlsGetValue", k32_TlsGetValue);
    register_import("kernel32.dll", "FlsSetValue", k32_TlsSetValue);
    K(UnhandledExceptionFilter); K(UnmapViewOfFile); K(VirtualAlloc);
    K(VirtualFree); K(VirtualQuery); K(WaitForMultipleObjects);
    K(WaitForSingleObject); K(WideCharToMultiByte); K(WriteConsoleW); K(WriteFile);
    #undef K

    // WS2_32 ordinals (standard WinSock2 ordinals)
    register_import_ord("ws2_32.dll", 1,   ws2_fail_3); // accept
    register_import_ord("ws2_32.dll", 2,   ws2_fail_3); // bind
    register_import_ord("ws2_32.dll", 3,   ws2_fail_1); // closesocket
    register_import_ord("ws2_32.dll", 4,   ws2_fail_3); // connect
    register_import_ord("ws2_32.dll", 8,   ws2_htonl);  // htonl
    register_import_ord("ws2_32.dll", 9,   ws2_htons);  // htons
    register_import_ord("ws2_32.dll", 10,  ws2_fail_1); // ioctlsocket / inet_addr
    register_import_ord("ws2_32.dll", 11,  ws2_fail_1); // inet_addr
    register_import_ord("ws2_32.dll", 13,  ws2_fail_2); // listen
    register_import_ord("ws2_32.dll", 16,  ws2_fail_4); // recv
    register_import_ord("ws2_32.dll", 18,  ws2_fail_5); // select
    register_import_ord("ws2_32.dll", 19,  ws2_fail_4); // send
    register_import_ord("ws2_32.dll", 23,  ws2_fail_3); // socket
    register_import_ord("ws2_32.dll", 51,  ws2_fail_3); // gethostbyaddr
    register_import_ord("ws2_32.dll", 52,  ws2_fail_1); // gethostbyname
    register_import_ord("ws2_32.dll", 111, ws2_fail_0); // WSAGetLastError
    register_import_ord("ws2_32.dll", 115, ws2_startup);// WSAStartup
    register_import_ord("ws2_32.dll", 116, ws2_fail_0); // WSACleanup
    register_import_ord("ws2_32.dll", 151, ws2_fail_2); // __WSAFDIsSet
    register_import("ws2_32.dll", "WSASendDisconnect", ws2_fail_2);
}
