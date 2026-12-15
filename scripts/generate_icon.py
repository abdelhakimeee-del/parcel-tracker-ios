#!/usr/bin/env python3
"""Generate a 1024x1024 app icon (teal rounded square, white parcel) as PNG, stdlib only."""
import struct, zlib, math, os

S = 1024
rows = []
for y in range(S):
    row = bytearray()
    for x in range(S):
        # teal gradient background
        t = (x + y) / (2 * S)
        r = int(0 + 20 * t); g = int(150 - 40 * t); b = int(160 - 20 * t)
        # parcel box: centered square with lid line and tape cross
        cx, cy = S / 2, S / 2
        half = 300
        if abs(x - cx) < half and abs(y - cy) < half:
            r, g, b = 255, 255, 255
            if abs(x - cx) < 46 or abs(y - (cy - half + 130)) < 46:
                r, g, b = 0, 150, 160
        row += bytes((r, g, b))
    rows.append(b"\x00" + bytes(row))
raw = b"".join(rows)

def chunk(tag, data):
    c = struct.pack(">I", len(data)) + tag + data
    return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

png = (b"\x89PNG\r\n\x1a\n"
       + chunk(b"IHDR", struct.pack(">IIBBBBB", S, S, 8, 2, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(raw, 6))
       + chunk(b"IEND", b""))
out = os.path.join(os.path.dirname(__file__), "..", "ParcelTracker",
                   "Assets.xcassets", "AppIcon.appiconset", "icon-1024.png")
with open(out, "wb") as f:
    f.write(png)
print("wrote", out, len(png), "bytes")
