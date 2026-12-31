# Windows 10 远程桌面与音视频监控台（remote_desk）完整实现方案文档

> 仓库地址：`https://github.com/kueyox/remote_desk.git`（分支：`main`）  
> 文档版本：v2.0（基于 `go2rtc` 极简架构，截至提交 `b0efec8`）  
> 适用范围：Windows 10 / 11 + Tailscale / ZeroTier 虚拟局域网 + 现代浏览器

---

## 一、项目背景与需求演进

### 1.1 核心使用场景
在公司上班期间，通过浏览器远程实时查看家里 Windows 10 电脑的**桌面画面、系统播放声音、环境麦克风声音和摄像头画面**，并在多台异构设备间统一管理、低延迟按需观看。

### 1.2 目标硬件清单（4 台电脑）
| 角色 | 显卡 / 编码器 | 显示器物理分辨率 | 典型用途 |
| :--- | :--- | :--- | :--- |
| 家里主力机 A | NVIDIA RTX 5070（`h264_nvenc`） | 标准 4K（3840×2160） | 无人值守被控端 |
| 家里主力机 B | NVIDIA RTX 4060（`h264_nvenc`） | 标准 2K（2560×1440） | 无人值守被控端 |
| 公司办公机 A/B | AMD 集成显卡（`h264_amf`） | 1080p / 2560×1600 高分屏 | 控制端 / 互相查看 |

### 1.3 需求演进时间线
1. **初始设想**：Windows 10 开机自启服务 + 实时查看画面 + 双向音频（输入输出）。
2. **第一轮收敛（明确 MVP 范围）**：去掉远程控制与反向音频输入，确定为 **桌面画面 + 系统声音 + 摄像头画面 + 麦克风声音**，并通过 **Tailscale / ZeroTier** 组网直连。
3. **架构重构（自研双进程 → 单文件 `go2rtc`）**：放弃维护成本较高的 `MediaMTX + 自研 Python Web/Agent + C# Service`，切换为开源单文件 **`go2rtc`** 托管 WebRTC/API/静态页与按需推流。
4. **交互与分流升级**：
   - 麦克风从摄像头流拆出，并入桌面窗口并配备独立开关；
   - 系统声音与麦克风音量/静音完全分开控制并记忆；
   - 摄像头成为纯视频独立窗口；
   - 四种布局（双路分屏 / 仅看桌面 / 仅看摄像头 / 画中画）全部支持自由拖动与八向缩放。
5. **运维与画质打磨**：
   - 增加**开机静默自动更新**（仅拉取本仓库 GitHub 代码，不碰本地配置与二进制）；
   - `gdigrab` → **`ddagrab`（DXGI 桌面复制）** 彻底消除鼠标闪烁；
   - 恢复**显示器原生物理分辨率**编码（按 4K / 2K / 1080p 自动匹配码率）；
   - 增加画质/源切换、多主机别名与书签、断线指数退避自动重连、一键截图、双页签调试浮窗、`restart.ps1` 一键重启与 `-DisableSleep` 防休眠。
6. **Phase 2 规划（待实现）**：在「开启麦克风」旁增加默认关闭的**远程键鼠控制开关**（详见第七章）。

---

## 二、架构演进与技术选型决策

### 2.1 阶段一 vs 阶段二架构对比

