#!/usr/bin/env python3
"""Encode/decode using a relocated App with Homebrew access denied."""
import ctypes
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

app = Path(sys.argv[1]).resolve()
profile = '(version 1)(allow default)(deny file-read* (subpath "/opt/homebrew") (subpath "/usr/local"))'
with tempfile.TemporaryDirectory(prefix='portable-media-') as temporary:
    work = Path(temporary)
    copied = work / 'Moved App.app'
    shutil.copytree(app, copied)
    pairing = ctypes.CDLL(str(copied / 'Contents/Frameworks/libarchive_pairing.dylib'))
    for symbol in ('archive_pair_start', 'archive_pair_finish', 'archive_pair_drop', 'archive_pair_verify'):
        getattr(pairing, symbol)
    tools = copied / 'Contents/Resources/Tools'
    environment = {'PATH': '/usr/bin:/bin', 'HOME': str(work), 'TMPDIR': str(work),
                   'RAWLER_LIBJXL': str(tools / 'lib/libjxl.0.11.dylib')}
    def run(name, arguments):
        result = subprocess.run(['/usr/bin/sandbox-exec', '-p', profile, str(tools / name), *arguments],
                                env=environment, capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError(f'{name}: {result.stderr}')
        return result.stdout
    results = []
    for encoder in ['libx264', 'libx265', 'libsvtav1']:
        target = work / f'{encoder}.mkv'
        args = ['-hide_banner', '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=128x128:rate=24',
                '-t', '0.25', '-c:v', encoder, '-threads', '2']
        if encoder == 'libx265':
            args += ['-pix_fmt', 'yuv420p10le', '-x265-params', 'pools=1:frame-threads=1']
        if encoder == 'libsvtav1':
            args += ['-preset', '12', '-svtav1-params', 'lp=2']
        run('ffmpeg', args + [str(target)])
        probe = json.loads(run('ffprobe', ['-v', 'error', '-show_streams', '-of', 'json', str(target)]))
        run('ffmpeg', ['-v', 'error', '-i', str(target), '-f', 'null', '-'])
        results.append({'encoder': encoder, 'codec': probe['streams'][0]['codec_name'], 'pixel_format': probe['streams'][0]['pix_fmt']})
    for encoder, suffix in [('aac', 'm4a'), ('libopus', 'ogg'), ('wavpack', 'wv')]:
        target = work / f'audio.{suffix}'
        run('ffmpeg', ['-v', 'error', '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000', '-t', '0.25', '-c:a', encoder, str(target)])
        run('ffprobe', ['-v', 'error', '-show_streams', '-of', 'json', str(target)])
        run('ffmpeg', ['-v', 'error', '-i', str(target), '-f', 'null', '-'])
        results.append({'encoder': encoder, 'decoded': True})
    image = work / 'source.png'
    run('ffmpeg', ['-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=128x128', '-frames:v', '1', str(image)])
    run('cwebp', ['-quiet', str(image), '-o', str(work / 'output.webp')])
    fixture = Path(__file__).resolve().parents[2] / 'Tests/Fixtures/synthetic-bayer.dng'
    raw = work / 'raw.dng'
    shutil.copy2(fixture, raw)
    dng_results = []
    for distance in ['0.2', '0.5', '1.0']:
        dng = work / f'dng-{distance}.dng'
        run('dnglab', ['convert', '--compression', 'jxl', '--jxl-distance', distance, '--embed-raw', 'false',
                       '--dng-preview', 'false', '--dng-thumbnail', 'false', str(raw), str(dng)])
        checksum = run('dnglab', ['analyze', '--raw-checksum', str(dng)]).strip()
        assert len(checksum) == 32
        info = json.loads(run('exiftool', ['-j', '-n', '-DNGVersion', '-Compression', str(dng)]))[0]
        assert info['DNGVersion'] == '1 7 1 0' and info['Compression'] == 52546
        dng_results.append({'distance': distance, 'decoded': True})
    rendered = work / 'rendered.ppm'
    run('dnglab', ['process-raw', '--color-space', 'srgb', '--denoise-luma', '0', '--denoise-chroma', '0',
                   '--sharpen', '0', str(raw), str(rendered)])
    reference = work / 'oriented.png'
    run('ffmpeg', ['-v', 'error', '-noautorotate', '-i', str(rendered), '-vf', 'transpose=1',
                   '-frames:v', '1', '-pix_fmt', 'rgb48be', str(reference)])
    def pixel_hash(path):
        return run('ffmpeg', ['-v', 'error', '-noautorotate', '-i', str(path), '-frames:v', '1',
                             '-pix_fmt', 'rgb48le', '-c:v', 'rawvideo', '-threads', '1', '-f', 'hash', '-']).strip()
    raw_results = []
    for distance in ['0', '1']:
        encoded = work / f'raw-{distance}.jxl'
        decoded = work / f'decoded-{distance}.ppm'
        run('cjxl', [str(reference), str(encoded), '--distance', distance, '--effort', '7', '--container=1'])
        run('exiftool', ['-overwrite_original', '-TagsFromFile', str(raw), '-Make', '-Model', '-GPS:all',
                         '-DateTimeOriginal', '-Orientation#=1', str(encoded)])
        tags = json.loads(run('exiftool', ['-j', '-n', '-Make', '-Orientation', '-GPSLatitude', str(encoded)]))[0]
        assert tags['Make'] == 'Archive Test' and tags['Orientation'] == 1 and tags['GPSLatitude'] == 25
        run('djxl', [str(encoded), str(decoded), '--bits_per_sample=16'])
        if distance == '0':
            assert pixel_hash(reference) == pixel_hash(decoded)
        raw_results.append({'distance': distance, 'decoded': True, 'bytes': encoded.stat().st_size})
    print(json.dumps({'relocated_app' : True, 'homebrew_access': 'denied', 'pairing_library': 'loaded', 'encoders': results, 'webp': 'passed', 'raw_dng': dng_results, 'raw_jxl': raw_results}, indent=2))
