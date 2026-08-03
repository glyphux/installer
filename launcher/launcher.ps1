<#
.SYNOPSIS
    Glyphux launcher (Option C, no UI): the real entry point for the
    installed product. Locates glyphuxd, starts it if not already healthy
    (single instance), waits for health + readiness, opens the browser,
    and reports failures clearly (MessageBox when available, else log +
    console). Windows PowerShell 5.1-compatible; no admin required.

.DESCRIPTION
    Protocol (unchanged, tiny and stable):
      - health:     GET http://localhost:<port>/healthz
      - readiness:  GET http://localhost:<port>/readyz  (404/405 -> health
        is the readiness signal)
      - web:        the root route redirects to /setup when unconfigured

    Data-dir propagation (G8): the daemon is launched with
    $env:GLYPHUX_DATA_DIR = <dataDir> (resolved: -DataDir param,
    $env:GLYPHUX_DATA_DIR, else %LOCALAPPDATA%\Glyphux) and the variable is
    restored afterwards, so core writes to %LOCALAPPDATA%\Glyphux instead of
    a stray data dir under the install root.

    Launcher stdout/stderr goes to %LOCALAPPDATA%\Glyphux\logs\launcher.log;
    the daemon's own stdout/stderr are redirected to logs\glyphuxd.out.log
    and logs\glyphuxd.err.log so a failed start is diagnosable.

    Locate glyphuxd in order: explicit -GlyphuxdPath, $env:GLYPHUXD, the
    installer's versioned layout (%LOCALAPPDATA%\Programs\Glyphux\current\
    glyphuxd.exe, then versions\<version>\glyphuxd.exe via state.json, then
    the legacy flat glyphuxd.exe), then PATH.

    Function-structured for behavior-first testability: dot-source and call
    the helpers directly (tests/launcher-smoke.ps1,
    tests/launcher-single-instance.ps1).
#>
[CmdletBinding()]
param(
    [int]$Port = 8080,
    [string]$HealthPath = '/healthz',
    [string]$DataDir = '',
    [string]$AdminUrl = '',
    [int]$TimeoutSec = 30,
    [switch]$NoBrowser,
    [string]$GlyphuxdPath = ''
)

# Get-GlyphuxLocalAppData: %LOCALAPPDATA% with a sane fallback (also keeps
# the smoke tests hermetic on non-Windows pwsh hosts).
function Get-GlyphuxLocalAppData {
    if ($env:LOCALAPPDATA) { return $env:LOCALAPPDATA }
    return Join-Path $HOME 'AppData\Local'
}

# Test-GlyphuxWindows: PS5.1-safe platform probe ($IsWindows is PS Core only).
function Test-GlyphuxWindows {
    return ($env:OS -eq 'Windows_NT') -or ($IsWindows -eq $true)
}

# Get-GlyphuxDataDir: resolve the daemon's data root in order — explicit
# param, $env:GLYPHUX_DATA_DIR, then the installer's state.json 'data_root'
# (so the launcher always agrees with whatever the installer recorded),
# then the per-user default.
function Get-GlyphuxDataDir {
    param([string]$DataDir = '')
    if ($DataDir) { return $DataDir }
    if ($env:GLYPHUX_DATA_DIR) { return $env:GLYPHUX_DATA_DIR }
    $state = Read-GlyphuxState
    if ($state -and $state.data_root) { return [string]$state.data_root }
    return Join-Path (Get-GlyphuxLocalAppData) 'Glyphux'
}

# Get-GlyphuxHealthUrl: the stable health probe URL.
function Get-GlyphuxHealthUrl {
    [CmdletBinding()]
    param([int]$Port, [string]$HealthPath = '/healthz')
    return "http://localhost:$Port$HealthPath"
}

# Get-GlyphuxReadyUrl: the readiness probe URL.
function Get-GlyphuxReadyUrl {
    [CmdletBinding()]
    param([int]$Port, [string]$ReadyPath = '/readyz')
    return "http://localhost:$Port$ReadyPath"
}

# Get-GlyphuxWebUrl: the web wizard URL (the daemon redirects to /setup).
function Get-GlyphuxWebUrl {
    [CmdletBinding()]
    param([int]$Port)
    return "http://localhost:$Port/setup"
}

# Get-GlyphuxEntryUrl: the page to open once healthy — the setup wizard when
# the site is unconfigured, else the site root. An explicit -AdminUrl always
# wins over this auto-detection.
function Get-GlyphuxEntryUrl {
    [CmdletBinding()]
    param([int]$Port, [string]$SetupPath = '/setup', [string]$AdminUrl = '')
    if ($AdminUrl) { return $AdminUrl }
    if (Test-GlyphuxNeedsSetup -Port $Port) { return "http://localhost:$Port$SetupPath" }
    return "http://localhost:$Port/"
}

