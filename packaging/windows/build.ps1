<#
.SYNOPSIS
  One-click native Windows build for Connective. Double-click
  build.bat (it re-launches elevated), or run this script from an
  admin PowerShell. It bootstraps everything missing (Go, Flutter,
  sing-box, wintun, Inno Setup, VS Build Tools via winget), builds
  the backend + Flutter app, stages the versioned tree, and compiles
  the Inno Setup installer next to this script.

  Layout expected:
    <folder>\build.bat / build.ps1
    <folder>\src\backend, src\frontend, src\packaging

  Outputs:
    <folder>\portable\versions\<ver>\...   runnable tree (no install)
    <folder>\Connective-<ver>-windows-x64-setup.exe  (when Inno found)

  Pinned downloads (host-verified):
    sing-box 1.14.9 windows-amd64 sha256 51fe912f...c76f1
    wintun 0.14.1                  sha256 07c25618...4ef51
#>
[CmdletBinding()]
param(
    [string]$SrcRoot = (Join-Path $PSScriptRoot 'src')
)

$ErrorActionPreference = 'Stop'

# Everything below is also captured to build.log next to this script
# (the console window closes when the build ends/fails).
try { Start-Transcript -Path (Join-Path $PSScriptRoot 'build.log') -Force | Out-Null } catch {}
# Windows PowerShell 5.1 defaults can refuse modern TLS handshakes.
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
# Progress bars make multi-GB downloads crawl; silence them.
$ProgressPreference = 'SilentlyContinue'

function Say([string]$m) { Write-Host "== $m" -ForegroundColor Cyan; Write-Host "" }
function Fail([string]$m) { Write-Host "FAILED: $m" -ForegroundColor Red; throw $m }

$Tools   = Join-Path $PSScriptRoot '.tools'
$Stage   = Join-Path $PSScriptRoot 'stage'
$Portable = Join-Path $PSScriptRoot 'portable'
New-Item -ItemType Directory -Force -Path $Tools, $Stage, $Portable | Out-Null

# ---------------------------------------------------------------- version
Say 'reading version from pubspec.yaml'
$pubspec = Get-Content (Join-Path $SrcRoot 'frontend\pubspec.yaml') -Raw
if ($pubspec -notmatch 'version:\s*([0-9]+\.[0-9]+\.[0-9]+)') { Fail 'cannot parse version from pubspec.yaml' }
$Ver = $Matches[1]
Write-Host "version: $Ver"

function Ensure-OnPath([string]$Dir) {
    if ($env:PATH -notlike "*$Dir*") { $env:PATH = "$Dir;$env:PATH" }
}

function Download([string]$Url, [string]$Out, [long]$MinBytes = 0, [string]$Sha256 = '') {
    # A previous interrupted run can leave a partial file behind:
    # never trust an existing file below the expected size floor —
    # and when a hash is pinned, never trust a cached file whose
    # hash does not match (a size floor alone accepted anything
    # big enough, including a substituted toolchain zip).
    if ((Test-Path $Out) -and ((Get-Item $Out).Length -ge $MinBytes)) {
        if (-not $Sha256) { return }
        $h = (Get-FileHash $Out -Algorithm SHA256).Hash.ToLower()
        if ($h -eq $Sha256.ToLower()) { return }
        Write-Host "existing download hash mismatch - re-downloading"
    }
    if (Test-Path $Out) {
        Write-Host "existing partial download ($(Get-Item $Out | Select-Object -ExpandProperty Length) bytes) - re-downloading"
        Remove-Item $Out -Force
    }
    Say "downloading $Url"
    Invoke-WebRequest $Url -OutFile $Out
    if ($MinBytes -gt 0 -and (Get-Item $Out).Length -lt $MinBytes) {
        Fail "download incomplete: $Out ($((Get-Item $Out).Length) bytes < $MinBytes)"
    }
    if ($Sha256) {
        $h = (Get-FileHash $Out -Algorithm SHA256).Hash.ToLower()
        if ($h -ne $Sha256.ToLower()) { Fail "sha256 mismatch for $Out : $h" }
    }
}

