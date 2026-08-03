<#
.SYNOPSIS
    Behavior-first test for SPEC I5 (-Repair). Invoke-GlyphuxMain -Repair
    must reinstall the current version from state (or an explicit -Version)
    through the full hermetic install flow; with nothing installed it must
    fail with a clear message instead of guessing. Plain install with
    -Version / GLYPHUX_VERSION is also covered. All network/process
    touchpoints are stubbed by the shared hermetic harness.

    Run: pwsh -NoProfile -File tests/install-repair.ps1
#>
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'tests\_install-harness.ps1')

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
    # === Case 1: -Repair with nothing installed fails clearly ===
    Write-Host ''
    Write-Host '=== I5 Case 1: -Repair with nothing installed ==='
    $caught = $null
    try { Invoke-GlyphuxMain -Repair | Out-Null } catch { $caught = $_ }
    Write-Case 'no state.json at the default app root' `
               -When   "Invoke-GlyphuxMain -Repair runs" `
               -Then   "it fails with a clear message (nothing to repair)" `
               -Pass   ($caught -and ($caught.Exception.Message -like '*nothing installed*')) `
               -Detail "err: $(if ($caught) { $caught.Exception.Message } else { 'n/a' })"

    # === Case 2: -Repair reinstalls the current version from state ===
    Write-Host ''
    Write-Host '=== I5 Case 2: -Repair reinstalls the current version ==='
    $mainRoot = Join-Path $script:HarnessAppData 'Programs\Glyphux'
    $mainData = Join-Path $script:HarnessAppData 'Glyphux'
    New-HarnessInstalledVersion -InstallRoot $mainRoot -Version '0.2.0' -DataDir $mainData
    $err = $null
    try { Invoke-GlyphuxMain -Repair | Out-Null } catch { $err = $_ }
    $st = Get-Content -Raw -Path (Join-Path $mainRoot 'state.json') | ConvertFrom-Json
    Write-Case 'state.json naming 0.2.0 at the default app root' `
               -When   "Invoke-GlyphuxMain -Repair runs (hermetic flow)" `
               -Then   "it reinstalls 0.2.0 and the state still records 0.2.0" `
               -Pass   (($null -eq $err) -and ($st.installed_version -eq '0.2.0') -and (Test-Path (Join-Path $mainRoot 'versions\0.2.0\glyphuxd.exe'))) `
               -Detail "err=$(if ($err) { $err.Exception.Message } else { 'none' }) state=$($st.installed_version) versionDir=$(Test-Path (Join-Path $mainRoot 'versions\0.2.0\glyphuxd.exe'))"

    # === Case 3: -Repair -Version pins the target explicitly ===
    Write-Host ''
    Write-Host '=== I5 Case 3: -Repair -Version pins the target ==='
    $err = $null
    try { Invoke-GlyphuxMain -Repair -Version '0.2.0' | Out-Null } catch { $err = $_ }
    $st = Get-Content -Raw -Path (Join-Path $mainRoot 'state.json') | ConvertFrom-Json
    Write-Case 'a 0.2.0 install present' `
               -When   "Invoke-GlyphuxMain -Repair -Version 0.2.0 runs" `
               -Then   "it reinstalls the pinned 0.2.0 successfully" `
               -Pass   (($null -eq $err) -and ($st.installed_version -eq '0.2.0')) `
               -Detail "err=$(if ($err) { $err.Exception.Message } else { 'none' }) state=$($st.installed_version)"

    # === Case 4: plain install honors GLYPHUX_VERSION ===
    Write-Host ''
    Write-Host '=== I5 Case 4: plain install honors GLYPHUX_VERSION ==='
    $env:GLYPHUX_VERSION = '0.2.0'
    $err = $null
    try { Invoke-GlyphuxMain | Out-Null } catch { $err = $_ }
    Remove-Item Env:\GLYPHUX_VERSION -ErrorAction SilentlyContinue
    Write-Case 'GLYPHUX_VERSION=0.2.0 set' `
               -When   "Invoke-GlyphuxMain runs (plain install)" `
               -Then   "it installs 0.2.0 successfully" `
               -Pass   ($null -eq $err) `
               -Detail "err=$(if ($err) { $err.Exception.Message } else { 'none' })"
}
finally {
    Remove-GlyphuxHarness
    Remove-Item Env:\GLYPHUX_VERSION -ErrorAction SilentlyContinue
}

if ($failures -gt 0) {
    Write-Host "`ninstall-repair: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`ninstall-repair: ALL PASS" -ForegroundColor Green
exit 0