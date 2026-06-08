#!/usr/bin/env python3
"""Generate the extension's icon set — a purple rounded square with a white 'target' ring.
Pure stdlib (zlib + struct), no Pillow, so there's nothing to install. 2x2 supersampling
for cheap anti-aliasing.
"""
import math
import os
import struct
import zlib

OUT = os.path.join(os.path.dirname(__file__), "..", "extension", "icons")
SIZES = [16, 32, 48, 64, 96, 128, 256, 512]

ACCENT = (124, 92, 255)
WHITE = (255, 255, 255)


def in_rounded(px, py, size, r):
    if px < 0 or py < 0 or px > size or py > size:
        return False
    # corner circle checks
    for cx, cy in ((r, r), (size - r, r), (r, size - r), (size - r, size - r)):
        in_x = (cx == r and px < r) or (cx != r and px > size - r)
        in_y = (cy == r and py < r) or (cy != r and py > size - r)
        if in_x and in_y:
            return math.hypot(px - cx, py - cy) <= r
    return True


def color_at(px, py, size):
    r = 0.22 * size
    if not in_rounded(px, py, size, r):
        return (0, 0, 0, 0)
    cx = cy = size / 2.0
    d = math.hypot(px - cx, py - cy)
    ro, ri = 0.30 * size, 0.15 * size
    if ri <= d <= ro:
        return (WHITE[0], WHITE[1], WHITE[2], 255)
    return (ACCENT[0], ACCENT[1], ACCENT[2], 255)


def pixel(x, y, size):
    # 2x2 supersample
    acc = [0, 0, 0, 0]
    for sx in (0.25, 0.75):
        for sy in (0.25, 0.75):
            c = color_at(x + sx, y + sy, size)
            for i in range(4):
                acc[i] += c[i]
    return bytes(acc[i] // 4 for i in range(4))


def write_png(path, size):
    raw = bytearray()
    for y in range(size):
        raw.append(0)  # filter type 0 (None)
        for x in range(size):
            raw += pixel(x, y, size)

    def chunk(typ, data):
        body = typ + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    sig = b"\x89PNG\r\n\x1a\n"
    ihdr = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)  # 8-bit RGBA
    idat = zlib.compress(bytes(raw), 9)
    with open(path, "wb") as f:
        f.write(sig + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b""))


def main():
    os.makedirs(OUT, exist_ok=True)
    for s in SIZES:
        path = os.path.join(OUT, f"icon-{s}.png")
        write_png(path, s)
        print(f"wrote {os.path.relpath(path)} ({s}x{s})")


if __name__ == "__main__":
    main()
