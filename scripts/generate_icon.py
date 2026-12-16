#!/usr/bin/env python3
"""Generate 1024x1024 app icons (stdlib only): Parcel Tracker + Melodia."""
import struct, zlib, os, math

S = 1024

def write_png(path, pixel):
    rows = []
    for y in range(S):
        row = bytearray()
        for x in range(S):
            row += bytes(pixel(x, y))
        rows.append(b"\x00" + bytes(row))
    raw = b"".join(rows)
    def chunk(tag, data):
        c = struct.pack(">I", len(data)) + tag + data
        return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", struct.pack(">IIBBBBB", S, S, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(raw, 6))
           + chunk(b"IEND", b""))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(png)
    print("wrote", path, len(png), "bytes")

def parcel_pixel(x, y):
    t = (x + y) / (2 * S)
    r = int(0 + 20 * t); g = int(150 - 40 * t); b = int(160 - 20 * t)
    cx, cy, half = S / 2, S / 2, 300
    if abs(x - cx) < half and abs(y - cy) < half:
        r, g, b = 255, 255, 255
        if abs(x - cx) < 46 or abs(y - (cy - half + 130)) < 46:
            r, g, b = 0, 150, 160
    return (r, g, b)

def melodia_pixel(x, y):
    # pink -> purple diagonal gradient (original Melodia identity)
    t = (x + y) / (2 * S)
    r = int(250 - 110 * t); g = int(45 + 20 * t); b = int(72 + 150 * t)
    # white music note: two note heads (ellipses), stems, beam
    def ellipse(cx, cy, rx, ry):
        return ((x - cx) / rx) ** 2 + ((y - cy) / ry) ** 2 <= 1
    note = False
    if ellipse(380, 730, 105, 80) or ellipse(690, 660, 105, 80):
        note = True
    if 455 <= x <= 500 and 300 <= y <= 730:   # left stem
        note = True
    if 765 <= x <= 810 and 235 <= y <= 660:   # right stem
        note = True
    # slanted beam between stem tops
    if 455 <= x <= 810:
        top = 300 - (x - 455) * (65 / 355)
        if top <= y <= top + 95:
            note = True
    if note:
        return (255, 255, 255)
    return (r, g, b)

base = os.path.join(os.path.dirname(__file__), "..")
write_png(os.path.join(base, "ParcelTracker", "Assets.xcassets",
                       "AppIcon.appiconset", "icon-1024.png"), parcel_pixel)
write_png(os.path.join(base, "Melodia", "Assets.xcassets",
                       "AppIcon.appiconset", "icon-1024.png"), melodia_pixel)
