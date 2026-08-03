<#
.SYNOPSIS
    Shared hermetic harness for behavior-first install tests (dot-sourced —
    NOT a test itself). Builds a real fixture zip (glyphux.exe, glyphuxd.exe,
    VERSION) with a matching SHA256SUMS, a fresh temp LOCALAPPDATA, and stubs
    for every network / process / system touchpoint so tests never hit the
    network, spawn a real process, or mutate a real machine.

    It dot-sources windows/install.ps1 and then shadows:
      Invoke-WebRequest  -> copies the fixture zip on -OutFile; returns the
                            local SHA256SUMS for a sums request; throws on
                            anything unexpected.
      Start-Process      -> records {$Path, $env:GLYPHUX_DATA_DIR} and
                            returns $null (no real spawn).
      Get-Process / Stop-Process / Test-GlyphuxHealth / Stop-GlyphuxDaemon
      -> controlled no-ops.
    $script:HarnessHealthUp controls the post-swap health check; a
    $script:HarnessZipOverride / HarnessSumsOverride pair can serve a bad
    archive to exercise fail-closed validation.

    Exposes Invoke-GlyphuxHermeticInstall, which drives the REAL
    Invoke-GlyphuxInstall end-to-end.
#>
$ErrorActionPreference = 'Stop'
$script:HarnessRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $script:HarnessRoot 'windows\install.ps1')

$script:HarnessWork = Join-Path ([System.IO.Path]::GetTempPath()) "glyphux-harness-$PID"
[System.IO.Directory]::CreateDirectory($script:HarnessWork) | Out-Null
$script:HarnessAppData = Join-Path $script:HarnessWork 'appdata'
[System.IO.Directory]::CreateDirectory($script:HarnessAppData) | Out-Null
$env:LOCALAPPDATA = $script:HarnessAppData

# Real fixture zip: glyphux.exe, glyphuxd.exe, VERSION (artifact contract).
$script:HarnessSrc = Join-Path $script:HarnessWork 'src'
[System.IO.Directory]::CreateDirectory($script:HarnessSrc) | Out-Null
Set-Content -Path (Join-Path $script:HarnessSrc 'glyphux.exe') -Value 'fake-cli' -NoNewline
Set-Content -Path (Join-Path $script:HarnessSrc 'glyphuxd.exe') -Value 'fake-daemon' -NoNewline
Set-Content -Path (Join-Path $script:HarnessSrc 'VERSION') -Value '0.2.0' -NoNewline
Add-Type -AssemblyName System.IO.Compression.FileSystem
$script:HarnessZip = Join-Path $script:HarnessWork 'glyphux-0.2.0-windows-amd64.zip'
[System.IO.Compression.ZipFile]::CreateFromDirectory($script:HarnessSrc, $script:HarnessZip)
$script:HarnessZipName = Split-Path -Leaf $script:HarnessZip
$harnessHash = (Get-FileHash -Algorithm SHA256 -Path $script:HarnessZip).Hash.ToLowerInvariant()
$script:HarnessSums = "$harnessHash  $script:HarnessZipName"

# Override plumbing for fail-closed validation cases.
$script:HarnessZipOverride = $null
$script:HarnessSumsOverride = $null

$script:HarnessHealthUp = $true          # health-check result (default healthy)
$script:HarnessStopCalls = 0             # Stop-GlyphuxDaemon invocations
$script:HarnessStartCalls = @()          # Start-Process records (path + env)

# --- F1 hermeticity: the install flow must NEVER touch a real Start Menu ---
# --- dir or create a real COM shortcut (Windows host mutation). The      ---
# --- harness (a) forces Get-GlyphuxShortcutDir to a temp dir under       ---
# --- HarnessWork and (b) replaces New-GlyphuxShortcut with a recording   ---
# --- stub (no COM, no host mutation) so engine tests are hermetic on     ---
# --- Windows AND Linux. Tests assert the stub was called with the         ---
# --- launcher target.                                                     ---
$script:HarnessShortcutDir = Join-Path $script:HarnessWork 'shortcuts'
[System.IO.Directory]::CreateDirectory($script:HarnessShortcutDir) | Out-Null
$script:HarnessShortcutCalls = @()
function Get-GlyphuxShortcutDir {
    return $script:HarnessShortcutDir
}
function New-GlyphuxShortcut {
    [CmdletBinding()]
    param([string]$ShortcutDir, [string]$InstallRoot, [string]$Version, [switch]$DryRun)
    $script:HarnessShortcutCalls += [pscustomobject]@{
        ShortcutDir  = $ShortcutDir
        InstallRoot  = $InstallRoot
        Version      = $Version
        LauncherPath = Join-Path (Join-Path $InstallRoot "versions\$Version") 'launcher\launcher.ps1'
        DryRun       = [bool]$DryRun
    }
    # Hermetic: NO COM, NO host mutation. The REAL function's launcher
    # target is asserted statically in install-transactional (Case E).
}

