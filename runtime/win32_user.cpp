#include "thunk_bridge.hpp"
#include "guest_mem.hpp"
#include <SDL.h>
#include <SDL_metal.h>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <string>
#include <unordered_map>
#include <deque>
#include <mutex>

// Shared SDL2 window state (also accessed by d3d9_metal.mm and input_sdl.cpp)
SDL_Window*    g_sdl_window = nullptr;
SDL_MetalView  g_sdl_metal_view = nullptr;
int            g_win_width = 1280;
int            g_win_height = 720;
bool           g_quit_requested = false;
uint32_t       g_wndproc_va = 0;

struct WinMsg {
    uint32_t hwnd;
    uint32_t msg;
    uint32_t wparam;
    uint32_t lparam;
};
static std::deque<WinMsg> g_msg_queue;

// Map SDL_Keycode / SDL_Scancode to Win32 VK_* codes
static uint32_t sdl_to_vk(SDL_Keycode k) {
    if (k >= SDLK_a && k <= SDLK_z) return 'A' + (k - SDLK_a);
    if (k >= SDLK_0 && k <= SDLK_9) return '0' + (k - SDLK_0);
    switch (k) {
        case SDLK_RETURN:    return 0x0D;
        case SDLK_ESCAPE:    return 0x1B;
        case SDLK_SPACE:     return 0x20;
        case SDLK_BACKSPACE: return 0x08;
        case SDLK_TAB:       return 0x09;
        case SDLK_LEFT:      return 0x25;
        case SDLK_UP:        return 0x26;
        case SDLK_RIGHT:     return 0x27;
        case SDLK_DOWN:      return 0x28;
        case SDLK_LSHIFT: case SDLK_RSHIFT: return 0x10;
        case SDLK_LCTRL:  case SDLK_RCTRL:  return 0x11;
        case SDLK_LALT:   case SDLK_RALT:   return 0x12;
        case SDLK_F1:  return 0x70;
        case SDLK_F2:  return 0x71;
        case SDLK_F3:  return 0x72;
        case SDLK_F4:  return 0x73;
        case SDLK_F5:  return 0x74;
        case SDLK_F6:  return 0x75;
        case SDLK_F7:  return 0x76;
        case SDLK_F8:  return 0x77;
        case SDLK_F9:  return 0x78;
        case SDLK_F10: return 0x79;
        case SDLK_F11: return 0x7A;
        case SDLK_F12: return 0x7B;
        default: return 0;
    }
}

extern void input_sdl_handle_event(const SDL_Event& ev);

static void scale_mouse_to_guest(int sx, int sy, int& gx, int& gy) {
    int ww = g_win_width, wh = g_win_height;
    if (g_sdl_window) SDL_GetWindowSize(g_sdl_window, &ww, &wh);
    if (ww <= 0) ww = g_win_width;
    if (wh <= 0) wh = g_win_height;
    gx = (int)((int64_t)sx * g_win_width / ww);
    gy = (int)((int64_t)sy * g_win_height / wh);
}

#include <time.h>

