#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#include "thunk_bridge.hpp"
#include "guest_mem.hpp"
#include "d3d9_internal.hpp"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <deque>
#include <string>
#include <unordered_map>
#include <vector>

extern void input_sdl_get_sleigh_inputs(bool& hold_sleigh, bool& hold_climb, bool& hold_descend,
                                        float& fwd_axis, float& turn_axis);
extern void input_sdl_set_suppress_jump(bool suppress);

// ============================================================================
// Gameplay Mods ("Mods" menu bar)
//   - Infinite Jumps: clears CPlayer double-jump-used flag (bit 2 of +0x08)
//   - Infinite Lives: pins CGameSession::m_Lives (+0x50) to 100 (HUD shows 99)
//                     and restores the saved previous value when turned off.
//   - Snow:           adjusts snow_01.fxt's GPU particle count per snow cell
//                     (0 = Off, 1x = Default [200/cell], up to 10x [2000/cell],
//                     which is the exact ceiling of shaderMagic.dll's shared
//                     2,000-particle GPU vertex/index buffer).
//   - Time of Day:    transforms world ambient/directional lighting, fog,
//                     skydome colors/sun, and generates a star-free misty
//                     mountain variant of sky_01_dm.dds for daytime presets.
//   - Flying Sleigh:  while in mid-air, holding Left Shift (or gamepad LB/LT)
//                     summons the sleigh (extracted at runtime from the game's
//                     polarbear_01.crf & polar_bear_01_c.dds), poses Santa
//                     sitting on it, and lets you fly smoothly with arrow keys
//                     / WASD / stick (+ Space to climb, Ctrl or release Shift
//                     to descend).
// All mods start at their default state (OFF / Default / Night) on boot.
// ============================================================================

struct SnowPreset {
    const char* label;
    uint32_t    multiplier; // applied to snow_01.fxt's default particle count (200)
};

static constexpr SnowPreset kSnowPresets[] = {
    { "Off",            0u  },
    { "Default",        1u  },
    { "2x (Heavy)",     2u  },
    { "4x (Storm)",     4u  },
    { "6x (Blizzard)",  6u  },
    { "10x (Whiteout)", 10u },
};
static constexpr int kSnowPresetCount   = (int)(sizeof(kSnowPresets) / sizeof(kSnowPresets[0]));
static constexpr int kSnowPresetDefault = 1; // "Default" (1x)

enum SkyTexMode {
    kSkyTexOriginal = 0, // original starry sky_01_dm.dds (sky ~0.1765, stars ~1.0, black mountains)
    kSkyTexDaytime  = 1, // star-free, sky = 1.0, atmospheric shaded mountains + misty valley
    kSkyTexOvercast = 2, // star-free, sky = 1.0, pale foggy alpine mountains + heavy valley mist
};

struct TimeOfDayPreset {
    const char* label;
    bool        is_default_night;
    SkyTexMode  sky_tex_mode;
    float       ambient0[3];
    float       ambient1[3];
    float       dir_color[3];
    float       dir_yaw_deg;
    float       dir_pitch_deg;
    float       fog_color[3];
    float       fog_depth[2];   // near, range
    float       fog_height[2];  // min, range
    float       sky_horizon[3]; // SkyColors[0]
    float       sky_zenith[3];  // SkyColors[1]
    float       sun_dir[3];     // camera -> sun direction (normalized on apply)
    float       sun_disk[3];    // SkySunColors[0]
    float       sun_halo[3];    // SkySunColors[1]
    float       sun_exp[2];     // disk exp, halo exp
};

static constexpr TimeOfDayPreset kTodPresets[] = {
    {
        "Night (Default)", true, kSkyTexOriginal,
        {0, 0, 0}, {0, 0, 0}, {0, 0, 0}, 0, 0,
        {0, 0, 0}, {0, 0}, {0, 0},
        {0, 0, 0}, {0, 0, 0}, {0, 0, 0}, {0, 0, 0}, {0, 0, 0}, {0, 0}
    },
    {
        "Dawn", false, kSkyTexDaytime,
        { 0.36f, 0.34f, 0.46f }, // cool lavender-blue dawn fill
        { 0.30f, 0.28f, 0.42f },
        { 0.72f, 0.46f, 0.36f }, // warm rose-peach early sun
        80.0f, -26.0f,
        { 0.72f, 0.56f, 0.62f }, // soft misty rose-lavender horizon haze
        { 62.0f, 50.0f }, { -16.0f, 20.0f },
        { 0.96f, 0.62f, 0.54f }, // coral-peach sunrise horizon
        { 0.14f, 0.20f, 0.44f }, // deep morning twilight blue zenith
        { -0.56f, 0.16f, -0.81f },
        { 1.45f, 0.95f, 0.65f },
        { 0.58f, 0.32f, 0.24f },
        { 360.0f, 4.5f }
    },
    {
        "Day", false, kSkyTexDaytime,
        { 0.42f, 0.50f, 0.62f }, // crisp winter sky-blue shadow fill
        { 0.36f, 0.44f, 0.56f },
        { 0.74f, 0.70f, 0.60f }, // warm golden-white alpine winter sun
        105.0f, -52.0f,
        { 0.68f, 0.80f, 0.92f }, // crisp pale icy-blue winter mist
        { 68.0f, 52.0f }, { -18.0f, 22.0f },
        { 0.66f, 0.84f, 0.98f }, // bright clear winter horizon
        { 0.14f, 0.38f, 0.78f }, // clear alpine azure zenith
        { -0.42f, 0.42f, -0.80f },
        { 1.35f, 1.25f, 0.95f },
        { 0.42f, 0.38f, 0.28f },
        { 420.0f, 6.0f }
    },
    {
        "Overcast", false, kSkyTexOvercast,
        { 0.52f, 0.56f, 0.62f }, // soft diffuse winter overcast sky
        { 0.44f, 0.48f, 0.55f },
        { 0.30f, 0.32f, 0.36f }, // subtle filtered sunlight through clouds
        100.0f, -58.0f,
        { 0.68f, 0.73f, 0.79f }, // thick silvery winter snowstorm fog
        { 36.0f, 48.0f }, { -12.0f, 20.0f },
        { 0.76f, 0.80f, 0.85f }, // pale misty silver-blue horizon
        { 0.44f, 0.49f, 0.57f }, // heavy winter cloud deck overhead
        { -0.40f, 0.46f, -0.79f },
        { 0.24f, 0.25f, 0.27f }, // soft veiled bright patch in clouds
        { 0.14f, 0.15f, 0.17f },
        { 18.0f, 2.5f }
    },
    {
        "Golden Hour", false, kSkyTexDaytime,
        { 0.34f, 0.28f, 0.40f }, // cool dusky violet-blue shadows
        { 0.28f, 0.22f, 0.36f },
        { 0.86f, 0.48f, 0.20f }, // rich molten golden-orange sunset light
        120.0f, -22.0f,
        { 0.68f, 0.42f, 0.32f }, // warm golden-amber horizon haze
        { 60.0f, 50.0f }, { -16.0f, 20.0f },
        { 0.98f, 0.48f, 0.22f }, // glowing tangerine-gold sunset horizon
        { 0.10f, 0.14f, 0.36f }, // deep evening twilight indigo zenith
        { -0.46f, 0.13f, -0.88f },
        { 1.60f, 0.96f, 0.42f }, // luminous low setting sun
        { 0.68f, 0.30f, 0.12f }, // wide fiery sunset halo
        { 260.0f, 3.5f }
    },
    {
        "Twilight", false, kSkyTexOriginal,
        { 0.32f, 0.22f, 0.44f }, // velvety violet-blue blue-hour snow
        { 0.24f, 0.15f, 0.36f },
        { 0.58f, 0.32f, 0.42f }, // soft rose-magenta last light
        115.0f, -30.0f,
        { 0.24f, 0.14f, 0.30f }, // deep misty twilight plum
        { 68.0f, 45.0f }, { -15.0f, 19.0f },
        { 2.80f, 1.00f, 2.40f }, // scaled for starry sky_01_dm (~0.1765x sky)
        { 0.18f, 0.12f, 0.55f },
        { -0.47f, 0.10f, -0.88f },
        { 3.60f, 1.80f, 2.60f },
        { 1.50f, 0.55f, 1.20f },
        { 420.0f, 4.0f }
    },
    {
        "Aurora", false, kSkyTexOriginal,
        { 0.14f, 0.42f, 0.38f }, // magical Arctic emerald-teal snow glow
        { 0.08f, 0.28f, 0.32f },
        { 0.22f, 0.54f, 0.42f }, // soft northern lights sheen
        95.0f, -45.0f,
        { 0.04f, 0.16f, 0.18f }, // misty Arctic teal fog
        { 75.0f, 42.0f }, { -15.0f, 18.0f },
        { 0.35f, 3.20f, 2.20f }, // emerald-teal northern lights horizon
        { 0.04f, 0.08f, 0.38f }, // deep starry midnight zenith
        { -0.32f, 0.36f, -0.88f },
        { 0.90f, 3.80f, 2.60f }, // broad glowing aurora curtain
        { 0.35f, 1.60f, 2.20f },
        { 12.0f, 2.5f }
    },
    {
        "Crimson Moon", false, kSkyTexOriginal,
        { 0.34f, 0.14f, 0.18f }, // dramatic ruby-tinted snow shadows
        { 0.24f, 0.08f, 0.14f },
        { 0.66f, 0.24f, 0.18f }, // warm crimson moonlight
        105.0f, -38.0f,
        { 0.18f, 0.05f, 0.07f }, // dark crimson mist
        { 70.0f, 42.0f }, { -15.0f, 18.0f },
        { 2.80f, 0.45f, 0.40f }, // smoldering crimson horizon
        { 0.12f, 0.02f, 0.08f }, // starry deep night zenith
        { -0.46f, 0.22f, -0.86f },
        { 5.00f, 1.10f, 0.60f }, // glowing blood moon disk
        { 2.00f, 0.35f, 0.25f }, // dramatic red lunar halo
        { 360.0f, 5.0f }
    },
};
static constexpr int kTodPresetCount   = (int)(sizeof(kTodPresets) / sizeof(kTodPresets[0]));
static constexpr int kTodPresetDefault = 0; // "Night (Default)"

static std::atomic<bool> g_mod_infinite_jumps{false};
static std::atomic<bool> g_mod_infinite_lives{false};
static std::atomic<bool> g_mod_flying_sleigh{false};
static std::atomic<int>  g_mod_snow_preset{kSnowPresetDefault};
static std::atomic<int>  g_mod_tod_preset{kTodPresetDefault};

// Guest virtual addresses (all called via virtual vtable recomp_icall!)
static constexpr uint32_t kGuestCGameUpdateVA       = 0x00407C10u;
static constexpr uint32_t kGuestApplyEnvironmentVA  = 0x0043B6A0u;
static constexpr uint32_t kGuestSkeletonUpdateVA    = 0x0046D8C0u;

// HUD renders (m_Lives - 1), so 100 in memory displays as 99 on the HUD.
static constexpr uint32_t kInfiniteLivesMemValue = 100u;

// shaderMagic.dll CSMxPtlEmitterTemplate vtable & shared GPU buffer ceiling
static constexpr uint32_t kVtablePtlEmitterTemplate = 0x10091008u;
static constexpr uint32_t kMaxGpuParticlesPerCell   = 2000u; // 0x7D0 quads in shared VB/IB

static RecompFn g_orig_game_update      = nullptr;
static RecompFn g_orig_skeleton_update  = nullptr;

static inline bool is_valid_guest_ptr(uint32_t va) {
    return va >= 0x00100000u && va < 0x7F000000u;
}

@interface SCITModsMenuTarget : NSObject
- (void)toggleInfiniteJumps:(NSMenuItem*)sender;
- (void)toggleInfiniteLives:(NSMenuItem*)sender;
- (void)toggleFlyingSleigh:(NSMenuItem*)sender;
- (void)selectSnowPreset:(NSMenuItem*)sender;
- (void)selectTodPreset:(NSMenuItem*)sender;
@end

@implementation SCITModsMenuTarget

- (void)toggleInfiniteJumps:(NSMenuItem*)sender {
    bool enabled = !g_mod_infinite_jumps.load(std::memory_order_relaxed);
    g_mod_infinite_jumps.store(enabled, std::memory_order_relaxed);
    sender.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    std::printf("[mods] Infinite Jumps: %s\n", enabled ? "ON" : "OFF");
}

- (void)toggleInfiniteLives:(NSMenuItem*)sender {
    bool enabled = !g_mod_infinite_lives.load(std::memory_order_relaxed);
    g_mod_infinite_lives.store(enabled, std::memory_order_relaxed);
    sender.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    std::printf("[mods] Infinite Lives: %s\n", enabled ? "ON" : "OFF");
}

