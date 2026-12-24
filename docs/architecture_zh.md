# 架构文档: Nextalk

简体中文 | [English](architecture.md)

| 日期       | 版本 | 说明 | 作者 |
| :---       | :--- | :--- | :--- |
| 2025-12-21 | 1.1  | 完整架构设计 (Flutter/C++混合架构，模型动态下载) | 架构师 (Winston) |
| 2025-12-28 | 2.0  | 极简架构重构 (SCP-002: 移除快捷键监听，使用系统原生快捷键) | 架构师 (Winston) |
| 2026-07-09 | 2.1  | 棕地校准至 v0.2.8：补记双引擎 ASR 架构（SenseVoice 默认）、silero VAD、音频采集分层（libpulse-simple 主/PortAudio 回退）、并发模型结论、IPC 实际约束、模型校验现状、构建/版本管理约定 | 架构师 (Winston) |
| 2026-07-09 | 2.2  | 新增第四代快捷键方案（Story 3-10）：XDG Desktop Portal `GlobalShortcuts` 应用内自动注册 + 系统快捷键静默降级（渐进增强，叠加不取代） | 架构师 (Winston) |
| 2026-07-10 | 2.3  | Portal 方案 Debian 13/GNOME 48 实测校准：默认触发键改为 `LOGO+z` (Super+Z)、兼容 xdg-desktop-portal-gnome 48.0 假失败 bug、授权对话框等待放宽到 10 分钟、session token 字符约束、app_id 合规要求（desktop 文件反向 DNS 命名） | 架构师 (Winston) |
| 2026-11-01 | 2.4 | 补记 v0.2.14 GNOME 扩展后端；记录 v0.3.3 已发布的 IBus 主 Panel 路径及 Fcitx5 → GNOME 扩展 → 剪贴板三级注入链 | Codex |
| 2026-11-14 | 2.5 | 同步 v0.4.0：四引擎、DeepSeek 云端会话、统一设置窗口与版本号 | Codex |
| 2026-12-07 | 2.6 | 语音窗口改为圆点加卡片；补充麦克风超时与中断、上屏失败、连续按键、启动日志和窗口位置的行为 | Claude |
| 2026-12-07 | 2.7 | 默认引擎改为流式 Zipformer；更新模型校验表，补充标点模型的下载时机 | Claude |
| 2026-12-21 | 2.8 | v0.9.0：Fcitx5 协议的扩展帧，录音途中输入位置改变时不提交；GNOME 扩展自己核对窗口；X11 语音窗口上屏前不再固定等待 | Claude |

## 1. 简介 (Introduction)

**Nextalk** 是一款专为 Linux 设计的高性能语音输入应用，采用混合架构 (Hybrid Architecture)。它结合了现代化的 **Flutter** 前端（负责 UI、流程编排和 AI 推理）与原生的 **C++** 引擎（Fcitx5 插件）来提供系统级输入能力。

系统设计为 **Monorepo (单体仓库)**，包含两个通过 IPC 通信的独立进程：
1.  **Voice Capsule (客户端)**: 一个独立的 Flutter 桌面应用，负责 UI 显示、音频采集、模型管理和语音识别（Zipformer 默认 / Qwen3-ASR / SenseVoice / DeepSeek 云端）。
2.  **Nextalk Addon (服务端)**: 一个轻量级的 Fcitx5 插件，负责接收文本并注入到目标应用程序。

## 2. 高层架构 (High Level Architecture)

### 2.1 系统上下文图

```mermaid
graph TD
    User[用户语音] --> Mic[麦克风]
    Mic --> Capture[AudioCapture 门面]

    subgraph "进程 A: Voice Capsule (Flutter)"
        Capture -- "主路径" --> Pulse[libpulse-simple]
        Capture -- "回退" --> PA[PortAudio]
        Capture -- "FFI (零拷贝)" --> Pipeline[AudioInferencePipeline]
        Pipeline -- "ASREngine 接口" --> Engine{ASR 引擎}
        Engine -- "默认" --> ZF[Zipformer 流式引擎]
        Engine -- "可选" --> QW[Qwen3-ASR 离线引擎]
        Engine -- "可选" --> DS[DeepSeek 云端: 停止后上传]
        Engine -- "可选" --> SV[SenseVoice 离线引擎]
        QW -- "分段" --> VAD
        SV -- "分段" --> VAD[silero VAD]
        ZF -- "端点判定" --> EP[内置端点规则 rule1/2/3]
        Engine -- "文本流" --> Logic[HotkeyController / 业务逻辑]
        Logic -- "状态更新" --> UI[透明语音窗口: 圆点 / 卡片]
        Logic -- "文本 Socket" --> IPC_Text[FcitxClient]
        SingleInstance[单实例管理] -- "--toggle/--show/--hide" --> Logic
        ModelMgr[ModelManager] -- "下载/校验" --> Storage[本地存储 ~/.local/share/nextalk/models]
    end

    subgraph "进程 B: Fcitx5 守护进程"
        IPC_Text -- "nextalk-fcitx5.sock" --> IPC_Server[Nextalk 插件]
        IPC_Server -- "commitString" --> TargetApp[最近输入上下文]
    end

    subgraph "全局快捷键"
        Portal[XDG Portal GlobalShortcuts] -- "Activated 信号" --> Logic
        SystemShortcut[GNOME/KDE 快捷键设置] -- "nextalk-toggle" --> SingleInstance
    end

    subgraph "降级路径"
        Logic -- "Fcitx5 不可用 / 连接失败" --> GNOME[GnomeInjectClient]
        GNOME -- "D-Bus CommitText" --> Panel[GNOME Shell: IBus 主 Panel]
        Panel -- "真实 IBus 焦点上下文: Wayland 或 XWayland" --> TargetApp
        Panel -- "失败" --> IM[Main.inputMethod.commit]
        IM -- "Wayland 原生且有 text-input 焦点" --> TargetApp
        GNOME -- "扩展不可用" --> Clipboard[系统剪贴板]
        IM -- "失败 / 目标不可达" --> Clipboard
        Clipboard -- "用户手动粘贴" --> TargetApp
    end
```

