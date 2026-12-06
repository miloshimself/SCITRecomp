#import <Cocoa/Cocoa.h>
#include <SDL.h>
#include "mods.hpp"
#include "thunk_bridge.hpp"
#include "guest_mem.hpp"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

// ============================================================================
// SCITRecomp Mods Framework — First Person POV, Vertical Mouselook,
// Cursor Center-Locking, Adjustable Eye Height & FOV, and macOS "Mods" Menu
// ============================================================================
// Original guest addresses (SantaClausInTrouble.exe, verified against shard_000/003/004):
//   0x00407C10 : CGame::Update (vtable 0x00658A4C) — updates world/Santa/camera + listener
//   0x004075D0 : CGame::Render (vtable 0x00658A54) — renders 3D scene + HUD
//   0x004576E0 : CameraTransform::GetMatrix (vtable 0x0060C6C0[0]) — builds view matrix
//   0x0046CCA0 : SMxNode::SetTransform(mat3x4*, uint8 update_children)
//
// Struct offsets:
//   CGame + 0x1C0 : CWorld*
//   CGame + 0x25C : game_state (2 = in-level gameplay, 3 = menu/other)
//   CGame + 0x260 : flags (bit 0 = paused/dialog open, bit 7 = demo/menu camera active)
//   CWorld + 0x1C8 : CCharacter* (Santa)
//   CWorld + 0x1CC : CCamera*    (gameplay camera)
//   CCamera + 0x00 : mode (0 = normal gameplay, 1/2 = cutscene/orbit, 3 = menu/victory)
//   CCamera + 0x04 : camera smoothed yaw (deg)
//   CCamera + 0x08 : camera pitch (deg)
//   CCamera + 0x20 : embedded CameraTransform (+0x04 fov_rad, +0x08 eye vec3, +0x14 target vec3)
//   CCharacter + 0x1528 : world feet position (x, y, z)
//   CCharacter + 0x1554 : facing yaw (deg); forward = (sin(yaw), 0, cos(yaw))
//   CCharacter + 0x155C : look pitch (deg); positive = looking down
//   CCharacter + 0x15A0 : Santa's 3D visual SMxNode* (+0x04..+0x30 = 3x4 transform)
//   character.txt: EyeOffset = 1.52, VisualForwardOffset = 0.15
//   global.txt:    CameraFOV = 100 (stored at CCamera + 0x24 as radians ~1.7453)

extern SDL_Window* g_sdl_window;

static constexpr uint32_t kVaCGameUpdate        = 0x00407C10u;
static constexpr uint32_t kVaCGameRender        = 0x004075D0u;
static constexpr uint32_t kVaCamTransformGetMat = 0x004576E0u;
static constexpr uint32_t kVaNodeSetTransform   = 0x0046CCA0u;

static constexpr float kDegToRad = 3.14159265358979323846f / 180.0f;

// Tunable First-Person parameters & limits
static constexpr float kDefaultEyeHeight = 1.52f;
static constexpr float kMinEyeHeight     = 0.50f;
static constexpr float kMaxEyeHeight     = 2.60f;
static constexpr float kEyeHeightStep    = 0.10f;

static constexpr float kDefaultFovDeg    = 100.0f;
static constexpr float kMinFovDeg        = 60.0f;
static constexpr float kMaxFovDeg        = 125.0f;
static constexpr float kFovStepDeg       = 5.0f;

static constexpr float kPitchMinDeg      = -75.0f;
static constexpr float kPitchMaxDeg      =  75.0f;
static constexpr float kDefaultPitchSens = 0.20f; // degrees per raw mouse pixel

static NSString* const kPrefEyeHeight = @"SCITModEyeHeight";
static NSString* const kPrefFovDeg    = @"SCITModFOVDeg";
static NSString* const kPrefInvertY   = @"SCITModInvertMouseY";