- (void)toggleFlyingSleigh:(NSMenuItem*)sender {
    bool enabled = !g_mod_flying_sleigh.load(std::memory_order_relaxed);
    g_mod_flying_sleigh.store(enabled, std::memory_order_relaxed);
    sender.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    std::printf("[mods] Flying Sleigh: %s\n", enabled ? "ON" : "OFF");
}

- (void)selectSnowPreset:(NSMenuItem*)sender {
    int idx = (int)sender.tag;
    if (idx < 0 || idx >= kSnowPresetCount) return;
    g_mod_snow_preset.store(idx, std::memory_order_relaxed);
    for (NSMenuItem* item in [sender.menu itemArray]) {
        item.state = (item == sender) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    std::printf("[mods] Snow: %s (%ux)\n", kSnowPresets[idx].label, kSnowPresets[idx].multiplier);
}

- (void)selectTodPreset:(NSMenuItem*)sender {
    int idx = (int)sender.tag;
    if (idx < 0 || idx >= kTodPresetCount) return;
    g_mod_tod_preset.store(idx, std::memory_order_relaxed);
    for (NSMenuItem* item in [sender.menu itemArray]) {
        item.state = (item == sender) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    std::printf("[mods] Time of Day: %s\n", kTodPresets[idx].label);
}

@end

// Strong global reference under ARC so the menu target stays alive for the app lifetime.
static SCITModsMenuTarget* g_mods_menu_target = nil;

static void install_mods_menu_on_main_thread() {
    static bool s_installed = false;
    if (s_installed) return;

    [NSApplication sharedApplication];
    NSMenu* mainMenu = [NSApp mainMenu];
    if (!mainMenu) {
        mainMenu = [[NSMenu alloc] initWithTitle:@""];
        [NSApp setMainMenu:mainMenu];
    }

    // Avoid duplicate "Mods" menus if somehow called again.
    for (NSMenuItem* existing in [mainMenu itemArray]) {
        if ([[existing title] isEqualToString:@"Mods"]) {
            s_installed = true;
            return;
        }
    }

    if (!g_mods_menu_target) {
        g_mods_menu_target = [[SCITModsMenuTarget alloc] init];
    }

    NSMenu* modsMenu = [[NSMenu alloc] initWithTitle:@"Mods"];
    [modsMenu setAutoenablesItems:NO];

    NSMenuItem* infJumpsItem = [[NSMenuItem alloc] initWithTitle:@"Infinite Jumps"
                                                          action:@selector(toggleInfiniteJumps:)
                                                   keyEquivalent:@""];
    infJumpsItem.target = g_mods_menu_target;
    infJumpsItem.state = g_mod_infinite_jumps.load(std::memory_order_relaxed)
                             ? NSControlStateValueOn
                             : NSControlStateValueOff;
    infJumpsItem.enabled = YES;
    [modsMenu addItem:infJumpsItem];

    NSMenuItem* infLivesItem = [[NSMenuItem alloc] initWithTitle:@"Infinite Lives"
                                                          action:@selector(toggleInfiniteLives:)
                                                   keyEquivalent:@""];
    infLivesItem.target = g_mods_menu_target;
    infLivesItem.state = g_mod_infinite_lives.load(std::memory_order_relaxed)
                             ? NSControlStateValueOn
                             : NSControlStateValueOff;
    infLivesItem.enabled = YES;
    [modsMenu addItem:infLivesItem];

    NSMenuItem* sleighItem = [[NSMenuItem alloc] initWithTitle:@"Flying Sleigh (Hold Shift in Air)"
                                                        action:@selector(toggleFlyingSleigh:)
                                                 keyEquivalent:@""];
    sleighItem.target = g_mods_menu_target;
    sleighItem.state = g_mod_flying_sleigh.load(std::memory_order_relaxed)
                           ? NSControlStateValueOn
                           : NSControlStateValueOff;
    sleighItem.enabled = YES;
    [modsMenu addItem:sleighItem];

    [modsMenu addItem:[NSMenuItem separatorItem]];

    NSMenu* snowSubmenu = [[NSMenu alloc] initWithTitle:@"Snow"];
    [snowSubmenu setAutoenablesItems:NO];
    int curSnow = g_mod_snow_preset.load(std::memory_order_relaxed);
    for (int i = 0; i < kSnowPresetCount; i++) {
        NSString* title = [NSString stringWithUTF8String:kSnowPresets[i].label];
        NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:title
                                                      action:@selector(selectSnowPreset:)
                                               keyEquivalent:@""];
        item.target = g_mods_menu_target;
        item.tag = i;
        item.state = (i == curSnow) ? NSControlStateValueOn : NSControlStateValueOff;
        item.enabled = YES;
        [snowSubmenu addItem:item];
    }
    NSMenuItem* snowMenuItem = [[NSMenuItem alloc] initWithTitle:@"Snow"
                                                          action:nil
                                                   keyEquivalent:@""];
    [snowMenuItem setSubmenu:snowSubmenu];
    snowMenuItem.enabled = YES;
    [modsMenu addItem:snowMenuItem];

    NSMenu* todSubmenu = [[NSMenu alloc] initWithTitle:@"Time of Day"];
    [todSubmenu setAutoenablesItems:NO];
    int curTod = g_mod_tod_preset.load(std::memory_order_relaxed);
    for (int i = 0; i < kTodPresetCount; i++) {
        NSString* title = [NSString stringWithUTF8String:kTodPresets[i].label];
        NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:title
                                                      action:@selector(selectTodPreset:)
                                               keyEquivalent:@""];
        item.target = g_mods_menu_target;
        item.tag = i;
        item.state = (i == curTod) ? NSControlStateValueOn : NSControlStateValueOff;
        item.enabled = YES;
        [todSubmenu addItem:item];
    }
    NSMenuItem* todMenuItem = [[NSMenuItem alloc] initWithTitle:@"Time of Day"
                                                         action:nil
                                                  keyEquivalent:@""];
    [todMenuItem setSubmenu:todSubmenu];
    todMenuItem.enabled = YES;
    [modsMenu addItem:todMenuItem];

    NSMenuItem* modsMenuItem = [[NSMenuItem alloc] initWithTitle:@"Mods"
                                                          action:nil
                                                   keyEquivalent:@""];
    [modsMenuItem setSubmenu:modsMenu];

    NSInteger insertIndex = ([mainMenu numberOfItems] >= 1) ? 1 : 0;
    [mainMenu insertItem:modsMenuItem atIndex:insertIndex];
    s_installed = true;
    std::printf("[mods] Installed macOS Mods menu (Infinite Jumps=OFF, Infinite Lives=OFF, Flying Sleigh=OFF, Snow=Default, Time of Day=Night)\n");
}

void mods_install_macos_menu() {
    if ([NSThread isMainThread]) {
        install_mods_menu_on_main_thread();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            install_mods_menu_on_main_thread();
        });
    }
}

// Locate snow_01.fxt's GPU CSMxPtlEmitterTemplate via CGame -> CLevel -> CSnowField -> SnowCell.
static uint32_t find_snow_emitter_template(uint32_t game) {
    if (!is_valid_guest_ptr(game)) return 0u;
    uint32_t level = MEM32(game + 0x1C0u);
    if (!is_valid_guest_ptr(level)) return 0u;
    uint32_t snowfield = MEM32(level + 0x64u);
    if (!is_valid_guest_ptr(snowfield)) return 0u;

    uint32_t cells_begin = MEM32(snowfield + 0x34u);
    uint32_t cells_end   = MEM32(snowfield + 0x38u);
    if (!is_valid_guest_ptr(cells_begin) || cells_end <= cells_begin) return 0u;
    uint32_t bytes = cells_end - cells_begin;
    if (bytes > 4096u * 0x14u) return 0u;

    for (uint32_t cell = cells_begin; cell + 0x14u <= cells_end; cell += 0x14u) {
        uint32_t inst = MEM32(cell + 0x0Cu);
        if (!is_valid_guest_ptr(inst)) continue;
        uint32_t node = MEM32(inst + 0x10u);
        if (!is_valid_guest_ptr(node)) continue;
        uint32_t eft_tmpl = MEM32(node + 0x1Cu);
        if (!is_valid_guest_ptr(eft_tmpl)) continue;
        uint32_t smx_tmpl = MEM32(eft_tmpl + 0x08u);
        if (!is_valid_guest_ptr(smx_tmpl)) continue;

        uint32_t elems_begin = MEM32(smx_tmpl + 0x04u);
        uint32_t elems_end   = MEM32(smx_tmpl + 0x08u);
        if (!is_valid_guest_ptr(elems_begin) || elems_end <= elems_begin) continue;
        if (elems_end - elems_begin > 64u * 4u) continue;

        for (uint32_t p = elems_begin; p + 4u <= elems_end; p += 4u) {
            uint32_t elem_tmpl = MEM32(p);
            if (!is_valid_guest_ptr(elem_tmpl)) continue;
            // Verify CSMxPtlEmitterTemplate vtable and GPU vertex-shader mode (bit 4 of +0x2C).
            if (MEM32(elem_tmpl) == kVtablePtlEmitterTemplate &&
                (MEM32(elem_tmpl + 0x2Cu) & 0x10u) != 0u) {
                return elem_tmpl;
            }
        }
    }
    return 0u;
}

static void apply_snow_mod(uint32_t game) {
    static uint32_t s_snow_tmpl_va           = 0u;
    static uint32_t s_snow_default_particles = 200u;

    uint32_t snow_tmpl = find_snow_emitter_template(game);
    if (!snow_tmpl) return;

    if (snow_tmpl != s_snow_tmpl_va) {
        uint32_t orig = MEM32(snow_tmpl + 0x0F0u);
        if (orig == 0u || orig > kMaxGpuParticlesPerCell) orig = 200u;
        s_snow_tmpl_va = snow_tmpl;
        s_snow_default_particles = orig;
        std::printf("[mods] Found snow emitter template @ 0x%08X (default=%u particles/cell, max=%u)\n",
                    snow_tmpl, orig, kMaxGpuParticlesPerCell);
    }

    int idx = g_mod_snow_preset.load(std::memory_order_relaxed);
    if (idx < 0 || idx >= kSnowPresetCount) idx = kSnowPresetDefault;
    uint32_t mult = kSnowPresets[idx].multiplier;

    uint32_t target = s_snow_default_particles * mult;
    if (target > kMaxGpuParticlesPerCell) target = kMaxGpuParticlesPerCell;

    if (MEM32(snow_tmpl + 0x0F0u) != target) {
        MEM32(snow_tmpl + 0x0F0u) = target;
        MEM32(snow_tmpl + 0x090u) = target * 2u;
    }
}

// ============================================================================
// Time of Day: CLevel::env snapshot, live renderer update, & star-free sky tex
// ============================================================================

struct EnvSnapshot {
    float   ambient0[3];
    float   ambient1[3];
    float   dir_color[3];
    float   dir_angles[2];
    uint8_t fog_enabled;
    float   fog_color[3];
    float   fog_depth[2];
    float   fog_height[2];
    float   sky_horizon[3];
    float   sky_zenith[3];
    float   sun_disk[3];
    float   sun_halo[3];
    float   sun_exp[2];
    float   sun_dir[3];
};

static inline void read_f32_arr(uint32_t va, float* out, int n) {
    for (int i = 0; i < n; i++) out[i] = MEMF32(va + (uint32_t)(i * 4));
}

static inline void write_f32_arr(uint32_t va, const float* in, int n) {
    for (int i = 0; i < n; i++) MEMF32(va + (uint32_t)(i * 4)) = in[i];
}

static EnvSnapshot read_env_snapshot(uint32_t env_va) {
    EnvSnapshot s{};
    read_f32_arr(env_va + 0x00u, s.ambient0,    3);
    read_f32_arr(env_va + 0x0Cu, s.ambient1,    3);
    read_f32_arr(env_va + 0x30u, s.dir_color,   3);
    read_f32_arr(env_va + 0x3Cu, s.dir_angles,  2);
    s.fog_enabled = MEM8(env_va + 0x44u);
    read_f32_arr(env_va + 0x48u, s.fog_color,   3);
    read_f32_arr(env_va + 0x54u, s.fog_depth,   2);
    read_f32_arr(env_va + 0x5Cu, s.fog_height,  2);
    read_f32_arr(env_va + 0x80u, s.sky_horizon, 3);
    read_f32_arr(env_va + 0x8Cu, s.sky_zenith,  3);
    read_f32_arr(env_va + 0xA4u, s.sun_disk,    3);
    read_f32_arr(env_va + 0xB0u, s.sun_halo,    3);
    read_f32_arr(env_va + 0xBCu, s.sun_exp,     2);
    read_f32_arr(env_va + 0xC4u, s.sun_dir,     3);
    return s;
}

