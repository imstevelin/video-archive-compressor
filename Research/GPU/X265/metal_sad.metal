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
