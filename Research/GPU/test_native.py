#!/usr/bin/env python3
"""Metal filter behavior, AVFrame lifetime, timestamps and process control."""
from array import array
import json
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

ffmpeg, ffprobe = sys.argv[1:3]
with tempfile.TemporaryDirectory(prefix='vac-metal-native-check-') as folder:
    work = Path(folder)
    # Frame pool/reference lifetimes: each plane/frame has a distinct constant value.
    for bits, width, height in [(8,14,10),(10,10,6)]:
        samples = [value for frame in range(24) for value in
            [32+frame]*256+[80+frame]*64+[180+frame]*64]
        raw = bytes(samples) if bits==8 else array('H', samples).tobytes()
        fmt = 'yuv420p' if bits==8 else 'yuv420p10le'
        result = subprocess.run([ffmpeg,'-v','error','-nostdin','-f','rawvideo','-pixel_format',fmt,
            '-video_size','16x16','-framerate','30','-i','pipe:0','-vf',f'metal_scale=w={width}:h={height}',
            '-pix_fmt',fmt,'-f','rawvideo','pipe:1'],input=raw,capture_output=True,check=True)
        expected = [value for frame in range(24) for value in [32+frame]*(width*height)+
            [80+frame]*(width*height//4)+[180+frame]*(width*height//4)]
        expected = bytes(expected) if bits==8 else array('H',expected).tobytes()
        assert result.stdout == expected, f'{bits}-bit plane/frame/stride corruption'
    vfr = work/'vfr.mkv'; output = work/'vfr-output.mkv'
    subprocess.run([ffmpeg,'-v','error','-nostdin','-f','lavfi','-i','testsrc2=size=64x64:rate=30',
        '-t','1','-vf',"select='eq(mod(n,3),0)+eq(mod(n,7),0)'",'-fps_mode','passthrough',
        '-c:v','ffv1',str(vfr)],check=True)
    subprocess.run([ffmpeg,'-v','error','-nostdin','-i',str(vfr),'-vf','metal_scale=w=32:h=32',
        '-fps_mode','passthrough','-c:v','libx265','-preset','ultrafast','-x265-params','log-level=error',str(output)],
        stderr=subprocess.DEVNULL,check=True)
    def timestamps(file):
        data=json.loads(subprocess.check_output([ffprobe,'-v','error','-select_streams','v:0','-show_frames',
            '-show_entries','frame=best_effort_timestamp_time','-of','json',str(file)]))
        return [float(f['best_effort_timestamp_time']) for f in data['frames']]
    assert timestamps(vfr)==timestamps(output), 'VFR timestamps changed'
    # A native GPU command must not deadlock after SIGSTOP/SIGCONT.
    paused = work/'paused.mkv'
    with (work/'pause.log').open('wb') as log:
        process=subprocess.Popen([ffmpeg,'-v','error','-nostdin','-stream_loop','9','-readrate','4','-i',str(vfr),
            '-vf','metal_scale=w=32:h=32','-fps_mode','passthrough','-c:v','libx265','-preset','fast',
            '-x265-params','log-level=error',str(paused)],stderr=log)
        try:
            time.sleep(.2)
            assert process.poll() is None
            process.send_signal(signal.SIGSTOP)
            time.sleep(.1)
            state=subprocess.check_output(['ps','-o','stat=','-p',str(process.pid)],text=True).strip()
            assert 'T' in state, 'FFmpeg did not pause'
            process.send_signal(signal.SIGCONT)
            assert process.wait(timeout=20)==0, 'Resume failed'
        finally:
            if process.poll() is None: process.send_signal(signal.SIGCONT); process.terminate(); process.wait()
    with (work/'cancel.log').open('wb') as log:
        process=subprocess.Popen([ffmpeg,'-v','error','-nostdin','-stream_loop','-1','-i',str(vfr),
            '-vf','metal_scale=w=32:h=32','-c:v','libx265','-preset','fast','-x265-params','log-level=error',
            str(work/'cancel.mkv')],stderr=log)
        try:
            time.sleep(.4); assert process.poll() is None
            process.send_signal(signal.SIGINT)
            assert process.wait(timeout=20)!=0, 'Cancellation reported success'
        finally:
            if process.poll() is None: process.terminate(); process.wait()
print('PASS: planar 8/10-bit, 24-frame lifetime/order, even unaligned dimensions, VFR PTS, pause/resume, cancellation')
