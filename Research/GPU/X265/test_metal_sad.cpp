// GPL-2.0-or-later. Independent scalar oracle for every candidate in each window.
#include "metal_sad.h"
#include <vector>
#include <random>
#include <cstdio>
#include <cstdlib>
#include <cstring>
template<typename T> void check(int depth,int width,int height,int radius,int pattern) {
    const int ss=80,rs=160;
    std::vector<T> s(ss*80),r(rs*160);
    std::mt19937 rng(42+width+pattern);
    unsigned mask=(1u<<depth)-1;
    for(size_t i=0;i<s.size();i++)s[i]=pattern==0?T(rng()&mask):T((i%2)*mask);
    for(size_t i=0;i<r.size();i++)r[i]=pattern==0?T(rng()&mask):T(((i+1)%2)*mask);
    const T *ref=r.data()+rs*32+32;
    const uint32_t *result=vac_metal_sad(s.data(),ss,ref,rs,width,height,-radius,-radius,radius,radius,depth);
    if(!result){fprintf(stderr,"GPU unexpectedly unavailable\n");exit(1);}
    for(int y=-radius;y<=radius;y++)for(int x=-radius;x<=radius;x++) {
        uint32_t expected=0;
        for(int by=0;by<height;by++)for(int bx=0;bx<width;bx++)expected+=unsigned(abs(int(s[by*ss+bx])-int(ref[(by+y)*rs+bx+x])));
        if(result[(y+radius)*(radius*2+1)+x+radius]!=expected){fprintf(stderr,"Mismatch depth%d %dx%d at %d,%d\n",depth,width,height,x,y);exit(1);}
    }
}
template<typename T> void checkAQ(int depth,int csp,int qg,int pattern) {
    int width=37,height=29,step=qg==8?8:16,nx=(width+step-1)/step,ny=(height+step-1)/step;
    intptr_t stride[3]={80,80,80};std::vector<T> data[3];const void *planes[3];
    std::mt19937 rng(99+csp+pattern);unsigned mask=(1u<<depth)-1;
    for(int p=0;p<3;p++){data[p].resize(80*80);for(size_t i=0;i<data[p].size();i++)data[p][i]=pattern==0?T(rng()&mask):T((i%2)*mask);planes[p]=data[p].data();}
    if(!vac_metal_aq_begin(planes,stride,width,height,csp,depth,qg)){fprintf(stderr,"AQ GPU unavailable\n");exit(1);}
    for(int gy=0;gy<ny;gy++)for(int gx=0;gx<nx;gx++) {
        const uint64_t *stats=vac_metal_aq_get(planes[0],gx*step,gy*step,qg);
        if(!stats){fprintf(stderr,"AQ lookup failed\n");exit(1);}
        for(int p=0;p<3;p++) {
            uint32_t sum=0,ssd=0;
            if(!p||csp) {
                int hs=p&&(csp==1||csp==2)?1:0,vs=p&&csp==1?1:0,side=step>>hs;
                int x=(gx*step)>>hs,y=(gy*step)>>vs;
                for(int by=0;by<side;by++)for(int bx=0;bx<side;bx++){unsigned v=data[p][(y+by)*80+x+bx];sum+=v;ssd+=v*v;}
            }
            if(stats[p]!=(uint64_t(sum)|(uint64_t(ssd)<<32))){fprintf(stderr,"AQ mismatch depth%d csp%d qg%d block%d,%d plane%d\n",depth,csp,qg,gx,gy,p);exit(1);}
        }
    }
    if(vac_metal_aq_get(planes[1],0,0,qg)||vac_metal_aq_get(planes[0],1,0,qg)){fprintf(stderr,"AQ cache accepted invalid identity/alignment\n");exit(1);}
    vac_metal_aq_end();if(vac_metal_aq_get(planes[0],0,0,qg)){fprintf(stderr,"AQ scope did not clear\n");exit(1);}
}
template<typename T> void checkLowres(int depth,int w,int h,int pattern,int mx,int my) {
    int ss=2*w+7,ds=w+2*mx+5,rows=h+2*my,mask=(1<<depth)-1;
    std::mt19937 rng(735+w+h);std::vector<T> source(ss*(2*h+1));
    for(size_t i=0;i<source.size();i++)source[i]=T(pattern==0 ? rng()&mask : pattern==1 ? mask : (i%2)*mask);
    std::vector<T> output[4];void *planes[4];
    for(int p=0;p<4;p++){
        output[p].assign(ds*rows+2,T(77));planes[p]=output[p].data()+1+my*ds+mx;
        for(int y=0;y<h;y++)for(int x=w+2*mx;x<ds;x++)output[p][1+(y+my)*ds+x]=T(55+y%21);
    }
    if(!vac_metal_lowres(source.data(),ss,planes,ds,w,h,depth,mx,my)){fprintf(stderr,"Lowres unavailable\n");exit(1);}
    for(int p=0;p<4;p++)for(int gy=0;gy<rows;gy++)for(int gx=0;gx<ds;gx++) {
        int x=std::max(0,std::min(w-1,gx-mx)),y=std::max(0,std::min(h-1,gy-my));
        int expected=55+y%21;
        if(gx<w+2*mx){int at=(2*y+(p>>1))*ss+2*x+(p&1);int a=(int(source[at])+source[at+ss]+1)>>1,b=(int(source[at+1])+source[at+ss+1]+1)>>1;expected=(a+b+1)>>1;}
        if(output[p][1+gy*ds+gx]!=expected){fprintf(stderr,"Lowres mismatch depth%d plane%d at%d,%d margin%d,%d\n",depth,p,gx,gy,mx,my);exit(1);}
    }
    for(int p=0;p<4;p++)if(output[p].front()!=77||output[p].back()!=77){fprintf(stderr,"Lowres guard overwritten\n");exit(1);}
}
template<typename T> void checkCandidates(int depth,int w,int h,int count,int pattern) {
    int ss=w+17,rs=w+31,mask=(1<<depth)-1;std::mt19937 rng(986+w+h);
    std::vector<T> source(ss*h),ref(rs*(h+8));
    for(size_t i=0;i<source.size();i++)source[i]=pattern ? T(mask) : T(rng()&mask);
    for(size_t i=0;i<ref.size();i++)ref[i]=pattern ? T(0) : T(rng()&mask);
    int offsets[]={0,2*rs+5,3*rs+3,0};const void *refs[4];for(int c=0;c<4;c++)refs[c]=ref.data()+offsets[c];
    int32_t costs[5]={-1,-1,-1,-1,555};
    if(!vac_metal_candidates(source.data(),ss,refs,rs,w,h,count,depth,1,costs)){fprintf(stderr,"Candidate GPU unavailable\n");exit(1);}
    for(int c=0;c<count;c++){int expected=0;for(int y=0;y<h;y++)for(int x=0;x<w;x++)expected+=abs(int(source[y*ss+x])-int(ref[offsets[c]+y*rs+x]));if(costs[c]!=expected){fprintf(stderr,"Candidate mismatch depth%d shape%d,%d index%d\n",depth,w,h,c);exit(1);}}
    for(int c=count;c<5;c++)if(costs[c]!=(c==4?555:-1)){fprintf(stderr,"Candidate guard overwritten\n");exit(1);}
}
template<typename T> void checkCandidateCache(int depth) {
    const int w=8,h=8,ss=16,rs=32,mask=(1<<depth)-1;
    std::vector<T> a(ss*h,T(3)),other(ss*h,T(31)),ref(rs*16,T(7));
    const void *refs[4]={ref.data(),ref.data()+2,ref.data(),ref.data()+2};
    auto query=[&](const T *src,int stride){int32_t costs[4];if(!vac_metal_candidates(src,ss,refs,stride,w,h,4,depth,1,costs)){fprintf(stderr,"Cache query unavailable\n");exit(1);}for(int c=0;c<4;c++){int expected=0;const T *r=(const T*)refs[c];for(int y=0;y<h;y++)for(int x=0;x<w;x++)expected+=abs(int(src[y*ss+x])-int(r[y*stride+x]));if(expected!=costs[c]){fprintf(stderr,"Cache stale/identity mismatch depth%d\n",depth);exit(1);}}};
    vac_metal_candidate_scope_begin(a.data(),ss,w,h,depth);query(a.data(),rs);query(a.data(),rs);query(other.data(),rs);query(a.data(),rs+1);query(a.data(),rs);vac_metal_candidate_scope_end();
    // Reuse the same addresses with different contents across scopes.
    std::fill(a.begin(),a.end(),T(mask));std::fill(ref.begin(),ref.end(),T(1));
    vac_metal_candidate_scope_begin(a.data(),ss,w,h,depth);query(a.data(),rs);query(a.data(),rs);vac_metal_candidate_scope_end();
    std::fill(ref.begin(),ref.end(),T(23));query(a.data(),rs);
}
template<typename T> void checkCandidateTiles(int depth,int w,int h) {
    const int ss=80,rs=160,mask=(1<<depth)-1;std::mt19937 rng(842+w+h);
    std::vector<T> src(ss*h),ref(rs*160);for(auto &v:src)v=T(rng()&mask);for(auto &v:ref)v=T(rng()&mask);
    T *base=ref.data()+40*rs+40;
    for(int round=0;round<2;round++) {
        vac_metal_candidate_scope_begin(src.data(),ss,w,h,depth);vac_metal_candidate_reference(base,rs,-9,-5,10,12);
        // Every prefetched value, including negative coords and clipped edge tiles.
        for(int y=-5;y<=13;y++)for(int x=-9;x<=11;x++) {
            const void *r=base+y*rs+x;int32_t cost=-1;
            if(!vac_metal_candidates(src.data(),ss,&r,rs,w,h,1,depth,1,&cost)){fprintf(stderr,"Tile unavailable\n");exit(1);}
            int expected=0;for(int by=0;by<h;by++)for(int bx=0;bx<w;bx++)expected+=abs(int(src[by*ss+bx])-int(base[(y+by)*rs+x+bx]));
            if(expected!=cost){fprintf(stderr,"Tile mismatch depth%d coord%d,%d\n",depth,x,y);exit(1);}
        }
        // Rebinding a reference within a source scope must invalidate old grids.
        vac_metal_candidate_reference(base+1,rs,-9,-5,10,12);
        const void *shifted=base+1;int32_t got=-1;
        if(!vac_metal_candidates(src.data(),ss,&shifted,rs,w,h,1,depth,1,&got)){fprintf(stderr,"Rebind unavailable\n");exit(1);}
        int expected=0;for(int by=0;by<h;by++)for(int bx=0;bx<w;bx++)expected+=abs(int(src[by*ss+bx])-int(base[by*rs+bx+1]));
        if(got!=expected){fprintf(stderr,"Rebind stale tile\n");exit(1);}
        vac_metal_candidate_scope_end();std::fill(ref.begin(),ref.end(),T(round?mask:0));
    }
}
int main(){
    setenv("X265_METAL_CANDIDATE_TILES","1",1);
    setenv("X265_METAL_CANDIDATE_CACHE","1",1);
    setenv("X265_METAL_CANDIDATES","1",1);
    for(int w: {8,16,64}){checkCandidateTiles<uint8_t>(8,w,w);checkCandidateTiles<uint16_t>(10,w,w);}
    puts("PASS: every tiled SAD including negative bounds, clipped edges, out-of-bound fallback and same-address scope reset");
    checkCandidateCache<uint8_t>(8);checkCandidateCache<uint16_t>(10);
    puts("PASS: candidate cache repeated/duplicate refs, source identity, stride identity, scope reset and same-address reuse");
    int candSizes[][2]={{4,8},{8,4},{8,8},{12,16},{16,12},{16,16},{24,32},{32,24},{32,32},{48,64},{64,48},{64,64}};
    for(auto &sz:candSizes)for(int n: {1,3,4})for(int pattern=0;pattern<2;pattern++){checkCandidates<uint8_t>(8,sz[0],sz[1],n,pattern);checkCandidates<uint16_t>(10,sz[0],sz[1],n,pattern);}
    puts("PASS: 144 candidate batches; 8/10-bit, 1/3/4 costs, rectangles, duplicated/tied refs and output guards");
    setenv("X265_METAL_LOWRES","1",1);
    int lowSizes[][2]={{1,1},{3,5},{16,8},{37,29},{160,90},{192,108}};
    for(auto &size:lowSizes)for(int pattern=0;pattern<3;pattern++)for(int margin: {0,5,73}){checkLowres<uint8_t>(8,size[0],size[1],pattern,margin,margin/2);checkLowres<uint16_t>(10,size[0],size[1],pattern,margin,margin/2);}
    puts("PASS: 108 lowres grids, all four planes, 8/10-bit exact rounded averages, extended margins, stride tail preservation and untouched guards");
    setenv("X265_METAL_ME","1",1);
    int sizes[][2]={{4,8},{8,4},{8,8},{16,8},{8,16},{16,16},{32,16},{16,32},{32,32},{64,32},{32,64},{64,64}};
    for(auto &s:sizes)for(int pattern=0;pattern<2;pattern++){
        check<uint8_t>(8,s[0],s[1],7,pattern);check<uint16_t>(10,s[0],s[1],7,pattern);
    }
    setenv("X265_METAL_AQ","1",1);
    for(int csp=0;csp<4;csp++)for(int qg: {8,16,32})for(int pattern=0;pattern<2;pattern++){
        checkAQ<uint8_t>(8,csp,qg,pattern);checkAQ<uint16_t>(10,csp,qg,pattern);
    }
    puts("PASS: 48 SAD grids plus 48 AQ frame grids, 8/10-bit, mono/420/422/444, qg8/16/32, padded borders and cache scope");
    puts("PASS: 48 SAD grids, 8/10-bit, rectangular blocks, negative vectors, padded strides, maximum differences; every candidate matches scalar CPU");
}
