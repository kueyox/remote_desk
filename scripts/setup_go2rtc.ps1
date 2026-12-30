param(
    [switch]$ResetConfig
)

$ErrorActionPreference = 'Stop'

$RootDir = Split-Path -Parent $PSScriptRoot
$VenvDir = Join-Path $RootDir '.venv'
$VenvPython = Join-Path $VenvDir 'Scripts\python.exe'
$ReqFile = Join-Path $RootDir 'requirements.txt'
$Go2RtcDir = Join-Path $RootDir 'bin\go2rtc'
$Go2RtcExe = Join-Path $Go2RtcDir 'go2rtc.exe'
$FfmpegDir = Join-Path $RootDir 'bin\ffmpeg'
$FfmpegExe = Join-Path $FfmpegDir 'ffmpeg.exe'
$ConfigPath = Join-Path $RootDir 'go2rtc.yaml'

New-Item -ItemType Directory -Force -Path $Go2RtcDir, $FfmpegDir | Out-Null

# 1. Reuse or create .venv with pyaudiowpatch
if (-not (Test-Path $VenvPython)) {
    $SysPython = Get-Command python -ErrorAction SilentlyContinue
    if (-not $SysPython) { throw "Python 3.10+ not found in PATH." }
    Write-Host "[1/4] Creating Python virtual environment (.venv)..." -ForegroundColor Cyan
    & $SysPython.Source -m venv $VenvDir
    if ($LASTEXITCODE -ne 0) { throw "Failed to create venv." }
    & $VenvPython -m pip install -r $ReqFile
} else {
    Write-Host "[1/4] Reusing existing .venv." -ForegroundColor Green
}

# 2. Reuse or download FFmpeg
if ((Test-Path $FfmpegExe) -or (Get-Command ffmpeg -ErrorAction SilentlyContinue)) {
    Write-Host "[2/4] Reusing existing FFmpeg." -ForegroundColor Green
} else {
    Write-Host "[2/4] Downloading FFmpeg (Windows essentials)..." -ForegroundColor Cyan
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $FfZip = Join-Path $env:TEMP 'ffmpeg_essentials.zip'
        $FfExtract = Join-Path $env:TEMP 'ffmpeg_extract'
        if (Test-Path $FfExtract) { Remove-Item -Recurse -Force $FfExtract }
        Invoke-WebRequest -Uri 'https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip' -OutFile $FfZip -TimeoutSec 120
        Expand-Archive -Path $FfZip -DestinationPath $FfExtract -Force
        $FoundFf = Get-ChildItem -Path $FfExtract -Recurse -Filter 'ffmpeg.exe' | Select-Object -First 1
        if (-not $FoundFf) { throw "ffmpeg.exe not found in archive." }
        Copy-Item -Path $FoundFf.FullName -Destination $FfmpegExe -Force
        Remove-Item -Force $FfZip -ErrorAction SilentlyContinue
        Remove-Item -Recurse -Force $FfExtract -ErrorAction SilentlyContinue
        Write-Host "FFmpeg installed: $FfmpegExe" -ForegroundColor Green
    } catch {
        Write-Host "WARN: Failed to download FFmpeg: $($_.Exception.Message)" -ForegroundColor Yellow
        Write-Host "Manual fallback: winget install Gyan.FFmpeg.Essentials" -ForegroundColor Yellow
        Write-Host "or place ffmpeg.exe into: $FfmpegDir" -ForegroundColor Yellow
    }
}

# 3. Download go2rtc (Windows amd64)
if (Test-Path $Go2RtcExe) {
    Write-Host "[3/4] go2rtc already exists: $Go2RtcExe" -ForegroundColor Green
} else {
    Write-Host "[3/4] Downloading go2rtc (Windows amd64)..." -ForegroundColor Cyan
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $Release = Invoke-RestMethod -Uri 'https://api.github.com/repos/AlexxIT/go2rtc/releases/latest' -Headers @{ 'User-Agent' = 'remote-desk-go2rtc' } -TimeoutSec 20
        $Asset = $Release.assets | Where-Object { $_.name -match 'go2rtc_win64\.zip$' } | Select-Object -First 1
        if (-not $Asset) {
            $Asset = $Release.assets | Where-Object { $_.name -match 'win64.*\.exe$' } | Select-Object -First 1
        }
        if (-not $Asset) { throw "Could not find Windows amd64 asset in latest go2rtc release." }

        if ($Asset.name -match '\.zip$') {
            $ZipPath = Join-Path $env:TEMP 'go2rtc_win64.zip'
            $ExtractDir = Join-Path $env:TEMP 'go2rtc_extract'
            if (Test-Path $ExtractDir) { Remove-Item -Recurse -Force $ExtractDir }
            Invoke-WebRequest -Uri $Asset.browser_download_url -OutFile $ZipPath -TimeoutSec 60
            Expand-Archive -Path $ZipPath -DestinationPath $ExtractDir -Force
            $FoundExe = Get-ChildItem -Path $ExtractDir -Recurse -Filter 'go2rtc*.exe' | Select-Object -First 1
            if (-not $FoundExe) { throw "go2rtc.exe not found in zip archive." }
            Copy-Item -Path $FoundExe.FullName -Destination $Go2RtcExe -Force
            Remove-Item -Force $ZipPath -ErrorAction SilentlyContinue
            Remove-Item -Recurse -Force $ExtractDir -ErrorAction SilentlyContinue
        } else {
            Invoke-WebRequest -Uri $Asset.browser_download_url -OutFile $Go2RtcExe -TimeoutSec 60
        }
        Write-Host "go2rtc installed: $Go2RtcExe ($($Release.tag_name))" -ForegroundColor Green
    } catch {
        Write-Host "WARN: Failed to auto-download go2rtc: $($_.Exception.Message)" -ForegroundColor Yellow
        Write-Host "Manual fallback: Download go2rtc_win64.zip from https://github.com/AlexxIT/go2rtc/releases" -ForegroundColor Yellow
        Write-Host "and extract go2rtc.exe into: $Go2RtcDir" -ForegroundColor Yellow
    }
}

