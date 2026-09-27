#!/usr/bin/env python3
"""Sequential CPU/old GPU/new direct GPU comparison on an existing real clip."""
import argparse,json,re,statistics,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2]
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--input',type=Path,required=True);p.add_argument('--output',type=Path,required=True)
p.add_argument('--chroma',type=int,choices=[420,422],default=422)
p.add_argument('--mps',action='store_true',help='Compare optional MPS kernel with cached shared input')
p.add_argument('--frames',type=int,default=600);p.add_argument('--repeat',type=int,default=3)
a=p.parse_args();a.output.mkdir(parents=True,exist_ok=False)
new=ROOT/'.build/gpu-ffmpeg/bin/ffmpeg-metal';old=ROOT/'.build/gpu-baseline/ffmpeg-metal';probe=ROOT/'.build/gpu-ffmpeg/bin/ffprobe'
meta=json.loads(subprocess.check_output([str(probe),'-v','error','-show_streams','-of','json',str(a.input)]));v=next(s for s in meta['streams'] if s['codec_type']=='video')
assert v['pix_fmt']=='yuv422p10le' and v['width']==3840 and v['height']==2160
cr=v.get('color_range','tv');vui='full' if cr=='pc' else 'limited'
fmt='yuv422p10le' if a.chroma==422 else 'yuv420p10le'
filters={'cpu':'scale=1920:1080:flags=lanczos+accurate_rnd+full_chroma_int'}
if a.chroma==420: filters['old_gpu']='scale=3840:2160:flags=lanczos+accurate_rnd+full_chroma_int,format=yuv420p10le,metal_scale=w=1920:h=1080'
filters.update(gpu_copy=f'metal_scale=w=1920:h=1080:queue=3:zero_copy=0:out_chroma={a.chroma}',gpu_shared=f'metal_scale=w=1920:h=1080:queue=3:zero_copy=1:out_chroma={a.chroma}')

if a.mps:
 filters.pop('gpu_copy',None)
 filters['gpu_mps']=f'metal_scale=w=1920:h=1080:queue=3:zero_copy=1:out_chroma={a.chroma}:backend=1'

report={'input':a.input.name,'source_format':v['pix_fmt'],'frames':a.frames,'repeat':a.repeat,'runs':[],'settings':f'software decode; no automatic CPU conversion; x265 medium CRF20; 1080p 10-bit{a.chroma}; AAC192k; range preserved'}
def command(mode,count,out):
 return [str(old if mode=='old_gpu' else new),'-v','info','-nostdin','-n','-noauto_conversion_filters','-hwaccel','none','-i',str(a.input),'-map','0:v:0','-map','0:a:0','-frames:v',str(count),'-vf','setpts=PTS-STARTPTS,'+filters[mode],'-af','asetpts=PTS-STARTPTS,aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo','-c:v','libx265','-preset','medium','-crf','20','-pix_fmt',fmt,'-x265-params','range='+vui,'-color_range',cr,'-c:a','aac','-b:a','192k','-tag:v','hvc1','-shortest',str(out)]
for mode in filters:
 with (a.output/f'warm-{mode}.log').open('w') as log:subprocess.run(command(mode,30,a.output/f'warm-{mode}.mp4'),stderr=log,check=True)
for i in range(a.repeat):
 modes=list(filters) if i%2==0 else list(reversed(filters))
 for mode in modes:
  output=a.output/f'{mode}-{i}.mp4';log=a.output/f'{mode}-{i}.log';started=time.perf_counter()
  with log.open('w') as stream:subprocess.run(command(mode,a.frames,output),stderr=stream,check=True)
  elapsed=time.perf_counter()-started
  data=json.loads(subprocess.check_output([str(probe),'-v','error','-count_frames','-show_streams','-of','json',str(output)]));video=next(s for s in data['streams'] if s['codec_type']=='video');audio=next(s for s in data['streams'] if s['codec_type']=='audio')
  assert int(video['nb_read_frames'])==a.frames and video['pix_fmt']==fmt and video['color_range']==cr
  entry={'mode':mode,'iteration':i,'seconds':elapsed,'bytes':output.stat().st_size,'video':{k:video.get(k) for k in ['width','height','pix_fmt','color_range','nb_read_frames','duration']},'audio':{k:audio.get(k) for k in ['codec_name','sample_rate','channels','duration']}}
  if mode!='cpu':
   m=re.findall(r'Metal completed: frames=(\d+) gpu_seconds=([\d.]+) input_copy_seconds=([\d.]+)',log.read_text())[-1];assert int(m[0])>=a.frames and float(m[1])>0
   entry['metal']={'frames':int(m[0]),'gpu_seconds':float(m[1]),'copy_seconds':float(m[2])}
   prof=re.findall(r'Metal profile: submit_seconds=([\d.]+) wait_seconds=([\d.]+)',log.read_text())
   if prof:entry['metal'].update(submit_seconds=float(prof[-1][0]),wait_seconds=float(prof[-1][1]))
   memory=re.findall(r'Metal memory: wrapped_planes=(\d+) copied_planes=(\d+) prepare_seconds=([\d.]+)',log.read_text())
   if memory:entry['metal'].update(wrapped_planes=int(memory[-1][0]),copied_planes=int(memory[-1][1]),prepare_seconds=float(memory[-1][2]))
   backend=re.findall(r'Metal backend: mps_planes=(\d+) tiled_planes=(\d+)',log.read_text())
   if backend:entry['metal'].update(mps_planes=int(backend[-1][0]),tiled_planes=int(backend[-1][1]))
   if mode=='gpu_mps':assert entry['metal']['mps_planes']>=a.frames*3 and entry['metal']['tiled_planes']==0
   if mode in ['gpu_shared','gpu_mps']:assert entry['metal']['wrapped_planes']>=a.frames*3 and entry['metal']['copied_planes']==0
  report['runs'].append(entry);(a.output/'report.partial.json').write_text(json.dumps(report,indent=2));print(mode,i,round(elapsed,3),entry.get('metal',{}),flush=True)
report['medians']={mode:statistics.median(x['seconds'] for x in report['runs'] if x['mode']==mode) for mode in filters}
report['ranges']={mode:[min(x['seconds'] for x in report['runs'] if x['mode']==mode),max(x['seconds'] for x in report['runs'] if x['mode']==mode)] for mode in filters}
(a.output/'report.json').write_text(json.dumps(report,indent=2));print(json.dumps(report['medians'],indent=2),flush=True)
