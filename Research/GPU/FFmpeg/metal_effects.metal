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
