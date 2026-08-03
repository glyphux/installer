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

# --- I4 release-integrity fixtures: a hermetic release tree the stubbed ---
# --- web layer serves (zip + SHA256SUMS + release-manifest.json + optional ---
# --- .sig), a signature-verification stub, and fetch recording so tests ---
# --- prove the flow fetched the manifest/sig/checksum in the right order ---
# --- and never touched a real network endpoint. --
$script:HarnessReleaseTree = Join-Path $script:HarnessWork 'release-tree'
[System.IO.Directory]::CreateDirectory($script:HarnessReleaseTree) | Out-Null
$script:HarnessTreeZipName = $script:HarnessZipName
$script:HarnessZipSize = (Get-Item -Path $script:HarnessZip).Length
Copy-Item -Path $script:HarnessZip -Destination (Join-Path $script:HarnessReleaseTree $script:HarnessZipName) -Force
Set-Content -Path (Join-Path $script:HarnessReleaseTree 'SHA256SUMS') -Value $script:HarnessSums -Encoding ascii
$script:HarnessManifest = [ordered]@{
    version   = '0.2.0'
    channel   = 'stable'
    platforms = @([ordered]@{
        goos   = 'windows'
        goarch = 'amd64'
        zip    = $script:HarnessZipName
        sha256 = $harnessHash
        size   = $script:HarnessZipSize
    })
}
Set-Content -Path (Join-Path $script:HarnessReleaseTree 'release-manifest.json') -Value ($script:HarnessManifest | ConvertTo-Json -Depth 6) -Encoding ascii
$script:HarnessSigsOverride = $null      # serve a release-manifest.json.sig body (optional)
$script:HarnessManifestOverride = $null # override the served manifest body (cross-check/tamper cases)
$script:HarnessSigFetchTransportError = $false # simulate a NON-404 failure on the .sig fetch (INST-LOW-2)
$script:HarnessUseRealSigVerify = $false       # when true, the sig stub delegates to the real gpg verifier (S8 full-flow)
$script:HarnessFetches = @()            # every Uri the stubbed web layer served (URLs only)
$script:HarnessSigValid = $true         # the stubbed Test-GlyphuxManifestSignature result
$script:HarnessSigCalls = @()           # signature-verification records (Map/Sig/Key paths)
try { $script:HarnessRealSigVerify = ${function:Test-GlyphuxManifestSignature} } catch { $script:HarnessRealSigVerify = $null }  # real gpg verifier (S8); null until install.ps1 defines it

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
    $script:HarnessFetches += $Uri
    $leaf = $Uri.TrimEnd('/').Split('/')[-1]
    if ($OutFile) {
        # Download: honor a zip override first (fail-closed cases), else serve
        # from the release tree, else the plain fixture zip.
        $src = $null
        if ($script:HarnessZipOverride) { $src = $script:HarnessZipOverride }
        elseif ($script:HarnessReleaseTree -and (Test-Path (Join-Path $script:HarnessReleaseTree $leaf))) { $src = Join-Path $script:HarnessReleaseTree $leaf }
        else { $src = $script:HarnessZip }
        if (-not $src -or -not (Test-Path $src)) { throw "harness: no zip to serve for '$Uri'" }
        Copy-Item -Path $src -Destination $OutFile -Force
        return $null
    }
    if ($Uri -like '*SHA256SUMS*') {
        $sums = if ($script:HarnessSumsOverride) { $script:HarnessSumsOverride } else { $script:HarnessSums }
        return [pscustomobject]@{ Content = $sums }
    }
    if ($Uri -like '*release-manifest.json.sig') {
        if ($script:HarnessSigFetchTransportError) {
            # INST-LOW-2 honesty: a transport failure (no HTTP response) must
            # NOT look like "release has no .sig". The plain exception carries
            # no Response, so install.ps1's 404/410 detection treats it as a
            # real fetch error and fails closed.
            throw 'harness: simulated transport failure (no HTTP response) for the sig fetch'
        }
        if ($script:HarnessSigsOverride) { return [pscustomobject]@{ Content = $script:HarnessSigsOverride } }
        $p = Join-Path $script:HarnessReleaseTree $leaf
        if ($script:HarnessReleaseTree -and (Test-Path $p)) { return [pscustomobject]@{ Content = (Get-Content -Raw -Path $p) } }
        # A missing .sig is a genuine HTTP 404 (this release is unsigned) —
        # thrown as a WebException with a 404-carrying response so the flow
        # can distinguish it from a transport error (INST-LOW-2).
        throw (New-HarnessNotFound)
    }
    if ($Uri -like '*release-manifest.json') {
        if ($script:HarnessManifestOverride) { return [pscustomobject]@{ Content = $script:HarnessManifestOverride } }
        # When a zip override is active, serve a manifest CONSISTENT with that
        # zip (same hash/size) so the flow reaches the stage under test
        # (extraction/health/state-write) instead of aborting at the cross-check.
        if ($script:HarnessZipOverride) { return [pscustomobject]@{ Content = (Get-HarnessManifestForZip $script:HarnessZipOverride) } }
        $p = Join-Path $script:HarnessReleaseTree $leaf
        if ($script:HarnessReleaseTree -and (Test-Path $p)) { return [pscustomobject]@{ Content = (Get-Content -Raw -Path $p) } }
        throw "harness: release tree has no '$leaf'"
    }
    throw "harness: unexpected web request '$Uri'"
}

