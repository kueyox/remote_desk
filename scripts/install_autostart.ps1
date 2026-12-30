param(
    [switch]$DisableSleep
)

$ErrorActionPreference = 'Stop'

# Check Administrator privileges
$Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$Principal = New-Object Security.Principal.WindowsPrincipal($Identity)
if (-not $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Please run this script in an elevated (Administrator) PowerShell window."
}

$RootDir = Split-Path -Parent $PSScriptRoot
$Go2RtcExe = Join-Path $RootDir 'bin\go2rtc\go2rtc.exe'
$VbsPath = Join-Path $RootDir 'scripts\launch_hidden.vbs'
$TaskName = 'RemoteDeskGo2RTC'

if (-not (Test-Path $Go2RtcExe)) {
    throw "go2rtc.exe not found at $Go2RtcExe. Run .\scripts\setup_go2rtc.ps1 first."
}

# Clean up legacy service/task from the previous MediaMTX setup if present
$LegacyTask = Get-ScheduledTask -TaskName 'RemoteDeskCaptureAgent' -ErrorAction SilentlyContinue
if ($LegacyTask) {
    Stop-ScheduledTask -TaskName 'RemoteDeskCaptureAgent' -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName 'RemoteDeskCaptureAgent' -Confirm:$false
}
$LegacySvc = Get-Service -Name 'RemoteDeskCore' -ErrorAction SilentlyContinue
if ($LegacySvc) {
    if ($LegacySvc.Status -ne 'Stopped') {
        Stop-Service -Name 'RemoteDeskCore' -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }
    & sc.exe delete 'RemoteDeskCore' | Out-Null
}

# Register hidden AtLogon Scheduled Task (Session 1 so screen, camera, and WASAPI audio work)
$CurrentUser = "$env:USERDOMAIN\$env:USERNAME"
Write-Host "Registering Scheduled Task $TaskName for $CurrentUser ..." -ForegroundColor Cyan

$Action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "//B `"$VbsPath`"" -WorkingDirectory $RootDir
$Trigger = New-ScheduledTaskTrigger -AtLogOn -User $CurrentUser
$TaskPrincipal = New-ScheduledTaskPrincipal -UserId $CurrentUser -LogonType Interactive -RunLevel Highest
$Settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 5 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $TaskName -Action $Action -Trigger $Trigger -Principal $TaskPrincipal -Settings $Settings -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName
Write-Host "Started Scheduled Task: $TaskName" -ForegroundColor Green

# Configure Windows Firewall inbound rules (Web UI/API 1984, WebRTC 8555)
Write-Host "Configuring Windows Firewall rules..." -ForegroundColor Cyan
$Rules = @(
    @{ Name = 'RemoteDesk go2rtc Web (TCP 1984)'; Protocol = 'TCP'; Port = 1984 },
    @{ Name = 'RemoteDesk go2rtc WebRTC (UDP 8555)'; Protocol = 'UDP'; Port = 8555 },
    @{ Name = 'RemoteDesk go2rtc WebRTC (TCP 8555)'; Protocol = 'TCP'; Port = 8555 }
)
foreach ($r in $Rules) {
    Remove-NetFirewallRule -DisplayName $r.Name -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName $r.Name -Direction Inbound -Action Allow -Protocol $r.Protocol -LocalPort $r.Port -Profile Any | Out-Null
}

if ($DisableSleep) {
    Write-Host "Disabling AC sleep/hibernate for unattended remote access..." -ForegroundColor Cyan
    & powercfg /change standby-timeout-ac 0
    & powercfg /change hibernate-timeout-ac 0
}

Write-Host ""
Write-Host "Autostart installation complete!" -ForegroundColor Green
Write-Host "  - Scheduled Task: $TaskName (hidden at user logon)"
Write-Host "  - Web Console:    http://127.0.0.1:1984 (or via Tailscale/ZeroTier IP)"
Write-Host "  - Firewall rules: TCP 1984, UDP/TCP 8555"
if (-not $DisableSleep) {
    Write-Host "  - Tip (home PCs): re-run with -DisableSleep (or run 'powercfg /change standby-timeout-ac 0')" -ForegroundColor Yellow
    Write-Host "                    so Windows does not sleep while you are away." -ForegroundColor Yellow
}
