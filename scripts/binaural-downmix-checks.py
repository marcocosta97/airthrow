#!/usr/bin/env python3
"""Synthetic measured-HRTF, progressive timing and copied-video checks; no UI/accounts."""
from check_build import build_check
import array
import json
import math
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
(ROOT / "build").mkdir(exist_ok=True)
OUT = Path(tempfile.mkdtemp(prefix="binaural-", dir=ROOT / "build"))
FFMPEG = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
FFPROBE = shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"


def run(args, timeout=120):
    return subprocess.check_output([str(a) for a in args], cwd=ROOT, timeout=timeout)


def metadata(path, *extra):
    return json.loads(run([FFPROBE, "-v", "error", *extra, "-of", "json", path]))


def pcm(path, graph=None):
    args = [FFMPEG, "-v", "error", "-i", path, "-map", "0:a:0"]
    if graph:
        args += ["-af", graph]
    data = array.array("f")
    data.frombytes(run(args + ["-f", "f32le", "-"]))
    assert all(math.isfinite(x) for x in data), "Nonfinite audio"
    return data


for name, layout, channels, codec in [("input", "5.1", 6, "flac"), ("seven", "7.1", 8, "flac"), ("side", "5.1(side)", 6, "ac3")]:
    expressions = [f"if(eq(n\\,{48000*(c+1)})\\,0.8\\,if(gte(t\\,10)\\,0.6*sin(2*PI*{110+73*c}*t)\\,0))" for c in range(channels)]
    run([FFMPEG, "-v", "error", "-nostdin", "-n", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24",
         "-f", "lavfi", "-i", "aevalsrc=" + "|".join(expressions) + f":s=48000:c={layout}",
         "-t", "24", "-c:v", "libx264", "-g", "48", "-sc_threshold", "0", "-flags", "+cgop", "-pix_fmt", "yuv420p", "-c:a", codec, OUT / (name + ".mkv")])
run([FFMPEG, "-v", "error", "-nostdin", "-n", "-i", OUT / "input.mkv", "-c:v", "copy", "-c:a", "aac", "-ac", "2", OUT / "stereo.mp4"])
for name, rate in [("rate441", "44100"), ("rate960", "96000")]:
    run([FFMPEG, "-v", "error", "-nostdin", "-n", "-i", OUT / "input.mkv", "-c:v", "copy", "-c:a", "flac", "-ar", rate, OUT / (name + ".mkv")])
# A long copy-only fixture detects an accidental whole-film audio pass at startup.
run([FFMPEG, "-v", "error", "-nostdin", "-n", "-stream_loop", "74", "-i", OUT / "input.mkv", "-t", "1800", "-c", "copy", OUT / "long.mkv"])
# A stereo backup is deliberately first: the supported surround track must win.
run([FFMPEG, "-v", "error", "-nostdin", "-n", "-i", OUT / "stereo.mp4", "-i", OUT / "input.mkv", "-map", "0:v:0", "-map", "0:a:0", "-map", "1:a:0", "-c", "copy", OUT / "mixed.mkv"])
missing = OUT / "missing-filters"
missing.write_text("#!/bin/sh\nprintf ' ... anull A->A\\n'\n")
missing.chmod(0o700)
binary = build_check("BinauralDownmixChecks", ROOT / "build/checks/BinauralDownmixChecks")
subprocess.run([str(binary), str(OUT)], cwd=ROOT, check=True, timeout=240)

for layout, name, channels in [("5.1", "input", 6), ("5.1(side)", "side", 6), ("7.1", "seven", 8)]:
    graph = (OUT / ("graph-" + layout + ".txt")).read_text()
    rendered = pcm(OUT / (name + ".mkv"), graph)
    assert max(map(abs, rendered)) < 0.951
    energies = []
    onsets = []
    for channel in range(channels):
        start = (channel + 1) * 48000
        pair = [rendered[(start - 100)*2 + ear:(start + 1000)*2:2] for ear in range(2)]
        energies.append([sum(v*v for v in values) for values in pair])
        onsets.append([next((i for i, v in enumerate(values) if abs(v) > max(map(abs, values)) * 0.1), None) for values in pair])
        assert min(energies[-1]) > 1e-8, (layout, channel, "Missing contribution")
    for left, right in [(0, 1), (4, 5)] + ([(6, 7)] if channels == 8 else []):
        assert energies[left][0] > energies[left][1]*1.2 and onsets[left][0] < onsets[left][1], (layout, left, energies, onsets)
        assert energies[right][1] > energies[right][0]*1.2 and onsets[right][1] < onsets[right][0], (layout, right, energies, onsets)
        assert abs(energies[left][0] / energies[right][1] - 1) < 0.001
    for center in [2, 3]:
        assert abs(energies[center][0] / energies[center][1] - 1) < 0.001
    # Measured front/rear spectral responses differ, rather than an ordinary stereo pan.
    front = rendered[48000*2:(48000+300)*2:2]
    rear = rendered[5*48000*2:(5*48000+300)*2:2]
    correlation = sum(a*b for a, b in zip(front, rear)) / math.sqrt(sum(a*a for a in front)*sum(b*b for b in rear))
    assert abs(correlation) < 0.98, (layout, "Front/rear response was identical")
    print("PASS", layout, "measured directionality, left/right arrival, center/rear/LFE and side contribution")