> **SCP-002 变更说明**: 快捷键监听已从 Fcitx5 插件中移除。应用自身不做任何客户端全局按键抓取（Wayland 架构禁止），改由两条并存路径触发：
> 1. **第四代（Story 3-10，渐进增强）**：`PortalHotkeyService` 通过 XDG Desktop Portal `org.freedesktop.portal.GlobalShortcuts` 在应用内自动注册全局快捷键（默认 Super+Z），由桌面环境弹系统授权对话框完成绑定，Activated 信号收敛到 `HotkeyController.instance.toggle()`。
> 2. **第三代（回退，硬需求）**：系统原生快捷键设置绑定 `nextalk-toggle` 触发器命令。Portal backend 不支持时（GNOME <48、wlroots、Ubuntu LTS 默认会话）静默降级到此路径。
>
> 两者**叠加不取代**：Portal 是渐进增强，系统快捷键回退始终保留（NFR3 基线 Ubuntu 22.04+ 不支持 Portal GlobalShortcuts）。

### 2.2 目录结构 (Monorepo)

项目采用严格的 Monorepo 结构，分离前后端代码与外部依赖。

```text
nextalk/
├── docs/                     # 设计文档 (PRD、架构、UX 规范、开发陷阱)
├── scripts/                  # DevOps 脚本 (build-pkg.sh、docker-build.sh、install_addon.sh、release.sh)
│   └── poc/                  # IBus Panel 注入验证脚本
├── version.yaml              # 版本权威来源 (app_version / addon_version)
├── libs/                     # 外部预编译动态库 (.so)
│   ├── libsherpa-onnx-c-api.so
│   └── libonnxruntime.so
├── addons/                   # [后端] Fcitx5 C++ 插件与 GNOME 扩展
│   ├── gnome/
│   │   └── nextalk@gonewx.com/ # Shell 扩展（D-Bus 注入与 Esc 取消）
│   └── fcitx5/
│       ├── CMakeLists.txt
│       └── src/              # nextalk.cpp / nextalk.h / nextalk.conf.in
└── voice_capsule/            # [前端] Flutter 客户端
    ├── pubspec.yaml
    ├── linux/                # Linux 构建配置 (CMakeLists.txt、C++ Runner 改造)
    ├── assets/               # 仅图标、字体等轻量资源 (不含模型)
    └── lib/
        ├── main.dart         # 入口：命令行参数处理 + 单实例 + 服务装配
        ├── app/              # 应用外壳
        ├── cli/              # CLI 子命令 (audio 设备管理)
        ├── constants/        # 常量 (settings/tray/hotkey/window/animation/capsule_colors)
        ├── ffi/              # Native 绑定层
        │   ├── sherpa_onnx_bindings.dart    # 流式识别 C-API
        │   ├── sherpa_offline_bindings.dart # 离线识别 C-API (SenseVoice)
        │   ├── sherpa_vad_bindings.dart     # VAD C-API (silero)
        │   ├── sherpa_ffi.dart
        │   ├── libpulse_ffi.dart            # 设备枚举
        │   ├── libpulse_simple_ffi.dart     # 音频采集主路径
        │   └── portaudio_ffi.dart           # 音频采集回退路径
        ├── l10n/             # 国际化 (zh/en ARB)
        ├── services/         # 业务逻辑
        │   ├── asr/          # ASR 引擎抽象层
        │   │   ├── asr_engine.dart          # ASREngine 接口
        │   │   ├── asr_engine_factory.dart  # 按配置构造引擎
        │   │   ├── engine_initializer.dart  # 初始化/模型检查
        │   │   ├── qwen3_asr_engine.dart   # 离线引擎 (可选，精度最高)
        │   │   ├── deepseek_asr_engine.dart # 云端录音会话
        │   │   ├── deepseek_asr_client.dart # HTTPS 上传与错误映射
        │   │   ├── sensevoice_engine.dart   # 离线引擎 (可选)
        │   │   └── zipformer_engine.dart    # 流式引擎 (默认)
        │   ├── audio_capture.dart           # 采集门面 (Pulse 主/PortAudio 回退)
        │   ├── pulse_audio_capture.dart     # libpulse-simple 采集实现
        │   ├── audio_device_service.dart    # 设备枚举与选择 (Story 3-9)
        │   ├── audio_inference_pipeline.dart# 采集→VAD→推理流水线
        │   ├── sherpa_service.dart
        │   ├── model_manager.dart           # 三类模型下载与管理
        │   ├── settings_service.dart        # 配置管理 (SharedPreferences + YAML)
        │   ├── hotkey_controller.dart       # 业务状态机 (idle/recording/submitting)
        │   ├── hotkey_service.dart          # 快捷键配置加载 + hotkeyMode 状态 (portal/system)
        │   ├── portal_hotkey_service.dart   # 第四代 Portal GlobalShortcuts 自动注册 (Story 3-10)
        │   ├── single_instance.dart         # 单实例 + 命令转发 socket
        │   ├── fcitx_client.dart            # 文本上屏客户端 + 剪贴板回退
        │   ├── gnome_inject_client.dart     # GNOME 扩展 D-Bus 客户端
        │   ├── tray_service.dart            # 系统托盘
        │   ├── language_service.dart        # 界面语言切换 (Story 3-8)
        │   ├── window_service.dart          # 窗口显隐/定位
        │   ├── flutter_window_backend.dart
        │   └── animation_ticker_service.dart
        ├── state/            # 语音窗口的状态模型
        ├── ui/               # Widget 组件 (含 init_wizard/ 初始化向导)
        └── utils/            # 工具 (clipboard_helper 等)
```

## 3. 技术栈 (Technology Stack)

| 组件 | 技术 | 版本 | 选型理由 |
| :--- | :--- | :--- | :--- |
| **前端 UI** | Flutter (Dart) | 3.x+ | Linux 上最佳的真透明无边框渲染能力。 |
| **ASR 引擎 (默认)** | Sherpa-onnx Zipformer (流式) | Latest | 边听边识别，低延迟；int8/standard 双版本；标点由 CT-Transformer 模型补上。 |
| **ASR 引擎 (可选)** | Qwen3-ASR 0.6B | — | 本地分段识别，精度最高，支持热词。 |
| **ASR 引擎 (云端)** | DeepSeek | HTTPS | 停止后上传完整录音，需要 API Key。 |
| **ASR 引擎 (可选)** | Sherpa-onnx SenseVoice (离线) | Latest | VAD 分段后整段识别，精度高，多语言，支持 ITN。 |
| **端点检测 (SenseVoice)** | silero VAD (经 sherpa-onnx VAD API) | Latest | 独立 VAD 模型，负责离线路径分段。 |
| **端点检测 (Zipformer)** | sherpa-onnx 内置端点规则 (rule1/2/3) | Latest | 流式路径不加载 silero VAD。 |
| **音频采集 (主)** | libpulse-simple | Latest | 设备名与系统设置一致、自动重采样、适配 PipeWire/PulseAudio。 |
| **音频采集 (回退)** | PortAudio | v19 | 非 PulseAudio 系统兼容。 |
| **设备枚举** | libpulse | Latest | 设备列表与系统设置一致 (PipeWire/PulseAudio)。 |
| **语言绑定** | `dart:ffi` | Native | 与 C 库零开销互操作。 |
| **IPC** | Unix Domain Socket | Standard | 简单、安全、低延迟的本地通信。 |
| **后端插件** | C++ | C++17 | Fcitx5 原生插件硬性要求。 |

