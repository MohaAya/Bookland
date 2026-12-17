import io, numpy as np, pikepdf, random
from PIL import Image, ImageDraw, ImageFont, ImageFilter
from reportlab.pdfgen import canvas
from reportlab.lib.utils import ImageReader
from pikepdf import Name, Dictionary, Array
rng=np.random.default_rng(1)
def photo(w,h,seed=0):
    r=np.random.default_rng(seed); im=np.zeros((h,w,3),np.float32)
    for s in (4,16,64,256):
        n=Image.fromarray(r.integers(0,255,(max(2,h//(1600//s)),max(2,w//(1600//s)),3),dtype=np.uint8)).resize((w,h),3)
        im+=np.asarray(n,np.float32)*{4:.5,16:.28,64:.14,256:.08}[s]
    return Image.fromarray(np.clip(im+r.normal(0,2.5,im.shape),0,255).astype(np.uint8))
def jpg(im,q): b=io.BytesIO(); im.save(b,'JPEG',quality=q); return b.getvalue()
font=ImageFont.truetype('/System/Library/Fonts/Supplemental/Times New Roman.ttf',46)
words="circular economy supply chain critical raw materials recovery decision ecosystem network value retention market volatility policy".split()
def scan(seed,color=False):
    r=random.Random(seed); im=Image.new('RGB',(2480,3508),(247,244,236)); d=ImageDraw.Draw(im)
    for y in range(250,3250,62): d.text((240,y),' '.join(r.choice(words) for _ in range(10))[:78],font=font,fill=(35,32,30))
    if seed%4==1: im.paste(photo(1400,900,seed),(500,1200))
    a=np.asarray(im,np.float32)+np.random.default_rng(seed).normal(0,3,(3508,2480,1)); im=Image.fromarray(np.clip(a,0,255).astype(np.uint8))
    return im if color else im.convert('L')
# article
c=canvas.Canvas('gen/article.pdf',pagesize=(595,842))
for p in range(8):
    c.bookmarkPage(f'p{p}'); c.addOutlineEntry(f'Section {p+1}',f'p{p}',0)
    c.setFont('Times-Roman',11)
    for i in range(28): c.drawString(60,780-i*14,' '.join(random.choice(words) for _ in range(10)))
    c.drawImage(ImageReader(io.BytesIO(jpg(photo(2600,1700,p),94))),60,60,475,310)
    c.linkURL('https://example.org',(60,700,200,720)); c.showPage()
c.save()
def imgs(path,ims,w=595,h=842,q=90):
    c=canvas.Canvas(path,pagesize=(w,h))
    for im in ims: c.drawImage(ImageReader(io.BytesIO(jpg(im,q))),0,0,w,h); c.showPage()
    c.save()
imgs('gen/scan_gray.pdf',[scan(i) for i in range(4)])
imgs('gen/scan_color.pdf',[scan(i,True) for i in range(3)])
# flate, alpha, indexed, 16bit, cmyk, matte, colorkey, shared, rotated, nested form
pdf=pikepdf.new(); 
def im(pdf,raw,w,h,cs,bpc=8,**k):
    s=pikepdf.Stream(pdf,raw); s.Type=Name.XObject; s.Subtype=Name.Image; s.Width=w; s.Height=h; s.ColorSpace=cs; s.BitsPerComponent=bpc
    for a,b in k.items(): s[Name('/'+a)]=b
    return pdf.make_indirect(s)
P=photo(1600,1200,50); raw=P.tobytes()
yy,xx=np.mgrid[0:1200,0:1600]; al=(np.clip(1.3-np.hypot(xx-800,yy-600)/700,0,1)*255).astype(np.uint8).tobytes()
sm=im(pdf,al,1600,1200,Name.DeviceGray)
icc=pikepdf.Stream(pdf,__import__('PIL.ImageCms',fromlist=['x']).ImageCmsProfile(__import__('PIL.ImageCms',fromlist=['x']).createProfile('sRGB')).tobytes()); icc.N=3
A=im(pdf,raw,1600,1200,Array([Name.ICCBased,pdf.make_indirect(icc)]),SMask=sm)
I=P.convert('P',palette=Image.ADAPTIVE,colors=256); pal=bytes(I.getpalette()[:768])
B=im(pdf,I.tobytes(),1600,1200,Array([Name.Indexed,Name.DeviceRGB,255,pikepdf.String(pal)]))
a16=np.repeat(np.asarray(P),2,axis=2).astype(np.uint8); a16=np.asarray(P).astype('>u2')*257; 
C=im(pdf,a16.astype('>u2').tobytes(),1600,1200,Name.DeviceRGB,16)
b=io.BytesIO(); P.convert('CMYK').save(b,'JPEG',quality=90)
D=im(pdf,b.getvalue(),1600,1200,Name.DeviceCMYK); D.stream_dict
D.write(b.getvalue(),filter=Name.DCTDecode); 
b2=b.getvalue(); inv = Array([1,0,1,0,1,0,1,0]); D.Decode=inv
sm2=im(pdf,al,1600,1200,Name.DeviceGray,Matte=Array([0,0,0])); pre=(np.asarray(P,np.float32)*np.frombuffer(al,np.uint8).reshape(1200,1600,1)/255).astype(np.uint8).tobytes()
E_=im(pdf,pre,1600,1200,Name.DeviceRGB,SMask=sm2)
F=im(pdf,raw,1600,1200,Name.DeviceRGB,Mask=Array([0,40,0,40,0,40]))
G=im(pdf,P.convert('L').tobytes(),1600,1200,Name.DeviceGray,Decode=Array([1,0]))
def page(content,**x):
    pg=pdf.add_blank_page(page_size=(595,842)); pg.Contents=pdf.make_stream(content); pg.Resources=Dictionary(XObject=Dictionary(**x)); return pg
form=pikepdf.Stream(pdf,b'q 300 0 0 225 0 0 cm /I Do Q'); form.Type=Name.XObject; form.Subtype=Name.Form; form.BBox=Array([0,0,400,400]); form.Matrix=Array([.5,0,0,.5,10,10]); form.Resources=Dictionary(XObject=Dictionary(I=B))
page(b'.2 .7 .9 rg 0 0 595 842 re f q 400 0 0 300 50 500 cm /A Do Q q 0 300 -400 0 480 100 cm /A Do Q',A=A)
page(b'q 400 0 0 300 50 500 cm /B Do Q q 1.5 0 0 1.5 50 100 cm /N Do Q',B=B,N=pdf.make_indirect(form))
page(b'q 400 0 0 300 50 500 cm /C Do Q q 400 0 0 300 50 100 cm /D Do Q',C=C,D=D)
page(b'.9 .9 .2 rg 0 0 595 842 re f q 400 0 0 300 50 500 cm /E Do Q q 200 0 0 150 50 300 cm /F Do Q q 200 0 0 150 50 100 cm /G Do Q\nBI /W 4 /H 4 /BPC 8 /CS /G ID 0123EI 89abcdefEI\nq 50 0 0 50 400 100 cm /G Do Q',E=E_,F=F,G=G)
pdf.save('gen/mixed.pdf',compress_streams=True); pdf.save('gen/mixed_raw.pdf',compress_streams=False)
# structural variants of article
def variant(n,**k):
    q=pikepdf.open('gen/article.pdf'); q.save(f'gen/{n}.pdf',**k)
variant('v_objstm',object_stream_mode=pikepdf.ObjectStreamMode.generate); variant('v_linear',linearize=True); variant('v_qdf',qdf=True)
variant('v_locked',encryption=pikepdf.Encryption(owner='x',user=''))
open('gen/v_prefix.pdf','wb').write(b'junk line\n'+open('gen/article.pdf','rb').read())
import fitz
d=fitz.open('gen/v_objstm.pdf')
for pg in d:
    pg.add_highlight_annot(pg.search_for('supply')[:3]); pg.add_text_annot((300,300),'my note')
w=fitz.Widget(); w.field_name='f'; w.field_type=fitz.PDF_WIDGET_TYPE_TEXT; w.rect=fitz.Rect(300,20,500,40); w.field_value='filled'; d[0].add_widget(w)
d.save('gen/v_annot.pdf'); import shutil; shutil.copy('gen/v_annot.pdf','gen/v_incr.pdf')
d=fitz.open('gen/v_incr.pdf'); d[1].add_highlight_annot(d[1].search_for('market')[:2]); d.save('gen/v_incr.pdf',incremental=True,encryption=0)
c=canvas.Canvas('gen/textonly.pdf')
for p in range(40):
    for i in range(50): c.drawString(50,800-i*15,' '.join(random.choice(words) for _ in range(9)))
    c.showPage()
c.save()
# JPEG 2000, progressive and damaged files
pdf=pikepdf.new(); b=io.BytesIO(); P.save(b,'JPEG2000',quality_mode='rates',quality_layers=[4]); J=im(pdf,b'',1600,1200,Name.DeviceRGB); J.write(b.getvalue(),filter=Name.JPXDecode)
b=io.BytesIO(); P.save(b,'JPEG',quality=95,progressive=True); K=im(pdf,b'',1600,1200,Name.DeviceRGB); K.write(b.getvalue(),filter=Name.DCTDecode)
page(b'q 400 0 0 300 50 500 cm /J Do Q q 400 0 0 300 50 100 cm /K Do Q',J=J,K=K); pdf.save('gen/jpx.pdf')
x=open('gen/article.pdf','rb').read(); i=x.rindex(b'startxref'); open('gen/v_damaged.pdf','wb').write(x[:i]+b'startxref\n12345\n%%EOF\n')
