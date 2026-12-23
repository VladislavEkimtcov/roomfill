# Roomfill

One PowerShell script that gives a Windows PC proper surround on an HDMI soundbar or AV receiver, and keeps it that way.

- **Real 5.1 / 7.1 passes through untouched.** VLC, games and discs get the layout they ask for, bit for bit (unless you switch on night mode or voices). It stays that way when a film plays only its front left and right for a while: up to 30 s, or until everything goes silent.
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

The first run installs. Updates install by themselves when nothing is playing (see [Healing and updates](#healing-and-updates)).

It picks your HDMI/S-PDIF output by itself; with several connected, pass `-Device "<name as in Sound settings>"`. Options:

| | |
|---|---|
| `-Layout auto\|7.1\|5.1` | `auto` (default) = 7.1 if the sink accepts 8-channel PCM, else 5.1 |
| `-NoAI` | skip Python and the models; plain DSP upmix |
| `-Atmos` | also install Dolby Access (Microsoft Store, free for Atmos receivers) for *Dolby Atmos for home theater*. That's Windows spatial sound sent to the receiver as Dolby MAT, height channels included. One click in Dolby Access after install. |
| `-Mode ai\|dsp\|off` | start in this mode (default `ai` if the AI installed, else `dsp`) |
| `-NoDesktop` | no desktop shortcut |
| `-WakeFix` | after the TV reconnects, redraw a blank wallpaper and put the taskbar back to its width (also `Roomfill.ps1 wakefix on\|off` later). Off by default. |

Afterwards, running it (or **Roomfill** on the desktop) opens a live dashboard, `RoomfillDash.exe`. No admin is needed. It redraws 4 times a second and costs about 3% of one CPU core. This frame was captured on the developer's PC with a test signal:

```
╭ ROOMFILL 0.3.0 ─────────────────────────────────────────────────────────────────────── ● LIVE  09:46:50 ╮
│  MODE  ► SURROUND UPMIX  + AI     ○ original stereo                         layout auto -> 5.1 (0x60F) │
╰─────────────────────────────────────────────────────────────────────────────────────────────────────────╯
 APPS ──────────► WINDOWS MIX ───► EQUALIZER APO ─► ROOMFILL ──────► AI ASSIST ─────► TV / BAR
 ● silent         ● 5.1 48 kHz     ● hooked         ● UPMIX          ● ACTIVE         ● on
 UPMIXING  stereo -> 6 ch, AI steering dialogue to the centre.

── LEVELS ──────────────── dBFS, from the plugin    ── UPMIX ───────────────────────────── limiter -0.4 dB
  in  L   ██████████░░░░┃░░░░░░░░░░░  -36.9           width       ██░░░░░░░░ corr  0.78 ▆▆▆▆▆▆▇▇▇▇█████
      R   ██████████░░░░┃░░░░░░░░░░░  -37.7           to centre   ████░░░░░░        37% ▓▓▓▓▓▓▓▓▓▓▓▓▓▒▒
  out FL  ███████░░░░┃░░░░░░░░░░░░░░  -44.5           to rears    ██░░░░░░░░        15% ░░░░░░░░░░░░░░░
      FR  ███████░░░░┃░░░░░░░░░░░░░░  -44.5           dials       centre 0.89  rears 0.81  lock 0.90
      C   █████████░░░░░┃░░░░░░░░░░░  -38.5           by scene           -0.01        +0.01        0.00
      LFE ░░░░░░░░░░░░░░░░░░░░░░░░░░   -inf           upmixed     0m 33s so far, 100% wet
      SL  █████░░░░┃░░░░░░░░░░░░░░░░  -49.0
      SR  █████░░░░┃░░░░░░░░░░░░░░░░  -49.6         ── AI ──────────────────────── DeepFilterNet3 + YAMNet
                                                      state       ● ACTIVE  on GPU (DirectML)
── SOURCES ──────────────────────────────────────     dialogue    █░░░░░░░░░        10% ▒▒▒░░░░░░░░░░░░
  no app has audio open                               inference    13.8 ms w 0.95 age  0 ▃▃▄▃▄▄▃▃▃▃▄▃▄▄▃
                                                      scene       speech ░░░░░░ 0.03 music  ░░░░░░ 0.01
                                                                  crowd  ░░░░░░ 0.00 nature ░░░░░░ 0.07

── RESOURCES ──────────────────────────────────────────────────────────────────────────────────────────────
  AI process  CPU  8.6%   RAM   95 MB   GPU time 37.3%      audio engine CPU asleep
  this PC     CPU   22% ▂▃▃▃▃▂▂▂▂▂▂▂▂▂▂▂   GPU  28% ▃▃▃▃▃▄▄▄▄▃▃▃▃▃▃▃   VRAM 1.1/2.0 GB   39 C
  yield guard armed: backs off above 85% CPU / 75% GPU, or for games, unless VLC plays

── EVENTS ─────────────────────────────────────────────────────────────────────────────────────────────────
  09:46:23  TV format -> 5.1 (0x60F) 48000 Hz
───────────────────────────────────────────────────────────────────────────────────────────────────────────
 MODES  [1] surround upmix  [2] original stereo  [Space] switch  [A] AI on/off  [N] night  [V] voices
 TOOLS  [L] output stereo   [O] send Windows to TV   [E] tuning   [G] logs   [Q] quit
 CARE   [R] repair   [S] suspend   up to date






```

- **Signal path:** apps → Windows mix → Equalizer APO → Roomfill → AI → TV, with each stage's state. The line under it explains what is happening, or why something is **halted** or **stopped**:
  - **paused**: Windows is playing to Bluetooth headphones instead of the TV. Roomfill leaves other outputs alone, the AI rests, and both carry on when the TV is the output again (`O` sends it back);
  - the TV is off (shown as **TV OFF** when the TV itself says so, through TV Scenes; surround comes back when it wakes);
  - the output is stereo, by your layout or because eARC is renegotiating;
  - an app holds the device exclusively (bitstream);
  - the AI is paused because a game is running.
- **Levels:** input L/R and every output channel in dBFS, with peak ticks. They come from the plugin; Windows' own peak meters are used when the plugin isn't running.
- **Sources:** which apps are playing, and on which output.
- **Upmix:** stereo width (L/R correlation), how much goes to the centre and to the rears, the dials after the scene shifts, and the limiter.
- **AI:** state, GPU or CPU, inference time, how much dialogue it hears, and the scene scores.
- **Resources:** the AI process's CPU, RAM and GPU time; the PC's CPU, GPU, VRAM and temperature; and the yield guard.
- **Events:** the last few changes, such as mode switches, the AI yielding, scene changes, apps starting, or the output changing.

**Night mode and voices (`[N]`, `[V]`, or the phone's Modes tab; both off by default):** night mode holds back whatever is much louder than the dialogue, so an explosion comes down by 10 dB or more while the talking stays where it is. Voices lifts dialogue 3 or 6 dB relative to everything else without making the total louder. In stereo, voices needs the AI, which finds the speech; for real 5.1/7.1 the centre channel stands in for it, so both also work on films that otherwise pass through untouched. Neither works in original stereo mode, where the plugin isn't loaded.

**Blind A/B test (`[B]`, or the A/B tab on the phone):** play something in stereo and find out whether you really prefer the original, the upmix, or the upmix with AI. Roomfill first makes them equally loud on what is playing (about 20 seconds), then hides two of them behind A and B, nine times. Neither screen shows which is which until the end, when you get the votes per pair and whether they could be chance. Votes are kept in `C:\ProgramData\Roomfill\ab.csv`. Your mode comes back when the test ends; if the dashboard was killed, it comes back at the next start.

Every `[key] label` is also a button: click it. To mark text, use the window's menu (Edit, Mark).

`1` / `2` / `Space` switch between the two modes. **Surround upmix** spreads stereo over 5.1/7.1, with the AI if it's installed; **original stereo** plays on front left/right only. `A` keeps the upmix and turns the AI on or off. `L` flips the output to stereo (for example, headphones gaming) and back. `O` makes the TV the Windows output. `E` opens the tuning, `G` the logs, `R` runs a repair. The same things work as commands:

```powershell
Roomfill.ps1 dashboard -Once # one frame as plain text, for logs or ssh
Roomfill.ps1 status          # plain text: what is running, what the sink accepts, current scene
Roomfill.ps1 ai | dsp | off  # AI upmix / plain upmix / no upmix (real surround always passes)
Roomfill.ps1 toggle          # off <-> ai   (Space in the dashboard)
Roomfill.ps1 night on | off  # tame loud effects
Roomfill.ps1 boost 0 | 3 | 6 # voices, dB over the rest
Roomfill.ps1 stereo          # e.g. for headphones gaming; "surround" goes back
Roomfill.ps1 suspend | resume        # everything off on purpose, and back
Roomfill.ps1 update [-Now]           # look for a release; install when quiet, or at once
Roomfill.ps1 updates on | off        # look by itself (default on)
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
| `Boost` | voices over the rest: 1 = 6 dB (`[V]` sets it) | 0 |
| `Night` | night mode strength (`[N]` sets 0 or 1) | 0 |

Up to 0.3.0, `DialogLock`, `RearDelay` and `Sharpness` never reached the plugin and always ran at their defaults (it reports parameter names cut to 8 characters and Equalizer APO didn't match them). They work now, so check those lines if you changed them.

## Phone

**P** shows a code for the phone page: status, modes, speaker test, A/B, room check. It works in any browser, except that browsers keep the microphone from plain `http://` pages. The small [Android app](android/README.md) shows the same page with the microphone and stays paired. After pairing, the page starts together with the dashboard; `companion=off` in `C:\ProgramData\Roomfill\keeper.conf` stops that.

## Seats

Each place you sit gets its own correction: how much quieter and later each speaker plays, so all of them reach you together and balanced. It covers the PC's surround sound only, not the TV's own apps.

- **Measure:** phone, Room check tab: name the seat, put the phone where your head goes, run the level probe, then the sweep.
- **Switch:** one tap on the Status tab, or `C` in the dashboard (off, then each seat in turn). The map shows what is done to each speaker.
- **The rules:** speakers are only ever turned down. The nearer or louder ones wait for and come down to the others; the sub follows the front speakers. If the rears are far too weak, the front comes down 6 dB at most and the page says what is left to do on the bar.
- **Recordings are kept** in `C:\ProgramData\Roomfill\room` and listed in `seats.txt` there. When a new version reads them better, the seats are learned anew by themselves. A repeat that fails leaves the old measurement alone.

## Healing and updates

The task `Roomfill Care` runs as SYSTEM every 15 minutes:

- **Healing:** it starts a keeper that stopped, switches disabled tasks back on, and runs a repair (at most once a day) if files or tasks are missing. It also puts back the firewall rule for the phone page (TCP 47621, local subnet only, on private and public networks alike) if it is lost; a rule you switched off by hand stays off. A repair keeps your mode and layout. `suspend` (or **S**) turns everything off until `resume` (**R**), and healing leaves that alone.
- **Updates:** every 4 hours it asks GitHub which release is the latest: one anonymous request. A newer `Roomfill.ps1` is checked and staged in `C:\Program Files\Roomfill\update`, and installed once nothing has played for 10 seconds, or at once with **U**. An open dashboard restarts itself as the new one. If the new version doesn't come up, the previous one is put back and that release is skipped. `Roomfill.ps1 updates off` stops the looking; healing stays.

What it did is in `C:\Program Files\Roomfill\update\care.log`.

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
| `RoomfillDash.exe` | `C:\Program Files\Roomfill` | The dashboard, compiled on your machine from `src/dash/Dash.cs` like the keeper. It reads the shared memory, Core Audio and the keeper's status. The only thing it changes itself is the Windows default output (`O`); mode and layout changes go through `Roomfill.ps1`. |
| `RoomfillKeeper.exe` | `C:\Program Files\Roomfill` | Compiled on your machine from `src/keeper/Keeper.cs` with the .NET Framework compiler Windows ships. Runs as SYSTEM. Hooks Equalizer APO into every endpoint with your output's name (TVs move between HDMI pins) exactly as DeviceSelector would, so either can undo the other. Sets the layout on device events and every 30 s. |
| `RoomfillDesk.exe` (only with `wakefix on`) | `C:\Program Files\Roomfill` | Compiled on your machine from `src/desk/Desk.cs`. Runs in your session. Windows can leave a black desktop and a wider side taskbar when a TV reconnects; for a minute after a screen change it checks for both and puts them back. Unlock the taskbar and drag it, and it remembers the new width. On Windows 11 only the wallpaper part applies. |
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
- `C:\Program Files\Roomfill\VLC passthrough.cmd` (drop a file on it) sends DD+, TrueHD/Atmos and DTS-HD bitstreams to the receiver untouched. It holds the output exclusively while open.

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
src/dash/        Dash.cs          the dashboard (--once, --selftest: diagnosis checks for mocked situations)
                 Dialogue.cs      the dialogue view ([D]): spectrogram of the input, tinted where the AI hears speech
                 AbTest.cs        the blind A/B test ([B] and the phone's A/B tab)
src/Roomfill.template.ps1         installer/toggle; tools/bundle.py splices the sources in -> Roomfill.ps1
tools/heights/   can this PC reach the height speakers? edid.ps1 (what the sink says), heights.cpp (what Windows and the driver do); not in the release
tests/           test material and checks (speech mix with ground truth, masks, provider parity, yield, scenes)
```

`src\plugin\build.cmd && src\plugin\build\test_host.exe src\plugin\build\Roomfill.dll` runs the offline suite: FFT, bit-exact passthrough, upmix shares, power, limiter, night mode and dialogue boost, NaN, block sizes, determinism, 7.1, DLL ABI. To try an unreleased plugin without installing it, put it next to the script as `Roomfill.staged.dll`; mode changes made with that script use it. A release is built like this:

1. Build the DLL.
2. `python3 tools/bundle.py <version> <dll sha256>`.
3. Attach `Roomfill.ps1`, `Roomfill.dll`, `yamnet.onnx`, `yamnet_class_map.csv` and `SHA256SUMS`.

Licenses: Roomfill MIT. Downloaded at install, not bundled: Equalizer APO (GPL-2.0), DeepFilterNet3 (MIT/Apache-2.0), uv (MIT/Apache-2.0), ONNX Runtime (MIT). YAMNet (Apache-2.0, © Google) is redistributed as `yamnet.onnx`, converted with tf2onnx 1.16.1, opset 17. See [THIRD_PARTY.md](THIRD_PARTY.md).
