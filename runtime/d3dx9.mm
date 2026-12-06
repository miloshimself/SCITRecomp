#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#include "d3d9_internal.hpp"
#include <cstdio>
#include <cstring>
#include <cmath>
#include <vector>
#include <algorithm>

// --- ID3DXBuffer COM object ---
struct D3DXBuf {
    uint32_t data_va = 0;
    uint32_t size = 0;
};
static uint32_t g_vt_d3dxbuf = 0;
static void d3dxbuf_qi(CpuCtx* ctx) { ret_stdcall(ctx, 3, 0x80004002u); }
static void d3dxbuf_addref(CpuCtx* ctx) { ret_stdcall(ctx, 1, 2); }
static void d3dxbuf_release(CpuCtx* ctx) { ret_stdcall(ctx, 1, 0); }
static void d3dxbuf_GetPtr(CpuCtx* ctx) {
    D3DXBuf* b = (D3DXBuf*)com_get_host_ptr(stack_arg(ctx, 0));
    ret_stdcall(ctx, 1, b ? b->data_va : 0u);
}
static void d3dxbuf_GetSize(CpuCtx* ctx) {
    D3DXBuf* b = (D3DXBuf*)com_get_host_ptr(stack_arg(ctx, 0));
    ret_stdcall(ctx, 1, b ? b->size : 0u);
}
static uint32_t make_d3dx_buffer(const void* data, uint32_t size) {
    if (!g_vt_d3dxbuf) {
        g_vt_d3dxbuf = build_com_vtable("ID3DXBuffer", {
            {"QI", d3dxbuf_qi}, {"AddRef", d3dxbuf_addref}, {"Release", d3dxbuf_release},
            {"GetBufferPointer", d3dxbuf_GetPtr}, {"GetBufferSize", d3dxbuf_GetSize},
        });
    }
    D3DXBuf* b = new D3DXBuf();
    b->size = size;
    b->data_va = guest_alloc(std::max(16u, size), 16, !(data && size));
    if (data && size) std::memcpy(MEM_PTR(b->data_va), data, size);
    return alloc_com_object(g_vt_d3dxbuf, b);
}

// --- DDS Parser ---
struct DdsInfo {
    bool valid = false;
    uint32_t width = 0, height = 0, depth = 1, mips = 1;
    uint32_t format = D3DFMT_A8R8G8B8;
    int kind = 0; // 0=2D, 1=Cube, 2=Volume
    size_t data_offset = 128;
};

static uint32_t rd32_le(const uint8_t* p) { uint32_t v; std::memcpy(&v, p, 4); return v; }

static DdsInfo parse_dds_header(const uint8_t* data, size_t len) {
    DdsInfo info;
    if (len < 128 || std::memcmp(data, "DDS ", 4) != 0) return info;
    const uint8_t* h = data + 4; // DDS_HEADER (124 bytes)
    info.height = rd32_le(h + 8);
    info.width  = rd32_le(h + 12);
    uint32_t depth = rd32_le(h + 20);
    uint32_t mips  = rd32_le(h + 24);
    info.depth = depth ? depth : 1;
    info.mips  = mips ? mips : 1;

    // DDS_PIXELFORMAT at h + 72
    uint32_t pf_flags  = rd32_le(h + 76);
    uint32_t pf_fourcc = rd32_le(h + 80);
    uint32_t pf_rgb_bits = rd32_le(h + 84);
    uint32_t pf_rmask  = rd32_le(h + 88);
    uint32_t pf_gmask  = rd32_le(h + 92);
    uint32_t pf_bmask  = rd32_le(h + 96);
    uint32_t pf_amask  = rd32_le(h + 100);

    uint32_t caps2 = rd32_le(h + 108);
    if (caps2 & 0x00000200u) info.kind = 1; // DDSCAPS2_CUBEMAP
    else if (caps2 & 0x00200000u) info.kind = 2; // DDSCAPS2_VOLUME
    else info.kind = 0;

    if (pf_flags & 0x4u) { // DDPF_FOURCC
        info.format = pf_fourcc;
        if (pf_fourcc == 111) info.format = D3DFMT_R16F;
        else if (pf_fourcc == 112) info.format = D3DFMT_G16R16F;
        else if (pf_fourcc == 113) info.format = D3DFMT_A16B16G16R16F;
        else if (pf_fourcc == 114) info.format = D3DFMT_R32F;
        else if (pf_fourcc == 115) info.format = D3DFMT_G32R32F;
        else if (pf_fourcc == 116) info.format = D3DFMT_A32B32G32R32F;
    } else if (pf_rgb_bits == 32) {
        if (pf_rmask == 0x000000FFu) info.format = pf_amask ? D3DFMT_A8B8G8R8 : D3DFMT_X8B8G8R8;
        else info.format = pf_amask ? D3DFMT_A8R8G8B8 : D3DFMT_X8R8G8B8;
    } else if (pf_rgb_bits == 24) {
        info.format = D3DFMT_R8G8B8;
    } else if (pf_rgb_bits == 16) {
        if (pf_amask == 0xF000u) info.format = D3DFMT_A4R4G4B4;
        else if (pf_amask == 0x8000u) info.format = D3DFMT_A1R5G5B5;
        else if (pf_gmask == 0x07E0u) info.format = D3DFMT_R5G6B5;
        else if (pf_flags & 0x20000u) info.format = D3DFMT_A8L8;
        else info.format = D3DFMT_R5G6B5;
    } else if (pf_rgb_bits == 8) {
        info.format = (pf_flags & 0x2u) ? D3DFMT_A8 : D3DFMT_L8;
    } else {
        info.format = D3DFMT_A8R8G8B8;
    }
    (void)pf_bmask;
    info.valid = (info.width > 0 && info.height > 0);
    return info;
}

