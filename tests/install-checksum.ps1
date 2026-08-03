<#
.SYNOPSIS
    Behavior-first test for SPEC INST-01 — checksum is mandatory, fails
    closed, and runs BEFORE extraction.

.DESCRIPTION
    Verifies Test-GlyphuxChecksum (dot-sourced from windows/install.ps1)
    against a real temp zip plus a correct / wrong / omitting SHA256SUMS
    listing. Network is stubbed (Invoke-WebRequest returns a local fake
    field) so nothing is ever downloaded. Also asserts, by raw source-text
    line numbers, that the Get-FileHash verify statement textually precedes
    the Expand-GlyphuxArchive statement in windows/install.ps1.

    Run: pwsh -NoProfile -File tests/install-checksum.ps1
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

# --- Fixture: a real temp zip + local SHA256SUMS content ---
$work = Join-Path ([System.IO.Path]::GetTempPath()) "glyphux-checksum-test-$PID"
New-Item -ItemType Directory -Force -Path $work | Out-Null
$src = Join-Path $work 'src'
New-Item -ItemType Directory -Force -Path $src | Out-Null
Set-Content -Path (Join-Path $src 'glyphux.exe') -Value 'not-a-real-binary' -NoNewline
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = Join-Path $work 'glyphux-0.2.0-windows-amd64.zip'
[System.IO.Compression.ZipFile]::CreateFromDirectory($src, $zip)
$zipName = Split-Path -Leaf $zip
$realHash = (Get-FileHash -Algorithm SHA256 -Path $zip).Hash.ToLowerInvariant()
$wrongHash = 'f' * 64

# Prepare distinct SHA256SUMS fixture files.
$goodSums = Join-Path $work 'SHA256SUMS.good'
Set-Content -Path $goodSums -Value "$realHash  $zipName" -Encoding ascii
$wrongSums = Join-Path $work 'SHA256SUMS.wrong'
Set-Content -Path $wrongSums -Value "$wrongHash  $zipName" -Encoding ascii
$omitSums = Join-Path $work 'SHA256SUMS.omit'
Set-Content -Path $omitSums -Value "actual-listing-without-the-zip  sha256sums-file.txt" -Encoding ascii

# Stub Invoke-WebRequest: returns a local listing chosen per case; throws if
# asked to actually download a file (OutFile).
function Invoke-WebRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [switch]$UseBasicParsing,
        [string]$OutFile,
        [int]$TimeoutSec
    )
    if ($OutFile) { throw 'INST-01: Invoke-WebRequest download must not run in this test' }
    $target = $script:FakeSums
    if (-not $target) { throw "INST-01: no fake SHA256SUMS mapped for '$Uri'" }
    return [pscustomobject]@{ Content = (Get-Content -Raw -Path $target) }
}
$script:FakeSums = $null

try {
    # --- Case 1: WRONG sum must throw (fails closed, pre-extraction) ---
    Write-Host ''
    Write-Host '=== INST-01 Case 1: wrong checksum fails closed ==='
    $script:FakeSums = $wrongSums
    $caught = $null
    try {
        Test-GlyphuxChecksum -ZipPath $zip -SumsUrl 'https://example.invalid/SHA256SUMS' -ZipName $zipName | Out-Null
    } catch { $caught = $_ }
    $pass = $null -ne $caught
    Write-Case -Given "SHA256SUMS lists the zip with a WRONG sha256" `
               -When   "Test-GlyphuxChecksum runs against the real temp zip" `
               -Then   "it throws (non-zero / error) BEFORE any extraction" `
               -Pass   $pass `
               -Detail $(if ($caught) { "threw: $($caught.Exception.Message)" } else { 'NO exception raised (BAD)' })

    # --- Case 2: omitted filename must NOT be silently skipped ---
    Write-Host ''
    Write-Host '=== INST-01 Case 2: SHA256SUMS omitting the zip must throw ==='
    $script:FakeSums = $omitSums
    $caught = $null
    try {
        Test-GlyphuxChecksum -ZipPath $zip -SumsUrl 'http://example.invalid/SHA256SUMS' -ZipName $zipName | Out-Null
    } catch { $caught = $_ }
    $pass = $null -ne $caught
    Write-Case -Given "SHA256SUMS does not list the zip filename at all" `
               -When   "Test-GlyphuxChecksum runs" `
               -Then   "it must throw (no silent skip)" `
               -Pass   $pass `
               -Detail $(if ($caught) { "threw: $($caught.Exception.Message)" } else { 'NO exception raised (BAD)' })

    # --- Case 3: real zip + correct sum returns $true ---
    Write-Host ''
    Write-Host '=== INST-01 Case 3: correct checksum passes ==='
    $script:FakeSums = $goodSums
    $res = $null
    $caught = $null
    try {
        $res = Test-GlyphuxChecksum -ZipPath $zip -SumsUrl 'http://example.invalid/SHA256SUMS' -ZipName $zipName
    } catch { $caught = $_ }
    $pass = ($res -eq $true) -and ($null -eq $caught)
    Write-Case -Given "a real temp zip + a correct sha256 in SHA256SUMS" `
               -When   "Test-GlyphuxChecksum runs" `
               -Then   "it returns \$true" `
               -Pass   $pass `
               -Detail $(if ($caught) { "threw: $($caught.Exception.Message)" } else { "returned: $res" })
}
finally {
    Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
}

# --- Ordering assertion: Get-FileHash verify precedes Expand-GlyphuxArchive in source ---
Write-Host ''
Write-Host '=== INST-01 Case 4: verify statement precedes extraction in source ==='
$srcFile = Join-Path $root 'windows\install.ps1'
$hashLine = (Select-String -Path $srcFile -Pattern 'Get-FileHash').LineNumber | Select-Object -First 1
$extractLine = (Select-String -Path $srcFile -Pattern 'Expand-GlyphuxArchive').LineNumber | Select-Object -First 1
$ordered = $hashLine -lt $extractLine
Write-Case -Given "windows/install.ps1 source text" `
           -When   "we grep the line numbers of Get-FileHash and Expand-GlyphuxArchive" `
           -Then   "Get-FileHash (line $hashLine) precedes Expand-GlyphuxArchive (line $extractLine)" `
           -Pass   $ordered

if ($failures -gt 0) {
    Write-Host "`ninstall-checksum: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`ninstall-checksum: ALL PASS" -ForegroundColor Green
exit 0