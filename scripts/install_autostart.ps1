param(
    [switch]$DisableSleep,
    [string[]]$AllowedRemoteAddress = @('100.64.0.0/10', 'LocalSubnet'),
    [switch]$LocalOnlyWeb,
    [switch]$SkipTailscaleServe,
    [switch]$EnableControl,
    [switch]$ControlLimitedPrivilege
)

$ErrorActionPreference = 'Stop'

function Invoke-TailscaleCommand {
    param(
        [string]$FilePath,
        [string]$Arguments,
        [int]$TimeoutSec = 15
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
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

# Check Administrator privileges
$Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$Principal = New-Object Security.Principal.WindowsPrincipal($Identity)
if (-not $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Please run this script in an elevated (Administrator) PowerShell window."
}

$RootDir = Split-Path -Parent $PSScriptRoot
$Go2RtcExe = Join-Path $RootDir 'bin\go2rtc\go2rtc.exe'
$ConfigPath = Join-Path $RootDir 'go2rtc.yaml'
$ControlCfgPath = Join-Path $RootDir 'control.json'
$VbsPath = Join-Path $RootDir 'scripts\launch_hidden.vbs'
$ControlVbsPath = Join-Path $RootDir 'scripts\launch_control_hidden.vbs'
$LogsDir = Join-Path $RootDir 'logs'
$PowerBackupPath = Join-Path $LogsDir 'power_backup.json'
$TaskName = 'RemoteDeskGo2RTC'
$ControlTaskName = 'RemoteDeskInputAgent'

if (-not (Test-Path $Go2RtcExe)) {
    throw "go2rtc.exe not found at $Go2RtcExe. Run .\scripts\setup_go2rtc.ps1 first."
}
if (-not (Test-Path $ConfigPath)) {
    throw "go2rtc.yaml not found at $ConfigPath. Run .\scripts\setup_go2rtc.ps1 first."
}

# Validate go2rtc.yaml password before touching firewall or tasks
$InApi = $false
$ApiPass = ''
foreach ($line in (Get-Content -Path $ConfigPath -Encoding UTF8)) {
    if ($line -match '^api\s*:') { $InApi = $true; continue }
    if ($InApi -and $line -match '^\S') { $InApi = $false; continue }
    if ($InApi -and $line -match '^\s+password\s*:\s*"?([^"#\r\n]+)"?') {
        $ApiPass = $Matches[1].Trim()
    }
}
if ([string]::IsNullOrWhiteSpace($ApiPass) -or $ApiPass.ToLower() -eq 'change-me-now') {
    throw "Refusing to install autostart: api.password in go2rtc.yaml is empty or 'change-me-now'."
}

if ($EnableControl) {
    if (-not (Test-Path $ControlCfgPath)) {
        throw "control.json not found. Run .\scripts\run_control.ps1 -InitConfig first."
    }
    $CtrlCfg = Get-Content -Path $ControlCfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $CtrlCfg.enabled) {
        throw "control.json has enabled=false."
    }
    if ([string]::IsNullOrWhiteSpace($CtrlCfg.token) -or $CtrlCfg.token -eq 'change-this-control-token') {
        throw "control.json token is empty or still placeholder."
    }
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
    $PrevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & sc.exe delete 'RemoteDeskCore' | Out-Null
    } finally {
        $ErrorActionPreference = $PrevEap
    }
}

# 1. Configure Windows Firewall rules FIRST (restricted by -RemoteAddress)
Write-Host "Configuring Windows Firewall rules (allowed remote: $($AllowedRemoteAddress -join ', '))..." -ForegroundColor Cyan
$WebRuleName = 'RemoteDesk go2rtc Web (TCP 1984)'
Remove-NetFirewallRule -DisplayName $WebRuleName -ErrorAction SilentlyContinue
if (-not $LocalOnlyWeb) {
    New-NetFirewallRule -DisplayName $WebRuleName -Direction Inbound -Action Allow -Protocol TCP -LocalPort 1984 -RemoteAddress $AllowedRemoteAddress -Profile Any | Out-Null
} else {
    Write-Host "  Skipping TCP 1984 inbound rule (-LocalOnlyWeb enabled; use Tailscale Serve)." -ForegroundColor Green
}

