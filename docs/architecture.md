# Architecture Document: Nextalk

[简体中文](architecture_zh.md) | English

| Date | Version | Description | Author |
| :--- | :--- | :--- | :--- |
| 2025-12-21 | 1.1 | Complete architecture design (Flutter/C++ hybrid, dynamic model download) | Architect (Winston) |
| 2025-12-28 | 2.0 | Minimal architecture refactor (SCP-002: Remove hotkey listener, use system native shortcuts) | Architect (Winston) |
| 2026-07-09 | 2.1 | Brownfield calibration to v0.2.8: documented dual-engine ASR architecture (SenseVoice default), silero VAD, layered audio capture (libpulse-simple primary / PortAudio fallback), concurrency model conclusion, actual IPC constraints, model verification status, build/versioning conventions | Architect (Winston) |
| 2026-07-09 | 2.2 | Added 4th-generation hotkey scheme (Story 3-10): XDG Desktop Portal `GlobalShortcuts` in-app auto-registration + silent fallback to system shortcuts (progressive enhancement, additive not replacing) | Architect (Winston) |
| 2026-07-10 | 2.3 | Portal scheme calibrated against Debian 13/GNOME 48 field testing: default trigger changed to `LOGO+z` (Super+Z), workaround for xdg-desktop-portal-gnome 48.0 false-failure bug, authorization dialog wait relaxed to 10 minutes, session token character constraint, app_id compliance requirement (reverse-DNS desktop file naming) | Architect (Winston) |
| 2026-11-01 | 2.4 | Backfill the previously undocumented v0.2.14 GNOME extension backend; document the IBus main Panel path released in v0.3.3 and the Fcitx5 → GNOME extension → clipboard injection chain | Codex |
| 2026-11-14 | 2.5 | Sync v0.4.0: four engines, DeepSeek sessions, unified Settings and version | Codex |
| 2026-12-07 | 2.6 | Voice window is now a dot plus a card; document microphone timeouts and interruptions, failed commits, consecutive key presses, the startup log and window positions | Claude |
| 2026-12-07 | 2.7 | Streaming Zipformer is the default engine; updated the model checksum table and documented when the punctuation model is downloaded | Claude |
| 2026-12-21 | 2.8 | v0.9.0: extended Fcitx5 frames, no submission when the input position changes while recording; the GNOME extension checks the window itself; no fixed wait before submission with the X11 voice window | Claude |

## 1. Introduction

**Nextalk** is a high-performance voice input application designed specifically for Linux, using a Hybrid Architecture. It combines a modern **Flutter** frontend (responsible for UI, orchestration, and AI inference) with a native **C++** engine (Fcitx5 plugin) to provide system-level input capabilities.

The system is designed as a **Monorepo**, containing two independent processes communicating via IPC:
1. **Voice Capsule (Client)**: A standalone Flutter desktop application responsible for UI display, audio capture, model management, and speech recognition (Zipformer default / Qwen3-ASR / SenseVoice / DeepSeek cloud).
2. **Nextalk Addon (Server)**: A lightweight Fcitx5 plugin responsible for receiving text and injecting it into target applications.

## 2. High Level Architecture

### 2.1 System Context Diagram

```mermaid
graph TD
    User[User Voice] --> Mic[Microphone]
    Mic --> Capture[AudioCapture Facade]

    subgraph "Process A: Voice Capsule (Flutter)"
        Capture -- "Primary" --> Pulse[libpulse-simple]
        Capture -- "Fallback" --> PA[PortAudio]
        Capture -- "FFI (Zero-copy)" --> Pipeline[AudioInferencePipeline]
        Pipeline -- "ASREngine interface" --> Engine{ASR Engine}
        Engine -- "Default" --> ZF[Zipformer Streaming Engine]
        Engine -- "Optional" --> QW[Qwen3-ASR Offline Engine]
        Engine -- "Optional" --> DS[DeepSeek Cloud: upload on stop]
        Engine -- "Optional" --> SV[SenseVoice Offline Engine]
        QW -- "Segmentation" --> VAD
        SV -- "Segmentation" --> VAD[silero VAD]
        ZF -- "Endpointing" --> EP[Built-in endpoint rules 1/2/3]
        Engine -- "Text Stream" --> Logic[HotkeyController / Business Logic]
        Logic -- "State Update" --> UI[Transparent Voice Window: Dot / Card]
        Logic -- "Text Socket" --> IPC_Text[FcitxClient]
        SingleInstance[Single Instance Manager] -- "--toggle/--show/--hide" --> Logic
        ModelMgr[ModelManager] -- "Download/Verify" --> Storage[Local Storage ~/.local/share/nextalk/models]
    end

    subgraph "Process B: Fcitx5 Daemon"
        IPC_Text -- "nextalk-fcitx5.sock" --> IPC_Server[Nextalk Plugin]
        IPC_Server -- "commitString" --> TargetApp[Most Recent Input Context]
    end

    subgraph "Global Shortcuts"
        Portal[XDG Portal GlobalShortcuts] -- "Activated signal" --> Logic
        SystemShortcut[GNOME/KDE Shortcut Settings] -- "nextalk-toggle" --> SingleInstance
    end

    subgraph "Fallback Path"
        Logic -- "Fcitx5 unavailable / connection failure" --> GNOME[GnomeInjectClient]
        GNOME -- "D-Bus CommitText" --> Panel[GNOME Shell: IBus main Panel]
        Panel -- "Real focused IBus context: Wayland or XWayland" --> TargetApp
        Panel -- "Failure" --> IM[Main.inputMethod.commit]
        IM -- "Wayland native with text-input focus" --> TargetApp
        GNOME -- "Extension unavailable" --> Clipboard[System Clipboard]
        IM -- "Failure / unreachable target" --> Clipboard
        Clipboard -- "User Manual Paste" --> TargetApp
    end
```

