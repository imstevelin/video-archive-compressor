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