static void write_env_snapshot(uint32_t env_va, const EnvSnapshot& s) {
    write_f32_arr(env_va + 0x00u, s.ambient0,    3);
    write_f32_arr(env_va + 0x0Cu, s.ambient1,    3);
    write_f32_arr(env_va + 0x30u, s.dir_color,   3);
    write_f32_arr(env_va + 0x3Cu, s.dir_angles,  2);
    MEM8(env_va + 0x44u) = s.fog_enabled;
    write_f32_arr(env_va + 0x48u, s.fog_color,   3);
    write_f32_arr(env_va + 0x54u, s.fog_depth,   2);
    write_f32_arr(env_va + 0x5Cu, s.fog_height,  2);
    write_f32_arr(env_va + 0x80u, s.sky_horizon, 3);
    write_f32_arr(env_va + 0x8Cu, s.sky_zenith,  3);
    write_f32_arr(env_va + 0xA4u, s.sun_disk,    3);
    write_f32_arr(env_va + 0xB0u, s.sun_halo,    3);
    write_f32_arr(env_va + 0xBCu, s.sun_exp,     2);
    write_f32_arr(env_va + 0xC4u, s.sun_dir,     3);
}

static bool env_snapshots_equal(const EnvSnapshot& a, const EnvSnapshot& b) {
    return std::memcmp(&a, &b, sizeof(EnvSnapshot)) == 0;
}

static EnvSnapshot build_preset_env(const TimeOfDayPreset& p) {
    static constexpr float kDeg2Rad = 0.017453292519943295f;
    EnvSnapshot s{};
    for (int i = 0; i < 3; i++) {
        s.ambient0[i]    = p.ambient0[i];
        s.ambient1[i]    = p.ambient1[i];
        s.dir_color[i]   = p.dir_color[i];
        s.fog_color[i]   = p.fog_color[i];
        s.sky_horizon[i] = p.sky_horizon[i];
        s.sky_zenith[i]  = p.sky_zenith[i];
        s.sun_disk[i]    = p.sun_disk[i];
        s.sun_halo[i]    = p.sun_halo[i];
    }
    s.dir_angles[0] = p.dir_yaw_deg * kDeg2Rad;
    s.dir_angles[1] = p.dir_pitch_deg * kDeg2Rad;
    s.fog_enabled   = 1u;
    s.fog_depth[0]  = p.fog_depth[0];
    s.fog_depth[1]  = p.fog_depth[1];
    s.fog_height[0] = p.fog_height[0];
    s.fog_height[1] = p.fog_height[1];
    s.sun_exp[0]    = p.sun_exp[0];
    s.sun_exp[1]    = p.sun_exp[1];

    float len = std::sqrt(p.sun_dir[0] * p.sun_dir[0] +
                          p.sun_dir[1] * p.sun_dir[1] +
                          p.sun_dir[2] * p.sun_dir[2]);
    if (len < 1e-5f) len = 1.0f;
    s.sun_dir[0] = p.sun_dir[0] / len;
    s.sun_dir[1] = p.sun_dir[1] / len;
    s.sun_dir[2] = p.sun_dir[2] / len;
    return s;
}

static inline uint8_t rgb565_luma(uint16_t c) {
    uint8_t r5 = (uint8_t)((c >> 11) & 0x1Fu);
    uint8_t g6 = (uint8_t)((c >> 5) & 0x3Fu);
    uint8_t b5 = (uint8_t)(c & 0x1Fu);
    uint8_t r  = (uint8_t)((r5 << 3) | (r5 >> 2));
    uint8_t g  = (uint8_t)((g6 << 2) | (g6 >> 4));
    uint8_t b  = (uint8_t)((b5 << 3) | (b5 >> 2));
    return (uint8_t)(((int)r + 2 * (int)g + (int)b) / 4);
}

// Build a star-free BGRA8Unorm skydome texture from sky_01_dm.dds:
// - Clamps all white star pixels (> 45/255) down to uniform sky (1.0)
// - Preserves the crisp anti-aliased distant mountain ridge silhouette
// - Gently lifts the mountain silhouette & fades the lower valley into haze
static id<MTLTexture> build_starfree_sky_texture(id<MTLTexture> orig_tex,
                                                 float mtn_ridge,
                                                 float mtn_valley) {
    if (!orig_tex || orig_tex.textureType != MTLTextureType2D) return nil;
    uint32_t src_w = (uint32_t)orig_tex.width;
    uint32_t src_h = (uint32_t)orig_tex.height;
    if (src_w < 8u || src_h < 8u) return nil;

    // Decode source luminance into a 1-byte-per-pixel array (stars already clamped <= 45).
    std::vector<uint8_t> src_luma((size_t)src_w * src_h, 45u);
    if (orig_tex.pixelFormat == MTLPixelFormatBC1_RGBA) {
        uint32_t bw = (src_w + 3u) / 4u;
        uint32_t bh = (src_h + 3u) / 4u;
        uint32_t row_bytes = bw * 8u;
        std::vector<uint8_t> bc1((size_t)row_bytes * bh);
        [orig_tex getBytes:bc1.data()
               bytesPerRow:row_bytes
                fromRegion:MTLRegionMake2D(0, 0, src_w, src_h)
               mipmapLevel:0];

        for (uint32_t by = 0; by < bh; by++) {
            for (uint32_t bx = 0; bx < bw; bx++) {
                const uint8_t* blk = bc1.data() + (size_t)by * row_bytes + (size_t)bx * 8u;
                uint16_t c0 = (uint16_t)(blk[0] | (blk[1] << 8));
                uint16_t c1 = (uint16_t)(blk[2] | (blk[3] << 8));
                uint32_t bits = (uint32_t)blk[4] | ((uint32_t)blk[5] << 8) |
                                ((uint32_t)blk[6] << 16) | ((uint32_t)blk[7] << 24);
                uint8_t l0 = rgb565_luma(c0);
                uint8_t l1 = rgb565_luma(c1);
                uint8_t pal[4];
                pal[0] = l0;
                pal[1] = l1;
                if (c0 > c1) {
                    pal[2] = (uint8_t)((2 * (int)l0 + (int)l1 + 1) / 3);
                    pal[3] = (uint8_t)(((int)l0 + 2 * (int)l1 + 1) / 3);
                } else {
                    pal[2] = (uint8_t)(((int)l0 + (int)l1) / 2);
                    pal[3] = 0u;
                }
                for (uint32_t py = 0; py < 4u; py++) {
                    uint32_t y = by * 4u + py;
                    if (y >= src_h) continue;
                    for (uint32_t px = 0; px < 4u; px++) {
                        uint32_t x = bx * 4u + px;
                        if (x >= src_w) continue;
                        uint8_t idx = (uint8_t)((bits >> (2u * (py * 4u + px))) & 3u);
                        uint8_t lv = pal[idx];
                        src_luma[(size_t)y * src_w + x] = (lv > 45u) ? 45u : lv;
                    }
                }
            }
        }
    } else if (orig_tex.pixelFormat == MTLPixelFormatBGRA8Unorm ||
               orig_tex.pixelFormat == MTLPixelFormatRGBA8Unorm) {
        std::vector<uint8_t> rgba((size_t)src_w * src_h * 4u);
        [orig_tex getBytes:rgba.data()
               bytesPerRow:src_w * 4u
                fromRegion:MTLRegionMake2D(0, 0, src_w, src_h)
               mipmapLevel:0];
        for (size_t i = 0; i < (size_t)src_w * src_h; i++) {
            uint8_t lv = (uint8_t)(((int)rgba[i * 4 + 0] + 2 * (int)rgba[i * 4 + 1] + (int)rgba[i * 4 + 2]) / 4);
            src_luma[i] = (lv > 45u) ? 45u : lv;
        }
    } else {
        return nil;
    }

    // Downsample 2x2 if >= 2048 wide (4096x1024 -> 2048x512) for smooth anti-aliased peaks.
    uint32_t scale = (src_w >= 2048u && src_h >= 512u) ? 2u : 1u;
    uint32_t dst_w = src_w / scale;
    uint32_t dst_h = src_h / scale;

    uint32_t mip_levels = 1u;
    uint32_t max_dim = std::max(dst_w, dst_h);
    while ((max_dim >> mip_levels) > 0u) mip_levels++;

    MTLTextureDescriptor* desc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                           width:dst_w
                                                          height:dst_h
                                                       mipmapped:YES];
    desc.mipmapLevelCount = mip_levels;
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;

    id<MTLTexture> new_tex = [orig_tex.device newTextureWithDescriptor:desc];
    if (!new_tex) return nil;

    std::vector<uint8_t> mip_cur((size_t)dst_w * dst_h * 4u);
    for (uint32_t y = 0; y < dst_h; y++) {
        float v = (dst_h > 1u) ? ((float)y / (float)(dst_h - 1u)) : 0.0f;
        float valley_t = std::clamp((v - 0.84f) / 0.14f, 0.0f, 1.0f);
        valley_t = valley_t * valley_t * (3.0f - 2.0f * valley_t);
        float mtn_val = mtn_ridge + (mtn_valley - mtn_ridge) * valley_t;

        for (uint32_t x = 0; x < dst_w; x++) {
            int sum = 0;
            for (uint32_t dy = 0; dy < scale; dy++) {
                for (uint32_t dx = 0; dx < scale; dx++) {
                    sum += src_luma[(size_t)(y * scale + dy) * src_w + (x * scale + dx)];
                }
            }
            float l_avg = (float)sum / (float)(scale * scale);
            float sky_mask = std::clamp(l_avg / 45.0f, 0.0f, 1.0f);
            float out_f = mtn_val + (1.0f - mtn_val) * sky_mask;
            uint8_t px = (uint8_t)std::clamp((int)std::lroundf(out_f * 255.0f), 0, 255);
            size_t o = ((size_t)y * dst_w + x) * 4u;
            mip_cur[o + 0] = px;
            mip_cur[o + 1] = px;
            mip_cur[o + 2] = px;
            mip_cur[o + 3] = 255u;
        }
    }

    // Upload mip 0 and generate box-filtered mip chain on CPU.
    uint32_t mw = dst_w, mh = dst_h;
    for (uint32_t lv = 0; lv < mip_levels; lv++) {
        [new_tex replaceRegion:MTLRegionMake2D(0, 0, mw, mh)
                   mipmapLevel:lv
                     withBytes:mip_cur.data()
                   bytesPerRow:mw * 4u];
        if (lv + 1u >= mip_levels) break;
        uint32_t nw = std::max(1u, mw / 2u);
        uint32_t nh = std::max(1u, mh / 2u);
        std::vector<uint8_t> mip_next((size_t)nw * nh * 4u);
        for (uint32_t y = 0; y < nh; y++) {
            uint32_t y0 = std::min(mh - 1u, y * 2u);
            uint32_t y1 = std::min(mh - 1u, y * 2u + 1u);
            for (uint32_t x = 0; x < nw; x++) {
                uint32_t x0 = std::min(mw - 1u, x * 2u);
                uint32_t x1 = std::min(mw - 1u, x * 2u + 1u);
                const uint8_t* p00 = &mip_cur[((size_t)y0 * mw + x0) * 4u];
                const uint8_t* p10 = &mip_cur[((size_t)y0 * mw + x1) * 4u];
                const uint8_t* p01 = &mip_cur[((size_t)y1 * mw + x0) * 4u];
                const uint8_t* p11 = &mip_cur[((size_t)y1 * mw + x1) * 4u];
                uint8_t* dst = &mip_next[((size_t)y * nw + x) * 4u];
                for (int c = 0; c < 4; c++) {
                    dst[c] = (uint8_t)(((int)p00[c] + p10[c] + p01[c] + p11[c] + 2) / 4);
                }
            }
        }
        mip_cur.swap(mip_next);
        mw = nw;
        mh = nh;
    }

    return new_tex;
}

// Resolve an engine texture ID (from CTextureWrapper::id) to its IDirect3DTexture9* COM VA
// via the engine's D3D9 TextureManager singleton (0x007725E4, see sub_004DC900).
static uint32_t resolve_engine_texture_com_va(uint32_t tex_id) {
    uint32_t tex_mgr = MEM32(0x007725E4u);
    if (!is_valid_guest_ptr(tex_mgr)) return 0u;
    uint32_t tex_table = MEM32(tex_mgr + 0x214u);
    if (!is_valid_guest_ptr(tex_table)) return 0u;
    uint32_t max_id = MEM32(tex_table + 0x0Cu);
    if (tex_id > max_id) return 0u;
    uint32_t entries_base = MEM32(tex_table);
    if (!is_valid_guest_ptr(entries_base)) return 0u;

    uint32_t entry = entries_base + tex_id * 0x60u;
    if (MEM8(entry + 0x5Cu) == 0u) return 0u;

    uint32_t kind = MEM32(entry + 0x2Cu);
    uint32_t com_va = 0u;
    switch (kind) {
        case 0u: com_va = MEM32(entry + 0x00u); break;
        case 1u: com_va = MEM32(entry + 0x04u); break;
        case 2u: com_va = MEM32(entry + 0x0Cu); break;
        case 3u: com_va = MEM32(entry + 0x08u); break;
        default: return 0u;
    }
    // COM objects live in the runtime's 0x7E000000..0x7F800000 allocation range.
    if (com_va < 0x7E000000u || com_va >= 0x7F800000u) return 0u;
    return com_va;
}

