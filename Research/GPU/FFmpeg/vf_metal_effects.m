/* LGPL-2.1-or-later. GPU YUV/RGB conversion, color and spatial effects.
 * Encoding, timestamps and frame ownership remain FFmpeg software paths. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "libavutil/opt.h"
#include "libavutil/pixdesc.h"
#include "avfilter.h"
#include "filters.h"
#include "formats.h"
#include "video.h"
#include "metal_effects_shader.h"
typedef struct ColorShape {uint32_t width,height,stride,reserved0;float exposure,contrast,saturation,reserved;} ColorShape;
typedef struct BlurShape {uint32_t width,height,stride,radius,vertical;float amount;uint32_t reserved0,reserved1;} BlurShape;
typedef struct YuvShape {
    uint32_t width,height,depth,vshift,yOffset,uOffset,vOffset,yStride,cStride,fullRange;
    float kr,kb,chromaX,chromaY;
} YuvShape;
typedef struct EffectsContext {
    const AVClass *class;float exposure,contrast,saturation,blur,sharpen;
    id<MTLDevice> device;id<MTLCommandQueue> queue;id<MTLComputePipelineState> pipeline[7];
    id<MTLBuffer> input,rgb[4],weights[2];
    uint32_t radius[2];int64_t frames;double seconds;
} EffectsContext;
static int active(EffectsContext *s) {return s->exposure!=0 || s->contrast!=1 || s->saturation!=1 || s->blur!=0 || s->sharpen!=0;}
static int point_active(EffectsContext *s) {return s->exposure!=0 || s->contrast!=1 || s->saturation!=1;}
static void release_output(void *opaque,uint8_t *data) {[(id<MTLBuffer>)opaque release];}
static int initialize(AVFilterContext *ctx,int w,int h,int depth,int vshift) {
    EffectsContext *s=ctx->priv;if(s->device)return 0;
    @autoreleasepool {
        s->device=MTLCreateSystemDefaultDevice();s->queue=[s->device newCommandQueue];NSError *error=nil;
        id<MTLLibrary> lib=[s->device newLibraryWithSource:@(metal_effects_shader) options:nil error:&error];
        NSString *names[]={depth==10?@"yuv10ToRGB":@"yuv8ToRGB",@"color709",@"gaussianRGB",@"unsharpRGB",depth==10?@"rgbToYuv10":@"rgbToYuv8"};
        int ret=0;
        for(int i=0;i<5;i++){id<MTLFunction> fn=[lib newFunctionWithName:names[i]];if(fn)s->pipeline[i]=[s->device newComputePipelineStateWithFunction:fn error:&error];[fn release];if(!s->pipeline[i] || s->pipeline[i].maxTotalThreadsPerThreadgroup<128)ret=AVERROR_EXTERNAL;}
        [lib release];
        if(!s->queue || ret<0){av_log(ctx,AV_LOG_ERROR,"Metal effects initialization failed: %s\n",error.localizedDescription.UTF8String);return AVERROR_EXTERNAL;}
        size_t samples=(size_t)w*h+(size_t)w*(h>>vshift),bytes=depth==10?2:1;
        s->input=[s->device newBufferWithLength:samples*bytes options:MTLResourceStorageModeShared];
        for(int i=0;i<4;i++) {
            int needed=i==0 || (i==1 ? point_active(s)||s->sharpen>0 : s->blur>0||s->sharpen>0);
            if(!needed)continue;
            s->rgb[i]=[s->device newBufferWithLength:(size_t)w*h*16 options:MTLResourceStorageModePrivate];if(!s->rgb[i])return AVERROR(ENOMEM);
        }
        if(!s->input)return AVERROR(ENOMEM);
        for(int i=0;i<2;i++) {
            float sigma=i?1.f:s->blur;if(sigma==0 || (i && s->sharpen==0))continue;uint32_t radius=(uint32_t)ceilf(3*sigma);s->radius[i]=radius;
            s->weights[i]=[s->device newBufferWithLength:(2*radius+1)*sizeof(float) options:MTLResourceStorageModeShared];if(!s->weights[i])return AVERROR(ENOMEM);
            float *weights=s->weights[i].contents;double sum=0;
            for(int x=-(int)radius;x<=(int)radius;x++){weights[x+radius]=exp(-(double)x*x/(2*sigma*sigma));sum+=weights[x+radius];}
            for(uint32_t x=0;x<2*radius+1;x++)weights[x]/=sum;
        }
        av_log(ctx,AV_LOG_INFO,"Metal effects GPU: %s\n",s->device.name.UTF8String);
    }
    return 0;
}
static int config_output(AVFilterLink *out) {
    AVFilterLink *in=out->src->inputs[0];EffectsContext *s=out->src->priv;
    out->w=in->w;out->h=in->h;out->sample_aspect_ratio=in->sample_aspect_ratio;
    if(!active(s))return 0;
    if((in->w|in->h)&1 || in->w>8192 || in->h>8192)return AVERROR(EINVAL);
    const AVPixFmtDescriptor *desc=av_pix_fmt_desc_get(in->format);
    return initialize(out->src,in->w,in->h,desc->comp[0].depth,desc->log2_chroma_h);
}
static id<MTLComputeCommandEncoder> encoder(EffectsContext *s,id<MTLCommandBuffer> cmd,int pipeline) {
    id<MTLComputeCommandEncoder> enc=[cmd computeCommandEncoder];if(enc)[enc setComputePipelineState:s->pipeline[pipeline]];return enc;
}
static void dispatch(id<MTLComputeCommandEncoder> enc,int w,int h) {
    [enc dispatchThreads:MTLSizeMake(w,h,1) threadsPerThreadgroup:MTLSizeMake(16,8,1)];[enc endEncoding];
}
static int gaussian(EffectsContext *s,id<MTLCommandBuffer> cmd,int original,int result,int weight,int w,int h) {
    BlurShape shape={(uint32_t)w,(uint32_t)h,(uint32_t)w,s->radius[weight],0,0,0,0};
    for(int pass=0;pass<2;pass++) {
        shape.vertical=pass;id<MTLComputeCommandEncoder> enc=encoder(s,cmd,2);if(!enc)return AVERROR_EXTERNAL;
        [enc setBuffer:s->rgb[pass?2:original] offset:0 atIndex:0];[enc setBuffer:s->rgb[pass?result:2] offset:0 atIndex:1];
        [enc setBytes:&shape length:sizeof(shape) atIndex:2];[enc setBuffer:s->weights[weight] offset:0 atIndex:3];dispatch(enc,w,h);
    }
    return 0;
}
static int filter_frame(AVFilterLink *inlink,AVFrame *in) {
    AVFilterContext *ctx=inlink->dst;EffectsContext *s=ctx->priv;
    if(!active(s))return ff_filter_frame(ctx->outputs[0],in);
    int ret=AVERROR_EXTERNAL;AVFrame *out=NULL;
    // Never silently reinterpret camera Log or HDR as Rec.709 color.
    if(point_active(s) && (in->colorspace!=AVCOL_SPC_BT709 || in->color_trc!=AVCOL_TRC_BT709 || in->color_primaries!=AVCOL_PRI_BT709)) {
        av_log(ctx,AV_LOG_ERROR,"Metal color adjustments require explicitly tagged Rec.709 SDR input\n");ret=AVERROR(EINVAL);goto fail;
    }
    const AVPixFmtDescriptor *desc=av_pix_fmt_desc_get(in->format);int w=in->width,h=in->height,depth=desc->comp[0].depth,bytes=depth==10?2:1,vshift=desc->log2_chroma_h;
    YuvShape shape={w,h,depth,vshift,0,w*h,w*h+(w/2)*(h>>vshift),w,w/2,in->color_range==AVCOL_RANGE_JPEG || in->format==AV_PIX_FMT_YUVJ420P,0.2126f,0.0722f,0,0.5f};
    if(in->colorspace==AVCOL_SPC_BT470BG || in->colorspace==AVCOL_SPC_SMPTE170M){shape.kr=0.299f;shape.kb=0.114f;}
    else if(in->colorspace==AVCOL_SPC_BT2020_NCL){shape.kr=0.2627f;shape.kb=0.0593f;}
    else if(in->colorspace!=AVCOL_SPC_BT709){av_log(ctx,AV_LOG_ERROR,"Metal effects require a known BT.709/BT.601/BT.2020 NCL YUV matrix\n");ret=AVERROR(EINVAL);goto fail;}
    if(in->chroma_location==AVCHROMA_LOC_CENTER)shape.chromaX=0.5f;
    else if(in->chroma_location==AVCHROMA_LOC_TOPLEFT)shape.chromaY=0;
    else if(in->chroma_location!=AVCHROMA_LOC_LEFT && in->chroma_location!=AVCHROMA_LOC_UNSPECIFIED){av_log(ctx,AV_LOG_ERROR,"Unsupported source chroma location\n");ret=AVERROR(EINVAL);goto fail;}
    if(!vshift)shape.chromaY=0;
    out=av_frame_alloc();if(!out){ret=AVERROR(ENOMEM);goto fail;}
    if((ret=av_frame_copy_props(out,in))<0)goto fail;
    out->width=w;out->height=h;out->format=in->format;out->chroma_location=AVCHROMA_LOC_CENTER;
    @autoreleasepool {
        int offset=0;
        for(int p=0;p<3;p++){int pw=p?w/2:w,ph=p?h>>vshift:h;for(int y=0;y<ph;y++)memcpy((uint8_t*)s->input.contents+(offset+y*pw)*bytes,in->data[p]+(ptrdiff_t)y*in->linesize[p],pw*bytes);offset+=pw*ph;}
        YuvShape outShape=shape;outShape.yStride=FFALIGN(w*bytes,64)/bytes;outShape.cStride=FFALIGN(w/2*bytes,64)/bytes;
        outShape.uOffset=outShape.yStride*h;outShape.vOffset=outShape.uOffset+outShape.cStride*(h>>vshift);
        size_t length=((size_t)outShape.vOffset+outShape.cStride*(h>>vshift))*bytes+64;
        id<MTLBuffer> output=[s->device newBufferWithLength:length options:MTLResourceStorageModeShared];if(!output){ret=AVERROR(ENOMEM);goto fail;}
        out->buf[0]=av_buffer_create(output.contents,length,release_output,(void*)output,0);if(!out->buf[0]){[output release];ret=AVERROR(ENOMEM);goto fail;}
        out->data[0]=out->buf[0]->data;out->data[1]=out->data[0]+outShape.uOffset*bytes;out->data[2]=out->data[0]+outShape.vOffset*bytes;
        out->linesize[0]=outShape.yStride*bytes;out->linesize[1]=out->linesize[2]=outShape.cStride*bytes;
        id<MTLCommandBuffer> cmd=[s->queue commandBuffer];id<MTLComputeCommandEncoder> enc=encoder(s,cmd,0);if(!cmd || !enc){ret=AVERROR_EXTERNAL;goto fail;}
        [enc setBuffer:s->input offset:0 atIndex:0];[enc setBuffer:s->rgb[0] offset:0 atIndex:1];[enc setBytes:&shape length:sizeof(shape) atIndex:2];dispatch(enc,w,h);
        int current=0;
        if(point_active(s)) {
            ColorShape color={w,h,w,0,s->exposure,s->contrast,s->saturation,0};enc=encoder(s,cmd,1);if(!enc){ret=AVERROR_EXTERNAL;goto fail;}
            [enc setBuffer:s->rgb[0] offset:0 atIndex:0];[enc setBuffer:s->rgb[1] offset:0 atIndex:1];[enc setBytes:&color length:sizeof(color) atIndex:2];dispatch(enc,w,h);current=1;
        }
        if(s->blur>0){if((ret=gaussian(s,cmd,current,3,0,w,h))<0)goto fail;current=3;}
        if(s->sharpen>0) {
            int blurred=current==3?0:3,target=current==1?0:1;
            if((ret=gaussian(s,cmd,current,blurred,1,w,h))<0)goto fail;
            BlurShape sharp={w,h,w,0,0,s->sharpen,0,0};enc=encoder(s,cmd,3);if(!enc){ret=AVERROR_EXTERNAL;goto fail;}
            [enc setBuffer:s->rgb[current] offset:0 atIndex:0];[enc setBuffer:s->rgb[blurred] offset:0 atIndex:1];[enc setBuffer:s->rgb[target] offset:0 atIndex:2];[enc setBytes:&sharp length:sizeof(sharp) atIndex:3];dispatch(enc,w,h);current=target;
        }
        enc=encoder(s,cmd,4);if(!enc){ret=AVERROR_EXTERNAL;goto fail;}
        [enc setBuffer:s->rgb[current] offset:0 atIndex:0];[enc setBuffer:output offset:0 atIndex:1];[enc setBytes:&outShape length:sizeof(outShape) atIndex:2];dispatch(enc,w,h);
        [cmd commit];[cmd waitUntilCompleted];if(cmd.status!=MTLCommandBufferStatusCompleted){av_log(ctx,AV_LOG_ERROR,"Metal effects command failed\n");ret=AVERROR_EXTERNAL;goto fail;}
        s->frames++;s->seconds+=cmd.GPUEndTime-cmd.GPUStartTime;
    }
    av_frame_free(&in);return ff_filter_frame(ctx->outputs[0],out);
fail:
    av_frame_free(&in);av_frame_free(&out);return ret;
}
static void uninit(AVFilterContext *ctx) {
    EffectsContext *s=ctx->priv;
    if(s->frames)av_log(ctx,AV_LOG_INFO,"Metal effects completed: frames=%lld gpu_seconds=%.6f\n",(long long)s->frames,s->seconds);
    for(int i=0;i<7;i++)[s->pipeline[i] release];for(int i=0;i<4;i++)[s->rgb[i] release];for(int i=0;i<2;i++)[s->weights[i] release];
    [s->input release];[s->queue release];[s->device release];
}
#define OFFSET(x) offsetof(EffectsContext,x)
#define FLAGS AV_OPT_FLAG_FILTERING_PARAM|AV_OPT_FLAG_VIDEO_PARAM
static const AVOption metal_effects_options[]={
    {"exposure","Rec.709 exposure in stops",OFFSET(exposure),AV_OPT_TYPE_FLOAT,{.dbl=0},-5,5,FLAGS},
    {"contrast","RGB contrast about 0.5",OFFSET(contrast),AV_OPT_TYPE_FLOAT,{.dbl=1},0,3,FLAGS},
    {"saturation","Rec.709 saturation",OFFSET(saturation),AV_OPT_TYPE_FLOAT,{.dbl=1},0,3,FLAGS},
    {"blur","Gaussian sigma in output pixels",OFFSET(blur),AV_OPT_TYPE_FLOAT,{.dbl=0},0,10,FLAGS},
    {"sharpen","Unsharp strength with sigma 1",OFFSET(sharpen),AV_OPT_TYPE_FLOAT,{.dbl=0},0,3,FLAGS},
    {NULL}
};
AVFILTER_DEFINE_CLASS(metal_effects);
static const AVFilterPad inputs[]={{.name="default",.type=AVMEDIA_TYPE_VIDEO,.filter_frame=filter_frame}};
static const AVFilterPad outputs[]={{.name="default",.type=AVMEDIA_TYPE_VIDEO,.config_props=config_output}};
static const enum AVPixelFormat formats[]={AV_PIX_FMT_YUV420P,AV_PIX_FMT_YUVJ420P,AV_PIX_FMT_YUV420P10LE,AV_PIX_FMT_YUV422P10LE,AV_PIX_FMT_NONE};
const FFFilter ff_vf_metal_effects={
    .p.name="metal_effects",.p.description=NULL_IF_CONFIG_SMALL("Metal YUV/RGB color and spatial effects; software encoding compatible"),
    .p.priv_class=&metal_effects_class,.priv_size=sizeof(EffectsContext),.uninit=uninit,
    FILTER_INPUTS(inputs),FILTER_OUTPUTS(outputs),FILTER_PIXFMTS_ARRAY(formats)
};
