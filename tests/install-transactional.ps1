<#
.SYNOPSIS
    Behavior-first test for SPEC I3 (transactional install). Uses the shared
    hermetic harness to drive the real Invoke-GlyphuxInstall end-to-end:
      - a successful staged install is copied into versions/<version>, the
        daemon is stopped BEFORE the swap, and 'current' repoints to the new
        version (state.json + current.json);
      - a failed post-swap health check rolls 'current' back to the previous
        version and reports failure;
      - staged validation fails closed: a missing required binary aborts
        BEFORE the daemon is stopped or the live layout is touched.

    Run: pwsh -NoProfile -File tests/install-transactional.ps1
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
    # === Case A: successful staged install — copied into versions/, daemon  ===
    # === stopped before the swap, 'current' repointed.                     ===
    Write-Host ''
    Write-Host '=== I3 Case A: successful transactional install ==='
    $installRoot = Join-Path $script:HarnessWork 'A\Programs\Glyphux'
    $dataDir = Join-Path $script:HarnessWork 'A\Glyphux'
    $err = $null
    try {
        Invoke-GlyphuxHermeticInstall -InstallRoot $installRoot -DataDir $dataDir -Version '0.2.0' -HealthUp $true | Out-Null
    } catch { $err = $_ }

    Write-Case -Given "a verified 0.2.0 zip (glyphux.exe, glyphuxd.exe, VERSION) and a healthy post-swap check" `
               -When   "Invoke-GlyphuxInstall runs the real transactional flow" `
               -Then   "the install completes without error" `
               -Pass   ($null -eq $err) `
               -Detail $(if ($err) { "EXCEPTION: $($err.Exception.Message)" } else { '' })

    $vd = Join-Path $installRoot 'versions\0.2.0'
    $filesOk = @('glyphuxd.exe', 'glyphux.exe', 'VERSION', 'launcher\launcher.ps1') | ForEach-Object { Test-Path (Join-Path $vd $_) }
    Write-Case "a verified 0.2.0 zip" `
               -When   "we inspect versions\0.2.0 after the transactional install" `
               -Then   "versions\0.2.0\glyphuxd.exe, glyphux.exe, VERSION and launcher\launcher.ps1 all exist" `
               -Pass   ($filesOk -notcontains $false) `
               -Detail "version dir: $vd (launcher carried with payload: $(Test-Path (Join-Path $vd 'launcher\launcher.ps1')))"

    $state = Get-Content -Raw -Path (Join-Path $installRoot 'state.json') | ConvertFrom-Json
    $curJson = Get-Content -Raw -Path (Join-Path $installRoot 'current.json') | ConvertFrom-Json
    Write-Case "install wrote state.json and current.json" `
               -When   "we read both pointer files" `
               -Then   "state.json.installed_version and current.json.current both equal 0.2.0" `
               -Pass   (($state.installed_version -eq '0.2.0') -and ($curJson.current -eq '0.2.0')) `
               -Detail "state.installed_version=$($state.installed_version) current.json.current=$($curJson.current)"

    Write-Case "the transactional flow swaps binaries" `
               -When   "we count Stop-GlyphuxDaemon invocations" `
               -Then   "a running daemon is stopped exactly once during the install" `
               -Pass   ($script:HarnessStopCalls -eq 1) `
               -Detail "Stop-GlyphuxDaemon invocations: $script:HarnessStopCalls"

    Write-Case "the transactional flow health-checks the new daemon" `
               -When   "we count Start-Process invocations" `
               -Then   "the freshly-installed daemon is started exactly once for the check" `
               -Pass   ($script:HarnessStartCalls.Count -eq 1) `
               -Detail "starts: $($script:HarnessStartCalls.Count)"

    # === F1 hermeticity: the shortcut step must land in a TEMP dir and  ===
    # === point at the launcher — never touch a real Start Menu.          ===
    Write-Case "the transactional install's shortcut step" `
               -When   "the harness records New-GlyphuxShortcut calls" `
               -Then   "the shortcut stub is called exactly once, for version 0.2.0, with a TEMP (hermetic) ShortcutDir" `
               -Pass   (($script:HarnessShortcutCalls.Count -eq 1) -and ($script:HarnessShortcutCalls[0].Version -eq '0.2.0') -and ($script:HarnessShortcutCalls[0].ShortcutDir -like "$($script:HarnessWork)*")) `
               -Detail "calls=$($script:HarnessShortcutCalls.Count) shortcutDir=$($script:HarnessShortcutCalls[0].ShortcutDir) version=$($script:HarnessShortcutCalls[0].Version) work=$($script:HarnessWork)"
    Write-Case "the harness New-GlyphuxShortcut stub" `
               -When   "we inspect what the shortcut would point at" `
               -Then   "it targets the installed version's launcher script (launcher\launcher.ps1), never glyphuxd.exe directly" `
               -Pass   ($script:HarnessShortcutCalls[0].LauncherPath -like '*launcher.ps1') `
               -Detail "launcher target: $($script:HarnessShortcutCalls[0].LauncherPath)"

    # === Case B: failed post-swap health check -> rollback to previous ===
    Write-Host ''
    Write-Host '=== I3 Case B: rollback on failed post-swap health check ==='
    $rbRoot = Join-Path $script:HarnessWork 'B\Programs\Glyphux'
    $rbData = Join-Path $script:HarnessWork 'B\Glyphux'
    New-HarnessInstalledVersion -InstallRoot $rbRoot -Version '1.0.0' -DataDir $rbData
    $caught = $null
    try {
        Invoke-GlyphuxHermeticInstall -InstallRoot $rbRoot -DataDir $rbData -Version '0.2.0' -HealthUp $false -HealthTimeoutSec 1 | Out-Null
    } catch { $caught = $_ }

    Write-Case "a previous 1.0.0 install exists and the new 0.2.0 daemon fails its health check" `
               -When   "the transactional install runs" `
               -Then   "the install reports failure (throws)" `
               -Pass   ($null -ne $caught) `
               -Detail $(if ($caught) { "threw: $($caught.Exception.Message)" } else { 'NO error (BAD)' })

    $rbState = Get-Content -Raw -Path (Join-Path $rbRoot 'state.json') | ConvertFrom-Json
    $rbCur = Get-Content -Raw -Path (Join-Path $rbRoot 'current.json') | ConvertFrom-Json
    Write-Case "the 0.2.0 health check failed" `
               -When   "rollback restores 'current' to the previous version" `
               -Then   "state.json and current.json both point back to 1.0.0" `
               -Pass   (($rbState.installed_version -eq '1.0.0') -and ($rbCur.current -eq '1.0.0')) `
               -Detail "state.installed_version=$($rbState.installed_version) current.json.current=$($rbCur.current)"

    Write-Case "a failed 0.2.0 health check and a prior 1.0.0" `
               -When   "we inspect the failure message" `
               -Then   "the reported error mentions a rollback to the previous version" `
               -Pass   ($caught -and ($caught.Exception.Message -like '*rolled back*') -and ($caught.Exception.Message -like '*1.0.0*')) `
               -Detail "message: $(if ($caught) { $caught.Exception.Message } else { 'n/a' })"

    # === C2: on health failure the half-started daemon is stopped and the ===
    # === previous version's daemon is relaunched.                        ===
    Write-Case "a failed health check after the swap (with a previous version present)" `
               -When   "we count Stop-GlyphuxDaemon invocations" `
               -Then   "the daemon is stopped both before the swap AND after the failure (no half-started daemon leaks)" `
               -Pass   ($script:HarnessStopCalls -ge 2) `
               -Detail "Stop-GlyphuxDaemon invocations: $script:HarnessStopCalls"
    $lastStart = $script:HarnessStartCalls[-1]
    Write-Case "rollback after a failed health check" `
               -When   "we inspect the last daemon spawn" `
               -Then   "the previous version's glyphuxd.exe is relaunched (service restored)" `
               -Pass   ($null -ne $lastStart -and ($lastStart.Path -like '*versions*1.0.0*glyphuxd.exe')) `
               -Detail "last spawn path: $(if ($lastStart) { $lastStart.Path } else { 'none' })"

    # === Case C: fail-closed staged validation — aborts BEFORE the daemon  ===
    # === stop and BEFORE touching the live layout.                          ===
    Write-Host ''
    Write-Host '=== I3 Case C: fail-closed staged validation ==='
    $badSrc = Join-Path $script:HarnessWork 'bad-src'
    [System.IO.Directory]::CreateDirectory($badSrc) | Out-Null
    Set-Content -Path (Join-Path $badSrc 'glyphux.exe') -Value 'fake-cli' -NoNewline
    Set-Content -Path (Join-Path $badSrc 'VERSION') -Value '0.2.0' -NoNewline   # glyphuxd.exe MISSING
    $badZip = Join-Path $script:HarnessWork 'bad.zip'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($badSrc, $badZip)
    $badHash = (Get-FileHash -Algorithm SHA256 -Path $badZip).Hash.ToLowerInvariant()
    $script:HarnessZipOverride = $badZip
    $script:HarnessSumsOverride = "$badHash  $script:HarnessZipName"

    $fcRoot = Join-Path $script:HarnessWork 'C\Programs\Glyphux'
    New-HarnessInstalledVersion -InstallRoot $fcRoot -Version '1.0.0' -DataDir (Join-Path $script:HarnessWork 'C\Glyphux')
    $fcCaught = $null
    try {
        Invoke-GlyphuxHermeticInstall -InstallRoot $fcRoot -DataDir (Join-Path $script:HarnessWork 'C\Glyphux') -Version '0.2.0' -HealthUp $true | Out-Null
    } catch { $fcCaught = $_ }

    Write-Case "a zip whose glyphuxd.exe is missing (but matching SHA256SUMS)" `
               -When   "the transactional install runs" `
               -Then   "staged validation aborts the install with an error" `
               -Pass   ($null -ne $fcCaught) `
               -Detail $(if ($fcCaught) { "threw: $($fcCaught.Exception.Message)" } else { 'NO error (BAD)' })

    Write-Case "a bad staged payload" `
               -When   "staged validation aborts" `
               -Then   "the daemon is NOT stopped (the stop happens only after validation)" `
               -Pass   ($script:HarnessStopCalls -eq 0) `
               -Detail "Stop-GlyphuxDaemon invocations: $script:HarnessStopCalls"

    Write-Case "a bad staged payload" `
               -When   "staged validation aborts" `
               -Then   "no daemon is started for a health check either" `
               -Pass   ($script:HarnessStartCalls.Count -eq 0) `
               -Detail "Start-Process invocations: $($script:HarnessStartCalls.Count)"

    Write-Case "a bad staged zip" `
               -When   "staged validation aborts" `
               -Then   "the live version layout is left untouched (no versions\0.2.0 created)" `
               -Pass   (-not (Test-Path (Join-Path $fcRoot 'versions\0.2.0'))) `
               -Detail "versions dir: $(Join-Path $fcRoot 'versions')"

    $script:HarnessZipOverride = $null
    $script:HarnessSumsOverride = $null

    # === Case F: F2 — a failed FIRST install must not leave broken state ===
    # === (no fake rollback, no version marked current).                 ===
    Write-Host ''
    Write-Host '=== F2 Case F: fresh-install health failure leaves NO broken state ==='
    $freshRoot = Join-Path $script:HarnessWork 'F\Programs\Glyphux'
    $freshData = Join-Path $script:HarnessWork 'F\Glyphux'
    $fCaught = $null
    try {
        Invoke-GlyphuxHermeticInstall -InstallRoot $freshRoot -DataDir $freshData -Version '0.2.0' -HealthUp $false -HealthTimeoutSec 1 | Out-Null
    } catch { $fCaught = $_ }

    Write-Case "no previous install and the new 0.2.0 daemon fails its health check" `
               -When   "the transactional install runs" `
               -Then   "the install reports failure (throws)" `
               -Pass   ($null -ne $fCaught) `
               -Detail $(if ($fCaught) { "threw: $($fCaught.Exception.Message)" } else { 'NO error (BAD)' })
    Write-Case "a failed FIRST install" `
               -When   "we inspect the error message" `
               -Then   "the error is HONEST — it does NOT claim a rollback to a previous version, and explains there is none" `
               -Pass   ($fCaught -and ($fCaught.Exception.Message -notlike '*rolled back*') -and ($fCaught.Exception.Message -like '*no previous version*')) `
               -Detail "message: $(if ($fCaught) { $fCaught.Exception.Message } else { 'n/a' })"
    Write-Case "a failed FIRST install" `
               -When   "we check the version layout" `
               -Then   "the broken versions\0.2.0 payload is removed" `
               -Pass   (-not (Test-Path (Join-Path $freshRoot 'versions\0.2.0'))) `
               -Detail "versions\0.2.0 exists: $(Test-Path (Join-Path $freshRoot 'versions\0.2.0'))"
    Write-Case "a failed FIRST install" `
               -When   "we check the pointer files" `
               -Then   "state.json and current.json are reset (no version is marked current)" `
               -Pass   ((-not (Test-Path (Join-Path $freshRoot 'state.json'))) -and (-not (Test-Path (Join-Path $freshRoot 'current.json')))) `
               -Detail "state.json exists: $(Test-Path (Join-Path $freshRoot 'state.json')) current.json exists: $(Test-Path (Join-Path $freshRoot 'current.json'))"
    Write-Case "a failed FIRST install" `
               -When   "we resolve the current version" `
               -Then   "no version resolves as current" `
               -Pass   ($(Get-GlyphuxCurrentVersion -InstallRoot $freshRoot) -eq '') `
               -Detail "resolved current: '$(Get-GlyphuxCurrentVersion -InstallRoot $freshRoot)'"
    Write-Case "a failed FIRST install's health check" `
               -When   "we count Stop-GlyphuxDaemon invocations" `
               -Then   "the half-started daemon is stopped (C2: no daemon left running)" `
               -Pass   ($script:HarnessStopCalls -ge 2) `
               -Detail "Stop-GlyphuxDaemon invocations: $script:HarnessStopCalls"

    # === Case G: F3 — a same-version reinstall of a bad payload rolls   ===
    # === back to the prior GOOD payload, not the broken one.            ===
    Write-Host ''
    Write-Host '=== F3 Case G: same-version reinstall rolls back to the prior GOOD payload ==='
    $repRoot = Join-Path $script:HarnessWork 'G\Programs\Glyphux'
    $repData = Join-Path $script:HarnessWork 'G\Glyphux'
    # 1) install the GOOD 0.2.0
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot $repRoot -DataDir $repData -Version '0.2.0' -HealthUp $true | Out-Null } catch { $err = $_ }
    $goodContent = (Get-Content -Raw -Path (Join-Path $repRoot 'versions\0.2.0\glyphuxd.exe'))
    Write-Case 'a GOOD 0.2.0 install in place' `
               -When   "we record its glyphuxd.exe payload" `
               -Then   "the install succeeded and the good payload is 'fake-daemon'" `
               -Pass   (($null -eq $err) -and ($goodContent -eq 'fake-daemon')) `
               -Detail "err=$(if ($err) { $err.Exception.Message } else { 'none' }) good payload='$goodContent'"
    # 2) reinstall 0.2.0 with a BROKEN payload (passes staged validation) + failing health
    $badSrc = Join-Path $script:HarnessWork 'G-bad-src'
    [System.IO.Directory]::CreateDirectory($badSrc) | Out-Null
    Set-Content -Path (Join-Path $badSrc 'glyphux.exe') -Value 'fake-cli' -NoNewline
    Set-Content -Path (Join-Path $badSrc 'glyphuxd.exe') -Value 'broken-daemon' -NoNewline
    Set-Content -Path (Join-Path $badSrc 'VERSION') -Value '0.2.0' -NoNewline
    $badZip = Join-Path $script:HarnessWork 'G-bad.zip'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($badSrc, $badZip)
    $badHash = (Get-FileHash -Algorithm SHA256 -Path $badZip).Hash.ToLowerInvariant()
    $script:HarnessZipOverride = $badZip
    $script:HarnessSumsOverride = "$badHash  $script:HarnessZipName"
    $gCaught = $null
    try {
        Invoke-GlyphuxHermeticInstall -InstallRoot $repRoot -DataDir $repData -Version '0.2.0' -HealthUp $false -HealthTimeoutSec 1 | Out-Null
    } catch { $gCaught = $_ }
    $script:HarnessZipOverride = $null
    $script:HarnessSumsOverride = $null

    Write-Case "versions\0.2.0 holds a GOOD payload and a same-version reinstall ships a broken one that fails its health check" `
               -When   "the transactional install rolls back" `
               -Then   "versions\0.2.0\glyphuxd.exe is restored to the prior GOOD payload (not the broken one)" `
               -Pass   (($null -ne $gCaught) -and ((Get-Content -Raw -Path (Join-Path $repRoot 'versions\0.2.0\glyphuxd.exe')) -eq $goodContent)) `
               -Detail "restored glyphuxd.exe='$(Get-Content -Raw -Path (Join-Path $repRoot 'versions\0.2.0\glyphuxd.exe'))' (good was '$goodContent')"
    Write-Case "the same-version rollback" `
               -When   "we check the version layout" `
               -Then   "no versions\*.bak-* backup directory remains after the restore" `
               -Pass   (@(Get-ChildItem -Path (Join-Path $repRoot 'versions') -Filter '*.bak-*' -ErrorAction SilentlyContinue).Count -eq 0) `
               -Detail "backups left: $(@(Get-ChildItem -Path (Join-Path $repRoot 'versions') -Filter '*.bak-*' -ErrorAction SilentlyContinue).Count)"
    # 3) success path: same-version reinstall over the good payload cleans the backup
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot $repRoot -DataDir $repData -Version '0.2.0' -HealthUp $true | Out-Null } catch { $err = $_ }
    Write-Case "a successful same-version (repair) reinstall" `
               -When   "we check versions\ after the install" `
               -Then   "no versions\*.bak-* backup directory remains (backup cleaned on success)" `
               -Pass   (($null -eq $err) -and (@(Get-ChildItem -Path (Join-Path $repRoot 'versions') -Filter '*.bak-*' -ErrorAction SilentlyContinue).Count -eq 0)) `
               -Detail "err=$(if ($err) { $err.Exception.Message } else { 'none' }) backups=$(@(Get-ChildItem -Path (Join-Path $repRoot 'versions') -Filter '*.bak-*' -ErrorAction SilentlyContinue).Count)"

    # === Case H: F3 fail-safe — an exception mid-install (AFTER the      ===
    # === backup was taken) restores the OLD payload, no .bak-* litter.   ===
    Write-Host ''
    Write-Host '=== F3 Case H: mid-flight exception restores the backup, no .bak litter ==='
    $hRoot = Join-Path $script:HarnessWork 'H\Programs\Glyphux'
    $hData = Join-Path $script:HarnessWork 'H\Glyphux'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot $hRoot -DataDir $hData -Version '0.2.0' -HealthUp $true | Out-Null } catch { $err = $_ }
    $hGood = (Get-Content -Raw -Path (Join-Path $hRoot 'versions\0.2.0\glyphuxd.exe'))
    Write-Case 'a GOOD 0.2.0 install in place' `
               -When   "we record its glyphuxd.exe payload before the failing reinstall" `
               -Then   "the baseline install succeeded and the good payload is recorded" `
               -Pass   (($null -eq $err) -and ($hGood -eq 'fake-daemon')) `
               -Detail "err=$(if ($err) { $err.Exception.Message } else { 'none' }) good payload='$hGood'"
    # Force a mid-flight failure AFTER the backup is taken (step 8 state write).
    $realWriteState = ${function:Write-GlyphuxState}
    function Write-GlyphuxState {
        [CmdletBinding()] param([string]$InstallRoot, [string]$Version, [string]$DataDir, [string]$Channel = 'stable', [switch]$DryRun)
        throw 'simulated state-write failure (mid-install, after the backup)'
    }
    $hCaught = $null
    try {
        Invoke-GlyphuxHermeticInstall -InstallRoot $hRoot -DataDir $hData -Version '0.2.0' -HealthUp $true | Out-Null
    } catch { $hCaught = $_ }
    ${function:Write-GlyphuxState} = $realWriteState   # restore the real function

    Write-Case "a same-version reinstall whose state write fails mid-flight (after the backup was taken)" `
               -When   "the transactional install aborts" `
               -Then   "the install reports failure" `
               -Pass   ($null -ne $hCaught) `
               -Detail $(if ($hCaught) { "threw: $($hCaught.Exception.Message)" } else { 'NO error (BAD)' })
    Write-Case "the mid-flight failure" `
               -When   "we inspect versions\0.2.0" `
               -Then   "the OLD good payload is intact (backup restored, partial new dir removed)" `
               -Pass   ((Get-Content -Raw -Path (Join-Path $hRoot 'versions\0.2.0\glyphuxd.exe')) -eq $hGood) `
               -Detail "glyphuxd.exe='$(Get-Content -Raw -Path (Join-Path $hRoot 'versions\0.2.0\glyphuxd.exe'))' (good was '$hGood')"
    Write-Case "the mid-flight failure" `
               -When   "we check for stray backups" `
               -Then   "no versions\*.bak-* directory remains (no litter)" `
               -Pass   (@(Get-ChildItem -Path (Join-Path $hRoot 'versions') -Filter '*.bak-*' -ErrorAction SilentlyContinue).Count -eq 0) `
               -Detail "backups left: $(@(Get-ChildItem -Path (Join-Path $hRoot 'versions') -Filter '*.bak-*' -ErrorAction SilentlyContinue).Count)"

    # === Case D: static source-order — the daemon-stop call precedes the  ===
    # === binary swap in install.ps1.                                      ===
    Write-Host ''
    Write-Host '=== I3 Case D: source order — stop daemon BEFORE swapping binaries ==='
    $srcPath = Join-Path $repo 'windows\install.ps1'
    $stopLine = (Select-String -Path $srcPath -SimpleMatch 'Stop-GlyphuxDaemon -Port' | Select-Object -First 1).LineNumber
    $swapLine = (Select-String -Path $srcPath -SimpleMatch 'Get-ChildItem -Path $staging -Force | Copy-Item -Destination $versionDir -Recurse -Force' | Select-Object -First 1).LineNumber
    Write-Case "the transactional implementation in windows/install.ps1" `
               -When   "we compare the source line of 'Stop-GlyphuxDaemon -Port' vs the swap Copy-Item" `
               -Then   "the daemon stop (line $stopLine) precedes the binary swap (line $swapLine)" `
               -Pass   ($stopLine -lt $swapLine) `
               -Detail "stop=$stopLine, swap=$swapLine"

    # === Case E: I1 — the Start Menu shortcut targets the launcher (not the ===
    # === daemon binary directly).                                      ===
    Write-Host ''
    Write-Host '=== I1 Case E: shortcut points at the launcher (via -File launcher.ps1), never glyphuxd.exe directly ==='
    $lnkSrc = Get-Content -Raw -Path $srcPath
    $shortcutFn = [regex]::Match($lnkSrc, '(?s)function New-GlyphuxShortcut \{.*?\n\}\n\n# Invoke-GlyphuxInstall').Value
    $targetsShell = $shortcutFn -like '*TargetPath = $hostExe*'
    $launchesLauncher = $shortcutFn -like '*$hostExe $launchArgs*'
    $argsAreLauncherFile = ($shortcutFn -like '*-File*') -and ($shortcutFn -like '*launcher.ps1*')
    $targetsDaemon = $shortcutFn -like '*glyphuxd.exe*'
    Write-Case "the shortcut creation in windows/install.ps1" `
               -When   "we inspect the New-GlyphuxShortcut function body" `
               -Then   'the shortcut runs powershell -File launcher.ps1 (TargetPath = the shell, local var is $launchArgs not $args), never glyphuxd.exe directly' `
               -Pass   ($targetsShell -and $launchesLauncher -and $argsAreLauncherFile -and (-not $targetsDaemon)) `
               -Detail "targetsShell=$targetsShell launchesLauncher=$launchesLauncher argsAreLauncherFile=$argsAreLauncherFile targetsDaemonDirectly=$targetsDaemon"
}
finally {
    Remove-GlyphuxHarness
}

if ($failures -gt 0) {
    Write-Host "`ninstall-transactional: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`ninstall-transactional: ALL PASS" -ForegroundColor Green
exit 0