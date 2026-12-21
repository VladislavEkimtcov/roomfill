"""Builds a 48 kHz stereo test mix with known dialogue timing:
centre-panned SAPI speech + decorrelated room reverb + ambience bed.
Writes testmix.wav, dialog_dry.wav (ground truth), ambience_only.wav, activity.npy."""
import sys, wave, numpy as np
src, outdir = sys.argv[1], sys.argv[2]
with wave.open(src) as w:
    assert w.getframerate() == 48000 and w.getnchannels() == 1
    sp = np.frombuffer(w.readframes(w.getnframes()), np.int16).astype(np.float32) / 32768
rng = np.random.default_rng(7)
sr = 48000
# speech with gaps: chop into ~2.5 s phrases separated by 1.5 s silence
phr, gap = int(2.5 * sr), int(1.5 * sr)
parts = []
for i in range(0, len(sp), phr):
    parts += [sp[i:i + phr], np.zeros(gap, np.float32)]
dry = np.concatenate([np.zeros(sr, np.float32)] + parts)[: 40 * sr]
n = len(dry)
def ir(seed):
    r = np.random.default_rng(seed); t = np.arange(int(0.6 * sr)) / sr
    h = r.standard_normal(len(t)) * np.exp(-t / 0.12); h[: int(0.01 * sr)] = 0; return (h / np.sqrt((h ** 2).sum()) * 0.35).astype(np.float32)
def conv(x, h):
    L = 1 << int(np.ceil(np.log2(len(x) + len(h))))
    return np.fft.irfft(np.fft.rfft(x, L) * np.fft.rfft(h, L), L)[: len(x)].astype(np.float32)
revL, revR = conv(dry, ir(1)), conv(dry, ir(2))
def pink(n, seed):
    r = np.random.default_rng(seed); X = np.fft.rfft(r.standard_normal(n)); f = np.arange(len(X)); f[0] = 1
    x = np.fft.irfft(X / np.sqrt(f), n); return (x / x.std()).astype(np.float32)
ambL, ambR = 0.03 * pink(n, 3), 0.03 * pink(n, 4)
L = 0.5 * dry + revL + ambL
R = 0.5 * dry + revR + ambR
peak = max(abs(L).max(), abs(R).max()); g = 0.7 / peak
def wr(path, chans):
    x = np.clip(np.stack(chans, 1) * g, -1, 1); x = (x * 32767).astype(np.int16)
    with wave.open(path, "wb") as w:
        w.setnchannels(x.shape[1]); w.setsampwidth(2); w.setframerate(sr); w.writeframes(x.tobytes())
wr(outdir + r"\testmix.wav", [L, R])
wr(outdir + r"\ambience_only.wav", [ambL, ambR])
wr(outdir + r"\dialog_dry.wav", [0.5 * dry, 0.5 * dry])
hops = n // 480
act = np.array([np.mean(dry[i * 480:(i + 1) * 480] ** 2) for i in range(hops)])
np.save(outdir + r"\activity.npy", act)
print(f"{n/sr:.1f} s, speech frames {np.mean(act > 1e-4)*100:.0f}%")
