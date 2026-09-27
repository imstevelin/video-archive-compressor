from pathlib import Path
from array import array
import argparse,subprocess,json,re
p=argparse.ArgumentParser(description='Compare 30 unencoded 4K422 frames against CPU Lanczos.')
p.add_argument('--input',type=Path,required=True);p.add_argument('--output',type=Path,required=True)
a=p.parse_args();root=Path(__file__).resolve().parents[2];f=root/'.build/gpu-ffmpeg/bin/ffmpeg-metal'
work=a.output;work.mkdir(parents=True,exist_ok=False);source=a.input
filters={'cpu':'scale=1920:1080:flags=lanczos+accurate_rnd+full_chroma_int','cached':'metal_scale=w=1920:h=1080:backend=0','mps':'metal_scale=w=1920:h=1080:backend=1'}
for mode,vf in filters.items():
 subprocess.run([str(f),'-v','error','-nostdin','-n','-noauto_conversion_filters','-i',str(source),'-an','-frames:v','30','-vf','setpts=PTS-STARTPTS,'+vf,'-pix_fmt','yuv422p10le','-f','rawvideo',str(work/f'{mode}.yuv')],check=True)
report={}
for mode in ['cached','mps']:
 args=[str(f),'-v','info']
 for m in ['cpu',mode]:args+=['-f','rawvideo','-pixel_format','yuv422p10le','-video_size','1920x1080','-i',str(work/f'{m}.yuv')]
 r=subprocess.run(args+['-lavfi','ssim','-f','null','-'],capture_output=True,text=True,check=True)
 report[mode]={'ssim':next(x for x in r.stderr.splitlines() if 'SSIM Y:' in x)}
 values=array('H');values.frombytes((work/f'{mode}.yuv').read_bytes());report[mode].update(min=min(values),max=max(values));assert max(values)<=1023
for b in [8,10]:
 fmt='yuv420p' if b==8 else 'yuv420p10le';vals=[32]*256+[80]*64+[180]*64;raw=bytes(vals) if b==8 else array('H',vals).tobytes()
 r=subprocess.run([str(f),'-v','error','-noauto_conversion_filters','-f','rawvideo','-pixel_format',fmt,'-video_size','16x16','-i','pipe:0','-vf','metal_scale=w=8:h=8:backend=1','-f','rawvideo','pipe:1'],input=raw,capture_output=True)
 report['constant'+str(b)]={'exit':r.returncode,'error':r.stderr.decode()[:1000]}
 if not r.returncode:
  expected=[32]*64+[80]*16+[180]*16;exp=bytes(expected) if b==8 else array('H',expected).tobytes();report['constant'+str(b)]['exact']=r.stdout==exp
(work/'report.json').write_text(json.dumps(report,indent=2));print(json.dumps(report,indent=2))