// Fast header-only dimension probe via ImageIO (zero pixel decoding or bitmap allocation)
static bool probe_imageio_dimensions(const uint8_t* data, size_t len, uint32_t& out_w, uint32_t& out_h) {
    CFDataRef cfdata = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, data, (CFIndex)len, kCFAllocatorNull);
    if (!cfdata) return false;
    CGImageSourceRef src = CGImageSourceCreateWithData(cfdata, nullptr);
    CFRelease(cfdata);
    if (!src) return false;
    CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, 0, nullptr);
    CFRelease(src);
    if (!props) return false;
    CFNumberRef nw = (CFNumberRef)CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
    CFNumberRef nh = (CFNumberRef)CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
    int w = 0, h = 0;
    bool ok = (nw && nh &&
               CFNumberGetValue(nw, kCFNumberIntType, &w) &&
               CFNumberGetValue(nh, kCFNumberIntType, &h) &&
               w > 0 && h > 0);
    CFRelease(props);
    if (ok) { out_w = (uint32_t)w; out_h = (uint32_t)h; }
    return ok;
}

// Decode PNG/JPEG/BMP/TGA via macOS ImageIO into BGRA8
static bool decode_imageio_bgra(const uint8_t* data, size_t len, uint32_t& out_w, uint32_t& out_h, std::vector<uint8_t>& out_bgra) {
    CFDataRef cfdata = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, data, (CFIndex)len, kCFAllocatorNull);
    if (!cfdata) return false;
    CGImageSourceRef src = CGImageSourceCreateWithData(cfdata, nullptr);
    CFRelease(cfdata);
    if (!src) return false;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, nullptr);
    CFRelease(src);
    if (!img) return false;

    out_w = (uint32_t)CGImageGetWidth(img);
    out_h = (uint32_t)CGImageGetHeight(img);
    out_bgra.resize((size_t)out_w * out_h * 4);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo bi = kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst; // BGRA8
    CGContextRef ctx = CGBitmapContextCreate(out_bgra.data(), out_w, out_h, 8, out_w * 4, cs, bi);
    CGColorSpaceRelease(cs);
    if (ctx) {
        CGContextDrawImage(ctx, CGRectMake(0, 0, out_w, out_h), img);
        CGContextRelease(ctx);
    }
    CGImageRelease(img);
    return (ctx != nullptr);
}

