# 8ch WAV with the stereo test mix on FL/FR
import sys, wave, numpy as np
with wave.open(sys.argv[1]) as w: x = np.frombuffer(w.readframes(w.getnframes()), np.int16).reshape(-1, 2)
y = np.zeros((len(x), 8), np.int16); y[:, :2] = x
with wave.open(sys.argv[2], "wb") as w: w.setnchannels(8); w.setsampwidth(2); w.setframerate(48000); w.writeframes(y.tobytes())
