#include <metal_stdlib>
using namespace metal;
struct Shape { uint w,h,rw,nx,ny; };
template<typename T>
inline void costs(device const T *s, device const T *r, device uint *out,
    constant Shape &d, uint group, uint lane, threadgroup uint *partial) {
    uint cx=group%d.nx, cy=group/d.nx, total=0;
    for(uint p=lane;p<d.w*d.h;p+=64) {
        uint x=p%d.w,y=p/d.w;
        total+=uint(abs(int(s[p])-int(r[(cy+y)*d.rw+cx+x])));
    }
    uint value=simd_sum(total);
    if ((lane&31)==0) partial[lane>>5]=value;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lane==0) out[group]=partial[0]+partial[1];
}
kernel void sad8(device const uchar *s [[buffer(0)]],device const uchar *r [[buffer(1)]],
    device uint *o [[buffer(2)]],constant Shape &d [[buffer(3)]],
    uint g [[threadgroup_position_in_grid]],uint l [[thread_index_in_threadgroup]]) {
    threadgroup uint partial[2];costs(s,r,o,d,g,l,partial);
}
kernel void sad10(device const ushort *s [[buffer(0)]],device const ushort *r [[buffer(1)]],
    device uint *o [[buffer(2)]],constant Shape &d [[buffer(3)]],
    uint g [[threadgroup_position_in_grid]],uint l [[thread_index_in_threadgroup]]) {
    threadgroup uint partial[2];costs(s,r,o,d,g,l,partial);
}
struct AQShape { uint qg,nx,ny,hshift,vshift,planes; uint offset[3],stride[3]; };
template<typename T>
inline void statistics(device const T *src,device ulong *out,constant AQShape &d,
    uint2 group,uint lane,threadgroup uint *partial) {
    uint plane=group.y,side=plane && d.hshift ? d.qg/2 : d.qg;
    uint x=(group.x%d.nx*d.qg)>>(plane?d.hshift:0);
    uint y=(group.x/d.nx*d.qg)>>(plane?d.vshift:0);
    uint sum=0,sqr=0;
    for(uint p=lane;p<side*side;p+=64) {
        uint val=src[d.offset[plane]+(y+p/side)*d.stride[plane]+x+p%side];
        sum+=val;sqr+=val*val;
    }
    uint a=simd_sum(sum),b=simd_sum(sqr);
    if((lane&31)==0){partial[(lane>>5)*2]=a;partial[(lane>>5)*2+1]=b;}
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if(lane==0)out[group.x*3+plane]=ulong(partial[0]+partial[2])|(ulong(partial[1]+partial[3])<<32);
}
kernel void aq8(device const uchar *s [[buffer(0)]],device ulong *o [[buffer(1)]],constant AQShape &d [[buffer(2)]],
    uint2 g [[threadgroup_position_in_grid]],uint l [[thread_index_in_threadgroup]]) {
    threadgroup uint partial[4];statistics(s,o,d,g,l,partial);
}
kernel void aq10(device const ushort *s [[buffer(0)]],device ulong *o [[buffer(1)]],constant AQShape &d [[buffer(2)]],
    uint2 g [[threadgroup_position_in_grid]],uint l [[thread_index_in_threadgroup]]) {
    threadgroup uint partial[4];statistics(s,o,d,g,l,partial);
}
// Derived from x265 intra prediction equations (GPL-2.0-or-later).
struct IntraShape { uint nx,ny,pitch,depth; };
inline int oriented(threadgroup const uint *s,int i,bool hor) {
    return int(s[i==0?0:(hor?(i<=16?i+16:i-16):i)]);
}
inline int projected(threadgroup const uint *s,int i,bool hor,int inv) {
    if(i>=-1)return oriented(s,i+1,hor);
    return oriented(s,16+((128+(-i-1)*inv)>>8),hor);
}
inline int prediction8(threadgroup const uint *raw,threadgroup const uint *filtered,
    int mode,int x,int y,int depth) {
    if(mode==1) {
        int dc=8;for(int i=0;i<8;i++)dc+=int(raw[1+i]+raw[17+i]);dc>>=4;
        if(!x&&!y)return (int(raw[1]+raw[17])+2*dc+2)>>2;
        if(!y)return (int(raw[x+1])+3*dc+2)>>2;
        if(!x)return (int(raw[y+17])+3*dc+2)>>2;
        return dc;
    }
    if(mode==0)return ((7-x)*int(filtered[17+y])+(7-y)*int(filtered[1+x])+
        (x+1)*int(filtered[9])+(y+1)*int(filtered[25])+8)>>4;
    bool hor=mode<18;int px=hor?y:x,py=hor?x:y;
    threadgroup const uint *s=(mode==2||mode==18||mode==34)?filtered:raw;
    const int angles[17]={-32,-26,-21,-17,-13,-9,-5,-2,0,2,5,9,13,17,21,26,32};
    const int inverse[8]={4096,1638,910,630,482,390,315,256};
    int offset=hor?10-mode:mode-26,angle=angles[8+offset];
    if(!angle) {
        int val=oriented(s,1+px,hor);
        if(!px)val=clamp(oriented(s,1,hor)+((oriented(s,17+py,hor)-oriented(s,0,hor))>>1),0,(1<<depth)-1);
        return val;
    }
    int pos=(py+1)*angle,idx=(pos>>5)+px,fraction=pos&31;
    int inv=angle<0?inverse[-offset-1]:0;
    int a=angle<0?projected(s,idx,hor,inv):oriented(s,idx+1,hor);
    if(!fraction)return a;
    int b=angle<0?projected(s,idx+1,hor,inv):oriented(s,idx+2,hor);
    return ((32-fraction)*a+fraction*b+16)>>5;
}
inline int h4(int a,int b,int c,int d,uint index) {
    int t0=a+b,t1=a-b,t2=c+d,t3=c-d;
    switch(index){case 0:return t0+t2;case 1:return t1+t3;case 2:return t0-t2;default:return t1-t3;}
}
template<typename T>
inline void intraCosts(device const T *pixels,device uint *out,constant IntraShape &d,
    uint2 group,uint lane,threadgroup uint *s,threadgroup uint *f,
    threadgroup int *rows,threadgroup int *cols,threadgroup uint *partial) {
    uint bx=(group.x%d.nx)*8,by=(group.x/d.nx)*8;
    if(lane<=32)s[lane]=lane<=16?pixels[by*d.pitch+bx+lane]:pixels[(by+lane-16)*d.pitch+bx];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if(lane<=32){
        if(lane==16||lane==32)f[lane]=s[lane];
        else if(!lane)f[0]=(2*s[0]+s[1]+s[17]+2)>>2;
        else f[lane]=(2*s[lane]+s[lane==17?0:lane-1]+s[lane+1]+2)>>2;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint tile=lane/16,x=(tile&1)*4+lane%4,y=(tile>>1)*4+(lane%16)/4;
    rows[lane]=int(pixels[(by+1+y)*d.pitch+bx+1+x])-prediction8(s,f,int(group.y),int(x),int(y),int(d.depth));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint row=lane&~3u;
    cols[lane]=h4(rows[row],rows[row+1],rows[row+2],rows[row+3],lane%4);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint col=tile*16+lane%4;
    uint value=uint(abs(h4(cols[col],cols[col+4],cols[col+8],cols[col+12],(lane%16)/4)));
    uint sum=simd_sum(value);
    if((lane&31)==0)partial[lane>>5]=sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if(!lane)out[group.x*35+group.y]=(partial[0]+partial[1])>>1;
}
kernel void intra8(device const uchar *s [[buffer(0)]],device uint *o [[buffer(1)]],constant IntraShape &d [[buffer(2)]],
    uint2 g [[threadgroup_position_in_grid]],uint l [[thread_index_in_threadgroup]]) {
    threadgroup uint a[33],b[33],p[2];threadgroup int r[64],c[64];intraCosts(s,o,d,g,l,a,b,r,c,p);
}
kernel void intra10(device const ushort *s [[buffer(0)]],device uint *o [[buffer(1)]],constant IntraShape &d [[buffer(2)]],
    uint2 g [[threadgroup_position_in_grid]],uint l [[thread_index_in_threadgroup]]) {
    threadgroup uint a[33],b[33],p[2];threadgroup int r[64],c[64];intraCosts(s,o,d,g,l,a,b,r,c,p);
}
template<typename T>
inline uint modeCost(device const T *pixels,constant IntraShape &d,uint bx,uint by,uint mode,uint lane,
    threadgroup const uint *s,threadgroup const uint *f,threadgroup int *rows,threadgroup int *cols,threadgroup uint *partial) {
    uint tile=lane/16,x=(tile&1)*4+lane%4,y=(tile>>1)*4+(lane%16)/4;
    rows[lane]=int(pixels[(by+1+y)*d.pitch+bx+1+x])-prediction8(s,f,int(mode),int(x),int(y),int(d.depth));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint row=lane&~3u;cols[lane]=h4(rows[row],rows[row+1],rows[row+2],rows[row+3],lane%4);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint col=tile*16+lane%4;
    uint value=uint(abs(h4(cols[col],cols[col+4],cols[col+8],cols[col+12],(lane%16)/4)));
    uint sum=simd_sum(value);if((lane&31)==0)partial[lane>>5]=sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint result=(partial[0]+partial[1])>>1;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    return result;
}
template<typename T>
inline void selectIntra(device const T *pixels,device uint *out,constant IntraShape &d,uint group,uint lane,
    threadgroup uint *s,threadgroup uint *f,threadgroup int *r,threadgroup int *c,threadgroup uint *p) {
    uint bx=(group%d.nx)*8,by=(group/d.nx)*8;
    if(lane<=32)s[lane]=lane<=16?pixels[by*d.pitch+bx+lane]:pixels[(by+lane-16)*d.pitch+bx];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if(lane<=32){
        if(lane==16||lane==32)f[lane]=s[lane];
        else if(!lane)f[0]=(2*s[0]+s[1]+s[17]+2)>>2;
        else f[lane]=(2*s[lane]+s[lane==17?0:lane-1]+s[lane+1]+2)>>2;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint best=modeCost(pixels,d,bx,by,1,lane,s,f,r,c,p),bestMode=1;
    uint value=modeCost(pixels,d,bx,by,0,lane,s,f,r,c,p);
    if(value<best){best=value;bestMode=0;}
    uint angular=1u<<28,angularMode=4;
    for(uint m=5;m<35;m+=5){
        value=modeCost(pixels,d,bx,by,m,lane,s,f,r,c,p);
        if(value<angular){angular=value;angularMode=m;}
    }
    for(uint dist=2;dist>=1;dist--){
        uint minus=angularMode-dist,plus=angularMode+dist;
        value=modeCost(pixels,d,bx,by,minus,lane,s,f,r,c,p);
        if(value<angular){angular=value;angularMode=minus;}
        value=modeCost(pixels,d,bx,by,plus,lane,s,f,r,c,p);
        if(value<angular){angular=value;angularMode=plus;}
    }
    if(angular<best){best=angular;bestMode=angularMode;}
    if(!lane){out[group*2]=best;out[group*2+1]=bestMode;}
}
kernel void select8(device const uchar *s [[buffer(0)]],device uint *o [[buffer(1)]],constant IntraShape &d [[buffer(2)]],
    uint g [[threadgroup_position_in_grid]],uint l [[thread_index_in_threadgroup]]) {
    threadgroup uint a[33],b[33],p[2];threadgroup int r[64],c[64];selectIntra(s,o,d,g,l,a,b,r,c,p);
}
kernel void select10(device const ushort *s [[buffer(0)]],device uint *o [[buffer(1)]],constant IntraShape &d [[buffer(2)]],
    uint g [[threadgroup_position_in_grid]],uint l [[thread_index_in_threadgroup]]) {
    threadgroup uint a[33],b[33],p[2];threadgroup int r[64],c[64];selectIntra(s,o,d,g,l,a,b,r,c,p);
}

struct LowresShape { uint width,height,pitch,marginX,marginY; };
template<typename T>
inline void lowresPlanes(device const T *src,device T *out,constant LowresShape &d,uint i) {
    uint ow=d.width+2*d.marginX,oh=d.height+2*d.marginY;
    if(i>=ow*oh)return;
    uint x=uint(clamp(int(i%ow)-int(d.marginX),0,int(d.width)-1));
    uint y=uint(clamp(int(i/ow)-int(d.marginY),0,int(d.height)-1));
    for(uint plane=0;plane<4;plane++) {
        uint at=(2*y+(plane>>1))*d.pitch+2*x+(plane&1);
        // Preserve each rounded average separately, matching x265 NEON/C.
        uint a=(uint(src[at])+uint(src[at+d.pitch])+1)>>1;
        uint b=(uint(src[at+1])+uint(src[at+d.pitch+1])+1)>>1;
        out[plane*ow*oh+i]=T((a+b+1)>>1);
    }
}
kernel void lowres8(device const uchar *s [[buffer(0)]],device uchar *o [[buffer(1)]],
 constant LowresShape &d [[buffer(2)]],uint i [[thread_position_in_grid]]) {lowresPlanes(s,o,d,i);}
kernel void lowres10(device const ushort *s [[buffer(0)]],device ushort *o [[buffer(1)]],
 constant LowresShape &d [[buffer(2)]],uint i [[thread_position_in_grid]]) {lowresPlanes(s,o,d,i);}

struct BatchShape { uint width,height; };
template<typename T>
inline void candidateCosts(device const T *src,device const T *ref,device int *out,
 constant BatchShape &d,uint group,uint lane,threadgroup uint *partial) {
    uint total=0,n=d.width*d.height;
    for(uint i=lane;i<n;i+=64)total+=uint(abs(int(src[i])-int(ref[group*n+i])));
    uint v=simd_sum(total);if((lane&31)==0)partial[lane>>5]=v;
    threadgroup_barrier(mem_flags::mem_threadgroup);if(lane==0)out[group]=int(partial[0]+partial[1]);
}
kernel void candidates8(device const uchar *s [[buffer(0)]],device const uchar *r [[buffer(1)]],device int *o [[buffer(2)]],
 constant BatchShape &d [[buffer(3)]],uint g [[threadgroup_position_in_grid]],uint l [[thread_index_in_threadgroup]]) {
 threadgroup uint p[2];candidateCosts(s,r,o,d,g,l,p);
}
kernel void candidates10(device const ushort *s [[buffer(0)]],device const ushort *r [[buffer(1)]],device int *o [[buffer(2)]],
 constant BatchShape &d [[buffer(3)]],uint g [[threadgroup_position_in_grid]],uint l [[thread_index_in_threadgroup]]) {
 threadgroup uint p[2];candidateCosts(s,r,o,d,g,l,p);
}

struct SubpelShape {uint width,height,pitch,depth,xf,yf,left,top,taps;};
constant int lumaCoefficients[4][8]={{0,0,0,64,0,0,0,0},{-1,4,-10,58,17,-5,1,0},{-1,4,-11,40,40,-11,4,-1},{0,1,-5,17,58,-10,4,-1}};
constant int chromaCoefficients[8][4]={{0,64,0,0},{-2,58,10,-2},{-4,54,16,-2},{-6,46,28,-4},{-4,36,36,-4},{-4,28,46,-6},{-2,16,54,-4},{-2,10,58,-2}};
inline int coefficient(constant SubpelShape &d,int phase,int k){return d.taps==4?chromaCoefficients[phase][k]:lumaCoefficients[phase][k];}
template<typename T> inline void interpolateLuma(device const T *ref,device T *dst,constant SubpelShape &d,uint i) {
    if(i>=d.width*d.height)return;int x=int(i%d.width)+int(d.left),y=int(i/d.width)+int(d.top),value=0;
    if(!d.xf&&!d.yf)value=int(ref[y*d.pitch+x]);
    else if(!d.yf){for(int k=0;k<int(d.taps);k++)value+=coefficient(d,d.xf,k)*int(ref[y*d.pitch+x+k-(int(d.taps)/2-1)]);value=(value+32)>>6;}
    else if(!d.xf){for(int k=0;k<int(d.taps);k++)value+=coefficient(d,d.yf,k)*int(ref[(y+k-(int(d.taps)/2-1))*d.pitch+x]);value=(value+32)>>6;}
    else {
        int shift=int(d.depth)-8;
        for(int ky=0;ky<int(d.taps);ky++){int horizontal=0;for(int kx=0;kx<int(d.taps);kx++)horizontal+=coefficient(d,d.xf,kx)*int(ref[(y+ky-(int(d.taps)/2-1))*d.pitch+x+kx-(int(d.taps)/2-1)]);
            int intermediate=(horizontal-(8192<<shift))>>shift;value+=coefficient(d,d.yf,ky)*intermediate;}
        int finalShift=20-int(d.depth);value=(value+(1<<(finalShift-1))+(8192<<6))>>finalShift;
    }
    dst[i]=T(clamp(value,0,(1<<d.depth)-1));
}
kernel void subpel8(device const uchar *r [[buffer(0)]],device uchar *p [[buffer(1)]],constant SubpelShape &d [[buffer(2)]],uint i [[thread_position_in_grid]]) {interpolateLuma(r,p,d,i);}
kernel void subpel10(device const ushort *r [[buffer(0)]],device ushort *p [[buffer(1)]],constant SubpelShape &d [[buffer(2)]],uint i [[thread_position_in_grid]]) {interpolateLuma(r,p,d,i);}
inline void hadamard4(thread int *v){int a=v[0]+v[1],b=v[0]-v[1],c=v[2]+v[3],d=v[2]-v[3];v[0]=a+c;v[1]=b+d;v[2]=a-c;v[3]=b-d;}
template<typename T> inline void subpelCosts(device const T *s,device const T *p,device uint *out,constant SubpelShape &d,uint lane,threadgroup uint *partial) {
    uint sad=0,satd=0,nx=d.width/4,ny=d.height/4;
    for(uint b=lane;b<nx*ny;b+=64){int values[16];uint x=(b%nx)*4,y=(b/nx)*4;
        for(uint j=0;j<4;j++){int row[4];for(uint i=0;i<4;i++){int v=int(s[(y+j)*d.width+x+i])-int(p[(y+j)*d.width+x+i]);sad+=uint(abs(v));row[i]=v;}hadamard4(row);for(uint i=0;i<4;i++)values[j*4+i]=row[i];}
        uint total=0;for(uint i=0;i<4;i++){int col[4];for(uint j=0;j<4;j++)col[j]=values[j*4+i];hadamard4(col);for(uint j=0;j<4;j++)total+=uint(abs(col[j]));}satd+=total>>1;
    }
    uint a=simd_sum(sad),b=simd_sum(satd);if((lane&31)==0){partial[lane>>5]=a;partial[2+(lane>>5)]=b;}
    threadgroup_barrier(mem_flags::mem_threadgroup);if(lane==0){out[0]=partial[0]+partial[1];out[1]=partial[2]+partial[3];}
}
kernel void distortion8(device const uchar *s [[buffer(0)]],device const uchar *p [[buffer(1)]],device uint *o [[buffer(2)]],constant SubpelShape &d [[buffer(3)]],uint l [[thread_index_in_threadgroup]]) {threadgroup uint v[4];subpelCosts(s,p,o,d,l,v);}
kernel void distortion10(device const ushort *s [[buffer(0)]],device const ushort *p [[buffer(1)]],device uint *o [[buffer(2)]],constant SubpelShape &d [[buffer(3)]],uint l [[thread_index_in_threadgroup]]) {threadgroup uint v[4];subpelCosts(s,p,o,d,l,v);}

// The exact x265 lowres quarter-pel rule averages two half-pel samples.
template<typename T> inline void lowresCost(device const T *source,device const T *refs,device T *prediction,device uint *out,uint lane,threadgroup int *diff,threadgroup uint *partial) {
    uint value=(uint(refs[lane])+uint(refs[64+lane])+1)>>1;prediction[lane]=T(value);diff[lane]=int(source[lane])-int(value);
    uint sad=uint(abs(diff[lane]));threadgroup_barrier(mem_flags::mem_threadgroup);
    uint satd=0;
    if(lane<4){uint bx=(lane&1)*4,by=(lane>>1)*4;int values[16];
        for(uint y=0;y<4;y++){int row[4];for(uint x=0;x<4;x++)row[x]=diff[(by+y)*8+bx+x];hadamard4(row);for(uint x=0;x<4;x++)values[y*4+x]=row[x];}
        uint sum=0;for(uint x=0;x<4;x++){int col[4];for(uint y=0;y<4;y++)col[y]=values[y*4+x];hadamard4(col);for(uint y=0;y<4;y++)sum+=uint(abs(col[y]));}satd=sum>>1;
    }
    uint a=simd_sum(sad),b=simd_sum(satd);if((lane&31)==0){partial[lane>>5]=a;partial[2+(lane>>5)]=b;}
    threadgroup_barrier(mem_flags::mem_threadgroup);if(lane==0){out[0]=partial[0]+partial[1];out[1]=partial[2]+partial[3];}
}
kernel void lowresCost8(device const uchar *s [[buffer(0)]],device const uchar *r [[buffer(1)]],device uchar *p [[buffer(2)]],device uint *o [[buffer(3)]],uint l [[thread_index_in_threadgroup]],uint3 group [[threadgroup_position_in_grid]]) {threadgroup int d[64];threadgroup uint v[4];uint c=group.x;lowresCost(s,r+c*128,p+c*64,o+c*2,l,d,v);}
kernel void lowresCost10(device const ushort *s [[buffer(0)]],device const ushort *r [[buffer(1)]],device ushort *p [[buffer(2)]],device uint *o [[buffer(3)]],uint l [[thread_index_in_threadgroup]],uint3 group [[threadgroup_position_in_grid]]) {threadgroup int d[64];threadgroup uint v[4];uint c=group.x;lowresCost(s,r+c*128,p+c*64,o+c*2,l,d,v);}

kernel void lowresSelect(device const uint *costs [[buffer(0)]],device const int *mvCosts [[buffer(1)]],device int *selection [[buffer(2)]],constant int *opts [[buffer(3)]],uint i [[thread_position_in_grid]]) {
    if(i)return;int count=opts[0],metric=opts[1],best=opts[2],index=-1,start=0;
    if(opts[3]){best=int(costs[metric])+mvCosts[0];index=0;start=1;}
    for(int c=start;c<count;c++){int total=int(costs[c*2+metric])+mvCosts[c];if(total<best){best=total;index=c;}}
    selection[0]=best;selection[1]=index;
}

kernel void lowresLookup(device const uint *costs [[buffer(0)]],device const ushort *tables [[buffer(1)]],device int *selection [[buffer(2)]],constant int *opts [[buffer(3)]],device const int2 *xy [[buffer(4)]],uint i [[thread_position_in_grid]]) {
    if(i)return;int count=opts[0],metric=opts[1],best=opts[2],index=-1;
    for(int c=0;c<count;c++){int2 mv=xy[c];uint x=uint(tables[mv.x-opts[4]]),y=uint(tables[opts[6]+mv.y-opts[5]]);int total=int(costs[c*2+metric])+int(ushort(x+y));
        if((opts[3]&&c==0)||total<best){best=total;index=c;}}
    selection[0]=best;selection[1]=index;
}
