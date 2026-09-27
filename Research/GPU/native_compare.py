#!/usr/bin/env python3
"""Compare single-process CPU/Metal with the previous pipe architecture."""
import argparse
import json
from pathlib import Path
import re
import statistics
import subprocess
import time
from compare import validate
from stream import transcode

ROOT = Path(__file__).resolve().parents[2]
p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--output', type=Path, required=True)
p.add_argument('--frames', type=int, default=120)
p.add_argument('--repeat', type=int, default=3)
a = p.parse_args()
if not 1 <= a.frames <= 600 or not 1 <= a.repeat <= 10: p.error('frames:1..600; repeat:1..10')
a.output.mkdir(parents=True, exist_ok=False)
work = a.output.resolve()
ffmpeg = ROOT / '.build/gpu-ffmpeg/bin/ffmpeg-metal'
ffprobe = ROOT / '.build/gpu-ffmpeg/bin/ffprobe'
helper = work / 'metal-scale'
subprocess.run(['swiftc', '-O', str(ROOT / 'Research/GPU/MetalScale.swift'), '-o', str(helper)], check=True)
source = work / 'GPU-test-source.mp4'
with (work / 'source.log').open('wb') as log:
    subprocess.run([str(ffmpeg), '-v', 'warning', '-nostdin', '-n', '-f', 'lavfi', '-i',
        'testsrc2=size=3840x2160:rate=30', '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000',
        '-frames:v', str(a.frames), '-t', str(a.frames/30), '-c:v', 'libx264', '-preset', 'ultrafast',
        '-crf', '16', '-pix_fmt', 'yuv420p10le',
        '-x264-params', 'colorprim=bt709:transfer=bt709:colormatrix=bt709:fullrange=off', '-c:a', 'aac', '-color_range', 'tv',
        '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709',
        '-metadata', 'title=GPU research test', str(source)], stderr=log, check=True)
report = {'input': '4K30 synthetic SDR H.264 10-bit + 48kHz AAC', 'frames': a.frames,
          'repeat': a.repeat, 'runs': [], 'note': 'Same custom FFmpeg build for CPU and GPU; libx265 fast CRF24.'}
for index in range(a.repeat):
    modes = ['cpu', 'native_gpu', 'pipe_gpu'] if index%2==0 else ['pipe_gpu', 'native_gpu', 'cpu']
    for mode in modes:
        output = work / f'{mode}-{index}.mp4'
        log = work / f'{mode}-{index}.log'
        started = time.perf_counter()
        if mode == 'pipe_gpu':
            elapsed = transcode(str(ffmpeg), helper, source, output, 'gpu', a.frames, buffers=3)
        else:
            filter_name = 'scale=1920:1080:flags=lanczos+accurate_rnd+full_chroma_int' if mode=='cpu' else 'metal_scale=w=1920:h=1080'
            with log.open('wb') as stderr:
                subprocess.run([str(ffmpeg), '-v', 'info', '-nostdin', '-n', '-hwaccel', 'none', '-i', str(source),
                    '-map', '0:v:0', '-map', '0:a?', '-vf', filter_name, '-c:v', 'libx265', '-preset', 'fast',
                    '-crf', '24', '-pix_fmt', 'yuv420p10le', '-c:a', 'copy',
                    '-x265-params', 'colorprim=bt709:transfer=bt709:colormatrix=bt709:range=limited',
                    '-color_range', 'tv', '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709',
                    '-tag:v', 'hvc1', '-map_metadata', '0', str(output)], stderr=stderr, check=True)
            elapsed = time.perf_counter() - started
        validation = validate(str(ffprobe), output, a.frames)
        entry = {'mode': mode, 'iteration': index, 'wall_seconds': elapsed, 'validation': validation}
        if mode != 'pipe_gpu':
            streams = json.loads(subprocess.check_output([str(ffprobe), '-v', 'error', '-show_streams', '-show_format', '-of', 'json', str(output)]))
            if not any(s['codec_type']=='audio' for s in streams['streams']): raise RuntimeError('Audio lost')
            if streams['format'].get('tags',{}).get('title') != 'GPU research test': raise RuntimeError('Metadata lost')
            entry['audio_metadata_preserved'] = True
        if mode == 'native_gpu':
            matches = re.findall(r'Metal completed: frames=(\d+) gpu_seconds=([\d.]+) input_copy_seconds=([\d.]+)', log.read_text())
            match = matches[-1] if matches else None
            if not match or int(match[0]) != a.frames or float(match[1]) <= 0: raise RuntimeError('Missing Metal execution evidence')
            entry['gpu_seconds'] = float(match[1]); entry['input_copy_seconds'] = float(match[2])
        report['runs'].append(entry)
        (work/'report.partial.json').write_text(json.dumps(report, indent=2)+'\n')
        print(mode, index, f'{elapsed:.3f}s', flush=True)
report['medians'] = {mode: statistics.median(r['wall_seconds'] for r in report['runs'] if r['mode']==mode) for mode in ['cpu','native_gpu','pipe_gpu']}
report['ranges'] = {mode: [min(r['wall_seconds'] for r in report['runs'] if r['mode']==mode),max(r['wall_seconds'] for r in report['runs'] if r['mode']==mode)] for mode in report['medians']}
# Compare scaler pixels directly on the same compressed input with all timestamps preserved.
for mode, filter_name in [('cpu','scale=1920:1080:flags=lanczos+accurate_rnd+full_chroma_int'), ('gpu','metal_scale=w=1920:h=1080')]:
    subprocess.run([str(ffmpeg), '-v', 'error', '-nostdin', '-n', '-i', str(source), '-an', '-vf', filter_name,
        '-pix_fmt', 'yuv420p10le', '-f', 'rawvideo', str(work/f'{mode}.yuv')], check=True)
result = subprocess.run([str(ffmpeg), '-hide_banner', '-f', 'rawvideo', '-pixel_format', 'yuv420p10le',
    '-video_size', '1920x1080', '-i', str(work/'cpu.yuv'), '-f', 'rawvideo', '-pixel_format', 'yuv420p10le',
    '-video_size', '1920x1080', '-i', str(work/'gpu.yuv'), '-lavfi', 'ssim', '-f', 'null', '-'], capture_output=True,text=True,check=True)
report['ssim_cpu_vs_gpu'] = next(line for line in reversed(result.stderr.splitlines()) if 'SSIM Y:' in line)
(work/'cpu.yuv').unlink(); (work/'gpu.yuv').unlink()
(work/'report.json').write_text(json.dumps(report,indent=2)+'\n')
print(json.dumps(report['medians'],indent=2))
print(report['ssim_cpu_vs_gpu'])
