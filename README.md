# Windows 10/11 远程桌面与音视频监控台（go2rtc 极简版）

使用开源单文件 **`go2rtc`**（`AlexxIT/go2rtc`）构建，保留极简架构（`go2rtc.yaml` + 零构建暗黑控制台 `www/index.html` / `www/rtc-session.js` / `www/control.js` + `scripts/desktop_audio.py`），并可选启用轻量单进程网页远控 **`scripts/input_agent.py`**（基于 `aiohttp` + Win32 `SendInput`，分支 B 方案，无需额外网关或命名管道）。

通过 **Tailscale / ZeroTier** 在浏览器中低延迟实时查看并按需操作多台电脑的：
- **桌面画面 + 系统音频**：`ddagrab`（DXGI 桌面复制，无鼠标闪烁）+ GPU 零拷贝管线自动验证（AMD 优先 `vpp_amf` BT.709 范围修正、NVIDIA 实测 CUDA/D3D11 互操作，未通过则回退兼容链路）+ WASAPI Loopback（原生采样率透传 FFmpeg `aresample`，严格校验环回设备）
- **独立麦克风与纯视频摄像头**：麦克风与系统声独立调节音量/静音并自动记忆；摄像头断开即停流灭灯；单窗布局下「连接」不会误拉起摄像头，隐藏活动采集会在顶栏显示一键停止提示
- **可选网页远程键鼠控制（默认关闭）**：独立 `input_agent.py`（默认仅监听 `127.0.0.1:1985`），支持黑边扣除坐标映射（高 DPI / 多屏负坐标）、60Hz 移动合并、单控制者互斥、5 秒心跳防卡键 LIFO 反序释放、快捷热键条与中文/Unicode 文本发送框

---

## 一、新电脑前置准备

1. **系统与基础软件**：Windows 10 / 11，已安装 **Git**、**Python 3.10+**（加入 PATH）和 **Tailscale**（已登录账号；或使用 ZeroTier）。
2. **代理软件绕过（重要）**：如果本机开着代理软件（如 Clash），请将 **`100.64.0.0/10`** 和 **`*.ts.net`** 加入「绕过/忽略列表」，避免浏览器访问 Tailscale 地址时经代理返回 `HTTP ERROR 503`。

> 本项目特意保留“3 步分开执行”：前两步仅需普通权限，第 3 步才需管理员权限，便于排查网络/硬件问题且避免随机生成的密码和 Token 被日志刷屏冲走。

---

## 二、新电脑完整安装部署（推荐：Tailscale Serve 同源 HTTPS/WSS）

按顺序执行以下 3 条命令（每台电脑仅需部署一次）：

### 第 1 步：初始化环境、探测硬件并生成 `go2rtc.yaml`（普通 PowerShell）
```powershell
git clone https://github.com/kueyox/remote_desk.git
cd remote_desk
.\scripts\setup_go2rtc.ps1 -LocalOnly
```
- 自动创建 `.venv`、安装 `requirements.txt`（`pyaudiowpatch` + `aiohttp`）、下载 `ffmpeg.exe` 与 `go2rtc.exe`。
- 调用独立探测器 `scripts/probe_devices.py`（兼容 Windows PowerShell 5.1）识别显示器拓扑、GPU 零拷贝管线（并解码校验 `pix_fmt` 及纯黑/纯白色阶）、摄像头、麦克风与 WASAPI 环回设备。
- 全新安装会自动生成 16 位随机观看密码（**请记录终端输出的密码**；启动脚本拒绝空密码或 `change-me-now`）。
- `-LocalOnly` 会生成 `api.listen: "127.0.0.1:1984"` 与 `local_auth: true`，专供 Tailscale Serve 反向代理。
- 以后想重新探测并生成配置时加 `-ResetConfig`（自动备份旧文件为 `go2rtc.yaml.bak`，并**保留已有非占位密码**）；如需自定义密码可加 `-Password <密码>`。

### 第 2 步：生成远控配置与 Token（普通 PowerShell，可选）
如果该电脑需要被网页远程控制，执行：
```powershell
.\scripts\run_control.ps1 -InitConfig
```
- 生成 `control.json` 与独立于观看密码的 32 字节随机强 Token（**请记录终端输出的 Token**）。
- 重复执行默认保留已有非占位 Token；如需强制更换可加 `-ForceNewToken`。

### 第 3 步：安装自启任务与 Tailscale Serve（管理员 PowerShell）
```powershell
.\scripts\install_autostart.ps1 -LocalOnlyWeb -EnableControl -DisableSleep
```
该命令会自动完成以下工作：
- 配置限定来源的 Windows 防火墙（默认 `100.64.0.0/10, LocalSubnet`）；`-LocalOnlyWeb` 模式下不放行入站 TCP 1984/1985，仅放行 WebRTC 8555（UDP/TCP）。
- 备份原有 AC 休眠/睡眠超时到 `logs\power_backup.json` 并关闭接电自动休眠（`-DisableSleep`）。
- 注册登录后静默自启计划任务 `RemoteDeskGo2RTC`（以及启用 `-EnableControl` 时的 `RemoteDeskInputAgent`）。
- 自动执行两条持久化的 Tailscale Serve 路由（`--bg` 重启电脑后依然自动生效，无需每次开机重输）：
  - `tailscale serve --bg --set-path / http://127.0.0.1:1984`
  - `tailscale serve --bg --set-path /control/v1 http://127.0.0.1:1985/control/v1`
  - 成功后会打印 `tailscale serve status` 摘要。