// --- D3DX9 Exported Functions ---
static void d3dx_GetImageInfoFromFileInMemory(CpuCtx* ctx) {
    uint32_t data_va = stack_arg(ctx, 0);
    uint32_t data_sz = stack_arg(ctx, 1);
    uint32_t info_va = stack_arg(ctx, 2);
    if (!data_va || !data_sz || !info_va) { ret_stdcall(ctx, 3, 0x8876086Cu); return; }
    const uint8_t* p = (const uint8_t*)MEM_PTR(data_va);

    std::memset(MEM_PTR(info_va), 0, 28);
    DdsInfo dds = parse_dds_header(p, data_sz);
    if (dds.valid) {
        MEM32(info_va + 0)  = dds.width;
        MEM32(info_va + 4)  = dds.height;
        MEM32(info_va + 8)  = dds.depth;
        MEM32(info_va + 12) = dds.mips;
        MEM32(info_va + 16) = dds.format;
        MEM32(info_va + 20) = (dds.kind == 1) ? 5u : (dds.kind == 2) ? 4u : 3u; // D3DRTYPE
        MEM32(info_va + 24) = 4u; // D3DXIFF_DDS
        ret_stdcall(ctx, 3, 0);
        return;
    }

    uint32_t w = 0, h = 0;
    if (probe_imageio_dimensions(p, data_sz, w, h)) {
        MEM32(info_va + 0)  = w;
        MEM32(info_va + 4)  = h;
        MEM32(info_va + 8)  = 1;
        MEM32(info_va + 12) = 1;
        MEM32(info_va + 16) = D3DFMT_A8R8G8B8;
        MEM32(info_va + 20) = 3u; // D3DRTYPE_TEXTURE
        MEM32(info_va + 24) = 3u; // PNG
        ret_stdcall(ctx, 3, 0);
        return;
    }
    ret_stdcall(ctx, 3, 0x88760B59u); // D3DXERR_INVALIDDATA
}

static void fill_image_info_if_requested(uint32_t info_va, uint32_t w, uint32_t h, uint32_t d, uint32_t mips, uint32_t fmt, int kind) {
    if (!info_va) return;
    MEM32(info_va + 0) = w; MEM32(info_va + 4) = h; MEM32(info_va + 8) = d;
    MEM32(info_va + 12) = mips; MEM32(info_va + 16) = fmt;
    MEM32(info_va + 20) = (kind == 1) ? 5u : (kind == 2) ? 4u : 3u;
    MEM32(info_va + 24) = 4u;
}

static void d3dx_CreateTextureFromFileInMemoryEx(CpuCtx* ctx) {
    // 15 args: dev(0), data(1), sz(2), w(3), h(4), mips(5), usage(6), fmt(7), pool(8), filter(9), mipfilter(10), colorkey(11), srcinfo(12), pal(13), out_tex(14)
    D3D9Device* dev  = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t data_va = stack_arg(ctx, 1);
    uint32_t data_sz = stack_arg(ctx, 2);
    uint32_t req_mips = stack_arg(ctx, 5);
    uint32_t usage    = stack_arg(ctx, 6);
    uint32_t src_info = stack_arg(ctx, 12);
    uint32_t out_pp   = stack_arg(ctx, 14);
    const uint8_t* p  = (const uint8_t*)MEM_PTR(data_va);

    DdsInfo dds = parse_dds_header(p, data_sz);
    if (dds.valid) {
        uint32_t levels = (req_mips == 0 || req_mips == 0xFFFFFFFFu) ? dds.mips : std::min(req_mips, dds.mips);
        D3D9Texture* tex = d3d9_create_texture_internal(dev, 0, dds.width, dds.height, 1, levels, usage, dds.format);
        size_t off = dds.data_offset;
        for (uint32_t lv = 0; lv < tex->levels && lv < tex->surfaces.size(); lv++) {
            uint32_t lw = std::max(1u, dds.width >> lv);
            uint32_t lh = std::max(1u, dds.height >> lv);
            uint32_t pitch = d3d9_calc_pitch(dds.format, lw);
            uint32_t bytes = d3d9_calc_surface_bytes(dds.format, lw, lh);
            if (off + bytes <= data_sz) {
                d3d9_upload_surface_data(tex->surfaces[lv], p + off, pitch);
            }
            off += bytes;
        }
        fill_image_info_if_requested(src_info, dds.width, dds.height, 1, dds.mips, dds.format, 0);
        if (out_pp) MEM32(out_pp) = tex->com_va;
        ret_stdcall(ctx, 15, 0);
        return;
    }

    uint32_t w = 0, h = 0; std::vector<uint8_t> bgra;
    if (decode_imageio_bgra(p, data_sz, w, h, bgra)) {
        D3D9Texture* tex = d3d9_create_texture_internal(dev, 0, w, h, 1, 1, usage, D3DFMT_A8R8G8B8);
        d3d9_upload_surface_data(tex->surfaces[0], bgra.data(), w * 4);
        fill_image_info_if_requested(src_info, w, h, 1, 1, D3DFMT_A8R8G8B8, 0);
        if (out_pp) MEM32(out_pp) = tex->com_va;
        ret_stdcall(ctx, 15, 0);
        return;
    }
    ret_stdcall(ctx, 15, 0x88760B59u);
}

