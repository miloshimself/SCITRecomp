#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#include "d3d9_internal.hpp"
#include "ios_platform.hpp"
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
#import <UIKit/UIKit.h>
#include <unistd.h>
#else
#import <AppKit/AppKit.h>
#include <SDL.h>
#include <SDL_metal.h>
#endif
#include <cstdio>
#include <cstring>
#include <cmath>
#include <unordered_map>
#include <vector>
#include <algorithm>
#include <filesystem>
#include <cstdlib>
#include <chrono>
#include <mutex>
#include <condition_variable>
#include <fstream>
#include <sstream>

#if !(defined(TARGET_OS_IOS) && TARGET_OS_IOS)
extern SDL_Window*   g_sdl_window;
extern SDL_MetalView g_sdl_metal_view;
#endif
extern int           g_win_width;
extern int           g_win_height;
extern void win32_ensure_window(int w, int h, const char* title, int fullscreen_mode = -1);
extern void win32_pump_sdl_events();
extern void win32_pump_sdl_events_force();
extern void win32_flush_guest_settings_to_ini();

bool g_d3d9_device_created = false;

// Virtual UI resolution & scale for crisp 1080p-proportioned HUD/menus on Retina/4K/QHD displays
// while the 3D scene continues rendering at full native resolution.
static uint32_t g_ui_bb_w = 1920, g_ui_bb_h = 1080;
static uint32_t g_ui_w = 1920, g_ui_h = 1080;
static float    g_ui_scale_x = 1.0f, g_ui_scale_y = 1.0f;

static void d3d9_update_ui_metrics(uint32_t bb_w, uint32_t bb_h) {
    if (bb_w < 320u || bb_h < 240u) return;
    g_ui_bb_w = bb_w;
    g_ui_bb_h = bb_h;

    uint32_t ui_w = bb_w;
    uint32_t ui_h = bb_h;

    const char* env = std::getenv("SCIT_UI_SCALE");
    if (env && env[0] != '\0') {
        float req = (float)std::atof(env);
        if (req < 0.5f) req = 0.5f;
        if (req > 4.0f) req = 4.0f;
        ui_w = (uint32_t)std::lround((double)bb_w / (double)req);
        ui_h = (uint32_t)std::lround((double)bb_h / (double)req);
    } else if (bb_h > 1200u) {
        // Prefer exact 2x integer HiDPI grid when half-res lands comfortably in 900p-1200p
        // (covers 14" MBP 3024x1964 -> 1512x982, 16" MBP 3456x2234 -> 1728x1117, and 4K 3840x2160 -> 1920x1080).
        if ((bb_w % 2u) == 0u && (bb_h % 2u) == 0u &&
            (bb_w / 2u) >= 1280u && (bb_h / 2u) >= 900u && (bb_h / 2u) <= 1200u) {
            ui_w = bb_w / 2u;
            ui_h = bb_h / 2u;
        } else {
            // Smooth 1080p-height equivalent scaling for QHD (2560x1440), 5K (5120x2880), ultrawides, etc.
            double s = (double)bb_h / 1080.0;
            ui_w = (uint32_t)std::lround((double)bb_w / s);
            ui_h = 1080u;
        }
    }

    // Guard minimum safe virtual UI dimensions
    if (ui_w < 1024u) {
        double s = (double)bb_w / 1024.0;
        if (s < 1.0) s = 1.0;
        ui_w = (uint32_t)std::lround((double)bb_w / s);
        ui_h = (uint32_t)std::lround((double)bb_h / s);
    }
    if (ui_h < 600u) {
        ui_w = bb_w;
        ui_h = bb_h;
    }

    g_ui_w = ui_w;
    g_ui_h = ui_h;
    g_ui_scale_x = (float)bb_w / (float)ui_w;
    g_ui_scale_y = (float)bb_h / (float)ui_h;
}

void d3d9_get_ui_metrics(uint32_t& out_ui_w, uint32_t& out_ui_h, float& out_sx, float& out_sy) {
    out_ui_w = g_ui_w;
    out_ui_h = g_ui_h;
    out_sx   = g_ui_scale_x;
    out_sy   = g_ui_scale_y;
}

// Optional env-gated per-frame spike breakdown counters (zero overhead when SCIT_PROFILE_FRAMES is unset)
bool g_scit_prof_frames = false;
std::atomic<uint64_t> g_scit_prof_sleep_ns{0};
std::atomic<uint64_t> g_scit_prof_wait_ns{0};
std::atomic<uint64_t> g_scit_prof_fmod_ns{0};
static std::atomic<uint64_t> g_scit_prof_shader_ns{0};
static std::atomic<uint64_t> g_scit_prof_pso_ns{0};

// Dynamic display resolution, refresh-rate detection & FPS/VSync control
// Auto-matches the Mac display's native Retina backing pixel resolution and maximum refresh rate
// (e.g. 3456x2234 @ 120 Hz on 16" ProMotion MacBook Pro, 3024x1964 @ 120 Hz on 14", 1920x1080 @ 60 Hz standard).
// Optional env overrides:
//   SCIT_RES=WxH      (e.g. 3456x2234, 3840x2160, 1920x1080)
//   SCIT_MAX_FPS=<N>  (e.g. 120, 60, or 0 for uncapped)
//   SCIT_VSYNC=0|1    (force Metal displaySyncEnabled off/on)
void d3d9_get_target_resolution(uint32_t& out_w, uint32_t& out_h) {
    static uint32_t s_w = 0, s_h = 0;
    if (s_w != 0 && s_h != 0) {
        out_w = s_w; out_h = s_h;
        return;
    }
    uint32_t w = 0, h = 0;
    const char* env = std::getenv("SCIT_RES");
    if (env && env[0] != '\0') {
        unsigned pw = 0, ph = 0;
        if (std::sscanf(env, "%ux%u", &pw, &ph) == 2 || std::sscanf(env, "%uX%u", &pw, &ph) == 2) {
            if (pw >= 640 && pw <= 7680 && ph >= 480 && ph <= 4320) {
                w = pw; h = ph;
            }
        }
    }
    if (w == 0 || h == 0) {
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
        ios_get_screen_pixels(w, h);
        w &= ~1u;
        h &= ~1u;
#else
        @autoreleasepool {
            NSScreen* scr = [NSScreen mainScreen];
            if (!scr) {
                NSArray<NSScreen*>* screens = [NSScreen screens];
                if (screens.count > 0) scr = screens[0];
            }
            if (scr) {
                NSRect f = scr.frame;
                CGFloat scale = scr.backingScaleFactor;
                if (scale < 1.0) scale = 1.0;
                uint32_t nw = (uint32_t)std::lround(f.size.width * scale);
                uint32_t nh = (uint32_t)std::lround(f.size.height * scale);
                nw &= ~1u;
                nh &= ~1u;
                if (nw >= 640 && nw <= 7680 && nh >= 480 && nh <= 4320) {
                    w = nw; h = nh;
                }
            }
        }
#endif
    }
    if (w == 0 || h == 0) { w = 1920; h = 1080; }
    s_w = w; s_h = h;
    out_w = s_w; out_h = s_h;
}

uint32_t d3d9_get_display_refresh_hz() {
    static uint32_t s_hz = 0;
    if (s_hz != 0) return s_hz;
    uint32_t best = 0;
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    best = ios_get_display_refresh_hz();
#else
    @autoreleasepool {
        NSScreen* mainScr = [NSScreen mainScreen];
        if (mainScr) {
            NSInteger fps = mainScr.maximumFramesPerSecond;
            if (fps > 0) best = (uint32_t)fps;
        }
        if (best == 0) {
            for (NSScreen* s in [NSScreen screens]) {
                NSInteger fps = s.maximumFramesPerSecond;
                if (fps > (NSInteger)best) best = (uint32_t)fps;
            }
        }
        if (best == 0) {
            CGDisplayModeRef mode = CGDisplayCopyDisplayMode(CGMainDisplayID());
            if (mode) {
                double r = CGDisplayModeGetRefreshRate(mode);
                CGDisplayModeRelease(mode);
                if (r >= 30.0) best = (uint32_t)std::lround(r);
            }
        }
    }
#endif
    if (best < 60) best = 60;
    if (best > 240) best = 240;
    s_hz = best;
    return s_hz;
}

uint32_t d3d9_get_target_fps() {
    static int s_cached = -1;
    if (s_cached >= 0) return (uint32_t)s_cached;
    const char* env = std::getenv("SCIT_MAX_FPS");
    if (env && env[0] != '\0') {
        int v = std::atoi(env);
        if (v <= 0) { s_cached = 0; return 0u; } // uncapped
        if (v < 30) v = 30;
        if (v > 360) v = 360;
        s_cached = v;
        return (uint32_t)s_cached;
    }
    s_cached = (int)d3d9_get_display_refresh_hz();
    return (uint32_t)s_cached;
}

uint32_t d3d9_get_config_refresh_hz() {
    uint32_t target = d3d9_get_target_fps();
    return (target == 0u) ? 1000u : target;
}

bool d3d9_want_vsync(uint32_t present_interval) {
    const char* env = std::getenv("SCIT_VSYNC");
    if (env && env[0] != '\0') {
        return (std::atoi(env) != 0);
    }
    const char* fps_env = std::getenv("SCIT_MAX_FPS");
    if (fps_env && fps_env[0] != '\0') {
        uint32_t target = d3d9_get_target_fps();
        if (target == 0u || target > d3d9_get_display_refresh_hz()) {
            return false;
        }
    }
    // D3DPRESENT_INTERVAL_IMMEDIATE == 0x80000000
    return (present_interval != 0x80000000u);
}

// Early startup parallel per-shader pre-warm state (started at line 1 of main() before PE/SDL/Audio init!)
static id<MTLDevice> g_shared_mtl_dev = nil;
static std::mutex g_prewarm_mtx;
static std::unordered_map<std::string, id<MTLFunction>> g_prewarm_fns;
static std::unordered_map<std::string, std::string> g_prewarm_bodies;
static std::string g_prewarm_msl_path;
static bool g_prewarm_started = false;

// --- Format Helpers ---
static bool is_dxt_format(uint32_t fmt) {
    return fmt == D3DFMT_DXT1 || fmt == D3DFMT_DXT2 || fmt == D3DFMT_DXT3 || fmt == D3DFMT_DXT4 || fmt == D3DFMT_DXT5;
}

static MTLPixelFormat d3d9_to_mtl_format(uint32_t fmt) {
    switch (fmt) {
        case D3DFMT_A8R8G8B8:
        case D3DFMT_X8R8G8B8:     return MTLPixelFormatBGRA8Unorm;
        case D3DFMT_A8B8G8R8:
        case D3DFMT_X8B8G8R8:     return MTLPixelFormatRGBA8Unorm;
        case D3DFMT_R5G6B5:       return MTLPixelFormatB5G6R5Unorm;
        case D3DFMT_A1R5G5B5:
        case D3DFMT_X1R5G5B5:     return MTLPixelFormatBGR5A1Unorm;
        case D3DFMT_A4R4G4B4:     return MTLPixelFormatABGR4Unorm;
        case D3DFMT_A8:
        case D3DFMT_L8:           return MTLPixelFormatR8Unorm;
        case D3DFMT_A8L8:         return MTLPixelFormatRG8Unorm;
        case D3DFMT_A2B10G10R10:  return MTLPixelFormatRGB10A2Unorm;
        case D3DFMT_A2R10G10B10:  return MTLPixelFormatBGR10A2Unorm;
        case D3DFMT_G16R16:       return MTLPixelFormatRG16Unorm;
        case D3DFMT_A16B16G16R16: return MTLPixelFormatRGBA16Unorm;
        case D3DFMT_R16F:         return MTLPixelFormatR16Float;
        case D3DFMT_G16R16F:      return MTLPixelFormatRG16Float;
        case D3DFMT_A16B16G16R16F:return MTLPixelFormatRGBA16Float;
        case D3DFMT_R32F:         return MTLPixelFormatR32Float;
        case D3DFMT_G32R32F:      return MTLPixelFormatRG32Float;
        case D3DFMT_A32B32G32R32F:return MTLPixelFormatRGBA32Float;
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
        // iOS Metal does not expose BC1/BC2/BC3 (DXT1/3/5); decode on upload to RGBA8Unorm
        case D3DFMT_DXT1:
        case D3DFMT_DXT2:
        case D3DFMT_DXT3:
        case D3DFMT_DXT4:
        case D3DFMT_DXT5:         return MTLPixelFormatRGBA8Unorm;
#else
        case D3DFMT_DXT1:         return MTLPixelFormatBC1_RGBA;
        case D3DFMT_DXT2:
        case D3DFMT_DXT3:         return MTLPixelFormatBC2_RGBA;
        case D3DFMT_DXT4:
        case D3DFMT_DXT5:         return MTLPixelFormatBC3_RGBA;
#endif
        case D3DFMT_D24S8:
        case D3DFMT_D24X8:
        case D3DFMT_INTZ:
        case D3DFMT_RAWZ:         return MTLPixelFormatDepth32Float_Stencil8;
        case D3DFMT_D32:          return MTLPixelFormatDepth32Float;
        case D3DFMT_D16:
        case D3DFMT_D16_LOCKABLE: return MTLPixelFormatDepth16Unorm;
        default:                  return MTLPixelFormatBGRA8Unorm;
    }
}

uint32_t d3d9_calc_pitch(uint32_t fmt, uint32_t w) {
    if (w == 0) w = 1;
    switch (fmt) {
        case D3DFMT_DXT1: return std::max(1u, (w + 3u) / 4u) * 8u;
        case D3DFMT_DXT2: case D3DFMT_DXT3: case D3DFMT_DXT4: case D3DFMT_DXT5:
            return std::max(1u, (w + 3u) / 4u) * 16u;
        case D3DFMT_A8: case D3DFMT_L8: return w;
        case D3DFMT_A8L8: case D3DFMT_R5G6B5: case D3DFMT_A1R5G5B5:
        case D3DFMT_X1R5G5B5: case D3DFMT_A4R4G4B4: case D3DFMT_R16F: case D3DFMT_D16:
            return w * 2u;
        case D3DFMT_R8G8B8: return w * 3u;
        case D3DFMT_A16B16G16R16: case D3DFMT_A16B16G16R16F: case D3DFMT_G32R32F:
            return w * 8u;
        case D3DFMT_A32B32G32R32F: return w * 16u;
        default: return w * 4u;
    }
}

uint32_t d3d9_calc_surface_bytes(uint32_t fmt, uint32_t w, uint32_t h) {
    if (w == 0) w = 1; if (h == 0) h = 1;
    uint32_t pitch = d3d9_calc_pitch(fmt, w);
    if (is_dxt_format(fmt)) return pitch * std::max(1u, (h + 3u) / 4u);
    return pitch * h;
}

// --- D3D9 Resource Objects ---
struct D3D9Buffer {
    D3D9Device* dev = nullptr;
    bool is_index = false;
    bool bound_in_cmd = false;
    uint32_t size = 0;
    uint32_t usage = 0;
    uint32_t format = D3DFMT_INDEX16;
    uint32_t fvf = 0;
    uint32_t guest_va = 0;
    uint32_t com_va = 0;
    uint32_t lock_off = 0;
    uint32_t lock_size = 0;
    uint32_t lock_flags = 0;
    id<MTLBuffer> mtl_buf = nil;
};

struct D3D9VertElem {
    uint16_t stream;
    uint16_t offset;
    uint8_t  type;
    uint8_t  method;
    uint8_t  usage;
    uint8_t  usage_idx;
};

struct D3D9VertexDecl {
    std::vector<D3D9VertElem> elems;
    uint32_t com_va = 0;
    uint64_t hash = 0;
};

struct D3D9Shader {
    bool is_pixel = false;
    CompiledMslShader compiled;
    id<MTLFunction> mtl_fn = nil;
    uint32_t com_va = 0;
    uint64_t hash = 0;
};

struct D3D9StreamBind {
    D3D9Buffer* vb = nullptr;
    uint32_t offset = 0;
    uint32_t stride = 0;
};

struct PipelineKey {
    uint64_t vs_hash;
    uint64_t ps_hash;
    uint64_t vdecl_hash;
    uint32_t rt_fmt[4];
    uint32_t ds_fmt;
    uint32_t blend_key;
    uint32_t alpha_blend_key;
    uint32_t fvf;
    uint32_t stride0;
    bool operator==(const PipelineKey& o) const {
        return std::memcmp(this, &o, sizeof(*this)) == 0;
    }
};

struct PipelineKeyHash {
    size_t operator()(const PipelineKey& k) const {
        const uint8_t* p = (const uint8_t*)&k;
        uint64_t h = 14695981039346656037ull;
        for (size_t i = 0; i < sizeof(k); i++) { h ^= p[i]; h *= 1099511628211ull; }
        return (size_t)h;
    }
};

struct D3D9Device {
    id<MTLDevice>        mtl_dev = nil;
    id<MTLCommandQueue>  mtl_queue = nil;
    CAMetalLayer*        metal_layer = nil;

    // Frame command state
    id<MTLCommandBuffer>         cmd_buf = nil;
    id<CAMetalDrawable>          drawable = nil;
    id<MTLRenderCommandEncoder>  encoder = nil;
    bool encoder_dirty = true;
    bool pending_clear_color = false;
    bool pending_clear_depth = false;
    bool pending_clear_stencil = false;
    MTLClearColor clear_color = MTLClearColorMake(0, 0, 0, 1);
    double clear_depth = 1.0;
    uint32_t clear_stencil = 0;

    uint32_t bb_width = 1280;
    uint32_t bb_height = 720;
    D3D9Surface* backbuffer = nullptr;
    D3D9Surface* default_ds = nullptr;

    D3D9Surface* rt[4] = {};
    D3D9Surface* ds = nullptr;

    // Viewport & Scissor
    float vp_x = 0, vp_y = 0, vp_w = 1280, vp_h = 720, vp_minz = 0.0f, vp_maxz = 1.0f;
    int sc_l = 0, sc_t = 0, sc_r = 1280, sc_b = 720;

    // Shaders & Constants
    D3D9Shader* cur_vs = nullptr;
    D3D9Shader* cur_ps = nullptr;
    D3D9Shader* fallback_vs = nullptr;
    D3D9Shader* fallback_ps = nullptr;
    float    vs_const_f[256 * 4] = {};
    int32_t  vs_const_i[16 * 4]  = {};
    uint32_t vs_const_b[16]      = {};
    float    ps_const_f[256 * 4] = {};
    int32_t  ps_const_i[16 * 4]  = {};
    uint32_t ps_const_b[16]      = {};

    // Vertex / Index state
    D3D9VertexDecl* cur_vdecl = nullptr;
    uint32_t cur_fvf = 0;
    D3D9StreamBind streams[8] = {};
    D3D9Buffer* cur_ib = nullptr;

    // Textures & Samplers
    D3D9Texture* textures[16] = {};
    uint32_t sampler_states[16][16] = {};
    uint32_t render_states[256] = {};
    float transforms[260][16] = {};

    // Fallback dummy textures & zero vertex buffer (so unbound samplers/attrs never crash Metal)
    id<MTLTexture> dummy_tex_2d = nil;
    id<MTLTexture> dummy_tex_cube = nil;
    id<MTLTexture> dummy_tex_3d = nil;
    id<MTLBuffer>  dummy_zero_vb = nil;

    // Caches
    std::unordered_map<PipelineKey, id<MTLRenderPipelineState>, PipelineKeyHash> pso_cache;
    std::unordered_map<uint32_t, id<MTLDepthStencilState>> dss_cache;
    std::unordered_map<uint64_t, id<MTLSamplerState>> samp_cache;
    std::unordered_map<std::string, id<MTLFunction>> shader_fn_cache;

    // Fast-path resolved state caches (skip FNV-1a + hash lookup when unchanged)
    bool pso_dirty = true;
    uint32_t cached_pso_override_stride = 0;
    __unsafe_unretained id<MTLRenderPipelineState> cached_pso = nil;
    bool dss_dirty = true;
    __unsafe_unretained id<MTLDepthStencilState> cached_dss = nil;
    bool samp_dirty[16] = {
        true, true, true, true, true, true, true, true,
        true, true, true, true, true, true, true, true
    };
    __unsafe_unretained id<MTLSamplerState> cached_samp[16] = {};

    // Persistent on-disk Metal binary archive + combined MSL library pre-warm cache
    id<MTLBinaryArchive> bin_archive = nil;
    std::string bin_archive_path;
    bool bin_archive_dirty = false;
    uint64_t bin_archive_last_dirty_frame = 0;
    uint32_t bin_archive_hits = 0;
    uint32_t bin_archive_misses = 0;

    std::string msl_cache_path;
    std::unordered_map<std::string, std::string> msl_cache_bodies;
    bool msl_cache_dirty = false;
    uint64_t msl_cache_last_dirty_frame = 0;

    uint32_t d3d9_com_va = 0;
    uint32_t com_va = 0;
    // Dynamic buffers bound in the current command buffer (reset on Present)
    std::vector<D3D9Buffer*> frame_bound_bufs;

    // Triple-buffered transient ring buffer for Draw*PrimitiveUP (zero per-draw MTLBuffer allocs)
    static constexpr uint32_t kRingSize = 8u << 20; // 8 MB per frame-in-flight
    id<MTLBuffer> ring_buf[3] = { nil, nil, nil };
    uint32_t ring_idx = 0;
    uint32_t ring_off = 0;
    dispatch_semaphore_t inflight_sem = nil;
    bool frame_sem_acquired = false;
    uint32_t layer_w = 0;
    uint32_t layer_h = 0;
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    uint64_t prof_nd_ns = 0;
    uint64_t prof_sem_ns = 0;
    std::atomic<uint64_t> prof_gpu_us{0};
    std::atomic<uint32_t> prof_gpu_cnt{0};
#endif

    // Per-encoder Metal state tracking (reset on every new MTLRenderCommandEncoder)
    __unsafe_unretained id<MTLRenderPipelineState> enc_pso = nil;
    __unsafe_unretained id<MTLDepthStencilState>   enc_dss = nil;
    uint32_t enc_cull = 0xFFFFFFFFu;
    bool enc_vp_valid = false;
    MTLViewport enc_vp = {};
    bool enc_sc_valid = false;
    MTLScissorRect enc_sc = {};
    __unsafe_unretained id<MTLTexture>      enc_tex[16] = {};
    __unsafe_unretained id<MTLSamplerState> enc_samp[16] = {};
    id<MTLBuffer>       enc_vb[8] = {};
    uint32_t            enc_vb_off[8] = {};
    bool enc_vs_f_dirty = true;
    uint32_t enc_vs_f_bound_cnt = 0;
    bool enc_vs_i_dirty = true;
    bool enc_vs_b_dirty = true;
    bool enc_ps_f_dirty = true;
    uint32_t enc_ps_f_bound_cnt = 0;
    bool enc_ps_i_dirty = true;
    bool enc_ps_b_dirty = true;
    bool enc_alpha_dirty = true;

