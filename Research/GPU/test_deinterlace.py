#!/usr/bin/env python3
"""Compare Metal BWDIF against pinned FFmpeg CPU BWDIF, pixels and timestamps."""
import argparse,array,hashlib,json,random,subprocess,sys,os,re
from pathlib import Path
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('ffmpeg',type=Path);p.add_argument('--output',type=Path,required=True)
a=p.parse_args();a.output.mkdir(parents=True,exist_ok=False);runs=[];chain_inputs=[]
sys.path.insert(0,str(Path(__file__).resolve().parent/'X265'))
from system_load import sample,thermal
load_before=sample(exclude=[os.getpid()]);thermal_before=thermal()
for depth,chroma,w,h in [(8,420,18,22),(10,420,18,22),(10,422,18,22),(8,444,18,22),(16,420,18,22),(10,420,8,8)]:
 rng=random.Random(8821);maximum=(1<<depth)-1;values=[]
 for f in range(6):
  for pw,ph in [(w,h)]+[(w if chroma==444 else w//2,h if chroma in [422,444] else h//2)]*2:
   for y in range(ph):
    for x in range(pw):
     v=0 if f==0 else maximum if f==1 else (maximum if (x+y)%2 else 0) if f==2 else ((x*71+y*19+f*41)&maximum) if f==3 else rng.randrange(maximum+1)
     values.append(v)
 raw=bytes(values) if depth==8 else array.array('H',values).tobytes()
 fmt=f'yuv{chroma}p'+('' if depth==8 else f'{depth}le')
 if chroma==420 and w==18 and depth in [8,10]:chain_inputs.append((depth,fmt,raw))
 for mode,parity in [('send_frame','tff'),('send_frame','bff'),('send_field','tff'),('send_field','bff')]:
  rendered=[];timestamps=[]
  for name in ['bwdif','metal_bwdif']:
   cmd=[str(a.ffmpeg),'-hide_banner','-loglevel','info','-nostdin','-noauto_conversion_filters','-f','rawvideo','-pixel_format',fmt,'-video_size',f'{w}x{h}','-framerate','30000/1001','-i','pipe:0','-vf',f'{name}=mode={mode}:parity={parity}:deint=all,showinfo','-fps_mode','passthrough','-f','rawvideo','pipe:1']
   r=subprocess.run(cmd,input=raw,capture_output=True,check=True);rendered.append(r.stdout)
   log=r.stderr.decode();(a.output/f'{depth}-{chroma}-{w}-{mode}-{parity}-{name}.log').write_text(log)
   timestamps.append(re.findall(r'\bn:\s*(\d+)\s+pts:\s*(-?\d+)\s+pts_time:([^\s]+)',log))
   if name=='metal_bwdif':assert 'Metal bwdif frames=' in log and 'using CPU pixel processing' not in log
  if rendered[0]!=rendered[1]:
   for name,data in zip(['cpu','gpu'],rendered):(a.output/f'mismatch-{name}.yuv').write_bytes(data)
   (a.output/'mismatch-input.yuv').write_bytes(raw)
   raise AssertionError(f'Pixel mismatch {depth}/{chroma}/{w}/{mode}/{parity}; outputs retained')
  assert timestamps[0]==timestamps[1],f'Timestamp mismatch {depth}/{chroma}/{mode}/{parity}'
  frame_samples=w*h+(w if chroma==444 else w//2)*(h if chroma in [422,444] else h//2)*2
  assert len(rendered[1])==frame_samples*(1 if depth==8 else 2)*(6 if mode=='send_frame' else 12)
  runs.append(dict(depth=depth,chroma=chroma,size=[w,h],mode=mode,parity=parity,frames=len(timestamps[1]),sha256=hashlib.sha256(rendered[1]).hexdigest(),pixels_equal=True,timestamps_equal=True))
chains=[]
for depth,fmt,raw in chain_inputs:
 outputs=[]
 for name in ['bwdif','metal_bwdif']:
  cmd=[str(a.ffmpeg),'-hide_banner','-loglevel','info','-nostdin','-noauto_conversion_filters','-f','rawvideo','-pixel_format',fmt,'-video_size','18x22','-framerate','30000/1001','-i','pipe:0','-vf',f'{name}=mode=send_frame:parity=tff:deint=all,metal_scale=w=16:h=16','-fps_mode','passthrough','-f','rawvideo','pipe:1']
  r=subprocess.run(cmd,input=raw,capture_output=True,check=True);outputs.append(r.stdout)
  log=r.stderr.decode();(a.output/f'chain-{depth}-{name}.log').write_text(log)
  assert 'Metal completed: frames=6' in log
  if name=='metal_bwdif':assert 'Metal bwdif frames=6' in log and 'using CPU pixel processing' not in log
 assert outputs[0]==outputs[1] and len(outputs[1])==16*16*3//2*(1 if depth==8 else 2)*6
 chains.append(dict(depth=depth,frames=6,pixels_equal=True,sha256=hashlib.sha256(outputs[1]).hexdigest()))
encoded=[]
probe=a.ffmpeg.parent/'ffprobe'
for depth,fmt,raw in chain_inputs:
 source=a.output/f'encode-{depth}.yuv';source.write_bytes(raw);hashes=[]
 for name in ['bwdif','metal_bwdif']:
  target=a.output/f'encode-{depth}-{name}.mp4'
  cmd=[str(a.ffmpeg),'-hide_banner','-loglevel','info','-nostdin','-hwaccel','none','-f','rawvideo','-pixel_format',fmt,'-video_size','18x22','-framerate','30000/1001','-i',str(source),'-f','lavfi','-i','sine=frequency=440:sample_rate=48000:duration=0.2002','-map','0:v:0','-map','1:a:0','-vf',f'{name}=mode=send_frame:parity=tff:deint=all','-c:v','libx265','-preset','ultrafast','-x265-params','pools=1:frame-threads=1:wpp=0:info=0','-c:a','aac','-t','0.2002',str(target)]
  result=subprocess.run(cmd,capture_output=True,check=True);log=result.stderr.decode();(a.output/f'encode-{depth}-{name}.log').write_text(log)
  if name=='metal_bwdif':assert 'Metal bwdif frames=6' in log and 'using CPU pixel processing' not in log
  hashes.append(hashlib.sha256(target.read_bytes()).hexdigest())
 assert hashes[0]==hashes[1]
 metadata=json.loads(subprocess.check_output([str(probe),'-v','error','-show_entries','stream=codec_name,pix_fmt,nb_frames,sample_rate,duration','-of','json',str(target)]))
 video,audio=metadata['streams'];assert video['codec_name']=='hevc' and video['pix_fmt']==fmt and video['nb_frames']=='6'
 assert audio['codec_name']=='aac' and audio['sample_rate']=='48000' and abs(float(audio['duration'])-float(video['duration']))<0.04
 encoded.append(dict(depth=depth,scope='6-frame synthetic raw + synthetic AAC tone, software libx265, hardware acceleration disabled',identical_mp4=True,sha256=hashes[0],probe=metadata))
(a.output/'report.json').write_text(json.dumps(dict(scope='Small deterministic correctness fixtures; not a performance benchmark',load_before=load_before,load_after=sample(exclude=[os.getpid()]),thermal_before=thermal_before,thermal_after=thermal(),runs=runs,deinterlace_scale_chains=chains,software_encode=encoded),indent=2)+'\n')
print(f'PASS: {len(runs)} CPU/Metal BWDIF comparisons, exact pixels and timestamps')