static void d3dx_CreateCubeTextureFromFileInMemoryEx(CpuCtx* ctx) {
    // 14 args: dev(0), data(1), sz(2), size(3), mips(4), usage(5), fmt(6), pool(7), filter(8), mipfilter(9), colorkey(10), srcinfo(11), pal(12), out_tex(13)
    D3D9Device* dev  = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t data_va = stack_arg(ctx, 1);
    uint32_t data_sz = stack_arg(ctx, 2);
    uint32_t usage   = stack_arg(ctx, 5);
    uint32_t src_info = stack_arg(ctx, 11);
    uint32_t out_pp  = stack_arg(ctx, 13);
    const uint8_t* p = (const uint8_t*)MEM_PTR(data_va);

    DdsInfo dds = parse_dds_header(p, data_sz);
    if (dds.valid) {
        D3D9Texture* tex = d3d9_create_texture_internal(dev, 1, dds.width, dds.width, 1, dds.mips, usage, dds.format);
        size_t off = dds.data_offset;
        for (uint32_t face = 0; face < 6; face++) {
            for (uint32_t lv = 0; lv < tex->levels; lv++) {
                uint32_t lw = std::max(1u, dds.width >> lv);
                uint32_t pitch = d3d9_calc_pitch(dds.format, lw);
                uint32_t bytes = d3d9_calc_surface_bytes(dds.format, lw, lw);
                size_t idx = face * tex->levels + lv;
                if (idx < tex->surfaces.size() && off + bytes <= data_sz) {
                    d3d9_upload_surface_data(tex->surfaces[idx], p + off, pitch);
                }
                off += bytes;
            }
        }
        fill_image_info_if_requested(src_info, dds.width, dds.height, 1, dds.mips, dds.format, 1);
        if (out_pp) MEM32(out_pp) = tex->com_va;
        ret_stdcall(ctx, 14, 0);
        return;
    }
    ret_stdcall(ctx, 14, 0x88760B59u);
}

static void d3dx_CreateVolumeTextureFromFileInMemoryEx(CpuCtx* ctx) {
    // 16 args: dev(0), data(1), sz(2), w(3), h(4), d(5), mips(6), usage(7), fmt(8), pool(9), filter(10), mipfilter(11), colorkey(12), srcinfo(13), pal(14), out_tex(15)
    D3D9Device* dev  = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t data_va = stack_arg(ctx, 1);
    uint32_t data_sz = stack_arg(ctx, 2);
    uint32_t usage   = stack_arg(ctx, 7);
    uint32_t src_info = stack_arg(ctx, 13);
    uint32_t out_pp  = stack_arg(ctx, 15);
    const uint8_t* p = (const uint8_t*)MEM_PTR(data_va);

    DdsInfo dds = parse_dds_header(p, data_sz);
    if (dds.valid) {
        D3D9Texture* tex = d3d9_create_texture_internal(dev, 2, dds.width, dds.height, dds.depth, dds.mips, usage, dds.format);
        size_t off = dds.data_offset;
        for (uint32_t lv = 0; lv < tex->levels; lv++) {
            uint32_t lw = std::max(1u, dds.width >> lv);
            uint32_t lh = std::max(1u, dds.height >> lv);
            uint32_t ld = std::max(1u, dds.depth >> lv);
            uint32_t pitch = d3d9_calc_pitch(dds.format, lw);
            uint32_t slice = d3d9_calc_surface_bytes(dds.format, lw, lh);
            uint32_t bytes = slice * ld;
            if (off + bytes <= data_sz) {
                d3d9_upload_volume_level(tex, lv, p + off, pitch, slice);
            }
            off += bytes;
        }
        fill_image_info_if_requested(src_info, dds.width, dds.height, dds.depth, dds.mips, dds.format, 2);
        if (out_pp) MEM32(out_pp) = tex->com_va;
        ret_stdcall(ctx, 16, 0);
        return;
    }
    ret_stdcall(ctx, 16, 0x88760B59u);
}

