#!/usr/bin/env python3
"""Generate the Composer Pro device icons (standard library only, no Pillow).

Draws a rounded blue tile with a white "hook" glyph: a ring (the webhook) over a down arrow
(the trigger). Output, at 96 DPI as Control4 expects:
    src/www/icons/device_sm.png   16 x 16
    src/www/icons/device_lg.png   32 x 32

Usage: python tools/mkicons.py   (the PNGs are committed; run only when the artwork changes)
"""

import math
import os
import struct
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "src", "www", "icons")

BG_TOP = (37, 99, 235)
BG_BOTTOM = (29, 78, 216)
FG = (255, 255, 255)


def png(path, w, h, pixels):
    raw = b"".join(b"\x00" + bytes(c for px in row for c in px) for row in pixels)

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ppm = 3780  # 96 DPI
    data = (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
            + chunk(b"pHYs", struct.pack(">IIB", ppm, ppm, 1))
            + chunk(b"IDAT", zlib.compress(raw, 9))
            + chunk(b"IEND", b""))
    with open(path, "wb") as f:
        f.write(data)


def coverage(fn, x, y, ss=4):
    """Fraction of the pixel (x, y) inside shape fn(u, v) using ss x ss supersampling."""
    hit = 0
    for i in range(ss):
        for j in range(ss):
            if fn(x + (i + 0.5) / ss, y + (j + 0.5) / ss):
                hit += 1
    return hit / (ss * ss)


def draw(size):
    s = size / 32.0
    r = 6 * s

    def tile(u, v):
        cx = min(max(u, r), size - r)
        cy = min(max(v, r), size - r)
        return (u - cx) ** 2 + (v - cy) ** 2 <= r * r

    ring_c, ring_ro, ring_ri = (16 * s, 11 * s), 6.5 * s, 3.5 * s

    def glyph(u, v):
        d = math.hypot(u - ring_c[0], v - ring_c[1])
        if ring_ri <= d <= ring_ro:
            return True
        if 14.5 * s <= u <= 17.5 * s and 16 * s <= v <= 22 * s:       # arrow shaft
            return True
        # arrow head: triangle apex at (16, 28), base y = 21 from x 10..22
        if 21 * s <= v <= 28 * s:
            half = (28 * s - v) * (6 / 7.0)
            return abs(u - 16 * s) <= half
        return False

    rows = []
    for y in range(size):
        row = []
        t = y / max(1, size - 1)
        bg = tuple(round(BG_TOP[k] + (BG_BOTTOM[k] - BG_TOP[k]) * t) for k in range(3))
        for x in range(size):
            a = coverage(tile, x, y)
            g = coverage(glyph, x, y)
            rgb = tuple(round(bg[k] * (1 - g) + FG[k] * g) for k in range(3))
            row.append(rgb + (round(255 * a),))
        rows.append(row)
    return rows


def main():
    os.makedirs(OUT, exist_ok=True)
    for name, size in (("device_sm.png", 16), ("device_lg.png", 32)):
        png(os.path.join(OUT, name), size, size, draw(size))
        print("wrote", os.path.join("src", "www", "icons", name))


if __name__ == "__main__":
    main()