# 4. Probe local devices, encoders, physical resolution, and active monitor count
Write-Host "[4/4] Probing local devices, display resolution, and H.264 encoders..." -ForegroundColor Cyan
$ProbeCode = @"
import ctypes, json, os, re, subprocess
from ctypes import wintypes

ffmpeg = r'bin/ffmpeg/ffmpeg.exe' if os.path.isfile(r'bin/ffmpeg/ffmpeg.exe') else 'ffmpeg'
env = {**os.environ, 'PYTHONUTF8': '1', 'PYTHONIOENCODING': 'utf-8'}
def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=10, env=env)

# Physical primary display resolution & active display count
class DEVMODEW(ctypes.Structure):
    _fields_ = [
        ('dmDeviceName', wintypes.WCHAR * 32), ('dmSpecVersion', wintypes.WORD),
        ('dmDriverVersion', wintypes.WORD), ('dmSize', wintypes.WORD),
        ('dmDriverExtra', wintypes.WORD), ('dmFields', wintypes.DWORD),
        ('dmPositionX', wintypes.LONG), ('dmPositionY', wintypes.LONG),
        ('dmDisplayOrientation', wintypes.DWORD), ('dmDisplayFixedOutput', wintypes.DWORD),
        ('dmColor', ctypes.c_short), ('dmDuplex', ctypes.c_short),
        ('dmYResolution', ctypes.c_short), ('dmTTOption', ctypes.c_short),
        ('dmCollate', ctypes.c_short), ('dmFormName', wintypes.WCHAR * 32),
        ('dmLogPixels', wintypes.WORD), ('dmBitsPerPel', wintypes.DWORD),
        ('dmPelsWidth', wintypes.DWORD), ('dmPelsHeight', wintypes.DWORD),
        ('dmDisplayFlags', wintypes.DWORD), ('dmDisplayFrequency', wintypes.DWORD),
    ]

class DISPLAY_DEVICEW(ctypes.Structure):
    _fields_ = [
        ('cb', wintypes.DWORD), ('DeviceName', wintypes.WCHAR * 32),
        ('DeviceString', wintypes.WCHAR * 128), ('StateFlags', wintypes.DWORD),
        ('DeviceID', wintypes.WCHAR * 128), ('DeviceKey', wintypes.WCHAR * 128),
    ]

disp_w, disp_h, disp_hz = 1920, 1080, 60
active_displays = 0
try:
    dm = DEVMODEW()
    dm.dmSize = ctypes.sizeof(DEVMODEW)
    if ctypes.windll.user32.EnumDisplaySettingsW(None, -1, ctypes.byref(dm)):
        disp_w, disp_h, disp_hz = int(dm.dmPelsWidth), int(dm.dmPelsHeight), int(dm.dmDisplayFrequency)
    idx = 0
    while True:
        dd = DISPLAY_DEVICEW()
        dd.cb = ctypes.sizeof(DISPLAY_DEVICEW)
        if not ctypes.windll.user32.EnumDisplayDevicesW(None, idx, ctypes.byref(dd), 0):
            break
        if dd.StateFlags & 0x1:  # DISPLAY_DEVICE_ATTACHED_TO_DESKTOP
            active_displays += 1
        idx += 1
except Exception:
    pass
if active_displays < 1:
    active_displays = 1

