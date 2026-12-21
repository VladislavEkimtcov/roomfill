import sys, wave, numpy as np
for p in sys.argv[1:]:
    with open(p, "rb") as f: b = f.read()
    fmt = b.index(b"fmt "); ch = int.from_bytes(b[fmt+10:fmt+12], "little"); bits = int.from_bytes(b[fmt+22:fmt+24], "little")
    i = b.index(b"data"); n = int.from_bytes(b[i+4:i+8], "little")
    y = np.frombuffer(b[i+8:i+8+n], np.float32 if bits == 32 else np.int16).reshape(-1, ch).astype(np.float64)
    if bits == 16: y /= 32768
    e = (y ** 2).sum(0); print(f"{p.split(chr(92))[-1]:22s} " + "  ".join(f"{k} {100*v/e.sum():5.1f}%" for k, v in zip(["FL","FR","C","LFE","SL","SR"], e)) + f"   peak {np.abs(y).max():.3f}")
