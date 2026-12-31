$ErrorActionPreference = 'Stop'

# Check Administrator privileges
$Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$Principal = New-Object Security.Principal.WindowsPrincipal($Identity)
if (-not $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Please run this script in an elevated (Administrator) PowerShell window."
}

$RootDir = Split-Path -Parent $PSScriptRoot
$Go2RtcExe = (Join-Path $RootDir 'bin\go2rtc\go2rtc.exe').ToLower()
$VenvPython = (Join-Path $RootDir '.venv\Scripts\python.exe').ToLower()
$TaskName = 'RemoteDeskGo2RTC'
$ControlTaskName = 'RemoteDeskInputAgent'

$Task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if (-not $Task) {
    throw "Scheduled Task '$TaskName' not found. Run .\scripts\install_autostart.ps1 first."
}
$ControlTask = Get-ScheduledTask -TaskName $ControlTaskName -ErrorAction SilentlyContinue

Write-Host "Stopping Scheduled Task $TaskName ..." -ForegroundColor Cyan
Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($ControlTask) {
    Write-Host "Stopping Scheduled Task $ControlTaskName ..." -ForegroundColor Cyan
    Stop-ScheduledTask -TaskName $ControlTaskName -ErrorAction SilentlyContinue
}

# Stop any running go2rtc.exe launched from this project folder
$Stopped = 0
Get-Process -Name 'go2rtc' -ErrorAction SilentlyContinue | ForEach-Object {
    try {
        if ($_.Path -and $_.Path.ToLower() -eq $Go2RtcExe) {
            Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
            Write-Host "Stopped old go2rtc.exe (PID $($_.Id))"
            $Stopped++
        }
    } catch {
    }
}

# Stop any running input_agent.py launched from this project folder
Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue | ForEach-Object {
    try {
        if ($_.ExecutablePath -and $_.ExecutablePath.ToLower() -eq $VenvPython -and $_.CommandLine -like '*input_agent.py*') {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
            Write-Host "Stopped old input_agent.py (PID $($_.ProcessId))"
            $Stopped++
        }
    } catch {
    }
}

if ($Stopped -gt 0) {
    Start-Sleep -Seconds 1
}

Write-Host "Starting Scheduled Task $TaskName ..." -ForegroundColor Cyan
Start-ScheduledTask -TaskName $TaskName
if ($ControlTask) {
    Write-Host "Starting Scheduled Task $ControlTaskName ..." -ForegroundColor Cyan
    Start-ScheduledTask -TaskName $ControlTaskName
}

function Test-LocalTcpPort {
    param([string]$TargetHost = '127.0.0.1', [int]$Port = 1984, [int]$TimeoutMs = 500)
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect($TargetHost, $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $client.EndConnect($ar)
        return $true
    } catch {
        return $false
    } finally {
        if ($client -ne $null) { try { $client.Close() } catch {} }
    }
}

# Wait up to 15s for go2rtc.exe PID AND 127.0.0.1:1984 TCP readiness
$FoundProc = $null
$PortReady = $false
for ($i = 0; $i -lt 15; $i++) {
    Start-Sleep -Seconds 1
    if (-not $FoundProc) {
        $FoundProc = Get-Process -Name 'go2rtc' -ErrorAction SilentlyContinue | Where-Object {
            try { $_.Path -and $_.Path.ToLower() -eq $Go2RtcExe } catch { $false }
        } | Select-Object -First 1
    }
    if ($FoundProc) {
        $PortReady = Test-LocalTcpPort -TargetHost '127.0.0.1' -Port 1984 -TimeoutMs 500
        if ($PortReady) { break }
    }
}

if ($FoundProc -and $PortReady) {
    Write-Host "Restart complete! go2rtc.exe is running (PID $($FoundProc.Id)) and 127.0.0.1:1984 is ready." -ForegroundColor Green
    if ($ControlTask) {
        $CtrlReady = Test-LocalTcpPort -TargetHost '127.0.0.1' -Port 1985 -TimeoutMs 500
        if ($CtrlReady) {
            Write-Host "RemoteDeskInputAgent is listening on 127.0.0.1:1985." -ForegroundColor Green
        } else {
            Write-Host "WARN: RemoteDeskInputAgent port 1985 not ready yet; check logs\control_launch.log." -ForegroundColor Yellow
        }
    }
    Write-Host "Refresh your browser (Ctrl+F5): http://127.0.0.1:1984" -ForegroundColor Cyan
} elseif ($FoundProc) {
    Write-Host "WARN: go2rtc.exe is running (PID $($FoundProc.Id)), but 127.0.0.1:1984 did not respond within 15s." -ForegroundColor Yellow
} else {
    Write-Host "WARN: Task started, but go2rtc.exe was not detected after 15s. Check logs\launch.log." -ForegroundColor Yellow
}
