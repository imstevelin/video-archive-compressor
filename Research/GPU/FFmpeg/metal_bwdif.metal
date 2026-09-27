/* LGPL-2.1-or-later. Port of FFmpeg bwdifdsp.c by Thomas Mundt,
 * based on Michael Niedermayer's YADIF and BBC Weston 3 Field algorithm.
 * Temporal scheduling remains in FFmpeg; all output pixel math is Metal. */
#include <metal_stdlib>
using namespace metal;
struct BwdifShape { int width,height,stride,outStride,depth,parity,tff,end; };
template<typename T>
inline void bwdifPixel(device const T *prev,device const T *cur,device const T *next,
    device T *dst,constant BwdifShape &s,uint2 pos) {
    int x=pos.x,y=pos.y;if(x>=s.width || y>=s.height)return;
    int at=y*s.stride+x,output=y*s.outStride+x;
    if(!((y^s.parity)&1)){dst[output]=cur[at];return;}
    int df=(s.depth+7)/8;
    bool edge=s.end ? (y<3 || y+3>=s.height) : (y<4 || y+5>s.height);
    int m1=(y>df-1?-1:1)*s.stride,p1=(y+df<s.height?1:-1)*s.stride;
    // FFmpeg's end-field intra boundary uses a one-line fallback, not a
    // mirrored three-line offset (particularly important for high bit depth).
    int m3=(y>3*df-1?-3:1)*s.stride,p3=(y+3*df<s.height?3:-1)*s.stride;
    int clipMax=(1<<s.depth)-1,result;
    if(s.end && !edge) {
        result=(5077*(int(cur[at+m1])+int(cur[at+p1]))-981*(int(cur[at+m3])+int(cur[at+p3])))>>13;
    } else {
        device const T *prev2=(s.parity^s.tff)?prev:cur;
        device const T *next2=(s.parity^s.tff)?cur:next;
        int c=cur[at+m1],e=cur[at+p1],d=(int(prev2[at])+int(next2[at]))>>1;
        int temporal0=abs(int(prev2[at])-int(next2[at]));
        int temporal1=(abs(int(prev[at+m1])-c)+abs(int(prev[at+p1])-e))>>1;
        int temporal2=(abs(int(next[at+m1])-c)+abs(int(next[at+p1])-e))>>1;
        int diff=max(temporal0>>1,max(temporal1,temporal2));
        if(!diff)result=d;
        else {
            if(!edge || !(y<2 || y+3>s.height)) {
                int b=((int(prev2[at-2*s.stride])+int(next2[at-2*s.stride]))>>1)-c;
                int f=((int(prev2[at+2*s.stride])+int(next2[at+2*s.stride]))>>1)-e;
                int dc=d-c,de=d-e;
                int high=max(de,max(dc,min(b,f))),low=min(de,min(dc,max(b,f)));
                diff=max(diff,max(low,-high));
            }
            if(edge)result=(c+e)>>1;
            else if(abs(c-e)>temporal0) {
                result=(((5570*(int(prev2[at])+int(next2[at]))
                    -3801*(int(prev2[at-2*s.stride])+int(next2[at-2*s.stride])+int(prev2[at+2*s.stride])+int(next2[at+2*s.stride]))
                    +1016*(int(prev2[at-4*s.stride])+int(next2[at-4*s.stride])+int(prev2[at+4*s.stride])+int(next2[at+4*s.stride])))>>2)
                    +4309*(c+e)-213*(int(cur[at-3*s.stride])+int(cur[at+3*s.stride])))>>13;
            } else result=(5077*(c+e)-981*(int(cur[at-3*s.stride])+int(cur[at+3*s.stride])))>>13;
            result=clamp(result,d-diff,d+diff);
        }
    }
    dst[output]=T(clamp(result,0,clipMax));
}
#define BWDIF_KERNEL(name,type) \
kernel void name(device const type *prev [[buffer(0)]],device const type *cur [[buffer(1)]], \
 device const type *next [[buffer(2)]],device type *dst [[buffer(3)]], \
 constant BwdifShape &s [[buffer(4)]],uint2 p [[thread_position_in_grid]]) {bwdifPixel(prev,cur,next,dst,s,p);}
BWDIF_KERNEL(bwdif8,uchar)
BWDIF_KERNEL(bwdif16,ushort)
