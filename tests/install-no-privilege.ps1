<#
.SYNOPSIS
    Behavior-first test for SPEC INST-03 — single-user, no admin elevation,
    no service registration (STATIC source-text scan).

.DESCRIPTION
    Reads the raw text of windows/install.ps1 and launcher/launcher.ps1 and
    asserts that NEITHER file contains tokens that would imply admin
    elevation, a Windows service, or a Program Files install: 'New-Service',
    'RunAs', '-Elevate', '-Verb' (i.e. Start-Process ... -Verb RunAs),
    'C:\Program Files', 'Program Files'. It also asserts the install-path
    string references %LOCALAPPDATA% (or LOCALAPPDATA).

    Run: pwsh -NoProfile -File tests/install-no-privilege.ps1
#>
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$installSrc = Get-Content -Raw -Path (Join-Path $root 'windows\install.ps1')
$launcherSrc = Get-Content -Raw -Path (Join-Path $root 'launcher\launcher.ps1')
# The setup.exe wrapper (Inno .iss) inherits the same no-admin / no-service /
# per-user posture — scan it alongside the engine and launcher.
$setupSrc = if (Test-Path (Join-Path $root 'windows\setup.iss')) { Get-Content -Raw -Path (Join-Path $root 'windows\setup.iss') } else { '' }
$setupName = if (Test-Path (Join-Path $root 'windows\setup.iss')) { 'windows/setup.iss' } else { $null }
$files = @(
    @{ Name = 'windows/install.ps1';    Text = $installSrc },
    @{ Name = 'launcher/launcher.ps1'; Text = $launcherSrc }
)
if ($setupName) { $files += @{ Name = $setupName; Text = $setupSrc } }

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

# Privilege/service markers that must be ABSENT from both scripts.
$banned = @('New-Service', 'RunAs', '-Elevate', '-Verb', 'C:\Program Files', 'Program Files')

Write-Host '=== INST-03: static scan for elevation / service / Program Files tokens ==='
foreach ($f in $files) {
    foreach ($token in $banned) {
        $hit = $f.Text -like "*$token*"
        Write-Case -Given "raw text of $($f.Name)" `
                   -When   "we scan for the privilege token '$token'" `
                   -Then   "$($f.Name) does NOT contain '$token'" `
                   -Pass   (-not $hit) `
                   -Detail $(if ($hit) { "FOUND: '$token' present in raw source (looks like admin/service/Program Files behavior)" })
    }
}

Write-Host ''
Write-Host '=== INST-03: install path must be per-user (%LOCALAPPDATA%) ==='
foreach ($f in $files) {
    $hasLocal = ($f.Text -like '*%LOCALAPPDATA%*') -or ($f.Text -like '*LOCALAPPDATA*')
    Write-Case -Given "raw text of $($f.Name)" `
               -When   "we scan for a LOCALAPPDATA reference in the install-path logic" `
               -Then   "$($f.Name) references LOCALAPPDATA (per-user install, not Program Files)" `
               -Pass   $hasLocal
}

if ($failures -gt 0) {
    Write-Host "`ninstall-no-privilege: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`ninstall-no-privilege: ALL PASS" -ForegroundColor Green
exit 0