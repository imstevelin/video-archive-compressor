#!/usr/bin/env python3
"""Compare bundled FFmpeg CPU and Metal filters on one staged real clip."""
import argparse
import json
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent / 'X265'))
from system_load import sample, thermal

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--input', type=Path, required=True)
parser.add_argument('--output', type=Path, required=True)
parser.add_argument('--case', choices=['sony-scale', 'podcast-scale', 'podcast-fps'], required=True)
parser.add_argument('--frames', type=int, default=300)
parser.add_argument('--repeat', type=int, default=3)
args = parser.parse_args()
args.output.mkdir(parents=True, exist_ok=False)
ffmpeg = ROOT / 'dist/影片歸檔壓縮器 GPU 研究版.app/Contents/Resources/Tools/ffmpeg-metal'
ffprobe = ffmpeg.with_name('ffprobe')
input_probe = json.loads(subprocess.check_output([str(ffprobe), '-v', 'error', '-show_streams', '-of', 'json', str(args.input)]))
source = next(s for s in input_probe['streams'] if s['codec_type'] == 'video')
audio_present = any(s['codec_type'] == 'audio' for s in input_probe['streams'])
sony = args.case == 'sony-scale'
output_format = 'yuv422p10le' if sony else 'yuv420p'
dimensions = '1920:1080' if sony else '1280:720'
width, height = map(int, dimensions.split(':'))
fps_filter = ',framerate=fps=60000/1001' if args.case == 'podcast-fps' else ''
gpu_fps_filter = ',metal_framerate=fps=60000/1001' if args.case == 'podcast-fps' else ''
filters = {
    'cpu': 'setpts=PTS-STARTPTS,scale=' + dimensions + ':flags=lanczos+accurate_rnd+full_chroma_int' + fps_filter,
    'gpu': 'setpts=PTS-STARTPTS,metal_scale=w=' + str(width) + ':h=' + str(height) + gpu_fps_filter,
}

def command(mode, frames, output):
    options = [str(ffmpeg), '-hide_banner', '-loglevel', 'info', '-nostdin', '-n',
        '-noauto_conversion_filters', '-hwaccel', 'none', '-i', str(args.input),
        '-map', '0:v:0']
    if audio_present:
        options += ['-map', '0:a:0', '-af', 'asetpts=PTS-STARTPTS,aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo']
    options += ['-vf', filters[mode], '-frames:v', str(frames), '-c:v', 'libx265',
        '-preset', 'medium', '-crf', '20', '-pix_fmt', output_format,
        '-x265-params', 'range=full', '-color_range', 'pc', '-fps_mode', 'passthrough',
        '-tag:v', 'hvc1']
    if audio_present:
        options += ['-c:a', 'aac', '-b:a', '192k', '-shortest']
    else:
        options += ['-an']
    return options + [str(output)]

def transcode(mode, iteration, frames, warm=False):
    label = f'{"warm-" if warm else ""}{mode}-{iteration}'
    output = args.output / f'{label}.mp4'
    log_path = args.output / f'{label}.log'
    before = sample() if not warm else None
    thermal_before = thermal() if not warm else None
    started = time.perf_counter()
    with log_path.open('w') as stream:
        result = subprocess.run(command(mode, frames, output), stdout=subprocess.DEVNULL, stderr=stream)
    elapsed = time.perf_counter() - started
    if result.returncode:
        raise RuntimeError(f'{label}: ffmpeg exit {result.returncode}; see {log_path}')
    result_probe = json.loads(subprocess.check_output([str(ffprobe), '-v', 'error', '-count_frames', '-show_streams', '-of', 'json', str(output)]))
    video = next(s for s in result_probe['streams'] if s['codec_type'] == 'video')
    assert video['codec_name'] == 'hevc' and int(video['nb_read_frames']) == frames
    assert video['width'] == width and video['height'] == height
    assert video['pix_fmt'] in [output_format, 'yuvj420p'] and video['color_range'] == 'pc'
    if audio_present:
        audio = next(s for s in result_probe['streams'] if s['codec_type'] == 'audio')
        assert audio['codec_name'] == 'aac'
    text = log_path.read_text()
    metal = {}
    if mode == 'gpu':
        match = re.findall(r'Metal completed: frames=(\d+) gpu_seconds=([\d.]+)', text)
        assert match and int(match[-1][0]) >= frames // (2 if args.case == 'podcast-fps' else 1)
        metal = {'scale_frames': int(match[-1][0]), 'scale_gpu_seconds': float(match[-1][1])}
        if args.case == 'podcast-fps':
            match = re.findall(r'Metal framerate: blends=(\d+) scene_scores=(\d+) gpu_seconds=([\d.]+)', text)
            assert match and int(match[-1][0]) > 0
            metal.update(frame_blends=int(match[-1][0]), scene_scores=int(match[-1][1]),
                framerate_gpu_seconds=float(match[-1][2]))
    entry = {'mode': mode, 'iteration': iteration, 'wall_seconds': elapsed,
        'fps': frames / elapsed, 'bytes': output.stat().st_size,
        'video': {key: video.get(key) for key in ['codec_name', 'width', 'height', 'pix_fmt', 'color_range', 'nb_read_frames', 'duration']},
        'metal': metal, 'load_before': before, 'load_after': sample() if not warm else None,
        'thermal_before': thermal_before, 'thermal_after': thermal() if not warm else None}
    return entry

report = {'date': '2026-09-28', 'case': args.case, 'input_name': args.input.name,
    'source': {key: source.get(key) for key in ['codec_name', 'width', 'height', 'pix_fmt', 'color_range', 'r_frame_rate']},
    'frames': args.frames, 'repeat': args.repeat, 'same_bundled_ffmpeg': str(ffmpeg),
    'filters': filters, 'output_format': output_format,
    'settings': 'software decode, libx265 medium CRF20, full range, optional AAC192k, one sequential job',
    'scope': 'End-to-end transcode timing on staged local clips; clip extraction and probe outside timing',
    'initial_load': sample(), 'initial_thermal': thermal(), 'runs': []}
for mode in ('cpu', 'gpu'):
    transcode(mode, 0, min(30, args.frames), warm=True)
for iteration in range(args.repeat):
    for mode in (('cpu', 'gpu') if iteration % 2 == 0 else ('gpu', 'cpu')):
        run = transcode(mode, iteration, args.frames)
        report['runs'].append(run)
        (args.output / 'report.partial.json').write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
        print(args.case, mode, iteration, round(run['wall_seconds'], 3), 's', flush=True)
report['median_seconds'] = {mode: statistics.median(r['wall_seconds'] for r in report['runs'] if r['mode'] == mode) for mode in filters}
report['gpu_vs_cpu_percent'] = (report['median_seconds']['cpu'] / report['median_seconds']['gpu'] - 1) * 100
report['final_load'] = sample()
report['final_thermal'] = thermal()
(args.output / 'report.json').write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
print(json.dumps({'medians': report['median_seconds'], 'gpu_vs_cpu_percent': report['gpu_vs_cpu_percent']}, indent=2), flush=True)
