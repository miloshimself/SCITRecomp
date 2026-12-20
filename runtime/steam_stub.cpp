#include "thunk_bridge.hpp"
#include "guest_mem.hpp"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <unordered_map>
#include <string>
#include <vector>
#include <unistd.h>
#include <pwd.h>

static uint32_t g_str_english = 0;
static uint32_t g_str_empty   = 0;
static uint32_t g_str_player  = 0;
static uint32_t g_steam_counter = 1;
static uint64_t g_next_api_call = 1;

struct PendingCallResult {
    uint32_t cb_va;
    uint64_t api_call;
};
static std::vector<PendingCallResult> g_pending_call_results;

static uint8_t g_avatar_rgba[32 * 32 * 4];
static bool    g_avatar_loaded = false;
static bool    g_avatar_tried  = false;

static uint32_t ensure_cstr(uint32_t& slot, const char* s) {
    if (!slot) {
        slot = guest_alloc_static(128);
        guest_write_cstr(slot, 128, s);
    }
    return slot;
}

// Fold common UTF-8 Latin diacritics to ASCII because the game's bitmap font omits Latin Extended glyphs
static std::string fold_latin_ascii(const std::string& s) {
    static const struct { const char* utf8; const char* ascii; } kMap[] = {
        {"š","s"},{"Š","S"},{"č","c"},{"Č","C"},{"ć","c"},{"Ć","C"},{"ž","z"},{"Ž","Z"},{"đ","d"},{"Đ","D"},
        {"á","a"},{"à","a"},{"ä","a"},{"â","a"},{"ã","a"},{"å","a"},{"Á","A"},{"À","A"},{"Ä","A"},{"Â","A"},
        {"é","e"},{"è","e"},{"ë","e"},{"ê","e"},{"É","E"},{"È","E"},{"Ë","E"},{"Ê","E"},
        {"í","i"},{"ì","i"},{"ï","i"},{"î","i"},{"Í","I"},{"Ì","I"},{"Ï","I"},{"Î","I"},
        {"ó","o"},{"ò","o"},{"ö","o"},{"ô","o"},{"õ","o"},{"ø","o"},{"Ó","O"},{"Ò","O"},{"Ö","O"},{"Ô","O"},
        {"ú","u"},{"ù","u"},{"ü","u"},{"û","u"},{"Ú","U"},{"Ù","U"},{"Ü","U"},{"Û","U"},
        {"ñ","n"},{"Ñ","N"},{"ý","y"},{"ÿ","y"},{"Ý","Y"},{"ł","l"},{"Ł","L"},{"ń","n"},{"Ń","N"},{"ś","s"},{"Ś","S"},{"ź","z"},{"Ź","Z"},{"ż","z"},{"Ż","Z"},
    };
    std::string out;
    out.reserve(s.size());
    for (size_t i = 0; i < s.size(); ) {
        unsigned char c = (unsigned char)s[i];
        if (c < 0x80) { out.push_back((char)c); i++; continue; }
        bool matched = false;
        for (const auto& kv : kMap) {
            size_t len = std::strlen(kv.utf8);
            if (i + len <= s.size() && std::memcmp(s.data() + i, kv.utf8, len) == 0) {
                out += kv.ascii;
                i += len;
                matched = true;
                break;
            }
        }
        if (!matched) { out.push_back((char)c); i++; }
    }
    return out;
}

static std::string resolve_player_name() {
    if (const char* env = std::getenv("SCIT_PLAYER_NAME")) {
        if (env[0] != '\0') return fold_latin_ascii(env);
    }
    if (!g_save_dir.empty()) {
        std::ifstream f(g_save_dir + "/player_name.txt");
        std::string line;
        if (std::getline(f, line)) {
            while (!line.empty() && (line.back() == '\r' || line.back() == '\n' || line.back() == ' ' || line.back() == '\t')) {
                line.pop_back();
            }
            size_t start = line.find_first_not_of(" \t");
            if (start != std::string::npos) {
                line = line.substr(start);
                if (!line.empty()) return fold_latin_ascii(line);
            }
        }
    }
    if (struct passwd* pw = getpwuid(getuid())) {
        if (pw->pw_gecos && pw->pw_gecos[0] != '\0') {
            std::string full(pw->pw_gecos);
            size_t comma = full.find(',');
            if (comma != std::string::npos) full.resize(comma);
            if (!full.empty()) return fold_latin_ascii(full);
        }
        if (pw->pw_name && pw->pw_name[0] != '\0') return fold_latin_ascii(pw->pw_name);
    }
    if (const char* u = std::getenv("USER")) {
        if (u[0] != '\0') return fold_latin_ascii(u);
    }
    return "Santa";
}

