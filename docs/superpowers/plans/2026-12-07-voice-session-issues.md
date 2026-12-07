# 语音会话遗留问题修复计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 修掉圆点加卡片改版过程中发现、当时没有修的全部问题。

**Architecture:** 不改架构。提交流程只在 `HotkeyController` 内改；音频流水线给每次录音一个独立的代次；设置窗口改走已有的原生窗口通道。

**Tech Stack:** Flutter 3.32.5（发布镜像）/ 3.47（本机）、GTK 3、libpulse-simple、PortAudio

**Spec:** 用户要求“发现的问题要全修掉”；界面行为以 `docs/superpowers/specs/2026-12-06-polish-card-design.md` 为准。基于 `feat/voice-orb-card` 的 f1d485a。

## Global Constraints

- 每段识别出的文字只上屏一次；任何失败都不能丢字，也不能重复上屏。润色失败或取消仍上屏原话。
- 按键到圆点出现、停止到上屏都不能变慢；正常路径不新增等待。
- 录音中按 Esc 整段作废；润色中按 Esc 上屏原话。
- 识别出的文字、润色和翻译结果不写进标准输出和日志，只能写长度和状态。
- 用户可见文字都有中英文。
- 代码必须能在 `nextalk-builder:u22` 镜像（Flutter 3.32.5）里编译。窗口通道的调用不能在引擎的任务批次里同步分配窗口大小，否则会死锁。
- 每个问题先写失败的测试再改。不能证明存在的问题，给出证据，不改代码。
- 不做代码格式化，不加无关空行，不提交 `voice_capsule/pubspec.lock`。
- 永远不要运行 `test/e2e`，它会往用户当前窗口打字。全量测试：`cd voice_capsule && flutter test $(ls -d test/*/ test/*.dart | grep -v e2e)`。
- 用户正在使用已安装的 Nextalk：不要结束它，不要占用它的 socket，不要改 `~/.config/nextalk` 和 `~/.local/share/nextalk`，不要读 `settings.yaml`。不在用户桌面显示窗口，不用真实麦克风。

## Review Focus

- Fcitx5 收到了文字但回复超时：不能自动再提交一次。
- 提交过程中连续收到两次 `show`：只开始一次新录音，上一段文字只上屏一次。
- 错误提示即将自动消失时按键：新录音的圆点不能被旧计时器隐藏。
- 麦克风读取一直不返回：取消仍要很快有反馈，下一次录音要么正常开始，要么明确报错，不能混入旧声音。
- 设置窗口在上屏失败的提示显示期间打开，再关闭：错误内容和窗口大小都正确。

---

### Task 1: 测试不碰用户数据、失败时不卡住

**Files:**
- Modify: `voice_capsule/lib/utils/diagnostic_logger.dart`、`voice_capsule/test/app/voice_window_test.dart`、`VoiceLevel` 监听器的测试
- Create: `voice_capsule/test/flutter_test_config.dart`

- [ ] **Step 1: 单元测试不再写真实的诊断日志**。`Platform.environment` 只读，所以日志工具要提供只供测试使用的目录覆盖；`flutter_test_config.dart` 把它指到临时目录并在结束后删除。只改写入：有的测试会读真实的模型目录，不能因此变成静默跳过，跳过数仍为 6。再查测试有没有写用户的其他真实文件（配置、`SharedPreferences`、socket），有就一起隔离。加一个测试证明日志不写真实路径。
- [ ] **Step 2: `voice_window_test.dart` 一个用例失败后，后面的用例照常报告**，不卡住。用一个临时改坏的用例证明，然后还原。
- [ ] **Step 3: `VoiceLevel` 监听器抛异常的测试**改为能证明流水线不受影响；证明不了就删除。
- [ ] **Step 4: 全量测试前后对比真实 `diagnostic.log` 的大小和修改时间**（用户的程序也会写它，有变化时看新增行的来源），提交 `test: 测试不再写用户的诊断日志`

