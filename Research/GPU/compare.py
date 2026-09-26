#!/usr/bin/env python3
"""Same-session comparison of original GPU, optimized GPU and CPU paths."""
import argparse
import json
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import tempfile
import time
from stream import transcode

ROOT = Path(__file__).resolve().parent
BASELINE_COMMIT = '60649d1'

def execute(command, **kwargs):
    started = time.perf_counter()
    subprocess.run(command, check=True, **kwargs)
    return time.perf_counter() - started

def validate(ffprobe, output, frames):
    stream = json.loads(subprocess.check_output([ffprobe, '-v', 'error', '-count_frames',
        '-show_streams', '-of', 'json', str(output)]))['streams'][0]
    expected = {'codec_name': 'hevc', 'pix_fmt': 'yuv420p10le', 'width': 1920, 'height': 1080,
                'nb_read_frames': str(frames), 'color_range': 'tv', 'color_space': 'bt709',
                'color_transfer': 'bt709', 'color_primaries': 'bt709'}
    for key, value in expected.items():
        if stream.get(key) != value:
            raise RuntimeError(f'{output.name}: {key}: {stream.get(key)} != {value}')
    if 'libx265' not in stream.get('tags', {}).get('encoder', ''):
        raise RuntimeError('Expected software libx265 encoder tag')
    return {key: stream[key] for key in expected}

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--frames', type=int, default=120)
    parser.add_argument('--repeat', type=int, default=3)
    a = parser.parse_args()
    if not 1 <= a.frames <= 600 or not 1 <= a.repeat <= 10:
        parser.error('frames: 1..600; repeat: 1..10')
    ffmpeg, ffprobe = shutil.which('ffmpeg'), shutil.which('ffprobe')
    if not ffmpeg or not ffprobe:
        parser.error('Requires ffmpeg and ffprobe')
    a.output.mkdir(parents=True, exist_ok=False)
    work = a.output.resolve()
    old_source = work / 'baseline.swift'
    old_source.write_bytes(subprocess.check_output(['git', 'show', f'{BASELINE_COMMIT}:Research/GPU/MetalScale.swift'], cwd=ROOT))
    baseline, optimized = work / 'baseline', work / 'optimized'
    execute(['swiftc', '-O', str(old_source), '-o', str(baseline)])
    execute(['swiftc', '-O', str(ROOT / 'MetalScale.swift'), '-o', str(optimized)])
    pixel_compare = work / 'compare-pixels'
    execute(['swiftc', '-O', str(ROOT / 'ComparePixels.swift'), '-o', str(pixel_compare)])
    report = {'baseline_commit': BASELINE_COMMIT, 'system': platform.platform(),
        'ffmpeg': subprocess.check_output([ffmpeg, '-version'], text=True).splitlines()[0],
        'frames': a.frames, 'repeat': a.repeat, 'filter_runs': [], 'stream_runs': [],
        'note': 'Synthetic 4K30 SDR 10-bit; process startup included; no GPU encoding or hardware decoding.'}
    with tempfile.TemporaryDirectory(prefix='vac-gpu-compare-') as temporary:
        raw, source = Path(temporary) / 'source.yuv', Path(temporary) / 'source.mkv'
        execute([ffmpeg, '-v', 'error', '-nostdin', '-n', '-f', 'lavfi', '-i', 'testsrc2=size=3840x2160:rate=30',
            '-frames:v', str(a.frames), '-pix_fmt', 'yuv420p10le', '-f', 'rawvideo', str(raw)])
        modes = ['cpu', 'original_gpu', 'optimized_1', 'optimized_3']
        # One warmup for shader caches. Record it separately; measured runs still include process setup.
        report['warmup'] = {}
        for mode, helper, extra in [('original_gpu', baseline, []), ('optimized_1', optimized, ['--buffers', '1']),
                                     ('optimized_3', optimized, ['--buffers', '3'])]:
            with raw.open('rb') as stdin, open('/dev/null', 'wb') as stdout:
                result = subprocess.run([str(helper), '3840', '2160', '1920', '1080'] + extra,
                                        stdin=stdin, stdout=stdout, stderr=subprocess.PIPE, check=True)
            report['warmup'][mode] = json.loads(result.stderr)
        for index in range(a.repeat):
            order = modes[index % len(modes):] + modes[:index % len(modes)]
            if index % 2: order.reverse()
            for mode in order:
                log = work / f'filter-{mode}-{index}.log'
                with log.open('wb') as stderr, open('/dev/null', 'wb') as stdout:
                    if mode == 'cpu':
                        elapsed = execute([ffmpeg, '-v', 'error', '-nostdin', '-f', 'rawvideo', '-pixel_format',
                            'yuv420p10le', '-video_size', '3840x2160', '-framerate', '30', '-i', str(raw),
                            '-vf', 'scale=1920:1080:flags=lanczos+accurate_rnd+full_chroma_int',
                            '-pix_fmt', 'yuv420p10le', '-f', 'rawvideo', 'pipe:1'], stdout=stdout, stderr=stderr)
                    else:
                        helper = baseline if mode == 'original_gpu' else optimized
                        extra = [] if mode == 'original_gpu' else ['--buffers', mode[-1]]
                        with raw.open('rb') as stdin:
                            elapsed = execute([str(helper), '3840', '2160', '1920', '1080'] + extra,
                                stdin=stdin, stdout=stdout, stderr=stderr)
                row = {'mode': mode, 'iteration': index, 'wall_seconds': elapsed}
                if mode != 'cpu':
                    row['metal'] = json.loads(log.read_text())
                    if row['metal']['frames'] != a.frames or row['metal']['gpu_seconds'] <= 0:
                        raise RuntimeError('Incomplete GPU execution')
                report['filter_runs'].append(row)
                (work / 'report.partial.json').write_text(json.dumps(report, indent=2) + '\n')
                print(f'filter {mode} {index}: {elapsed:.3f}s', flush=True)
        # Compare all raw outputs once, including differences from the original GPU implementation.
        for mode, helper in [('original', baseline), ('optimized', optimized)]:
            with raw.open('rb') as stdin, (Path(temporary) / f'{mode}.yuv').open('wb') as stdout:
                subprocess.run([str(helper), '3840', '2160', '1920', '1080'], stdin=stdin, stdout=stdout,
                               stderr=subprocess.DEVNULL, check=True)
        result = subprocess.run([ffmpeg, '-hide_banner', '-nostdin', '-f', 'rawvideo', '-pixel_format', 'yuv420p10le',
            '-video_size', '1920x1080', '-i', str(Path(temporary) / 'original.yuv'), '-f', 'rawvideo', '-pixel_format',
            'yuv420p10le', '-video_size', '1920x1080', '-i', str(Path(temporary) / 'optimized.yuv'),
            '-lavfi', 'ssim', '-f', 'null', '-'], capture_output=True, text=True, check=True)
        report['optimized_vs_original_ssim'] = next(line for line in reversed(result.stderr.splitlines()) if 'SSIM Y:' in line)
        report['pixel_difference'] = json.loads(subprocess.check_output([str(pixel_compare),
            str(Path(temporary) / 'original.yuv'), str(Path(temporary) / 'optimized.yuv')]))
        if report['pixel_difference']['max_10bit_units'] > 1:
            raise RuntimeError(f"Optimization changed pixels by more than one 10-bit unit: {report['pixel_difference']}")
        execute([ffmpeg, '-v', 'error', '-nostdin', '-n', '-f', 'rawvideo', '-pixel_format', 'yuv420p10le',
            '-video_size', '3840x2160', '-framerate', '30', '-i', str(raw), '-c:v', 'ffv1',
            '-color_range', 'tv', '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709', str(source)])
        modes = ['cpu_direct', 'cpu_split', 'original_gpu', 'optimized_1', 'optimized_3']
        for index in range(a.repeat):
            order = modes[index % len(modes):] + modes[:index % len(modes)]
            if index % 2: order.reverse()
            for mode in order:
                output = work / f'stream-{mode}-{index}.mp4'
                if mode == 'cpu_direct':
                    with (work / f'stream-{mode}-{index}.log').open('wb') as stderr:
                        elapsed = execute([ffmpeg, '-v', 'info', '-nostdin', '-n', '-hwaccel', 'none', '-noautorotate',
                            '-i', str(source), '-map', '0:v:0', '-an', '-frames:v', str(a.frames),
                            '-vf', 'scale=1920:1080:flags=lanczos+accurate_rnd+full_chroma_int',
                            '-c:v', 'libx265', '-preset', 'fast', '-crf', '24', '-pix_fmt', 'yuv420p10le',
                            '-x265-params', 'colorprim=bt709:transfer=bt709:colormatrix=bt709:range=limited',
                            '-color_range', 'tv', '-color_primaries', 'bt709', '-color_trc', 'bt709',
                            '-colorspace', 'bt709', '-tag:v', 'hvc1', str(output)], stderr=stderr)
                else:
                    helper = baseline if mode == 'original_gpu' else optimized
                    elapsed = transcode(ffmpeg, helper, source, output, 'cpu' if mode == 'cpu_split' else 'gpu',
                                        a.frames, buffers=int(mode[-1]) if mode.startswith('optimized') else None)
                row = {'mode': mode, 'iteration': index, 'wall_seconds': elapsed,
                       'validation': validate(ffprobe, output, a.frames)}
                if mode not in ['cpu_direct', 'cpu_split']:
                    row['metal'] = json.loads(Path(str(output) + '-metal.log').read_text())
                    if row['metal']['frames'] != a.frames or row['metal']['gpu_seconds'] <= 0:
                        raise RuntimeError('Missing streamed GPU evidence')
                report['stream_runs'].append(row)
                (work / 'report.partial.json').write_text(json.dumps(report, indent=2) + '\n')
                print(f'stream {mode} {index}: {elapsed:.3f}s', flush=True)
    report['medians'] = {kind: {mode: statistics.median(r['wall_seconds'] for r in report[f'{kind}_runs'] if r['mode'] == mode)
        for mode in sorted({r['mode'] for r in report[f'{kind}_runs']})} for kind in ['filter', 'stream']}
    (work / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report['medians'], indent=2))
    print(report['pixel_difference'])

if __name__ == '__main__':
    main()