// Extract the native 32x32 RT_ICON from SantaClausInTrouble.exe into top-down RGBA8
static bool load_exe_avatar_32x32() {
    if (g_avatar_tried) return g_avatar_loaded;
    g_avatar_tried = true;
    if (g_game_dir.empty()) return false;

    std::string exe_path = g_game_dir + "/SantaClausInTrouble.exe";
    FILE* f = std::fopen(exe_path.c_str(), "rb");
    if (!f) return false;
    std::fseek(f, 0, SEEK_END);
    long fsz = std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    if (fsz < 0x100 || fsz > 64 * 1024 * 1024) { std::fclose(f); return false; }
    std::vector<uint8_t> data((size_t)fsz);
    if (std::fread(data.data(), 1, data.size(), f) != data.size()) { std::fclose(f); return false; }
    std::fclose(f);

    auto rd16 = [&](size_t off) -> uint16_t {
        if (off + 2 > data.size()) return 0;
        uint16_t v; std::memcpy(&v, data.data() + off, 2); return v;
    };
    auto rd32 = [&](size_t off) -> uint32_t {
        if (off + 4 > data.size()) return 0;
        uint32_t v; std::memcpy(&v, data.data() + off, 4); return v;
    };

    uint32_t pe = rd32(0x3C);
    if (pe + 24 + 120 > data.size() || std::memcmp(data.data() + pe, "PE\0\0", 4) != 0) return false;
    uint16_t nsec  = rd16(pe + 6);
    uint16_t optsz = rd16(pe + 20);
    size_t opt = pe + 24;
    uint32_t rsrc_rva = rd32(opt + 96 + 2 * 8);
    uint32_t rsrc_sz  = rd32(opt + 96 + 2 * 8 + 4);
    if (!rsrc_rva || !rsrc_sz) return false;

    struct Sec { uint32_t va, vsize, rptr, rsz; };
    std::vector<Sec> secs;
    for (uint16_t i = 0; i < nsec; i++) {
        size_t sh = opt + optsz + (size_t)i * 40;
        if (sh + 40 > data.size()) break;
        secs.push_back({ rd32(sh + 12), rd32(sh + 8), rd32(sh + 20), rd32(sh + 16) });
    }
    auto rva_to_off = [&](uint32_t rva) -> int64_t {
        for (const auto& s : secs) {
            uint32_t span = (s.vsize > s.rsz) ? s.vsize : s.rsz;
            if (rva >= s.va && rva < s.va + span) return (int64_t)s.rptr + (int64_t)(rva - s.va);
        }
        return -1;
    };

    int64_t rsrc_base = rva_to_off(rsrc_rva);
    if (rsrc_base < 0) return false;

    auto walk = [&](size_t dir_off, auto&& cb) {
        if (dir_off + 16 > data.size()) return;
        uint16_t named = rd16(dir_off + 12);
        uint16_t idcnt = rd16(dir_off + 14);
        size_t pos = dir_off + 16;
        for (uint32_t i = 0; i < (uint32_t)named + idcnt; i++, pos += 8) {
            if (pos + 8 > data.size()) break;
            cb(rd32(pos), rd32(pos + 4));
        }
    };

    const uint8_t* best_dib = nullptr;
    size_t best_dib_sz = 0;
    uint16_t best_bpp = 0;

    walk((size_t)rsrc_base, [&](uint32_t tid, uint32_t tsub) {
        if (tid != 3 || !(tsub & 0x80000000u)) return;
        walk((size_t)rsrc_base + (tsub & 0x7FFFFFFFu), [&](uint32_t /*iid*/, uint32_t isub) {
            if (!(isub & 0x80000000u)) return;
            walk((size_t)rsrc_base + (isub & 0x7FFFFFFFu), [&](uint32_t /*lid*/, uint32_t lsub) {
                if (lsub & 0x80000000u) return;
                size_t ent = (size_t)rsrc_base + lsub;
                uint32_t drva = rd32(ent), dsz = rd32(ent + 4);
                int64_t doff = rva_to_off(drva);
                if (doff < 0 || (size_t)doff + dsz > data.size() || dsz < 40) return;
                const uint8_t* b = data.data() + doff;
                uint32_t hdr_sz = rd32((size_t)doff + 0);
                int32_t  w      = (int32_t)rd32((size_t)doff + 4);
                int32_t  h2     = (int32_t)rd32((size_t)doff + 8);
                uint16_t bpp    = rd16((size_t)doff + 14);
                int32_t  h      = (h2 < 0 ? -h2 : h2) / 2;
                if (hdr_sz >= 40 && w == 32 && h == 32 && (bpp == 24 || bpp == 32) && bpp > best_bpp) {
                    best_dib = b;
                    best_dib_sz = dsz;
                    best_bpp = bpp;
                }
            });
        });
    });

    if (!best_dib) return false;
    uint32_t hdr_sz; int32_t w, h2; uint16_t planes, bpp;
    std::memcpy(&hdr_sz, best_dib + 0, 4);
    std::memcpy(&w,      best_dib + 4, 4);
    std::memcpy(&h2,     best_dib + 8, 4);
    std::memcpy(&planes, best_dib + 12, 2);
    std::memcpy(&bpp,    best_dib + 14, 2);
    (void)planes;
    uint32_t xor_stride = ((32u * bpp + 31u) / 32u) * 4u;
    uint32_t and_stride = ((32u + 31u) / 32u) * 4u;
    size_t xor_off = hdr_sz;
    size_t and_off = xor_off + xor_stride * 32u;
    if (xor_off + xor_stride * 32u > best_dib_sz) return false;
    bool has_and = (and_off + and_stride * 32u <= best_dib_sz);

    for (uint32_t y_top = 0; y_top < 32; y_top++) {
        uint32_t y = (h2 > 0) ? (31u - y_top) : y_top;
        const uint8_t* xrow = best_dib + xor_off + y * xor_stride;
        const uint8_t* arow = best_dib + and_off + y * and_stride;
        for (uint32_t x = 0; x < 32; x++) {
            uint8_t r, g, b, a;
            if (bpp == 32) {
                b = xrow[x * 4 + 0]; g = xrow[x * 4 + 1]; r = xrow[x * 4 + 2]; a = xrow[x * 4 + 3];
            } else {
                b = xrow[x * 3 + 0]; g = xrow[x * 3 + 1]; r = xrow[x * 3 + 2];
                a = (has_and && ((arow[x >> 3] >> (7u - (x & 7u))) & 1u)) ? 0u : 255u;
            }
            size_t dst = ((size_t)y_top * 32u + x) * 4u;
            g_avatar_rgba[dst + 0] = r;
            g_avatar_rgba[dst + 1] = g;
            g_avatar_rgba[dst + 2] = b;
            g_avatar_rgba[dst + 3] = a;
        }
    }
    g_avatar_loaded = true;
    return true;
}