static void apply_skydome_texture_mode(uint32_t renderer, SkyTexMode mode) {
    static uint32_t       s_tracked_tex_va = 0u;
    static id<MTLTexture> s_orig_sky_tex   = nil;
    static id<MTLTexture> s_day_sky_tex    = nil;
    static id<MTLTexture> s_overcast_tex   = nil;

    uint32_t skydome = MEM32(renderer + 0x17Cu);
    if (!is_valid_guest_ptr(skydome)) return;
    uint32_t tex_wrapper = MEM32(skydome + 0xA0u);
    if (!is_valid_guest_ptr(tex_wrapper)) return;
    uint32_t tex_id = MEM32(tex_wrapper + 0x04u);
    uint32_t d3d9_tex_va = resolve_engine_texture_com_va(tex_id);
    if (d3d9_tex_va == 0u) return;

    D3D9Texture* d3d_tex = (D3D9Texture*)com_get_host_ptr(d3d9_tex_va);
    if (!d3d_tex) return;

    if (d3d9_tex_va != s_tracked_tex_va) {
        s_tracked_tex_va = d3d9_tex_va;
        s_orig_sky_tex   = d3d_tex->mtl_tex;
        s_day_sky_tex    = nil;
        s_overcast_tex   = nil;
        std::printf("[mods] Tracked skydome texture id=%u @ COM 0x%08X (%ux%u, fmt=0x%08X)\n",
                    tex_id, d3d9_tex_va, d3d_tex->width, d3d_tex->height, d3d_tex->format);
    }
    if (!s_orig_sky_tex) return;

    if (mode == kSkyTexOriginal) {
        if (s_orig_sky_tex && d3d_tex->mtl_tex != s_orig_sky_tex) {
            d3d_tex->mtl_tex = s_orig_sky_tex;
        }
    } else if (mode == kSkyTexDaytime) {
        if (!s_day_sky_tex && s_orig_sky_tex) {
            s_day_sky_tex = build_starfree_sky_texture(s_orig_sky_tex, 0.36f, 0.78f);
        }
        if (s_day_sky_tex && d3d_tex->mtl_tex != s_day_sky_tex) {
            d3d_tex->mtl_tex = s_day_sky_tex;
        }
    } else if (mode == kSkyTexOvercast) {
        if (!s_overcast_tex && s_orig_sky_tex) {
            s_overcast_tex = build_starfree_sky_texture(s_orig_sky_tex, 0.58f, 0.88f);
        }
        if (s_overcast_tex && d3d_tex->mtl_tex != s_overcast_tex) {
            d3d_tex->mtl_tex = s_overcast_tex;
        }
    }
}

static void invoke_apply_environment(CpuCtx* ctx, uint32_t env_va, uint32_t renderer_va) {
    CpuCtx saved = *ctx;
    ctx->edi = env_va;
    push32(ctx, renderer_va);
    push32(ctx, 0x00000000u); // dummy return VA; sub_0043B6A0 cleans 8 bytes (ret + arg)
    recomp_icall(ctx, kGuestApplyEnvironmentVA);
    *ctx = saved;
}

static void apply_time_of_day_mod(CpuCtx* ctx, uint32_t game) {
    static uint32_t    s_tracked_level_va = 0u;
    static int         s_applied_preset   = kTodPresetDefault;
    static bool        s_have_night_snap  = false;
    static EnvSnapshot s_saved_night_env{};
    static EnvSnapshot s_last_written_env{};

    if (!is_valid_guest_ptr(game)) return;
    uint32_t renderer = MEM32(game + 0x1BCu);
    uint32_t level    = MEM32(game + 0x1C0u);
    if (!is_valid_guest_ptr(renderer) || !is_valid_guest_ptr(level)) return;

    // Ensure renderer subsystems used by sub_0043B6A0 are initialized.
    if (!is_valid_guest_ptr(MEM32(renderer + 0x04u)) ||
        !is_valid_guest_ptr(MEM32(renderer + 0x0Cu)) ||
        !is_valid_guest_ptr(MEM32(renderer + 0x174u)) ||
        !is_valid_guest_ptr(MEM32(renderer + 0x17Cu))) {
        return;
    }

    uint32_t env_va = level + 0x68u;
    EnvSnapshot cur_env = read_env_snapshot(env_va);

    // Detect fresh level load / reload (either new CLevel pointer or engine overwrote env).
    bool level_reloaded = (level != s_tracked_level_va) ||
                          (!s_have_night_snap) ||
                          (s_applied_preset != kTodPresetDefault &&
                           !env_snapshots_equal(cur_env, s_last_written_env));
    if (level_reloaded) {
        s_tracked_level_va = level;
        s_saved_night_env  = cur_env;
        s_have_night_snap  = true;
        s_applied_preset   = kTodPresetDefault;
    } else if (s_applied_preset == kTodPresetDefault) {
        // Keep the night snapshot synchronized in case the engine updates env asynchronously.
        s_saved_night_env = cur_env;
    }

    int desired = g_mod_tod_preset.load(std::memory_order_relaxed);
    if (desired < 0 || desired >= kTodPresetCount) desired = kTodPresetDefault;

    // Keep skydome texture in sync (handles device reset / texture recreation too).
    apply_skydome_texture_mode(renderer, kTodPresets[desired].sky_tex_mode);

    if (desired != s_applied_preset) {
        EnvSnapshot target = kTodPresets[desired].is_default_night
                                 ? s_saved_night_env
                                 : build_preset_env(kTodPresets[desired]);
        write_env_snapshot(env_va, target);
        s_last_written_env = target;
        invoke_apply_environment(ctx, env_va, renderer);
        s_applied_preset = desired;
        std::printf("[mods] Applied Time of Day '%s' to level @ 0x%08X\n",
                    kTodPresets[desired].label, level);
    }
}

// ============================================================================
// Flying Sleigh Mod:
//   - Extracts the 5 sleigh mesh components (622 verts / 668 tris) from the
//     user's data_assets_win32.pak (polarbear_01.crf) and its DXT1 texture
//     from data_textures_win32.pak (polar_bear_01_c.dds) at runtime.
//   - Renders the sleigh in Metal locked to Santa's active world matrix with
//     matching level lighting, rim highlight, and fog (including Time of Day).
//   - Holding Left Shift (or gamepad LB/LT) while mid-air summons the sleigh,
//     hovers smoothly, steers with regular arrows/WASD/stick at ~1.75x run
//     speed, climbs with Space (gamepad A), descends with Ctrl (gamepad B) or
//     by releasing Left Shift, and poses Santa's 48-bone Bip01 skeleton sitting
//     on the wooden planks.
// ============================================================================

struct SleighState {
    bool     flying          = false;
    bool     was_flying      = false;
    float    blend           = 0.0f;   // 0..1 smooth pop-in / sitting blend
    float    bank_rad        = 0.0f;   // smooth roll into turns
    float    pitch_rad       = 0.0f;   // smooth nose up/down on climb/accel
    float    bob_phase       = 0.0f;
    float    vx              = 0.0f;
    float    vy              = 0.0f;
    float    vz              = 0.0f;
    float    player_pos[3]   = {0, 0, 0};
    bool     have_player_pos = false;
    uint32_t active_level_va = 0u;

    // Active level lighting & fog snapshot for matching Metal sleigh shading
    float    ambient0[3]     = {0.25f, 0.28f, 0.36f};
    float    ambient1[3]     = {0.15f, 0.18f, 0.26f};
    float    dir_color[3]    = {0.65f, 0.70f, 0.80f};
    float    dir_vec[3]      = {0.4f, 0.75f, 0.5f}; // surface -> light
    float    fog_color[3]    = {0.06f, 0.10f, 0.18f};
    float    fog_depth[2]    = {60.0f, 50.0f};
    float    fog_height[2]   = {-15.0f, 20.0f};
    bool     fog_enabled     = true;

    bool     drawn_this_frame = false;
};

static SleighState g_sleigh;