static std::atomic<bool>  g_mod_first_person{false};
static std::atomic<float> g_eye_height{kDefaultEyeHeight};
static std::atomic<float> g_fov_deg{kDefaultFovDeg};
static std::atomic<bool>  g_invert_mouse_y{false};
static std::atomic<bool>  g_window_focused{true};
static std::atomic<bool>  g_menu_tracking{false};
static std::atomic<bool>  g_cursor_locked{false};
static std::atomic<int>   g_fp_mouse_dy_accum{0};

static bool  g_debug_mods = false;
static float g_eye_forward = 0.12f;
static float g_pitch_sens = kDefaultPitchSens;
static float g_fp_pitch_deg = 0.0f;
static int   g_discard_mouse_deltas = 0;

static RecompFn g_orig_cgame_update = nullptr;
static RecompFn g_orig_cgame_render = nullptr;
static RecompFn g_orig_cam_get_matrix = nullptr;

static uint32_t g_cgame_va = 0;
static uint32_t g_santa_node_va = 0;
static uint32_t g_active_camera_va = 0;
static float    g_saved_cam_fov_rad = 0.0f;
static bool     g_fov_overridden = false;
static bool     g_fp_active_frame = false;
static bool     g_was_fp_active_prev_frame = false;
static uint32_t g_scratch_mat_va = 0; // 96 bytes: [0..47] saved mat3x4, [48..95] hidden mat3x4
static uint32_t g_fp_debug_counter = 0;

static inline bool is_valid_guest_ptr(uint32_t va, uint32_t size = 4u) {
    return va >= 0x00100000u && va < (0x7F000000u - size);
}

static void call_node_set_transform(const CpuCtx* base_ctx, uint32_t node_va, uint32_t mat_va) {
    CpuCtx tmp = *base_ctx;
    tmp.ecx = node_va;
    push32(&tmp, 1u);
    push32(&tmp, mat_va);
    push32(&tmp, 0xDEADC0DEu);
    recomp_icall(&tmp, kVaNodeSetTransform);
}

// ============================================================================
// Cursor Center-Locking (SDL Relative Mouse Mode)
// ============================================================================

static void set_cursor_locked(bool want_lock) {
    bool cur = g_cursor_locked.load(std::memory_order_relaxed);
    if (want_lock == cur) return;
    if (!g_sdl_window) return;

    g_cursor_locked.store(want_lock, std::memory_order_relaxed);
    if (want_lock) {
        SDL_SetRelativeMouseMode(SDL_TRUE);
        // Drain any initial warp/transition delta so locking never jerks the view
        SDL_GetRelativeMouseState(nullptr, nullptr);
        g_fp_mouse_dy_accum.store(0, std::memory_order_relaxed);
        g_discard_mouse_deltas = 2;
    } else {
        SDL_SetRelativeMouseMode(SDL_FALSE);
        SDL_ShowCursor(SDL_ENABLE);
        int ww = 0, wh = 0;
        SDL_GetWindowSize(g_sdl_window, &ww, &wh);
        if (ww > 0 && wh > 0 && g_window_focused.load(std::memory_order_relaxed)) {
            SDL_WarpMouseInWindow(g_sdl_window, ww / 2, wh / 2);
        }
        g_fp_mouse_dy_accum.store(0, std::memory_order_relaxed);
    }

    if (g_debug_mods) {
        std::printf("[mods] Cursor lock: %s\n", want_lock ? "LOCKED (center/relative)" : "UNLOCKED");
    }
}

bool mods_is_cursor_locked() {
    return g_cursor_locked.load(std::memory_order_relaxed);
}

bool mods_on_mouse_motion(int dx, int dy) {
    (void)dx;
    if (!g_cursor_locked.load(std::memory_order_relaxed)) return true;
    if (g_discard_mouse_deltas > 0) {
        g_discard_mouse_deltas--;
        return false;
    }
    if (dy != 0) {
        g_fp_mouse_dy_accum.fetch_add(dy, std::memory_order_relaxed);
    }
    return true;
}

