#include "thunk_bridge.hpp"
#include "guest_mem.hpp"
#include <cstdio>
#include <cstring>
#include <unordered_map>
#include <string>

static uint32_t g_str_english = 0;
static uint32_t g_str_player  = 0;
static uint32_t g_steam_counter = 1;

static uint32_t ensure_cstr(uint32_t& slot, const char* s) {
    if (!slot) {
        slot = guest_alloc_static(64);
        guest_write_cstr(slot, 64, s);
    }
    return slot;
}

static void steam_unimpl_slot(CpuCtx* ctx) {
    std::fprintf(stderr, "[steam STUB SLOT!] ret=0x%08X ecx=0x%08X esp=0x%08X\n", MEM32(ctx->esp), ctx->ecx, ctx->esp);
    ret_stdcall(ctx, 0, 0);
}

// Generic __thiscall return-0 / return-1 helpers by arg count (also clears EDX for 64-bit SteamAPICall_t returns!)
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

static void steam_apps_get_lang(CpuCtx* ctx) {
    ret_stdcall(ctx, 0, ensure_cstr(g_str_english, "english"));
}
static void steam_friends_get_name(CpuCtx* ctx) {
    ret_stdcall(ctx, 0, ensure_cstr(g_str_player, "SantaPlayer"));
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
            // ISteamApps008 vtable layout (slot 6 = GetCurrentGameLanguage)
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
            // ISteamUserStats011 vtable (return false for async RequestCurrentStats/StoreStats in offline mode so shutdown never waits 5s for Steam callbacks)
            std::vector<ComMethodDef> m = {
                {"RequestCurrentStats", tc_ret0_0},     // 0
                {"GetStatInt", tc_ret0_2},              // 1
                {"GetStatFloat", tc_ret0_2},            // 2
                {"SetStatInt", tc_ret1_2},              // 3
                {"SetStatFloat", tc_ret1_2},            // 4
                {"UpdateAvgRateStat", tc_ret1_3},       // 5
                {"GetAchievement", tc_ret0_2},          // 6
                {"SetAchievement", tc_ret1_1},          // 7
                {"ClearAchievement", tc_ret1_1},        // 8
                {"GetAchievementAndUnlockTime", tc_ret0_3}, // 9
                {"StoreStats", tc_ret0_0},              // 10
                {"GetAchievementIcon", tc_ret0_1},      // 11
                {"GetAchievementDisplayAttribute", tc_ret0_2}, // 12
                {"IndicateAchievementProgress", tc_ret1_3},    // 13
                {"GetNumAchievements", tc_ret0_0},      // 14
                {"GetAchievementName", tc_ret0_1},      // 15
            };
            while (m.size() < 48) m.push_back({"Stub", tc_ret0_0});
            g_iface_stats = alloc_com_object(build_com_vtable("ISteamUserStats", m), nullptr);
        }
        return g_iface_stats;
    }

    if (ver.find("SteamFriends") != std::string::npos) {
        if (!g_iface_friends) {
            std::vector<ComMethodDef> m;
            for (int i = 0; i < 64; i++) m.push_back({"Stub", steam_unimpl_slot});
            m[0]  = {"GetPersonaName", steam_friends_get_name};
            m[34] = {"GetSmallFriendAvatar", tc_ret0_2};
            m[35] = {"GetMediumFriendAvatar", tc_ret0_2};
            m[36] = {"GetLargeFriendAvatar", tc_ret0_2};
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
                {"GetImageSize", tc_ret0_3},
                {"GetImageRGBA", tc_ret0_3},
                {"GetCSERIPPort", tc_ret0_2},
                {"GetCurrentBatteryPower", tc_ret0_0},
                {"GetAppID", tc_ret1_0}, // slot 9 (+0x24)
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
    std::printf("[steam] SteamAPI_Init() -> true (offline native mode)\n");
    ret_cdecl(ctx, 1);
}
static void steam_Shutdown(CpuCtx* ctx)       { ret_cdecl(ctx, 0); }
static void steam_RunCallbacks(CpuCtx* ctx)   { ret_cdecl(ctx, 0); }
static void steam_GetHSteamUser(CpuCtx* ctx)  { ret_cdecl(ctx, 1); }
static void steam_RegCb(CpuCtx* ctx)          { ret_cdecl(ctx, 0); }
static void steam_UnregCb(CpuCtx* ctx)        { ret_cdecl(ctx, 0); }
static void steam_RegCR(CpuCtx* ctx)          { ret_cdecl(ctx, 0); }
static void steam_UnregCR(CpuCtx* ctx)        { ret_cdecl(ctx, 0); }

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
