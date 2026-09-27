#!/usr/bin/env python3
"""Pinned experimental x265 with GPU integer-motion SAD, not hardware encoding."""
import argparse,json,re,shutil,subprocess
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--multilib',action='store_true',help='Build shared 8/10-bit library for FFmpeg integration')
args=parser.parse_args()
REV='e444744c03978c1fb4e037168967020cf2648427'
work=ROOT/'.build/x265-metal';src=work/'source';assets=ROOT/'Research/GPU/X265'
if not src.exists():
 subprocess.run(['git','clone','--depth','1','--branch','4.2','https://bitbucket.org/multicoreware/x265_git.git',str(src)],check=True)
if subprocess.check_output(['git','rev-parse','HEAD'],cwd=src,text=True).strip()!=REV:raise SystemExit('Unexpected x265 revision')
def save(path,text):
 if not path.exists() or path.read_text()!=text:path.write_text(text)
def original(name):return subprocess.check_output(['git','show',f'HEAD:source/{name}'],cwd=src,text=True)
s=original('encoder/motion.cpp').replace('#include "x265.h"','#include "x265.h"\n#include "metal_sad.h"\n#include <vector>')
s=s.replace('blockwidth = pwidth;', 'blockwidth = pwidth;\n    blockheight = pheight;')
anchor='        for (tmv.y = mvmin_y; tmv.y <= mvmax_y; tmv.y++)'
assert s.count(anchor)==1
s=s.replace(anchor,'''        const uint32_t *gpuCosts = vac_metal_sad(fenc, FENC_STRIDE, fref, stride,
            blockwidth, blockheight, mvmin_x, mvmin_y, mvmax_x, mvmax_y, X265_DEPTH);
        if (gpuCosts)
        {
            // Identical row-major order and strict tie handling to CPU full search.
            for (int y = mvmin_y; y <= mvmax_y; y++)
                for (int x = mvmin_x; x <= mvmax_x; x++)
                {
                    tmv = MV(x, y);
                    int cost = gpuCosts[(y - mvmin_y) * (mvmax_x - mvmin_x + 1) + x - mvmin_x] + mvcost(tmv << 2);
                    COPY2_IF_LT(bcost, cost, bmv, tmv);
                }
            break;
        }
'''+anchor)
# Fuse primary luma subpel interpolation and both distortion metrics on GPU.
a=s.index('int MotionEstimate::subpelCompare(');z=s.index('    ALIGN_VAR_32(pixel, subpelbuf',a)
s=s[:z]+"""    uint32_t gpuCosts[2];const void *gpuPrediction=NULL;
    bool gpuFused=false;int fusedTotal=0;
    if(bChromaSATD && (cmp==sad || cmp==satd))
    {
        int hs=fencPUYuv.m_hChromaShift,vs=fencPUYuv.m_vChromaShift;
        int mvx=qmv.x << (1-hs),mvy=qmv.y << (1-vs);intptr_t cs=ref->reconPic->m_strideC,offset=(mvx>>3)+(mvy>>3)*cs;
        VacMetalPlane planes[3]={
            {fencPUYuv.m_buf[0],fref,fencStride,refStride,blockwidth,blockheight,xFrac,yFrac,8},
            {fencPUYuv.m_buf[1],ref->getCbAddr(ctuAddr,absPartIdx)+offset,fencPUYuv.m_csize,cs,blockwidth>>hs,blockheight>>vs,mvx&7,mvy&7,4},
            {fencPUYuv.m_buf[2],ref->getCrAddr(ctuAddr,absPartIdx)+offset,fencPUYuv.m_csize,cs,blockwidth>>hs,blockheight>>vs,mvx&7,mvy&7,4}};
        uint32_t fusedCosts[6];const void *predictions[3];
        gpuFused=vac_metal_subpel_fused(planes,X265_DEPTH,fusedCosts,predictions);
        if(gpuFused){gpuCosts[0]=fusedCosts[0];gpuCosts[1]=fusedCosts[1];gpuPrediction=predictions[0];fusedTotal=fusedCosts[cmp==satd?1:0]+fusedCosts[3]+fusedCosts[5];}
    }
    bool gpuSubpel = gpuFused || ((cmp == sad || cmp == satd) && vac_metal_subpel(fencPUYuv.m_buf[0],fencStride,fref,refStride,blockwidth,blockheight,X265_DEPTH,xFrac,yFrac,gpuCosts,&gpuPrediction));
    bool verifySubpel = gpuSubpel && getenv("X265_METAL_VERIFY_SUBPEL") && !strcmp(getenv("X265_METAL_VERIFY_SUBPEL"),"1");
    int gpuTotal = gpuFused ? fusedTotal : (gpuSubpel ? gpuCosts[cmp == satd ? 1 : 0] : 0);
    std::vector<pixel> savedLuma;
    if(gpuSubpel && verifySubpel){savedLuma.resize(blockwidth*blockheight);memcpy(savedLuma.data(),gpuPrediction,blockwidth*blockheight*sizeof(pixel));}
    if(gpuSubpel && bChromaSATD && !gpuFused)
    {
        int hs=fencPUYuv.m_hChromaShift,vs=fencPUYuv.m_vChromaShift;
        int mvx=qmv.x << (1-hs),mvy=qmv.y << (1-vs);intptr_t cs=ref->reconPic->m_strideC,offset=(mvx>>3)+(mvy>>3)*cs;
        const pixel *r[2]={ref->getCbAddr(ctuAddr,absPartIdx)+offset,ref->getCrAddr(ctuAddr,absPartIdx)+offset};
        const void *src[2]={fencPUYuv.m_buf[1],fencPUYuv.m_buf[2]},*rp[2]={r[0],r[1]},*pred[2];uint32_t paired[4];
        if(vac_metal_chroma_pair(src,fencPUYuv.m_csize,rp,cs,blockwidth>>hs,blockheight>>vs,X265_DEPTH,mvx&7,mvy&7,paired,pred))gpuTotal+=paired[1]+paired[3];
        else for(int p=0;p<2;p++){uint32_t cc[2];const void *cp=NULL;if(!vac_metal_chroma(fencPUYuv.m_buf[p+1],fencPUYuv.m_csize,r[p],cs,blockwidth>>hs,blockheight>>vs,X265_DEPTH,mvx&7,mvy&7,cc,&cp)){gpuSubpel=false;break;}gpuTotal+=cc[1];}
    }
    if(gpuSubpel && !verifySubpel)return gpuTotal;
"""+s[z:]
a=s.index('int MotionEstimate::subpelCompare(');z=s.index('    if (bChromaSATD)',a)
s=s[:z]+"""    if(gpuSubpel && !bChromaSATD)
    {
        const pixel *pred=savedLuma.data();
        const pixel *cpu=(xFrac|yFrac)?subpelbuf:fref;intptr_t cpuStride=(xFrac|yFrac)?blockwidth:refStride;
        for(int y=0;y<blockheight;y++)for(int x=0;x<blockwidth;x++)if(pred[y*blockwidth+x]!=cpu[y*cpuStride+x]){fprintf(stderr,"Metal subpel prediction mismatch\\n");abort();}
        if((int)gpuCosts[0]!=sad(fencPUYuv.m_buf[0],fencStride,cpu,cpuStride)||(int)gpuCosts[1]!=satd(fencPUYuv.m_buf[0],fencStride,cpu,cpuStride)){fprintf(stderr,"Metal subpel cost mismatch\\n");abort();}
        return gpuCosts[cmp == satd ? 1 : 0];
    }

"""+s[z:]
a=s.index('int MotionEstimate::subpelCompare(');z=s.index('    return cost;',a)
s=s[:z]+"""    if(gpuSubpel && verifySubpel)
    {
        if(cost!=gpuTotal){fprintf(stderr,"Metal chroma combined cost mismatch\\n");abort();}
        return gpuTotal;
    }
"""+s[z:]
# Direct SAD calls cover original hex/dia/umh/star candidate groups.
pos=s.index('int MotionEstimate::motionEstimate(')
brace=s.index('\n{',pos)+2
s=s[:brace]+"""
    vac_metal_candidate_scope_begin(fencPUYuv.m_buf[0],FENC_STRIDE,blockwidth,blockheight,X265_DEPTH);
    struct CandidateScope { ~CandidateScope(){vac_metal_candidate_scope_end();} } candidateScope;
"""+s[brace:]
pos=s.index('int MotionEstimate::motionEstimate(')
a=s.index('    pixel* fref = ',pos);z=s.index(';',a)+1
s=s[:z]+"\n    vac_metal_candidate_reference(fref,stride,mvmin.x,mvmin.y,mvmax.x,mvmax.y);"+s[z:]
s=re.sub(r'\bsad\(fenc,','metalSad(fenc,',s)
s=re.sub(r'\bsad_x3\(fenc,','metalSadX3(fenc,',s)
s=re.sub(r'\bsad_x4\(fenc,','metalSadX4(fenc,',s)
s=s.replace('blockheight = pheight;', 'blockheight = pheight;\n    metalMainPU = ctuAddr >= 0;')
# ctuAddr gets set below dimensions in lookahead overloads; explicit source kind.
s=s.replace('metalMainPU = ctuAddr >= 0;', 'metalMainPU = false;',2)
pos=s.index('void MotionEstimate::setSourcePU(const Yuv&')
s=s[:pos]+s[pos:].replace('metalMainPU = ctuAddr >= 0;', 'metalMainPU = true;',1)
s+="""
int MotionEstimate::metalSad(const pixel *src,intptr_t ss,const pixel *ref,intptr_t rs)
{
    const void *refs[1]={ref};int32_t cost;
    if(!vac_metal_candidates(src,ss,refs,rs,blockwidth,blockheight,1,X265_DEPTH,metalMainPU,&cost))return sad(src,ss,ref,rs);
    if(getenv("X265_METAL_VERIFY_CANDIDATES") && !strcmp(getenv("X265_METAL_VERIFY_CANDIDATES"),"1"))
    {if(cost!=sad(src,ss,ref,rs)){fprintf(stderr,"Metal candidate SAD mismatch\\n");abort();}}
    return cost;
}
void MotionEstimate::metalSadX3(const pixel *src,const pixel *r0,const pixel *r1,const pixel *r2,intptr_t rs,int32_t *costs)
{
    const void *refs[3]={r0,r1,r2};
    if(!vac_metal_candidates(src,FENC_STRIDE,refs,rs,blockwidth,blockheight,3,X265_DEPTH,metalMainPU,costs)){sad_x3(src,r0,r1,r2,rs,costs);return;}
    if(getenv("X265_METAL_VERIFY_CANDIDATES") && !strcmp(getenv("X265_METAL_VERIFY_CANDIDATES"),"1"))
    {int32_t expected[3];sad_x3(src,r0,r1,r2,rs,expected);if(memcmp(expected,costs,sizeof(expected))){fprintf(stderr,"Metal candidate X3 mismatch\\n");abort();}}
}
void MotionEstimate::metalSadX4(const pixel *src,const pixel *r0,const pixel *r1,const pixel *r2,const pixel *r3,intptr_t rs,int32_t *costs)
{
    const void *refs[4]={r0,r1,r2,r3};
    if(!vac_metal_candidates(src,FENC_STRIDE,refs,rs,blockwidth,blockheight,4,X265_DEPTH,metalMainPU,costs)){sad_x4(src,r0,r1,r2,r3,rs,costs);return;}
    if(getenv("X265_METAL_VERIFY_CANDIDATES") && !strcmp(getenv("X265_METAL_VERIFY_CANDIDATES"),"1"))
    {int32_t expected[4];sad_x4(src,r0,r1,r2,r3,rs,expected);if(memcmp(expected,costs,sizeof(expected))){fprintf(stderr,"Metal candidate X4 mismatch\\n");abort();}}
}
"""
h=original('encoder/motion.h').replace('    int blockwidth;', '    bool metalMainPU = false;\n    int metalSad(const pixel *,intptr_t,const pixel *,intptr_t);\n    void metalSadX3(const pixel *,const pixel *,const pixel *,const pixel *,intptr_t,int32_t *);\n    void metalSadX4(const pixel *,const pixel *,const pixel *,const pixel *,const pixel *,intptr_t,int32_t *);\n    int blockwidth;').replace('return sad(fencPUYuv','return metalSad(fencPUYuv')
save(src/'source/encoder/motion.h',h)
# Submit each independent neighbor group in one command. Preserve filtered
# candidate order and strict tie handling; qpel center and neighbors share a batch.
a=s.index('    else if (ref->isLowres)',s.index('int MotionEstimate::motionEstimate('));z=s.index('    else\n    {\n        pixelcmp_t hpelcomp;',a)
s=s[:a]+"""    else if (ref->isLowres)
    {
        MV candidates[9];int directions[9],costs[9],count=0,bdir=0;int32_t mvCosts[9],selection[2];
        bool gpuSelect=getenv("X265_METAL_LOWRES_SELECT") && !strcmp(getenv("X265_METAL_LOWRES_SELECT"),"1");
        bool gpuLookup=gpuSelect && getenv("X265_METAL_LOWRES_MVCOST") && !strcmp(getenv("X265_METAL_LOWRES_MVCOST"),"1");
        for(int i=1;i<=wl.hpel_dirs;i++)
        {
            MV qmv=bmv+square1[i]*2;
            if((qmv.y<qmvmin.y)|(qmv.y>qmvmax.y))continue;
            candidates[count]=qmv;directions[count++]=i;
        }
        if(gpuSelect && !gpuLookup)for(int i=0;i<count;i++)mvCosts[i]=mvcost(candidates[i]);
        bool batch=ref->lowresQPelCosts(fenc,blockOffset,candidates,count,sad,hme,costs,gpuSelect?mvCosts:NULL,bcost,false,gpuSelect?selection:NULL,gpuLookup?m_cost_mvx:NULL,gpuLookup?m_cost_mvy:NULL);
        if(batch && gpuSelect){bcost=selection[0];bdir=selection[1]<0?0:directions[selection[1]];}
        else for(int i=0;i<count;i++)
        {
            int cost=(batch?costs[i]:ref->lowresQPelCost(fenc,blockOffset,candidates[i],sad,hme))+mvcost(candidates[i]);
            COPY2_IF_LT(bcost,cost,bdir,directions[i]);
        }
        bmv+=square1[bdir]*2;
        count=1;candidates[0]=bmv;directions[0]=0;
        for(int i=1;i<=wl.qpel_dirs;i++)
        {
            MV qmv=bmv+square1[i];
            if((qmv.y<qmvmin.y)|(qmv.y>qmvmax.y))continue;
            candidates[count]=qmv;directions[count++]=i;
        }
        if(gpuSelect && !gpuLookup)for(int i=0;i<count;i++)mvCosts[i]=mvcost(candidates[i]);
        batch=ref->lowresQPelCosts(fenc,blockOffset,candidates,count,satd,hme,costs,gpuSelect?mvCosts:NULL,0,true,gpuSelect?selection:NULL,gpuLookup?m_cost_mvx:NULL,gpuLookup?m_cost_mvy:NULL);
        if(batch && gpuSelect){bcost=selection[0];bdir=directions[selection[1]];}
        else {
        bcost=(batch?costs[0]:ref->lowresQPelCost(fenc,blockOffset,bmv,satd,hme))+mvcost(bmv);
        bdir=0;
        for(int i=1;i<count;i++)
        {
            int cost=(batch?costs[i]:ref->lowresQPelCost(fenc,blockOffset,candidates[i],satd,hme))+mvcost(candidates[i]);
            COPY2_IF_LT(bcost,cost,bdir,directions[i]);
        }
        }
        bmv+=square1[bdir];
    }
"""+s[z:]
save(src/'source/encoder/motion.cpp',s)
# Exact quarter-pel lookahead averaging plus SAD/SATD, including even vectors.
h=original('common/lowres.h').replace('#include "mv.h"','#include "mv.h"\n#include "../encoder/metal_sad.h"')
a=h.index('    inline int lowresQPelCost(');z=h.index('\n    }',a)
body=h[a:z]
anchor='        if ((qmv.x | qmv.y) & 1)'
assert body.count(anchor)==1
body=body.replace(anchor,"""        uint32_t gpuCosts[2];const void *gpuPrediction=NULL;
        int hpelA=(qmv.y&2)|((qmv.x&2)>>1),qx=qmv.x+(qmv.x&1),qy=qmv.y+(qmv.y&1);
        pixel *gpuA=plane[hpelA]+blockOffset+(qmv.x>>2)+(qmv.y>>2)*YStride;
        pixel *gpuB=plane[(qy&2)|((qx&2)>>1)]+blockOffset+(qx>>2)+(qy>>2)*YStride;
        bool gpuCost=(comp==primitives.pu[LUMA_8x8].sad || comp==primitives.pu[LUMA_8x8].satd) && vac_metal_lowres_cost(fenc,FENC_STRIDE,gpuA,gpuB,YStride,X265_DEPTH,gpuCosts,&gpuPrediction);
        bool verify=gpuCost && getenv("X265_METAL_VERIFY_LOWRES_QPEL") && !strcmp(getenv("X265_METAL_VERIFY_LOWRES_QPEL"),"1");
        if(gpuCost && !verify)return gpuCosts[comp==primitives.pu[LUMA_8x8].satd?1:0];
"""+anchor)
body=body.replace('            return comp(fenc, FENC_STRIDE, subpelbuf, 8);',"""            if(verify){const pixel *p=(const pixel*)gpuPrediction;for(int i=0;i<64;i++)if(p[i]!=subpelbuf[i]){fprintf(stderr,"Metal lowres quarter-pel pixel mismatch\\n");abort();}}
            int cost=comp(fenc,FENC_STRIDE,subpelbuf,8);
            if(verify && cost!=(int)gpuCosts[comp==primitives.pu[LUMA_8x8].satd?1:0]){fprintf(stderr,"Metal lowres quarter-pel cost mismatch\\n");abort();}
            return gpuCost?gpuCosts[comp==primitives.pu[LUMA_8x8].satd?1:0]:cost;""")