void mods_on_focus_changed(bool focused) {
    g_window_focused.store(focused, std::memory_order_relaxed);
    if (!focused) {
        set_cursor_locked(false);
    }
}

// ============================================================================
// Guest Hooks
// ============================================================================

static void hook_cgame_update(CpuCtx* ctx) {
    g_cgame_va = ctx->ecx;
    // Reset per-frame flags so menu/demo cameras never hide Santa or lock the cursor
    g_fp_active_frame = false;
    g_santa_node_va = 0;
    g_fov_overridden = false;
    g_active_camera_va = 0;

    g_orig_cgame_update(ctx);

    // Restore original third-person FOV on CCamera after sub_0043BF40 has consumed it
    if (g_fov_overridden && is_valid_guest_ptr(g_active_camera_va, 0x28u)) {
        MEMF32(g_active_camera_va + 0x24u) = g_saved_cam_fov_rad;
        g_fov_overridden = false;
    }

    // Determine whether active unpaused gameplay is running right now:
    //   CGame + 0x25C == 2  (in-level gameplay)
    //   CGame + 0x260 bit 0 == 0 (not paused / no pause dialog)
    //   CGame + 0x260 bit 7 == 0 (not demo / menu camera)
    bool in_active_gameplay = false;
    if (g_fp_active_frame && is_valid_guest_ptr(g_cgame_va, 0x264u)) {
        uint32_t game_state = MEM32(g_cgame_va + 0x25Cu);
        uint32_t flags      = MEM32(g_cgame_va + 0x260u);
        bool paused         = (flags & 1u) != 0u;
        bool demo_cam       = ((flags >> 7) & 1u) != 0u;
        in_active_gameplay  = (game_state == 2u) && !paused && !demo_cam;
    }

    bool want_lock = g_mod_first_person.load(std::memory_order_relaxed) &&
                     in_active_gameplay &&
                     g_window_focused.load(std::memory_order_relaxed) &&
                     !g_menu_tracking.load(std::memory_order_relaxed);
    set_cursor_locked(want_lock);

    g_was_fp_active_prev_frame = g_fp_active_frame;
}

