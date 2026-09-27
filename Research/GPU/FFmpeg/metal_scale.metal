#include <metal_stdlib>
using namespace metal;
struct Dimensions { uint iw; uint ih; uint ow; uint oh; uint taps; uint inOffset; uint outOffset; uint outStride; uint cacheSpan; uint inStride; };
struct Tap { uint index; float weight; };
kernel void horizontal10(device const ushort *src [[buffer(0)]], device float *dst [[buffer(1)]],
                       constant Dimensions &d [[buffer(2)]], device const Tap *table [[buffer(3)]],
                       uint2 p [[thread_position_in_grid]]) {
    if (p.x >= d.ow || p.y >= d.ih) return;
    float total=0;
    for(uint t=0; t<d.taps; ++t) {
        Tap tap=table[p.x*d.taps+t];
        total += float(src[d.inOffset+p.y*d.inStride+tap.index])*tap.weight;
    }
    dst[p.y*d.ow+p.x]=total;
}
kernel void vertical10(device const float *src [[buffer(0)]], device ushort *dst [[buffer(1)]],
                     constant Dimensions &d [[buffer(2)]], device const Tap *table [[buffer(3)]],
                     uint2 p [[thread_position_in_grid]]) {
    if (p.x >= d.ow || p.y >= d.oh) return;
    float total=0;
    for(uint t=0; t<d.taps; ++t) {
        Tap tap=table[p.y*d.taps+t];
        total += src[tap.index*d.ow+p.x]*tap.weight;
    }
    dst[d.outOffset+p.y*d.outStride+p.x]=ushort(clamp(round(total),0.0f,1023.0f));
}
kernel void horizontal8(device const uchar *src [[buffer(0)]], device float *dst [[buffer(1)]],
                       constant Dimensions &d [[buffer(2)]], device const Tap *table [[buffer(3)]],
                       uint2 p [[thread_position_in_grid]]) {
    if (p.x >= d.ow || p.y >= d.ih) return;
    float total=0;
    for(uint t=0; t<d.taps; ++t) {
        Tap tap=table[p.x*d.taps+t];
        total += float(src[d.inOffset+p.y*d.inStride+tap.index])*tap.weight;
    }
    dst[p.y*d.ow+p.x]=total;
}
kernel void vertical8(device const float *src [[buffer(0)]], device uchar *dst [[buffer(1)]],
                     constant Dimensions &d [[buffer(2)]], device const Tap *table [[buffer(3)]],
                     uint2 p [[thread_position_in_grid]]) {
    if (p.x >= d.ow || p.y >= d.oh) return;
    float total=0;
    for(uint t=0; t<d.taps; ++t) {
        Tap tap=table[p.y*d.taps+t];
        total += src[tap.index*d.ow+p.x]*tap.weight;
    }
    dst[d.outOffset+p.y*d.outStride+p.x]=uchar(clamp(round(total),0.0f,255.0f));
}

// Each 16x8 threadgroup shares the halo pixels instead of reloading every tap.
// Out-of-grid threads participate in the barrier before returning.
template<typename Sample>
inline void horizontal_cached(device const Sample *src, device float *dst,
    constant Dimensions &d, device const Tap *table, threadgroup float *cache,
    uint2 p, uint2 tid, uint2 group) {
    uint originX=group.x*16, originY=group.y*8;
    uint first=table[min(originX,d.ow-1)*d.taps].index;
    for(uint i=tid.y*16+tid.x;i<d.cacheSpan*8;i+=128) {
        uint y=originY+i/d.cacheSpan;
        cache[i]=y<d.ih ? float(src[d.inOffset+y*d.inStride+min(first+i%d.cacheSpan,d.iw-1)]) : 0;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if(p.x>=d.ow || p.y>=d.ih) return;
    float total=0;
    for(uint t=0;t<d.taps;t++) {
        Tap tap=table[p.x*d.taps+t];
        total+=cache[tid.y*d.cacheSpan+tap.index-first]*tap.weight;
    }
    dst[p.y*d.ow+p.x]=total;
}
template<typename Sample>
inline void vertical_cached(device const float *src, device Sample *dst,
    constant Dimensions &d, device const Tap *table, threadgroup float *cache,
    uint2 p, uint2 tid, uint2 group, float maximum) {
    uint originX=group.x*16, originY=group.y*8;
    uint first=table[min(originY,d.oh-1)*d.taps].index;
    for(uint i=tid.y*16+tid.x;i<d.cacheSpan*16;i+=128) {
        uint x=originX+i%16;
        cache[i]=x<d.ow ? src[min(first+i/16,d.ih-1)*d.ow+x] : 0;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if(p.x>=d.ow || p.y>=d.oh) return;
    float total=0;
    for(uint t=0;t<d.taps;t++) {
        Tap tap=table[p.y*d.taps+t];
        total+=cache[(tap.index-first)*16+tid.x]*tap.weight;
    }
    dst[d.outOffset+p.y*d.outStride+p.x]=Sample(clamp(round(total),0.0f,maximum));
}
#define HORIZONTAL_CACHED(name,type) \
kernel void name(device const type *src [[buffer(0)]], device float *dst [[buffer(1)]], \
constant Dimensions &d [[buffer(2)]], device const Tap *table [[buffer(3)]], \
threadgroup float *cache [[threadgroup(0)]], uint2 p [[thread_position_in_grid]], \
uint2 tid [[thread_position_in_threadgroup]], uint2 group [[threadgroup_position_in_grid]]) { \
horizontal_cached(src,dst,d,table,cache,p,tid,group); }
#define VERTICAL_CACHED(name,type,maximum) \
kernel void name(device const float *src [[buffer(0)]], device type *dst [[buffer(1)]], \
constant Dimensions &d [[buffer(2)]], device const Tap *table [[buffer(3)]], \
threadgroup float *cache [[threadgroup(0)]], uint2 p [[thread_position_in_grid]], \
uint2 tid [[thread_position_in_threadgroup]], uint2 group [[threadgroup_position_in_grid]]) { \
vertical_cached(src,dst,d,table,cache,p,tid,group,maximum); }
HORIZONTAL_CACHED(horizontal10Cached,ushort)
HORIZONTAL_CACHED(horizontal8Cached,uchar)
VERTICAL_CACHED(vertical10Cached,ushort,1023.0f)
VERTICAL_CACHED(vertical8Cached,uchar,255.0f)

kernel void clamp10(device ushort *pixels [[buffer(0)]], constant uint &count [[buffer(1)]], uint p [[thread_position_in_grid]]) {
    if (p<count) pixels[p]=min(pixels[p],ushort(1023));
}
