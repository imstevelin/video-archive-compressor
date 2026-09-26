#!/usr/bin/env python3
"""Reproducible synthetic-only GPU experiment; all video encoding uses libx265."""
import argparse
import json
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile
import time
from stream import transcode

ROOT = Path(__file__).resolve().parent

def run(command, **kwargs):
    start = time.perf_counter()
    result = subprocess.run(command, check=True, **kwargs)
    return result, time.perf_counter() - start

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True, help='New directory for logs, samples, and report')
    parser.add_argument('--frames', type=int, default=60)
    parser.add_argument('--repeat', type=int, default=3)
    args = parser.parse_args()
    if not 1 <= args.frames <= 600 or not 1 <= args.repeat <= 10:
        parser.error('frames: 1..600, repeat: 1..10')
    ffmpeg, ffprobe = shutil.which('ffmpeg'), shutil.which('ffprobe')
    if not ffmpeg or not ffprobe:
        parser.error('ffmpeg and ffprobe must be available in PATH')
    args.output.mkdir(parents=True, exist_ok=False)
    work = args.output.resolve()
    binary = work / 'metal-scale'
    run(['swiftc', '-O', str(ROOT / 'MetalScale.swift'), '-o', str(binary)])
    version = subprocess.check_output([ffmpeg, '-version'], text=True).splitlines()[0]
    report = {'system': platform.platform(), 'ffmpeg': version, 'frames': args.frames,
              'input': '3840x2160 yuv420p10le SDR BT.709 30fps synthetic testsrc2',
              'output': '1920x1080 yuv420p10le', 'runs': [],
              'scope': 'GPU scaling only; CPU decoding, color conversion and libx265 encoding'}
    with tempfile.TemporaryDirectory(prefix='vac-gpu-') as temporary:
        raw = Path(temporary) / 'input.yuv'
        run([ffmpeg, '-v', 'error', '-nostdin', '-n', '-f', 'lavfi', '-i',
             'testsrc2=size=3840x2160:rate=30', '-frames:v', str(args.frames),
             '-pix_fmt', 'yuv420p10le', '-f', 'rawvideo', str(raw)])
        for index in range(args.repeat):
            for mode in (['cpu', 'gpu'] if index % 2 == 0 else ['gpu', 'cpu']):
                rendered = Path(temporary) / f'{mode}.yuv'
                log = work / f'{mode}-{index}.log'
                with log.open('wb') as stderr:
                    if mode == 'gpu':
                        with raw.open('rb') as stdin, rendered.open('wb') as stdout:
                            _, elapsed = run([str(binary), '3840', '2160', '1920', '1080'],
                                             stdin=stdin, stdout=stdout, stderr=stderr)
                    else:
                        _, elapsed = run([ffmpeg, '-v', 'error', '-nostdin', '-y', '-f', 'rawvideo',
                            '-pixel_format', 'yuv420p10le', '-video_size', '3840x2160', '-framerate', '30',
                            '-i', str(raw), '-vf', 'scale=1920:1080:flags=lanczos+accurate_rnd+full_chroma_int',
                            '-pix_fmt', 'yuv420p10le', '-f', 'rawvideo', str(rendered)], stderr=stderr)
                expected_bytes = args.frames * 1920 * 1080 * 3
                if rendered.stat().st_size != expected_bytes:
                    raise RuntimeError(f'{mode}: wrong frame count/byte size')
                entry = {'mode': mode, 'iteration': index, 'filter_wall_seconds': elapsed}
                if mode == 'gpu':
                    entry['metal'] = json.loads(log.read_text())
                    if entry['metal']['frames'] != args.frames or entry['metal']['gpu_seconds'] <= 0:
                        raise RuntimeError('Missing completed GPU timing/frame evidence')
                encoded = work / f'{mode}-{index}.mp4'
                with (work / f'{mode}-{index}-encode.log').open('wb') as stderr:
                    _, entry['encode_wall_seconds'] = run([ffmpeg, '-v', 'info', '-nostdin', '-n',
                        '-f', 'rawvideo', '-pixel_format', 'yuv420p10le', '-video_size', '1920x1080',
                        '-framerate', '30', '-i', str(rendered), '-an', '-c:v', 'libx265',
                        '-preset', 'fast', '-crf', '24', '-pix_fmt', 'yuv420p10le',
                        '-x265-params', 'colorprim=bt709:transfer=bt709:colormatrix=bt709:range=limited',
                        '-color_range', 'tv', '-color_primaries', 'bt709', '-color_trc', 'bt709',
                        '-colorspace', 'bt709', '-tag:v', 'hvc1', str(encoded)], stderr=stderr)
                probe = json.loads(subprocess.check_output([ffprobe, '-v', 'error', '-count_frames',
                    '-show_streams', '-of', 'json', str(encoded)]))['streams'][0]
                for key, value in {'codec_name': 'hevc', 'pix_fmt': 'yuv420p10le', 'width': 1920,
                    'height': 1080, 'nb_read_frames': str(args.frames), 'color_range': 'tv',
                    'color_space': 'bt709', 'color_transfer': 'bt709', 'color_primaries': 'bt709'}.items():
                    if probe.get(key) != value:
                        raise RuntimeError(f'{mode}: {key}: {probe.get(key)!r} != {value!r}')
                entry['validation'] = {key: probe[key] for key in ['codec_name', 'pix_fmt', 'width',
                    'height', 'nb_read_frames', 'color_range', 'color_space', 'color_transfer', 'color_primaries']}
                entry['staged_total_seconds'] = elapsed + entry['encode_wall_seconds']
                report['runs'].append(entry)
                print(f'{mode} {index}: filter {elapsed:.3f}s, encode {entry["encode_wall_seconds"]:.3f}s', flush=True)
        # Actual compressed-input decoding -> filtering -> libx265, with pipe backpressure.
        source = Path(temporary) / 'source.mkv'
        run([ffmpeg, '-v', 'error', '-nostdin', '-n', '-f', 'rawvideo', '-pixel_format',
             'yuv420p10le', '-video_size', '3840x2160', '-framerate', '30', '-i', str(raw),
             '-c:v', 'ffv1', '-color_range', 'tv', '-color_primaries', 'bt709',
             '-color_trc', 'bt709', '-colorspace', 'bt709', str(source)])
        report['streaming_runs'] = []
        for index in range(args.repeat):
            for mode in (['gpu', 'cpu'] if index % 2 == 0 else ['cpu', 'gpu']):
                encoded = work / f'stream-{mode}-{index}.mp4'
                elapsed = transcode(ffmpeg, binary, source, encoded, mode, args.frames)
                probe = json.loads(subprocess.check_output([ffprobe, '-v', 'error', '-count_frames',
                    '-show_streams', '-of', 'json', str(encoded)]))['streams'][0]
                if (probe.get('codec_name'), probe.get('pix_fmt'), probe.get('width'), probe.get('height'),
                    probe.get('nb_read_frames')) != ('hevc', 'yuv420p10le', 1920, 1080, str(args.frames)):
                    raise RuntimeError(f'Streaming output failed validation: {mode}')
                report['streaming_runs'].append({'mode': mode, 'iteration': index, 'wall_seconds': elapsed})
                print(f'stream {mode} {index}: {elapsed:.3f}s', flush=True)
        # Compare actual raw filtered frames. This reports differences, not archival equivalence.
        result = subprocess.run([ffmpeg, '-hide_banner', '-nostdin', '-f', 'rawvideo', '-pixel_format',
            'yuv420p10le', '-video_size', '1920x1080', '-i', str(Path(temporary) / 'cpu.yuv'),
            '-f', 'rawvideo', '-pixel_format', 'yuv420p10le', '-video_size', '1920x1080',
            '-i', str(Path(temporary) / 'gpu.yuv'), '-lavfi', 'ssim', '-f', 'null', '-'],
            capture_output=True, text=True, check=True)
        (work / 'raw-ssim.log').write_text(result.stderr)
        report['ssim'] = next(line for line in reversed(result.stderr.splitlines()) if 'SSIM Y:' in line)
    import statistics
    report['medians'] = {mode: {key: statistics.median(r[key] for r in report['runs'] if r['mode'] == mode)
        for key in ['filter_wall_seconds', 'encode_wall_seconds', 'staged_total_seconds']} for mode in ['cpu', 'gpu']}
    report['streaming_medians'] = {mode: statistics.median(r['wall_seconds'] for r in report['streaming_runs'] if r['mode'] == mode) for mode in ['cpu', 'gpu']}
    report['streaming_speedup'] = report['streaming_medians']['cpu'] / report['streaming_medians']['gpu']
    report['filter_speedup'] = report['medians']['cpu']['filter_wall_seconds'] / report['medians']['gpu']['filter_wall_seconds']
    report['staged_total_speedup'] = report['medians']['cpu']['staged_total_seconds'] / report['medians']['gpu']['staged_total_seconds']
    (work / 'report.json').write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps(report['medians'], indent=2))
    print(report['ssim'])

if __name__ == '__main__':
    main()
