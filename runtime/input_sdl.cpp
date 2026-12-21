#include "thunk_bridge.hpp"
#include "guest_mem.hpp"
#include <SDL.h>
#include <cstdio>
#include <cstring>
#include <vector>

extern void win32_pump_sdl_events();

// DirectInput key state (256 DIK_* bytes) + mouse deltas/buttons
static uint8_t g_dik_keys[256] = {};
static int32_t g_mouse_dx = 0;
static int32_t g_mouse_dy = 0;
static int32_t g_mouse_dz = 0;
static uint8_t g_mouse_btns[4] = {};
static SDL_GameController* g_gamepad = nullptr;
static bool g_suppress_jump_for_sleigh = false;

void input_sdl_set_suppress_jump(bool suppress) {
    g_suppress_jump_for_sleigh = suppress;
}

// Map SDL_Scancode to DirectInput DIK_* code
static uint8_t sdl_scancode_to_dik(SDL_Scancode sc) {
    switch (sc) {
        case SDL_SCANCODE_ESCAPE: return 0x01;
        case SDL_SCANCODE_1: return 0x02; case SDL_SCANCODE_2: return 0x03;
        case SDL_SCANCODE_3: return 0x04; case SDL_SCANCODE_4: return 0x05;
        case SDL_SCANCODE_5: return 0x06; case SDL_SCANCODE_6: return 0x07;
        case SDL_SCANCODE_7: return 0x08; case SDL_SCANCODE_8: return 0x09;
        case SDL_SCANCODE_9: return 0x0A; case SDL_SCANCODE_0: return 0x0B;
        case SDL_SCANCODE_MINUS: return 0x0C; case SDL_SCANCODE_EQUALS: return 0x0D;
        case SDL_SCANCODE_BACKSPACE: return 0x0E; case SDL_SCANCODE_TAB: return 0x0F;
        case SDL_SCANCODE_Q: return 0x10; case SDL_SCANCODE_W: return 0x11;
        case SDL_SCANCODE_E: return 0x12; case SDL_SCANCODE_R: return 0x13;
        case SDL_SCANCODE_T: return 0x14; case SDL_SCANCODE_Y: return 0x15;
        case SDL_SCANCODE_U: return 0x16; case SDL_SCANCODE_I: return 0x17;
        case SDL_SCANCODE_O: return 0x18; case SDL_SCANCODE_P: return 0x19;
        case SDL_SCANCODE_LEFTBRACKET: return 0x1A; case SDL_SCANCODE_RIGHTBRACKET: return 0x1B;
        case SDL_SCANCODE_RETURN: return 0x1C; case SDL_SCANCODE_LCTRL: return 0x1D;
        case SDL_SCANCODE_A: return 0x1E; case SDL_SCANCODE_S: return 0x1F;
        case SDL_SCANCODE_D: return 0x20; case SDL_SCANCODE_F: return 0x21;
        case SDL_SCANCODE_G: return 0x22; case SDL_SCANCODE_H: return 0x23;
        case SDL_SCANCODE_J: return 0x24; case SDL_SCANCODE_K: return 0x25;
        case SDL_SCANCODE_L: return 0x26; case SDL_SCANCODE_SEMICOLON: return 0x27;
        case SDL_SCANCODE_APOSTROPHE: return 0x28; case SDL_SCANCODE_GRAVE: return 0x29;
        case SDL_SCANCODE_LSHIFT: return 0x2A; case SDL_SCANCODE_BACKSLASH: return 0x2B;
        case SDL_SCANCODE_Z: return 0x2C; case SDL_SCANCODE_X: return 0x2D;
        case SDL_SCANCODE_C: return 0x2E; case SDL_SCANCODE_V: return 0x2F;
        case SDL_SCANCODE_B: return 0x30; case SDL_SCANCODE_N: return 0x31;
        case SDL_SCANCODE_M: return 0x32; case SDL_SCANCODE_COMMA: return 0x33;
        case SDL_SCANCODE_PERIOD: return 0x34; case SDL_SCANCODE_SLASH: return 0x35;
        case SDL_SCANCODE_RSHIFT: return 0x36; case SDL_SCANCODE_KP_MULTIPLY: return 0x37;
        case SDL_SCANCODE_LALT: return 0x38; case SDL_SCANCODE_SPACE: return 0x39;
        case SDL_SCANCODE_CAPSLOCK: return 0x3A;
        case SDL_SCANCODE_F1: return 0x3B; case SDL_SCANCODE_F2: return 0x3C;
        case SDL_SCANCODE_F3: return 0x3D; case SDL_SCANCODE_F4: return 0x3E;
        case SDL_SCANCODE_F5: return 0x3F; case SDL_SCANCODE_F6: return 0x40;
        case SDL_SCANCODE_F7: return 0x41; case SDL_SCANCODE_F8: return 0x42;
        case SDL_SCANCODE_F9: return 0x43; case SDL_SCANCODE_F10: return 0x44;
        case SDL_SCANCODE_NUMLOCKCLEAR: return 0x45; case SDL_SCANCODE_SCROLLLOCK: return 0x46;
        case SDL_SCANCODE_KP_7: return 0x47; case SDL_SCANCODE_KP_8: return 0x48;
        case SDL_SCANCODE_KP_9: return 0x49; case SDL_SCANCODE_KP_MINUS: return 0x4A;
        case SDL_SCANCODE_KP_4: return 0x4B; case SDL_SCANCODE_KP_5: return 0x4C;
        case SDL_SCANCODE_KP_6: return 0x4D; case SDL_SCANCODE_KP_PLUS: return 0x4E;
        case SDL_SCANCODE_KP_1: return 0x4F; case SDL_SCANCODE_KP_2: return 0x50;
        case SDL_SCANCODE_KP_3: return 0x51; case SDL_SCANCODE_KP_0: return 0x52;
        case SDL_SCANCODE_KP_PERIOD: return 0x53;
        case SDL_SCANCODE_F11: return 0x57; case SDL_SCANCODE_F12: return 0x58;
        case SDL_SCANCODE_KP_ENTER: return 0x9C; case SDL_SCANCODE_RCTRL: return 0x9D;
        case SDL_SCANCODE_KP_DIVIDE: return 0xB5; case SDL_SCANCODE_RALT: return 0xB8;
        case SDL_SCANCODE_PAUSE: return 0xC5; case SDL_SCANCODE_HOME: return 0xC7;
        case SDL_SCANCODE_UP: return 0xC8; case SDL_SCANCODE_PAGEUP: return 0xC9;
        case SDL_SCANCODE_LEFT: return 0xCB; case SDL_SCANCODE_RIGHT: return 0xCD;
        case SDL_SCANCODE_END: return 0xCF; case SDL_SCANCODE_DOWN: return 0xD0;
        case SDL_SCANCODE_PAGEDOWN: return 0xD1; case SDL_SCANCODE_INSERT: return 0xD2;
        case SDL_SCANCODE_DELETE: return 0xD3;
        default: return 0;
    }
}