    uint64_t frame_count = 0;
    uint64_t draw_count = 0;
    uint64_t api_draw_calls = 0;
    uint32_t shader_count = 0;
    uint32_t shader_ok = 0;
    uint32_t shader_fail = 0;
    uint32_t tex_count = 0;
};

static D3D9Device* g_active_d3d9_dev = nullptr;

static constexpr const char* kMslShaderPrefix =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n\n"
    "struct VSOut {\n"
    "    float4 position [[position]];\n"
    "    float4 tc0 [[user(tc0)]];\n"
    "    float4 tc1 [[user(tc1)]];\n"
    "    float4 tc2 [[user(tc2)]];\n"
    "    float4 tc3 [[user(tc3)]];\n"
    "    float4 tc4 [[user(tc4)]];\n"
    "    float4 tc5 [[user(tc5)]];\n"
    "    float4 tc6 [[user(tc6)]];\n"
    "    float4 tc7 [[user(tc7)]];\n"
    "    float4 tc8 [[user(tc8)]];\n"
    "    float4 tc9 [[user(tc9)]];\n"
    "    float4 col0 [[user(col0)]];\n"
    "    float4 col1 [[user(col1)]];\n"
    "    float4 fog  [[user(fog)]];\n"
    "};\n\n"
    "// --- SCIT_SHADER_BODY ---\n";

static constexpr const char* kMslCacheHeader =
    "// SCIT_MSL_CACHE_V1\n"
    "#include <metal_stdlib>\n"
    "using namespace metal;\n\n"
    "struct VSOut {\n"
    "    float4 position [[position]];\n"
    "    float4 tc0 [[user(tc0)]];\n"
    "    float4 tc1 [[user(tc1)]];\n"
    "    float4 tc2 [[user(tc2)]];\n"
    "    float4 tc3 [[user(tc3)]];\n"
    "    float4 tc4 [[user(tc4)]];\n"
    "    float4 tc5 [[user(tc5)]];\n"
    "    float4 tc6 [[user(tc6)]];\n"
    "    float4 tc7 [[user(tc7)]];\n"
    "    float4 tc8 [[user(tc8)]];\n"
    "    float4 tc9 [[user(tc9)]];\n"
    "    float4 col0 [[user(col0)]];\n"
    "    float4 col1 [[user(col1)]];\n"
    "    float4 fog  [[user(fog)]];\n"
    "};\n\n";

void d3d9_prewarm_shaders_early() {
    g_scit_prof_frames = (std::getenv("SCIT_PROFILE_FRAMES") != nullptr);
    if (g_prewarm_started) return;
    g_prewarm_started = true;
    if (!g_shared_mtl_dev) g_shared_mtl_dev = MTLCreateSystemDefaultDevice();
    if (!g_shared_mtl_dev) return;

    namespace fs = std::filesystem;
    const char* home = std::getenv("HOME");
    fs::path dir = home ? (fs::path(home) / "Library/Caches/SantaClausInTroubleRecomp")
                        : fs::path("/tmp/scit_metal_cache");
    std::error_code ec;
    fs::create_directories(dir, ec);
    fs::path msl_file = dir / "shaders_cache.metal";
    g_prewarm_msl_path = msl_file.string();
    if (!fs::exists(msl_file, ec)) return;

    std::ifstream ifs(msl_file, std::ios::binary);
    std::ostringstream ss;
    ss << ifs.rdbuf();
    std::string all_src = ss.str();
    if (all_src.rfind("// SCIT_MSL_CACHE_V1\n", 0) != 0) return;

    size_t pos = 0;
    const std::string tag = "// ENTRY ";
    while ((pos = all_src.find(tag, pos)) != std::string::npos) {
        size_t nl = all_src.find('\n', pos);
        if (nl == std::string::npos) break;
        std::string ename = all_src.substr(pos + tag.size(), nl - (pos + tag.size()));
        size_t next = all_src.find(tag, nl + 1);
        std::string body = (next == std::string::npos)
            ? all_src.substr(nl + 1)
            : all_src.substr(nl + 1, next - (nl + 1));
        if (!ename.empty() && !body.empty()) {
            g_prewarm_bodies[ename] = std::move(body);
        }
        pos = (next == std::string::npos) ? all_src.size() : next;
    }
    if (g_prewarm_bodies.empty()) return;

    // Compile each cached shader into its OWN MTLLibrary in parallel across all cores!
    // Per-shader libraries keep identical hashes regardless of future shader additions so
    // MTLBinaryArchive (pso_cache.metallib) achieves 100% hits permanently.
    id<MTLDevice> mdev = g_shared_mtl_dev;
    for (const auto& kv : g_prewarm_bodies) {
        std::string ename_copy = kv.first;
        std::string full_src = std::string(kMslShaderPrefix) + kv.second;
        NSString* ns_src = [NSString stringWithUTF8String:full_src.c_str()];
        NSString* ns_name = [NSString stringWithUTF8String:ename_copy.c_str()];
        [mdev newLibraryWithSource:ns_src options:nil completionHandler:^(id<MTLLibrary> lib, NSError* err) {
            (void)err;
            if (!lib) return;
            id<MTLFunction> fn = [lib newFunctionWithName:ns_name];
            if (fn) {
                std::lock_guard<std::mutex> lk(g_prewarm_mtx);
                g_prewarm_fns[ename_copy] = fn;
            }
        }];
    }
    std::printf("[d3d9_metal] Early parallel pre-warming %zu cached MSL shaders\n", g_prewarm_bodies.size());
}

static void d3d9_init_binary_archive(D3D9Device* dev) {
    if (!dev || !dev->mtl_dev) return;
    d3d9_prewarm_shaders_early();
    namespace fs = std::filesystem;
    const char* home = std::getenv("HOME");
    fs::path dir = home ? (fs::path(home) / "Library/Caches/SantaClausInTroubleRecomp")
                        : fs::path("/tmp/scit_metal_cache");
    std::error_code ec;
    fs::create_directories(dir, ec);
    fs::path cache_file = dir / "pso_cache.metallib";
    dev->bin_archive_path = cache_file.string();
    dev->msl_cache_path = g_prewarm_msl_path.empty() ? (dir / "shaders_cache.metal").string() : g_prewarm_msl_path;
    dev->msl_cache_bodies = g_prewarm_bodies;

    MTLBinaryArchiveDescriptor* desc = [[MTLBinaryArchiveDescriptor alloc] init];
    NSError* err = nil;
    if (fs::exists(cache_file, ec)) {
        desc.url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:dev->bin_archive_path.c_str()]];
        dev->bin_archive = [dev->mtl_dev newBinaryArchiveWithDescriptor:desc error:&err];
        if (dev->bin_archive) {
            std::printf("[d3d9_metal] Loaded Metal binary PSO cache: %s\n", dev->bin_archive_path.c_str());
            return;
        }
    }
    desc.url = nil;
    err = nil;
    dev->bin_archive = [dev->mtl_dev newBinaryArchiveWithDescriptor:desc error:&err];
    if (dev->bin_archive) {
        std::printf("[d3d9_metal] Initialized new Metal binary PSO cache: %s\n", dev->bin_archive_path.c_str());
    }
}

static void d3d9_flush_shader_cache_impl(bool async) {
    D3D9Device* dev = g_active_d3d9_dev;
    if (!dev) return;
    bool save_bin = (dev->bin_archive && dev->bin_archive_dirty && !dev->bin_archive_path.empty());
    bool save_msl = (dev->msl_cache_dirty && !dev->msl_cache_path.empty() && !dev->msl_cache_bodies.empty());
    if (!save_bin && !save_msl) return;

    id<MTLBinaryArchive> archive = save_bin ? dev->bin_archive : nil;
    std::string dst_path = dev->bin_archive_path;
    uint32_t hits = dev->bin_archive_hits;
    uint32_t misses = dev->bin_archive_misses;
    if (save_bin) dev->bin_archive_dirty = false;

    std::string msl_dst_path = dev->msl_cache_path;
    std::string msl_combined;
    size_t msl_cnt = 0;
    if (save_msl) {
        dev->msl_cache_dirty = false;
        msl_cnt = dev->msl_cache_bodies.size();
        msl_combined.reserve(msl_cnt * 2048u);
        msl_combined += kMslCacheHeader;
        for (const auto& kv : dev->msl_cache_bodies) {
            msl_combined += "// ENTRY ";
            msl_combined += kv.first;
            msl_combined += "\n";
            msl_combined += kv.second;
            if (!kv.second.empty() && kv.second.back() != '\n') msl_combined += "\n";
        }
    }

    auto do_save = [archive, dst_path, hits, misses, save_bin, save_msl, msl_dst_path, msl_combined = std::move(msl_combined), msl_cnt]() {
        @autoreleasepool {
            if (save_msl) {
                std::string tmp_msl = msl_dst_path + ".tmp";
                if (FILE* f = std::fopen(tmp_msl.c_str(), "wb")) {
                    std::fwrite(msl_combined.data(), 1, msl_combined.size(), f);
                    std::fclose(f);
                    std::rename(tmp_msl.c_str(), msl_dst_path.c_str());
                    std::printf("[d3d9_metal] Saved combined MSL shader cache (%zu shaders)\n", msl_cnt);
                }
            }
            if (save_bin && archive) {
                std::string tmp_path = dst_path + ".tmp";
                NSURL* tmp_url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:tmp_path.c_str()]];
                NSError* err = nil;
                if ([archive serializeToURL:tmp_url error:&err]) {
                    std::rename(tmp_path.c_str(), dst_path.c_str());
                    std::printf("[d3d9_metal] Saved Metal binary PSO cache (%u hits, %u newly cached)\n",
                                hits, misses);
                }
            }
        }
    };
    if (async) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ do_save(); });
    } else {
        do_save();
    }
}

void d3d9_flush_shader_cache() {
    d3d9_flush_shader_cache_impl(false);
}

static uint32_t g_vt_d3d9 = 0;
static uint32_t g_vt_dev  = 0;
static uint32_t g_vt_vb   = 0;
static uint32_t g_vt_ib   = 0;
static uint32_t g_vt_surf = 0;
static uint32_t g_vt_tex2d = 0;
static uint32_t g_vt_texcube = 0;
static uint32_t g_vt_texvol = 0;
static uint32_t g_vt_vdecl = 0;
static uint32_t g_vt_vs = 0;
static uint32_t g_vt_ps = 0;
static uint32_t g_vt_sb = 0;
static uint32_t g_vt_query = 0;

static uint64_t fnv1a_64(const void* data, size_t len) {
    const uint8_t* p = (const uint8_t*)data;
    uint64_t h = 14695981039346656037ull;
    for (size_t i = 0; i < len; i++) { h ^= p[i]; h *= 1099511628211ull; }
    return h;
}

static void dev_end_encoder(D3D9Device* dev) {
    if (dev->encoder) {
        [dev->encoder endEncoding];
        dev->encoder = nil;
    }
    dev->encoder_dirty = true;
}

static void dev_reset_encoder_cache(D3D9Device* dev) {
    dev->enc_pso = nil;
    dev->enc_dss = nil;
    dev->enc_cull = 0xFFFFFFFFu;
    dev->enc_vp_valid = false;
    dev->enc_sc_valid = false;
    for (int i = 0; i < 16; i++) { dev->enc_tex[i] = nil; dev->enc_samp[i] = nil; }
    for (int i = 0; i < 8; i++)  { dev->enc_vb[i] = nil;  dev->enc_vb_off[i] = 0xFFFFFFFFu; }
    dev->enc_vs_f_dirty = true;
    dev->enc_vs_f_bound_cnt = 0;
    dev->enc_vs_i_dirty = true;
    dev->enc_vs_b_dirty = true;
    dev->enc_ps_f_dirty = true;
    dev->enc_ps_f_bound_cnt = 0;
    dev->enc_ps_i_dirty = true;
    dev->enc_ps_b_dirty = true;
    dev->enc_alpha_dirty = true;
}

static id<MTLBuffer> dev_ring_alloc(D3D9Device* dev, const void* src, size_t bytes, uint32_t& out_offset) {
    uint32_t aligned = (uint32_t)((bytes + 15u) & ~15u);
    id<MTLBuffer> rb = dev->ring_buf[dev->ring_idx];
    if (rb && aligned <= D3D9Device::kRingSize && (dev->ring_off + aligned) <= D3D9Device::kRingSize) {
        out_offset = dev->ring_off;
        std::memcpy((uint8_t*)[rb contents] + out_offset, src, bytes);
        dev->ring_off += aligned;
        return rb;
    }
    out_offset = 0;
    return [dev->mtl_dev newBufferWithBytes:src length:std::max<size_t>(16u, bytes) options:MTLResourceStorageModeShared];
}

static void dev_set_layer_drawable_size(D3D9Device* dev, uint32_t w, uint32_t h) {
    if (!dev || !dev->metal_layer) return;
    if (dev->layer_w == w && dev->layer_h == h) return;
    dev->layer_w = w;
    dev->layer_h = h;
    CAMetalLayer* layer = dev->metal_layer;
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    dispatch_block_t blk = ^{
        layer.drawableSize = CGSizeMake(w, h);
    };
    if ([NSThread isMainThread]) blk();
    else dispatch_sync(dispatch_get_main_queue(), blk);
#else
    layer.drawableSize = CGSizeMake(w, h);
#endif
}

static void dev_ensure_cmd_buf(D3D9Device* dev) {
    if (!dev->cmd_buf) {
        if (dev->inflight_sem && !dev->frame_sem_acquired) {
            // Pace CPU to at most 3 in-flight frames so ring_buf[0..2] is never raced
            // and CAMetalLayer.nextDrawable never double-stalls on VSync.
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
            uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#endif
            long res = dispatch_semaphore_wait(dev->inflight_sem,
                                               dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)));
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
            dev->prof_sem_ns += (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0);
#endif
            dev->frame_sem_acquired = (res == 0);
        }
        dev->cmd_buf = [dev->mtl_queue commandBuffer];
    }
}

static void dev_ensure_drawable(D3D9Device* dev) {
    dev_ensure_cmd_buf(dev);
    if (!dev->drawable && dev->metal_layer) {
        if (__builtin_expect(dev->layer_w != dev->bb_width || dev->layer_h != dev->bb_height, 0)) {
            dev_set_layer_drawable_size(dev, dev->bb_width, dev->bb_height);
        }
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (void* raw_d = ios_acquire_next_drawable()) {
            dev->drawable = (id<CAMetalDrawable>)CFBridgingRelease(raw_d);
        }
        dev->prof_nd_ns += (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0);
#else
        dev->drawable = [dev->metal_layer nextDrawable];
#endif
    }
}

static inline void* surface_get_mtl_tex_raw(D3D9Device* dev, D3D9Surface* s) {
    if (!s) return nullptr;
    if (s->is_backbuffer) {
        if (__builtin_expect(!dev->drawable, 0)) dev_ensure_drawable(dev);
        return dev->drawable ? (__bridge void*)dev->drawable.texture : nullptr;
    }
    if (s->parent_tex) return (__bridge void*)s->parent_tex->mtl_tex;
    return (__bridge void*)s->mtl_tex;
}
#define SURFACE_MTL_TEX(dev, s) ((__bridge id<MTLTexture>)surface_get_mtl_tex_raw((dev), (s)))

static void dev_ensure_encoder(D3D9Device* dev) {
    if (dev->encoder && !dev->encoder_dirty) return;
    dev_end_encoder(dev);
    dev_ensure_cmd_buf(dev);

    MTLRenderPassDescriptor* rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    bool any_rt = false;
    for (int i = 0; i < 4; i++) {
        if (!dev->rt[i]) continue;
        __unsafe_unretained id<MTLTexture> t = SURFACE_MTL_TEX(dev, dev->rt[i]);
        if (!t) continue;
        rpd.colorAttachments[i].texture = t;
        rpd.colorAttachments[i].level = dev->rt[i]->mip_level;
        rpd.colorAttachments[i].slice = dev->rt[i]->cube_face;
        rpd.colorAttachments[i].loadAction = dev->pending_clear_color ? MTLLoadActionClear : MTLLoadActionLoad;
        rpd.colorAttachments[i].storeAction = MTLStoreActionStore;
        rpd.colorAttachments[i].clearColor = dev->clear_color;
        any_rt = true;
    }
    if (!any_rt) return;

    if (dev->ds) {
        __unsafe_unretained id<MTLTexture> dt = SURFACE_MTL_TEX(dev, dev->ds);
        if (dt) {
            rpd.depthAttachment.texture = dt;
            rpd.depthAttachment.loadAction = dev->pending_clear_depth ? MTLLoadActionClear : MTLLoadActionLoad;
            rpd.depthAttachment.storeAction = MTLStoreActionStore;
            rpd.depthAttachment.clearDepth = dev->clear_depth;
            if (dt.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
                rpd.stencilAttachment.texture = dt;
                rpd.stencilAttachment.loadAction = dev->pending_clear_stencil ? MTLLoadActionClear : MTLLoadActionLoad;
                rpd.stencilAttachment.storeAction = MTLStoreActionStore;
                rpd.stencilAttachment.clearStencil = dev->clear_stencil;
            }
        }
    }

    dev->pending_clear_color = false;
    dev->pending_clear_depth = false;
    dev->pending_clear_stencil = false;
    dev->encoder = [dev->cmd_buf renderCommandEncoderWithDescriptor:rpd];
    dev->encoder_dirty = false;
    dev_reset_encoder_cache(dev);
    if (dev->encoder) {
        [dev->encoder setFrontFacingWinding:MTLWindingClockwise];
        if (dev->dummy_zero_vb) [dev->encoder setVertexBuffer:dev->dummy_zero_vb offset:0 atIndex:16];
    }
}

// --- Shared Texture & Surface Creation / Upload ---
static uint32_t ensure_surf_vtable();
static uint32_t ensure_tex2d_vtable();
static uint32_t ensure_texcube_vtable();
static uint32_t ensure_texvol_vtable();

static D3D9Surface* make_surface_obj(D3D9Device* dev, D3D9Texture* parent, uint32_t w, uint32_t h, uint32_t fmt, uint32_t level, uint32_t face, bool is_bb, bool is_ds, id<MTLTexture> standalone_tex) {
    D3D9Surface* s = new D3D9Surface();
    s->dev = dev;
    s->parent_tex = parent;
    s->width = std::max(1u, w);
    s->height = std::max(1u, h);
    s->format = fmt;
    s->mip_level = level;
    s->cube_face = face;
    s->is_backbuffer = is_bb;
    s->is_depth = is_ds;
    s->mtl_tex = standalone_tex;
    s->com_va = alloc_com_object(ensure_surf_vtable(), s);
    return s;
}

D3D9Texture* d3d9_create_texture_internal(D3D9Device* dev, int kind, uint32_t w, uint32_t h, uint32_t d, uint32_t levels, uint32_t usage, uint32_t fmt) {
    if (w == 0) w = 1;
    if (h == 0) h = 1;
    if (d == 0) d = 1;
    uint32_t max_dim = std::max({w, h, d});
    uint32_t full_levels = 1;
    while ((max_dim >> full_levels) > 0) full_levels++;
    if (levels == 0 || levels > full_levels) levels = full_levels;

    MTLPixelFormat mfmt = d3d9_to_mtl_format(fmt);
    MTLTextureDescriptor* desc = [[MTLTextureDescriptor alloc] init];
    desc.pixelFormat = mfmt;
    desc.width = w;
    desc.height = h;
    desc.depth = (kind == 2) ? d : 1;
    desc.mipmapLevelCount = levels;
    desc.textureType = (kind == 1) ? MTLTextureTypeCube : (kind == 2) ? MTLTextureType3D : MTLTextureType2D;
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;
    if ((usage & 1u) || (usage & 2u)) { // D3DUSAGE_RENDERTARGET or DEPTHSTENCIL
        desc.usage |= MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModePrivate;
    }
    if (fmt == D3DFMT_A8) {
        desc.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleZero, MTLTextureSwizzleZero, MTLTextureSwizzleZero, MTLTextureSwizzleRed);
    } else if (fmt == D3DFMT_L8) {
        desc.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleRed, MTLTextureSwizzleRed, MTLTextureSwizzleOne);
    } else if (fmt == D3DFMT_A8L8) {
        desc.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleRed, MTLTextureSwizzleRed, MTLTextureSwizzleGreen);
    } else if (fmt == D3DFMT_X8R8G8B8 || fmt == D3DFMT_X8B8G8R8 || fmt == D3DFMT_X1R5G5B5) {
        desc.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen, MTLTextureSwizzleBlue, MTLTextureSwizzleOne);
    }

    id<MTLTexture> mtex = [dev->mtl_dev newTextureWithDescriptor:desc];
    D3D9Texture* tex = new D3D9Texture();
    tex->dev = dev;
    tex->kind = kind;
    tex->width = w;
    tex->height = h;
    tex->depth = d;
    tex->levels = levels;
    tex->usage = usage;
    tex->format = fmt;
    tex->mtl_tex = mtex;
    if (dev) dev->tex_count++;

    uint32_t vt = (kind == 1) ? ensure_texcube_vtable() : (kind == 2) ? ensure_texvol_vtable() : ensure_tex2d_vtable();
    tex->com_va = alloc_com_object(vt, tex);

    if (kind == 0) {
        for (uint32_t lv = 0; lv < levels; lv++) {
            tex->surfaces.push_back(make_surface_obj(dev, tex, std::max(1u, w >> lv), std::max(1u, h >> lv), fmt, lv, 0, false, (usage & 2u) != 0, nil));
        }
    } else if (kind == 1) {
        for (uint32_t face = 0; face < 6; face++) {
            for (uint32_t lv = 0; lv < levels; lv++) {
                tex->surfaces.push_back(make_surface_obj(dev, tex, std::max(1u, w >> lv), std::max(1u, h >> lv), fmt, lv, face, false, false, nil));
            }
        }
    } else {
        tex->vol_staging_va.assign(levels, 0);
        tex->vol_staging_pitch.assign(levels, 0);
        tex->vol_staging_slice.assign(levels, 0);
    }
    return tex;
}

