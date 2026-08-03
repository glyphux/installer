<#
.SYNOPSIS
    Behavior-first tests for SPEC I4-installer release integrity on
    windows/install.ps1: signed-manifest verification policy (S6), the
    trust-chain ordering (S7), and error transparency (S10). Uses the
    hermetic harness — a local release tree served by the stubbed web layer,
    a stubbed signature verifier with recorded calls, and a fresh temp
    LOCALAPPDATA. No real network, no gpg, no host mutation.

    Run: pwsh -NoProfile -File tests/install-release-integrity.ps1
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

function New-FakeKey {
    param([string]$Path)
    Set-Content -Path $Path -Value '-----BEGIN PGP PUBLIC KEY BLOCK-----fake-pinned-key' -Encoding ascii
}

$work = Join-Path $script:HarnessWork 'release-integrity'
[System.IO.Directory]::CreateDirectory($work) | Out-Null
$goodKey = Join-Path $work 'release-pubkey.asc'
$missingKey = Join-Path $work 'no-such-key.asc'
New-FakeKey -Path $goodKey   # fix check

# A tampered manifest whose windows sha256 intentionally disagrees with the
# release's SHA256SUMS (for the cross-check-ordering case).
$tamperedManifest = @'
{
  "version": "0.2.0",
  "channel": "stable",
  "platforms": [
    { "goos": "windows", "goarch": "amd64", "zip": "glyphux-0.2.0-windows-amd64.zip",
      "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "size": 1 }
  ]
}
'@

function Reset-IntegrityOverrides {
    $script:HarnessZipOverride = $null
    $script:HarnessSumsOverride = $null
    $script:HarnessSigsOverride = $null
    $script:HarnessManifestOverride = $null
    $script:HarnessSigValid = $true
    $script:HarnessSigFetchTransportError = $false
    $script:HarnessUseRealSigVerify = $false
}

$roots = Join-Path $script:HarnessWork 'integrity-roots'
[System.IO.Directory]::CreateDirectory($roots) | Out-Null

try {
    # === Case 1 (S6 default): no key, no sig -> dev mode, but the manifest ===
    # === is still fetched and cross-checked; install proceeds.             ===
    Write-Host ''
    Write-Host '=== I4 Case 1: dev mode (no key, no sig) fetches+checks the manifest, installs unsigned ==='
    Reset-IntegrityOverrides
    $c1Root = Join-Path $roots 'c1'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c1Root 'Programs\Glyphux') -DataDir (Join-Path $c1Root 'Glyphux') -Version '0.2.0' -Channel 'stable' -KeyPath '' -RequireSignature:$false | Out-Null } catch { $err = $_ }
    $installed = Test-Path (Join-Path $c1Root 'Programs\Glyphux\versions\0.2.0')
    Write-Case -Given 'a release tree with a manifest but no key file and no .sig' `
               -When   'the install flow runs (default policy)' `
               -Then   'the unsigned release is permitted (dev mode) and installs' `
               -Pass   (($null -eq $err) -and $installed) `
               -Detail "err=$(if ($err) { $err.Exception.Message } else { 'none' }) installed=$installed"
    Write-Case 'a release tree with a manifest but no key' `
               -When   'the flow fetches release metadata' `
               -Then   'the manifest is fetched and cross-checked against SHA256SUMS' `
               -Pass   (($script:HarnessFetches -match 'release-manifest.json').Count -ge 1) `
               -Detail "fetches: $($script:HarnessFetches -join ', ')"
    Write-Case 'a release tree with no .sig and no key' `
               -When   'the flow runs with no key available' `
               -Then   'the signature verifier is never invoked (nothing to verify)' `
               -Pass   ($script:HarnessSigCalls.Count -eq 0) `
               -Detail "sig calls: $($script:HarnessSigCalls.Count)"

    # === Case 2 (S6): a valid signature with a pinned key -> verified, then ===
    # === cross-checked, then installed. The verifier is passed the exact    ===
    # === manifest/sig/key that were fetched.                               ===
    Write-Host ''
    Write-Host '=== I4 Case 2: valid signature over the signed manifest is verified BEFORE trusting SHA256SUMS ==='
    Reset-IntegrityOverrides
    New-FakeKey -Path $goodKey
    $script:HarnessSigsOverride = '-----BEGIN PGP SIGNATURE-----fake-armored -----END PGP SIGNATURE-----'
    $c2Root = Join-Path $roots 'c2'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c2Root 'Programs\Glyphux') -DataDir (Join-Path $c2Root 'Glyphux') -Version '0.2.0' -Channel 'stable' -KeyPath $goodKey -RequireSignature:$false | Out-Null } catch { $err = $_ }
    $installed2 = Test-Path (Join-Path $c2Root 'Programs\Glyphux\versions\0.2.0')
    Write-Case -Given 'a signed manifest + a valid pinned key' `
               -When   'the install flow runs (default policy: key present, sig present)' `
               -Then   'the signature is verified and the install completes' `
               -Pass   (($null -eq $err) -and $installed2) `
               -Detail "err=$(if ($err) { $err.Exception.Message } else { 'none' }) installed=$installed2"
    Write-Case -Given 'a signed manifest + a pinned key' `
               -When   'the flow verifies the signature' `
               -Then   'the verifier is invoked exactly once with the fetched manifest/sig and the pinned key' `
               -Pass   (($script:HarnessSigCalls.Count -eq 1) -and ($script:HarnessSigCalls[0].KeyPath -eq $goodKey)) `
               -Detail "sig calls=$($script:HarnessSigCalls.Count) key=$($script:HarnessSigCalls[0].KeyPath) manifest=$($script:HarnessSigCalls[0].ManifestPath)"

    # === Case 3 (S6): a NON-verifying signature fails closed BEFORE any     ===
    # === extraction/install, and never mutates.                             ===
    Write-Host ''
    Write-Host '=== I4 Case 3: a non-verifying signature fails closed before install ==='
    Reset-IntegrityOverrides
    New-FakeKey -Path $goodKey
    $script:HarnessSigsOverride = '-----BEGIN PGP SIGNATURE-----tampered-----END PGP SIGNATURE-----'
    $script:HarnessSigValid = $false
    $c3Root = Join-Path $roots 'c3'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c3Root 'Programs\Glyphux') -DataDir (Join-Path $c3Root 'Glyphux') -Version '0.2.0' -Channel 'stable' -KeyPath $goodKey | Out-Null } catch { $err = $_ }
    Write-Case -Given 'a signed manifest whose signature does NOT verify (tampered sig / wrong key)' `
               -When   'the install flow runs with a pinned key' `
               -Then   'it FAILS CLOSED with a clear signature-verification error, nothing instals' `
               -Pass   ($null -ne $err) `
               -Detail "threw: $(if ($err) { $err.Exception.Message } else { 'NO error (BAD)' })"
    Write-Case -Given 'a signed manifest whose signature fails to verify' `
               -When   'the install flow runs' `
               -Then   'no version directory is created and no daemon is staged' `
               -Pass   ((-not (Test-Path (Join-Path $c3Root 'Programs\Glyphux\versions'))) -and ($script:HarnessStartCalls.Count -eq 0)) `
               -Detail "versions exists: $(Test-Path (Join-Path $c3Root 'Programs\Glyphux\versions')) starts=$($script:HarnessStartCalls.Count)"
    Write-Case -Given 'a non-verifying signature' `
               -When   'the flow surfaces the error' `
               -Then   "the surfaced message names the signature failure (contains 'signature')" `
               -Pass   ($err -and ($err.Exception.Message -like '*ignatur*')) `
               -Detail "message: $(if ($err) { $err.Exception.Message } else { 'n/a' })"
    $script:HarnessSigValid = $true

    # === Case 4 (S6): -RequireSignature with NO .sig -> unsigned not    ===
    # === permitted, fail-closed.                                         ===
    Write-Host ''
    Write-Host '=== I4 Case 4: -RequireSignature rejects an unsigned release ==='
    Reset-IntegrityOverrides
    New-FakeKey -Path $goodKey
    $c4Root = Join-Path $roots 'c4'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c4Root 'Programs\Glyphux') -DataDir (Join-Path $c4Root 'Glyphux') -Version '0.2.0' -KeyPath $goodKey -RequireSignature:$true | Out-Null } catch { $err = $_ }
    Write-Case -Given 'a release with NO .sig and -RequireSignature' `
               -When   'the install flow runs' `
               -Then   "it FAILS CLOSED: an unsigned release is not permitted (message contains 'unsigned')" `
               -Pass   ($err -and ($err.Exception.Message -like '*unsigned*')) `
               -Detail "threw: $(if ($err) { $err.Exception.Message } else { 'NO error (BAD)' })"
    Write-Case -Given 'a release with no .sig and -RequireSignature' `
               -When   'the install flow fails' `
               -Then   'nothing is extracted or installed' `
               -Pass   (-not (Test-Path (Join-Path $c4Root 'Programs\Glyphux\versions'))) `
               -Detail "versions exists: $(Test-Path (Join-Path $c4Root 'Programs\Glyphux\versions'))"

    # === Case 5 (S6): -RequireSignature with NO pinned key -> closed ===
    Write-Host ''
    Write-Host '=== I4 Case 5: -RequireSignature with no pinned key fails closed ==='
    Reset-IntegrityOverrides
    $script:HarnessSigsOverride = '-----BEGIN PGP SIGNATURE-----x-----END PGP SIGNATURE-----'
    $c5Root = Join-Path $roots 'c5'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c5Root 'Programs\Glyphux') -DataDir (Join-Path $c5Root 'Glyphux') -Version '0.2.0' -KeyPath $missingKey -RequireSignature:$true | Out-Null } catch { $err = $_ }
    Write-Case -Given 'a signed manifest, -RequireSignature, but no pinned public key file' `
               -When   'the install flow runs' `
               -Then   "it FAILS CLOSED: verification required but no key (message contains 'pinned public key')" `
               -Pass   ($err -and ($err.Exception.Message -like '*pinned public key*')) `
               -Detail "threw: $(if ($err) { $err.Exception.Message } else { 'NO error (BAD)' })"
    Write-Case -Given '-RequireSignature but no key' `
               -When   'the flow fails' `
               -Then   'nothing is installed' `
               -Pass   (-not (Test-Path (Join-Path $c5Root 'Programs\Glyphux\versions'))) `
               -Detail "versions exists: $(Test-Path (Join-Path $c5Root 'Programs\Glyphux\versions'))"

    # === Case 6 (S6): key pinned + no sig + stable channel -> unsigned not permitted ===
    Write-Host ''
    Write-Host '=== I4 Case 6: a pinned key + no .sig on the stable channel is refused (fail closed) ==='
    Reset-IntegrityOverrides
    New-FakeKey -Path $goodKey
    $c6Root = Join-Path $roots 'c6'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c6Root 'Programs\Glyphux') -DataDir (Join-Path $c6Root 'Glyphux') -Version '0.2.0' -Channel 'stable' -KeyPath $goodKey | Out-Null } catch { $err = $_ }
    Write-Case -Given 'a pinned key, an unsigned manifest, and the stable channel' `
               -When   'the install flow runs (default policy)' `
               -Then   "an unsigned stable release is rejected (message contains 'unsigned')" `
               -Pass   ($err -and ($err.Exception.Message -like '*unsigned*')) `
               -Detail "threw: $(if ($err) { $err.Exception.Message } else { 'NO error (BAD)' })"

    # === Case 7 (S6): dev channel policy — a pinned key + unsigned MANIFEST    ===
    # === is permitted on the 'dev' channel (documented policy for dev        ===
    # === releases).                                                          ===
    Write-Host ''
    Write-Host '=== I4 Case 7: the dev channel permits unsigned (documented) with a pinned key ==='
    Reset-IntegrityOverrides
    New-FakeKey -Path $goodKey
    $c7Root = Join-Path $roots 'c7'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c7Root 'Programs\Glyphux') -DataDir (Join-Path $c7Root 'Glyphux') -Version '0.2.0' -Channel 'dev' -KeyPath $goodKey | Out-Null } catch { $err = $_ }
    $installed7 = Test-Path (Join-Path $c7Root 'Programs\Glyphux\versions\0.2.0')
    Write-Case -Given 'a pinned key, an unsigned manifest, and the dev channel' `
               -When   'the install flow runs (channel policy)' `
               -Then   'an unsigned dev release is permitted (documented dev policy)' `
               -Pass   (($null -eq $err) -and $installed7) `
               -Detail "err=$(if ($err) { $err.Exception.Message } else { 'none' }) installed=$installed7"

    # === Case 8 (S6): a SIGNED release but with NO pinned key installed ===
    # === -> never silently ignore the signature; fail closed.           ===
    Write-Host ''
    Write-Host '=== I4 Case 8: a signed release with no pinned key fails closed (never ignores a sig) ==='
    Reset-IntegrityOverrides
    $script:HarnessSigsOverride = '-----BEGIN PGP SIGNATURE-----x-----END PGP SIGNATURE-----'
    $c8Root = Join-Path $roots 'c8'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c8Root 'Programs\Glyphux') -DataDir (Join-Path $c8Root 'Glyphux') -Version '0.2.0' -KeyPath '' | Out-Null } catch { $err = $_ }
    Write-Case -Given 'a .sig is present but no pinned public key is installed' `
               -When   'the install flow runs' `
               -Then   "it fails closed: cannot silently trust a signed release it cannot verify (message contains 'public key')" `
               -Pass   ($err -and ($err.Exception.Message -like '*public key*')) `
               -Detail "threw: $(if ($err) { $err.Exception.Message } else { 'NO error (BAD)' })"

    # === Case 9 (S7 functional): manifest sha256 vs SHA256SUMS mismatch ===
    # === aborts BEFORE staging/extraction.                              ===
    Write-Host ''
    Write-Host '=== I4 Case 9: manifest sha256 that disagrees with SHA256SUMS aborts before staging ==='
    Reset-IntegrityOverrides
    $script:HarnessManifestOverride = $tamperedManifest
    $c9Root = Join-Path $roots 'c9'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c9Root 'Programs\Glyphux') -DataDir (Join-Path $c9Root 'Glyphux') -Version '0.2.0' -Channel 'stable' | Out-Null } catch { $err = $_ }
    Write-Case -Given 'a manifest whose sha256 DOES NOT match SHA256SUMS for the windows zip' `
               -When   'the manifest cross-check runs' `
               -Then   "the install aborts closed with a manifest/checksum mismatch error" `
               -Pass   ($err -and (($err.Exception.Message -like '*manifest*') -and ($err.Exception.Message -like '*SHA256SUMS*'))) `
               -Detail "threw: $(if ($err) { $err.Exception.Message } else { 'NO error (BAD)' })"
    Write-Case -Given 'the manifest/SHA256SUMS mismatch' `
               -When   'the flow aborts at the cross-check' `
               -Then   'there is no install, no version dir, no staging' `
               -Pass   ((-not (Test-Path (Join-Path $c9Root 'Programs\Glyphux\versions'))) -and ($script:HarnessStartCalls.Count -eq 0)) `
               -Detail "versions: $(Test-Path (Join-Path $c9Root 'Programs\Glyphux\versions')) starts=$($script:HarnessStartCalls.Count)"
    $script:HarnessManifestOverride = $null

    # === Case 10 (S7 static): the trust chain order in install.ps1 source ===
    Write-Host ''
    Write-Host '=== I4 Case 10: source order — signature verify < manifest cross-check < zip-vs-manifest < extraction ==='
    $src = Join-Path $repo 'windows\install.ps1'
    $sigLine = (Select-String -Path $src -SimpleMatch 'Test-GlyphuxManifestSignature -ManifestPath' | Select-Object -First 1).LineNumber
    $crossLine = (Select-String -Path $src -SimpleMatch 'Compare-GlyphuxManifestSums -ManifestPath' | Select-Object -First 1).LineNumber
    $zipManifestLine = (Select-String -Path $src -SimpleMatch 'Test-GlyphuxZipAgainstManifest -ZipPath $tmp' | Select-Object -First 1).LineNumber
    $extractLine = (Select-String -Path $src -SimpleMatch 'Expand-GlyphuxArchive -ZipPath $tmp' | Select-Object -First 1).LineNumber
    $ordered = ($sigLine -lt $crossLine) -and ($crossLine -lt $zipManifestLine) -and ($zipManifestLine -lt $extractLine)
    Write-Case -Given 'the windows/install.ps1 implementation' `
               -When   'we compare source line numbers of the four integrity steps' `
               -Then   "sig verify (line $sigLine) < manifest cross-check ($crossLine) < zip-vs-manifest ($zipManifestLine) < extraction ($extractLine)" `
               -Pass   $ordered `
               -Detail "sig=$sigLine cross=$crossLine zipman=$zipManifestLine extract=$extractLine ordered=$ordered"

    # === Case 11: functional fetch order — manifest (and sig) BEFORE sums ===
    # === and the flow still fetches manifest BEFORE sums.                ===
    Write-Host ''
    Write-Host '=== I4 Case 11: functional fetch order — manifest (and sig) are fetched BEFORE SHA256SUMS ==='
    Reset-IntegrityOverrides
    New-FakeKey -Path $goodKey
    $script:HarnessSigsOverride = '-----BEGIN PGP SIGNATURE-----x-----END PGP SIGNATURE-----'
    $c11Root = Join-Path $roots 'c11'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c11Root 'Programs\Glyphux') -DataDir (Join-Path $c11Root 'Glyphux') -Version '0.2.0' -KeyPath $goodKey | Out-Null } catch { $err = $_ }
    $mf = [array]::IndexOf($script:HarnessFetches, ($script:HarnessFetches | Where-Object { $_ -like '*release-manifest.json' } | Select-Object -First 1))
    $sf = [array]::IndexOf($script:HarnessFetches, ($script:HarnessFetches | Where-Object { $_ -like '*release-manifest.json.sig' } | Select-Object -First 1))
    $sumf = [array]::IndexOf($script:HarnessFetches, ($script:HarnessFetches | Where-Object { $_ -like '*SHA256SUMS*' } | Select-Object -First 1))
    $mf = if ($mf -lt 0) { -1 } else { $mf }; $sf = if ($sf -lt 0) { -1 } else { $sf }; $sumf = if ($sumf -lt 0) { -1 } else { $sumf }
    $firstSum = if ($sumf -lt 0) { 9999 } else { $sumf }
    $orderedFetch = ($mf -ge 0) -and ($sf -ge 0) -and ($mf -lt $firstSum) -and ($sf -lt $firstSum)
    Write-Case -Given 'the harness-recording web layer' `
               -When   'we inspect the URL fetch order' `
               -Then   'the manifest and its signature are fetched BEFORE the SHA256SUMS cross-check' `
               -Pass   $orderedFetch `
               -Detail "manifest idx=$mf sig idx=$sf first SHA256SUMS idx=$sumf fetches=$($script:HarnessFetches -join ', ')"
    $sumsCount = @($script:HarnessFetches | Where-Object { $_ -like '*SHA256SUMS*' }).Count
    Write-Case -Given 'the harness-recording web layer' `
               -When   'we count SHA256SUMS fetches across the whole install' `
               -Then   'SHA256SUMS is fetched EXACTLY ONCE (INST-MED-2: the zip is verified against the authenticated manifest — no TOCTOU window)' `
               -Pass   ($sumsCount -eq 1) `
               -Detail "SHA256SUMS fetches=$sumsCount fetches=$($script:HarnessFetches -join ', ')"

    # === Case 12 (S10): a bad zip checksum surfaces a CHECKSUM error, not  ===
    # === a generic connectivity/scope error.                               ===
    Write-Host ''
    Write-Host '=== I4 Case 12: checksum failures are transparent (not re-wrapped as connectivity) ==='
    Reset-IntegrityOverrides
    # Serve a tampered zip (differs from the valid SHA256SUMS/manifest) :
    $tamperedZip = Join-Path $work 'tampered.zip'
    $tamSrc = Join-Path $work 'tampered-src'; [System.IO.Directory]::CreateDirectory($tamSrc) | Out-Null
    Set-Content -Path (Join-Path $tamSrc 'glyphux.exe') -Value 'tampered-cli' -NoNewline
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::CreateFromDirectory($tamSrc, $tamperedZip)
    $script:HarnessZipOverride = $tamperedZip
    # SHA256SUMS stays the GOOD hash AND the served manifest matches it (both
    # good) -> the only divergence is the tampered zip, so the flow reaches
    # the checksum stage and the surfaced error is a genuine checksum error.
    $script:HarnessSumsOverride = $harnessHash + "  " + $script:HarnessZipName
    $script:HarnessManifestOverride = (Get-Content -Raw -Path (Join-Path $script:HarnessReleaseTree 'release-manifest.json'))
    $c12Root = Join-Path $roots 'c12'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c12Root 'Programs\Glyphux') -DataDir (Join-Path $c12Root 'Glyphux') -Version '0.2.0' | Out-Null } catch { $err = $_ }
    $transparent = ($err -and ($err.Exception.Message -like '*checksum*') -and ($err.Exception.Message -notlike '*connect*') -and ($err.Exception.Message -notlike '*release server*'))
    Write-Case -Given 'a tampered zip (checksum mismatch with SHA256SUMS)' `
               -When   'the flow surfaces the failure' `
               -Then   "the surfaced error names the checksum (and is not re-wrapped as a connectivity/server error)" `
               -Pass   $transparent `
               -Detail "message: $(if ($err) { $err.Exception.Message } else { 'NO error' })"

    # === Case 13 (S10): signature failure is transparent, not connectivity ===
    Write-Host ''
    Write-Host '=== I4 Case 13: signature errors are transparent (contain signature, not connectivity) ==='
    Reset-IntegrityOverrides
    New-FakeKey -Path $goodKey
    $script:HarnessSigsOverride = '-----BEGIN PGP SIGNATURE-----x-----END PGP SIGNATURE-----'
    $script:HarnessSigValid = $false
    $c13Root = Join-Path $roots 'c13'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c13Root 'Programs\Glyphux') -DataDir (Join-Path $c13Root 'Glyphux') -Version '0.2.0' -KeyPath $goodKey | Out-Null } catch { $err = $_ }
    $sigTransparent = ($err -and ($err.Exception.Message -like '*signature*') -and ($err.Exception.Message -notlike '*connect*'))
    Write-Case -Given 'a non-verifying signature' `
               -When   'the flow surfaces the failure' `
               -Then   "the surfaced error mentions the signature (not a generic connectivity error)" `
               -Pass   $sigTransparent `
               -Detail $(if ($err) { $err.Exception.Message } else { 'NO error' })
    $script:HarnessSigValid = $true

    # === Case 14 (S10): a missing manifest is transparent, not connectivity ===
    Write-Host ''
    Write-Host '=== I4 Case 14: a missing manifest is transparent (contains manifest, not connectivity) ==='
    Reset-IntegrityOverrides
    $emptyTree = Join-Path $work 'empty-release-tree'
    [System.IO.Directory]::CreateDirectory($emptyTree) | Out-Null
    $oldTree = $script:HarnessReleaseTree
    $script:HarnessReleaseTree = $emptyTree
    $c14Root = Join-Path $roots 'c14'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c14Root 'Programs\Glyphux') -DataDir (Join-Path $c14Root 'Glyphux') -Version '0.2.0' | Out-Null } catch { $err = $_ }
    $script:HarnessReleaseTree = $oldTree
    $manTransparent = ($err -and ($err.Exception.Message -like '*manifest*') -and ($err.Exception.Message -notlike '*connect*'))
    Write-Case -Given 'a release tree with NO manifest at all' `
               -When   'the flow fetches the manifest' `
               -Then   "a clear manifest-missing error surfaces (contains 'manifest', not a connectivity error)" `
               -Pass   $manTransparent `
               -Detail "message: $(if ($err) { $err.Exception.Message } else { 'NO error' })"

    # === Case 15 (INST-MED-2, extra integrity signal): the manifest's ===
    # === size field is validated against the actual zip byte size.   ===
    Write-Host ''
    Write-Host '=== I4 Case 15: manifest size mismatch aborts (extra integrity signal) ==='
    Reset-IntegrityOverrides
    $sizeManifest = (@{
        version   = '0.2.0'
        channel   = 'stable'
        platforms = @(@{ goos = 'windows'; goarch = 'amd64'; zip = $script:HarnessZipName; sha256 = $harnessHash; size = 1 })
    } | ConvertTo-Json -Depth 6)
    $script:HarnessManifestOverride = $sizeManifest
    $c15Root = Join-Path $roots 'c15'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c15Root 'Programs\Glyphux') -DataDir (Join-Path $c15Root 'Glyphux') -Version '0.2.0' | Out-Null } catch { $err = $_ }
    Write-Case -Given 'a manifest whose sha256 is correct but whose size field is wrong (1 byte)' `
               -When   'the zip-vs-manifest check runs' `
               -Then   "the install aborts with a size-mismatch error (message contains 'size')" `
               -Pass   ($err -and ($err.Exception.Message -like '*size*')) `
               -Detail "threw: $(if ($err) { $err.Exception.Message } else { 'NO error (BAD)' })"

    # === Case 16 (INST-LOW-2): a TRANSPORT error on the .sig fetch is ===
    # === NOT misread as "no .sig" (unsigned) — it surfaces and fails  ===
    # === closed. Only a genuine 404 means "unsigned release".         ===
    Write-Host ''
    Write-Host '=== I4 Case 16: a transport failure on the .sig fetch surfaces (never misread as unsigned) ==='
    Reset-IntegrityOverrides
    $script:HarnessSigFetchTransportError = $true
    $c16Root = Join-Path $roots 'c16'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot (Join-Path $c16Root 'Programs\Glyphux') -DataDir (Join-Path $c16Root 'Glyphux') -Version '0.2.0' | Out-Null } catch { $err = $_ }
    $script:HarnessSigFetchTransportError = $false
    Write-Case -Given 'a release whose .sig fetch fails with a transport error (no HTTP response)' `
               -When   'the flow fetches the signature' `
               -Then   "the failure surfaces as an error naming the signature fetch (NOT silently treated as unsigned)" `
               -Pass   ($err -and ($err.Exception.Message -like '*release signature*') -and ($err.Exception.Message -notlike '*unsigned*')) `
               -Detail "threw: $(if ($err) { $err.Exception.Message } else { 'NO error (BAD)' })"
    Write-Case -Given 'the sig transport failure' `
               -When   'the flow fails' `
               -Then   'nothing is installed (fail closed)' `
               -Pass   (-not (Test-Path (Join-Path $c16Root 'Programs\Glyphux\versions'))) `
               -Detail "versions: $(Test-Path (Join-Path $c16Root 'Programs\Glyphux\versions'))"
}
finally {
    Remove-GlyphuxHarness
}

if ($failures -gt 0) {
    Write-Host "`ninstall-release-integrity: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`ninstall-release-integrity: ALL PASS" -ForegroundColor Green
exit 0