#!/usr/bin/env python3
"""Encode/decode using a relocated App with Homebrew access denied."""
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
    tools = copied / 'Contents/Resources/Tools'
    environment = {'PATH': '/usr/bin:/bin', 'HOME': str(work), 'TMPDIR': str(work)}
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
    print(json.dumps({'relocated_app': True, 'homebrew_access': 'denied', 'encoders': results, 'webp': 'passed'}, indent=2))
