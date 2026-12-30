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

Write-Host "Access URLs:" -ForegroundColor Cyan
Write-Host "  Local:     http://127.0.0.1:1984"
try {
    $Ips = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' }
    foreach ($addr in $Ips) {
        $Tag = if ($addr.IPAddress -match '^100\.(6[4-9]|[7-9]\d|1[0-1]\d|12[0-7])\.') { 'Tailscale' } else { 'LAN      ' }
        Write-Host "  ${Tag}: http://$($addr.IPAddress):1984"
    }
} catch {
}
Write-Host ""
Write-Host "Default auth is configured in go2rtc.yaml (admin / change-me-now)." -ForegroundColor Yellow
Write-Host "Press Ctrl+C to stop go2rtc." -ForegroundColor Yellow
Write-Host ""

Push-Location $RootDir
try {
    & $Go2RtcExe -config $ConfigPath
} finally {
    Pop-Location
}
