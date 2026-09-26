#!/usr/bin/env python3
"""Run the experimental pipeline on narrowly validated SDR CFR clips."""
import argparse
from contextlib import ExitStack
import json
from pathlib import Path
import shutil
import subprocess
import time


def transcode(ffmpeg, metal, source, output, mode, frames, buffers=None):
    processes = []
    start = time.perf_counter()
    with ExitStack() as stack:
        def launch(command, stdin=None, suffix=''):
            log = stack.enter_context(Path(str(output) + suffix + '.log').open('wb'))
            process = subprocess.Popen(command, stdin=stdin, stdout=subprocess.PIPE, stderr=log)
            processes.append(process)
            if stdin is not None:
                stdin.close()
            return process
        try:
            decoder = [ffmpeg, '-v', 'error', '-nostdin', '-hwaccel', 'none', '-noautorotate',
                '-i', str(source), '-map', '0:v:0', '-an', '-frames:v', str(frames)]
            if mode == 'cpu':
                decoder += ['-vf', 'scale=1920:1080:flags=lanczos+accurate_rnd+full_chroma_int']
            first = launch(decoder + ['-pix_fmt', 'yuv420p10le', '-f', 'rawvideo', 'pipe:1'], suffix='-decode')
            if mode == 'gpu':
                command = [str(metal), '3840', '2160', '1920', '1080']
                if buffers is not None:
                    command += ['--buffers', str(buffers)]
                first = launch(command, first.stdout, '-metal')
            last = launch([ffmpeg, '-v', 'info', '-nostdin', '-n', '-f', 'rawvideo',
                '-pixel_format', 'yuv420p10le', '-video_size', '1920x1080', '-framerate', '30',
                '-i', 'pipe:0', '-an', '-c:v', 'libx265', '-preset', 'fast', '-crf', '24',
                '-pix_fmt', 'yuv420p10le', '-x265-params',
                'colorprim=bt709:transfer=bt709:colormatrix=bt709:range=limited',
                '-color_range', 'tv', '-color_primaries', 'bt709', '-color_trc', 'bt709',
                '-colorspace', 'bt709', '-tag:v', 'hvc1', str(output)], first.stdout, '-encode')
            last.stdout.close()
            # Wait downstream first: an encoder failure closes the pipe and propagates upstream.
            statuses = [process.wait() for process in reversed(processes)]
            if any(status != 0 for status in statuses):
                raise RuntimeError(f'Pipeline failed: exit statuses {statuses}; inspect output logs')
        finally:
            for process in processes:
                if process.poll() is None:
                    process.terminate()
            for process in processes:
                process.wait()
    return time.perf_counter() - start


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('input', type=Path)
    p.add_argument('output', type=Path)
    p.add_argument('--metal', type=Path, required=True)
    p.add_argument('--frames', type=int, default=60)
    p.add_argument('--buffers', type=int, choices=[1, 2, 3], default=3)
    a = p.parse_args()
    ffmpeg, ffprobe = shutil.which('ffmpeg'), shutil.which('ffprobe')
    if not ffmpeg or not ffprobe or not a.metal.is_file() or not 1 <= a.frames <= 600:
        p.error('Requires ffmpeg, ffprobe, compiled Metal helper, frames 1..600')
    if a.output.exists() or a.input.resolve() == a.output.resolve():
        p.error('Output must be a new path')
    probe = json.loads(subprocess.check_output([ffprobe, '-v', 'error', '-select_streams', 'v:0',
        '-read_intervals', f'%+#{a.frames+1}', '-show_streams', '-show_frames', '-of', 'json', str(a.input)]))
    stream = probe['streams'][0]
    # This pipe carries no PTS, audio, HDR metadata, rotation or sample-aspect information.
    if (stream.get('width'), stream.get('height')) != (3840, 2160) or stream.get('pix_fmt') not in ['yuv420p', 'yuv420p10le']:
        p.error('Research input must be 3840x2160 planar 4:2:0 8/10-bit')
    if any(stream.get(key) != value for key, value in {
        'color_space': 'bt709', 'color_transfer': 'bt709', 'color_primaries': 'bt709',
        'color_range': 'tv', 'sample_aspect_ratio': '1:1', 'field_order': 'progressive'}.items()):
        p.error('Only explicitly tagged limited-range progressive SDR BT.709 square pixels are supported')
    if stream.get('side_data_list'):
        p.error('Stream side data (rotation/HDR/etc.) is unsupported')
    timestamps = [float(frame['best_effort_timestamp_time']) for frame in probe['frames'] if 'best_effort_timestamp_time' in frame]
    if len(timestamps) != len(probe['frames']) or len(timestamps) < a.frames or any(abs(b-a-1/30) > 0.00001 for a,b in zip(timestamps, timestamps[1:])):
        p.error('Requires verified 30fps CFR timestamps and enough frames')
    elapsed = transcode(ffmpeg, a.metal.resolve(), a.input.resolve(), a.output.resolve(), 'gpu', a.frames, buffers=a.buffers)
    print(json.dumps({'wall_seconds': elapsed, 'scope': 'video-only research excerpt; audio/metadata omitted'}))

if __name__ == '__main__':
    main()