# Test-GlyphuxNeedsSetup: probe the root; a redirect to /setup (or a page
# mentioning setup) means first-run. Unreachable root is treated as
# needs-setup (defensive default for a fresh install).
function Test-GlyphuxNeedsSetup {
    [CmdletBinding()]
    param([int]$Port, [int]$TimeoutSec = 2)
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri "http://localhost:$Port/" -TimeoutSec $TimeoutSec -MaximumRedirection 0 -ErrorAction Stop
        $loc = [string]$r.Headers['Location']
        if ($r.StatusCode -ge 300 -and $r.StatusCode -lt 400 -and $loc -like '*setup*') { return $true }
        if ($r.Content -like '*setup*') { return $true }
        return $false
    }
    catch {
        return $true
    }
}

# Read-GlyphuxState: read the installer's state.json (installed_version,
# current, data_root, channel). Returns $null when absent/unparseable.
function Read-GlyphuxState {
    [CmdletBinding()]
    param([string]$InstallRoot = '')
    if (-not $InstallRoot) { $InstallRoot = Join-Path (Get-GlyphuxLocalAppData) 'Programs\Glyphux' }
    $p = Join-Path $InstallRoot 'state.json'
    if (-not (Test-Path $p)) { return $null }
    try { return (Get-Content -Raw -Path $p | ConvertFrom-Json) } catch { return $null }
}

# Get-GlyphuxdPath: locate the daemon binary. Returns $null when absent.
function Get-GlyphuxdPath {
    [CmdletBinding()]
    param([string]$Hint = '')
    if ($Hint -and (Test-Path $Hint)) { return $Hint }
    if ($env:GLYPHUXD -and (Test-Path $env:GLYPHUXD)) { return $env:GLYPHUXD }
    $appRoot = Join-Path (Get-GlyphuxLocalAppData) 'Programs\Glyphux'
    $candidates = @(
        (Join-Path $appRoot 'current\glyphuxd.exe')
    )
    $state = Read-GlyphuxState -InstallRoot $appRoot
    if ($state -and $state.installed_version) {
        $candidates += (Join-Path $appRoot ("versions\" + $state.installed_version + "\glyphuxd.exe"))
    }
    $candidates += (Join-Path $appRoot 'glyphuxd.exe')
    foreach ($c in $candidates) {
        if (Test-Path $c) { return $c }
    }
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

# Test-GlyphuxReady: one readiness probe. A 404/405 (endpoint not served)
# means the health probe is the readiness signal.
function Test-GlyphuxReady {
    [CmdletBinding()]
    param([string]$Url, [int]$TimeoutSec = 2)
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri $Url -TimeoutSec $TimeoutSec
        if ($r.StatusCode -eq 404 -or $r.StatusCode -eq 405) { return $true }
        return ($r.StatusCode -ge 200 -and $r.StatusCode -lt 300)
    }
    catch {
        return $false
    }
}

# Test-GlyphuxPortInUse: is something already bound to the port? Used to
# distinguish "glyphuxd not up yet" from "another process owns the port".
function Test-GlyphuxPortInUse {
    [CmdletBinding()]
    param([int]$Port)
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $client.Connect('127.0.0.1', $Port)
            return $true
        }
        finally {
            $client.Close()
        }
    }
    catch {
        return $false
    }
}

# Wait-GlyphuxReady: bounded poll for health + readiness.
function Wait-GlyphuxReady {
    [CmdletBinding()]
    param([string]$HealthUrl, [string]$ReadyUrl, [int]$TimeoutSec = 30, [int]$IntervalMs = 500)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if ((Test-GlyphuxHealth -Url $HealthUrl) -and (Test-GlyphuxReady -Url $ReadyUrl)) { return $true }
        Start-Sleep -Milliseconds $IntervalMs
    }
    return $false
}

# Start-GlyphuxDaemon: spawn the daemon hidden with GLYPHUX_DATA_DIR set
# (restored afterwards — G8), stdout/stderr redirected to the logs dir.
# Returns the process object (or $null on non-Windows stubs).
function Start-GlyphuxDaemon {
    [CmdletBinding()]
    param([string]$Path, [string]$DataDir = '')
    $workDir = Split-Path -Parent $Path
    $data = Get-GlyphuxDataDir -DataDir $DataDir
    $logs = Join-Path $data 'logs'
    try { [System.IO.Directory]::CreateDirectory($logs) | Out-Null } catch { }
    $outLog = Join-Path $logs 'glyphuxd.out.log'
    $errLog = Join-Path $logs 'glyphuxd.err.log'
    $old = $env:GLYPHUX_DATA_DIR
    $env:GLYPHUX_DATA_DIR = $data
    try {
        $p = Start-Process -FilePath $Path -WorkingDirectory $workDir -WindowStyle Hidden -PassThru -RedirectStandardOutput $outLog -RedirectStandardError $errLog
        return $p
    }
    finally {
        if ($null -eq $old) { Remove-Item Env:\GLYPHUX_DATA_DIR -ErrorAction SilentlyContinue } else { $env:GLYPHUX_DATA_DIR = $old }
    }
}

# Get-GlyphuxLogPath: launcher's own log file under the data dir.
function Get-GlyphuxLogPath {
    [CmdletBinding()]
    param([string]$DataDir = '')
    return Join-Path (Get-GlyphuxDataDir -DataDir $DataDir) 'logs\launcher.log'
}

