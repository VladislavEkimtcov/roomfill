"""Roomfill AI sidecar: DeepFilterNet3 dialogue masks for the Roomfill upmixer.

Runs as the signed-in user (scheduled task at logon, pythonw). Reads the stereo
audio that Roomfill.dll (inside audiodg.exe) publishes to shared memory, runs
DeepFilterNet3's encoder + ERB decoder on the GPU (onnxruntime DirectML) over a
sliding window, and writes a per-bin dialogue mask back. The plugin never waits
for it: stop this process and the upmix carries on without AI.

Yields the GPU when the machine is under load and VLC is not playing.

  pythonw roomfill_ai.py                run (normally from the scheduled task)
  python  roomfill_ai.py --offline a.wav --save masks.npz   process a file, no shared memory
  python  roomfill_ai.py --bench        time the model on each provider
"""
import argparse
import collections
import ctypes
import ctypes.wintypes as wt
import logging
import logging.handlers
import os
import sys
import threading
import time

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.environ.get("ROOMFILL_ROOT", r"C:\ProgramData\Roomfill")
MODEL_DIR = os.path.join(ROOT, "models", "dfn3")
SCENE_DIR = os.path.join(ROOT, "models", "yamnet")
LOG_PATH = os.path.join(ROOT, "logs", "roomfill-ai.log")

# ---- shared memory layout (mirror of plugin/shm_layout.h) -------------------
SHM_NAME = "Global\\RoomfillUpmix-v3"
MAGIC, VERSION = 0x31464D52, 3
HOP, FFT, BINS, RING = 480, 960, 481, 64
OFF_INIDX = 512
OFF_MASKIDX = OFF_INIDX + 8 * RING
OFF_INDATA = OFF_MASKIDX + 8 * RING
OFF_MASKDATA = OFF_INDATA + 4 * RING * 2 * HOP
SHM_SIZE = OFF_MASKDATA + 4 * RING * BINS
MODE_NAMES = {0: "off", 1: "upmix", 2: "discrete", 3: "silent", 4: "narrow"}
SIDE_NONE, SIDE_ACTIVE, SIDE_YIELDING, SIDE_IDLE = 0, 1, 2, 3

log = logging.getLogger("roomfill")


class Shm:
    """Opens the plugin's section (never creates it)."""

    def __init__(self):
        k32 = ctypes.WinDLL("kernel32", use_last_error=True)
        k32.OpenFileMappingW.restype = wt.HANDLE
        k32.OpenFileMappingW.argtypes = [wt.DWORD, wt.BOOL, wt.LPCWSTR]
        k32.MapViewOfFile.restype = ctypes.c_void_p
        k32.MapViewOfFile.argtypes = [wt.HANDLE, wt.DWORD, wt.DWORD, wt.DWORD, ctypes.c_size_t]
        k32.GetTickCount64.restype = ctypes.c_uint64
        self.k32 = k32
        FILE_MAP_ALL_ACCESS = 0xF001F
        self.h = k32.OpenFileMappingW(FILE_MAP_ALL_ACCESS, False, SHM_NAME)
        if not self.h:
            raise OSError(ctypes.get_last_error(), "plugin shared memory not found (is Roomfill loaded and playing?)")
        addr = k32.MapViewOfFile(self.h, FILE_MAP_ALL_ACCESS, 0, 0, SHM_SIZE)
        if not addr:
            raise OSError(ctypes.get_last_error(), "MapViewOfFile failed")
        buf = (ctypes.c_uint8 * SHM_SIZE).from_address(addr)
        self.raw = np.frombuffer(buf, dtype=np.uint8)
        u32 = lambda off: self.raw[off:off + 4].view(np.uint32)
        i64 = lambda off: self.raw[off:off + 8].view(np.int64)
        u64 = lambda off: self.raw[off:off + 8].view(np.uint64)
        f32 = lambda off, n=1: self.raw[off:off + 4 * n].view(np.float32)
        self.magic, self.version, self.rate = u32(0), u32(4), u32(8)
        self.owner, self.mode = u32(24), u32(28)
        self.writer, self.plugin_beat = i64(32), u64(40)
        self.mask_frame, self.side_beat = i64(48), u64(56)
        self.side_state, self.nn_weight, self.infer_ms, self.limiter_db = u32(64), f32(68), f32(72), f32(76)
        self.side_pid, self.mask_age, self.hops, self.channels = u32(80), f32(84), u64(88), u32(96)
        self.params = f32(104, 12)
        self.scene_delta, self.scene_id, self.scene_score, self.scene_applied = f32(152, 3), u32(164), f32(168, 4), f32(184, 3)
        self.tele_f, self.tele_flags, self.tele_g, self.tele_beat = f32(196, 4), u32(212), f32(216, 4), u64(232)
        self.in_idx = self.raw[OFF_INIDX:OFF_MASKIDX].view(np.int64)
        self.mask_idx = self.raw[OFF_MASKIDX:OFF_INDATA].view(np.int64)
        self.in_data = self.raw[OFF_INDATA:OFF_MASKDATA].view(np.float32).reshape(RING, 2, HOP)
        self.mask_data = self.raw[OFF_MASKDATA:SHM_SIZE].view(np.float32).reshape(RING, BINS)
        h = self.h
        if int(self.magic[0]) != MAGIC or int(self.version[0]) != VERSION:
            del buf, u32, i64, u64, f32
            self.__dict__ = {}                        # drop every view before unmapping
            k32.UnmapViewOfFile.argtypes = [ctypes.c_void_p]; k32.CloseHandle.argtypes = [wt.HANDLE]
            k32.UnmapViewOfFile(addr); k32.CloseHandle(h)
            raise OSError(0, "shared memory has wrong magic/version")

    def now(self):
        return int(self.k32.GetTickCount64())


