/* LGPL-2.1-or-later. Exact FFmpeg integer frame blend and tiled scene SAD. */
#include <metal_stdlib>
using namespace metal;
struct FrameBlendShape {uint width,height,factor1,factor2,shift,rounding;};
template<typename T>
inline void blendSamples(device const T *a,device const T *b,device T *out,constant FrameBlendShape &s,uint2 p) {
    if(p.x>=s.width || p.y>=s.height)return;
    uint i=p.y*s.width+p.x;
    out[i]=T((uint(a[i])*s.factor1+uint(b[i])*s.factor2+s.rounding)>>s.shift);
}
#define BLEND(name,type) \
kernel void name(device const type *a [[buffer(0)]],device const type *b [[buffer(1)]],device type *out [[buffer(2)]],constant FrameBlendShape &s [[buffer(3)]],uint2 p [[thread_position_in_grid]]) {blendSamples(a,b,out,s,p);}
BLEND(frameBlend8,uchar)
BLEND(frameBlend16,ushort)
template<typename T>
inline void sceneSad(device const T *a,device const T *b,device uint *out,constant uint2 &shape,
    uint2 p,uint2 group,uint lane,threadgroup uint *values) {
    values[lane]=(p.x<shape.x && p.y<shape.y)?uint(abs(int(a[p.y*shape.x+p.x])-int(b[p.y*shape.x+p.x]))):0;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for(uint span=128;span>0;span>>=1){if(lane<span)values[lane]+=values[lane+span];threadgroup_barrier(mem_flags::mem_threadgroup);}
    if(lane==0)out[group.y*((shape.x+31)/32)+group.x]=values[0];
}
#define SAD(name,type) \
kernel void name(device const type *a [[buffer(0)]],device const type *b [[buffer(1)]],device uint *out [[buffer(2)]],constant uint2 &s [[buffer(3)]],uint2 p [[thread_position_in_grid]],uint2 group [[threadgroup_position_in_grid]],uint lane [[thread_index_in_threadgroup]]) {threadgroup uint values[256];sceneSad(a,b,out,s,p,group,lane,values);}
SAD(frameSad8,uchar)
SAD(frameSad16,ushort)