static void steam_unimpl_slot(CpuCtx* ctx) {
    std::fprintf(stderr, "[steam STUB SLOT!] ret=0x%08X ecx=0x%08X esp=0x%08X\n", MEM32(ctx->esp), ctx->ecx, ctx->esp);
    ctx->edx = 0;
    ret_stdcall(ctx, 0, 0);
}

// Generic __thiscall return-0 / return-1 helpers by dword arg count (also clears EDX for 64-bit SteamAPICall_t returns!)
#define THISCALL_RET(name, nargs, val) \
    static void name(CpuCtx* ctx) { ctx->edx = 0; ret_stdcall(ctx, nargs, val); }

THISCALL_RET(tc_ret0_0, 0, 0)
THISCALL_RET(tc_ret0_1, 1, 0)
THISCALL_RET(tc_ret0_2, 2, 0)
THISCALL_RET(tc_ret0_3, 3, 0)
THISCALL_RET(tc_ret0_4, 4, 0)
THISCALL_RET(tc_ret0_5, 5, 0)
THISCALL_RET(tc_ret0_6, 6, 0)
THISCALL_RET(tc_ret1_0, 0, 1)
THISCALL_RET(tc_ret1_1, 1, 1)
THISCALL_RET(tc_ret1_2, 2, 1)
THISCALL_RET(tc_ret1_3, 3, 1)
THISCALL_RET(tc_ret1_4, 4, 1)

// Return a unique non-zero 64-bit SteamAPICall_t handle so the caller registers
// its CCallResult and SteamAPI_RunCallbacks can complete it cleanly offline.
#define THISCALL_NEW_APICALL(name, nargs) \
    static void name(CpuCtx* ctx) { \
        uint64_t h = g_next_api_call++; \
        ctx->edx = (uint32_t)(h >> 32); \
        ret_stdcall(ctx, nargs, (uint32_t)(h & 0xFFFFFFFFu)); \
    }

