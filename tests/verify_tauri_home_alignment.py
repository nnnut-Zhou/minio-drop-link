#!/usr/bin/env python3
"""Read actual owned native compositor crops for Home copy/clear alignment."""
from pathlib import Path
import sys
from verify_tauri_drawer_motion import png

def measure(path, n, theme):
    w,h,ch,rows=png(path.read_bytes())
    s=(w-12)/232
    assert .9<=s<=2.1, f'{path.name}: compact extent not credible'
    bg=245 if theme=='light' else 43
    def ink(x,y):
        r,g,b=rows[y][x*ch:x*ch+3]
        l=(r*299+g*587+b*114)/1000
        return (bg-l>55) if theme=='light' else (l-bg>55)
    x0=max(0,round(w-6-45*s));x1=min(w,round(w-6-13*s))
    groups=[]
    for y in range(round(6+145*s),min(h,round(h-6-9*s))):
        points=[(x,y) for x in range(x0,x1) if ink(x,y)]
        if not points: continue
        if not groups or y-groups[-1][-1][1]>max(2,round(2*s)):
            groups.append([])
        groups[-1].extend(points)
    boxes=[]
    for p in groups:
        xs,ys=zip(*p); a,b,c,d=min(xs),min(ys),max(xs),max(ys)
        if 5*s<=c-a+1<=15*s and 5*s<=d-b+1<=15*s:
            boxes.append(((a+c+1)/2,(b+d+1)/2))
    assert (len(boxes)==n+1 if n<56 else len(boxes)>=5), f'{path.name}: icon groups {boxes}'
    clear=boxes[-1]; copies=boxes[:-1]
    # 1-DIP shell stroke + 10-DIP common rail + 15-DIP half control.
    right_inset=(w-6-clear[0])/s
    assert abs(right_inset-26)<=3, f'{path.name}: footer is not on the common outer rail ({right_inset:.2f} DIP)'
    assert abs(clear[1]-(h-6-28*s))<=3*s, f'{path.name}: clear glyph not in footer {clear}'
    delta=max(abs(x-clear[0])/s for x,_ in copies)
    assert delta<=2.0, f'{path.name}: copy/clear center offset {delta:.2f} DIP'
    print(f'{path.name}: {len(copies)} copy glyphs, max x offset {delta:.2f} DIP')
    return (clear[0]-6)/s

root=Path(sys.argv[1]);centers=[]
for theme in ('light','dark'):
    for n in (1,2,56):
        centers.append(measure(root/f'home-align-{n}-{theme}.png',n,theme))
    centers.append(measure(root/f'home-align-56-{theme}-scrolled.png',56,theme))
assert max(centers)-min(centers)<=2.0, 'clear center changed after scrolling or when scrollbar appears'

def panel(path):
    w,h,ch,rows=png(path.read_bytes()); scale=(w-12)/232
    points=[]
    for y in range(round(6+49*scale),min(h,round(6+99*scale))):
        for x in list(range(round(6+4*scale),round(6+21*scale)))+list(range(round(w-6-21*scale),round(w-6-4*scale))):
            r,g,b=rows[y][x*ch:x*ch+3]
            if b-r>12 and b-g>15 and 80<g<210: points.append((x,y))
    left=[p for p in points if p[0]<w/2];right=[p for p in points if p[0]>w/2]
    assert left and right, f'{path.name}: no colored panel edge'
    a=min(x for x,y in left);b=max(x for x,y in right)
    c=min(y for x,y in left);d=min(y for x,y in right)
    assert abs(a-(w-1-b))<=2*scale, f'{path.name}: panel is not centered'
    return (a/scale,b/scale,c/scale,d/scale)
for theme in ('light','dark'):
    q=panel(root/f'page-align-template-popup-{theme}.png')
    p=panel(root/f'page-align-progress-{theme}.png')
    assert max(abs(a-b) for a,b in zip(q,p))<=2, f'{theme}: popup and progress rails differ'
    print(f'{theme}: actual centered panel edges and top match')
