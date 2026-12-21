#pragma once
#include "thunk_bridge.hpp"
#include "guest_mem.hpp"
#include "d3d9_shader_msl.hpp"
#include <cstdint>
#include <vector>
#include <string>

#ifdef __OBJC__
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#endif

// D3DFORMAT values we care about
enum {
    D3DFMT_UNKNOWN       = 0,
    D3DFMT_R8G8B8        = 20,
    D3DFMT_A8R8G8B8      = 21,
    D3DFMT_X8R8G8B8      = 22,
    D3DFMT_R5G6B5        = 23,
    D3DFMT_X1R5G5B5      = 24,
    D3DFMT_A1R5G5B5      = 25,
    D3DFMT_A4R4G4B4      = 26,
    D3DFMT_A8            = 28,
    D3DFMT_A2B10G10R10   = 31,
    D3DFMT_A8B8G8R8      = 32,
    D3DFMT_X8B8G8R8      = 33,
    D3DFMT_G16R16        = 34,
    D3DFMT_A2R10G10B10   = 35,
    D3DFMT_A16B16G16R16  = 36,
    D3DFMT_L8            = 50,
    D3DFMT_A8L8          = 51,
    D3DFMT_D16_LOCKABLE  = 70,
    D3DFMT_D32           = 71,
    D3DFMT_D24S8         = 75,
    D3DFMT_D24X8         = 77,
    D3DFMT_D16           = 80,
    D3DFMT_INDEX16       = 101,
    D3DFMT_INDEX32       = 102,
    D3DFMT_R16F          = 111,
    D3DFMT_G16R16F       = 112,
    D3DFMT_A16B16G16R16F = 113,
    D3DFMT_R32F          = 114,
    D3DFMT_G32R32F       = 115,
    D3DFMT_A32B32G32R32F = 116,
    D3DFMT_DXT1          = 0x31545844u,
    D3DFMT_DXT2          = 0x32545844u,
    D3DFMT_DXT3          = 0x33545844u,
    D3DFMT_DXT4          = 0x34545844u,
    D3DFMT_DXT5          = 0x35545844u,
    D3DFMT_INTZ          = 0x5A544E49u,
    D3DFMT_RAWZ          = 0x5A574152u,
    D3DFMT_NULL          = 0x4C4C554Eu,
};

struct D3D9Device;
struct D3D9Texture;

struct D3D9Surface {
    D3D9Device* dev = nullptr;
    D3D9Texture* parent_tex = nullptr;
    uint32_t mip_level = 0;
    uint32_t cube_face = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t format = D3DFMT_A8R8G8B8;
    bool is_backbuffer = false;
    bool is_depth = false;
    uint32_t guest_staging_va = 0;
    uint32_t staging_pitch = 0;
    uint32_t staging_size = 0;
    uint32_t com_va = 0;
#ifdef __OBJC__
    id<MTLTexture> mtl_tex = nil; // standalone RT/DS texture if parent_tex == nil
#else
    void* mtl_tex = nullptr;
#endif
};

struct D3D9Texture {
    D3D9Device* dev = nullptr;
    int kind = 0; // 0 = 2D, 1 = Cube, 2 = Volume
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t depth = 1;
    uint32_t levels = 1;
    uint32_t usage = 0;
    uint32_t format = D3DFMT_A8R8G8B8;
    uint32_t com_va = 0;
    std::vector<D3D9Surface*> surfaces; // [level] for 2D, [face * levels + level] for Cube
    // For Volume textures
    std::vector<uint32_t> vol_staging_va;
    std::vector<uint32_t> vol_staging_pitch;
    std::vector<uint32_t> vol_staging_slice;
#ifdef __OBJC__
    id<MTLTexture> mtl_tex = nil;
#else
    void* mtl_tex = nullptr;
#endif
};

// Shared helpers exposed by d3d9_metal.mm to d3dx9.mm
uint32_t d3d9_calc_pitch(uint32_t format, uint32_t width);
uint32_t d3d9_calc_surface_bytes(uint32_t format, uint32_t width, uint32_t height);
D3D9Texture* d3d9_create_texture_internal(D3D9Device* dev, int kind, uint32_t w, uint32_t h, uint32_t d, uint32_t levels, uint32_t usage, uint32_t fmt);
void d3d9_upload_surface_data(D3D9Surface* surf, const void* src, uint32_t src_pitch);
void d3d9_upload_volume_level(D3D9Texture* tex, uint32_t level, const void* src, uint32_t row_pitch, uint32_t slice_pitch);

#ifdef __OBJC__
// Optional Flying Sleigh mod render hooks (no-op fast path when mod is inactive)
void mods_sleigh_on_frame_begin();
void mods_sleigh_on_draw_indexed(id<MTLDevice> mtl_dev,
                                 id<MTLRenderCommandEncoder> enc,
                                 MTLPixelFormat color_fmt,
                                 MTLPixelFormat depth_fmt,
                                 uint32_t rt_w, uint32_t rt_h,
                                 uint32_t bb_w, uint32_t bb_h,
                                 bool has_depth,
                                 uint32_t vs_max_const_f,
                                 const float* vs_const_f,
                                 bool& out_state_clobbered);
#endif
