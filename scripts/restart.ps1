$ErrorActionPreference = 'Stop'

# Check Administrator privileges
$Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$Principal = New-Object Security.Principal.WindowsPrincipal($Identity)
if (-not $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Please run this script in an elevated (Administrator) PowerShell window."
}

$RootDir = Split-Path -Parent $PSScriptRoot
$Go2RtcExe = (Join-Path $RootDir 'bin\go2rtc\go2rtc.exe').ToLower()
$TaskName = 'RemoteDeskGo2RTC'

$Task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if (-not $Task) {
    throw "Scheduled Task '$TaskName' not found. Run .\scripts\install_autostart.ps1 first."
}

Write-Host "Stopping Scheduled Task $TaskName ..." -ForegroundColor Cyan
Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue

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
if ($Stopped -gt 0) {
    Start-Sleep -Seconds 1
}

Write-Host "Starting Scheduled Task $TaskName ..." -ForegroundColor Cyan
Start-ScheduledTask -TaskName $TaskName

# Wait up to 20s for go2rtc.exe (auto_update.ps1 may run briefly before launching go2rtc)
$FoundProc = $null
for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep -Seconds 1
    $FoundProc = Get-Process -Name 'go2rtc' -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -and $_.Path.ToLower() -eq $Go2RtcExe } catch { $false }
    } | Select-Object -First 1
    if ($FoundProc) { break }
}

if ($FoundProc) {
    Write-Host "Restart complete! go2rtc.exe is running (PID $($FoundProc.Id))." -ForegroundColor Green
    Write-Host "Refresh your browser (Ctrl+F5): http://127.0.0.1:1984" -ForegroundColor Cyan
} else {
    Write-Host "WARN: Task started, but go2rtc.exe was not detected after 20s." -ForegroundColor Yellow
    Write-Host "If auto-update is still running, wait a few seconds or check logs\update.log." -ForegroundColor Yellow
}