THISCALL_NEW_APICALL(tc_apicall_1, 1)
THISCALL_NEW_APICALL(tc_apicall_3, 3)
THISCALL_NEW_APICALL(tc_apicall_4, 4)
THISCALL_NEW_APICALL(tc_apicall_5, 5)
THISCALL_NEW_APICALL(tc_apicall_6, 6)

static void steam_apps_get_lang(CpuCtx* ctx) {
    ret_stdcall(ctx, 0, ensure_cstr(g_str_english, "english"));
}
static void steam_ret_empty_1(CpuCtx* ctx) {
    ret_stdcall(ctx, 1, ensure_cstr(g_str_empty, ""));
}
static void steam_ret_empty_2(CpuCtx* ctx) {
    ret_stdcall(ctx, 2, ensure_cstr(g_str_empty, ""));
}
static uint32_t get_player_name_va() {
    if (!g_str_player) {
        std::string nm = resolve_player_name();
        ensure_cstr(g_str_player, nm.c_str());
    }
    return g_str_player;
}
static void steam_friends_get_name(CpuCtx* ctx) {
    ret_stdcall(ctx, 0, get_player_name_va());
}
static void steam_friends_get_friend_name(CpuCtx* ctx) {
    // GetFriendPersonaName(CSteamID) -> 2 dwords
    ret_stdcall(ctx, 2, get_player_name_va());
}
static void steam_friends_get_avatar(CpuCtx* ctx) {
    // GetSmall/Medium/LargeFriendAvatar(CSteamID) -> 2 dwords; return handle 1 if 32x32 icon loaded
    uint32_t handle = load_exe_avatar_32x32() ? 1u : 0u;
    ret_stdcall(ctx, 2, handle);
}
static void steam_utils_get_image_size(CpuCtx* ctx) {
    // bool GetImageSize(int iImage, uint32* pnWidth, uint32* pnHeight) -> 3 dwords
    uint32_t img_id = stack_arg(ctx, 0);
    uint32_t pw     = stack_arg(ctx, 1);
    uint32_t ph     = stack_arg(ctx, 2);
    if (img_id == 1u && load_exe_avatar_32x32()) {
        if (pw) MEM32(pw) = 32u;
        if (ph) MEM32(ph) = 32u;
        ret_stdcall(ctx, 3, 1u);
        return;
    }
    ret_stdcall(ctx, 3, 0u);
}
static void steam_utils_get_image_rgba(CpuCtx* ctx) {
    // bool GetImageRGBA(int iImage, uint8* pubDest, int nDestBufferSize) -> 3 dwords
    uint32_t img_id = stack_arg(ctx, 0);
    uint32_t dst_va = stack_arg(ctx, 1);
    uint32_t dst_sz = stack_arg(ctx, 2);
    if (img_id == 1u && dst_va && dst_sz >= sizeof(g_avatar_rgba) && load_exe_avatar_32x32()) {
        std::memcpy(MEM_PTR(dst_va), g_avatar_rgba, sizeof(g_avatar_rgba));
        ret_stdcall(ctx, 3, 1u);
        return;
    }
    ret_stdcall(ctx, 3, 0u);
}
static void steam_user_get_steamid(CpuCtx* ctx) {
    // MSVC x86-32 __thiscall struct return: hidden CSteamID* passed at stack_arg(0), callee pops 1 arg!
    uint32_t out_ptr = stack_arg(ctx, 0);
    if (out_ptr) {
        MEM32(out_ptr + 0) = 0x00001234u;
        MEM32(out_ptr + 4) = 0x01100001u;
    }
    ret_stdcall(ctx, 1, out_ptr);
}

static uint32_t g_iface_apps = 0;
static uint32_t g_iface_user = 0;
static uint32_t g_iface_stats = 0;
static uint32_t g_iface_friends = 0;
static uint32_t g_iface_utils = 0;
static uint32_t g_iface_remote = 0;
static uint32_t g_iface_net = 0;
static uint32_t g_iface_generic = 0;

