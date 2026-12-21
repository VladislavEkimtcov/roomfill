"""Synthetic scene clips (48 kHz stereo, 10 s each) for the scene classifier: music, rain."""
import sys, wave, numpy as np
d = sys.argv[1]; sr = 48000; rng = np.random.default_rng(5); t = np.arange(10 * sr) / sr
def wr(name, L, R):
    x = np.stack([L, R], 1); x = x / np.abs(x).max() * 0.6
    with wave.open(f"{d}\\{name}.wav", "wb") as w:
        w.setnchannels(2); w.setsampwidth(2); w.setframerate(sr); w.writeframes((x * 32767).astype(np.int16).tobytes())
# music: chord progression of plucked harmonic tones + kick/hat
m = np.zeros_like(t)
chords = [[261.6, 329.6, 392.0], [220.0, 261.6, 329.6], [174.6, 220.0, 261.6], [196.0, 246.9, 293.7]]
for k in range(20):
    s = int(k * 0.5 * sr); f0s = chords[(k // 2) % 4]; tt = t[: sr] 
    for f0 in f0s:
        tone = sum(np.sin(2 * np.pi * f0 * h * tt) / h for h in range(1, 6)) * np.exp(-tt * 3)
        m[s: s + sr] += tone[: len(m) - s]
    m[s: s + 2400] += np.sin(2 * np.pi * 60 * t[:2400]) * np.exp(-t[:2400] * 40) * 3
wr("scene_music", m, np.roll(m, 240))
# rain: dense random droplets (short decaying noise bursts) over pink-ish hiss, decorrelated L/R
def rain(seed):
    r = np.random.default_rng(seed); x = r.standard_normal(len(t)) * 0.05
    X = np.fft.rfft(x); f = np.fft.rfftfreq(len(x), 1 / sr); X *= (f > 400) / np.sqrt(np.maximum(f, 1) / 1000); x = np.fft.irfft(X, len(x))
    for p in r.integers(0, len(t) - 600, 3000):
        x[p: p + 600] += r.standard_normal(600) * np.exp(-np.arange(600) / 60) * r.uniform(0.05, 0.4)
    return x
wr("scene_rain", rain(1), rain(2))
print("ok")