static inline float sleigh_smoothstep(float t) {
    t = std::clamp(t, 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

// --- Quaternion helpers (Hamilton x, y, z, w) ---
struct Quat4 { float x, y, z, w; };

static inline Quat4 q_norm(Quat4 q) {
    float l = std::sqrt(q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w);
    if (l < 1e-6f) return {0, 0, 0, 1};
    float inv = 1.0f / l;
    return {q.x * inv, q.y * inv, q.z * inv, q.w * inv};
}

static inline Quat4 q_mul(Quat4 a, Quat4 b) {
    return {
        a.w*b.x + a.x*b.w + a.y*b.z - a.z*b.y,
        a.w*b.y - a.x*b.z + a.y*b.w + a.z*b.x,
        a.w*b.z + a.x*b.y - a.y*b.x + a.z*b.w,
        a.w*b.w - a.x*b.x - a.y*b.y - a.z*b.z
    };
}

static inline Quat4 q_axis_angle(float ax, float ay, float az, float rad) {
    float half = rad * 0.5f;
    float s = std::sin(half);
    return {ax * s, ay * s, az * s, std::cos(half)};
}

static inline Quat4 q_slerp(Quat4 a, Quat4 b, float t) {
    float dot = a.x*b.x + a.y*b.y + a.z*b.z + a.w*b.w;
    if (dot < 0.0f) {
        b = {-b.x, -b.y, -b.z, -b.w};
        dot = -dot;
    }
    if (dot > 0.9995f) {
        return q_norm({
            a.x + t * (b.x - a.x),
            a.y + t * (b.y - a.y),
            a.z + t * (b.z - a.z),
            a.w + t * (b.w - a.w)
        });
    }
    float theta = std::acos(std::clamp(dot, -1.0f, 1.0f));
    float s0 = std::sin((1.0f - t) * theta);
    float s1 = std::sin(t * theta);
    float inv_s = 1.0f / std::sin(theta);
    return {
        (a.x * s0 + b.x * s1) * inv_s,
        (a.y * s0 + b.y * s1) * inv_s,
        (a.z * s0 + b.z * s1) * inv_s,
        (a.w * s0 + b.w * s1) * inv_s
    };
}

static inline void apply_bone_rot(uint32_t poses_va, uint32_t bone_idx, Quat4 delta, float weight) {
    uint32_t bva = poses_va + bone_idx * 32u;
    Quat4 orig = {
        MEMF32(bva + 16u),
        MEMF32(bva + 20u),
        MEMF32(bva + 24u),
        MEMF32(bva + 28u)
    };
    Quat4 target = q_norm(q_mul(orig, delta));
    Quat4 out = q_slerp(orig, target, weight);
    MEMF32(bva + 16u) = out.x;
    MEMF32(bva + 20u) = out.y;
    MEMF32(bva + 24u) = out.z;
    MEMF32(bva + 28u) = out.w;
}

// --- Runtime PKBE .pak reader (reads only TOC + requested file slice, never entire 660 MB pak!) ---
static inline uint32_t read_be32(const uint8_t* p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}
static inline uint64_t read_be64(const uint8_t* p) {
    return ((uint64_t)read_be32(p) << 32) | (uint64_t)read_be32(p + 4);
}

static bool extract_file_from_pak(const std::string& pak_path, const char* target_name, std::vector<uint8_t>& out_data) {
    FILE* f = std::fopen(pak_path.c_str(), "rb");
    if (!f) return false;

    uint8_t hdr[16] = {};
    if (std::fread(hdr, 1, 16, f) != 16 || std::memcmp(hdr, "PKBE", 4) != 0) {
        std::fclose(f);
        return false;
    }
    uint64_t toc_sz = read_be64(hdr + 8);
    if (toc_sz < 64 || toc_sz > (16u << 20)) {
        std::fclose(f);
        return false;
    }
    std::vector<uint8_t> toc((size_t)toc_sz);
    fseeko(f, 0, SEEK_SET);
    if (std::fread(toc.data(), 1, (size_t)toc_sz, f) != (size_t)toc_sz) {
        std::fclose(f);
        return false;
    }

    size_t nlen = std::strlen(target_name) + 1u; // includes trailing NUL
    const uint8_t* needle = (const uint8_t*)target_name;
    for (size_t pos = 28; pos + nlen <= toc.size(); pos++) {
        if (std::memcmp(toc.data() + pos, needle, nlen) == 0) {
            uint32_t rec_nlen = read_be32(toc.data() + pos - 28);
            if (rec_nlen != (uint32_t)nlen) continue;
            uint64_t fsz  = read_be64(toc.data() + pos - 24);
            uint64_t foff = read_be64(toc.data() + pos - 16);
            if (fsz == 0 || fsz > (64u << 20)) continue;
            out_data.resize((size_t)fsz);
            if (fseeko(f, (off_t)foff, SEEK_SET) == 0 &&
                std::fread(out_data.data(), 1, (size_t)fsz, f) == (size_t)fsz) {
                std::fclose(f);
                return true;
            }
            break;
        }
    }
    std::fclose(f);
    return false;
}

// --- Metal Sleigh Assets & Renderer ---
struct SleighVertex {
    float px, py, pz;
    float nx, ny, nz;
    float u, v;
};

struct SleighUniforms {
    float world_row0[4];
    float world_row1[4];
    float world_row2[4];
    float vp_row0[4];
    float vp_row1[4];
    float vp_row2[4];
    float vp_row3[4];
    float cam_pos[4];
    float ambient0[4];   // rgb + unused
    float ambient1[4];   // rgb + unused
    float dir_color[4];  // rgb + unused
    float dir_vec[4];    // xyz (toward light) + unused
    float fog_color[4];  // rgb + fog_enabled (0 or 1)
    float fog_params[4]; // depth_near, depth_range, height_min, height_range
    float local_xform[4];// scale, y_off, z_off, pitch_rad
    float local_rot[4];  // bank_rad, 0, 0, 0
};

struct SleighMetalResources {
    bool                        load_attempted = false;
    bool                        ready          = false;
    id<MTLBuffer>               vb             = nil;
    id<MTLBuffer>               ib             = nil;
    uint32_t                    index_count    = 0;
    id<MTLTexture>              tex            = nil;
    id<MTLSamplerState>         sampler        = nil;
    id<MTLDepthStencilState>    dss            = nil;
    id<MTLFunction>             vs_fn          = nil;
    id<MTLFunction>             fs_fn          = nil;
    id<MTLRenderPipelineState>  pso            = nil;
    MTLPixelFormat              pso_color_fmt  = MTLPixelFormatInvalid;
    MTLPixelFormat              pso_depth_fmt  = MTLPixelFormatInvalid;
};

static SleighMetalResources g_sleigh_mtl;

static const char* kSleighMetalShaderSrc = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct SleighVertexIn {
    float3 pos  [[attribute(0)]];
    float3 norm [[attribute(1)]];
    float2 uv   [[attribute(2)]];
};

struct SleighUniforms {
    float4 world_row0;
    float4 world_row1;
    float4 world_row2;
    float4 vp_row0;
    float4 vp_row1;
    float4 vp_row2;
    float4 vp_row3;
    float4 cam_pos;
    float4 ambient0;
    float4 ambient1;
    float4 dir_color;
    float4 dir_vec;
    float4 fog_color;
    float4 fog_params;
    float4 local_xform; // x=scale, y=y_off, z=z_off, w=pitch_rad
    float4 local_rot;   // x=bank_rad
};

struct SleighVSOut {
    float4 position [[position]];
    float3 world_pos;
    float3 world_norm;
    float2 uv;
};

vertex SleighVSOut sleigh_vs(SleighVertexIn vin [[stage_in]],
                             constant SleighUniforms& u [[buffer(21)]]) {
    SleighVSOut vout;
    float sc = u.local_xform.x;
    float pitch = u.local_xform.w;
    float bank  = u.local_rot.x;

    // Local scale
    float3 p = vin.pos * sc;
    float3 n = vin.norm;

    // Local pitch around X (positive pitch = nose -Z tilts up toward +Y)
    float cp = cos(pitch), sp = sin(pitch);
    p = float3(p.x, p.y * cp - p.z * sp, p.y * sp + p.z * cp);
    n = float3(n.x, n.y * cp - n.z * sp, n.y * sp + n.z * cp);

    // Local bank/roll around Z
    float cb = cos(bank), sb = sin(bank);
    p = float3(p.x * cb - p.y * sb, p.x * sb + p.y * cb, p.z);
    n = float3(n.x * cb - n.y * sb, n.x * sb + n.y * cb, n.z);

    // Local offset in Santa's model space
    p.y += u.local_xform.y;
    p.z += u.local_xform.z;

    float4 p4 = float4(p, 1.0f);
    float3 wp = float3(dot(p4, u.world_row0),
                       dot(p4, u.world_row1),
                       dot(p4, u.world_row2));
    float3 wn = normalize(float3(dot(n, u.world_row0.xyz),
                                 dot(n, u.world_row1.xyz),
                                 dot(n, u.world_row2.xyz)));

    float4 wp4 = float4(wp, 1.0f);
    vout.position = float4(dot(wp4, u.vp_row0),
                           dot(wp4, u.vp_row1),
                           dot(wp4, u.vp_row2),
                           dot(wp4, u.vp_row3));
    vout.world_pos  = wp;
    vout.world_norm = wn;
    vout.uv = vin.uv;
    return vout;
}

fragment float4 sleigh_fs(SleighVSOut fin [[stage_in]],
                          constant SleighUniforms& u [[buffer(21)]],
                          texture2d<float> tex [[texture(0)]],
                          sampler samp [[sampler(0)]]) {
    float3 albedo = tex.sample(samp, fin.uv).rgb;
    float3 N = normalize(fin.world_norm);
    float3 L = normalize(u.dir_vec.xyz);
    float3 V = normalize(u.cam_pos.xyz - fin.world_pos);

    float hemi = saturate(N.y * 0.5f + 0.5f);
    float3 amb = mix(u.ambient1.rgb, u.ambient0.rgb, hemi);
    float ndl = max(dot(N, L), 0.0f);
    float3 H = normalize(L + V);
    float spec = pow(max(dot(N, H), 0.0f), 20.0f) * 0.25f;
    float rim  = pow(1.0f - abs(dot(N, V)), 3.0f) * 0.22f;

    float3 col = albedo * (amb * 1.25f + u.dir_color.rgb * (ndl * 1.15f + 0.15f))
               + u.dir_color.rgb * spec
               + float3(0.30f, 0.36f, 0.48f) * rim;

    if (u.fog_color.w > 0.5f) {
        float dist = length(u.cam_pos.xyz - fin.world_pos);
        float f_depth = saturate((dist - u.fog_params.x) / max(1.0f, u.fog_params.y));
        float f_height = saturate((u.fog_params.z - fin.world_pos.y) / max(1.0f, u.fog_params.w));
        float fog = saturate(max(f_depth, f_height));
        col = mix(col, u.fog_color.rgb, fog);
    }

    return float4(col, 1.0f);
}
)MSL";

static bool load_sleigh_metal_assets(id<MTLDevice> mtl_dev) {
    if (g_sleigh_mtl.load_attempted) return g_sleigh_mtl.ready;
    g_sleigh_mtl.load_attempted = true;
    if (!mtl_dev) return false;

    std::string assets_pak = win_path_to_host("data_assets_win32.pak");
    std::string tex_pak    = win_path_to_host("data_textures_win32.pak");

    // 1. Extract polarbear_01.crf and isolate the 5 sleigh connected components
    std::vector<uint8_t> crf;
    if (!extract_file_from_pak(assets_pak, "polarbear_01.crf", crf) || crf.size() < 0x35000) {
        std::fprintf(stderr, "[mods] Sleigh: failed to extract polarbear_01.crf from %s\n", assets_pak.c_str());
        return false;
    }

    // Locate Submesh 1 (body + sleigh: nverts=3550 [0x0DDE], ntris=5884 [0x16FC])
    size_t sub1_off = 0;
    for (size_t i = 0x14; i + 8 < crf.size(); i++) {
        uint32_t v0, v1;
        std::memcpy(&v0, crf.data() + i, 4);
        std::memcpy(&v1, crf.data() + i + 4, 4);
        if (v0 == 3550u && v1 == 5884u) {
            sub1_off = i;
            break;
        }
    }
    if (!sub1_off) {
        std::fprintf(stderr, "[mods] Sleigh: could not locate polarbear_01.crf submesh 1\n");
        return false;
    }

    uint32_t nverts = 3550u, ntris = 5884u;
    size_t idx_off  = sub1_off + 8u;
    size_t vtx_off  = idx_off + (size_t)ntris * 6u + 9u;
    if (vtx_off + (size_t)nverts * 32u > crf.size()) {
        std::fprintf(stderr, "[mods] Sleigh: truncated vertex buffer\n");
        return false;
    }

    const uint16_t* raw_idx = (const uint16_t*)(crf.data() + idx_off);
    std::vector<SleighVertex> all_verts(nverts);
    std::vector<std::vector<uint32_t>> adj(nverts);

    // Quantized position hash for welding coincident vertices across UV seams
    std::unordered_map<uint64_t, uint32_t> weld_first;
    weld_first.reserve(nverts);
    for (uint32_t i = 0; i < nverts; i++) {
        const uint8_t* vp = crf.data() + vtx_off + (size_t)i * 32u;
        float px, py, pz;
        std::memcpy(&px, vp + 0, 4);
        std::memcpy(&py, vp + 4, 4);
        std::memcpy(&pz, vp + 8, 4);
        float nx = ((float)vp[12] - 128.0f) / 127.0f;
        float ny = ((float)vp[13] - 128.0f) / 127.0f;
        float nz = ((float)vp[14] - 128.0f) / 127.0f;
        float nl = std::sqrt(nx*nx + ny*ny + nz*nz);
        if (nl > 1e-4f) { nx /= nl; ny /= nl; nz /= nl; } else { nx = 0; ny = 1; nz = 0; }
        int16_t su = 0, sv = 0;
        std::memcpy(&su, vp + 20, 2);
        std::memcpy(&sv, vp + 22, 2);
        float u = 0.5f + 0.5f * ((float)su / 32767.0f);
        float v = 0.5f + 0.5f * ((float)sv / 32767.0f);
        all_verts[i] = {px, py, pz, nx, ny, nz, u, v};

        int64_t qx = (int64_t)std::llround(px * 200.0f) + 32768;
        int64_t qy = (int64_t)std::llround(py * 200.0f) + 32768;
        int64_t qz = (int64_t)std::llround(pz * 200.0f) + 32768;
        uint64_t key = ((uint64_t)(qx & 0xFFFFF) << 40) | ((uint64_t)(qy & 0xFFFFF) << 20) | (uint64_t)(qz & 0xFFFFF);
        auto it = weld_first.find(key);
        if (it == weld_first.end()) {
            weld_first[key] = i;
        } else {
            adj[it->second].push_back(i);
            adj[i].push_back(it->second);
        }
    }
    for (uint32_t t = 0; t < ntris; t++) {
        uint16_t a = raw_idx[t * 3 + 0];
        uint16_t b = raw_idx[t * 3 + 1];
        uint16_t c = raw_idx[t * 3 + 2];
        if (a < nverts && b < nverts && c < nverts) {
            adj[a].push_back(b); adj[a].push_back(c);
            adj[b].push_back(a); adj[b].push_back(c);
            adj[c].push_back(a); adj[c].push_back(b);
        }
    }

    // BFS connected components; every sleigh piece (2 runners + 3 planks) has max_y < 1.0f,
    // while every polar bear piece has max_y > 1.5f.
    std::vector<uint8_t> visited(nverts, 0);
    std::vector<uint8_t> is_sleigh_vert(nverts, 0);
    for (uint32_t i = 0; i < nverts; i++) {
        if (visited[i]) continue;
        std::vector<uint32_t> comp;
        std::deque<uint32_t> q;
        q.push_back(i);
        visited[i] = 1;
        float max_y = -1e9f;
        while (!q.empty()) {
            uint32_t u = q.front(); q.pop_front();
            comp.push_back(u);
            if (all_verts[u].py > max_y) max_y = all_verts[u].py;
            for (uint32_t w : adj[u]) {
                if (!visited[w]) {
                    visited[w] = 1;
                    q.push_back(w);
                }
            }
        }
        if (max_y < 1.0f) {
            for (uint32_t u : comp) is_sleigh_vert[u] = 1;
        }
    }

    // Compact sleigh vertices & triangles
    std::vector<int32_t> remap(nverts, -1);
    std::vector<SleighVertex> sleigh_verts;
    std::vector<uint16_t> sleigh_idxs;
    sleigh_verts.reserve(700);
    sleigh_idxs.reserve(2100);
    for (uint32_t t = 0; t < ntris; t++) {
        uint16_t a = raw_idx[t * 3 + 0];
        uint16_t b = raw_idx[t * 3 + 1];
        uint16_t c = raw_idx[t * 3 + 2];
        if (a < nverts && b < nverts && c < nverts &&
            is_sleigh_vert[a] && is_sleigh_vert[b] && is_sleigh_vert[c]) {
            uint16_t tri[3] = {a, b, c};
            for (int k = 0; k < 3; k++) {
                uint16_t vi = tri[k];
                if (remap[vi] < 0) {
                    remap[vi] = (int32_t)sleigh_verts.size();
                    sleigh_verts.push_back(all_verts[vi]);
                }
                sleigh_idxs.push_back((uint16_t)remap[vi]);
            }
        }
    }
    if (sleigh_verts.empty() || sleigh_idxs.empty()) {
        std::fprintf(stderr, "[mods] Sleigh: extracted 0 triangles\n");
        return false;
    }

    // 2. Extract polar_bear_01_c.dds (1024x1024 DXT1, 11 mips) directly into Metal BC1 texture
    std::vector<uint8_t> dds;
    if (!extract_file_from_pak(tex_pak, "polar_bear_01_c.dds", dds) ||
        dds.size() < 128 || std::memcmp(dds.data(), "DDS ", 4) != 0 ||
        std::memcmp(dds.data() + 84, "DXT1", 4) != 0) {
        std::fprintf(stderr, "[mods] Sleigh: failed to extract polar_bear_01_c.dds from %s\n", tex_pak.c_str());
        return false;
    }
    uint32_t tex_h = 0, tex_w = 0, tex_mips = 1;
    std::memcpy(&tex_h, dds.data() + 12, 4);
    std::memcpy(&tex_w, dds.data() + 16, 4);
    std::memcpy(&tex_mips, dds.data() + 28, 4);
    if (tex_mips < 1) tex_mips = 1;

    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBC1_RGBA
                                                                                  width:tex_w
                                                                                 height:tex_h
                                                                              mipmapped:(tex_mips > 1)];
    td.mipmapLevelCount = tex_mips;
    td.usage = MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex = [mtl_dev newTextureWithDescriptor:td];
    if (!tex) return false;

    size_t mip_off = 128;
    uint32_t mw = tex_w, mh = tex_h;
    for (uint32_t lvl = 0; lvl < tex_mips; lvl++) {
        uint32_t bx = std::max(1u, (mw + 3u) / 4u);
        uint32_t by = std::max(1u, (mh + 3u) / 4u);
        size_t bpr  = (size_t)bx * 8u;
        size_t msz  = bpr * (size_t)by;
        if (mip_off + msz > dds.size()) break;
        [tex replaceRegion:MTLRegionMake2D(0, 0, mw, mh)
               mipmapLevel:lvl
                 withBytes:(dds.data() + mip_off)
               bytesPerRow:bpr];
        mip_off += msz;
        mw = std::max(1u, mw >> 1);
        mh = std::max(1u, mh >> 1);
    }

    // 3. Create Metal buffers, sampler, depth-stencil state, and shaders
    id<MTLBuffer> vb = [mtl_dev newBufferWithBytes:sleigh_verts.data()
                                            length:sleigh_verts.size() * sizeof(SleighVertex)
                                           options:MTLResourceStorageModeShared];
    id<MTLBuffer> ib = [mtl_dev newBufferWithBytes:sleigh_idxs.data()
                                            length:sleigh_idxs.size() * sizeof(uint16_t)
                                           options:MTLResourceStorageModeShared];
    if (!vb || !ib) return false;

    MTLSamplerDescriptor* sd = [[MTLSamplerDescriptor alloc] init];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.mipFilter = MTLSamplerMipFilterLinear;
    sd.maxAnisotropy = 4;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    id<MTLSamplerState> samp = [mtl_dev newSamplerStateWithDescriptor:sd];

    MTLDepthStencilDescriptor* dsd = [[MTLDepthStencilDescriptor alloc] init];
    dsd.depthCompareFunction = MTLCompareFunctionLessEqual;
    dsd.depthWriteEnabled = YES;
    id<MTLDepthStencilState> dss = [mtl_dev newDepthStencilStateWithDescriptor:dsd];

    NSError* err = nil;
    NSString* src = [NSString stringWithUTF8String:kSleighMetalShaderSrc];
    id<MTLLibrary> lib = [mtl_dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        std::fprintf(stderr, "[mods] Sleigh MSL compile error: %s\n",
                     err ? [[err localizedDescription] UTF8String] : "?");
        return false;
    }
    id<MTLFunction> vs_fn = [lib newFunctionWithName:@"sleigh_vs"];
    id<MTLFunction> fs_fn = [lib newFunctionWithName:@"sleigh_fs"];
    if (!vs_fn || !fs_fn) return false;

    g_sleigh_mtl.vb          = vb;
    g_sleigh_mtl.ib          = ib;
    g_sleigh_mtl.index_count = (uint32_t)sleigh_idxs.size();
    g_sleigh_mtl.tex         = tex;
    g_sleigh_mtl.sampler     = samp;
    g_sleigh_mtl.dss         = dss;
    g_sleigh_mtl.vs_fn       = vs_fn;
    g_sleigh_mtl.fs_fn       = fs_fn;
    g_sleigh_mtl.ready       = true;
    std::printf("[mods] Flying Sleigh ready: extracted %zu verts / %zu tris from polarbear_01.crf + %ux%u DXT1 texture\n",
                sleigh_verts.size(), sleigh_idxs.size() / 3u, tex_w, tex_h);
    return true;
}

