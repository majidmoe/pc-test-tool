# PC Test Tool - one-run health check for a used PC (CPU, GPU, VRAM, drives, crash history, overclock signs)
# Windows PowerShell 5.1. Keep this file pure ASCII (PS 5.1 reads BOM-less scripts as ANSI).
# All paths are relative to this script's folder - no drive letters.
param(
    [ValidateSet('', 'Full', 'Quick')][string]$Mode = '',
    [switch]$NoPrompt,
    [switch]$CheckOnly,       # get everything ready and check it, but run no stress test
    [switch]$NoDownload,      # never offer to download missing test programs
    [switch]$SkipElevation
)

$ErrorActionPreference = 'Continue'
$Inv = [Globalization.CultureInfo]::InvariantCulture
$ToolDir = $PSScriptRoot
$KitDir = Split-Path $ToolDir -Parent

# ---------------------------------------------------------------- elevation
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $SkipElevation) {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'))
    if ($Mode) { $argList += @('-Mode', $Mode) }
    if ($NoPrompt) { $argList += '-NoPrompt' }
    if ($NoDownload) { $argList += '-NoDownload' }
    if ($CheckOnly) { $argList += '-CheckOnly' }
    try {
        Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -ErrorAction Stop | Out-Null
    } catch {
        Write-Host 'Administrator permission was refused. The test needs it (sensors, drive health). Run again and click Yes.' -ForegroundColor Red
        if (-not $NoPrompt) { [void](Read-Host 'Press Enter to close') }
    }
    exit
}

try { $Host.UI.RawUI.WindowTitle = 'PC Test Tool' } catch {}

# ---------------------------------------------------------------- helpers
function F($v, [string]$fmt = '0') {
    if ($null -eq $v) { return 'n/a' }
    try { return ([double]$v).ToString($fmt, $Inv) } catch { return [string]$v }
}
function ToD($s) {
    if ($null -eq $s) { return $null }
    $t = ([string]$s).Trim() -replace '[^\d\.\-]', ''
    $d = 0.0
    if ($t -ne '' -and [double]::TryParse($t, [Globalization.NumberStyles]::Float, $Inv, [ref]$d)) { return $d }
    return $null
}
function Say($msg, $color = 'Gray') { Write-Host $msg -ForegroundColor $color }
function Head($msg) { Write-Host ''; Write-Host ('== ' + $msg + ' ') -ForegroundColor Cyan }
function Ask($question, $default) {
    if ($NoPrompt) { return $default }
    $a = Read-Host $question
    if ([string]::IsNullOrWhiteSpace($a)) { return $default }
    return $a.Trim()
}
function HtmlEnc($s) { if ($null -eq $s) { return '' }; return [Net.WebUtility]::HtmlEncode([string]$s) }
function Stat($arr) {
    $a = @($arr | Where-Object { $null -ne $_ })
    if ($a.Count -eq 0) { return $null }
    $m = $a | Measure-Object -Maximum -Minimum -Average
    return [pscustomobject]@{ Max = $m.Maximum; Min = $m.Minimum; Avg = $m.Average; N = $a.Count }
}
function Stop-Tree($proc) {
    if ($null -eq $proc) { return }
    # $proc.Handle was touched right after start, so the PID cannot be recycled while we hold it
    try { if ($proc.HasExited) { return } } catch { return }
    for ($i = 0; $i -lt 3; $i++) {
        $alive = Get-Process -Id $proc.Id -ErrorAction SilentlyContinue
        if (-not $alive) { return }
        & taskkill.exe /PID $proc.Id /T /F 2>&1 | Out-Null
        Start-Sleep -Milliseconds 700
    }
}

# ---------------------------------------------------------------- paths
# Tools are looked for in two layouts:
#   repo layout : <this folder>\tools\<Tool>\...      (filled by setup.ps1)
#   USB kit     : <parent folder>\<n - Tool>\...       (hand-built kit with numbered folders)
function Find-ToolPath([string[]]$candidates) {
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    return $candidates[0]
}
function Get-ToolPaths {
    return @{
        HWiNFO = Find-ToolPath @((Join-Path $ToolDir 'tools\HWiNFO\HWiNFO64.EXE'), (Join-Path $KitDir '1 - HWiNFO\HWiNFO64.EXE'))
        CDI    = Find-ToolPath @((Join-Path $ToolDir 'tools\CrystalDiskInfo\DiskInfo64.exe'), (Join-Path $KitDir '4 - CrystalDiskInfo\DiskInfo64.exe'))
        CB     = Find-ToolPath @((Join-Path $ToolDir 'tools\Cinebench\Cinebench.exe'), (Join-Path $KitDir '5 - Cinebench R23\Cinebench.exe'))
        FM     = Join-Path $ToolDir 'tools\FurMark_win64\furmark.exe'
        MT     = Join-Path $ToolDir 'tools\memtest_vulkan\memtest_vulkan.exe'
        Prof   = Find-ToolPath @((Join-Path $ToolDir 'profiles.local.json'), (Join-Path $ToolDir 'profiles.json'))   # local file (gitignored) wins
    }
}
$Tool = Get-ToolPaths
$nvsmi = (Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue).Source
$NvRx = '(?i)NVIDIA|GeForce|RTX|dGPU'

$stamp = (Get-Date).ToString('yyyy-MM-dd_HHmm', $Inv)
# results go next to the launcher: kit root for the USB kit, this folder for the repo layout
$ResultsRoot = Join-Path $(if (Test-Path (Join-Path $KitDir '0 - RUN PC TEST.cmd')) { $KitDir } else { $ToolDir }) 'Results'
$Out = Join-Path $ResultsRoot ($stamp + '_' + $env:COMPUTERNAME)
$outOk = $false
try {
    New-Item -ItemType Directory -Force $Out -ErrorAction Stop | Out-Null
    $wt = Join-Path $Out 'w.tmp'; [IO.File]::WriteAllText($wt, 'x'); Remove-Item $wt -ErrorAction Stop
    $outOk = $true
} catch {}
if (-not $outOk) {
    $ResultsRoot = Join-Path ([Environment]::GetFolderPath('Desktop')) 'PC-Test-Results'
    $Out = Join-Path $ResultsRoot ($stamp + '_' + $env:COMPUTERNAME)
    New-Item -ItemType Directory -Force $Out | Out-Null
    Write-Host ('USB is not writable (read-only or full) - saving results to ' + $Out) -ForegroundColor Yellow
}
# Clicking in the console window (QuickEdit) would freeze the sampling loop: turn QuickEdit off for this window
try {
    Add-Type -Namespace PcTest -Name Con -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int h); [DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m); [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);' -ErrorAction Stop
    $ch = [PcTest.Con]::GetStdHandle(-10); $cm = [uint32]0
    if ([PcTest.Con]::GetConsoleMode($ch, [ref]$cm)) { [void][PcTest.Con]::SetConsoleMode($ch, (($cm -band (-bnot [uint32]0x40)) -bor [uint32]0x80)) }
} catch {}
# a logger left behind by a previous run whose window was closed
Get-CimInstance Win32_Process -Filter "Name='nvidia-smi.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match 'nvidia-smi-raw\.csv' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
try { Start-Transcript -Path (Join-Path $Out 'console-log.txt') -Force | Out-Null } catch {}

$Checks = New-Object System.Collections.Generic.List[object]
function Add-Check($section, $name, $value, $expected, $status, $note) {
    $Checks.Add([pscustomobject]@{ Section = $section; Name = $name; Value = [string]$value; Expected = [string]$expected; Status = $status; Note = $note })
}

# ---------------------------------------------------------------- crashed previous run?
$prevCrash = $null
$Sys0Boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
foreach ($rd in @(Get-ChildItem $ResultsRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.FullName -ne $Out })) {
    $pf = Join-Path $rd.FullName 'progress.json'
    if (Test-Path $pf) {
        try {
            $pj = Get-Content $pf -Raw | ConvertFrom-Json
            if ($pj.status -eq 'running' -and $pj.computer -eq $env:COMPUTERNAME) {
                # Only a run interrupted by a Windows restart counts as a crash. A closed window / Ctrl+C = 'abandoned'.
                $lastWrite = [datetime]::ParseExact([string]$pj.time, 's', $Inv)
                if ($lastWrite -lt $Sys0Boot) { $prevCrash = $pj; $pj.status = 'crashed' } else { $pj.status = 'abandoned' }
                ($pj | ConvertTo-Json) | Set-Content $pf
            }
        } catch {}
    }
}
function Save-Progress($phase, $status = 'running') {
    $js = @{ computer = $env:COMPUTERNAME; phase = $phase; status = $status; time = (Get-Date).ToString('s', $Inv) } | ConvertTo-Json
    # antivirus or another program may be reading the file at this moment: try again instead of showing an error
    for ($try = 0; $try -lt 10; $try++) { try { Set-Content (Join-Path $Out 'progress.json') $js -ErrorAction Stop; return } catch { Start-Sleep -Milliseconds 200 } }
}

Clear-Host
Say '=====================================================' Cyan
Say '  PC TEST TOOL  -  one run, one report' Cyan
Say '=====================================================' Cyan
Say ('Results folder: ' + $Out)
if ($prevCrash) {
    Say '' ; Say ('!!! The LAST test on this PC never finished (stopped during: ' + $prevCrash.phase + ').') Red
    Say '!!! If you did not close it yourself, the PC crashed or restarted under load. That is a RED FLAG.' Red
}

# ---------------------------------------------------------------- test programs: offer to download what is missing
$ToolNames = [ordered]@{ HWiNFO = 'HWiNFO (sensors)'; CB = 'Cinebench R23 (CPU)'; FM = 'FurMark (graphics card)'; MT = 'memtest_vulkan (graphics memory)'; CDI = 'CrystalDiskInfo (drives)' }
function Get-MissingTools { return @($ToolNames.Keys | Where-Object { -not (Test-Path $Tool[$_]) }) }
$missing = @(Get-MissingTools)
if ($missing.Count) {
    Say ''
    Say ('Missing test programs: ' + (($missing | ForEach-Object { $ToolNames[$_] }) -join ', ')) Yellow
    $setup = Join-Path $ToolDir 'setup.ps1'
    if ($NoDownload) {
        Say '  Download is switched off (-NoDownload).' Yellow
    } elseif (-not (Test-Path $setup)) {
        Say '  setup.ps1 is not next to this script, so they cannot be downloaded. If it was there before, your antivirus may have removed it: see "Antivirus warnings" in README.md.' Yellow
    } else {
        Say '  They can be downloaded now from their official sources (up to about 300 MB, needs internet).'
        if (($missing -contains 'HWiNFO') -or ($missing -contains 'CDI')) { Say '  HWiNFO and CrystalDiskInfo also get installed on this PC (you can uninstall them later).' }
        if ((Ask '  Download them now? Y / N (Enter = Y)' 'Y') -match '^(?i)y') {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setup -Only ($missing -join ',') -FromTest | Out-Host
            $Tool = Get-ToolPaths
            $missing = @(Get-MissingTools)
            if (-not $missing.Count) { Say '  All test programs are ready.' Green }
        }
    }
    if ($missing.Count) {
        Say ('Still missing: ' + (($missing | ForEach-Object { $ToolNames[$_] }) -join ', ') + '. Those parts will be skipped and the report will say so.') Red
        if ((Ask '  Press Enter to test without them, or type Q to stop' '') -match '^(?i)q') { try { Stop-Transcript | Out-Null } catch {}; exit 1 }
    }
}

# ---------------------------------------------------------------- mode
if ($CheckOnly) { $Mode = 'Quick' }
if (-not $Mode) {
    Say ''
    Say '  [1] Full test   (~25 min)  <- use this at the seller'
    Say '  [2] Quick test  (~7 min)   <- practice / quick look'
    $m = Ask 'Choose 1 or 2 (Enter = 1)' '1'
    if ($m -eq '2') { $Mode = 'Quick' } else { $Mode = 'Full' }
}
if ($Mode -eq 'Quick') {
    $D = @{ Idle = 20; Combined = 120; Vram = 60; Cool = 30 }
} else {
    $D = @{ Idle = 60; Combined = 600; Vram = 300; Cool = 90 }
}
Say ('Mode: ' + $(if ($CheckOnly) { 'check only (no stress test)' } else { $Mode })) Yellow

if (-not $nvsmi) { Say 'nvidia-smi not found: no NVIDIA driver? GPU checks will be limited.' Yellow }

# ================================================================= SYSTEM SNAPSHOT
Head 'Reading system information'
Save-Progress 'snapshot'
$Sys = [ordered]@{}
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$Sys.CpuName = ($cpu.Name -replace '\s+', ' ').Trim()
$Sys.Cores = $cpu.NumberOfCores
$Sys.Threads = $cpu.NumberOfLogicalProcessors
$bb = Get-CimInstance Win32_BaseBoard | Select-Object -First 1
$Sys.Board = (($bb.Manufacturer + ' ' + $bb.Product) -replace '\s+', ' ').Trim()
$bios = Get-CimInstance Win32_BIOS | Select-Object -First 1
$Sys.Bios = $bios.SMBIOSBIOSVersion
try { $Sys.BiosDate = $bios.ReleaseDate.ToString('yyyy-MM-dd', $Inv) } catch { $Sys.BiosDate = '' }
$os = Get-CimInstance Win32_OperatingSystem
$Sys.Windows = ($os.Caption + ' build ' + $os.BuildNumber)
$Sys.InstallDate = $os.InstallDate
$Sys.LastBoot = $os.LastBootUpTime
$mods = @(Get-CimInstance Win32_PhysicalMemory)
$Sys.RamModules = $mods.Count
$Sys.RamTotalGB = [math]::Round((($mods | Measure-Object Capacity -Sum).Sum) / 1GB)
$Sys.RamConfigured = ($mods | Measure-Object ConfiguredClockSpeed -Minimum).Minimum
$Sys.RamRated = ($mods | Measure-Object Speed -Maximum).Maximum
$Sys.RamParts = (($mods | ForEach-Object { ($_.Manufacturer + ' ' + $_.PartNumber).Trim() }) | Select-Object -Unique) -join ', '

$Gpu = [ordered]@{}
$smiPrefix = 'clocks_event_reasons'
if ($nvsmi) {
    $f = 'name,memory.total,driver_version,vbios_version,pci.sub_device_id,pcie.link.gen.max,pcie.link.width.max,power.default_limit,enforced.power.limit,power.max_limit,clocks.max.graphics,display_active'
    $line = (& $nvsmi -i 0 "--query-gpu=$f" --format=csv,noheader,nounits 2>$null | Select-Object -First 1)
    if ($line) {
        $v = $line -split ',\s*'
        $Gpu.Name = $v[0]; $Gpu.VramMiB = ToD $v[1]; $Gpu.Driver = $v[2]; $Gpu.Vbios = $v[3]; $Gpu.SubId = $v[4]
        $Gpu.PcieGenMax = ToD $v[5]; $Gpu.PcieWidthMax = ToD $v[6]
        $Gpu.PowerDefault = ToD $v[7]; $Gpu.PowerEnforced = ToD $v[8]; $Gpu.PowerMax = ToD $v[9]
        $Gpu.ClockMax = ToD $v[10]; $Gpu.DisplayActive = $v[11]
        $Gpu.SubVendor = ''
        if ($Gpu.SubId -match '0x[0-9A-Fa-f]{4}([0-9A-Fa-f]{4})') { $Gpu.SubVendor = $Matches[1].ToUpper() }
    }
    $probe = & $nvsmi -i 0 '--query-gpu=clocks_event_reasons.sw_power_cap' --format=csv,noheader 2>&1
    if (($probe -join ' ') -match 'not a valid|Invalid') { $smiPrefix = 'clocks_throttle_reasons' }
}
if (-not $Gpu.Name) {
    $vc = Get-CimInstance Win32_VideoController | Sort-Object AdapterRAM -Descending | Select-Object -First 1
    $Gpu.Name = $vc.Name
}
$Sys.GpuName = $Gpu.Name
Say ('CPU : ' + $Sys.CpuName)
Say ('GPU : ' + $Gpu.Name + '  ' + (F ($Gpu.VramMiB / 1024) '0') + ' GB')
Say ('RAM : ' + $Sys.RamTotalGB + ' GB, ' + $Sys.RamModules + ' sticks @ ' + $Sys.RamConfigured + ' MT/s')
Say ('Board: ' + $Sys.Board + '  BIOS ' + $Sys.Bios)