## 4. 核心组件设计 (Core Component Design)

### 4.1 Fcitx5 插件与协议

**角色**: 文本注入服务。接收 Flutter 客户端的文本，经 Fcitx5 的 `commitString` 接口注入目标应用。

> **SCP-002 简化**: 插件职责收敛为仅文本上屏，快捷键监听与配置同步已移除。

#### 4.1.1 Socket 架构

插件使用单一 Unix Domain Socket 通信：

| Socket 路径 | 方向 | 用途 | 协议 |
| :--- | :--- | :--- | :--- |
| `$XDG_RUNTIME_DIR/nextalk-fcitx5.sock` | Flutter ↔ 插件 | 记住输入位置、文本上屏 | 长度前缀 + UTF-8，或扩展帧；每条请求回复 1 字节 |

* **传输层**: Unix Domain Socket (Stream 模式)。
* **安全**: 插件在 bind 后对 socket 文件强制 `chmod 0600`（仅属主读写）。
* **协议定义**:

| 偏移 | 类型 | 大小 | 说明 |
| :--- | :--- | :--- | :--- |
| 0 | `uint32` | 4 | **长度** (Little Endian)。后续字符串的字节长度。 |
| 4 | `bytes` | N | **载荷**。UTF-8 编码文本。 |

上表是普通帧：有输入焦点就提交，回复 `3` 已提交，`2` 没有焦点、未提交。旧插件还可能回复 `1`，只表示已排队。

**扩展帧**（插件 0.4.0，v0.9.0 起）：长度字段最高位置 1，低 31 位是载荷长度。载荷首字节是操作码，其后是内容。

| 操作码 | 内容 | 作用 | 回复 |
| :--- | :--- | :--- | :--- |
| `0x01` | 无 | 记住当前有焦点的输入上下文，覆盖上一次记录 | `0x10` 已记住，`0x11` 当前没有焦点 |
| `0x02` | UTF-8 文本 | 输入位置没变才提交 | `3` 已提交，`2` 没有焦点，`4` 输入位置已变、未提交 |

* 应用在录音开始时发送 `0x01`，不等回复；上屏时发送 `0x02`。判断都在 Fcitx5 主线程执行。规则见[设计方案第 3 节](superpowers/specs/2026-12-21-v0.9-input-target-design.md)。
* 记录只在当前连接内有效，断开即清除。没有记录时照常提交，不核对。
* 旧插件把扩展帧当成超长消息，断开连接且不提交任何内容。应用随即重连，本次连接改用普通帧。旧应用配新插件时行为不变。

* **实际约束**:
    * 单条文本上限 `MAX_MESSAGE_SIZE = 1MB`（扩展帧的操作码不计入），超限、操作码非法或内容不符即断开连接。
    * `recv` 超时 30 秒，超时后以零字节探活判断连接存活。
    * 监听循环顺序处理客户端（单客户端模型），无并发连接支持。
* **已知限制 (设计负债)**:
    * 协议无版本号/魔数，只能靠上述断开行为识别不支持扩展帧的旧插件。回复“已提交”只表示插件已调用 `commitString()`，不保证目标应用已插入文字。
    * `XDG_RUNTIME_DIR` 未设置时回退到 `/tmp/nextalk-fcitx5.sock`（见 §6 安全）。

#### 4.1.2 快捷键方案

**演进**: 快捷键监听已从 Fcitx5 插件移除（SCP-002）。Wayland 架构禁止客户端全局抓键，故应用自身不做任何按键监听，改由两条并存路径触发 `HotkeyController.instance.toggle()`：

**第四代 — Portal 自动注册（Story 3-10，渐进增强）**:

* **服务**: `PortalHotkeyService`（`lib/services/portal_hotkey_service.dart`），经 `package:dbus` 直调 `org.freedesktop.portal.GlobalShortcuts`（`xdg_desktop_portal` 0.1.14 未实现该 portal）。
* **流程**: 探测 `version` 属性 → `CreateSession`（真正 session_handle 从 `Request::Response` 信号提取，非方法返回值；session token 只允许 `[A-Za-z0-9_]`，其余字符须替换，否则被 `xdp_is_valid_token` 以 InvalidArgument 拒绝）→ `BindShortcuts` 注册 `toggle-voice-input`（默认 `LOGO+z` 即 Super+Z——不可用 `ALT+SPACE`，它是 GNOME `activate-window-menu` 默认键，mutter 拒绝 grab 已被 WM 占用的组合）→ 监听 `Activated` 信号。
* **装配**: `main.dart` 用**非阻塞后台 Future**（`unawaited(_setupPortalHotkey())`）发起，portal backend 挂起不拖慢启动主路径。
* **app_id 合规（GNOME 硬约束）**: gnome-control-center 的 GlobalShortcutsProvider 会丢弃 app_id 非法（无 `.` 的非反向 DNS 名）或为空的绑定请求（journal: "Discarded shortcut bind request from application with an invalid app_id"）。因此 desktop 文件必须命名为 `com.gonewx.nextalk.desktop`，且进程需运行在合规 systemd 单元内（如 gnome-shell/gio 启动的 `app[-<launcher>]-com.gonewx.nextalk[-<rand>].scope/.service`）——从终端裸启动时 app_id 为空，Portal 注册必然失败（走系统快捷键回退）。
* **超时分层**: 探测用短超时（2s，快速判定接口缺失），`CreateSession`/`BindShortcuts` 用长超时（10 分钟）。授权对话框会一直挂着等用户操作、`Response` 在用户点按钮时必然发出，长超时仅兜底"既不弹框也不回复"的异常 backend；实测 60s 会在首启用户未及时处理授权框时超时锁定，用户稍后批准也无法在本次会话生效。
* **GNOME 48.0 假失败兼容**: xdg-desktop-portal-gnome 48.0（Debian 13 在售版本）`shell_grab_accelerators_done()` 成功路径漏赋 response（未初始化栈值，上游 commit `27511907` 已修复但 Debian 13 未收录），静默授权绑定实际已生效却回 `Response` code=2。`bindShortcuts` 捕获 `PortalRequestFailedException` 后用 `shortcutsActuallyBound()` 判定：results 携带覆盖全部请求 id 的非空 shortcuts 数组 = 实际绑定成功，按成功处理（真失败路径 results 为空 vardict，不会误判）。
* **生命周期**: 无 restore token（规范不提供），每次启动用稳定 shortcut id + app_id 重新注册，backend 负责记忆用户绑定（GNOME 存于 dconf `/org/gnome/settings-daemon/global-shortcuts/`：`applications` 键为索引，per-app 子路径存快捷键本体；请求与已存储一致时静默批准不弹框）；D-Bus 连接必须全程保活（连接断开 = session 销毁 = 快捷键失效）；单次运行禁重复重绑（避免 GNOME 反复弹窗），但用户在授权框主动取消（`Response` code=1）不锁定，允许后续重试。`dispose` 接入 `TrayService.onBeforeExit` 关闭 session 与连接。
* **失效恢复**: portal 重启或 session 被关闭后重新注册，依次等 1、5、30 秒，次数用完或用户取消后降级到系统快捷键。

