param(
    [int]$NetworkWaitSeconds = 15,
    [int]$GitTimeoutSeconds = 25
)

$ErrorActionPreference = 'Stop'

$RootDir = Split-Path -Parent $PSScriptRoot
$LogsDir = Join-Path $RootDir 'logs'
$LogFile = Join-Path $LogsDir 'update.log'
$MaxLogBytes = 2 * 1024 * 1024

function Write-UpdateLog {
    param([string]$Message)
    try {
        if (-not (Test-Path $LogsDir)) {
            New-Item -ItemType Directory -Force -Path $LogsDir | Out-Null
        }
        if (Test-Path $LogFile) {
            $fi = Get-Item $LogFile
            if ($fi.Length -gt $MaxLogBytes) {
                $backup = "$LogFile.old"
                if (Test-Path $backup) { Remove-Item -Force $backup -ErrorAction SilentlyContinue }
                Move-Item -Force $LogFile $backup -ErrorAction SilentlyContinue
            }
        }
        $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        Add-Content -Path $LogFile -Value "$ts $Message" -Encoding UTF8
    } catch {
    }
}

function Test-GitHubReachable {
    param([int]$TimeoutMs = 2000)
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect('github.com', 443, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            return $false
        }
        $client.EndConnect($ar)
        return $true
    } catch {
        return $false
    } finally {
        if ($client -ne $null) {
            try { $client.Close() } catch {}
        }
    }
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

        $finished = $proc.WaitForExit($TimeoutSec * 1000)
        if (-not $finished) {
            try { $proc.Kill() } catch {}
            return @{
                TimedOut = $true
                ExitCode = -1
                StdOut   = ''
                StdErr   = "Timed out after ${TimeoutSec}s"
            }
        }
        # Ensure async readers flush completely after process exits.
        [void]$proc.WaitForExit()
        $stdOut = if ($outTask.Wait(2000)) { $outTask.Result.Trim() } else { '' }
        $stdErr = if ($errTask.Wait(2000)) { $errTask.Result.Trim() } else { '' }
        return @{
            TimedOut = $false
            ExitCode = $proc.ExitCode
            StdOut   = $stdOut
            StdErr   = $stdErr
        }
    } finally {
        try { $proc.Dispose() } catch {}
    }
}

function Get-FileSha256 {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return '' }
    try {
        return (Get-FileHash -Path $Path -Algorithm SHA256).Hash
    } catch {
        return ''
    }
}