body=body.replace('            return comp(fenc, FENC_STRIDE, fref, YStride);',"""            if(verify){const pixel *p=(const pixel*)gpuPrediction;for(int y=0;y<8;y++)for(int x=0;x<8;x++)if(p[y*8+x]!=fref[y*YStride+x]){fprintf(stderr,"Metal lowres even-pel pixel mismatch\\n");abort();}}
            int cost=comp(fenc,FENC_STRIDE,fref,YStride);
            if(verify && cost!=(int)gpuCosts[comp==primitives.pu[LUMA_8x8].satd?1:0]){fprintf(stderr,"Metal lowres even-pel cost mismatch\\n");abort();}
            return gpuCost?gpuCosts[comp==primitives.pu[LUMA_8x8].satd?1:0]:cost;""")
h=h[:a]+body+h[z:]
a=h.index('    inline int lowresQPelCost(');z=h.index('\n};',a)
h=h[:z]+"""
    inline bool lowresQPelCosts(pixel *fenc,intptr_t blockOffset,const MV *mvs,int count,pixelcmp_t comp,bool hme,int *costs,const int32_t *mvCosts=NULL,int baseline=0,bool center=false,int32_t *selection=NULL,const uint16_t *costX=NULL,const uint16_t *costY=NULL)
    {
        if(count<1 || count>9 || (comp!=primitives.pu[LUMA_8x8].sad && comp!=primitives.pu[LUMA_8x8].satd))return false;
        intptr_t stride=hme?lumaStride/2:lumaStride;pixel **plane=hme?lowerResPlane:lowresPlane;
        const void *refsA[9],*refsB[9];
        for(int i=0;i<count;i++)
        {
            const MV &mv=mvs[i];int x=mv.x+(mv.x&1),y=mv.y+(mv.y&1);
            refsA[i]=plane[(mv.y&2)|((mv.x&2)>>1)]+blockOffset+(mv.x>>2)+(mv.y>>2)*stride;
            refsB[i]=plane[(y&2)|((x&2)>>1)]+blockOffset+(x>>2)+(y>>2)*stride;
        }
        uint32_t gpuCosts[18];const void *predictions=NULL;
        int32_t xy[18];int minX=mvs[0].x,maxX=minX,minY=mvs[0].y,maxY=minY;
        for(int i=0;i<count;i++){xy[i*2]=mvs[i].x;xy[i*2+1]=mvs[i].y;minX=x265_min(minX,mvs[i].x);maxX=x265_max(maxX,mvs[i].x);minY=x265_min(minY,mvs[i].y);maxY=x265_max(maxY,mvs[i].y);}
        VacMetalMvLookup table={costX?costX+minX:NULL,costY?costY+minY:NULL,xy,minX,minY,maxX-minX+1,maxY-minY+1};
        bool ready;
        if(costX && costY)ready=vac_metal_lowres_lookup(fenc,FENC_STRIDE,refsA,refsB,stride,X265_DEPTH,count,&table,comp==primitives.pu[LUMA_8x8].satd?1:0,baseline,center,gpuCosts,&predictions,selection);
        else ready=selection?vac_metal_lowres_select(fenc,FENC_STRIDE,refsA,refsB,stride,X265_DEPTH,count,mvCosts,comp==primitives.pu[LUMA_8x8].satd?1:0,baseline,center,gpuCosts,&predictions,selection):vac_metal_lowres_cost_batch(fenc,FENC_STRIDE,refsA,refsB,stride,X265_DEPTH,count,gpuCosts,&predictions);
        if(!ready)return false;
        bool verify=getenv("X265_METAL_VERIFY_LOWRES_QPEL") && !strcmp(getenv("X265_METAL_VERIFY_LOWRES_QPEL"),"1");
        for(int i=0;i<count;i++)
        {
            costs[i]=gpuCosts[i*2+(comp==primitives.pu[LUMA_8x8].satd?1:0)];
            if(verify)
            {
                ALIGN_VAR_16(pixel, expected[64]);const pixel *a=(const pixel*)refsA[i],*b=(const pixel*)refsB[i];
                if((mvs[i].x|mvs[i].y)&1)primitives.pu[LUMA_8x8].pixelavg_pp[NONALIGNED](expected,8,a,stride,b,stride,32);
                else for(int y=0;y<8;y++)memcpy(expected+y*8,a+y*stride,8*sizeof(pixel));
                if(memcmp(expected,(const pixel*)predictions+i*64,sizeof(expected)) || comp(fenc,FENC_STRIDE,expected,8)!=costs[i]){fprintf(stderr,"Metal lowres candidate batch mismatch\\n");abort();}
            }
        }
        if(verify && selection){int32_t expectedMv[9];for(int i=0;i<count;i++)expectedMv[i]=(costX && costY)?uint16_t(costX[mvs[i].x]+costY[mvs[i].y]):mvCosts[i];int best=center?costs[0]+expectedMv[0]:baseline,index=center?0:-1;for(int i=center?1:0;i<count;i++){int total=costs[i]+expectedMv[i];if(total<best){best=total;index=i;}}if(best!=selection[0] || index!=selection[1]){fprintf(stderr,"Metal lowres decision mismatch\\n");abort();}}
        return true;
    }
"""+h[z:];save(src/'source/common/lowres.h',h)
s=original('encoder/CMakeLists.txt')+'\ntarget_sources(encoder PRIVATE metal_sad.mm)\nset_source_files_properties(metal_sad.mm PROPERTIES COMPILE_FLAGS \"-std=c++11\")\n';save(src/'source/encoder/CMakeLists.txt',s)
s=original('CMakeLists.txt').replace('project (x265)','project (x265)\nenable_language(OBJCXX)\nlist(APPEND PLATFORM_LIBS "-framework Foundation" "-framework Metal")');save(src/'source/CMakeLists.txt',s)
for name in ['metal_sad.h','metal_sad.mm']:save(src/'source/encoder'/name,(assets/name).read_text())
shader=(assets/'metal_sad.metal').read_text();save(src/'source/encoder/metal_sad_shader.h','static const char *metal_sad_shader =\n'+'\n'.join(json.dumps(x+'\n') for x in shader.splitlines())+';\n')
s=original('encoder/slicetype.cpp').replace('#include "slicetype.h"','#include "slicetype.h"\n#include "metal_sad.h"')
anchor='    intptr_t stride = curFrame->m_fencPic->m_stride;'
pos=s.index(anchor,s.index('uint32_t LookaheadTLD::acEnergyCu('))
s=s[:pos]+"""    if (const uint64_t *stats = vac_metal_aq_get(curFrame->m_fencPic->m_picOrg[0], blockX, blockY, qgSize))
    {
        uint32_t energy = acEnergyVar(curFrame, stats[0], qgSize == 8 ? 6 : 8, 0);
        if (csp != X265_CSP_I400 && curFrame->m_fencPic->m_picCsp != X265_CSP_I400)
        {
            int shift = qgSize == 8 ? 4 : 6;
            if (csp == X265_CSP_I444) shift = qgSize == 8 ? 6 : 8;
            energy += acEnergyVar(curFrame, stats[1], shift, 1);
            energy += acEnergyVar(curFrame, stats[2], shift, 2);
        }
        return energy;
    }
"""+s[pos:]
anchor='void LookaheadTLD::calcAdaptiveQuantFrame(Frame *curFrame, x265_param* param)\n{'
assert s.count(anchor)==1
s=s.replace(anchor,anchor+"""
    const void *planes[3] = {curFrame->m_fencPic->m_picOrg[0],curFrame->m_fencPic->m_picOrg[1],curFrame->m_fencPic->m_picOrg[2]};
    const intptr_t strides[3] = {curFrame->m_fencPic->m_stride,curFrame->m_fencPic->m_strideC,curFrame->m_fencPic->m_strideC};
    vac_metal_aq_begin(planes,strides,curFrame->m_fencPic->m_picWidth,curFrame->m_fencPic->m_picHeight,
        curFrame->m_fencPic->m_picCsp == X265_CSP_I400 ? X265_CSP_I400 : param->internalCsp,X265_DEPTH,param->rc.qgSize);
    struct AQScope { ~AQScope() { vac_metal_aq_end(); } } aqScope;
""")
# GPU performs original adaptive intra search; debug checks every mode on CPU.
a=s.index('void LookaheadTLD::lowresIntraEstimate(');z=s.index('uint32_t LookaheadTLD::weightCostLuma(',a)
part=s[a:z]
part=part.replace('    ALIGN_VAR_32(pixel, prediction', '    const uint32_t *gpuSelected = vac_metal_intra_select(fenc.lowresPlane[0], fenc.lumaStride, widthInCU, heightInCU, X265_DEPTH);\n    const bool verifyGPU = gpuSelected && getenv("X265_METAL_VERIFY_INTRA") && !strcmp(getenv("X265_METAL_VERIFY_INTRA"), "1");\n    const uint32_t *gpuIntra = verifyGPU ? vac_metal_intra(fenc.lowresPlane[0], fenc.lumaStride, widthInCU, heightInCU, X265_DEPTH) : NULL;\n    ALIGN_VAR_32(pixel, prediction',1)
part=part.replace('            /* copy fenc pixels */', """            int icost = me.COST_MAX;
            uint32_t ilowmode = 0;
            if (gpuSelected && !verifyGPU)
            {
                icost = gpuSelected[cuXY * 2];
                ilowmode = gpuSelected[cuXY * 2 + 1];
            }
            else
            {
            /* copy fenc pixels */""",1)