static void win32_pump_sdl_events_impl(bool force) {
    static uint64_t last_pump_ns = 0;
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!force && (now_ns - last_pump_ns) < 2000000ull) {
        return;
    }
    last_pump_ns = now_ns;
    SDL_Event ev;
    while (SDL_PollEvent(&ev)) {
        input_sdl_handle_event(ev);
        switch (ev.type) {
            case SDL_QUIT:
                g_quit_requested = true;
                g_msg_queue.push_back({0x00010001u, 0x0012u /*WM_QUIT*/, 0, 0});
                break;
            case SDL_KEYDOWN: {
                uint32_t vk = sdl_to_vk(ev.key.keysym.sym);
                if (vk) g_msg_queue.push_back({0x00010001u, 0x0100u /*WM_KEYDOWN*/, vk, 0});
                break;
            }
            case SDL_KEYUP: {
                uint32_t vk = sdl_to_vk(ev.key.keysym.sym);
                if (vk) g_msg_queue.push_back({0x00010001u, 0x0101u /*WM_KEYUP*/, vk, 0});
                break;
            }
            case SDL_TEXTINPUT:
                if (ev.text.text[0]) {
                    g_msg_queue.push_back({0x00010001u, 0x0102u /*WM_CHAR*/, (uint8_t)ev.text.text[0], 0});
                }
                break;
            case SDL_MOUSEMOTION: {
                int gx = 0, gy = 0;
                scale_mouse_to_guest(ev.motion.x, ev.motion.y, gx, gy);
                uint32_t lp = ((uint32_t)(gy & 0xFFFF) << 16) | (uint32_t)(gx & 0xFFFF);
                g_msg_queue.push_back({0x00010001u, 0x0200u /*WM_MOUSEMOVE*/, 0, lp});
                break;
            }
            case SDL_MOUSEBUTTONDOWN:
            case SDL_MOUSEBUTTONUP: {
                bool dn = (ev.type == SDL_MOUSEBUTTONDOWN);
                uint32_t m = 0;
                if (ev.button.button == SDL_BUTTON_LEFT)   m = dn ? 0x0201u : 0x0202u;
                if (ev.button.button == SDL_BUTTON_RIGHT)  m = dn ? 0x0204u : 0x0205u;
                if (ev.button.button == SDL_BUTTON_MIDDLE) m = dn ? 0x0207u : 0x0208u;
                int gx = 0, gy = 0;
                scale_mouse_to_guest(ev.button.x, ev.button.y, gx, gy);
                uint32_t lp = ((uint32_t)(gy & 0xFFFF) << 16) | (uint32_t)(gx & 0xFFFF);
                if (m) g_msg_queue.push_back({0x00010001u, m, 0, lp});
                break;
            }
            case SDL_WINDOWEVENT:
                if (ev.window.event == SDL_WINDOWEVENT_FOCUS_GAINED) {
                    g_msg_queue.push_back({0x00010001u, 0x001Cu /*WM_ACTIVATEAPP*/, 1, 0});
                } else if (ev.window.event == SDL_WINDOWEVENT_CLOSE) {
                    g_quit_requested = true;
                    g_msg_queue.push_back({0x00010001u, 0x0010u /*WM_CLOSE*/, 0, 0});
                    g_msg_queue.push_back({0x00010001u, 0x0012u /*WM_QUIT*/, 0, 0});
                }
                break;
            default: break;
        }
    }
}

void win32_pump_sdl_events() {
    win32_pump_sdl_events_impl(false);
}

void win32_pump_sdl_events_force() {
    win32_pump_sdl_events_impl(true);
}

void win32_ensure_window(int w, int h, const char* title) {
    if (w < 320) w = 1280;
    if (h < 240) h = 720;
    g_win_width = w;
    g_win_height = h;
    int win_w = w, win_h = h;
    if (!g_sdl_window) {
        if (SDL_Init(SDL_INIT_VIDEO | SDL_INIT_GAMECONTROLLER | SDL_INIT_EVENTS) != 0) {
            std::fprintf(stderr, "[SDL] SDL_Init failed: %s\n", SDL_GetError());
            return;
        }
        SDL_Rect usable = {0, 0, 1280, 720};
        if (SDL_GetDisplayUsableBounds(0, &usable) == 0 && usable.w > 320 && usable.h > 240) {
            int max_w = (int)(usable.w * 0.92);
            int max_h = (int)(usable.h * 0.90);
            if (win_w > max_w || win_h > max_h) {
                double sx = (double)max_w / win_w;
                double sy = (double)max_h / win_h;
                double s = (sx < sy) ? sx : sy;
                win_w = (int)(win_w * s);
                win_h = (int)(win_h * s);
            }
        }
        g_sdl_window = SDL_CreateWindow(
            title ? title : "Santa Claus in Trouble HD (Native Apple Silicon)",
            SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED,
            win_w, win_h,
            SDL_WINDOW_METAL | SDL_WINDOW_SHOWN | SDL_WINDOW_RESIZABLE
        );
        if (!g_sdl_window) {
            std::fprintf(stderr, "[SDL] SDL_CreateWindow failed: %s\n", SDL_GetError());
            return;
        }
        g_sdl_metal_view = SDL_Metal_CreateView(g_sdl_window);
        std::printf("[SDL] Created native Metal window %dx%d (render %dx%d)\n", win_w, win_h, w, h);
    } else {
        SDL_Rect usable = {0, 0, 1280, 720};
        if (SDL_GetDisplayUsableBounds(0, &usable) == 0 && usable.w > 320 && usable.h > 240) {
            int max_w = (int)(usable.w * 0.92);
            int max_h = (int)(usable.h * 0.90);
            if (win_w > max_w || win_h > max_h) {
                double sx = (double)max_w / win_w;
                double sy = (double)max_h / win_h;
                double s = (sx < sy) ? sx : sy;
                win_w = (int)(win_w * s);
                win_h = (int)(win_h * s);
            }
        }
        SDL_SetWindowSize(g_sdl_window, win_w, win_h);
        SDL_SetWindowPosition(g_sdl_window, SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED);
    }
}

