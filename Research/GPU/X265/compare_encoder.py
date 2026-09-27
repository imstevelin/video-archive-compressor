#!/usr/bin/env python3
"""Identical x265 binary/settings; only Metal arithmetic toggled by environment."""
import argparse,hashlib,json,os,re,statistics,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[3]
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--input',type=Path,required=True);p.add_argument('--size',required=True)
p.add_argument('--chroma',choices=['i420','i422'],default='i420');p.add_argument('--frames',type=int,default=24)
p.add_argument('--range',choices=['full','limited'],default='limited')
p.add_argument('--repeat',type=int,default=3);p.add_argument('--output',type=Path,required=True)
a=p.parse_args();a.output.mkdir(parents=True,exist_ok=False)
encoder=ROOT/'.build/x265-metal/10bit/x265';report={'runs':[],'settings':'10bit software HEVC; medium CRF20; full integer search; merange12; frame threads1; pools1; WPP off; info off','range':a.range,'chroma':a.chroma,'size':a.size,'input_sha256':hashlib.sha256(a.input.read_bytes()).hexdigest()}
for iteration in range(a.repeat):
 for mode in (['cpu','gpu'] if iteration%2==0 else ['gpu','cpu']):
  out=a.output/f'{mode}-{iteration}.hevc';log=a.output/f'{mode}-{iteration}.log'
  args=[str(encoder),'--input',str(a.input),'--input-res',a.size,'--input-depth','10','--input-csp',a.chroma,'--fps','30','--range',a.range,'--frames',str(a.frames),'--preset','medium','--crf','20','--me','full','--merange','12','--frame-threads','1','--pools','1','--no-wpp','--no-info','--output',str(out)]
  env=os.environ.copy();env['X265_METAL_ME']='1' if mode=='gpu' else '0'
  started=time.perf_counter()
  with log.open('w') as stream:subprocess.run(args,env=env,stdout=stream,stderr=stream,check=True)
  seconds=time.perf_counter()-started
  entry={'mode':mode,'iteration':iteration,'seconds':seconds,'sha256':hashlib.sha256(out.read_bytes()).hexdigest(),'bytes':out.stat().st_size}
  if mode=='gpu':
   matches=re.findall(r'x265 Metal SAD completed: calls=(\d+) candidates=(\d+) gpu_seconds=([\d.]+)',log.read_text())
   assert matches,'Encoder did not consume GPU SAD results'
   entry.update(gpu_calls=sum(int(x[0]) for x in matches),gpu_candidates=sum(int(x[1]) for x in matches),gpu_seconds=sum(float(x[2]) for x in matches));assert entry['gpu_calls']>0 and entry['gpu_seconds']>0
  report['runs'].append(entry);(a.output/'report.partial.json').write_text(json.dumps(report,indent=2));print(entry,flush=True)
report['medians']={m:statistics.median(x['seconds'] for x in report['runs'] if x['mode']==m) for m in ['cpu','gpu']}
report['identical_bitstream']=len({x['sha256'] for x in report['runs']})==1
(a.output/'report.json').write_text(json.dumps(report,indent=2)+'\n')
assert report['identical_bitstream'],'CPU/GPU encode differs; investigate before promotion'
print('PASS: identical HEVC bitstreams',report['medians'])
