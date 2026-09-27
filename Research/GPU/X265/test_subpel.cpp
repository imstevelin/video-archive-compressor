// GPL-2.0-or-later. Independent integer interpolation and Walsh transform oracle.
#include "metal_sad.h"
#include <vector>
#include <random>
#include <cstdio>
#include <cstdlib>
#include <algorithm>
static const int filter[4][8]={{0,0,0,64,0,0,0,0},{-1,4,-10,58,17,-5,1,0},{-1,4,-11,40,40,-11,4,-1},{0,1,-5,17,58,-10,4,-1}};
template<typename T> void check(int depth,int w,int h,int pattern,int xf,int yf) {
    int ss=w+11,rs=w+23,mask=(1<<depth)-1;std::mt19937 rng(673+w+h+pattern);
    std::vector<T> source(ss*h),reference(rs*(h+12));
    for(size_t i=0;i<source.size();i++)source[i]=T(pattern==0?rng()&mask:pattern==1?mask:(i*11)&mask);
    for(size_t i=0;i<reference.size();i++)reference[i]=T(pattern==0?rng()&mask:pattern==1?(i%2)*mask:(i*31)&mask);
    const T *ref=reference.data()+4*rs+5;std::vector<int> predicted(w*h);uint32_t sad=0,satd=0;
    for(int y=0;y<h;y++)for(int x=0;x<w;x++) {
        int v=0;
        if(!xf&&!yf)v=ref[y*rs+x];
        else if(!yf){for(int k=0;k<8;k++)v+=filter[xf][k]*int(ref[y*rs+x+k-3]);v=(v+32)>>6;}
        else if(!xf){for(int k=0;k<8;k++)v+=filter[yf][k]*int(ref[(y+k-3)*rs+x]);v=(v+32)>>6;}
        else {int shift=depth-8;for(int ky=0;ky<8;ky++){int horizontal=0;for(int kx=0;kx<8;kx++)horizontal+=filter[xf][kx]*int(ref[(y+ky-3)*rs+x+kx-3]);int16_t intermediate=int16_t((horizontal-(8192<<shift))>>shift);v+=filter[yf][ky]*intermediate;}int finalShift=20-depth;v=(v+(1<<(finalShift-1))+(8192<<6))>>finalShift;}
        predicted[y*w+x]=std::max(0,std::min(mask,v));sad+=abs(int(source[y*ss+x])-predicted[y*w+x]);
    }
    for(int by=0;by<h;by+=4)for(int bx=0;bx<w;bx+=4){unsigned total=0;
        for(int ky=0;ky<4;ky++)for(int kx=0;kx<4;kx++){int sum=0;
            for(int y=0;y<4;y++)for(int x=0;x<4;x++){int sign=((__builtin_parity(unsigned(ky&y))+__builtin_parity(unsigned(kx&x)))&1)?-1:1;sum+=sign*(int(source[(by+y)*ss+bx+x])-predicted[(by+y)*w+bx+x]);}total+=abs(sum);
        }satd+=total/2;
    }
    vac_metal_candidate_scope_begin(source.data(),ss,w,h,depth);
    uint32_t costs[2];const void *pixels=nullptr;
    if(!vac_metal_subpel(source.data(),ss,ref,rs,w,h,depth,xf,yf,costs,&pixels)){fprintf(stderr,"Subpel unavailable\n");exit(1);}
    const T *gpu=(const T*)pixels;
    for(int i=0;i<w*h;i++)if(gpu[i]!=predicted[i]){fprintf(stderr,"Prediction mismatch depth%d shape%d,%d phase%d,%d pixel%d cpu%d gpu%d\n",depth,w,h,xf,yf,i,predicted[i],int(gpu[i]));exit(1);}
    if(costs[0]!=sad||costs[1]!=satd){fprintf(stderr,"Distortion mismatch depth%d shape%d,%d phase%d,%d SAD%u/%u SATD%u/%u\n",depth,w,h,xf,yf,sad,costs[0],satd,costs[1]);exit(1);}
    vac_metal_candidate_scope_end();
}
template<typename T> void cacheCheck(int depth) {
    int ss=16,rs=32,w=8,h=8;std::vector<T> source(ss*h,T(7)),other(ss*h,T(91)),refs(rs*24);for(size_t i=0;i<refs.size();i++)refs[i]=T(i%((1<<depth)-1));T *ref=refs.data()+4*rs+6;
    auto query=[&](const T *src,int stride,int xf,int yf){uint32_t expected[2],got[2];const void *pixels=nullptr;
        setenv("X265_METAL_SUBPEL_CACHE","0",1);if(!vac_metal_subpel(src,ss,ref,stride,w,h,depth,xf,yf,expected,&pixels)){puts("Uncached query unavailable");exit(1);}std::vector<T> prediction((const T*)pixels,(const T*)pixels+w*h);
        setenv("X265_METAL_SUBPEL_CACHE","1",1);
        for(int repeat=0;repeat<2;repeat++){if(!vac_metal_subpel(src,ss,ref,stride,w,h,depth,xf,yf,got,&pixels)){puts("Cached query unavailable");exit(1);}if(got[0]!=expected[0]||got[1]!=expected[1]||!std::equal(prediction.begin(),prediction.end(),(const T*)pixels)){puts("Subpel stale cache/prediction");exit(1);}}
    };
    vac_metal_candidate_scope_begin(source.data(),ss,w,h,depth);vac_metal_candidate_reference(ref,rs,-3,-3,3,3);
    for(int y=0;y<4;y++)for(int x=0;x<4;x++)query(source.data(),rs,x,y);
    query(other.data(),rs,1,1);query(source.data(),rs+1,1,1);
    // Rebinding clears all retained pixels as well as costs.
    std::fill(refs.begin(),refs.end(),T(23));vac_metal_candidate_reference(ref,rs,-3,-3,3,3);query(source.data(),rs,1,1);vac_metal_candidate_scope_end();
    std::fill(source.begin(),source.end(),T(141));std::fill(refs.begin(),refs.end(),T(61));
    vac_metal_candidate_scope_begin(source.data(),ss,w,h,depth);query(source.data(),rs,1,1);vac_metal_candidate_scope_end();
    std::fill(refs.begin(),refs.end(),T(3));query(source.data(),rs,1,1);
}
int main(){setenv("X265_METAL_SUBPEL_BATCH","1",1);setenv("X265_METAL_SUBPEL","1",1);setenv("X265_METAL_SUBPEL_CACHE","1",1);cacheCheck<uint8_t>(8);cacheCheck<uint16_t>(10);puts("PASS: subpel cache all phases, source/stride identity, prediction retention, reference rebind and scope/address reuse");int shapes[][2]={{4,8},{8,4},{12,16},{16,12},{32,32},{64,64}};
    for(auto &s:shapes)for(int p=0;p<3;p++)for(int y=0;y<4;y++)for(int x=0;x<4;x++){check<uint8_t>(8,s[0],s[1],p,x,y);check<uint16_t>(10,s[0],s[1],p,x,y);}
    puts("PASS: 576 luma interpolation/SAD/SATD cases; every pixel and cost; 8/10-bit, all16 phases, rectangles, random/extreme/gradient");
}