# Correlated full-scale channels exercise the summing headroom and compensated limiter.
graph = (OUT / "graph-7.1.txt").read_text()
raw = run([FFMPEG, "-v", "error", "-f", "lavfi", "-i", "aevalsrc=" + "|".join(["0.99*sin(2*PI*440*t)"]*8) + ":s=48000:c=7.1:d=2", "-af", graph, "-f", "f32le", "-"])
stress = array.array("f"); stress.frombytes(raw)
assert all(math.isfinite(v) for v in stress) and max(map(abs, stress)) <= 0.951
print("PASS correlated full-scale summing headroom and finite peak-limited stereo")


def hashes(path):
    return [p["data_hash"] for p in metadata(path, "-select_streams", "v", "-show_packets", "-show_entries", "packet=data_hash", "-show_data_hash", "sha256")["packets"]]


def fragment(data):
    offset = 0
    while offset + 8 <= len(data):
        size = int.from_bytes(data[offset:offset+4], "big")
        if data[offset+4:offset+8] == b"moof":
            return data[offset:]
        assert size >= 8
        offset += size
    raise AssertionError("Missing movie fragment")


for name, source, delay in [("binaural", "input", 0), ("later-night", "input", 0.25), ("earlier-night", "input", -0.25), ("seven", "seven", 0), ("side", "side", 0), ("mixed", "mixed", 0), ("rate441", "rate441", 0), ("rate960", "rate960", 0)]:
    complete = OUT / (name + "-complete.mp4")
    streams = metadata(complete, "-show_streams")["streams"]
    audio = [s for s in streams if s["codec_type"] == "audio"]
    assert len(audio) == 1 and audio[0]["codec_name"] == "aac" and audio[0]["channels"] == 2
    assert hashes(complete) == hashes(OUT / (source + ".mkv")), name + " complete changed video packets"
    lengths = [float(line.split(":", 1)[1].rstrip(",")) for line in (OUT / (name + "-playlist.m3u8")).read_text().splitlines() if line.startswith("#EXTINF:")]
    joined = bytearray()
    progressive_hashes = []
    start = 0
    for index, length in enumerate(lengths):
        path = OUT / f"{name}-audio-{index}.mp4"
        media = metadata(path, "-show_packets", "-show_streams")
        assert media["streams"][0]["codec_name"] == "aac" and media["streams"][0]["channels"] == 2
        first = 480000 + math.ceil(start*48000/1024-1e-7)*1024
        end = 480000 + math.ceil((start+length)*48000/1024-1e-7)*1024
        cursor = first
        for packet in media["packets"]:
            assert int(packet["pts"]) == cursor, (name, index, "Packet gap")
            cursor += int(packet["duration"])
        assert cursor == end, (name, index, "Wrong chunk interval", cursor, end)
        data = path.read_bytes()
        joined += data if index == 0 else fragment(data)
        progressive_hashes += hashes(OUT / f"{name}-video-{index}.mp4")
        start += length
    assert progressive_hashes == hashes(OUT / (source + ".mkv")), name + " progressive changed video packets"
    joined_path = OUT / (name + "-joined.mp4"); joined_path.write_bytes(joined)
    video_origin = round(float(next(s for s in streams if s["codec_type"] == "video")["start_time"])*48000)
    priming = max(0, video_origin - round(float(audio[0]["start_time"])*48000))
    a, b = pcm(joined_path), pcm(complete, f"atrim=start_sample={priming}")
    assert max(map(abs, a)) < 0.98 and max(map(abs, b)) < 0.98
    # First FL impulse remains on the signed source clock within AAC's frame resolution.
    for samples in [a, b]:
        onset = next(i//2/48000 for i, v in enumerate(samples) if abs(v) > 0.002)
        assert abs(onset - (1+delay)) < 0.025, (name, onset, delay)
    if name == "side":
        # The first impulse catches sub-millisecond AC-3 priming errors even before the first cut.
        def peak(samples):
            return max(range(47500, 48500), key=lambda i: abs(samples[2*i]))
        assert abs(peak(a) - peak(b)) <= 1, "AC-3 priming shifted the first impulse"
    # Separate encoders may quantize differently, but each seam must retain the continuous signal.
    seams = []
    elapsed = 0
    for length in lengths[:-1]:
        elapsed += length
        center = math.ceil(elapsed*48000/1024-1e-7)*1024
        lo, hi = (center-4096)*2, (center+4096)*2
        reference = b[lo:hi]; actual = a[lo:hi]
        energy = sum(v*v for v in reference)
        if energy > 1e-5:
            normalized = math.sqrt(sum((x-y)**2 for x,y in zip(actual, reference)) / energy)
            assert normalized < 0.06, (name, elapsed, "Seam differs from continuous processing", normalized)
            seams.append(round(normalized, 5))
    print("PASS", name, "AAC stereo, signed clock, caption backup, unchanged video hashes, exact packet coverage; seam error", seams)
print("Artifacts:", OUT)
