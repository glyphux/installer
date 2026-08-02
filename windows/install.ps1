<#
.SYNOPSIS
    Installs glyphux for the current user from a glyphux/glyphux GitHub
    Release (Ticket T10d). Single-user, no admin, no service (locked
    decision).

.DESCRIPTION
    Consumes the core repo's release artifact contract:
      - glyphux-<version>-windows-<arch>.zip  (contains glyphux.exe,
        glyphuxd.exe, VERSION)
      - SHA256SUMS                            (sha256sum-format listing)
    Resolution: latest release by default; pin with $env:GLYPHUX_VERSION
    (e.g. "v0.2.0"). Every archive is verified against the release's
    SHA256SUMS before extraction. Installs to
    %LOCALAPPDATA%\Programs\Glyphux, keeps data in %LOCALAPPDATA%\Glyphux,
    creates a Start Menu shortcut, and launches the daemon.

    -DryRun (or -WhatIf) prints the full plan — release URL, install path,
    checksum step, shortcut, launch — WITHOUT touching the machine, any
    network access, or any download.

    Function-structured for behavior-first testability: dot-source this
    file and call the functions directly (tests/install-dryrun-smoke.ps1).
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Low')]
param(
    [switch]$DryRun
)

# Get-GlyphuxLocalAppData: %LOCALAPPDATA% with a sane fallback (also keeps
# the smoke test hermetic on non-Windows pwsh hosts).
function Get-GlyphuxLocalAppData {
    if ($env:LOCALAPPDATA) { return $env:LOCALAPPDATA }
    return Join-Path $HOME 'AppData\Local'
}

# Get-GlyphuxShortcutDir: %APPDATA%\Microsoft\Windows\Start Menu\Programs
# with a fallback — APPDATA is Windows-only, and the smoke tests run on
# ubuntu-latest too, so the default must never bind a null Path.
function Get-GlyphuxShortcutDir {
    $base = if ($env:APPDATA) { $env:APPDATA } else { Get-GlyphuxLocalAppData }
    return Join-Path $base 'Microsoft\Windows\Start Menu\Programs'
}

# Get-GlyphuxArchitecture: the PROCESSOR_ARCHITECTURE -> goarch mapping used
# by the artifact contract ("amd64" | "arm64").
function Get-GlyphuxArchitecture {
    $arch = $env:PROCESSOR_ARCHITECTURE
    if ($arch -eq 'ARM64') { return 'arm64' }
    return 'amd64'
}

# Get-GlyphuxReleaseAsset: resolves the release the installer consumes.
#   -Version 'latest'  -> query the GitHub API for the latest release tag
#   -Version 'vX.Y.Z'  -> pinned, fully offline (no API call)
#   -DryRun            -> the dry-run network contract: with 'latest', print
#     the resolution as a plan step and return the placeholder URL pattern
#     instead of calling the API — zero network in dry mode, ever.
# Asset names use the committed VERSION (no leading "v"); the download path
# uses the tag (v-prefixed) — the contract's exact shape.
function Get-GlyphuxReleaseAsset {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$Arch,
        [string]$ApiBase = 'https://api.github.com',
        [switch]$DryRun
    )
    if ($Version -eq 'latest') {
        if ($DryRun) {
            Write-Output 'Resolve latest release via GitHub API'
            # Version stays 'latest' -> placeholder URL pattern below.
        }
        else {
            $rel = Invoke-RestMethod -Uri "$ApiBase/repos/glyphux/glyphux/releases/latest"
            $Version = $rel.tag_name
        }
    }
    $fileVer = $Version -replace '^v', ''
    if ($Version -like 'v*') { $tag = $Version }
    elseif ($Version -eq 'latest') { $tag = 'latest' }
    else { $tag = "v$Version" }
    $base = "https://github.com/glyphux/glyphux/releases/download/$tag"
    $zip = "glyphux-$fileVer-windows-$Arch.zip"
    return [pscustomobject]@{
        Version = $Version
        ZipName = $zip
        ZipUrl  = "$base/$zip"
        SumsUrl = "$base/SHA256SUMS"
    }
}