static void hook_cam_get_matrix(CpuCtx* ctx) {
    uint32_t self_va = ctx->ecx;
    uint32_t game_va = g_cgame_va;

    if (g_mod_first_person.load(std::memory_order_relaxed) && is_valid_guest_ptr(game_va, 0x264u)) {
        uint32_t flags     = MEM32(game_va + 0x260u);
        uint32_t demo_flag = (flags >> 7) & 1u;
        uint32_t world_va  = MEM32(game_va + 0x1C0u);
        if (demo_flag == 0u && is_valid_guest_ptr(world_va, 0x1D0u)) {
            uint32_t santa_va  = MEM32(world_va + 0x1C8u);
            uint32_t camera_va = MEM32(world_va + 0x1CCu);
            if (is_valid_guest_ptr(santa_va, 0x15A4u) &&
                is_valid_guest_ptr(camera_va, 0x50u) &&
                self_va == (camera_va + 0x20u)) {
                uint32_t cam_mode = MEM32(camera_va + 0x00u);
                if (cam_mode == 0u) {
                    float sx = MEMF32(santa_va + 0x1528u);
                    float sy = MEMF32(santa_va + 0x152Cu);
                    float sz = MEMF32(santa_va + 0x1530u);
                    float yaw_deg = MEMF32(santa_va + 0x1554u);

                    if (std::isfinite(sx) && std::isfinite(sy) && std::isfinite(sz) &&
                        std::isfinite(yaw_deg)) {
                        // Reset pitch level when freshly entering First Person gameplay
                        if (!g_was_fp_active_prev_frame) {
                            g_fp_pitch_deg = 0.0f;
                            g_fp_mouse_dy_accum.store(0, std::memory_order_relaxed);
                        }

                        // Apply accumulated vertical mouse look delta
                        int dy = g_fp_mouse_dy_accum.exchange(0, std::memory_order_relaxed);
                        if (dy != 0) {
                            float sign = g_invert_mouse_y.load(std::memory_order_relaxed) ? -1.0f : 1.0f;
                            g_fp_pitch_deg = std::clamp(g_fp_pitch_deg + (float)dy * g_pitch_sens * sign,
                                                        kPitchMinDeg, kPitchMaxDeg);
                        }

                        // Keep third-person camera yaw synced so toggling back is smooth
                        MEMF32(camera_va + 0x04u) = yaw_deg;

                        // Override rendered FOV (CCamera + 0x24 is read in radians right after GetMatrix)
                        if (!g_fov_overridden) {
                            g_saved_cam_fov_rad = MEMF32(camera_va + 0x24u);
                            g_active_camera_va = camera_va;
                            g_fov_overridden = true;
                        }
                        float fov_deg = g_fov_deg.load(std::memory_order_relaxed);
                        MEMF32(camera_va + 0x24u) = fov_deg * kDegToRad;

                        float yaw_r   = yaw_deg * kDegToRad;
                        float pitch_r = g_fp_pitch_deg * kDegToRad;
                        float syaw = std::sin(yaw_r);
                        float cyaw = std::cos(yaw_r);
                        float cp   = std::cos(pitch_r);
                        float sp   = std::sin(pitch_r);

                        // Forward vector matching sub_0040E5B0 & sub_00409E80
                        // pitch > 0 looks down (fy = -sin(pitch)), pitch < 0 looks up (fy > 0)
                        float fx =  cp * syaw;
                        float fy = -sp;
                        float fz =  cp * cyaw;

                        float eye_h = g_eye_height.load(std::memory_order_relaxed);
                        float ex = sx + syaw * g_eye_forward;
                        float ey = sy + eye_h;
                        float ez = sz + cyaw * g_eye_forward;

                        float tx = ex + fx * 10.0f;
                        float ty = ey + fy * 10.0f;
                        float tz = ez + fz * 10.0f;

                        // Save third-person eye/target, compute FP view matrix, then restore
                        float saved[6] = {
                            MEMF32(self_va + 0x08u), MEMF32(self_va + 0x0Cu), MEMF32(self_va + 0x10u),
                            MEMF32(self_va + 0x14u), MEMF32(self_va + 0x18u), MEMF32(self_va + 0x1Cu),
                        };
                        MEMF32(self_va + 0x08u) = ex;
                        MEMF32(self_va + 0x0Cu) = ey;
                        MEMF32(self_va + 0x10u) = ez;
                        MEMF32(self_va + 0x14u) = tx;
                        MEMF32(self_va + 0x18u) = ty;
                        MEMF32(self_va + 0x1Cu) = tz;

                        g_fp_active_frame = true;
                        g_santa_node_va = MEM32(santa_va + 0x15A0u);

                        if (g_debug_mods && (g_fp_debug_counter++ % 120u) == 0u) {
                            std::printf("[mods] FP active: santa=(%.2f,%.2f,%.2f) eye=(%.2f,%.2f,%.2f) "
                                        "yaw=%.1f pitch=%.1f fov=%.0fdeg locked=%d\n",
                                        sx, sy, sz, ex, ey, ez, yaw_deg, g_fp_pitch_deg, fov_deg,
                                        (int)g_cursor_locked.load(std::memory_order_relaxed));
                        }

                        g_orig_cam_get_matrix(ctx);

                        MEMF32(self_va + 0x08u) = saved[0];
                        MEMF32(self_va + 0x0Cu) = saved[1];
                        MEMF32(self_va + 0x10u) = saved[2];
                        MEMF32(self_va + 0x14u) = saved[3];
                        MEMF32(self_va + 0x18u) = saved[4];
                        MEMF32(self_va + 0x1Cu) = saved[5];
                        return;
                    }
                }
            }
        }
    }

    g_orig_cam_get_matrix(ctx);
}

