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
@@DASH@@
'@
$DashSrc["Qr.cs"] = @'
@@QR@@
'@
$DashSrc["Web.cs"] = @'
@@WEB@@
'@
$DashSrc["SpeakerTest.cs"] = @'
@@SPEAKERTEST@@
'@
$DashSrc["RoomProbe.cs"] = @'
@@ROOMPROBE@@
'@
$DashSrc["Dialogue.cs"] = @'
@@DIALOGUE@@
'@
$DashSrc["AbTest.cs"] = @'
@@ABTEST@@
'@
$DashSrc["Engine.cs"] = @'
@@ENGINE@@
'@
$DashSrc["Ui.cs"] = @'
@@UI@@
'@
$DashSrc["Pages.cs"] = @'
@@PAGES@@
'@
$DashSrc["Overlay.cs"] = @'
@@OVERLAY@@
'@
$DashSrc["App.cs"] = @'
@@APP@@
'@
$DashSrc["SelfTest.cs"] = @'
@@SELFTEST@@
'@
$DashManifest = @'
@@MANIFEST@@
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
@@DESK@@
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
