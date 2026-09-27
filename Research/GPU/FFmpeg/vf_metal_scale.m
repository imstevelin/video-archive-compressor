/* Metal planar Lanczos scaler. LGPL-2.1-or-later; research branch. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <unistd.h>
#include "libavutil/opt.h"
#include "libavutil/pixdesc.h"
#include "libavutil/time.h"
#include "avfilter.h"
#include "filters.h"
#include "formats.h"
#include "video.h"
#include "metal_scale_shader.h"

typedef struct Tap { uint32_t index; float weight; } Tap;
typedef struct Axis { id<MTLBuffer> buffer; int taps; } Axis;
typedef struct MetalScaleContext {
    const AVClass *class;
    int w, h, chroma_vshift, output_vshift, output_chroma, depth, head, pending, status, zero_copy;
    size_t input_length;
    int64_t wrapped_planes, copied_planes, mps_planes, tiled_planes;
    int backend;
    MPSImageLanczosScale *mps[2];
    int64_t status_pts;
    AVFrame *ready[3], *source[3];
    id<MTLBuffer> wrapped[3][3];
    id<MTLCommandBuffer> commands[3];
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLComputePipelineState> horizontal, vertical, horizontal_cached, vertical_cached, clamp10;
    id<MTLBuffer> input[3], scratch;
    Axis x[2], y[2];
    int64_t frames;
    double gpu_seconds, copy_seconds, prepare_seconds, wait_seconds, submit_seconds;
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
// Separate negotiated lists allow 4:2:2 -> 4:2:0 without an inserted CPU scale.
static int query_formats(AVFilterContext *ctx) {
    const enum AVPixelFormat inputs[] = { AV_PIX_FMT_YUV420P, AV_PIX_FMT_YUVJ420P,
        AV_PIX_FMT_YUV420P10LE, AV_PIX_FMT_YUV422P10LE, AV_PIX_FMT_NONE };
    const enum AVPixelFormat output8[] = { AV_PIX_FMT_YUV420P, AV_PIX_FMT_NONE };
    const enum AVPixelFormat output10[] = { AV_PIX_FMT_YUV420P10LE, AV_PIX_FMT_NONE };
    const enum AVPixelFormat output422[] = { AV_PIX_FMT_YUV422P10LE, AV_PIX_FMT_NONE };
    MetalScaleContext *s = ctx->priv;
    if (s->output_chroma != 0 && s->output_chroma != 420 && s->output_chroma != 422) return AVERROR(EINVAL);
    int ret;
    if (!ctx->inputs[0]->outcfg.formats &&
        (ret = ff_formats_ref(ff_make_pixel_format_list(inputs), &ctx->inputs[0]->outcfg.formats)) < 0) return ret;
    AVFilterFormats *upstream = ctx->inputs[0]->incfg.formats;
    if (!upstream || !upstream->nb_formats) return AVERROR(EAGAIN);
    int depth = av_pix_fmt_desc_get(upstream->formats[0])->comp[0].depth;
    int input_vshift = av_pix_fmt_desc_get(upstream->formats[0])->log2_chroma_h;
    for (int i = 1; i < upstream->nb_formats; i++) {
        const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(upstream->formats[i]);
        if (desc->comp[0].depth != depth || (!s->output_chroma && desc->log2_chroma_h != input_vshift)) return AVERROR(EAGAIN);
    }
    int wants422 = s->output_chroma == 422 || (!s->output_chroma && !input_vshift);
    if (wants422 && depth != 10) return AVERROR(EINVAL);
    if (ctx->outputs[0]->incfg.formats) return 0;
    return ff_formats_ref(ff_make_pixel_format_list(depth == 10 ? (wants422 ? output422 : output10) : output8), &ctx->outputs[0]->incfg.formats);
}
static int config_output(AVFilterLink *outlink) {
    MetalScaleContext *s = outlink->src->priv;
    AVFilterLink *inlink = outlink->src->inputs[0];
    int bits = av_pix_fmt_desc_get(inlink->format)->comp[0].depth == 10 ? 2 : 1;
    s->chroma_vshift = av_pix_fmt_desc_get(inlink->format)->log2_chroma_h;
    s->output_vshift = av_pix_fmt_desc_get(outlink->format)->log2_chroma_h;
    if (s->output_vshift < s->chroma_vshift) return AVERROR(EINVAL);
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
        [h release]; [v release];
        h = [library newFunctionWithName:bits == 2 ? @"horizontal10Cached" : @"horizontal8Cached"];
        v = [library newFunctionWithName:bits == 2 ? @"vertical10Cached" : @"vertical8Cached"];
        s->horizontal_cached = [s->device newComputePipelineStateWithFunction:h error:&error];
        s->vertical_cached = [s->device newComputePipelineStateWithFunction:v error:&error];
        [h release]; [v release];
        h = [library newFunctionWithName:@"clamp10"];
        s->clamp10 = [s->device newComputePipelineStateWithFunction:h error:&error];
        [h release]; [library release];
        if (s->backend) {
            if (!MPSSupportsMTLDevice(s->device)) return AVERROR_EXTERNAL;
            for (int p = 0; p < 2; p++) {
                s->mps[p] = [[MPSImageLanczosScale alloc] initWithDevice:s->device];
                if (!s->mps[p]) return AVERROR(ENOMEM);
                s->mps[p].edgeMode = MPSImageEdgeModeClamp;
            }
        }
        if (!s->device || !s->queue || !s->horizontal || !s->vertical || !s->horizontal_cached || !s->vertical_cached || (s->backend && !s->clamp10)) {
            av_log(outlink->src, AV_LOG_ERROR, "Metal GPU required; no CPU fallback: %s\n", [[error description] UTF8String]);
            return AVERROR_EXTERNAL;
        }
        s->input_length = ((size_t)inlink->w * inlink->h + (size_t)inlink->w * (inlink->h >> s->chroma_vshift)) * bits;
        s->scratch = [s->device newBufferWithLength:(size_t)s->w * inlink->h * sizeof(float) options:MTLResourceStorageModePrivate];
        if (!s->scratch) return AVERROR(ENOMEM);
        for (int plane = 0; plane < 2; plane++) {
            int divisor = plane ? 2 : 1, ret;
            if ((ret = make_axis(s, &s->x[plane], inlink->w / divisor, s->w / divisor)) < 0) return ret;
            if ((ret = make_axis(s, &s->y[plane], inlink->h >> (plane ? s->chroma_vshift : 0), s->h >> (plane ? s->output_vshift : 0))) < 0) return ret;
        }
        av_log(outlink->src, AV_LOG_INFO, "Metal GPU: %s; planar %d-bit Lanczos; AVFrame output without rawvideo pipe\n", [[s->device name] UTF8String], bits == 2 ? 10 : 8);
    }
    outlink->w = s->w; outlink->h = s->h;
    // Preserve display aspect ratio for non-square pixels, like the CPU scale filter.
    outlink->sample_aspect_ratio = av_mul_q(inlink->sample_aspect_ratio,
        av_make_q(inlink->w * s->h, inlink->h * s->w));
    return 0;
}
// Wrap only an AVBuffer-owned, positive-stride plane on unified-memory GPUs.
// The AVFrame stays retained until GPU completion; Metal never frees its pages.
static id<MTLBuffer> wrap_plane(MetalScaleContext *s, AVFrame *in, int p, int width, int height, int bits) {
    if (!s->zero_copy || ![s->device hasUnifiedMemory] || in->linesize[p] <= 0 || in->linesize[p] % bits) return nil;
    AVBufferRef *owner = av_frame_get_plane_buffer(in, p);
    uintptr_t begin = (uintptr_t)in->data[p];
    size_t extent = (size_t)(height - 1) * in->linesize[p] + width * bits;
    if (!owner || begin < (uintptr_t)owner->data || extent > owner->size ||
        begin - (uintptr_t)owner->data > owner->size - extent) return nil;
    long page_size = sysconf(_SC_PAGESIZE);
    if (page_size <= 0) return nil;
    size_t page = (size_t)page_size;
    uintptr_t aligned = begin / page * page;
    size_t length = ((begin - aligned + extent + page - 1) / page) * page;
    if (length > [s->device maxBufferLength]) return nil;
    return [s->device newBufferWithBytesNoCopy:(void *)aligned length:length
        options:MTLResourceStorageModeShared deallocator:nil];
}
static int submit_frame(AVFilterLink *inlink, AVFrame *in) {
    AVFilterContext *ctx = inlink->dst;
    AVFilterLink *outlink = ctx->outputs[0];
    MetalScaleContext *s = ctx->priv;
    int slot = (s->head + s->pending) % s->depth;
    AVFrame *out = av_frame_alloc();
    int ret = AVERROR(ENOMEM);
    if (!out) { av_frame_free(&in); return ret; }
    if ((ret = av_frame_copy_props(out, in)) < 0) goto fail;
    out->format = outlink->format; out->width = s->w; out->height = s->h;
    out->sample_aspect_ratio = outlink->sample_aspect_ratio;
    int bits = av_pix_fmt_desc_get(in->format)->comp[0].depth == 10 ? 2 : 1;
    @autoreleasepool {
        int strides[3] = { FFALIGN(s->w * bits, 64), FFALIGN(s->w / 2 * bits, 64), FFALIGN(s->w / 2 * bits, 64) };
        size_t length = (size_t)strides[0] * s->h + (size_t)(strides[1] + strides[2]) * (s->h >> s->output_vshift) + 64;
        id<MTLBuffer> output = [s->device newBufferWithLength:length options:MTLResourceStorageModeShared];
        if (!output) { ret = AVERROR(ENOMEM); goto fail; }
        out->buf[0] = av_buffer_create([output contents], length, release_output, (void *)output, 0);
        if (!out->buf[0]) { [output release]; ret = AVERROR(ENOMEM); goto fail; }
        int in_offset = 0, out_offset = 0;
        uint32_t offsets[3], source_strides[3];
        id<MTLBuffer> planes[3];
        int64_t copy_start = av_gettime_relative();
        for (int p = 0; p < 3; p++) {
            int divisor = p ? 2 : 1;
            int width = in->width / divisor, height = in->height >> (p ? s->chroma_vshift : 0);
            s->wrapped[slot][p] = wrap_plane(s, in, p, width, height, bits);
            if (s->wrapped[slot][p]) {
                planes[p] = s->wrapped[slot][p];
                offsets[p] = ((uintptr_t)in->data[p] - (uintptr_t)[planes[p] contents]) / bits;
                source_strides[p] = in->linesize[p] / bits;
                s->wrapped_planes++;
            } else {
                if (!s->input[slot]) s->input[slot] = [s->device newBufferWithLength:s->input_length options:MTLResourceStorageModeShared];
                if (!s->input[slot]) { ret = AVERROR(ENOMEM); goto fail; }
                planes[p] = s->input[slot]; offsets[p] = in_offset; source_strides[p] = width;
                int64_t memcpy_start = av_gettime_relative();
                for (int y = 0; y < height; y++)
                    memcpy((uint8_t *)[planes[p] contents] + (in_offset + y * width) * bits,
                           in->data[p] + (ptrdiff_t)y * in->linesize[p], width * bits);
                s->copy_seconds += (av_gettime_relative() - memcpy_start) / 1000000.;
                s->copied_planes++;
            }
            out->data[p] = (uint8_t *)[output contents] + out_offset * bits;
            out->linesize[p] = strides[p];
            in_offset += width * height;
            out_offset += strides[p] / bits * (s->h >> (p ? s->output_vshift : 0));
        }
        s->prepare_seconds += (av_gettime_relative() - copy_start) / 1000000.;
        id<MTLCommandBuffer> command = [s->queue commandBuffer];
        if (!command) { ret = AVERROR_EXTERNAL; goto fail; }
        int64_t submit_start = av_gettime_relative();
        in_offset = out_offset = 0;
        for (int p = 0; p < 3; p++) {
            int divisor = p ? 2 : 1, axis = p ? 1 : 0;
            int input_height = in->height >> (p ? s->chroma_vshift : 0);
            int output_height = s->h >> (p ? s->output_vshift : 0);
            if (s->backend) {
                MTLPixelFormat format = bits == 2 ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
                NSUInteger alignment = [s->device minimumLinearTextureAlignmentForPixelFormat:format];
                NSUInteger offset = offsets[p] * bits, pitch = source_strides[p] * bits;
                if (offset % alignment || pitch % alignment || strides[p] % alignment) {
                    av_log(ctx, AV_LOG_ERROR, "MPS plane layout requires aligned texture views\n");
                    ret = AVERROR(EINVAL); goto fail;
                }
                MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                    width:in->width / divisor height:input_height mipmapped:NO];
                descriptor.storageMode = MTLStorageModeShared;
                descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                id<MTLTexture> source_texture = [planes[p] newTextureWithDescriptor:descriptor offset:offset bytesPerRow:pitch];
                descriptor.width = s->w / divisor; descriptor.height = output_height;
                id<MTLTexture> target_texture = [output newTextureWithDescriptor:descriptor offset:out_offset * bits bytesPerRow:strides[p]];
                if (!source_texture || !target_texture) {
                    [source_texture release]; [target_texture release]; ret = AVERROR_EXTERNAL; goto fail;
                }
                [s->mps[axis] encodeToCommandBuffer:command sourceTexture:source_texture destinationTexture:target_texture];
                [source_texture release]; [target_texture release];
                s->mps_planes++;
            } else {
                s->tiled_planes++;
            for (int pass = 0; pass < 2; pass++) {
                uint32_t dimensions[] = {in->width / divisor, input_height, s->w / divisor, output_height,
                    pass ? s->y[axis].taps : s->x[axis].taps, offsets[p], (uint32_t)out_offset, (uint32_t)(strides[p] / bits),
                    (uint32_t)ceilf(((pass ? 7 : 15) + 6.f) * (pass ? (float)input_height / output_height : (float)in->width / s->w)) + 3, source_strides[p]};
                size_t cache_bytes = FFALIGN((size_t)dimensions[8] * (pass ? 16 : 8) * sizeof(float), 16);
                int cached = cache_bytes <= [s->device maxThreadgroupMemoryLength];
                id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
                if (!encoder) { ret = AVERROR_EXTERNAL; goto fail; }
                [encoder setComputePipelineState:cached ? (pass ? s->vertical_cached : s->horizontal_cached) : (pass ? s->vertical : s->horizontal)];
                if (cached) [encoder setThreadgroupMemoryLength:cache_bytes atIndex:0];
                [encoder setBuffer:pass ? s->scratch : planes[p] offset:0 atIndex:0];
                [encoder setBuffer:pass ? output : s->scratch offset:0 atIndex:1];
                [encoder setBytes:dimensions length:sizeof(dimensions) atIndex:2];
                [encoder setBuffer:pass ? s->y[axis].buffer : s->x[axis].buffer offset:0 atIndex:3];
                [encoder dispatchThreadgroups:MTLSizeMake((s->w / divisor + 15) / 16, ((pass ? output_height : input_height) + 7) / 8, 1)
                   threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
                [encoder endEncoding];
            }
            }
            in_offset += in->width / divisor * input_height;
            out_offset += strides[p] / bits * (s->h >> (p ? s->output_vshift : 0));
        }
        if (s->backend && bits == 2) {
            id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
            uint32_t count = length / 2;
            [encoder setComputePipelineState:s->clamp10];
            [encoder setBuffer:output offset:0 atIndex:0];
            [encoder setBytes:&count length:sizeof(count) atIndex:1];
            [encoder dispatchThreads:MTLSizeMake(count, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [encoder endEncoding];
        }
        [command commit];
        s->submit_seconds += (av_gettime_relative() - submit_start) / 1000000.;
        s->commands[slot] = [command retain];
        s->ready[slot] = out;
        s->source[slot] = in;
        in = NULL;
        s->pending++;
    }
    av_frame_free(&in);
    return 0;

fail:
    for (int p = 0; p < 3; p++) { [s->wrapped[slot][p] release]; s->wrapped[slot][p] = nil; }
    av_frame_free(&in); av_frame_free(&out);
    return ret;
}
static int finish_oldest(AVFilterContext *ctx, int deliver) {
    MetalScaleContext *s = ctx->priv;
    int slot = s->head;
    id<MTLCommandBuffer> command = s->commands[slot];
    int64_t wait_start = av_gettime_relative();
    [command waitUntilCompleted];
    s->wait_seconds += (av_gettime_relative() - wait_start) / 1000000.;
    int ret = 0;
    if ([command status] != MTLCommandBufferStatusCompleted) {
        av_log(ctx, AV_LOG_ERROR, "Metal command failed: %s\n", [[[command error] description] UTF8String]);
        ret = AVERROR_EXTERNAL;
    } else {
        s->frames++;
        s->gpu_seconds += [command GPUEndTime] - [command GPUStartTime];
    }
    [command release]; s->commands[slot] = nil;
    for (int p = 0; p < 3; p++) { [s->wrapped[slot][p] release]; s->wrapped[slot][p] = nil; }
    av_frame_free(&s->source[slot]);
    AVFrame *out = s->ready[slot]; s->ready[slot] = NULL;
    s->head = (slot + 1) % s->depth; s->pending--;
    if (ret < 0 || !deliver) { av_frame_free(&out); return ret; }
    return ff_filter_frame(ctx->outputs[0], out);
}
static int activate(AVFilterContext *ctx) {
    MetalScaleContext *s = ctx->priv;
    AVFilterLink *inlink = ctx->inputs[0], *outlink = ctx->outputs[0];
    int ret;
    FF_FILTER_FORWARD_STATUS_BACK(outlink, inlink);
    while (!s->status && s->pending < s->depth && ff_inlink_check_available_frame(inlink)) {
        AVFrame *in = NULL;
        if ((ret = ff_inlink_consume_frame(inlink, &in)) < 0) return ret;
        if (!ret) break;
        if ((ret = submit_frame(inlink, in)) < 0) return ret;
    }
    if (!s->status && s->pending < s->depth) {
        ret = ff_inlink_acknowledge_status(inlink, &s->status, &s->status_pts);
        if (!ret) { FF_FILTER_FORWARD_WANTED(outlink, inlink); return 0; }
    }
    if (s->pending) {
        ret = finish_oldest(ctx, 1);
        if (ff_inoutlink_check_flow(inlink, outlink)) ff_filter_set_ready(ctx, 100);
        return ret;
    }
    if (s->status) { ff_outlink_set_status(outlink, s->status, s->status_pts); return 0; }
    return FFERROR_NOT_READY;
}
static void uninit(AVFilterContext *ctx) {
    MetalScaleContext *s = ctx->priv;
    while (s->pending) finish_oldest(ctx, 0);
    if (s->frames) av_log(ctx, AV_LOG_INFO, "Metal completed: frames=%lld gpu_seconds=%.6f input_copy_seconds=%.6f\n",
        (long long)s->frames, s->gpu_seconds, s->copy_seconds);
    if (s->frames) av_log(ctx, AV_LOG_INFO, "Metal profile: submit_seconds=%.6f wait_seconds=%.6f cached_tiles=16x8 queue_depth=%d\n", s->submit_seconds, s->wait_seconds, s->depth);
    if (s->frames) av_log(ctx, AV_LOG_INFO, "Metal memory: wrapped_planes=%lld copied_planes=%lld prepare_seconds=%.6f\n", (long long)s->wrapped_planes, (long long)s->copied_planes, s->prepare_seconds);
    if (s->frames) av_log(ctx, AV_LOG_INFO, "Metal backend: mps_planes=%lld tiled_planes=%lld\n", (long long)s->mps_planes, (long long)s->tiled_planes);
    for (int p = 0; p < 2; p++) { [s->mps[p] release]; [s->x[p].buffer release]; [s->y[p].buffer release]; }
    [s->horizontal release]; [s->vertical release]; [s->horizontal_cached release]; [s->vertical_cached release]; [s->clamp10 release]; for (int slot = 0; slot < 3; slot++) [s->input[slot] release]; [s->scratch release];
    [s->queue release]; [s->device release];
}
#define OFFSET(x) offsetof(MetalScaleContext, x)
#define FLAGS AV_OPT_FLAG_FILTERING_PARAM | AV_OPT_FLAG_VIDEO_PARAM
static const AVOption metal_scale_options[] = {
    { "w", "Output width", OFFSET(w), AV_OPT_TYPE_INT, {.i64 = 1920}, 2, 8192, FLAGS },
    { "h", "Output height", OFFSET(h), AV_OPT_TYPE_INT, {.i64 = 1080}, 2, 8192, FLAGS },
    { "backend", "GPU kernel: 0 cached Lanczos, 1 MPS Lanczos", OFFSET(backend), AV_OPT_TYPE_INT, {.i64 = 0}, 0, 1, FLAGS },
    { "out_chroma", "Output subsampling: 0 preserve, 420, or 422 (10-bit)", OFFSET(output_chroma), AV_OPT_TYPE_INT, {.i64 = 0}, 0, 422, FLAGS },
    { "zero_copy", "Read AVBuffer-owned planes without input copy when supported", OFFSET(zero_copy), AV_OPT_TYPE_BOOL, {.i64 = 1}, 0, 1, FLAGS },
    { "queue", "Bounded in-flight GPU frames", OFFSET(depth), AV_OPT_TYPE_INT, {.i64 = 3}, 1, 3, FLAGS },
    { NULL }
};
AVFILTER_DEFINE_CLASS(metal_scale);
static const AVFilterPad inputs[] = {{ .name = "default", .type = AVMEDIA_TYPE_VIDEO }};
static const AVFilterPad outputs[] = {{ .name = "default", .type = AVMEDIA_TYPE_VIDEO, .config_props = config_output }};
const FFFilter ff_vf_metal_scale = {
    .p.name = "metal_scale",
    .p.description = NULL_IF_CONFIG_SMALL("Metal GPU planar Lanczos scaling; software encoder compatible"),
    .p.priv_class = &metal_scale_class,
    .priv_size = sizeof(MetalScaleContext),
    .uninit = uninit,
    .activate = activate,
    FILTER_INPUTS(inputs), FILTER_OUTPUTS(outputs),
    FILTER_QUERY_FUNC(query_formats),
};
