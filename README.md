# Windows 10 远程桌面与音视频监控台（go2rtc 极简版）

使用开源单文件 **`go2rtc`**（`AlexxIT/go2rtc`）构建，仅保留 **1 个配置文件（`go2rtc.yaml`）+ 1 个暗黑工作室风网页（`www/index.html`）+ 1 个系统声音采集脚本（`scripts/desktop_audio.py`）**，通过 **Tailscale / ZeroTier** 在浏览器中低延迟实时观看多台电脑的：
- **桌面画面 + 音频**：`ddagrab`（DXGI 桌面复制，无鼠标闪烁）+ WASAPI Loopback（原生采样率交由 FFmpeg `aresample` 处理，支持默认输出设备热切换）；内置**独立麦克风开关**，系统声音与麦克风**分开调节音量和静音（自动记忆）**
- **摄像头画面**：独立纯视频窗口（DirectShow 按需采集，断开即停流灭灯）
- **画质与源切换**：支持在网页端一键切换 **高清（`desktop` 原生分辨率） / 流畅（`desktop_low`） / 兼容（`desktop_gdi`） / 副屏（`desktop2`）**
- **多主机管理与自愈**：支持主机别名（或 `?name=RTX5070`）、多主机书签快速跳转、WebRTC 断线指数退避自动重连、一键截图、双击全屏、自由拖放缩放窗口，以及内置 `/api/streams` + `/api/log` 双页签调试浮窗

---

## 一、多机硬件自适应预设（RTX 5070 4K / RTX 4060 2K / AMD 核显）

运行 `.\scripts\setup_go2rtc.ps1`（已有配置时加 `-ResetConfig` 重新生成）会自动检测**显卡编码器、主屏物理分辨率（不受 DPI 缩放影响）、显示器数量、摄像头/麦克风/系统声卡**，生成最优 `go2rtc.yaml`：

| 机器类型 | 主流 `desktop`（默认原生分辨率） | 可选额外流 |
| :--- | :--- | :--- |
| **RTX 5070 + 4K 显示器** | `h264_nvenc` `p3/ull/cbr`，原生 4K @ `8000k` 30fps | `desktop_low`（720p `1200k`）、`desktop_gdi`（兼容） |
| **RTX 4060 + 2K 显示器** | `h264_nvenc` `p3/ull/cbr`，原生 2K @ `5000k` 30fps | `desktop_low`（720p `1200k`）、`desktop_gdi`（兼容） |
| **AMD 核显（公司电脑）** | `h264_amf` `ultralowlatency/cbr`，原生 2K `5000k` / 原生 1080p `3500k` 30fps | `desktop_low`（720p `1200k`）、`desktop_gdi`（兼容） |

> 检测到双屏及以上时还会自动添加 `desktop2`（`output_idx=1`）。所有副流均为**按需启动**，不观看时零占用。

---

## 二、3 步启用

### 第 1 步：下载依赖并生成本机最优配置
```powershell
.\scripts\setup_go2rtc.ps1
```
如已存在旧的 `go2rtc.yaml` 想按新规则重新生成，请运行 `.\scripts\setup_go2rtc.ps1 -ResetConfig`（然后记得重新修改 `api.password`）。

### 第 2 步：修改密码并前台测试
打开 `go2rtc.yaml`，将 `api.password` 从 `change-me-now` 改为强密码，然后运行：
```powershell
.\scripts\run.ps1
```
浏览器打开 `http://127.0.0.1:1984`，输入用户名 `admin` 与密码即可。

### 第 3 步：安装开机登录后自动静默启动（管理员 PowerShell）
```powershell
# 家里无人值守电脑（RTX 4060 / 5070）建议加上 -DisableSleep 关闭接电自动休眠
.\scripts\install_autostart.ps1 -DisableSleep

# 普通办公电脑
.\scripts\install_autostart.ps1
```
修改 `go2rtc.yaml` 后一键重启（管理员 PowerShell）：`.\scripts\restart.ps1`。
卸载运行（管理员 PowerShell）：`.\scripts\uninstall_autostart.ps1`。

---

## 三、开机静默自动更新

计划任务 `RemoteDeskGo2RTC` 启动时会通过 `scripts/launch_hidden.vbs` 先运行 `scripts/auto_update.ps1`：
- **仅更新本仓库 GitHub 代码**（`www/index.html`、`scripts/` 等），**不会覆盖本地 `go2rtc.yaml`**，也**不会自动更新 `bin/ffmpeg/ffmpeg.exe` 与 `bin/go2rtc/go2rtc.exe`**。
- **断网/超时安全**：最多等待 15 秒探测 `github.com:443`，超时、无网或检测到本地有未提交改动时自动跳过并启动现有版本。
- 日志位于 `logs/update.log`；更新后**无需重装计划任务**。

---

## 四、远程访问与进阶提示

- **Tailscale / ZeroTier**：访问 `http://<Tailscale_IP>:1984`，可在页面顶栏点击主机别名修改显示名（或打开 `?name=家-RTX5070`），点击「主机」把 4 台电脑的地址存为书签一键切换。
- **可选 HTTPS（Tailscale Serve）**：若需要 HTTPS（部分浏览器特性偏好安全上下文），可在管理员终端运行 `tailscale serve --bg http://127.0.0.1:1984`。
- **无人值守重启后自动恢复**：桌面抓屏与摄像头需要用户登录桌面（Session 1），请按需配置 Windows 10 自动登录（`netplwiz` 或 `Sysinternals Autologon`）。
- **关闭显示器黑屏**：家里电脑关屏后如无法抓屏，可插一个十几元的 **HDMI/DP 显卡欺骗器**。
- **摄像头/麦克风权限**：确认 Windows 10 **设置 → 隐私 → 摄像头 / 麦克风** 已开启「允许桌面应用访问」。
- **FFmpeg 9.1 注意**：不要在 `-i` 输入参数前添加 `-thread_queue_size`。