static void d3dx_CreateTexture(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    D3D9Texture* t = d3d9_create_texture_internal(dev, 0, stack_arg(ctx, 1), stack_arg(ctx, 2), 1, stack_arg(ctx, 3), stack_arg(ctx, 4), stack_arg(ctx, 5));
    uint32_t pp = stack_arg(ctx, 7);
    if (pp) MEM32(pp) = t->com_va;
    ret_stdcall(ctx, 8, 0);
}
static void d3dx_CreateCubeTexture(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t edge = stack_arg(ctx, 1);
    D3D9Texture* t = d3d9_create_texture_internal(dev, 1, edge, edge, 1, stack_arg(ctx, 2), stack_arg(ctx, 3), stack_arg(ctx, 4));
    uint32_t pp = stack_arg(ctx, 6);
    if (pp) MEM32(pp) = t->com_va;
    ret_stdcall(ctx, 7, 0);
}
static void d3dx_CreateVolumeTexture(CpuCtx* ctx) {
    D3D9Device* dev = (D3D9Device*)com_get_host_ptr(stack_arg(ctx, 0));
    D3D9Texture* t = d3d9_create_texture_internal(dev, 2, stack_arg(ctx, 1), stack_arg(ctx, 2), stack_arg(ctx, 3), stack_arg(ctx, 4), stack_arg(ctx, 5), stack_arg(ctx, 6));
    uint32_t pp = stack_arg(ctx, 8);
    if (pp) MEM32(pp) = t->com_va;
    ret_stdcall(ctx, 9, 0);
}

static void d3dx_LoadSurfaceFromFileInMemory(CpuCtx* ctx) {
    // 10 args: dst_surf(0), dst_pal(1), dst_rect(2), src_data(3), src_sz(4), src_rect(5), filter(6), ck(7), src_info(8) -- wait: 9 args!
    D3D9Surface* dst = (D3D9Surface*)com_get_host_ptr(stack_arg(ctx, 0));
    uint32_t data_va = stack_arg(ctx, 3);
    uint32_t data_sz = stack_arg(ctx, 4);
    uint32_t src_info = stack_arg(ctx, 8);
    const uint8_t* p = (const uint8_t*)MEM_PTR(data_va);
    DdsInfo dds = parse_dds_header(p, data_sz);
    if (dds.valid && dst) {
        d3d9_upload_surface_data(dst, p + dds.data_offset, d3d9_calc_pitch(dds.format, dds.width));
        fill_image_info_if_requested(src_info, dds.width, dds.height, 1, dds.mips, dds.format, 0);
        ret_stdcall(ctx, 9, 0);
        return;
    }
    uint32_t w = 0, h = 0; std::vector<uint8_t> bgra;
    if (dst && decode_imageio_bgra(p, data_sz, w, h, bgra)) {
        d3d9_upload_surface_data(dst, bgra.data(), w * 4);
        fill_image_info_if_requested(src_info, w, h, 1, 1, D3DFMT_A8R8G8B8, 0);
        ret_stdcall(ctx, 9, 0);
        return;
    }
    ret_stdcall(ctx, 9, 0);
}

static void d3dx_LoadSurfaceFromSurface(CpuCtx* ctx) { ret_stdcall(ctx, 8, 0); }
static void d3dx_SaveSurfaceToFileInMemory(CpuCtx* ctx) {
    uint32_t pp = stack_arg(ctx, 0);
    if (pp) MEM32(pp) = make_d3dx_buffer(nullptr, 64);
    ret_stdcall(ctx, 5, 0);
}
static void d3dx_SaveTextureToFileInMemory(CpuCtx* ctx) {
    uint32_t pp = stack_arg(ctx, 0);
    if (pp) MEM32(pp) = make_d3dx_buffer(nullptr, 64);
    ret_stdcall(ctx, 4, 0);
}

// IEEE-754 float16 <-> float32
static uint16_t f32_to_f16(float f) {
    uint32_t x; std::memcpy(&x, &f, 4);
    uint32_t sign = (x >> 16) & 0x8000u;
    int exp = (int)((x >> 23) & 0xFFu) - 127 + 15;
    uint32_t mant = (x >> 13) & 0x3FFu;
    if (exp <= 0) return (uint16_t)sign;
    if (exp >= 31) return (uint16_t)(sign | 0x7C00u);
    return (uint16_t)(sign | ((uint32_t)exp << 10) | mant);
}
static float f16_to_f32(uint16_t h) {
    uint32_t sign = (uint32_t)(h & 0x8000u) << 16;
    uint32_t exp  = (h >> 10) & 0x1Fu;
    uint32_t mant = h & 0x3FFu;
    uint32_t x;
    if (exp == 0) x = sign;
    else if (exp == 31) x = sign | 0x7F800000u | (mant << 13);
    else x = sign | ((exp + 127 - 15) << 23) | (mant << 13);
    float f; std::memcpy(&f, &x, 4);
    return f;
}

