# Nextalk

**High-performance voice input for Linux with local and cloud recognition**

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform: Linux](https://img.shields.io/badge/Platform-Linux-orange.svg)]()
[![Wayland: Supported](https://img.shields.io/badge/Wayland-Supported-green.svg)]()

[简体中文](README_zh.md) | English

Convert speech to text in real-time, with optional Fcitx5 support. Local models run offline by default. Optionally configure DeepSeek cloud recognition, which uploads audio after recording stops.

## Features

- **Offline Recognition** - Three ASR engines based on Sherpa-onnx: Zipformer streaming engine (default, recommended — real-time, character by character, punctuation added automatically), Qwen3-ASR 0.6B offline engine (best accuracy, multilingual plus Chinese dialects, hotwords) and SenseVoice offline engine (auto punctuation); data never leaves your device
- **Low Latency** - Zipformer streaming engine transcribes as you speak; offline engines output text right after each utterance; text commit path latency < 20ms
- **Transparent Floating Window** - Just a 3D dot that moves with your voice until there is text, then it opens into a card; minimal workflow disruption
- **Native Wayland Support** - System shortcuts and text submission both support Wayland
- **Bilingual UI** - Simplified Chinese / English interface, switchable in the unified settings window
- **Engine & Model Options** - Open Models from the tray to hot-switch Zipformer / Qwen3-ASR / SenseVoice / DeepSeek; select Zipformer int8/standard variants in Settings; Qwen3-ASR supports custom hotwords

Current release: [v0.9.2](https://github.com/gonewx/nextalk/releases/tag/v0.9.2) · [Release notes (Chinese)](CHANGELOG.md)

## v0.5.0 更新

设置窗口适应屏幕工作区，记忆用户调整的尺寸，并支持窄窗口和大字体滚动浏览。

正式安装版支持后台检查更新、桌面和托盘提示，以及设置页手动检查和自动检查开关。用户确认后下载并校验大小和 SHA-256，通过 pkexec 调用 apt-get、dnf 或 pacman 安装 x86_64 DEB/RPM/Arch 包。下载可取消，失败可重试；安装完成后需退出并重新打开应用。开发构建禁用升级；不支持的系统或缺少摘要时提供手动下载入口。

## Quick Start

### Installation

**Ubuntu/Debian:**

```bash
# Recommended: apt installs dependencies automatically
sudo apt install ./nextalk_0.9.2-1_amd64.deb
```

> If you install with `sudo dpkg -i`, dpkg does not resolve dependencies; run `sudo apt -f install` afterwards if it complains about missing ones.

**Fedora/CentOS/RHEL:**

```bash
# Recommended: dnf installs dependencies automatically
sudo dnf install ./nextalk-0.9.2-1.x86_64.rpm
```

**Arch Linux / Manjaro / EndeavourOS:**

```bash
# Download the Arch package from the release page; pacman resolves dependencies
sudo pacman -U ./nextalk-0.9.2-1-x86_64.pkg.tar.zst
```

**Runtime dependencies:**

| Dependency | Notes |
|------|------|
| `fcitx5` (≥ 5.0) | Optional |
| `libgtk-3-0` / `gtk3` | Required (installed automatically by the package manager) |
| PulseAudio or PipeWire (`pipewire-pulse`) | Audio capture, shipped by default on mainstream distros |
| `xdg-desktop-portal` + your desktop's backend | Needed for shortcut auto-registration (bundled with GNOME 48+/KDE 5.27+, no manual install) |
| `libayatana-appindicator3-1` / `libayatana-appindicator-gtk3` | Tray runtime library (declared by deb/rpm since 0.2.13, installed automatically) |
| `tar` + `bzip2` | Required to extract models (declared by deb/rpm since 0.3.0; installed automatically) |
| `gnome-shell-extension-appindicator` | **GNOME only**: extension required to show the tray icon; enable it and re-log after installing (see [FAQ](#system-tray-icon-not-showing-gnomefedora)); KDE supports the tray natively |

Fcitx5 (if running) will automatically restart after installation to load the plugin. If an earlier install stopped Fcitx5 without starting it again, the next install or the next Nextalk launch starts it again.

**GNOME (ibus) distros (e.g. Fedora):**

The extension supports GNOME 45–51. On GNOME desktops that default to ibus (such as Fedora), fcitx5 is not the session input method, so recognized text is committed directly through the bundled GNOME Shell extension. Enable it and **log out and back in** for it to take effect. Do the same after an upgrade updates the extension:

```bash
gnome-extensions enable nextalk@gonewx.com
```

Without the extension enabled, the app automatically falls back to clipboard mode (see [Non-Fcitx5 Environment](#non-fcitx5-environment)). **Fcitx5 users need no action.**

> Note: On GNOME + ibus, the extension uses IBus Panel for Wayland-native and X11/XWayland applications. If the extension cannot commit, it falls back to clipboard. Pure XIM apps remain unverified (GNOME’s ibus-daemon runs without `--xim` in the tested VM); Qt-X11 and Electron are also unverified.

### Configure Hotkey

**Works out of the box (supported environments):** On KDE Plasma 5.27+ and GNOME 48+, the app auto-registers a global shortcut (default `Super+Z`) via XDG Desktop Portal on first launch. The system shows a one-time authorization dialog — confirm it and the shortcut takes effect immediately, no manual setup required.

**Fallback (manual configuration):** On environments without Portal GlobalShortcuts support (GNOME <48, Hyprland, wlroots/Sway, and the default sessions of Ubuntu 22.04/24.04), the app silently falls back to the system shortcut. Configure it manually and bind the `nextalk-toggle` command:

**GNOME:**

1. Settings → Keyboard → View and Customize Shortcuts → Custom Shortcuts
2. Click "Add Shortcut"
3. Name: `Nextalk Voice Input`
4. Command: `nextalk-toggle`
5. Shortcut: Press `Super+Z` (recommended; do NOT use `Alt+Space` — GNOME's window-menu key already occupies it)

**KDE Plasma:**

1. System Settings → Shortcuts → Custom Shortcuts
2. Edit → New → Global Shortcut → Command/URL
3. Trigger: Set to `Super+Z`
4. Action: `nextalk-toggle`

> The current hotkey mode (Portal / system) is shown in Settings.

**Polish and translate hotkeys:** the polish and translate features (see [Polish & Translate](#polish--translate)) have their own hotkeys.

- **Portal mode:** three shortcuts are registered together: normal `Super+Z`, polish `Super+Shift+Z`, and translate (unbound by default). Change them in your desktop's shortcut settings. After upgrading you may need to confirm the new shortcuts again in the system dialog or in your desktop's shortcut settings.
- **System mode:** bind `nextalk-toggle polish` for polish and `nextalk-toggle translate` for translation.

### Usage

1. **Launch App** - Start Nextalk from app menu, or run `nextalk`
2. **Press Hotkey** - The dot appears and recording starts. Gray means the microphone is still warming up; speak once it turns red with one clear wave
3. **Speak** - The dot opens into a card with the recognized text, at most three lines; longer text shows the latest three (Zipformer shows text in real time; Qwen3-ASR/SenseVoice output ~1–2s after each pause)
4. **Press Hotkey Again** - Stop recording, text auto-inputs to current app
5. **Pause If You Like** - A pause only splits the speech into segments; it neither ends the recording nor types the text. With push-to-talk (`nextalk-toggle show` / `nextalk-toggle hide`), text is typed when you release the talk key. DeepSeek uploads and transcribes only after recording stops; it has no live transcript, and at 120 seconds it stops automatically and types the text
6. **Press Esc to Cancel** - While recording, Esc discards the input and nothing is typed (captured by the Fcitx5 addon or GNOME extension; Esc behaves normally otherwise)

> **Auto-correction**: Before committing, Nextalk fixes all-caps English, filler words (um, uh, 嗯, 呃), repeated words and half-width punctuation in Chinese text. Tune it under `text:` in `~/.config/nextalk/settings.yaml`, and add your own fixes via `replacements` (e.g. `"get hub": "GitHub"`).

> **First Run**: The app opens Models, where you can choose to download a local speech recognition model. The recommended Zipformer is ~490MB and needs 1.1GB+ free space during installation; a ~62 MiB punctuation model is then downloaded in the background, and recognition works even if that download fails. If accuracy matters more to you, or you need dialects or hotwords, choose Qwen3-ASR (~840MB, needs 1.8GB+ free space). Alternatively, configure DeepSeek without downloading a local model. Extracting models requires system `tar` and `bzip2`. Upgrading does not change the engine you already use.

### Polish & Translate

A local LLM (Qwen3.5, run through a bundled `llama-server`) can tidy up what you said before it is typed. Everything stays offline.

- **Polish:** removes filler words and repetitions, fixes punctuation and handles self-corrections ("three o'clock, no, four o'clock" becomes "four o'clock"), without rewriting or answering the text.
- **Translate:** polishes first, then translates into the target language chosen in Settings (default English).
- **Auto punctuation:** with the streaming Zipformer engine, punctuation is added automatically (toggle in Settings or `text.auto_punctuation`, ~62 MiB model downloaded on first use). The other engines already output punctuation.

**How to use:** the key that **stops** the recording decides how the text is handled. Start with any key, then stop with the normal key (as-is), the polish key (polished) or the translate key (translated). While polishing, the card shows the original, the polished text and the translation on separate rows, with the current row streaming in; the dot is blue-violet while polishing and cyan while translating.

- Pressing **Esc while polishing** (or any Nextalk hotkey) commits the **original text** immediately. Esc while recording still discards the recording.
- If anything goes wrong (model missing, timeout, empty or suspicious output), the original text is committed; nothing is lost.
- The tray menu has **Copy last original**, which puts the original text last committed or kept in an error card on the clipboard.
- Self-correction handling is **best effort**: simple "X, no, Y" cases work; omitted-marker or multiple corrections in one sentence may be wrong.

**Model and cost:** the polish model (Qwen3.5-2B, about 1.3 GB) downloads on first use or from Settings; the first polish press before it is ready commits the original and starts the download. A lighter 0.8B model (about 530 MB, faster, weaker) is selectable in Settings. `llama-server` only starts when you begin recording with the polish or translate key, and exits after 10 idle minutes. Expect roughly 1 to 3 seconds of waiting after you stop (about 1 s for a short sentence, 2.6 s for a 93-character paragraph on a desktop CPU with 8 threads under typical desktop load; longer passages take proportionally longer, and slower on a heavily loaded machine; the timeout applies to the first token, so a long passage that keeps streaming is not cut off). The normal key is unaffected. Tune the `polish:` section of `settings.yaml` (threads, timeout, idle exit, target language).

### Command Line Options

| Option | Description |
|--------|-------------|
| `--toggle` | Toggle recording state (for system hotkey) |
| `--toggle-polish` | Toggle recording; stopping polishes the text before typing |
| `--toggle-translate` | Toggle recording; stopping polishes and translates the text |
| `--cancel` | Cancel the current recording without typing (same as Esc) |
| `audio` | Manage audio input device (interactive mode) |
| `audio <number>` | Set audio device by index number directly |
| `audio --list` | List available devices (machine-readable) |
| `audio default` | Reset to system default device |
| `--help` | Show help information |
| `--version` | Show version |

### Non-Fcitx5 Environment

[Linux 文字输入方式与免插件便携包](docs/linux-input.md) · [Linux 桌面兼容性测试与实测记录](docs/compatibility.md) · [导出本地诊断报告](docs/linux-input.md#输入日志与诊断报告) · `nextalk doctor --self-test --json`

### System Tray

The app supports system tray (on supported desktop environments), right-click menu provides:

- **Models** — select a ready engine or configure/download it using its row button
- **Settings** — UI language, audio input, shortcuts, polish and translation, Zipformer options, updates, and a link to the configuration folder
- **Copy last original** — copy the original (unpolished) text last committed or kept in an error card to the clipboard
- **Reconnect Fcitx5** — reconnect the input-method channel
- **About** — version and project URL
- **Exit**

Click the tray icon to open its menu, then choose Settings. Launching Nextalk again also opens Settings, which helps when there is no tray icon. Model loading shows the target engine and status; downloads show progress, processing stages and cancellation state.

While Settings is open, the recording hotkey shows a notice. Close Settings, click the destination input field, then press the hotkey to record. Closing Settings does not start recording or guarantee restoration of the earlier input focus.

> **Note**: On GNOME the tray icon only shows after installing and enabling the `gnome-shell-extension-appindicator` extension (KDE supports it natively) — see the [FAQ](#system-tray-icon-not-showing-gnomefedora). Without a tray the app still works via the `nextalk --toggle` command.

## System Requirements

| Component | Requirement |
|-----------|-------------|
| **OS** | Linux (Ubuntu 22.04+ recommended) |
| **Display Server** | X11 or Wayland |
| **Audio System** | PulseAudio or PipeWire (`pipewire-pulse`) |
| **Input Method** | Fcitx5 (optional) |
| **Disk Space** | Default Zipformer model: ~490MB download, 1.1GB+ free space during installation, ~610MB afterwards including the punctuation model; Qwen3-ASR is a ~840MB download and SenseVoice ~163MB, needing 1.8GB+ and 410MB+ during installation. The download does not start if there is not enough space |
| **CPU** | x86_64; Qwen3-ASR is a 0.6B-parameter model, a faster CPU means faster output |

## Configuration

### Engine & Model Settings

Open Models from the tray. Only ready engines can be selected; use the button beside each row to download or configure it. Saving configuration does not switch engines.

| Engine | Description |
|--------|-------------|
| `zipformer` (default, recommended) | Streaming engine: recognize-while-listening, text appears character by character, punctuation added automatically, Chinese and English |
| `qwen3_asr` | Qwen3-ASR 0.6B offline engine: recognizes per VAD segment, best accuracy, multilingual plus Chinese dialects, hotwords; text appears ~1–2s after each utterance. Choose it if accuracy matters more to you than speed |
| `sensevoice` | Offline engine: recognizes per VAD segment, fast, auto punctuation, multilingual (zh/en/ja/ko/yue) |
| `deepseek` | Cloud engine: requires an API key and network; uploads after recording stops, with no local model download |

Zipformer variants: `standard` (default, higher accuracy) / `int8` (faster, smaller memory). Choose one in Settings and restart the app.

### DeepSeek Cloud Recognition

Select Configure beside DeepSeek, enter your API key, optionally test the connection, and save. Return to Models to select DeepSeek. The connection test uploads one second of generated silence and incurs a small amount of API usage. Cancelling during recording prevents upload; cancellation after sending is best effort. Errors do not trigger automatic retries or a switch to a local engine. A non-empty key in the config file takes precedence over `DEEPSEEK_API_KEY`. See the [usage guide (Chinese)](docs/deepseek-asr.md).

### Config File

Advanced configuration: `~/.config/nextalk/settings.yaml`

```yaml
model:
  # ASR engine: zipformer | sensevoice | qwen3_asr | deepseek
  engine: zipformer

  deepseek:
    api_key: ""         # Optional; empty uses DEEPSEEK_API_KEY

  qwen3_asr:
    num_threads: 2       # Inference threads
    max_new_tokens: 128  # Max tokens generated per segment (1-512)
    hotwords: ""         # Comma-separated hotwords, e.g. "Nextalk,voice input"
    custom_url: ""

  zipformer:
    custom_url: ""    # Custom model download URL (empty = default)

  sensevoice:
    use_itn: true     # Inverse text normalization
    language: auto    # auto | zh | en | ja | ko | yue
    custom_url: ""

audio:
  input_device: "default"  # Audio input device: "default" or device name
```

**Audio Device Selection:**
- Use `"default"` to use system default audio device
- Specify device name (e.g. `"Built-in Audio Analog Stereo"`) to use a specific device
- Use `nextalk audio` command or Settings to select devices interactively

**Hotkey Configuration:**
On supported environments the hotkey is auto-registered via XDG Desktop Portal (no config needed); otherwise it is configured through your desktop environment's native settings, not through this config file. See [Configure Hotkey](#configure-hotkey) section for details.

## Build from Source

### Prerequisites

```bash
# Ubuntu/Debian
sudo apt install libxtst-dev libatspi2.0-dev libwayland-dev libxkbcommon-dev libgtk-3-dev libayatana-appindicator3-dev libfcitx5core-dev libfcitx5utils-dev libportaudio2 portaudio19-dev cmake build-essential

# Install Flutter: https://flutter.dev/docs/get-started/install/linux
```

### Local Build

```bash
# Using Makefile (recommended)
make build

# Or build separately
make build-flutter    # Flutter client
make build-addon      # Fcitx5 plugin
```

### Docker Build (Cross-distro Compatible)

Recommended to use Docker build for cross-distribution compatibility:

```bash
# Incremental build (recommended)
make docker-build

# Full rebuild
make docker-rebuild

# Flutter only
make docker-build-flutter

# Plugin only
make docker-build-addon
```

### Install Plugin

```bash
make install-addon          # User-level installation
make install-addon-system   # System-level installation (requires sudo)
```

### Run

```bash
make run          # Development mode
make run-release  # Release version
```

### Build Packages

```bash
./scripts/build-pkg.sh --deb   # DEB package
./scripts/build-pkg.sh --rpm   # RPM package
./scripts/build-pkg.sh --arch  # Arch package (needs docker or an Arch host)
./scripts/build-pkg.sh --all   # All formats
```

Output in `dist/` directory.

> Packages bundle `llama-server` (llama.cpp). Run `scripts/fetch-llama.sh` first to download it into `libs/llama/`; `build-pkg.sh` stops with an error if it is missing, and `docker-build.sh` runs it on the host automatically. Without a bundled `llama-server`, polish and translate are unavailable and the original text is committed.

> 📦 For the full maintainer release flow, CI/CD automation, and version management, see the [Build and Release Guide](docs/build-and-release.md).

## Uninstall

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

User data (including downloaded models, ~530MB for Zipformer, ~940MB for Qwen3-ASR) is preserved at `~/.local/share/nextalk/`, delete manually for complete cleanup.

## Project Structure

```
nextalk/
├── voice_capsule/        # Flutter client
│   └── lib/
│       ├── main.dart     # Entry point
│       ├── ffi/          # FFI bindings (sherpa, portaudio)
│       ├── services/     # Business logic
│       │   ├── asr/      # ASR engine abstraction
│       │   └── ...       # Other services
│       ├── ui/           # Widget components
│       └── l10n/         # Internationalization
├── addons/fcitx5/        # Fcitx5 C++ plugin
├── docs/                 # Design documents
├── scripts/              # Build scripts
├── libs/                 # Precompiled dynamic libraries
├── packaging/            # DEB/RPM templates
└── Makefile              # Build entry
```

Detailed architecture: [docs/architecture.md](docs/architecture.md)

## Development

```bash
make test       # Run tests (tests that use the real microphone are skipped unless NEXTALK_TEST_MICROPHONE=1)
make analyze    # Code analysis
make clean      # Clean build
make help       # Show all commands
```

## FAQ

### System Tray Icon Not Showing (GNOME/Fedora)

GNOME desktop doesn't show AppIndicator tray icons by default; install and enable the `gnome-shell-extension-appindicator` extension:

```bash
# Debian/Ubuntu
sudo apt install gnome-shell-extension-appindicator

# Fedora
sudo dnf install gnome-shell-extension-appindicator
```

**Log out and back in** after installing (a Wayland session must be re-logged to load the extension), then make sure it is enabled:

```bash
gnome-extensions enable appindicatorsupport@rgcjonas.gmail.com
```

Restart Nextalk and the tray icon appears. KDE Plasma supports the tray natively with no configuration.

Without the extension the tray is invisible, but the app still works fully via the command line:

```bash
nextalk --toggle  # Toggle recording state
```

### App Crashes on Startup (Segfault)

0.2.13 fixes the startup segfault on Fedora caused by the legacy `libappindicator` library (the tray plugin now prefers the ayatana implementation). If you still hit a tray-related crash, temporarily disable the tray to isolate it:

```bash
NEXTALK_NO_TRAY=1 nextalk
```

When configuring system shortcut (fallback mode):

```bash
nextalk-toggle
```

### Hotkey Not Responding

1. Confirm hotkey is configured in system settings (command: `nextalk-toggle`)
2. Confirm Nextalk app is running (check system tray)
3. Test command line: `nextalk-toggle`

### Text Not Inputting to App

Run the self-check first. It covers the Fcitx5 plugin, the GNOME extension and auto-paste:

```bash
nextalk doctor
```

If you use Fcitx5 and the plugin is reported as unavailable, restart Fcitx5:

```bash
fcitx5 -rd
```

Without Fcitx5, Nextalk tries the GNOME extension (IBus Panel, then inputMethod); clipboard mode is the final fallback when direct commit is unavailable.

### Model Download Failed

Configure custom download URL or use proxy:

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

The proxy is read from `https_proxy`, `http_proxy` and `all_proxy`, may include a user name and password, and addresses in `no_proxy` are connected directly. Only HTTP proxies work; SOCKS is not supported. HTTPS certificates are also verified when downloading through a proxy. If your proxy replaces certificates, make the system trust its root certificate first. If the app says that `tar` or `bzip2` was not found, install it and retry; nothing is downloaded again.

### Audio Device Issues

If you encounter "Audio device busy" error (e.g., when using EasyEffects), you can select a different audio input device:

**Method 1: CLI Interactive Mode**
```bash
nextalk audio       # Enter interactive mode to select device
```

**Method 2: CLI Direct Selection**
```bash
nextalk audio --list  # List available devices
nextalk audio 2       # Select device by index
nextalk audio default # Reset to system default
```

**Method 3: Settings Window**
Tray icon → Settings → choose a microphone

**Debug Commands:**
```bash
nextalk audio --list  # List devices detected by the app
pactl list sources    # System-level debug command
```

### Config Changes Have No Effect

If `~/.config/nextalk/settings.yaml` has a format error, none of its settings take effect and defaults are used. Nextalk shows a desktop notification at startup, and the settings window shows the line with the error at the top. A common cause is an unpaired quote, or a Chinese quote mark `“”` in place of `"`:

```yaml
text:
  replacements:
    "get hub": "GitHub“   # wrong: ends with a Chinese quote mark
    "get hub": "GitHub"   # right
```

Restart Nextalk after fixing it.

## Contributing

Contributions, bug reports, and suggestions are welcome!

1. Fork this repository
2. Create feature branch (`git checkout -b feature/amazing-feature`)
3. Commit changes (`git commit -m 'Add amazing feature'`)
4. Push branch (`git push origin feature/amazing-feature`)
5. Create Pull Request

## Acknowledgments

- [Sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) - High-performance offline speech recognition engine
- [Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR) - High-accuracy offline speech recognition model
- [SenseVoice](https://github.com/FunAudioLLM/SenseVoice) - Multilingual offline speech recognition model
- [Fcitx5](https://github.com/fcitx/fcitx5) - Modern input method framework
- [Flutter](https://flutter.dev) - Cross-platform UI framework

## License

[MIT License](LICENSE). Third-party components are listed in [packaging/licenses](packaging/licenses/README.md), installed to `/opt/nextalk/licenses/`.

---

**Issue Feedback**: [GitHub Issues](../../issues)
