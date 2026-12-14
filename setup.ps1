# setup.ps1 - downloads the third-party test programs into .\tools\ (they are NOT stored in this repo).
# Every download is checked: winget verifies its manifest hash; FurMark and memtest_vulkan are pinned to SHA256 below.
# Windows PowerShell 5.1. Keep this file pure ASCII.
param([switch]$Force)
$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$Tools = Join-Path $Root 'tools'
New-Item -ItemType Directory -Force $Tools | Out-Null
$Tmp = Join-Path ([IO.Path]::GetTempPath()) ('pctest-setup-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force $Tmp | Out-Null
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Say($m, $c = 'Gray') { Write-Host $m -ForegroundColor $c }
function Need($name) { $d = Join-Path $Tools $name; return ($Force -or -not (Test-Path $d)) }
function Get-Verified($url, $out, $sha256) {
    Invoke-WebRequest -Uri $url -OutFile $out -UseBasicParsing -Headers @{ 'User-Agent' = 'pc-test-tool-setup' }
    $h = (Get-FileHash $out -Algorithm SHA256).Hash
    if ($h -ne $sha256.ToUpper()) { Remove-Item $out -Force; throw ('SHA256 mismatch for ' + $url + ' (got ' + $h + '). Download refused.') }
}
function Install-ViaWinget($id, $installedDir, $toolName) {
    if (-not (Test-Path $installedDir)) {
        Say ('  Installing ' + $id + ' with winget (it may ask for Administrator)...')
        & winget install --id $id -e --source winget --accept-package-agreements --accept-source-agreements
        if (-not (Test-Path $installedDir)) { throw ($id + ' did not install to ' + $installedDir) }
    }
    $dst = Join-Path $Tools $toolName
    if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
    Copy-Item $installedDir $dst -Recurse
    Say ('  [OK] ' + $toolName + ' copied from ' + $installedDir) Green
}

if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { throw 'winget is required (App Installer from the Microsoft Store).' }
try {
    # ---- HWiNFO (sensors) - freeware, REALiX. Portable copy of the installed program.
    if (Need 'HWiNFO') { Install-ViaWinget 'REALiX.HWiNFO' (Join-Path $env:ProgramFiles 'HWiNFO64') 'HWiNFO' } else { Say '  HWiNFO already present' }

    # ---- CrystalDiskInfo (drive health) - MIT licence, hiyohiyo.
    if (Need 'CrystalDiskInfo') { Install-ViaWinget 'CrystalDewWorld.CrystalDiskInfo' (Join-Path $env:ProgramFiles 'CrystalDiskInfo') 'CrystalDiskInfo' } else { Say '  CrystalDiskInfo already present' }

    # ---- Cinebench R23 (CPU score) - Maxon freeware, portable zip via winget (hash-verified by winget).
    if (Need 'Cinebench') {
        Say '  Downloading Cinebench R23 (about 260 MB)...'
        $d = Join-Path $Tmp 'cb'
        & winget download --id Maxon.CinebenchR23 -e --source winget -d $d --accept-package-agreements --accept-source-agreements
        $zip = Get-ChildItem $d -Filter *.zip | Select-Object -First 1
        if (-not $zip) { throw 'Cinebench download failed' }
        $x = Join-Path $Tmp 'cbx'; Expand-Archive $zip.FullName -DestinationPath $x -Force
        $exe = Get-ChildItem $x -Recurse -Filter Cinebench.exe | Select-Object -First 1
        $dst = Join-Path $Tools 'Cinebench'; if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
        Copy-Item $exe.Directory.FullName $dst -Recurse
        Say '  [OK] Cinebench R23' Green
    } else { Say '  Cinebench already present' }

    # ---- FurMark 2.11.0.4 (GPU stress) - Geeks3D freeware. SHA256 as published on geeks3d.com/dl/show/842
    if (Need 'FurMark_win64') {
        Say '  Downloading FurMark 2.11.0.4...'
        $z = Join-Path $Tmp 'furmark.zip'
        Get-Verified 'https://geeks3d.com/dl/get/842' $z '668EE78FF358CA164C43C86DF84796AB48DD34E694B5C9904CD68CB7697F412F'
        $x = Join-Path $Tmp 'fmx'; Expand-Archive $z -DestinationPath $x -Force
        $dst = Join-Path $Tools 'FurMark_win64'; if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
        Copy-Item (Join-Path $x 'FurMark_win64') $dst -Recurse
        Say '  [OK] FurMark 2 (SHA256 verified)' Green
    } else { Say '  FurMark already present' }

    # ---- memtest_vulkan v0.5.0 (VRAM errors) - zlib licence, GpuZelenograd. SHA256 from the GitHub release asset digest.
    if (Need 'memtest_vulkan') {
        Say '  Downloading memtest_vulkan v0.5.0...'
        $dst = Join-Path $Tools 'memtest_vulkan'; New-Item -ItemType Directory -Force $dst | Out-Null
        Get-Verified 'https://github.com/GpuZelenograd/memtest_vulkan/releases/download/v0.5.0/memtest_vulkan-v0.5.0.exe' (Join-Path $dst 'memtest_vulkan.exe') '09e67704210762ae8d8ad70fe6d71275eefbe815cc2c0658cd5afc8e231d0df6'
        Invoke-WebRequest -Uri 'https://raw.githubusercontent.com/GpuZelenograd/memtest_vulkan/v0.5.0/LICENSE' -OutFile (Join-Path $dst 'LICENSE.txt') -UseBasicParsing
        Say '  [OK] memtest_vulkan (SHA256 verified)' Green
    } else { Say '  memtest_vulkan already present' }
} finally {
    Remove-Item $Tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Say ''
Say 'Setup complete. Copy this whole folder to a USB stick and run "RUN PC TEST.cmd" on the PC you want to check.' Cyan
