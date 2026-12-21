"""Per-channel energy of a Roomfill 6ch output during dialogue vs gaps (ground truth activity)."""
import sys, wave, numpy as np
def load(p):
    with open(p, "rb") as f: b = f.read()
    i = b.index(b"data"); n = int.from_bytes(b[i+4:i+8], "little")
    return np.frombuffer(b[i+8:i+8+n], np.float32).reshape(-1, 6)
act = np.load(sys.argv[1])
names = ["FL", "FR", "C", "LFE", "SL", "SR"]
for p in sys.argv[2:]:
    y = load(p); hops = len(y) // 480
    e = (y[: hops * 480].reshape(hops, 480, 6) ** 2).mean(1)
    a = np.zeros(hops); a[2:] = act[: hops - 2]           # plugin latency: 2 hops
    sp, q = a > 1e-4, a < 1e-7
    sp[:500] = q[:500] = False                              # skip first 5 s (sidecar attach)
    tot = e.sum(1)
    sh = lambda m, c: 100 * e[m, c].sum() / tot[m].sum()
    print(f"{p}: during dialogue  C {sh(sp,2):4.1f}%  rears {sh(sp,4)+sh(sp,5):4.1f}%  fronts {sh(sp,0)+sh(sp,1):4.1f}%   |  in gaps  C {sh(q,2):4.1f}%  rears {sh(q,4)+sh(q,5):4.1f}%")
