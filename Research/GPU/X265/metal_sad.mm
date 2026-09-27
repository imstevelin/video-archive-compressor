// GPL-2.0-or-later. Reference CPU buffers stay untouched; copied tiles are
// bounded and privately owned by each x265 worker until its command completes.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include "metal_sad.h"
#include "metal_sad_shader.h"
namespace {
id<MTLDevice> device;
id<MTLComputePipelineState> pipelines[2];
std::once_flag initialized;
void initialize() {
    @autoreleasepool {
        device=MTLCreateSystemDefaultDevice();
        NSError *error=nil;
        id<MTLLibrary> library=[device newLibraryWithSource:@(metal_sad_shader) options:nil error:&error];
        for (int i=0;i<2;i++) {
            id<MTLFunction> fn=[library newFunctionWithName:i?@"sad10":@"sad8"];
            if (fn) pipelines[i]=[device newComputePipelineStateWithFunction:fn error:&error];
            [fn release];
        }
        [library release];
        if (!device || !pipelines[0] || !pipelines[1] || pipelines[0].threadExecutionWidth!=32 || pipelines[1].threadExecutionWidth!=32) {
            fprintf(stderr,"x265 Metal SAD initialization failed: %s\n",[[error description] UTF8String]);abort();
        }
        fprintf(stderr,"x265 Metal SAD device: %s (compute kernels; software encoder)\n",[[device name] UTF8String]);
    }
}
struct Worker {
    id<MTLCommandQueue> queue=nil;
    id<MTLBuffer> source=nil,reference=nil,output=nil;
    uint64_t calls=0,candidates=0;double seconds=0;
    ~Worker() {
        if(calls) fprintf(stderr,"x265 Metal SAD completed: calls=%llu candidates=%llu gpu_seconds=%.6f\n",(unsigned long long)calls,(unsigned long long)candidates,seconds);
        [source release];[reference release];[output release];[queue release];
    }
    void reserve(id<MTLBuffer> &b,size_t n) {
        if (!b || b.length<n) { [b release];b=[device newBufferWithLength:n options:MTLResourceStorageModeShared]; }
        if (!b) {fprintf(stderr,"x265 Metal SAD allocation failed\n");abort();}
    }
};
thread_local Worker worker;
}
extern "C" const uint32_t *vac_metal_sad(const void *source,intptr_t ss,
    const void *reference,intptr_t rs,int w,int h,int minX,int minY,int maxX,int maxY,int depth) {
    static const bool enabled=[](){const char *v=getenv("X265_METAL_ME");return v && !strcmp(v,"1");}();
    if (!enabled) return nullptr;
    const int nx=maxX-minX+1,ny=maxY-minY+1,b=depth>8?2:1,rw=nx+w-1,rh=ny+h-1;
    // Only supported integer SAD blocks/windows. Larger requests stay CPU.
    if ((depth!=8 && depth!=10)||w<=0||h<=0||w>64||h>64||nx<=0||ny<=0||nx>256||ny>256) return nullptr;
    std::call_once(initialized,initialize);
    @autoreleasepool {
        if (!worker.queue) worker.queue=[device newCommandQueue];
        worker.reserve(worker.source,size_t(w)*h*b);
        worker.reserve(worker.reference,size_t(rw)*rh*b);
        worker.reserve(worker.output,size_t(nx)*ny*sizeof(uint32_t));
        const uint8_t *s=(const uint8_t*)source;
        const uint8_t *r=(const uint8_t*)reference+(intptr_t(minY)*rs+minX)*b;
        for(int y=0;y<h;y++) memcpy((uint8_t*)worker.source.contents+size_t(y)*w*b,s+y*ss*b,w*b);
        for(int y=0;y<rh;y++) memcpy((uint8_t*)worker.reference.contents+size_t(y)*rw*b,r+y*rs*b,rw*b);
        id<MTLCommandBuffer> cmd=[worker.queue commandBuffer];
        id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];
        if(!cmd||!enc) {fprintf(stderr,"x265 Metal SAD command allocation failed\n");abort();}
        uint32_t shape[]={uint32_t(w),uint32_t(h),uint32_t(rw),uint32_t(nx),uint32_t(ny)};
        [enc setComputePipelineState:pipelines[b-1]];
        [enc setBuffer:worker.source offset:0 atIndex:0];
        [enc setBuffer:worker.reference offset:0 atIndex:1];
        [enc setBuffer:worker.output offset:0 atIndex:2];
        [enc setBytes:shape length:sizeof(shape) atIndex:3];
        [enc dispatchThreadgroups:MTLSizeMake(nx*ny,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [enc endEncoding];[cmd commit];[cmd waitUntilCompleted];
        if(cmd.status!=MTLCommandBufferStatusCompleted) {fprintf(stderr,"x265 Metal SAD command failed\n");abort();}
        worker.calls++;worker.candidates+=uint64_t(nx)*ny;worker.seconds+=cmd.GPUEndTime-cmd.GPUStartTime;
        return (const uint32_t*)worker.output.contents;
    }
}
