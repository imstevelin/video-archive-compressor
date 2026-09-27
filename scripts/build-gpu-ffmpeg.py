#!/usr/bin/env python3
"""Build the pinned FFmpeg research helper with in-process Metal scaling."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--metal-encoder',action='store_true',help='Separate helper linked to experimental 8/10-bit Metal x265')
args=parser.parse_args()
VERSION = '8.1.1'
SHA256 = 'b6863adde98898f42602017462871b5f6333e65aec803fdd7a6308639c52edf3'
work = ROOT / ('.build/gpu-encoder-ffmpeg' if args.metal_encoder else '.build/gpu-ffmpeg')
source = work / f'ffmpeg-{VERSION}'
archive = work / 'source.tar.xz'
work.mkdir(parents=True, exist_ok=True)
if not archive.exists() and args.metal_encoder and (ROOT/'.build/gpu-ffmpeg/source.tar.xz').exists():
    shutil.copy2(ROOT/'.build/gpu-ffmpeg/source.tar.xz',archive)
if not archive.exists():
    urllib.request.urlretrieve(f'https://ffmpeg.org/releases/ffmpeg-{VERSION}.tar.xz', archive)
if hashlib.sha256(archive.read_bytes()).hexdigest() != SHA256:
    raise SystemExit('FFmpeg source checksum mismatch')
if not source.exists():
    with tarfile.open(archive) as tar:
        tar.extractall(work, filter='data')
filter_source = ROOT / 'Research/GPU/FFmpeg'
shutil.copy2(filter_source / 'vf_metal_scale.m', source / 'libavfilter/vf_metal_scale.m')
shader = (filter_source / 'metal_scale.metal').read_text()
(source / 'libavfilter/metal_scale_shader.h').write_text('static const char *metal_scale_shader =\n' + '\n'.join(json.dumps(line+'\n') for line in shader.splitlines()) + ';\n')
# Reuse the pinned BWDIF scheduler and options, replacing its frame pixel work.
# Read the pristine tar member so repeated builds never accumulate patches.
with tarfile.open(archive) as tar:
    bwdif=tar.extractfile(f'ffmpeg-{VERSION}/libavfilter/vf_bwdif.c').read().decode()
bwdif=bwdif.replace('#include "bwdifdsp.h"','#include "bwdifdsp.h"\n#include "metal_bwdif.h"')
bwdif=bwdif.replace('    BWDIFDSPContext dsp;','    BWDIFDSPContext dsp;\n    void *metal;')
anchor='    int i;\n\n    for (i = 0; i < yadif->csp->nb_components; i++) {'
assert bwdif.count(anchor)==1
bwdif=bwdif.replace(anchor,'''    int i;
    int ret=vac_metal_bwdif(&bwdif->metal,yadif->prev,yadif->cur,yadif->next,dstpic,
        yadif->csp,parity,tff,yadif->current_field==YADIF_FIELD_END);
    if(ret==0) {
        if(yadif->current_field==YADIF_FIELD_END)yadif->current_field=YADIF_FIELD_NORMAL;
        return;
    }
    av_log(ctx,AV_LOG_WARNING,"Metal bwdif unavailable (%d); using CPU pixel processing\\n",ret);

    for (i = 0; i < yadif->csp->nb_components; i++) {''')
bwdif=bwdif.replace('AVFILTER_DEFINE_CLASS(bwdif);','''static void metal_uninit(AVFilterContext *ctx) {
    BWDIFContext *s=ctx->priv;vac_metal_bwdif_free(&s->metal);ff_yadif_uninit(ctx);
}
AVFILTER_DEFINE_CLASS(bwdif);''').replace('.uninit        = ff_yadif_uninit,','.uninit        = metal_uninit,')
bwdif=bwdif.replace('ff_vf_bwdif =','ff_vf_metal_bwdif =').replace('.p.name        = "bwdif",','.p.name        = "metal_bwdif",')
(source/'libavfilter/vf_metal_bwdif.c').write_text(bwdif)
for name in ['metal_bwdif.h','metal_bwdif.m']:
    shutil.copy2(filter_source/name,source/'libavfilter'/name)
shader=(filter_source/'metal_bwdif.metal').read_text()
(source/'libavfilter/metal_bwdif_shader.h').write_text('static const char *metal_bwdif_shader =\n'+'\n'.join(json.dumps(line+'\n') for line in shader.splitlines())+';\n')
shutil.copy2(filter_source/'vf_metal_effects.m',source/'libavfilter/vf_metal_effects.m')
shader=(filter_source/'metal_effects.metal').read_text()
(source/'libavfilter/metal_effects_shader.h').write_text('static const char *metal_effects_shader =\n'+'\n'.join(json.dumps(line+'\n') for line in shader.splitlines())+';\n')
for filename, anchor, addition in [
    ('libavfilter/allfilters.c', 'extern const FFFilter ff_vf_null;', 'extern const FFFilter ff_vf_metal_scale;'),
    ('libavfilter/Makefile', 'OBJS-$(CONFIG_NULL_FILTER)', 'OBJS-$(CONFIG_METAL_SCALE_FILTER) += vf_metal_scale.o\n'),
    ('configure', 'coreimage_filter_deps=', 'metal_scale_filter_deps="pthreads"\nmetal_scale_filter_extralibs="-framework Metal -framework Foundation"\n'),
    ('libavfilter/allfilters.c', 'extern const FFFilter ff_vf_null;', 'extern const FFFilter ff_vf_metal_bwdif;'),
    ('libavfilter/Makefile', 'OBJS-$(CONFIG_NULL_FILTER)', 'OBJS-$(CONFIG_METAL_BWDIF_FILTER) += vf_metal_bwdif.o metal_bwdif.o bwdifdsp.o yadif_common.o\n'),
    ('configure', 'coreimage_filter_deps=', 'metal_bwdif_filter_deps="pthreads"\nmetal_bwdif_filter_extralibs="-framework Metal -framework Foundation"\n'),
    ('libavfilter/allfilters.c', 'extern const FFFilter ff_vf_null;', 'extern const FFFilter ff_vf_metal_effects;'),
    ('libavfilter/Makefile', 'OBJS-$(CONFIG_NULL_FILTER)', 'OBJS-$(CONFIG_METAL_EFFECTS_FILTER) += vf_metal_effects.o\n'),
    ('configure', 'coreimage_filter_deps=', 'metal_effects_filter_deps="pthreads"\nmetal_effects_filter_extralibs="-framework Metal -framework Foundation"\n'),
]:
    file = source / filename
    text = file.read_text().replace('metal_scale_filter_deps="metal"', 'metal_scale_filter_deps="pthreads"')
    file.write_text(text)
    if addition.strip() not in text:
        pos = text.index(anchor)
        text = text[:pos] + addition + '\n' + text[pos:]
        file.write_text(text)
env = os.environ.copy()
env['PATH'] = '/opt/homebrew/bin:/usr/local/bin:' + env.get('PATH', '')
config = ['--disable-autodetect', '--disable-metal', '--enable-filter=metal_bwdif,metal_effects', '--disable-hwaccels', '--disable-videotoolbox',
          '--disable-audiotoolbox', '--disable-doc', '--disable-debug', '--disable-ffplay',
          '--enable-gpl', '--enable-libx265', '--enable-libx264', '--enable-libopus', '--enable-libsvtav1',
          '--enable-pthreads', '--extra-cflags=-mmacosx-version-min=14.0',
          '--extra-ldflags=-mmacosx-version-min=14.0 -framework MetalPerformanceShaders']
if args.metal_encoder:
    pkg=ROOT/'.build/x265-metal/pkgconfig'
    if not (pkg/'x265.pc').exists():raise SystemExit('Build scripts/build-metal-x265.py --multilib first')
    # FFmpeg configure does not unescape pkgconf's non-ASCII path quoting.
    # A private package file uses paths relative to the build's working directory.
    relative_pkg=work/'pkgconfig';relative_pkg.mkdir(exist_ok=True)
    (relative_pkg/'x265.pc').write_text('libdir=../../x265-metal/multilib\nincludedir=../../x265-metal/include\nName: x265\nDescription: experimental Metal x265\nVersion: 4.2\nLibs: -L${libdir} -lx265\nCflags: -I${includedir}\n')
    env['PKG_CONFIG_PATH']=str(relative_pkg)+':'+env.get('PKG_CONFIG_PATH','')
    config[-1]+=' -Wl,-rpath,'+str(ROOT/'.build/x265-metal/multilib')
# Reconfigure only when flags/registration change. make tracks filter/header dependencies.
stamp = work / 'configure-flags.json'
if not (source / 'ffbuild/config.mak').exists() or not stamp.exists() or json.loads(stamp.read_text()) != config:
    subprocess.run(['./configure'] + config, cwd=source, env=env, check=True)
    stamp.write_text(json.dumps(config))
subprocess.run(['make', '-j2', 'ffmpeg', 'ffprobe'], cwd=source, env=env, check=True)
out = work / 'bin'
out.mkdir(exist_ok=True)
for built, name in [('ffmpeg', 'ffmpeg-metal'), ('ffprobe', 'ffprobe')]:
    staging = out / (name + '.new')
    shutil.copy2(source / built, staging)
    os.replace(staging, out / name)
print(out)
