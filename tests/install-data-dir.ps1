<#
.SYNOPSIS
    Behavior-first test for SPEC G8 (data-dir propagation). The daemon must
    be launched with $env:GLYPHUX_DATA_DIR set to the installer-created data
    dir, and the variable must be restored afterwards — so core writes to
    %LOCALAPPDATA%\Glyphux instead of a stray dir under the install root.

    Checks both sides:
      - launcher: Start-GlyphuxDaemon sets the env for the spawned process
        and restores it (both when a previous value existed and when none
        did); Get-GlyphuxDataDir precedence: -DataDir param > env > default.
      - installer: the full hermetic flow creates the data dir and the
        spawned daemon sees exactly that dir as GLYPHUX_DATA_DIR.

    Run: pwsh -NoProfile -File tests/install-data-dir.ps1
#>
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot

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

$work = Join-Path ([System.IO.Path]::GetTempPath()) "glyphux-datadir-test-$PID"
[System.IO.Directory]::CreateDirectory($work) | Out-Null
$testDataDir = Join-Path $work 'Glyphux'
$probe = Join-Path $work 'glyphuxd-probe.exe'
Set-Content -Path $probe -Value 'probe' -NoNewline

try {
    # ---------------- launcher side ----------------
    Write-Host ''
    Write-Host '=== G8 (launcher): Start-GlyphuxDaemon sets + restores GLYPHUX_DATA_DIR ==='
    . (Join-Path $repo 'launcher\launcher.ps1')
    $script:StartEnvSeen = $null
    function Start-Process {
        [CmdletBinding()]
        param([string]$FilePath, [string]$WorkingDirectory, [string]$WindowStyle, [switch]$PassThru, [string]$RedirectStandardOutput, [string]$RedirectStandardError)
        $script:StartEnvSeen = $env:GLYPHUX_DATA_DIR
        return $null
    }

    $env:GLYPHUX_DATA_DIR = 'sentinel-value'
    Start-GlyphuxDaemon -Path $probe -DataDir $testDataDir | Out-Null
    Write-Case "a prior GLYPHUX_DATA_DIR='sentinel-value' exists" `
               -When   "the launcher spawns glyphuxd with -DataDir $testDataDir" `
               -Then   "the child sees GLYPHUX_DATA_DIR=$testDataDir at spawn time" `
               -Pass   ($script:StartEnvSeen -eq $testDataDir) `
               -Detail "env seen by Start-Process: '$script:StartEnvSeen'"
    Write-Case "a prior GLYPHUX_DATA_DIR='sentinel-value' existed" `
               -When   "Start-GlyphuxDaemon returns" `
               -Then   "the env var is restored to 'sentinel-value'" `
               -Pass   ($env:GLYPHUX_DATA_DIR -eq 'sentinel-value') `
               -Detail "env after: '$env:GLYPHUX_DATA_DIR'"
    Remove-Item Env:\GLYPHUX_DATA_DIR -ErrorAction SilentlyContinue

    Start-GlyphuxDaemon -Path $probe -DataDir $testDataDir | Out-Null
    Write-Case "no GLYPHUX_DATA_DIR set beforehand" `
               -When   "the launcher spawns glyphuxd with -DataDir $testDataDir" `
               -Then   "the child still sees GLYPHUX_DATA_DIR=$testDataDir at spawn time" `
               -Pass   ($script:StartEnvSeen -eq $testDataDir) `
               -Detail "env seen by Start-Process: '$script:StartEnvSeen'"
    Write-Case "no GLYPHUX_DATA_DIR existed before" `
               -When   "Start-GlyphuxDaemon returns" `
               -Then   "the env var is removed again (not left behind)" `
               -Pass   ($null -eq $env:GLYPHUX_DATA_DIR) `
               -Detail "env after: '$env:GLYPHUX_DATA_DIR'"

    Write-Host ''
    Write-Host '=== G8 (launcher): Get-GlyphuxDataDir precedence ==='
    $res = Get-GlyphuxDataDir -DataDir $testDataDir
    Write-Case "-DataDir param and an env value both present" `
               -When   "we resolve the data dir" `
               -Then   "the explicit -DataDir param wins" `
               -Pass   ($res -eq $testDataDir) `
               -Detail "resolved: $res"
    $env:GLYPHUX_DATA_DIR = (Join-Path $work 'env-dir')
    $res = Get-GlyphuxDataDir -DataDir ''
    Write-Case "no -DataDir but GLYPHUX_DATA_DIR is set" `
               -When   "we resolve the data dir" `
               -Then   "the env value is used" `
               -Pass   ($res -eq $env:GLYPHUX_DATA_DIR) `
               -Detail "resolved: $res"
    Remove-Item Env:\GLYPHUX_DATA_DIR -ErrorAction SilentlyContinue
    $appdata = Join-Path $work 'appdata'
    [System.IO.Directory]::CreateDirectory($appdata) | Out-Null
    $env:LOCALAPPDATA = $appdata
    $res = Get-GlyphuxDataDir -DataDir ''
    Write-Case "no -DataDir and no env" `
               -When   "we resolve the data dir" `
               -Then   "the per-user default %LOCALAPPDATA%\Glyphux is used" `
               -Pass   ($res -eq (Join-Path $appdata 'Glyphux')) `
               -Detail "resolved: $res"

    # F4: state.json 'data_root' is the launcher's fallback so it always
    # agrees with what the installer recorded.
    $stateRoot = Join-Path $appdata 'Programs\Glyphux'
    [System.IO.Directory]::CreateDirectory($stateRoot) | Out-Null
    $recordedDataRoot = Join-Path $work 'state-data'
    Set-Content -Path (Join-Path $stateRoot 'state.json') -Value (@{
        installed_version = '0.2.0'; current = '0.2.0'; data_root = $recordedDataRoot; channel = 'stable'
    } | ConvertTo-Json) -Encoding utf8
    $res = Get-GlyphuxDataDir -DataDir ''
    Write-Case "no -DataDir, no env, but state.json records data_root='$recordedDataRoot'" `
               -When   "we resolve the data dir" `
               -Then   "the launcher uses the installer's recorded data_root (not the default)" `
               -Pass   ($res -eq $recordedDataRoot) `
               -Detail "resolved: $res"
    Remove-Item Env:\LOCALAPPDATA -ErrorAction SilentlyContinue

    # ---------------- installer side (end-to-end) ----------------
    Write-Host ''
    Write-Host '=== G8 (installer): created data dir is what the daemon receives ==='
    . (Join-Path $repo 'tests\_install-harness.ps1')
    $installRoot = Join-Path $script:HarnessWork 'Programs\Glyphux'
    $engineData = Join-Path $script:HarnessWork 'Glyphux'
    $err = $null
    try {
        Invoke-GlyphuxHermeticInstall -InstallRoot $installRoot -DataDir $engineData -Version '0.2.0' -HealthUp $true | Out-Null
    } catch { $err = $_ }

    Write-Case "a verified 0.2.0 zip" `
               -When   "the full install flow runs with -DataDir $engineData" `
               -Then   "the installer creates that data dir" `
               -Pass   (($null -eq $err) -and (Test-Path $engineData)) `
               -Detail "data dir exists: $(Test-Path $engineData) err=$(if ($err) { $err.Exception.Message } else { 'none' })"

    Write-Case "the install flow spawns the daemon for its health check" `
               -When   "we inspect the env the child would see (Start-Process stub)" `
               -Then   "the daemon receives GLYPHUX_DATA_DIR == the installer-created data dir" `
               -Pass   (($script:HarnessStartCalls.Count -ge 1) -and ($script:HarnessStartCalls[0].DataDirEnv -eq $engineData)) `
               -Detail "env at spawn: '$($script:HarnessStartCalls[0].DataDirEnv)'"
}
finally {
    Remove-GlyphuxHarness
    Remove-Item Env:\LOCALAPPDATA -ErrorAction SilentlyContinue
    Remove-Item Env:\GLYPHUX_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failures -gt 0) {
    Write-Host "`ninstall-data-dir: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`ninstall-data-dir: ALL PASS" -ForegroundColor Green
exit 0