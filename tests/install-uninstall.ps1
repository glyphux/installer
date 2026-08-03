<#
.SYNOPSIS
    Behavior-first test for SPEC I5 (uninstall). Uninstall-Glyphux must
    remove the app (and the Start Menu shortcut) while PRESERVING the data
    dir by default; -RemoveData must delete the data too; -DryRun must
    change nothing. Also exercises the Invoke-GlyphuxMain -Uninstall wiring.
    All filesystem operations happen inside System.IO temp dirs.

    Run: pwsh -NoProfile -File tests/install-uninstall.ps1
#>
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'windows\install.ps1')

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

$work = Join-Path ([System.IO.Path]::GetTempPath()) "glyphux-uninstall-test-$PID"
$appdata = Join-Path $work 'appdata'
[System.IO.Directory]::CreateDirectory($appdata) | Out-Null
$env:LOCALAPPDATA = $appdata

# No-op the daemon stop (never touch real processes in tests).
$script:StopCalls = 0
function Stop-GlyphuxDaemon {
    [CmdletBinding()] param([int]$Port = 8080, [switch]$DryRun)
    $script:StopCalls++
}

function New-FakeInstall {
    param([string]$InstallRoot, [string]$DataDir)
    [System.IO.Directory]::CreateDirectory((Join-Path $InstallRoot 'versions\1.0.0')) | Out-Null
    Set-Content -Path (Join-Path $InstallRoot 'versions\1.0.0\glyphuxd.exe') -Value 'old' -NoNewline
    Set-Content -Path (Join-Path $InstallRoot 'state.json') -Value (@{ installed_version = '1.0.0'; current = '1.0.0'; data_root = $DataDir; channel = 'stable' } | ConvertTo-Json) -Encoding utf8
    Set-Content -Path (Join-Path $InstallRoot 'current.json') -Value (@{ current = '1.0.0' } | ConvertTo-Json) -Encoding utf8
    [System.IO.Directory]::CreateDirectory($DataDir) | Out-Null
    Set-Content -Path (Join-Path $DataDir 'data.db') -Value 'user-data' -NoNewline
}