void input_sdl_handle_event(const SDL_Event& ev) {
    switch (ev.type) {
        case SDL_KEYDOWN: {
            uint8_t dik = sdl_scancode_to_dik(ev.key.keysym.scancode);
            if (dik) g_dik_keys[dik] = 0x80u;
            break;
        }
        case SDL_KEYUP: {
            uint8_t dik = sdl_scancode_to_dik(ev.key.keysym.scancode);
            if (dik) g_dik_keys[dik] = 0x00u;
            break;
        }
        case SDL_MOUSEMOTION:
            g_mouse_dx += ev.motion.xrel;
            g_mouse_dy += ev.motion.yrel;
            break;
        case SDL_MOUSEWHEEL:
            g_mouse_dz += ev.wheel.y * 120;
            break;
        case SDL_MOUSEBUTTONDOWN:
        case SDL_MOUSEBUTTONUP: {
            uint8_t v = (ev.type == SDL_MOUSEBUTTONDOWN) ? 0x80u : 0x00u;
            if (ev.button.button == SDL_BUTTON_LEFT)   g_mouse_btns[0] = v;
            if (ev.button.button == SDL_BUTTON_RIGHT)  g_mouse_btns[1] = v;
            if (ev.button.button == SDL_BUTTON_MIDDLE) g_mouse_btns[2] = v;
            break;
        }
        case SDL_CONTROLLERDEVICEADDED:
            if (!g_gamepad) g_gamepad = SDL_GameControllerOpen(ev.cdevice.which);
            break;
        case SDL_CONTROLLERDEVICEREMOVED:
            if (g_gamepad) { SDL_GameControllerClose(g_gamepad); g_gamepad = nullptr; }
            break;
        default: break;
    }
}

