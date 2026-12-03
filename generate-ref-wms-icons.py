#!/usr/bin/env python3
# Render the same geometric logo as the SVG into PNG, with antialiasing.
# Python standard library only; no downloaded dependencies.
import math, struct, zlib, pathlib
BG=(8,37,75)
FACES=[[[255,255,255],[[50,15],[69,26],[50,37],[31,26]]],[[184,215,244],[[31,26],[50,37],[50,58],[31,47]]],[[220,239,255],[[50,37],[69,26],[69,47],[50,58]]],[[188,232,255],[[33,48],[50,58],[33,68],[16,58]]],[[101,191,241],[[16,58],[33,68],[33,89],[16,79]]],[[54,163,225],[[33,68],[50,58],[50,79],[33,89]]],[[79,169,248],[[67,48],[84,58],[67,68],[50,58]]],[[19,129,216],[[50,58],[67,68],[67,89],[50,79]]],[[8,98,185],[[67,68],[84,58],[84,79],[67,89]]]]
def inside(x,y,pts):
    return all((b[0]-a[0])*(y-a[1])-(b[1]-a[1])*(x-a[0])>=0 for a,b in zip(pts,pts[1:]+pts[:1])) or all((b[0]-a[0])*(y-a[1])-(b[1]-a[1])*(x-a[0])<=0 for a,b in zip(pts,pts[1:]+pts[:1]))
def pixel(x,y):
    x=(x-5)/.9; y=(y-1)/.9
    for color,pts in reversed(FACES):
        if inside(x,y,pts):
            for a,b in zip(pts,pts[1:]+pts[:1]):
                dx=b[0]-a[0];dy=b[1]-a[1]
                t=max(0,min(1,((x-a[0])*dx+(y-a[1])*dy)/(dx*dx+dy*dy)))
                if (x-a[0]-t*dx)**2+(y-a[1]-t*dy)**2<.8**2:return BG
            return color
    return BG
def chunk(tag,data):
    return struct.pack('>I',len(data))+tag+data+struct.pack('>I',zlib.crc32(tag+data)&0xffffffff)
def render(n,path):
    rows=[]
    # Supersampling near polygon boundaries; 2x samples at launcher size.
    for y in range(n):
        row=bytearray([0])
        for x in range(n):
            colors=[pixel((x+u)*100/n,(y+v)*100/n) for u,v in ((.25,.25),(.75,.25),(.25,.75),(.75,.75))]
            row.extend(round(sum(c[k] for c in colors)/4) for k in range(3))
        rows.append(row)
    path.write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',n,n,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b''.join(rows),9))+chunk(b'IEND',b''))
if __name__=='__main__':
    import sys
    target=pathlib.Path(sys.argv[1]);target.mkdir(parents=True,exist_ok=True)
    for n in (192,512):render(n,target/f'ref-wms-{n}.png')
