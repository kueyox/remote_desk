param(
    [switch]$ResetConfig,
    [switch]$LocalOnly,
    [string]$Password = ''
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
$ProbeScript = Join-Path $RootDir 'scripts\probe_devices.py'
$ConfigPath = Join-Path $RootDir 'go2rtc.yaml'

New-Item -ItemType Directory -Force -Path $Go2RtcDir, $FfmpegDir | Out-Null

function New-RandomPassword {
    param([int]$Length = 16)
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $bytes = New-Object byte[] $Length
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $Length; $i++) {
        [void]$sb.Append($chars[$bytes[$i] % $chars.Length])
    }
    return $sb.ToString()
}

function Get-ExistingApiCredentials {
    param([string]$Path)
    $result = @{ Username = ''; Password = '' }
    if (-not (Test-Path $Path)) { return $result }
    $inApi = $false
    foreach ($line in (Get-Content -Path $Path -Encoding UTF8)) {
        if ($line -match '^api\s*:') {
            $inApi = $true
            continue
        }
        if ($inApi -and $line -match '^\S') {
            $inApi = $false
            continue
        }
        if ($inApi) {
            if ($line -match '^\s+username\s*:\s*"?([^"#\r\n]+)"?') {
                $result.Username = $Matches[1].Trim()
            } elseif ($line -match '^\s+password\s*:\s*"?([^"#\r\n]+)"?') {
                $result.Password = $Matches[1].Trim()
            }
        }
    }
    return $result
}

function Get-EvenScaleSize {
    param([int]$SrcW, [int]$SrcH, [int]$MaxEdge = 1280)
    if ($SrcW -le 0 -or $SrcH -le 0) { return @{ W = 1280; H = 720 } }
    if ($SrcW -ge $SrcH) {
        $w = [Math]::Min($MaxEdge, $SrcW)
        $h = [int][Math]::Round($SrcH * ($w / [double]$SrcW))
    } else {
        $h = [Math]::Min($MaxEdge, $SrcH)
        $w = [int][Math]::Round($SrcW * ($h / [double]$SrcH))
    }
    $w = [Math]::Max(2, $w - ($w % 2))
    $h = [Math]::Max(2, $h - ($h % 2))
    return @{ W = $w; H = $h }
}

function Get-BitrateProfile {
    param([int]$Width, [string]$Enc)
    if ($Width -ge 3200) {
        return @{ Label = "$Enc (native 4K)"; Args = '-b:v 8000k -maxrate 10000k -bufsize 12000k' }
    } elseif ($Width -ge 2200) {
        return @{ Label = "$Enc (native 2K)"; Args = '-b:v 5000k -maxrate 6000k -bufsize 7500k' }
    } else {
        return @{ Label = "$Enc (native 1080p)"; Args = '-b:v 3500k -maxrate 4200k -bufsize 5250k' }
    }
}

# 1. Reuse or create .venv and verify required Python packages
if (-not (Test-Path $VenvPython)) {
    $SysPython = Get-Command python -ErrorAction SilentlyContinue
    if (-not $SysPython) { throw "Python 3.10+ not found in PATH." }
    Write-Host "[1/4] Creating Python virtual environment (.venv)..." -ForegroundColor Cyan
    $PrevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $SysPython.Source -m venv $VenvDir
        $VenvRc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $PrevEap
    }
    if ($VenvRc -ne 0) { throw "Failed to create venv (exit $VenvRc)." }
}

$PrevEap = $ErrorActionPreference
try {
    $ErrorActionPreference = 'Continue'
    & $VenvPython -c "import importlib.util, sys; sys.exit(0 if all(importlib.util.find_spec(m) for m in ('pyaudiowpatch', 'aiohttp')) else 1)"
    $DepRc = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $PrevEap
}
if ($DepRc -ne 0) {
    Write-Host "[1/4] Installing Python dependencies from requirements.txt..." -ForegroundColor Cyan
    $PrevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $VenvPython -m pip install -r $ReqFile
        $PipRc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $PrevEap
    }
    if ($PipRc -ne 0) { throw "Failed to install Python dependencies (exit $PipRc)." }
} else {
    Write-Host "[1/4] Reusing existing .venv (pyaudiowpatch + aiohttp OK)." -ForegroundColor Green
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
        throw "Failed to download FFmpeg: $($_.Exception.Message). Place ffmpeg.exe into $FfmpegDir or install via winget."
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
        throw "Failed to download go2rtc: $($_.Exception.Message). Extract go2rtc.exe into $Go2RtcDir."
    }
}