try {
    # === Case 1: default uninstall preserves the data dir ===
    Write-Host ''
    Write-Host '=== I5 Case 1: uninstall preserves data by default ==='
    $r = Join-Path $work 'U1\Programs\Glyphux'
    $d = Join-Path $work 'U1\Glyphux'
    New-FakeInstall -InstallRoot $r -DataDir $d
    Uninstall-Glyphux -InstallRoot $r -DataDir $d -ShortcutDir (Join-Path $work 'U1\Shortcuts')
    Write-Case 'a fake installed app (versions/state/current.json) and a data dir with data.db' `
               -When   "Uninstall-Glyphux runs without -RemoveData" `
               -Then   "the app root is removed" `
               -Pass   (-not (Test-Path $r)) `
               -Detail "app root exists: $(Test-Path $r)"
    Write-Case 'the same fake install' `
               -When   "Uninstall-Glyphux runs without -RemoveData" `
               -Then   "the data dir and its data.db are preserved" `
               -Pass   ((Test-Path $d) -and (Test-Path (Join-Path $d 'data.db'))) `
               -Detail "data dir exists: $(Test-Path $d) data.db exists: $(Test-Path (Join-Path $d 'data.db'))"

    # === Case 2: -RemoveData deletes the data too ===
    Write-Host ''
    Write-Host '=== I5 Case 2: -RemoveData deletes the data ==='
    $r = Join-Path $work 'U2\Programs\Glyphux'
    $d = Join-Path $work 'U2\Glyphux'
    New-FakeInstall -InstallRoot $r -DataDir $d
    Uninstall-Glyphux -InstallRoot $r -DataDir $d -ShortcutDir (Join-Path $work 'U2\Shortcuts') -RemoveData
    Write-Case 'a fake installed app with data' `
               -When   "Uninstall-Glyphux runs with -RemoveData" `
               -Then   "both the app root and the data dir are removed" `
               -Pass   ((-not (Test-Path $r)) -and (-not (Test-Path $d))) `
               -Detail "app root exists: $(Test-Path $r) data dir exists: $(Test-Path $d)"

    # === Case 3: -DryRun changes nothing ===
    Write-Host ''
    Write-Host '=== I5 Case 3: uninstall -DryRun is no-mutation ==='
    $r = Join-Path $work 'U3\Programs\Glyphux'
    $d = Join-Path $work 'U3\Glyphux'
    New-FakeInstall -InstallRoot $r -DataDir $d
    $plan = Uninstall-Glyphux -InstallRoot $r -DataDir $d -ShortcutDir (Join-Path $work 'U3\Shortcuts') -DryRun | Out-String
    Write-Case 'a fake installed app with data' `
               -When   "Uninstall-Glyphux -DryRun runs" `
               -Then   "nothing is removed" `
               -Pass   ((Test-Path $r) -and (Test-Path (Join-Path $d 'data.db'))) `
               -Detail "app root exists: $(Test-Path $r) data.db exists: $(Test-Path (Join-Path $d 'data.db'))"
    Write-Case 'the -DryRun plan' `
               -When   "we read the plan output" `
               -Then   "it states the data dir is preserved (default)" `
               -Pass   ($plan -like '*Preserve data*') `
               -Detail "plan mentions preserve: $($plan -like '*Preserve data*')"

    # === Case 4: the Start Menu shortcut is removed ===
    Write-Host ''
    Write-Host '=== I5 Case 4: shortcut removal ==='
    $r = Join-Path $work 'U4\Programs\Glyphux'
    $d = Join-Path $work 'U4\Glyphux'
    $s = Join-Path $work 'U4\Shortcuts'
    New-FakeInstall -InstallRoot $r -DataDir $d
    [System.IO.Directory]::CreateDirectory($s) | Out-Null
    Set-Content -Path (Join-Path $s 'Glyphux.lnk') -Value 'shortcut' -NoNewline
    Uninstall-Glyphux -InstallRoot $r -DataDir $d -ShortcutDir $s
    Write-Case 'a fake install and an existing Glyphux.lnk shortcut' `
               -When   "Uninstall-Glyphux runs" `
               -Then   "the shortcut is removed" `
               -Pass   (-not (Test-Path (Join-Path $s 'Glyphux.lnk'))) `
               -Detail "shortcut exists: $(Test-Path (Join-Path $s 'Glyphux.lnk'))"

    # === Case 5: Invoke-GlyphuxMain -Uninstall wiring (default app root) ===
    Write-Host ''
    Write-Host '=== I5 Case 5: -Uninstall command wiring ==='
    $mainR = Join-Path $appdata 'Programs\Glyphux'
    $mainD = Join-Path $appdata 'Glyphux'
    New-FakeInstall -InstallRoot $mainR -DataDir $mainD
    Invoke-GlyphuxMain -Uninstall | Out-Null
    Write-Case "a fake install at the default %LOCALAPPDATA% paths" `
               -When   "Invoke-GlyphuxMain -Uninstall runs" `
               -Then   "the app root is removed and the data dir preserved" `
               -Pass   ((-not (Test-Path $mainR)) -and (Test-Path $mainD)) `
               -Detail "app root exists: $(Test-Path $mainR) data exists: $(Test-Path $mainD)"

    # === Case 6: Invoke-GlyphuxMain -Uninstall -RemoveData ===
    Write-Host ''
    Write-Host '=== I5 Case 6: -Uninstall -RemoveData wiring ==='
    New-FakeInstall -InstallRoot $mainR -DataDir $mainD
    Invoke-GlyphuxMain -Uninstall -RemoveData | Out-Null
    Write-Case "a fake install at the default %LOCALAPPDATA% paths" `
               -When   "Invoke-GlyphuxMain -Uninstall -RemoveData runs" `
               -Then   "the app root and the data dir are both removed" `
               -Pass   ((-not (Test-Path $mainR)) -and (-not (Test-Path $mainD))) `
               -Detail "app root exists: $(Test-Path $mainR) data exists: $(Test-Path $mainD)"
}
finally {
    Remove-Item Env:\LOCALAPPDATA -ErrorAction SilentlyContinue
    Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failures -gt 0) {
    Write-Host "`ninstall-uninstall: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`ninstall-uninstall: ALL PASS" -ForegroundColor Green
exit 0