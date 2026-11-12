#!/usr/bin/env python3
"""Synthetic lossless audio/channel checks; no physical AirPlay acceptance."""
from pathlib import Path
import json
import os
import shutil
import subprocess
import tempfile
from check_build import build_check

ROOT = Path(__file__).resolve().parents[1]
(ROOT / 'build').mkdir(exist_ok=True)
OUT = Path(tempfile.mkdtemp(prefix='lossless-audio-', dir=ROOT / 'build'))
FFMPEG = shutil.which('ffmpeg') or '/opt/homebrew/bin/ffmpeg'
FFPROBE = shutil.which('ffprobe') or '/opt/homebrew/bin/ffprobe'

def run(args, **kwargs):
    result = subprocess.run([str(a) for a in args], capture_output=True, **kwargs)
    if result.returncode:
        print(result.stdout.decode(errors='replace'), result.stderr.decode(errors='replace'))
        result.check_returncode()
    return result

for codec, extra in [('flac', []), ('truehd', ['-strict', '-2']), ('dca', ['-strict', '-2', '-b:a', '1536k'])]:
    name = 'dts' if codec == 'dca' else codec
    run([FFMPEG, '-v', 'error', '-n', '-f', 'lavfi', '-i', 'testsrc2=size=160x90:rate=24',
         '-f', 'lavfi', '-i', 'aevalsrc=0.05*sin(2*PI*220*t)|0.05*sin(2*PI*330*t)|0.05*sin(2*PI*440*t)|0.05*sin(2*PI*55*t)|0.05*sin(2*PI*550*t)|0.05*sin(2*PI*660*t):s=48000:c=5.1',
         '-t', '3', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', codec, '-threads:a', '1', *extra, OUT / (name + '.mkv')], timeout=30)
binary = build_check('LosslessAudioChecks', OUT / 'LosslessAudioChecks')
result = run([binary, OUT], timeout=120)
print(result.stdout.decode(), end='')
for name in ['flac', 'truehd', 'dts']:
    source, output = OUT / (name + '.mkv'), OUT / (name + '-lossless.mp4')
    metadata = json.loads(run([FFPROBE, '-v', 'error', '-show_streams', '-of', 'json', output]).stdout)['streams']
    audio = [s for s in metadata if s['codec_type'] == 'audio']
    assert [(s['codec_name'], s['channels'], int(s['sample_rate'])) for s in audio] == [('flac', 6, 48000), ('aac', 2, 48000)], audio
    def pcm(file):
        return run([FFMPEG, '-v', 'error', '-i', file, '-map', '0:a:0', '-c:a', 'pcm_s32le', '-f', 's32le', '-'], timeout=30).stdout
    assert pcm(source) == pcm(output), f'{name}: decoded PCM or channel ordering changed'
    def video(file):
        return run([FFMPEG, '-v', 'error', '-i', file, '-map', '0:v:0', '-c:v', 'copy', '-f', 'hash', '-hash', 'sha256', '-']).stdout
    assert video(source) == video(output), f'{name}: video packets changed'
    print(f'PASS {name}: six-channel PCM exact, source sample rate and video packets preserved; stereo AAC fallback')
compatible = json.loads(run([FFPROBE, '-v', 'error', '-select_streams', 'a', '-show_entries', 'stream=codec_name,channels', '-of', 'json', OUT / 'compatible.mp4']).stdout)['streams']
assert [(s['codec_name'], s['channels']) for s in compatible] == [('aac', 2)], compatible
print('PASS default compatibility remains AAC stereo')
print('Results:', OUT)