$MediaRules = @(
    @{ Name = 'RemoteDesk go2rtc WebRTC (UDP 8555)'; Protocol = 'UDP'; Port = 8555 },
    @{ Name = 'RemoteDesk go2rtc WebRTC (TCP 8555)'; Protocol = 'TCP'; Port = 8555 }
)
foreach ($r in $MediaRules) {
    Remove-NetFirewallRule -DisplayName $r.Name -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName $r.Name -Direction Inbound -Action Allow -Protocol $r.Protocol -LocalPort $r.Port -RemoteAddress $AllowedRemoteAddress -Profile Any | Out-Null
}

$ControlRuleName = 'RemoteDesk InputAgent (TCP 1985)'
Remove-NetFirewallRule -DisplayName $ControlRuleName -ErrorAction SilentlyContinue
if ($EnableControl -and -not $LocalOnlyWeb) {
    New-NetFirewallRule -DisplayName $ControlRuleName -Direction Inbound -Action Allow -Protocol TCP -LocalPort 1985 -RemoteAddress $AllowedRemoteAddress -Profile Any | Out-Null
    Write-Host "  Allowed TCP 1985 inbound rule for direct WS remote control." -ForegroundColor Green
} elseif ($EnableControl -and $LocalOnlyWeb) {
    Write-Host "  Skipping TCP 1985 inbound rule (-LocalOnlyWeb enabled; use Tailscale Serve)." -ForegroundColor Green
}

# 2. Optional AC sleep backup & disable
if ($DisableSleep) {
    New-Item -ItemType Directory -Force -Path $LogsDir | Out-Null
    $GetAcMinutes = {
        param([string]$SubGroup, [string]$Setting)
        $PrevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $out = & powercfg /q SCHEME_CURRENT $SubGroup $Setting 2>$null
        } finally {
            $ErrorActionPreference = $PrevEap
        }
        foreach ($ln in $out) {
            if ($ln -match '0x([0-9a-fA-F]+)\s*$') {
                $sec = [Convert]::ToInt32($Matches[1], 16)
                return [int][Math]::Round($sec / 60.0)
            }
        }
        return $null
    }
    if (-not (Test-Path $PowerBackupPath)) {
        $standby = & $GetAcMinutes 'SUB_SLEEP' 'STANDBYIDLE'
        $hibernate = & $GetAcMinutes 'SUB_SLEEP' 'HIBERNATEIDLE'
        $backupObj = @{
            standby_ac_minutes   = $standby
            hibernate_ac_minutes = $hibernate
            saved_at             = (Get-Date -Format 'o')
        }
        $Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($PowerBackupPath, ($backupObj | ConvertTo-Json) + "`n", $Utf8NoBom)
        Write-Host "Backed up previous AC power timeouts to $PowerBackupPath" -ForegroundColor Green
    }
    Write-Host "Disabling AC sleep/hibernate for unattended remote access..." -ForegroundColor Cyan
    $PrevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & powercfg /change standby-timeout-ac 0
        & powercfg /change hibernate-timeout-ac 0
    } finally {
        $ErrorActionPreference = $PrevEap
    }
}

# 3. Register and start go2rtc Scheduled Task (Session 1 Interactive)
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

