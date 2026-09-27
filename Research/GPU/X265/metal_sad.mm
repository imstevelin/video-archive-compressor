// GPL-2.0-or-later. Reference CPU buffers stay untouched; copied tiles are
// bounded and privately owned by each x265 worker until its command completes.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <vector>
#include <map>
#include <algorithm>
#include <utility>
#include "metal_sad.h"
#include "metal_sad_shader.h"
namespace {
id<MTLDevice> device;
id<MTLComputePipelineState> pipelines[2],aqPipelines[2],intraPipelines[2],selectPipelines[2],lowresPipelines[2],candidatePipelines[2],subpelPipelines[2],distortionPipelines[2],lowresCostPipelines[2];
id<MTLComputePipelineState> lowresSelectPipeline,lowresLookupPipeline;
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
            fn=[library newFunctionWithName:i?@"aq10":@"aq8"];
            if(fn) aqPipelines[i]=[device newComputePipelineStateWithFunction:fn error:&error];
            [fn release];
        }
        for(int i=0;i<2;i++){id<MTLFunction> fn=[library newFunctionWithName:i?@"intra10":@"intra8"];if(fn)intraPipelines[i]=[device newComputePipelineStateWithFunction:fn error:&error];[fn release];}
        for(int i=0;i<2;i++){id<MTLFunction> fn=[library newFunctionWithName:i?@"select10":@"select8"];if(fn)selectPipelines[i]=[device newComputePipelineStateWithFunction:fn error:&error];[fn release];}
        for(int i=0;i<2;i++){id<MTLFunction> fn=[library newFunctionWithName:i?@"lowres10":@"lowres8"];if(fn)lowresPipelines[i]=[device newComputePipelineStateWithFunction:fn error:&error];[fn release];}
        for(int i=0;i<2;i++){id<MTLFunction> fn=[library newFunctionWithName:i?@"candidates10":@"candidates8"];if(fn)candidatePipelines[i]=[device newComputePipelineStateWithFunction:fn error:&error];[fn release];}
        for(int i=0;i<2;i++){
            id<MTLFunction> fn=[library newFunctionWithName:i?@"subpel10":@"subpel8"];if(fn)subpelPipelines[i]=[device newComputePipelineStateWithFunction:fn error:&error];[fn release];
            fn=[library newFunctionWithName:i?@"distortion10":@"distortion8"];if(fn)distortionPipelines[i]=[device newComputePipelineStateWithFunction:fn error:&error];[fn release];
        }
        for(int i=0;i<2;i++){id<MTLFunction> fn=[library newFunctionWithName:i?@"lowresCost10":@"lowresCost8"];if(fn)lowresCostPipelines[i]=[device newComputePipelineStateWithFunction:fn error:&error];[fn release];}
        {id<MTLFunction> fn=[library newFunctionWithName:@"lowresSelect"];if(fn)lowresSelectPipeline=[device newComputePipelineStateWithFunction:fn error:&error];[fn release];}
        {id<MTLFunction> fn=[library newFunctionWithName:@"lowresLookup"];if(fn)lowresLookupPipeline=[device newComputePipelineStateWithFunction:fn error:&error];[fn release];}
        [library release];
        if (!lowresLookupPipeline || !lowresSelectPipeline || !lowresCostPipelines[0] || !lowresCostPipelines[1] || lowresCostPipelines[0].threadExecutionWidth!=32 || lowresCostPipelines[1].threadExecutionWidth!=32 || !subpelPipelines[0] || !subpelPipelines[1] || !distortionPipelines[0] || !distortionPipelines[1] || distortionPipelines[0].threadExecutionWidth!=32 || distortionPipelines[1].threadExecutionWidth!=32 || !candidatePipelines[0] || !candidatePipelines[1] || candidatePipelines[0].threadExecutionWidth!=32 || candidatePipelines[1].threadExecutionWidth!=32 || !lowresPipelines[0] || !lowresPipelines[1] || !selectPipelines[0] || !selectPipelines[1] || !intraPipelines[0] || !intraPipelines[1] || !aqPipelines[0] || !aqPipelines[1] || !device || !pipelines[0] || !pipelines[1] || pipelines[0].threadExecutionWidth!=32 || pipelines[1].threadExecutionWidth!=32) {
            fprintf(stderr,"x265 Metal SAD initialization failed: %s\n",[[error description] UTF8String]);abort();
        }
        fprintf(stderr,"x265 Metal SAD device: %s (compute kernels; software encoder)\n",[[device name] UTF8String]);
    }
}
struct CandidateTile { int x,y,nx,ny;uint32_t costs[64]; };
struct SubpelEntry { const void *reference=nullptr;intptr_t stride=0;int xf=0,yf=0;uint32_t costs[2];std::vector<uint8_t> pixels; };
struct ChromaPairEntry { const void *sources[2],*refs[2];intptr_t ss,rs;int w,h,depth,xf,yf;uint32_t costs[4];std::vector<uint8_t> pixels; };
struct Worker {
    id<MTLCommandQueue> queue=nil;
    id<MTLBuffer> subpelSource=nil,subpelReference=nil,subpelPrediction=nil,subpelOutput=nil;
    std::vector<SubpelEntry> subpelEntries;size_t subpelValid=0;uint64_t subpelQueries=0,subpelHits=0;
    std::vector<ChromaPairEntry> chromaEntries;size_t chromaValid=0;uint64_t chromaQueries=0,chromaHits=0;
    uint64_t chromaCalls=0,chromaPixels=0,chromaPairCalls=0;double chromaSeconds=0;
    uint64_t fusedCalls=0,fusedPixels=0;double fusedSeconds=0;
    uint64_t subpelCalls=0,subpelPixels=0,subpelPhases=0,subpelBatchCalls=0;double subpelSeconds=0;
    id<MTLBuffer> source=nil,reference=nil,output=nil;
    id<MTLBuffer> aqSource=nil,aqOutput=nil;
    id<MTLBuffer> intraSource=nil,intraOutput=nil,selectOutput=nil;
    id<MTLBuffer> lowresSource=nil,lowresOutput=nil;
    id<MTLBuffer> lowresMvData=nil;uint64_t lowresLookupCalls=0;
    uint64_t lowresSelectCalls=0;
    uint64_t lowresCostCalls=0,lowresCostCandidates=0,lowresCostBatchCalls=0;double lowresCostSeconds=0;
    uint64_t lowresFrames=0,lowresPixels=0;double lowresSeconds=0;
    uint64_t selectFrames=0,selectBlocks=0;double selectSeconds=0;
    uint64_t intraFrames=0,intraBlocks=0;double intraSeconds=0;
    const void *aqKey=nullptr;int aqNx=0,aqNy=0,aqQG=0;
    uint64_t aqCalls=0,aqBlocks=0;double aqSeconds=0;
    const void *candidateReference=nullptr;intptr_t candidateReferenceStride=0;int candidateMinX=0,candidateMinY=0,candidateMaxX=0,candidateMaxY=0;
    std::vector<CandidateTile> candidateTiles;
    uint64_t tileCalls=0,tileCandidates=0;double tileSeconds=0;
    const void *candidateSource=nullptr;intptr_t candidateStride=0;int candidateW=0,candidateH=0,candidateDepth=0;
    std::map<std::pair<uintptr_t,intptr_t>,int32_t> candidateCache;
    uint64_t cacheQueries=0,cacheHits=0,cacheSkipped=0,cacheScopes=0;
    uint64_t batchCalls=0,batchCandidates=0,mainCandidates=0;double batchSeconds=0;
    uint64_t calls=0,candidates=0;double seconds=0;
    ~Worker() {
        if(lowresLookupCalls)fprintf(stderr,"x265 Metal lowres MV lookup: batches=%llu\n",(unsigned long long)lowresLookupCalls);
        [lowresMvData release];
        if(lowresSelectCalls)fprintf(stderr,"x265 Metal lowres decisions: batches=%llu\n",(unsigned long long)lowresSelectCalls);
        if(fusedCalls)fprintf(stderr,"x265 Metal subpel fused: commands=%llu planes=%llu pixels=%llu gpu_seconds=%.6f\n",(unsigned long long)fusedCalls,(unsigned long long)(fusedCalls*3),(unsigned long long)fusedPixels,fusedSeconds);
        if(lowresCostCalls)fprintf(stderr,"x265 Metal lowres cost batches: commands=%llu candidates=%llu batched_commands=%llu\n",(unsigned long long)lowresCostCalls,(unsigned long long)lowresCostCandidates,(unsigned long long)lowresCostBatchCalls);
        if(lowresCostCalls)fprintf(stderr,"x265 Metal lowres cost: calls=%llu gpu_seconds=%.6f\n",(unsigned long long)lowresCostCalls,lowresCostSeconds);
        if(chromaQueries)fprintf(stderr,"x265 Metal chroma cache: queries=%llu hits=%llu\n",(unsigned long long)chromaQueries,(unsigned long long)chromaHits);
        if(chromaPairCalls)fprintf(stderr,"x265 Metal chroma pairs: commands=%llu planes=%llu\n",(unsigned long long)chromaPairCalls,(unsigned long long)(chromaPairCalls*2));
        if(chromaCalls)fprintf(stderr,"x265 Metal chroma completed: calls=%llu pixels=%llu gpu_seconds=%.6f\n",(unsigned long long)chromaCalls,(unsigned long long)chromaPixels,chromaSeconds);
        if(subpelQueries)fprintf(stderr,"x265 Metal subpel cache: queries=%llu hits=%llu\n",(unsigned long long)subpelQueries,(unsigned long long)subpelHits);
        if(subpelCalls)fprintf(stderr,"x265 Metal subpel completed: calls=%llu pixels=%llu gpu_seconds=%.6f\n",(unsigned long long)subpelCalls,(unsigned long long)subpelPixels,subpelSeconds);
        if(subpelCalls)fprintf(stderr,"x265 Metal subpel batches: commands=%llu phases=%llu batched_commands=%llu\n",(unsigned long long)subpelCalls,(unsigned long long)subpelPhases,(unsigned long long)subpelBatchCalls);
        [subpelSource release];[subpelReference release];[subpelPrediction release];[subpelOutput release];
        if(lowresFrames)fprintf(stderr,"x265 Metal lowres completed: frames=%llu pixels=%llu gpu_seconds=%.6f\n",(unsigned long long)lowresFrames,(unsigned long long)lowresPixels,lowresSeconds);
        [lowresSource release];[lowresOutput release];
        if(cacheScopes)fprintf(stderr,"x265 Metal candidate cache: scopes=%llu queries=%llu hits=%llu skipped_commands=%llu\n",(unsigned long long)cacheScopes,(unsigned long long)cacheQueries,(unsigned long long)cacheHits,(unsigned long long)cacheSkipped);
        if(tileCalls)fprintf(stderr,"x265 Metal candidate tiles: calls=%llu candidates=%llu gpu_seconds=%.6f\n",(unsigned long long)tileCalls,(unsigned long long)tileCandidates,tileSeconds);
        if(batchCalls||tileCalls)fprintf(stderr,"x265 Metal candidates completed: calls=%llu candidates=%llu main_candidates=%llu gpu_seconds=%.6f\n",(unsigned long long)(batchCalls+tileCalls),(unsigned long long)(batchCandidates+tileCandidates),(unsigned long long)mainCandidates,batchSeconds+tileSeconds);
        if(calls) fprintf(stderr,"x265 Metal SAD completed: calls=%llu candidates=%llu gpu_seconds=%.6f\n",(unsigned long long)calls,(unsigned long long)candidates,seconds);
        if(aqCalls) fprintf(stderr,"x265 Metal AQ completed: frames=%llu blocks=%llu gpu_seconds=%.6f\n",(unsigned long long)aqCalls,(unsigned long long)aqBlocks,aqSeconds);
        if(intraFrames)fprintf(stderr,"x265 Metal intra completed: frames=%llu blocks=%llu gpu_seconds=%.6f\n",(unsigned long long)intraFrames,(unsigned long long)intraBlocks,intraSeconds);
        if(selectFrames)fprintf(stderr,"x265 Metal intra selected: frames=%llu blocks=%llu gpu_seconds=%.6f\n",(unsigned long long)selectFrames,(unsigned long long)selectBlocks,selectSeconds);
        [selectOutput release];
        [intraSource release];[intraOutput release];
        [aqSource release];[aqOutput release];
        [source release];[reference release];[output release];[queue release];
    }
    void reserve(id<MTLBuffer> &b,size_t n) {
        if (!b || b.length<n) { [b release];b=[device newBufferWithLength:n options:MTLResourceStorageModeShared]; }
        if (!b) {fprintf(stderr,"x265 Metal SAD allocation failed\n");abort();}
    }
};
thread_local Worker worker;
}
static const uint32_t *sadDispatch(const void *source,intptr_t ss,
    const void *reference,intptr_t rs,int w,int h,int minX,int minY,int maxX,int maxY,int depth) {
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

extern "C" const uint32_t *vac_metal_sad(const void *source,intptr_t ss,const void *reference,intptr_t rs,int w,int h,int minX,int minY,int maxX,int maxY,int depth) {
    static const bool enabled=[](){const char *v=getenv("X265_METAL_ME");return v&&!strcmp(v,"1");}();
    return enabled?sadDispatch(source,ss,reference,rs,w,h,minX,minY,maxX,maxY,depth):nullptr;
}

extern "C" bool vac_metal_aq_begin(const void *const planes[3],const intptr_t strides[3],
    int width,int height,int csp,int depth,int qg) {
    worker.aqKey=nullptr;
    const char *enabled=getenv("X265_METAL_AQ");
    if(!enabled||strcmp(enabled,"1"))return false;
    if(width<=0||height<=0||width>8192||height>8192||(depth!=8&&depth!=10)||csp<0||csp>3)return false;
    std::call_once(initialized,initialize);
    @autoreleasepool {
        const int b=depth>8?2:1,step=qg==8?8:16;
        const int nx=(width+step-1)/step,ny=(height+step-1)/step,np=csp==0?1:3;
        const int hs=csp==1||csp==2?1:0,vs=csp==1?1:0;
        struct Shape { uint32_t qg,nx,ny,hs,vs,np,offset[3],stride[3]; } d={uint32_t(step),uint32_t(nx),uint32_t(ny),uint32_t(hs),uint32_t(vs),uint32_t(np),{0,0,0},{0,0,0}};
        int heights[3];size_t count=0;
        for(int p=0;p<np;p++) {
            int side=p&&hs?step/2:step;
            d.offset[p]=uint32_t(count);d.stride[p]=(nx-1)*(step>>(p?hs:0))+side;
            heights[p]=(ny-1)*(step>>(p?vs:0))+side;
            if(!planes[p]||strides[p]<d.stride[p])return false;
            count+=size_t(d.stride[p])*heights[p];
        }
        if(!worker.queue)worker.queue=[device newCommandQueue];
        worker.reserve(worker.aqSource,count*b);worker.reserve(worker.aqOutput,size_t(nx)*ny*3*sizeof(uint64_t));
        memset(worker.aqOutput.contents,0,size_t(nx)*ny*3*sizeof(uint64_t));
        for(int p=0;p<np;p++)for(int y=0;y<heights[p];y++)
            memcpy((uint8_t*)worker.aqSource.contents+(d.offset[p]+size_t(y)*d.stride[p])*b,
                (const uint8_t*)planes[p]+y*strides[p]*b,d.stride[p]*b);
        id<MTLCommandBuffer> cmd=[worker.queue commandBuffer];id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];
        if(!cmd||!enc){fprintf(stderr,"x265 Metal AQ command allocation failed\n");abort();}
        [enc setComputePipelineState:aqPipelines[b-1]];[enc setBuffer:worker.aqSource offset:0 atIndex:0];
        [enc setBuffer:worker.aqOutput offset:0 atIndex:1];[enc setBytes:&d length:sizeof(d) atIndex:2];
        [enc dispatchThreadgroups:MTLSizeMake(nx*ny,np,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [enc endEncoding];[cmd commit];[cmd waitUntilCompleted];
        if(cmd.status!=MTLCommandBufferStatusCompleted){fprintf(stderr,"x265 Metal AQ command failed\n");abort();}
        worker.aqKey=planes[0];worker.aqNx=nx;worker.aqNy=ny;worker.aqQG=qg;
        worker.aqCalls++;worker.aqBlocks+=uint64_t(nx)*ny;worker.aqSeconds+=cmd.GPUEndTime-cmd.GPUStartTime;
        return true;
    }
}
extern "C" const uint64_t *vac_metal_aq_get(const void *plane0,int x,int y,int qg) {
    const int step=qg==8?8:16;
    if(worker.aqKey!=plane0||worker.aqQG!=qg||x<0||y<0||x%step||y%step||x/step>=worker.aqNx||y/step>=worker.aqNy)return nullptr;
    return (const uint64_t*)worker.aqOutput.contents+3*(size_t(y/step)*worker.aqNx+x/step);
}
extern "C" void vac_metal_aq_end(){worker.aqKey=nullptr;}

static const uint32_t *intraDispatch(const void *pixels,intptr_t stride,int nx,int ny,int depth,bool select) {
    const char *enabled=getenv("X265_METAL_INTRA");
    if(!enabled||strcmp(enabled,"1"))return nullptr;
    if(!pixels||nx<=0||ny<=0||nx>512||ny>512||(depth!=8&&depth!=10)||stride<nx*8+9)return nullptr;
    std::call_once(initialized,initialize);
    @autoreleasepool {
        int b=depth>8?2:1,pitch=nx*8+9,height=ny*8+9;
        if(!worker.queue)worker.queue=[device newCommandQueue];
        worker.reserve(worker.intraSource,size_t(pitch)*height*b);id<MTLBuffer> &output=select?worker.selectOutput:worker.intraOutput;worker.reserve(output,size_t(nx)*ny*(select?2:35)*sizeof(uint32_t));
        const uint8_t *src=(const uint8_t*)pixels-(stride+1)*b;
        for(int y=0;y<height;y++)memcpy((uint8_t*)worker.intraSource.contents+size_t(y)*pitch*b,src+y*stride*b,pitch*b);
        id<MTLCommandBuffer> cmd=[worker.queue commandBuffer];id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];
        if(!cmd||!enc){fprintf(stderr,"x265 Metal intra command allocation failed\n");abort();}
        uint32_t shape[]={uint32_t(nx),uint32_t(ny),uint32_t(pitch),uint32_t(depth)};
        [enc setComputePipelineState:select?selectPipelines[b-1]:intraPipelines[b-1]];[enc setBuffer:worker.intraSource offset:0 atIndex:0];
        [enc setBuffer:output offset:0 atIndex:1];[enc setBytes:shape length:sizeof(shape) atIndex:2];
        [enc dispatchThreadgroups:MTLSizeMake(nx*ny,select?1:35,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [enc endEncoding];[cmd commit];[cmd waitUntilCompleted];
        if(cmd.status!=MTLCommandBufferStatusCompleted){fprintf(stderr,"x265 Metal intra command failed\n");abort();}
        if(select){worker.selectFrames++;worker.selectBlocks+=uint64_t(nx)*ny;worker.selectSeconds+=cmd.GPUEndTime-cmd.GPUStartTime;}
        else{worker.intraFrames++;worker.intraBlocks+=uint64_t(nx)*ny;worker.intraSeconds+=cmd.GPUEndTime-cmd.GPUStartTime;}
        return (const uint32_t*)output.contents;
    }
}

extern "C" const uint32_t *vac_metal_intra(const void *p,intptr_t s,int nx,int ny,int d){return intraDispatch(p,s,nx,ny,d,false);}
extern "C" const uint32_t *vac_metal_intra_select(const void *p,intptr_t s,int nx,int ny,int d){return intraDispatch(p,s,nx,ny,d,true);}

extern "C" bool vac_metal_lowres(const void *source,intptr_t ss,void *const planes[4],intptr_t ds,int w,int h,int depth,int mx,int my) {
    const char *enabled=getenv("X265_METAL_LOWRES");
    if(!enabled||strcmp(enabled,"1"))return false;
    if(!source||w<=0||h<=0||w>4096||h>4096||(depth!=8&&depth!=10)||mx<0||my<0||mx>512||my>512||ss<2*w+1||ds<w+2*mx)return false;
    for(int p=0;p<4;p++)if(!planes[p])return false;
    std::call_once(initialized,initialize);
    @autoreleasepool {
        int b=depth>8?2:1,pitch=2*w+1,rows=2*h+1,ow=w+2*mx,oh=h+2*my;
        if(!worker.queue)worker.queue=[device newCommandQueue];
        worker.reserve(worker.lowresSource,size_t(pitch)*rows*b);
        worker.reserve(worker.lowresOutput,size_t(ow)*oh*4*b);
        for(int y=0;y<rows;y++)memcpy((uint8_t*)worker.lowresSource.contents+size_t(y)*pitch*b,(const uint8_t*)source+y*ss*b,pitch*b);
        id<MTLCommandBuffer> cmd=[worker.queue commandBuffer];id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];
        if(!cmd||!enc){fprintf(stderr,"x265 Metal lowres command allocation failed\n");abort();}
        uint32_t shape[]={uint32_t(w),uint32_t(h),uint32_t(pitch),uint32_t(mx),uint32_t(my)};
        [enc setComputePipelineState:lowresPipelines[b-1]];[enc setBuffer:worker.lowresSource offset:0 atIndex:0];
        [enc setBuffer:worker.lowresOutput offset:0 atIndex:1];[enc setBytes:shape length:sizeof(shape) atIndex:2];
        [enc dispatchThreadgroups:MTLSizeMake((size_t(ow)*oh+63)/64,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [enc endEncoding];[cmd commit];[cmd waitUntilCompleted];
        if(cmd.status!=MTLCommandBufferStatusCompleted){fprintf(stderr,"x265 Metal lowres command failed\n");abort();}
        for(int p=0;p<4;p++) {
            uint8_t *dst=(uint8_t*)planes[p]-(my*ds+mx)*b;
            for(int y=0;y<oh;y++)memcpy(dst+y*ds*b,(uint8_t*)worker.lowresOutput.contents+(size_t(p)*ow*oh+size_t(y)*ow)*b,ow*b);
            // x265 copies the entire stride above/below. Retain its alignment
            // bytes from the original first/last body row; no pixel arithmetic.
            if(ds>ow)for(int y=0;y<my;y++) {
                memcpy(dst+y*ds*b+ow*b,dst+my*ds*b+ow*b,(ds-ow)*b);
                memcpy(dst+(my+h+y)*ds*b+ow*b,dst+(my+h-1)*ds*b+ow*b,(ds-ow)*b);
            }
        }
        worker.lowresFrames++;worker.lowresPixels+=uint64_t(w)*h*4;worker.lowresSeconds+=cmd.GPUEndTime-cmd.GPUStartTime;
        return true;
    }
}

static bool candidateCoordinates(const void *reference,intptr_t stride,int depth,int &x,int &y) {
    if(!worker.candidateReference||stride!=worker.candidateReferenceStride||worker.candidateMaxX-worker.candidateMinX>=stride)return false;
    intptr_t bytes=(intptr_t)(uintptr_t)reference-(intptr_t)(uintptr_t)worker.candidateReference,b=depth>8?2:1;
    if(bytes%b)return false;
    intptr_t delta=bytes/b,num=delta-worker.candidateMinX,gy=num/stride;if(num%stride<0)gy--;
    intptr_t gx=delta-gy*stride;
    if(gx<worker.candidateMinX||gx>worker.candidateMaxX||gy<worker.candidateMinY||gy>worker.candidateMaxY)return false;
    x=int(gx);y=int(gy);return true;
}
static bool candidateLookup(const void *reference,intptr_t stride,int depth,int32_t &cost) {
    int x,y;
    if(candidateCoordinates(reference,stride,depth,x,y)) {
        for(auto i=worker.candidateTiles.rbegin();i!=worker.candidateTiles.rend();++i)
            if(x>=i->x&&x<i->x+i->nx&&y>=i->y&&y<i->y+i->ny){cost=i->costs[(y-i->y)*i->nx+x-i->x];return true;}
    }
    auto found=worker.candidateCache.find(std::make_pair((uintptr_t)reference,stride));
    if(found==worker.candidateCache.end())return false;
    cost=found->second;return true;
}

extern "C" bool vac_metal_candidates(const void *source,intptr_t ss,const void *const refs[],intptr_t rs,
 int w,int h,int count,int depth,int mainEncoding,int32_t *costs) {
    static const bool enabled=[](){const char *v=getenv("X265_METAL_CANDIDATES");return v&&!strcmp(v,"1");}();
    if(!enabled)return false;
    if(!source||!refs||!costs||w<=0||h<=0||w>64||h>64||count<1||count>4||ss<w||rs<w||(depth!=8&&depth!=10))return false;
    for(int c=0;c<count;c++)if(!refs[c])return false;
    const char *cacheFlag=getenv("X265_METAL_CANDIDATE_CACHE");
    bool cache=cacheFlag&&!strcmp(cacheFlag,"1")&&worker.candidateSource==source&&worker.candidateStride==ss&&worker.candidateW==w&&worker.candidateH==h&&worker.candidateDepth==depth;
    const char *tileFlag=getenv("X265_METAL_CANDIDATE_TILES");
    if(cache&&tileFlag&&!strcmp(tileFlag,"1")&&worker.candidateReference&&rs==worker.candidateReferenceStride&&worker.candidateMaxX-worker.candidateMinX<rs) {
        for(int c=0;c<count;c++) {
            int32_t cached;int x,y;
            if(candidateLookup(refs[c],rs,depth,cached))continue;
            if(!candidateCoordinates(refs[c],rs,depth,x,y))continue;
            int x0=std::max(worker.candidateMinX,int(x)-4),y0=std::max(worker.candidateMinY,int(y)-4);
            int x1=std::min(x0+7,worker.candidateMaxX),y1=std::min(y0+7,worker.candidateMaxY),nx=x1-x0+1;
            double previous=worker.seconds;
            const uint32_t *grid=sadDispatch(source,ss,worker.candidateReference,rs,w,h,x0,y0,x1,y1,depth);
            if(!grid)continue;
            CandidateTile tile;tile.x=x0;tile.y=y0;tile.nx=nx;tile.ny=y1-y0+1;
            memcpy(tile.costs,grid,size_t(tile.nx)*tile.ny*sizeof(uint32_t));worker.candidateTiles.push_back(tile);
            uint64_t computed=uint64_t(nx)*(y1-y0+1);worker.tileCalls++;worker.tileCandidates+=computed;if(mainEncoding)worker.mainCandidates+=computed;worker.tileSeconds+=worker.seconds-previous;
        }
    }
    const void *missing[4];int index[4],unique=0;
    for(int c=0;c<count;c++) {
        if(cache){worker.cacheQueries++;if(candidateLookup(refs[c],rs,depth,costs[c])){index[c]=-1;worker.cacheHits++;continue;}}
        int m=0;for(;m<unique;m++)if(cache&&missing[m]==refs[c])break;
        if(m==unique)missing[unique++]=refs[c];else worker.cacheHits++;
        index[c]=m;
    }
    if(!unique){worker.cacheSkipped++;return true;}
    std::call_once(initialized,initialize);
    @autoreleasepool {
        int b=depth>8?2:1;size_t n=size_t(w)*h;
        if(!worker.queue)worker.queue=[device newCommandQueue];
        worker.reserve(worker.source,n*b);worker.reserve(worker.reference,n*unique*b);worker.reserve(worker.output,unique*sizeof(int32_t));
        for(int y=0;y<h;y++)memcpy((uint8_t*)worker.source.contents+size_t(y)*w*b,(const uint8_t*)source+y*ss*b,w*b);
        for(int c=0;c<unique;c++)for(int y=0;y<h;y++)memcpy((uint8_t*)worker.reference.contents+(c*n+size_t(y)*w)*b,(const uint8_t*)missing[c]+y*rs*b,w*b);
        id<MTLCommandBuffer> cmd=[worker.queue commandBuffer];id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];
        if(!cmd||!enc){fprintf(stderr,"x265 Metal candidate command allocation failed\n");abort();}
        uint32_t shape[]={uint32_t(w),uint32_t(h)};
        [enc setComputePipelineState:candidatePipelines[b-1]];[enc setBuffer:worker.source offset:0 atIndex:0];[enc setBuffer:worker.reference offset:0 atIndex:1];[enc setBuffer:worker.output offset:0 atIndex:2];[enc setBytes:shape length:sizeof(shape) atIndex:3];
        [enc dispatchThreadgroups:MTLSizeMake(unique,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];[enc endEncoding];[cmd commit];[cmd waitUntilCompleted];
        if(cmd.status!=MTLCommandBufferStatusCompleted){fprintf(stderr,"x265 Metal candidate command failed\n");abort();}
        const int32_t *computed=(const int32_t*)worker.output.contents;
        if(cache)for(int c=0;c<unique;c++)worker.candidateCache[std::make_pair((uintptr_t)missing[c],rs)]=computed[c];
        for(int c=0;c<count;c++)if(index[c]>=0)costs[c]=computed[index[c]];worker.batchCalls++;worker.batchCandidates+=unique;if(mainEncoding)worker.mainCandidates+=unique;worker.batchSeconds+=cmd.GPUEndTime-cmd.GPUStartTime;
        return true;
    }
}

extern "C" void vac_metal_candidate_scope_begin(const void *source,intptr_t stride,int w,int h,int depth) {
    static const bool enabled=[](){const char *v=getenv("X265_METAL_CANDIDATES"),*c=getenv("X265_METAL_CANDIDATE_CACHE");const char *s=getenv("X265_METAL_SUBPEL"),*sc=getenv("X265_METAL_SUBPEL_CACHE");return (v&&c&&!strcmp(v,"1")&&!strcmp(c,"1"))||(s&&sc&&!strcmp(s,"1")&&!strcmp(sc,"1"));}();
    if(!enabled)return;
    if(worker.candidateSource){fprintf(stderr,"Metal candidate cache scope nested\n");abort();}
    worker.candidateCache.clear();worker.candidateTiles.clear();worker.subpelValid=0;worker.chromaValid=0;worker.candidateReference=nullptr;worker.candidateSource=source;worker.candidateStride=stride;worker.candidateW=w;worker.candidateH=h;worker.candidateDepth=depth;worker.cacheScopes++;
}
extern "C" void vac_metal_candidate_scope_end(){worker.candidateSource=nullptr;worker.candidateReference=nullptr;worker.candidateCache.clear();worker.candidateTiles.clear();worker.subpelValid=0;worker.chromaValid=0;}

extern "C" void vac_metal_candidate_reference(const void *reference,intptr_t stride,int minX,int minY,int maxX,int maxY) {
    if(!worker.candidateSource)return;
    worker.candidateCache.clear();worker.candidateTiles.clear();worker.subpelValid=0;worker.chromaValid=0;
    worker.candidateReference=reference;worker.candidateReferenceStride=stride;worker.candidateMinX=minX;worker.candidateMinY=minY;worker.candidateMaxX=maxX;worker.candidateMaxY=maxY;
}

static bool subpelDispatch(const void *source,intptr_t ss,const void *reference,intptr_t rs,int w,int h,int depth,int xf,int yf,uint32_t costs[2],const void **prediction,int taps) {
    const char *enabled=getenv(taps==4?"X265_METAL_CHROMA":"X265_METAL_SUBPEL");if(!enabled||strcmp(enabled,"1"))return false;
    if(!source||!reference||!costs||!prediction||w<=0||h<=0||w>64||h>64||w%4||h%4||(depth!=8&&depth!=10)||xf<0||xf>(taps==4?7:3)||yf<0||yf>(taps==4?7:3)||ss<w||rs<w+(xf?taps-1:0))return false;
    const char *cacheFlag=getenv("X265_METAL_SUBPEL_CACHE");bool cache=taps==8&&cacheFlag&&!strcmp(cacheFlag,"1")&&worker.candidateSource==source&&worker.candidateStride==ss&&worker.candidateW==w&&worker.candidateH==h&&worker.candidateDepth==depth;
    if(cache){worker.subpelQueries++;for(size_t i=worker.subpelValid;i>0;i--){const SubpelEntry &entry=worker.subpelEntries[i-1];if(entry.reference==reference&&entry.stride==rs&&entry.xf==xf&&entry.yf==yf){memcpy(costs,entry.costs,sizeof(entry.costs));*prediction=entry.pixels.data();worker.subpelHits++;return true;}}}
    const char *batchFlag=getenv("X265_METAL_SUBPEL_BATCH");bool batch=cache&&batchFlag&&!strcmp(batchFlag,"1");
    int phasesX[16],phasesY[16],count=0,selected=-1;
    for(int y=0;y<(batch&&yf?4:1);y++)for(int x=0;x<(batch&&xf?4:1);x++) {
        int px=batch?x:xf,py=batch?y:yf;bool found=false;
        if(batch)for(size_t i=0;i<worker.subpelValid;i++){const SubpelEntry &entry=worker.subpelEntries[i];if(entry.reference==reference&&entry.stride==rs&&entry.xf==px&&entry.yf==py){found=true;break;}}
        if(found)continue;
        if(px==xf&&py==yf)selected=count;
        phasesX[count]=px;phasesY[count++]=py;
    }
    if(selected<0||!count){fprintf(stderr,"Metal subpel batch selection invalid\n");abort();}
    std::call_once(initialized,initialize);
    @autoreleasepool {
        int b=depth>8?2:1,left=xf?taps/2-1:0,top=yf?taps/2-1:0,pitch=w+(xf?taps-1:0),rows=h+(yf?taps-1:0);
        if(!worker.queue)worker.queue=[device newCommandQueue];
        worker.reserve(worker.subpelSource,size_t(w)*h*b);worker.reserve(worker.subpelReference,size_t(pitch)*rows*b);worker.reserve(worker.subpelPrediction,size_t(w)*h*b*count);worker.reserve(worker.subpelOutput,2*sizeof(uint32_t)*count);
        for(int y=0;y<h;y++)memcpy((uint8_t*)worker.subpelSource.contents+size_t(y)*w*b,(const uint8_t*)source+y*ss*b,w*b);
        const uint8_t *ref=(const uint8_t*)reference-(top*rs+left)*b;
        for(int y=0;y<rows;y++)memcpy((uint8_t*)worker.subpelReference.contents+size_t(y)*pitch*b,ref+y*rs*b,pitch*b);
        uint32_t shape[]={uint32_t(w),uint32_t(h),uint32_t(pitch),uint32_t(depth),uint32_t(xf),uint32_t(yf),uint32_t(left),uint32_t(top),uint32_t(taps)};
        id<MTLCommandBuffer> cmd=[worker.queue commandBuffer];id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];if(!cmd||!enc){fprintf(stderr,"Metal subpel command allocation failed\n");abort();}
        for(int i=0;i<count;i++) {
            shape[4]=phasesX[i];shape[5]=phasesY[i];
            [enc setComputePipelineState:subpelPipelines[b-1]];[enc setBuffer:worker.subpelReference offset:0 atIndex:0];[enc setBuffer:worker.subpelPrediction offset:size_t(i)*w*h*b atIndex:1];[enc setBytes:shape length:sizeof(shape) atIndex:2];[enc dispatchThreadgroups:MTLSizeMake((w*h+63)/64,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
            [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
            [enc setComputePipelineState:distortionPipelines[b-1]];[enc setBuffer:worker.subpelSource offset:0 atIndex:0];[enc setBuffer:worker.subpelPrediction offset:size_t(i)*w*h*b atIndex:1];[enc setBuffer:worker.subpelOutput offset:size_t(i)*2*sizeof(uint32_t) atIndex:2];[enc setBytes:shape length:sizeof(shape) atIndex:3];[enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        }
        [enc endEncoding];[cmd commit];[cmd waitUntilCompleted];if(cmd.status!=MTLCommandBufferStatusCompleted){fprintf(stderr,"Metal subpel command failed\n");abort();}
        memcpy(costs,(uint32_t*)worker.subpelOutput.contents+selected*2,2*sizeof(uint32_t));*prediction=(uint8_t*)worker.subpelPrediction.contents+size_t(selected)*w*h*b;if(taps==4){worker.chromaCalls++;worker.chromaPixels+=uint64_t(w)*h;worker.chromaSeconds+=cmd.GPUEndTime-cmd.GPUStartTime;}else{worker.subpelCalls++;worker.subpelPhases+=count;if(count>1)worker.subpelBatchCalls++;worker.subpelPixels+=uint64_t(w)*h*count;worker.subpelSeconds+=cmd.GPUEndTime-cmd.GPUStartTime;}
        if(cache) {
            size_t first=worker.subpelValid;
            for(int i=0;i<count;i++) {
                if(worker.subpelEntries.size()==worker.subpelValid)worker.subpelEntries.emplace_back();SubpelEntry &entry=worker.subpelEntries[worker.subpelValid++];entry.reference=reference;entry.stride=rs;entry.xf=phasesX[i];entry.yf=phasesY[i];memcpy(entry.costs,(uint32_t*)worker.subpelOutput.contents+i*2,sizeof(entry.costs));entry.pixels.resize(size_t(w)*h*b);memcpy(entry.pixels.data(),(uint8_t*)worker.subpelPrediction.contents+size_t(i)*w*h*b,entry.pixels.size());
            }
            *prediction=worker.subpelEntries[first+selected].pixels.data();
        }
        return true;
    }
}

extern "C" bool vac_metal_subpel(const void *s,intptr_t ss,const void *r,intptr_t rs,int w,int h,int d,int x,int y,uint32_t c[2],const void **p){return subpelDispatch(s,ss,r,rs,w,h,d,x,y,c,p,8);}
extern "C" bool vac_metal_chroma(const void *s,intptr_t ss,const void *r,intptr_t rs,int w,int h,int d,int x,int y,uint32_t c[2],const void **p){return subpelDispatch(s,ss,r,rs,w,h,d,x,y,c,p,4);}

extern "C" bool vac_metal_chroma_pair(const void *const sources[2],intptr_t ss,const void *const refs[2],intptr_t rs,
 int w,int h,int depth,int xf,int yf,uint32_t costs[4],const void *predictions[2]) {
    const char *enabled=getenv("X265_METAL_CHROMA"),*paired=getenv("X265_METAL_CHROMA_PAIR");
    if(!enabled||strcmp(enabled,"1")||!paired||strcmp(paired,"1"))return false;
    if(!sources||!refs||!sources[0]||!sources[1]||!refs[0]||!refs[1]||!costs||!predictions||w<=0||h<=0||w>64||h>64||w%4||h%4||(depth!=8&&depth!=10)||xf<0||xf>7||yf<0||yf>7||ss<w||rs<w+(xf?3:0))return false;
    const char *cacheFlag=getenv("X265_METAL_SUBPEL_CACHE");
    bool cache=cacheFlag&&!strcmp(cacheFlag,"1")&&worker.candidateSource&&worker.candidateDepth==depth;
    if(cache) {
        worker.chromaQueries++;
        for(size_t i=worker.chromaValid;i>0;i--) {
            const ChromaPairEntry &entry=worker.chromaEntries[i-1];
            if(entry.sources[0]==sources[0]&&entry.sources[1]==sources[1]&&entry.refs[0]==refs[0]&&entry.refs[1]==refs[1]&&entry.ss==ss&&entry.rs==rs&&entry.w==w&&entry.h==h&&entry.depth==depth&&entry.xf==xf&&entry.yf==yf) {
                memcpy(costs,entry.costs,sizeof(entry.costs));predictions[0]=entry.pixels.data();predictions[1]=entry.pixels.data()+size_t(w)*h*(depth>8?2:1);worker.chromaHits++;return true;
            }
        }
    }
    std::call_once(initialized,initialize);
    @autoreleasepool {
        int b=depth>8?2:1,left=xf?1:0,top=yf?1:0,pitch=w+(xf?3:0),rows=h+(yf?3:0);size_t pixels=size_t(w)*h*b,region=size_t(pitch)*rows*b;
        if(!worker.queue)worker.queue=[device newCommandQueue];
        worker.reserve(worker.subpelSource,pixels*2);worker.reserve(worker.subpelReference,region*2);worker.reserve(worker.subpelPrediction,pixels*2);worker.reserve(worker.subpelOutput,4*sizeof(uint32_t));
        for(int p=0;p<2;p++) {
            for(int y=0;y<h;y++)memcpy((uint8_t*)worker.subpelSource.contents+p*pixels+size_t(y)*w*b,(const uint8_t*)sources[p]+y*ss*b,w*b);
            const uint8_t *ref=(const uint8_t*)refs[p]-(top*rs+left)*b;
            for(int y=0;y<rows;y++)memcpy((uint8_t*)worker.subpelReference.contents+p*region+size_t(y)*pitch*b,ref+y*rs*b,pitch*b);
        }
        uint32_t shape[]={uint32_t(w),uint32_t(h),uint32_t(pitch),uint32_t(depth),uint32_t(xf),uint32_t(yf),uint32_t(left),uint32_t(top),4};
        id<MTLCommandBuffer> cmd=[worker.queue commandBuffer];id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];if(!cmd||!enc){fprintf(stderr,"Metal chroma pair command allocation failed\n");abort();}
        for(int p=0;p<2;p++) {
            [enc setComputePipelineState:subpelPipelines[b-1]];[enc setBuffer:worker.subpelReference offset:p*region atIndex:0];[enc setBuffer:worker.subpelPrediction offset:p*pixels atIndex:1];[enc setBytes:shape length:sizeof(shape) atIndex:2];[enc dispatchThreadgroups:MTLSizeMake((w*h+63)/64,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
            [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
            [enc setComputePipelineState:distortionPipelines[b-1]];[enc setBuffer:worker.subpelSource offset:p*pixels atIndex:0];[enc setBuffer:worker.subpelPrediction offset:p*pixels atIndex:1];[enc setBuffer:worker.subpelOutput offset:p*2*sizeof(uint32_t) atIndex:2];[enc setBytes:shape length:sizeof(shape) atIndex:3];[enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        }
        [enc endEncoding];[cmd commit];[cmd waitUntilCompleted];if(cmd.status!=MTLCommandBufferStatusCompleted){fprintf(stderr,"Metal chroma pair command failed\n");abort();}
        memcpy(costs,worker.subpelOutput.contents,4*sizeof(uint32_t));predictions[0]=worker.subpelPrediction.contents;predictions[1]=(uint8_t*)worker.subpelPrediction.contents+pixels;
        if(cache) {
            if(worker.chromaEntries.size()==worker.chromaValid)worker.chromaEntries.emplace_back();
            ChromaPairEntry &entry=worker.chromaEntries[worker.chromaValid++];
            for(int p=0;p<2;p++){entry.sources[p]=sources[p];entry.refs[p]=refs[p];}
            entry.ss=ss;entry.rs=rs;entry.w=w;entry.h=h;entry.depth=depth;entry.xf=xf;entry.yf=yf;
            memcpy(entry.costs,costs,sizeof(entry.costs));entry.pixels.resize(pixels*2);memcpy(entry.pixels.data(),worker.subpelPrediction.contents,pixels*2);
            predictions[0]=entry.pixels.data();predictions[1]=entry.pixels.data()+pixels;
        }
        worker.chromaCalls++;worker.chromaPairCalls++;worker.chromaPixels+=uint64_t(w)*h*2;worker.chromaSeconds+=cmd.GPUEndTime-cmd.GPUStartTime;return true;
    }
}

static bool lowresCostDispatch(const void *source,intptr_t ss,const void *const a[],const void *const b[],intptr_t rs,int depth,int count,uint32_t *costs,const void **prediction,const int32_t *mvCosts=nullptr,int metric=0,int baseline=0,bool center=false,int32_t *selection=nullptr,const VacMetalMvLookup *lookup=nullptr) {
    const char *flag=getenv("X265_METAL_LOWRES_QPEL");if(!flag||strcmp(flag,"1"))return false;
    if(!source||!a||!b||!costs||!prediction||ss<8||rs<8||(depth!=8&&depth!=10)||count<1||count>9)return false;
    for(int c=0;c<count;c++)if(!a[c]||!b[c])return false;
    if(mvCosts){if(!selection||metric<0||metric>1||baseline<0)return false;for(int c=0;c<count;c++)if(mvCosts[c]<0||mvCosts[c]>INT32_MAX-(1<<20))return false;}
    if(lookup){if(!selection||metric<0||metric>1||baseline<0||!lookup->xCosts||!lookup->yCosts||!lookup->xy||lookup->xCount<1||lookup->xCount>32||lookup->yCount<1||lookup->yCount>32)return false;for(int c=0;c<count;c++){int64_t x=int64_t(lookup->xy[c*2])-lookup->xOrigin,y=int64_t(lookup->xy[c*2+1])-lookup->yOrigin;if(x<0||x>=lookup->xCount||y<0||y>=lookup->yCount)return false;}}
    bool decision=mvCosts||lookup;
    std::call_once(initialized,initialize);
    @autoreleasepool {
        int bytes=depth>8?2:1;
        if(!worker.queue)worker.queue=[device newCommandQueue];
        worker.reserve(worker.subpelSource,64*bytes);worker.reserve(worker.subpelReference,128*bytes*count);worker.reserve(worker.subpelPrediction,64*bytes*count);worker.reserve(worker.subpelOutput,(2*count+(decision?2:0))*sizeof(uint32_t));
        for(int y=0;y<8;y++)memcpy((uint8_t*)worker.subpelSource.contents+y*8*bytes,(const uint8_t*)source+y*ss*bytes,8*bytes);
        for(int c=0;c<count;c++)for(int y=0;y<8;y++){memcpy((uint8_t*)worker.subpelReference.contents+(c*128+y*8)*bytes,(const uint8_t*)a[c]+y*rs*bytes,8*bytes);memcpy((uint8_t*)worker.subpelReference.contents+(c*128+64+y*8)*bytes,(const uint8_t*)b[c]+y*rs*bytes,8*bytes);}
        id<MTLCommandBuffer> cmd=[worker.queue commandBuffer];id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];if(!cmd||!enc){fprintf(stderr,"Metal lowres cost command allocation failed\n");abort();}
        [enc setComputePipelineState:lowresCostPipelines[bytes-1]];[enc setBuffer:worker.subpelSource offset:0 atIndex:0];[enc setBuffer:worker.subpelReference offset:0 atIndex:1];[enc setBuffer:worker.subpelPrediction offset:0 atIndex:2];[enc setBuffer:worker.subpelOutput offset:0 atIndex:3];[enc dispatchThreadgroups:MTLSizeMake(count,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        if(decision){int32_t opts[]={count,metric,baseline,center?1:0,lookup?lookup->xOrigin:0,lookup?lookup->yOrigin:0,lookup?lookup->xCount:0,lookup?lookup->yCount:0};[enc memoryBarrierWithScope:MTLBarrierScopeBuffers];[enc setComputePipelineState:lookup?lowresLookupPipeline:lowresSelectPipeline];[enc setBuffer:worker.subpelOutput offset:0 atIndex:0];
            if(lookup){size_t n=lookup->xCount+lookup->yCount,offset=(n*sizeof(uint16_t)+7)&~size_t(7);worker.reserve(worker.lowresMvData,offset+count*2*sizeof(int32_t));memcpy(worker.lowresMvData.contents,lookup->xCosts,lookup->xCount*sizeof(uint16_t));memcpy((uint16_t*)worker.lowresMvData.contents+lookup->xCount,lookup->yCosts,lookup->yCount*sizeof(uint16_t));memcpy((uint8_t*)worker.lowresMvData.contents+offset,lookup->xy,count*2*sizeof(int32_t));[enc setBuffer:worker.lowresMvData offset:0 atIndex:1];[enc setBuffer:worker.lowresMvData offset:offset atIndex:4];}
            else [enc setBytes:mvCosts length:count*sizeof(int32_t) atIndex:1];
            [enc setBuffer:worker.subpelOutput offset:2*count*sizeof(uint32_t) atIndex:2];[enc setBytes:opts length:sizeof(opts) atIndex:3];[enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];}
        [enc endEncoding];[cmd commit];[cmd waitUntilCompleted];if(cmd.status!=MTLCommandBufferStatusCompleted){fprintf(stderr,"Metal lowres cost command failed\n");abort();}
        memcpy(costs,worker.subpelOutput.contents,2*sizeof(uint32_t)*count);if(decision){memcpy(selection,(uint32_t*)worker.subpelOutput.contents+2*count,2*sizeof(int32_t));worker.lowresSelectCalls++;if(lookup)worker.lowresLookupCalls++;}*prediction=worker.subpelPrediction.contents;worker.lowresCostCalls++;worker.lowresCostCandidates+=count;if(count>1)worker.lowresCostBatchCalls++;worker.lowresCostSeconds+=cmd.GPUEndTime-cmd.GPUStartTime;return true;
    }
}
extern "C" bool vac_metal_lowres_cost(const void *source,intptr_t ss,const void *a,const void *b,intptr_t rs,int depth,uint32_t costs[2],const void **prediction) {const void *aa[1]={a},*bb[1]={b};return lowresCostDispatch(source,ss,aa,bb,rs,depth,1,costs,prediction);}
extern "C" bool vac_metal_lowres_cost_batch(const void *source,intptr_t ss,const void *const a[],const void *const b[],intptr_t rs,int depth,int count,uint32_t *costs,const void **prediction) {
    const char *flag=getenv("X265_METAL_LOWRES_QPEL_BATCH");if(!flag||strcmp(flag,"1"))return false;return lowresCostDispatch(source,ss,a,b,rs,depth,count,costs,prediction);
}

extern "C" bool vac_metal_subpel_fused(const VacMetalPlane planes[3],int depth,uint32_t costs[6],const void *predictions[3]) {
    const char *flag=getenv("X265_METAL_SUBPEL_FUSED"),*luma=getenv("X265_METAL_SUBPEL"),*chroma=getenv("X265_METAL_CHROMA");
    if(!flag||strcmp(flag,"1")||!luma||strcmp(luma,"1")||!chroma||strcmp(chroma,"1"))return false;
    if(!planes||!costs||!predictions||(depth!=8&&depth!=10))return false;
    uint32_t shape[3][9];size_t sourceOffset[3],refOffset[3],totalPixels=0,totalReference=0;int bytes=depth>8?2:1;
    for(int i=0;i<3;i++) {
        const VacMetalPlane &p=planes[i];int taps=i?4:8;
        if(!p.source||!p.reference||p.taps!=taps||p.width<=0||p.height<=0||p.width>64||p.height>64||p.width%4||p.height%4||p.xFrac<0||p.xFrac>(i?7:3)||p.yFrac<0||p.yFrac>(i?7:3)||p.sourceStride<p.width||p.referenceStride<p.width+(p.xFrac?taps-1:0))return false;
        int left=p.xFrac?taps/2-1:0,top=p.yFrac?taps/2-1:0,pitch=p.width+(p.xFrac?taps-1:0);
        uint32_t values[]={uint32_t(p.width),uint32_t(p.height),uint32_t(pitch),uint32_t(depth),uint32_t(p.xFrac),uint32_t(p.yFrac),uint32_t(left),uint32_t(top),uint32_t(taps)};memcpy(shape[i],values,sizeof(values));
        sourceOffset[i]=totalPixels*bytes;refOffset[i]=totalReference*bytes;totalPixels+=size_t(p.width)*p.height;totalReference+=size_t(pitch)*(p.height+(p.yFrac?taps-1:0));
    }
    std::call_once(initialized,initialize);
    @autoreleasepool {
        if(!worker.queue)worker.queue=[device newCommandQueue];
        worker.reserve(worker.subpelSource,totalPixels*bytes);worker.reserve(worker.subpelReference,totalReference*bytes);worker.reserve(worker.subpelPrediction,totalPixels*bytes);worker.reserve(worker.subpelOutput,6*sizeof(uint32_t));
        for(int i=0;i<3;i++) {
            const VacMetalPlane &p=planes[i];int pitch=shape[i][2],rows=p.height+(p.yFrac?p.taps-1:0);
            for(int y=0;y<p.height;y++)memcpy((uint8_t*)worker.subpelSource.contents+sourceOffset[i]+size_t(y)*p.width*bytes,(const uint8_t*)p.source+y*p.sourceStride*bytes,p.width*bytes);
            const uint8_t *ref=(const uint8_t*)p.reference-(shape[i][7]*p.referenceStride+shape[i][6])*bytes;
            for(int y=0;y<rows;y++)memcpy((uint8_t*)worker.subpelReference.contents+refOffset[i]+size_t(y)*pitch*bytes,ref+y*p.referenceStride*bytes,pitch*bytes);
        }
        id<MTLCommandBuffer> cmd=[worker.queue commandBuffer];id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];if(!cmd||!enc){fprintf(stderr,"Metal fused command allocation failed\n");abort();}
        for(int i=0;i<3;i++) {
            int w=planes[i].width,h=planes[i].height;
            [enc setComputePipelineState:subpelPipelines[bytes-1]];[enc setBuffer:worker.subpelReference offset:refOffset[i] atIndex:0];[enc setBuffer:worker.subpelPrediction offset:sourceOffset[i] atIndex:1];[enc setBytes:shape[i] length:sizeof(shape[i]) atIndex:2];[enc dispatchThreadgroups:MTLSizeMake((w*h+63)/64,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
            [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
            [enc setComputePipelineState:distortionPipelines[bytes-1]];[enc setBuffer:worker.subpelSource offset:sourceOffset[i] atIndex:0];[enc setBuffer:worker.subpelPrediction offset:sourceOffset[i] atIndex:1];[enc setBuffer:worker.subpelOutput offset:i*2*sizeof(uint32_t) atIndex:2];[enc setBytes:shape[i] length:sizeof(shape[i]) atIndex:3];[enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        }
        [enc endEncoding];[cmd commit];[cmd waitUntilCompleted];if(cmd.status!=MTLCommandBufferStatusCompleted){fprintf(stderr,"Metal fused command failed\n");abort();}
        memcpy(costs,worker.subpelOutput.contents,6*sizeof(uint32_t));for(int i=0;i<3;i++)predictions[i]=(uint8_t*)worker.subpelPrediction.contents+sourceOffset[i];worker.fusedCalls++;worker.fusedPixels+=totalPixels;worker.fusedSeconds+=cmd.GPUEndTime-cmd.GPUStartTime;return true;
    }
}

extern "C" bool vac_metal_lowres_select(const void *source,intptr_t ss,const void *const a[],const void *const b[],intptr_t rs,int depth,int count,const int32_t *mvCosts,int metric,int baseline,bool center,uint32_t *costs,const void **predictions,int32_t selection[2]) {
    const char *flag=getenv("X265_METAL_LOWRES_SELECT"),*batch=getenv("X265_METAL_LOWRES_QPEL_BATCH");if(!flag||strcmp(flag,"1")||!batch||strcmp(batch,"1")||!mvCosts||!selection)return false;return lowresCostDispatch(source,ss,a,b,rs,depth,count,costs,predictions,mvCosts,metric,baseline,center,selection);
}

extern "C" bool vac_metal_lowres_lookup(const void *source,intptr_t ss,const void *const a[],const void *const b[],intptr_t rs,int depth,int count,const VacMetalMvLookup *table,int metric,int baseline,bool center,uint32_t *costs,const void **predictions,int32_t selection[2]) {
    const char *flag=getenv("X265_METAL_LOWRES_MVCOST"),*select=getenv("X265_METAL_LOWRES_SELECT"),*batch=getenv("X265_METAL_LOWRES_QPEL_BATCH");if(!flag||strcmp(flag,"1")||!select||strcmp(select,"1")||!batch||strcmp(batch,"1")||!table||!selection)return false;return lowresCostDispatch(source,ss,a,b,rs,depth,count,costs,predictions,nullptr,metric,baseline,center,selection,table);
}
