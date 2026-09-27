#!/usr/bin/env python3
"""GPU FFmpeg effects against independent Double RGB/spatial reference."""
import argparse,array,json,math,os,random,re,subprocess,sys
from pathlib import Path
p=argparse.ArgumentParser(description=__doc__);p.add_argument('ffmpeg',type=Path);p.add_argument('--output',type=Path,required=True)
a=p.parse_args();a.output.mkdir(parents=True,exist_ok=False)
sys.path.insert(0,str(Path(__file__).resolve().parent/'X265'))
from system_load import sample,thermal
load_before=sample(exclude=[os.getpid()]);thermal_before=thermal();runs=[]
w,h=18,10;frames=3
def transfer(v,inverse):
 x=abs(v);value=(x/4.5 if x<.081 else ((x+.099)/1.099)**(1/.45)) if inverse else (4.5*x if x<.018 else 1.099*x**.45-.099)
 return math.copysign(value,v)
def interpolate(plane,x,y,cw,ch):
 x=min(cw-1,max(0,x));y=min(ch-1,max(0,y));lo_x=int(x);lo_y=int(y);fx=x-lo_x;fy=y-lo_y
 return sum(plane[min(ch-1,lo_y+dy)*cw+min(cw-1,lo_x+dx)]*(fx if dx else 1-fx)*(fy if dy else 1-fy) for dy in [0,1] for dx in [0,1])
def gaussian(rgb,sigma):
 radius=math.ceil(3*sigma);weights=[math.exp(-x*x/(2*sigma*sigma)) for x in range(-radius,radius+1)];total=sum(weights);weights=[v/total for v in weights];out=[]
 # Direct 2D convolution, independently checks the GPU's separable passes.
 for y in range(h):
  for x in range(w):
   out.append([sum(rgb[min(h-1,max(0,y+dy))*w+min(w-1,max(0,x+dx))][c]*weights[dy+radius]*weights[dx+radius] for dy in range(-radius,radius+1) for dx in range(-radius,radius+1)) for c in range(3)])
 return out
def reference(values,depth,shift,full,options):
 maximum=(1<<depth)-1;scale=1<<(depth-8);ym=0 if full else 16*scale;ys=maximum if full else 219*scale;cs=maximum if full else 224*scale;mid=1<<(depth-1);cw=w//2;ch=h>>shift;pixels=[]
 luma=values[:w*h];u=values[w*h:w*h+cw*ch];v=values[w*h+cw*ch:];kr,kb=.2126,.0722
 for y in range(h):
  for x in range(w):
   yy=(luma[y*w+x]-ym)/ys;cx=x/2;cy=(y-(.5 if shift else 0))/(1<<shift)
   cb=(interpolate(u,cx,cy,cw,ch)-mid)/cs;cr=(interpolate(v,cx,cy,cw,ch)-mid)/cs;r=yy+2*(1-kr)*cr;b=yy+2*(1-kb)*cb;g=(yy-kr*r-kb*b)/(1-kr-kb);rgb=[r,g,b]
   if options.get('exposure',0):rgb=[transfer(transfer(value,True)*2**options['exposure'],False) for value in rgb]
   rgb=[(value-.5)*options.get('contrast',1)+.5 for value in rgb]
   l=kr*rgb[0]+(1-kr-kb)*rgb[1]+kb*rgb[2];rgb=[l+(value-l)*options.get('saturation',1) for value in rgb];pixels.append(rgb)
 if options.get('blur',0):pixels=gaussian(pixels,options['blur'])
 if options.get('sharpen',0):
  blurred=gaussian(pixels,1);pixels=[[value+options['sharpen']*(value-soft) for value,soft in zip(rgb,blur)] for rgb,blur in zip(pixels,blurred)]
 def quantize(value):return min(maximum,max(0,math.floor(value+.5)))
 yy=[quantize((kr*r+(1-kr-kb)*g+kb*b)*ys+ym) for r,g,b in pixels];uu=[];vv=[]
 for y in range(0,h,1<<shift):
  for x in range(0,w,2):
   rgb=[sum(pixels[(y+dy)*w+x+dx][c] for dy in range(1<<shift) for dx in [0,1])/(2*(1<<shift)) for c in range(3)];r,g,b=rgb;l=kr*r+(1-kr-kb)*g+kb*b;uu.append(quantize((b-l)/(2*(1-kb))*cs+mid));vv.append(quantize((r-l)/(2*(1-kr))*cs+mid))
 return yy+uu+vv
