<#
Roomfill: one script that gives a Windows PC proper surround on an HDMI soundbar or receiver.

  * Real 5.1 / 7.1 (VLC, games, discs) passes through untouched.
  * Stereo is upmixed to 5.1 or 7.1 inside the Windows audio engine (Equalizer APO + the Roomfill plugin).
  * Optional AI on the GPU (DirectML, any DX12 card): DeepFilterNet3 keeps dialogue in the centre and
    out of the surrounds; YAMNet recognises the scene (talk, music, crowd, rain...) and adjusts the mix.
    It backs off when the PC is busy, unless VLC is playing.
  * A small keeper service hooks the output and puts it back into the best layout the soundbar accepts
    whenever it powers on (7.1, else 5.1); while the bar is off it waits. Nothing has to stay powered.

Run it again at any time: it repairs whatever is missing and keeps your mode and layout. Every download is pinned by SHA-256.

  .\Roomfill.ps1                      opens the window once installed (signal path, meters, AI, modes; it lives in the notification area); otherwise install
  .\Roomfill.ps1 install -Device "HDMI-NAME" -Layout 5.1 -NoAI -Atmos      install or repair (asks for admin)
  .\Roomfill.ps1 dashboard [-Once] | status | ai | dsp | off | toggle | surround | stereo
  .\Roomfill.ps1 night on | off         night mode: loud effects come down, dialogue stays
  .\Roomfill.ps1 boost 0 | 3 | 6        dialogue boost: voices up to 6 dB clearer over the rest
  .\Roomfill.ps1 wakefix on | off      redraw the wallpaper and restore the taskbar width when the TV reconnects (off by default)
  .\Roomfill.ps1 suspend | resume     everything off on purpose, and back; healing leaves a suspended Roomfill alone
  .\Roomfill.ps1 update [-Now]        look for a new release; it installs when nothing is playing, or at once
  .\Roomfill.ps1 updates on | off     look for releases by itself (on by default)
  .\Roomfill.ps1 uninstall [-RemoveEqualizerAPO]

https://github.com/VladislavEkimtcov/roomfill  (MIT)
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("", "install", "repair", "dashboard", "status", "ai", "dsp", "off", "toggle", "surround", "stereo", "night", "boost", "wakefix", "suspend", "resume", "update", "updates", "maintain", "setup-companion", "uninstall")]
    [string]$Command = "",
    [Parameter(Position = 1)][string]$Value = "",      # night on|off, boost 0..6 (dB), wakefix on|off, updates on|off
    [string]$Device = "",
    [ValidateSet("auto", "7.1", "5.1")][string]$Layout = "auto",
    [ValidateSet("ai", "dsp", "off", "")][string]$Mode = "",
    [int]$Port = 47621,
    [switch]$AllowPublicLocalSubnet,      # not needed any more; dashboards up to 0.4.0 pass it
    [switch]$NoAI,
    [switch]$Atmos,
    [switch]$NoDesktop,
    [switch]$WakeFix,
    [switch]$RemoveEqualizerAPO,
    [switch]$Once,                # dashboard: print the state as text and exit
    [switch]$Now,                 # update: install at once, don't wait for silence
    [switch]$Quiet,               # mode/layout commands: print only the result line (used by the window)
    [string]$Source = ""          # local folder with release assets (offline install / testing)
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ------------------------------------------------------------------------------------------ pins
$Version = "0.6.0"
$Rel = "https://github.com/VladislavEkimtcov/roomfill/releases/download/v$Version"
$Pins = @{
    EqualizerAPO = @{ Url = "https://sourceforge.net/projects/equalizerapo/files/1.4.2/EqualizerAPO-x64-1.4.2.exe/download"; Sha = "7403BE7427BBE1936A40DDED082829B6E217FC4F5990FEE5CBA501F0AE055AFA"; File = "EqualizerAPO-x64-1.4.2.exe" }
    Plugin       = @{ Url = "$Rel/Roomfill.dll"; Sha = "E118926F96C6F695A86D7D59B3330F3D60C56461D3122F4E559B80F102EAF33F"; File = "Roomfill.dll" }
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
//   RoomfillKeeper.exe --selftest check the logic, change nothing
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
        static string restartDue = "", waitLogged = "";
        static bool verbose;

        static int Main(string[] args)
        {
            string mode = args.Length > 0 ? args[0] : "";
            verbose = mode != "";
            try
            {
                Directory.CreateDirectory(DataDir);
                if (mode == "--selftest") return SelfTest();
                if (mode == "--status") { Status(); return 0; }
                if (mode == "--unhook") { int n = Unhook(); RestartAudio("unhook"); Log("unhooked " + n + " endpoint(s)"); return 0; }
                if (mode == "--once") { Reconcile(true); return 0; }
                if (mode != "") { Console.Error.WriteLine("usage: RoomfillKeeper [--status | --once | --unhook | --selftest]; without an option it runs in the background"); return 2; }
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
        // Windows takes no reference on the callback. As locals both were garbage-collected after a while, and the
        // next output that came or went (Bluetooth headphones, the TV) made Windows call freed memory: crash.
        static IMMDeviceEnumerator notifyEnum;
        static Notify notifyClient;

        static void Run()
        {
            Log("keeper starting (pid " + System.Diagnostics.Process.GetCurrentProcess().Id + ")");
            Subscribe();
            var fsw = new FileSystemWatcher(DataDir, "keeper.conf");
            fsw.Changed += delegate { Wake.Set(); };
            fsw.Created += delegate { Wake.Set(); };
            fsw.EnableRaisingEvents = true;
            while (true)
            {
                try { Reconcile(false); } catch (Exception e) { Log("reconcile: " + e.Message); }
                Wake.WaitOne(10000);            // safety poll: eARC links come back without a device event
                Thread.Sleep(1500);            // debounce bursts of device events
                Wake.Reset();
            }
        }

        static string WhyWait(bool now, bool tvInUse, double sinceRestart)
        {
            return !now && !tvInUse ? "another output is in use" : sinceRestart < 60 ? "restarted less than a minute ago" : "";
        }

        static void Subscribe()
        {
            notifyEnum = (IMMDeviceEnumerator)new MMDeviceEnumerator();
            notifyClient = new Notify();
            notifyEnum.RegisterEndpointNotificationCallback(notifyClient);
        }

        static int SelfTest()
        {
            int fail = 0;
            Action<string, bool> check = delegate(string n, bool ok) { Console.WriteLine((ok ? "PASS  " : "FAIL  ") + n); if (!ok) fail++; };
            Subscribe();
            var wc = new WeakReference(notifyClient); var we = new WeakReference(notifyEnum);
            for (int i = 0; i < 3; i++) { GC.Collect(); GC.WaitForPendingFinalizers(); }
            check("device callback survives garbage collection", wc.IsAlive && we.IsAlive);
            check("headphones in use: the audio restart waits", WhyWait(false, false, 1e9) == "another output is in use");
            check("TV in use: restart", WhyWait(false, true, 1e9) == "");
            check("installer: restart whatever is in use", WhyWait(true, false, 1e9) == "");
            check("just restarted: wait, don't drop it", WhyWait(false, true, 5).Length > 0);
            Audio.DefaultId();
            check("asking for the default output is safe", true);
            Console.WriteLine(fail == 0 ? "ALL PASSED" : fail + " FAILED");
            return fail == 0 ? 0 : 1;
        }

        /// <summary>now: restart Windows Audio at once if needed (the installer). The background keeper waits until the
        /// TV is the output, so plugging it in never cuts off someone listening on headphones.</summary>
        static void Reconcile(bool now)
        {
            var conf = Conf();
            string want = conf["device"];
            if (want.Length == 0) { if (verbose) Log("keeper.conf has no device= yet"); return; }
            bool hookWanted = conf["hook"] != "0";
            bool tvInUse = false; string def = null;
            if (!now) def = Audio.DefaultId();
            foreach (Endpoint ep in Endpoints(want))
            {
                if (hookWanted && ApoInstalled())
                {
                    string what = Hook(ep.Guid);
                    if (what != null) { Log("hooked Equalizer APO into " + ep + ": " + what); if (ep.Active) restartDue = "new hook"; }
                }
                if (ep.Active) SetLayout(ep, conf);
                if (ep.Active && (def == null || def.EndsWith(ep.Guid, StringComparison.OrdinalIgnoreCase))) tvInUse = true;
            }
            if (restartDue.Length == 0) return;
            string wait = WhyWait(now, tvInUse, (DateTime.Now - lastRestart).TotalSeconds);
            if (wait.Length == 0) { string why = restartDue; restartDue = waitLogged = ""; RestartAudio(why); }
            else if (wait != waitLogged) { waitLogged = wait; Log("audio restart (" + restartDue + ") waits: " + wait); }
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
        /// <summary>The output Windows plays to, or null when there is none.</summary>
        public static string DefaultId()
        {
            IMMDeviceEnumerator en = (IMMDeviceEnumerator)new MMDeviceEnumerator();
            IMMDevice d; string id;
            return en.GetDefaultAudioEndpoint(0, 1, out d) == 0 && d != null && d.GetId(out id) == 0 ? id : null;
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
        [PreserveSig] int OpenPropertyStore(int access, out IntPtr store);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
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
    $block = "$Marker0`r`nDevice: $name`r`nInclude: roomfill.txt`r`nInclude: room.txt`r`nDevice: all`r`n$Marker1`r`n"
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
    $rinc = Join-Path $EqDir "config\room.txt"
    if (-not (Test-Path $rinc)) { [IO.File]::WriteAllText($rinc, "# roomfill-room-enabled=0`r`n", [Text.Encoding]::ASCII) }
    & icacls $rinc /grant "*S-1-5-32-545:(M)" | Out-Null     # Users: [C] and Room Check apply run unelevated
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
Boost 0
Night 0
"@, [Text.Encoding]::ASCII)
        & icacls $t /grant "*S-1-5-32-545:(M)" | Out-Null
    }
    # the plugin reports its parameter names cut to 8 characters (VST2) and Equalizer APO only matches those;
    # "companion = on" and the like are not for the plugin
    ((Get-Content $t) | ForEach-Object { if ($_ -match '^\s*(Center|Rear|DialogLock|LFE|RearDelay|Sharpness|Boost|Night|Scene)\s+([0-9]+(\.[0-9]*)?|\.[0-9]+)\s*$') { $Matches[1].Substring(0, [Math]::Min(8, $Matches[1].Length)) + " " + $Matches[2] } }) -join ' '
}
function Set-Tuning([string]$key, [double]$v) {
    $null = Get-Tuning                                       # creates the file if it is missing
    $t = Join-Path $Data "tuning.txt"
    $line = $key + " " + $v.ToString([Globalization.CultureInfo]::InvariantCulture)
    $rx = "^\s*$key(\s.*)?$"; $old = @(Get-Content $t)          # a mistyped value is replaced too
    $new = if ($old -match $rx) { @($old -replace $rx, $line) } else { $old + $line }
    [IO.File]::WriteAllLines($t, [string[]]$new)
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
    if ($PSScriptRoot -and (Test-Path (Join-Path $PSScriptRoot "Roomfill.staged.dll"))) { $dll = Join-Path $PSScriptRoot "Roomfill.staged.dll" }     # try an unreleased plugin without installing it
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
    Say ("mode          : " + (Get-RoomfillMode) + $(if (Test-Suspended) { "  (SUSPENDED: Roomfill.ps1 resume)" }))
    $keeper = Join-Path $Root "RoomfillKeeper.exe"
    if (Test-Path $keeper) { & $keeper --status | ForEach-Object { Say ("keeper        : " + $_) } } else { Say "keeper        : not installed" }
    foreach ($t in "Roomfill Keeper", "Roomfill AI", "Roomfill Desktop", "Roomfill Care") {
        $task = Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
        Say ("{0,-14}: {1}" -f $t.Replace("Roomfill ", "task "), $(if ($task) { $task.State } elseif ($t -eq "Roomfill Desktop") { "off (Roomfill.ps1 wakefix on)" } else { "not installed" }))
    }
    $u = Get-UpdateState; if ($u.state) { Say ("updates       : $($u.state) $($u.version), looked $($u.checked)") }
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
    if ((Test-Suspended) -and $new -ne "off") { throw "Roomfill is suspended: Roomfill.ps1 resume" }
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
function Set-Extra([string]$what, [string]$value) {
    if ($what -eq "night") {
        $v = switch ($value) { "on" { 1.0 } "off" { 0.0 } default { throw "night on or night off" } }
        Set-Tuning "Night" $v; $msg = "night mode $value"
    } else {
        $db = 0.0
        if (-not [double]::TryParse($value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$db) -or $db -lt 0 -or $db -gt 6) { throw "boost 0 to 6 (dB)" }
        Set-Tuning "Boost" ($db / 6); $msg = if ($db -gt 0) { "dialogue boost +$value dB" } else { "dialogue boost off" }
    }
    $cur = Get-RoomfillMode
    if ($cur -in "ai", "dsp") { $null = Set-RoomfillMode $cur } elseif ($cur -eq "off") { $msg += " (works once the upmix is on)" } else { $msg += " (needs the Roomfill plugin)" }
    $msg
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
    $txt = @(Get-Content $Conf) -replace '^\s*layout\s*=.*$', "layout=$l"
    if (-not ($txt -match '^layout=')) { $txt = @($txt) + "layout=$l" }
    [IO.File]::WriteAllLines($Conf, $txt)
    "layout -> $l (the keeper applies it within a few seconds)"
}

# ------------------------------------------------------------------------------------------ suspend, healing, updates (admin; the task "Roomfill Care" runs "maintain" as SYSTEM)
$Tasks = "Roomfill Keeper", "Roomfill AI", "Roomfill Desktop"
$UpDir = Join-Path $Root "update"                         # under Program Files: what is staged here runs as SYSTEM, so only administrators may write it
$Repo = "https://github.com/VladislavEkimtcov/roomfill/releases"
function Test-Suspended { (Get-ConfValue "suspended" "0") -eq "1" }
function Stop-Parts {
    foreach ($t in $Tasks) { Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue }
    Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match 'roomfill_ai\.py|RoomfillKeeper\.exe|RoomfillDesk\.exe' -and $_.ProcessId -ne $PID } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}
function Set-Suspended([bool]$on) {
    if (-not (Test-Path $Conf)) { throw "not installed" }
    if ($on) {
        if (-not (Test-Suspended)) { Write-Conf @{ suspended = "1"; resume_mode = (Get-RoomfillMode) } }     # first, so nothing heals what is being switched off
        $null = Set-RoomfillMode "off"
        foreach ($t in $Tasks) { Disable-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue | Out-Null }
        Stop-Parts
        return "suspended (Roomfill.ps1 resume brings it back)"
    }
    $m = Get-ConfValue "resume_mode" "ai"
    Write-Conf @{ suspended = "0" }
    foreach ($t in $Tasks) { Enable-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue | Out-Null; Start-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue }
    if ($m -notin "ai", "dsp", "off") { $m = "dsp" }
    "resumed: " + (Switch-Mode $m)
}

function Write-Care([string]$s) {
    New-Item -ItemType Directory -Force $UpDir | Out-Null
    $l = Join-Path $UpDir "care.log"
    if ((Test-Path $l) -and (Get-Item $l).Length -gt 256KB) { Move-Item $l "$l.1" -Force }
    [IO.File]::AppendAllText($l, "$(Get-Date -Format s) $s`r`n")
    if (-not $Quiet) { Say "  $s" }
}
function Get-UpdateState {
    $h = @{ state = ""; version = ""; checked = ""; bad = "" }; $f = Join-Path $UpDir "state.txt"
    if (Test-Path $f) { foreach ($l in Get-Content $f) { if ($l -match '^([a-z]+)=(.*)$') { $h[$Matches[1]] = $Matches[2] } } }
    $h
}
function Set-UpdateState([hashtable]$set) {
    New-Item -ItemType Directory -Force $UpDir | Out-Null
    $h = Get-UpdateState; foreach ($k in $set.Keys) { $h[$k] = $set[$k] }
    [IO.File]::WriteAllLines((Join-Path $UpDir "state.txt"), [string[]]($h.Keys | Sort-Object | ForEach-Object { "$_=$($h[$_])" }))
}
function ConvertTo-Version([string]$tag) { $v = $null; if ([Version]::TryParse(($tag.Trim() -replace '^v', ''), [ref]$v)) { $v } }
function Test-Newer([string]$a, [string]$b) { $x = ConvertTo-Version $a; $y = ConvertTo-Version $b; [bool]($x -and $y -and $x -gt $y) }

# The latest release's page redirects to its tag, so there is no API, no key and no rate limit.
function Get-LatestTag {
    $q = [Net.HttpWebRequest]::Create("$Repo/latest"); $q.Method = "HEAD"; $q.AllowAutoRedirect = $false; $q.UserAgent = "Roomfill"; $q.Timeout = 15000
    $a = $q.GetResponse(); try { $to = $a.Headers["Location"] } finally { $a.Close() }
    if ($to -match '/tag/(v?[0-9.]+)/?$') { $Matches[1] }
}
# A whole Roomfill.ps1 of exactly that version, not half a download or an error page. It pins everything else by SHA-256.
function Test-Script([string]$file, [string]$ver) {
    if (-not (Test-Path $file) -or (Get-Item $file).Length -lt 100KB) { return $false }
    $tokens = $null; $errs = $null; $null = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errs)
    if ($errs) { return $false }
    [bool](Select-String -Path $file -Pattern ('^\$Version = "' + [regex]::Escape($ver) + '"') -Quiet)
}
function Find-Update {
    $st = Get-UpdateState; $staged = Join-Path $UpDir "Roomfill.ps1"
    $tag = if ($Source) { "v" + (Select-String -Path (Join-Path $Source "Roomfill.ps1") -Pattern '^\$Version = "([0-9.]+)"' | Select-Object -First 1).Matches[0].Groups[1].Value } else { Get-LatestTag }
    $at = Get-Date -Format s      # not $now: that is -Now, PowerShell ignores case
    if (-not $tag) { return $false }
    $ver = $tag -replace '^v', ''
    if (-not (Test-Newer $ver $Version) -or ($ver -eq $st.bad -and -not $Now)) {
        Remove-Item $staged -Force -ErrorAction SilentlyContinue
        Set-UpdateState @{ checked = $at; state = $(if ($ver -eq $st.bad) { "failed" } else { "current" }); version = $ver }; return $false
    }
    if (-not (Test-Script $staged $ver)) {
        $part = "$staged.download.ps1"; New-Item -ItemType Directory -Force $UpDir | Out-Null
        try {
            if ($Source) { Copy-Item (Join-Path $Source "Roomfill.ps1") $part -Force } else { Invoke-WebRequest -UseBasicParsing -UserAgent "Roomfill" -Uri "$Repo/download/$tag/Roomfill.ps1" -OutFile $part }
            if (-not (Test-Script $part $ver)) { Write-Care "version ${ver}: the download is not a whole Roomfill.ps1, ignored"; return $false }
            Move-Item $part $staged -Force
        } finally { Remove-Item $part -Force -ErrorAction SilentlyContinue }
        Write-Care "version $ver is ready (this is $Version)"
    }
    Set-UpdateState @{ checked = $at; state = "ready"; version = $ver }
    $true
}
# Nothing audible for 10 s. An update can restart Windows Audio, and that must not hit a film.
function Test-Silent {
    for ($i = 0; $i -lt 6; $i++) {
        try {
            $mmf = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting("Global\RoomfillUpmix-v3", [IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
            $v = $mmf.CreateViewAccessor(0, 256, [IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
            $busy = ([Rf.K32]::GetTickCount64() - $v.ReadUInt64(40)) -lt 2000 -and $v.ReadUInt32(28) -ne 3
            $v.Dispose(); $mmf.Dispose()
            if ($busy) { return $false }
        } catch { return $true }                            # the plugin isn't loaded, so nothing needs a restart
        Start-Sleep 2
    }
    $true
}
function Test-Healthy([string]$ver) {
    if ((Get-Content (Join-Path $Data "version.txt") -ErrorAction SilentlyContinue | Select-Object -First 1) -ne $ver) { return "version.txt does not say $ver" }
    foreach ($f in "RoomfillKeeper.exe", "RoomfillDash.exe") { if (-not (Test-Path (Join-Path $Root $f))) { return "$f is missing" } }
    if (-not (Test-Suspended)) {
        for ($i = 0; $i -lt 10 -and (Get-ScheduledTask -TaskName "Roomfill Keeper" -ErrorAction SilentlyContinue).State -ne "Running"; $i++) { Start-Sleep 1 }
        if ((Get-ScheduledTask -TaskName "Roomfill Keeper" -ErrorAction SilentlyContinue).State -ne "Running") { return "the keeper does not run" }
    }
    ""
}
function Invoke-Repair([string]$script, [string]$from) {
    $a = @("-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", $script, "repair")
    if (-not (Test-Path (Join-Path $Root "roomfill_ai.py"))) { $a += "-NoAI" }
    if (-not (Test-Path (Join-Path $Desktop "Roomfill.lnk"))) { $a += "-NoDesktop" }
    if ($from) { $a += "-Source"; $a += $from }
    $r = Invoke-Native "powershell.exe" $a
    [IO.File]::WriteAllLines((Join-Path $UpDir "repair.log"), [string[]]$r.Out)
    $r.Code
}
function Install-Update {
    $st = Get-UpdateState; $ver = $st.version; $new = Join-Path $UpDir "Roomfill.ps1"; $prev = Join-Path $UpDir "previous"
    if (-not (Test-Script $new $ver)) { Set-UpdateState @{ state = "current" }; return "nothing to install" }
    # what is needed to go back, plugin included: its release asset may be gone from the cache
    New-Item -ItemType Directory -Force $prev | Out-Null
    Copy-Item (Join-Path $Root "Roomfill.ps1") $prev -Force
    $eq = Get-EqDir; if ($eq) { Copy-Item (Join-Path $eq "VSTPlugins\Roomfill\Roomfill.dll") $prev -Force -ErrorAction SilentlyContinue }
    Set-UpdateState @{ state = "applying" }; Write-Care "installing $ver"
    $code = Invoke-Repair $new $Source
    $why = if ($code -ne 0) { "repair ended with $code" } else { Test-Healthy $ver }
    Remove-Item $new -Force -ErrorAction SilentlyContinue
    if (-not $why) { Set-UpdateState @{ state = "current"; bad = "" }; Write-Care "$ver installed"; return "$ver installed" }
    Write-Care "$ver did not come up ($why): going back to $Version (its output is in repair.log.failed)"
    Copy-Item (Join-Path $UpDir "repair.log") (Join-Path $UpDir "repair.log.failed") -Force -ErrorAction SilentlyContinue
    $code = Invoke-Repair (Join-Path $prev "Roomfill.ps1") $prev; $bad = Test-Healthy $Version
    Set-UpdateState @{ state = "failed"; bad = $ver }
    Write-Care $(if ($code -eq 0 -and -not $bad) { "back on $Version" } else { "going back had trouble too: $code $bad" })
    "$ver did not work here; back on $Version"
}

# The phone page's port, open to the local subnet only, whatever Windows calls the network (many home networks are "Public").
function Set-CompanionRule([int]$port) {
    Remove-NetFirewallRule -DisplayName "Roomfill Companion" -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName "Roomfill Companion" -Direction Inbound -Protocol TCP -LocalPort $port -Action Allow -Profile Any -RemoteAddress LocalSubnet -ErrorAction Stop | Out-Null
}
function Get-CompanionPort { $p = Get-ConfValue "webport" "47621"; if ($p -match '^\d{1,5}$' -and [int]$p -ge 1 -and [int]$p -le 65535) { [int]$p } else { 47621 } }
# "" (fine, or switched off by hand) or what is wrong
function Get-CompanionTrouble([int]$port) {
    $r = Get-NetFirewallRule -DisplayName "Roomfill Companion" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $r) { return "missing" }
    if ("$($r.Enabled)" -ne "True") { return "" }
    if ("$($r.Profile)" -ne "Any") { return "not for every network" }
    if ("$(($r | Get-NetFirewallPortFilter).LocalPort)" -ne "$port") { return "wrong port" }
    ""
}

# What is missing or switched off, as a list of words. Reads only, so the tests can ask it about made-up machines.
function Get-Ailments($m) {
    if ($m.Suspended) { return @() }
    $l = @()
    if ($m.Missing) { $l += "repair" }
    elseif (-not $m.Keeper) { $l += "repair" }
    elseif ($m.Keeper -eq "Disabled") { $l += "enable Roomfill Keeper" }
    elseif ($m.Keeper -ne "Running") { $l += "start Roomfill Keeper" }
    if ($m.Mode -eq "ai" -and $m.Ai -eq "Disabled") { $l += "enable Roomfill AI" }
    if ($m.Mode -eq "ai" -and $m.HasAi -and -not $m.Ai -and $l -notcontains "repair") { $l += "repair" }
    if ($m.WakeFix -and $m.Desk -eq "Disabled") { $l += "enable Roomfill Desktop" }
    if ($m.Rule -and $l -notcontains "repair") { $l += "firewall rule: $($m.Rule)" }
    $l
}
function Get-Machine {
    $eq = Get-EqDir; $need = @("RoomfillKeeper.exe", "RoomfillDash.exe") | ForEach-Object { Join-Path $Root $_ }
    if ($eq -and (Get-RoomfillMode) -in "ai", "dsp") { $need += Join-Path $eq "VSTPlugins\Roomfill\Roomfill.dll" }
    @{ Suspended = (Test-Suspended); Rule = (Get-CompanionTrouble (Get-CompanionPort)); Mode = (Get-RoomfillMode); WakeFix = ((Get-ConfValue "wakefix" "0") -eq "1"); HasAi = (Test-Path (Join-Path $Root "roomfill_ai.py"))
       Missing = @($need | Where-Object { -not (Test-Path $_) -or (Get-Item $_).Length -eq 0 })
       Keeper = "$((Get-ScheduledTask -TaskName 'Roomfill Keeper' -ErrorAction SilentlyContinue).State)"; Ai = "$((Get-ScheduledTask -TaskName 'Roomfill AI' -ErrorAction SilentlyContinue).State)"; Desk = "$((Get-ScheduledTask -TaskName 'Roomfill Desktop' -ErrorAction SilentlyContinue).State)" }
}
function Invoke-Care([bool]$look, [bool]$install) {
    $one = New-Object Threading.Mutex($false, "Global\RoomfillCare")
    try { $got = $one.WaitOne(0) } catch [Threading.AbandonedMutexException] { $got = $true }
    if (-not $got) { return "already busy" }
    try {
        $st = Get-UpdateState
        if ($st.state -eq "applying") { Write-Care "the last update was cut off: repairing"; Set-UpdateState @{ state = "current" }; $null = Invoke-Repair (Join-Path $Root "Roomfill.ps1") "" }
        foreach ($a in Get-Ailments (Get-Machine)) {
            if ($a -eq "repair") {
                $last = [datetime]::MinValue; $null = [datetime]::TryParse($st.repaired, [ref]$last)
                if (((Get-Date) - $last).TotalHours -lt 24) { continue }      # it didn't help before; once a day is enough
                Set-UpdateState @{ repaired = (Get-Date -Format s) }; Write-Care "parts are missing: repairing"
                Write-Care ("repair ended with " + (Invoke-Repair (Join-Path $Root "Roomfill.ps1") ""))
            } elseif ($a -like "firewall rule*") {
                Write-Care $a
                try { Set-CompanionRule (Get-CompanionPort) } catch { Write-Care "firewall rule failed: $_" }
            } else {
                $verb, $t = $a -split ' ', 2; Write-Care $a
                if ($verb -eq "enable") { Enable-ScheduledTask -TaskName $t | Out-Null }
                Start-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
            }
        }
        if ((Get-ConfValue "updates" "on") -eq "off" -and -not $look) { if ($st.state -ne "off") { Set-UpdateState @{ state = "off" } }; return "updates are off" }
        $last = [datetime]::MinValue; $null = [datetime]::TryParse($st.checked, [ref]$last)
        $ready = $st.state -eq "ready"
        if ($look -or $st.state -eq "off" -or ((Get-Date) - $last).TotalHours -ge 4) {
            try { $ready = Find-Update } catch { if ($look) { throw }; $ready = $ready }      # offline: next time
        }
        if (-not $ready) { return "Roomfill $Version is up to date" }
        if ($install -or (Test-Silent)) { return Install-Update }
        "$((Get-UpdateState).version) is ready and installs when nothing plays (Roomfill.ps1 update -Now: at once)"
    } finally { $one.ReleaseMutex(); $one.Dispose() }
}
function Set-CareTask {
    $script = Join-Path $Root "Roomfill.ps1"; $arg = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script`" maintain -Quiet"
    $old = Get-ScheduledTask -TaskName "Roomfill Care" -ErrorAction SilentlyContinue
    if ($old -and $old.Actions[0].Arguments -eq $arg) { if ($old.State -eq "Disabled") { Enable-ScheduledTask -TaskName "Roomfill Care" | Out-Null }; return }     # it may be the one running this
    $boot = New-ScheduledTaskTrigger -AtStartup; $boot.Delay = "PT2M"
    $trg = @($boot, (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Minutes 15)))
    $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 8 -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName "Roomfill Care" -Action (New-ScheduledTaskAction -Execute "powershell.exe" -Argument $arg) -Trigger $trg -Settings $set `
        -Principal (New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest) -Force | Out-Null
}
# A running program can be renamed but not overwritten: the old one keeps running, and the window notices and starts the new one.
function Set-Program([string]$new, [string]$dst) {
    Get-ChildItem "$dst.old*" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    if (Test-Path $dst) { Move-Item $dst "$dst.old$(Get-Random)" -Force }
    Move-Item $new $dst -Force
    Get-ChildItem "$dst.old*" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
}

# ------------------------------------------------------------------------------------------ the window and its icon (RoomfillDash.exe, built at install)
$DashSrc = [ordered]@{}
$DashSrc["Dash.cs"] = @'
// Roomfill's window and tray icon (RoomfillDash.exe), part 1: what is measured and what it means. Built at install by
// Roomfill.ps1 with the stock .NET Framework compiler (C# 5), so it needs nothing that Windows doesn't bring (IoT LTSC included).
//   Dash.cs      Core Audio, the plugin/AI shared memory, the keeper's status, the diagnosis, the plain-text frame
//   Engine.cs    the thread that reads all that, runs the tests and the phone page, and carries out commands
//   Ui.cs        theme, scaling, controls, icons      Pages.cs  the pages      App.cs  window, tray icon, start-up
//
//   RoomfillDash.exe [--tray]        the window (--tray: only the icon in the notification area)
//   RoomfillDash.exe --once          one frame as plain text, for logs or ssh
//   RoomfillDash.exe --selftest      checks for made-up situations     --shots <folder>   the pages as pictures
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
                            if (s.Target == null || (e.Active && (!s.Target.Active || e.Id == defId))) s.Target = e;      // two TV outputs: the one in use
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
        [DllImport("kernel32.dll")] public static extern ulong GetTickCount64();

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
        public float NnWeight, InferMs, LimiterDb, MaskAge, CpuOther, Gpu, OwnCpu, OwnMb, Vram, VramTot, Temp, Duty, Corr, CentreShare, RearShare, Dialogue, MixW, VoiceDb, RestDb, NightDb;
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
                    s.NnWeight = One(v, 68); s.InferMs = One(v, 72); s.LimiterDb = One(v, 76);
                    s.SidePid = (int)v.ReadUInt32(80); s.MaskAge = One(v, 84); s.Hops = v.ReadUInt64(88);
                    s.SideState = (int)v.ReadUInt32(64); s.SceneId = (int)v.ReadUInt32(164);
                    Floats(v, 104, s.Params); Floats(v, 168, s.Score); Floats(v, 184, s.Applied);
                    s.CpuOther = One(v, 196); s.Gpu = One(v, 200); s.OwnCpu = One(v, 204); s.OwnMb = One(v, 208);
                    s.Flags = (int)v.ReadUInt32(212); s.Vram = One(v, 216); s.VramTot = One(v, 220); s.Temp = One(v, 224); s.Duty = One(v, 228);
                    var b = new byte[16]; v.ReadArray(240, b, 0, 16); s.Reason = Encoding.ASCII.GetString(b).TrimEnd('\0');
                    Floats(v, 256, s.InRms); Floats(v, 264, s.InPeak); Floats(v, 272, s.OutRms); Floats(v, 304, s.OutPeak);
                    s.Corr = One(v, 336); s.CentreShare = One(v, 340); s.RearShare = One(v, 344); s.Dialogue = One(v, 348); s.MixW = One(v, 356);
                    s.VoiceDb = One(v, 368); s.RestDb = One(v, 372); s.NightDb = One(v, 376);      // 0 with an older plugin
                    return s;
                }
            }
            catch { return null; }
        }
        static float One(MemoryMappedViewAccessor v, int off) { float x = v.ReadSingle(off); return float.IsNaN(x) || float.IsInfinity(x) ? 0f : x; }
        static void Floats(MemoryMappedViewAccessor v, int off, float[] a) { for (int i = 0; i < a.Length; i++) a[i] = One(v, off + 4 * i); }
    }

    // ======================================================================== keeper status (async, every 3 s)
    public class KeeperInfo
    {
        public string Format = "", Accepts = "";
        public bool Hooked, HookKnown, Present, ApoOk = true;
        /// <summary>The background keeper is gone (it runs as SYSTEM in session 0; our own --status runs don't count).</summary>
        public bool Down; public double DownFor; DateTime downSince; DateTime nextLook = DateTime.MinValue; int missed; public int Looks;
        void Look()
        {
            if (DateTime.Now < nextLook) return;
            nextLook = DateTime.Now.AddSeconds(Every);
            bool found = false; int own = -1; try { if (proc != null) own = proc.Id; } catch { }
            foreach (var p in Process.GetProcessesByName("RoomfillKeeper")) { try { if (p.SessionId == 0 && p.Id != own) found = true; } catch { found = true; } finally { p.Dispose(); } }
            Looks++; if (found || missed == 0) downSince = DateTime.Now;
            missed = found ? 0 : missed + 1; Down = missed >= 2; DownFor = (DateTime.Now - downSince).TotalSeconds;
        }
        Process proc; DateTime next = DateTime.MinValue;
        public string Exe;
        /// <summary>Seconds between looks: 3 with the window open, more when only the tray icon is there.</summary>
        public double Every = 3;

        public void Poll()
        {
            if (Exe == null || !File.Exists(Exe)) return;
            Look();
            if (proc != null)
            {
                if (!proc.HasExited) return;
                string[] lines = proc.StandardOutput.ReadToEnd().Split(new[] { "\r\n", "\n" }, StringSplitOptions.None);
                proc.Dispose(); proc = null;
                Parse(lines);
                next = DateTime.Now.AddSeconds(Every);
                return;
            }
            if (DateTime.Now < next) return;
            var psi = new ProcessStartInfo(Exe, "--status") { UseShellExecute = false, RedirectStandardOutput = true, CreateNoWindow = true };
            try { proc = Process.Start(psi); } catch { next = DateTime.Now.AddSeconds(10); }
        }
        public void Soon(double sec = 1.5) { if (proc == null) next = DateTime.Now.AddSeconds(sec); }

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
    public enum Col { DarkGray, Gray, White, Red, Green, DarkGreen, Yellow, DarkYellow, Cyan, DarkCyan, Blue, DarkBlue, Magenta, DarkMagenta, UpOn }
    public struct Seg
    {
        public string T; public Col C;
        public int Fg, Bg;      // 24-bit colours for pictures, stored + 1 (0 = use C)
        public Seg(string t, Col c) { T = t; C = c; Fg = Bg = 0; }
    }

    public class Fb
    {
        public List<List<Seg>> Lines = new List<List<Seg>>();
        List<Seg> cur = new List<Seg>();
        public void W(string t, Col c = Col.Gray) { if (!string.IsNullOrEmpty(t)) cur.Add(new Seg(t, c)); }
        public void Px(string t, int fg, int bg) { cur.Add(new Seg(t, Col.Gray) { Fg = fg + 1, Bg = bg + 1 }); }
        public void NL() { Lines.Add(cur); cur = new List<Seg>(); }
        public int CurLen { get { return Len(cur); } }
        public void Pad(int n) { if (n > 0) W(new string(' ', n)); }
        public static string Text(List<Seg> l) { return string.Concat(l.Select(x => x.T).ToArray()); }
        public static int Len(List<Seg> l) { int n = 0; foreach (var s in l) n += s.T.Length; return n; }
        public void Add(Fb other) { if (cur.Count > 0) NL(); Lines.AddRange(other.Lines); }
    }

    public static class Glyph
    {
        public const string Full = "\u2588", Light = "\u2591", H = "\u2500", V = "\u2502", TL = "\u256D", TR = "\u256E", BL = "\u2570", BR = "\u256F",
            Arrow = "\u25BA", On = "\u25CF", Off = "\u25CB", Warn = "\u25B2", Peak = "\u2503";
        // Only characters Consolas has (the default console font): it lacks the eighth blocks and U+25B6, which show as boxes.
        public static readonly char[] Spark = { '\u2591', '\u2592', '\u2593', '\u2588' };
        public const string InConsolas = "\u2500\u2502\u2503\u2514\u2524\u256D\u256E\u256F\u2570\u2580\u2584\u2588\u2591\u2592\u2593\u25B2\u25BA\u25CB\u25CF";
        public static string Rep(string s, int n) { if (n <= 0) return ""; var b = new StringBuilder(s.Length * n); for (int i = 0; i < n; i++) b.Append(s); return b.ToString(); }
    }

    public class Stage { public string Label, Text; public Col C; public Stage(string l, string t, Col c) { Label = l; Text = t; C = c; } }
    /// <summary>What the care task last wrote about updates (update\state.txt).</summary>
    public class UpdateInfo
    {
        public string State = "", Version = "";
        public bool Ready { get { return State == "ready"; } }
        public static UpdateInfo Parse(string text)
        {
            var u = new UpdateInfo();
            foreach (string l in (text ?? "").Split('\n')) { int i = l.IndexOf('='); if (i <= 0) continue; string k = l.Substring(0, i).Trim(), v = l.Substring(i + 1).Trim(); if (k == "state") u.State = v; else if (k == "version") u.Version = v; }
            return u;
        }
        public Seg Text(string installed)
        {
            switch (State)
            {
                case "ready": return new Seg(Version + " installs when nothing plays", Col.Green);
                case "applying": return new Seg("installing " + Version + "...", Col.Yellow);
                case "failed": return new Seg(Version + " didn't work here, " + installed + " kept", Col.Yellow);
                case "off": return new Seg("updates off", Col.DarkGray);
                case "current": return new Seg("up to date", Col.DarkGray);
                default: return new Seg("", Col.DarkGray);
            }
        }
    }
    public class Diag { public string Sev = "ok", Head = ""; public List<Seg> Notes = new List<Seg>(); public List<Stage> Stages = new List<Stage>(); }

    /// <summary>Everything one frame needs; filled from the machine (Gather) or by the self-test.</summary>
    public class Ctx
    {
        public ShmView Shm; public Snap Au; public KeeperInfo K = new KeeperInfo(); public WebInfo Web;
        public string Mode = "off", Layout = "auto", Version = "", Installed = "", Audiodg = "-";
        public bool AiInstalled;
        public string Seat = "";        // the seat the sound is corrected for
        public bool TvAsleep;           // the TV said so itself (TV Scenes, where installed)
        public bool Suspended;          // Roomfill.ps1 suspend: everything is off on purpose
        public UpdateInfo Update = new UpdateInfo();
        public double Night, Boost;     // tuning.txt, 0..1
        /// <summary>The running plugin was told about night mode / dialogue boost (an older one ignores them).</summary>
        public bool ExtrasReached { get { return Shm == null || !Shm.PluginFresh || (Math.Abs(Shm.Params[10] - Boost) < 0.02 && Math.Abs(Shm.Params[11] - Night) < 0.02); } }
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
            while (Events.Count > 50) Events.RemoveAt(50);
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
            bool paused = defElsewhere && onTgt.Count == 0;      // an app that keeps playing to the TV is still upmixed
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
            Stage tv = tgtOn ? (paused ? new Stage("TV / BAR", "not in use", Col.DarkGray) : defElsewhere ? new Stage("TV / BAR", "not default", Col.Yellow) : new Stage("TV / BAR", "on", Col.Green)) : new Stage("TV / BAR", "off", Col.Red);
            d.Stages.AddRange(new[] { apps, mix, apo, rf, ai, tv });

            if (c.Suspended) { d.Sev = "info"; d.Head = "SUSPENDED  Roomfill is switched off on purpose: Windows plays everything as it is.  [R] resume"; return d; }
            // With the TV off the bar drops out too and Windows is offered stereo: that is no fault, and nothing to repair.
            bool noRoom = !tgtOn || (stereoOut && c.Layout != "stereo" && (!k.HookKnown || k.Hooked));
            if (c.TvAsleep && noRoom && !paused) { d.Sev = "tvoff"; d.Head = "TV OFF   surround comes back when the TV wakes." + (tgtOn && who.Length > 0 ? " " + who + " plays in stereo until then." : ""); }
            else if (!tgtOn) { d.Sev = "stop"; d.Head = "STOPPED  the TV / soundbar is off or unplugged. " + (k.Down ? "" : "The keeper waits and restores surround when it is back."); }
            else if (paused) { d.Sev = "pause"; d.Head = "PAUSED   Windows plays to \"" + def.Name + "\", which Roomfill leaves alone. It carries on when the TV is the output again.  [O] switch back"; }
            else if (k.HookKnown && !k.Hooked) { d.Sev = "halt"; d.Head = "HALTED   the TV output is not hooked into the audio engine.  [R] repair"; }
            else if (stereoOut) { d.Sev = "halt"; d.Head = c.Layout == "stereo" ? "HALTED   layout is set to stereo: nothing to upmix into.  [L] back to surround" : "HALTED   the TV offers stereo only right now (eARC renegotiating?). The keeper switches to surround as soon as it can."; }
            else if (c.Mode == "off") { d.Sev = "info"; d.Head = "ORIGINAL stereo plays on the front speakers only; real 5.1/7.1 still passes through.  [1] upmix"; }
            else if (onTgt.Count > 0 && !live) { d.Sev = "warn"; d.Head = "BYPASSED " + who + " plays but the audio engine is not running Roomfill (exclusive mode / bitstream passthrough? The bar decodes it)."; }
            else if (pm == 2) { d.Head = "REAL SURROUND  " + (who.Length > 0 ? who + " sends " : "") + "real multichannel audio: passed through untouched to " + shm.Channels + " ch.";
                if (c.ExtrasReached && (c.Night > 0 || c.Boost > 0)) { d.Head = d.Head.Replace(" untouched", ""); d.Notes.Add(new Seg("night mode / voices are shaping it: turn both off for the untouched original", Col.Gray)); }
            }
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
            if ((c.Night > 0 || c.Boost > 0) && c.Mode != "off" && c.Mode != "hidden" && !c.ExtrasReached) d.Notes.Add(new Seg("night mode / voices are set but the plugin isn't using them: press the key again; if that doesn't help, [R] repair updates the plugin", Col.Yellow));
            if (live && pm == 1 && aiOn && (shm.Rate < 44000 || shm.Rate > 48100)) d.Notes.Add(new Seg("the TV output runs at " + shm.Rate + " Hz: the AI only works at 48000. Set 48000 Hz in Windows' sound settings", Col.Yellow));
            if (k.Down) d.Notes.Add(k.DownFor < 150 ? new Seg("the keeper stopped: Windows restarts it within a minute", Col.Yellow)
                                                    : new Seg("the keeper is not running and didn't restart: surround won't come back by itself.  [R] repair", Col.Yellow));
            if (elsewhere.Count > 0 && !paused) d.Notes.Add(new Seg("also playing on other outputs: " + string.Join(", ", elsewhere.Select(s => s.Process + " -> " + s.Device).ToArray()), Col.DarkYellow));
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
        internal static void Frac(Fb f, double v, int w, Col c)
        {
            int n = (int)Math.Round(Math.Max(0.0, Math.Min(1.0, v)) * w);
            f.W(Glyph.Rep(Glyph.Full, n), c); f.W(Glyph.Rep(Glyph.Light, w - n), Col.DarkGray);
        }
        static void Spark(Fb f, float[] h, double lo, double hi, Col c)
        {
            var b = new StringBuilder();
            foreach (float x in h) { int i = (int)Math.Floor((Math.Max(lo, Math.Min(hi, x)) - lo) / (hi - lo + 1e-9) * (Glyph.Spark.Length - 0.001)); b.Append(Glyph.Spark[Math.Max(0, Math.Min(Glyph.Spark.Length - 1, i))]); }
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
        internal static List<string> Wrap(string t, int w, int indent)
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
        internal static readonly string[] SceneNames = { "speech", "music", "crowd", "nature" };

        /// <summary>Compares with the last look and notes what changed. Not while a blind test runs: it would tell.</summary>
        public void Track(Ctx c)
        {
            var shm = c.Shm; var au = c.Au; var k = c.K; bool live = shm != null && shm.PluginFresh;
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
        }

        /// <summary>The state as text (--once).</summary>
        public List<List<Seg>> Build(Ctx c, int W, int maxEvents)
        {
            var d = Diagnose(c);
            var shm = c.Shm; var au = c.Au; var k = c.K;
            bool live = shm != null && shm.PluginFresh;

            var f = new Fb();
            // header
            var sev = new Dictionary<string, Tuple<string, Col>> {
                { "ok", Tuple.Create("LIVE", Col.Green) }, { "info", Tuple.Create("LIVE", Col.Cyan) }, { "warn", Tuple.Create("CHECK", Col.Yellow) },
                { "halt", Tuple.Create("HALTED", Col.Red) }, { "stop", Tuple.Create("STOPPED", Col.Red) }, { "pause", Tuple.Create("PAUSED", Col.Yellow) }, { "idle", Tuple.Create("READY", Col.DarkGray) }, { "tvoff", Tuple.Create("TV OFF", Col.DarkGray) } }[d.Sev];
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
            Col hc = d.Sev == "ok" ? Col.Green : d.Sev == "info" ? Col.Cyan : d.Sev == "warn" ? Col.Yellow : d.Sev == "idle" || d.Sev == "tvoff" ? Col.DarkGray : Col.Red;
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
                if (c.ExtrasReached && c.Mode != "off")
                {
                    bool acts = shm.Mode == 1 || shm.Mode == 2;
                    if (c.Night > 0) { R.W("  night mode  ", Col.DarkGray); Frac(R, acts ? -shm.NightDb / 24 : 0, fw, Col.Yellow); R.W(acts && shm.NightDb < -0.5 ? F(" holding back {0:0.0} dB", -shm.NightDb) : " on, nothing too loud"); R.NL(); }
                    if (c.Boost > 0)
                    {
                        bool noAi = shm.Mode == 1 && (c.Mode != "ai" || shm.NnWeight < 0.3);      // stereo needs the AI to find the voices
                        R.W("  voices      ", Col.DarkGray); R.W(F("+{0:0.#} dB over the rest", 6 * c.Boost), Col.White); if (noAi) R.W("  (waits for the AI)", Col.Yellow); R.NL();
                    }
                }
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
                    f.W(Glyph.Warn + " localhost:" + c.Web.Port + " only (missing URL ACL: [F] fix firewall/ACL)", Col.Yellow);
                }
                else
                {
                    f.W("web ", Col.DarkGray); f.W(Glyph.On + " on ", Col.Green); f.W(c.Web.Host + ":" + c.Web.Port, Col.White);
                    if (c.Web.Net != null && c.Web.Net.Checked && !c.Web.Net.OkForLan)
                        f.W("  " + Glyph.Warn + " firewall blocked ([F] fix)", Col.Yellow);
                    else if (c.Web.ConnectedPhones > 0)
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

            return f.Lines;
        }

    }
}
'@
$DashSrc["Qr.cs"] = @'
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
$DashSrc["Web.cs"] = @'
// Web.cs: optional LAN companion web server inside RoomfillDash.exe (R0).
// Starts only while Roomfill's window or icon runs and companion=on (or toggled with [W] / [P]).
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

    public class WebNetStatus
    {
        public bool Checked;
        public int Port = 47621;
        public bool UrlAclOk;
        public string UrlAclUser = "";
        public bool FirewallExists;
        public bool FirewallEnabled;
        public bool FirewallPortOk;
        public string FirewallProfiles = "";
        public string FirewallRemote = "";
        public string NetworkProfile = "Unknown";
        public bool PublicNetwork;
        public bool ProfileCovered;
        public bool OkForLan;
        public string Summary = "";
        public List<string> Issues = new List<string>();
        public string CheckedAt = "";
    }

    public static class WebNetSetup
    {
        public const string RuleName = "Roomfill Companion";

        public static void ParseUrlAcl(string text, int port, out bool ok, out string user)
        {
            ok = false;
            user = "";
            if (string.IsNullOrEmpty(text)) return;
            string needle = "http://+:" + port + "/";
            int idx = text.IndexOf(needle, StringComparison.OrdinalIgnoreCase);
            if (idx < 0) return;
            ok = true;
            string tail = text.Substring(idx);
            var m = Regex.Match(tail, @"User:\s*(.+)", RegexOptions.IgnoreCase);
            if (m.Success) user = m.Groups[1].Value.Trim();
        }

        public static bool ProfileMatches(string ruleProfiles, string activeProfile)
        {
            if (string.IsNullOrEmpty(ruleProfiles)) return false;
            string rp = ruleProfiles.Trim();
            if (rp.Equals("Any", StringComparison.OrdinalIgnoreCase)) return true;
            if (string.IsNullOrEmpty(activeProfile) || activeProfile.Equals("Unknown", StringComparison.OrdinalIgnoreCase))
                return rp.IndexOf("Private", StringComparison.OrdinalIgnoreCase) >= 0;
            var active = activeProfile.Split(new[] { ',', ' ' }, StringSplitOptions.RemoveEmptyEntries);
            if (active.Length > 1) return active.All(a => ProfileMatches(ruleProfiles, a));      // several networks at once
            var tokens = rp.Split(new[] { ',', ' ', ';' }, StringSplitOptions.RemoveEmptyEntries);
            foreach (string t in tokens)
            {
                if (activeProfile.StartsWith("Domain", StringComparison.OrdinalIgnoreCase) && t.Equals("Domain", StringComparison.OrdinalIgnoreCase)) return true;
                if (t.Equals(activeProfile, StringComparison.OrdinalIgnoreCase)) return true;
            }
            return false;
        }

        public static WebNetStatus ParseCheckOutput(string output, int port)
        {
            var st = new WebNetStatus { Checked = true, Port = port, CheckedAt = DateTime.Now.ToString("HH:mm:ss") };
            string aclBuf = "";
            bool inAcl = false;
            string[] lines = (output ?? "").Split(new[] { "\r\n", "\n" }, StringSplitOptions.None);
            foreach (string raw in lines)
            {
                string line = raw.Trim();
                if (line == "---ACL---") { inAcl = true; continue; }
                if (line == "---ENDACL---") { inAcl = false; continue; }
                if (inAcl) { aclBuf += raw + "\n"; continue; }
                if (line.StartsWith("NET="))
                {
                    string v = line.Substring(4).Trim();
                    if (v.Length > 0) st.NetworkProfile = v;
                }
                else if (line.StartsWith("FW_ERROR=")) { st.Checked = false; st.Summary = "the firewall could not be read: " + line.Substring(9).Trim(); return st; }
                else if (line.StartsWith("FW_EXISTS=")) st.FirewallExists = line.Substring(10).Trim().Equals("True", StringComparison.OrdinalIgnoreCase);
                else if (line.StartsWith("FW_ENABLED=")) st.FirewallEnabled = line.Substring(11).Trim().Equals("True", StringComparison.OrdinalIgnoreCase);
                else if (line.StartsWith("FW_PORT="))
                {
                    string v = line.Substring(8).Trim();
                    st.FirewallPortOk = v == port.ToString(CultureInfo.InvariantCulture) || v.Split(',').Any(p => p.Trim() == port.ToString(CultureInfo.InvariantCulture));
                }
                else if (line.StartsWith("FW_PROFILES=")) st.FirewallProfiles = line.Substring(12).Trim();
                else if (line.StartsWith("FW_REMOTE=")) st.FirewallRemote = line.Substring(10).Trim();
            }

            bool aclOk; string aclUser;
            ParseUrlAcl(aclBuf, port, out aclOk, out aclUser);
            st.UrlAclOk = aclOk;
            st.UrlAclUser = aclUser;
            st.PublicNetwork = st.NetworkProfile.IndexOf("Public", StringComparison.OrdinalIgnoreCase) >= 0;
            st.ProfileCovered = st.FirewallExists && ProfileMatches(st.FirewallProfiles, st.NetworkProfile);

            if (!st.UrlAclOk) st.Issues.Add("missing URL ACL for http://+:" + port + "/");
            if (!st.FirewallExists) st.Issues.Add("missing firewall rule '" + RuleName + "' (TCP " + port + ")");
            else
            {
                if (!st.FirewallEnabled) st.Issues.Add("firewall rule '" + RuleName + "' is disabled");
                if (!st.FirewallPortOk) st.Issues.Add("firewall rule '" + RuleName + "' does not allow TCP " + port);
                if (!st.ProfileCovered)
                    st.Issues.Add("network is " + st.NetworkProfile + " but firewall rule allows " + (st.FirewallProfiles.Length > 0 ? st.FirewallProfiles : "none") + " only");
            }

            st.OkForLan = st.UrlAclOk && st.FirewallExists && st.FirewallEnabled && st.FirewallPortOk && st.ProfileCovered;
            if (st.OkForLan)
                st.Summary = "LAN ready (ACL ok, firewall TCP " + port + " on " + st.FirewallProfiles + "/" + (st.FirewallRemote.Length > 0 ? st.FirewallRemote : "LocalSubnet") + ")";
            else
                st.Summary = string.Join("; ", st.Issues.ToArray());
            return st;
        }

        public static WebNetStatus Check(int port)
        {
            try
            {
                string ps =
                    // the firewall's COM interface: Get-NetFirewallRule is denied without administrator rights, which looked like a missing rule
                    "function N($p) { if ($p -eq 0x7FFFFFFF) { 'Any' } else { (@('Domain','Private','Public') | Where-Object { $p -band @{Domain=1;Private=2;Public=4}[$_] }) -join ',' } }; " +
                    "'---ACL---'; netsh http show urlacl url=http://+:" + port + "/ 2>&1; '---ENDACL---'; " +
                    "try { $c = New-Object -ComObject HNetCfg.FwPolicy2; 'NET=' + (N $c.CurrentProfileTypes); " +
                    "  $r = @($c.Rules | Where-Object { $_.Name -eq '" + RuleName + "' })[0]; " +
                    "  if ($r) { 'FW_EXISTS=True'; 'FW_ENABLED=' + $r.Enabled; 'FW_PORT=' + $r.LocalPorts; 'FW_PROFILES=' + (N $r.Profiles); 'FW_REMOTE=' + $r.RemoteAddresses } " +
                    "  else { 'FW_EXISTS=False' } } catch { 'FW_ERROR=' + $_.Exception.Message }";
                var psi = new System.Diagnostics.ProcessStartInfo("powershell.exe",
                    "-NoProfile -NonInteractive -Command \"" + ps + "\"")
                { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
                using (var p = System.Diagnostics.Process.Start(psi))
                {
                    if (!p.WaitForExit(15000)) { try { p.Kill(); } catch { } return new WebNetStatus { Checked = false, Port = port, Summary = "network check timed out" }; }
                    return ParseCheckOutput(p.StandardOutput.ReadToEnd(), port);
                }
            }
            catch (Exception ex)
            {
                return new WebNetStatus { Checked = false, Port = port, Summary = "check failed: " + ex.Message };
            }
        }

        public static bool AddAndVerify(int port, string scriptPath, out WebNetStatus after, out string message)
        {
            after = null;
            message = "";
            if (string.IsNullOrEmpty(scriptPath) || !File.Exists(scriptPath))
            {
                message = "Roomfill.ps1 not found for elevated setup";
                after = Check(port);
                return false;
            }
            try
            {
                string args = "-NoProfile -ExecutionPolicy Bypass -File \"" + scriptPath + "\" setup-companion -Port " + port;
                var psi = new System.Diagnostics.ProcessStartInfo("powershell.exe", args)
                { UseShellExecute = true, Verb = "runas", WindowStyle = System.Diagnostics.ProcessWindowStyle.Normal };
                using (var p = System.Diagnostics.Process.Start(psi))
                {
                    if (p == null) { message = "could not launch elevated setup"; after = Check(port); return false; }
                    if (!p.WaitForExit(30000)) { message = "setup still running (check admin window)"; after = Check(port); return false; }
                    after = Check(port);
                    if (after.OkForLan) { message = "firewall + URL ACL verified: " + after.Summary; return true; }
                    message = "setup finished (code " + p.ExitCode + "), still needs: " + after.Summary;
                    return false;
                }
            }
            catch (Exception ex)
            {
                after = Check(port);
                message = "cancelled or failed: " + ex.Message;
                return false;
            }
        }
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
        public bool Paired;
        public WebNetStatus Net;
    }

    /// <summary>What a paired phone app signs in with, so it needs no new QR code after every start. In the user's own profile.</summary>
    public static class PhoneKey
    {
        public static string File { get { return Path.Combine(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Roomfill"), "phone.key"); } }
        public static bool Valid(string k) { return k != null && Regex.IsMatch(k, "^[0-9a-f]{64}$"); }
        public static string Load(string path)
        {
            try { string k = System.IO.File.ReadAllText(path).Trim(); return Valid(k) ? k : null; } catch { return null; }
        }
        public static string LoadOrCreate(string path)
        {
            string k = Load(path); if (k != null) return k;
            byte[] b = new byte[32]; using (var rng = new RNGCryptoServiceProvider()) rng.GetBytes(b);
            k = string.Concat(b.Select(x => x.ToString("x2")).ToArray());
            Directory.CreateDirectory(Path.GetDirectoryName(path)); System.IO.File.WriteAllText(path, k);
            return k;
        }
        public static void Forget(string path) { if (System.IO.File.Exists(path)) System.IO.File.Delete(path); }
    }

    public class WebRouter
    {
        string phoneKey;
        /// <summary>Makes (or reads) the key for POST /api/pair; null = pairing is not offered.</summary>
        public Func<string> NewPhoneKey;
        public bool Paired { get { lock (gate) return phoneKey != null; } }
        public void SetPhoneKey(string k) { lock (gate) phoneKey = PhoneKey.Valid(k) ? k : null; }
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
        RoomProbeController roomProbe;
        AbTestController abTest;

        static readonly string[] AllowedCmds = { "ai", "dsp", "off", "toggle", "surround", "stereo", "output_tv", "night_on", "night_off", "boost_off", "boost_low", "boost_high" };

        public WebRouter(string token)
        {
            if (string.IsNullOrEmpty(token)) throw new ArgumentException("token required");
            Token = token;
        }

        public void AttachSpeakerTest(SpeakerTestController ctrl)
        {
            lock (gate) speakerTest = ctrl;
        }

        public void AttachRoomProbe(RoomProbeController ctrl)
        {
            lock (gate) roomProbe = ctrl;
        }

        public void AttachAbTest(AbTestController ctrl)
        {
            lock (gate) abTest = ctrl;
        }

        /// <summary>Why mode, layout and output may not change now ("" = free).</summary>
        public string TestLock()
        {
            SpeakerTestController st; RoomProbeController rp; AbTestController ab;
            lock (gate) { st = speakerTest; rp = roomProbe; ab = abTest; }
            if (ab != null && ab.Locked) return "blind A/B test is running: stop it first";
            if (rp != null && rp.Locked) return "room check is running: stop it first";
            if (st != null && st.Locked) return "speaker test is running: stop it first";
            return "";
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

        bool Known(string t)
        {
            string k; lock (gate) k = phoneKey;
            return t != null && (ConstantTimeEquals(t, Token) || (k != null && ConstantTimeEquals(t, k)));
        }

        /// <param name="fromQuery">the token to keep as a cookie, when it came in the link</param>
        bool CheckToken(string query, string cookieHeader, string headerToken, out string fromQuery)
        {
            fromQuery = null;
            string qTok = QueryParam(query, "t");
            if (Known(qTok)) { fromQuery = qTok; return true; }
            return Known(CookieValue(cookieHeader, "rf_token")) || (headerToken != null && Known(headerToken.Trim()));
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

        // A seat's name may be in any language; the page leaves quotes and backslashes out.
        static string ParseName(string body)
        {
            var m = Regex.Match(body ?? "", "\"name\"\\s*:\\s*\"([^\"\\\\]*)\"");
            return m.Success ? m.Groups[1].Value : "";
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

        static double? ParseJsonDouble(string body, string key)
        {
            if (string.IsNullOrEmpty(body)) return null;
            var mj = Regex.Match(body, "\"" + Regex.Escape(key) + "\"\\s*:\\s*(-?\\d+(?:\\.\\d+)?)");
            if (mj.Success) { double v; if (double.TryParse(mj.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out v)) return v; }
            return null;
        }

        static bool? ParseJsonBool(string body, string key)
        {
            if (string.IsNullOrEmpty(body)) return null;
            var mj = Regex.Match(body, "\"" + Regex.Escape(key) + "\"\\s*:\\s*(true|false)", RegexOptions.IgnoreCase);
            if (mj.Success) return mj.Groups[1].Value.Equals("true", StringComparison.OrdinalIgnoreCase);
            return null;
        }

        WebResponse HandleRoomProbe(string method, string p, string query, string body, byte[] rawBody, string setCookie, DateTime now)
        {
            RoomProbeController rp;
            lock (gate) rp = roomProbe;
            if (rp == null)
                return new WebResponse { Status = 503, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"room probe unavailable\"}", SetCookie = setCookie };

            if (method == "GET" && p == "/api/room/state")
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = RoomProbeJson.ToJson(rp.Snapshot()), SetCookie = setCookie };

            if (method == "POST" && p == "/api/room/stop")
            {
                rp.Abort("phone");
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = RoomProbeJson.ToJson(rp.Snapshot()), SetCookie = setCookie };
            }

            if (method == "POST" && p == "/api/room/upload")
            {
                if (rawBody == null || rawBody.Length == 0)
                    return new WebResponse { Status = 400, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"empty upload body\"}", SetCookie = setCookie };
                int seat = 0; long offset = 0, total = rawBody.Length;
                int.TryParse(QueryParam(query, "seat") ?? "0", out seat);
                long.TryParse(QueryParam(query, "offset") ?? "0", out offset);
                long.TryParse(QueryParam(query, "total") ?? rawBody.Length.ToString(CultureInfo.InvariantCulture), out total);
                bool done = (QueryParam(query, "done") ?? "0") == "1";
                string err; int code;
                bool ok = rp.HandleUploadChunk(seat, offset, total, done, rawBody, out err, out code);
                if (ok)
                    return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = RoomProbeJson.ToJson(rp.Snapshot()), SetCookie = setCookie };
                return new WebResponse { Status = code, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":" + Json.Esc(err) + "}", SetCookie = setCookie };
            }

            if (method == "POST" && p == "/api/room/mic")
            {
                bool secure = ParseJsonBool(body, "secure") ?? false;
                bool micOk = ParseJsonBool(body, "micOk") ?? false;
                int sr = ParseJsonInt(body, "sampleRate") ?? 0;
                bool procOff = ParseJsonBool(body, "processingOff") ?? false;
                string badFlags = ParseJsonStr(body, "badFlags") ?? "";
                double rmsDb = ParseJsonDouble(body, "rmsDb") ?? -120.0;
                bool clip = ParseJsonBool(body, "clipping") ?? false;
                rp.UpdateMic(secure, micOk, sr, procOff, badFlags, rmsDb, clip);
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":true}", SetCookie = setCookie };
            }

            if (method == "POST" && p == "/api/room/probe/result")
            {
                double noiseDb = ParseJsonDouble(body, "noiseDb") ?? -120.0;
                double probeDb = ParseJsonDouble(body, "probeDb") ?? -120.0;
                double snrDb = ParseJsonDouble(body, "snrDb") ?? 0.0;
                rp.RecordProbeResult(noiseDb, probeDb, snrDb);
                return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = RoomProbeJson.ToJson(rp.Snapshot()), SetCookie = setCookie };
            }

            if (method == "POST" && (p == "/api/room/probe" || p == "/api/room/play" || p == "/api/room/seat" || p == "/api/room/name" || p == "/api/room/remove"))
            {
                if (!AllowCommand(now))
                    return new WebResponse { Status = 429, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"rate limited\"}", SetCookie = setCookie };
                string err = ""; int code = 200; bool ok = true;
                if (p == "/api/room/probe")
                    ok = rp.StartLevelProbe(ParseJsonDouble(body, "levelDb"), "phone", out err, out code);
                else if (p == "/api/room/play")
                {
                    int seat = ParseJsonInt(body, "seat") ?? 1;
                    bool quick = ParseJsonBool(body, "quick") ?? false;
                    ok = rp.StartSeatPlay(seat, quick, "phone", out err, out code, ParseName(body));
                }
                else if (p == "/api/room/seat")
                    ok = rp.UseSeat(ParseJsonInt(body, "seat") ?? -1, "phone", out err, out code);
                else if (p == "/api/room/name") { ok = rp.RenameSeat(ParseJsonInt(body, "seat") ?? 0, ParseName(body), out err); code = ok ? 200 : 404; }
                else if (p == "/api/room/remove") { ok = rp.RemoveSeat(ParseJsonInt(body, "seat") ?? 0, "phone", out err); code = ok ? 200 : 409; }

                string state = RoomProbeJson.ToJson(rp.Snapshot());
                if (ok)
                    return new WebResponse { Status = 200, ContentType = "application/json; charset=utf-8", Body = state, SetCookie = setCookie };
                return new WebResponse { Status = code, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":" + Json.Esc(err) + ",\"state\":" + state + "}", SetCookie = setCookie };
            }

            return new WebResponse { Status = 404, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"not found\"}", SetCookie = setCookie };
        }

        WebResponse HandleAb(string method, string p, string body, string setCookie, DateTime now)
        {
            const string json = "application/json; charset=utf-8";
            AbTestController ab;
            lock (gate) ab = abTest;
            if (ab == null)
                return new WebResponse { Status = 503, ContentType = json, Body = "{\"ok\":false,\"error\":\"blind A/B test unavailable\"}", SetCookie = setCookie };
            if (method == "GET" && p == "/api/ab/state")
                return new WebResponse { ContentType = json, Body = AbJson.ToJson(ab.Snapshot()), SetCookie = setCookie };
            if (method == "POST" && p == "/api/ab/stop")
            {
                ab.Stop("phone");           // never rate-limited
                return new WebResponse { ContentType = json, Body = AbJson.ToJson(ab.Snapshot()), SetCookie = setCookie };
            }
            if (method == "POST" && (p == "/api/ab/start" || p == "/api/ab/listen" || p == "/api/ab/vote"))
            {
                if (!AllowCommand(now))
                    return new WebResponse { Status = 429, ContentType = json, Body = "{\"ok\":false,\"error\":\"rate limited\"}", SetCookie = setCookie };
                if (body != null && body.Length > 4096)
                    return new WebResponse { Status = 413, ContentType = json, Body = "{\"ok\":false,\"error\":\"body too large\"}", SetCookie = setCookie };
                string err; int code;
                bool ok = p == "/api/ab/start" ? ab.Start("phone", out err, out code)
                        : p == "/api/ab/listen" ? ab.Listen(ParseJsonStr(body, "side"), "phone", out err, out code)
                        : ab.Vote(ParseJsonStr(body, "pick"), ParseJsonInt(body, "trial"), "phone", out err, out code);
                string state = AbJson.ToJson(ab.Snapshot());
                return ok ? new WebResponse { ContentType = json, Body = state, SetCookie = setCookie }
                          : new WebResponse { Status = code, ContentType = json, Body = "{\"ok\":false,\"error\":" + Json.Esc(err) + ",\"state\":" + state + "}", SetCookie = setCookie };
            }
            return new WebResponse { Status = 404, ContentType = json, Body = "{\"ok\":false,\"error\":\"not found\"}", SetCookie = setCookie };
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
            return HandleBytes(method, path, query, cookieHeader, headerToken, body, null, remoteIp, now);
        }

        public WebResponse HandleBytes(string method, string path, string query, string cookieHeader, string headerToken, string body, byte[] rawBody, string remoteIp, DateTime now)
        {
            string fromQuery;
            if (!CheckToken(query, cookieHeader, headerToken, out fromQuery))
            {
                return new WebResponse
                {
                    Status = 403,
                    ContentType = path.StartsWith("/api/") ? "application/json; charset=utf-8" : "text/plain; charset=utf-8",
                    Body = path.StartsWith("/api/") ? "{\"ok\":false,\"error\":\"forbidden\"}" : "Forbidden: open the URL shown on the Phone page of the Roomfill window.\n"
                };
            }

            string setCookie = fromQuery != null ? "rf_token=" + fromQuery + "; Path=/; HttpOnly; SameSite=Strict" : null;
            TouchClient(remoteIp, now);

            string p = string.IsNullOrEmpty(path) ? "/" : path;
            if (method == "GET" && (p == "/" || p == "/index.html"))
                return new WebResponse { Status = 200, ContentType = "text/html; charset=utf-8", Body = WebPage.Html, SetCookie = setCookie };
            if (method == "GET" && p == "/favicon.ico")
                return new WebResponse { Status = 204, ContentType = "image/x-icon", Body = "", SetCookie = setCookie };
            if (method == "POST" && p == "/api/pair")
            {
                try
                {
                    if (NewPhoneKey == null) throw new InvalidOperationException("pairing is not available");
                    bool first = !Paired; string k = NewPhoneKey(); SetPhoneKey(k);
                    if (first) lock (gate) eventQueue.Enqueue(Tuple.Create("phone app paired (" + remoteIp + ")", Col.Cyan));
                    return new WebResponse { ContentType = "application/json; charset=utf-8", Body = "{\"ok\":true,\"key\":\"" + k + "\"}" };
                }
                catch (Exception ex) { return new WebResponse { Status = 503, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":" + Json.Esc(ex.Message) + "}" }; }
            }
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
                string held = TestLock();
                if (held.Length > 0)
                    return new WebResponse { Status = 409, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":" + Json.Esc(held) + "}", SetCookie = setCookie };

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
            if (p.StartsWith("/api/room/"))
                return HandleRoomProbe(method, p, query, body, rawBody, setCookie, now);
            if (p.StartsWith("/api/ab/"))
                return HandleAb(method, p, body, setCookie, now);
            if (p == "/api/dialogue")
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
                case "night_on": return "night mode on";
                case "night_off": return "night mode off";
                case "boost_off": return "voices: normal";
                case "boost_low": return "voices +3 dB";
                case "boost_high": return "voices +6 dB";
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
            return BuildState(c, d, events, web, null, null);
        }

        public static string BuildState(Ctx c, Diag d, List<Tuple<string, string, Col>> events, WebInfo web, SpeakerTestSnapshot test)
        {
            return BuildState(c, d, events, web, test, null);
        }

        public static string BuildState(Ctx c, Diag d, List<Tuple<string, string, Col>> events, WebInfo web, SpeakerTestSnapshot test, RoomProbeSnapshot room, bool abActive = false)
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

            sb.Append(",\"roomActive\":").Append(room != null && room.Active ? "true" : "false")
              .Append(",\"roomPhase\":").Append(Esc(room != null ? room.Phase : "idle"));
            RoomProbeJson.Seats(sb, room ?? new RoomProbeSnapshot());
            sb.Append(",\"night\":").Append(Num(c.Night)).Append(",\"boost\":").Append(Num(c.Boost)).Append(",\"nightDb\":").Append(Num(live ? shm.NightDb : 0));
            sb.Append(",\"abActive\":").Append(abActive ? "true" : "false");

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
        public WebNetStatus NetStatus { get; private set; }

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
                RefreshNetStatusAsync();
            }
            else if (error.IndexOf("denied", StringComparison.OrdinalIgnoreCase) >= 0 || error.IndexOf("Access", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                string err2;
                if (TryBind("http://localhost:" + Port + "/", out err2))
                {
                    LocalhostOnly = true;
                    Host = "localhost";
                    Url = "http://localhost:" + Port + "/?t=" + Token;
                    Warning = "localhost only (missing URL ACL: [F] fix firewall/ACL)";
                    error = "";
                    RefreshNetStatusAsync();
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
                try { l.TimeoutManager.EntityBody = l.TimeoutManager.DrainEntityBody = TimeSpan.FromSeconds(10); } catch { }      // a stalled phone must not hold a thread for 2 minutes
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

        public void RefreshNetStatusAsync()
        {
            ThreadPool.QueueUserWorkItem(delegate
            {
                var ns = WebNetSetup.Check(Port);
                NetStatus = ns;
                PublicNetwork = ns.PublicNetwork;
            });
        }

        public void SetNetStatus(WebNetStatus ns)
        {
            NetStatus = ns;
            if (ns != null) PublicNetwork = ns.PublicNetwork;
        }

        DateTime nextHost = DateTime.MinValue; int hostBusy;
        /// <summary>The PC's address can change (sleep, another network): the link and the QR code follow.</summary>
        void FollowAddress()
        {
            if (!Running || LocalhostOnly || DateTime.Now < nextHost || Interlocked.Exchange(ref hostBusy, 1) == 1) return;
            nextHost = DateTime.Now.AddSeconds(15);
            ThreadPool.QueueUserWorkItem(delegate
            {
                try { string ip = DetectLanIp(); if (ip != null && ip != Host) { Host = ip; Url = "http://" + ip + ":" + Port + "/?t=" + Token; } }
                finally { Interlocked.Exchange(ref hostBusy, 0); }
            });
        }

        public WebInfo Info()
        {
            FollowAddress();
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
                PublicNetwork = PublicNetwork,
                Paired = Router.Paired,
                Net = NetStatus
            };
        }

        void AcceptLoop()
        {
            while (!stopping)
            {
                HttpListenerContext ctx;
                var l = listener;
                try { ctx = l.GetContext(); }
                catch
                {
                    // one broken connection must not end the server
                    if (stopping || l == null || !l.IsListening) break;
                    Thread.Sleep(50); continue;
                }
                ThreadPool.QueueUserWorkItem(delegate { Serve(ctx); });
            }
        }

        void Serve(HttpListenerContext ctx)
        {
            try
            {
                var req = ctx.Request;
                string absPath = req.Url.AbsolutePath;
                bool isUpload = req.HttpMethod == "POST" && absPath == "/api/room/upload";
                string body = "";
                byte[] rawBody = null;
                if (req.HasEntityBody)
                {
                    long maxBytes = isUpload ? (2 * 1024 * 1024) : 4096;
                    if (req.ContentLength64 > maxBytes)
                    {
                        Write(ctx.Response, new WebResponse { Status = 413, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"body too large\"}" });
                        return;
                    }
                    if (isUpload)
                    {
                        using (var ms = new MemoryStream())
                        {
                            byte[] buf = new byte[65536];
                            int read;
                            while ((read = req.InputStream.Read(buf, 0, buf.Length)) > 0)
                            {
                                if (ms.Length + read > maxBytes)
                                {
                                    Write(ctx.Response, new WebResponse { Status = 413, ContentType = "application/json; charset=utf-8", Body = "{\"ok\":false,\"error\":\"chunk too large\"}" });
                                    return;
                                }
                                ms.Write(buf, 0, read);
                            }
                            rawBody = ms.ToArray();
                        }
                    }
                    else
                    {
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
                }
                string ip = req.RemoteEndPoint != null ? req.RemoteEndPoint.Address.ToString() : "";
                var res = Router.HandleBytes(
                    req.HttpMethod,
                    absPath,
                    req.Url.Query,
                    req.Headers["Cookie"],
                    req.Headers["X-Roomfill-Token"],
                    body,
                    rawBody,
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
            ".ok .dot{background:var(--green)}.info .dot{background:var(--cyan)}.warn .dot{background:var(--yellow)}.pause .dot{background:var(--yellow)}.halt .dot,.stop .dot{background:var(--red)}" +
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
            ".muted{color:var(--dim);font-size:13px}.hide{display:none!important}" +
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
            ".spk small{display:block;font-weight:500;font-size:11px;color:var(--dim)}.spk.fix{color:var(--cyan)}.spk small.t{color:var(--yellow)}.spk small.d{color:var(--green)}" +
            "input.nm{width:100%;min-height:44px;border-radius:10px;border:1px solid var(--line);background:#0f1318;color:var(--fg);font-family:inherit;font-size:16px;padding:8px 12px;margin:8px 0}" +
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
            "pre.code{background:#0f1318;border:1px solid var(--line);border-radius:8px;padding:10px;overflow-x:auto;font:12px/1.35 ui-monospace,Consolas,monospace;color:var(--fg);margin:8px 0}" +
            ".rtbl{width:100%;border-collapse:collapse;font:12px/1.4 ui-monospace,Consolas,monospace;margin:8px 0}" +
            ".rtbl th,.rtbl td{text-align:right;padding:4px 6px;border-bottom:1px solid #20262e}.rtbl th:first-child,.rtbl td:first-child{text-align:left;color:var(--fg);font-weight:700}.rtbl th{color:var(--dim);font-weight:600}" +
            ".chk{display:flex;align-items:center;gap:6px;font-size:13px;margin:8px 0;color:var(--dim)}" +
            ".stepbox{background:#0f1318;border:1px solid var(--line);border-radius:10px;padding:10px;margin:8px 0}" +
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
            "</nav></header><main><div id='appbar' style='margin-bottom:12px'></div>" +
            "<div id='conn' class='card hide'><div class='head c-red'>Disconnected from RoomfillDash</div><div class='muted'>Retrying automatically. Keep Roomfill open on the PC.</div></div>" +
            "<div id='tban' class='banner hide' onclick=\"openTab('test')\"><span><b>Speaker test running</b></span><span class='c-cyan'>Open &gt;</span></div>" +
            "<div id='rban' class='banner hide' onclick=\"openTab('room')\"><span><b>Room sound probe running</b></span><span class='c-cyan'>Open &gt;</span></div>" +
            "<div id='aban' class='banner hide' onclick=\"openTab('ab')\"><span><b>Blind A/B test running</b></span><span class='c-cyan'>Open &gt;</span></div>" +
            "<section id='t-status'>" +
            "<div class='card'><div class='h'><span>SIGNAL PATH</span><span id='ts'></span></div>" +
            "<div id='head' class='head'>Loading...</div><div id='notes'></div><div id='stages' class='stages'></div></div>" +
            "<div class='card'><div class='h'><span>SEAT</span><span id='s-tag'></span></div><div id='s-body'><div class='muted'>Loading...</div></div><div id='s-msg' class='msg'></div></div>" +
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
            "<div class='card'><div class='h'><span>NIGHT MODE</span><span id='curNight'></span></div>" +
            "<div class='btns'>" +
            "<button id='b-n0' class='btn' onclick=\"send('night_off')\">Off</button>" +
            "<button id='b-n1' class='btn' onclick=\"send('night_on')\">On: tame loud effects</button>" +
            "</div><div class='h' style='margin-top:14px'><span>VOICES</span></div>" +
            "<div class='btns'>" +
            "<button id='b-v0' class='btn wide' onclick=\"send('boost_off')\">Normal</button>" +
            "<button id='b-v1' class='btn' onclick=\"send('boost_low')\">Clearer (+3 dB)</button>" +
            "<button id='b-v2' class='btn' onclick=\"send('boost_high')\">Clearest (+6 dB)</button>" +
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
            "<section id='t-ab' class='hide'><div class='card'><div class='h'><span>BLIND A/B</span><span id='a-tag'></span></div><div id='a-body'><div class='muted'>Loading...</div></div><div id='a-msg' class='msg'></div></div></section>" +
            "<section id='t-room' class='hide'>" +
            "<div class='card'><div class='h'><span>ROOM CHECK (SOUND PROBE)</span><span id='r-tag'></span></div>" +
            "<div id='r-sec' class='hide'></div>" +
            "<div id='r-mic' class='stepbox'></div>" +
            "<div id='r-body'><div class='muted'>Loading room check state...</div></div>" +
            "<div id='r-msg' class='msg'></div></div>" +
            "</section>" +
            "<section id='t-dlg' class='hide'><div class='card'><div class='h'>DIALOGUE</div><p class='muted'>On the PC for now: the Dialogue page of the Roomfill window.</p></div></section>" +
            "</main><script>" +
            "var app=window.RoomfillApp||null,linkTok=(/[?&]t=([0-9a-f]+)/.exec(location.search)||[])[1]||'';" +
            "if(location.search.indexOf('t=')>=0&&history.replaceState)history.replaceState(null,'',location.pathname);" +
            "var $=function(id){return document.getElementById(id)};" +
            "var sevMap={ok:['LIVE','ok'],info:['LIVE','info'],warn:['CHECK','warn'],halt:['HALTED','halt'],pause:['PAUSED','pause'],stop:['STOPPED','stop'],idle:['READY',''],tvoff:['TV OFF','']};" +
            "var curTab='status',testState=null,abState=null,abHtml='',picking=false,lastPickKey='',roomState=null,micCtx=null,micStream=null,micNode=null,micOk=false,micProcOff=false,micBad='',micSr=0,micRmsDb=-120,micClip=false,recActive=false,recChunks=[],recLen=0,roomQuick=false,uploadPct=0,uploadingNow=false;" +
            "function openTab(t){curTab=t;var tabs=document.querySelectorAll('#tabs button');for(var j=0;j<tabs.length;j++)tabs[j].className=tabs[j].getAttribute('data-t')===t?'on':'';var s=document.querySelectorAll('main>section');for(var k=0;k<s.length;k++)s[k].className=s[k].id==='t-'+t?'':'hide';if(t==='test')pollTest();if(t==='ab')pollAb();if(t==='room'){renderMicBox();pollRoom();}updateBanner();}" +
            "var tabs=document.querySelectorAll('#tabs button');for(var i=0;i<tabs.length;i++){tabs[i].onclick=function(){openTab(this.getAttribute('data-t'));};}" +
            "function updateBanner(){var on=testState&&testState.active&&curTab!=='test';$('tban').className=on?'banner':'banner hide';var ron=roomState&&roomState.active&&curTab!=='room';$('rban').className=ron?'banner':'banner hide';$('aban').className=abState&&abState.active&&curTab!=='ab'?'banner':'banner hide';}" +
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
            "$('curMode').textContent=d.mode==='hidden'?'hidden: blind test running':d.mode;$('curLay').textContent='layout '+d.layout;" +
            "$('b-ai').className='btn'+(d.mode==='ai'?' on':'');$('b-ai').disabled=!d.aiInstalled;" +
            "$('b-dsp').className='btn'+(d.mode==='dsp'?' on':'');$('b-off').className='btn'+(d.mode==='off'?' on':'');" +
            "$('b-sur').className='btn'+(d.layout!=='stereo'?' on':'');$('b-ste').className='btn'+(d.layout==='stereo'?' on':'');" +
            "$('b-n0').className='btn'+(!d.night?' on':'');$('b-n1').className='btn'+(d.night?' on':'');$('b-v0').className='btn wide'+(d.boost<0.25?' on':'');$('b-v1').className='btn'+(d.boost>=0.25&&d.boost<0.75?' on':'');$('b-v2').className='btn'+(d.boost>=0.75?' on':'');" +
            "$('curNight').textContent=(d.night||d.boost)&&d.mode==='off'?'waits for the upmix':d.nightDb<-0.5?'holding back '+(-d.nightDb).toFixed(0)+' dB':'';" +
            "renderSeats(d);$('b-tv').disabled=!(d.target&&d.target.active);" +
            "if(d.testActive&&curTab!=='test'){$('tban').className='banner';}else if(!d.testActive){$('tban').className='banner hide';}" +
            "$('aban').className=d.abActive&&curTab!=='ab'?'banner':'banner hide';" +
            "if(d.roomActive&&curTab!=='room'){$('rban').className='banner';}else if(!d.roomActive){$('rban').className='banner hide';}" +
            "}" +
            "function spkNode(name,st){var res='',i;for(i=0;i<(st.results||[]).length;i++)if(st.results[i].expected===name)res=st.results[i].result;var cls='spk';if(st.active&&st.current===name)cls+=' cur'+(st.playing?' play':'');else if(res)cls+=' '+res;return \"<div class='\"+cls+\"'>\"+esc(name)+\"</div>\";}" +
            "function roomHtml(st){var is71=st.layoutCh===8;var h=\"<div class='room'>\";" +
            "h+=\"<div class='rrow'>\"+spkNode('FL',st)+spkNode('C',st)+spkNode('FR',st)+\"</div>\";" +
            "h+=\"<div class='rrow'>\"+spkNode('LFE',st)+\"</div>\";" +
            "if(is71){h+=\"<div class='rrow mid'>\"+spkNode('SL',st)+\"<div class='seat'>YOU</div>\"+spkNode('SR',st)+\"</div>\";h+=\"<div class='rrow'>\"+spkNode('BL',st)+spkNode('BR',st)+\"</div>\";}" +
            "else{h+=\"<div class='rrow'><div class='seat'>YOU</div></div>\";h+=\"<div class='rrow'>\"+spkNode('SL',st)+spkNode('SR',st)+\"</div>\";}" +
            "h+=\"</div>\";return h;}" +
            "function fixNode(n,x){var v=x.fix[n];if(!v)return '';var t=v[0]>-0.05,d=v[1]<0.05;return \"<div class='spk fix'>\"+(n==='LFE'?'SUB':n)+\"<small\"+(t?'':\" class='t'\")+\">\"+(t?'0':v[0].toFixed(1))+\" dB</small><small\"+(d?'':\" class='d'\")+\">\"+(d?'0':'+'+v[1].toFixed(1))+\" ms</small></div>\";}" +
            "function seatMap(x){function r(l){var h='';for(var i=0;i<l.length;i++)h+=l[i]?fixNode(l[i],x):\"<div class='seat'>\"+esc(x.name)+\"</div>\";return \"<div class='rrow'>\"+h+\"</div>\";}var h=\"<div class='room'>\"+r(['FL','C','FR'])+r(['LFE'])+(x.fix.BL?r(['SL','','SR'])+r(['BL','BR']):r([''])+r(['SL','SR']))+\"</div><div class='muted'>\"+esc(x.summary)+\"</div>\";for(var i=0;i<x.notes.length;i++)h+=\"<div class='fix'>\"+esc(x.notes[i])+\"</div>\";return h;}" +
            "var seatHtml='';function renderSeats(d){var l=d.seats||[],a=d.activeSeat,cur=null,h='';$('s-tag').textContent=d.learning?'learning...':'';if(!l.length)h=\"<div class='muted'>No seat measured yet: open the Room check tab.</div>\";" +
            "else{h=\"<div class='btns'><button class='btn\"+(a===0?' on':'')+\"' onclick='useSeat(0)'>Off</button>\";for(var i=0;i<l.length;i++){if(l[i].id===a)cur=l[i];h+=\"<button class='btn\"+(l[i].id===a?' on':'')+\"' onclick='useSeat(\"+l[i].id+\")'\"+(l[i].ok?'':' disabled')+\">\"+esc(l[i].name)+\"</button>\";}h+='</div>';if(a<0)h+=\"<div class='muted' style='margin-top:8px'>Your own room.txt is in use.</div>\";if(cur&&cur.ok)h+=seatMap(cur);}" +
            "if(h!==seatHtml){seatHtml=h;$('s-body').innerHTML=h;}}" +
            "function useSeat(n){$('s-msg').textContent='Switching...';fetch('/api/room/seat',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({seat:n})}).then(function(r){return r.json();}).then(function(j){$('s-msg').textContent=j.ok?'':(j.error||'failed');if(j.seats)renderSeats(j);if(j.phase)renderRoom(j);}).catch(function(){$('s-msg').textContent='Request failed';});}" +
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
            "var tBusy=false;function pollTest(){if(tBusy||document.hidden)return;tBusy=true;fetch('/api/test/state',look()).then(function(r){if(!r.ok)throw new Error(r.status);return r.json();}).then(renderTest).catch(function(){}).then(function(){tBusy=false;});}" +
            "function abPairs(t,l){if(!l||!l.length)return '';var h=\"<div class='stepbox'><div class='h'><span>\"+t+\"</span></div>\";for(var i=0;i<l.length;i++)h+=\"<div class='ev'><b>\"+esc(l[i].text)+\"</b><br>\"+esc(l[i].verdict)+\"</div>\";return h+'</div>';}" +
            "function abSide(st,x){var on=st.side===x,hd=x==='A'?st.heardA:st.heardB;return \"<button class='btn\"+(on?' on':'')+\"' style='min-height:96px;font-size:22px' onclick=\\\"abPost('listen',{side:'\"+x+\"'})\\\">\"+x+\"<div class='muted'>\"+(on?'playing':hd?'heard':'tap to play')+\"</div></button>\";}" +
            "function renderAb(st){abState=st;updateBanner();$('a-tag').textContent=st.active&&st.phase==='trial'?'TRIAL '+(st.index+1)+' OF '+st.total:(st.phase||'').toUpperCase();var h='';" +
            "if(st.active&&st.phase==='trial'){var rdy=st.heardA&&st.heardB,dis=rdy?'':' disabled';" +
            "h+=\"<div class='bar' style='margin:4px 0 12px'><div class='fill c' style='width:\"+(100*st.index/st.total)+\"%'></div></div>\";" +
            "if(st.note)h+=\"<div class='note' style='margin-bottom:8px'>\"+esc(st.note)+\"</div>\";" +
            "h+=\"<div class='btns'>\"+abSide(st,'A')+abSide(st,'B')+\"</div><div class='tsub' style='margin-top:12px'>\"+(rdy?'Which sounds better to you?':'Listen to both, then vote.')+\"</div>\";" +
            "h+=\"<div class='btns'><button class='btn okbtn'\"+dis+\" onclick=\\\"abVote('A')\\\">Prefer A</button><button class='btn okbtn'\"+dis+\" onclick=\\\"abVote('B')\\\">Prefer B</button><button class='btn wide'\"+dis+\" onclick=\\\"abVote('none')\\\">No difference</button><button class='btn wide stopbtn' onclick=\\\"abPost('stop',{})\\\">Stop the test</button></div>\";}" +
            "else if(st.active){h+=\"<div class='tbig'>\"+(st.phase==='matching'?'Matching loudness...':'Preparing...')+\"</div><div class='tsub'>Keep the sound playing. This takes about 20 seconds.</div><div class='bar' style='margin:8px 0 12px'><div class='fill c' style='width:\"+st.matchPct+\"%'></div></div><div class='btns'><button class='btn wide stopbtn' onclick=\\\"abPost('stop',{})\\\">Stop</button></div>\";}" +
            "else{if(st.error)h+=\"<div class='pf err'>\"+esc(st.error)+\"</div>\";" +
            "if((st.reveal||[]).length){h+=\"<div class='tbig'>\"+(st.phase==='done'?'Finished':'Stopped early')+\"</div><div class='tsub'>\"+esc(st.summary)+\"</div>\"+abPairs('THIS TEST',st.results)+abPairs('ALL TESTS SO FAR',st.allTime)+\"<div class='stepbox'><div class='h'><span>WHAT A AND B WERE</span></div>\";" +
            "for(var i=0;i<st.reveal.length;i++){var v=st.reveal[i];h+=\"<div class='ev'>\"+(i+1)+'. '+(v.pick==='A'?'<b>A '+esc(v.a)+'</b>':'A '+esc(v.a))+' / '+(v.pick==='B'?'<b>B '+esc(v.b)+'</b>':'B '+esc(v.b))+(v.counted?(v.pick==='none'?' (no difference)':''):' (not counted)')+\"</div>\";}h+='</div>';}" +
            "else h+=\"<p class='muted'>Which do you really prefer: the original stereo, the upmix, or the upmix with AI? Play something in stereo; Roomfill makes them equally loud and hides them behind A and B. About 5 minutes.</p>\";" +
            "if(st.preflightOk)h+=\"<div class='pf ok'>Ready: \"+esc(st.app)+\" is playing on the TV.</div>\";else for(var i=0;i<(st.preflightIssues||[]).length;i++)h+=\"<div class='pf err'>- \"+esc(st.preflightIssues[i])+\"</div>\";" +
            "h+=\"<div class='btns' style='margin-top:10px'><button class='btn wide okbtn' onclick=\\\"abPost('start',{})\\\"\"+(st.preflightOk?'':' disabled')+\">Start blind test</button></div>\";}" +
            "if(h!==abHtml){abHtml=h;$('a-body').innerHTML=h;}}" +
            "function abPost(a,d){$('a-msg').textContent='';fetch('/api/ab/'+a,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(d)}).then(function(r){return r.json().then(function(j){if(j.phase)renderAb(j);else if(j.state)renderAb(j.state);if(!j.ok)$('a-msg').textContent=j.error||('Error '+r.status);});}).catch(function(){$('a-msg').textContent='Request failed';});}" +
            "function abVote(p){if(abState)abPost('vote',{pick:p,trial:abState.index});}" +
            "var aBusy=false;function pollAb(){if(aBusy||document.hidden)return;aBusy=true;fetch('/api/ab/state',look()).then(function(r){if(!r.ok)throw new Error(r.status);return r.json();}).then(renderAb).catch(function(){}).then(function(){aBusy=false;});}" +
            "function appLink(){return linkTok&&!app&&/Android/.test(navigator.userAgent)?\"<a class='btn wide' style='display:block;text-align:center;text-decoration:none' href='roomfill://\"+esc(location.host)+\"/?t=\"+linkTok+\"'>Open in the Roomfill app</a>\":'';}" +
            "$('appbar').innerHTML=appLink();if(!$('appbar').innerHTML)$('appbar').className='hide';" +
            "function look(){return {cache:'no-store',signal:window.AbortSignal&&AbortSignal.timeout?AbortSignal.timeout(4000):undefined};}" +
            "function hasMicApi(){return !!app||!!(window.isSecureContext&&navigator.mediaDevices&&navigator.mediaDevices.getUserMedia);}" +
            "function copyTxt(s){if(navigator.clipboard&&navigator.clipboard.writeText)navigator.clipboard.writeText(s);}" +
            "function renderMicBox(){" +
            "var sec=$('r-sec'),mb=$('r-mic');if(!sec||!mb)return;" +
            "if(!hasMicApi()){sec.className='stepbox';sec.innerHTML=\"<div class='pf err'>Microphone blocked: a browser only gives it to secure pages.</div><div class='muted' style='margin:4px 0'>Use the Roomfill app for Android (scan the code again if the button is missing):</div>\"+appLink()+\"<div class='muted' style='margin:12px 0 4px'>Or, in Chrome, open:</div><div class='mono'>chrome://flags/#unsafely-treat-insecure-origin-as-secure</div><div class='muted' style='margin:4px 0'>Add this origin, set Enabled, and relaunch Chrome:</div><div class='mono' style='color:#4fd1e8'>\"+esc(location.origin)+\"</div><div class='btns' style='margin-top:8px'><button class='btn wide' onclick=\\\"copyTxt('\"+esc(location.origin)+\"')\\\">Copy origin</button></div>\";}" +
            "else{sec.className='hide';}" +
            "var h=\"<div class='h'><span>1. PHONE MICROPHONE</span><span>\"+(micOk?(micProcOff?'RAW READY':'BLOCKED'):'OFF')+\"</span></div>\";" +
            "if(!micOk){h+=\"<div class='muted'>Requests raw mono PCM (48 kHz) with echo cancellation, noise suppression, and AGC disabled.</div><div class='btns' style='margin-top:8px'><button class='btn wide okbtn' onclick='enableMic()'\"+(hasMicApi()?'':' disabled')+\">Enable mic &amp; check</button></div>\";}" +
            "else if(!micProcOff){h+=\"<div class='pf err'>Refused: browser kept audio processing ON: \"+esc(micBad)+\". Disable processing or try Chrome on Android.</div><div class='btns' style='margin-top:8px'><button class='btn wide' onclick='disableMic()'>Release mic</button></div>\";}" +
            "else{h+=meter('mic',micRmsDb,micClip?'r':(micRmsDb>-12?'y':''));h+=\"<div class='pf ok'>Raw mic active (\"+micSr+\" Hz, EC/NS/AGC off)\"+(micClip?' - CLIPPING!':'')+\"</div>\";}" +
            "mb.innerHTML=h;}" +
            "function postMic(){fetch('/api/room/mic',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({secure:hasMicApi(),micOk:micOk,sampleRate:micSr,processingOff:micProcOff,badFlags:micBad,rmsDb:Math.round(micRmsDb*10)/10,clipping:micClip})}).catch(function(){});}" +
            "function disableMic(){if(app)app.micStop();if(micStream){var tr=micStream.getTracks();for(var i=0;i<tr.length;i++)tr[i].stop();micStream=null;}if(micNode){try{micNode.disconnect();}catch(e){}micNode=null;}if(micCtx){try{micCtx.close();}catch(e){}micCtx=null;}micOk=false;micProcOff=false;micBad='';micRmsDb=-120;renderMicBox();postMic();}" +
            "function enableMic(){$('r-msg').textContent='';if(!hasMicApi()){renderMicBox();return;}if(app){app.micStart();return;}navigator.mediaDevices.getUserMedia({audio:{echoCancellation:false,noiseSuppression:false,autoGainControl:false,channelCount:1,sampleRate:48000}}).then(function(stream){" +
            "micStream=stream;var tr=stream.getAudioTracks()[0],ts=tr&&tr.getSettings?tr.getSettings():{};var bad=[];" +
            "if(ts.echoCancellation===true)bad.push('echoCancellation');if(ts.noiseSuppression===true)bad.push('noiseSuppression');if(ts.autoGainControl===true)bad.push('autoGainControl');" +
            "micOk=true;micBad=bad.join(', ');micProcOff=bad.length===0;micSr=ts.sampleRate||48000;" +
            "if(!micProcOff){renderMicBox();postMic();return;}" +
            "var AC=window.AudioContext||window.webkitAudioContext;micCtx=new AC({sampleRate:48000});micSr=micCtx.sampleRate;" +
            "var code=\"class PcmCap extends AudioWorkletProcessor{process(ins){var x=ins[0];if(x&&x[0]&&x[0].length)this.port.postMessage(x[0].slice(0));return true;}}registerProcessor('pcm-cap',PcmCap);\";" +
            "var url=URL.createObjectURL(new Blob([code],{type:'application/javascript'}));" +
            "return micCtx.audioWorklet.addModule(url).then(function(){URL.revokeObjectURL(url);var src=micCtx.createMediaStreamSource(stream);micNode=new AudioWorkletNode(micCtx,'pcm-cap');" +
            "micNode.port.onmessage=function(ev){micFrame(ev.data);};" +
            "src.connect(micNode);renderMicBox();postMic();});" +
            "}).catch(function(e){$('r-msg').textContent='Mic error: '+(e&&e.message?e.message:e);renderMicBox();});}" +
            // the Android app records by itself and calls these three
            "window.rfMicOn=function(sr,raw,why){micOk=true;micSr=sr;micProcOff=!!raw;micBad=why||'';renderMicBox();postMic();};" +
            "window.rfMicPcm=function(b){var s=atob(b),u=new Uint8Array(s.length);for(var i=0;i<s.length;i++)u[i]=s.charCodeAt(i);micFrame(new Float32Array(u.buffer));};" +
            "window.rfMicOff=function(why){var cut=recActive;micOk=false;micProcOff=false;micRmsDb=-120;renderMicBox();postMic();if(cut){stopCap();if(roomState&&roomState.active)roomPost('/api/room/stop',{});}if(why)$('r-msg').textContent=why;};" +
            "function micFrame(a){var sq=0,pk=0;for(var i=0;i<a.length;i++){var v=a[i];sq+=v*v;var av=v<0?-v:v;if(av>pk)pk=av;}var rms=Math.sqrt(sq/Math.max(1,a.length));micRmsDb=rms<=1e-6?-120:20*Math.log(rms)/Math.LN10;micClip=pk>=0.98;if(recActive){recChunks.push(a);recLen+=a.length;}}" +
            "function startCap(){recChunks=[];recLen=0;recActive=true;}" +
            "function stopCap(){recActive=false;var out=new Float32Array(recLen),off=0;for(var i=0;i<recChunks.length;i++){out.set(recChunks[i],off);off+=recChunks[i].length;}recChunks=[];recLen=0;return out;}" +
            "function capRmsDb(arr){if(!arr||!arr.length)return -120;var sq=0;for(var i=0;i<arr.length;i++)sq+=arr[i]*arr[i];var rms=Math.sqrt(sq/arr.length);return rms<=1e-6?-120:20*Math.log(rms)/Math.LN10;}" +
            "function buildWavFloat32(samples,sr){var dataLen=samples.length*4,buf=new ArrayBuffer(44+dataLen),dv=new DataView(buf);" +
            "function ws(o,s){for(var i=0;i<s.length;i++)dv.setUint8(o+i,s.charCodeAt(i));}" +
            "ws(0,'RIFF');dv.setUint32(4,36+dataLen,true);ws(8,'WAVE');ws(12,'fmt ');dv.setUint32(16,16,true);dv.setUint16(20,3,true);dv.setUint16(22,1,true);dv.setUint32(24,sr,true);dv.setUint32(28,sr*4,true);dv.setUint16(32,4,true);dv.setUint16(34,32,true);ws(36,'data');dv.setUint32(40,dataLen,true);" +
            "var f32=new Float32Array(buf,44);f32.set(samples);return new Uint8Array(buf);}" +
            "function uploadWav(seat,bytes){uploadingNow=true;uploadPct=0;var chunk=524288,off=0,total=bytes.length;" +
            "function next(){var end=Math.min(total,off+chunk),done=end>=total?1:0,slice=bytes.slice(off,end);" +
            "return fetch('/api/room/upload?seat='+seat+'&offset='+off+'&total='+total+'&done='+done,{method:'POST',headers:{'Content-Type':'application/octet-stream'},body:slice}).then(function(r){return r.json();}).then(function(j){" +
            "if(!j.ok)throw new Error(j.error||'upload failed');off=end;uploadPct=Math.round(off*100/Math.max(1,total));renderRoom(j);if(done){uploadingNow=false;$('r-msg').textContent='Seat '+seat+' uploaded.';return;}return next();});}" +
            "return next().catch(function(e){uploadingNow=false;$('r-msg').textContent='Upload error: '+e.message;});}" +
            "function bandDb(a,sr,pct){if(!a||!a.length)return -120;var y=Float64Array.from(a);function bq(f,hp){var w=2*Math.PI*f/sr,q=Math.sin(w)/1.41421356,k=Math.cos(w),n=1+q,b1=hp?-(1+k):1-k,b0=Math.abs(b1)/2,x1=0,x2=0,y1=0,y2=0;for(var i=0;i<y.length;i++){var x=y[i],v=(b0*x+b1*x1+b0*x2+2*k*y1-(1-q)*y2)/n;x2=x1;x1=x;y2=y1;y1=v;y[i]=v;}}" +
            "bq(300,1);bq(300,1);bq(8000,0);var w=Math.round(sr/10),r=[];for(var i=w;i+w<=y.length;i+=w){var sq=0;for(var j=i;j<i+w;j++)sq+=y[j]*y[j];r.push(10*Math.log(sq/w+1e-12)/Math.LN10);}if(!r.length)return -120;r.sort(function(p,q){return p-q;});return r[Math.min(r.length-1,Math.floor(r.length*pct))];}" +
            "function runLevelProbe(levelDb){if(!micOk||!micProcOff){$('r-msg').textContent='Enable raw mic first.';return;}" +
            "$('r-msg').textContent='Measuring room noise floor (1 s)...';startCap();" +
            "setTimeout(function(){var noiseArr=stopCap(),nDb=bandDb(noiseArr,micSr,0.5);$('r-msg').textContent='Playing level probe at '+levelDb+' dBFS...';startCap();" +
            "fetch('/api/room/probe',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({levelDb:levelDb})}).then(function(r){return r.json();}).then(function(j){" +
            "if(!j.ok){stopCap();$('r-msg').textContent='Error: '+(j.error||'probe failed');if(j.state)renderRoom(j.state);return;}" +
            "renderRoom(j);setTimeout(function(){var pArr=stopCap(),pDb=bandDb(pArr,micSr,0.8),snr=pDb-nDb;" +
            "fetch('/api/room/probe/result',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({noiseDb:Math.round(nDb*10)/10,probeDb:Math.round(pDb*10)/10,snrDb:Math.round(snr*10)/10})}).then(function(r){return r.json();}).then(function(st){renderRoom(st);if(st.probeResult&&!st.probeResult.ok&&levelDb<-12&&!st.active){runLevelProbe(Math.min(-12,levelDb+6));return;}$('r-msg').textContent=(st.probeResult&&st.probeResult.ok)?'Loud enough. Now start the seat.':'Still too quiet: turn the soundbar up and run the probe again.';}).catch(function(){$('r-msg').textContent='Probe request failed';});},3200);" +
            "}).catch(function(){stopCap();$('r-msg').textContent='Probe request failed';});},1000);}" +
            "function runSeatSweep(seat,name){if(!micOk||!micProcOff){$('r-msg').textContent='Enable raw mic first.';return;}" +
            "$('r-msg').textContent='Starting seat '+seat+' sweep - keep phone still...';startCap();" +
            "fetch('/api/room/play',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({seat:seat,quick:roomQuick,name:clean(name)})}).then(function(r){return r.json();}).then(function(j){" +
            "if(!j.ok){stopCap();$('r-msg').textContent='Error: '+(j.error||'play failed');if(j.state)renderRoom(j.state);return;}" +
            "renderRoom(j);var waitTimer=setInterval(function(){fetch('/api/room/state',look()).then(function(r){return r.json();}).then(function(st){renderRoom(st);" +
            "if(st.phase==='aborted'||st.phase==='error'){clearInterval(waitTimer);stopCap();$('r-msg').textContent='Stopped: '+(st.error||st.phase);return;}" +
            "if(!st.playing&&(st.phase==='uploading'||st.phase==='ready')){clearInterval(waitTimer);$('r-msg').textContent='Capturing decay tail...';setTimeout(function(){var raw=stopCap(),wav=buildWavFloat32(raw,micSr);$('r-msg').textContent='Uploading seat '+seat+' ('+Math.round(wav.length/1024)+' KB)...';uploadWav(seat,wav);},600);}" +
            "});},350);" +
            "}).catch(function(){stopCap();$('r-msg').textContent='Play request failed';});}" +
            "function roomPost(url,payload){$('r-msg').textContent='';fetch(url,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(payload||{})}).then(function(r){return r.json();}).then(function(j){if(j&&j.phase)renderRoom(j);else if(j&&j.state)renderRoom(j.state);if(!j.ok)$('r-msg').textContent='Error: '+(j.error||'failed');}).catch(function(){$('r-msg').textContent='Request failed';});}" +
            "function renderRoom(st){roomState=st;updateBanner();$('r-tag').textContent=(st.phase||'idle').toUpperCase();var b=$('r-body'),h='';" +
            "if(st.error)h+=\"<div class='pf err'>\"+esc(st.error)+\"</div>\";" +
            "if(!st.preflightOk){for(var i=0;i<(st.preflightIssues||[]).length;i++)h+=\"<div class='pf err'>- \"+esc(st.preflightIssues[i])+\"</div>\";}" +
            "else{h+=\"<div class='pf ok'>PC ready: \"+st.layoutCh+\" ch (\"+esc(st.mask)+\"), TV default, no active app audio.</div>\";}" +
            "var nextLvl=Math.min(-12,(st.probeLevelDb||-40)+6);" +
            "h+=\"<div class='stepbox'><div class='h'><span>2. LEVEL PROBE</span><span>\"+esc(st.probeLevelDb)+' dBFS'+\"</span></div>\";" +
            "h+=\"<div class='muted'>Put the phone where your head is, screen up, do not hold it.</div>\";" +
            "if(st.probeResult){h+=\"<div class='pf \"+(st.probeResult.ok?'ok':'err')+\"'>Noise \"+st.probeResult.noiseDb.toFixed(1)+\" dB, probe \"+st.probeResult.probeDb.toFixed(1)+\" dB, SNR \"+st.probeResult.snrDb.toFixed(1)+\" dB \"+(st.probeResult.ok?'(loud enough)':'(too quiet)')+\"</div>\";}" +
            "h+=\"<div class='btns' style='margin-top:8px'><button class='btn' onclick='runLevelProbe(\"+(st.probeLevelDb||-40)+\")'\"+((st.preflightOk&&micProcOff&&!st.active)?'':' disabled')+\">Run probe</button>\"+" +
            "\"<button class='btn warnbtn' onclick='runLevelProbe(\"+nextLvl+\")'\"+((st.preflightOk&&micProcOff&&!st.active&&(st.probeLevelDb||-40)<-12)?'':' disabled')+\">Step +6 dB</button></div></div>\";" +
            "h+=\"<div class='stepbox'><div class='h'><span>3. MEASURE A SEAT</span></div>\";" +
            "var can=(st.preflightOk&&micProcOff&&!st.active&&st.probeResult&&(st.probeResult.ok||st.probeLevelDb>=-12))?'':' disabled',sl=st.seats||[];" +
            "if(st.playing){h+=\"<div class='tbig'>Measuring \"+esc(seatName(st))+\" (\"+esc(st.activeChannel)+\")</div><div class='bar' style='margin:8px 0'><div class='fill c' style='width:\"+(st.progressPct||0)+\"%'></div></div><div class='btns'><button class='btn wide stopbtn' onclick=\\\"roomPost('/api/room/stop',{})\\\">Stop</button></div>\";}" +
            "else if(uploadingNow){h+=\"<div class='tsub'>Sending the recording: \"+uploadPct+\"%</div><div class='bar'><div class='fill' style='width:\"+uploadPct+\"%'></div></div>\";}" +
            "else{if(!st.probeResult)h+=\"<div class='muted'>Run the level probe first.</div>\";h+=\"<label class='chk'><input type='checkbox' \"+(roomQuick?'checked ':'')+\"onchange='roomQuick=this.checked'> Quick sweep (~30 s, less exact)</label>\";" +
            "if(sl.length<9)h+=\"<input class='nm' maxlength='16' placeholder='Name of a new seat' value='\"+escA(newSeat)+\"' oninput='newSeat=this.value'><div class='btns'><button class='btn wide okbtn' onclick='runSeatSweep(\"+st.currentSeat+\",newSeat)'\"+can+\">Measure this new seat</button></div>\";}h+='</div>';" +
            "if(sl.length){h+=\"<div class='stepbox'><div class='h'><span>SAVED SEATS</span><span>\"+(st.learning?'learning...':'')+\"</span></div>\";for(var i=0;i<sl.length;i++){var x=sl[i],on=x.id===st.activeSeat;h+=\"<div style='padding:8px 0;border-top:1px solid #20262e'><b>\"+esc(x.name)+\"</b> <span class='\"+(on?'c-green':'muted')+\"'>\"+(on?'in use':esc(x.measured))+\"</span><div class='\"+(x.ok?'muted':'c-red')+\"'>\"+esc(x.ok?x.summary:x.error)+\"</div>\";" +
            "if(editSeat===x.id)h+=\"<input class='nm' maxlength='16' value='\"+escA(editName)+\"' oninput='editName=this.value'><div class='btns'><button class='btn okbtn' onclick='saveName()'>Save name</button><button class='btn' onclick='done();again()'>Cancel</button><button class='btn wide badbtn' onclick='dropSeat()'>Remove from the list</button></div>\";" +
            "else h+=\"<div class='btns' style='margin-top:8px'><button class='btn\"+(on?' on':'')+\"' onclick='useSeat(\"+(on?0:x.id)+\")'\"+(x.ok?'':' disabled')+\">\"+(on?'Turn off':'Use')+\"</button><button class='btn' onclick='editIt(\"+x.id+\")'>Rename</button><button class='btn wide' onclick='runSeatSweep(\"+x.id+\")'\"+can+\">Measure again</button></div>\";h+='</div>';}h+='</div>';}" +
            "if(h!==roomHtml_){var ae=document.activeElement;if(ae&&ae.className==='nm'&&b.contains(ae))return;roomHtml_=h;b.innerHTML=h;}}" +
            "var newSeat='',editSeat=0,editName='',roomHtml_='';function escA(s){return esc(s).replace(/'/g,'&#39;').replace(/\"/g,'&quot;');}function done(){var e=document.activeElement;if(e&&e.blur)e.blur();editSeat=0;}function again(){roomHtml_='';if(roomState)renderRoom(roomState);}" +
            "function seatName(st){for(var i=0;i<st.seats.length;i++)if(st.seats[i].id===st.currentSeat)return st.seats[i].name;return newSeat||('Seat '+st.currentSeat);}" +
            "function editIt(n){editSeat=n;for(var i=0;i<roomState.seats.length;i++)if(roomState.seats[i].id===n)editName=roomState.seats[i].name;again();}" +
            "function clean(s){return String(s||'').replace(/[\"\\\\]/g,'').trim();}function saveName(){var n=editSeat;done();roomPost('/api/room/name',{seat:n,name:clean(editName)});}function dropSeat(){var n=editSeat;done();roomPost('/api/room/remove',{seat:n});}" +
            "var rBusy=false;function pollRoom(){if(rBusy||document.hidden)return;rBusy=true;fetch('/api/room/state',look()).then(function(r){if(!r.ok)throw new Error(r.status);return r.json();}).then(renderRoom).catch(function(){}).then(function(){rBusy=false;});}" +
            "function send(cmd){$('msg').textContent='Sending '+cmd+'...';fetch('/api/cmd',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({cmd:cmd})}).then(function(r){return r.json().then(function(j){$('msg').textContent=j.ok?('Sent: '+cmd):('Error: '+(j.error||r.status));poll();});}).catch(function(e){$('msg').textContent='Request failed';});}" +
            "var busy=false;function poll(){if(busy||document.hidden)return;busy=true;fetch('/api/state',look()).then(function(r){if(!r.ok)throw new Error(r.status);return r.json();}).then(render).catch(function(){$('conn').className='card';}).then(function(){busy=false;});}" +
            "poll();setInterval(poll,500);setInterval(function(){if(curTab==='test'||(testState&&testState.active))pollTest();if(curTab==='ab'||(abState&&abState.active))pollAb();if(curTab==='room'||(roomState&&roomState.active)){if(micOk&&micProcOff){renderMicBox();postMic();}if(!uploadingNow)pollRoom();}},350);" +
            "document.addEventListener('visibilitychange',function(){if(!document.hidden){poll();if(curTab==='test')pollTest();if(curTab==='ab')pollAb();if(curTab==='room')pollRoom();}});" +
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

            // 8b. the phone app: pair once, then its own key works, also after a restart, until it is forgotten
            string kf = Path.Combine(Path.GetTempPath(), "rfkey" + Guid.NewGuid().ToString("N"), "phone.key");
            try
            {
                Check("pair: not offered -> 503", r.Handle("POST", "/api/pair", "", null, r.Token, "", "10.0.0.20", t0.AddSeconds(2.31)).Status == 503, ref fail);
                r.NewPhoneKey = delegate { return PhoneKey.LoadOrCreate(kf); };
                Check("pair: needs the link's token", r.Handle("POST", "/api/pair", "", null, "x", "", "10.0.0.20", t0.AddSeconds(2.31)).Status == 403 && !System.IO.File.Exists(kf), ref fail);
                res = r.Handle("POST", "/api/pair", "", null, r.Token, "", "10.0.0.20", t0.AddSeconds(2.32));
                string pk = PhoneKey.Load(kf);
                Check("pair: hands out the saved key", res.Status == 200 && pk != null && res.Body.Contains(pk) && r.Paired, ref fail);
                Check("pair: pairing again gives the same key", r.Handle("POST", "/api/pair", "", null, r.Token, "", "10.0.0.20", t0.AddSeconds(2.33)).Body.Contains(pk), ref fail);
                var r2 = new WebRouter("ffffffffffffffffffffffffffffffff"); r2.SetPhoneKey(PhoneKey.Load(kf));
                res = r2.Handle("GET", "/", "?t=" + pk, null, null, "", "10.0.0.20", t0);
                Check("pair: works after a restart and stays in the cookie", res.Status == 200 && res.SetCookie.Contains("rf_token=" + pk) && r2.Handle("GET", "/api/state", "", "rf_token=" + pk, null, "", "10.0.0.20", t0).Status == 200, ref fail);
                PhoneKey.Forget(kf); r2.SetPhoneKey(PhoneKey.Load(kf));
                Check("pair: forgotten -> 403", r2.Handle("GET", "/api/state", "", "rf_token=" + pk, null, "", "10.0.0.20", t0).Status == 403 && !r2.Paired, ref fail);
                r.NewPhoneKey = null; r.SetPhoneKey(null);
            }
            finally { try { Directory.Delete(Path.GetDirectoryName(kf), true); } catch { } }

            // 9. Placeholder routes -> 501 (behind auth); unattached /api/test/* & /api/room/* -> 503 / 403
            res = r.Handle("GET", "/api/dialogue", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: hidden banners stay hidden", WebPage.Html.Contains(".hide{display:none!important}"), ref fail);
            Check("web: placeholder /api/dialogue -> 501", res.Status == 501, ref fail);
            res = r.Handle("POST", "/api/test/start", "", null, null, "{}", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: /api/test/start without token -> 403", res.Status == 403, ref fail);
            res = r.Handle("GET", "/api/test/state", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: unattached /api/test/state -> 503", res.Status == 503, ref fail);
            res = r.Handle("GET", "/api/room/state", "", null, null, "", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: /api/room/state without token -> 403", res.Status == 403, ref fail);
            res = r.Handle("GET", "/api/room/state", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(2.4));
            Check("web: unattached /api/room/state -> 503", res.Status == 503, ref fail);

            // 9c. Attached room probe endpoints
            var rpTv = new Endpoint { Id = "tv", Name = "INSIGNIA-TV", Desc = "INSIGNIA-TV", FormFactor = 9, Active = true };
            var rpAu = new Snap { Default = rpTv, Target = rpTv, TargetCount = 1 };
            var rpCtx = new Ctx { Au = rpAu, K = new KeeperInfo { Format = "5.1 (0x60F) 48000 Hz", Present = true, Hooked = true, HookKnown = true }, Mode = "off" };
            var rpCtrl = new RoomProbeController(delegate { return rpCtx; }, delegate(string m) { return true; }, null, new NullSpeakerPlayer(), "", delegate { return ""; });
            r.AttachRoomProbe(rpCtrl);
            res = r.Handle("GET", "/api/room/state", "", "rf_token=" + r.Token, null, "", "10.0.0.20", t0.AddSeconds(2.45));
            Check("web: /api/room/state returns idle json", res.Status == 200 && res.Body.Contains("\"phase\":\"idle\"") && res.Body.Contains("\"preflightOk\":true"), ref fail);
            res = r.Handle("POST", "/api/room/mic", "", "rf_token=" + r.Token, null, "{\"secure\":true,\"micOk\":true,\"sampleRate\":48000,\"processingOff\":true,\"rmsDb\":-48.5,\"clipping\":false}", "10.0.0.20", t0.AddSeconds(2.46));
            Check("web: /api/room/mic accepts status", res.Status == 200 && rpCtrl.Snapshot().Mic.ProcessingOff, ref fail);
            res = r.Handle("POST", "/api/room/stop", "", "rf_token=" + r.Token, null, "{}", "10.0.0.20", t0.AddSeconds(2.47));
            Check("web: /api/room/stop responds 200", res.Status == 200, ref fail);
            r.AttachRoomProbe(null);

            // 9d. WebNetSetup parser & evaluator checks
            var nsOk = WebNetSetup.ParseCheckOutput("NET=Private\n---ACL---\nReserved URL : http://+:47621/\nUser: DESKTOP\\user\n---ENDACL---\nFW_EXISTS=True\nFW_ENABLED=True\nFW_PORT=47621\nFW_PROFILES=Private\nFW_REMOTE=LocalSubnet\n", 47621);
            Check("net: Private + ACL + rule -> OkForLan", nsOk.OkForLan && nsOk.UrlAclOk && nsOk.ProfileCovered, ref fail);
            var nsPubBlocked = WebNetSetup.ParseCheckOutput("NET=Public\n---ACL---\nReserved URL : http://+:47621/\nUser: DESKTOP\\user\n---ENDACL---\nFW_EXISTS=True\nFW_ENABLED=True\nFW_PORT=47621\nFW_PROFILES=Private\nFW_REMOTE=LocalSubnet\n", 47621);
            Check("net: Public + Private-only rule -> blocked", !nsPubBlocked.OkForLan && nsPubBlocked.PublicNetwork && !nsPubBlocked.ProfileCovered, ref fail);
            var nsPubOk = WebNetSetup.ParseCheckOutput("NET=Public\n---ACL---\nReserved URL : http://+:47621/\nUser: DESKTOP\\user\n---ENDACL---\nFW_EXISTS=True\nFW_ENABLED=True\nFW_PORT=47621\nFW_PROFILES=Private,Public\nFW_REMOTE=LocalSubnet\n", 47621);
            Check("net: Public + Private,Public rule -> OkForLan", nsPubOk.OkForLan && nsPubOk.ProfileCovered, ref fail);
            var nsMissing = WebNetSetup.ParseCheckOutput("NET=Private\n---ACL---\nURL Reservations:\n---ENDACL---\nFW_EXISTS=False\n", 47621);
            Check("net: missing ACL + rule -> issues listed", !nsMissing.OkForLan && !nsMissing.UrlAclOk && !nsMissing.FirewallExists && nsMissing.Issues.Count == 2, ref fail);
            var nsAny = WebNetSetup.ParseCheckOutput("---ACL---\nReserved URL : http://+:47621/\nUser: DESKTOP\\user\n---ENDACL---\nNET=Private,Public\nFW_EXISTS=True\nFW_ENABLED=True\nFW_PORT=47621\nFW_PROFILES=Any\nFW_REMOTE=LocalSubnet\n", 47621);
            Check("net: two networks, rule for any -> OkForLan", nsAny.OkForLan, ref fail);
            Check("net: two networks, rule for one -> not covered", !WebNetSetup.ProfileMatches("Private", "Private,Public") && WebNetSetup.ProfileMatches("Private,Public", "Private,Public"), ref fail);
            var nsDenied = WebNetSetup.ParseCheckOutput("---ACL---\n---ENDACL---\nFW_ERROR=Access is denied\n", 47621);
            Check("net: an unreadable firewall is unknown, not missing", !nsDenied.Checked && nsDenied.Issues.Count == 0 && nsDenied.Summary.Contains("denied"), ref fail);
            var nsLive = WebNetSetup.Check(47621);
            Check("net: this PC's firewall can be read (" + nsLive.NetworkProfile + ")", nsLive.Checked, ref fail);
            var nsWrongPort = WebNetSetup.ParseCheckOutput("NET=Private\n---ACL---\nReserved URL : http://+:47621/\nUser: DESKTOP\\user\n---ENDACL---\nFW_EXISTS=True\nFW_ENABLED=True\nFW_PORT=12345\nFW_PROFILES=Private\nFW_REMOTE=LocalSubnet\n", 47621);
            Check("net: wrong port -> blocked", !nsWrongPort.OkForLan && !nsWrongPort.FirewallPortOk, ref fail);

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
            res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, "{\"cmd\":\"dsp\"}", "10.0.0.20", t0.AddSeconds(3.1));
            Check("web: mode change during a test -> 409", res.Status == 409 && r.DequeueCommand() == null, ref fail);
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

            while (r.DequeueCommand() != null) { }
            int fine = 0; foreach (string nc in new[] { "night_on", "night_off", "boost_off", "boost_low", "boost_high" }) { res = r.Handle("POST", "/api/cmd", "", "rf_token=" + r.Token, null, "{\"cmd\":\"" + nc + "\"}", "10.0.0.20", t0.AddSeconds(100 + 2 * fine)); var nq = r.DequeueCommand(); if (res.Status == 200 && nq != null && nq.Item1 == nc) fine++; }
            Check("web: night mode and voices commands queued", fine == 5, ref fail);

            // 12. JSON escape & state serialization
            string esc = Json.Esc("a\"b\\c\nd");
            Check("web: json escape", esc == "\"a\\\"b\\\\c\\nd\"", ref fail);
            var c = new Ctx { K = new KeeperInfo { Format = "5.1 (0x60F) 48000 Hz", Present = true, Hooked = true, HookKnown = true }, Mode = "ai", Layout = "auto", Version = "0.3.0", AiInstalled = true };
            var d = Dashboard.Diagnose(c);
            string j = Json.BuildState(c, d, new List<Tuple<string, string, Col>>(), new WebInfo { Running = true, ConnectedPhones = 1 });
            Check("web: state json well-formed fields", j.Contains("\"ok\":true") && j.Contains("\"mode\":\"ai\"") && j.Contains("\"stages\":[") && j.Contains("\"connectedPhones\":1") && j.Contains("\"night\":0,\"boost\":0,\"nightDb\":0"), ref fail);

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
$DashSrc["SpeakerTest.cs"] = @'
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

        [DllImport("winmm.dll")] static extern uint waveOutGetNumDevs();
        [DllImport("winmm.dll")] static extern int waveOutMessage(IntPtr dev, int msg, IntPtr p1, IntPtr p2);
        [DllImport("winmm.dll")] static extern int waveOutOpen(out IntPtr hwo, uint devId, ref WAVEFORMATEXTENSIBLE fmt, IntPtr cb, IntPtr inst, int flags);
        [DllImport("winmm.dll")] static extern int waveOutPrepareHeader(IntPtr hwo, IntPtr hdr, int size);
        [DllImport("winmm.dll")] static extern int waveOutWrite(IntPtr hwo, IntPtr hdr, int size);
        [DllImport("winmm.dll")] static extern int waveOutUnprepareHeader(IntPtr hwo, IntPtr hdr, int size);
        [DllImport("winmm.dll")] static extern int waveOutReset(IntPtr hwo);
        [DllImport("winmm.dll")] static extern int waveOutClose(IntPtr hwo);

        volatile bool stopRequested;
        readonly ManualResetEvent stopEvent = new ManualResetEvent(false);

        readonly Func<string> endpoint;
        /// <summary>endpoint: id of the output to play to. Test sounds are bound to it: the "default device" would
        /// carry them over to headphones that connect halfway.</summary>
        public WaveOutPlayer(Func<string> endpoint) { this.endpoint = endpoint; }

        /// <summary>waveOut's number for a Core Audio endpoint, -1 if it isn't there (any more).</summary>
        public static int FindDevice(string id)
        {
            if (string.IsNullOrEmpty(id)) return -1;
            uint n = waveOutGetNumDevs();
            IntPtr len = Marshal.AllocHGlobal(8);
            try
            {
                for (int i = 0; i < n; i++)
                {
                    Marshal.WriteInt64(len, 0);
                    if (waveOutMessage((IntPtr)i, 0x812, len, IntPtr.Zero) != 0) continue;       // DRV_QUERYFUNCTIONINSTANCEIDSIZE
                    int bytes = Marshal.ReadInt32(len); if (bytes <= 2 || bytes > 4096) continue;
                    IntPtr s = Marshal.AllocHGlobal(bytes + 2);
                    try
                    {
                        if (waveOutMessage((IntPtr)i, 0x811, s, (IntPtr)bytes) != 0) continue;   // DRV_QUERYFUNCTIONINSTANCEID
                        Marshal.WriteInt16(s, bytes, 0);
                        if (string.Equals(Marshal.PtrToStringUni(s), id, StringComparison.OrdinalIgnoreCase)) return i;
                    }
                    finally { Marshal.FreeHGlobal(s); }
                }
            }
            finally { Marshal.FreeHGlobal(len); }
            return -1;
        }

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
            string id = null; try { id = endpoint == null ? null : endpoint(); } catch { }
            int dev = FindDevice(id);
            if (dev < 0) { error = "the TV output is gone: is the TV / soundbar on?"; return false; }
            int mmr = waveOutOpen(out hwo, (uint)dev, ref fmt, IntPtr.Zero, IntPtr.Zero, CALLBACK_NULL);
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
                var progress = System.Diagnostics.Stopwatch.StartNew();      // an output that vanishes may never hand a buffer back
                while (true)
                {
                    if (progress.ElapsedMilliseconds > 3000) { error = "the TV output stopped taking sound (switched off?)"; waveOutReset(hwo); return false; }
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
                                progress.Restart();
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
        int pendingRestores;
        DateTime restoredUtc = DateTime.MinValue;
        /// <summary>Set by the dashboard: why a test may not start now ("" = free).</summary>
        public Func<string> OtherBusy;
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

        /// <summary>True while a test runs or the previous mode is still being restored.</summary>
        public bool Locked
        {
            get { lock (gate) return phase == "starting" || phase == "playing" || phase == "waiting" || PathBusy(); }
        }

        bool PathBusy()
        {
            var w = worker;
            return Thread.VolatileRead(ref pendingRestores) > 0 || (w != null && w.IsAlive);
        }

        void QueueRestore(int myRun, string mode)
        {
            Interlocked.Increment(ref pendingRestores);
            ThreadPool.QueueUserWorkItem(delegate
            {
                try { DoRestore(myRun, mode); }
                finally { Interlocked.Decrement(ref pendingRestores); }
            });
        }

        public bool Start(string by, out string err, out int statusCode)
        {
            err = "";
            statusCode = 200;
            Ctx c = null;
            try { if (getCtx != null) c = getCtx(); } catch { }
            var pf = TestSignal.EvaluatePreflight(c);
            string other = "";
            try { if (OtherBusy != null) other = OtherBusy() ?? ""; } catch { }
            if (other.Length > 0) { err = other; statusCode = 409; return false; }
            int myRun;
            Thread before;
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
                before = worker;
                // The dashboard's mode lags a restore by a refresh, so keep the known one until it settles.
                if (!PathBusy() && (DateTime.UtcNow - restoredUtc).TotalMilliseconds > 1000) prevMode = pf.CurrentMode;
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
            worker = new Thread((ThreadStart)delegate { RunStartAndPlay(myRun, prevMode, before); }) { IsBackground = true, Name = "RoomfillSpeakerTest" };
            worker.Start();
            return true;
        }

        void RunStartAndPlay(int myRun, string origMode, Thread before)
        {
            // Let an earlier run finish putting the mode back before switching it again.
            if (before != null) { try { before.Join(); } catch { } }
            while (Thread.VolatileRead(ref pendingRestores) > 0) Thread.Sleep(10);
            lock (gate)
            {
                if (myRun != runGen || cancelRun) return;
                switchedOff = false;
                modeRestored = false;
            }
            if (origMode != "off" && setMode != null)
            {
                bool ok = false;
                try { ok = setMode("off"); } catch { ok = false; }
                lock (gate)
                {
                    if (myRun != runGen || cancelRun)
                    {
                        RestoreModeLocked(origMode);
                        return;
                    }
                    if (!ok)
                    {
                        phase = "error";
                        error = "failed to switch Roomfill to off before testing";
                        seq++;
                        Emit(error, Col.Red);
                        QueueRestore(myRun, origMode);   // a timed-out switch may still have taken effect
                        return;
                    }
                    switchedOff = true;
                }
                // Give Equalizer APO a short moment to pick up roomfill.txt
                for (int i = 0; i < 15; i++)
                {
                    if (cancelRun || myRun != runGen) { FinishRestore(myRun, origMode); return; }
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
                            QueueRestore(myRun, restoreTo);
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
                    QueueRestore(myRun, origMode);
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
                QueueRestore(myRun, origMode);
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
                // A run still switching to off restores the mode itself (up to 15 s each way).
                try { worker.Join(32000); } catch { }
            }
            for (int i = 0; i < 1600 && Thread.VolatileRead(ref pendingRestores) > 0; i++) Thread.Sleep(10);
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
                restoredUtc = DateTime.UtcNow;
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
                restoredUtc = DateTime.UtcNow;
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
            Check("spk: an output that isn't there is not played to", WaveOutPlayer.FindDevice(null) == -1 && WaveOutPlayer.FindDevice("{0.0.0.00000000}.{00000000-0000-0000-0000-000000000000}") == -1, ref fail);
            // The other way round, on a machine with sound: a real output is found and takes 5.1 (silence, so nothing is heard).
            var live = Audio.Take(null); string liveId = live != null && live.Default != null ? live.Default.Id : null;
            if (liveId == null) Console.WriteLine("SKIP  spk: a real output is found and played to (no sound output here)");
            else
            {
                bool liveC; string liveE;
                Check("spk: a real output is found", WaveOutPlayer.FindDevice(liveId) >= 0, ref fail);
                bool played = new WaveOutPlayer(delegate { return liveId; }).PlayPcm16(new byte[48000 * 12 / 2], 6, 48000, 0x60F, null, out liveC, out liveE);
                Check("spk: a real output takes the test sound", played, ref fail);
                if (!played) Console.WriteLine("      " + liveE);
            }
            bool goneC; string goneE;
            Check("spk: gone TV is an error, not the default output", !new WaveOutPlayer(delegate { return "gone"; }).PlayPcm16(new byte[9600], 2, 48000, 3, null, out goneC, out goneE) && goneE.Contains("TV output is gone"), ref fail);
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

            // 5b. Quit during the switch to off, or right after an abort: the mode is back before the process ends
            foreach (bool abortFirst in new[] { false, true })
            {
                var qCalls = new List<string>();
                var qc = new SpeakerTestController(
                    delegate { return MakeCtx(true, true, "5.1 (0x60F) 48000 Hz", "ai"); },
                    delegate(string m) { Thread.Sleep(700); lock (qCalls) qCalls.Add(m); return true; },
                    null, new MockPlayer { WaitMs = 5000 }, "");
                qc.Start("tui", out err, out code);
                if (abortFirst) { WaitFor(delegate { return qc.Snapshot().Phase == "playing"; }, 3000); qc.Abort("tui"); }
                else Thread.Sleep(50);
                qc.AbortAndWait();
                string qGot; lock (qCalls) qGot = string.Join(",", qCalls.ToArray());
                Check("spk: quit " + (abortFirst ? "right after abort" : "during switch") + " restores ai", qGot == "off,ai" && !qc.Locked, ref fail);
            }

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
$DashSrc["RoomProbe.cs"] = @'
// RoomProbe.cs: PC + phone sound probe / room check (backlog R1).
// Generates sample-locked multi-channel log-sweep probe streams played via WaveOutPlayer,
// receives raw 32-bit float WAV uploads from the phone mic, fits a linear clock model using
// FL timing references, deconvolves impulse responses via FFT, estimates per-channel arrival
// times and band levels across seats, and produces a verified cut-only room.txt.
// Pure C# 5 / .NET Framework 4; pure ASCII; no external dependencies.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace RoomfillDash
{
    public class ProbeChannel
    {
        public string Name = "";
        public string Label = "";
        public int Slot;
        public bool IsPair;
        public bool IsLfe;
        public int RefStart;
        public int SweepStart;
        public int SweepEnd;
        public int BlockEnd;
    }

    public class ProbePlan
    {
        public int SampleRate = 48000;
        public int Channels = 6;
        public uint Mask = 0x60Fu;
        public int LeadFrames = 48000;
        public int RefFrames = 14400;       // 0.30 s FL timing reference
        public int GapFrames = 7200;        // 0.15 s gap between ref and sweep
        public int SweepFrames = 262144;    // 2^18 (~5.46 s)
        public int DecayFrames = 72000;     // 1.50 s decay
        public int TotalFrames;
        public double RefF0 = 500.0;
        public double RefF1 = 7000.0;
        public double SweepF0 = 20.0;
        public double SweepF1 = 20000.0;
        public double LfeF0 = 20.0;
        public double LfeF1 = 150.0;
        public double SweepPeakDb = -18.0;
        public double LfePeakDb = -24.0;
        public List<ProbeChannel> Blocks = new List<ProbeChannel>();
    }

    public class ProbeMicStatus
    {
        public bool Secure;
        public bool MicOk;
        public int SampleRate;
        public bool ProcessingOff;
        public string BadFlags = "";
        public double RmsDb = -120.0;
        public bool Clipping;
        public string UpdatedAt = "";
        public DateTime UpdatedUtc = DateTime.MinValue;
    }

    public class ProbeLevelResult
    {
        public double LevelDb = -40.0;
        public double NoiseDb = -120.0;
        public double ProbeDb = -120.0;
        public double SnrDb;
        public bool Ok;
        public string At = "";
    }

    public class ProbeChannelMeas
    {
        /// <summary>Direct sound against the strongest echo within 15 ms (dB). Low: the speaker is turned away or blocked.</summary>
        public double DirectDb = 99;
        public string Name = "";
        public bool IsPair;
        public bool IsLfe;
        public double ArrivalMs;
        public double LevelDb = -120.0;
        public double SnrDb;
        public bool Valid;
        public string Note = "";
    }

    public class ProbeSeatRecord
    {
        public int Seat;
        public string UploadedAt = "";
        public string WavPath = "";
        public int SampleRate;
        public int Frames;
        public double ClockOffsetMs;
        public double ClockDriftPpm;
        public double ClockRmsMs;
        public int RefsMatched;
        public int RefsTotal;
        public List<ProbeChannelMeas> Channels = new List<ProbeChannelMeas>();
        public string Error = "";
    }

    public class RoomChannelSummary
    {
        public string Name = "";
        public bool IsLfe;
        public double ArrivalMs;
        public double ArrivalSpreadMs;
        public double LevelDb = -120.0;
        public double LevelSpreadDb;
        public double DelayMs;
        public double TrimDb;
        public int SeatsValid;
        public double SnrDb;
        public double DirectDb = 99;
        public string Note = "";
    }

    /// <summary>A named place to sit: its recording, what was heard there, and the correction for it.</summary>
    public class SavedSeat
    {
        public int Id;
        public string Name = "";
        public string Wav = "";
        public DateTime Measured;
        public int LayoutCh = 6;
        public bool Quick;
        public double PeakDb = -18;
        /// <summary>What was heard; null until the recording is (again) read.</summary>
        public ProbeSeatRecord Heard;
        public RoomAnalysis Fix = new RoomAnalysis { Error = "learning from the recording..." };
        public SavedSeat Named(string name) { var c = (SavedSeat)MemberwiseClone(); c.Name = name; return c; }
    }

    public class RoomAnalysis
    {
        public bool Ok;
        public string Error = "";
        public int LayoutCh = 6;
        public int SeatCount;
        public double MaxDelayMs;
        public double LevelSpreadDb;
        /// <summary>How much too quiet the rears stay after the correction.</summary>
        public double RearShortDb;
        public bool SafetyOk;
        public List<string> SafetyIssues = new List<string>();
        public List<RoomChannelSummary> Channels = new List<RoomChannelSummary>();
        public string ProposedRoomTxt = "";
        public string Summary = "";
        public List<string> Notes = new List<string>();
    }

    public class RoomProbeSnapshot
    {
        public string Phase = "idle"; // idle | probing | ready | playing | uploading | analyzing | aborted | error
        public bool Active { get { return Phase == "probing" || Phase == "playing" || Phase == "analyzing"; } }
        public int Seq;
        public string SessionId = "";
        public int LayoutCh = 6;
        public string MaskHex = "0x60F";
        public int CurrentSeat = 1;
        public double ProbeLevelDb = -40.0;
        public double SweepPeakDb = -18.0;
        public bool QuickMode;
        public string ActiveChannel = "";
        public int ProgressPct;
        public bool Playing;
        public string PrevMode = "off";
        public bool ModeRestored;
        public bool RoomBypassed;
        public bool PreflightOk;
        public List<string> PreflightIssues = new List<string>();
        public ProbeMicStatus Mic = new ProbeMicStatus();
        public ProbeLevelResult ProbeResult;
        public List<SavedSeat> Seats = new List<SavedSeat>();
        /// <summary>The seat the sound is corrected for; 0 = off, -1 = a room.txt made by hand.</summary>
        public int ActiveSeat;
        public bool Learning;
        public SavedSeat InUse { get { return Seats.FirstOrDefault(x => x.Id == ActiveSeat); } }
        public bool RoomTxtExists;
        public bool RoomTxtActive;
        public string RoomTxtPath = "";
        public string LastBy = "";
        public string Error = "";
        public long UploadedBytes;
        public long UploadTotalBytes;
    }

    public static class RoomDsp
    {
        public static int NextPow2(int n)
        {
            int p = 1;
            while (p < n) p <<= 1;
            return p;
        }

        public static void Fft(double[] re, double[] im, bool inverse)
        {
            int n = re.Length;
            int j = 0;
            for (int i = 1; i < n; i++)
            {
                int bit = n >> 1;
                while ((j & bit) != 0)
                {
                    j ^= bit;
                    bit >>= 1;
                }
                j |= bit;
                if (i < j)
                {
                    double tr = re[i]; re[i] = re[j]; re[j] = tr;
                    double ti = im[i]; im[i] = im[j]; im[j] = ti;
                }
            }

            double sign = inverse ? 1.0 : -1.0;
            for (int len = 2; len <= n; len <<= 1)
            {
                double ang = sign * 2.0 * Math.PI / len;
                double wlenR = Math.Cos(ang);
                double wlenI = Math.Sin(ang);
                int half = len >> 1;
                for (int i = 0; i < n; i += len)
                {
                    double wr = 1.0, wi = 0.0;
                    for (int k = 0; k < half; k++)
                    {
                        int u = i + k;
                        int v = u + half;
                        double xr = re[v] * wr - im[v] * wi;
                        double xi = re[v] * wi + im[v] * wr;
                        re[v] = re[u] - xr;
                        im[v] = im[u] - xi;
                        re[u] += xr;
                        im[u] += xi;
                        double nwr = wr * wlenR - wi * wlenI;
                        wi = wr * wlenI + wi * wlenR;
                        wr = nwr;
                    }
                }
            }

            if (inverse)
            {
                double inv = 1.0 / n;
                for (int i = 0; i < n; i++)
                {
                    re[i] *= inv;
                    im[i] *= inv;
                }
            }
        }

        public static double[] GenerateLogSweep(int n, double f0, double f1, double sr, double peakAmp)
        {
            var sig = new double[n];
            double tDur = (double)n / sr;
            double ratio = Math.Log(f1 / f0);
            double k = (2.0 * Math.PI * f0 * tDur) / ratio;
            int fadeIn = Math.Min(n / 10, Math.Max(16, (int)(0.01 * sr)));
            int fadeOut = Math.Min(n / 10, Math.Max(16, (int)(0.01 * sr)));

            for (int i = 0; i < n; i++)
            {
                double t = (double)i / sr;
                double phase = k * (Math.Exp((t / tDur) * ratio) - 1.0);
                double env = 1.0;
                if (i < fadeIn) env = 0.5 * (1.0 - Math.Cos(Math.PI * i / fadeIn));
                else if (i >= n - fadeOut) env = 0.5 * (1.0 - Math.Cos(Math.PI * (n - 1 - i) / fadeOut));
                sig[i] = Math.Sin(phase) * env * peakAmp;
            }
            return sig;
        }

        // Circular deconvolution via regularized frequency-domain inverse filter.
        // Peak lands at index 0 when sig starts at exact sweep sample 0.
        public static double[] Deconvolve(double[] sig, double[] sweep, int nFft, double f0, double f1, double sr)
        {
            var srRe = new double[nFft];
            var srIm = new double[nFft];
            var swRe = new double[nFft];
            var swIm = new double[nFft];

            int sc = Math.Min(sig.Length, nFft);
            for (int i = 0; i < sc; i++) srRe[i] = sig[i];
            int wc = Math.Min(sweep.Length, nFft);
            for (int i = 0; i < wc; i++) swRe[i] = sweep[i];

            Fft(srRe, srIm, false);
            Fft(swRe, swIm, false);

            // Compute max |S|^2 inside sweep band for regularization floor
            double maxPow = 1e-12;
            double df = sr / nFft;
            int bin0 = Math.Max(1, (int)Math.Floor(f0 / df));
            int bin1 = Math.Min(nFft / 2, (int)Math.Ceiling(f1 / df));
            for (int i = bin0; i <= bin1; i++)
            {
                double p = swRe[i] * swRe[i] + swIm[i] * swIm[i];
                if (p > maxPow) maxPow = p;
            }
            double reg = maxPow * 1e-3;

            var outRe = new double[nFft];
            var outIm = new double[nFft];
            for (int i = 0; i < nFft; i++)
            {
                double freq = (i <= nFft / 2 ? i : nFft - i) * df;
                double w = BandWindow(freq, f0, f1, 0.15);
                double p = swRe[i] * swRe[i] + swIm[i] * swIm[i];
                double denom = p + reg;
                // Y = X * conj(S) / (|S|^2 + reg) * w
                double cr = srRe[i] * swRe[i] + srIm[i] * swIm[i];
                double ci = srIm[i] * swRe[i] - srRe[i] * swIm[i];
                outRe[i] = (cr / denom) * w;
                outIm[i] = (ci / denom) * w;
            }

            Fft(outRe, outIm, true);
            return outRe;
        }

        /// <summary>Plain cross-correlation with the reference inside its band. Room rumble below the band stays out of it.</summary>
        public static double[] MatchedFilter(double[] sig, double[] reference, int nFft, double f0, double f1, double sr)
        {
            var aRe = new double[nFft]; var aIm = new double[nFft]; var bRe = new double[nFft]; var bIm = new double[nFft];
            Array.Copy(sig, aRe, Math.Min(sig.Length, nFft)); Array.Copy(reference, bRe, Math.Min(reference.Length, nFft));
            Fft(aRe, aIm, false); Fft(bRe, bIm, false);
            for (int i = 0; i < nFft; i++)
            {
                double w = BandWindow((i <= nFft / 2 ? i : nFft - i) * sr / nFft, f0 * 1.2, f1 * 0.93, 0.1);
                double re = (aRe[i] * bRe[i] + aIm[i] * bIm[i]) * w, im = (aIm[i] * bRe[i] - aRe[i] * bIm[i]) * w;
                aRe[i] = re; aIm[i] = im;
            }
            Fft(aRe, aIm, true);
            return aRe;
        }

        /// <summary>How far b lies behind a (samples, with a fraction), and how alike the two are (0..1).</summary>
        public static double Lag(double[] a, double[] b, int maxLag, out double alike)
        {
            double ea = 0, eb = 0; for (int i = 0; i < a.Length; i++) ea += a[i] * a[i]; for (int i = 0; i < b.Length; i++) eb += b[i] * b[i];
            var r = new double[2 * maxLag + 1]; int best = 0;
            for (int l = -maxLag; l <= maxLag; l++)
            {
                double x = 0; int i0 = Math.Max(0, -l), i1 = Math.Min(a.Length, b.Length - l);
                for (int i = i0; i < i1; i++) x += a[i] * b[i + l];
                r[l + maxLag] = Math.Abs(x); if (r[l + maxLag] > r[best]) best = l + maxLag;
            }
            alike = r[best] / Math.Max(1e-30, Math.Sqrt(ea * eb));
            double frac = 0;
            if (best > 0 && best < r.Length - 1) { double d = r[best - 1] - 2 * r[best] + r[best + 1]; if (Math.Abs(d) > 1e-30) frac = 0.5 * (r[best - 1] - r[best + 1]) / d; }
            return best - maxLag + Math.Max(-0.5, Math.Min(0.5, frac));
        }

        static double BandWindow(double f, double fLo, double fHi, double frac)
        {
            if (f <= 0) return 0.0;
            double loEdge = fLo * (1.0 - frac);
            double hiEdge = fHi * (1.0 + frac);
            if (f < loEdge || f > hiEdge) return 0.0;
            double w = 1.0;
            if (f < fLo && fLo > loEdge)
                w *= 0.5 * (1.0 - Math.Cos(Math.PI * (f - loEdge) / (fLo - loEdge)));
            if (f > fHi && hiEdge > fHi)
                w *= 0.5 * (1.0 - Math.Cos(Math.PI * (hiEdge - f) / (hiEdge - fHi)));
            return w;
        }

        public static double[] BandpassZeroPhase(double[] x, double fLo, double fHi, double sr)
        {
            int n = NextPow2(x.Length);
            var re = new double[n];
            var im = new double[n];
            for (int i = 0; i < x.Length; i++) re[i] = x[i];
            Fft(re, im, false);
            double df = sr / n;
            for (int i = 0; i < n; i++)
            {
                double f = (i <= n / 2 ? i : n - i) * df;
                double w = BandWindow(f, fLo, fHi, 0.2);
                re[i] *= w;
                im[i] *= w;
            }
            Fft(re, im, true);
            var y = new double[x.Length];
            Array.Copy(re, 0, y, 0, x.Length);
            return y;
        }

        public static double DetectOnsetSample(double[] ir, int searchStart, int searchEnd, double threshDbBelowPeak, double sr, out int peakIdx, out double peakVal)
        {
            int n = ir.Length;
            int s0 = Math.Max(0, searchStart);
            int s1 = Math.Min(n - 1, searchEnd);
            peakIdx = s0;
            peakVal = 0.0;
            for (int i = s0; i <= s1; i++)
            {
                double a = Math.Abs(ir[i]);
                if (a > peakVal) { peakVal = a; peakIdx = i; }
            }
            if (peakVal <= 1e-12) return peakIdx;

            double thresh = peakVal * Math.Pow(10.0, threshDbBelowPeak / 20.0);
            int maxPre = Math.Max(8, (int)(0.040 * sr)); // an echo can be louder than the direct sound, up to 40 ms after it
            int scanFrom = Math.Max(s0, peakIdx - maxPre);
            for (int i = scanFrom; i <= peakIdx; i++)
            {
                double a = Math.Abs(ir[i]);
                if (a >= thresh)
                {
                    if (i > scanFrom)
                    {
                        double prev = Math.Abs(ir[i - 1]);
                        double frac = (a - prev) > 1e-12 ? (thresh - prev) / (a - prev) : 0.0;
                        return (i - 1) + Math.Max(0.0, Math.Min(1.0, frac));
                    }
                    return i;
                }
            }
            return peakIdx;
        }

        public static double[] ResampleLinear(double[] src, int srcRate, int dstRate)
        {
            if (srcRate == dstRate || srcRate <= 0 || dstRate <= 0) return src;
            double ratio = (double)dstRate / srcRate;
            int dstLen = (int)Math.Round(src.Length * ratio);
            var dst = new double[dstLen];
            for (int i = 0; i < dstLen; i++)
            {
                double pos = i / ratio;
                int idx = (int)Math.Floor(pos);
                double frac = pos - idx;
                if (idx >= src.Length - 1) dst[i] = src[src.Length - 1];
                else dst[i] = src[idx] * (1.0 - frac) + src[idx + 1] * frac;
            }
            return dst;
        }

        public static void WriteWavFloat32(string path, float[] mono, int sr)
        {
            int dataBytes = mono.Length * 4;
            using (var fs = new FileStream(path, FileMode.Create, FileAccess.Write))
            using (var bw = new BinaryWriter(fs))
            {
                bw.Write(Encoding.ASCII.GetBytes("RIFF"));
                bw.Write(36 + dataBytes);
                bw.Write(Encoding.ASCII.GetBytes("WAVE"));
                bw.Write(Encoding.ASCII.GetBytes("fmt "));
                bw.Write(16);
                bw.Write((short)3);         // IEEE float
                bw.Write((short)1);         // mono
                bw.Write(sr);
                bw.Write(sr * 4);
                bw.Write((short)4);
                bw.Write((short)32);
                bw.Write(Encoding.ASCII.GetBytes("data"));
                bw.Write(dataBytes);
                for (int i = 0; i < mono.Length; i++) bw.Write(mono[i]);
            }
        }

        public static float[] ReadWavMono(string path, out int sr)
        {
            sr = 48000;
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read))
            using (var br = new BinaryReader(fs))
            {
                if (fs.Length < 44) throw new InvalidDataException("WAV file too short");
                string riff = Encoding.ASCII.GetString(br.ReadBytes(4));
                br.ReadInt32(); // file size
                string wave = Encoding.ASCII.GetString(br.ReadBytes(4));
                if (riff != "RIFF" || wave != "WAVE") throw new InvalidDataException("not a RIFF/WAVE file");

                int audioFmt = 0, ch = 0, bits = 0;
                byte[] data = null;
                while (fs.Position + 8 <= fs.Length)
                {
                    string id = Encoding.ASCII.GetString(br.ReadBytes(4));
                    int sz = br.ReadInt32();
                    if (sz < 0 || fs.Position + sz > fs.Length + 1) break;
                    long next = fs.Position + sz + (sz & 1);
                    if (id == "fmt " && sz >= 16)
                    {
                        audioFmt = br.ReadUInt16();
                        ch = br.ReadUInt16();
                        sr = br.ReadInt32();
                        br.ReadInt32(); // byteRate
                        br.ReadUInt16(); // blockAlign
                        bits = br.ReadUInt16();
                        if (audioFmt == 0xFFFE && sz >= 40)
                        {
                            br.ReadUInt16(); // cbSize
                            br.ReadUInt16(); // validBits
                            br.ReadUInt32(); // mask
                            byte[] guid = br.ReadBytes(16);
                            audioFmt = guid[0]; // 1=PCM, 3=IEEE float
                        }
                    }
                    else if (id == "data")
                    {
                        int actual = (int)Math.Min(sz, fs.Length - fs.Position);
                        data = br.ReadBytes(actual);
                    }
                    if (next <= fs.Length) fs.Position = next;
                    else break;
                }

                if (data == null || ch <= 0 || bits <= 0) throw new InvalidDataException("WAV missing fmt/data chunk");
                int frameBytes = ch * (bits / 8);
                int frames = data.Length / frameBytes;
                var mono = new float[frames];
                for (int i = 0; i < frames; i++)
                {
                    int off = i * frameBytes;
                    if (audioFmt == 3 && bits == 32)
                        mono[i] = BitConverter.ToSingle(data, off);
                    else if (audioFmt == 1 && bits == 16)
                        mono[i] = BitConverter.ToInt16(data, off) / 32768.0f;
                    else if (audioFmt == 1 && bits == 24)
                    {
                        int v = data[off] | (data[off + 1] << 8) | ((sbyte)data[off + 2] << 16);
                        mono[i] = v / 8388608.0f;
                    }
                    else throw new InvalidDataException("unsupported WAV format (fmt=" + audioFmt + " bits=" + bits + ")");
                }
                return mono;
            }
        }
    }

    public static class ProbeSignal
    {
        public const int SampleRate = 48000;
        public const int FullSweepFrames = 262144;  // 2^18 (~5.46 s)
        public const int QuickSweepFrames = 131072; // 2^17 (~2.73 s)
        public const double MinProbeDb = -40.0;
        public const double MaxProbeDb = -12.0;

        public static double ClampProbeDb(double db)
        {
            if (double.IsNaN(db) || double.IsInfinity(db)) return MinProbeDb;
            return Math.Max(MinProbeDb, Math.Min(MaxProbeDb, db));
        }

        public static ProbePlan BuildPlan(int channels, bool quick, bool includePair, double sweepPeakDb)
        {
            int chCount = channels == 8 ? 8 : 6;
            var plan = new ProbePlan
            {
                SampleRate = SampleRate,
                Channels = chCount,
                Mask = TestSignal.MaskFor(chCount),
                LeadFrames = SampleRate,
                RefFrames = (int)(0.30 * SampleRate),
                GapFrames = (int)(0.15 * SampleRate),
                SweepFrames = quick ? QuickSweepFrames : FullSweepFrames,
                DecayFrames = quick ? (int)(1.0 * SampleRate) : (int)(1.5 * SampleRate),
                SweepPeakDb = Math.Max(-36.0, Math.Min(-12.0, sweepPeakDb)),
                LfePeakDb = Math.Max(-42.0, Math.Min(-18.0, sweepPeakDb - 6.0))
            };

            int pos = plan.LeadFrames;
            foreach (var sp in TestSignal.OrderFor(chCount))
            {
                var b = new ProbeChannel
                {
                    Name = sp.Name,
                    Label = sp.Label,
                    Slot = sp.Slot,
                    IsLfe = sp.Name == "LFE",
                    IsPair = false,
                    RefStart = pos,
                    SweepStart = pos + plan.RefFrames + plan.GapFrames
                };
                b.SweepEnd = b.SweepStart + plan.SweepFrames;
                b.BlockEnd = b.SweepEnd + plan.DecayFrames;
                plan.Blocks.Add(b);
                pos = b.BlockEnd;
            }

            if (includePair)
            {
                var p = new ProbeChannel
                {
                    Name = "FL+FR",
                    Label = "Stereo Pair (FL+FR)",
                    Slot = 0,
                    IsPair = true,
                    IsLfe = false,
                    RefStart = pos,
                    SweepStart = pos + plan.RefFrames + plan.GapFrames
                };
                p.SweepEnd = p.SweepStart + plan.SweepFrames;
                p.BlockEnd = p.SweepEnd + plan.DecayFrames;
                plan.Blocks.Add(p);
                pos = p.BlockEnd;
            }

            plan.TotalFrames = pos + (int)(0.5 * SampleRate);
            return plan;
        }

        public static byte[] BuildLevelProbePcm16(int channels, double rmsDb)
        {
            int chCount = channels == 8 ? 8 : 6;
            double clampedDb = ClampProbeDb(rmsDb);
            int toneFrames = (int)(1.5 * SampleRate);
            int tailFrames = (int)(0.3 * SampleRate);
            double[] baseMono = TestSignal.GenerateMono(false, toneFrames, 777);
            // GenerateMono is normalized to -30 dBFS RMS; scale to clampedDb
            double scale = Math.Pow(10.0, (clampedDb - TestSignal.TargetRmsDb) / 20.0);
            // Divide by sqrt(2) across FL+FR so combined acoustic power matches target
            scale *= 0.70710678;
            var pcm = new byte[(toneFrames + tailFrames) * chCount * 2];
            for (int i = 0; i < toneFrames; i++)
            {
                double v = baseMono[i] * scale;
                if (v > 0.95) v = 0.95;
                else if (v < -0.95) v = -0.95;
                short s = (short)Math.Round(v * 32767.0);
                int offL = (i * chCount + 0) * 2;
                int offR = (i * chCount + 1) * 2;
                pcm[offL] = (byte)(s & 0xFF); pcm[offL + 1] = (byte)((s >> 8) & 0xFF);
                pcm[offR] = (byte)(s & 0xFF); pcm[offR + 1] = (byte)((s >> 8) & 0xFF);
            }
            return pcm;
        }

        public static byte[] BuildSweepPcm16(ProbePlan plan)
        {
            double refAmp = Math.Pow(10.0, plan.SweepPeakDb / 20.0);
            double swAmp = Math.Pow(10.0, plan.SweepPeakDb / 20.0);
            double lfeAmp = Math.Pow(10.0, plan.LfePeakDb / 20.0);

            double[] refSweep = RoomDsp.GenerateLogSweep(plan.RefFrames, plan.RefF0, plan.RefF1, plan.SampleRate, refAmp);
            double[] fullSweep = RoomDsp.GenerateLogSweep(plan.SweepFrames, plan.SweepF0, plan.SweepF1, plan.SampleRate, swAmp);
            double[] lfeSweep = RoomDsp.GenerateLogSweep(plan.SweepFrames, plan.LfeF0, plan.LfeF1, plan.SampleRate, lfeAmp);

            int ch = plan.Channels;
            var pcm = new byte[plan.TotalFrames * ch * 2];

            foreach (var b in plan.Blocks)
            {
                // FL timing reference always goes to slot 0 (FL)
                for (int i = 0; i < refSweep.Length; i++)
                {
                    short s = (short)Math.Round(Math.Max(-0.98, Math.Min(0.98, refSweep[i])) * 32767.0);
                    int off = ((b.RefStart + i) * ch + 0) * 2;
                    pcm[off] = (byte)(s & 0xFF);
                    pcm[off + 1] = (byte)((s >> 8) & 0xFF);
                }

                double[] sw = b.IsLfe ? lfeSweep : fullSweep;
                for (int i = 0; i < sw.Length; i++)
                {
                    if (b.IsPair)
                    {
                        double v = sw[i] * 0.70710678;
                        short s = (short)Math.Round(Math.Max(-0.98, Math.Min(0.98, v)) * 32767.0);
                        int o0 = ((b.SweepStart + i) * ch + 0) * 2;
                        int o1 = ((b.SweepStart + i) * ch + 1) * 2;
                        pcm[o0] = (byte)(s & 0xFF); pcm[o0 + 1] = (byte)((s >> 8) & 0xFF);
                        pcm[o1] = (byte)(s & 0xFF); pcm[o1 + 1] = (byte)((s >> 8) & 0xFF);
                    }
                    else
                    {
                        short s = (short)Math.Round(Math.Max(-0.98, Math.Min(0.98, sw[i])) * 32767.0);
                        int off = ((b.SweepStart + i) * ch + b.Slot) * 2;
                        pcm[off] = (byte)(s & 0xFF);
                        pcm[off + 1] = (byte)((s >> 8) & 0xFF);
                    }
                }
            }

            return pcm;
        }

        /// <summary>Equalizer APO's own channel names; it skips one it does not know without a word.</summary>
        static string ApoName(string n) { return n == "FL" ? "L" : n == "FR" ? "R" : n == "BL" ? "RL" : n == "BR" ? "RR" : n; }

        public static string BuildRoomTxt(RoomAnalysis a, DateTime when, int seat = 0, string name = "")
        {
            var sb = new StringBuilder();
            sb.AppendLine("# Roomfill room correction (generated by RoomfillDash R1, cut-only levels + delays)");
            sb.AppendLine("# Date: " + when.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture));
            sb.AppendLine("# roomfill-room-enabled=1");
            sb.AppendLine("# Seat: " + seat + " " + name);
            sb.AppendLine("# Optimizer: " + RoomProbeAnalyzer.Version);
            sb.AppendLine("# Note: covers PC PCM through Equalizer APO only (not TV apps / bitstream passthrough).");
            sb.AppendLine("Stage: post-mix");
            sb.AppendLine("If: inputChannelCount == " + a.LayoutCh);
            foreach (var ch in a.Channels)
            {
                double trim = Math.Max(-12.0, Math.Min(0.0, ch.TrimDb));
                double delay = Math.Max(0.0, Math.Min(20.0, ch.DelayMs));
                sb.AppendLine("Channel: " + ApoName(ch.Name));
                sb.AppendLine("Preamp: " + trim.ToString("0.00;-0.00;0.00", CultureInfo.InvariantCulture) + " dB");
                sb.AppendLine("Delay: " + delay.ToString("0.00", CultureInfo.InvariantCulture) + " ms");
            }
            sb.AppendLine("Channel: all");
            sb.AppendLine("EndIf:");
            return sb.ToString().Replace("\r\n", "\n").Replace("\n", "\r\n");
        }

        public static bool ValidateRoomTxt(string text, out List<string> issues)
        {
            issues = new List<string>();
            if (string.IsNullOrEmpty(text)) { issues.Add("room.txt is empty"); return false; }
            int preCount = 0;
            foreach (string raw in text.Split(new[] { "\r\n", "\n" }, StringSplitOptions.None))
            {
                string line = raw.Trim();
                if (line.Length == 0 || line.StartsWith("#")) continue;
                var mp = Regex.Match(line, @"^Preamp:\s*(-?\d+(?:\.\d+)?)\s*dB$", RegexOptions.IgnoreCase);
                if (mp.Success)
                {
                    preCount++;
                    double g;
                    if (!double.TryParse(mp.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out g))
                        issues.Add("invalid Preamp value: " + line);
                    else if (g > 0.0001)
                        issues.Add("Preamp must be cut-only (<= 0 dB): " + line);
                    else if (g < -12.0001)
                        issues.Add("Preamp cut deeper than -12 dB: " + line);
                    continue;
                }
                var md = Regex.Match(line, @"^Delay:\s*(-?\d+(?:\.\d+)?)\s*ms$", RegexOptions.IgnoreCase);
                if (md.Success)
                {
                    double d;
                    if (!double.TryParse(md.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out d))
                        issues.Add("invalid Delay value: " + line);
                    else if (d < -0.0001 || d > 20.0001)
                        issues.Add("Delay out of 0..20 ms safety range: " + line);
                    continue;
                }
            }
            if (preCount == 0) issues.Add("no Preamp entries found in room.txt");
            return issues.Count == 0;
        }
    }

    public static class RoomProbeAnalyzer
    {
        public static ProbeSeatRecord AnalyzeSeat(ProbePlan plan, float[] phoneRaw, int phoneSr, int seatNum, string wavPath)
        {
            var rec = new ProbeSeatRecord
            {
                Seat = seatNum,
                UploadedAt = DateTime.Now.ToString("HH:mm:ss"),
                WavPath = wavPath ?? "",
                SampleRate = phoneSr,
                Frames = phoneRaw != null ? phoneRaw.Length : 0,
                RefsTotal = plan.Blocks.Count
            };

            if (phoneRaw == null || phoneRaw.Length < plan.SampleRate * 2)
            {
                rec.Error = "recording is too short";
                return rec;
            }

            var phone = new double[phoneRaw.Length];
            for (int i = 0; i < phoneRaw.Length; i++) phone[i] = phoneRaw[i];
            if (phoneSr > 0 && phoneSr != plan.SampleRate)
                phone = RoomDsp.ResampleLinear(phone, phoneSr, plan.SampleRate);

            int sr = plan.SampleRate;
            double refAmp = Math.Pow(10.0, plan.SweepPeakDb / 20.0);
            double[] refSweep = RoomDsp.GenerateLogSweep(plan.RefFrames, plan.RefF0, plan.RefF1, sr, refAmp);

            // Step 1: find all timing chirps together. One alone can be mistaken for a sweep running through the same band.
            int nb = plan.Blocks.Count, nRefFft = 65536, hop = nRefFft - plan.RefFrames;
            const int Cell = 480;      // 10 ms
            var cells = new double[phone.Length / Cell + 1];
            var refWin = new double[nRefFft];
            var corr = new double[phone.Length];
            for (int start = 0; start < phone.Length; start += hop)
            {
                Array.Clear(refWin, 0, nRefFft);
                Array.Copy(phone, start, refWin, 0, Math.Min(nRefFft, phone.Length - start));
                double[] part = RoomDsp.MatchedFilter(refWin, refSweep, nRefFft, plan.RefF0, plan.RefF1, sr);
                for (int i = 0; i < hop && start + i < phone.Length; i++)
                {
                    double v = Math.Abs(part[i]); corr[start + i] = v;
                    if (v > cells[(start + i) / Cell]) cells[(start + i) / Cell] = v;
                }
            }
            int bestCell = -1; double bestScore = 0;
            for (int t = 0; t < cells.Length; t++)
            {
                double worst = double.MaxValue;
                foreach (var b in plan.Blocks)
                {
                    int at = t + (b.RefStart - plan.Blocks[0].RefStart) / Cell; double m = 0;
                    for (int j = Math.Max(0, at - 2); j <= at + 2 && j < cells.Length; j++) m = Math.Max(m, cells[j]);
                    worst = Math.Min(worst, m);
                    if (worst <= bestScore) break;
                }
                if (worst > bestScore) { bestScore = worst; bestCell = t; }
            }
            double usual = cells.OrderBy(x => x).ElementAt(cells.Length / 2);
            if (bestCell >= 0 && bestScore > 4 * usual)
            {
                // Step 2a: the chirps' own impulse responses. The first gives the clock's zero, the others follow it by likeness.
                int pad = (int)(0.1 * sr);
                int t0 = Math.Max(0, (bestCell - 2) * Cell);
                for (int i = t0; i < Math.Min(corr.Length, (bestCell + 3) * Cell); i++) if (corr[i] > corr[t0]) t0 = i;
                var refAt = new double[nb]; double[] first = null; double onset0 = 0;
                for (int k = 0; k < nb; k++)
                {
                    int q = t0 + plan.Blocks[k].RefStart - plan.Blocks[0].RefStart - pad;
                    var seg = new double[plan.RefFrames + 2 * pad];
                    for (int i = 0; i < seg.Length; i++) if (q + i >= 0 && q + i < phone.Length) seg[i] = phone[q + i];
                    double[] full = RoomDsp.Deconvolve(seg, refSweep, nRefFft, plan.RefF0, plan.RefF1, sr);
                    var ir = new double[2 * pad]; Array.Copy(full, ir, ir.Length);
                    double alike = 1, lag = 0;
                    if (k == 0) { int pi; double pv; onset0 = RoomDsp.DetectOnsetSample(ir, pad - (int)(0.045 * sr), pad + (int)(0.045 * sr), -12.0, sr, out pi, out pv); first = ir; }
                    else lag = RoomDsp.Lag(first, ir, (int)(0.03 * sr), out alike);
                    if (alike >= 0.5) rec.RefsMatched++;
                    refAt[k] = q + onset0 + lag;
                }
                // The phone's clock runs a little differently; a step that stands out is sound that skipped.
                var skew = new double[Math.Max(1, nb - 1)];
                for (int k = 0; k + 1 < nb; k++) { double n = plan.Blocks[k + 1].RefStart - plan.Blocks[k].RefStart; skew[k] = (refAt[k + 1] - refAt[k] - n) / n; }
                double drift = skew.OrderBy(x => x).ElementAt(skew.Length / 2), sumSqR = 0; int calm = 0;
                var skipped = new double[nb];
                for (int k = 0; k + 1 < nb; k++)
                {
                    double off = (skew[k] - drift) * (plan.Blocks[k + 1].RefStart - plan.Blocks[k].RefStart) / sr * 1000.0;
                    if (Math.Abs(off) > 1.0) skipped[k] = off; else { sumSqR += off * off; calm++; }
                }
                rec.ClockOffsetMs = (refAt[0] - plan.Blocks[0].RefStart) / sr * 1000.0;
                rec.ClockDriftPpm = drift * 1e6;
                rec.ClockRmsMs = calm > 0 ? Math.Sqrt(sumSqR / calm) : 0;
                if (rec.RefsMatched < nb) { rec.Error = "only " + rec.RefsMatched + " of " + nb + " timing chirps are clear: turn the volume up a little, keep the room quiet and measure this seat again"; return rec; }
                var heard = new Dictionary<string, double[]>();

                // Step 2: deconvolve each channel block aligned to the linear clock model
                double swAmp = Math.Pow(10.0, plan.SweepPeakDb / 20.0);
                double lfeAmp = Math.Pow(10.0, plan.LfePeakDb / 20.0);
                double[] fullSweep = RoomDsp.GenerateLogSweep(plan.SweepFrames, plan.SweepF0, plan.SweepF1, sr, swAmp);
                double[] lfeSweep = RoomDsp.GenerateLogSweep(plan.SweepFrames, plan.LfeF0, plan.LfeF1, sr, lfeAmp);

                int prePad = (int)(0.05 * sr);
                int postPad = plan.DecayFrames;
                int segLen = prePad + plan.SweepFrames + postPad;
                int nFft = RoomDsp.NextPow2(segLen);

                for (int bi = 0; bi < nb; bi++)
                {
                    var b = plan.Blocks[bi];
                    var m = new ProbeChannelMeas { Name = b.Name, IsPair = b.IsPair, IsLfe = b.IsLfe };
                    double expectedStart = refAt[bi] + (b.SweepStart - b.RefStart) * (1 + drift);      // timed from its own chirp
                    int segStart = (int)Math.Round(expectedStart) - prePad;
                    var seg = new double[segLen];
                    for (int i = 0; i < segLen; i++)
                    {
                        int srcIdx = segStart + i;
                        if (srcIdx >= 0 && srcIdx < phone.Length) seg[i] = phone[srcIdx];
                    }

                    double f0 = b.IsLfe ? plan.LfeF0 : plan.SweepF0;
                    double f1 = b.IsLfe ? plan.LfeF1 : plan.SweepF1;
                    double[] sw = b.IsLfe ? lfeSweep : fullSweep;
                    double[] rawIr = RoomDsp.Deconvolve(seg, sw, nFft, f0, f1, sr);

                    double onsetLo = b.IsLfe ? 40.0 : 300.0;
                    double onsetHi = b.IsLfe ? 140.0 : 5000.0;
                    double[] bpOnset = RoomDsp.BandpassZeroPhase(rawIr, onsetLo, onsetHi, sr);

                    // Search around expected zero-delay index (= prePad) +/- 50 ms
                    int searchLo = Math.Max(0, prePad - (int)(0.03 * sr));
                    int searchHi = Math.Min(bpOnset.Length - 1, prePad + (int)(0.08 * sr));
                    int pkIdx; double pkVal;
                    double onsetIdx = RoomDsp.DetectOnsetSample(bpOnset, searchLo, searchHi, -15.0, sr, out pkIdx, out pkVal);

                    // Estimate noise floor from quiet tail of IR
                    int noiseLo = Math.Min(bpOnset.Length - 1, prePad + (int)(0.40 * sr));
                    int noiseHi = Math.Min(bpOnset.Length - 1, prePad + (int)(0.90 * sr));
                    double noiseSq = 0;
                    int noiseN = 0;
                    for (int i = noiseLo; i < noiseHi; i++) { noiseSq += bpOnset[i] * bpOnset[i]; noiseN++; }
                    double noiseRms = noiseN > 0 ? Math.Sqrt(noiseSq / noiseN) : 1e-9;
                    m.SnrDb = 20.0 * Math.Log10(Math.Max(1e-12, pkVal) / Math.Max(1e-12, noiseRms));

                    double exactDelaySamples = (onsetIdx - prePad) + (segStart + prePad - expectedStart);
                    m.ArrivalMs = (exactDelaySamples / sr) * 1000.0;

                    if (!b.IsLfe)
                    {
                        int on = (int)Math.Round(onsetIdx), w3 = (int)(0.003 * sr); double direct = 1e-30, echo = 1e-30;
                        for (int i = on - (int)(0.0005 * sr); i < on + (int)(0.0025 * sr); i++) direct += bpOnset[i] * bpOnset[i];
                        for (int q = on + (int)(0.0025 * sr); q < on + (int)(0.012 * sr); q += w3 / 6)
                        {
                            double e = 0; for (int i = q; i < q + w3; i++) e += bpOnset[i] * bpOnset[i];
                            echo = Math.Max(echo, e);
                        }
                        m.DirectDb = 10.0 * Math.Log10(direct / echo);
                    }

                    // Band energy for level (500 Hz - 2 kHz; LFE: 40 - 120 Hz)
                    double lvlLo = b.IsLfe ? 40.0 : 500.0;
                    double lvlHi = b.IsLfe ? 120.0 : 2000.0;
                    double[] bpLvl = RoomDsp.BandpassZeroPhase(rawIr, lvlLo, lvlHi, sr);
                    int eLo = Math.Max(0, (int)Math.Round(onsetIdx) - (int)(0.002 * sr));
                    int eHi = Math.Min(bpLvl.Length - 1, (int)Math.Round(onsetIdx) + (int)(0.050 * sr));
                    double sumSq = 0;
                    for (int i = eLo; i <= eHi; i++) sumSq += bpLvl[i] * bpLvl[i];
                    double energy = Math.Max(1e-15, sumSq);
                    // Compensate LFE sweep being -6 dB below full sweep so levels stay comparable
                    double lvlComp = b.IsLfe ? (plan.SweepPeakDb - plan.LfePeakDb) : 0.0;
                    m.LevelDb = 10.0 * Math.Log10(energy) + lvlComp;
                    m.Valid = m.SnrDb >= (b.IsLfe ? 10.0 : 18.0);      // plain noise gives 10 to 13
                    if (!m.Valid) m.Note = "low SNR (" + m.SnrDb.ToString("0.0", CultureInfo.InvariantCulture) + " dB)";
                    if (skipped[bi] != 0) { m.Valid = false; m.Note = "the sound skipped " + Math.Abs(skipped[bi]).ToString("0", CultureInfo.InvariantCulture) + " ms here"; }
                    var early = new double[(int)(0.1 * sr)]; Array.Copy(bpOnset, prePad - (int)(0.03 * sr), early, 0, early.Length); heard[b.Name] = early;
                    rec.Channels.Add(m);
                }
                if (PlayedAsStereo(rec, heard, sr)) rec.Error = StereoError;
            }
            else
            {
                rec.Error = "could not detect FL timing reference in recording (check mic & speaker volume)";
            }

            return rec;
        }

        public const string StereoError = "the soundbar got stereo, not surround: the rears played exactly what the fronts did, 3 dB lower. Check that the bar is on HDMI IN (on ARC the TV passes the sound on as stereo), then measure again";

        /// <summary>A stereo downmix: each rear comes from the same place at the same moment as the front beside it, 3 dB lower.</summary>
        static bool PlayedAsStereo(ProbeSeatRecord rec, Dictionary<string, double[]> heard, int sr)
        {
            int sides = 0;
            foreach (string side in new[] { "L", "R" })
            {
                string rear = heard.ContainsKey("S" + side) ? "S" + side : "B" + side;
                if (!heard.ContainsKey("F" + side) || !heard.ContainsKey(rear)) return false;
                double alike; RoomDsp.Lag(heard["F" + side], heard[rear], (int)(0.0003 * sr), out alike);
                var f = rec.Channels.First(x => x.Name == "F" + side); var r = rec.Channels.First(x => x.Name == rear);
                if (!f.Valid || !r.Valid) continue;      // a side the sound skipped on says nothing
                if (alike < 0.7 || Math.Abs(f.LevelDb - r.LevelDb - 3.0) > 1.0) return false;
                sides++;
            }
            return sides > 0;
        }

        /// <summary>Goes up when recordings are read, or corrections worked out, differently: saved seats are then learned anew from their recordings.</summary>
        public const int Version = 3;
        /// <summary>The most the bar is turned down (average of its three) so that weak rears can keep up. The rest is for the
        /// rears' own volume: more would only make everything quiet.</summary>
        const double MaxFrontCutDb = 6.0;

        public static RoomAnalysis Aggregate(int layoutCh, List<ProbeSeatRecord> seats)
        {
            var a = new RoomAnalysis { LayoutCh = layoutCh == 8 ? 8 : 6 };
            var usable = seats == null ? new List<ProbeSeatRecord>() : seats.Where(s => string.IsNullOrEmpty(s.Error) && s.Channels.Count > 0).ToList();
            a.SeatCount = usable.Count;
            if (usable.Count == 0)
            {
                a.Ok = false;
                var bad = seats == null ? null : seats.FirstOrDefault(x => !string.IsNullOrEmpty(x.Error));
                a.Error = bad != null ? bad.Error : "no valid seat recordings to analyze";
                return a;
            }

            var order = TestSignal.OrderFor(a.LayoutCh);
            foreach (var sp in order)
            {
                var meas = usable
                    .SelectMany(s => s.Channels)
                    .Where(m => m.Name == sp.Name && m.Valid)
                    .ToList();
                var cs = new RoomChannelSummary { Name = sp.Name, IsLfe = sp.Name == "LFE", SeatsValid = meas.Count };
                if (meas.Count > 0)
                {
                    cs.ArrivalMs = meas.Average(m => m.ArrivalMs);
                    cs.ArrivalSpreadMs = meas.Count > 1 ? (meas.Max(m => m.ArrivalMs) - meas.Min(m => m.ArrivalMs)) : 0.0;
                    cs.LevelDb = meas.Average(m => m.LevelDb);
                    cs.LevelSpreadDb = meas.Count > 1 ? (meas.Max(m => m.LevelDb) - meas.Min(m => m.LevelDb)) : 0.0;
                    cs.SnrDb = meas.Average(m => m.SnrDb);
                    cs.DirectDb = meas.Min(m => m.DirectDb);
                }
                else
                {
                    cs.Note = "no valid measurement";
                }
                a.Channels.Add(cs);
            }

            var mains = a.Channels.Where(c => !c.IsLfe && c.SeatsValid > 0).ToList();
            if (mains.Count == 0)
            {
                a.Ok = false;
                a.Error = "no main channels had sufficient SNR";
                return a;
            }

            var missing = a.Channels.Where(c => !c.IsLfe && c.SeatsValid == 0).Select(c => c.Name).ToArray();
            if (missing.Length > 0)
            {
                a.Ok = false;
                a.Error = "no valid measurement for " + string.Join(", ", missing) + ": check that speaker, then measure a seat again";
                a.SafetyIssues.Add(a.Error);
                a.Summary = a.Error;
                return a;
            }

            double maxArr = mains.Max(c => c.ArrivalMs);
            a.LevelSpreadDb = mains.Max(c => c.LevelDb) - mains.Min(c => c.LevelDb);
            double maxDelay = 0;
            foreach (var c in mains)
            {
                c.DelayMs = Math.Max(0.0, Math.Min(20.0, maxArr - c.ArrivalMs));
                maxDelay = Math.Max(maxDelay, c.DelayMs);
            }
            a.MaxDelayMs = maxDelay;
            if (maxArr - mains.Min(c => c.ArrivalMs) > 15.0)
                a.Notes.Add("Some speakers arrive more than 15 ms apart: check the wireless rears, then measure again.");

            // Levels, only ever down: the bar's three alike, the rears alike, then the louder group down to the other.
            var fronts = mains.Where(c => c.Name == "FL" || c.Name == "C" || c.Name == "FR").ToList();
            var rears = mains.Except(fronts).ToList();
            double frontLvl = fronts.Min(c => c.LevelDb), rearLvl = rears.Min(c => c.LevelDb);
            foreach (var c in fronts) c.TrimDb = frontLvl - c.LevelDb;
            foreach (var c in rears) c.TrimDb = rearLvl - c.LevelDb;
            double gap = frontLvl - rearLvl;      // > 0: the rears are the weak ones
            double cut = Math.Min(Math.Max(0, gap), Math.Max(0, MaxFrontCutDb + fronts.Average(c => c.TrimDb)));
            foreach (var c in fronts) c.TrimDb -= cut;
            if (gap < 0) foreach (var c in rears) c.TrimDb += gap;
            foreach (var c in mains) c.TrimDb = Math.Max(-12.0, Math.Min(0.0, c.TrimDb));
            a.RearShortDb = Math.Max(0, gap - cut);

            // The phone can't time the sub well, so it follows the front speakers: never later than the earliest of them, and as
            // much quieter as they are. The bar already balances the two, and that balance stays.
            var lfe = a.Channels.FirstOrDefault(c => c.IsLfe);
            if (lfe != null) { lfe.DelayMs = fronts.Min(c => c.DelayMs); lfe.TrimDb = Math.Max(-12.0, fronts.Average(c => c.TrimDb)); }

            double late = rears.Average(c => c.ArrivalMs) - fronts.Average(c => c.ArrivalMs), loud = rears.Average(c => c.LevelDb) - fronts.Average(c => c.LevelDb);
            a.Summary = string.Format(CultureInfo.InvariantCulture, "Uncorrected, the rears are {0:0.0} ms {1} and {2:0.0} dB {3} here.",
                Math.Abs(late), late < 0 ? "early" : "late", Math.Abs(loud), loud > 0 ? "louder" : "quieter");
            if (a.RearShortDb >= 1.0)
                a.Notes.Add("The rears stay " + a.RearShortDb.ToString("0", CultureInfo.InvariantCulture) + " dB too quiet here: raise the rear level on the bar, then measure again.");
            foreach (var c in rears.Where(x => x.DirectDb < -3.0))      // the bar itself can't be turned
                a.Notes.Add(c.Name + " reaches this seat mostly as echo: turn it towards the seat or clear what is in front of it.");

            a.ProposedRoomTxt = ProbeSignal.BuildRoomTxt(a, DateTime.Now);
            List<string> issues;
            a.SafetyOk = ProbeSignal.ValidateRoomTxt(a.ProposedRoomTxt, out issues);
            a.SafetyIssues = issues;
            a.Ok = a.SafetyOk;
            return a;
        }
    }

    public static class RoomTxtStore
    {
        public static string PathFor(string eqDir)
        {
            return string.IsNullOrEmpty(eqDir) ? "" : Path.Combine(eqDir, @"config\room.txt");
        }

        public static void Inspect(string roomTxtPath, out bool exists, out bool active)
        {
            exists = false;
            active = false;
            if (string.IsNullOrEmpty(roomTxtPath) || !File.Exists(roomTxtPath)) return;
            exists = true;
            try
            {
                string txt = Read(roomTxtPath);
                if (txt.Contains("# roomfill-room-enabled=0")) { active = false; return; }
                active = Regex.IsMatch(txt, @"^\s*(Preamp|Delay):", RegexOptions.Multiline | RegexOptions.IgnoreCase);
            }
            catch { }
        }

        // The window, the phone page and Equalizer APO all look at room.txt while a seat is switched: a look must not stop the
        // write (File.ReadAllText would), and a write waits a moment for whoever has it open.
        public static string Read(string path) { using (var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) using (var r = new StreamReader(f, Encoding.UTF8)) return r.ReadToEnd(); }
        static void Write(string path, string text)
        {
            for (int i = 0; ; i++) try { File.WriteAllText(path, text, new UTF8Encoding(false)); return; } catch (IOException) { if (i >= 20) throw; Thread.Sleep(25); }
        }

        /// <summary>Which seat room.txt is for (0: none, or made by hand) and which optimizer wrote it.</summary>
        public static int SeatIn(string roomTxtPath, out int optimizer)
        {
            optimizer = 0; int seat = 0;
            try
            {
                string txt = File.Exists(roomTxtPath) ? Read(roomTxtPath) : "";
                var m = Regex.Match(txt, @"^# Seat: (\d+)", RegexOptions.Multiline); if (m.Success) seat = int.Parse(m.Groups[1].Value);
                m = Regex.Match(txt, @"^# Optimizer: (\d+)", RegexOptions.Multiline); if (m.Success) optimizer = int.Parse(m.Groups[1].Value);
            }
            catch { }
            return seat;
        }

        public static bool SetEnabled(string roomTxtPath, bool enabled, out string error)
        {
            error = "";
            if (string.IsNullOrEmpty(roomTxtPath) || !File.Exists(roomTxtPath))
            {
                error = "no room.txt calibration file yet";
                return false;
            }
            try
            {
                string[] lines = File.ReadAllLines(roomTxtPath);
                var outLines = new List<string>(lines.Length + 1);
                bool sawFlag = false;
                foreach (string raw in lines)
                {
                    if (raw.StartsWith("# roomfill-room-enabled="))
                    {
                        outLines.Add("# roomfill-room-enabled=" + (enabled ? "1" : "0"));
                        sawFlag = true;
                        continue;
                    }
                    if (!enabled && Regex.IsMatch(raw, @"^\s*(Stage|Channel|Preamp|Delay):", RegexOptions.IgnoreCase))
                        outLines.Add("#OFF# " + raw);
                    else if (enabled && raw.StartsWith("#OFF# "))
                        outLines.Add(raw.Substring(6));
                    else
                        outLines.Add(raw);
                }
                if (!sawFlag) outLines.Insert(0, "# roomfill-room-enabled=" + (enabled ? "1" : "0"));
                Write(roomTxtPath, string.Join("\r\n", outLines.ToArray()) + "\r\n");
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }

        public static bool Apply(string roomTxtPath, string content, out string backupPath, out string error)
        {
            backupPath = "";
            error = "";
            List<string> issues;
            if (!ProbeSignal.ValidateRoomTxt(content, out issues))
            {
                error = "safety check failed: " + string.Join("; ", issues.ToArray());
                return false;
            }
            if (string.IsNullOrEmpty(roomTxtPath))
            {
                error = "Equalizer APO config path unavailable";
                return false;
            }
            try
            {
                string dir = Path.GetDirectoryName(roomTxtPath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);
                int opt; bool ex, act; Inspect(roomTxtPath, out ex, out act);
                if (ex && act && SeatIn(roomTxtPath, out opt) == 0)      // someone's own; a seat's can be made again
                {
                    backupPath = roomTxtPath + ".bak-" + DateTime.Now.ToString("yyyyMMdd-HHmmss");
                    File.Copy(roomTxtPath, backupPath, true);
                }
                Write(roomTxtPath, content);
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }
    }

    public sealed class RoomProbeController
    {
        readonly object gate = new object();
        // Held by a run from "switch to off" until the mode and room.txt are restored, so runs never overlap.
        readonly object pathGate = new object();
        int pathUsers;
        DateTime restoredUtc = DateTime.MinValue;
        /// <summary>Set by the dashboard: why a probe may not start now ("" = free).</summary>
        public Func<string> OtherBusy;
        readonly Func<Ctx> getCtx;
        readonly Func<string, bool> setMode;
        readonly Action<string, Col> logEvent;
        readonly ISpeakerPlayer player;
        readonly string dataDir;
        readonly Func<string> getRoomTxtPath;

        string phase = "idle";
        int seq;
        string sessionId = "";
        string sessionDir = "";
        int layoutCh = 6;
        uint mask = 0x60Fu;
        int currentSeat = 1;
        double probeLevelDb = -40.0;
        double sweepPeakDb = -18.0;
        bool quickMode;
        string activeChannel = "";
        int progressPct;
        bool playing;
        string prevMode = "off";
        bool switchedOff;
        bool modeRestored;
        bool roomBypassed;
        string restoreMode = "off";
        string lastBy = "";
        string error = "";
        long uploadedBytes;
        long uploadTotalBytes;
        ProbeMicStatus mic = new ProbeMicStatus();
        ProbeLevelResult probeResult;
        ProbePlan currentPlan;
        List<SavedSeat> seats = new List<SavedSeat>();      // replaced, never changed
        bool learning;
        string newName = "";
        volatile bool cancelPlay;
        volatile bool cancelRun;
        int runGen;
        Thread worker;
        readonly Dictionary<int, FileStream> activeUploads = new Dictionary<int, FileStream>();
        readonly Dictionary<int, string> uploadPaths = new Dictionary<int, string>();

        public RoomProbeController(Func<Ctx> getCtx, Func<string, bool> setMode, Action<string, Col> logEvent, ISpeakerPlayer player, string dataDir, Func<string> getRoomTxtPath)
        {
            this.getCtx = getCtx;
            this.setMode = setMode;
            this.logEvent = logEvent;
            this.player = player;
            this.dataDir = dataDir;
            this.getRoomTxtPath = getRoomTxtPath;
            this.sessionId = DateTime.Now.ToString("yyyyMMdd-HHmmss");
        }

        public RoomProbeSnapshot Snapshot()
        {
            Ctx c = null;
            try { if (getCtx != null) c = getCtx(); } catch { }
            var pf = TestSignal.EvaluatePreflight(c);
            string rtPath = "";
            try { if (getRoomTxtPath != null) rtPath = getRoomTxtPath() ?? ""; } catch { }
            bool rtExists, rtActive;
            RoomTxtStore.Inspect(rtPath, out rtExists, out rtActive);
            int opt, inFile = RoomTxtStore.SeatIn(rtPath, out opt);

            lock (gate)
            {
                return new RoomProbeSnapshot
                {
                    Phase = phase,
                    Seq = seq,
                    SessionId = sessionId,
                    LayoutCh = pf.LayoutCh == 8 || pf.LayoutCh == 6 ? pf.LayoutCh : layoutCh,
                    MaskHex = "0x" + TestSignal.MaskFor(pf.LayoutCh == 8 || pf.LayoutCh == 6 ? pf.LayoutCh : layoutCh).ToString("X"),
                    CurrentSeat = currentSeat,
                    ProbeLevelDb = probeLevelDb,
                    SweepPeakDb = sweepPeakDb,
                    QuickMode = quickMode,
                    ActiveChannel = activeChannel,
                    ProgressPct = progressPct,
                    Playing = playing,
                    PrevMode = prevMode,
                    ModeRestored = modeRestored,
                    RoomBypassed = roomBypassed,
                    PreflightOk = pf.Ok,
                    PreflightIssues = pf.Issues,
                    Mic = new ProbeMicStatus
                    {
                        Secure = mic.Secure,
                        MicOk = mic.MicOk,
                        SampleRate = mic.SampleRate,
                        ProcessingOff = mic.ProcessingOff,
                        BadFlags = mic.BadFlags,
                        RmsDb = mic.RmsDb,
                        Clipping = mic.Clipping,
                        UpdatedAt = mic.UpdatedAt,
                        UpdatedUtc = mic.UpdatedUtc
                    },
                    ProbeResult = probeResult,
                    Seats = seats.ToList(),
                    Learning = learning,
                    ActiveSeat = rtActive || roomBypassed ? (inFile > 0 ? inFile : -1) : 0,
                    RoomTxtExists = rtExists,
                    RoomTxtActive = rtActive,
                    RoomTxtPath = rtPath,
                    LastBy = lastBy,
                    Error = error,
                    UploadedBytes = uploadedBytes,
                    UploadTotalBytes = uploadTotalBytes
                };
            }
        }

        string SeatsFile { get { return string.IsNullOrEmpty(dataDir) ? "" : Path.Combine(dataDir, "seats.txt"); } }

        /// <summary>A name fit for the file, the screen and its [buttons].</summary>
        public static string CleanName(string name, int id)
        {
            string n = Regex.Replace(name ?? "", @"[\p{C}\[\]""\\<>|]", " ").Trim();
            if (n.Length > 16) n = n.Substring(0, 16).Trim();
            return n.Length > 0 ? n : "Seat " + id;
        }

        /// <summary>Works the correction out from the recording (about 4 s).</summary>
        static void Learn(SavedSeat s)
        {
            try
            {
                int sr; float[] mono = RoomDsp.ReadWavMono(s.Wav, out sr);
                s.Heard = RoomProbeAnalyzer.AnalyzeSeat(ProbeSignal.BuildPlan(s.LayoutCh, s.Quick, true, s.PeakDb), mono, sr, s.Id, s.Wav);
                s.Fix = RoomProbeAnalyzer.Aggregate(s.LayoutCh, new List<ProbeSeatRecord> { s.Heard });
            }
            catch (Exception ex) { s.Heard = null; s.Fix = new RoomAnalysis { Error = "the recording can't be read: " + ex.Message }; }
        }

        static string Num(double v) { return v.ToString("0.###", CultureInfo.InvariantCulture); }

        /// <summary>What was heard, as one field of seats.txt: name,arrival,level,direct,snr;...</summary>
        static string HeardText(SavedSeat s)
        {
            if (s.Heard == null || !s.Fix.Ok) return "0\t";
            return RoomProbeAnalyzer.Version + "\t" + string.Join(";", s.Heard.Channels.Where(c => c.Valid && !c.IsPair).Select(c => string.Join(",", new[] { c.Name, Num(c.ArrivalMs), Num(c.LevelDb), Num(c.DirectDb), Num(c.SnrDb) })).ToArray());
        }

        static ProbeSeatRecord HeardFrom(string text, int id)
        {
            var r = new ProbeSeatRecord { Seat = id };
            foreach (string part in text.Split(';'))
            {
                var f = part.Split(','); var v = new double[4]; if (f.Length != 5) return null;
                for (int i = 0; i < 4; i++) if (!double.TryParse(f[i + 1], NumberStyles.Float, CultureInfo.InvariantCulture, out v[i])) return null;
                r.Channels.Add(new ProbeChannelMeas { Name = f[0], IsLfe = f[0] == "LFE", ArrivalMs = v[0], LevelDb = v[1], DirectDb = v[2], SnrDb = v[3], Valid = true });
            }
            return r;
        }

        /// <summary>Reads the saved seats. Those measured by an older version are learned anew from their recordings, in the background.</summary>
        public void Load()
        {
            var l = new List<SavedSeat>();
            try
            {
                foreach (string line in File.Exists(SeatsFile) ? File.ReadAllLines(SeatsFile, Encoding.UTF8) : new string[0])
                {
                    var f = line.Split('\t'); int id; DateTime at; double pk;
                    if (line.StartsWith("#") || f.Length < 7 || !int.TryParse(f[0], out id) || id < 1 || id > 9 || l.Any(x => x.Id == id)) continue;
                    DateTime.TryParse(f[3], CultureInfo.InvariantCulture, DateTimeStyles.None, out at);
                    if (!double.TryParse(f[6], NumberStyles.Float, CultureInfo.InvariantCulture, out pk)) pk = -18;
                    var s = new SavedSeat { Id = id, Name = CleanName(f[1], id), Wav = f[2], Measured = at, LayoutCh = f[4] == "8" ? 8 : 6, Quick = f[5] == "quick", PeakDb = pk };
                    if (f.Length > 8 && f[7] == RoomProbeAnalyzer.Version.ToString() && (s.Heard = HeardFrom(f[8], id)) != null) s.Fix = RoomProbeAnalyzer.Aggregate(s.LayoutCh, new List<ProbeSeatRecord> { s.Heard });
                    l.Add(s);
                }
            }
            catch (Exception ex) { Emit("saved seats can't be read: " + ex.Message, Col.Red); }
            l = l.OrderBy(x => x.Id).ToList();
            lock (gate) { seats = l; learning = l.Any(x => x.Heard == null); currentSeat = FreeSeat(); seq++; }
            if (l.Count == 0) return;
            new Thread((ThreadStart)delegate
            {
                var old = l.Where(x => x.Heard == null).ToList();
                foreach (var o in old)
                {
                    var s = o.Named(o.Name); Learn(s);
                    lock (gate) { seats = seats.Select(x => { if (x.Id != s.Id || x.Wav != s.Wav) return x; s.Name = x.Name; return s; }).ToList(); seq++; }
                }
                List<SavedSeat> now; lock (gate) { learning = false; now = seats; seq++; }
                if (old.Count > 0) { Save(now); Emit(old.Count + " seat" + (old.Count == 1 ? "" : "s") + " learned from the recordings", Col.DarkCyan); }
                string rt = getRoomTxtPath != null ? getRoomTxtPath() : "", err; int opt, id = RoomTxtStore.SeatIn(rt, out opt), code; bool ex2, act;
                RoomTxtStore.Inspect(rt, out ex2, out act);
                if (act && id > 0 && opt < RoomProbeAnalyzer.Version && UseSeat(id, "relearned", out err, out code)) { }
            }) { IsBackground = true, Name = "RoomfillLearn", Priority = ThreadPriority.BelowNormal }.Start();
        }

        // Call under gate.
        int FreeSeat() { for (int i = 1; i <= 9; i++) if (!seats.Any(x => x.Id == i)) return i; return 9; }

        void Save(List<SavedSeat> l)
        {
            if (SeatsFile.Length == 0) return;
            try
            {
                var sb = new StringBuilder("# Roomfill's seats: number, name, recording, measured, channels, sweep, level, analysis version, what was heard. Deleting a line's last two fields makes Roomfill learn it from the recording again.\r\n");
                foreach (var s in l) sb.Append(string.Join("\t", new[] { s.Id.ToString(), s.Name, s.Wav, s.Measured.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture), s.LayoutCh.ToString(), s.Quick ? "quick" : "full", s.PeakDb.ToString("0.0", CultureInfo.InvariantCulture), HeardText(s) })).Append("\r\n");
                File.WriteAllText(SeatsFile + ".new", sb.ToString(), new UTF8Encoding(false));
                if (File.Exists(SeatsFile)) File.Delete(SeatsFile);
                File.Move(SeatsFile + ".new", SeatsFile);
            }
            catch (Exception ex) { Emit("seats not saved: " + ex.Message, Col.Red); }
        }

        /// <summary>Corrects the sound for one seat, or for none (0).</summary>
        public bool UseSeat(int id, string by, out string err, out int code)
        {
            err = ""; code = 409;
            Ctx c = null; try { if (getCtx != null) c = getCtx(); } catch { }
            if (Locked) { err = "sound probe is busy"; return false; }
            string other = OtherBusyReason(); if (other.Length > 0) { err = other; return false; }
            string rt = getRoomTxtPath != null ? getRoomTxtPath() : "";
            if (id == 0)
            {
                bool ex, act; RoomTxtStore.Inspect(rt, out ex, out act);
                if (act && !RoomTxtStore.SetEnabled(rt, false, out err)) return false;
                Emit("seat correction off (" + by + ")", Col.Yellow);
                code = 200; return true;
            }
            SavedSeat s; lock (gate) s = seats.FirstOrDefault(x => x.Id == id);
            if (s == null) { err = "seat " + id + " is not measured yet"; code = 404; return false; }
            if (!s.Fix.Ok) { err = s.Name + ": " + s.Fix.Error; return false; }
            if (c != null && c.Suspended) { err = "Roomfill is suspended"; return false; }
            int now = TestSignal.EvaluatePreflight(c).LayoutCh;
            if ((now == 6 || now == 8) && now != s.LayoutCh) { err = s.Name + " was measured in " + (s.LayoutCh == 8 ? "7.1" : "5.1") + ": measure it again"; return false; }
            string bak;
            lock (pathGate) if (!RoomTxtStore.Apply(rt, ProbeSignal.BuildRoomTxt(s.Fix, DateTime.Now, s.Id, s.Name), out bak, out err)) return false;
            lock (gate) { lastBy = by; seq++; }
            Emit("sound corrected for " + s.Name + " (" + by + ")", Col.Green);
            code = 200; return true;
        }

        /// <summary>Off, then each usable seat in turn. Says what it did.</summary>
        public string NextSeat(string by)
        {
            var st = Snapshot(); string err; int code;
            var ok = st.Seats.Where(x => x.Fix.Ok).ToList();
            if (ok.Count == 0) return st.Learning ? "learning the saved seats, a moment..." : "no measured seat yet: [M] room check first";
            var next = st.ActiveSeat < 0 ? null : ok.FirstOrDefault(x => x.Id > st.ActiveSeat);
            if (!UseSeat(next != null ? next.Id : 0, by, out err, out code)) return err;
            return next != null ? "corrected for " + next.Name + " (PC sound only)" : "seat correction off";
        }

        public bool RenameSeat(int id, string name, out string err)
        {
            err = ""; List<SavedSeat> l;
            lock (gate)
            {
                if (!seats.Any(x => x.Id == id)) { err = "no such seat"; return false; }
                name = CleanName(name, id);
                seats = l = seats.Select(x => x.Id == id ? x.Named(name) : x).ToList(); seq++;
            }
            Save(l); return true;
        }

        /// <summary>Takes a seat off the list. Its recording stays on the disk.</summary>
        public bool RemoveSeat(int id, string by, out string err)
        {
            int code; err = "";
            if (Snapshot().ActiveSeat == id && !UseSeat(0, by, out err, out code)) return false;
            List<SavedSeat> l;
            lock (gate)
            {
                if (!seats.Any(x => x.Id == id)) { err = "no such seat"; return false; }
                seats = l = seats.Where(x => x.Id != id).ToList(); currentSeat = FreeSeat(); seq++;
            }
            Save(l); return true;
        }

        /// <summary>True while a run plays or still has the mode / room.txt switched away.</summary>
        public bool Locked
        {
            get { lock (gate) return pathUsers > 0 || phase == "probing" || phase == "playing" || phase == "analyzing"; }
        }

        string OtherBusyReason()
        {
            try { return OtherBusy != null ? (OtherBusy() ?? "") : ""; } catch { return ""; }
        }

        // Call under gate. The dashboard's mode lags a restore by a refresh, so keep the known one until it settles.
        void CapturePrevMode(string current)
        {
            if (pathUsers == 0 && (DateTime.UtcNow - restoredUtc).TotalMilliseconds > 1000) prevMode = current;
        }

        void StartWorker(string name, ThreadStart body)
        {
            lock (gate) pathUsers++;
            worker = new Thread((ThreadStart)delegate
            {
                try
                {
                    lock (pathGate)
                    {
                        try { body(); }
                        finally { RestoreAudioPath(); }
                    }
                }
                finally { lock (gate) { pathUsers--; seq++; } }
            }) { IsBackground = true, Name = name };
            worker.Start();
        }

        public void UpdateMic(bool secure, bool micOk, int sampleRate, bool processingOff, string badFlags, double rmsDb, bool clipping)
        {
            lock (gate)
            {
                mic.Secure = secure;
                mic.MicOk = micOk;
                mic.SampleRate = sampleRate;
                mic.ProcessingOff = processingOff;
                mic.BadFlags = badFlags ?? "";
                mic.RmsDb = rmsDb;
                mic.Clipping = clipping;
                mic.UpdatedAt = DateTime.Now.ToString("HH:mm:ss");
                mic.UpdatedUtc = DateTime.UtcNow;
                seq++;
            }
        }

        public bool StartLevelProbe(double? requestedDb, string by, out string err, out int code)
        {
            err = ""; code = 200;
            Ctx c = null;
            try { if (getCtx != null) c = getCtx(); } catch { }
            var pf = TestSignal.EvaluatePreflight(c);
            string other = OtherBusyReason();
            if (other.Length > 0) { err = other; code = 409; return false; }
            int myRun;
            double levelDb;
            string origMode;
            lock (gate)
            {
                if (phase == "probing" || phase == "playing" || phase == "analyzing")
                {
                    err = "sound probe is busy"; code = 409; return false;
                }
                if (!pf.Ok)
                {
                    err = string.Join("; ", pf.Issues.ToArray()); code = 409; return false;
                }
                levelDb = ProbeSignal.ClampProbeDb(requestedDb.HasValue ? requestedDb.Value : probeLevelDb);
                probeLevelDb = levelDb;
                layoutCh = pf.LayoutCh;
                mask = TestSignal.MaskFor(layoutCh);
                CapturePrevMode(pf.CurrentMode);
                origMode = prevMode;
                runGen++;
                myRun = runGen;
                cancelRun = false;
                cancelPlay = false;
                playing = true;
                phase = "probing";
                activeChannel = "FL+FR";
                progressPct = 0;
                error = "";
                lastBy = by ?? "phone";
                seq++;
            }

            Emit("room probe: level check at " + levelDb.ToString("0", CultureInfo.InvariantCulture) + " dBFS", Col.Cyan);
            int chCount = pf.LayoutCh;
            StartWorker("RoomfillProbeLevel", delegate { RunProbeWorker(myRun, origMode, chCount, levelDb); });
            return true;
        }

        void RunProbeWorker(int myRun, string origMode, int chCount, double levelDb)
        {
            if (!PrepareAudioPath(myRun, origMode)) return;
            byte[] pcm = ProbeSignal.BuildLevelProbePcm16(chCount, levelDb);
            bool cancelled; string playErr;
            bool ok = player.PlayPcm16(pcm, chCount, ProbeSignal.SampleRate, TestSignal.MaskFor(chCount), delegate { return cancelPlay || cancelRun || myRun != runGen; }, out cancelled, out playErr);
            lock (gate)
            {
                if (myRun != runGen) return;
                playing = false;
                activeChannel = "";
                if (!ok && !cancelled)
                {
                    phase = "error";
                    error = playErr;
                    seq++;
                    Emit("room probe error: " + playErr, Col.Red);
                    return;
                }
                if (!cancelRun && phase == "probing")
                {
                    phase = "ready";
                    progressPct = 100;
                    seq++;
                }
            }
        }

        /// <summary>300 Hz to 8 kHz, where the sweeps are timed. Measured 2026-12-22: sweeps 15 dB over the room there read cleanly.</summary>
        const double GoodSnrDb = 6.0;

        public void RecordProbeResult(double noiseDb, double probeDb, double snrDb)
        {
            lock (gate)
            {
                probeResult = new ProbeLevelResult
                {
                    LevelDb = probeLevelDb,
                    NoiseDb = noiseDb,
                    ProbeDb = probeDb,
                    SnrDb = snrDb,
                    Ok = snrDb >= GoodSnrDb,
                    At = DateTime.Now.ToString("HH:mm:ss")
                };
                if (probeResult.Ok)
                {
                    // Set sweep peak based on probe level (+14 to +22 dB, clamped -24..-12 dBFS peak)
                    sweepPeakDb = Math.Max(-24.0, Math.Min(-12.0, probeLevelDb + 16.0));
                }
                seq++;
            }
            Emit("room probe SNR: " + snrDb.ToString("0.0", CultureInfo.InvariantCulture) + " dB" + (snrDb >= GoodSnrDb ? " (good)" : " (low, step up +6 dB)"), snrDb >= GoodSnrDb ? Col.Green : Col.Yellow);
        }

        public bool StartSeatPlay(int seatNum, bool quick, string by, out string err, out int code, string name = "")
        {
            err = ""; code = 200;
            if (seatNum < 1 || seatNum > 9) { err = "seat must be 1..9"; code = 400; return false; }
            Ctx c = null;
            try { if (getCtx != null) c = getCtx(); } catch { }
            var pf = TestSignal.EvaluatePreflight(c);
            string other = OtherBusyReason();
            if (other.Length > 0) { err = other; code = 409; return false; }
            int myRun;
            string origMode;
            ProbePlan plan;
            lock (gate)
            {
                if (phase == "probing" || phase == "playing" || phase == "analyzing")
                {
                    err = "sound probe is busy"; code = 409; return false;
                }
                if (!pf.Ok)
                {
                    err = string.Join("; ", pf.Issues.ToArray()); code = 409; return false;
                }
                layoutCh = pf.LayoutCh;
                mask = TestSignal.MaskFor(layoutCh);
                quickMode = quick;
                currentSeat = seatNum;
                newName = name ?? "";
                plan = ProbeSignal.BuildPlan(layoutCh, quickMode, true, sweepPeakDb);
                currentPlan = plan;
                CapturePrevMode(pf.CurrentMode);
                origMode = prevMode;
                runGen++;
                myRun = runGen;
                cancelRun = false;
                cancelPlay = false;
                playing = true;
                phase = "playing";
                progressPct = 0;
                activeChannel = plan.Blocks[0].Name;
                error = "";
                lastBy = by ?? "phone";
                seq++;
            }

            Emit("room probe: playing seat " + seatNum + " sweep (" + layoutCh + " ch, " + (quick ? "quick" : "full") + ")", Col.Cyan);
            StartWorker("RoomfillProbeSweep", delegate { RunSweepWorker(myRun, origMode, plan, seatNum); });
            return true;
        }

        void RunSweepWorker(int myRun, string origMode, ProbePlan plan, int seatNum)
        {
            if (!PrepareAudioPath(myRun, origMode)) return;
            byte[] pcm = ProbeSignal.BuildSweepPcm16(plan);
            var sw = System.Diagnostics.Stopwatch.StartNew();
            int totalMs = (int)((double)plan.TotalFrames / plan.SampleRate * 1000.0);

            // Progress updater thread
            var progDone = new ManualResetEvent(false);
            ThreadPool.QueueUserWorkItem(delegate
            {
                while (!progDone.WaitOne(150))
                {
                    if (cancelRun || myRun != runGen) break;
                    long curFrame = (long)(sw.Elapsed.TotalSeconds * plan.SampleRate);
                    int pct = totalMs > 0 ? Math.Max(0, Math.Min(99, (int)(sw.Elapsed.TotalMilliseconds * 100.0 / totalMs))) : 0;
                    string chName = "";
                    foreach (var b in plan.Blocks)
                    {
                        if (curFrame >= b.RefStart && curFrame < b.BlockEnd) { chName = b.Name; break; }
                    }
                    lock (gate)
                    {
                        if (myRun == runGen && phase == "playing")
                        {
                            progressPct = pct;
                            if (chName.Length > 0) activeChannel = chName;
                        }
                    }
                }
            });

            bool cancelled; string playErr;
            bool ok = player.PlayPcm16(pcm, plan.Channels, plan.SampleRate, plan.Mask, delegate { return cancelPlay || cancelRun || myRun != runGen; }, out cancelled, out playErr);
            progDone.Set();

            lock (gate)
            {
                if (myRun != runGen) return;
                playing = false;
                activeChannel = "";
                if (!ok && !cancelled)
                {
                    phase = "error";
                    error = playErr;
                    seq++;
                    Emit("room probe error: " + playErr, Col.Red);
                    return;
                }
                if (!cancelRun && phase == "playing")
                {
                    phase = "uploading";
                    progressPct = 100;
                    seq++;
                }
            }
        }

        // Runs under pathGate; StartWorker always calls RestoreAudioPath afterwards, whatever happens here.
        bool PrepareAudioPath(int myRun, string origMode)
        {
            if (cancelRun || myRun != runGen) return false;
            string rtPath = "";
            try { if (getRoomTxtPath != null) rtPath = getRoomTxtPath() ?? ""; } catch { }
            bool ex, act;
            RoomTxtStore.Inspect(rtPath, out ex, out act);
            if (ex && act)
            {
                string berr;
                if (!RoomTxtStore.SetEnabled(rtPath, false, out berr))
                {
                    FailRun(myRun, "could not bypass room.txt before measuring: " + berr);
                    return false;
                }
                lock (gate) roomBypassed = true;
            }

            if (origMode != "off" && setMode != null)
            {
                // Marked first: a switch that fails or times out may still have taken effect.
                lock (gate) { switchedOff = true; modeRestored = false; restoreMode = origMode; }
                bool ok = false;
                try { ok = setMode("off"); } catch { ok = false; }
                if (cancelRun || myRun != runGen) return false;
                if (!ok)
                {
                    FailRun(myRun, "failed to switch Roomfill to off before measuring");
                    return false;
                }
                for (int i = 0; i < 15; i++)
                {
                    if (cancelRun || myRun != runGen) return false;
                    Thread.Sleep(20);
                }
            }
            return true;
        }

        void FailRun(int myRun, string why)
        {
            lock (gate)
            {
                if (myRun != runGen || cancelRun) return;
                phase = "error";
                playing = false;
                activeChannel = "";
                error = why;
                seq++;
            }
            Emit(why, Col.Red);
        }

        void RestoreAudioPath()
        {
            bool doMode, doRoom;
            string mode;
            lock (gate)
            {
                doMode = switchedOff; switchedOff = false; mode = restoreMode;
                doRoom = roomBypassed; roomBypassed = false;
            }
            if (doRoom)
            {
                string rtPath = "", e = "";
                try { if (getRoomTxtPath != null) rtPath = getRoomTxtPath() ?? ""; } catch { }
                if (!RoomTxtStore.SetEnabled(rtPath, true, out e))
                    Emit("room probe could not re-enable room.txt: " + e, Col.Red);
            }
            if (doMode && setMode != null)
            {
                bool ok = false;
                try { ok = setMode(mode); } catch { ok = false; }
                lock (gate) { modeRestored = ok; restoredUtc = DateTime.UtcNow; seq++; }
                if (ok) Emit("room probe restored mode -> " + mode, Col.DarkCyan);
                else Emit("room probe could not restore mode -> " + mode, Col.Red);
            }
        }

        public bool HandleUploadChunk(int seatNum, long offset, long total, bool done, byte[] chunk, out string err, out int code)
        {
            err = ""; code = 200;
            if (seatNum < 1 || seatNum > 9) { err = "invalid seat number"; code = 400; return false; }
            if (chunk == null || chunk.Length == 0) { err = "empty upload chunk"; code = 400; return false; }
            if (chunk.Length > 2 * 1024 * 1024) { err = "chunk too large (max 2 MB)"; code = 413; return false; }
            if (total > 32 * 1024 * 1024 || offset < 0 || offset + chunk.Length > 32 * 1024 * 1024)
            {
                err = "recording too large (max 32 MB)"; code = 413; return false;
            }

            string path;
            ProbePlan planCopy;
            lock (gate)
            {
                if (string.IsNullOrEmpty(sessionDir))
                {
                    string baseDir = string.IsNullOrEmpty(dataDir) ? Path.GetTempPath() : Path.Combine(dataDir, "room");
                    sessionDir = Path.Combine(baseDir, sessionId);
                }
                if (!Directory.Exists(sessionDir)) Directory.CreateDirectory(sessionDir);

                FileStream fs;
                if (offset == 0 || !activeUploads.TryGetValue(seatNum, out fs))
                {
                    if (activeUploads.TryGetValue(seatNum, out fs)) { try { fs.Dispose(); } catch { } activeUploads.Remove(seatNum); }
                    path = Path.Combine(sessionDir, "seat-" + seatNum + "-" + DateTime.Now.ToString("HHmmss") + ".wav");      // never over an earlier one
                    fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.Read);
                    activeUploads[seatNum] = fs;
                    uploadPaths[seatNum] = path;
                }
                else
                {
                    path = uploadPaths[seatNum];
                }
                fs.Position = offset;
                fs.Write(chunk, 0, chunk.Length);
                uploadedBytes = offset + chunk.Length;
                uploadTotalBytes = Math.Max(total, uploadedBytes);
                phase = "uploading";
                planCopy = currentPlan;
                seq++;

                if (done)
                {
                    fs.Flush();
                    fs.Dispose();
                    activeUploads.Remove(seatNum);
                }
            }

            if (done)
            {
                string finalPath = path;
                ProbePlan plan = planCopy ?? ProbeSignal.BuildPlan(layoutCh, quickMode, true, sweepPeakDb);
                Emit("room probe: received seat " + seatNum + " (" + (uploadedBytes / 1024) + " KB), analyzing...", Col.Cyan);
                ThreadPool.QueueUserWorkItem(delegate { Measured(seatNum, finalPath, plan); });
            }
            return true;
        }

        /// <summary>A new recording: replaces the seat's earlier one only if it can be used.</summary>
        void Measured(int id, string path, ProbePlan plan)
        {
            var s = new SavedSeat { Id = id, Wav = path, Measured = DateTime.Now, LayoutCh = plan.Channels, Quick = plan.SweepFrames == ProbeSignal.QuickSweepFrames, PeakDb = plan.SweepPeakDb };
            Learn(s);
            List<SavedSeat> l = null; bool had;
            lock (gate)
            {
                var old = seats.FirstOrDefault(x => x.Id == id); had = old != null;
                s.Name = had ? old.Name : CleanName(newName, id);
                if (s.Fix.Ok) { seats = l = seats.Where(x => x.Id != id).Concat(new[] { s }).OrderBy(x => x.Id).ToList(); currentSeat = FreeSeat(); }
                else error = s.Name + ": " + s.Fix.Error + (had ? ". The earlier measurement stays." : "");
                phase = "ready"; seq++;
            }
            if (l == null) { Emit(s.Name + " not measured: " + s.Fix.Error, Col.Yellow); return; }
            Save(l);
            Emit(s.Name + " measured. " + s.Fix.Summary, Col.Green);
            string err; int code;
            if (Snapshot().ActiveSeat == id && !UseSeat(id, "measured again", out err, out code)) Emit(err, Col.Yellow);
        }

        public void Abort(string by)
        {
            lock (gate)
            {
                cancelRun = true;
                cancelPlay = true;
                playing = false;
                activeChannel = "";
                if (phase == "probing" || phase == "playing" || phase == "analyzing")
                    phase = "aborted";
                lastBy = by ?? "tui";
                seq++;
            }
            player.Stop();
            Emit("room probe aborted (" + (by ?? "tui") + ")", Col.Yellow);
        }

        public void AbortAndWait()
        {
            lock (gate)
            {
                cancelRun = true;
                cancelPlay = true;
                playing = false;
                activeChannel = "";
                if (phase == "probing" || phase == "playing" || phase == "analyzing") phase = "aborted";
                foreach (var kv in activeUploads) { try { kv.Value.Dispose(); } catch { } }
                activeUploads.Clear();
            }
            player.Stop();
            // The worker restores the mode itself; a mode switch may take up to 15 s each way.
            if (worker != null) { try { worker.Join(32000); } catch { } }
        }

        void Emit(string text, Col c)
        {
            if (logEvent != null) { try { logEvent(text, c); } catch { } }
        }
    }

    public static class RoomProbeJson
    {
        /// <summary>The seats and what each correction does, for the switcher and its map.</summary>
        public static void Seats(StringBuilder sb, RoomProbeSnapshot s)
        {
            sb.Append(",\"activeSeat\":").Append(s.ActiveSeat).Append(",\"learning\":").Append(s.Learning ? "true" : "false").Append(",\"seats\":[");
            for (int i = 0; i < s.Seats.Count; i++)
            {
                var t = s.Seats[i]; var a = t.Fix;
                if (i > 0) sb.Append(',');
                sb.Append("{\"id\":").Append(t.Id).Append(",\"name\":").Append(Json.Esc(t.Name)).Append(",\"measured\":").Append(Json.Esc(t.Measured.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture)))
                  .Append(",\"ok\":").Append(a.Ok ? "true" : "false").Append(",\"error\":").Append(Json.Esc(a.Error)).Append(",\"summary\":").Append(Json.Esc(a.Summary)).Append(",\"notes\":[");
                for (int j = 0; j < a.Notes.Count; j++) { if (j > 0) sb.Append(','); sb.Append(Json.Esc(a.Notes[j])); }
                sb.Append("],\"fix\":{");
                for (int j = 0; j < a.Channels.Count; j++)
                {
                    if (j > 0) sb.Append(',');
                    sb.Append(Json.Esc(a.Channels[j].Name)).Append(":[").Append(Json.Num(a.Channels[j].TrimDb)).Append(',').Append(Json.Num(a.Channels[j].DelayMs)).Append(']');
                }
                sb.Append("}}");
            }
            sb.Append(']');
        }

        public static string ToJson(RoomProbeSnapshot s)
        {
            if (s == null) return "{\"ok\":true,\"phase\":\"idle\",\"active\":false}";
            var sb = new StringBuilder(2048);
            sb.Append("{\"ok\":true");
            sb.Append(",\"phase\":").Append(Json.Esc(s.Phase));
            sb.Append(",\"active\":").Append(s.Active ? "true" : "false");
            sb.Append(",\"seq\":").Append(s.Seq);
            sb.Append(",\"sessionId\":").Append(Json.Esc(s.SessionId));
            sb.Append(",\"layoutCh\":").Append(s.LayoutCh);
            sb.Append(",\"mask\":").Append(Json.Esc(s.MaskHex));
            sb.Append(",\"currentSeat\":").Append(s.CurrentSeat);
            sb.Append(",\"probeLevelDb\":").Append(Json.Num(s.ProbeLevelDb));
            sb.Append(",\"sweepPeakDb\":").Append(Json.Num(s.SweepPeakDb));
            sb.Append(",\"quickMode\":").Append(s.QuickMode ? "true" : "false");
            sb.Append(",\"activeChannel\":").Append(Json.Esc(s.ActiveChannel));
            sb.Append(",\"progressPct\":").Append(s.ProgressPct);
            sb.Append(",\"playing\":").Append(s.Playing ? "true" : "false");
            sb.Append(",\"prevMode\":").Append(Json.Esc(s.PrevMode));
            sb.Append(",\"modeRestored\":").Append(s.ModeRestored ? "true" : "false");
            sb.Append(",\"preflightOk\":").Append(s.PreflightOk ? "true" : "false");
            sb.Append(",\"preflightIssues\":[");
            for (int i = 0; i < s.PreflightIssues.Count; i++) { if (i > 0) sb.Append(','); sb.Append(Json.Esc(s.PreflightIssues[i])); }
            sb.Append("],\"roomTxtExists\":").Append(s.RoomTxtExists ? "true" : "false");
            sb.Append(",\"roomTxtActive\":").Append(s.RoomTxtActive ? "true" : "false");
            sb.Append(",\"error\":").Append(Json.Esc(s.Error));
            sb.Append(",\"uploadedBytes\":").Append(s.UploadedBytes);
            sb.Append(",\"uploadTotalBytes\":").Append(s.UploadTotalBytes);

            var m = s.Mic ?? new ProbeMicStatus();
            sb.Append(",\"mic\":{\"secure\":").Append(m.Secure ? "true" : "false")
              .Append(",\"micOk\":").Append(m.MicOk ? "true" : "false")
              .Append(",\"sampleRate\":").Append(m.SampleRate)
              .Append(",\"processingOff\":").Append(m.ProcessingOff ? "true" : "false")
              .Append(",\"badFlags\":").Append(Json.Esc(m.BadFlags))
              .Append(",\"rmsDb\":").Append(Json.Num(m.RmsDb))
              .Append(",\"clipping\":").Append(m.Clipping ? "true" : "false")
              .Append(",\"updatedAt\":").Append(Json.Esc(m.UpdatedAt)).Append('}');

            if (s.ProbeResult != null)
            {
                sb.Append(",\"probeResult\":{\"levelDb\":").Append(Json.Num(s.ProbeResult.LevelDb))
                  .Append(",\"noiseDb\":").Append(Json.Num(s.ProbeResult.NoiseDb))
                  .Append(",\"probeDb\":").Append(Json.Num(s.ProbeResult.ProbeDb))
                  .Append(",\"snrDb\":").Append(Json.Num(s.ProbeResult.SnrDb))
                  .Append(",\"ok\":").Append(s.ProbeResult.Ok ? "true" : "false")
                  .Append(",\"at\":").Append(Json.Esc(s.ProbeResult.At)).Append('}');
            }
            else sb.Append(",\"probeResult\":null");

            Seats(sb, s);
            sb.Append('}');
            return sb.ToString();
        }
    }

    public static class RoomProbeSelfTest
    {
        public static int Run()
        {
            int fail = 0;

            // 1. Probe level safety clamping
            Check("room: probe clamps floor to -40 dBFS", Math.Abs(ProbeSignal.ClampProbeDb(-80) - (-40.0)) < 1e-6, ref fail);
            Check("room: probe clamps ceiling to -12 dBFS", Math.Abs(ProbeSignal.ClampProbeDb(0) - (-12.0)) < 1e-6, ref fail);

            // 2. Plan layout & ordering (5.1 + FL+FR pair)
            var plan = ProbeSignal.BuildPlan(6, true, true, -18.0);
            Check("room: 5.1 plan has 7 blocks (6 + pair)", plan.Blocks.Count == 7 && plan.Blocks[6].IsPair, ref fail);

            // 3. Synthetic room recovery test (known delays + gains + phone clock offset + 150 ppm drift)
            var synthPlan = new ProbePlan
            {
                SampleRate = 48000,
                Channels = 6,
                Mask = 0x60Fu,
                LeadFrames = 9600,
                RefFrames = 14400,
                GapFrames = 4800,
                SweepFrames = 32768,
                DecayFrames = 9600,
                SweepPeakDb = -18.0,
                LfePeakDb = -24.0
            };
            int pos = synthPlan.LeadFrames;
            foreach (var sp in TestSignal.OrderFor(6))
            {
                var b = new ProbeChannel
                {
                    Name = sp.Name, Label = sp.Label, Slot = sp.Slot, IsLfe = sp.Name == "LFE",
                    RefStart = pos, SweepStart = pos + synthPlan.RefFrames + synthPlan.GapFrames
                };
                b.SweepEnd = b.SweepStart + synthPlan.SweepFrames;
                b.BlockEnd = b.SweepEnd + synthPlan.DecayFrames;
                synthPlan.Blocks.Add(b);
                pos = b.BlockEnd;
            }
            synthPlan.TotalFrames = pos + 9600;

            var delaysMs = new Dictionary<string, double> { { "FL", 0.0 }, { "C", 1.5 }, { "FR", 0.4 }, { "SR", 5.2 }, { "SL", 5.0 }, { "LFE", 8.5 } };
            var gainsDb = new Dictionary<string, double> { { "FL", -2.0 }, { "C", -1.0 }, { "FR", -2.5 }, { "SR", -6.0 }, { "SL", -5.5 }, { "LFE", -3.0 } };

            double offsetSamples = 0.420 * 48000.0; // 420 ms phone start offset
            double drift = 1.0 + 150e-6;            // +150 ppm phone clock drift
            byte[] pcm = ProbeSignal.BuildSweepPcm16(synthPlan);
            int totalPc = synthPlan.TotalFrames;
            int totalPhone = (int)Math.Ceiling((totalPc + 12000) * drift + offsetSamples);
            Func<Dictionary<string, double>, Dictionary<string, double>, int, float[]> record = delegate(Dictionary<string, double> delays, Dictionary<string, double> gains, int skipAt)
            {
            var phoneBuf = new float[totalPhone];
            var rng = new Random(42);
            // Simulate acoustic sum with per-channel delay & gain + clock offset/drift + low noise
            double[] pcMono = new double[totalPc + 2000];
            foreach (var b in synthPlan.Blocks)
            {
                double flDelay = delays["FL"] * 48.0;
                double flGain = Math.Pow(10.0, gains["FL"] / 20.0);
                for (int i = 0; i < synthPlan.RefFrames; i++)
                {
                    int off = ((b.RefStart + i) * 6 + 0) * 2;
                    short s = (short)(pcm[off] | (pcm[off + 1] << 8));
                    int dst = b.RefStart + i + (int)Math.Round(flDelay);
                    if (dst < pcMono.Length) pcMono[dst] += (s / 32767.0) * flGain;
                }
                double chDelay = delays[b.Name] * 48.0;
                double chGain = Math.Pow(10.0, gains[b.Name] / 20.0);
                for (int i = 0; i < synthPlan.SweepFrames; i++)
                {
                    int off = ((b.SweepStart + i) * 6 + b.Slot) * 2;
                    short s = (short)(pcm[off] | (pcm[off + 1] << 8));
                    int dst = b.SweepStart + i + (int)Math.Round(chDelay);
                    if (dst < pcMono.Length) pcMono[dst] += (s / 32767.0) * chGain;
                }
            }
            for (int n = 0; n < totalPhone; n++)
            {
                double pcPos = (n - offsetSamples) / drift - (skipAt > 0 && n > skipAt ? 480 : 0);
                double v = 0;
                if (pcPos >= 0 && pcPos < pcMono.Length - 1)
                {
                    int idx = (int)Math.Floor(pcPos);
                    double f = pcPos - idx;
                    v = pcMono[idx] * (1.0 - f) + pcMono[idx + 1] * f;
                }
                v += (rng.NextDouble() - 0.5) * 0.0004;
                phoneBuf[n] = (float)v;
            }

            return phoneBuf;
            };
            var phoneBuf0 = record(delaysMs, gainsDb, 0);
            var seatRec = RoomProbeAnalyzer.AnalyzeSeat(synthPlan, phoneBuf0, 48000, 1, "");
            Check("room: clock model matched all 6 refs", seatRec.RefsMatched == 6 && string.IsNullOrEmpty(seatRec.Error), ref fail);
            Check("room: recovered clock drift within 20 ppm", Math.Abs(seatRec.ClockDriftPpm - 150.0) < 20.0, ref fail);

            var folded = RoomProbeAnalyzer.AnalyzeSeat(synthPlan, record(new Dictionary<string, double> { { "FL", 0 }, { "C", 0 }, { "FR", 0.4 }, { "SR", 0.4 }, { "SL", 0 }, { "LFE", 0 } },
                new Dictionary<string, double> { { "FL", -2 }, { "C", -5 }, { "FR", -2 }, { "SR", -5 }, { "SL", -5 }, { "LFE", -60 } }, 0), 48000, 1, "");
            Check("room: a stereo downmix is noticed and refused", folded.Error == RoomProbeAnalyzer.StereoError && !RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { folded }).Ok, ref fail);
            int inFr = (int)(offsetSamples + synthPlan.Blocks[2].SweepStart + 10000);
            var jump = RoomProbeAnalyzer.AnalyzeSeat(synthPlan, record(delaysMs, gainsDb, inFr), 48000, 1, "");
            Check("room: a 10 ms skip spoils only the speaker it hit", jump.Error == "" && jump.Channels.Where(x => !x.Valid).Select(x => x.Name).SequenceEqual(new[] { "FR" }) && jump.Channels.All(x => x.Name == "FR" || x.IsLfe || Math.Abs(x.ArrivalMs - delaysMs[x.Name]) < 0.1), ref fail);
            Check("room: noise alone is refused", RoomProbeAnalyzer.AnalyzeSeat(synthPlan, record(delaysMs, gainsDb.ToDictionary(x => x.Key, x => -120.0), 0), 48000, 1, "").Error.Length > 0, ref fail);

            var agg = RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { seatRec });
            Check("room: aggregate ok and safety verified", agg.Ok && agg.SafetyOk, ref fail);

            double maxDelayErr = 0.0;
            double maxGainErr = 0.0;
            double maxTrueDel = 5.2; // main channels max delay (excludes LFE)
            double minTrueGain = -6.0; // SR
            foreach (var c in agg.Channels.Where(x => !x.IsLfe))
            {
                double wantDelay = maxTrueDel - delaysMs[c.Name];
                double wantTrim = minTrueGain - gainsDb[c.Name];
                maxDelayErr = Math.Max(maxDelayErr, Math.Abs(c.DelayMs - wantDelay));
                maxGainErr = Math.Max(maxGainErr, Math.Abs(c.TrimDb - wantTrim));
            }
            Check("room: recovered delays within 0.1 ms (" + maxDelayErr.ToString("0.000", CultureInfo.InvariantCulture) + " ms)", maxDelayErr <= 0.1, ref fail);
            Check("room: recovered gains within 0.2 dB (" + maxGainErr.ToString("0.000", CultureInfo.InvariantCulture) + " dB)", maxGainErr <= 0.2, ref fail);

            // 4. Validator rejects positive gain & out-of-range delay
            List<string> iss;
            Check("room: validator rejects positive Preamp", !ProbeSignal.ValidateRoomTxt("Channel: FL\nPreamp: +1.5 dB\nDelay: 0 ms\n", out iss), ref fail);
            Check("room: validator rejects delay > 20 ms", !ProbeSignal.ValidateRoomTxt("Channel: FL\nPreamp: -1.0 dB\nDelay: 25.0 ms\n", out iss), ref fail);

            // 5. RoomTxtStore toggle round-trip + backup apply
            string tmp = Path.Combine(Path.GetTempPath(), "roomfill-rt-" + Guid.NewGuid().ToString("N") + ".txt");
            try
            {
                string bak, err;
                Check("room: Apply writes valid room.txt", RoomTxtStore.Apply(tmp, agg.ProposedRoomTxt, out bak, out err), ref fail);
                bool ex, act;
                RoomTxtStore.Inspect(tmp, out ex, out act);
                Check("room: Inspect reports active", ex && act, ref fail);
                Check("room: SetEnabled(false) comments out", RoomTxtStore.SetEnabled(tmp, false, out err), ref fail);
                RoomTxtStore.Inspect(tmp, out ex, out act);
                Check("room: Inspect reports bypassed", ex && !act, ref fail);
                Check("room: SetEnabled(true) restores", RoomTxtStore.SetEnabled(tmp, true, out err), ref fail);
                RoomTxtStore.Inspect(tmp, out ex, out act);
                Check("room: Inspect reports active again", ex && act, ref fail);
                string bak2;
                File.WriteAllText(tmp, "Preamp: -1 dB\r\n");
                Check("room: a hand-made room.txt is backed up", RoomTxtStore.Apply(tmp, agg.ProposedRoomTxt, out bak2, out err) && File.Exists(bak2), ref fail);
                if (File.Exists(bak2)) File.Delete(bak2);
            }
            finally { if (File.Exists(tmp)) File.Delete(tmp); }

            // 6. Controller preflight + state JSON
            var tv = new Endpoint { Id = "tv", Name = "INSIGNIA-TV", Desc = "INSIGNIA-TV", FormFactor = 9, Active = true };
            var au = new Snap { Default = tv, Target = tv, TargetCount = 1 };
            var ctx = new Ctx { Au = au, K = new KeeperInfo { Format = "5.1 (0x60F) 48000 Hz", Present = true, Hooked = true, HookKnown = true }, Mode = "ai" };
            var ctrl = new RoomProbeController(delegate { return ctx; }, delegate(string m) { return true; }, null, new NullPlayer(), "", delegate { return ""; });
            var snap = ctrl.Snapshot();
            string json = RoomProbeJson.ToJson(snap);
            Check("room: snapshot json ok", json.Contains("\"phase\":\"idle\"") && json.Contains("\"preflightOk\":true"), ref fail);

            // 7. Aggregation: unmeasured speaker refused, sub follows the fronts, readable spread note
            string[] names = { "FL", "C", "FR", "SR", "SL", "LFE" };
            var seat = new ProbeSeatRecord { Seat = 1 };
            foreach (string n in names)
            {
                bool rear = n == "SR" || n == "SL";
                seat.Channels.Add(new ProbeChannelMeas { Name = n, IsLfe = n == "LFE", ArrivalMs = rear ? 9 : 0, LevelDb = rear ? -26 : -20, SnrDb = 30, Valid = true });
            }
            var late = RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { seat });
            Check("room: LFE is delayed with the fronts", late.Ok && late.ProposedRoomTxt.Contains("Channel: LFE\r\nPreamp: -6.00 dB\r\nDelay: 9.00 ms"), ref fail);
            Check("room: says what is wrong at the seat", late.Summary == "Uncorrected, the rears are 9.0 ms late and 6.0 dB quieter here." && late.Notes.Count == 0 && late.RearShortDb < 0.01, ref fail);
            Func<double[], double[], RoomAnalysis> fix = delegate(double[] at, double[] lvl)
            {
                var sr = new ProbeSeatRecord { Seat = 1 };
                for (int i = 0; i < 6; i++) sr.Channels.Add(new ProbeChannelMeas { Name = names[i], IsLfe = i == 5, ArrivalMs = at[i], LevelDb = lvl[i], SnrDb = 40, Valid = true, DirectDb = names[i] == "SL" && lvl[4] < -83 ? -4.6 : 5 });
                return RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { sr });
            };
            Func<RoomAnalysis, string> trims = a => string.Join(" ", a.Channels.Select(c => c.TrimDb.ToString("0.0;-0.0;0.0", CultureInfo.InvariantCulture)).ToArray());
            // The owner's three seats, 2026-12-22: rears near and loud, rears a little weak, rears far too weak.
            var wall = fix(new[] { 0.06, -0.11, -0.02, -4.92, -5.43, 9.33 }, new[] { -78.6, -79.2, -78.6, -76.0, -75.6, -70.6 });
            var bed = fix(new[] { 0.08, -0.03, 0.08, -1.08, -1.64, 9.13 }, new[] { -77.2, -77.0, -76.5, -80.3, -79.6, -72.2 });
            var chair = fix(new[] { 0.2, -0.23, -0.16, 5.36, 5.56, 10.55 }, new[] { -76.6, -73.9, -73.3, -84.3, -83.4, -68.1 });
            Check("room: near rears are turned down, nothing else (" + trims(wall) + ")", trims(wall) == "-0.6 0.0 -0.6 -3.2 -3.6 -0.4" && wall.Notes.Count == 0, ref fail);
            Check("room: weak rears: the bar and the sub come down (" + trims(bed) + ")", trims(bed) == "-3.1 -3.3 -3.8 0.0 -0.7 -3.4" && bed.RearShortDb < 0.01, ref fail);
            Check("room: far too weak rears: the bar comes down 6 dB, balanced, and it says the rest (" + trims(chair) + ")", trims(chair) == "-4.0 -6.7 -7.3 0.0 -0.9 -6.0" && Math.Abs(chair.RearShortDb - 3.7) < 0.01
                && chair.Notes.Count == 2 && chair.Notes[0].Contains("4 dB too quiet") && chair.Notes[1].StartsWith("SL "), ref fail);
            Check("room: the channel names Equalizer APO knows", System.Text.RegularExpressions.Regex.Matches(chair.ProposedRoomTxt, @"^Channel: (L|C|R|SR|SL|LFE|all)\r$", RegexOptions.Multiline).Count == 7, ref fail);
            Check("room: written only for the layout it was measured in", chair.ProposedRoomTxt.Contains("If: inputChannelCount == 6") && chair.ProposedRoomTxt.TrimEnd().EndsWith("EndIf:"), ref fail);
            seat.Channels[2].Valid = false;
            var miss = RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { seat });
            Check("room: unmeasured FR is refused", !miss.Ok && !miss.SafetyOk && miss.Error.Contains("FR") && string.IsNullOrEmpty(miss.ProposedRoomTxt), ref fail);

            // 7b. Seats: measure, save, switch, name, start anew
            string dir = Path.Combine(Path.GetTempPath(), "roomfill-seats-" + Guid.NewGuid().ToString("N")), rtx = Path.Combine(dir, "room.txt");
            Directory.CreateDirectory(dir);
            try
            {
                Func<RoomProbeController> make = delegate { return new RoomProbeController(delegate { return ctx; }, delegate(string m) { return true; }, null, new NullPlayer(), dir, delegate { return rtx; }); };
                Action<RoomProbeController, Func<RoomProbeSnapshot, bool>> until = delegate(RoomProbeController q, Func<RoomProbeSnapshot, bool> done) { for (int i = 0; i < 3000 && !done(q.Snapshot()); i++) Thread.Sleep(10); };
                Action<RoomProbeController, int, float> upload = delegate(RoomProbeController q, int id, float gain)
                {
                    var pl = ProbeSignal.BuildPlan(6, true, true, -18.0); byte[] p6 = ProbeSignal.BuildSweepPcm16(pl); var mono = new float[pl.TotalFrames + 9600];
                    int[] lag = { 0, 10, 0, 40, 200, 230 }; float[] g = { 1, 1, 1, 1, 0.5f, 0.5f };      // FL FR C LFE SL SR
                    for (int i = 0; i < pl.TotalFrames; i++) for (int k = 0; k < 6; k++) { int o = (i * 6 + k) * 2; mono[i + lag[k]] += gain * g[k] * (short)(p6[o] | (p6[o + 1] << 8)) / 32768f; }
                    string w = Path.Combine(dir, "up.wav"), e; int cd; RoomDsp.WriteWavFloat32(w, mono, 48000); byte[] all = File.ReadAllBytes(w);
                    for (int o = 0; o < all.Length; o += 1 << 20) { var part = new byte[Math.Min(1 << 20, all.Length - o)]; Array.Copy(all, o, part, 0, part.Length); q.HandleUploadChunk(id, o, all.Length, o + part.Length >= all.Length, part, out e, out cd); }
                };
                string er; int cde;
                var a1 = make(); a1.StartSeatPlay(1, true, "test", out er, out cde, "\u041a\u0440\u0435\u0441\u043b\u043e [1]\t"); until(a1, q => !q.Active); upload(a1, 1, 0.1f); until(a1, q => q.Phase == "ready" && File.Exists(Path.Combine(dir, "seats.txt")));
                var s1 = a1.Snapshot();
                Check("seats: measured, named and kept", s1.Seats.Count == 1 && s1.Seats[0].Name == "\u041a\u0440\u0435\u0441\u043b\u043e  1" && s1.Seats[0].Fix.Ok && s1.CurrentSeat == 2 && File.Exists(Path.Combine(dir, "seats.txt")) && s1.ActiveSeat == 0, ref fail);
                Check("seats: used", a1.UseSeat(1, "test", out er, out cde) && a1.Snapshot().ActiveSeat == 1 && RoomTxtStore.Read(rtx).Contains("Preamp: -6.0"), ref fail);
                bool looking = true; int looks = 0; var eyes = Enumerable.Range(0, 3).Select(i => { var th = new Thread((ThreadStart)delegate { while (looking) { a1.Snapshot(); Interlocked.Increment(ref looks); } }) { IsBackground = true }; th.Start(); return th; }).ToList();
                int refused = 0; for (int i = 0; i < 100; i++) if (!a1.UseSeat(i % 2 == 0 ? 0 : 1, "test", out er, out cde)) refused++; looking = false; foreach (var th in eyes) th.Join();
                Check("seats: switching works while others look (" + looks + " looks, " + refused + " refused)", refused == 0 && looks > 20 && a1.Snapshot().ActiveSeat == 1, ref fail);
                Check("seats: an unknown one is refused", !a1.UseSeat(4, "test", out er, out cde) && cde == 404, ref fail);
                string first = s1.Seats[0].Wav; upload(a1, 1, 0f); until(a1, q => q.Error.Length > 0);
                Check("seats: a failed repeat leaves the old one and its recording", a1.Snapshot().Error.Contains("earlier measurement stays") && a1.Snapshot().Seats[0].Wav == first && a1.Snapshot().Seats[0].Fix.Ok && File.Exists(first), ref fail);
                a1.RenameSeat(1, "Wall", out er);
                Check("seats: the switch goes round", a1.NextSeat("t").Contains("off") && a1.Snapshot().ActiveSeat == 0 && a1.NextSeat("t").Contains("Wall") && a1.Snapshot().ActiveSeat == 1, ref fail);
                File.WriteAllText(rtx, RoomTxtStore.Read(rtx).Replace("# Optimizer: " + RoomProbeAnalyzer.Version, "# Optimizer: 1").Replace("Preamp: -6.0", "Preamp: -1.0"));
                string sf = Path.Combine(dir, "seats.txt"), cur = "\t" + RoomProbeAnalyzer.Version + "\tFL,"; bool kept = RoomTxtStore.Read(sf).Contains(cur);
                var a3 = make(); a3.Load(); Check("seats: a restart has them at once", kept && !a3.Snapshot().Learning && a3.Snapshot().Seats[0].Fix.Ok && a3.Snapshot().Seats[0].Fix.Summary == s1.Seats[0].Fix.Summary, ref fail);
                until(a3, q => RoomTxtStore.Read(rtx).Contains("Optimizer: " + RoomProbeAnalyzer.Version)); File.WriteAllText(rtx, RoomTxtStore.Read(rtx).Replace("# Optimizer: " + RoomProbeAnalyzer.Version, "# Optimizer: 1").Replace("Preamp: -6.0", "Preamp: -1.0"));
                File.WriteAllText(sf, RoomTxtStore.Read(sf).Replace(cur, "\t1\tFL,"));
                var a2 = make(); a2.Load(); Check("seats: an older analysis is learned anew", a2.Snapshot().Learning, ref fail); until(a2, q => !q.Learning && RoomTxtStore.Read(rtx).Contains("Optimizer: " + RoomProbeAnalyzer.Version));
                Check("seats: ... from the recording, and renews the correction in use", RoomTxtStore.Read(sf).Contains(cur) && a2.Snapshot().Seats.Count == 1 && a2.Snapshot().InUse != null && a2.Snapshot().InUse.Name == "Wall" && a2.Snapshot().Seats[0].Fix.Ok && RoomTxtStore.Read(rtx).Contains("Preamp: -6.0"), ref fail);
                var js = new StringBuilder(); RoomProbeJson.Seats(js, a2.Snapshot());
                Check("seats: json for the switcher", js.ToString().Contains("\"activeSeat\":1") && js.ToString().Contains("\"name\":\"Wall\"") && js.ToString().Contains("\"fix\":{\"FL\":[-6"), ref fail);
                Check("seats: removing the one in use turns it off, the recording stays", a2.RemoveSeat(1, "t", out er) && a2.Snapshot().ActiveSeat == 0 && a2.Snapshot().Seats.Count == 0 && File.Exists(first), ref fail);
                Check("seats: no litter of backups", Directory.GetFiles(dir, "*.bak-*").Length == 0, ref fail);
            }
            finally { try { Directory.Delete(dir, true); } catch { } }

            // 8. Mode and room.txt always come back (slow mode switch, like the real one)
            foreach (string how in new[] { "finish", "abort in switch", "abort in play", "quit in switch", "error", "switch fails", "restart" })
            {
                string rt = Path.Combine(Path.GetTempPath(), "roomfill-rt-" + Guid.NewGuid().ToString("N") + ".txt");
                File.WriteAllText(rt, "# roomfill-room-enabled=1\r\nChannel: FL\r\nPreamp: -1.00 dB\r\n");
                try
                {
                    var calls = new List<string>();
                    bool wrongModePlay = false;
                    var pl = new SlowPlayer { Fail = how == "error" };
                    pl.OnPlay = delegate { bool e2, a2; RoomTxtStore.Inspect(rt, out e2, out a2); lock (calls) { if (calls.LastOrDefault() != "off" || a2) wrongModePlay = true; } };
                    var rc = new RoomProbeController(delegate { return ctx; }, delegate(string m)
                    {
                        Thread.Sleep(120);
                        lock (calls) calls.Add(m);
                        return !(how == "switch fails" && m == "off");
                    }, null, pl, "", delegate { return rt; });
                    string e3; int c3;
                    bool ok = rc.StartLevelProbe(null, "test", out e3, out c3);
                    bool locked = rc.Locked;
                    if (how == "abort in switch") { Thread.Sleep(40); rc.Abort("test"); }
                    if (how == "abort in play") { Thread.Sleep(550); rc.Abort("test"); }
                    if (how == "quit in switch") { Thread.Sleep(40); rc.AbortAndWait(); }
                    if (how == "restart") { Thread.Sleep(40); rc.Abort("test"); ok &= rc.StartLevelProbe(null, "test", out e3, out c3); }
                    if (how != "quit in switch") for (int i = 0; i < 400 && rc.Locked; i++) Thread.Sleep(10);
                    bool ex2, act2;
                    RoomTxtStore.Inspect(rt, out ex2, out act2);
                    string got; lock (calls) got = string.Join(",", calls.ToArray());
                    string want = how == "restart" ? "off,ai,off,ai" : "off,ai";
                    Check("room: mode + room.txt restored (" + how + ")", ok && locked && !rc.Locked && got == want && act2 && !wrongModePlay, ref fail);
                }
                finally { if (File.Exists(rt)) File.Delete(rt); }
            }
            ctrl.RecordProbeResult(-98, -90, 8);
            Check("room: a probe 8 dB over the room is enough", ctrl.Snapshot().ProbeResult.Ok, ref fail);
            ctrl.RecordProbeResult(-98, -97, 1);
            Check("room: a probe lost in the room's noise is not", !ctrl.Snapshot().ProbeResult.Ok, ref fail);
            ctrl.OtherBusy = delegate { return "speaker test is running"; };
            string e4; int c4;
            Check("room: refuses to start during another test (409)", !ctrl.StartSeatPlay(1, true, "test", out e4, out c4) && c4 == 409, ref fail);
            return fail;
        }

        class SlowPlayer : ISpeakerPlayer
        {
            public bool Fail;
            public Action OnPlay;
            volatile bool stop;
            public bool PlayPcm16(byte[] pcm, int channels, int sampleRate, uint channelMask, Func<bool> shouldStop, out bool cancelled, out string error)
            {
                cancelled = false; error = ""; stop = false;
                if (OnPlay != null) OnPlay();
                if (Fail) { error = "test device error"; return false; }
                for (int i = 0; i < 40; i++) { if (stop || shouldStop()) { cancelled = true; return true; } Thread.Sleep(10); }
                return true;
            }
            public void Stop() { stop = true; }
        }

        class NullPlayer : ISpeakerPlayer
        {
            public bool PlayPcm16(byte[] pcm, int channels, int sampleRate, uint channelMask, Func<bool> shouldStop, out bool cancelled, out string error)
            { cancelled = false; error = ""; return true; }
            public void Stop() { }
        }

        static void Check(string name, bool ok, ref int fail)
        {
            Console.WriteLine((ok ? "PASS  " : "FAIL  ") + name);
            if (!ok) fail++;
        }
    }
}
'@
$DashSrc["Dialogue.cs"] = @'
// RoomfillDash, dialogue view: what the AI hears as speech, right now.
// A scrolling spectrogram of the stereo input (mid = (L+R)/2) with the AI's dialogue mask as a tint.
// Read-only, and it only costs anything while the view is open: DialogueTap runs a reader thread between
// Start() and Stop(), pulling the plugin's shared-memory rings (shm_layout.h) into its own ~12 s history.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO.MemoryMappedFiles;
using System.Linq;
using System.Text;
using System.Threading;

namespace RoomfillDash
{
    /// <summary>One picture's worth of data. [column, row]; row 0 is the lowest frequency.</summary>
    public class DialogueSnapshot
    {
        public int Cols, Frames, Dropped;
        public float[,] Db = new float[0, 0];       // dBFS (full-scale sine = 0); NaN = no audio for that moment
        public float[,] Mask = new float[0, 0];     // 0..1, energy-weighted; NaN = the AI had no say
        public double IdleSec = 1e9;                // since the last new frame
        public float Top = -20;                     // level drawn as full brightness
        public bool AnyMask;
    }

    public sealed class DialogueTap : IDisposable
    {
        public const int Hop = 480, Fft = 960, Bins = 481, Ring = 64, Rows = 40, History = 1200, PerCol = 10;
        public const double LoHz = 80, HiHz = 8000;
        const int OffInIdx = 512, OffMaskIdx = OffInIdx + 8 * Ring, OffInData = OffMaskIdx + 8 * Ring, OffMaskData = OffInData + 4 * Ring * 2 * Hop;
        public const int Size = OffMaskData + 4 * Ring * Bins;
        const int N = 1024;                         // the 960-sample window zero-padded to a power of two
        const int Settle = 14;                      // masks trail the audio by up to ~12 frames: draw only settled ones

        readonly Func<MemoryMappedViewAccessor> open;
        readonly object gate = new object();
        MemoryMappedViewAccessor v;
        Thread th; volatile bool stop;

        // history ring, by frame number
        readonly long[] idx = new long[History];
        readonly bool[] has = new bool[History];
        readonly float[,] pow = new float[History, Rows], msk = new float[History, Rows];
        readonly float[][] spec = new float[Ring][];      // full spectra of the newest frames, waiting for their mask
        long last = -1; int frames, dropped; DateTime lastNew = DateTime.MinValue; float top = -20;

        readonly float[] prevMid = new float[Hop], hopBuf = new float[2 * Hop], maskBuf = new float[Bins], win = new float[Fft];
        readonly double[] re = new double[N], im = new double[N], cos = new double[N / 2], sin = new double[N / 2];
        long prevIdx = -1; double norm; int rate = 48000;

        public DialogueTap() : this(OpenShared) { }
        public DialogueTap(Func<MemoryMappedViewAccessor> opener)
        {
            open = opener;
            double sum = 0;
            for (int i = 0; i < Fft; i++)
            {
                double s = Math.Sin(0.5 * Math.PI * (i + 0.5) / (Fft / 2));      // the same window as the plugin and the AI
                win[i] = (float)Math.Sin(0.5 * Math.PI * s * s); sum += win[i];
            }
            norm = 4 / (sum * sum);
            for (int i = 0; i < N / 2; i++) { cos[i] = Math.Cos(2 * Math.PI * i / N); sin[i] = -Math.Sin(2 * Math.PI * i / N); }
            for (int i = 0; i < Ring; i++) spec[i] = new float[N / 2 + 1];
            Clear();
        }

        static MemoryMappedViewAccessor OpenShared()
        {
            using (var m = MemoryMappedFile.OpenExisting(@"Global\RoomfillUpmix-v3", MemoryMappedFileRights.Read))
                return m.CreateViewAccessor(0, Size, MemoryMappedFileAccess.Read);
        }

        public bool Running { get { return th != null; } }
        public void Start()
        {
            if (th != null) return;
            lock (gate) Clear();
            stop = false;
            th = new Thread(Loop) { IsBackground = true, Name = "dialogue view" };
            th.Start();
        }
        public void Stop()
        {
            var t = th; if (t == null) return;
            stop = true; t.Join(2000); th = null;
            lock (gate) Close();
        }
        public void Dispose() { Stop(); lock (gate) Close(); }
        void Close() { if (v != null) { v.Dispose(); v = null; } }

        void Loop()
        {
            // The rings hold 0.64 s; 60 ms between pulls leaves plenty of slack.
            var reopen = DateTime.MinValue;
            while (!stop)
            {
                // With nothing coming in, let go now and then: a kept view would pin a mapping the audio engine has replaced.
                if (DateTime.UtcNow - lastNew > TimeSpan.FromSeconds(2) && DateTime.UtcNow > reopen)
                {
                    lock (gate) Close();
                    reopen = DateTime.UtcNow.AddSeconds(1);
                }
                Pull();
                Thread.Sleep(60);
            }
        }

        void Clear()
        {
            for (int i = 0; i < History; i++) { idx[i] = -1; has[i] = false; }
            last = -1; prevIdx = -1; frames = 0; dropped = 0; top = -20;
        }

        /// <summary>Takes everything new from the rings. Returns the number of new frames.</summary>
        public int Pull()
        {
            lock (gate)
            {
                try
                {
                    if (v == null) v = open();
                    if (v.ReadUInt32(0) != 0x31464D52u || v.ReadUInt32(4) != 3 || v.ReadUInt32(12) != Hop || v.ReadUInt32(16) != Bins || v.ReadUInt32(20) != Ring) { Close(); return 0; }
                    int r = (int)v.ReadUInt32(8); if (r >= 8000 && r <= 384000) rate = r;
                    long w = v.ReadInt64(32);
                    if (w < 0) return 0;
                    if (w < last || w - last > History) Clear();          // the plugin restarted, or a long pause
                    long from = Math.Max(last + 1, w - (Ring - 4));
                    if (last >= 0 && from > last + 1) dropped += (int)(from - last - 1);
                    int got = 0;
                    for (long f = Math.Max(0, from); f <= w; f++) if (TakeAudio(f)) got++;
                    last = w;
                    for (long f = Math.Max(0, w - (Ring - 4)); f <= w; f++) TakeMask(f);
                    if (got > 0) { frames += got; lastNew = DateTime.UtcNow; }
                    return got;
                }
                catch { Close(); return 0; }                              // no audio engine yet
            }
        }

        bool TakeAudio(long f)
        {
            int slot = (int)(f % Ring);
            if (v.ReadInt64(OffInIdx + 8 * slot) != f) return false;
            v.ReadArray(OffInData + 4L * slot * 2 * Hop, hopBuf, 0, 2 * Hop);
            Thread.MemoryBarrier();
            // The plugin writes a slot's audio before its number, so an unchanged number doesn't prove the audio is
            // whole. It does as long as the writer hasn't come round to this slot again.
            if (v.ReadInt64(OffInIdx + 8 * slot) != f || v.ReadInt64(32) - f > Ring - 2) return false;

            // like the AI: frame f covers hops f-1 and f
            bool cont = prevIdx == f - 1;
            for (int i = 0; i < N; i++) im[i] = re[i] = 0;
            for (int i = 0; i < Hop; i++)
            {
                float m = 0.5f * (hopBuf[i] + hopBuf[Hop + i]);
                if (float.IsNaN(m) || float.IsInfinity(m)) m = 0;
                if (cont) re[i] = prevMid[i] * win[i];
                re[Hop + i] = m * win[Hop + i];
                prevMid[i] = m;
            }
            prevIdx = f;
            if (!cont) return false;                                      // half a window would smear a click over all rows
            Transform();
            var s = spec[slot];
            for (int k = 0; k <= N / 2; k++) s[k] = (float)((re[k] * re[k] + im[k] * im[k]) * norm);
            int h = (int)(f % History);
            idx[h] = f; has[h] = false;
            double hz = (double)rate / N;
            for (int row = 0; row < Rows; row++)
            {
                int a, b; Span(row, hz, N / 2, out a, out b);
                float p = 0; for (int k = a; k <= b; k++) p = Math.Max(p, s[k]);
                pow[h, row] = p; msk[h, row] = 0;
            }
            return true;
        }

        void TakeMask(long f)
        {
            int h = (int)(f % History), slot = (int)(f % Ring);
            if (idx[h] != f || has[h]) return;
            if (v.ReadInt64(OffMaskIdx + 8 * slot) != f) return;
            v.ReadArray(OffMaskData + 4L * slot * Bins, maskBuf, 0, Bins);
            Thread.MemoryBarrier();
            if (v.ReadInt64(OffMaskIdx + 8 * slot) != f) return;
            var s = spec[slot];
            double hz = (double)rate / N, mhz = (double)rate / Fft;
            for (int row = 0; row < Rows; row++)
            {
                int a, b; Span(row, hz, N / 2, out a, out b);
                double e = 1e-20, t = 0;
                for (int k = a; k <= b; k++)
                {
                    float m = maskBuf[Math.Min(Bins - 1, (int)Math.Round(k * hz / mhz))];
                    if (!(m >= 0)) m = 0; if (m > 1) m = 1;
                    double p = s[k] + 1e-14; e += p; t += p * m;
                }
                msk[h, row] = (float)(t / e);
            }
            has[h] = true;
        }

        public static double RowHz(double row) { return LoHz * Math.Pow(HiHz / LoHz, row / Rows); }
        /// <summary>The FFT bins a row covers: at least the one nearest its middle (low rows are narrower than a bin).</summary>
        static void Span(int row, double hz, int max, out int a, out int b)
        {
            a = (int)Math.Ceiling(RowHz(row) / hz); b = (int)Math.Ceiling(RowHz(row + 1) / hz) - 1;
            if (b < a) a = b = (int)Math.Round(RowHz(row + 0.5) / hz);
            a = Math.Max(1, Math.Min(max, a)); b = Math.Max(a, Math.Min(max, b));
        }

        void Transform()
        {
            for (int i = 1, j = 0; i < N; i++)
            {
                int bit = N >> 1;
                for (; (j & bit) != 0; bit >>= 1) j ^= bit;
                j ^= bit;
                if (i < j) { double t = re[i]; re[i] = re[j]; re[j] = t; }
            }
            for (int len = 2; len <= N; len <<= 1)
                for (int i = 0, half = len / 2, step = N / len; i < N; i += len)
                    for (int k = 0; k < half; k++)
                    {
                        int p = i + k, q = p + half; double c = cos[k * step], s = sin[k * step];
                        double xr = re[q] * c - im[q] * s, xi = re[q] * s + im[q] * c;
                        re[q] = re[p] - xr; im[q] = im[p] - xi; re[p] += xr; im[p] += xi;
                    }
        }

        /// <summary>The newest `cols` columns (0.1 s each at 48 kHz), newest on the right.</summary>
        public DialogueSnapshot Snapshot(int cols)
        {
            var o = new DialogueSnapshot { Cols = cols, Db = new float[cols, Rows], Mask = new float[cols, Rows] };
            lock (gate)
            {
                o.Frames = frames; o.Dropped = dropped;
                if (lastNew != DateTime.MinValue) o.IdleSec = (DateTime.UtcNow - lastNew).TotalSeconds;
                long end = (last - Settle + 1) / PerCol;                  // first column not complete yet
                float peak = 0;
                for (int c = 0; c < cols; c++)
                {
                    long col = end - cols + c;
                    for (int row = 0; row < Rows; row++)
                    {
                        double p = 0, mp = 0, m = 0; int n = 0;
                        for (long f = col * PerCol; col >= 0 && f < (col + 1) * PerCol; f++)
                        {
                            int h = (int)(f % History);
                            if (idx[h] != f) continue;
                            n++; p += pow[h, row];
                            if (has[h]) { mp += pow[h, row] + 1e-14; m += (pow[h, row] + 1e-14) * msk[h, row]; }
                        }
                        float avg = n > 0 ? (float)(p / n) : 0;
                        o.Db[c, row] = n > 0 ? (float)(10 * Math.Log10(avg + 1e-14)) : float.NaN;
                        o.Mask[c, row] = mp > 0 ? (float)(m / mp) : float.NaN;
                        if (mp > 0) o.AnyMask = true;
                        if (avg > peak) peak = avg;
                    }
                }
                // brightness follows the loudest thing on screen, slowly, and never amplifies near-silence
                float want = Math.Max(-55, Math.Min(0, (float)(10 * Math.Log10(peak + 1e-14))));
                if (peak > 0) top += (want - top) * (want > top ? 0.5f : 0.08f);
                o.Top = top;
            }
            return o;
        }
    }

    public static class DialogueView
    {
        public const float Range = 55;              // dB from full brightness to black
        public const int Columns = DialogueTap.History / DialogueTap.PerCol - 3;

        /// <summary>Grey for sound the AI leaves alone, amber for what it takes as dialogue. Few steps, so runs stay long.</summary>
        public static int Rgb(float db, float mask, float top)
        {
            if (float.IsNaN(db)) return 0x101014;
            double l = Math.Round(Math.Max(0, Math.Min(1, (db - top + Range) / Range)) * 15) / 15;
            double m = float.IsNaN(mask) ? 0 : Math.Round(Math.Max(0, Math.Min(1, mask)) * 6) / 6;
            double g = 12 + 205 * l;
            int r = (int)(g + (12 + 243 * l - g) * m), gr = (int)(g + (12 + 158 * l - g) * m), b = (int)(g + (12 + 8 * l - g) * m);
            return (r << 16) | (gr << 8) | b;
        }

        /// <summary>One line: is the AI steering, and if not, why not and what to do about it.</summary>
        public static Seg Status(Ctx c, DialogueSnapshot s)
        {
            var shm = c.Shm; bool live = shm != null && shm.PluginFresh;
            if (live && shm.Mode == 2) return new Seg("REAL SURROUND is passing through untouched, so the AI isn't needed. To see it work, play something in stereo.", Col.Cyan);
            if (live && shm.Mode == 1)
            {
                if (c.Mode != "ai") return new Seg("The AI is off, and there is nothing to draw without it.  [A] turn it on", Col.Yellow);
                if (!shm.SideFresh) return new Seg("The AI isn't running, so nothing is tinted.  [R] repair", Col.Yellow);
                if (shm.SideState == 2) return new Seg("AI PAUSED: the PC is busy (" + shm.Reason + "). Nothing new is tinted until it resumes.", Col.Yellow);
                if (shm.SideState == 1 && s.AnyMask) return new Seg("AI ACTIVE: amber is what it hears as dialogue and steers to the centre.", Col.Green);
                return new Seg("The AI is starting...", Col.DarkGray);
            }
            return new Seg(Dashboard.Diagnose(c).Head, Col.Yellow);      // off, halted, silent, bypassed
        }

    }

    // ======================================================================== self-test: synthetic rings with known tones and masks
    public static class DialogueSelfTest
    {
        /// <summary>Plays the plugin's and the sidecar's part in a private mapping.</summary>
        public sealed class FakeRings : IDisposable
        {
            readonly MemoryMappedFile m; public readonly MemoryMappedViewAccessor V; public long Frame = -1;
            const int InData = 512 + 16 * 64, MaskData = InData + 4 * 64 * 960;
            public FakeRings()
            {
                m = MemoryMappedFile.CreateNew(null, DialogueTap.Size); V = m.CreateViewAccessor();
                V.Write(4, 3u); V.Write(8, 48000u); V.Write(12, 480u); V.Write(16, 481u); V.Write(20, 64u); V.Write(32, -1L); V.Write(48, -1L);
                for (int i = 0; i < 128; i++) V.Write(512 + 8 * i, -1L);
                V.Write(0, 0x31464D52u);
            }
            public MemoryMappedViewAccessor Open() { return m.CreateViewAccessor(0, DialogueTap.Size, MemoryMappedFileAccess.Read); }
            public void Audio(float[] lr)
            {
                Frame++; int s = (int)(Frame % 64);
                V.WriteArray(InData + 4L * s * 960, lr, 0, 960); V.Write(512 + 8 * s, Frame); V.Write(32, Frame);
            }
            public void Mask(long f, float[] mask)
            {
                int s = (int)(f % 64); long at = 512 + 8 * 64 + 8 * s;
                V.Write(at, -1L); V.WriteArray(MaskData + 4L * s * 481, mask, 0, 481); V.Write(at, f); V.Write(48, f);
            }
            public void Dispose() { V.Dispose(); m.Dispose(); }
        }

        static float[] Tones(long frame, double hzA, double ampA, double hzB, double ampB, double right)
        {
            var o = new float[960];
            for (int i = 0; i < 480; i++)
            {
                double t = (frame * 480 + i) / 48000.0;
                double x = ampA * Math.Sin(2 * Math.PI * hzA * t) + ampB * Math.Sin(2 * Math.PI * hzB * t);
                o[i] = (float)x; o[480 + i] = (float)(x * right);
            }
            return o;
        }
        static float[] BandMask(double lo, double hi) { var m = new float[481]; for (int k = 0; k < 481; k++) m[k] = k * 50 >= lo && k * 50 <= hi ? 1 : 0; return m; }
        static int RowOf(double hz) { return (int)(Math.Log(hz / DialogueTap.LoHz) / Math.Log(DialogueTap.HiHz / DialogueTap.LoHz) * DialogueTap.Rows); }
        static int fail;
        static void Check(bool ok, string name, string got) { Console.WriteLine((ok ? "PASS  " : "FAIL  ") + "dialogue: " + name + (got.Length > 0 ? "  (" + got + ")" : "")); if (!ok) fail++; }
        static string N(double x) { return x.ToString("0.00", CultureInfo.InvariantCulture); }

        /// <summary>`frames` frames of 1 kHz at 0.5 + 4 kHz at 0.05; masks trail by 8 frames like the real AI.</summary>
        static void Feed(FakeRings r, DialogueTap t, int frames, bool masks, double right, int pullEvery)
        {
            for (int i = 0; i < frames; i++)
            {
                r.Audio(Tones(r.Frame + 1, 1000, .5, 4000, .05, right));
                if (masks && r.Frame >= 8) r.Mask(r.Frame - 8, BandMask(800, 1250));
                if (i % pullEvery == pullEvery - 1) t.Pull();
            }
            t.Pull();
        }

        public static int Run()
        {
            fail = 0;
            int a = RowOf(1000), b = RowOf(4000);
            using (var r = new FakeRings())
            using (var t = new DialogueTap(r.Open))
            {
                Check(t.Pull() == 0 && t.Snapshot(20).Frames == 0, "empty rings give an empty picture", "");
                Feed(r, t, 400, true, 1, 6);
                var s = t.Snapshot(30); int x = 25;
                int peak = Enumerable.Range(0, DialogueTap.Rows).OrderByDescending(k => s.Db[x, k]).First();
                Check(Math.Abs(peak - a) <= 1 && Math.Abs(s.Db[x, peak] + 6) < 1.5, "1 kHz tone lands on its row at -6 dB", "row " + peak + " want " + a + ", " + N(s.Db[x, peak]) + " dB");
                Check(Math.Abs(s.Db[x, b] + 26) < 1.5, "4 kHz tone reads -26 dB", N(s.Db[x, b]) + " dB");
                Check(s.Mask[x, peak] > .95 && s.Mask[x, b] < .05, "mask lands on the voice band only", N(s.Mask[x, peak]) + " / " + N(s.Mask[x, b]));
                Check(Enumerable.Range(0, 30).All(c => !float.IsNaN(s.Mask[c, a])), "late masks are all caught, newest column included", "");
                Check(s.Dropped == 0, "nothing missed at a normal pace", s.Dropped + " missed");

                Feed(r, t, 300, true, 1, 1000);                            // one pull after 3 s: the ring has wrapped
                Check(t.Snapshot(30).Dropped > 200, "frames lost to a stall are counted", t.Snapshot(30).Dropped + " missed");
                Check(float.IsNaN(t.Snapshot(30).Db[10, a]), "and drawn as a gap, not as stale sound", "");

                r.Frame = -1; r.V.Write(32, -1L); for (int i = 0; i < 128; i++) r.V.Write(512 + 8 * i, -1L);
                Feed(r, t, 50, false, 1, 6);
                var s2 = t.Snapshot(30);
                Check(s2.Frames < 60 && !s2.AnyMask && float.IsNaN(s2.Db[0, a]), "a restarted plugin starts a clean picture", s2.Frames + " frames");
            }
            using (var r = new FakeRings())
            using (var t = new DialogueTap(r.Open))
            {
                Feed(r, t, 200, false, 1, 6);
                var s = t.Snapshot(10);
                Check(!s.AnyMask && !float.IsNaN(s.Db[5, a]), "without the AI: sound but no tint", "");
                Check(DialogueView.Rgb(-10, float.NaN, 0) == DialogueView.Rgb(-10, 0, 0), "no mask draws grey", "");
            }
            using (var r = new FakeRings())
            using (var t = new DialogueTap(r.Open))
            {
                Feed(r, t, 200, false, -1, 6);
                Check(t.Snapshot(10).Db[5, a] < -100, "opposite-phase sound cancels in the mid, as it does for the AI", N(t.Snapshot(10).Db[5, a]) + " dB");
            }
            using (var r = new FakeRings())
            using (var t = new DialogueTap(r.Open))
            {
                Feed(r, t, 10, false, 1, 100);
                // audio of a coming frame already half written over slot 11, whose number is still the old one
                for (int i = 0; i < 64; i++) r.Audio(Tones(r.Frame + 1, 1000, .5, 4000, .05, 1));
                r.V.Write(32, r.Frame);
                int before = t.Snapshot(5).Frames; t.Pull(); int n = t.Snapshot(5).Frames - before;
                Check(n <= 60, "slots about to be overwritten are never trusted", n + " of 64 taken");
            }
            // thread start/stop: closing the view must end the reading
            using (var r = new FakeRings())
            {
                int opens = 0;
                var t = new DialogueTap(delegate { Interlocked.Increment(ref opens); return r.Open(); });
                t.Start(); for (int i = 0; i < 30; i++) { r.Audio(Tones(i, 1000, .5, 4000, .05, 1)); Thread.Sleep(5); }
                Thread.Sleep(150); int got = t.Snapshot(5).Frames; t.Stop();
                for (int i = 0; i < 20; i++) r.Audio(Tones(r.Frame + 1, 1000, .5, 4000, .05, 1));
                Thread.Sleep(150);
                Check(got > 20 && !t.Running && t.Snapshot(5).Frames == got, "reads while open, stops when closed", got + " frames");
            }
            var gone = new DialogueTap(delegate { throw new System.IO.FileNotFoundException(); });
            Check(gone.Pull() == 0, "no audio engine: no crash", "");
            return fail;
        }
    }
}
'@
$DashSrc["AbTest.cs"] = @'
// RoomfillDash, blind A/B test ([B] and the phone's A/B tab): original stereo vs DSP upmix vs AI upmix,
// loudness-matched, on whatever the owner is playing. Neither screen shows which mode is on until the test ends.
//
// Roomfill.ps1 writes each mode's roomfill.txt once at the start; after that a switch is one file write of the same
// text plus a cut-only "Preamp:" line. The original text goes back when the test ends, however it ends: ab-restore.txt
// holds it, so the next dashboard start repairs a crash. One worker thread does all the switching.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace RoomfillDash
{
    public class AbTrial { public string A, B; public AbTrial(string a, string b) { A = a; B = b; } }

    /// <summary>One vote. Pick is "A", "B" or "none".</summary>
    public class AbVote
    {
        public string A = "", B = "", Pick = "none", By = "", App = "", Scene = "", At = "", Session = "";
        public double TrimA, TrimB, SecA, SecB, DiffDb;
        public bool Valid = true;
        public string Winner { get { return Pick == "A" ? A : Pick == "B" ? B : ""; } }
    }

    public class AbPairResult
    {
        public string X = "", Y = ""; public int XWins, YWins, Same;
        public double P { get { return AbMath.SignTest(XWins, YWins); } }
    }

    /// <summary>What both screens may know. Nothing here says which mode is on while the test runs.</summary>
    public class AbSnapshot
    {
        public string Phase = "idle", Side = "", Error = "", Note = "", Summary = "", LastBy = "", CsvPath = "", App = "";
        public int Index, Total, Seq, Votes;
        public bool Active, HeardA, HeardB, PreflightOk, Restored;
        public double MatchPct;
        public List<string> PreflightIssues = new List<string>();
        // only filled once the test is over
        public List<AbPairResult> Results = new List<AbPairResult>(), AllTime = new List<AbPairResult>();
        public List<AbVote> Reveal = new List<AbVote>();
    }

    public static class AbMath
    {
        public static readonly string[] Order = { "off", "dsp", "ai" };
        public static string Name(string m) { return m == "off" ? "original stereo" : m == "dsp" ? "upmix (DSP)" : m == "ai" ? "upmix + AI" : m; }

        /// <summary>Two-sided sign test: how often pure guessing gives a split at least this lopsided.</summary>
        public static double SignTest(int a, int b)
        {
            int n = a + b, k = Math.Min(a, b); if (n == 0) return 1;
            double term = Math.Pow(0.5, n), sum = 0;
            for (int i = 0; i <= k; i++) { sum += term; term = term * (n - i) / (i + 1); }
            return Math.Min(1, 2 * sum);
        }

        /// <summary>Every pair equally often, each mode on side A as often as the count allows, in random order.</summary>
        public static List<AbTrial> Plan(IList<string> modes, Random rng)
        {
            var o = new List<AbTrial>(); int per = modes.Count >= 3 ? 3 : 8;
            for (int i = 0; i < modes.Count; i++) for (int j = i + 1; j < modes.Count; j++)
            {
                bool flip = rng.Next(2) == 0;
                for (int k = 0; k < per; k++, flip = !flip) o.Add(flip ? new AbTrial(modes[j], modes[i]) : new AbTrial(modes[i], modes[j]));
            }
            Shuffle(o, rng);
            return o;
        }
        public static void Shuffle<T>(IList<T> l, Random rng) { for (int i = l.Count - 1; i > 0; i--) { int j = rng.Next(i + 1); T t = l[i]; l[i] = l[j]; l[j] = t; } }

        /// <summary>Cut-only trims (dB) that bring every mode down to the quietest one.</summary>
        public static Dictionary<string, double> Trims(Dictionary<string, double> gainDb)
        {
            double min = gainDb.Values.Min();
            return gainDb.ToDictionary(k => k.Key, k => Math.Round(Math.Max(-12, min - k.Value), 2));
        }

        public static List<AbPairResult> Tally(IEnumerable<AbVote> votes)
        {
            var o = new List<AbPairResult>();
            for (int i = 0; i < 3; i++) for (int j = i + 1; j < 3; j++)
            {
                var r = new AbPairResult { X = Order[j], Y = Order[i] };
                foreach (var v in votes)
                {
                    if (!v.Valid || !((v.A == r.X && v.B == r.Y) || (v.A == r.Y && v.B == r.X))) continue;
                    if (v.Winner == r.X) r.XWins++; else if (v.Winner == r.Y) r.YWins++; else r.Same++;
                }
                if (r.XWins + r.YWins + r.Same > 0) o.Add(r);
            }
            return o;
        }

        public static string Describe(AbPairResult r)
        {
            string s = Name(r.X) + " " + r.XWins + " : " + r.YWins + " " + Name(r.Y) + (r.Same > 0 ? ", no difference " + r.Same : "");
            return s;
        }
        public static string Verdict(AbPairResult r)
        {
            string p = r.P.ToString(r.P < 0.01 ? "0.000" : "0.00", CultureInfo.InvariantCulture);
            if (r.XWins + r.YWins == 0) return "no preference";
            if (r.P < 0.05) return "real preference for " + Name(r.XWins > r.YWins ? r.X : r.Y) + " (p=" + p + ")";
            return "could be chance (p=" + p + ")";
        }
    }

    public static class AbCsv
    {
        public const string Header = "time,session,mode_a,mode_b,pick,winner,trim_a_db,trim_b_db,level_diff_db,listen_a_s,listen_b_s,counted,by,scene,app";
        static string N(double v) { return v.ToString("0.00", CultureInfo.InvariantCulture); }
        static string T(string s) { return Regex.Replace(s ?? "", "[,\"\\r\\n]", " ").Trim(); }
        public static string Row(AbVote v)
        {
            return string.Join(",", new[] { T(v.At), T(v.Session), v.A, v.B, v.Pick, v.Winner, N(v.TrimA), N(v.TrimB), N(v.DiffDb), N(v.SecA), N(v.SecB), v.Valid ? "yes" : "no", T(v.By), T(v.Scene), T(v.App) });
        }
        public static List<AbVote> Parse(IEnumerable<string> lines)
        {
            var o = new List<AbVote>();
            foreach (string l in lines)
            {
                var p = l.Split(',');
                if (p.Length != 15 || !AbMath.Order.Contains(p[2]) || !AbMath.Order.Contains(p[3]) || p[2] == p[3]) continue;
                if (p[4] != "A" && p[4] != "B" && p[4] != "none") continue;
                o.Add(new AbVote { At = p[0], Session = p[1], A = p[2], B = p[3], Pick = p[4], Valid = p[11] == "yes" });
            }
            return o;
        }
    }

    /// <summary>roomfill.txt during a test, and the way back.</summary>
    public class AbFiles
    {
        public const string Marker = "# ab-session";
        public readonly string Target, Backup;
        public AbFiles(string target, string dataDir) { Target = target; Backup = Path.Combine(dataDir, "ab-restore.txt"); }
        public string Read() { string s = null; Retry(delegate { s = File.ReadAllText(Target); }); return s; }
        public void Write(string s) { Retry(delegate { File.WriteAllText(Target, s, Encoding.ASCII); }); }       // Equalizer APO reloads it live
        /// <summary>Equalizer APO (or an editor) may have the file open at that moment: wait up to a second.</summary>
        static void Retry(Action a) { for (int i = 0; ; i++) try { a(); return; } catch (IOException) { if (i >= 50) throw; Thread.Sleep(20); } }
        public void Save(string original, bool preparing) { File.WriteAllText(Backup, "pid=" + Process.GetCurrentProcess().Id + " preparing=" + (preparing ? 1 : 0) + "\n" + original, new UTF8Encoding(false)); }

        /// <summary>Puts the original back, unless someone switched modes since (then theirs stands).</summary>
        public bool Restore()
        {
            if (!File.Exists(Backup)) return true;
            string t = File.ReadAllText(Backup); int nl = t.IndexOf('\n');
            if (nl > 0 && (t.Substring(0, nl).Contains("preparing=1") || Read().Contains(Marker))) Write(t.Substring(nl + 1));
            File.Delete(Backup);
            return true;
        }

        /// <summary>At dashboard start: repairs what a crashed or killed test left. Returns true if it did.</summary>
        public static bool Recover(string target, string dataDir)
        {
            try
            {
                var f = new AbFiles(target, dataDir);
                if (!File.Exists(f.Backup)) return false;
                var m = Regex.Match(File.ReadAllText(f.Backup), @"^pid=(\d+)");
                if (m.Success)
                {
                    int pid = int.Parse(m.Groups[1].Value), me = Process.GetCurrentProcess().Id;
                    if (pid != me) try { using (var p = Process.GetProcessById(pid)) if (p.ProcessName == Process.GetCurrentProcess().ProcessName) return false; } catch (ArgumentException) { }
                }
                return f.Restore();
            }
            catch { return false; }
        }
    }

    public sealed class AbTestController
    {
        readonly object gate = new object();
        readonly Func<Ctx> getCtx; readonly Func<ShmView> readShm; readonly Func<string, bool> setMode;
        readonly Action<string, Col> logEvent; readonly Func<AbFiles> files; readonly string csvPath;
        readonly AutoResetEvent wake = new AutoResetEvent(false);
        readonly Random rng;
        // times, shortened by the self-test
        public int TickMs = 100, SettleMs = 1500, MatchMs = 8000, MatchTimeoutMs = 45000, HeardMs = 1500;
        public Func<string> OtherBusy;

        volatile bool running, cancel;
        Thread worker;
        string phase = "idle", side = "", error = "", note = "", lastBy = "", session = "", app = "";
        int index, seq; double matchPct; bool heardA, heardB, restored;
        List<string> modes = new List<string>();
        List<AbTrial> trials = new List<AbTrial>();
        List<AbVote> votes = new List<AbVote>(), allTime = new List<AbVote>();
        readonly Dictionary<string, string> bodies = new Dictionary<string, string>();
        readonly Dictionary<string, double> sumIn = new Dictionary<string, double>(), sumOut = new Dictionary<string, double>();
        Dictionary<string, double> trims = new Dictionary<string, double>();
        Arm armA = new Arm(), armB = new Arm();
        class Arm { public double Sec, In, Out; public int Good, Bad; }
        bool switchWanted;

        public AbTestController(Func<Ctx> getCtx, Func<ShmView> readShm, Func<string, bool> setMode, Action<string, Col> logEvent, Func<AbFiles> files, string dataDir, int? seed = null)
        {
            this.getCtx = getCtx; this.readShm = readShm; this.setMode = setMode; this.logEvent = logEvent; this.files = files;
            csvPath = Path.Combine(dataDir, "ab.csv");
            if (seed == null) { var b = new byte[4]; using (var r = new RNGCryptoServiceProvider()) r.GetBytes(b); seed = BitConverter.ToInt32(b, 0); }
            rng = new Random(seed.Value);
        }

        /// <summary>True from start until the previous mode is back.</summary>
        public bool Locked { get { return running; } }

        public static List<string> Preflight(Ctx c, out string playing)
        {
            var issues = new List<string>(); playing = "";
            if (c == null) { issues.Add("dashboard state unavailable"); return issues; }
            var pf = TestSignal.EvaluatePreflight(c);
            issues.AddRange(pf.Issues.Where(i => !i.StartsWith("another app is playing")));
            var s = c.Au == null ? null : c.Au.Sessions.Where(x => x.OnTarget && x.Active && x.Process != "system sounds").OrderByDescending(x => x.Peak).FirstOrDefault();
            if (s != null) playing = s.Process; else issues.Add("nothing is playing on the TV: start a film or music first (in stereo)");
            var shm = c.Shm;
            if (shm != null && shm.PluginFresh && shm.Mode == 2) issues.Add("this is real surround: Roomfill passes it through, so all modes sound the same. Play something in stereo");
            if (c.Night > 0 || c.Boost > 0) issues.Add("night mode or voices are on: turn them off first, they would change what you compare");
            if (c.K != null && c.K.HookKnown && !c.K.Hooked) issues.Add("the TV output is not hooked into the audio engine: [R] repair");
            return issues;
        }

        Ctx Now() { try { return getCtx == null ? null : getCtx(); } catch { return null; } }

        public AbSnapshot Snapshot()
        {
            string play; var issues = Preflight(Now(), out play);
            lock (gate)
            {
                var s = new AbSnapshot { Phase = phase, Side = side, Error = error, Note = note, LastBy = lastBy, Index = index, Total = trials.Count, Seq = seq, Votes = votes.Count(v => v.Valid),
                    Active = running, HeardA = heardA, HeardB = heardB, MatchPct = matchPct, PreflightOk = issues.Count == 0, PreflightIssues = issues, Restored = restored, App = running ? app : play };
                if (!running && phase != "idle")
                {
                    s.CsvPath = csvPath; s.Reveal = votes.ToList(); s.Results = AbMath.Tally(votes); s.AllTime = AbMath.Tally(allTime);
                    var ok = votes.Where(v => v.Valid).ToList();
                    s.Summary = ok.Count == 0 ? "no votes recorded" : ok.Count + " vote" + (ok.Count == 1 ? "" : "s") + ", levels matched within " + ok.Max(v => Math.Abs(v.DiffDb)).ToString("0.0", CultureInfo.InvariantCulture) + " dB";
                }
                return s;
            }
        }

        public bool Start(string by, out string err, out int code)
        {
            err = ""; code = 200;
            var c = Now(); string play; var issues = Preflight(c, out play);
            string other = ""; try { if (OtherBusy != null) other = OtherBusy() ?? ""; } catch { }
            lock (gate)
            {
                if (running) err = "the blind test is already running";
                else if (other.Length > 0) err = other;
                else if (issues.Count > 0) err = string.Join("; ", issues.ToArray());
                if (err.Length > 0) { code = 409; return false; }
                running = true; cancel = false; phase = "preparing"; side = ""; error = ""; note = ""; index = 0; matchPct = 0; heardA = heardB = false; restored = false;
                modes = c.AiInstalled ? new List<string> { "off", "dsp", "ai" } : new List<string> { "off", "dsp" };
                trials = AbMath.Plan(modes, rng); votes = new List<AbVote>(); allTime = new List<AbVote>(); bodies.Clear(); sumIn.Clear(); sumOut.Clear();
                app = play; lastBy = by; session = DateTime.Now.ToString("yyyyMMdd-HHmmss"); seq++;
            }
            Emit("blind A/B started (" + by + ")", Col.Cyan);
            worker = new Thread(Run) { IsBackground = true, Name = "RoomfillAB" };
            worker.Start();
            return true;
        }

        public bool Listen(string s, string by, out string err, out int code)
        {
            err = ""; code = 200;
            lock (gate)
            {
                if (!running || phase != "trial") { err = "no trial to listen to"; code = 409; return false; }
                if (s != "A" && s != "B") { err = "side must be A or B"; code = 400; return false; }
                lastBy = by;
                if (side != s) { side = s; switchWanted = true; note = ""; seq++; }
            }
            wake.Set();
            return true;
        }

        public bool Vote(string pick, int? trial, string by, out string err, out int code)
        {
            err = ""; code = 200;
            var c = Now(); AbVote v; bool last = false;
            lock (gate)
            {
                if (!running || cancel || phase != "trial") { err = "no trial to vote on"; code = 409; return false; }
                if (pick != "A" && pick != "B" && pick != "none") { err = "vote A, B or none"; code = 400; return false; }
                if (trial.HasValue && trial.Value != index) { err = "that trial is over already"; code = 409; return false; }
                if (!heardA || !heardB) { err = "listen to " + (heardA ? "B" : heardB ? "A" : "both") + " first"; code = 409; return false; }
                var t = trials[index]; var shm = c != null ? c.Shm : null;
                v = new AbVote { A = t.A, B = t.B, Pick = pick, By = by, App = app, At = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"), Session = session, TrimA = trims[t.A], TrimB = trims[t.B], SecA = armA.Sec, SecB = armB.Sec,
                    Scene = shm != null && shm.SideFresh && shm.SceneId >= 1 && shm.SceneId <= 4 ? Dashboard.SceneNames[shm.SceneId - 1] : "",
                    DiffDb = (GainDb(armA) + trims[t.A]) - (GainDb(armB) + trims[t.B]), Valid = !Spoiled(armA) && !Spoiled(armB) };
                votes.Add(v); lastBy = by; seq++;
                if (v.Valid) { note = ""; index++; last = index >= trials.Count; }
                else
                {
                    note = "that one didn't count: for part of it Roomfill or the AI wasn't working on this sound (real surround, or the PC was busy). Again:";
                    if (rng.Next(2) == 0) trials[index] = new AbTrial(t.B, t.A);
                }
                if (last) cancel = true;
                else { side = "A"; switchWanted = true; heardA = heardB = false; armA = new Arm(); armB = new Arm(); }
            }
            Append(v);
            wake.Set();
            return true;
        }

        public void Stop(string by) { lock (gate) { if (!running) return; cancel = true; lastBy = by; seq++; } wake.Set(); }
        public void AbortAndWait() { Stop("quit"); var w = worker; if (w != null) try { w.Join(20000); } catch { } }

        static bool Spoiled(Arm a) { return a.Bad > 3 && a.Bad > 0.3 * (a.Good + a.Bad); }
        static double GainDb(Arm a) { return a.In > 0 && a.Out > 0 ? 10 * Math.Log10(a.Out / a.In) : 0; }    // the original adds nothing: 0 dB
        static double Pow(float[] x) { double s = 0; foreach (float v in x) s += (double)v * v; return s; }

        void Append(AbVote v)
        {
            try
            {
                bool fresh = !File.Exists(csvPath);
                File.AppendAllText(csvPath, (fresh ? AbCsv.Header + "\r\n" : "") + AbCsv.Row(v) + "\r\n", new UTF8Encoding(false));
            }
            catch (Exception e) { Emit("ab.csv not written: " + e.Message, Col.Yellow); }
        }
        void Emit(string t, Col c) { if (logEvent != null) try { logEvent(t, c); } catch { } }

        // ---------------------------------------------------------------- the worker: the only place that switches
        class StopTest : Exception { public StopTest(string m) : base(m) { } }
        string written;
        void Apply(AbFiles f, string mode, double trim)
        {
            string t = bodies[mode] + AbFiles.Marker + "\r\n" + (trim < -0.005 ? "Preamp: " + trim.ToString("0.00", CultureInfo.InvariantCulture) + " dB\r\n" : "");
            f.Write(t); written = t;
        }
        void CheckOutside(AbFiles f)
        {
            string now; try { now = f.Read(); } catch (IOException) { return; }
            if (written != null && now != written) throw new StopTest("the mode was changed outside the test, so it stopped");
        }

        void Run()
        {
            AbFiles f = null; string fail = ""; bool saved = false;
            try
            {
                f = files();
                string original = f.Read();
                f.Save(original, true); saved = true; written = null;
                foreach (string m in modes)
                {
                    if (cancel) return;
                    if (!setMode(m)) throw new StopTest("could not switch Roomfill to prepare the test");
                    string b = f.Read(); var hit = Regex.Match(b, @"^# mode=(\w+)", RegexOptions.Multiline);
                    if (!hit.Success || hit.Groups[1].Value != m) throw new StopTest("Roomfill can't switch to every mode here ([R] repair)");
                    bodies[m] = b.TrimEnd() + "\r\n";
                }
                var g = new Dictionary<string, double> { { "off", 0 } };
                var todo = modes.Where(m => m != "off").ToList(); AbMath.Shuffle(todo, rng);
                lock (gate) { phase = "matching"; seq++; }
                for (int i = 0; i < todo.Count; i++)
                {
                    Apply(f, todo[i], 0);
                    if (i == 0) f.Save(original, false);
                    if (!Match(f, todo[i], i, todo.Count)) return;
                    g[todo[i]] = 10 * Math.Log10(sumOut[todo[i]] / sumIn[todo[i]]);
                }
                lock (gate) { trims = AbMath.Trims(g); phase = "trial"; side = "A"; switchWanted = true; matchPct = 100; armA = new Arm(); armB = new Arm(); seq++; }
                Trials(f);
            }
            catch (StopTest e) { fail = e.Message; }
            catch (Exception e) { fail = "the blind test failed: " + e.Message; }
            finally
            {
                bool ok = true;
                if (saved) { ok = false; for (int i = 0; i < 5 && !ok; i++) { try { ok = f.Restore(); } catch { Thread.Sleep(100); } } }
                List<AbVote> all = new List<AbVote>(); try { if (File.Exists(csvPath)) all = AbCsv.Parse(File.ReadAllLines(csvPath)); } catch { }
                lock (gate)
                {
                    phase = fail.Length > 0 ? "error" : index >= trials.Count ? "done" : "stopped"; error = fail; if (!ok) error = (error + " Your mode was not restored: press [1] or [2].").Trim();
                    side = ""; note = ""; restored = ok; allTime = all; running = false; seq++;
                }
                Emit(fail.Length > 0 ? "blind A/B: " + fail : "blind A/B " + phase + ", mode restored", fail.Length > 0 || !ok ? Col.Yellow : Col.Green);
            }
        }

        /// <summary>Measures one upmix's gain on the sound that is playing. The plugin meters its input and output together.</summary>
        bool Match(AbFiles f, string m, int i, int n)
        {
            var sw = Stopwatch.StartNew(); double good = 0, last = 0; sumIn[m] = sumOut[m] = 0; string why = "";
            while (good < MatchMs)
            {
                wake.WaitOne(TickMs); if (cancel) return false;
                double t = sw.ElapsedMilliseconds, dt = Math.Min(t - last, 4 * TickMs); last = t;
                if (t < SettleMs) continue;
                if (t > MatchTimeoutMs) throw new StopTest("could not match loudness: " + why);
                CheckOutside(f);
                var s = readShm();
                if (!Works(s, m, out why)) continue;
                if (Pow(s.InRms) < 1e-6) { why = "the sound is too quiet"; continue; }        // below -60 dBFS
                sumIn[m] += Pow(s.InRms); sumOut[m] += Pow(s.OutRms); good += dt;
                lock (gate) matchPct = 100.0 * (i + Math.Min(1, good / MatchMs)) / n;
            }
            return true;
        }

        static bool Works(ShmView s, string m, out string why)
        {
            why = "";
            if (s == null || !s.PluginFresh || s.Mode == 3 || s.Mode == 0) why = "nothing is playing";
            else if (s.Mode == 2) why = "this is real surround, play something in stereo";
            else if (s.Mode != 1) why = "the output is not 5.1 or 7.1";
            else if (m == "ai" && (!s.SideFresh || s.SideState != 1)) why = s.SideFresh && s.SideState == 2 ? "the AI is paused, the PC is busy (" + s.Reason + ")" : "the AI is not running";
            else if (m == "ai" && s.NnWeight < 0.8f) why = "the AI is still starting";
            return why.Length == 0;
        }

        void Trials(AbFiles f)
        {
            var since = Stopwatch.StartNew(); double last = 0, check = 0;
            while (!cancel)
            {
                string mode = null; double trim = 0; Arm arm; string s;
                lock (gate)
                {
                    if (cancel) return;
                    var t = trials[index]; s = side; arm = s == "A" ? armA : armB;
                    if (switchWanted)
                    {
                        switchWanted = false; mode = s == "A" ? t.A : t.B;
                        if (armA.Sec + armB.Sec == 0) Refine();
                        trim = trims[mode];
                    }
                }
                if (mode != null) { CheckOutside(f); Apply(f, mode, trim); since = Stopwatch.StartNew(); last = 0; check = 0; }
                wake.WaitOne(TickMs);
                double now = since.ElapsedMilliseconds, dt = now - last; last = now;
                if (now - check > 1000) { check = now; CheckOutside(f); }
                var c = Now(); var shm = readShm();
                bool sound = c != null && c.Au != null && c.Au.Sessions.Any(x => x.OnTarget && x.Active && x.Process != "system sounds");
                lock (gate)
                {
                    if (switchWanted || cancel || side != s) continue;
                    string cur = s == "A" ? trials[index].A : trials[index].B, why;
                    if (sound) { arm.Sec += dt / 1000; if (arm.Sec * 1000 >= HeardMs) { if (s == "A") { if (!heardA) seq++; heardA = true; } else { if (!heardB) seq++; heardB = true; } } }
                    if (cur == "off" || !sound || now < SettleMs) continue;
                    if (!Works(shm, cur, out why)) { if (why != "nothing is playing") arm.Bad++; continue; }
                    arm.Good++;
                    double pi = Pow(shm.InRms), po = Pow(shm.OutRms);
                    if (pi < 1e-6) continue;
                    arm.In += pi; arm.Out += po; sumIn[cur] += pi; sumOut[cur] += po;
                }
            }
        }

        /// <summary>Between trials: trims from everything measured so far. Never during one, that would be audible.</summary>
        void Refine()
        {
            var g = new Dictionary<string, double> { { "off", 0 } };
            foreach (string m in modes) if (m != "off") g[m] = 10 * Math.Log10(sumOut[m] / sumIn[m]);
            trims = AbMath.Trims(g);
        }
    }

    public static class AbJson
    {
        static void Pairs(StringBuilder b, string key, List<AbPairResult> l)
        {
            b.Append(",\"" + key + "\":[").Append(string.Join(",", l.Select(r => "{\"text\":" + Json.Esc(AbMath.Describe(r)) + ",\"verdict\":" + Json.Esc(AbMath.Verdict(r)) + "}").ToArray())).Append(']');
        }
        static string B(bool x) { return x ? "true" : "false"; }
        public static string ToJson(AbSnapshot s)
        {
            var b = new StringBuilder(1024);
            b.Append("{\"ok\":true,\"phase\":").Append(Json.Esc(s.Phase)).Append(",\"active\":" + B(s.Active)).Append(",\"seq\":" + s.Seq).Append(",\"index\":" + s.Index).Append(",\"total\":" + s.Total)
             .Append(",\"votes\":" + s.Votes).Append(",\"side\":").Append(Json.Esc(s.Side)).Append(",\"heardA\":" + B(s.HeardA)).Append(",\"heardB\":" + B(s.HeardB)).Append(",\"matchPct\":").Append(Json.Num(s.MatchPct))
             .Append(",\"app\":").Append(Json.Esc(s.App)).Append(",\"note\":").Append(Json.Esc(s.Note)).Append(",\"error\":").Append(Json.Esc(s.Error)).Append(",\"summary\":").Append(Json.Esc(s.Summary))
             .Append(",\"restored\":" + B(s.Restored)).Append(",\"csvPath\":").Append(Json.Esc(s.CsvPath)).Append(",\"preflightOk\":" + B(s.PreflightOk))
             .Append(",\"preflightIssues\":[").Append(string.Join(",", s.PreflightIssues.Select(Json.Esc).ToArray())).Append(']');
            Pairs(b, "results", s.Results); Pairs(b, "allTime", s.AllTime);
            b.Append(",\"reveal\":[").Append(string.Join(",", s.Reveal.Select(v => "{\"a\":" + Json.Esc(AbMath.Name(v.A)) + ",\"b\":" + Json.Esc(AbMath.Name(v.B)) + ",\"pick\":" + Json.Esc(v.Pick) + ",\"counted\":" + B(v.Valid) + "}").ToArray())).Append("]}");
            return b.ToString();
        }

        /// <summary>The status page during a test: no mode, meters, signal path or CPU load, all of which would give the mode away.</summary>
        public static Ctx Hide(Ctx c)
        {
            var o = new Ctx { Mode = "hidden", Layout = c.Layout, Version = c.Version, Installed = c.Installed, AiInstalled = c.AiInstalled, K = c.K, Web = c.Web, Shm = null, Audiodg = "-" };
            if (c.Au != null) o.Au = new Snap { Default = c.Au.Default, Target = c.Au.Target, TargetCount = c.Au.TargetCount };
            return o;
        }
        public static Diag HiddenDiag() { return new Diag { Sev = "info", Head = "BLIND TEST running: which mode is playing stays hidden until it ends." }; }
    }

    // ======================================================================== self-test: a fake Roomfill with known gains
    public static class AbSelfTest
    {
        static int fail;
        static void Check(bool ok, string name, string got = "") { Console.WriteLine((ok ? "PASS  " : "FAIL  ") + "ab: " + name + (got.Length > 0 ? "  (" + got + ")" : "")); if (!ok) fail++; }
        static bool Until(Func<bool> p, int ms = 5000) { var s = Stopwatch.StartNew(); while (s.ElapsedMilliseconds < ms) { if (p()) return true; Thread.Sleep(5); } return p(); }

        /// <summary>roomfill.txt in a temp folder; the "plugin" answers according to what the file says.</summary>
        sealed class Rig : IDisposable
        {
            public readonly string Dir = Path.Combine(Path.GetTempPath(), "rf-ab-" + Guid.NewGuid().ToString("N"));
            public readonly AbFiles F; public readonly AbTestController T; public readonly Ctx C; public readonly List<string> Events = new List<string>();
            public const string Original = "# mode=ai  (Roomfill.ps1, original)\r\nVSTPlugin: mine\r\n";
            public volatile int PluginMode = 1, Side = 1; public volatile bool FailSwitch;
            public Rig(string busy = "", bool ai = true)
            {
                Directory.CreateDirectory(Dir); F = new AbFiles(Path.Combine(Dir, "roomfill.txt"), Dir); F.Write(Original);
                var tv = new Endpoint { Id = "tv", Name = "TV", Desc = "TV", FormFactor = 9, Active = true };
                var au = new Snap { Default = tv, Target = tv, TargetCount = 1, TargetPeaks = new float[] { .1f, .1f, .5f, 0, .2f, .2f } }; au.Sessions.Add(new Session { Process = "vlc", Active = true, OnTarget = true, Peak = .3f });
                C = new Ctx { Au = au, K = new KeeperInfo { Format = "5.1 (0x60F) 48000 Hz", Present = true, Hooked = true, HookKnown = true }, Mode = "ai", AiInstalled = ai, Version = "test" };
                T = new AbTestController(delegate { return C; }, Shm, delegate(string m) { if (FailSwitch) return false; F.Write("# mode=" + m + "  (Roomfill.ps1, x)\r\n" + (m == "off" ? "" : "VSTPlugin: " + m + "\r\n")); return true; },
                    delegate(string t, Col k) { lock (Events) Events.Add(t); }, delegate { return F; }, Dir, 7) { TickMs = 3, SettleMs = 6, MatchMs = 30, MatchTimeoutMs = 400, HeardMs = 12 };
                T.OtherBusy = delegate { return busy; };
            }
            public string Text() { for (int i = 0; ; i++) try { return F.Read(); } catch (IOException) { if (i > 50) throw; Thread.Sleep(2); } }
            public string Mode() { return Regex.Match(Text(), @"mode=(\w+)").Groups[1].Value; }
            public double Trim() { var m = Regex.Match(Text(), @"Preamp: (\S+) dB"); return m.Success ? double.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture) : 0; }
            ShmView Shm()
            {
                string m = Mode(); if (m == "off") return null;
                float g = m == "ai" ? 1.4125f : 1.1220f;                                         // +3 dB, +1 dB
                return new ShmView { PluginFresh = true, SideFresh = true, SideState = Side, Mode = PluginMode, NnWeight = 1, SceneId = 1, Reason = "game", InRms = new float[] { .1f, 0 }, OutRms = new float[] { .1f * g, 0, 0, 0, 0, 0, 0, 0 } };
            }
            public bool Go() { string e; int c; return T.Start("tui", out e, out c) && Until(delegate { var p = T.Snapshot().Phase; return p == "trial" || p == "error"; }); }
            public bool Hear() { string e; int c; bool a = Until(delegate { return T.Snapshot().HeardA; }); T.Listen("B", "phone", out e, out c); return a && Until(delegate { return T.Snapshot().HeardB; }); }
            public void Dispose() { T.AbortAndWait(); try { Directory.Delete(Dir, true); } catch { } }
        }

        public static int Run()
        {
            fail = 0; string err; int code;
            // the arithmetic
            Check(Math.Abs(AbMath.SignTest(6, 0) - 0.03125) < 1e-9 && Math.Abs(AbMath.SignTest(6, 4) - 0.75390625) < 1e-9 && AbMath.SignTest(3, 3) == 1 && AbMath.SignTest(0, 0) == 1, "sign test matches known values");
            var tr = AbMath.Trims(new Dictionary<string, double> { { "off", 0 }, { "dsp", 1 }, { "ai", -2 } });
            Check(tr["ai"] == 0 && tr["off"] == -2 && tr["dsp"] == -3, "trims only ever cut, down to the quietest mode");
            bool balanced = true;
            for (int seed = 0; seed < 50; seed++)
            {
                var p = AbMath.Plan(AbMath.Order, new Random(seed));
                balanced &= p.Count == 9 && AbMath.Tally(p.Select(t => new AbVote { A = t.A, B = t.B })).All(r => r.Same == 3)
                    && p.GroupBy(t => string.CompareOrdinal(t.A, t.B) < 0 ? t.A + t.B : t.B + t.A).All(g => { int n = g.Count(t => string.CompareOrdinal(t.A, t.B) < 0); return n == 1 || n == 2; });
            }
            var p2 = AbMath.Plan(new[] { "off", "dsp" }, new Random(1));
            Check(balanced && p2.Count == 8 && p2.Count(t => t.A == "off") == 4, "every pair equally often, sides balanced (50 plans)");
            var row = AbCsv.Parse(new[] { AbCsv.Header, AbCsv.Row(new AbVote { A = "ai", B = "off", Pick = "B", App = "a,b\"\n", At = "t", Session = "s" }), "junk", "a,b,c" });
            Check(row.Count == 1 && row[0].Winner == "off" && row[0].Valid, "ab.csv survives odd app names and junk lines");

            using (var r = new Rig())
            {
                Check(r.Go() && r.T.Snapshot().Phase == "trial" && r.T.Locked, "starts, matches loudness, reaches trial 1", r.T.Snapshot().Phase + " " + r.T.Snapshot().Error);
                Check(!r.T.Vote("A", 0, "tui", out err, out code) && code == 409 && err.Contains("first"), "no vote before hearing both", err);
                bool level = true, blind = true, played = true; var seen = new HashSet<string>(); int votes = 0;
                while (votes < 9)
                {
                    foreach (string x in new[] { "A", "B" })
                    {
                        if (x == "B") r.T.Listen("B", "phone", out err, out code);
                        played &= Until(delegate { var q = r.T.Snapshot(); return x == "A" ? q.HeardA : q.HeardB; });
                        string m = r.Mode(); seen.Add(m); double net = (m == "ai" ? 3.0 : m == "dsp" ? 1.0 : 0) + r.Trim();
                        level &= Math.Abs(net) < 0.05 && r.Trim() <= 0;
                        var sn = r.T.Snapshot(); string js = AbJson.ToJson(sn), scr = sn.Note + sn.Error + sn.Summary;
                        blind &= sn.Reveal.Count == 0 && sn.Results.Count == 0 && !Regex.IsMatch(js + scr, "upmix|original stereo|\"dsp|\"ai\"|\"off\"|Preamp|trim", RegexOptions.IgnoreCase);
                    }
                    string other = r.Mode(); bool ai = false;
                    r.T.Listen("A", "phone", out err, out code); Until(delegate { return r.Mode() != other; }); ai = r.Mode() == "ai";
                    // this listener always prefers the AI, otherwise hears no difference
                    if (!r.T.Vote(ai ? "A" : other == "ai" ? "B" : "none", votes, votes % 2 == 0 ? "tui" : "phone", out err, out code)) { Check(false, "vote accepted", err); break; }
                    votes++;
                    if (votes < 9) { Check(votes != 1 || (!r.T.Vote("A", 0, "phone", out err, out code) && code == 409), "a late vote for a finished trial is refused"); }
                }
                Until(delegate { return !r.T.Locked; });
                var end = r.T.Snapshot();
                Check(played && seen.Count == 3, "A and B really switch, all three modes come up");
                Check(level, "every mode ends up equally loud (+3, +1, 0 dB in)");
                Check(blind, "what the window and the phone are told gives no mode away during the test");
                Check(end.Phase == "done" && end.Votes == 9 && end.Results.Count == 3 && end.Results.Where(x => x.X == "ai").All(x => x.XWins == 3 && x.YWins == 0) && end.Results.Single(x => x.X == "dsp").Same == 3, "results name the right winner", string.Join("; ", end.Results.Select(AbMath.Describe).ToArray()));
                Check(r.Text() == Rig.Original && !File.Exists(r.F.Backup), "the original mode text is back, byte for byte");
                Check(File.ReadAllLines(Path.Combine(r.Dir, "ab.csv")).Length == 10 && end.AllTime.Sum(x => x.XWins + x.YWins + x.Same) == 9, "ab.csv has 9 votes and feeds the all-time tally");
                Check(end.Reveal.All(v => Math.Abs(v.DiffDb) < 0.1), "measured level difference is logged", end.Summary);
            }
            using (var r = new Rig())
            {
                r.Go(); r.T.Stop("phone"); Until(delegate { return !r.T.Locked; });
                Check(r.T.Snapshot().Phase == "stopped" && r.Text() == Rig.Original, "stop puts the mode back");
                r.Go(); r.T.AbortAndWait();
                Check(!r.T.Locked && r.Text() == Rig.Original, "so does quitting the dashboard");
            }
            using (var r = new Rig())
            {
                r.Go(); string was = r.Text();
                FileStream held = null; Until(delegate { try { held = File.Open(r.F.Target, FileMode.Open, FileAccess.Read, FileShare.Read); return true; } catch (IOException) { return false; } });      // the test may just be writing it
                using (held) { r.T.Listen("B", "tui", out err, out code); Thread.Sleep(150); }
                Check(Until(delegate { return r.Text() != was; }) && r.T.Locked, "another program reading the mode file only delays a switch", r.T.Snapshot().Error);
            }
            using (var r = new Rig())
            {
                r.Go(); r.F.Write("# mode=dsp  (someone else)\r\n"); Until(delegate { return !r.T.Locked; });
                Check(r.T.Snapshot().Phase == "error" && r.Text().Contains("someone else"), "a mode change from outside ends the test and stands", r.T.Snapshot().Error);
            }
            using (var r = new Rig())
            {
                r.PluginMode = 2; r.Go(); Until(delegate { return !r.T.Locked; });
                Check(r.T.Snapshot().Error.Contains("real surround") && r.Text() == Rig.Original, "real surround can't be matched: says so and restores", r.T.Snapshot().Error);
                r.PluginMode = 1; r.Side = 2; r.Go(); Until(delegate { return !r.T.Locked; });
                Check(r.T.Snapshot().Error.Contains("AI is paused") && r.Text() == Rig.Original, "a paused AI is named too", r.T.Snapshot().Error);
                r.Side = 1; r.FailSwitch = true; r.Go(); Until(delegate { return !r.T.Locked; });
                Check(r.T.Snapshot().Phase == "error" && r.Text() == Rig.Original, "a failed switch restores as well", r.T.Snapshot().Error);
            }
            using (var r = new Rig())
            {
                r.Go(); r.PluginMode = 2; r.T.Listen("B", "tui", out err, out code); Until(delegate { return r.T.Snapshot().HeardB; });
                r.T.Listen("A", "tui", out err, out code); Until(delegate { return r.T.Snapshot().HeardA; }); Thread.Sleep(80);
                r.T.Listen("B", "tui", out err, out code); Thread.Sleep(80);
                r.T.Vote("A", 0, "tui", out err, out code); var s = r.T.Snapshot();
                Check(s.Index == 0 && s.Votes == 0 && s.Note.Length > 0 && !s.HeardA, "a vote on passed-through surround doesn't count and is repeated");
                r.PluginMode = 1; Check(r.Hear() && r.T.Vote("none", 0, "tui", out err, out code) && r.T.Snapshot().Index == 1, "the repeat counts", err);
            }
            using (var r = new Rig("speaker test is running")) Check(!r.T.Start("phone", out err, out code) && code == 409 && r.Text() == Rig.Original, "won't start over another test", err);
            using (var r = new Rig()) { r.C.Night = 1; Check(!r.T.Start("tui", out err, out code) && err.Contains("night mode or voices"), "won't start with night mode on", err); }
            using (var r = new Rig()) { r.C.Au.Sessions.Clear(); Check(!r.T.Start("tui", out err, out code) && err.Contains("nothing is playing"), "won't start in silence", err); }
            using (var r = new Rig("", false)) Check(r.Go() && r.T.Snapshot().Total == 8, "without the AI: 8 trials, original vs DSP");
            using (var r = new Rig())
            {
                // a crash: the marker file is left behind, and the process it names is gone
                r.F.Write("# mode=off\r\n" + AbFiles.Marker + "\r\nPreamp: -3 dB\r\n"); File.WriteAllText(r.F.Backup, "pid=999999 preparing=0\n" + Rig.Original);
                Check(AbFiles.Recover(r.F.Target, r.Dir) && r.Text() == Rig.Original && !File.Exists(r.F.Backup), "after a crash the next start restores the mode");
                r.F.Write("# mode=dsp\r\n"); File.WriteAllText(r.F.Backup, "pid=999999 preparing=0\n" + Rig.Original); AbFiles.Recover(r.F.Target, r.Dir);
                Check(r.Mode() == "dsp" && !File.Exists(r.F.Backup), "unless the mode was changed since");
            }
            // the phone
            using (var r = new Rig())
            {
                var w = new WebRouter("0123456789abcdef0123456789abcdef"); string ck = "rf_token=" + w.Token; var t0 = new DateTime(2026, 12, 21, 12, 0, 0); int n = 0;
                Func<string, string, string, WebResponse> call = delegate(string m, string p, string b) { return w.Handle(m, p, "", ck, null, b, "10.0.0.20", t0.AddSeconds(++n)); };
                Check(call("GET", "/api/ab/state", "").Status == 503, "web: 503 before it is attached");
                w.AttachAbTest(r.T);
                Check(w.Handle("GET", "/api/ab/state", "", null, null, "", "10.0.0.20", t0).Status == 403 && w.Handle("POST", "/api/ab/start", "", null, null, "{}", "10.0.0.20", t0).Status == 403, "web: no token, no test");
                Check(call("GET", "/api/ab/state", "").Body.Contains("\"preflightOk\":true") && call("POST", "/api/ab/start", "{}").Status == 200, "web: start");
                Until(delegate { return r.T.Snapshot().Phase == "trial"; });
                Check(call("POST", "/api/cmd", "{\"cmd\":\"dsp\"}").Status == 409, "web: mode buttons are refused during the test");
                Check(call("POST", "/api/ab/vote", "{\"pick\":\"A\",\"trial\":0}").Status == 409 && call("POST", "/api/ab/listen", "{\"side\":\"C\"}").Status == 400, "web: early vote 409, bad side 400");
                Until(delegate { return r.T.Snapshot().HeardA; }); var l = call("POST", "/api/ab/listen", "{\"side\":\"B\"}"); Until(delegate { return r.T.Snapshot().HeardB; });
                Check(l.Status == 200 && l.Body.Contains("\"side\":\"B\"") && call("POST", "/api/ab/vote", "{\"pick\":\"B\",\"trial\":0}").Body.Contains("\"index\":1"), "web: listen and vote");
                r.C.Shm = new ShmView { PluginFresh = true, Mode = 1, Channels = 6 };
                string hid = Json.BuildState(AbJson.Hide(r.C), AbJson.HiddenDiag(), null, null);
                Check(hid.Contains("\"mode\":\"hidden\"") && hid.Contains("\"stages\":[]") && hid.Contains("\"out\":[]") && hid.Contains("\"live\":false"), "web: the status page hides mode, meters and signal path");
                Check(call("POST", "/api/ab/stop", "{}").Status == 200 && Until(delegate { return !r.T.Locked; }) && r.Text() == Rig.Original, "web: stop restores the mode");
                Check(call("GET", "/api/ab/state", "").Body.Contains("\"reveal\":[{\"a\":"), "web: A and B are revealed afterwards");
            }
            return fail;
        }

        /// <summary>Every state of the view, for the width and font checks.</summary>
        public static List<AbSnapshot> Samples()
        {
            var v = new List<AbVote>(); for (int i = 0; i < 9; i++) v.Add(new AbVote { A = i % 2 == 0 ? "ai" : "off", B = "dsp", Pick = i % 3 == 0 ? "A" : i % 3 == 1 ? "B" : "none", Valid = i != 4 });
            return new List<AbSnapshot> { new AbSnapshot { PreflightIssues = new List<string> { "nothing is playing on the TV: start a film or music first (in stereo)" } }, new AbSnapshot { PreflightOk = true, App = "vlc" },
                new AbSnapshot { Phase = "matching", Active = true, MatchPct = 40, Total = 9 }, new AbSnapshot { Phase = "trial", Active = true, Side = "B", HeardA = true, Index = 3, Total = 9, App = "vlc", Note = "that one didn't count: something happened. Again:" },
                new AbSnapshot { Phase = "error", Error = "could not match loudness: this is real surround, play something in stereo" },
                new AbSnapshot { Phase = "done", Summary = "8 votes, levels matched within 0.3 dB", Reveal = v, Results = AbMath.Tally(v), AllTime = AbMath.Tally(v), CsvPath = @"C:\ProgramData\Roomfill\ab.csv", PreflightOk = true, App = "vlc" } };
        }
    }
}
'@
$DashSrc["Engine.cs"] = @'
// Roomfill's window, part 2: the engine. One background thread reads the machine, keeps the speaker test, room check,
// blind A/B test and phone page going, and carries out commands. It never touches a window: it hands out State objects.
// Mode and layout changes go through Roomfill.ps1 (one source of truth); the rest is done here.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32;

namespace RoomfillDash
{
    /// <summary>One consistent picture of everything a window or the tray icon shows. Not changed once handed out.</summary>
    public class State
    {
        public Ctx C = new Ctx(); public Diag D = new Diag();
        public SpeakerTestSnapshot Spk = new SpeakerTestSnapshot(); public RoomProbeSnapshot Room = new RoomProbeSnapshot(); public AbSnapshot Ab = new AbSnapshot();
        public List<Tuple<string, string, Col>> Events = new List<Tuple<string, string, Col>>();
        public string Msg = "", Busy = "";
        /// <summary>A blind test runs: C and D say nothing about the mode, and nothing on the screen may.</summary>
        public bool Blind { get { return Ab.Active; } }
        public bool WebOn { get { return C.Web != null && C.Web.Running; } }
    }

    /// <summary>Where Roomfill lives and what its files say.</summary>
    public static class Install
    {
        public static readonly string Root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Roomfill");
        public static readonly string Data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "Roomfill");
        static readonly string TvFile = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"TvScenes\tv.txt");

        public static string EqDir()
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
        public static string ModeNow(string eq)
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
        public static string Conf(string key, string def) { return ConfFile(Path.Combine(Data, "keeper.conf"), key, def); }
        public static string Setting(string key, string def) { return Conf(key, null) ?? ConfFile(Path.Combine(Data, "tuning.txt"), key, def); }
        public static string TuningText()
        {
            try { using (var fs = new FileStream(Path.Combine(Data, "tuning.txt"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) using (var sr = new StreamReader(fs)) return sr.ReadToEnd(); }
            catch { return ""; }
        }
        public static double TuningValue(string text, string key)
        {
            var m = Regex.Match(text, @"^\s*" + key + @"\s+([0-9.]+)\s*$", RegexOptions.Multiline | RegexOptions.IgnoreCase); double v;
            return m.Success && double.TryParse(m.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out v) ? Math.Max(0, Math.Min(1, v)) : 0;
        }

        /// <summary>Everything one look at the machine finds, except the phone page and the seat.</summary>
        public static Ctx Gather(KeeperInfo keeper, string device, string eq, string version)
        {
            var c = new Ctx { K = keeper, Version = version, Audiodg = Audiodg() };
            keeper.Poll();
            c.Shm = ShmView.Read();
            try { c.Au = Audio.Take(device); } catch { c.Au = null; }
            string t = TuningText(); c.Night = TuningValue(t, "Night"); c.Boost = TuningValue(t, "Boost");
            c.Mode = ModeNow(eq); c.Layout = Conf("layout", "auto");
            c.Suspended = Conf("suspended", "0") == "1";
            try { c.TvAsleep = File.ReadAllText(TvFile).StartsWith("asleep"); } catch { }
            try { c.Update = UpdateInfo.Parse(File.ReadAllText(Path.Combine(Root, @"update\state.txt"))); } catch { }
            c.AiInstalled = File.Exists(Path.Combine(Data, @"venv\Scripts\pythonw.exe"));
            try { c.Installed = File.ReadAllText(Path.Combine(Data, "version.txt")).Trim(); } catch { }
            if (c.Version.Length == 0) c.Version = c.Installed;      // started from the desktop shortcut
            return c;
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

        public static void Log(string text)
        {
            try
            {
                string f = Path.Combine(Data, @"logs\window.log");
                if (File.Exists(f) && new FileInfo(f).Length > 200000) File.Delete(f);
                File.AppendAllText(f, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss ") + text + "\r\n");
            }
            catch { }
        }
    }

    public sealed class Engine : IDisposable
    {
        /// <summary>A new picture, on the engine's thread.</summary>
        public event Action<State> Updated;
        /// <summary>An update or repair put a new program in this one's place (engine thread, once).</summary>
        public event Action Replaced;
        /// <summary>For the administrator prompt, so that it comes to the front.</summary>
        public IntPtr Window;

        readonly string script, version, device, eq; readonly bool forceWeb; int webPort;
        readonly KeeperInfo keeper = new KeeperInfo();
        readonly Dashboard dash = new Dashboard();
        readonly Queue<Action> todo = new Queue<Action>(); readonly AutoResetEvent wake = new AutoResetEvent(false);
        readonly object gate = new object();
        readonly List<Tuple<string, Col>> lateEvents = new List<Tuple<string, Col>>();
        SpeakerTestController spk; RoomProbeController room; AbTestController ab; WebServer web;
        volatile Ctx latest; volatile bool stop, watching; bool elevating;
        Thread th; Process job; string jobWhat = "", msg = ""; DateTime msgUntil = DateTime.MinValue;

        public Engine(string script, string version, bool forceWeb, int port)
        {
            this.script = script; this.version = version; this.forceWeb = forceWeb; webPort = port;
            keeper.Exe = Path.Combine(Install.Root, "RoomfillKeeper.exe"); device = Install.Conf("device", ""); eq = Install.EqDir();
        }

        public void Start() { th = new Thread(Loop) { IsBackground = true, Name = "Roomfill engine" }; th.Start(); }

        /// <summary>The window is open: four looks a second. Otherwise one every two seconds, for the tray icon.</summary>
        public bool Watching
        {
            get { return watching; }
            set { if (watching == value) return; watching = value; Post(delegate { keeper.Every = value ? 3 : 20; if (value) keeper.Soon(0); }); }
        }
        public bool WebRunning { get { var w = web; return w != null && w.Running; } }

        public void Post(Action a) { lock (todo) todo.Enqueue(a); wake.Set(); }

        // ---------------------------------------------------------------- the loop
        void Loop()
        {
            try { Setup(); } catch (Exception e) { Install.Log("setup: " + e); }
            string self = System.Reflection.Assembly.GetExecutingAssembly().Location;
            DateTime built = Built(self), seen = DateTime.MinValue, look = DateTime.MinValue; bool told = false; string lastError = "";
            while (!stop)
            {
                bool quick = watching;
                try
                {
                    while (true) { Action a; lock (todo) { if (todo.Count == 0) break; a = todo.Dequeue(); } a(); }
                    if (stop) break;
                    quick |= Step();
                    if (!told && DateTime.Now > look)
                    {
                        look = DateTime.Now.AddSeconds(3); DateTime b = Built(self);
                        if (b != DateTime.MinValue && b == seen && b != built && job == null && Held().Length == 0) { told = true; if (Replaced != null) Replaced(); }
                        seen = b;
                    }
                }
                catch (Exception e) { if (e.Message != lastError) { lastError = e.Message; Install.Log("engine: " + e); } }
                wake.WaitOne(quick ? 250 : 2000);
            }
        }

        static DateTime Built(string exe) { try { var i = new FileInfo(exe); return i.Exists && i.Length > 0 ? i.LastWriteTimeUtc : DateTime.MinValue; } catch { return DateTime.MinValue; } }

        void Setup()
        {
            Func<Ctx> ctx = delegate { return latest; };
            spk = new SpeakerTestController(ctx, SetModeSync, Late, new WaveOutPlayer(TvId), Install.Data);
            room = new RoomProbeController(ctx, SetModeSync, Late, new WaveOutPlayer(TvId), Install.Data, delegate { return RoomTxtStore.PathFor(eq); });
            string inc = eq == null ? "" : Path.Combine(eq, @"config\roomfill.txt");
            if (eq != null && AbFiles.Recover(inc, Install.Data)) dash.AddEvent("blind A/B was cut off last time: your mode is restored", Col.Yellow);
            ab = new AbTestController(ctx, ShmView.Read, SetModeSync, Late, delegate { if (eq == null) throw new InvalidOperationException("Equalizer APO is not installed"); return new AbFiles(inc, Install.Data); }, Install.Data);
            spk.OtherBusy = delegate { return job != null ? "a mode switch is in progress" : room.Locked ? "room check is running" : ab.Locked ? "blind A/B test is running" : ""; };
            room.OtherBusy = delegate { return job != null ? "a mode switch is in progress" : spk.Locked ? "speaker test is running" : ab.Locked ? "blind A/B test is running" : ""; };
            ab.OtherBusy = delegate { return job != null ? "a mode switch is in progress" : spk.Locked ? "speaker test is running" : room.Locked ? "room check is running" : ""; };
            room.Load();
            if (webPort == 47621) { int cp; if (int.TryParse(Install.Setting("webport", "47621"), out cp) && cp > 0 && cp < 65536) webPort = cp; }
            if (forceWeb || string.Equals(Install.Setting("companion", PhoneKey.Load(PhoneKey.File) != null ? "on" : "off"), "on", StringComparison.OrdinalIgnoreCase)) Say(StartWeb());
        }

        /// <summary>One look at everything. True: keep looking quickly, something is going on.</summary>
        bool Step()
        {
            string done = JobDone(); if (done != null) Say(done);
            var c = Install.Gather(keeper, device, eq, version);
            c.Web = web != null ? web.Info() : null;
            latest = c;
            lock (gate) { foreach (var e in lateEvents) dash.AddEvent(e.Item1, e.Item2); lateEvents.Clear(); }
            var s = new State { Spk = spk.Snapshot(), Room = room.Snapshot(), Ab = ab.Snapshot() };
            c.Seat = s.Room.InUse != null ? s.Room.InUse.Name : s.Room.ActiveSeat < 0 ? "own" : "";
            if (!s.Blind) dash.Track(c);
            s.C = s.Blind ? AbJson.Hide(c) : c;
            s.D = s.Blind ? AbJson.HiddenDiag() : Dashboard.Diagnose(c);
            if (WebRunning) Phone(c, s);
            s.Events = dash.Events.ToList();
            lock (gate) { if (job == null && !elevating && DateTime.Now > msgUntil) msg = ""; s.Msg = msg; }
            s.Busy = job != null && !s.Blind ? jobWhat : "";
            var u = Updated; if (u != null && !stop) u(s);
            return job != null || s.Spk.Active || s.Room.Active || s.Blind || (c.Web != null && c.Web.ConnectedPhones > 0);
        }

        static string PhoneWord(string w)
        {
            switch (w)
            {
                case "night_on": return "night on"; case "night_off": return "night off";
                case "boost_off": return "boost 0"; case "boost_low": return "boost 3"; case "boost_high": return "boost 6";
                default: return w;
            }
        }
        void Phone(Ctx c, State s)
        {
            Tuple<string, Col> ev; while ((ev = web.Router.DequeueEvent()) != null) dash.AddEvent(ev.Item1, ev.Item2);
            Tuple<string, string> cmd; while ((cmd = web.Router.DequeueCommand()) != null) Command(PhoneWord(cmd.Item1), "phone: ");
            web.Router.UpdateState(Json.BuildState(s.C, s.D, dash.Events, c.Web, s.Spk, s.Room, s.Blind), c.Mode, c.AiInstalled, c.Au != null && c.Au.Target != null && c.Au.Target.Active);
        }

        // ---------------------------------------------------------------- what the user hears back
        /// <summary>One line at the bottom of the window, for a few seconds.</summary>
        public void Say(string text, double sec = 6) { lock (gate) { msg = text ?? ""; msgUntil = DateTime.Now.AddSeconds(sec); } }
        void Late(string text, Col c) { lock (gate) lateEvents.Add(Tuple.Create(text, c)); }

        // ---------------------------------------------------------------- commands
        /// <summary>For buttons, keys and the tray menu; from any thread.</summary>
        public void Do(string cmd) { Post(delegate { Command(cmd, ""); }); }

        /// <summary>What a mode switch would have to wait for ("" = nothing).</summary>
        string Held()
        {
            if (room != null && room.Locked) return "the room check is running: stop it first";
            if (spk != null && spk.Locked) return "the speaker test is running: stop it first";
            if (ab != null && ab.Locked) return "the blind A/B test is running: stop it first";
            return "";
        }

        /// <summary>voices: off, +3 dB, +6 dB, off.</summary>
        public static string NextBoost(double now) { return now < 0.25 ? "boost 3" : now < 0.75 ? "boost 6" : "boost 0"; }

        void Command(string cmd, string who)
        {
            var c = latest; if (c == null || ab == null) return;
            string verb = cmd.Split(' ')[0], up = c.AiInstalled ? "ai" : "dsp";
            bool sound = Array.IndexOf(new[] { "ai", "dsp", "off", "toggle", "upmix", "ai_toggle", "night", "boost", "voices", "layout", "stereo", "surround" }, verb) >= 0;
            if (sound && c.Suspended) { Say(who + "Roomfill is suspended: resume it first"); return; }
            if (sound || Array.IndexOf(new[] { "output_tv", "seat", "seat_next", "repair", "suspend", "resume", "update" }, verb) >= 0)
            {
                string held = Held(); if (held.Length > 0) { Say(who + held); return; }
            }
            switch (verb)
            {
                case "ai": if (c.AiInstalled) RunScript("ai"); else Say(who + "the AI is not installed"); break;
                case "upmix": if (c.Mode == "off") RunScript(up); else Say("already upmixing"); break;
                case "off": if (c.Mode != "off" || who.Length > 0) RunScript("off"); else Say("already original stereo"); break;
                case "toggle": RunScript(c.Mode == "off" ? up : "off"); break;
                case "ai_toggle": if (!c.AiInstalled) Say("the AI is not installed"); else RunScript(c.Mode == "ai" ? "dsp" : "ai"); break;
                case "night": RunScript(cmd == "night" ? (c.Night > 0 ? "night off" : "night on") : cmd); break;
                case "voices": RunScript(NextBoost(c.Boost)); break;
                case "layout": RunScript(c.Layout == "stereo" ? "surround" : "stereo"); break;
                case "dsp": case "boost": case "stereo": case "surround": RunScript(cmd); break;
                case "output_tv":
                    if (c.Au == null || c.Au.Target == null || !c.Au.Target.Active) Say(who + "the TV is off: nothing to switch to");
                    else { int hr = Audio.SetDefault(c.Au.Target.Id); Say(hr == 0 ? who + "Windows output -> " + c.Au.Target.Name : "could not switch (0x" + hr.ToString("X8") + ")"); }
                    break;
                case "seat_next": Say(room.NextSeat("pc")); break;
                case "seat":
                    string err; int code, id; int.TryParse(cmd.Substring(4).Trim(), out id);
                    Say(!room.UseSeat(id, "pc", out err, out code) ? err : id == 0 ? "seat correction off" : ""); break;
                case "tuning": Open("notepad.exe", Path.Combine(Install.Data, "tuning.txt"), "tuning.txt opened: changes apply on the next mode switch"); break;
                case "logs": Open("explorer.exe", Path.Combine(Install.Data, "logs"), "log folder opened"); break;
                case "web_on": if (!WebRunning) Say(StartWeb()); break;
                case "web_off": if (WebRunning) { StopWeb(); Say("phone page stopped"); } break;
                case "forget":
                    try { PhoneKey.Forget(PhoneKey.File); if (web != null) web.Router.SetPhoneKey(null); Say("phones forgotten: scan the code to pair again", 8); }
                    catch (Exception e) { Say("could not forget: " + e.Message, 8); }
                    break;
                case "firewall": FixFirewall(); break;
                case "repair": Elevated("repair", "repair"); break;
                case "suspend": if (c.Suspended) Say("already suspended"); else Elevated("suspend", "suspend"); break;
                case "resume": Elevated("resume", "resume"); break;
                case "update": if (c.Update.Ready) Elevated("update -Now", "update"); else Say("no update waiting"); break;
                default: Say("unknown command: " + cmd); break;
            }
        }

        void Open(string program, string path, string said)
        {
            try { using (Process.Start(program, "\"" + path + "\"")) { } Say(said); } catch (Exception e) { Say("failed: " + e.Message); }
        }

        ProcessStartInfo Script(string cmd)
        {
            return new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\" " + cmd + " -Quiet") { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
        }
        void RunScript(string cmd)
        {
            if (job != null) { Say("busy: " + jobWhat); return; }
            try { jobWhat = cmd; job = Process.Start(Script(cmd)); Say("working: " + cmd + " ..."); }
            catch (Exception e) { Say("failed: " + e.Message); }
        }
        string JobDone()
        {
            if (job == null || !job.HasExited) return null;
            string o = job.StandardOutput.ReadToEnd(), e = job.StandardError.ReadToEnd();
            int code = job.ExitCode; job.Dispose(); job = null;
            string last = (o + "\n" + e).Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0).LastOrDefault() ?? "";
            keeper.Soon();
            return code == 0 ? (last.Length > 0 ? last : jobWhat + ": done") : "failed: " + last;
        }
        /// <summary>For the tests, on their own threads.</summary>
        bool SetModeSync(string mode)
        {
            try
            {
                using (var p = Process.Start(Script(mode)))
                {
                    if (!p.WaitForExit(15000)) { try { p.Kill(); } catch { } return false; }
                    keeper.Soon();
                    return p.ExitCode == 0;
                }
            }
            catch { return false; }
        }
        string TvId() { var c = latest; return c != null && c.Au != null && c.Au.Target != null && c.Au.Target.Active ? c.Au.Target.Id : null; }

        /// <summary>These change scheduled tasks, so Windows asks for an administrator. That question can stay open for long.</summary>
        void Elevated(string cmd, string what)
        {
            if (elevating) { Say("Windows is still asking about the last one"); return; }
            elevating = true; Say(what + ": Windows asks for an administrator ...", 60);
            var psi = new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\" " + cmd) { UseShellExecute = true, Verb = "runas", ErrorDialogParentHandle = Window };
            ThreadPool.QueueUserWorkItem(delegate
            {
                string said;
                try { using (Process.Start(psi)) { } said = what + " started in an administrator window"; }
                catch (Exception e) { said = what + " not started: " + e.Message; }
                Post(delegate { elevating = false; Say(said); });
            });
        }

        // ---------------------------------------------------------------- phone page
        string StartWeb()
        {
            if (web == null) web = new WebServer(webPort);
            web.Router.AttachSpeakerTest(spk); web.Router.AttachRoomProbe(room); web.Router.AttachAbTest(ab);
            web.Router.NewPhoneKey = delegate { return PhoneKey.LoadOrCreate(PhoneKey.File); };
            web.Router.SetPhoneKey(PhoneKey.Load(PhoneKey.File));
            if (web.Running) return "phone page already running";
            string err;
            if (!web.Start(out err)) { web = null; return "phone page failed: " + err; }
            return web.LocalhostOnly ? "phone page started, but only this PC can reach it: fix the firewall" : "phone page started on " + web.Host + ":" + web.Port;
        }
        void StopWeb() { var w = web; web = null; if (w != null) w.Stop(); }

        void FixFirewall()
        {
            if (elevating) { Say("Windows is still asking about the last one"); return; }
            elevating = true; Say("checking the firewall ...", 60);
            ThreadPool.QueueUserWorkItem(delegate
            {
                WebNetStatus st; string said; bool ok = false;
                try
                {
                    st = WebNetSetup.Check(webPort);
                    if (st.OkForLan) said = "the phone can get in already: " + st.Summary; else ok = WebNetSetup.AddAndVerify(webPort, script, out st, out said);
                }
                catch (Exception e) { st = null; said = "failed: " + e.Message; }
                Post(delegate
                {
                    elevating = false; Say(said, 8);
                    if (web == null) return;
                    if (st != null) web.SetNetStatus(st);
                    if (ok && web.LocalhostOnly) { StopWeb(); StartWeb(); }
                });
            });
        }

        // ---------------------------------------------------------------- tests, for the pages. "pc" is who did it (the phone is "phone").
        delegate bool Call(out string err, out int code);
        void Run(Call f, string said) { Post(delegate { string err; int code; Say(f(out err, out code) ? said : err); }); }
        public void SpkStart() { Run(delegate(out string e, out int k) { return spk.Start("pc", out e, out k); }, ""); }
        public void SpkAnswer(string result, string heard, int step) { Run(delegate(out string e, out int k) { return spk.Answer(result, heard, step, "pc", out e, out k); }, ""); }
        public void SpkRepeat() { Run(delegate(out string e, out int k) { return spk.Repeat("pc", out e, out k); }, ""); }
        public void SpkStop() { Post(delegate { spk.Abort("pc"); Say("speaker test stopped"); }); }
        public void RoomStop() { Post(delegate { room.Abort("pc"); Say("room check stopped"); }); }
        public void RoomRename(int id, string name) { Run(delegate(out string e, out int k) { k = 0; return room.RenameSeat(id, name, out e); }, "seat renamed"); }
        public void AbStart() { Run(delegate(out string e, out int k) { return ab.Start("pc", out e, out k); }, ""); }
        public void AbListen(string side) { Run(delegate(out string e, out int k) { return ab.Listen(side, "pc", out e, out k); }, ""); }
        public void AbVote(string pick, int trial) { Run(delegate(out string e, out int k) { return ab.Vote(pick, trial, "pc", out e, out k); }, ""); }
        public void AbStop() { Post(delegate { ab.Stop("pc"); Say("stopping ..."); }); }

        /// <summary>Stops everything and waits until the tests have put the mode back.</summary>
        public void Dispose()
        {
            stop = true; wake.Set(); if (th != null) th.Join(5000);
            if (ab != null) ab.AbortAndWait();
            if (room != null) room.AbortAndWait();
            if (spk != null) spk.AbortAndWait();
            StopWeb();
        }
    }
}
'@
$DashSrc["Ui.cs"] = @'
// Roomfill's window, part 3: theme, scaling, controls and the icons. Plain WinForms, drawn here, so it looks the same on a
// bare Windows 10 IoT LTSC as anywhere else. Sizes are written for 96 dpi and go through Ui.S.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using System.Windows.Forms;
using Microsoft.Win32;

namespace RoomfillDash
{
    public sealed class Theme
    {
        public bool Dark; public Color Bg, Rail, Card, Line, Text, Dim, Faint, Track, Btn, Hover, Down, Accent, OnAccent, Good, Warn, Bad, Scene;
        static Color C(int rgb) { return Color.FromArgb(255, rgb >> 16, (rgb >> 8) & 255, rgb & 255); }
        public static Theme Make(bool dark)
        {
            return dark
                ? new Theme { Dark = true, Bg = C(0x1C1C1C), Rail = C(0x242424), Card = C(0x272727), Line = C(0x3A3A3A), Text = C(0xF3F3F3), Dim = C(0xB4B4B4), Faint = C(0x8C8C8C), Track = C(0x3C3C3C), Btn = C(0x353535), Hover = C(0x424242), Down = C(0x2E2E2E),
                    Accent = C(0x4CB8F0), OnAccent = C(0x00141F), Good = C(0x5FC86A), Warn = C(0xF0B93A), Bad = C(0xFF7A70), Scene = C(0xC79BF2) }
                : new Theme { Bg = C(0xF1F1F1), Rail = C(0xE6E6E6), Card = C(0xFFFFFF), Line = C(0xD6D6D6), Text = C(0x1A1A1A), Dim = C(0x505050), Faint = C(0x6E6E6E), Track = C(0xDEDEDE), Btn = C(0xFAFAFA), Hover = C(0xEDEDED), Down = C(0xDCDCDC),
                    Accent = C(0x0063B1), OnAccent = C(0xFFFFFF), Good = C(0x0F7B2E), Warn = C(0x8F5A00), Bad = C(0xC42B1C), Scene = C(0x7A3DB8) };
        }
        public Color Of(Col c)
        {
            switch (c)
            {
                case Col.White: return Text;
                case Col.Gray: return Dim;
                case Col.DarkGray: return Faint;
                case Col.Green: case Col.DarkGreen: case Col.UpOn: return Good;
                case Col.Yellow: case Col.DarkYellow: return Warn;
                case Col.Red: return Bad;
                case Col.Magenta: case Col.DarkMagenta: return Scene;
                default: return Accent;
            }
        }
        /// <summary>What Settings, Colours says for apps. Windows' own default is light.</summary>
        public static bool WindowsIsDark()
        {
            try { using (var k = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize")) return k != null && Convert.ToInt32(k.GetValue("AppsUseLightTheme", 1)) == 0; }
            catch { return false; }
        }
    }

    public static class Ui
    {
        public static float K = 1; public static Theme T = Theme.Make(false);
        public static Font Body, Small, Bold, Title, Big, Icons;
        /// <summary>Text that had to be cut although it wasn't expected to; the self-test wants none.</summary>
        public static readonly List<string> Cut = new List<string>();

        /// <summary>Drawing on no Graphics only adds up what would be drawn, to see whether it changed.</summary>
        public static int Dry; public static void Mark(int x) { unchecked { Dry = Dry * 31 + x; } } public static void Mark(string t) { Mark((t ?? "").GetHashCode()); }
        public static int S(double n) { return (int)Math.Round(n * K); }
        public static void Setup(int dpi, bool dark)
        {
            K = dpi / 96f; T = Theme.Make(dark); BufferedGraphicsManager.Current.MaximumBuffer = new Size(S(420), S(260));      // kept, so a card needs no new one each time
            Body = F("Segoe UI", 13); Small = F("Segoe UI", 12); Bold = F("Segoe UI Semibold", 13); Title = F("Segoe UI Semibold", 16); Big = F("Segoe UI Semibold", 26); Icons = F("Segoe MDL2 Assets", 16);
        }
        static Font F(string name, float px) { return new Font(name, px * K, FontStyle.Regular, GraphicsUnit.Pixel); }

        const TextFormatFlags Plain = TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding;
        public const TextFormatFlags Left = TextFormatFlags.Left, Right = TextFormatFlags.Right, Center = TextFormatFlags.HorizontalCenter;
        public static int Width(string t, Font f) { return string.IsNullOrEmpty(t) ? 0 : TextRenderer.MeasureText(t, f, new Size(int.MaxValue, int.MaxValue), Plain | TextFormatFlags.SingleLine).Width; }
        public static int Height(string t, Font f, int w) { return string.IsNullOrEmpty(t) ? 0 : TextRenderer.MeasureText(t, f, new Size(Math.Max(1, w), int.MaxValue), Plain | TextFormatFlags.WordBreak).Height; }
        /// <summary>One line, centred in height. mayCut: a name from outside, which may be of any length.</summary>
        public static void Text(Graphics g, string t, Font f, Rectangle r, Color c, TextFormatFlags side = Left, bool mayCut = false)
        {
            if (string.IsNullOrEmpty(t)) return; if (g == null) { Mark(t); Mark(r.X ^ r.Y << 14); Mark(c.ToArgb()); return; }
            if (!mayCut && Width(t, f) > r.Width + 1) Cut.Add(t + "  (" + Width(t, f) + " > " + r.Width + ")");
            TextRenderer.DrawText(g, t, f, r, c, Plain | side | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.VerticalCenter);
        }
        public static void Wrapped(Graphics g, string t, Font f, Rectangle r, Color c) { if (g == null) { Mark(t); Mark(r.Y); Mark(c.ToArgb()); } else if (!string.IsNullOrEmpty(t)) TextRenderer.DrawText(g, t, f, r, c, Plain | TextFormatFlags.WordBreak); }

        static readonly Regex keyHint = new Regex(@"\s*\[(\w+)\]\s*([^\[\]]*)$"), anyKey = new Regex(@"\[(\w)\] ?");
        /// <summary>Texts name the key for what they suggest ("... is not hooked.  [R] repair"). At the end of a headline that becomes a button.</summary>
        public static string Split(string t, out char key, out string label)
        {
            key = '\0'; label = ""; var m = keyHint.Match(t ?? "");
            if (!m.Success || m.Groups[1].Length != 1) return Clean(t);
            key = char.ToLowerInvariant(m.Groups[1].Value[0]); label = Cap(m.Groups[2].Value.Trim().TrimEnd('.'));
            return Clean(t.Substring(0, m.Index));
        }
        public static string Clean(string t) { return Regex.Replace(anyKey.Replace(t ?? "", ""), "  +", " ").Replace("->", "\u2192").Trim(); }
        public static string Cap(string t) { return string.IsNullOrEmpty(t) ? "" : char.ToUpperInvariant(t[0]) + t.Substring(1); }
        public static string N(string fmt, params object[] a) { return string.Format(CultureInfo.InvariantCulture, fmt, a); }
        public static string Db(double a) { return a <= 3.2e-5 ? "-inf" : N("{0:0.0}", 20 * Math.Log10(a)); }

        public static void DarkFrame(IntPtr h, bool dark) { int v = dark ? 1 : 0; try { if (DwmSetWindowAttribute(h, 20, ref v, 4) != 0) DwmSetWindowAttribute(h, 19, ref v, 4); } catch { } }
        public static void DarkBars(IntPtr h, bool dark) { try { SetWindowTheme(h, dark ? "DarkMode_Explorer" : "Explorer", null); } catch { } }
        [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h, int what, ref int v, int size);
        [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)] static extern int SetWindowTheme(IntPtr h, string app, string ids);
    }

    // ======================================================================== controls
    /// <summary>A button. On: the chosen one of a group, or a switch that is on. Lines: what stands under its text.</summary>
    public class Btn : Button
    {
        public bool On, Nav, Tile, Still; public string Icon = "", Hint = ""; public string[] Lines = new string[0]; public Col Ink = Col.White; public Col[] LineInk = new Col[0];
        public const int High = 28; bool over, down;
        public Btn(string text, Action click, string hint = "")
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            UseMnemonic = false; Text = text; Hint = hint; Font = Ui.Body; AccessibleName = text; TabStop = true;
            if (click != null) Click += delegate { click(); };
            Fit();
        }
        public Btn Fit(int min = 0) { Size = new Size(Math.Max(Ui.S(min), Ui.Width(Text, Font) + Ui.S(20) + (Icon.Length > 0 ? Ui.S(24) : 0)), Ui.S(High)); return this; }
        public void Put(string text, bool on, bool enabled)
        {
            if (Text != text) { Text = text; Invalidate(); }
            if (On != on) { On = on; Invalidate(); }
            string name = on ? text + ", on" : text; if (AccessibleName != name) AccessibleName = name;
            if (Enabled != enabled) Enabled = enabled;
        }
        protected override void OnMouseEnter(EventArgs e) { over = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { over = down = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnMouseDown(MouseEventArgs e) { down = e.Button == MouseButtons.Left; Invalidate(); base.OnMouseDown(e); }
        protected override void OnMouseUp(MouseEventArgs e) { down = false; Invalidate(); base.OnMouseUp(e); }
        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; var t = Ui.T; bool live = Enabled && !Still; bool fill = On && !Nav;
            Color bg = fill ? t.Accent : Nav ? (On ? t.Card : over && live ? t.Hover : t.Rail) : Still ? t.Card : !Enabled ? t.Card : down ? t.Down : over ? t.Hover : t.Btn;
            Color ink = fill ? t.OnAccent : !Enabled && !Still ? t.Faint : Nav && !On ? t.Dim : t.Of(Ink);
            if (fill && !Enabled) { bg = t.Track; ink = t.Dim; }
            g.Clear(bg);
            var r = ClientRectangle;
            if (Nav) { if (On) using (var b = new SolidBrush(t.Accent)) g.FillRectangle(b, 0, Ui.S(8), Ui.S(3), Height - Ui.S(16)); }
            else using (var p = new Pen(Still && Ink != Col.White ? t.Of(Ink) : fill ? bg : t.Line)) g.DrawRectangle(p, 0, 0, r.Width - 1, r.Height - 1);
            int x = Nav ? Ui.S(12) : Ui.S(4);
            if (Nav)
            {
                Ui.Text(g, Icon, Ui.Icons, new Rectangle(x, 0, Ui.S(24), r.Height), ink, Ui.Left, true);
                Ui.Text(g, Text, On ? Ui.Bold : Ui.Body, new Rectangle(x + Ui.S(26), 0, r.Width - x - Ui.S(28), r.Height), ink);
            }
            else if (Lines.Length > 0)
            {
                var f = Tile ? Ui.Big : Ui.Bold; int lh = Ui.S(17), top = Tile ? Ui.S(36) : Ui.S(20), y = (r.Height - top - lh * Lines.Length) / 2;
                Ui.Text(g, Text, f, new Rectangle(2, y, r.Width - 4, top), ink, Ui.Center, true);
                for (int i = 0; i < Lines.Length; i++) Ui.Text(g, Lines[i], Ui.Small, new Rectangle(2, y + top + i * lh, r.Width - 4, lh), fill ? ink : i < LineInk.Length ? t.Of(LineInk[i]) : t.Dim, Ui.Center);
            }
            else Ui.Text(g, Text, Font, new Rectangle(x, 0, r.Width - 2 * x, r.Height), ink, Ui.Center);
            if (Focused && ShowFocusCues) using (var p = new Pen(fill ? t.OnAccent : t.Accent) { DashStyle = DashStyle.Dot }) g.DrawRectangle(p, Ui.S(3), Ui.S(3), r.Width - 1 - 2 * Ui.S(3), r.Height - 1 - 2 * Ui.S(3));
        }
    }

    /// <summary>A few buttons side by side under one small heading.</summary>
    public class Group : Control
    {
        readonly string head;
        public Group(string head, bool joined, params Btn[] b)
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
            this.head = head; Controls.AddRange(b); Joined = joined; AccessibleName = head; Arrange();
        }
        readonly bool Joined;
        public void Arrange()
        {
            int x = 0; foreach (Control c in Controls) { c.Location = new Point(x, Ui.S(17)); x += c.Width + (Joined ? -1 : Ui.S(6)); }
            Size = new Size(Math.Max(x + (Joined ? 1 : -Ui.S(6)), Ui.Width(head, Ui.Small) + 2), Ui.S(17) + Controls[0].Height);
        }
        protected override void OnPaint(PaintEventArgs e) { e.Graphics.Clear(Ui.T.Bg); Ui.Text(e.Graphics, head, Ui.Small, new Rectangle(0, 0, Width, Ui.S(16)), Ui.T.Dim); }
    }

    /// <summary>Lines of text, wrapped to the width, each in its own colour.</summary>
    public class TextBlock : Control
    {
        public class Line { public string T, Mark = ""; public Col C; public Font F; public int Gap; }
        public readonly List<Line> Lines = new List<Line>(); Color back; bool onCard;
        string sig = "";
        public TextBlock(bool onCard) { this.onCard = onCard; SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); SetStyle(ControlStyles.Selectable, false); back = onCard ? Ui.T.Card : Ui.T.Bg; TabStop = false; }
        public void Begin() { Lines.Clear(); }
        public void Add(string t, Col c = Col.Gray, Font f = null, string mark = "", int gap = 0) { if (!string.IsNullOrEmpty(t)) Lines.Add(new Line { T = Ui.Clean(t), C = c, F = f ?? Ui.Body, Mark = mark, Gap = gap }); }
        public void Warn(string t) { Add(t, Col.Yellow, null, "\u25B2"); }
        /// <summary>Done adding: redraws only if something is different.</summary>
        public void End() { string s = string.Join("\n", Lines.Select(l => l.T + (int)l.C).ToArray()); if (s == sig) return; sig = s; AccessibleName = string.Join(" ", Lines.Select(l => l.T).ToArray()); Invalidate(); }
        int Each(Graphics g, int w)
        {
            int y = 0;
            foreach (var l in Lines)
            {
                int x = l.Mark.Length > 0 ? Ui.S(18) : 0; y += Ui.S(l.Gap); int h = Ui.Height(l.T, l.F, w - x);
                if (g != null) { if (x > 0) Ui.Text(g, l.Mark, Ui.Small, new Rectangle(0, y, x, Ui.S(18)), Ui.T.Of(l.C)); Ui.Wrapped(g, l.T, l.F, new Rectangle(x, y, w - x, h + 2), Ui.T.Of(l.C)); }
                y += h + Ui.S(5);
            }
            return y;
        }
        public int HeightFor(int w) { return Each(null, w); }
        protected override void OnPaint(PaintEventArgs e) { e.Graphics.Clear(back); Each(e.Graphics, Width); }
    }

    /// <summary>A titled box that draws its own rows of numbers, bars and meters.</summary>
    public class Card : Control
    {
        public string Title, Note = ""; public Action<Cv> Draw;
        public const int Head = 24, Pad = 10, RowH = 17; int First { get { return Ui.S(Title.Length > 0 ? Head : 6); } } int sig;
        public Card(string title, Action<Cv> draw) { Title = title; Draw = draw; AccessibleName = title; SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); SetStyle(ControlStyles.Selectable, false); TabStop = false; }
        public static int For(int rows) { return Ui.S(Head) + rows * Ui.S(RowH) + Ui.S(6); }
        /// <summary>Draws again only if it would look different: at 4K that is most of what an open window costs.</summary>
        public void Tick() { Ui.Dry = 17; Ui.Mark(Title); Ui.Mark(Note); if (Draw != null) Draw(new Cv(null, Ui.S(Pad), First, Width - 2 * Ui.S(Pad))); if (Ui.Dry != sig) { sig = Ui.Dry; Invalidate(); } }
        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; g.Clear(Ui.T.Card); int p = Ui.S(Pad);
            using (var pen = new Pen(Ui.T.Line)) g.DrawRectangle(pen, 0, 0, Width - 1, Height - 1);
            int tw = Ui.Width(Title, Ui.Bold);
            Ui.Text(g, Title, Ui.Bold, new Rectangle(p, Ui.S(3), Width - 2 * p, Ui.S(20)), Ui.T.Text);
            Ui.Text(g, Note, Ui.Small, new Rectangle(p + tw + p, Ui.S(3), Width - 3 * p - tw, Ui.S(20)), Ui.T.Faint, Ui.Right, true);
            if (Draw != null) Draw(new Cv(g, p, First, Width - 2 * p));
        }
    }

    /// <summary>Draws one row after the other. Positions are fractions of the width behind the labels.</summary>
    public class Cv
    {
        public readonly Graphics G; public readonly int X, W; public int Y; readonly int h = Ui.S(Card.RowH);
        public Cv(Graphics g, int x, int y, int w) { G = g; X = x; Y = y; W = w; }
        public void Next() { Y += h; }
        public Rectangle R(int x, int w) { return new Rectangle(X + x, Y, w, h); }
        public void Text(string t, int x, int w, Col c = Col.White, TextFormatFlags side = Ui.Left, bool mayCut = false) { Ui.Text(G, t, Ui.Body, R(x, w), Ui.T.Of(c), side, mayCut); }
        public void Label(string t) { Text(t, 0, Ui.S(Side - 2), Col.Gray); }
        public const int Side = 90;      // where the values start
        /// <summary>A label and a line of text that takes the rest of the row.</summary>
        public void Row(string label, string t, Col c = Col.White, bool mayCut = false) { Label(label); Text(t, Ui.S(Side), W - Ui.S(Side), c, Ui.Left, mayCut); Next(); }
        Rectangle Slot(int x, int w, double part = .4) { int hh = Math.Max(3, (int)(h * part)); return new Rectangle(X + x, Y + (h - hh) / 2, w, hh); }
        public void Bar(int x, int w, double v, Col c)
        {
            var r = Slot(x, w); if (!(v > 0)) v = 0; if (v > 1) v = 1; if (G == null) { Ui.Mark((int)Math.Round(r.Width * v)); Ui.Mark((int)c ^ r.Y << 8); return; }
            using (var b = new SolidBrush(Ui.T.Track)) G.FillRectangle(b, r);
            using (var b = new SolidBrush(Ui.T.Of(c))) G.FillRectangle(b, r.X, r.Y, (int)Math.Round(r.Width * v), r.Height);
        }
        /// <summary>-60 to 0 dBFS; yellow from -18, red from -6; the tick is the peak.</summary>
        public void Meter(int x, int w, double rms, double peak)
        {
            var r = Slot(x, w, .5); Func<double, int> at = delegate(double a) { double d = a <= 1e-6 ? -120 : 20 * Math.Log10(a); return (int)Math.Round(Math.Max(0, Math.Min(1, (d + 60) / 60)) * r.Width); };
            int f = at(rms), pk = at(peak), y = r.Width * 42 / 60, z = r.Width * 54 / 60; if (G == null) { Ui.Mark(f); Ui.Mark(pk); return; }
            using (var b = new SolidBrush(Ui.T.Track)) G.FillRectangle(b, r);
            using (var b = new SolidBrush(Ui.T.Good)) G.FillRectangle(b, r.X, r.Y, Math.Min(f, y), r.Height);
            if (f > y) using (var b = new SolidBrush(Ui.T.Warn)) G.FillRectangle(b, r.X + y, r.Y, Math.Min(f, z) - y, r.Height);
            if (f > z) using (var b = new SolidBrush(Ui.T.Bad)) G.FillRectangle(b, r.X + z, r.Y, f - z, r.Height);
            if (pk > 0) using (var b = new SolidBrush(pk > z ? Ui.T.Bad : pk > y ? Ui.T.Warn : Ui.T.Text)) G.FillRectangle(b, r.X + Math.Min(pk, r.Width - Ui.S(2)), r.Y - 1, Ui.S(2), r.Height + 2);
        }
        /// <summary>The last minute or so, newest at the right.</summary>
        public void Spark(int x, int w, float[] v, double lo, double hi, Col c)
        {
            var r = Slot(x, w, .8); if (v == null || v.Length < 2 || w < 4) return; if (G == null) { foreach (float q in v) Ui.Mark((int)(q * 200)); return; }
            var p = new List<PointF>(); float dx = (float)r.Width / (History.Keep - 1), x0 = r.Right - dx * (v.Length - 1);
            for (int i = 0; i < v.Length; i++) { double q = (v[i] - lo) / (hi - lo); if (!(q > 0)) q = 0; if (q > 1) q = 1; p.Add(new PointF(x0 + i * dx, (float)(r.Bottom - 1 - q * (r.Height - 2)))); }
            var old = G.SmoothingMode; G.SmoothingMode = SmoothingMode.AntiAlias;
            using (var pen = new Pen(Ui.T.Of(c), Math.Max(1f, Ui.K * 1.2f))) G.DrawLines(pen, p.ToArray());
            G.SmoothingMode = old;
        }
        public void Dot(int x, Col c) { if (G == null) { Ui.Mark((int)c); return; } var old = G.SmoothingMode; G.SmoothingMode = SmoothingMode.AntiAlias; int d = Ui.S(8); using (var b = new SolidBrush(Ui.T.Of(c))) G.FillEllipse(b, X + x, Y + (h - d) / 2f, d, d); G.SmoothingMode = old; }
    }

    public class History
    {
        public const int Keep = 120;
        readonly Dictionary<string, List<float>> d = new Dictionary<string, List<float>>();
        public void Push(string k, float v) { List<float> l; if (!d.TryGetValue(k, out l)) d[k] = l = new List<float>(); l.Add(float.IsNaN(v) || float.IsInfinity(v) ? 0 : v); if (l.Count > Keep) l.RemoveAt(0); }
        public float[] this[string k] { get { List<float> l; return d.TryGetValue(k, out l) ? l.ToArray() : new float[0]; } }
    }

    /// <summary>The room from above. Each speaker is a button, which the speaker test uses to ask where the sound came from.</summary>
    public class RoomMap : Control
    {
        public class Box { public string[] Lines = new string[0]; public Col[] Ink = new Col[0]; public Col C = Col.White; public bool Lit; }
        static readonly string[] names = { "FL", "C", "FR", "LFE", "SL", "SR", "BL", "BR" };
        readonly Dictionary<string, Btn> b = new Dictionary<string, Btn>(); int ch; string you = "you";
        public RoomMap(Action<string> click)
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); AccessibleName = "Room";
            foreach (string n in names) { string who = n; var x = new Btn(n == "LFE" ? "SUB" : n, delegate { if (click != null) click(who); }, SpeakerName(n)) { Still = true, TabStop = false }; b[n] = x; Controls.Add(x); }
        }
        public static string SpeakerName(string n)
        {
            switch (n) { case "FL": return "front left"; case "FR": return "front right"; case "C": return "centre"; case "LFE": return "subwoofer"; case "SL": return "side or rear left"; case "SR": return "side or rear right"; case "BL": return "back left"; default: return "back right"; }
        }
        public void Put(int channels, string who, bool ask, Func<string, Box> f)
        {
            bool moved = ch != channels; ch = channels; if (you != who) { you = who; Invalidate(); }
            foreach (string n in names)
            {
                var x = b[n]; bool show = ch == 8 || (n != "BL" && n != "BR"); if (moved) x.Visible = show; if (!show) continue;
                var y = f(n) ?? new Box(); string say = string.Join("|", y.Lines) + string.Join("", y.Ink.Select(q => (int)q + ",").ToArray()) + (int)y.C + y.Lit + ask; if (x.Tag as string == say) continue; x.Tag = say;
                x.Lines = y.Lines; x.LineInk = y.Ink; x.Ink = y.C; x.On = y.Lit; x.Still = !ask; x.TabStop = ask; x.Cursor = ask ? Cursors.Hand : Cursors.Default;
                x.AccessibleName = SpeakerName(n) + " " + string.Join(" ", y.Lines); x.Invalidate();
            }
            if (moved) { PerformLayout(); Invalidate(); }
        }
        public const int Need = 312;
        protected override void OnLayout(LayoutEventArgs e)
        {
            base.OnLayout(e); if (b.Count < names.Length) return; int w = Ui.S(88), h = Ui.S(60);
            Action<string, double, double> at = delegate(string n, double x, double y) { b[n].Bounds = new Rectangle(Ui.S(12) + (int)(x * (Width - w - Ui.S(24))), Ui.S(12) + (int)(y * (Height - h - Ui.S(24))), w, h); };
            at("FL", 0, .05); at("C", .5, 0); at("FR", 1, .05); at("LFE", .5, .33);
            if (ch == 8) { at("SL", 0, .56); at("SR", 1, .56); at("BL", .2, 1); at("BR", .8, 1); } else { at("SL", 0, .95); at("SR", 1, .95); }
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; g.Clear(Ui.T.Bg); using (var p = new Pen(Ui.T.Line)) g.DrawRectangle(p, 0, 0, Width - 1, Height - 1);
            g.SmoothingMode = SmoothingMode.AntiAlias; int d = Ui.S(26), cx = Width / 2, cy = Ui.S(12) + (int)(.72 * (Height - Ui.S(24)));
            using (var br = new SolidBrush(Ui.T.Dim)) g.FillEllipse(br, cx - d / 2, cy - d / 2, d, d);
            int tw = Math.Min(Width / 2, Ui.Width(you, Ui.Small) + 4); Ui.Text(g, you, Ui.Small, new Rectangle(cx - tw / 2, cy + d / 2 + 2, tw, Ui.S(18)), Ui.T.Text, Ui.Center, true);
        }
    }

    // ======================================================================== icons
    /// <summary>What the icon in the notification area says: which speakers play, and whether all is well.</summary>
    public struct Look { public string Lit; public Col C, Middle; public string Key { get { return Lit + (int)C + "/" + (int)Middle; } } }

    /// <summary>The room from above: you in the middle, five speakers around you. The ones that play are lit.</summary>
    public static class RoomIcon
    {
        static readonly Dictionary<string, double> at = new Dictionary<string, double> { { "C", 0 }, { "FL", -52 }, { "FR", 52 }, { "SL", -128 }, { "SR", 128 } };
        const string All = "C FL FR SL SR";
        // fixed colours: the taskbar can be dark while the apps are light, and the other way round
        static Color Of(Col c)
        {
            switch (c) { case Col.Green: return Color.FromArgb(0x2F, 0xB3, 0x4A); case Col.Cyan: return Color.FromArgb(0x2B, 0x9A, 0xEB); case Col.Yellow: return Color.FromArgb(0xE8, 0xA2, 0x1A); case Col.Red: return Color.FromArgb(0xE8, 0x44, 0x38); default: return Color.FromArgb(0x92, 0x92, 0x92); }
        }
        public static Look For(State s)
        {
            string sev = s.D.Sev; var shm = s.C.Shm; bool live = shm != null && shm.PluginFresh;
            if (s.Blind) return new Look { Lit = "", C = Col.Gray, Middle = Col.Cyan };
            if (sev == "halt" || sev == "stop") return new Look { Lit = "", C = Col.Gray, Middle = Col.Red };
            if (sev == "pause" || sev == "tvoff" || s.C.Suspended) return new Look { Lit = "", C = Col.Gray, Middle = Col.Gray };
            if (s.C.Mode == "off") return new Look { Lit = "FL FR", C = Col.Cyan, Middle = Col.Cyan };
            Col c = sev == "warn" ? Col.Yellow : live && shm.Mode == 2 ? Col.Cyan : Col.Green;
            return sev == "idle" ? new Look { Lit = "", C = Col.Gray, Middle = Col.Green } : new Look { Lit = All, C = c, Middle = c };
        }
        public static void Draw(Graphics g, float size, Look k)
        {
            g.SmoothingMode = SmoothingMode.AntiAlias; g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            float mid = size / 2, ring = size * .375f, dot = size * .235f, me = size * .27f;
            foreach (var p in at)
            {
                bool lit = k.Lit.Split(' ').Contains(p.Key); float d = lit ? dot : dot * .72f; double a = p.Value * Math.PI / 180;
                using (var b = new SolidBrush(Of(lit ? k.C : Col.Gray))) g.FillEllipse(b, mid + ring * (float)Math.Sin(a) - d / 2, mid - ring * (float)Math.Cos(a) - d / 2, d, d);
            }
            using (var b = new SolidBrush(Of(k.Middle))) g.FillEllipse(b, mid - me / 2, mid - me / 2, me, me);
        }
        public static Bitmap Picture(int size, Look k, bool tile)
        {
            var bmp = new Bitmap(size, size, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(bmp))
            {
                if (tile)
                {
                    g.SmoothingMode = SmoothingMode.AntiAlias; float r = size * .36f, w = size - .5f;
                    using (var p = new GraphicsPath()) { p.AddArc(0, 0, r, r, 180, 90); p.AddArc(w - r, 0, r, r, 270, 90); p.AddArc(w - r, w - r, r, r, 0, 90); p.AddArc(0, w - r, r, r, 90, 90); p.CloseFigure(); using (var b = new SolidBrush(Color.FromArgb(0x20, 0x28, 0x30))) g.FillPath(b, p); }
                    g.TranslateTransform(size * .1f, size * .1f); Draw(g, size * .8f, k);
                }
                else Draw(g, size, k);
            }
            return bmp;
        }
        public static Icon Tray(int size, Look k)
        {
            using (var b = Picture(size, k, false))
            {
                IntPtr h = b.GetHicon();
                try { using (var i = Icon.FromHandle(h)) return (Icon)i.Clone(); } finally { DestroyIcon(h); }
            }
        }
        [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr h);
        /// <summary>The program's own icon as an .ico file. Roomfill.ps1 has it written, then builds it into the exe.</summary>
        public static void Write(Stream to)
        {
            int[] sizes = { 16, 20, 24, 32, 40, 48, 64, 256 }; var k = new Look { Lit = All, C = Col.Green, Middle = Col.Cyan };
            var png = sizes.Select(delegate(int n) { using (var b = Picture(n, k, true)) using (var m = new MemoryStream()) { b.Save(m, ImageFormat.Png); return m.ToArray(); } }).ToList();
            var w = new BinaryWriter(to); w.Write((short)0); w.Write((short)1); w.Write((short)sizes.Length); int at0 = 6 + 16 * sizes.Length;
            for (int i = 0; i < sizes.Length; i++) { w.Write((byte)(sizes[i] & 255)); w.Write((byte)(sizes[i] & 255)); w.Write((short)0); w.Write((short)1); w.Write((short)32); w.Write(png[i].Length); w.Write(at0); at0 += png[i].Length; }
            foreach (var p in png) w.Write(p); w.Flush();
        }
        public static Icon App() { using (var m = new MemoryStream()) { Write(m); m.Position = 0; return new Icon(m, SystemInformation.IconSize); } }
    }
}
'@
$DashSrc["Pages.cs"] = @'
// Roomfill's window, part 4: the pages. Each one gets a State four times a second (Put), places its controls for a width (Lay),
// and answers a few keys. Whatever changes something goes to the engine; a page never waits for it.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace RoomfillDash
{
    /// <summary>What the pages may ask for. The window answers with the engine; the self-test with nothing.</summary>
    public class Hands
    {
        public Engine E; public Action<string> Spy; public Action<string> Go = delegate { }; public Func<string, string, string> Ask = delegate { return null; }; public Action<string> Copy = delegate { };
        public void Do(string cmd) { if (Spy != null) Spy(cmd); if (E != null) E.Do(cmd); }
    }

    public abstract class Page : Panel
    {
        protected readonly Hands H; protected readonly Panel Body = new Panel(); protected const int Gap = 8; public State S = new State();
        protected Page(Hands h) { H = h; BackColor = Body.BackColor = Ui.T.Bg; Controls.Add(Body); }
        /// <summary>Places everything for this width and returns the height used.</summary>
        protected abstract int Lay(int w);
        protected abstract void Show(State s);
        public virtual bool Key(Keys k) { return false; }
        /// <summary>The page comes to the front or goes away.</summary>
        public virtual void Front(bool on) { }
        public void Put(State s) { S = s; Show(s); Arrange(); }
        public void Arrange()
        {
            if (Width < 50) return; var want = new Size(Width, Math.Max(Lay(Width), 1)); if (Body.Size != want) Body.Size = want;      // it fits: the window picks its scale so that nothing has to scroll
        }
        protected override void OnResize(EventArgs e) { base.OnResize(e); Arrange(); }
        public int Used { get { return Body.Height; } }
        protected static void At(Control c, int x, int y, int w, int h) { var r = new Rectangle(x, y, w, h); if (c.Bounds != r) c.Bounds = r; }
        /// <summary>Left to right, on to the next line when full. Returns the bottom.</summary>
        protected static int Flow(IEnumerable<Control> l, int x, int y, int w, int gap)
        {
            int cx = x, bottom = y, line = 0;
            foreach (var c in l) { if (cx > x && cx + c.Width > x + w) { cx = x; y += line + Ui.S(8); line = 0; } At(c, cx, y, c.Width, c.Height); cx += c.Width + gap; line = Math.Max(line, c.Height); bottom = y + line; }
            return bottom;
        }
        // Control.Visible answers no for everything on a page that isn't in front, so what was asked for is kept here.
        readonly Dictionary<Control, bool> seen = new Dictionary<Control, bool>();
        protected void See(Control c, bool on) { if (Seen(c) == on && seen.ContainsKey(c)) return; seen[c] = on; c.Visible = on; }
        protected bool Seen(Control c) { bool on; return !seen.TryGetValue(c, out on) || on; }
    }

    // ======================================================================== status
    public class StatusPage : Page
    {
        readonly Btn ai, dsp, off, night, v0, v3, v6, seat, stereo; readonly List<Control> groups = new List<Control>(); readonly Group seatGroup;
        readonly Card path, levels, sources, upmix, aiCard, res, events; readonly History hist = new History();

        public StatusPage(Hands h) : base(h)
        {
            ai = new Btn("Surround + AI", delegate { H.Do("ai"); }, "Stereo becomes surround, and the AI keeps dialogue in the centre  (1; A switches the AI)");
            dsp = new Btn("Surround", delegate { H.Do("dsp"); }, "Stereo becomes surround, without the AI");
            off = new Btn("Original stereo", delegate { H.Do("off"); }, "Stereo stays on the front speakers; real 5.1/7.1 still passes through  (2)");
            night = new Btn("Night mode", delegate { H.Do("night"); }, "Holds back whatever is much louder than the dialogue  (N)");
            v0 = new Btn("Normal", delegate { H.Do("boost 0"); }, "Voices as they are  (V goes round)"); v3 = new Btn("+3 dB", delegate { H.Do("boost 3"); }, "Voices 3 dB over the rest  (V goes round)"); v6 = new Btn("+6 dB", delegate { H.Do("boost 6"); }, "Voices 6 dB over the rest  (V goes round)");
            seat = new Btn("Off", SeatMenu, "The seat the PC's sound is corrected for  (C goes round)"); seat.Fit(118);
            stereo = new Btn("Stereo only", delegate { H.Do("layout"); }, "Sets the TV output to two channels, for example for a headphone game  (L)");
            seatGroup = new Group("Seat", false, seat);
            groups.AddRange(new Control[] { new Group("Sound", true, ai, dsp, off), new Group("Voices", true, v0, v3, v6), new Group("Loud effects", false, night), seatGroup, new Group("Output", false, stereo) });
            path = new Card("", DrawPath) { AccessibleName = "Signal path" }; levels = new Card("Levels", DrawLevels); sources = new Card("Sources", DrawSources); upmix = new Card("Upmix", DrawUpmix);
            aiCard = new Card("AI", DrawAi) { Note = "DeepFilterNet3 + YAMNet" }; res = new Card("Resources", DrawRes); events = new Card("Events", DrawEvents);
            Body.Controls.AddRange(groups.ToArray()); Body.Controls.AddRange(new Control[] { path, levels, sources, upmix, aiCard, res, events });
        }

        void SeatMenu()
        {
            var m = new ContextMenuStrip(); Menus.Dress(m); Menus.Seats(m.Items, S, H.Do); m.Closed += delegate { BeginInvoke(new Action(m.Dispose)); };
            m.Show(seat, new Point(0, seat.Height));
        }

        protected override void Show(State s)
        {
            var c = s.C; bool can = !s.Blind && !c.Suspended && s.Busy.Length == 0;
            ai.Put("Surround + AI", c.Mode == "ai", can && c.AiInstalled); dsp.Put("Surround", c.Mode == "dsp", can); off.Put("Original stereo", c.Mode == "off" && !s.Blind, can);
            night.Put("Night mode", c.Night > 0, can);
            v0.Put("Normal", c.Boost < .25 && !s.Blind, can); v3.Put("+3 dB", c.Boost >= .25 && c.Boost < .75, can); v6.Put("+6 dB", c.Boost >= .75, can);
            string name = s.Room.InUse != null ? s.Room.InUse.Name : s.Room.ActiveSeat < 0 ? "Your own" : "Off"; bool wide = seat.Text != name;
            seat.Put(name, s.Room.ActiveSeat != 0, !s.Blind); if (wide) { seat.Fit(118); seatGroup.Arrange(); }
            stereo.Put("Stereo only", c.Layout == "stereo", can);
            var shm = c.Shm;
            if (shm != null && shm.PluginFresh) { hist.Push("corr", shm.Corr); hist.Push("centre", shm.CentreShare); hist.Push("rear", shm.RearShare); hist.Push("dlg", shm.Dialogue); hist.Push("infer", shm.InferMs); }
            if (shm != null && shm.TeleFresh) { hist.Push("cpu", shm.CpuOther); hist.Push("gpu", shm.Gpu); }
            bool live = Live;
            levels.Note = live ? "dBFS, from the plugin" : c.Au != null && c.Au.TargetPeaks.Length > 0 ? "peaks, from Windows" : "";
            upmix.Note = live ? Ui.N("limiter {0:0.0} dB", shm.LimiterDb) : "";
            foreach (var x in new[] { path, levels, sources, upmix, aiCard, res, events }) x.Tick();
        }
        bool Live { get { return S.C.Shm != null && S.C.Shm.PluginFresh; } }

        int NotesHeight(int w) { int h = 0; foreach (var n in S.D.Notes) h += Ui.Height(Ui.Clean(n.T), Ui.Body, w - Ui.S(18)) + Ui.S(2); return h; }

        /// <summary>Everything at once: the switches, the signal path, and three columns of two cards. The lower row takes what is left.</summary>
        protected override int Lay(int w)
        {
            int p = Ui.S(12), g = Ui.S(Gap), iw = w - 2 * p, y = Flow(groups, p, 0, iw, Ui.S(14)) + g;
            int h = Ui.S(6 + 36 + 5) + NotesHeight(iw - 2 * Ui.S(Card.Pad)); At(path, p, y, iw, h); y += h + g;
            int cw = (iw - 2 * g) / 3, up = Card.For(Live && S.C.Shm.Channels == 8 ? 10 : 8), low = Math.Max(Card.For(7), Height - y - up - g - p);
            At(levels, p, y, cw, up); At(upmix, p + cw + g, y, cw, up); At(aiCard, p + 2 * (cw + g), y, cw, up); y += up + g;
            At(sources, p, y, cw, low); At(res, p + cw + g, y, cw, low); At(events, p + 2 * (cw + g), y, cw, low); return y + low + p;
        }

        // ---------------------------------------------------------------- drawing
        void DrawPath(Cv v)
        {
            var g = v.G; int n = S.D.Stages.Count, y = v.Y;
            if (n == 0) { v.Text(S.Blind ? "hidden while the blind test runs" : "looking ...", 0, v.W, Col.DarkGray); return; }
            int cell = v.W / n;
            for (int i = 0; i < n; i++)
            {
                var st = S.D.Stages[i]; int x = v.X + i * cell;
                Ui.Text(g, st.Label == "EQUALIZER APO" ? "Equalizer APO" : st.Label == "TV / BAR" ? "TV / soundbar" : st.Label == "AI ASSIST" ? "AI" : Ui.Cap(st.Label.ToLowerInvariant()), Ui.Small, new Rectangle(x, y, cell - Ui.S(18), Ui.S(17)), Ui.T.Dim);
                v.Y = y + Ui.S(17); v.Dot(i * cell, st.C); Ui.Text(g, Ui.Clean(st.Text), Ui.Bold, new Rectangle(x + Ui.S(13), v.Y, cell - Ui.S(29), Ui.S(18)), Ui.T.Of(st.C));
                if (i < n - 1) Ui.Text(g, "\u203A", Ui.Title, new Rectangle(x + cell - Ui.S(18), y + Ui.S(6), Ui.S(17), Ui.S(24)), Ui.T.Faint);
            }
            y += Ui.S(38);
            foreach (var note in S.D.Notes)
            {
                string t = Ui.Clean(note.T); int w = v.W - Ui.S(18), h = Ui.Height(t, Ui.Body, w);
                Ui.Text(g, "\u25B2", Ui.Small, new Rectangle(v.X, y, Ui.S(18), Ui.S(18)), Ui.T.Of(note.C)); Ui.Wrapped(g, t, Ui.Body, new Rectangle(v.X + Ui.S(18), y, w, h + 2), Ui.T.Of(note.C)); y += h + Ui.S(2);
            }
        }

        static void Level(Cv v, string side, string name, double rms, double peak)
        {
            v.Text(side, 0, Ui.S(30), Col.DarkGray); v.Text(name, Ui.S(31), Ui.S(32), name == "C" || name == "L" || name == "R" ? Col.White : Col.Gray);
            v.Meter(Ui.S(64), v.W - Ui.S(64) - Ui.S(50), rms, peak); v.Text(Ui.Db(rms), v.W - Ui.S(44), Ui.S(44), Col.White, Ui.Right); v.Next();
        }
        void DrawLevels(Cv v)
        {
            var shm = S.C.Shm; var au = S.C.Au;
            if (Live)
            {
                for (int i = 0; i < 2; i++) Level(v, i == 0 ? "in" : "", i == 0 ? "L" : "R", shm.InRms[i], shm.InPeak[i]);
                string[] n = shm.Channels == 8 ? new[] { "FL", "FR", "C", "LFE", "BL", "BR", "SL", "SR" } : new[] { "FL", "FR", "C", "LFE", "SL", "SR" };
                for (int i = 0; i < n.Length; i++) Level(v, i == 0 ? "out" : "", n[i], shm.OutRms[i], shm.OutPeak[i]);
            }
            else if (au != null && au.TargetPeaks.Length > 0)
            {
                string[] n = { "FL", "FR", "C", "LFE", "SL", "SR", "BL", "BR" };
                for (int i = 0; i < Math.Min(n.Length, au.TargetPeaks.Length); i++) Level(v, i == 0 ? "out" : "", n[i], au.TargetPeaks[i], au.TargetPeaks[i]);
            }
            else v.Text(S.Blind ? "hidden while the blind test runs" : "no signal: nothing reaches the TV", 0, v.W, Col.DarkGray);
        }

        void DrawSources(Cv v)
        {
            var l = S.C.Au == null ? new List<Session>() : S.C.Au.Sessions.Where(s => s.Process != "system sounds" || s.Active).OrderBy(s => s.Active ? 0 : 1).ThenBy(s => -s.Peak).Take(7).ToList();
            if (l.Count == 0) { v.Text(S.Blind ? "hidden while the blind test runs" : "no app has audio open", 0, v.W, Col.DarkGray); return; }
            foreach (var s in l)
            {
                int nw = Ui.S(96), dw = s.OnTarget ? 0 : Ui.S(88), mw = v.W - nw - Ui.S(20) - dw - Ui.S(54);
                v.Dot(0, s.Active ? Col.Green : Col.DarkGray); v.Text(s.Process, Ui.S(14), nw - Ui.S(8), s.Active ? Col.White : Col.DarkGray, Ui.Left, true);
                if (s.Active) { v.Meter(nw + Ui.S(14), mw, s.Peak, s.Peak); v.Text(Ui.Db(s.Peak), nw + Ui.S(14) + mw + Ui.S(4), Ui.S(44), Col.White, Ui.Right); } else v.Text("paused", nw + Ui.S(14), Ui.S(80), Col.DarkGray);
                if (dw > 0) v.Text("other output", v.W - dw, dw, Col.Yellow, Ui.Right);
                v.Next();
            }
        }

        void Share(Cv v, string label, double x, string say, Col c, string key, double lo, double hi)
        {
            int l = Ui.S(Cv.Side), b = Ui.S(50), n = Ui.S(74); v.Label(label); v.Bar(l, b, x, c); v.Text(say, l + b, n - Ui.S(8), Col.White, Ui.Right); v.Spark(l + b + n, v.W - l - b - n, hist[key], lo, hi, c); v.Next();
        }
        void DrawUpmix(Cv v)
        {
            var shm = S.C.Shm; var c = S.C;
            if (!Live) { v.Text(S.Blind ? "hidden while the blind test runs" : c.Mode == "off" ? "off: stereo stays stereo" : "waiting for sound", 0, v.W, Col.DarkGray); return; }
            Share(v, "Width", 1 - shm.Corr, Ui.N("corr {0:0.00}", shm.Corr), Col.Cyan, "corr", 1, -1);
            Share(v, "To centre", shm.CentreShare, Ui.N("{0:0}%", 100 * shm.CentreShare), Col.White, "centre", 0, 1);
            Share(v, "To rears", shm.RearShare, Ui.N("{0:0}%", 100 * shm.RearShare), Col.Cyan, "rear", 0, .6);
            float[] p = shm.Params, a = shm.Applied; int sx = Ui.S(48), t = (v.W - sx) / 3;
            v.Label("Dials"); string[] dn = { "centre", "rears", "lock" }; for (int i = 0; i < 3; i++) v.Text(Ui.N("{0} {1:0.00}", dn[i], p[2 + i] + a[i]), sx + i * t, t); v.Next();
            if (c.Mode == "ai") { v.Label("Scene"); for (int i = 0; i < 3; i++) v.Text(Ui.N("{0:+0.00;-0.00;0.00}", a[i]), sx + i * t, t, Col.Magenta); v.Next(); }
            bool acts = shm.Mode == 1 || shm.Mode == 2;
            if (c.ExtrasReached && c.Mode != "off" && c.Night > 0) v.Row("Night mode", acts && shm.NightDb < -0.5 ? Ui.N("holding back {0:0.0} dB", -shm.NightDb) : "on, nothing too loud", acts && shm.NightDb < -0.5 ? Col.Yellow : Col.White);
            if (c.ExtrasReached && c.Mode != "off" && c.Boost > 0) v.Row("Voices", Ui.N("+{0:0.#} dB ", 6 * c.Boost) + (shm.Mode == 1 && (c.Mode != "ai" || shm.NnWeight < 0.3) ? "(waits for the AI)" : "over the rest"));
            var up = TimeSpan.FromSeconds(shm.Hops / 100.0); v.Row("Upmixed", (up.TotalHours >= 1 ? Ui.N("{0} h {1:00} m", (int)up.TotalHours, up.Minutes) : Ui.N("{0} m {1:00} s", up.Minutes, up.Seconds)) + Ui.N(" so far, {0:0}% wet", 100 * shm.MixW), Col.Gray);
        }

        void DrawAi(Cv v)
        {
            var shm = S.C.Shm; var c = S.C;
            string no = S.Blind ? "hidden while the blind test runs" : !c.AiInstalled ? "not installed (reinstall without -NoAI)" : c.Mode != "ai" ? "off in this mode" : shm == null || !shm.SideFresh ? (Live ? "the AI is NOT running" : "waiting for sound") : "";
            if (no.Length > 0) { v.Text(no, 0, v.W, no.Contains("NOT") ? Col.Red : Col.DarkGray); return; }
            int ss = Math.Max(0, Math.Min(3, shm.SideState)); Col sc = ss == 1 ? Col.Green : ss == 2 ? Col.Yellow : Col.DarkGray;
            v.Label("State"); v.Dot(Ui.S(Cv.Side), sc); v.Text(new[] { "starting", "active", "yielding", "idle" }[ss], Ui.S(103), Ui.S(56), sc); v.Text((shm.Flags & 8) != 0 ? "on GPU (DirectML)" : "on CPU", Ui.S(160), v.W - Ui.S(160), Col.Gray); v.Next();
            if (ss == 2) v.Row("Paused for", shm.Reason, Col.Yellow, true);
            if (ss == 1)
            {
                float d = Live ? shm.Dialogue : 0; Share(v, "Dialogue", d, Ui.N("{0:0}%", 100 * d), Col.Yellow, "dlg", 0, 1);
                int l = Ui.S(Cv.Side); v.Label("Inference"); v.Text(Ui.N("{0:0.0} ms", shm.InferMs), l, Ui.S(58)); v.Text(Ui.N("w {0:0.00} age {1:0}", shm.NnWeight, shm.MaskAge), l + Ui.S(59), Ui.S(90), Col.DarkGray); v.Spark(l + Ui.S(151), v.W - l - Ui.S(151), hist["infer"], 0, 40, Col.Cyan); v.Next();
            }
            if ((shm.Flags & 32) == 0) { v.Row("Scene", "classifier not loaded", Col.DarkGray); return; }
            for (int i = 0; i < 4; i++)
            {
                bool on = shm.SceneId == i + 1; int x = Ui.S(Cv.Side); if (i == 0) v.Label("Scene");
                v.Text(Dashboard.SceneNames[i], x, Ui.S(50), on ? Col.Magenta : Col.DarkGray); v.Bar(x + Ui.S(52), v.W - x - Ui.S(92), shm.Score[i], on ? Col.Magenta : Col.DarkGray); v.Text(Ui.N("{0:0.00}", shm.Score[i]), v.W - Ui.S(36), Ui.S(36), on ? Col.White : Col.DarkGray, Ui.Right); v.Next();
            }
        }

        void DrawRes(Cv v)
        {
            var shm = S.C.Shm; var c = S.C; int l = Ui.S(Cv.Side);
            if (shm != null && shm.TeleFresh)
            {
                v.Row("AI process", Ui.N("CPU {0:0.0}%  {1:0} MB  GPU {2:0}%", shm.OwnCpu, shm.OwnMb, shm.Duty));
                int half = (v.W - l) / 2; v.Label("This PC"); v.Text(Ui.N("CPU {0:0}%", shm.CpuOther), l, Ui.S(66)); v.Spark(l + Ui.S(66), half - Ui.S(72), hist["cpu"], 0, 100, Col.Gray);
                v.Text(shm.Gpu < 0 ? "GPU -" : Ui.N("GPU {0:0}%", shm.Gpu), l + half, Ui.S(66)); v.Spark(l + half + Ui.S(66), half - Ui.S(66), hist["gpu"], 0, 100, Col.Gray); v.Next();
                v.Row("Graphics", (shm.VramTot > 0 ? Ui.N("memory {0:0.0} of {1:0.0} GB   ", shm.Vram / 1024, shm.VramTot / 1024) : "") + (shm.Temp > 0 ? Ui.N("{0:0} \u00B0C", shm.Temp) : ""), shm.Temp > 80 ? Col.Yellow : Col.White);
                string why = (shm.Flags & 1) != 0 ? "never yields while VLC plays" : (shm.Flags & 2) != 0 ? "armed; a Steam game runs" : (shm.Flags & 4) != 0 ? "armed; a fullscreen app runs" : "armed for games, heavy load";
                v.Row("Yield guard", shm.SideState == 2 ? "yielding to " + shm.Reason : why, shm.SideState == 2 ? Col.Yellow : Col.Gray, shm.SideState == 2);
            }
            else v.Row("AI process", S.Blind ? "hidden during the test" : c.Mode == "ai" ? "reports once sound has played" : "not used in this mode", Col.DarkGray);
            v.Row("TV format", c.Layout + (c.K.Format.Length > 0 ? " \u2192 " + c.K.Format.Replace(" 48000 Hz", "") : ""), Col.Gray, true);
            v.Row("Audio engine", c.Audiodg == "-" ? "-" : c.Audiodg == "asleep" ? "asleep" : "CPU " + c.Audiodg, Col.Gray);
            var w = c.Web;
            if (w == null || !w.Running) v.Row("Phone page", "off", Col.DarkGray);
            else if (w.LocalhostOnly) v.Row("Phone page", "only this PC can reach it", Col.Yellow);
            else if (w.Net != null && w.Net.Checked && !w.Net.OkForLan) v.Row("Phone page", "blocked by the firewall", Col.Yellow);
            else v.Row("Phone page", w.ConnectedPhones > 0 ? w.ConnectedPhones + (w.ConnectedPhones == 1 ? " phone" : " phones") + " connected" : "on, no phone connected", w.ConnectedPhones > 0 ? Col.Green : Col.Gray);
        }

        void DrawEvents(Cv v)
        {
            if (S.Events.Count == 0) { v.Text("changes appear here as they happen", 0, v.W, Col.DarkGray); return; }
            foreach (var e in S.Events.Take(Math.Max(1, (events.Height - Ui.S(Card.Head)) / Ui.S(Card.RowH)))) { v.Text(e.Item1, 0, Ui.S(62), Col.DarkGray); v.Text(Ui.Clean(e.Item2), Ui.S(66), v.W - Ui.S(66), e.Item3, Ui.Left, true); v.Next(); }
        }

        public override bool Key(Keys k)
        {
            switch (k)
            {
                case Keys.D1: case Keys.NumPad1: H.Do("upmix"); return true;
                case Keys.D2: case Keys.NumPad2: H.Do("off"); return true;
                case Keys.A: H.Do("ai_toggle"); return true;
                case Keys.N: H.Do("night"); return true;
                case Keys.V: H.Do("voices"); return true;
                case Keys.C: H.Do("seat_next"); return true;
                case Keys.L: H.Do("layout"); return true;
                case Keys.O: H.Do("output_tv"); return true;
                case Keys.E: H.Do("tuning"); return true;
                case Keys.G: H.Do("logs"); return true;
                default: return false;
            }
        }
    }

    // ======================================================================== speaker test
    public class SpeakerPage : Page
    {
        readonly Btn start, ok, silent, repeat, stop; readonly TextBlock head = new TextBlock(false), side = new TextBlock(false); readonly RoomMap map;
        public SpeakerPage(Hands h) : base(h)
        {
            start = new Btn("Start the test", delegate { if (H.E != null) H.E.SpkStart(); }, "Enter");
            ok = new Btn("Heard it there", delegate { Answer("ok", ""); }, "Enter"); silent = new Btn("Silent", delegate { Answer("silent", ""); }, "S"); repeat = new Btn("Play again", delegate { if (H.E != null) H.E.SpkRepeat(); }, "R"); stop = new Btn("Stop", delegate { if (H.E != null) H.E.SpkStop(); }, "Esc");
            map = new RoomMap(delegate(string n) { if (Asking) Answer(n == S.Spk.Current ? "ok" : "wrong", n == S.Spk.Current ? "" : n); });
            Body.Controls.AddRange(new Control[] { head, start, ok, silent, repeat, stop, map, side });
        }
        bool Asking { get { return S.Spk.Phase == "playing" || S.Spk.Phase == "waiting"; } }
        void Answer(string what, string heard) { if (H.E != null && Asking) H.E.SpkAnswer(what, heard, S.Spk.Index); }

        protected override void Show(State s)
        {
            var t = s.Spk; bool ask = Asking, over = t.Phase == "done" || t.Phase == "aborted";
            head.Begin();
            if (ask)
            {
                head.Add(Ui.Cap(t.CurrentLabel.Length > 0 ? t.CurrentLabel : t.Current) + " (" + (t.Current == "LFE" ? "SUB" : t.Current) + ")", t.Playing ? Col.Green : Col.White, Ui.Big);
                head.Add("Speaker " + (t.Index + 1) + " of " + t.Total + ". " + (t.Playing ? "Playing pink noise ..." : "Did you hear it from the right place? If it came from somewhere else, click the speaker you heard."), Col.Gray);
            }
            else if (t.Phase == "starting") { head.Add("Getting ready", Col.White, Ui.Big); head.Add("Switching Roomfill off first, so that it can't spread the tones. It comes back afterwards (" + t.PrevMode + ")."); }
            else
            {
                head.Add(t.Phase == "aborted" ? "Test stopped" : over ? "Finished" : "Does every speaker play in its place?", Col.White, Ui.Title);
                if (over) head.Add(t.Summary, t.Results.Count > 0 && t.Results.All(r => r.Result == "ok") ? Col.Green : Col.Yellow);
                else head.Add("Quiet pink noise, 2 seconds from each speaker in turn; you say whether it came from there. Roomfill is off while it runs. The phone can answer too.");
            }
            head.End();
            side.Begin();
            if (t.Phase == "error") side.Warn(t.Error);
            if (!ask && t.Phase != "starting")
            {
                if (t.PreflightOk) side.Add("Ready: the TV is the output, in surround, and nothing else plays.", Col.Green, null, "\u25CF"); else if (t.Phase != "error") foreach (string i in t.PreflightIssues) side.Warn(i);
            }
            foreach (string f in t.Fixes) side.Add(f, over && t.Results.All(r => r.Result == "ok") ? Col.Green : Col.Yellow, null, "", 4);
            if (over && t.PrevMode != "off") side.Add("Your mode (" + t.PrevMode + "): " + (t.ModeRestored ? "restored." : "coming back ..."), Col.Gray, null, "", 4);
            if (over && t.ReportPath.Length > 0) side.Add("Saved: " + t.ReportPath, Col.DarkGray, Ui.Small, "", 4);
            side.End();
            map.Put(t.LayoutCh, "you", ask, delegate(string n)
            {
                var r = t.Results.FirstOrDefault(x => x.Expected == n); bool now = ask && t.Current == n; var b = new RoomMap.Box { Lit = now && t.Playing };
                if (now) { b.C = Col.Cyan; b.Lines = new[] { t.Playing ? "playing" : "this one?" }; b.Ink = new[] { Col.Cyan }; }
                else if (r != null) { b.C = r.Result == "ok" ? Col.Green : r.Result == "wrong" ? Col.Yellow : Col.Red; b.Lines = new[] { r.Result == "wrong" ? "heard at " + (r.HeardAt == "LFE" ? "SUB" : r.HeardAt) : r.Result }; b.Ink = new[] { b.C }; }
                return b;
            });
            See(start, !ask && t.Phase != "starting"); start.Put(over ? "Run it again" : "Start the test", false, true); start.Fit();
            See(ok, ask); See(silent, ask); See(repeat, ask); See(stop, ask || t.Phase == "starting");
        }
        protected override int Lay(int w)
        {
            int p = Ui.S(12), iw = w - 2 * p, y = Ui.S(4), h = head.HeightFor(iw); At(head, p, y, iw, h); y += h + Ui.S(6);
            y = Flow(new Control[] { start, ok, silent, repeat, stop }.Where(Seen), p, y, iw, Ui.S(8)) + Ui.S(10);
            int mw = w >= Ui.S(720) ? iw * 6 / 10 : iw; At(map, p, y, mw, Ui.S(RoomMap.Need + 30));
            if (mw < iw) { int sw = iw - mw - p; At(side, p + mw + p, y, sw, side.HeightFor(sw) + 4); return Math.Max(map.Bottom, side.Bottom) + p; }
            At(side, p, map.Bottom + p, iw, side.HeightFor(iw) + 4); return side.Bottom + p;
        }
        public override bool Key(Keys k)
        {
            if (k == Keys.Enter) { if (Asking) Answer("ok", ""); else if (H.E != null && S.Spk.Phase != "starting") H.E.SpkStart(); return true; }
            if (k == Keys.Escape && S.Spk.Active) { if (H.E != null) H.E.SpkStop(); return true; }
            if (k == Keys.S && Asking) { Answer("silent", ""); return true; }
            if (k == Keys.R && Asking) { if (H.E != null) H.E.SpkRepeat(); return true; }
            return S.Spk.Active;
        }
    }

    // ======================================================================== room check and seats
    public class RoomPage : Page
    {
        readonly TextBlock head = new TextBlock(false), side = new TextBlock(false), result = new TextBlock(false); readonly RoomMap map = new RoomMap(null); readonly Btn off, phone, firewall, stop; readonly Card progress, mic;
        readonly List<Btn> use = new List<Btn>(), ren = new List<Btn>(); readonly List<TextBlock> info = new List<TextBlock>(); string seatSig = "-";
        public RoomPage(Hands h) : base(h)
        {
            off = new Btn("No correction", delegate { H.Do("seat 0"); }, "0"); phone = new Btn("Measure with the phone", delegate { H.Do("web_on"); H.Go("phone"); }, "Shows the code for the phone; the measuring starts there, in its Room check tab  (P)");
            firewall = new Btn("Fix the firewall", delegate { H.Do("firewall"); }, "Checks whether the phone can reach this PC, and repairs it  (F)"); stop = new Btn("Stop", delegate { if (H.E != null) H.E.RoomStop(); }, "Esc");
            progress = new Card("Measuring", DrawProgress); mic = new Card("Phone microphone", DrawMic);
            Body.Controls.AddRange(new Control[] { head, off, phone, firewall, stop, progress, mic, side, map, result });
        }
        void Seats(State s)
        {
            string sig = string.Join("|", s.Room.Seats.Select(x => x.Id.ToString()).ToArray()); if (sig == seatSig) return; seatSig = sig;
            foreach (Control c in use.Cast<Control>().Concat(ren.Cast<Control>()).Concat(info.Cast<Control>()).ToList()) { Body.Controls.Remove(c); c.Dispose(); }
            use.Clear(); ren.Clear(); info.Clear();
            foreach (var x in s.Room.Seats)
            {
                int id = x.Id; var u = new Btn(x.Name, delegate { H.Do("seat " + id); }, "Correct the PC's sound for this seat  (" + id + ")"); var t = new TextBlock(false);
                var r = new Btn("Rename", delegate { Rename(id); }); use.Add(u); ren.Add(r); info.Add(t); Body.Controls.Add(u); Body.Controls.Add(r); Body.Controls.Add(t);
            }
        }
        void Rename(int id) { var x = S.Room.Seats.FirstOrDefault(q => q.Id == id); if (x == null) return; string n = H.Ask("New name for this seat", x.Name); if (!string.IsNullOrEmpty(n) && H.E != null) H.E.RoomRename(id, n); }

        protected override void Show(State s)
        {
            var r = s.Room; Seats(s);
            head.Begin(); head.Add("Seats", Col.White, Ui.Title);
            head.Add(r.InUse != null ? "The PC's sound is corrected for " + r.InUse.Name + ". The TV's own apps are not affected." : r.ActiveSeat < 0 ? "Your own room.txt is in use." : r.Seats.Count == 0 ? "No seat is measured yet. The phone listens where your head goes, while the PC plays a sweep on each speaker." : "No correction is on. Choose the seat you are in.", r.InUse != null ? Col.Green : Col.Gray);
            if (r.Error.Length > 0) head.Warn(r.Error); if (r.Learning) head.Add("Learning from the recordings ..."); head.End();
            off.Put("No correction", r.ActiveSeat == 0, !r.Active && !s.Blind); phone.Put("Measure with the phone", false, true); See(stop, r.Active);
            for (int i = 0; i < use.Count && i < r.Seats.Count; i++)
            {
                var x = r.Seats[i]; use[i].Put(x.Name, x.Id == r.ActiveSeat, !r.Active && x.Fix.Ok && !s.Blind); ren[i].Put("Rename", false, !r.Active); var t = info[i]; t.Begin();
                if (!x.Fix.Ok) t.Add(x.Fix.Error, Col.Yellow, Ui.Small);
                else t.Add("measured " + x.Measured.ToString("yyyy-MM-dd HH:mm") + (x.Fix.Channels.Count == 0 ? "" : Ui.N("; at most {0:0.0} dB quieter and {1:0.0} ms later", -x.Fix.Channels.Min(q => q.TrimDb), x.Fix.MaxDelayMs)), Col.DarkGray, Ui.Small);
                t.End();
            }
            side.Begin(); if (r.PreflightOk) side.Add("The PC is ready to measure in " + (r.LayoutCh == 8 ? "7.1" : "5.1") + ".", Col.Green, null, "\u25CF"); else foreach (string i in r.PreflightIssues) side.Warn(i); side.End();
            bool fix = r.InUse != null && r.InUse.Fix.Ok; See(map, fix); See(result, fix);
            if (fix)
            {
                var a = r.InUse.Fix;
                map.Put(a.LayoutCh, r.InUse.Name, false, delegate(string n)
                {
                    var c = a.Channels.FirstOrDefault(q => q.Name == n); if (c == null) return new RoomMap.Box { C = Col.DarkGray };
                    bool q0 = c.TrimDb > -0.05, l0 = c.DelayMs < 0.05;
                    return new RoomMap.Box { Lines = new[] { q0 ? "0 dB" : Ui.N("{0:0.0} dB", c.TrimDb), l0 ? "0 ms" : Ui.N("+{0:0.0} ms", c.DelayMs) }, Ink = new[] { q0 ? Col.DarkGray : Col.Yellow, l0 ? Col.DarkGray : Col.Cyan } };
                });
                result.Begin(); result.Add(a.Summary, Col.White); foreach (string n in a.Notes) result.Warn(n); result.End();
            }
            bool busy = r.Phase == "playing" || r.Phase == "probing" || r.Phase == "uploading" || r.Phase == "analyzing"; See(progress, busy);
            progress.Title = r.Phase == "probing" ? "Checking the level" : r.Phase == "uploading" ? "Receiving the recording" : r.Phase == "analyzing" ? "Working it out" : "Measuring seat " + r.CurrentSeat; progress.Tick(); mic.Tick();
        }
        void DrawProgress(Cv v)
        {
            var r = S.Room; int l = Ui.S(120);
            if (r.Phase == "uploading") { v.Text(Ui.N("{0:0.0} of {1:0.0} MB", r.UploadedBytes / 1048576.0, r.UploadTotalBytes / 1048576.0), 0, l); v.Bar(l, v.W - l, r.UploadTotalBytes > 0 ? (double)r.UploadedBytes / r.UploadTotalBytes : 0, Col.Green); }
            else { v.Text((r.ActiveChannel.Length > 0 ? r.ActiveChannel + "  " : "") + r.ProgressPct + "%", 0, l, Col.White, Ui.Left, true); v.Bar(l, v.W - l, r.ProgressPct / 100.0, Col.Cyan); }
            v.Next(); v.Text("Quiet, please. Don't move the phone.", 0, v.W, Col.Gray);
        }
        void DrawMic(Cv v)
        {
            var m = S.Room.Mic ?? new ProbeMicStatus(); var p = S.Room.ProbeResult;
            if (!m.MicOk) v.Text(S.WebOn ? "waiting: open Room check on the phone" : "the phone page is off", 0, v.W, Col.DarkGray);
            else if (!m.ProcessingOff) v.Text("refused, the phone processes the sound: " + m.BadFlags, 0, v.W, Col.Red, Ui.Left, true);
            else { double a = Math.Pow(10, Math.Max(-120, m.RmsDb) / 20); v.Text("raw, " + m.SampleRate + " Hz", 0, Ui.S(100), Col.Green); v.Meter(Ui.S(104), v.W - Ui.S(158), a, a); v.Text(Ui.Db(a), v.W - Ui.S(50), Ui.S(50), m.Clipping ? Col.Red : Col.White, Ui.Right); }
            v.Next();
            if (p != null) v.Text(Ui.N("{0:0} dBFS, {1:0} dB over noise: {2}", p.LevelDb, p.SnrDb, p.Ok ? "good" : "too quiet"), 0, v.W, p.Ok ? Col.Green : Col.Yellow);
        }
        protected override int Lay(int w)
        {
            int p = Ui.S(12), iw = w - 2 * p; bool two = w >= Ui.S(860); int lw = two ? (iw - p) * 55 / 100 : iw, y = Ui.S(4); bool many = use.Count > 6;      // then the button for none goes beside the headline
            int h = head.HeightFor(iw); At(head, p, y, many ? iw - Ui.S(150) : iw, h); if (many) At(off, p + iw - Ui.S(140), y, Ui.S(140), Ui.S(Btn.High)); y += h + Ui.S(many ? 4 : 8); int top = y;
            int nw = Ui.S(140), bw = Ui.S(72), bh = Ui.S(Btn.High);
            for (int i = 0; i < use.Count; i++)
            {
                int tw = lw - nw - bw - Ui.S(24), th = info[i].HeightFor(tw), dy = Math.Max(0, (bh - th) / 2 + Ui.S(2)); At(use[i], p, y, nw, bh); At(info[i], p + nw + Ui.S(12), y + dy, tw, Math.Max(bh, th) - dy); At(ren[i], p + lw - bw, y, bw, bh); y += Math.Max(bh, th) + Ui.S(many ? 2 : 4);
            }
            if (use.Count > 0 && !many) { At(off, p, y, nw, bh); y += bh + Ui.S(10); } See(off, use.Count > 0 || S.Room.ActiveSeat != 0);
            if (use.Count == 0 && S.Room.ActiveSeat != 0) { At(off, p, y, nw, bh); y += bh + Ui.S(10); }
            var row = new List<Control> { phone, firewall }; if (S.Room.Active) row.Insert(0, stop); y = Flow(row, p, y, lw, Ui.S(8)) + Ui.S(12);
            bool run = S.Room.Active || S.Room.Phase == "uploading" || S.Room.Phase == "analyzing"; int half = run ? (lw - Ui.S(Gap)) / 2 : lw;
            if (run) At(progress, p, y, half, Card.For(2)); At(mic, p + lw - half, y, half, Card.For(2)); y += Card.For(2) + Ui.S(Gap); h = side.HeightFor(lw); At(side, p, y, lw, h + 4); y += h + p;
            if (S.Room.InUse == null || !S.Room.InUse.Fix.Ok) return y;
            int mx = two ? p + lw + p : p, mw = two ? iw - lw - p : iw, my = two ? top : y; At(map, mx, my, mw, Ui.S(RoomMap.Need)); h = result.HeightFor(mw); At(result, mx, map.Bottom + Ui.S(10), mw, h + 4);
            return Math.Max(y, result.Bottom + p);
        }
        public override bool Key(Keys k)
        {
            if (k == Keys.Escape && S.Room.Active) { if (H.E != null) H.E.RoomStop(); return true; }
            if (S.Room.Active) return true;
            if (k == Keys.C) { H.Do("seat_next"); return true; }
            if (k == Keys.F) { H.Do("firewall"); return true; }
            if (k == Keys.N && S.Room.InUse != null) { Rename(S.Room.InUse.Id); return true; }
            if (k >= Keys.D0 && k <= Keys.D9) { H.Do("seat " + (k - Keys.D0)); return true; }
            return false;
        }
    }

    // ======================================================================== dialogue view
    /// <summary>The last 12 seconds of sound: grey is left alone, amber is what the AI takes as dialogue. Brighter is louder.</summary>
    public class Spectrogram : Control
    {
        DialogueSnapshot s = new DialogueSnapshot();
        public Spectrogram() { AccessibleName = "Spectrogram of the last 12 seconds"; SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); }
        public void Put(DialogueSnapshot x) { s = x; Invalidate(); }
        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; g.Clear(Ui.T.Bg); int l = Ui.S(52), b = Ui.S(22); var r = new Rectangle(l, 0, Width - l, Height - b); if (r.Width < 10 || r.Height < 10) return;
            using (var br = new SolidBrush(Color.FromArgb(0x10, 0x10, 0x14))) g.FillRectangle(br, r);
            if (s.Cols > 1 && s.Db.GetLength(0) >= s.Cols)
            {
                int rows = DialogueTap.Rows; var px = new int[s.Cols * rows];
                for (int y = 0; y < rows; y++) for (int x = 0; x < s.Cols; x++) px[y * s.Cols + x] = DialogueView.Rgb(s.Db[x, rows - 1 - y], s.Mask[x, rows - 1 - y], s.Top) | unchecked((int)0xFF000000);
                using (var bmp = new Bitmap(s.Cols, rows, PixelFormat.Format32bppArgb))
                {
                    var d = bmp.LockBits(new Rectangle(0, 0, s.Cols, rows), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb); Marshal.Copy(px, 0, d.Scan0, px.Length); bmp.UnlockBits(d);
                    g.InterpolationMode = InterpolationMode.HighQualityBilinear; g.PixelOffsetMode = PixelOffsetMode.Half;
                    using (var a = new ImageAttributes()) { a.SetWrapMode(WrapMode.TileFlipXY); g.DrawImage(bmp, r, 0, 0, s.Cols, rows, GraphicsUnit.Pixel, a); }
                }
            }
            double span = Math.Log(DialogueTap.HiHz / DialogueTap.LoHz);
            foreach (var m in new[] { Tuple.Create(100.0, "100 Hz"), Tuple.Create(300.0, "300"), Tuple.Create(1000.0, "1 k"), Tuple.Create(3000.0, "3 k"), Tuple.Create(7000.0, "7 k") })
            { int y = r.Bottom - (int)(Math.Log(m.Item1 / DialogueTap.LoHz) / span * r.Height); Ui.Text(g, m.Item2, Ui.Small, new Rectangle(0, y - Ui.S(9), l - Ui.S(6), Ui.S(18)), Ui.T.Dim, Ui.Right); }
            double sec = DialogueView.Columns * DialogueTap.PerCol / 100.0;
            Ui.Text(g, Ui.N("{0:0} s ago", sec), Ui.Small, new Rectangle(l, r.Bottom, Ui.S(80), b), Ui.T.Dim); Ui.Text(g, "now", Ui.Small, new Rectangle(r.Right - Ui.S(60), r.Bottom, Ui.S(60), b), Ui.T.Dim, Ui.Right);
        }
    }

    public class DialoguePage : Page
    {
        readonly TextBlock head = new TextBlock(false); readonly Spectrogram pic = new Spectrogram(); readonly Card nums; readonly Btn ai; readonly Timer timer = new Timer { Interval = 100 };
        DialogueTap tap; DialogueSnapshot last = new DialogueSnapshot();
        public DialoguePage(Hands h) : base(h)
        {
            ai = new Btn("AI on", delegate { H.Do("ai_toggle"); }, "Turns the AI on or off  (A)"); nums = new Card("Right now", DrawNums) { Note = "amber: dialogue    grey: other sound    brighter: louder" };
            Body.Controls.AddRange(new Control[] { head, ai, pic, nums }); timer.Tick += delegate { if (tap != null) Picture(tap.Snapshot(DialogueView.Columns)); };
        }
        public void Picture(DialogueSnapshot s) { last = s; pic.Put(s); }
        public override void Front(bool on)
        {
            if (on && tap == null && H.E != null) { tap = new DialogueTap(); tap.Start(); timer.Start(); }
            else if (!on && tap != null) { timer.Stop(); tap.Dispose(); tap = null; }
        }
        protected override void Dispose(bool d) { if (d) { Front(false); timer.Dispose(); } base.Dispose(d); }
        protected override void Show(State s)
        {
            head.Begin(); head.Add("What the AI hears as speech", Col.White, Ui.Title); if (s.Blind) head.Add(s.D.Head, Col.Cyan); else { var t = DialogueView.Status(s.C, last); head.Add(t.T, t.C); } head.End();
            ai.Put("AI on", s.C.Mode == "ai", !s.Blind && s.C.AiInstalled && !s.C.Suspended && s.Busy.Length == 0); nums.Tick();
        }
        void DrawNums(Cv v)
        {
            var shm = S.C.Shm; bool live = shm != null && shm.PluginFresh && shm.Mode == 1, on = live && S.C.Mode == "ai" && shm.SideFresh && shm.SideState == 1; int half = v.W / 2;
            Action<int, string, bool, double, Col> bar = delegate(int x, string n, bool ok, double q, Col c) { v.Text(n, x, Ui.S(92), Col.Gray); if (ok) { v.Bar(x + Ui.S(96), half - Ui.S(160), q, c); v.Text(Ui.N("{0:0}%", 100 * q), x + half - Ui.S(60), Ui.S(44), Col.White, Ui.Right); } else v.Text("-", x + Ui.S(96), Ui.S(20), Col.DarkGray); };
            bar(0, "Dialogue", on, live ? shm.Dialogue : 0, Col.Yellow); bar(half, "Centre share", live, live ? shm.CentreShare : 0, Col.Cyan); v.Next();
            bar(0, "AI in use", live, live ? shm.NnWeight : 0, Col.Green); v.Text("Scene", half, Ui.S(92), Col.Gray); v.Text(on && shm.SceneId >= 1 && shm.SceneId <= 4 ? Dashboard.SceneNames[shm.SceneId - 1] : "-", half + Ui.S(96), Ui.S(80), Col.Magenta);
            if (last.Dropped > 0) v.Text(last.Dropped + " missed", half + Ui.S(180), half - Ui.S(180), Col.Yellow, Ui.Right, true);
        }
        protected override int Lay(int w)
        {
            int p = Ui.S(12), iw = w - 2 * p, tw = iw - ai.Width - p, h = head.HeightFor(tw), y = Ui.S(4); At(head, p, y, tw, h); At(ai, p + iw - ai.Width, y, ai.Width, ai.Height); y += Math.Max(h, ai.Height) + Ui.S(8);
            int ph = Math.Max(Ui.S(200), Height - y - Card.For(2) - Ui.S(Gap) - p); At(pic, p, y, iw, ph); y += ph + Ui.S(Gap); At(nums, p, y, iw, Card.For(2)); return y + Card.For(2) + p;
        }
        public override bool Key(Keys k) { if (k != Keys.A) return false; H.Do("ai_toggle"); return true; }
    }

    // ======================================================================== blind A/B test
    public class AbPage : Page
    {
        readonly TextBlock head = new TextBlock(false), body = new TextBlock(false); readonly Btn start, stop, a, b, pa, pb, none; readonly Card prog, reveal;
        public AbPage(Hands h) : base(h)
        {
            start = new Btn("Start the test", delegate { if (H.E != null) H.E.AbStart(); }, "Enter"); stop = new Btn("Stop the test", delegate { if (H.E != null) H.E.AbStop(); }, "Esc");
            a = new Btn("A", delegate { Listen("A"); }, "Play A  (A or Left)") { Tile = true, Lines = new[] { "" } }; b = new Btn("B", delegate { Listen("B"); }, "Play B  (B or Right)") { Tile = true, Lines = new[] { "" } };
            pa = new Btn("A is better", delegate { Vote("A"); }, "1"); none = new Btn("No difference", delegate { Vote("none"); }, "0"); pb = new Btn("B is better", delegate { Vote("B"); }, "2");
            prog = new Card("Matching loudness", delegate(Cv v) { v.Bar(0, v.W, S.Ab.MatchPct / 100, Col.Cyan); }); reveal = new Card("What A and B were", DrawReveal);
            Body.Controls.AddRange(new Control[] { head, start, stop, a, b, pa, none, pb, prog, body, reveal });
        }
        void Listen(string s) { if (H.E != null) H.E.AbListen(s); }
        void Vote(string p) { if (H.E != null) H.E.AbVote(p, S.Ab.Index); }
        bool Trial { get { return S.Ab.Active && S.Ab.Phase == "trial"; } }
        static string Ear(bool on, bool heard) { return on ? "playing" : heard ? "heard" : "not heard yet"; }
        protected override void Show(State st)
        {
            var s = st.Ab; bool t = Trial, end = !s.Active && s.Phase != "idle" && s.Reveal.Count > 0; head.Begin(); body.Begin();
            if (t)
            {
                head.Add("Comparison " + (s.Index + 1) + " of " + s.Total, Col.White, Ui.Title); if (s.Note.Length > 0) head.Warn(s.Note);
                head.Add(s.HeardA && s.HeardB ? "Which sounds better to you? Switch as often as you like before you decide." : "Listen to both, then vote.");
            }
            else if (s.Active) { head.Add(s.Phase == "matching" ? "Making them equally loud" : "Preparing", Col.White, Ui.Title); head.Add(s.Phase == "matching" ? "Keep it playing; this takes about 20 seconds." : "The sound will switch a few times."); }
            else
            {
                head.Add(end ? (s.Phase == "done" ? "Finished: " : "Stopped early: ") + s.Summary : "Which do you really prefer?", Col.White, Ui.Title);
                if (!end) head.Add("The original stereo, the upmix, or the upmix with AI: you play something, Roomfill makes them equally loud and hides two of them behind A and B. 9 short comparisons, about 5 minutes (8 without the AI). You can vote here or on the phone.");
                if (s.Error.Length > 0) head.Warn(s.Error);
                if (s.PreflightOk) head.Add("Ready: " + s.App + " is playing on the TV.", Col.Green, null, "\u25CF"); else foreach (string i in s.PreflightIssues) head.Warn(i);
                if (end)
                {
                    Table("This test", s.Results); Table("All tests so far", s.AllTime); body.Add("Votes are kept in " + s.CsvPath, Col.DarkGray, Ui.Small, "", 8);
                }
            }
            head.End(); body.End();
            See(start, !s.Active); start.Put(s.Phase == "idle" ? "Start the test" : "Start again", false, true); start.Fit(); See(stop, s.Active); foreach (var x in new[] { a, b, pa, pb, none }) See(x, t);
            See(prog, s.Active && !t); prog.Tick(); See(reveal, end); reveal.Tick(); See(body, end);
            string la = Ear(s.Side == "A", s.HeardA), lb = Ear(s.Side == "B", s.HeardB); if (a.Lines[0] != la) { a.Lines = new[] { la }; a.Invalidate(); } if (b.Lines[0] != lb) { b.Lines = new[] { lb }; b.Invalidate(); }
            bool can = s.HeardA && s.HeardB; a.Put("A", s.Side == "A", true); b.Put("B", s.Side == "B", true); pa.Put("A is better", false, can); pb.Put("B is better", false, can); none.Put("No difference", false, can);
        }
        void Table(string h, List<AbPairResult> l) { if (l.Count == 0) return; body.Add(h, Col.White, Ui.Bold, "", 8); foreach (var r in l) { body.Add(AbMath.Describe(r) + ": " + AbMath.Verdict(r), r.P < 0.05 ? Col.Green : Col.Gray); } }
        void DrawReveal(Cv v)
        {
            int i = 0, q = (v.W - Ui.S(30)) / 3;
            foreach (var x in S.Ab.Reveal)
            {
                v.Text((++i).ToString(), 0, Ui.S(26), Col.DarkGray); v.Text("A " + AbMath.Name(x.A), Ui.S(30), q, x.Pick == "A" ? Col.Green : Col.Gray); v.Text("B " + AbMath.Name(x.B), Ui.S(30) + q, q, x.Pick == "B" ? Col.Green : Col.Gray);
                v.Text(!x.Valid ? "not counted" : x.Pick == "none" ? "no difference" : "you chose " + x.Pick, Ui.S(30) + 2 * q, q, Col.Gray); v.Next();
            }
        }
        protected override int Lay(int w)
        {
            int p = Ui.S(12), iw = w - 2 * p, y = Ui.S(4), h = head.HeightFor(iw); At(head, p, y, iw, h); y += h + Ui.S(8);
            if (Trial)
            {
                int tw = Math.Min(Ui.S(300), (iw - p) / 2); At(a, p, y, tw, Ui.S(130)); At(b, p + tw + p, y, tw, Ui.S(130)); y += Ui.S(130) + p;
                y = Flow(new Control[] { pa, none, pb }, p, y, iw, Ui.S(8)) + Ui.S(24); At(stop, p, y, stop.Width, stop.Height); return y + stop.Height + p;
            }
            if (S.Ab.Active) { At(prog, p, y, Math.Min(iw, Ui.S(500)), Card.For(1)); y += Card.For(1) + p; At(stop, p, y, stop.Width, stop.Height); return y + stop.Height + p; }
            At(start, p, y, start.Width, start.Height); y += start.Height + Ui.S(12);
            if (S.Ab.Phase == "idle" || S.Ab.Reveal.Count == 0) return y;
            int rh = Card.For(S.Ab.Reveal.Count), bw = (iw - p) / 2; h = body.HeightFor(bw); At(body, p, y, bw, h); At(reveal, p + bw + p, y, bw, rh); return y + Math.Max(h, rh) + p;
        }
        public override bool Key(Keys k)
        {
            if (k == Keys.Escape && S.Ab.Active) { if (H.E != null) H.E.AbStop(); return true; }
            if (!S.Ab.Active) { if (k != Keys.Enter) return false; if (H.E != null) H.E.AbStart(); return true; }
            if (Trial) switch (k)
            {
                case Keys.A: case Keys.Left: Listen("A"); break; case Keys.B: case Keys.Right: Listen("B"); break;
                case Keys.D1: case Keys.NumPad1: Vote("A"); break; case Keys.D2: case Keys.NumPad2: Vote("B"); break; case Keys.D0: case Keys.NumPad0: Vote("none"); break;
            }
            return true;      // no other key may do anything while the test runs
        }
    }

    // ======================================================================== phone
    public class PhonePage : Page
    {
        class Code : Control
        {
            QrCode q; string url = "";
            public Code() { SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); AccessibleName = "Code for the phone"; }
            public void Put(string u) { if (u == url) return; url = u; q = u.Length > 0 ? QrCode.Encode(u) : null; Invalidate(); }
            protected override void OnPaint(PaintEventArgs e)
            {
                e.Graphics.Clear(Color.White); if (q == null) return; int n = q.Size + 8, m = Math.Min(Width, Height) / n, o = (Width - m * n) / 2;      // whole pixels, or a phone may not read it
                for (int r = 0; r < q.Size; r++) for (int c = 0; c < q.Size; c++) if (q.Get(r, c)) e.Graphics.FillRectangle(Brushes.Black, o + (c + 4) * m, o + (r + 4) * m, m, m);
            }
        }
        readonly TextBlock head = new TextBlock(false), side = new TextBlock(false); readonly Code code = new Code(); readonly Btn onoff, fix, forget, copy;
        public PhonePage(Hands h) : base(h)
        {
            onoff = new Btn("Start the phone page", delegate { H.Do(S.WebOn ? "web_off" : "web_on"); }, "W"); fix = new Btn("Fix the firewall", delegate { H.Do("firewall"); }, "Checks whether the phone can reach this PC, and repairs it  (F)");
            copy = new Btn("Copy the link", delegate { if (S.WebOn) H.Copy(S.C.Web.Url); }); forget = new Btn("Forget phones", delegate { H.Do("forget"); }, "Paired phones have to scan the code again  (X)");
            Body.Controls.AddRange(new Control[] { head, onoff, fix, copy, forget, code, side });
        }
        protected override void Show(State s)
        {
            var w = s.C.Web; bool on = s.WebOn; head.Begin(); head.Add("Roomfill on the phone", Col.White, Ui.Title);
            head.Add(on ? "Scan the code, then tap \"Open in the Roomfill app\" once. A paired phone connects by itself from then on." : "Status, sound modes, speaker test, blind test and room check, from the sofa. The page is off."); head.End();
            onoff.Put(on ? "Stop the phone page" : "Start the phone page", false, true); onoff.Fit(); See(copy, on); See(code, on); See(side, on); See(forget, on && w.Paired); code.Put(on ? w.Url : "");
            side.Begin();
            if (on)
            {
                var n = w.Net;
                if (w.LocalhostOnly) side.Warn("Only this PC can reach the page. Fix the firewall to let the phone in.");
                else if (n == null) side.Add("Checking the firewall ...");
                else if (!n.Checked) side.Warn(n.Summary);
                else if (n.OkForLan) side.Add("Phones on this network can get in (" + n.NetworkProfile + (n.FirewallRemote == "LocalSubnet" ? "; nobody from outside" : "") + ").", Col.Green, null, "\u25CF");
                else foreach (string i in n.Issues) side.Warn(i);
                side.Add(w.ConnectedPhones > 0 ? w.ConnectedPhones + (w.ConnectedPhones == 1 ? " phone" : " phones") + " connected, last seen " + w.LastSeenSec + " s ago" : "No phone is connected.", w.ConnectedPhones > 0 ? Col.Green : Col.Gray);
                side.Add(w.Paired ? "Paired: the phone app has its own key and reconnects while Roomfill runs here, also with this window closed." : "Not paired yet.");
                side.Add("The link works until Roomfill exits.", Col.DarkGray); side.Add(w.Url, Col.DarkGray, Ui.Small);
            }
            side.End();
        }
        protected override int Lay(int w)
        {
            int p = Ui.S(12), iw = w - 2 * p, y = Ui.S(4), h = head.HeightFor(iw); At(head, p, y, iw, h); y += h + Ui.S(8);
            var row = new List<Control> { onoff, fix }; if (S.WebOn) { row.Add(copy); if (S.C.Web.Paired) row.Add(forget); } y = Flow(row, p, y, iw, Ui.S(8)) + p; if (!S.WebOn) return y;
            int c = Ui.S(290); At(code, p, y, c, c); int x = w >= Ui.S(620) ? p + c + Ui.S(24) : p, sy = x > p ? y : y + c + p, sw = w - x - p; h = side.HeightFor(sw); At(side, x, sy, sw, h + 4); return Math.Max(y + c, sy + h) + p;
        }
        public override bool Key(Keys k)
        {
            switch (k) { case Keys.F: H.Do("firewall"); return true; case Keys.W: H.Do(S.WebOn ? "web_off" : "web_on"); return true; case Keys.X: if (S.WebOn && S.C.Web.Paired) H.Do("forget"); return true; default: return false; }
        }
    }
}
'@
$DashSrc["Overlay.cs"] = @'
// Roomfill's channel overlay: a small window above everything else with one meter per speaker and how the sound is shared
// out between front, centre and surrounds. Off until asked for. Never takes the focus, so a player keeps its keys.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace RoomfillDash
{
    /// <summary>What each speaker gets, by name, whether the plugin or Windows says so (they order 7.1 differently).</summary>
    public sealed class ChannelDist
    {
        /// <summary>As they stand around you, left to right; the sub apart.</summary>
        public static readonly string[] Room51 = { "SL", "FL", "C", "FR", "SR", "LFE" }, Room71 = { "BL", "SL", "FL", "C", "FR", "SR", "BR", "LFE" };
        static readonly string[] Plugin51 = { "FL", "FR", "C", "LFE", "SL", "SR" }, Plugin71 = { "FL", "FR", "C", "LFE", "BL", "BR", "SL", "SR" }, Windows = { "FL", "FR", "C", "LFE", "SL", "SR", "BL", "BR" };
        public const double Floor = -60;      // dBFS, as on the status page

        public bool HasData, FromPlugin, Hidden; public int Channels = 6; public string Title = "Waiting for sound"; public Col Ink = Col.DarkGray;
        public readonly Dictionary<string, float> Rms = new Dictionary<string, float>(), Peak = new Dictionary<string, float>();
        /// <summary>Percent of the energy, together 100, or all 0 in silence. Without the sub, like the plugin's own shares.</summary>
        public int Front, Centre, Surround;
        public string[] Room { get { return Channels == 8 ? Room71 : Room51; } }
        public bool Silent { get { return Front + Centre + Surround == 0; } }

        public ChannelDist() { foreach (string n in Room71) Rms[n] = Peak[n] = 0f; }

        public static ChannelDist From(State s)
        {
            var d = new ChannelDist(); if (s == null) return d;
            if (s.Blind) { d.Hidden = true; d.Title = "Blind test"; d.Ink = Col.Cyan; return d; }
            var c = s.C; var au = c.Au;
            if (c.Shm != null && c.Shm.PluginFresh)
            {
                var m = c.Shm; d.FromPlugin = true; d.Take(m); string lay = d.Channels == 8 ? "7.1" : "5.1";
                switch (m.Mode)
                {
                    case 1: d.Title = lay + " upmix" + (c.Mode == "ai" && m.SideFresh && m.SideState == 1 ? " with AI" : ""); d.Ink = Col.Green; break;
                    case 2: d.Title = "Real " + lay; d.Ink = Col.Cyan; break;
                    case 3: d.Title = "Nothing playing"; break;
                    default: d.Title = "Original stereo"; d.Ink = Col.Gray; break;
                }
            }
            else if (au != null && au.TargetPeaks != null && au.TargetPeaks.Length > 0)
            {
                d.Channels = au.TargetPeaks.Length >= 8 ? 8 : 6; d.Fill(Windows, au.TargetPeaks, au.TargetPeaks);
                d.Title = d.Silent ? "Nothing playing" : c.Mode == "off" ? "Original stereo" : "Peaks from Windows"; d.Ink = d.Silent ? Col.DarkGray : Col.Gray;
            }
            else if (c.Mode == "off") d.Title = "Original stereo";
            return d;
        }

        /// <summary>The plugin's levels as they are now.</summary>
        public void Take(ShmView m) { Channels = m.Channels == 8 ? 8 : 6; Fill(Channels == 8 ? Plugin71 : Plugin51, m.OutRms, m.OutPeak); }

        void Fill(string[] names, float[] rms, float[] peak)
        {
            for (int i = 0; i < Math.Min(names.Length, rms.Length); i++) { Rms[names[i]] = Clean(rms[i]); Peak[names[i]] = Clean(peak[i]); }
            HasData = true; double f = Pow("FL") + Pow("FR"), c = Pow("C"), r = Pow("SL") + Pow("SR") + (Channels == 8 ? Pow("BL") + Pow("BR") : 0), all = f + c + r;
            Front = Centre = Surround = 0; if (all < 1e-6) return;      // -60 dBFS: silence
            Centre = (int)Math.Round(100 * c / all); Surround = Math.Min(100 - Centre, (int)Math.Round(100 * r / all)); Front = 100 - Centre - Surround;
        }
        double Pow(string n) { return (double)Rms[n] * Rms[n]; }
        static float Clean(float v) { return float.IsNaN(v) || float.IsInfinity(v) || v < 0f ? 0f : v; }
        /// <summary>0 at the floor, 1 at full scale.</summary>
        public static double High(float a) { return a <= 1e-6f ? 0 : Math.Max(0, Math.Min(1, 1 - 20 * Math.Log10(a) / Floor)); }
        public static Color InkOf(string name, Theme t) { return name == "C" ? t.Text : name == "LFE" ? t.Dim : name[0] == 'F' ? t.Good : t.Accent; }
    }

    public sealed class OverlayForm : Form
    {
        const int W = 264, H = 190, Head = 28, Pad = 12, Bar = 78;      // at 96 dpi
        readonly bool test; readonly ContextMenuStrip menu = new ContextMenuStrip(); readonly System.Windows.Forms.Timer beat = new System.Windows.Forms.Timer { Interval = 66 };
        ChannelDist said = new ChannelDist(), now = new ChannelDist();      // four times a second for what is read, faster for the meters
        int dpi = 96, words, bars; bool dark, dragging, over, overX; Point grab; Theme t; Font bold, small, tiny, icons;
        public Action OpenMain = delegate { }, HideSelf = delegate { };

        /// <param name="testDpi">the self-test's scale; 0 = the screen's</param>
        public OverlayForm(int testDpi = 0, bool testDark = false)
        {
            test = testDpi > 0; SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer, true);
            AutoScaleMode = AutoScaleMode.None; FormBorderStyle = FormBorderStyle.None; StartPosition = FormStartPosition.Manual; ShowInTaskbar = false; TopMost = !test; Text = "Roomfill overlay";
            dark = test ? testDark : Theme.WindowsIsDark(); t = Theme.Make(dark);
            if (test) { dpi = testDpi; Fit(); Location = new Point(-20000, -20000); }
            else { Place(); dpi = Math.Max(96, GetDpiForWindow(Handle)); Fit(); Place(); }
            menu.Items.Add(Menus.Item("Open Roomfill", delegate { OpenMain(); })); menu.Items.Add(Menus.Item("Hide overlay", delegate { HideSelf(); }));
            menu.Opening += delegate { Menus.Dress(menu); SetForegroundWindow(Handle); };      // else a click elsewhere wouldn't close it
            ContextMenuStrip = menu; beat.Tick += delegate { Beat(); };
        }
        [DllImport("user32.dll")] static extern int GetDpiForWindow(IntPtr h);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);

        protected override bool ShowWithoutActivation { get { return true; } }
        /// <summary>No activation by a click, no place in Alt+Tab.</summary>
        protected override CreateParams CreateParams { get { var p = base.CreateParams; p.ExStyle |= 0x08000000 | 0x80; return p; } }

        int S(double n) { return (int)Math.Round(n * dpi / 96.0); }
        void Fit()
        {
            Drop(); float k = dpi / 96f; Func<string, float, Font> f = delegate(string n, float px) { return new Font(n, px * k, FontStyle.Regular, GraphicsUnit.Pixel); };
            bold = f("Segoe UI Semibold", 13); small = f("Segoe UI", 11); tiny = f("Segoe UI Semibold", 11); icons = f("Segoe MDL2 Assets", 10); ClientSize = new Size(S(W), S(H)); Invalidate();
        }
        void Drop() { foreach (var f in new[] { bold, small, tiny, icons }) if (f != null) f.Dispose(); }

        /// <summary>Where it was dragged to, moved in if the screen got smaller; at first the top right corner.</summary>
        void Place()
        {
            string[] p = Prefs.Get("OverlayPos").Split(','); int x, y; Rectangle a; var inv = CultureInfo.InvariantCulture;
            if (p.Length == 2 && int.TryParse(p[0], NumberStyles.Integer, inv, out x) && int.TryParse(p[1], NumberStyles.Integer, inv, out y)) a = Screen.FromRectangle(new Rectangle(x, y, Width, Height)).WorkingArea;
            else { a = Screen.PrimaryScreen.WorkingArea; x = a.Right - Width - S(16); y = a.Top + S(16); }
            Location = Inside(new Rectangle(x, y, Width, Height), a);
        }
        public static Point Inside(Rectangle r, Rectangle a) { return new Point(Math.Max(a.Left, Math.Min(r.X, a.Right - r.Width)), Math.Max(a.Top, Math.Min(r.Y, a.Bottom - r.Height))); }

        // ---------------------------------------------------------------- what it shows
        public void Put(State s)
        {
            said = ChannelDist.From(s); now = ChannelDist.From(s); beat.Enabled = !test && Visible && said.FromPlugin; Changed();
        }
        void Beat()
        {
            if (!Visible || !said.FromPlugin) { beat.Stop(); return; }
            var m = ShmView.Read(); if (m == null || !m.PluginFresh || (m.Channels == 8 ? 8 : 6) != said.Channels) return;      // the next look says what is wrong
            now.Take(m); Changed();
        }
        Rectangle Meters { get { return new Rectangle(S(Pad), S(Head) + S(6), ClientSize.Width - 2 * S(Pad), S(Bar)); } }
        /// <summary>Draws again only what would look different: mostly just the meters, without any text.</summary>
        void Changed()
        {
            int k = 17; Action<int> mark = delegate(int x) { unchecked { k = k * 31 + x; } }; mark(said.Title.GetHashCode()); mark((int)said.Ink); mark(said.Centre * 1000 + said.Surround); mark(said.Front); mark(said.HasData ? 1 : 0);
            foreach (string n in said.Room) mark(Say(said.Rms[n]).GetHashCode());
            int w = k; k = 17; foreach (string n in said.Room) { mark((int)(ChannelDist.High(now.Rms[n]) * S(Bar))); mark((int)(ChannelDist.High(now.Peak[n]) * S(Bar))); }
            if (w != words) Invalidate(); else if (k != bars) Invalidate(Meters);
            words = w; bars = k;
        }
        static string Say(float a) { return ChannelDist.High(a) <= 0 ? "\u2013" : Math.Round(20 * Math.Log10(a)).ToString("0", CultureInfo.InvariantCulture).Replace("-", "\u2212"); }
        protected override void OnVisibleChanged(EventArgs e) { if (!Visible) { beat.Stop(); over = overX = dragging = false; } base.OnVisibleChanged(e); }

        // ---------------------------------------------------------------- mouse and Windows
        Rectangle Cross { get { return new Rectangle(ClientSize.Width - S(Head), 1, S(Head) - 1, S(Head) - 1); } }
        void Hover(bool on, bool x) { if (on == over && x == overX) return; over = on; overX = x; Invalidate(); }
        protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left && !Cross.Contains(e.Location)) { dragging = true; grab = e.Location; } base.OnMouseDown(e); }
        protected override void OnMouseMove(MouseEventArgs e)
        {
            if (dragging) Location = new Point(Location.X + e.X - grab.X, Location.Y + e.Y - grab.Y); else Hover(true, Cross.Contains(e.Location)); base.OnMouseMove(e);
        }
        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (dragging)
            {
                dragging = false; Location = Inside(Bounds, Screen.FromControl(this).WorkingArea);
                Prefs.Set("OverlayPos", Location.X.ToString(CultureInfo.InvariantCulture) + "," + Location.Y.ToString(CultureInfo.InvariantCulture));
            }
            else if (e.Button == MouseButtons.Left && Cross.Contains(e.Location)) HideSelf();
            base.OnMouseUp(e);
        }
        protected override void OnMouseLeave(EventArgs e) { Hover(false, false); base.OnMouseLeave(e); }
        protected override void OnMouseDoubleClick(MouseEventArgs e) { if (e.Button == MouseButtons.Left && !Cross.Contains(e.Location)) { dragging = false; OpenMain(); } base.OnMouseDoubleClick(e); }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == 0x02E0 && !test)      // WM_DPICHANGED
            {
                int d = (int)(m.WParam.ToInt64() & 0xFFFF); if (d >= 96 && d != dpi) { dpi = d; Fit(); if (!dragging) Place(); } return;
            }
            base.WndProc(ref m); if (test) return;
            if (m.Msg == 0x007E && IsHandleCreated) BeginInvoke((Action)delegate { if (!dragging) Place(); });      // WM_DISPLAYCHANGE: a game's 1080p and back
            if (m.Msg == 0x001A && Theme.WindowsIsDark() != dark) { dark = !dark; t = Theme.Make(dark); Invalidate(); }
        }
        protected override void Dispose(bool all) { if (all) { beat.Dispose(); menu.Dispose(); } base.Dispose(all); if (all) Drop(); }

        // ---------------------------------------------------------------- drawing
        static void Box(Graphics g, Color c, int x, int y, int w, int h) { if (w > 0 && h > 0) using (var b = new SolidBrush(c)) g.FillRectangle(b, x, y, w, h); }

        void Header(Graphics g, int w, int p, int iw, int dot)
        {
            g.SmoothingMode = SmoothingMode.AntiAlias; using (var b = new SolidBrush(t.Of(said.Ink))) g.FillEllipse(b, p, (S(Head) - dot) / 2 + S(2), dot, dot); g.SmoothingMode = SmoothingMode.None;
            Ui.Text(g, said.Title, bold, new Rectangle(p + dot + S(7), S(2), iw - dot - S(7) - S(18), S(Head)), t.Text);
            if (over) { if (overX) Box(g, t.Hover, Cross.X, Cross.Y, Cross.Width, Cross.Height); Ui.Text(g, "\uE8BB", icons, Cross, overX ? t.Text : t.Dim, Ui.Center, true); }
            using (var pen = new Pen(t.Line)) g.DrawRectangle(pen, 0, 0, w - 1, ClientSize.Height - 1);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics; int w = ClientSize.Width, p = S(Pad), iw = w - 2 * p, dot = S(8), x, y; bool all = !Meters.Contains(e.ClipRectangle); g.Clear(t.Card);
            if (all) Header(g, w, p, iw, dot);
            if (said.Hidden) { Ui.Text(g, "Levels are hidden until it ends", small, new Rectangle(p, S(Head), iw, ClientSize.Height - 2 * S(Head)), t.Dim, Ui.Center); return; }

            // one column per speaker, as they stand in the room; the sub a little apart
            var room = said.Room; int n = room.Length, gap = S(10), cell = (iw - gap) / n, left = p + (iw - gap - n * cell) / 2, bw = S(n == 8 ? 16 : 20), bh = S(Bar), top = S(Head) + S(6);
            for (int i = 0; i < n; i++)
            {
                string name = room[i]; int cx = left + i * cell + (name == "LFE" ? gap : 0); x = cx + (cell - bw) / 2; Color ink = ChannelDist.InkOf(name, t);
                int f = (int)(ChannelDist.High(now.Rms[name]) * bh), pk = (int)(ChannelDist.High(now.Peak[name]) * bh);
                Box(g, t.Track, x, top, bw, bh); Box(g, ink, x, top + bh - f, bw, f); if (pk > f) Box(g, ink, x, top + bh - pk, bw, S(2));
                if (!all) continue; bool on = ChannelDist.High(said.Rms[name]) > 0;
                Ui.Text(g, name == "LFE" ? "Sub" : name, tiny, new Rectangle(cx, top + bh + S(3), cell, S(15)), on ? t.Text : t.Faint, Ui.Center);
                Ui.Text(g, Say(said.Rms[name]), small, new Rectangle(cx, top + bh + S(17), cell, S(14)), on ? t.Dim : t.Faint, Ui.Center);
            }

            if (!all) return;

            // how it is shared out; the words under the bar are its key
            y = top + bh + S(38); int sh = S(6), c = iw * said.Centre / 100, r = iw * said.Surround / 100, slit = S(2);
            Box(g, t.Track, p, y, iw, sh);
            if (!said.Silent) { Box(g, t.Card, p, y, iw, sh); x = p; foreach (var part in new[] { Tuple.Create(iw - c - r, "FL"), Tuple.Create(c, "C"), Tuple.Create(r, "SL") }) { Box(g, ChannelDist.InkOf(part.Item2, t), x, y, x + part.Item1 >= p + iw ? part.Item1 : Math.Max(1, part.Item1 - slit), part.Item1 > 0 ? sh : 0); x += part.Item1; } }
            y += sh + S(4); string[] words = { "Front", "Centre", "Surround" }; int[] v = { said.Front, said.Centre, said.Surround }; string[] of = { "FL", "C", "SL" };
            if (!said.Silent) for (int i = 0; i < 3; i++) words[i] += Ui.N(" {0}%", v[i]);
            int q = S(7), free = iw - words.Sum(o => Ui.Width(o, small) + q + S(4)); x = p;
            for (int i = 0; i < 3; i++)
            {
                string word = words[i]; int tw = Ui.Width(word, small);
                Box(g, said.Silent ? t.Track : ChannelDist.InkOf(of[i], t), x, y + S(5), q, q); Ui.Text(g, word, small, new Rectangle(x + q + S(4), y, tw + 1, S(16)), said.Silent ? t.Faint : t.Dim); x += q + S(4) + tw + free / 2;
            }
        }
    }
}
'@
$DashSrc["App.cs"] = @'
// Roomfill's window, part 5: the window itself, the icon in the notification area with its menu, and the start-up.
// Closing the window leaves the icon (and the phone page) running; Exit in the menu ends it. One copy runs per sign-in:
// starting it again brings the window up. Settings are a few values under HKCU, nothing is elevated.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

[assembly: AssemblyTitle("Roomfill")]
[assembly: AssemblyProduct("Roomfill")]
[assembly: AssemblyDescription("Surround for HDMI soundbars and receivers")]

namespace RoomfillDash
{
    // ======================================================================== settings, start with Windows, one copy
    public static class Prefs
    {
        const string Key = @"Software\Roomfill", RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run", RunName = "Roomfill";
        public static string Get(string name) { try { using (var k = Registry.CurrentUser.OpenSubKey(Key)) return k == null ? "" : k.GetValue(name) as string ?? ""; } catch { return ""; } }
        public static void Set(string name, string v) { try { using (var k = Registry.CurrentUser.CreateSubKey(Key)) k.SetValue(name, v); } catch { } }
        static string Command { get { return "\"" + Assembly.GetExecutingAssembly().Location + "\" --tray"; } }
        /// <summary>A Run entry, not a task: it needs no administrator and starts in the session where an icon can appear.</summary>
        public static bool AutoStart
        {
            get { try { using (var k = Registry.CurrentUser.OpenSubKey(RunKey)) return k != null && string.Equals(k.GetValue(RunName) as string, Command, StringComparison.OrdinalIgnoreCase); } catch { return false; } }
            set { using (var k = Registry.CurrentUser.CreateSubKey(RunKey)) if (value) k.SetValue(RunName, Command); else k.DeleteValue(RunName, false); }
        }
    }

    public sealed class SingleInstance : IDisposable
    {
        const string MutexName = @"Local\Roomfill.SingleInstance", SignalName = @"Local\Roomfill.Show";
        Mutex one; EventWaitHandle show; readonly EventWaitHandle stop = new ManualResetEvent(false); Thread th;
        public event Action Asked;
        /// <summary>False: another copy runs already (it was asked to show itself).</summary>
        public bool Take()
        {
            bool first; one = new Mutex(true, MutexName, out first);
            if (!first)
            {
                // a copy that is just being replaced by an update goes away within moments
                try { first = one.WaitOne(0); } catch (AbandonedMutexException) { first = true; }
                if (!first) { one.Close(); one = null; EventWaitHandle s; AllowSetForegroundWindow(-1); if (EventWaitHandle.TryOpenExisting(SignalName, out s)) using (s) s.Set(); return false; }
            }
            show = new EventWaitHandle(false, EventResetMode.AutoReset, SignalName);
            th = new Thread(delegate() { while (WaitHandle.WaitAny(new WaitHandle[] { show, stop }) == 0) { var a = Asked; if (a != null) a(); } }) { IsBackground = true, Name = "single instance" }; th.Start();
            return true;
        }
        public void Dispose() { stop.Set(); if (th != null) th.Join(1000); if (show != null) show.Close(); if (one != null) { one.ReleaseMutex(); one.Close(); one = null; } }
        [DllImport("user32.dll")] static extern bool AllowSetForegroundWindow(int pid);
    }

    // ======================================================================== the menu
    public static class Menus
    {
        class DarkColors : ProfessionalColorTable
        {
            public override Color ToolStripDropDownBackground { get { return Ui.T.Card; } }
            public override Color ImageMarginGradientBegin { get { return Ui.T.Card; } }
            public override Color ImageMarginGradientMiddle { get { return Ui.T.Card; } }
            public override Color ImageMarginGradientEnd { get { return Ui.T.Card; } }
            public override Color MenuBorder { get { return Ui.T.Line; } }
            public override Color MenuItemBorder { get { return Ui.T.Hover; } }
            public override Color MenuItemSelected { get { return Ui.T.Hover; } }
            public override Color MenuItemSelectedGradientBegin { get { return Ui.T.Hover; } }
            public override Color MenuItemSelectedGradientEnd { get { return Ui.T.Hover; } }
            public override Color SeparatorDark { get { return Ui.T.Line; } }
            public override Color SeparatorLight { get { return Ui.T.Card; } }
        }
        class DarkRenderer : ToolStripProfessionalRenderer
        {
            public DarkRenderer() : base(new DarkColors()) { RoundedEdges = false; }
            protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e) { e.TextColor = e.Item.Enabled ? Ui.T.Text : Ui.T.Faint; base.OnRenderItemText(e); }
            protected override void OnRenderArrow(ToolStripArrowRenderEventArgs e) { e.ArrowColor = Ui.T.Dim; base.OnRenderArrow(e); }
            protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e) { Ui.Text(e.Graphics, "\u2713", Ui.Bold, e.ImageRectangle, Ui.T.Text, Ui.Center, true); }
        }
        /// <summary>Light menus are Windows' own; there is no dark one to ask for, so that is drawn here.</summary>
        public static void Dress(ToolStripDropDown m) { if (Theme.WindowsIsDark()) m.Renderer = new DarkRenderer(); else m.RenderMode = ToolStripRenderMode.ManagerRenderMode; }

        public static ToolStripMenuItem Item(string text, Action click, bool tick = false, bool on = true, string tip = "")
        {
            var i = new ToolStripMenuItem(text.Replace("&", "&&")) { Checked = tick, Enabled = on, ToolTipText = tip }; if (click != null) i.Click += delegate { click(); }; return i;
        }
        public static void Seats(ToolStripItemCollection to, State s, Action<string> run)
        {
            bool can = !s.Blind && !s.Room.Active; to.Add(Item("No correction", delegate { run("seat 0"); }, s.Room.ActiveSeat == 0, can)); if (s.Room.ActiveSeat < 0) to.Add(Item("Your own room.txt", null, true, false));
            foreach (var x in s.Room.Seats) { int id = x.Id; to.Add(Item(x.Name, delegate { run("seat " + id); }, id == s.Room.ActiveSeat, can && x.Fix.Ok)); }
            if (s.Room.Seats.Count == 0) to.Add(Item("no seat is measured yet", null, false, false));
        }

        /// <summary>The menu of the icon, made anew from the latest state each time it opens.</summary>
        public static void Fill(ToolStripItemCollection m, State s, Action<string> run, Action<string> go, Action exit, bool overlayOn = false, Action toggleOverlay = null)
        {
            char k; string l, head = Ui.Split(s.D.Head, out k, out l); if (head.Length > 70) head = head.Substring(0, 67).TrimEnd() + "...";
            var open = Item("Open Roomfill", delegate { go(""); }); open.Font = new Font(open.Font, FontStyle.Bold); m.Add(open); m.Add(Item(head.Length > 0 ? head : "starting ...", null, false, false)); m.Add(new ToolStripSeparator());
            if (s.Blind) { m.Add(Item("Blind test ...", delegate { go("ab"); })); m.Add(new ToolStripSeparator()); m.Add(Item("Exit", exit)); return; }
            var c = s.C; bool can = !c.Suspended && s.Busy.Length == 0;
            if (c.AiInstalled) m.Add(Item("Surround + AI", delegate { run("ai"); }, c.Mode == "ai", can, "Stereo becomes surround, and the AI keeps dialogue in the centre."));
            m.Add(Item("Surround", delegate { run("dsp"); }, c.Mode == "dsp", can, "Stereo becomes surround, without the AI.")); m.Add(Item("Original stereo", delegate { run("off"); }, c.Mode == "off", can, "Stereo stays on the front speakers. Real 5.1/7.1 still passes through."));
            m.Add(new ToolStripSeparator());
            m.Add(Item("Night mode", delegate { run("night"); }, c.Night > 0, can, "Holds back whatever is much louder than the dialogue."));
            int b = c.Boost < .25 ? 0 : c.Boost < .75 ? 3 : 6; var v = Item("Voices: " + (b == 0 ? "normal" : "+" + b + " dB"), null, false, can);
            foreach (int x in new[] { 0, 3, 6 }) { int n = x; v.DropDownItems.Add(Item(n == 0 ? "Normal" : "+" + n + " dB", delegate { run("boost " + n); }, b == n)); } m.Add(v);
            var seat = Item("Seat: " + (s.Room.InUse != null ? s.Room.InUse.Name : s.Room.ActiveSeat < 0 ? "your own" : "off"), null); Seats(seat.DropDownItems, s, run); m.Add(seat);
            m.Add(Item("Stereo only", delegate { run("layout"); }, c.Layout == "stereo", can, "Sets the TV output to two channels, for example for a headphone game."));
            if (toggleOverlay != null) m.Add(Item("Channel overlay", toggleOverlay, overlayOn, true, "A small meter over everything else: how loud each speaker plays."));
            if (c.Au != null && c.Au.Target != null && c.Au.Target.Active && c.Au.Default != null && c.Au.Default.Id != c.Au.Target.Id) m.Add(Item("Play on the TV", delegate { run("output_tv"); }, false, true, "Makes the TV the Windows output."));
            m.Add(new ToolStripSeparator());
            foreach (var p in new[] { new[] { "speakers", "Speaker test ..." }, new[] { "room", "Seats and room check ..." }, new[] { "dialogue", "Dialogue view ..." }, new[] { "ab", "Blind test ..." }, new[] { "phone", "Phone ..." } }) { string to = p[0]; m.Add(Item(p[1], delegate { go(to); })); }
            m.Add(new ToolStripSeparator());
            if (c.Update.Ready) m.Add(Item("Update to " + c.Update.Version + " now", delegate { run("update"); }));
            m.Add(Item("Repair", delegate { run("repair"); }, false, !c.Suspended, "Puts back whatever is missing. Windows asks for an administrator.")); m.Add(c.Suspended ? Item("Resume", delegate { run("resume"); }) : Item("Suspend", delegate { run("suspend"); }, false, true, "Switches everything off until you resume. Windows asks for an administrator."));
            m.Add(Item("Start with Windows", delegate { try { Prefs.AutoStart = !Prefs.AutoStart; } catch (Exception e) { MessageBox.Show("Could not change it: " + e.Message, "Roomfill"); } }, Prefs.AutoStart)); m.Add(Item("Exit", exit));
        }
    }

    // ======================================================================== the window
    public class MainForm : Form
    {
        class Header : Control
        {
            public State S = new State(); public readonly Btn Act; public Action<char> Press = delegate { }; char key;
            public Header() { SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); Act = new Btn("", delegate { Press(key); }); Act.Visible = false; Controls.Add(Act); }
            string word = "", text = "", seen = "";
            // every headline starts with its state in capitals ("PAUSED   Windows plays to ...")
            static readonly System.Text.RegularExpressions.Regex state = new System.Text.RegularExpressions.Regex(@"^(REAL SURROUND|TV OFF|BLIND TEST|[A-Z]{4,})\s+(.*)$");
            public string Word { get { return word; } }
            public static Col Ink(string sev) { return sev == "ok" ? Col.Green : sev == "info" ? Col.Cyan : sev == "warn" || sev == "pause" ? Col.Yellow : sev == "halt" || sev == "stop" ? Col.Red : Col.Gray; }
            public void Put(State s)
            {
                S = s; string label; text = Ui.Split(s.D.Head, out key, out label); var m = state.Match(text);
                word = m.Success ? Ui.Cap(m.Groups[1].Value.ToLowerInvariant()).Replace("Tv off", "TV off") : text.Length > 0 ? "" : "Starting ..."; if (m.Success) text = Ui.Cap(m.Groups[2].Value);
                bool on = label.Length > 0 && !s.Blind; if (on && Act.Text != label) { Act.Text = label; Act.Fit(); PerformLayout(); } if (Act.Visible != on) Act.Visible = on; string now = word + "|" + text + "|" + s.D.Sev; if (now != seen) { seen = now; Invalidate(); }
            }
            protected override void OnLayout(LayoutEventArgs e) { base.OnLayout(e); Act.Location = new Point(Width - Act.Width - Ui.S(12), (Height - Act.Height) / 2); }
            protected override void OnPaint(PaintEventArgs e)
            {
                var g = e.Graphics; g.Clear(Ui.T.Bg); int p = Ui.S(12), w = Width - 2 * p - (Act.Visible ? Act.Width + p : 0); Col c = Ink(S.D.Sev);
                g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias; using (var b = new SolidBrush(Ui.T.Of(c))) g.FillEllipse(b, p, (Height - Ui.S(11)) / 2, Ui.S(11), Ui.S(11));
                int x = p + Ui.S(18), tw = Ui.Width(word, Ui.Title), rest = p + w - x - tw - p, th = Ui.Height(text, Ui.Body, rest);
                Ui.Text(g, word, Ui.Title, new Rectangle(x, 0, tw + 2, Height), Ui.T.Text); if (th > Height) Ui.Cut.Add(text); Ui.Wrapped(g, text, Ui.Body, new Rectangle(x + tw + p, Math.Max(0, (Height - th) / 2), rest, Math.Min(Height, th + 2)), Ui.T.Dim);
            }
        }
        class Bar : Control
        {
            string left = "", right = ""; public Bar() { SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); }
            public void Put(string l, string r) { l = Ui.Cap(Ui.Clean(l)); if (l == left && r == right) return; left = l; right = r; AccessibleName = l; Invalidate(); }
            protected override void OnPaint(PaintEventArgs e)
            {
                var g = e.Graphics; g.Clear(Ui.T.Rail); int p = Ui.S(16), rw = Math.Min(Width / 2, Ui.Width(right, Ui.Small) + 4);
                Ui.Text(g, left, Ui.Small, new Rectangle(p, 0, Width - 3 * p - rw, Height), Ui.T.Text, Ui.Left, true); Ui.Text(g, right, Ui.Small, new Rectangle(Width - p - rw, 0, rw, Height), Ui.T.Faint, Ui.Right, true);
            }
        }
        class Rail : Panel { public Rail() { BackColor = Ui.T.Rail; } }

        public static readonly string[] Names = { "status", "speakers", "room", "dialogue", "ab", "phone" };
        static readonly string[] titles = { "Status", "Speaker test", "Seats and room", "Dialogue", "Blind test", "Phone" }, glyphs = { "\uE9D9", "\uE7F5", "\uE80F", "\uE8BD", "\uE8AB", "\uE8EA" };
        static readonly Keys[] keys = { Keys.H, Keys.T, Keys.M, Keys.D, Keys.B, Keys.P };
        public readonly Hands Hands = new Hands(); int dpi; bool dark; readonly bool test; State last = new State();
        Header head; public string Headline { get { return head.Word; } }
        Bar bar; Rail rail; Btn[] nav; Page[] pages; Btn repair, suspend, update, tuning, logs, tv, overlay; ToolTip tips; int cur; bool hadBlind;
        public Action ToggleOverlay; public bool OverlayOn;
        public Page Current { get { return pages[cur]; } }
        public string PageName { get { return Names[cur]; } }

        /// <param name="testDpi">the self-test's scale; 0 = the screen's</param>
        public MainForm(Engine e, int testDpi = 0, bool testDark = false)
        {
            test = testDpi > 0; Hands.E = e; Hands.Go = Go; Hands.Ask = Ask; Hands.Copy = delegate(string t) { try { Clipboard.SetText(t); if (e != null) e.Say("link copied"); } catch (ExternalException) { } };
            Text = "Roomfill"; AutoScaleMode = AutoScaleMode.None; StartPosition = FormStartPosition.Manual; KeyPreview = true; Icon = RoomIcon.App();
            dpi = test ? testDpi : 96; dark = test ? testDark : Theme.WindowsIsDark();
            if (test) { ShowInTaskbar = false; FormBorderStyle = FormBorderStyle.None; Location = new Point(-20000, -20000); }
            else { Place(); IntPtr h = Handle; dpi = Math.Max(96, GetDpiForWindow(h)); }
            Build();
        }

        void Build()
        {
            SuspendLayout(); foreach (Control c in Controls.Cast<Control>().ToList()) { Controls.Remove(c); c.Dispose(); } if (tips != null) tips.Dispose();
            fit = Fitting; Ui.Setup(fit, dark); BackColor = Ui.T.Bg; ForeColor = Ui.T.Text; if (!test) Ui.DarkFrame(Handle, dark); MinimumSize = test ? Size.Empty : new Size(760 * dpi / 96, 460 * dpi / 96);
            tips = new ToolTip { ShowAlways = true }; head = new Header { Press = Press }; bar = new Bar(); rail = new Rail();
            pages = new Page[] { new StatusPage(Hands), new SpeakerPage(Hands), new RoomPage(Hands), new DialoguePage(Hands), new AbPage(Hands), new PhonePage(Hands) };
            nav = new Btn[pages.Length]; for (int i = 0; i < nav.Length; i++) { int n = i; nav[i] = new Btn(titles[i], delegate { Go(Names[n]); }, keys[i].ToString()) { Nav = true, Icon = glyphs[i] }; }
            repair = new Btn("Repair", delegate { Hands.Do("repair"); }, "Puts back whatever is missing. Windows asks for an administrator.  (R)"); suspend = new Btn("Suspend", delegate { Hands.Do(last.C.Suspended ? "resume" : "suspend"); }, "Switches everything off until you resume. Windows asks for an administrator.  (S)"); update = new Btn("Update now", delegate { Hands.Do("update"); }, "Installs the new version at once instead of when nothing plays  (U)"); update.Visible = false;
            tuning = new Btn("Tuning", delegate { Hands.Do("tuning"); }, "Opens tuning.txt  (E)"); logs = new Btn("Logs", delegate { Hands.Do("logs"); }, "Opens the log folder  (G)"); tv = new Btn("Play on the TV", delegate { Hands.Do("output_tv"); }, "Makes the TV the Windows output  (O)"); tv.Visible = false;
            overlay = new Btn("Overlay", delegate { if (ToggleOverlay != null) ToggleOverlay(); }, "A small meter over everything else: how loud each speaker plays  (Y)");
            rail.Controls.AddRange(nav); rail.Controls.AddRange(new Control[] { tv, update, overlay, tuning, logs, repair, suspend }); Controls.AddRange(new Control[] { rail, head, bar }); Controls.AddRange(pages);
            foreach (Btn b in All(this).OfType<Btn>()) if (b.Hint.Length > 0) tips.SetToolTip(b, b.Hint);
            for (int i = 0; i < pages.Length; i++) { pages[i].Visible = i == cur; nav[i].Put(titles[i], i == cur, true); } ResumeLayout(false); Place2(); Put(last); if (Visible) pages[cur].Front(true);
        }
        public static IEnumerable<Control> All(Control c) { foreach (Control x in c.Controls) { yield return x; foreach (var y in All(x)) yield return y; } }

        void Place2()
        {
            if (rail == null) return; int rw = Ui.S(160), hh = Ui.S(44), bh = Ui.S(24), w = ClientSize.Width, h = ClientSize.Height;
            rail.Bounds = new Rectangle(0, 0, rw, h - bh); bar.Bounds = new Rectangle(0, h - bh, w, bh); head.Bounds = new Rectangle(rw, 0, w - rw, hh);
            for (int i = 0; i < nav.Length; i++) nav[i].Bounds = new Rectangle(0, Ui.S(6) + i * Ui.S(36), rw, Ui.S(36));
            int m = Ui.S(10), g = Ui.S(6), bt = Ui.S(Btn.High), half = (rw - 2 * m - g) / 2, y = h - bh - m - bt;
            repair.Bounds = new Rectangle(m, y, half, bt); suspend.Bounds = new Rectangle(rw - m - half, y, half, bt); y -= bt + g; tuning.Bounds = new Rectangle(m, y, half, bt); logs.Bounds = new Rectangle(rw - m - half, y, half, bt);
            y -= bt + g; overlay.Bounds = new Rectangle(m, y, rw - 2 * m, bt); y -= bt + g; update.Bounds = new Rectangle(m, y, rw - 2 * m, bt); y -= bt + g; tv.Bounds = new Rectangle(m, y, rw - 2 * m, bt);
            foreach (var p in pages) p.Bounds = new Rectangle(rw, hh, w - rw, h - hh - bh);
        }
        /// <summary>The least room everything needs, at 96 dpi. A smaller window gets a smaller scale instead of scroll bars.</summary>
        const int NeedW = 1120, NeedH = 620; int fit; bool dragging;
        int Fitting { get { return Math.Max(48, Math.Min(dpi, Math.Min(ClientSize.Width * 96 / NeedW, ClientSize.Height * 96 / NeedH))); } }
        public void Refit() { if (pages != null && WindowState != FormWindowState.Minimized && Fitting != fit) Build(); }
        protected override void OnResizeBegin(EventArgs e) { dragging = true; base.OnResizeBegin(e); }
        protected override void OnResizeEnd(EventArgs e) { dragging = false; base.OnResizeEnd(e); Refit(); }
        protected override void OnResize(EventArgs e) { base.OnResize(e); if (WindowState == FormWindowState.Minimized) return; Place2(); if (!dragging) Refit(); }

        public void Put(State s)
        {
            last = s; if (pages == null) return;
            if (s.Blind && !hadBlind) Go("ab"); hadBlind = s.Blind;      // started from the phone, perhaps
            head.Put(s); var c = s.C; pages[cur].Put(s);
            repair.Put("Repair", false, !c.Suspended && !s.Blind); suspend.Put(c.Suspended ? "Resume" : "Suspend", c.Suspended, !s.Blind); update.Visible = c.Update.Ready && !s.Blind;
            overlay.Put("Overlay", OverlayOn, true);
            tv.Visible = !s.Blind && c.Au != null && c.Au.Target != null && c.Au.Target.Active && (c.Au.Default == null || c.Au.Default.Id != c.Au.Target.Id);
            string up = c.Update.Text(c.Installed).T, ver = c.Version.Length > 0 ? "Roomfill " + c.Version : "";
            if (c.Installed.Length > 0 && c.Version.Length > 0 && c.Installed != c.Version) up = "installed is " + c.Installed + ": repair updates it";
            string run = s.Spk.Active && PageName != "speakers" ? "speaker test running" : s.Room.Active && PageName != "room" ? "room check running" : "";
            bar.Put(s.Msg.Length > 0 ? s.Msg : run, ver + (up.Length > 0 ? "   " + up : ""));
        }

        public void Go(string page)
        {
            int i = Array.IndexOf(Names, page); if (i < 0) return;
            if (i != cur) { pages[cur].Front(false); int old = cur; cur = i; pages[i].Visible = true; pages[old].Visible = false; if (Visible) pages[i].Front(true); }
            for (int n = 0; n < nav.Length; n++) nav[n].Put(titles[n], n == cur, true); pages[cur].Put(last);
            if (page == "phone" && Hands.E != null && !Hands.E.WebRunning) Hands.Do("web_on");
        }

        /// <summary>What a letter does anywhere in the window; also the button beside the headline.</summary>
        void Press(char k)
        {
            if (k == 'r') Hands.Do(last.C.Suspended ? "resume" : "repair"); else if (k == 's') Hands.Do("suspend"); else if (k == 'u') Hands.Do("update");
            else { Keys q = (Keys)char.ToUpperInvariant(k); if (!pages[0].Key(q)) Key(q); }
        }
        public bool Key(Keys k)
        {
            if (pages[cur].Key(k)) return true;
            int i = Array.IndexOf(keys, k); if (i >= 0) { Go(Names[i]); return true; }
            if (k == Keys.Escape && cur != 0) { Go("status"); return true; }
            if (k == Keys.Space) { Hands.Do("toggle"); return true; }
            if (k == Keys.Y && ToggleOverlay != null) { ToggleOverlay(); return true; }
            if (k == Keys.R || k == Keys.S || k == Keys.U) { Press(char.ToLowerInvariant((char)k)); return true; }
            return false;
        }
        public void SetOverlayOn(bool on) { OverlayOn = on; if (overlay != null) overlay.Put("Overlay", on, true); }
        protected override bool ProcessCmdKey(ref Message m, Keys k)
        {
            if ((k & Keys.Modifiers) == 0)
            {
                bool button = ActiveControl is Btn || pages[cur].ActiveControlDeep() is Btn;      // Enter, Space and the arrows belong to a button that has the focus
                if (!(button && ShowFocusCues && (k == Keys.Enter || k == Keys.Space || k == Keys.Left || k == Keys.Right)) && Key(k)) return true;
            }
            return base.ProcessCmdKey(ref m, k);
        }

        string Ask(string what, string now)
        {
            using (var f = new Form { Text = "Roomfill", FormBorderStyle = FormBorderStyle.FixedDialog, MaximizeBox = false, MinimizeBox = false, ShowInTaskbar = false, StartPosition = FormStartPosition.CenterParent, AutoScaleMode = AutoScaleMode.None, BackColor = Ui.T.Bg, ForeColor = Ui.T.Text, Font = Ui.Body, ClientSize = new Size(Ui.S(340), Ui.S(130)) })
            {
                var t = new TextBox { Text = now, MaxLength = 16, Bounds = new Rectangle(Ui.S(16), Ui.S(42), Ui.S(308), Ui.S(24)), BackColor = Ui.T.Card, ForeColor = Ui.T.Text, BorderStyle = BorderStyle.FixedSingle, AccessibleName = what };
                var l = new Label { Text = what, Bounds = new Rectangle(Ui.S(14), Ui.S(14), Ui.S(310), Ui.S(22)) };
                var ok = new Btn("Save", null) { DialogResult = DialogResult.OK, Location = new Point(Ui.S(154), Ui.S(84)) }; ok.Size = new Size(Ui.S(82), Ui.S(32)); var no = new Btn("Cancel", null) { DialogResult = DialogResult.Cancel, Bounds = new Rectangle(Ui.S(242), Ui.S(84), Ui.S(82), Ui.S(32)) };
                f.Controls.AddRange(new Control[] { l, t, ok, no }); f.AcceptButton = ok; f.CancelButton = no; f.HandleCreated += delegate { Ui.DarkFrame(f.Handle, dark); }; t.SelectAll();
                return f.ShowDialog(this) == DialogResult.OK ? t.Text.Trim() : null;
            }
        }

        // ---------------------------------------------------------------- where it was, other screens, other colours
        void Place()
        {
            var n = Prefs.Get("Window").Split(','); int[] v = n.Select(delegate(string x) { int i; return int.TryParse(x, NumberStyles.Integer, CultureInfo.InvariantCulture, out i) ? i : 0; }).ToArray();
            var r = v.Length == 5 ? new Rectangle(v[0], v[1], v[2], v[3]) : Rectangle.Empty;
            if (r.Width > 300 && r.Height > 200 && Screen.AllScreens.Any(s => { var x = Rectangle.Intersect(s.WorkingArea, r); return x.Width > 200 && x.Height > 100; })) { Bounds = r; if (v[4] == 1) WindowState = FormWindowState.Maximized; return; }
            var a = Screen.PrimaryScreen.WorkingArea; Location = new Point(a.X + 40, a.Y + 40); float k = Math.Max(96, GetDpiForWindow(Handle)) / 96f;
            int w = Math.Min(a.Width * 95 / 100, (int)(1140 * k)), h = Math.Min(a.Height * 95 / 100, (int)(655 * k)); Bounds = new Rectangle(a.X + (a.Width - w) / 2, a.Y + (a.Height - h) / 2, w, h);
        }
        public void Remember()
        {
            var r = WindowState == FormWindowState.Normal ? Bounds : RestoreBounds; if (r.Width < 300) return;
            Prefs.Set("Window", string.Join(",", new[] { r.X, r.Y, r.Width, r.Height, WindowState == FormWindowState.Maximized ? 1 : 0 }.Select(x => x.ToString(CultureInfo.InvariantCulture)).ToArray()));
        }
        [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
        [DllImport("user32.dll")] static extern int GetDpiForWindow(IntPtr h);
        protected override void WndProc(ref Message m)
        {
            if (m.Msg == 0x02E0 && !test && pages != null)      // WM_DPICHANGED: another screen, or another scale
            {
                int d = (int)(m.WParam.ToInt64() & 0xFFFF); var r = (RECT)Marshal.PtrToStructure(m.LParam, typeof(RECT));
                if (d >= 96 && d != dpi) { dpi = d; MinimumSize = Size.Empty; Bounds = new Rectangle(r.L, r.T, r.R - r.L, r.B - r.T); Build(); } return;
            }
            base.WndProc(ref m);
            if (m.Msg == 0x0024 && test) { Marshal.WriteInt32(m.LParam, 32, 20000); Marshal.WriteInt32(m.LParam, 36, 20000); }      // WM_GETMINMAXINFO: pictures may be larger than the screen
            if (m.Msg == 0x001A && !test && pages != null && Theme.WindowsIsDark() != dark) { dark = !dark; BeginInvoke(new Action(Build)); }      // WM_SETTINGCHANGE
        }
        protected override void OnVisibleChanged(EventArgs e) { base.OnVisibleChanged(e); if (pages != null) pages[cur].Front(Visible); }
    }

    public static class ControlHelp
    {
        public static Control ActiveControlDeep(this Control c) { return MainForm.All(c).FirstOrDefault(x => x.Focused); }
    }

    // ======================================================================== the icon in the notification area
    public sealed class TrayApp : ApplicationContext
    {
        readonly Engine engine; readonly SingleInstance one; readonly NotifyIcon icon = new NotifyIcon(); readonly ContextMenuStrip menu = new ContextMenuStrip(); readonly MainForm form; readonly OverlayForm overlay; readonly SynchronizationContext ui;
        State last = new State(); State next; string shown = ""; bool leaving;
        /// <summary>A newer program is in this one's place: start it when this one has ended.</summary>
        public bool Restart; public bool WindowOpen, WebOn;

        public TrayApp(Engine e, SingleInstance s, bool hidden, bool startOverlay = false)
        {
            engine = e; one = s; ui = SynchronizationContext.Current; form = new MainForm(e); engine.Window = form.Handle;
            overlay = new OverlayForm { OpenMain = delegate { Open(""); }, HideSelf = delegate { SetOverlay(false); } };
            form.ToggleOverlay = delegate { SetOverlay(!overlay.Visible); };
            Menus.Fill(menu.Items, last, engine.Do, Open, Exit, overlay.Visible, delegate { SetOverlay(!overlay.Visible); }); menu.ShowItemToolTips = true;
            menu.Opening += delegate(object o, CancelEventArgs a) { Menus.Dress(menu); foreach (var i in menu.Items.Cast<ToolStripItem>().ToList()) { menu.Items.Remove(i); i.Dispose(); } Menus.Fill(menu.Items, last, engine.Do, Open, Exit, overlay.Visible, delegate { SetOverlay(!overlay.Visible); }); a.Cancel = false; };
            icon.ContextMenuStrip = menu; icon.MouseClick += delegate(object o, MouseEventArgs a) { if (a.Button == MouseButtons.Left) Open(""); }; icon.BalloonTipClicked += delegate { Open(""); };
            Show(last); icon.Visible = true;
            form.FormClosing += Closing; form.VisibleChanged += delegate { Watch(); }; form.Resize += delegate { Watch(); };
            overlay.VisibleChanged += delegate { Watch(); };
            engine.Updated += delegate(State x) { if (Interlocked.Exchange(ref next, x) == null) ui.Post(delegate { var n = Interlocked.Exchange(ref next, null); if (n != null && !leaving) Show(n); }, null); };
            engine.Replaced += delegate { ui.Post(delegate { if (!leaving) { Restart = true; Exit(); } }, null); };
            one.Asked += delegate { ui.Post(delegate { if (!leaving) Open(""); }, null); };
            SystemEvents.SessionEnding += Ending; engine.Start();
            if (startOverlay || Prefs.Get("Overlay") == "1") SetOverlay(true);
            if (!hidden) Open("");
        }
        void Watch() { if (!leaving) engine.Watching = (form.Visible && form.WindowState != FormWindowState.Minimized) || overlay.Visible; }
        void SetOverlay(bool on)
        {
            Prefs.Set("Overlay", on ? "1" : "0");
            form.SetOverlayOn(on);
            if (on) { overlay.Put(last); if (!overlay.Visible) overlay.Show(); }
            else if (overlay.Visible) overlay.Hide();
            Watch();
        }

        void Show(State s)
        {
            last = s; if (form.Visible) form.Put(s); if (overlay.Visible) overlay.Put(s);
            var k = s.D.Stages.Count == 0 && !s.Blind && !s.C.Suspended ? new Look { Lit = "", C = Col.Gray, Middle = Col.Gray } : RoomIcon.For(s); int size = SystemInformation.SmallIconSize.Width; string key = k.Key + "@" + size;
            if (key != shown) { shown = key; var old = icon.Icon; icon.Icon = RoomIcon.Tray(size, k); if (old != null) old.Dispose(); }
            char c; string l, t = "Roomfill: " + Ui.Split(s.D.Head.Length > 0 ? s.D.Head : "starting", out c, out l); if (t.Length > 63) t = t.Substring(0, 60).TrimEnd() + "..."; if (icon.Text != t) icon.Text = t;
        }

        /// <summary>The window, at a page ("" = where it was).</summary>
        void Open(string page)
        {
            if (page.Length > 0) form.Go(page); form.Put(last);
            if (!form.Visible) form.Show(); if (form.WindowState == FormWindowState.Minimized) form.WindowState = FormWindowState.Normal; form.Activate(); SetForegroundWindow(form.Handle);
        }
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);

        void Closing(object o, FormClosingEventArgs a)
        {
            form.Remember(); if (leaving || a.CloseReason == CloseReason.WindowsShutDown || a.CloseReason == CloseReason.ApplicationExitCall) return;      // any other way of closing keeps the icon
            a.Cancel = true; form.Hide();
            if (Prefs.Get("TrayHint") != "1") { Prefs.Set("TrayHint", "1"); icon.ShowBalloonTip(8000, "Roomfill keeps running here", "Click the icon for the window, right-click it for the menu. Exit is in the menu.", ToolTipIcon.None); }
        }
        void Ending(object o, SessionEndingEventArgs a) { ui.Send(delegate { Exit(); }, null); }

        void Exit()
        {
            if (leaving) return; WindowOpen = form.Visible; WebOn = engine.WebRunning; leaving = true; form.Remember(); form.Hide(); overlay.Hide();
            engine.Dispose();      // waits until a running test has put the mode back
            SystemEvents.SessionEnding -= Ending; icon.Visible = false; icon.Dispose(); menu.Dispose(); overlay.Dispose(); form.Dispose(); ExitThread();
        }
    }

    // ======================================================================== start-up
    public static class Program
    {
        [DllImport("kernel32.dll")] static extern bool AttachConsole(int pid);
        [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
        [DllImport("kernel32.dll")] static extern int GetFileType(IntPtr h);

        /// <summary>A window program has no console of its own: write to the caller's, or into its pipe or file.</summary>
        static void Console_()
        {
            int kind = GetFileType(GetStdHandle(-11)); bool pipe = kind == 1 || kind == 3;
            if (!pipe) { AttachConsole(-1); try { Console.OutputEncoding = new UTF8Encoding(false); } catch { } }
            Console.SetOut(new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true });
        }

        [STAThread]
        public static int Main(string[] args)
        {
            string script = Path.Combine(Install.Root, "Roomfill.ps1"), version = "", room = null, shots = null, ico = null; int port = 47621; var on = new HashSet<string>();
            for (int i = 0; i < args.Length; i++)
            {
                string v = i + 1 < args.Length ? args[i + 1] : null; int p;
                if (args[i] == "--script" && v != null) { script = v; i++; } else if (args[i] == "--version" && v != null) { version = v; i++; }
                else if (args[i] == "--analyze-room" && v != null) { room = v; i++; } else if (args[i] == "--shots" && v != null) { shots = v; i++; } else if (args[i] == "--write-icon" && v != null) { ico = v; i++; }
                else if (args[i] == "--port" && v != null) { if (int.TryParse(v, out p)) port = p; i++; } else on.Add(args[i]);
            }
            if (ico != null) { using (var f = File.Create(ico)) RoomIcon.Write(f); return 0; }
            Application.EnableVisualStyles(); Application.SetCompatibleTextRenderingDefault(false);
            if (on.Contains("--once") || on.Contains("--selftest") || on.Contains("--check-net") || room != null || shots != null)
            {
                Console_();
                return on.Contains("--selftest") ? SelfTest.Run(on) : room != null ? AnalyzeSaved(room) : shots != null ? SelfTest.Shots(shots) : on.Contains("--check-net") ? CheckNet(port) : Once(version);
            }
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException); Application.ThreadException += delegate(object o, ThreadExceptionEventArgs e) { Install.Log("window: " + e.Exception); };
            AppDomain.CurrentDomain.UnhandledException += delegate(object o, UnhandledExceptionEventArgs e) { Install.Log("crash: " + e.ExceptionObject); };
            bool restart, open, web;
            using (var one = new SingleInstance())
            {
                if (!one.Take()) return 0;
                SynchronizationContext.SetSynchronizationContext(new WindowsFormsSynchronizationContext());
                using (var app = new TrayApp(new Engine(script, version, on.Contains("--companion"), port), one, on.Contains("--tray"), on.Contains("--overlay"))) { Application.Run(app); restart = app.Restart; open = app.WindowOpen; web = app.WebOn; }
            }
            if (restart) try { using (System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(Assembly.GetExecutingAssembly().Location, "--script \"" + script + "\"" + (web ? " --companion" : "") + (open ? "" : " --tray")) { UseShellExecute = false })) { } } catch (Exception e) { Install.Log("restart: " + e.Message); }
            return 0;
        }

        static int Once(string version)
        {
            var keeper = new KeeperInfo { Exe = Path.Combine(Install.Root, "RoomfillKeeper.exe") }; string device = Install.Conf("device", ""), eq = Install.EqDir();
            var t0 = DateTime.Now; while ((DateTime.Now - t0).TotalSeconds < 5 && (!keeper.HookKnown || keeper.Looks < 2)) { keeper.Poll(); Thread.Sleep(100); }
            Install.Gather(keeper, device, eq, version); Thread.Sleep(1100);      // the audio engine's CPU share needs two looks
            foreach (var l in new Dashboard().Build(Install.Gather(keeper, device, eq, version), 104, 0)) Console.WriteLine(Fb.Text(l));
            return 0;
        }

        static int CheckNet(int port)
        {
            var n = WebNetSetup.Check(port);
            Console.WriteLine("port: " + n.Port); Console.WriteLine("network: " + n.NetworkProfile + (n.PublicNetwork ? " (Public)" : "")); Console.WriteLine("urlacl: " + (n.UrlAclOk ? "OK (" + n.UrlAclUser + ")" : "MISSING"));
            Console.WriteLine("firewall: " + (n.FirewallExists ? (n.FirewallEnabled ? "ENABLED" : "DISABLED") + " portOk=" + n.FirewallPortOk + " profiles=" + n.FirewallProfiles + " remote=" + n.FirewallRemote : "MISSING"));
            Console.WriteLine("okForLan: " + n.OkForLan); Console.WriteLine("summary: " + n.Summary);
            return n.OkForLan ? 0 : 1;
        }

        /// <summary>--analyze-room folder: what the room check makes of full 5.1 recordings it saved (seat-1.wav, ...).</summary>
        static int AnalyzeSaved(string dir)
        {
            foreach (string p in Directory.GetFiles(dir, "seat-*.wav").OrderBy(x => x))
            {
                int sr; var r = RoomProbeAnalyzer.AnalyzeSeat(ProbeSignal.BuildPlan(6, false, true, -18), RoomDsp.ReadWavMono(p, out sr), sr, 1, p);
                Console.WriteLine(Ui.N("{0}: {1}/{2} chirps, drift {3:0.0} ppm, rms {4:0.000} ms  {5}", Path.GetFileName(p), r.RefsMatched, r.RefsTotal, r.ClockDriftPpm, r.ClockRmsMs, r.Error));
                var fx = RoomProbeAnalyzer.Aggregate(6, new List<ProbeSeatRecord> { r });
                File.WriteAllText(Path.ChangeExtension(Path.GetFileName(p), ".room.txt"), fx.ProposedRoomTxt);
                Console.WriteLine("  " + fx.Summary + " " + string.Join(" ", fx.Notes.ToArray()));
                foreach (var c in fx.Channels) Console.WriteLine(Ui.N("  {0,-4} {1,6:0.0} dB {2,5:0.0} ms   direct/echo {3:0.0} dB", c.Name, c.TrimDb, c.DelayMs, c.DirectDb));
                foreach (var m in r.Channels) Console.WriteLine(Ui.N("  {0,-6} {1,7:0.00} ms {2,7:0.0} dB  snr {3,5:0.0}  {4} {5}", m.Name, m.ArrivalMs, m.LevelDb, m.SnrDb, m.Valid ? "ok" : "-", m.Note));
            }
            return 0;
        }
    }
}
'@
$DashSrc["SelfTest.cs"] = @'
// Roomfill's window: its self-test (--selftest) and its pictures (--shots). Made-up machines in, headlines, pages, menu and icon out.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Windows.Forms;

namespace RoomfillDash
{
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
        static ShmView Extras(int mode, int side, float boost, float night) { var s = Shm(mode, side); s.Params[10] = boost; s.Params[11] = night; s.NightDb = -11.5f * night; return s; }
        static Endpoint Ep(string id, string name, bool active = true) { return new Endpoint { Id = id, Name = name, Desc = name, FormFactor = 9, Active = active }; }
        static readonly Endpoint Tv = Ep("tv", "INSIGNIA-TV (NVIDIA High Definition Audio)");
        static Snap Au(Endpoint def, Endpoint tgt, params Session[] s) { var a = new Snap { Default = def, Target = tgt, TargetCount = 2, TargetPeaks = new float[] { .2f, .2f, .3f, 0, .1f, .1f } }; a.Sessions.AddRange(s); return a; }
        static Session S(string p, bool active = true, bool onTarget = true, string dev = "INSIGNIA-TV") { return new Session { Process = p, Pid = p.Length, Active = active, Peak = .3f, Device = dev, OnTarget = onTarget }; }
        static KeeperInfo K(string format = "5.1 (0x60F) 48000 Hz", bool present = true, bool hooked = true) { return new KeeperInfo { Format = format, Accepts = "5.1", Present = present, Hooked = hooked, HookKnown = true }; }

        class Case { public bool Suspended, TvAsleep; public double Night, Boost; public string Shows, N, Mode = "ai", Layout = "auto", Head, StageLabel, StageText, Note; public ShmView Shm; public Snap Au; public KeeperInfo K; }

        static List<Case> Cases()
        {
            var dead = Shm(); dead.SideFresh = false; dead.TeleFresh = false;
            var hot = Shm(); hot.LimiterDb = -6.5f;
            return new List<Case> {
                new Case { N = "TV off", K = K("", false), Au = Au(null, Ep("tv", "INSIGNIA-TV", false)), Head = "^STOPPED", StageLabel = "TV / BAR", StageText = "off" },
                new Case { N = "TV off, keeper dead", K = new KeeperInfo { HookKnown = true, Hooked = true, Down = true, DownFor = 200 }, Au = Au(null, Ep("tv", "INSIGNIA-TV", false)), Head = @"^STOPPED .*unplugged\. *$", Note = "keeper is not running", StageLabel = "TV / BAR", StageText = "off" },
                new Case { N = "keeper just stopped", K = new KeeperInfo { HookKnown = true, Hooked = true, Present = true, Format = "5.1 (0x60F) 48000 Hz", Down = true, DownFor = 20 }, Shm = Shm(3, 3), Au = Au(Tv, Tv), Head = "^READY", Note = "restarts it within a minute", StageLabel = "TV / BAR", StageText = "on" },
                new Case { N = "suspended on purpose", Suspended = true, K = new KeeperInfo { HookKnown = true, Hooked = true, Down = true, DownFor = 9999 }, Mode = "off", Au = Au(Tv, Tv, S("vlc")), Head = @"^SUSPENDED .*\[R\] resume$", StageLabel = "TV / BAR", StageText = "on" },
                new Case { N = "Bluetooth headphones are the default", K = K(), Au = Au(Ep("bt", "Headphones (WH-1000XM4 Stereo)"), Tv, S("chrome", true, false, "Headphones (WH-1000XM4 Stereo)")), Head = @"^PAUSED .*Headphones \(WH-1000XM4.*\[O\]", StageLabel = "TV / BAR", StageText = "not in use", Shows = @"PAUSED  \d" },
                new Case { N = "headphones default, vlc still on the TV", K = K(), Shm = Shm(1, 1), Au = Au(Ep("bt", "Headphones"), Tv, S("vlc"), S("chrome", true, false, "Headphones")), Head = "^UPMIXING +stereo from vlc", Note = "chrome -> Headphones", StageLabel = "TV / BAR", StageText = "not default" },
                new Case { N = "layout set to stereo", Layout = "stereo", K = K("stereo (0x3) 48000 Hz"), Shm = Shm(4), Au = Au(Tv, Tv), Head = "^HALTED .*layout is set to stereo", StageLabel = "WINDOWS MIX", StageText = "stereo" },
                new Case { N = "TV offers stereo only", K = K("stereo (0x3) 48000 Hz"), Au = Au(Tv, Tv), Head = "^HALTED .*stereo only", StageLabel = "WINDOWS MIX", StageText = "stereo" },
                new Case { N = "TV asleep, link still there", TvAsleep = true, K = K("stereo (0x3) 48000 Hz"), Au = Au(Tv, Tv), Head = @"^TV OFF .*wakes\.$", StageLabel = "WINDOWS MIX", StageText = "stereo" },
                new Case { N = "TV asleep, vlc playing", TvAsleep = true, K = K("stereo (0x3) 48000 Hz"), Shm = Shm(4), Au = Au(Tv, Tv, S("vlc")), Head = "^TV OFF .*vlc plays in stereo", StageLabel = "WINDOWS MIX", StageText = "stereo" },
                new Case { N = "TV asleep, output gone", TvAsleep = true, K = K("", false), Au = Au(null, Ep("tv", "INSIGNIA-TV", false)), Head = "^TV OFF", StageLabel = "TV / BAR", StageText = "off" },
                new Case { N = "TV asleep, surround still works", TvAsleep = true, K = K(), Shm = Shm(1, 1), Au = Au(Tv, Tv, S("vlc")), Head = "^UPMIXING", StageLabel = "TV / BAR", StageText = "on" },
                new Case { N = "TV asleep, layout set to stereo", TvAsleep = true, Layout = "stereo", K = K("stereo (0x3) 48000 Hz"), Au = Au(Tv, Tv), Head = "^HALTED .*layout is set to stereo", StageLabel = "WINDOWS MIX", StageText = "stereo" },
                new Case { N = "TV asleep, headphones", TvAsleep = true, K = K("stereo (0x3) 48000 Hz"), Au = Au(Ep("bt", "Headphones"), Tv, S("chrome", true, false, "Headphones")), Head = "^PAUSED", StageLabel = "TV / BAR", StageText = "not in use" },
                new Case { N = "TV asleep and not hooked", TvAsleep = true, K = K("stereo (0x3) 48000 Hz", true, false), Au = Au(Tv, Tv), Head = "^HALTED .*not hooked", StageLabel = "EQUALIZER APO", StageText = "NOT hooked" },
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
                new Case { N = "night mode and voices on", Night = 1, Boost = 1, K = K(), Shm = Extras(1, 1, 1, 1), Au = Au(Tv, Tv, S("vlc")), Head = "^UPMIXING", StageLabel = "ROOMFILL", StageText = "UPMIX", Shows = @"night mode .*holding back 11.5 dB[\s\S]*voices +\+6 dB over the rest *$" },
                new Case { N = "night mode, real 5.1", Night = 1, Boost = .5, K = K(), Shm = Extras(2, 3, .5f, 1), Au = Au(Tv, Tv, S("vlc")), Head = "^REAL SURROUND", StageLabel = "ROOMFILL", StageText = "pass-thru", Note = "night mode / voices are shaping it", Shows = @"voices +\+3 dB over the rest *$" },
                new Case { N = "voices without the AI", Mode = "dsp", Boost = 1, K = K(), Shm = Extras(1, 3, 1, 0), Au = Au(Tv, Tv, S("vlc")), Head = "^UPMIXING", StageLabel = "AI ASSIST", StageText = "off", Shows = @"voices .*waits for the AI" },
                new Case { N = "night mode, old plugin", Night = 1, K = K(), Shm = Shm(1, 1), Au = Au(Tv, Tv, S("vlc")), Head = "^UPMIXING", StageLabel = "ROOMFILL", StageText = "UPMIX", Note = @"isn't using them.*\[R\]" },
                new Case { N = "7.1 output", K = K("7.1 (0x63F) 48000 Hz"), Shm = ((Func<ShmView>)(() => { var s = Shm(1, 1); s.Channels = 8; return s; }))(), Au = Au(Tv, Tv, S("vlc")), Head = "-> 8 ch", StageLabel = "WINDOWS MIX", StageText = "7.1 48 kHz" },
            };
        }

        /// <summary>All of it, or the parts named with --only=.</summary>
        public static int Run(HashSet<string> part)
        {
            var dead = Shm(); dead.SideFresh = false; dead.TeleFresh = false;
            var cases = Cases();
            int fail = 0;
            foreach (var t in cases)
            {
                var c = new Ctx { Shm = t.Shm, Au = t.Au, K = t.K, Mode = t.Mode, Layout = t.Layout, Version = "test", Installed = "test", AiInstalled = true, Suspended = t.Suspended, TvAsleep = t.TvAsleep, Update = new UpdateInfo { State = "ready", Version = "10.20.30" }, Audiodg = "1.0%", Night = t.Night, Boost = t.Boost };
                var d = Dashboard.Diagnose(c);
                bool ok = Regex.IsMatch(d.Head, t.Head);
                var st = d.Stages.FirstOrDefault(s => s.Label == t.StageLabel);
                ok &= st != null && st.Text == t.StageText;
                if (t.Note != null) ok &= Regex.IsMatch(string.Join("\n", d.Notes.Select(n => n.T).ToArray()), t.Note);
                int wide = -1;
                try
                {
                    var fr = new Dashboard().Build(c, 104, 5); wide = fr.Count(l => Fb.Len(l) > 104);
                    if (t.Shows != null) ok &= Regex.IsMatch(string.Join("\n", fr.Select(l => string.Concat(l.Select(g => g.T).ToArray())).ToArray()), t.Shows, RegexOptions.Multiline);
                } catch (Exception e) { Console.WriteLine("      render error: " + e); }
                ok &= wide == 0;
                Console.WriteLine((ok ? "PASS  " : "FAIL  ") + t.N.PadRight(38) + d.Head);
                if (!ok) { fail++; Console.WriteLine("      stage " + t.StageLabel + " = " + (st == null ? "?" : st.Text) + " (want " + t.StageText + "); notes: " + string.Join(" | ", d.Notes.Select(n => n.T).ToArray()) + "; lines over 104: " + wide); }
            }
            // every combination of states must give a headline, a text frame that fits and clean JSON
            int combos = 0, broken = 0; string firstBroken = "";
            var bt = Ep("bt", "Headphones (a very long Bluetooth name that goes on and on Stereo)"); var off = Ep("tv", "INSIGNIA-TV", false);
            var snaps = new Snap[] { null, new Snap(), Au(null, null), Au(null, off), Au(bt, null), Au(bt, off, S("chrome", true, false, "Headphones")), Au(bt, Tv), Au(bt, Tv, S("vlc")), Au(Tv, Tv), Au(Tv, Tv, S("vlc"), S("a process with a really long name.exe"), S("discord", true, false, "Headset")) };
            var oddShm = Shm(1, 1); oddShm.Rate = 96000; oddShm.InferMs = float.NaN; oddShm.LimiterDb = float.NegativeInfinity; oddShm.Dialogue = float.NaN; oddShm.Corr = float.NaN; oddShm.CentreShare = float.PositiveInfinity; oddShm.SceneId = 99; oddShm.Channels = 0; oddShm.Reason = "";
            foreach (string mo in new[] { "off", "dsp", "ai", "matrix", "weird" }) foreach (string la in new[] { "auto", "stereo", "" })
                foreach (var ki in new[] { new KeeperInfo(), K(), K("", false), K("stereo (0x3) 48000 Hz"), K("5.1 (0x60F) 48000 Hz", true, false), K("?") })
                    foreach (var sn in snaps) foreach (var sh in new[] { null, Shm(0, 0), Shm(1, 1), Shm(1, 2), Shm(2, 3), Shm(3, 3), Shm(4, 0), Shm(77, 77), dead, oddShm })
                    {
                        combos++;
                        try
                        {
                            var x = new Ctx { Shm = sh, Au = sn, K = ki, Mode = mo, Layout = la, Version = "test", Installed = "", AiInstalled = combos % 2 == 0, Night = combos % 3 == 0 ? 1 : 0, Boost = combos % 5 == 0 ? .5 : 0, TvAsleep = combos % 11 < 4 };
                            var dg = Dashboard.Diagnose(x); var fr = new Dashboard().Build(x, combos % 7 == 0 ? 80 : 104, 5);
                            string js = Json.BuildState(x, dg, new List<Tuple<string, string, Col>>(), null, null, null, false);
                            int wmax = fr.Max(l => Fb.Len(l)), wlim = combos % 7 == 0 ? 80 : 104;
                            if (dg.Head.Length < 5 || (wmax > wlim && wlim == 104) || Regex.IsMatch(js, @"[:,\[]-?(NaN|Infinity)")) { broken++; if (firstBroken.Length == 0) firstBroken = "width " + wmax + "/" + wlim + ", json " + (Regex.IsMatch(js, @"[:,\[]-?(NaN|Infinity)")) + ", mode " + mo + ": " + dg.Head; }
                        }
                        catch (Exception e) { broken++; if (firstBroken.Length == 0) firstBroken = e.ToString(); }
                    }
            Console.WriteLine((broken == 0 ? "PASS  " : "FAIL  ") + combos + " state combinations draw and export cleanly" + (broken == 0 ? "" : ": " + broken + " don't, first: " + firstBroken)); if (broken > 0) fail++;
            var cc = new Ctx { Shm = Shm(1, 1), Au = Au(Tv, Tv, S("vlc")), K = K(), Mode = "ai", Version = "test", AiInstalled = true };
            var dash = new Dashboard(); var sw = Stopwatch.StartNew();
            for (int i = 0; i < 200; i++) dash.Build(cc, 104, 5);
            Console.WriteLine(string.Format(CultureInfo.InvariantCulture, "frame build: {0:0.00} ms", sw.Elapsed.TotalMilliseconds / 200));
            const string tun = "# Night 1\r\nBoost 0.5\r\ncompanion = on\r\nNight 1\r\n";
            bool tk = Install.TuningValue(tun, "Night") == 1 && Install.TuningValue(tun, "Boost") == .5 && Install.TuningValue("Center 0.9", "Night") == 0 && Install.TuningValue("Night 7", "Night") == 1
                && Engine.NextBoost(0) == "boost 3" && Engine.NextBoost(.5) == "boost 6" && Engine.NextBoost(1) == "boost 0";
            Console.WriteLine((tk ? "PASS  " : "FAIL  ") + "night mode / voices are read from tuning.txt, voices go off, +3, +6"); if (!tk) fail++;
            // --only a,b runs just those parts, so that they can run side by side
            string want = part.FirstOrDefault(x => x.StartsWith("--only=")); var only = want == null ? null : want.Substring(7).Split(',');
            Action<string, Func<int>> run = delegate(string n, Func<int> f) { if (only != null && !only.Contains(n)) return; var t0 = Stopwatch.StartNew(); try { fail += f(); } catch (Exception e) { fail++; Console.WriteLine("FAIL  " + n + " broke off: " + e); } Console.WriteLine(Ui.N("      {0}: {1:0.0} s", n, t0.Elapsed.TotalSeconds)); };
            for (int i = 0; i < Views.Length; i++) { int n = i; run("view" + n, delegate { return Look(cases, Views[n]); }); }
            run("window", delegate { return Window(cases); }); run("qr", QrSelfTest.Run); run("speakers", SpeakerTestSelfTest.Run); run("room", RoomProbeSelfTest.Run); run("web", WebSelfTest.Run); run("dialogue", DialogueSelfTest.Run); run("ab", AbSelfTest.Run);
            var ui = UpdateInfo.Parse("state=ready\r\nversion=1.2.3\r\n"); bool uk = ui.Ready && ui.Version == "1.2.3" && !UpdateInfo.Parse("").Ready && UpdateInfo.Parse(null).State == "" && UpdateInfo.Parse("state=failed\nversion=2").Text("1").T.Contains("1 kept");
            Console.WriteLine((uk ? "PASS  " : "FAIL  ") + "update state is read"); if (!uk) fail++;
            // dialogue view: what it says in each situation, and that it fits
            var dlOff = Shm(1, 3); var dlDead = Shm(1, 1); dlDead.SideFresh = false;
            var dlMask = new DialogueSnapshot { AnyMask = true };
            foreach (var t in new[] {
                new { N = "AI steering", Mode = "ai", Shm = Shm(1, 1), Want = "^AI ACTIVE" }, new { N = "AI off", Mode = "dsp", Shm = dlOff, Want = @"AI is off.*\[A\]" },
                new { N = "AI yielding", Mode = "ai", Shm = Shm(1, 2, "steam app 440"), Want = @"^AI PAUSED.*steam app 440" }, new { N = "AI not running", Mode = "ai", Shm = dlDead, Want = "isn't running" },
                new { N = "real 5.1", Mode = "ai", Shm = Shm(2, 3), Want = "^REAL SURROUND" }, new { N = "nothing playing", Mode = "ai", Shm = Shm(3, 3), Want = "^READY" },
                new { N = "audio engine asleep", Mode = "ai", Shm = (ShmView)null, Want = "^READY" }, new { N = "original stereo", Mode = "off", Shm = Shm(0, 3), Want = "^ORIGINAL" } })
            {
                var dc = new Ctx { Shm = t.Shm, Au = Au(Tv, Tv), K = K(), Mode = t.Mode, Version = "test", AiInstalled = true };
                string said = DialogueView.Status(dc, dlMask).T; bool ok = Regex.IsMatch(said, t.Want);
                Console.WriteLine((ok ? "PASS  " : "FAIL  ") + "dialogue view: " + t.N + "  " + said); if (!ok) fail++;
            }
            Console.WriteLine();
            Console.WriteLine((fail > 0 ? "FAILED: " : "ALL PASSED: ") + fail + " failure(s)");
            return fail;
        }

        // ======================================================================== the window, drawn off the screen
        class Scene { public string Name, Page; public State S; }

        static State Make(Case t)
        {
            var c = new Ctx { Shm = t.Shm, Au = t.Au, K = t.K, Mode = t.Mode, Layout = t.Layout, Version = "0.5.0", Installed = "0.5.0", AiInstalled = true, Suspended = t.Suspended, TvAsleep = t.TvAsleep, Audiodg = "1.0%", Night = t.Night, Boost = t.Boost, Web = Phone(true, 1) };
            return new State { C = c, D = Dashboard.Diagnose(c), Room = Seats(1), Spk = Spk("idle", 6), Events = new List<Tuple<string, string, Col>> { Tuple.Create("12:00:01", "mode -> ai", Col.Cyan), Tuple.Create("12:00:00", "vlc started playing", Col.DarkCyan) } };
        }
        static WebInfo Phone(bool ok, int phones)
        {
            return new WebInfo { Running = true, Host = "10.0.0.15", Port = 47621, Url = "http://10.0.0.15:47621/?t=0123456789abcdef0123456789abcdef", ConnectedPhones = phones, LastSeenSec = 2, Paired = phones > 0,
                Net = new WebNetStatus { Checked = true, OkForLan = ok, NetworkProfile = "Private", FirewallRemote = "LocalSubnet", Issues = ok ? new List<string>() : new List<string> { "missing firewall rule 'Roomfill Companion' (TCP 47621)", "missing URL ACL for http://+:47621/" } } };
        }
        static SpeakerTestSnapshot Spk(string phase, int ch)
        {
            var o = TestSignal.OrderFor(ch).ToList(); var s = new SpeakerTestSnapshot { Phase = phase, LayoutCh = ch, PreflightOk = phase != "error", Channels = o, Total = ch, PrevMode = "ai" };
            if (phase == "error") { s.Error = "another app is playing on the TV (vlc): pause it first"; s.PreflightIssues = new List<string> { s.Error }; }
            if (phase == "playing" || phase == "waiting") { s.Index = 2; s.Current = o[2].Name; s.CurrentLabel = o[2].Label; s.Playing = phase == "playing"; }
            int n = phase == "done" ? ch : phase == "idle" || phase == "error" ? 0 : 2; for (int i = 0; i < n; i++) s.Results.Add(new SpeakerAnswer { Expected = o[i].Name, Result = i == 1 ? "wrong" : i == 4 ? "silent" : "ok", HeardAt = i == 1 ? "LFE" : "", By = "pc", At = "12:00:00" });
            if (phase == "done") { s.ModeRestored = true; s.Summary = "speaker test: 4/6 ok, FR heard at LFE, silent: SL"; s.ReportPath = @"C:\ProgramData\Roomfill\speaker-test-20261221-120000.txt"; s.Fixes.Add("silent rear(s): rears may be asleep, unplugged, or not paired. Note: Windows' built-in Speaker test isn't trustworthy here."); }
            return s;
        }
        static RoomProbeSnapshot Seats(int active, int ch = 6)
        {
            var fix = new RoomAnalysis { Ok = true, LayoutCh = ch, MaxDelayMs = 12.3, Summary = "Uncorrected, the rears are 5.5 ms late and 9.3 dB quieter here.", Notes = new List<string> { "the rears stay 4 dB too quiet here: raise the rear level on the bar, then measure again." } };
            foreach (var sp in TestSignal.OrderFor(ch)) fix.Channels.Add(new RoomChannelSummary { Name = sp.Name, IsLfe = sp.Name == "LFE", DelayMs = sp.Name == "C" ? 0 : 12.3, TrimDb = sp.Name == "SL" ? 0 : -10.4, SeatsValid = 1 });
            return new RoomProbeSnapshot { Phase = "idle", LayoutCh = ch, PreflightOk = true, ActiveSeat = active, Seats = new List<SavedSeat> { new SavedSeat { Id = 1, Name = "Sixteen letters!", Fix = fix, Measured = new DateTime(2026, 12, 22, 21, 31, 0) }, new SavedSeat { Id = 2, Name = "Bed", Fix = new RoomAnalysis { Error = "seat 2: only 3 of 7 timing chirps were found; the room was too loud, or the phone moved" } }, new SavedSeat { Id = 3, Name = "Couch", Fix = fix, Measured = new DateTime(2026, 12, 22, 21, 40, 0) } } };
        }

        static List<Scene> Scenes(List<Case> cases)
        {
            var l = new List<Scene>(); foreach (var t in cases) l.Add(new Scene { Name = "status, " + t.N, Page = "status", S = Make(t) });
            Func<State> basis = delegate { return Make(cases.First(t => t.N == "upmixing with AI")); }; Action<string, string, Action<State>> add = delegate(string page, string name, Action<State> f) { var s = basis(); f(s); l.Add(new Scene { Name = page + ", " + name, Page = page, S = s }); };
            add("status", "starting", delegate(State s) { s.C = new Ctx(); s.D = new Diag(); s.Room = new RoomProbeSnapshot(); s.Events.Clear(); });
            add("status", "update ready, busy", delegate(State s) { s.C.Update = new UpdateInfo { State = "ready", Version = "10.20.30" }; s.Busy = "ai"; s.Msg = "working: ai ..."; });
            foreach (string ph in new[] { "idle", "error", "starting", "playing", "waiting", "done", "aborted" }) foreach (int ch in new[] { 6, 8 }) { string p = ph; int n = ch; add("speakers", p + " " + n, delegate(State s) { s.Spk = Spk(p, n); }); }
            add("room", "no seats", delegate(State s) { s.Room = new RoomProbeSnapshot { PreflightIssues = new List<string> { "the TV is not the Windows output: switch back first", "vlc is playing: pause it first" } }; });
            add("room", "seat in use", delegate(State s) { }); add("room", "7.1", delegate(State s) { s.Room = Seats(3, 8); }); add("room", "off", delegate(State s) { s.Room = Seats(0); }); add("room", "own room.txt", delegate(State s) { s.Room = Seats(-1); });
            add("room", "nine seats", delegate(State s) { var a = Seats(1); for (int i = 4; i <= 9; i++) a.Seats.Add(new SavedSeat { Id = i, Name = "Seat " + i, Fix = a.Seats[0].Fix, Measured = a.Seats[0].Measured }); s.Room = a; });
            add("room", "measuring", delegate(State s) { s.Room = Seats(1); s.Room.Phase = "playing"; s.Room.ActiveChannel = "FL + FR (pair)"; s.Room.ProgressPct = 42; s.Room.Mic = new ProbeMicStatus { MicOk = true, ProcessingOff = true, SampleRate = 48000, RmsDb = -31 }; s.Room.ProbeResult = new ProbeLevelResult { LevelDb = -18, SnrDb = 31, Ok = true }; });
            add("room", "uploading, bad mic", delegate(State s) { s.Room = Seats(1); s.Room.Phase = "uploading"; s.Room.UploadedBytes = 5000000; s.Room.UploadTotalBytes = 12000000; s.Room.Error = "the recording is too short"; s.Room.Mic = new ProbeMicStatus { MicOk = true, BadFlags = "echoCancellation, noiseSuppression, autoGainControl" }; });
            add("dialogue", "active", delegate(State s) { }); add("dialogue", "off", delegate(State s) { s.C.Mode = "off"; s.D = Dashboard.Diagnose(s.C); });
            int k = 0; foreach (var ab in AbSelfTest.Samples()) { var x = ab; add("ab", "sample " + ++k, delegate(State s) { s.Ab = x; if (x.Active) { s.C = AbJson.Hide(s.C); s.D = AbJson.HiddenDiag(); } }); }
            add("phone", "ok", delegate(State s) { }); add("phone", "blocked", delegate(State s) { s.C.Web = Phone(false, 0); }); add("phone", "off", delegate(State s) { s.C.Web = null; }); add("phone", "this PC only", delegate(State s) { s.C.Web.LocalhostOnly = true; });
            return l;
        }

        static DialogueSnapshot Voice()
        {
            int n = DialogueView.Columns; var d = new DialogueSnapshot { Cols = n, Db = new float[n, DialogueTap.Rows], Mask = new float[n, DialogueTap.Rows], AnyMask = true };
            for (int x = 0; x < n; x++) for (int y = 0; y < DialogueTap.Rows; y++) { bool talk = x % 30 < 18; double f = Math.Sin(y * 1.3 + Math.Sin(x * .25) * 2); d.Db[x, y] = (float)(-62 + (talk && y < 28 ? 26 * Math.Max(0, f) : 0) + 14 * Math.Sin(x * .11 + y * .4)); d.Mask[x, y] = talk && y < 28 && f > .2 ? .9f : .05f; }
            return d;
        }

        /// <summary>What is wrong with how a window is laid out: things outside their parent, on top of each other, or cut text.</summary>
        static string Flaw(MainForm f)
        {
            if (f.Current.Used > f.Current.Height) return "needs scrolling: " + f.Current.Used + " > " + f.Current.Height;
            foreach (Control c in MainForm.All(f).Where(x => x.Visible))
            {
                if (c.Parent is Page) continue;       // a page's body scrolls
                var room = new Rectangle(Point.Empty, c.Parent.ClientSize); if (c.Width < 1 || c.Height < 1) return c.GetType().Name + " \"" + c.AccessibleName + "\" is empty";
                if (!room.Contains(c.Bounds)) return c.GetType().Name + " \"" + c.AccessibleName + "\" " + c.Bounds + " is outside " + room;
                foreach (Control d in c.Parent.Controls) if (d != c && d.Visible && d.Parent is Panel) { var o = Rectangle.Intersect(c.Bounds, d.Bounds); if (o.Width > 1 && o.Height > 1) return "\"" + c.AccessibleName + "\" lies on \"" + d.AccessibleName + "\""; }
            }
            return Ui.Cut.Count > 0 ? "cut: " + Ui.Cut[0] : "";
        }
        static Bitmap Photo(MainForm f, Scene s) { Ui.Cut.Clear(); f.Go(s.Page); f.Put(s.S); if (f.Current is DialoguePage) ((DialoguePage)f.Current).Picture(Voice()); f.PerformLayout(); var b = new Bitmap(f.ClientSize.Width, f.ClientSize.Height); f.DrawToBitmap(b, new Rectangle(Point.Empty, b.Size)); return b; }

        class View { public int Dpi, W, H; public bool Dark; }
        static readonly View[] Views = { new View { Dpi = 96, W = 760, H = 480 }, new View { Dpi = 96, W = 1120, H = 620, Dark = true }, new View { Dpi = 96, W = 1800, H = 1000 }, new View { Dpi = 120, W = 940, H = 640, Dark = true }, new View { Dpi = 144, W = 1140, H = 850 }, new View { Dpi = 288, W = 1150, H = 665, Dark = true } };

        /// <summary>Every page in every situation at one size: nothing may be cut, overlap or fail.</summary>
        static int Look(List<Case> cases, View v)
        {
            var bad = new List<string>(); var scenes = Scenes(cases);
            using (var f = new MainForm(null, v.Dpi, v.Dark))
            {
                f.ClientSize = new Size(v.W * v.Dpi / 96, v.H * v.Dpi / 96); f.Show(); f.Refit(); if (f.ClientSize.Width != v.W * v.Dpi / 96) bad.Add("size: the window is " + f.ClientSize);
                foreach (var s in scenes) { try { using (Photo(f, s)) { } string w = Flaw(f); if (w.Length > 0) bad.Add(s.Name + ": " + w); } catch (Exception e) { bad.Add(s.Name + ": " + e); } }
            }
            Console.WriteLine((bad.Count == 0 ? "PASS  " : "FAIL  ") + "window: every page in " + scenes.Count + " situations at " + v.W + "x" + v.H + ", " + v.Dpi + " dpi, " + (v.Dark ? "dark" : "light") + (bad.Count == 0 ? "" : "  (" + bad.Count + ": " + string.Join("\n        ", bad.GroupBy(x => x.Substring(x.IndexOf(": ") + 2)).Take(12).Select(g => g.Count() + "x " + g.First()).ToArray()) + ")"));
            return bad.Count == 0 ? 0 : 1;
        }

        static int Window(List<Case> cases)
        {
            int fail = 0; Action<bool, string, string> check = delegate(bool ok, string name, string got) { Console.WriteLine((ok ? "PASS  " : "FAIL  ") + "window: " + name + (ok || got.Length == 0 ? "" : "  (" + got + ")")); if (!ok) fail++; };
            var scenes = Scenes(cases);
            var up = scenes.First(s => s.Name == "status, upmixing with AI").S; var blind = scenes.First(s => s.S.Blind && s.S.Ab.Phase == "trial").S; var log = new List<string>();
            using (var f = new MainForm(null, 96, false))
            {
                f.Hands.Spy = log.Add; f.ClientSize = new Size(1140, 850); f.Show(); f.Put(up); check(f.Headline == "Upmixing" && f.PageName == "status", "headline word", f.Headline);
                foreach (var k in new[] { Keys.D1, Keys.D2, Keys.A, Keys.N, Keys.V, Keys.C, Keys.L, Keys.O, Keys.E, Keys.G, Keys.Space, Keys.R, Keys.S }) f.Key(k);
                string got = string.Join(" ", log.ToArray()); check(got == "upmix off ai_toggle night voices seat_next layout output_tv tuning logs toggle repair suspend", "the keys of the old dashboard still work", got);
                string went = ""; foreach (var k in new[] { Keys.T, Keys.M, Keys.D, Keys.B, Keys.P, Keys.H }) { f.Key(k); went += f.PageName + " "; } check(went == "speakers room dialogue ab phone status ", "and open the pages", went);
                f.Put(blind); check(f.PageName == "ab", "a blind test started on the phone comes to the front", f.PageName);
                f.Go("status"); f.Put(blind); string told = string.Join(", ", MainForm.All(f.Current).OfType<Btn>().Where(b => b.On && b.Visible && b.Text != blind.Room.InUse.Name).Select(b => b.Text).ToArray()); check(told == "", "the status page doesn't give the mode away", told);
                f.Go("ab"); told = string.Join("|", MainForm.All(f).Where(x => x.Visible).Select(x => x.Text + " " + x.AccessibleName + " " + (x is Btn && ((Btn)x).Lines != null ? string.Join(" ", ((Btn)x).Lines) : "")).ToArray()); check(!Regex.IsMatch(told, "upmix|original|surround|dsp|\\bAI\\b", RegexOptions.IgnoreCase), "the blind test's own page doesn't either", told);
                log.Clear(); f.Go("ab"); foreach (var k in new[] { Keys.D1, Keys.N, Keys.R, Keys.T }) f.Key(k); check(log.Count == 0 && f.PageName == "ab", "no other key does anything during a trial", string.Join(" ", log.ToArray()) + f.PageName);
            }
            log.Clear();
            using (var m = new ContextMenuStrip())
            {
                Menus.Fill(m.Items, up, log.Add, delegate(string p) { log.Add("page " + p); }, delegate { log.Add("exit"); }); Func<string, ToolStripMenuItem> it = delegate(string t) { return m.Items.OfType<ToolStripMenuItem>().First(x => x.Text.StartsWith(t)); };
                foreach (string t in new[] { "Open", "Surround + AI", "Original", "Night", "Repair", "Suspend", "Speaker", "Phone", "Exit" }) it(t).PerformClick(); it("Voices").DropDownItems[2].PerformClick(); it("Seat:").DropDownItems[0].PerformClick();
                string got = string.Join("|", log.ToArray()); check(got == "page |ai|off|night|repair|suspend|page speakers|page phone|exit|boost 6|seat 0", "tray menu: every item does its thing", got);
                check(it("Surround + AI").Checked && !it("Original").Checked && it("Seat:").Text == "Seat: Sixteen letters!", "tray menu: ticks", "");
                m.Items.Clear(); Menus.Fill(m.Items, blind, log.Add, delegate { }, delegate { }); string all = string.Join("|", m.Items.OfType<ToolStripMenuItem>().Select(x => x.Text + x.Checked).ToArray()); check(!all.Contains("Surround") && !all.Contains("True"), "tray menu: says nothing during a blind test", all);
            }
            Func<string, string> look = delegate(string n) { return RoomIcon.For(scenes.First(s => s.Name == "status, " + n).S).Key; };
            var looks = new[] { "upmixing with AI", "real 5.1 playing", "original stereo mode", "idle", "output not hooked", "AI sidecar dead", "suspended on purpose" }.Select(look).ToArray(); check(looks.Distinct().Count() == looks.Length, "tray icon: each situation has its own look", string.Join(" ", looks));
            check(RoomIcon.For(blind).Key == RoomIcon.For(new State { Ab = new AbSnapshot { Active = true }, C = new Ctx { Mode = "ai" } }).Key, "tray icon: the same whatever mode a blind test plays", "");
            using (var ms = new MemoryStream()) { RoomIcon.Write(ms); ms.Position = 0; using (var i = new Icon(ms, 32, 32)) check(i.Width == 32 && ms.Length > 2000 && ms.Length < 60000, "program icon", i.Width + " px, " + ms.Length + " bytes"); }
            char key; string label, text = Ui.Split("HALTED   the TV output is not hooked into the audio engine.  [R] repair", out key, out label); check(key == 'r' && label == "Repair" && text == "HALTED the TV output is not hooked into the audio engine.", "a headline's advice becomes a button", key + "/" + label + "/" + text);
            text = Ui.Split("AI PAUSED: the PC is busy.", out key, out label); check(key == '\0' && label == "" && text == "AI PAUSED: the PC is busy.", "one without advice stays as it is", text);
            // opaque channel distribution overlay
            bool yHit = false;
            using (var f = new MainForm(null, 96, false)) { f.ToggleOverlay = delegate { yHit = true; }; f.ClientSize = new Size(1140, 850); f.Show(); f.Key(Keys.Y); check(yHit, "window: Y toggles the overlay", ""); }
            int ovHit = 0;
            using (var m = new ContextMenuStrip())
            {
                Menus.Fill(m.Items, up, log.Add, delegate { }, delegate { }, true, delegate { ovHit++; });
                var ovItem = m.Items.OfType<ToolStripMenuItem>().FirstOrDefault(x => x.Text == "Channel overlay");
                if (ovItem != null) ovItem.PerformClick();
                check(ovItem != null && ovItem.Checked && ovHit == 1, "tray menu: Channel overlay toggles and shows tick", "");
                m.Items.Clear(); Menus.Fill(m.Items, blind, log.Add, delegate { }, delegate { }, true, delegate { ovHit++; });
                check(!m.Items.OfType<ToolStripMenuItem>().Any(x => x.Text == "Channel overlay"), "tray menu: hides Channel overlay during a blind test", "");
            }
            cases = Cases(); var d51 = ChannelDist.From(up); check(d51.FromPlugin && d51.Channels == 6 && d51.Front + d51.Centre + d51.Surround == 100 && d51.Centre > d51.Front && d51.Title == "5.1 upmix with AI", "overlay: 5.1 shares add up to 100%", Ui.N("{0} {1} {2} {3}", d51.Front, d51.Centre, d51.Surround, d51.Title));
            var lfe = Make(cases.First(c => c.N == "real 5.1 playing")); lfe.C.Shm.OutRms = new float[] { .1f, .1f, 0, .9f, 0, 0, 0, 0 }; var dl = ChannelDist.From(lfe); check(dl.Front == 100 && dl.Title == "Real 5.1", "overlay: the sub doesn't count as front", dl.Front + " " + dl.Title);
            var st71 = Make(cases.First(c => c.N == "7.1 output")); st71.C.Shm.OutRms = new float[] { .1f, .1f, .1f, 0f, .5f, .5f, .2f, .2f }; var d71 = ChannelDist.From(st71);
            check(d71.Channels == 8 && d71.Rms["BL"] == .5f && d71.Rms["SR"] == .2f, "overlay: 7.1 in the plugin's order", Ui.N("BL={0:0.00} SR={1:0.00}", d71.Rms["BL"], d71.Rms["SR"]));
            var win = Make(cases.First(c => c.N == "upmixing with AI")); win.C.Shm = null; win.C.Au = new Snap { TargetPeaks = new float[] { .1f, .1f, .2f, 0f, .4f, .4f, .15f, .15f } }; var dw = ChannelDist.From(win);
            check(dw.HasData && !dw.FromPlugin && dw.Channels == 8 && dw.Rms["SL"] == .4f && dw.Rms["BL"] == .15f, "overlay: 7.1 in Windows' order", Ui.N("SL={0:0.00} BL={1:0.00}", dw.Rms["SL"], dw.Rms["BL"]));
            var db = ChannelDist.From(blind); check(db.Hidden && !db.HasData && db.Silent && db.Rms.Values.All(v => v == 0f), "overlay: says nothing during a blind test", "");
            var hush = Make(cases.First(c => c.N == "idle")); hush.C.Shm.OutRms = new float[8]; hush.C.Shm.OutPeak = new float[8]; var dh = ChannelDist.From(hush); check(dh.Silent && dh.Title == "Nothing playing", "overlay: silence has no shares", dh.Front + " " + dh.Title);
            check(OverlayForm.Inside(new Rectangle(3000, 1900, 792, 570), new Rectangle(0, 0, 1920, 1040)) == new Point(1128, 470) && OverlayForm.Inside(new Rectangle(50, 60, 792, 570), new Rectangle(0, 0, 1920, 1040)) == new Point(50, 60), "overlay: comes back in when the screen gets smaller", "");
            var odd = Make(cases.First(c => c.N == "7.1 output")); for (int i = 0; i < 8; i++) { odd.C.Shm.OutRms[i] = i % 2 == 0 ? float.NaN : 1e-3f; odd.C.Shm.OutPeak[i] = float.PositiveInfinity; }
            string flaw = ""; foreach (var v in OverlayScenes()) foreach (int dpi in new[] { 96, 120, 144, 192, 288 }) foreach (bool dark in new[] { true, false })
                try { Ui.Cut.Clear(); using (OverlayPhoto(v.Item2, dpi, dark)) { } if (Ui.Cut.Count > 0) flaw += v.Item1 + " " + dpi + ": " + Ui.Cut[0] + "; "; } catch (Exception e) { flaw += v.Item1 + ": " + e.Message + "; "; }
            try { using (OverlayPhoto(odd, 96, true)) { } } catch (Exception e) { flaw += "odd values: " + e.Message; }
            Ui.Cut.Clear(); check(flaw == "", "overlay: every situation at five scales, dark and light", flaw);
            return fail;
        }

        static List<Tuple<string, State>> OverlayScenes()
        {
            var cases = Cases(); var l = new[] { "upmixing with AI", "real 5.1 playing", "7.1 output", "original stereo mode", "idle" }.Select(n => Tuple.Create(n, Make(cases.First(c => c.N == n)))).ToList();
            l[0].Item2.C.Shm.OutRms = new float[] { .06f, .05f, .11f, .02f, .035f, .03f, 0, 0 }; l[2].Item2.C.Shm.OutRms = new float[] { .06f, .05f, .11f, .02f, .02f, .02f, .03f, .03f }; l[2].Item2.C.Shm.OutPeak = new float[] { .2f, .2f, .4f, .05f, .08f, .08f, .1f, .1f };
            l[4].Item2.C.Shm.OutRms = new float[8]; l[4].Item2.C.Shm.OutPeak = new float[8];
            var win = Make(cases.First(c => c.N == "upmixing with AI")); win.C.Shm = null; l.Add(Tuple.Create("from Windows", win)); var none = Make(cases.First(c => c.N == "upmixing with AI")); none.C.Shm = null; none.C.Au = null; l.Add(Tuple.Create("no data", none));
            var full = Make(Cases().First(c => c.N == "real 5.1 playing")); full.C.Shm.OutRms = new float[] { 0, 0, 0, 1, 1e-3f, 1, 0, 0 }; full.C.Shm.OutPeak = new float[] { 1, 1, 1, 1, 1, 1, 0, 0 }; l.Add(Tuple.Create("all surround", full));
            l.Add(Tuple.Create("blind", Scenes(cases).First(s => s.S.Blind && s.S.Ab.Phase == "trial").S)); return l;
        }
        static Bitmap OverlayPhoto(State s, int dpi, bool dark)
        {
            using (var o = new OverlayForm(dpi, dark)) { o.Show(); o.Put(s); var b = new Bitmap(o.ClientSize.Width, o.ClientSize.Height); o.DrawToBitmap(b, new Rectangle(Point.Empty, b.Size)); return b; }
        }

        /// <summary>--shots folder: the pages as pictures, for the README and for looking them over.</summary>
        public static int Shots(string dir)
        {
            Directory.CreateDirectory(dir); var scenes = Scenes(Cases()); foreach (var x in scenes) foreach (var q in x.S.Room.Seats) if (q.Id == 1) q.Name = "Sofa";
            foreach (var v in new[] { new { Dpi = 96, W = 1200, H = 670, Dark = true, N = "dark" }, new { Dpi = 96, W = 1120, H = 620, Dark = false, N = "light" }, new { Dpi = 144, W = 940, H = 640, Dark = false, N = "small" } })
                using (var f = new MainForm(null, v.Dpi, v.Dark))
                {
                    f.ClientSize = new Size(v.W * v.Dpi / 96, v.H * v.Dpi / 96); f.Show(); f.Refit(); for (int i = 0; i < 130; i++) { var s = scenes.First(x => x.Name == "status, upmixing with AI").S; s.C.Shm.Corr = (float)(.6 + .3 * Math.Sin(i * .15)); s.C.Shm.CentreShare = (float)(.4 + .15 * Math.Sin(i * .3)); s.C.Shm.Dialogue = (float)(.5 + .4 * Math.Sin(i * .4)); s.C.Shm.CpuOther = (float)(25 + 9 * Math.Sin(i * .5)); f.Put(s); }
                    foreach (var s in scenes) using (var b = Photo(f, s)) b.Save(Path.Combine(dir, v.N + " " + Regex.Replace(s.Name, @"[^\w, .+-]", "") + ".png"));
                }
            var ov = OverlayScenes(); using (var b = new Bitmap(ov.Count * 544, 784)) using (var g = Graphics.FromImage(b)) { g.Clear(Color.SteelBlue); for (int i = 0; i < ov.Count; i++) foreach (bool dark in new[] { true, false }) using (var o = OverlayPhoto(ov[i].Item2, 192, dark)) g.DrawImage(o, i * 544 + 8, dark ? 8 : 396, o.Width, o.Height); b.Save(Path.Combine(dir, "overlay.png")); }
            var up = scenes.Where(s => s.Page == "status").GroupBy(s => RoomIcon.For(s.S).Key).Select(g => g.First()).ToList();
            using (var b = new Bitmap(up.Count * 100, 200)) using (var g = Graphics.FromImage(b)) { g.Clear(Color.FromArgb(0x1F, 0x1F, 0x1F)); g.FillRectangle(Brushes.WhiteSmoke, 0, 100, b.Width, 100); for (int i = 0; i < up.Count; i++) { var k = RoomIcon.For(up[i].S); foreach (int y in new[] { 0, 100 }) { using (var x = RoomIcon.Picture(16, k, false)) g.DrawImage(x, i * 100 + 6, y + 40, 16, 16); using (var x = RoomIcon.Picture(64, k, false)) g.DrawImage(x, i * 100 + 30, y + 18, 64, 64); } Console.WriteLine(i + ": " + up[i].Name); } b.Save(Path.Combine(dir, "icons.png")); }
            using (var b = RoomIcon.Picture(256, new Look { Lit = "C FL FR SL SR", C = Col.Green, Middle = Col.Cyan }, true)) b.Save(Path.Combine(dir, "app.png"));
            return 0;
        }
    }
}
'@
$DashManifest = @'
<?xml version="1.0" encoding="utf-8"?>
<assembly manifestVersion="1.0" xmlns="urn:schemas-microsoft-com:asm.v1">
  <assemblyIdentity version="1.0.0.0" name="Roomfill" type="win32" />
  <!-- asInvoker: only repair, suspend, resume and updates need an administrator, and they ask when they are used. -->
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">
    <security><requestedPrivileges><requestedExecutionLevel level="asInvoker" uiAccess="false" /></requestedPrivileges></security>
  </trustInfo>
  <compatibility xmlns="urn:schemas-microsoft-com:compatibility.v1">
    <application><supportedOS Id="{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a}" /></application>
  </compatibility>
  <application xmlns="urn:schemas-microsoft-com:asm.v3">
    <windowsSettings>
      <dpiAware xmlns="http://schemas.microsoft.com/SMI/2005/WindowsSettings">true/pm</dpiAware>
      <dpiAwareness xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">PerMonitorV2, PerMonitor</dpiAwareness>
    </windowsSettings>
  </application>
  <dependency>
    <dependentAssembly>
      <assemblyIdentity type="win32" name="Microsoft.Windows.Common-Controls" version="6.0.0.0" processorArchitecture="*" publicKeyToken="6595b64144ccf1df" language="*" />
    </dependentAssembly>
  </dependency>
</assembly>
'@
function Show-Dashboard {
    $exe = Join-Path $Root "RoomfillDash.exe"
    if (-not (Test-Path $exe)) { Warn "the window is not built yet: run '.\Roomfill.ps1 repair' (admin)"; Show-Status; return }
    $a = @("--version", $Version, "--script", $(if ($PSCommandPath) { $PSCommandPath } else { Join-Path $Root "Roomfill.ps1" }))
    # a window program: PowerShell only waits for it, and only sees what it prints, through a pipe
    if ($Once) { try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }; & $exe @a "--once" | Out-Host; return }
    Start-Process $exe -ArgumentList ($a | ForEach-Object { "`"$_`"" })
}

# ------------------------------------------------------------------------------------------ commands that do not need admin
if (-not $Command) { $Command = if (Test-Path (Join-Path $Root "RoomfillKeeper.exe")) { "dashboard" } else { "install" } }
if ($Command -eq "dashboard") { Show-Dashboard; return }
if ($Command -eq "status") { Show-Status; return }
if ($Command -in "ai", "dsp", "off", "toggle") { $m = Switch-Mode $Command; if ($Quiet) { return $m }; Say ("Roomfill: " + $m) Green; Start-Sleep -Milliseconds 1500; Show-Status; return }
if ($Command -in "night", "boost") { $m = Set-Extra $Command $Value; if ($Quiet) { return $m }; Say ("Roomfill: " + $m) Green; return }
if ($Command -in "surround", "stereo") { $m = Set-Layout $(if ($Command -eq "stereo") { "stereo" } else { "auto" }); if ($Quiet) { return $m }; Say $m Green; Start-Sleep 4; Show-Status; return }

if ($Command -in "wakefix", "updates" -and $Value -notin "on", "off") { throw "$Command on or $Command off" }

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

if ($Command -in "suspend", "resume") { $m = Set-Suspended ($Command -eq "suspend"); if ($Quiet) { return $m }; Say ("Roomfill: " + $m) Green; return }
if ($Command -eq "updates") { Write-Conf @{ updates = $Value }; Set-UpdateState @{ state = $(if ($Value -eq "off") { "off" } else { "" }); checked = "" }; $m = "updates $Value"; if ($Quiet) { return $m }; Say ("Roomfill: " + $m) Green; return }
if ($Command -eq "update") { $m = Invoke-Care $true ([bool]$Now); if ($Quiet) { return $m }; Say ("Roomfill: " + $m) Green; return }
if ($Command -eq "maintain") { $null = Invoke-Care $false $false; return }

# ------------------------------------------------------------------------------------------ desktop fix after the TV reconnects (admin; opt-in)
$DeskCs = @'
// Roomfill desktop fix (opt-in: Roomfill.ps1 wakefix on): puts back what Windows loses when the TV reconnects.
// C# 5 so the .NET Framework csc.exe that ships with Windows can build it:
//   csc /nologo /optimize /target:winexe /out:RoomfillDesk.exe /r:System.Windows.Forms.dll /r:System.Drawing.dll Desk.cs
//
// Runs in the signed-in session (scheduled task "Roomfill Desktop"); the keeper runs as SYSTEM and cannot reach the desktop.
//  1. Wallpaper: Windows sometimes leaves the desktop in its plain background colour. If a picture is set and the desktop
//     is blank in the minute after a screen change, the picture is set again. The setting itself never changes.
//  2. Taskbar: a side taskbar comes back wider than it was, locked or not. Its thickness is remembered (at 100% scaling)
//     and restored. Unlock the taskbar and drag it, and the new thickness is remembered instead.
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

namespace RoomfillDesk
{
    static class Program
    {
        const string Explorer = @"Software\Microsoft\Windows\CurrentVersion\Explorer\";
        static readonly string Data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "Roomfill");
        static readonly string StatePath = Path.Combine(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Roomfill"), "taskbar.txt");
        static readonly Stopwatch clock = Stopwatch.StartNew();
        const double EventWindow = 60, Settle = 3;     // seconds: a screen change counts this long; let it settle first
        const int MaxTries = 3;

        static double lastEvent = -1e9, lastPaper = -1e9;
        static string screens = "";
        static Bar good;                                // the thickness to keep, at 96 dpi
        static bool wasLocked = true;
        static int barTries, paperTries;

        [STAThread]
        static int Main(string[] args)
        {
            string mode = args.Length > 0 ? args[0] : "";
            if (mode == "--selftest") return SelfTest(args.Length > 1 ? args[1] : null);
            try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { }
            if (mode == "--probe" && args.Length > 1)      // read-only: what it would see now
            {
                RECT r; IntPtr h = FindWindow("Shell_TrayWnd", null); GetWindowRect(h, out r); Bar b = Load();
                File.WriteAllText(args[1], "taskbar " + (r.R - r.L) + "x" + (r.B - r.T) + " at " + GetDpiForWindow(h) + " dpi, locked=" + Locked() + ", remembered=" + (b == null ? "nothing" : Write(b)) + "; desktop blank " + (Blankness() * 100).ToString("0", CultureInfo.InvariantCulture) + "%\r\n");
                return 0;
            }
            bool first;
            using (var one = new Mutex(true, @"Local\RoomfillDesk", out first))
            {
                if (!first || !Enabled()) return 0;
                Log("started (pid " + Process.GetCurrentProcess().Id + ")");
                good = Load(); screens = Screens();
                lastEvent = Now();                       // signing in counts as a screen change
                var w = new Watcher();
                var t = new System.Windows.Forms.Timer(); t.Interval = 2000;
                int n = 0;
                t.Tick += delegate
                {
                    try { if (++n % 15 == 0 && !Enabled()) { Log("switched off"); Application.Exit(); return; } Tick(); }
                    catch (Exception e) { Log("tick: " + e.Message); }
                };
                t.Start();
                Application.Run();
                GC.KeepAlive(w); GC.KeepAlive(t);
            }
            return 0;
        }

        static double Now() { return clock.Elapsed.TotalSeconds; }

        static bool Enabled()
        {
            try
            {
                foreach (string l in File.ReadAllLines(Path.Combine(Data, "keeper.conf")))
                    if (l.Trim().StartsWith("wakefix", StringComparison.OrdinalIgnoreCase) && l.IndexOf('=') > 0) return l.Substring(l.IndexOf('=') + 1).Trim() == "1";
                return false;
            }
            catch (IOException) { return true; }          // being rewritten: look again later
            catch (UnauthorizedAccessException) { return true; }
        }

        static void Log(string s)
        {
            try
            {
                string p = Path.Combine(Path.Combine(Data, "logs"), "desk.log"); var fi = new FileInfo(p);
                if (fi.Exists && fi.Length > 256 * 1024) { File.Copy(p, p + ".1", true); File.WriteAllText(p, ""); }
                File.AppendAllText(p, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + s + "\r\n");
            }
            catch (Exception) { }
        }

        // ------------------------------------------------------------------ screen changes
        class Watcher : NativeWindow
        {
            public Watcher() { CreateHandle(new CreateParams()); }    // top level and never shown: message-only windows get no broadcasts
            protected override void WndProc(ref Message m)
            {
                if (m.Msg == 0x7E) Changed("display change");
                else if (m.Msg == 0x219) Changed("device change");
                base.WndProc(ref m);
            }
        }
        static void Changed(string why)
        {
            if (Now() - lastEvent > 10) Log(why);
            lastEvent = Now(); barTries = 0; paperTries = 0;
        }
        static string Screens()
        {
            var sb = new StringBuilder();
            foreach (Screen s in Screen.AllScreens) sb.Append(s.DeviceName).Append(s.Bounds).Append(s.Primary);
            return sb.ToString();
        }

        static void Tick()
        {
            string s = Screens(); if (s != screens) { screens = s; Changed("screens changed"); }
            double since = Now() - lastEvent;
            if (since < Settle) return;
            Taskbar(since);
            if (since < EventWindow && paperTries < MaxTries && Now() - lastPaper >= 6) { lastPaper = Now(); Wallpaper(); }
        }

        // ------------------------------------------------------------------ taskbar
        public class Bar { public int Edge; public double Size; }       // edge: 0 left 1 top 2 right 3 bottom
        public enum Act { None, Learn, Fix }

        /// <summary>What to do about the bar as it is now. The user can only change it while it is unlocked.</summary>
        public static Act Decide(Bar good, Bar live, bool locked, bool wasLocked, double sinceEvent)
        {
            if (good == null) return Act.Learn;
            if (good.Edge == live.Edge && Math.Abs(good.Size - live.Size) <= 2) return Act.None;
            if (good.Edge != live.Edge) return sinceEvent < EventWindow ? Act.None : Act.Learn;
            if (sinceEvent < EventWindow) return Act.Fix;
            return locked && wasLocked ? Act.Fix : Act.Learn;
        }

        static void Taskbar(double since)
        {
            if (Environment.OSVersion.Version.Build >= 22000) return;     // Windows 11's taskbar has one size
            IntPtr h = FindWindow("Shell_TrayWnd", null); if (h == IntPtr.Zero) return;
            var d = new APPBARDATA(); d.cb = Marshal.SizeOf(typeof(APPBARDATA)); d.hwnd = h;
            if (((int)SHAppBarMessage(4, ref d) & 1) != 0) return;         // auto-hide: its place moves
            if (SHAppBarMessage(5, ref d) == IntPtr.Zero) return;
            RECT r; if (!GetWindowRect(h, out r)) return;
            uint dpi = GetDpiForWindow(h); if (dpi == 0) return;
            bool side = d.edge == 0 || d.edge == 2;
            int px = side ? r.R - r.L : r.B - r.T;
            bool locked = Locked();
            if (good == null && locked && (good = Saved(d.edge)) != null) { Store(good); Log("taskbar: remembering Windows' own " + Describe(good)); }
            var live = new Bar { Edge = d.edge, Size = px * 96.0 / dpi };
            Act a = Decide(good, live, locked, wasLocked, since);
            wasLocked = locked;
            if (a == Act.Learn) { good = live; barTries = 0; Store(good); Log("taskbar: remembering " + Describe(live)); return; }
            if (a == Act.None || barTries >= MaxTries) return;
            barTries++;
            int want = (int)Math.Round(good.Size * dpi / 96);
            Resize(h, d.edge, r, want, locked);
            RECT q; GetWindowRect(h, out q);
            Log("taskbar: " + px + " px -> " + (side ? q.R - q.L : q.B - q.T) + " px (wanted " + want + ")");
        }

        static string Describe(Bar b) { return new[] { "left", "top", "right", "bottom" }[b.Edge & 3] + " " + b.Size.ToString("0.#", CultureInfo.InvariantCulture) + " px at 100%"; }

        public static RECT Target(int edge, RECT r, int want)
        {
            if (edge == 0) r.R = r.L + want; else if (edge == 2) r.L = r.R - want; else if (edge == 1) r.B = r.T + want; else r.T = r.B - want;
            return r;
        }

        /// <summary>The messages that dragging its edge sends. A locked taskbar ignores them, so it is unlocked meanwhile.</summary>
        static void Resize(IntPtr h, int edge, RECT r, int want, bool locked)
        {
            if (locked) { Send(h, 0x111, 424, IntPtr.Zero); Thread.Sleep(400); }        // its menu's "Lock the taskbar"
            IntPtr p = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(RECT)));
            try
            {
                RECT t = Target(edge, r, want); Marshal.StructureToPtr(t, p, false);
                Send(h, 0x231, 0, IntPtr.Zero); Send(h, 0x214, new[] { 2, 6, 1, 3 }[edge & 3], p);   // WM_ENTERSIZEMOVE, WM_SIZING
                t = (RECT)Marshal.PtrToStructure(p, typeof(RECT));
                SetWindowPos(h, IntPtr.Zero, t.L, t.T, t.R - t.L, t.B - t.T, 0x14);
                Send(h, 0x232, 0, IntPtr.Zero); Thread.Sleep(400);
            }
            finally
            {
                Marshal.FreeHGlobal(p);
                if (locked && !Locked()) { Send(h, 0x111, 424, IntPtr.Zero); Thread.Sleep(200); }
            }
        }

        static bool Locked()
        {
            using (RegistryKey k = Registry.CurrentUser.OpenSubKey(Explorer + "Advanced"))
            { object v = k == null ? null : k.GetValue("TaskbarSizeMove"); return !(v is int) || (int)v == 0; }
        }
        /// <summary>What Windows itself last saved, which can still be right when the live bar no longer is.</summary>
        static Bar Saved(int edge)
        {
            using (RegistryKey k = Registry.CurrentUser.OpenSubKey(Explorer + "StuckRects3"))
                return k == null ? null : Parse(k.GetValue("Settings") as byte[], edge);
        }
        public static Bar Parse(byte[] b, int edge)
        {
            if (b == null || b.Length < 44 || b[12] != edge) return null;
            int size = BitConverter.ToInt32(b, edge == 0 || edge == 2 ? 16 : 20), dpi = BitConverter.ToInt32(b, 40);
            if (dpi < 96 || dpi > 960) return null;
            double s = size * 96.0 / dpi; return s < 20 || s > 600 ? null : new Bar { Edge = edge, Size = s };
        }
        static Bar Load() { try { return Read(File.ReadAllText(StatePath)); } catch (IOException) { return null; } catch (UnauthorizedAccessException) { return null; } }
        public static Bar Read(string s)
        {
            string[] p = s.Split(new[] { ' ', '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries); int e; double z;
            return p.Length == 2 && int.TryParse(p[0], out e) && e >= 0 && e <= 3 && double.TryParse(p[1], NumberStyles.Float, CultureInfo.InvariantCulture, out z) && z >= 20 && z <= 600 ? new Bar { Edge = e, Size = z } : null;
        }
        public static string Write(Bar b) { return b.Edge + " " + b.Size.ToString("0.##", CultureInfo.InvariantCulture); }
        static void Store(Bar b)
        {
            try { Directory.CreateDirectory(Path.GetDirectoryName(StatePath)); File.WriteAllText(StatePath, Write(b)); }
            catch (Exception e) { Log("could not save the taskbar width: " + e.Message); }
        }

        // ------------------------------------------------------------------ wallpaper
        static void Wallpaper()
        {
            var sb = new StringBuilder(520); SystemParametersInfo(0x73, 520, sb, 0); string path = sb.ToString();
            if (path.Length == 0 || !File.Exists(path)) return;            // a plain colour is what the user chose
            double blank = Blankness(); if (blank < 0.9) return;
            paperTries++;
            bool ok = SystemParametersInfo(0x14, 0, new StringBuilder(path), 0);   // 0: not saved again, it is already the setting
            Thread.Sleep(700);
            Log("wallpaper: desktop was blank (" + (blank * 100).ToString("0") + "%), drawn again " + (ok ? "ok" : "failed") + ", now " + (Blankness() * 100).ToString("0") + "%");
        }

        /// <summary>How much of the desktop, under all windows, is exactly the plain background colour. -1: could not look.</summary>
        static double Blankness()
        {
            IntPtr h = FindWindow("Progman", null); RECT r;
            if (h == IntPtr.Zero || !GetWindowRect(h, out r) || r.R - r.L < 100 || r.B - r.T < 100) return -1;
            using (var b = new Bitmap(160, 90, PixelFormat.Format32bppRgb))
            {
                using (Graphics g = Graphics.FromImage(b))
                {
                    IntPtr to = g.GetHdc(), from = GetDC(h);
                    try { SetStretchBltMode(to, 3); if (!StretchBlt(to, 0, 0, 160, 90, from, 0, 0, r.R - r.L, r.B - r.T, 0x00CC0020)) return -1; }
                    finally { ReleaseDC(h, from); g.ReleaseHdc(to); }
                }
                return Share(b, ColorTranslator.FromWin32(GetSysColor(1)));
            }
        }
        public static double Share(Bitmap b, Color c)
        {
            int n = 0, want = c.ToArgb() & 0xFFFFFF;
            for (int y = 0; y < b.Height; y++) for (int x = 0; x < b.Width; x++) if ((b.GetPixel(x, y).ToArgb() & 0xFFFFFF) == want) n++;
            return n / (double)(b.Width * b.Height);
        }

        // ------------------------------------------------------------------ self-test (no desktop needed)
        static int SelfTest(string report)
        {
            int fail = 0; var log = new StringBuilder();
            Action<string, bool> check = delegate(string n, bool ok) { log.AppendLine((ok ? "PASS  " : "FAIL  ") + n); if (!ok) fail++; };
            var g = new Bar { Edge = 0, Size = 62.7 }; var wide = new Bar { Edge = 0, Size = 108 }; var bottom = new Bar { Edge = 3, Size = 40 };
            check("nothing remembered: remember", Decide(null, g, true, true, 1e9) == Act.Learn);
            check("same width: nothing", Decide(g, new Bar { Edge = 0, Size = 62 }, true, true, 5) == Act.None);
            check("wider after a screen change: fix", Decide(g, wide, true, true, 5) == Act.Fix);
            check("wider after a screen change, unlocked: fix", Decide(g, wide, false, false, 5) == Act.Fix);
            check("wider while locked, change missed: fix", Decide(g, wide, true, true, 1e9) == Act.Fix);
            check("user drags it while unlocked: remember", Decide(g, wide, false, false, 1e9) == Act.Learn);
            check("user dragged it and locked it: remember", Decide(g, wide, true, false, 1e9) == Act.Learn);
            check("moved to another edge: remember", Decide(g, bottom, false, false, 1e9) == Act.Learn);
            check("another edge during a screen change: wait", Decide(g, bottom, true, true, 5) == Act.None);
            var r = new RECT { L = 0, T = 0, R = 324, B = 2160 };
            RECT a = Target(0, r, 188), b = Target(2, new RECT { L = 3516, T = 0, R = 3840, B = 2160 }, 188), c = Target(3, new RECT { L = 0, T = 2000, R = 3840, B = 2160 }, 120), d = Target(1, new RECT { L = 0, T = 0, R = 3840, B = 200 }, 120);
            check("target on every edge", a.R == 188 && a.L == 0 && b.L == 3652 && b.R == 3840 && c.T == 2040 && c.B == 2160 && d.B == 120 && d.T == 0);
            var s = new byte[48]; s[12] = 0; BitConverter.GetBytes(188).CopyTo(s, 16); BitConverter.GetBytes(120).CopyTo(s, 20); BitConverter.GetBytes(288).CopyTo(s, 40);
            Bar p = Parse(s, 0);
            check("Windows' saved width at 300%", p != null && Math.Abs(p.Size - 62.67) < 0.01);
            check("Windows' saved width: other edge, short, empty", Parse(s, 3) == null && Parse(new byte[8], 0) == null && Parse(null, 0) == null);
            Bar q = Read(Write(g)); check("remembered width survives the file", q != null && q.Edge == 0 && Math.Abs(q.Size - 62.7) < 0.01);
            check("damaged file ignored", Read("") == null && Read("0 NaN") == null && Read("9 60") == null && Read("0 5000") == null && Read("x y z") == null);
            using (var bmp = new Bitmap(160, 90))
            {
                using (Graphics gr = Graphics.FromImage(bmp)) gr.Clear(Color.Black);
                check("blank desktop is seen", Share(bmp, Color.Black) == 1);
                using (Graphics gr = Graphics.FromImage(bmp)) gr.FillRectangle(Brushes.DarkOrange, 0, 0, 160, 45);
                check("a picture is not blank", Math.Abs(Share(bmp, Color.Black) - 0.5) < 0.01);
            }
            log.AppendLine(fail == 0 ? "ALL PASSED" : fail + " FAILED");
            if (report != null) File.WriteAllText(report, log.ToString()); else Console.Write(log.ToString());   // a windowed program has no console of its own
            return fail == 0 ? 0 : 1;
        }

        // ------------------------------------------------------------------ interop
        [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
        [StructLayout(LayoutKind.Sequential)] struct APPBARDATA { public int cb; public IntPtr hwnd; public int msg, edge; public RECT rc; public IntPtr lparam; }
        static void Send(IntPtr h, uint m, int w, IntPtr l) { IntPtr res; SendMessageTimeout(h, m, new IntPtr(w), l, 2, 3000, out res); }
        [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr c);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string cls, string name);
        [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
        [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr h);
        [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int ht, uint f);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint f, uint ms, out IntPtr res);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool SystemParametersInfo(uint a, uint n, StringBuilder s, uint f);
        [DllImport("user32.dll")] static extern int GetSysColor(int i);
        [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr h);
        [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr h, IntPtr dc);
        [DllImport("gdi32.dll")] static extern int SetStretchBltMode(IntPtr dc, int m);
        [DllImport("gdi32.dll")] static extern bool StretchBlt(IntPtr d, int x, int y, int w, int h, IntPtr s, int sx, int sy, int sw, int sh, uint rop);
        [DllImport("shell32.dll")] static extern IntPtr SHAppBarMessage(uint m, ref APPBARDATA d);
    }
}
'@
function Set-WakeFix([bool]$on) {
    $task = "Roomfill Desktop"; $exe = Join-Path $Root "RoomfillDesk.exe"
    Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
    Get-Process RoomfillDesk -ErrorAction SilentlyContinue | Stop-Process -Force
    if (-not $on) {
        Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
        if (Test-Path $Conf) { Write-Conf @{ wakefix = "0" } }
        Start-Sleep -Milliseconds 300; Remove-Item $exe, (Join-Path $Root "Desk.cs") -Force -ErrorAction SilentlyContinue
        return "desktop fix off"
    }
    if (-not (Test-Path $Conf)) { throw "not installed" }
    $csc = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    $src = Join-Path $Root "Desk.cs"
    [IO.File]::WriteAllText($src, $DeskCs, [Text.Encoding]::UTF8)
    Start-Sleep -Milliseconds 300
    $r = Invoke-Native $csc @("/nologo", "/optimize", "/target:winexe", "/out:$exe", "/r:System.Windows.Forms.dll", "/r:System.Drawing.dll", $src)
    if ($r.Code -ne 0) { throw "desktop fix build failed: $($r.Out | Select-Object -Last 3)" }
    Write-Conf @{ wakefix = "1" }
    $act = New-ScheduledTaskAction -Execute $exe
    $trg = @((New-ScheduledTaskTrigger -AtLogOn), (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1)))      # as for the AI task
    $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
    $users = (New-Object Security.Principal.SecurityIdentifier "S-1-5-32-545").Translate([Security.Principal.NTAccount]).Value
    $pri = New-ScheduledTaskPrincipal -GroupId $users -RunLevel Limited     # in the signed-in user's session
    Register-ScheduledTask -TaskName $task -Action $act -Trigger $trg -Settings $set -Principal $pri -Force | Out-Null
    Start-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
    "desktop fix on (wallpaper and taskbar width, after the TV reconnects)"
}
if ($Command -eq "wakefix") { $m = Set-WakeFix ($Value -eq "on"); if ($Quiet) { return $m }; Say ("Roomfill: " + $m) Green; return }

# ------------------------------------------------------------------------------------------ companion setup (admin)
if ($Command -eq "setup-companion") {
    Step "Setting up Roomfill companion LAN access (port $Port)"
    if ($Port -lt 1 -or $Port -gt 65535) { throw "invalid port: $Port" }
    $url = "http://+:$Port/"
    $userName = $null
    try { $userName = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName } catch { }
    if (-not $userName) { $userName = [Security.Principal.WindowsIdentity]::GetCurrent().Name }
    & netsh http delete urlacl "url=$url" 2>&1 | Out-Null
    $ur = Invoke-Native "netsh" @("http", "add", "urlacl", "url=$url", "user=$userName")
    if ($ur.Code -eq 0) { Ok "URL ACL added ($url for $userName)" } else { Warn "URL ACL failed: $($ur.Out | Select-Object -Last 1)" }
    Set-CompanionRule $Port
    Ok "firewall rule added (TCP $Port, local subnet only)"
    # Verify live state
    $aclCheck = (& netsh http show urlacl "url=$url" 2>&1 | Out-String)
    $aclOk = $aclCheck -match [regex]::Escape($url)
    $fwRule = Get-NetFirewallRule -DisplayName "Roomfill Companion" -ErrorAction SilentlyContinue | Select-Object -First 1
    $fwOk = $false
    if ($fwRule -and ($fwRule.Enabled -eq "True" -or $fwRule.Enabled -eq $true)) {
        $pf = $fwRule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
        $fwOk = ($pf -and "$($pf.LocalPort)" -eq "$Port")
    }
    if ($aclOk -and $fwOk) {
        Ok "verified: URL ACL and firewall rule active"
        exit 0
    }
    Warn "verification failed (aclOk=$aclOk, fwOk=$fwOk)"
    exit 1
}

# ------------------------------------------------------------------------------------------ uninstall
if ($Command -eq "uninstall") {
    Step "Uninstalling Roomfill"
    foreach ($t in "Roomfill Care", "Roomfill Keeper", "Roomfill AI", "Roomfill Desktop") { Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue; Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue }
    Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match 'roomfill_ai\.py|RoomfillKeeper\.exe|RoomfillDesk\.exe|RoomfillDash\.exe' -and $_.ProcessId -ne $PID } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    # "Start with Windows" and the window's place, for whoever is signed in (this may run as another administrator)
    foreach ($h in Get-ChildItem Registry::HKEY_USERS -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'S-1-5-21-[\d-]+$' }) {
        $run = "Registry::$($h.Name)\Software\Microsoft\Windows\CurrentVersion\Run"; $v = (Get-ItemProperty $run -Name Roomfill -ErrorAction SilentlyContinue).Roomfill
        if ($v -and $v -like "*RoomfillDash.exe*") { Remove-ItemProperty $run -Name Roomfill -ErrorAction SilentlyContinue }
        Remove-Item "Registry::$($h.Name)\Software\Roomfill" -Recurse -Force -ErrorAction SilentlyContinue
    }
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
    Remove-Item (Join-Path $env:LOCALAPPDATA "Roomfill\phone.key") -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $Desktop "Roomfill*.cmd"), (Join-Path $Desktop "Roomfill.lnk") -Force -ErrorAction SilentlyContinue
    Ok "removed (Equalizer APO $(if ($RemoveEqualizerAPO) { 'removed too' } else { 'kept' }))"
    return
}

# ------------------------------------------------------------------------------------------ install / repair
Step "Roomfill $Version"
$again = Test-Path (Join-Path $Data "version.txt")           # a repair or update: keep what the user chose
$modeBefore = Get-RoomfillMode; $suspended = Test-Suspended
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
Write-Conf $(if ($again -and -not $PSBoundParameters.ContainsKey("Layout")) { @{ device = $name } } else { @{ device = $name; layout = $Layout } })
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

Step "4/7 Keeper (hooks the output, restores 7.1/5.1 when the bar powers on) and window"
$csc = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path $csc)) { throw ".NET Framework 4 compiler not found: $csc" }
$ks = Join-Path $Root "Keeper.cs"; $kexe = Join-Path $Root "RoomfillKeeper.exe"
[IO.File]::WriteAllText($ks, $KeeperCs, [Text.Encoding]::UTF8)
$built = Join-Path $Root "build"; New-Item -ItemType Directory -Force $built | Out-Null      # built aside, so a failed build leaves the running one alone
$r = Invoke-Native $csc @("/nologo", "/optimize", "/target:exe", "/out:$built\RoomfillKeeper.exe", "/r:System.ServiceProcess.dll", $ks)
if ($r.Code -ne 0) { throw "keeper build failed:`n$($r.Out -join "`n")" }
Stop-ScheduledTask -TaskName "Roomfill Keeper" -ErrorAction SilentlyContinue
Get-Process RoomfillKeeper -ErrorAction SilentlyContinue | Stop-Process -Force
Set-Program "$built\RoomfillKeeper.exe" $kexe
$act = New-ScheduledTaskAction -Execute $kexe
# the task's own "restart on failure" only covers a failed start, not a crash: the second trigger looks every minute
# and does nothing while the keeper runs (IgnoreNew)
$trg = @((New-ScheduledTaskTrigger -AtStartup), (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1)))
$set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew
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
if ($suspended) { Disable-ScheduledTask -TaskName "Roomfill Keeper" | Out-Null; Ok "keeper installed, not started: Roomfill is suspended" }
else { Start-ScheduledTask -TaskName "Roomfill Keeper"; Ok "keeper running as SYSTEM" }
Set-CareTask; Ok "care task: heals and updates (Roomfill.ps1 updates off keeps the healing only)"
$dexe = Join-Path $Root "RoomfillDash.exe"; $dnew = "$built\RoomfillDash.exe"
foreach ($f in $DashSrc.Keys) { [IO.File]::WriteAllText((Join-Path $Root $f), $DashSrc[$f], [Text.Encoding]::UTF8) }
[IO.File]::WriteAllText((Join-Path $Root "app.manifest"), $DashManifest, [Text.Encoding]::UTF8)
Remove-Item (Join-Path $Root "Mouse.cs") -Force -ErrorAction SilentlyContinue      # of the console dashboard, up to 0.4.0
$da = @("/nologo", "/optimize", "/target:winexe", "/out:$dnew", "/win32manifest:$(Join-Path $Root 'app.manifest')", "/r:System.Core.dll", "/r:System.Drawing.dll", "/r:System.Windows.Forms.dll") + @($DashSrc.Keys | ForEach-Object { Join-Path $Root $_ })
$r = Invoke-Native $csc $da
if ($r.Code -eq 0) {
    # the program draws its own icon: build it, let it write the .ico, build it again with that
    $ico = Join-Path $Root "Roomfill.ico"; Remove-Item $ico -Force -ErrorAction SilentlyContinue
    try { $null = (Start-Process $dnew -ArgumentList "--write-icon", "`"$ico`"" -PassThru -WindowStyle Hidden).WaitForExit(20000) } catch { }
    if (Test-Path $ico) { $r2 = Invoke-Native $csc ($da + "/win32icon:$ico"); if ($r2.Code -ne 0) { $r = Invoke-Native $csc $da } }
}
if ($r.Code -eq 0) { Set-Program $dnew $dexe; Ok "window built (RoomfillDash.exe)" } else { Warn "window build failed: $($r.Out | Select-Object -Last 3)" }
$wp = Get-CompanionPort
$url = "http://+:$wp/"
$userName = $null
try { $userName = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName } catch { }
if (-not $userName) { $userName = [Security.Principal.WindowsIdentity]::GetCurrent().Name }
& netsh http delete urlacl "url=$url" 2>&1 | Out-Null
$ur = Invoke-Native "netsh" @("http", "add", "urlacl", "url=$url", "user=$userName")
if ($ur.Code -eq 0) { Ok "companion URL ACL added ($url for $userName)" } else { Warn "companion URL ACL failed: $($ur.Out | Select-Object -Last 1)" }
try { Set-CompanionRule ([int]$wp); Ok "companion firewall rule added (TCP $wp, local subnet only)" } catch { Warn "companion firewall rule failed: $_" }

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
        $trg = @((New-ScheduledTaskTrigger -AtLogOn), (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1)))      # back within a minute after a crash, like the keeper
        $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 5 -MultipleInstances IgnoreNew
        $users = (New-Object Security.Principal.SecurityIdentifier "S-1-5-32-545").Translate([Security.Principal.NTAccount]).Value
        $pri = New-ScheduledTaskPrincipal -GroupId $users -RunLevel Limited     # any signed-in user, in their session
        Register-ScheduledTask -TaskName "Roomfill AI" -Action $act -Trigger $trg -Settings $set -Principal $pri -Force | Out-Null
        if ($suspended) { Disable-ScheduledTask -TaskName "Roomfill AI" | Out-Null } else { Start-ScheduledTask -TaskName "Roomfill AI" -ErrorAction SilentlyContinue }
        $aiOk = $true; Ok "AI sidecar installed (task 'Roomfill AI', at sign-in)"
    } catch {
        Warn "AI not available ($_): plain upmix only"
        Unregister-ScheduledTask -TaskName "Roomfill AI" -Confirm:$false -ErrorAction SilentlyContinue
    }
}

Step "6/7 Mode"
$target = if ($suspended) { "off" } elseif ($Mode) { $Mode } elseif ($again -and $modeBefore -in "off", "dsp") { $modeBefore } elseif ($aiOk) { "ai" } else { "dsp" }
if ($target -eq "ai" -and -not $aiOk) { $target = "dsp" }
$applied = Set-RoomfillMode $target
Ok "mode $applied"

Step "7/7 Extras"
$dashExe = Join-Path $Root "RoomfillDash.exe"
if (-not $NoDesktop -and (Test-Path $dashExe)) {
    $lnk = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $Desktop "Roomfill.lnk"))
    $lnk.TargetPath = $dashExe; $lnk.WorkingDirectory = $Root; $lnk.Description = "Roomfill surround"; $lnk.IconLocation = "$dashExe,0"
    $lnk.Save()
    # up to 0.3.0 the desktop had these as well; the window does what the toggle did
    foreach ($old in "Roomfill.cmd", "Roomfill toggle.cmd", "Roomfill status.cmd", "Roomfill VLC passthrough.cmd") { Remove-Item (Join-Path $Desktop $old) -Force -ErrorAction SilentlyContinue }
    Ok "desktop: Roomfill (the window; closing it leaves its icon in the notification area)"
}
$vlc = @("${env:ProgramFiles}\VideoLAN\VLC\vlc.exe", "${env:ProgramFiles(x86)}\VideoLAN\VLC\vlc.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
if ($vlc) {
    $cmd = "@echo off`r`nrem VLC with HDMI bitstream passthrough (Dolby Digital+, TrueHD/Atmos, DTS-HD): the receiver decodes it.`r`nrem Holds the output exclusively while open; normal VLC keeps shared 5.1/7.1.`r`nstart `"`" `"$vlc`" --no-one-instance --aout=mmdevice --mmdevice-passthrough=2 %*`r`n"
    [IO.File]::WriteAllText((Join-Path $Root "VLC passthrough.cmd"), $cmd, [Text.Encoding]::ASCII)
    Ok "VLC passthrough.cmd in $Root (drop a file on it)"
}
if ($WakeFix -or (Get-ConfValue "wakefix" "0") -eq "1") { try { Ok (Set-WakeFix $true) } catch { Warn "$_" } }
if ($suspended) { Disable-ScheduledTask -TaskName "Roomfill Desktop" -ErrorAction SilentlyContinue | Out-Null; Stop-Parts; Warn "Roomfill is still suspended: 'Roomfill.ps1 resume' or Resume in its window brings it back" }
if ($Atmos) {
    $wg = Get-Command winget -ErrorAction SilentlyContinue
    if ($wg) {
        & winget install --id 9N0866FS04W8 --source msstore --accept-package-agreements --accept-source-agreements --disable-interactivity | Out-Null
        if ($LASTEXITCODE -eq 0) { Ok "Dolby Access installed: open it once and choose 'Dolby Atmos for home theater' (free with an Atmos receiver)"; Start-Process "ms-settings:sound" }
        else { Warn "Dolby Access install failed (winget exit $LASTEXITCODE): Microsoft Store missing?" }
    } else { Warn "winget not found: install Dolby Access from the Microsoft Store for Atmos" }
}
Show-Status
Say "`nDone. 'Roomfill' on the desktop opens the window; its icon in the notification area switches modes too. Run 'Roomfill.ps1 repair' any time." Green
