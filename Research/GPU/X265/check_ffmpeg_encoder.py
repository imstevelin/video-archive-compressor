#!/usr/bin/env python3
"""Exercise Metal AQ through FFmpeg libx265, with 8/10-bit output and audio."""
import argparse,hashlib,json,os,re,subprocess
from pathlib import Path
from system_load import sample,thermal
ROOT=Path(__file__).resolve().parents[3]
p=argparse.ArgumentParser(description=__doc__);p.add_argument('--output',type=Path,required=True)
p.add_argument('--frames',type=int,default=24);p.add_argument('--chroma-pair',action='store_true',help='Submit Cb/Cr in one GPU command')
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
p.add_argument('--candidate-cache',action='store_true')
p.add_argument('--candidates',action='store_true',help='Use GPU SAD in original hex motion search')
p.add_argument('--lowres',action='store_true',help='Also generate lookahead planes on GPU')
p.add_argument('--intra',action='store_true',help='Also use GPU lowres intra predictions, SATD and mode search')
p.add_argument('--input8',type=Path,required=True);p.add_argument('--input10',type=Path,required=True)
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
a.output.mkdir(parents=True,exist_ok=False)
f=ROOT/'.build/gpu-encoder-ffmpeg/bin/ffmpeg-metal';probe=f.parent/'ffprobe'
report={'lowres_mvcost':a.lowres_mvcost,'lowres_select':a.lowres_select,'subpel_fused':a.subpel_fused,'lowres_qpel_batch':a.lowres_qpel_batch,'lowres_qpel':a.lowres_qpel,'frames':a.frames,'candidate_cache':a.candidate_cache,'candidate_tiles':a.candidate_tiles,'subpel':a.subpel,'subpel_cache':a.subpel_cache,'subpel_batch':a.subpel_batch,'gpu_chroma':a.gpu_chroma,'chroma_pair':a.chroma_pair,'subme':a.subme,'verify_subpel':a.verify_subpel,'scope':'Short-clip correctness integration only; synthetic test-tone audio; user editing; not speed evidence','gpu_intra':a.intra,'gpu_lowres':a.lowres,'gpu_candidates':a.candidates,'load_before':sample(exclude=[os.getpid()]),'thermal_before':thermal(),'runs':[]}
report['linkage']=subprocess.check_output(['otool','-L',str(f)],text=True)
for depth,source,size,fmt,cr in [(8,a.input8,'320x192','yuv420p','tv'),(10,a.input10,'320x180','yuv422p10le','pc')]:
 hashes=[]
 for mode in ['cpu','gpu']:
  out=a.output/f'{depth}-{mode}.mp4';log=a.output/f'{depth}-{mode}.log'
  env=os.environ.copy();env['X265_METAL_ME']='0';env['X265_METAL_AQ']='1' if mode=='gpu' else '0'
  env['X265_METAL_LOWRES_MVCOST']='1' if mode=='gpu' and a.lowres_mvcost else '0'
  env['X265_METAL_LOWRES_SELECT']='1' if mode=='gpu' and a.lowres_select else '0'
  env['X265_METAL_LOWRES_QPEL_BATCH']='1' if mode=='gpu' and a.lowres_qpel_batch else '0'
  env['X265_METAL_LOWRES_QPEL']='1' if mode=='gpu' and a.lowres_qpel else '0'
  env['X265_METAL_VERIFY_LOWRES_QPEL']='0'
  env['X265_METAL_SUBPEL_FUSED']='1' if mode=='gpu' and a.subpel_fused else '0'
  env['X265_METAL_CHROMA_PAIR']='1' if mode=='gpu' and a.chroma_pair else '0'
  env['X265_METAL_CHROMA']='1' if mode=='gpu' and a.gpu_chroma else '0'
  env['X265_METAL_SUBPEL_BATCH']='1' if mode=='gpu' and a.subpel_batch else '0'
  env['X265_METAL_SUBPEL_CACHE']='1' if mode=='gpu' and a.subpel_cache else '0'
  env['X265_METAL_SUBPEL']='1' if mode=='gpu' and a.subpel else '0'
  env['X265_METAL_VERIFY_SUBPEL']='1' if mode=='gpu' and a.verify_subpel else '0'
  env['X265_METAL_CANDIDATE_TILES']='1' if mode=='gpu' and a.candidate_tiles else '0'
  env['X265_METAL_CANDIDATE_CACHE']='1' if mode=='gpu' and a.candidate_cache else '0'
  env['X265_METAL_CANDIDATES']='1' if mode=='gpu' and a.candidates else '0';env['X265_METAL_VERIFY_CANDIDATES']='0'
  env['X265_METAL_LOWRES']='1' if mode=='gpu' and a.lowres else '0';env['X265_METAL_VERIFY_LOWRES']='0'
  env['X265_METAL_INTRA']='1' if mode=='gpu' and a.intra else '0';env['X265_METAL_VERIFY_INTRA']='0'
  args=[str(f),'-v','info','-nostdin','-n','-hwaccel','none','-f','rawvideo','-pixel_format',fmt,'-video_size',size,'-framerate','30','-i',str(source),'-f','lavfi','-i','sine=frequency=440:sample_rate=48000','-map','0:v:0','-map','1:a:0','-frames:v',str(a.frames),'-t',str(a.frames/30),'-c:v','libx265','-preset','medium','-crf','20','-x265-params','info=0:frame-threads=1:pools=1:wpp=0:subme='+str(a.subme)+':range='+('full' if cr=='pc' else 'limited'),'-pix_fmt',fmt,'-color_range',cr,'-c:a','aac','-b:a','192k','-tag:v','hvc1',str(out)]
  with log.open('w') as stream:subprocess.run(args,env=env,stdout=stream,stderr=stream,check=True)
  streams=json.loads(subprocess.check_output([str(probe),'-v','error','-count_frames','-show_streams','-of','json',str(out)]))['streams'];v=next(x for x in streams if x['codec_type']=='video');audio=next(x for x in streams if x['codec_type']=='audio')
  assert v['codec_name']=='hevc' and v['pix_fmt'].replace('yuvj','yuv')==fmt and v['color_range']==cr and int(v['nb_read_frames'])==a.frames
  assert audio['codec_name']=='aac' and audio['sample_rate']=='48000'
  digest=hashlib.sha256(out.read_bytes()).hexdigest();hashes.append(digest)
  entry={'depth':depth,'mode':mode,'output_sha256':digest,'video':{k:v.get(k) for k in ['codec_name','width','height','pix_fmt','color_range','nb_read_frames']},'audio':{k:audio.get(k) for k in ['codec_name','sample_rate','channels','duration']},'load_after':sample(exclude=[os.getpid()])}
  if mode=='gpu':
   matches=re.findall(r'x265 Metal AQ completed: frames=(\d+) blocks=(\d+) gpu_seconds=([\d.]+)',log.read_text());assert matches,'Missing GPU encoder activity'
   entry.update(aq_frames=sum(int(x[0]) for x in matches),aq_blocks=sum(int(x[1]) for x in matches),aq_gpu_seconds=sum(float(x[2]) for x in matches));assert entry['aq_frames']==a.frames and entry['aq_gpu_seconds']>0
  if mode=='gpu' and a.candidates:
   matches=re.findall(r'x265 Metal candidates completed: calls=(\d+) candidates=(\d+) main_candidates=(\d+) gpu_seconds=([\d.]+)',log.read_text());assert matches,'Missing GPU candidate SAD activity'
   entry.update(candidate_calls=sum(int(x[0]) for x in matches),candidate_costs=sum(int(x[1]) for x in matches),main_candidate_costs=sum(int(x[2]) for x in matches),candidate_gpu_seconds=sum(float(x[3]) for x in matches));assert entry['main_candidate_costs']>0 and entry['candidate_gpu_seconds']>0
  if mode=='gpu' and a.candidate_cache:
   cached=re.findall(r'x265 Metal candidate cache: scopes=(\d+) queries=(\d+) hits=(\d+) skipped_commands=(\d+)',log.read_text());assert cached,'No scoped cache usage'
   entry.update(cache_queries=sum(int(x[1]) for x in cached),cache_hits=sum(int(x[2]) for x in cached),skipped_commands=sum(int(x[3]) for x in cached));assert entry['cache_hits']>0 and entry['skipped_commands']>0
  if mode=='gpu' and a.lowres:
   matches=re.findall(r'x265 Metal lowres completed: frames=(\d+) pixels=(\d+) gpu_seconds=([\d.]+)',log.read_text());assert matches,'Missing GPU lowres execution'
   entry.update(lowres_frames=sum(int(x[0]) for x in matches),lowres_pixels=sum(int(x[1]) for x in matches),lowres_gpu_seconds=sum(float(x[2]) for x in matches));assert entry['lowres_frames']==a.frames and entry['lowres_gpu_seconds']>0
  if mode=='gpu' and a.intra:
   matches=re.findall(r'x265 Metal intra selected: frames=(\d+) blocks=(\d+) gpu_seconds=([\d.]+)',log.read_text());assert matches,'Missing GPU intra selection'
   entry.update(intra_frames=sum(int(x[0]) for x in matches),intra_blocks=sum(int(x[1]) for x in matches),intra_gpu_seconds=sum(float(x[2]) for x in matches));assert entry['intra_frames']==a.frames and entry['intra_gpu_seconds']>0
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
  report['runs'].append(entry);(a.output/'report.partial.json').write_text(json.dumps(report,indent=2));print(depth,mode,entry['video'],flush=True)
 assert len(set(hashes))==1,'FFmpeg CPU/GPU complete MP4 differs'
report['identical_mp4_per_depth']=True;report['thermal_after']=thermal();(a.output/'report.json').write_text(json.dumps(report,indent=2)+'\n');print('PASS: FFmpeg software HEVC 8/10-bit, exact MP4 per depth, AAC retained, GPU AQ active')