### Task 2: 提交流程

**Files:**
- Modify: `voice_capsule/lib/services/hotkey_controller.dart`、`voice_capsule/lib/services/flutter_window_backend.dart`、`voice_capsule/lib/services/audio_inference_pipeline.dart`（只改打印）、`voice_capsule/lib/app/nextalk_app.dart`
- Test: `voice_capsule/test/services/`、新增 `voice_capsule/test/integration/voice_session_test.dart`

- [ ] **Step 1: 整合测试**。新增一个把真实的 `HotkeyController`、`NextalkApp` 和窗口后端连在一起的测试，只替换平台通道、录音流水线和上屏客户端。覆盖：普通、润色、翻译各一次完整会话；Esc 在准备、录音、收尾、润色各阶段；Fcitx5 失败；连续按键。后面的问题尽量在这里先写出失败用例。
- [ ] **Step 2: 上屏失败的提示被清掉**（`_stopAndSubmit` 末尾）。`_submitTextToFcitx` 显示错误或“已复制”后，不能再发 `idle`。错误卡片和“重试提交”留在屏幕上；“已复制”显示 2 秒后隐藏；成功和空文字照常回到空闲。`retrySubmit` 的同类路径一起核对，包括重试时降级到剪贴板。
- [ ] **Step 3: 隐藏期间按键被旧流程覆盖**。`dismissError`、`discardPreservedText`、`_finishIfCancelled`、`hide` 的空闲分支在等待隐藏之后，先确认没有新会话，再写状态。
- [ ] **Step 4: 映射返回前按 Esc 留下透明窗口**（`FlutterWindowBackend.hide`）。映射进行中也要能隐藏，映射完成后窗口必须消失；随后的新 `show` 仍然有效。
- [ ] **Step 5: 没有按钮的错误不消失**。显示 8 秒后自动隐藏并回到空闲。按键、打开设置或换成别的状态时取消计时。带按钮的错误仍等用户处理。
- [ ] **Step 6: 打印识别文字**。`hotkey_controller.dart` 和 `audio_inference_pipeline.dart` 里凡是打印识别、润色、翻译或剪贴板文字的地方，改为只打印长度；`lib` 其他文件也查一遍，命令行工具面向用户的输出除外。
- [ ] **Step 7: “复制文本”的提示压住按钮**（`nextalk_app.dart` 的 SnackBar）。改用卡片里已有的“已复制”提示。
- [ ] **Step 8: 删除没人调用的 `_submitFromVad`**。
- [ ] **Step 9: 真实窗口验证**。镜像构建后在私有的无界面 GNOME 会话里检查：上屏失败的错误卡片能看到、按钮可点、处理后窗口消失；“已复制”2 秒后消失；映射期间按 Esc 不留窗口；没有按钮的错误 8 秒后消失，期间按键正常录音。
- [ ] **Step 10: 全量测试、`flutter analyze lib`、提交** `fix: 上屏失败能看到提示，窗口不再残留`

### Task 3: 提交中收到 `show` 不丢字

**Files:**
- Modify: `voice_capsule/lib/services/hotkey_controller.dart`
- Test: `voice_capsule/test/integration/voice_session_test.dart`、`voice_capsule/test/services/`

现在 `show` 会打断提交，上一段文字既不上屏也不保存。改为记下一次“待开始”，等当前提交结束再开始录音。这不是正常路径：空闲时按键、`toggle` 都不经过这里，耗时不变。

| 等待期间收到 | 行为 |
|---|---|
| 再次 `show` | 仍只有一次待开始 |
| `hide`（按住说话时松开按键） | 取消待开始；上一段照常上屏 |
| `toggle` | 与现在提交中一样忽略，待开始保留 |
| Esc / `cancel` | 丢弃还没上屏的那段，取消待开始 |
| 打开设置 | 取消待开始 |

