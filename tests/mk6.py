# 6ch float WAV with the stereo test mix on FL/FR (what the post-mix stage sees for a stereo stream)
import sys, wave, numpy as np
with wave.open(sys.argv[1]) as w: x = np.frombuffer(w.readframes(w.getnframes()), np.int16).astype(np.float32).reshape(-1, 2) / 32768
y = np.zeros((len(x), 6), np.float32); y[:, :2] = x
with wave.open(sys.argv[2], "wb") as w:
    w.setnchannels(6); w.setsampwidth(2); w.setframerate(48000); w.writeframes((y * 32767).astype(np.int16).tobytes())
