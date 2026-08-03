<#
.SYNOPSIS
    Behavior-first tests for SPEC A3 (zip-slip hardening) on
    windows/install.ps1's Expand-GlyphuxArchive: every zip entry is
    validated (no absolute paths, no drive prefixes, no '..' traversal, no
    backslash separators) before extraction; a crafted evil zip fails closed
    and writes NOTHING outside the staging dir; a benign zip extracts fine
    and the extracted glyphuxd.exe hash matches its zip entry. Also drives
    the FULL install flow with an evil zip to prove fail-closed before the
    live layout is touched.

    Run: pwsh -NoProfile -File tests/install-zip-slip.ps1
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

# New-EvilZip: build a zip containing a single crafted entry (name can
# contain backslashes, '..', absolute paths, drive prefixes...).
function New-EvilZip {
    param([string]$Path, [string]$EntryName, [string]$Content = 'evil')
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (Test-Path $Path) { Remove-Item $Path -Force }
    $fs = [System.IO.File]::Create($Path)
    $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
    $entry = $zip.CreateEntry($EntryName)
    $w = New-Object System.IO.StreamWriter($entry.Open())
    $w.Write($Content)
    $w.Close()
    $zip.Dispose()
    $fs.Close()
}

# New-EvilDirZip: a zip containing a single crafted DIRECTORY entry (name
# ending '/'); the dir branch must still validate its segments (INST-LOW-1).
function New-EvilDirZip {
    param([string]$Path, [string]$DirName)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (Test-Path $Path) { Remove-Item $Path -Force }
    $fs = [System.IO.File]::Create($Path)
    $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
    $null = $zip.CreateEntry($DirName)
    $zip.Dispose()
    $fs.Close()
}

$work = Join-Path $script:HarnessWork 'zip-slip'
[System.IO.Directory]::CreateDirectory($work) | Out-Null

# A sentinel OUTSIDE every staging dir that an escape must never touch.
$sentinelRoot = Join-Path $script:HarnessWork 'outside'
[System.IO.Directory]::CreateDirectory($sentinelRoot) | Out-Null
$sentinel = Join-Path $sentinelRoot 'must-not-exist.txt'