# Encoders
encoders = []
try:
    listed = run([ffmpeg, '-hide_banner', '-encoders']).stdout
    for enc in ('h264_nvenc', 'h264_qsv', 'h264_amf', 'libx264'):
        if f' {enc} ' in listed:
            t = run([ffmpeg, '-hide_banner', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=c=black:s=256x256:r=25:d=0.1', '-c:v', enc, '-pix_fmt', 'yuv420p', '-f', 'null', '-'])
            if t.returncode == 0:
                encoders.append(enc)
except Exception:
    pass

# DirectShow
dshow = {'video': [], 'audio': []}
try:
    out = run([ffmpeg, '-hide_banner', '-list_devices', 'true', '-f', 'dshow', '-i', 'dummy'])
    for line in (out.stderr + '\n' + out.stdout).splitlines():
        m = re.search(r'"([^"]+)"\s+\((video|audio)\)', line)
        if m:
            dshow[m.group(2)].append(m.group(1))
except Exception:
    pass

# Loopback
lb = {}
try:
    p = run([r'.venv/Scripts/python.exe', r'scripts/desktop_audio.py', '--list'])
    lb = json.loads(p.stdout) if p.returncode == 0 else {}
except Exception:
    pass

print(json.dumps({
    'encoders': encoders,
    'video': dshow['video'],
    'audio': dshow['audio'],
    'loopback': lb.get('devices', []),
    'display_width': disp_w,
    'display_height': disp_h,
    'display_hz': disp_hz,
    'active_displays': active_displays,
}, ensure_ascii=True))
"@

$ProbeJson = $null
Push-Location $RootDir
try {
    $RawProbe = & $VenvPython -c $ProbeCode
    if ($LASTEXITCODE -eq 0 -and $RawProbe) {
        $ProbeJson = ($RawProbe -join "`n") | ConvertFrom-Json
    }
} finally {
    Pop-Location
}

if ($ProbeJson) {
    Write-Host "  Primary display:  $($ProbeJson.display_width)x$($ProbeJson.display_height) @ $($ProbeJson.display_hz)Hz ($($ProbeJson.active_displays) active)"
    Write-Host "  Working encoders: $($ProbeJson.encoders -join ', ')"
    Write-Host "  Cameras:          $(if ($ProbeJson.video.Count) { $ProbeJson.video -join ', ' } else { '(none detected)' })"
    Write-Host "  Microphones:      $(if ($ProbeJson.audio.Count) { $ProbeJson.audio -join ', ' } else { '(none detected)' })"
    Write-Host "  WASAPI Loopback:  $(if ($ProbeJson.loopback.Count) { ($ProbeJson.loopback | ForEach-Object { $_.name }) -join ', ' } else { '(none detected)' })"
}

# Generate go2rtc.yaml only if missing or -ResetConfig specified
if ((-not (Test-Path $ConfigPath)) -or $ResetConfig) {
    $Enc = 'libx264'
    $Enc30 = '-c:v libx264 -preset ultrafast -tune zerolatency -profile:v baseline -bf 0 -g 30'
    $Enc20 = '-c:v libx264 -preset ultrafast -tune zerolatency -profile:v baseline -bf 0 -g 20'
    if ($ProbeJson -and $ProbeJson.encoders.Count -gt 0) {
        $Enc = $ProbeJson.encoders[0]
        if ($Enc -eq 'h264_nvenc') {
            $Enc30 = '-c:v h264_nvenc -preset p3 -tune ull -zerolatency 1 -rc cbr -bf 0 -g 30'
            $Enc20 = '-c:v h264_nvenc -preset p3 -tune ull -zerolatency 1 -rc cbr -bf 0 -g 20'
        } elseif ($Enc -eq 'h264_qsv') {
            $Enc30 = '-c:v h264_qsv -preset veryfast -bf 0 -g 30'
            $Enc20 = '-c:v h264_qsv -preset veryfast -bf 0 -g 20'
        } elseif ($Enc -eq 'h264_amf') {
            $Enc30 = '-c:v h264_amf -usage ultralowlatency -rc cbr -bf 0 -g 30'
            $Enc20 = '-c:v h264_amf -usage ultralowlatency -rc cbr -bf 0 -g 20'
        }
    }

    $DispW = if ($ProbeJson) { [int]$ProbeJson.display_width } else { 1920 }
    $DispCnt = if ($ProbeJson) { [int]$ProbeJson.active_displays } else { 1 }

    # Always use native physical display resolution for sharp desktop text; scale bitrate to match
    $MainVf = 'format=yuv420p,setpts=PTS-STARTPTS'
    if ($DispW -ge 3200) {
        $ProfileName = "$Enc (native 4K)"
        $MainBr = '-b:v 8000k -maxrate 10000k -bufsize 12000k'
    } elseif ($DispW -ge 2200) {
        $ProfileName = "$Enc (native 2K)"
        $MainBr = '-b:v 5000k -maxrate 6000k -bufsize 7500k'
    } else {
        $ProfileName = "$Enc (native 1080p)"
        $MainBr = '-b:v 3500k -maxrate 4200k -bufsize 5250k'
    }

    $SecondMonitorBlock = if ($DispCnt -ge 2) {
@"

  desktop2:
    - "exec:bin/ffmpeg/ffmpeg.exe -hide_banner -loglevel warning -f lavfi -i ddagrab=output_idx=1:framerate=30:draw_mouse=1:allow_fallback=1,hwdownload,format=bgra -vf $MainVf $Enc30 $MainBr -pix_fmt yuv420p -an -f rtsp -rtsp_transport tcp {output}"
    - "exec:.venv/Scripts/python.exe scripts/desktop_audio.py {output}"
"@
    } else {
        ''
    }

    $CamVideo = if ($ProbeJson -and $ProbeJson.video.Count -gt 0) { $ProbeJson.video[0] } else { 'Integrated Camera' }
    $CamAudio = if ($ProbeJson -and $ProbeJson.audio.Count -gt 0) { $ProbeJson.audio[0] } else { '' }
    $MicBlock = if ($CamAudio) {
@"
  mic:
    - "exec:bin/ffmpeg/ffmpeg.exe -hide_banner -loglevel warning -f dshow -audio_buffer_size 50 -i \"audio=$CamAudio\" -af asetpts=PTS-STARTPTS -c:a libopus -application lowdelay -b:a 64k -ar 48000 -ac 2 -vn -f rtsp -rtsp_transport tcp {output}"
"@
    } else {
        "  # mic: no microphone detected; add a dshow audio exec source after checking device list"
    }

    $Yaml = @"
# go2rtc configuration for Windows 10 remote viewing
# Auto-profile: $ProfileName
api:
  listen: ":1984"
  username: "admin"
  password: "change-me-now"
  static_dir: "www"

rtsp:
  listen: "127.0.0.1:8554"

webrtc:
  listen: ":8555"

log:
  level: info

streams:
  desktop:
    - "exec:bin/ffmpeg/ffmpeg.exe -hide_banner -loglevel warning -f lavfi -i ddagrab=output_idx=0:framerate=30:draw_mouse=1:allow_fallback=1,hwdownload,format=bgra -vf $MainVf $Enc30 $MainBr -pix_fmt yuv420p -an -f rtsp -rtsp_transport tcp {output}"
    - "exec:.venv/Scripts/python.exe scripts/desktop_audio.py {output}"

  desktop_low:
    - "exec:bin/ffmpeg/ffmpeg.exe -hide_banner -loglevel warning -f lavfi -i ddagrab=output_idx=0:framerate=20:draw_mouse=1:allow_fallback=1,hwdownload,format=bgra -vf scale=1280:-2,format=yuv420p,setpts=PTS-STARTPTS $Enc20 -b:v 1200k -maxrate 1500k -bufsize 1800k -pix_fmt yuv420p -an -f rtsp -rtsp_transport tcp {output}"
    - "exec:.venv/Scripts/python.exe scripts/desktop_audio.py {output}"

  desktop_gdi:
    - "exec:bin/ffmpeg/ffmpeg.exe -hide_banner -loglevel warning -f gdigrab -framerate 20 -draw_mouse 1 -i desktop -vf setpts=PTS-STARTPTS,format=yuv420p $Enc20 -b:v 2000k -maxrate 2400k -bufsize 3000k -pix_fmt yuv420p -an -f rtsp -rtsp_transport tcp {output}"
    - "exec:.venv/Scripts/python.exe scripts/desktop_audio.py {output}"
$SecondMonitorBlock
$MicBlock

  camera:
    - "exec:bin/ffmpeg/ffmpeg.exe -hide_banner -loglevel warning -f dshow -rtbufsize 64M -i \"video=$CamVideo\" -r 25 -vf setpts=PTS-STARTPTS,format=yuv420p $Enc30 -b:v 1500k -maxrate 1800k -bufsize 2250k -pix_fmt yuv420p -an -f rtsp -rtsp_transport tcp {output}"
"@
    $Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($ConfigPath, $Yaml + "`n", $Utf8NoBom)
    Write-Host "Generated $ConfigPath (profile=$ProfileName, encoder=$Enc, camera=$CamVideo)" -ForegroundColor Green
} else {
    Write-Host "Keeping existing $ConfigPath (use -ResetConfig to regenerate)." -ForegroundColor Green
}

Write-Host ""
Write-Host "Setup complete! Next steps:" -ForegroundColor Green
Write-Host "  1. Edit go2rtc.yaml to change api.password"
Write-Host "  2. Test foreground: .\scripts\run.ps1"
Write-Host "  3. Enable autostart (as Admin): .\scripts\install_autostart.ps1"
Write-Host "     (Optional on home PCs: add -DisableSleep to prevent AC sleep)"
