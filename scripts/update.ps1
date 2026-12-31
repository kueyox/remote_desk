param(
    [switch]$Restart,
    [switch]$SkipPip,
    [int]$GitTimeoutSeconds = 30
)

$ErrorActionPreference = 'Stop'

$RootDir = Split-Path -Parent $PSScriptRoot
$LogsDir = Join-Path $RootDir 'logs'
$LogFile = Join-Path $LogsDir 'update.log'
$ReqFile = Join-Path $RootDir 'requirements.txt'
$VenvPython = Join-Path $RootDir '.venv\Scripts\python.exe'
$RestartScript = Join-Path $RootDir 'scripts\restart.ps1'

function Write-UpdateLog {
    param([string]$Message)
    try {
        if (-not (Test-Path $LogsDir)) {
            New-Item -ItemType Directory -Force -Path $LogsDir | Out-Null
        }
        $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        Add-Content -Path $LogFile -Value "$ts $Message" -Encoding UTF8
    } catch {
    }
    Write-Host $Message
}

function Invoke-TimedProcess {
    param(
        [string]$FilePath,
        [string]$Arguments,
        [string]$WorkingDir,
        [int]$TimeoutSec
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.WorkingDirectory = $WorkingDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
    $psi.EnvironmentVariables['GCM_INTERACTIVE'] = 'never'

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            try { $proc.Kill() } catch {}
            return @{ TimedOut = $true; ExitCode = -1; StdOut = ''; StdErr = "Timed out after ${TimeoutSec}s" }
        }
        [void]$proc.WaitForExit()
        $stdOut = if ($outTask.Wait(2000)) { $outTask.Result.Trim() } else { '' }
        $stdErr = if ($errTask.Wait(2000)) { $errTask.Result.Trim() } else { '' }
        return @{ TimedOut = $false; ExitCode = $proc.ExitCode; StdOut = $stdOut; StdErr = $stdErr }
    } finally {
        try { $proc.Dispose() } catch {}
    }
}

function Get-FileSha256 {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return '' }
    return (Get-FileHash -Path $Path -Algorithm SHA256).Hash
}

Write-UpdateLog '--- Manual update started ---'

if (-not (Test-Path (Join-Path $RootDir '.git'))) {
    throw '.git directory not found.'
}
$GitCmd = Get-Command git -ErrorAction SilentlyContinue
if (-not $GitCmd) {
    throw 'git command not found in PATH.'
}
$GitExe = $GitCmd.Source

# 1. Strict working tree check (command failure itself MUST abort!)
$StatusRes = Invoke-TimedProcess -FilePath $GitExe -Arguments 'status --porcelain -uno' -WorkingDir $RootDir -TimeoutSec 15
if ($StatusRes.TimedOut -or $StatusRes.ExitCode -ne 0) {
    $msg = "ABORT: git status failed (timeout=$($StatusRes.TimedOut), rc=$($StatusRes.ExitCode)): $($StatusRes.StdErr)"
    Write-UpdateLog $msg
    throw $msg
}
if (-not [string]::IsNullOrWhiteSpace($StatusRes.StdOut)) {
    $msg = "ABORT: Local tracked changes detected. Commit or stash before updating:`n$($StatusRes.StdOut)"
    Write-UpdateLog $msg
    throw $msg
}

# 2. Record current HEAD before pulling
$HeadRes = Invoke-TimedProcess -FilePath $GitExe -Arguments 'rev-parse HEAD' -WorkingDir $RootDir -TimeoutSec 10
if ($HeadRes.TimedOut -or $HeadRes.ExitCode -ne 0 -or -not $HeadRes.StdOut) {
    $msg = "ABORT: Failed to read current HEAD."
    Write-UpdateLog $msg
    throw $msg
}
$OldHead = $HeadRes.StdOut
$OldShort = $OldHead.Substring(0, [Math]::Min(7, $OldHead.Length))
$ReqHashBefore = Get-FileSha256 -Path $ReqFile

