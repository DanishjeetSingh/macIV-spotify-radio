#!/usr/bin/env python3
"""Takes the wheels' icons out of your own GTA IV (nothing is shipped):

  extract_icons.py GAME_DATA_DIR OUT_DIR

  weapon icons   pc/models/cdimages/weapons.img, each w_*.wtd's "icon"
                 (and the episodes' weapons_e*.img), saved as w_*.png
  fist, throw    pc/textures/hud.wtd: fist_icon.png, throw_icon.png
  radio logos    pc/textures/radio_hud_colored(_eflc).wtd: *_col.png

The game's archives are encrypted with the key in GTAIV.exe (found by its
SHA-1). Needs numpy and Pillow (wtd.py).
"""
import ctypes
import hashlib
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import wtd  # noqa: E402

MAGIC = 0xA94E2A52
KEY_SHA1 = bytes.fromhex("DEA375EF1E6EF2223A1221C2C575C47BF17EFA5E")
_key = None


def find_key(game):
    global _key
    d = open(os.path.join(game, "GTAIV.exe"), "rb").read()
    for i in range(0, len(d) - 32, 4):
        if hashlib.sha1(d[i:i + 32]).digest() == KEY_SHA1:
            _key = d[i:i + 32]
            return
    sys.exit("extract_icons.py: no archive key in GTAIV.exe")


def decrypt(data):
    n = len(data) // 16 * 16
    cc = ctypes.CDLL("/usr/lib/system/libcommonCrypto.dylib")
    buf = ctypes.create_string_buffer(bytes(data[:n]), n)
    out = ctypes.create_string_buffer(n)
    moved = ctypes.c_size_t()
    for _ in range(16):
        cc.CCCrypt(1, 0, 2, _key, 32, None, buf, ctypes.c_size_t(n), out, ctypes.c_size_t(n), ctypes.byref(moved))
        ctypes.memmove(buf, out, n)
    return buf.raw + bytes(data[n:])


def img_entries(path):
    """{name: bytes} of an IMG v3 archive's .wtd files."""
    with open(path, "rb") as f:
        head = f.read(20)
        enc = struct.unpack_from("<I", head)[0] != MAGIC
        if enc:
            head = decrypt(head[:16]) + head[16:]
        magic, version, count, table_size, _, _ = struct.unpack("<IIIIHH", head)
        if magic != MAGIC or version != 3:
            return {}
        table = f.read(table_size)
        if enc:
            table = decrypt(table)
        names = table[count * 16:].split(b"\0")
        out = {}
        for i in range(count):
            _, _, offset, blocks, padding = struct.unpack_from("<IIIHH", table, i * 16)
            name = names[i].decode("latin-1").lower()
            if name.endswith(".wtd"):
                f.seek(offset * 2048)
                out[name] = f.read(blocks * 2048 - (padding & 0x7FF))
        return out


def save(tex, path):
    try:
        if tex.name.endswith("_col"):
            # The colour radio logos have no alpha (DXT1 on black): black goes
            # transparent, so they sit on the wheel's tiles like the HUD's.
            import numpy as np
            from PIL import Image
            px = wtd.decode(tex).astype(np.float32)
            a = np.clip(px[:, :, :3].max(axis=2) / 40.0, 0, 1)
            px[:, :, 3] = a * 255
            Image.fromarray(px.astype(np.uint8), "RGBA").save(path)
        else:
            wtd.save_png(tex, path)
        return True
    except Exception as e:  # an odd format: that icon is drawn as text instead
        print(f"  skipped {os.path.basename(path)}: {e}")
        return False


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    game, out = sys.argv[1], sys.argv[2]
    os.makedirs(out, exist_ok=True)
    find_key(game)
    n = 0
    # The episodes' weapons first, so GTA IV's own win where both have one.
    imgs = []
    for ep in ("TBoGT", "TLAD", ""):
        d = os.path.join(game, ep, "pc/models/cdimages")
        if os.path.isdir(d):
            imgs += sorted(os.path.join(d, f) for f in os.listdir(d) if f.lower().startswith("weapons"))
    for p in imgs:
        for name, blob in img_entries(p).items():
            try:
                texs = {t.name: t for t in wtd.parse(blob)}
            except Exception:
                continue
            if "icon" in texs:
                n += save(texs["icon"], os.path.join(out, name[:-4] + ".png"))
    for wtd_name, wanted in (("pc/textures/hud.wtd", ("fist_icon", "throw_icon", "dropgrenade_icon")),
                             ("pc/textures/radio_hud_colored.wtd", None),
                             ("pc/textures/radio_hud_colored_eflc.wtd", None)):
        p = os.path.join(game, wtd_name)
        if not os.path.exists(p):
            continue
        for t in wtd.parse(open(p, "rb").read()):
            if wanted is None or t.name in wanted:
                n += save(t, os.path.join(out, t.name + ".png"))
    print(f"{n} icons in {out}")


if __name__ == "__main__":
    main()
