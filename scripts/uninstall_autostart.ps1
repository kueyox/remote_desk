param(
    [switch]$RestoreSleep
)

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
$PowerBackupPath = Join-Path $RootDir 'logs\power_backup.json'

foreach ($TaskName in @('RemoteDeskInputAgent', 'RemoteDeskGo2RTC')) {
    $Task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($Task) {
        Write-Host "Stopping and removing Scheduled Task $TaskName ..." -ForegroundColor Cyan
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
}

# Stop project-owned go2rtc.exe
Get-Process -Name 'go2rtc' -ErrorAction SilentlyContinue | ForEach-Object {
    try {
        if ($_.Path -and $_.Path.ToLower() -eq $Go2RtcExe) {
            Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
            Write-Host "Stopped go2rtc.exe (PID $($_.Id))"
        }
    } catch {
    }
}

# Stop project-owned input_agent.py
Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue | ForEach-Object {
    try {
        if ($_.ExecutablePath -and $_.ExecutablePath.ToLower() -eq $VenvPython -and $_.CommandLine -like '*input_agent.py*') {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
            Write-Host "Stopped input_agent.py (PID $($_.ProcessId))"
        }
    } catch {
    }
}

foreach ($Name in @(
    'RemoteDesk go2rtc Web (TCP 1984)',
    'RemoteDesk go2rtc WebRTC (UDP 8555)',
    'RemoteDesk go2rtc WebRTC (TCP 8555)',
    'RemoteDesk InputAgent (TCP 1985)',
    'RemoteDesk Web (TCP 8080)',
    'RemoteDesk WebRTC (UDP 8189)',
    'RemoteDesk WebRTC (TCP 8189)'
)) {
    Remove-NetFirewallRule -DisplayName $Name -ErrorAction SilentlyContinue
}

# Best-effort cleanup of Tailscale Serve routes configured by install_autostart.ps1
$TsCmd = Get-Command tailscale -ErrorAction SilentlyContinue
if ($TsCmd) {
    $TsExe = $TsCmd.Source
    foreach ($offArgs in @('serve --set-path / off', 'serve --set-path /control/v1 off')) {
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $TsExe
            $psi.Arguments = $offArgs
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $proc = New-Object System.Diagnostics.Process
            $proc.StartInfo = $psi
            try {
                [void]$proc.Start()
                $outTask = $proc.StandardOutput.ReadToEndAsync()
                $errTask = $proc.StandardError.ReadToEndAsync()
                if (-not $proc.WaitForExit(15000)) {
                    try { $proc.Kill() } catch {}
                } else {
                    [void]$outTask.Wait(1000)
                    [void]$errTask.Wait(1000)
                    if ($proc.ExitCode -eq 0) {
                        Write-Host "Cleared Tailscale route: tailscale $offArgs" -ForegroundColor Cyan
                    }
                }
            } finally {
                try { $proc.Dispose() } catch {}
            }
        } catch {
        }
    }
}

if ($RestoreSleep) {
    if (Test-Path $PowerBackupPath) {
        $backup = Get-Content -Path $PowerBackupPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $PrevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            if ($null -ne $backup.standby_ac_minutes) {
                & powercfg /change standby-timeout-ac $backup.standby_ac_minutes
                Write-Host "Restored AC standby timeout to $($backup.standby_ac_minutes) min." -ForegroundColor Green
            }
            if ($null -ne $backup.hibernate_ac_minutes) {
                & powercfg /change hibernate-timeout-ac $backup.hibernate_ac_minutes
                Write-Host "Restored AC hibernate timeout to $($backup.hibernate_ac_minutes) min." -ForegroundColor Green
            }
        } finally {
            $ErrorActionPreference = $PrevEap
        }
    } else {
        Write-Host "WARN: Power backup file not found at $PowerBackupPath; skipping sleep restore." -ForegroundColor Yellow
    }
}

Write-Host "Uninstall complete." -ForegroundColor Green
