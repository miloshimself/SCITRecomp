#include "thunk_bridge.hpp"
#include "guest_mem.hpp"
#include "ios_platform.hpp"
#if !(defined(TARGET_OS_IOS) && TARGET_OS_IOS)
#include <SDL.h>
#include <SDL_metal.h>
#endif
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <cctype>
#include <fstream>
#include <string>
#include <unordered_map>
#include <deque>
#include <mutex>
#include <vector>
#include <cmath>
#include <algorithm>

// Shared window state (also accessed by d3d9_metal.mm and input_sdl.cpp)
#if !(defined(TARGET_OS_IOS) && TARGET_OS_IOS)
SDL_Window*    g_sdl_window = nullptr;
SDL_MetalView  g_sdl_metal_view = nullptr;
#endif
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

#if !(defined(TARGET_OS_IOS) && TARGET_OS_IOS)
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
#endif
extern void d3d9_get_target_resolution(uint32_t& out_w, uint32_t& out_h);
extern void d3d9_get_ui_metrics(uint32_t& out_ui_w, uint32_t& out_ui_h, float& out_sx, float& out_sy);
extern bool g_d3d9_device_created;

#if !(defined(TARGET_OS_IOS) && TARGET_OS_IOS)
static void scale_mouse_to_guest(int sx, int sy, int& gx, int& gy) {
    int ww = g_win_width, wh = g_win_height;
    if (g_sdl_window) SDL_GetWindowSize(g_sdl_window, &ww, &wh);
    if (ww <= 0) ww = g_win_width;
    if (wh <= 0) wh = g_win_height;
    uint32_t ui_w = (uint32_t)g_win_width, ui_h = (uint32_t)g_win_height;
    float scale_x = 1.0f, scale_y = 1.0f;
    if (g_d3d9_device_created) {
        d3d9_get_ui_metrics(ui_w, ui_h, scale_x, scale_y);
    }
    gx = (int)((int64_t)sx * (int64_t)ui_w / ww);
    gy = (int)((int64_t)sy * (int64_t)ui_h / wh);
}
#endif

#include <time.h>
#include <unistd.h>

static void win32_pump_sdl_events_impl(bool force) {
    static uint64_t last_pump_ns = 0;
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!force && (now_ns - last_pump_ns) < 2000000ull) {
        return;
    }
    last_pump_ns = now_ns;
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    ios_drain_win_messages([](uint32_t msg, uint32_t wp, uint32_t lp) {
        g_msg_queue.push_back({0x00010001u, msg, wp, lp});
    });
#else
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
#endif
}

void win32_pump_sdl_events() {
    win32_pump_sdl_events_impl(false);
}

void win32_pump_sdl_events_force() {
    win32_pump_sdl_events_impl(true);
}

