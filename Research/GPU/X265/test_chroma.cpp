// GPL-2.0-or-later. Independent integer interpolation and Walsh transform oracle.
#include "metal_sad.h"
#include <vector>
#include <random>
#include <cstdio>
#include <cstdlib>
#include <algorithm>
static const int filter[8][4]={{0,64,0,0},{-2,58,10,-2},{-4,54,16,-2},{-6,46,28,-4},{-4,36,36,-4},{-4,28,46,-6},{-2,16,54,-4},{-2,10,58,-2}};
template<typename T> void check(int depth,int w,int h,int pattern,int xf,int yf) {
    int ss=w+11,rs=w+23,mask=(1<<depth)-1;std::mt19937 rng(673+w+h+pattern);
    std::vector<T> source(ss*h),reference(rs*(h+12));
    for(size_t i=0;i<source.size();i++)source[i]=T(pattern==0?rng()&mask:pattern==1?mask:(i*11)&mask);
    for(size_t i=0;i<reference.size();i++)reference[i]=T(pattern==0?rng()&mask:pattern==1?(i%2)*mask:(i*31)&mask);
    const T *ref=reference.data()+4*rs+5;std::vector<int> predicted(w*h);uint32_t sad=0,satd=0;
    for(int y=0;y<h;y++)for(int x=0;x<w;x++) {
        int v=0;
        if(!xf&&!yf)v=ref[y*rs+x];
        else if(!yf){for(int k=0;k<4;k++)v+=filter[xf][k]*int(ref[y*rs+x+k-1]);v=(v+32)>>6;}
        else if(!xf){for(int k=0;k<4;k++)v+=filter[yf][k]*int(ref[(y+k-1)*rs+x]);v=(v+32)>>6;}
        else {int shift=depth-8;for(int ky=0;ky<4;ky++){int horizontal=0;for(int kx=0;kx<4;kx++)horizontal+=filter[xf][kx]*int(ref[(y+ky-1)*rs+x+kx-1]);int16_t intermediate=int16_t((horizontal-(8192<<shift))>>shift);v+=filter[yf][ky]*intermediate;}int finalShift=20-depth;v=(v+(1<<(finalShift-1))+(8192<<6))>>finalShift;}
        predicted[y*w+x]=std::max(0,std::min(mask,v));sad+=abs(int(source[y*ss+x])-predicted[y*w+x]);
    }
    for(int by=0;by<h;by+=4)for(int bx=0;bx<w;bx+=4){unsigned total=0;
        for(int ky=0;ky<4;ky++)for(int kx=0;kx<4;kx++){int sum=0;
            for(int y=0;y<4;y++)for(int x=0;x<4;x++){int sign=((__builtin_parity(unsigned(ky&y))+__builtin_parity(unsigned(kx&x)))&1)?-1:1;sum+=sign*(int(source[(by+y)*ss+bx+x])-predicted[(by+y)*w+bx+x]);}total+=abs(sum);
        }satd+=total/2;
    }
    vac_metal_candidate_scope_begin(source.data(),ss,w,h,depth);
    uint32_t costs[2];const void *pixels=nullptr;
    if(!vac_metal_chroma(source.data(),ss,ref,rs,w,h,depth,xf,yf,costs,&pixels)){fprintf(stderr,"Subpel unavailable\n");exit(1);}
    const T *gpu=(const T*)pixels;
    for(int i=0;i<w*h;i++)if(gpu[i]!=predicted[i]){fprintf(stderr,"Prediction mismatch depth%d shape%d,%d phase%d,%d pixel%d cpu%d gpu%d\n",depth,w,h,xf,yf,i,predicted[i],int(gpu[i]));exit(1);}
    if(costs[0]!=sad||costs[1]!=satd){fprintf(stderr,"Distortion mismatch depth%d shape%d,%d phase%d,%d SAD%u/%u SATD%u/%u\n",depth,w,h,xf,yf,sad,costs[0],satd,costs[1]);exit(1);}
    std::vector<T> primaryPrediction(gpu,gpu+w*h),source2(source),reference2(reference);
    for(auto &v:source2)v=T(mask-v);for(auto &v:reference2)v=T(mask-v);
    const T *ref2=reference2.data()+4*rs+5;uint32_t second[2];const void *secondPixels=NULL;
    if(!vac_metal_chroma(source2.data(),ss,ref2,rs,w,h,depth,xf,yf,second,&secondPixels)){puts("Second chroma unavailable");exit(1);}
    std::vector<T> secondaryPrediction((const T*)secondPixels,(const T*)secondPixels+w*h);
    const void *sources[2]={source.data(),source2.data()},*references[2]={ref,ref2},*pairedPixels[2];uint32_t paired[4];
    if(!vac_metal_chroma_pair(sources,ss,references,rs,w,h,depth,xf,yf,paired,pairedPixels)){puts("Pair unavailable");exit(1);}
    if(paired[0]!=sad||paired[1]!=satd||paired[2]!=second[0]||paired[3]!=second[1]||!std::equal(primaryPrediction.begin(),primaryPrediction.end(),(const T*)pairedPixels[0])||!std::equal(secondaryPrediction.begin(),secondaryPrediction.end(),(const T*)pairedPixels[1])){puts("Pair plane/cost/pixel mismatch");exit(1);}
    // A duplicate must survive unrelated GPU buffer overwrites.
    uint32_t duplicate[4];const void *duplicatePixels[2];
    vac_metal_chroma(source.data(),ss,ref,rs,w,h,depth,xf,yf,costs,&pixels);
    if(!vac_metal_chroma_pair(sources,ss,references,rs,w,h,depth,xf,yf,duplicate,duplicatePixels)||!std::equal(paired,paired+4,duplicate)||!std::equal(primaryPrediction.begin(),primaryPrediction.end(),(const T*)duplicatePixels[0])||!std::equal(secondaryPrediction.begin(),secondaryPrediction.end(),(const T*)duplicatePixels[1])){puts("Pair cache mismatch");exit(1);}
    // Same addresses may contain different pixels in a later reference scope.
    vac_metal_candidate_reference(ref,rs,-1,-1,1,1);
    std::fill(source2.begin(),source2.end(),T(0));
    uint32_t changed[2];const void *changedPixels;
    vac_metal_chroma(source2.data(),ss,ref2,rs,w,h,depth,xf,yf,changed,&changedPixels);
    if(!vac_metal_chroma_pair(sources,ss,references,rs,w,h,depth,xf,yf,duplicate,duplicatePixels)||duplicate[2]!=changed[0]||duplicate[3]!=changed[1]){puts("Pair reference rebind stale result");exit(1);}
    vac_metal_candidate_scope_end();
    std::fill(source2.begin(),source2.end(),T(mask));
    vac_metal_candidate_scope_begin(source.data(),ss,w,h,depth);
    vac_metal_chroma(source2.data(),ss,ref2,rs,w,h,depth,xf,yf,changed,&changedPixels);
    if(!vac_metal_chroma_pair(sources,ss,references,rs,w,h,depth,xf,yf,duplicate,duplicatePixels)||duplicate[2]!=changed[0]||duplicate[3]!=changed[1]){puts("Pair next scope stale result");exit(1);}
    vac_metal_candidate_scope_end();
}
int main(){setenv("X265_METAL_SUBPEL","1",1);setenv("X265_METAL_SUBPEL_CACHE","1",1);setenv("X265_METAL_CHROMA_PAIR","1",1);setenv("X265_METAL_CHROMA","1",1);int shapes[][2]={{4,4},{4,8},{8,4},{12,16},{16,12},{32,64}};
for(auto &shape:shapes)for(int p=0;p<3;p++)for(int y=0;y<8;y++)for(int x=0;x<8;x++){check<uint8_t>(8,shape[0],shape[1],p,x,y);check<uint16_t>(10,shape[0],shape[1],p,x,y);}
puts("PASS: 2304 distinct-plane pairs plus chroma 4-tap interpolation/SAD/SATD cases; every pixel, all64 phases, 8/10-bit, rectangles, random/extreme/gradient");}
