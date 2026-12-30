# Windows 10 远程桌面与音视频监控台（go2rtc 极简版）

使用开源单文件 **`go2rtc`**（`AlexxIT/go2rtc`）替代自研服务，仅保留 **1 个配置文件（`go2rtc.yaml`）+ 1 个监控网页（`www/index.html`）+ 1 个系统声音采集脚本（`scripts/desktop_audio.py`）**，通过 **Tailscale / ZeroTier** 即可在公司浏览器低延迟实时观看家里电脑的：
- **桌面画面 + 音频**：桌面画面 + 系统声音（FFmpeg `gdigrab` + WASAPI Loopback），内置**独立麦克风开关**，系统声音与麦克风**分开调节音量和静音**
- **摄像头画面**：独立纯视频窗口（DirectShow 按需采集，断开即停流灭灯）
- **自由窗口布局**：双路分屏、仅看桌面、仅看摄像头和画中画浮窗均支持**自由拖动位置和缩放大小**（自动保存至浏览器 `localStorage`）

---

## 一、目录结构

```text
remote_desk/
├── go2rtc.yaml                 # 本地配置文件（已 .gitignore，含密码和设备名）
├── go2rtc.example.yaml         # 配置模板
├── www/index.html              # 暗黑工作室风格 WebRTC 监控页（由 go2rtc 托管）
├── scripts/
│   ├── desktop_audio.py        # WASAPI 系统声音环回 -> FFmpeg Opus -> go2rtc
│   ├── auto_update.ps1         # 开机静默检查并拉取本仓库最新代码（不碰 bin/ 和 go2rtc.yaml）
│   ├── launch_hidden.vbs       # 先静默更新代码，再无黑框启动 go2rtc（供计划任务保活）
│   ├── setup_go2rtc.ps1        # 下载 go2rtc.exe、复用已有 FFmpeg/.venv
│   ├── run.ps1                 # 前台联调启动脚本
│   ├── install_autostart.ps1   # 管理员注册开机登录后自动启动 + 防火墙
│   └── uninstall_autostart.ps1 # 管理员卸载自启任务和防火墙规则
├── bin/
│   ├── ffmpeg/ffmpeg.exe       # 保留已有 FFmpeg（不自动更新，避免参数变更）
│   └── go2rtc/go2rtc.exe       # 由 setup_go2rtc.ps1 下载（按需手动更新）
├── logs/update.log             # 开机自动更新日志（自动轮转）
├── .venv/                      # 保留已有 Python 环境（含 pyaudiowpatch）
└── requirements.txt
```

---

## 二、3 步启用

### 第 1 步：下载 `go2rtc.exe`
在项目目录打开 PowerShell 运行：

```powershell
.\scripts\setup_go2rtc.ps1
```

脚本会自动复用已有的 `bin/ffmpeg/ffmpeg.exe` 和 `.venv`，只下载 `go2rtc.exe`（约 15MB），并打印本机检测到的硬件编码器、摄像头、麦克风和系统声卡。

> 若 GitHub 下载较慢，可手动从 [go2rtc Releases](https://github.com/AlexxIT/go2rtc/releases) 下载 `go2rtc_win64.zip`，解压 `go2rtc.exe` 到 `bin\go2rtc\`。

### 第 2 步：修改密码并前台测试
打开 [go2rtc.yaml](file:///d:/codex%20workspace/remote_desk/go2rtc.yaml)，把 `api.password` 从 `change-me-now` 改成你自己的强密码。

然后运行：

```powershell
.\scripts\run.ps1
```

浏览器打开 `http://127.0.0.1:1984`，输入用户名 `admin` 和你在 `go2rtc.yaml` 设置的密码，点击「连接观看」即可。按 `Ctrl+C` 停止。

> **按需推流**：只有网页点击「连接观看」时，`go2rtc` 才会启动 FFmpeg 采集；点击「断开（停流）」或关闭浏览器后会自动停止推流、熄灭摄像头指示灯。

### 第 3 步：设置开机登录后自动静默启动
用 **管理员 PowerShell** 运行：

```powershell
.\scripts\install_autostart.ps1
```

它会：
- 清理旧版 `RemoteDeskCore` 服务和 `RemoteDeskCaptureAgent` 任务（如有）
- 注册当前用户登录时无窗口自动运行的计划任务 `RemoteDeskGo2RTC`（崩溃自动重启）
- 添加 Windows 防火墙规则：`TCP 1984`（网页与信令）、`UDP/TCP 8555`（WebRTC 音视频流）

卸载运行（管理员 PowerShell）：`.\scripts\uninstall_autostart.ps1`。

---

## 三、公司远程访问（Tailscale / ZeroTier）

1. 家里和公司电脑都安装并登录 **Tailscale**（或 ZeroTier）。
2. 在公司浏览器打开 `http://<家里电脑的Tailscale_IP>:1984`。
3. 如需查看原始流状态或排查 FFmpeg 报错，点击页面右上角「查看流状态」，或直接查看 `http://127.0.0.1:1984/api/streams`。

---

## 四、开机静默自动更新

计划任务 `RemoteDeskGo2RTC` 通过 `scripts/launch_hidden.vbs` 启动，会在拉起 `go2rtc.exe` 前自动静默运行 `scripts/auto_update.ps1`：
- **仅更新本仓库 GitHub 代码**（`www/index.html`、`scripts/` 等），**不会覆盖本地 `go2rtc.yaml`**，也**不会自动更新 `bin/ffmpeg/ffmpeg.exe` 和 `bin/go2rtc/go2rtc.exe`**（避免上游版本参数变化导致无人值守断连）。
- **断网/超时安全**：最多等待 15 秒检测 `github.com:443`，超时、无网或检测到本地有未提交改动时自动跳过更新，直接启动现有版本。
- **使用 `--ff-only` 拉取**：若 `requirements.txt` 有变动，会自动在 `.venv` 中更新 Python 依赖。
- **查看日志 / 手动检查**：更新记录位于 `logs/update.log`；也可随时手动运行 `.\scripts\auto_update.ps1`。
- **更新后无需重装计划任务**：只要没移动项目文件夹或修改防火墙端口，直接生效。

---

## 五、常见修改与避坑

- **切换编码器**：在 `go2rtc.yaml` 中将 `h264_amf -usage ultralowlatency` 替换为：
  - NVIDIA 显卡：`h264_nvenc -preset p1 -tune ull -zerolatency 1`
  - Intel 核显：`h264_qsv -preset veryfast`
  - 纯 CPU：`libx264 -preset ultrafast -tune zerolatency -profile:v baseline`
- **指定摄像头/麦克风**：修改 `go2rtc.yaml` 中的 `video=...` 或 `audio=...`。
- **无人值守重启后自动恢复**：桌面抓屏与摄像头需要用户登录桌面（Session 1），请按需配置 Windows 10 自动登录（`netplwiz` 或 `Sysinternals Autologon`）。
- **关闭显示器黑屏**：可插一个十几元的 **HDMI/DP 显卡欺骗器**，或安装虚拟显示器驱动。
- **摄像头/麦克风打不开**：检查 Windows 10 **设置 → 隐私 → 摄像头 / 麦克风** 是否已开启「允许桌面应用访问」。
- **FFmpeg 9.1 注意**：不要在 `-i` 输入参数前添加 `-thread_queue_size`（新版 FFmpeg 会报错退出）。
