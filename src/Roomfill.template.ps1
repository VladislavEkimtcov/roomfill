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

  .\Roomfill.ps1                      dashboard once installed (live status + mode keys); otherwise install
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
    [string]$Source = ""          # local folder with release assets (offline install / testing)
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ------------------------------------------------------------------------------------------ pins
$Version = "@@VERSION@@"
$Rel = "https://github.com/VladislavEkimtcov/roomfill/releases/download/v$Version"
$Pins = @{
    EqualizerAPO = @{ Url = "https://sourceforge.net/projects/equalizerapo/files/1.4.2/EqualizerAPO-x64-1.4.2.exe/download"; Sha = "7403BE7427BBE1936A40DDED082829B6E217FC4F5990FEE5CBA501F0AE055AFA"; File = "EqualizerAPO-x64-1.4.2.exe" }
    Plugin       = @{ Url = "$Rel/Roomfill.dll"; Sha = "@@DLL_SHA@@"; File = "Roomfill.dll" }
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
@@SIDECAR@@
'@
$KeeperCs = @'
@@KEEPER@@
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
        foreach ($l in Get-Content $Conf) { if ($l -match '^\s*([a-z]+)\s*=\s*(.*)$') { $kv[$Matches[1]] = $Matches[2].Trim() } }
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
        $mmf = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting("Global\RoomfillUpmix-v2", [IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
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

# ------------------------------------------------------------------------------------------ dashboard
function Read-Shm {
    try {
        $mmf = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting("Global\RoomfillUpmix-v2", [IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
    } catch { return $null }
    try {
        $v = $mmf.CreateViewAccessor(0, 256, [IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
        $now = [Rf.K32]::GetTickCount64()
        $o = [ordered]@{
            Now = $now
            PluginFresh = ($now - $v.ReadUInt64(40)) -lt 2000
            SideFresh = ($now - $v.ReadUInt64(56)) -lt 3000
            TeleFresh = ($now - $v.ReadUInt64(232)) -lt 3000
            Mode = [int]$v.ReadUInt32(28); Channels = [int]$v.ReadUInt32(96)
            NnWeight = $v.ReadSingle(68); InferMs = $v.ReadSingle(72); LimiterDb = $v.ReadSingle(76)
            SidePid = [int]$v.ReadUInt32(80); MaskAge = $v.ReadSingle(84); Hops = $v.ReadUInt64(88)
            SideState = [int]$v.ReadUInt32(64); SceneId = [int]$v.ReadUInt32(164)
            Params = @(0..11 | ForEach-Object { $v.ReadSingle(104 + 4 * $_) })
            Score = @(0..3 | ForEach-Object { $v.ReadSingle(168 + 4 * $_) })
            Applied = @(0..2 | ForEach-Object { $v.ReadSingle(184 + 4 * $_) })
            CpuOther = $v.ReadSingle(196); Gpu = $v.ReadSingle(200); OwnCpu = $v.ReadSingle(204); OwnMb = $v.ReadSingle(208)
            Flags = [int]$v.ReadUInt32(212); Vram = $v.ReadSingle(216); VramTot = $v.ReadSingle(220); Temp = $v.ReadSingle(224); Duty = $v.ReadSingle(228)
            Reason = ""
        }
        $b = New-Object byte[] 16; [void]$v.ReadArray(240, $b, 0, 16)
        $o.Reason = [Text.Encoding]::ASCII.GetString($b).TrimEnd([char]0)
        $v.Dispose()
        [pscustomobject]$o
    } finally { $mmf.Dispose() }
}

$script:Frame = New-Object Collections.Generic.List[object]
$script:Line = New-Object Collections.Generic.List[object]
function W([string]$t, [string]$c = "Gray") { $script:Line.Add(@($t, $c)) }
function NL { $script:Frame.Add($script:Line); $script:Line = New-Object Collections.Generic.List[object] }
function Row([string]$label, [string]$t = "", [string]$c = "Gray") { W ("  {0,-10}" -f $label) DarkGray; if ($t) { W $t $c } }
function Bar([double]$v, [int]$w = 12) {
    $n = [int][Math]::Round([Math]::Max(0, [Math]::Min(1, $v)) * $w)
    ([string][char]0x2588 * $n) + ([string][char]0x2591 * ($w - $n))
}
function Pct([double]$v) { if ($v -lt 0) { "-" } else { "{0:N0}%" -f $v } }
function Dur([double]$s) { $t = [TimeSpan]::FromSeconds($s); if ($t.TotalHours -ge 1) { "{0}h {1:D2}m" -f [int][Math]::Floor($t.TotalHours), $t.Minutes } else { "{0}m {1:D2}s" -f $t.Minutes, $t.Seconds } }

function Get-Slow {
    # things that cost tens of milliseconds: refreshed every few seconds
    $r = [ordered]@{ Output = "keeper not installed"; OutputOk = $false; Hooked = $false; Keeper = "not installed"; Ai = "not installed"; Installed = "" }
    $keeper = Join-Path $Root "RoomfillKeeper.exe"
    if (Test-Path $keeper) {
        $lines = @(& $keeper --status 2>$null)
        $act = $lines | Where-Object { $_ -match '^\[(\w+)\].* active \| ' } | Select-Object -First 1
        if ($act) { $r.Output = ($act -split ' \| ', 2)[1]; $r.OutputOk = $true; $r.Hooked = $act -match '^\[hooked\]' }
        else { $r.Output = "the TV / soundbar is off or unplugged: the keeper waits for it" }
    }
    foreach ($t in @(@("Roomfill Keeper", "Keeper"), @("Roomfill AI", "Ai"))) {
        $task = Get-ScheduledTask -TaskName $t[0] -ErrorAction SilentlyContinue
        if ($task) { $r[$t[1]] = [string]$task.State }
    }
    $vf = Join-Path $Data "version.txt"
    if (Test-Path $vf) { $r.Installed = (Get-Content $vf -TotalCount 1).Trim() }
    [pscustomobject]$r
}

function Get-ProcCpu([string]$name, [hashtable]$prev) {
    # % of the whole machine since the previous call; "-" if the process is not running or not readable
    $p = @(Get-Process $name -ErrorAction SilentlyContinue)
    if (-not $p) { return "not running" }
    try {
        $cpu = ($p | ForEach-Object { $_.TotalProcessorTime.TotalSeconds } | Measure-Object -Sum).Sum
        $t = [Rf.K32]::GetTickCount64() / 1000.0
        $out = "-"
        if ($prev.ContainsKey($name)) {
            $dt = $t - $prev[$name][1]
            if ($dt -gt 0.2) { $out = "{0:N1}%" -f (100.0 * ($cpu - $prev[$name][0]) / $dt / [Environment]::ProcessorCount) }
        }
        $prev[$name] = @($cpu, $t)
        $out
    } catch { "running" }
}

function Build-Frame($slow, $shm, [string]$msg, [hashtable]$prev) {
    $script:Frame.Clear()
    $mode = Get-RoomfillMode
    $layout = Get-ConfValue "layout" "auto"
    $aiInstalled = Test-Path (Join-Path $Data "venv\Scripts\pythonw.exe")
    $upmix = $mode -ne "off"

    W "  ROOMFILL" Cyan; W " $Version" DarkCyan
    if ($slow.Installed -and $slow.Installed -ne $Version) { W "   installed $($slow.Installed): press R to update" Yellow }
    W ("   " + (Get-Date -Format "HH:mm:ss")) DarkGray; NL
    W ("  " + ([string][char]0x2500 * 72)) DarkGray; NL

    Row "MODE"
    $sel = [string][char]0x25CF; $uns = [string][char]0x25CB
    W $(if ($upmix) { "$sel Surround upmix" } else { "$uns Surround upmix" }) $(if ($upmix) { "Green" } else { "DarkGray" })
    W $(if ($upmix) { $(if ($mode -eq "ai") { " (AI)   " } elseif ($mode -eq "dsp") { " (no AI)" } else { " ($mode)" }) } else { "        " }) DarkGreen
    W "     "
    W $(if (-not $upmix) { "$sel Original stereo" } else { "$uns Original stereo" }) $(if (-not $upmix) { "Green" } else { "DarkGray" }); NL
    Row "" "real 5.1/7.1 always passes through untouched; layout: $layout" DarkGray; NL
    NL

    Row "OUTPUT"
    W $slow.Output $(if ($slow.OutputOk) { "White" } else { "Yellow" }); NL
    Row "" ("keeper " + $slow.Keeper + $(if ($slow.OutputOk -and -not $slow.Hooked) { ", output NOT hooked (press R)" } else { "" })) $(if ($slow.Keeper -eq "Running" -and ($slow.Hooked -or -not $slow.OutputOk)) { "DarkGray" } else { "Yellow" }); NL

    Row "UPMIXER"
    $modes = @{ 0 = @("disabled (original stereo)", "DarkGray"); 1 = @("UPMIXING stereo", "Green"); 2 = @("passing real surround through", "Cyan"); 3 = @("idle, nothing playing", "DarkGray"); 4 = @("output is stereo: nothing to upmix into", "Yellow") }
    if ($shm -and $shm.PluginFresh) {
        $m = $modes[$shm.Mode]; if (-not $m) { $m = @("mode $($shm.Mode)", "Gray") }
        W $m[0] $m[1]; W (" -> {0} ch" -f $shm.Channels) White
        W ("   limiter {0:N1} dB" -f $shm.LimiterDb) $(if ($shm.LimiterDb -lt -3) { "Yellow" } else { "DarkGray" })
        W ("   upmixed {0}" -f (Dur ($shm.Hops / 100.0))) DarkGray; NL
        if ($shm.Mode -eq 1) {
            $c = $shm.Params[2] + $shm.Applied[0]; $rr = $shm.Params[3] + $shm.Applied[1]; $d = $shm.Params[4] + $shm.Applied[2]
            Row "" ("centre {0} {1:N2}   rears {2} {3:N2}   dialogue lock {4} {5:N2}" -f (Bar $c 6), $c, (Bar $rr 6), $rr, (Bar $d 6), $d) Gray; NL
        }
    } elseif ($shm) { W "loaded, not processing (nothing has played for a while)" DarkGray; NL }
    else { W $(if ($upmix) { "not loaded yet: it starts with the next sound" } else { "off" }) DarkGray; NL }
    Row "" ("audio engine (audiodg) CPU " + (Get-ProcCpu "audiodg" $prev)) DarkGray; NL
    NL

    Row "AI"
    if (-not $aiInstalled) { W "not installed (plain upmix; reinstall without -NoAI to add it)" DarkGray; NL }
    elseif ($mode -ne "ai") { W "off in this mode" DarkGray; W ("   task " + $slow.Ai) DarkGray; NL }
    elseif (-not $shm) { W ("waiting for sound (task " + $slow.Ai + ")") DarkGray; NL }
    elseif (-not $shm.SideFresh) { W ("sidecar not attached (task " + $slow.Ai + "): press R if this stays") Yellow; NL }
    else {
        $sides = @{ 0 = @("starting", "DarkGray"); 1 = @("ACTIVE", "Green"); 2 = @("YIELDING", "Yellow"); 3 = @("idle", "DarkGray") }
        $st = $sides[$shm.SideState]; W $st[0] $st[1]
        if ($shm.SideState -eq 2 -and $shm.Reason) { W " ($($shm.Reason), VLC idle)" Yellow }
        $dev = if ($shm.Flags -band 8) { "GPU (DirectML)" } else { "CPU" }
        if ($shm.SideState -eq 1) { W ("   dialogue model on $dev, {0:N1} ms, weight {1:N2}" -f $shm.InferMs, $shm.NnWeight) Gray }
        else { W "   dialogue model on $dev" DarkGray }
        NL
        $names = "speech", "music", "crowd", "nature"
        for ($i = 0; $i -lt 4; $i++) {
            $on = ($shm.SceneId -eq $i + 1)
            Row $(if ($i -eq 0) { "SCENE" } else { "" }) ("{0,-7} {1} {2:N2}" -f $names[$i], (Bar $shm.Score[$i] 16), $shm.Score[$i]) $(if ($on) { "White" } else { "DarkGray" })
            if ($on) { W ("  <- C {0:+0.00;-0.00} R {1:+0.00;-0.00} D {2:+0.00;-0.00}" -f $shm.Applied[0], $shm.Applied[1], $shm.Applied[2]) Cyan }
            NL
        }
    }
    NL

    Row "RESOURCES"
    if ($shm -and $shm.TeleFresh) {
        W ("sidecar CPU {0:N1}%  RAM {1:N0} MB  GPU duty {2:N1}%" -f $shm.OwnCpu, $shm.OwnMb, $shm.Duty) Gray; NL
        $g = "PC: other CPU " + (Pct $shm.CpuOther) + "   GPU " + (Pct $shm.Gpu)
        if ($shm.VramTot -gt 0) { $g += ("   VRAM {0:N0}/{1:N0} MB" -f $shm.Vram, $shm.VramTot) }
        if ($shm.Temp -gt 0) { $g += ("   {0:N0} C" -f $shm.Temp) }
        Row "" $g Gray; NL
        $f = @(); if ($shm.Flags -band 1) { $f += "VLC playing (AI never yields)" }; if ($shm.Flags -band 2) { $f += "Steam game" }; if ($shm.Flags -band 4) { $f += "fullscreen app" }
        if ($f) { Row "" ($f -join ", ") DarkCyan; NL }
    } else { W $(if ($mode -eq "ai") { "no telemetry from the sidecar yet" } else { "AI off: nothing running" }) DarkGray; NL }
    NL

    W ("  " + ([string][char]0x2500 * 72)) DarkGray; NL
    W "  [1]" Cyan; W " surround upmix  "; W "[2]" Cyan; W " original stereo  "; W "[Space]" Cyan; W " switch   "; W "[A]" Cyan; W " AI on/off"; NL
    W "  [L]" Cyan; W (" layout " + $(if ($layout -eq "stereo") { "-> surround  " } else { "-> stereo    " })); W "[E]" Cyan; W " tuning  "; W "[G]" Cyan; W " logs  "; W "[R]" Cyan; W " repair  "; W "[Q]" Cyan; W " quit"; NL
    if ($msg) { W "  $msg" Green; NL }
}

function Write-Frame([switch]$Plain) {
    $w = 80
    try { $w = [Math]::Max(40, [Console]::WindowWidth - 1) } catch { }
    if (-not $Plain) { [Console]::SetCursorPosition(0, 0) }
    foreach ($ln in $script:Frame) {
        $len = 0
        foreach ($seg in $ln) {
            $t = $seg[0]; if ($len + $t.Length -gt $w) { $t = $t.Substring(0, [Math]::Max(0, $w - $len)) }
            if ($t) { Write-Host $t -NoNewline -ForegroundColor $seg[1] }
            $len += $t.Length
        }
        if ($Plain) { Write-Host "" } else { Write-Host (" " * [Math]::Max(0, $w - $len)) }
    }
    if (-not $Plain) {
        # wipe whatever a taller previous frame left below
        try { $blank = " " * $w; for ($i = $script:Frame.Count; $i -lt [Math]::Min($script:LastRows, [Console]::WindowHeight - 1); $i++) { Write-Host $blank } } catch { }
        $script:LastRows = $script:Frame.Count
    }
}

function Show-Dashboard {
    $prev = @{}
    $slow = Get-Slow
    $interactive = -not $Once
    if ($interactive) { try { [void][Console]::KeyAvailable; if ([Console]::IsOutputRedirected) { $interactive = $false } } catch { $interactive = $false } }
    if (-not $interactive) {
        [void](Get-ProcCpu "audiodg" $prev); Start-Sleep -Milliseconds 700
        Build-Frame $slow (Read-Shm) "" $prev; Write-Frame -Plain; return
    }
    try { $Host.UI.RawUI.WindowTitle = "Roomfill" } catch { }
    $script:LastRows = 0
    Clear-Host; [Console]::CursorVisible = $false
    $msg = ""; $msgUntil = 0; $nextSlow = [DateTime]::Now.AddSeconds(3)
    try {
        while ($true) {
            if ([DateTime]::Now -gt $nextSlow) { $slow = Get-Slow; $nextSlow = [DateTime]::Now.AddSeconds(3) }
            if ([DateTime]::Now.Ticks -gt $msgUntil) { $msg = "" }
            Build-Frame $slow (Read-Shm) $msg $prev
            Write-Frame
            $deadline = [DateTime]::Now.AddMilliseconds(1000)
            $key = $null
            while ([DateTime]::Now -lt $deadline) {
                if ([Console]::KeyAvailable) { $key = [Console]::ReadKey($true); break }
                Start-Sleep -Milliseconds 50
            }
            if (-not $key) { continue }
            $k = [string]$key.KeyChar
            try {
                $out = switch -regex ($k) {
                    '^[qQ]$' { return }
                    '^1$' { if ((Get-RoomfillMode) -eq "off") { Switch-Mode "ai" } else { "already upmixing" } }
                    '^2$' { Switch-Mode "off" }
                    '^ $' { Switch-Mode "toggle" }
                    '^[aA]$' { $cur = Get-RoomfillMode; if ($cur -eq "ai") { Switch-Mode "dsp" } else { Switch-Mode "ai" } }
                    '^[lL]$' { if ((Get-ConfValue "layout" "auto") -eq "stereo") { Set-Layout "auto" } else { Set-Layout "stereo" } }
                    '^[eE]$' { Start-Process notepad.exe (Join-Path $Data "tuning.txt"); "tuning.txt opened: changes apply on the next mode switch" }
                    '^[gG]$' { Start-Process explorer.exe (Join-Path $Data "logs"); "log folder opened" }
                    '^[rR]$' {
                        $src = if ($PSCommandPath) { $PSCommandPath } else { Join-Path $Root "Roomfill.ps1" }
                        Start-Process powershell.exe -Verb RunAs -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$src`"", "repair")
                        "repair started in an admin window"
                    }
                    default { "" }
                }
                if ($key.Key -eq [ConsoleKey]::Escape) { return }
                if ($out) { $msg = [string]$out; $msgUntil = [DateTime]::Now.AddSeconds(6).Ticks; $nextSlow = [DateTime]::Now.AddSeconds(2) }
            } catch { $msg = "failed: $_"; $msgUntil = [DateTime]::Now.AddSeconds(8).Ticks }
        }
    } finally { [Console]::CursorVisible = $true; Write-Host "" }
}

# ------------------------------------------------------------------------------------------ commands that do not need admin
if (-not $Command) { $Command = if (Test-Path (Join-Path $Root "RoomfillKeeper.exe")) { "dashboard" } else { "install" } }
if ($Command -eq "dashboard") { Show-Dashboard; return }
if ($Command -eq "status") { Show-Status; return }
if ($Command -in "ai", "dsp", "off", "toggle") { Say ("Roomfill: " + (Switch-Mode $Command)) Green; Start-Sleep -Milliseconds 1500; Show-Status; return }
if ($Command -in "surround", "stereo") { Say (Set-Layout $(if ($Command -eq "stereo") { "stereo" } else { "auto" })) Green; Start-Sleep 4; Show-Status; return }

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

Step "4/7 Keeper (hooks the output, restores 7.1/5.1 when the bar powers on)"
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
if (Test-Path "$pdll.new") { Move-Item "$pdll.new" $pdll -Force -ErrorAction SilentlyContinue }
Start-ScheduledTask -TaskName "Roomfill Keeper"
Ok "keeper running as SYSTEM"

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
    [IO.File]::WriteAllText((Join-Path $Desktop "Roomfill.cmd"), "@powershell -NoProfile -ExecutionPolicy Bypass -File `"$ps`" dashboard`r`n", [Text.Encoding]::ASCII)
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