// --- DirectInput8 COM Objects ---
enum DiDevType { DI_DEV_KEYBOARD = 1, DI_DEV_MOUSE = 2, DI_DEV_JOYSTICK = 3 };
struct DiDevice {
    DiDevType type;
    uint32_t data_fmt_size = 0;
};

static uint32_t g_di8_vtable = 0;
static uint32_t g_didev_vtable = 0;

// IDirectInputDevice8A methods (all __stdcall with `this` at stack_arg(0))
static void didev_QI(CpuCtx* ctx)      { ret_stdcall(ctx, 3, 0x80004002u); }
static void didev_AddRef(CpuCtx* ctx)  { ret_stdcall(ctx, 1, 2); }
static void didev_Release(CpuCtx* ctx) { ret_stdcall(ctx, 1, 0); }
static void didev_Ok_1(CpuCtx* ctx)    { ret_stdcall(ctx, 1, 0); }
static void didev_Ok_2(CpuCtx* ctx)    { ret_stdcall(ctx, 2, 0); }
static void didev_Ok_3(CpuCtx* ctx)    { ret_stdcall(ctx, 3, 0); }
static void didev_Ok_4(CpuCtx* ctx)    { ret_stdcall(ctx, 4, 0); }
static void didev_Ok_5(CpuCtx* ctx)    { ret_stdcall(ctx, 5, 0); }