function Invoke-WebRequest {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Uri, [switch]$UseBasicParsing, [string]$OutFile, [int]$TimeoutSec)
    if ($OutFile) {
        $src = if ($script:HarnessZipOverride) { $script:HarnessZipOverride } else { $script:HarnessZip }
        Copy-Item -Path $src -Destination $OutFile -Force
        return $null
    }
    if ($Uri -like '*SHA256SUMS*') {
        $sums = if ($script:HarnessSumsOverride) { $script:HarnessSumsOverride } else { $script:HarnessSums }
        return [pscustomobject]@{ Content = $sums }
    }
    throw "harness: unexpected web request '$Uri'"
}
function Start-Process {
    [CmdletBinding()]
    param([string]$FilePath, [string]$WorkingDirectory, [string]$WindowStyle, [switch]$PassThru, [string]$RedirectStandardOutput, [string]$RedirectStandardError)
    $script:HarnessStartCalls += [pscustomobject]@{ Path = $FilePath; DataDirEnv = $env:GLYPHUX_DATA_DIR; WorkingDirectory = $WorkingDirectory }
    return $null
}
function Get-Process { return @() }
function Stop-Process { }
function Test-GlyphuxHealth {
    [CmdletBinding()] param([string]$Url, [int]$TimeoutSec = 2)
    return $script:HarnessHealthUp
}
function Stop-GlyphuxDaemon {
    [CmdletBinding()] param([int]$Port = 8080, [switch]$DryRun)
    $script:HarnessStopCalls++
}

# Build a usable fake installed layout for rollback / repair / downgrade
# tests: versions/<ver>/glyphuxd.exe + state.json + current.json.
function New-HarnessInstalledVersion {
    param([string]$InstallRoot, [string]$Version, [string]$DataDir)
    $vd = Join-Path $InstallRoot "versions\$Version"
    [System.IO.Directory]::CreateDirectory($vd) | Out-Null
    Set-Content -Path (Join-Path $vd 'glyphuxd.exe') -Value 'previous-version' -NoNewline
    Set-Content -Path (Join-Path $InstallRoot 'state.json') -Value (@{
        installed_version = $Version; current = $Version; data_root = $DataDir; channel = 'stable'
    } | ConvertTo-Json) -Encoding utf8
    Set-Content -Path (Join-Path $InstallRoot 'current.json') -Value (@{ current = $Version } | ConvertTo-Json) -Encoding utf8
}

# Invoke-GlyphuxHermeticInstall: drive the REAL install flow hermetically.
function Invoke-GlyphuxHermeticInstall {
    [CmdletBinding()]
    param(
        [string]$Version = '0.2.0',
        [bool]$HealthUp = $true,
        [int]$HealthTimeoutSec = 5,
        [string]$InstallRoot = (Join-Path $script:HarnessAppData 'Programs\Glyphux'),
        [string]$DataDir = (Join-Path $script:HarnessAppData 'Glyphux'),
        [string]$ShortcutDir = (Join-Path $script:HarnessWork 'shortcuts'),
        [string]$Channel = 'stable',
        [int]$Port = 8091
    )
    $script:HarnessStartCalls = @()
    $script:HarnessStopCalls = 0
    $script:HarnessHealthUp = $HealthUp
    $script:HarnessShortcutCalls = @()
    Invoke-GlyphuxInstall -ZipUrl 'https://example.invalid/glyphux-0.2.0-windows-amd64.zip' `
        -SumsUrl 'https://example.invalid/SHA256SUMS' -ZipName $script:HarnessZipName `
        -Version $Version -InstallRoot $InstallRoot -DataDir $DataDir -Channel $Channel `
        -ShortcutDir $ShortcutDir -Port $Port -HealthTimeoutSec $HealthTimeoutSec | Out-Null
    return $script:HarnessStartCalls
}

function Remove-GlyphuxHarness {
    Remove-Item Env:\LOCALAPPDATA -ErrorAction SilentlyContinue
    Remove-Item Env:\GLYPHUX_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item -Path $script:HarnessWork -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path (Join-Path ([System.IO.Path]::GetTempPath()) 'glyphux-stage-*') -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path (Join-Path ([System.IO.Path]::GetTempPath()) 'glyphux-0.2.0-windows-amd64.zip') -Force -ErrorAction SilentlyContinue
}