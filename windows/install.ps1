<#
.SYNOPSIS
    Installs glyphux for the current user from a glyphux/glyphux GitHub
    Release (Ticket T10d, engine rework). Single-user, no admin, no service
    (locked decision).

.DESCRIPTION
    Consumes the core repo's release artifact contract:
      - glyphux-<version>-windows-<arch>.zip  (contains glyphux.exe,
        glyphuxd.exe, VERSION)
      - SHA256SUMS                            (sha256sum-format listing)
      - release-manifest.json                 (deterministic artifact list:
        per-platform sha256/size) plus, when the release is signed,
        release-manifest.json.sig (detached ASCII-armored GPG signature of
        the manifest bytes).
    Resolution: latest release by default; pin with $env:GLYPHUX_VERSION
    (e.g. "v0.2.0"). Trust chain (I4): the signed manifest is verified
    against a pinned public key (installer/keys/release-pubkey.asc — see
    keys/README.md) BEFORE SHA256SUMS is trusted, then the manifest's
    sha256 is cross-checked against SHA256SUMS (fetched exactly once), then
    the archive is verified against the AUTHENTICATED manifest entry
    (sha256 + size) — the single authoritative source, so no TOCTOU window
    exists between two SHA256SUMS fetches. Extraction is zip-slip-safe
    (A3): every zip entry is validated, nothing escapes the staging dir,
    and the extracted glyphuxd.exe hash must match its zip entry. Installs to
    %LOCALAPPDATA%\Programs\Glyphux, keeps data in %LOCALAPPDATA%\Glyphux,
    creates a Start Menu shortcut that launches the LAUNCHER (which starts
    the daemon with GLYPHUX_DATA_DIR set and opens the browser).

    Signature policy (documented, behavior-tested):
      - No key file installed (default in this repo) + no .sig  -> dev
        mode: verification skipped, manifest still cross-checked.
      - -RequireSignature forces verification: an unsigned release or a
        missing key fails closed.
      - A pinned key + a .sig present -> always verified; a non-verifying
        signature fails closed.
      - A pinned key + NO .sig on the stable/beta channel -> unsigned
        release refused; on the 'dev' channel it is permitted (dev
        releases may be unsigned).
      - A .sig present but no key pinned -> refused (never silently
        trust a signature we cannot verify).

    Versioned, transactional layout (I3) under the app root:
        %LOCALAPPDATA%\Programs\Glyphux\
            versions\<version>\    (glyphuxd.exe, glyphux.exe, VERSION,
                                     launcher\launcher.ps1)
            current                (junction -> versions\<version>;
                                     falls back to state.json 'current'
                                     when junctions are unavailable)
            state.json             (installed_version, current, data_root,
                                     channel)
    Install flow: download -> verify SHA256SUMS (fail-closed) -> extract to
    a STAGING temp dir -> validate the expected files -> stop a running
    daemon (graceful /shutdown, then Stop-Process) -> move staging into
    versions\<version> -> repoint current -> start + health check -> on
    failure, roll current back to the previous version and report.

    -DryRun (or -WhatIf) prints the full plan — release URL, install path,
    checksum step, shortcut, launch — WITHOUT touching the machine, any
    network access, or any download.

    Function-structured for behavior-first testability: dot-source this
    file and call the functions directly (tests/install-*.ps1).
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Low')]
param(
    [switch]$DryRun,
    [switch]$Uninstall,
    [switch]$Repair,
    [switch]$Current,
    [switch]$Quiet,
    [switch]$RemoveData,
    [switch]$RequireSignature,
    [string]$Version = '',
    [string]$Channel = 'stable',
    [int]$Port = 8080
)

# Get-GlyphuxLocalAppData: %LOCALAPPDATA% with a sane fallback (also keeps
# the smoke test hermetic on non-Windows pwsh hosts).
function Get-GlyphuxLocalAppData {
    if ($env:LOCALAPPDATA) { return $env:LOCALAPPDATA }
    return Join-Path $HOME 'AppData\Local'
}

# Write-GlyphuxInfo: progress output, suppressed by -Quiet. The -DryRun plan
# and all error output are never suppressed.
function Write-GlyphuxInfo {
    param([string]$Message)
    if (-not $script:GlyphuxQuiet) { Write-Output $Message }
}

# Get-GlyphuxShortcutDir: %APPDATA%\Microsoft\Windows\Start Menu\Programs
# with a fallback — APPDATA is Windows-only, and the smoke tests run on
# ubuntu-latest too, so the default must never bind a null Path.
function Get-GlyphuxShortcutDir {
    $base = if ($env:APPDATA) { $env:APPDATA } else { Get-GlyphuxLocalAppData }
    return Join-Path $base 'Microsoft\Windows\Start Menu\Programs'
}

# Test-GlyphuxWindows: PS5.1-safe platform probe ($IsWindows is PS Core only).
function Test-GlyphuxWindows {
    return ($env:OS -eq 'Windows_NT') -or ($IsWindows -eq $true)
}

# Get-GlyphuxArchitecture: the PROCESSOR_ARCHITECTURE -> goarch mapping used
# by the artifact contract ("amd64" | "arm64").
function Get-GlyphuxArchitecture {
    $arch = $env:PROCESSOR_ARCHITECTURE
    if ($arch -eq 'ARM64') { return 'arm64' }
    return 'amd64'
}

# Test-GlyphuxVersion: fail-closed validation of a version string BEFORE it
# is interpolated into paths / URLs (C4). 'latest' is a resolution keyword,
# not a literal version; everything else must be a bare or v-prefixed semver
# token (letters, digits, '.', '_', '+', '-'). Anything else — path
# traversal, schemes, spaces, shell metacharacters — is rejected with a
# clear error instead of silently building a bad URL/path.
function Test-GlyphuxVersion {
    [CmdletBinding()]
    param([string]$Version)
    if ($Version -eq 'latest') { return $true }
    if ($Version -match '^[0-9A-Za-z._+-]+$') { return $true }
    throw "invalid version '$Version': versions may contain only [0-9A-Za-z._+-] (use a bare or v-prefixed semver, e.g. '0.2.0' or 'v0.2.0', or 'latest')"
}