# Write-GlyphuxLog: append one line to the launcher log (never throws).
function Write-GlyphuxLog {
    [CmdletBinding()]
    param([string]$Message, [string]$DataDir = '')
    try {
        $log = Get-GlyphuxLogPath -DataDir $DataDir
        [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($log)) | Out-Null
        Add-Content -Path $log -Value ("{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message)
    }
    catch { }
}

# Show-GlyphuxError: MessageBox when a GUI is available, else console.
function Show-GlyphuxError {
    [CmdletBinding()]
    param([string]$Message)
    Write-Host "glyphux launcher error: $Message" -ForegroundColor Red
    if (Test-GlyphuxWindows) {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [System.Windows.Forms.MessageBox]::Show($Message, 'Glyphux', 'OK', 'Error') | Out-Null
        }
        catch { }
    }
}

# Open-GlyphuxWeb: platform browser opener (Start-Process on Windows,
# xdg-open/open elsewhere). L1a: ONLY http(s) URLs are ever handed to the
# browser — anything else is refused (never Start-Process a bare path like
# cmd.exe or a file: URI).
function Open-GlyphuxWeb {
    [CmdletBinding()]
    param([string]$Url)
    if ($Url -notmatch '^https?://') {
        Write-GlyphuxLog "refusing to open non-http(s) URL: '$Url'"
        return
    }
    if (Test-GlyphuxWindows) {
        Start-Process $Url
        return
    }
    if (Get-Command xdg-open -ErrorAction SilentlyContinue) {
        Start-Process xdg-open -ArgumentList $Url
        return
    }
    Start-Process open -ArgumentList $Url # macOS
}

# Invoke-GlyphuxLaunch: the launcher's main flow.
#   already-running -> healthy instance found; no second daemon started
#   started         -> daemon started and became healthy
# Port conflict / timeout -> throws with a clear, logged message.
function Invoke-GlyphuxLaunch {
    [CmdletBinding()]
    param(
        [string]$GlyphuxdPath = '',
        [string]$DataDir = '',
        [int]$Port = 8080,
        [string]$HealthPath = '/healthz',
        [string]$ReadyPath = '/readyz',
        [string]$AdminUrl = '',
        [int]$TimeoutSec = 30,
        [switch]$NoBrowser
    )
    $d = Get-GlyphuxdPath -Hint $GlyphuxdPath
    if (-not $d) {
        $msg = 'glyphuxd not found: install with windows/install.ps1, set GLYPHUXD, or add glyphuxd to PATH'
        Write-GlyphuxLog $msg -DataDir $DataDir
        throw $msg
    }
    $health = Get-GlyphuxHealthUrl -Port $Port -HealthPath $HealthPath
    if (Test-GlyphuxHealth -Url $health) {
        Write-GlyphuxLog "glyphuxd already healthy at $health — single instance, not starting a second daemon" -DataDir $DataDir
        if (-not $NoBrowser) { Open-GlyphuxWeb -Url (Get-GlyphuxEntryUrl -Port $Port -AdminUrl $AdminUrl) }
        return 'already-running'
    }
    if (Test-GlyphuxPortInUse -Port $Port) {
        $msg = "port $Port is already in use by another process and does not answer $health — pick a different -Port"
        Write-GlyphuxLog $msg -DataDir $DataDir
        throw $msg
    }
    $data = Get-GlyphuxDataDir -DataDir $DataDir
    $ready = Get-GlyphuxReadyUrl -Port $Port -ReadyPath $ReadyPath
    Write-GlyphuxLog "starting glyphuxd ($d) with GLYPHUX_DATA_DIR=$data" -DataDir $DataDir
    $proc = Start-GlyphuxDaemon -Path $d -DataDir $data
    if (Wait-GlyphuxReady -HealthUrl $health -ReadyUrl $ready -TimeoutSec $TimeoutSec) {
        Write-GlyphuxLog "glyphuxd healthy at $health (data in $data)" -DataDir $DataDir
        if (-not $NoBrowser) { Open-GlyphuxWeb -Url (Get-GlyphuxEntryUrl -Port $Port -AdminUrl $AdminUrl) }
        return 'started'
    }
    $exitInfo = ''
    if ($proc -and $proc.HasExited) { $exitInfo = " (daemon exited with code $($proc.ExitCode))" }
    $msg = "glyphuxd did not become healthy at $health within ${TimeoutSec}s$exitInfo. Logs: $(Get-GlyphuxLogPath -DataDir $DataDir)"
    Write-GlyphuxLog $msg -DataDir $DataDir
    Show-GlyphuxError -Message $msg
    throw $msg
}

# Main flow — runs only when executed as a script.
if ($MyInvocation.InvocationName -ne '.') {
    try {
        Invoke-GlyphuxLaunch -GlyphuxdPath $GlyphuxdPath -DataDir $DataDir -Port $Port -HealthPath $HealthPath -AdminUrl $AdminUrl -TimeoutSec $TimeoutSec -NoBrowser:$NoBrowser
    }
    catch {
        Write-GlyphuxLog "launcher failed: $($_.Exception.Message)" -DataDir $DataDir
        exit 1
    }
}
