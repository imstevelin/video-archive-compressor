#!/usr/bin/env python3
"""Small behavior checks for the compiled Metal scaler (requires a real GPU)."""
from array import array
import json
import subprocess
import sys

binary = sys.argv[1]
pixels = array('H', ((index * 71) % 1024 for index in range(16 * 16 * 3 // 2))).tobytes()
result = subprocess.run([binary, '16', '16', '16', '16'], input=pixels, capture_output=True, check=True)
assert result.stdout == pixels, 'Identity changed pixels or plane boundaries'
assert json.loads(result.stderr)['frames'] == 1
pixels = array('H', [64] * 256 + [512] * 64 + [940] * 64).tobytes()
result = subprocess.run([binary, '16', '16', '8', '8'], input=pixels, capture_output=True, check=True)
assert result.stdout == array('H', [64] * 64 + [512] * 16 + [940] * 16).tobytes()
result = subprocess.run([binary, '16', '16', '8', '8'], input=pixels[:-1], capture_output=True)
assert result.returncode != 0 and not result.stdout and b'Truncated' in result.stderr
result = subprocess.run([binary, '6', '6', '4', '4'], input=b'', capture_output=True)
assert result.returncode != 0
print('PASS: identity, constant planes, truncated-frame rejection, invalid alignment rejection')
