# UI/UX Specification: Nextalk

[简体中文](front-end-spec_zh.md) | English

| Date | Version | Description | Author |
| :--- | :--- | :--- | :--- |
| 2026-12-07 | 3.2 | Zipformer is recommended by default, a pause does not commit text, the flat dot is light red while processing | Claude |
| 2026-12-07 | 3.1 | Smaller dot while processing; corrected the wizard, error cards and position memory | Claude |
| 2026-12-06 | 3.0 | Voice window changed from a capsule to a dot plus a card | Claude |
| 2025-12-29 | 2.0 | Complete UI/UX spec based on actual implementation | Tech Writer (Paige) |
| 2025-12-21 | 1.0 | Initial UI/UX spec (based on Flutter validation version) | UX Expert (Sally) |

## 1. Introduction

**Nextalk's** design philosophy is **"Invisible but Powerful"**.
It's not a traditional window that users stare at for long periods, but a **desktop spirit that comes when called and leaves when dismissed**. The UI must be extremely lightweight, minimally intrusive to the system, and provide delightful micro-interaction animations when it appears.

### Core Experience Goals

- **Zero Disruption**: Hidden by default, no taskbar occupation, only tray presence.
- **Instant Feedback**: Voice -> text conversion must have real-time visual flow.
- **Clear State**: Users can perceive "listening", "processing", or "sleeping" with peripheral vision.
- **Native Integration**: Window must perfectly blend into Linux desktop environment, no ugly system borders.

## 2. Visual Guidelines

### 2.1 Color Palette

We adopt a **Dark Mode Only** strategy, ensuring good contrast and tech feel across various wallpapers.

| Color Name | Hex / RGBA | Usage |
| :--- | :--- | :--- |
| **Background Dark** | `#1A1A1A` | Dialog background (fatal error dialog) |
| **Accent Red** | `#FF4757` | **Core status color** (primary buttons, recording color of the flat dot) |
| **Text White** | `#FFFFFF` | Main text color; finished rows in the card drop to 0.62 opacity |
| **Text Hint** | `#A4B0BE` | Hint text / row labels |
| **Border Glow** | `rgba(255, 255, 255, 0.2)` | Progress bar background, border of the Manual Mode button |
| **Shadow** | `rgba(0, 0, 0, 0.3)` | Card shadow on the model download pages |
| **Warning** | `#FFA502` | Warning state indicator (yellow) |
| **Disabled** | `#636E72` | No device state indicator (gray) |
| **Success** | `#2ECC71` | Clipboard copy success indicator, tick on finished steps (green) |

The dot color shows the current step. It is defined by `OrbPhase` in `lib/ui/voice_orb.dart`. Components below are 0–1:

| Phase | Base (R, G, B) | Light (R, G, B) | Glow on the card |
| :--- | :--- | :--- | :--- |
| Preparing (gray) | `.46, .50, .55` | `.74, .78, .83` | None |
| Recording (red) | `1, .22, .30` | `1, .62, .40` | `rgba(255, 71, 87, .26)` |
| Processing (dark red) | `.56, .07, .13` | `.74, .30, .26` | `rgba(255, 71, 87, .1)` |
| Polishing (blue-violet) | `.36, .36, 1` | `.72, .62, 1` | `rgba(110, 110, 255, .28)` |
| Translating (cyan) | `0, .62, .72` | `.45, 1, .80` | `rgba(0, 190, 200, .24)` |
| Success / warning / no device | Success / Warning / Disabled | `#97E6B8` / `#FFD281` / `#B1B7B9` | Base color at .2 opacity |

The card background is drawn by `VoiceCardPainter` in `lib/ui/voice_card_painter.dart`:

| Part | Value |
| :--- | :--- |
| Fill | 160° gradient: `rgba(54, 57, 63, .96)` → `rgba(22, 23, 26, .97)` at 45% → `rgba(16, 17, 19, .98)` |
| Border | 1px outside, `rgba(255, 255, 255, .1)` |
| Top and bottom edges | 1px highlight `rgba(255, 255, 255, .28)` on top, 1px dark edge `rgba(0, 0, 0, .6)` at the bottom |
| Shadow | Two layers: 16px down, inset 12px, blur 10, `rgba(0, 0, 0, .5)`; 3px down, blur 3, `rgba(0, 0, 0, .28)` |

### 2.2 Typography

