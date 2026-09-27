/* Metal planar Lanczos scaler. LGPL-2.1-or-later; research branch. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "libavutil/opt.h"
#include "libavutil/pixdesc.h"
#include "libavutil/time.h"
#include "avfilter.h"
#include "filters.h"
#include "video.h"
#include "metal_scale_shader.h"

typedef struct Tap { uint32_t index; float weight; } Tap;
typedef struct Axis { id<MTLBuffer> buffer; int taps; } Axis;
typedef struct MetalScaleContext {
    const AVClass *class;
    int w, h;
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLComputePipelineState> horizontal, vertical;
    id<MTLBuffer> input, scratch;
    Axis x[2], y[2];
    int64_t frames;
    double gpu_seconds, copy_seconds;
} MetalScaleContext;

static float sinc_weight(float x) {
    return fabsf(x) < 0.00001f ? 1.f : sinf(M_PI * x) / (M_PI * x);
}
static int make_axis(MetalScaleContext *s, Axis *axis, int input, int output) {
    float scale = (float)input / output;
    int count = (int)ceilf(6 * scale) + 1;
    axis->taps = count;
    axis->buffer = [s->device newBufferWithLength:(size_t)output * count * sizeof(Tap) options:MTLResourceStorageModeShared];
    if (!axis->buffer) return AVERROR(ENOMEM);
    Tap *taps = [axis->buffer contents];
    for (int p = 0; p < output; p++) {
        float center = (p + .5f) * scale - .5f;
        int first = (int)ceilf(center - 3 * scale);
        float sum = 0;
        for (int t = 0; t < count; t++) {
            float distance = (first + t - center) / scale;
            Tap *tap = &taps[p * count + t];
            tap->index = av_clip(first + t, 0, input - 1);
            tap->weight = fabsf(distance) < 3 ? sinc_weight(distance) * sinc_weight(distance / 3) : 0;
            sum += tap->weight;
        }
        for (int t = 0; t < count; t++) taps[p * count + t].weight /= sum;
    }
    return 0;
}
static void release_output(void *opaque, uint8_t *data) {
    [(id<MTLBuffer>)opaque release];
}
static int config_output(AVFilterLink *outlink) {
    MetalScaleContext *s = outlink->src->priv;
    AVFilterLink *inlink = outlink->src->inputs[0];
    int bits = inlink->format == AV_PIX_FMT_YUV420P10LE ? 2 : 1;
    if ((inlink->w | inlink->h | s->w | s->h) & 1 || s->w > inlink->w || s->h > inlink->h ||
        inlink->w > 8192 || inlink->h > 8192) {
        av_log(outlink->src, AV_LOG_ERROR, "Metal scale requires even dimensions <=8192 and downscale only\n");
        return AVERROR(EINVAL);
    }
    @autoreleasepool {
        s->device = MTLCreateSystemDefaultDevice();
        s->queue = [s->device newCommandQueue];
        NSError *error = nil;
        id<MTLLibrary> library = [s->device newLibraryWithSource:@(metal_scale_shader) options:nil error:&error];
        NSString *horizontal = bits == 2 ? @"horizontal10" : @"horizontal8";
        NSString *vertical = bits == 2 ? @"vertical10" : @"vertical8";
        id<MTLFunction> h = [library newFunctionWithName:horizontal];
        id<MTLFunction> v = [library newFunctionWithName:vertical];
        s->horizontal = [s->device newComputePipelineStateWithFunction:h error:&error];
        s->vertical = [s->device newComputePipelineStateWithFunction:v error:&error];
        [h release]; [v release]; [library release];
        if (!s->device || !s->queue || !s->horizontal || !s->vertical) {
            av_log(outlink->src, AV_LOG_ERROR, "Metal GPU required; no CPU fallback: %s\n", [[error description] UTF8String]);
            return AVERROR_EXTERNAL;
        }
        s->input = [s->device newBufferWithLength:(size_t)inlink->w * inlink->h * 3 / 2 * bits options:MTLResourceStorageModeShared];
        s->scratch = [s->device newBufferWithLength:(size_t)s->w * inlink->h * sizeof(float) options:MTLResourceStorageModePrivate];
        if (!s->input || !s->scratch) return AVERROR(ENOMEM);
        for (int plane = 0; plane < 2; plane++) {
            int divisor = plane ? 2 : 1, ret;
            if ((ret = make_axis(s, &s->x[plane], inlink->w / divisor, s->w / divisor)) < 0) return ret;
            if ((ret = make_axis(s, &s->y[plane], inlink->h / divisor, s->h / divisor)) < 0) return ret;
        }
        av_log(outlink->src, AV_LOG_INFO, "Metal GPU: %s; planar %d-bit Lanczos; AVFrame output without rawvideo pipe\n", [[s->device name] UTF8String], bits == 2 ? 10 : 8);
    }
    outlink->w = s->w; outlink->h = s->h;
    // Preserve display aspect ratio for non-square pixels, like the CPU scale filter.
    outlink->sample_aspect_ratio = av_mul_q(inlink->sample_aspect_ratio,
        av_make_q(inlink->w * s->h, inlink->h * s->w));
    return 0;
}
static int filter_frame(AVFilterLink *inlink, AVFrame *in) {
    AVFilterContext *ctx = inlink->dst;
    AVFilterLink *outlink = ctx->outputs[0];
    MetalScaleContext *s = ctx->priv;
    AVFrame *out = av_frame_alloc();
    int ret = AVERROR(ENOMEM);
    if (!out) { av_frame_free(&in); return ret; }
    if ((ret = av_frame_copy_props(out, in)) < 0) goto fail;
    out->format = in->format; out->width = s->w; out->height = s->h;
    out->sample_aspect_ratio = outlink->sample_aspect_ratio;
    int bits = in->format == AV_PIX_FMT_YUV420P10LE ? 2 : 1;
    @autoreleasepool {
        int strides[3] = { FFALIGN(s->w * bits, 64), FFALIGN(s->w / 2 * bits, 64), FFALIGN(s->w / 2 * bits, 64) };
        size_t length = (size_t)strides[0] * s->h + (size_t)(strides[1] + strides[2]) * (s->h / 2) + 64;
        id<MTLBuffer> output = [s->device newBufferWithLength:length options:MTLResourceStorageModeShared];
        if (!output) { ret = AVERROR(ENOMEM); goto fail; }
        out->buf[0] = av_buffer_create([output contents], length, release_output, (void *)output, 0);
        if (!out->buf[0]) { [output release]; ret = AVERROR(ENOMEM); goto fail; }
        int in_offset = 0, out_offset = 0;
        int64_t copy_start = av_gettime_relative();
        for (int p = 0; p < 3; p++) {
            int divisor = p ? 2 : 1;
            int width = in->width / divisor, height = in->height / divisor;
            for (int y = 0; y < height; y++)
                memcpy((uint8_t *)[s->input contents] + (in_offset + y * width) * bits,
                       in->data[p] + (ptrdiff_t)y * in->linesize[p], width * bits);
            out->data[p] = (uint8_t *)[output contents] + out_offset * bits;
            out->linesize[p] = strides[p];
            in_offset += width * height;
            out_offset += strides[p] / bits * (s->h / divisor);
        }
        s->copy_seconds += (av_gettime_relative() - copy_start) / 1000000.;
        id<MTLCommandBuffer> command = [s->queue commandBuffer];
        if (!command) { ret = AVERROR_EXTERNAL; goto fail; }
        in_offset = out_offset = 0;
        for (int p = 0; p < 3; p++) {
            int divisor = p ? 2 : 1, axis = p ? 1 : 0;
            for (int pass = 0; pass < 2; pass++) {
                uint32_t dimensions[] = {in->width / divisor, in->height / divisor, s->w / divisor, s->h / divisor,
                    pass ? s->y[axis].taps : s->x[axis].taps, (uint32_t)in_offset, (uint32_t)out_offset, (uint32_t)(strides[p] / bits)};
                id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
                if (!encoder) { ret = AVERROR_EXTERNAL; goto fail; }
                [encoder setComputePipelineState:pass ? s->vertical : s->horizontal];
                [encoder setBuffer:pass ? s->scratch : s->input offset:0 atIndex:0];
                [encoder setBuffer:pass ? output : s->scratch offset:0 atIndex:1];
                [encoder setBytes:dimensions length:sizeof(dimensions) atIndex:2];
                [encoder setBuffer:pass ? s->y[axis].buffer : s->x[axis].buffer offset:0 atIndex:3];
                [encoder dispatchThreads:MTLSizeMake(s->w / divisor, (pass ? s->h : in->height) / divisor, 1)
                   threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
                [encoder endEncoding];
            }
            in_offset += in->width / divisor * (in->height / divisor);
            out_offset += strides[p] / bits * (s->h / divisor);
        }
        [command commit]; [command waitUntilCompleted];
        if ([command status] != MTLCommandBufferStatusCompleted) {
            av_log(ctx, AV_LOG_ERROR, "Metal command failed: %s\n", [[[command error] description] UTF8String]);
            ret = AVERROR_EXTERNAL; goto fail;
        }
        s->frames++;
        s->gpu_seconds += [command GPUEndTime] - [command GPUStartTime];
    }
    av_frame_free(&in);
    return ff_filter_frame(outlink, out);
fail:
    av_frame_free(&in); av_frame_free(&out);
    return ret;
}
static void uninit(AVFilterContext *ctx) {
    MetalScaleContext *s = ctx->priv;
    if (s->frames) av_log(ctx, AV_LOG_INFO, "Metal completed: frames=%lld gpu_seconds=%.6f input_copy_seconds=%.6f\n",
        (long long)s->frames, s->gpu_seconds, s->copy_seconds);
    for (int p = 0; p < 2; p++) { [s->x[p].buffer release]; [s->y[p].buffer release]; }
    [s->horizontal release]; [s->vertical release]; [s->input release]; [s->scratch release];
    [s->queue release]; [s->device release];
}
#define OFFSET(x) offsetof(MetalScaleContext, x)
#define FLAGS AV_OPT_FLAG_FILTERING_PARAM | AV_OPT_FLAG_VIDEO_PARAM
static const AVOption metal_scale_options[] = {
    { "w", "Output width", OFFSET(w), AV_OPT_TYPE_INT, {.i64 = 1920}, 2, 8192, FLAGS },
    { "h", "Output height", OFFSET(h), AV_OPT_TYPE_INT, {.i64 = 1080}, 2, 8192, FLAGS },
    { NULL }
};
AVFILTER_DEFINE_CLASS(metal_scale);
static const AVFilterPad inputs[] = {{ .name = "default", .type = AVMEDIA_TYPE_VIDEO, .filter_frame = filter_frame }};
static const AVFilterPad outputs[] = {{ .name = "default", .type = AVMEDIA_TYPE_VIDEO, .config_props = config_output }};
const FFFilter ff_vf_metal_scale = {
    .p.name = "metal_scale",
    .p.description = NULL_IF_CONFIG_SMALL("Metal GPU planar Lanczos scaling; software encoder compatible"),
    .p.priv_class = &metal_scale_class,
    .priv_size = sizeof(MetalScaleContext),
    .uninit = uninit,
    FILTER_INPUTS(inputs), FILTER_OUTPUTS(outputs),
    FILTER_PIXFMTS(AV_PIX_FMT_YUV420P, AV_PIX_FMT_YUV420P10LE),
};
