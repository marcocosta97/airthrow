#!/usr/bin/env python3
"""Headless timeline cache/cancellation and synthetic frame extraction checks."""
from check_build import build_check
from pathlib import Path
import shutil
import subprocess
import tempfile
import http.server
import threading

ROOT = Path(__file__).resolve().parents[1]
binary = build_check('TimelinePreviewChecks', ROOT / 'build/timeline-preview/TimelinePreviewChecks',
                     ('TimelinePreviewStore.swift',))
ffmpeg = shutil.which('ffmpeg') or '/opt/homebrew/bin/ffmpeg'
with tempfile.TemporaryDirectory(prefix='timeline-preview-') as directory:
    fixture = Path(directory) / 'fixture.mp4'
    subprocess.run([ffmpeg, '-v', 'error', '-nostdin', '-f', 'lavfi', '-i',
                    "testsrc2=size=320x180:rate=12,drawbox=x=0:y=0:w=32:h=32:color=blue:t=fill:enable='gte(t,18)*lt(t,18.1)'", '-f', 'lavfi', '-i',
                    'sine=frequency=440:sample_rate=48000', '-t', '24', '-c:v', 'libx264',
                    '-g', '24', '-c:a', 'aac', '-movflags', '+faststart', str(fixture)], check=True)
    subprocess.run([ffmpeg, '-v', 'error', '-nostdin', '-i', str(fixture), '-c', 'copy',
                    str(Path(directory) / 'fixture.mkv')], check=True)
    subprocess.run([ffmpeg, '-v', 'error', '-nostdin', '-i', str(fixture), '-c:v', 'libx265',
                    '-x265-params', 'pools=1:frame-threads=1:log-level=error', '-g', '24', '-c:a', 'copy',
                    str(Path(directory) / 'fragmented.mkv')], check=True)
    payload = (Path(directory) / 'fixture.mkv').read_bytes()
    gate = threading.Event()
    gate.set()
    pending = 0

    class RangeFixture(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            global pending
            if self.path.startswith('/control/'):
                action = self.path.rsplit('/', 1)[-1]
                if action == 'block':
                    pending = 0
                    gate.clear()
                elif action == 'resume':
                    gate.set()
                body = str(pending).encode()
                self.send_response(200)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            start, end = 0, len(payload) - 1
            if value := self.headers.get('Range'):
                first, last = value.removeprefix('bytes=').split('-')
                start = int(first)
                end = min(int(last) if last else end, end)
            self.send_response(206 if self.headers.get('Range') else 200)
            self.send_header('Content-Length', str(end - start + 1))
            self.send_header('Content-Type', 'video/x-matroska')
            if self.headers.get('Range'):
                self.send_header('Content-Range', f'bytes {start}-{end}/{len(payload)}')
            self.end_headers()
            if not gate.is_set():
                pending += 1
                gate.wait(5)
            try:
                self.wfile.write(payload[start:end + 1])
            except (BrokenPipeError, ConnectionResetError):
                pass

    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), RangeFixture)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        subprocess.run([str(binary), str(fixture), f'http://127.0.0.1:{server.server_port}/fixture.mkv'],
                       cwd=ROOT, check=True, timeout=120)
    finally:
        gate.set()
        server.shutdown()
        server.server_close()