# 4. Optional RemoteDeskInputAgent Scheduled Task (Branch B remote control)
if ($EnableControl) {
    $CtrlRunLevel = if ($ControlLimitedPrivilege) { 'Limited' } else { 'Highest' }
    Write-Host "Registering Scheduled Task $ControlTaskName (RunLevel=$CtrlRunLevel)..." -ForegroundColor Cyan
    $CtrlAction = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "//B `"$ControlVbsPath`"" -WorkingDirectory $RootDir
    $CtrlPrincipal = New-ScheduledTaskPrincipal -UserId $CurrentUser -LogonType Interactive -RunLevel $CtrlRunLevel
    Register-ScheduledTask -TaskName $ControlTaskName -Action $CtrlAction -Trigger $Trigger -Principal $CtrlPrincipal -Settings $Settings -Force | Out-Null
    Start-ScheduledTask -TaskName $ControlTaskName
    Write-Host "Started Scheduled Task: $ControlTaskName" -ForegroundColor Green
    if ($CtrlRunLevel -eq 'Limited') {
        Write-Host "  Note: Limited privilege cannot control elevated (Admin) windows due to Windows UIPI." -ForegroundColor Yellow
    } else {
        Write-Host "  Note: Highest privilege allows controlling Admin windows (still cannot control UAC/Win+L secure desktop)." -ForegroundColor Yellow
    }
}

# 5. Optional automatic Tailscale Serve persistent routing (--bg) when -LocalOnlyWeb is used
if ($LocalOnlyWeb -and -not $SkipTailscaleServe) {
    Write-Host "Configuring Tailscale Serve persistent routes (--bg)..." -ForegroundColor Cyan
    $TsCmd = Get-Command tailscale -ErrorAction SilentlyContinue
    if (-not $TsCmd) {
        Write-Host "WARN: 'tailscale' command not found in PATH. Run these manually after installing Tailscale:" -ForegroundColor Yellow
        Write-Host "  tailscale serve --bg --set-path / http://127.0.0.1:1984"
        if ($EnableControl) {
            Write-Host "  tailscale serve --bg --set-path /control/v1 http://127.0.0.1:1985/control/v1"
        }
    } else {
        $TsExe = $TsCmd.Source
        $ServeRoutes = @('serve --bg --set-path / http://127.0.0.1:1984')
        if ($EnableControl) {
            $ServeRoutes += 'serve --bg --set-path /control/v1 http://127.0.0.1:1985/control/v1'
        }
        $ServeOk = $true
        foreach ($routeArgs in $ServeRoutes) {
            $res = Invoke-TailscaleCommand -FilePath $TsExe -Arguments $routeArgs -TimeoutSec 15
            if ($res.TimedOut -or $res.ExitCode -ne 0) {
                $ServeOk = $false
                Write-Host "WARN: tailscale $routeArgs failed (timeout=$($res.TimedOut), rc=$($res.ExitCode))." -ForegroundColor Yellow
                if ($res.StdOut) { Write-Host $res.StdOut -ForegroundColor Yellow }
                if ($res.StdErr) { Write-Host $res.StdErr -ForegroundColor Yellow }
                break
            }
        }
        if ($ServeOk) {
            Write-Host "Tailscale Serve configured (persists across reboots)." -ForegroundColor Green
            $statusRes = Invoke-TailscaleCommand -FilePath $TsExe -Arguments 'serve status' -TimeoutSec 15
            if (-not $statusRes.TimedOut -and $statusRes.ExitCode -eq 0 -and $statusRes.StdOut) {
                Write-Host $statusRes.StdOut -ForegroundColor Cyan
            }
        } else {
            Write-Host "Tip: If Serve is not yet enabled on your tailnet, open the activation URL above once in your browser, then re-run this install command." -ForegroundColor Yellow
        }
    }
}

Write-Host ""
Write-Host "Autostart installation complete!" -ForegroundColor Green
Write-Host "  - go2rtc task:    $TaskName (direct launch; no boot-time auto-update)"
if ($EnableControl) {
    $CtrlPortNote = if ($LocalOnlyWeb) { '127.0.0.1:1985; pair with Tailscale Serve' } else { 'TCP 1985; direct WS mode' }
    Write-Host "  - control task:   $ControlTaskName ($CtrlPortNote)"
}
Write-Host "  - Firewall scope: $($AllowedRemoteAddress -join ', ')"
Write-Host "  - Update later:   .\scripts\update.ps1 -Restart"