static id<MTLRenderPipelineState> ensure_sleigh_pso(id<MTLDevice> mtl_dev,
                                                    MTLPixelFormat color_fmt,
                                                    MTLPixelFormat depth_fmt) {
    if (g_sleigh_mtl.pso &&
        g_sleigh_mtl.pso_color_fmt == color_fmt &&
        g_sleigh_mtl.pso_depth_fmt == depth_fmt) {
        return g_sleigh_mtl.pso;
    }
    MTLVertexDescriptor* vd = [[MTLVertexDescriptor alloc] init];
    vd.attributes[0].format = MTLVertexFormatFloat3;
    vd.attributes[0].offset = 0;
    vd.attributes[0].bufferIndex = 20;
    vd.attributes[1].format = MTLVertexFormatFloat3;
    vd.attributes[1].offset = 12;
    vd.attributes[1].bufferIndex = 20;
    vd.attributes[2].format = MTLVertexFormatFloat2;
    vd.attributes[2].offset = 24;
    vd.attributes[2].bufferIndex = 20;
    vd.layouts[20].stride = sizeof(SleighVertex);
    vd.layouts[20].stepFunction = MTLVertexStepFunctionPerVertex;

    MTLRenderPipelineDescriptor* pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction = g_sleigh_mtl.vs_fn;
    pd.fragmentFunction = g_sleigh_mtl.fs_fn;
    pd.vertexDescriptor = vd;
    pd.colorAttachments[0].pixelFormat = color_fmt;
    pd.depthAttachmentPixelFormat = depth_fmt;
    if (depth_fmt == MTLPixelFormatDepth32Float_Stencil8 ||
        (int)depth_fmt == 255 /* Depth24Unorm_Stencil8 */) {
        pd.stencilAttachmentPixelFormat = depth_fmt;
    }
    NSError* err = nil;
    id<MTLRenderPipelineState> pso = [mtl_dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pso) {
        std::fprintf(stderr, "[mods] Sleigh PSO error: %s\n",
                     err ? [[err localizedDescription] UTF8String] : "?");
        return nil;
    }
    g_sleigh_mtl.pso = pso;
    g_sleigh_mtl.pso_color_fmt = color_fmt;
    g_sleigh_mtl.pso_depth_fmt = depth_fmt;
    return pso;
}

void mods_sleigh_on_frame_begin() {
    g_sleigh.drawn_this_frame = false;
}

void mods_sleigh_on_draw_indexed(id<MTLDevice> mtl_dev,
                                 id<MTLRenderCommandEncoder> enc,
                                 MTLPixelFormat color_fmt,
                                 MTLPixelFormat depth_fmt,
                                 uint32_t rt_w, uint32_t rt_h,
                                 uint32_t bb_w, uint32_t bb_h,
                                 bool has_depth,
                                 uint32_t vs_max_const_f,
                                 const float* vs_const_f,
                                 bool& out_state_clobbered) {
    // Fast-path exit when sleigh is not visible (1 branch when mod is OFF!)
    if (__builtin_expect(g_sleigh.blend <= 0.001f || g_sleigh.drawn_this_frame, 1)) return;
    if (!has_depth || !g_sleigh.have_player_pos || !vs_const_f) return;
    if (rt_w != bb_w || rt_h != bb_h) return; // main 3D color pass only
    if (vs_max_const_f < 64u) return;         // skinned character shaders only

    // Match Santa's exact world matrix (c[0..2].w = world translation)
    float wx = vs_const_f[0 * 4 + 3];
    float wy = vs_const_f[1 * 4 + 3];
    float wz = vs_const_f[2 * 4 + 3];
    float dx = wx - g_sleigh.player_pos[0];
    float dy = wy - g_sleigh.player_pos[1];
    float dz = wz - g_sleigh.player_pos[2];
    if (dx*dx + dz*dz > 0.45f * 0.45f || std::fabs(dy) > 1.6f) return;

    // Sanity check 3x3 scale of Santa's world matrix
    float sx = std::sqrt(vs_const_f[0]*vs_const_f[0] + vs_const_f[1]*vs_const_f[1] + vs_const_f[2]*vs_const_f[2]);
    if (sx < 0.2f || sx > 5.0f) return;

    if (!load_sleigh_metal_assets(mtl_dev)) return;
    id<MTLRenderPipelineState> pso = ensure_sleigh_pso(mtl_dev, color_fmt, depth_fmt);
    if (!pso) return;

    float w = sleigh_smoothstep(g_sleigh.blend);
    float pop_scale = 0.62f * (0.45f + 0.55f * w);
    float bob = std::sin(g_sleigh.bob_phase) * 0.03f * w;

    SleighUniforms u = {};
    std::memcpy(u.world_row0, &vs_const_f[0 * 4], 16);
    std::memcpy(u.world_row1, &vs_const_f[1 * 4], 16);
    std::memcpy(u.world_row2, &vs_const_f[2 * 4], 16);
    std::memcpy(u.vp_row0,    &vs_const_f[3 * 4], 16);
    std::memcpy(u.vp_row1,    &vs_const_f[4 * 4], 16);
    std::memcpy(u.vp_row2,    &vs_const_f[5 * 4], 16);
    std::memcpy(u.vp_row3,    &vs_const_f[6 * 4], 16);
    std::memcpy(u.cam_pos,    &vs_const_f[7 * 4], 16);

    u.ambient0[0]   = g_sleigh.ambient0[0];  u.ambient0[1]  = g_sleigh.ambient0[1];  u.ambient0[2]  = g_sleigh.ambient0[2];
    u.ambient1[0]   = g_sleigh.ambient1[0];  u.ambient1[1]  = g_sleigh.ambient1[1];  u.ambient1[2]  = g_sleigh.ambient1[2];
    u.dir_color[0]  = g_sleigh.dir_color[0]; u.dir_color[1] = g_sleigh.dir_color[1]; u.dir_color[2] = g_sleigh.dir_color[2];
    u.dir_vec[0]    = g_sleigh.dir_vec[0];   u.dir_vec[1]   = g_sleigh.dir_vec[1];   u.dir_vec[2]   = g_sleigh.dir_vec[2];
    u.fog_color[0]  = g_sleigh.fog_color[0]; u.fog_color[1] = g_sleigh.fog_color[1]; u.fog_color[2] = g_sleigh.fog_color[2];
    u.fog_color[3]  = g_sleigh.fog_enabled ? 1.0f : 0.0f;
    u.fog_params[0] = g_sleigh.fog_depth[0];
    u.fog_params[1] = g_sleigh.fog_depth[1];
    u.fog_params[2] = g_sleigh.fog_height[0];
    u.fog_params[3] = g_sleigh.fog_height[1];

    // Sleigh positioned cleanly beneath Santa so his seated pelvis rests right on the wooden planks
    u.local_xform[0] = pop_scale;
    u.local_xform[1] = -0.18f + bob;
    u.local_xform[2] = -0.06f;
    u.local_xform[3] = g_sleigh.pitch_rad;
    u.local_rot[0]   = g_sleigh.bank_rad;

    [enc setRenderPipelineState:pso];
    [enc setDepthStencilState:g_sleigh_mtl.dss];
    [enc setCullMode:MTLCullModeNone];
    [enc setVertexBuffer:g_sleigh_mtl.vb offset:0 atIndex:20];
    [enc setVertexBytes:&u length:sizeof(u) atIndex:21];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:21];
    [enc setFragmentTexture:g_sleigh_mtl.tex atIndex:0];
    [enc setFragmentSamplerState:g_sleigh_mtl.sampler atIndex:0];
    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                    indexCount:g_sleigh_mtl.index_count
                     indexType:MTLIndexTypeUInt16
                   indexBuffer:g_sleigh_mtl.ib
             indexBufferOffset:0];

    g_sleigh.drawn_this_frame = true;
    out_state_clobbered = true;
}

