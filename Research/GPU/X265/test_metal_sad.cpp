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
int main(){
    setenv("X265_METAL_ME","1",1);
    int sizes[][2]={{4,8},{8,4},{8,8},{16,8},{8,16},{16,16},{32,16},{16,32},{32,32},{64,32},{32,64},{64,64}};
    for(auto &s:sizes)for(int pattern=0;pattern<2;pattern++){
        check<uint8_t>(8,s[0],s[1],7,pattern);check<uint16_t>(10,s[0],s[1],7,pattern);
    }
    puts("PASS: 48 SAD grids, 8/10-bit, rectangular blocks, negative vectors, padded strides, maximum differences; every candidate matches scalar CPU");
}
