#include "ios_platform.hpp"
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
#import <Foundation/Foundation.h>
#else
#import <Cocoa/Cocoa.h>
#endif
#include "guest_mem.hpp"
#include "thunk_bridge.hpp"
#include "recomp_registry.h"
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <string>
#include <vector>
#include <signal.h>
#include <execinfo.h>
#include <mach-o/dyld.h>

extern void d3d9_prewarm_shaders_early();

static void crash_handler(int sig, siginfo_t* info, void* uctx) {
    (void)uctx;
    uintptr_t faddr = (uintptr_t)info->si_addr;
    uintptr_t base  = (uintptr_t)g_mem_base;
    int64_t diff = (int64_t)faddr - (int64_t)base;
    std::fprintf(stderr, "\n[CRASH] Signal %d at host %p (guest offset 0x%llx)\n",
                 sig, info->si_addr, (unsigned long long)diff);
    void* frames[32];
    int n = backtrace(frames, 32);
    backtrace_symbols_fd(frames, n, 2);
    _exit(128 + sig);
}

#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
int scit_run_game_main(int argc, char** argv) {
#else
int main(int argc, char** argv) {
#endif
    setvbuf(stdout, nullptr, _IONBF, 0);
    setvbuf(stderr, nullptr, _IONBF, 0);
    struct sigaction sa = {};
    sa.sa_sigaction = crash_handler;
    sa.sa_flags = SA_SIGINFO;
    sigaction(SIGSEGV, &sa, nullptr);
    sigaction(SIGBUS,  &sa, nullptr);
    @autoreleasepool {
        d3d9_prewarm_shaders_early();
        namespace fs = std::filesystem;
        std::string game_dir;
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
        (void)argc; (void)argv;
        game_dir = ios_get_bundle_game_dir();
#else
        if (argc >= 2 && std::strncmp(argv[1], "-psn_", 5) != 0) {
            game_dir = argv[1];
        }
        auto has_exe = [](const fs::path& p) {
            std::error_code ec;
            return !p.empty() && fs::exists(p / "SantaClausInTrouble.exe", ec);
        };
        if (!has_exe(game_dir)) {
            std::vector<fs::path> candidates;
            char exe_buf[4096];
            uint32_t exe_sz = sizeof(exe_buf);
            fs::path ed;
            if (_NSGetExecutablePath(exe_buf, &exe_sz) == 0) {
                std::error_code ec;
                ed = fs::weakly_canonical(exe_buf, ec).parent_path();
                // 1. Self-contained .app bundle: Contents/Resources/GameData
                candidates.push_back(ed / "../Resources/GameData");
            }
            // 2. Previously selected path remembered via NSUserDefaults
            NSString* saved = [[NSUserDefaults standardUserDefaults] stringForKey:@"GameDataPath"];
            if (saved && [saved length] > 0) {
                candidates.push_back(fs::path([saved UTF8String]));
            }
            // 3. Relative to working directory and executable / .app bundle parents
            candidates.push_back("Santa Claus in Trouble");
            candidates.push_back("../Santa Claus in Trouble");
            candidates.push_back("../../Santa Claus in Trouble");
            if (!ed.empty()) {
                candidates.push_back(ed / "Santa Claus in Trouble");
                candidates.push_back(ed / "../Santa Claus in Trouble");
                candidates.push_back(ed / "../../Santa Claus in Trouble");
                candidates.push_back(ed / "../../../Santa Claus in Trouble");
                candidates.push_back(ed / "../../../../Santa Claus in Trouble");
                candidates.push_back(ed / "../../../../../Santa Claus in Trouble");
            }
            game_dir.clear();
            for (const auto& c : candidates) {
                if (has_exe(c)) {
                    std::error_code ec;
                    game_dir = fs::weakly_canonical(c, ec).string();
                    break;
                }
            }
            // 4. Native macOS folder picker when launched as a standalone .app without bundled GameData
            if (game_dir.empty()) {
                [NSApplication sharedApplication];
                [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
                [NSApp activateIgnoringOtherApps:YES];
                NSOpenPanel* panel = [NSOpenPanel openPanel];
                panel.title = @"Locate Santa Claus in Trouble HD";
                panel.message = @"Select your original \"Santa Claus in Trouble\" folder containing SantaClausInTrouble.exe and the .pak files.";
                panel.prompt = @"Select Game Folder";
                panel.canChooseFiles = NO;
                panel.canChooseDirectories = YES;
                panel.allowsMultipleSelection = NO;
                if ([panel runModal] == NSModalResponseOK && panel.URL) {
                    std::string picked = [[panel.URL path] UTF8String];
                    if (has_exe(picked)) {
                        game_dir = picked;
                        [[NSUserDefaults standardUserDefaults] setObject:[NSString stringWithUTF8String:game_dir.c_str()]
                                                                  forKey:@"GameDataPath"];
                        [[NSUserDefaults standardUserDefaults] synchronize];
                    }
                }
            }
        }
        if (game_dir.empty()) game_dir = "../Santa Claus in Trouble";
#endif

        std::printf("=========================================================\n");
        std::printf("  Santa Claus in Trouble HD — Native Apple Silicon Recomp\n");
        std::printf("  Game Dir: %s\n", game_dir.c_str());
        std::printf("=========================================================\n");

        if (!guest_mem_init()) return 1;
        if (!guest_load_all_modules(game_dir)) return 1;

        thunk_bridge_init();
        register_win32_kernel();
        register_win32_user();
        register_steam_stubs();
        register_input_stubs();
        register_d3d9_stubs();
        register_d3dx9_stubs();
        register_fmod_stubs();
        thunk_bind_all_imports();

        uint32_t stack_top = 0, teb_va = 0;
        if (!guest_alloc_thread_stack(stack_top, teb_va, 1)) {
            std::fprintf(stderr, "FATAL: cannot allocate main guest stack\n");
            return 1;
        }
        CpuCtx ctx;
        cpu_ctx_init(&ctx, stack_top, teb_va);

        // 1. Initialize all 5 statically recompiled DLLs (DllMain with DLL_PROCESS_ATTACH = 1)
        // Dependency order: PhysXFoundation -> PhysXCommon -> PhysXCooking -> PhysX -> shaderMagic
        const char* dll_init_order[] = {
            "physxfoundation_32.dll",
            "physxcommon_32.dll",
            "physxcooking_32.dll",
            "physx_32.dll",
            "shadermagic.dll",
        };
        for (const char* dname : dll_init_order) {
            for (uint32_t i = 0; i < g_recomp_module_count; i++) {
                const auto& m = g_recomp_modules[i];
                if (m.is_dll && std::strcmp(m.name, dname) == 0 && m.entry_va != 0) {
                    std::printf("[boot] Calling DllMain(%s) @ 0x%08X...\n", m.filename, m.entry_va);
                    uint32_t ok = call_guest_stdcall(&ctx, m.entry_va, {m.target_base, 1u, 0u});
                    std::printf("[boot] DllMain(%s) returned %u\n", m.filename, ok);
                }
            }
        }

        // 2. Enter SantaClausInTrouble.exe WinMainCRTStartup!
        const auto& exe = g_recomp_modules[0];
        std::printf("[boot] Entering %s @ 0x%08X...\n", exe.filename, exe.entry_va);
        fflush(stdout);
        call_guest_stdcall(&ctx, exe.entry_va, {});
        std::printf("[boot] Main returned eax=0x%08X\n", ctx.eax);
        return (int)ctx.eax;
    }
}
