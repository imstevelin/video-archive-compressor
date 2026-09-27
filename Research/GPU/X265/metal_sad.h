// GPL-2.0-or-later. Experimental GPU arithmetic for x265, no media engine.
#pragma once
#include <stdint.h>
#include <stddef.h>
extern "C" const uint32_t *vac_metal_sad(const void *source, intptr_t sourceStride,
    const void *reference, intptr_t referenceStride, int width, int height,
    int minX, int minY, int maxX, int maxY, int bitDepth);