| 维度 | 阶段一：MediaMTX + 自研双进程 | 阶段二（当前）：`go2rtc` 极简架构 |
| :--- | :--- | :--- |
| **核心组件** | `mediamtx.exe` + `web_server.py` + `capture_agent.py` + `RemoteDeskService.exe` (C#) | **单个 `go2rtc.exe`（~15MB）** + `desktop_audio.py` + 单文件 `www/index.html` |
| **代码量与维护成本** | 15+ 个文件，跨 Python/C#/JS/YAML | 精简至 11 个源码与脚本文件，核心逻辑仅 1 个网页 + 1 个音频脚本 |
| **按需推流与停流灭灯** | 自研轮询 MediaMTX `readers` + 60s 超时定时器 | **`go2rtc` 原生管理 `exec:` 生命周期**：断开 WebRTC 连接秒停 FFmpeg、灭摄像头灯 |
| **WebRTC 协商与穿透** | 自建 WHEP 反向代理与 `Location` 重写 | **`go2rtc` 原生 `/api/webrtc` 与多网卡 ICE 候选**（自动识别 Tailscale `100.x.x.x`） |
| **鉴权与日志** | 自研 Cookie 会话与限流器 | `go2rtc` 原生 HTTP Basic Auth + `/api/streams` + `/api/log` |
| **外部 Python 依赖** | `pyaudiowpatch` | `pyaudiowpatch`（仅系统声音环回需要） |
| **远程桌面稳定性** | 受 FFmpeg 9.1 参数变更和双进程通信影响 | 极简可靠，单个组件崩溃计划任务自动拉起 |

### 2.2 与主流开源方案对比（含 Phase 2 远程控制视角）

开源生态中“远程桌面控制”与“多路音视频监控”天然分属两条赛道，没有单一项目原生包圆全部需求：

| 方案 | 桌面 + 键鼠控制 | 系统声 + 独立麦分轨 | 独立摄像头窗口 | 纯浏览器直看 | 主要短板 |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **`RustDesk`** | ⭐⭐⭐⭐⭐（含锁屏/UAC） | 仅系统声 | ❌ | 开源版以客户端为主 | 无摄像头/分轨麦；需装客户端 |
| **`Sunshine + Moonlight`** | ⭐⭐⭐⭐⭐（4K 高帧极稳） | 仅系统声 | ❌ | 需另搭 `moonlight-web` | 偏游戏串流，无摄像头/分轨麦 |
| **`OBS Studio + MediaMTX`** | ❌（仅查看） | 混音为主 | 可拼画中画 | ✅ | 需桌面常驻重型 GUI 软件，无法按需灭灯 |
| **`MeshCentral`** | ⭐⭐⭐（原生 Win 服务） | 弱 | 有但老旧 | ✅ | 运维级低帧率，看 2K/4K 体验差 |
| **当前 `go2rtc` + `input_agent.py`（规划）** | ⭐⭐⭐⭐（日常操作流畅） | ✅ 独立分轨 | ✅ 独立纯视频 | ✅ 单网页闭环 | 仅无法点击 UAC 变暗弹窗与 `Win+L` 锁屏 |

---

## 三、系统总体架构与数据流

### 3.1 总体架构图

```mermaid
flowchart TD
    subgraph Office["公司电脑 / 控制端"]
        Browser["现代浏览器 (Chrome / Edge)"]
    end

    subgraph VPN["虚拟局域网 (加密隧道)"]
        TS["Tailscale / ZeroTier (100.x.x.x)"]
    end

    subgraph Home["家里 Windows 10 主机 (Session 1 交互桌面)"]
        Task["计划任务: RemoteDeskGo2RTC (Highest 权限, AtLogon)"]
        VBS["scripts/launch_hidden.vbs (无黑框保活)"]
        Updater["scripts/auto_update.ps1 (开机静默 git pull --ff-only)"]
        G2R["bin/go2rtc/go2rtc.exe (:1984 HTTP / :8555 WebRTC / 127.0.0.1:8554 RTSP)"]
        UI["www/index.html (单文件暗黑控制台)"]

        subgraph Workers["按需拉起的 exec 子进程池 (无观众时零占用)"]
            FFDesk["FFmpeg ddagrab (桌面原生分辨率 H.264)"]
            PyAud["scripts/desktop_audio.py (PyAudioWPatch WASAPI Loopback)"]
            FFAud["FFmpeg aresample -> libopus (系统声)"]
            FFMic["FFmpeg dshow -> libopus (独立麦克风)"]
            FFCam["FFmpeg dshow -> H.264 (纯视频摄像头)"]
        end
    end

    Browser -- "HTTP Basic Auth + /api/webrtc" --> TS
    Browser <-- "WebRTC 媒体流 (H.264 + Opus)" --> TS
    TS --> G2R
    G2R -- "static_dir: www" --> UI

    Task --> VBS
    VBS -- "1. 最多等 15s 检查更新" --> Updater
    VBS -- "2. 阻塞等待并监控崩溃" --> G2R

    G2R -. "按需 exec + {output}" .-> FFDesk
    G2R -. "按需 exec + {output}" .-> PyAud
    PyAud -- "pipe:0 原生 PCM" --> FFAud
    G2R -. "按需 exec + {output}" .-> FFMic
    G2R -. "按需 exec + {output}" .-> FFCam

    FFDesk -- "RTSP/TCP" --> G2R
    FFAud -- "RTSP/TCP" --> G2R
    FFMic -- "RTSP/TCP" --> G2R
    FFCam -- "RTSP/TCP" --> G2R
```

### 3.2 按需推流与断开自动停流时序

```mermaid
sequenceDiagram
    actor User as 用户（公司浏览器）
    participant G2R as go2rtc.exe (:1984/:8555)
    participant FF as FFmpeg / desktop_audio.py

    Note over G2R,FF: 平时无人观看：仅驻留 go2rtc (~20MB, CPU ~0%)，摄像头指示灯熄灭
    User->>G2R: POST /api/webrtc?src=desktop (SDP Offer)
    G2R->>FF: 触发 exec 启动桌面抓屏 + WASAPI 系统声音采集
    FF->>G2R: RTSP/TCP 推送 H.264 (-bf 0) 与 Opus 到 127.0.0.1:8554
    G2R-->>User: 返回 SDP Answer，建立 WebRTC 直连
    User->>G2R: (可选) 点击「开启麦克风」POST /api/webrtc?src=mic
    G2R->>FF: 独立启动 dshow 麦克风 -> Opus 推流
    User->>G2R: 关闭「麦克风」或点击「断开停流」/ 关闭网页
    G2R->>FF: 检测到消费者归零，终止对应子进程
    Note over G2R,FF: pipe:0 关闭触发 EOF，无孤儿进程，摄像头灯自动熄灭
```

### 3.3 端口与进程清单

| 端口 / 协议 | 监听地址 | 用途 | 防火墙放行 |
| :--- | :--- | :--- | :---: |
| `TCP 1984` | `:1984` | `go2rtc` Web 控制台、`/api/streams`、`/api/log`、`/api/webrtc` | 是（`RemoteDesk go2rtc Web`） |
| `UDP 8555` | `:8555` | WebRTC 音视频媒体流（首选低延迟） | 是（`RemoteDesk go2rtc WebRTC`） |
| `TCP 8555` | `:8555` | WebRTC 媒体流 TCP 回落（应对严格防火墙） | 是（`RemoteDesk go2rtc WebRTC`） |
| `TCP 8554` | `127.0.0.1:8554` | 仅本机环回 RTSP，供 `exec:` 子进程推流 `{output}` | 否 |
| `TCP 1985`（Phase 2） | `:1985` | 规划中的 `input_agent.py` WebSocket 键鼠控制通道 | Phase 2 添加 |

---

## 四、核心模块与实现逻辑

### 4.1 音视频多流拆分与硬件自适应
相关文件：[go2rtc.yaml](file:///d:/codex%20workspace/remote_desk/go2rtc.yaml)、[go2rtc.example.yaml](file:///d:/codex%20workspace/remote_desk/go2rtc.example.yaml)、[scripts/setup_go2rtc.ps1](file:///d:/codex%20workspace/remote_desk/scripts/setup_go2rtc.ps1)

1. **三路独立流拆分**（外加备用与多屏流）：
   - `desktop`：`ddagrab` 桌面原生分辨率 H.264 视频 + `scripts/desktop_audio.py` 系统声音 Opus 音频。
   - `desktop_low`：`ddagrab` 缩放 `1280:-2` / 20fps / `1200k` 流畅模式（弱网应急）+ 系统声音。
   - `desktop_gdi`：`gdigrab` 20fps / `2000k` 兼容模式（无头/RDP 等禁止 Desktop Duplication 场景应急）+ 系统声音。
   - `desktop2`（检测到 ≥2 块活动显示器时自动生成）：`ddagrab=output_idx=1` 副屏 + 系统声音。
   - `mic`：DirectShow 独立麦克风 → Opus 音频（单独开关，不绑定摄像头）。
   - `camera`：DirectShow 独立摄像头 → H.264 纯视频（无 `-video_size`/`-framerate` 强制输入协商，输出端 `-r 25` 防 UVC 兼容性报错）。

2. **关键视频编码参数**：
   - `ddagrab=output_idx=0:framerate=30:draw_mouse=1:allow_fallback=1,hwdownload,format=bgra`：通过 DXGI 桌面复制抓屏，**彻底消除 `gdigrab` 与硬件光标/MPO 叠加层争抢引起的鼠标闪烁**，`allow_fallback=1` 兼容非 8bit/HDR 格式输出。
   - `-vf format=yuv420p,setpts=PTS-STARTPTS`：保证 WebRTC 标准色彩格式并将起始时间戳归零，避免与音频管线对齐卡死。
   - **`-bf 0`**：严格关闭 B 帧（WebRTC 浏览器实时解码遇到 B 帧会出现花屏、卡顿或黑屏）。
   - **`-rc cbr` + `-g 30`**：恒定码率 + 1 秒关键帧间隔，兼顾文字锐度和弱网快速恢复。

3. **硬件与真实物理分辨率自动探测**（`setup_go2rtc.ps1`）：
   - 通过 `ctypes` 调用 Win32 `EnumDisplaySettingsW(None, -1, ...)` 获取**不受 Windows DPI 缩放影响的原生物理分辨率**；
   - 通过 `EnumDisplayDevicesW` 枚举 `DISPLAY_DEVICE_ATTACHED_TO_DESKTOP` 计算活动显示器数量；
   - 对 `h264_nvenc`、`h264_qsv`、`h264_amf`、`libx264` 逐个做 0.1s `lavfi` 空编码实测，自动选择首个真正可用的硬件编码器并写入 UTF-8 无 BOM 的 `go2rtc.yaml`：

| 分辨率档位 | 主流 `desktop` 分辨率 | 码率 (`-b:v / maxrate / bufsize`) | NVIDIA 编码参数（RTX 4060 / 5070） | AMD 核显编码参数 |
| :--- | :--- | :--- | :--- | :--- |
| 4K（`width >= 3200`） | 原生 4K | `8000k / 10000k / 12000k` | `-preset p3 -tune ull -zerolatency 1 -rc cbr -bf 0 -g 30` | `-usage ultralowlatency -rc cbr -bf 0 -g 30` |
| 2K（`width >= 2200`） | 原生 2K | `5000k / 6000k / 7500k` | 同上 | 同上 |
| 1080p 及以下 | 原生分辨率 | `3500k / 4200k / 5250k` | 同上 | 同上 |

### 4.2 WASAPI 系统声音采集与热切换
相关文件：[scripts/desktop_audio.py](file:///d:/codex%20workspace/remote_desk/scripts/desktop_audio.py)

1. **解决 FFmpeg 无法直接抓 WASAPI Loopback 的问题**：使用 `PyAudioWPatch` 捕获 Windows 默认扬声器的环回音频流。
2. **20ms 漂移补偿静音填充时钟**：系统完全静音时 WASAPI 回调不会推送数据；脚本以 `time.monotonic()` 驱动 20ms 节拍器，缓冲区有数据就发真实 PCM，无数据就补零静音字节，同时把缓冲上限锁在 `200ms`，防止延迟累积或 FFmpeg 等待音频输入而卡死。
3. **原生采样率透传 FFmpeg `swresample`**：启动前先探测回环设备的原生 `(src_rate, src_channels)`，直接以 `-f s16le -ar <src_rate> -ac <src_channels> -i pipe:0` 喂给 FFmpeg `-af aresample=48000:async=1,asetpts=PTS-STARTPTS`，**正常情况下完全避免纯 Python 逐采样重采样**（保留纯 Python `_fallback_convert_pcm()` 仅在运行中热切到不同规格声卡时兜底）。
4. **默认输出设备热切换**：未通过 `--device-index` 固定设备时，每 5 秒检查一次 Windows 默认播放设备名称；插拔耳机或切换扬声器后自动关闭旧流并重开到新设备。
5. **无孤儿进程保证**：`go2rtc` 停止 `python.exe` 时关闭 `pipe:0` 管道触发 FFmpeg EOF，同时脚本在 `SIGINT`/`SIGTERM`/`finally` 中主动清理 PyAudio 与 FFmpeg 子进程。

### 4.3 暗黑工作室前端控制台
相关文件：[www/index.html](file:///d:/codex%20workspace/remote_desk/www/index.html)（单文件，零外部 CDN/JS 依赖）

- **三路独立 WebRTC 播放器**：
  - `desktopPlayer`（`<video>` + 系统音频，`video: true, audio: true`），支持动态 `switchStream()`；
  - `micPlayer`（隐藏 `<audio id="audio-mic">`，纯音频 `recvonly`），由桌面窗口「开启/关闭麦克风」独立控制；
  - `cameraPlayer`（`<video id="video-camera" muted>`，纯视频 `recvonly`）。
  - 每次建连等待 ICE 收集完成（上限 `800ms`）以包含全部 Tailscale/LAN 候选地址，再 `POST /api/webrtc?src=<stream>` 完成 SDP 协商。
- **自由拖放与八向缩放窗口**：
  - 基于 Pointer Events + `setPointerCapture` 实现标题栏拖拽与 `n/s/w/e/nw/ne/sw/se` 八向边缘/角手柄缩放（最小 `340×260`），点击置顶；
  - 四种模式（`split`、`desktop`、`camera`、`pip`）各自独立存储位置与尺寸至 `localStorage`（`rd_window_rects_v2`），单窗模式默认 100% 铺满画布并支持自由拖动与缩放；
  - `≤768px` 移动端自动回退为纵向堆叠卡片。
- **实用交互与自愈机制**：
  - **动态画质/源切换条**：从 `/api/streams` 自动识别 `desktop` / `desktop_low` / `desktop_gdi` / `desktop2`，连接中一键无缝切流；
  - **主机别名与多机书签**：支持 URL `?name=家-RTX5070` 或点击顶栏主机徽章重命名（`rd_host_alias_v1`），内置 4 机书签浮窗（`rd_host_bookmarks_v1`）；
  - **断线指数退避自动重连**：非手动断开导致的 `failed`/`disconnected`，按 `2s → 4s → 8s → 12s → 15s`（最多 5 次）自动重连，手动点击「断开停流」立即取消定时器；
  - **音频记忆与自动播放解锁**：独立保存系统声与麦克风音量/静音（`rd_audio_prefs_v1`）；遇浏览器拦截带声自动播放时弹出统一「点击开启声音」按钮；
  - **可关闭提示条**：首次打开默认显示，点击 `✕` 永久收起（`rd_hint_dismissed_v1`），顶栏 `?` 可随时重新打开；
  - **一键 PNG 截图 & 双击全屏**：Canvas 抓取 `<video>` 当前帧并按 `<主机名>-<stream>-<时间戳>.png` 下载；
  - **双页签调试浮窗**：`流状态 (/api/streams)` + `实时日志 (/api/log)`（解析 NDJSON 并按 `INF/WRN/ERR` 着色）。
  - **实时遥测**：每 `1.5s` 读取 `pc.getStats()` 展示分辨率、FPS、码率（kbps）和 RTT。

### 4.4 Windows 10 开机静默自启、自动更新与运维脚本
相关文件：[launch_hidden.vbs](file:///d:/codex%20workspace/remote_desk/scripts/launch_hidden.vbs)、[auto_update.ps1](file:///d:/codex%20workspace/remote_desk/scripts/auto_update.ps1)、[install_autostart.ps1](file:///d:/codex%20workspace/remote_desk/scripts/install_autostart.ps1)、[restart.ps1](file:///d:/codex%20workspace/remote_desk/scripts/restart.ps1)、[uninstall_autostart.ps1](file:///d:/codex%20workspace/remote_desk/scripts/uninstall_autostart.ps1)、[run.ps1](file:///d:/codex%20workspace/remote_desk/scripts/run.ps1)

- **为什么用 Session 1 计划任务（`Highest`）而非 Session 0 Windows 服务**：
  - Windows 服务运行在隔离的 Session 0，无法直接访问交互式桌面（`ddagrab`/`gdigrab` 黑屏）、用户态摄像头/麦克风隐私授权以及 WASAPI 音频会话；
  - 以当前用户 `Interactive` + `Highest` 注册计划任务 `RemoteDeskGo2RTC`（`AtLogOn` 触发、无执行时长限制、允许电池运行、失败自动重试 5 次），配合 `wscript.exe //B launch_hidden.vbs` 实现完全无黑框静默后台运行与崩溃保活。
- **开机静默自动更新策略（`scripts/auto_update.ps1`）**：
  1. 探测 `github.com:443` 是否连通（最多等 15s），无网/超时直接跳过并退出 `0`，**绝不阻塞 `go2rtc.exe` 启动**；
  2. 所有 `git` 子进程均设置 `GIT_TERMINAL_PROMPT=0`、`GCM_INTERACTIVE=never` 和 25s 硬超时，防止弹窗或卡死；
  3. 仅当本地**无已跟踪文件改动**时执行 `git pull --ff-only --quiet origin main`；
  4. **绝不修改 `go2rtc.yaml`、`bin/ffmpeg/ffmpeg.exe` 与 `bin/go2rtc/go2rtc.exe`**（避免上游版本参数变更搞挂无人值守机器）；
  5. 若 `requirements.txt` SHA256 有变化，自动调用 `.venv` 补装依赖；
  6. 全过程写入 `logs/update.log`（>2MB 自动轮转）。
- **运维脚本**：
  - `.\scripts\install_autostart.ps1 -DisableSleep`：注册任务、放行 `TCP 1984` 与 `UDP/TCP 8555` 防火墙，并关闭接电自动休眠/睡眠（`powercfg /change standby-timeout-ac 0`、`hibernate-timeout-ac 0`）；
  - `.\scripts\restart.ps1`：停止任务、精确结束本目录 `go2rtc.exe`（避免残留占用端口）、重新启动任务并等待新 PID 上线（最长 20s）；
  - `.\scripts\uninstall_autostart.ps1`：移除任务、停止进程、清理新旧防火墙规则。

---

## 五、实战踩坑与解决方案复盘

| # | 踩坑现象 | 根本原因 | 解决方案 |
| :-: | :--- | :--- | :--- |
| 1 | Windows 服务抓屏黑屏、采集不到摄像头与声音 | Windows Session 0 隔离及 per-user 隐私权限 | 采用 Session 1 `Interactive` + `Highest` 计划任务 `RemoteDeskGo2RTC`（无人值守配合自动登录） |
| 2 | `UnicodeEncodeError: 'gbk' codec can't encode '\ufffd'` | 中文 Win10 控制台默认 CP936/GBK，管道编解码损坏中文设备名；PowerShell 5.1 逐行解析多行 JSON | 探测脚本子进程强制 `PYTHONUTF8=1` + JSON 输出 `ensure_ascii=True`；PS 端改为 `($JsonText -join "`n") \| ConvertFrom-Json` |
| 3 | FFmpeg 启动 0.1s 退出（`rc=4294967274` / `-22 EINVAL`） | **FFmpeg 9.1** 将 `-thread_queue_size` 改为仅限输出/复用器参数，输入 `-i` 前使用直接报错 | 全面移除所有输入前的 `-thread_queue_size`；所有 `.ps1` 脚本均不自动升级 `ffmpeg.exe` |
| 4 | MediaMTX / YAML 报错 `unknown field "\ufeff..."` | PowerShell 5.1 `Set-Content -Encoding UTF8` 默认写入 UTF-8 BOM | 生成 YAML 时统一使用 `[System.Text.UTF8Encoding]::new($false)` 写入无 BOM UTF-8 |
| 5 | 本机自看时鼠标按帧率闪烁 | `gdigrab` + `-draw_mouse 1` 与本地浏览器硬解/桌面合成器硬件光标层（MPO）冲突 | 切换桌面采集为 **`ddagrab`（DXGI 桌面复制）** 并保留 `desktop_gdi` 应急流 |
| 6 | 2K/4K 屏幕缩到 1080p 后文字发糊 | `scale=1920:-2` 缩放损失文字锐度 | 恢复**显示器原生物理分辨率**编码，并按 4K `8000k` / 2K `5000k` / 1080p `3500k` 匹配码率 |
| 7 | 切到「仅看摄像头」后仍只占半屏且不能拖动 | 双路分屏残留的内联 `style.left/top/width/height` 覆盖了 CSS `inset: 0`，且单窗禁用了拖动手柄 | 改为 `split/desktop/camera/pip` 四套独立矩形持久化（`rd_window_rects_v2`），单窗默认铺满且同样支持自由拖放缩放 |
| 8 | `Stop-ScheduledTask` 后 `go2rtc.yaml` 改动不生效 | 计划任务停止只结束了外壳 `wscript.exe`，子进程 `go2rtc.exe` 仍占端口 | 新增 [scripts/restart.ps1](file:///d:/codex%20workspace/remote_desk/scripts/restart.ps1) 按路径精确结束 `go2rtc.exe` 后再重启任务 |
| 9 | 远程重启后连不上 / 黑屏 | Win10 默认空闲睡眠或未接显示器停止输出桌面帧 | 家里机器安装时加 `-DisableSleep`；无显示器场景插 HDMI/DP 显卡欺骗器；无人值守配置 `netplwiz` / `Sysinternals Autologon` |

---

## 六、安全模型与隐私边界

1. **网络隔离**：不直接暴露端口到公网，所有远程流量走 **Tailscale / ZeroTier** 端到端加密隧道；本地 `rtsp` 仅监听 `127.0.0.1:8554`。
2. **认证与配置隔离**：`go2rtc.yaml`（含 `api.password` 与本机设备名）已被 [.gitignore](file:///d:/codex%20workspace/remote_desk/.gitignore) 排除，仓库仅提交脱敏后的 `go2rtc.example.yaml`；访问 `:1984` 需通过 HTTP Basic Auth（支持进一步用 `tailscale serve --bg http://127.0.0.1:1984` 套 HTTPS）。
3. **隐私保护与低干扰**：
   - 默认按需启动，平时无人观看时**不抓屏、不录麦、不开摄像头（指示灯熄灭）**；
   - 关闭页面或断开连接立即释放所有采集设备；
   - 更新脚本只拉取自己仓库的 `main` 分支，不自动执行不可控的上游二进制替换。

---

## 七、Phase 2 实现状态（分支 B：极简单进程网页远控，已落地）

按务实收敛路线，保留 `go2rtc` 单文件极简架构，**未引入**自研 `gateway.py`、命名管道或多租户 RBAC，已落地轻量单进程远控方案：

- **后端组件**：[scripts/input_agent.py](file:///d:/codex%20workspace/remote_desk/scripts/input_agent.py)（基于 `aiohttp` WebSocket + 64 位安全 `ctypes` Win32 `SendInput`，默认仅监听 `127.0.0.1:1985`）。
- **同源接入**：推荐通过 `tailscale serve` 直接按路径分流（`/` → `127.0.0.1:1984`，`/control/v1` → `127.0.0.1:1985/control/v1`），零额外开放端口，远控异常不影响观看。
- **安全与防卡键**：独立 `control.json` 随机 32 字节强 Token（不复用观看密码、仅存浏览器 `sessionStorage`、不进 URL）；同 IP 连续 5 次失败锁定 60 秒；单控制者互斥；`HeldInputTracker` 在断开、失焦、心跳超时（5s）、空闲超时（600s）、最长租约（1800s）或显示器拓扑变更时按 **LIFO 反序**释放全部按住的键鼠。
- **前端模块**：[www/control.js](file:///d:/codex%20workspace/remote_desk/www/control.js)（黑边扣除 CSS 坐标映射、60Hz 移动合并、`bufferedAmount` 防积压、首次点击仅聚焦、IME 合成过滤、`Ctrl+Alt+End` 本地退出、全屏 `keyboard.lock`），配合 [www/index.html](file:///d:/codex%20workspace/remote_desk/www/index.html) 快捷热键条与中文/Unicode 文本发送框。
- **运维与安全收敛**：开机同步自动更新已从 `scripts/launch_hidden.vbs` 移除，改为手动 [scripts/update.ps1](file:///d:/codex%20workspace/remote_desk/scripts/update.ps1)；设备与 GPU 零拷贝管线探测已独立为 [scripts/probe_devices.py](file:///d:/codex%20workspace/remote_desk/scripts/probe_devices.py)；防火墙默认限定 `-RemoteAddress`（`100.64.0.0/10, LocalSubnet`）。
- **权限边界**：`RemoteDeskInputAgent` 默认以 `Highest` 运行以支持操作管理员窗口（加 `-ControlLimitedPrivilege` 可降权，但受 Windows UIPI 限制无法点击管理员窗口）；任何权限级别均无法控制 UAC 变暗弹窗与 `Win+L` 安全桌面。