static void update_sleigh_frame_state(uint32_t game) {
    if (!is_valid_guest_ptr(game)) {
        g_sleigh.have_player_pos = false;
        g_sleigh.flying = false;
        g_sleigh.blend = 0.0f;
        return;
    }
    uint32_t level = MEM32(game + 0x1C0u);
    if (!is_valid_guest_ptr(level)) {
        g_sleigh.have_player_pos = false;
        g_sleigh.flying = false;
        g_sleigh.blend = 0.0f;
        return;
    }
    if (level != g_sleigh.active_level_va) {
        g_sleigh.active_level_va = level;
        g_sleigh.flying = false;
        g_sleigh.was_flying = false;
        g_sleigh.blend = 0.0f;
        g_sleigh.vx = g_sleigh.vy = g_sleigh.vz = 0.0f;
    }

    uint32_t player = MEM32(level + 0x1C8u);
    if (is_valid_guest_ptr(player)) {
        g_sleigh.player_pos[0] = MEMF32(player + 0x1528u);
        g_sleigh.player_pos[1] = MEMF32(player + 0x152Cu);
        g_sleigh.player_pos[2] = MEMF32(player + 0x1530u);
        g_sleigh.have_player_pos = true;
    } else {
        g_sleigh.have_player_pos = false;
        g_sleigh.flying = false;
        g_sleigh.blend = 0.0f;
    }

    // Sync active lighting & fog from CLevel::env (includes Time of Day mod overrides!)
    if (g_sleigh.blend > 0.001f || g_mod_flying_sleigh.load(std::memory_order_relaxed)) {
        EnvSnapshot env = read_env_snapshot(level + 0x68u);
        for (int i = 0; i < 3; i++) {
            g_sleigh.ambient0[i]  = env.ambient0[i];
            g_sleigh.ambient1[i]  = env.ambient1[i];
            g_sleigh.dir_color[i] = env.dir_color[i];
            g_sleigh.fog_color[i] = env.fog_color[i];
        }
        // Convert yaw/pitch angles (degrees) into surface->light vector
        float yaw_r   = env.dir_angles[0] * (3.14159265f / 180.0f);
        float pitch_r = env.dir_angles[1] * (3.14159265f / 180.0f);
        float lx = std::cos(pitch_r) * std::sin(yaw_r);
        float ly = std::fabs(std::sin(pitch_r));
        float lz = std::cos(pitch_r) * std::cos(yaw_r);
        if (ly < 0.25f) ly = 0.25f;
        float ll = std::sqrt(lx*lx + ly*ly + lz*lz);
        if (ll > 1e-4f) { g_sleigh.dir_vec[0] = lx/ll; g_sleigh.dir_vec[1] = ly/ll; g_sleigh.dir_vec[2] = lz/ll; }
        g_sleigh.fog_enabled   = (env.fog_enabled != 0);
        g_sleigh.fog_depth[0]  = env.fog_depth[0];
        g_sleigh.fog_depth[1]  = env.fog_depth[1];
        g_sleigh.fog_height[0] = env.fog_height[0];
        g_sleigh.fog_height[1] = env.fog_height[1];
    }
}

// --- Flight Physics driven directly from CGame::Update (runs BEFORE CPhysicsWorld->Update steps CCT!) ---
static void apply_sleigh_physics_pre_update(uint32_t game, float dt) {
    dt = std::clamp(dt, 0.0f, 0.05f);
    if (!is_valid_guest_ptr(game)) {
        g_sleigh.flying = g_sleigh.was_flying = false;
        g_sleigh.blend = 0.0f;
        input_sdl_set_suppress_jump(false);
        return;
    }
    uint32_t level = MEM32(game + 0x1C0u);
    if (!is_valid_guest_ptr(level)) {
        g_sleigh.flying = g_sleigh.was_flying = false;
        g_sleigh.blend = 0.0f;
        input_sdl_set_suppress_jump(false);
        return;
    }
    if (level != g_sleigh.active_level_va) {
        g_sleigh.active_level_va = level;
        g_sleigh.flying = g_sleigh.was_flying = false;
        g_sleigh.blend = 0.0f;
        g_sleigh.vx = g_sleigh.vy = g_sleigh.vz = 0.0f;
    }

    uint32_t player = MEM32(level + 0x1C8u);
    uint32_t cct    = is_valid_guest_ptr(player) ? MEM32(player + 0x14D0u) : 0u;
    if (!is_valid_guest_ptr(player) || !is_valid_guest_ptr(cct)) {
        g_sleigh.flying = g_sleigh.was_flying = false;
        g_sleigh.blend = 0.0f;
        input_sdl_set_suppress_jump(false);
        return;
    }

    bool mod_on = g_mod_flying_sleigh.load(std::memory_order_relaxed);
    bool hold_sleigh = false, hold_climb = false, hold_descend = false;
    float fwd_axis = 0.0f, turn_axis = 0.0f;
    if (mod_on) {
        input_sdl_get_sleigh_inputs(hold_sleigh, hold_climb, hold_descend, fwd_axis, turn_axis);
    }

    bool alive    = (MEMF32(player + 0x1564u) < 0.0f);
    bool grounded = ((MEM32(cct + 0xA4u) & 0x02u) != 0u);
    bool want_fly = mod_on && alive && !grounded && hold_sleigh;

    input_sdl_set_suppress_jump(want_fly);

    if (want_fly) {
        // Refresh double-jump flag so releasing Shift mid-air leaves a safety jump available
        MEM32(player + 0x08u) &= ~0x04u;

        // Extra responsive yaw turn rate while flying (~145 deg/s total vs 110 deg/s walking)
        if (turn_axis != 0.0f) {
            MEMF32(player + 0x1554u) = MEMF32(player + 0x1554u) + turn_axis * 35.0f * dt;
        }

        float yaw_rad = MEMF32(player + 0x1554u) * (3.14159265f / 180.0f);
        float fwd_x = std::sin(yaw_rad);
        float fwd_z = std::cos(yaw_rad);

        if (!g_sleigh.was_flying) {
            std::printf("[mods] Flying Sleigh: ENGAGED (pos=%.1f,%.1f,%.1f)\n",
                        MEMF32(player + 0x1528u), MEMF32(player + 0x152Cu), MEMF32(player + 0x1530u));
            g_sleigh.vx = MEMF32(cct + 0x18u) + MEMF32(cct + 0x34u);
            g_sleigh.vz = MEMF32(cct + 0x20u) + MEMF32(cct + 0x3Cu);
            g_sleigh.vy = std::max(0.0f, (MEMF32(cct + 0x1Cu) + MEMF32(cct + 0x38u)) * 0.4f);
        }

        // Steering speed: 10.5 m/s forward (~1.75x normal 6.0 m/s run), 5.0 m/s reverse
        float fwd_scaled = (fwd_axis >= 0.0f) ? fwd_axis : (fwd_axis * 0.48f);
        float target_vx = fwd_x * (10.5f * fwd_scaled);
        float target_vz = fwd_z * (10.5f * fwd_scaled);
        float accel_hz  = (std::fabs(fwd_axis) > 0.05f) ? 8.5f : 5.5f;
        float alpha_h   = std::min(1.0f, accel_hz * dt);
        g_sleigh.vx += (target_vx - g_sleigh.vx) * alpha_h;
        g_sleigh.vz += (target_vz - g_sleigh.vz) * alpha_h;

        // Altitude control: Space climbs (+7.5 m/s), Ctrl descends (-6.5 m/s), otherwise crisp hover (0 m/s)
        float target_vy = 0.0f;
        if (hold_climb)        target_vy =  7.5f;
        else if (hold_descend) target_vy = -6.5f;
        float alpha_v = std::min(1.0f, 10.0f * dt);
        g_sleigh.vy += (target_vy - g_sleigh.vy) * alpha_v;

        // Drive PhysX CharacterController directly BEFORE CPhysicsWorld->Update steps it!
        // Disable PhysX scene gravity (bit 0x02 of cct+0xBC) and ensure cur_move_vel isn't masked (bit 0x08).
        MEM32(cct + 0xBCu) &= ~(0x02u | 0x08u);
        // Zero external wind/conveyor velocity (+0x50..+0x5C) and impulse (+0x34..+0x3C, +0xAC..+0xB4)
        MEMF32(cct + 0x50u) = 0.0f; MEMF32(cct + 0x54u) = 0.0f;
        MEMF32(cct + 0x58u) = 0.0f; MEMF32(cct + 0x5Cu) = 0.0f;
        MEMF32(cct + 0x34u) = 0.0f; MEMF32(cct + 0x38u) = 0.0f; MEMF32(cct + 0x3Cu) = 0.0f;
        MEMF32(cct + 0xACu) = 0.0f; MEMF32(cct + 0xB0u) = 0.0f; MEMF32(cct + 0xB4u) = 0.0f;

        // Write smooth 3D velocity to cur_move_vel (+0x18..+0x20) & target_move_vel (+0x24..+0x2C)
        MEMF32(cct + 0x18u) = g_sleigh.vx; MEMF32(cct + 0x1Cu) = g_sleigh.vy; MEMF32(cct + 0x20u) = g_sleigh.vz;
        MEMF32(cct + 0x24u) = g_sleigh.vx; MEMF32(cct + 0x28u) = g_sleigh.vy; MEMF32(cct + 0x2Cu) = g_sleigh.vz;
        MEMF32(player + 0x1544u) = g_sleigh.vx;
        MEMF32(player + 0x1548u) = g_sleigh.vy;
        MEMF32(player + 0x154Cu) = g_sleigh.vz;
        MEMF32(player + 0x1580u) = 0.0f; // keep air timers clean (prevents fall scream / hard-land stun)
        MEMF32(player + 0x1584u) = 0.0f;

        // Smooth visual banking, pitching, bobbing & pop-in
        float target_bank  = turn_axis * (20.0f * (3.14159265f / 180.0f));
        float target_pitch = (hold_climb ? 15.0f : hold_descend ? -14.0f : (fwd_axis > 0.1f ? -5.0f : 0.0f))
                           * (3.14159265f / 180.0f);
        g_sleigh.bank_rad  += (target_bank  - g_sleigh.bank_rad)  * std::min(1.0f, 9.0f * dt);
        g_sleigh.pitch_rad += (target_pitch - g_sleigh.pitch_rad) * std::min(1.0f, 8.0f * dt);
        g_sleigh.blend      = std::min(1.0f, g_sleigh.blend + dt / 0.13f);
        g_sleigh.bob_phase += dt * 3.8f;
        g_sleigh.flying     = true;
        g_sleigh.was_flying = true;
    } else {
        if (g_sleigh.was_flying) {
            std::printf("[mods] Flying Sleigh: DISENGAGED (grounded=%d)\n", grounded ? 1 : 0);
            MEM32(cct + 0xBCu) |= 0x02u; // re-enable PhysX gravity
            if (!grounded && alive) {
                // Smooth momentum handoff when releasing Shift in mid-air
                MEMF32(cct + 0x34u) = g_sleigh.vx * 0.55f;
                MEMF32(cct + 0x38u) = std::max(0.0f, g_sleigh.vy * 0.45f);
                MEMF32(cct + 0x3Cu) = g_sleigh.vz * 0.55f;
                MEMF32(cct + 0xACu) = MEMF32(cct + 0x34u);
                MEMF32(cct + 0xB0u) = MEMF32(cct + 0x38u);
                MEMF32(cct + 0xB4u) = MEMF32(cct + 0x3Cu);
            }
        }
        g_sleigh.flying     = false;
        g_sleigh.was_flying = false;
        g_sleigh.blend      = std::max(0.0f, g_sleigh.blend - dt / 0.14f);
        g_sleigh.bank_rad  *= std::max(0.0f, 1.0f - 10.0f * dt);
        g_sleigh.pitch_rad *= std::max(0.0f, 1.0f - 10.0f * dt);
    }

    // Update player_pos pre-update too so Frame 0 rendering matches Santa immediately
    g_sleigh.player_pos[0] = MEMF32(player + 0x1528u);
    g_sleigh.player_pos[1] = MEMF32(player + 0x152Cu);
    g_sleigh.player_pos[2] = MEMF32(player + 0x1530u);
    g_sleigh.have_player_pos = true;
}

