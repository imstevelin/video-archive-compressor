#include <metal_stdlib>
using namespace metal;
struct Dimensions { uint iw; uint ih; uint ow; uint oh; uint taps; uint inOffset; uint outOffset; uint outStride; };
struct Tap { uint index; float weight; };
kernel void horizontal10(device const ushort *src [[buffer(0)]], device float *dst [[buffer(1)]],
                       constant Dimensions &d [[buffer(2)]], device const Tap *table [[buffer(3)]],
                       uint2 p [[thread_position_in_grid]]) {
    if (p.x >= d.ow || p.y >= d.ih) return;
    float total=0;
    for(uint t=0; t<d.taps; ++t) {
        Tap tap=table[p.x*d.taps+t];
        total += float(src[d.inOffset+p.y*d.iw+tap.index])*tap.weight;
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
        total += float(src[d.inOffset+p.y*d.iw+tap.index])*tap.weight;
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