#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
// Software DXT1 / DXT3 / DXT5 -> RGBA8 decoder for iOS Metal (which lacks BC1-BC3 hardware formats)
static inline void dxt_unpack_rgb565(uint16_t c, uint8_t& r, uint8_t& g, uint8_t& b) {
    uint8_t r5 = (uint8_t)((c >> 11) & 0x1Fu);
    uint8_t g6 = (uint8_t)((c >> 5)  & 0x3Fu);
    uint8_t b5 = (uint8_t)(c & 0x1Fu);
    r = (uint8_t)((r5 << 3) | (r5 >> 2));
    g = (uint8_t)((g6 << 2) | (g6 >> 4));
    b = (uint8_t)((b5 << 3) | (b5 >> 2));
}

static void dxt_decode_color_block(const uint8_t* blk, bool is_dxt1, uint8_t out_rgba[16][4]) {
    uint16_t c0 = (uint16_t)(blk[0] | (blk[1] << 8));
    uint16_t c1 = (uint16_t)(blk[2] | (blk[3] << 8));
    uint8_t pal[4][4];
    dxt_unpack_rgb565(c0, pal[0][0], pal[0][1], pal[0][2]); pal[0][3] = 255;
    dxt_unpack_rgb565(c1, pal[1][0], pal[1][1], pal[1][2]); pal[1][3] = 255;
    if (!is_dxt1 || c0 > c1) {
        for (int i = 0; i < 3; i++) {
            pal[2][i] = (uint8_t)((2 * pal[0][i] + pal[1][i] + 1) / 3);
            pal[3][i] = (uint8_t)((pal[0][i] + 2 * pal[1][i] + 1) / 3);
        }
        pal[2][3] = 255;
        pal[3][3] = 255;
    } else {
        for (int i = 0; i < 3; i++) {
            pal[2][i] = (uint8_t)((pal[0][i] + pal[1][i]) >> 1);
            pal[3][i] = 0;
        }
        pal[2][3] = 255;
        pal[3][3] = 0;
    }
    uint32_t bits = (uint32_t)blk[4] | ((uint32_t)blk[5] << 8) | ((uint32_t)blk[6] << 16) | ((uint32_t)blk[7] << 24);
    for (int i = 0; i < 16; i++) {
        uint32_t idx = (bits >> (i * 2)) & 3u;
        out_rgba[i][0] = pal[idx][0];
        out_rgba[i][1] = pal[idx][1];
        out_rgba[i][2] = pal[idx][2];
        out_rgba[i][3] = pal[idx][3];
    }
}

static void decode_dxt_slice_to_rgba8(uint32_t fmt, uint32_t w, uint32_t h, const uint8_t* src, uint32_t src_pitch, uint8_t* dst) {
    bool is_dxt1 = (fmt == D3DFMT_DXT1);
    bool is_dxt3 = (fmt == D3DFMT_DXT2 || fmt == D3DFMT_DXT3);
    uint32_t block_bytes = is_dxt1 ? 8u : 16u;
    uint32_t bx_cnt = std::max(1u, (w + 3u) / 4u);
    uint32_t by_cnt = std::max(1u, (h + 3u) / 4u);
    uint32_t row_stride = src_pitch ? src_pitch : (bx_cnt * block_bytes);

    for (uint32_t by = 0; by < by_cnt; by++) {
        const uint8_t* row = src + (size_t)by * row_stride;
        for (uint32_t bx = 0; bx < bx_cnt; bx++) {
            const uint8_t* blk = row + (size_t)bx * block_bytes;
            uint8_t px[16][4];
            if (is_dxt1) {
                dxt_decode_color_block(blk, true, px);
            } else if (is_dxt3) {
                dxt_decode_color_block(blk + 8, false, px);
                for (int i = 0; i < 8; i++) {
                    uint8_t b = blk[i];
                    uint8_t a0 = (uint8_t)(b & 0x0Fu);
                    uint8_t a1 = (uint8_t)(b >> 4);
                    px[i * 2 + 0][3] = (uint8_t)(a0 | (a0 << 4));
                    px[i * 2 + 1][3] = (uint8_t)(a1 | (a1 << 4));
                }
            } else {
                // DXT4 / DXT5 interpolated alpha
                dxt_decode_color_block(blk + 8, false, px);
                uint8_t a[8];
                a[0] = blk[0];
                a[1] = blk[1];
                if (a[0] > a[1]) {
                    for (int k = 1; k <= 6; k++) {
                        a[k + 1] = (uint8_t)(((7 - k) * a[0] + k * a[1] + 3) / 7);
                    }
                } else {
                    for (int k = 1; k <= 4; k++) {
                        a[k + 1] = (uint8_t)(((5 - k) * a[0] + k * a[1] + 2) / 5);
                    }
                    a[6] = 0;
                    a[7] = 255;
                }
                uint64_t abits = 0;
                for (int k = 0; k < 6; k++) abits |= ((uint64_t)blk[2 + k]) << (k * 8);
                for (int i = 0; i < 16; i++) {
                    px[i][3] = a[(abits >> (i * 3)) & 7u];
                }
            }
            for (uint32_t ly = 0; ly < 4; ly++) {
                uint32_t py = by * 4u + ly;
                if (py >= h) break;
                for (uint32_t lx = 0; lx < 4; lx++) {
                    uint32_t px_x = bx * 4u + lx;
                    if (px_x >= w) break;
                    uint8_t* outp = dst + ((size_t)py * w + px_x) * 4u;
                    const uint8_t* inp = px[ly * 4u + lx];
                    outp[0] = inp[0]; outp[1] = inp[1]; outp[2] = inp[2]; outp[3] = inp[3];
                }
            }
        }
    }
}
#endif

void d3d9_upload_surface_data(D3D9Surface* surf, const void* src, uint32_t src_pitch) {
    if (!surf || !src) return;
    id<MTLTexture> mtex = surf->parent_tex ? surf->parent_tex->mtl_tex : surf->mtl_tex;
    if (!mtex || mtex.storageMode == MTLStorageModePrivate) return;
    uint32_t w = surf->width, h = surf->height;
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    if (is_dxt_format(surf->format)) {
        std::vector<uint8_t> rgba((size_t)w * h * 4u);
        decode_dxt_slice_to_rgba8(surf->format, w, h, (const uint8_t*)src, src_pitch, rgba.data());
        [mtex replaceRegion:MTLRegionMake2D(0, 0, w, h)
                mipmapLevel:surf->mip_level
                      slice:surf->cube_face
                  withBytes:rgba.data()
                bytesPerRow:w * 4u
              bytesPerImage:0];
        return;
    }
#endif
    // Handle R8G8B8 (24-bit) -> BGRA8 conversion if needed
    if (surf->format == D3DFMT_R8G8B8) {
        std::vector<uint8_t> tmp(w * h * 4);
        const uint8_t* sp = (const uint8_t*)src;
        for (uint32_t y = 0; y < h; y++) {
            for (uint32_t x = 0; x < w; x++) {
                tmp[(y * w + x) * 4 + 0] = sp[y * src_pitch + x * 3 + 0];
                tmp[(y * w + x) * 4 + 1] = sp[y * src_pitch + x * 3 + 1];
                tmp[(y * w + x) * 4 + 2] = sp[y * src_pitch + x * 3 + 2];
                tmp[(y * w + x) * 4 + 3] = 255;
            }
        }
        [mtex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:surf->mip_level slice:surf->cube_face withBytes:tmp.data() bytesPerRow:w * 4 bytesPerImage:0];
        return;
    }
    [mtex replaceRegion:MTLRegionMake2D(0, 0, w, h)
            mipmapLevel:surf->mip_level
                  slice:surf->cube_face
              withBytes:src
            bytesPerRow:src_pitch
          bytesPerImage:0];
}

void d3d9_upload_volume_level(D3D9Texture* tex, uint32_t level, const void* src, uint32_t row_pitch, uint32_t slice_pitch) {
    if (!tex || !tex->mtl_tex || !src || level >= tex->levels) return;
    uint32_t w = std::max(1u, tex->width >> level);
    uint32_t h = std::max(1u, tex->height >> level);
    uint32_t d = std::max(1u, tex->depth >> level);
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    if (is_dxt_format(tex->format)) {
        size_t slice_rgba = (size_t)w * h * 4u;
        std::vector<uint8_t> rgba(slice_rgba * d);
        for (uint32_t z = 0; z < d; z++) {
            decode_dxt_slice_to_rgba8(tex->format, w, h,
                                      (const uint8_t*)src + (size_t)z * slice_pitch,
                                      row_pitch,
                                      rgba.data() + z * slice_rgba);
        }
        [tex->mtl_tex replaceRegion:MTLRegionMake3D(0, 0, 0, w, h, d)
                        mipmapLevel:level
                              slice:0
                          withBytes:rgba.data()
                        bytesPerRow:w * 4u
                      bytesPerImage:slice_rgba];
        return;
    }
#endif
    [tex->mtl_tex replaceRegion:MTLRegionMake3D(0, 0, 0, w, h, d)
                    mipmapLevel:level
                          slice:0
                      withBytes:src
                    bytesPerRow:row_pitch
                  bytesPerImage:slice_pitch];
}

// --- Fallback Shaders (when SetVertexShader(NULL) or SetPixelShader(NULL)) ---
static void dev_init_fallbacks(D3D9Device* dev) {
    // 1x1 white dummy textures
    MTLTextureDescriptor* d2 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:1 height:1 mipmapped:NO];
    d2.storageMode = MTLStorageModeShared;
    dev->dummy_tex_2d = [dev->mtl_dev newTextureWithDescriptor:d2];
    uint32_t white = 0xFFFFFFFFu;
    [dev->dummy_tex_2d replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&white bytesPerRow:4];

    MTLTextureDescriptor* dc = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm size:1 mipmapped:NO];
    dc.storageMode = MTLStorageModeShared;
    dev->dummy_tex_cube = [dev->mtl_dev newTextureWithDescriptor:dc];
    for (int f = 0; f < 6; f++) [dev->dummy_tex_cube replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 slice:f withBytes:&white bytesPerRow:4 bytesPerImage:4];

    MTLTextureDescriptor* d3 = [[MTLTextureDescriptor alloc] init];
    d3.textureType = MTLTextureType3D; d3.pixelFormat = MTLPixelFormatBGRA8Unorm;
    d3.width = 1; d3.height = 1; d3.depth = 1; d3.storageMode = MTLStorageModeShared;
    dev->dummy_tex_3d = [dev->mtl_dev newTextureWithDescriptor:d3];
    [dev->dummy_tex_3d replaceRegion:MTLRegionMake3D(0, 0, 0, 1, 1, 1) mipmapLevel:0 slice:0 withBytes:&white bytesPerRow:4 bytesPerImage:4];

    float zero_vtx[64] = {};
    zero_vtx[3] = 1.0f; // default (0, 0, 0, 1) for missing attributes
    dev->dummy_zero_vb = [dev->mtl_dev newBufferWithBytes:zero_vtx length:sizeof(zero_vtx) options:MTLResourceStorageModeShared];

    NSString* fb_src = @R"(
#include <metal_stdlib>
using namespace metal;
struct VSIn {
    float4 pos [[attribute(0)]];
    float4 tc0 [[attribute(8)]];
    float4 col [[attribute(18)]];
};
struct VSOut {
    float4 position [[position]];
    float4 tc0 [[user(tc0)]];
    float4 tc1 [[user(tc1)]];
    float4 tc2 [[user(tc2)]];
    float4 tc3 [[user(tc3)]];
    float4 tc4 [[user(tc4)]];
    float4 tc5 [[user(tc5)]];
    float4 tc6 [[user(tc6)]];
    float4 tc7 [[user(tc7)]];
    float4 tc8 [[user(tc8)]];
    float4 tc9 [[user(tc9)]];
    float4 col0 [[user(col0)]];
    float4 col1 [[user(col1)]];
    float4 fog  [[user(fog)]];
};
struct PSOut { float4 c0 [[color(0)]]; };
vertex VSOut fb_vs(VSIn vin [[stage_in]], constant float4* c [[buffer(0)]]) {
    VSOut o = {};
    // c[252] holds (invW, invH, isRHW, 0) for screen-space XYZRHW quads or identity
    if (c[252].z > 0.5f) {
        float x = (vin.pos.x * c[252].x) * 2.0f - 1.0f;
        float y = 1.0f - (vin.pos.y * c[252].y) * 2.0f;
        o.position = float4(x, y, vin.pos.z, 1.0f);
    } else {
        float4x4 mvp = float4x4(c[248], c[249], c[250], c[251]);
        o.position = mvp * float4(vin.pos.xyz, 1.0f);
    }
    o.tc0 = vin.tc0;
    o.col0 = vin.col;
    return o;
}
fragment PSOut fb_ps(VSOut pin [[stage_in]], texture2d<float> tex_0 [[texture(0)]], sampler samp_0 [[sampler(0)]]) {
    PSOut o;
    float4 t = tex_0.sample(samp_0, pin.tc0.xy);
    o.c0 = t * pin.col0;
    return o;
}
)";
    NSError* err = nil;
    id<MTLLibrary> lib = [dev->mtl_dev newLibraryWithSource:fb_src options:nil error:&err];
    if (err) std::fprintf(stderr, "[d3d9_metal] Fallback shader err: %s\n", [[err localizedDescription] UTF8String]);
    dev->fallback_vs = new D3D9Shader();
    dev->fallback_vs->mtl_fn = [lib newFunctionWithName:@"fb_vs"];
    dev->fallback_vs->compiled.vs_attr_mask = (1u << 0) | (1u << 8) | (1u << 18);
    dev->fallback_vs->compiled.max_const_f = 256;
    dev->fallback_vs->hash = 0xFB000001ull;
    dev->fallback_ps = new D3D9Shader();
    dev->fallback_ps->is_pixel = true;
    dev->fallback_ps->compiled.sampler_mask = 1u;
    dev->fallback_ps->compiled.sampler_kinds[0] = SAMP_2D;
    dev->fallback_ps->compiled.num_color_outputs = 1;
    dev->fallback_ps->compiled.max_const_f = 4;
    dev->fallback_ps->mtl_fn = [lib newFunctionWithName:@"fb_ps"];
    dev->fallback_ps->hash = 0xFB000002ull;
}

// --- Pipeline / DepthStencil / Sampler State Builders ---
static MTLVertexFormat d3d9_decltype_to_mtl(uint8_t t) {
    switch (t) {
        case 0: return MTLVertexFormatFloat;             // FLOAT1
        case 1: return MTLVertexFormatFloat2;            // FLOAT2
        case 2: return MTLVertexFormatFloat3;            // FLOAT3
        case 3: return MTLVertexFormatFloat4;            // FLOAT4
        case 4: return MTLVertexFormatUChar4Normalized_BGRA; // D3DCOLOR
        case 5: return MTLVertexFormatUChar4;            // UBYTE4
        case 6: return MTLVertexFormatShort2;            // SHORT2
        case 7: return MTLVertexFormatShort4;            // SHORT4
        case 8: return MTLVertexFormatUChar4Normalized;  // UBYTE4N
        case 9: return MTLVertexFormatShort2Normalized;  // SHORT2N
        case 10: return MTLVertexFormatShort4Normalized; // SHORT4N
        case 11: return MTLVertexFormatUShort2Normalized;// USHORT2N
        case 12: return MTLVertexFormatUShort4Normalized;// USHORT4N
        case 15: return MTLVertexFormatHalf2;            // FLOAT16_2
        case 16: return MTLVertexFormatHalf4;            // FLOAT16_4
        default: return MTLVertexFormatFloat4;
    }
}

static MTLBlendFactor d3d9_blend_to_mtl(uint32_t b) {
    switch (b) {
        case 1: return MTLBlendFactorZero;
        case 2: return MTLBlendFactorOne;
        case 3: return MTLBlendFactorSourceColor;
        case 4: return MTLBlendFactorOneMinusSourceColor;
        case 5: return MTLBlendFactorSourceAlpha;
        case 6: return MTLBlendFactorOneMinusSourceAlpha;
        case 7: return MTLBlendFactorDestinationAlpha;
        case 8: return MTLBlendFactorOneMinusDestinationAlpha;
        case 9: return MTLBlendFactorDestinationColor;
        case 10: return MTLBlendFactorOneMinusDestinationColor;
        case 11: return MTLBlendFactorSourceAlphaSaturated;
        default: return MTLBlendFactorOne;
    }
}

static MTLBlendOperation d3d9_blendop_to_mtl(uint32_t op) {
    switch (op) {
        case 1: return MTLBlendOperationAdd;
        case 2: return MTLBlendOperationSubtract;
        case 3: return MTLBlendOperationReverseSubtract;
        case 4: return MTLBlendOperationMin;
        case 5: return MTLBlendOperationMax;
        default: return MTLBlendOperationAdd;
    }
}

static MTLCompareFunction d3d9_cmp_to_mtl(uint32_t f) {
    switch (f) {
        case 1: return MTLCompareFunctionNever;
        case 2: return MTLCompareFunctionLess;
        case 3: return MTLCompareFunctionEqual;
        case 4: return MTLCompareFunctionLessEqual;
        case 5: return MTLCompareFunctionGreater;
        case 6: return MTLCompareFunctionNotEqual;
        case 7: return MTLCompareFunctionGreaterEqual;
        case 8: return MTLCompareFunctionAlways;
        default: return MTLCompareFunctionLessEqual;
    }
}

static MTLVertexDescriptor* build_vertex_descriptor(D3D9Device* dev, D3D9Shader* vs, uint32_t override_stride) {
    MTLVertexDescriptor* vd = [MTLVertexDescriptor vertexDescriptor];
    bool stream_used[8] = {};
    uint32_t provided_attrs = 0;
    if (dev->cur_vdecl && !dev->cur_vdecl->elems.empty()) {
        for (const auto& e : dev->cur_vdecl->elems) {
            if (e.stream >= 8 || e.type == 17) continue;
            int attr = d3d9_usage_to_metal_attr(e.usage, e.usage_idx);
            vd.attributes[attr].format = d3d9_decltype_to_mtl(e.type);
            vd.attributes[attr].offset = e.offset;
            vd.attributes[attr].bufferIndex = 8 + e.stream;
            stream_used[e.stream] = true;
            if (attr >= 0 && attr < 32) provided_attrs |= (1u << attr);
        }
        for (int s = 0; s < 8; s++) {
            if (stream_used[s]) {
                uint32_t st = (s == 0 && override_stride) ? override_stride : dev->streams[s].stride;
                vd.layouts[8 + s].stride = st ? st : 32;
                vd.layouts[8 + s].stepFunction = MTLVertexStepFunctionPerVertex;
            }
        }
    } else {
        // Build from FVF
        uint32_t fvf = dev->cur_fvf;
        uint32_t off = 0;
        if ((fvf & 0x0E) == 0x04) { // XYZRHW
            vd.attributes[0].format = MTLVertexFormatFloat4; vd.attributes[0].offset = off; vd.attributes[0].bufferIndex = 8; off += 16;
        } else { // XYZ
            vd.attributes[0].format = MTLVertexFormatFloat3; vd.attributes[0].offset = off; vd.attributes[0].bufferIndex = 8; off += 12;
        }
        provided_attrs |= (1u << 0);
        if (fvf & 0x10) { // NORMAL
            vd.attributes[4].format = MTLVertexFormatFloat3; vd.attributes[4].offset = off; vd.attributes[4].bufferIndex = 8; off += 12;
            provided_attrs |= (1u << 4);
        }
        if (fvf & 0x40) { // DIFFUSE
            vd.attributes[18].format = MTLVertexFormatUChar4Normalized_BGRA; vd.attributes[18].offset = off; vd.attributes[18].bufferIndex = 8; off += 4;
            provided_attrs |= (1u << 18);
        }
        if (fvf & 0x80) { // SPECULAR
            vd.attributes[19].format = MTLVertexFormatUChar4Normalized_BGRA; vd.attributes[19].offset = off; vd.attributes[19].bufferIndex = 8; off += 4;
            provided_attrs |= (1u << 19);
        }
        uint32_t tex_cnt = (fvf >> 8) & 0xFu;
        for (uint32_t t = 0; t < tex_cnt && t < 8; t++) {
            vd.attributes[8 + t].format = MTLVertexFormatFloat2; vd.attributes[8 + t].offset = off; vd.attributes[8 + t].bufferIndex = 8; off += 8;
            provided_attrs |= (1u << (8 + t));
        }
        uint32_t st = override_stride ? override_stride : (dev->streams[0].stride ? dev->streams[0].stride : off);
        vd.layouts[8].stride = st ? st : 32;
        vd.layouts[8].stepFunction = MTLVertexStepFunctionPerVertex;
    }

    // Bind any attribute declared by the vertex shader but missing from the vertex decl/FVF to constant (0,0,0,1) buffer 16!
    uint32_t missing = vs ? (vs->compiled.vs_attr_mask & ~provided_attrs) : 0u;
    if (missing) {
        for (int a = 0; a < 31; a++) {
            if (missing & (1u << a)) {
                vd.attributes[a].format = MTLVertexFormatFloat4;
                vd.attributes[a].offset = 0;
                vd.attributes[a].bufferIndex = 16;
            }
        }
        vd.layouts[16].stride = 16;
        vd.layouts[16].stepFunction = MTLVertexStepFunctionConstant;
        vd.layouts[16].stepRate = 0;
    }
    return vd;
}