operations=[{},dict(exposure=.7),dict(contrast=1.4),dict(saturation=0),dict(blur=.7),dict(sharpen=1.2),dict(exposure=.5,contrast=.8,saturation=.9,blur=.7,sharpen=.75)]
for depth,shift in [(8,1),(10,1),(10,0)]:
 for full in [False,True]:
  rng=random.Random(8821);maximum=(1<<depth)-1;count=w*h+w*(h>>shift);fixtures=[]
  for f in range(frames):fixtures.append([((i*37+f*71)&maximum) if f<2 else rng.randrange(maximum+1) for i in range(count)])
  samples=sum(fixtures,[]);raw=bytes(samples) if depth==8 else array.array('H',samples).tobytes();fmt='yuv'+('420' if shift else '422')+'p'+('' if depth==8 else '10le')
  source=a.output/f'{depth}-{shift}-{full}.yuv';source.write_bytes(raw)
  base=[str(a.ffmpeg),'-hide_banner','-loglevel','info','-nostdin','-noauto_conversion_filters','-f','rawvideo','-pixel_format',fmt,'-video_size',f'{w}x{h}','-framerate','30000/1001','-color_range','pc' if full else 'tv','-color_trc','bt709','-color_primaries','bt709','-colorspace','bt709','-i',str(source)]
  for index,options in enumerate(operations):
   filter='metal_effects'+('='+':'.join(f'{key}={value}' for key,value in options.items()) if options else '')
   result=subprocess.run(base+['-vf',filter+',showinfo','-fps_mode','passthrough','-f','rawvideo','pipe:1'],capture_output=True,check=True);log=result.stderr.decode();(a.output/f'{depth}-{shift}-{full}-{index}.log').write_text(log)
   actual=list(result.stdout) if depth==8 else list(array.array('H',result.stdout));assert len(actual)==count*frames
   pts=re.findall(r'\bn:\s*(\d+)\s+pts:\s*(-?\d+)\s+pts_time:([^\s]+)',log);assert [x[1] for x in pts]==['0','1','2']
   if not options:assert result.stdout==raw,'Neutral settings must retain exact source samples';error=0
   else:
    assert f'Metal effects completed: frames={frames}' in log
    expected=sum([reference(values,depth,shift,full,options) for values in fixtures],[]);error=max(abs(x-y) for x,y in zip(actual,expected))
    if error>1:
     (a.output/'mismatch-output.yuv').write_bytes(result.stdout);raise AssertionError(f'{depth}/{shift}/{full}/{options}: maximum error {error}')
   runs.append(dict(depth=depth,chroma=420 if shift else 422,range='full' if full else 'limited',options=options,frames=frames,max_error_lsb=error,pts=pts))
  if depth==8 and not full:
   for key,value in [('color_trc','smpte2084'),('color_primaries','unknown'),('colorspace','unknown')]:
    invalid=base.copy();invalid[invalid.index('-'+key)+1]=value
    result=subprocess.run(invalid+['-vf','metal_effects=exposure=1','-f','null','-'],capture_output=True)
    assert result.returncode!=0 and b'require explicitly tagged Rec.709' in result.stderr,'Unknown/Log/HDR must not be silently corrected'
(a.output/'report.json').write_text(json.dumps(dict(scope='Small synthetic FFmpeg Metal effects; independent Double reference, 1-LSB tolerance; no speed claim',runs=runs,load_before=load_before,load_after=sample(exclude=[os.getpid()]),thermal_before=thermal_before,thermal_after=thermal()),indent=2)+'\n')
print(f'PASS: {len(runs)} native Metal effects cases, neutral exact, active pixels within 1 LSB, PTS preserved')
