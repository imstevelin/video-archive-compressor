// GPL-2.0-or-later. Experimental GPU arithmetic for x265, no media engine.
#pragma once
#include <stdint.h>
#include <stddef.h>
extern "C" const uint32_t *vac_metal_sad(const void *source, intptr_t sourceStride,
    const void *reference, intptr_t referenceStride, int width, int height,
    int minX, int minY, int maxX, int maxY, int bitDepth);
// Frame-wide AQ statistics, packed sum | (sum-of-squares << 32) as x265 var.
extern "C" bool vac_metal_aq_begin(const void *const planes[3], const intptr_t strides[3],
    int width,int height,int chroma,int bitDepth,int qgSize);
extern "C" const uint64_t *vac_metal_aq_get(const void *plane0,int x,int y,int qgSize);
extern "C" void vac_metal_aq_end();
// 35 intra prediction SATD costs per lowres 8x8 CU; returned buffer is per-worker.
extern "C" const uint32_t *vac_metal_intra(const void *pixels,intptr_t stride,
    int blocksX,int blocksY,int bitDepth);
// Exact x265 coarse-to-fine angular selection. Two uints per block: cost, mode.
extern "C" const uint32_t *vac_metal_intra_select(const void *pixels,intptr_t stride,
    int blocksX,int blocksY,int bitDepth);
// Four exact x265 downsampled half-pel planes. Dimensions are destination pixels.
extern "C" bool vac_metal_lowres(const void *source,intptr_t sourceStride,
    void *const planes[4],intptr_t destinationStride,int width,int height,int bitDepth,int marginX=0,int marginY=0);
// Preserve supplied candidate order; 1/3/4 arbitrary reference tiles.
extern "C" bool vac_metal_candidates(const void *source,intptr_t sourceStride,
    const void *const references[],intptr_t referenceStride,int width,int height,
    int count,int bitDepth,int mainEncoding,int32_t *costs);
// Valid only while source and reference pixels remain immutable. No nesting.
extern "C" void vac_metal_candidate_scope_begin(const void *source,intptr_t stride,int width,int height,int depth);
extern "C" void vac_metal_candidate_scope_end();
extern "C" void vac_metal_candidate_reference(const void *reference,intptr_t stride,int minX,int minY,int maxX,int maxY);
// Exact luma interpolation + SAD/SATD. prediction is tight-packed, worker-owned.
extern "C" bool vac_metal_subpel(const void *source,intptr_t sourceStride,const void *reference,intptr_t referenceStride,
    int width,int height,int depth,int xFrac,int yFrac,uint32_t costs[2],const void **prediction);
extern "C" bool vac_metal_chroma(const void *source,intptr_t sourceStride,const void *reference,intptr_t referenceStride,
    int width,int height,int depth,int xFrac,int yFrac,uint32_t costs[2],const void **prediction);
// Two chroma planes share one command, costs are SAD/SATD for Cb then Cr.
// With SUBPEL_CACHE, immutable pair pixels/costs are reused only in the current
// motion scope; source/reference identity, strides, dimensions and phase match.
extern "C" bool vac_metal_chroma_pair(const void *const sources[2],intptr_t sourceStride,const void *const references[2],intptr_t referenceStride,
    int width,int height,int depth,int xFrac,int yFrac,uint32_t costs[4],const void *predictions[2]);

// Lookahead 8x8 prediction: rounded mean of two half-pel blocks (same block
// for even coordinates), fused with SAD/SATD. No interpolation on the CPU.
extern "C" bool vac_metal_lowres_cost(const void *source,intptr_t sourceStride,
    const void *a,const void *b,intptr_t referenceStride,int depth,uint32_t costs[2],const void **prediction);

// 1..9 lookahead candidates in supplied order. Tight-packed predictions are
// candidate-major (64 pixels each); costs are SAD/SATD pairs per candidate.
extern "C" bool vac_metal_lowres_cost_batch(const void *source,intptr_t sourceStride,
    const void *const a[],const void *const b[],intptr_t referenceStride,int depth,int count,uint32_t *costs,const void **predictions);

struct VacMetalPlane {
    const void *source,*reference;intptr_t sourceStride,referenceStride;
    int width,height,xFrac,yFrac,taps;
};
// One requested luma phase and Cb/Cr phases; one command, six costs.
extern "C" bool vac_metal_subpel_fused(const VacMetalPlane planes[3],int depth,uint32_t costs[6],const void *predictions[3]);

// Candidate total = GPU distortion + supplied MV cost. Strict original order.
// center=true initializes from candidate0; otherwise baseline wins equal ties.
// selection[0] is best total, selection[1] candidate index (-1 for baseline).
extern "C" bool vac_metal_lowres_select(const void *source,intptr_t sourceStride,
    const void *const a[],const void *const b[],intptr_t referenceStride,int depth,int count,
    const int32_t *mvCosts,int metric,int baseline,bool center,uint32_t *costs,const void **predictions,int32_t selection[2]);

struct VacMetalMvLookup {
    const uint16_t *xCosts,*yCosts;const int32_t *xy;
    int xOrigin,yOrigin,xCount,yCount;
};
// Original uint16 MVCost narrowing is performed on GPU after both axis reads.
extern "C" bool vac_metal_lowres_lookup(const void *source,intptr_t sourceStride,
    const void *const a[],const void *const b[],intptr_t referenceStride,int depth,int count,
    const VacMetalMvLookup *table,int metric,int baseline,bool center,uint32_t *costs,const void **predictions,int32_t selection[2]);