- **Font Family**: System default sans-serif.
- **Current content**: `17px`; **finished rows**: `14px`; **row labels**: `13px`; **footer hint**: `12px` (`13px` for the copied hint).
- **Weight**: `400` (Regular). All text and buttons in the card use this one weight, because loading the Chinese font for another weight blocks the UI the first time.
- **Line Height**: content rows are fixed at `26px`, so emoji and fallback fonts do not stretch a row.
- **System text scaling**: capped at 1.2× in the voice window and 1.1× for error buttons.

### 2.3 Dimensions

#### Voice Window

| Property | Value | Description |
| :--- | :--- | :--- |
| Dot Window | `400 × 120` px | Logical pixels, when there is no content |
| Card Window | `400 × 280` px | When there is content; enlarged once per showing |
| Card Width | `380` px | Fixed; height follows the content |
| Card Radius | `20` px | |
| Card Padding | Left `70`, top `16`, right `18`, bottom `10` px | The left side holds the dot |
| Dot Canvas | `150 × 150` px, `75 × 75` px in the card | Includes the waves; the dot itself takes about 0.4 of it, roughly 60px and 30px |
| Dot Position | Centered, `60` px from the window's anchor edge | Anchor edge: top when expanding down, bottom when expanding up |
| Dot Position in Card | Center `36` px from the card's left edge | Vertically aligned with the first line of text |
| Label Column | At most `90` px wide, growing with system text scaling, `10` px from the text | Same width for all rows, long labels are elided |
| Current Content | At most 3 lines | Longer text shows the latest three lines |
| Bottom Margin When Expanding Up | `24` px | Room for the card shadow |
| Dot Hit Area | `96 × 96` px | Excludes the spreading waves; other transparent areas let the mouse through |

#### Settings Window

| Property | Value | Description |
| :--- | :--- | :--- |
| Available Area | Work area minus `32` px in width and `64` px in height | Leaves room for the title bar and screen edges |
| Default Size | 75% of the available width (`640`–`960` px), 90% of the available height (`560`–`820` px) | Never larger than the available area |
| Minimum Size | `420 × 360` px | The available area if that is smaller |
| Title | "Nextalk — 设置" or "Nextalk — Settings" | Follows the interface language and changes immediately |
| Position | Centered in the work area | Of the screen with the pointer; on native Wayland the size is based on the primary display and the desktop decides the position |
| Remembered Size | Saved on close after the user resized it | Not saved otherwise, so a size reduced to fit a small screen does not replace the old one |
| Content Width | At most `768` px, centered | The tab of the current page has a background |
| Settings Groups | General, Shortcuts, Polish and translate, Zipformer recognition, Version and updates | One card per group; name and note on the left, control on the right. Dropdowns move below the name when the row is narrower than `480` px (scaled with the font) |
| Shortcuts | The three `nextalk-toggle` commands with copy buttons when bound manually | The default keys when the desktop registers them |

#### Model Download Page (inside the Settings Window)

| Property | Value | Description |
| :--- | :--- | :--- |
| Content Width | At most `480` px | Centered, scrolls when it does not fit |
| Card Radius | `16` px | |
| Card Padding | `24` px | `32` px on the completed page |

## 3. Core Screens

### 3.1 Voice Window

This is the interface users see 99% of the time. It has only two forms: a 3D liquid-metal dot when there is no content, and a card with the dot at its left when there is. Everything outside them is fully transparent.

#### State A: Warming Up

- **Dot only**: gray, scaled to 0.74, does not react to sound; broken arcs gather inwards.
- **Meaning**: the microphone has just resumed, do not speak yet. Skipped when the microphone is already ready.

#### State B: Listening

- **No text yet**: dot only. It lights up red, bounces once and settles, with one clear wave first and continuous outward waves after that. The dot's size and surface and the wave strength follow the microphone level.
- **Text appears**: the window is enlarged, a card opens where the dot is, and the dot moves to the card's left side and keeps moving.
  - Recognized text is white, at most three lines; longer text shows the latest three lines.
  - "Esc to cancel" is shown at the bottom right.

#### State C: Processing (Submitting)