# Test-GlyphuxChecksum: verifies the downloaded zip against the release's
# SHA256SUMS listing. -DryRun prints the step without any download.
function Test-GlyphuxChecksum {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ZipPath,
        [Parameter(Mandatory)][string]$SumsUrl,
        [Parameter(Mandatory)][string]$ZipName,
        [switch]$DryRun
    )
    if ($DryRun) {
        Write-Output "Verify SHA256SUMS: fetch $SumsUrl and compare the sha256 of $ZipName"
        return $true
    }
    $sums = (Invoke-WebRequest -UseBasicParsing -Uri $SumsUrl).Content -split "`n"
    $want = $null
    foreach ($line in $sums) {
        $parts = $line.Trim() -split '\s+'
        if ($parts.Count -ge 2 -and $parts[1] -eq $ZipName) {
            $want = $parts[0]
            break
        }
    }
    if (-not $want) {
        throw "SHA256SUMS does not list $ZipName"
    }
    $got = (Get-FileHash -Algorithm SHA256 -Path $ZipPath).Hash.ToLowerInvariant()
    if ($got -ne $want.ToLowerInvariant()) {
        throw "checksum mismatch for ${ZipName}: want $want, got $got"
    }
    return $true
}

# Invoke-GlyphuxInstall: download -> verify -> extract -> shortcut -> launch.
# -DryRun prints the plan and returns without touching anything.
function Invoke-GlyphuxInstall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ZipUrl,
        [Parameter(Mandatory)][string]$SumsUrl,
        [Parameter(Mandatory)][string]$ZipName,
        [string]$Version = 'unknown',
        [string]$InstallRoot = (Join-Path (Get-GlyphuxLocalAppData) 'Programs\Glyphux'),
        [string]$DataDir = (Join-Path (Get-GlyphuxLocalAppData) 'Glyphux'),
        [string]$ShortcutDir = (Get-GlyphuxShortcutDir),
        [switch]$DryRun
    )
    $glyphuxd = Join-Path $InstallRoot 'glyphuxd.exe'
    $lnk = Join-Path $ShortcutDir 'Glyphux.lnk'

    if ($DryRun) {
        Write-Output '[DRY RUN] Plan (nothing was downloaded, written, or launched):'
        Write-Output "Release: $ZipUrl"
        Write-Output "Checksum: verify sha256 of $ZipName against $SumsUrl (SHA256SUMS)"
        Write-Output "Install to: $InstallRoot"
        Write-Output "Data in: $DataDir"
        Write-Output "Start Menu shortcut: $lnk -> $glyphuxd"
        Write-Output "Launch: Start-Process $glyphuxd (hidden)"
        return
    }

    # 1. Download the archive to a temp path.
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) $ZipName
    Write-Output "Downloading $ZipUrl"
    Invoke-WebRequest -UseBasicParsing -Uri $ZipUrl -OutFile $tmp

    # 2. Verify against the release SHA256SUMS BEFORE extracting anything.
    Test-GlyphuxChecksum -ZipPath $tmp -SumsUrl $SumsUrl -ZipName $ZipName

    # 3. Extract into the per-user install root (zip carries the binaries +
    #    VERSION at its root).
    New-Item -ItemType Directory -Force -Path $InstallRoot | Out-Null
    Expand-Archive -Path $tmp -DestinationPath $InstallRoot -Force

    # 4. Per-user data directory.
    New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

    # 5. Start Menu shortcut to the daemon.
    New-Item -ItemType Directory -Force -Path $ShortcutDir | Out-Null
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut($lnk)
    $sc.TargetPath = $glyphuxd
    $sc.WorkingDirectory = $InstallRoot
    $sc.Save()

    # 6. Launch the daemon hidden; the web wizard is one browser hop away.
    Start-Process -FilePath $glyphuxd -WorkingDirectory $InstallRoot -WindowStyle Hidden

    Remove-Item -Path $tmp -ErrorAction SilentlyContinue
    Write-Output "Installed glyphux $Version to $InstallRoot (data in $DataDir)"
}

# Main flow — runs only when executed as a script (dot-sourcing imports the
# functions for tests without installing anything). Network errors surface
# as one clear user-facing message; success behavior is unchanged.
if ($MyInvocation.InvocationName -ne '.') {
    try {
        $dry = $DryRun -or $WhatIfPreference
        $resolvedVersion = if ($env:GLYPHUX_VERSION) { $env:GLYPHUX_VERSION } else { 'latest' }
        $asset = Get-GlyphuxReleaseAsset -Version $resolvedVersion -Arch (Get-GlyphuxArchitecture) -DryRun:$dry
        Invoke-GlyphuxInstall -ZipUrl $asset.ZipUrl -SumsUrl $asset.SumsUrl -ZipName $asset.ZipName -Version $asset.Version -DryRun:$dry
    }
    catch {
        throw "glyphux install failed: failed to reach the release server — check connectivity or set GLYPHUX_VERSION ($($_.Exception.Message))"
    }
}