static void d3dx_Float32To16Array(CpuCtx* ctx) {
    uint32_t dst = stack_arg(ctx, 0), src = stack_arg(ctx, 1), n = stack_arg(ctx, 2);
    for (uint32_t i = 0; i < n; i++) MEM16(dst + i * 2) = f32_to_f16(MEMF32(src + i * 4));
    ret_stdcall(ctx, 3, dst);
}
static void d3dx_Float16To32Array(CpuCtx* ctx) {
    uint32_t dst = stack_arg(ctx, 0), src = stack_arg(ctx, 1), n = stack_arg(ctx, 2);
    for (uint32_t i = 0; i < n; i++) MEMF32(dst + i * 4) = f16_to_f32(MEM16(src + i * 2));
    ret_stdcall(ctx, 3, dst);
}
static void d3dx_PlaneFromPointNormal(CpuCtx* ctx) {
    uint32_t out = stack_arg(ctx, 0), pt = stack_arg(ctx, 1), nm = stack_arg(ctx, 2);
    float nx = MEMF32(nm), ny = MEMF32(nm + 4), nz = MEMF32(nm + 8);
    float px = MEMF32(pt), py = MEMF32(pt + 4), pz = MEMF32(pt + 8);
    MEMF32(out + 0) = nx; MEMF32(out + 4) = ny; MEMF32(out + 8) = nz;
    MEMF32(out + 12) = -(nx * px + ny * py + nz * pz);
    ret_stdcall(ctx, 3, out);
}

static void d3dx_AssembleShader(CpuCtx* ctx) {
    // 7 args: pSrcData(0), SrcDataLen(1), pDefines(2), pInclude(3), Flags(4), ppShader(5), ppErrorMsgs(6)
    uint32_t src_va = stack_arg(ctx, 0);
    uint32_t src_len = stack_arg(ctx, 1);
    uint32_t pp = stack_arg(ctx, 5);
    uint32_t pp_err = stack_arg(ctx, 6);
    if (pp_err) MEM32(pp_err) = 0;

    if (src_va && src_len > 0) {
        std::vector<uint32_t> tokens;
        std::string err;
        if (assemble_d3d9_shader_text((const char*)MEM_PTR(src_va), src_len, tokens, err)) {
            if (pp) MEM32(pp) = make_d3dx_buffer(tokens.data(), (uint32_t)(tokens.size() * 4));
            ret_stdcall(ctx, 7, 0);
            return;
        }
        std::fprintf(stderr, "[d3dx9] D3DXAssembleShader failed: %s\n", err.c_str());
        if (pp_err) MEM32(pp_err) = make_d3dx_buffer(err.c_str(), (uint32_t)err.size() + 1);
        ret_stdcall(ctx, 7, 0x88760B59u);
        return;
    }
    ret_stdcall(ctx, 7, 0x8876086Cu);
}
static void d3dx_CreateMesh(CpuCtx* ctx)   { ret_stdcall(ctx, 6, 0x80004001u); }
static void d3dx_SimplifyMesh(CpuCtx* ctx) { ret_stdcall(ctx, 7, 0x80004001u); }

void register_d3dx9_stubs() {
    #define X(name) register_import("d3dx9_43.dll", "D3DX" #name, d3dx_##name)
    X(AssembleShader);
    X(CreateCubeTexture);
    X(CreateCubeTextureFromFileInMemoryEx);
    X(CreateMesh);
    X(CreateTexture);
    X(CreateTextureFromFileInMemoryEx);
    X(CreateVolumeTexture);
    X(CreateVolumeTextureFromFileInMemoryEx);
    X(Float16To32Array);
    X(Float32To16Array);
    X(GetImageInfoFromFileInMemory);
    X(LoadSurfaceFromFileInMemory);
    X(LoadSurfaceFromSurface);
    X(PlaneFromPointNormal);
    X(SaveSurfaceToFileInMemory);
    X(SaveTextureToFileInMemory);
    X(SimplifyMesh);
    #undef X
}
