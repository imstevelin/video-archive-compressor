#!/usr/bin/env python3
"""Pinned experimental x265 with GPU integer-motion SAD, not hardware encoding."""
import argparse,json,shutil,subprocess
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--multilib',action='store_true',help='Build shared 8/10-bit library for FFmpeg integration')
args=parser.parse_args()
REV='e444744c03978c1fb4e037168967020cf2648427'
work=ROOT/'.build/x265-metal';src=work/'source';assets=ROOT/'Research/GPU/X265'
if not src.exists():
 subprocess.run(['git','clone','--depth','1','--branch','4.2','https://bitbucket.org/multicoreware/x265_git.git',str(src)],check=True)
if subprocess.check_output(['git','rev-parse','HEAD'],cwd=src,text=True).strip()!=REV:raise SystemExit('Unexpected x265 revision')
def save(path,text):
 if not path.exists() or path.read_text()!=text:path.write_text(text)
def original(name):return subprocess.check_output(['git','show',f'HEAD:source/{name}'],cwd=src,text=True)
s=original('encoder/motion.cpp').replace('#include "x265.h"','#include "x265.h"\n#include "metal_sad.h"')
s=s.replace('blockwidth = pwidth;', 'blockwidth = pwidth;\n    blockheight = pheight;')
anchor='        for (tmv.y = mvmin_y; tmv.y <= mvmax_y; tmv.y++)'
assert s.count(anchor)==1
s=s.replace(anchor,'''        const uint32_t *gpuCosts = vac_metal_sad(fenc, FENC_STRIDE, fref, stride,
            blockwidth, blockheight, mvmin_x, mvmin_y, mvmax_x, mvmax_y, X265_DEPTH);
        if (gpuCosts)
        {
            // Identical row-major order and strict tie handling to CPU full search.
            for (int y = mvmin_y; y <= mvmax_y; y++)
                for (int x = mvmin_x; x <= mvmax_x; x++)
                {
                    tmv = MV(x, y);
                    int cost = gpuCosts[(y - mvmin_y) * (mvmax_x - mvmin_x + 1) + x - mvmin_x] + mvcost(tmv << 2);
                    COPY2_IF_LT(bcost, cost, bmv, tmv);
                }
            break;
        }
'''+anchor)
save(src/'source/encoder/motion.cpp',s)
s=original('encoder/CMakeLists.txt')+'\ntarget_sources(encoder PRIVATE metal_sad.mm)\nset_source_files_properties(metal_sad.mm PROPERTIES COMPILE_FLAGS \"-std=c++11\")\n';save(src/'source/encoder/CMakeLists.txt',s)
s=original('CMakeLists.txt').replace('project (x265)','project (x265)\nenable_language(OBJCXX)\nlist(APPEND PLATFORM_LIBS "-framework Foundation" "-framework Metal")');save(src/'source/CMakeLists.txt',s)
for name in ['metal_sad.h','metal_sad.mm']:save(src/'source/encoder'/name,(assets/name).read_text())
shader=(assets/'metal_sad.metal').read_text();save(src/'source/encoder/metal_sad_shader.h','static const char *metal_sad_shader =\n'+'\n'.join(json.dumps(x+'\n') for x in shader.splitlines())+';\n')
s=original('encoder/slicetype.cpp').replace('#include "slicetype.h"','#include "slicetype.h"\n#include "metal_sad.h"')
anchor='    intptr_t stride = curFrame->m_fencPic->m_stride;'
pos=s.index(anchor,s.index('uint32_t LookaheadTLD::acEnergyCu('))
s=s[:pos]+"""    if (const uint64_t *stats = vac_metal_aq_get(curFrame->m_fencPic->m_picOrg[0], blockX, blockY, qgSize))
    {
        uint32_t energy = acEnergyVar(curFrame, stats[0], qgSize == 8 ? 6 : 8, 0);
        if (csp != X265_CSP_I400 && curFrame->m_fencPic->m_picCsp != X265_CSP_I400)
        {
            int shift = qgSize == 8 ? 4 : 6;
            if (csp == X265_CSP_I444) shift = qgSize == 8 ? 6 : 8;
            energy += acEnergyVar(curFrame, stats[1], shift, 1);
            energy += acEnergyVar(curFrame, stats[2], shift, 2);
        }
        return energy;
    }
"""+s[pos:]
anchor='void LookaheadTLD::calcAdaptiveQuantFrame(Frame *curFrame, x265_param* param)\n{'
assert s.count(anchor)==1
s=s.replace(anchor,anchor+"""
    const void *planes[3] = {curFrame->m_fencPic->m_picOrg[0],curFrame->m_fencPic->m_picOrg[1],curFrame->m_fencPic->m_picOrg[2]};
    const intptr_t strides[3] = {curFrame->m_fencPic->m_stride,curFrame->m_fencPic->m_strideC,curFrame->m_fencPic->m_strideC};
    vac_metal_aq_begin(planes,strides,curFrame->m_fencPic->m_picWidth,curFrame->m_fencPic->m_picHeight,
        curFrame->m_fencPic->m_picCsp == X265_CSP_I400 ? X265_CSP_I400 : param->internalCsp,X265_DEPTH,param->rc.qgSize);
    struct AQScope { ~AQScope() { vac_metal_aq_end(); } } aqScope;
""")
save(src/'source/encoder/slicetype.cpp',s)
def build_variant(name,flags):
 build=work/name;build.mkdir(parents=True,exist_ok=True)
 subprocess.run(['cmake','-S',str(src/'source'),'-B',str(build),'-DCMAKE_BUILD_TYPE=Release','-DCMAKE_POLICY_VERSION_MINIMUM=3.5','-DENABLE_ASSEMBLY=ON','-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0']+flags,check=True)
 subprocess.run(['cmake','--build',str(build),'-j','2'],check=True)
 return build
if args.multilib:
 ten=build_variant('10bit-api',['-DHIGH_BIT_DEPTH=ON','-DEXPORT_C_API=OFF','-DENABLE_SHARED=OFF','-DENABLE_CLI=OFF'])
 build=build_variant('multilib',['-DHIGH_BIT_DEPTH=OFF','-DEXPORT_C_API=ON','-DENABLE_SHARED=ON','-DENABLE_CLI=ON','-DLINKED_10BIT=ON','-DEXTRA_LIB='+str(ten/'libx265.a')])
else:
 build=build_variant('10bit',['-DHIGH_BIT_DEPTH=ON','-DENABLE_SHARED=ON','-DENABLE_CLI=ON'])
if args.multilib:
 include=work/'include';include.mkdir(exist_ok=True)
 save(include/'x265.h',(src/'source/x265.h').read_text())
 save(include/'x265_config.h',(build/'x265_config.h').read_text())
 pkg=work/'pkgconfig';pkg.mkdir(exist_ok=True)
 save(pkg/'x265.pc',f'prefix={work}\nlibdir={build}\nincludedir={include}\n\nName: x265\nDescription: experimental Metal software HEVC encoder\nVersion: 4.2\nLibs: -L${{libdir}} -lx265\nCflags: -I${{includedir}}\n')
print(build/'x265')