**第三代 — 系统快捷键（回退，硬需求）**:

* **配置方式**: GNOME 设置 → 键盘 → 自定义快捷键（或 KDE 等桌面环境的等价设置）
* **命令**: `nextalk-toggle`（轻量触发器，随 deb/rpm 安装为 `/usr/bin/nextalk-toggle`；底层等价 `nextalk --toggle`，另有 `--show`/`--hide`）
* **触发条件**: Portal backend 不支持（接口缺失、版本不足、CreateSession/BindShortcuts 失败或超时）时，`PortalHotkeyService` 静默降级到此路径，降级原因写入 `DiagnosticLogger`，设置窗口展示当前快捷键模式（Portal / 系统）。

**支持矩阵**: KDE Plasma 5.27+、GNOME 48+ 支持 Portal 自动注册；Hyprland 有该接口但忽略建议按键，要手动绑定；wlroots/Sway、Ubuntu 22.04 (GNOME 42)/24.04 (GNOME 46) 默认会话不支持，走系统快捷键回退。

**单实例管理**:
* 应用启动时检测已有实例
* 若已运行，经 Unix Socket（`$XDG_RUNTIME_DIR/nextalk.sock`）转发命令
* 检测和建立 socket 时持有 `nextalk.sock.lock`，同时启动的进程只有一个成为主实例
* 已在运行时再次无参数启动，会让运行中的实例打开设置
* 单实例 socket 用于应用内部通信，与 Fcitx5 插件 socket 相互独立

#### 4.1.3 三级文本注入与剪贴板回退

v0.2.14 引入的 GNOME 扩展后端此前未在本文记录。自 v0.3.3（2026-11-01）起，注入链为 **Fcitx5 插件 socket → GNOME Shell 扩展（IBus 主 Panel → Main.inputMethod）→ 剪贴板**。`HotkeyController` 通过 `decideInjectBackend` 选择后端；Fcitx5 连接类错误也会先尝试 GNOME，再回退剪贴板。其他 Fcitx5 错误保留现有错误 UI 和文本保护流程。

`GnomeInjectClient` 通过会话总线调用扩展 `nextalk@gonewx.com`：目标 `org.gnome.Shell`，对象 `/com/gonewx/nextalk/Inject`，接口 `com.gonewx.nextalk.Inject`，方法 `CommitText(s) → (s)`（返回 `OK` / `ERR: ...`）。探测超时为 500ms，可用性结果缓存（负结果缓存 3 秒），提交失败后使缓存失效。提交前隐藏语音窗口；失败后恢复窗口显示剪贴板提示。

v0.9.0 的扩展另有两个方法。`GetFocusToken() → (s)` 返回当前窗口的内部编号，不含标题和应用名；没有窗口，或当前窗口是 Nextalk 自己时为空。`CommitTextIfFocused(ss) → (s)` 在窗口仍是该编号时才提交，换了窗口返回 `ERR: focus changed`，没有可用窗口返回 `ERR: no focus`，编号为空时不核对。应用在录音开始时取编号，提交时交给扩展核对，不再用 AT-SPI 判断。旧扩展没有这两个方法，仍用 `CommitText`，不核对窗口。Wayland 会话更新扩展后要重新登录才会加载新版。

**上屏前的等待**：语音窗口使用 X11 后端（默认）时，隐藏后立刻提交给 Fcitx5 或新版扩展，只在明确回复“没有焦点”时每 20ms 重试一次，最多 100ms。语音窗口使用 Wayland 后端、旧扩展和粘贴通道仍固定等待 100ms，因为 Wayland 后端的窗口会拿走焦点。

| 条件 / 优先级 | 行为 |
| :--- | :--- |
| 1. Fcitx5 插件 socket 可用 | 通过 `FcitxClient` 提交，不探测 GNOME |
| 2a. GNOME 扩展可用且有真实 IBus 焦点上下文 | `getIBusManager()._panelService.commit_text()` 可达 Wayland 原生及 X11/XWayland IBus 客户端 |
| 2b. Panel 不可用或返回 ERR | 尝试 `Main.inputMethod.commit()`；拒绝 X11/XWayland、无窗口焦点及 `currentFocus` 为 null 的情况（getter 为 undefined 时检查 `_currentFocus`） |
| 3. 扩展不可用、D-Bus 失败/超时或内部两条路径均失败 | 复制到剪贴板；扩展在两条路径均失败时返回 ERR |