static uint32_t get_steam_interface(const std::string& ver) {
    std::printf("[steam] Request interface: %s\n", ver.c_str());

    if (ver.find("STEAMAPPS_INTERFACE") != std::string::npos) {
        if (!g_iface_apps) {
            // ISteamApps008 vtable layout (slot 4 = GetCurrentGameLanguage)
            std::vector<ComMethodDef> m = {
                {"BIsSubscribed", tc_ret1_0},
                {"BIsLowViolence", tc_ret0_0},
                {"BIsCybercafe", tc_ret0_0},
                {"BIsVACBanned", tc_ret0_0},
                {"GetCurrentGameLanguage", steam_apps_get_lang},
                {"GetAvailableGameLanguages", steam_apps_get_lang},
                {"BIsSubscribedApp", tc_ret1_1},
                {"BIsDlcInstalled", tc_ret0_1},
                {"GetEarliestPurchaseUnixTime", tc_ret0_1},
                {"BIsSubscribedFromFreeWeekend", tc_ret0_0},
                {"GetDLCCount", tc_ret0_0},
            };
            while (m.size() < 32) m.push_back({"Stub", tc_ret0_0});
            g_iface_apps = alloc_com_object(build_com_vtable("ISteamApps", m), nullptr);
        }
        return g_iface_apps;
    }

    if (ver.find("SteamUser") != std::string::npos && ver.find("Stats") == std::string::npos) {
        if (!g_iface_user) {
            std::vector<ComMethodDef> m = {
                {"GetHSteamUser", tc_ret1_0},
                {"BLoggedOn", tc_ret1_0},
                {"GetSteamID", steam_user_get_steamid},
            };
            while (m.size() < 32) m.push_back({"Stub", tc_ret0_0});
            g_iface_user = alloc_com_object(build_com_vtable("ISteamUser", m), nullptr);
        }
        return g_iface_user;
    }

    if (ver.find("STEAMUSERSTATS") != std::string::npos) {
        if (!g_iface_stats) {
            // ISteamUserStats012 exact vtable layout & dword arg counts
            std::vector<ComMethodDef> m = {
                {"RequestCurrentStats", tc_ret0_0},                  //  0 (+0x00)
                {"GetStatInt", tc_ret0_2},                           //  1 (+0x04)
                {"GetStatFloat", tc_ret0_2},                         //  2 (+0x08)
                {"SetStatInt", tc_ret1_2},                           //  3 (+0x0c)
                {"SetStatFloat", tc_ret1_2},                         //  4 (+0x10)
                {"UpdateAvgRateStat", tc_ret1_4},                    //  5 (+0x14) (char*, float, double)
                {"GetAchievement", tc_ret0_2},                       //  6 (+0x18)
                {"SetAchievement", tc_ret1_1},                       //  7 (+0x1c)
                {"ClearAchievement", tc_ret1_1},                     //  8 (+0x20)
                {"GetAchievementAndUnlockTime", tc_ret0_3},          //  9 (+0x24)
                {"StoreStats", tc_ret0_0},                           // 10 (+0x28)
                {"GetAchievementIcon", tc_ret0_1},                   // 11 (+0x2c)
                {"GetAchievementDisplayAttribute", steam_ret_empty_2}, // 12 (+0x30)
                {"IndicateAchievementProgress", tc_ret1_3},          // 13 (+0x34)
                {"GetNumAchievements", tc_ret0_0},                   // 14 (+0x38)
                {"GetAchievementName", steam_ret_empty_1},           // 15 (+0x3c)
                {"RequestUserStats", tc_ret0_2},                     // 16 (+0x40) (CSteamID)
                {"GetUserStatInt", tc_ret0_4},                       // 17 (+0x44) (CSteamID, char*, int*)
                {"GetUserStatFloat", tc_ret0_4},                     // 18 (+0x48) (CSteamID, char*, float*)
                {"GetUserAchievement", tc_ret0_4},                   // 19 (+0x4c) (CSteamID, char*, bool*)
                {"GetUserAchievementAndUnlockTime", tc_ret0_5},      // 20 (+0x50) (CSteamID, char*, bool*, uint32*)
                {"ResetAllStats", tc_ret0_1},                        // 21 (+0x54) (bool)
                {"FindOrCreateLeaderboard", tc_apicall_3},           // 22 (+0x58) (char*, int, int)
                {"FindLeaderboard", tc_apicall_1},                   // 23 (+0x5c) (char*) -> SteamAPICall_t
                {"GetLeaderboardName", steam_ret_empty_2},           // 24 (+0x60) (uint64)
                {"GetLeaderboardEntryCount", tc_ret0_2},             // 25 (+0x64) (uint64)
                {"GetLeaderboardSortMethod", tc_ret0_2},             // 26 (+0x68) (uint64)
                {"GetLeaderboardDisplayType", tc_ret0_2},            // 27 (+0x6c) (uint64)
                {"DownloadLeaderboardEntries", tc_apicall_5},        // 28 (+0x70) (uint64, int, int, int)
                {"DownloadLeaderboardEntriesForUsers", tc_apicall_4},// 29 (+0x74) (uint64, CSteamID*, int)
                {"GetDownloadedLeaderboardEntry", tc_ret0_6},        // 30 (+0x78) (uint64, int, Entry*, int*, int)
                {"UploadLeaderboardScore", tc_apicall_6},            // 31 (+0x7c) (uint64, int, int, int*, int)
                {"AttachLeaderboardUGC", tc_ret0_4},                 // 32 (+0x80) (uint64, uint64)
                {"GetNumberOfCurrentPlayers", tc_ret0_0},            // 33 (+0x84)
                {"RequestGlobalAchievementPercentages", tc_ret0_0},  // 34 (+0x88)
                {"GetMostAchievedAchievementInfo", tc_ret0_4},       // 35 (+0x8c)
                {"GetNextMostAchievedAchievementInfo", tc_ret0_5},   // 36 (+0x90)
                {"GetAchievementAchievedPercent", tc_ret0_2},        // 37 (+0x94)
                {"RequestGlobalStats", tc_ret0_1},                   // 38 (+0x98)
            };
            while (m.size() < 48) m.push_back({"Stub", steam_unimpl_slot});
            g_iface_stats = alloc_com_object(build_com_vtable("ISteamUserStats", m), nullptr);
        }
        return g_iface_stats;
    }

    if (ver.find("SteamFriends") != std::string::npos) {
        if (!g_iface_friends) {
            std::vector<ComMethodDef> m;
            for (int i = 0; i < 64; i++) m.push_back({"Stub", steam_unimpl_slot});
            m[0]  = {"GetPersonaName", steam_friends_get_name};              // +0x00
            m[1]  = {"SetPersonaName", tc_ret0_1};                           // +0x04
            m[2]  = {"GetPersonaState", tc_ret1_0};                          // +0x08 (k_EPersonaStateOnline)
            m[3]  = {"GetFriendCount", tc_ret0_1};                           // +0x0c
            m[5]  = {"GetFriendRelationship", tc_ret0_2};                    // +0x14
            m[6]  = {"GetFriendPersonaState", tc_ret0_2};                    // +0x18
            m[7]  = {"GetFriendPersonaName", steam_friends_get_friend_name}; // +0x1c
            m[34] = {"GetSmallFriendAvatar", steam_friends_get_avatar};      // +0x88
            m[35] = {"GetMediumFriendAvatar", steam_friends_get_avatar};     // +0x8c
            m[36] = {"GetLargeFriendAvatar", steam_friends_get_avatar};      // +0x90
            g_iface_friends = alloc_com_object(build_com_vtable("ISteamFriends", m), nullptr);
        }
        return g_iface_friends;
    }

    if (ver.find("SteamUtils") != std::string::npos) {
        if (!g_iface_utils) {
            std::vector<ComMethodDef> m = {
                {"GetSecondsSinceAppActive", tc_ret0_0},
                {"GetSecondsSinceComputerActive", tc_ret0_0},
                {"GetConnectedUniverse", tc_ret1_0},
                {"GetServerRealTime", tc_ret0_0},
                {"GetIPCountry", steam_apps_get_lang},
                {"GetImageSize", steam_utils_get_image_size},        // slot 5 (+0x14)
                {"GetImageRGBA", steam_utils_get_image_rgba},        // slot 6 (+0x18)
                {"GetCSERIPPort", tc_ret0_2},
                {"GetCurrentBatteryPower", tc_ret0_0},
                {"GetAppID", tc_ret1_0},                             // slot 9 (+0x24)
            };
            while (m.size() < 48) m.push_back({"Stub", steam_unimpl_slot});
            g_iface_utils = alloc_com_object(build_com_vtable("ISteamUtils", m), nullptr);
        }
        return g_iface_utils;
    }

    if (ver.find("STEAMREMOTESTORAGE") != std::string::npos) {
        if (!g_iface_remote) {
            // ISteamRemoteStorage014 exact vtable arg counts
            std::vector<ComMethodDef> m = {
                {"FileWrite", tc_ret0_3},               // 0
                {"FileRead", tc_ret0_3},                // 1
                {"FileWriteAsync", tc_ret0_3},          // 2
                {"FileReadAsync", tc_ret0_3},           // 3
                {"FileReadAsyncComplete", tc_ret0_4},   // 4
                {"FileForget", tc_ret0_1},              // 5
                {"FileDelete", tc_ret0_1},              // 6
                {"FileShare", tc_ret0_1},               // 7
                {"SetSyncPlatforms", tc_ret0_2},        // 8
                {"FileWriteStreamOpen", tc_ret0_1},     // 9
                {"FileWriteStreamWriteChunk", tc_ret0_4}, // 10
                {"FileWriteStreamClose", tc_ret0_2},    // 11
                {"FileWriteStreamCancel", tc_ret0_2},   // 12
                {"FileExists", tc_ret0_1},              // 13 (+0x34)
                {"FilePersisted", tc_ret0_1},           // 14
                {"GetFileSize", tc_ret0_1},             // 15
                {"GetFileTimestamp", tc_ret0_1},        // 16
                {"GetSyncPlatforms", tc_ret0_1},        // 17
                {"GetFileCount", tc_ret0_0},            // 18
                {"GetFileNameAndSize", tc_ret0_2},      // 19
                {"GetQuota", tc_ret0_2},                // 20
                {"IsCloudEnabledForAccount", tc_ret0_0},// 21
                {"IsCloudEnabledForApp", tc_ret0_0},    // 22
                {"SetCloudEnabledForApp", tc_ret0_1},   // 23
            };
            while (m.size() < 48) m.push_back({"Stub", steam_unimpl_slot});
            g_iface_remote = alloc_com_object(build_com_vtable("ISteamRemoteStorage", m), nullptr);
        }
        return g_iface_remote;
    }

    if (ver.find("SteamNetworking") != std::string::npos) {
        if (!g_iface_net) {
            std::vector<ComMethodDef> m = {
                {"SendP2PPacket", tc_ret0_6},              // 0
                {"IsP2PPacketAvailable", tc_ret0_2},       // 1
                {"ReadP2PPacket", tc_ret0_5},              // 2
                {"AcceptP2PSessionWithUser", tc_ret0_2},   // 3
                {"CloseP2PSessionWithUser", tc_ret0_2},    // 4
                {"CloseP2PChannelWithUser", tc_ret0_3},    // 5
                {"GetP2PSessionState", tc_ret0_3},         // 6
                {"AllowP2PPacketRelay", tc_ret0_1},        // 7
            };
            while (m.size() < 48) m.push_back({"Stub", steam_unimpl_slot});
            g_iface_net = alloc_com_object(build_com_vtable("ISteamNetworking", m), nullptr);
        }
        return g_iface_net;
    }

    if (!g_iface_generic) {
        std::vector<ComMethodDef> m;
        for (int i = 0; i < 64; i++) m.push_back({"Stub", tc_ret0_0});
        g_iface_generic = alloc_com_object(build_com_vtable("ISteamGeneric", m), nullptr);
    }
    return g_iface_generic;
}

