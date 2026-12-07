#pragma once
#include <cstdint>
#include <string>

#ifdef __APPLE__
#include <TargetConditionals.h>
#endif

#if defined(TARGET_OS_IOS) && TARGET_OS_IOS

// ============================================================================
// Native iOS Platform Bridge (UIKit + CAMetalLayer + GameController + Touch)
// ============================================================================

struct IosGamepadState {
    bool     connected = false;
    uint16_t buttons = 0;       // XInput bitmask (DPAD, START, BACK, A/B/X/Y, LB/RB, L3/R3)
    uint8_t  left_trigger = 0;  // 0..255
    uint8_t  right_trigger = 0; // 0..255
    int16_t  lx = 0, ly = 0;    // -32768..32767 (XInput convention: +Y is UP)
    int16_t  rx = 0, ry = 0;
};

struct IosTouchEvent {
    uint32_t msg;    // WM_MOUSEMOVE (0x200), WM_LBUTTONDOWN (0x201), WM_LBUTTONUP (0x202), WM_KEYDOWN/UP
    uint32_t wparam;
    uint32_t lparam;
};

// Metal layer & screen geometry (landscape native pixels)
void*    ios_get_metal_layer(); // returns (__bridge void*)CAMetalLayer*
void     ios_metal_layer_ready(); // starts CAMetalDisplayLink after CAMetalLayer is configured
void*    ios_acquire_next_drawable(); // returns CFBridgingRetain'd id<CAMetalDrawable> (caller must CFBridgingRelease)
uint32_t ios_get_live_display_hz(); // measured live display link refresh rate in Hz
void     ios_get_screen_pixels(uint32_t& out_w, uint32_t& out_h);
float    ios_get_screen_scale();
uint32_t ios_get_display_refresh_hz();
void     ios_get_view_points(int& out_w, int& out_h);

// Lifecycle & GPU/Audio suspension
bool     ios_is_backgrounded();
void     ios_configure_audio_session();
// Monotonic mach_absolute_time ticks with backgrounded/inactive intervals subtracted
uint64_t ios_get_monotonic_mach_ticks();
// Ensure calling thread stays on Apple Silicon Performance cores (QOS_CLASS_USER_INTERACTIVE)
void     ios_boost_game_thread_qos();
// Current iOS thermal state (0=Nominal, 1=Fair, 2=Serious, 3=Critical)
int      ios_get_thermal_state();

// Paths inside the iOS app bundle & sandbox
std::string ios_get_bundle_game_dir();
std::string ios_get_save_dir();

// Input polling (physical GCController + native on-screen touch overlay)
void     ios_poll_gamepad(IosGamepadState& out);
void     ios_poll_keyboard(uint8_t out_dik[256]);
void     ios_poll_mouse(int32_t& out_dx, int32_t& out_dy, int32_t& out_dz, uint8_t out_btns[4]);
void     ios_get_cursor_pos(int& out_x, int& out_y);
void     ios_drain_win_messages(void (*push_fn)(uint32_t msg, uint32_t wp, uint32_t lp));

// Entry point called on dedicated high-priority game pthread from SCITiOSAppDelegate
int      scit_run_game_main(int argc, char** argv);

// Runtime hooks called by SCITiOSAppDelegate when backgrounding/foregrounding
void     d3d9_ios_wait_for_gpu_idle();
void     fmod_ios_set_paused(bool paused);
void     win32_flush_guest_settings_to_ini();

#endif // TARGET_OS_IOS