Panel 路径跟踪 `focus-in` / `focus-out`，忽略假上下文 `InputContext_1`；焦点状态未知或无真实焦点上下文时返回 ERR。inputMethod 兜底仅可达 Wayland 原生 text-input 客户端。若两个焦点属性均为 undefined，当前代码仍尝试 `im.commit()`，不能视为送达保证。`CommitTextViaPanel` 保留为仅走 Panel 的诊断方法。`GrabCancelKey` / `CancelRequested` 从按键开始录音起捕获 Esc 取消输入，到开始上屏时归还；应用意外退出时，扩展在它离开总线后自动归还；不等窗口出现，也无需让语音窗口获取焦点。

保留剪贴板行为：

1. 检查 Fcitx5 Socket 是否可用，必要时继续尝试 GNOME 后端。
2. 两种后端均无法提交时，将识别文本复制到系统剪贴板。
3. UI 显示提示："已复制到剪贴板，请粘贴"。
4. 2 秒后自动隐藏窗口，由用户手动粘贴。

**上屏失败和取消**：

* Fcitx5 连得上但发送失败时，插件可能已经收到文字，所以不换后端，也不自动重发：文字留在错误卡片里，由用户复制、重试或放弃。剪贴板写入失败也一样。卡片的行为见[界面规范 7.2、7.3](front-end-spec_zh.md#72-错误操作按钮)。
* 连接 Fcitx5 可能要十几秒（每次最多 5 秒，共 3 次）。连接期间退出应用，文字会丢失。
* 开始上屏时，Esc 已经归还给用户的应用，用切换键、按住说话还是“重试提交”都一样：这时按 Esc 不影响 Nextalk，文字照常上屏。要作废文字，执行 `nextalk-toggle cancel` 或 `nextalk --cancel`，在文字写入 Fcitx5、交给 GNOME 扩展或剪贴板之前有效；交给 GNOME 扩展后，扩展上屏失败的，在改用剪贴板之前也有效。
* 经过润色或翻译的文字，取消命令也不作废：润色中执行，放弃润色、上屏原话；润色完成后执行，结果照常上屏。上屏失败后“重试提交”时，取消命令照样能作废它。
* 上一段还在上屏时收到 `show`（按住说话）：等它结束再开始录音，等待期间重新捕获 Esc。松开只放弃这次录音；按 Esc 或执行取消命令，除了放弃这次录音，还会作废还没写入的上一段文字，经过润色或翻译的除外。上一段出错时先显示错误，不开始录音。此时的切换键不起作用。从开始润色到上屏结束，`show` 不排队，也不开始录音；润色中按任何快捷键见 §4.6。

**已知缺口与维护风险**：纯 XIM 应用尚未验证（实测 VM 中 GNOME 启动 `ibus-daemon` 未带 `--xim`）；Qt-X11 和 Electron 尚未验证。非 GNOME 桌面使用 IBus 且无 Fcitx5 时仍只能走剪贴板。`_panelService` 是 gnome-shell 私有字段，升级可能变更，因此保留 inputMethod 路径兜底。SCP-002 否定的是在 emoji 专用槽位注册 **Panel Extension**，并非通过既有的**主 Panel** 提交。详见[研究与 VM 回归记录](research/ibus-support-2026.md#81-poc-实测结果2026-11-01)。

#### 4.1.4 文本上屏流程 (模拟 IME 周期)

为确保终端等应用正确处理输入，`commitText` 模拟完整 IME 周期：

1. **Set Preedit**: 告知应用"正在输入"
2. **Commit Text**: 调用 `commitString()`
3. **Clear Preedit**: 完成输入周期

文本提交给提交时刻有焦点的输入上下文。多个显示服务同时有焦点时，优先选 Wayland 组的，否则选最近获得焦点的。录音开始时插件已记住输入位置（见 §4.1.1），提交时确认换成了别的位置就不提交，应用改为复制并提示。文字不会送回已失去焦点的窗口。

### 4.2 音频与 AI 流水线

#### 4.2.1 音频采集分层

系统采用**分层音频采集策略**，`AudioCapture` 作为统一门面：

```
┌──────────────────────────────┐
│  AudioCapture (门面)          │ ← 统一 read() 接口，设备回退状态跟踪
└──────────────────────────────┘
     │ 主路径                        │ 回退路径
     ↓                              ↓
┌─────────────────────┐   ┌─────────────────────┐
│  PulseAudioCapture  │   │     PortAudio       │
│  (libpulse-simple)  │   │   (Pa_ReadStream)   │
│  pa_simple_read     │   │   直接 ALSA 访问     │
└─────────────────────┘   └─────────────────────┘
```

**libpulse-simple 主路径优势**:
- 设备名与系统设置完全一致（如 "Built-in Audio Analog Stereo"）
- 自动采样率转换（硬件 44100Hz → 应用 16000Hz）
- 与 PipeWire/PulseAudio 完美集成，优雅处理 WirePlumber 节点挂起

**设备枚举**: 使用 libpulse API（`pa_context_get_source_info_list`）列出设备，并以 sink 预查询唤醒挂起的 PipeWire 节点。设备匹配顺序：精确匹配 → 子串匹配 → 智能默认回退。

**占用麦克风**：libpulse 的录音流只在录音时打开。启动时打开一次，确认能用后马上关掉，桌面不会一直显示麦克风使用中。

**换回 libpulse**：启动时 libpulse 在但没有连上的，先用 PortAudio，之后每次开始录音前再试一次，最多等 0.3 秒，成功就换回并关掉 PortAudio 的流。设置里选了设备的，它出现在 libpulse 的列表里才换。没有 `libpulse-simple` 的系统不重试。

**超时和中断**：原生调用可能一直不返回，也不能中断，所以只限制等待的时间（`MicrophoneLimits`），迟到的结果不影响之后的录音。

* 打开设备和打开后的第一次读取，各最多等 10 秒（蓝牙耳机切换到通话模式要几秒）；有声音之后，每次读取最多等 2 秒。
* 录音中设备断开、没有反应或采集出错时停止录音，已识别的文字留在错误卡片里，不自动上屏。DeepSeek 先上传已经录到的部分再显示文字。
* 用切换键录音时，第一次再按切换键会上屏这段文字，不开始新录音；按住说话没有这条。
* 中断过的录音上屏后，提示“录音中断，文字可能不完整”。
* **已知限制**：没有 `libpulse-simple` 的系统使用 PortAudio，录音中 PipeWire 整个重启后，要重启应用才能再录音。

#### 4.2.2 四引擎推理路径（v0.4.0）

`ASREngineFactory` 通过统一的 `ASREngine` 接口构造引擎，`AudioInferencePipeline` 负责采集和会话结束。统一模型选择窗口支持在空闲时切换已就绪的引擎。

| 引擎 | 处理路径 | 输出时机 |
| :--- | :--- | :--- |
| Zipformer（默认） | 流式识别、内置端点规则 | 录音中逐字输出 |
| Qwen3-ASR | 本地模型、VAD 分段 | 每段识别后输出 |
| SenseVoice | 本地模型、silero VAD 分段 | 每段识别后输出 |
| DeepSeek | 内存缓冲录音，停止后通过 HTTPS 上传 | 整段请求完成后输出 |

`DeepSeekAsrEngine` 不加载本地模型；`DeepSeekAsrClient` 将音频编码为 16 kHz 单声道 PCM16 WAV。录音最长 120 秒，到时自动停止并提交，不进行实时转写。录音中取消不会上传；请求发送后尽力取消，服务错误不自动重试或回退本地模型。结果仍经过原有文本处理与三级注入链。

`DeepSeekSettingsStore` 将密钥存入 XDG 配置目录的 `settings.yaml`，限制文件为当前用户读写；非空文件密钥优先于 `DEEPSEEK_API_KEY`。连接测试上传程序生成的 1 秒静音。操作说明见 [DeepSeek 云端识别](deepseek-asr.md)。

#### 4.2.3 数据流与并发模型

采集路径不拷贝，送往识别时拷贝一次：

1. **内存分配**: Dart 用 `calloc` 分配堆外缓冲区（`Pointer<Float>`）。
2. **采集**: 该指针传给 `pa_simple_read`（或回退的 `Pa_ReadStream`），音频数据直接写入该内存。
3. **推理**: 每块声音（100ms，6.4KB）复制后发给识别用的后台 isolate，在那里送入 Sherpa 的 `AcceptWaveform`。缓冲区马上会被下一次读取覆盖，所以必须复制。
4. **结果**: 后台把识别文字发回界面线程，一到就显示，不等下一块声音。

**并发模型**: 流水线在界面线程以异步循环运行。打开、读取和枚举录音设备的原生调用可能长时间不返回，用 `Isolate.run` 放到后台，传递的是缓冲区地址；同一个采集对象同一时刻只有一个调用，它返回之前不释放也不再使用它的流和缓冲区。本地引擎的加载和识别由 `BackgroundAsrEngine` 放在常驻的后台 isolate 里（v0.9.2 起），消息按顺序处理。每次发话有编号，取消时编号写进共享内存，后台跳过还在排队的声音；已经开始的那一段算完即丢弃。切换引擎时先加载新引擎，成功后等到空闲再换掉旧的，失败则旧引擎不变。标点模型仍在界面线程运行，预览只算末尾约 120 字，算完隔 300ms 才再算。

### 4.3 FFI 接口定义

Dart FFI 绑定按 sherpa-onnx C-API 的三组接口拆分：

| 绑定文件 | 覆盖 C-API | 用途 |
| :--- | :--- | :--- |
| `sherpa_onnx_bindings.dart` | OnlineRecognizer/OnlineStream | Zipformer 流式识别 |
| `sherpa_offline_bindings.dart` | OfflineRecognizer/OfflineStream | SenseVoice 离线识别 |
| `sherpa_vad_bindings.dart` | VoiceActivityDetector | silero VAD |
| `libpulse_simple_ffi.dart` | pa_simple_* | 音频采集主路径 |
| `libpulse_ffi.dart` | pa_context_* | 设备枚举 |
| `portaudio_ffi.dart` | Pa_* | 音频采集回退路径 |

```dart
// 绑定结构概念示例
typedef AcceptWaveformC = Void Function(Pointer<Void> stream, Int32 sampleRate, Pointer<Float> buffer, Int32 n);
typedef AcceptWaveformDart = void Function(Pointer<Void> stream, int sampleRate, Pointer<Float> buffer, int n);
```

### 4.4 模型管理

为减小安装包体积，模型文件采用**"按需下载"**策略。

1. **存储路径**: 遵循 XDG Base Directory 规范。
   * 路径: `$XDG_DATA_HOME/nextalk/models`（默认 `~/.local/share/nextalk/models`）
2. **管理的模型（v2.7 更新）**:

| 模型 | 用途 | SHA256 校验 |
| :--- | :--- | :--- |
| Zipformer（int8 与 standard 权重同在一个压缩包） | 流式识别 | ✅ 压缩包有官方校验值，下载即校验 |
| Qwen3-ASR 0.6B | 离线识别 | ✅ 下载后校验压缩包 |
| SenseVoice（int8） | 离线识别 | ✅ 下载后校验；自定义地址的包不校验 |
| silero_vad.onnx | 端点检测（单文件，Qwen3-ASR 和 SenseVoice 共用） | ✅ 下载后校验 |
| CT-Transformer 标点模型 | 给 Zipformer 的文字补标点 | ✅ 下载后校验压缩包 |
| 润色模型（Qwen3.5 GGUF） | 润色和翻译 | ✅ 下载后校验 |

校验值写在代码里，使用自定义下载地址时同样校验（SenseVoice 除外）；手动放入目录的文件不校验。Qwen3-ASR 的下载与配置见 [Qwen3-ASR 说明](qwen3-asr.md)。DeepSeek 无本地模型文件，仅需密钥配置。

标点模型不在下载页里。正在使用 Zipformer 且模型已装好时，在后台下载：启动时、切换到 Zipformer 时、下载页下载完成或检测到模型时、打开自动补标点时；Zipformer 是自己放进目录的，下次录音结束后开始下载。网络出错时，由录音结束触发重试，间隔 1、2、4 … 60 分钟。权限、磁盘、校验、解压或加载出错时，这次运行不再由录音重试，其他时机仍会再试。模型文件损坏时删除并重新下载一次。下载失败只是没有标点，不影响识别和上屏。模型在界面线程加载，所以等到没有录音和上屏时才加载。

**下载和解压**：60 秒收不到数据算网络错误，从断开的地方接着下载，共试三次。取消或离开下载页，只停止这个页面开始的下载。压缩包用系统的 `tar` 解压到目标旁边的临时目录，必需的文件齐全才替换目标。解压失败、取消或应用被结束时，已装好的模型仍可用；留下的目录在下次启动或下次解压时清理。包里的路径和链接不能写到目标目录外面。缺少 `tar` 或 `bzip2` 时说明缺哪个，保留下载好的包，装好后重试不用重新下载。退出应用时结束正在解压的 `tar`。经过代理下载时同样验证 HTTPS 证书。

3. **启动流程**: 应用启动 → 检查所需模型完整性 → 缺失则打开模型选择窗口，由用户选择下载或配置；齐备则初始化引擎。没有保存过引擎的用户（没有配置文件、没有 `engine` 或写法无效），继续使用默认引擎改变之前用的：装了 Qwen3-ASR 就用它，否则依次是 SenseVoice、Zipformer，不打开窗口。一个本地模型都没有才算新安装，默认 Zipformer；之后安装别的模型不会自动切换。生成的配置文件写的是正在使用的引擎；新安装后只装了别的模型、也没有点选过的，下次启动时把配置文件里的引擎改成正在使用的。已有的配置文件没有写引擎的，不改动。DeepSeek 仅检查密钥配置，不下载模型。下载支持进度、处理阶段显示与取消。
4. **模型来源**: GitHub Releases（`k2-fsa/sherpa-onnx`）。
5. **自定义 URL**: 支持经配置文件按引擎（zipformer/sensevoice/qwen3_asr）分别自定义下载地址（2026-07-09 修复：此前 SenseVoice 字段不生效）。
6. **已知限制**: SenseVoice 自定义地址的包仅做存在性/结构检查，供应链完整性依赖下载源可信（见 §6）。

### 4.5 设置服务

设置服务提供引擎/模型选择与高级配置管理。

**架构设计**:
* **双层存储**: 运行时配置用 `SharedPreferences`，高级配置用 YAML 文件。
* **配置出错可见**: YAML 解析失败时整份文件不生效，`SettingsService.configParseError` 记下出错行号（引号没闭合时指向第一行双引号不成对的行）。启动时发桌面通知，设置窗口顶部常驻提示；只记行号和解析器说明，不记文件内容（文件里可能有 API Key）。
* **热切换**: 支持运行时切换引擎，无需重启应用；在设置里选的 Zipformer 版本重启后生效。
* **XDG 规范**: 配置文件路径遵循 XDG Base Directory 规范。

**配置文件结构（v2.1 与实现同步）**:

```yaml
# ~/.config/nextalk/settings.yaml
model:
  # ASR 引擎类型: zipformer | sensevoice | qwen3_asr | deepseek
  engine: zipformer

  deepseek:
    api_key: ""

  qwen3_asr:
    num_threads: 2
    max_new_tokens: 128
    hotwords: ""
    custom_url: ""

  # Zipformer 配置 (流式引擎)
  zipformer:
    # 模型版本 (INT8 或 Standard) 在设置里选择
    # 自定义模型下载地址 (留空使用默认地址)
    custom_url: ""

  # SenseVoice 配置 (离线引擎)
  sensevoice:
    # 逆文本正则化 (如 "一百二十三" → "123")
    use_itn: true
    # 识别语言: auto | zh | en | ja | ko | yue
    language: auto
    custom_url: ""

# 快捷键：Portal 自动注册（支持环境）或经系统设置配置 (命令: nextalk-toggle)，本文件不含快捷键字段

audio:
  # 输入设备: "default" 或系统设置中显示的设备名
  input_device: default
```

**统一设置窗口与系统托盘**：

托盘提供模型选择、设置、重连 Fcitx5、关于和退出；再次启动 Nextalk 也会打开设置。`SettingsWindow` 汇集模型列表、配置与下载，`ModelSelectionView` 仅允许选择已就绪引擎。保存 DeepSeek 配置不会自动切换。

设置窗口是可聚焦的普通不透明窗口，语音窗口保持透明且不抢焦点；`FlutterWindowBackend` 与 Linux runner 的 `nextalk/window` 通道负责切换。设置打开时录音快捷键显示提示；关闭后用户需选中目标输入框并再次触发录音，不自动录音或承诺恢复原焦点。打开设置之前有上屏失败的文字还没处理时，关闭设置后卡片会回来。语言、录音设备、快捷键信息和高级配置入口集中在设置页。

### 4.6 本地大模型润色与翻译 (llama-server 子进程)

润色与翻译由随包附带的 `llama-server`（llama.cpp）子进程运行本地 Qwen3.5 GGUF 模型，Flutter 进程内不加载模型。

* **子进程**：`LlamaServerProcess` 只在用润色键或翻译键开始录音（或普通键开始、润色/翻译键结束）时启动 `llama-server`；空闲 `polish.idle_exit_minutes`（默认 10 分钟）后退出，Nextalk 退出时一并结束（先 SIGTERM，2 秒后仍未退出再 SIGKILL）：托盘“退出”会结束它，Nextalk 自身收到 SIGTERM 或 SIGINT 时也会先结束子进程（最多等 3 秒）再退出。服务运行期间在设置里切换模型，下一次润色会先结束旧进程，再用新的 `-m` 启动。二进制在应用包旁的 `lib/llama/` 查找，也可由 `NEXTALK_LLAMA_SERVER` 指定。
* **Unix socket**：服务通过 `--host` 监听 `$XDG_RUNTIME_DIR/nextalk-llm.sock`（无该变量时使用私有目录 `/tmp/nextalk-llm-<uid>/` 下的 `nextalk-llm.sock`，目录以 0700 权限创建；目录已存在但属主或权限不对、或不是普通目录时拒绝启动，上屏原文），`PolishClient` 经此 socket 调用 OpenAI 兼容的 `/v1/chat/completions`，参数为 `stream: true`、`temperature: 0`、`enable_thinking: false`，流式结果实时显示在卡片中。
* **残留清理**：子进程 PID 写入 `nextalk-llm.pid`。Nextalk 崩溃或被 `kill -9` 后，下次应用启动时在后台清理一次，不必等到按润色键：检查该 PID，只有 `/proc/<pid>/cmdline` 含 `llama-server` 且某个参数正好是本实例的 socket 路径时才结束该进程，然后删除过期 socket。用户自己运行的 `llama-server` 不受影响。每次启动子进程前也会再清理一次。
* **流程**：由结束录音的键决定普通 / 润色 / 翻译。润色和翻译走 `PolishService`：输入先经规则后处理 `TextPostProcessor`，模型输出再经 `PolishOutputGuard` 校验并再次后处理。
* **回退策略**：任何失败都上屏原文，不会什么都不上屏：模型文件缺失（同时后台开始下载）、二进制缺失、进程启动失败、请求出错、超时（`polish.timeout_seconds` 默认 20 秒，是每个阶段的首字超时，含冷启动；开始出字后只在连续 5 秒没有新内容，或超过每阶段上限 `timeout_seconds + 输入字数 × 0.1 秒` 时中止）、输出为空、输出明显比输入长、文本超过 `polish.max_chars`、用户取消（润色中按 Esc 或任意 Nextalk 快捷键）。最近一次上屏的原文保存在内存里，供托盘“复制上一次原文”。普通键路径没有新增 `await` 或模型调用。
* **模型**：Qwen3.5-2B Q4_K_M（默认）或 0.8B，存放在 `$XDG_DATA_HOME/nextalk/models/polish/`，下载后校验 SHA-256，也可用 `polish.model_path` 指定自定义文件。
* **自动补标点**（仅流式 Zipformer）独立于该子进程，在进程内使用 sherpa-onnx 离线标点模型。

## 5. 基础设施与构建系统

### 5.1 版本管理（v2.1 新增）

* **权威来源**: 根目录 `version.yaml`（`app_version` 和 `addon_version`，应用与插件版本独立管理）。
* `scripts/docker-build.sh` 和 `scripts/build-pkg.sh` 读取 `version.yaml`，经 `--dart-define=APP_VERSION` 注入应用；`pubspec.yaml` 的 version 字段不作为发布版本依据。

### 5.2 库链接策略

Flutter 的 Linux 构建使用 CMake，需确保外部 `.so` 库被正确打包。

**链接配置 (`linux/CMakeLists.txt`)**:
1. **系统库**: libpulse/libpulse-simple 从系统动态链接（经 dlopen/FFI 加载）。
2. **捆绑库**: `libsherpa-onnx-c-api.so`、`libonnxruntime.so`、`libportaudio.so.2` 复制到构建产物的 `lib/` 目录。

**RPATH 配置**:

```cmake
# linux/CMakeLists.txt
install(FILES "${PROJECT_SOURCE_DIR}/../libs/libsherpa-onnx-c-api.so"
        DESTINATION "${CMAKE_INSTALL_PREFIX}/lib"
        COMPONENT Runtime)

# 二进制在旁路 lib 目录中查找依赖
set(CMAKE_INSTALL_RPATH "$ORIGIN/lib")
```

### 5.3 打包与分发（v2.1 与 Epic 4 对齐）

| 产物 | 脚本 | 说明 |
| :--- | :--- | :--- |
| DEB / RPM 包 | `scripts/build-pkg.sh` | 版本号取自 `version.yaml` |
| Fcitx5 插件 | `scripts/install_addon.sh` | 一键编译安装 |
| 跨发行版构建 | `scripts/docker-build.sh` | Docker 容器内编译，保证 glibc 兼容 |
| 桌面集成 | 打包内含 | .desktop、图标、自启动 |

**Bundle 结构**（保持轻量，不含模型）:

```text
bundle/
├── nextalk              # 可执行文件
├── lib/
│   ├── libsherpa-onnx-c-api.so
│   ├── libonnxruntime.so
│   ├── libportaudio.so.2
│   └── libflutter_linux_gtk.so
└── data/                # Flutter 自身资源 (无模型)
```

## 6. 安全与错误处理

* **Socket 权限**: C++ 插件对 socket 文件强制 `chmod 600`，防止其他用户进程注入恶意文本。
* **/tmp 回退风险（v2.1 记载）**: `XDG_RUNTIME_DIR` 未设置时插件回退到 `/tmp/nextalk-fcitx5.sock`——世界可写目录下的可预测路径，存在被抢占/符号链接攻击的风险（`chmod 600` 无法防止路径抢占）。缓解：正常桌面会话始终设置 `XDG_RUNTIME_DIR`；该回退仅为异常环境兜底。后续可考虑拒绝启动替代回退。
* **消息上限**: 单条消息上限 1MB，防止畸形长度前缀导致的内存放大。
* **网络权限**: Flutter 客户端仅在模型下载时需要网络。
* **下载校验**: 所有模型下载后都强制校验 SHA256；只有 SenseVoice 配置了自定义地址时不校验（见 §4.4）。
* **音频故障**: 采集流打开失败（如设备独占/不存在）时，UI 以状态指示可视化告警，并可在设置窗口重新选择设备。录音途中的故障见 §4.2.1。
* **日志**: `~/.local/share/nextalk/logs/diagnostic.log` 在每个启动阶段开始前写一行，启动停住时最后一行就是停住的地方；只有主实例写，转发 `--toggle` 等命令的进程不写。应用和 Fcitx5 插件的日志只写文字长度，不写识别、润色或翻译的内容。插件的改动要重启 Fcitx5 才生效：安装 DEB、RPM 和 Arch 包时会自动重启，重启没有成功或手动安装插件时要自己重启。
* **初始化向导（Story 3-7）**: 首次运行引导模型下载、Fcitx5 插件检测与快捷键配置；致命错误弹对话框并给出恢复指引，提交失败保留已识别文本供复制/重试。

## v0.5.0：版本更新与设置窗口

`UpdateService` 从固定 GitHub 仓库检查正式版本，持久化自动检查开关和时间，管理下载、大小与 SHA-256 校验及系统安装状态。设置页承载手动检查、确认升级、取消下载和重试；托盘与桌面通知在录音空闲时提示。安装通过 pkexec 调用 apt-get 或 dnf，期间阻止录音和退出，完成后由用户重新打开应用。

`FlutterWindowBackend` 使用屏幕工作区约束设置窗口，独立保存用户尺寸；设置页通过响应式布局和滚动容纳窄窗口及大字体。

设置窗口的大小、最小尺寸和居中位置都按鼠标所在的屏幕计算，随显示一起提交；没有调整过的尺寸不保存。圆点只保存用户拖动得到的位置，拔掉显示器不改变它。数值见[界面规范 2.3、第 10 节](front-end-spec_zh.md#23-尺寸与布局)。

**窗口的已知限制**：

* 原生 Wayland 上，从设置返回的错误卡片会得到键盘焦点。
* XWayland 下鼠标停在空桌面时，程序读到的鼠标位置可能是旧的，设置窗口可能在另一块屏幕打开。
* 少数情况下，拖动后马上拔掉显示器会记错圆点的位置。
