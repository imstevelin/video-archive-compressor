#!/usr/bin/env python3
"""Identical x265 binary/settings; only Metal arithmetic toggled by environment."""
import argparse,hashlib,json,os,re,statistics,subprocess,time,threading
from pathlib import Path
from system_load import sample,thermal
ROOT=Path(__file__).resolve().parents[3]
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--input',type=Path,required=True);p.add_argument('--size',required=True)
p.add_argument('--depth',type=int,choices=[8,10],default=10)
p.add_argument('--encoder',type=Path,help='Override CLI, e.g. multilib/x265')
p.add_argument('--chroma',choices=['i420','i422','i444'],default='i420');p.add_argument('--frames',type=int,default=24)
p.add_argument('--range',choices=['full','limited'],default='limited')
p.add_argument('--kernel',choices=['me','aq','both','intra','aq-intra','all'],default='me')
p.add_argument('--chroma-pair',action='store_true',help='Submit Cb/Cr in one GPU command')
p.add_argument('--lowres-mvcost',action='store_true',help='GPU MV cost axis lookup and uint16 narrowing')
p.add_argument('--lowres-select',action='store_true',help='GPU total-cost and strict candidate selection in lookahead')
p.add_argument('--lowres-qpel-batch',action='store_true',help='Group original lookahead half/quarter-pel neighbor costs')
p.add_argument('--lowres-qpel',action='store_true',help='GPU lookahead quarter-pel averaging and distortion')
p.add_argument('--subpel-fused',action='store_true',help='Submit requested luma and Cb/Cr phases in one command')
p.add_argument('--gpu-chroma',action='store_true',help='GPU chroma interpolation and SATD')
p.add_argument('--subme',type=int,default=2,choices=range(8))
p.add_argument('--subpel-batch',action='store_true',help='Batch only phases using the requested reference halo')
p.add_argument('--subpel-cache',action='store_true',help='Reuse subpel costs and prediction pixels within motion search')
p.add_argument('--subpel',action='store_true',help='GPU primary luma interpolation and SAD/SATD')
p.add_argument('--verify-subpel',action='store_true')
p.add_argument('--candidate-tiles',action='store_true',help='Prefetch bounded 8x8 integer SAD grids')
p.add_argument('--candidate-cache',action='store_true',help='Reuse immutable SAD candidates within one motionEstimate scope')
p.add_argument('--candidates',action='store_true',help='GPU direct SAD batches in original motion search')
p.add_argument('--verify-candidates',action='store_true',help='Compare each GPU batch against original CPU SAD primitive')
p.add_argument('--lowres',action='store_true',help='Also generate four half-pel planes on GPU')
p.add_argument('--verify-lowres',action='store_true',help='Compare every GPU half-pel pixel against original CPU primitive')
p.add_argument('--hme',action='store_true',help='Exercise the second downsampling level')
p.add_argument('--verify-intra',action='store_true',help='Check every mode cost against original x265 primitives; not a speed test')
p.add_argument('--search',choices=['hex','full'],default='full')
p.add_argument('--qg-size',choices=[8,16,32],type=int,default=32)
p.add_argument('--background-editing',action='store_true',help='Timing is observational, not evidence of isolated speedup')
p.add_argument('--repeat',type=int,default=3);p.add_argument('--output',type=Path,required=True)
a=p.parse_args();
if a.lowres_mvcost:a.lowres_select=True
if a.lowres_select:a.lowres_qpel_batch=True
if a.lowres_qpel_batch:a.lowres_qpel=True
if a.subpel_fused:a.gpu_chroma=True
if a.chroma_pair:a.gpu_chroma=True
if a.gpu_chroma:a.subpel=True
if a.subpel_batch:a.subpel_cache=True
if a.subpel_cache:a.subpel=True
if a.candidate_tiles:a.candidates=True;a.candidate_cache=True

