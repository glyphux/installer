<#
.SYNOPSIS
    Behavior-first test for L1a — Open-GlyphuxWeb must ONLY hand http(s)
    URLs to the browser. A bare path like 'cmd.exe' or a file:/javascript:
    URI must be refused (never Start-Process'd) — otherwise a hostile URL
    could launch an arbitrary program. Hermetic: Start-Process is stubbed
    and recorded; no real browser, no real process, no real log write.

    Run: pwsh -NoProfile -File tests/launcher-open-url.ps1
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

# Stub Start-Process: record what the real Open-GlyphuxWeb passes to it.
$script:StartProcessCalls = @()
function Start-Process {
    [CmdletBinding()]
    param([string]$FilePath, [string]$ArgumentList, [string]$WorkingDirectory, [string]$WindowStyle)
    $script:StartProcessCalls += [pscustomobject]@{ FilePath = $FilePath; ArgumentList = $ArgumentList }
    return $null
}
# Stub logging so refusing a URL never writes to a real log.
function Write-GlyphuxLog { }

try {
    # === Case 1: a valid https URL IS handed to the browser ===
    Write-Host ''
    Write-Host '=== L1a Case 1: http(s) URLs open in the browser ==='
    Open-GlyphuxWeb -Url 'http://localhost:8080/setup'
    Open-GlyphuxWeb -Url 'https://glyphux.app/setup?token=abc'
    Write-Case 'two http(s) URLs to open' `
               -When   "Open-GlyphuxWeb runs against the real implementation" `
               -Then   "it opens both (Start-Process is called), never rejecting a valid http(s) URL" `
               -Pass   ($script:StartProcessCalls.Count -eq 2) `
               -Detail "Start-Process calls: $($script:StartProcessCalls.Count) $(if ($script:StartProcessCalls -join ' | ') { "-> $($script:StartProcessCalls | ForEach-Object { $_.FilePath } | Select-Object -Unique) -join ','" } else { '' })"

    # === Case 2: non-http(s) URLs are refused — never Start-Process'd ===
    Write-Host ''
    Write-Host '=== L1a Case 2: non-http(s) URLs are refused ==='
    $before = $script:StartProcessCalls.Count
    Open-GlyphuxWeb -Url 'cmd.exe'
    Open-GlyphuxWeb -Url 'file:///etc/passwd'
    Open-GlyphuxWeb -Url 'javascript:alert(1)'
    Open-GlyphuxWeb -Url 'C:\Windows\System32\calc.exe'
    Write-Case 'non-http(s) URLs (a bare exe, a file: URI, javascript:, an absolute Windows path)' `
        -When   "Open-GlyphuxWeb runs them through the real implementation" `
        -Then   "none of them are handed to the browser (Start-Process is NOT called)" `
        -Pass   ($script:StartProcessCalls.Count -eq $before) `
        -Detail "Start-Process calls before=$before after=$($script:StartProcessCalls.Count)"
}
finally {
    Remove-Item Env:\LOCALAPPDATA -ErrorAction SilentlyContinue
}

if ($failures -gt 0) {
    Write-Host "`nlauncher-open-url: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`nlauncher-open-url: ALL PASS" -ForegroundColor Green
exit 0