> **SCP-002 Change Note**: Hotkey listening has been removed from the Fcitx5 plugin. The app performs no client-side global key grabbing (forbidden by Wayland architecture); triggering now goes through two coexisting paths:
> 1. **4th generation (Story 3-10, progressive enhancement)**: `PortalHotkeyService` auto-registers a global shortcut in-app (default Super+Z) via XDG Desktop Portal `org.freedesktop.portal.GlobalShortcuts`; the desktop environment shows a system authorization dialog to complete binding, and the Activated signal converges to `HotkeyController.instance.toggle()`.
> 2. **3rd generation (fallback, hard requirement)**: system native shortcut settings bound to the `nextalk-toggle` trigger command. When the Portal backend is unsupported (GNOME <48, wlroots, Ubuntu LTS default sessions), it silently degrades to this path.
>
> The two are **additive, not mutually exclusive**: Portal is progressive enhancement, the system-shortcut fallback is always retained (the NFR3 baseline Ubuntu 22.04+ does not support Portal GlobalShortcuts).

### 2.2 Directory Structure (Monorepo)

The project uses a strict Monorepo structure, separating frontend/backend code and external dependencies.

```text
nextalk/
├── docs/                     # Design documents (PRD, Architecture, UX spec, pitfalls)
├── scripts/                  # DevOps scripts (build-pkg.sh, docker-build.sh, install_addon.sh, release.sh)
│   └── poc/                  # IBus Panel injection probes
├── version.yaml              # Version source of truth (app_version / addon_version)
├── libs/                     # External precompiled dynamic libraries (.so)
│   ├── libsherpa-onnx-c-api.so
│   └── libonnxruntime.so
├── addons/                   # [Backend] Fcitx5 C++ plugin and GNOME extension
│   ├── gnome/
│   │   └── nextalk@gonewx.com/ # Shell extension (D-Bus injection and Esc cancellation)
│   └── fcitx5/
│       ├── CMakeLists.txt
│       └── src/              # nextalk.cpp / nextalk.h / nextalk.conf.in
└── voice_capsule/            # [Frontend] Flutter client
    ├── pubspec.yaml
    ├── linux/                # Linux build config (CMakeLists.txt, C++ Runner modification)
    ├── assets/               # Only icons, fonts and lightweight resources (no models)
    └── lib/
        ├── main.dart         # Entry: CLI arg handling + single instance + service assembly
        ├── app/              # App shell
        ├── cli/              # CLI subcommands (audio device management)
        ├── constants/        # Constants (settings/tray/hotkey/window/animation/capsule_colors)
        ├── ffi/              # Native binding layer
        │   ├── sherpa_onnx_bindings.dart    # Streaming recognition C-API
        │   ├── sherpa_offline_bindings.dart # Offline recognition C-API (SenseVoice)
        │   ├── sherpa_vad_bindings.dart     # VAD C-API (silero)
        │   ├── sherpa_ffi.dart
        │   ├── libpulse_ffi.dart            # Device enumeration
        │   ├── libpulse_simple_ffi.dart     # Primary audio capture path
        │   └── portaudio_ffi.dart           # Fallback audio capture path
        ├── l10n/             # Internationalization (zh/en ARB)
        ├── services/         # Business logic
        │   ├── asr/          # ASR engine abstraction layer
        │   │   ├── asr_engine.dart          # ASREngine interface
        │   │   ├── asr_engine_factory.dart  # Engine construction by config
        │   │   ├── engine_initializer.dart  # Initialization / model checks
        │   │   ├── qwen3_asr_engine.dart   # Offline engine (optional, best accuracy)
        │   │   ├── deepseek_asr_engine.dart # Cloud recording session
        │   │   ├── deepseek_asr_client.dart # HTTPS upload and errors
        │   │   ├── sensevoice_engine.dart   # Offline engine (optional)
        │   │   └── zipformer_engine.dart    # Streaming engine (default)
        │   ├── audio_capture.dart           # Capture facade (Pulse primary / PortAudio fallback)
        │   ├── pulse_audio_capture.dart     # libpulse-simple capture implementation
        │   ├── audio_device_service.dart    # Device enumeration & selection (Story 3-9)
        │   ├── audio_inference_pipeline.dart# Capture→VAD→inference pipeline
        │   ├── sherpa_service.dart
        │   ├── model_manager.dart           # Download & management of three model classes
        │   ├── settings_service.dart        # Config management (SharedPreferences + YAML)
        │   ├── hotkey_controller.dart       # Business state machine (idle/recording/submitting)
        │   ├── hotkey_service.dart          # Hotkey config loading + hotkeyMode state (portal/system)
        │   ├── portal_hotkey_service.dart   # 4th-gen Portal GlobalShortcuts auto-registration (Story 3-10)
        │   ├── single_instance.dart         # Single instance + command forwarding socket
        │   ├── fcitx_client.dart            # Text submission client + clipboard fallback
        │   ├── gnome_inject_client.dart     # GNOME extension D-Bus client
        │   ├── tray_service.dart            # System tray
        │   ├── language_service.dart        # UI language switching (Story 3-8)
        │   ├── window_service.dart          # Window show/hide/positioning
        │   ├── flutter_window_backend.dart
        │   └── animation_ticker_service.dart
        ├── state/            # Voice window state model
        ├── ui/               # Widget components (incl. init_wizard/)
        └── utils/            # Utilities (clipboard_helper, etc.)
```

## 3. Technology Stack

