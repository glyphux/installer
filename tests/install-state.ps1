<#
.SYNOPSIS
    Behavior-first test for SPEC I5 (version/state tracking). The install
    writes a state file recording {installed_version, install_root,
    data_root, channel}, writes the current.json pointer, and the launcher /
    -Current command can read the active version back. Also covers
    upgrade/downgrade awareness (repointing 'current' between versions).

    Run: pwsh -NoProfile -File tests/install-state.ps1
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
    # === Case 1: Write-GlyphuxState records every contract field ===
    Write-Host ''
    Write-Host '=== I5 Case 1: state file records installed_version/install_root/data_root/channel ==='
    $stRoot = Join-Path $script:HarnessWork 'S1'
    $stData = Join-Path $script:HarnessWork 'S1-data'
    Write-GlyphuxState -InstallRoot $stRoot -Version '1.2.3' -DataDir $stData -Channel 'beta'
    $s = Get-Content -Raw -Path (Join-Path $stRoot 'state.json') | ConvertFrom-Json
    $fields = ($s.installed_version -eq '1.2.3') -and ($s.install_root -eq $stRoot) -and ($s.data_root -eq $stData) -and ($s.channel -eq 'beta')
    Write-Case "a fresh install root" `
               -When   "Write-GlyphuxState writes state.json" `
               -Then   "it records installed_version, install_root, data_root and channel" `
               -Pass   $fields `
               -Detail "installed_version=$($s.installed_version) install_root=$($s.install_root) data_root=$($s.data_root) channel=$($s.channel)"

    # === Case 2: the full flow writes a complete state file + current.json ===
    Write-Host ''
    Write-Host '=== I5 Case 2: full install flow writes state + current pointer ==='
    $insRoot = Join-Path $script:HarnessWork 'S2\Programs\Glyphux'
    $insData = Join-Path $script:HarnessWork 'S2\Glyphux'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot $insRoot -DataDir $insData -Version '0.2.0' -Channel 'stable' -HealthUp $true | Out-Null } catch { $err = $_ }
    $s = Get-Content -Raw -Path (Join-Path $insRoot 'state.json') | ConvertFrom-Json
    $c = Get-Content -Raw -Path (Join-Path $insRoot 'current.json') | ConvertFrom-Json
    Write-Case 'a verified 0.2.0 zip' `
               -When   "the full install flow completes" `
               -Then   "state.json and current.json are written with installed_version=0.2.0" `
               -Pass   (($null -eq $err) -and ($s.installed_version -eq '0.2.0') -and ($c.current -eq '0.2.0')) `
               -Detail "installed_version=$($s.installed_version) current.json.current=$($c.current)"

    Write-Case 'the state file written by the install' `
               -When   "Get-GlyphuxCurrentVersion reads it back" `
               -Then   "the active version resolves to 0.2.0" `
               -Pass   ($(Get-GlyphuxCurrentVersion -InstallRoot $insRoot) -eq '0.2.0')

    # === Case 3: Invoke-GlyphuxMain -Current prints the installed version ===
    Write-Host ''
    Write-Host '=== I5 Case 3: -Current prints the installed version ==='
    $mainRoot = Join-Path $script:HarnessAppData 'Programs\Glyphux'
    New-HarnessInstalledVersion -InstallRoot $mainRoot -Version '0.2.0' -DataDir (Join-Path $script:HarnessAppData 'Glyphux')
    $out = Invoke-GlyphuxMain -Current | Out-String
    Write-Case 'a state.json naming version 0.2.0 at the default app root' `
               -When   "Invoke-GlyphuxMain -Current runs" `
               -Then   "it prints the installed version 0.2.0" `
               -Pass   ($out.Trim() -eq '0.2.0') `
               -Detail "output: '$($out.Trim())'"

    $emptyMainRoot = Join-Path $script:HarnessAppData 'Nothing'
    Remove-Item -Path (Join-Path $script:HarnessAppData 'Programs\Glyphux') -Recurse -Force -ErrorAction SilentlyContinue
    $out = Invoke-GlyphuxMain -Current | Out-String
    Write-Case 'no state.json present' `
               -When   "Invoke-GlyphuxMain -Current runs" `
               -Then   "it prints 'not installed'" `
               -Pass   ($out.Trim() -eq 'not installed') `
               -Detail "the output: '$($out.Trim())'"

    # === Case 4: upgrade/downgrade awareness via 'current' ===
    Write-Host ''
    Write-Host '=== I5 Case 4: upgrade/downgrade awareness ==='
    $uRoot = Join-Path $script:HarnessWork 'S4'
    New-HarnessInstalledVersion -InstallRoot $uRoot -Version '0.2.0' -DataDir $script:HarnessWork
    New-HarnessInstalledVersion -InstallRoot $uRoot -Version '0.1.0' -DataDir $script:HarnessWork
    # both version payloads present; point 'current' at the older one (downgrade)
    Set-GlyphuxCurrentVersion -InstallRoot $uRoot -Version '0.1.0' | Out-Null
    Write-Case -Given 'versions\0.2.0 and versions\0.1.0 both present, current=0.2.0' `
               -When   'Set-GlyphuxCurrentVersion repoints to 0.1.0' `
               -Then   'the active version becomes 0.1.0 (downgrade aware)' `
               -Pass   ($(Get-GlyphuxCurrentVersion -InstallRoot $uRoot) -eq '0.1.0') `
               -Detail "resolved=$(Get-GlyphuxCurrentVersion -InstallRoot $uRoot)"
}
finally {
    Remove-GlyphuxHarness
}

if ($failures -gt 0) {
    Write-Host "`ninstall-state: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`ninstall-state: ALL PASS" -ForegroundColor Green
exit 0