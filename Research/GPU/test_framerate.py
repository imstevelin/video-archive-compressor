#!/usr/bin/env python3
"""Pinned FFmpeg CPU/Metal framerate exact pixel and PTS comparisons."""
import argparse,array,hashlib,json,os,random,re,subprocess,sys
from pathlib import Path
p=argparse.ArgumentParser(description=__doc__);p.add_argument('ffmpeg',type=Path);p.add_argument('--output',type=Path,required=True)
a=p.parse_args();a.output.mkdir(parents=True,exist_ok=False)
sys.path.insert(0,str(Path(__file__).resolve().parent/'X265'))
from system_load import sample,thermal
load_before=sample(exclude=[os.getpid()]);thermal_before=thermal();runs=[];w,h=18,14
for depth,chroma in [(8,420),(10,420),(10,422),(10,444),(12,420)]:
 maximum=(1<<depth)-1;factor=1<<(depth-8);cw=w if chroma==444 else w//2;ch=h if chroma in [422,444] else h//2
 rng=random.Random(8821);values=[]
 for f in range(8):
  for pw,ph in [(w,h),(cw,ch),(cw,ch)]:
   for y in range(ph):
    for x in range(pw):
     value=f*2*factor if f<3 else maximum if f==3 else maximum-2*factor if f==4 else (x*17+y*19)*factor&maximum if f==5 else (maximum if (x+y)%2 else 0) if f==6 else rng.randrange(maximum+1)
     values.append(value)
 raw=bytes(values) if depth==8 else array.array('H',values).tobytes();fmt=f'yuv{chroma}p'+('' if depth==8 else f'{depth}le')
 source=a.output/f'{depth}-{chroma}.yuv';source.write_bytes(raw)
 for source_rate,target_rate,scene in [('30000/1001','60',True),('30000/1001','24',True),('25','60000/1001',True),('25','24',False)]:
  outputs=[];pts=[];stats=None
  for name in ['framerate','metal_framerate']:
   filter=f'{name}=fps={target_rate}:flags='+('scd' if scene else '0')
   cmd=[str(a.ffmpeg),'-hide_banner','-loglevel','info','-nostdin','-noauto_conversion_filters','-f','rawvideo','-pixel_format',fmt,'-video_size',f'{w}x{h}','-framerate',source_rate,'-i',str(source),'-vf',filter+',showinfo','-fps_mode','passthrough','-f','rawvideo','pipe:1']
   result=subprocess.run(cmd,capture_output=True);log=result.stderr.decode();stem=f'{depth}-{chroma}-{source_rate.replace("/","_")}-{target_rate.replace("/","_")}-{scene}-{name}';(a.output/(stem+'.log')).write_text(log)
   if result.returncode:raise RuntimeError(log)
   outputs.append(result.stdout);pts.append(re.findall(r'\bn:\s*(\d+)\s+pts:\s*(-?\d+)\s+pts_time:([^\s]+)',log))
   if name=='metal_framerate':
    match=re.search(r'Metal framerate: blends=(\d+) scene_scores=(\d+) gpu_seconds=([\d.]+)',log);assert match,'No GPU activity marker';stats=dict(blends=int(match[1]),scene_scores=int(match[2]),gpu_seconds=float(match[3]))
    assert stats['blends']>0 and (stats['scene_scores']>0 if scene else stats['scene_scores']==0)
  if outputs[0]!=outputs[1]:
   for name,data in zip(['cpu','gpu'],outputs):(a.output/f'mismatch-{name}.yuv').write_bytes(data)
   raise AssertionError(stem+' pixels differ')
  assert pts[0]==pts[1] and len(pts[1])>0,stem+' PTS differ'
  samples=w*h+2*cw*ch;assert len(outputs[1])==len(pts[1])*samples*(1 if depth==8 else 2)
  runs.append(dict(depth=depth,chroma=chroma,source_rate=source_rate,target_rate=target_rate,scene_detection=scene,frames=len(pts[1]),pixels_equal=True,pts_equal=True,sha256=hashlib.sha256(outputs[1]).hexdigest(),gpu=stats))
# Short EOF and VFR/non-zero timestamps exercise the unmodified scheduler.
vfr=a.output/'vfr.mkv'
subprocess.run([str(a.ffmpeg),'-v','error','-nostdin','-f','lavfi','-i','testsrc2=size=32x32:rate=30','-frames:v','8','-vf',"setpts='(N+floor(N/2)+30)/(30*TB)'",'-fps_mode','passthrough','-c:v','ffv1',str(vfr)],check=True)
for frames in [1,2,8]:
 rendered=[];pts=[]
 for name in ['framerate','metal_framerate']:
  result=subprocess.run([str(a.ffmpeg),'-hide_banner','-loglevel','info','-nostdin','-i',str(vfr),'-vf',f'trim=end_frame={frames},{name}=fps=60:flags=0,showinfo','-fps_mode','passthrough','-f','rawvideo','pipe:1'],capture_output=True,check=True);rendered.append(result.stdout)
  log=result.stderr.decode();(a.output/f'vfr-{frames}-{name}.log').write_text(log);pts.append(re.findall(r'\bn:\s*(\d+)\s+pts:\s*(-?\d+)\s+pts_time:([^\s]+)',log))
 assert rendered[0]==rendered[1] and pts[0]==pts[1] and pts[0]
 runs.append(dict(case='VFR short EOF nonzero start',input_frames=frames,output_frames=len(pts[1]),pixels_equal=True,pts_equal=True,sha256=hashlib.sha256(rendered[1]).hexdigest()))
# Refuse unprocessed interlaced input rather than silently producing artifacts.
result=subprocess.run([str(a.ffmpeg),'-v','error','-nostdin','-f','lavfi','-i','testsrc2=size=32x32:rate=30','-frames:v','3','-vf','setfield=tff,metal_framerate=fps=60','-f','null','-'],capture_output=True)
assert result.returncode!=0 and b'requires progressive frames' in result.stderr
(a.output/'report.json').write_text(json.dumps(dict(scope='Small deterministic correctness fixtures; frame blend, not optical flow; no speed claim',runs=runs,load_before=load_before,load_after=sample(exclude=[os.getpid()]),thermal_before=thermal_before,thermal_after=thermal()),indent=2)+'\n')
print(f'PASS: {len(runs)} CPU/Metal framerate comparisons, exact pixels and PTS, scene detection, VFR and EOF')
