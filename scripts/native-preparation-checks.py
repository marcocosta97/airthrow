#!/usr/bin/env python3
"""Synthetic GPU cleanup and shared preparation-input checks. No receiver claim."""
import argparse
import array
import math
import http.server
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]

def run(args, **kwargs):
    return subprocess.run(list(map(str, args)), check=True, capture_output=True, text=True, timeout=300, **kwargs)

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, default=ROOT / '.build/debug/NativePreparationChecks')
    parser.add_argument('--reuse', type=Path)
    args = parser.parse_args()
    (ROOT / 'build').mkdir(exist_ok=True)
    folder = args.reuse.resolve() if args.reuse else Path(tempfile.mkdtemp(prefix='native-preparation-', dir=ROOT / 'build'))
    (folder / 'tmp').mkdir(exist_ok=True)
    if not args.reuse:
        run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=1920x1080:rate=30',
             '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000', '-t', '6.5',
             '-vf', 'setparams=range=limited:color_primaries=bt709:color_trc=bt709:colorspace=bt709',
             '-c:v', 'libx264', '-preset', 'veryfast', '-g', '150', '-bf', '3', '-pix_fmt', 'yuv420p',
             '-color_range', 'tv', '-colorspace', 'bt709', '-color_trc', 'bt709', '-color_primaries', 'bt709',
             '-c:a', 'aac', '-ac', '2', '-movflags', '+faststart', folder / 'cleanup.mp4'])
        run(['ffmpeg', '-v', 'error', '-i', folder / 'cleanup.mp4', '-vf', 'scale=960:540',
             '-c:v', 'libx264', '-preset', 'veryfast', '-g', '150', '-bf', '3', '-c:a', 'copy',
             '-movflags', '+faststart', folder / 'ai.mp4'])
        for name, options in [('remux', ['-c', 'copy']), ('audio', ['-c:v', 'copy', '-c:a', 'pcm_s16le']),
                              ('convert', ['-vf', 'scale=640:360', '-c:v', 'libvpx-vp9', '-deadline', 'realtime', '-cpu-used', '8', '-c:a', 'copy'])]:
            run(['ffmpeg', '-v', 'error', '-i', folder / 'cleanup.mp4', *options, folder / f'{name}.mkv'])
        (folder / 'bytes.bin').write_bytes(bytes(x % 251 for x in range(4 * 1024 * 1024)))
    if not (folder / 'cleanup-fractional.mp4').exists():
        run(['ffmpeg', '-v', 'error', '-i', folder / 'cleanup.mp4', '-r', '30000/1001', '-c:v', 'libx264',
             '-preset', 'veryfast', '-g', '150', '-bf', '3', '-c:a', 'copy', '-movflags', '+faststart', folder / 'cleanup-fractional.mp4'])
    run(['ffmpeg', '-v', 'error', '-y', '-i', folder / 'ai.mp4', '-an', '-t', '6',
         '-c:v', 'rawvideo', '-pix_fmt', 'uyvy422', '-color_range', 'tv', '-colorspace', 'bt709',
         '-color_trc', 'bt709', '-color_primaries', 'bt709', folder / 'heartbeat.mov'])
    for name in ['heartbeat-native.mp4', 'heartbeat-normalized.mp4', 'heartbeat-temporal.mp4']:
        (folder / name).unlink(missing_ok=True)
    run(['ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=960x540:rate=30',
         '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000', '-t', '30',
         # One AAC frame of clock shift at a cut exposes repeated edit-list pictures.
         '-vf', r'settb=1/90000,setpts=PTS+gte(T\,6)*1920,setparams=range=limited:color_primaries=bt709:color_trc=bt709:colorspace=bt709',
         '-fps_mode', 'passthrough', '-enc_time_base:v', '1:90000',
         '-c:v', 'libx264', '-preset', 'veryfast', '-g', '60', '-sc_threshold', '0',
         '-pix_fmt', 'yuv420p', '-color_range', 'tv', '-colorspace', 'bt709', '-color_trc', 'bt709',
         '-color_primaries', 'bt709', '-c:a', 'aac', '-ac', '2', '-hls_time', '2',
         '-hls_playlist_type', 'vod', folder / 'timeline.m3u8'])
    (folder / 'master.m3u8').write_text('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=960x540,CODECS="avc1.64001f,mp4a.40.2"\ntimeline.m3u8\n')
    (folder / 'refresh.m3u8').write_text('#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:6,\nrefresh.ts\n#EXT-X-ENDLIST\n')
    (folder / 'refresh.ts').write_bytes(b'first')
    observed = []
    lock = threading.Lock()
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        def log_message(self, *_): pass
        def handle(self):
            try: super().handle()
            except ConnectionResetError: pass
        def do_HEAD(self): self.respond(False)
        def do_GET(self): self.respond(True)
        def respond(self, body):
            name = self.path.lstrip('/')
            path = folder / ("bytes.bin" if name in ("uncached.bin", "changed.bin") else name)
            if '/' in name or not path.is_file(): self.send_error(404); return
            data = path.read_bytes()
            if name in ('refresh.m3u8', 'refresh.ts'):
                with lock:
                    live = sum(r['name'] == 'refresh.m3u8' for r in observed) >= (1 if name.endswith('m3u8') else 2)
                if live:
                    data = b'#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:10\n#EXTINF:6,\nrefresh.ts\n' if name.endswith('m3u8') else b'live'
            size = len(data); start, end = 0, len(data) - 1
            requested = self.headers.get('Range')
            if requested:
                match = re.fullmatch(r'bytes=(\d+)-(\d*)', requested)
                if not match: self.send_error(416); return
                start = int(match[1]); end = min(end, int(match[2])) if match[2] else end
            if start > end: self.send_error(416); return
            self.send_response(206 if requested else 200)
            self.send_header('Content-Length', str(end-start+1)); self.send_header('Accept-Ranges', 'bytes')
            self.send_header('Content-Type', 'application/octet-stream')
            if name == "refresh.ts": self.send_header('Cache-Control', 'public, max-age=3600')
            if name != "uncached.bin":
                self.send_header('ETag', '"changed"' if name == "changed.bin" and end > 0 else '"synthetic-stable"')
            if requested: self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
            self.end_headers()
            if body:
                with lock: observed.append(dict(name=name, start=start, end=end, peer=self.client_address[1], at=time.monotonic()))
                try:
                    # Fixed per-request latency makes speculative fetching observable.
                    time.sleep(.015)
                    self.wfile.write(data[start:end+1])
                except (BrokenPipeError, ConnectionResetError): pass
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        result = subprocess.run([str(args.binary.resolve()), str(folder.resolve()), f'http://127.0.0.1:{server.server_port}'],
            capture_output=True, text=True, timeout=600, env=dict(os.environ, TMPDIR=str(folder / 'tmp') + '/'))
        (folder / 'checks.log').write_text(result.stdout + result.stderr)
        (folder / 'requests.json').write_text(json.dumps(observed, indent=2))
        print(result.stdout, end='')
        if result.returncode: print(result.stderr, end='')
        if result.returncode: raise RuntimeError(f'Checks failed; see {folder}')
        if sum(r['name'] == 'master.m3u8' for r in observed) != 1: raise RuntimeError('Duplicate HLS discovery')
        if sum(r['name'] == 'refresh.ts' for r in observed) != 3: raise RuntimeError('VOD reuse or live invalidation failed')
        # Two independent preparations, plus one transport sample during discovery.
        for i in range(15):
            count = sum(r['name'] == f'timeline{i}.ts' for r in observed)
            if count != (3 if i == 0 else 2): raise RuntimeError(f'Unexpected VOD segment reads for {i}: {count}')
        streamed = [(r['start'], r['end']) for r in observed if r['name'] == 'uncached.bin' and r['end'] > 65535 and r['end'] > r['start']]
        if streamed != [(123, 1200000)]: raise RuntimeError('Unvalidated range split into multiple upstream reads')
        ranges = [(r['start'], r['end']) for r in observed if r['name'] == 'bytes.bin' and r['end'] > r['start']]
        if len(ranges) != len(set(ranges)) or len(ranges) > 8: raise RuntimeError('Range cache fetched duplicate blocks')
        peers = {r['peer'] for r in observed if r['name'] == 'bytes.bin' and r['end'] > r['start']}
        if len(peers) >= len(ranges): raise RuntimeError('No HTTP connection reuse across cached blocks')
        for file in sorted(folder.glob('*-*.mp4')) + sorted(folder.glob('*-*.ts')):
            if not any(x in file.name for x in ('-local-', '-remote-')): continue
            metadata = json.loads(run(['ffprobe', '-v', 'error', '-show_streams', '-count_frames', '-of', 'json', file]).stdout)
            video = next(s for s in metadata['streams'] if s['codec_type'] == 'video')
            audio = next(s for s in metadata['streams'] if s['codec_type'] == 'audio')
            index = int(file.stem.rsplit('-', 1)[1]) if file.suffix == '.ts' else None
            count = int(video['nb_read_frames'])
            expected = 180 if index == 0 else 15 if index == 1 else 195
            if file.name.startswith('timeline-'): expected = 900 if index is None else 180
            if count != expected: raise RuntimeError(f'Frame loss/duplication {file.name}: {count} vs {expected}')
            if index is not None:
                # MPEG-TS stream duration can omit the last group of AAC packets.
                packets = json.loads(run(['ffprobe', '-v', 'error', '-select_streams', 'a:0', '-show_packets',
                    '-show_entries', 'packet=pts_time,duration_time', '-of', 'json', file]).stdout)['packets']
                first = float(packets[0]['pts_time'])
                last = float(packets[-1]['pts_time']) + float(packets[-1]['duration_time'])
                if abs(first - float(video['start_time'])) > .05 or abs(last - first - float(video['duration'])) > .08:
                    raise RuntimeError(f'Audio preroll or truncation in {file.name}')
            if file.name.startswith(('cleanup-', 'ai-')):
                if (video['width'], video['height']) != (1920, 1080) or audio['codec_name'] != 'aac': raise RuntimeError(f'Unexpected output {file.name}')
                if any(video.get(k) != 'bt709' for k in ('color_space', 'color_transfer', 'color_primaries')): raise RuntimeError(f'Unexpected colors {file.name}')
            frames = json.loads(run(['ffprobe', '-v', 'error', '-select_streams', 'v:0', '-show_frames',
                '-show_entries', 'frame=best_effort_timestamp_time', '-of', 'json', file]).stdout)['frames']
            pts = [float(f['best_effort_timestamp_time']) for f in frames]
            if any(abs((b-a) - (1001/30000 if "fractional" in file.name else 1/30)) > .002 for a,b in zip(pts, pts[1:])): raise RuntimeError(f'PTS discontinuity {file.name}')
            print(f'PASS frame count, cadence and tracks: {file.name} ({count} frames)')
        heartbeat_outputs = [] if 'SKIP native MainActor regression:' in result.stdout else [('native', 180), ('normalized', 180)]
        for label, expected in heartbeat_outputs:
            file = folder / f'heartbeat-{label}.mp4'
            video = json.loads(run(['ffprobe', '-v', 'error', '-select_streams', 'v:0', '-show_streams',
                                   '-count_frames', '-of', 'json', file]).stdout)['streams'][0]
            if (int(video['nb_read_frames']) != expected or (video['width'], video['height']) != (1920, 1080)
                or any(video.get(k) != 'bt709' for k in ('color_space', 'color_transfer', 'color_primaries'))):
                raise RuntimeError(f'Unexpected heartbeat output: {label}')
            print(f'PASS heartbeat output: {label} ({expected} frames, 1080p BT.709)')
        for name in ['cleanup.mp4', 'ai.mp4', 'remux.mkv', 'audio.mkv', 'convert.mkv']:
            transfers = [(r['start'], r['end']) for r in observed if r['name'] == name and r['end'] > r['start']]
            if len(transfers) != len(set(transfers)) or len(transfers) > math.ceil((folder / name).stat().st_size / 524288):
                raise RuntimeError(f'Duplicate upstream reads in preparation: {name}')
        for label in ['cleanup', 'cleanup-fractional']:
            def thumbnails(path):
                data = subprocess.run(['ffmpeg', '-v', 'error', '-i', str(path), '-vf', 'scale=160:90',
                    '-fps_mode', 'passthrough', '-pix_fmt', 'rgb24', '-f', 'rawvideo', '-'], check=True, capture_output=True).stdout
                width = 160 * 90 * 3
                return [data[i:i+width] for i in range(0, len(data), width)]
            if label == 'cleanup':
                original = thumbnails(folder / 'timeline.m3u8')
                converted = thumbnails(folder / 'timeline-remote-complete.mp4')
                rolling = [frame for i in range(5) for frame in thumbnails(folder / f'timeline-remote-cached-{i}.ts')]
                assert len(original) == len(converted) == len(rolling) == 900
                for i in [179, 180, 181, 359, 360, 361, 539, 540, 541, 719, 720, 721, 898]:
                    for pictures in (converted, rolling):
                        errors = [sum(abs(x-y) for x,y in zip(pictures[i], original[j])) for j in range(i-1, i+2)]
                        if errors[1] >= min(errors[0], errors[2]): raise RuntimeError(f'HLS picture shifted at {i}')
                print('PASS native HLS multi-cut picture alignment')
            source = thumbnails(folder / (label + '.mp4'))
            output = thumbnails(folder / (label + '-local-complete.mp4'))
            for index in [178, 179, 180, 181]:
                errors = [sum(abs(x-y) for x,y in zip(output[index], source[j])) for j in range(index-1, index+2)]
                if errors[1] >= min(errors[0], errors[2]): raise RuntimeError(f'Content shifted at segment boundary: {label}')
            audio = subprocess.run(['ffmpeg', '-v', 'error', '-i', str(folder / (label + '-local-complete.mp4')),
                '-vn', '-ac', '1', '-ar', '48000', '-f', 's16le', '-'], check=True, capture_output=True).stdout
            samples = array.array('h', audio)
            if abs(len(samples) - 312000) > 2048: raise RuntimeError(f'Audio duration drift: {label}')
            for start in range(5 * 48000, 6 * 48000 + 12000, 480):
                if sum(abs(x) for x in samples[start:start+480]) / 480 < 500: raise RuntimeError(f'Audio dropout: {label}')
            print(f'PASS content alignment and audio continuity: {label}')
        if list((folder / 'tmp').rglob('*.mov')): raise RuntimeError('Raw intermediate retained')
        if any(p.is_file() for p in (folder / 'tmp/athrow-prepared-v1').rglob('*')):
            raise RuntimeError('Preparation workspace retained after stop/cancellation')
        print(f'PASS cache reused blocks ({len(ranges)} upstream blocks for overlapping readers)')
        print(folder)
    finally:
        server.shutdown(); server.server_close()

if __name__ == '__main__': main()