# Get-GlyphuxReleaseAsset: resolves the release the installer consumes.
#   -Version 'latest'  -> query the GitHub API for the latest release tag
#   -Version 'vX.Y.Z'  -> pinned, fully offline (no API call)
#   -DryRun            -> the dry-run network contract: with 'latest', print
#     the resolution as a plan step and return the placeholder URL pattern
#     instead of calling the API — zero network in dry mode, ever.
# Asset names use the committed VERSION (no leading "v"); the download path
# uses the tag (v-prefixed) — the contract's exact shape.
function Get-GlyphuxReleaseAsset {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$Arch,
        [string]$ApiBase = 'https://api.github.com',
        [switch]$DryRun
    )
    # C4: reject anything that could escape a URL before it is used.
    Test-GlyphuxVersion -Version $Version | Out-Null
    # G7: no native windows/arm64 build is published today. Never silently
    # construct a dead windows-arm64.zip URL — fall back to windows/amd64
    # with an explicit, written emulation notice (also surfaced in -DryRun).
    $script:GlyphuxArchNotice = ''
    if ($Arch -eq 'arm64') {
        $script:GlyphuxArchNotice = 'no native windows/arm64 build is published; falling back to windows/amd64 (x64 emulation)'
        Write-Warning "glyphux: $($script:GlyphuxArchNotice)"
        $Arch = 'amd64'
    }
    if ($Version -eq 'latest') {
        if ($DryRun) {
            Write-Output 'Resolve latest release via GitHub API'
            # Version stays 'latest' -> placeholder URL pattern below.
        }
        else {
            $rel = Invoke-RestMethod -Uri "$ApiBase/repos/glyphux/glyphux/releases/latest"
            $Version = $rel.tag_name
        }
    }
    $fileVer = $Version -replace '^v', ''
    if ($Version -like 'v*') { $tag = $Version }
    elseif ($Version -eq 'latest') { $tag = 'latest' }
    else { $tag = "v$Version" }
    $base = "https://github.com/glyphux/glyphux/releases/download/$tag"
    $zip = "glyphux-$fileVer-windows-$Arch.zip"
    return [pscustomobject]@{
        Version      = $Version
        ZipName      = $zip
        ZipUrl       = "$base/$zip"
        SumsUrl      = "$base/SHA256SUMS"
        ManifestUrl  = "$base/release-manifest.json"
        SigUrl       = "$base/release-manifest.json.sig"
    }
}

# Test-GlyphuxChecksum: verifies the downloaded zip against the release's
# SHA256SUMS listing. -DryRun prints the step without any download.
function Test-GlyphuxChecksum {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ZipPath,
        [Parameter(Mandatory)][string]$SumsUrl,
        [Parameter(Mandatory)][string]$ZipName,
        [switch]$DryRun
    )
    if ($DryRun) {
        Write-Output "Verify SHA256SUMS: fetch $SumsUrl and compare the sha256 of $ZipName"
        return $true
    }
    $sums = (Invoke-WebRequest -UseBasicParsing -Uri $SumsUrl).Content -split "`n"
    $want = $null
    foreach ($line in $sums) {
        $parts = $line.Trim() -split '\s+'
        if ($parts.Count -ge 2 -and $parts[1] -eq $ZipName) {
            $want = $parts[0]
            break
        }
    }
    if (-not $want) {
        throw "SHA256SUMS does not list $ZipName"
    }
    $got = (Get-FileHash -Algorithm SHA256 -Path $ZipPath).Hash.ToLowerInvariant()
    if ($got -ne $want.ToLowerInvariant()) {
        throw "checksum mismatch for ${ZipName}: want $want, got $got"
    }
    return $true
}

# --- I4 signed release metadata + A3 zip-slip-safe extraction ------------

# Get-GlyphuxKeyPath: the pinned GPG public key used to verify
# release-manifest.json.sig. The repo ships NO key file (see
# keys/README.md); the operator pins the real release public key here at
# release time. With the key absent the default policy is dev mode
# (verification off unless -RequireSignature forces it).
function Get-GlyphuxKeyPath {
    return Join-Path $PSScriptRoot '..\keys\release-pubkey.asc'
}

# Test-GlyphuxSignaturePolicy: decides, from the facts already fetched
# (does a .sig exist? is a public key pinned? is verification forced?),
# whether the signature MUST be verified. Returns $true (verify) or $false
# (skip — documented dev policy). Throws — fail-closed — when the facts add
# up to an untrustworthy release instead of silently skipping:
#   -RequireSignature + no .sig            -> unsigned release not permitted
#   -RequireSignature + no pinned key      -> no pinned public key
#   key pinned + no .sig + stable/beta     -> unsigned release not permitted
#   key pinned + no .sig + dev channel     -> permitted (dev may be unsigned)
#   .sig present but no key pinned         -> refused (never trust a
#                                             signature we cannot verify)
function Test-GlyphuxSignaturePolicy {
    [CmdletBinding()]
    param([bool]$RequireSignature, [bool]$KeyExists, [bool]$SigExists, [string]$Channel)
    if ($RequireSignature) {
        if (-not $SigExists) {
            throw 'unsigned release not permitted: -RequireSignature is set but the release has no release-manifest.json.sig'
        }
        if (-not $KeyExists) {
            throw 'signature verification required but no pinned public key found (expected installer\keys\release-pubkey.asc)'
        }
        return $true
    }
    if ($KeyExists) {
        if ($SigExists) { return $true }
        if ($Channel -eq 'dev') { return $false }  # documented: the dev channel permits unsigned releases
        throw "unsigned release not permitted: a public key is pinned but the release has no release-manifest.json.sig (channel '$Channel' requires a signed manifest)"
    }
    if ($SigExists) {
        throw 'release is signed but no pinned public key is installed to verify it (installer\keys\release-pubkey.asc missing) — refusing to trust a signature we cannot verify'
    }
    return $false  # dev mode: no key, no signature
}

