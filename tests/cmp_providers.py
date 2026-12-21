import sys, numpy as np, wave
sys.path.insert(0, __import__("os").path.join(__import__("os").path.dirname(__import__("os").path.abspath(__file__)), "..", "src", "sidecar"))
import roomfill_ai as R
D = sys.argv[1] if len(sys.argv) > 1 else "."   # folder with testmix.wav + activity.npy (tests/make_testmix.py)
with wave.open(D + r"\testmix.wav") as w:
    x = np.frombuffer(w.readframes(w.getnframes()), np.int16).astype(np.float32).reshape(-1, 2) / 32768
mid = x.mean(1); act = np.load(D + r"\activity.npy")
feat = R.Features(); fe, fs = zip(*[feat.push(mid[f*480:(f+1)*480]) for f in range(len(mid)//480)])
fe, fs = np.stack(fe), np.stack(fs)
print("feat_erb mean/std", fe.mean(), fe.std(), " feat_spec std", fs.std())
cpu, dml = R.Model("cpu"), R.Model("dml")
for S0 in (400, 1000):
    sl = slice(S0, S0 + 32)
    mc, lc = cpu.run(fe[sl], fs[sl]); md, ld = dml.run(fe[sl], fs[sl])
    print(f"S0={S0}: cpu-dml max|dm| {np.abs(mc-md).max():.4f}  lsnr cpu {lc[-4:].round(1)} dml {ld[-4:].round(1)}")
mc, lc = cpu.run(fe, fs)
sp = act[:len(mc)] > 1e-4; q = act[:len(mc)] < 1e-7
m = mc[:, 4:20].mean(1)
for lag in (0, 2):
    mm = m[lag:]; n = len(mm)
    print(f"cpu full-file lag {lag}: mask speech {mm[sp[:n]].mean():.2f} vs quiet {mm[q[:n]].mean():.2f}; lsnr speech {lc[lag:][sp[:n]].mean():.1f} quiet {lc[lag:][q[:n]].mean():.1f}")