- **Dot**: shrinks to 0.85 of its size while recording, a darker red (colors in 2.1), without waves; it does not follow the voice and only breathes calmly with a 2-second period, changing size by ±3.5%. Recording has stopped and recognition is being finished. Size, waves and color all differ, not color alone.
- **Transition from recording**: the dot shrinks and the color darkens while the waves and the level movement fade smoothly to 0, without a jump (see 5.2); the glow on the card weakens at the same time.
- **Content**: if there is text, the card and the recognized text stay. "Esc to cancel" still works until recognition has finished; once the commit begins, Esc is returned to the user's app and the hint disappears, leaving its space empty so that the card keeps its size (see [architecture 4.1.3](architecture.md#413-three-tier-text-injection-and-clipboard-fallback)); with no text yet (e.g. DeepSeek, which transcribes only after recording stops) there is only the dot.

#### State D: Polishing and Translating

| Row | Label | Style |
| :--- | :--- | :--- |
| Original | "Original" | Small dimmed text, one line, elided |
| Polished result | "Polished" | Large white text while generating, at most three lines; collapses to one ticked line when translation starts |
| Translation | Target language, e.g. "English" | Large white text, at most three lines; only when translating |

- The dot is blue-violet while polishing and cyan while translating.
- Before any output, the current row shows "Polishing…" or "Translating…". Steps that have not started are not shown.
- "Esc: use original" is shown at the bottom right. It disappears when the commit begins; the card keeps its size.

#### State E: Error

- **Dot**: **yellow** (`#FFA502`, warning) or **gray** (`#636E72`, no device). No waves; still once the transition has settled (about 1 second).
- **Content**: the error message, at most three lines. Click it to copy; a "Copy" label is shown on the right, and "Copied to Clipboard" replaces the message for 1.5 seconds. "Recording was interrupted. Text may be incomplete" is only a notice and cannot be copied.
- **Action buttons**: inside the card, below the text and right-aligned, with or without preserved text; see 7.2.
- **How long it stays**: errors with buttons wait for the user. Errors without buttons (permission denied, recognition failed, text may be incomplete) disappear after 8 seconds; if such an error appears after recording has stopped, releasing the push-to-talk key does not close it early.

Error types and their indicators:

| Error Type | Indicator Color | Example Message |
| :--- | :--- | :--- |
| Audio No Device | Gray `#636E72` | "Microphone Not Detected" |
| Audio Device Busy | Yellow `#FFA502` | "Microphone In Use by Another App" |
| Audio Permission Denied | Yellow `#FFA502` | "Microphone Permission Denied" |
| Audio Device Lost | Yellow `#FFA502` | "Microphone Disconnected" |
| Model Not Found | Yellow `#FFA502` | "Voice Model Not Found" |
| Model Corrupted | Yellow `#FFA502` | "Model Files Corrupted" |
| Socket Error | Yellow `#FFA502` | "Text Send Failed" |

#### State F: Copied to Clipboard

- **Dot**: green (`#2ECC71`). No waves; still once the transition has settled (about 1 second).
- **Content**: the recognized text, with "Copied to clipboard, please paste" in small green text below.

#### Window Expansion

- Expands down by default, and up when there is not enough room below. The card window stays entirely inside the work area of the screen the dot is on.
- As text grows, only the card grows inside the window; the window is not resized again.
- After hiding, the window returns to its original size and position.
- If enlarging or moving the window fails, recognition, polishing and committing go on as usual. The card waits about 0.8 seconds at most for the window and is then shown anyway.
- Only the dot or the card receives the mouse; clicks on transparent areas reach the window below.

#### Fallback and Reduced Motion

- If the shader fails to load, a flat dot is used instead (see 5.1); everything else is unchanged.
- When the system asks for reduced motion, flips, bounces, waves, surface movement and breathing are dropped and only fades remain; the dot is still smaller while warming up and processing.
- Nothing is drawn while the window is hidden.

### 3.2 Init Wizard

The wizard is the model download page inside the settings window; it has no window of its own. If the chosen model is not ready at startup, the settings window opens at the model list. Clicking "Download" or "Manage" for a local model in the list, or "Redownload" on an error card, opens that model's download page. DeepSeek has none of these steps; its key configuration opens instead.

Finishing a download or a check does not switch models. While downloading, the user cannot change pages or close Settings.

#### Phase 1: Mode Selection

- **Layout**: Centered card container.
- **Title**: The model name, e.g. "Zipformer (Streaming)".
- **Description**: "Voice model download required".
- **Buttons**:
  - **Auto Download** (Primary, Red): "📥 Auto Download", with "(Recommended)" in small text below.
  - **Manual Mode** (Outlined): "📁 Manual Mode".

