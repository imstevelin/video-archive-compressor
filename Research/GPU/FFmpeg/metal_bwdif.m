/* LGPL-2.1-or-later. Metal pixel processing with FFmpeg software encoding. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "metal_bwdif.h"
#include "metal_bwdif_shader.h"
#include "libavutil/error.h"
typedef struct State {
    id<MTLDevice> device;id<MTLCommandQueue> queue;
    id<MTLComputePipelineState> pipeline[2];id<MTLBuffer> buffer[4][4];
    int64_t frames;double seconds;
} State;
typedef struct Shape {int width,height,stride,outStride,depth,parity,tff,end;} Shape;
void vac_metal_bwdif_free(void **ptr) {
    State *s=*ptr;if(!s)return;
    fprintf(stderr,"Metal bwdif frames=%lld gpu_seconds=%.6f\n",(long long)s->frames,s->seconds);
    for(int p=0;p<4;p++)for(int i=0;i<4;i++)[s->buffer[p][i] release];
    for(int i=0;i<2;i++)[s->pipeline[i] release];
    [s->queue release];[s->device release];free(s);*ptr=NULL;
}
int vac_metal_bwdif(void **ptr,const AVFrame *prev,const AVFrame *cur,const AVFrame *next,
    AVFrame *dst,const AVPixFmtDescriptor *desc,int parity,int tff,int end) {
    @autoreleasepool {
        State *s=*ptr;
        if(!s) {
            s=calloc(1,sizeof(*s));if(!s)return AVERROR(ENOMEM);*ptr=s;
            s->device=MTLCreateSystemDefaultDevice();s->queue=[s->device newCommandQueue];
            NSError *error=nil;id<MTLLibrary> lib=[s->device newLibraryWithSource:@(metal_bwdif_shader) options:nil error:&error];
            for(int i=0;i<2;i++){id<MTLFunction> fn=[lib newFunctionWithName:i?@"bwdif16":@"bwdif8"];if(fn)s->pipeline[i]=[s->device newComputePipelineStateWithFunction:fn error:&error];[fn release];}
            [lib release];
            if(!s->queue || !s->pipeline[0] || !s->pipeline[1]){fprintf(stderr,"Metal bwdif initialization failed: %s\n",error.localizedDescription.UTF8String);vac_metal_bwdif_free(ptr);return AVERROR_EXTERNAL;}
        }
        id<MTLCommandBuffer> cmd=[s->queue commandBuffer];id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];
        if(!cmd || !enc)return AVERROR_EXTERNAL;
        Shape shapes[4];
        for(int p=0;p<desc->nb_components;p++) {
            int depth=desc->comp[p].depth,bytes=(depth+7)/8;
            int w=cur->width,h=cur->height;
            if(p==1 || p==2){w=AV_CEIL_RSHIFT(w,desc->log2_chroma_w);h=AV_CEIL_RSHIFT(h,desc->log2_chroma_h);}
            shapes[p]=(Shape){w,h,w,w,depth,parity,tff,end};
            const AVFrame *frames[]={prev,cur,next};size_t length=(size_t)w*h*bytes;
            for(int i=0;i<4;i++) {
                if(!s->buffer[p][i] || s->buffer[p][i].length<length){[s->buffer[p][i] release];s->buffer[p][i]=[s->device newBufferWithLength:length options:MTLResourceStorageModeShared];}
                if(!s->buffer[p][i]){[enc endEncoding];return AVERROR(ENOMEM);}
                if(i<3)for(int y=0;y<h;y++)memcpy((uint8_t*)s->buffer[p][i].contents+(size_t)y*w*bytes,frames[i]->data[p]+(ptrdiff_t)y*frames[i]->linesize[p],w*bytes);
                [enc setBuffer:s->buffer[p][i] offset:0 atIndex:i];
            }
            [enc setComputePipelineState:s->pipeline[bytes-1]];[enc setBytes:&shapes[p] length:sizeof(Shape) atIndex:4];
            [enc dispatchThreads:MTLSizeMake(w,h,1) threadsPerThreadgroup:MTLSizeMake(16,8,1)];
        }
        [enc endEncoding];[cmd commit];[cmd waitUntilCompleted];if(cmd.status!=MTLCommandBufferStatusCompleted)return AVERROR_EXTERNAL;
        for(int p=0;p<desc->nb_components;p++) {Shape d=shapes[p];int bytes=(d.depth+7)/8;for(int y=0;y<d.height;y++)memcpy(dst->data[p]+(ptrdiff_t)y*dst->linesize[p],(uint8_t*)s->buffer[p][3].contents+(size_t)y*d.width*bytes,d.width*bytes);}
        s->frames++;s->seconds+=cmd.GPUEndTime-cmd.GPUStartTime;return 0;
    }
}