# ---------------------------------------------------------------- git (flutter needs it)
if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Say 'git not found - trying winget, then portable MinGit'
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        winget install -e --id Git.Git --silent --accept-source-agreements --accept-package-agreements
        $env:PATH = [Environment]::GetEnvironmentVariable('PATH', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('PATH', 'User')
    }
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        # Portable fallback (no admin, no winget): MinGit latest.
        # Asset names are versioned (MinGit-2.47.1-64-bit.zip), so
        # resolve the current one via the GitHub API instead of the
        # /latest/download/ shortcut (which 404s on generic names).
        $mingitZip = Join-Path $Tools 'mingit.zip'
        $rel = Invoke-RestMethod 'https://api.github.com/repos/git-for-windows/git/releases/latest' -Headers @{ 'User-Agent' = 'connective-build' }
        $asset = $rel.assets | Where-Object { $_.name -like 'MinGit-*-64-bit.zip' } | Select-Object -First 1
        if (-not $asset) { Fail 'MinGit asset not found in latest git-for-windows release' }
        $mingitSha = ''
        if ($asset.digest) { $mingitSha = ($asset.digest -replace '^sha256:', '') }
        Download $asset.browser_download_url $mingitZip 31457280 $mingitSha
        $mingitDir = Join-Path $Tools 'mingit'
        New-Item -ItemType Directory -Force -Path $mingitDir | Out-Null
        tar -xf $mingitZip -C $mingitDir
        if ($LASTEXITCODE -ne 0) { Fail 'MinGit extract failed' }
        Ensure-OnPath (Join-Path $mingitDir 'cmd')
    }
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        Fail 'git unavailable - install Git for Windows manually (https://git-scm.com/download/win), then re-run build.bat'
    }
}

# ---------------------------------------------------------------- Go
Say 'toolchains: Go'
$GoDir = Join-Path $Tools 'go'
$GoBin = Join-Path $GoDir 'bin\go.exe'
if (-not (Test-Path $GoBin)) {
    $goZip = Join-Path $Tools 'go-win.zip'
    Download 'https://go.dev/dl/go1.27.5.windows-amd64.zip' $goZip 62914560 'd32fac0b088b92c35df5c230fd5e8a71f3b68c5196c5c53dd349cbcb989e1847'
    Say 'extracting Go (tar - handles Flutter-style long paths too)'
    New-Item -ItemType Directory -Force -Path $GoDir | Out-Null
    tar -xf $goZip -C $Tools
    if ($LASTEXITCODE -ne 0) { Fail 'Go extract failed' }
    # zip contains a top-level go\ dir: $Tools\go already is the SDK root after tar into $Tools? tar extracts "go/..." under $Tools - $Tools\go. Our $GoDir IS $Tools\go. ok.
}
if (-not (Test-Path $GoBin)) { Fail "go.exe not found at $GoBin after extract" }
Ensure-OnPath (Join-Path $GoDir 'bin')
& $GoBin version

# ---------------------------------------------------------------- Flutter
Say 'toolchains: Flutter'
$FlutterDir = Join-Path $Tools 'flutter'
$FlutterBat = Join-Path $FlutterDir 'bin\flutter.bat'
if (-not (Test-Path $FlutterBat)) {
    $rel = Invoke-RestMethod 'https://storage.googleapis.com/flutter_infra_release/releases/releases_windows.json'
    # Pinned to the CI version (3.47.5), NOT latest stable: local
    # builds must reproduce CI, not drift with whatever shipped.
    $entry = $rel.releases | Where-Object { $_.version -eq '3.47.5' } | Select-Object -First 1
    if (-not $entry) { Fail 'pinned flutter 3.47.5 not found in manifest' }
    $url = "https://storage.googleapis.com/flutter_infra_release/releases/$($entry.archive)"
    $zip = Join-Path $Tools 'flutter.zip'
    Download $url $zip 1610612736 $entry.sha256
    Say "extracting Flutter SDK ($($entry.version)) with tar (Expand-Archive truncates long paths)"
    tar -xf $zip -C $Tools
    if ($LASTEXITCODE -ne 0) { Fail 'Flutter extract failed' }
}
Ensure-OnPath (Join-Path $FlutterDir 'bin')
& $FlutterBat --version
if ($LASTEXITCODE -ne 0) { Fail 'flutter --version failed' }
& $FlutterBat config --enable-windows-desktop | Out-Null
if ($LASTEXITCODE -ne 0) { Fail 'flutter config failed' }

