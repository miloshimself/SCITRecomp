#!/usr/bin/env python3
"""Extract the highest-resolution RT_ICON from a Windows PE32 executable and build a macOS .icns."""
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib


def rva_to_off(sections, rva):
    for va, vsize, rptr, rsz in sections:
        if va <= rva < va + max(vsize, rsz):
            return rptr + (rva - va)
    return None


def decode_dib_to_rgba_png_bytes(dib):
    hdr_sz, w, h2, planes, bpp = struct.unpack_from("<IiiHH", dib, 0)
    h = abs(h2) // 2
    if w <= 0 or h <= 0 or bpp not in (24, 32):
        return None

    xor_stride = ((w * bpp + 31) // 32) * 4
    and_stride = ((w + 31) // 32) * 4
    xor_off = hdr_sz
    and_off = xor_off + xor_stride * h
    has_and = (and_off + and_stride * h) <= len(dib)

    rows = []
    for y_top in range(h):
        # DIB rows are bottom-up
        y = (h - 1 - y_top) if h2 > 0 else y_top
        row = bytearray(w * 4)
        base = xor_off + y * xor_stride
        abase = and_off + y * and_stride
        for x in range(w):
            if bpp == 32:
                b, g, r, a = dib[base + x * 4 : base + x * 4 + 4]
            else:
                b, g, r = dib[base + x * 3 : base + x * 3 + 3]
                if has_and:
                    mask_bit = (dib[abase + (x >> 3)] >> (7 - (x & 7))) & 1
                    a = 0 if mask_bit else 255
                else:
                    a = 255
            row[x * 4 : x * 4 + 4] = bytes((r, g, b, a))
        rows.append(bytes(row))

    def chunk(tag, payload):
        crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", crc)

    raw = b"".join(b"\x00" + row for row in rows)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)  # 8-bit RGBA
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw, 9))
        + chunk(b"IEND", b"")
    )
    return (w, h, png)


def extract_icon_pngs_by_size(exe_path):
    with open(exe_path, "rb") as f:
        data = f.read()

    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        return {}
    nsec = struct.unpack_from("<H", data, pe + 6)[0]
    optsz = struct.unpack_from("<H", data, pe + 20)[0]
    opt = pe + 24
    rsrc_rva, rsrc_sz = struct.unpack_from("<II", data, opt + 96 + 2 * 8)
    if not rsrc_rva or not rsrc_sz:
        return {}

    sec_off = opt + optsz
    sections = []
    for i in range(nsec):
        sh = sec_off + i * 40
        vsize, va, rsz, rptr = struct.unpack_from("<IIII", data, sh + 8)
        sections.append((va, vsize, rptr, rsz))

    rsrc_base = rva_to_off(sections, rsrc_rva)
    if rsrc_base is None:
        return {}

    def walk_dir(dir_off):
        named, id_cnt = struct.unpack_from("<HH", data, dir_off + 12)
        entries = []
        pos = dir_off + 16
        for _ in range(named + id_cnt):
            name_or_id, sub = struct.unpack_from("<II", data, pos)
            pos += 8
            entries.append((name_or_id, sub))
        return entries

    icon_blobs = []
    for tid, tsub in walk_dir(rsrc_base):
        if tid != 3 or not (tsub & 0x80000000):
            continue
        for iid, isub in walk_dir(rsrc_base + (tsub & 0x7FFFFFFF)):
            if not (isub & 0x80000000):
                continue
            for lid, lsub in walk_dir(rsrc_base + (isub & 0x7FFFFFFF)):
                if lsub & 0x80000000:
                    continue
                data_rva, data_sz = struct.unpack_from("<II", data, rsrc_base + lsub)
                off = rva_to_off(sections, data_rva)
                if off is not None and off + data_sz <= len(data):
                    icon_blobs.append(data[off:off + data_sz])

    by_size = {}  # size -> (bpp, png_bytes)
    for b in icon_blobs:
        if b[:8] == b"\x89PNG\r\n\x1a\n" and len(b) >= 24:
            w, h = struct.unpack_from(">II", b, 16)
            if w == h and w > 0:
                prev = by_size.get(w)
                if prev is None or 64 > prev[0]:
                    by_size[w] = (64, b)
            continue
        if len(b) < 40:
            continue
        hdr_sz, w, h2, planes, bpp = struct.unpack_from("<IiiHH", b, 0)
        if hdr_sz < 40 or w <= 0 or h2 == 0 or bpp not in (24, 32):
            continue
        h = abs(h2) // 2
        if w != h:
            continue
        prev = by_size.get(w)
        if prev is None or bpp > prev[0]:
            decoded = decode_dib_to_rgba_png_bytes(b)
            if decoded is not None:
                by_size[w] = (bpp, decoded[2])

    return {sz: png for sz, (_, png) in by_size.items()}


def write_icns(out_icns_path, pngs_by_size):
    # Standard macOS PNG-in-ICNS chunk types (exact Apple iconset sizes)
    icns_entries = [
        (b"icp4", 16),   # 16x16
        (b"icp5", 32),   # 32x32
        (b"ic07", 128),  # 128x128
        (b"ic08", 256),  # 256x256
        (b"ic09", 512),  # 512x512
        (b"ic10", 1024), # 512x512@2x
        (b"ic11", 32),   # 16x16@2x
        (b"ic12", 64),   # 32x32@2x
        (b"ic13", 256),  # 128x128@2x
        (b"ic14", 512),  # 256x256@2x
    ]
    toc_entries = []
    chunks = []
    for ostype, sz in icns_entries:
        png = pngs_by_size.get(sz)
        if png:
            chunk_len = 8 + len(png)
            toc_entries.append(ostype + struct.pack(">I", chunk_len))
            chunks.append(ostype + struct.pack(">I", chunk_len) + png)
    toc_body = b"".join(toc_entries)
    toc_chunk = b"TOC " + struct.pack(">I", 8 + len(toc_body)) + toc_body
    body = toc_chunk + b"".join(chunks)
    with open(out_icns_path, "wb") as f:
        f.write(b"icns" + struct.pack(">I", 8 + len(body)) + body)


def main():
    if len(sys.argv) < 3:
        print("Usage: extract_icon.py <SantaClausInTrouble.exe> <out.icns>", file=sys.stderr)
        sys.exit(1)

    exe_path, out_icns = sys.argv[1], sys.argv[2]
    pngs = extract_icon_pngs_by_size(exe_path)
    if not pngs:
        print("[icon] Warning: could not extract icon from PE", file=sys.stderr)
        sys.exit(1)

    tmp = tempfile.mkdtemp(prefix="scit_icon_")
    try:
        largest_sz = max(pngs.keys())
        base_png = os.path.join(tmp, "base.png")
        with open(base_png, "wb") as f:
            f.write(pngs[largest_sz])

        final_pngs = {}
        for sz in (16, 32, 64, 128, 256, 512, 1024):
            src = base_png
            if sz in pngs:
                src = os.path.join(tmp, f"native_{sz}.png")
                with open(src, "wb") as f:
                    f.write(pngs[sz])
            dst = os.path.join(tmp, f"icon_{sz}.png")
            subprocess.check_call(
                ["sips", "-s", "format", "png", "-z", str(sz), str(sz), src, "--out", dst],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            with open(dst, "rb") as f:
                final_pngs[sz] = f.read()

        write_icns(out_icns, final_pngs)
        print(f"[icon] Generated {out_icns} (native sizes from PE + scaled up to 1024x1024)")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
