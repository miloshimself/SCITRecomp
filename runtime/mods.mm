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
#include <vector>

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
static std::atomic<int>  g_mod_snow_preset{kSnowPresetDefault};
static std::atomic<int>  g_mod_tod_preset{kTodPresetDefault};

// Guest virtual addresses
static constexpr uint32_t kGuestCGameUpdateVA       = 0x00407C10u;
static constexpr uint32_t kGuestApplyEnvironmentVA  = 0x0043B6A0u;

// HUD renders (m_Lives - 1), so 100 in memory displays as 99 on the HUD.
static constexpr uint32_t kInfiniteLivesMemValue = 100u;

// shaderMagic.dll CSMxPtlEmitterTemplate vtable & shared GPU buffer ceiling
static constexpr uint32_t kVtablePtlEmitterTemplate = 0x10091008u;
static constexpr uint32_t kMaxGpuParticlesPerCell   = 2000u; // 0x7D0 quads in shared VB/IB

static RecompFn g_orig_game_update = nullptr;

static inline bool is_valid_guest_ptr(uint32_t va) {
    return va >= 0x00100000u && va < 0x7F000000u;
}

@interface SCITModsMenuTarget : NSObject
- (void)toggleInfiniteJumps:(NSMenuItem*)sender;
- (void)toggleInfiniteLives:(NSMenuItem*)sender;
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
    std::printf("[mods] Installed macOS Mods menu (Infinite Jumps=OFF, Infinite Lives=OFF, Snow=Default, Time of Day=Night)\n");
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

static void hook_game_update(CpuCtx* ctx) {
    // Runs on the main game thread once per frame before & after CGame::Update.
    static bool     s_inf_lives_applied = false;
    static uint32_t s_saved_lives       = 4u;
    static uint32_t s_saved_session_va  = 0u;

    uint32_t game = ctx->ecx;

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
    g_mod_snow_preset.store(kSnowPresetDefault, std::memory_order_relaxed);
    g_mod_tod_preset.store(kTodPresetDefault, std::memory_order_relaxed);
    if (!thunk_hook_guest_fn(kGuestCGameUpdateVA, hook_game_update, &g_orig_game_update)) {
        std::fprintf(stderr, "[mods] WARNING: failed to hook CGame::Update @ 0x%08X\n",
                     kGuestCGameUpdateVA);
    } else {
        std::printf("[mods] Hooked CGame::Update @ 0x%08X\n", kGuestCGameUpdateVA);
    }
}
