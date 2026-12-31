#!/usr/bin/env python3
"""Original Sonora icon: red-pink gradient, white waveform bars in a ring. Stdlib only."""
import struct, zlib, math, os
S=1024
rows=[]
for y in range(S):
    row=bytearray()
    for x in range(S):
        t=(x+y)/(2*S)
        r=int(250-60*t); g=int(45+10*t); b=int(72+70*t)
        cx,cy=S/2,S/2
        d=math.hypot(x-cx,y-cy)
        # white ring
        if 330 < d < 372:
            r,g,b=255,255,255
        # waveform bars
        bars=[(-210,120),(-140,220),(-70,320),(0,420),(70,320),(140,220),(210,120)]
        for bx,bh in bars:
            if abs(x-(cx+bx))<26 and abs(y-cy)<bh/2:
                r,g,b=255,255,255
        row+=bytes((r,g,b))
    rows.append(b"\x00"+bytes(row))
raw=b"".join(rows)
def chunk(tag,data):
    return struct.pack(">I",len(data))+tag+data+struct.pack(">I",zlib.crc32(tag+data)&0xFFFFFFFF)
png=(b"\x89PNG\r\n\x1a\n"+chunk(b"IHDR",struct.pack(">IIBBBBB",S,S,8,2,0,0,0))
     +chunk(b"IDAT",zlib.compress(raw,6))+chunk(b"IEND",b""))
out=os.path.join(os.path.dirname(__file__),"..","Sonora","Assets.xcassets","AppIcon.appiconset","icon-1024.png")
os.makedirs(os.path.dirname(out),exist_ok=True)
open(out,"wb").write(png)
print("wrote",out,len(png))