try {
    Write-UpdateLog '--- Boot auto-update check started ---'

    $GitDir = Join-Path $RootDir '.git'
    if (-not (Test-Path $GitDir)) {
        Write-UpdateLog 'SKIP: .git directory not found.'
        exit 0
    }

    $GitCmd = Get-Command git -ErrorAction SilentlyContinue
    if (-not $GitCmd) {
        Write-UpdateLog 'SKIP: git command not found in PATH.'
        exit 0
    }
    $GitExe = $GitCmd.Source

    # 1. Wait briefly for network / GitHub reachability
    $Deadline = (Get-Date).AddSeconds([Math]::Max(0, $NetworkWaitSeconds))
    $Reachable = $false
    while ($true) {
        if (Test-GitHubReachable -TimeoutMs 2000) {
            $Reachable = $true
            break
        }
        if ((Get-Date) -ge $Deadline) { break }
        Start-Sleep -Seconds 2
    }

    if (-not $Reachable) {
        Write-UpdateLog "SKIP: Network/GitHub unreachable after ${NetworkWaitSeconds}s; starting current version."
        exit 0
    }

    # 2. Fetch latest origin/main
    $Fetch = Invoke-TimedProcess -FilePath $GitExe -Arguments 'fetch --quiet origin main' -WorkingDir $RootDir -TimeoutSec $GitTimeoutSeconds
    if ($Fetch.TimedOut -or $Fetch.ExitCode -ne 0) {
        Write-UpdateLog "WARN: git fetch failed (timeout=$($Fetch.TimedOut), rc=$($Fetch.ExitCode)): $($Fetch.StdErr)"
        exit 0
    }

    # 3. Compare local HEAD with origin/main
    $LocalRes = Invoke-TimedProcess -FilePath $GitExe -Arguments 'rev-parse HEAD' -WorkingDir $RootDir -TimeoutSec 10
    $RemoteRes = Invoke-TimedProcess -FilePath $GitExe -Arguments 'rev-parse origin/main' -WorkingDir $RootDir -TimeoutSec 10
    if ($LocalRes.ExitCode -ne 0 -or $RemoteRes.ExitCode -ne 0) {
        Write-UpdateLog 'WARN: Failed to resolve HEAD or origin/main.'
        exit 0
    }

    $LocalHash = $LocalRes.StdOut
    $RemoteHash = $RemoteRes.StdOut
    $LocalShort = if ($LocalHash.Length -ge 7) { $LocalHash.Substring(0, 7) } else { $LocalHash }
    $RemoteShort = if ($RemoteHash.Length -ge 7) { $RemoteHash.Substring(0, 7) } else { $RemoteHash }

    if ($LocalHash -eq $RemoteHash) {
        Write-UpdateLog "OK: Already up to date ($LocalShort)."
        exit 0
    }

    # 4. Refuse to auto-update if tracked files have local modifications
    $StatusRes = Invoke-TimedProcess -FilePath $GitExe -Arguments 'status --porcelain -uno' -WorkingDir $RootDir -TimeoutSec 10
    if ($StatusRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($StatusRes.StdOut)) {
        Write-UpdateLog "SKIP: Local tracked changes detected; skipping auto-update ($LocalShort -> $RemoteShort)."
        exit 0
    }

    # 5. Fast-forward pull only (never clobbers gitignored go2rtc.yaml or bin/)
    $ReqFile = Join-Path $RootDir 'requirements.txt'
    $ReqHashBefore = Get-FileSha256 -Path $ReqFile

    $Pull = Invoke-TimedProcess -FilePath $GitExe -Arguments 'pull --ff-only --quiet origin main' -WorkingDir $RootDir -TimeoutSec $GitTimeoutSeconds
    if ($Pull.TimedOut -or $Pull.ExitCode -ne 0) {
        Write-UpdateLog "WARN: git pull --ff-only failed (timeout=$($Pull.TimedOut), rc=$($Pull.ExitCode)): $($Pull.StdErr)"
        exit 0
    }

    $NewHeadRes = Invoke-TimedProcess -FilePath $GitExe -Arguments 'rev-parse --short HEAD' -WorkingDir $RootDir -TimeoutSec 10
    $NewShort = if ($NewHeadRes.ExitCode -eq 0 -and $NewHeadRes.StdOut) { $NewHeadRes.StdOut } else { $RemoteShort }
    Write-UpdateLog "OK: Updated successfully: $LocalShort -> $NewShort"

    # 6. Install Python deps if requirements.txt changed
    $ReqHashAfter = Get-FileSha256 -Path $ReqFile
    $VenvPython = Join-Path $RootDir '.venv\Scripts\python.exe'
    if ($ReqHashBefore -ne $ReqHashAfter -and (Test-Path $VenvPython)) {
        Write-UpdateLog 'INFO: requirements.txt changed; updating .venv packages...'
        $Pip = Invoke-TimedProcess -FilePath $VenvPython -Arguments "-m pip install --quiet -r `"$ReqFile`"" -WorkingDir $RootDir -TimeoutSec 60
        if ($Pip.TimedOut -or $Pip.ExitCode -ne 0) {
            Write-UpdateLog "WARN: pip install failed (timeout=$($Pip.TimedOut), rc=$($Pip.ExitCode)): $($Pip.StdErr)"
        } else {
            Write-UpdateLog 'OK: Python dependencies updated.'
        }
    }
} catch {
    Write-UpdateLog "ERROR: $($_.Exception.Message)"
}

exit 0