# ---------------------------------------------------------------- VS Build Tools check
Say 'checking Visual Studio Build Tools (needed by flutter build windows)'
$vsRoots = @(
    "${env:ProgramFiles(x86)}\Microsoft Visual Studio\2022\BuildTools",
    "${env:ProgramFiles}\Microsoft Visual Studio\2022\Community",
    "${env:ProgramFiles}\Microsoft Visual Studio\2022\Professional",
    "${env:ProgramFiles}\Microsoft Visual Studio\2022\Enterprise"
)
$vsRoot = $vsRoots | Where-Object { Test-Path (Join-Path $_ 'VC\Auxiliary\Build\vcvars64.bat') } | Select-Object -First 1
$vcvars = if ($vsRoot) { Join-Path $vsRoot 'VC\Auxiliary\Build\vcvars64.bat' } else { $null }
# vcvars64.bat alone is NOT a usable toolchain: a partial VS install
# can ship it while cl.exe / the Windows SDK are missing, and flutter
# then fails with "Unable to find suitable Visual Studio toolchain"
# (observed live). Require cl.exe, the Windows SDK (rc.exe) AND ATL
# headers (atlbase.h): the default VCTools workload does not include
# ATL, but flutter_local_notifications_windows includes atlbase.h and
# fails C1083 without it (observed live).
function Test-Toolchain($root) {
    if (-not $root) { return $false }
    $cl = Get-ChildItem (Join-Path $root 'VC\Tools\MSVC\*\bin\Hostx64\x64\cl.exe') -ErrorAction SilentlyContinue | Select-Object -First 1
    $sdk = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.0.*\x64\rc.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    $atl = Get-ChildItem (Join-Path $root 'VC\Tools\MSVC\*\atlmfc\include\atlbase.h') -ErrorAction SilentlyContinue | Select-Object -First 1
    return ($null -ne $cl -and $null -ne $sdk -and $null -ne $atl)
}
function Test-InstallerBusy {
    # The bootstrapper often returns while its setup engine keeps
    # installing in the background (observed live): cl.exe and the
    # SDK can appear minutes before the instance is registered, and
    # flutter then fails with "installation is incomplete". Treat a
    # running VS installer as "toolchain not ready yet".
    $p = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -in @('setup', 'vs_setup_bootstrapper', 'vs_installer', 'vs_setup') }
    return ($null -ne $p)
}
$hasToolchain = (Test-Toolchain $vsRoot) -and -not (Test-InstallerBusy)
if (-not $hasToolchain) {
    # Direct bootstrapper invocation (no winget --override quoting,
    # which PowerShell mangles into a workload-less interactive
    # install - observed live: GUI opens, nothing installs, flutter
    # then reports "Unable to find suitable Visual Studio toolchain").
    Say 'not found - downloading VS 2022 Build Tools bootstrapper (several GB, one-time)'
    $vsExe = Join-Path $Tools 'vs_BuildTools.exe'
    # The download.microsoft.com GUID path rotates with VS releases
    # (a hardcoded one 404s within weeks) - resolve the current
    # installer URL from winget's manifest instead.
    $vsUrl = $null
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        $show = winget show -e --id Microsoft.VisualStudio.2022.BuildTools 2>$null
        $line = $show | Where-Object { $_ -match 'Installer URL' } | Select-Object -First 1
        if ($line) { $vsUrl = ($line -split '\s+')[-1].Trim() }
    }
    if (-not $vsUrl) { $vsUrl = 'https://download.microsoft.com/download/f/3f04bbe-7fdf-4462-9a07-dc3fb104a498/vs_BuildTools.exe' }
    Download $vsUrl $vsExe 4194304
    Say 'installing VS 2022 Build Tools + C++ workload (quiet, several GB)'
    & $vsExe --quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --add Microsoft.VisualStudio.Component.VC.ATL --includeRecommended
    $installRoot = if ($vsRoot) { $vsRoot } else { "${env:ProgramFiles(x86)}\Microsoft Visual Studio\2022\BuildTools" }
    $vcvars = Join-Path $installRoot 'VC\Auxiliary\Build\vcvars64.bat'
    if (-not (Test-Path $vcvars)) {
        $altRoot = "${env:ProgramFiles}\Microsoft Visual Studio\2022\BuildTools"
        if (Test-Path (Join-Path $altRoot 'VC\Auxiliary\Build\vcvars64.bat')) { $installRoot = $altRoot; $vcvars = Join-Path $altRoot 'VC\Auxiliary\Build\vcvars64.bat' }
    }
    if (-not (Test-Toolchain $installRoot)) {
        # Bootstrapper exits 0 without adding the workload when a
        # partial instance already exists (observed live). Use the
        # documented modify path on that instance instead.
        Say 'bootstrapper left an incomplete C++ toolchain - applying the workload via vs_installer modify'
        $vsInstaller = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vs_installer.exe"
        if (-not (Test-Path $vsInstaller)) { Fail 'vs_installer.exe not found - install manually from https://visualstudio.microsoft.com/downloads/ (Build Tools + "Desktop development with C++"), then re-run build.bat' }
        & $vsInstaller modify --installPath "$installRoot" --add Microsoft.VisualStudio.Workload.VCTools --add Microsoft.VisualStudio.Component.VC.ATL --includeRecommended --quiet --norestart
        # vs_installer modify may return while the engine keeps
        # installing in the background, so poll for the completed
        # toolchain instead of checking once (up to 45 minutes).
        # Toolchain files appearing is not enough: also wait for the
        # installer processes to exit so the instance registration
        # flutter relies on ("installation is incomplete" until then)
        # has completed.
        for ($i = 0; $i -lt 180; $i++) {
            Start-Sleep -Seconds 15
            if ((Test-Toolchain $installRoot) -and -not (Test-InstallerBusy)) { break }
            Say "waiting for C++ tools install... ($i)"
        }
        $vcvars = Join-Path $installRoot 'VC\Auxiliary\Build\vcvars64.bat'
    }
    if (-not $vcvars -or -not (Test-Path $vcvars) -or -not (Test-Toolchain $installRoot) -or (Test-InstallerBusy)) { Fail 'VS Build Tools install reported success but the C++ toolchain (vcvars64.bat / cl.exe / Windows SDK / ATL) is missing or the installer is still running - install manually from https://visualstudio.microsoft.com/downloads/ (Build Tools + "Desktop development with C++"), then re-run build.bat' }
}
Write-Host "MSVC: $vcvars"

