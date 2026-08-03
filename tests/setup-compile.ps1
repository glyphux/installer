<#
.SYNOPSIS
    Behavior-first test for SPEC I6, S14 — COMPILE SMOKE (CONDITIONAL).
    If Inno Setup's ISCC compiler is available (PATH / common locations /
    $env:ISCC_PATH), compiles windows/setup.iss to a temp build dir and
    asserts a Glyphux-Setup-<version>.exe is produced that is a valid
    Windows PE (MZ header). It never RUNS the produced setup.exe (that
    would launch the real installer) — compile-only.

    If ISCC is NOT available, the test SKIPs with a clear message and exits
    0 (it does not fail CI on runners without a Windows iscc). The
    windows-latest setup-exe CI job installs Inno Setup first so this path
    is exercised there.

    Run: pwsh -NoProfile -File tests/setup-compile.ps1
#>
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$issPath = Join-Path $repo 'windows\setup.iss'

# Locate the Inno Setup compiler.
function Find-ISCC {
    $c = Get-Command iscc -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    if ($env:ISCC_PATH -and (Test-Path $env:ISCC_PATH)) { return $env:ISCC_PATH }
    $candidates = @()
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe') }
    if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe') }
    foreach ($cand in $candidates) {
        if ($cand -and (Test-Path $cand)) { return $cand }
    }
    return $null
}

$iscc = Find-ISCC
if (-not $iscc) {
    Write-Host ''
    Write-Host 'SKIP: Inno Setup ISCC.exe is not installed on this runner — compile smoke not exercised here (the windows-latest setup-exe job installs it). Static contract covered by setup-iss.ps1.' -ForegroundColor Yellow
    exit 0
}

$failures = 0
function WriteCase {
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

if (-not (Test-Path $issPath)) {
    Write-Host 'setup-compile: RED — windows/setup.iss does not exist' -ForegroundColor Red
    exit 1
}
$version = (Get-Content -Raw -Path (Join-Path $repo 'VERSION')).Trim()
$work = Join-Path $repo 'build\setup'
[System.IO.Directory]::CreateDirectory($work) | Out-Null

Write-Host "Compiling windows/setup.iss (ISCC=$iscc, Version=$version) -> OutputDir=$work (compile-only, never run)"
& $iscc "/DVersion=$version" (Join-Path $repo 'windows\setup.iss') 2>&1 | Out-Host
$compileOk = ($LASTEXITCODE -eq 0)
WriteCase -Given 'the windows/setup.iss and an installed ISCC' `
          -When   'we compile it (compile-only)' `
          -Then   'ISCC returns 0 (the .iss is valid Inno Setup 6 syntax)' `
          -Pass   $compileOk `
          -Detail "ISCC exit=$LASTEXITCODE"

$exe = Join-Path $work "Glyphux-Setup-$version.exe"
$peOk = (Test-Path $exe) -and ((Get-Item $exe).Length -gt 0)
$mz = $false
if ($peOk) {
    $fs = [System.IO.File]::OpenRead($exe)
    try {
        $b = New-Object byte[] 2
        $null = $fs.Read($b, 0, 2)
        $mz = (($b[0] -eq 0x4D) -and ($b[1] -eq 0x5A))  # 'MZ'
    } finally { $fs.Dispose() }
}
WriteCase -Given 'the compiled output dir' `
          -When   'we check for the setup artifact' `
          -Then   "Glyphux-Setup-$version.exe is produced" `
          -Pass   $peOk `
          -Detail "exe exists: $peOk path=$exe"
WriteCase -Given 'the produced setup.exe' `
          -When   'we read its first bytes' `
          -Then   'it is a valid Windows PE (MZ header)' `
          -Pass   $mz `
          -Detail "MZ header: $mz"
Write-Host ''
Write-Host 'NOTE: the compiled setup.exe was NOT executed (running it would launch the real installer).'
Write-Host "Artifact ready at $exe (upload in the setup-exe CI job)."

if ($failures -gt 0) {
    Write-Host "`nsetup-compile: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`nsetup-compile: ALL PASS" -ForegroundColor Green
exit 0