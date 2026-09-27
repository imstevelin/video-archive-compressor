#!/usr/bin/env python3
"""Copy FFmpeg helpers and relocate their non-system dylibs into the app."""
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
app = Path(sys.argv[1]).resolve()
tools = app / 'Contents/Resources/Tools'
libs = tools / 'lib'
libs.mkdir(parents=True, exist_ok=True)
source = ROOT / '.build/gpu-ffmpeg/bin'
queue = []
for name in ['ffmpeg-metal', 'ffprobe']:
    target = tools / name
    shutil.copy2(source / name, target)
    queue.append((source / name, target))
seen = {}
while queue:
    original, target = queue.pop(0)
    dependencies = subprocess.check_output(['otool', '-L', str(original)], text=True).splitlines()[1:]
    for line in dependencies:
        dependency = line.strip().split(' (')[0]
        if dependency.startswith(('/System/', '/usr/lib/')) or dependency == str(original):
            continue
        if not dependency.startswith('/'):
            raise SystemExit(f'Cannot resolve non-absolute build dependency: {dependency}')
        path = Path(dependency).resolve()
        destination = libs / path.name
        if path.name not in seen:
            seen[path.name] = path
            if destination.exists(): destination.chmod(0o755)
            shutil.copy2(path, destination)
            destination.chmod(0o755)
            subprocess.run(['install_name_tool', '-id', '@rpath/' + path.name, str(destination)], check=True)
            queue.append((path, destination))
        elif seen[path.name] != path:
            raise SystemExit(f'Dylib basename collision: {path.name}')
        relocated = '@loader_path/' + ('' if target.parent == libs else 'lib/') + path.name
        subprocess.run(['install_name_tool', '-change', dependency, relocated, str(target)], check=True)
for target in list(libs.iterdir()) + [tools / 'ffmpeg-metal', tools / 'ffprobe']:
    subprocess.run(['codesign', '--force', '--sign', '-', str(target)], check=True)
licenses = app / 'Contents/Resources/FFmpeg-Licenses'
licenses.mkdir(exist_ok=True)
for name in ['COPYING.GPLv2', 'COPYING.LGPLv2.1', 'LICENSE.md']:
    shutil.copy2(ROOT / '.build/gpu-ffmpeg/ffmpeg-8.1.1' / name, licenses / name)
(licenses / 'BUILD-SOURCE.txt').write_text('FFmpeg 8.1.1: https://ffmpeg.org/releases/ffmpeg-8.1.1.tar.xz\nMetal filter source and reproducible build: Research/GPU/FFmpeg and scripts/build-gpu-ffmpeg.py in codex/gpu-render-research.\nMetal BWDIF and frame rate scheduling are derived from FFmpeg 8.1.1 LGPL sources.\nLinked x265/x264: GPL; Opus/SVT-AV1: BSD. See accompanying project build documentation.\n')