# New-HarnessNotFound: a WebException whose Response reports HTTP 404 — the
# stub's way of saying "this release has no .sig" (vs a transport error,
# which has no Response). HarnessNotFoundResponse is a minimal WebResponse
# exposing StatusCode, mirroring HttpWebResponse's shape for the flow's
# 404/410 detection.
if (-not ('HarnessNotFoundResponse' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Net;
public sealed class HarnessNotFoundResponse : WebResponse {
    public HttpStatusCode StatusCode { get { return HttpStatusCode.NotFound; } }
    public override long ContentLength { get { return 0; } }
    public override string ContentType { get { return "text/plain"; } }
    public override Uri ResponseUri { get { return new Uri("http://harness.invalid/"); } }
}
'@
}
function New-HarnessNotFound {
    return [System.Net.WebException]::new('The remote server returned an error: (404) Not Found.', $null, [System.Net.WebExceptionStatus]::ProtocolError, (New-Object HarnessNotFoundResponse))
}

# Get-HarnessManifestForZip: a release-manifest.json body whose windows
# sha256/size match the given zip (keeps override fixtures self-consistent).
function Get-HarnessManifestForZip {
    param([string]$ZipPath)
    $h = (Get-FileHash -Algorithm SHA256 -Path $ZipPath).Hash.ToLowerInvariant()
    return (@{
        version   = '0.2.0'
        channel   = 'stable'
        platforms = @(@{ goos = 'windows'; goarch = 'amd64'; zip = $script:HarnessZipName; sha256 = $h; size = (Get-Item $ZipPath).Length })
    } | ConvertTo-Json -Depth 6)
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
# I4: the signature verifier is stubbed so the trust-chain TESTS run even
# without gpg installed; $script:HarnessRealSigVerify keeps the real gpg
# verifier for the S8 crypto round-trip when gpg is present.
function Test-GlyphuxManifestSignature {
    [CmdletBinding()]
    param([string]$ManifestPath, [string]$SigPath, [string]$KeyPath)
    $script:HarnessSigCalls += [pscustomobject]@{ ManifestPath = $ManifestPath; SigPath = $SigPath; KeyPath = $KeyPath }
    if ($script:HarnessUseRealSigVerify -and $script:HarnessRealSigVerify) {
        # S8 full-flow: drive the REAL gpg verifier through the install flow
        # (not just a direct call) so the trust chain is exercised end-to-end.
        return & $script:HarnessRealSigVerify -ManifestPath $ManifestPath -SigPath $SigPath -KeyPath $KeyPath
    }
    if (-not $script:HarnessSigValid) { throw 'signature verification failed (harness stub)' }
    return $true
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
        [int]$Port = 8091,
        [string]$ManifestUrl = 'https://example.invalid/release-manifest.json',
        [string]$SigUrl = 'https://example.invalid/release-manifest.json.sig',
        [string]$KeyPath = '',
        [bool]$RequireSignature = $false
    )
    $script:HarnessStartCalls = @()
    $script:HarnessStopCalls = 0
    $script:HarnessHealthUp = $HealthUp
    $script:HarnessShortcutCalls = @()
    $script:HarnessFetches = @()
    $script:HarnessSigCalls = @()
    Invoke-GlyphuxInstall -ZipUrl 'https://example.invalid/glyphux-0.2.0-windows-amd64.zip' `
        -SumsUrl 'https://example.invalid/SHA256SUMS' -ZipName $script:HarnessZipName `
        -ManifestUrl $ManifestUrl -SigUrl $SigUrl -KeyPath $KeyPath -RequireSignature:$RequireSignature `
        -Version $Version -InstallRoot $InstallRoot -DataDir $DataDir -Channel $Channel `
        -ShortcutDir $ShortcutDir -Port $Port -HealthTimeoutSec $HealthTimeoutSec | Out-Null
    return $script:HarnessStartCalls
}

function Remove-GlyphuxHarness {
    Remove-Item Env:\LOCALAPPDATA -ErrorAction SilentlyContinue
    Remove-Item Env:\GLYPHUX_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item -Path $script:HarnessWork -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path (Join-Path ([System.IO.Path]::GetTempPath()) 'glyphux-stage-*') -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path (Join-Path ([System.IO.Path]::GetTempPath()) 'glyphux-integrity-*') -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path (Join-Path ([System.IO.Path]::GetTempPath()) 'glyphux-gpg-*') -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path (Join-Path ([System.IO.Path]::GetTempPath()) 'glyphux-0.2.0-windows-amd64.zip') -Force -ErrorAction SilentlyContinue
}