# 4. Run standalone Python device & GPU pipeline probe (PS 5.1 safe)
Write-Host "[4/4] Probing local devices, display topology, encoders, and GPU pipeline..." -ForegroundColor Cyan
if (-not (Test-Path $ProbeScript)) {
    throw "Probe script missing: $ProbeScript"
}

$ProbeJson = $null
Push-Location $RootDir
$PrevEap = $ErrorActionPreference
try {
    $ErrorActionPreference = 'Continue'
    $RawProbe = & $VenvPython $ProbeScript
    $ProbeRc = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $PrevEap
    Pop-Location
}

if ($ProbeRc -ne 0 -or -not $RawProbe) {
    throw "Device probe failed (exit $ProbeRc). Refusing to generate fallback go2rtc.yaml."
}

try {
    $ProbeJson = ($RawProbe -join "`n") | ConvertFrom-Json
} catch {
    throw "Failed to parse probe JSON output: $($_.Exception.Message)"
}

if (-not $ProbeJson.ok) {
    throw "Device probe reported error: $($ProbeJson.errors | ConvertTo-Json -Compress)"
}

Write-Host "  FFmpeg:           $($ProbeJson.ffmpeg_path) ($($ProbeJson.ffmpeg_version))"
Write-Host "  Primary display:  $($ProbeJson.display_width)x$($ProbeJson.display_height) @ $($ProbeJson.display_hz)Hz ($($ProbeJson.active_displays) active)"
Write-Host "  Working encoders: $($ProbeJson.encoders -join ', ')"
Write-Host "  GPU pipeline:     $($ProbeJson.gpu_pipeline) (scale_ok=$($ProbeJson.gpu_scale_ok)) $(if ($ProbeJson.gpu_pipeline_reason) { '[' + $ProbeJson.gpu_pipeline_reason + ']' })"
Write-Host "  Cameras:          $(if ($ProbeJson.video.Count) { $ProbeJson.video -join ', ' } else { '(none detected)' })"
Write-Host "  Microphones:      $(if ($ProbeJson.audio.Count) { $ProbeJson.audio -join ', ' } else { '(none detected)' })"
Write-Host "  WASAPI Loopback:  $(if ($ProbeJson.loopback.Count) { ($ProbeJson.loopback | ForEach-Object { $_.name }) -join ', ' } else { '(none detected)' })"

