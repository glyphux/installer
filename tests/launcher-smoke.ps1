<#
.SYNOPSIS
    Behavior-first smoke test for launcher/launcher.ps1 (Option C, no UI —
    Ticket T10d).

.DESCRIPTION
    Asserts the launcher's pure helpers without starting anything: the
    health URL shape, glyphuxd path resolution order (explicit hint, then
    GLYPHUXD, then the installer's per-user location), and the web URL the
    daemon redirects to /setup from. No process is spawned, no port touched.

    Run: pwsh -NoProfile -File tests/launcher-smoke.ps1
#>
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'launcher\launcher.ps1')

$failures = 0
function Assert-Contains {
    param([string]$Haystack, [string]$Needle, [string]$What)
    if ($Haystack -notlike "*$Needle*") {
        Write-Host "FAIL: $What - missing '$Needle' from: $Haystack" -ForegroundColor Red
        $script:failures++
    } else {
        Write-Host "ok: $What" -ForegroundColor Green
    }
}

# --- Health URL is the tiny stable protocol: http://localhost:<port>/healthz ---
$health = Get-GlyphuxHealthUrl -Port 8080
Assert-Contains $health 'http://localhost:8080/healthz' 'health URL (default port)'
$healthAlt = Get-GlyphuxHealthUrl -Port 9090
Assert-Contains $healthAlt 'http://localhost:9090/healthz' 'health URL (custom port)'

# --- Web URL: the daemon redirects the root route to /setup ---
$web = Get-GlyphuxWebUrl -Port 8080
Assert-Contains $web 'http://localhost:8080/setup' 'web URL (/setup)'

# --- Path resolution: explicit hint wins; GLYPHUXD next; then per-user install ---
$probe = Join-Path ([System.IO.Path]::GetTempPath()) "glyphuxd-probe-$PID.exe"
Set-Content -Path $probe -Value 'probe' -ErrorAction Stop
$resolved = Get-GlyphuxdPath -Hint $probe
if ($resolved -ne $probe) {
    Write-Host "FAIL: Get-GlyphuxdPath hint resolution = $resolved" -ForegroundColor Red
    $failures++
} else {
    Write-Host 'ok: glyphuxd hint resolution' -ForegroundColor Green
}

$env:GLYPHUXD = $probe
$resolved = Get-GlyphuxdPath -Hint ''
Remove-Item Env:\GLYPHUXD -ErrorAction SilentlyContinue
if ($resolved -ne $probe) {
    Write-Host "FAIL: Get-GlyphuxdPath GLYPHUXD resolution = $resolved" -ForegroundColor Red
    $failures++
} else {
    Write-Host 'ok: glyphuxd GLYPHUXD resolution' -ForegroundColor Green
}
Remove-Item -Path $probe -ErrorAction SilentlyContinue

if ($failures -gt 0) {
    Write-Host "launcher-smoke: $failures assertion(s) failed" -ForegroundColor Red
    exit 1
}
Write-Host 'launcher-smoke: ALL PASS' -ForegroundColor Green
exit 0
