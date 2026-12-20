# setup.ps1 - downloads the third-party test programs into .\tools\ (they are NOT stored in this repo).
# Every download is checked: winget verifies its manifest hash; FurMark and memtest_vulkan are pinned to SHA256 below.
# Windows PowerShell 5.1. Keep this file pure ASCII.
# Normally started by pctest.ps1 when something is missing. Can also be run by hand to prepare a USB stick.
param(
    [switch]$Force,
    [string]$Only = '',   # comma-separated: HWiNFO,CDI,CB,FM,MT (empty = all)
    [switch]$FromTest     # started by pctest.ps1: the test continues by itself afterwards
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # the progress bar makes Invoke-WebRequest many times slower in PS 5.1
$Root = $PSScriptRoot
$Tools = Join-Path $Root 'tools'
New-Item -ItemType Directory -Force $Tools | Out-Null
$Tmp = Join-Path ([IO.Path]::GetTempPath()) ('pctest-setup-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force $Tmp | Out-Null
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Say($m, $c = 'Gray') { Write-Host $m -ForegroundColor $c }
$Wanted = @($Only -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$Failed = @()
# runs one download; a failure is reported and the next program is still tried
function Get-Tool($key, $name, $exe, [scriptblock]$how) {
    if ($Wanted.Count -and $Wanted -notcontains $key) { return }
    if (-not $Force -and (Test-Path (Join-Path $Tools (Join-Path $name $exe)))) { Say ('  ' + $name + ' already present'); return }
    Disable-QuickEdit
    try {
        & $how
        if (-not (Test-Path (Join-Path $Tools (Join-Path $name $exe)))) { throw ($exe + ' is missing after the download') }
        Say ('  [OK] ' + $name) Green
    } catch { $script:Failed += $name; Say ('  [FAILED] ' + $name + ': ' + $_.Exception.Message) Red }
}
# copy to a temporary name first, so an interrupted copy never looks like a finished one
function Publish-Tool($src, $name) {
    $dst = Join-Path $Tools $name; $new = $dst + '.new'
    foreach ($d in $new, $dst) { if (Test-Path $d) { Remove-Item $d -Recurse -Force } }
    Copy-Item $src $new -Recurse
    Rename-Item $new $name
}
function Assert-Winget { if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { throw 'winget is required (install "App Installer" from the Microsoft Store).' } }
# curl.exe (part of Windows 10/11) gives up on a stalled download and retries; Invoke-WebRequest can hang forever
function Get-File($url, $out) {
    if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
        for ($try = 1; $try -le 3; $try++) {
            & curl.exe -fsSL --connect-timeout 20 --speed-limit 2000 --speed-time 20 -o $out $url
            if ($LASTEXITCODE -eq 0) { return }
            if ($try -lt 3) { Say ('  Download problem (curl code ' + $LASTEXITCODE + '), trying again...') Yellow; Start-Sleep -Seconds 3 }
        }
        throw ('could not download ' + $url)
    }
    Invoke-WebRequest -Uri $url -OutFile $out -UseBasicParsing -TimeoutSec 60
}
function Get-Verified($url, $out, $sha256) {
    Get-File $url $out
    $h = (Get-FileHash $out -Algorithm SHA256).Hash
    if ($h -ne $sha256.ToUpper()) { Remove-Item $out -Force; throw ('SHA256 mismatch for ' + $url + ' (got ' + $h + '). Download refused.') }
}
# clicking inside the window pauses the script (QuickEdit). winget can turn that back on, so it is switched off before every step
function Disable-QuickEdit {
    try {
        if (-not ('PcSetup.Con' -as [type])) { Add-Type -Namespace PcSetup -Name Con -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int h); [DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m); [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);' }
        $h = [PcSetup.Con]::GetStdHandle(-10); $m = [uint32]0
        if ([PcSetup.Con]::GetConsoleMode($h, [ref]$m)) { [void][PcSetup.Con]::SetConsoleMode($h, (($m -band (-bnot [uint32]0x40)) -bor [uint32]0x80)) }
    } catch {}
}
function Install-ViaWinget($id, $installedDir, $toolName) {
    if (-not (Test-Path $installedDir)) {
        Assert-Winget
        Say ('  Installing ' + $id + ' with winget (it may ask for Administrator)...')
        & winget install --id $id -e --source winget --accept-package-agreements --accept-source-agreements | Out-Host
        if (-not (Test-Path $installedDir)) { throw ($id + ' did not install to ' + $installedDir) }
        # the HWiNFO installer opens the program by itself; that copy has sensor sharing off and would block the test's own copy
        Start-Sleep -Seconds 2
        Get-Process | Where-Object { $_.Path -and $_.Path.StartsWith($installedDir + '\', [StringComparison]::OrdinalIgnoreCase) } | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Publish-Tool $installedDir $toolName
}

try {
    # ---- HWiNFO (sensors) - freeware, REALiX. Portable copy of the installed program.
    Get-Tool 'HWiNFO' 'HWiNFO' 'HWiNFO64.EXE' { Install-ViaWinget 'REALiX.HWiNFO' (Join-Path $env:ProgramFiles 'HWiNFO64') 'HWiNFO' }

    # ---- CrystalDiskInfo (drive health) - MIT licence, hiyohiyo.
    Get-Tool 'CDI' 'CrystalDiskInfo' 'DiskInfo64.exe' { Install-ViaWinget 'CrystalDewWorld.CrystalDiskInfo' (Join-Path $env:ProgramFiles 'CrystalDiskInfo') 'CrystalDiskInfo' }

    # ---- Cinebench R23 (CPU score) - Maxon freeware, portable zip via winget (hash-verified by winget).
    Get-Tool 'CB' 'Cinebench' 'Cinebench.exe' {
        Assert-Winget
        Say '  Downloading Cinebench R23 (about 260 MB)...'
        $d = Join-Path $Tmp 'cb'
        & winget download --id Maxon.CinebenchR23 -e --source winget -d $d --accept-package-agreements --accept-source-agreements | Out-Host
        $zip = Get-ChildItem $d -Filter *.zip -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $zip) { throw 'Cinebench download failed' }
        $x = Join-Path $Tmp 'cbx'; Expand-Archive $zip.FullName -DestinationPath $x -Force
        $exe = Get-ChildItem $x -Recurse -Filter Cinebench.exe | Select-Object -First 1
        if (-not $exe) { throw 'Cinebench.exe is not in the downloaded file' }
        Publish-Tool $exe.Directory.FullName 'Cinebench'
    }

    # ---- FurMark 2.11.0.4 (GPU stress) - Geeks3D freeware. SHA256 as published on geeks3d.com/dl/show/842
    Get-Tool 'FM' 'FurMark_win64' 'furmark.exe' {
        Say '  Downloading FurMark 2.11.0.4...'
        $z = Join-Path $Tmp 'furmark.zip'
        Get-Verified 'https://geeks3d.com/dl/get/842' $z '668EE78FF358CA164C43C86DF84796AB48DD34E694B5C9904CD68CB7697F412F'
        $x = Join-Path $Tmp 'fmx'; Expand-Archive $z -DestinationPath $x -Force
        Publish-Tool (Join-Path $x 'FurMark_win64') 'FurMark_win64'
    }

    # ---- memtest_vulkan v0.5.0 (VRAM errors) - zlib licence, GpuZelenograd. SHA256 from the GitHub release asset digest.
    Get-Tool 'MT' 'memtest_vulkan' 'memtest_vulkan.exe' {
        Say '  Downloading memtest_vulkan v0.5.0...'
        $x = Join-Path $Tmp 'mt'; New-Item -ItemType Directory -Force $x | Out-Null
        Get-Verified 'https://github.com/GpuZelenograd/memtest_vulkan/releases/download/v0.5.0/memtest_vulkan-v0.5.0.exe' (Join-Path $x 'memtest_vulkan.exe') '09e67704210762ae8d8ad70fe6d71275eefbe815cc2c0658cd5afc8e231d0df6'
        Get-File 'https://raw.githubusercontent.com/GpuZelenograd/memtest_vulkan/v0.5.0/LICENSE' (Join-Path $x 'LICENSE.txt')
        Publish-Tool $x 'memtest_vulkan'
    }
} finally {
    Remove-Item $Tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Say ''
if ($Failed.Count) { Say ('Could not get: ' + ($Failed -join ', ') + '. Check the internet connection and try again.') Red; exit 1 }
if (-not $FromTest) { Say 'Setup complete. Run "RUN PC TEST.cmd", or copy this whole folder to a USB stick for another PC.' Cyan }
exit 0