#### Phase 2: Downloading

- **Title**: "⬇️ Downloading model...".
- **Progress**: Large percentage display (e.g., "45.2%"). It covers the whole process, including verification, extraction and the voice activity detection (VAD) model.
- **Progress Bar**: Red linear indicator, 8px height, rounded corners. Indeterminate until progress is known.
- **Size Info**: The file being downloaded, "68MB / 150MB" format; hidden until the total size is known.
- **Status Text**: What is being done, shown above the buttons.
- **Buttons**:
  - **Switch to Manual Install**: Left-aligned text button. Cancels the download first, then opens the manual guide.
  - **Cancel**: Right-aligned text button. The title becomes "Cancelling…" and the buttons are disabled; once stopped, the page returns to mode selection.

#### Phase 3: Verifying and Extracting

- **Title**: "🔍 Verifying file..." while verifying, "📦 Extracting model..." while extracting. Only models with an official checksum are verified.
- **Progress**: The percentage is still shown, the bar is indeterminate and there is no size info. Buttons are the same as while downloading.

#### Phase 4: Manual Install Guide

- **Title**: "📁 Manual Install Model (Engine Name)".
- **Steps**:
  1. Download model file (with copy link button).
  2. Extract and place to target path (with open directory button).
  3. Expected directory structure (code block display).
  - Qwen3-ASR and SenseVoice have additional steps 1b and 3b for the VAD model; Zipformer does not.
- **Buttons**:
  - **Verify Model** (Primary): Check if model is correctly placed. If found, the completed page opens; if not, the failure page says which model is missing and returns here after 2 seconds.
  - **Back to Auto Download**: Text button, returns to mode selection.

#### Phase 5: Failed

- **Title**: "❌ Download Failed".
- **Content**: The reason in yellow, e.g. a network error.
- **Buttons**: "Switch to Manual Install" on the left, "Retry" on the right; "Cancel" instead of "Retry" when permission is denied.

#### Phase 6: Completed

- **Icon**: Green checkmark (64px).
- **Title**: "🎉 Initialization Complete!".
- **Hint**: "The model is installed and ready to use." for the engine in use, otherwise "The model is installed. Select it from the model list to use it.", with small text below about binding the command `nextalk-toggle` if the hotkey does not work.
- **Button**: "Back to models".

### 3.3 System Tray

- **Icon**: Minimalist microphone icon with three states:
  - Normal: Default icon.
  - Warning: Yellow-tinted icon (connection issues).
  - Error: Red-tinted icon (severe errors).
- **Left click**: Opens the settings window.
- **Menu Items**:
  - **模型选择** (Model selection) - Opens the model list in the settings window
  - **设置** (Settings) - Opens the general settings in the settings window
  - **检查更新…** (Check for updates…) - Opens settings and checks; shows "Update available" and the version when there is one, and "Updated; restart Nextalk" after an upgrade
  - ---
  - **复制上一次原文** (Copy last original) - The original text last committed or kept in an error card; disabled when there is none
  - **重新连接 Fcitx5** (Reconnect Fcitx5)
  - **关于 Nextalk** (About Nextalk) → Submenu: version (disabled), repository address (opens in the browser)
  - ---
  - **退出** (Exit)

### 3.4 Fatal Error Dialog

For unrecoverable application errors.

- **Size**: 400px width, auto height.
- **Background**: Dark (`#1A1A1A`).
- **Border Radius**: 16px.
- **Content**:
  - Header with error icon and "应用程序错误" title.
  - Error message in monospace font with dark background.
  - Expandable "详细信息" section for stack trace.
  - Action buttons: "复制诊断" (Copy Diagnostics), "退出" (Exit), "重启" (Restart, if available).

## 4. Interaction Flows

### 4.1 Wake & Speak

1. User presses the hotkey (`Super+Z` by default in Portal mode, see 9.1).
2. The dot **instantly appears** (no fade, emphasizes speed) at last remembered position.
3. Once the microphone is ready, the dot turns from gray to red with one clear wave, meaning the user can speak. Recording does not wait for the animation.
4. User speaks → the dot opens into a card and the text appears in real time.

### 4.2 Pause & Commit

A pause only splits the speech into segments; it neither ends the recording nor commits text. This is the same for all four engines. Text is committed as follows:

1. User presses the hotkey again, or releases the talk key with push-to-talk (`--show` / `--hide`). DeepSeek stops automatically at 120 seconds, with the same effect.
2. The dot shrinks, the waves stop, and the card keeps the recognized text.
3. Text sent to Fcitx5 via Unix Domain Socket, or through the GNOME extension if Fcitx5 is unavailable.
4. Window **instantly disappears**.

### 4.3 Clipboard Mode

Only when neither Fcitx5 nor the GNOME extension (IBus Panel → Main.inputMethod) can commit the text:

1. User ends the recording as in 4.2.
2. Text copied to system clipboard.
3. State changes to **copiedToClipboard** (green dot + hint).
4. After 2 seconds, window **instantly disappears**.

### 4.4 Manual Commit

1. User presses hotkey again.
2. Immediately stops recording; the dot darkens and the waves stop.
3. Force submit current text.
4. Window disappears.

### 4.5 Drag to Move

1. User holds the dot, or any part of the card except its buttons.
2. Window follows mouse movement (`WindowService.startDragging`).
3. On release, the dot position is saved to `SharedPreferences`, next wake appears at this position. Dragging the card is converted back to the dot position before expansion; if the dot opens into a card during the drag, the release position is still the one remembered.

### 4.6 Engine Switch

1. User opens "Model selection" from the tray menu.
2. If the model is not ready, it is downloaded in the same window first, or the cloud service is configured; neither switches the engine automatically.
3. User selects a ready model and the engine switches.
4. The window shows whether the switch succeeded or failed.

## 5. Animation Specifications

For development accuracy, here are specific Flutter animation parameters:

### 5.1 Flat Dot (Breathing Dot)

Only replaces the 3D dot when the shader is unavailable.

| Property | Value |
| :--- | :--- |
| Diameter | `0.4` of the canvas: `60` px, `30` px in the card; times `0.74` while warming up and `0.85` while processing |
| Scale Range | `1.0` ↔ `1.1`, sine; still on success, warning and no device |
| Period | `2000ms` |
| Glow Effect | Box shadow with radius `8 × scale`, opacity `0.6` |
| Color | Disabled while warming up, Accent Red while recording, `#FFA3AB` while processing (light red; the dark red of the 3D dot is hard to see without highlights), otherwise the base color from 2.1 |
| Color and Size Change | `250ms`, `Curves.easeOut`; with reduced motion the size changes at once |

### 5.2 3D Dot (Voice Orb)

Drawn by the fragment shader `shaders/voice_orb.frag`; `OrbMotion` advances its values every frame; on success, warning and no device it stops drawing once the transition has settled (about 1 second) and resumes in any other phase. A radius of 1 equals `1/3.4` of the canvas side.

| Property | Value |
| :--- | :--- |
| Body Radius | `0.66 + 0.06 × level`, surface displacement `0.05 + 0.17 × level` |
| Ray Marching | At most `80` steps, ends early on a hit |
| Level | RMS of −50 dB is 0, −10 dB is 1; rises fast (`16` per second), falls slowly (`6` per second) |
| Processing | Scale `1` → `0.85`, plus breathing of `0.035 × sin(πt)`, period `2s`; the level target is 0. With reduced motion there is no breathing and the scale is `0.85` at once |
| Phase Change | Colors, wave strength, the processing shrink and breathing amplitude approach their targets at `7` per second; when recording turns into processing, an unfinished ready wave plays out at 4× speed |
| When Quiet | While recording, polishing and translating, level drifts as `0.08 + 0.05 × sin(2t)`; it is 0 in the other phases |
| Warming Up → Ready | Scale `0.74` → `1`, plus a bounce of `0.16 × e^(−7t) × sin(min(9t, π))`, a single bounce |
| Brightening at Small Sizes | None at a canvas of `120` px and above, strongest at `80` px and below |

### 5.3 Waves

| Wave | Period | Radius | Strength |
| :--- | :--- | :--- | :--- |
| Outward, 2 staggered layers | about `2.4s` | `0.72` → `1.24` | `(0.28 + 0.75 × level) × direction factor`; the direction factor is `0.3`–`1`, brightest at the upper left and dimmest at the lower right; times `0.45` while polishing and translating, none in the other phases |
| Inward arcs while warming up, 2 staggered layers | about `1.05s` | `1.24` → `0.62` | `0.75` |
| Ready wave, once | `0.6s` | `0.62` → `1.22` | `0.95`, fading to 0 |