static void didev_GetDeviceState(CpuCtx* ctx) {
    DiDevice* dev = (DiDevice*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t cb   = stack_arg(ctx, 1);
    uint32_t dst  = stack_arg(ctx, 2);
    win32_pump_sdl_events();
    if (!dst || !dev) { ret_stdcall(ctx, 3, 0); return; }
    std::memset(MEM_PTR(dst), 0, cb);
    if (dev->type == DI_DEV_KEYBOARD) {
        std::memcpy(MEM_PTR(dst), g_dik_keys, std::min<uint32_t>(cb, 256));
        if (g_suppress_jump_for_sleigh && cb > 0x39u) {
            MEM8(dst + 0x39u) = 0x00u; // suppress Space jump while climbing on Flying Sleigh
        }
    } else if (dev->type == DI_DEV_MOUSE && cb >= 16) {
        // DIMOUSESTATE / DIMOUSESTATE2
        MEM32(dst + 0) = (uint32_t)g_mouse_dx;
        MEM32(dst + 4) = (uint32_t)g_mouse_dy;
        MEM32(dst + 8) = (uint32_t)g_mouse_dz;
        g_mouse_dx = g_mouse_dy = g_mouse_dz = 0;
        for (int i = 0; i < 4; i++) MEM8(dst + 12 + i) = g_mouse_btns[i];
    }
    ret_stdcall(ctx, 3, 0);
}

static void didev_GetDeviceData(CpuCtx* ctx) {
    uint32_t in_out = stack_arg(ctx, 3);
    if (in_out) MEM32(in_out) = 0;
    ret_stdcall(ctx, 5, 0);
}

static void didev_GetCapabilities(CpuCtx* ctx) {
    uint32_t caps = stack_arg(ctx, 1);
    if (caps) { std::memset(MEM_PTR(caps), 0, 44); MEM32(caps) = 44; }
    ret_stdcall(ctx, 2, 0);
}

static uint32_t ensure_didev_vtable() {
    if (!g_didev_vtable) {
        std::vector<ComMethodDef> m = {
            {"QueryInterface", didev_QI},            // 0
            {"AddRef", didev_AddRef},                // 1
            {"Release", didev_Release},              // 2
            {"GetCapabilities", didev_GetCapabilities}, // 3
            {"EnumObjects", didev_Ok_4},             // 4
            {"GetProperty", didev_Ok_3},             // 5
            {"SetProperty", didev_Ok_3},             // 6
            {"Acquire", didev_Ok_1},                 // 7
            {"Unacquire", didev_Ok_1},               // 8
            {"GetDeviceState", didev_GetDeviceState},// 9
            {"GetDeviceData", didev_GetDeviceData},  // 10
            {"SetDataFormat", didev_Ok_2},           // 11
            {"SetEventNotification", didev_Ok_2},    // 12
            {"SetCooperativeLevel", didev_Ok_3},     // 13
            {"GetObjectInfo", didev_Ok_4},           // 14
            {"GetDeviceInfo", didev_Ok_2},           // 15
            {"RunControlPanel", didev_Ok_3},         // 16
            {"Initialize", didev_Ok_4},              // 17
            {"CreateEffect", didev_Ok_5},            // 18
            {"EnumEffects", didev_Ok_4},             // 19
            {"GetEffectInfo", didev_Ok_3},           // 20
            {"GetForceFeedbackState", didev_Ok_2},   // 21
            {"SendForceFeedbackCommand", didev_Ok_2},// 22
            {"EnumCreatedEffectObjects", didev_Ok_4},// 23
            {"Escape", didev_Ok_2},                  // 24
            {"Poll", didev_Ok_1},                    // 25
            {"SendDeviceData", didev_Ok_5},          // 26
            {"EnumEffectsInFile", didev_Ok_5},       // 27
            {"WriteEffectToFile", didev_Ok_5},       // 28
            {"BuildActionMap", didev_Ok_4},          // 29
            {"SetActionMap", didev_Ok_4},            // 30
            {"GetImageInfo", didev_Ok_2},            // 31
        };
        g_didev_vtable = build_com_vtable("IDirectInputDevice8A", m);
    }
    return g_didev_vtable;
}

static void di8_CreateDevice(CpuCtx* ctx) {
    uint32_t rguid = stack_arg(ctx, 1);
    uint32_t out_pp = stack_arg(ctx, 2);
    uint32_t d1 = rguid ? MEM32(rguid) : 0;
    DiDevice* dev = new DiDevice();
    // GUID_SysKeyboard = 6F1D2B61, GUID_SysMouse = 6F1D2B60
    if (d1 == 0x6F1D2B60u) dev->type = DI_DEV_MOUSE;
    else if (d1 == 0x6F1D2B61u) dev->type = DI_DEV_KEYBOARD;
    else dev->type = DI_DEV_JOYSTICK;
    uint32_t obj = alloc_com_object(ensure_didev_vtable(), dev);
    if (out_pp) MEM32(out_pp) = obj;
    std::printf("[dinput8] CreateDevice(guid=0x%08X type=%d) -> 0x%08X\n", d1, (int)dev->type, obj);
    ret_stdcall(ctx, 4, 0);
}

static void di8_EnumDevices(CpuCtx* ctx) {
    ret_stdcall(ctx, 5, 0); // DI_OK (0 devices enumerated, keyboard/mouse created directly)
}

static void dinput8_Create(CpuCtx* ctx) {
    uint32_t out_pp = stack_arg(ctx, 3);
    if (!g_di8_vtable) {
        std::vector<ComMethodDef> m = {
            {"QueryInterface", didev_QI},
            {"AddRef", didev_AddRef},
            {"Release", didev_Release},
            {"CreateDevice", di8_CreateDevice},
            {"EnumDevices", di8_EnumDevices},
            {"GetDeviceStatus", didev_Ok_2},
            {"RunControlPanel", didev_Ok_3},
            {"Initialize", didev_Ok_3},
            {"FindDevice", didev_Ok_4},
            {"EnumDevicesBySemantics", didev_Ok_5},
            {"ConfigureDevices", didev_Ok_5},
        };
        g_di8_vtable = build_com_vtable("IDirectInput8A", m);
    }
    uint32_t obj = alloc_com_object(g_di8_vtable, nullptr);
    if (out_pp) MEM32(out_pp) = obj;
    std::printf("[dinput8] DirectInput8Create -> 0x%08X\n", obj);
    ret_stdcall(ctx, 5, 0);
}

// --- XInput 1.3 (Ordinals #2 = XInputGetState, #3 = XInputSetState, #5 = XInputGetCapabilities) ---
static void xinput_GetState(CpuCtx* ctx) {
    uint32_t idx = stack_arg(ctx, 0);
    uint32_t state_va = stack_arg(ctx, 1);
    if (idx != 0 || !g_gamepad) {
        ret_stdcall(ctx, 2, 1167u); // ERROR_DEVICE_NOT_CONNECTED
        return;
    }
    static uint32_t pkt = 1;
    std::memset(MEM_PTR(state_va), 0, 16);
    MEM32(state_va + 0) = pkt++;
    uint16_t btns = 0;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_DPAD_UP))        btns |= 0x0001;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_DPAD_DOWN))      btns |= 0x0002;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_DPAD_LEFT))      btns |= 0x0004;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_DPAD_RIGHT))     btns |= 0x0008;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_START))          btns |= 0x0010;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_BACK))           btns |= 0x0020;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_LEFTSTICK))      btns |= 0x0040;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_RIGHTSTICK))     btns |= 0x0080;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_LEFTSHOULDER))   btns |= 0x0100;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_RIGHTSHOULDER))  btns |= 0x0200;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_A) && !g_suppress_jump_for_sleigh) btns |= 0x1000;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_B))              btns |= 0x2000;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_X))              btns |= 0x4000;
    if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_Y))              btns |= 0x8000;
    MEM16(state_va + 4) = btns;
    MEM8(state_va + 6)  = (uint8_t)(SDL_GameControllerGetAxis(g_gamepad, SDL_CONTROLLER_AXIS_TRIGGERLEFT) >> 7);
    MEM8(state_va + 7)  = (uint8_t)(SDL_GameControllerGetAxis(g_gamepad, SDL_CONTROLLER_AXIS_TRIGGERRIGHT) >> 7);
    MEM16(state_va + 8)  = (uint16_t)SDL_GameControllerGetAxis(g_gamepad, SDL_CONTROLLER_AXIS_LEFTX);
    MEM16(state_va + 10) = (uint16_t)(-SDL_GameControllerGetAxis(g_gamepad, SDL_CONTROLLER_AXIS_LEFTY));
    MEM16(state_va + 12) = (uint16_t)SDL_GameControllerGetAxis(g_gamepad, SDL_CONTROLLER_AXIS_RIGHTX);
    MEM16(state_va + 14) = (uint16_t)(-SDL_GameControllerGetAxis(g_gamepad, SDL_CONTROLLER_AXIS_RIGHTY));
    ret_stdcall(ctx, 2, 0); // ERROR_SUCCESS
}