// --- USER32 ---
static void u32_RegisterClassExA(CpuCtx* ctx) {
    uint32_t wc = stack_arg(ctx, 0);
    if (wc) {
        g_wndproc_va = MEM32(wc + 8); // lpfnWndProc
        std::printf("[user32] RegisterClassExA wndproc=0x%08X\n", g_wndproc_va);
    }
    ret_stdcall(ctx, 1, 0xC001u);
}
static void u32_CreateWindowExA(CpuCtx* ctx) {
    std::string title = guest_read_cstr(stack_arg(ctx, 2));
    int w = (int)stack_arg(ctx, 6);
    int h = (int)stack_arg(ctx, 7);
    if (w <= 0 || w > 3840) w = 1280;
    if (h <= 0 || h > 2160) h = 720;
    win32_ensure_window(w, h, title.empty() ? "Santa Claus in Trouble HD" : title.c_str());
    ret_stdcall(ctx, 12, 0x00010001u);
}
static void u32_DestroyWindow(CpuCtx* ctx) {
    if (g_sdl_window) {
        SDL_HideWindow(g_sdl_window);
    }
    ret_stdcall(ctx, 1, 1);
}
static void u32_ShowWindow(CpuCtx* ctx)    { ret_stdcall(ctx, 2, 1); }
static void u32_InvalidateRect(CpuCtx* ctx){ ret_stdcall(ctx, 3, 1); }
static void u32_LoadIconA(CpuCtx* ctx)     { ret_stdcall(ctx, 2, 0x1001u); }
static void u32_LoadCursorA(CpuCtx* ctx)   { ret_stdcall(ctx, 2, 0x1002u); }
static void u32_SetCursor(CpuCtx* ctx)     { ret_stdcall(ctx, 1, 0x1002u); }
static void u32_ShowCursor(CpuCtx* ctx) {
    int show = (int)stack_arg(ctx, 0);
    if (g_sdl_window) SDL_ShowCursor(show ? SDL_ENABLE : SDL_DISABLE);
    ret_stdcall(ctx, 1, show ? 0u : 0xFFFFFFFFu);
}
static void u32_ClipCursor(CpuCtx* ctx) { ret_stdcall(ctx, 1, 1); }
static void u32_GetDesktopWindow(CpuCtx* ctx) { ret_stdcall(ctx, 0, 0x00010000u); }
static void u32_GetAncestor(CpuCtx* ctx)      { ret_stdcall(ctx, 2, stack_arg(ctx, 0)); }
static void u32_GetWindowLongA(CpuCtx* ctx) {
    int idx = (int)stack_arg(ctx, 1);
    if (idx == -16) { ret_stdcall(ctx, 2, 0x10CF0000u); return; } // WS_OVERLAPPEDWINDOW | WS_VISIBLE
    ret_stdcall(ctx, 2, 0);
}
static void u32_GetSystemMetrics(CpuCtx* ctx) {
    int idx = (int)stack_arg(ctx, 0);
    if (idx == 0) { ret_stdcall(ctx, 1, 1280); return; } // SM_CXSCREEN
    if (idx == 1) { ret_stdcall(ctx, 1, 720);  return; } // SM_CYSCREEN
    ret_stdcall(ctx, 1, 0);
}
static void u32_GetClientRect(CpuCtx* ctx) {
    uint32_t r = stack_arg(ctx, 1);
    if (r) { MEM32(r) = 0; MEM32(r + 4) = 0; MEM32(r + 8) = (uint32_t)g_win_width; MEM32(r + 12) = (uint32_t)g_win_height; }
    ret_stdcall(ctx, 2, 1);
}
static void u32_GetWindowRect(CpuCtx* ctx) { u32_GetClientRect(ctx); }
static void u32_AdjustWindowRect(CpuCtx* ctx) { ret_stdcall(ctx, 3, 1); }
static void u32_ClientToScreen(CpuCtx* ctx)   { ret_stdcall(ctx, 2, 1); }
static void u32_ScreenToClient(CpuCtx* ctx)   { ret_stdcall(ctx, 2, 1); }
static void u32_GetCursorPos(CpuCtx* ctx) {
    uint32_t p = stack_arg(ctx, 0);
    int mx = 0, my = 0, gx = 0, gy = 0;
    if (g_sdl_window) SDL_GetMouseState(&mx, &my);
    scale_mouse_to_guest(mx, my, gx, gy);
    if (p) { MEM32(p) = (uint32_t)gx; MEM32(p + 4) = (uint32_t)gy; }
    ret_stdcall(ctx, 1, 1);
}
static void u32_MessageBoxA(CpuCtx* ctx) {
    std::string text  = guest_read_cstr(stack_arg(ctx, 1));
    std::string title = guest_read_cstr(stack_arg(ctx, 2));
    std::fprintf(stderr, "[MessageBoxA] %s: %s\n", title.c_str(), text.c_str());
    ret_stdcall(ctx, 4, 1); // IDOK
}
static void u32_PeekMessageA(CpuCtx* ctx) {
    uint32_t msg_va = stack_arg(ctx, 0);
    uint32_t remove_flag = stack_arg(ctx, 4);
    win32_pump_sdl_events();
    if (g_msg_queue.empty()) { ret_stdcall(ctx, 5, 0); return; }
    WinMsg m = g_msg_queue.front();
    if (remove_flag & 1) g_msg_queue.pop_front();
    if (msg_va) {
        MEM32(msg_va + 0)  = m.hwnd;
        MEM32(msg_va + 4)  = m.msg;
        MEM32(msg_va + 8)  = m.wparam;
        MEM32(msg_va + 12) = m.lparam;
        MEM32(msg_va + 16) = SDL_GetTicks();
        MEM32(msg_va + 20) = 0;
        MEM32(msg_va + 24) = 0;
    }
    ret_stdcall(ctx, 5, 1);
}
static void u32_GetMessageA(CpuCtx* ctx) {
    uint32_t msg_va = stack_arg(ctx, 0);
    while (g_msg_queue.empty() && !g_quit_requested) {
        win32_pump_sdl_events_force();
        SDL_Delay(2);
    }
    if (g_msg_queue.empty()) { ret_stdcall(ctx, 4, 0); return; }
    WinMsg m = g_msg_queue.front();
    g_msg_queue.pop_front();
    if (msg_va) {
        MEM32(msg_va + 0) = m.hwnd; MEM32(msg_va + 4) = m.msg;
        MEM32(msg_va + 8) = m.wparam; MEM32(msg_va + 12) = m.lparam;
    }
    ret_stdcall(ctx, 4, (m.msg == 0x0012u) ? 0u : 1u);
}
static void u32_TranslateMessage(CpuCtx* ctx) { ret_stdcall(ctx, 1, 0); }
static void u32_DispatchMessageA(CpuCtx* ctx) {
    uint32_t msg_va = stack_arg(ctx, 0);
    uint32_t res = 0;
    if (msg_va && g_wndproc_va) {
        uint32_t hwnd = MEM32(msg_va + 0);
        uint32_t msg  = MEM32(msg_va + 4);
        uint32_t wp   = MEM32(msg_va + 8);
        uint32_t lp   = MEM32(msg_va + 12);
        res = call_guest_stdcall(ctx, g_wndproc_va, {hwnd, msg, wp, lp});
    }
    ret_stdcall(ctx, 1, res);
}
static void u32_DefWindowProcA(CpuCtx* ctx) { ret_stdcall(ctx, 4, 0); }