if a.hme and int(a.size.split('x')[1])<540:p.error('x265 disables HME below 540p; select a larger correctness fixture')
a.output.mkdir(parents=True,exist_ok=False)
encoder=a.encoder or ROOT/'.build/x265-metal/10bit/x265';report={'lowres_mvcost':a.lowres_mvcost,'lowres_select':a.lowres_select,'subpel_fused':a.subpel_fused,'lowres_qpel_batch':a.lowres_qpel_batch,'lowres_qpel':a.lowres_qpel,'runs':[],'settings':'software HEVC; medium CRF20; selected integer search; merange12; frame threads1; pools1; WPP off; info off','depth':a.depth,'encoder':str(encoder.relative_to(ROOT)) if encoder.is_relative_to(ROOT) else encoder.name,'verify_intra':a.verify_intra,'lowres':a.lowres,'candidates':a.candidates,'candidate_cache':a.candidate_cache,'candidate_tiles':a.candidate_tiles,'subpel':a.subpel,'subpel_cache':a.subpel_cache,'subpel_batch':a.subpel_batch,'gpu_chroma':a.gpu_chroma,'chroma_pair':a.chroma_pair,'subme':a.subme,'verify_subpel':a.verify_subpel,'verify_candidates':a.verify_candidates,'verify_lowres':a.verify_lowres,'hme':a.hme,'kernel':a.kernel,'search':a.search,'qg_size':a.qg_size,'background_editing':a.background_editing,'thermal_before':thermal(),'baseline_load':sample(exclude=[os.getpid()]),'load_note':'ps CPU is rolling per-process; load average includes benchmark; GPU counters are device aggregate and include all apps; no guaranteed isolation; startup and load sampling included','range':a.range,'chroma':a.chroma,'size':a.size,'input_sha256':hashlib.sha256(a.input.read_bytes()).hexdigest()}
for iteration in range(a.repeat):
 for mode in (['cpu','gpu'] if iteration%2==0 else ['gpu','cpu']):
  out=a.output/f'{mode}-{iteration}.hevc';log=a.output/f'{mode}-{iteration}.log'
  args=[str(encoder),'--input',str(a.input),'--input-res',a.size,'--input-depth',str(a.depth),'--output-depth',str(a.depth),'--input-csp',a.chroma,'--fps','30','--range',a.range,'--frames',str(a.frames),'--preset','medium','--crf','20','--me',a.search,'--qg-size',str(a.qg_size),'--merange','12','--frame-threads','1','--pools','1','--no-wpp','--no-info','--output',str(out)]
  args+=['--subme',str(a.subme)]
  if a.hme:args+=['--hme']
  env=os.environ.copy();env['X265_METAL_ME']='1' if mode=='gpu' and a.kernel in ['me','both','all'] else '0'
  env['X265_METAL_AQ']='1' if mode=='gpu' and a.kernel in ['aq','both','aq-intra','all'] else '0'
  env['X265_METAL_INTRA']='1' if mode=='gpu' and a.kernel in ['intra','aq-intra','all'] else '0'
  env['X265_METAL_VERIFY_INTRA']='1' if mode=='gpu' and a.verify_intra else '0'
  env['X265_METAL_LOWRES_MVCOST']='1' if mode=='gpu' and a.lowres_mvcost else '0'
  env['X265_METAL_LOWRES_SELECT']='1' if mode=='gpu' and a.lowres_select else '0'
  env['X265_METAL_LOWRES_QPEL_BATCH']='1' if mode=='gpu' and a.lowres_qpel_batch else '0'
  env['X265_METAL_LOWRES_QPEL']='1' if mode=='gpu' and a.lowres_qpel else '0'
  env['X265_METAL_VERIFY_LOWRES_QPEL']='1' if mode=='gpu' and a.lowres_qpel and a.verify_lowres else '0'
  env['X265_METAL_SUBPEL_FUSED']='1' if mode=='gpu' and a.subpel_fused else '0'
  env['X265_METAL_CHROMA_PAIR']='1' if mode=='gpu' and a.chroma_pair else '0'
  env['X265_METAL_CHROMA']='1' if mode=='gpu' and a.gpu_chroma else '0'
  env['X265_METAL_SUBPEL_BATCH']='1' if mode=='gpu' and a.subpel_batch else '0'
  env['X265_METAL_SUBPEL_CACHE']='1' if mode=='gpu' and a.subpel_cache else '0'
  env['X265_METAL_SUBPEL']='1' if mode=='gpu' and a.subpel else '0'
  env['X265_METAL_VERIFY_SUBPEL']='1' if mode=='gpu' and a.verify_subpel else '0'
  env['X265_METAL_CANDIDATE_TILES']='1' if mode=='gpu' and a.candidate_tiles else '0'
  env['X265_METAL_CANDIDATE_CACHE']='1' if mode=='gpu' and a.candidate_cache else '0'
  env['X265_METAL_CANDIDATES']='1' if mode=='gpu' and a.candidates else '0'
  env['X265_METAL_VERIFY_CANDIDATES']='1' if mode=='gpu' and a.verify_candidates else '0'
  env['X265_METAL_LOWRES']='1' if mode=='gpu' and a.lowres else '0'
  env['X265_METAL_VERIFY_LOWRES']='1' if mode=='gpu' and a.verify_lowres else '0'
  started=time.perf_counter()
  load=[];stop=threading.Event()
  with log.open('w') as stream:
   process=subprocess.Popen(args,env=env,stdout=stream,stderr=stream)
   def observe():
    while not stop.is_set():
     load.append(sample(exclude=[os.getpid(),process.pid]));stop.wait(1)
   monitor=threading.Thread(target=observe);monitor.start()
   try:
    code=process.wait();assert code==0,f'Encoder exited {code}'
   finally:stop.set();monitor.join()
  if not load:load.append(sample(exclude=[os.getpid()]))
  seconds=time.perf_counter()-started
  entry={'mode':mode,'iteration':iteration,'seconds':seconds,'sha256':hashlib.sha256(out.read_bytes()).hexdigest(),'bytes':out.stat().st_size,'background_samples':load}
  probe=ROOT/'.build/gpu-ffmpeg/bin/ffprobe'
  streams=json.loads(subprocess.check_output([str(probe),'-v','error','-count_frames','-show_streams','-of','json',str(out)]))['streams']
  video=next(x for x in streams if x['codec_type']=='video')
  expected='yuv'+a.chroma[1:]+'p'+('10le' if a.depth==10 else '')
  assert video['pix_fmt'].replace('yuvj','yuv')==expected and int(video['nb_read_frames'])==a.frames, 'Encoded depth/chroma/frame count changed'
  assert video['color_range']==('pc' if a.range=='full' else 'tv'),'Range changed'
  entry['output_video']={k:video.get(k) for k in ['codec_name','width','height','pix_fmt','color_range','nb_read_frames']}
  if mode=='gpu' and a.kernel in ['me','both','all']:
   matches=re.findall(r'x265 Metal SAD completed: calls=(\d+) candidates=(\d+) gpu_seconds=([\d.]+)',log.read_text())
   assert matches,'Encoder did not consume GPU SAD results'
   entry.update(gpu_calls=sum(int(x[0]) for x in matches),gpu_candidates=sum(int(x[1]) for x in matches),gpu_seconds=sum(float(x[2]) for x in matches));assert entry['gpu_calls']>0 and entry['gpu_seconds']>0
  if mode=='gpu' and a.kernel in ['aq','both','aq-intra','all']:
   matches=re.findall(r'x265 Metal AQ completed: frames=(\d+) blocks=(\d+) gpu_seconds=([\d.]+)',log.read_text())
   assert matches,'Encoder did not consume GPU AQ results'
   entry.update(aq_frames=sum(int(x[0]) for x in matches),aq_blocks=sum(int(x[1]) for x in matches),aq_gpu_seconds=sum(float(x[2]) for x in matches));assert entry['aq_frames']==a.frames and entry['aq_gpu_seconds']>0
  if mode=='gpu' and a.kernel in ['intra','aq-intra','all']:
   matches=re.findall(r'x265 Metal intra selected: frames=(\d+) blocks=(\d+) gpu_seconds=([\d.]+)',log.read_text());assert matches,'Encoder did not consume GPU intra costs'
   entry.update(intra_frames=sum(int(x[0]) for x in matches),intra_blocks=sum(int(x[1]) for x in matches),intra_gpu_seconds=sum(float(x[2]) for x in matches));assert entry['intra_frames']==a.frames and entry['intra_gpu_seconds']>0
   if a.verify_intra:
    verified=re.findall(r'x265 Metal intra verified: frame=\d+ costs=(\d+)',log.read_text());entry['verified_mode_costs']=sum(int(x) for x in verified);assert len(verified)==a.frames and entry['verified_mode_costs']==entry['intra_blocks']*35
  if mode=='gpu' and a.lowres:
   matches=re.findall(r'x265 Metal lowres completed: frames=(\d+) pixels=(\d+) gpu_seconds=([\d.]+)',log.read_text());assert matches,'Missing GPU lowres execution'
   entry.update(lowres_frames=sum(int(x[0]) for x in matches),lowres_pixels=sum(int(x[1]) for x in matches),lowres_gpu_seconds=sum(float(x[2]) for x in matches));assert entry['lowres_frames']==a.frames*(2 if a.hme else 1) and entry['lowres_gpu_seconds']>0
   if a.verify_lowres:
    matches=re.findall(r'x265 Metal lowres verified: frame=\d+ pixels=(\d+)',log.read_text());assert len(matches)==entry['lowres_frames'] and sum(int(x) for x in matches)==entry['lowres_pixels'];entry['verified_lowres_pixels']=sum(int(x) for x in matches)
    borders=re.findall(r'x265 Metal lowres verified: frame=\d+ pixels=\d+ border_pixels=(\d+)',log.read_text());assert len(borders)==entry['lowres_frames'];entry['verified_lowres_border_pixels']=sum(int(x) for x in borders)
  if mode=='gpu' and a.candidates:
   matches=re.findall(r'x265 Metal candidates completed: calls=(\d+) candidates=(\d+) main_candidates=(\d+) gpu_seconds=([\d.]+)',log.read_text());assert matches,'Missing direct candidate GPU activity'
   entry.update(candidate_calls=sum(int(x[0]) for x in matches),candidate_costs=sum(int(x[1]) for x in matches),main_candidate_costs=sum(int(x[2]) for x in matches),candidate_gpu_seconds=sum(float(x[3]) for x in matches));assert entry['main_candidate_costs']>0 and entry['candidate_gpu_seconds']>0
   if a.candidate_cache:
    cached=re.findall(r'x265 Metal candidate cache: scopes=(\d+) queries=(\d+) hits=(\d+) skipped_commands=(\d+)',log.read_text());assert cached,'No scoped candidate cache'
    entry.update(cache_queries=sum(int(x[1]) for x in cached),cache_hits=sum(int(x[2]) for x in cached),skipped_commands=sum(int(x[3]) for x in cached));assert entry['cache_hits']>0 and entry['skipped_commands']>0

  if mode=='gpu' and a.candidate_tiles:
   tiled=re.findall(r'x265 Metal candidate tiles: calls=(\d+) candidates=(\d+) gpu_seconds=([\d.]+)',log.read_text());assert tiled,'No tiled SAD GPU execution'
   entry.update(tile_calls=sum(int(x[0]) for x in tiled),tile_costs=sum(int(x[1]) for x in tiled),tile_gpu_seconds=sum(float(x[2]) for x in tiled));assert entry['tile_calls']>0 and entry['tile_gpu_seconds']>0
  if mode=='gpu' and a.subpel:
   matched=re.findall(r'x265 Metal subpel completed: calls=(\d+) pixels=(\d+) gpu_seconds=([\d.]+)',log.read_text());assert matched or a.subpel_fused,'No GPU subpel path'
   entry.update(subpel_calls=sum(int(x[0]) for x in matched),subpel_pixels=sum(int(x[1]) for x in matched),subpel_gpu_seconds=sum(float(x[2]) for x in matched));assert a.subpel_fused or (entry['subpel_calls']>0 and entry['subpel_gpu_seconds']>0)
  if mode=='gpu' and a.subpel_cache:
   hit=re.findall(r'x265 Metal subpel cache: queries=(\d+) hits=(\d+)',log.read_text());assert hit or a.subpel_fused,'No scoped subpel cache'
   entry.update(subpel_cache_queries=sum(int(x[0]) for x in hit),subpel_cache_hits=sum(int(x[1]) for x in hit));assert a.subpel_fused or entry['subpel_cache_hits']>0
  if mode=='gpu' and a.subpel_batch:
   group=re.findall(r'x265 Metal subpel batches: commands=(\d+) phases=(\d+) batched_commands=(\d+)',log.read_text());assert group or a.subpel_fused,'No subpel batch accounting'
   entry.update(subpel_computed_phases=sum(int(x[1]) for x in group),subpel_batched_commands=sum(int(x[2]) for x in group));assert a.subpel_fused or (entry['subpel_batched_commands']>0 and entry['subpel_computed_phases']>entry['subpel_calls'])
  if mode=='gpu' and a.gpu_chroma:
   colored=re.findall(r'x265 Metal chroma completed: calls=(\d+) pixels=(\d+) gpu_seconds=([\d.]+)',log.read_text());assert colored or a.subpel_fused,'No GPU chroma path; select subme>=3'
   entry.update(chroma_calls=sum(int(x[0]) for x in colored),chroma_pixels=sum(int(x[1]) for x in colored),chroma_gpu_seconds=sum(float(x[2]) for x in colored));assert a.subpel_fused or (entry['chroma_calls']>0 and entry['chroma_gpu_seconds']>0)
  if mode=='gpu' and a.chroma_pair:
   paired=re.findall(r'x265 Metal chroma pairs: commands=(\d+) planes=(\d+)',log.read_text());assert paired or a.subpel_fused,'No paired chroma execution'
   entry.update(chroma_pair_commands=sum(int(x[0]) for x in paired),chroma_pair_planes=sum(int(x[1]) for x in paired));assert entry['chroma_pair_planes']==entry['chroma_pair_commands']*2
  if mode=='gpu' and a.chroma_pair and a.subpel_cache:
   cache=re.findall(r'x265 Metal chroma cache: queries=(\d+) hits=(\d+)',log.read_text());assert cache or a.subpel_fused,'No scoped chroma pair cache'
   entry.update(chroma_cache_queries=sum(int(x[0]) for x in cache),chroma_cache_hits=sum(int(x[1]) for x in cache));assert 0<=entry['chroma_cache_hits']<=entry['chroma_cache_queries']
  if mode=='gpu' and a.lowres_qpel:
   qpel=re.findall(r'x265 Metal lowres cost: calls=(\d+) gpu_seconds=([\d.]+)',log.read_text());assert qpel,'No GPU lookahead quarter-pel costs'
   entry.update(lowres_qpel_calls=sum(int(x[0]) for x in qpel),lowres_qpel_gpu_seconds=sum(float(x[1]) for x in qpel));assert entry['lowres_qpel_calls']>0
  if mode=='gpu' and a.lowres_qpel:
   batches=re.findall(r'x265 Metal lowres cost batches: commands=(\d+) candidates=(\d+) batched_commands=(\d+)',log.read_text());assert batches,'No lookahead cost candidate accounting'
   entry.update(lowres_qpel_candidates=sum(int(x[1]) for x in batches),lowres_qpel_batched_commands=sum(int(x[2]) for x in batches));assert sum(int(x[0]) for x in batches)==entry['lowres_qpel_calls']
   if a.lowres_qpel_batch:assert entry['lowres_qpel_batched_commands']>0 and entry['lowres_qpel_candidates']>entry['lowres_qpel_calls']
  if mode=='gpu' and a.subpel_fused:
   fused=re.findall(r'x265 Metal subpel fused: commands=(\d+) planes=(\d+) pixels=(\d+) gpu_seconds=([\d.]+)',log.read_text());assert fused,'No fused luma/chroma compute activity; select subme>=3'
   entry.update(subpel_fused_commands=sum(int(x[0]) for x in fused),subpel_fused_planes=sum(int(x[1]) for x in fused),subpel_fused_pixels=sum(int(x[2]) for x in fused),subpel_fused_gpu_seconds=sum(float(x[3]) for x in fused));assert entry['subpel_fused_commands']>0 and entry['subpel_fused_planes']==3*entry['subpel_fused_commands']
  if mode=='gpu' and a.lowres_select:
   decisions=re.findall(r'x265 Metal lowres decisions: batches=(\d+)',log.read_text());assert decisions,'No GPU lookahead total-cost selection'
   entry['lowres_decision_batches']=sum(int(x) for x in decisions);assert entry['lowres_decision_batches']>0 and entry['lowres_decision_batches']<=entry['lowres_qpel_calls']
  if mode=='gpu' and a.lowres_mvcost:
   lookup=re.findall(r'x265 Metal lowres MV lookup: batches=(\d+)',log.read_text());assert lookup,'No GPU MV lookup'
   entry['lowres_lookup_batches']=sum(map(int,lookup));assert 0<entry['lowres_lookup_batches']<=entry['lowres_decision_batches']
  report['runs'].append(entry);(a.output/'report.partial.json').write_text(json.dumps(report,indent=2));print({k:v for k,v in entry.items() if k!='background_samples'},flush=True)
report['thermal_after']=thermal()
report['medians']={m:statistics.median(x['seconds'] for x in report['runs'] if x['mode']==m) for m in ['cpu','gpu']}
report['identical_bitstream']=len({x['sha256'] for x in report['runs']})==1
(a.output/'report.json').write_text(json.dumps(report,indent=2)+'\n')
assert report['identical_bitstream'],'CPU/GPU encode differs; investigate before promotion'
print('PASS: identical HEVC bitstreams',report['medians'])
