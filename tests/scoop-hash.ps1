<#
.SYNOPSIS
    Behavior-first test for SPEC INST-SCOOP — the Scoop manifest hash must
    not be an all-zeros placeholder.

.DESCRIPTION
    Reads windows/scoop/glyphux.json, parses the "hash" field, and asserts
    it is a 64-character hex string with at least one non-zero digit. The
    repo currently ships an all-zeros placeholder, so this test is EXPECTED
    to FAIL today — that red is the finding: an all-zeros hash makes the
    Scoop manifest UNUSABLE. Scoop does not skip verification — it ABORTS
    the install with a "Hash check failed!" error — so the manifest would be
    broken (uninstallable), not silently unverified. The hash must be filled
    from the release's SHA256SUMS before the manifest ships.

    Run: pwsh -NoProfile -File tests/scoop-hash.ps1
#>
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$manifest = Get-Content -Raw -Path (Join-Path $root 'windows\scoop\glyphux.json') | ConvertFrom-Json
$hash = [string]$manifest.hash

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

Write-Host '=== INST-SCOOP: manifest hash integrity ==='
$isHex64 = [regex]::IsMatch($hash, '^[0-9a-fA-F]{64}$')
$nonzero = @($hash.ToCharArray() | Where-Object { $_ -ne '0' }).Count

Write-Case -Given "windows/scoop/glyphux.json ships hash = '$hash'" `
           -When   "we validate it as a 64-char hex digest" `
           -Then   "the hash is a 64-character hex string" `
           -Pass   $isHex64 `
           -Detail "actual: '$hash' (length $($hash.Length))"

Write-Case -Given "windows/scoop/glyphux.json ships hash = '$hash'" `
           -When   "we count non-zero hex digits" `
           -Then   "the hash has at least one non-zero digit (not an all-zeros placeholder)" `
           -Pass   ($nonzero -gt 0) `
           -Detail "non-zero digits found: $nonzero -> $(if ($nonzero -eq 0) { 'ALL-ZEROS PLACEHOLDER: Scoop aborts with "Hash check failed!" — the manifest is unusable (production gap)' } else { 'acceptable digest' })"

if ($failures -gt 0) {
    Write-Host "`nscoop-hash: $failures assertion(s) FAILED (expected today: manifest ships 0000...0000)" -ForegroundColor Red
    exit 1
}
Write-Host "`nscoop-hash: ALL PASS" -ForegroundColor Green
exit 0