# 3. Fetch & fast-forward pull
$Fetch = Invoke-TimedProcess -FilePath $GitExe -Arguments 'fetch --quiet origin main' -WorkingDir $RootDir -TimeoutSec $GitTimeoutSeconds
if ($Fetch.TimedOut -or $Fetch.ExitCode -ne 0) {
    $msg = "ABORT: git fetch failed (timeout=$($Fetch.TimedOut), rc=$($Fetch.ExitCode)): $($Fetch.StdErr)"
    Write-UpdateLog $msg
    throw $msg
}

$RemoteRes = Invoke-TimedProcess -FilePath $GitExe -Arguments 'rev-parse origin/main' -WorkingDir $RootDir -TimeoutSec 10
if ($RemoteRes.TimedOut -or $RemoteRes.ExitCode -ne 0) {
    throw "ABORT: Failed to resolve origin/main."
}
$RemoteHead = $RemoteRes.StdOut
$RemoteShort = $RemoteHead.Substring(0, [Math]::Min(7, $RemoteHead.Length))

if ($OldHead -eq $RemoteHead) {
    Write-UpdateLog "OK: Already up to date ($OldShort)."
} else {
    $Pull = Invoke-TimedProcess -FilePath $GitExe -Arguments 'pull --ff-only --quiet origin main' -WorkingDir $RootDir -TimeoutSec $GitTimeoutSeconds
    if ($Pull.TimedOut -or $Pull.ExitCode -ne 0) {
        $msg = "ABORT: git pull --ff-only failed (timeout=$($Pull.TimedOut), rc=$($Pull.ExitCode)): $($Pull.StdErr)"
        Write-UpdateLog $msg
        throw $msg
    }
    Write-UpdateLog "OK: Code updated $OldShort -> $RemoteShort (previous HEAD saved: $OldHead)"
}

# 4. Sync Python dependencies if requirements.txt changed or imports are missing
if (-not $SkipPip -and (Test-Path $VenvPython)) {
    $ReqHashAfter = Get-FileSha256 -Path $ReqFile
    $NeedPip = ($ReqHashBefore -ne $ReqHashAfter)
    if (-not $NeedPip) {
        $Chk = Invoke-TimedProcess -FilePath $VenvPython -Arguments '-c "import pyaudiowpatch, aiohttp"' -WorkingDir $RootDir -TimeoutSec 15
        if ($Chk.ExitCode -ne 0) {
            $NeedPip = $true
        }
    }
    if ($NeedPip) {
        Write-UpdateLog 'INFO: Installing Python dependencies from requirements.txt...'
        $Pip = Invoke-TimedProcess -FilePath $VenvPython -Arguments "-m pip install -r `"$ReqFile`"" -WorkingDir $RootDir -TimeoutSec 180
        if ($Pip.TimedOut -or $Pip.ExitCode -ne 0) {
            Write-UpdateLog "ERROR: pip install failed (timeout=$($Pip.TimedOut), rc=$($Pip.ExitCode)): $($Pip.StdErr)"
            if ($OldHead -ne $RemoteHead) {
                Write-UpdateLog "ROLLBACK: Restoring git HEAD to $OldShort ($OldHead)..."
                $Rollback = Invoke-TimedProcess -FilePath $GitExe -Arguments "reset --hard $OldHead" -WorkingDir $RootDir -TimeoutSec 15
                if ($Rollback.ExitCode -eq 0) {
                    Write-UpdateLog "ROLLBACK OK: Restored to $OldShort."
                } else {
                    Write-UpdateLog "ROLLBACK FAILED: $($Rollback.StdErr)"
                }
            }
            throw "pip install failed; update aborted."
        }
        Write-UpdateLog 'OK: Python dependencies verified.'
    }
}

if ($Restart) {
    Write-UpdateLog 'INFO: Restarting services via restart.ps1...'
    & $RestartScript
}