part=part.replace('            int cost, icost = me.COST_MAX;\n            uint32_t ilowmode = 0;', """            if (verifyGPU)
            {
                for (int m = 0; m < 35; m++)
                {
                    int filter = m == 0 || (g_intraFilterFlags[m] & cuSize);
                    primitives.cu[sizeIdx].intra_pred[m](prediction, cuSize, neighbours[filter], m >= 2 ? m : 0, m != 0);
                    int expected = satd(fencIntra, cuSize, prediction, cuSize);
                    if (expected != (int)gpuIntra[cuXY * 35 + m])
                    {
                        fprintf(stderr, "Metal intra mismatch: frame=%d block=%d mode=%d cpu=%d gpu=%u\\n", fenc.frameNum, cuXY, m, expected, gpuIntra[cuXY * 35 + m]);
                        abort();
                    }
                }
            }
            int cost;""")
part=part.replace('            icost += intraPenalty', """            }
            if (verifyGPU && ((int)gpuSelected[cuXY * 2] != icost || gpuSelected[cuXY * 2 + 1] != ilowmode))
            {
                fprintf(stderr, "Metal intra selection mismatch: frame=%d block=%d\\n", fenc.frameNum, cuXY);
                abort();
            }
            icost += intraPenalty""",1)
part=part.replace('    fenc.costEst[0][0] = costEst;', '    if (verifyGPU) fprintf(stderr, "x265 Metal intra verified: frame=%d costs=%d\\n", fenc.frameNum, widthInCU * heightInCU * 35);\n    fenc.costEst[0][0] = costEst;')
s=s[:a]+part+s[z:]
save(src/'source/encoder/slicetype.cpp',s)
# Keep CPU primitive as an independent verification oracle, including NEON.
s=original('common/lowres.cpp').replace('#include "picyuv.h"','#include "picyuv.h"\n#include "../encoder/metal_sad.h"\n#include <vector>')
for primitive in ['frameInitLowres','frameInitLowerRes']:
 start=s.index('        primitives.'+primitive+'(') if primitive=='frameInitLowerRes' else s.index('    primitives.'+primitive+'(')
 callEnd=s.index(';',start)+1
 call=s[start:callEnd].strip()
 if primitive=='frameInitLowres':
  srcptr='origPic->m_picOrg[0]';srcstride='origPic->m_stride';dst='lowresPlane';stride='lumaStride';width='width';height='lines';mx='origPic->m_lumaMarginX';my='origPic->m_lumaMarginY'
 else:
  srcptr='lowresPlane[0]';srcstride='lumaStride';dst='lowerResPlane';stride='lumaStride/2';width='width/2';height='lines/2';mx='origPic->m_lumaMarginX/2';my='origPic->m_lumaMarginY/2'
 end=s.index(';',s.index('extendPicBorder('+dst+'[3]',callEnd))+1
 border=s[s.index('extendPicBorder('+dst+'[0]',callEnd):end]
 replacement=f"""    {{
        void *dest[4] = {{{dst}[0],{dst}[1],{dst}[2],{dst}[3]}};
        if (!vac_metal_lowres({srcptr},{srcstride},dest,{stride},{width},{height},X265_DEPTH,{mx},{my}))
        {{
            {call}
            {border}
        }}
        else if (getenv("X265_METAL_VERIFY_LOWRES") && !strcmp(getenv("X265_METAL_VERIFY_LOWRES"),"1"))
        {{
            const int w={width},h={height},mx={mx},my={my};
            const intptr_t ds={stride};const size_t planeSize=ds*(h+2*my),origin=my*ds+mx;
            std::vector<pixel> expected(planeSize*4);
            for(int p=0;p<4;p++)memcpy(expected.data()+p*planeSize,{dst}[p]-origin,planeSize*sizeof(pixel));
            pixel *out[4]={{expected.data()+origin,expected.data()+planeSize+origin,expected.data()+2*planeSize+origin,expected.data()+3*planeSize+origin}};
            primitives.{primitive}({srcptr},out[0],out[1],out[2],out[3],{srcstride},ds,w,h);
            for(int p=0;p<4;p++)extendPicBorder(out[p],ds,w,h,mx,my);
            for(int p=0;p<4;p++)for(int y=-my;y<h+my;y++)for(int x=-mx;x<ds-mx;x++)
                if(out[p][y*ds+x] != {dst}[p][y*ds+x])
                {{fprintf(stderr,"Metal lowres mismatch: frame=%d plane=%d x=%d y=%d\\n",poc,p,x,y);abort();}}
            fprintf(stderr,"x265 Metal lowres verified: frame=%d pixels=%d border_pixels=%d\\n",poc,w*h*4,((w+2*mx)*(h+2*my)-w*h)*4);
        }}
    }}"""
 s=s[:start]+replacement+s[end:]
