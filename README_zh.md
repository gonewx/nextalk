# Nextalk

**专为 Linux 设计的高性能语音输入应用，支持本地与云端识别**

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform: Linux](https://img.shields.io/badge/Platform-Linux-orange.svg)]()
[![Wayland: Supported](https://img.shields.io/badge/Wayland-Supported-green.svg)]()

简体中文 | [English](README.md)

将语音实时转换为文本，支持 Fcitx5、GNOME 扩展和免插件粘贴。默认使用本地模型离线识别；也可主动配置 DeepSeek 云端识别，停止录音后上传音频。

## 特性

- **离线识别** - 基于 Sherpa-onnx 三引擎：Zipformer 流式引擎（默认推荐，边说边出字，自动补标点）+ Qwen3-ASR 0.6B 离线引擎（精度最高、多语言及中文方言、热词）+ SenseVoice 离线引擎（自动标点），数据不出本地
- **低延迟** - Zipformer 流式引擎边说边转录；离线引擎每段说完即出字；文本上屏链路延迟 < 20ms
- **透明悬浮窗** - 没说话时只有一个随声音起伏的 3D 圆点，出现文字后展开成卡片，不干扰工作流程
- **Wayland 原生支持** - 系统快捷键和文本提交均支持 Wayland
- **双语界面** - 中英双语 UI，在统一设置窗口中切换
- **引擎与模型可选** - 通过托盘“模型选择”热切换 Zipformer / Qwen3-ASR / SenseVoice / DeepSeek 引擎，在设置中选择 Zipformer int8/standard 版本；Qwen3-ASR 支持自定义热词

当前版本：[v0.9.2](https://github.com/gonewx/nextalk/releases/tag/v0.9.2) · [更新说明](CHANGELOG.md)

设置窗口会根据屏幕可用工作区选择初始尺寸，支持拖动缩放，并记住普通窗口的大小。切换到较小屏幕时会自动缩回可见范围；窄窗口中的表单和模型按钮会上下排列，内容过多或字体放大时可以滚动查看。

## 版本升级

正式安装版启动后会在后台检查 GitHub 的新正式版本，每天最多自动检查一次。发现更新时显示桌面通知和托盘提示；录音或识别期间延后通知，不抢占输入焦点。

在托盘中打开“设置”，找到“版本与更新”，可以手动检查更新或关闭自动检查。点击“立即升级”并确认后，应用自动下载、校验安装包，再弹出系统管理员授权。支持 x86_64 Debian/Ubuntu（apt-get）、Fedora/RHEL 系（dnf）和 Arch Linux 系（pacman）；需系统提供 pkexec 和图形认证代理。其他系统、架构或缺少 SHA-256 摘要的发布包可通过“发布页面”手动更新。

下载支持取消，失败后可以重试。安装期间不能录音或退出应用，Fcitx5 可能重启。安装成功后请退出并重新打开 Nextalk，使新版本生效。免插件便携包和自己编译的程序只提示新版本，需要手动下载。开发构建（版本为 `dev`）禁用升级。

## 快速开始

### 安装

**Ubuntu/Debian:**

```bash
# 推荐: apt 会自动安装依赖
sudo apt install ./nextalk_0.9.2-1_amd64.deb
```

> 若使用 `sudo dpkg -i` 安装，dpkg 不会解析依赖，提示缺依赖时需再执行 `sudo apt -f install` 补齐。

**Fedora/CentOS/RHEL:**

```bash
# 推荐: dnf 会自动安装依赖
sudo dnf install ./nextalk-0.9.2-1.x86_64.rpm
```

**Arch Linux / Manjaro / EndeavourOS:**

```bash
# 从发布页下载 Arch 包，pacman 会自动安装依赖
sudo pacman -U ./nextalk-0.9.2-1-x86_64.pkg.tar.zst
```

系统包只会尝试重启已经运行的 Fcitx5；KDE Wayland 上由“虚拟键盘”设置启动的 Fcitx5 不会重启，请重新登录使插件生效；上一次安装停掉 Fcitx5 却没能拉起时，下次安装或下次启动 Nextalk 会自动补起。使用免插件便携包时，解压后直接执行 `./nextalk/nextalk`。

**GNOME (ibus) 发行版（如 Fedora）:**

扩展支持 GNOME 45–51。Fedora 等默认使用 ibus 的 GNOME 桌面上，fcitx5 未作为会话输入法运行，识别文本可通过随包安装的 GNOME Shell 扩展直接上屏。启用扩展并**注销重新登录**后生效，扩展随新版本更新后也要重新登录：

```bash
gnome-extensions enable nextalk@gonewx.com
```

未启用扩展时应用会按环境尝试自动粘贴或提示手动粘贴（见[非 Fcitx5 环境](#非-fcitx5-环境)）。**fcitx5 用户无需任何操作**。

> 注意：GNOME + ibus 下，扩展通过 IBus Panel 支持 Wayland 原生及 X11/XWayland 应用；扩展无法提交时回退剪贴板。该扩展在纯 XIM、Qt-X11 和 Electron 中的提交路径仍待验证。兼容性矩阵中的 Qt 和 VS Code 用例使用 XTest。

**运行时依赖:**

| 依赖 | 说明 |
|------|------|
| `fcitx5` (≥ 5.0) | 可选，提供原生上屏和 Esc 取消 |
| `libgtk-3-0` / `gtk3` | 必需（包管理器自动安装） |
| PulseAudio 或 PipeWire (`pipewire-pulse`) | 音频采集，主流发行版默认自带 |
| `xdg-desktop-portal` + 桌面对应 backend | 快捷键自动注册所需（GNOME 48+/KDE 5.27+ 自带，无需手装） |
| `libayatana-appindicator3-1` / `libayatana-appindicator-gtk3` | 托盘运行库（0.2.13 起 deb/rpm 已声明，包管理器自动安装） |
| `tar` + `bzip2` | 解压模型所需（0.3.0 起 deb/rpm 已声明，包管理器自动安装） |
| `gnome-shell-extension-appindicator` | **仅 GNOME**：显示托盘图标所需的扩展，装后需启用并重登会话（详见[常见问题](#系统托盘图标不显示-gnomefedora)）；KDE 原生支持无需安装 |

### 配置快捷键

**开箱即用（支持的桌面环境）：** 在 KDE Plasma 5.27+、GNOME 48+ 上，应用首次启动会经 XDG Desktop Portal 自动注册全局快捷键（默认 `Super+Z`）。系统会弹出一次授权对话框，确认后立即生效，**无需进入系统设置手动配置**。

**回退（手动配置）：** 在不支持 Portal GlobalShortcuts 的环境（GNOME <48、Hyprland、wlroots/Sway、Ubuntu 22.04/24.04 默认会话）下，应用会静默降级到系统快捷键。此时需手动配置并绑定 `nextalk-toggle` 命令：

**GNOME:**

1. 设置 → 键盘 → 查看和自定义快捷键 → 自定义快捷键
2. 点击"添加快捷键"
3. 名称: `Nextalk 语音输入`
4. 命令: `nextalk-toggle`
5. 快捷键: 按下 `Super+Z` (推荐；`Alt+Space` 已被 GNOME 窗口菜单占用，勿用)

**KDE Plasma:**

1. 系统设置 → 快捷键 → 自定义快捷键
2. 编辑 → 新建 → 全局快捷键 → 命令/URL
3. 触发器: 设置为 `Super+Z`
4. 动作: `nextalk-toggle`

> 当前快捷键模式（Portal / 系统）在设置窗口中显示。

**润色与翻译快捷键：** 润色、翻译功能（见[润色与翻译](#润色与翻译)）有各自的快捷键。

- **Portal 模式：** 一次注册三个快捷键：普通 `Super+Z`、润色 `Super+Shift+Z`、翻译（默认不绑定），可在桌面的快捷键设置里修改。升级后可能需要在系统弹窗或桌面快捷键设置里重新确认新增的快捷键。
- **系统快捷键模式：** 润色绑定 `nextalk-toggle polish`，翻译绑定 `nextalk-toggle translate`。

### 使用

1. **启动应用** - 从应用菜单启动 Nextalk，或运行 `nextalk`
2. **按下快捷键** - 圆点出现并开始录音。灰色表示麦克风还在准备，变红并弹出一圈光波后就可以说话
3. **说话** - 圆点展开成卡片显示识别的文字，最多三行，更长时显示最新的三行（Zipformer 逐字实时显示，Qwen3-ASR/SenseVoice 每段停顿后约 1–2 秒出字）
4. **再次按下快捷键** - 停止录音，文字自动输入到当前应用
5. **中途可以停顿** - 停顿只用来分段，不会结束录音，也不会上屏；用 `nextalk-toggle show` / `nextalk-toggle hide` 做按住说话时，松开说话键才上屏。DeepSeek 在停止录音后上传识别，录音中不显示实时转写，录满 120 秒自动停止并上屏
6. **按 Esc 取消** - 录音中按 Esc 放弃本次输入，文字不会上屏（X11、Fcitx5 插件或 GNOME 扩展可捕获。均不可用时可绑定 `nextalk --cancel`）

> **自动纠错**: 上屏前会自动修正全大写英文、口头禅（嗯、呃）、重复词和中文语境下的半角标点。可在 `~/.config/nextalk/settings.yaml` 的 `text:` 节调整开关，并通过 `replacements` 配置自定义纠错词典（如 `"派森": "Python"`）。

> **首次运行**: 应用会打开模型选择窗口，可点击下载本地语音识别模型。推荐的 Zipformer 约 490MB，安装期间需 1.1GB 以上可用空间，装好后在后台另外下载约 62 MiB 的标点模型，下载失败不影响识别。更看重准确率、需要方言或热词时，可以选 Qwen3-ASR（约 840MB，需 1.8GB 以上可用空间）。也可配置 DeepSeek，无需下载本地模型。解压模型依赖系统 `tar` 与 `bzip2`。升级不会改变正在使用的引擎。

### 润色与翻译

用本地大模型（Qwen3.5，由随包附带的 `llama-server` 运行）在上屏前整理你说的话，全程离线。

- **润色：** 去口头禅和重复、补全标点、处理改口（“三点，不对，四点”整理成“四点”），不改写原话，也不回答文本里的问题。
- **翻译：** 先润色，再译成设置中选定的目标语言（默认 English）。
- **自动补标点：** 使用流式 Zipformer 引擎时自动补标点（可在设置或 `text.auto_punctuation` 中关闭，首次使用会下载约 62 MiB 的标点模型）；其他引擎本身就带标点。

**用法：** 由**结束录音时按的键**决定处理方式。用任意键开始录音，结束时按普通键（原文）、润色键（润色后上屏）或翻译键（翻译后上屏）。润色时卡片分行显示原话、润色结果和译文，正在生成的一行实时更新；圆点在润色时为蓝紫色，翻译时为青色。

- **润色过程中按 Esc**（或任意 Nextalk 快捷键）会立即上屏**原文**；录音过程中按 Esc 仍然是整段作废。
- 出现任何问题（模型未就绪、超时、输出为空或可疑），都会上屏原文，不会丢字。
- 托盘菜单提供 **复制上一次原文**，把最近一次上屏或留在错误卡片里的原文复制到剪贴板。
- 改口处理是**尽力而为**：“X，不对，是 Y”这类能处理；省略标记词或一句话里有多处改口时可能出错。

**模型与耗时：** 润色模型（Qwen3.5-2B，约 1.3 GB）在首次使用时或从设置中下载；模型还没下载好时第一次按润色键会直接上屏原文并开始下载。设置里可换成更轻的 0.8B 模型（约 530 MB，更快但效果更弱）。只有用润色键或翻译键开始录音时才会启动 `llama-server`，空闲 10 分钟后自动退出。结束录音后预计多等约 1 到 3 秒（一般负载下的 8 线程桌面 CPU：短句约 1 秒，93 字一段约 2.6 秒；文本越长耗时越长，大致成正比；机器负载高时更慢。超时按首字计算，长文本只要在持续输出就不会被中途放弃），普通键不受影响。可在 `settings.yaml` 的 `polish:` 节调整线程数、超时、空闲退出和目标语言。

### 命令行参数

| 参数 | 说明 |
|------|------|
| `--toggle` | 切换录音状态 (用于系统快捷键) |
| `--toggle-polish` | 切换录音状态，结束时先润色再上屏 |
| `--toggle-translate` | 切换录音状态，结束时润色并翻译后上屏 |
| `--cancel` | 取消当前录音，不上屏 (等同录音中按 Esc) |
| `doctor [--json] [--self-test] [--export]` | 检查输入能力，不申请权限。加 `--self-test` 在隔离 X11 窗口中验证输入 |
| `audio` | 管理音频输入设备 (交互模式) |
| `audio <序号>` | 按序号直接设置音频设备 |
| `audio --list` | 列出可用设备 (机器可读格式) |
| `audio default` | 恢复系统默认设备 |
| `--help` | 显示帮助信息 |
| `--version` | 显示版本号 |

### 非 Fcitx5 环境

在「设置 → 通用 → 文字输入方式」选择「兼容模式 · 自动粘贴」即可跳过输入法插件。默认的「自动选择」优先使用原生输入通道。

- X11 使用 XTest。普通窗口发送 Ctrl+V，识别到的常见独立终端发送 Ctrl+Shift+V。
- KDE Wayland 建议安装 `wl-clipboard`，在「设置 → 通用 → Wayland 自动粘贴」点击「授权键盘」。授权随本次运行结束。
- Sway 建议安装 `wl-clipboard` 支持粘贴。自动模式还可用 `wtype` 向普通窗口直接输入短文本。无法确认目标窗口时会提示手动粘贴。
- 自动粘贴会临时使用剪贴板，剪贴板历史可能保存识别内容。对隐私敏感的文字请优先使用原生输入通道，并留意手动粘贴兜底。

运行 `nextalk doctor` 查看会话能力。用 `nextalk doctor --export` [导出本地诊断报告](docs/linux-input.md#输入日志与诊断报告)。`nextalk doctor --self-test` 只验证隔离 X11 输入。详见[输入模式与限制](docs/linux-input.md)和[桌面兼容性实测记录](docs/compatibility.md)。

### 系统托盘

应用支持系统托盘（在支持的桌面环境中），菜单提供:

- **模型选择** - 选择已就绪的模型，或通过同行按钮配置／下载
- **设置** - 界面语言、录音设备、快捷键、润色与翻译、Zipformer 选项、版本更新，以及打开配置文件夹
- **复制上一次原文** - 把最近一次上屏或留在错误卡片里的原文（未润色）复制到剪贴板
- **重新连接 Fcitx5** - 输入法通道断开时手动重连
- **关于** - 版本信息与项目地址
- **退出**

点击托盘图标打开菜单，选择「设置」打开设置窗口。再次启动 Nextalk 也会打开设置，没有托盘图标时可以这样做。模型加载时显示目标模型和加载状态；下载时显示进度、当前处理阶段及取消状态。

设置窗口打开时，录音快捷键会显示操作提示。关闭设置后，请点击 IDE 或其他应用的目标输入框，再按快捷键开始录音；关闭设置本身不会启动录音，也不保证恢复打开托盘菜单前的输入焦点。

> **注意**: GNOME 桌面需安装并启用 `gnome-shell-extension-appindicator` 扩展才会显示托盘图标（KDE 原生支持），详见[常见问题](#系统托盘图标不显示-gnomefedora)。无托盘时应用仍可通过 `nextalk --toggle` 命令使用。

## 系统要求

| 组件 | 要求 |
|------|------|
| **操作系统** | Linux (Ubuntu 22.04+ 推荐) |
| **显示服务** | X11 或 Wayland |
| **音频系统** | PulseAudio 或 PipeWire（`pipewire-pulse`） |
| **输入法** | 可选，参见[文字输入方式](docs/linux-input.md) |
| **磁盘空间** | 默认 Zipformer 模型下载约 490MB，安装期间需 1.1GB 以上可用空间，装好后连同标点模型约占 610MB；Qwen3-ASR 下载约 840MB，SenseVoice 约 163MB，安装期间分别需 1.8GB、410MB 以上。空间不够时不会开始下载 |
| **CPU** | x86_64；Qwen3-ASR 为 0.6B 参数模型，CPU 越强出字越快 |

## 配置

### 引擎与模型设置

通过托盘“模型选择”打开统一设置窗口。只有已就绪的模型可选择；未下载或未配置的模型通过同行按钮处理，保存配置不会自动切换引擎。

| 引擎 | 说明 |
|------|------|
| `zipformer` (默认推荐) | 流式引擎：边听边识别，文字逐字出现，自动补标点，中英双语 |
| `qwen3_asr` | Qwen3-ASR 0.6B 离线引擎：VAD 分段后整段识别，精度最高，多语言及中文方言，支持热词；每段说完约 1–2 秒出字。适合更看重准确率、能接受稍慢出字的用户 |
| `sensevoice` | 离线引擎：VAD 分段后整段识别，速度快，自动标点，多语言 (zh/en/ja/ko/yue) |
| `deepseek` | 云端引擎：需要 API Key 和网络，停止录音后上传识别，无需本地模型 |

Zipformer 版本：`standard`（默认，精度更高）/ `int8`（速度快、内存小），在设置里选择，重启应用后生效。

### DeepSeek 云端识别

点击 DeepSeek 同行的“配置”，填写 API Key，可测试连接后保存，再返回模型列表选择 DeepSeek。测试连接会上传生成的 1 秒静音并产生少量 API 用量；录音中取消不会上传，已发出的请求只能尽力取消。服务错误不会自动重试或切换本地引擎。配置文件中的非空密钥优先于 `DEEPSEEK_API_KEY`。详见 [DeepSeek 使用说明](docs/deepseek-asr.md)。

### 配置文件

高级配置: `~/.config/nextalk/settings.yaml`

```yaml
model:
  # ASR 引擎: zipformer | sensevoice | qwen3_asr | deepseek
  engine: zipformer

  deepseek:
    api_key: ""         # 可选；留空时读取 DEEPSEEK_API_KEY 环境变量

  qwen3_asr:
    num_threads: 2       # 推理线程数
    max_new_tokens: 128  # 每段最多生成的 token 数 (1-512)
    hotwords: ""         # 热词，英文逗号分隔，如 "Nextalk,语音输入"
    custom_url: ""

  zipformer:
    custom_url: ""    # 自定义模型下载地址 (留空使用默认)

  sensevoice:
    use_itn: true     # 逆文本正则化
    language: auto    # auto | zh | en | ja | ko | yue
    custom_url: ""

audio:
  input_device: "default"  # 音频输入设备: "default" 或设备名称
```

**音频设备选择:**
- 使用 `"default"` 自动选择系统默认音频设备
- 指定设备名称（如 `"Built-in Audio Analog Stereo"`）使用特定设备
- 使用 `nextalk audio` 命令或设置窗口交互式选择设备

**快捷键配置:**
支持的桌面环境下经 XDG Desktop Portal 自动注册（无需配置）；否则通过桌面环境的原生设置配置，不在此配置文件中。请参阅 [配置快捷键](#配置快捷键) 章节了解设置方法。

## 从源码构建

### 前置条件

```bash
# Ubuntu/Debian
sudo apt install libxtst-dev libatspi2.0-dev libwayland-dev libxkbcommon-dev libgtk-3-dev libayatana-appindicator3-dev libfcitx5core-dev libfcitx5utils-dev libportaudio2 portaudio19-dev cmake build-essential

# 安装 Flutter: https://flutter.dev/docs/get-started/install/linux
```

### 本地构建

```bash
# 使用 Makefile (推荐)
make build

# 或分步构建
make build-flutter    # Flutter 客户端
make build-addon      # 可选，需要 libfcitx5core-dev 和 libfcitx5utils-dev
bash scripts/build-pkg.sh --portable --rebuild  # 免插件便携包
```

### Docker 构建 (跨发行版兼容)

推荐使用 Docker 构建以确保跨发行版兼容性：

```bash
# 增量编译 (推荐)
make docker-build

# 重新完整编译
make docker-rebuild

# 只编译 Flutter
make docker-build-flutter

# 只编译插件
make docker-build-addon
```

### 安装插件

```bash
make install-addon          # 用户级安装
make install-addon-system   # 系统级安装 (需要 sudo)
```

### 运行

```bash
make run          # 开发模式
make run-release  # Release 版本
```

### 构建安装包

```bash
./scripts/build-pkg.sh --deb   # DEB 包
./scripts/build-pkg.sh --rpm   # RPM 包
./scripts/build-pkg.sh --arch  # Arch 包 (需要 docker 或 Arch 主机)
./scripts/build-pkg.sh --all   # 全部格式
```

输出位于 `dist/` 目录。

> 安装包会附带 `llama-server`（llama.cpp）。从源码打包前请先运行 `scripts/fetch-llama.sh` 把它下载到 `libs/llama/`；缺失时 `build-pkg.sh` 会报错退出，`docker-build.sh` 会在宿主机上自动运行它。没有 `llama-server` 时润色和翻译不可用，会上屏原文。

> 📦 维护者发布新版本、CI/CD 自动化、版本管理等完整流程，请参阅 [构建与发布指南](docs/build-and-release_zh.md)。

## 卸载

**Ubuntu/Debian:**

```bash
sudo dpkg -r nextalk
```

**Fedora/CentOS/RHEL:**

```bash
sudo rpm -e nextalk
```

**Arch Linux:**

```bash
sudo pacman -R nextalk
```

用户数据（含已下载的模型，Zipformer 约 530MB，Qwen3-ASR 约 940MB）保留在 `~/.local/share/nextalk/`，如需完全清理请手动删除。

## 项目结构

```
nextalk/
├── voice_capsule/        # Flutter 客户端
│   └── lib/
│       ├── main.dart     # 入口
│       ├── ffi/          # FFI 绑定 (sherpa, portaudio)
│       ├── services/     # 业务逻辑
│       │   ├── asr/      # ASR 引擎抽象层
│       │   └── ...       # 其他服务
│       ├── ui/           # Widget 组件
│       └── l10n/         # 国际化
├── addons/fcitx5/        # Fcitx5 C++ 插件
├── docs/                 # 设计文档
├── scripts/              # 构建脚本
├── tests/compatibility/  # 隔离桌面和虚拟机测试
├── libs/                 # 预编译动态库
├── packaging/            # DEB/RPM 模板
└── Makefile              # 构建入口
```

详细架构设计: [docs/architecture.md](docs/architecture.md)

## 开发

```bash
make test       # 运行测试（默认跳过使用真实麦克风的用例，设 NEXTALK_TEST_MICROPHONE=1 才运行）
make analyze    # 代码分析
make clean      # 清理构建
make help       # 查看所有命令
```

### Linux 桌面回归

```bash
make test-compatibility       # 本机隔离桌面，覆盖 X11 和 Wayland
make test-compatibility-kde   # 单独验证 KDE 无插件 Portal 输入
make test-compatibility-vm    # 使用已准备的 Ubuntu 和 Debian 云镜像
```

三个目标独立运行。`make test` 只运行 Flutter 测试。虚拟机各自运行 X11 用例，GNOME、KWin 和 Sway 在宿主机的私有会话中运行。[测试指南](docs/compatibility.md)列出了依赖、镜像准备步骤、严格模式和报告路径。

## 常见问题

### 系统托盘图标不显示 (GNOME/Fedora)

GNOME 桌面默认不显示 AppIndicator 托盘图标，需要安装并启用 `gnome-shell-extension-appindicator` 扩展：

```bash
# Debian/Ubuntu
sudo apt install gnome-shell-extension-appindicator

# Fedora
sudo dnf install gnome-shell-extension-appindicator
```

安装后**注销并重新登录**（Wayland 会话必须重登才能加载扩展），然后确认扩展已启用：

```bash
gnome-extensions enable appindicatorsupport@rgcjonas.gmail.com
```

重启 Nextalk 后托盘图标即出现。KDE Plasma 原生支持托盘，无需任何配置。

不装扩展时托盘不可见，但应用功能不受影响，仍可通过命令行使用：

```bash
nextalk --toggle  # 切换录音状态
```

### 应用启动时崩溃 (段错误)

0.2.13 已修复 Fedora 上因旧版 `libappindicator` 库导致的启动段错误（托盘插件已改为优先加载 ayatana 实现）。如仍遇到托盘相关崩溃，可临时禁用托盘功能排查：

```bash
NEXTALK_NO_TRAY=1 nextalk
```

配置系统快捷键时使用（回退模式）：

```bash
nextalk-toggle
```

### 快捷键不响应

1. 确认已在系统设置中配置快捷键 (命令: `nextalk-toggle`)
2. 确认 Nextalk 应用正在运行 (检查系统托盘)
3. 测试命令行: `nextalk-toggle`

### 文字无法输入到应用

先运行自检，它会检查 Fcitx5 插件、GNOME 扩展和自动粘贴能力：

```bash
nextalk doctor
```

使用 Fcitx5 但提示插件不可用时，重启 Fcitx5：

```bash
fcitx5 -rd
```

### 模型下载失败

配置自定义下载地址或使用代理：

```yaml
# ~/.config/nextalk/settings.yaml
model:
  qwen3_asr:
    custom_url: "https://your-mirror/qwen3-asr-model.tar.bz2"
  zipformer:
    custom_url: "https://your-mirror/zipformer-model.tar.bz2"
  sensevoice:
    custom_url: "https://your-mirror/sensevoice-model.tar.bz2"
```

代理从环境变量 `https_proxy`、`http_proxy`、`all_proxy` 读取，可以带账号和密码，`no_proxy` 里的地址直接连接。只支持 HTTP 代理，不支持 SOCKS。经过代理下载时也会验证 HTTPS 证书。代理会替换证书的，要先让系统信任它的根证书。提示没有找到 `tar` 或 `bzip2` 时，安装后重试即可，不用重新下载。

### 音频设备问题

如果遇到 "Audio device busy" 错误（如使用 EasyEffects 时），可以选择其他音频输入设备：

**方法一: CLI 交互模式**
```bash
nextalk audio       # 进入交互模式选择设备
```

**方法二: CLI 直接选择**
```bash
nextalk audio --list  # 列出可用设备
nextalk audio 2       # 按序号选择设备
nextalk audio default # 恢复系统默认
```

**方法三: 设置窗口**
托盘图标 → 设置 → 选择麦克风

**调试命令:**
```bash
nextalk audio --list  # 查看应用检测到的设备
pactl list sources    # 系统级调试命令
```

### 改了配置文件不生效

`~/.config/nextalk/settings.yaml` 格式有误时，文件里的设置全部不生效，改用默认设置。启动时会弹出桌面通知，设置窗口顶部也会显示出错的行号。常见原因是引号没有成对，或者把英文引号 `"` 写成了中文引号 `“”`：

```yaml
text:
  replacements:
    "自杀": "治沙“   # 错：结尾是中文引号
    "自杀": "治沙"   # 对
```

改好后重启 Nextalk。

## 贡献

欢迎贡献代码、报告问题或提出建议！

1. Fork 本仓库
2. 创建特性分支 (`git checkout -b feature/amazing-feature`)
3. 提交更改 (`git commit -m 'Add amazing feature'`)
4. 推送分支 (`git push origin feature/amazing-feature`)
5. 创建 Pull Request

## 致谢

- [Sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) - 高性能离线语音识别引擎
- [Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR) - 高精度离线语音识别模型
- [SenseVoice](https://github.com/FunAudioLLM/SenseVoice) - 多语言离线语音识别模型
- [Fcitx5](https://github.com/fcitx/fcitx5) - 现代化输入法框架
- [Flutter](https://flutter.dev) - 跨平台 UI 框架

## 许可证

[MIT License](LICENSE)。第三方组件见 [packaging/licenses](packaging/licenses/README.md)，安装后在 `/opt/nextalk/licenses/`。

---

**问题反馈**: [GitHub Issues](../../issues)