| Component | Technology | Version | Selection Rationale |
| :--- | :--- | :--- | :--- |
| **Frontend UI** | Flutter (Dart) | 3.x+ | Best true-transparent, borderless rendering on Linux. |
| **ASR Engine (default)** | Sherpa-onnx Zipformer (streaming) | Latest | Recognize-while-listening, low latency; int8/standard variants; punctuation is added by a CT-Transformer model. |
| **ASR Engine (optional)** | Qwen3-ASR 0.6B | — | Local segment recognition, best accuracy, hotwords. |
| **ASR Engine (cloud)** | DeepSeek | HTTPS | Uploads the recording on stop; requires an API key. |
| **ASR Engine (optional)** | Sherpa-onnx SenseVoice (offline) | Latest | Whole-segment recognition after VAD segmentation; high accuracy, multilingual, ITN support. |
| **Endpoint Detection (SenseVoice)** | silero VAD (via sherpa-onnx VAD API) | Latest | Standalone VAD model, segments the offline path. |
| **Endpoint Detection (Zipformer)** | sherpa-onnx built-in endpoint rules (rule1/2/3) | Latest | The streaming path does not load silero VAD. |
| **Audio Capture (primary)** | libpulse-simple | Latest | Device names match system settings, auto resampling, PipeWire/PulseAudio integration. |
| **Audio Capture (fallback)** | PortAudio | v19 | Compatibility for non-PulseAudio systems. |
| **Device Enumeration** | libpulse | Latest | Device listing consistent with system settings (PipeWire/PulseAudio). |
| **Language Binding** | `dart:ffi` | Native | Zero-overhead interop with C libraries. |
| **IPC** | Unix Domain Socket | Standard | Simple, secure, low-latency local communication. |
| **Backend Plugin** | C++ | C++17 | Hard requirement for Fcitx5 native plugins. |

## 4. Core Component Design

### 4.1 Fcitx5 Plugin and Protocol

**Role**: Text injection service. Receives text from the Flutter client and injects it into the target application via Fcitx5's `commitString` interface.

> **SCP-002 Simplification**: Plugin responsibilities reduced to text submission only; hotkey listening and config sync removed.

#### 4.1.1 Socket Architecture

The plugin uses a single Unix Domain Socket for communication:

| Socket Path | Direction | Purpose | Protocol |
| :--- | :--- | :--- | :--- |
| `$XDG_RUNTIME_DIR/nextalk-fcitx5.sock` | Flutter ↔ Plugin | Remember the input position, submit text | Length-prefix + UTF-8, or extended frame; one reply byte per request |

* **Transport Layer**: Unix Domain Socket (Stream mode).
* **Security**: The plugin enforces `chmod 0600` on the socket file after bind (owner read/write only).
* **Protocol Definition**:

| Offset | Type | Size | Description |
| :--- | :--- | :--- | :--- |
| 0 | `uint32` | 4 | **Length** (Little Endian). Byte length of following string. |
| 4 | `bytes` | N | **Payload**. UTF-8 encoded text. |

The table above is the plain frame: the text is committed if an input has focus. Replies are `3` for committed and `2` for no focus, not committed. Old plugins may also reply `1`, which only means queued.

**Extended frame** (plugin 0.4.0, since v0.9.0): the highest bit of the length field is set and the low 31 bits hold the payload length. The first payload byte is the opcode, followed by its content.

| Opcode | Content | Action | Reply |
| :--- | :--- | :--- | :--- |
| `0x01` | none | Remember the focused input context, replacing the previous record | `0x10` remembered, `0x11` nothing has focus |
| `0x02` | UTF-8 text | Commit only if the input position has not changed | `3` committed, `2` no focus, `4` position changed, not committed |

* The app sends `0x01` when recording starts, without waiting for the reply, and `0x02` when it submits. All decisions run on the Fcitx5 main thread. The rules are in [section 3 of the design (Chinese)](superpowers/specs/2026-12-21-v0.9-input-target-design.md).
* The record is valid only within the current connection and is cleared on disconnect. Without a record the text is committed unchecked.
* Old plugins treat an extended frame as an oversized message and disconnect without committing anything. The app then reconnects and uses plain frames for that connection. Old apps work with the new plugin as before.

* **Actual Constraints**:
    * Per-text limit `MAX_MESSAGE_SIZE = 1MB` (the opcode is not counted); an oversized message, invalid opcode or mismatched content disconnects the client.
    * `recv` timeout of 30 seconds, with a zero-byte liveness probe on timeout.
    * The listener loop handles clients sequentially (single-client model); no concurrent connections.
* **Known Limitations (design debt)**:
    * No protocol version/magic number; the disconnect described above is the only way to recognize an old plugin without extended frames. A "committed" reply only means the plugin called `commitString()`, not that the target app inserted the text.
    * Falls back to `/tmp/nextalk-fcitx5.sock` when `XDG_RUNTIME_DIR` is unset (see §6 Security).

#### 4.1.2 Hotkey Scheme

**Evolution**: Hotkey listening was removed from the Fcitx5 plugin (SCP-002). Wayland architecture forbids client-side global key grabbing, so the app performs no key listening itself; triggering goes through two coexisting paths that both converge on `HotkeyController.instance.toggle()`:

**4th generation — Portal auto-registration (Story 3-10, progressive enhancement)**:

* **Service**: `PortalHotkeyService` (`lib/services/portal_hotkey_service.dart`), calling `org.freedesktop.portal.GlobalShortcuts` directly via `package:dbus` (`xdg_desktop_portal` 0.1.14 does not implement this portal).
* **Flow**: probe the `version` property → `CreateSession` (the real session_handle is extracted from the `Request::Response` signal, not the method return; the session token only allows `[A-Za-z0-9_]` — other characters must be replaced or `xdp_is_valid_token` rejects the call with InvalidArgument) → `BindShortcuts` registering `toggle-voice-input` (default `LOGO+z`, i.e. Super+Z — `ALT+SPACE` must not be used: it is GNOME's default `activate-window-menu` key and mutter refuses to grab combinations already taken by the WM) → listen for the `Activated` signal.
* **Wiring**: `main.dart` launches it as a **non-blocking background Future** (`unawaited(_setupPortalHotkey())`); a hung portal backend never slows the startup main path.
* **app_id compliance (GNOME hard constraint)**: gnome-control-center's GlobalShortcutsProvider discards bind requests whose app_id is invalid (not reverse-DNS, i.e. contains no `.`) or empty (journal: "Discarded shortcut bind request from application with an invalid app_id"). The desktop file must therefore be named `com.gonewx.nextalk.desktop`, and the process must run inside a compliant systemd unit (e.g. `app[-<launcher>]-com.gonewx.nextalk[-<rand>].scope/.service` as created by gnome-shell/gio). Launched bare from a terminal, the app_id is empty and Portal registration necessarily fails (falls back to system shortcuts).
* **Timeout layering**: probing uses a short timeout (2s, to quickly detect a missing interface); `CreateSession`/`BindShortcuts` use a long timeout (10 minutes). The authorization dialog stays up waiting for the user and the `Response` is always emitted when a button is clicked, so the long timeout only guards against a backend that neither shows a dialog nor replies; field testing showed 60s expires and locks out first-run users who don't handle the dialog promptly — approving afterwards then has no effect for the current session.
* **GNOME 48.0 false-failure workaround**: xdg-desktop-portal-gnome 48.0 (the version shipped by Debian 13) fails to assign `response` on the success path of `shell_grab_accelerators_done()` (uninitialized stack value; fixed upstream in commit `27511907`, not backported to Debian 13), so a silently-authorized bind that actually succeeded still returns `Response` code=2. `bindShortcuts` catches `PortalRequestFailedException` and decides via `shortcutsActuallyBound()`: results carrying a non-empty shortcuts array covering every requested id = the bind actually succeeded, treat as success (real failure paths return an empty vardict, so no misclassification).
* **Lifecycle**: no restore token (not provided by the spec); each launch re-registers with a stable shortcut id + app_id and the backend remembers the user's binding (GNOME stores it in dconf under `/org/gnome/settings-daemon/global-shortcuts/`: the `applications` key is an index, per-app subpaths hold the shortcuts themselves; when a request matches what is stored, it is silently approved with no dialog); the D-Bus connection must stay alive throughout (connection drop = session destroyed = shortcut lost); a single run never re-binds repeatedly (avoids GNOME dialog spam), but a user-initiated cancel in the authorization dialog (`Response` code=1) does not lock and allows a later retry. `dispose` is wired into `TrayService.onBeforeExit` to close the session and connection.
* **Recovery**: if the portal restarts or the session is closed, it registers again after 1, 5 and 30 seconds. Once the retries run out or the user cancels, it degrades to the system shortcut.

**3rd generation — system shortcut (fallback, hard requirement)**:

* **Configuration**: GNOME Settings → Keyboard → Custom Shortcuts (or equivalent in KDE/other DEs)
* **Command**: `nextalk-toggle` (lightweight trigger, installed as `/usr/bin/nextalk-toggle` by deb/rpm; equivalent to `nextalk --toggle` underneath, with `--show`/`--hide` also available)
* **Trigger condition**: when the Portal backend is unsupported (interface missing, version too low, CreateSession/BindShortcuts failure or timeout), `PortalHotkeyService` silently degrades to this path, writes the reason to `DiagnosticLogger`, and Settings shows the current hotkey mode (Portal / system) as a read-only item.

**Support matrix**: KDE Plasma 5.27+ and GNOME 48+ support Portal auto-registration. Hyprland has the interface but ignores the suggested key, so it needs manual binding. wlroots/Sway and the default sessions of Ubuntu 22.04 (GNOME 42)/24.04 (GNOME 46) do not, and fall back to the system shortcut.

**Single Instance Management**:
* App checks for an existing instance on startup
* If running, forwards the command via Unix Socket (`$XDG_RUNTIME_DIR/nextalk.sock`)
* `nextalk.sock.lock` is held while checking for and creating the socket, so only one of several simultaneous launches becomes the main instance
* Launching again without arguments makes the running instance open Settings
* The single-instance socket is for internal app communication, independent from the Fcitx5 plugin socket

#### 4.1.3 Three-Tier Text Injection and Clipboard Fallback

The GNOME extension backend introduced in v0.2.14 was not previously recorded here. Since v0.3.3 (2026-11-01), the chain is **Fcitx5 plugin socket → GNOME Shell extension (IBus main Panel → Main.inputMethod) → clipboard**. `HotkeyController` selects the backend through `decideInjectBackend`; Fcitx5 connection failures also try GNOME before clipboard. Other Fcitx5 errors retain the existing error UI and preserved text.

`GnomeInjectClient` calls extension `nextalk@gonewx.com` over the session bus: destination `org.gnome.Shell`, object `/com/gonewx/nextalk/Inject`, interface `com.gonewx.nextalk.Inject`, method `CommitText(s) → (s)` (`OK` / `ERR: ...`). It probes with a 500ms timeout, caches availability (negative results for 3 seconds), and invalidates the cache after a failed commit. The voice window hides before submission; failure restores it for clipboard feedback.

The v0.9.0 extension adds two methods. `GetFocusToken() → (s)` returns an internal number for the current window, without its title or app name; it is empty when there is no window or the current window is Nextalk itself. `CommitTextIfFocused(ss) → (s)` commits only if the window still has that number, and returns `ERR: focus changed` for another window or `ERR: no focus` when no window is usable; an empty number skips the check. The app fetches the number when recording starts and lets the extension check it on submission, instead of using AT-SPI. Older extensions lack these methods, so `CommitText` is used and the window is not checked. In a Wayland session an updated extension is loaded only after logging in again.

**Wait before submission**: when the voice window uses the X11 backend (default), the text goes to Fcitx5 or the new extension right after hiding, and is retried every 20ms for at most 100ms only on an explicit "no focus" reply. The Wayland backend of the voice window, older extensions and the paste channels still wait a fixed 100ms, because a Wayland voice window takes the focus.

| Condition / priority | Action |
| :--- | :--- |
| 1. Fcitx5 plugin socket available | Submit through `FcitxClient`; do not probe GNOME |
| 2a. GNOME extension available and real IBus context focused | `getIBusManager()._panelService.commit_text()` reaches Wayland-native and X11/XWayland IBus clients |
| 2b. Panel unavailable or returns ERR | Try `Main.inputMethod.commit()`; reject X11/XWayland or missing window focus, and reject null `currentFocus` (fall back to `_currentFocus` if the getter is undefined) |
| 3. Extension unavailable, D-Bus failure/timeout, or both internal paths fail | Copy to clipboard; extension returns ERR when both paths fail |

The Panel path tracks `focus-in` / `focus-out`, ignores the fake `InputContext_1`, and returns ERR if focus is unknown or no real context is focused. The inputMethod safety net only reaches Wayland-native text-input clients. If both focus properties are undefined, current code still attempts `im.commit()`; this is not a delivery guarantee. `CommitTextViaPanel` remains a Panel-only diagnostic method. `GrabCancelKey` / `CancelRequested` capture Esc to cancel input from the key press that starts recording until the commit begins. If the app exits unexpectedly, the extension releases Esc as soon as it leaves the bus. This works without waiting for the window to appear or focusing the voice window.

Clipboard behavior remains:

1. Check Fcitx5 socket availability, then try the GNOME backend when needed.
2. If neither backend can commit, copy recognized text to the system clipboard.
3. UI shows prompt: "Copied to clipboard, please paste".
4. Auto-hide window after 2 seconds; the user pastes manually.

**Failed commits and cancellation**:

* If Fcitx5 accepts the connection but sending fails, the plugin may already have the text, so the app neither switches backends nor resends automatically: the text stays in the error card for the user to copy, retry or discard. A failed clipboard write is handled the same way. For the card's behavior see [UI spec 7.2 and 7.3](front-end-spec.md#72-error-action-buttons).
* Connecting to Fcitx5 can take more than ten seconds (up to 5 seconds per attempt, 3 attempts). Quitting the app while it is connecting loses the text.
* When a commit begins, Esc has already been returned to the user's app, whether the commit comes from the toggle key, push-to-talk or "Retry Submit": pressing Esc then does not affect Nextalk and the text is still committed. To discard the text, run `nextalk-toggle cancel` or `nextalk --cancel`; this works until the text is written to Fcitx5 or handed to the GNOME extension or the clipboard; if the GNOME extension then fails to commit it, the command also works until the app falls back to the clipboard.
* Text that went through polishing or translation is not discarded by the cancel command either: during polishing it drops the polishing and commits the original text; after polishing has finished, the result is still committed. If the commit failed and the user chose "Retry Submit", the cancel command can discard it as usual.
* If `show` (push-to-talk) arrives while the previous text is still being committed, recording starts after that finishes, and Esc is captured again during the wait. Releasing the key drops only this recording; pressing Esc or running the cancel command drops it and also discards the previous text if it has not been written yet, unless that text was polished or translated. If the previous commit fails, the error is shown first and recording does not start. The toggle key has no effect at this point. From the start of polishing until the commit ends, `show` is not queued and does not start a recording; for key presses while polishing see §4.6.

**Known gaps and maintenance risks**: pure XIM apps remain unverified (GNOME launches `ibus-daemon` without `--xim` in the tested VM); Qt-X11 and Electron are unverified. Non-GNOME desktops using IBus remain clipboard-only without Fcitx5. `_panelService` is a private gnome-shell field that may change on upgrades, so the inputMethod path remains a safety net. SCP-002 rejected registering a **Panel Extension** in the emoji-reserved slot, not committing through the existing **main Panel**. See the [research and VM regression record](research/ibus-support-2026.md#81-poc-实测结果2026-11-01).

#### 4.1.4 Text Submission Flow (IME Cycle Simulation)

To ensure terminals and similar apps correctly handle input, `commitText` simulates a complete IME cycle:

1. **Set Preedit**: Tell the app "currently inputting"
2. **Commit Text**: Call `commitString()`
3. **Clear Preedit**: Complete the input cycle

Text is committed to the input context that has focus at submission time. If several display servers have one, the Wayland group is preferred, otherwise the most recently focused one is used. The plugin remembered the input position when recording started (see §4.1.1); if it has definitely changed, nothing is committed and the app copies the text and says so. Text is never sent back to a window that has lost focus.

### 4.2 Audio and AI Pipeline

#### 4.2.1 Layered Audio Capture

The system uses a **layered audio capture strategy** with `AudioCapture` as the unified facade:

```
┌──────────────────────────────┐
│  AudioCapture (Facade)       │ ← unified read() interface, device-fallback tracking
└──────────────────────────────┘
     │ Primary                      │ Fallback
     ↓                              ↓
┌─────────────────────┐   ┌─────────────────────┐
│  PulseAudioCapture  │   │     PortAudio       │
│  (libpulse-simple)  │   │   (Pa_ReadStream)   │
│  pa_simple_read     │   │   direct ALSA       │
└─────────────────────┘   └─────────────────────┘
```

**Benefits of the libpulse-simple primary path**:
- Device names identical to system settings (e.g., "Built-in Audio Analog Stereo")
- Automatic sample rate conversion (hardware 44100Hz → app 16000Hz)
- Perfect integration with PipeWire/PulseAudio; handles WirePlumber node suspension gracefully

**Device Enumeration**: Uses the libpulse API (`pa_context_get_source_info_list`), with a sink pre-query to wake suspended PipeWire nodes. Device matching order: exact match → substring match → smart default fallback.

**Microphone use**: the libpulse recording stream is open only while recording. At startup it is opened once and closed as soon as it is known to work, so the desktop does not keep showing the microphone as in use.

**Returning to libpulse**: if libpulse is installed but could not connect at startup, PortAudio is used, and libpulse is tried again before each recording, for at most 0.3 seconds. On success the app switches back and closes the PortAudio stream. If a device was chosen in Settings, the app switches only once that device is in libpulse's list. Systems without `libpulse-simple` do not retry.

**Timeouts and interruptions**: native calls may never return and cannot be interrupted, so only the waiting time is limited (`MicrophoneLimits`); a late result does not affect later recordings.

* Opening the device and the first read after that wait up to 10 seconds each (Bluetooth headsets need a few seconds to switch to call mode); once there is sound, each read waits up to 2 seconds.
* If the device is disconnected, stops responding or capture fails during recording, recording stops and the recognized text stays in the error card without being committed. DeepSeek first uploads what was recorded and then shows the text.
* When recording with the toggle key, the first press after that commits this text instead of starting a new recording; push-to-talk does not do this.
* After an interrupted recording is committed, the notice "Recording was interrupted. Text may be incomplete" is shown.
* **Known limitation**: systems without `libpulse-simple` use PortAudio; if PipeWire restarts entirely during a recording, the app must be restarted before it can record again.

#### 4.2.2 Four Inference Engines (v0.4.0)

`ASREngineFactory` constructs engines through `ASREngine`; `AudioInferencePipeline` handles capture and finalization. The unified Models window switches ready engines while idle.

| Engine | Processing | Output |
| :--- | :--- | :--- |
| Zipformer (default) | Streaming model, built-in endpoint rules | During recording |
| Qwen3-ASR | Local model, VAD segmentation | Per recognized segment |
| SenseVoice | Local model, silero VAD segmentation | Per recognized segment |
| DeepSeek | Buffer in memory, HTTPS upload on stop | After the complete request |

`DeepSeekAsrEngine` requires no local model. `DeepSeekAsrClient` encodes 16 kHz mono PCM16 WAV. Recording stops and is submitted automatically at 120 seconds; there is no live transcription. Cancellation during recording prevents upload; after sending it is best effort. Errors do not automatically retry or switch to local models. Results use the existing text processing and three-stage injection chain.

`DeepSeekSettingsStore` saves the key in the XDG `settings.yaml` with owner-only permissions. A non-empty stored key takes precedence over `DEEPSEEK_API_KEY`. Connection testing uploads one second of generated silence. See the [DeepSeek guide (Chinese)](deepseek-asr.md).

#### 4.2.3 Data Flow and Concurrency Model

Capture does not copy; audio is copied once on its way to recognition:

1. **Memory Allocation**: Dart allocates an off-heap buffer (`Pointer<Float>`) using `calloc`.
2. **Capture**: The pointer is passed to `pa_simple_read` (or `Pa_ReadStream` on fallback); audio data is written directly to this memory.
3. **Inference**: Each chunk (100 ms, 6.4 KB) is copied and sent to the background recognition isolate, which passes it to Sherpa's `AcceptWaveform`. The copy is required because the next read overwrites the buffer.
4. **Result**: The background isolate sends the text back to the UI thread, which shows it on arrival without waiting for the next chunk.

**Concurrency Model**: The pipeline runs on the UI thread as an async loop. Native calls that open, read or enumerate recording devices may block for a long time and run in the background through `Isolate.run`, which receives only the buffer address. A capture object has one call at a time, and its stream and buffer are neither freed nor reused until that call returns. Since v0.9.2, `BackgroundAsrEngine` loads and runs local engines in a long-lived background isolate that handles messages in order. Each utterance is numbered. Cancelling writes the number to shared memory, so the isolate skips audio that is still queued; a segment already being decoded finishes and is dropped. Switching engines loads the new engine first and replaces the old one once idle; if loading fails, the old engine stays. The punctuation model still runs on the UI thread. The preview punctuates only the last 120 or so characters and waits 300 ms after each run.

### 4.3 FFI Interface Definition

Dart FFI bindings are split along sherpa-onnx C-API's three interface groups:

| Binding File | C-API Covered | Purpose |
| :--- | :--- | :--- |
| `sherpa_onnx_bindings.dart` | OnlineRecognizer/OnlineStream | Zipformer streaming recognition |
| `sherpa_offline_bindings.dart` | OfflineRecognizer/OfflineStream | SenseVoice offline recognition |
| `sherpa_vad_bindings.dart` | VoiceActivityDetector | silero VAD |
| `libpulse_simple_ffi.dart` | pa_simple_* | Primary audio capture |
| `libpulse_ffi.dart` | pa_context_* | Device enumeration |
| `portaudio_ffi.dart` | Pa_* | Fallback audio capture |

```dart
// Binding structure concept example
typedef AcceptWaveformC = Void Function(Pointer<Void> stream, Int32 sampleRate, Pointer<Float> buffer, Int32 n);
typedef AcceptWaveformDart = void Function(Pointer<Void> stream, int sampleRate, Pointer<Float> buffer, int n);
```

### 4.4 Model Management

To reduce installation package size, model files use a **"Download-on-Demand"** strategy.

1. **Storage Path**: Follows the XDG Base Directory specification.
   * Path: `$XDG_DATA_HOME/nextalk/models` (default `~/.local/share/nextalk/models`)
2. **Managed Models (v2.7 update)**:

| Model | Purpose | SHA256 Verification |
| :--- | :--- | :--- |
| Zipformer (int8 and standard weights in one archive) | Streaming recognition | ✅ Archive has an official checksum, verified on download |
| Qwen3-ASR 0.6B | Offline recognition | ✅ Archive verified after download |
| SenseVoice (int8) | Offline recognition | ✅ Verified after download; packages from a custom URL are not |
| silero_vad.onnx | Endpoint detection (single file, shared by Qwen3-ASR and SenseVoice) | ✅ Verified after download |
| CT-Transformer punctuation model | Adds punctuation to Zipformer text | ✅ Archive verified after download |
| Polish models (Qwen3.5 GGUF) | Polish and translate | ✅ Verified after download |

The checksums are in the code and also apply to custom download URLs, except for SenseVoice; files placed in the directory by hand are not verified. For downloading and configuring Qwen3-ASR see the [Qwen3-ASR guide](qwen3-asr.md). DeepSeek needs key configuration, with no local model files.

The punctuation model is not on the download page. When Zipformer is in use and installed, it is downloaded in the background: at startup, after switching to Zipformer, when the download page finishes or detects the model, and when auto punctuation is turned on; if Zipformer was placed in the directory by hand, the download starts after the next recording. After a network error, the end of a recording triggers a retry at intervals of 1, 2, 4 … 60 minutes. After permission, disk, checksum, extraction or loading errors, recordings do not retry for the rest of this run; the other triggers still do. A damaged model file is deleted and downloaded again once. If the download fails there is just no punctuation; recognition and text submission are unaffected. The model is loaded on the UI thread, so loading waits until nothing is being recorded or committed.

**Download and extraction**: a download that receives no data for 60 seconds counts as a network error and resumes where it stopped, with three attempts. Cancelling, or leaving a download page, stops only the download that page started. Archives are extracted with the system `tar` into a temporary directory next to the target, which is replaced only when all required files are present. If extraction fails, is cancelled, or the app is killed, the installed model stays usable; leftover directories are cleaned up at the next start or extraction. Paths and links in an archive cannot write outside the target directory. If `tar` or `bzip2` is missing, the message names it and the downloaded archive is kept, so a retry after installing it does not download again. Quitting the app stops a running `tar`. HTTPS certificates are verified for downloads through a proxy as well.

3. **Startup Flow**: App starts → check integrity of required models → if missing, open Models for the user to download or configure an engine; otherwise initialize it. Users who never saved an engine (no config file, no `engine`, or an invalid value) keep the engine they used before the default changed: Qwen3-ASR if installed, otherwise SenseVoice, then Zipformer; the window does not open. Only an installation without any local model counts as new and defaults to Zipformer. Installing other models later does not switch engines. The generated config file records the engine in use; after a new installation where only another model was installed and no engine was selected, the next start changes the engine in the config file to the one in use. An existing config file without an engine is left unchanged. DeepSeek checks key configuration without downloading a model. Downloads show progress and processing stages and support cancellation.
4. **Model Source**: GitHub Releases (`k2-fsa/sherpa-onnx`).
5. **Custom URL**: Per-engine (zipformer/sensevoice/qwen3_asr) custom download URLs supported via config file (fixed 2026-07-09: the SenseVoice field previously had no effect).
6. **Known Limitation**: SenseVoice packages from a custom URL get only existence/structure checks; supply-chain integrity relies on trusting the download source (see §6).

### 4.5 Settings Service

The settings service provides engine/model selection and advanced configuration management.

**Architecture Design**:
* **Dual-layer Storage**: Runtime config uses `SharedPreferences`; advanced config uses a YAML file.
* **Visible Config Errors**: When the YAML fails to parse, the whole file is ignored and `SettingsService.configParseError` records the line (for an unclosed quote, the first line with an unpaired `"`). A desktop notification is sent at startup and the settings window shows a banner at the top. Only the line and the parser's message are kept, never the file's contents, which may hold an API key.
* **Hot Switch**: Engines switch at runtime without an app restart; a Zipformer variant chosen in Settings takes effect after a restart.
* **XDG Spec**: Config file path follows the XDG Base Directory specification.

**Config File Structure (v2.1, synced with implementation)**:

```yaml
# ~/.config/nextalk/settings.yaml
model:
  # ASR engine type: zipformer | sensevoice | qwen3_asr | deepseek
  engine: zipformer

  deepseek:
    api_key: ""

  qwen3_asr:
    num_threads: 2
    max_new_tokens: 128
    hotwords: ""
    custom_url: ""

  # Zipformer config (streaming engine)
  zipformer:
    # Choose the model variant (INT8 or Standard) in Settings
    # Custom model download URL (empty = default)
    custom_url: ""

  # SenseVoice config (offline engine)
  sensevoice:
    # Inverse text normalization (e.g. "one two three" → "123")
    use_itn: true
    # Recognition language: auto | zh | en | ja | ko | yue
    language: auto
    custom_url: ""

# Hotkey: Portal auto-registration (supported environments) or configured via system settings (command: nextalk-toggle);
# this file contains no hotkey field

audio:
  # Input device: "default" or a device name as shown in system settings
  input_device: default
```

**Unified Settings Window and Tray**:

The tray provides Models, Settings, Reconnect Fcitx5, About and Exit; launching Nextalk again also opens Settings. `SettingsWindow` combines model selection, configuration and downloads. `ModelSelectionView` only selects ready engines; saving DeepSeek configuration does not switch engines.

Settings uses a normal opaque focusable window; the voice window stays transparent and does not take focus. `FlutterWindowBackend` and the Linux runner's `nextalk/window` channel switch modes. The recording hotkey shows a notice while Settings is open. After closing it, users select their target input and trigger recording again; closing does not start recording or guarantee focus restoration. If text from a failed commit was still unhandled when Settings opened, its card comes back after closing. Language, audio input, hotkey information and advanced configuration are in Settings.

### 4.6 Local LLM Polish and Translate (llama-server subprocess)

Polish and translate run a local Qwen3.5 GGUF model in a bundled `llama-server` (llama.cpp) child process; nothing is loaded into the Flutter process.

* **Subprocess**: `LlamaServerProcess` starts `llama-server` only when recording begins with the polish/translate key (or when such a key stops a recording started by the normal key). It exits after `polish.idle_exit_minutes` (default 10) of idleness and is stopped (SIGTERM, then SIGKILL after 2 s) when Nextalk exits, both from the tray's Exit and when Nextalk itself receives SIGTERM or SIGINT (the signal handler stops the child, waits at most 3 s, then exits). If the model is switched in Settings while the server runs, the next polish stops the old process and starts one with the new `-m`. The binary is searched next to the app bundle (`lib/llama/`) or taken from `NEXTALK_LLAMA_SERVER`.
* **Unix socket**: the server listens on `$XDG_RUNTIME_DIR/nextalk-llm.sock` (without that variable, `nextalk-llm.sock` in the private directory `/tmp/nextalk-llm-<uid>/`, created with mode 0700; if the directory exists with another owner or mode, or is not a plain directory, polishing refuses to start and commits the original) via `--host`, and `PolishClient` speaks the OpenAI-compatible `/v1/chat/completions` API over it with `stream: true`, `temperature: 0` and `enable_thinking: false`. Partial results appear in the card live.
* **Orphan cleanup**: the child PID is written to `nextalk-llm.pid`. After a crash or `kill -9` of Nextalk, the next app start runs the cleanup once in the background, without waiting for a polish press: it checks that PID, and only if `/proc/<pid>/cmdline` contains `llama-server` and has this instance's socket path as an argument does it terminate the leftover process; then it removes the stale socket. A `llama-server` the user runs on their own is left alone. The same cleanup runs again before each child start.
* **Flow**: the key that stops recording selects normal / polish / translate. Polish and translate go through `PolishService`: input passes the rule-based `TextPostProcessor` first, the model output is validated by `PolishOutputGuard` and post-processed again.
* **Fallback policy**: any failure commits the original text, never nothing: model file missing (the download starts in the background), binary missing, process start failure, request error, timeout (`polish.timeout_seconds`, default 20, is the time to first token of each stage including cold start; once text flows, only a 5 s stall or the per-stage cap of `timeout_seconds + 0.1 s × input characters` aborts), empty output, output clearly longer than the input, text longer than `polish.max_chars`, and user cancel (Esc or any Nextalk hotkey during polishing). The original of the last commit is kept in memory for the tray's "Copy last original". The normal key path has no new `await` or model call.
* **Model**: Qwen3.5-2B Q4_K_M (default) or 0.8B, stored in `$XDG_DATA_HOME/nextalk/models/polish/`, downloaded with SHA-256 verification, or a custom `polish.model_path`.
* **Auto punctuation** (streaming Zipformer only) is independent of this subprocess and uses the sherpa-onnx offline punctuation model in-process.

## 5. Infrastructure and Build System

### 5.1 Version Management (v2.1 New)

* **Source of truth**: root `version.yaml` (`app_version` and `addon_version`, managed independently).
* `scripts/docker-build.sh` and `scripts/build-pkg.sh` read `version.yaml` and inject it via `--dart-define=APP_VERSION`; the `version` field in `pubspec.yaml` is not authoritative for releases.

### 5.2 Library Linking Strategy

Flutter's Linux build uses CMake; external `.so` libraries must be packaged correctly.

**Linking Config (`linux/CMakeLists.txt`)**:
1. **System Libraries**: libpulse/libpulse-simple dynamically linked from the system (loaded via dlopen/FFI).
2. **Bundled Libraries**: `libsherpa-onnx-c-api.so`, `libonnxruntime.so`, `libportaudio.so.2` copied into the build artifact's `lib/` directory.

**RPATH Configuration**:

```cmake
# linux/CMakeLists.txt
install(FILES "${PROJECT_SOURCE_DIR}/../libs/libsherpa-onnx-c-api.so"
        DESTINATION "${CMAKE_INSTALL_PREFIX}/lib"
        COMPONENT Runtime)

# Binary looks for dependencies in the adjacent 'lib' directory
set(CMAKE_INSTALL_RPATH "$ORIGIN/lib")
```

### 5.3 Packaging and Distribution (v2.1, aligned with Epic 4)

| Artifact | Script | Notes |
| :--- | :--- | :--- |
| DEB / RPM packages | `scripts/build-pkg.sh` | Version taken from `version.yaml` |
| Fcitx5 plugin | `scripts/install_addon.sh` | One-click build & install |
| Cross-distro build | `scripts/docker-build.sh` | Builds inside Docker for glibc compatibility |
| Desktop integration | Included in packages | .desktop, icons, autostart |

**Bundle layout** (kept lightweight, no models):

```text
bundle/
├── nextalk              # Executable
├── lib/
│   ├── libsherpa-onnx-c-api.so
│   ├── libonnxruntime.so
│   ├── libportaudio.so.2
│   └── libflutter_linux_gtk.so
└── data/                # Flutter's own resources (no models)
```

## 6. Security and Error Handling

* **Socket Permissions**: The C++ plugin enforces `chmod 600` on the socket file, preventing other users' processes from injecting malicious text.
* **/tmp Fallback Risk (documented in v2.1)**: When `XDG_RUNTIME_DIR` is unset, the plugin falls back to `/tmp/nextalk-fcitx5.sock` — a predictable path in a world-writable directory, exposed to squatting/symlink attacks (`chmod 600` cannot prevent path squatting). Mitigation: normal desktop sessions always set `XDG_RUNTIME_DIR`; the fallback exists only for abnormal environments. Refusing to start could replace the fallback in the future.
* **Message Limit**: 1MB per-message cap prevents memory amplification via malformed length prefixes.
* **Network Permissions**: The Flutter client needs network access only for model downloads.
* **Download Verification**: Every model must pass SHA256 verification after download; only SenseVoice with a custom URL skips it (see §4.4).
* **Audio Failure**: If the capture stream cannot open (e.g., device exclusive/missing), the UI shows a visual state indication, and the device can be re-selected in the settings window. For failures during recording see §4.2.1.
* **Logs**: `~/.local/share/nextalk/logs/diagnostic.log` gets one line before each startup stage, so if startup hangs, the last line shows where. Only the main instance writes it; processes that forward commands such as `--toggle` do not. The app and the Fcitx5 plugin log only text lengths, never recognized, polished or translated text. Plugin changes take effect only after Fcitx5 restarts: installing the DEB, RPM or Arch package restarts it automatically; if that fails, or the plugin is installed by hand, it must be restarted manually.
* **Init Wizard (Story 3-7)**: First run guides model download, Fcitx5 plugin detection, and hotkey setup; fatal errors raise a dialog with recovery guidance, and failed submissions preserve recognized text for copy/retry.

## v0.5.0: Updates and Settings Window

`UpdateService` checks for stable releases in a fixed GitHub repository, persists the automatic-check switch and time, and manages downloading, size and SHA-256 verification, and the installation state. The settings page hosts manual checks, upgrade confirmation, download cancellation and retry; the tray and desktop notifications announce updates while recording is idle. Installation calls apt-get or dnf through pkexec and blocks recording and quitting; the user reopens the app afterwards.

`FlutterWindowBackend` limits the settings window to the screen's work area and saves the user's size separately; the settings page uses a responsive layout and scrolling for narrow windows and large fonts.

The size, minimum size and centered position of the settings window are all based on the screen with the pointer and submitted together when it is shown; a size the user did not change is not saved. For the dot, only positions the user dragged to are saved, and unplugging a display does not change them. For values see [UI spec 2.3 and section 10](front-end-spec.md#23-dimensions).

**Known window limitations**:

* On native Wayland, an error card that comes back after Settings closes takes keyboard focus.
* On XWayland with the pointer over the empty desktop, the pointer position the app reads may be outdated, and Settings may open on another screen.
* In rare cases, unplugging a display right after dragging saves the wrong dot position.