if ((-not (Test-Path $ConfigPath)) -or $ResetConfig) {
    $FfmpegCmd = [string]$ProbeJson.ffmpeg_path
    if ($FfmpegCmd -match '\s') {
        $FfmpegCmd = "`"$FfmpegCmd`""
    }

    # Resolve credentials: preserve existing non-placeholder password on -ResetConfig
    $ApiUser = 'admin'
    $ApiPass = ''
    $GeneratedPass = $false
    if ($Password) {
        if ($Password -eq 'change-me-now') {
            throw "Refusing placeholder password 'change-me-now'."
        }
        $ApiPass = $Password
    } elseif (Test-Path $ConfigPath) {
        $Existing = Get-ExistingApiCredentials -Path $ConfigPath
        if ($Existing.Username) { $ApiUser = $Existing.Username }
        if ($Existing.Password -and $Existing.Password -ne 'change-me-now') {
            $ApiPass = $Existing.Password
            Write-Host "  Preserving existing api.password from go2rtc.yaml." -ForegroundColor Green
        }
    }
    if (-not $ApiPass) {
        $ApiPass = New-RandomPassword -Length 16
        $GeneratedPass = $true
    }

    $Enc = if ($ProbeJson.encoders.Count -gt 0) { [string]$ProbeJson.encoders[0] } else { 'libx264' }
    $Enc30 = '-fps_mode cfr -c:v libx264 -preset ultrafast -tune zerolatency -profile:v baseline -bf 0 -g 30'
    $Enc20 = '-fps_mode cfr -c:v libx264 -preset ultrafast -tune zerolatency -profile:v baseline -bf 0 -g 20'
    if ($Enc -eq 'h264_nvenc') {
        $Enc30 = '-fps_mode cfr -c:v h264_nvenc -preset p3 -tune ull -zerolatency 1 -rc cbr -bf 0 -g 30 -forced-idr 1'
        $Enc20 = '-fps_mode cfr -c:v h264_nvenc -preset p3 -tune ull -zerolatency 1 -rc cbr -bf 0 -g 20 -forced-idr 1'
    } elseif ($Enc -eq 'h264_qsv') {
        $Enc30 = '-fps_mode cfr -c:v h264_qsv -preset veryfast -bf 0 -g 30'
        $Enc20 = '-fps_mode cfr -c:v h264_qsv -preset veryfast -bf 0 -g 20'
    } elseif ($Enc -eq 'h264_amf') {
        $Enc30 = '-fps_mode cfr -c:v h264_amf -usage ultralowlatency -profile:v constrained_baseline -rc cbr -bf 0 -g 30 -header_spacing 30 -forced_idr 1'
        $Enc20 = '-fps_mode cfr -c:v h264_amf -usage ultralowlatency -profile:v constrained_baseline -rc cbr -bf 0 -g 20 -header_spacing 20 -forced_idr 1'
    }

    $GpuPipeline = [string]$ProbeJson.gpu_pipeline
    $GpuScaleOk = [bool]$ProbeJson.gpu_scale_ok

    $PrimaryDisp = $ProbeJson.displays[0]
    $DispL = [int]$PrimaryDisp.left
    $DispT = [int]$PrimaryDisp.top
    $DispW = [int]$PrimaryDisp.width
    $DispH = [int]$PrimaryDisp.height
    $LowSize = Get-EvenScaleSize -SrcW $DispW -SrcH $DispH -MaxEdge 1280
    $LowW = $LowSize.W
    $LowH = $LowSize.H

    $MainBrInfo = Get-BitrateProfile -Width $DispW -Enc $Enc
    $ProfileName = "$($MainBrInfo.Label) [$GpuPipeline]"
    $MainBr = $MainBrInfo.Args

    # Build capture + filter + pix_fmt chain based on verified GPU pipeline
    if ($GpuPipeline -eq 'amf_vpp') {
        $MainIn = 'ddagrab=output_idx=0:framerate=30:draw_mouse=1:allow_fallback=1'
        $MainVf = '-vf vpp_amf=format=nv12:color_profile=bt709:in_color_range=full:out_color_range=studio,setpts=PTS-STARTPTS'
        $MainPixFmt = ''
        $LowIn = 'ddagrab=output_idx=0:framerate=20:draw_mouse=1:allow_fallback=1'
        if ($GpuScaleOk) {
            $LowVf = "-vf vpp_amf=w=${LowW}:h=${LowH}:scale_type=bicubic:format=nv12:color_profile=bt709:in_color_range=full:out_color_range=studio,setpts=PTS-STARTPTS"
            $LowPixFmt = ''
        } else {
            $LowIn = 'ddagrab=output_idx=0:framerate=20:draw_mouse=1:allow_fallback=1,hwdownload,format=bgra'
            $LowVf = "-vf scale=${LowW}:${LowH},format=yuv420p,setpts=PTS-STARTPTS"
            $LowPixFmt = '-pix_fmt yuv420p'
        }
    } elseif ($GpuPipeline -eq 'nvenc_cuda') {
        $MainIn = 'ddagrab=output_idx=0:framerate=30:draw_mouse=1:allow_fallback=1'
        $MainVf = '-vf hwmap=derive_device=cuda,scale_cuda=format=nv12,setpts=PTS-STARTPTS'
        $MainPixFmt = ''
        if ($GpuScaleOk) {
            $LowIn = 'ddagrab=output_idx=0:framerate=20:draw_mouse=1:allow_fallback=1'
            $LowVf = "-vf hwmap=derive_device=cuda,scale_cuda=w=${LowW}:h=${LowH}:format=nv12,setpts=PTS-STARTPTS"
            $LowPixFmt = ''
        } else {
            $LowIn = 'ddagrab=output_idx=0:framerate=20:draw_mouse=1:allow_fallback=1,hwdownload,format=bgra'
            $LowVf = "-vf scale=${LowW}:${LowH},format=yuv420p,setpts=PTS-STARTPTS"
            $LowPixFmt = '-pix_fmt yuv420p'
        }
    } elseif ($GpuPipeline -eq 'nvenc_d3d11') {
        $MainIn = 'ddagrab=output_idx=0:framerate=30:draw_mouse=1:allow_fallback=1'
        $MainVf = '-vf setpts=PTS-STARTPTS'
        $MainPixFmt = ''
        $LowIn = 'ddagrab=output_idx=0:framerate=20:draw_mouse=1:allow_fallback=1,hwdownload,format=bgra'
        $LowVf = "-vf scale=${LowW}:${LowH},format=yuv420p,setpts=PTS-STARTPTS"
        $LowPixFmt = '-pix_fmt yuv420p'
    } else {
        $MainIn = 'ddagrab=output_idx=0:framerate=30:draw_mouse=1:allow_fallback=1,hwdownload,format=bgra'
        $MainVf = '-vf format=yuv420p,setpts=PTS-STARTPTS'
        $MainPixFmt = '-pix_fmt yuv420p'
        $LowIn = 'ddagrab=output_idx=0:framerate=20:draw_mouse=1:allow_fallback=1,hwdownload,format=bgra'
        $LowVf = "-vf scale=${LowW}:${LowH},format=yuv420p,setpts=PTS-STARTPTS"
        $LowPixFmt = '-pix_fmt yuv420p'
    }

    $MainTail = if ($MainPixFmt) { "$MainPixFmt -an" } else { '-an' }
    $LowTail = if ($LowPixFmt) { "$LowPixFmt -an" } else { '-an' }

    # Secondary monitor block using its own physical width for bitrate
    $SecondMonitorBlock = ''
    if ($ProbeJson.displays.Count -ge 2) {
        $Disp2 = $ProbeJson.displays[1]
        $Disp2Br = (Get-BitrateProfile -Width ([int]$Disp2.width) -Enc $Enc).Args
        $Disp2In = $MainIn -replace 'output_idx=0', 'output_idx=1'
        $SecondMonitorBlock = @"

  desktop2:
    - "exec:$FfmpegCmd -hide_banner -loglevel warning -f lavfi -i $Disp2In $MainVf $Enc30 $Disp2Br $MainTail -f rtsp -rtsp_transport tcp {output}"
    - "exec:.venv/Scripts/python.exe scripts/desktop_audio.py {output}"
"@
    }

    # Camera block (omit if none detected; do NOT assume Integrated Camera)
    if ($ProbeJson.video.Count -gt 0) {
        $CamVideo = [string]$ProbeJson.video[0]
        $CamBlock = @"
  camera:
    - "exec:$FfmpegCmd -hide_banner -loglevel warning -f dshow -rtbufsize 64M -i \"video=$CamVideo\" -r 25 -vf setpts=PTS-STARTPTS,format=yuv420p $Enc30 -b:v 1500k -maxrate 1800k -bufsize 2250k -pix_fmt yuv420p -an -f rtsp -rtsp_transport tcp {output}"
"@
        $CamSummary = $CamVideo
    } else {
        $CamBlock = '  # camera: no camera detected; add a dshow video exec source after connecting a camera'
        $CamSummary = '(none)'
    }

    # Microphone block
    if ($ProbeJson.audio.Count -gt 0) {
        $CamAudio = [string]$ProbeJson.audio[0]
        $MicBlock = @"
  mic:
    - "exec:$FfmpegCmd -hide_banner -loglevel warning -f dshow -audio_buffer_size 50 -i \"audio=$CamAudio\" -af asetpts=PTS-STARTPTS -c:a libopus -application lowdelay -b:a 64k -ar 48000 -ac 2 -vn -f rtsp -rtsp_transport tcp {output}"
"@
    } else {
        $MicBlock = '  # mic: no microphone detected; add a dshow audio exec source after checking device list'
    }

    $ApiListen = if ($LocalOnly) { '127.0.0.1:1984' } else { ':1984' }
    $LocalAuthLine = if ($LocalOnly) { "`n  local_auth: true" } else { '' }

    $Yaml = @"
# go2rtc configuration for Windows 10/11 remote viewing
# Auto-profile: $ProfileName
api:
  listen: "$ApiListen"$LocalAuthLine
  username: "$ApiUser"
  password: "$ApiPass"
  static_dir: "www"

rtsp:
  listen: "127.0.0.1:8554"

webrtc:
  listen: ":8555"

log:
  level: info

streams:
  desktop:
    - "exec:$FfmpegCmd -hide_banner -loglevel warning -f lavfi -i $MainIn $MainVf $Enc30 $MainBr $MainTail -f rtsp -rtsp_transport tcp {output}"
    - "exec:.venv/Scripts/python.exe scripts/desktop_audio.py {output}"

  desktop_low:
    - "exec:$FfmpegCmd -hide_banner -loglevel warning -f lavfi -i $LowIn $LowVf $Enc20 -b:v 1200k -maxrate 1500k -bufsize 1800k $LowTail -f rtsp -rtsp_transport tcp {output}"
    - "exec:.venv/Scripts/python.exe scripts/desktop_audio.py {output}"

  desktop_gdi:
    - "exec:$FfmpegCmd -hide_banner -loglevel warning -f gdigrab -framerate 20 -draw_mouse 1 -offset_x $DispL -offset_y $DispT -video_size ${DispW}x${DispH} -i desktop -vf setpts=PTS-STARTPTS,format=yuv420p $Enc20 -b:v 2000k -maxrate 2400k -bufsize 3000k -pix_fmt yuv420p -an -f rtsp -rtsp_transport tcp {output}"
    - "exec:.venv/Scripts/python.exe scripts/desktop_audio.py {output}"
$SecondMonitorBlock
$MicBlock

$CamBlock
"@

    $Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $TmpPath = "$ConfigPath.tmp"
    $BackupPath = "$ConfigPath.bak"
    [System.IO.File]::WriteAllText($TmpPath, $Yaml + "`n", $Utf8NoBom)
    if (Test-Path $ConfigPath) {
        Copy-Item -Path $ConfigPath -Destination $BackupPath -Force
    }
    Move-Item -Path $TmpPath -Destination $ConfigPath -Force

    Write-Host "Generated $ConfigPath (profile=$ProfileName, encoder=$Enc, camera=$CamSummary)" -ForegroundColor Green
    if ($GeneratedPass) {
        Write-Host ""
        Write-Host "IMPORTANT: Generated random api.password for '$ApiUser': $ApiPass" -ForegroundColor Yellow
        Write-Host "Save it now (it is stored in go2rtc.yaml, which is gitignored)." -ForegroundColor Yellow
    }
} else {
    Write-Host "Keeping existing $ConfigPath (use -ResetConfig to regenerate; password is preserved)." -ForegroundColor Green
}

Write-Host ""
Write-Host "Setup complete! Next steps:" -ForegroundColor Green
Write-Host "  1. Test foreground: .\scripts\run.ps1"
Write-Host "  2. Enable autostart (as Admin): .\scripts\install_autostart.ps1"
Write-Host "     (Recommended with Tailscale Serve: .\scripts\setup_go2rtc.ps1 -ResetConfig -LocalOnly ; .\scripts\install_autostart.ps1 -LocalOnlyWeb -DisableSleep)"
Write-Host "  3. Optional web remote control: .\scripts\run_control.ps1 -InitConfig"
