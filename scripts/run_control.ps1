param(
    [switch]$InitConfig,
    [switch]$Direct,
    [switch]$ForceNewToken
)

$ErrorActionPreference = 'Stop'

$RootDir = Split-Path -Parent $PSScriptRoot
$VenvPython = Join-Path $RootDir '.venv\Scripts\python.exe'
$AgentScript = Join-Path $RootDir 'scripts\input_agent.py'
$ExamplePath = Join-Path $RootDir 'control.example.json'
$ConfigPath = Join-Path $RootDir 'control.json'

function New-UrlSafeToken {
    param([int]$NumBytes = 32)
    $bytes = New-Object byte[] $NumBytes
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    return ([Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_'))
}

if ($InitConfig) {
    $ExistingToken = ''
    if (Test-Path $ConfigPath) {
        try {
            $oldCfg = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($oldCfg.token -and $oldCfg.token -ne 'change-this-control-token' -and $oldCfg.token -ne 'change-me-now') {
                $ExistingToken = [string]$oldCfg.token
            }
        } catch {
        }
        $backup = "$ConfigPath.bak"
        Copy-Item -Path $ConfigPath -Destination $backup -Force
        Write-Host "Backed up existing control.json to $backup" -ForegroundColor Yellow
    }

    $template = Get-Content -Path $ExamplePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $PreservedToken = $false
    if ($ExistingToken -and -not $ForceNewToken) {
        $Token = $ExistingToken
        $PreservedToken = $true
    } else {
        $Token = New-UrlSafeToken -NumBytes 32
    }

    $ListenHost = if ($Direct) { '0.0.0.0' } else { '127.0.0.1' }
    $template.enabled = $true
    $template.listen_host = $ListenHost
    $template.listen_port = 1985
    $template.token = $Token

    $Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $JsonOut = $template | ConvertTo-Json -Depth 5
    [System.IO.File]::WriteAllText($ConfigPath, $JsonOut + "`n", $Utf8NoBom)

    Write-Host "Created $ConfigPath (enabled=true, listen=${ListenHost}:1985)" -ForegroundColor Green
    Write-Host ""
    if ($PreservedToken) {
        Write-Host "Preserved existing remote control token from previous control.json." -ForegroundColor Green
    } else {
        Write-Host "IMPORTANT: Save your remote control token (NOT the go2rtc viewing password):" -ForegroundColor Yellow
        Write-Host "  $Token" -ForegroundColor Cyan
    }
    Write-Host ""
    if ($Direct) {
        Write-Host "Direct HTTP/WS mode enabled (no HTTPS/WSS or Tailscale Serve required):" -ForegroundColor Green
        Write-Host "  Enable autostart (Admin): .\scripts\install_autostart.ps1 -EnableControl -DisableSleep"
        Write-Host "  Open browser:             http://<Tailscale_IP>:1984 (WebSocket auto-connects to ws://<Tailscale_IP>:1985/control/v1)"
    } else {
        Write-Host "Recommended Tailscale Serve two-path routing (same-origin HTTPS/WSS, zero extra open ports):" -ForegroundColor Green
        Write-Host "  tailscale serve --bg --set-path / http://127.0.0.1:1984"
        Write-Host "  tailscale serve --bg --set-path /control/v1 http://127.0.0.1:1985/control/v1"
        Write-Host ""
        Write-Host "Or direct HTTP/WS mode: .\scripts\run_control.ps1 -InitConfig -Direct"
    }
    Write-Host ""
    Write-Host "Start foreground: .\scripts\run_control.ps1"
    exit 0
}

if (-not (Test-Path $VenvPython)) {
    throw ".venv python not found at $VenvPython. Run .\scripts\setup_go2rtc.ps1 first."
}
if (-not (Test-Path $AgentScript)) {
    throw "input_agent.py not found at $AgentScript."
}
if (-not (Test-Path $ConfigPath)) {
    throw "control.json not found. Run .\scripts\run_control.ps1 -InitConfig first."
}

$cfg = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
if (-not $cfg.enabled) {
    throw "control.json has enabled=false. Edit control.json or run .\scripts\run_control.ps1 -InitConfig."
}
if ([string]::IsNullOrWhiteSpace($cfg.token) -or $cfg.token -eq 'change-this-control-token') {
    throw "control.json token is empty or placeholder. Run .\scripts\run_control.ps1 -InitConfig."
}

Push-Location $RootDir
$PrevEap = $ErrorActionPreference
try {
    $ErrorActionPreference = 'Continue'
    & $VenvPython $AgentScript --config $ConfigPath
} finally {
    $ErrorActionPreference = $PrevEap
    Pop-Location
}
