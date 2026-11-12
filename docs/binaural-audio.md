# Binaural headphones

The per-video **Binaural headphones** option places labelled 5.1, 5.1(side), or
7.1 channels at fixed virtual loudspeakers for headphone listening. It is off
by default. It produces AAC stereo even when Lossless audio is selected; this
processed track does not preserve original surround samples or object metadata.
Stereo, unlabelled layouts, other surround arrangements, live/HLS inputs and
video re-encoding are rejected explicitly. Per-listener results vary; this is a
fixed generic head model without head tracking or headphone calibration.

Video packets are copied. The rolling cache convolves only the requested audio
interval plus bounded history, supports seeking, and keeps delay, night mode and
text captions. Prepare the whole file before playback remains the explicit
backup when the input cannot provide an exact progressive sample clock.
FFmpeg must include `headphone`, `amovie`, `pan`, `aresample`, and `alimiter`.

## Measured responses and attribution

HRTF data: **Bill Gardner and Keith Martin, MIT Media Laboratory, 1994**.
Copyright 1994 MIT Media Laboratory. The authors provide the data free with no
restrictions on use provided they are cited in research or commercial use.

Source and terms: <https://sound.media.mit.edu/resources/KEMAR.html>.
Archive: <https://sound.media.mit.edu/resources/KEMAR/diffuse.zip>.
Format and symmetry: <https://sound.media.mit.edu/resources/KEMAR/KEMAR-FAQ.txt>.
The four original `elev0/H0e000a.wav`, `H0e030a.wav`, `H0e090a.wav` and
`H0e150a.wav` files are embedded in `BinauralDownmix.swift`; no network download
is needed during playback. Each contains 128 interleaved signed 16-bit
little-endian stereo samples per ear at 44.1 kHz. The original rightward
measurements retain measured left/right order; ear-swapping produces the
symmetric leftward directions documented by the authors. Speaker positions are
front ±30°, side ±90°, back ±150° and center 0°.

FFmpeg resamples the responses to 48 kHz with the FIR integral corrected by
44,100/48,000. Interaural delays are retained. The headphone filter's built-in
-3 dB per channel attenuation plus 6 dB additional headroom controls summing;
LFE is retained equally in both ears at an additional -6 dB. A compensated
0.95 peak limiter prevents overload. The filter uses 1,024-sample FFT blocks;
its reblocked output is anchored back to the exact sample clock. Two extra AAC
frames supply encoder lookahead beyond each published cut and are discarded. A 300 ms preroll covers
the short FIR and limiter, expanded to 1.5 seconds when night mode is combined.

Headless verification: `python3 scripts/binaural-downmix-checks.py`.
Physical AirPlay output and subjective headphone listening require separate
acceptance; these checks establish media processing and native player readiness.