// --- GDI32 ---
static void gdi_CreateSolidBrush(CpuCtx* ctx) { ret_stdcall(ctx, 1, 0x2001u); }
static void gdi_DeleteObject(CpuCtx* ctx)     { ret_stdcall(ctx, 1, 1); }

// --- ADVAPI32 / SHELL32 / USERENV / OLE32 ---
static std::unordered_map<std::string, std::vector<uint8_t>> g_reg_store;
static void adv_OpenProcessToken(CpuCtx* ctx) {
    uint32_t out = stack_arg(ctx, 2);
    if (out) MEM32(out) = 0x3001u;
    ret_stdcall(ctx, 3, 1);
}
static void adv_RegCreateKeyExA(CpuCtx* ctx) {
    uint32_t out = stack_arg(ctx, 7);
    if (out) MEM32(out) = 0x3010u;
    ret_stdcall(ctx, 9, 0); // ERROR_SUCCESS
}
static void adv_RegQueryValueExA(CpuCtx* ctx) {
    std::string k = guest_read_cstr(stack_arg(ctx, 1));
    uint32_t data = stack_arg(ctx, 4), cb = stack_arg(ctx, 5);
    auto it = g_reg_store.find(k);
    if (it == g_reg_store.end()) { ret_stdcall(ctx, 6, 2); return; } // ERROR_FILE_NOT_FOUND
    if (cb) {
        uint32_t cap = MEM32(cb);
        MEM32(cb) = (uint32_t)it->second.size();
        if (data && cap >= it->second.size()) std::memcpy(MEM_PTR(data), it->second.data(), it->second.size());
    }
    ret_stdcall(ctx, 6, 0);
}
static void adv_RegSetValueExA(CpuCtx* ctx) {
    std::string k = guest_read_cstr(stack_arg(ctx, 1));
    uint32_t data = stack_arg(ctx, 4), cb = stack_arg(ctx, 5);
    if (data && cb) {
        std::vector<uint8_t> v(cb);
        std::memcpy(v.data(), MEM_PTR(data), cb);
        g_reg_store[k] = std::move(v);
    }
    ret_stdcall(ctx, 6, 0);
}
static void adv_RegCloseKey(CpuCtx* ctx) { ret_stdcall(ctx, 1, 0); }

