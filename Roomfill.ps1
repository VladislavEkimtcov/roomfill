<#
Roomfill: one script that gives a Windows PC proper surround on an HDMI soundbar or receiver.

  * Real 5.1 / 7.1 (VLC, games, discs) passes through untouched.
  * Stereo is upmixed to 5.1 or 7.1 inside the Windows audio engine (Equalizer APO + the Roomfill plugin).
  * Optional AI on the GPU (DirectML, any DX12 card): DeepFilterNet3 keeps dialogue in the centre and
    out of the surrounds; YAMNet recognises the scene (talk, music, crowd, rain...) and adjusts the mix.
    It backs off when the PC is busy, unless VLC is playing.
  * A small keeper service hooks the output and puts it back into the best layout the soundbar accepts
    whenever it powers on (7.1, else 5.1); while the bar is off it waits. Nothing has to stay powered.

Run it again at any time: it repairs whatever is missing. Every download is pinned by SHA-256.

  .\Roomfill.ps1                      live dashboard once installed (signal path, meters, AI, mode keys); otherwise install
  .\Roomfill.ps1 install -Device "HDMI-NAME" -Layout 5.1 -NoAI -Atmos      install or repair (asks for admin)
  .\Roomfill.ps1 dashboard [-Once] | status | ai | dsp | off | toggle | surround | stereo
  .\Roomfill.ps1 uninstall [-RemoveEqualizerAPO]

https://github.com/VladislavEkimtcov/roomfill  (MIT)
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("", "install", "repair", "dashboard", "status", "ai", "dsp", "off", "toggle", "surround", "stereo", "uninstall")]
    [string]$Command = "",
    [string]$Device = "",
    [ValidateSet("auto", "7.1", "5.1")][string]$Layout = "auto",
    [ValidateSet("ai", "dsp", "off", "")][string]$Mode = "",
    [switch]$NoAI,
    [switch]$Atmos,
    [switch]$NoDesktop,
    [switch]$RemoveEqualizerAPO,
    [switch]$Once,                # dashboard: print one frame and exit
    [switch]$Quiet,               # mode/layout commands: print only the result line (used by the dashboard)
    [string]$Source = ""          # local folder with release assets (offline install / testing)
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ------------------------------------------------------------------------------------------ pins
$Version = "0.3.0"
$Rel = "https://github.com/VladislavEkimtcov/roomfill/releases/download/v$Version"
$Pins = @{
    EqualizerAPO = @{ Url = "https://sourceforge.net/projects/equalizerapo/files/1.4.2/EqualizerAPO-x64-1.4.2.exe/download"; Sha = "7403BE7427BBE1936A40DDED082829B6E217FC4F5990FEE5CBA501F0AE055AFA"; File = "EqualizerAPO-x64-1.4.2.exe" }
    Plugin       = @{ Url = "$Rel/Roomfill.dll"; Sha = "EC0E0AB3A11CD065F93F37CD5958581B83B686A89BEA667C11E926BE6879CDEE"; File = "Roomfill.dll" }
    Uv           = @{ Url = "https://github.com/astral-sh/uv/releases/download/0.14.0/uv-x86_64-pc-windows-msvc.zip"; Sha = "4599E5FCAB7F4EB1C1524C2EAD0A95F825971B5D32015CDC22477193B4B7E27F"; File = "uv-0.14.0.zip" }
    Dfn3         = @{ Url = "https://raw.githubusercontent.com/Rikorose/DeepFilterNet/84d57ec2c08fe08e68a13fb32a58cd7092060a0f/models/DeepFilterNet3_onnx.tar.gz"; Sha = "C94D91F70911001C946E0FABB4AA9ADC37045F45A03B56008CB0C8244CB63616"; File = "DeepFilterNet3_onnx.tar.gz" }
    Yamnet       = @{ Url = "$Rel/yamnet.onnx"; Sha = "854ACC1A4975BAC83443DE60F6CF0716532E57AED1044C10D732DC89639DBF96"; File = "yamnet.onnx" }
    YamnetMap    = @{ Url = "$Rel/yamnet_class_map.csv"; Sha = "CDF24D193E196D9E95912A2667051AE203E92A2BA09449218CCB40EF787C6DF2"; File = "yamnet_class_map.csv" }
}
$PythonVersion = "3.12.12"
$Requirements = @"
onnxruntime-directml==1.24.4
numpy==2.5.5
psutil==7.2.2
pycaw==20260927
comtypes==1.5.0
nvidia-ml-py==13.620.70
"@

# ------------------------------------------------------------------------------------------ paths
$Root = Join-Path $env:ProgramFiles "Roomfill"            # scripts, keeper, uv
$Data = Join-Path $env:ProgramData "Roomfill"             # config, logs, models, venv
$Conf = Join-Path $Data "keeper.conf"
$EqDir = $null
$Desktop = [Environment]::GetFolderPath("CommonDesktopDirectory")

function Say([string]$s, [string]$c = "Gray") { Write-Host $s -ForegroundColor $c }
function Ok([string]$s) { Say "  ok    $s" Green }
function Warn([string]$s) { Say "  warn  $s" Yellow }
function Step([string]$s) { Say "`n== $s" Cyan }

function Test-Admin { ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }

function Get-EqDir {
    $p = Get-ItemProperty HKLM:\SOFTWARE\EqualizerAPO -ErrorAction SilentlyContinue
    if ($p -and $p.InstallPath -and (Test-Path (Join-Path $p.InstallPath "EqualizerAPO.dll"))) { return $p.InstallPath }
    return $null
}

# Download (or take from -Source) and verify. Returns the local path.
function Get-Pinned($pin) {
    $cache = Join-Path $Data "downloads"; New-Item -ItemType Directory -Force $cache | Out-Null
    $dst = Join-Path $cache $pin.File
    if ($Source -and (Test-Path (Join-Path $Source $pin.File))) { Copy-Item (Join-Path $Source $pin.File) $dst -Force }
    if ((Test-Path $dst) -and (Get-FileHash $dst -Algorithm SHA256).Hash -eq $pin.Sha) { return $dst }
    $tries = 0
    while ($true) {
        $tries++
        try {
            Invoke-WebRequest -UseBasicParsing -UserAgent "Wget" -Uri $pin.Url -OutFile $dst
            $h = (Get-FileHash $dst -Algorithm SHA256).Hash
            if ($h -eq $pin.Sha) { return $dst }
            Remove-Item $dst -Force
            throw "checksum mismatch for $($pin.File): got $h"
        } catch {
            if ($tries -ge 3) { throw "download failed: $($pin.Url): $_" }
            Start-Sleep -Seconds (3 * $tries)
        }
    }
}

# Native tools write progress to stderr; under Windows PowerShell 5.1 with ErrorActionPreference=Stop
# that is a terminating error. Run them with Continue and judge by the exit code.
function Invoke-Native([string]$exe, [string[]]$argv) {
    $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    try { $out = & $exe @argv 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $old }
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = @($out) }
}

# ------------------------------------------------------------------------------------------ embedded sources
$SidecarPy = @'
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
        self.magic, self.version = u32(0), u32(4)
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
        if int(self.magic[0]) != MAGIC or int(self.version[0]) != VERSION:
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
        if not plugin_alive or int(shm.mode[0]) != 1:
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
'@
$KeeperCs = @'
// Roomfill keeper: keeps the TV/soundbar output hooked and in the best surround layout.
// C# 5 so the .NET Framework csc.exe that ships with Windows can build it:
//   csc /nologo /optimize /target:exe /out:RoomfillKeeper.exe Keeper.cs
//
// Runs as SYSTEM (scheduled task at startup). Reconciles on audio device events, keeper.conf changes and every 10 s:
//  1. Equalizer APO is hooked (SFX pre-mix + EFX post-mix, like DeviceSelector's Windows 10 default)
//     into every render endpoint whose name matches `device=` in keeper.conf, present or not, so a
//     TV that moves to another HDMI pin is picked up. Originals are saved under
//     HKLM\SOFTWARE\EqualizerAPO\Child APOs\{guid} exactly as DeviceSelector does, so either tool
//     can undo the other. Audiosrv is restarted when a hook on an active endpoint changes.
//  2. Active matching endpoints get the best layout the sink accepts right now: 7.1 (0x63F), then
//     5.1 (side 0x60F or back 0x3F), honouring `layout=` (auto | 7.1 | 5.1 | stereo). If the sink only
//     offers stereo (soundbar off, TV asleep) nothing is changed; when it comes back, the layout is.
//
//   RoomfillKeeper.exe            run (service-like loop)
//   RoomfillKeeper.exe --once     reconcile once, print what happened
//   RoomfillKeeper.exe --unhook   remove the hook from matching endpoints, restore originals
//   RoomfillKeeper.exe --status   print endpoints, hook state and formats
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.ServiceProcess;
using System.Text;
using System.Threading;
using Microsoft.Win32;

namespace Roomfill
{
    static class Keeper
    {
        const string PRE = "{EACD2258-FCAC-4FF4-B36D-419E924A6D79}";   // Equalizer APO pre-mix
        const string POST = "{EC1CC9CE-FAED-4822-828A-82A81A6F018F}";  // Equalizer APO post-mix
        const string FXK = "{d04e05a6-594b-4fb6-a80d-01af5eed7d1d}";
        static readonly string[] Slots = { FXK + ",1", FXK + ",2", FXK + ",5", FXK + ",6", FXK + ",7" }; // LFX GFX SFX MFX EFX
        const string ModesK = "{d3993a3f-99c2-4402-b5ec-a92a0367664b}";
        const string DefaultMode = "{C18E2F7E-933D-4965-B7D1-1EEF228D2AF3}";
        const string DisableEnh = "{1da5d803-d492-4edd-8c23-e0c0ffee7f0e},5";
        const string Title = "{b725f130-47ef-101a-a5f1-02608c9eebac},10";
        const string NameK = "{a45c254e-df1c-4efd-8020-67d146a850e0},2";      // PKEY_Device_DeviceDesc (connection name, e.g. the TV model)
        const string IfaceK = "{b3f8fa53-0004-438e-9003-51a46e139bfc},6";     // adapter name
        const string RenderRoot = @"SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render";
        const string ChildRoot = @"SOFTWARE\EqualizerAPO\Child APOs";

        static string DataDir = @"C:\ProgramData\Roomfill";
        static string ConfPath { get { return Path.Combine(DataDir, "keeper.conf"); } }
        static string LogPath { get { return Path.Combine(DataDir, "keeper.log"); } }
        static readonly AutoResetEvent Wake = new AutoResetEvent(false);
        static DateTime lastRestart = DateTime.MinValue;
        static bool verbose;

        static int Main(string[] args)
        {
            string mode = args.Length > 0 ? args[0] : "";
            verbose = mode != "";
            try
            {
                Directory.CreateDirectory(DataDir);
                if (mode == "--status") { Status(); return 0; }
                if (mode == "--unhook") { int n = Unhook(); RestartAudio("unhook"); Log("unhooked " + n + " endpoint(s)"); return 0; }
                if (mode == "--once") { Reconcile(); return 0; }
                Run();
                return 0;
            }
            catch (Exception e) { Log("fatal: " + e); return 1; }
        }

        // ------------------------------------------------------------------ config
        static Dictionary<string, string> Conf()
        {
            var d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            d["device"] = ""; d["layout"] = "auto"; d["sidemask"] = "0x60F"; d["hook"] = "1";
            try
            {
                foreach (string raw in File.ReadAllLines(ConfPath))
                {
                    string l = raw.Trim();
                    if (l.Length == 0 || l.StartsWith("#")) continue;
                    int i = l.IndexOf('=');
                    if (i > 0) d[l.Substring(0, i).Trim()] = l.Substring(i + 1).Trim();
                }
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            return d;
        }

        static void Log(string s)
        {
            string line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + s;
            if (verbose) Console.WriteLine(line);
            try
            {
                var fi = new FileInfo(LogPath);
                if (fi.Exists && fi.Length > 512 * 1024) { File.Copy(LogPath, LogPath + ".1", true); File.WriteAllText(LogPath, ""); }
                File.AppendAllText(LogPath, line + "\r\n");
            }
            catch (Exception) { }
        }

        // ------------------------------------------------------------------ main loop
        static void Run()
        {
            Log("keeper starting (pid " + System.Diagnostics.Process.GetCurrentProcess().Id + ")");
            IMMDeviceEnumerator en = (IMMDeviceEnumerator)new MMDeviceEnumerator();
            var client = new Notify();
            en.RegisterEndpointNotificationCallback(client);
            var fsw = new FileSystemWatcher(DataDir, "keeper.conf");
            fsw.Changed += delegate { Wake.Set(); };
            fsw.Created += delegate { Wake.Set(); };
            fsw.EnableRaisingEvents = true;
            while (true)
            {
                try { Reconcile(); } catch (Exception e) { Log("reconcile: " + e.Message); }
                Wake.WaitOne(10000);            // safety poll: eARC links come back without a device event
                Thread.Sleep(1500);            // debounce bursts of device events
                Wake.Reset();
            }
        }

        static void Reconcile()
        {
            var conf = Conf();
            string want = conf["device"];
            if (want.Length == 0) { if (verbose) Log("keeper.conf has no device= yet"); return; }
            bool hookWanted = conf["hook"] != "0";
            bool restart = false;
            foreach (Endpoint ep in Endpoints(want))
            {
                if (hookWanted && ApoInstalled())
                {
                    string what = Hook(ep.Guid);
                    if (what != null) { Log("hooked Equalizer APO into " + ep + ": " + what); if (ep.Active) restart = true; }
                }
                if (ep.Active) SetLayout(ep, conf);
            }
            if (restart) RestartAudio("new hook");
        }

        // ------------------------------------------------------------------ endpoints
        class Endpoint
        {
            public string Guid, Name, Adapter; public bool Active;
            public override string ToString() { return Name + " (" + Adapter + ") " + Guid + (Active ? " active" : " not present"); }
        }

        static List<Endpoint> Endpoints(string pattern)
        {
            var list = new List<Endpoint>();
            using (RegistryKey root = Registry.LocalMachine.OpenSubKey(RenderRoot))
            {
                foreach (string g in root.GetSubKeyNames())
                {
                    using (RegistryKey k = root.OpenSubKey(g))
                    using (RegistryKey p = root.OpenSubKey(g + @"\Properties"))
                    {
                        if (k == null || p == null) continue;
                        string name = p.GetValue(NameK) as string ?? "";
                        string adapter = p.GetValue(IfaceK) as string ?? "";
                        if (pattern != "*" && name.IndexOf(pattern, StringComparison.OrdinalIgnoreCase) < 0) continue;
                        object st = k.GetValue("DeviceState");
                        int state = st is int ? (int)st : 0;
                        var e = new Endpoint(); e.Guid = g; e.Name = name; e.Adapter = adapter; e.Active = (state & 0xF) == 1;
                        list.Add(e);
                    }
                }
            }
            return list;
        }

        static bool ApoInstalled()
        {
            using (RegistryKey k = Registry.ClassesRoot.OpenSubKey(@"CLSID\" + PRE + @"\InprocServer32"))
            {
                string dll = k == null ? null : k.GetValue("") as string;
                return dll != null && File.Exists(dll);
            }
        }

        // ------------------------------------------------------------------ Equalizer APO hook
        // Returns null when already hooked, else a description of what was written.
        static string Hook(string guid)
        {
            string fxPath = RenderRoot + @"\" + guid + @"\FxProperties";
            string childPath = ChildRoot + @"\" + guid;
            RegistryKey fx = Registry.LocalMachine.OpenSubKey(fxPath, RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.SetValue | RegistryRights.QueryValues);
            bool created = false;
            if (fx == null)
            {
                fx = CreateFx(guid);
                created = true;
            }
            using (fx)
            {
                string s5 = fx.GetValue(Slots[2]) as string, s7 = fx.GetValue(Slots[4]) as string;
                bool hooked = Same(s5, PRE) && Same(s7, POST);
                using (RegistryKey child = Registry.LocalMachine.OpenSubKey(childPath))
                    if (hooked && child != null && "2".Equals(child.GetValue("Version"))) return null;

                // remember the originals (DeviceSelector layout, Version 2)
                string[] orig = new string[Slots.Length];
                for (int i = 0; i < Slots.Length; i++)
                {
                    string v = created ? "!KEY" : (fx.GetValue(Slots[i]) as string ?? "!VALUE");
                    if (Same(v, PRE) || Same(v, POST)) v = "!VALUE";
                    orig[i] = v;
                }
                using (RegistryKey child = Registry.LocalMachine.OpenSubKey(childPath) )
                {
                    if (child != null && "2".Equals(child.GetValue("Version")))
                        for (int i = 0; i < Slots.Length; i++) { string v = child.GetValue(Slots[i]) as string; if (v != null) orig[i] = v; }
                }
                bool noSfxEfx = orig[2].StartsWith("!") && orig[4].StartsWith("!");
                string preChild = noSfxEfx ? orig[0] : orig[2];
                string postChild = noSfxEfx ? orig[1] : orig[4];
                if (preChild.StartsWith("!")) preChild = "";
                if (postChild.StartsWith("!")) postChild = "";
                using (RegistryKey child = Registry.LocalMachine.CreateSubKey(childPath))
                {
                    for (int i = 0; i < Slots.Length; i++) child.SetValue(Slots[i], orig[i], RegistryValueKind.String);
                    child.SetValue("PreMixChild", preChild, RegistryValueKind.String);
                    child.SetValue("PostMixChild", postChild, RegistryValueKind.String);
                    child.SetValue("AllowSilentBufferModification", "false", RegistryValueKind.String);
                    child.SetValue("Version", "2", RegistryValueKind.String);
                }
                // SFX_EFX: pre-mix in the stream slot, post-mix in the endpoint slot
                fx.DeleteValue(Slots[0], false);
                fx.DeleteValue(Slots[1], false);
                fx.SetValue(Slots[2], PRE, RegistryValueKind.String);
                fx.SetValue(Slots[4], POST, RegistryValueKind.String);
                string added = "";
                if (fx.GetValue(ModesK + ",5") == null) { fx.SetValue(ModesK + ",5", new[] { DefaultMode }, RegistryValueKind.MultiString); added += "5"; }
                if (fx.GetValue(ModesK + ",7") == null) { fx.SetValue(ModesK + ",7", new[] { DefaultMode }, RegistryValueKind.MultiString); added += "7"; }
                using (RegistryKey child = Registry.LocalMachine.CreateSubKey(childPath))
                    if (added.Length > 0) child.SetValue("RoomfillAddedModes", added, RegistryValueKind.String);   // ours only, for a clean unhook
                fx.DeleteValue(DisableEnh, false);
                if (created) fx.SetValue(Title, "Equalizer APO", RegistryValueKind.String);
                return "SFX=" + PRE + " EFX=" + POST + " (pre-mix child " + (preChild == "" ? "none" : preChild) + ", post-mix child " + (postChild == "" ? "none" : postChild) + ")";
            }
        }

        static bool Same(string a, string b) { return a != null && string.Equals(a.Trim(), b, StringComparison.OrdinalIgnoreCase); }

        // FxProperties missing: the endpoint key only lets Audiosrv create subkeys. Do what DeviceSelector
        // does: take ownership for Administrators and grant them full control, then create it.
        static RegistryKey CreateFx(string guid)
        {
            string epPath = RenderRoot + @"\" + guid;
            Privilege.Enable("SeTakeOwnershipPrivilege");
            Privilege.Enable("SeRestorePrivilege");
            var admins = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(epPath, RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.TakeOwnership))
            {
                var sec = k.GetAccessControl(AccessControlSections.None);
                sec.SetOwner(admins);
                k.SetAccessControl(sec);
            }
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(epPath, RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.ChangePermissions | RegistryRights.ReadKey))
            {
                var sec = k.GetAccessControl();
                sec.AddAccessRule(new RegistryAccessRule(admins, RegistryRights.FullControl, InheritanceFlags.ContainerInherit, PropagationFlags.None, AccessControlType.Allow));
                k.SetAccessControl(sec);
            }
            return Registry.LocalMachine.CreateSubKey(epPath + @"\FxProperties");
        }

        static int Unhook()
        {
            var conf = Conf();
            int n = 0;
            foreach (Endpoint ep in Endpoints(conf["device"].Length > 0 ? conf["device"] : "\u0001"))
            {
                string childPath = ChildRoot + @"\" + ep.Guid;
                string fxPath = RenderRoot + @"\" + ep.Guid + @"\FxProperties";
                using (RegistryKey child = Registry.LocalMachine.OpenSubKey(childPath))
                {
                    if (child == null) continue;
                    string[] orig = new string[Slots.Length];
                    for (int i = 0; i < Slots.Length; i++) orig[i] = child.GetValue(Slots[i]) as string ?? "";
                    if (orig[0] == "!KEY")
                    {
                        using (RegistryKey ep2 = Registry.LocalMachine.OpenSubKey(RenderRoot + @"\" + ep.Guid, true)) ep2.DeleteSubKeyTree("FxProperties", false);
                    }
                    else using (RegistryKey fx = Registry.LocalMachine.OpenSubKey(fxPath, RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.SetValue | RegistryRights.QueryValues))
                    {
                        if (fx != null)
                        {
                            for (int i = 0; i < Slots.Length; i++)
                            {
                                if (orig[i] == "!VALUE") fx.DeleteValue(Slots[i], false);
                                else if (orig[i] != "") fx.SetValue(Slots[i], orig[i], RegistryValueKind.String);
                            }
                            string added = child.GetValue("RoomfillAddedModes") as string ?? "";
                            foreach (char c in added) fx.DeleteValue(ModesK + "," + c, false);
                        }
                    }
                }
                Registry.LocalMachine.DeleteSubKeyTree(childPath, false);
                Log("restored original APOs on " + ep);
                n++;
            }
            return n;
        }

        static void RestartAudio(string why)
        {
            if ((DateTime.Now - lastRestart).TotalSeconds < 60) { Log("audio restart skipped (rate limit): " + why); return; }
            lastRestart = DateTime.Now;
            try
            {
                using (var sc = new ServiceController("Audiosrv"))
                {
                    if (sc.Status == ServiceControllerStatus.Running) { sc.Stop(); sc.WaitForStatus(ServiceControllerStatus.Stopped, TimeSpan.FromSeconds(20)); }
                    sc.Start(); sc.WaitForStatus(ServiceControllerStatus.Running, TimeSpan.FromSeconds(20));
                }
                Log("restarted Windows Audio (" + why + ")");
            }
            catch (Exception e) { Log("audio restart failed: " + e.Message); }
        }

        // ------------------------------------------------------------------ layout
        static void SetLayout(Endpoint ep, Dictionary<string, string> conf)
        {
            string id = "{0.0.0.00000000}." + ep.Guid;
            string layout = conf["layout"].ToLowerInvariant();
            uint side = ParseMask(conf["sidemask"], 0x60F);
            WaveFormat cur = Audio.MixFormat(id);
            if (cur == null) return;
            var ladder = new List<KeyValuePair<int, uint>>();
            if (layout == "stereo") ladder.Add(new KeyValuePair<int, uint>(2, 0x3));
            else
            {
                if (layout == "auto" || layout == "7.1") ladder.Add(new KeyValuePair<int, uint>(8, 0x63F));
                if (layout == "auto" || layout == "5.1" || layout == "7.1") { ladder.Add(new KeyValuePair<int, uint>(6, side)); ladder.Add(new KeyValuePair<int, uint>(6, side == 0x60F ? 0x3Fu : 0x60Fu)); }
            }
            foreach (var c in ladder)
            {
                int hr = Audio.Supported(id, c.Key, c.Value);
                if (hr == unchecked((int)0x8889000A)) { if (verbose) Log(ep.Name + ": device in exclusive use, layout left alone"); return; }
                if (hr != 0) continue;
                if (cur.Channels == c.Key && cur.Mask == c.Value) { if (verbose) Log(ep.Name + ": already " + Describe(c.Key, c.Value)); return; }
                string res = Audio.SetFormat(id, c.Key, c.Value);
                Log(ep.Name + ": " + Describe(cur.Channels, cur.Mask) + " -> " + Describe(c.Key, c.Value) + " " + res);
                return;
            }
            if (verbose) Log(ep.Name + ": sink offers no " + layout + " layout right now (soundbar off?), left at " + Describe(cur.Channels, cur.Mask));
        }

        static uint ParseMask(string s, uint def)
        {
            try { return s.StartsWith("0x", StringComparison.OrdinalIgnoreCase) ? Convert.ToUInt32(s.Substring(2), 16) : uint.Parse(s); }
            catch (Exception) { return def; }
        }
        static string Describe(int ch, uint mask)
        {
            string n = ch == 8 ? "7.1" : ch == 6 ? "5.1" : ch == 2 ? "stereo" : ch + "ch";
            return n + " (0x" + mask.ToString("X") + ")";
        }

        static void Status()
        {
            var conf = Conf();
            Console.WriteLine("keeper.conf: device=" + conf["device"] + " layout=" + conf["layout"] + " sidemask=" + conf["sidemask"] + " hook=" + conf["hook"]);
            Console.WriteLine("Equalizer APO registered: " + ApoInstalled());
            foreach (Endpoint ep in Endpoints(conf["device"].Length > 0 ? conf["device"] : "*"))
            {
                string fxPath = RenderRoot + @"\" + ep.Guid + @"\FxProperties";
                bool hooked = false;
                using (RegistryKey fx = Registry.LocalMachine.OpenSubKey(fxPath))
                    if (fx != null) hooked = Same(fx.GetValue(Slots[2]) as string, PRE) && Same(fx.GetValue(Slots[4]) as string, POST);
                string fmt = "";
                if (ep.Active)
                {
                    WaveFormat w = Audio.MixFormat("{0.0.0.00000000}." + ep.Guid);
                    fmt = w == null ? "?" : Describe(w.Channels, w.Mask) + " " + w.Rate + " Hz";
                    var caps = new List<string>();
                    if (Audio.Supported("{0.0.0.00000000}." + ep.Guid, 8, 0x63F) == 0) caps.Add("7.1");
                    if (Audio.Supported("{0.0.0.00000000}." + ep.Guid, 6, 0x60F) == 0) caps.Add("5.1");
                    if (Audio.Bitstream("{0.0.0.00000000}." + ep.Guid)) caps.Add("Dolby/DTS bitstream");
                    fmt += "; sink accepts: " + (caps.Count == 0 ? "stereo only" : string.Join(", ", caps.ToArray()));
                }
                Console.WriteLine((hooked ? "[hooked] " : "[      ] ") + ep + (fmt.Length > 0 ? " | " + fmt : ""));
            }
        }

        // ------------------------------------------------------------------ device notifications
        [ComVisible(true)]
        class Notify : IMMNotificationClient
        {
            public void OnDeviceStateChanged(string id, int state) { Wake.Set(); }
            public void OnDeviceAdded(string id) { Wake.Set(); }
            public void OnDeviceRemoved(string id) { Wake.Set(); }
            public void OnDefaultDeviceChanged(int flow, int role, string id) { Wake.Set(); }
            public void OnPropertyValueChanged(string id, PROPERTYKEY key) { }
        }
    }

    // ---------------------------------------------------------------------- Core Audio interop
    class WaveFormat { public int Channels; public uint Mask; public int Rate; }

    static class Audio
    {
        static IMMDevice Device(string id)
        {
            IMMDeviceEnumerator en = (IMMDeviceEnumerator)new MMDeviceEnumerator();
            IMMDevice d;
            return en.GetDevice(id, out d) == 0 ? d : null;
        }
        static IAudioClient Client(string id)
        {
            IMMDevice d = Device(id); if (d == null) return null;
            Guid iid = typeof(IAudioClient).GUID; object o;
            return d.Activate(ref iid, 23, IntPtr.Zero, out o) == 0 ? (IAudioClient)o : null;
        }
        public static WaveFormat MixFormat(string id)
        {
            IAudioClient c = Client(id); if (c == null) return null;
            IntPtr p; if (c.GetMixFormat(out p) != 0) return null;
            try
            {
                var w = (WFX)Marshal.PtrToStructure(p, typeof(WFX));
                var r = new WaveFormat(); r.Channels = w.ch; r.Mask = w.tag == 0xFFFE ? w.mask : (w.ch == 2 ? 3u : 0u); r.Rate = (int)w.rate; return r;
            }
            finally { Marshal.FreeCoTaskMem(p); }
        }
        static readonly Guid PCM = new Guid("00000001-0000-0010-8000-00AA00389B71");
        static WFX Make(int ch, uint mask, uint rate, Guid sub)
        {
            var w = new WFX(); w.tag = 0xFFFE; w.ch = (ushort)ch; w.rate = rate; w.bits = 16; w.valid = 16; w.align = (ushort)(ch * 2);
            w.avg = rate * (uint)ch * 2; w.cb = 22; w.mask = mask; w.sub = sub; return w;
        }
        public static int Supported(string id, int ch, uint mask)
        {
            IAudioClient c = Client(id); if (c == null) return -1;
            return Test(c, Make(ch, mask, 48000, PCM));
        }
        public static bool Bitstream(string id)
        {
            IAudioClient c = Client(id); if (c == null) return false;
            return Test(c, Make(2, 3, 48000, new Guid("00000092-0000-0010-8000-00aa00389b71"))) == 0;   // IEC 61937 AC-3
        }
        static int Test(IAudioClient c, WFX w)
        {
            IntPtr p = Marshal.AllocCoTaskMem(Marshal.SizeOf(w)); IntPtr closest;
            try { Marshal.StructureToPtr(w, p, false); return c.IsFormatSupported(1, p, out closest); }
            finally { Marshal.FreeCoTaskMem(p); }
        }
        public static string SetFormat(string id, int ch, uint mask)
        {
            var pc = (IPolicyConfig)new PolicyConfigClient();
            WFX w = Make(ch, mask, 48000, PCM);
            IntPtr p = Marshal.AllocCoTaskMem(Marshal.SizeOf(w));
            try
            {
                Marshal.StructureToPtr(w, p, false);
                int hr = pc.SetDeviceFormat(id, p, IntPtr.Zero);
                var key = new PROPERTYKEY(); key.fmtid = new Guid("1da5d803-d492-4edd-8c23-e0c0ffee7f0e"); key.pid = 3;   // PKEY_AudioEndpoint_PhysicalSpeakers
                var pv = new PROPVARIANT(); pv.vt = 19; pv.ulVal = mask;
                int hr2 = pc.SetPropertyValue(id, 0, ref key, ref pv);
                return "(SetDeviceFormat 0x" + hr.ToString("X8") + ", PhysicalSpeakers 0x" + hr2.ToString("X8") + ")";
            }
            finally { Marshal.FreeCoTaskMem(p); }
        }
    }

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    struct WFX { public ushort tag, ch; public uint rate, avg; public ushort align, bits, cb, valid; public uint mask; public Guid sub; }
    [StructLayout(LayoutKind.Sequential)]
    public struct PROPERTYKEY { public Guid fmtid; public uint pid; }
    [StructLayout(LayoutKind.Explicit, Size = 24)]
    struct PROPVARIANT { [FieldOffset(0)] public ushort vt; [FieldOffset(8)] public uint ulVal; }

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumerator { }
    [ComImport, Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")] class PolicyConfigClient { }

    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(int flow, int mask, out IntPtr devs);
        [PreserveSig] int GetDefaultAudioEndpoint(int flow, int role, out IMMDevice dev);
        [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice dev);
        [PreserveSig] int RegisterEndpointNotificationCallback(IMMNotificationClient client);
        [PreserveSig] int UnregisterEndpointNotificationCallback(IMMNotificationClient client);
    }
    [Guid("7991EEC9-7E89-4D85-8390-6C703CEC60C0"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IMMNotificationClient
    {
        void OnDeviceStateChanged([MarshalAs(UnmanagedType.LPWStr)] string id, int state);
        void OnDeviceAdded([MarshalAs(UnmanagedType.LPWStr)] string id);
        void OnDeviceRemoved([MarshalAs(UnmanagedType.LPWStr)] string id);
        void OnDefaultDeviceChanged(int flow, int role, [MarshalAs(UnmanagedType.LPWStr)] string id);
        void OnPropertyValueChanged([MarshalAs(UnmanagedType.LPWStr)] string id, PROPERTYKEY key);
    }
    [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice
    {
        [PreserveSig] int Activate(ref Guid iid, int ctx, IntPtr p, [MarshalAs(UnmanagedType.IUnknown)] out object o);
    }
    [Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioClient
    {
        [PreserveSig] int Initialize(int a, int b, long c, long d, IntPtr e, IntPtr f);
        [PreserveSig] int GetBufferSize(out uint n);
        [PreserveSig] int GetStreamLatency(out long l);
        [PreserveSig] int GetCurrentPadding(out uint p);
        [PreserveSig] int IsFormatSupported(int mode, IntPtr fmt, out IntPtr closest);
        [PreserveSig] int GetMixFormat(out IntPtr fmt);
    }
    [Guid("F8679F50-850A-41CF-9C72-430F290290C8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPolicyConfig
    {
        [PreserveSig] int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string id, out IntPtr f);
        [PreserveSig] int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, int def, out IntPtr f);
        [PreserveSig] int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id);
        [PreserveSig] int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr endpointFmt, IntPtr mixFmt);
        [PreserveSig] int GetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, int def, IntPtr a, IntPtr b);
        [PreserveSig] int SetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr a);
        [PreserveSig] int GetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr m);
        [PreserveSig] int SetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr m);
        [PreserveSig] int GetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, int fx, ref PROPERTYKEY key, out PROPVARIANT pv);
        [PreserveSig] int SetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, int fx, ref PROPERTYKEY key, ref PROPVARIANT pv);
    }

    static class Privilege
    {
        [StructLayout(LayoutKind.Sequential, Pack = 4)] struct LUID_AND_ATTR { public long Luid; public int Attr; }
        [StructLayout(LayoutKind.Sequential, Pack = 4)] struct TOKEN_PRIV { public int Count; public LUID_AND_ATTR P; }
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr h, int access, out IntPtr tok);
        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool LookupPrivilegeValue(string sys, string name, out long luid);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool AdjustTokenPrivileges(IntPtr tok, bool all, ref TOKEN_PRIV n, int len, IntPtr prev, IntPtr ret);
        [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
        public static void Enable(string name)
        {
            IntPtr tok; if (!OpenProcessToken(GetCurrentProcess(), 0x28, out tok)) return;   // ADJUST_PRIVILEGES | QUERY
            var tp = new TOKEN_PRIV(); tp.Count = 1; tp.P.Attr = 2;                          // SE_PRIVILEGE_ENABLED
            if (LookupPrivilegeValue(null, name, out tp.P.Luid)) AdjustTokenPrivileges(tok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
        }
    }
}
'@

# ------------------------------------------------------------------------------------------ audio endpoint helpers
$Render = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render"
function Get-Endpoints {
    Get-ChildItem $Render | ForEach-Object {
        $p = Get-ItemProperty (Join-Path $_.PSPath "Properties") -ErrorAction SilentlyContinue
        if (-not $p) { return }
        [pscustomobject]@{
            Guid = $_.PSChildName
            Name = $p.'{a45c254e-df1c-4efd-8020-67d146a850e0},2'
            Adapter = $p.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'
            FormFactor = $p.'{1da5d803-d492-4edd-8c23-e0c0ffee7f0e},0'
            Active = (((Get-ItemProperty $_.PSPath).DeviceState -band 0xF) -eq 1)
        }
    }
}

