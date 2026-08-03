<#
.SYNOPSIS
    Behavior-first test for SPEC I1 (single instance + launcher flow).
    Drives the launcher's real Invoke-GlyphuxLaunch with every external
    touchpoint stubbed: health probe, readiness, port-in-use, daemon spawn,
    browser open, logging, and error dialog. No real process, no real port,
    no real browser, no real log write.

    Verifies:
      - an already-healthy instance returns 'already-running' WITHOUT
        spawning a second daemon, but still opens the browser;
      - a cold start spawns the daemon exactly once (with the data dir) and
        returns 'started' once healthy;
      - a port owned by another process produces a clear port-conflict
        error and no spawn;
      - a never-healthy start times out (bounded) and reports a clear error
        that includes the launcher log path;
      - a missing glyphuxd produces a clear 'not found' error.

    Run: pwsh -NoProfile -File tests/launcher-single-instance.ps1
#>
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'launcher\launcher.ps1')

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

$work = Join-Path ([System.IO.Path]::GetTempPath()) "glyphux-launcher-test-$PID"
[System.IO.Directory]::CreateDirectory($work) | Out-Null
$workData = Join-Path $work 'data'
[System.IO.Directory]::CreateDirectory($workData) | Out-Null
$probe = Join-Path $work 'glyphuxd-probe.exe'
Set-Content -Path $probe -Value 'probe' -NoNewline

# Control flags / records
$script:HealthCalls = 0
$script:HealthFlipAfter = 999    # health returns true once this many calls elapse
$script:ReadyState = $true
$script:PortInUse = $false
$script:DaemonStarts = 0
$script:DaemonStartDataDir = ''
$script:BrowserOpens = 0
$script:OpenedUrl = ''
$script:ErrorShown = $null

function Test-GlyphuxHealth {
    [CmdletBinding()] param([string]$Url, [int]$TimeoutSec = 2)
    $script:HealthCalls++
    return ($script:HealthCalls -ge $script:HealthFlipAfter)
}
function Test-GlyphuxReady {
    [CmdletBinding()] param([string]$Url, [int]$TimeoutSec = 2)
    return $script:ReadyState
}
function Test-GlyphuxPortInUse {
    [CmdletBinding()] param([int]$Port)
    return $script:PortInUse
}
function Test-GlyphuxNeedsSetup {
    [CmdletBinding()] param([int]$Port, [int]$TimeoutSec = 2)
    return $false
}
function Start-GlyphuxDaemon {
    [CmdletBinding()] param([string]$Path, [string]$DataDir = '')
    $script:DaemonStarts++
    $script:DaemonStartDataDir = $DataDir
    return $null
}
function Open-GlyphuxWeb {
    [CmdletBinding()] param([string]$Url)
    $script:BrowserOpens++
    $script:OpenedUrl = $Url
}
function Write-GlyphuxLog { }
function Show-GlyphuxError {
    [CmdletBinding()] param([string]$Message)
    $script:ErrorShown = $Message
}

