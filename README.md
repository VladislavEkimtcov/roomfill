# Roomfill

One PowerShell script that gives a Windows PC proper surround on an HDMI soundbar or AV receiver, and keeps it that way.

- **Real 5.1 / 7.1 passes through untouched.** VLC, games and discs get the layout they ask for, bit for bit.
- **Stereo becomes 5.1 or 7.1** inside the Windows audio engine, for every app (browser, Spotify, Steam). The centre comes from in-phase, centre-panned content. The surrounds get the ambience (inter-channel incoherence), delayed for precedence. Power is preserved per bin.
- **AI on the GPU, optional:** works on any DirectX 12 card through DirectML, even a GT 1030.
  - **DeepFilterNet3** marks where dialogue is, frame by frame. Dialogue is pulled into the centre and kept out of the surrounds.
  - **YAMNet** recognises the scene (talk, music, crowd, rain/nature) and shifts the mix to suit: wider surrounds for rain or a stadium, a tighter centre for a talk show, a lighter touch for music.
  - The AI steps aside when the PC is busy, unless VLC is playing. If it stops for any reason, the upmix keeps going without it: never silence, never extra delay.
- **A keeper service** hooks the output and puts it back into the best layout the sink accepts whenever the soundbar powers on: 7.1 if it takes it, else 5.1. While the bar is off it waits, so nothing has to stay powered and nothing has to be clicked.
- **Deterministic:** every download is pinned by SHA-256 and the plugin builds reproducibly (`/Brepro`). Run the script again and it repairs whatever is missing. Uninstall puts back exactly what was there.

## Install

In an elevated or normal PowerShell (it asks for admin):

```powershell
irm https://github.com/VladislavEkimtcov/roomfill/releases/latest/download/Roomfill.ps1 -OutFile Roomfill.ps1
powershell -ExecutionPolicy Bypass -File .\Roomfill.ps1
```

The first run installs. To update later, download the new script and run `.\Roomfill.ps1 repair` (or press **R** in its dashboard).

It picks your HDMI/S-PDIF output by itself; with several connected, pass `-Device "<name as in Sound settings>"`. Options:

| | |
|---|---|
| `-Layout auto\|7.1\|5.1` | `auto` (default) = 7.1 if the sink accepts 8-channel PCM, else 5.1 |
| `-NoAI` | skip Python and the models; plain DSP upmix |
| `-Atmos` | also install Dolby Access (Microsoft Store, free for Atmos receivers) for *Dolby Atmos for home theater*. That's Windows spatial sound sent to the receiver as Dolby MAT, height channels included. One click in Dolby Access after install. |
| `-Mode ai\|dsp\|off` | start in this mode (default `ai` if the AI installed, else `dsp`) |
| `-NoDesktop` | no desktop shortcuts |

Afterwards, running it (or **Roomfill** on the desktop) opens a live dashboard, no admin needed (an example frame, refreshed every second):

```
  ROOMFILL 0.2.0   08:28:51
  ────────────────────────────────────────────────────────────────────────
  MODE      ● Surround upmix (AI)        ○ Original stereo
            real 5.1/7.1 always passes through untouched; layout: auto

  OUTPUT    5.1 (0x60F) 48000 Hz; sink accepts: 5.1, Dolby/DTS bitstream
            keeper Running
  UPMIXER   UPMIXING stereo -> 6 ch   limiter -0.4 dB   upmixed 0m 20s
            centre ████░░ 0.89   rears ████░░ 0.81   dialogue lock ████░░ 0.90
            audio engine (audiodg) CPU 0.4%

  AI        ACTIVE   dialogue model on GPU (DirectML), 13.7 ms, weight 0.95
  SCENE     speech  ███████████░░░░░ 0.71  <- C +0.07 R -0.18 D +0.07
            music   ██░░░░░░░░░░░░░░ 0.12
            crowd   ░░░░░░░░░░░░░░░░ 0.00
            nature  █░░░░░░░░░░░░░░░ 0.05

  RESOURCES sidecar CPU 7.6%  RAM 310 MB  GPU duty 35.6%
            PC: other CPU 28%   GPU 29%   VRAM 1,116/2,048 MB   36 C
  ────────────────────────────────────────────────────────────────────────
  [1] surround upmix  [2] original stereo  [Space] switch   [A] AI on/off
  [L] layout -> stereo    [E] tuning  [G] logs  [R] repair  [Q] quit
```

`1` / `2` / `Space` switch between the two modes: **surround upmix** (stereo spread over 5.1/7.1, with the AI if installed) and **original stereo** (front left/right only). `A` keeps the upmix but turns the AI off or on; `L` flips the output layout to stereo (e.g. headphones gaming) and back. Same things as commands:

```powershell
Roomfill.ps1 dashboard -Once # one frame, for logs or ssh
Roomfill.ps1 status          # plain text: what is running, what the sink accepts, current scene
Roomfill.ps1 ai | dsp | off  # AI upmix / plain upmix / no upmix (real surround always passes)
Roomfill.ps1 toggle          # off <-> ai   (desktop: "Roomfill toggle")
Roomfill.ps1 stereo          # e.g. for headphones gaming; "surround" goes back
Roomfill.ps1 uninstall [-RemoveEqualizerAPO]
```

The script lives in `C:\Program Files\Roomfill\Roomfill.ps1` after install. Tuning is in `C:\ProgramData\Roomfill\tuning.txt` and applies on the next mode switch:

