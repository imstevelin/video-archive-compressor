#!/usr/bin/env python3
"""Bundle the complete media runtime; fail on unresolved external dependencies."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('app', type=Path)
args = parser.parse_args()
app = args.app.resolve()
tools = app / 'Contents/Resources/Tools'
licenses = app / 'Contents/Resources/Media-Licenses'
# Rebuild owned runtime directories to avoid stale helpers from earlier builds.
for folder in (tools, licenses):
    if folder.exists():
        shutil.rmtree(folder)
    folder.mkdir(parents=True)
libs = tools / 'lib'
libs.mkdir()

def output(*command):
    return subprocess.check_output(command, text=True)

def run(*command):
    subprocess.run(command, check=True, stdout=subprocess.DEVNULL)

def locate(name):
    if name in ('ffmpeg', 'ffprobe', 'cwebp') and os.environ.get('MEDIA_TOOLS_DIRECTORY'):
        path = Path(os.environ['MEDIA_TOOLS_DIRECTORY']) / name
        if not path.is_file():
            raise SystemExit(f'Missing verified media helper: {path}')
        return path.resolve()
    raw_directory = Path(os.environ.get('RAW_TOOLS_DIRECTORY', str(Path(__file__).resolve().parents[2] / 'dist/raw-tools/bin')))
    candidate = raw_directory / name
    path = str(candidate) if candidate.is_file() else shutil.which(name)
    if not path:
        raise SystemExit(f'Build tool missing: {name}. Install it on the build machine before packaging.')
    return Path(path).resolve()

sources = {'ffmpeg': locate('ffmpeg'), 'ffprobe': locate('ffprobe'), 'cwebp': locate('cwebp'),
           'dnglab': locate('dnglab'), 'cjxl': locate('cjxl'), 'djxl': locate('djxl')}
queue = []
for name, source in sources.items():
    target = tools / name
    shutil.copy2(source, target)
    target.chmod(0o755)
    queue.append((source, target))
# DNGLab loads libjxl at runtime, so include it even if no Mach-O entry references it.
raw_root = Path(__file__).resolve().parents[2] / 'dist/raw-tools'
jxl_library = (raw_root / 'libjxl-build/lib/libjxl.0.11.dylib').resolve(strict=True)
jxl_target = libs / 'libjxl.0.11.dylib'
shutil.copy2(jxl_library, jxl_target)
run('install_name_tool', '-id', '@rpath/libjxl.0.11.dylib', str(jxl_target))
queue.append((jxl_library, jxl_target))
seen = {jxl_target.name: jxl_library}
packaged = []
minimum = (14, 0)
formula_roots = set()
while queue:
    original, target = queue.pop(0)
    packaged.append(target)
    build = output('vtool', '-show-build', str(original))
    for version in re.findall(r'minos\s+([\d.]+)', build):
        minimum = max(minimum, tuple(map(int, version.split('.'))))
    # Homebrew retains each dependency's license and build formula in its keg.
    for parent in original.parents:
        if (parent / 'INSTALL_RECEIPT.json').exists():
            formula_roots.add(parent)
            break
    identity = output('otool', '-D', str(original)).splitlines()[1:]
    dependencies = output('otool', '-L', str(original)).splitlines()[1:]
    for line in dependencies:
        dependency = line.strip().split(' (')[0]
        if dependency.startswith(('/System/', '/usr/lib/')) or dependency in identity:
            continue
        if dependency.startswith('@loader_path/'):
            path = original.parent / dependency.removeprefix('@loader_path/')
        elif dependency.startswith('@rpath/'):
            load_commands = output('otool', '-l', str(original))
            rpaths = re.findall(r'cmd LC_RPATH\s+cmdsize \d+\s+path (.*?) \(offset', load_commands)
            candidates = [Path(p.replace('@loader_path', str(original.parent))) / dependency.removeprefix('@rpath/') for p in rpaths]
            path = next((p for p in candidates if p.exists()), None)
            if path is None:
                raise SystemExit(f'Unresolved dependency: {original}: {dependency}')
        elif dependency.startswith('/'):
            path = Path(dependency)
        else:
            raise SystemExit(f'Unresolved dependency: {original}: {dependency}')
        path = path.resolve(strict=True)
        destination = libs / path.name
        if path.name not in seen:
            seen[path.name] = path
            shutil.copy2(path, destination)
            destination.chmod(0o755)
            run('install_name_tool', '-id', '@rpath/' + path.name, str(destination))
            queue.append((path, destination))
        elif seen[path.name] != path:
            raise SystemExit(f'Dylib basename collision: {path.name}')
        relocated = '@loader_path/' + ('' if target.parent == libs else 'lib/') + path.name
        run('install_name_tool', '-change', dependency, relocated, str(target))
    # Remove build-machine search paths, including ones no longer in use.
    for rpath in re.findall(r'cmd LC_RPATH\s+cmdsize \d+\s+path (.*?) \(offset', output('otool', '-l', str(target))):
        if rpath.startswith('/') and not rpath.startswith(('/System/', '/usr/lib/')):
            run('install_name_tool', '-delete_rpath', rpath, str(target))

for target in packaged:
    identities = output('otool', '-D', str(target)).splitlines()[1:]
    for line in output('otool', '-L', str(target)).splitlines()[1:]:
        dependency = line.strip().split(' (')[0]
        if dependency in identities or dependency.startswith(('/System/', '/usr/lib/')):
            continue
        if not dependency.startswith('@loader_path/') or not (target.parent / dependency.removeprefix('@loader_path/')).exists():
            raise SystemExit(f'Non-portable dependency: {target}: {dependency}')
    run('codesign', '--force', '--sign', '-', str(target))

# ExifTool is a Perl program and must retain its modules next to the executable.
exiftool = locate('exiftool')
shutil.copy2(exiftool, tools / 'exiftool')
shutil.copytree(exiftool.parent / 'lib', tools / 'exiftool-lib')
# The launcher normally searches <executable>/lib. Keep that directory for Mach-O
# libraries too, merging only the Perl module tree to avoid clobbering dylibs.
for module in (tools / 'exiftool-lib').iterdir():
    shutil.move(str(module), str(libs / module.name))
(tools / 'exiftool-lib').rmdir()
for name, source_dir, license_name in [
    ('dnglab', raw_root / 'dnglab-source', 'LICENSE'),
    ('jpeg-xl', raw_root / 'libjxl-source', 'LICENSE'),
    ('exiftool', exiftool.parent, 'README')]:
    target_dir = licenses / name
    target_dir.mkdir()
    shutil.copy2(source_dir / license_name, target_dir / license_name)
    if name == 'jpeg-xl':
        shutil.copy2(source_dir / 'AUTHORS', target_dir / 'AUTHORS')
for name, relative in [
    ('brotli', 'brotli/LICENSE'), ('highway', 'highway/LICENSE'),
    ('libpng', 'libpng/LICENSE'), ('zlib', 'zlib/LICENSE'), ('skcms', 'skcms/LICENSE')]:
    path = raw_root / 'libjxl-source/third_party' / relative
    shutil.copy2(path, licenses / 'jpeg-xl' / ('LICENSE.' + name))
if os.environ.get('MEDIA_TOOLS_DIRECTORY'):
    previous_licenses = Path(os.environ['MEDIA_TOOLS_DIRECTORY']).parent / 'Media-Licenses'
    if not previous_licenses.is_dir():
        raise SystemExit('Verified media runtime must include its Media-Licenses directory.')
    shutil.copytree(previous_licenses, licenses / 'media-base')
shutil.copy2(raw_root.parents[1] / 'RAW-RUNTIME.json', licenses / 'RAW-RUNTIME.json')

for keg in sorted(formula_roots):
    destination = licenses / f'{keg.parent.name}-{keg.name}'
    destination.mkdir()
    for entry in keg.iterdir():
        if entry.is_file() and re.match(r'(?i)(copying|license|copyright|notice)', entry.name):
            shutil.copy2(entry, destination / entry.name)
    if (keg / '.brew').exists():
        shutil.copytree(keg / '.brew', destination / 'build-formula')

# Do not advertise an OS version older than any bundled native dependency.
plist = app / 'Contents/Info.plist'
info = plistlib.loads(plist.read_bytes())
minimum = max(minimum, tuple(map(int, info['LSMinimumSystemVersion'].split('.'))))
info['LSMinimumSystemVersion'] = '.'.join(map(str, minimum))
plist.write_bytes(plistlib.dumps(info))
(licenses / 'runtime.json').write_text(json.dumps({
    'minimum_macos': info['LSMinimumSystemVersion'],
    'architecture': output('uname', '-m').strip(),
    'ffmpeg_version_and_configuration': output(str(tools / 'ffmpeg'), '-version'),
    'dependencies': {name: str(path) for name, path in seen.items()},
}, indent=2))
encoders = output(str(tools / 'ffmpeg'), '-hide_banner', '-encoders')
for encoder in ['libx264', 'libx265', 'libsvtav1', 'hevc_videotoolbox', 'aac', 'libopus', 'flac', 'alac', 'wavpack']:
    if not re.search(r'\s' + encoder + r'\s', encoders):
        raise SystemExit(f'Required encoder missing: {encoder}')
run(str(tools / 'ffprobe'), '-version')
run(str(tools / 'cwebp'), '-version')
run(str(tools / 'cjxl'), '--version')
run(str(tools / 'djxl'), '--version')
run(str(tools / 'dnglab'), '--version')
run(str(tools / 'exiftool'), '-ver')
print(f'Bundled {len(sources)} helpers and {len(seen)} libraries; minimum macOS {info["LSMinimumSystemVersion"]}.')
