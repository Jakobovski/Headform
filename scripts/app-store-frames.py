from PIL import Image, ImageDraw, ImageFont, ImageFilter
import os
R=os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'docs', 'app-store', 'screenshots')
W,H=1320,2868
items=[('viewer','Scan yourself in 3D','Detailed, colored models\nyou can spin and zoom'),
       ('side','See every side','Profile, ears and hair,\nnot only the front'),
       ('side2','Your whole head','Move the phone all the way around\nto capture it all'),
       ('detail','Built on your iPhone','Tap once to build the 3D model.\nNo cloud, no waiting in line'),
       ('export','Print it. Share it.','STL, OBJ, USDZ, GLB and PLY\nin one tap'),
       ('library','Free and open source','No account, no cloud.\nYour scans stay on your phone')]
def font(sz,bold):
    for p in ['/System/Library/Fonts/SFNS.ttf','/System/Library/Fonts/Helvetica.ttc']:
        try:
            f=ImageFont.truetype(p,sz)
            try: f.set_variation_by_name('Bold' if bold else 'Regular')
            except Exception: pass
            return f
        except Exception: pass
for i,(n,t,s) in enumerate(items,1):
    bg=Image.new('RGB',(W,H)); d=ImageDraw.Draw(bg)
    for y in range(H):
        a=y/H; d.line([(0,y),(W,y)],fill=(int(18+20*a),int(22+10*a),int(48+40*a)))
    d.text((W/2,250),t,font=font(104,True),fill='white',anchor='mm')
    d.multiline_text((W/2,420),s,font=font(56,False),fill=(200,210,235),anchor='mm',align='center',spacing=18)
    shot=Image.open(f'{R}/raw/{n}.png').convert('RGB')
    sw=int(W*0.80); sh=int(shot.height*sw/shot.width)
    shot=shot.resize((sw,sh),Image.LANCZOS)
    m=Image.new('L',(sw,sh),0); ImageDraw.Draw(m).rounded_rectangle([0,0,sw,sh],radius=110,fill=255)
    x=(W-sw)//2; y=600
    sh_=Image.new('L',(W,H),0); ImageDraw.Draw(sh_).rounded_rectangle([x-6,y-6,x+sw+6,y+sh+6],radius=116,fill=255)
    border=Image.new('RGB',(W,H),(70,80,110)); bg.paste(border,(0,0),sh_)
    bg.paste(shot,(x,y),m)
    bg.save(f'{R}/{i}-{n}.png')
print('ok')
