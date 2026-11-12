#!/usr/bin/env python3
"""Combined OCR, original FLAC, binaural AAC, dynamics and external-caption checks."""
from pathlib import Path
import json
import math
import shutil
import subprocess
import sys
import tempfile
from check_build import build_check, PLAYER_SOURCES
ROOT = Path(__file__).resolve().parents[1]
ffprobe = shutil.which('ffprobe') or '/opt/homebrew/bin/ffprobe'
def probe(path):
    return json.loads(subprocess.check_output([ffprobe, '-v', 'error', '-show_packets', '-show_streams',
        '-show_data_hash', 'sha256', '-of', 'json', str(path)], timeout=30))
with tempfile.TemporaryDirectory(prefix='airthrow-combined-options-') as temporary:
    folder = Path(temporary)
    subprocess.run([sys.executable, str(ROOT/'scripts/bitmap-subtitle-checks.py'), '--generate-only', '--fixture-dir', str(folder)], cwd=ROOT, check=True, timeout=300)
    binary = build_check('CombinedMediaOptionsChecks', folder/'combined-checks', PLAYER_SOURCES)
    subprocess.run([str(binary), str(folder)], check=True, timeout=240)
    lengths = [float(line.split(':', 1)[1].rstrip(',')) for line in (folder/'combined-video.m3u8').read_text().splitlines() if line.startswith('#EXTINF:')]
    start = 0.0
    video_hashes = []
    for index, length in enumerate(lengths):
        data = probe(folder/f'combined-audio-{index}.mp4')
        stream = next(s for s in data['streams'] if s['codec_type'] == 'audio')
        assert stream['codec_name'] == 'aac' and stream['channels'] == 2 and stream['sample_rate'] == '48000'
        expected = 480000 + math.ceil(start*48000/1024-1e-7)*1024
        end = 480000 + math.ceil((start+length)*48000/1024-1e-7)*1024
        for packet in data['packets']:
            assert int(packet['pts']) == expected, 'Combined AAC packet clock gap'
            expected += int(packet['duration'])
        assert expected == end, 'Combined AAC did not cover its interval'
        video_hashes.extend(p['data_hash'] for p in probe(folder/f'combined-video-{index}.mp4')['packets'])
        start += length
    original = probe(folder/'bitmap.mkv')
    video_index = next(s['index'] for s in original['streams'] if s['codec_type'] == 'video')
    assert video_hashes == [p['data_hash'] for p in original['packets'] if p['stream_index'] == video_index], 'Combined processing changed video packets'
    print('PASS combined AAC stereo packet coverage and unchanged original video packets')