# Test-GlyphuxManifestSignature: verify release-manifest.json.sig against
# the pinned public key with gpg's detached-signature semantics
# (gpg --verify <sig> <manifest>) inside a throwaway keyring holding only
# the pinned key. Fails closed: a missing gpg, an unimportable key, or a
# non-verifying signature all throw clear errors — a signature that was
# requested is never silently skipped. Behavior tests stub this function;
# $script:HarnessRealSigVerify keeps the real one for the S8 gpg round-trip.
function Test-GlyphuxManifestSignature {
    [CmdletBinding()]
    param([string]$ManifestPath, [string]$SigPath, [string]$KeyPath)
    $gpg = Get-Command gpg -ErrorAction SilentlyContinue
    if (-not $gpg) {
        throw 'signature verification failed: gpg is not installed (cannot verify the release manifest signature against the pinned public key)'
    }
    # NB: a throwaway keyring (never the caller's $HOME/.gnupg) is imported
    # into — the pinned key is the ONLY key the verifier trusts.
    $gpgHome = Join-Path ([System.IO.Path]::GetTempPath()) "glyphux-gpg-$PID"
    if (Test-Path $gpgHome) { Remove-Item -Path $gpgHome -Recurse -Force -ErrorAction SilentlyContinue }
    [System.IO.Directory]::CreateDirectory($gpgHome) | Out-Null
    try {
        & $gpg.Source --homedir $gpgHome --batch --import $KeyPath 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "signature verification failed: could not import the pinned public key $KeyPath" }
        & $gpg.Source --homedir $gpgHome --batch --verify $SigPath $ManifestPath 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'signature verification failed: the release manifest signature does not verify against the pinned public key' }
        return $true
    }
    finally {
        Remove-Item -Path $gpgHome -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Compare-GlyphuxManifestSums: cross-check the release manifest's sha256 for
# the target zip against the release's SHA256SUMS listing — one source of
# truth (I4). Also verifies the manifest's version matches the requested
# install version. Throws on any divergence; the install never proceeds on
# an inconsistent release.
function Compare-GlyphuxManifestSums {
    [CmdletBinding()]
    param([string]$ManifestPath, [string]$SumsUrl, [string]$ZipName, [string]$Version = '')
    $manifest = Get-Content -Raw -Path $ManifestPath | ConvertFrom-Json
    if (-not $manifest.platforms) { throw 'release manifest has no platforms list' }
    $entry = $manifest.platforms | Where-Object { $_.zip -eq $ZipName } | Select-Object -First 1
    if (-not $entry) { throw "release manifest does not list $ZipName" }
    $sha = [string]$entry.sha256
    if ($sha.Length -ne 64 -or $sha -notmatch '^[0-9a-fA-F]+$') {
        throw "release manifest has no valid 64-hex sha256 for $ZipName"
    }
    if ($Version -and $manifest.version) {
        $wantVer = "$Version".Trim() -replace '^v', ''
        $manVer = "$($manifest.version)".Trim() -replace '^v', ''
        if ($manVer -ne $wantVer) {
            throw "release manifest version '$manVer' does not match install version '$wantVer'"
        }
    }
    $sums = (Invoke-WebRequest -UseBasicParsing -Uri $SumsUrl).Content -split "`n"
    $want = $null
    foreach ($line in $sums) {
        $parts = $line.Trim() -split '\s+'
        if ($parts.Count -ge 2 -and $parts[1] -eq $ZipName) { $want = $parts[0]; break }
    }
    if (-not $want) { throw "SHA256SUMS does not list $ZipName" }
    if ($sha.ToLowerInvariant() -ne $want.ToLowerInvariant()) {
        throw "release manifest sha256 for $ZipName ($sha) does not match SHA256SUMS ($want) — refusing to install an inconsistent release"
    }
    return $true
}

# Test-GlyphuxZipAgainstManifest: after the manifest has been verified
# (signature per policy) and cross-checked against SHA256SUMS, the ZIP is
# verified against the AUTHENTICATED manifest entry — sha256 AND byte size
# (INST-MED-2). This is the single authoritative source for the artifact:
# SHA256SUMS is fetched exactly once (inside the cross-check), so there is
# no window in which two separate checks could observe different SHA256SUMS
# content (TOCTOU). Throws fail-closed on any divergence.
function Test-GlyphuxZipAgainstManifest {
    [CmdletBinding()]
    param([string]$ZipPath, [string]$ManifestPath, [string]$ZipName)
    $manifest = Get-Content -Raw -Path $ManifestPath | ConvertFrom-Json
    $entry = $manifest.platforms | Where-Object { $_.zip -eq $ZipName } | Select-Object -First 1
    if (-not $entry) { throw "release manifest does not list $ZipName" }
    $want = [string]$entry.sha256
    if ($want.Length -ne 64 -or $want -notmatch '^[0-9a-fA-F]+$') {
        throw "release manifest has no valid 64-hex sha256 for $ZipName"
    }
    $got = (Get-FileHash -Algorithm SHA256 -Path $ZipPath).Hash.ToLowerInvariant()
    if ($got -ne $want.ToLowerInvariant()) {
        throw "checksum mismatch for ${ZipName}: manifest lists sha256 $want, got $got"
    }
    if ($null -ne $entry.size) {
        $actual = (Get-Item -Path $ZipPath).Length
        if ([long]$entry.size -ne $actual) {
            throw "size mismatch for ${ZipName}: manifest lists $($entry.size) bytes, actual $actual — refusing to install"
        }
    }
    return $true
}

# Expand-GlyphuxArchive: zip-slip-safe extraction (A3). Validates EVERY
# entry before writing it — rejects backslash separators, absolute paths,
# drive-letter prefixes, '..' traversal segments, and empty/malformed
# segments — then extracts with System.IO.Compression into $Destination
# only. A single offending entry aborts the whole extraction: nothing is
# ever written outside $Destination.
function Expand-GlyphuxArchive {
    [CmdletBinding()]
    param([string]$ZipPath, [string]$Destination)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (-not (Test-Path $Destination)) {
        New-Item -ItemType Directory -Force -Path $Destination | Out-Null
    }
    $client = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $client.Entries) {
            $name = $entry.FullName
            if ($name -match '\\') {
                throw "zip entry '$name' contains a backslash separator (zip-slip blocked)"
            }
            if ([System.IO.Path]::IsPathRooted($name) -or ($name -match '^[A-Za-z]:')) {
                throw "zip entry '$name' is an absolute path or drive prefix (zip-slip blocked)"
            }
            # INST-LOW-1: segment validation runs BEFORE the directory branch
            # — a crafted '../' dir entry (trailing slash) must be rejected
            # like any other traversal, never silently normalized into a
            # parent-directory creation. The trailing '/' of a legit dir entry
            # is trimmed first so it does not count as an empty segment.
            $isDir = $name.EndsWith('/')
            $trimmed = if ($isDir) { $name.TrimEnd('/') } else { $name }
            $segments = $trimmed -split '/'
            if ($segments -contains '..') {
                throw "zip entry '$name' contains a '..' traversal segment (zip-slip blocked)"
            }
            if ($segments -contains '') {
                throw "zip entry '$name' has an empty path segment (malformed; zip-slip blocked)"
            }
            if ($isDir) {
                [System.IO.Directory]::CreateDirectory([System.IO.Path]::Combine($Destination, $trimmed)) | Out-Null
                continue
            }
            $target = [System.IO.Path]::GetFullPath((Join-Path $Destination $name))
            $destRoot = [System.IO.Path]::GetFullPath((Join-Path $Destination '.'))
            if (-not $target.StartsWith($destRoot + [System.IO.Path]::DirectorySeparatorChar)) {
                throw "zip entry '$name' escapes the destination directory (zip-slip blocked)"
            }
            $dir = [System.IO.Path]::GetDirectoryName($target)
            if ($dir -and -not (Test-Path $dir)) { [System.IO.Directory]::CreateDirectory($dir) | Out-Null }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
        }
    }
    finally {
        $client.Dispose()
    }
}

