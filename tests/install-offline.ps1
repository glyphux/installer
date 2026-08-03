<#
.SYNOPSIS
    Behavior-first test for SPEC INST-02 — -DryRun is truly offline and
    writes nothing.

.DESCRIPTION
    Dot-sources windows/install.ps1 and replaces every network/mutation
    cmdlet (Invoke-WebRequest, Invoke-RestMethod, Expand-Archive, New-Item,
    Start-Process) with stubs that THROW if called. Runs the install flow
    with -DryRun against a pinned GLYPHUX_VERSION and a fresh empty
    LOCALAPPDATA temp dir, then asserts: no exception (none of the throw-
    stubs fired), the LOCALAPPDATA dir is still empty, and the plan output
    carries the install path / checksum step / shortcut / launch.

    Run: pwsh -NoProfile -File tests/install-offline.ps1
#>
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'windows\install.ps1')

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

# --- Fixture: fresh, empty LOCALAPPDATA ---
$appdata = Join-Path ([System.IO.Path]::GetTempPath()) "glyphux-offline-test-$PID"
[System.IO.Directory]::CreateDirectory($appdata) | Out-Null
$env:GLYPHUX_VERSION = '0.2.0'          # pinned -> offline resolution
$env:LOCALAPPDATA = $appdata            # hermetic install root

# --- Throw-stubs: any real network/download/mutation must fail loudly ---
$script:Called = @()
function ThrowStub {
    param([string]$Name)
    $script:Called += $Name
    throw "INST-02: $Name was invoked during -DryRun (must be fully offline/no-op)"
}
function Invoke-WebRequest {
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Uri, [switch]$UseBasicParsing, [string]$OutFile, [int]$TimeoutSec)
    ThrowStub 'Invoke-WebRequest'
}
function Invoke-RestMethod {
    [CmdletBinding()] param([Parameter(Mandatory)][string]$Uri)
    ThrowStub 'Invoke-RestMethod'
}
function Expand-Archive {
    [CmdletBinding()] param([string]$Path, [string]$DestinationPath, [switch]$Force)
    ThrowStub 'Expand-Archive'
}
function New-Item {
    [CmdletBinding()] param([string]$Path, [string]$ItemType, [switch]$Force)
    ThrowStub 'New-Item'
}
function Start-Process {
    [CmdletBinding()] param([string]$FilePath, [string]$WorkingDirectory, [string]$WindowStyle, [string]$ArgumentList, [string]$Url)
    ThrowStub 'Start-Process'
}

# --- Run the install flow exactly as the main flow would, but -DryRun ---
$asset = Get-GlyphuxReleaseAsset -Version $env:GLYPHUX_VERSION -Arch (Get-GlyphuxArchitecture) -DryRun
$err = $null
$plan = $null
try {
    $plan = Invoke-GlyphuxInstall -ZipUrl $asset.ZipUrl -SumsUrl $asset.SumsUrl -ZipName $asset.ZipName -Version $asset.Version -DryRun | Out-String
} catch {
    $err = $_
}

# --- Case 1: no throw-stub fired (nothing network/mutation attempted) ---
$pass = ($null -eq $err) -and ($script:Called.Count -eq 0)
Write-Case -Given "Invoke-WebRequest/Invoke-RestMethod/Expand-Archive/New-Item/Start-Process stubbed to throw" `
           -When   "the install flow runs with -DryRun (pinned v0.2.0)" `
           -Then   "no exception is raised — none of the cmdlets were invoked" `
           -Pass   $pass `
           -Detail $(if ($err) { "EXCEPTION: $($err.Exception.Message)" } elseif ($script:Called.Count -gt 0) { "stubs fired: $($script:Called -join ', ')" } else { 'no cmdlet invoked' })

# --- Case 2: LOCALAPPDATA still empty (zero files created) ---
$created = @(Get-ChildItem -Path $appdata -Recurse -Force -ErrorAction SilentlyContinue)
$pass = $created.Count -eq 0
Write-Case -Given "fresh empty \$env:LOCALAPPDATA = $appdata" `
           -When   "the -DryRun flow completes" `
           -Then   "the LOCALAPPDATA dir is still empty (zero files written)" `
           -Pass   $pass `
           -Detail "entries found: $($created.Count) $(if ($created.Count) { "-> $($created.Name -join ', ')" } else { '' })"

# --- Case 3: plan output carries the contract text ---
$planText = [string]$plan
$checks = @(
    @{ Needle = "Release: $($asset.ZipUrl)";          What = 'plan release URL' },
    @{ Needle = 'SHA256SUMS';                          What = 'plan checksum step' },
    @{ Needle = (Join-Path $appdata 'Programs\Glyphux'); What = 'plan install path (%LOCALAPPDATA%\Programs\Glyphux)' },
    @{ Needle = 'Start Menu shortcut';                 What = 'plan shortcut step' },
    @{ Needle = 'Launch:';                             What = 'plan launch step' }
)
foreach ($c in $checks) {
    $pass = $planText.Contains($c.Needle)
    Write-Case -Given "plan output of -DryRun" `
               -When   "we search it for '$($c.Needle)'" `
               -Then   "plan text contains: $($c.What)" `
               -Pass   $pass
}

# Cleanup
Remove-Item Env:\GLYPHUX_VERSION -ErrorAction SilentlyContinue
Remove-Item Env:\LOCALAPPDATA -ErrorAction SilentlyContinue
Remove-Item -Path $appdata -Recurse -Force -ErrorAction SilentlyContinue

if ($failures -gt 0) {
    Write-Host "`ninstall-offline: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`ninstall-offline: ALL PASS" -ForegroundColor Green
exit 0