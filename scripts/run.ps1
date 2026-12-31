$ErrorActionPreference = 'Stop'

$RootDir = Split-Path -Parent $PSScriptRoot
$Go2RtcExe = Join-Path $RootDir 'bin\go2rtc\go2rtc.exe'
$ConfigPath = Join-Path $RootDir 'go2rtc.yaml'

if (-not (Test-Path $Go2RtcExe)) {
    throw "go2rtc.exe not found at $Go2RtcExe. Run .\scripts\setup_go2rtc.ps1 first."
}
if (-not (Test-Path $ConfigPath)) {
    throw "go2rtc.yaml not found at $ConfigPath. Run .\scripts\setup_go2rtc.ps1 first."
}

# Validate api.password is not empty or placeholder
$InApi = $false
$ApiListen = ''
$ApiPass = ''
foreach ($line in (Get-Content -Path $ConfigPath -Encoding UTF8)) {
    if ($line -match '^api\s*:') {
        $InApi = $true
        continue
    }
    if ($InApi -and $line -match '^\S') {
        $InApi = $false
        continue
    }
    if ($InApi) {
        if ($line -match '^\s+listen\s*:\s*"?([^"#\r\n]+)"?') {
            $ApiListen = $Matches[1].Trim()
        } elseif ($line -match '^\s+password\s*:\s*"?([^"#\r\n]+)"?') {
            $ApiPass = $Matches[1].Trim()
        }
    }
}

if ([string]::IsNullOrWhiteSpace($ApiPass) -or $ApiPass.ToLower() -eq 'change-me-now') {
    throw "Refusing to start go2rtc: api.password in go2rtc.yaml is empty or still 'change-me-now'. Please set a strong password first."
}

Write-Host "Access URLs:" -ForegroundColor Cyan
Write-Host "  Local:     http://127.0.0.1:1984"
if ($ApiListen -like '127.0.0.1:*') {
    Write-Host "  Note:      api.listen is loopback-only ($ApiListen), intended for Tailscale Serve / local proxy." -ForegroundColor Green
} else {
    try {
        $Ips = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' }
        foreach ($addr in $Ips) {
            $Tag = if ($addr.IPAddress -match '^100\.(6[4-9]|[7-9]\d|1[0-1]\d|12[0-7])\.') { 'Tailscale' } else { 'LAN      ' }
            Write-Host "  ${Tag}: http://$($addr.IPAddress):1984"
        }
    } catch {
    }
}
Write-Host ""
Write-Host "Press Ctrl+C to stop go2rtc." -ForegroundColor Yellow
Write-Host ""

Push-Location $RootDir
$PrevEap = $ErrorActionPreference
try {
    $ErrorActionPreference = 'Continue'
    & $Go2RtcExe -config $ConfigPath
} finally {
    $ErrorActionPreference = $PrevEap
    Pop-Location
}
