#!/usr/bin/env python3
"""Pinned experimental x265 with GPU integer-motion SAD, not hardware encoding."""
import json,shutil,subprocess
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
REV='e444744c03978c1fb4e037168967020cf2648427'
work=ROOT/'.build/x265-metal';src=work/'source';assets=ROOT/'Research/GPU/X265'
if not src.exists():
 subprocess.run(['git','clone','--depth','1','--branch','4.2','https://bitbucket.org/multicoreware/x265_git.git',str(src)],check=True)
if subprocess.check_output(['git','rev-parse','HEAD'],cwd=src,text=True).strip()!=REV:raise SystemExit('Unexpected x265 revision')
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
(src/'source/encoder/motion.cpp').write_text(s)
s=original('encoder/CMakeLists.txt')+'\ntarget_sources(encoder PRIVATE metal_sad.mm)\nset_source_files_properties(metal_sad.mm PROPERTIES COMPILE_FLAGS \"-std=c++11\")\n';(src/'source/encoder/CMakeLists.txt').write_text(s)
s=original('CMakeLists.txt').replace('project (x265)','project (x265)\nenable_language(OBJCXX)\nlist(APPEND PLATFORM_LIBS "-framework Foundation" "-framework Metal")');(src/'source/CMakeLists.txt').write_text(s)
for name in ['metal_sad.h','metal_sad.mm']:shutil.copy2(assets/name,src/'source/encoder'/name)
shader=(assets/'metal_sad.metal').read_text();(src/'source/encoder/metal_sad_shader.h').write_text('static const char *metal_sad_shader =\n'+'\n'.join(json.dumps(x+'\n') for x in shader.splitlines())+';\n')
build=work/'10bit';build.mkdir(parents=True,exist_ok=True)
subprocess.run(['cmake','-S',str(src/'source'),'-B',str(build),'-DCMAKE_BUILD_TYPE=Release','-DCMAKE_POLICY_VERSION_MINIMUM=3.5','-DHIGH_BIT_DEPTH=ON','-DENABLE_SHARED=ON','-DENABLE_CLI=ON','-DENABLE_ASSEMBLY=ON','-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0'],check=True)
subprocess.run(['cmake','--build',str(build),'-j','4'],check=True)
print(build/'x265')