static void ensure_pso_cached(D3D9Device* dev, uint32_t override_stride) {
    D3D9Shader* vs = (dev->cur_vs && !dev->cur_vs->is_pixel && dev->cur_vs->mtl_fn) ? dev->cur_vs : dev->fallback_vs;
    D3D9Shader* ps = (dev->cur_ps && dev->cur_ps->is_pixel && dev->cur_ps->mtl_fn) ? dev->cur_ps : dev->fallback_ps;

    uint32_t alpha_en = dev->render_states[27] ? 1u : 0u;
    uint32_t src_b = dev->render_states[19] ? dev->render_states[19] : 2u;
    uint32_t dst_b = dev->render_states[20] ? dev->render_states[20] : 1u;
    uint32_t bop   = dev->render_states[171] ? dev->render_states[171] : 1u;
    uint32_t cwrite = dev->render_states[168] & 0xFu;
    uint32_t sep_a  = dev->render_states[206] ? 1u : 0u;
    uint32_t src_a  = sep_a ? (dev->render_states[207] ? dev->render_states[207] : 2u) : src_b;
    uint32_t dst_a  = sep_a ? (dev->render_states[208] ? dev->render_states[208] : 1u) : dst_b;
    uint32_t bop_a  = sep_a ? (dev->render_states[209] ? dev->render_states[209] : 1u) : bop;
    uint32_t blend_key = (alpha_en) | (src_b << 1) | (dst_b << 5) | (bop << 9) | (cwrite << 13);
    uint32_t alpha_blend_key = (src_a) | (dst_a << 5) | (bop_a << 10);

    PipelineKey key = {};
    key.vs_hash = vs->hash;
    key.ps_hash = ps->hash;
    key.vdecl_hash = dev->cur_vdecl ? dev->cur_vdecl->hash : 0;
    key.fvf = dev->cur_vdecl ? 0 : dev->cur_fvf;
    key.stride0 = override_stride ? override_stride : dev->streams[0].stride;
    for (int i = 0; i < 4; i++) {
        __unsafe_unretained id<MTLTexture> t = SURFACE_MTL_TEX(dev, dev->rt[i]);
        key.rt_fmt[i] = t ? (uint32_t)t.pixelFormat : 0;
    }
    __unsafe_unretained id<MTLTexture> dt = SURFACE_MTL_TEX(dev, dev->ds);
    key.ds_fmt = dt ? (uint32_t)dt.pixelFormat : 0;
    key.blend_key = blend_key;
    key.alpha_blend_key = alpha_blend_key;

    auto it = dev->pso_cache.find(key);
    if (__builtin_expect(it != dev->pso_cache.end(), 1)) {
        dev->cached_pso = it->second;
        dev->cached_pso_override_stride = override_stride;
        dev->pso_dirty = false;
        return;
    }

    MTLRenderPipelineDescriptor* pdesc = [[MTLRenderPipelineDescriptor alloc] init];
    pdesc.vertexFunction = vs->mtl_fn;
    pdesc.fragmentFunction = ps->mtl_fn;
    pdesc.vertexDescriptor = build_vertex_descriptor(dev, vs, override_stride);
    for (int i = 0; i < 4; i++) {
        if (key.rt_fmt[i]) {
            auto* ca = pdesc.colorAttachments[i];
            ca.pixelFormat = (MTLPixelFormat)key.rt_fmt[i];
            ca.blendingEnabled = alpha_en ? YES : NO;
            ca.sourceRGBBlendFactor = d3d9_blend_to_mtl(src_b);
            ca.destinationRGBBlendFactor = d3d9_blend_to_mtl(dst_b);
            ca.rgbBlendOperation = d3d9_blendop_to_mtl(bop);
            ca.sourceAlphaBlendFactor = d3d9_blend_to_mtl(src_a);
            ca.destinationAlphaBlendFactor = d3d9_blend_to_mtl(dst_a);
            ca.alphaBlendOperation = d3d9_blendop_to_mtl(bop_a);
            MTLColorWriteMask wm = MTLColorWriteMaskNone;
            if (cwrite & 1) wm |= MTLColorWriteMaskRed;
            if (cwrite & 2) wm |= MTLColorWriteMaskGreen;
            if (cwrite & 4) wm |= MTLColorWriteMaskBlue;
            if (cwrite & 8) wm |= MTLColorWriteMaskAlpha;
            ca.writeMask = wm;
        }
    }
    if (key.ds_fmt) {
        pdesc.depthAttachmentPixelFormat = (MTLPixelFormat)key.ds_fmt;
        if ((MTLPixelFormat)key.ds_fmt == MTLPixelFormatDepth32Float_Stencil8) {
            pdesc.stencilAttachmentPixelFormat = (MTLPixelFormat)key.ds_fmt;
        }
    }

    uint64_t pso_t0 = g_scit_prof_frames ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    NSError* err = nil;
    id<MTLRenderPipelineState> pso = nil;
    if (dev->bin_archive) {
        pdesc.binaryArchives = @[dev->bin_archive];
        NSError* miss_err = nil;
        pso = [dev->mtl_dev newRenderPipelineStateWithDescriptor:pdesc
                                                         options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                                      reflection:nil
                                                           error:&miss_err];
        if (pso) {
            dev->bin_archive_hits++;
        } else {
            pso = [dev->mtl_dev newRenderPipelineStateWithDescriptor:pdesc error:&err];
            if (pso) {
                NSError* aerr = nil;
                if ([dev->bin_archive addRenderPipelineFunctionsWithDescriptor:pdesc error:&aerr]) {
                    dev->bin_archive_dirty = true;
                    dev->bin_archive_last_dirty_frame = dev->frame_count;
                    dev->bin_archive_misses++;
                }
            }
        }
    } else {
        pso = [dev->mtl_dev newRenderPipelineStateWithDescriptor:pdesc error:&err];
    }
    if (pso_t0) {
        g_scit_prof_pso_ns.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - pso_t0, std::memory_order_relaxed);
    }
    if (!pso && err) {
        std::fprintf(stderr, "[d3d9_metal] PSO build error (vs=%016llx ps=%016llx): %s\n",
                     (unsigned long long)vs->hash, (unsigned long long)ps->hash,
                     [[err localizedDescription] UTF8String]);
    }
    dev->pso_cache[key] = pso;
    dev->cached_pso = pso;
    dev->cached_pso_override_stride = override_stride;
    dev->pso_dirty = false;
}

static void ensure_dss_cached(D3D9Device* dev) {
    uint32_t z_en  = dev->render_states[7] ? 1u : 0u;
    uint32_t z_wr  = dev->render_states[14] ? 1u : 0u;
    uint32_t z_fn  = dev->render_states[23] ? dev->render_states[23] : 4u; // LESSEQUAL
    uint32_t key = z_en | (z_wr << 1) | (z_fn << 2);
    auto it = dev->dss_cache.find(key);
    if (__builtin_expect(it != dev->dss_cache.end(), 1)) {
        dev->cached_dss = it->second;
        dev->dss_dirty = false;
        return;
    }

    MTLDepthStencilDescriptor* d = [[MTLDepthStencilDescriptor alloc] init];
    d.depthCompareFunction = z_en ? d3d9_cmp_to_mtl(z_fn) : MTLCompareFunctionAlways;
    d.depthWriteEnabled = (z_en && z_wr) ? YES : NO;
    id<MTLDepthStencilState> st = [dev->mtl_dev newDepthStencilStateWithDescriptor:d];
    dev->dss_cache[key] = st;
    dev->cached_dss = st;
    dev->dss_dirty = false;
}

static MTLSamplerAddressMode d3d9_addr_to_mtl(uint32_t a) {
    switch (a) {
        case 1: return MTLSamplerAddressModeRepeat;
        case 2: return MTLSamplerAddressModeMirrorRepeat;
        case 3: return MTLSamplerAddressModeClampToEdge;
        case 4: return MTLSamplerAddressModeClampToBorderColor;
        default: return MTLSamplerAddressModeRepeat;
    }
}

static void ensure_sampler_cached(D3D9Device* dev, int slot) {
    uint32_t au = dev->sampler_states[slot][1]; if (!au) au = 1;
    uint32_t av = dev->sampler_states[slot][2]; if (!av) av = 1;
    uint32_t aw = dev->sampler_states[slot][3]; if (!aw) aw = 1;
    uint32_t mag = dev->sampler_states[slot][5];
    uint32_t min = dev->sampler_states[slot][6];
    uint32_t mip = dev->sampler_states[slot][7];
    uint64_t key = au | (av << 4) | (aw << 8) | (mag << 12) | (min << 16) | (mip << 20);
    auto it = dev->samp_cache.find(key);
    if (__builtin_expect(it != dev->samp_cache.end(), 1)) {
        dev->cached_samp[slot] = it->second;
        dev->samp_dirty[slot] = false;
        return;
    }

    MTLSamplerDescriptor* sd = [[MTLSamplerDescriptor alloc] init];
    sd.sAddressMode = d3d9_addr_to_mtl(au);
    sd.tAddressMode = d3d9_addr_to_mtl(av);
    sd.rAddressMode = d3d9_addr_to_mtl(aw);
    sd.magFilter = (mag == 1) ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
    sd.minFilter = (min == 1) ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
    sd.mipFilter = (mip == 0) ? MTLSamplerMipFilterNotMipmapped : (mip == 1) ? MTLSamplerMipFilterNearest : MTLSamplerMipFilterLinear;
    sd.maxAnisotropy = (min == 3 || mag == 3) ? 4 : 1;
    id<MTLSamplerState> st = [dev->mtl_dev newSamplerStateWithDescriptor:sd];
    dev->samp_cache[key] = st;
    dev->cached_samp[slot] = st;
    dev->samp_dirty[slot] = false;
}

static bool dev_bind_common_draw_state(D3D9Device* dev, uint32_t override_stride) {
    dev_ensure_encoder(dev);
    __unsafe_unretained id<MTLRenderCommandEncoder> enc = dev->encoder;
    if (!enc) return false;

    if (__builtin_expect(dev->pso_dirty || override_stride != dev->cached_pso_override_stride || dev->cached_pso == nil, 0)) {
        ensure_pso_cached(dev, override_stride);
    }
    __unsafe_unretained id<MTLRenderPipelineState> pso = dev->cached_pso;
    if (!pso) return false;
    if (pso != dev->enc_pso) {
        [enc setRenderPipelineState:pso];
        dev->enc_pso = pso;
    }
    if (dev->ds) {
        if (__builtin_expect(dev->dss_dirty || dev->cached_dss == nil, 0)) {
            ensure_dss_cached(dev);
        }
        __unsafe_unretained id<MTLDepthStencilState> dss = dev->cached_dss;
        if (dss != dev->enc_dss) {
            [enc setDepthStencilState:dss];
            dev->enc_dss = dss;
        }
    }

    MTLViewport vp = { dev->vp_x, dev->vp_y, std::max(1.0f, dev->vp_w), std::max(1.0f, dev->vp_h), dev->vp_minz, dev->vp_maxz };
    if (!dev->enc_vp_valid ||
        vp.originX != dev->enc_vp.originX || vp.originY != dev->enc_vp.originY ||
        vp.width   != dev->enc_vp.width   || vp.height  != dev->enc_vp.height  ||
        vp.znear   != dev->enc_vp.znear   || vp.zfar    != dev->enc_vp.zfar) {
        [enc setViewport:vp];
        dev->enc_vp = vp;
        dev->enc_vp_valid = true;
    }

    __unsafe_unretained id<MTLTexture> rt0 = SURFACE_MTL_TEX(dev, dev->rt[0]);
    NSUInteger rw = rt0 ? rt0.width : dev->bb_width;
    NSUInteger rh = rt0 ? rt0.height : dev->bb_height;
    MTLScissorRect sr = { 0, 0, rw, rh };
    bool have_sr = (rw > 0 && rh > 0);
    if (dev->render_states[174]) { // D3DRS_SCISSORTESTENABLE
        NSUInteger x0 = (NSUInteger)std::clamp<int32_t>(dev->sc_l, 0, (int32_t)rw);
        NSUInteger y0 = (NSUInteger)std::clamp<int32_t>(dev->sc_t, 0, (int32_t)rh);
        NSUInteger x1 = (NSUInteger)std::clamp<int32_t>(dev->sc_r, (int32_t)x0, (int32_t)rw);
        NSUInteger y1 = (NSUInteger)std::clamp<int32_t>(dev->sc_b, (int32_t)y0, (int32_t)rh);
        if (x1 > x0 && y1 > y0) {
            sr = { x0, y0, x1 - x0, y1 - y0 };
            have_sr = true;
        } else {
            have_sr = false;
        }
    }
    if (have_sr && (!dev->enc_sc_valid ||
                    sr.x != dev->enc_sc.x || sr.y != dev->enc_sc.y ||
                    sr.width != dev->enc_sc.width || sr.height != dev->enc_sc.height)) {
        [enc setScissorRect:sr];
        dev->enc_sc = sr;
        dev->enc_sc_valid = true;
    }

    uint32_t cull = dev->render_states[22]; // D3DRS_CULLMODE: 1=NONE, 2=CW, 3=CCW
    if (cull != dev->enc_cull) {
        [enc setCullMode:(cull == 2) ? MTLCullModeFront : (cull == 3) ? MTLCullModeBack : MTLCullModeNone];
        dev->enc_cull = cull;
    }

    D3D9Shader* vs = (dev->cur_vs && !dev->cur_vs->is_pixel && dev->cur_vs->mtl_fn) ? dev->cur_vs : dev->fallback_vs;
    D3D9Shader* ps = (dev->cur_ps && dev->cur_ps->is_pixel && dev->cur_ps->mtl_fn) ? dev->cur_ps : dev->fallback_ps;

    // If using fallback VS, populate c[252] for XYZRHW quads
    if (vs == dev->fallback_vs) {
        float inv_w = 1.0f / std::max(1.0f, dev->vp_w);
        float inv_h = 1.0f / std::max(1.0f, dev->vp_h);
        float is_rhw = ((dev->cur_fvf & 0x0E) == 0x04) ? 1.0f : 0.0f;
        if (dev->vs_const_f[252 * 4 + 0] != inv_w || dev->vs_const_f[252 * 4 + 1] != inv_h || dev->vs_const_f[252 * 4 + 2] != is_rhw) {
            dev->vs_const_f[252 * 4 + 0] = inv_w;
            dev->vs_const_f[252 * 4 + 1] = inv_h;
            dev->vs_const_f[252 * 4 + 2] = is_rhw;
            dev->enc_vs_f_dirty = true;
        }
    }

    // Bind only the exact range of shader float constants referenced by the active shader
    uint32_t want_vs_cnt = vs->compiled.max_const_f;
    if (dev->enc_vs_f_dirty || want_vs_cnt > dev->enc_vs_f_bound_cnt) {
        [enc setVertexBytes:dev->vs_const_f length:(size_t)want_vs_cnt * 16u atIndex:0];
        dev->enc_vs_f_dirty = false;
        dev->enc_vs_f_bound_cnt = want_vs_cnt;
    }
    if (dev->enc_vs_i_dirty) {
        [enc setVertexBytes:dev->vs_const_i length:sizeof(dev->vs_const_i) atIndex:1];
        dev->enc_vs_i_dirty = false;
    }
    if (dev->enc_vs_b_dirty) {
        [enc setVertexBytes:dev->vs_const_b length:sizeof(dev->vs_const_b) atIndex:2];
        dev->enc_vs_b_dirty = false;
    }

    uint32_t want_ps_cnt = ps->compiled.max_const_f;
    if (dev->enc_ps_f_dirty || want_ps_cnt > dev->enc_ps_f_bound_cnt) {
        [enc setFragmentBytes:dev->ps_const_f length:(size_t)want_ps_cnt * 16u atIndex:0];
        dev->enc_ps_f_dirty = false;
        dev->enc_ps_f_bound_cnt = want_ps_cnt;
    }
    if (dev->enc_ps_i_dirty) {
        [enc setFragmentBytes:dev->ps_const_i length:sizeof(dev->ps_const_i) atIndex:1];
        dev->enc_ps_i_dirty = false;
    }
    if (dev->enc_ps_b_dirty) {
        [enc setFragmentBytes:dev->ps_const_b length:sizeof(dev->ps_const_b) atIndex:2];
        dev->enc_ps_b_dirty = false;
    }
    if (dev->enc_alpha_dirty) {
        float alpha_test[4] = {
            dev->render_states[15] ? 1.0f : 0.0f,
            (float)(dev->render_states[24] & 0xFFu) / 255.0f,
            (float)(dev->render_states[25] ? dev->render_states[25] : 8u),
            0.0f
        };
        [enc setFragmentBytes:alpha_test length:sizeof(alpha_test) atIndex:3];
        dev->enc_alpha_dirty = false;
    }

    // Bind fragment textures & samplers only when changed
    uint32_t smask = ps->compiled.sampler_mask;
    for (int s = 0; smask; s++, smask >>= 1) {
        if (!(smask & 1u)) continue;
        D3D9SamplerKind want = ps->compiled.sampler_kinds[s];
        __unsafe_unretained id<MTLTexture> t = nil;
        if (dev->textures[s] && dev->textures[s]->mtl_tex) {
            MTLTextureType tt = dev->textures[s]->mtl_tex.textureType;
            bool ok = (want == SAMP_CUBE && tt == MTLTextureTypeCube) ||
                      (want == SAMP_VOLUME && tt == MTLTextureType3D) ||
                      (want != SAMP_CUBE && want != SAMP_VOLUME && tt == MTLTextureType2D);
            if (ok) t = dev->textures[s]->mtl_tex;
        }
        if (!t) t = (want == SAMP_CUBE) ? dev->dummy_tex_cube : (want == SAMP_VOLUME) ? dev->dummy_tex_3d : dev->dummy_tex_2d;
        if (t != dev->enc_tex[s]) {
            [enc setFragmentTexture:t atIndex:s];
            dev->enc_tex[s] = t;
        }
        if (__builtin_expect(dev->samp_dirty[s] || dev->cached_samp[s] == nil, 0)) {
            ensure_sampler_cached(dev, s);
        }
        __unsafe_unretained id<MTLSamplerState> samp = dev->cached_samp[s];
        if (samp != dev->enc_samp[s]) {
            [enc setFragmentSamplerState:samp atIndex:s];
            dev->enc_samp[s] = samp;
        }
    }
    return true;
}

static MTLPrimitiveType d3d9_prim_to_mtl(uint32_t pt, uint32_t prim_cnt, uint32_t& out_vtx_cnt) {
    switch (pt) {
        case 1: out_vtx_cnt = prim_cnt; return MTLPrimitiveTypePoint;
        case 2: out_vtx_cnt = prim_cnt * 2; return MTLPrimitiveTypeLine;
        case 3: out_vtx_cnt = prim_cnt + 1; return MTLPrimitiveTypeLineStrip;
        case 4: out_vtx_cnt = prim_cnt * 3; return MTLPrimitiveTypeTriangle;
        case 5: out_vtx_cnt = prim_cnt + 2; return MTLPrimitiveTypeTriangleStrip;
        case 6: out_vtx_cnt = prim_cnt + 2; return MTLPrimitiveTypeTriangleStrip; // fan approximated
        default: out_vtx_cnt = prim_cnt * 3; return MTLPrimitiveTypeTriangle;
    }
}

// --- Generic COM helpers ---
static void com_qi(CpuCtx* ctx)      { uint32_t pp = stack_arg(ctx, 2); if (pp) MEM32(pp) = stack_arg(ctx, 0); ret_stdcall(ctx, 3, 0); }
static void com_addref(CpuCtx* ctx)  { ret_stdcall(ctx, 1, 2); }
static void com_release(CpuCtx* ctx) { ret_stdcall(ctx, 1, 1); }
static void com_ok1(CpuCtx* ctx)     { ret_stdcall(ctx, 1, 0); }
static void com_ok2(CpuCtx* ctx)     { ret_stdcall(ctx, 2, 0); }
static void com_ok3(CpuCtx* ctx)     { ret_stdcall(ctx, 3, 0); }
static void com_ok4(CpuCtx* ctx)     { ret_stdcall(ctx, 4, 0); }
static void com_ok5(CpuCtx* ctx)     { ret_stdcall(ctx, 5, 0); }
static void com_ok6(CpuCtx* ctx)     { ret_stdcall(ctx, 6, 0); }
static void com_ok7(CpuCtx* ctx)     { ret_stdcall(ctx, 7, 0); }