try {
    # === Case 1: already healthy -> single instance, no second daemon ===
    Write-Host ''
    Write-Host '=== I1 Case 1: already-healthy instance (single instance) ==='
    $script:HealthFlipAfter = 1   # first probe healthy
    $res = Invoke-GlyphuxLaunch -GlyphuxdPath $probe -DataDir $workData -Port 8092 -NoBrowser
    Write-Case "an already-healthy health endpoint" `
               -When   "the launcher runs (single instance, no browser)" `
               -Then   "it returns 'already-running' without spawning a second daemon" `
               -Pass   (($res -eq 'already-running') -and ($script:DaemonStarts -eq 0)) `
               -Detail "result=$res daemonStarts=$($script:DaemonStarts) browserOpens=$($script:BrowserOpens)"

    # === Case 1b: already healthy still opens the browser ===
    Write-Host '=== I1 Case 1b: already-healthy instance opens the browser ==='
    $script:HealthCalls = 0
    $script:HealthFlipAfter = 1
    $script:BrowserOpens = 0
    $res = Invoke-GlyphuxLaunch -GlyphuxdPath $probe -DataDir $workData -Port 8092
    Write-Case 'an already-healthy instance' `
               -When   "the launcher runs with browser enabled" `
               -Then   "it still opens the browser (and does not spawn a daemon)" `
               -Pass   (($res -eq 'already-running') -and ($script:BrowserOpens -eq 1) -and ($script:DaemonStarts -eq 0)) `
               -Detail "browserOpens=$($script:BrowserOpens) opened=$($script:OpenedUrl)"

    # === Case 2: cold start spawns once and opens the browser ===
    Write-Host ''
    Write-Host '=== I1 Case 2: cold start -> spawn once + open browser ==='
    $script:HealthCalls = 0
    $script:HealthFlipAfter = 3   # not healthy at top, healthy after the spawn
    $script:PortInUse = $false
    $script:DaemonStarts = 0
    $script:BrowserOpens = 0
    $res = Invoke-GlyphuxLaunch -GlyphuxdPath $probe -DataDir $workData -Port 8093
    Write-Case "a cold start (health down, port free, then healthy on poll)" `
               -When   "the launcher runs" `
               -Then   "it starts the daemon exactly once with the data dir and returns 'started'" `
               -Pass   (($res -eq 'started') -and ($script:DaemonStarts -eq 1) -and ($script:DaemonStartDataDir -eq $workData)) `
               -Detail "result=$res daemonStarts=$($script:DaemonStarts) dataDir=$($script:DaemonStartDataDir)"
    Write-Case 'a cold start that became healthy' `
               -When   "the launcher runs with browser enabled" `
               -Then   "it opens the browser afterwards" `
               -Pass   ($script:BrowserOpens -eq 1) `
               -Detail "browserOpens=$($script:BrowserOpens) opened=$($script:OpenedUrl)"

    # === Case 3: port owned by another process -> clear conflict error ===
    Write-Host ''
    Write-Host '=== I1 Case 3: port conflict ==='
    $script:HealthCalls = 0
    $script:HealthFlipAfter = 999   # health never true
    $script:PortInUse = $true
    $script:DaemonStarts = 0
    $caught = $null
    try { Invoke-GlyphuxLaunch -GlyphuxdPath $probe -DataDir $workData -Port 8092 -NoBrowser | Out-Null } catch { $caught = $_ }
    Write-Case 'health is down but another process owns the port' `
           -When   "the launcher runs" `
           -Then   "it throws a clear port-conflict error and never spawns a daemon" `
           -Pass   ($caught -and ($caught.Exception.Message -like '*8092*') -and ($caught.Exception.Message -like '*in use*') -and ($script:DaemonStarts -eq 0)) `
           -Detail "err=$(if ($caught) { $caught.Exception.Message } else { 'none' }) daemonStarts=$($script:DaemonStarts)"

    # === Case 4: daemon never becomes healthy -> bounded timeout error ===
    Write-Host ''
    Write-Host '=== I1 Case 4: never-healthy start times out cleanly ==='
    $script:HealthCalls = 0
    $script:HealthFlipAfter = 999
    $script:PortInUse = $false
    $script:DaemonStarts = 0
    $script:ErrorShown = $null
    $caught = $null
    try { Invoke-GlyphuxLaunch -GlyphuxdPath $probe -DataDir $workData -Port 8087 -TimeoutSec 1 -NoBrowser | Out-Null } catch { $caught = $_ }
    Write-Case 'a daemon that never becomes healthy' `
           -When   "the launcher polls with a 1s bounded deadline" `
           -Then   "it times out, shows an error, throws, and does not hang" `
           -Pass   ($caught -and ($caught.Exception.Message -like '*did not become healthy*') -and ($caught.Exception.Message -like '*launcher.log*') -and ($script:DaemonStarts -eq 1) -and ($null -ne $script:ErrorShown)) `
           -Detail "daemonStarts=$($script:DaemonStarts) errorShown=$($null -ne $script:ErrorShown) err=$($caught.Exception.Message)"

    # === Case 5: glyphuxd not found ===
    Write-Host ''
    Write-Host '=== I1 Case 5: missing glyphuxd ==='
    $emptyAppData = Join-Path $work 'emptyappdata'
    [System.IO.Directory]::CreateDirectory($emptyAppData) | Out-Null
    $oldLocal = $env:LOCALAPPDATA
    $env:LOCALAPPDATA = $emptyAppData
    $caught = $null
    try { Invoke-GlyphuxLaunch -GlyphuxdPath (Join-Path $work 'nope.exe') -DataDir $workData -Port 8094 -NoBrowser | Out-Null } catch { $caught = $_ }
    if ($null -eq $oldLocal) { Remove-Item Env:\LOCALAPPDATA -ErrorAction SilentlyContinue } else { $env:LOCALAPPDATA = $oldLocal }
    Write-Case "no glyphuxd at the hint, no GLYPHUXD, no per-user install, none on PATH" `
               -When   "the launcher resolves the daemon" `
               -Then   "it throws a clear 'glyphuxd not found' error" `
               -Pass   ($caught -and ($caught.Exception.Message -like '*glyphuxd not found*')) `
               -Detail "err: $(if ($caught) { $caught.Exception.Message } else { 'n/a' })"
}
finally {
    Remove-Item Env:\LOCALAPPDATA -ErrorAction SilentlyContinue
    Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failures -gt 0) {
    Write-Host "`nlauncher-single-instance: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`nlauncher-single-instance: ALL PASS" -ForegroundColor Green
exit 0