### 5.4 Card

| Animation | Value |
| :--- | :--- |
| Open | `340ms`; flips open from 38° around the edge nearest the dot, fading in over the first `140ms` |
| Dot Moves Left | Together with opening, canvas shrinks from `150` to `75` px |
| New Row | `300ms`, unfolds from 55°, fading in over the first `200ms` |
| Collapse to a Finished Row | `240ms`, `Curves.ease` |
| Glow Color Change on the Card | `400ms` |
| Close | No animation, the window is hidden directly |

## 6. State Machine

### 6.1 Capsule States

```
┌─────────────────────────────────────────────────────────────┐
│                       CapsuleState                          │
├─────────────────────────────────────────────────────────────┤
│  idle          │ Window hidden, no activity                 │
│  warmingUp     │ Mic warming up, small gray dot + arcs      │
│  listening     │ Recording, red dot + waves, card with text │
│  processing    │ Recording stopped, smaller dark red dot    │
│  polishing     │ Polishing or translating, card with steps  │
│  error         │ Error occurred, card with message, buttons │
│  initializing  │ First run model check                      │
│  downloading   │ Model download in progress                 │
│  extracting    │ Model extraction in progress               │
│  copiedToClipboard │ Text copied, card with a green dot     │
└─────────────────────────────────────────────────────────────┘
```

### 6.2 Init Phases

```
┌─────────────────────────────────────────────────────────────┐
│                        InitPhase                            │
├─────────────────────────────────────────────────────────────┤
│  checkingModel  │ Detecting model (not shown in Settings)   │
│  selectingMode  │ User chooses auto/manual install          │
│  downloading    │ Auto download in progress                 │
│  extracting     │ Extracting downloaded archive             │
│  verifying      │ Verifying model integrity                 │
│  manualGuide    │ Showing manual install instructions       │
│  completed      │ Model ready, initialization done          │
│  error          │ Download/verify/extract failed, no model  │
└─────────────────────────────────────────────────────────────┘
```

### 6.3 Tray Status

```
┌─────────────────────────────────────────────────────────────┐
│                       TrayStatus                            │
├─────────────────────────────────────────────────────────────┤
│  normal   │ Default icon, everything working               │
│  warning  │ Yellow icon, connection issues                 │
│  error    │ Red icon, severe errors                        │
└─────────────────────────────────────────────────────────────┘
```

## 7. Error Handling UX

### 7.1 Error Categories

| Category | Error Types | Indicator | Actions |
| :--- | :--- | :--- | :--- |
| **Audio** | NoDevice, DeviceBusy, PermissionDenied, DeviceLost, InitFailed | Gray/Yellow dot | Refresh/Retry |
| **Model** | NotFound, Incomplete, Corrupted, LoadFailed | Yellow dot | Redownload/Delete+Redownload |
| **Socket** | ConnectionFailed, Timeout, SendFailed, PermissionInsecure | Yellow dot | Retry Submit/Copy Text |

### 7.2 Error Action Buttons

- **Primary Button**: Red background (`#FF4757`), white text.
- **Secondary Button**: Text only, hint color (`#A4B0BE`).
- **Max Buttons**: 3 per error state.
- **Layout**: One right-aligned row inside the card, wrapping when it does not fit, with or without preserved text.

| Error | Buttons |
| :--- | :--- |
| Microphone not detected, in use, initialization failed | Refresh |
| Recording interrupted (disconnected or not responding) | Copy Text (if there is text) / Close |
| Commit failed, or recognition failed with text kept | Copy Text / Retry Submit / Discard |
| Model not found, incomplete | Redownload / Close |
| Model corrupted | Delete and Redownload / Close |
| Model loading failed | Redownload / Retry / Close |
| Permission denied, recognition failed, text may be incomplete | None, disappears after 8 seconds |

### 7.3 Preserved Text Protection

When submission fails (socket error, device lost during recording):