static void hook_cgame_render(CpuCtx* ctx) {
    bool hide_santa = g_fp_active_frame &&
                      is_valid_guest_ptr(g_santa_node_va, 0x34u) &&
                      g_scratch_mat_va != 0u;
    if (hide_santa) {
        uint32_t saved_va  = g_scratch_mat_va;
        uint32_t hidden_va = g_scratch_mat_va + 48u;
        // Save Santa's current 3x4 transform (+0x04..+0x30)
        std::memcpy(g_mem_base + saved_va, g_mem_base + g_santa_node_va + 0x04u, 48u);
        // Zero the 3x3 scale/rotation block while preserving translation so Santa's mesh is invisible
        std::memset(g_mem_base + hidden_va, 0, 36u);
        std::memcpy(g_mem_base + hidden_va + 36u, g_mem_base + saved_va + 36u, 12u);

        call_node_set_transform(ctx, g_santa_node_va, hidden_va);
        g_orig_cgame_render(ctx);
        call_node_set_transform(ctx, g_santa_node_va, saved_va);
        return;
    }

    g_orig_cgame_render(ctx);
}

// ============================================================================
// Native macOS Menu Bar ("Mods")
// ============================================================================

@interface SCITModsMenuController : NSObject
@property (nonatomic, strong) NSMenuItem* firstPersonItem;
@property (nonatomic, strong) NSMenuItem* eyeHeightLabelItem;
@property (nonatomic, strong) NSMenuItem* fovLabelItem;
@property (nonatomic, strong) NSMenuItem* invertYItem;
- (void)toggleFirstPersonPOV:(id)sender;
- (void)raiseEyeHeight:(id)sender;
- (void)lowerEyeHeight:(id)sender;
- (void)increaseFOV:(id)sender;
- (void)decreaseFOV:(id)sender;
- (void)toggleInvertMouseY:(id)sender;
- (void)resetFirstPersonSettings:(id)sender;
- (void)menuDidBeginTracking:(NSNotification*)note;
- (void)menuDidEndTracking:(NSNotification*)note;
- (void)syncMenuState;
@end

static void persist_mod_prefs() {
    NSUserDefaults* defs = [NSUserDefaults standardUserDefaults];
    [defs setFloat:g_eye_height.load(std::memory_order_relaxed) forKey:kPrefEyeHeight];
    [defs setFloat:g_fov_deg.load(std::memory_order_relaxed) forKey:kPrefFovDeg];
    [defs setBool:g_invert_mouse_y.load(std::memory_order_relaxed) forKey:kPrefInvertY];
}

@implementation SCITModsMenuController

- (void)toggleFirstPersonPOV:(id)sender {
    (void)sender;
    bool next = !g_mod_first_person.load(std::memory_order_relaxed);
    mods_set_first_person_enabled(next);
}

- (void)raiseEyeHeight:(id)sender {
    (void)sender;
    float v = std::clamp(g_eye_height.load(std::memory_order_relaxed) + kEyeHeightStep,
                         kMinEyeHeight, kMaxEyeHeight);
    v = std::round(v * 100.0f) / 100.0f;
    g_eye_height.store(v, std::memory_order_relaxed);
    persist_mod_prefs();
    std::printf("[mods] Eye Height: %.2f m\n", v);
    [self syncMenuState];
}

- (void)lowerEyeHeight:(id)sender {
    (void)sender;
    float v = std::clamp(g_eye_height.load(std::memory_order_relaxed) - kEyeHeightStep,
                         kMinEyeHeight, kMaxEyeHeight);
    v = std::round(v * 100.0f) / 100.0f;
    g_eye_height.store(v, std::memory_order_relaxed);
    persist_mod_prefs();
    std::printf("[mods] Eye Height: %.2f m\n", v);
    [self syncMenuState];
}