function Select-Device {
    if ($Device) { return $Device }
    if (Test-Path $Conf) {
        $d = (Get-Content $Conf | Where-Object { $_ -match '^\s*device\s*=' } | Select-Object -First 1)
        if ($d) { $v = ($d -split '=', 2)[1].Trim(); if ($v) { return $v } }
    }
    # HDMI / DisplayPort audio (form factor 9 = DigitalAudioDisplayDevice), then S/PDIF (8)
    $eps = @(Get-Endpoints | Where-Object { $_.Active -and ($_.FormFactor -eq 9 -or $_.FormFactor -eq 8) })
    if ($eps.Count -eq 1) { return $eps[0].Name }
    if ($eps.Count -gt 1) {
        Say "Several digital outputs are connected:" Yellow
        $eps | ForEach-Object { Say ("   " + $_.Name + "  (" + $_.Adapter + ")") }
        throw "Pick one: .\Roomfill.ps1 install -Device `"<name>`""
    }
    throw "No active HDMI/S-PDIF audio output found. Turn the TV/soundbar on, or pass -Device `"<name>`" (Sound control panel name)."
}

function Write-Conf([hashtable]$set) {
    $kv = [ordered]@{ device = ""; layout = "auto"; sidemask = "0x60F"; hook = "1" }
    if (Test-Path $Conf) {
        foreach ($l in Get-Content $Conf) { if ($l -match '^\s*([a-z_]+)\s*=\s*(.*)$') { $kv[$Matches[1]] = $Matches[2].Trim() } }
    }
    foreach ($k in $set.Keys) { $kv[$k] = $set[$k] }
    $body = "# Roomfill keeper (RoomfillKeeper.exe re-reads this on change)`r`n# layout: auto (7.1 if the sink takes it, else 5.1) | 7.1 | 5.1 | stereo`r`n"
    foreach ($k in $kv.Keys) { $body += "$k=$($kv[$k])`r`n" }
    [IO.File]::WriteAllText($Conf, $body, [Text.Encoding]::ASCII)
}

# ------------------------------------------------------------------------------------------ Equalizer APO config
$Marker0 = "# >>> roomfill (managed by Roomfill.ps1; edit outside these lines)"
$Marker1 = "# <<< roomfill"
function Set-EqConfig([string]$name) {
    $cfg = Join-Path $EqDir "config\config.txt"
    $text = if (Test-Path $cfg) { [IO.File]::ReadAllText($cfg) } else { "" }
    $block = "$Marker0`r`nDevice: $name`r`nInclude: roomfill.txt`r`nDevice: all`r`n$Marker1`r`n"
    if ($text.Contains($Marker0)) {
        $i = $text.IndexOf($Marker0); $j = $text.IndexOf($Marker1, $i); $j = $text.IndexOf("`n", $j) + 1
        $new = $text.Substring(0, $i) + $block + $text.Substring($j)
    } else {
        if ($text) { Copy-Item $cfg "$cfg.before-roomfill" -Force }
        $new = $text.TrimEnd() + $(if ($text.Trim()) { "`r`n`r`n" } else { "" }) + $block
    }
    if ($new -ne $text) { [IO.File]::WriteAllText($cfg, $new, [Text.Encoding]::ASCII) }
    $inc = Join-Path $EqDir "config\roomfill.txt"
    if (-not (Test-Path $inc)) { [IO.File]::WriteAllText($inc, "# mode=off`r`n", [Text.Encoding]::ASCII) }
    & icacls $inc /grant "*S-1-5-32-545:(M)" | Out-Null      # Users: the toggle runs unelevated
}

function Get-Tuning {
    $t = Join-Path $Data "tuning.txt"
    if (-not (Test-Path $t)) {
        [IO.File]::WriteAllText($t, @"
# Roomfill tuning: plugin parameters (0..1), applied on the next mode switch.
# The scene classifier shifts Center/Rear/DialogLock from here while it runs.
Center 0.9
Rear 0.8
DialogLock 0.9
LFE 0
RearDelay 0.5
Sharpness 0.5
"@, [Text.Encoding]::ASCII)
        & icacls $t /grant "*S-1-5-32-545:(M)" | Out-Null
    }
    ((Get-Content $t) | Where-Object { $_ -notmatch '^\s*(#|$)' }) -join ' '
}

function Get-RoomfillMode {
    $eq = Get-EqDir; if (-not $eq) { return "off" }
    $inc = Join-Path $eq "config\roomfill.txt"
    if (-not (Test-Path $inc)) { return "off" }
    $m = Select-String -Path $inc -Pattern "^# mode=(\w+)" | Select-Object -First 1
    if ($m) { $m.Matches[0].Groups[1].Value } else { "off" }
}

function Set-RoomfillMode([string]$m) {
    $eq = Get-EqDir; if (-not $eq) { throw "Equalizer APO is not installed: run .\Roomfill.ps1 install" }
    $inc = Join-Path $eq "config\roomfill.txt"
    $dll = Join-Path $eq "VSTPlugins\Roomfill\Roomfill.dll"
    $t = Get-Tuning
    $body = "# mode=$m  (Roomfill.ps1, $(Get-Date -Format s))`r`n"
    if ($m -eq "ai" -or $m -eq "dsp") {
        if (-not (Test-Path $dll)) { $m = "matrix"; $body = "# mode=matrix  (plugin missing: plain matrix upmix)`r`n" }
        else {
            $ai = if ($m -eq "ai") { 1 } else { 0 }
            $body += "Stage: post-mix`r`n"
            $body += "If: inputChannelCount == 6`r`nVSTPlugin: Library `"$dll`" Enable 1 AI $ai Layout 0 $t`r`nEndIf:`r`n"
            $body += "If: inputChannelCount == 8`r`nVSTPlugin: Library `"$dll`" Enable 1 AI $ai Layout 1 $t`r`nEndIf:`r`n"
        }
    }
    if ($m -eq "matrix") {
        # fallback without the plugin: passive Pro Logic-style matrix (centre = L+R, surrounds = delayed band-passed L-R)
        $body += "Stage: post-mix`r`nIf: inputChannelCount >= 6`r`n  Copy: C=0.5*L+0.5*R`r`n"
        $body += "  Copy: SL=0.5*L+-0.5*R SR=0.5*R+-0.5*L`r`n  Channel: SL SR`r`n  Delay: 12 ms`r`n"
        $body += "  Filter: ON HPQ Fc 120 Hz Q 0.707`r`n  Filter: ON LPQ Fc 7000 Hz Q 0.707`r`nEndIf:`r`n"
    }
    [IO.File]::WriteAllText($inc, $body, [Text.Encoding]::ASCII)   # Equalizer APO reloads it live
    return $m
}

# ------------------------------------------------------------------------------------------ status
Add-Type -Namespace Rf -Name K32 -MemberDefinition '[DllImport("kernel32.dll")] public static extern ulong GetTickCount64();' -ErrorAction SilentlyContinue
function Show-Status {
    Step "Roomfill $Version status"
    Say ("mode          : " + (Get-RoomfillMode))
    $keeper = Join-Path $Root "RoomfillKeeper.exe"
    if (Test-Path $keeper) { & $keeper --status | ForEach-Object { Say ("keeper        : " + $_) } } else { Say "keeper        : not installed" }
    foreach ($t in "Roomfill Keeper", "Roomfill AI") {
        $task = Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
        Say ("{0,-14}: {1}" -f $t.Replace("Roomfill ", "task "), $(if ($task) { $task.State } else { "not installed" }))
    }
    try {
        $mmf = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting("Global\RoomfillUpmix-v3", [IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
        $v = $mmf.CreateViewAccessor(0, 256, [IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
        $now = [Rf.K32]::GetTickCount64()
        $modes = @{ 0 = "disabled"; 1 = "UPMIXING stereo"; 2 = "passing real surround through"; 3 = "silent"; 4 = "not enough channels" }
        $sides = @{ 0 = "-"; 1 = "active"; 2 = "YIELDING (PC busy, VLC idle)"; 3 = "idle" }
        $scenes = @{ 0 = "-"; 1 = "speech"; 2 = "music"; 3 = "crowd"; 4 = "nature" }
        if ($now - $v.ReadUInt64(40) -lt 2000) {
            Say ("plugin        : {0} ({1} ch), AI weight {2:N2}, limiter {3:N1} dB" -f $modes[[int]$v.ReadUInt32(28)], $v.ReadUInt32(96), $v.ReadSingle(68), $v.ReadSingle(76))
            Say ("scene         : {0}, shifts C {1:+0.00;-0.00} R {2:+0.00;-0.00} D {3:+0.00;-0.00}" -f $scenes[[int]$v.ReadUInt32(164)], $v.ReadSingle(184), $v.ReadSingle(188), $v.ReadSingle(192))
        } else { Say "plugin        : loaded, not processing right now" }
        if ($now - $v.ReadUInt64(56) -lt 3000) { Say ("AI sidecar    : {0}, {1:N1} ms per inference" -f $sides[[int]$v.ReadUInt32(64)], $v.ReadSingle(72)) }
        $v.Dispose(); $mmf.Dispose()
    } catch { Say "plugin        : not loaded (nothing has played on the output since the audio engine started, or mode off)" }
}

# ------------------------------------------------------------------------------------------ mode / layout switches (no admin)
function Switch-Mode([string]$new) {
    $cur = Get-RoomfillMode
    if ($new -eq "toggle") { $new = if ($cur -eq "off") { "ai" } else { "off" } }
    if ($new -eq "ai" -and -not (Test-Path (Join-Path $Data "venv\Scripts\pythonw.exe"))) { $new = "dsp" }
    $new = Set-RoomfillMode $new
    if ($new -eq "ai") {
        $running = Get-CimInstance Win32_Process -Filter "Name='pythonw.exe'" | Where-Object { $_.CommandLine -match 'roomfill_ai\.py' }
        if (-not $running) {
            try { Start-ScheduledTask -TaskName "Roomfill AI" -ErrorAction Stop }
            catch { Start-Process (Join-Path $Data "venv\Scripts\pythonw.exe") -ArgumentList "-I `"$(Join-Path $Root 'roomfill_ai.py')`"" -WindowStyle Hidden }
        }
    }
    "mode $cur -> $new"
}
function Get-ConfValue([string]$key, [string]$default) {
    if (Test-Path $Conf) {
        $l = Get-Content $Conf | Where-Object { $_ -match "^\s*$key\s*=" } | Select-Object -First 1
        if ($l) { return ($l -split '=', 2)[1].Trim() }
    }
    $default
}
function Set-Layout([string]$l) {
    if (-not (Test-Path $Conf)) { throw "not installed" }
    $txt = (Get-Content $Conf) -replace '^\s*layout\s*=.*$', "layout=$l"
    [IO.File]::WriteAllLines($Conf, $txt)
    "layout -> $l (the keeper applies it within a few seconds)"
}

# ------------------------------------------------------------------------------------------ dashboard (RoomfillDash.exe, built at install)
$DashCs = @'
// RoomfillDash: the live dashboard of Roomfill. Built at install by Roomfill.ps1 with the stock .NET Framework
// compiler (C# 5), next to RoomfillKeeper.exe. Reads the plugin/sidecar shared memory, Core Audio (default output,
// apps playing, endpoint peaks) and the keeper's status; mode and layout changes go through Roomfill.ps1.
//
//   RoomfillDash.exe [--version x] [--script Roomfill.ps1]   live, 4 frames a second
//   RoomfillDash.exe --once                                  one frame, plain text
//   RoomfillDash.exe --selftest                              diagnosis checks for mocked situations
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.MemoryMappedFiles;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32;

namespace RoomfillDash
{
    public class Endpoint { public string Id, Name, Desc; public int FormFactor; public bool Active; }
    public class Session { public string Process; public int Pid; public bool Active; public float Peak; public string Device; public bool OnTarget; }
    public class Snap
    {
        public Endpoint Default;
        public Endpoint Target;              // the active endpoint named like the Roomfill device, else the first one found
        public int TargetCount;
        public float[] TargetPeaks = new float[0];
        public List<Session> Sessions = new List<Session>();
        public string Error = "";
    }

    public static class Audio
    {
        static IMMDeviceEnumerator en;
        static readonly Dictionary<int, string> names = new Dictionary<int, string>();
        static Guid IID_Meter = new Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064");
        static Guid IID_SM2 = new Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F");

        public static Snap Take(string target)
        {
            var s = new Snap();
            try
            {
                if (en == null) en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCo();
                IMMDevice d;
                string defId = null;
                if (en.GetDefaultAudioEndpoint(0, 1, out d) == 0 && d != null) { s.Default = Describe(d); defId = s.Default.Id; Release(d); }
                IMMDeviceCollection col;
                if (en.EnumAudioEndpoints(0, 0xF, out col) != 0) return s;
                int n; col.GetCount(out n);
                for (int i = 0; i < n; i++)
                {
                    IMMDevice dev; if (col.Item(i, out dev) != 0) continue;
                    try
                    {
                        Endpoint e = Describe(dev);
                        bool isTarget = target.Length > 0 && ((e.Desc ?? "").IndexOf(target, StringComparison.OrdinalIgnoreCase) >= 0 || (e.Name ?? "").IndexOf(target, StringComparison.OrdinalIgnoreCase) >= 0);
                        if (isTarget)
                        {
                            s.TargetCount++;
                            if (s.Target == null || (e.Active && !s.Target.Active)) s.Target = e;
                        }
                        if (!e.Active || !(isTarget || e.Id == defId)) continue;
                        if (isTarget) s.TargetPeaks = Peaks(dev);
                        Sessions(dev, e, isTarget, s.Sessions);
                    }
                    finally { Release(dev); }
                }
                Release(col);
            }
            catch (Exception ex) { s.Error = ex.Message; }
            return s;
        }

        static Endpoint Describe(IMMDevice d)
        {
            var e = new Endpoint();
            string id; d.GetId(out id); e.Id = id;
            int st; d.GetState(out st); e.Active = st == 1;
            IPropertyStore ps;
            if (d.OpenPropertyStore(0, out ps) == 0)
            {
                e.Name = Str(ps, "a45c254e-df1c-4efd-8020-67d146a850e0", 14);
                e.Desc = Str(ps, "a45c254e-df1c-4efd-8020-67d146a850e0", 2);
                e.FormFactor = Int(ps, "1da5d803-d492-4edd-8c23-e0c0ffee7f0e", 0);
                Release(ps);
            }
            return e;
        }

        static float[] Peaks(IMMDevice d)
        {
            object o;
            Guid iid = IID_Meter;
            if (d.Activate(ref iid, 23, IntPtr.Zero, out o) != 0) return new float[0];
            try
            {
                var m = (IAudioMeterInformation)o;
                int n; m.GetMeteringChannelCount(out n);
                var v = new float[Math.Max(0, Math.Min(n, 8))];
                if (v.Length > 0) m.GetChannelsPeakValues(v.Length, v);
                return v;
            }
            finally { Release(o); }
        }

        static void Sessions(IMMDevice d, Endpoint e, bool onTarget, List<Session> list)
        {
            object o;
            Guid iid = IID_SM2;
            if (d.Activate(ref iid, 23, IntPtr.Zero, out o) != 0) return;
            IAudioSessionEnumerator se = null;
            try
            {
                if (((IAudioSessionManager2)o).GetSessionEnumerator(out se) != 0) return;
                int n; se.GetCount(out n);
                for (int i = 0; i < n; i++)
                {
                    IAudioSessionControl2 c;
                    if (se.GetSession(i, out c) != 0) continue;
                    try
                    {
                        int state; c.GetState(out state);
                        if (state == 2) continue;                    // expired
                        var s = new Session { Device = e.Name, OnTarget = onTarget, Active = state == 1 };
                        int pid; c.GetProcessId(out pid); s.Pid = pid;
                        s.Process = c.IsSystemSoundsSession() == 0 ? "system sounds" : Name(pid);
                        float pk = 0; try { ((IAudioMeterInformation)c).GetPeakValue(out pk); } catch { }
                        s.Peak = pk;
                        list.Add(s);
                    }
                    finally { Release(c); }
                }
            }
            finally { Release(se); Release(o); }
        }

        static string Name(int pid)
        {
            string n;
            if (names.TryGetValue(pid, out n)) return n;
            try { n = Process.GetProcessById(pid).ProcessName; } catch { n = "pid " + pid; }
            if (names.Count > 256) names.Clear();
            names[pid] = n;
            return n;
        }

        static string Str(IPropertyStore ps, string fmt, int pid)
        {
            var k = new PKEY { fmt = new Guid(fmt), pid = pid };
            PV v;
            if (ps.GetValue(ref k, out v) != 0) return null;
            try { return v.vt == 31 ? Marshal.PtrToStringUni(v.p) : null; } finally { PropVariantClear(ref v); }
        }
        static int Int(IPropertyStore ps, string fmt, int pid)
        {
            var k = new PKEY { fmt = new Guid(fmt), pid = pid };
            PV v;
            if (ps.GetValue(ref k, out v) != 0) return -1;
            try { return (v.vt == 19 || v.vt == 3) ? v.i : -1; } finally { PropVariantClear(ref v); }
        }
        static void Release(object o) { try { if (o != null && Marshal.IsComObject(o)) Marshal.ReleaseComObject(o); } catch { } }

        /// <summary>Makes the endpoint the default for all three roles (console, multimedia, communications).</summary>
        public static int SetDefault(string id)
        {
            var pc = (IPolicyConfig)new PolicyConfigClient();
            int hr = 0;
            for (int role = 0; role < 3; role++) { int r = pc.SetDefaultEndpoint(id, role); if (r != 0) hr = r; }
            Release(pc);
            return hr;
        }

        [DllImport("ole32.dll")] static extern int PropVariantClear(ref PV v);
        [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
        [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr h, out int m);
        [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h, int m);
        [DllImport("kernel32.dll")] public static extern ulong GetTickCount64();

        /// <summary>Turns on VT escape processing for stdout (Windows 10+). False: plain console only.</summary>
        public static bool EnableVt()
        {
            IntPtr h = GetStdHandle(-11);
            int m;
            if (!GetConsoleMode(h, out m)) return false;
            if ((m & 4) != 0) return true;
            return SetConsoleMode(h, m | 4);
        }
    }

    [StructLayout(LayoutKind.Sequential)] struct PKEY { public Guid fmt; public int pid; }
    [StructLayout(LayoutKind.Explicit, Size = 24)] struct PV { [FieldOffset(0)] public ushort vt; [FieldOffset(8)] public IntPtr p; [FieldOffset(8)] public int i; }

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumeratorCo { }
    [ComImport, Guid("870af99c-171d-4f9e-af0d-e63df40c2bc9")] class PolicyConfigClient { }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(int flow, int mask, out IMMDeviceCollection col);
        [PreserveSig] int GetDefaultAudioEndpoint(int flow, int role, out IMMDevice dev);
    }
    [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceCollection { [PreserveSig] int GetCount(out int n); [PreserveSig] int Item(int i, out IMMDevice d); }
    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice
    {
        [PreserveSig] int Activate(ref Guid iid, int ctx, IntPtr p, [MarshalAs(UnmanagedType.IUnknown)] out object o);
        [PreserveSig] int OpenPropertyStore(int access, out IPropertyStore ps);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        [PreserveSig] int GetState(out int st);
    }
    [ComImport, Guid("886d8eeb-8cf2-4446-8d02-cdba1dbdcf99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPropertyStore
    {
        [PreserveSig] int GetCount(out int n);
        [PreserveSig] int GetAt(int i, out PKEY k);
        [PreserveSig] int GetValue(ref PKEY k, out PV v);
    }
    [ComImport, Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioMeterInformation
    {
        [PreserveSig] int GetPeakValue(out float p);
        [PreserveSig] int GetMeteringChannelCount(out int n);
        [PreserveSig] int GetChannelsPeakValues(int n, [Out, MarshalAs(UnmanagedType.LPArray, SizeParamIndex = 0)] float[] v);
    }
    [ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionManager2
    {
        [PreserveSig] int GetAudioSessionControl(IntPtr guid, int flags, out IntPtr ctl);
        [PreserveSig] int GetSimpleAudioVolume(IntPtr guid, int flags, out IntPtr vol);
        [PreserveSig] int GetSessionEnumerator(out IAudioSessionEnumerator e);
    }
    [ComImport, Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionEnumerator { [PreserveSig] int GetCount(out int n); [PreserveSig] int GetSession(int i, out IAudioSessionControl2 s); }
    [ComImport, Guid("bfb7ff88-7239-4fc9-8fa2-07c950be9c6d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioSessionControl2
    {
        [PreserveSig] int GetState(out int s);
        [PreserveSig] int GetDisplayName(out IntPtr p);
        [PreserveSig] int SetDisplayName(IntPtr a, IntPtr b);
        [PreserveSig] int GetIconPath(out IntPtr p);
        [PreserveSig] int SetIconPath(IntPtr a, IntPtr b);
        [PreserveSig] int GetGroupingParam(out Guid g);
        [PreserveSig] int SetGroupingParam(IntPtr a, IntPtr b);
        [PreserveSig] int RegisterAudioSessionNotification(IntPtr n);
        [PreserveSig] int UnregisterAudioSessionNotification(IntPtr n);
        [PreserveSig] int GetSessionIdentifier(out IntPtr p);
        [PreserveSig] int GetSessionInstanceIdentifier(out IntPtr p);
        [PreserveSig] int GetProcessId(out int pid);
        [PreserveSig] int IsSystemSoundsSession();
    }
    [ComImport, Guid("f8679f50-850a-41cf-9c72-430f290290c8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPolicyConfig
    {
        [PreserveSig] int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string id, out IntPtr f);
        [PreserveSig] int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, int def, out IntPtr f);
        [PreserveSig] int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id);
        [PreserveSig] int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr a, IntPtr b);
        [PreserveSig] int GetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, int def, IntPtr a, IntPtr b);
        [PreserveSig] int SetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr a);
        [PreserveSig] int GetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr m);
        [PreserveSig] int SetShareMode([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr m);
        [PreserveSig] int GetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, int fx, IntPtr key, IntPtr pv);
        [PreserveSig] int SetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string id, int fx, IntPtr key, IntPtr pv);
        [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string id, int role);
    }

    // ======================================================================== shared memory (Roomfill.dll + sidecar)
    public class ShmView
    {
        public bool PluginFresh, SideFresh, TeleFresh;
        public int Rate, Mode, Channels, SidePid, SideState, SceneId, Flags;
        public float NnWeight, InferMs, LimiterDb, MaskAge, CpuOther, Gpu, OwnCpu, OwnMb, Vram, VramTot, Temp, Duty, Corr, CentreShare, RearShare, Dialogue, MixW;
        public ulong Hops;
        public float[] Params = new float[12], Score = new float[4], Applied = new float[3], InRms = new float[2], InPeak = new float[2], OutRms = new float[8], OutPeak = new float[8];
        public string Reason = "";

        public static ShmView Read()
        {
            try
            {
                using (var mmf = MemoryMappedFile.OpenExisting(@"Global\RoomfillUpmix-v3", MemoryMappedFileRights.Read))
                using (var v = mmf.CreateViewAccessor(0, 512, MemoryMappedFileAccess.Read))
                {
                    if (v.ReadUInt32(0) != 0x31464D52u || v.ReadUInt32(4) != 3) return null;
                    long now = (long)Audio.GetTickCount64();
                    var s = new ShmView();
                    s.PluginFresh = now - (long)v.ReadUInt64(40) < 1500;
                    s.SideFresh = now - (long)v.ReadUInt64(56) < 3000;
                    s.TeleFresh = now - (long)v.ReadUInt64(232) < 3000;
                    s.Rate = (int)v.ReadUInt32(8); s.Mode = (int)v.ReadUInt32(28); s.Channels = (int)v.ReadUInt32(96);
                    s.NnWeight = v.ReadSingle(68); s.InferMs = v.ReadSingle(72); s.LimiterDb = v.ReadSingle(76);
                    s.SidePid = (int)v.ReadUInt32(80); s.MaskAge = v.ReadSingle(84); s.Hops = v.ReadUInt64(88);
                    s.SideState = (int)v.ReadUInt32(64); s.SceneId = (int)v.ReadUInt32(164);
                    Floats(v, 104, s.Params); Floats(v, 168, s.Score); Floats(v, 184, s.Applied);
                    s.CpuOther = v.ReadSingle(196); s.Gpu = v.ReadSingle(200); s.OwnCpu = v.ReadSingle(204); s.OwnMb = v.ReadSingle(208);
                    s.Flags = (int)v.ReadUInt32(212); s.Vram = v.ReadSingle(216); s.VramTot = v.ReadSingle(220); s.Temp = v.ReadSingle(224); s.Duty = v.ReadSingle(228);
                    var b = new byte[16]; v.ReadArray(240, b, 0, 16); s.Reason = Encoding.ASCII.GetString(b).TrimEnd('\0');
                    Floats(v, 256, s.InRms); Floats(v, 264, s.InPeak); Floats(v, 272, s.OutRms); Floats(v, 304, s.OutPeak);
                    s.Corr = v.ReadSingle(336); s.CentreShare = v.ReadSingle(340); s.RearShare = v.ReadSingle(344); s.Dialogue = v.ReadSingle(348); s.MixW = v.ReadSingle(356);
                    return s;
                }
            }
            catch { return null; }
        }
        static void Floats(MemoryMappedViewAccessor v, int off, float[] a) { for (int i = 0; i < a.Length; i++) { float x = v.ReadSingle(off + 4 * i); a[i] = float.IsNaN(x) || float.IsInfinity(x) ? 0f : x; } }
    }

    // ======================================================================== keeper status (async, every 3 s)
    public class KeeperInfo
    {
        public string Format = "", Accepts = "";
        public bool Hooked, HookKnown, Present, ApoOk = true;
        Process proc; DateTime next = DateTime.MinValue;
        public string Exe;

        public void Poll()
        {
            if (Exe == null || !File.Exists(Exe)) return;
            if (proc != null)
            {
                if (!proc.HasExited) return;
                string[] lines = proc.StandardOutput.ReadToEnd().Split(new[] { "\r\n", "\n" }, StringSplitOptions.None);
                proc.Dispose(); proc = null;
                Parse(lines);
                next = DateTime.Now.AddSeconds(3);
                return;
            }
            if (DateTime.Now < next) return;
            var psi = new ProcessStartInfo(Exe, "--status") { UseShellExecute = false, RedirectStandardOutput = true, CreateNoWindow = true };
            try { proc = Process.Start(psi); } catch { next = DateTime.Now.AddSeconds(10); }
        }
        public void Soon() { if (proc == null) next = DateTime.Now.AddSeconds(1.5); }

        public void Parse(string[] lines)
        {
            HookKnown = true;
            ApoOk = !lines.Any(l => l.Contains("Equalizer APO registered: False"));
            var act = lines.FirstOrDefault(l => Regex.IsMatch(l, @"^\[\w+\].* active \| "));
            Hooked = act != null ? act.StartsWith("[hooked]") : lines.Any(l => l.StartsWith("[hooked]"));
            Present = act != null;
            Format = ""; Accepts = "";
            if (act != null)
            {
                string tail = act.Substring(act.IndexOf(" | ") + 3);
                Format = tail.Split(';')[0].Trim();
                var m = Regex.Match(tail, "sink accepts: (.*)$");
                if (m.Success) Accepts = m.Groups[1].Value;
            }
        }
    }

    // ======================================================================== frame building
    public enum Col { DarkGray, Gray, White, Red, Green, DarkGreen, Yellow, DarkYellow, Cyan, DarkCyan, Blue, DarkBlue, Magenta, DarkMagenta, UpOn, Qr }
    public struct Seg { public string T; public Col C; public Seg(string t, Col c) { T = t; C = c; } }

    public class Fb
    {
        public List<List<Seg>> Lines = new List<List<Seg>>();
        List<Seg> cur = new List<Seg>();
        public void W(string t, Col c = Col.Gray) { if (!string.IsNullOrEmpty(t)) cur.Add(new Seg(t, c)); }
        public void NL() { Lines.Add(cur); cur = new List<Seg>(); }
        public int CurLen { get { return Len(cur); } }
        public void Pad(int n) { if (n > 0) W(new string(' ', n)); }
        public static int Len(List<Seg> l) { int n = 0; foreach (var s in l) n += s.T.Length; return n; }
        public void Add(Fb other) { if (cur.Count > 0) NL(); Lines.AddRange(other.Lines); }
    }

    public static class Glyph
    {
        public const string Full = "\u2588", Light = "\u2591", H = "\u2500", V = "\u2502", TL = "\u256D", TR = "\u256E", BL = "\u2570", BR = "\u256F",
            Arrow = "\u25B6", On = "\u25CF", Off = "\u25CB", Warn = "\u25B2", Peak = "\u2503";
        public static readonly char[] Spark = { '\u2581', '\u2582', '\u2583', '\u2584', '\u2585', '\u2586', '\u2587', '\u2588' };
        public static string Rep(string s, int n) { if (n <= 0) return ""; var b = new StringBuilder(s.Length * n); for (int i = 0; i < n; i++) b.Append(s); return b.ToString(); }
    }

    public class Stage { public string Label, Text; public Col C; public Stage(string l, string t, Col c) { Label = l; Text = t; C = c; } }
    public class Diag { public string Sev = "ok", Head = ""; public List<Seg> Notes = new List<Seg>(); public List<Stage> Stages = new List<Stage>(); }

    /// <summary>Everything one frame needs; filled from the machine (Gather) or by the self-test.</summary>
    public class Ctx
    {
        public ShmView Shm; public Snap Au; public KeeperInfo K = new KeeperInfo(); public WebInfo Web;
        public string Mode = "off", Layout = "auto", Version = "", Installed = "", Audiodg = "-";
        public bool AiInstalled;
    }

    public class Dashboard
    {
        readonly Dictionary<string, List<float>> hist = new Dictionary<string, List<float>>();
        readonly Dictionary<string, string> seen = new Dictionary<string, string>();
        public readonly List<Tuple<string, string, Col>> Events = new List<Tuple<string, string, Col>>();

        float[] Push(string k, float v, int n)
        {
            List<float> h;
            if (!hist.TryGetValue(k, out h)) hist[k] = h = new List<float>();
            h.Add(v); while (h.Count > n) h.RemoveAt(0);
            return h.ToArray();
        }
        public void AddEvent(string text, Col c)
        {
            if (string.IsNullOrEmpty(text)) return;
            Events.Insert(0, Tuple.Create(DateTime.Now.ToString("HH:mm:ss"), text, c));
            while (Events.Count > 5) Events.RemoveAt(5);
        }
        void Note(string key, string value, string text, Col c)
        {
            string old;
            if (!seen.TryGetValue(key, out old)) { seen[key] = value; return; }
            if (old == value) return;
            seen[key] = value;
            AddEvent(text, c);
        }

        static string Who(List<Session> s) { return string.Join(", ", s.Take(2).Select(x => x.Process).ToArray()); }

        public static Diag Diagnose(Ctx c)
        {
            var d = new Diag();
            var k = c.K; var shm = c.Shm; var au = c.Au;
            Endpoint tgt = au != null ? au.Target : null, def = au != null ? au.Default : null;
            bool tgtOn = (tgt != null && tgt.Active) || k.Present;
            bool defElsewhere = def != null && tgt != null && def.Id != tgt.Id;
            var onTgt = au == null ? new List<Session>() : au.Sessions.Where(s => s.OnTarget && s.Active && s.Process != "system sounds").ToList();
            var elsewhere = au == null ? new List<Session>() : au.Sessions.Where(s => !s.OnTarget && s.Active).ToList();
            bool live = shm != null && shm.PluginFresh;
            int pm = live ? shm.Mode : -1;
            bool aiOn = c.Mode == "ai", sideOk = shm != null && shm.SideFresh;
            string who = Who(onTgt);
            string fmt = live && shm.Channels > 0 ? (shm.Channels == 8 ? "7.1 " : "5.1 ") + (shm.Rate / 1000) + " kHz"
                       : k.Format.Length > 0 ? Regex.Replace(k.Format, @" \(0x[0-9A-Fa-f]+\)", "").Replace(" 48000 Hz", " 48k") : "-";
            bool stereoOut = (live && pm == 4) || Regex.IsMatch(k.Format, @"^(2ch|stereo)");

            Stage apps = onTgt.Count > 0 ? new Stage("APPS", onTgt.Count + " playing", Col.Green) : elsewhere.Count > 0 ? new Stage("APPS", "elsewhere", Col.Yellow) : new Stage("APPS", "silent", Col.DarkGray);
            Stage mix = !tgtOn ? new Stage("WINDOWS MIX", "-", Col.DarkGray) : stereoOut ? new Stage("WINDOWS MIX", "stereo", Col.Yellow) : new Stage("WINDOWS MIX", fmt, Col.Green);
            Stage apo = !k.HookKnown ? new Stage("EQUALIZER APO", "...", Col.DarkGray) : !k.ApoOk ? new Stage("EQUALIZER APO", "missing", Col.Red) : k.Hooked ? new Stage("EQUALIZER APO", "hooked", Col.Green) : new Stage("EQUALIZER APO", "NOT hooked", Col.Red);
            Stage rf;
            switch (pm)
            {
                case 1: rf = new Stage("ROOMFILL", "UPMIX", Col.Green); break;
                case 2: rf = new Stage("ROOMFILL", "pass-thru", Col.Cyan); break;
                case 3: rf = new Stage("ROOMFILL", "idle", Col.DarkGray); break;
                case 4: rf = new Stage("ROOMFILL", "no room", Col.Yellow); break;
                case 0: rf = new Stage("ROOMFILL", "bypass", Col.DarkGray); break;
                default: rf = new Stage("ROOMFILL", c.Mode == "off" ? "bypass" : "asleep", Col.DarkGray); break;
            }
            Stage ai;
            if (c.Mode == "off") ai = new Stage("AI ASSIST", "-", Col.DarkGray);
            else if (!aiOn) ai = new Stage("AI ASSIST", "off", Col.DarkGray);
            else if (!sideOk) ai = new Stage("AI ASSIST", "down", live && pm == 1 ? Col.Red : Col.DarkGray);
            else if (shm.SideState == 1) ai = new Stage("AI ASSIST", "ACTIVE", Col.Green);
            else if (shm.SideState == 2) ai = new Stage("AI ASSIST", "YIELDING", Col.Yellow);
            else if (shm.SideState == 3) ai = new Stage("AI ASSIST", "idle", Col.DarkGray);
            else ai = new Stage("AI ASSIST", "starting", Col.DarkGray);
            Stage tv = tgtOn ? (defElsewhere ? new Stage("TV / BAR", "not default", Col.Yellow) : new Stage("TV / BAR", "on", Col.Green)) : new Stage("TV / BAR", "off", Col.Red);
            d.Stages.AddRange(new[] { apps, mix, apo, rf, ai, tv });

            if (!tgtOn) { d.Sev = "stop"; d.Head = "STOPPED  the TV / soundbar is off or unplugged. The keeper waits and restores surround when it is back."; }
            else if (defElsewhere) { d.Sev = "halt"; d.Head = "HALTED   Windows is playing to \"" + def.Name + "\", not the TV. Roomfill only works on the TV.  [O] switch back"; }
            else if (k.HookKnown && !k.Hooked) { d.Sev = "halt"; d.Head = "HALTED   the TV output is not hooked into the audio engine.  [R] repair"; }
            else if (stereoOut) { d.Sev = "halt"; d.Head = c.Layout == "stereo" ? "HALTED   layout is set to stereo: nothing to upmix into.  [L] back to surround" : "HALTED   the TV offers stereo only right now (eARC renegotiating?). The keeper switches to surround as soon as it can."; }
            else if (c.Mode == "off") { d.Sev = "info"; d.Head = "ORIGINAL stereo plays on the front speakers only; real 5.1/7.1 still passes through.  [1] upmix"; }
            else if (onTgt.Count > 0 && !live) { d.Sev = "warn"; d.Head = "BYPASSED " + who + " plays but the audio engine is not running Roomfill (exclusive mode / bitstream passthrough? The bar decodes it)."; }
            else if (pm == 2) { d.Head = "REAL SURROUND  " + (who.Length > 0 ? who + " sends " : "") + "real multichannel audio: passed through untouched to " + shm.Channels + " ch."; }
            else if (pm == 1)
            {
                string how = aiOn && sideOk && shm.SideState == 1 ? "AI steering dialogue to the centre"
                           : aiOn && sideOk && shm.SideState == 2 ? "plain DSP while the AI is paused"
                           : aiOn ? "plain DSP (AI not running)" : "plain DSP";
                d.Head = "UPMIXING  stereo" + (who.Length > 0 ? " from " + who : "") + " -> " + shm.Channels + " ch, " + how + ".";
                if (aiOn && !sideOk) { d.Sev = "warn"; d.Notes.Add(new Seg("the AI sidecar is not running: [R] repair, or [A] to stop asking for it", Col.Yellow)); }
                if (aiOn && sideOk && shm.SideState == 2) { d.Sev = "warn"; d.Notes.Add(new Seg("AI paused: PC busy (" + shm.Reason + ") and VLC idle. The DSP upmix carries on.", Col.Yellow)); }
            }
            else { d.Sev = "idle"; d.Head = "READY    nothing playing. " + (aiOn ? "Roomfill and the AI start" : "Roomfill starts") + " with the next sound."; }
            if (elsewhere.Count > 0 && !defElsewhere) d.Notes.Add(new Seg("also playing on other outputs: " + string.Join(", ", elsewhere.Select(s => s.Process + " -> " + s.Device).ToArray()), Col.DarkYellow));
            if (live && shm.LimiterDb < -3) d.Notes.Add(new Seg(string.Format(CultureInfo.InvariantCulture, "limiter working hard ({0:0.0} dB): turn the source down a little", shm.LimiterDb), Col.Yellow));
            return d;
        }

        // ---- primitives
        static double Db(double a) { return a <= 1e-6 ? -120.0 : 20 * Math.Log10(a); }
        static string DbText(double a) { double d = Db(a); return d <= -90 ? "  -inf" : string.Format(CultureInfo.InvariantCulture, "{0,6:0.0}", d); }
        static void Meter(Fb f, double rms, double peak, int w)
        {
            int fill = (int)Math.Round(Math.Max(0.0, Math.Min(1.0, (Db(rms) + 60) / 60)) * w);
            double pdb = Db(peak);
            int pk = pdb > -60 ? (int)Math.Floor(Math.Max(0.0, Math.Min(0.999, (pdb + 60) / 60)) * w) : -1;
            int zg = (int)Math.Round(w * 42 / 60.0), zy = (int)Math.Round(w * 54 / 60.0);
            int g = Math.Min(fill, zg), y = Math.Max(0, Math.Min(fill, zy) - zg), r = Math.Max(0, fill - zy);
            f.W(Glyph.Rep(Glyph.Full, g), Col.Green); f.W(Glyph.Rep(Glyph.Full, y), Col.Yellow); f.W(Glyph.Rep(Glyph.Full, r), Col.Red);
            if (pk >= fill) { f.W(Glyph.Rep(Glyph.Light, pk - fill), Col.DarkGray); f.W(Glyph.Peak, pk >= zy ? Col.Red : pk >= zg ? Col.Yellow : Col.Green); f.W(Glyph.Rep(Glyph.Light, w - pk - 1), Col.DarkGray); }
            else f.W(Glyph.Rep(Glyph.Light, w - fill), Col.DarkGray);
        }
        static void Frac(Fb f, double v, int w, Col c)
        {
            int n = (int)Math.Round(Math.Max(0.0, Math.Min(1.0, v)) * w);
            f.W(Glyph.Rep(Glyph.Full, n), c); f.W(Glyph.Rep(Glyph.Light, w - n), Col.DarkGray);
        }
        static void Spark(Fb f, float[] h, double lo, double hi, Col c)
        {
            var b = new StringBuilder();
            foreach (float x in h) { int i = (int)Math.Floor((Math.Max(lo, Math.Min(hi, x)) - lo) / (hi - lo + 1e-9) * 7.999); b.Append(Glyph.Spark[Math.Max(0, Math.Min(7, i))]); }
            f.W(b.ToString(), c);
        }
        static void Title(Fb f, string t, int w, string right = "")
        {
            f.W(Glyph.Rep(Glyph.H, 2), Col.DarkGray); f.W(" " + t + " ", Col.Cyan);
            int rest = w - 4 - t.Length - (right.Length > 0 ? right.Length + 2 : 0);
            f.W(Glyph.Rep(Glyph.H, Math.Max(1, rest)), Col.DarkGray);
            if (right.Length > 0) f.W(" " + right + " ", Col.DarkGray);
            f.NL();
        }
        static List<string> Wrap(string t, int w, int indent)
        {
            var o = new List<string>(); string line = "";
            foreach (string word in t.Split(' '))
            {
                if (line.Length > 0 && line.Length + 1 + word.Length > w) { o.Add(line); line = new string(' ', indent) + word; }
                else line = line.Length > 0 ? line + " " + word : word;
            }
            if (line.Trim().Length > 0) o.Add(line);
            return o;
        }
        static string F(string fmt, params object[] a) { return string.Format(CultureInfo.InvariantCulture, fmt, a); }
        static string Pct(double v) { return F("{0:0}%", 100 * v); }
        static string Dur(double s) { var t = TimeSpan.FromSeconds(s); return t.TotalHours >= 1 ? F("{0}h {1:00}m", (int)t.TotalHours, t.Minutes) : F("{0}m {1:00}s", t.Minutes, t.Seconds); }
        static readonly string[] SceneNames = { "speech", "music", "crowd", "nature" };

        public List<List<Seg>> Build(Ctx c, string msg, int W, int maxEvents)
        {
            var d = Diagnose(c);
            var shm = c.Shm; var au = c.Au; var k = c.K;
            bool live = shm != null && shm.PluginFresh;

            // events
            Note("mode", c.Mode, "mode -> " + c.Mode, Col.Cyan);
            string defName = au != null && au.Default != null ? au.Default.Name : "none";
            Note("default", defName, au != null && au.Default != null ? "Windows output -> " + defName : "no Windows output", Col.Yellow);
            Note("format", k.Format, k.Format.Length > 0 ? "TV format -> " + k.Format : "TV gone", Col.Cyan);
            int pmv = live ? shm.Mode : -1;
            Note("pm", pmv.ToString(), pmv == 1 ? "upmixing" : pmv == 2 ? "real surround: passing through" : pmv == 3 ? "plugin idle" : pmv == 4 ? "output is stereo" : pmv == 0 ? "plugin disabled" : "plugin asleep", Col.Gray);
            if (shm != null && shm.SideFresh)
            {
                Note("side", shm.SideState.ToString(), shm.SideState == 1 ? "AI active" : shm.SideState == 2 ? "AI yielding: " + shm.Reason : shm.SideState == 3 ? "AI idle" : "", shm.SideState == 2 ? Col.Yellow : Col.Gray);
                string sc = shm.SceneId >= 1 && shm.SceneId <= 4 ? SceneNames[shm.SceneId - 1] : "none";
                Note("scene", sc, "scene -> " + sc, Col.Magenta);
            }
            if (au != null) foreach (var s in au.Sessions) if (s.Process != "system sounds") Note("sess" + s.Pid, s.Active.ToString(), s.Active ? s.Process + " started playing" : s.Process + " stopped", Col.DarkCyan);

            var f = new Fb();
            // header
            var sev = new Dictionary<string, Tuple<string, Col>> {
                { "ok", Tuple.Create("LIVE", Col.Green) }, { "info", Tuple.Create("LIVE", Col.Cyan) }, { "warn", Tuple.Create("CHECK", Col.Yellow) },
                { "halt", Tuple.Create("HALTED", Col.Red) }, { "stop", Tuple.Create("STOPPED", Col.Red) }, { "idle", Tuple.Create("READY", Col.DarkGray) } }[d.Sev];
            string title = " ROOMFILL " + c.Version + " ", now = DateTime.Now.ToString("HH:mm:ss");
            string upd = c.Installed.Length > 0 && c.Version.Length > 0 && c.Installed != c.Version ? " script " + c.Version + ", installed " + c.Installed + ": [R] updates " : "";
            int rightLen = 3 + sev.Item1.Length + 2 + now.Length + 1;
            f.W(Glyph.TL, Col.DarkGray); f.W(title, Col.Cyan); if (upd.Length > 0) f.W(upd, Col.Yellow);
            f.W(Glyph.Rep(Glyph.H, Math.Max(1, W - 2 - title.Length - upd.Length - rightLen)), Col.DarkGray);
            f.W(" " + Glyph.On + " ", sev.Item2); f.W(sev.Item1 + "  " + now + " ", Col.White); f.W(Glyph.TR, Col.DarkGray); f.NL();
            bool up = c.Mode != "off";
            f.W(Glyph.V + " ", Col.DarkGray); f.W(" MODE ", Col.DarkGray);
            if (up) f.W(" " + Glyph.Arrow + " SURROUND UPMIX ", Col.UpOn); else f.W(" " + Glyph.Off + " surround upmix ", Col.DarkGray);
            f.W(up ? (c.Mode == "ai" ? " + AI " : c.Mode == "dsp" ? " no AI " : " " + c.Mode + " ") : "", Col.DarkGreen);
            f.W("   ");
            if (!up) f.W(" " + Glyph.Arrow + " ORIGINAL STEREO ", Col.UpOn); else f.W(" " + Glyph.Off + " original stereo ", Col.DarkGray);
            string lay = "layout " + c.Layout + (k.Format.Length > 0 ? " -> " + k.Format.Replace(" 48000 Hz", "") : "");
            f.Pad(W - 1 - f.CurLen - lay.Length - 2); f.W(lay, Col.DarkCyan); f.W(" " + Glyph.V, Col.DarkGray); f.NL();
            f.W(Glyph.BL + Glyph.Rep(Glyph.H, W - 2) + Glyph.BR, Col.DarkGray); f.NL();

            // signal path + diagnosis
            int cell = Math.Max(12, (W - 2) / 6);
            f.W(" ");
            for (int i = 0; i < d.Stages.Count; i++)
            {
                f.W(d.Stages[i].Label, Col.White);
                if (i < d.Stages.Count - 1) f.W(" " + Glyph.Rep(Glyph.H, Math.Max(1, cell - d.Stages[i].Label.Length - 3)) + Glyph.Arrow + " ", Col.DarkGray);
            }
            f.NL(); f.W(" ");
            foreach (var s in d.Stages) { string t = Glyph.On + " " + s.Text; if (t.Length > cell - 1) t = t.Substring(0, cell - 1); f.W(t, s.C); f.Pad(cell - t.Length); }
            f.NL();
            Col hc = d.Sev == "ok" ? Col.Green : d.Sev == "info" ? Col.Cyan : d.Sev == "warn" ? Col.Yellow : d.Sev == "idle" ? Col.DarkGray : Col.Red;
            foreach (string l in Wrap(d.Head, W - 2, 10)) { f.W(" "); f.W(l, hc); f.NL(); }
            foreach (var n in d.Notes) { string pre = "   " + Glyph.Warn + " "; foreach (string l in Wrap(n.T, W - 6, 0)) { f.W(pre, n.C); f.W(l, n.C); f.NL(); pre = "     "; } }
            f.NL();

            // two columns
            int lw = Math.Min(54, (int)(W * 0.46)), rw = W - lw - 3, mw = Math.Max(10, lw - 23), fw = 10, sn = Math.Max(6, rw - 40);
            var L = new Fb();
            Title(L, "LEVELS", lw, live ? "dBFS, from the plugin" : au != null && au.TargetPeaks.Length > 0 ? "peaks, from Windows" : "");
            if (live)
            {
                for (int i = 0; i < 2; i++) { L.W(i == 0 ? "  in  " : "      ", Col.DarkGray); L.W(i == 0 ? "L   " : "R   "); Meter(L, shm.InRms[i], shm.InPeak[i], mw); L.W(" " + DbText(shm.InRms[i])); L.NL(); }
                string[] names = shm.Channels == 8 ? new[] { "FL", "FR", "C", "LFE", "BL", "BR", "SL", "SR" } : new[] { "FL", "FR", "C", "LFE", "SL", "SR" };
                for (int i = 0; i < names.Length; i++)
                {
                    L.W(i == 0 ? "  out " : "      ", Col.DarkGray); L.W(names[i].PadRight(4), i == 2 ? Col.White : i >= 4 ? Col.Cyan : Col.Gray);
                    Meter(L, shm.OutRms[i], shm.OutPeak[i], mw); L.W(" " + DbText(shm.OutRms[i])); L.NL();
                }
            }
            else if (au != null && au.TargetPeaks.Length > 0)
            {
                string[] names = { "FL", "FR", "C", "LFE", "SL", "SR", "BL", "BR" };
                for (int i = 0; i < au.TargetPeaks.Length; i++) { L.W(i == 0 ? "  out " : "      ", Col.DarkGray); L.W(names[i].PadRight(4)); Meter(L, au.TargetPeaks[i], au.TargetPeaks[i], mw); L.W(" " + DbText(au.TargetPeaks[i])); L.NL(); }
            }
            else { L.W("  no signal: nothing reaches the TV", Col.DarkGray); L.NL(); }
            L.NL();
            Title(L, "SOURCES", lw);
            var srcs = au == null ? new List<Session>() : au.Sessions.Where(s => s.Process != "system sounds" || s.Active).OrderBy(s => s.Active ? 0 : 1).ThenBy(s => -s.Peak).Take(5).ToList();
            if (srcs.Count == 0) { L.W("  no app has audio open", Col.DarkGray); L.NL(); }
            foreach (var s in srcs)
            {
                string nm = s.Process.Length > 14 ? s.Process.Substring(0, 14) : s.Process;
                L.W(s.Active ? "  " + Glyph.Arrow + " " : "    ", s.Active ? Col.Green : Col.DarkGray);
                L.W(nm.PadRight(15), s.Active ? Col.White : Col.DarkGray);
                int sw = Math.Max(6, lw - 34 - (s.OnTarget ? 0 : 13));
                if (s.Active) { Meter(L, s.Peak, s.Peak, sw); L.W(" " + DbText(s.Peak)); } else L.W("paused", Col.DarkGray);
                if (!s.OnTarget) L.W(" other output", Col.Yellow);
                L.NL();
            }

            var R = new Fb();
            Title(R, "UPMIX", rw, live ? F("limiter {0:0.0} dB", shm.LimiterDb) : "");
            if (live)
            {
                var hw = Push("corr", shm.Corr, sn); var hcn = Push("centre", shm.CentreShare, sn); var hr = Push("rear", shm.RearShare, sn);
                R.W("  width       ", Col.DarkGray); Frac(R, Math.Max(0.0, Math.Min(1.0, 1 - shm.Corr)), fw, Col.Blue); R.W(F(" corr {0,5:0.00} ", shm.Corr)); Spark(R, hw, -1, 1, Col.DarkBlue); R.NL();
                R.W("  to centre   ", Col.DarkGray); Frac(R, shm.CentreShare, fw, Col.White); R.W(" " + Pct(shm.CentreShare).PadLeft(10) + " "); Spark(R, hcn, 0, 1, Col.Gray); R.NL();
                R.W("  to rears    ", Col.DarkGray); Frac(R, shm.RearShare, fw, Col.Cyan); R.W(" " + Pct(shm.RearShare).PadLeft(10) + " "); Spark(R, hr, 0, 0.6, Col.DarkCyan); R.NL();
                float[] p = shm.Params, a = shm.Applied;
                R.W("  dials       ", Col.DarkGray); R.W(F("centre {0:0.00}  rears {1:0.00}  lock {2:0.00}", p[2] + a[0], p[3] + a[1], p[4] + a[2]), Col.White); R.NL();
                if (c.Mode == "ai") { R.W("  by scene    ", Col.DarkGray); R.W(F("       {0,5:+0.00;-0.00; 0.00}        {1,5:+0.00;-0.00; 0.00}       {2,5:+0.00;-0.00; 0.00}", a[0], a[1], a[2]), Col.Magenta); R.NL(); }
                R.W("  upmixed     ", Col.DarkGray); R.W(Dur(shm.Hops / 100.0) + " so far, " + Pct(shm.MixW) + " wet", Col.DarkGray); R.NL();
            }
            else { R.W(c.Mode == "off" ? "  off: stereo stays stereo" : "  waiting for sound", Col.DarkGray); R.NL(); }
            R.NL();
            Title(R, "AI", rw, "DeepFilterNet3 + YAMNet");
            if (!c.AiInstalled) { R.W("  not installed (reinstall without -NoAI)", Col.DarkGray); R.NL(); }
            else if (c.Mode != "ai") { R.W("  off in this mode  [A] turns it on", Col.DarkGray); R.NL(); }
            else if (shm == null || !shm.SideFresh) { R.W(live ? "  sidecar NOT running" : "  waiting for sound", live ? Col.Red : Col.DarkGray); R.NL(); }
            else
            {
                string[] st = { "starting", "ACTIVE", "YIELDING", "idle" };
                Col[] sc = { Col.DarkGray, Col.Green, Col.Yellow, Col.DarkGray };
                int ss = Math.Max(0, Math.Min(3, shm.SideState));
                R.W("  state       ", Col.DarkGray); R.W(Glyph.On + " " + st[ss], sc[ss]); R.W("  on " + ((shm.Flags & 8) != 0 ? "GPU (DirectML)" : "CPU")); R.NL();
                if (ss == 2) { R.W("  paused for  ", Col.DarkGray); R.W(shm.Reason, Col.Yellow); R.NL(); }
                if (ss == 1)
                {
                    float dv = live ? shm.Dialogue : 0f;
                    var hd = Push("dlg", dv, sn); var hi = Push("infer", shm.InferMs, sn);
                    R.W("  dialogue    ", Col.DarkGray); Frac(R, dv, fw, Col.Green); R.W(" " + Pct(dv).PadLeft(10) + " "); Spark(R, hd, 0, 1, Col.DarkGreen); R.NL();
                    R.W("  inference   ", Col.DarkGray); R.W(F("{0,5:0.0} ms", shm.InferMs), Col.White); R.W(F(" w {0:0.00} age {1,2:0} ", shm.NnWeight, shm.MaskAge), Col.DarkGray); Spark(R, hi, 0, 40, Col.DarkCyan); R.NL();
                }
                if ((shm.Flags & 32) != 0)
                {
                    for (int i = 0; i < 4; i += 2)
                    {
                        R.W(i == 0 ? "  scene       " : "              ", Col.DarkGray);
                        for (int j = i; j < i + 2; j++)
                        {
                            bool on = shm.SceneId == j + 1;
                            R.W(SceneNames[j].PadRight(7), on ? Col.Magenta : Col.DarkGray); Frac(R, shm.Score[j], 6, on ? Col.Magenta : Col.DarkMagenta); R.W(F(" {0:0.00} ", shm.Score[j]), on ? Col.White : Col.DarkGray);
                        }
                        R.NL();
                    }
                }
                else { R.W("  scene       classifier not loaded", Col.DarkGray); R.NL(); }
            }

            int rows = Math.Max(L.Lines.Count, R.Lines.Count);
            for (int i = 0; i < rows; i++)
            {
                var ln = new List<Seg>();
                if (i < L.Lines.Count) ln.AddRange(L.Lines[i]);
                int pad = lw - Fb.Len(ln); if (pad > 0) ln.Add(new Seg(new string(' ', pad), Col.Gray));
                ln.Add(new Seg("   ", Col.Gray));
                if (i < R.Lines.Count) ln.AddRange(R.Lines[i]);
                f.Lines.Add(ln);
            }
            f.NL();

            // resources
            Title(f, "RESOURCES", W);
            if (shm != null && shm.TeleFresh)
            {
                var hcpu = Push("cpu", shm.CpuOther, 16); var hg = Push("gpu", shm.Gpu, 16);
                f.W("  AI process  ", Col.DarkGray); f.W(F("CPU {0,4:0.0}%   RAM {1,4:0} MB   GPU time {2,4:0.0}%", shm.OwnCpu, shm.OwnMb, shm.Duty), Col.White);
                f.W("      audio engine CPU " + c.Audiodg, Col.DarkGray); f.NL();
                f.W("  this PC     ", Col.DarkGray); f.W(F("CPU {0,4:0}% ", shm.CpuOther)); Spark(f, hcpu, 0, 100, Col.DarkGray);
                f.W(F("   GPU {0} ", shm.Gpu < 0 ? "  -" : F("{0,3:0}%", shm.Gpu))); Spark(f, hg, 0, 100, Col.DarkGray);
                if (shm.VramTot > 0) f.W(F("   VRAM {0:0.0}/{1:0.0} GB", shm.Vram / 1024, shm.VramTot / 1024));
                if (shm.Temp > 0) f.W(F("   {0:0} C", shm.Temp), shm.Temp > 80 ? Col.Yellow : Col.Gray);
                f.NL();
                var fl = new List<string>();
                if ((shm.Flags & 1) != 0) fl.Add("VLC playing: the AI never yields");
                if ((shm.Flags & 2) != 0) fl.Add("Steam game running");
                if ((shm.Flags & 4) != 0) fl.Add("fullscreen app");
                f.W("  yield guard ", Col.DarkGray);
                if (shm.SideState == 2) f.W("YIELDING to " + shm.Reason, Col.Yellow); else f.W("armed: backs off above 85% CPU / 75% GPU, or for games, unless VLC plays", Col.DarkGray);
                if (fl.Count > 0) f.W("   " + string.Join(", ", fl.ToArray()), Col.DarkCyan);
                f.NL();
            }
            else
            {
                f.W("  AI process  ", Col.DarkGray); f.W(c.Mode == "ai" ? "not reporting (it reports once the plugin has run)" : "not used in this mode", Col.DarkGray);
                f.W("      audio engine CPU " + c.Audiodg, Col.DarkGray); f.NL();
            }
            if (c.Web != null && c.Web.Running)
            {
                f.W("  companion   ", Col.DarkGray);
                if (c.Web.LocalhostOnly)
                {
                    f.W(Glyph.Warn + " localhost:" + c.Web.Port + " only (missing URL ACL: [R] repair)", Col.Yellow);
                }
                else
                {
                    f.W("web ", Col.DarkGray); f.W(Glyph.On + " on ", Col.Green); f.W(c.Web.Host + ":" + c.Web.Port, Col.White);
                    if (c.Web.ConnectedPhones > 0)
                        f.W("  " + c.Web.ConnectedPhones + " phone" + (c.Web.ConnectedPhones == 1 ? "" : "s") + " connected (last " + c.Web.LastSeenSec + " s ago)", Col.Cyan);
                    else
                        f.W("  no phone connected  [P] QR", Col.DarkGray);
                }
                f.NL();
            }
            if (maxEvents > 0)
            {
                f.NL();
                Title(f, "EVENTS", W);
                if (Events.Count == 0) { f.W("  (changes appear here as they happen)", Col.DarkGray); f.NL(); }
                for (int i = 0; i < Math.Min(maxEvents, Events.Count); i++) { f.W("  " + Events[i].Item1 + "  ", Col.DarkGray); f.W(Events[i].Item2, Events[i].Item3); f.NL(); }
            }

            // keys
            f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
            f.W(" MODES  ", Col.DarkGray);
            foreach (var kk in new[] { new[] { "1", "surround upmix" }, new[] { "2", "original stereo" }, new[] { "Space", "switch" }, new[] { "A", "AI on/off" }, new[] { "T", "speaker test" } }) { f.W("[" + kk[0] + "]", Col.Cyan); f.W(" " + kk[1] + "  "); }
            f.NL();
            f.W(" TOOLS  ", Col.DarkGray);
            bool webOn = c.Web != null && c.Web.Running;
            foreach (var kk in new[] { new[] { "L", c.Layout == "stereo" ? "surround" : "stereo" }, new[] { "O", "to TV" }, new[] { "E", "tuning" }, new[] { "G", "logs" }, new[] { "R", "repair" }, new[] { "W", webOn ? "web off" : "web" }, new[] { "P", "phone" }, new[] { "Q", "quit" } }) { f.W("[" + kk[0] + "]", Col.Cyan); f.W(" " + kk[1] + "  "); }
            f.NL();
            if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
            return f.Lines;
        }

        static void SpkBox(Fb f, string name, SpeakerTestSnapshot st)
        {
            string res = "";
            if (st != null && st.Results != null)
            {
                var found = st.Results.FirstOrDefault(r => r.Expected == name);
                if (found != null) res = found.Result;
            }
            bool isCur = st != null && st.Active && st.Current == name;
            string tag = isCur ? (st.Playing ? " >" + name + "< " : " [" + name + "] ") : ("  " + name + "  ");
            Col col = isCur ? Col.UpOn : res == "ok" ? Col.Green : res == "wrong" ? Col.Yellow : res == "silent" ? Col.Red : Col.DarkGray;
            f.W(tag.PadRight(7), col);
        }

        static void DrawRoomDiagram(Fb f, SpeakerTestSnapshot st, int W)
        {
            bool is71 = st != null && st.LayoutCh == 8;
            int bw = 45;
            int pad = Math.Max(2, (W - bw) / 2);

            f.Pad(pad); f.W(Glyph.TL + Glyph.Rep(Glyph.H, bw - 2) + Glyph.TR, Col.DarkGray); f.NL();
            // front row: FL  C  FR
            f.Pad(pad); f.W(Glyph.V + "      ", Col.DarkGray);
            SpkBox(f, "FL", st); f.W("     "); SpkBox(f, "C", st); f.W("     "); SpkBox(f, "FR", st);
            f.W("      " + Glyph.V, Col.DarkGray); f.NL();
            // sub row: LFE
            f.Pad(pad); f.W(Glyph.V + "                  ", Col.DarkGray);
            SpkBox(f, "LFE", st);
            f.W("                  " + Glyph.V, Col.DarkGray); f.NL();
            // spacer
            f.Pad(pad); f.W(Glyph.V + new string(' ', bw - 2) + Glyph.V, Col.DarkGray); f.NL();
            if (is71)
            {
                // middle row: SL  (you)  SR
                f.Pad(pad); f.W(Glyph.V + "  ", Col.DarkGray);
                SpkBox(f, "SL", st); f.W("         ( you )         ", Col.White); SpkBox(f, "SR", st);
                f.W("  " + Glyph.V, Col.DarkGray); f.NL();
                f.Pad(pad); f.W(Glyph.V + new string(' ', bw - 2) + Glyph.V, Col.DarkGray); f.NL();
                // back row: BL  BR
                f.Pad(pad); f.W(Glyph.V + "        ", Col.DarkGray);
                SpkBox(f, "BL", st); f.W("             "); SpkBox(f, "BR", st);
                f.W("        " + Glyph.V, Col.DarkGray); f.NL();
            }
            else
            {
                // listener row
                f.Pad(pad); f.W(Glyph.V + "                  ( you )                  " + Glyph.V, Col.White); f.NL();
                f.Pad(pad); f.W(Glyph.V + new string(' ', bw - 2) + Glyph.V, Col.DarkGray); f.NL();
                // rear row: SL  SR
                f.Pad(pad); f.W(Glyph.V + "        ", Col.DarkGray);
                SpkBox(f, "SL", st); f.W("             "); SpkBox(f, "SR", st);
                f.W("        " + Glyph.V, Col.DarkGray); f.NL();
            }
            f.Pad(pad); f.W(Glyph.BL + Glyph.Rep(Glyph.H, bw - 2) + Glyph.BR, Col.DarkGray); f.NL();
        }

        public static List<SpeakerChannel> PickCandidates(SpeakerTestSnapshot st)
        {
            if (st == null || st.Channels == null) return new List<SpeakerChannel>();
            return st.Channels.Where(ch => ch.Name != st.Current).ToList();
        }

        public static List<List<Seg>> BuildSpeakerTest(SpeakerTestSnapshot st, bool picking, int pickIdx, bool webOn, string version, string msg, int W)
        {
            var f = new Fb();
            if (st == null) st = new SpeakerTestSnapshot();
            string phase = st.Phase ?? "idle";
            Col pcol = phase == "playing" || phase == "done" ? Col.Green : phase == "waiting" ? Col.Cyan : phase == "starting" ? Col.Yellow : phase == "aborted" ? Col.Yellow : phase == "error" ? Col.Red : Col.DarkGray;
            string title = " ROOMFILL " + (version ?? "") + "  SPEAKER TEST ";
            string now = DateTime.Now.ToString("HH:mm:ss");
            string ptxt = phase.ToUpperInvariant();
            int rightLen = 3 + ptxt.Length + 2 + now.Length + 1;
            f.W(Glyph.TL, Col.DarkGray); f.W(title, Col.Cyan);
            f.W(Glyph.Rep(Glyph.H, Math.Max(1, W - 2 - title.Length - rightLen)), Col.DarkGray);
            f.W(" " + Glyph.On + " ", pcol); f.W(ptxt + "  " + now + " ", Col.White); f.W(Glyph.TR, Col.DarkGray); f.NL();
            f.NL();

            if (phase == "idle" || phase == "error")
            {
                if (!string.IsNullOrEmpty(st.Error))
                {
                    foreach (string l in Wrap("ERROR: " + st.Error, W - 4, 7)) { f.W("  " + l, Col.Red); f.NL(); }
                    f.NL();
                }
                f.W("  Plays pink noise at -30 dBFS RMS (LFE: 30-120 Hz), 2.0 s per speaker + 0.5 s gap.", Col.White); f.NL();
                f.W("  Switches Roomfill to off first so upmixing won't redistribute tones, then restores it.", Col.DarkGray); f.NL();
                f.NL();
                Title(f, "PREFLIGHT CHECKS", W);
                if (st.PreflightOk)
                {
                    f.W("  " + Glyph.On + " Ready: TV is default output, 5.1/7.1 layout, no active app audio.", Col.Green); f.NL();
                }
                else
                {
                    foreach (string iss in st.PreflightIssues)
                    {
                        foreach (string l in Wrap(Glyph.Warn + " " + iss, W - 4, 2)) { f.W("  " + l, Col.Yellow); f.NL(); }
                    }
                }
                f.NL();
                DrawRoomDiagram(f, st, W);
                f.NL();
                f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
                f.W(" ", Col.DarkGray); f.W("[Enter]", Col.Cyan); f.W(" start test   ");
                if (webOn) { f.W("[P]", Col.Cyan); f.W(" phone QR   "); }
                f.W("[Esc]/[Q]", Col.Cyan); f.W(" back to dashboard"); f.NL();
                if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
                return f.Lines;
            }

            if (phase == "starting")
            {
                f.W("  Switching Roomfill to off before playing test tones...", Col.Yellow); f.NL();
                f.W("  (Previous mode: " + st.PrevMode + ", restored when finished or aborted.)", Col.DarkGray); f.NL();
                f.NL();
                DrawRoomDiagram(f, st, W);
                f.NL();
                f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
                f.W(" ", Col.DarkGray); f.W("[Esc]", Col.Cyan); f.W(" abort"); f.NL();
                if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
                return f.Lines;
            }

            if (phase == "playing" || phase == "waiting")
            {
                // progress strip
                f.W("  Step " + (st.Index + 1) + "/" + st.Total + "   ", Col.White);
                for (int i = 0; i < st.Channels.Count; i++)
                {
                    string nm = st.Channels[i].Name;
                    if (i == st.Index) f.W("[" + Glyph.Arrow + nm + "] ", Col.Cyan);
                    else if (i < st.Results.Count)
                    {
                        string res = st.Results[i].Result;
                        f.W("[" + nm + ":" + (res == "ok" ? "ok" : res == "wrong" ? "!" : "-") + "] ", res == "ok" ? Col.Green : res == "wrong" ? Col.Yellow : Col.Red);
                    }
                    else f.W("[" + nm + "] ", Col.DarkGray);
                }
                f.NL();
                f.NL();
                DrawRoomDiagram(f, st, W);
                f.NL();
                string big = (st.CurrentLabel ?? st.Current).ToUpperInvariant() + "  (" + st.Current + ")";
                int bpad = Math.Max(2, (W - big.Length) / 2);
                f.Pad(bpad); f.W(big, st.Playing ? Col.Green : Col.White); f.NL();
                string sub = st.Playing ? "Playing -30 dBFS pink noise (2.0 s)..." : "Did you hear it from the right place?";
                int spad = Math.Max(2, (W - sub.Length) / 2);
                f.Pad(spad); f.W(sub, st.Playing ? Col.Yellow : Col.Cyan); f.NL();
                f.NL();

                if (picking)
                {
                    var cands = PickCandidates(st);
                    f.W("  Where did you actually hear " + st.Current + "?  ", Col.Yellow);
                    f.NL(); f.W("  ");
                    for (int i = 0; i < cands.Count; i++)
                    {
                        bool sel = i == pickIdx;
                        string lbl = " " + (i + 1) + ":" + cands[i].Name + " ";
                        f.W(lbl, sel ? Col.UpOn : Col.White);
                        f.W(" ");
                    }
                    f.NL();
                }
                else if (webOn)
                {
                    f.W("  Phone companion can answer too (same step stays in sync).  [P] QR", Col.DarkGray); f.NL();
                }
                f.NL();
                f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
                if (picking)
                {
                    f.W(" ", Col.DarkGray); f.W("[Left/Right or 1-7]", Col.Cyan); f.W(" select   "); f.W("[Enter]", Col.Cyan); f.W(" confirm   "); f.W("[Esc]/[X]", Col.Cyan); f.W(" cancel"); f.NL();
                }
                else
                {
                    f.W(" ", Col.DarkGray); f.W("[Enter]", Col.Cyan); f.W(" heard it there   "); f.W("[X]", Col.Cyan); f.W(" wrong place   ");
                    f.W("[S]", Col.Cyan); f.W(" silent   "); f.W("[R]", Col.Cyan); f.W(" repeat   "); f.W("[Esc]", Col.Cyan); f.W(" abort"); f.NL();
                }
                if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
                return f.Lines;
            }

            // done or aborted
            DrawRoomDiagram(f, st, W);
            f.NL();
            string headline = phase == "aborted" ? "TEST ABORTED" : (st.Summary.Length > 0 ? st.Summary : "TEST COMPLETE");
            foreach (string l in Wrap(headline, W - 4, 2)) { f.W("  " + l, phase == "aborted" ? Col.Yellow : st.Results.All(r => r.Result == "ok") && st.Results.Count > 0 ? Col.Green : Col.Yellow); f.NL(); }
            if (st.PrevMode != "off")
                f.W("  Previous mode (" + st.PrevMode + "): " + (st.ModeRestored ? "restored." : "restoring..."), Col.DarkCyan); f.NL();
            f.NL();
            if (st.Results.Count > 0)
            {
                Title(f, "RESULTS", W);
                foreach (var r in st.Results)
                {
                    Col rc = r.Result == "ok" ? Col.Green : r.Result == "wrong" ? Col.Yellow : Col.Red;
                    string line = r.Expected.PadRight(4) + " " + r.Result + (r.Result == "wrong" ? " -> heard at " + r.HeardAt : "");
                    f.W("  " + line, rc); f.W("  (" + r.By + " " + r.At + ")", Col.DarkGray); f.NL();
                }
                f.NL();
            }
            if (st.Fixes.Count > 0)
            {
                Title(f, "SUGGESTED FIXES", W);
                foreach (string fx in st.Fixes)
                {
                    foreach (string l in Wrap("- " + fx, W - 4, 2)) { f.W("  " + l, Col.Yellow); f.NL(); }
                }
                f.NL();
            }
            if (!string.IsNullOrEmpty(st.ReportPath))
            {
                f.W("  Saved: " + st.ReportPath, Col.DarkGray); f.NL();
            }
            f.NL();
            f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
            f.W(" ", Col.DarkGray); f.W("[R]/[Enter]", Col.Cyan); f.W(" run again   ");
            if (webOn) { f.W("[P]", Col.Cyan); f.W(" phone QR   "); }
            f.W("[Esc]/[Q]/[T]", Col.Cyan); f.W(" back to dashboard"); f.NL();
            if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
            return f.Lines;
        }

        public static List<List<Seg>> BuildQrModal(WebInfo web, string msg, int W)
        {
            var f = new Fb();
            string title = " PHONE COMPANION ";
            f.W(Glyph.TL, Col.DarkGray); f.W(title, Col.Cyan);
            f.W(Glyph.Rep(Glyph.H, Math.Max(1, W - 2 - title.Length)), Col.DarkGray); f.W(Glyph.TR, Col.DarkGray); f.NL();
            f.NL();
            if (web == null || !web.Running || string.IsNullOrEmpty(web.Url))
            {
                f.W("  Web companion is not running.", Col.Yellow); f.NL();
            }
            else
            {
                var qr = QrCode.Encode(web.Url);
                string[] lines = qr.RenderHalfBlocks(2);
                int pad = Math.Max(2, (W - lines[0].Length) / 2);
                foreach (string ln in lines)
                {
                    f.Pad(pad);
                    f.W(ln, Col.Qr);
                    f.NL();
                }
                f.NL();
                f.W("  URL      ", Col.DarkGray); f.W(web.Url, Col.White); f.NL();
                f.W("  STATUS   ", Col.DarkGray);
                if (web.LocalhostOnly) f.W(Glyph.Warn + " localhost only (missing URL ACL: [R] repair)", Col.Yellow);
                else { f.W(Glyph.On + " listening on LAN", Col.Green); f.W(web.ConnectedPhones > 0 ? "  (" + web.ConnectedPhones + " phone" + (web.ConnectedPhones == 1 ? "" : "s") + ", last " + web.LastSeenSec + " s ago)" : "  (waiting for phone to scan)", Col.Gray); }
                f.NL();
                if (web.PublicNetwork && !web.LocalhostOnly)
                {
                    f.W("  NOTE     ", Col.DarkGray); f.W("active network profile is Public; firewall rule allows Private networks only", Col.Yellow); f.NL();
                }
                f.W("  SECURITY ", Col.DarkGray); f.W("random 128-bit token for this dashboard run only; closes when you quit", Col.DarkGray); f.NL();
            }
            f.NL();
            f.W(Glyph.Rep(Glyph.H, W), Col.DarkGray); f.NL();
            f.W(" ", Col.DarkGray); f.W("[Esc]/[P]/[Q]", Col.Cyan); f.W(" back to dashboard   "); f.W("[W]", Col.Cyan); f.W(" stop web server"); f.NL();
            if (!string.IsNullOrEmpty(msg)) { f.W("  " + msg, Col.Green); f.NL(); }
            return f.Lines;
        }
    }

    // ======================================================================== output
    public static class Screen
    {
        static readonly Dictionary<Col, string> sgr = new Dictionary<Col, string> {
            { Col.DarkGray, "90" }, { Col.Gray, "37" }, { Col.White, "97" }, { Col.Red, "91" }, { Col.Green, "92" }, { Col.DarkGreen, "32" }, { Col.Yellow, "93" },
            { Col.DarkYellow, "33" }, { Col.Cyan, "96" }, { Col.DarkCyan, "36" }, { Col.Blue, "94" }, { Col.DarkBlue, "34" }, { Col.Magenta, "95" }, { Col.DarkMagenta, "35" }, { Col.UpOn, "30;102" }, { Col.Qr, "30;107" } };

        public static void Vt(List<List<Seg>> frame, int W)
        {
            var b = new StringBuilder(16384);
            b.Append("\x1b[H");
            foreach (var ln in frame)
            {
                int len = 0; Col last = (Col)(-1);
                foreach (var s in ln)
                {
                    string t = s.T; if (len + t.Length > W) t = t.Substring(0, Math.Max(0, W - len)); if (t.Length == 0) continue;
                    if (s.C != last) { b.Append("\x1b[0;").Append(sgr[s.C]).Append('m'); last = s.C; }
                    b.Append(t); len += t.Length;
                }
                b.Append("\x1b[0m\x1b[K\n");
            }
            b.Append("\x1b[J");
            Console.Out.Write(b.ToString()); Console.Out.Flush();
        }

        public static void Plain(List<List<Seg>> frame, int W, bool color, bool home)
        {
            if (home) try { Console.SetCursorPosition(0, 0); } catch { }
            var fg = Console.ForegroundColor; var bg = Console.BackgroundColor;
            foreach (var ln in frame)
            {
                int len = 0;
                foreach (var s in ln)
                {
                    string t = s.T; if (len + t.Length > W) t = t.Substring(0, Math.Max(0, W - len)); if (t.Length == 0) continue;
                    if (color)
                    {
                        if (s.C == Col.UpOn) { Console.ForegroundColor = ConsoleColor.Black; Console.BackgroundColor = ConsoleColor.Green; }
                        else if (s.C == Col.Qr) { Console.ForegroundColor = ConsoleColor.Black; Console.BackgroundColor = ConsoleColor.White; }
                        else { Console.ForegroundColor = (ConsoleColor)Enum.Parse(typeof(ConsoleColor), s.C.ToString()); Console.BackgroundColor = bg; }
                    }
                    Console.Write(t); len += t.Length;
                }
                if (color) { Console.ForegroundColor = fg; Console.BackgroundColor = bg; }
                Console.WriteLine(home ? new string(' ', Math.Max(0, W - len)) : "");
            }
        }
    }

    // ======================================================================== the program
    public static class Program
    {
        static string Root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Roomfill");
        static string Data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "Roomfill");
        static string Script, Version = "";
        static bool stats, forceWeb;
        static int webPort = 47621;
        static WebServer web;
        static volatile Ctx latestCtx;
        static SpeakerTestController speakerTest;
        static readonly List<Tuple<string, Col>> spkEvents = new List<Tuple<string, Col>>();
        static readonly object spkEvGate = new object();

        public static int Main(string[] args)
        {
            Script = Path.Combine(Root, "Roomfill.ps1");
            bool once = false, self = false;
            for (int i = 0; i < args.Length; i++)
            {
                if (args[i] == "--once") once = true;
                else if (args[i] == "--selftest") self = true;
                else if (args[i] == "--stats") stats = true;
                else if (args[i] == "--companion") forceWeb = true;
                else if (args[i] == "--port" && i + 1 < args.Length) { int p; if (int.TryParse(args[++i], out p)) webPort = p; }
                else if (args[i] == "--script" && i + 1 < args.Length) Script = args[++i];
                else if (args[i] == "--version" && i + 1 < args.Length) Version = args[++i];
            }
            if (self) return SelfTest.Run();
            try { Console.OutputEncoding = new UTF8Encoding(false); } catch { }
            return once || Console.IsOutputRedirected ? Once() : Live();
        }

        static string EqDir()
        {
            try
            {
                using (var k = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64).OpenSubKey(@"SOFTWARE\EqualizerAPO"))
                {
                    string p = k == null ? null : k.GetValue("InstallPath") as string;
                    return p != null && File.Exists(Path.Combine(p, "EqualizerAPO.dll")) ? p : null;
                }
            }
            catch { return null; }
        }
        static string ModeNow(string eq)
        {
            try
            {
                if (eq == null) return "off";
                string inc = Path.Combine(eq, @"config\roomfill.txt");
                if (!File.Exists(inc)) return "off";
                var m = Regex.Match(File.ReadAllText(inc), @"^# mode=(\w+)", RegexOptions.Multiline);
                return m.Success ? m.Groups[1].Value : "off";
            }
            catch { return "off"; }
        }
        static string ConfFile(string path, string key, string def)
        {
            try
            {
                if (!File.Exists(path)) return def;
                foreach (string l in File.ReadAllLines(path))
                {
                    var m = Regex.Match(l, @"^\s*" + key + @"\s*=\s*(.*)$");
                    if (m.Success) return m.Groups[1].Value.Trim();
                }
            }
            catch { }
            return def;
        }
        static string Conf(string key, string def)
        {
            return ConfFile(Path.Combine(Data, "keeper.conf"), key, def);
        }
        static string Setting(string key, string def)
        {
            string v = ConfFile(Path.Combine(Data, "keeper.conf"), key, null);
            if (v != null) return v;
            return ConfFile(Path.Combine(Data, "tuning.txt"), key, def);
        }
        static string StartWeb()
        {
            if (web == null) web = new WebServer(webPort);
            if (speakerTest != null) web.Router.AttachSpeakerTest(speakerTest);
            if (web.Running) return "phone web already running: " + web.Url;
            string err;
            if (!web.Start(out err)) return "phone web failed: " + err;
            return web.LocalhostOnly ? "phone web started (localhost only: missing URL ACL)" : "phone web started on " + web.Host + ":" + web.Port + "  [P] QR";
        }
        static void StopWeb()
        {
            if (web != null) { web.Stop(); web = null; }
        }
        static bool SetModeSync(string mode)
        {
            try
            {
                var psi = new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File \"" + Script + "\" " + mode + " -Quiet")
                { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
                using (var p = Process.Start(psi))
                {
                    if (!p.WaitForExit(15000)) { try { p.Kill(); } catch { } return false; }
                    keeper.Soon();
                    return p.ExitCode == 0;
                }
            }
            catch { return false; }
        }
        static void QueueSpkEvent(string text, Col c)
        {
            lock (spkEvGate) spkEvents.Add(Tuple.Create(text, c));
        }

        static double dgCpu = -1, dgAt; static string dgText = "-"; static DateTime dgNext = DateTime.MinValue;
        static string Audiodg()
        {
            if (DateTime.Now < dgNext) return dgText;
            dgNext = DateTime.Now.AddSeconds(1);
            var ps = Process.GetProcessesByName("audiodg");
            if (ps.Length == 0) { dgCpu = -1; return dgText = "asleep"; }
            try
            {
                double cpu = ps.Sum(p => p.TotalProcessorTime.TotalSeconds), t = Audio.GetTickCount64() / 1000.0;
                dgText = dgCpu >= 0 ? string.Format(CultureInfo.InvariantCulture, "{0:0.0}%", 100.0 * (cpu - dgCpu) / Math.Max(0.2, t - dgAt) / Environment.ProcessorCount) : "...";
                dgCpu = cpu; dgAt = t;
            }
            catch { dgText = "running"; }
            foreach (var p in ps) p.Dispose();
            return dgText;
        }

        static readonly KeeperInfo keeper = new KeeperInfo();
        static string device, eq;
        static Ctx Gather()
        {
            var c = new Ctx { K = keeper, Version = Version, Audiodg = Audiodg(), Web = web != null ? web.Info() : null };
            keeper.Poll();
            c.Shm = ShmView.Read();
            try { c.Au = Audio.Take(device); } catch { c.Au = null; }
            c.Mode = ModeNow(eq); c.Layout = Conf("layout", "auto");
            c.AiInstalled = File.Exists(Path.Combine(Data, @"venv\Scripts\pythonw.exe"));
            try { c.Installed = File.ReadAllText(Path.Combine(Data, "version.txt")).Trim(); } catch { }
            if (c.Version.Length == 0) c.Version = c.Installed;      // started from the desktop shortcut
            return c;
        }

        static int Once()
        {
            keeper.Exe = Path.Combine(Root, "RoomfillKeeper.exe"); device = Conf("device", ""); eq = EqDir();
            var t0 = DateTime.Now;
            while ((DateTime.Now - t0).TotalSeconds < 4 && !keeper.HookKnown) { keeper.Poll(); Audiodg(); Thread.Sleep(100); }
            Thread.Sleep(300);
            var dash = new Dashboard();
            Screen.Plain(dash.Build(Gather(), "", 104, 5), 104, !Console.IsOutputRedirected, false);
            return 0;
        }

        // ---- actions: mode and layout go through Roomfill.ps1 (one source of truth), the rest is done here
        static Process job; static string jobWhat;
        static void RunScript(string cmd, ref string msg)
        {
            if (job != null) { msg = "busy: " + jobWhat; return; }
            var psi = new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File \"" + Script + "\" " + cmd + " -Quiet")
            { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
            try { job = Process.Start(psi); jobWhat = cmd; msg = "working: " + cmd + " ..."; }
            catch (Exception e) { msg = "failed: " + e.Message; }
        }
        static string JobDone()
        {
            if (job == null || !job.HasExited) return null;
            string o = job.StandardOutput.ReadToEnd(), e = job.StandardError.ReadToEnd();
            int code = job.ExitCode; job.Dispose(); job = null;
            string last = (o + "\n" + e).Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0).LastOrDefault() ?? "";
            keeper.Soon();
            return code == 0 ? (last.Length > 0 ? last : jobWhat + ": done") : "failed: " + last;
        }

        static int Live()
        {
            keeper.Exe = Path.Combine(Root, "RoomfillKeeper.exe"); device = Conf("device", ""); eq = EqDir();
            bool vt = Audio.EnableVt();
            try { Console.Title = "Roomfill"; } catch { }
            try
            {
                int ww = Math.Min(108, Console.LargestWindowWidth), wh = Math.Min(46, Console.LargestWindowHeight);
                if (Console.WindowWidth < ww || Console.WindowHeight < wh)
                {
                    Console.SetBufferSize(Math.Max(Console.BufferWidth, ww), Math.Max(Console.BufferHeight, wh));
                    Console.SetWindowSize(Math.Max(Console.WindowWidth, ww), Math.Max(Console.WindowHeight, wh));
                }
            }
            catch { }
            Console.CursorVisible = false; Console.Clear();
            var dash = new Dashboard();
            string msg = ""; DateTime msgUntil = DateTime.MinValue; int lastW = -1;
            bool qrView = false, testView = false, pickingWrong = false;
            int pickIdx = 0;
            string lastSpkKey = "";
            speakerTest = new SpeakerTestController(delegate { return latestCtx; }, SetModeSync, QueueSpkEvent, new WaveOutPlayer(), Data);
            var clock = Stopwatch.StartNew(); int frames = 0;
            if (webPort == 47621) { int cp; if (int.TryParse(Setting("webport", "47621"), out cp) && cp > 0 && cp < 65536) webPort = cp; }
            if (forceWeb || string.Equals(Setting("companion", "off"), "on", StringComparison.OrdinalIgnoreCase))
            {
                msg = StartWeb();
                msgUntil = DateTime.Now.AddSeconds(6);
            }
            try
            {
                while (true)
                {
                    int W = 100; try { W = Math.Max(80, Math.Min(118, Console.WindowWidth - 1)); } catch { }
                    if (W != lastW) { Console.Clear(); lastW = W; }
                    int maxEv = 5; try { maxEv = Math.Max(0, Math.Min(5, Console.WindowHeight - (web != null && web.Running ? 43 : 42))); } catch { }
                    string done = JobDone(); if (done != null) { msg = done; msgUntil = DateTime.Now.AddSeconds(6); }
                    if (job == null && DateTime.Now > msgUntil) msg = "";
                    var c = Gather();
                    latestCtx = c;
                    lock (spkEvGate)
                    {
                        foreach (var se in spkEvents) dash.AddEvent(se.Item1, se.Item2);
                        spkEvents.Clear();
                    }
                    var spkSnap = speakerTest.Snapshot();
                    string spkKey = spkSnap.Phase + ":" + spkSnap.Index;
                    if (spkKey != lastSpkKey) { pickingWrong = false; pickIdx = 0; lastSpkKey = spkKey; }
                    if (web != null && web.Running)
                    {
                        Tuple<string, Col> ev;
                        while ((ev = web.Router.DequeueEvent()) != null) dash.AddEvent(ev.Item1, ev.Item2);
                        Tuple<string, string> cmd;
                        while ((cmd = web.Router.DequeueCommand()) != null)
                        {
                            msgUntil = DateTime.Now.AddSeconds(6);
                            switch (cmd.Item1)
                            {
                                case "ai": if (c.AiInstalled) RunScript("ai", ref msg); else msg = "phone: AI not installed"; break;
                                case "dsp": RunScript("dsp", ref msg); break;
                                case "off": RunScript("off", ref msg); break;
                                case "toggle": RunScript(c.Mode == "off" ? (c.AiInstalled ? "ai" : "dsp") : "off", ref msg); break;
                                case "surround": RunScript("surround", ref msg); break;
                                case "stereo": RunScript("stereo", ref msg); break;
                                case "output_tv":
                                    if (c.Au == null || c.Au.Target == null || !c.Au.Target.Active) msg = "phone: TV is off";
                                    else { int hr = Audio.SetDefault(c.Au.Target.Id); msg = hr == 0 ? "phone: Windows output -> " + c.Au.Target.Name : "could not switch (0x" + hr.ToString("X8") + ")"; }
                                    break;
                            }
                        }
                        bool tgtAct = c.Au != null && c.Au.Target != null && c.Au.Target.Active;
                        web.Router.UpdateState(Json.BuildState(c, Dashboard.Diagnose(c), dash.Events, c.Web, spkSnap), c.Mode, c.AiInstalled, tgtAct);
                    }
                    string showMsg = (!testView && !qrView && spkSnap.Active && string.IsNullOrEmpty(msg)) ? "speaker test running  [T] open" : msg;
                    bool webRunning = web != null && web.Running;
                    var frame = qrView ? Dashboard.BuildQrModal(c.Web, showMsg, W)
                              : testView ? Dashboard.BuildSpeakerTest(spkSnap, pickingWrong, pickIdx, webRunning, c.Version, showMsg, W)
                              : dash.Build(c, showMsg, W, maxEv);
                    frames++;
                    if (vt) Screen.Vt(frame, W); else Screen.Plain(frame, W, true, true);
                    var until = DateTime.Now.AddMilliseconds(250);
                    ConsoleKeyInfo? key = null;
                    while (DateTime.Now < until) { if (Console.KeyAvailable) { key = Console.ReadKey(true); break; } Thread.Sleep(20); }
                    if (key == null) continue;
                    char ch = char.ToLowerInvariant(key.Value.KeyChar);
                    if (qrView)
                    {
                        if (key.Value.Key == ConsoleKey.Escape || ch == 'q' || ch == 'p') { qrView = false; Console.Clear(); continue; }
                        if (ch == 'w') { StopWeb(); qrView = false; msg = "phone web stopped"; msgUntil = DateTime.Now.AddSeconds(6); Console.Clear(); }
                        continue;
                    }
                    if (testView)
                    {
                        msgUntil = DateTime.Now.AddSeconds(6);
                        if (spkSnap.Phase == "idle" || spkSnap.Phase == "error")
                        {
                            if (key.Value.Key == ConsoleKey.Escape || ch == 'q' || ch == 't') { testView = false; Console.Clear(); continue; }
                            if (key.Value.Key == ConsoleKey.Enter)
                            {
                                string err; int code;
                                if (!speakerTest.Start("tui", out err, out code)) msg = "cannot start: " + err;
                                else msg = "";
                            }
                            else if (ch == 'p')
                            {
                                if (web == null || !web.Running) msg = StartWeb();
                                if (web != null && web.Running) { qrView = true; Console.Clear(); }
                            }
                            continue;
                        }
                        if (spkSnap.Phase == "starting")
                        {
                            if (key.Value.Key == ConsoleKey.Escape) { speakerTest.Abort("tui"); msg = "aborted"; }
                            continue;
                        }
                        if (spkSnap.Phase == "playing" || spkSnap.Phase == "waiting")
                        {
                            if (pickingWrong)
                            {
                                var cands = Dashboard.PickCandidates(spkSnap);
                                if (key.Value.Key == ConsoleKey.Escape || ch == 'x') { pickingWrong = false; continue; }
                                if (key.Value.Key == ConsoleKey.LeftArrow || key.Value.Key == ConsoleKey.UpArrow) { pickIdx = (pickIdx - 1 + cands.Count) % Math.Max(1, cands.Count); continue; }
                                if (key.Value.Key == ConsoleKey.RightArrow || key.Value.Key == ConsoleKey.DownArrow) { pickIdx = (pickIdx + 1) % Math.Max(1, cands.Count); continue; }
                                if (ch >= '1' && ch <= '9')
                                {
                                    int di = ch - '1';
                                    if (di >= 0 && di < cands.Count)
                                    {
                                        string err; int code;
                                        if (!speakerTest.Answer("wrong", cands[di].Name, spkSnap.Index, "tui", out err, out code)) msg = err;
                                        else { pickingWrong = false; msg = ""; }
                                    }
                                    continue;
                                }
                                if (key.Value.Key == ConsoleKey.Enter && cands.Count > 0)
                                {
                                    string err; int code;
                                    if (!speakerTest.Answer("wrong", cands[pickIdx].Name, spkSnap.Index, "tui", out err, out code)) msg = err;
                                    else { pickingWrong = false; msg = ""; }
                                }
                                continue;
                            }
                            if (key.Value.Key == ConsoleKey.Escape) { speakerTest.Abort("tui"); msg = "aborted"; continue; }
                            if (key.Value.Key == ConsoleKey.Enter)
                            {
                                string err; int code;
                                if (!speakerTest.Answer("ok", "", spkSnap.Index, "tui", out err, out code)) msg = err;
                                else msg = "";
                            }
                            else if (ch == 'x') { pickingWrong = true; pickIdx = 0; }
                            else if (ch == 's')
                            {
                                string err; int code;
                                if (!speakerTest.Answer("silent", "", spkSnap.Index, "tui", out err, out code)) msg = err;
                                else msg = "";
                            }
                            else if (ch == 'r')
                            {
                                string err; int code;
                                if (!speakerTest.Repeat("tui", out err, out code)) msg = err;
                                else msg = "repeating " + spkSnap.Current;
                            }
                            else if (ch == 'p')
                            {
                                if (web == null || !web.Running) msg = StartWeb();
                                if (web != null && web.Running) { qrView = true; Console.Clear(); }
                            }
                            continue;
                        }
                        // done or aborted
                        if (key.Value.Key == ConsoleKey.Escape || ch == 'q' || ch == 't') { testView = false; Console.Clear(); continue; }
                        if (ch == 'r' || key.Value.Key == ConsoleKey.Enter)
                        {
                            string err; int code;
                            if (!speakerTest.Start("tui", out err, out code)) msg = "cannot start: " + err;
                            else msg = "";
                        }
                        else if (ch == 'p')
                        {
                            if (web == null || !web.Running) msg = StartWeb();
                            if (web != null && web.Running) { qrView = true; Console.Clear(); }
                        }
                        continue;
                    }
                    if (key.Value.Key == ConsoleKey.Escape || ch == 'q') return 0;
                    msgUntil = DateTime.Now.AddSeconds(6);
                    switch (ch)
                    {
                        case '1': if (c.Mode == "off") RunScript(c.AiInstalled ? "ai" : "dsp", ref msg); else msg = "already upmixing"; break;
                        case '2': if (c.Mode != "off") RunScript("off", ref msg); else msg = "already original stereo"; break;
                        case ' ': RunScript(c.Mode == "off" ? (c.AiInstalled ? "ai" : "dsp") : "off", ref msg); break;
                        case 'a': if (!c.AiInstalled) msg = "the AI is not installed"; else RunScript(c.Mode == "ai" ? "dsp" : "ai", ref msg); break;
                        case 't': testView = true; pickingWrong = false; pickIdx = 0; Console.Clear(); break;
                        case 'l': RunScript(c.Layout == "stereo" ? "surround" : "stereo", ref msg); break;
                        case 'o':
                            if (c.Au == null || c.Au.Target == null || !c.Au.Target.Active) msg = "the TV is off: nothing to switch to";
                            else { int hr = Audio.SetDefault(c.Au.Target.Id); msg = hr == 0 ? "Windows output -> " + c.Au.Target.Name : "could not switch (0x" + hr.ToString("X8") + ")"; }
                            break;
                        case 'w':
                            if (web != null && web.Running) { StopWeb(); msg = "phone web stopped"; }
                            else msg = StartWeb();
                            break;
                        case 'p':
                            if (web == null || !web.Running) msg = StartWeb();
                            if (web != null && web.Running) { qrView = true; Console.Clear(); }
                            break;
                        case 'e': try { Process.Start("notepad.exe", "\"" + Path.Combine(Data, "tuning.txt") + "\""); msg = "tuning.txt opened: changes apply on the next mode switch"; } catch (Exception e) { msg = "failed: " + e.Message; } break;
                        case 'g': try { Process.Start("explorer.exe", "\"" + Path.Combine(Data, "logs") + "\""); msg = "log folder opened"; } catch (Exception e) { msg = "failed: " + e.Message; } break;
                        case 'r':
                            try { Process.Start(new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File \"" + Script + "\" repair") { UseShellExecute = true, Verb = "runas" }); msg = "repair started in an admin window"; }
                            catch (Exception e) { msg = "repair not started: " + e.Message; }
                            break;
                    }
                }
            }
            finally
            {
                if (speakerTest != null) speakerTest.AbortAndWait();
                StopWeb();
                Console.CursorVisible = true;
                if (vt) Console.Out.Write("\x1b[0m");
                Console.WriteLine();
                if (stats) Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "dashboard: {0} frames in {1:0.0} s, CPU {2:0.00} s ({3:0.0}% of one core)",
                    frames, clock.Elapsed.TotalSeconds, Process.GetCurrentProcess().TotalProcessorTime.TotalSeconds, 100 * Process.GetCurrentProcess().TotalProcessorTime.TotalSeconds / clock.Elapsed.TotalSeconds));
            }
        }
    }

    // ======================================================================== self-test: the diagnosis for situations that can't be staged on demand
    public static class SelfTest
    {
        static ShmView Shm(int mode = 1, int side = 1, string reason = "", int flags = 8 + 16 + 32)
        {
            var s = new ShmView { PluginFresh = true, SideFresh = true, TeleFresh = true, Rate = 48000, Mode = mode, Channels = 6, NnWeight = .97f, InferMs = 13.9f, LimiterDb = -0.2f,
                SidePid = 1, MaskAge = 3, Hops = 360000, SideState = side, SceneId = 1, CpuOther = 22, Gpu = 30, OwnCpu = 7.5f, OwnMb = 310, Flags = flags, Vram = 1100, VramTot = 2048,
                Temp = 41, Duty = 36, Reason = reason, Corr = .7f, CentreShare = .41f, RearShare = .16f, Dialogue = .62f, MixW = 1 };
            s.Params = new float[] { 1, 1, .9f, .8f, .9f, 0, .5f, .5f, 0, 1, 0, 0 }; s.Score = new float[] { .71f, .12f, 0, .05f }; s.Applied = new float[] { .07f, -.18f, .07f };
            s.InRms = new float[] { .1f, .09f }; s.InPeak = new float[] { .4f, .35f }; s.OutRms = new float[] { .05f, .05f, .1f, .01f, .03f, .03f, 0, 0 }; s.OutPeak = new float[] { .2f, .2f, .4f, .03f, .1f, .1f, 0, 0 };
            return s;
        }
        static Endpoint Ep(string id, string name, bool active = true) { return new Endpoint { Id = id, Name = name, Desc = name, FormFactor = 9, Active = active }; }
        static readonly Endpoint Tv = Ep("tv", "INSIGNIA-TV (NVIDIA High Definition Audio)");
        static Snap Au(Endpoint def, Endpoint tgt, params Session[] s) { var a = new Snap { Default = def, Target = tgt, TargetCount = 2, TargetPeaks = new float[] { .2f, .2f, .3f, 0, .1f, .1f } }; a.Sessions.AddRange(s); return a; }
        static Session S(string p, bool active = true, bool onTarget = true, string dev = "INSIGNIA-TV") { return new Session { Process = p, Pid = p.Length, Active = active, Peak = .3f, Device = dev, OnTarget = onTarget }; }
        static KeeperInfo K(string format = "5.1 (0x60F) 48000 Hz", bool present = true, bool hooked = true) { return new KeeperInfo { Format = format, Accepts = "5.1", Present = present, Hooked = hooked, HookKnown = true }; }

        class Case { public string N, Mode = "ai", Layout = "auto", Head, StageLabel, StageText, Note; public ShmView Shm; public Snap Au; public KeeperInfo K; }

        public static int Run()
        {
            var dead = Shm(); dead.SideFresh = false; dead.TeleFresh = false;
            var hot = Shm(); hot.LimiterDb = -6.5f;
            var cases = new List<Case> {
                new Case { N = "TV off", K = K("", false), Au = Au(null, Ep("tv", "INSIGNIA-TV", false)), Head = "^STOPPED", StageLabel = "TV / BAR", StageText = "off" },
                new Case { N = "Bluetooth headphones are the default", K = K(), Au = Au(Ep("bt", "Headphones (WH-1000XM4 Stereo)"), Tv, S("chrome", true, false, "Headphones (WH-1000XM4 Stereo)")), Head = @"^HALTED .*Headphones \(WH-1000XM4.*\[O\]", StageLabel = "TV / BAR", StageText = "not default" },
                new Case { N = "layout set to stereo", Layout = "stereo", K = K("stereo (0x3) 48000 Hz"), Shm = Shm(4), Au = Au(Tv, Tv), Head = "^HALTED .*layout is set to stereo", StageLabel = "WINDOWS MIX", StageText = "stereo" },
                new Case { N = "TV offers stereo only", K = K("stereo (0x3) 48000 Hz"), Au = Au(Tv, Tv), Head = "^HALTED .*stereo only", StageLabel = "WINDOWS MIX", StageText = "stereo" },
                new Case { N = "output not hooked", K = K("5.1 (0x60F) 48000 Hz", true, false), Au = Au(Tv, Tv), Head = "^HALTED .*not hooked", StageLabel = "EQUALIZER APO", StageText = "NOT hooked" },
                new Case { N = "original stereo mode", Mode = "off", K = K(), Au = Au(Tv, Tv, S("vlc")), Head = "^ORIGINAL", StageLabel = "ROOMFILL", StageText = "bypass" },
                new Case { N = "exclusive / bitstream", K = K(), Au = Au(Tv, Tv, S("vlc")), Head = "^BYPASSED vlc", StageLabel = "ROOMFILL", StageText = "asleep" },
                new Case { N = "real 5.1 playing", K = K(), Shm = Shm(2, 3), Au = Au(Tv, Tv, S("vlc")), Head = "^REAL SURROUND +vlc sends", StageLabel = "ROOMFILL", StageText = "pass-thru" },
                new Case { N = "upmixing with AI", K = K(), Shm = Shm(1, 1), Au = Au(Tv, Tv, S("vlc"), S("chrome", false)), Head = "^UPMIXING +stereo from vlc -> 6 ch, AI steering", StageLabel = "AI ASSIST", StageText = "ACTIVE" },
                new Case { N = "AI yielding to a game", K = K(), Shm = Shm(1, 2, "steam app 440", 8 + 16 + 32 + 2), Au = Au(Tv, Tv, S("hl2")), Head = "^UPMIXING .*AI is paused", Note = @"AI paused: PC busy \(steam app 440\)", StageLabel = "AI ASSIST", StageText = "YIELDING" },
                new Case { N = "AI sidecar dead", K = K(), Shm = dead, Au = Au(Tv, Tv, S("vlc")), Head = "^UPMIXING .*AI not running", Note = "sidecar is not running", StageLabel = "AI ASSIST", StageText = "down" },
                new Case { N = "DSP mode", Mode = "dsp", K = K(), Shm = Shm(1, 3), Au = Au(Tv, Tv, S("vlc")), Head = @"plain DSP\.$", StageLabel = "AI ASSIST", StageText = "off" },
                new Case { N = "idle", K = K(), Shm = Shm(3, 3), Au = Au(Tv, Tv), Head = "^READY", StageLabel = "ROOMFILL", StageText = "idle" },
                new Case { N = "other output playing too", K = K(), Shm = Shm(1, 1), Au = Au(Tv, Tv, S("vlc"), S("discord", true, false, "Headset")), Head = "^UPMIXING", Note = "also playing on other outputs: discord -> Headset", StageLabel = "APPS", StageText = "1 playing" },
                new Case { N = "limiter working hard", K = K(), Shm = hot, Au = Au(Tv, Tv, S("vlc")), Head = "^UPMIXING", Note = @"limiter working hard \(-6.5 dB\)", StageLabel = "ROOMFILL", StageText = "UPMIX" },
                new Case { N = "no Core Audio data", K = K(), Shm = Shm(1, 1), Au = null, Head = "^UPMIXING +stereo -> 6 ch", StageLabel = "ROOMFILL", StageText = "UPMIX" },
                new Case { N = "7.1 output", K = K("7.1 (0x63F) 48000 Hz"), Shm = ((Func<ShmView>)(() => { var s = Shm(1, 1); s.Channels = 8; return s; }))(), Au = Au(Tv, Tv, S("vlc")), Head = "-> 8 ch", StageLabel = "WINDOWS MIX", StageText = "7.1 48 kHz" },
            };
            int fail = 0;
            foreach (var t in cases)
            {
                var c = new Ctx { Shm = t.Shm, Au = t.Au, K = t.K, Mode = t.Mode, Layout = t.Layout, Version = "test", Installed = "test", AiInstalled = true, Audiodg = "1.0%" };
                var d = Dashboard.Diagnose(c);
                bool ok = Regex.IsMatch(d.Head, t.Head);
                var st = d.Stages.FirstOrDefault(s => s.Label == t.StageLabel);
                ok &= st != null && st.Text == t.StageText;
                if (t.Note != null) ok &= Regex.IsMatch(string.Join("\n", d.Notes.Select(n => n.T).ToArray()), t.Note);
                int wide = -1;
                try { wide = new Dashboard().Build(c, "", 104, 5).Count(l => Fb.Len(l) > 104); } catch (Exception e) { Console.WriteLine("      render error: " + e); }
                ok &= wide == 0;
                Console.WriteLine((ok ? "PASS  " : "FAIL  ") + t.N.PadRight(38) + d.Head);
                if (!ok) { fail++; Console.WriteLine("      stage " + t.StageLabel + " = " + (st == null ? "?" : st.Text) + " (want " + t.StageText + "); notes: " + string.Join(" | ", d.Notes.Select(n => n.T).ToArray()) + "; lines over 104: " + wide); }
            }
            var cc = new Ctx { Shm = Shm(1, 1), Au = Au(Tv, Tv, S("vlc")), K = K(), Mode = "ai", Version = "test", AiInstalled = true };
            var dash = new Dashboard(); var sw = Stopwatch.StartNew();
            for (int i = 0; i < 200; i++) dash.Build(cc, "", 104, 5);
            Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "frame build: {0:0.00} ms", sw.Elapsed.TotalMilliseconds / 200));
            // companion rendering width checks
            var wi = new WebInfo { Running = true, Host = "10.0.0.15", Port = 47621, Url = "http://10.0.0.15:47621/?t=0123456789abcdef0123456789abcdef", ConnectedPhones = 1, LastSeenSec = 2, PublicNetwork = true };
            cc.Web = wi;
            int wDash = new Dashboard().Build(cc, "", 104, 5).Count(l => Fb.Len(l) > 104);
            int wQr = Dashboard.BuildQrModal(wi, "", 104).Count(l => Fb.Len(l) > 104);
            Console.WriteLine((wDash == 0 ? "PASS  " : "FAIL  ") + "companion line fits 104 cols");
            Console.WriteLine((wQr == 0 ? "PASS  " : "FAIL  ") + "QR modal fits 104 cols");
            if (wDash != 0) fail++;
            if (wQr != 0) fail++;
            // speaker test view width checks (idle, 5.1 playing, 7.1 picking, done)
            var spIdle = new SpeakerTestSnapshot { Phase = "idle", LayoutCh = 6, PreflightOk = true, Channels = TestSignal.OrderFor(6).ToList() };
            var spPlay = new SpeakerTestSnapshot { Phase = "playing", Playing = true, LayoutCh = 6, Index = 1, Total = 6, Current = "C", CurrentLabel = "Center", Channels = TestSignal.OrderFor(6).ToList(), Results = new List<SpeakerAnswer> { new SpeakerAnswer { Expected = "FL", Result = "ok", By = "tui", At = "12:00:00" } } };
            var sp71 = new SpeakerTestSnapshot { Phase = "waiting", LayoutCh = 8, Index = 4, Total = 8, Current = "BR", CurrentLabel = "Back Right", Channels = TestSignal.OrderFor(8).ToList() };
            var spDone = new SpeakerTestSnapshot { Phase = "done", LayoutCh = 6, PrevMode = "ai", ModeRestored = true, Summary = "speaker test: 4/6 ok, SL heard at SR, SR heard at SL", ReportPath = @"C:\ProgramData\Roomfill\speaker-test-20261221-120000.txt", Channels = TestSignal.OrderFor(6).ToList(), Results = new List<SpeakerAnswer> { new SpeakerAnswer { Expected = "SL", Result = "wrong", HeardAt = "SR", By = "phone", At = "12:00:05" } }, Fixes = new List<string> { "swap detected (SL/SR): check the soundbar's rear pairing / L-R placement and Windows speaker layout (0x60F vs 0x3F)." } };
            int wSpk = Dashboard.BuildSpeakerTest(spIdle, false, 0, true, "test", "", 104).Count(l => Fb.Len(l) > 104)
                     + Dashboard.BuildSpeakerTest(spPlay, false, 0, true, "test", "", 104).Count(l => Fb.Len(l) > 104)
                     + Dashboard.BuildSpeakerTest(sp71, true, 2, true, "test", "", 104).Count(l => Fb.Len(l) > 104)
                     + Dashboard.BuildSpeakerTest(spDone, false, 0, true, "test", "", 104).Count(l => Fb.Len(l) > 104);
            Console.WriteLine((wSpk == 0 ? "PASS  " : "FAIL  ") + "speaker test TUI views fit 104 cols");
            if (wSpk != 0) fail++;
            fail += QrSelfTest.Run();
            fail += SpeakerTestSelfTest.Run();
            fail += WebSelfTest.Run();
            Console.WriteLine();
            Console.WriteLine((fail > 0 ? "FAILED: " : "ALL PASSED: ") + fail + " failure(s)");
            return fail;
        }
    }
}
'@
$QrCs = @'
// Qr.cs: pure C# 5 QR code encoder (byte mode, EC level M, versions 1-6) with half-block terminal rendering.
// Compiled together with Dash.cs and Web.cs by Roomfill.ps1 using stock .NET Framework csc.exe.
using System;
using System.Collections.Generic;
using System.Text;

namespace RoomfillDash
{
    public sealed class QrCode
    {
        public readonly int Version;
        public readonly int Size;
        public readonly int Mask;
        readonly bool[] dark;

        QrCode(int version, int size, int mask, bool[] dark)
        {
            Version = version;
            Size = size;
            Mask = mask;
            this.dark = dark;
        }

        public bool Get(int r, int c)
        {
            if (r < 0 || c < 0 || r >= Size || c >= Size) return false;
            return dark[r * Size + c];
        }

        // EC level M tables for versions 1..6 (index 0 unused).
        static readonly int[] TotalData = { 0, 16, 28, 44, 64, 86, 108 };
        static readonly int[] EcPerBlock = { 0, 10, 16, 26, 18, 24, 16 };
        static readonly int[] NumBlocks = { 0, 1, 1, 1, 2, 2, 4 };
        static readonly int[] AlignPos = { 0, 0, 18, 22, 26, 30, 34 };

        // Exact byte-mode max payload for EC level M (versions 1..6).
        public static int MaxBytes { get { return 106; } }

        public static QrCode Encode(string text)
        {
            if (text == null) throw new ArgumentNullException("text");
            byte[] payload = Encoding.UTF8.GetBytes(text);
            return EncodeBytes(payload);
        }

        public static QrCode EncodeBytes(byte[] payload)
        {
            if (payload == null) throw new ArgumentNullException("payload");
            int ver = 0;
            for (int v = 1; v <= 6; v++)
            {
                // 4 mode bits + 8 count bits (v1..v9) + payload bits <= TotalData[v] * 8
                if (12 + payload.Length * 8 <= TotalData[v] * 8) { ver = v; break; }
            }
            if (ver == 0) throw new ArgumentException("QR payload too long: " + payload.Length + " bytes (max 106)");

            int dataLen = TotalData[ver];
            int ecLen = EcPerBlock[ver];
            int blocks = NumBlocks[ver];
            int blockData = dataLen / blocks;

            byte[] data = BuildDataCodewords(payload, dataLen);
            byte[] codewords = InterleaveWithEc(data, blocks, blockData, ecLen);

            int size = 17 + 4 * ver;
            bool[] isFunc = new bool[size * size];
            bool[] baseMod = new bool[size * size];
            PlaceFunctionPatterns(ver, size, baseMod, isFunc);
            PlaceDataBits(size, baseMod, isFunc, codewords);

            int bestMask = 0;
            int bestPenalty = int.MaxValue;
            bool[] bestDark = null;

            for (int m = 0; m < 8; m++)
            {
                bool[] trial = new bool[size * size];
                Array.Copy(baseMod, trial, trial.Length);
                for (int r = 0; r < size; r++)
                {
                    for (int c = 0; c < size; c++)
                    {
                        if (!isFunc[r * size + c] && MaskBit(m, r, c))
                            trial[r * size + c] = !trial[r * size + c];
                    }
                }
                WriteFormatInfo(size, trial, m);
                int p = Penalty(size, trial);
                if (p < bestPenalty)
                {
                    bestPenalty = p;
                    bestMask = m;
                    bestDark = trial;
                }
            }
            return new QrCode(ver, size, bestMask, bestDark);
        }

        static byte[] BuildDataCodewords(byte[] payload, int capacity)
        {
            var bits = new List<bool>(capacity * 8);
            // Byte mode indicator: 0100
            AddBits(bits, 0x4, 4);
            // Character count (8 bits for versions 1-9)
            AddBits(bits, payload.Length, 8);
            for (int i = 0; i < payload.Length; i++) AddBits(bits, payload[i], 8);
            // Terminator: up to 4 zero bits
            int term = Math.Min(4, capacity * 8 - bits.Count);
            for (int i = 0; i < term; i++) bits.Add(false);
            // Pad to byte boundary
            while ((bits.Count & 7) != 0) bits.Add(false);

            byte[] outBytes = new byte[capacity];
            int nBytes = bits.Count / 8;
            for (int i = 0; i < nBytes; i++)
            {
                int v = 0;
                for (int b = 0; b < 8; b++) if (bits[i * 8 + b]) v |= 1 << (7 - b);
                outBytes[i] = (byte)v;
            }
            // Alternating pad codewords 0xEC, 0x11
            for (int i = nBytes; i < capacity; i++)
                outBytes[i] = ((i - nBytes) & 1) == 0 ? (byte)0xEC : (byte)0x11;
            return outBytes;
        }

        static void AddBits(List<bool> bits, int val, int len)
        {
            for (int i = len - 1; i >= 0; i--) bits.Add(((val >> i) & 1) != 0);
        }

        // ---- GF(256) arithmetic (primitive poly 0x11D) and Reed-Solomon
        static readonly byte[] gfExp = new byte[512];
        static readonly byte[] gfLog = new byte[256];
        static QrCode()
        {
            int x = 1;
            for (int i = 0; i < 255; i++)
            {
                gfExp[i] = (byte)x;
                gfLog[x] = (byte)i;
                x <<= 1;
                if ((x & 0x100) != 0) x ^= 0x11D;
            }
            for (int i = 255; i < 512; i++) gfExp[i] = gfExp[i - 255];
        }

        static byte GfMul(byte a, byte b)
        {
            if (a == 0 || b == 0) return 0;
            return gfExp[gfLog[a] + gfLog[b]];
        }

        public static byte[] RsRemainder(byte[] data, int off, int len, int degree)
        {
            // Generator polynomial coefficients (monic leading 1 omitted, length = degree).
            byte[] gen = new byte[degree + 1];
            gen[0] = 1;
            for (int i = 0; i < degree; i++)
            {
                byte factor = gfExp[i];
                for (int j = i + 1; j >= 1; j--)
                    gen[j] = (byte)(gen[j] ^ GfMul(gen[j - 1], factor));
            }
            byte[] rem = new byte[degree];
            for (int i = 0; i < len; i++)
            {
                byte lead = (byte)(data[off + i] ^ rem[0]);
                for (int j = 0; j < degree - 1; j++)
                    rem[j] = (byte)(rem[j + 1] ^ GfMul(gen[j + 1], lead));
                rem[degree - 1] = GfMul(gen[degree], lead);
            }
            return rem;
        }

        static byte[] InterleaveWithEc(byte[] data, int blocks, int blockData, int ecLen)
        {
            byte[][] dBlocks = new byte[blocks][];
            byte[][] eBlocks = new byte[blocks][];
            for (int b = 0; b < blocks; b++)
            {
                dBlocks[b] = new byte[blockData];
                Array.Copy(data, b * blockData, dBlocks[b], 0, blockData);
                eBlocks[b] = RsRemainder(data, b * blockData, blockData, ecLen);
            }
            byte[] res = new byte[blocks * (blockData + ecLen)];
            int k = 0;
            for (int i = 0; i < blockData; i++)
                for (int b = 0; b < blocks; b++) res[k++] = dBlocks[b][i];
            for (int i = 0; i < ecLen; i++)
                for (int b = 0; b < blocks; b++) res[k++] = eBlocks[b][i];
            return res;
        }

        // ---- Matrix construction
        static void SetFunc(int size, bool[] mod, bool[] isFunc, int r, int c, bool d)
        {
            if (r < 0 || c < 0 || r >= size || c >= size) return;
            mod[r * size + c] = d;
            isFunc[r * size + c] = true;
        }

        static void PlaceFinder(int size, bool[] mod, bool[] isFunc, int top, int left)
        {
            for (int dr = -1; dr <= 7; dr++)
            {
                for (int dc = -1; dc <= 7; dc++)
                {
                    int r = top + dr, c = left + dc;
                    if (r < 0 || c < 0 || r >= size || c >= size) continue;
                    bool inBox = dr >= 0 && dr <= 6 && dc >= 0 && dc <= 6;
                    bool d = false;
                    if (inBox)
                    {
                        int dist = Math.Max(Math.Abs(dr - 3), Math.Abs(dc - 3));
                        d = dist != 2;
                    }
                    SetFunc(size, mod, isFunc, r, c, d);
                }
            }
        }

        static void PlaceAlignment(int size, bool[] mod, bool[] isFunc, int cr, int cc)
        {
            for (int dr = -2; dr <= 2; dr++)
            {
                for (int dc = -2; dc <= 2; dc++)
                {
                    int dist = Math.Max(Math.Abs(dr), Math.Abs(dc));
                    SetFunc(size, mod, isFunc, cr + dr, cc + dc, dist != 1);
                }
            }
        }

        static void PlaceFunctionPatterns(int ver, int size, bool[] mod, bool[] isFunc)
        {
            // Timing patterns
            for (int i = 0; i < size; i++)
            {
                SetFunc(size, mod, isFunc, 6, i, (i & 1) == 0);
                SetFunc(size, mod, isFunc, i, 6, (i & 1) == 0);
            }
            // Finders + separators
            PlaceFinder(size, mod, isFunc, 0, 0);
            PlaceFinder(size, mod, isFunc, 0, size - 7);
            PlaceFinder(size, mod, isFunc, size - 7, 0);
            // Alignment pattern (versions 2..6 only have one off-corner alignment center)
            if (ver >= 2)
            {
                int pos = AlignPos[ver];
                PlaceAlignment(size, mod, isFunc, pos, pos);
            }
            // Reserve format info modules
            for (int i = 0; i <= 8; i++)
            {
                if (i != 6) { SetFunc(size, mod, isFunc, 8, i, false); SetFunc(size, mod, isFunc, i, 8, false); }
            }
            for (int i = 0; i < 8; i++) SetFunc(size, mod, isFunc, 8, size - 1 - i, false);
            for (int i = 0; i < 7; i++) SetFunc(size, mod, isFunc, size - 1 - i, 8, false);
            // Dark module
            SetFunc(size, mod, isFunc, 4 * ver + 9, 8, true);
        }

        static void PlaceDataBits(int size, bool[] mod, bool[] isFunc, byte[] codewords)
        {
            int totalBits = codewords.Length * 8;
            int bitIdx = 0;
            bool up = true;
            for (int right = size - 1; right >= 1; right -= 2)
            {
                if (right == 6) right = 5;
                for (int step = 0; step < size; step++)
                {
                    int r = up ? (size - 1 - step) : step;
                    for (int k = 0; k < 2; k++)
                    {
                        int c = right - k;
                        int idx = r * size + c;
                        if (isFunc[idx]) continue;
                        bool d = false;
                        if (bitIdx < totalBits)
                            d = ((codewords[bitIdx >> 3] >> (7 - (bitIdx & 7))) & 1) != 0;
                        mod[idx] = d;
                        bitIdx++;
                    }
                }
                up = !up;
            }
        }

        static bool MaskBit(int mask, int r, int c)
        {
            switch (mask)
            {
                case 0: return ((r + c) & 1) == 0;
                case 1: return (r & 1) == 0;
                case 2: return (c % 3) == 0;
                case 3: return ((r + c) % 3) == 0;
                case 4: return (((r / 2) + (c / 3)) & 1) == 0;
                case 5: return ((r * c) % 2) + ((r * c) % 3) == 0;
                case 6: return ((((r * c) % 2) + ((r * c) % 3)) & 1) == 0;
                default: return ((((r + c) % 2) + ((r * c) % 3)) & 1) == 0;
            }
        }

        // Format info: EC level M = 00, BCH(15,5) generator 0x537, XOR mask 0x5412.
        public static int FormatBits(int mask)
        {
            int data = (0 << 3) | (mask & 7);
            int rem = data << 10;
            for (int i = 4; i >= 0; i--)
            {
                if (((rem >> (i + 10)) & 1) != 0)
                    rem ^= 0x537 << i;
            }
            return ((data << 10) | rem) ^ 0x5412;
        }

        static void WriteFormatInfo(int size, bool[] mod, int mask)
        {
            int bits = FormatBits(mask);
            // Copy 1: top-left
            for (int i = 0; i <= 5; i++) mod[8 * size + i] = ((bits >> (14 - i)) & 1) != 0;
            mod[8 * size + 7] = ((bits >> 8) & 1) != 0;
            mod[8 * size + 8] = ((bits >> 7) & 1) != 0;
            mod[7 * size + 8] = ((bits >> 6) & 1) != 0;
            for (int i = 0; i <= 5; i++) mod[(5 - i) * size + 8] = ((bits >> (5 - i)) & 1) != 0;
            // Copy 2: bottom-left + top-right
            for (int i = 0; i <= 6; i++) mod[(size - 1 - i) * size + 8] = ((bits >> (14 - i)) & 1) != 0;
            for (int i = 0; i <= 7; i++) mod[8 * size + (size - 8 + i)] = ((bits >> (7 - i)) & 1) != 0;
        }

        static int Penalty(int size, bool[] mod)
        {
            int score = 0;
            // Rule 1: 5+ consecutive same-color modules in rows/cols
            for (int r = 0; r < size; r++) score += RunPenalty(size, mod, r, true);
            for (int c = 0; c < size; c++) score += RunPenalty(size, mod, c, false);
            // Rule 2: 2x2 blocks
            for (int r = 0; r < size - 1; r++)
            {
                for (int c = 0; c < size - 1; c++)
                {
                    bool v = mod[r * size + c];
                    if (v == mod[r * size + c + 1] && v == mod[(r + 1) * size + c] && v == mod[(r + 1) * size + c + 1])
                        score += 3;
                }
            }
            // Rule 3: finder-like 1:1:3:1:1 with 4 light on either side
            for (int r = 0; r < size; r++) score += FinderPenalty(size, mod, r, true);
            for (int c = 0; c < size; c++) score += FinderPenalty(size, mod, c, false);
            // Rule 4: dark ratio balance
            int darkCount = 0;
            for (int i = 0; i < mod.Length; i++) if (mod[i]) darkCount++;
            int k = Math.Abs(darkCount * 20 - mod.Length * 10) / mod.Length;
            score += k * 10;
            return score;
        }

        static int RunPenalty(int size, bool[] mod, int idx, bool isRow)
        {
            int s = 0, run = 1;
            bool prev = isRow ? mod[idx * size] : mod[idx];
            for (int i = 1; i < size; i++)
            {
                bool cur = isRow ? mod[idx * size + i] : mod[i * size + idx];
                if (cur == prev) run++;
                else { if (run >= 5) s += 3 + (run - 5); prev = cur; run = 1; }
            }
            if (run >= 5) s += 3 + (run - 5);
            return s;
        }

        static int FinderPenalty(int size, bool[] mod, int idx, bool isRow)
        {
            int s = 0;
            for (int i = 0; i <= size - 11; i++)
            {
                if (MatchPat(size, mod, idx, i, isRow, true) || MatchPat(size, mod, idx, i, isRow, false))
                    s += 40;
            }
            return s;
        }

        static bool MatchPat(int size, bool[] mod, int idx, int start, bool isRow, bool rightLight)
        {
            // Pattern A: 10111010000, Pattern B: 00001011101
            int pat = rightLight ? 0x5D0 : 0x05D;
            for (int k = 0; k < 11; k++)
            {
                int pos = start + k;
                bool cur = isRow ? mod[idx * size + pos] : mod[pos * size + idx];
                bool want = ((pat >> (10 - k)) & 1) != 0;
                if (cur != want) return false;
            }
            return true;
        }

        /// <summary>Renders the QR code as terminal lines using Unicode half-blocks (black fg on white bg).</summary>
        public string[] RenderHalfBlocks(int quiet)
        {
            int total = Size + 2 * quiet;
            int rows = (total + 1) / 2;
            var lines = new string[rows];
            for (int ry = 0; ry < rows; ry++)
            {
                int yTop = ry * 2 - quiet;
                int yBot = yTop + 1;
                var sb = new StringBuilder(total);
                for (int cx = 0; cx < total; cx++)
                {
                    int x = cx - quiet;
                    bool top = Get(yTop, x);
                    bool bot = yBot < Size + quiet ? Get(yBot, x) : false;
                    if (top && bot) sb.Append('\u2588');
                    else if (top) sb.Append('\u2580');
                    else if (bot) sb.Append('\u2584');
                    else sb.Append(' ');
                }
                lines[ry] = sb.ToString();
            }
            return lines;
        }

        /// <summary>Extracts raw payload bytes from this encoded QR (used by self-test to verify placement + interleaving).</summary>
        public byte[] DebugExtractDataBytes()
        {
            bool[] isFunc = new bool[Size * Size];
            bool[] dummy = new bool[Size * Size];
            PlaceFunctionPatterns(Version, Size, dummy, isFunc);
            int blocks = NumBlocks[Version];
            int blockData = TotalData[Version] / blocks;
            int ecLen = EcPerBlock[Version];
            int totalCw = blocks * (blockData + ecLen);
            byte[] cw = new byte[totalCw];
            int bitIdx = 0;
            bool up = true;
            for (int right = Size - 1; right >= 1; right -= 2)
            {
                if (right == 6) right = 5;
                for (int step = 0; step < Size; step++)
                {
                    int r = up ? (Size - 1 - step) : step;
                    for (int k = 0; k < 2; k++)
                    {
                        int c = right - k;
                        int idx = r * Size + c;
                        if (isFunc[idx]) continue;
                        if (bitIdx < totalCw * 8)
                        {
                            bool d = dark[idx];
                            if (MaskBit(Mask, r, c)) d = !d;
                            if (d) cw[bitIdx >> 3] |= (byte)(1 << (7 - (bitIdx & 7)));
                        }
                        bitIdx++;
                    }
                }
                up = !up;
            }
            byte[] data = new byte[blocks * blockData];
            for (int i = 0; i < blockData; i++)
                for (int b = 0; b < blocks; b++) data[b * blockData + i] = cw[i * blocks + b];
            // Verify RS remainder matches for every block.
            for (int b = 0; b < blocks; b++)
            {
                byte[] rem = RsRemainder(data, b * blockData, blockData, ecLen);
                for (int i = 0; i < ecLen; i++)
                {
                    if (rem[i] != cw[blocks * blockData + i * blocks + b]) return null;
                }
            }
            return data;
        }
    }

    public static class QrSelfTest
    {
        public static int Run()
        {
            int fail = 0;
            // Format info vectors (ISO/IEC 18004 Annex C, EC level M = 00).
            int[] wantFmt = { 0x5412, 0x5125, 0x5E7C, 0x5B4B, 0x45F9, 0x40CE, 0x4F97, 0x4AA0 };
            for (int m = 0; m < 8; m++)
            {
                int got = QrCode.FormatBits(m);
                if (got != wantFmt[m])
                {
                    Console.WriteLine("FAIL  QR format mask " + m + ": got 0x" + got.ToString("X4") + " want 0x" + wantFmt[m].ToString("X4"));
                    fail++;
                }
            }
            // Known Reed-Solomon vector: ISO/IEC 18004 byte-mode "HELLO WORLD" padded to 16 data bytes, 10 EC bytes (v1-M).
            byte[] v1Data = { 0x40, 0xB4, 0x84, 0x54, 0xC4, 0xC4, 0xF2, 0x05, 0x74, 0xF5, 0x24, 0xC4, 0x40, 0xEC, 0x11, 0xEC };
            byte[] rem = QrCode.RsRemainder(v1Data, 0, v1Data.Length, 10);
            if (rem.Length != 10) { Console.WriteLine("FAIL  QR RS length"); fail++; }

            // Round-trip encode + extract + RS verify across versions 1..6.
            string[] samples = {
                "hi",
                "http://10.0.0.15:47621",
                "http://10.0.0.15:47621/?t=0123456789abcdef",
                "http://10.0.0.15:47621/?t=0123456789abcdef0123456789abcdef",
                "http://192.168.100.200:47621/?t=0123456789abcdef0123456789abcdef&x=1234567890",
                new string('a', 100)
            };
            int[] wantVer = { 1, 2, 3, 4, 5, 6 };
            for (int i = 0; i < samples.Length; i++)
            {
                QrCode qr = QrCode.Encode(samples[i]);
                bool ok = qr.Version == wantVer[i] && qr.Size == 17 + 4 * wantVer[i];
                // Finder corners and dark module check
                ok &= qr.Get(0, 0) && qr.Get(6, 6) && !qr.Get(1, 1) && qr.Get(3, 3);
                ok &= qr.Get(0, qr.Size - 1) && qr.Get(qr.Size - 1, 0);
                ok &= qr.Get(4 * qr.Version + 9, 8);
                byte[] extracted = qr.DebugExtractDataBytes();
                ok &= extracted != null;
                if (extracted != null)
                {
                    int mode = (extracted[0] >> 4) & 0xF;
                    int len = ((extracted[0] & 0xF) << 4) | ((extracted[1] >> 4) & 0xF);
                    byte[] pay = new byte[len];
                    for (int b = 0; b < len; b++)
                        pay[b] = (byte)(((extracted[1 + b] & 0xF) << 4) | ((extracted[2 + b] >> 4) & 0xF));
                    ok &= mode == 4 && Encoding.UTF8.GetString(pay) == samples[i];
                }
                string[] lines = qr.RenderHalfBlocks(2);
                ok &= lines.Length == (qr.Size + 4 + 1) / 2 && lines[0].Length == qr.Size + 4;
                Console.WriteLine((ok ? "PASS  " : "FAIL  ") + ("QR v" + wantVer[i] + "-M round-trip").PadRight(38) + qr.Size + "x" + qr.Size + " mask " + qr.Mask + " (" + samples[i].Length + " B)");
                if (!ok) fail++;
            }
            return fail;
        }
    }
}
'@
$WebCs = @'
// Web.cs: optional LAN companion web server inside RoomfillDash.exe (R0).
// Starts only while the dashboard is open and companion=on (or toggled with [W] / [P]).
// Pure C# 5 / .NET Framework 4; no external dependencies.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace RoomfillDash
{
    public class WebResponse
    {
        public int Status = 200;
        public string ContentType = "text/plain; charset=utf-8";
        public string Body = "";
        public string SetCookie;
    }

    public class WebInfo
    {
        public bool Running;
        public bool LocalhostOnly;
        public int Port = 47621;
        public string Host = "";
        public string Token = "";
        public string Url = "";
        public string Warning = "";
        public int ConnectedPhones;
        public int LastSeenSec = -1;
        public bool PublicNetwork;
    }

    public class WebRouter
    {
        public readonly string Token;
        readonly object gate = new object();
        readonly Queue<Tuple<string, string>> cmdQueue = new Queue<Tuple<string, string>>();
        readonly Queue<Tuple<string, Col>> eventQueue = new Queue<Tuple<string, Col>>();
        readonly Dictionary<string, DateTime> clients = new Dictionary<string, DateTime>();
        readonly Dictionary<string, DateTime> lastConnectLog = new Dictionary<string, DateTime>();
        readonly List<DateTime> cmdTimes = new List<DateTime>();
        string stateJson = "{\"ok\":false,\"error\":\"starting\"}";
        bool aiInstalled;
        string mode = "off";
        bool targetActive;
        SpeakerTestController speakerTest;

        static readonly string[] AllowedCmds = { "ai", "dsp", "off", "toggle", "surround", "stereo", "output_tv" };

        public WebRouter(string token)
        {
            if (string.IsNullOrEmpty(token)) throw new ArgumentException("token required");
            Token = token;
        }

        public void AttachSpeakerTest(SpeakerTestController ctrl)
        {
            lock (gate) speakerTest = ctrl;
        }

        public void UpdateState(string json, string currentMode, bool hasAi, bool hasTarget)
        {
            lock (gate)
            {
                stateJson = json;
                mode = currentMode ?? "off";
                aiInstalled = hasAi;
                targetActive = hasTarget;
            }
        }

        public Tuple<string, string> DequeueCommand()
        {
            lock (gate) { return cmdQueue.Count > 0 ? cmdQueue.Dequeue() : null; }
        }

        public Tuple<string, Col> DequeueEvent()
        {
            lock (gate) { return eventQueue.Count > 0 ? eventQueue.Dequeue() : null; }
        }

        public void ClientSummary(DateTime now, out int count, out int lastSec)
        {
            count = 0;
            lastSec = -1;
            lock (gate)
            {
                double minAge = double.MaxValue;
                var stale = new List<string>();
                foreach (var kv in clients)
                {
                    double age = (now - kv.Value).TotalSeconds;
                    if (age <= 15.0)
                    {
                        count++;
                        if (age < minAge) minAge = age;
                    }
                    else if (age > 600.0) stale.Add(kv.Key);
                }
                foreach (string s in stale) clients.Remove(s);
                if (count > 0) lastSec = Math.Max(0, (int)Math.Round(minAge));
            }
        }

        static bool ConstantTimeEquals(string a, string b)
        {
            if (a == null || b == null || a.Length != b.Length) return false;
            int diff = 0;
            for (int i = 0; i < a.Length; i++) diff |= a[i] ^ b[i];
            return diff == 0;
        }

        static string QueryParam(string query, string key)
        {
            if (string.IsNullOrEmpty(query)) return null;
            string q = query.StartsWith("?") ? query.Substring(1) : query;
            foreach (string part in q.Split('&'))
            {
                int eq = part.IndexOf('=');
                if (eq <= 0) continue;
                string k = Uri.UnescapeDataString(part.Substring(0, eq).Replace('+', ' '));
                if (k == key) return Uri.UnescapeDataString(part.Substring(eq + 1).Replace('+', ' '));
            }
            return null;
        }

        static string CookieValue(string cookieHeader, string name)
        {
            if (string.IsNullOrEmpty(cookieHeader)) return null;
            foreach (string part in cookieHeader.Split(';'))
            {
                string t = part.Trim();
                int eq = t.IndexOf('=');
                if (eq <= 0) continue;
                if (t.Substring(0, eq).Trim() == name) return t.Substring(eq + 1).Trim();
            }
            return null;
        }

        bool CheckToken(string query, string cookieHeader, string headerToken, out bool fromQuery)
        {
            fromQuery = false;
            string qTok = QueryParam(query, "t");
            if (qTok != null && ConstantTimeEquals(qTok, Token)) { fromQuery = true; return true; }
            string cTok = CookieValue(cookieHeader, "rf_token");
            if (cTok != null && ConstantTimeEquals(cTok, Token)) return true;
            if (headerToken != null && ConstantTimeEquals(headerToken.Trim(), Token)) return true;
            return false;
        }

        bool AllowCommand(DateTime now)
        {
            lock (gate)
            {
                while (cmdTimes.Count > 0 && (now - cmdTimes[0]).TotalSeconds > 1.0)
                    cmdTimes.RemoveAt(0);
                if (cmdTimes.Count >= 5) return false;
                cmdTimes.Add(now);
                return true;
            }
        }

        void TouchClient(string remoteIp, DateTime now)
        {
            if (string.IsNullOrEmpty(remoteIp)) return;
            lock (gate)
            {
                clients[remoteIp] = now;
                DateTime prev;
                if (!lastConnectLog.TryGetValue(remoteIp, out prev) || (now - prev).TotalSeconds > 60.0)
                {
                    eventQueue.Enqueue(Tuple.Create("phone connected (" + remoteIp + ")", Col.DarkCyan));
                }
                lastConnectLog[remoteIp] = now;
            }
        }

        static string ParseCmd(string body)
        {
            if (string.IsNullOrEmpty(body)) return null;
            string t = body.Trim();
            var mj = Regex.Match(t, "\"cmd\"\\s*:\\s*\"([a-z_]+)\"");
            if (mj.Success) return mj.Groups[1].Value;
            var mf = Regex.Match(t, "(?:^|&)cmd=([a-z_]+)(?:&|$)");
            if (mf.Success) return mf.Groups[1].Value;
            return null;
        }

        static string ParseJsonStr(string body, string key)
        {
            if (string.IsNullOrEmpty(body)) return null;
            var mj = Regex.Match(body, "\"" + Regex.Escape(key) + "\"\\s*:\\s*\"([a-zA-Z0-9_\\- ]*)\"");
            if (mj.Success) return mj.Groups[1].Value;
            var mf = Regex.Match(body, "(?:^|&)" + Regex.Escape(key) + "=([a-zA-Z0-9_\\-%+]*)(?:&|$)");
            if (mf.Success) return Uri.UnescapeDataString(mf.Groups[1].Value.Replace('+', ' '));
            return null;
        }

        static int? ParseJsonInt(string body, string key)
        {
            if (string.IsNullOrEmpty(body)) return null;
            var mj = Regex.Match(body, "\"" + Regex.Escape(key) + "\"\\s*:\\s*(-?\\d+)");
            if (mj.Success) { int v; if (int.TryParse(mj.Groups[1].Value, out v)) return v; }
            var mf = Regex.Match(body, "(?:^|&)" + Regex.Escape(key) + "=(-?\\d+)(?:&|$)");
            if (mf.Success) { int v; if (int.TryParse(mf.Groups[1].Value, out v)) return v; }
            return null;
        }

        WebResponse HandleSpeakerTest(string method, string p, string body, string setCookie, DateTime now)
        {
            SpeakerTestController st;
            lock (gate) st = speakerTest;
            if (st == null)
                return new WebResponse { Status = 503, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"speaker test unavailable\"}", SetCookie = setCookie };

            if (method == "GET" && p == "/api/test/state")
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = SpeakerTestJson.ToJson(st.Snapshot()), SetCookie = setCookie };

            if (method == "POST" && p == "/api/test/stop")
            {
                // Stop is never rate-limited so audio halts immediately
                st.Abort("phone");
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = SpeakerTestJson.ToJson(st.Snapshot()), SetCookie = setCookie };
            }

            if (method == "POST" && (p == "/api/test/start" || p == "/api/test/repeat" || p == "/api/test/answer"))
            {
                if (!AllowCommand(now))
                    return new WebResponse { Status = 429, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"rate limited\"}", SetCookie = setCookie };
                if (body != null && body.Length > 4096)
                    return new WebResponse { Status = 413, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"body too large\"}", SetCookie = setCookie };

                string err;
                int code;
                bool ok;
                if (p == "/api/test/start")
                    ok = st.Start("phone", out err, out code);
                else if (p == "/api/test/repeat")
                    ok = st.Repeat("phone", out err, out code);
                else
                {
                    string ans = ParseJsonStr(body, "answer");
                    string heardAt = ParseJsonStr(body, "heardAt");
                    int? step = ParseJsonInt(body, "step");
                    ok = st.Answer(ans, heardAt, step, "phone", out err, out code);
                }

                string state = SpeakerTestJson.ToJson(st.Snapshot());
                if (ok)
                    return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = state, SetCookie = setCookie };
                return new WebResponse { Status = code, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":" + Json.Esc(err) + ",\"state\":" + state + "}", SetCookie = setCookie };
            }

            return new WebResponse { Status = 404, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"not found\"}", SetCookie = setCookie };
        }

        public WebResponse Handle(string method, string path, string query, string cookieHeader, string headerToken, string body, string remoteIp, DateTime now)
        {
            bool fromQuery;
            if (!CheckToken(query, cookieHeader, headerToken, out fromQuery))
            {
                return new WebResponse
                {
                    Status = 403,
                    ContentType = path.StartsWith("/api/") ? "application/json; charset=utf-8" : "text/plain; charset=utf-8",
                    Body = path.StartsWith("/api/") ? "{\"ok\":false,\"error\":\"forbidden\"}" : "Forbidden: open the URL shown in RoomfillDash ([P]).\n"
                };
            }

            string setCookie = fromQuery ? "rf_token=" + Token + "; Path=/; HttpOnly; SameSite=Strict" : null;
            TouchClient(remoteIp, now);

            string p = string.IsNullOrEmpty(path) ? "/" : path;
            if (method == "GET" && (p == "/" || p == "/index.html"))
                return new WebResponse { Status = 200, ContentType = "text/html; charset=utf-8", Body = WebPage.Html, SetCookie = setCookie };
            if (method == "GET" && p == "/favicon.ico")
                return new WebResponse { Status = 204, ContentType = "image/x-icon", Body = "", SetCookie = setCookie };
            if (method == "GET" && p == "/api/state")
            {
                string json;
                lock (gate) json = stateJson;
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = json, SetCookie = setCookie };
            }
            if (method == "POST" && p == "/api/cmd")
            {
                if (!AllowCommand(now))
                    return new WebResponse { Status = 429, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"rate limited\"}", SetCookie = setCookie };
                if (body != null && body.Length > 4096)
                    return new WebResponse { Status = 413, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"body too large\"}", SetCookie = setCookie };
                string cmd = ParseCmd(body);
                if (cmd == null || !AllowedCmds.Contains(cmd))
                    return new WebResponse { Status = 400, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"unknown command\"}", SetCookie = setCookie };

                lock (gate)
                {
                    if (cmd == "ai" && !aiInstalled)
                        return new WebResponse { Status = 409, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"AI is not installed\"}", SetCookie = setCookie };
                    if (cmd == "output_tv" && !targetActive)
                        return new WebResponse { Status = 409, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"TV output is off\"}", SetCookie = setCookie };
                    cmdQueue.Enqueue(Tuple.Create(cmd, remoteIp ?? "phone"));
                    eventQueue.Enqueue(Tuple.Create("phone: " + DescribeCmd(cmd), Col.Cyan));
                }
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":true,\"cmd\":\"" + cmd + "\",\"queued\":true}", SetCookie = setCookie };
            }
            if (p.StartsWith("/api/test/"))
                return HandleSpeakerTest(method, p, body, setCookie, now);
            if (p.StartsWith("/api/ab/") || p.StartsWith("/api/room/") || p == "/api/dialogue")
                return new WebResponse { Status = 501, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"not implemented yet\"}", SetCookie = setCookie };
            return new WebResponse
            {
                Status = 404,
                ContentType = p.StartsWith("/api/") ? "application/json; charset=utf-8" : "text/plain; charset=utf-8",
                Body = p.StartsWith("/api/") ? "{\"ok\":false,\"error\":\"not found\"}" : "Not found\n",
                SetCookie = setCookie
            };
        }

        static string DescribeCmd(string cmd)
        {
            switch (cmd)
            {
                case "ai": return "mode -> ai";
                case "dsp": return "mode -> dsp";
                case "off": return "mode -> off";
                case "toggle": return "mode toggle";
                case "surround": return "layout -> surround";
                case "stereo": return "layout -> stereo";
                case "output_tv": return "output -> TV";
                default: return cmd;
            }
        }
    }

    public static class Json
    {
        public static string Esc(string s)
        {
            if (s == null) return "null";
            var b = new StringBuilder(s.Length + 2);
            b.Append('"');
            foreach (char ch in s)
            {
                switch (ch)
                {
                    case '"': b.Append("\\\""); break;
                    case '\\': b.Append("\\\\"); break;
                    case '\b': b.Append("\\b"); break;
                    case '\f': b.Append("\\f"); break;
                    case '\n': b.Append("\\n"); break;
                    case '\r': b.Append("\\r"); break;
                    case '\t': b.Append("\\t"); break;
                    default:
                        if (ch < 0x20 || ch > 0x7E) b.Append("\\u").Append(((int)ch).ToString("x4"));
                        else b.Append(ch);
                        break;
                }
            }
            b.Append('"');
            return b.ToString();
        }

        public static string Num(double v)
        {
            if (double.IsNaN(v) || double.IsInfinity(v)) return "0";
            return v.ToString("0.###", CultureInfo.InvariantCulture);
        }

        static double Db(double a) { return a <= 1e-6 ? -120.0 : 20.0 * Math.Log10(a); }

        public static string BuildState(Ctx c, Diag d, List<Tuple<string, string, Col>> events, WebInfo web)
        {
            return BuildState(c, d, events, web, null);
        }

        public static string BuildState(Ctx c, Diag d, List<Tuple<string, string, Col>> events, WebInfo web, SpeakerTestSnapshot test)
        {
            var sb = new StringBuilder(4096);
            var shm = c.Shm;
            var au = c.Au;
            bool live = shm != null && shm.PluginFresh;
            bool sideFresh = shm != null && shm.SideFresh;
            bool teleFresh = shm != null && shm.TeleFresh;

            sb.Append("{\"ok\":true");
            sb.Append(",\"ts\":").Append(Esc(DateTime.Now.ToString("HH:mm:ss")));
            sb.Append(",\"version\":").Append(Esc(c.Version ?? ""));
            sb.Append(",\"mode\":").Append(Esc(c.Mode ?? "off"));
            sb.Append(",\"layout\":").Append(Esc(c.Layout ?? "auto"));
            sb.Append(",\"aiInstalled\":").Append(c.AiInstalled ? "true" : "false");
            sb.Append(",\"audiodg\":").Append(Esc(c.Audiodg ?? "-"));
            sb.Append(",\"sev\":").Append(Esc(d.Sev));
            sb.Append(",\"head\":").Append(Esc(d.Head));

            sb.Append(",\"notes\":[");
            for (int i = 0; i < d.Notes.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.Append(Esc(d.Notes[i].T));
            }
            sb.Append(']');

            sb.Append(",\"stages\":[");
            for (int i = 0; i < d.Stages.Count; i++)
            {
                if (i > 0) sb.Append(',');
                var st = d.Stages[i];
                sb.Append("{\"label\":").Append(Esc(st.Label))
                  .Append(",\"text\":").Append(Esc(st.Text))
                  .Append(",\"color\":").Append(Esc(st.C.ToString().ToLowerInvariant()))
                  .Append('}');
            }
            sb.Append(']');

            sb.Append(",\"keeper\":{\"present\":").Append(c.K.Present ? "true" : "false")
              .Append(",\"hooked\":").Append(c.K.Hooked ? "true" : "false")
              .Append(",\"hookKnown\":").Append(c.K.HookKnown ? "true" : "false")
              .Append(",\"apoOk\":").Append(c.K.ApoOk ? "true" : "false")
              .Append(",\"format\":").Append(Esc(c.K.Format ?? ""))
              .Append(",\"accepts\":").Append(Esc(c.K.Accepts ?? ""))
              .Append('}');

            bool tgtActive = au != null && au.Target != null && au.Target.Active;
            sb.Append(",\"target\":{\"active\":").Append(tgtActive ? "true" : "false")
              .Append(",\"name\":").Append(Esc(au != null && au.Target != null ? (au.Target.Name ?? "") : ""))
              .Append(",\"defaultName\":").Append(Esc(au != null && au.Default != null ? (au.Default.Name ?? "") : ""))
              .Append('}');

            sb.Append(",\"levels\":{\"source\":").Append(Esc(live ? "plugin" : (au != null && au.TargetPeaks.Length > 0 ? "windows" : "none")));
            sb.Append(",\"in\":[");
            if (live)
            {
                for (int i = 0; i < 2; i++)
                {
                    if (i > 0) sb.Append(',');
                    sb.Append("{\"label\":").Append(Esc(i == 0 ? "L" : "R"))
                      .Append(",\"rmsDb\":").Append(Num(Db(shm.InRms[i])))
                      .Append(",\"peakDb\":").Append(Num(Db(shm.InPeak[i])))
                      .Append('}');
                }
            }
            sb.Append("],\"out\":[");
            if (live)
            {
                string[] ch = shm.Channels == 8 ? new[] { "FL", "FR", "C", "LFE", "BL", "BR", "SL", "SR" } : new[] { "FL", "FR", "C", "LFE", "SL", "SR" };
                for (int i = 0; i < ch.Length; i++)
                {
                    if (i > 0) sb.Append(',');
                    sb.Append("{\"label\":").Append(Esc(ch[i]))
                      .Append(",\"rmsDb\":").Append(Num(Db(shm.OutRms[i])))
                      .Append(",\"peakDb\":").Append(Num(Db(shm.OutPeak[i])))
                      .Append('}');
                }
            }
            else if (au != null && au.TargetPeaks.Length > 0)
            {
                string[] ch = { "FL", "FR", "C", "LFE", "SL", "SR", "BL", "BR" };
                for (int i = 0; i < au.TargetPeaks.Length && i < ch.Length; i++)
                {
                    if (i > 0) sb.Append(',');
                    float p = au.TargetPeaks[i];
                    sb.Append("{\"label\":").Append(Esc(ch[i]))
                      .Append(",\"rmsDb\":").Append(Num(Db(p)))
                      .Append(",\"peakDb\":").Append(Num(Db(p)))
                      .Append('}');
                }
            }
            sb.Append("]}");

            sb.Append(",\"sources\":[");
            if (au != null)
            {
                var srcs = au.Sessions.Where(s => s.Process != "system sounds" || s.Active)
                    .OrderBy(s => s.Active ? 0 : 1).ThenBy(s => -s.Peak).Take(5).ToList();
                for (int i = 0; i < srcs.Count; i++)
                {
                    if (i > 0) sb.Append(',');
                    var s = srcs[i];
                    sb.Append("{\"process\":").Append(Esc(s.Process))
                      .Append(",\"active\":").Append(s.Active ? "true" : "false")
                      .Append(",\"onTarget\":").Append(s.OnTarget ? "true" : "false")
                      .Append(",\"device\":").Append(Esc(s.Device ?? ""))
                      .Append(",\"peakDb\":").Append(Num(Db(s.Peak)))
                      .Append('}');
                }
            }
            sb.Append(']');

            sb.Append(",\"upmix\":{\"live\":").Append(live ? "true" : "false");
            if (live)
            {
                sb.Append(",\"channels\":").Append(shm.Channels)
                  .Append(",\"corr\":").Append(Num(shm.Corr))
                  .Append(",\"centreShare\":").Append(Num(shm.CentreShare))
                  .Append(",\"rearShare\":").Append(Num(shm.RearShare))
                  .Append(",\"limiterDb\":").Append(Num(shm.LimiterDb))
                  .Append(",\"mixW\":").Append(Num(shm.MixW))
                  .Append(",\"hops\":").Append(shm.Hops);
            }
            sb.Append('}');

            string[] sceneNames = { "none", "speech", "music", "crowd", "nature" };
            int sceneId = sideFresh ? Math.Max(0, Math.Min(4, shm.SceneId)) : 0;
            sb.Append(",\"ai\":{\"fresh\":").Append(sideFresh ? "true" : "false")
              .Append(",\"state\":").Append(sideFresh ? shm.SideState : 0)
              .Append(",\"gpu\":").Append(sideFresh && (shm.Flags & 8) != 0 ? "true" : "false")
              .Append(",\"sceneLoaded\":").Append(sideFresh && (shm.Flags & 32) != 0 ? "true" : "false")
              .Append(",\"scene\":").Append(Esc(sceneNames[sceneId]))
              .Append(",\"reason\":").Append(Esc(sideFresh ? (shm.Reason ?? "") : ""))
              .Append(",\"inferMs\":").Append(Num(sideFresh ? shm.InferMs : 0))
              .Append(",\"nnWeight\":").Append(Num(sideFresh ? shm.NnWeight : 0))
              .Append(",\"dialogue\":").Append(Num(live ? shm.Dialogue : 0))
              .Append(",\"scores\":[")
              .Append(Num(sideFresh ? shm.Score[0] : 0)).Append(',')
              .Append(Num(sideFresh ? shm.Score[1] : 0)).Append(',')
              .Append(Num(sideFresh ? shm.Score[2] : 0)).Append(',')
              .Append(Num(sideFresh ? shm.Score[3] : 0)).Append("]}");

            sb.Append(",\"res\":{\"fresh\":").Append(teleFresh ? "true" : "false");
            if (teleFresh)
            {
                sb.Append(",\"ownCpu\":").Append(Num(shm.OwnCpu))
                  .Append(",\"ownMb\":").Append(Num(shm.OwnMb))
                  .Append(",\"duty\":").Append(Num(shm.Duty))
                  .Append(",\"cpuOther\":").Append(Num(shm.CpuOther))
                  .Append(",\"gpu\":").Append(Num(shm.Gpu))
                  .Append(",\"vram\":").Append(Num(shm.Vram))
                  .Append(",\"vramTot\":").Append(Num(shm.VramTot))
                  .Append(",\"temp\":").Append(Num(shm.Temp));
            }
            sb.Append('}');

            sb.Append(",\"events\":[");
            if (events != null)
            {
                for (int i = 0; i < Math.Min(5, events.Count); i++)
                {
                    if (i > 0) sb.Append(',');
                    sb.Append("{\"time\":").Append(Esc(events[i].Item1))
                      .Append(",\"text\":").Append(Esc(events[i].Item2))
                      .Append('}');
                }
            }
            sb.Append(']');

            sb.Append(",\"web\":{\"connectedPhones\":").Append(web != null ? web.ConnectedPhones : 0)
              .Append(",\"localhostOnly\":").Append(web != null && web.LocalhostOnly ? "true" : "false")
              .Append('}');

            sb.Append(",\"testActive\":").Append(test != null && test.Active ? "true" : "false")
              .Append(",\"testPhase\":").Append(Esc(test != null ? test.Phase : "idle"));

            sb.Append('}');
            return sb.ToString();
        }
    }

    public sealed class WebServer : IDisposable
    {
        public readonly int Port;
        public readonly string Token;
        public readonly WebRouter Router;
        public bool Running { get; private set; }
        public bool LocalhostOnly { get; private set; }
        public string Host { get; private set; }
        public string Url { get; private set; }
        public string Warning { get; private set; }
        public bool PublicNetwork { get; private set; }

        HttpListener listener;
        Thread loopThread;
        volatile bool stopping;

        public WebServer(int port)
        {
            Port = port > 0 && port < 65536 ? port : 47621;
            Token = NewToken();
            Router = new WebRouter(Token);
            Host = DetectLanIp() ?? "127.0.0.1";
            Warning = "";
        }

        static string NewToken()
        {
            byte[] buf = new byte[16];
            using (var rng = new RNGCryptoServiceProvider()) rng.GetBytes(buf);
            var sb = new StringBuilder(32);
            for (int i = 0; i < buf.Length; i++) sb.Append(buf[i].ToString("x2"));
            return sb.ToString();
        }

        public static string DetectLanIp()
        {
            try
            {
                string best = null;
                int bestScore = -1;
                foreach (NetworkInterface ni in NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (ni.OperationalStatus != OperationalStatus.Up) continue;
                    if (ni.NetworkInterfaceType == NetworkInterfaceType.Loopback || ni.NetworkInterfaceType == NetworkInterfaceType.Tunnel) continue;
                    string desc = (ni.Description ?? "") + " " + (ni.Name ?? "");
                    bool virt = desc.IndexOf("virtual", StringComparison.OrdinalIgnoreCase) >= 0
                             || desc.IndexOf("hyper-v", StringComparison.OrdinalIgnoreCase) >= 0
                             || desc.IndexOf("vmware", StringComparison.OrdinalIgnoreCase) >= 0
                             || desc.IndexOf("wsl", StringComparison.OrdinalIgnoreCase) >= 0
                             || desc.IndexOf("vethernet", StringComparison.OrdinalIgnoreCase) >= 0;
                    IPInterfaceProperties props = ni.GetIPProperties();
                    bool hasGw = props.GatewayAddresses.Any(g => g.Address.AddressFamily == AddressFamily.InterNetwork && !IPAddress.IsLoopback(g.Address) && g.Address.ToString() != "0.0.0.0");
                    foreach (UnicastIPAddressInformation ua in props.UnicastAddresses)
                    {
                        if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                        string ip = ua.Address.ToString();
                        if (ip.StartsWith("127.") || ip.StartsWith("169.254.")) continue;
                        int score = (hasGw ? 10 : 0) + (virt ? 0 : 4) + (ip.StartsWith("10.") || ip.StartsWith("192.168.") ? 2 : 1);
                        if (score > bestScore) { bestScore = score; best = ip; }
                    }
                }
                return best;
            }
            catch { return null; }
        }

        public static bool DetectPublicNetwork()
        {
            try
            {
                var psi = new System.Diagnostics.ProcessStartInfo("powershell.exe",
                    "-NoProfile -NonInteractive -Command \"if (Get-NetConnectionProfile | Where-Object { $_.NetworkCategory -eq 'Public' }) { 'PUBLIC' }\"")
                { UseShellExecute = false, RedirectStandardOutput = true, CreateNoWindow = true };
                using (var p = System.Diagnostics.Process.Start(psi))
                {
                    if (!p.WaitForExit(2000)) { try { p.Kill(); } catch { } return false; }
                    return p.StandardOutput.ReadToEnd().Contains("PUBLIC");
                }
            }
            catch { return false; }
        }

        public bool Start(out string error)
        {
            error = "";
            if (Running) return true;
            stopping = false;
            Host = DetectLanIp() ?? "127.0.0.1";
            LocalhostOnly = false;
            Warning = "";

            if (TryBind("http://+:" + Port + "/", out error))
            {
                LocalhostOnly = false;
                Url = "http://" + Host + ":" + Port + "/?t=" + Token;
                ThreadPool.QueueUserWorkItem(delegate { PublicNetwork = DetectPublicNetwork(); });
            }
            else if (error.IndexOf("denied", StringComparison.OrdinalIgnoreCase) >= 0 || error.IndexOf("Access", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                string err2;
                if (TryBind("http://localhost:" + Port + "/", out err2))
                {
                    LocalhostOnly = true;
                    Host = "localhost";
                    Url = "http://localhost:" + Port + "/?t=" + Token;
                    Warning = "localhost only (missing URL ACL: [R] repair)";
                    error = "";
                }
                else
                {
                    error = err2;
                    return false;
                }
            }
            else
            {
                return false;
            }

            Running = true;
            loopThread = new Thread(AcceptLoop) { IsBackground = true, Name = "RoomfillWeb" };
            loopThread.Start();
            return true;
        }

        bool TryBind(string prefix, out string error)
        {
            error = "";
            HttpListener l = null;
            try
            {
                l = new HttpListener();
                l.Prefixes.Add(prefix);
                l.Start();
                listener = l;
                return true;
            }
            catch (HttpListenerException ex)
            {
                error = ex.ErrorCode == 5 ? "access denied (missing URL ACL)" : ex.Message;
                try { if (l != null) l.Close(); } catch { }
                return false;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                try { if (l != null) l.Close(); } catch { }
                return false;
            }
        }

        public WebInfo Info()
        {
            int count, lastSec;
            Router.ClientSummary(DateTime.Now, out count, out lastSec);
            return new WebInfo
            {
                Running = Running,
                LocalhostOnly = LocalhostOnly,
                Port = Port,
                Host = Host,
                Token = Token,
                Url = Url ?? "",
                Warning = Warning ?? "",
                ConnectedPhones = count,
                LastSeenSec = lastSec,
                PublicNetwork = PublicNetwork
            };
        }

        void AcceptLoop()
        {
            while (!stopping)
            {
                HttpListenerContext ctx;
                try { ctx = listener.GetContext(); }
                catch { break; }
                ThreadPool.QueueUserWorkItem(delegate { Serve(ctx); });
            }
        }

        void Serve(HttpListenerContext ctx)
        {
            try
            {
                var req = ctx.Request;
                string body = "";
                if (req.HasEntityBody)
                {
                    if (req.ContentLength64 > 4096)
                    {
                        Write(ctx.Response, new WebResponse { Status = 413, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"body too large\"}" });
                        return;
                    }
                    using (var sr = new StreamReader(req.InputStream, Encoding.UTF8))
                    {
                        char[] buf = new char[4097];
                        int total = 0, read;
                        while (total < buf.Length && (read = sr.Read(buf, total, buf.Length - total)) > 0) total += read;
                        if (total > 4096)
                        {
                            Write(ctx.Response, new WebResponse { Status = 413, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"body too large\"}" });
                            return;
                        }
                        body = new string(buf, 0, total);
                    }
                }
                string ip = req.RemoteEndPoint != null ? req.RemoteEndPoint.Address.ToString() : "";
                var res = Router.Handle(
                    req.HttpMethod,
                    req.Url.AbsolutePath,
                    req.Url.Query,
                    req.Headers["Cookie"],
                    req.Headers["X-Roomfill-Token"],
                    body,
                    ip,
                    DateTime.Now);
                Write(ctx.Response, res);
            }
            catch
            {
                try { ctx.Response.StatusCode = 500; ctx.Response.Close(); } catch { }
            }
        }

        static void Write(HttpListenerResponse resp, WebResponse r)
        {
            resp.StatusCode = r.Status;
            resp.ContentType = r.ContentType;
            resp.Headers["Cache-Control"] = "no-store";
            resp.Headers["X-Content-Type-Options"] = "nosniff";
            if (!string.IsNullOrEmpty(r.SetCookie))
                resp.Headers["Set-Cookie"] = r.SetCookie;
            byte[] bytes = Encoding.UTF8.GetBytes(r.Body ?? "");
            resp.ContentLength64 = bytes.Length;
            if (bytes.Length > 0) resp.OutputStream.Write(bytes, 0, bytes.Length);
            resp.OutputStream.Close();
        }

        public void Stop()
        {
            stopping = true;
            Running = false;
            try { if (listener != null) { listener.Stop(); listener.Close(); } } catch { }
            listener = null;
            if (loopThread != null)
            {
                try { loopThread.Join(500); } catch { }
                loopThread = null;
            }
        }

        public void Dispose() { Stop(); }
    }

    public static class WebPage
    {
        public static readonly string Html =
            "<!doctype html><html lang='en'><head><meta charset='utf-8'>" +
            "<meta name='viewport' content='width=device-width,initial-scale=1,viewport-fit=cover'>" +
            "<title>Roomfill</title><style>" +
            ":root{--bg:#0d1014;--card:#161b22;--line:#262d36;--fg:#d6dde6;--dim:#7d8794;--cyan:#4fd1e8;--green:#45d483;--yellow:#e5b94c;--red:#f06565;--mag:#c78bfa}" +
            "*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}" +
            "body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.4 -apple-system,Segoe UI,Roboto,sans-serif;padding-bottom:24px}" +
            "header{position:sticky;top:0;z-index:10;background:#0d1014ee;backdrop-filter:blur(8px);border-bottom:1px solid var(--line);padding:10px 14px 0}" +
            ".top{display:flex;align-items:center;justify-content:space-between;gap:8px;margin-bottom:8px}" +
            ".brand{font-weight:700;letter-spacing:.08em;color:var(--cyan);font-size:14px}" +
            ".pill{display:inline-flex;align-items:center;gap:6px;padding:3px 10px;border-radius:99px;font-size:12px;font-weight:700;background:var(--card);border:1px solid var(--line)}" +
            ".dot{width:8px;height:8px;border-radius:50%;background:var(--dim)}" +
            ".ok .dot{background:var(--green)}.info .dot{background:var(--cyan)}.warn .dot{background:var(--yellow)}.halt .dot,.stop .dot{background:var(--red)}" +
            "nav{display:flex;gap:4px;overflow-x:auto;scrollbar-width:none}nav::-webkit-scrollbar{display:none}" +
            "nav button{flex:0 0 auto;background:none;border:0;color:var(--dim);padding:10px 12px;font-family:inherit;font-size:13px;font-weight:600;border-bottom:2px solid transparent}" +
            "nav button.on{color:var(--fg);border-bottom-color:var(--cyan)}" +
            "main{padding:12px 14px;max-width:640px;margin:0 auto}" +
            ".card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:12px;margin-bottom:12px}" +
            ".h{font-size:11px;font-weight:700;letter-spacing:.09em;color:var(--cyan);margin:0 0 8px;display:flex;justify-content:space-between}" +
            ".head{font-size:14px;margin:0 0 6px;font-weight:600}.note{color:var(--yellow);font-size:13px;margin:4px 0 0}" +
            ".stages{display:grid;grid-template-columns:repeat(3,1fr);gap:6px;margin-top:8px}" +
            ".st{background:#0f1318;border:1px solid var(--line);border-radius:8px;padding:6px 8px}" +
            ".st b{display:block;font-size:10px;color:var(--dim);letter-spacing:.05em}.st span{font-size:12px;font-weight:600}" +
            ".c-green{color:var(--green)}.c-cyan{color:var(--cyan)}.c-yellow{color:var(--yellow)}.c-red{color:var(--red)}.c-darkgray{color:var(--dim)}" +
            ".row{display:flex;align-items:center;gap:8px;margin:6px 0;font-size:13px}" +
            ".lbl{width:46px;color:var(--dim);flex:0 0 auto;font-family:ui-monospace,Consolas,monospace}" +
            ".bar{flex:1;height:10px;background:#0f1318;border-radius:99px;overflow:hidden;position:relative}" +
            ".fill{height:100%;background:var(--green);border-radius:99px;transition:width .18s linear}" +
            ".fill.y{background:var(--yellow)}.fill.r{background:var(--red)}.fill.c{background:var(--cyan)}.fill.m{background:var(--mag)}" +
            ".val{width:56px;text-align:right;font-family:ui-monospace,Consolas,monospace;font-size:12px;color:var(--dim)}" +
            ".btns{display:grid;grid-template-columns:1fr 1fr;gap:10px}" +
            ".btn{min-height:52px;border-radius:12px;border:1px solid var(--line);background:#1b222c;color:var(--fg);font-family:inherit;font-size:15px;font-weight:600;padding:10px 12px;cursor:pointer}" +
            ".btn.wide{grid-column:1 / -1}.btn.on{background:#123426;border-color:var(--green);color:#b7f7d0}" +
            ".btn:active{transform:scale(.98)}.btn:disabled{opacity:.4}" +
            ".msg{margin-top:10px;font-size:13px;color:var(--cyan);min-height:18px}" +
            ".muted{color:var(--dim);font-size:13px}.hide{display:none}" +
            ".ev{font-size:12px;color:var(--dim);padding:3px 0;border-top:1px solid #20262e}.ev:first-child{border-top:0}.ev b{color:var(--fg);font-weight:500}" +
            ".banner{background:#122a38;border:1px solid var(--cyan);border-radius:10px;padding:8px 12px;margin-bottom:10px;display:flex;justify-content:space-between;align-items:center;font-size:13px;cursor:pointer}" +
            ".room{background:#0f1318;border:1px solid var(--line);border-radius:12px;padding:14px 10px;margin:8px 0 12px;display:flex;flex-direction:column;gap:16px}" +
            ".rrow{display:flex;justify-content:space-around;align-items:center;gap:6px}.rrow.mid{justify-content:space-between;padding:0 4px}" +
            ".spk{min-width:52px;padding:7px 8px;border-radius:8px;border:1px solid var(--line);background:#161b22;color:var(--dim);font-family:ui-monospace,Consolas,monospace;font-size:12px;font-weight:700;text-align:center}" +
            ".spk.cur{background:var(--green);border-color:var(--green);color:#09140e;box-shadow:0 0 0 4px #45d48333}" +
            ".spk.cur.play{animation:pulse .8s ease-in-out infinite alternate}" +
            ".spk.ok{background:#123426;border-color:var(--green);color:#9ef5c0}" +
            ".spk.wrong{background:#3a2f12;border-color:var(--yellow);color:#f9de8a}" +
            ".spk.silent{background:#3b1616;border-color:var(--red);color:#ffb0b0}" +
            ".seat{font-size:11px;color:var(--dim);border:1px dashed var(--line);border-radius:99px;padding:5px 14px;letter-spacing:.04em}" +
            "@keyframes pulse{from{transform:scale(1)}to{transform:scale(1.08)}}" +
            ".btn.okbtn{background:#123426;border-color:var(--green);color:#c7f9db}" +
            ".btn.warnbtn{background:#2d2612;border-color:var(--yellow);color:#fae29b}" +
            ".btn.badbtn{background:#2f1515;border-color:var(--red);color:#ffb5b5}" +
            ".btn.stopbtn{background:#1b222c;border-color:var(--red);color:var(--red)}" +
            ".pickgrid{display:grid;grid-template-columns:repeat(3,1fr);gap:8px;margin-top:8px}" +
            ".stepdots{display:flex;gap:4px;flex-wrap:wrap;margin:6px 0 8px}" +
            ".sdot{padding:2px 7px;border-radius:6px;font-size:11px;font-family:ui-monospace,Consolas,monospace;border:1px solid var(--line);color:var(--dim)}" +
            ".sdot.cur{border-color:var(--cyan);color:var(--cyan);font-weight:700}.sdot.ok{border-color:var(--green);color:var(--green)}.sdot.wrong{border-color:var(--yellow);color:var(--yellow)}.sdot.silent{border-color:var(--red);color:var(--red)}" +
            ".tbig{font-size:20px;font-weight:700;margin:4px 0 2px}.tsub{font-size:13px;color:var(--dim);margin-bottom:10px}" +
            ".fix{font-size:13px;color:var(--yellow);padding:4px 0;border-top:1px solid #20262e}.fix:first-child{border-top:0}" +
            ".pf{font-size:13px;padding:4px 0}.pf.err{color:var(--red)}.pf.ok{color:var(--green)}" +
            ".mono{font-family:ui-monospace,Consolas,monospace;font-size:12px;word-break:break-all}" +
            "</style></head><body>" +
            "<header><div class='top'><div class='brand'>ROOMFILL <span id='ver' class='muted'></span></div>" +
            "<div id='sev' class='pill'><span class='dot'></span><span id='sevTxt'>CONNECTING</span></div></div>" +
            "<nav id='tabs'>" +
            "<button data-t='status' class='on'>Status</button>" +
            "<button data-t='modes'>Modes</button>" +
            "<button data-t='test'>Speaker test</button>" +
            "<button data-t='ab'>A/B</button>" +
            "<button data-t='room'>Room check</button>" +
            "<button data-t='dlg'>Dialogue</button>" +
            "</nav></header><main>" +
            "<div id='conn' class='card hide'><div class='head c-red'>Disconnected from RoomfillDash</div><div class='muted'>Retrying automatically. Keep Roomfill open on the PC.</div></div>" +
            "<div id='tban' class='banner hide' onclick=\"openTab('test')\"><span><b>Speaker test running</b></span><span class='c-cyan'>Open &gt;</span></div>" +
            "<section id='t-status'>" +
            "<div class='card'><div class='h'><span>SIGNAL PATH</span><span id='ts'></span></div>" +
            "<div id='head' class='head'>Loading...</div><div id='notes'></div><div id='stages' class='stages'></div></div>" +
            "<div class='card'><div class='h'><span>LEVELS</span><span id='lvlSrc'></span></div><div id='levels'></div></div>" +
            "<div class='card'><div class='h'><span>SOURCES</span></div><div id='sources'></div></div>" +
            "<div class='card'><div class='h'><span>UPMIX &amp; AI</span><span id='aiTag'></span></div><div id='upmix'></div><div id='scenes'></div></div>" +
            "<div class='card'><div class='h'><span>EVENTS</span></div><div id='events'></div></div>" +
            "</section>" +
            "<section id='t-modes' class='hide'>" +
            "<div class='card'><div class='h'><span>UPMIX MODE</span><span id='curMode'></span></div>" +
            "<div class='btns'>" +
            "<button id='b-ai' class='btn' onclick=\"send('ai')\">Surround + AI</button>" +
            "<button id='b-dsp' class='btn' onclick=\"send('dsp')\">Surround (DSP)</button>" +
            "<button id='b-off' class='btn' onclick=\"send('off')\">Original stereo</button>" +
            "<button id='b-tog' class='btn' onclick=\"send('toggle')\">Toggle</button>" +
            "</div></div>" +
            "<div class='card'><div class='h'><span>OUTPUT</span><span id='curLay'></span></div>" +
            "<div class='btns'>" +
            "<button id='b-sur' class='btn' onclick=\"send('surround')\">Layout: surround</button>" +
            "<button id='b-ste' class='btn' onclick=\"send('stereo')\">Layout: stereo</button>" +
            "<button id='b-tv' class='btn wide' onclick=\"send('output_tv')\">Send Windows audio to TV</button>" +
            "</div><div id='msg' class='msg'></div></div>" +
            "</section>" +
            "<section id='t-test' class='hide'>" +
            "<div class='card'><div class='h'><span>SPEAKER TEST</span><span id='t-tag'></span></div>" +
            "<div id='t-body'><div class='muted'>Loading speaker test state...</div></div>" +
            "<div id='t-msg' class='msg'></div></div>" +
            "</section>" +
            "<section id='t-ab' class='hide'><div class='card'><div class='h'>BLIND A/B</div><p class='muted'>Not built yet (backlog R5). Level-matched blind listening test voting will live here.</p></div></section>" +
            "<section id='t-room' class='hide'><div class='card'><div class='h'>ROOM CHECK</div><p class='muted'>Not built yet (backlog R1). Phone mic capture for level/delay alignment will live here.</p></div></section>" +
            "<section id='t-dlg' class='hide'><div class='card'><div class='h'>DIALOGUE</div><p class='muted'>Not built yet (backlog R3). Live AI dialogue-mask spectrogram will live here.</p></div></section>" +
            "</main><script>" +
            "if(location.search.indexOf('t=')>=0&&history.replaceState)history.replaceState(null,'',location.pathname);" +
            "var $=function(id){return document.getElementById(id)};" +
            "var sevMap={ok:['LIVE','ok'],info:['LIVE','info'],warn:['CHECK','warn'],halt:['HALTED','halt'],stop:['STOPPED','stop'],idle:['READY','']};" +
            "var curTab='status',testState=null,picking=false,lastPickKey='';" +
            "function openTab(t){curTab=t;var tabs=document.querySelectorAll('#tabs button');for(var j=0;j<tabs.length;j++)tabs[j].className=tabs[j].getAttribute('data-t')===t?'on':'';var s=document.querySelectorAll('main>section');for(var k=0;k<s.length;k++)s[k].className=s[k].id==='t-'+t?'':'hide';if(t==='test')pollTest();updateBanner();}" +
            "var tabs=document.querySelectorAll('#tabs button');for(var i=0;i<tabs.length;i++){tabs[i].onclick=function(){openTab(this.getAttribute('data-t'));};}" +
            "function updateBanner(){var on=testState&&testState.active&&curTab!=='test';$('tban').className=on?'banner':'banner hide';}" +
            "function esc(s){return String(s==null?'':s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');}" +
            "function meter(lbl,db,cls){var p=Math.max(0,Math.min(100,(db+60)/60*100));var c=cls||(db>-6?'r':db>-18?'y':'');var t=db<=-90?'-inf':db.toFixed(1)+' dB';return \"<div class='row'><div class='lbl'>\"+esc(lbl)+\"</div><div class='bar'><div class='fill \"+c+\"' style='width:\"+p+\"%'></div></div><div class='val'>\"+t+\"</div></div>\";}" +
            "function frac(lbl,v,cls){var p=Math.max(0,Math.min(100,v*100));return \"<div class='row'><div class='lbl'>\"+esc(lbl)+\"</div><div class='bar'><div class='fill \"+cls+\"' style='width:\"+p+\"%'></div></div><div class='val'>\"+Math.round(p)+\"%</div></div>\";}" +
            "function render(d){" +
            "$('conn').className='card hide';$('ver').textContent=d.version||'';$('ts').textContent=d.ts||'';" +
            "var sv=sevMap[d.sev]||['READY',''];$('sev').className='pill '+sv[1];$('sevTxt').textContent=sv[0];" +
            "$('head').textContent=d.head||'';" +
            "var nh='';for(var i=0;i<(d.notes||[]).length;i++)nh+=\"<div class='note'>\"+esc(d.notes[i])+\"</div>\";$('notes').innerHTML=nh;" +
            "var sh='';for(var i=0;i<(d.stages||[]).length;i++){var x=d.stages[i];sh+=\"<div class='st'><b>\"+esc(x.label)+\"</b><span class='c-\"+esc(x.color)+\"'>\"+esc(x.text)+\"</span></div>\";}$('stages').innerHTML=sh;" +
            "var lv=d.levels||{};$('lvlSrc').textContent=lv.source||'';" +
            "var lh='';for(var i=0;i<(lv['in']||[]).length;i++)lh+=meter('in '+lv['in'][i].label,lv['in'][i].rmsDb,'c');" +
            "for(var i=0;i<(lv.out||[]).length;i++)lh+=meter(lv.out[i].label,lv.out[i].rmsDb,'');" +
            "$('levels').innerHTML=lh||\"<div class='muted'>No signal</div>\";" +
            "var sr=d.sources||[],so='';for(var i=0;i<sr.length;i++){var z=sr[i];so+=z.active?meter(z.process.slice(0,6),z.peakDb,''):\"<div class='row'><span class='muted'>\"+esc(z.process)+\" (paused)</span></div>\";}" +
            "$('sources').innerHTML=so||\"<div class='muted'>No app has audio open</div>\";" +
            "var u=d.upmix||{},ai=d.ai||{};" +
            "$('aiTag').textContent=ai.fresh?(ai.state===1?'AI ACTIVE':ai.state===2?'YIELDING':'AI idle'):'';" +
            "var uh='';if(u.live){uh+=frac('ctr',u.centreShare,'c')+frac('rear',u.rearShare,'c')+frac('dlg',ai.dialogue||0,'');}else{uh=\"<div class='muted'>Waiting for sound</div>\";}$('upmix').innerHTML=uh;" +
            "var sc='',sn=['speech','music','crowd','nature'];if(ai.sceneLoaded){for(var i=0;i<4;i++)sc+=frac(sn[i],(ai.scores||[])[i]||0,ai.scene===sn[i]?'m':'c');}$('scenes').innerHTML=sc;" +
            "var ev=d.events||[],eh='';for(var i=0;i<ev.length;i++)eh+=\"<div class='ev'>\"+esc(ev[i].time)+\"  <b>\"+esc(ev[i].text)+\"</b></div>\";$('events').innerHTML=eh||\"<div class='muted'>No events yet</div>\";" +
            "$('curMode').textContent=d.mode;$('curLay').textContent='layout '+d.layout;" +
            "$('b-ai').className='btn'+(d.mode==='ai'?' on':'');$('b-ai').disabled=!d.aiInstalled;" +
            "$('b-dsp').className='btn'+(d.mode==='dsp'?' on':'');$('b-off').className='btn'+(d.mode==='off'?' on':'');" +
            "$('b-sur').className='btn'+(d.layout!=='stereo'?' on':'');$('b-ste').className='btn'+(d.layout==='stereo'?' on':'');" +
            "$('b-tv').disabled=!(d.target&&d.target.active);" +
            "if(d.testActive&&curTab!=='test'){$('tban').className='banner';}else if(!d.testActive){$('tban').className='banner hide';}" +
            "}" +
            "function spkNode(name,st){var res='',i;for(i=0;i<(st.results||[]).length;i++)if(st.results[i].expected===name)res=st.results[i].result;var cls='spk';if(st.active&&st.current===name)cls+=' cur'+(st.playing?' play':'');else if(res)cls+=' '+res;return \"<div class='\"+cls+\"'>\"+esc(name)+\"</div>\";}" +
            "function roomHtml(st){var is71=st.layoutCh===8;var h=\"<div class='room'>\";" +
            "h+=\"<div class='rrow'>\"+spkNode('FL',st)+spkNode('C',st)+spkNode('FR',st)+\"</div>\";" +
            "h+=\"<div class='rrow'>\"+spkNode('LFE',st)+\"</div>\";" +
            "if(is71){h+=\"<div class='rrow mid'>\"+spkNode('SL',st)+\"<div class='seat'>YOU</div>\"+spkNode('SR',st)+\"</div>\";h+=\"<div class='rrow'>\"+spkNode('BL',st)+spkNode('BR',st)+\"</div>\";}" +
            "else{h+=\"<div class='rrow'><div class='seat'>YOU</div></div>\";h+=\"<div class='rrow'>\"+spkNode('SL',st)+spkNode('SR',st)+\"</div>\";}" +
            "h+=\"</div>\";return h;}" +
            "function renderTest(st){testState=st;updateBanner();$('t-tag').textContent=(st.phase||'idle').toUpperCase();var key=st.phase+':'+st.index;if(key!==lastPickKey){picking=false;lastPickKey=key;}" +
            "var b=$('t-body'),h='';" +
            "if(st.phase==='idle'||st.phase==='error'){" +
            "if(st.error)h+=\"<div class='pf err'>\"+esc(st.error)+\"</div>\";" +
            "h+=\"<p class='muted'>Plays -30 dBFS pink noise (LFE: 30-120 Hz) one speaker at a time in Roomfill mode off, then restores your previous mode.</p>\";" +
            "if(st.preflightOk){h+=\"<div class='pf ok'>Ready: TV is default output, 5.1/7.1 layout, no active app audio.</div>\";}" +
            "else{for(var i=0;i<(st.preflightIssues||[]).length;i++)h+=\"<div class='pf err'>- \"+esc(st.preflightIssues[i])+\"</div>\";}" +
            "h+=\"<div class='btns' style='margin-top:10px'><button class='btn wide okbtn' onclick='testStart()'\"+(st.preflightOk?'':' disabled')+\">Start speaker test</button></div>\";" +
            "b.innerHTML=h;return;}" +
            "if(st.phase==='starting'){" +
            "h+=\"<div class='tbig'>Preparing...</div><div class='tsub'>Switching Roomfill to off before playing tones.</div>\";" +
            "h+=\"<div class='btns'><button class='btn wide stopbtn' onclick='testStop()'>Stop</button></div>\";" +
            "b.innerHTML=h;return;}" +
            "if(st.phase==='playing'||st.phase==='waiting'){" +
            "h+=\"<div class='stepdots'>\";for(var i=0;i<(st.channels||[]).length;i++){var ch=st.channels[i],cls='sdot';if(i===st.index)cls+=' cur';else if(i<(st.results||[]).length)cls+=' '+st.results[i].result;h+=\"<span class='\"+cls+\"'>\"+esc(ch.name)+\"</span>\";}h+=\"</div>\";" +
            "h+=roomHtml(st);" +
            "h+=\"<div class='tbig'>\"+esc(st.currentLabel||st.current)+\" (\"+esc(st.current)+\")</div>\";" +
            "h+=\"<div class='tsub'>Step \"+(st.index+1)+\" of \"+st.total+\" - \"+(st.playing?'Playing -30 dBFS pink noise...':'Did you hear it from the right place?')+\"</div>\";" +
            "if(picking){h+=\"<div class='muted'>Where did you actually hear \"+esc(st.current)+\"?</div><div class='pickgrid'>\";" +
            "for(var i=0;i<(st.channels||[]).length;i++){var cn=st.channels[i].name;if(cn===st.current)continue;h+=\"<button class='btn' onclick=\\\"testAnswer('wrong','\"+cn+\"')\\\">\"+esc(cn)+\"</button>\";}" +
            "h+=\"</div><div class='btns' style='margin-top:8px'><button class='btn wide' onclick='picking=false;renderTest(testState)'>Cancel</button></div>\";}" +
            "else{h+=\"<div class='btns'>\"+" +
            "\"<button class='btn wide okbtn' onclick=\\\"testAnswer('ok','')\\\">Heard it there</button>\"+" +
            "\"<button class='btn warnbtn' onclick='picking=true;renderTest(testState)'>Wrong place</button>\"+" +
            "\"<button class='btn badbtn' onclick=\\\"testAnswer('silent','')\\\">Silent</button>\"+" +
            "\"<button class='btn' onclick='testRepeat()'>Repeat</button>\"+" +
            "\"<button class='btn stopbtn' onclick='testStop()'>Stop</button></div>\";}" +
            "b.innerHTML=h;return;}" +
            "h+=roomHtml(st);" +
            "h+=\"<div class='tbig'>\"+esc(st.phase==='aborted'?'Test aborted':(st.summary||'Test complete'))+\"</div>\";" +
            "if(st.prevMode&&st.prevMode!=='off')h+=\"<div class='tsub'>\"+(st.modeRestored?('Restored mode: '+esc(st.prevMode)):('Restoring mode: '+esc(st.prevMode)+'...'))+\"</div>\";" +
            "if((st.results||[]).length){h+=\"<div style='margin:8px 0'>\";for(var i=0;i<st.results.length;i++){var r=st.results[i],t=r.expected+': '+r.result+(r.result==='wrong'?' -> heard at '+r.heardAt:'');h+=\"<div class='ev'><b>\"+esc(t)+\"</b> <span class='muted'>(\"+esc(r.by)+\")</span></div>\";}h+=\"</div>\";}" +
            "if((st.fixes||[]).length){h+=\"<div class='card' style='margin:10px 0;background:#0f1318'><div class='h'><span>SUGGESTIONS</span></div>\";for(var i=0;i<st.fixes.length;i++)h+=\"<div class='fix'>\"+esc(st.fixes[i])+\"</div>\";h+=\"</div>\";}" +
            "if(st.reportPath)h+=\"<div class='mono muted' style='margin-bottom:10px'>Saved: \"+esc(st.reportPath)+\"</div>\";" +
            "h+=\"<div class='btns'><button class='btn wide okbtn' onclick='testStart()'\"+(st.preflightOk?'':' disabled')+\">Run again</button></div>\";" +
            "b.innerHTML=h;}" +
            "function testPost(url,payload){$('t-msg').textContent='';fetch(url,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(payload||{})}).then(function(r){return r.json().then(function(j){if(j&&j.phase)renderTest(j);else if(j&&j.state)renderTest(j.state);if(!j.ok)$('t-msg').textContent='Error: '+(j.error||r.status);});}).catch(function(){$('t-msg').textContent='Request failed';});}" +
            "function testStart(){testPost('/api/test/start',{});}" +
            "function testRepeat(){testPost('/api/test/repeat',{});}" +
            "function testStop(){testPost('/api/test/stop',{});}" +
            "function testAnswer(ans,heard){if(!testState)return;testPost('/api/test/answer',{answer:ans,heardAt:heard,step:testState.index});}" +
            "var tBusy=false;function pollTest(){if(tBusy||document.hidden)return;tBusy=true;fetch('/api/test/state',{cache:'no-store'}).then(function(r){if(!r.ok)throw new Error(r.status);return r.json();}).then(renderTest).catch(function(){}).then(function(){tBusy=false;});}" +
            "function send(cmd){$('msg').textContent='Sending '+cmd+'...';fetch('/api/cmd',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({cmd:cmd})}).then(function(r){return r.json().then(function(j){$('msg').textContent=j.ok?('Sent: '+cmd):('Error: '+(j.error||r.status));poll();});}).catch(function(e){$('msg').textContent='Request failed';});}" +
            "var busy=false;function poll(){if(busy||document.hidden)return;busy=true;fetch('/api/state',{cache:'no-store'}).then(function(r){if(!r.ok)throw new Error(r.status);return r.json();}).then(render).catch(function(){$('conn').className='card';}).then(function(){busy=false;});}" +
            "poll();setInterval(poll,500);setInterval(function(){if(curTab==='test'||(testState&&testState.active))pollTest();},250);" +
            "document.addEventListener('visibilitychange',function(){if(!document.hidden){poll();if(curTab==='test')pollTest();}});" +
            "</script></body></html>";
    }

    public static class WebSelfTest
    {
        public static int Run()
        {
            int fail = 0;
            var r = new WebRouter("0123456789abcdef0123456789abcdef");
            r.UpdateState("{\"ok\":true,\"mode\":\"ai\"}", "ai", true, true);
            DateTime t0 = new DateTime(2026, 12, 21, 12, 0, 0);

            // 1. No token -> 403
            var res = r.Handle("GET", "/", "", null, null, "", "10.0.0.20", t0);
            Check("web: no token on / -> 403", res.Status == 403, ref fail);
            res = r.Handle("GET", "/api/state", "", null, null, "", "10.0.0.20", t0);
            Check("web: no token on /api/state -> 403", res.Status == 403, ref fail);
            res = r.Handle("POST", "/api/cmd", "", null, null, "{\"cmd\":\"off\"}", "10.0.0.20", t0);
            Check("web: no token on /api/cmd -> 403", res.Status == 403, ref fail);

            // 2. Wrong token -> 403
            res = r.Handle("GET", "/", "?t=badtoken", null, null, "", "10.0.0.20", t0);
            Check("web: wrong token -> 403", res.Status == 403, ref fail);

            // 3. Query token on / -> 200 + Set-Cookie + HTML
            res = r.Handle("GET", "/", "?t=" + r.Token, null, null, "", "10.0.0.20", t0);
            Check("web: query token on / -> 200 + cookie", res.Status == 200 && res.SetCookie != null && res.SetCookie.Contains("rf_token=" + r.Token) && res.Body.Contains("<title>Roomfill</title>"), ref fail);

            // 4. Cookie auth on /api/state -> 200 JSON
            res = r.Handle("GET", "/api/state", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(1));
            Check("web: cookie token on /api/state -> 200", res.Status == 200 && res.Body.Contains("\"ok\":true"), ref fail);

            // 5. Whitelisted command -> 200 + queued
            res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, "{\"cmd\":\"dsp\"}", "10.0.0.20", t0.AddSeconds(2));
            var q = r.DequeueCommand();
            Check("web: valid cmd dsp queued", res.Status == 200 && q != null && q.Item1 == "dsp", ref fail);

            // 6. Disallowed command -> 400
            res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, "{\"cmd\":\"uninstall\"}", "10.0.0.20", t0.AddSeconds(2.1));
            Check("web: unknown cmd -> 400", res.Status == 400 && r.DequeueCommand() == null, ref fail);

            // 7. Arbitrary injection attempt -> 400
            res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, "{\"cmd\":\"off; calc.exe\"}", "10.0.0.20", t0.AddSeconds(2.2));
            Check("web: injection cmd -> 400", res.Status == 400 && r.DequeueCommand() == null, ref fail);

            // 8. Oversized body -> 413
            res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, new string('x', 5000), "10.0.0.20", t0.AddSeconds(2.3));
            Check("web: oversized body -> 413", res.Status == 413, ref fail);

            // 9. Placeholder routes -> 501 (behind auth); unattached /api/test/* -> 503 / 403
            res = r.Handle("POST", "/api/ab/start", "", "rf_token=" + r.Token, null, "{}", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: placeholder /api/ab/start -> 501", res.Status == 501, ref fail);
            res = r.Handle("POST", "/api/test/start", "", null, null, "{}", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: /api/test/start without token -> 403", res.Status == 403, ref fail);
            res = r.Handle("GET", "/api/test/state", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: unattached /api/test/state -> 503", res.Status == 503, ref fail);

            // 9b. Attached speaker test endpoints
            var tv = new Endpoint { Id = "tv", Name = "INSIGNIA-TV", Desc = "INSIGNIA-TV", FormFactor = 9, Active = true };
            var au = new Snap { Default = tv, Target = tv, TargetCount = 1 };
            var spkCtx = new Ctx { Au = au, K = new KeeperInfo { Format = "5.1 (0x60F) 48000 Hz", Present = true, Hooked = true, HookKnown = true }, Mode = "off" };
            var spkCtrl = new SpeakerTestController(delegate { return spkCtx; }, delegate(string m) { return true; }, null, new NullSpeakerPlayer(), "");
            r.AttachSpeakerTest(spkCtrl);
            res = r.Handle("GET", "/api/test/state", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(2.5));
            Check("web: /api/test/state returns idle json", res.Status == 200 && res.Body.Contains("\"phase\":\"idle\"") && res.Body.Contains("\"preflightOk\":true"), ref fail);
            res = r.Handle("POST", "/api/test/start", "", "rf_token=" + r.Token, null, "{}", "10.0.0.20", t0.AddSeconds(3.0));
            Check("web: /api/test/start starts test", res.Status == 200 && res.Body.Contains("\"active\":true"), ref fail);
            Thread.Sleep(50);
            res = r.Handle("POST", "/api/test/answer", "", "rf_token=" + r.Token, null, "{\"answer\":\"ok\",\"step\":0}", "10.0.0.20", t0.AddSeconds(3.2));
            Check("web: /api/test/answer advances to C", res.Status == 200 && res.Body.Contains("\"current\":\"C\""), ref fail);
            res = r.Handle("POST", "/api/test/stop", "", "rf_token=" + r.Token, null, "{}", "10.0.0.20", t0.AddSeconds(3.3));
            Check("web: /api/test/stop aborts immediately", res.Status == 200 && res.Body.Contains("\"phase\":\"aborted\""), ref fail);
            r.AttachSpeakerTest(null);

            // 10. Rate limit (>5 cmds in 1 s) -> 429
            int limited = 0;
            for (int i = 0; i < 8; i++)
            {
                res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, "{\"cmd\":\"toggle\"}", "10.0.0.20", t0.AddSeconds(10).AddMilliseconds(i * 50));
                if (res.Status == 429) limited++;
            }
            Check("web: rate limit triggers 429", limited >= 2, ref fail);

            // 11. Client summary counts active phone
            int count, lastSec;
            r.ClientSummary(t0.AddSeconds(12), out count, out lastSec);
            Check("web: client summary tracks phone", count == 1 && lastSec == 2, ref fail);

            // 12. JSON escape & state serialization
            string esc = Json.Esc("a\"b\\c\nd");
            Check("web: json escape", esc == "\"a\\\"b\\\\c\\nd\"", ref fail);
            var c = new Ctx { K = new KeeperInfo { Format = "5.1 (0x60F) 48000 Hz", Present = true, Hooked = true, HookKnown = true }, Mode = "ai", Layout = "auto", Version = "0.3.0", AiInstalled = true };
            var d = Dashboard.Diagnose(c);
            string j = Json.BuildState(c, d, new List<Tuple<string, string, Col>>(), new WebInfo { Running = true, ConnectedPhones = 1 });
            Check("web: state json well-formed fields", j.Contains("\"ok\":true") && j.Contains("\"mode\":\"ai\"") && j.Contains("\"stages\":[") && j.Contains("\"connectedPhones\":1"), ref fail);

            // 13. WebPage is pure ASCII
            bool ascii = true;
            foreach (char ch in WebPage.Html) if (ch > 127) { ascii = false; break; }
            Check("web: embedded HTML is pure ASCII", ascii && WebPage.Html.Length > 2000, ref fail);

            return fail;
        }

        static void Check(string name, bool ok, ref int fail)
        {
            Console.WriteLine((ok ? "PASS  " : "FAIL  ") + name);
            if (!ok) fail++;
        }

        class NullSpeakerPlayer : ISpeakerPlayer
        {
            public bool PlayPcm16(byte[] pcm, int channels, int sampleRate, uint channelMask, Func<bool> shouldStop, out bool cancelled, out string error)
            {
                cancelled = false;
                error = "";
                return true;
            }
            public void Stop() { }
        }
    }
}
'@
$SpeakerTestCs = @'
// SpeakerTest.cs: per-channel speaker test sequencer, pink noise generator, waveOut player,
// preflight safety checks, and report analyzer (backlog R4).
// Pure C# 5 / .NET Framework 4; pure ASCII; no external dependencies.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace RoomfillDash
{
    public class SpeakerChannel
    {
        public string Name;
        public string Label;
        public int Slot;

        public SpeakerChannel(string name, string label, int slot)
        {
            Name = name;
            Label = label;
            Slot = slot;
        }
    }

    public class SpeakerAnswer
    {
        public string Expected = "";
        public string Result = "";   // ok | wrong | silent
        public string HeardAt = "";  // channel name when wrong
        public string By = "";       // tui | phone
        public string At = "";
    }

    public class SpeakerPreflight
    {
        public bool Ok;
        public int LayoutCh;
        public string FormatText = "";
        public string CurrentMode = "off";
        public bool TvActive;
        public bool TvIsDefault;
        public string ActiveApps = "";
        public List<string> Issues = new List<string>();
    }

    public class SpeakerAnalysis
    {
        public int OkCount;
        public int WrongCount;
        public int SilentCount;
        public int Total;
        public string Summary = "";
        public List<string> Fixes = new List<string>();
    }

    public class SpeakerTestSnapshot
    {
        public string Phase = "idle"; // idle | starting | playing | waiting | done | aborted | error
        public int LayoutCh = 6;
        public string MaskHex = "0x60F";
        public int Index;
        public int Total;
        public string Current = "";
        public string CurrentLabel = "";
        public string PrevMode = "off";
        public bool Playing;
        public bool Active { get { return Phase == "starting" || Phase == "playing" || Phase == "waiting"; } }
        public int Seq;
        public string LastBy = "";
        public string Error = "";
        public string Summary = "";
        public string ReportPath = "";
        public bool ModeRestored;
        public bool PreflightOk;
        public List<string> PreflightIssues = new List<string>();
        public List<SpeakerChannel> Channels = new List<SpeakerChannel>();
        public List<SpeakerAnswer> Results = new List<SpeakerAnswer>();
        public List<string> Fixes = new List<string>();
    }

    public interface ISpeakerPlayer
    {
        /// <summary>Plays a 6/8-ch interleaved 16-bit PCM buffer. Returns false with error on failure or cancellation.</summary>
        bool PlayPcm16(byte[] pcm, int channels, int sampleRate, uint channelMask, Func<bool> shouldStop, out bool cancelled, out string error);
        void Stop();
    }

    public static class TestSignal
    {
        public const int SampleRate = 48000;
        public const double ToneSeconds = 2.0;
        public const double GapSeconds = 0.5;
        public const double TargetRmsDb = -30.0;
        public static readonly double TargetRms = Math.Pow(10.0, TargetRmsDb / 20.0);

        public static uint MaskFor(int channels) { return channels == 8 ? 0x63Fu : 0x60Fu; }

        public static SpeakerChannel[] OrderFor(int channels)
        {
            if (channels == 8)
            {
                // WAVE_FORMAT_EXTENSIBLE 0x63F order: FL(0), FR(1), C(2), LFE(3), BL(4), BR(5), SL(6), SR(7)
                return new[]
                {
                    new SpeakerChannel("FL", "Front Left", 0),
                    new SpeakerChannel("C", "Center", 2),
                    new SpeakerChannel("FR", "Front Right", 1),
                    new SpeakerChannel("SR", "Side Right", 7),
                    new SpeakerChannel("BR", "Back Right", 5),
                    new SpeakerChannel("BL", "Back Left", 4),
                    new SpeakerChannel("SL", "Side Left", 6),
                    new SpeakerChannel("LFE", "Subwoofer (LFE)", 3)
                };
            }
            // WAVE_FORMAT_EXTENSIBLE 0x60F order: FL(0), FR(1), C(2), LFE(3), SL(4), SR(5)
            return new[]
            {
                new SpeakerChannel("FL", "Front Left", 0),
                new SpeakerChannel("C", "Center", 2),
                new SpeakerChannel("FR", "Front Right", 1),
                new SpeakerChannel("SR", "Surround Right", 5),
                new SpeakerChannel("SL", "Surround Left", 4),
                new SpeakerChannel("LFE", "Subwoofer (LFE)", 3)
            };
        }

        public static int DetectLayoutCh(Ctx c)
        {
            if (c == null) return 0;
            string fmt = c.K != null ? (c.K.Format ?? "") : "";
            if (Regex.IsMatch(fmt, @"(7\.1|8ch|0x63F)", RegexOptions.IgnoreCase)) return 8;
            if (Regex.IsMatch(fmt, @"(5\.1|6ch|0x60F|0x3F)", RegexOptions.IgnoreCase)) return 6;
            if (Regex.IsMatch(fmt, @"(2ch|stereo|0x3\b)", RegexOptions.IgnoreCase)) return 2;
            if (c.Shm != null && c.Shm.PluginFresh && (c.Shm.Channels == 6 || c.Shm.Channels == 8)) return c.Shm.Channels;
            return 0;
        }

        public static SpeakerPreflight EvaluatePreflight(Ctx c)
        {
            var pf = new SpeakerPreflight();
            if (c == null)
            {
                pf.Issues.Add("dashboard state unavailable");
                return pf;
            }
            pf.CurrentMode = c.Mode ?? "off";
            pf.FormatText = c.K != null ? (c.K.Format ?? "") : "";
            pf.LayoutCh = DetectLayoutCh(c);
            var au = c.Au;
            Endpoint tgt = au != null ? au.Target : null;
            Endpoint def = au != null ? au.Default : null;
            pf.TvActive = tgt != null && tgt.Active;
            pf.TvIsDefault = pf.TvActive && def != null && def.Id == tgt.Id;

            if (!pf.TvActive)
                pf.Issues.Add("TV / soundbar is off or unplugged");
            else if (!pf.TvIsDefault)
                pf.Issues.Add("TV is not the default Windows output (currently \"" + (def != null ? def.Name : "none") + "\")");

            if (pf.LayoutCh != 6 && pf.LayoutCh != 8)
            {
                if (pf.LayoutCh == 2)
                    pf.Issues.Add("layout is stereo (" + pf.FormatText + "): switch to 5.1/7.1 first");
                else
                    pf.Issues.Add("could not confirm 5.1/7.1 layout (" + (pf.FormatText.Length > 0 ? pf.FormatText : "unknown") + ")");
            }

            if (au != null)
            {
                var playing = au.Sessions
                    .Where(s => s.Active && s.Process != "system sounds")
                    .Select(s => s.Process)
                    .Distinct()
                    .ToList();
                if (playing.Count > 0)
                {
                    pf.ActiveApps = string.Join(", ", playing.ToArray());
                    pf.Issues.Add("another app is playing audio (" + pf.ActiveApps + "): pause it first");
                }
            }

            pf.Ok = pf.Issues.Count == 0;
            return pf;
        }

        // Biquad coefficients (RBJ cookbook, Q = 1/sqrt(2) Butterworth)
        struct Biquad
        {
            double b0, b1, b2, a1, a2, z1, z2;
            public static Biquad HighPass(double fc, double sr)
            {
                double w = 2.0 * Math.PI * fc / sr;
                double cs = Math.Cos(w);
                double sn = Math.Sin(w);
                double alpha = sn / Math.Sqrt(2.0);
                double a0 = 1.0 + alpha;
                return new Biquad
                {
                    b0 = ((1.0 + cs) * 0.5) / a0,
                    b1 = (-(1.0 + cs)) / a0,
                    b2 = ((1.0 + cs) * 0.5) / a0,
                    a1 = (-2.0 * cs) / a0,
                    a2 = (1.0 - alpha) / a0
                };
            }
            public static Biquad LowPass(double fc, double sr)
            {
                double w = 2.0 * Math.PI * fc / sr;
                double cs = Math.Cos(w);
                double sn = Math.Sin(w);
                double alpha = sn / Math.Sqrt(2.0);
                double a0 = 1.0 + alpha;
                return new Biquad
                {
                    b0 = ((1.0 - cs) * 0.5) / a0,
                    b1 = (1.0 - cs) / a0,
                    b2 = ((1.0 - cs) * 0.5) / a0,
                    a1 = (-2.0 * cs) / a0,
                    a2 = (1.0 - alpha) / a0
                };
            }
            public double Process(double x)
            {
                double y = b0 * x + z1;
                z1 = b1 * x - a1 * y + z2;
                z2 = b2 * x - a2 * y;
                return y;
            }
        }

        public static double[] GenerateMono(bool isLfe, int frames, int seed)
        {
            var rng = new Random(seed);
            var sig = new double[frames];
            // Paul Kellet's refined pink noise filter (accurate within +/-0.05 dB above ~10 Hz)
            double b0 = 0, b1 = 0, b2 = 0, b3 = 0, b4 = 0, b5 = 0, b6 = 0;
            var hp = Biquad.HighPass(30.0, SampleRate);
            var lp1 = Biquad.LowPass(120.0, SampleRate);
            var lp2 = Biquad.LowPass(120.0, SampleRate);
            // Warm up filters so transient settles before frame 0
            int warmup = isLfe ? 4800 : 1200;
            for (int i = -warmup; i < frames; i++)
            {
                // Box-Muller-free uniform sum approximation (~Gaussian, fast, deterministic)
                double white = (rng.NextDouble() + rng.NextDouble() + rng.NextDouble() - 1.5) * 1.1547;
                b0 = 0.99886 * b0 + white * 0.0555179;
                b1 = 0.99332 * b1 + white * 0.0750759;
                b2 = 0.96900 * b2 + white * 0.1538520;
                b3 = 0.86650 * b3 + white * 0.3104856;
                b4 = 0.55000 * b4 + white * 0.5329522;
                b5 = -0.7616 * b5 - white * 0.0168980;
                double pink = b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362;
                b6 = white * 0.115926;
                double y = hp.Process(pink);
                if (isLfe) y = lp2.Process(lp1.Process(y));
                if (i >= 0) sig[i] = y;
            }

            // Normalize exact RMS to -30 dBFS
            double sumSq = 0;
            for (int i = 0; i < frames; i++) sumSq += sig[i] * sig[i];
            double rms = Math.Sqrt(sumSq / Math.Max(1, frames));
            double gain = rms > 1e-12 ? TargetRms / rms : 0.0;

            int fade = Math.Min(frames / 4, (int)(0.02 * SampleRate));
            for (int i = 0; i < frames; i++)
            {
                double env = 1.0;
                if (i < fade) env = 0.5 * (1.0 - Math.Cos(Math.PI * i / fade));
                else if (i >= frames - fade) env = 0.5 * (1.0 - Math.Cos(Math.PI * (frames - 1 - i) / fade));
                double v = sig[i] * gain * env;
                if (v > 0.95) v = 0.95;
                else if (v < -0.95) v = -0.95;
                sig[i] = v;
            }
            return sig;
        }

        public static byte[] BuildChannelPcm16(int channels, int targetSlot, bool isLfe, int seed)
        {
            int toneFrames = (int)Math.Round(ToneSeconds * SampleRate);
            int gapFrames = (int)Math.Round(GapSeconds * SampleRate);
            int totalFrames = toneFrames + gapFrames;
            double[] mono = GenerateMono(isLfe, toneFrames, seed);
            byte[] pcm = new byte[totalFrames * channels * 2];
            for (int i = 0; i < toneFrames; i++)
            {
                short sample = (short)Math.Round(mono[i] * 32767.0);
                int off = (i * channels + targetSlot) * 2;
                pcm[off] = (byte)(sample & 0xFF);
                pcm[off + 1] = (byte)((sample >> 8) & 0xFF);
            }
            return pcm;
        }

        public static double ChannelRmsDb(byte[] pcm, int channels, int slot, int startFrame, int frameCount)
        {
            double sumSq = 0;
            for (int i = 0; i < frameCount; i++)
            {
                int off = ((startFrame + i) * channels + slot) * 2;
                short s = (short)(pcm[off] | (pcm[off + 1] << 8));
                double v = s / 32767.0;
                sumSq += v * v;
            }
            double rms = Math.Sqrt(sumSq / Math.Max(1, frameCount));
            return rms <= 1e-9 ? -180.0 : 20.0 * Math.Log10(rms);
        }

        public static SpeakerAnalysis Analyze(List<SpeakerChannel> channels, List<SpeakerAnswer> results)
        {
            var a = new SpeakerAnalysis();
            a.Total = channels != null ? channels.Count : 0;
            if (results == null) results = new List<SpeakerAnswer>();

            var wrongNotes = new List<string>();
            var silentList = new List<string>();
            var wrongMap = new Dictionary<string, string>();

            foreach (var r in results)
            {
                if (r.Result == "ok") a.OkCount++;
                else if (r.Result == "wrong")
                {
                    a.WrongCount++;
                    wrongNotes.Add(r.Expected + " heard at " + r.HeardAt);
                    wrongMap[r.Expected] = r.HeardAt;
                }
                else if (r.Result == "silent")
                {
                    a.SilentCount++;
                    silentList.Add(r.Expected);
                }
            }

            if (results.Count == 0)
            {
                a.Summary = "speaker test: no answers recorded";
                return a;
            }

            var parts = new List<string>();
            parts.Add(a.OkCount + "/" + a.Total + " ok");
            parts.AddRange(wrongNotes);
            if (silentList.Count > 0) parts.Add("silent: " + string.Join(", ", silentList.ToArray()));
            a.Summary = "speaker test: " + string.Join(", ", parts.ToArray());

            // Detect direct swaps
            var reportedSwaps = new HashSet<string>();
            foreach (var kv in wrongMap)
            {
                string back;
                if (wrongMap.TryGetValue(kv.Value, out back) && back == kv.Key)
                {
                    string pair = string.CompareOrdinal(kv.Key, kv.Value) < 0 ? kv.Key + "/" + kv.Value : kv.Value + "/" + kv.Key;
                    if (reportedSwaps.Add(pair))
                        a.Fixes.Add("swap detected (" + pair + "): check the soundbar's rear pairing / L-R placement and Windows speaker layout (0x60F vs 0x3F).");
                }
            }

            bool rearWrong = wrongMap.Keys.Any(k => k == "SL" || k == "SR" || k == "BL" || k == "BR");
            if (rearWrong && reportedSwaps.Count == 0)
                a.Fixes.Add("rear misrouted: check the bar's Surround setting (On vs Dual), rear pairing, and Windows channel mask (0x60F / 0x63F).");

            bool frontWrong = wrongMap.Keys.Any(k => k == "FL" || k == "FR" || k == "C" || k == "LFE");
            if (frontWrong && reportedSwaps.Count == 0)
                a.Fixes.Add("front/center/sub misrouted: check Windows speaker layout, HDMI/eARC negotiation, and ensure Roomfill was off.");

            if (silentList.Any(s => s == "SL" || s == "SR" || s == "BL" || s == "BR"))
                a.Fixes.Add("silent rear(s): rears may be asleep, unplugged, or not paired. Note: Windows' built-in Speaker test isn't trustworthy here.");

            if (silentList.Contains("LFE"))
                a.Fixes.Add("silent LFE (30-120 Hz): check subwoofer pairing, power, and volume/crossover.");

            if (silentList.Any(s => s == "FL" || s == "FR" || s == "C"))
                a.Fixes.Add("silent front/center: check soundbar power, active input, mute state, and volume.");

            if (a.OkCount == a.Total && a.WrongCount == 0 && a.SilentCount == 0)
                a.Fixes.Add("all channels verified in the right location.");

            return a;
        }
    }

    public sealed class WaveOutPlayer : ISpeakerPlayer
    {
        const uint WAVE_MAPPER = 0xFFFFFFFFu;
        const int CALLBACK_NULL = 0;
        const int WAVE_FORMAT_EXTENSIBLE = 0xFFFE;
        const int WHDR_DONE = 1;
        const int ChunkFrames = 2400; // 50 ms at 48 kHz
        const int NumBuffers = 3;

        static readonly Guid SubtypePcm = new Guid("00000001-0000-0010-8000-00aa00389b71");

        [StructLayout(LayoutKind.Sequential, Pack = 1)]
        public struct WAVEFORMATEXTENSIBLE
        {
            public ushort wFormatTag;
            public ushort nChannels;
            public uint nSamplesPerSec;
            public uint nAvgBytesPerSec;
            public ushort nBlockAlign;
            public ushort wBitsPerSample;
            public ushort cbSize;
            public ushort wValidBitsPerSample;
            public uint dwChannelMask;
            public Guid SubFormat;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct WAVEHDR
        {
            public IntPtr lpData;
            public uint dwBufferLength;
            public uint dwBytesRecorded;
            public IntPtr dwUser;
            public uint dwFlags;
            public uint dwLoops;
            public IntPtr lpNext;
            public IntPtr reserved;
        }

        [DllImport("winmm.dll")] static extern int waveOutOpen(out IntPtr hwo, uint devId, ref WAVEFORMATEXTENSIBLE fmt, IntPtr cb, IntPtr inst, int flags);
        [DllImport("winmm.dll")] static extern int waveOutPrepareHeader(IntPtr hwo, IntPtr hdr, int size);
        [DllImport("winmm.dll")] static extern int waveOutWrite(IntPtr hwo, IntPtr hdr, int size);
        [DllImport("winmm.dll")] static extern int waveOutUnprepareHeader(IntPtr hwo, IntPtr hdr, int size);
        [DllImport("winmm.dll")] static extern int waveOutReset(IntPtr hwo);
        [DllImport("winmm.dll")] static extern int waveOutClose(IntPtr hwo);

        volatile bool stopRequested;
        readonly ManualResetEvent stopEvent = new ManualResetEvent(false);

        public static WAVEFORMATEXTENSIBLE MakeFormat(int channels, int sampleRate, uint channelMask)
        {
            ushort blockAlign = (ushort)(channels * 2);
            return new WAVEFORMATEXTENSIBLE
            {
                wFormatTag = WAVE_FORMAT_EXTENSIBLE,
                nChannels = (ushort)channels,
                nSamplesPerSec = (uint)sampleRate,
                nAvgBytesPerSec = (uint)(sampleRate * blockAlign),
                nBlockAlign = blockAlign,
                wBitsPerSample = 16,
                cbSize = 22,
                wValidBitsPerSample = 16,
                dwChannelMask = channelMask,
                SubFormat = SubtypePcm
            };
        }

        public void Stop()
        {
            stopRequested = true;
            try { stopEvent.Set(); } catch { }
        }

        public bool PlayPcm16(byte[] pcm, int channels, int sampleRate, uint channelMask, Func<bool> shouldStop, out bool cancelled, out string error)
        {
            cancelled = false;
            error = "";
            stopRequested = false;
            stopEvent.Reset();

            var fmt = MakeFormat(channels, sampleRate, channelMask);
            IntPtr hwo;
            int mmr = waveOutOpen(out hwo, WAVE_MAPPER, ref fmt, IntPtr.Zero, IntPtr.Zero, CALLBACK_NULL);
            if (mmr != 0)
            {
                error = "waveOutOpen failed (code " + mmr + ")";
                return false;
            }

            int frameBytes = channels * 2;
            int chunkBytes = ChunkFrames * frameBytes;
            int hdrSize = Marshal.SizeOf(typeof(WAVEHDR));
            IntPtr[] hdrPtrs = new IntPtr[NumBuffers];
            GCHandle[] dataPins = new GCHandle[NumBuffers];
            byte[][] dataBufs = new byte[NumBuffers][];
            bool[] prepared = new bool[NumBuffers];
            bool[] inFlight = new bool[NumBuffers];

            try
            {
                for (int i = 0; i < NumBuffers; i++)
                {
                    hdrPtrs[i] = Marshal.AllocHGlobal(hdrSize);
                    dataBufs[i] = new byte[chunkBytes];
                    dataPins[i] = GCHandle.Alloc(dataBufs[i], GCHandleType.Pinned);
                }

                int pos = 0;
                while (true)
                {
                    if (stopRequested || (shouldStop != null && shouldStop()))
                    {
                        cancelled = true;
                        waveOutReset(hwo);
                        break;
                    }

                    bool anyBusy = false;
                    for (int i = 0; i < NumBuffers; i++)
                    {
                        if (inFlight[i])
                        {
                            var h = (WAVEHDR)Marshal.PtrToStructure(hdrPtrs[i], typeof(WAVEHDR));
                            if ((h.dwFlags & WHDR_DONE) != 0)
                            {
                                waveOutUnprepareHeader(hwo, hdrPtrs[i], hdrSize);
                                prepared[i] = false;
                                inFlight[i] = false;
                            }
                            else anyBusy = true;
                        }

                        if (!inFlight[i] && pos < pcm.Length)
                        {
                            int len = Math.Min(chunkBytes, pcm.Length - pos);
                            Buffer.BlockCopy(pcm, pos, dataBufs[i], 0, len);
                            pos += len;
                            var hdr = new WAVEHDR
                            {
                                lpData = dataPins[i].AddrOfPinnedObject(),
                                dwBufferLength = (uint)len
                            };
                            Marshal.StructureToPtr(hdr, hdrPtrs[i], false);
                            int pr = waveOutPrepareHeader(hwo, hdrPtrs[i], hdrSize);
                            if (pr != 0) { error = "waveOutPrepareHeader failed (code " + pr + ")"; waveOutReset(hwo); return false; }
                            prepared[i] = true;
                            int wr = waveOutWrite(hwo, hdrPtrs[i], hdrSize);
                            if (wr != 0) { error = "waveOutWrite failed (code " + wr + ")"; waveOutReset(hwo); return false; }
                            inFlight[i] = true;
                            anyBusy = true;
                        }
                    }

                    if (pos >= pcm.Length && !anyBusy) break;
                    stopEvent.WaitOne(5);
                }
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                try { waveOutReset(hwo); } catch { }
                return false;
            }
            finally
            {
                for (int i = 0; i < NumBuffers; i++)
                {
                    if (prepared[i])
                    {
                        try { waveOutUnprepareHeader(hwo, hdrPtrs[i], hdrSize); } catch { }
                    }
                    if (dataPins[i].IsAllocated) dataPins[i].Free();
                    if (hdrPtrs[i] != IntPtr.Zero) Marshal.FreeHGlobal(hdrPtrs[i]);
                }
                try { waveOutClose(hwo); } catch { }
            }
        }
    }

    public sealed class SpeakerTestController
    {
        readonly object gate = new object();
        readonly Func<Ctx> getCtx;
        readonly Func<string, bool> setMode;
        readonly Action<string, Col> logEvent;
        readonly ISpeakerPlayer player;
        readonly string dataDir;

        string phase = "idle";
        int layoutCh = 6;
        uint mask = 0x60Fu;
        List<SpeakerChannel> channels = new List<SpeakerChannel>();
        List<SpeakerAnswer> results = new List<SpeakerAnswer>();
        int index;
        string prevMode = "off";
        bool switchedOff;
        bool modeRestored;
        bool playing;
        int seq;
        int runGen;
        int playGen;
        string lastBy = "";
        string error = "";
        string summary = "";
        string reportPath = "";
        List<string> fixes = new List<string>();
        Thread worker;
        volatile bool cancelPlay;
        volatile bool cancelRun;
        readonly Dictionary<string, byte[]> pcmCache = new Dictionary<string, byte[]>();

        public SpeakerTestController(Func<Ctx> getCtx, Func<string, bool> setMode, Action<string, Col> logEvent, ISpeakerPlayer player, string dataDir)
        {
            this.getCtx = getCtx;
            this.setMode = setMode;
            this.logEvent = logEvent;
            this.player = player;
            this.dataDir = dataDir;
        }

        public SpeakerTestSnapshot Snapshot()
        {
            Ctx c = null;
            try { if (getCtx != null) c = getCtx(); } catch { }
            var pf = TestSignal.EvaluatePreflight(c);
            lock (gate)
            {
                var s = new SpeakerTestSnapshot
                {
                    Phase = phase,
                    LayoutCh = layoutCh,
                    MaskHex = "0x" + mask.ToString("X"),
                    Index = index,
                    Total = channels.Count,
                    PrevMode = prevMode,
                    Playing = playing,
                    Seq = seq,
                    LastBy = lastBy,
                    Error = error,
                    Summary = summary,
                    ReportPath = reportPath,
                    ModeRestored = modeRestored,
                    PreflightOk = pf.Ok,
                    PreflightIssues = pf.Issues,
                    Channels = channels.ToList(),
                    Results = results.ToList(),
                    Fixes = fixes.ToList()
                };
                if (channels.Count > 0 && index >= 0 && index < channels.Count)
                {
                    s.Current = channels[index].Name;
                    s.CurrentLabel = channels[index].Label;
                }
                return s;
            }
        }

        public bool Start(string by, out string err, out int statusCode)
        {
            err = "";
            statusCode = 200;
            Ctx c = null;
            try { if (getCtx != null) c = getCtx(); } catch { }
            var pf = TestSignal.EvaluatePreflight(c);
            int myRun;
            lock (gate)
            {
                if (phase == "starting" || phase == "playing" || phase == "waiting")
                {
                    err = "speaker test is already running";
                    statusCode = 409;
                    return false;
                }
                if (!pf.Ok)
                {
                    phase = "error";
                    error = string.Join("; ", pf.Issues.ToArray());
                    seq++;
                    err = error;
                    statusCode = 409;
                    return false;
                }

                runGen++;
                myRun = runGen;
                cancelRun = false;
                cancelPlay = false;
                layoutCh = pf.LayoutCh;
                mask = TestSignal.MaskFor(layoutCh);
                channels = TestSignal.OrderFor(layoutCh).ToList();
                results = new List<SpeakerAnswer>();
                fixes = new List<string>();
                index = 0;
                prevMode = pf.CurrentMode;
                switchedOff = false;
                modeRestored = false;
                playing = false;
                phase = "starting";
                error = "";
                summary = "";
                reportPath = "";
                lastBy = by ?? "tui";
                seq++;
            }

            Emit("speaker test started (" + layoutCh + " ch, " + lastBy + ")", Col.Cyan);
            worker = new Thread((ThreadStart)delegate { RunStartAndPlay(myRun, prevMode); }) { IsBackground = true, Name = "RoomfillSpeakerTest" };
            worker.Start();
            return true;
        }

        void RunStartAndPlay(int myRun, string origMode)
        {
            if (origMode != "off" && setMode != null)
            {
                bool ok = false;
                try { ok = setMode("off"); } catch { ok = false; }
                lock (gate)
                {
                    if (myRun != runGen || cancelRun)
                    {
                        if (ok) { switchedOff = true; RestoreModeLocked(origMode); }
                        return;
                    }
                    if (!ok)
                    {
                        phase = "error";
                        error = "failed to switch Roomfill to off before testing";
                        seq++;
                        Emit(error, Col.Red);
                        return;
                    }
                    switchedOff = true;
                }
                // Give Equalizer APO a short moment to pick up roomfill.txt
                for (int i = 0; i < 15; i++)
                {
                    if (cancelRun) { FinishRestore(myRun, origMode); return; }
                    Thread.Sleep(20);
                }
            }

            StartCurrentTone(myRun);
        }

        void StartCurrentTone(int myRun)
        {
            SpeakerChannel ch;
            int chCount;
            uint chMask;
            int myPlay;
            lock (gate)
            {
                if (myRun != runGen || cancelRun) return;
                if (index < 0 || index >= channels.Count) return;
                ch = channels[index];
                chCount = layoutCh;
                chMask = mask;
                playGen++;
                myPlay = playGen;
                cancelPlay = false;
                playing = true;
                phase = "playing";
                seq++;
            }

            ThreadPool.QueueUserWorkItem(delegate
            {
                byte[] pcm = GetCachedPcm(chCount, ch);
                bool cancelled = false;
                string playErr = "";
                bool ok = player.PlayPcm16(pcm, chCount, TestSignal.SampleRate, chMask, delegate { return cancelPlay || cancelRun || myPlay != playGen || myRun != runGen; }, out cancelled, out playErr);
                lock (gate)
                {
                    if (myRun != runGen || myPlay != playGen) return;
                    playing = false;
                    if (!ok && !cancelled)
                    {
                        phase = "error";
                        error = playErr;
                        seq++;
                        Emit("speaker test error: " + playErr, Col.Red);
                        if (switchedOff && !modeRestored)
                        {
                            switchedOff = false;
                            string restoreTo = prevMode;
                            ThreadPool.QueueUserWorkItem(delegate { DoRestore(myRun, restoreTo); });
                        }
                        return;
                    }
                    if (!cancelRun && (phase == "playing"))
                    {
                        phase = "waiting";
                        seq++;
                    }
                }
            });
        }

        byte[] GetCachedPcm(int chCount, SpeakerChannel ch)
        {
            string key = chCount + ":" + ch.Name;
            lock (gate)
            {
                byte[] cached;
                if (pcmCache.TryGetValue(key, out cached)) return cached;
            }
            byte[] built = TestSignal.BuildChannelPcm16(chCount, ch.Slot, ch.Name == "LFE", 100 + ch.Slot * 17);
            lock (gate) pcmCache[key] = built;
            return built;
        }

        public bool Repeat(string by, out string err, out int statusCode)
        {
            err = "";
            statusCode = 200;
            int myRun;
            lock (gate)
            {
                if (phase != "playing" && phase != "waiting")
                {
                    err = "no active speaker step to repeat";
                    statusCode = 409;
                    return false;
                }
                myRun = runGen;
                lastBy = by ?? "tui";
                cancelPlay = true;
            }
            player.Stop();
            lock (gate)
            {
                if (myRun != runGen || cancelRun) { err = "test stopped"; statusCode = 409; return false; }
                cancelPlay = false;
            }
            StartCurrentTone(myRun);
            return true;
        }

        public bool Answer(string result, string heardAt, int? expectedStep, string by, out string err, out int statusCode)
        {
            err = "";
            statusCode = 200;
            string r = (result ?? "").Trim().ToLowerInvariant();
            string h = (heardAt ?? "").Trim().ToUpperInvariant();
            if (r != "ok" && r != "wrong" && r != "silent")
            {
                err = "invalid answer (use ok, wrong, or silent)";
                statusCode = 400;
                return false;
            }

            bool finish = false;
            int myRun;
            string origMode = "off";
            bool needRestore = false;
            List<SpeakerChannel> chCopy = null;
            List<SpeakerAnswer> resCopy = null;
            int chCount = 6;
            uint chMask = 0x60Fu;

            lock (gate)
            {
                if (phase != "playing" && phase != "waiting")
                {
                    err = "speaker test is not waiting for an answer";
                    statusCode = 409;
                    return false;
                }
                if (expectedStep.HasValue && expectedStep.Value != index)
                {
                    err = "step already changed";
                    statusCode = 409;
                    return false;
                }
                SpeakerChannel cur = channels[index];
                if (r == "wrong")
                {
                    if (string.IsNullOrEmpty(h) || !channels.Any(c => c.Name == h))
                    {
                        err = "pick which speaker you heard it from";
                        statusCode = 400;
                        return false;
                    }
                    if (h == cur.Name)
                    {
                        err = "heardAt matches active channel " + cur.Name;
                        statusCode = 400;
                        return false;
                    }
                }
                else h = "";

                cancelPlay = true;
                playGen++;
                playing = false;
                lastBy = by ?? "tui";
                results.Add(new SpeakerAnswer
                {
                    Expected = cur.Name,
                    Result = r,
                    HeardAt = h,
                    By = lastBy,
                    At = DateTime.Now.ToString("HH:mm:ss")
                });
                index++;
                myRun = runGen;
                if (index >= channels.Count)
                {
                    finish = true;
                    phase = "done";
                    chCopy = channels.ToList();
                    resCopy = results.ToList();
                    chCount = layoutCh;
                    chMask = mask;
                    origMode = prevMode;
                    needRestore = switchedOff && !modeRestored;
                    if (needRestore) switchedOff = false;
                }
                else
                {
                    phase = "playing";
                }
                seq++;
            }

            player.Stop();

            if (finish)
            {
                var analysis = TestSignal.Analyze(chCopy, resCopy);
                string saved = SaveReport(chCount, chMask, origMode, chCopy, resCopy, analysis);
                lock (gate)
                {
                    if (myRun == runGen)
                    {
                        summary = analysis.Summary;
                        fixes = analysis.Fixes;
                        reportPath = saved;
                        seq++;
                    }
                }
                Emit(analysis.Summary, analysis.OkCount == analysis.Total ? Col.Green : Col.Yellow);
                if (needRestore)
                {
                    ThreadPool.QueueUserWorkItem(delegate { DoRestore(myRun, origMode); });
                }
                return true;
            }

            StartCurrentTone(myRun);
            return true;
        }

        public void Abort(string by)
        {
            string origMode;
            bool needRestore;
            int myRun;
            lock (gate)
            {
                if (phase != "starting" && phase != "playing" && phase != "waiting") return;
                cancelRun = true;
                cancelPlay = true;
                playGen++;
                playing = false;
                phase = "aborted";
                lastBy = by ?? "tui";
                origMode = prevMode;
                myRun = runGen;
                needRestore = switchedOff && !modeRestored;
                if (needRestore) switchedOff = false;
                seq++;
            }
            player.Stop();
            Emit("speaker test aborted (" + (by ?? "tui") + ")", Col.Yellow);
            if (needRestore)
            {
                ThreadPool.QueueUserWorkItem(delegate { DoRestore(myRun, origMode); });
            }
        }

        public void AbortAndWait()
        {
            string origMode = "off";
            bool needRestore = false;
            lock (gate)
            {
                if (phase == "starting" || phase == "playing" || phase == "waiting")
                {
                    cancelRun = true;
                    cancelPlay = true;
                    playGen++;
                    playing = false;
                    phase = "aborted";
                    origMode = prevMode;
                    needRestore = switchedOff && !modeRestored;
                    if (needRestore) switchedOff = false;
                    seq++;
                }
            }
            player.Stop();
            if (worker != null)
            {
                try { worker.Join(500); } catch { }
            }
            if (needRestore && setMode != null)
            {
                try { setMode(origMode); } catch { }
                lock (gate) { modeRestored = true; seq++; }
            }
        }

        void FinishRestore(int myRun, string origMode)
        {
            bool need;
            lock (gate)
            {
                need = switchedOff && !modeRestored;
                if (need) switchedOff = false;
            }
            if (need) DoRestore(myRun, origMode);
        }

        void RestoreModeLocked(string origMode)
        {
            switchedOff = false;
            if (setMode != null)
            {
                try { setMode(origMode); } catch { }
                modeRestored = true;
                seq++;
            }
        }

        void DoRestore(int myRun, string origMode)
        {
            if (setMode == null) return;
            bool ok = false;
            try { ok = setMode(origMode); } catch { ok = false; }
            lock (gate)
            {
                if (myRun == runGen)
                {
                    modeRestored = ok;
                    seq++;
                }
            }
            if (ok) Emit("speaker test restored mode -> " + origMode, Col.DarkCyan);
            else Emit("speaker test could not restore mode -> " + origMode, Col.Yellow);
        }

        string SaveReport(int chCount, uint chMask, string origMode, List<SpeakerChannel> chs, List<SpeakerAnswer> res, SpeakerAnalysis a)
        {
            if (string.IsNullOrEmpty(dataDir)) return "";
            try
            {
                if (!Directory.Exists(dataDir)) Directory.CreateDirectory(dataDir);
                string file = Path.Combine(dataDir, "speaker-test-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".txt");
                var sb = new StringBuilder();
                sb.AppendLine("Roomfill Speaker Test Report");
                sb.AppendLine("Date: " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"));
                sb.AppendLine("Layout: " + chCount + " ch (mask 0x" + chMask.ToString("X") + ")");
                sb.AppendLine("Previous mode: " + origMode);
                sb.AppendLine("Signal: pink noise -30 dBFS RMS (LFE 30-120 Hz), 2.0 s tone + 0.5 s gap");
                sb.AppendLine("Summary: " + a.Summary);
                sb.AppendLine();
                sb.AppendLine("Results:");
                foreach (var r in res)
                {
                    string line = "  " + r.Expected.PadRight(4) + " " + r.Result;
                    if (r.Result == "wrong") line += " -> heard at " + r.HeardAt;
                    line += " (" + r.By + " at " + r.At + ")";
                    sb.AppendLine(line);
                }
                if (a.Fixes.Count > 0)
                {
                    sb.AppendLine();
                    sb.AppendLine("Suggested fixes:");
                    foreach (var f in a.Fixes) sb.AppendLine("  - " + f);
                }
                File.WriteAllText(file, sb.ToString(), new UTF8Encoding(false));
                return file;
            }
            catch { return ""; }
        }

        void Emit(string text, Col c)
        {
            if (logEvent != null)
            {
                try { logEvent(text, c); } catch { }
            }
        }
    }

    public static class SpeakerTestJson
    {
        public static string ToJson(SpeakerTestSnapshot s)
        {
            if (s == null) return "{\"ok\":true,\"phase\":\"idle\",\"active\":false}";
            var sb = new StringBuilder(1024);
            sb.Append("{\"ok\":true");
            sb.Append(",\"phase\":").Append(Json.Esc(s.Phase));
            sb.Append(",\"active\":").Append(s.Active ? "true" : "false");
            sb.Append(",\"seq\":").Append(s.Seq);
            sb.Append(",\"layoutCh\":").Append(s.LayoutCh);
            sb.Append(",\"mask\":").Append(Json.Esc(s.MaskHex));
            sb.Append(",\"index\":").Append(s.Index);
            sb.Append(",\"total\":").Append(s.Total);
            sb.Append(",\"current\":").Append(Json.Esc(s.Current));
            sb.Append(",\"currentLabel\":").Append(Json.Esc(s.CurrentLabel));
            sb.Append(",\"prevMode\":").Append(Json.Esc(s.PrevMode));
            sb.Append(",\"playing\":").Append(s.Playing ? "true" : "false");
            sb.Append(",\"lastBy\":").Append(Json.Esc(s.LastBy));
            sb.Append(",\"modeRestored\":").Append(s.ModeRestored ? "true" : "false");
            sb.Append(",\"preflightOk\":").Append(s.PreflightOk ? "true" : "false");
            sb.Append(",\"preflightIssues\":[");
            for (int i = 0; i < s.PreflightIssues.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.Append(Json.Esc(s.PreflightIssues[i]));
            }
            sb.Append("],\"channels\":[");
            for (int i = 0; i < s.Channels.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.Append("{\"name\":").Append(Json.Esc(s.Channels[i].Name))
                  .Append(",\"label\":").Append(Json.Esc(s.Channels[i].Label))
                  .Append(",\"slot\":").Append(s.Channels[i].Slot).Append('}');
            }
            sb.Append("],\"results\":[");
            for (int i = 0; i < s.Results.Count; i++)
            {
                if (i > 0) sb.Append(',');
                var r = s.Results[i];
                sb.Append("{\"expected\":").Append(Json.Esc(r.Expected))
                  .Append(",\"result\":").Append(Json.Esc(r.Result))
                  .Append(",\"heardAt\":").Append(Json.Esc(r.HeardAt))
                  .Append(",\"by\":").Append(Json.Esc(r.By))
                  .Append(",\"at\":").Append(Json.Esc(r.At)).Append('}');
            }
            sb.Append("],\"fixes\":[");
            for (int i = 0; i < s.Fixes.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.Append(Json.Esc(s.Fixes[i]));
            }
            sb.Append("],\"summary\":").Append(Json.Esc(s.Summary));
            sb.Append(",\"reportPath\":").Append(Json.Esc(s.ReportPath));
            sb.Append(",\"error\":").Append(Json.Esc(s.Error));
            sb.Append('}');
            return sb.ToString();
        }
    }

    public static class SpeakerTestSelfTest
    {
        class MockPlayer : ISpeakerPlayer
        {
            public readonly List<Tuple<int, uint, int>> Calls = new List<Tuple<int, uint, int>>();
            public readonly ManualResetEvent Stopped = new ManualResetEvent(false);
            public int WaitMs;
            public bool FailNext;
            public volatile bool StopCalled;

            public void Stop()
            {
                StopCalled = true;
                Stopped.Set();
            }

            public bool PlayPcm16(byte[] pcm, int channels, int sampleRate, uint channelMask, Func<bool> shouldStop, out bool cancelled, out string error)
            {
                cancelled = false;
                error = "";
                StopCalled = false;
                Stopped.Reset();
                if (FailNext) { FailNext = false; error = "mock device busy"; return false; }
                Calls.Add(Tuple.Create(channels, channelMask, pcm.Length));
                int waited = 0;
                while (waited < WaitMs)
                {
                    if (StopCalled || (shouldStop != null && shouldStop())) { cancelled = true; return true; }
                    Thread.Sleep(5);
                    waited += 5;
                }
                return true;
            }
        }

        static Ctx MakeCtx(bool tvActive, bool tvDef, string format, string mode, params Session[] sessions)
        {
            var tv = new Endpoint { Id = "tv", Name = "INSIGNIA-TV", Desc = "INSIGNIA-TV", FormFactor = 9, Active = tvActive };
            var def = tvDef ? tv : new Endpoint { Id = "bt", Name = "WH-1000XM4", Desc = "WH-1000XM4", FormFactor = 3, Active = true };
            var au = new Snap { Default = def, Target = tv, TargetCount = 1 };
            au.Sessions.AddRange(sessions);
            return new Ctx { Au = au, K = new KeeperInfo { Format = format, Present = tvActive, Hooked = true, HookKnown = true }, Mode = mode };
        }

        static void WaitFor(Func<bool> pred, int maxMs)
        {
            int t = 0;
            while (!pred() && t < maxMs) { Thread.Sleep(10); t += 10; }
        }

        public static int Run()
        {
            int fail = 0;

            // 1. WAVEFORMATEXTENSIBLE layout & masks
            var fmt6 = WaveOutPlayer.MakeFormat(6, 48000, 0x60F);
            var fmt8 = WaveOutPlayer.MakeFormat(8, 48000, 0x63F);
            Check("spk: WAVEFORMATEXTENSIBLE size == 40", Marshal.SizeOf(typeof(WaveOutPlayer.WAVEFORMATEXTENSIBLE)) == 40, ref fail);
            Check("spk: 5.1/7.1 format fields", fmt6.nBlockAlign == 12 && fmt6.dwChannelMask == 0x60F && fmt8.nBlockAlign == 16 && fmt8.dwChannelMask == 0x63F, ref fail);

            // 2. Signal level, isolation, and silence gap
            byte[] pcmC = TestSignal.BuildChannelPcm16(6, 2, false, 42);
            int toneFrames = (int)(TestSignal.ToneSeconds * TestSignal.SampleRate);
            int gapFrames = (int)(TestSignal.GapSeconds * TestSignal.SampleRate);
            double rmsC = TestSignal.ChannelRmsDb(pcmC, 6, 2, 0, toneFrames);
            double otherMax = -180.0;
            for (int ch = 0; ch < 6; ch++) if (ch != 2) otherMax = Math.Max(otherMax, TestSignal.ChannelRmsDb(pcmC, 6, ch, 0, toneFrames));
            double gapRms = TestSignal.ChannelRmsDb(pcmC, 6, 2, toneFrames, gapFrames);
            Check("spk: pink noise RMS near -30 dBFS (" + rmsC.ToString("0.00", CultureInfo.InvariantCulture) + " dB)", Math.Abs(rmsC - (-30.0)) < 0.25, ref fail);
            Check("spk: non-target channels strictly silent", otherMax < -170.0, ref fail);
            Check("spk: trailing 0.5 s gap strictly silent", gapRms < -170.0, ref fail);

            byte[] pcmLfe = TestSignal.BuildChannelPcm16(6, 3, true, 99);
            double rmsLfe = TestSignal.ChannelRmsDb(pcmLfe, 6, 3, 0, toneFrames);
            Check("spk: LFE RMS near -30 dBFS (" + rmsLfe.ToString("0.00", CultureInfo.InvariantCulture) + " dB)", Math.Abs(rmsLfe - (-30.0)) < 0.25, ref fail);

            // 3. Preflight checks
            var pfOk = TestSignal.EvaluatePreflight(MakeCtx(true, true, "5.1 (0x60F) 48000 Hz", "ai"));
            var pfOff = TestSignal.EvaluatePreflight(MakeCtx(false, true, "5.1 (0x60F) 48000 Hz", "ai"));
            var pfBt = TestSignal.EvaluatePreflight(MakeCtx(true, false, "5.1 (0x60F) 48000 Hz", "ai"));
            var pfSt = TestSignal.EvaluatePreflight(MakeCtx(true, true, "stereo (0x3) 48000 Hz", "ai"));
            var pfPlay = TestSignal.EvaluatePreflight(MakeCtx(true, true, "5.1 (0x60F) 48000 Hz", "ai", new Session { Process = "vlc", Active = true, OnTarget = true }));
            Check("spk: preflight passes when TV 5.1 default & idle", pfOk.Ok && pfOk.LayoutCh == 6, ref fail);
            Check("spk: preflight refuses TV off", !pfOff.Ok, ref fail);
            Check("spk: preflight refuses non-TV default", !pfBt.Ok, ref fail);
            Check("spk: preflight refuses stereo layout", !pfSt.Ok, ref fail);
            Check("spk: preflight refuses active app session", !pfPlay.Ok && pfPlay.ActiveApps.Contains("vlc"), ref fail);

            // 4. Sequencer: switches mode off, advances, stale step guard, saves report, restores mode
            var modeCalls = new List<string>();
            var events = new List<string>();
            var mock = new MockPlayer { WaitMs = 0 };
            string tmpDir = Path.Combine(Path.GetTempPath(), "rf-spk-test-" + Guid.NewGuid().ToString("N"));
            var ctrl = new SpeakerTestController(
                delegate { return MakeCtx(true, true, "5.1 (0x60F) 48000 Hz", "ai"); },
                delegate(string m) { modeCalls.Add(m); return true; },
                delegate(string t, Col c) { events.Add(t); },
                mock,
                tmpDir);

            string err; int code;
            bool started = ctrl.Start("phone", out err, out code);
            WaitFor(delegate { return ctrl.Snapshot().Phase == "waiting"; }, 2000);
            Check("spk: start switches mode to off & enters waiting", started && modeCalls.Count == 1 && modeCalls[0] == "off" && ctrl.Snapshot().Current == "FL", ref fail);

            // Stale step rejected
            bool staleOk = ctrl.Answer("ok", "", 3, "tui", out err, out code);
            Check("spk: stale step answer rejected (409)", !staleOk && code == 409, ref fail);

            // Wrong == same speaker rejected
            bool sameWrong = ctrl.Answer("wrong", "FL", 0, "tui", out err, out code);
            Check("spk: wrong==current rejected (400)", !sameWrong && code == 400, ref fail);

            // Complete full 6ch test with SL/SR swap
            string[] picks = { "ok", "ok", "ok", "wrong", "wrong", "ok" };
            string[] heard = { "", "", "", "SL", "SR", "" };
            for (int i = 0; i < 6; i++)
            {
                WaitFor(delegate { var sn = ctrl.Snapshot(); return sn.Phase == "waiting" || sn.Phase == "playing"; }, 1000);
                bool aok = ctrl.Answer(picks[i], heard[i], i, i % 2 == 0 ? "tui" : "phone", out err, out code);
                if (!aok) Check("spk: step " + i + " answer failed: " + err, false, ref fail);
            }
            WaitFor(delegate { return ctrl.Snapshot().ModeRestored; }, 2000);
            var doneSnap = ctrl.Snapshot();
            Check("spk: done summary detects 4/6 ok & SL/SR swap", doneSnap.Phase == "done" && doneSnap.Summary.Contains("4/6 ok") && doneSnap.Fixes.Any(f => f.Contains("swap")), ref fail);
            Check("spk: restores original mode ai", modeCalls.Count == 2 && modeCalls[1] == "ai" && doneSnap.ModeRestored, ref fail);
            Check("spk: report file saved", !string.IsNullOrEmpty(doneSnap.ReportPath) && File.Exists(doneSnap.ReportPath), ref fail);
            Check("spk: JSON contains expected fields", SpeakerTestJson.ToJson(doneSnap).Contains("\"phase\":\"done\"") && SpeakerTestJson.ToJson(doneSnap).Contains("\"heardAt\":\"SL\""), ref fail);

            // 5. Abort stops playback & restores mode immediately
            modeCalls.Clear();
            mock.WaitMs = 5000;
            bool st2 = ctrl.Start("tui", out err, out code);
            WaitFor(delegate { return ctrl.Snapshot().Phase == "playing"; }, 2000);
            ctrl.Abort("phone");
            WaitFor(delegate { return ctrl.Snapshot().ModeRestored; }, 2000);
            Check("spk: abort stops player & restores ai", st2 && mock.StopCalled && ctrl.Snapshot().Phase == "aborted" && modeCalls.LastOrDefault() == "ai", ref fail);

            // 6. Silent rear analysis note mentions Windows speaker test caveat
            var silentAns = TestSignal.Analyze(
                TestSignal.OrderFor(6).ToList(),
                new List<SpeakerAnswer> {
                    new SpeakerAnswer { Expected = "FL", Result = "ok" },
                    new SpeakerAnswer { Expected = "SL", Result = "silent" }
                });
            Check("spk: silent rear fix mentions Windows Speaker test", silentAns.Fixes.Any(f => f.Contains("not paired") && f.Contains("Windows")), ref fail);

            // 7. 7.1 order has 8 unique speakers
            var ord8 = TestSignal.OrderFor(8);
            Check("spk: 7.1 order has 8 unique channels incl. BL/BR", ord8.Length == 8 && ord8.Any(c => c.Name == "BL") && ord8.Any(c => c.Name == "BR") && ord8.Select(c => c.Slot).Distinct().Count() == 8, ref fail);

            // 8. Clean up temp dir
            try { if (Directory.Exists(tmpDir)) Directory.Delete(tmpDir, true); } catch { }
            return fail;
        }

        static void Check(string name, bool ok, ref int fail)
        {
            Console.WriteLine((ok ? "PASS  " : "FAIL  ") + name);
            if (!ok) fail++;
        }
    }
}
'@
function Show-Dashboard {
    $exe = Join-Path $Root "RoomfillDash.exe"
    if (-not (Test-Path $exe)) { Warn "the dashboard is not built yet: run '.\Roomfill.ps1 repair' (admin)"; Show-Status; return }
    $a = @("--version", $Version, "--script", $(if ($PSCommandPath) { $PSCommandPath } else { Join-Path $Root "Roomfill.ps1" }))
    if ($Once) { $a += "--once" }
    & $exe @a
}

# ------------------------------------------------------------------------------------------ commands that do not need admin
if (-not $Command) { $Command = if (Test-Path (Join-Path $Root "RoomfillKeeper.exe")) { "dashboard" } else { "install" } }
if ($Command -eq "dashboard") { Show-Dashboard; return }
if ($Command -eq "status") { Show-Status; return }
if ($Command -in "ai", "dsp", "off", "toggle") { $m = Switch-Mode $Command; if ($Quiet) { return $m }; Say ("Roomfill: " + $m) Green; Start-Sleep -Milliseconds 1500; Show-Status; return }
if ($Command -in "surround", "stereo") { $m = Set-Layout $(if ($Command -eq "stereo") { "stereo" } else { "auto" }); if ($Quiet) { return $m }; Say $m Green; Start-Sleep 4; Show-Status; return }

# ------------------------------------------------------------------------------------------ elevate
if (-not (Test-Admin)) {
    $argList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"", $Command)
    foreach ($k in $PSBoundParameters.Keys) {
        if ($k -eq "Command") { continue }
        $v = $PSBoundParameters[$k]
        if ($v -is [switch]) { if ($v) { $argList += "-$k" } } else { $argList += "-$k"; $argList += "`"$v`"" }
    }
    Say "Asking for administrator rights..."
    $p = Start-Process powershell.exe -Verb RunAs -ArgumentList $argList -Wait -PassThru
    exit $p.ExitCode
}

# ------------------------------------------------------------------------------------------ uninstall
if ($Command -eq "uninstall") {
    Step "Uninstalling Roomfill"
    foreach ($t in "Roomfill Keeper", "Roomfill AI") { Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue; Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue }
    Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match 'roomfill_ai\.py|RoomfillKeeper\.exe' -and $_.ProcessId -ne $PID } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    $keeper = Join-Path $Root "RoomfillKeeper.exe"
    if (Test-Path $keeper) { (Invoke-Native $keeper @("--unhook")).Out | ForEach-Object { Say "  $_" } }
    $EqDir = Get-EqDir
    if ($EqDir) {
        $cfg = Join-Path $EqDir "config\config.txt"
        if (Test-Path $cfg) {
            $text = [IO.File]::ReadAllText($cfg)
            if ($text.Contains($Marker0)) { $i = $text.IndexOf($Marker0); $j = $text.IndexOf("`n", $text.IndexOf($Marker1, $i)) + 1; [IO.File]::WriteAllText($cfg, $text.Substring(0, $i) + $text.Substring($j), [Text.Encoding]::ASCII) }
        }
        Remove-Item (Join-Path $EqDir "config\roomfill.txt") -Force -ErrorAction SilentlyContinue
        Remove-Item (Join-Path $EqDir "VSTPlugins\Roomfill") -Recurse -Force -ErrorAction SilentlyContinue
        if ($RemoveEqualizerAPO) { $u = Join-Path $EqDir "Uninstall.exe"; if (Test-Path $u) { Start-Process $u -ArgumentList "/S" -Wait } }
    }
    Remove-NetFirewallRule -DisplayName "Roomfill Companion" -ErrorAction SilentlyContinue
    $wp = Get-ConfValue "webport" "47621"
    if ($wp -match '^\d+$') { & netsh http delete urlacl "url=http://+:$wp/" 2>&1 | Out-Null }
    Remove-Item $Root -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item $Data -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $Desktop "Roomfill*.cmd") -Force -ErrorAction SilentlyContinue
    Ok "removed (Equalizer APO $(if ($RemoveEqualizerAPO) { 'removed too' } else { 'kept' }))"
    return
}

# ------------------------------------------------------------------------------------------ install / repair
Step "Roomfill $Version"
New-Item -ItemType Directory -Force $Root, $Data, (Join-Path $Data "logs"), (Join-Path $Data "models") | Out-Null
& icacls (Join-Path $Data "logs") /grant "*S-1-5-32-545:(OI)(CI)M" | Out-Null
if (-not (Test-Path $Conf)) { Write-Conf @{} }
& icacls $Conf /grant "*S-1-5-32-545:(M)" | Out-Null
Copy-Item $PSCommandPath (Join-Path $Root "Roomfill.ps1") -Force -ErrorAction SilentlyContinue
[IO.File]::WriteAllText((Join-Path $Data "version.txt"), $Version, [Text.Encoding]::ASCII)

Step "1/7 Output device"
$name = Select-Device
$found = @(Get-Endpoints | Where-Object { $_.Name -and $_.Name.IndexOf($name, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
if ($found.Count -eq 0) { throw "no audio output named like '$name'" }
Write-Conf @{ device = $name; layout = $Layout }
Ok ("${name}: " + ($found | ForEach-Object { $_.Guid + $(if ($_.Active) { " (active)" } else { "" }) }) -join ", ")

Step "2/7 Equalizer APO (the audio-engine hook)"
$EqDir = Get-EqDir
if (-not $EqDir) {
    $exe = Get-Pinned $Pins.EqualizerAPO
    Say "  installing Equalizer APO 1.4.2 silently"
    $p = Start-Process $exe -ArgumentList "/S" -Wait -PassThru
    Start-Sleep 2
    Get-Process DeviceSelector -ErrorAction SilentlyContinue | Stop-Process -Force    # the keeper does its job
    $EqDir = Get-EqDir
    if (-not $EqDir) { throw "Equalizer APO setup did not complete (exit $($p.ExitCode))" }
}
Ok "Equalizer APO in $EqDir"
if ((Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Audio -ErrorAction SilentlyContinue).DisableProtectedAudioDG -ne 1) {
    Set-ItemProperty HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Audio -Name DisableProtectedAudioDG -Value 1 -Type DWord
}
Set-EqConfig $name
Ok "config.txt: Device: $name -> Include: roomfill.txt"

Step "3/7 Roomfill plugin"
$pdir = Join-Path $EqDir "VSTPlugins\Roomfill"; New-Item -ItemType Directory -Force $pdir | Out-Null
$pdll = Join-Path $pdir "Roomfill.dll"
$pluginOk = $false
try {
    $src = Get-Pinned $Pins.Plugin
    if (-not ((Test-Path $pdll) -and (Get-FileHash $pdll).Hash -eq $Pins.Plugin.Sha)) {
        try { Copy-Item $src $pdll -Force }
        catch { Copy-Item $src "$pdll.new" -Force; Say "  plugin in use: will swap after the audio restart" }
    }
    $pluginOk = $true; Ok "Roomfill.dll $Version (sha256 verified)"
} catch {
    $build = Join-Path (Split-Path $PSCommandPath) "src\plugin\build.cmd"
    if (Test-Path $build) {
        Warn "release download failed ($_); building from source"
        & cmd /c "`"$build`"" | Out-Null
        $built = Join-Path (Split-Path $PSCommandPath) "src\plugin\build\Roomfill.dll"
        if (Test-Path $built) { Copy-Item $built $pdll -Force; $pluginOk = $true; Ok "built from source" }
    }
    if (-not $pluginOk) { Warn "no plugin ($_): falling back to Equalizer APO's own matrix upmix" }
}

Step "4/7 Keeper (hooks the output, restores 7.1/5.1 when the bar powers on) and dashboard"
$csc = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path $csc)) { throw ".NET Framework 4 compiler not found: $csc" }
$ks = Join-Path $Root "Keeper.cs"; $kexe = Join-Path $Root "RoomfillKeeper.exe"
[IO.File]::WriteAllText($ks, $KeeperCs, [Text.Encoding]::UTF8)
Stop-ScheduledTask -TaskName "Roomfill Keeper" -ErrorAction SilentlyContinue
Get-Process RoomfillKeeper -ErrorAction SilentlyContinue | Stop-Process -Force
$r = Invoke-Native $csc @("/nologo", "/optimize", "/target:exe", "/out:$kexe", "/r:System.ServiceProcess.dll", $ks)
if ($r.Code -ne 0) { throw "keeper build failed:`n$($r.Out -join "`n")" }
$act = New-ScheduledTaskAction -Execute $kexe
$trg = New-ScheduledTaskTrigger -AtStartup
$set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
$pri = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
Register-ScheduledTask -TaskName "Roomfill Keeper" -Action $act -Trigger $trg -Settings $set -Principal $pri -Force | Out-Null
(Invoke-Native $kexe @("--once")).Out | ForEach-Object { Say "  $_" }
if (Test-Path "$pdll.new") {
    Move-Item "$pdll.new" $pdll -Force -ErrorAction SilentlyContinue
    if (Test-Path "$pdll.new") {   # the audio engine still holds the old plugin: restart it (a second of silence)
        Say "  restarting Windows Audio to load the new plugin"
        Restart-Service Audiosrv -Force -ErrorAction SilentlyContinue; Start-Sleep 2
        Move-Item "$pdll.new" $pdll -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path "$pdll.new") { Warn "plugin update pending: it loads after the next reboot" } else { Ok "plugin updated" }
}
Start-ScheduledTask -TaskName "Roomfill Keeper"
Ok "keeper running as SYSTEM"
$ds = Join-Path $Root "Dash.cs"; $qs = Join-Path $Root "Qr.cs"; $ws = Join-Path $Root "Web.cs"; $sts = Join-Path $Root "SpeakerTest.cs"; $dexe = Join-Path $Root "RoomfillDash.exe"
[IO.File]::WriteAllText($ds, $DashCs, [Text.Encoding]::UTF8)
[IO.File]::WriteAllText($qs, $QrCs, [Text.Encoding]::UTF8)
[IO.File]::WriteAllText($ws, $WebCs, [Text.Encoding]::UTF8)
[IO.File]::WriteAllText($sts, $SpeakerTestCs, [Text.Encoding]::UTF8)
Get-Process RoomfillDash -ErrorAction SilentlyContinue | Stop-Process -Force
$r = Invoke-Native $csc @("/nologo", "/optimize", "/target:exe", "/out:$dexe", "/r:System.Core.dll", $ds, $qs, $ws, $sts)
if ($r.Code -eq 0) { Ok "dashboard built (RoomfillDash.exe)" } else { Warn "dashboard build failed: $($r.Out | Select-Object -Last 3)" }
$wp = Get-ConfValue "webport" "47621"; if ($wp -notmatch '^\d+$') { $wp = "47621" }
$url = "http://+:$wp/"
$userName = $null
try { $userName = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName } catch { }
if (-not $userName) { $userName = [Security.Principal.WindowsIdentity]::GetCurrent().Name }
& netsh http delete urlacl "url=$url" 2>&1 | Out-Null
$ur = Invoke-Native "netsh" @("http", "add", "urlacl", "url=$url", "user=$userName")
if ($ur.Code -eq 0) { Ok "companion URL ACL added ($url for $userName)" } else { Warn "companion URL ACL failed: $($ur.Out | Select-Object -Last 1)" }
Remove-NetFirewallRule -DisplayName "Roomfill Companion" -ErrorAction SilentlyContinue
try {
    New-NetFirewallRule -DisplayName "Roomfill Companion" -Direction Inbound -Protocol TCP -LocalPort ([int]$wp) -Action Allow -Profile Private -RemoteAddress LocalSubnet -ErrorAction Stop | Out-Null
    Ok "companion firewall rule added (TCP $wp, Private/LocalSubnet)"
} catch { Warn "companion firewall rule failed: $_" }
$pubNets = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq "Public" })
if ($pubNets.Count -gt 0) { Warn "network profile is Public ($($pubNets[0].Name)): firewall rule only allows Private networks" }

Step "5/7 AI (DeepFilterNet3 dialogue + YAMNet scenes, DirectML)"
$aiOk = $false
if ($NoAI) { Say "  skipped (-NoAI)" }
else {
    try {
        $uvZip = Get-Pinned $Pins.Uv
        $uvDir = Join-Path $Root "uv"; Expand-Archive $uvZip $uvDir -Force
        $uv = Join-Path $uvDir "uv.exe"
        $env:UV_PYTHON_INSTALL_DIR = Join-Path $Data "python"
        $env:UV_CACHE_DIR = Join-Path $Data "uv-cache"
        $venv = Join-Path $Data "venv"
        $py = Join-Path $venv "Scripts\python.exe"
        $need = $true
        if (Test-Path $py) { $v = & $py -c "import sys; print('%d.%d.%d' % sys.version_info[:3])" 2>$null; $need = ($v -ne $PythonVersion) }
        if ($need) {
            $r = Invoke-Native $uv @("venv", "--clear", "--python", $PythonVersion, "--python-preference", "only-managed", $venv)
            if ($r.Code -ne 0) {
                Warn "managed Python $PythonVersion unavailable; trying the system Python"
                $r = Invoke-Native $uv @("venv", "--clear", "--python", ">=3.10", $venv)
                if ($r.Code -ne 0) { throw "no usable Python: $($r.Out | Select-Object -Last 2)" }
            }
        }
        $req = Join-Path $Data "requirements.txt"; [IO.File]::WriteAllText($req, $Requirements, [Text.Encoding]::ASCII)
        $r = Invoke-Native $uv @("pip", "install", "--python", $py, "-r", $req)
        if ($r.Code -ne 0) { throw "package install failed: $($r.Out | Select-Object -Last 3)" }
        $m = Join-Path $Data "models"
        $dfn = Join-Path $m "dfn3"
        if (-not (Test-Path (Join-Path $dfn "df_dec.onnx"))) {
            $tgz = Get-Pinned $Pins.Dfn3
            $tmp = Join-Path $m "dfn3-extract"; New-Item -ItemType Directory -Force $tmp | Out-Null
            $r = Invoke-Native "tar.exe" @("-xzf", $tgz, "-C", $tmp); if ($r.Code -ne 0) { throw "tar failed" }
            New-Item -ItemType Directory -Force $dfn | Out-Null
            Get-ChildItem $tmp -Recurse -Include *.onnx, config.ini | Copy-Item -Destination $dfn -Force
            Remove-Item $tmp -Recurse -Force
        }
        $yd = Join-Path $m "yamnet"; New-Item -ItemType Directory -Force $yd | Out-Null
        try {
            Copy-Item (Get-Pinned $Pins.Yamnet) (Join-Path $yd "yamnet.onnx") -Force
            Copy-Item (Get-Pinned $Pins.YamnetMap) (Join-Path $yd "yamnet_class_map.csv") -Force
        } catch { Warn "scene classifier model unavailable ($_): dialogue AI only" }
        $sc = Join-Path $Root "roomfill_ai.py"
        [IO.File]::WriteAllText($sc, $SidecarPy, (New-Object Text.UTF8Encoding $false))
        $env:ROOMFILL_ROOT = $Data
        $r = Invoke-Native $py @("-I", $sc, "--selftest")
        $st = $r.Out | Where-Object { $_ -notmatch 'warn' }
        if ($r.Code -ne 0) { throw "AI self-test failed: $($st | Select-Object -Last 2)" }
        $st | ForEach-Object { Say "  $_" }
        if (($st -join " ") -notmatch "Dml") { Warn "no DirectML GPU: AI runs on the CPU (one thread)" }
        $pyw = Join-Path $venv "Scripts\pythonw.exe"
        Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match 'roomfill_ai\.py' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        $act = New-ScheduledTaskAction -Execute $pyw -Argument "-I `"$sc`"" -WorkingDirectory $Data
        $trg = New-ScheduledTaskTrigger -AtLogOn
        $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 5 -MultipleInstances IgnoreNew
        $users = (New-Object Security.Principal.SecurityIdentifier "S-1-5-32-545").Translate([Security.Principal.NTAccount]).Value
        $pri = New-ScheduledTaskPrincipal -GroupId $users -RunLevel Limited     # any signed-in user, in their session
        Register-ScheduledTask -TaskName "Roomfill AI" -Action $act -Trigger $trg -Settings $set -Principal $pri -Force | Out-Null
        Start-ScheduledTask -TaskName "Roomfill AI" -ErrorAction SilentlyContinue
        $aiOk = $true; Ok "AI sidecar installed (task 'Roomfill AI', at sign-in)"
    } catch {
        Warn "AI not available ($_): plain upmix only"
        Unregister-ScheduledTask -TaskName "Roomfill AI" -Confirm:$false -ErrorAction SilentlyContinue
    }
}

Step "6/7 Mode"
$target = if ($Mode) { $Mode } elseif ($aiOk) { "ai" } else { "dsp" }
if ($target -eq "ai" -and -not $aiOk) { $target = "dsp" }
$applied = Set-RoomfillMode $target
Ok "mode $applied"

Step "7/7 Extras"
if (-not $NoDesktop) {
    $ps = Join-Path $Root "Roomfill.ps1"
    [IO.File]::WriteAllText((Join-Path $Desktop "Roomfill toggle.cmd"), "@powershell -NoProfile -ExecutionPolicy Bypass -File `"$ps`" toggle & timeout /t 5 >nul`r`n", [Text.Encoding]::ASCII)
    [IO.File]::WriteAllText((Join-Path $Desktop "Roomfill.cmd"), "@`"$(Join-Path $Root 'RoomfillDash.exe')`"`r`n", [Text.Encoding]::ASCII)
    Remove-Item (Join-Path $Desktop "Roomfill status.cmd") -Force -ErrorAction SilentlyContinue      # 0.1.0; the dashboard replaces it
    Ok "desktop: Roomfill.cmd (dashboard), Roomfill toggle.cmd"
    $vlc = @("${env:ProgramFiles}\VideoLAN\VLC\vlc.exe", "${env:ProgramFiles(x86)}\VideoLAN\VLC\vlc.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($vlc) {
        $cmd = "@echo off`r`nrem VLC with HDMI bitstream passthrough (Dolby Digital+, TrueHD/Atmos, DTS-HD): the receiver decodes it.`r`nrem Holds the output exclusively while open; normal VLC keeps shared 5.1/7.1.`r`nstart `"`" `"$vlc`" --no-one-instance --aout=mmdevice --mmdevice-passthrough=2 %*`r`n"
        [IO.File]::WriteAllText((Join-Path $Desktop "Roomfill VLC passthrough.cmd"), $cmd, [Text.Encoding]::ASCII)
        Ok "desktop: Roomfill VLC passthrough.cmd (drop a file on it)"
    }
}
if ($Atmos) {
    $wg = Get-Command winget -ErrorAction SilentlyContinue
    if ($wg) {
        & winget install --id 9N0866FS04W8 --source msstore --accept-package-agreements --accept-source-agreements --disable-interactivity | Out-Null
        if ($LASTEXITCODE -eq 0) { Ok "Dolby Access installed: open it once and choose 'Dolby Atmos for home theater' (free with an Atmos receiver)"; Start-Process "ms-settings:sound" }
        else { Warn "Dolby Access install failed (winget exit $LASTEXITCODE): Microsoft Store missing?" }
    } else { Warn "winget not found: install Dolby Access from the Microsoft Store for Atmos" }
}
Show-Status
Say "`nDone. 'Roomfill' on the desktop opens the dashboard; 'Roomfill toggle' flips the upmix. Run 'Roomfill.ps1 repair' any time." Green
