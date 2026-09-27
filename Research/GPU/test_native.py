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
    for bits, width, height, source_fmt, chroma in [(8,14,10,"yuv420p",420),(10,10,6,"yuv420p10le",420),(10,14,10,"yuv422p10le",420),(10,14,10,"yuv422p10le",422),(8,10,6,"yuvj420p",420)]:
        chroma_samples = 128 if "422" in source_fmt else 64
        samples = [value for frame in range(24) for value in
            [32+frame]*256+[80+frame]*chroma_samples+[180+frame]*chroma_samples]
        raw = bytes(samples) if bits==8 else array('H', samples).tobytes()
        fmt = 'yuv422p10le' if chroma==422 else ('yuv420p' if bits==8 else 'yuv420p10le')
        result = subprocess.run([ffmpeg,'-v','error','-nostdin','-noauto_conversion_filters','-f','rawvideo','-pixel_format',source_fmt,
            '-video_size','16x16','-framerate','30','-i','pipe:0','-vf',f'metal_scale=w={width}:h={height}:out_chroma={chroma}',
            '-pix_fmt',fmt,'-f','rawvideo','pipe:1'],input=raw,capture_output=True,check=True)
        expected = [value for frame in range(24) for value in [32+frame]*(width*height)+
            [80+frame]*(width*height//(2 if chroma==422 else 4))+[180+frame]*(width*height//(2 if chroma==422 else 4))]
        expected = bytes(expected) if bits==8 else array('H',expected).tobytes()
        assert result.stdout == expected, f'{bits}-bit plane/frame/stride corruption'
    # FFV1 gives padded decoder strides. Shared-page and copied input must match
    # exactly, including a short EOF burst smaller than the in-flight queue.
    for frames in [1,2,24]:
        padded = work/f'padded-{frames}.mkv'
        subprocess.run([ffmpeg,'-v','error','-nostdin','-f','lavfi','-i','testsrc2=size=18x22:rate=30',
            '-frames:v',str(frames),'-pix_fmt','yuv420p10le','-c:v','ffv1',str(padded)],check=True)
        rendered=[]
        for shared in [0,1]:
            rendered.append(subprocess.check_output([ffmpeg,'-v','error','-nostdin','-noauto_conversion_filters',
                '-i',str(padded),'-vf',f'metal_scale=w=10:h=14:queue=3:zero_copy={shared}',
                '-pix_fmt','yuv420p10le','-f','rawvideo','pipe:1']))
        assert rendered[0] == rendered[1] and len(rendered[0])==frames*10*14*3, 'Padded stride/EOF/shared-page corruption'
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
print('PASS: native 422/420, shared/copy padded strides and short EOF, planar 8/10-bit, 24-frame lifetime/order, even unaligned dimensions, VFR PTS, pause/resume, cancellation')