# ---------------------------------------------------------------- profile
$Profiles = Get-Content $Tool.Prof -Raw | ConvertFrom-Json
$Prof = $null
foreach ($pr in $Profiles.profiles) {
    if ($Sys.CpuName -like ('*' + $pr.match.cpu + '*') -and $Gpu.Name -like ('*' + $pr.match.gpu + '*')) { $Prof = $pr; break }
}
$ProfMatched = $true
if (-not $Prof) { $Prof = $Profiles.generic; $ProfMatched = $false }
Say ('Profile: ' + $Prof.name) Yellow

# ================================================================= PRE-FLIGHT (validity)
Head 'Pre-flight checks (these decide if the results can be trusted)'
function Get-Preflight {
    $r = @()
    Add-Type -AssemblyName System.Windows.Forms
    $pl = [System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus
    $r += [pscustomobject]@{ Key = 'ac'; Ok = ($pl -ne 'Offline'); Text = ('Power: ' + $pl); Fix = 'Plug in the charger (laptops slow down on battery).' }
    $ov = ''
    try { $ov = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes' -ErrorAction Stop).ActiveOverlayAcPowerScheme } catch {}
    $ovName = 'Balanced'
    if ($ov -eq 'ded574b5-45a0-4f42-8737-46345c09c238') { $ovName = 'Best performance' }
    if ($ov -eq '961cc777-2547-4f9d-8174-7d86181b8a7a') { $ovName = 'Best power efficiency' }
    $r += [pscustomobject]@{ Key = 'powermode'; Ok = ($ovName -ne 'Best power efficiency'); Text = ('Windows power mode: ' + $ovName); Fix = 'Settings > System > Power > Power mode = Best performance.' }
    if ($nvsmi) {
        $da = (& $nvsmi -i 0 --query-gpu=display_active --format=csv,noheader 2>$null | Select-Object -First 1)
        $isLaptop = [bool](Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
        $okDisp = ($da -match 'Enabled') -or $isLaptop
        $r += [pscustomobject]@{ Key = 'display'; Ok = $okDisp; Text = ('Monitor driven by NVIDIA card: ' + $da); Fix = 'Plug the monitor cable into the GRAPHICS CARD ports (lower, horizontal), not the motherboard ports.' }
    }
    $c1 = @(Get-Process | Where-Object { $_.CPU } | Select-Object Id, ProcessName, CPU)
    $l1 = (Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'").PercentProcessorTime
    Start-Sleep -Seconds 3
    $l2 = (Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'").PercentProcessorTime
    $load = [math]::Max([double]$l1, [double]$l2)
    $c2 = @(Get-Process | Where-Object { $_.CPU } | Select-Object Id, ProcessName, CPU)
    $h = @{}; foreach ($p in $c1) { $h[$p.Id] = $p.CPU }
    $top = $c2 | ForEach-Object { [pscustomobject]@{ N = $_.ProcessName; D = ($_.CPU - $h[$_.Id]) } } | Where-Object { $_.D -gt 0.3 -and $_.N -notmatch '^(powershell|Idle|System)$' } | Sort-Object D -Descending | Select-Object -First 3
    $topTxt = ($top | ForEach-Object { $_.N }) -join ', '
    $r += [pscustomobject]@{ Key = 'bgload'; Load = $load; Ok = ($load -lt 15); Text = ('Background CPU load: ' + (F $load) + '%  (busiest: ' + $topTxt + ')'); Fix = 'Close other programs (browsers, games, launchers, updates) first.' }
    return $r
}
$oc_apps = 'MSIAfterburner|RTSS|RTSSHooksLoader|GCC|GigabyteControlCenter|AorusEngine|AMDRyzenMaster|RyzenMaster|ThrottleStop|PrecisionX|EVGAPrecision|AsusAiSuite|AISuite3|NVIDIAInspector|TweakingTool'
do {
    $pre = Get-Preflight
    foreach ($x in $pre) {
        if ($x.Ok) { Say ('  [OK]  ' + $x.Text) Green } else { Say ('  [!!]  ' + $x.Text + '   -> ' + $x.Fix) Red }
    }
    $bad = @($pre | Where-Object { -not $_.Ok })
    $again = $false
    if ($bad.Count -and -not $NoPrompt) {
        $a = Ask 'Fix the [!!] items and press Enter to re-check, or type C to continue anyway' 'r'
        if ($a -notmatch '^[cC]' -and $a -ne [string][char]0x0624) { $again = $true }
    }
} while ($again)
$ocRunning = @(Get-Process | Where-Object { $_.ProcessName -match ('^(' + $oc_apps + ')$') } | Select-Object -ExpandProperty ProcessName -Unique)
if ($ocRunning.Count) { Say ('  [i]   Tuning/overclock app running: ' + ($ocRunning -join ', ') + '  (ask if a profile is applied)') Yellow }

# ================================================================= HWiNFO shared memory
$Hw = @{ Mmf = $null; Acc = $null; Count = -1; Keys = @(); Offs = @(); Units = @{}; AllKeys = New-Object System.Collections.Generic.List[string]; KeySet = @{}; Rows = New-Object System.Collections.Generic.List[object] }
function Close-HwShm { try { if ($Hw.Acc) { $Hw.Acc.Dispose() }; if ($Hw.Mmf) { $Hw.Mmf.Dispose() } } catch {}; $Hw.Acc = $null; $Hw.Mmf = $null; $Hw.Count = -1 }
function Connect-HwShm {
    if ($Hw.Acc) { return $true }
    try {
        $m = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting('Global\HWiNFO_SENS_SM2', [IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
        $a = $m.CreateViewAccessor(0, 0, [IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
        if ($a.ReadUInt32(0) -ne 0x53695748) { $a.Dispose(); $m.Dispose(); return $false }
        $Hw.Mmf = $m; $Hw.Acc = $a; $Hw.Count = -1
        return $true
    } catch { return $false }
}
function Read-AnsiStr($acc, [long]$off, [int]$len) {
    $b = New-Object byte[] $len
    [void]$acc.ReadArray($off, $b, 0, $len)
    $n = [Array]::IndexOf($b, [byte]0); if ($n -lt 0) { $n = $len }
    return ([Text.Encoding]::Default.GetString($b, 0, $n)).Trim()
}
function Update-HwCatalog {
    $a = $Hw.Acc
    $offS = [long]$a.ReadUInt32(20); $szS = [long]$a.ReadUInt32(24); $nS = [long]$a.ReadUInt32(28)
    $offR = [long]$a.ReadUInt32(32); $szR = [long]$a.ReadUInt32(36); $nR = [long]$a.ReadUInt32(40)
    $sensors = @()
    for ($i = 0; $i -lt $nS; $i++) { $sensors += (Read-AnsiStr $a ($offS + $i * $szS + 8) 128) }
    $keys = New-Object System.Collections.Generic.List[string]; $offs = New-Object System.Collections.Generic.List[long]
    $seen = @{}
    for ($i = 0; $i -lt $nR; $i++) {
        $base = $offR + $i * $szR
        $sidx = [int]$a.ReadUInt32($base + 4)
        $label = Read-AnsiStr $a ($base + 12) 128
        $unit = Read-AnsiStr $a ($base + 268) 16
        $sn = ''; if ($sidx -lt $sensors.Count) { $sn = $sensors[$sidx] }
        $k = $sn + ' | ' + $label
        if ($seen.ContainsKey($k)) { $seen[$k]++; $k = $k + ' #' + $seen[$k] } else { $seen[$k] = 1 }
        $keys.Add($k); $offs.Add($base + 284)
        $Hw.Units[$k] = $unit
        if (-not $Hw.KeySet.ContainsKey($k)) { $Hw.KeySet[$k] = 1; $Hw.AllKeys.Add($k) }
    }
    $Hw.Keys = $keys.ToArray(); $Hw.Offs = $offs.ToArray(); $Hw.Count = $nR
}
function Get-HwSample {
    if (-not (Connect-HwShm)) { return $null }
    try {
        if ($Hw.Acc.ReadUInt32(0) -ne 0x53695748) { Close-HwShm; return $null }
        $n = [long]$Hw.Acc.ReadUInt32(40)
        if ($n -ne $Hw.Count) { Close-HwShm; if (-not (Connect-HwShm)) { return $null }; Update-HwCatalog }
        $row = @{}
        for ($i = 0; $i -lt $Hw.Keys.Length; $i++) { $row[$Hw.Keys[$i]] = $Hw.Acc.ReadDouble($Hw.Offs[$i]) }
        return $row
    } catch { Close-HwShm; return $null }
}
function Find-HwKey([string]$labelRx, [string]$sensorRx = '.') {
    foreach ($k in $Hw.AllKeys) {
        $parts = $k -split ' \| ', 2
        if ($parts.Count -eq 2 -and $parts[1] -match $labelRx -and $parts[0] -match $sensorRx) { return $k }
    }
    return $null
}
function Find-HwKeys([string]$labelRx, [string]$sensorRx = '.') {
    $o = @()
    foreach ($k in $Hw.AllKeys) {
        $parts = $k -split ' \| ', 2
        if ($parts.Count -eq 2 -and $parts[1] -match $labelRx -and $parts[0] -match $sensorRx) { $o += $k }
    }
    return $o
}

Head 'Starting sensor reader (HWiNFO)'
$hwStartedByUs = $null
$hwOk = Connect-HwShm
if (-not $hwOk -and (Test-Path $Tool.HWiNFO)) {
    $ini = Join-Path (Split-Path $Tool.HWiNFO) 'HWiNFO64.INI'
    $lines = @(); if (Test-Path $ini) { $lines = @(Get-Content $ini) }
    if (-not ($lines -match '^\[Settings\]')) { $lines = @('[Settings]') + $lines }
    foreach ($kv in @('SensorsOnly=1', 'SensorsSM=1', 'ShowWelcomeAndProgress=0')) {
        $key = ($kv -split '=')[0]
        if ($lines -match ('^' + $key + '=')) { $lines = $lines -replace ('^' + $key + '=.*$'), $kv } else { $lines += $kv }
    }
    Set-Content -Path $ini -Value $lines -Encoding ASCII
    if (-not (Get-Process HWiNFO64 -ErrorAction SilentlyContinue)) {
        $hwStartedByUs = Start-Process -FilePath $Tool.HWiNFO -WorkingDirectory (Split-Path $Tool.HWiNFO) -PassThru
    }
    Say '  Waiting for HWiNFO sensors (up to 90 s). If a HWiNFO window asks something, click Start / OK.'
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalSeconds -lt 90) {
        if (Connect-HwShm) { $hwOk = $true; break }
        Start-Sleep -Seconds 2
    }
    if (-not $hwOk -and -not $NoPrompt) {
        Say '  HWiNFO is not sharing its sensors yet. In HWiNFO: right-click its tray icon (or the gear) > Settings >' Yellow
        Say '  tick "Shared Memory Support" > OK.  Then press Enter here.  (Type S to skip: CPU temperatures will be missing.)' Yellow
        do {
            $a = Read-Host 'Enter = check again, S = skip'
            if ($a -match '^[sS]' -or $a -eq [string][char]0x0633) { break }
            $hwOk = Connect-HwShm
            if (-not $hwOk) { Say '  Still not available.' Red }
        } while (-not $hwOk)
    }
}
if ($hwOk) {
    $warm = Get-Date
    while (((Get-Date) - $warm).TotalSeconds -lt 20) { [void](Get-HwSample); if ($Hw.Count -gt 20) { break }; Start-Sleep -Seconds 2 }
    Say ('  [OK]  HWiNFO sensors connected (' + $Hw.Count + ' readings)') Green
} else { Say '  [!!]  No HWiNFO data: CPU temperature, 16-pin voltage and WHEA counter will be missing.' Red }

# ---------------------------------------------------------------- check only: stop before anything is stressed
if ($CheckOnly) {
    Head 'Check result'
    foreach ($k in $ToolNames.Keys) { if ($missing -contains $k) { Say ('  [!!]  ' + $ToolNames[$k] + ' is missing') Red } else { Say ('  [OK]  ' + $ToolNames[$k]) Green } }
    $ready = ($hwOk -and -not $missing.Count)
    if ($ready) { Say 'Everything is ready. No stress test was run.' Green } else { Say 'Not ready: see the red lines above.' Red }
    Close-HwShm
    if ($hwStartedByUs) { Stop-Process -Id $hwStartedByUs.Id -Force -ErrorAction SilentlyContinue }
    Save-Progress 'check only' 'finished'
    try { Stop-Transcript | Out-Null } catch {}
    if (-not $NoPrompt) { [void](Read-Host 'Press Enter to close') }
    exit $(if ($ready) { 0 } else { 1 })
}

$K = @{
    CpuTemp  = (Find-HwKey '^CPU \(Tctl/Tdie\)$')
    CpuPower = (Find-HwKey '^CPU Package Power$')
    GpuTemp  = (Find-HwKey '^GPU Temperature$' $NvRx)
    GpuPower = (Find-HwKey '^GPU Power$' $NvRx)
    CpuLoad  = (Find-HwKey '^Total CPU Usage$')
}
if (-not $K.CpuTemp) { $K.CpuTemp = Find-HwKey '^(CPU Package|CPU Die \(average\)|CPU \(Tctl\))$' }
function Refresh-Keys {
    foreach ($n in @($K.Keys)) { if (-not $K[$n]) {
        switch ($n) {
            'CpuTemp' { $K.CpuTemp = Find-HwKey '^(CPU \(Tctl/Tdie\)|CPU Package|CPU Die \(average\))$' }
            'CpuPower' { $K.CpuPower = Find-HwKey '^CPU Package Power$' }
            'GpuTemp' { $K.GpuTemp = Find-HwKey '^GPU Temperature$' $NvRx }
            'GpuPower' { $K.GpuPower = Find-HwKey '^GPU Power$' $NvRx }
            'CpuLoad' { $K.CpuLoad = Find-HwKey '^Total CPU Usage$' }
        } } }
}

# ---------------------------------------------------------------- nvidia-smi logger
$smiFile = Join-Path $Out 'nvidia-smi.csv'
$smiFields = "timestamp,temperature.gpu,power.draw,clocks.gr,clocks.mem,utilization.gpu,pcie.link.gen.current,pcie.link.width.current,fan.speed,enforced.power.limit,$smiPrefix.sw_power_cap,$smiPrefix.sw_thermal_slowdown,$smiPrefix.hw_thermal_slowdown,$smiPrefix.hw_slowdown,$smiPrefix.hw_power_brake_slowdown"
$smiProc = $null
if ($nvsmi) {
    Set-Content -Path $smiFile -Value $smiFields -Encoding ASCII
    $smiProc = Start-Process -FilePath $nvsmi -ArgumentList @('-i', '0', "--query-gpu=$smiFields", '--format=csv,noheader,nounits', '-lms', '1000', '-f', ('"' + (Join-Path $Out 'nvidia-smi-raw.csv') + '"')) -WindowStyle Hidden -PassThru; $null = $smiProc.Handle
}

# ---------------------------------------------------------------- phase runner
$Phases = New-Object System.Collections.Generic.List[object]
$script:CurPhase = 'setup'
function Show-Status($name, $el, $total) {
    $last = $null; if ($Hw.Rows.Count) { $last = $Hw.Rows[$Hw.Rows.Count - 1].V }
    $s = ('  ' + $name + '  ' + [int]$el + 's')
    if ($total -gt 0) { $s += (' / ' + $total + 's') }
    if ($last) {
        if ($K.CpuTemp -and $last.ContainsKey($K.CpuTemp)) { $s += ('  | CPU ' + (F $last[$K.CpuTemp]) + 'C') }
        if ($K.CpuPower -and $last.ContainsKey($K.CpuPower)) { $s += (' ' + (F $last[$K.CpuPower]) + 'W') }
        if ($K.GpuTemp -and $last.ContainsKey($K.GpuTemp)) { $s += ('  | GPU ' + (F $last[$K.GpuTemp]) + 'C') }
        if ($K.GpuPower -and $last.ContainsKey($K.GpuPower)) { $s += (' ' + (F $last[$K.GpuPower]) + 'W') }
    }
    Write-Host ("`r" + $s.PadRight(100)) -NoNewline
}
function Run-Phase($name, [int]$seconds, $procs, [int]$timeout = 0) {
    $script:CurPhase = $name
    Save-Progress $name
    $ph = [pscustomobject]@{ Name = $name; Start = (Get-Date); End = $null }
    $Phases.Add($ph)
    $t0 = Get-Date
    while ($true) {
        $loopStart = Get-Date
        $el = ($loopStart - $t0).TotalSeconds
        if ($seconds -gt 0 -and $el -ge $seconds) { break }
        if ($seconds -le 0) {
            $alive = @($procs | Where-Object { $_ -and -not $_.HasExited })
            if ($alive.Count -eq 0) { break }
            if ($timeout -gt 0 -and $el -ge $timeout) { Say ''; Say ('  ' + $name + ': timed out, stopping it.') Yellow; foreach ($p in $alive) { Stop-Tree $p }; break }
        }
        $row = Get-HwSample
        if ($row) { $Hw.Rows.Add([pscustomobject]@{ T = $loopStart; Phase = $name; V = $row }) }
        Refresh-Keys
        $tot = $seconds; if ($seconds -le 0) { $tot = 0 }
        Show-Status $name $el $tot
        $spent = ((Get-Date) - $loopStart).TotalMilliseconds
        $wait = [int](2000 - $spent); if ($wait -gt 50) { Start-Sleep -Milliseconds $wait }
    }
    $ph.End = Get-Date
    Write-Host ''
}

$testStart = Get-Date
$Started = New-Object System.Collections.Generic.List[object]
$aborted = $false
$NotRun = New-Object System.Collections.Generic.List[string]
function Start-Test($label, [hashtable]$sp) {
    try { $pr = Start-Process @sp -PassThru -ErrorAction Stop; $null = $pr.Handle; $Started.Add($pr); return $pr }
    catch { Say ('  Could not start ' + $label + ': ' + $_.Exception.Message + '  (blocked by Smart App Control / antivirus?)') Red; $NotRun.Add($label); return $null }
}
$cbSingle = $null; $cbLoopVals = @(); $mtText = ''; $fmText = ''; $mtExitedEarly = $false
$fmCsv = Join-Path $Out 'furmark-gpu.csv'
try {
    # ------------------------------------------------ 1. idle
    Head ('Step 1/5  Idle baseline (' + $D.Idle + ' s) - do not touch the PC')
    Run-Phase 'Idle' $D.Idle @()

    # ------------------------------------------------ 2. Cinebench single run
    Head 'Step 2/5  CPU score (Cinebench R23, one full run, about 1-3 min)'
    $cbOut1 = Join-Path $Out 'cinebench-score.txt'
    if (Test-Path $Tool.CB) {
        $cb = Start-Test 'Cinebench (score)' @{ FilePath = $Tool.CB; ArgumentList = @('g_CinebenchCpuXTest=true', 'g_CinebenchMinimumTestDuration=1'); WorkingDirectory = (Split-Path $Tool.CB); RedirectStandardOutput = $cbOut1; RedirectStandardError = (Join-Path $Out 'cinebench-score-err.txt'); NoNewWindow = $true }
        if ($cb) { Run-Phase 'CPU score' 0 @($cb) 600 }
        $t = Get-Content $cbOut1 -Raw -ErrorAction SilentlyContinue
        if ($t -match 'CB\s+([\d\.]+)') { $cbSingle = ToD $Matches[1] }
        Say ('  Cinebench R23 multi-core score: ' + (F $cbSingle)) White
    } else { Say '  Cinebench not found - skipped.' Yellow }

    # ------------------------------------------------ 3. combined stress
    Head ('Step 3/5  Full load: CPU + graphics card together (' + $D.Combined + ' s). A furry donut window will open - leave it.')
    $procs = @()
    if (Test-Path $Tool.CB) {
        $cbDur = [math]::Max(30, $D.Combined - 60)
        $cb2 = Start-Test 'Cinebench (loop)' @{ FilePath = $Tool.CB; ArgumentList = @('g_CinebenchCpuXTest=true', ('g_CinebenchMinimumTestDuration=' + $cbDur)); WorkingDirectory = (Split-Path $Tool.CB); RedirectStandardOutput = (Join-Path $Out 'cinebench-loop.txt'); RedirectStandardError = (Join-Path $Out 'cinebench-loop-err.txt'); NoNewWindow = $true }
        # below-normal priority so FurMark's render thread is never starved by Cinebench
        if ($cb2) { try { $cb2.PriorityClass = 'BelowNormal' } catch {}; $procs += $cb2 }
    }
    if (Test-Path $Tool.FM) {
        Add-Type -AssemblyName System.Windows.Forms
        $scr = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $w = 1920; $h = 1080
        if ($scr.Width -lt 1920 -or $scr.Height -lt 1080) { $w = 1280; $h = 720 }
        $fmDir = Split-Path $Tool.FM
        Remove-Item (Join-Path $fmDir '_furmark_log.txt') -ErrorAction SilentlyContinue
        $fmArgs = @('--demo', 'furmark-gl', '--width', $w, '--height', $h, '--max-time', $D.Combined, '--hpgfx', '1', '--no-score-box', '--artifact-scanner', '--log-gpu-data', '--log-gpu-data-filename', ('"' + $fmCsv + '"'))
        $fm = Start-Test 'FurMark' @{ FilePath = $Tool.FM; ArgumentList = $fmArgs; WorkingDirectory = $fmDir; RedirectStandardOutput = (Join-Path $Out 'furmark-out.txt'); RedirectStandardError = (Join-Path $Out 'furmark-err.txt'); NoNewWindow = $true }
        if ($fm) { $script:fmStart = Get-Date; $procs += $fm }
    }
    if ($procs.Count) { Run-Phase 'Full load' 0 $procs ($D.Combined + 420) }
    $t = Get-Content (Join-Path $Out 'cinebench-loop.txt') -Raw -ErrorAction SilentlyContinue
    $vm = [regex]::Matches([string]$t, 'Values:\s*\{([^}]*)\}')   # Cinebench prints a growing list after each pass: take the LAST one
    if ($vm.Count) { $cbLoopVals = @($vm[$vm.Count - 1].Groups[1].Value -split '[,;\s]+' | ForEach-Object { ToD $_ } | Where-Object { $_ }) }
    $fmLog = Join-Path (Split-Path $Tool.FM) '_furmark_log.txt'
    if (Test-Path $fmLog) { Copy-Item $fmLog (Join-Path $Out 'furmark-log.txt') -Force; $fmText = Get-Content $fmLog -Raw }

    # ------------------------------------------------ 4. VRAM test (card is hot now - errors show up more)
    Head ('Step 4/5  Graphics memory (VRAM) error test (' + $D.Vram + ' s) - card is hot now, which is the point')
    if (Test-Path $Tool.MT) {
        $empty = Join-Path $Out 'stdin-empty.txt'; Set-Content $empty '' -Encoding ASCII
        $mtOut = Join-Path $Out 'memtest_vulkan.txt'
        $mt = Start-Test 'memtest_vulkan' @{ FilePath = $Tool.MT; WorkingDirectory = (Split-Path $Tool.MT); RedirectStandardOutput = $mtOut; RedirectStandardError = (Join-Path $Out 'memtest_vulkan-err.txt'); RedirectStandardInput = $empty; NoNewWindow = $true }
        if ($mt) {
            Run-Phase 'VRAM test' $D.Vram @()
            if ($mt.HasExited) { $mtExitedEarly = $true }
            Stop-Tree $mt
        }
        Get-Process memtest_vulkan -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $Tool.MT } | ForEach-Object { & taskkill.exe /PID $_.Id /T /F 2>&1 | Out-Null }
        Start-Sleep -Milliseconds 500
        $mtText = Get-Content $mtOut -Raw -ErrorAction SilentlyContinue
        Remove-Item $empty -ErrorAction SilentlyContinue
    } else { Say '  memtest_vulkan not found - skipped.' Yellow }

    # ------------------------------------------------ 5. cooldown
    Head ('Step 5/5  Cool-down (' + $D.Cool + ' s) - checking the temperatures fall back')
    Run-Phase 'Cool-down' $D.Cool @()
} catch {
    $aborted = $true
    Say ('Test interrupted: ' + $_.Exception.Message) Red
} finally {
    foreach ($p in $Started) { Stop-Tree $p }
    if ($smiProc) { Stop-Tree $smiProc }
}
$testEnd = Get-Date
Save-Progress 'analysis'

# ================================================================= COLLECT: drives
Head 'Reading drive health (CrystalDiskInfo)'
$Drives = @()
$cdiTxt = Join-Path (Split-Path $Tool.CDI) 'DiskInfo.txt'
if ($isAdmin -and (Test-Path $Tool.CDI)) {
    $before = $null; if (Test-Path $cdiTxt) { $before = (Get-Item $cdiTxt).LastWriteTime }
    $cdi = Start-Process -FilePath $Tool.CDI -ArgumentList '/CopyExit' -WorkingDirectory (Split-Path $Tool.CDI) -PassThru
    if (-not $cdi.WaitForExit(90000)) { Stop-Tree $cdi }
    if ((Test-Path $cdiTxt) -and ((Get-Item $cdiTxt).LastWriteTime -ne $before)) {
        Copy-Item $cdiTxt (Join-Path $Out 'diskinfo.txt') -Force
        $L = Get-Content $cdiTxt
        $cur = $null
        for ($i = 0; $i -lt $L.Count; $i++) {
            $ln = $L[$i]
            # the $ln match must be evaluated LAST so $Matches holds its groups
            if ($i -gt 0 -and $L[$i - 1] -match '^-{20,}' -and $ln -match '^\s\((\d{2})\)\s(.+)$') {
                if ($cur) { $Drives += [pscustomobject]$cur }
                $cur = [ordered]@{ Model = $Matches[2].Trim(); Size = ''; Interface = ''; Hours = $null; Writes = $null; HealthText = ''; HealthPct = $null; Temp = $null; Letters = ''; MediaErrors = $null; Realloc = $null; Pending = $null; Uncorrect = $null; Unsafe = $null; PctUsed = $null; Starts = $null; Reads = $null; Firmware = ''; Link = '' }
                continue
            }
            if (-not $cur) { continue }
            if ($ln -match '^\s+Disk Size : (.+)$') { $cur.Size = $Matches[1].Trim() }
            elseif ($ln -match '^\s+Interface : (.+)$') { $cur.Interface = $Matches[1].Trim() }
            elseif ($ln -match '^\s+Power On Hours : ([\d,]+)') { $cur.Hours = ToD $Matches[1] }
            elseif ($ln -match '^\s+Power On Count : ([\d,]+)') { $cur.Starts = ToD $Matches[1] }
            elseif ($ln -match '^\s+Host Reads : ([\d,]+) GB') { $cur.Reads = ToD $Matches[1] }
            elseif ($ln -match '^\s+Firmware : (.+)$') { $cur.Firmware = $Matches[1].Trim() }
            elseif ($ln -match '^\s+Transfer Mode : (.+)$') { $cur.Link = $Matches[1].Trim() }
            elseif ($ln -match '^\s+Host Writes : ([\d,]+) GB') { $cur.Writes = ToD $Matches[1] }
            elseif ($ln -match '^\s+Health Status : (.+)$') { $cur.HealthText = $Matches[1].Trim(); if ($cur.HealthText -match '\((\d+)\s*%\)') { $cur.HealthPct = [int]$Matches[1] } }
            elseif ($ln -match '^\s+Temperature : (\d+) C') { $cur.Temp = [int]$Matches[1] }
            elseif ($ln -match '^\s+Drive Letter : (.+)$') { $cur.Letters = $Matches[1].Trim() }
            elseif ($ln -match '^([0-9A-F]{2})\s+(?:[\d_]+\s+[\d_]+\s+[\d_]+\s+)?([0-9A-F]{12})\s+(.+)$') {
                # SATA rows: ID Cur Wor Thr(padded with _) Raw Name ; NVMe rows: ID Raw Name
                $raw = [Convert]::ToInt64($Matches[2], 16); $nm = $Matches[3].Trim()
                if ($nm -eq 'Media and Data Integrity Errors') { $cur.MediaErrors = $raw }
                elseif ($nm -eq 'Percentage Used') { $cur.PctUsed = $raw }
                elseif ($nm -eq 'Unsafe Shutdowns') { $cur.Unsafe = $raw }
                elseif ($nm -match '^Reallocated Sectors Count') { $cur.Realloc = $raw }
                elseif ($nm -match '^Current Pending Sector') { $cur.Pending = $raw }
                elseif ($nm -match '^Uncorrectable Sector') { $cur.Uncorrect = $raw }
            }
        }
        if ($cur) { $Drives += [pscustomobject]$cur }
    } else { Say '  CrystalDiskInfo did not produce a report.' Yellow }
}
if ($Drives.Count -eq 0) {
    try {
        foreach ($pd in Get-PhysicalDisk) {
            $rc = $pd | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
            $hp = $null; if ($rc -and $null -ne $rc.Wear) { $hp = 100 - $rc.Wear }
            $Drives += [pscustomobject]@{ Model = $pd.FriendlyName; Size = ((F ($pd.Size / 1GB) '0') + ' GB'); Interface = [string]$pd.BusType; Hours = $rc.PowerOnHours; Writes = $null; HealthText = [string]$pd.HealthStatus; HealthPct = $hp; Temp = $rc.Temperature; Letters = ''; MediaErrors = $rc.ReadErrorsUncorrected; Realloc = $null; Pending = $null; Uncorrect = $null; Unsafe = $null; PctUsed = $rc.Wear }
        }
    } catch {}
}
$kitDrive = (Split-Path -Qualifier $ToolDir)

# ================================================================= COLLECT: events
Head 'Reading crash / hardware-error history'
function Get-EvList([datetime]$since) {
    $out = @()
    $specs = @(
        @{ Log = 'System'; Prov = 'Microsoft-Windows-WHEA-Logger'; Id = $null; Tag = 'WHEA hardware error'; Sev = 'flag' },
        @{ Log = 'System'; Prov = 'Microsoft-Windows-WHEA-Logger'; Id = 17; Tag = 'Corrected PCIe error (WHEA 17)'; Sev = 'warn' },
        @{ Log = 'System'; Prov = 'Microsoft-Windows-WER-SystemErrorReporting'; Id = 1001; Tag = 'Blue screen (BugCheck)'; Sev = 'flag' },
        @{ Log = 'System'; Prov = 'Microsoft-Windows-Kernel-Power'; Id = 41; Tag = 'Sudden power loss / hard reset (Kernel-Power 41)'; Sev = 'warn' },
        @{ Log = 'System'; Prov = 'Display'; Id = 4101; Tag = 'Graphics driver crashed and recovered (TDR 4101)'; Sev = 'warn' },
        @{ Log = 'System'; Prov = 'nvlddmkm'; Id = $null; Tag = 'NVIDIA driver error (nvlddmkm)'; Sev = 'warn' }
    )
    foreach ($s in $specs) {
        $fh = @{ LogName = $s.Log; ProviderName = $s.Prov; StartTime = $since }
        if ($s.Id) { $fh.Id = $s.Id }
        if ($s.Prov -eq 'nvlddmkm') { $fh.Level = @(1, 2) }
        $ev = @(Get-WinEvent -FilterHashtable $fh -MaxEvents 2000 -ErrorAction SilentlyContinue)
        # WHEA 17 = corrected PCIe error (common on AM5 with fast SSDs, auto-fixed) - reported separately as a question, not a red flag
        if ($s.Tag -like 'WHEA hardware*') { $ev = @($ev | Where-Object { $_.Id -ne 17 }) }
        foreach ($e in $ev) { $out += [pscustomobject]@{ Time = $e.TimeCreated; Tag = $s.Tag; Sev = $s.Sev; Id = $e.Id; Detail = (($e.Message -split "`n")[0]).Trim() } }
    }
    # filter in the event log itself (a busy PC has thousands of WER reports; a client-side cap would hide old GPU hangs)
    $ms = [int64]((Get-Date) - $since).TotalMilliseconds
    $xp = "*[System[Provider[@Name='Windows Error Reporting'] and EventID=1001 and TimeCreated[timediff(@SystemTime) <= $ms]]] and *[EventData[Data='LiveKernelEvent']] and *[EventData[Data='141' or Data='117']]"
    $wer = @(Get-WinEvent -LogName Application -FilterXPath $xp -ErrorAction SilentlyContinue)
    foreach ($e in $wer) {
        try {
            # Only GPU hang codes count: 141 = VIDEO_ENGINE_TIMEOUT_DETECTED, 117 = VIDEO_TDR_TIMEOUT_DETECTED.
            # Other LiveKernelEvent codes (193, 1a8, 1b8, ...) are routine software live dumps on healthy PCs.
            if ($e.Properties.Count -gt 5 -and [string]$e.Properties[2].Value -eq 'LiveKernelEvent' -and ([string]$e.Properties[5].Value).Trim() -match '^(0x)?0*(141|117)$') {
                $code = ([string]$e.Properties[5].Value).Trim()
                $out += [pscustomobject]@{ Time = $e.TimeCreated; Tag = ('Hardware/driver hang (LiveKernelEvent ' + $code + ')'); Sev = 'warn'; Id = 1001; Detail = ('LiveKernelEvent code ' + $code) }
            }
        } catch {}
    }
    return $out
}
$histSince = (Get-Date).AddDays(-60)
$EvHist = @(Get-EvList $histSince)
$EvTest = @($EvHist | Where-Object { $_.Time -ge $testStart })
$EvHist | Sort-Object Time | Select-Object Time, Tag, Id, Detail | Export-Csv (Join-Path $Out 'events-60days.csv') -NoTypeInformation -Encoding UTF8

$activated = $null
try {
    $lic = Get-CimInstance SoftwareLicensingProduct -Filter "PartialProductKey IS NOT NULL AND ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f'" -ErrorAction Stop | Select-Object -First 1
    $activated = ($lic.LicenseStatus -eq 1)
} catch {}

# ================================================================= manual questions
$Q = [ordered]@{}
if (-not $NoPrompt) {
    Head 'Three quick questions (what YOU saw)'
    $Q['artifacts'] = Ask 'During the furry donut test, did you see sparkles, flashing dots, coloured lines, or a black screen? (y or 1 = yes, n or 0 = no)' 'n'
    $Q['noise'] = Ask 'Any grinding / rattling fan noise, clicking, or burning smell? (y or 1 = yes, n or 0 = no)' 'n'
    $Q['restart'] = Ask 'Did the screen freeze or the PC restart at any point? (y or 1 = yes, n or 0 = no)' 'n'
}

# ================================================================= ANALYSIS
Head 'Analysing'
# ---- write HWiNFO samples CSV
if ($Hw.Rows.Count) {
    $sb = New-Object System.Text.StringBuilder
    $cols = $Hw.AllKeys.ToArray()
    [void]$sb.AppendLine(('"Time","Phase",' + (($cols | ForEach-Object { '"' + ($_ -replace '"', "'") + ' [' + $Hw.Units[$_] + ']"' }) -join ',')))
    foreach ($r in $Hw.Rows) {
        $vals = foreach ($c in $cols) { if ($r.V.ContainsKey($c)) { ([double]$r.V[$c]).ToString('0.###', $Inv) } else { '' } }
        [void]$sb.AppendLine(('"' + $r.T.ToString('HH:mm:ss', $Inv) + '","' + $r.Phase + '",' + ($vals -join ',')))
    }
    [IO.File]::WriteAllText((Join-Path $Out 'hwinfo-sensors.csv'), $sb.ToString(), (New-Object Text.UTF8Encoding($true)))
}
function HwSeries($keys, [string[]]$phases, [string]$combine = 'max') {
    $keys = @($keys | Where-Object { $_ })
    if ($keys.Count -eq 0) { return @() }
    $o = @()
    foreach ($r in $Hw.Rows) {
        if ($phases -and ($phases -notcontains $r.Phase)) { continue }
        $vals = @(); foreach ($k in $keys) { if ($r.V.ContainsKey($k)) { $vals += $r.V[$k] } }
        if ($vals.Count -eq 0) { continue }
        $m = $vals | Measure-Object -Maximum -Minimum -Average
        if ($combine -eq 'max') { $o += $m.Maximum } elseif ($combine -eq 'min') { $o += $m.Minimum } else { $o += $m.Average }
    }
    return $o
}
# ---- nvidia-smi rows
$Smi = @()
$smiRaw = Join-Path $Out 'nvidia-smi-raw.csv'
if (Test-Path $smiRaw) {
    Get-Content $smiRaw | Add-Content $smiFile
    foreach ($ln in Get-Content $smiRaw) {
        $v = $ln -split ',\s*'
        if ($v.Count -lt 15) { continue }
        $t = $null
        try { $t = [datetime]::ParseExact($v[0].Trim(), 'yyyy/MM/dd HH:mm:ss.fff', $Inv) } catch { continue }
        $ph = ''
        foreach ($p in $Phases) { if ($t -ge $p.Start -and $p.End -and $t -lt $p.End) { $ph = $p.Name } }
        $Smi += [pscustomobject]@{ T = $t; Phase = $ph; Temp = (ToD $v[1]); Power = (ToD $v[2]); Clk = (ToD $v[3]); MemClk = (ToD $v[4]); Util = (ToD $v[5]); Gen = (ToD $v[6]); Width = (ToD $v[7]); Fan = (ToD $v[8]); Limit = (ToD $v[9]); PwrCap = ($v[10] -match '^Active'); SwTherm = ($v[11] -match '^Active'); HwTherm = ($v[12] -match '^Active'); HwSlow = ($v[13] -match '^Active'); PwrBrake = ($v[14] -match '^Active') }
    }
    Remove-Item $smiRaw -ErrorAction SilentlyContinue
}
function SmiPh([string[]]$phases) { return @($Smi | Where-Object { $phases -contains $_.Phase }) }
# ---- FurMark CSV (backup for hot spot / VRAM temp)
$FmRows = @()
if (Test-Path $fmCsv) {
    try {
        $FmRows = @(Import-Csv $fmCsv | ForEach-Object {
                $o = @{}; foreach ($pp in $_.PSObject.Properties) { $o[$pp.Name.Trim()] = $pp.Value.Trim() }
                [pscustomobject]@{ Name = $o['gpu_name']; Temp = (ToD $o['gpu_temp']); Hot = (ToD $o['gpu_hotspot']); Vram = (ToD $o['vram_temp']); Usage = (ToD $o['gpu_usage']); Clk = (ToD $o['gpu_core_clock']); Power = (ToD $o['gpu_power']) }
            } | Where-Object { $_.Name -match 'NVIDIA|GeForce|Radeon RX|Arc' -and $_.Usage -gt 50 })
    } catch {}
}

$load = @('Full load'); $hot = @('Full load', 'VRAM test')
$S = 'Is this test valid?'
# ----------------------------------------------------- validity
$valid = $true
foreach ($x in $pre) {
    $st = 'ok'; if (-not $x.Ok) { $st = 'warn'; if ($x.Key -ne 'bgload' -or $x.Load -ge 25) { $valid = $false } }
    Add-Check $S $x.Text '' '' $st $(if ($x.Ok) { '' } else { $x.Fix })
}
if ($aborted) { $valid = $false; Add-Check $S 'Test finished' 'No - interrupted' 'Yes' 'flag' 'The run was stopped before the end. Re-run.' }
foreach ($mk in $missing) { $valid = $false; Add-Check $S ('Test program available: ' + $ToolNames[$mk]) 'NO - not downloaded' 'available' 'warn' 'That part of the test was skipped, so this report does not cover it. Run again with internet access and let the tool download it.' }
foreach ($nr in $NotRun) { $valid = $false; Add-Check $S ('Test program started: ' + $nr) 'NO - Windows or antivirus blocked it' 'started' 'warn' 'That part of the test did not run, so its results are missing. Allow it (SmartScreen: More info > Run anyway) and re-run.' }
# GPU load: ignore FurMark's first 10 s warm-up, judge by the median (robust to short CPU-contention dips)
$fmT0 = $(if ($script:fmStart) { $script:fmStart.AddSeconds(10) } else { [datetime]::MinValue })
$gu = @((SmiPh $load) | Where-Object { $_.T -ge $fmT0 -and $null -ne $_.Util } | ForEach-Object { $_.Util } | Sort-Object)
if ($gu.Count) {
    $gMed = $gu[[int][math]::Floor($gu.Count / 2)]
    $st = 'ok'; if ($gMed -lt 85) { $st = 'warn'; $valid = $false }
    Add-Check $S 'Graphics card was fully loaded during the stress' ((F $gMed) + '% (median)') '85%+' $st 'If low, FurMark ran on the wrong GPU or was minimised: results do not show the card at its worst.'
} elseif ($fm) { $valid = $false; Add-Check $S 'Graphics card load during the stress' 'not measured' 'measured' 'warn' 'No nvidia-smi data during the stress, so GPU temperatures/power are missing.' }
# CPU load: skip Cinebench's start-up (scene loading) - measure from the first sample at 90%+
$cl = @(HwSeries @($K.CpuLoad) @('CPU score') 'avg')
if ($cl.Count) {
    $i0 = 0; while ($i0 -lt $cl.Count -and $cl[$i0] -lt 90) { $i0++ }
    if ($i0 -lt $cl.Count) { $cl = @($cl[$i0..($cl.Count - 1)]) }
    $cpuLoadS = Stat $cl
    $st = 'ok'; if ($cpuLoadS.Avg -lt 85) { $st = 'warn'; $valid = $false }
    Add-Check $S 'CPU was fully loaded during the score run' ((F $cpuLoadS.Avg) + '% average while rendering') '85%+' $st 'If low, something limited Cinebench (power saving, background app).'
}
# HWiNFO must have kept sampling through the load phases
if ($Hw.Rows.Count) {
    foreach ($ph in ($Phases | Where-Object { $_.End -and $_.Name -in @('CPU score', 'Full load', 'VRAM test') })) {
        $n = @($Hw.Rows | Where-Object { $_.Phase -eq $ph.Name }).Count
        $exp = ($ph.End - $ph.Start).TotalSeconds / 2
        if ($exp -ge 5 -and $n -lt 0.7 * $exp) { $valid = $false; Add-Check $S ('Sensor data during ' + $ph.Name) ([string]$n + ' of ~' + [int]$exp + ' samples') 'complete' 'warn' 'HWiNFO stopped sending data, so temperatures for this step are incomplete. Re-run.' }
    }
}
Add-Check $S 'Sensor data from HWiNFO' $(if ($Hw.Rows.Count) { ([string]$Hw.Rows.Count + ' samples') } else { 'none' }) 'samples every 2 s' $(if ($Hw.Rows.Count) { 'ok' } else { 'warn' }) 'Without it, CPU temperature, hot spot, 16-pin voltage and the WHEA counter are not measured.'
Add-Check $S 'Profile used for expected numbers' $Prof.name '' $(if ($ProfMatched) { 'ok' } else { 'warn' }) $(if ($ProfMatched) { '' } else { 'This CPU+GPU pair does not match any saved profile. If you expected the Haraj build (9800X3D + RTX 4090), the hardware is NOT what was advertised.' })

# ----------------------------------------------------- identity / listing match
$S = 'Is it the advertised hardware?'
Add-Check $S 'CPU' $Sys.CpuName '' 'info' ''
Add-Check $S 'Graphics card' ($Gpu.Name + '  (' + (F ($Gpu.VramMiB / 1024) '0') + ' GB, vBIOS ' + $Gpu.Vbios + ', driver ' + $Gpu.Driver + ')') '' 'info' ''
if ($Prof.gpu.vram_gb -and $Gpu.VramMiB) {
    $gb = $Gpu.VramMiB / 1024
    $st = 'ok'; if ([math]::Abs($gb - $Prof.gpu.vram_gb) -gt 1) { $st = 'flag' }
    Add-Check $S 'Graphics memory amount' ((F $gb '0.0') + ' GB') ([string]$Prof.gpu.vram_gb + ' GB') $st 'A different amount means a different or modified card.'
}
if ($Prof.listing.gpu_subvendor -and $Gpu.SubVendor) {
    $st = 'ok'; if ($Gpu.SubVendor -ne $Prof.listing.gpu_subvendor) { $st = 'flag' }
    Add-Check $S 'Card maker (from the card''s own ID)' ($Gpu.SubId + ' -> vendor ' + $Gpu.SubVendor) ($Prof.listing.gpu_subvendor_name + ' (' + $Prof.listing.gpu_subvendor + ')') $st 'Read from the card chip, so a swapped card shows up here even if the box matches.'
}
if ($Prof.listing.board_contains) {
    $st = 'ok'; if ($Sys.Board -notlike ('*' + $Prof.listing.board_contains + '*')) { $st = 'warn' }
    Add-Check $S 'Motherboard' $Sys.Board $Prof.listing.board_contains $st ''
} else { Add-Check $S 'Motherboard' $Sys.Board '' 'info' '' }
Add-Check $S 'BIOS' ($Sys.Bios + '  (' + $Sys.BiosDate + ')') '' 'info' 'Very old BIOS on a new-gen board = never updated. Not a defect.'
$dm = @($Prof.listing.drive_models)
if ($dm.Count) {
    $models = @($Drives | ForEach-Object { $_.Model })
    $missingD = @()
    foreach ($g in ($dm | Group-Object)) {
        $have = @($models | Where-Object { $_ -like ('*' + $g.Name + '*') }).Count
        if ($have -lt $g.Count) { $missingD += ($g.Name + ' x' + $g.Count + ' (found ' + $have + ')') }
    }
    $st = 'ok'; if ($missingD.Count) { $st = 'warn' }
    Add-Check $S 'Drives match the listing' (($models | Where-Object { $_ }) -join ', ') ($dm -join ', ') $st $(if ($missingD.Count) { 'Missing: ' + ($missingD -join '; ') } else { '' })
}
$wst = 'info'; $wnote = ''
if ($activated -eq $false) { $wst = 'warn'; $wnote = 'Windows is not activated. Ask whether a licence is included.' }
Add-Check $S 'Windows' ($Sys.Windows + $(if ($activated) { ', activated' } elseif ($activated -eq $false) { ', NOT activated' } else { '' })) '' $wst $wnote
$instDays = ((Get-Date) - $Sys.InstallDate).TotalDays
$ist = 'info'; $inote = 'Crash history below only covers time since this date.'
if ($instDays -lt 14) { $ist = 'warn'; $inote = 'Windows was installed very recently, so crash/error history is wiped. Ask why (normal before a sale, but it hides the past).' }
Add-Check $S 'Windows installed on' ($Sys.InstallDate.ToString('yyyy-MM-dd', $Inv) + ' (' + (F $instDays) + ' days ago)') '' $ist $inote

# ----------------------------------------------------- overclock / tampering
$S = 'Overclock / tampering signs'
if ($Gpu.PowerDefault -and $Gpu.PowerEnforced) {
    $diff = $Gpu.PowerEnforced - $Gpu.PowerDefault
    $st = 'ok'; $note = 'Power limit at factory setting.'
    if ($diff -gt 3) { $st = 'warn'; $note = ('Power limit raised by ' + (F (100 * $diff / $Gpu.PowerDefault)) + '% (someone moved the power slider up in Afterburner / GIGABYTE Control Center). Ask how long it ran like that.') }
    if ($diff -gt 3 -and [bool](Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)) { $st = 'info'; $note = 'Laptop: NVIDIA Dynamic Boost raises this limit automatically when the CPU is idle. Normal, not an overclock.' }
    if ($diff -lt -3) { $st = 'info'; $note = 'Power limit LOWERED (undervolt/efficiency tuning). Harmless, but the stress numbers will be lower than stock.' }
    Add-Check $S 'Graphics card power limit' ((F $Gpu.PowerEnforced) + ' W (default ' + (F $Gpu.PowerDefault) + ' W, max ' + (F $Gpu.PowerMax) + ' W)') 'equal to default' $st $note
}
$gclk = Stat (@($Smi | Where-Object { $_.Phase -ne '' }) | ForEach-Object { $_.Clk })
if ($gclk) {
    $st = 'info'; $note = 'Highest clock seen anywhere in the test.'
    if ($Prof.gpu.clock_oc_mhz) {
        $st = 'ok'
        if ($gclk.Max -gt $Prof.gpu.clock_oc_mhz) { $st = 'warn'; $note = 'Clock above the normal factory range: a clock offset (overclock) is probably applied.' }
    }
    Add-Check $S 'Graphics card highest clock' ((F $gclk.Max) + ' MHz') $(if ($Prof.gpu.clock_oc_mhz) { 'under ' + $Prof.gpu.clock_oc_mhz + ' MHz' } else { '' }) $st $note
}
$coreKeys = Find-HwKeys '^Core \d+ Clock' '(?i)CPU'
$cclk = Stat (HwSeries $coreKeys $null 'max')
if ($cclk) {
    $st = 'info'; $note = 'Highest single-core clock seen (light-load boost).'
    if ($Prof.cpu.boost_oc_mhz) {
        $st = 'ok'
        if ($cclk.Max -gt $Prof.cpu.boost_oc_mhz) { $st = 'warn'; $note = ('Above the stock boost of ~' + $Prof.cpu.boost_stock_mhz + ' MHz: Precision Boost Overdrive / boost override is on. Not dangerous on this CPU, but ask, and it explains a higher score.') }
    }
    Add-Check $S 'CPU highest core clock' ((F $cclk.Max) + ' MHz') $(if ($Prof.cpu.boost_oc_mhz) { 'up to ~' + $Prof.cpu.boost_stock_mhz + ' MHz' } else { '' }) $st $note
}
if ($Prof.cpu.cb23_oc_above -and $cbSingle) {
    $st = 'ok'; $note = ''
    if ($cbSingle -gt $Prof.cpu.cb23_oc_above) { $st = 'warn'; $note = 'Score above a stock chip: CPU is overclocked (PBO). Fine if stable, but ask.' }
    Add-Check $S 'CPU score vs stock' (F $cbSingle) ('stock is under ' + $Prof.cpu.cb23_oc_above) $st $note
}
if ($Prof.ram.speed_mts -and $Sys.RamConfigured) {
    $st = 'ok'; $note = 'RAM profile (EXPO/XMP) is on.'
    if ($Sys.RamConfigured -lt ($Prof.ram.speed_mts - 100)) { $st = 'warn'; $note = ('RAM runs at ' + $Sys.RamConfigured + ' instead of ' + $Prof.ram.speed_mts + ': EXPO/XMP is OFF in BIOS. Not a defect, but ask why - sometimes it was turned off because it crashed.') }
    if ($Sys.RamConfigured -gt ($Prof.ram.speed_mts + 100)) { $st = 'info'; $note = 'RAM runs faster than its rated profile (manual overclock).' }
    Add-Check $S 'RAM speed' ([string]$Sys.RamConfigured + ' MT/s') ([string]$Prof.ram.speed_mts + ' MT/s') $st $note
}
Add-Check $S 'Tuning apps running' $(if ($ocRunning.Count) { $ocRunning -join ', ' } else { 'none found' }) '' $(if ($ocRunning.Count) { 'info' } else { 'ok' }) 'These apps are how overclocks are applied. Their presence is not bad by itself.'

# ----------------------------------------------------- CPU
$S = 'CPU'
if ($cbSingle) {
    $st = 'info'; $note = ''
    if ($Prof.cpu.cb23_min_ok) {
        $st = 'ok'
        if ($cbSingle -lt $Prof.cpu.cb23_min_ok) { $st = 'warn'; $note = 'Slower than it should be: check power mode, cooler mounting/pump, background apps. Re-run once to confirm.' }
        if ($Prof.cpu.cb23_flag_below -and $cbSingle -lt $Prof.cpu.cb23_flag_below) { $st = 'flag'; $note = 'Much slower than this CPU should be: overheating/throttling or a weak/faulty cooler.' }
    }
    $exp = ''; if ($Prof.cpu.cb23_min_ok) { $exp = ([string]$Prof.cpu.cb23_min_ok + ' - ' + [string]$Prof.cpu.cb23_oc_above) }
    Add-Check $S 'Cinebench R23 multi-core score' (F $cbSingle) $exp $st $note
} else { Add-Check $S 'Cinebench R23 multi-core score' 'not measured' '' 'warn' 'Cinebench did not return a score.' }
if ($cbLoopVals.Count -ge 2) {
    $first = $cbLoopVals[0]; $lastv = $cbLoopVals[$cbLoopVals.Count - 1]
    $drop = 100 * ($first - $lastv) / $first
    $st = 'ok'; $note = 'Scores stay steady as it heats up = cooling keeps up.'
    if ($drop -gt 5) { $st = 'warn'; $note = 'Score fell as the PC heated up: cooling cannot keep up (throttling).' }
    Add-Check $S 'Score consistency under full load' (($cbLoopVals | ForEach-Object { F $_ }) -join ' -> ') 'drop under 5% (lower than the solo score is normal: the GPU test shares the CPU)' $st $note
}
$ct = Stat (HwSeries @($K.CpuTemp) @('CPU score', 'Full load') 'max')
if ($ct) {
    $st = 'ok'; $note = ''
    if ($ct.Max -ge $Prof.cpu.temp_warn) { $st = 'warn'; $note = 'Running hot. Check the AIO pump is running and radiator fans spin.' }
    if ($ct.Max -ge $Prof.cpu.temp_flag) { $st = 'flag'; $note = 'At the CPU''s limit: cooler failing, badly mounted, or pump dead.' }
    # With PBO on, the CPU is designed to boost until it reaches its temperature limit - judge the cooler by the score instead
    $pbo = ($cbSingle -and $Prof.cpu.cb23_oc_above -and $cbSingle -gt $Prof.cpu.cb23_oc_above) -or ($cclk -and $Prof.cpu.boost_oc_mhz -and $cclk.Max -gt $Prof.cpu.boost_oc_mhz)
    if ($st -eq 'flag' -and $pbo -and $cbSingle -and $Prof.cpu.cb23_min_ok -and $cbSingle -ge $Prof.cpu.cb23_min_ok) { $st = 'warn'; $note = 'PBO (overclock) is on: it is designed to run up to the temperature limit. The score is normal, so the cooler is coping. Ask about the overclock.' }
    Add-Check $S 'CPU max temperature (Tctl/Tdie)' ((F $ct.Max) + ' C') ('under ' + $Prof.cpu.temp_warn + ' C') $st $note
} else { Add-Check $S 'CPU max temperature' 'not measured' '' 'warn' 'No HWiNFO data.' }
$ci = Stat (HwSeries @($K.CpuTemp) @('Idle') 'avg')
if ($ci) { Add-Check $S 'CPU idle temperature' ((F $ci.Avg) + ' C') '30-50 C' $(if ($ci.Avg -gt 60) { 'warn' } else { 'ok' }) 'High idle temperature = poor cooler contact or a background app.' }
$cc = Stat (HwSeries @($K.CpuTemp) @('Cool-down') 'min')
if ($cc -and $ct) { Add-Check $S 'Cool-down: temperature after load' ((F $cc.Min) + ' C (from ' + (F $ct.Max) + ' C)') 'drops quickly' $(if (($ct.Max - $cc.Min) -lt 10) { 'warn' } else { 'ok' }) 'A slow drop means the cooler is saturated.' }
$cp = Stat (HwSeries @($K.CpuPower) @('CPU score') 'avg')
if ($cp) { Add-Check $S 'CPU power during score run' ((F $cp.Avg) + ' W average') '' 'info' 'Useful for comparing two runs.' }
$atLimit = 0
$tlKey = Find-HwKey '^Thermal Limit$' '(?i)CPU'
$tl = HwSeries @($tlKey) @('CPU score', 'Full load') 'max'
if ($tl.Count) {
    $atLimit = 100 * @($tl | Where-Object { $_ -ge 98 }).Count / $tl.Count
    $st = 'ok'; $note = 'CPU stayed below its temperature limit.'
    if ($atLimit -gt 30) { $st = 'warn'; $note = 'CPU sat at its temperature limit and slowed itself to stay there. On a desktop: AIO pump, radiator fans or cooler mounting. On a laptop: dust in the fans, dried paste, or a quiet fan mode.' }
    Add-Check $S 'Time spent at the CPU temperature limit' ((F $atLimit) + '% of the load time') 'under 30%' $st $note
    if ($atLimit -gt 30 -and $cbSingle -and $Prof.cpu.cb23_min_ok -and $cbSingle -lt $Prof.cpu.cb23_min_ok) {
        $sc = $Checks | Where-Object { $_.Name -eq 'Cinebench R23 multi-core score' } | Select-Object -First 1
        if ($sc) { $sc.Note = 'Low score explained by heat: the CPU hit its temperature limit (see below). Cooling problem, not a weak chip.' }
    }
}
$thr = @(Find-HwKeys '(?i)thermal throttling' '(?i)CPU')
if ($thr.Count) {
    $ts = Stat (HwSeries $thr @('CPU score', 'Full load') 'max')
    if ($ts) { Add-Check $S 'CPU thermal throttling' $(if ($ts.Max -gt 0) { 'Yes' } else { 'No' }) 'No' $(if ($ts.Max -gt 0) { 'warn' } else { 'ok' }) 'Yes = the CPU slowed itself down because it got too hot.' }
}
# SMT (2 threads per core) switched off in BIOS lowers the multi-core score ~20% by itself
$smtOff = ($Prof.cpu.threads -and $Sys.Threads -and $Sys.Threads -lt $Prof.cpu.threads)
if ($Prof.cpu.threads) { Add-Check $S 'CPU threads (logical processors)' ([string]$Sys.Cores + ' cores / ' + $Sys.Threads + ' threads') ([string]$Prof.cpu.threads + ' threads') $(if ($smtOff) { 'warn' } else { 'ok' }) $(if ($smtOff) { 'SMT is switched off in BIOS (e.g. GIGABYTE "X3D Turbo Mode"). Lowers the multi-core score by about 20%. A setting, not a defect.' } else { '' }) }
# A low score is only blamed on cooling if the CPU actually ran hot
$sc = $Checks | Where-Object { $_.Name -eq 'Cinebench R23 multi-core score' -and $_.Status -in @('warn', 'flag') } | Select-Object -First 1
if ($sc) {
    $ranHot = ($ct -and $ct.Max -ge $Prof.cpu.temp_warn) -or ($atLimit -gt 30)
    if ($smtOff) { $sc.Status = 'warn'; $sc.Note = 'Low because SMT is off (see the threads row), not because of a fault. Turn it on in BIOS and re-run to see the real score.' }
    elseif ($ct -and -not $ranHot) { $sc.Status = 'warn'; $sc.Note = 'Low, but temperatures were fine - so it is held back by a setting (BIOS Eco Mode / power limits, Windows power mode) or background load, not by the cooler. Check BIOS and re-run.' }
}

# ----------------------------------------------------- GPU
$S = 'Graphics card'
$gl = SmiPh $load
$gt = Stat ($gl | ForEach-Object { $_.Temp })
if (-not $gt) { $gt = Stat (HwSeries @($K.GpuTemp) $load 'max') }
if ($gt) {
    $st = 'ok'; $note = ''
    if ($gt.Max -ge $Prof.gpu.temp_warn) { $st = 'warn'; $note = 'Hot: dusty heatsink, weak case airflow, or dried thermal paste.' }
    if ($gt.Max -ge $Prof.gpu.temp_flag) { $st = 'flag'; $note = 'Too hot for this card: cooler problem.' }
    Add-Check $S 'GPU max temperature' ((F $gt.Max) + ' C') ('under ' + $Prof.gpu.temp_warn + ' C') $st $note
}
$hsKey = Find-HwKey '^GPU Hot ?Spot Temperature$' $NvRx
$hs = Stat (HwSeries @($hsKey) $hot 'max')
if (-not $hs -and $FmRows.Count) { $hs = Stat ($FmRows | ForEach-Object { $_.Hot } | Where-Object { $_ -gt 0 }) }
if ($hs) {
    $st = 'ok'; $note = ''
    if ($hs.Max -ge $Prof.gpu.hotspot_warn) { $st = 'warn'; $note = 'Hot spot high.' }
    if ($hs.Max -ge $Prof.gpu.hotspot_flag) { $st = 'flag'; $note = 'Hot spot far too high: thermal paste/pads failing.' }
    Add-Check $S 'GPU hot spot max' ((F $hs.Max) + ' C') ('under ' + $Prof.gpu.hotspot_warn + ' C') $st $note
    if ($gt) {
        $delta = $hs.Max - $gt.Max
        $st = 'ok'; $note = 'Small gap = paste spread well.'
        if ($delta -ge $Prof.gpu.hotspot_delta_warn) { $st = 'warn'; $note = 'Big gap between core and hot spot: paste drying out or cooler not pressing evenly.' }
        if ($delta -ge $Prof.gpu.hotspot_delta_flag) { $st = 'flag'; $note = 'Very big gap: cooler contact problem (repaste needed, or card was opened badly).' }
        Add-Check $S 'Hot spot minus core temperature' ((F $delta) + ' C') ('under ' + $Prof.gpu.hotspot_delta_warn + ' C') $st $note
    }
} else { Add-Check $S 'GPU hot spot' 'not measured' '' 'info' 'Needs HWiNFO (or FurMark log).' }
$mjKey = Find-HwKey '^GPU Memory Junction Temperature$' $NvRx
$mj = Stat (HwSeries @($mjKey) $hot 'max')
if (-not $mj -and $FmRows.Count) { $mj = Stat ($FmRows | ForEach-Object { $_.Vram } | Where-Object { $_ -gt 0 }) }
if ($mj -and $Prof.gpu.memjunction_warn) {
    $st = 'ok'; $note = ''
    if ($mj.Max -ge $Prof.gpu.memjunction_warn) { $st = 'warn'; $note = 'Memory chips hot: thermal pads ageing.' }
    if ($mj.Max -ge $Prof.gpu.memjunction_flag) { $st = 'flag'; $note = 'Memory chips too hot: pads failing (common on ex-mining cards).' }
    Add-Check $S 'GPU memory junction max' ((F $mj.Max) + ' C') ('under ' + $Prof.gpu.memjunction_warn + ' C') $st $note
} elseif ($mj) { Add-Check $S 'GPU memory junction max' ((F $mj.Max) + ' C') '' 'info' '' }
$gp = Stat ($gl | ForEach-Object { $_.Power })
if ($gp) {
    $lim = $Gpu.PowerEnforced
    $st = 'info'; $note = 'FurMark normally pins the card at its power limit.'
    if ($lim -and $gp.Avg -lt 0.8 * $lim) { $note = 'Card stayed well under its power limit: it was held back by temperature or something else - see throttling below.' }
    Add-Check $S 'GPU power under full load' ((F $gp.Avg) + ' W average, ' + (F $gp.Max) + ' W peak') $(if ($lim) { 'about ' + (F $lim) + ' W (its limit)' } else { '' }) $st $note
}
$gc = Stat ($gl | ForEach-Object { $_.Clk })
if ($gc) { Add-Check $S 'GPU clock under full load' ((F $gc.Avg) + ' MHz average') '' 'info' 'FurMark is power-limited, so clocks are lower than in games. Compare between runs, not to game numbers.' }
if ($gl.Count) {
    $n = $gl.Count
    $therm = 100 * @($gl | Where-Object { $_.HwTherm -or $_.SwTherm }).Count / $n
    $brake = 100 * @($gl | Where-Object { $_.HwSlow -or $_.PwrBrake }).Count / $n
    $cap = 100 * @($gl | Where-Object { $_.PwrCap }).Count / $n
    Add-Check $S 'Slowed down by heat (thermal limit)' ((F $therm) + '% of the time') 'about 0%' $(if ($therm -gt 5) { 'warn' } else { 'ok' }) 'The card lowered its speed because it was too hot.'
    Add-Check $S 'Emergency slowdown (hardware / power brake)' ((F $brake) + '% of the time') '0%' $(if ($brake -gt 1) { 'flag' } else { 'ok' }) 'Triggered by the card''s own protection: power connector, PSU, or VRM problem. Serious.'
    Add-Check $S 'Held at power limit' ((F $cap) + '% of the time') 'high is NORMAL in FurMark' 'info' 'Power limit is the expected limiter in this test.'
    $gen = Stat ($gl | ForEach-Object { $_.Gen }); $wid = Stat ($gl | ForEach-Object { $_.Width })
    if ($gen -and $wid) {
        $st = 'ok'; $note = ''
        if ($Prof.gpu.pcie_width -and $wid.Max -lt $Prof.gpu.pcie_width) {
            $st = 'warn'; $note = 'Fewer PCIe lanes than expected: card in the wrong slot, riser cable, or dirty slot.'
            $nvmeCount = @($Drives | Where-Object { $_.Interface -match 'NVM' }).Count
            if ($Prof.gpu.pcie_width_alt -and $wid.Max -eq $Prof.gpu.pcie_width_alt -and $nvmeCount -ge 3) { $st = 'info'; $note = $Prof.gpu.pcie_width_note }
        }
        if ($Prof.gpu.pcie_gen -and $gen.Max -lt $Prof.gpu.pcie_gen) { $st = 'warn'; $note = ($note + ' Lower PCIe generation than expected: riser cable or BIOS setting.').Trim() }
        $exp = ''; if ($Prof.gpu.pcie_gen) { $exp = ('Gen ' + $Prof.gpu.pcie_gen + ' x' + $Prof.gpu.pcie_width) }
        Add-Check $S 'PCIe link under load' ('Gen ' + (F $gen.Max) + ' x' + (F $wid.Max)) $exp $st $note
    }
}
$vKey = Find-HwKey '(?i)16-pin.*Voltage|HVPWR' $NvRx
$v16 = Stat (HwSeries @($vKey) $load 'min')
if ($v16 -and $Prof.gpu.v16pin_warn) {
    $st = 'ok'; $note = 'Healthy 12 V supply through the 16-pin connector.'
    if ($v16.Min -lt $Prof.gpu.v16pin_warn) { $st = 'warn'; $note = 'Voltage sags under load: check the 16-pin plug is pushed fully in; cable or PSU may be weak.' }
    if ($v16.Min -lt $Prof.gpu.v16pin_flag) { $st = 'flag'; $note = 'Big voltage sag: bad 16-pin cable/connector or PSU. Inspect the plug for melting.' }
    Add-Check $S '16-pin power connector voltage (lowest)' ((F $v16.Min '0.00') + ' V') ('above ' + $Prof.gpu.v16pin_warn + ' V') $st $note
}
$artLines = @()
if ($fmText) { $artLines = @(($fmText -split "`n") | Where-Object { $_ -match '(?i)artifact' -and $_ -notmatch '(?i)artifact scanner for GPU stability' }) }
$artFound = @($artLines | Where-Object { $_ -match '(?i)(detected|found|error|fail)' -and $_ -notmatch '(?i)\b0 artifact|no artifact' })
Add-Check $S 'FurMark artifact scanner' $(if ($artFound.Count) { ([string]$artFound.Count + ' artifact line(s)') } elseif ($fmText) { 'no artifacts reported' } else { 'not run' }) 'none' $(if ($artFound.Count) { 'flag' } elseif ($fmText) { 'ok' } else { 'warn' }) $(if ($artFound.Count) { ($artFound | Select-Object -First 3) -join ' / ' } else { 'Automatic check for rendering errors. Your own eyes (question below) count too.' })

# ----------------------------------------------------- VRAM
$S = 'Graphics memory (VRAM)'
if ($mtText) {
    $dev = ''; if ($mtText -match 'Standard \d+-minute test of \d+:\s*(.+)') { $dev = $Matches[1].Trim() }
    $errLines = @(($mtText -split "`n") | Where-Object { $_ -match '(?i)error' -and $_ -notmatch '(?i)no any errors' })
    $iters = ''; $im = [regex]::Matches($mtText, '(\d+) iteration'); if ($im.Count) { $iters = $im[$im.Count - 1].Groups[1].Value }
    $st = 'ok'; $note = 'No memory errors while hot.'
    if ($errLines.Count) { $st = 'flag'; $note = ('ERRORS: ' + (($errLines | Select-Object -First 2) -join ' / ')) }
    elseif (-not $iters) { $st = 'warn'; $note = 'Test did not report progress.' }
    elseif ($mtExitedEarly -and $mtText -notmatch 'PASS') { $st = 'warn'; $note = 'Test stopped on its own before the time was up.' }
    Add-Check $S 'VRAM error test (memtest_vulkan)' $(if ($errLines.Count) { [string]$errLines.Count + ' error line(s)' } else { '0 errors, ' + $iters + ' passes' }) '0 errors' $st $note
    if ($dev) {
        $st = 'ok'; if ($Gpu.Name -and $dev -notmatch [regex]::Escape(($Gpu.Name -replace '^NVIDIA ', ''))) { $st = 'warn' }
        Add-Check $S 'Card that was tested' $dev $Gpu.Name $st $(if ($st -eq 'warn') { 'memtest tested a different GPU (the built-in graphics?). Result does not cover the main card.' } else { '' })
    }
} else { Add-Check $S 'VRAM error test' 'not run' '' 'warn' '' }

# ----------------------------------------------------- RAM
$S = 'Memory (RAM)'
$st = 'info'; $note = $Sys.RamParts
if ($Prof.ram.total_gb) { $st = 'ok'; if ($Sys.RamTotalGB -ne $Prof.ram.total_gb) { $st = 'flag'; $note = ('Expected ' + $Prof.ram.total_gb + ' GB. ' + $Sys.RamParts) } }
if ($Prof.ram.modules -and $Sys.RamModules -and $Sys.RamModules -ne $Prof.ram.modules -and $st -eq 'ok') { $st = 'warn'; $note = ('Expected ' + $Prof.ram.modules + ' sticks (as listed), found ' + $Sys.RamModules + '. 1 stick = half the memory speed (single channel); 4 DDR5 sticks often cannot run at full speed. ' + $Sys.RamParts) }
Add-Check $S 'Installed RAM' ([string]$Sys.RamTotalGB + ' GB in ' + $Sys.RamModules + ' stick(s)') $(if ($Prof.ram.total_gb) { [string]$Prof.ram.total_gb + ' GB in ' + $Prof.ram.modules } else { '' }) $st $note

# ----------------------------------------------------- drives
$S = 'Drives'
foreach ($dr in $Drives) {
    $isKit = ($dr.Letters -and $kitDrive -and $dr.Letters -match [regex]::Escape($kitDrive) -and $dr.Interface -match 'USB|UAS')   # only skip the stick itself, never an internal drive
    if ($isKit) { Add-Check $S $dr.Model 'this is your USB stick' '' 'info' 'Ignored.'; continue }
    $issues = @(); $st = 'ok'
    if ($null -ne $dr.HealthPct) {
        if ($dr.HealthPct -lt $Prof.drives.health_warn) { $st = 'warn'; $issues += 'health under ' + $Prof.drives.health_warn + '%' }
        if ($dr.HealthPct -lt $Prof.drives.health_flag) { $st = 'flag' }
    }
    if ($dr.HealthText -match '(?i)caution|bad') { $st = 'flag'; $issues += 'CrystalDiskInfo says ' + $dr.HealthText }
    foreach ($pair in @(@('MediaErrors', 'media/data integrity errors'), @('Realloc', 'reallocated sectors'), @('Pending', 'pending sectors'), @('Uncorrect', 'uncorrectable sectors'))) {
        $val = $dr.($pair[0]); if ($val -and $val -gt 0) { $st = 'flag'; $issues += ([string]$val + ' ' + $pair[1]) }
    }
    if ($Prof.drives.hours_warn -and $dr.Hours -and $dr.Hours -gt $Prof.drives.hours_warn) { if ($st -eq 'ok') { $st = 'warn' }; $issues += ('more power-on hours than ' + $Prof.listing.claimed_age_months + ' months of normal use') }
    if ($Prof.drives.writes_tb_warn -and $dr.Writes -and ($dr.Writes / 1000) -gt $Prof.drives.writes_tb_warn) { if ($st -eq 'ok') { $st = 'warn' }; $issues += 'a lot of data written for its age' }
    $val = ('health ' + $dr.HealthText + ', ' + $(if ($null -ne $dr.Hours) { (F $dr.Hours) + ' h on' } else { 'hours n/a' }) + ', ' + $(if ($null -ne $dr.Writes) { (F ($dr.Writes / 1000) '0.0') + ' TB written' } else { 'writes n/a' }) + $(if ($dr.Temp) { ', ' + $dr.Temp + ' C' } else { '' }))
    $note = ($issues -join '; '); if ($dr.Unsafe) { $note = ($note + $(if ($note) { '; ' } else { '' }) + [string]$dr.Unsafe + ' unsafe shutdowns (power cuts / hard resets) - just context').Trim() }
    Add-Check $S ($dr.Model + ' (' + $dr.Size + ')') $val ('health ' + $Prof.drives.health_warn + '%+, 0 errors') $st $note
}
if ($Drives.Count -eq 0) { Add-Check $S 'Drive health' 'could not read' '' 'warn' 'Open CrystalDiskInfo manually.' }

# ----------------------------------------------------- stability
$S = 'Stability and error history'
$wheaKey = Find-HwKey '(?i)^Total Errors$' '(?i)WHEA'
$wh = Stat (HwSeries @($wheaKey) $null 'max')
$whMin = Stat (HwSeries @($wheaKey) $null 'min')
if ($wh) {
    $new = $wh.Max - $whMin.Min
    $st = 'ok'; if ($new -gt 0) { $st = 'flag'; if (@($EvTest | Where-Object { $_.Tag -like 'WHEA hardware*' }).Count -eq 0 -and @($EvTest | Where-Object { $_.Tag -like 'Corrected PCIe*' }).Count -gt 0) { $st = 'warn' } } elseif ($wh.Max -gt 0) { $st = 'warn' }
    Add-Check $S 'WHEA hardware errors (HWiNFO counter)' ((F $new) + ' during the test, ' + (F $wh.Max) + ' since boot') '0' $st 'WHEA = the CPU/RAM/PCIe reported a hardware error to Windows. Any during the test is serious.'
}
$evTestCount = $EvTest.Count
$evFlagTest = @($EvTest | Where-Object { $_.Sev -eq 'flag' -or $_.Tag -match 'TDR|nvlddmkm|LiveKernel' })
Add-Check $S 'Errors logged by Windows DURING this test' $(if ($evTestCount) { ($EvTest | Group-Object Tag | ForEach-Object { $_.Name + ' x' + $_.Count }) -join '; ' } else { 'none' }) 'none' $(if ($evFlagTest.Count) { 'flag' } elseif ($evTestCount) { 'warn' } else { 'ok' }) 'Hardware errors, driver crashes or resets while under load mean the PC is not stable.'
foreach ($g in ($EvHist | Where-Object { $_.Time -lt $testStart } | Group-Object Tag)) {
    $lastT = ($g.Group | Sort-Object Time | Select-Object -Last 1).Time
    $sev = ($g.Group | Select-Object -First 1).Sev
    $st = 'warn'; if ($sev -eq 'flag' -and $g.Count -ge 3) { $st = 'flag' }
    if ($g.Name -match 'Kernel-Power' -and $g.Count -le 2) { $st = 'info' }
    Add-Check $S ('Past 60 days: ' + $g.Name) ([string]$g.Count + ' time(s), last ' + $lastT.ToString('yyyy-MM-dd', $Inv)) '0' $st 'Ask the seller about it. A few after a power cut are normal; repeated ones are not.'
}
if (@($EvHist | Where-Object { $_.Time -lt $testStart }).Count -eq 0) { Add-Check $S 'Past 60 days: crashes / hardware errors' 'none logged' '0' 'ok' ('Since ' + $(if ($instDays -lt 60) { 'Windows install' } else { '60 days ago' }) + '.') }
if ($prevCrash) { Add-Check $S 'Previous run of this tool' ('did not finish (stopped during ' + $prevCrash.phase + ')') 'finished' 'flag' 'If nobody closed it, the PC crashed or restarted under load.' }
foreach ($qk in $Q.Keys) {
    $ans = [string]$Q[$qk]; $yes = ($ans -match '^(y|yes|1)$') -or ($ans -eq [string][char]0x063A)
    $txt = switch ($qk) { 'artifacts' { 'You saw visual glitches during the GPU test' } 'noise' { 'You heard bad fan noise / smelled burning' } 'restart' { 'Screen froze or PC restarted' } }
    Add-Check $S $txt $(if ($yes) { 'YES' } else { 'no' }) 'no' $(if ($yes) { 'flag' } else { 'ok' }) ''
}

# ================================================================= GOOD TO KNOW (facts only - never changes the verdict)
# Everything runs inside functions so short variable names cannot overwrite the script's own ($K, $D, $H ...).
# No serial numbers, user names or installed programs are collected here.
$Facts = New-Object System.Collections.Generic.List[object]
function Add-Fact($group, $name, $value, $note = '') {
    if ([string]::IsNullOrWhiteSpace([string]$value)) { return }
    $Facts.Add([pscustomobject]@{ Group = $group; Name = $name; Value = [string]$value; Note = $note })
}
function Span([timespan]$ts) {
    if ($ts.TotalMinutes -lt 60) { return ((F ([math]::Floor($ts.TotalMinutes))) + ' min') }
    if ($ts.TotalHours -lt 48) { return ((F ([math]::Floor($ts.TotalHours))) + ' h ' + $ts.Minutes + ' min') }
    return ((F ([math]::Floor($ts.TotalDays))) + ' days ' + $ts.Hours + ' h')
}
function Get-UsageFacts {
    $g = 'How much it has been used'
    $up = $testStart - $Sys.LastBoot
    $n = 'Time since Windows last fully started, measured when the test began. Sleep and Fast Startup shutdowns do not reset it.'
    if ($up.TotalMinutes -lt 60) { $n = 'It was started less than an hour before the test. Normal if it was switched on for you.' }
    Add-Fact $g 'On since the last restart' (Span $up) $n

    $main = @($Drives | Where-Object { $_.Letters -and $_.Letters -match [regex]::Escape($env:SystemDrive) }) | Select-Object -First 1
    $age = $Prof.listing.claimed_age_months
    if ($main -and $main.Hours) {
        $n = 'From the Windows drive, so it covers the life of that drive. Some drives do not count idle or sleep time, so the real figure can be higher.'
        Add-Fact $g 'Total hours switched on' ((F $main.Hours '#,0') + ' h') $n
        if ($age) { Add-Fact $g 'Average use per day' ((F ($main.Hours / ($age * 30.4)) '0.0') + ' h a day') ('If the PC really is ' + $age + ' months old, as the listing says.') }
    }
    if ($main -and $main.Starts -and $main.Hours) {
        $perStart = $main.Hours / $main.Starts
        # laptops power the drive down all the time, which makes this count meaningless (thousands of "starts" a year)
        if ($perStart -ge 0.5) { Add-Fact $g 'Times switched on' ((F $main.Starts '#,0') + ' times') ('About ' + (F $perStart '0.0') + ' h each time.') }
    }
    if ($main -and $main.Writes) {
        $n = ''
        if ($main.Hours) { $n = 'About ' + (F ($main.Writes / $main.Hours) '0.0') + ' GB per hour of use.' }
        if ($main.Reads) { $n = ((F ($main.Reads / 1000) '0.0') + ' TB read. ' + $n).Trim() }
        Add-Fact $g 'Written to the Windows drive' ((F ($main.Writes / 1000) '0.0') + ' TB') $n
    }
    # last 30 days from the event log (only as far back as the log or this Windows install goes)
    try {
        $oldest = (Get-WinEvent -LogName System -Oldest -MaxEvents 1 -ErrorAction Stop).TimeCreated
        $today = (Get-Date).Date; $used = 0; $span = 0
        for ($i = 0; $i -lt 30; $i++) {
            $a = $today.AddDays(-$i)
            if ($a.AddDays(1) -le $oldest) { break }
            $span++
            if (Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = $a; EndTime = $a.AddDays(1) } -MaxEvents 1 -ErrorAction SilentlyContinue) { $used++ }
        }
        if ($span) { Add-Fact $g 'Days used recently' ([string]$used + ' of the last ' + $span + ' days') 'Days on which Windows logged any activity, today included.' }
        # Kernel-Boot 27: 0 = full start, 1 = Fast Startup, 2 = back from hibernation
        $bt = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Boot'; Id = 27; StartTime = $today.AddDays(-29) } -ErrorAction SilentlyContinue | Where-Object { [int]$_.Properties[0].Value -in 0, 1 })
        if ($span -and $bt.Count) { Add-Fact $g 'Starts and restarts' ([string]$bt.Count + ' in ' + $span + ' days') 'Includes restarts for updates. Waking from sleep is not counted.' }
    } catch {}
    $wKey = Find-HwKey '^Wear Level$' '(?i)^Battery'
    $wear = Stat (HwSeries @($wKey) $null 'max')
    if ($wear) { Add-Fact $g 'Battery wear' ((F $wear.Max) + '%') 'How much of its original capacity the battery has lost.' }
}
function Get-InsideFacts {
    $g = 'What is inside'
    try {
        $arr = @(Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction Stop | Where-Object { $_.Use -eq 3 -or $null -eq $_.Use })
        $slots = ($arr | Measure-Object MemoryDevices -Sum).Sum
        if ($slots) { Add-Fact $g 'Memory slots' ([string]$mods.Count + ' of ' + $slots + ' used') $(if ($slots -gt $mods.Count) { 'There is room to add more later.' } else { 'All slots are used: an upgrade means replacing the sticks.' }) }
    } catch {}
    $parts = @($mods | Group-Object { ((([string]$_.Manufacturer) + ' ' + ([string]$_.PartNumber)) -replace '\s+', ' ').Trim() } | ForEach-Object { [string]$_.Count + 'x ' + $_.Name })
    Add-Fact $g 'Memory sticks' ($parts -join ', ') $(if ($parts.Count -gt 1) { 'The sticks are different models.' } elseif ($mods.Count -gt 1) { 'Matching sticks.' } else { '' })
    if ($nvsmi) {
        $q = (& $nvsmi -i 0 -q -d MEMORY 2>$null) -join "`n"
        if ($q -match 'BAR1 Memory Usage\s+Total\s+:\s+(\d+) MiB') {
            $bar = [double]$Matches[1]
            $on = ($Gpu.VramMiB -and $bar -ge 0.9 * $Gpu.VramMiB)
            Add-Fact $g 'Resizable BAR' $(if ($on) { 'On' } else { 'Off' }) $(if ($on) { 'Lets the CPU reach all of the graphics memory. A little extra speed in some games.' } else { 'A free BIOS setting that gives a little extra speed in some games.' })
        }
    }
    try {
        $vc = Get-CimInstance Win32_VideoController -ErrorAction Stop | Where-Object { $_.Name -eq $Gpu.Name } | Select-Object -First 1
        if ($vc -and $vc.DriverDate) { Add-Fact $g 'Graphics driver' ([string]$Gpu.Driver + ', ' + $vc.DriverDate.ToString('MMM yyyy', $Inv)) ((F ([math]::Max(0, ((Get-Date) - $vc.DriverDate).TotalDays))) + ' days old.') }
        if ($vc -and $vc.CurrentRefreshRate) { Add-Fact $g 'Screen during the test' ([string]$vc.CurrentHorizontalResolution + ' x ' + $vc.CurrentVerticalResolution + ', ' + $vc.CurrentRefreshRate + ' Hz') 'The main screen connected to the graphics card.' }
    } catch {}
    $sb = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction SilentlyContinue).UEFISecureBootEnabled
    if ($null -ne $sb) { Add-Fact $g 'Secure Boot' $(if ($sb -eq 1) { 'On' } else { 'Off' }) 'Some online games need it on. It is a BIOS setting.' }
    if ($isAdmin) {
        try {
            $tpm = Get-CimInstance -Namespace 'root\cimv2\security\microsofttpm' -ClassName Win32_Tpm -ErrorAction Stop | Select-Object -First 1
            if ($tpm) { Add-Fact $g 'Security chip (TPM)' ('Version ' + (([string]$tpm.SpecVersion) -split ',')[0]) 'Windows 11 needs version 2.0.' }
            else { Add-Fact $g 'Security chip (TPM)' 'Not found' 'Windows 11 needs it. Usually a BIOS setting.' }
        } catch {}
        try {
            $bl = Get-CimInstance -Namespace 'root\cimv2\security\microsoftvolumeencryption' -ClassName Win32_EncryptableVolume -ErrorAction Stop | Where-Object { $_.DriveLetter -eq $env:SystemDrive } | Select-Object -First 1
            if ($bl) { Add-Fact $g 'Windows drive encryption' $(if ($bl.ProtectionStatus -eq 1) { 'On (BitLocker)' } else { 'Off' }) $(if ($bl.ProtectionStatus -eq 1) { 'Get the recovery key from the seller, or reinstall Windows after buying.' } else { '' }) }
        } catch {}
    }
    try {
        $na = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.InterfaceDescription -notmatch '(?i)bluetooth|virtual|remote ndis' } | ForEach-Object { $_.InterfaceDescription + $(if ($_.Status -eq 'Up') { ' (connected, ' + $_.LinkSpeed + ')' } else { '' }) })
        Add-Fact $g 'Network' ($na -join '; ') ''
    } catch {}
    try {
        $vols = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop | Where-Object { $_.Size -and $_.DeviceID -ne $kitDrive } | ForEach-Object { $_.DeviceID + ' ' + (F ($_.FreeSpace / 1GB)) + ' of ' + (F ($_.Size / 1GB)) + ' GB' })
        Add-Fact $g 'Free space' ($vols -join '; ') ''
    } catch {}
    foreach ($dr in ($Drives | Where-Object { $_.Link -match '^PCIe' })) {
        $two = @($dr.Link -split '\s*\|\s*')
        $n = 'Firmware ' + $dr.Firmware + '.'
        if ($two.Count -eq 2 -and $two[0] -ne $two[1]) { $n = 'The drive can do ' + $two[1] + ': it is in a slower slot, or saving power. ' + $n } elseif ($two.Count -eq 2) { $n = 'Running at its full link speed. ' + $n }
        Add-Fact $g ('Link: ' + $dr.Model) $two[0] $n
    }
}
function Get-TestFacts {
    $g = 'During this test'
    $peak = 0; $cpuAt = 0; $gpuAt = 0; $wh = 0.0; $prev = $null
    if ($K.CpuPower -and $K.GpuPower) {
        foreach ($r in $Hw.Rows) {
            if (-not ($r.V.ContainsKey($K.CpuPower) -and $r.V.ContainsKey($K.GpuPower))) { continue }
            $sum = $r.V[$K.CpuPower] + $r.V[$K.GpuPower]
            if ($sum -gt $peak) { $peak = $sum; $cpuAt = $r.V[$K.CpuPower]; $gpuAt = $r.V[$K.GpuPower] }
            if ($prev) { $sec = ($r.T - $prev).TotalSeconds; if ($sec -gt 0 -and $sec -lt 30) { $wh += $sum * $sec / 3600 } }
            $prev = $r.T
        }
    }
    if ($peak -gt 0) {
        Add-Fact $g 'Highest CPU + graphics power' ((F $peak) + ' W') ('CPU ' + (F $cpuAt) + ' W + graphics card ' + (F $gpuAt) + ' W at the same moment. Fans, drives and the board add more on top.')
        Add-Fact $g 'Energy used by CPU + graphics' ((F $wh) + ' Wh') 'Over the whole test, idle and cool-down included.'
    }
    $fan = @()
    foreach ($fk in $Hw.AllKeys) {
        if ($Hw.Units[$fk] -ne 'RPM') { continue }
        $all = Stat (HwSeries @($fk) $null 'max'); if (-not $all -or $all.Max -le 0) { continue }
        $idle = Stat (HwSeries @($fk) @('Idle') 'avg')
        $nm = ($fk -split ' \| ', 2)[1]; if ($nm -notmatch '(?i)fan|pump') { $nm += ' fan' }
        $fan += ($nm + ' ' + $(if ($idle) { (F $idle.Avg) + ' -> ' } else { '' }) + (F $all.Max))
    }
    if ($fan.Count) { Add-Fact $g 'Fan speeds (idle -> highest)' (($fan -join '; ') + ' RPM') 'Fans should speed up under load. 0 at idle is normal for many graphics cards.' }
    $fmo = Get-Content (Join-Path $Out 'furmark-out.txt') -Raw -ErrorAction SilentlyContinue
    if ($fmo -match 'FPS \(min/avg/max\)\s*:\s*(\d+)\s*/\s*(\d+)\s*/\s*(\d+)') {
        $avgFps = $Matches[2]; $res = ''; if ($fmo -match 'resolution\s*:\s*(\d+x\d+)') { $res = ' at ' + $Matches[1] }
        Add-Fact $g 'FurMark speed' ($avgFps + ' FPS average') ('Measured' + $res + ' while the CPU was also fully loaded. Only useful for comparing runs of this tool, not game speed.')
    }
    $hotNow = Stat (HwSeries @($K.CpuTemp) @('Full load') 'avg'); $gpuNow = Stat (HwSeries @($K.GpuTemp) @('Full load') 'avg')
    if ($hotNow -and $gpuNow) { Add-Fact $g 'Average temperature under full load' ('CPU ' + (F $hotNow.Avg) + ' C, graphics ' + (F $gpuNow.Avg) + ' C') 'The highest values are in the sections above.' }
}
foreach ($part in 'Get-UsageFacts', 'Get-InsideFacts', 'Get-TestFacts') { try { & $part } catch { Say ('  (some extra facts could not be read: ' + $_.Exception.Message + ')') } }

# ================================================================= REPORT
$flags = @($Checks | Where-Object { $_.Status -eq 'flag' }).Count
$warns = @($Checks | Where-Object { $_.Status -eq 'warn' }).Count
$validTxt = $(if ($valid) { 'VALID' } else { 'NOT VALID' })
if (-not $valid) { $vClass = 'grey'; $vHead = 'Test not valid - fix the items in the first section and run it again'; $vSub = ('Even so: ' + $flags + ' red flag(s), ' + $warns + ' warning(s) found below.') }
elseif ($flags) { $vClass = 'red'; $vHead = ([string]$flags + ' red flag(s) found'); $vSub = '' }
elseif ($warns) { $vClass = 'amber'; $vHead = 'No red flags - ' + $warns + ' thing(s) to ask about'; $vSub = 'Nothing broken was found. The amber rows are questions or price points, not failures.' }
else { $vClass = 'green'; $vHead = 'All checks passed'; $vSub = 'Everything measured is within the normal range for this hardware.' }

function Icon($s) { switch ($s) { 'ok' { '&#x2705;' } 'warn' { '&#x26A0;&#xFE0F;' } 'flag' { '&#x1F6A9;' } default { '&#x2139;&#xFE0F;' } } }

# ---- chart (SVG)
$svg = ''
$series = @()
if ($Hw.Rows.Count -gt 3) {
    $t0 = $Hw.Rows[0].T
    $defs = @(@{ K = $K.CpuTemp; N = 'CPU'; C = '#e8743b' }, @{ K = $K.GpuTemp; N = 'GPU'; C = '#4a90d9' }, @{ K = $hsKey; N = 'GPU hot spot'; C = '#c0392b' }, @{ K = $mjKey; N = 'GPU memory'; C = '#8e44ad' })
    foreach ($dd in $defs) {
        if (-not $dd.K) { continue }
        $pts = @(); foreach ($r in $Hw.Rows) { if ($r.V.ContainsKey($dd.K)) { $pts += , @((($r.T - $t0).TotalSeconds), $r.V[$dd.K]) } }
        if ($pts.Count -gt 2) { $series += @{ N = $dd.N; C = $dd.C; P = $pts } }
    }
    $tMax = ($Hw.Rows[$Hw.Rows.Count - 1].T - $t0).TotalSeconds
}
if ($series.Count -and $tMax -gt 0) {
    $W = 920; $H = 240; $pl = 40; $pr = 10; $pt = 10; $pb = 26
    $yMin = 20; $yMax = 110
    function X($s) { return ($pl + ($W - $pl - $pr) * $s / $tMax).ToString('0.0', $Inv) }
    function Y($v) { $vv = [math]::Max($yMin, [math]::Min($yMax, $v)); return ($pt + ($H - $pt - $pb) * (1 - ($vv - $yMin) / ($yMax - $yMin))).ToString('0.0', $Inv) }
    $sv = New-Object System.Text.StringBuilder
    [void]$sv.Append('<svg viewBox="0 0 ' + $W + ' ' + $H + '" class="chart" role="img" aria-label="Temperatures over the test">')
    $shade = $true
    foreach ($ph in $Phases) {
        if (-not $ph.End) { continue }
        $a = ($ph.Start - $t0).TotalSeconds; $b = ($ph.End - $t0).TotalSeconds
        if ($b -le 0) { continue }; $a = [math]::Max(0, $a)
        $fill = $(if ($shade) { '#f1efe9' } else { '#faf9f6' }); $shade = -not $shade
        [void]$sv.Append('<rect x="' + (X $a) + '" y="' + $pt + '" width="' + ([double](X $b) - [double](X $a)).ToString('0.0', $Inv) + '" height="' + ($H - $pt - $pb) + '" fill="' + $fill + '"/>')
        [void]$sv.Append('<text x="' + (([double](X $a)) + 4).ToString('0', $Inv) + '" y="' + ($H - 9) + '" class="ph">' + (HtmlEnc $ph.Name) + '</text>')
    }
    foreach ($g in 30, 50, 70, 90, 110) { [void]$sv.Append('<line x1="' + $pl + '" x2="' + ($W - $pr) + '" y1="' + (Y $g) + '" y2="' + (Y $g) + '" class="grid"/><text x="' + ($pl - 6) + '" y="' + (([double](Y $g)) + 4).ToString('0', $Inv) + '" class="ax">' + $g + '</text>') }
    foreach ($ser in $series) {
        $pts2 = ($ser.P | ForEach-Object { (X $_[0]) + ',' + (Y $_[1]) }) -join ' '
        [void]$sv.Append('<polyline fill="none" stroke="' + $ser.C + '" stroke-width="1.8" points="' + $pts2 + '"/>')
    }
    [void]$sv.Append('</svg>')
    $legend = ($series | ForEach-Object { '<span class="lg"><i style="background:' + $_.C + '"></i>' + $_.N + '</span>' }) -join ''
    $svg = '<section><h2>Temperatures during the test (&deg;C)</h2><div class="legend">' + $legend + '</div>' + $sv.ToString() + '<p class="small">Healthy pattern: flat and cool at idle, rises then levels off under load (a plateau, not a line that keeps climbing), drops fast in cool-down.</p></section>'
}

$rowsHtml = New-Object System.Text.StringBuilder
foreach ($sec in ($Checks | Select-Object -ExpandProperty Section -Unique)) {
    $items = @($Checks | Where-Object { $_.Section -eq $sec })
    $nf = @($items | Where-Object { $_.Status -eq 'flag' }).Count; $nw = @($items | Where-Object { $_.Status -eq 'warn' }).Count
    $badge = ''; if ($nf) { $badge = '<span class="b red">' + $nf + ' red</span>' } ; if ($nw) { $badge += '<span class="b amber">' + $nw + ' ask</span>' }; if (-not $nf -and -not $nw) { $badge = '<span class="b green">OK</span>' }
    [void]$rowsHtml.Append('<section><h2>' + (HtmlEnc $sec) + ' ' + $badge + '</h2><table><thead><tr><th></th><th>Check</th><th>Measured</th><th>Expected</th><th>What it means</th></tr></thead><tbody>')
    foreach ($c in $items) {
        [void]$rowsHtml.Append('<tr class="' + $c.Status + '"><td class="ic">' + (Icon $c.Status) + '</td><td>' + (HtmlEnc $c.Name) + '</td><td class="val">' + (HtmlEnc $c.Value) + '</td><td class="exp">' + (HtmlEnc $c.Expected) + '</td><td class="note">' + (HtmlEnc $c.Note) + '</td></tr>')
    }
    [void]$rowsHtml.Append('</tbody></table></section>')
}
$factsHtml = ''
if ($Facts.Count) {
    $fb = New-Object System.Text.StringBuilder
    [void]$fb.Append('<section><h2>Good to know</h2><p class="small">Facts about this PC. They do not change the result above.</p>')
    foreach ($fg in ($Facts | Select-Object -ExpandProperty Group -Unique)) {
        [void]$fb.Append('<h3>' + (HtmlEnc $fg) + '</h3><div class="tiles">')
        foreach ($fi in ($Facts | Where-Object { $_.Group -eq $fg })) {
            [void]$fb.Append('<div class="tile"><div class="tn">' + (HtmlEnc $fi.Name) + '</div><div class="tv' + $(if ($fi.Value.Length -gt 26) { ' long' } else { '' }) + '">' + (HtmlEnc $fi.Value) + '</div>' + $(if ($fi.Note) { '<div class="tt">' + (HtmlEnc $fi.Note) + '</div>' } else { '' }) + '</div>')
        }
        [void]$fb.Append('</div>')
    }
    [void]$fb.Append('</section>')
    $factsHtml = $fb.ToString()
}
$files = (Get-ChildItem $Out -File | Where-Object { $_.Name -notmatch '^(report\.html|progress\.json)$' } | ForEach-Object { '<li>' + (HtmlEnc $_.Name) + '</li>' }) -join ''
$dur = [int](($testEnd - $testStart).TotalMinutes)
$html = @"
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>PC Test Report - $(HtmlEnc $env:COMPUTERNAME)</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
:root{--ink:#1d1b18;--mute:#6b665d;--line:#e4e0d6;--paper:#fbfaf7;--red:#b42318;--amber:#b54708;--green:#067647;--grey:#475467}
*{box-sizing:border-box}body{margin:0;background:var(--paper);color:var(--ink);font:15px/1.5 "Segoe UI",system-ui,sans-serif}
header{padding:28px 40px 18px;border-bottom:1px solid var(--line);background:#fff}
h1{font:600 26px/1.2 Bahnschrift,"Segoe UI",sans-serif;margin:0 0 6px;letter-spacing:.2px}
.meta{color:var(--mute);font-size:13px}
.verdict{margin:22px 40px 8px;padding:20px 24px;border-radius:10px;color:#fff}
.verdict h2{margin:0 0 4px;font:600 22px Bahnschrift,"Segoe UI",sans-serif}.verdict p{margin:0;opacity:.95}
.verdict.red{background:var(--red)}.verdict.amber{background:var(--amber)}.verdict.green{background:var(--green)}.verdict.grey{background:var(--grey)}
.counts{margin:0 40px 10px;color:var(--mute);font-size:13px}
main{padding:0 40px 40px;max-width:1280px}
section{margin-top:26px}h2{font:600 18px Bahnschrift,"Segoe UI",sans-serif;margin:0 0 8px}
table{width:100%;border-collapse:collapse;background:#fff;border:1px solid var(--line);border-radius:8px;overflow:hidden}
th{text-align:left;font-size:12px;text-transform:uppercase;letter-spacing:.5px;color:var(--mute);background:#f5f3ee;padding:8px 10px}
td{padding:9px 10px;border-top:1px solid var(--line);vertical-align:top}
td.ic{width:34px;font-size:17px}td.val{font-weight:600;white-space:nowrap}td.exp{color:var(--mute);font-size:13px}td.note{font-size:13.5px;color:#3d3a34}
tr.flag td{background:#fef3f2}tr.warn td{background:#fffaeb}
.b{font:600 12px "Segoe UI";padding:2px 8px;border-radius:20px;margin-left:8px;vertical-align:2px;color:#fff}.b.red{background:var(--red)}.b.amber{background:var(--amber)}.b.green{background:var(--green)}
.chart{width:100%;height:auto;background:#fff;border:1px solid var(--line);border-radius:8px}
.chart .grid{stroke:#e9e6de;stroke-width:1}.chart .ax{font:11px "Segoe UI";fill:#8a857b;text-anchor:end}.chart .ph{font:11px "Segoe UI";fill:#8a857b}
.legend{margin-bottom:6px}.lg{margin-right:16px;font-size:13px}.lg i{display:inline-block;width:14px;height:3px;margin-right:6px;vertical-align:middle}
.small{color:var(--mute);font-size:13px}.box{background:#fff;border:1px solid var(--line);border-radius:8px;padding:14px 18px}
.box li{margin:4px 0}
h3{font:600 14px Bahnschrift,"Segoe UI",sans-serif;margin:16px 0 8px;color:var(--mute)}
.tiles{display:grid;grid-template-columns:repeat(auto-fill,minmax(250px,1fr));gap:10px}
.tile{background:#fff;border:1px solid var(--line);border-radius:8px;padding:12px 14px;overflow-wrap:anywhere}
.tn{font-size:13px;color:var(--mute)}.tv{font:600 20px/1.3 Bahnschrift,"Segoe UI",sans-serif;margin:2px 0 4px}.tv.long{font-size:15px}.tt{font-size:12.5px;line-height:1.45;color:#3d3a34}
</style></head><body>
<header><h1>PC Test Report</h1>
<div class="meta">$(HtmlEnc $Sys.CpuName) &middot; $(HtmlEnc $Gpu.Name) &middot; $($Sys.RamTotalGB) GB RAM &middot; $(HtmlEnc $Sys.Board)<br>
$((Get-Date).ToString('yyyy-MM-dd HH:mm', $Inv)) &middot; $Mode test, $dur min &middot; profile: $(HtmlEnc $Prof.name) &middot; run is <b>$validTxt</b></div></header>
<div class="verdict $vClass"><h2>$(HtmlEnc $vHead)</h2>$(if ($vSub) { '<p>' + (HtmlEnc $vSub) + '</p>' })</div>
<div class="counts">&#x1F6A9; $flags red flag(s) &nbsp; &#x26A0;&#xFE0F; $warns to ask about &nbsp; &#x2705; $(@($Checks | Where-Object { $_.Status -eq 'ok' }).Count) passed &nbsp; &#x2139;&#xFE0F; info rows are facts, not judgements</div>
<main>
$svg
$($rowsHtml.ToString())
$factsHtml
<section><h2>How to read this - and when to trust it</h2><div class="box"><ul>
<li><b>Results move a little between runs.</b> Cinebench varies about &plusmn;2-3%, temperatures about &plusmn;3 &deg;C. Room temperature counts: a hot room adds roughly the same degrees to every temperature.</li>
<li><b>A result is wrong (not the PC's fault) when</b> the first section shows a problem: on battery, power-saving mode, monitor plugged into the motherboard, other programs busy, or the GPU not fully loaded. Fix and re-run.</li>
<li><b>Confirm a bad number by running again.</b> A real problem repeats. A one-off low score after a fresh boot (Windows updating in the background) usually does not.</li>
<li><b>Red rows are deal-breakers until explained</b> (errors, crashes, overheating, wrong hardware). <b>Amber rows</b> are questions or bargaining points.</li>
</ul></div></section>
<section><h2>Still check by eye (software can't see these)</h2><div class="box"><ul>
<li>16-pin power plug on the graphics card pushed fully in, no browning or melting on the plug or cable.</li>
<li>All radiator and case fans spin; AIO pump hum present; no liquid marks around the CPU block or tubes.</li>
<li>Serial number sticker on the graphics card matches its box and invoice. Warranty dates on invoices.</li>
<li>Dust level, bent pins/scratches, sag bracket, all boxes and accessories present, PSU model matches the listing.</li>
</ul></div></section>
<section><h2>Evidence files in this folder</h2><div class="box small"><ul>$files</ul><p>Folder: $(HtmlEnc $Out)</p></div></section>
</main></body></html>
"@
$reportPath = Join-Path $Out 'report.html'
[IO.File]::WriteAllText($reportPath, $html, (New-Object Text.UTF8Encoding($false)))
$Checks | Export-Csv (Join-Path $Out 'checks.csv') -NoTypeInformation -Encoding UTF8
$summary = [ordered]@{ computer = $env:COMPUTERNAME; mode = $Mode; valid = $valid; flags = $flags; warnings = $warns; profile = $Prof.id; system = $Sys; gpu = $Gpu; cinebench = $cbSingle; cinebench_loop = $cbLoopVals; good_to_know = $Facts; started = $testStart.ToString('s', $Inv); ended = $testEnd.ToString('s', $Inv) }
($summary | ConvertTo-Json -Depth 5) | Set-Content (Join-Path $Out 'summary.json') -Encoding UTF8
Save-Progress 'done' 'done'

Head 'RESULT'
$col = switch ($vClass) { 'red' { 'Red' } 'amber' { 'Yellow' } 'green' { 'Green' } default { 'Gray' } }
Say $vHead $col
if ($vSub) { Say $vSub }
foreach ($c in ($Checks | Where-Object { $_.Status -eq 'flag' })) { Say ('  RED  : ' + $c.Name + ' = ' + $c.Value) Red }
foreach ($c in ($Checks | Where-Object { $_.Status -eq 'warn' })) { Say ('  ASK  : ' + $c.Name + ' = ' + $c.Value) Yellow }
Say ''
Say ('Report: ' + $reportPath) Cyan
try { Start-Process $reportPath } catch {}
if ($hwStartedByUs) { Say 'HWiNFO is left open so you can look at the sensors yourself.' }
try { Stop-Transcript | Out-Null } catch {}
if (-not $NoPrompt) { [void](Read-Host 'Press Enter to close') }