- (void)increaseFOV:(id)sender {
    (void)sender;
    float v = std::clamp(g_fov_deg.load(std::memory_order_relaxed) + kFovStepDeg,
                         kMinFovDeg, kMaxFovDeg);
    g_fov_deg.store(v, std::memory_order_relaxed);
    persist_mod_prefs();
    std::printf("[mods] Field of View: %.0f deg\n", v);
    [self syncMenuState];
}

- (void)decreaseFOV:(id)sender {
    (void)sender;
    float v = std::clamp(g_fov_deg.load(std::memory_order_relaxed) - kFovStepDeg,
                         kMinFovDeg, kMaxFovDeg);
    g_fov_deg.store(v, std::memory_order_relaxed);
    persist_mod_prefs();
    std::printf("[mods] Field of View: %.0f deg\n", v);
    [self syncMenuState];
}

- (void)toggleInvertMouseY:(id)sender {
    (void)sender;
    bool next = !g_invert_mouse_y.load(std::memory_order_relaxed);
    g_invert_mouse_y.store(next, std::memory_order_relaxed);
    persist_mod_prefs();
    std::printf("[mods] Invert Mouse Y: %s\n", next ? "ON" : "OFF");
    [self syncMenuState];
}

- (void)resetFirstPersonSettings:(id)sender {
    (void)sender;
    g_eye_height.store(kDefaultEyeHeight, std::memory_order_relaxed);
    g_fov_deg.store(kDefaultFovDeg, std::memory_order_relaxed);
    g_invert_mouse_y.store(false, std::memory_order_relaxed);
    g_fp_pitch_deg = 0.0f;
    persist_mod_prefs();
    std::printf("[mods] Reset First Person settings (eye=%.2f m, fov=%.0f deg, invertY=OFF)\n",
                kDefaultEyeHeight, kDefaultFovDeg);
    [self syncMenuState];
}

- (void)menuDidBeginTracking:(NSNotification*)note {
    (void)note;
    g_menu_tracking.store(true, std::memory_order_relaxed);
    set_cursor_locked(false);
}

- (void)menuDidEndTracking:(NSNotification*)note {
    (void)note;
    g_menu_tracking.store(false, std::memory_order_relaxed);
}

