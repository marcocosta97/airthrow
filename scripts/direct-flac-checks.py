#!/usr/bin/env python3
"""Synthetic video + original FLAC packets only; never reads app stores or sources."""
from pathlib import Path
import json
import math
import shutil
import subprocess
import tempfile
from check_build import build_check

ROOT = Path(__file__).resolve().parents[1]
(ROOT / 'build').mkdir(exist_ok=True)
OUT = Path(tempfile.mkdtemp(prefix='direct-flac-', dir=ROOT / 'build'))
FFMPEG = shutil.which('ffmpeg') or '/opt/homebrew/bin/ffmpeg'
FFPROBE = shutil.which('ffprobe') or '/opt/homebrew/bin/ffprobe'


def run(args, **kwargs):
    result = subprocess.run([str(a) for a in args], capture_output=True, **kwargs)
    if result.returncode:
        print(result.stdout.decode(errors='replace'), result.stderr.decode(errors='replace'))
        result.check_returncode()
    return result


def probe(file):
    return json.loads(run([FFPROBE, '-v', 'error', '-select_streams', 'a:0', '-show_packets',
                          '-show_streams', '-show_data_hash', 'sha256', '-of', 'json', file]).stdout)


def pcm(file):
    return run([FFMPEG, '-v', 'error', '-i', file, '-map', '0:a:0', '-c:a', 'pcm_s32le', '-f', 's32le', '-'], timeout=30).stdout


binary = build_check('DirectFLACChecks', OUT / 'DirectFLACChecks')
for rate, layout, block, offset in [(48000, '5.1', 4096, 0), (44100, 'stereo', 4608, 0), (96000, '5.1', 4096, 0), (48000, 'mono', 4096, 0), (48000, '5.1', 4096, 0.010)]:
    name = f'flac-{rate}-{layout}' + ('-offset' if offset else '') + '.mkv'
    source = OUT / name
    signals = '|'.join(f'0.05*sin(2*PI*{frequency}*t)' for frequency in ([220] if layout == 'mono' else [220, 330] if layout == 'stereo' else [220, 330, 440, 55, 550, 660]))
    run([FFMPEG, '-v', 'error', '-n', '-f', 'lavfi', '-i', 'testsrc2=size=160x90:rate=24',
         '-f', 'lavfi', '-i', f'aevalsrc={signals}:s={rate}:c={layout}', '-t', '23.987',
         '-c:v', 'libx264', '-g', '48', '-sc_threshold', '0', '-flags', '+cgop', '-pix_fmt', 'yuv420p',
         '-c:a', 'flac', '-sample_fmt:a', 's32', '-bits_per_raw_sample:a', '24', '-frame_size', block, source], timeout=45)
    if offset:
        shifted = OUT / 'shifted.mkv'
        run([FFMPEG, '-v', 'error', '-n', '-i', source, '-itsoffset', offset, '-i', source,
             '-map', '0:v:0', '-map', '1:a:0', '-c', 'copy', shifted], timeout=30)
        shifted.replace(source)
    for stale in OUT.glob('audio*-*.mp4'):
        stale.unlink()
    result = run([binary, OUT, name], timeout=120)
    print(result.stdout.decode(), end='')
    original = probe(source)
    chunks = [probe(OUT / f'audio1-{index}.mp4') for index in range(4)]
    original_hashes = [p['data_hash'] for p in original['packets']]
    copied = [p for chunk in chunks for p in chunk['packets']]
    assert [p['data_hash'] for p in copied] == original_hashes, f'{rate}: compressed FLAC payloads changed, duplicated or disappeared'
    assert [p['data_hash'] for p in probe(OUT / 'backup.mp4')['packets']] == original_hashes, 'Explicit backup re-encoded FLAC'
    expected = original['streams'][0]
    for chunk in chunks:
        stream = chunk['streams'][0]
        assert (stream['codec_name'], stream['channels'], stream['sample_rate']) == ('flac', expected['channels'], str(rate))
        assert stream['time_base'] == f'1/{rate}'
    origin = int(copied[0]['pts'])
    assert origin == round((10 + offset) * rate)
    for index, packet in enumerate(copied):
        assert int(packet['pts']) == origin + index * block, f'{rate}: gap/overlap in copied packet clock'
    assert b''.join(pcm(OUT / f'audio1-{i}.mp4') for i in range(4)) == pcm(source), f'{rate}: decoded samples/channel order changed'
    assert pcm(OUT / 'backup.mp4') == pcm(source), 'Explicit backup changed decoded samples'
    lengths = [float(line.split(':', 1)[1].rstrip(',')) for line in (OUT / 'video-playlist.m3u8').read_text().splitlines() if line.startswith('#EXTINF:')]
    start = 0
    for index, length in enumerate(lengths):
        fallback = probe(OUT / f'audio0-{index}.mp4')
        audio = fallback['streams'][0]
        assert (audio['codec_name'], audio['channels'], audio['sample_rate']) == ('aac', 2, '48000')
        first = 480000 + math.ceil(start * 48000 / 1024 - 1e-7) * 1024
        end = 480000 + math.ceil((start + length) * 48000 / 1024 - 1e-7) * 1024
        for packet in fallback['packets']:
            assert int(packet['pts']) == first, 'Independent AAC fallback clock gap'
            first += int(packet['duration'])
        assert first == end, 'Independent AAC fallback does not cover declared interval'
        start += length
    print(f'PASS {rate} Hz, source offset {offset}: ordered compressed FLAC payload hashes identical; exact samples, channels, rate and continuous clocks; independent AAC fallback')

small = OUT / 'small-block.mkv'
run([FFMPEG, '-v', 'error', '-n', '-i', OUT / 'flac-48000-5.1.mkv', '-c:v', 'copy', '-c:a', 'flac', '-frame_size', '16', small], timeout=45)
print(run([binary, OUT, small.name, '--reject'], timeout=60).stdout.decode(), end='')
print('Results:', OUT)