# Get-GlyphuxZipEntryHash: sha256 of one zip entry, hashed from the entry
# stream (no temp file materialized).
function Get-GlyphuxZipEntryHash {
    [CmdletBinding()]
    param([string]$ZipPath, [string]$EntryName)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $client = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $entry = $client.Entries | Where-Object { $_.FullName -eq $EntryName } | Select-Object -First 1
        if (-not $entry) { throw "zip $ZipPath has no entry '$EntryName'" }
        $stream = $entry.Open()
        try {
            $sha = [System.Security.Cryptography.SHA256]::Create()
            $bytes = $sha.ComputeHash($stream)
            return ([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
        }
        finally { $stream.Dispose() }
    }
    finally { $client.Dispose() }
}

# --- I3: versioned layout helpers -----------------------------------------

# Get-GlyphuxVersionsRoot: versions/ dir under the app root.
function Get-GlyphuxVersionsRoot {
    param([string]$InstallRoot)
    return Join-Path $InstallRoot 'versions'
}

# Get-GlyphuxVersionDir: versions/<version> under the app root.
function Get-GlyphuxVersionDir {
    param([string]$InstallRoot, [string]$Version)
    return Join-Path (Get-GlyphuxVersionsRoot -InstallRoot $InstallRoot) $Version
}

# Get-GlyphuxCurrentLink: the 'current' junction path under the app root.
function Get-GlyphuxCurrentLink {
    param([string]$InstallRoot)
    return Join-Path $InstallRoot 'current'
}

# Get-GlyphuxStatePath: state.json under the app root.
function Get-GlyphuxStatePath {
    param([string]$InstallRoot)
    return Join-Path $InstallRoot 'state.json'
}

# Get-GlyphuxCurrentJsonPath: the current.json pointer file — the literal
# fallback pointer (I3) used when directory junctions are unavailable.
function Get-GlyphuxCurrentJsonPath {
    param([string]$InstallRoot)
    return Join-Path $InstallRoot 'current.json'
}

# Read-GlyphuxState: parse state.json. Returns $null when absent/broken.
function Read-GlyphuxState {
    param([string]$InstallRoot)
    $p = Get-GlyphuxStatePath -InstallRoot $InstallRoot
    if (-not (Test-Path $p)) { return $null }
    try { return (Get-Content -Raw -Path $p | ConvertFrom-Json) } catch { return $null }
}

# Get-GlyphuxCurrentVersion: the currently active version — from state.json
# (authoritative, survives junction loss) or the junction's target name.
function Get-GlyphuxCurrentVersion {
    param([string]$InstallRoot)
    $state = Read-GlyphuxState -InstallRoot $InstallRoot
    if ($state -and $state.installed_version) { return [string]$state.installed_version }
    $curJson = Get-GlyphuxCurrentJsonPath -InstallRoot $InstallRoot
    if (Test-Path $curJson) {
        try {
            $j = Get-Content -Raw -Path $curJson | ConvertFrom-Json
            if ($j.current) { return [string]$j.current }
        } catch { }
    }
    $current = Get-GlyphuxCurrentLink -InstallRoot $InstallRoot
    if (Test-Path $current) {
        try {
            $item = Get-Item $current
            if ($item.Target) { return [System.IO.Path]::GetFileName($item.Target) }
            return [System.IO.Path]::GetFileName($current)
        } catch { }
    }
    return ''
}

# Remove-GlyphuxCurrentLink: delete the 'current' pointer WITHOUT ever
# recursing through it. A junction/reparse point is deleted as the link
# itself (never its target); only a plain directory falls back to
# Remove-Item -Recurse. This guarantees the version payloads under
# versions\ are never touched through the link on any filesystem.
function Remove-GlyphuxCurrentLink {
    [CmdletBinding()]
    param([string]$InstallRoot)
    $current = Get-GlyphuxCurrentLink -InstallRoot $InstallRoot
    if (-not (Test-Path $current)) { return }
    $item = Get-Item -Force -Path $current -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        # Reparse point (junction): delete the link only.
        try { $item.Delete(); return } catch { }
        try { [System.IO.Directory]::Delete($current, $false); return } catch { }
    }
    Remove-Item -Path $current -Recurse -Force -ErrorAction SilentlyContinue
}

# Set-GlyphuxCurrentVersion: repoint 'current' at versions/<Version>.
# Prefers a real junction; when junctions are unavailable (non-Windows FS,
# permissions), records the version in state.json which the launcher and
# uninstall read as the fallback. Never deletes the version payloads.
function Set-GlyphuxCurrentVersion {
    [CmdletBinding()]
    param([string]$InstallRoot, [string]$Version, [switch]$DryRun)
    $current = Get-GlyphuxCurrentLink -InstallRoot $InstallRoot
    $versionDir = Get-GlyphuxVersionDir -InstallRoot $InstallRoot -Version $Version
    $junctionCreated = $false
    if ($DryRun) {
        Write-Output "Repoint current -> versions\$Version (junction, fallback state.json)"
        return $junctionCreated
    }
    if (Test-Path $current) {
        # Remove the old link only (never its target).
        Remove-GlyphuxCurrentLink -InstallRoot $InstallRoot
    }
    if (-not (Test-Path $versionDir)) { throw "Set-GlyphuxCurrentVersion: version dir $versionDir does not exist" }
    try {
        New-Item -ItemType Junction -Path $current -Target $versionDir -ErrorAction Stop | Out-Null
        $junctionCreated = $true
    }
    catch {
        # Junction unavailable — current.json is the fallback pointer.
    }
    # The pointer file is always written so the launcher/uninstall can find
    # the active version even if the junction is later lost.
    Set-Content -Path (Get-GlyphuxCurrentJsonPath -InstallRoot $InstallRoot) -Value (@{ current = $Version } | ConvertTo-Json) -Encoding utf8
    return $junctionCreated
}