static void xinput_SetState(CpuCtx* ctx) {
    uint32_t idx = stack_arg(ctx, 0);
    ret_stdcall(ctx, 2, (idx == 0 && g_gamepad) ? 0u : 1167u);
}

static void xinput_GetCapabilities(CpuCtx* ctx) {
    uint32_t idx = stack_arg(ctx, 0);
    uint32_t cap = stack_arg(ctx, 2);
    if (idx != 0 || !g_gamepad) { ret_stdcall(ctx, 3, 1167u); return; }
    if (cap) { std::memset(MEM_PTR(cap), 0, 20); MEM8(cap) = 1; MEM8(cap + 1) = 1; }
    ret_stdcall(ctx, 3, 0);
}

static void xinput_Enable(CpuCtx* ctx) {
    // Ordinal #5 in XINPUT1_3.dll is XInputEnable(BOOL enable) -> 1 arg!
    ret_stdcall(ctx, 1, 0);
}

void input_sdl_get_sleigh_inputs(bool& hold_sleigh, bool& hold_climb, bool& hold_descend,
                                 float& fwd_axis, float& turn_axis) {
    win32_pump_sdl_events();
    int numkeys = 0;
    const Uint8* ks = SDL_GetKeyboardState(&numkeys);
    auto key_down = [&](SDL_Scancode sc, uint8_t dik) -> bool {
        if (g_dik_keys[dik] & 0x80u) return true;
        return ks && (int)sc < numkeys && ks[sc] != 0;
    };
    SDL_Keymod mods = SDL_GetModState();

    bool shift_down = key_down(SDL_SCANCODE_LSHIFT, 0x2Au) ||
                      key_down(SDL_SCANCODE_RSHIFT, 0x36u) ||
                      ((mods & KMOD_SHIFT) != 0);
    bool space_down = key_down(SDL_SCANCODE_SPACE, 0x39u);
    bool ctrl_down  = key_down(SDL_SCANCODE_LCTRL, 0x1Du) ||
                      key_down(SDL_SCANCODE_RCTRL, 0x9Du) ||
                      ((mods & KMOD_CTRL) != 0);
    float fwd = 0.0f;
    if (key_down(SDL_SCANCODE_UP, 0xC8u)   || key_down(SDL_SCANCODE_W, 0x11u)) fwd += 1.0f;
    if (key_down(SDL_SCANCODE_DOWN, 0xD0u) || key_down(SDL_SCANCODE_S, 0x1Fu)) fwd -= 1.0f;
    float turn = 0.0f;
    if (key_down(SDL_SCANCODE_RIGHT, 0xCDu) || key_down(SDL_SCANCODE_D, 0x20u)) turn += 1.0f;
    if (key_down(SDL_SCANCODE_LEFT, 0xCBu)  || key_down(SDL_SCANCODE_A, 0x1Eu)) turn -= 1.0f;

    if (g_gamepad) {
        if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_LEFTSHOULDER) ||
            SDL_GameControllerGetAxis(g_gamepad, SDL_CONTROLLER_AXIS_TRIGGERLEFT) > 12000) {
            shift_down = true;
        }
        if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_A)) space_down = true;
        if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_B)) ctrl_down  = true;
        if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_DPAD_UP))    fwd  =  1.0f;
        if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_DPAD_DOWN))  fwd  = -1.0f;
        if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_DPAD_RIGHT)) turn =  1.0f;
        if (SDL_GameControllerGetButton(g_gamepad, SDL_CONTROLLER_BUTTON_DPAD_LEFT))  turn = -1.0f;
        float lx = (float)SDL_GameControllerGetAxis(g_gamepad, SDL_CONTROLLER_AXIS_LEFTX) / 32767.0f;
        float ly = -(float)SDL_GameControllerGetAxis(g_gamepad, SDL_CONTROLLER_AXIS_LEFTY) / 32767.0f;
        if (lx >  0.2f || lx < -0.2f) turn = lx;
        if (ly >  0.2f || ly < -0.2f) fwd  = ly;
    }
    hold_sleigh  = shift_down;
    hold_climb   = space_down;
    hold_descend = ctrl_down;
    fwd_axis     = fwd;
    turn_axis    = turn;
}

void register_input_stubs() {
    register_import("dinput8.dll", "DirectInput8Create", dinput8_Create);
    register_import_ord("xinput1_3.dll", 2, xinput_GetState);
    register_import_ord("xinput1_3.dll", 3, xinput_SetState);
    register_import_ord("xinput1_3.dll", 4, xinput_GetCapabilities);
    register_import_ord("xinput1_3.dll", 5, xinput_Enable);
}
