import math, numpy as np
from PIL import Image, ImageDraw, ImageFilter
S=2048
yy,xx=np.mgrid[0:S,0:S].astype(np.float32)/S
d=np.sqrt((xx-0.5)**2+(yy-0.40)**2)
c0=np.array([52,34,120]); c1=np.array([9,8,26])
t=np.clip(d/0.78,0,1)[...,None]**1.2
bgarr=(c0*(1-t)+c1*t).astype(np.uint8)
bg=Image.fromarray(bgarr,'RGB').convert('RGBA')
def g(x,y,cx,cy,sx,sy): return math.exp(-(((x-cx)/sx)**2+((y-cy)/sy)**2))
def h(x,y):
    e=1-(x/0.72)**2-((y+0.05)/1.0)**2
    if e<=0: return 0.0
    base=math.sqrt(e)
    v=base
    v+=0.32*g(x,y,0,-0.02,0.07,0.30)          # nose bridge/ridge
    v+=0.22*g(x,y,0,-0.25,0.11,0.09)          # nose tip
    v-=0.22*g(x,y,-0.27,0.15,0.14,0.08)       # eye sockets
    v-=0.22*g(x,y, 0.27,0.15,0.14,0.08)
    v+=0.12*g(x,y,0,0.33,0.45,0.06)           # brow
    v+=0.16*g(x,y,0,-0.50,0.20,0.06)          # lips
    v-=0.05*g(x,y,0,-0.62,0.16,0.04)
    v+=0.14*g(x,y,0,-0.80,0.24,0.09)          # chin
    v+=0.08*g(x,y,-0.38,-0.25,0.15,0.15)+0.08*g(x,y,0.38,-0.25,0.15,0.15)  # cheeks
    return max(v,0)*min(1,e*6)
rows=24
img=bg.copy()
amp=0.36
glowL=Image.new('RGBA',(S,S),(0,0,0,0))
lineL=[]
def P(x,y): return (S/2 + x*S*0.42, S*0.50 - y*S*0.36)
a=np.array([64,226,208]); b=np.array([236,96,255])
for i in range(rows+1):
    y=1.15-2.35*i/rows
    pts=[]
    for k in range(321):
        x=-1.1+2.2*k/320
        hv=h(x,y)
        pts.append(P(x, y+amp*hv))
    tcol=i/rows
    c=tuple(int(v) for v in (b*(1-tcol)+a*tcol))
    # occlusion: fill below line with background
    poly=pts+[(pts[-1][0],S),(pts[0][0],S)]
    m=Image.new('L',(S,S),0); ImageDraw.Draw(m).polygon(poly,fill=255)
    img.paste(bg,(0,0),m)
    # clear glow under it too
    glowL.paste((0,0,0,0),(0,0,S,S),m)
    # line width/brightness grows where the face is
    L=Image.new('RGBA',(S,S),(0,0,0,0)); dl=ImageDraw.Draw(L)
    for p,q,k in zip(pts,pts[1:],range(320)):
        x=-1.1+2.2*k/320
        on=h(x,y)>0
        fade=max(0.0,1-abs(x)/1.05)**0.8
        dl.line([p,q],fill=c+((255,) if on else (int(110*fade),)),width=19 if on else 9)
    img=Image.alpha_composite(img,L)
    glowL=Image.alpha_composite(glowL,L)
glow=glowL.filter(ImageFilter.GaussianBlur(22))
out=Image.alpha_composite(img,glow)
out=out.convert('RGB').resize((1024,1024),Image.LANCZOS)
import sys; out.save(sys.argv[1] if len(sys.argv) > 1 else 'AppIcon-1024.png')
