#!/usr/bin/env python3
"""Synthetic audio offset and dynamics checks; no desktop windows or receiver."""
from check_build import build_check
import array
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
(ROOT / "build").mkdir(exist_ok=True)
OUT = Path(tempfile.mkdtemp(prefix="audio-processing-", dir=ROOT / "build"))
FFMPEG = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
FFPROBE = shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"

def run(arguments):
    return subprocess.check_output([str(x) for x in arguments], cwd=ROOT, timeout=180)

run([FFMPEG, "-v", "error", "-nostdin", "-n", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24",
     "-f", "lavfi", "-i", "aevalsrc=if(between(t\\,1\\,2)\\,0.05*sin(2*PI*440*t)\\,if(between(t\\,4\\,6)\\,0.8*sin(2*PI*440*t)\\,0)):s=48000",
     "-t", "8", "-c:v", "libx264", "-g", "48", "-pix_fmt", "yuv420p", "-c:a", "aac", "-ac", "2", "-movflags", "+faststart", OUT / "input.mp4"])
binary = build_check("AudioProcessingChecks", ROOT / "build/checks/AudioProcessingChecks")
subprocess.run([str(binary), str(OUT)], cwd=ROOT, check=True, timeout=180)

def samples(name):
    data = array.array("f")
    data.frombytes(run([FFMPEG, "-v", "error", "-i", OUT / (name + ".mp4"), "-map", "0:a:0", "-af", "pan=mono|c0=c0", "-ac", "1", "-ar", "48000", "-f", "f32le", "-"]))
    return data

def onset(data):
    return next(i / 48000 for i, sample in enumerate(data) if abs(sample) > 0.01)

def rms(data, start, end):
    section = data[int(start * 48000):int(end * 48000)]
    return (sum(x*x for x in section) / len(section)) ** 0.5

def video_hashes(name):
    packets = json.loads(run([FFPROBE, "-v", "error", "-select_streams", "v", "-show_packets", "-show_entries", "packet=data_hash", "-show_data_hash", "sha256", "-of", "json", OUT / (name + ".mp4")]))["packets"]
    return [p["data_hash"] for p in packets]

original = samples("input")
for name, expected in [("delay", 0.25), ("advance", -0.25)]:
    actual = onset(samples(name)) - onset(original)
    assert abs(actual - expected) < 0.025, (name, actual)
    assert video_hashes(name) == video_hashes("input"), name
night = samples("night")
assert video_hashes("night") == video_hashes("input")
assert abs(onset(night) - onset(original)) < 0.025
before = rms(original, 4.5, 5.5) / rms(original, 1.3, 1.8)
after = rms(night, 4.5, 5.5) / rms(night, 1.3, 1.8)
assert after < before * 0.6, (before, after)
assert max(map(abs, night)) < 0.98
print("PASS signed offsets, unchanged video packets, compressor dynamics and compensated latency")
combined = json.loads(run([FFPROBE, "-v", "error", "-show_streams", "-of", "json", OUT / "combined.mp4"]))["streams"]
assert [s["codec_name"] for s in combined] == ["h264", "flac", "aac", "mov_text"], combined
assert video_hashes("combined") == video_hashes("input")
assert abs(onset(samples("combined")) - onset(original) - 0.25) < 0.025
caption_text = run([FFMPEG, "-v", "error", "-i", OUT / "combined.mp4", "-map", "0:s:0", "-f", "webvtt", "-"])
assert b"Combined fixture" in caption_text
print("PASS combined FLAC + AAC + external captions + audio adjustments retain all tracks and timing")
print("Artifacts:", OUT)
