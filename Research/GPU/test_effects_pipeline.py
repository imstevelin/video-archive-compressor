#!/usr/bin/env python3
"""Small full Metal filter chain -> CPU libx265 + AAC smoke test."""
import argparse,array,json,os,subprocess,sys
from pathlib import Path
p=argparse.ArgumentParser(description=__doc__);p.add_argument('ffmpeg',type=Path);p.add_argument('--output',type=Path,required=True);p.add_argument('--framerate',action='store_true',help='Include Metal frame interpolation at 60000/1001 fps');p.add_argument('--cpu-effects',action='store_true',help='Exercise CPU color and spatial fallback')
a=p.parse_args();a.output.mkdir(parents=True,exist_ok=False)
sys.path.insert(0,str(Path(__file__).resolve().parent/'X265'))
from system_load import sample,thermal
load_before=sample(exclude=[os.getpid()]);thermal_before=thermal();runs=[]
for depth,chroma,full in [(8,420,False),(10,422,True)]:
 maximum=(1<<depth)-1;values=[]
 for f in range(3):
  for pw,ph in [(64,64),(32,64 if chroma==422 else 32),(32,64 if chroma==422 else 32)]:
   for y in range(ph):
    for x in range(pw):values.append((x*7+y*19+f*71)&maximum)
 source=a.output/f'input-{depth}.yuv';source.write_bytes(bytes(values) if depth==8 else array.array('H',values).tobytes())
 fmt=f'yuv{chroma}p'+('' if depth==8 else '10le');output=a.output/f'output-{depth}.mp4'
 tags=['-color_range','pc' if full else 'tv','-color_trc','bt709','-color_primaries','bt709','-colorspace','bt709']
 filter='metal_bwdif=mode=send_frame:parity=tff:deint=all,metal_scale=w=32:h=32:out_chroma=420,metal_effects=exposure=0.5:contrast=0.8:saturation=0.9:blur=0.7:sharpen=0.75'
 if a.cpu_effects:
  scale=1<<(depth-8);peak=(1<<depth)-1;black=(0 if full else 16)*scale;mid=(127.5 if full else 125.5)*scale;neutral=128*scale
  luma=f'clip(((lum(X,Y)-{black})*1.414214+{black}-{mid:.6f})*0.800000+{mid:.6f},0,{peak})'
  chroma_expression=lambda plane:f'clip(({plane}(X,Y)-{neutral})*0.900000+{neutral},0,{peak})'
  cpu=f"geq=lum='{luma}':cb='{chroma_expression('cb')}':cr='{chroma_expression('cr')}',gblur=sigma=0.700000,unsharp=luma_amount=0.750000:chroma_amount=0"
  filter=filter.replace('metal_effects=exposure=0.5:contrast=0.8:saturation=0.9:blur=0.7:sharpen=0.75',cpu)
 if a.framerate:filter+=',metal_framerate=fps=60000/1001:flags=0'
 cmd=[str(a.ffmpeg),'-hide_banner','-loglevel','info','-nostdin','-noauto_conversion_filters','-hwaccel','none','-f','rawvideo','-pixel_format',fmt,'-video_size','64x64','-framerate','30000/1001']+tags+['-i',str(source),'-f','lavfi','-i','sine=frequency=440:sample_rate=48000:duration=0.1001','-map','0:v:0','-map','1:a:0','-vf',filter,'-af','aresample=osf=fltp','-fps_mode','passthrough','-c:v','libx265','-preset','ultrafast','-x265-params','pools=1:frame-threads=1:wpp=0:info=0:colorprim=bt709:transfer=bt709:colormatrix=bt709:range='+('full' if full else 'limited'),'-pix_fmt','yuv420p'+('' if depth==8 else '10le')]+tags+['-c:a','aac','-t','0.1001',str(output)]
 result=subprocess.run(cmd,capture_output=True);log=result.stderr.decode();(a.output/f'encode-{depth}.log').write_text(log)
 if result.returncode:raise RuntimeError(log)
 for marker in ['Metal bwdif frames=3','Metal completed: frames=3']+([] if a.cpu_effects else ['Metal effects completed: frames=3']):assert marker in log,marker
 if a.framerate:assert 'Metal framerate: blends=' in log
 assert 'using CPU pixel processing' not in log
 probe=a.ffmpeg.parent/'ffprobe';metadata=json.loads(subprocess.check_output([str(probe),'-v','error','-show_streams','-of','json',str(output)]));video,audio=metadata['streams']
 assert video['codec_name']=='hevc' and video['pix_fmt']=='yuv420p'+('' if depth==8 else '10le') and video['nb_frames']==('6' if a.framerate else '3') and video['width']==32 and video['height']==32
 assert video['color_space']==video['color_transfer']==video['color_primaries']=='bt709' and video['color_range']==('pc' if full else 'tv')
 assert audio['codec_name']=='aac' and audio['sample_rate']=='48000' and abs(float(video['duration'])-float(audio['duration']))<0.04
 timestamps=json.loads(subprocess.check_output([str(probe),'-v','error','-select_streams','v:0','-show_frames','-show_entries','frame=best_effort_timestamp_time','-of','json',str(output)]))
 actual=[float(f['best_effort_timestamp_time']) for f in timestamps['frames']];expected=[f*1001/(60000 if a.framerate else 30000) for f in range(6 if a.framerate else 3)];assert len(actual)==len(expected) and all(abs(x-y)<0.000002 for x,y in zip(actual,expected))
 runs.append(dict(depth=depth,input_chroma=chroma,output_chroma=420,frames=len(actual),software_encoder='libx265',hardware_acceleration='none',filter=filter,probe=metadata,pts=actual))
(a.output/'report.json').write_text(json.dumps(dict(scope='Small synthetic chain and synthetic audio; software HEVC; no performance claim',runs=runs,load_before=load_before,load_after=sample(exclude=[os.getpid()]),thermal_before=thermal_before,thermal_after=thermal()),indent=2)+'\n')
print('PASS: Metal deinterlace -> scale -> '+('CPU' if a.cpu_effects else 'Metal')+' color/blur/sharpen'+(' -> framerate' if a.framerate else '')+' -> software libx265 + AAC, 8/10-bit, tags and PTS')
