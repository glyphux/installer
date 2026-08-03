<#
.SYNOPSIS
    Behavior-first tests for SPEC I6 (setup.exe wrapper), S12 + S13:
    deterministic static contract of windows/setup.iss. The .iss is a THIN
    wrapper — it packages the engine and invokes it, and must never contain
    a reimplemented download/verify/extract path, an admin/service token, a
    hardcoded stale version, or a hardcoded signing cert.

    S12 (static contract):
      - AppId is a stable GUID literal (never generated per build).
      - AppName = Glyphux.
      - Version comes from an ISPP define ({#Version}) — never a hardcoded
        semver literal; the built value equals the repo VERSION file.
      - Per-user: DefaultDirName under {localappdata}; no {pf} / Program
        Files / PrivilegesRequired=admin.
      - [Files] packages the ENGINE payload (install.ps1, launcher.ps1),
        with the pinned key opt-in guarded.
      - [Run] INVOKES the engine (powershell.exe -File install.ps1
        -Quiet -Channel ...) and contains NO download/verify/extract code.
      - Signing is opt-in via #ifdef SignTool (no cert path hardcoded).

    S13 (version consistency): repo VERSION == bare semver the engine
    accepts (Test-GlyphuxVersion) == the version the .iss derives via
    {#Version}; the CI build passes /DVersion from the VERSION file.

    Run: pwsh -NoProfile -File tests/setup-iss.ps1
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

$issPath = Join-Path $repo 'windows\setup.iss'
if (-not (Test-Path $issPath)) {
    Write-Host "setup-iss: RED — windows/setup.iss does not exist yet (the wrapper is not implemented)" -ForegroundColor Red
    exit 1
}
$iss = Get-Content -Raw -Path $issPath
$versionPath = Join-Path $repo 'VERSION'
if (-not (Test-Path $versionPath)) {
    Write-Host "setup-iss: RED — repo VERSION file missing" -ForegroundColor Red
    exit 1
}
$setupVersion = (Get-Content -Raw -Path $versionPath).Trim()

Write-Host '=== S12 Case 1: stable AppId GUID + AppName ==='
$guidRe = 'AppId=\{\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}'
Write-Case -Given 'windows/setup.iss source' `
           -When   'we scan for AppId' `
           -Then   'AppId is a stable GUID literal (not generated per build)' `
           -Pass   ($iss -match $guidRe) `
           -Detail "AppId found: $([bool]($iss -match $guidRe))"
Write-Case -Given 'windows/setup.iss source' `
           -When   'we scan for AppName' `
           -Then   'AppName = Glyphux' `
           -Pass   ($iss -match 'AppName\s*=\s*Glyphux') `
           -Detail 'AppName=Glyphux present'

Write-Host ''
Write-Host '=== S12 Case 2: version is an ISPP define, never a hardcoded literal ==='
$versionDirs = ($iss -split "`n") | Where-Object { $_ -match '^\s*(AppVersion|VersionInfoVersion|OutputBaseFilename)\s*=' }
$defRef = $versionDirs -match '{#Version}'
$noLiteral = -not ($versionDirs -match '\d+\.\d+\.\d+')
Write-Case -Given 'the version directives (AppVersion / VersionInfoVersion / OutputBaseFilename)' `
           -When   'we check how the version is sourced' `
           -Then   'every version directive derives from the {#Version} preprocessor define' `
           -Pass   (($defRef.Count -ge 3) -and ($defRef -notcontains $false)) `
           -Detail "directives: $($versionDirs -join ' | ')"
Write-Case -Given 'windows/setup.iss source' `
           -When   'we scan for a hardcoded semver literal' `
           -Then   'no bare X.Y.Z literal appears anywhere (a stale hardcoded version cannot be built)' `
           -Pass   (-not ($iss -match '\d+\.\d+\.\d+')) `
           -Detail "hardcoded semver present: $([bool]($iss -match '\d+\.\d+\.\d+'))"
Write-Case -Given 'windows/setup.iss source' `
           -When   'the Version define is missing' `
           -Then   "the build fails closed (#ifndef Version -> #error), so an unknown/stale version cannot be packaged silently" `
           -Pass   ($iss -match '#ifndef\s+Version' -and $iss -match '#error') `
           -Detail 'Version guard present'

Write-Host ''
Write-Host '=== S12 Case 3: per-user, no admin (no {pf}, no Program Files, no PrivilegesRequired=admin) ==='
Write-Case -Given 'windows/setup.iss DefaultDirName' `
           -When   'we scan the install location' `
           -Then   'DefaultDirName is under {localappdata} (per-user, like the engine)' `
           -Pass   ($iss -match 'DefaultDirName\s*=\s*\{localappdata\}\\[Pp]rogram') `
           -Detail "DefaultDirName: $(([regex]::Match($iss, 'DefaultDirName\s*=.*$').Value))"
Write-Case -Given 'windows/setup.iss source' `
           -When   'we scan for admin/service markers' `
           -Then   'there is NO {pf}, NO Program Files, NO PrivilegesRequired=admin, NO New-Service/RunAs' `
           -Pass   (($iss -notmatch '\{pf\}') -and ($iss -notmatch 'Program Files') -and ($iss -notmatch 'PrivilegesRequired\s*=\s*admin') -and ($iss -notmatch 'New-Service') -and ($iss -notmatch 'RunAs')) `
           -Detail "pf={$($iss -match '\{pf\}')} ProgramFiles=$($iss -match 'Program Files') admin=$($iss -match 'PrivilegesRequired\s*=\s*admin')"
Write-Case -Given 'windows/setup.iss source' `
           -When   'we scan for the privilege setting' `
           -Then   'PrivilegesRequired=lowest (per-user elevation never requested)' `
           -Pass   ($iss -match 'PrivilegesRequired\s*=\s*lowest') `
           -Detail "PrivilegesRequired directive: $(([regex]::Match($iss, 'PrivilegesRequired\s*=.*').Value))"

Write-Host ''
Write-Host '=== S12 Case 4: the [Files] section packages the ENGINE payload, not a reimplementation ==='
Write-Case -Given 'windows/setup.iss [Files] section' `
           -When   'we scan the packaged sources' `
           -Then   'windows/install.ps1 and launcher/launcher.ps1 are packaged (the engine is shipped, not rewritten)' `
           -Pass   ($iss -match 'Source:\s*"install\.ps1"' -and $iss -match 'Source:\s*"\.\.\\launcher\\launcher\.ps1"') `
           -Detail "install.ps1 source: $([bool]($iss -match 'Source:\s*"install\.ps1"')) ; launcher.ps1 source: $([bool]($iss -match 'Source:\s*"\.\.\\launcher\\launcher\.ps1"'))"
Write-Case -Given 'windows/setup.iss source' `
           -When   'we scan for the pinned release key packaging' `
           -Then   'the pinned public key is packaged only when explicitly enabled (guarded, never a hardcoded missing file)' `
           -Pass   ($iss -match '#ifdef IncludeReleaseKey' -and $iss -match 'release-pubkey\.asc') `
           -Detail 'IncludeReleaseKey guard + release-pubkey.asc reference present'
Write-Case -Given 'windows/setup.iss IncludeReleaseKey guard' `
           -When   'we scan the pairing documentation (SX-3)' `
           -Then   'key-bundled setups are documented to pair ONLY with genuinely signed core releases (release pipeline sets signing secrets; engine fails closed otherwise)' `
           -Pass   (($iss -match 'signed\s+core\s+release') -and ($iss -match 'signing\s+secrets')) `
           -Detail "signed-core pairing: $($iss -match 'signed') signing secrets: $($iss -match 'signing')"

Write-Host ''
Write-Host '=== S12 Case 5 (SX-1): [Code] Exec + ResultCode + MsgBox surface engine failures; NO [Run] engine invocation ==='
# PowerShell cannot interpolate regexes containing '\((' inside $(...) —
# precompute the booleans (also avoids re-running -match on every use).
$cCode = $iss -match '(?m)^\[Code\]'
$cExec = $iss -match 'Exec\('
$cPowershell = $iss -match 'powershell\.exe'
$cEngineFile = $iss -match 'install\.ps1'
$cQuiet = $iss -match '-Quiet'
$cChannel = $iss -match '-Channel'
$cResultCode = $iss -match 'ResultCode'
$cResultCheck = $iss -match 'ResultCode\s*<>\s*0'
$cMsgBox = $iss -match 'SuppressibleMsgBox|MsgBox\('
$cRaise = $iss -match 'RaiseException'
# Inno Pascal API: RaiseException(const Msg: String; const Kind: TExceptionKind)
# — MSG first, KIND second. A msg string fragment must precede ', erInternalError)'.
$cRaiseOrderGood = $iss -match "(?s)RaiseException\s*\(\s*'[^']*'.*?, erInternalError\s*\)"
# And no Kind-first call may remain anywhere (the pre-fix buggy shape).
$cRaiseNoKindFirst = -not ($iss -match 'RaiseException\s*\(\s*erInternalError')
$cLogPath = $iss -match 'LOCALAPPDATA.*Glyphux.*logs'
$cNoRun = -not ($iss -match '(?m)^\[Run\]')
$cFileQuote = $iss -match '-File "'
$cExpandApp = $iss -match '\{app\}.*install\.ps1'
Write-Case -Given 'windows/setup.iss source' `
           -When   'we scan for a [Code] section' `
           -Then   'a [Code] section exists (the engine runs there, not in [Run])' `
           -Pass   $cCode `
           -Detail "[Code] section present: $cCode"
Write-Case -Given 'windows/setup.iss [Code] section' `
           -When   'we scan for the engine invocation' `
           -Then   '[Code] Exec()s powershell.exe -File install.ps1 -Quiet -Channel stable (the SAME engine, no reimplementation)' `
           -Pass   ($cExec -and $cPowershell -and $cEngineFile -and $cQuiet -and $cChannel) `
           -Detail "Exec: $cExec powershell.exe: $cPowershell install.ps1: $cEngineFile -Quiet: $cQuiet -Channel: $cChannel"
Write-Case -Given 'windows/setup.iss [Code] section' `
           -When   'we scan for exit-code handling' `
           -Then   'the engine exit code is checked (ResultCode <> 0) and a failure MsgBox is shown (SuppressibleMsgBox), then the wizard aborts (RaiseException)' `
           -Pass   ($cResultCode -and $cResultCheck -and $cMsgBox -and $cRaise) `
           -Detail "ResultCode: $cResultCode <>0 check: $cResultCheck MsgBox: $cMsgBox RaiseException: $cRaise"
Write-Case -Given 'windows/setup.iss [Code] RaiseException calls' `
           -When   'we check the argument order against the Inno Pascal API' `
           -Then   'RaiseException uses Msg FIRST, Kind SECOND (RaiseException(''...msg...'', erInternalError)) — no Kind-first call remains' `
           -Pass   ($cRaiseOrderGood -and $cRaiseNoKindFirst) `
           -Detail "msg-before-Kind call present: $cRaiseOrderGood Kind-first call present: $(-not $cRaiseNoKindFirst)"
Write-Case -Given 'windows/setup.iss [Code] section' `
           -When   'we scan the failure dialog for a log pointer' `
           -Then   'the failure dialog names the install log path (%LOCALAPPDATA%\Glyphux\logs)' `
           -Pass   $cLogPath `
           -Detail "log path named: $cLogPath"
Write-Case -Given 'windows/setup.iss source' `
           -When   'we scan for a [Run] section' `
           -Then   'there is NO [Run] section (an engine invocation there would ignore the exit code and fake success)' `
           -Pass   $cNoRun `
           -Detail "[Run] present: $(-not $cNoRun)"
Write-Case -Given 'windows/setup.iss [Code] Exec call' `
           -When   'we scan the -File argument quoting' `
           -Then   'the {app} path is QUOTED in the -File argument (SX-4: a self-installed path with spaces must survive)' `
           -Pass   ($cFileQuote -and $cExpandApp) `
           -Detail "-File quote: $cFileQuote ExpandConstant({app}) path: $cExpandApp"
Write-Case -Given 'windows/setup.iss source' `
           -When   'we scan for any download/verify/extract implementation' `
           -Then   'NO reimplemented install logic exists (no Expand-Archive, no SHA256SUMS, no Invoke-WebRequest, no Get-FileHash, no System.IO.Compression)' `
           -Pass   (($iss -notmatch 'Expand-Archive') -and ($iss -notmatch 'SHA256SUMS') -and ($iss -notmatch 'Invoke-WebRequest') -and ($iss -notmatch 'Get-FileHash') -and ($iss -notmatch 'System\.IO\.Compression')) `
           -Detail "Expand-Archive=$($iss -match 'Expand-Archive') SHA256SUMS=$($iss -match 'SHA256SUMS') Invoke-WebRequest=$($iss -match 'Invoke-WebRequest') Get-FileHash=$($iss -match 'Get-FileHash') ZipIO=$($iss -match 'System\.IO\.Compression')"

Write-Host ''
Write-Host '=== S12 Case 5b (SX-2): [UninstallRun] hands uninstall ownership to the engine ==='
$uSection = $iss -match '(?m)^\[UninstallRun\]'
$uUninstall = $iss -match 'install\.ps1"" -Uninstall'
$uPowerShell = $iss -match 'WindowsPowerShell'
$uRunHidden = $iss -match 'runhidden'
$uWait = $iss -match 'waituntilterminated'
Write-Case -Given 'windows/setup.iss [UninstallRun] section' `
           -When   'we scan for the uninstall invocation' `
           -Then   '[UninstallRun] runs powershell.exe -File install.ps1 -Uninstall (engine removes versions/current/state/shortcut; Inno removes the wrapper payload)' `
           -Pass   ($uSection -and $uUninstall -and $uPowerShell) `
           -Detail "[UninstallRun]: $uSection install.ps1 -Uninstall: $uUninstall powershell: $uPowerShell"
Write-Case -Given 'windows/setup.iss [UninstallRun] section' `
           -When   'we scan its flags' `
           -Then   'it waits for the engine uninstall to finish (runhidden waituntilterminated)' `
           -Pass   ($uRunHidden -and $uWait) `
           -Detail "runhidden: $uRunHidden waituntilterminated: $uWait"

Write-Host ''
Write-Host '=== S12 Case 6: signing is opt-in via #ifdef SignTool, never a hardcoded cert ==='
Write-Case -Given 'windows/setup.iss source' `
           -When   'we scan the signing directives' `
           -Then   'SignTool is guarded by #ifdef SignTool (opt-in from CI secrets)' `
           -Pass   ($iss -match '#ifdef\s+SignTool' -and $iss -match 'SignTool\s*=') `
           -Detail 'SignTool guard + directive present'
Write-Case -Given 'windows/setup.iss source' `
           -When   'we scan for a hardcoded cert path' `
           -Then   'no cert file path is hardcoded (no .pfx / .p12 / C:\ drive path)' `
           -Pass   (($iss -notmatch '\.pfx') -and ($iss -notmatch '\.p12') -and ($iss -notmatch 'SignTool=.*C:\\')) `
           -Detail "pfx=$($iss -match '\.pfx') p12=$($iss -match '\.p12') drive-path-sign=$($iss -match 'SignTool=.*C:\\')"

Write-Host ''
Write-Host '=== S13: version consistency — VERSION file == what the .iss derives == what the engine accepts ==='
$bareRe = '^\d+\.\d+\.\d+$'
Write-Case -Given "the repo VERSION file (content '$setupVersion')" `
           -When   'we validate it against the engine version grammar' `
           -Then   'it is a bare MAJOR.MINOR.PATCH semver (no v prefix)' `
           -Pass   ($setupVersion -match $bareRe) `
           -Detail "VERSION=$setupVersion"
# The .iss derives AppVersion from {#Version}, which the build fills from
# the SAME repo VERSION file — assert that seam: setup-compile.ps1 reads
# VERSION and passes /DVersion=<it> to ISCC (single source, no drift), and
# the setup-exe CI workflow runs that compile.
$compilePath = Join-Path $repo 'tests\setup-compile.ps1'
$compileSrc = if (Test-Path $compilePath) { Get-Content -Raw -Path $compilePath } else { '' }
$wfPath = Join-Path $repo '.github\workflows\setup-exe.yml'
$wf = if (Test-Path $wfPath) { Get-Content -Raw -Path $wfPath } else { '' }
Write-Case -Given 'the setup build (setup-compile.ps1)' `
           -When   'we scan how the version reaches ISCC' `
           -Then   'the repo VERSION file is read and passed as /DVersion= to ISCC (single source, no drift)' `
           -Pass   (($compileSrc -match 'VERSION') -and ($compileSrc -match '/DVersion=')) `
           -Detail "VERSION referenced: $($compileSrc -match 'VERSION') ; /DVersion= present: $($compileSrc -match '/DVersion=')"
Write-Case -Given 'the setup-exe CI workflow' `
           -When   'we scan for the compile step' `
           -Then   'the workflow runs the static contract AND the compile smoke (setup-iss.ps1 + setup-compile.ps1)' `
           -Pass   (($wf -match 'setup-iss\.ps1') -and ($wf -match 'setup-compile\.ps1')) `
           -Detail "setup-iss.ps1: $($wf -match 'setup-iss\.ps1') ; setup-compile.ps1: $($wf -match 'setup-compile\.ps1')"
# And the engine itself accepts that exact value (Test-GlyphuxVersion).
$engErr = $null
$engineAccepts = $false
try {
    . (Join-Path $repo 'windows\install.ps1')
    $engineAccepts = [bool](Test-GlyphuxVersion -Version $setupVersion)
} catch { $engErr = $_.Exception.Message }
Write-Case -Given 'the engine version gate (Test-GlyphuxVersion)' `
           -When   'we feed it the VERSION file content' `
           -Then   'the engine accepts the setup-exe version (install.ps1 and setup.iss agree)' `
           -Pass   ($engineAccepts -and ($null -eq $engErr)) `
           -Detail "engine accepted ${version}: $engineAccepts err=$engErr"

if ($failures -gt 0) {
    Write-Host "`nsetup-iss: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`nsetup-iss: ALL PASS" -ForegroundColor Green
exit 0