// All SteamAPI_* exports are __cdecl!
static void steam_Init(CpuCtx* ctx) {
    std::printf("[steam] SteamAPI_Init() -> true (offline native mode, player='%s')\n",
                resolve_player_name().c_str());
    ret_cdecl(ctx, 1);
}
static void steam_Shutdown(CpuCtx* ctx) {
    g_pending_call_results.clear();
    ret_cdecl(ctx, 0);
}

static void steam_RunCallbacks(CpuCtx* ctx) {
    // Dispatch any pending SteamAPICall_t results once with a zeroed payload and
    // bIOFailure=false. For FindLeaderboard, this marks the leaderboard as not found
    // (rather than retrying on IO failure), breaking the synchronous spin loop in
    // sub_00601370 when submitting scores on Game Over.
    size_t budget = g_pending_call_results.size();
    while (budget > 0 && !g_pending_call_results.empty()) {
        budget--;
        PendingCallResult item = g_pending_call_results.front();
        g_pending_call_results.erase(g_pending_call_results.begin());

        if (item.cb_va < 0x00100000u || item.cb_va >= 0x7F000000u) continue;
        uint32_t vt_va = MEM32(item.cb_va);
        if (vt_va < 0x00100000u || vt_va >= 0x7F000000u) continue;

        // MSVC x86-32 CCallbackBase vtable order (overloaded Run() reversed):
        //   slot 0 (+0x00): void Run(void* pvParam, bool bIOFailure, SteamAPICall_t hAPICall)
        //   slot 1 (+0x04): void Run(void* pvParam)
        //   slot 2 (+0x08): int  GetCallbackSizeBytes()
        uint32_t run_cr_va = MEM32(vt_va + 0x00u);
        uint32_t get_sz_va = MEM32(vt_va + 0x08u);
        if (run_cr_va < 0x00100000u || run_cr_va >= 0x7F000000u) continue;

        uint32_t cb_size = 64u;
        if (get_sz_va >= 0x00100000u && get_sz_va < 0x7F000000u) {
            uint32_t sz = call_guest_thiscall(ctx, get_sz_va, item.cb_va, {});
            if (sz > 0u && sz <= 4096u) cb_size = sz;
        }

        uint32_t aligned = (cb_size + 15u) & ~15u;
        ctx->esp -= aligned;
        uint32_t buf_va = ctx->esp;
        std::memset(MEM_PTR(buf_va), 0, aligned);

        call_guest_thiscall(ctx, run_cr_va, item.cb_va, {
            buf_va,
            0u, // bIOFailure = false
            (uint32_t)(item.api_call & 0xFFFFFFFFu),
            (uint32_t)(item.api_call >> 32)
        });

        ctx->esp += aligned;
    }
    ret_cdecl(ctx, 0);
}