// --- VertexBuffer / IndexBuffer methods ---
static void buf_Lock(CpuCtx* ctx) {
    D3D9Buffer* b = (D3D9Buffer*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t off   = stack_arg(ctx, 1);
    uint32_t sz    = stack_arg(ctx, 2);
    uint32_t pp    = stack_arg(ctx, 3);
    uint32_t flags = stack_arg(ctx, 4);
    if (b) {
        b->lock_off   = off;
        b->lock_size  = sz;
        b->lock_flags = flags;
        if (pp) MEM32(pp) = b->guest_va + off;
    }
    ret_stdcall(ctx, 5, 0);
}
static void buf_Unlock(CpuCtx* ctx) {
    D3D9Buffer* b = (D3D9Buffer*)com_get_host_ptr(stack_arg(ctx, 0));
    if (b && b->mtl_buf && b->guest_va && !(b->lock_flags & 0x10u /*D3DLOCK_READONLY*/)) {
        uint32_t off = std::min(b->lock_off, b->size);
        uint32_t len = (b->lock_size == 0) ? (b->size - off) : std::min(b->lock_size, b->size - off);
        if (b->bound_in_cmd && !(b->lock_flags & 0x1000u /*D3DLOCK_NOOVERWRITE*/) && b->dev && b->dev->mtl_dev) {
            // Buffer was already referenced by an in-flight draw in this command buffer; allocate fresh storage so prior draws keep their vertices/indices!
            b->mtl_buf = [b->dev->mtl_dev newBufferWithBytes:MEM_PTR(b->guest_va) length:b->size options:MTLResourceStorageModeShared];
            b->bound_in_cmd = false;
        } else if (len > 0) {
            std::memcpy((uint8_t*)[b->mtl_buf contents] + off, MEM_PTR(b->guest_va + off), len);
        }
    }
    ret_stdcall(ctx, 1, 0);
}
static void buf_GetDesc(CpuCtx* ctx) {
    D3D9Buffer* b = (D3D9Buffer*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t d = stack_arg(ctx, 1);
    if (b && d) {
        MEM32(d + 0) = b->format;
        MEM32(d + 4) = b->is_index ? 7u : 6u;
        MEM32(d + 8) = b->usage;
        MEM32(d + 12) = 0;
        MEM32(d + 16) = b->size;
        if (!b->is_index) MEM32(d + 20) = b->fvf;
    }
    ret_stdcall(ctx, 2, 0);
}

static uint32_t ensure_vb_vtable() {
    if (!g_vt_vb) {
        g_vt_vb = build_com_vtable("IDirect3DVertexBuffer9", {
            {"QI", com_qi}, {"AddRef", com_addref}, {"Release", com_release},
            {"GetDevice", com_ok2}, {"SetPrivateData", com_ok5}, {"GetPrivateData", com_ok4},
            {"FreePrivateData", com_ok2}, {"SetPriority", com_ok2}, {"GetPriority", com_ok1},
            {"PreLoad", com_ok1}, {"GetType", com_ok1},
            {"Lock", buf_Lock}, {"Unlock", buf_Unlock}, {"GetDesc", buf_GetDesc},
        });
    }
    return g_vt_vb;
}
static uint32_t ensure_ib_vtable() {
    if (!g_vt_ib) {
        g_vt_ib = build_com_vtable("IDirect3DIndexBuffer9", {
            {"QI", com_qi}, {"AddRef", com_addref}, {"Release", com_release},
            {"GetDevice", com_ok2}, {"SetPrivateData", com_ok5}, {"GetPrivateData", com_ok4},
            {"FreePrivateData", com_ok2}, {"SetPriority", com_ok2}, {"GetPriority", com_ok1},
            {"PreLoad", com_ok1}, {"GetType", com_ok1},
            {"Lock", buf_Lock}, {"Unlock", buf_Unlock}, {"GetDesc", buf_GetDesc},
        });
    }
    return g_vt_ib;
}

// --- Surface methods ---
static void surf_GetDesc(CpuCtx* ctx) {
    D3D9Surface* s = (D3D9Surface*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t d = stack_arg(ctx, 1);
    if (s && d) {
        MEM32(d + 0) = s->format;
        MEM32(d + 4) = 1u; // D3DRTYPE_SURFACE
        MEM32(d + 8) = 0;
        MEM32(d + 12) = 0;
        MEM32(d + 16) = 0;
        MEM32(d + 20) = 0;
        MEM32(d + 24) = s->width;
        MEM32(d + 28) = s->height;
    }
    ret_stdcall(ctx, 2, 0);
}
static void surf_LockRect(CpuCtx* ctx) {
    D3D9Surface* s = (D3D9Surface*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t lr = stack_arg(ctx, 1);
    if (s && lr) {
        if (!s->guest_staging_va) {
            s->staging_pitch = d3d9_calc_pitch(s->format, s->width);
            s->staging_size  = d3d9_calc_surface_bytes(s->format, s->width, s->height);
            s->guest_staging_va = guest_alloc(std::max(64u, s->staging_size), 16);
        }
        MEM32(lr + 0) = s->staging_pitch;
        MEM32(lr + 4) = s->guest_staging_va;
    }
    ret_stdcall(ctx, 4, 0);
}
static void surf_UnlockRect(CpuCtx* ctx) {
    D3D9Surface* s = (D3D9Surface*)com_get_host_ptr(stack_arg(ctx, 0));
    if (s && s->guest_staging_va) {
        d3d9_upload_surface_data(s, MEM_PTR(s->guest_staging_va), s->staging_pitch);
    }
    ret_stdcall(ctx, 1, 0);
}

static uint32_t ensure_surf_vtable() {
    if (!g_vt_surf) {
        g_vt_surf = build_com_vtable("IDirect3DSurface9", {
            {"QI", com_qi}, {"AddRef", com_addref}, {"Release", com_release},
            {"GetDevice", com_ok2}, {"SetPrivateData", com_ok5}, {"GetPrivateData", com_ok4},
            {"FreePrivateData", com_ok2}, {"SetPriority", com_ok2}, {"GetPriority", com_ok1},
            {"PreLoad", com_ok1}, {"GetType", com_ok1},
            {"GetContainer", com_ok3}, {"GetDesc", surf_GetDesc},
            {"LockRect", surf_LockRect}, {"UnlockRect", surf_UnlockRect},
            {"GetDC", com_ok2}, {"ReleaseDC", com_ok2},
        });
    }
    return g_vt_surf;
}

// --- Texture methods (2D, Cube, Volume) ---
static void tex_GetLevelCount(CpuCtx* ctx) {
    D3D9Texture* t = (D3D9Texture*)com_get_host_ptr(stack_arg(ctx, 0));
    ret_stdcall(ctx, 1, t ? t->levels : 1u);
}
static void tex2d_GetLevelDesc(CpuCtx* ctx) {
    D3D9Texture* t = (D3D9Texture*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t lv = stack_arg(ctx, 1), d = stack_arg(ctx, 2);
    if (t && d && lv < t->surfaces.size()) {
        D3D9Surface* s = t->surfaces[lv];
        MEM32(d+0)=s->format; MEM32(d+4)=1; MEM32(d+8)=t->usage; MEM32(d+12)=0;
        MEM32(d+16)=0; MEM32(d+20)=0; MEM32(d+24)=s->width; MEM32(d+28)=s->height;
    }
    ret_stdcall(ctx, 3, 0);
}
static void tex2d_GetSurfaceLevel(CpuCtx* ctx) {
    D3D9Texture* t = (D3D9Texture*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t lv = stack_arg(ctx, 1), pp = stack_arg(ctx, 2);
    if (t && pp && lv < t->surfaces.size()) MEM32(pp) = t->surfaces[lv]->com_va;
    ret_stdcall(ctx, 3, 0);
}
static void tex2d_LockRect(CpuCtx* ctx) {
    D3D9Texture* t = (D3D9Texture*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t lv = stack_arg(ctx, 1), lr = stack_arg(ctx, 2);
    if (t && lr && lv < t->surfaces.size()) {
        D3D9Surface* s = t->surfaces[lv];
        if (!s->guest_staging_va) {
            s->staging_pitch = d3d9_calc_pitch(s->format, s->width);
            s->staging_size  = d3d9_calc_surface_bytes(s->format, s->width, s->height);
            s->guest_staging_va = guest_alloc(std::max(64u, s->staging_size), 16);
        }
        MEM32(lr + 0) = s->staging_pitch;
        MEM32(lr + 4) = s->guest_staging_va;
    }
    ret_stdcall(ctx, 5, 0);
}
static void tex2d_UnlockRect(CpuCtx* ctx) {
    D3D9Texture* t = (D3D9Texture*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t lv = stack_arg(ctx, 1);
    if (t && lv < t->surfaces.size() && t->surfaces[lv]->guest_staging_va) {
        d3d9_upload_surface_data(t->surfaces[lv], MEM_PTR(t->surfaces[lv]->guest_staging_va), t->surfaces[lv]->staging_pitch);
    }
    ret_stdcall(ctx, 2, 0);
}

static void texcube_GetCubeMapSurface(CpuCtx* ctx) {
    D3D9Texture* t = (D3D9Texture*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t face = stack_arg(ctx, 1), lv = stack_arg(ctx, 2), pp = stack_arg(ctx, 3);
    size_t idx = face * t->levels + lv;
    if (t && pp && idx < t->surfaces.size()) MEM32(pp) = t->surfaces[idx]->com_va;
    ret_stdcall(ctx, 4, 0);
}
static void texcube_LockRect(CpuCtx* ctx) {
    D3D9Texture* t = (D3D9Texture*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t face = stack_arg(ctx, 1), lv = stack_arg(ctx, 2), lr = stack_arg(ctx, 3);
    size_t idx = face * t->levels + lv;
    if (t && lr && idx < t->surfaces.size()) {
        D3D9Surface* s = t->surfaces[idx];
        if (!s->guest_staging_va) {
            s->staging_pitch = d3d9_calc_pitch(s->format, s->width);
            s->staging_size  = d3d9_calc_surface_bytes(s->format, s->width, s->height);
            s->guest_staging_va = guest_alloc(std::max(64u, s->staging_size), 16);
        }
        MEM32(lr + 0) = s->staging_pitch;
        MEM32(lr + 4) = s->guest_staging_va;
    }
    ret_stdcall(ctx, 6, 0);
}
static void texcube_UnlockRect(CpuCtx* ctx) {
    D3D9Texture* t = (D3D9Texture*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t face = stack_arg(ctx, 1), lv = stack_arg(ctx, 2);
    size_t idx = face * t->levels + lv;
    if (t && idx < t->surfaces.size() && t->surfaces[idx]->guest_staging_va) {
        d3d9_upload_surface_data(t->surfaces[idx], MEM_PTR(t->surfaces[idx]->guest_staging_va), t->surfaces[idx]->staging_pitch);
    }
    ret_stdcall(ctx, 3, 0);
}

static void texvol_LockBox(CpuCtx* ctx) {
    D3D9Texture* t = (D3D9Texture*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t lv = stack_arg(ctx, 1), lb = stack_arg(ctx, 2);
    if (t && lb && lv < t->levels) {
        if (!t->vol_staging_va[lv]) {
            uint32_t w = std::max(1u, t->width >> lv), h = std::max(1u, t->height >> lv), d = std::max(1u, t->depth >> lv);
            t->vol_staging_pitch[lv] = d3d9_calc_pitch(t->format, w);
            t->vol_staging_slice[lv] = d3d9_calc_surface_bytes(t->format, w, h);
            t->vol_staging_va[lv] = guest_alloc(std::max(64u, t->vol_staging_slice[lv] * d), 16);
        }
        MEM32(lb + 0) = t->vol_staging_pitch[lv];
        MEM32(lb + 4) = t->vol_staging_slice[lv];
        MEM32(lb + 8) = t->vol_staging_va[lv];
    }
    ret_stdcall(ctx, 5, 0);
}
static void texvol_UnlockBox(CpuCtx* ctx) {
    D3D9Texture* t = (D3D9Texture*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t lv = stack_arg(ctx, 1);
    if (t && lv < t->levels && t->vol_staging_va[lv]) {
        d3d9_upload_volume_level(t, lv, MEM_PTR(t->vol_staging_va[lv]), t->vol_staging_pitch[lv], t->vol_staging_slice[lv]);
    }
    ret_stdcall(ctx, 2, 0);
}

static uint32_t ensure_tex2d_vtable() {
    if (!g_vt_tex2d) {
        g_vt_tex2d = build_com_vtable("IDirect3DTexture9", {
            {"QI", com_qi}, {"AddRef", com_addref}, {"Release", com_release},
            {"GetDevice", com_ok2}, {"SetPrivateData", com_ok5}, {"GetPrivateData", com_ok4},
            {"FreePrivateData", com_ok2}, {"SetPriority", com_ok2}, {"GetPriority", com_ok1},
            {"PreLoad", com_ok1}, {"GetType", com_ok1},
            {"SetLOD", com_ok2}, {"GetLOD", com_ok1}, {"GetLevelCount", tex_GetLevelCount},
            {"SetAutoGenFilterType", com_ok2}, {"GetAutoGenFilterType", com_ok1}, {"GenerateMipSubLevels", com_ok1},
            {"GetLevelDesc", tex2d_GetLevelDesc}, {"GetSurfaceLevel", tex2d_GetSurfaceLevel},
            {"LockRect", tex2d_LockRect}, {"UnlockRect", tex2d_UnlockRect}, {"AddDirtyRect", com_ok2},
        });
    }
    return g_vt_tex2d;
}
static uint32_t ensure_texcube_vtable() {
    if (!g_vt_texcube) {
        g_vt_texcube = build_com_vtable("IDirect3DCubeTexture9", {
            {"QI", com_qi}, {"AddRef", com_addref}, {"Release", com_release},
            {"GetDevice", com_ok2}, {"SetPrivateData", com_ok5}, {"GetPrivateData", com_ok4},
            {"FreePrivateData", com_ok2}, {"SetPriority", com_ok2}, {"GetPriority", com_ok1},
            {"PreLoad", com_ok1}, {"GetType", com_ok1},
            {"SetLOD", com_ok2}, {"GetLOD", com_ok1}, {"GetLevelCount", tex_GetLevelCount},
            {"SetAutoGenFilterType", com_ok2}, {"GetAutoGenFilterType", com_ok1}, {"GenerateMipSubLevels", com_ok1},
            {"GetLevelDesc", tex2d_GetLevelDesc}, {"GetCubeMapSurface", texcube_GetCubeMapSurface},
            {"LockRect", texcube_LockRect}, {"UnlockRect", texcube_UnlockRect}, {"AddDirtyRect", com_ok3},
        });
    }
    return g_vt_texcube;
}
static uint32_t ensure_texvol_vtable() {
    if (!g_vt_texvol) {
        g_vt_texvol = build_com_vtable("IDirect3DVolumeTexture9", {
            {"QI", com_qi}, {"AddRef", com_addref}, {"Release", com_release},
            {"GetDevice", com_ok2}, {"SetPrivateData", com_ok5}, {"GetPrivateData", com_ok4},
            {"FreePrivateData", com_ok2}, {"SetPriority", com_ok2}, {"GetPriority", com_ok1},
            {"PreLoad", com_ok1}, {"GetType", com_ok1},
            {"SetLOD", com_ok2}, {"GetLOD", com_ok1}, {"GetLevelCount", tex_GetLevelCount},
            {"SetAutoGenFilterType", com_ok2}, {"GetAutoGenFilterType", com_ok1}, {"GenerateMipSubLevels", com_ok1},
            {"GetLevelDesc", tex2d_GetLevelDesc}, {"GetVolumeLevel", com_ok3},
            {"LockBox", texvol_LockBox}, {"UnlockBox", texvol_UnlockBox}, {"AddDirtyBox", com_ok2},
        });
    }
    return g_vt_texvol;
}

// --- IDirect3DDevice9 Methods ---
static void fill_caps9(uint32_t caps_va) {
    std::memset(MEM_PTR(caps_va), 0, 304);
    MEM32(caps_va + 0)   = 1;           // DeviceType = D3DDEVTYPE_HAL
    MEM32(caps_va + 4)   = 0;           // AdapterOrdinal
    MEM32(caps_va + 8)   = 0x00020000u; // Caps
    MEM32(caps_va + 12)  = 0x60020000u; // Caps2
    MEM32(caps_va + 20)  = 0x8000000Fu; // PresentationIntervals (IMMEDIATE | ONE)
    MEM32(caps_va + 28)  = 0x001BBEF0u; // DevCaps (HWTRANSFORMANDLIGHT | PUREDEVICE | DRAWPRIMITIVES2EX)
    MEM32(caps_va + 32)  = 0x0003FFFFu; // PrimitiveMiscCaps
    MEM32(caps_va + 36)  = 0x07732191u; // RasterCaps
    MEM32(caps_va + 40)  = 0x000000FFu; // ZCmpCaps
    MEM32(caps_va + 44)  = 0x00003FFFu; // SrcBlendCaps
    MEM32(caps_va + 48)  = 0x00003FFFu; // DestBlendCaps
    MEM32(caps_va + 52)  = 0x000000FFu; // AlphaCmpCaps
    MEM32(caps_va + 60)  = 0x0001EC7Fu; // TextureCaps (CUBEMAP | VOLUMEMAP | MIPMAP | NONPOW2)
    MEM32(caps_va + 64)  = 0x07030700u; // TextureFilterCaps
    MEM32(caps_va + 68)  = 0x07030700u; // CubeTextureFilterCaps
    MEM32(caps_va + 72)  = 0x07030700u; // VolumeTextureFilterCaps
    MEM32(caps_va + 76)  = 0x0000003Fu; // TextureAddressCaps
    MEM32(caps_va + 80)  = 0x0000003Fu; // VolumeTextureAddressCaps
    MEM32(caps_va + 88)  = 8192;        // MaxTextureWidth
    MEM32(caps_va + 92)  = 8192;        // MaxTextureHeight
    MEM32(caps_va + 96)  = 2048;        // MaxVolumeExtent
    MEM32(caps_va + 104) = 8192;        // MaxTextureAspectRatio
    MEM32(caps_va + 108) = 16;          // MaxAnisotropy
    MEM32(caps_va + 148) = 8;           // MaxTextureBlendStages
    MEM32(caps_va + 152) = 8;           // MaxSimultaneousTextures
    MEM32(caps_va + 156) = 0x0000013Bu; // VertexProcessingCaps
    MEM32(caps_va + 160) = 8;           // MaxActiveLights
    MEM32(caps_va + 164) = 6;           // MaxUserClipPlanes
    MEM32(caps_va + 168) = 4;           // MaxVertexBlendMatrices
    MEM32(caps_va + 172) = 256;         // MaxVertexBlendMatrixIndex
    MEM32(caps_va + 180) = 0x00FFFFFFu; // MaxPrimitiveCount
    MEM32(caps_va + 184) = 0x00FFFFFFu; // MaxVertexIndex
    MEM32(caps_va + 188) = 8;           // MaxStreams
    MEM32(caps_va + 192) = 512;         // MaxStreamStride
    MEM32(caps_va + 196) = 0xFFFE0300u; // VertexShaderVersion = vs_3_0!
    MEM32(caps_va + 200) = 256;         // MaxVertexShaderConst
    MEM32(caps_va + 204) = 0xFFFF0300u; // PixelShaderVersion = ps_3_0!
    MEMF32(caps_va + 208) = 65535.0f;   // PixelShader1xMaxValue
    MEM32(caps_va + 212) = 0x00000051u; // DevCaps2
    MEM32(caps_va + 228) = 4;           // NumSimultaneousRTs
    MEM32(caps_va + 236) = 0x0000001Fu; // VS20Caps
    MEM32(caps_va + 240) = 24;          // VS20 DynamicFlowControlDepth
    MEM32(caps_va + 244) = 32;          // VS20 NumTemps
    MEM32(caps_va + 252) = 0x0000001Fu; // PS20Caps
    MEM32(caps_va + 256) = 24;          // PS20 DynamicFlowControlDepth
    MEM32(caps_va + 260) = 32;          // PS20 NumTemps
    MEM32(caps_va + 268) = 512;         // PS20 NumInstructionSlots
    MEM32(caps_va + 292) = 512;         // MaxVShaderInstructionsExecuted
    MEM32(caps_va + 296) = 512;         // MaxPShaderInstructionsExecuted
    MEM32(caps_va + 300) = 512;         // MaxVertexShader30InstructionSlots
    // Note: D3DCAPS9 is 304 bytes (MaxPixelShader30InstructionSlots at +300? Actually let's check sizeof(D3DCAPS9)=304)
}

static void dev_GetAvailableTextureMem(CpuCtx* ctx) { ret_stdcall(ctx, 1, 512u << 20); }
static void dev_GetDirect3D(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t pp = stack_arg(ctx, 1);
    if (dev && pp) MEM32(pp) = dev->d3d9_com_va;
    ret_stdcall(ctx, 2, 0);
}
static void dev_GetDeviceCaps(CpuCtx* ctx) { fill_caps9(stack_arg(ctx, 1)); ret_stdcall(ctx, 2, 0); }
static void dev_GetDisplayMode(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t m = stack_arg(ctx, 2);
    uint32_t hz = d3d9_get_config_refresh_hz();
    if (m) { MEM32(m)=dev->bb_width; MEM32(m+4)=dev->bb_height; MEM32(m+8)=hz; MEM32(m+12)=D3DFMT_X8R8G8B8; }
    ret_stdcall(ctx, 3, 0);
}
static void dev_GetNumberOfSwapChains(CpuCtx* ctx) { ret_stdcall(ctx, 1, 1); }

static void dev_Reset(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t pp = stack_arg(ctx, 1);
    dev_end_encoder(dev);
    if (pp) {
        uint32_t w = MEM32(pp + 0), h = MEM32(pp + 4);
        uint32_t windowed = MEM32(pp + 32);
        uint32_t present_interval = MEM32(pp + 52);
        if (w >= 320 && w <= 7680 && h >= 240 && h <= 4320) {
            bool size_changed = (w != dev->bb_width || h != dev->bb_height);
            dev->bb_width = w; dev->bb_height = h;
            d3d9_update_ui_metrics(w, h);
            dev->backbuffer->width = w; dev->backbuffer->height = h;
            dev->vp_w = (float)w; dev->vp_h = (float)h;
            win32_ensure_window((int)w, (int)h, nullptr, (windowed == 0u) ? 1 : 0);
            (void)size_changed;
            if (dev->default_ds && (dev->default_ds->width != w || dev->default_ds->height != h)) {
                MTLTextureDescriptor* dsd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:w height:h mipmapped:NO];
                dsd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                dsd.storageMode = MTLStorageModePrivate;
                dev->default_ds->mtl_tex = [dev->mtl_dev newTextureWithDescriptor:dsd];
                dev->default_ds->width = w;
                dev->default_ds->height = h;
            }
            bool want_vsync = d3d9_want_vsync(present_interval);
            if (dev->metal_layer) {
                dev_set_layer_drawable_size(dev, w, h);
#if !(defined(TARGET_OS_IOS) && TARGET_OS_IOS)
                dev->metal_layer.displaySyncEnabled = want_vsync ? YES : NO;
#endif
            }
            std::printf("[d3d9_metal] Device Reset (%ux%u, fullscreen=%s, vsync=%s)\n",
                        w, h, (windowed == 0u) ? "on" : "off", want_vsync ? "on" : "off");
        }
    }
    ret_stdcall(ctx, 2, 0);
}

static void save_mtl_texture_png(id<MTLDevice> mdev, id<MTLCommandQueue> q, id<MTLTexture> tex, const char* path) {
    if (!tex) return;
    NSUInteger w = tex.width, h = tex.height;
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:tex.pixelFormat width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> cpu_tex = [mdev newTextureWithDescriptor:d];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
               sourceSize:MTLSizeMake(w, h, 1) toTexture:cpu_tex destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    std::vector<uint8_t> px(w * h * 4);
    [cpu_tex getBytes:px.data() bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    for (size_t i = 0; i < w * h; i++) px[i * 4 + 3] = 255;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef dp = CGDataProviderCreateWithData(nullptr, px.data(), px.size(), nullptr);
    CGImageRef img = CGImageCreate(w, h, 8, 32, w * 4, cs,
                                   kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst,
                                   dp, nullptr, false, kCGRenderingIntentDefault);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(nullptr, (const UInt8*)path, (CFIndex)std::strlen(path), false);
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, nullptr);
    if (dst && img) { CGImageDestinationAddImage(dst, img, nullptr); CGImageDestinationFinalize(dst); }
    if (dst) CFRelease(dst);
    if (url) CFRelease(url);
    if (img) CGImageRelease(img);
    if (dp) CGDataProviderRelease(dp);
    CGColorSpaceRelease(cs);
    std::printf("[d3d9_metal] Captured %s (%lux%lu)\n", path, (unsigned long)w, (unsigned long)h);
}

static void dev_Present(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    @autoreleasepool {
        dev_end_encoder(dev);
        id<MTLTexture> cap_tex = nil;
        static const char* cap_dir = std::getenv("SCIT_CAPTURE_DIR");
        uint64_t next_frame = dev->frame_count + 1;
        bool want_cap = (cap_dir && (next_frame == 10 || next_frame == 150));
        if (dev->cmd_buf) {
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
            if (ios_is_backgrounded()) {
                // Never submit GPU work while iOS app is backgrounded
                dev->cmd_buf = nil;
                dev->drawable = nil;
                if (dev->frame_sem_acquired && dev->inflight_sem) {
                    dispatch_semaphore_signal(dev->inflight_sem);
                    dev->frame_sem_acquired = false;
                }
            } else {
                if (dev->frame_sem_acquired && dev->inflight_sem) {
                    dispatch_semaphore_t sem = dev->inflight_sem;
                    D3D9Device* dev_ptr = dev;
                    [dev->cmd_buf addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                        double gt = cb.GPUEndTime - cb.GPUStartTime;
                        if (gt > 0.0 && gt < 1.0) {
                            dev_ptr->prof_gpu_us.fetch_add((uint64_t)(gt * 1e6), std::memory_order_relaxed);
                            dev_ptr->prof_gpu_cnt.fetch_add(1u, std::memory_order_relaxed);
                        }
                        dispatch_semaphore_signal(sem);
                    }];
                    dev->frame_sem_acquired = false;
                }
                if (dev->drawable) {
                    if (want_cap) cap_tex = dev->drawable.texture;
                    [dev->cmd_buf presentDrawable:dev->drawable];
                }
                [dev->cmd_buf commit];
                if (want_cap && cap_tex) {
                    [dev->cmd_buf waitUntilCompleted];
                    char path[512];
                    std::snprintf(path, sizeof(path), "%s/frame_%03llu.png", cap_dir, (unsigned long long)next_frame);
                    save_mtl_texture_png(dev->mtl_dev, dev->mtl_queue, cap_tex, path);
                }
                dev->cmd_buf = nil;
                dev->drawable = nil;
            }
#else
            if (dev->frame_sem_acquired && dev->inflight_sem) {
                dispatch_semaphore_t sem = dev->inflight_sem;
                [dev->cmd_buf addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                    (void)cb;
                    dispatch_semaphore_signal(sem);
                }];
                dev->frame_sem_acquired = false;
            }
            if (dev->drawable) {
                if (want_cap) cap_tex = dev->drawable.texture;
                [dev->cmd_buf presentDrawable:dev->drawable];
            }
            [dev->cmd_buf commit];
            if (want_cap && cap_tex) {
                [dev->cmd_buf waitUntilCompleted];
                char path[512];
                std::snprintf(path, sizeof(path), "%s/frame_%03llu.png", cap_dir, (unsigned long long)next_frame);
                save_mtl_texture_png(dev->mtl_dev, dev->mtl_queue, cap_tex, path);
            }
            dev->cmd_buf = nil;
            dev->drawable = nil;
#endif
        } else if (dev->frame_sem_acquired && dev->inflight_sem) {
            dispatch_semaphore_signal(dev->inflight_sem);
            dev->frame_sem_acquired = false;
        }
        for (D3D9Buffer* b : dev->frame_bound_bufs) b->bound_in_cmd = false;
        dev->frame_bound_bufs.clear();
        dev->ring_idx = (dev->ring_idx + 1u) % 3u;
        dev->ring_off = 0;
        dev->frame_count++;
        if (g_scit_prof_frames && dev->frame_count <= 140) {
            static uint64_t prev_ns = 0;
            uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            uint64_t sl_ns = g_scit_prof_sleep_ns.exchange(0, std::memory_order_relaxed);
            uint64_t wt_ns = g_scit_prof_wait_ns.exchange(0, std::memory_order_relaxed);
            uint64_t fm_ns = g_scit_prof_fmod_ns.exchange(0, std::memory_order_relaxed);
            uint64_t sh_ns = g_scit_prof_shader_ns.exchange(0, std::memory_order_relaxed);
            uint64_t ps_ns = g_scit_prof_pso_ns.exchange(0, std::memory_order_relaxed);
            if (prev_ns) {
                double ms = (double)(now_ns - prev_ns) / 1e6;
                if (ms >= 20.0) {
                    std::fprintf(stderr, "[PROF] frame %3llu: %.1f ms (sleep=%.1f wait=%.1f fmod=%.1f sh=%.1f pso=%.1f | draws=%llu shaders=%u tex=%u)\n",
                                 (unsigned long long)dev->frame_count, ms,
                                 sl_ns / 1e6, wt_ns / 1e6, fm_ns / 1e6, sh_ns / 1e6, ps_ns / 1e6,
                                 (unsigned long long)dev->api_draw_calls, dev->shader_ok, dev->tex_count);
                }
            }
            prev_ns = now_ns;
        }
        bool flush_bin = (dev->bin_archive_dirty && (dev->frame_count - dev->bin_archive_last_dirty_frame) >= 90);
        bool flush_msl = (dev->msl_cache_dirty && (dev->frame_count - dev->msl_cache_last_dirty_frame) >= 90);
        if (flush_bin || flush_msl) {
            d3d9_flush_shader_cache_impl(true);
        }
        static uint64_t s_fps_last_ns = 0;
        static uint64_t s_fps_last_frame = 0;
        uint64_t log_stride = (d3d9_get_config_refresh_hz() >= 100u) ? 120u : 60u;
        bool should_log = (dev->frame_count <= 5 || dev->frame_count == 30 || (dev->frame_count % log_stride) == 0);
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
        if (dev->frame_count <= 120 && (dev->frame_count % 10) == 0) should_log = true;
#endif
        if (should_log) {
            uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            double fps = 0.0;
            if (s_fps_last_ns && dev->frame_count > s_fps_last_frame) {
                double sec = (double)(now_ns - s_fps_last_ns) / 1e9;
                if (sec > 0.0) fps = (double)(dev->frame_count - s_fps_last_frame) / sec;
            }
            s_fps_last_ns = now_ns;
            s_fps_last_frame = dev->frame_count;
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
            uint64_t span = (dev->frame_count > 1) ? std::max<uint64_t>(1u, log_stride) : 1u;
            double nd_ms = (double)dev->prof_nd_ns / (1e6 * (double)span);
            double sem_ms = (double)dev->prof_sem_ns / (1e6 * (double)span);
            dev->prof_nd_ns = 0;
            dev->prof_sem_ns = 0;
            uint64_t gus = dev->prof_gpu_us.exchange(0, std::memory_order_relaxed);
            uint32_t gcnt = dev->prof_gpu_cnt.exchange(0, std::memory_order_relaxed);
            double gpu_ms = gcnt ? ((double)gus / (1000.0 * (double)gcnt)) : 0.0;
            std::printf("[d3d9_metal] Presented frame %llu (fps=%.1f dl=%uHz nd=%.1fms sem=%.1fms gpu=%.1fms th=%d api_draws=%llu shaders=%u/%u tex=%u)\n",
                        (unsigned long long)dev->frame_count, fps, ios_get_live_display_hz(), nd_ms, sem_ms, gpu_ms, ios_get_thermal_state(),
                        (unsigned long long)dev->api_draw_calls, dev->shader_ok, dev->shader_count, dev->tex_count);
#else
            std::printf("[d3d9_metal] Presented frame %llu (fps=%.1f api_draws=%llu mtl_draws=%llu shaders=%u/%u tex=%u)\n",
                        (unsigned long long)dev->frame_count, fps, (unsigned long long)dev->api_draw_calls,
                        (unsigned long long)dev->draw_count, dev->shader_ok, dev->shader_count, dev->tex_count);
#endif
        }
        win32_pump_sdl_events_force();
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
        // Periodically check (every 30 frames, ~10ns) if live CSettings values changed and persist to settings.ini
        if ((dev->frame_count % 30u) == 0u && g_mem_base) {
            constexpr uint32_t kCSettingsVA = 0x00779B78u;
            if (MEM32(kCSettingsVA + 0xE4u) != 0u) {
                static bool s_snap_init = false;
                static uint32_t s_snap_vols[8] = {};
                static uint8_t  s_snap_vsync = 0xFFu;
                bool changed = !s_snap_init;
                for (int i = 0; i < 8; i++) {
                    uint32_t bits = MEM32(kCSettingsVA + 0x8Cu + (uint32_t)i * 4u);
                    if (bits != s_snap_vols[i]) { s_snap_vols[i] = bits; changed = true; }
                }
                uint8_t vs = MEM8(kCSettingsVA + 0xD0u);
                if (vs != s_snap_vsync) { s_snap_vsync = vs; changed = true; }
                s_snap_init = true;
                if (changed) {
                    win32_flush_guest_settings_to_ini();
                }
            }
        }
        // Stall cleanly while iOS app is suspended/backgrounded so we don't encode Metal work
        if (ios_is_backgrounded()) {
            while (ios_is_backgrounded()) {
                usleep(20000);
            }
            // Re-assert User Interactive QoS so iOS immediately schedules SCITGameMain back on Performance cores
            ios_boost_game_thread_qos();
            // Reset FPS logging baseline after returning from background
            s_fps_last_ns = 0;
            s_fps_last_frame = dev->frame_count;
            dev->prof_nd_ns = 0;
            dev->prof_sem_ns = 0;
            dev->prof_gpu_us.store(0, std::memory_order_relaxed);
            dev->prof_gpu_cnt.store(0, std::memory_order_relaxed);
        }
#endif
    }
    ret_stdcall(ctx, 5, 0);
}

#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
void d3d9_ios_wait_for_gpu_idle() {
    D3D9Device* dev = g_active_d3d9_dev;
    if (!dev || !dev->mtl_queue) return;
    @autoreleasepool {
        id<MTLCommandBuffer> fence = [dev->mtl_queue commandBuffer];
        if (fence) {
            [fence commit];
            [fence waitUntilCompleted];
        }
    }
}
#endif

static void dev_GetBackBuffer(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t pp = stack_arg(ctx, 4);
    if (dev && pp) MEM32(pp) = dev->backbuffer->com_va;
    ret_stdcall(ctx, 5, 0);
}

static void dev_CreateTexture(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t w = stack_arg(ctx, 1), h = stack_arg(ctx, 2), lv = stack_arg(ctx, 3);
    uint32_t usage = stack_arg(ctx, 4), fmt = stack_arg(ctx, 5), pp = stack_arg(ctx, 7);
    D3D9Texture* t = d3d9_create_texture_internal(dev, 0, w, h, 1, lv, usage, fmt);
    if (pp) MEM32(pp) = t->com_va;
    ret_stdcall(ctx, 9, 0);
}
static void dev_CreateVolumeTexture(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t w = stack_arg(ctx, 1), h = stack_arg(ctx, 2), d = stack_arg(ctx, 3), lv = stack_arg(ctx, 4);
    uint32_t usage = stack_arg(ctx, 5), fmt = stack_arg(ctx, 6), pp = stack_arg(ctx, 8);
    D3D9Texture* t = d3d9_create_texture_internal(dev, 2, w, h, d, lv, usage, fmt);
    if (pp) MEM32(pp) = t->com_va;
    ret_stdcall(ctx, 10, 0);
}
static void dev_CreateCubeTexture(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t edge = stack_arg(ctx, 1), lv = stack_arg(ctx, 2);
    uint32_t usage = stack_arg(ctx, 3), fmt = stack_arg(ctx, 4), pp = stack_arg(ctx, 6);
    D3D9Texture* t = d3d9_create_texture_internal(dev, 1, edge, edge, 1, lv, usage, fmt);
    if (pp) MEM32(pp) = t->com_va;
    ret_stdcall(ctx, 8, 0);
}
static void dev_CreateVertexBuffer(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t len = std::max(16u, stack_arg(ctx, 1));
    uint32_t usage = stack_arg(ctx, 2), fvf = stack_arg(ctx, 3), pp = stack_arg(ctx, 5);
    D3D9Buffer* b = new D3D9Buffer();
    b->dev = dev; b->is_index = false; b->size = len; b->usage = usage; b->fvf = fvf;
    b->guest_va = guest_alloc(len, 16);
    b->mtl_buf = [dev->mtl_dev newBufferWithLength:len options:MTLResourceStorageModeShared];
    b->com_va = alloc_com_object(ensure_vb_vtable(), b);
    if (pp) MEM32(pp) = b->com_va;
    ret_stdcall(ctx, 7, 0);
}
static void dev_CreateIndexBuffer(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t len = std::max(16u, stack_arg(ctx, 1));
    uint32_t usage = stack_arg(ctx, 2), fmt = stack_arg(ctx, 3), pp = stack_arg(ctx, 5);
    D3D9Buffer* b = new D3D9Buffer();
    b->dev = dev; b->is_index = true; b->size = len; b->usage = usage; b->format = fmt;
    b->guest_va = guest_alloc(len, 16);
    b->mtl_buf = [dev->mtl_dev newBufferWithLength:len options:MTLResourceStorageModeShared];
    b->com_va = alloc_com_object(ensure_ib_vtable(), b);
    if (pp) MEM32(pp) = b->com_va;
    ret_stdcall(ctx, 7, 0);
}
static void dev_CreateRenderTarget(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t w = std::max(1u, stack_arg(ctx, 1)), h = std::max(1u, stack_arg(ctx, 2)), fmt = stack_arg(ctx, 3), pp = stack_arg(ctx, 7);
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:d3d9_to_mtl_format(fmt) width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = [dev->mtl_dev newTextureWithDescriptor:d];
    D3D9Surface* s = make_surface_obj(dev, nullptr, w, h, fmt, 0, 0, false, false, t);
    if (pp) MEM32(pp) = s->com_va;
    ret_stdcall(ctx, 9, 0);
}
static void dev_CreateDepthStencilSurface(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t w = std::max(1u, stack_arg(ctx, 1)), h = std::max(1u, stack_arg(ctx, 2)), fmt = stack_arg(ctx, 3), pp = stack_arg(ctx, 7);
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:d3d9_to_mtl_format(fmt) width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = [dev->mtl_dev newTextureWithDescriptor:d];
    D3D9Surface* s = make_surface_obj(dev, nullptr, w, h, fmt, 0, 0, false, true, t);
    if (pp) MEM32(pp) = s->com_va;
    ret_stdcall(ctx, 9, 0);
}
static void dev_CreateOffscreenPlainSurface(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t w = std::max(1u, stack_arg(ctx, 1)), h = std::max(1u, stack_arg(ctx, 2)), fmt = stack_arg(ctx, 3), pp = stack_arg(ctx, 5);
    D3D9Surface* s = make_surface_obj(dev, nullptr, w, h, fmt, 0, 0, false, false, nil);
    if (pp) MEM32(pp) = s->com_va;
    ret_stdcall(ctx, 7, 0);
}
static void dev_StretchRect(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    D3D9Surface* src = (D3D9Surface*)com_get_host_ptr(stack_arg(ctx, 1));
    D3D9Surface* dst = (D3D9Surface*)com_get_host_ptr(stack_arg(ctx, 3));
    if (src && dst) {
        __unsafe_unretained id<MTLTexture> st = SURFACE_MTL_TEX(dev, src);
        __unsafe_unretained id<MTLTexture> dt = SURFACE_MTL_TEX(dev, dst);
        if (st && dt && st.pixelFormat == dt.pixelFormat && st.width == dt.width && st.height == dt.height) {
            dev_end_encoder(dev);
            dev_ensure_cmd_buf(dev);
            id<MTLBlitCommandEncoder> blit = [dev->cmd_buf blitCommandEncoder];
            [blit copyFromTexture:st sourceSlice:src->cube_face sourceLevel:src->mip_level sourceOrigin:MTLOriginMake(0,0,0)
                       sourceSize:MTLSizeMake(st.width, st.height, 1)
                        toTexture:dt destinationSlice:dst->cube_face destinationLevel:dst->mip_level destinationOrigin:MTLOriginMake(0,0,0)];
            [blit endEncoding];
        }
    }
    ret_stdcall(ctx, 6, 0);
}
static void dev_SetRenderTarget(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t idx = stack_arg(ctx, 1);
    D3D9Surface* s = (D3D9Surface*)com_get_host_ptr(stack_arg(ctx, 2));
    if (idx < 4 && dev->rt[idx] != s) {
        dev_end_encoder(dev);
        dev->rt[idx] = s;
        dev->pso_dirty = true;
        if (idx == 0 && s) { dev->vp_x = 0; dev->vp_y = 0; dev->vp_w = (float)s->width; dev->vp_h = (float)s->height; }
    }
    ret_stdcall(ctx, 3, 0);
}
static void dev_GetRenderTarget(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t idx = stack_arg(ctx, 1), pp = stack_arg(ctx, 2);
    if (pp) MEM32(pp) = (idx < 4 && dev->rt[idx]) ? dev->rt[idx]->com_va : 0u;
    ret_stdcall(ctx, 3, (idx < 4 && dev->rt[idx]) ? 0u : 0x8876086Cu);
}
static void dev_SetDepthStencilSurface(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    D3D9Surface* s = (D3D9Surface*)com_get_host_ptr(stack_arg(ctx, 1));
    if (dev->ds != s) { dev_end_encoder(dev); dev->ds = s; dev->pso_dirty = true; }
    ret_stdcall(ctx, 2, 0);
}
static void dev_GetDepthStencilSurface(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t pp = stack_arg(ctx, 1);
    if (pp) MEM32(pp) = dev->ds ? dev->ds->com_va : 0u;
    ret_stdcall(ctx, 2, dev->ds ? 0u : 0x8876086Cu);
}
static void dev_Clear(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t flags = stack_arg(ctx, 3);
    uint32_t color = stack_arg(ctx, 4);
    float z = stack_arg_f32(ctx, 5);
    uint32_t st = stack_arg(ctx, 6);
    dev_end_encoder(dev);
    if (flags & 1u) {
        dev->pending_clear_color = true;
        dev->clear_color = MTLClearColorMake(
            ((color >> 16) & 0xFF) / 255.0,
            ((color >> 8)  & 0xFF) / 255.0,
            ((color >> 0)  & 0xFF) / 255.0,
            ((color >> 24) & 0xFF) / 255.0);
    }
    if (flags & 2u) { dev->pending_clear_depth = true; dev->clear_depth = (double)z; }
    if (flags & 4u) { dev->pending_clear_stencil = true; dev->clear_stencil = st; }
    dev_ensure_encoder(dev); // force clear pass even if nothing drawn after
    ret_stdcall(ctx, 7, 0);
}
static void dev_SetTransform(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t st = stack_arg(ctx, 1), mat = stack_arg(ctx, 2);
    if (st < 260 && mat) std::memcpy(dev->transforms[st], MEM_PTR(mat), 64);
    ret_stdcall(ctx, 3, 0);
}
static void dev_GetTransform(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t st = stack_arg(ctx, 1), mat = stack_arg(ctx, 2);
    if (st < 260 && mat) std::memcpy(MEM_PTR(mat), dev->transforms[st], 64);
    ret_stdcall(ctx, 3, 0);
}
static void dev_SetViewport(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t vp = stack_arg(ctx, 1);
    if (vp) {
        dev->vp_x = (float)MEM32(vp + 0); dev->vp_y = (float)MEM32(vp + 4);
        dev->vp_w = (float)MEM32(vp + 8); dev->vp_h = (float)MEM32(vp + 12);
        dev->vp_minz = MEMF32(vp + 16); dev->vp_maxz = MEMF32(vp + 20);
    }
    ret_stdcall(ctx, 2, 0);
}
static void dev_GetViewport(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t vp = stack_arg(ctx, 1);
    if (vp) {
        MEM32(vp + 0) = (uint32_t)dev->vp_x; MEM32(vp + 4) = (uint32_t)dev->vp_y;
        MEM32(vp + 8) = (uint32_t)dev->vp_w; MEM32(vp + 12) = (uint32_t)dev->vp_h;
        MEMF32(vp + 16) = dev->vp_minz; MEMF32(vp + 20) = dev->vp_maxz;
    }
    ret_stdcall(ctx, 2, 0);
}
static void dev_SetRenderState(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t st = stack_arg(ctx, 1), val = stack_arg(ctx, 2);
    if (st < 256 && dev->render_states[st] != val) {
        dev->render_states[st] = val;
        switch (st) {
            case 15: case 24: case 25:
                dev->enc_alpha_dirty = true;
                break;
            case 7: case 14: case 23:
                dev->dss_dirty = true;
                break;
            case 19: case 20: case 27: case 168: case 171:
            case 206: case 207: case 208: case 209:
                dev->pso_dirty = true;
                break;
            default: break;
        }
    }
    ret_stdcall(ctx, 3, 0);
}
static void dev_GetRenderState(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t st = stack_arg(ctx, 1), out = stack_arg(ctx, 2);
    if (out) MEM32(out) = (st < 256) ? dev->render_states[st] : 0u;
    ret_stdcall(ctx, 3, 0);
}
static void dev_SetTexture(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t stage = stack_arg(ctx, 1);
    D3D9Texture* t = (D3D9Texture*)com_get_host_ptr(stack_arg(ctx, 2));
    if (stage < 16) dev->textures[stage] = t;
    ret_stdcall(ctx, 3, 0);
}
static void dev_GetTexture(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t stage = stack_arg(ctx, 1), pp = stack_arg(ctx, 2);
    if (pp) MEM32(pp) = (stage < 16 && dev->textures[stage]) ? dev->textures[stage]->com_va : 0u;
    ret_stdcall(ctx, 3, 0);
}
static void dev_SetSamplerState(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t s = stack_arg(ctx, 1), t = stack_arg(ctx, 2), v = stack_arg(ctx, 3);
    if (s < 16 && t < 16 && dev->sampler_states[s][t] != v) {
        dev->sampler_states[s][t] = v;
        if (t <= 7) dev->samp_dirty[s] = true;
    }
    ret_stdcall(ctx, 4, 0);
}
static void dev_GetSamplerState(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t s = stack_arg(ctx, 1), t = stack_arg(ctx, 2), out = stack_arg(ctx, 3);
    if (out) MEM32(out) = (s < 16 && t < 16) ? dev->sampler_states[s][t] : 0u;
    ret_stdcall(ctx, 4, 0);
}
static void dev_SetScissorRect(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t r = stack_arg(ctx, 1);
    if (r) { dev->sc_l = MEM32(r); dev->sc_t = MEM32(r+4); dev->sc_r = MEM32(r+8); dev->sc_b = MEM32(r+12); }
    ret_stdcall(ctx, 2, 0);
}
static void dev_GetScissorRect(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t r = stack_arg(ctx, 1);
    if (r) { MEM32(r)=dev->sc_l; MEM32(r+4)=dev->sc_t; MEM32(r+8)=dev->sc_r; MEM32(r+12)=dev->sc_b; }
    ret_stdcall(ctx, 2, 0);
}
static void dev_ValidateDevice(CpuCtx* ctx) {
    uint32_t p = stack_arg(ctx, 1);
    if (p) MEM32(p) = 1;
    ret_stdcall(ctx, 2, 0);
}

static void debug_trace_draw(D3D9Device*, const char*, uint32_t, uint32_t, uint32_t) {}

static inline void dev_bind_vertex_streams(D3D9Device* dev) {
    __unsafe_unretained id<MTLRenderCommandEncoder> enc = dev->encoder;
    for (int s = 0; s < 8; s++) {
        __unsafe_unretained id<MTLBuffer> want_buf = nil;
        uint32_t want_off = 0;
        D3D9Buffer* vb = dev->streams[s].vb;
        if (vb && vb->mtl_buf) {
            if (__builtin_expect(!vb->bound_in_cmd, 0)) {
                vb->bound_in_cmd = true;
                dev->frame_bound_bufs.push_back(vb);
            }
            want_buf = vb->mtl_buf;
            want_off = dev->streams[s].offset;
        } else if (dev->dummy_zero_vb) {
            want_buf = dev->dummy_zero_vb;
            want_off = 0;
        }
        if (want_buf && (want_buf != dev->enc_vb[s] || want_off != dev->enc_vb_off[s])) {
            [enc setVertexBuffer:want_buf offset:want_off atIndex:8 + s];
            dev->enc_vb[s] = want_buf;
            dev->enc_vb_off[s] = want_off;
        }
    }
}

// --- Draw Calls ---
static void dev_DrawPrimitive(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t pt = stack_arg(ctx, 1), start_v = stack_arg(ctx, 2), prim_cnt = stack_arg(ctx, 3);
    if (prim_cnt == 0) { ret_stdcall(ctx, 4, 0); return; }
    dev->api_draw_calls++;
    debug_trace_draw(dev, "DP", pt, prim_cnt, dev->streams[0].stride);
    if (dev_bind_common_draw_state(dev, 0)) {
        dev_bind_vertex_streams(dev);
        uint32_t vcnt = 0;
        MTLPrimitiveType mpt = d3d9_prim_to_mtl(pt, prim_cnt, vcnt);
        [dev->encoder drawPrimitives:mpt vertexStart:start_v vertexCount:vcnt];
        dev->draw_count++;
    }
    ret_stdcall(ctx, 4, 0);
}

static void dev_DrawIndexedPrimitive(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t pt = stack_arg(ctx, 1);
    int32_t  base_v = (int32_t)stack_arg(ctx, 2);
    uint32_t start_i = stack_arg(ctx, 5);
    uint32_t prim_cnt = stack_arg(ctx, 6);
    if (prim_cnt == 0 || !dev->cur_ib || !dev->cur_ib->mtl_buf) { ret_stdcall(ctx, 7, 0); return; }
    dev->api_draw_calls++;
    debug_trace_draw(dev, "DIP", pt, prim_cnt, dev->streams[0].stride);
    if (dev_bind_common_draw_state(dev, 0)) {
        dev_bind_vertex_streams(dev);
        if (!dev->cur_ib->bound_in_cmd) {
            dev->cur_ib->bound_in_cmd = true;
            dev->frame_bound_bufs.push_back(dev->cur_ib);
        }
        uint32_t icnt = 0;
        MTLPrimitiveType mpt = d3d9_prim_to_mtl(pt, prim_cnt, icnt);
        bool is32 = (dev->cur_ib->format == D3DFMT_INDEX32);
        MTLIndexType itype = is32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
        uint32_t ioff = start_i * (is32 ? 4u : 2u);
        [dev->encoder drawIndexedPrimitives:mpt indexCount:icnt indexType:itype indexBuffer:dev->cur_ib->mtl_buf indexBufferOffset:ioff instanceCount:1 baseVertex:base_v baseInstance:0];
        dev->draw_count++;
    }
    ret_stdcall(ctx, 7, 0);
}

static void dev_DrawPrimitiveUP(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t pt = stack_arg(ctx, 1), prim_cnt = stack_arg(ctx, 2);
    uint32_t vdata = stack_arg(ctx, 3), stride = stack_arg(ctx, 4);
    if (prim_cnt == 0 || !vdata || !stride) { ret_stdcall(ctx, 5, 0); return; }
    dev->api_draw_calls++;
    debug_trace_draw(dev, "DPUP", pt, prim_cnt, stride);
    uint32_t vcnt = 0;
    MTLPrimitiveType mpt = d3d9_prim_to_mtl(pt, prim_cnt, vcnt);
    if (dev_bind_common_draw_state(dev, stride)) {
        size_t vbytes = (size_t)vcnt * stride;
        uint32_t voff = 0;
        id<MTLBuffer> vb = dev_ring_alloc(dev, MEM_PTR(vdata), vbytes, voff);
        [dev->encoder setVertexBuffer:vb offset:voff atIndex:8];
        dev->enc_vb[0] = vb;
        dev->enc_vb_off[0] = voff;
        [dev->encoder drawPrimitives:mpt vertexStart:0 vertexCount:vcnt];
        dev->draw_count++;
    }
    ret_stdcall(ctx, 5, 0);
}

static void dev_DrawIndexedPrimitiveUP(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t pt = stack_arg(ctx, 1), min_v = stack_arg(ctx, 2), num_v = stack_arg(ctx, 3);
    uint32_t prim_cnt = stack_arg(ctx, 4), idata = stack_arg(ctx, 5), ifmt = stack_arg(ctx, 6);
    uint32_t vdata = stack_arg(ctx, 7), stride = stack_arg(ctx, 8);
    if (prim_cnt == 0 || !vdata || !idata || !stride) { ret_stdcall(ctx, 9, 0); return; }
    dev->api_draw_calls++;
    debug_trace_draw(dev, "DIPUP", pt, prim_cnt, stride);
    uint32_t icnt = 0;
    MTLPrimitiveType mpt = d3d9_prim_to_mtl(pt, prim_cnt, icnt);
    if (dev_bind_common_draw_state(dev, stride)) {
        bool is32 = (ifmt == D3DFMT_INDEX32);
        size_t vbytes = (size_t)(min_v + num_v) * stride;
        size_t ibytes = (size_t)icnt * (is32 ? 4 : 2);
        uint32_t voff = 0, ioff = 0;
        id<MTLBuffer> vb = dev_ring_alloc(dev, MEM_PTR(vdata), vbytes, voff);
        id<MTLBuffer> ib = dev_ring_alloc(dev, MEM_PTR(idata), ibytes, ioff);
        [dev->encoder setVertexBuffer:vb offset:voff atIndex:8];
        dev->enc_vb[0] = vb;
        dev->enc_vb_off[0] = voff;
        [dev->encoder drawIndexedPrimitives:mpt indexCount:icnt indexType:(is32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16) indexBuffer:ib indexBufferOffset:ioff];
        dev->draw_count++;
    }
    ret_stdcall(ctx, 9, 0);
}

// --- Vertex Declarations & Shaders ---
static void dev_CreateVertexDeclaration(CpuCtx* ctx) {
    uint32_t elems_va = stack_arg(ctx, 1), pp = stack_arg(ctx, 2);
    D3D9VertexDecl* vd = new D3D9VertexDecl();
    uint32_t cur = elems_va;
    while (cur) {
        D3D9VertElem e;
        e.stream = MEM16(cur + 0); e.offset = MEM16(cur + 2);
        e.type = MEM8(cur + 4); e.method = MEM8(cur + 5);
        e.usage = MEM8(cur + 6); e.usage_idx = MEM8(cur + 7);
        if (e.stream == 0xFF || e.type == 17) break;
        vd->elems.push_back(e);
        cur += 8;
        if (vd->elems.size() >= 32) break;
    }
    vd->hash = fnv1a_64(vd->elems.data(), vd->elems.size() * sizeof(D3D9VertElem));
    if (!g_vt_vdecl) {
        g_vt_vdecl = build_com_vtable("IDirect3DVertexDeclaration9", {
            {"QI", com_qi}, {"AddRef", com_addref}, {"Release", com_release},
            {"GetDevice", com_ok2}, {"GetDeclaration", com_ok3},
        });
    }
    vd->com_va = alloc_com_object(g_vt_vdecl, vd);
    if (pp) MEM32(pp) = vd->com_va;
    ret_stdcall(ctx, 3, 0);
}
static void dev_SetVertexDeclaration(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    D3D9VertexDecl* vd = (D3D9VertexDecl*)com_get_host_ptr(stack_arg(ctx, 1));
    if (dev->cur_vdecl != vd) {
        dev->cur_vdecl = vd;
        dev->pso_dirty = true;
    }
    ret_stdcall(ctx, 2, 0);
}
static void dev_GetVertexDeclaration(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t pp = stack_arg(ctx, 1);
    if (pp) MEM32(pp) = dev->cur_vdecl ? dev->cur_vdecl->com_va : 0u;
    ret_stdcall(ctx, 2, 0);
}
static void dev_SetFVF(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t fvf = stack_arg(ctx, 1);
    if (dev->cur_fvf != fvf || dev->cur_vdecl != nullptr) {
        dev->cur_fvf = fvf;
        dev->cur_vdecl = nullptr;
        dev->pso_dirty = true;
    }
    ret_stdcall(ctx, 2, 0);
}
static void dev_GetFVF(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t p = stack_arg(ctx, 1);
    if (p) MEM32(p) = dev->cur_fvf;
    ret_stdcall(ctx, 2, 0);
}

static D3D9Shader* compile_d3d9_shader_obj(D3D9Device* dev, const uint32_t* tokens, bool is_pixel) {
    D3D9Shader* sh = new D3D9Shader();
    sh->is_pixel = is_pixel;
    dev->shader_count++;
    std::string err_str;
    if (translate_d3d9_shader_to_msl(tokens, sh->compiled, err_str)) {
        sh->hash = fnv1a_64(sh->compiled.msl_source.data(), sh->compiled.msl_source.size());
        if (std::getenv("SCIT_DUMP_SHADERS")) {
            char fname[128];
            std::snprintf(fname, sizeof(fname), "/tmp/scit_shaders/%s_%03u_%016llx.metal",
                          is_pixel ? "ps" : "vs", dev->shader_count, (unsigned long long)sh->hash);
            if (FILE* f = std::fopen(fname, "w")) {
                std::fwrite(sh->compiled.msl_source.data(), 1, sh->compiled.msl_source.size(), f);
                std::fclose(f);
            }
        }
        if (dev->mtl_dev) {
            uint64_t sh_t0 = g_scit_prof_frames ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
            const std::string& ename_str = sh->compiled.entry_name;
            auto fit = dev->shader_fn_cache.find(ename_str);
            if (fit != dev->shader_fn_cache.end() && fit->second) {
                sh->mtl_fn = fit->second;
                dev->shader_ok++;
            } else {
                // Check early parallel per-shader pre-warm map (instant 0ms hit!)
                {
                    std::lock_guard<std::mutex> lk(g_prewarm_mtx);
                    auto pit = g_prewarm_fns.find(ename_str);
                    if (pit != g_prewarm_fns.end() && pit->second) {
                        sh->mtl_fn = pit->second;
                        dev->shader_fn_cache[ename_str] = sh->mtl_fn;
                        dev->shader_ok++;
                    }
                }
                if (!sh->mtl_fn) {
                    NSString* ename = [NSString stringWithUTF8String:ename_str.c_str()];
                    NSString* src = [NSString stringWithUTF8String:sh->compiled.msl_source.c_str()];
                    NSError* err = nil;
                    id<MTLLibrary> lib = [dev->mtl_dev newLibraryWithSource:src options:nil error:&err];
                    if (lib) {
                        sh->mtl_fn = [lib newFunctionWithName:ename];
                        if (sh->mtl_fn) {
                            dev->shader_fn_cache[ename_str] = sh->mtl_fn;
                            dev->shader_ok++;
                            const std::string marker = "// --- SCIT_SHADER_BODY ---\n";
                            size_t mpos = sh->compiled.msl_source.find(marker);
                            if (mpos != std::string::npos && dev->msl_cache_bodies.find(ename_str) == dev->msl_cache_bodies.end()) {
                                dev->msl_cache_bodies[ename_str] = sh->compiled.msl_source.substr(mpos + marker.size());
                                dev->msl_cache_dirty = true;
                                dev->msl_cache_last_dirty_frame = dev->frame_count;
                            }
                        }
                    } else {
                        dev->shader_fail++;
                        if (dev->shader_fail <= 10) {
                            std::fprintf(stderr, "[d3d9_metal] MSL compile failed (%s %u.%u): %s\n",
                                         is_pixel ? "ps" : "vs", sh->compiled.major_ver, sh->compiled.minor_ver,
                                         err ? [[err localizedDescription] UTF8String] : "?");
                        }
                    }
                }
            }
            if (sh_t0) {
                g_scit_prof_shader_ns.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - sh_t0, std::memory_order_relaxed);
            }
        }
    } else {
        dev->shader_fail++;
        std::fprintf(stderr, "[d3d9_metal] D3D9->MSL translate failed: %s\n", err_str.c_str());
    }
    return sh;
}

static void dev_CreateVertexShader(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t fn_va = stack_arg(ctx, 1), pp = stack_arg(ctx, 2);
    D3D9Shader* sh = compile_d3d9_shader_obj(dev, (const uint32_t*)MEM_PTR(fn_va), false);
    if (!g_vt_vs) {
        g_vt_vs = build_com_vtable("IDirect3DVertexShader9", {
            {"QI", com_qi}, {"AddRef", com_addref}, {"Release", com_release},
            {"GetDevice", com_ok2}, {"GetFunction", com_ok3},
        });
    }
    sh->com_va = alloc_com_object(g_vt_vs, sh);
    if (pp) MEM32(pp) = sh->com_va;
    ret_stdcall(ctx, 3, 0);
}
static void dev_SetVertexShader(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    D3D9Shader* vs = (D3D9Shader*)com_get_host_ptr(stack_arg(ctx, 1));
    if (dev->cur_vs != vs) {
        dev->cur_vs = vs;
        dev->pso_dirty = true;
    }
    ret_stdcall(ctx, 2, 0);
}
static void dev_GetVertexShader(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t pp = stack_arg(ctx, 1);
    if (pp) MEM32(pp) = dev->cur_vs ? dev->cur_vs->com_va : 0u;
    ret_stdcall(ctx, 2, 0);
}
static void dev_SetVSConstF(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t start = stack_arg(ctx, 1), data = stack_arg(ctx, 2), cnt = stack_arg(ctx, 3);
    if (data && start < 256 && cnt > 0) {
        uint32_t n = std::min(cnt, 256u - start);
        size_t bytes = (size_t)n * 16u;
        float* dst = &dev->vs_const_f[start * 4];
        const void* src = MEM_PTR(data);
        if (dev->enc_vs_f_dirty || std::memcmp(dst, src, bytes) != 0) {
            std::memcpy(dst, src, bytes);
            dev->enc_vs_f_dirty = true;
        }
    }
    ret_stdcall(ctx, 4, 0);
}
static void dev_GetVSConstF(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t start = stack_arg(ctx, 1), data = stack_arg(ctx, 2), cnt = stack_arg(ctx, 3);
    if (data && start < 256) {
        uint32_t n = std::min(cnt, 256u - start);
        std::memcpy(MEM_PTR(data), &dev->vs_const_f[start * 4], n * 16);
    }
    ret_stdcall(ctx, 4, 0);
}
static void dev_SetVSConstI(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t start = stack_arg(ctx, 1), data = stack_arg(ctx, 2), cnt = stack_arg(ctx, 3);
    if (data && start < 16 && cnt > 0) {
        std::memcpy(&dev->vs_const_i[start * 4], MEM_PTR(data), std::min(cnt, 16u - start) * 16);
        dev->enc_vs_i_dirty = true;
    }
    ret_stdcall(ctx, 4, 0);
}
static void dev_SetVSConstB(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t start = stack_arg(ctx, 1), data = stack_arg(ctx, 2), cnt = stack_arg(ctx, 3);
    if (data && start < 16 && cnt > 0) {
        std::memcpy(&dev->vs_const_b[start], MEM_PTR(data), std::min(cnt, 16u - start) * 4);
        dev->enc_vs_b_dirty = true;
    }
    ret_stdcall(ctx, 4, 0);
}

static void dev_CreatePixelShader(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t fn_va = stack_arg(ctx, 1), pp = stack_arg(ctx, 2);
    D3D9Shader* sh = compile_d3d9_shader_obj(dev, (const uint32_t*)MEM_PTR(fn_va), true);
    if (!g_vt_ps) {
        g_vt_ps = build_com_vtable("IDirect3DPixelShader9", {
            {"QI", com_qi}, {"AddRef", com_addref}, {"Release", com_release},
            {"GetDevice", com_ok2}, {"GetFunction", com_ok3},
        });
    }
    sh->com_va = alloc_com_object(g_vt_ps, sh);
    if (pp) MEM32(pp) = sh->com_va;
    ret_stdcall(ctx, 3, 0);
}
static void dev_SetPixelShader(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    D3D9Shader* ps = (D3D9Shader*)com_get_host_ptr(stack_arg(ctx, 1));
    if (dev->cur_ps != ps) {
        dev->cur_ps = ps;
        dev->pso_dirty = true;
    }
    ret_stdcall(ctx, 2, 0);
}
static void dev_GetPixelShader(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t pp = stack_arg(ctx, 1);
    if (pp) MEM32(pp) = dev->cur_ps ? dev->cur_ps->com_va : 0u;
    ret_stdcall(ctx, 2, 0);
}
static void dev_SetPSConstF(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t start = stack_arg(ctx, 1), data = stack_arg(ctx, 2), cnt = stack_arg(ctx, 3);
    if (data && start < 256 && cnt > 0) {
        uint32_t n = std::min(cnt, 256u - start);
        size_t bytes = (size_t)n * 16u;
        float* dst = &dev->ps_const_f[start * 4];
        const void* src = MEM_PTR(data);
        if (dev->enc_ps_f_dirty || std::memcmp(dst, src, bytes) != 0) {
            std::memcpy(dst, src, bytes);
            dev->enc_ps_f_dirty = true;
        }
    }
    ret_stdcall(ctx, 4, 0);
}
static void dev_GetPSConstF(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t start = stack_arg(ctx, 1), data = stack_arg(ctx, 2), cnt = stack_arg(ctx, 3);
    if (data && start < 256) std::memcpy(MEM_PTR(data), &dev->ps_const_f[start * 4], std::min(cnt, 256u - start) * 16);
    ret_stdcall(ctx, 4, 0);
}
static void dev_SetPSConstI(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t start = stack_arg(ctx, 1), data = stack_arg(ctx, 2), cnt = stack_arg(ctx, 3);
    if (data && start < 16 && cnt > 0) {
        std::memcpy(&dev->ps_const_i[start * 4], MEM_PTR(data), std::min(cnt, 16u - start) * 16);
        dev->enc_ps_i_dirty = true;
    }
    ret_stdcall(ctx, 4, 0);
}
static void dev_SetPSConstB(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t start = stack_arg(ctx, 1), data = stack_arg(ctx, 2), cnt = stack_arg(ctx, 3);
    if (data && start < 16 && cnt > 0) {
        std::memcpy(&dev->ps_const_b[start], MEM_PTR(data), std::min(cnt, 16u - start) * 4);
        dev->enc_ps_b_dirty = true;
    }
    ret_stdcall(ctx, 4, 0);
}

static void dev_SetStreamSource(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t s = stack_arg(ctx, 1);
    if (s < 8) {
        uint32_t stride = stack_arg(ctx, 4);
        if (s == 0 && dev->streams[0].stride != stride) dev->pso_dirty = true;
        dev->streams[s].vb = (D3D9Buffer*)com_get_host_ptr(stack_arg(ctx, 2));
        dev->streams[s].offset = stack_arg(ctx, 3);
        dev->streams[s].stride = stride;
    }
    ret_stdcall(ctx, 5, 0);
}
static void dev_GetStreamSource(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t s = stack_arg(ctx, 1), pp = stack_arg(ctx, 2), off = stack_arg(ctx, 3), st = stack_arg(ctx, 4);
    if (s < 8) {
        if (pp) MEM32(pp) = dev->streams[s].vb ? dev->streams[s].vb->com_va : 0u;
        if (off) MEM32(off) = dev->streams[s].offset;
        if (st) MEM32(st) = dev->streams[s].stride;
    }
    ret_stdcall(ctx, 5, 0);
}
static void dev_SetIndices(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    dev->cur_ib = (D3D9Buffer*)com_get_host_ptr(stack_arg(ctx, 1));
    ret_stdcall(ctx, 2, 0);
}
static void dev_GetIndices(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t pp = stack_arg(ctx, 1);
    if (pp) MEM32(pp) = dev->cur_ib ? dev->cur_ib->com_va : 0u;
    ret_stdcall(ctx, 2, 0);
}

static void dev_CreateStateBlock(CpuCtx* ctx) {
    uint32_t pp = stack_arg(ctx, 2);
    if (!g_vt_sb) {
        g_vt_sb = build_com_vtable("IDirect3DStateBlock9", {
            {"QI", com_qi}, {"AddRef", com_addref}, {"Release", com_release},
            {"GetDevice", com_ok2}, {"Capture", com_ok1}, {"Apply", com_ok1},
        });
    }
    if (pp) MEM32(pp) = alloc_com_object(g_vt_sb, nullptr);
    ret_stdcall(ctx, 3, 0);
}
static void dev_CreateQuery(CpuCtx* ctx) {
    uint32_t pp = stack_arg(ctx, 2);
    if (!g_vt_query) {
        g_vt_query = build_com_vtable("IDirect3DQuery9", {
            {"QI", com_qi}, {"AddRef", com_addref}, {"Release", com_release},
            {"GetDevice", com_ok2}, {"GetType", com_ok1}, {"GetDataSize", com_ok1},
            {"Issue", com_ok2}, {"GetData", com_ok4},
        });
    }
    if (pp) MEM32(pp) = alloc_com_object(g_vt_query, nullptr);
    ret_stdcall(ctx, 3, 0);
}

static uint32_t ensure_dev_vtable() {
    if (!g_vt_dev) {
        std::vector<ComMethodDef> m = {
            {"QueryInterface", com_qi},                 // 0
            {"AddRef", com_addref},                     // 1
            {"Release", com_release},                   // 2
            {"TestCooperativeLevel", com_ok1},          // 3
            {"GetAvailableTextureMem", dev_GetAvailableTextureMem}, // 4
            {"EvictManagedResources", com_ok1},         // 5
            {"GetDirect3D", dev_GetDirect3D},           // 6
            {"GetDeviceCaps", dev_GetDeviceCaps},       // 7
            {"GetDisplayMode", dev_GetDisplayMode},     // 8
            {"GetCreationParameters", com_ok2},         // 9
            {"SetCursorProperties", com_ok4},           // 10
            {"SetCursorPosition", com_ok4},             // 11
            {"ShowCursor", com_ok2},                    // 12
            {"CreateAdditionalSwapChain", com_ok3},     // 13
            {"GetSwapChain", com_ok3},                  // 14
            {"GetNumberOfSwapChains", dev_GetNumberOfSwapChains}, // 15
            {"Reset", dev_Reset},                       // 16
            {"Present", dev_Present},                   // 17
            {"GetBackBuffer", dev_GetBackBuffer},       // 18
            {"GetRasterStatus", com_ok3},               // 19
            {"SetDialogBoxMode", com_ok2},              // 20
            {"SetGammaRamp", com_ok4},                  // 21
            {"GetGammaRamp", com_ok3},                  // 22
            {"CreateTexture", dev_CreateTexture},       // 23
            {"CreateVolumeTexture", dev_CreateVolumeTexture}, // 24
            {"CreateCubeTexture", dev_CreateCubeTexture},     // 25
            {"CreateVertexBuffer", dev_CreateVertexBuffer},   // 26
            {"CreateIndexBuffer", dev_CreateIndexBuffer},     // 27
            {"CreateRenderTarget", dev_CreateRenderTarget},   // 28
            {"CreateDepthStencilSurface", dev_CreateDepthStencilSurface}, // 29
            {"UpdateSurface", com_ok5},                 // 30
            {"UpdateTexture", com_ok3},                 // 31
            {"GetRenderTargetData", com_ok3},           // 32
            {"GetFrontBufferData", com_ok3},            // 33
            {"StretchRect", dev_StretchRect},           // 34
            {"ColorFill", com_ok4},                     // 35
            {"CreateOffscreenPlainSurface", dev_CreateOffscreenPlainSurface}, // 36
            {"SetRenderTarget", dev_SetRenderTarget},   // 37
            {"GetRenderTarget", dev_GetRenderTarget},   // 38
            {"SetDepthStencilSurface", dev_SetDepthStencilSurface}, // 39
            {"GetDepthStencilSurface", dev_GetDepthStencilSurface}, // 40
            {"BeginScene", com_ok1},                    // 41
            {"EndScene", com_ok1},                      // 42
            {"Clear", dev_Clear},                       // 43
            {"SetTransform", dev_SetTransform},         // 44
            {"GetTransform", dev_GetTransform},         // 45
            {"MultiplyTransform", com_ok3},             // 46
            {"SetViewport", dev_SetViewport},           // 47
            {"GetViewport", dev_GetViewport},           // 48
            {"SetMaterial", com_ok2},                   // 49
            {"GetMaterial", com_ok2},                   // 50
            {"SetLight", com_ok3},                      // 51
            {"GetLight", com_ok3},                      // 52
            {"LightEnable", com_ok3},                   // 53
            {"GetLightEnable", com_ok3},                // 54
            {"SetClipPlane", com_ok3},                  // 55
            {"GetClipPlane", com_ok3},                  // 56
            {"SetRenderState", dev_SetRenderState},     // 57
            {"GetRenderState", dev_GetRenderState},     // 58
            {"CreateStateBlock", dev_CreateStateBlock}, // 59
            {"BeginStateBlock", com_ok1},               // 60
            {"EndStateBlock", com_ok2},                 // 61
            {"SetClipStatus", com_ok2},                 // 62
            {"GetClipStatus", com_ok2},                 // 63
            {"GetTexture", dev_GetTexture},             // 64
            {"SetTexture", dev_SetTexture},             // 65
            {"GetTextureStageState", com_ok4},          // 66
            {"SetTextureStageState", com_ok4},          // 67
            {"GetSamplerState", dev_GetSamplerState},   // 68
            {"SetSamplerState", dev_SetSamplerState},   // 69
            {"ValidateDevice", dev_ValidateDevice},     // 70
            {"SetPaletteEntries", com_ok3},             // 71
            {"GetPaletteEntries", com_ok3},             // 72
            {"SetCurrentTexturePalette", com_ok2},      // 73
            {"GetCurrentTexturePalette", com_ok2},      // 74
            {"SetScissorRect", dev_SetScissorRect},     // 75
            {"GetScissorRect", dev_GetScissorRect},     // 76
            {"SetSoftwareVertexProcessing", com_ok2},   // 77
            {"GetSoftwareVertexProcessing", com_ok1},   // 78
            {"SetNPatchMode", com_ok2},                 // 79
            {"GetNPatchMode", com_ok1},                 // 80
            {"DrawPrimitive", dev_DrawPrimitive},       // 81
            {"DrawIndexedPrimitive", dev_DrawIndexedPrimitive}, // 82
            {"DrawPrimitiveUP", dev_DrawPrimitiveUP},   // 83
            {"DrawIndexedPrimitiveUP", dev_DrawIndexedPrimitiveUP}, // 84
            {"ProcessVertices", com_ok7},               // 85
            {"CreateVertexDeclaration", dev_CreateVertexDeclaration}, // 86
            {"SetVertexDeclaration", dev_SetVertexDeclaration}, // 87
            {"GetVertexDeclaration", dev_GetVertexDeclaration}, // 88
            {"SetFVF", dev_SetFVF},                     // 89
            {"GetFVF", dev_GetFVF},                     // 90
            {"CreateVertexShader", dev_CreateVertexShader}, // 91
            {"SetVertexShader", dev_SetVertexShader},   // 92
            {"GetVertexShader", dev_GetVertexShader},   // 93
            {"SetVertexShaderConstantF", dev_SetVSConstF}, // 94
            {"GetVertexShaderConstantF", dev_GetVSConstF}, // 95
            {"SetVertexShaderConstantI", dev_SetVSConstI}, // 96
            {"GetVertexShaderConstantI", com_ok4},      // 97
            {"SetVertexShaderConstantB", dev_SetVSConstB}, // 98
            {"GetVertexShaderConstantB", com_ok4},      // 99
            {"SetStreamSource", dev_SetStreamSource},   // 100
            {"GetStreamSource", dev_GetStreamSource},   // 101
            {"SetStreamSourceFreq", com_ok3},           // 102
            {"GetStreamSourceFreq", com_ok3},           // 103
            {"SetIndices", dev_SetIndices},             // 104
            {"GetIndices", dev_GetIndices},             // 105
            {"CreatePixelShader", dev_CreatePixelShader}, // 106
            {"SetPixelShader", dev_SetPixelShader},     // 107
            {"GetPixelShader", dev_GetPixelShader},     // 108
            {"SetPixelShaderConstantF", dev_SetPSConstF}, // 109
            {"GetPixelShaderConstantF", dev_GetPSConstF}, // 110
            {"SetPixelShaderConstantI", dev_SetPSConstI}, // 111
            {"GetPixelShaderConstantI", com_ok4},       // 112
            {"SetPixelShaderConstantB", dev_SetPSConstB}, // 113
            {"GetPixelShaderConstantB", com_ok4},       // 114
            {"DrawRectPatch", com_ok4},                 // 115
            {"DrawTriPatch", com_ok4},                  // 116
            {"DeletePatch", com_ok2},                   // 117
            {"CreateQuery", dev_CreateQuery},           // 118
        };
        g_vt_dev = build_com_vtable("IDirect3DDevice9", m);
    }
    return g_vt_dev;
}

// --- IDirect3D9 Methods ---
struct D3D9Mode { uint32_t w, h, hz; };
static const std::vector<D3D9Mode>& get_adapter_modes() {
    static std::vector<D3D9Mode> modes;
    if (!modes.empty()) return modes;
    std::vector<std::pair<uint32_t, uint32_t>> res_list;
    auto add_res = [&](uint32_t w, uint32_t h) {
        for (const auto& p : res_list) {
            if (p.first == w && p.second == h) return;
        }
        res_list.push_back({w, h});
    };
    uint32_t tw = 1920, th = 1080;
    d3d9_get_target_resolution(tw, th);
    add_res(tw, th);
    static const std::pair<uint32_t, uint32_t> kStdRes[] = {
        {3840, 2160}, {3456, 2234}, {3024, 1964}, {2560, 1600}, {2560, 1440},
        {1920, 1200}, {1920, 1080}, {1600, 900}, {1280, 720}, {1024, 768}, {800, 600}
    };
    for (const auto& [w, h] : kStdRes) add_res(w, h);
    std::vector<uint32_t> rates;
    auto add_rate = [&](uint32_t r) {
        if (r > 0 && std::find(rates.begin(), rates.end(), r) == rates.end()) rates.push_back(r);
    };
    add_rate(d3d9_get_config_refresh_hz());
    add_rate(d3d9_get_display_refresh_hz());
    add_rate(120u);
    add_rate(60u);
    for (uint32_t r : rates) {
        for (const auto& [w, h] : res_list) modes.push_back({w, h, r});
    }
    return modes;
}

static void d3d9_GetAdapterCount(CpuCtx* ctx) { ret_stdcall(ctx, 1, 1); }
static void d3d9_GetAdapterIdentifier(CpuCtx* ctx) {
    uint32_t id = stack_arg(ctx, 3);
    if (id) {
        std::memset(MEM_PTR(id), 0, 1080);
        guest_write_cstr(id + 0, 512, "AppleMetalD3D9");
        guest_write_cstr(id + 512, 512, "Apple Silicon Metal GPU");
        guest_write_cstr(id + 1024, 32, "\\\\.\\DISPLAY1");
        MEM32(id + 1064) = 0x10DEu; // VendorId
        MEM32(id + 1068) = 0x1000u; // DeviceId
    }
    ret_stdcall(ctx, 4, 0);
}
static void d3d9_GetAdapterModeCount(CpuCtx* ctx) {
    uint32_t fmt = stack_arg(ctx, 2);
    uint32_t cnt = (fmt == D3DFMT_X8R8G8B8 || fmt == D3DFMT_A8R8G8B8) ? (uint32_t)get_adapter_modes().size() : 0u;
    ret_stdcall(ctx, 3, cnt);
}
static void d3d9_EnumAdapterModes(CpuCtx* ctx) {
    uint32_t fmt = stack_arg(ctx, 2), idx = stack_arg(ctx, 3), out = stack_arg(ctx, 4);
    const auto& modes = get_adapter_modes();
    if (idx < modes.size() && out) {
        MEM32(out + 0) = modes[idx].w; MEM32(out + 4) = modes[idx].h;
        MEM32(out + 8) = modes[idx].hz; MEM32(out + 12) = fmt;
        ret_stdcall(ctx, 5, 0);
    } else {
        ret_stdcall(ctx, 5, 0x8876086Cu);
    }
}
static void d3d9_GetAdapterDisplayMode(CpuCtx* ctx) {
    uint32_t out = stack_arg(ctx, 2);
    uint32_t tw = 1920, th = 1080;
    d3d9_get_target_resolution(tw, th);
    uint32_t hz = d3d9_get_config_refresh_hz();
    if (out) { MEM32(out)=tw; MEM32(out+4)=th; MEM32(out+8)=hz; MEM32(out+12)=D3DFMT_X8R8G8B8; }
    ret_stdcall(ctx, 3, 0);
}
static void d3d9_CheckDeviceFormat(CpuCtx* ctx) {
    uint32_t fmt = stack_arg(ctx, 6);
    // Reject obscure FOURCCs if needed, accept standard + DXT + float + depth
    bool ok = (fmt != D3DFMT_UNKNOWN);
    ret_stdcall(ctx, 7, ok ? 0u : 0x8876086Au);
}
static void d3d9_CheckMultiSample(CpuCtx* ctx) {
    uint32_t ms = stack_arg(ctx, 5), q = stack_arg(ctx, 6);
    if (q) MEM32(q) = 1;
    ret_stdcall(ctx, 7, (ms <= 4) ? 0u : 0x8876086Au);
}
static void d3d9_GetDeviceCaps(CpuCtx* ctx) { fill_caps9(stack_arg(ctx, 3)); ret_stdcall(ctx, 4, 0); }
static void d3d9_GetAdapterMonitor(CpuCtx* ctx) { ret_stdcall(ctx, 2, 0x00010001u); }

static void d3d9_CreateDevice(CpuCtx* ctx) {
    uint32_t d3d9_va = stack_arg(ctx, 0);
    uint32_t pp_va = stack_arg(ctx, 5);
    uint32_t out_pp = stack_arg(ctx, 6);

    uint32_t w = 1280, h = 720;
    uint32_t windowed = 1u;
    uint32_t present_interval = 0u;
    if (pp_va) {
        uint32_t pw = MEM32(pp_va + 0), ph = MEM32(pp_va + 4);
        windowed = MEM32(pp_va + 32);
        present_interval = MEM32(pp_va + 52);
        if (pw >= 320 && pw <= 7680) w = pw;
        if (ph >= 240 && ph <= 4320) h = ph;
    }
    bool want_vsync = d3d9_want_vsync(present_interval);

    win32_ensure_window((int)w, (int)h, "Santa Claus in Trouble HD (Apple Silicon Metal)", (windowed == 0u) ? 1 : 0);
#if !(defined(TARGET_OS_IOS) && TARGET_OS_IOS)
    if (windowed == 0u) {
        [NSApp activateIgnoringOtherApps:YES];
    }
#endif

    D3D9Device* dev = new D3D9Device();
    dev->d3d9_com_va = d3d9_va;
    dev->bb_width = w;
    dev->bb_height = h;
    d3d9_update_ui_metrics(w, h);
    dev->vp_w = (float)w;
    dev->vp_h = (float)h;
    dev->mtl_dev = g_shared_mtl_dev ? g_shared_mtl_dev : MTLCreateSystemDefaultDevice();
    g_shared_mtl_dev = dev->mtl_dev;
    dev->mtl_queue = [dev->mtl_dev newCommandQueue];
    g_active_d3d9_dev = dev;
    d3d9_init_binary_archive(dev);
    for (int i = 0; i < 3; i++) {
        dev->ring_buf[i] = [dev->mtl_dev newBufferWithLength:D3D9Device::kRingSize options:MTLResourceStorageModeShared];
    }
    dev->inflight_sem = dispatch_semaphore_create(3);

#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    if (void* raw_layer = ios_get_metal_layer()) {
        CAMetalLayer* layer = (__bridge CAMetalLayer*)raw_layer;
        dev->metal_layer = layer;
        dev->layer_w = w;
        dev->layer_h = h;
        id<MTLDevice> mdev = dev->mtl_dev;
        CGFloat scale = ios_get_screen_scale();
        dispatch_block_t cfg = ^{
            layer.device = mdev;
            layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
            CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            if (srgb) { layer.colorspace = srgb; CGColorSpaceRelease(srgb); }
            layer.opaque = YES;
            layer.framebufferOnly = YES;
            layer.maximumDrawableCount = 3;
            layer.contentsScale = scale;
            layer.drawableSize = CGSizeMake(w, h);
        };
        if ([NSThread isMainThread]) cfg();
        else dispatch_sync(dispatch_get_main_queue(), cfg);
        ios_metal_layer_ready();
    }
#else
    if (g_sdl_metal_view) {
        dev->metal_layer = (__bridge CAMetalLayer*)SDL_Metal_GetLayer(g_sdl_metal_view);
        dev->metal_layer.device = dev->mtl_dev;
        dev->metal_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (srgb) { dev->metal_layer.colorspace = srgb; CGColorSpaceRelease(srgb); }
        dev->metal_layer.framebufferOnly = (std::getenv("SCIT_CAPTURE_DIR") == nullptr) ? YES : NO;
        dev->metal_layer.maximumDrawableCount = 3;
        dev->metal_layer.displaySyncEnabled = want_vsync ? YES : NO;
        if ([NSScreen mainScreen]) {
            dev->metal_layer.contentsScale = [NSScreen mainScreen].backingScaleFactor;
        }
        dev->metal_layer.drawableSize = CGSizeMake(w, h);
        dev->layer_w = w;
        dev->layer_h = h;
    }
#endif

    // Default render states
    dev->render_states[7]   = 1; // ZENABLE
    dev->render_states[14]  = 1; // ZWRITEENABLE
    dev->render_states[19]  = 2; // SRCBLEND = ONE
    dev->render_states[20]  = 1; // DESTBLEND = ZERO
    dev->render_states[22]  = 3; // CULLMODE = CCW
    dev->render_states[23]  = 4; // ZFUNC = LESSEQUAL
    dev->render_states[168] = 0xFu; // COLORWRITEENABLE = RGBA
    dev->render_states[171] = 1; // BLENDOP = ADD

    dev->backbuffer = make_surface_obj(dev, nullptr, w, h, D3DFMT_A8R8G8B8, 0, 0, true, false, nil);

    MTLTextureDescriptor* dsd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:w height:h mipmapped:NO];
    dsd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    dsd.storageMode = MTLStorageModePrivate;
    id<MTLTexture> ds_tex = [dev->mtl_dev newTextureWithDescriptor:dsd];
    dev->default_ds = make_surface_obj(dev, nullptr, w, h, D3DFMT_D24S8, 0, 0, false, true, ds_tex);

    dev->rt[0] = dev->backbuffer;
    dev->ds    = dev->default_ds;

    dev_init_fallbacks(dev);

    dev->com_va = alloc_com_object(ensure_dev_vtable(), dev);
    if (out_pp) MEM32(out_pp) = dev->com_va;
    g_d3d9_device_created = true;

    std::printf("[d3d9_metal] Created Metal D3D9 Device (%ux%u @ %uHz, display=%uHz, fullscreen=%s, vsync=%s, GPU: %s) -> 0x%08X\n",
                w, h, d3d9_get_config_refresh_hz(), d3d9_get_display_refresh_hz(),
                (windowed == 0u) ? "on" : "off",
                want_vsync ? "on" : "off",
                dev->mtl_dev ? [[dev->mtl_dev name] UTF8String] : "none", dev->com_va);
    ret_stdcall(ctx, 7, 0);
}

static void d3d9_Direct3DCreate9(CpuCtx* ctx) {
    if (!g_vt_d3d9) {
        g_vt_d3d9 = build_com_vtable("IDirect3D9", {
            {"QueryInterface", com_qi},
            {"AddRef", com_addref},
            {"Release", com_release},
            {"RegisterSoftwareDevice", com_ok2},
            {"GetAdapterCount", d3d9_GetAdapterCount},
            {"GetAdapterIdentifier", d3d9_GetAdapterIdentifier},
            {"GetAdapterModeCount", d3d9_GetAdapterModeCount},
            {"EnumAdapterModes", d3d9_EnumAdapterModes},
            {"GetAdapterDisplayMode", d3d9_GetAdapterDisplayMode},
            {"CheckDeviceType", com_ok6},
            {"CheckDeviceFormat", d3d9_CheckDeviceFormat},
            {"CheckDeviceMultiSampleType", d3d9_CheckMultiSample},
            {"CheckDepthStencilMatch", com_ok6},
            {"CheckDeviceFormatConversion", com_ok5},
            {"GetDeviceCaps", d3d9_GetDeviceCaps},
            {"GetAdapterMonitor", d3d9_GetAdapterMonitor},
            {"CreateDevice", d3d9_CreateDevice},
        });
    }
    uint32_t obj = alloc_com_object(g_vt_d3d9, nullptr);
    std::printf("[d3d9_metal] Direct3DCreate9 -> 0x%08X\n", obj);
    ret_stdcall(ctx, 1, obj);
}

static void d3d9_PERF_Begin(CpuCtx* ctx) { ret_stdcall(ctx, 2, 0); }
static void d3d9_PERF_End(CpuCtx* ctx)   { ret_stdcall(ctx, 0, 0); }

static RecompFn g_orig_cinterface_reset  = nullptr;
static RecompFn g_orig_uidesktop_render  = nullptr;
static RecompFn g_orig_loading_flush     = nullptr;

// Hook CInterface::OnDeviceReset (0x004127D0, this = CInterface + 0x4C):
// Sets UIDesktop's layout rectangle to the virtual UI dimensions and applies UIRenderer's built-in
// scaleX/scaleY before all HUD/menu screens are constructed (both at launch and on Options resolution changes).
static void hook_cinterface_on_device_reset(CpuCtx* ctx) {
    if (ctx->ecx >= 0x4Cu) {
        uint32_t desktop = ctx->ecx - 0x4Cu;
        MEM16(desktop + 0x0Cu) = 0u;
        MEM16(desktop + 0x0Eu) = 0u;
        MEM16(desktop + 0x10u) = (uint16_t)g_ui_w;
        MEM16(desktop + 0x12u) = (uint16_t)g_ui_h;
        uint32_t renderer = MEM32(desktop + 0x270u);
        if (renderer) {
            MEMF32(renderer + 0x38u) = g_ui_scale_x;
            MEMF32(renderer + 0x3Cu) = g_ui_scale_y;
        }
        std::printf("[d3d9_metal] UI scaling: UIDesktop %ux%u -> %ux%u (scale %.3fx%.3f)\n",
                    g_ui_w, g_ui_h, g_ui_bb_w, g_ui_bb_h, g_ui_scale_x, g_ui_scale_y);
    }
    g_orig_cinterface_reset(ctx);
}

// Hook UIDesktop::Render (0x00407590): ensure UIRenderer carries the active UI scale each frame.
static void hook_uidesktop_render(CpuCtx* ctx) {
    if (ctx->ecx && ((MEM32(ctx->ecx + 0xB8u) >> 9) & 1u) == 0u) {
        uint32_t desktop = MEM32(ctx->ecx + 0xA4u);
        uint32_t renderer = desktop ? MEM32(desktop + 0x270u) : 0u;
        if (renderer) {
            MEMF32(renderer + 0x38u) = g_ui_scale_x;
            MEMF32(renderer + 0x3Cu) = g_ui_scale_y;
        }
    }
    g_orig_uidesktop_render(ctx);
}

// Hook LoadingScreen::Flush (0x00426EE0): loading screen builds quads in raw backbuffer pixels,
// so temporarily use 1.0x scale during its flush and restore UI scaling right after.
static void hook_loadingscreen_flush(CpuCtx* ctx) {
    uint32_t desktop = ctx->ecx ? MEM32(ctx->ecx + 0x2Cu) : 0u;
    uint32_t renderer = desktop ? MEM32(desktop + 0x270u) : 0u;
    float prev_sx = g_ui_scale_x, prev_sy = g_ui_scale_y;
    if (renderer) {
        prev_sx = MEMF32(renderer + 0x38u);
        prev_sy = MEMF32(renderer + 0x3Cu);
        MEMF32(renderer + 0x38u) = 1.0f;
        MEMF32(renderer + 0x3Cu) = 1.0f;
    }
    g_orig_loading_flush(ctx);
    if (renderer) {
        MEMF32(renderer + 0x38u) = prev_sx;
        MEMF32(renderer + 0x3Cu) = prev_sy;
    }
}

void register_d3d9_stubs() {
    register_import("d3d9.dll", "Direct3DCreate9",    d3d9_Direct3DCreate9);
    register_import("d3d9.dll", "D3DPERF_BeginEvent", d3d9_PERF_Begin);
    register_import("d3d9.dll", "D3DPERF_EndEvent",   d3d9_PERF_End);

    // Install HiDPI/Retina UI scaling hooks into the guest indirect-call table
    bool h1 = thunk_hook_guest_fn(0x004127D0u, hook_cinterface_on_device_reset, &g_orig_cinterface_reset);
    bool h2 = thunk_hook_guest_fn(0x00407590u, hook_uidesktop_render,           &g_orig_uidesktop_render);
    bool h3 = thunk_hook_guest_fn(0x00426EE0u, hook_loadingscreen_flush,        &g_orig_loading_flush);
    if (!h1 || !h2 || !h3) {
        std::fprintf(stderr, "[d3d9_metal] Warning: failed to hook UI scaling entry points (%d/%d/%d)\n", h1, h2, h3);
    }
}