> **首次使用 Tailscale Serve 提示**：整个 Tailscale 账号只需激活一次。若第 3 步输出 `Serve is not enabled on your tailnet` 和激活链接，在浏览器打开该链接点一次 **Enable**，然后重跑第 3 步即可；后续第 2、3、4 台新电脑会自动直接成功。  
> **访问方式**：直接打开命令输出的 **`https://<主机名>.<你的tailnet>.ts.net`**（不要加 `:1984`），输入用户名 `admin` 与第 1 步密码；点击「开启控制」会自动连同源 `wss://.../control/v1`，填入第 2 步的 Token 即可。  
> **可选参数**：改用 Caddy/Nginx 等其他反代可加 `-SkipTailscaleServe`；仅作观看端不装远控可去掉 `-EnableControl`；希望远控以普通用户权限运行可加 `-ControlLimitedPrivilege`；仅办公电脑不想关休眠可去掉 `-DisableSleep`。

---

## 三、备选方案：直连 HTTP/WS（无需 HTTPS、WSS 和 Tailscale Serve）

如果不想启用 Tailscale Serve，直接使用明文 HTTP/WS 走虚拟局域网 IP 访问：

```powershell
# 1. 普通 PowerShell：生成监听 :1984 的 go2rtc.yaml（重跑可加 -ResetConfig，自动保留密码）
.\scripts\setup_go2rtc.ps1

# 2. 普通 PowerShell：生成/切换远控配置为直连 0.0.0.0:1985（自动保留已有 Token；更换加 -ForceNewToken）
.\scripts\run_control.ps1 -InitConfig -Direct

# 3. 管理员 PowerShell：安装自启，自动放行限定网段（100.64.0.0/10, LocalSubnet）的 1984/1985/8555
.\scripts\install_autostart.ps1 -EnableControl -DisableSleep
```
浏览器直接访问 **`http://<Tailscale_IP>:1984`**；点击「开启控制」时，前端会自动默认填入 **`ws://<Tailscale_IP>:1985/control/v1`**。

---

## 四、日常运维命令

```powershell
# 前台手动调试（未安装自启或排查问题时使用）
.\scripts\run.ps1
.\scripts\run_control.ps1

# 修改 go2rtc.yaml 或 control.json 后一键重启（管理员 PowerShell；自动检查 PID 与 1984 端口就绪）
.\scripts\restart.ps1

# 手动更新代码并重启（管理员 PowerShell）
.\scripts\update.ps1 -Restart

# 卸载自启任务、清理防火墙规则与 Tailscale Serve 路由，并恢复原休眠设置（管理员 PowerShell）
.\scripts\uninstall_autostart.ps1 -RestoreSleep
```

> 开机启动已**彻底移除同步拉取代码逻辑**（登录后直接启动本机已验证版本）。`update.ps1` 仅在工作区干净时执行快进拉取，并在 `pip install` 失败时自动回滚回旧 `HEAD`（可选 `-SkipPip` 跳过依赖安装）。

---

## 五、注意事项与权限边界

- **摄像头/麦克风权限**：确认 Windows **设置 → 隐私 → 摄像头 / 麦克风** 已开启「允许桌面应用访问」。
- **无人值守重启后自动恢复**：桌面抓屏与摄像头需要用户登录桌面（Session 1），断电重启后如需免人工输入密码自动恢复，请按需配置 Windows 自动登录（`netplwiz` 或 `Sysinternals Autologon`）；关显示器会黑屏的机器请插 HDMI/DP 显卡欺骗器。
- **远控权限边界**：`RemoteDeskInputAgent` 默认以 `Highest` 运行以兼容操作已打开的管理员窗口；若加 `-ControlLimitedPrivilege` 降为普通权限，因 Windows UIPI 限制将无法操作管理员窗口。**任何权限级别均无法点击 Windows 安全桌面**（UAC 变暗弹窗、`Win+L` 锁屏密码页）。
- **远控交互**：网页开启控制后，需**先点击画面有效区取得焦点**，按 **`Ctrl+Alt+End`** 或点击「结束控制」随时退出；控制 Token 仅缓存在当前标签页 `sessionStorage`，不写入 URL。
- **自定义防火墙允许来源**：安装脚本支持通过 `-AllowedRemoteAddress` 缩小或指定来源（例如仅允许某台控制机 IP）。
- **FFmpeg 9.1 注意**：不要在 `-i` 输入参数前添加 `-thread_queue_size`；硬件滤镜（`vpp_amf` / `scale_cuda`）输出后不要无条件追加 `-pix_fmt yuv420p`。
