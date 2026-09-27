/* LGPL-2.1-or-later. SDR Rec.709 RGB effects; no automatic Log/HDR transform.
 * Exposure is applied to inverse BT.709 OETF values. Contrast pivots at
 * encoded RGB 0.5; saturation uses BT.709 encoded luminance.
 */
#include <metal_stdlib>
using namespace metal;
struct ColorShape {
    uint width,height,stride,reserved0;
    float exposure,contrast,saturation,reserved;
};
struct BlurShape { uint width,height,stride,radius;uint vertical;float amount;uint reserved0,reserved1; };
struct YuvShape {
    uint width,height,depth,vshift,yOffset,uOffset,vOffset,yStride,cStride,fullRange;
    float kr,kb,chromaX,chromaY;
};
template<typename T>
inline float chromaSample(device const T *src,uint offset,float2 position,constant YuvShape &s) {
    float2 p=clamp(position,float2(0),float2(s.width/2-1,(s.height>>s.vshift)-1));
    uint2 lo=uint2(floor(p)),hi=min(lo+1,uint2(s.width/2-1,(s.height>>s.vshift)-1));float2 f=p-float2(lo);
    float top=mix(float(src[offset+lo.y*s.cStride+lo.x]),float(src[offset+lo.y*s.cStride+hi.x]),f.x);
    float bottom=mix(float(src[offset+hi.y*s.cStride+lo.x]),float(src[offset+hi.y*s.cStride+hi.x]),f.x);
    return mix(top,bottom,f.y);
}
template<typename T>
inline void decodeYuv(device const T *src,device float4 *dst,constant YuvShape &s,uint2 p) {
    if(p.x>=s.width || p.y>=s.height)return;
    float scale=float(1u<<(s.depth-8)),maximum=float((1u<<s.depth)-1);
    float yMin=s.fullRange?0:16*scale,ySpan=s.fullRange?maximum:219*scale;
    float cSpan=s.fullRange?maximum:224*scale,cMid=float(1u<<(s.depth-1));
    float2 position=float2((float(p.x)-s.chromaX)/2,(float(p.y)-s.chromaY)/float(1u<<s.vshift));
    float y=(float(src[s.yOffset+p.y*s.yStride+p.x])-yMin)/ySpan;
    float cb=(chromaSample(src,s.uOffset,position,s)-cMid)/cSpan;
    float cr=(chromaSample(src,s.vOffset,position,s)-cMid)/cSpan;
    float r=y+2*(1-s.kr)*cr,b=y+2*(1-s.kb)*cb,g=(y-s.kr*r-s.kb*b)/(1-s.kr-s.kb);
    dst[p.y*s.width+p.x]=float4(r,g,b,1);
}
template<typename T>
inline void encodeYuv(device const float4 *src,device T *dst,constant YuvShape &s,uint2 p) {
    if(p.x>=s.width || p.y>=s.height)return;
    float scale=float(1u<<(s.depth-8)),maximum=float((1u<<s.depth)-1);
    float yMin=s.fullRange?0:16*scale,ySpan=s.fullRange?maximum:219*scale;
    float cSpan=s.fullRange?maximum:224*scale,cMid=float(1u<<(s.depth-1));
    float3 rgb=src[p.y*s.width+p.x].xyz;
    float y=dot(rgb,float3(s.kr,1-s.kr-s.kb,s.kb));
    dst[s.yOffset+p.y*s.yStride+p.x]=T(clamp(round(y*ySpan+yMin),0.f,maximum));
    if((p.x&1) || (p.y&((1u<<s.vshift)-1)))return;
    // Box sampling produces centered output chroma; caller updates its tag.
    float3 average=0;uint rows=1u<<s.vshift;
    for(uint dy=0;dy<rows;dy++)for(uint dx=0;dx<2;dx++)average+=src[(p.y+dy)*s.width+p.x+dx].xyz;
    average/=float(2*rows);float cy=dot(average,float3(s.kr,1-s.kr-s.kb,s.kb));
    uint index=(p.y>>s.vshift)*s.cStride+p.x/2;
    dst[s.uOffset+index]=T(clamp(round((average.b-cy)/(2*(1-s.kb))*cSpan+cMid),0.f,maximum));
    dst[s.vOffset+index]=T(clamp(round((average.r-cy)/(2*(1-s.kr))*cSpan+cMid),0.f,maximum));
}
#define DECODE(name,type) \
kernel void name(device const type *src [[buffer(0)]],device float4 *dst [[buffer(1)]],constant YuvShape &s [[buffer(2)]],uint2 p [[thread_position_in_grid]]) {decodeYuv(src,dst,s,p);}
#define ENCODE(name,type) \
kernel void name(device const float4 *src [[buffer(0)]],device type *dst [[buffer(1)]],constant YuvShape &s [[buffer(2)]],uint2 p [[thread_position_in_grid]]) {encodeYuv(src,dst,s,p);}
DECODE(yuv8ToRGB,uchar)
DECODE(yuv10ToRGB,ushort)
ENCODE(rgbToYuv8,uchar)
ENCODE(rgbToYuv10,ushort)
inline float linear709(float v) {
    float a=abs(v);return copysign(a<0.081f?a/4.5f:pow((a+0.099f)/1.099f,1.f/0.45f),v);
}
inline float encoded709(float v) {
    float a=abs(v);return copysign(a<0.018f?4.5f*a:1.099f*pow(a,0.45f)-0.099f,v);
}
kernel void color709(device const float4 *src [[buffer(0)]],device float4 *dst [[buffer(1)]],
    constant ColorShape &s [[buffer(2)]],uint2 p [[thread_position_in_grid]]) {
    if(p.x>=s.width || p.y>=s.height)return;
    uint index=p.y*s.stride+p.x;float4 pixel=src[index];float3 rgb=pixel.xyz;
    if(s.exposure!=0) {
        float gain=exp2(s.exposure);
        rgb=float3(encoded709(linear709(rgb.x)*gain),encoded709(linear709(rgb.y)*gain),encoded709(linear709(rgb.z)*gain));
    }
    if(s.contrast!=1)rgb=(rgb-0.5f)*s.contrast+0.5f;
    if(s.saturation!=1) {
        float y=dot(rgb,float3(0.2126f,0.7152f,0.0722f));rgb=float3(y)+(rgb-float3(y))*s.saturation;
    }
    dst[index]=float4(rgb,pixel.w);
}
// Separable Gaussian convolution; weights are finite, normalized and symmetric
// host parameters. Clamped image edges, preserved alpha, bounded radius <=32.
kernel void gaussianRGB(device const float4 *src [[buffer(0)]],device float4 *dst [[buffer(1)]],
    constant BlurShape &s [[buffer(2)]],device const float *weights [[buffer(3)]],uint2 p [[thread_position_in_grid]]) {
    if(p.x>=s.width || p.y>=s.height)return;
    float3 rgb=0;
    for(int offset=-int(s.radius);offset<=int(s.radius);offset++) {
        int x=clamp(int(p.x)+(s.vertical?0:offset),0,int(s.width)-1);
        int y=clamp(int(p.y)+(s.vertical?offset:0),0,int(s.height)-1);
        rgb+=src[y*s.stride+x].xyz*weights[offset+int(s.radius)];
    }
    dst[p.y*s.stride+p.x]=float4(rgb,src[p.y*s.stride+p.x].w);
}
kernel void unsharpRGB(device const float4 *original [[buffer(0)]],device const float4 *blurred [[buffer(1)]],
    device float4 *dst [[buffer(2)]],constant BlurShape &s [[buffer(3)]],uint2 p [[thread_position_in_grid]]) {
    if(p.x>=s.width || p.y>=s.height)return;
    uint index=p.y*s.stride+p.x;float4 pixel=original[index];
    dst[index]=float4(pixel.xyz+s.amount*(pixel.xyz-blurred[index].xyz),pixel.w);
}