// --- Procedural Sitting Pose Hook on CSkeleton::Update (0x0046D8C0, virtual via recomp_icall!) ---
// Runs the original CSkeleton::Update, then for Santa (48 bones) when sleigh_blend > 0,
// modifies the 48 local poses at the top of [0x00772660] and recomputes FK + skin matrices
// into [skel + 0x08] and [skel + 0x18] using the exact row-vector math of sub_0046D8C0.
static void hook_skeleton_update(CpuCtx* ctx) {
    uint32_t skel = ctx->ecx;
    if (g_orig_skeleton_update) {
        g_orig_skeleton_update(ctx);
    }
    if (__builtin_expect(g_sleigh.blend <= 0.001f, 1)) return;
    if (!is_valid_guest_ptr(skel)) return;

    uint32_t stack = MEM32(0x00772660u);
    if (!is_valid_guest_ptr(stack)) return;
    uint32_t top_idx = MEM32(stack + 0x80u);
    if (top_idx >= 8u) return;

    uint32_t poses_va = MEM32(stack + top_idx * 16u + 0x04u);
    uint32_t bone_cnt = MEM32(stack + top_idx * 16u + 0x08u) >> 1u;
    if (bone_cnt != 48u || !is_valid_guest_ptr(poses_va)) return;

    uint32_t tmpl       = MEM32(skel + 0x00u);
    uint32_t model_base = MEM32(skel + 0x08u);
    uint32_t skin_base  = MEM32(skel + 0x18u);
    if (!is_valid_guest_ptr(tmpl) || !is_valid_guest_ptr(model_base) || !is_valid_guest_ptr(skin_base)) return;
    uint32_t inv_base   = MEM32(tmpl + 0x0Cu);
    if (!is_valid_guest_ptr(inv_base)) return;

    constexpr float kDeg = 3.14159265f / 180.0f;
    float w   = sleigh_smoothstep(g_sleigh.blend);
    float bob = std::sin(g_sleigh.bob_phase) * 0.03f * w;

    // 1. Root (Bip01 = bone 0): lift slightly onto sleigh seat + lean with sleigh bank & pitch
    MEMF32(poses_va + 0u * 32u + 4u) += (0.04f + bob) * w;
    MEMF32(poses_va + 0u * 32u + 8u) += 0.06f * w;
    Quat4 q_root = q_mul(q_axis_angle(0, 0, 1, -g_sleigh.pitch_rad),
                         q_axis_angle(0, 1, 0, -g_sleigh.bank_rad));
    apply_bone_rot(poses_va, 0u, q_root, w);

    // 2. Spine (bone 2): lean gently forward into the ride
    apply_bone_rot(poses_va, 2u, q_axis_angle(0, 0, 1, -12.0f * kDeg), w);

    // 3. Thighs (LThigh=38, RThigh=43): swing forward ~82 deg over the wooden planks, slight splay
    apply_bone_rot(poses_va, 38u,
                   q_mul(q_axis_angle(0, 0, 1, 82.0f * kDeg), q_axis_angle(0, 1, 0, -10.0f * kDeg)), w);
    apply_bone_rot(poses_va, 43u,
                   q_mul(q_axis_angle(0, 0, 1, 82.0f * kDeg), q_axis_angle(0, 1, 0,  10.0f * kDeg)), w);

    // 4. Calves (LCalf=39, RCalf=44): bend knees ~68 deg down so boots rest on front of sleigh
    apply_bone_rot(poses_va, 39u, q_axis_angle(0, 0, 1, -68.0f * kDeg), w);
    apply_bone_rot(poses_va, 44u, q_axis_angle(0, 0, 1, -68.0f * kDeg), w);

    // 5. Feet (LFoot=40, RFoot=45): point toes slightly forward
    apply_bone_rot(poses_va, 40u, q_axis_angle(0, 0, 1, 16.0f * kDeg), w);
    apply_bone_rot(poses_va, 45u, q_axis_angle(0, 0, 1, 16.0f * kDeg), w);

    // 6. Arms (RUpperArm=5, RForearm=6, LUpperArm=18, LForearm=19): reach forward as if steering
    apply_bone_rot(poses_va, 5u,
                   q_mul(q_axis_angle(0, 0, 1,  55.0f * kDeg), q_axis_angle(0, 1, 0,  18.0f * kDeg)), w);
    apply_bone_rot(poses_va, 6u,  q_axis_angle(0, 0, 1,  28.0f * kDeg), w);
    apply_bone_rot(poses_va, 18u,
                   q_mul(q_axis_angle(0, 0, 1, -55.0f * kDeg), q_axis_angle(0, 1, 0, -18.0f * kDeg)), w);
    apply_bone_rot(poses_va, 19u, q_axis_angle(0, 0, 1, -28.0f * kDeg), w);

    // Re-run Forward Kinematics & inv_bind skinning matching sub_0046D8C0 exactly
    for (uint32_t i = 0; i < bone_cnt; i++) {
        uint32_t pva = poses_va + i * 32u;
        float tx = MEMF32(pva + 0u), ty = MEMF32(pva + 4u), tz = MEMF32(pva + 8u);
        Quat4 q = q_norm({MEMF32(pva + 16u), MEMF32(pva + 20u), MEMF32(pva + 24u), MEMF32(pva + 28u)});
        float xx = q.x*q.x, yy = q.y*q.y, zz = q.z*q.z;
        float xy = q.x*q.y, xz = q.x*q.z, yz = q.y*q.z;
        float wx = q.w*q.x, wy = q.w*q.y, wz = q.w*q.z;

        // Local 4x3 affine matrix (row-vector convention matching L_0046D970)
        float L[4][3] = {
            { 1.0f - 2.0f*(yy + zz), 2.0f*(xy - wz),        2.0f*(xz + wy)        },
            { 2.0f*(xy + wz),        1.0f - 2.0f*(xx + zz), 2.0f*(yz - wx)        },
            { 2.0f*(xz - wy),        2.0f*(yz + wx),        1.0f - 2.0f*(xx + yy) },
            { tx,                    ty,                    tz                    }
        };

        uint32_t inv_va = inv_base + i * 64u;
        int32_t parent_idx = (int32_t)MEM32(inv_va + 0x0Cu); // -1 -> slot 0 (identity)
        if (parent_idx < -1 || parent_idx >= (int32_t)bone_cnt) parent_idx = -1;
        uint32_t p_mat_va = model_base + (uint32_t)(parent_idx + 1) * 64u;

        float P[4][3];
        for (int r = 0; r < 4; r++) {
            P[r][0] = MEMF32(p_mat_va + r*16u + 0u);
            P[r][1] = MEMF32(p_mat_va + r*16u + 4u);
            P[r][2] = MEMF32(p_mat_va + r*16u + 8u);
        }

        // M = L * P
        float M[4][3];
        for (int r = 0; r < 3; r++) {
            for (int c = 0; c < 3; c++) {
                M[r][c] = L[r][0]*P[0][c] + L[r][1]*P[1][c] + L[r][2]*P[2][c];
            }
        }
        for (int c = 0; c < 3; c++) {
            M[3][c] = L[3][0]*P[0][c] + L[3][1]*P[1][c] + L[3][2]*P[2][c] + P[3][c];
        }

        uint32_t m_mat_va = model_base + (i + 1u) * 64u;
        for (int r = 0; r < 4; r++) {
            MEMF32(m_mat_va + r*16u + 0u) = M[r][0];
            MEMF32(m_mat_va + r*16u + 4u) = M[r][1];
            MEMF32(m_mat_va + r*16u + 8u) = M[r][2];
        }

        // Skin = inv_bind * M
        float IB[4][3];
        for (int r = 0; r < 4; r++) {
            IB[r][0] = MEMF32(inv_va + r*16u + 0u);
            IB[r][1] = MEMF32(inv_va + r*16u + 4u);
            IB[r][2] = MEMF32(inv_va + r*16u + 8u);
        }
        uint32_t s_mat_va = skin_base + i * 64u;
        for (int r = 0; r < 3; r++) {
            for (int c = 0; c < 3; c++) {
                MEMF32(s_mat_va + r*16u + c*4u) = IB[r][0]*M[0][c] + IB[r][1]*M[1][c] + IB[r][2]*M[2][c];
            }
        }
        for (int c = 0; c < 3; c++) {
            MEMF32(s_mat_va + 48u + c*4u) = IB[3][0]*M[0][c] + IB[3][1]*M[1][c] + IB[3][2]*M[2][c] + M[3][c];
        }
    }
}

static void hook_game_update(CpuCtx* ctx) {
    // Runs on the main game thread once per frame before & after CGame::Update.
    static bool     s_inf_lives_applied = false;
    static uint32_t s_saved_lives       = 4u;
    static uint32_t s_saved_session_va  = 0u;

    uint32_t game = ctx->ecx;
    float    dt   = stack_arg_f32(ctx, 0);

    // 0. Flying Sleigh physics (pre-update so CPhysicsWorld->Update steps CCT with our flight vel!)
    apply_sleigh_physics_pre_update(game, dt);

    // 1. Infinite Jumps: allow mid-air jumping repeatedly by clearing bit 2
    //    (double_jump_used) in CPlayer::flags before player physics runs.
    if (g_mod_infinite_jumps.load(std::memory_order_relaxed) && is_valid_guest_ptr(game)) {
        uint32_t level = MEM32(game + 0x1C0u);
        if (is_valid_guest_ptr(level)) {
            uint32_t player = MEM32(level + 0x1C8u);
            if (is_valid_guest_ptr(player)) {
                MEM32(player + 0x08u) &= ~0x04u;
            }
        }
    }

    // 2. Infinite Lives (pre-update): apply 100 (displays as 99) when turned on,
    //    or restore the saved previous value immediately when turned off.
    bool want_inf_lives = g_mod_infinite_lives.load(std::memory_order_relaxed);
    if (is_valid_guest_ptr(game)) {
        uint32_t session = MEM32(game + 0x244u);
        if (is_valid_guest_ptr(session)) {
            if (want_inf_lives) {
                if (!s_inf_lives_applied || session != s_saved_session_va) {
                    s_saved_lives = MEM32(session + 0x50u);
                    s_saved_session_va = session;
                    s_inf_lives_applied = true;
                }
                MEM32(session + 0x50u) = kInfiniteLivesMemValue;
            } else if (s_inf_lives_applied) {
                if (session == s_saved_session_va) {
                    MEM32(session + 0x50u) = s_saved_lives;
                }
                s_inf_lives_applied = false;
                s_saved_session_va = 0u;
            }
        }
    }

    if (g_orig_game_update) {
        g_orig_game_update(ctx);
    }

    // 3. Snow amount: apply selected snow density (Off / Default / 2x..10x) to snow_01.fxt.
    //    Runs post-update so freshly created CSnowField cells are picked up on frame 1.
    apply_snow_mod(game);

    // 4. Time of Day: apply lighting, fog, skydome colors/sun, and sky texture mode.
    //    Runs post-update so newly loaded levels are updated before the first render.
    apply_time_of_day_mod(ctx, game);

    // Keep Flying Sleigh render state synced with the current level's lighting & player position.
    update_sleigh_frame_state(game);

    // 5. Infinite Lives (post-update): keep lives pinned at 100 (HUD 99) even if
    //    the player died during this frame, and track fresh New Game resets so
    //    turning the mod off later restores the true underlying lives count.
    if (s_inf_lives_applied && is_valid_guest_ptr(game)) {
        uint32_t post_session = MEM32(game + 0x244u);
        if (is_valid_guest_ptr(post_session)) {
            uint32_t after_lives = MEM32(post_session + 0x50u);
            if (post_session != s_saved_session_va) {
                s_saved_lives = after_lives;
                s_saved_session_va = post_session;
            } else if (after_lives != kInfiniteLivesMemValue) {
                if (after_lives != (kInfiniteLivesMemValue - 1u) &&
                    after_lives != (kInfiniteLivesMemValue + 1u)) {
                    s_saved_lives = after_lives;
                }
            }
            MEM32(post_session + 0x50u) = kInfiniteLivesMemValue;
        }
    }
}

void register_mods_hooks() {
    g_mod_infinite_jumps.store(false, std::memory_order_relaxed);
    g_mod_infinite_lives.store(false, std::memory_order_relaxed);
    g_mod_flying_sleigh.store(false, std::memory_order_relaxed);
    g_mod_snow_preset.store(kSnowPresetDefault, std::memory_order_relaxed);
    g_mod_tod_preset.store(kTodPresetDefault, std::memory_order_relaxed);
    if (!thunk_hook_guest_fn(kGuestCGameUpdateVA, hook_game_update, &g_orig_game_update)) {
        std::fprintf(stderr, "[mods] WARNING: failed to hook CGame::Update @ 0x%08X\n",
                     kGuestCGameUpdateVA);
    } else {
        std::printf("[mods] Hooked CGame::Update @ 0x%08X\n", kGuestCGameUpdateVA);
    }
    if (!thunk_hook_guest_fn(kGuestSkeletonUpdateVA, hook_skeleton_update, &g_orig_skeleton_update)) {
        std::fprintf(stderr, "[mods] WARNING: failed to hook CSkeleton::Update @ 0x%08X\n",
                     kGuestSkeletonUpdateVA);
    } else {
        std::printf("[mods] Hooked CSkeleton::Update @ 0x%08X\n", kGuestSkeletonUpdateVA);
    }
}