# Write-GlyphuxState: persist the install record (installed_version,
# current, data_root, channel) to state.json.
function Write-GlyphuxState {
    [CmdletBinding()]
    param([string]$InstallRoot, [string]$Version, [string]$DataDir, [string]$Channel = 'stable', [switch]$DryRun)
    $p = Get-GlyphuxStatePath -InstallRoot $InstallRoot
    if ($DryRun) {
        Write-Output "Write state: $p (installed_version=$Version, data_root=$DataDir, channel=$Channel)"
        return
    }
    $state = @{
        installed_version = $Version
        current           = $Version
        install_root      = $InstallRoot
        data_root         = $DataDir
        channel           = $Channel
    }
    [System.IO.Directory]::CreateDirectory($InstallRoot) | Out-Null
    Set-Content -Path $p -Value ($state | ConvertTo-Json) -Encoding utf8
}

# Test-GlyphuxStagedInstall: fail-fast validation that the staged artifact
# set carries the expected contract files (binaries + VERSION).
function Test-GlyphuxStagedInstall {
    [CmdletBinding()]
    param([string]$StagingDir, [string]$Version = '')
    $required = @('glyphux.exe', 'glyphuxd.exe', 'VERSION')
    foreach ($f in $required) {
        if (-not (Test-Path (Join-Path $StagingDir $f))) {
            throw "staged install missing expected file $f (artifact contract violation)"
        }
    }
    if ($Version) {
        $verFile = Join-Path $StagingDir 'VERSION'
        $staged = (Get-Content -Raw -Path $verFile).Trim()
        if ($staged -ne $Version -and $staged -ne ($Version -replace '^v', '')) {
            throw "staged VERSION '$staged' does not match install version '$Version'"
        }
    }
    return $true
}

# Get-GlyphuxHealthUrl: the stable health probe URL.
function Get-GlyphuxHealthUrl {
    [CmdletBinding()]
    param([int]$Port, [string]$HealthPath = '/healthz')
    return "http://localhost:$Port$HealthPath"
}

# Test-GlyphuxHealth: one HTTP health probe.
function Test-GlyphuxHealth {
    [CmdletBinding()]
    param([string]$Url, [int]$TimeoutSec = 2)
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri $Url -TimeoutSec $TimeoutSec
        return ($r.StatusCode -ge 200 -and $r.StatusCode -lt 300)
    }
    catch {
        return $false
    }
}

# Wait-GlyphuxHealthy: bounded poll for daemon health.
function Wait-GlyphuxHealthy {
    [CmdletBinding()]
    param([string]$Url, [int]$TimeoutSec = 30, [int]$IntervalMs = 500)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-GlyphuxHealth -Url $Url) { return $true }
        Start-Sleep -Milliseconds $IntervalMs
    }
    return $false
}

