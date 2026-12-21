"""Checks offline masks: alignment (lag of best correlation with true speech activity),
streaming-vs-full agreement, and speech/non-speech separation."""
import sys, numpy as np
d = np.load(sys.argv[1]); act = np.load(sys.argv[2])
band = slice(6, 80)  # 300 Hz .. 4 kHz bins (deep-filter region)
for name in ("full", "stream"):
    m = d[name][:, band].mean(1); n = min(len(m), len(act))
    a = np.log10(act[:n] + 1e-9)
    best = []
    for lag in range(-6, 7):
        x = m[max(0, lag):n + min(0, lag)]; y = a[max(0, -lag):n - max(0, lag)]
        best.append((np.corrcoef(x, y)[0, 1], lag))
    c, lag = max(best)
    sp = act[:n] > 1e-4; quiet = act[:n] < 1e-7
    print(f"{name:6s}: best corr {c:.3f} at lag {lag:+d} frames (0 = aligned); mask speech {m[:n][sp].mean():.2f} vs no-speech {m[:n][quiet].mean():.2f}")
s, f = d["stream"][:, band].mean(1), d["full"][:, band].mean(1)
print(f"stream vs full: corr {np.corrcoef(s[50:], f[50:])[0,1]:.3f}, mean abs diff {np.abs(s[50:]-f[50:]).mean():.3f}")
