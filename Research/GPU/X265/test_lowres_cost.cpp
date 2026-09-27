// GPL-2.0-or-later. Independent rounded-average and Walsh cost oracle.
#include "metal_sad.h"
#include <vector>
#include <random>
#include <cstdlib>
#include <cstdio>
#include <algorithm>
template<typename T> void oracle(const std::vector<T> &source,int ss,const T *a,const T *b,int stride,T expected[64],uint32_t costs[2]) {
    int delta[64];uint32_t sad=0,satd=0;
    for(int y=0;y<8;y++)for(int x=0;x<8;x++){int i=y*8+x;expected[i]=T((int(a[y*stride+x])+int(b[y*stride+x])+1)/2);delta[i]=int(source[y*ss+x])-int(expected[i]);sad+=abs(delta[i]);}
    for(int by=0;by<8;by+=4)for(int bx=0;bx<8;bx+=4){unsigned sum=0;
        for(int ky=0;ky<4;ky++)for(int kx=0;kx<4;kx++){int value=0;for(int y=0;y<4;y++)for(int x=0;x<4;x++){int sign=((__builtin_parity(unsigned(ky&y))+__builtin_parity(unsigned(kx&x)))&1)?-1:1;value+=sign*delta[(by+y)*8+bx+x];}sum+=abs(value);}satd+=sum/2;
    }
    costs[0]=sad;costs[1]=satd;
}
template<typename T> void check(int depth,int pattern,int mx,int my) {
    const int stride=37,ss=19,mask=(1<<depth)-1;std::mt19937 rng(173+pattern+mx+my);
    std::vector<T> source(ss*8),planes[4];
    for(size_t i=0;i<source.size();i++)source[i]=T(pattern==0?rng()&mask:pattern==1?(i%2)*mask:(i*11)&mask);
    for(int p=0;p<4;p++){planes[p].resize(stride*32);for(size_t i=0;i<planes[p].size();i++)planes[p][i]=T(pattern==0?rng()&mask:pattern==1?((i+p)%2)*mask:(i*31+p*127)&mask);}
    int pa=(my&2)|((mx&2)>>1),qx=mx+(mx&1),qy=my+(my&1),pb=(qy&2)|((qx&2)>>1);
    const T *a=planes[pa].data()+12*stride+12+(mx>>2)+(my>>2)*stride;
    const T *b=planes[pb].data()+12*stride+12+(qx>>2)+(qy>>2)*stride;
    T expected[64];uint32_t expectedCosts[2];oracle(source,ss,a,b,stride,expected,expectedCosts);uint32_t sad=expectedCosts[0],satd=expectedCosts[1];
    uint32_t costs[2];const void *pixels;
    if(!vac_metal_lowres_cost(source.data(),ss,a,b,stride,depth,costs,&pixels)||costs[0]!=sad||costs[1]!=satd||!std::equal(expected,expected+64,(const T*)pixels)){fprintf(stderr,"lowres cost mismatch depth%d pattern%d mv%d,%d SAD%u SATD%u\n",depth,pattern,mx,my,sad,satd);exit(1);}
    for(int count=1;count<=9;count++) {
        const void *aa[9],*bb[9];for(int c=0;c<count;c++){aa[c]=a+c;bb[c]=b+(count-1-c);}
        uint32_t batch[20];std::fill(batch,batch+20,0xdeadbeefu);const void *prediction;
        if(!vac_metal_lowres_cost_batch(source.data(),ss,aa,bb,stride,depth,count,batch+1,&prediction)){puts("Batch unavailable");exit(1);}
        if(batch[0]!=0xdeadbeefu||batch[count*2+1]!=0xdeadbeefu){puts("Batch output guard overwritten");exit(1);}
        for(int c=0;c<count;c++){T refPrediction[64];uint32_t refCosts[2];oracle(source,ss,(const T*)aa[c],(const T*)bb[c],stride,refPrediction,refCosts);
            if(batch[c*2+1]!=refCosts[0]||batch[c*2+2]!=refCosts[1]||!std::equal(refPrediction,refPrediction+64,(const T*)prediction+c*64)){fprintf(stderr,"Batch candidate mismatch depth%d count%d index%d\n",depth,count,c);exit(1);}
        }
        // Force equal totals; baseline keeps ties, otherwise first candidate wins.
        int32_t mods[9],selection[2];int metric=count%2,target=0;
        for(int c=0;c<count;c++)target=std::max(target,int(batch[c*2+1+metric]));target+=512;
        for(int c=0;c<count;c++)mods[c]=target-int(batch[c*2+1+metric]);
        for(int scenario=0;scenario<3;scenario++) {
            int baseline=scenario==0?target:target+1;bool center=scenario==2;
            uint32_t selectedCosts[18];const void *selectedPixels;
            if(!vac_metal_lowres_select(source.data(),ss,aa,bb,stride,depth,count,mods,metric,baseline,center,selectedCosts,&selectedPixels,selection)||selection[0]!=(scenario==0?baseline:target)||selection[1]!=(scenario==0?-1:0)){puts("GPU strict selection tie mismatch");exit(1);}
            for(int c=0;c<count;c++)if(selectedCosts[c*2]!=batch[c*2+1]||selectedCosts[c*2+1]!=batch[c*2+2]){puts("Selection changed distortion");exit(1);}
        }
        // Distinct MV costs exercise both non-improving and later winners.
        for(int c=0;c<count;c++)mods[c]=(c*97+pattern*31+depth)&255;
        int best=1000000,index=-1;for(int c=0;c<count;c++){int total=int(batch[c*2+1+metric])+mods[c];if(total<best){best=total;index=c;}}
        uint32_t selectedCosts[18];const void *selectedPixels;
        if(!vac_metal_lowres_select(source.data(),ss,aa,bb,stride,depth,count,mods,metric,1000000,false,selectedCosts,&selectedPixels,selection)||selection[0]!=best||selection[1]!=index){puts("GPU total cost selection mismatch");exit(1);}
        int nx=2*count+1,ny=count+3;std::vector<uint16_t> tx(nx),ty(ny);int32_t xy[18];
        for(int i=0;i<nx;i++)tx[i]=uint16_t(pattern==1?65535:rng());for(int i=0;i<ny;i++)ty[i]=uint16_t(pattern==1?65535:rng());
        for(int c=0;c<count;c++){xy[c*2]=-17+(c*3+pattern)%nx;xy[c*2+1]=3+(c*5+pattern)%ny;}
        VacMetalMvLookup table={tx.data(),ty.data(),xy,-17,3,nx,ny};
        for(int scenario=0;scenario<3;scenario++) {
            int baseline=scenario==0?0:1000000;bool center=scenario==2;int best=baseline,index=-1;
            for(int c=0;c<count;c++){int mv=uint16_t(tx[xy[c*2]+17]+ty[xy[c*2+1]-3]);int total=int(batch[c*2+1+metric])+mv;if((center&&c==0)||total<best){best=total;index=c;}}
            uint32_t lookupCosts[18];const void *lookupPixels;
            if(!vac_metal_lowres_lookup(source.data(),ss,aa,bb,stride,depth,count,&table,metric,baseline,center,lookupCosts,&lookupPixels,selection)||selection[0]!=best||selection[1]!=index){puts("GPU axis lookup/narrowing selection mismatch");exit(1);}
            for(int c=0;c<count;c++)if(lookupCosts[c*2]!=batch[c*2+1]||lookupCosts[c*2+1]!=batch[c*2+2]){puts("Lookup changed distortion");exit(1);}
        }
        xy[0]=table.xOrigin-1;if(vac_metal_lowres_lookup(source.data(),ss,aa,bb,stride,depth,count,&table,metric,0,false,selectedCosts,&selectedPixels,selection)){puts("Out-of-table coordinate accepted");exit(1);}
    }
}
int main(){setenv("X265_METAL_LOWRES_MVCOST","1",1);setenv("X265_METAL_LOWRES_SELECT","1",1);setenv("X265_METAL_LOWRES_QPEL_BATCH","1",1);setenv("X265_METAL_LOWRES_QPEL","1",1);for(int p=0;p<3;p++)for(int y=-3;y<=3;y++)for(int x=-3;x<=3;x++){check<uint8_t>(8,p,x,y);check<uint16_t>(10,p,x,y);}puts("PASS: 7938 GPU MV lookup batches (negative origins, gaps, uint16 narrowing, alignment, bounds) and 10584 GPU selection batches (ties/baseline/center/distinct totals) plus 294 single and 2646 distinct-candidate batches (counts1..9), 13230 batch predictions and SAD/SATD; 8/10-bit, negative/even/odd MVs, random/extreme/gradient, non-tight strides");}