- The text to be committed is kept in the `preservedText` field and is never resent automatically.
- Displayed above the buttons in small text, one line, with quotes, right-aligned; buttons are listed in 7.2.
- When a key press starts a new recording, the card goes away. The text can still be retrieved with "Copy last original" in the tray until the next recording that has text.
- After opening and closing Settings, unhandled text and its card come back; errors without text do not.
- **Record key pressed while the settings window is closing**: recording starts once it has closed; if there is unhandled text, only its card comes back. Releasing the push-to-talk key or pressing Esc during the wait drops the recording.
- **Recording interrupted**: when recording with the toggle key, "Press the hotkey again to insert the text" is shown above the buttons. The first press after that commits this text instead of starting a new recording. Push-to-talk does not do this: the next press starts a new recording.
- **Text may be incomplete**: after an interrupted recording is committed, "Recording was interrupted. Text may be incomplete" is shown; if the text went to the clipboard instead, the notice also says that it was copied and should be pasted.
- **Record key pressed before copying has finished**: the app first waits for the copy, 2 seconds at most; on success recording starts, on failure the card and the text stay. Esc during the wait only cancels that key press.

## 8. Internationalization

### 8.1 Supported Languages

- **Chinese (Simplified)**: `zh` (default based on system locale)
- **English**: `en`

### 8.2 Language Switch

- Via the settings window: 简体中文 / English
- Immediate effect, no restart required.
- Persisted to settings file.

### 8.3 Localized Elements

- All tray menu items
- Init wizard text and buttons
- Error messages
- Row labels and hints in the card ("原话" / "Original", "Esc 取消" / "Esc to cancel")
- Action button labels
- Notification messages

## 9. Hotkey Configuration

### 9.1 Default Hotkey

| Mode | When It Applies | Normal | Polish | Translate |
| :--- | :--- | :--- | :--- | :--- |
| Portal | The desktop supports XDG GlobalShortcuts and the user grants permission | `Super+Z` (`LOGO+z`) | `Super+Shift+Z` (`LOGO+SHIFT+z`) | Unbound by default |
| System shortcut | The Portal is unavailable, registration fails or the user cancels | No default; the user binds the command `nextalk-toggle`, `Super+Z` recommended | Bind `nextalk-toggle polish` | Bind `nextalk-toggle translate` |

- The Portal keys are suggestions to the desktop; the user can change them in the desktop's shortcut settings.
- **Behavior**: Toggle recording on/off. The key that stops the recording decides whether the text is committed as is, polished or translated.

### 9.2 Configuration File

Location: `~/.config/nextalk/settings.yaml`

```yaml
hotkey:
  key: space
  modifiers: [alt]  # or: [ctrl, shift]
```

The app still reads this section and falls back to `Alt+Space` without it, but only prints it at startup; it registers no hotkey. The actual keys are those in 9.1. 9.3 and 9.4 list the names this section accepts.

### 9.3 Supported Keys

- **Modifier Keys** (as main key): `altRight`, `altLeft`
- **Function Keys**: `f1`-`f12`
- **Special Keys**: `space`, `escape`, `tab`, `enter`, `backspace`, `capsLock`
- **Arrow Keys**: `up`, `down`, `left`, `right`
- **Edit Keys**: `insert`, `delete`, `home`, `end`, `pageUp`, `pageDown`
- **Letter Keys**: `a`-`z`
- **Number Keys**: `0`-`9`, `numpad0`-`numpad9`

### 9.4 Supported Modifiers

- `ctrl`, `shift`, `alt`, `meta`

## 10. Window Position Memory

### 10.1 Storage

- **Keys**: `nextalk_window_x`, `nextalk_window_y`
- **Storage**: `SharedPreferences`

### 10.2 Validation

| Case | Handling |
| :--- | :--- |
| The window's visible area across all work areas is at least `0.5` in total (`minVisibleAreaRatio`), counting overlaps once | Valid, restored as is |
| Not enough visible area | Moved into the nearest work area: the one with the largest overlap, or the closest center if none overlaps. If less than half is still visible, the default position is used. The saved value is unchanged, so the dot returns to it once the display is reconnected |
| No work area is known | Valid if both X and Y are between `-16384` and `16384`, otherwise the default position is used. The saved value is kept |
| `(0, 0)` or a non-finite value | Invalid: never saved; if read, it is cleared and the default position is used |

The default position is the bottom center of the primary display's work area, `80` px above its lower edge.

### 10.3 Save Triggers

- `400ms` after the window stops moving in a user drag
- Immediately, if the window is hidden or the app is quit from the tray within those `400ms`

Only positions the user dragged to are saved. Moves caused by expanding, collapsing or unplugging a display are not; the saved position is always that of the dot window.
