#!/usr/bin/env python3
"""GTA IV texture dictionaries (.wtd, RSC5 type 8): list and extract as PNG.

  wtd.py list FILE.wtd                 names, sizes, formats
  wtd.py png FILE.wtd NAME OUT.png     one texture (its top mip) as a PNG

Reads DXT1/DXT3/DXT5 and A8R8G8B8 textures. Needs numpy and Pillow.
"""
import struct
import sys
import zlib

import numpy as np

RSC_MAGIC = 0x05435352


def _sizes(flags):
    virt = (flags & 0x7FF) << (((flags >> 11) & 0xF) + 8)
    phys = ((flags >> 15) & 0x7FF) << (((flags >> 26) & 0xF) + 8)
    return virt, phys


class Texture:
    def __init__(self, name, width, height, fmt, levels, stride, data):
        self.name, self.width, self.height = name, width, height
        self.fmt, self.levels, self.stride, self.data = fmt, levels, stride, data


def parse(blob):
    """The textures of a .wtd file's bytes (with its RSC header)."""
    magic, _, flags = struct.unpack_from("<III", blob)
    if magic != RSC_MAGIC:
        raise ValueError("not an RSC5 resource")
    virt, _ = _sizes(flags)
    raw = zlib.decompress(blob[12:])
    V, P = raw[:virt], raw[virt:]

    def u32(o):
        return struct.unpack_from("<I", V, o)[0]

    def voff(p):
        return p & 0x0FFFFFFF

    tex_ptrs = voff(u32(0x18))
    count = struct.unpack_from("<H", V, 0x1C)[0]
    out = []
    for i in range(count):
        t = voff(u32(tex_ptrs + 4 * i))
        np_ = voff(u32(t + 0x14))
        name = V[np_:V.index(b"\0", np_)].decode("latin-1")
        name = name.split("/")[-1].rsplit(".", 1)[0].lower()
        w, h = struct.unpack_from("<HH", V, t + 0x1C)
        fmt = V[t + 0x20:t + 0x24]
        stride = struct.unpack_from("<H", V, t + 0x24)[0]
        levels = V[t + 0x27]
        data = P[voff(u32(t + 0x48)):]
        out.append(Texture(name, w, h, fmt, levels, stride, data))
    return out


def _rgb565(c):
    r = ((c >> 11) & 31) * 255 // 31
    g = ((c >> 5) & 63) * 255 // 63
    b = (c & 31) * 255 // 31
    return np.stack([r, g, b], axis=-1).astype(np.int32)


def _color_blocks(blk, dxt1):
    """blk: (n, 8) uint8 colour halves. Returns (n, 16, 4) RGBA."""
    c0 = blk[:, 0].astype(np.int32) | (blk[:, 1].astype(np.int32) << 8)
    c1 = blk[:, 2].astype(np.int32) | (blk[:, 3].astype(np.int32) << 8)
    p0, p1 = _rgb565(c0), _rgb565(c1)
    four = (c0 > c1) | (not dxt1)
    p2 = np.where(four[:, None], (2 * p0 + p1) // 3, (p0 + p1) // 2)
    p3 = np.where(four[:, None], (p0 + 2 * p1) // 3, 0)
    pal = np.stack([p0, p1, p2, p3], axis=1)  # (n, 4, 3)
    alpha = np.full((len(blk), 4), 255, np.int32)
    if dxt1:
        alpha[:, 3] = np.where(four, 255, 0)
    bits = blk[:, 4:8].astype(np.uint32)
    idx = bits[:, 0] | (bits[:, 1] << 8) | (bits[:, 2] << 16) | (bits[:, 3] << 24)
    sel = np.stack([(idx >> (2 * k)) & 3 for k in range(16)], axis=1)  # (n, 16)
    rgb = np.take_along_axis(pal, sel[:, :, None].repeat(3, axis=2), axis=1)
    a = np.take_along_axis(alpha, sel, axis=1)
    return np.concatenate([rgb, a[:, :, None]], axis=2)


def _alpha_dxt5(blk):
    a0, a1 = blk[:, 0].astype(np.int32), blk[:, 1].astype(np.int32)
    pal = np.zeros((len(blk), 8), np.int32)
    pal[:, 0], pal[:, 1] = a0, a1
    for k in range(1, 7):
        eight = (k * a1 + (7 - k) * a0) // 7
        six = (k * a1 + (5 - k) * a0) // 5 if k < 5 else 0
        pal[:, k + 1] = np.where(a0 > a1, eight, six)
    pal[:, 6] = np.where(a0 > a1, pal[:, 6], 0)
    pal[:, 7] = np.where(a0 > a1, pal[:, 7], 255)
    bits = np.zeros(len(blk), np.uint64)
    for k in range(6):
        bits |= blk[:, 2 + k].astype(np.uint64) << np.uint64(8 * k)
    sel = np.stack([((bits >> np.uint64(3 * k)) & np.uint64(7)).astype(np.int64) for k in range(16)], axis=1)
    return np.take_along_axis(pal, sel, axis=1)


def decode(t):
    """RGBA uint8 array (h, w, 4) of the top mip."""
    w, h = t.width, t.height
    if t.fmt in (b"DXT1", b"DXT3", b"DXT5"):
        bs = 8 if t.fmt == b"DXT1" else 16
        bw, bh = max(1, (w + 3) // 4), max(1, (h + 3) // 4)
        n = bw * bh
        blk = np.frombuffer(t.data[:n * bs], np.uint8).reshape(n, bs)
        if t.fmt == b"DXT1":
            px = _color_blocks(blk, True)
        else:
            px = _color_blocks(blk[:, 8:], False)
            if t.fmt == b"DXT3":
                a = np.unpackbits(blk[:, :8], axis=1, bitorder="little").reshape(n, 16, 4)
                a = (a * (1 << np.arange(4))).sum(axis=2) * 17
            else:
                a = _alpha_dxt5(blk[:, :8])
            px[:, :, 3] = a
        img = px.reshape(bh, bw, 4, 4, 4).transpose(0, 2, 1, 3, 4).reshape(bh * 4, bw * 4, 4)
        return img[:h, :w].astype(np.uint8)
    if t.fmt == b"\x15\x00\x00\x00":  # A8R8G8B8 (BGRA in memory)
        a = np.frombuffer(t.data[:t.stride * h], np.uint8).reshape(h, t.stride)[:, :w * 4]
        a = a.reshape(h, w, 4)
        return a[:, :, [2, 1, 0, 3]].copy()
    raise ValueError(f"format {t.fmt!r} not supported")


def save_png(t, path):
    from PIL import Image
    Image.fromarray(decode(t), "RGBA").save(path)


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "list":
        for t in parse(open(sys.argv[2], "rb").read()):
            print(f"{t.name}\t{t.width}x{t.height}\t{t.fmt!r}\tlevels {t.levels}")
    elif len(sys.argv) == 5 and sys.argv[1] == "png":
        ts = {t.name: t for t in parse(open(sys.argv[2], "rb").read())}
        t = ts.get(sys.argv[3].lower()) or sys.exit(f"wtd.py: no {sys.argv[3]}")
        save_png(t, sys.argv[4])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
