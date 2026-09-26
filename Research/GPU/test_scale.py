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
# Exercise buffer reuse, plane separation, and ordered output beyond the pool size.
frames = b''.join(array('H', [40+i]*256 + [300+i]*64 + [700+i]*64).tobytes() for i in range(24))
expected = b''.join(array('H', [40+i]*64 + [300+i]*16 + [700+i]*16).tobytes() for i in range(24))
for buffers in [1, 2, 3]:
    result = subprocess.run([binary, '16', '16', '8', '8', '--buffers', str(buffers)],
                            input=frames, capture_output=True, check=True)
    assert result.stdout == expected, f'Buffer depth {buffers} corrupted frame order or pixels'
    assert json.loads(result.stderr)['frames'] == 24
# Broken downstream pipe must fail rather than hang or claim success.
process = subprocess.Popen([binary, '16', '16', '8', '8'], stdin=subprocess.PIPE,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
process.stdout.close()
process.stdin.write(pixels)
process.stdin.close()
assert process.wait(timeout=10) != 0
assert b'Raw output failed' in process.stderr.read()
print('PASS: identity, constant planes, truncated frame, alignment, pool reuse/order (depths 1/2/3), broken pipe')
