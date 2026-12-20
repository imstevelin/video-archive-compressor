#!/usr/bin/env python3
"""Export the macOS artwork to a Windows-sized multi-resolution ICO.

Usage: python3 Windows/scripts/sync-macos-icon.py /path/to/媒體專案壓縮工具.app
Uses macOS native tools; the committed ICO is shared by EXE, window, MSI and shortcut.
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
target = Path(__file__).resolve().parents[1] / 'App/App.ico'
sizes = [16, 20, 24, 32, 40, 48, 64, 96, 128, 256]


def run(*command):
    subprocess.run(command, check=True, capture_output=True)


with tempfile.TemporaryDirectory(prefix='archive-icon-') as folder:
    work = Path(folder)
    iconset = work / 'Mac.iconset'
    run('iconutil', '-c', 'iconset', '-o', str(iconset), str(source))

    def pixels(path):
        result = subprocess.check_output(['sips', '-g', 'pixelWidth', str(path)], text=True)
        return int(result.rsplit(':', 1)[1].strip())

    largest = max(iconset.glob('*.png'), key=pixels)
    # Find the opaque artwork, excluding the macOS outer shadow/safe area. Keep
    # the entire badge and a small Windows margin rather than clipping a fixed box.
    bounds = work / 'bounds.swift'
    bounds.write_text('''import AppKit
let bitmap = NSBitmapImageRep(data: try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))!
var left = bitmap.pixelsWide, top = bitmap.pixelsHigh, right = -1, bottom = -1
for y in 0..<bitmap.pixelsHigh {
    for x in 0..<bitmap.pixelsWide {
        if (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) >= 0.125 {
            left = min(left, x); right = max(right, x)
            top = min(top, y); bottom = max(bottom, y)
        }
    }
}
precondition(right >= left && bottom >= top, "Icon artwork is empty")
let side = min(min(bitmap.pixelsWide, bitmap.pixelsHigh), Int(ceil(Double(max(right-left+1, bottom-top+1)) / 0.96)))
let x = max(0, min(bitmap.pixelsWide-side, (left+right+1-side)/2))
let y = max(0, min(bitmap.pixelsHigh-side, (top+bottom+1-side)/2))
print(x, y, side)
''')
    x, y, side = subprocess.check_output(['swift', '-module-cache-path', str(work / 'module-cache'),
                                         str(bounds), str(largest)], text=True).split()
    canonical = work / 'Windows.png'
    run('sips', '-m', '/System/Library/ColorSync/Profiles/sRGB Profile.icc', str(largest), '--out', str(canonical))
    run('sips', '-c', side, side, '--cropOffset', y, x, str(canonical), '--out', str(canonical))
    payloads = []
    for size in sizes:
        image = work / f'{size}.png'
        run('sips', '-z', str(size), str(size), str(canonical), '--out', str(image))
        payloads.append(image.read_bytes())
    target.with_suffix('.png').write_bytes(payloads[sizes.index(256)])
    offset = 6 + 16 * len(sizes)
    entries = []
    for size, payload in zip(sizes, payloads):
        entries.append(struct.pack('<BBBBHHII', size if size < 256 else 0,
            size if size < 256 else 0, 0, 0, 1, 32, len(payload), offset))
        offset += len(payload)
    target.write_bytes(struct.pack('<HHH', 0, 1, len(sizes)) + b''.join(entries) + b''.join(payloads))
print(f'Updated {target.name}: artwork crop {side} px at ({x}, {y}); {len(sizes)} frames, 16–256 px.')
