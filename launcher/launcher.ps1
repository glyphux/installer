<#
.SYNOPSIS
    Option C launcher (no UI, Ticket T10d): locate glyphuxd, start it if
    not already healthy, poll the HTTP health endpoint, open the browser.

.DESCRIPTION
    The tiny stable protocol is HTTP health + process lifecycle only:
      - health endpoint: GET http://localhost:<port>/healthz  (core serves
        /healthz — verified against internal/server; the path is a
        parameter so a future contract change is a one-line edit)
      - web wizard:      the root route redirects to /setup (§6.2)
    Locate glyphuxd in order: explicit -GlyphuxdPath, $env:GLYPHUXD, the
    installer's per-user location (%LOCALAPPDATA%\Programs\Glyphux), PATH.

    Function-structured for behavior-first testability: dot-source and call
    the helpers directly (tests/launcher-smoke.ps1).
#>
[CmdletBinding()]
param(
    [int]$Port = 8080,
    [string]$HealthPath = '/healthz',
    [switch]$NoBrowser,
    [string]$GlyphuxdPath = ''
)

function Get-GlyphuxLocalAppData {
    if ($env:LOCALAPPDATA) { return $env:LOCALAPPDATA }
    return Join-Path $HOME 'AppData\Local'
}

# Get-GlyphuxHealthUrl: the stable health probe URL.
function Get-GlyphuxHealthUrl {
    [CmdletBinding()]
    param([int]$Port, [string]$HealthPath = '/healthz')
    return "http://localhost:$Port$HealthPath"
}

# Get-GlyphuxWebUrl: the web wizard URL (the daemon redirects to /setup).
function Get-GlyphuxWebUrl {
    [CmdletBinding()]
    param([int]$Port)
    return "http://localhost:$Port/setup"
}

# Get-GlyphuxdPath: locate the daemon binary. Returns $null when absent.
function Get-GlyphuxdPath {
    [CmdletBinding()]
    param([string]$Hint = '')
    if ($Hint -and (Test-Path $Hint)) { return $Hint }
    if ($env:GLYPHUXD -and (Test-Path $env:GLYPHUXD)) { return $env:GLYPHUXD }
    $installed = Join-Path (Join-Path (Get-GlyphuxLocalAppData) 'Programs\Glyphux') 'glyphuxd.exe'
    if (Test-Path $installed) { return $installed }
    $cmd = Get-Command glyphuxd -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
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

# Start-GlyphuxDaemon: spawn the daemon hidden (Windows: Start-Process).
function Start-GlyphuxDaemon {
    [CmdletBinding()]
    param([string]$Path)
    $workDir = Split-Path -Parent $Path
    Start-Process -FilePath $Path -WorkingDirectory $workDir -WindowStyle Hidden
}

# Open-GlyphuxWeb: platform browser opener (Start-Process on Windows,
# xdg-open/open elsewhere).
function Open-GlyphuxWeb {
    [CmdletBinding()]
    param([string]$Url)
    if ($IsWindows -or $env:OS -eq 'Windows_NT') {
        Start-Process $Url
        return
    }
    if (Get-Command xdg-open -ErrorAction SilentlyContinue) {
        Start-Process xdg-open -ArgumentList $Url
        return
    }
    Start-Process open -ArgumentList $Url # macOS
}

# Main flow — runs only when executed as a script.
if ($MyInvocation.InvocationName -ne '.') {
    $d = Get-GlyphuxdPath -Hint $GlyphuxdPath
    if (-not $d) {
        throw 'glyphuxd not found: install with windows/install.ps1, set GLYPHUXD, or add glyphuxd to PATH'
    }
    $health = Get-GlyphuxHealthUrl -Port $Port -HealthPath $HealthPath
    if (-not (Test-GlyphuxHealth -Url $health)) {
        Write-Output "Starting glyphuxd ($d)"
        Start-GlyphuxDaemon -Path $d
        # Poll for health — bounded, so a broken daemon fails loudly.
        $deadline = (Get-Date).AddSeconds(15)
        $ok = $false
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 500
            if (Test-GlyphuxHealth -Url $health) { $ok = $true; break }
        }
        if (-not $ok) {
            throw "glyphuxd did not become healthy at $health within 15s"
        }
    }
    Write-Output "glyphuxd healthy at $health"
    if (-not $NoBrowser) {
        Open-GlyphuxWeb -Url (Get-GlyphuxWebUrl -Port $Port)
    }
}
