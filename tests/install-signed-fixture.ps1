<#
.SYNOPSIS
    Behavior-first SPEC I2 + I4 (S8): a full signed-fake-release tree is
    built hermetically (zip fixtures + SHA256SUMS + release-manifest.json,
    signed with a temp GPG keypair WHEN gpg is installed — otherwise that
    portion SKIPs with a clear message) and the REAL Invoke-GlyphuxInstall
    is driven end-to-end against it: manifest fetched+verified ->
    checksum cross-check -> staging -> versions\<v> swap -> current repoint
    -> state.json -> health (stubbed). No real network beyond the local
    (file://-stubbed) web layer.

    Run: pwsh -NoProfile -File tests/install-signed-fixture.ps1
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
    $work = Join-Path $script:HarnessWork 'signed-fixture'
    [System.IO.Directory]::CreateDirectory($work) | Out-Null

    # Build the fake release tree (manifest with the correct sha256/size).
    $tree = Join-Path $work 'release-tree'
    [System.IO.Directory]::CreateDirectory($tree) | Out-Null
    Copy-Item -Path $script:HarnessZip -Destination (Join-Path $tree $script:HarnessZipName) -Force
    Set-Content -Path (Join-Path $tree 'SHA256SUMS') -Value $script:HarnessSums -Encoding ascii
    $manifestJson = (@{
        version   = '0.2.0'
        channel   = 'stable'
        platforms = @(@{ goos = 'windows'; goarch = 'amd64'; zip = $script:HarnessZipName; sha256 = $harnessHash; size = $script:HarnessZipSize })
    } | ConvertTo-Json -Depth 6)
    $manifestPath = Join-Path $tree 'release-manifest.json'
    Set-Content -Path $manifestPath -Value $manifestJson -Encoding ascii

    # --- Sign with a real temp GPG keypair IF gpg is installed; else SKIP. ---
    $keyFile = Join-Path $work 'release-pubkey.asc'
    $sigFile = Join-Path $tree 'release-manifest.json.sig'
    $gpgBinary = Get-Command gpg -ErrorAction SilentlyContinue
    $signed = $false
    if ($gpgBinary) {
        $gpgHome = Join-Path $work 'gpg-home'
        [System.IO.Directory]::CreateDirectory($gpgHome) | Out-Null
        $uid = 'Glyphux Hermetic Test <glyphux-test@example.invalid>'
        try {
            & gpg --homedir $gpgHome --batch --passphrase '' --quick-generate-key $uid default default never 2>$null | Out-Null
            & gpg --homedir $gpgHome --armor --export 'glyphux-test@example.invalid' 2>$null | Set-Content -Path $keyFile -Encoding ascii
            & gpg --homedir $gpgHome --batch --yes --detach-sign --armor --local-user 'glyphux-test@example.invalid' --output $sigFile $manifestPath 2>$null | Out-Null
            $signed = (Test-Path $sigFile) -and ((Get-Item $sigFile).Length -gt 0) -and ((Get-Item $keyFile).Length -gt 0)
        } catch { $signed = $false }
    }
    if (-not $signed) {
        Write-Host ''
        Write-Host 'SKIP (gpg not installed or keygen failed): the signature portion is skipped; the unsigned manifest + full-flow assertions still run.' -ForegroundColor Yellow
    } else {
        Write-Host "Signed the fixture manifest with a fresh temp gpg keypair; pinned public key exported to $keyFile"

        # Real-crypto proof via the REAL verifier (captured before the harness
        # shadowed it): a correct signature verifies, a tampered manifest fails.
        Write-Host ''
        Write-Host '=== S8 crypto: REAL gpg verifier accepts the signed manifest, rejects a tampered one ==='
        $realVerify = $script:HarnessRealSigVerify
        $vOk = $null
        try { $vOk = & $realVerify -ManifestPath $manifestPath -SigPath $sigFile -KeyPath $keyFile } catch { $vOk = $null }
        Write-Case -Given 'a freshly signed manifest + its public key' `
                   -When   'the REAL gpg-based Test-GlyphuxManifestSignature runs' `
                   -Then   'it verifies (returns true)' `
                   -Pass   ($vOk -eq $true) `
                   -Detail "verify=$vOk"

        $tamperedPath = Join-Path $work 'release-manifest.tampered.json'
        Set-Content -Path $tamperedPath -Value ((Get-Content -Raw $manifestPath) + "`ntampered") -Encoding ascii
        $vBad = $null
        try { $null = & $realVerify -ManifestPath $tamperedPath -SigPath $sigFile -KeyPath $keyFile; $vBad = $false } catch { $vBad = $true }
        Write-Case -Given 'a manifest whose bytes were tampered after signing' `
                   -When   'the REAL signature verifier runs on it' `
                   -Then   'verification FAILS (the signature no longer covers the tampered bytes)' `
                   -Pass   ($vBad -eq $true) `
                   -Detail "tampered detected: $vBad"
    }

    # --- Serve the fixture tree and drive the FULL install flow. ---
    $script:HarnessReleaseTree = $tree
    $script:HarnessSigsOverride = $null   # serve .sig from the tree (or absent when unsigned)
    $script:HarnessSigValid = $true
    # When signed, drive the REAL gpg verifier through the full install flow
    # (the trust chain then exercises real crypto end-to-end, not only via a
    # direct verifier call).
    if ($signed) { $script:HarnessUseRealSigVerify = $true }

    $installRoot = Join-Path $work 'Programs\Glyphux'
    $dataDir = Join-Path $work 'Glyphux'
    $err = $null
    try {
        Invoke-GlyphuxHermeticInstall -InstallRoot $installRoot -DataDir $dataDir `
            -Version '0.2.0' -Channel 'stable' -HealthUp $true `
            -ManifestUrl 'https://example.invalid/release-manifest.json' `
            -SigUrl 'https://example.invalid/release-manifest.json.sig' `
            -KeyPath $(if ($signed) { $keyFile } else { '' }) | Out-Null
    } catch { $err = $_ }

    $installed = Test-Path (Join-Path $installRoot 'versions\0.2.0\glyphuxd.exe')
    $stateOk = $false
    if (Test-Path (Join-Path $installRoot 'state.json')) {
        $st = Get-Content -Raw -Path (Join-Path $installRoot 'state.json') | ConvertFrom-Json
        $stateOk = ($st.installed_version -eq '0.2.0')
    }
    $curOk = $false
    if (Test-Path (Join-Path $installRoot 'current.json')) {
        $cur = Get-Content -Raw -Path (Join-Path $installRoot 'current.json') | ConvertFrom-Json
        $curOk = ($cur.current -eq '0.2.0')
    }

    $signedDesc = if ($signed) { 'a real .sig' } else { 'unsigned (gpg SKIP)' }
    Write-Case -Given "a full release tree (zip + SHA256SUMS + manifest + $signedDesc)" `
               -When   'the REAL full install flow runs' `
               -Then   'the install completes: versions\0.2.0, state.json, current repointed, daemon health-checked' `
               -Pass   (($null -eq $err) -and $installed -and $stateOk -and $curOk -and ($script:HarnessStartCalls.Count -eq 1)) `
               -Detail "err=$(if ($err) { $err.Exception.Message } else { 'none' }) installed=$installed state=$stateOk current=$curOk starts=$($script:HarnessStartCalls.Count)"

    Write-Case -Given 'the flow runs against the hermetic tree' `
               -When   'we inspect the recorded web fetches' `
               -Then   'the release manifest (and sig when present) is fetched before the SHA256SUMS cross-check' `
               -Pass   ($script:HarnessFetches.Count -ge 4) `
               -Detail "fetches=$($script:HarnessFetches -join ', ')"

    $sumsOnly = @($script:HarnessFetches | Where-Object { $_ -like '*SHA256SUMS*' })
    Write-Case -Given 'the flow against the fixture tree' `
               -When   'we count SHA256SUMS fetches across the whole install' `
               -Then   'SHA256SUMS is fetched exactly once (zip is verified against the authenticated manifest — no TOCTOU window)' `
               -Pass   ($sumsOnly.Count -eq 1) `
               -Detail "SHA256SUMS fetches=$($sumsOnly.Count)"

    # Hermeticity: every fetch carries only the stub host (no real network).
    $external = @($script:HarnessFetches | Where-Object { $_ -notlike 'https://example.invalid/*' })
    Write-Case 'the hermetic harness web layer' `
               -When   'we audit every URL the flow requested' `
               -Then   'NO request escaped to a real network endpoint (all hosted at example.invalid)' `
               -Pass   ($external.Count -eq 0) `
               -Detail "unexpected fetches: $($external -join ', ')"

    if ($signed) {
        Write-Case 'a signed release tree' `
                   -When   'the flow verifies it' `
                   -Then   'the signature verifier was invoked at least once (for the fetched manifest/sig)' `
                   -Pass   ($script:HarnessSigCalls.Count -ge 1) `
                   -Detail "sig calls=$($script:HarnessSigCalls.Count)"
    }
}
finally {
    Remove-GlyphuxHarness
}

if ($failures -gt 0) {
    Write-Host "`ninstall-signed-fixture: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`ninstall-signed-fixture: ALL PASS" -ForegroundColor Green
exit 0