# Stop-GlyphuxDaemon: stop a running daemon BEFORE swapping binaries
# (Windows file locks break in-place upgrades). Graceful /shutdown first,
# then a Stop-Process fallback. Never requires admin.
function Stop-GlyphuxDaemon {
    [CmdletBinding()]
    param([int]$Port = 8080, [switch]$DryRun)
    if ($DryRun) {
        Write-Output 'Stop: graceful /shutdown then Stop-Process glyphuxd (if running) before swapping binaries'
        return
    }
    try {
        Invoke-WebRequest -UseBasicParsing -Uri "http://localhost:$Port/shutdown" -Method Post -TimeoutSec 3 -ErrorAction SilentlyContinue | Out-Null
    }
    catch { }
    Start-Sleep -Milliseconds 500
    Get-Process glyphuxd -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

# Start-GlyphuxDaemon: spawn the daemon hidden with GLYPHUX_DATA_DIR set
# (restored afterwards — G8 data-dir propagation). The health-check spawn's
# stdout/stderr go to logs under the data dir (L1b) so the "logs under
# $DataDir" failure message is truthful.
function Start-GlyphuxDaemon {
    [CmdletBinding()]
    param([string]$Path, [string]$DataDir = '')
    $workDir = Split-Path -Parent $Path
    $logs = Join-Path $DataDir 'logs'
    try { [System.IO.Directory]::CreateDirectory($logs) | Out-Null } catch { }
    $outLog = Join-Path $logs 'glyphuxd-install.out.log'
    $errLog = Join-Path $logs 'glyphuxd-install.err.log'
    $old = $env:GLYPHUX_DATA_DIR
    $env:GLYPHUX_DATA_DIR = $DataDir
    try {
        $p = Start-Process -FilePath $Path -WorkingDirectory $workDir -WindowStyle Hidden -PassThru -RedirectStandardOutput $outLog -RedirectStandardError $errLog
        return $p
    }
    finally {
        if ($null -eq $old) { Remove-Item Env:\GLYPHUX_DATA_DIR -ErrorAction SilentlyContinue } else { $env:GLYPHUX_DATA_DIR = $old }
    }
}

# New-GlyphuxShortcut: Start Menu entry that launches the LAUNCHER (which
# starts glyphuxd with the data dir and opens the browser). The shortcut
# target is powershell.exe (or pwsh when present) running the launcher
# script inside the installed version; WorkingDirectory is the install root.
function New-GlyphuxShortcut {
    [CmdletBinding()]
    param([string]$ShortcutDir, [string]$InstallRoot, [string]$Version, [switch]$DryRun)
    $lnk = Join-Path $ShortcutDir 'Glyphux.lnk'
    $launcher = Join-Path (Get-GlyphuxVersionDir -InstallRoot $InstallRoot -Version $Version) 'launcher\launcher.ps1'
    $shell = Get-Command pwsh -ErrorAction SilentlyContinue
    $hostExe = if ($shell) { $shell.Source } else { 'powershell.exe' }
    $launchArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$launcher`""
    if ($DryRun) {
        Write-Output "Start Menu shortcut: $lnk -> $hostExe $launchArgs"
        return
    }
    if (-not (Test-GlyphuxWindows)) { return }  # no COM on non-Windows; launcher stays reachable via CLI
    try {
        New-Item -ItemType Directory -Force -Path $ShortcutDir | Out-Null
        $ws = New-Object -ComObject WScript.Shell
        $sc = $ws.CreateShortcut($lnk)
        $sc.TargetPath = $hostExe
        $sc.Arguments = $launchArgs
        $sc.WorkingDirectory = (Get-GlyphuxVersionDir -InstallRoot $InstallRoot -Version $Version)
        $sc.Save()
    }
    catch {
        Write-Warning "could not create Start Menu shortcut: $($_.Exception.Message)"
    }
}

# Invoke-GlyphuxInstall: download -> verify -> stage -> validate -> stop
# daemon -> versioned swap -> repoint current -> state -> health check (with
# rollback) -> shortcut -> launch. -DryRun prints the plan and returns
# without touching anything.
function Invoke-GlyphuxInstall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ZipUrl,
        [Parameter(Mandatory)][string]$SumsUrl,
        [Parameter(Mandatory)][string]$ZipName,
        [string]$Version = 'unknown',
        [string]$InstallRoot = (Join-Path (Get-GlyphuxLocalAppData) 'Programs\Glyphux'),
        [string]$DataDir = (Join-Path (Get-GlyphuxLocalAppData) 'Glyphux'),
        [string]$ShortcutDir = (Get-GlyphuxShortcutDir),
        [string]$Channel = 'stable',
        [int]$Port = 8080,
        [int]$HealthTimeoutSec = 30,
        [string]$ManifestUrl = '',
        [string]$SigUrl = '',
        [string]$KeyPath = (Get-GlyphuxKeyPath),
        [switch]$RequireSignature,
        [switch]$DryRun
    )
    # C4: reject anything that could escape a path/URL before it is used.
    Test-GlyphuxVersion -Version $Version | Out-Null
    $versionDir = Get-GlyphuxVersionDir -InstallRoot $InstallRoot -Version $Version

    if ($DryRun) {
        Write-Output '[DRY RUN] Plan (nothing was downloaded, written, or launched):'
        Write-Output "Release: $ZipUrl"
        Write-Output "Integrity: fetch release-manifest.json; verify its signature (when a .sig and the pinned key are present, or -RequireSignature forces it), cross-check manifest sha256 vs SHA256SUMS"
        Write-Output "Checksum: verify sha256 of $ZipName against $SumsUrl (SHA256SUMS)"
        Write-Output "Install to: $InstallRoot (versioned layout: versions\$Version + current)"
        Write-Output "Data in: $DataDir"
        Write-Output "Start Menu shortcut: $(Join-Path $ShortcutDir 'Glyphux.lnk') -> launcher (powershell -File $versionDir\launcher\launcher.ps1)"
        Write-Output "Launch: launcher starts glyphuxd hidden with GLYPHUX_DATA_DIR=$DataDir, polls health, opens browser"
        return
    }

    # L1c: $tmp, $staging and $integrityDir are cleaned up on EVERY path
    # (success or failure) — a failed checksum/signature/validation/health
    # check must not leak downloads, extracted files, or manifest/sig files.
    $tmp = $null
    $staging = $null
    $backupDir = $null
    $integrityDir = $null
    try {
        # 1. Download the archive to a temp path.
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) $ZipName
        Write-GlyphuxInfo "Downloading $ZipUrl"
        Invoke-WebRequest -UseBasicParsing -Uri $ZipUrl -OutFile $tmp

        # 2. Release integrity (I4): fetch the signed release manifest BEFORE
        #    trusting SHA256SUMS; verify its signature per policy; cross-check
        #    its sha256 against SHA256SUMS; then verify the ZIP against the
        #    AUTHENTICATED manifest entry (sha256 + size) — the single
        #    authoritative source (INST-MED-2). Any failure here aborts
        #    BEFORE extraction — an unsigned/unverifiable/inconsistent
        #    release never reaches staging or the live layout.
        if ($ManifestUrl) {
            $integrityDir = Join-Path ([System.IO.Path]::GetTempPath()) "glyphux-integrity-$PID"
            [System.IO.Directory]::CreateDirectory($integrityDir) | Out-Null
            $manifestPath = Join-Path $integrityDir 'release-manifest.json'
            $sigPath = Join-Path $integrityDir 'release-manifest.json.sig'
            try {
                # The signature covers the EXACT manifest bytes — write them
                # verbatim (no Set-Content newline mangling, no BOM) so the
                # .sig verifies against the same bytes the release signed.
                [System.IO.File]::WriteAllText($manifestPath, [string]((Invoke-WebRequest -UseBasicParsing -Uri $ManifestUrl).Content), (New-Object System.Text.UTF8Encoding($false)))
            }
            catch {
                throw "failed to fetch release manifest from ${ManifestUrl}: $($_.Exception.Message)"
            }
            $sigExists = $false
            try {
                [System.IO.File]::WriteAllText($sigPath, [string]((Invoke-WebRequest -UseBasicParsing -Uri $SigUrl).Content), (New-Object System.Text.UTF8Encoding($false)))
                $sigExists = $true
            }
            catch {
                # INST-LOW-2 honesty: a genuine HTTP 404/410 means "this
                # release has no .sig" -> the signature policy decides
                # (unsigned). ANY other failure (DNS, connection refused,
                # timeout, 5xx) is a transport/server problem and must NOT
                # be misread as "unsigned" — a suppressed sig could be an
                # active MITM.
                $sigStatus = 0
                try { $sigStatus = [int]$_.Exception.Response.StatusCode } catch { $sigStatus = 0 }
                if ($sigStatus -ne 404 -and $sigStatus -ne 410) {
                    throw "failed to fetch release signature from ${SigUrl}: $($_.Exception.Message)"
                }
            }
            $keyExists = [bool](Test-Path $KeyPath)
            if (Test-GlyphuxSignaturePolicy -RequireSignature:$RequireSignature -KeyExists $keyExists -SigExists $sigExists -Channel $Channel) {
                Test-GlyphuxManifestSignature -ManifestPath $manifestPath -SigPath $sigPath -KeyPath $KeyPath
                Write-GlyphuxInfo 'Verified release-manifest.json signature against the pinned public key'
            }
            Compare-GlyphuxManifestSums -ManifestPath $manifestPath -SumsUrl $SumsUrl -ZipName $ZipName -Version $Version
            Write-GlyphuxInfo 'Cross-checked release manifest sha256 against SHA256SUMS'
            # INST-MED-2: the ZIP is verified against the AUTHENTICATED
            # manifest entry — sha256 AND size. SHA256SUMS was fetched exactly
            # once (the cross-check above), so there is no TOCTOU window
            # between two separate SHA256SUMS fetches.
            Test-GlyphuxZipAgainstManifest -ZipPath $tmp -ManifestPath $manifestPath -ZipName $ZipName
            Write-GlyphuxInfo 'Verified zip sha256 and size against the release manifest'
        }
        else {
            # No manifest in scope (direct/legacy callers): verify the zip
            # against the release SHA256SUMS as before.
            Test-GlyphuxChecksum -ZipPath $tmp -SumsUrl $SumsUrl -ZipName $ZipName
        }

        # 3. Extract into a STAGING temp dir — never write into the live layout
        #    in place (an interrupted in-place extract would corrupt it). A3:
        #    zip-slip-safe extraction validates every entry (no '..', absolute
        #    paths, drive prefixes, or backslash separators).
        $staging = Join-Path ([System.IO.Path]::GetTempPath()) "glyphux-stage-$PID"
        if (Test-Path $staging) { Remove-Item -Path $staging -Recurse -Force -ErrorAction SilentlyContinue }
        Expand-GlyphuxArchive -ZipPath $tmp -Destination $staging

        # 4. Validate the staged artifact set BEFORE touching the live layout.
        Test-GlyphuxStagedInstall -StagingDir $staging -Version $Version | Out-Null

        # 4b. A3: the extracted glyphuxd.exe must hash-match its zip entry
        #     (extraction is faithful; nothing tampered in transit).
        $exeEntryHash = Get-GlyphuxZipEntryHash -ZipPath $tmp -EntryName 'glyphuxd.exe'
        $exeFileHash = (Get-FileHash -Algorithm SHA256 -Path (Join-Path $staging 'glyphuxd.exe')).Hash.ToLowerInvariant()
        if ($exeFileHash -ne $exeEntryHash.ToLowerInvariant()) {
            throw "extracted glyphuxd.exe sha256 ($exeFileHash) does not match its zip entry ($exeEntryHash) — extraction integrity check failed"
        }

        # 5. Stop a running daemon BEFORE swapping binaries (Windows file locks).
        $prev = Get-GlyphuxCurrentVersion -InstallRoot $InstallRoot
        if ($prev -and $prev -ne $Version) {
            Write-GlyphuxInfo "switching glyphux $prev -> $Version (previous version kept under versions\$prev)"
        }
        Stop-GlyphuxDaemon -Port $Port

        # 6. Move staging into versions/<Version>.
        #
        #    F3: a same-version (repair) install must NEVER destroy the good
        #    payload in place — if versions/<Version> already exists, back it
        #    up first so a failed health check can restore the previous GOOD
        #    payload. The backup is removed again once the install succeeds.
        $versionDirExisted = Test-Path $versionDir
        if ($versionDirExisted) {
            $backupDir = "$versionDir.bak-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss'))"
            Move-Item -Path $versionDir -Destination $backupDir -Force
        }
        [System.IO.Directory]::CreateDirectory($versionDir) | Out-Null
        Get-ChildItem -Path $staging -Force | Copy-Item -Destination $versionDir -Recurse -Force

        #    Carry the launcher script with the versioned payload.
        $launcherSrc = Join-Path $PSScriptRoot '..\launcher\launcher.ps1'
        if (Test-Path $launcherSrc) {
            [System.IO.Directory]::CreateDirectory((Join-Path $versionDir 'launcher')) | Out-Null
            Copy-Item -Path $launcherSrc -Destination (Join-Path $versionDir 'launcher\launcher.ps1') -Force
        }

        # 7. Repoint current -> versions/<Version> (junction, fallback state.json).
        Set-GlyphuxCurrentVersion -InstallRoot $InstallRoot -Version $Version

        # 8. Persist the install record and create the data dir.
        Write-GlyphuxState -InstallRoot $InstallRoot -Version $Version -DataDir $DataDir -Channel $Channel
        [System.IO.Directory]::CreateDirectory($DataDir) | Out-Null

        # 9. Health check AFTER the swap — roll back to the previous version
        #    if the freshly-installed daemon fails to come up.
        $healthy = $false
        $binary = Join-Path $versionDir 'glyphuxd.exe'
        try {
            Start-GlyphuxDaemon -Path $binary -DataDir $DataDir | Out-Null
            $healthy = Wait-GlyphuxHealthy -Url (Get-GlyphuxHealthUrl -Port $Port) -TimeoutSec $HealthTimeoutSec
        }
        catch {
            $healthy = $false
        }
        if (-not $healthy) {
            # C2: never leave a half-started daemon behind.
            Stop-GlyphuxDaemon -Port $Port
            if ($prev) {
                # F3: restore the backed-up GOOD payload when we overwrote it.
                if ($backupDir -and (Test-Path $backupDir)) {
                    Remove-Item -Path $versionDir -Recurse -Force -ErrorAction SilentlyContinue
                    Move-Item -Path $backupDir -Destination $versionDir -Force
                }
                Set-GlyphuxCurrentVersion -InstallRoot $InstallRoot -Version $prev
                Write-GlyphuxState -InstallRoot $InstallRoot -Version $prev -DataDir $DataDir -Channel $Channel
                # C2: bring the previous version's daemon back up.
                $prevBinary = Join-Path (Get-GlyphuxVersionDir -InstallRoot $InstallRoot -Version $prev) 'glyphuxd.exe'
                if (Test-Path $prevBinary) {
                    Start-GlyphuxDaemon -Path $prevBinary -DataDir $DataDir | Out-Null
                }
                throw "glyphux $Version install failed its health check after the swap; rolled back to previous version '$prev'. Logs and data under $DataDir"
            }
            # F2: fresh-install failure — reset the pointers FIRST (a dangling
            # 'current' junction must not survive pointing at a removed dir),
            # then remove the broken payload so NO version is marked current
            # (no fake rollback).
            Remove-GlyphuxCurrentLink -InstallRoot $InstallRoot
            Remove-Item -Path (Get-GlyphuxStatePath -InstallRoot $InstallRoot) -Force -ErrorAction SilentlyContinue
            Remove-Item -Path (Get-GlyphuxCurrentJsonPath -InstallRoot $InstallRoot) -Force -ErrorAction SilentlyContinue
            Remove-Item -Path $versionDir -Recurse -Force -ErrorAction SilentlyContinue
            if ($backupDir -and (Test-Path $backupDir)) { Remove-Item -Path $backupDir -Recurse -Force -ErrorAction SilentlyContinue }
            throw "glyphux $Version install failed its health check; there is no previous version to roll back to — the failed install was removed and no version is marked current. Logs and data under $DataDir"
        }

        # 10. Start Menu shortcut -> launcher.
        New-GlyphuxShortcut -ShortcutDir $ShortcutDir -InstallRoot $InstallRoot -Version $Version

        # 11. F3: on success the backup of the previous good payload is gone.
        if ($backupDir -and (Test-Path $backupDir)) {
            Remove-Item -Path $backupDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        Write-GlyphuxInfo "Installed glyphux $Version to $InstallRoot (data in $DataDir)"
    }
    finally {
        # L1c / F3 fail-safe: if an exception interrupted the install AFTER
        # a same-version backup was taken (mid-copy, repoint, state write...),
        # put the OLD good payload back and remove the partial new dir so no
        # stray .bak-* survives and the previous payload stays intact. On the
        # handled paths (health rollback / fresh-fail / success) the backup is
        # already restored or deleted, so this is a no-op.
        if ($backupDir -and (Test-Path $backupDir)) {
            Remove-Item -Path $versionDir -Recurse -Force -ErrorAction SilentlyContinue
            Move-Item -Path $backupDir -Destination $versionDir -Force -ErrorAction SilentlyContinue
        }
        if ($tmp -and (Test-Path $tmp)) { Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue }
        if ($staging -and (Test-Path $staging)) { Remove-Item -Path $staging -Recurse -Force -ErrorAction SilentlyContinue }
        if ($integrityDir -and (Test-Path $integrityDir)) { Remove-Item -Path $integrityDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# Uninstall-Glyphux: removes the app (and the Start Menu shortcut). Data is
# preserved by default; -RemoveData also deletes the data dir.
function Uninstall-Glyphux {
    [CmdletBinding()]
    param(
        [string]$InstallRoot = (Join-Path (Get-GlyphuxLocalAppData) 'Programs\Glyphux'),
        [string]$DataDir = (Join-Path (Get-GlyphuxLocalAppData) 'Glyphux'),
        [string]$ShortcutDir = (Get-GlyphuxShortcutDir),
        [switch]$RemoveData,
        [switch]$DryRun
    )
    $lnk = Join-Path $ShortcutDir 'Glyphux.lnk'
    if ($DryRun) {
        Write-Output '[DRY RUN] Uninstall plan (nothing was removed):'
        Write-Output "Remove app: $InstallRoot"
        Write-Output "Remove shortcut: $lnk"
        if ($RemoveData) { Write-Output "Remove data: $DataDir" } else { Write-Output "Preserve data: $DataDir (default)" }
        return
    }
    Stop-GlyphuxDaemon
    if (Test-Path $lnk) { Remove-Item -Path $lnk -Force -ErrorAction SilentlyContinue }
    # Remove the 'current' link only, never the version payloads through it.
    Remove-GlyphuxCurrentLink -InstallRoot $InstallRoot
    if (Test-Path $InstallRoot) { Remove-Item -Path $InstallRoot -Recurse -Force -ErrorAction SilentlyContinue }
    if ($RemoveData -and (Test-Path $DataDir)) { Remove-Item -Path $DataDir -Recurse -Force -ErrorAction SilentlyContinue }
    if ($RemoveData) {
        Write-GlyphuxInfo "Uninstalled glyphux (app and data removed; data dir was $DataDir)"
    }
    else {
        Write-GlyphuxInfo "Uninstalled glyphux (data preserved at $DataDir)"
    }
}

# Invoke-GlyphuxMain: orchestrates the script's command surface.
#   plain            -> install (pinned -Version, else GLYPHUX_VERSION, else
#                       'latest')
#   -Repair          -> reinstall the current (or -Version) release
#   -Uninstall       -> remove the app (data preserved unless -RemoveData)
#   -Current         -> print the installed version from state, then exit
#   -DryRun/-Quiet   -> plan-only output / suppress progress chatter
function Invoke-GlyphuxMain {
    [CmdletBinding()]
    param(
        [switch]$DryRun,
        [switch]$Uninstall,
        [switch]$Repair,
        [switch]$Current,
        [switch]$Quiet,
        [switch]$RemoveData,
        [switch]$RequireSignature,
        [string]$Version = '',
        [string]$Channel = 'stable',
        [int]$Port = 8080
    )
    $script:GlyphuxQuiet = [bool]$Quiet
    $dry = $DryRun -or $WhatIfPreference
    $installRoot = Join-Path (Get-GlyphuxLocalAppData) 'Programs\Glyphux'
    $dataDir = Join-Path (Get-GlyphuxLocalAppData) 'Glyphux'

    if ($Current) {
        $st = Read-GlyphuxState -InstallRoot $installRoot
        if (-not $st -or -not $st.installed_version) { Write-Output 'not installed'; return }
        Write-Output $st.installed_version
        return
    }
    if ($Uninstall) {
        Uninstall-Glyphux -InstallRoot $installRoot -DataDir $dataDir -RemoveData:$RemoveData -DryRun:$dry
        return
    }
    $target = $Version
    if ($Repair -and -not $target) {
        $st = Read-GlyphuxState -InstallRoot $installRoot
        if (-not $st -or -not $st.installed_version) { throw 'nothing installed to repair - run without -Repair to install' }
        $target = $st.installed_version
    }
    if (-not $target) {
        $target = if ($env:GLYPHUX_VERSION) { $env:GLYPHUX_VERSION } else { 'latest' }
    }
    $asset = Get-GlyphuxReleaseAsset -Version $target -Arch (Get-GlyphuxArchitecture) -DryRun:$dry
    Invoke-GlyphuxInstall -ZipUrl $asset.ZipUrl -SumsUrl $asset.SumsUrl -ZipName $asset.ZipName `
        -ManifestUrl $asset.ManifestUrl -SigUrl $asset.SigUrl -RequireSignature:$RequireSignature `
        -Version $asset.Version -InstallRoot $installRoot -DataDir $dataDir -Channel $Channel -Port $Port -DryRun:$dry
}

# Main flow — runs only when executed as a script (dot-sourcing imports the
# functions for tests without installing anything). Errors surface as one
# clear user-facing message; success behavior is unchanged.
if ($MyInvocation.InvocationName -ne '.') {
    try {
        Invoke-GlyphuxMain -DryRun:$DryRun -Uninstall:$Uninstall -Repair:$Repair -Current:$Current -Quiet:$Quiet -RemoveData:$RemoveData -RequireSignature:$RequireSignature -Version $Version -Channel $Channel -Port $Port
    }
    catch {
        # S10: verification/checksum/manifest errors propagate with their
        # REAL message (the prefix only adds context — it never re-labels a
        # signature/checksum/manifest failure as a connectivity problem).
        throw "glyphux: $($_.Exception.Message)"
    }
}