# ---------------------------------------------------------------- sing-box + wintun (pinned)
Say 'fetching sing-box + wintun (pinned, hash-verified)'
$Dist = Join-Path $Tools 'dist'
New-Item -ItemType Directory -Force -Path $Dist | Out-Null
$sbVersion = '1.14.9'
$sbSha = '51fe912f6b357aca1863a747e9e521603c922fdc1557eecbef5f1271186c76f1'
$sbZip = Join-Path $Tools "sing-box-$sbVersion.zip"
Download "https://github.com/SagerNet/sing-box/releases/download/v$sbVersion/sing-box-$sbVersion-windows-amd64.zip" $sbZip 0 $sbSha
$h = (Get-FileHash $sbZip -Algorithm SHA256).Hash.ToLower()
if ($h -ne $sbSha) { Fail "sing-box sha256 mismatch: $h" }
$sbDir = Join-Path $Tools "sb-$sbVersion"
if (-not (Test-Path (Join-Path $sbDir 'sing-box.exe'))) {
    New-Item -ItemType Directory -Force -Path $sbDir | Out-Null
    tar -xf $sbZip -C $sbDir
    if ($LASTEXITCODE -ne 0) { Fail 'sing-box extract failed' }
}
$sbExe = Get-ChildItem $sbDir -Recurse -Filter 'sing-box.exe' | Select-Object -First 1 -ExpandProperty FullName
Copy-Item $sbExe (Join-Path $Dist 'sing-box.exe') -Force
$sbLic = Get-ChildItem $sbDir -Recurse -Filter 'LICENSE' | Select-Object -First 1 -ExpandProperty FullName
if ($sbLic) { Copy-Item $sbLic (Join-Path $Dist 'LICENSE-sing-box.txt') -Force }

