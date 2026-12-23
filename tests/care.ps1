# Suspend, healing and updates, without an installation: takes the functions out of Roomfill.ps1 and runs them on made-up
# folders and machines. Windows PowerShell 5.1, no admin.   powershell -ExecutionPolicy Bypass -File tests\care.ps1
param([string]$Script = (Join-Path $PSScriptRoot "..\Roomfill.ps1"))
$ErrorActionPreference = "Stop"
$ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path $Script).Path, [ref]$null, [ref]$null)
foreach ($f in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) { . ([scriptblock]::Create($f.Extent.Text)) }
$fail = 0; function Check($n, $ok) { if ($ok) { "PASS  $n" } else { "FAIL  $n"; $script:fail++ } }

$T = Join-Path ([IO.Path]::GetTempPath()) ("rfcare" + [guid]::NewGuid().ToString("N"))
$Root = Join-Path $T "root"; $Data = Join-Path $T "data"; $UpDir = Join-Path $Root "update"; $Conf = Join-Path $Data "keeper.conf"; $Desktop = $T; $Source = ""; $Quiet = $true; $Now = $false; $Version = "0.4.0"
$Tasks = "a", "b"; New-Item -ItemType Directory $Root, $Data, (Join-Path $T "new") | Out-Null
try {
    Check "versions compare as numbers" ((Test-Newer "v0.10.0" "0.9.9") -and -not (Test-Newer "0.4.0" "0.4.0") -and -not (Test-Newer "0.3.0" "0.4.0") -and -not (Test-Newer "junk" "0.4.0") -and -not (Test-Newer "" "0.4.0"))
    $well = @{ Suspended = $false; Mode = "ai"; WakeFix = $true; HasAi = $true; Missing = @(); Keeper = "Running"; Ai = "Running"; Desk = "Running" }
    function With($h) { $m = $well.Clone(); foreach ($k in $h.Keys) { $m[$k] = $h[$k] }; (@(Get-Ailments $m) -join "; ") }
    Check "a healthy one is left alone" ((With @{}) -eq "")
    Check "suspended on purpose is left alone, whatever is off" ((With @{ Suspended = $true; Keeper = "Disabled"; Ai = "Disabled"; Desk = "Disabled"; Missing = @("x") }) -eq "")
    Check "switched-off tasks come back" ((With @{ Keeper = "Disabled"; Ai = "Disabled"; Desk = "Disabled" }) -eq "enable Roomfill Keeper; enable Roomfill AI; enable Roomfill Desktop")
    Check "a stopped keeper is started" ((With @{ Keeper = "Ready" }) -eq "start Roomfill Keeper")
    Check "the AI stays off when it isn't used" ((With @{ Mode = "dsp"; Ai = "Disabled" }) -eq "")
    Check "missing files or tasks: one repair" ((With @{ Missing = @("x"); Ai = "" }) -eq "repair" -and (With @{ Keeper = "" }) -eq "repair" -and (With @{ Ai = "" }) -eq "repair" -and (With @{ HasAi = $false; Mode = "dsp"; Ai = "" }) -eq "")

    Check "a lost firewall rule is put back, but not while suspended" ((With @{ Rule = "missing" }) -eq "firewall rule: missing" -and (With @{ Rule = "missing"; Suspended = $true }) -eq "" -and (With @{ Rule = "missing"; Keeper = "" }) -eq "repair")

    # updates, from a folder instead of GitHub
    $good = "`$Version = `"0.5.0`"`r`n" + ("# filler`r`n" * 12000); $Source = Join-Path $T "new"; $src = Join-Path $Source "Roomfill.ps1"
    [IO.File]::WriteAllText($src, $good)
    Check "a newer release is staged" ((Find-Update) -and (Get-UpdateState).state -eq "ready" -and (Get-UpdateState).version -eq "0.5.0" -and (Test-Path (Join-Path $UpDir "Roomfill.ps1")))
    Set-UpdateState @{ bad = "0.5.0" }
    Check "one that failed here is not tried again by itself" (-not (Find-Update) -and (Get-UpdateState).state -eq "failed" -and -not (Test-Path (Join-Path $UpDir "Roomfill.ps1")))
    Set-UpdateState @{ bad = "" }
    [IO.File]::WriteAllText($src, $good.Substring(0, 50000)); $short = Find-Update
    [IO.File]::WriteAllText($src, $good + "function {"); $broken = Find-Update
    Check "half a file or one that doesn't parse is refused" (-not $short -and -not $broken -and -not (Test-Path (Join-Path $UpDir "Roomfill.ps1")) -and -not (Get-ChildItem $UpDir -Filter "*.download*"))
    [IO.File]::WriteAllText($src, $good.Replace("0.5.0", "0.4.0"))
    Check "the same version is no update" (-not (Find-Update) -and (Get-UpdateState).state -eq "current")

    # installing: the repair and the health check are played here
    [IO.File]::WriteAllText((Join-Path $Root "Roomfill.ps1"), "old"); [IO.File]::WriteAllText($src, $good)
    $script:ran = @(); $script:health = @{ "0.5.0" = ""; "0.4.0" = "" }
    function Get-EqDir { $null }
    function Invoke-Repair($s, $from) { $script:ran += $s; 0 }
    function Test-Healthy($v) { $script:health[$v] }
    $null = Find-Update; $said = Install-Update
    Check "a good update installs once and is done" ($said -eq "0.5.0 installed" -and $ran.Count -eq 1 -and (Get-UpdateState).state -eq "current" -and -not (Test-Path (Join-Path $UpDir "Roomfill.ps1")))
    $script:ran = @(); $script:health["0.5.0"] = "the keeper does not run"; $null = Find-Update; $said = Install-Update
    Check "one that doesn't come up is undone and remembered" ($said -match "back on 0.4.0" -and $ran.Count -eq 2 -and $ran[1] -like "*previous*Roomfill.ps1" -and (Get-UpdateState).bad -eq "0.5.0" -and (Get-UpdateState).state -eq "failed")

    # swapping a program that is running
    $exe = Join-Path $T "prog.exe"; Copy-Item "$env:WINDIR\System32\ping.exe" $exe; $p = Start-Process $exe "-n 30 127.0.0.1" -WindowStyle Hidden -PassThru; Start-Sleep 1
    $n = Join-Path $T "n.exe"; Copy-Item "$env:WINDIR\System32\whoami.exe" $n; Set-Program $n $exe
    Check "a running program is replaced and keeps running" (-not $p.HasExited -and (Get-FileHash $exe).Hash -eq (Get-FileHash "$env:WINDIR\System32\whoami.exe").Hash)
    Stop-Process -Id $p.Id -Force; $p.WaitForExit(); Start-Sleep 1
    Copy-Item "$env:WINDIR\System32\ping.exe" $n; Set-Program $n $exe
    Check "its old copy is cleaned up the next time" (@(Get-ChildItem "$exe.old*").Count -eq 0)

    # the settings file keeps what it doesn't know
    [IO.File]::WriteAllText($Conf, "device=TV`r`nlayout=stereo`r`nsuspended=1`r`nresume_mode=dsp`r`n")
    Check "suspend is read from the settings" (Test-Suspended)
    Write-Conf @{ device = "TV" }; $c = Get-Content $Conf
    Check "a repair keeps layout and suspend" ($c -contains "layout=stereo" -and $c -contains "suspended=1" -and $c -contains "resume_mode=dsp")
    $no = $false; try { $null = Switch-Mode "ai" } catch { $no = "$_" -match "resume" }
    Check "no mode change while suspended" $no
} finally { Remove-Item $T -Recurse -Force -ErrorAction SilentlyContinue }
if ($fail) { "$fail FAILED"; exit 1 } else { "ALL PASSED" }