save(src/'source/common/lowres.cpp',s)
def build_variant(name,flags):
 build=work/name;build.mkdir(parents=True,exist_ok=True)
 subprocess.run(['cmake','-S',str(src/'source'),'-B',str(build),'-DCMAKE_BUILD_TYPE=Release','-DCMAKE_POLICY_VERSION_MINIMUM=3.5','-DENABLE_ASSEMBLY=ON','-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0']+flags,check=True)
 subprocess.run(['cmake','--build',str(build),'-j','2'],check=True)
 return build
if args.multilib:
 ten=build_variant('10bit-api',['-DHIGH_BIT_DEPTH=ON','-DEXPORT_C_API=OFF','-DENABLE_SHARED=OFF','-DENABLE_CLI=OFF'])
 build=build_variant('multilib',['-DHIGH_BIT_DEPTH=OFF','-DEXPORT_C_API=ON','-DENABLE_SHARED=ON','-DENABLE_CLI=ON','-DLINKED_10BIT=ON','-DEXTRA_LIB='+str(ten/'libx265.a')])
else:
 build=build_variant('10bit',['-DHIGH_BIT_DEPTH=ON','-DENABLE_SHARED=ON','-DENABLE_CLI=ON'])
if args.multilib:
 include=work/'include';include.mkdir(exist_ok=True)
 save(include/'x265.h',(src/'source/x265.h').read_text())
 save(include/'x265_config.h',(build/'x265_config.h').read_text())
 pkg=work/'pkgconfig';pkg.mkdir(exist_ok=True)
 save(pkg/'x265.pc',f'prefix={work}\nlibdir={build}\nincludedir={include}\n\nName: x265\nDescription: experimental Metal software HEVC encoder\nVersion: 4.2\nLibs: -L${{libdir}} -lx265\nCflags: -I${{includedir}}\n')
print(build/'x265')
