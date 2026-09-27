/* LGPL-2.1-or-later. GPU pixel work for pinned FFmpeg framerate scheduling. */
#pragma once
#include "libavutil/frame.h"
int vac_metal_framerate_sad(void **state,const AVFrame *a,const AVFrame *b,int depth,uint64_t *sad);
int vac_metal_framerate_blend(void **state,const AVFrame *a,const AVFrame *b,AVFrame *out,int depth,int factor1,int factor2);
void vac_metal_framerate_free(void **state);