try {
    # === Case 1: '..' traversal segments are rejected, nothing escapes ===
    Write-Host ''
    Write-Host '=== A3 Case 1: a zip with a .. traversal entry fails closed ==='
    $evil = Join-Path $work 'traversal.zip'
    New-EvilZip -Path $evil -EntryName '..\..\evil.exe'
    $dest = Join-Path $work 'stage1'
    $caught = $null
    try { Expand-GlyphuxArchive -ZipPath $evil -Destination $dest } catch { $caught = $_ }
    Write-Case -Given 'a zip whose entry is "..\..\evil.exe"' `
               -When   'Expand-GlyphuxArchive runs into a staging dir' `
               -Then   'extraction throws (zip-slip blocked) and no file escapes the staging dir' `
               -Pass   (($null -ne $caught) -and (-not (Test-Path $sentinel)) -and (-not (Test-Path (Join-Path $dest 'evil.exe')))) `
               -Detail "threw=$(if ($caught) { $true } else { $false }) sentinel=$(Test-Path $sentinel)"
    Write-Case -Given 'a traversal entry' `
               -When   'the extractor rejects it' `
               -Then   "the error names the offending entry" `
               -Pass   ($caught -and ($caught.Exception.Message -like '*evil.exe*')) `
               -Detail "message: $(if ($caught) { $caught.Exception.Message } else { 'n/a' })"

    # === Case 2: forward-slash '..' traversal (a/../../evil) is rejected ===
    Write-Host ''
    Write-Host '=== A3 Case 2: forward-slash .. traversal (a/../../evil) is rejected ==='
    $evil2 = Join-Path $work 'traversal2.zip'
    New-EvilZip -Path $evil2 -EntryName 'a/../../evil.exe'
    $caught = $null
    try { Expand-GlyphuxArchive -ZipPath $evil2 -Destination (Join-Path $work 'stage2') } catch { $caught = $_ }
    Write-Case -Given 'a zip whose entry is "a/../../evil.exe"' `
               -When   'Expand-GlyphuxArchive runs' `
               -Then   'extraction throws and nothing is written outside' `
               -Pass   (($null -ne $caught) -and (-not (Test-Path $sentinel))) `
               -Detail "threw=$(if ($caught) { $true } else { $false }) sentinel=$(Test-Path $sentinel)"

    # === Case 3: an absolute POSIX path entry is rejected ===
    Write-Host ''
    Write-Host '=== A3 Case 3: an absolute-path entry (/tmp/evil) is rejected ==='
    $evil3 = Join-Path $work 'abs.zip'
    New-EvilZip -Path $evil3 -EntryName '/tmp/evil.exe'
    $caught = $null
    try { Expand-GlyphuxArchive -ZipPath $evil3 -Destination (Join-Path $work 'stage3') } catch { $caught = $_ }
    Write-Case -Given 'a zip whose entry is an absolute POSIX path (/tmp/evil.exe)' `
               -When   'Expand-GlyphuxArchive runs' `
               -Then   'extraction throws (absolute path blocked)' `
               -Pass   ($null -ne $caught) `
               -Detail "threw=$(if ($caught) { $true } else { $false })"

    # === Case 4: a drive-letter entry (C:\evil / C:/evil) is rejected ===
    Write-Host ''
    Write-Host '=== A3 Case 4: drive-letter entries (C:\evil.exe / C:/evil.exe) are rejected ==='
    foreach ($n in @('C:\evil.exe', 'C:/evil.exe')) {
        $evil4 = Join-Path $work 'drive.zip'
        New-EvilZip -Path $evil4 -EntryName $n
        $caught = $null
        try { Expand-GlyphuxArchive -ZipPath $evil4 -Destination (Join-Path $work 'stage4') } catch { $caught = $_ }
        Write-Case -Given "a zip whose entry is the drive path '$n'" `
                   -When   'Expand-GlyphuxArchive runs' `
                   -Then   'extraction throws (drive prefix blocked)' `
                   -Pass   ($null -ne $caught) `
                   -Detail "threw=$(if ($caught) { $true } else { $false })"
    }

    # === Case 5: a benign zip extracts fine with the expected files ===
    Write-Host ''
    Write-Host '=== A3 Case 5: a benign contract zip extracts cleanly ==='
    $dest5 = Join-Path $work 'stage5'
    $caught = $null
    try { Expand-GlyphuxArchive -ZipPath $script:HarnessZip -Destination $dest5 } catch { $caught = $_ }
    $okFiles = @('glyphux.exe', 'glyphuxd.exe', 'VERSION') | ForEach-Object { Test-Path (Join-Path $dest5 $_) }
    Write-Case -Given 'the benign harness fixture zip (glyphux.exe, glyphuxd.exe, VERSION)' `
               -When   'Expand-GlyphuxArchive runs' `
               -Then   'all three contract files extract into the staging dir' `
               -Pass   (($null -eq $caught) -and ($okFiles -notcontains $false)) `
               -Detail "err=$(if ($caught) { $caught.Exception.Message } else { 'none' }) files=$($okFiles -join ',')"

    # === Case 6: the extracted glyphuxd.exe hash matches its zip entry ===
    Write-Host ''
    Write-Host '=== A3 Case 6: extracted glyphuxd.exe hash matches its zip entry ==='
    $entryHash = Get-GlyphuxZipEntryHash -ZipPath $script:HarnessZip -EntryName 'glyphuxd.exe'
    $fileHash = (Get-FileHash -Algorithm SHA256 -Path (Join-Path $dest5 'glyphuxd.exe')).Hash.ToLowerInvariant()
    Write-Case -Given 'the extracted glyphuxd.exe and the zip entry' `
               -When   'we compare the entry hash with the extracted file hash' `
               -Then   'they match (extraction is faithful, no tampering in transit)' `
               -Pass   ($entryHash -eq $fileHash) `
               -Detail "entry=$entryHash file=$fileHash"

    # === Case 7: the FULL install flow with an evil zip fails closed ===
    # === before touching the live layout.                               ===
    Write-Host ''
    Write-Host '=== A3 Case 7: the full install flow with a traversal zip aborts before the live layout ==='
    $evilFlow = Join-Path $work 'evil-flow.zip'
    New-EvilZip -Path $evilFlow -EntryName '..\..\evil.exe'
    $evilHash = (Get-FileHash -Algorithm SHA256 -Path $evilFlow).Hash.ToLowerInvariant()
    $script:HarnessZipOverride = $evilFlow
    $script:HarnessSumsOverride = "$evilHash  $script:HarnessZipName"
    # Manifest must agree with the (evil) zip so the flow reaches extraction:
    $evilManifest = [ordered]@{
        version   = '0.2.0'
        channel   = 'stable'
        platforms = @([ordered]@{ goos = 'windows'; goarch = 'amd64'; zip = $script:HarnessZipName; sha256 = $evilHash; size = (Get-Item $evilFlow).Length })
    }
    $script:HarnessManifestOverride = ($evilManifest | ConvertTo-Json -Depth 6)
    $c7Root = Join-Path $script:HarnessWork 'zip-slip-flow\Programs\Glyphux'
    $err = $null
    try { Invoke-GlyphuxHermeticInstall -InstallRoot $c7Root -DataDir (Join-Path $script:HarnessWork 'zip-slip-flow\Glyphux') -Version '0.2.0' | Out-Null } catch { $err = $_ }
    Write-Case -Given 'a release whose zip contains a "..\..\evil.exe" entry (passes checksums)' `
               -When   'the full install flow extracts it' `
               -Then   'the flow aborts closed (zip-slip blocked) and no version dir is created' `
               -Pass   (($null -ne $err) -and (-not (Test-Path (Join-Path $c7Root 'versions')))) `
               -Detail "threw=$(if ($err) { $true } else { $false }) versions=$(Test-Path (Join-Path $c7Root 'versions')) err=$(if ($err) { $err.Exception.Message } else { 'n/a' })"
    Write-Case -Given 'a traversal zip in the flow' `
               -When   'the flow aborts at extraction' `
               -Then   'no daemon is started and nothing escaped to the sentinel' `
               -Pass   (($script:HarnessStartCalls.Count -eq 0) -and (-not (Test-Path $sentinel))) `
               -Detail "starts=$($script:HarnessStartCalls.Count) sentinel=$(Test-Path $sentinel)"
    $script:HarnessZipOverride = $null
    $script:HarnessSumsOverride = $null
    $script:HarnessManifestOverride = $null

    # === Case 8 (INST-LOW-1): a '../' DIRECTORY entry (trailing slash) is ===
    # === rejected — segment validation must run BEFORE the dir branch.   ===
    Write-Host ''
    Write-Host '=== A3 Case 8: a "../" directory entry is rejected (validation precedes the dir branch) ==='
    $evilDir = Join-Path $work 'dir-traversal.zip'
    New-EvilDirZip -Path $evilDir -DirName '../'
    $caught = $null
    try { Expand-GlyphuxArchive -ZipPath $evilDir -Destination (Join-Path $work 'stage8') } catch { $caught = $_ }
    Write-Case -Given 'a zip with a "../" DIRECTORY entry (trailing slash)' `
               -When   'Expand-GlyphuxArchive runs' `
               -Then   'extraction throws (the .. segment is checked before the directory branch) and nothing escapes' `
               -Pass   (($null -ne $caught) -and (-not (Test-Path $sentinel))) `
               -Detail "threw=$(if ($caught) { $true } else { $false }) sentinel=$(Test-Path $sentinel) message=$(if ($caught) { $caught.Exception.Message } else { 'n/a' })"
    Write-Case -Given 'the "../" directory entry' `
               -When   'the extractor rejects it' `
               -Then   "the error names the traversal segment (contains '..')" `
               -Pass   ($caught -and ($caught.Exception.Message -like "*'..'*")) `
               -Detail "message: $(if ($caught) { $caught.Exception.Message } else { 'n/a' })"
}
finally {
    Remove-GlyphuxHarness
}

if ($failures -gt 0) {
    Write-Host "`ninstall-zip-slip: $failures assertion(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`ninstall-zip-slip: ALL PASS" -ForegroundColor Green
exit 0