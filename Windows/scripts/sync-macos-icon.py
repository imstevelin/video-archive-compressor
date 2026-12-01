#!/usr/bin/env python3
"""Export the compiled macOS icon to Windows PNG/ICO using native macOS tools.

Usage: python3 Windows/scripts/sync-macos-icon.py /path/to/影片歸檔壓縮器.app
The committed App.ico is reused by the EXE, WinUI title/taskbar, MSI and shortcut.
"""
import argparse
from pathlib import Path
import struct
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('app', type=Path)
args = parser.parse_args()
source = args.app / 'Contents/Resources/DISK.icns'
if not source.is_file():
    parser.error(f'Missing compiled macOS icon: {source}')
target = Path(__file__).resolve().parents[1] / 'App'
sizes = [16, 20, 24, 32, 40, 48, 64, 96, 128, 256]

def run(*command):
    subprocess.run(command, check=True, capture_output=True)

with tempfile.TemporaryDirectory(prefix='archive-icon-') as folder:
    work = Path(folder)
    iconset = work / 'Mac.iconset'
    run('iconutil', '-c', 'iconset', '-o', str(iconset), str(source))
    choices = list(iconset.glob('*.png'))
    def pixels(path):
        result = subprocess.check_output(['sips', '-g', 'pixelWidth', str(path)], text=True)
        return int(result.rsplit(':', 1)[1].strip())
    largest = max(choices, key=pixels)
    canonical = target / 'AppIcon.png'
    # ICO consumers do not consistently color-manage icons; export an sRGB raster.
    run('sips', '-m', '/System/Library/ColorSync/Profiles/sRGB Profile.icc', str(largest), '--out', str(canonical))
    payloads = []
    for size in sizes:
        image = work / f'{size}.png'
        run('sips', '-z', str(size), str(size), str(canonical), '--out', str(image))
        payloads.append(image.read_bytes())
    offset = 6 + 16 * len(sizes)
    entries = []
    for size, payload in zip(sizes, payloads):
        entries.append(struct.pack('<BBBBHHII', size if size < 256 else 0,
            size if size < 256 else 0, 0, 0, 1, 32, len(payload), offset))
        offset += len(payload)
    icon = struct.pack('<HHH', 0, 1, len(sizes)) + b''.join(entries) + b''.join(payloads)
    (target / 'App.ico').write_bytes(icon)
print(f'Updated App.ico from {source}; {len(sizes)} PNG frames, 16–256 px.')
