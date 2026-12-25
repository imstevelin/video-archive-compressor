#!/usr/bin/env python3
"""Read-only release hygiene checks. Run from any directory; no dependencies."""
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import sys
import xml.etree.ElementTree as ET

root = Path(__file__).resolve().parents[1]
errors = []


def require(condition, message):
    if not condition:
        errors.append(message)


def read(path):
    return (root / path).read_text(encoding='utf-8-sig')


version = read('VERSION').strip()
require(bool(re.fullmatch(r'\d+\.\d+\.\d+', version)), 'VERSION must contain three numeric components')
name = '媒體專案壓縮工具'
plist = plistlib.loads((root / 'macOS/Support/Info.plist').read_bytes())
require(plist['CFBundleName'] == plist['CFBundleExecutable'] == name, 'macOS product name mismatch')
require(plist['CFBundleIdentifier'] == 'local.videotools.archive-compressor', 'macOS update identity changed')
require(ET.fromstring(read('Windows/App/App.csproj')).findtext('./PropertyGroup/Product') == name, 'Windows EXE product name mismatch')
installer = ET.fromstring(read('Windows/Installer/Package.wxs'))
package = next(iter(installer))
require(package.attrib['Name'] == name, 'MSI product name mismatch')
require(package.attrib['UpgradeCode'] == 'A49C924D-50E5-4157-8E97-F337FEE7825A', 'Windows upgrade identity changed')
for path in ['README.md', 'macOS/README.md', 'Windows/README.md', 'AGENTS.md']:
    require(name in read(path).splitlines()[0], f'{path}: missing current product name')
    for link in re.findall(r'\]\(([^)]+)\)', read(path)):
        if not re.match(r'[a-z]+:', link) and not link.startswith(('#', '/')):
            require((root / path).parent.joinpath(link.split('#')[0]).exists(), f'{path}: broken link {link}')
tracked = subprocess.check_output(['git', 'ls-files', '-z'], cwd=root).decode().split('\0')
instruction_files = sorted(
    path for path in tracked
    if Path(path).name.casefold() in {'agent.md', 'agents.md'} and (root / path).is_file()
)
require(instruction_files == ['AGENTS.md'], 'Use only the root AGENTS.md for project instructions')
for path in filter(None, tracked):
    require(not any(part in {'dist', '.build', 'bin', 'obj', '__pycache__', '.DS_Store'} for part in Path(path).parts), f'Generated file tracked: {path}')
    if Path(path).suffix in {'.swift', '.cs', '.plist', '.wxs', '.ps1', '.md', '.sh', '.csproj'} and (root / path).exists():
        text = read(path)
        if path == 'Windows/Tests/upgrade-smoke.ps1':
            # The upgrade test must recognize the actual v1.7.1 shortcut.
            text = text.replace("$oldName = '智慧影音封存壓縮器'", '', 1)
        for obsolete in ['智慧影音封存壓縮器', '影片歸檔壓縮器', '智慧影音封存報告']:
            require(obsolete not in text, f'{path}: obsolete product text {obsolete}')
for path in ['macOS/Sources/VideoArchiveCompressor/AboutView.swift', 'Windows/App/MainWindow.About.cs']:
    require('權杖' not in read(path), f'{path}: developer authentication text in About')
    require('照片' in read(path), f'{path}: photo support missing in About')
# Verify the actual ICO directory, sizes and PNG headers, not just its filename.
ico = (root / 'Windows/App/App.ico').read_bytes()
reserved, kind, count = struct.unpack_from('<HHH', ico)
require((reserved, kind, count) == (0, 1, 10), 'Windows ICO must contain ten icon frames')
actual = []
for i in range(count):
    w, h, _, _, planes, bits, length, offset = struct.unpack_from('<BBBBHHII', ico, 6 + 16*i)
    w, h = w or 256, h or 256
    actual.append(w)
    payload = ico[offset:offset+length]
    require(w == h and planes == 1 and bits == 32 and len(payload) == length, f'Invalid ICO frame {w}')
    require(payload[:8] == b'\x89PNG\r\n\x1a\n' and struct.unpack_from('>II', payload, 16) == (w, h), f'Invalid PNG payload {w}')
require(actual == [16, 20, 24, 32, 40, 48, 64, 96, 128, 256], 'Unexpected Windows icon sizes')
if errors:
    print('\n'.join('FAIL: ' + error for error in errors), file=sys.stderr)
    sys.exit(1)
print(f'PASS project hygiene: version {version}, product identity, documentation, tracked files and ICO frames')