$wtZip = Join-Path $Tools 'wintun.zip'
Download 'https://www.wintun.net/builds/wintun-0.14.1.zip' $wtZip 0 '07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51'
$wh = (Get-FileHash $wtZip -Algorithm SHA256).Hash.ToLower()
if ($wh -ne '07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51') { Fail "wintun sha256 mismatch: $wh" }
$wtDir = Join-Path $Tools 'wintun'
if (-not (Test-Path (Join-Path $wtDir 'wintun.dll'))) {
    New-Item -ItemType Directory -Force -Path $wtDir | Out-Null
    tar -xf $wtZip -C $wtDir
    if ($LASTEXITCODE -ne 0) { Fail 'wintun extract failed' }
}
$wtDll = Get-ChildItem $wtDir -Recurse -Filter 'wintun.dll' | Where-Object { $_.FullName -match 'amd64' } | Select-Object -First 1 -ExpandProperty FullName
Copy-Item $wtDll (Join-Path $Dist 'wintun.dll') -Force
$wtLic = Get-ChildItem $wtDir -Recurse -Filter 'LICENSE.txt' | Select-Object -First 1 -ExpandProperty FullName
if ($wtLic) { Copy-Item $wtLic (Join-Path $Dist 'wintun-LICENSE.txt') -Force }

# ---------------------------------------------------------------- build backend
Say 'building Go backend (connectived, connective-helper, connective-updater)'
$backend = Join-Path $SrcRoot 'backend'
Push-Location $backend
try {
    # -H=windowsgui: console-subsystem binaries flash a terminal
    # window whenever an elevated child (helper via UAC, core via
    # helper) is spawned; GUI subsystem never creates one.
    & $GoBin build -tags with_utls -ldflags "-H=windowsgui" -o (Join-Path $Dist 'connectived.exe') ./cmd/connectived
    if ($LASTEXITCODE -ne 0) { Fail 'connectived build failed' }
    & $GoBin build -ldflags "-H=windowsgui" -o (Join-Path $Dist 'connective-helper.exe') ./cmd/connective-helper
    if ($LASTEXITCODE -ne 0) { Fail 'helper build failed' }
    & $GoBin build -ldflags "-H=windowsgui" -o (Join-Path $Dist 'connective-updater.exe') ./cmd/connective-updater
    if ($LASTEXITCODE -ne 0) { Fail 'updater build failed' }
} finally { Pop-Location }

