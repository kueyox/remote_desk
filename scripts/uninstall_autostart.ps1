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
if ($Task) {
    Write-Host "Stopping and removing Scheduled Task $TaskName ..." -ForegroundColor Cyan
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}

# Stop any running go2rtc.exe launched from this project folder
Get-Process -Name 'go2rtc' -ErrorAction SilentlyContinue | ForEach-Object {
    try {
        if ($_.Path -and $_.Path.ToLower() -eq $Go2RtcExe) {
            Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
            Write-Host "Stopped go2rtc.exe (PID $($_.Id))"
        }
    } catch {
    }
}

foreach ($Name in @(
    'RemoteDesk go2rtc Web (TCP 1984)',
    'RemoteDesk go2rtc WebRTC (UDP 8555)',
    'RemoteDesk go2rtc WebRTC (TCP 8555)',
    'RemoteDesk Web (TCP 8080)',
    'RemoteDesk WebRTC (UDP 8189)',
    'RemoteDesk WebRTC (TCP 8189)'
)) {
    Remove-NetFirewallRule -DisplayName $Name -ErrorAction SilentlyContinue
}

Write-Host "Uninstall complete." -ForegroundColor Green
