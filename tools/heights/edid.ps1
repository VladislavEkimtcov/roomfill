# Heights spike: what the TV / soundbar says it can decode (the audio part of its EDID). Reads only.
$names = @{ 1 = "PCM"; 2 = "Dolby Digital"; 7 = "DTS"; 10 = "Dolby Digital Plus"; 11 = "DTS-HD"; 12 = "Dolby TrueHD / MAT" }
foreach ($m in Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorDescriptorMethods) {
    $m.InstanceName
    try { $b = (Invoke-CimMethod -InputObject $m -MethodName WmiGetMonitorRawEEdidV1Block -Arguments @{ BlockId = [byte]1 } -ErrorAction Stop).BlockContent } catch { "  no audio block"; continue }
    if ($b[0] -ne 2) { "  no audio block"; continue }
    for ($i = 4; $i -lt $b[2]; $i += 1 + ($b[$i] -band 31)) {
        if (($b[$i] -shr 5) -ne 1) { continue }
        for ($j = $i + 1; $j -lt $i + ($b[$i] -band 31); $j += 3) {
            $f = ($b[$j] -shr 3) -band 15; $s = "  {0}, {1} channels" -f $(if ($names[$f]) { $names[$f] } else { "format $f" }), (($b[$j] -band 7) + 1)
            if ($f -in 10, 12) { $s += $(if ($b[$j + 2] -band 1) { ", Atmos: YES" } else { ", Atmos: no" }) }
            $s
        }
    }
}
