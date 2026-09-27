/* LGPL-2.1-or-later. Opaque per-filter Metal state. */
#pragma once
#include "libavutil/frame.h"
#include "libavutil/pixdesc.h"
int vac_metal_bwdif(void **state,const AVFrame *prev,const AVFrame *cur,
    const AVFrame *next,AVFrame *dst,const AVPixFmtDescriptor *desc,int parity,int tff,int end);
void vac_metal_bwdif_free(void **state);
