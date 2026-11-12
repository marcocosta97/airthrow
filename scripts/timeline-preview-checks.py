#!/usr/bin/env python3
"""Headless timeline cache/cancellation and synthetic frame extraction checks."""
from check_build import build_check
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
binary = build_check('TimelinePreviewChecks', ROOT / 'build/timeline-preview/TimelinePreviewChecks',
                     ('TimelinePreviewStore.swift',))
ffmpeg = shutil.which('ffmpeg') or '/opt/homebrew/bin/ffmpeg'
with tempfile.TemporaryDirectory(prefix='timeline-preview-') as directory:
    fixture = Path(directory) / 'fixture.mp4'
    subprocess.run([ffmpeg, '-v', 'error', '-nostdin', '-f', 'lavfi', '-i',
                    'testsrc2=size=320x180:rate=12', '-f', 'lavfi', '-i',
                    'sine=frequency=440:sample_rate=48000', '-t', '24', '-c:v', 'libx264',
                    '-g', '24', '-c:a', 'aac', '-movflags', '+faststart', str(fixture)], check=True)
    subprocess.run([ffmpeg, '-v', 'error', '-nostdin', '-i', str(fixture), '-c', 'copy',
                    str(Path(directory) / 'fixture.mkv')], check=True)
    subprocess.run([ffmpeg, '-v', 'error', '-nostdin', '-i', str(fixture), '-c:v', 'libx265',
                    '-x265-params', 'pools=1:frame-threads=1:log-level=error', '-g', '24', '-c:a', 'copy',
                    str(Path(directory) / 'fragmented.mkv')], check=True)
    subprocess.run([str(binary), str(fixture)], cwd=ROOT, check=True, timeout=90)