- [ ] **Step 1: 失败的测试**：上表每一行；文字恰好上屏一次，先上屏再开始新录音；本地引擎和 DeepSeek 各一遍。
- [ ] **Step 2: 实现**。等待期间圆点保持“处理中”的暗红色，用户能看出还不能说话。DeepSeek 上传期间同样等待，不再取消上传。等待的上限由提交各步骤自己的超时决定：逐个核对收尾识别、上传、Fcitx5、GNOME 扩展和剪贴板都有上限，没有的补上。
- [ ] **Step 3: 上一段没有正常上屏时**：已进剪贴板，照常开始新录音；需要用户处理的错误卡片优先，不开始新录音。
- [ ] **Step 4: 润色中收到 `show`** 的现有行为不变（取消润色、上屏原话、不开始新录音）。`_submitInterrupted` 没有使用者后删除。
- [ ] **Step 5: 全量测试、`flutter analyze lib`、提交** `fix: 上屏过程中再次开始录音不丢字`

### Task 4: 麦克风读取卡住

**Files:**
- Modify: `voice_capsule/lib/services/audio_inference_pipeline.dart`、`voice_capsule/lib/services/audio_capture.dart`、`voice_capsule/lib/services/pulse_audio_capture.dart`
- Test: `voice_capsule/test/audio_inference_pipeline_test.dart`、`voice_capsule/test/audio_capture_test.dart`、`voice_capsule/test/services/`

- [ ] **Step 1: 失败的测试**。读取比取消的 300 ms 等待更久：返回后这一块不进识别引擎、不发结果、不改音量，旧循环退出且不影响新循环；新录音期间旧读取才返回也一样。`dispose()` 时读取还在进行：缓冲区、流和识别引擎都在读取返回后才释放，且不会再被使用；PulseAudio 和 PortAudio 两条路径都查。
- [ ] **Step 2: 实现**。每次录音有自己的代次，循环和读取结果都按代次判断。同一缓冲区不能同时被旧读取和新录音使用。旧读取还没返回时开始新录音：等它一小段有上限的时间，仍不返回就按现有的麦克风错误提示报错，不能卡住界面。
- [ ] **Step 3: 正常停止的尾音不变**，现有尾音测试不能放宽。
- [ ] **Step 4: 全量测试、`flutter analyze lib`、提交** `fix: 麦克风读取卡住时不再影响下一次录音`

### Task 5: 窗口和设置

**Files:**
- Modify: `voice_capsule/linux/runner/my_application.cc`、`voice_capsule/lib/services/flutter_window_backend.dart`、`voice_capsule/lib/services/window_service.dart`、`voice_capsule/lib/ui/voice_card.dart`、`voice_capsule/lib/app/nextalk_app.dart`
- Test: `voice_capsule/test/services/flutter_window_backend_wiring_test.dart`、`voice_capsule/test/app/voice_window_test.dart`、`voice_capsule/test/window_service_test.dart`

- [ ] **Step 1: 设置窗口的映射和最小尺寸**。设置窗口也用原生通道在引擎任务批次之外映射，位置、大小、最小尺寸一起提交。这同时解决：3.32.5 的冻结风险、最小尺寸在 X11 上不生效、取消展开后立刻打开时偶尔不居中。用户仍可缩放设置窗口，上次的大小照常恢复，键盘焦点照常进入。
- [ ] **Step 2: 圆点窗口的位置**。`center()` 回退路径也固定窗口大小；拔掉显示器后第一次显示直接用钳制后的位置，不先出现在旧位置，按键不变慢。
- [ ] **Step 3: 原生 Wayland**。没有全局坐标时始终向下展开，圆点不跳。
- [ ] **Step 4: 双击圆点或卡片**。不最大化窗口；单击复制错误信息不再等双击判定；拖动照常。
- [ ] **Step 5: 启动**。查清两件事：一次启动 20 秒没有就绪；启动约 0.5 秒时按键要等约 0.5 秒。至少启动 100 次（不同时间按键、首次运行直接打开设置），没就绪时先保存 gdb 调用栈再结束。能定位就修；复现不了就写明做过什么，并让启动各阶段都写诊断日志，下次能看出停在哪里。
- [ ] **Step 6: 镜像构建后在私有的无界面 GNOME 会话里验证** X11 和原生 Wayland，包括设置往返、60 次显示循环、首次运行，并重复 Task 2 的真实窗口检查。
- [ ] **Step 7: 全量测试、`flutter analyze lib`、提交** `fix: 设置窗口和圆点窗口的位置、大小更可靠`

