#!/usr/bin/env python3
"""Synthetic Blu-ray PGS + FLAC 5.1 fixture, on-device Vision and native HLS checks."""
from pathlib import Path
import argparse
import subprocess
import tempfile
from check_build import build_check, PLAYER_SOURCES

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--fixture-dir', type=Path, help='Keep generated synthetic media here for combined checks.')
parser.add_argument('--generate-only', action='store_true')
parser.add_argument('--startup-only', action='store_true', help='Run fresh no-window AppKit OCR checks against an existing synthetic captions.sup.')
args = parser.parse_args()
folder = args.fixture_dir or Path(tempfile.mkdtemp(prefix='airthrow-bitmap-'))
folder.mkdir(parents=True, exist_ok=True)
if args.startup_only:
    startup = build_check('BitmapSubtitleStartupChecks', folder / 'startup-checks')
    subprocess.run([str(startup), str(folder / 'captions.sup')], check=True, timeout=20)
    raise SystemExit(0)
binary = build_check('BitmapSubtitleChecks', folder / 'checks', PLAYER_SOURCES)
subprocess.run([str(binary), str(folder), '--generate'], check=True, timeout=30)
subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-y', '-copyts', '-f', 'lavfi', '-i',
                'testsrc2=size=320x180:rate=24', '-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=5.1',
                '-i', str(folder / 'captions.sup'), '-map', '0:v', '-map', '1:a', '-map', '2:s',
                '-t', '24', '-c:v', 'libx264', '-preset', 'veryfast', '-g', '48', '-sc_threshold', '0',
                '-flags', '+cgop', '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709',
                '-c:a', 'flac', '-c:s', 'copy', '-metadata:s:s:0', 'language=ita', '-metadata:s:s:0',
                'title=Synthetic PGS', str(folder / 'bitmap.mkv')], check=True, timeout=60)
subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-y', '-i', str(folder / 'bitmap.mkv'),
                '-map', '0', '-c', 'copy', '-c:s', 'dvdsub', str(folder / 'vobsub.mkv')], check=True, timeout=30)
if not args.generate_only:
    subprocess.run([str(binary), str(folder)], check=True, timeout=240)
    startup = build_check('BitmapSubtitleStartupChecks', folder / 'startup-checks')
    subprocess.run([str(startup), str(folder / 'captions.sup')], check=True, timeout=20)
print(f'Synthetic fixture: {folder / "bitmap.mkv"}')
