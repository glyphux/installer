<#
.SYNOPSIS
    Behavior-first smoke test for windows/install.ps1 -DryRun (Ticket T10d).

.DESCRIPTION
    Asserts the -DryRun plan output contains the artifact-contract pieces
    without any network access or machine mutation: the release URL pattern,
    the per-user install path (%LOCALAPPDATA%\Programs\Glyphux), the
    SHA256SUMS verification step, and the Start Menu shortcut. Uses a pinned
    GLYPHUX_VERSION-style resolution so the test is fully offline.

    Run: pwsh -NoProfile -File tests/install-dryrun-smoke.ps1
#>
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'windows\install.ps1')

$failures = 0
function Assert-Contains {
    param([string]$Haystack, [string]$Needle, [string]$What)
    if ($Haystack -notlike "*$Needle*") {
        Write-Host "FAIL: $What - missing '$Needle' from:" -ForegroundColor Red
        Write-Host $Haystack -ForegroundColor Red
        $script:failures++
    } else {
        Write-Host "ok: $What" -ForegroundColor Green
    }
}

# --- 1. Pinned version resolves offline to the artifact-contract URL shape ---
$asset = Get-GlyphuxReleaseAsset -Version 'v0.2.0' -Arch 'amd64'
Assert-Contains $asset.ZipUrl 'https://github.com/glyphux/glyphux/releases/download/v0.2.0/glyphux-0.2.0-windows-amd64.zip' 'pinned release URL'
Assert-Contains $asset.SumsUrl 'SHA256SUMS' 'SHA256SUMS URL'

# --- 2. Architecture detection is a real goarch ---
$arch = Get-GlyphuxArchitecture
if ($arch -notin @('amd64', 'arm64')) {
    Write-Host "FAIL: Get-GlyphuxArchitecture = $arch" -ForegroundColor Red
    $failures++
} else {
    Write-Host "ok: architecture detection ($arch)" -ForegroundColor Green
}

# --- 3. DryRun plan contains every contract piece ---
$plan = Invoke-GlyphuxInstall -ZipUrl $asset.ZipUrl -SumsUrl $asset.SumsUrl -ZipName $asset.ZipName -DryRun | Out-String
Assert-Contains $plan 'Release:' 'plan release step'
Assert-Contains $plan 'glyphux-0.2.0-windows-amd64.zip' 'plan zip name'
Assert-Contains $plan (Join-Path (Get-GlyphuxLocalAppData) 'Programs\Glyphux') 'plan install path'
Assert-Contains $plan 'SHA256SUMS' 'plan checksum step'
Assert-Contains $plan 'Start Menu shortcut' 'plan shortcut step'
Assert-Contains $plan 'Launch:' 'plan launch step'

# --- 4. Checksum step has its own dry-run plan naming SHA256SUMS ---
$checksumPlan = Test-GlyphuxChecksum -ZipPath 'n/a' -SumsUrl $asset.SumsUrl -ZipName $asset.ZipName -DryRun | Out-String
Assert-Contains $checksumPlan 'SHA256SUMS' 'checksum dry-run step'

if ($failures -gt 0) {
    Write-Host "install-dryrun-smoke: $failures assertion(s) failed" -ForegroundColor Red
    exit 1
}
Write-Host 'install-dryrun-smoke: ALL PASS' -ForegroundColor Green
exit 0