# ---------------------------------------------------------------- build flutter app
Say 'building Flutter windows app (this takes a few minutes first time)'
$frontend = Join-Path $SrcRoot 'frontend'
Push-Location $frontend
try {
    & $FlutterBat pub get
    if ($LASTEXITCODE -ne 0) { Fail 'flutter pub get failed' }
    & $FlutterBat build windows --release --build-name $Ver --build-number 1
    if ($LASTEXITCODE -ne 0) { Fail 'flutter build windows failed' }
} finally { Pop-Location }

# ---------------------------------------------------------------- stage tree
Say 'staging versioned tree'
$tree = Join-Path $Stage "versions\$Ver"
if (Test-Path $tree) { Remove-Item $tree -Recurse -Force }
New-Item -ItemType Directory -Force -Path $tree | Out-Null
Copy-Item (Join-Path $frontend 'build\windows\x64\runner\Release\*') $tree -Recurse -Force
Copy-Item (Join-Path $Dist 'connectived.exe'), (Join-Path $Dist 'connective-helper.exe'),
          (Join-Path $Dist 'connective-updater.exe'),
          (Join-Path $Dist 'sing-box.exe'), (Join-Path $Dist 'wintun.dll') $tree -Force
foreach ($lic in 'wintun-LICENSE.txt', 'LICENSE-sing-box.txt') {
    $p = Join-Path $Dist $lic
    if (Test-Path $p) { Copy-Item $p $tree -Force }
}
New-Item -ItemType Directory -Force -Path (Join-Path $Stage 'updater') | Out-Null
Copy-Item (Join-Path $Dist 'connective-updater.exe') (Join-Path $Stage 'updater\connective-updater.exe') -Force
$Ver | Out-File -FilePath (Join-Path $Stage 'current.txt') -NoNewline -Encoding ascii

foreach ($f in 'connective.exe','connectived.exe','connective-helper.exe','connective-updater.exe','sing-box.exe','wintun.dll') {
    if (-not (Test-Path (Join-Path $tree $f))) { Fail "stage missing $f" }
}

# portable copy (runnable without installing)
if (Test-Path $Portable) { Remove-Item $Portable -Recurse -Force }
Copy-Item $Stage $Portable -Recurse -Force
Write-Host "portable tree: $Portable"

# ---------------------------------------------------------------- installer (Inno Setup)
Say 'installer: locating Inno Setup'
# Winget may install Inno Setup per-user (%LOCALAPPDATA%\Programs)
# instead of machine-wide - observed live. Check all locations.
$isccCandidates = @(
    "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
    "${env:ProgramFiles}\Inno Setup 6\ISCC.exe",
    (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe')
)
$iscc = $isccCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $iscc) {
    Say 'not found - installing via winget'
    winget install -e --id JRSoftware.InnoSetup --silent --accept-source-agreements --accept-package-agreements
    $iscc = $isccCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $iscc) { Write-Host 'WARNING: Inno Setup not found after winget install - portable tree is ready; install Inno Setup manually and re-run for the .exe' -ForegroundColor Yellow }
}
if ($iscc) {
    Say 'compiling installer'
    $iss = Join-Path $SrcRoot 'packaging\windows\connective.iss'
    & $iscc "/DAppVersion=$Ver" "/DSourceDir=$Stage" $iss
    if ($LASTEXITCODE -ne 0) { Fail "ISCC failed: $LASTEXITCODE" }
    $setup = Get-ChildItem (Join-Path $SrcRoot 'packaging\windows\installer-out\*-setup.exe') | Select-Object -First 1
    if ($setup) {
        Copy-Item $setup.FullName (Join-Path $PSScriptRoot $setup.Name) -Force
        Write-Host "installer: $(Join-Path $PSScriptRoot $setup.Name)" -ForegroundColor Green
    }
} else {
    Write-Host 'WARNING: Inno Setup not available - skipping installer, portable/ tree is ready to run.' -ForegroundColor Yellow
}

Write-Host ""
Write-Host "BUILD DONE" -ForegroundColor Green
Write-Host "  portable app : $Portable\versions\$Ver\connective.exe"
Write-Host "  stage tree   : $Stage"