static void steam_GetHSteamUser(CpuCtx* ctx)  { ret_cdecl(ctx, 1); }
static void steam_RegCb(CpuCtx* ctx)          { ret_cdecl(ctx, 0); }
static void steam_UnregCb(CpuCtx* ctx)        { ret_cdecl(ctx, 0); }

static void steam_RegCR(CpuCtx* ctx) {
    // void SteamAPI_RegisterCallResult(CCallbackBase* pCallback, SteamAPICall_t hAPICall)
    uint32_t cb_va = stack_arg(ctx, 0);
    uint64_t h_call = (uint64_t)stack_arg(ctx, 1) | ((uint64_t)stack_arg(ctx, 2) << 32);
    if (cb_va && h_call) {
        bool dup = false;
        for (const auto& p : g_pending_call_results) {
            if (p.cb_va == cb_va && p.api_call == h_call) { dup = true; break; }
        }
        if (!dup) {
            g_pending_call_results.push_back({ cb_va, h_call });
        }
    }
    ret_cdecl(ctx, 0);
}

static void steam_UnregCR(CpuCtx* ctx) {
    // void SteamAPI_UnregisterCallResult(CCallbackBase* pCallback, SteamAPICall_t hAPICall)
    uint32_t cb_va = stack_arg(ctx, 0);
    uint64_t h_call = (uint64_t)stack_arg(ctx, 1) | ((uint64_t)stack_arg(ctx, 2) << 32);
    for (size_t i = 0; i < g_pending_call_results.size(); ) {
        if (g_pending_call_results[i].cb_va == cb_va &&
            g_pending_call_results[i].api_call == h_call) {
            g_pending_call_results.erase(g_pending_call_results.begin() + (ptrdiff_t)i);
        } else {
            i++;
        }
    }
    ret_cdecl(ctx, 0);
}

