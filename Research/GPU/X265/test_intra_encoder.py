#!/usr/bin/env python3
"""Original x265 primitives verify every 35 cost and final GPU mode decision."""
import argparse,array,json,random,subprocess,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[3]
p=argparse.ArgumentParser(description=__doc__);p.add_argument('--output',type=Path,required=True);p.add_argument('--chroma-pair',action='store_true',help='Submit Cb/Cr in one GPU command')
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
p.add_argument('--candidate-cache',action='store_true');p.add_argument('--candidates',action='store_true');p.add_argument('--size',default='128x96');p.add_argument('--lowres',action='store_true');p.add_argument('--hme',action='store_true');p.add_argument('--encoder',type=Path,required=True)
a=p.parse_args();a.output.mkdir(parents=True,exist_ok=False)
report={'scope':'Correctness only; 6-frame extreme/padded/random clips, user editing; timing not acceleration evidence','runs':[]}
for depth in [8,10]:
 rng=random.Random(8821);mask=(1<<depth)-1;width,height=map(int,a.size.split('x'));frames=6;vals=[]
 for frame in range(frames):
  for pw,ph in [(width,height),(width//2,height//2),(width//2,height//2)]:
   for y in range(ph):
    for x in range(pw):
     if frame==0:value=0
     elif frame==1:value=mask
     elif frame==2:value=mask if (x//16+y//16)%2 else 0
     elif frame==3:value=mask if (x//2+y//2)%2 else 0
     elif frame==4:value=(x*11+y*29)&mask
     else:value=rng.randrange(mask+1)
     vals.append(value)
 source=a.output/f'extreme-{depth}.yuv';source.write_bytes(bytes(vals) if depth==8 else array.array('H',vals).tobytes())
 work=a.output/f'check-{depth}'
 args=[sys.executable,str(ROOT/'Research/GPU/X265/compare_encoder.py'),'--encoder',str(a.encoder),'--input',str(source),'--size',f'{width}x{height}','--depth',str(depth),'--frames',str(frames),'--kernel','aq-intra','--search','hex','--verify-intra','--background-editing','--repeat','1','--output',str(work)]
 args+=['--subme',str(a.subme)]
 if a.lowres_mvcost:args+=['--lowres-mvcost']
 if a.lowres_select:args+=['--lowres-select']
 if a.lowres_qpel_batch:args+=['--lowres-qpel-batch']
 if a.lowres_qpel:args+=['--lowres-qpel']
 if a.subpel_fused:args+=['--subpel-fused']
 if a.chroma_pair:args+=['--chroma-pair']
 if a.gpu_chroma:args+=['--gpu-chroma']
 if a.subpel_batch:args+=['--subpel-batch']
 if a.subpel_cache:args+=['--subpel-cache']
 if a.subpel:args+=['--subpel']
 if a.verify_subpel:args+=['--verify-subpel']
 if a.candidate_tiles:args+=['--candidate-tiles']
 if a.candidate_cache:args+=['--candidate-cache']
 if a.candidates:args+=['--candidates','--verify-candidates']
 if a.lowres:args+=['--lowres','--verify-lowres']
 if a.hme:args+=['--hme']
 subprocess.run(args,check=True)
 r=json.loads((work/'report.json').read_text());assert r['identical_bitstream'];report['runs'].append(r)
(a.output/'report.json').write_text(json.dumps(report,indent=2)+'\n');print('PASS: 8/10-bit extreme/gradient/random inputs; every mode cost and final GPU selection match original x265; identical HEVC')