- (void)syncMenuState {
    if (self.firstPersonItem) {
        self.firstPersonItem.state = g_mod_first_person.load(std::memory_order_relaxed)
            ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (self.eyeHeightLabelItem) {
        self.eyeHeightLabelItem.title = [NSString stringWithFormat:@"Eye Height: %.2f m",
                                         g_eye_height.load(std::memory_order_relaxed)];
    }
    if (self.fovLabelItem) {
        self.fovLabelItem.title = [NSString stringWithFormat:@"Field of View: %.0f°",
                                   g_fov_deg.load(std::memory_order_relaxed)];
    }
    if (self.invertYItem) {
        self.invertYItem.state = g_invert_mouse_y.load(std::memory_order_relaxed)
            ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

@end

static SCITModsMenuController* g_mods_menu_ctrl = nil;

bool mods_is_first_person_enabled() {
    return g_mod_first_person.load(std::memory_order_relaxed);
}

void mods_set_first_person_enabled(bool enabled) {
    g_mod_first_person.store(enabled, std::memory_order_relaxed);
    if (!enabled) {
        g_fp_pitch_deg = 0.0f;
        set_cursor_locked(false);
    }
    std::printf("[mods] First Person POV: %s\n", enabled ? "ON" : "OFF");
    if (g_mods_menu_ctrl) {
        dispatch_block_t sync = ^{
            [g_mods_menu_ctrl syncMenuState];
        };
        if ([NSThread isMainThread]) sync();
        else dispatch_async(dispatch_get_main_queue(), sync);
    }
}

static NSMenuItem* make_cmd_item(NSString* title, SEL action, NSString* key, id target) {
    NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
    if (key.length > 0) {
        [item setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
    }
    [item setTarget:target];
    return item;
}

void mods_install_macos_menu() {
    dispatch_block_t install = ^{
        NSMenu* mainMenu = [NSApp mainMenu];
        if (!mainMenu) return;

        if (!g_mods_menu_ctrl) {
            g_mods_menu_ctrl = [[SCITModsMenuController alloc] init];
            NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
            [nc addObserver:g_mods_menu_ctrl
                   selector:@selector(menuDidBeginTracking:)
                       name:NSMenuDidBeginTrackingNotification
                     object:nil];
            [nc addObserver:g_mods_menu_ctrl
                   selector:@selector(menuDidEndTracking:)
                       name:NSMenuDidEndTrackingNotification
                     object:nil];
        }

        // Guard against duplicate insertion
        for (NSMenuItem* item in mainMenu.itemArray) {
            if ([item.title isEqualToString:@"Mods"]) {
                [g_mods_menu_ctrl syncMenuState];
                return;
            }
        }

        NSMenuItem* modsMenuItem = [[NSMenuItem alloc] initWithTitle:@"Mods" action:nil keyEquivalent:@""];
        NSMenu* modsSubmenu = [[NSMenu alloc] initWithTitle:@"Mods"];
        [modsSubmenu setAutoenablesItems:NO];

        NSMenuItem* fpItem = make_cmd_item(@"First Person POV", @selector(toggleFirstPersonPOV:), @"1", g_mods_menu_ctrl);
        g_mods_menu_ctrl.firstPersonItem = fpItem;
        [modsSubmenu addItem:fpItem];

        [modsSubmenu addItem:[NSMenuItem separatorItem]];

        NSMenuItem* eyeHeader = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
        [eyeHeader setEnabled:NO];
        g_mods_menu_ctrl.eyeHeightLabelItem = eyeHeader;
        [modsSubmenu addItem:eyeHeader];
        [modsSubmenu addItem:make_cmd_item(@"Raise Eye Height (+0.10 m)", @selector(raiseEyeHeight:), @"]", g_mods_menu_ctrl)];
        [modsSubmenu addItem:make_cmd_item(@"Lower Eye Height (-0.10 m)", @selector(lowerEyeHeight:), @"[", g_mods_menu_ctrl)];

        [modsSubmenu addItem:[NSMenuItem separatorItem]];

        NSMenuItem* fovHeader = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
        [fovHeader setEnabled:NO];
        g_mods_menu_ctrl.fovLabelItem = fovHeader;
        [modsSubmenu addItem:fovHeader];
        [modsSubmenu addItem:make_cmd_item(@"Increase FOV (+5°)", @selector(increaseFOV:), @"=", g_mods_menu_ctrl)];
        [modsSubmenu addItem:make_cmd_item(@"Decrease FOV (-5°)", @selector(decreaseFOV:), @"-", g_mods_menu_ctrl)];

        [modsSubmenu addItem:[NSMenuItem separatorItem]];

        NSMenuItem* invItem = make_cmd_item(@"Invert Mouse Y", @selector(toggleInvertMouseY:), @"", g_mods_menu_ctrl);
        g_mods_menu_ctrl.invertYItem = invItem;
        [modsSubmenu addItem:invItem];
        [modsSubmenu addItem:make_cmd_item(@"Reset First Person Settings", @selector(resetFirstPersonSettings:), @"0", g_mods_menu_ctrl)];

        [g_mods_menu_ctrl syncMenuState];
        [modsMenuItem setSubmenu:modsSubmenu];

        // Insert right after the main app menu item (index 0)
        NSInteger insertIdx = (mainMenu.numberOfItems >= 1) ? 1 : 0;
        [mainMenu insertItem:modsMenuItem atIndex:insertIdx];

        if (g_debug_mods) {
            std::printf("[mods] Installed 'Mods' menu at index %ld (menu bar:", (long)insertIdx);
            for (NSMenuItem* it in mainMenu.itemArray) {
                std::printf(" [%s]", [it.title UTF8String]);
            }
            std::printf(")\n");
        }
    };

    if ([NSThread isMainThread]) install();
    else dispatch_async(dispatch_get_main_queue(), install);
}

void register_mod_hooks() {
    // Load persisted user preferences (eye height, FOV, invert Y)
    NSUserDefaults* defs = [NSUserDefaults standardUserDefaults];
    if ([defs objectForKey:kPrefEyeHeight]) {
        float v = std::clamp([defs floatForKey:kPrefEyeHeight], kMinEyeHeight, kMaxEyeHeight);
        g_eye_height.store(v, std::memory_order_relaxed);
    }
    if ([defs objectForKey:kPrefFovDeg]) {
        float v = std::clamp([defs floatForKey:kPrefFovDeg], kMinFovDeg, kMaxFovDeg);
        g_fov_deg.store(v, std::memory_order_relaxed);
    }
    if ([defs objectForKey:kPrefInvertY]) {
        g_invert_mouse_y.store([defs boolForKey:kPrefInvertY], std::memory_order_relaxed);
    }

    // Optional environment overrides
    if (const char* dbg = std::getenv("SCIT_DEBUG_MODS")) {
        g_debug_mods = (dbg[0] != '\0' && dbg[0] != '0');
    }
    if (const char* fp = std::getenv("SCIT_FIRST_PERSON")) {
        if (fp[0] != '\0' && fp[0] != '0') {
            g_mod_first_person.store(true, std::memory_order_relaxed);
        }
    }
    if (const char* ey = std::getenv("SCIT_FP_EYE_Y")) {
        float v = std::strtof(ey, nullptr);
        if (v >= kMinEyeHeight && v <= kMaxEyeHeight) g_eye_height.store(v, std::memory_order_relaxed);
    }
    if (const char* ef = std::getenv("SCIT_FP_EYE_FWD")) {
        float v = std::strtof(ef, nullptr);
        if (v >= -1.0f && v <= 1.0f) g_eye_forward = v;
    }
    if (const char* fv = std::getenv("SCIT_FP_FOV")) {
        float v = std::strtof(fv, nullptr);
        if (v >= kMinFovDeg && v <= kMaxFovDeg) g_fov_deg.store(v, std::memory_order_relaxed);
    }
    if (const char* ps = std::getenv("SCIT_FP_SENS")) {
        float v = std::strtof(ps, nullptr);
        if (v > 0.01f && v < 5.0f) g_pitch_sens = v;
    }

    g_scratch_mat_va = guest_alloc_static(96u, 16u);

    bool ok1 = thunk_hook_guest_fn(kVaCGameUpdate, hook_cgame_update, &g_orig_cgame_update);
    bool ok2 = thunk_hook_guest_fn(kVaCGameRender, hook_cgame_render, &g_orig_cgame_render);
    bool ok3 = thunk_hook_guest_fn(kVaCamTransformGetMat, hook_cam_get_matrix, &g_orig_cam_get_matrix);

    if (ok1 && ok2 && ok3) {
        std::printf("[mods] Registered First Person POV hooks (eye_y=%.2fm, eye_fwd=%.2fm, fov=%.0fdeg, sens=%.2f, default=%s)\n",
                    g_eye_height.load(std::memory_order_relaxed), g_eye_forward,
                    g_fov_deg.load(std::memory_order_relaxed), g_pitch_sens,
                    g_mod_first_person.load(std::memory_order_relaxed) ? "ON" : "OFF");
    } else {
        std::fprintf(stderr, "[mods] WARNING: hook registration partial (update=%d render=%d cam=%d)\n",
                     (int)ok1, (int)ok2, (int)ok3);
    }
}