static void steam_ContextInit(CpuCtx* ctx) {
    uint32_t data = stack_arg(ctx, 0);
    uint32_t pfn = MEM32(data + 0);
    uint32_t cnt = MEM32(data + 4);
    uint32_t ctx_va = data + 8u;
    if (cnt != g_steam_counter) {
        MEM32(data + 4) = g_steam_counter;
        if (pfn) {
            call_guest_cdecl(ctx, pfn, {ctx_va});
        }
    }
    ret_cdecl(ctx, ctx_va);
}

static void steam_FindOrCreateUserInterface(CpuCtx* ctx) {
    std::string ver = guest_read_cstr(stack_arg(ctx, 1));
    ret_cdecl(ctx, get_steam_interface(ver));
}

static void steam_CreateInterface(CpuCtx* ctx) {
    std::string ver = guest_read_cstr(stack_arg(ctx, 0));
    ret_cdecl(ctx, get_steam_interface(ver));
}

void register_steam_stubs() {
    register_import("steam_api.dll", "SteamAPI_Init",                          steam_Init);
    register_import("steam_api.dll", "SteamAPI_Shutdown",                      steam_Shutdown);
    register_import("steam_api.dll", "SteamAPI_RunCallbacks",                  steam_RunCallbacks);
    register_import("steam_api.dll", "SteamAPI_GetHSteamUser",                 steam_GetHSteamUser);
    register_import("steam_api.dll", "SteamAPI_RegisterCallback",              steam_RegCb);
    register_import("steam_api.dll", "SteamAPI_UnregisterCallback",            steam_UnregCb);
    register_import("steam_api.dll", "SteamAPI_RegisterCallResult",            steam_RegCR);
    register_import("steam_api.dll", "SteamAPI_UnregisterCallResult",          steam_UnregCR);
    register_import("steam_api.dll", "SteamInternal_ContextInit",              steam_ContextInit);
    register_import("steam_api.dll", "SteamInternal_FindOrCreateUserInterface",steam_FindOrCreateUserInterface);
    register_import("steam_api.dll", "SteamInternal_CreateInterface",          steam_CreateInterface);
}