static void sh32_SHGetSpecialFolderPathA(CpuCtx* ctx) {
    uint32_t buf = stack_arg(ctx, 1);
    guest_write_cstr(buf, 260, "C:\\save");
    ret_stdcall(ctx, 4, 1);
}
static void uenv_GetUserProfileDirectoryA(CpuCtx* ctx) {
    uint32_t buf = stack_arg(ctx, 1), sz_ptr = stack_arg(ctx, 2);
    std::string s = "C:\\save";
    if (buf && sz_ptr && MEM32(sz_ptr) > s.size()) guest_write_cstr(buf, MEM32(sz_ptr), s);
    if (sz_ptr) MEM32(sz_ptr) = (uint32_t)s.size() + 1;
    ret_stdcall(ctx, 3, 1);
}
static void ole_CoInitialize(CpuCtx* ctx)   { ret_stdcall(ctx, 1, 0); }
static void ole_CoUninitialize(CpuCtx* ctx) { ret_stdcall(ctx, 0, 0); }

void register_win32_user() {
    #define U(name) register_import("user32.dll", #name, u32_##name)
    U(AdjustWindowRect); U(ClientToScreen); U(ClipCursor); U(CreateWindowExA);
    U(DefWindowProcA); U(DestroyWindow); U(DispatchMessageA); U(GetAncestor);
    U(GetClientRect); U(GetCursorPos); U(GetDesktopWindow); U(GetMessageA);
    U(GetSystemMetrics); U(GetWindowLongA); U(GetWindowRect); U(InvalidateRect);
    U(LoadCursorA); U(LoadIconA); U(MessageBoxA); U(PeekMessageA);
    U(RegisterClassExA); U(ScreenToClient); U(SetCursor); U(ShowCursor);
    U(ShowWindow); U(TranslateMessage);
    #undef U

    register_import("gdi32.dll", "CreateSolidBrush", gdi_CreateSolidBrush);
    register_import("gdi32.dll", "DeleteObject",     gdi_DeleteObject);

    register_import("advapi32.dll", "OpenProcessToken", adv_OpenProcessToken);
    register_import("advapi32.dll", "RegCloseKey",      adv_RegCloseKey);
    register_import("advapi32.dll", "RegCreateKeyExA",  adv_RegCreateKeyExA);
    register_import("advapi32.dll", "RegQueryValueExA", adv_RegQueryValueExA);
    register_import("advapi32.dll", "RegSetValueExA",   adv_RegSetValueExA);

    register_import("shell32.dll",  "SHGetSpecialFolderPathA",  sh32_SHGetSpecialFolderPathA);
    register_import("userenv.dll",  "GetUserProfileDirectoryA", uenv_GetUserProfileDirectoryA);
    register_import("ole32.dll",    "CoInitialize",             ole_CoInitialize);
    register_import("ole32.dll",    "CoUninitialize",           ole_CoUninitialize);
}