### Task 6: 卡片细节和文档

**Files:**
- Modify: `voice_capsule/lib/ui/voice_card.dart`、`voice_capsule/lib/ui/error_action_widget.dart`、`voice_capsule/lib/services/language_service.dart`、`voice_capsule/lib/l10n/`、`voice_capsule/lib/constants/animation_constants.dart`、`voice_capsule/lib/ui/voice_orb.dart`
- Create: `voice_capsule/lib/ui/voice_card_painter.dart`
- Docs: `docs/front-end-spec_zh.md`、`docs/front-end-spec.md`、`docs/architecture_zh.md`、`docs/architecture.md`、实机清单、圆点加卡片的设计文档

- [ ] **Step 1: 标签宽度随字号放大**，英文长标签（如 “Trad. Chinese”）在 1.2 倍字号下完整显示。
- [ ] **Step 2: 错误按钮的对齐统一为靠右**，有无保留文字都一样。
- [ ] **Step 3: 第一张文字卡片**。没有显卡加速、缓存为空时约 0.5 秒才看见内容，旧版约 0.26 秒。查清时间花在哪里；在不推迟录音、不延长启动卡顿的前提下缩短，做不到就给出数据。
- [ ] **Step 4: `_CardPainter` 移到 `voice_card_painter.dart`**，画面不变。
- [ ] **Step 5: 删除没人使用的 `rippleCurve` 和 `listening` 文案**（`language_service.dart` 和 `lib/l10n`，用镜像里的 Flutter 3.32.5 重新生成，生成文件里不能出现无关改动）。
- [ ] **Step 6: “处理中”不只靠颜色区分**。圆点缩到录音时的 0.85，平面圆点和减少动画时也一样；渲染出来看，单独和在卡片里都要能一眼和录音、准备中分开。
- [ ] **Step 7: 补一个长文本每次更新只排版一次的测试**。
- [ ] **Step 8: 文档**。核对并更正界面规范 3.2 向导的各阶段；架构文档里过时的“胶囊”说法；前面各任务改变的行为。设计文档的“现有限制”只留下仍然存在的。中英文一致。实机清单加入：上屏失败的提示（给出不影响用户输入法的安全做法）、没有按钮的错误 8 秒后消失、设置窗口最小尺寸。
- [ ] **Step 9: 全量测试、`flutter analyze lib`、提交**（代码 `fix:`，文档 `docs:` 分开）

### Task 7: 安装包

- [ ] 先把现在的 `dist/nextalk_0.6.0-1_amd64.deb`（f1d485a）另存为 `nextalk_0.6.0-1_amd64.f1d485a.deb`。整个分支审查通过后，`./scripts/docker-build.sh --deb`，核对包内的着色器、`llama-server`、`nextalk-toggle` 和主程序。

## 看过但不改的

| 发现 | 理由 |
|---|---|
| 打开过设置后，展开时偶尔有 1–2 ms 已移动未放大 | 不到一帧，程序没有收到这个状态，推断发生在窗口管理器内部 |
| 启动时预加载着色器约 5 ms | 挪后会推迟第一次圆点 |
| 一行超过 80 列 | 项目禁止纯格式化改动 |
| `BreathingDot` 关闭动画时抖动 | 全局计时器改为按需运行后已不再发生 |
| 默认位置的卡片总是向上展开 | 符合设计，已告知用户，拖动圆点可改变 |
