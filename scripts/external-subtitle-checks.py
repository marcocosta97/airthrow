#!/usr/bin/env python3
"""Synthetic text-caption parsing and native delivery checks; no receiver required."""
from pathlib import Path
import subprocess
import tempfile
import sys
from check_build import build_check, PLAYER_SOURCES

ROOT = Path(__file__).resolve().parent.parent
with tempfile.TemporaryDirectory(prefix='airthrow-subtitles-') as temporary:
    folder = Path(temporary)
    binary = build_check('ExternalSubtitleChecks', folder / 'checks', PLAYER_SOURCES + ('SourceChooserView.swift',))
    if '--parser-only' in sys.argv:
        subprocess.run([str(binary)], check=True, timeout=30)
        sys.exit(0)
    subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-n', '-f', 'lavfi', '-i',
                    'testsrc2=size=320x180:rate=24', '-f', 'lavfi', '-i', 'sine=sample_rate=48000',
                    '-t', '14', '-c:v', 'libx264', '-x264-params', 'colorprim=bt709:transfer=bt709:colormatrix=bt709', '-g', '48', '-sc_threshold', '0', '-flags', '+cgop',
                    '-c:a', 'aac', '-ac', '2', '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709', '-movflags', '+faststart', str(folder / 'video.mp4')], check=True, timeout=45)
    (folder / 'captions.srt').write_text('1\n00:00:02,000 --> 00:00:08,000\nAcross a boundary\n')
    subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-n', '-i', str(folder / 'video.mp4'),
                    '-i', str(folder / 'captions.srt'), '-map', '0', '-map', '1', '-c', 'copy',
                    str(folder / 'embedded.mkv')], check=True, timeout=30)
    subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-n', '-i', str(folder / 'video.mp4'),
                    '-i', str(folder / 'captions.srt'), '-map', '0', '-map', '1', '-c', 'copy', '-c:s', 'mov_text',
                    str(folder / 'embedded.mp4')], check=True, timeout=30)
    subprocess.run([str(binary), str(folder), *sys.argv[1:]], check=True, timeout=360)
