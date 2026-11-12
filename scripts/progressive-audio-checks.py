#!/usr/bin/env python3
"""Original finite fixtures only; validates bounded FLAC HLS and decoded samples."""
from pathlib import Path
import subprocess, shutil, json, math
from check_build import build_check
ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'build/progressive-audio-fixture'
OUT.mkdir(parents=True, exist_ok=True)
ffmpeg = shutil.which('ffmpeg') or '/opt/homebrew/bin/ffmpeg'
def run(args, **kw):
    return subprocess.run([str(x) for x in args], check=True, capture_output=True, **kw)
if not (OUT/'source.mkv').exists():
    run([ffmpeg,'-v','error','-n','-f','lavfi','-i','testsrc2=size=320x180:rate=24','-f','lavfi','-i',
         'aevalsrc=0.05*sin(2*PI*220*t)|0.05*sin(2*PI*330*t)|0.05*sin(2*PI*440*t)|0.05*sin(2*PI*55*t)|0.05*sin(2*PI*550*t)|0.05*sin(2*PI*660*t):s=48000:c=5.1',
         '-t','24','-c:v','libx264','-g','48','-sc_threshold','0','-flags','+cgop','-pix_fmt','yuv420p','-c:a','flac',OUT/'source.mkv'],timeout=45)
binary = build_check('ProgressiveAudioChecks',ROOT/'build/checks/ProgressiveAudioChecks')
p = subprocess.run([str(binary),str(OUT)],capture_output=True,text=True,timeout=120)
print(p.stdout,p.stderr,end='');p.check_returncode()
ffprobe = shutil.which('ffprobe') or '/opt/homebrew/bin/ffprobe'
def check_aac_clock():
    lengths=[float(line.split(':',1)[1].rstrip(',')) for line in (OUT/'video-playlist.m3u8').read_text().splitlines() if line.startswith('#EXTINF:')]
    start=0.0
    for index,length in enumerate(lengths):
        metadata=json.loads(run([ffprobe,'-v','error','-select_streams','a:0','-show_packets','-show_streams','-of','json',OUT/f'audio0-{index}.mp4']).stdout)
        stream=metadata['streams'][0];packets=metadata['packets']
        assert stream['sample_rate']=='48000' and stream['time_base']=='1/48000'
        first=480000+math.ceil(start*48000/1024-1e-7)*1024
        end=480000+math.ceil((start+length)*48000/1024-1e-7)*1024
        assert int(packets[0]['pts'])==first, f'AAC chunk {index} starts outside the sample grid'
        previous=first
        for packet in packets:
            assert int(packet['pts'])==previous, f'AAC chunk {index} packet clock gap'
            previous+=int(packet['duration'])
        assert previous==end, f'AAC chunk {index} does not cover its declared interval'
        start+=length
    print('PASS AAC fallback packet clocks cover every chunk exactly at 48 kHz')
check_aac_clock()
def pcm(path):
    return run([ffmpeg,'-v','error','-i',path,'-map','0:a:0','-f','s32le','-c:a','pcm_s32le','-'],timeout=30).stdout
source = pcm(OUT/'source.mkv')
joined = b''.join(pcm(OUT/f'audio1-{i}.mp4') for i in range(4))
assert joined[:len(source)] == source, 'Progressive FLAC changed samples/channel order'
assert not any(joined[len(source):]), 'Non-silent audio beyond source duration'
print('PASS exact decoded 5.1 samples across progressive FLAC chunk boundaries')

shift=12000*6*4
for name, expected in [('delay',bytes(shift)+source),('advance',source[shift:])]:
    joined=b''.join(pcm(OUT/f'{name}-{i}.mp4') for i in range(4))
    target=expected[:len(source)].ljust(len(source),b'\0')
    assert joined[:len(source)]==target, f'{name}: progressive sample timing changed at a boundary'
print('PASS exact signed sample offsets across all FLAC chunks with native captions')
for name, codec, extra in [('truehd-gop49','truehd',['-strict','-2']),('dts','dca',['-strict','-2','-b:a','1536k']),('flac441','flac',['-ar','44100','-t','23.987']),('flac960','flac',['-ar','96000'])]:
    sourcefile=OUT/(name+'.mkv')
    if not sourcefile.exists():
        run([ffmpeg,'-v','error','-n','-i',OUT/'source.mkv','-c:v','libx264','-g','49' if name=='truehd-gop49' else '48','-sc_threshold','0','-flags','+cgop','-pix_fmt','yuv420p','-c:a',codec,'-threads:a','1',*extra,sourcefile],timeout=60)
    p=subprocess.run([str(binary),str(OUT),sourcefile.name],capture_output=True,text=True,timeout=120)
    print(p.stdout,p.stderr,end='');p.check_returncode()
    check_aac_clock()
    original=pcm(sourcefile);joined=b''.join(pcm(OUT/f'audio1-{i}.mp4') for i in range(4))
    assert joined[:len(original)]==original, name+': progressive decoded samples changed'
    assert not any(joined[len(original):]), name+': nonsilent tail'
    print('PASS',name,'exact progressive decoded samples and native readiness')

offsetfile=OUT/'dts-offset.mkv'
if not offsetfile.exists():
    run([ffmpeg,'-v','error','-n','-i',OUT/'source.mkv','-itsoffset','0.010','-i',OUT/'dts.mkv','-map','0:v:0','-map','1:a:0','-c','copy',offsetfile],timeout=30)
p=subprocess.run([str(binary),str(OUT),offsetfile.name],capture_output=True,text=True,timeout=120)
print(p.stdout,p.stderr,end='');p.check_returncode()
check_aac_clock()
original=bytes(480*6*4)+pcm(offsetfile)
joined=b''.join(pcm(OUT/f'audio1-{i}.mp4') for i in range(4))
assert joined[:len(original)]==original, 'DTS source start was shifted off its declared sample grid'
assert not any(joined[len(original):]), 'DTS offset fixture nonsilent tail'
print('PASS DTS track with nonzero source origin preserves exact decoded samples')

smallblock=OUT/'flac-small-block.mkv'
if not smallblock.exists():
    run([ffmpeg,'-v','error','-n','-i',OUT/'source.mkv','-c:v','copy','-c:a','flac','-frame_size','16',smallblock],timeout=30)
p=subprocess.run([str(binary),str(OUT),smallblock.name,'--reject'],capture_output=True,text=True,timeout=60)
print(p.stdout,p.stderr,end='');p.check_returncode()


truehd441=OUT/'truehd441.mkv'
if not truehd441.exists():
    run([ffmpeg,'-v','error','-n','-i',OUT/'source.mkv','-c:v','copy','-c:a','truehd','-ar','44100','-strict','-2',truehd441],timeout=30)
p=subprocess.run([str(binary),str(OUT),truehd441.name,'--reject'],capture_output=True,text=True,timeout=60)
print(p.stdout,p.stderr,end='');p.check_returncode()
