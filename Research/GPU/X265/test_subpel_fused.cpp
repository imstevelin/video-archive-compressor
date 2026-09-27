// GPL-2.0-or-later. Scalar integer prediction plus independent Walsh oracle.
#include "metal_sad.h"
#include <vector>
#include <random>
#include <algorithm>
#include <cstdlib>
#include <cstdio>
static const int luma[4][8]={{0,0,0,64,0,0,0,0},{-1,4,-10,58,17,-5,1,0},{-1,4,-11,40,40,-11,4,-1},{0,1,-5,17,58,-10,4,-1}};
static const int chroma[8][4]={{0,64,0,0},{-2,58,10,-2},{-4,54,16,-2},{-6,46,28,-4},{-4,36,36,-4},{-4,28,46,-6},{-2,16,54,-4},{-2,10,58,-2}};
static int coeff(int taps,int phase,int k){return taps==8?luma[phase][k]:chroma[phase][k];}
template<typename T> void oracle(const VacMetalPlane &p,int depth,std::vector<T> &expected,uint32_t costs[2]) {
    const T *r=(const T*)p.reference,*s=(const T*)p.source;int w=p.width,h=p.height,n=p.taps,left=n/2-1,mask=(1<<depth)-1,xf=p.xFrac,yf=p.yFrac;expected.resize(w*h);uint32_t sad=0,satd=0;
    for(int y=0;y<h;y++)for(int x=0;x<w;x++){int value=0;
        if(!xf&&!yf)value=r[y*p.referenceStride+x];
        else if(!yf){for(int k=0;k<n;k++)value+=coeff(n,xf,k)*int(r[y*p.referenceStride+x+k-left]);value=(value+32)>>6;}
        else if(!xf){for(int k=0;k<n;k++)value+=coeff(n,yf,k)*int(r[(y+k-left)*p.referenceStride+x]);value=(value+32)>>6;}
        else {int shift=depth-8;for(int ky=0;ky<n;ky++){int hsum=0;for(int kx=0;kx<n;kx++)hsum+=coeff(n,xf,kx)*int(r[(y+ky-left)*p.referenceStride+x+kx-left]);int16_t intermediate=int16_t((hsum-(8192<<shift))>>shift);value+=coeff(n,yf,ky)*intermediate;}int sh=20-depth;value=(value+(1<<(sh-1))+(8192<<6))>>sh;}
        expected[y*w+x]=T(std::max(0,std::min(mask,value)));sad+=abs(int(s[y*p.sourceStride+x])-int(expected[y*w+x]));
    }
    for(int by=0;by<h;by+=4)for(int bx=0;bx<w;bx+=4){uint32_t sum=0;
        for(int ky=0;ky<4;ky++)for(int kx=0;kx<4;kx++){int v=0;for(int y=0;y<4;y++)for(int x=0;x<4;x++){int sign=((__builtin_parity(unsigned(ky&y))+__builtin_parity(unsigned(kx&x)))&1)?-1:1;v+=sign*(int(s[(by+y)*p.sourceStride+bx+x])-int(expected[(by+y)*w+bx+x]));}sum+=abs(v);}satd+=sum/2;
    }costs[0]=sad;costs[1]=satd;
}
template<typename T> void check(int depth,int w,int h,int mode,int pattern,int xf,int yf,int c) {
    VacMetalPlane planes[3];std::vector<T> sources[3],references[3],expected[3];uint32_t oracleCosts[6];int mask=(1<<depth)-1;std::mt19937 rng(551+w+h+pattern+c);
    for(int p=0;p<3;p++){int pw=p&&mode!=2?w/2:w,ph=p&&mode==0?h/2:h,ss=pw+11+p*4,rs=pw+29+p*6;
        sources[p].resize(ss*ph);references[p].resize(rs*(ph+12));
        for(size_t i=0;i<sources[p].size();i++)sources[p][i]=T(pattern==0?rng()&mask:pattern==1?((i+p)%2)*mask:(i*11+p*127)&mask);
        for(size_t i=0;i<references[p].size();i++)references[p][i]=T(pattern==0?rng()&mask:pattern==1?((i+p+1)%2)*mask:(i*31+p*199)&mask);
        int cx=p?(xf*2+(c&1))&7:xf,cy=p?(yf*2+((c>>1)&1))&7:yf;
        if(p==2){cx=(cx+3)&7;cy=(cy+5)&7;}
        VacMetalPlane desc={sources[p].data(),references[p].data()+4*rs+5,ss,rs,pw,ph,cx,cy,p?4:8};planes[p]=desc;oracle(desc,depth,expected[p],oracleCosts+p*2);
    }
    uint32_t costs[8];std::fill(costs,costs+8,0xdeadbeefu);const void *predictions[3];
    if(!vac_metal_subpel_fused(planes,depth,costs+1,predictions)){puts("Fused unavailable");exit(1);}
    if(costs[0]!=0xdeadbeefu||costs[7]!=0xdeadbeefu){puts("Fused output guard overwritten");exit(1);}
    for(int p=0;p<3;p++)if(costs[p*2+1]!=oracleCosts[p*2]||costs[p*2+2]!=oracleCosts[p*2+1]||!std::equal(expected[p].begin(),expected[p].end(),(const T*)predictions[p])){fprintf(stderr,"Fused mismatch depth%d shape%d,%d mode%d plane%d phases%d,%d\n",depth,w,h,mode,p,planes[p].xFrac,planes[p].yFrac);exit(1);}
    planes[0].xFrac=4;if(vac_metal_subpel_fused(planes,depth,costs+1,predictions)){puts("Invalid luma phase accepted");exit(1);}
}
int main(){setenv("X265_METAL_SUBPEL_FUSED","1",1);setenv("X265_METAL_SUBPEL","1",1);setenv("X265_METAL_CHROMA","1",1);int shapes[][2]={{8,8},{8,16},{16,8},{24,32},{32,24},{64,64}};
for(auto &s:shapes)for(int mode=0;mode<3;mode++)for(int p=0;p<3;p++)for(int y=0;y<4;y++)for(int x=0;x<4;x++)for(int c=0;c<4;c++){check<uint8_t>(8,s[0],s[1],mode,p,x,y,c);check<uint16_t>(10,s[0],s[1],mode,p,x,y,c);}
puts("PASS: 6912 fused luma/Cb/Cr cases; all pixels and six costs; 8/10-bit, 420/422/444, distinct strides/planes, all luma and chroma phases, scalar integer/Walsh oracle and output guards");}