| parameter | what it does | default |
|---|---|---|
| `Center` | how much centred content moves to the centre speaker | 0.9 |
| `Rear` | how much ambience goes to the surrounds | 0.8 |
| `DialogLock` | AI: how hard dialogue is kept out of the surrounds | 0.9 |
| `LFE` | extra sub feed; receivers already bass-manage | 0 |
| `RearDelay` | 0..24 ms surround delay | 0.5 = 12 ms |
| `Sharpness` | higher = only tightly centred content goes to the centre | 0.5 |

## What it installs

```
app audio ─► Windows mixer (6 or 8 ch) ─► Equalizer APO ─► Roomfill.dll ─► HDMI ─► soundbar / receiver
                                                            │  ▲
                                     stereo (shared memory) ▼  │ dialogue mask per bin, scene shifts
                                              roomfill_ai.py: DeepFilterNet3 + YAMNet on DirectML
```

| Piece | Where | Notes |
|---|---|---|
| [Equalizer APO](https://sourceforge.net/projects/equalizerapo/) 1.4.2 | `C:\Program Files\EqualizerAPO` | The audio-engine host (GPL-2.0, downloaded from SourceForge, pinned). Existing Equalizer APO configs are kept: Roomfill adds one marked block to `config.txt`, scoped to your output. |
| `Roomfill.dll` | `EqualizerAPO\VSTPlugins\Roomfill` | VST2, 8 in / 8 out. STFT upmix (960-point vorbis window, 480 hop), 20 ms fixed latency. All state is initialised, non-finite audio is guarded, output limited to −0.3 dBFS. |
| `RoomfillKeeper.exe` | `C:\Program Files\Roomfill` | Compiled on your machine from `src/keeper/Keeper.cs` with the .NET Framework compiler Windows ships. Runs as SYSTEM. Hooks Equalizer APO into every endpoint with your output's name (TVs move between HDMI pins) exactly as DeviceSelector would, so either can undo the other. Sets the layout on device events and every 30 s. |
| AI sidecar | `C:\ProgramData\Roomfill` | Python 3.12 via [uv](https://github.com/astral-sh/uv), pinned packages, [DeepFilterNet3](https://github.com/Rikorose/DeepFilterNet) ONNX (pinned commit) and YAMNet ONNX (release asset, converted from Google's MediaPipe float32 TFLite). Runs at sign-in in your session. |

Fallbacks, in order:

- **Plugin:** the release download, else a source build (when run from a clone with VS Build Tools), else Equalizer APO's own passive matrix upmix.
- **AI:** managed Python, else system Python ≥ 3.10, else no AI.
- **GPU:** DirectML, else one CPU thread.

### The yield rule

Inference pauses, and the plugin fades to plain DSP within about half a second, when the PC is busy **and** VLC has no active audio session. Busy means any of:

- other processes above 85% CPU for 3 of 4 s;
- the GPU above 75%, not counting Roomfill's own share;
- a Steam game running;
- an exclusive-fullscreen D3D app.

It resumes 5 s after the load drops, or at once when VLC plays. With nothing playing, or with real surround playing, the AI does no work at all.

### About 7.1 over HDMI

Windows only offers 7.1 PCM if the sink's EDID advertises 8 channels. Many TVs passing audio to a soundbar over eARC advertise 6. Then:

- `auto` settles on 5.1;
- 7.1 sources are folded to 5.1 by the player;
- `-Atmos` (Dolby Atmos for home theater) is the way to get height channels from Windows;
- the desktop **Roomfill VLC passthrough** shortcut sends DD+, TrueHD/Atmos and DTS-HD bitstreams to the receiver untouched. It holds the output exclusively while open.

## Numbers

Measured on an i5-2400 with a GT 1030:

- **Plugin:** 3.3% of one core.
- **DeepFilterNet3:** 10.7 ms per 40 ms of audio on DirectML (13.4 ms on the CPU).
- **YAMNet:** 6 ms per second of audio.
- **Speech-plus-ambience test mix:**
  - dialogue leaking into the surrounds: 8.0% (DSP only) → 2.0% (AI);
  - centre share during dialogue: 55% → 63%;
  - streaming masks agree with whole-file masks at r = 0.98.

## Develop

```
src/plugin/      roomfill.cpp (+ minimal VST2 ABI, shared-memory layout), test_host.cpp, build.cmd (VS 2022 Build Tools)
src/sidecar/     roomfill_ai.py   (--offline, --scene, --bench, --selftest)
src/keeper/      Keeper.cs        (--status, --once, --unhook)
src/Roomfill.template.ps1         installer/toggle; tools/bundle.py splices the sources in -> Roomfill.ps1
tests/           test material and checks (speech mix with ground truth, masks, provider parity, yield, scenes)
```

`src\plugin\build.cmd && src\plugin\build\test_host.exe src\plugin\build\Roomfill.dll` runs the offline suite: FFT, bit-exact passthrough, upmix shares, power, limiter, NaN, block sizes, determinism, 7.1, DLL ABI. A release is built like this:

1. Build the DLL.
2. `python3 tools/bundle.py <version> <dll sha256>`.
3. Attach `Roomfill.ps1`, `Roomfill.dll`, `yamnet.onnx`, `yamnet_class_map.csv` and `SHA256SUMS`.

Licenses: Roomfill MIT. Downloaded at install, not bundled: Equalizer APO (GPL-2.0), DeepFilterNet3 (MIT/Apache-2.0), uv (MIT/Apache-2.0), ONNX Runtime (MIT). YAMNet (Apache-2.0, © Google) is redistributed as `yamnet.onnx`, converted with tf2onnx 1.16.1, opset 17. See [THIRD_PARTY.md](THIRD_PARTY.md).
