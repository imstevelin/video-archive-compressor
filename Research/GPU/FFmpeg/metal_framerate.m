/* LGPL-2.1-or-later. FFmpeg retains frame scheduling and software encoding. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "metal_framerate.h"
#include "metal_framerate_shader.h"
#include "libavutil/pixdesc.h"
#include "libavutil/error.h"
typedef struct State {
    id<MTLDevice> device;id<MTLCommandQueue> queue;id<MTLComputePipelineState> blend[2],sad[2];
    id<MTLBuffer> planes[4][3],totals;int64_t blends,scores;double seconds;
} State;
typedef struct Shape {uint32_t width,height,factor1,factor2,shift,rounding;} Shape;
void vac_metal_framerate_free(void **ptr) {
    State *s=*ptr;if(!s)return;
    fprintf(stderr,"Metal framerate: blends=%lld scene_scores=%lld gpu_seconds=%.6f\n",(long long)s->blends,(long long)s->scores,s->seconds);
    for(int p=0;p<4;p++)for(int i=0;i<3;i++)[s->planes[p][i] release];[s->totals release];
    for(int i=0;i<2;i++){[s->blend[i] release];[s->sad[i] release];}
    [s->queue release];[s->device release];free(s);*ptr=NULL;
}
static int initialize(void **ptr) {
    if(*ptr)return 0;State *s=calloc(1,sizeof(*s));if(!s)return AVERROR(ENOMEM);*ptr=s;
    s->device=MTLCreateSystemDefaultDevice();s->queue=[s->device newCommandQueue];NSError *error=nil;
    id<MTLLibrary> lib=[s->device newLibraryWithSource:@(metal_framerate_shader) options:nil error:&error];
    for(int i=0;i<2;i++) {
        id<MTLFunction> fn=[lib newFunctionWithName:i?@"frameBlend16":@"frameBlend8"];if(fn)s->blend[i]=[s->device newComputePipelineStateWithFunction:fn error:&error];[fn release];
        fn=[lib newFunctionWithName:i?@"frameSad16":@"frameSad8"];if(fn)s->sad[i]=[s->device newComputePipelineStateWithFunction:fn error:&error];[fn release];
    }
    [lib release];
    if(!s->queue || !s->blend[0] || !s->blend[1] || !s->sad[0] || !s->sad[1] || s->sad[0].maxTotalThreadsPerThreadgroup<256 || s->sad[1].maxTotalThreadsPerThreadgroup<256) {
        fprintf(stderr,"Metal framerate initialization failed: %s\n",error.localizedDescription.UTF8String);vac_metal_framerate_free(ptr);return AVERROR_EXTERNAL;
    }
    return 0;
}
static int reserve(State *s,id<MTLBuffer> *buffer,size_t length) {
    if(!*buffer || (*buffer).length<length){[*buffer release];*buffer=[s->device newBufferWithLength:length options:MTLResourceStorageModeShared];}
    return *buffer?0:AVERROR(ENOMEM);
}
static int copy_inputs(State *s,const AVFrame *a,const AVFrame *b,int plane,int w,int h,int bytes) {
    const AVFrame *frames[]={a,b};
    for(int i=0;i<2;i++) {
        int ret=reserve(s,&s->planes[plane][i],(size_t)w*h*bytes);if(ret<0)return ret;
        for(int y=0;y<h;y++)memcpy((uint8_t*)s->planes[plane][i].contents+(size_t)y*w*bytes,frames[i]->data[plane]+(ptrdiff_t)y*frames[i]->linesize[plane],w*bytes);
    }
    return 0;
}
int vac_metal_framerate_sad(void **ptr,const AVFrame *a,const AVFrame *b,int depth,uint64_t *sad) {
    @autoreleasepool {
        int ret=initialize(ptr);if(ret<0)return ret;State *s=*ptr;int bytes=depth>8?2:1;
        if((ret=copy_inputs(s,a,b,0,a->width,a->height,bytes))<0)return ret;
        uint32_t shape[]={a->width,a->height};size_t count=((a->width+31)/32)*((a->height+7)/8);
        if((ret=reserve(s,&s->totals,count*sizeof(uint32_t)))<0)return ret;
        id<MTLCommandBuffer> cmd=[s->queue commandBuffer];id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];if(!cmd || !enc)return AVERROR_EXTERNAL;
        [enc setComputePipelineState:s->sad[bytes-1]];[enc setBuffer:s->planes[0][0] offset:0 atIndex:0];[enc setBuffer:s->planes[0][1] offset:0 atIndex:1];[enc setBuffer:s->totals offset:0 atIndex:2];[enc setBytes:shape length:sizeof(shape) atIndex:3];
        [enc dispatchThreadgroups:MTLSizeMake((a->width+31)/32,(a->height+7)/8,1) threadsPerThreadgroup:MTLSizeMake(32,8,1)];[enc endEncoding];[cmd commit];[cmd waitUntilCompleted];if(cmd.status!=MTLCommandBufferStatusCompleted)return AVERROR_EXTERNAL;
        *sad=0;const uint32_t *totals=s->totals.contents;for(size_t i=0;i<count;i++)*sad+=totals[i];
        s->scores++;s->seconds+=cmd.GPUEndTime-cmd.GPUStartTime;return 0;
    }
}
int vac_metal_framerate_blend(void **ptr,const AVFrame *a,const AVFrame *b,AVFrame *out,int depth,int factor1,int factor2) {
    @autoreleasepool {
        int ret=initialize(ptr);if(ret<0)return ret;State *s=*ptr;int bytes=depth>8?2:1;const AVPixFmtDescriptor *desc=av_pix_fmt_desc_get(a->format);
        id<MTLCommandBuffer> cmd=[s->queue commandBuffer];id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];if(!cmd || !enc)return AVERROR_EXTERNAL;
        Shape shapes[4];
        for(int p=0;p<desc->nb_components;p++) {
            int w=a->width,h=a->height;
            if(p==1 || p==2){w=AV_CEIL_RSHIFT(w,desc->log2_chroma_w);h>>=desc->log2_chroma_h;}
            if((ret=copy_inputs(s,a,b,p,w,h,bytes))<0 || (ret=reserve(s,&s->planes[p][2],(size_t)w*h*bytes))<0){[enc endEncoding];return ret;}
            Shape shape={w,h,factor1,factor2,bytes==1?7:15,bytes==1?64:16384};shapes[p]=shape;
            [enc setComputePipelineState:s->blend[bytes-1]];
            for(int i=0;i<3;i++)[enc setBuffer:s->planes[p][i] offset:0 atIndex:i];[enc setBytes:&shape length:sizeof(shape) atIndex:3];
            [enc dispatchThreads:MTLSizeMake(w,h,1) threadsPerThreadgroup:MTLSizeMake(16,8,1)];
        }
        [enc endEncoding];[cmd commit];[cmd waitUntilCompleted];if(cmd.status!=MTLCommandBufferStatusCompleted)return AVERROR_EXTERNAL;
        for(int p=0;p<desc->nb_components;p++){Shape shape=shapes[p];for(uint32_t y=0;y<shape.height;y++)memcpy(out->data[p]+(ptrdiff_t)y*out->linesize[p],(uint8_t*)s->planes[p][2].contents+(size_t)y*shape.width*bytes,shape.width*bytes);}
        s->blends++;s->seconds+=cmd.GPUEndTime-cmd.GPUStartTime;return 0;
    }
}