# ---- DeepFilterNet3 features (port of libDF lib.rs / tract.rs) ---------------
def freq2erb(f):
    return 9.265 * np.log1p(f / (24.7 * 9.265))


def erb2freq(e):
    return 24.7 * 9.265 * (np.exp(e / 9.265) - 1.0)


def erb_fb(sr=48000, fft_size=960, nb_bands=32, min_nb_freqs=2):
    nyq = sr // 2
    freq_width = sr / fft_size
    lo, hi = freq2erb(0.0), freq2erb(nyq)
    step = (hi - lo) / nb_bands
    erb = [0] * nb_bands
    prev, over = 0, 0
    for i in range(1, nb_bands + 1):
        f = erb2freq(lo + i * step)
        fb = int(round(f / freq_width))
        nb = fb - prev - over
        if nb < min_nb_freqs:
            over = min_nb_freqs - nb
            nb = min_nb_freqs
        else:
            over = 0
        erb[i - 1] = nb
        prev = fb
    erb[-1] += 1
    too_large = sum(erb) - (fft_size // 2 + 1)
    if too_large > 0:
        erb[-1] -= too_large
    assert sum(erb) == fft_size // 2 + 1
    return np.array(erb)


def calc_norm_alpha(sr=48000, hop=480, tau=1.0):
    alpha = np.float32(np.exp(-(hop / sr) / tau))
    a, prec = 1.0, 3
    while a >= 1.0:
        a = round(float(alpha) * 10 ** prec) / 10 ** prec
        prec += 1
    return np.float32(a)


class Features:
    """Causal per-frame DFN3 features from mono hops of 480 samples."""

    NB_ERB, NB_DF = 32, 96

    def __init__(self):
        n = np.arange(FFT)
        s = np.sin(0.5 * np.pi * (n + 0.5) / (FFT // 2))
        self.window = np.sin(0.5 * np.pi * s * s).astype(np.float32)
        self.wnorm = np.float32(1.0 / (FFT ** 2 / (2 * HOP)))
        self.erb = erb_fb()
        self.band_of_bin = np.repeat(np.arange(self.NB_ERB), self.erb)       # 481 -> band index
        self.alpha = calc_norm_alpha()
        self.reset()

    def reset(self):
        self.hist = np.zeros(FFT, np.float32)
        self.mean_state = np.linspace(-60.0, -90.0, self.NB_ERB).astype(np.float32)
        self.unit_state = np.linspace(0.001, 0.0001, self.NB_DF).astype(np.float32)

    def push(self, hop_samples):
        self.hist[:-HOP] = self.hist[HOP:]
        self.hist[-HOP:] = hop_samples
        X = np.fft.rfft(self.hist * self.window).astype(np.complex64) * self.wnorm
        p = (X.real ** 2 + X.imag ** 2)
        band = np.add.reduceat(p, np.r_[0, np.cumsum(self.erb)[:-1]]) / self.erb
        e = 10.0 * np.log10(band + 1e-10)
        a = self.alpha
        self.mean_state = e * (1 - a) + self.mean_state * a
        f_erb = ((e - self.mean_state) / 40.0).astype(np.float32)
        x = X[: self.NB_DF]
        self.unit_state = np.abs(x) * (1 - a) + self.unit_state * a
        x = x / np.sqrt(self.unit_state)
        f_spec = np.stack([x.real, x.imag]).astype(np.float32)               # [2, 96]
        return f_erb, f_spec, X[: self.NB_DF].copy()

    def expand(self, m32):
        return m32[..., self.band_of_bin]


class Model:
    """enc + erb_dec + df_dec. Returns a per-bin dialogue mask for each frame in the window.

    DeepFilterNet3 only uses its ERB mask above bin 96 (~4.8 kHz). Below that its deep-filter
    decoder predicts a 5-tap complex filter per bin; the dialogue mask there is |filtered| / |input|.
    """

    DF_ORDER, DF_LOOKAHEAD, NB_DF = 5, 2, 96

    def __init__(self, provider="dml", window=None):
        import onnxruntime as ort
        so = ort.SessionOptions()
        so.log_severity_level = 3
        if window:
            # a fixed sequence length lets DirectML compile once (other lengths were 6-10x slower)
            so.add_free_dimension_override_by_name("S", window)
        provs = ["DmlExecutionProvider", "CPUExecutionProvider"] if provider == "dml" else ["CPUExecutionProvider"]
        if provider == "cpu":
            so.intra_op_num_threads = 1
        mk = lambda f: ort.InferenceSession(os.path.join(MODEL_DIR, f), so, providers=provs)
        self.enc, self.erb_dec, self.df_dec = mk("enc.onnx"), mk("erb_dec.onnx"), mk("df_dec.onnx")
        self.provider = self.enc.get_providers()[0]

    def run(self, f_erb, f_spec):
        """f_erb [S,32], f_spec [S,2,96] -> erb mask [S,32], df coefs [S,96,5] complex, lsnr [S]"""
        fe = np.ascontiguousarray(f_erb[None, None])
        fs = np.ascontiguousarray(f_spec.transpose(1, 0, 2))[None]
        e0, e1, e2, e3, emb, c0, lsnr = self.enc.run(None, {"feat_erb": fe, "feat_spec": fs})
        (m,) = self.erb_dec.run(None, {"emb": emb, "e3": e3, "e2": e2, "e1": e1, "e0": e0})
        coefs = self.df_dec.run(None, {"emb": emb, "c0": c0})[0]
        S = f_erb.shape[0]
        c = coefs.reshape(S, self.NB_DF, self.DF_ORDER, 2)
        return m[0, 0], c[..., 0] + 1j * c[..., 1], lsnr.reshape(-1)[:S]

    @classmethod
    def dialog_mask(cls, X, coefs, erb_mask_bins, lsnr, t, i):
        """Mask for frame t (window index t) from model output index i (= t + lookahead).
        X: [S,96] complex spectra of the window."""
        if lsnr[i] < -10.0:
            return np.zeros(BINS, np.float32)          # DFN: no speech at all
        mask = erb_mask_bins[i].astype(np.float32).copy()
        if lsnr[i] > 30.0:
            mask[: cls.NB_DF] = 1.0                    # DFN: clean speech, leave untouched
            return mask
        S = X.shape[0]
        y = np.zeros(cls.NB_DF, np.complex64)
        for j in range(cls.DF_ORDER):                  # taps on frames t-2 .. t+2
            tt = t - (cls.DF_ORDER - 1 - cls.DF_LOOKAHEAD) + j
            if 0 <= tt < S:
                y += X[tt] * coefs[i, :, j]
        mask[: cls.NB_DF] = np.clip(np.abs(y) / (np.abs(X[t]) + 1e-9), 0.0, 1.0)
        return mask


class Streamer:
    """Sliding-window inference over a fixed window. Model output index i belongs to frame i-LOOKAHEAD
    of the window (the exported encoder has no internal lookahead shift)."""

    LOOKAHEAD = 2

    def __init__(self, model, window=32, stride=4):
        self.model, self.window, self.stride = model, window, stride
        self.feat = Features()
        self.reset()

    def reset(self):
        self.feat.reset()
        z = lambda: collections.deque(maxlen=self.window)
        self.fe, self.fs, self.X, self.frames = z(), z(), z(), z()
        self.pending = 0

    def push(self, frame_idx, mid_hop):
        e, s, x = self.feat.push(mid_hop)
        self.fe.append(e); self.fs.append(s); self.X.append(x); self.frames.append(frame_idx)
        self.pending += 1

    def ready(self):
        return self.pending >= self.stride and len(self.fe) >= 8

    def infer(self):
        """Returns list of (frame_idx, bin_mask[481]) for the newest `stride` decodable frames."""
        self.pending = 0
        n = len(self.fe)
        pad = self.window - n                              # always feed exactly `window` frames
        fe = np.stack(self.fe); fs = np.stack(self.fs); X = np.stack(self.X)
        if pad:
            fe = np.concatenate([np.zeros((pad, 32), np.float32), fe])
            fs = np.concatenate([np.zeros((pad, 2, 96), np.float32), fs])
            X = np.concatenate([np.zeros((pad, 96), np.complex64), X])
        m, coefs, lsnr = self.model.run(fe, fs)
        mb = self.feat.expand(m)
        out = []
        for i in range(max(self.LOOKAHEAD + pad, self.window - self.stride), self.window):
            t = i - self.LOOKAHEAD
            out.append((self.frames[t - pad], Model.dialog_mask(X, coefs, mb, lsnr, t, i)))
        return out


# ---- scene classifier (YAMNet) ----------------------------------------------
class SceneClassifier:
    """YAMNet (AudioSet, 521 classes) once a second on 16 kHz mono. Folds classes into four scenes and
    turns them into Center / Rear / DialogLock shifts relative to the user's tuning."""

    SCENES = ("speech", "music", "crowd", "nature")
    # (Center, Rear, DialogLock) shift per scene at full confidence
    DELTAS = {"speech": (0.10, -0.25, 0.10), "music": (-0.30, -0.10, -0.50),
              "crowd": (-0.10, 0.20, 0.0), "nature": (-0.20, 0.20, 0.0)}
    CLASSES = {
        "speech": ["Speech", "Child speech, kid speaking", "Conversation", "Narration, monologue", "Male speech, man speaking",
                   "Female speech, woman speaking", "Whispering", "Speech synthesizer"],
        "music": ["Music"],
        "crowd": ["Crowd", "Hubbub, speech noise, speech babble", "Applause", "Cheering", "Chatter", "Clapping",
                  "Children playing", "Stadium"],
        "nature": ["Rain", "Raindrop", "Rain on surface", "Thunderstorm", "Thunder", "Wind", "Rustling leaves", "Stream",
                   "Ocean", "Waves, surf", "Water", "Bird", "Bird vocalization, bird call, bird song", "Insect", "Cricket",
                   "Fire", "Crackle", "Wind noise (microphone)"],
    }
    WIN = 15600

    def __init__(self, provider="dml"):
        import csv
        import onnxruntime as ort
        names = [r[2] for r in list(csv.reader(open(os.path.join(SCENE_DIR, "yamnet_class_map.csv"), encoding="utf-8")))[1:]]
        idx = {n: i for i, n in enumerate(names)}
        self.sets = {k: [idx[n] for n in v if n in idx] for k, v in self.CLASSES.items()}
        so = ort.SessionOptions(); so.log_severity_level = 3
        provs = ["DmlExecutionProvider", "CPUExecutionProvider"] if provider == "dml" else ["CPUExecutionProvider"]
        if provider == "cpu":
            so.intra_op_num_threads = 1
        self.sess = ort.InferenceSession(os.path.join(SCENE_DIR, "yamnet.onnx"), so, providers=provs)
        self.inp = self.sess.get_inputs()[0].name
        # 48k -> 16k: 96-tap windowed-sinc lowpass at 7 kHz, polyphase by 3
        n = np.arange(96) - 47.5
        h = np.sinc(2 * 7000 / 48000 * n) * np.hamming(96)
        self.fir = (h / h.sum()).astype(np.float32)
        self.reset()

    def reset(self):
        self.x48 = np.zeros(95, np.float32)
        self.ring = np.zeros(self.WIN, np.float32)
        self.hops = 0
        self.score = np.zeros(4, np.float32)
        self.ms = 0.0

    def push(self, mid_hop):
        x = np.concatenate([self.x48, mid_hop.astype(np.float32)])
        y = np.convolve(x, self.fir, mode="valid")[::3]          # 160 samples
        self.x48 = x[-95:]
        self.ring[:-len(y)] = self.ring[len(y):]
        self.ring[-len(y):] = y
        self.hops += 1

    def due(self):
        return self.hops >= 100

    def classify(self):
        self.hops = 0
        t = time.perf_counter()
        p = self.sess.run(None, {self.inp: self.ring})[0][0]
        self.ms = (time.perf_counter() - t) * 1000
        raw = np.array([p[self.sets[k]].max() if self.sets[k] else 0.0 for k in self.SCENES], np.float32)
        if float(np.abs(self.ring).max()) < 1e-4:
            raw[:] = 0                                            # near-silence: no scene
        self.score = 0.7 * self.score + 0.3 * raw                 # ~3 s memory
        w = self.score
        d = sum(w[i] * np.array(self.DELTAS[k]) for i, k in enumerate(self.SCENES)) / max(1.0, float(w.sum()))
        top = int(w.argmax())
        return d.astype(np.float32), (top + 1 if w[top] > 0.3 else 0), self.score.copy(), raw


# ---- load monitor / yield policy --------------------------------------------
class LoadMonitor(threading.Thread):
    """yield = high load AND VLC not actively playing. High load = sustained other-process CPU,
    sustained GPU, a running Steam game, or an exclusive-fullscreen D3D app."""

    def __init__(self):
        super().__init__(daemon=True)
        self.yielding = False
        self.reason = ""
        self.vlc_active = False
        self.infer_duty = 0.0          # fraction of wall time we spend in inference (set by main loop)
        self.tele = dict(cpu=0.0, gpu=-1.0, own_cpu=0.0, own_mb=0.0, flags=0, vram=-1.0, vram_tot=-1.0, temp=-1.0)
        self.gpu_flags = 0             # 8 dialogue model on GPU, 16 scene model on GPU, 32 scene model loaded (set by serve)
        self.hist = collections.deque(maxlen=4)
        self.calm_since = time.monotonic()

    def run(self):
        import psutil
        try:
            import comtypes
            comtypes.CoInitialize()
            from pycaw.pycaw import AudioUtilities
        except Exception as e:  # noqa: BLE001
            AudioUtilities = None
            log.warning("pycaw unavailable (%s): VLC detection off", e)
        nvml = None
        try:
            import pynvml
            pynvml.nvmlInit()
            nvml = (pynvml, pynvml.nvmlDeviceGetHandleByIndex(0))
        except Exception as e:  # noqa: BLE001
            log.warning("NVML unavailable (%s): GPU load not watched", e)
        me = psutil.Process()
        ncpu = psutil.cpu_count() or 1
        psutil.cpu_percent(None); me.cpu_percent(None)
        shell32 = ctypes.WinDLL("shell32")
        while True:
            time.sleep(1.0)
            try:
                own = me.cpu_percent(None)
                cpu_other = max(0.0, psutil.cpu_percent(None) - own / ncpu)
                gpu = gpu_other = -1.0
                if nvml:
                    gpu = float(nvml[0].nvmlDeviceGetUtilizationRates(nvml[1]).gpu)
                    gpu_other = max(0.0, gpu - 100.0 * self.infer_duty)
                steam_game = steam_running_app()
                quns = ctypes.c_int(0)
                d3d_full = shell32.SHQueryUserNotificationState(ctypes.byref(quns)) == 0 and quns.value == 3
                self.vlc_active = vlc_playing(AudioUtilities)
                t = self.tele
                t["cpu"], t["gpu"] = cpu_other, gpu
                t["own_cpu"], t["own_mb"] = own / ncpu, me.memory_info().rss / 2**20
                t["flags"] = (1 if self.vlc_active else 0) | (2 if steam_game else 0) | (4 if d3d_full else 0) | self.gpu_flags
                if nvml:
                    mem = nvml[0].nvmlDeviceGetMemoryInfo(nvml[1])
                    t["vram"], t["vram_tot"] = mem.used / 2**20, mem.total / 2**20
                    t["temp"] = float(nvml[0].nvmlDeviceGetTemperature(nvml[1], 0))
                hot = []
                if cpu_other > 85: hot.append(f"cpu {cpu_other:.0f}%")
                if gpu_other > 75: hot.append(f"gpu {gpu_other:.0f}%")
                self.hist.append(bool(hot))
                sustained = sum(self.hist) >= 3
                reasons = (hot if sustained else []) + ([f"steam app {steam_game}"] if steam_game else []) + (["d3d fullscreen"] if d3d_full else [])
                high = bool(reasons)
                now = time.monotonic()
                if high and not self.vlc_active:
                    if not self.yielding:
                        log.info("yielding GPU: %s (VLC idle)", ", ".join(reasons))
                    self.yielding, self.reason = True, ", ".join(reasons)
                    self.calm_since = now
                elif self.yielding and (self.vlc_active or now - self.calm_since > 5.0):
                    log.info("resuming AI (%s)", "VLC playing" if self.vlc_active else "load dropped")
                    self.yielding, self.reason = False, ""
            except Exception as e:  # noqa: BLE001
                log.warning("load monitor: %s", e)


    def publish(self, shm):
        t = self.tele
        shm.tele_f[:] = (t["cpu"], t["gpu"], t["own_cpu"], t["own_mb"])
        shm.tele_flags[0] = t["flags"]
        shm.tele_g[:] = (t["vram"], t["vram_tot"], t["temp"], 100.0 * self.infer_duty)
        shm.tele_beat[0] = shm.now()
        r = (self.reason if self.yielding else "").encode("ascii", "replace")[:15]
        shm.raw[240:256] = np.frombuffer(r.ljust(16, b"\0"), np.uint8)


def steam_running_app():
    try:
        import winreg
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam") as k:
            return int(winreg.QueryValueEx(k, "RunningAppID")[0])
    except OSError:
        return 0


def vlc_playing(AudioUtilities):
    if AudioUtilities is None:
        return False
    try:
        for s in AudioUtilities.GetAllSessions():
            p = s.Process
            if p is not None and p.name().lower() == "vlc.exe" and s._ctl.GetState() == 1:   # AudioSessionStateActive
                return True
    except Exception:  # noqa: BLE001
        pass
    return False


def rate_ok(rate):
    """The models know 48 kHz only; 44.1 is close enough. At 96 kHz they would steer the wrong frequencies."""
    return 44000 <= rate <= 48100


# ---- main loop ---------------------------------------------------------------
def serve(args):
    model = Model(args.provider, args.window)
    log.info("model on %s, window %d, stride %d", model.provider, args.window, args.stride)
    st = Streamer(model, args.window, args.stride)
    scene = None
    if not args.no_scene:
        try:
            scene = SceneClassifier(args.provider)
            log.info("scene classifier (YAMNet) on %s", scene.sess.get_providers()[0])
        except Exception as e:  # noqa: BLE001
            log.warning("scene classifier unavailable (%s): fixed tuning only", e)
    mon = LoadMonitor()
    mon.gpu_flags = (8 if "Dml" in model.provider else 0) | (16 if scene and "Dml" in scene.sess.get_providers()[0] else 0) | (32 if scene else 0)
    mon.start()
    next_tele = 0.0
    shm = None
    last = -1
    times = collections.deque(maxlen=500)
    duty_t0, duty_busy = time.perf_counter(), 0.0
    next_report = time.monotonic() + 60
    while True:
        if shm is None:
            try:
                shm = Shm()
                shm.side_pid[0] = os.getpid()
                log.info("attached to plugin shared memory")
            except OSError:
                time.sleep(2.0)
                continue
        now = shm.now()
        shm.side_beat[0] = now
        el = time.perf_counter() - duty_t0
        if el > 2.0:
            mon.infer_duty, duty_busy, duty_t0 = duty_busy / el, 0.0, time.perf_counter()
        if time.monotonic() > next_tele:
            mon.publish(shm)
            next_tele = time.monotonic() + 0.5
        plugin_alive = now - int(shm.plugin_beat[0]) < 1000
        if not plugin_alive or int(shm.mode[0]) != 1 or not rate_ok(int(shm.rate[0])):
            shm.side_state[0] = SIDE_IDLE
            shm.scene_delta[:] = 0
            last = -1
            time.sleep(0.05)
            continue
        if mon.yielding:
            shm.side_state[0] = SIDE_YIELDING
            last = -1
            time.sleep(0.1)
            continue
        shm.side_state[0] = SIDE_ACTIVE
        w = int(shm.writer[0])
        if last < 0 or w - last > RING - 8 or w < last:
            st.reset()
            if scene:
                scene.reset()
            last = max(-1, w - 16)                         # warm up on the newest ~160 ms
        for f in range(last + 1, w + 1):
            slot = f % RING
            if int(shm.in_idx[slot]) != f:
                continue
            d = shm.in_data[slot]
            mid = 0.5 * (d[0] + d[1])
            st.push(f, mid)
            if scene:
                scene.push(mid)
        last = w
        if st.ready():
            t = time.perf_counter()
            for f, mask in st.infer():
                slot = f % RING
                shm.mask_idx[slot] = -1
                shm.mask_data[slot, :] = mask
                shm.mask_idx[slot] = f
                shm.mask_frame[0] = f
            dt = time.perf_counter() - t
            times.append(dt * 1000)
            shm.infer_ms[0] = dt * 1000
            duty_busy += dt
        if scene and scene.due():
            t = time.perf_counter()
            delta, sid, score, _ = scene.classify()
            shm.scene_delta[:] = delta
            shm.scene_score[:] = score
            if int(shm.scene_id[0]) != sid:
                log.info("scene -> %s (speech %.2f music %.2f crowd %.2f nature %.2f)", (("none",) + SceneClassifier.SCENES)[sid], *score)
            shm.scene_id[0] = sid
            duty_busy += time.perf_counter() - t
        if time.monotonic() > next_report and times:
            a = np.array(times)
            log.info("infer p50 %.1f ms p95 %.1f ms, duty %.0f%%, plugin AI weight %.2f, mask age %.0f frames, vlc %s",
                     np.median(a), np.percentile(a, 95), 100 * mon.infer_duty, float(shm.nn_weight[0]), float(shm.mask_age[0]), mon.vlc_active)
            next_report = time.monotonic() + 300
        time.sleep(0.004)


def offline(args):
    import wave
    with wave.open(args.offline) as wf:
        sr, ch, n = wf.getframerate(), wf.getnchannels(), wf.getnframes()
        x = np.frombuffer(wf.readframes(n), np.int16).astype(np.float32).reshape(-1, ch) / 32768.0
    assert sr == 48000, "48 kHz only"
    mid = x.mean(axis=1)
    hops = len(mid) // HOP
    # streaming (what the live sidecar does)
    st = Streamer(Model(args.provider, args.window), args.window, args.stride)
    stream = np.zeros((hops, BINS), np.float32)
    t0 = time.perf_counter()
    for f in range(hops):
        st.push(f, mid[f * HOP:(f + 1) * HOP])
        if st.ready():
            for g, m in st.infer():
                stream[g] = m
    el = time.perf_counter() - t0
    # full-context reference (one pass over the whole file, CPU)
    model = Model("cpu")
    feat = Features()
    fe, fs, X = (np.stack(a) for a in zip(*[feat.push(mid[f * HOP:(f + 1) * HOP]) for f in range(hops)]))
    m, coefs, lsnr = model.run(fe, fs)
    mb = feat.expand(m)
    full = np.zeros((hops, BINS), np.float32)
    for t in range(hops - Streamer.LOOKAHEAD):
        full[t] = Model.dialog_mask(X, coefs, mb, lsnr, t, t + Streamer.LOOKAHEAD)
    np.savez(args.save, stream=stream, full=full, lsnr=lsnr, erb=feat.erb)
    print(f"{hops} frames ({hops / 100:.0f} s audio) streamed in {el:.1f} s on {st.model.provider}; saved {args.save}")


def scene_file(args):
    import wave
    with wave.open(args.scene) as wf:
        ch, n = wf.getnchannels(), wf.getnframes()
        x = np.frombuffer(wf.readframes(n), np.int16).astype(np.float32).reshape(-1, ch) / 32768.0
    mid = x[:, :2].mean(axis=1)
    sc = SceneClassifier(args.provider)
    ms = []
    for f in range(len(mid) // HOP):
        sc.push(mid[f * HOP:(f + 1) * HOP])
        if sc.due():
            d, sid, score, raw = sc.classify(); ms.append(sc.ms)
            print(f"{(f + 1) / 100:5.1f}s  raw " + " ".join(f"{k} {v:.2f}" for k, v in zip(sc.SCENES, raw)) +
                  f"  -> {(('none',) + sc.SCENES)[sid]:6s}  shifts C {d[0]:+.2f} R {d[1]:+.2f} D {d[2]:+.2f}")
    print(f"YAMNet on {sc.sess.get_providers()[0]}: median {np.median(ms[1:]):.1f} ms per second of audio")


def selftest(args):
    """Loads both models, runs each once, prints the providers. Exit 0 = AI usable."""
    st = Streamer(Model(args.provider, args.window), args.window, args.stride)
    for f in range(args.window):
        st.push(f, (np.random.default_rng(f).standard_normal(HOP) * 0.01).astype(np.float32))
    t = time.perf_counter(); st.infer(); ms = (time.perf_counter() - t) * 1000
    print(f"dialogue model: {st.model.provider}, {ms:.1f} ms")
    try:
        sc = SceneClassifier(args.provider); sc.classify()
        print(f"scene model: {sc.sess.get_providers()[0]}, {sc.ms:.1f} ms")
    except Exception as e:  # noqa: BLE001
        print(f"scene model: unavailable ({e})")
    return 0


def bench(args):
    for prov in ("dml", "cpu"):
        for S in (16, 24, 32):
            model = Model(prov, S)
            fe = np.random.randn(S, 32).astype(np.float32) * 0.3
            fs = np.random.randn(S, 2, 96).astype(np.float32) * 0.03
            ts = []
            for _ in range(40):
                t = time.perf_counter(); model.run(fe, fs); ts.append(time.perf_counter() - t)
            ts = np.array(ts[5:]) * 1000
            print(f"{model.provider:22s} S={S:3d} median {np.median(ts):6.2f} ms  p95 {np.percentile(ts, 95):6.2f} ms")


def single_instance():
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    k32.CreateMutexW.restype = wt.HANDLE
    h = k32.CreateMutexW(None, False, "Local\\RoomfillAI-sidecar")
    if ctypes.get_last_error() == 183:   # ERROR_ALREADY_EXISTS
        sys.exit(0)
    return h


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--provider", choices=["dml", "cpu"], default="dml")
    ap.add_argument("--window", type=int, default=32)
    ap.add_argument("--stride", type=int, default=4)
    ap.add_argument("--offline")
    ap.add_argument("--save", default="masks.npz")
    ap.add_argument("--bench", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--no-scene", action="store_true", help="disable the YAMNet scene classifier")
    ap.add_argument("--scene", help="print per-second scenes for a 48 kHz WAV and exit")
    args = ap.parse_args()
    os.makedirs(os.path.dirname(LOG_PATH), exist_ok=True)
    handlers = [logging.handlers.RotatingFileHandler(LOG_PATH, maxBytes=1_000_000, backupCount=2)]
    if sys.stdout is not None:
        handlers.append(logging.StreamHandler(sys.stdout))
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s", handlers=handlers)
    if args.bench:
        return bench(args)
    if args.selftest:
        sys.exit(selftest(args))
    if args.offline:
        return offline(args)
    if args.scene:
        return scene_file(args)
    _mutex = single_instance()  # noqa: F841
    log.info("Roomfill AI sidecar starting (pid %d)", os.getpid())
    try:
        serve(args)
    except Exception:
        log.exception("sidecar crashed")
        raise


if __name__ == "__main__":
    main()
