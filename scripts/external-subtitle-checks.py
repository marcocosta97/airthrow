#!/usr/bin/env python3
"""Synthetic text-caption parsing and native delivery checks; no receiver required."""
from pathlib import Path
import subprocess
import tempfile
from check_build import build_check, PLAYER_SOURCES

ROOT = Path(__file__).resolve().parent.parent
with tempfile.TemporaryDirectory(prefix='airthrow-subtitles-') as temporary:
    folder = Path(temporary)
    binary = build_check('ExternalSubtitleChecks', folder / 'checks', PLAYER_SOURCES)
    subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-n', '-f', 'lavfi', '-i',
                    'testsrc2=size=320x180:rate=24', '-f', 'lavfi', '-i', 'sine=sample_rate=48000',
                    '-t', '14', '-c:v', 'libx264', '-g', '48', '-sc_threshold', '0', '-flags', '+cgop',
                    '-c:a', 'aac', '-ac', '2', '-movflags', '+faststart', str(folder / 'video.mp4')], check=True, timeout=45)
    (folder / 'captions.srt').write_text('1\n00:00:02,000 --> 00:00:08,000\nAcross a boundary\n')
    subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-n', '-i', str(folder / 'video.mp4'),
                    '-i', str(folder / 'captions.srt'), '-map', '0', '-map', '1', '-c', 'copy',
                    str(folder / 'embedded.mkv')], check=True, timeout=30)
    subprocess.run([str(binary), str(folder)], check=True, timeout=180)