void win32_ensure_window(int w, int h, const char* title, int fullscreen_mode = -1) {
    if (w < 320) w = 1280;
    if (h < 240) h = 720;
    g_win_width = w;
    g_win_height = h;
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    (void)title;
    (void)fullscreen_mode;
    return;
#else
    // Allow explicit developer/test override via SCIT_WINDOWED=1
    const char* win_env = std::getenv("SCIT_WINDOWED");
    bool force_windowed = (win_env && std::atoi(win_env) != 0);
    bool want_fs = (!force_windowed && fullscreen_mode == 1);
    int win_w = w, win_h = h;
    if (!g_sdl_window) {
        // Use native macOS Fullscreen Spaces so macOS Game Mode activates immediately on launch,
        // and keep the macOS menu bar accessible when moving the cursor to the top of the screen.
        setenv("SDL_VIDEO_MAC_FULLSCREEN_MENU_VISIBILITY", "1", 0);
        SDL_SetHint(SDL_HINT_VIDEO_MAC_FULLSCREEN_SPACES, "1");
        SDL_SetHint("SDL_VIDEO_MAC_FULLSCREEN_MENU_VISIBILITY", "1");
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
        uint32_t flags = SDL_WINDOW_METAL | SDL_WINDOW_SHOWN | SDL_WINDOW_RESIZABLE | SDL_WINDOW_ALLOW_HIGHDPI;
        if (want_fs) flags |= SDL_WINDOW_FULLSCREEN_DESKTOP;
        g_sdl_window = SDL_CreateWindow(
            title ? title : "Santa Claus in Trouble HD (Native Apple Silicon)",
            SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED,
            win_w, win_h,
            flags
        );
        if (!g_sdl_window) {
            std::fprintf(stderr, "[SDL] SDL_CreateWindow failed: %s\n", SDL_GetError());
            return;
        }
        SDL_RaiseWindow(g_sdl_window);
        g_sdl_metal_view = SDL_Metal_CreateView(g_sdl_window);
        std::printf("[SDL] Created native Metal window %dx%d (render %dx%d, fullscreen=%s)\n",
                    win_w, win_h, w, h, want_fs ? "on" : "off");
    } else {
        if (fullscreen_mode >= 0) {
            bool cur_fs = (SDL_GetWindowFlags(g_sdl_window) & (SDL_WINDOW_FULLSCREEN | SDL_WINDOW_FULLSCREEN_DESKTOP)) != 0;
            if (want_fs != cur_fs) {
                SDL_SetWindowFullscreen(g_sdl_window, want_fs ? SDL_WINDOW_FULLSCREEN_DESKTOP : 0);
                if (want_fs) SDL_RaiseWindow(g_sdl_window);
            }
        }
        uint32_t wflags = SDL_GetWindowFlags(g_sdl_window);
        if ((wflags & (SDL_WINDOW_FULLSCREEN | SDL_WINDOW_FULLSCREEN_DESKTOP)) == 0) {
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
#endif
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
    uint32_t style = stack_arg(ctx, 3);
    int w = (int)stack_arg(ctx, 6);
    int h = (int)stack_arg(ctx, 7);
    if (w <= 0 || w > 7680) w = 1280;
    if (h <= 0 || h > 4320) h = 720;
    // The game uses WS_POPUP (0x80000000) for fullscreen and WS_CAPTION|WS_SYSMENU (0x00C80000) for windowed
    int fs_mode = ((style & 0x80000000u) != 0) ? 1 : 0;
    win32_ensure_window(w, h, title.empty() ? "Santa Claus in Trouble HD" : title.c_str(), fs_mode);
    ret_stdcall(ctx, 12, 0x00010001u);
}
static void u32_DestroyWindow(CpuCtx* ctx) {
#if !(defined(TARGET_OS_IOS) && TARGET_OS_IOS)
    if (g_sdl_window) {
        SDL_HideWindow(g_sdl_window);
    }
#endif
    ret_stdcall(ctx, 1, 1);
}
static void u32_ShowWindow(CpuCtx* ctx)    { ret_stdcall(ctx, 2, 1); }
static void u32_InvalidateRect(CpuCtx* ctx){ ret_stdcall(ctx, 3, 1); }
static void u32_LoadIconA(CpuCtx* ctx)     { ret_stdcall(ctx, 2, 0x1001u); }
static void u32_LoadCursorA(CpuCtx* ctx)   { ret_stdcall(ctx, 2, 0x1002u); }
static void u32_SetCursor(CpuCtx* ctx)     { ret_stdcall(ctx, 1, 0x1002u); }
static void u32_ShowCursor(CpuCtx* ctx) {
    int show = (int)stack_arg(ctx, 0);
#if !(defined(TARGET_OS_IOS) && TARGET_OS_IOS)
    if (g_sdl_window) SDL_ShowCursor(show ? SDL_ENABLE : SDL_DISABLE);
#endif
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
    uint32_t tw = 1920, th = 1080;
    d3d9_get_target_resolution(tw, th);
    if (idx == 0) { ret_stdcall(ctx, 1, tw); return; } // SM_CXSCREEN
    if (idx == 1) { ret_stdcall(ctx, 1, th); return; } // SM_CYSCREEN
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
    int gx = 0, gy = 0;
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    ios_get_cursor_pos(gx, gy);
#else
    int mx = 0, my = 0;
    if (g_sdl_window) SDL_GetMouseState(&mx, &my);
    scale_mouse_to_guest(mx, my, gx, gy);
#endif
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
        MEM32(msg_va + 16) = (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ull);
        MEM32(msg_va + 20) = 0;
        MEM32(msg_va + 24) = 0;
    }
    ret_stdcall(ctx, 5, 1);
}
static void u32_GetMessageA(CpuCtx* ctx) {
    uint32_t msg_va = stack_arg(ctx, 0);
    while (g_msg_queue.empty() && !g_quit_requested) {
        win32_pump_sdl_events_force();
        usleep(2000);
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

// --- ADVAPI32 / SHELL32 / USERENV / OLE32 (Persistent Registry for Options) ---
struct RegEntry {
    uint32_t type = 4; // REG_DWORD
    std::vector<uint8_t> data;
};
static std::mutex g_reg_mtx;
static std::unordered_map<std::string, RegEntry> g_reg_store;
static std::unordered_map<uint32_t, std::string> g_reg_handles;
static uint32_t g_next_reg_handle = 0x3010u;
static bool g_reg_loaded = false;

static std::string reg_norm(std::string s) {
    for (char& c : s) {
        if (c == '\\') c = '/';
        else c = (char)std::tolower((unsigned char)c);
    }
    while (!s.empty() && s.front() == '/') s.erase(s.begin());
    while (!s.empty() && s.back() == '/') s.pop_back();
    return s;
}

static std::string reg_full_key(uint32_t hkey, const std::string& val_name) {
    std::string sub;
    auto it = g_reg_handles.find(hkey);
    if (it != g_reg_handles.end()) sub = it->second;
    std::string vn = reg_norm(val_name);
    return sub.empty() ? vn : (sub + "/" + vn);
}

static std::string reg_store_path() {
    if (g_save_dir.empty()) return {};
    return g_save_dir + "/settings.ini";
}

static void reg_ensure_loaded() {
    if (g_reg_loaded) return;
    g_reg_loaded = true;
    std::string path = reg_store_path();
    if (path.empty()) return;
    std::ifstream f(path);
    if (!f) return;
    std::string line;
    while (std::getline(f, line)) {
        if (line.empty() || line[0] == '#') continue;
        size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string key = line.substr(0, eq);
        std::string val = line.substr(eq + 1);
        while (!key.empty() && std::isspace((unsigned char)key.back())) key.pop_back();
        while (!val.empty() && std::isspace((unsigned char)val.front())) val.erase(val.begin());
        while (!val.empty() && std::isspace((unsigned char)val.back())) val.pop_back();
        if (key.empty() || val.empty()) continue;
        RegEntry e;
        if (val.rfind("dword:", 0) == 0) {
            e.type = 4;
            uint32_t dw = (uint32_t)std::strtoul(val.c_str() + 6, nullptr, 10);
            e.data.resize(4);
            std::memcpy(e.data.data(), &dw, 4);
            g_reg_store[key] = std::move(e);
        } else if (val.rfind("raw:", 0) == 0) {
            size_t c2 = val.find(':', 4);
            if (c2 != std::string::npos) {
                e.type = (uint32_t)std::strtoul(val.c_str() + 4, nullptr, 10);
                std::string hex = val.substr(c2 + 1);
                for (size_t i = 0; i + 1 < hex.size(); i += 2) {
                    char buf[3] = {hex[i], hex[i + 1], 0};
                    e.data.push_back((uint8_t)std::strtoul(buf, nullptr, 16));
                }
                g_reg_store[key] = std::move(e);
            }
        }
    }
    if (!g_reg_store.empty()) {
        std::printf("[advapi32] Loaded %zu persisted settings from %s\n", g_reg_store.size(), path.c_str());
    }
}

static void reg_save_to_disk() {
    std::string path = reg_store_path();
    if (path.empty()) return;
    std::string tmp = path + ".tmp";
    std::ofstream f(tmp, std::ios::trunc);
    if (!f) return;
    f << "# Santa Claus in Trouble HD persisted settings\n";
    for (const auto& [k, e] : g_reg_store) {
        if (e.type == 4 && e.data.size() == 4) {
            uint32_t dw = 0;
            std::memcpy(&dw, e.data.data(), 4);
            f << k << " = dword:" << dw << "\n";
        } else {
            f << k << " = raw:" << e.type << ":";
            static const char kHex[] = "0123456789abcdef";
            for (uint8_t b : e.data) {
                f << kHex[b >> 4] << kHex[b & 0xF];
            }
            f << "\n";
        }
    }
    f.close();
    std::rename(tmp.c_str(), path.c_str());
}

static void adv_OpenProcessToken(CpuCtx* ctx) {
    uint32_t out = stack_arg(ctx, 2);
    if (out) MEM32(out) = 0x3001u;
    ret_stdcall(ctx, 3, 1);
}
static void adv_RegCreateKeyExA(CpuCtx* ctx) {
    std::lock_guard<std::mutex> lk(g_reg_mtx);
    reg_ensure_loaded();
    std::string subkey = reg_norm(guest_read_cstr(stack_arg(ctx, 1)));
    uint32_t out = stack_arg(ctx, 7);
    uint32_t h = g_next_reg_handle++;
    g_reg_handles[h] = subkey;
    if (out) MEM32(out) = h;
    ret_stdcall(ctx, 9, 0); // ERROR_SUCCESS
}
static void adv_RegQueryValueExA(CpuCtx* ctx) {
    std::lock_guard<std::mutex> lk(g_reg_mtx);
    reg_ensure_loaded();
    uint32_t hkey = stack_arg(ctx, 0);
    std::string val_name = guest_read_cstr(stack_arg(ctx, 1));
    uint32_t type_ptr = stack_arg(ctx, 3);
    uint32_t data = stack_arg(ctx, 4), cb = stack_arg(ctx, 5);
    std::string low_vn = reg_norm(val_name);
    // If the user explicitly passed SCIT_RES=WxH, let it override persisted resolution_w/h
    const char* res_env = std::getenv("SCIT_RES");
    if (res_env && res_env[0] != '\0' && (low_vn == "resolution_w" || low_vn == "resolution_h")) {
        ret_stdcall(ctx, 6, 2); // ERROR_FILE_NOT_FOUND -> falls back to SCIT_RES in config.txt
        return;
    }
    std::string k = reg_full_key(hkey, val_name);
    auto it = g_reg_store.find(k);
    if (it == g_reg_store.end()) { ret_stdcall(ctx, 6, 2); return; } // ERROR_FILE_NOT_FOUND
    if (type_ptr) MEM32(type_ptr) = it->second.type;
    if (cb) {
        uint32_t cap = MEM32(cb);
        MEM32(cb) = (uint32_t)it->second.data.size();
        if (data && cap >= it->second.data.size()) {
            std::memcpy(MEM_PTR(data), it->second.data.data(), it->second.data.size());
        }
    }
    ret_stdcall(ctx, 6, 0);
}
static void adv_RegSetValueExA(CpuCtx* ctx) {
    std::lock_guard<std::mutex> lk(g_reg_mtx);
    reg_ensure_loaded();
    uint32_t hkey = stack_arg(ctx, 0);
    std::string val_name = guest_read_cstr(stack_arg(ctx, 1));
    uint32_t type = stack_arg(ctx, 3);
    uint32_t data = stack_arg(ctx, 4), cb = stack_arg(ctx, 5);
    // Ignore pre-device startup writes (the game writes display/fullscreen=0 before CreateDevice
    // as a Windows crash-recovery guard, which would otherwise overwrite fullscreen on non-menu exits).
    if (!g_d3d9_device_created) {
        ret_stdcall(ctx, 6, 0);
        return;
    }
    if (data && cb && cb <= 65536) {
        std::string k = reg_full_key(hkey, val_name);
        std::string low_vn = reg_norm(val_name);
        // Never overwrite persisted resolution/fullscreen in settings.ini when temporary SCIT_RES / SCIT_WINDOWED env overrides are active
        const char* res_env = std::getenv("SCIT_RES");
        if (res_env && res_env[0] != '\0' && (low_vn == "resolution_w" || low_vn == "resolution_h")) {
            ret_stdcall(ctx, 6, 0);
            return;
        }
        const char* win_env = std::getenv("SCIT_WINDOWED");
        if (win_env && win_env[0] != '\0' && std::atoi(win_env) != 0 && low_vn == "fullscreen") {
            ret_stdcall(ctx, 6, 0);
            return;
        }
        // Only persist display settings if the user explicitly changed them from auto-detected defaults
        // (or if that key was already customized in settings.ini).
        if (type == 4 && cb == 4 && g_reg_store.find(k) == g_reg_store.end()) {
            uint32_t dw = 0;
            std::memcpy(&dw, MEM_PTR(data), 4);
            uint32_t def_w = 1920, def_h = 1080;
            d3d9_get_target_resolution(def_w, def_h);
            bool matches_default =
                (low_vn == "fullscreen" && dw == 1u) ||
                (low_vn == "vsynch" && dw == 1u) ||
                (low_vn == "resolution_w" && dw == def_w) ||
                (low_vn == "resolution_h" && dw == def_h);
            if (matches_default) {
                ret_stdcall(ctx, 6, 0);
                return;
            }
        }
        RegEntry e;
        e.type = type;
        e.data.resize(cb);
        std::memcpy(e.data.data(), MEM_PTR(data), cb);
        if (type == 4 && cb == 4) {
            uint32_t dw = 0;
            std::memcpy(&dw, e.data.data(), 4);
            std::printf("[advapi32] RegSetValueExA(%s) = %u\n", k.c_str(), dw);
        }
        g_reg_store[k] = std::move(e);
        reg_save_to_disk();
    }
    ret_stdcall(ctx, 6, 0);
}
static void adv_RegCloseKey(CpuCtx* ctx) {
    std::lock_guard<std::mutex> lk(g_reg_mtx);
    uint32_t hkey = stack_arg(ctx, 0);
    g_reg_handles.erase(hkey);
    ret_stdcall(ctx, 1, 0);
}

// Safely snapshot live guest CSettings (singleton at 0x00779B78) directly into settings.ini.
// In SantaClausInTrouble.exe, CSettings::~CSettings (sub_0058A500) normally writes these Registry keys
// ONLY during clean process shutdown, which never runs when an iOS app is backgrounded or swiped away.
void win32_flush_guest_settings_to_ini() {
    if (!g_d3d9_device_created || !g_mem_base) return;
    constexpr uint32_t kCSettingsVA = 0x00779B78u;
    if (MEM32(kCSettingsVA + 0xE4u) == 0u) return; // settings not initialized yet

    // Read base MSVC std::string at CSettings+0xD4 (SSO buffer when cap < 16, else heap ptr)
    std::string base_key;
    uint32_t str_len = MEM32(kCSettingsVA + 0xD4u + 0x10u);
    uint32_t str_cap = MEM32(kCSettingsVA + 0xD4u + 0x14u);
    if (str_len > 0u && str_len < 256u) {
        uint32_t str_ptr = (str_cap >= 16u) ? MEM32(kCSettingsVA + 0xD4u) : (kCSettingsVA + 0xD4u);
        if (str_ptr >= 0x00010000u && str_ptr + str_len < 0x7FFF0000u) {
            base_key.assign((const char*)MEM_PTR(str_ptr), str_len);
            base_key = reg_norm(base_key);
        }
    }
    if (base_key.empty()) {
        base_key = "software/joymania development/santa claus in trouble";
    }

    std::lock_guard<std::mutex> lk(g_reg_mtx);
    reg_ensure_loaded();

    bool dirty = false;
    auto put_dword = [&](const std::string& full_key, uint32_t dw) {
        auto it = g_reg_store.find(full_key);
        if (it != g_reg_store.end() && it->second.type == 4 && it->second.data.size() == 4) {
            uint32_t cur = 0;
            std::memcpy(&cur, it->second.data.data(), 4);
            if (cur == dw) return;
        }
        RegEntry e;
        e.type = 4;
        e.data.resize(4);
        std::memcpy(e.data.data(), &dw, 4);
        g_reg_store[full_key] = std::move(e);
        dirty = true;
    };

    // Audio group volumes: float[8] at CSettings+0x8C, persisted as 0..1000 DWORDs (grp_volume00..07)
    for (int i = 0; i < 8; i++) {
        float vol = MEMF32(kCSettingsVA + 0x8Cu + (uint32_t)i * 4u);
        if (!std::isfinite(vol)) continue;
        vol = std::clamp(vol, 0.0f, 1.0f);
        uint32_t dw = (uint32_t)std::lround((double)vol * 1000.0);
        char name[32];
        std::snprintf(name, sizeof(name), "/audio/grp_volume%02d", i);
        put_dword(base_key + name, dw);
    }

    // Display settings: vsynch (+0xD0), fullscreen (+0xB4), resolution_w (+0xB8), resolution_h (+0xBC)
    uint32_t vsynch = MEM8(kCSettingsVA + 0xD0u) ? 1u : 0u;
    if (vsynch != 1u || g_reg_store.find(base_key + "/display/vsynch") != g_reg_store.end()) {
        put_dword(base_key + "/display/vsynch", vsynch);
    }
#if !(defined(TARGET_OS_IOS) && TARGET_OS_IOS)
    uint32_t fs = MEM8(kCSettingsVA + 0xB4u) ? 1u : 0u;
    uint32_t rw = MEM32(kCSettingsVA + 0xB8u);
    uint32_t rh = MEM32(kCSettingsVA + 0xBCu);
    uint32_t def_w = 1920, def_h = 1080;
    d3d9_get_target_resolution(def_w, def_h);
    if (fs != 1u || g_reg_store.find(base_key + "/display/fullscreen") != g_reg_store.end()) {
        put_dword(base_key + "/display/fullscreen", fs);
    }
    if (rw >= 320u && rw <= 7680u && (rw != def_w || g_reg_store.find(base_key + "/display/resolution_w") != g_reg_store.end())) {
        put_dword(base_key + "/display/resolution_w", rw);
    }
    if (rh >= 240u && rh <= 4320u && (rh != def_h || g_reg_store.find(base_key + "/display/resolution_h") != g_reg_store.end())) {
        put_dword(base_key + "/display/resolution_h", rh);
    }
#endif

    if (dirty) {
        reg_save_to_disk();
        std::printf("[advapi32] Flushed %zu settings to %s\n", g_reg_store.size(), reg_store_path().c_str());
    }
}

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
