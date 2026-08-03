<#
.SYNOPSIS
    Behavior-first test for SPEC G7 (ARM64). No native windows/arm64 build
    is published today, so an ARM64 machine must NEVER silently request a
    dead windows-arm64.zip URL. Get-GlyphuxReleaseAsset must fall back to
    windows/amd64 and emit an explicit, written emulation notice (also in
    -DryRun). amd64 machines must be unaffected (no notice, no fallback).

    Run: pwsh -NoProfile -File tests/install-arm64.ps1
#>
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'windows\install.ps1')

$failures = 0
function Write-Case {
    param([string]$Given, [string]$When, [string]$Then, [bool]$Pass, [string]$Detail = '')
    $tag = if ($Pass) { 'PASS' } else { 'FAIL' }
    $color = if ($Pass) { 'Green' } else { 'Red' }
    Write-Host ''
    Write-Host "[$tag] $Then" -ForegroundColor $color
    Write-Host "  Given: $Given"
    Write-Host "  When:  $When"
    if ($Detail) { Write-Host "  Detail: $Detail" }
    if (-not $Pass) { $script:failures++ }
}

try {
    # === Case 1: ARM64 -> amd64 fallback with a written notice ===
    Write-Host ''
    Write-Host '=== G7 Case 1: ARM64 falls back to amd64 (no dead URL) ==='
    $asset = Get-GlyphuxReleaseAsset -Version 'v0.2.0' -Arch 'arm64'
    $notice = $script:GlyphuxArchNotice
    Write-Case 'an ARM64 machine (PROCESSOR_ARCHITECTURE=ARM64)' `
               -When   "the release asset resolves for arch 'arm64'" `
               -Then   "the zip URL targets windows-amd64.zip (never a dead windows-arm64.zip)" `
               -Pass   ($asset.ZipUrl -like '*glyphux-0.2.0-windows-amd64.zip') `
               -Detail "ZipUrl: $($asset.ZipUrl)"
    Write-Case 'an ARM64 machine' `
               -When   "the release asset resolves for arch 'arm64'" `
               -Then   "an explicit written notice explains the amd64 (x64 emulation) fallback" `
               -Pass   (($notice -like '*arm64*') -and ($notice -like '*amd64*')) `
               -Detail "notice: '$notice'"

    # === Case 2: amd64 is unaffected ===
    Write-Host ''
    Write-Host '=== G7 Case 2: amd64 is unaffected ==='
    $asset = Get-GlyphuxReleaseAsset -Version 'v0.2.0' -Arch 'amd64'
    Write-Case 'an amd64 machine' `
               -When   "the release asset resolves for arch 'amd64'" `
               -Then   "the zip URL targets windows-amd64.zip and no notice is emitted" `
               -Pass   (($asset.ZipUrl -like '*windows-amd64.zip') -and ($script:GlyphuxArchNotice -eq '')) `
               -Detail "ZipUrl: $($asset.ZipUrl) notice: '$($script:GlyphuxArchNotice)'"

    # === Case 3: -DryRun on ARM64 also falls back (plan stays honest) ===
    Write-Host ''
    Write-Host '=== G7 Case 3: -DryRun ARM64 fallback ==='
    $asset = Get-GlyphuxReleaseAsset -Version 'v0.2.0' -Arch 'arm64' -DryRun
    Write-Case 'an ARM64 machine running -DryRun' `
               -When   "the release asset resolves for arch 'arm64' in dry-run mode" `
               -Then   "the plan URL targets windows-amd64.zip and the notice is recorded" `
               -Pass   (($asset.ZipUrl -like '*windows-amd64.zip') -and ($script:GlyphuxArchNotice -ne '')) `
               -Detail "ZipUrl: $($asset.ZipUrl) notice: '$($script:GlyphuxArchNotice)'"

    # === Case 4: architecture detection returns a real goarch ===
    Write-Host ''
    Write-Host '=== G7 Case 4: architecture detection ==='
    $arch = Get-GlyphuxArchitecture
    Write-Case 'a build machine' `
               -When   "Get-GlyphuxArchitecture runs" `
               -Then   "it returns one of the known goarch values (amd64 | arm64)" `
               -Pass   ($arch -in @('amd64', 'arm64')) `
               -Detail "detected: $arch"

    # === Case 5: C4 — invalid version strings fail closed BEFORE they ===
    # === are interpolated into URLs/paths.                            ===
    Write-Host ''
    Write-Host '=== C4 Case 5: invalid version strings are rejected ==='
    $bad1 = $null
    try { Get-GlyphuxReleaseAsset -Version '..\..\evil' -Arch 'amd64' | Out-Null } catch { $bad1 = $_ }
    Write-Case "a version string with path traversal ('..\..\evil')" `
               -When   "Get-GlyphuxReleaseAsset resolves the release asset" `
               -Then   "it fails closed with a clear error (no URL/path is built from it)" `
               -Pass   ($null -ne $bad1) `
               -Detail "err: $(if ($bad1) { $bad1.Exception.Message } else { 'NO error (BAD)' })"
    $bad2 = $null
    try { Get-GlyphuxReleaseAsset -Version '0.2.0; rm -rf /' -Arch 'amd64' | Out-Null } catch { $bad2 = $_ }
    Write-Case "a version string with shell metacharacters ('0.2.0; rm -rf /')" `
               -When   "Get-GlyphuxReleaseAsset resolves the release asset" `
               -Then   "it fails closed with a clear error" `
               -Pass   ($null -ne $bad2) `
               -Detail "err: $(if ($bad2) { $bad2.Exception.Message } else { 'NO error (BAD)' })"
    $good = $null
    try { $good = Get-GlyphuxReleaseAsset -Version 'v0.2.0' -Arch 'amd64' } catch { $good = $null }
    Write-Case "a normal version ('v0.2.0')" `
               -When   "Get-GlyphuxReleaseAsset resolves the release asset" `
               -Then   "it still resolves fine (validation does not reject valid semvers)" `
               -Pass   ($null -ne $good) `
               -Detail "ZipUrl: $(if ($good) { $good.ZipUrl } else { 'null' })"
}
finally {
    Remove-Item Env:\LOCALAPPDATA -ErrorAction SilentlyContinue
}

if ($failures -gt 0) {
    Write-Host "`ninstall-arm64: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`ninstall-arm64: ALL PASS" -ForegroundColor Green
exit 0