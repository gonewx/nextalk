# 圆点 + 卡片界面 实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 把主胶囊换成“没有内容时是 3D 液态金属圆点，有内容时是卡片”的统一界面。

**Architecture:** 流水线把音量写入一个全局 `ValueNotifier`；圆点用 Flutter 片段着色器绘制，读取音量和阶段；卡片按状态数据列出原话、润色、译文、提示或错误。窗口后端负责从圆点窗口放大到卡片窗口，并把展开造成的位移从“记住的位置”里扣掉。

**Tech Stack:** Flutter 3.47（FragmentProgram）、window_manager、GTK3 runner（C++）。

**Spec:** `docs/superpowers/specs/2026-12-06-polish-card-design.md`；动画参照 `docs/superpowers/specs/2026-12-06-voice-orb-prototype.html` 的 B 风格（着色器里 `S` 为 1 的分支）。

## Global Constraints

- 识别、润色、上屏、回退的流程不变。普通路径不新增 await；开始录音和上屏都不等待动画或窗口缩放。
- 润色中的任何失败或取消仍然上屏原话，每次只上屏一次。
- 按键后圆点立即出现。准备中到就绪的切换只跟随现有 `micReady`。
- 颜色：准备中灰色、录音红色、润色蓝紫、翻译青色；数值取原型的 `COL`。
- 卡片宽 380px，圆角 20px；当前内容最多三行，更长时显示最新的三行。
- 展开造成的移动不能存成用户记住的位置；用户拖动仍然要记住。
- 着色器加载失败时退回现有平面圆点；窗口隐藏时停止绘制；系统要求减少动画时只保留淡入淡出。
- 用户可见文字都有中英文。
- 不做代码格式化，不加无关空行，不提交 `voice_capsule/pubspec.lock`。
- 永远不要运行 `test/e2e`，它会往用户当前窗口打字。全量测试：`cd voice_capsule && flutter test $(ls -d test/*/ test/*.dart | grep -v e2e)`。
- 用户正在使用已安装的 Nextalk：不要结束它，不要占用它的 socket，不要改 `~/.config/nextalk` 和 `~/.local/share/nextalk`。

## Review Focus

1. 圆点放在屏幕底部（默认位置）：卡片向上展开，完整可见，结束后圆点回到原处（任务 4）。
2. 上一次的卡片还没收起就再次按键：新的录音从圆点开始，不出现旧文字，位置不漂移（任务 4）。
3. 展开期间拖动窗口：记住的是圆点对应的位置（任务 4）。
4. 很长的无空格英文、emoji：不溢出、不切坏字符（任务 3）。
5. 自定义目标语言名称很长：标签省略，不挤掉译文（任务 3）。

---

### Task 1: 状态数据与音量

**Files:**
- Create: `voice_capsule/lib/services/voice_level.dart`
- Modify: `voice_capsule/lib/state/capsule_state.dart`、`voice_capsule/lib/services/hotkey_controller.dart`（`_polish`）、`voice_capsule/lib/services/audio_inference_pipeline.dart`（`_processSingleChunk`，以及停止、取消、释放）
- Test: `voice_capsule/test/services/voice_level_test.dart`、`test/state/capsule_state_test.dart`、`test/services/hotkey_polish_session_test.dart`

**Interfaces:**
- Produces:
  - `class VoiceLevel { static final VoiceLevel instance; final ValueNotifier<double> value; void addChunk(Pointer<Float> buffer, int count); void reset(); static double levelFromRms(double rms); }`，值域 0–1。
  - `CapsuleStateData.polishing({required String original, String polished = '', String partial = '', PolishStage stage})`：`recognizedText` 始终是原话，新字段 `polished` 是已完成的润色结果，翻译阶段 `partial` 是译文。

- [ ] **Step 1: 写失败的测试**
  - `levelFromRms(0) == 0`；`levelFromRms(0.001) == 0`（安静环境）；`levelFromRms(0.05)` 在 0.4–0.8 之间；`levelFromRms(1) == 1`；单调不减。
  - `addChunk` 对全零数据得到 0；`reset()` 后为 0；`count` 为 0 时不变。
  - 翻译会话：收到翻译阶段 partial 时，状态的 `recognizedText` 是原话、`polished` 是润色结果、`polishPartial` 是译文。
- [ ] **Step 2: 运行并确认失败**
- [ ] **Step 3: 实现**。`levelFromRms` 用分贝映射：-50 dB 为 0，-10 dB 为 1，中间线性，再截断到 0–1。准备阶段（`micReady` 未完成）不更新音量。`polished` 要进 `copyWith`、`==`、`hashCode`。
- [ ] **Step 4: 运行测试并确认通过**
- [ ] **Step 5: 提交** `feat: 向界面提供音量并区分原话与润色结果`

### Task 2: 液态金属圆点

**Files:**
- Create: `voice_capsule/shaders/voice_orb.frag`、`voice_capsule/lib/ui/voice_orb.dart`
- Modify: `voice_capsule/pubspec.yaml`（`flutter: shaders:`）、`voice_capsule/lib/main.dart`（启动时预加载，不阻塞）
- Test: `voice_capsule/test/ui/voice_orb_test.dart`

**Interfaces:**
- Consumes: `VoiceLevel.instance.value`
- Produces:
  - `enum OrbPhase { preparing, recording, polishing, translating, success, warning, disabled }`
  - `OrbPhase? orbPhaseFor(CapsuleStateData data)`，idle 返回 null。
  - `class VoiceOrb extends StatefulWidget { const VoiceOrb({super.key, required this.phase, required this.size}); static Future<void> preload(); }`，`size` 是含光波的画布边长；圆点阶段 150，卡片内 75。

- [ ] **Step 1: 写失败的测试**
  - `orbPhaseFor`：`warmingUp` → preparing；`listening`、`processing` → recording；`polishing` 按阶段 → polishing / translating；`copiedToClipboard` → success；`audioNoDevice` → disabled；其他错误 → warning。
  - 着色器不可用时显示平面圆点，不抛异常。
  - preparing 切到 recording 时触发一次就绪光波；直接以 recording 创建时也触发一次。
  - 组件移除或 `TickerMode` 关闭后没有继续运行的 ticker。
  - `MediaQuery.disableAnimations` 为真时没有弹跳和光波。
- [ ] **Step 2: 运行并确认失败**
- [ ] **Step 3: 移植着色器**。只移植 B 分支、光波、向内聚拢的弧线和就绪光波；用 `FlutterFragCoord()`，注意 y 轴方向与 WebGL 相反；输出预乘 alpha。`size` 小于 100 时提高暗部亮度。
- [ ] **Step 4: 实现组件**。音量平滑、颜色过渡、就绪弹跳的参数取原型 `frame()`。平面圆点复用 `BreathingDot`。
- [ ] **Step 5: 渲染检查**。用 widget 测试或离屏工具把准备、就绪、说话、润色、翻译各渲染成一张 PNG，放到任务工作区，与原型对比。PNG 不入库。
- [ ] **Step 6: 运行测试并提交** `feat: 新增液态金属 3D 圆点`

### Task 3: 卡片

**Files:**
- Create: `voice_capsule/lib/ui/voice_card.dart`
- Modify: `voice_capsule/lib/services/language_service.dart`、`voice_capsule/lib/ui/settings/polish_settings_section.dart`（目标语言显示名提取为共用函数）
- Test: `voice_capsule/test/ui/voice_card_test.dart`

**Interfaces:**
- Consumes: `VoiceOrb`、`orbPhaseFor`、Task 1 的状态数据
- Produces:
  - `bool hasCardContent(CapsuleStateData data)`
  - `String translateTargetLabel(String target, {required bool isZh})`
  - `class VoicePanel extends StatelessWidget { const VoicePanel({super.key, required this.data, required this.translateTarget, this.actions, this.expandUpward = false}); final Widget? actions; }`：没有内容时只显示圆点，有内容时显示卡片。`expandUpward` 为真时卡片贴窗口底部。

- [ ] **Step 1: 写失败的测试**
  - `warmingUp`、空文本的 `listening` 和空文本的 `processing`：只有圆点，没有任何 `Text`。
  - 有文本的 `listening`：卡片、文本、“Esc 取消”，没有“原话”标签。
  - 只润色：有“原话”“润色”“Esc 用原话”，没有译文行；`partial` 为空时显示“正在润色…”。
  - 翻译：原话、润色（带勾）、译文三行同时存在；标签跟随目标语言；英文界面为 Original / Polished / Esc: use original。
  - 200 个汉字的当前内容：最多三行，最后一个字可见，第一个字不可见。
  - 300 个字符的无空格英文、末尾 emoji、20 字的自定义目标语言：没有溢出异常。
  - 错误：显示 `displayMessage`，`actions` 在卡片内并可点击；点击文字仍可复制错误信息。
  - 已复制：显示文本和“已复制到剪贴板，请粘贴”。
- [ ] **Step 2: 运行并确认失败**
- [ ] **Step 3: 实现**。样式和动画取原型的 `.card`、`.row`、`.done`、`.sheen`。圆点从居中移到卡片左侧时保持同一个 `VoiceOrb` 实例，动画不能重启。卡片可拖动，沿用 `DragToMoveArea`。
- [ ] **Step 4: 运行测试并提交** `feat: 新增统一的内容卡片`

### Task 4: 窗口展开与接入

**Files:**
- Modify: `voice_capsule/lib/constants/window_constants.dart`、`voice_capsule/lib/services/flutter_window_backend.dart`、`voice_capsule/lib/services/window_service.dart`、`voice_capsule/lib/app/nextalk_app.dart`、`voice_capsule/linux/runner/my_application.cc`
- Delete（确认没有其他使用者后）: `lib/ui/capsule_widget.dart`、`capsule_text_preview.dart`、`gradient_text_flow.dart`、`state_indicator.dart`、`cursor_blink.dart`、`pulse_indicator.dart`、`ripple_effect.dart` 及其测试
- Test: `test/constants/window_position_test.dart`、`test/services/flutter_window_backend_wiring_test.dart`、`test/app/nextalk_app_test.dart`

**Interfaces:**
- Consumes: `VoicePanel`、`hasCardContent`
- Produces:
  - 圆点窗口仍为 400×120，老用户保存的位置继续有效；`WindowConstants.cardWindowHeight = 280`。
  - `static ({Offset position, bool upward}) WindowConstants.cardPlacement(Offset dotPosition, List<Rect>? workAreas)`
  - `Future<bool> WindowService.expandCard()` 返回是否向上；`Future<void> WindowService.collapseCard()`
  - 方法通道 `nextalk/window` 新增 `setInputRegion`，参数 `{x, y, width, height}`，空参数表示恢复整窗。

- [ ] **Step 1: 写失败的测试**
  - `cardPlacement`：下方放得下时位置不变且 `upward` 为假；工作区底部时 y 减 160 且 `upward` 为真；副屏在负坐标时选对屏幕；上下都放不下时钳进工作区；`workAreas` 为空时位置不变且向下。
  - 展开后收起：大小和位置恢复，保存的坐标不变。
  - 展开期间用户拖动 (+30, +40)：保存的是圆点位置加 (30, 40)。
  - 展开未完成时隐藏再显示：最终是圆点大小，位置不漂移。
  - 多次文本更新只触发一次放大。
  - `hide()` 不等待收起完成；`show()` 等待未完成的收起。
  - 通道调用失败时不抛异常。
- [ ] **Step 2: 运行并确认失败**
- [ ] **Step 3: 实现窗口后端**。几何操作串行执行。记录展开位移，保存位置时扣除。先隐藏再收起，避免可见的缩小过程。
- [ ] **Step 4: 实现 `setInputRegion`**。用 `gtk_widget_input_shape_combine_region`，只覆盖圆点或卡片区域；设置窗口打开时恢复整窗。
- [ ] **Step 5: 接入 `nextalk_app.dart`**。`_buildCapsuleUI` 改用 `VoicePanel`，错误按钮放进 `actions`，`preventAutoHide` 的行为保持不变。DeepSeek 录音的“最长 120 秒”说明改放到设置页对应位置，因为圆点阶段没有文字。
- [ ] **Step 6: 更新旧测试**。只改与外观绑定的断言；流程断言不能删除或放宽。
- [ ] **Step 7: 全量测试、`flutter analyze lib`、`flutter build linux`，提交** `feat: 主界面改为圆点加卡片`

### Task 5: 性能、文档与安装包

**Files:**
- Modify: `docs/front-end-spec_zh.md`、`docs/front-end-spec.md`、`README.md`、`README_zh.md`、`docs/superpowers/specs/2026-12-06-llm-polish-manual-checklist.md`、设计文档

- [ ] **Step 1: 测性能**。在独立的虚拟显示（如 Xvfb）和独立的 `XDG_RUNTIME_DIR`、`XDG_CONFIG_HOME`、`XDG_DATA_HOME` 下运行，不碰用户的桌面和实例。记录圆点阶段和卡片阶段的 CPU 占用与单帧耗时，注明是软件渲染还是显卡渲染。单帧超过 8 ms 时减少光线步进次数或降到 30 帧。
- [ ] **Step 2: 更新文档**。前端规范换成新的外观、状态和尺寸；检查清单加入设计文档“验证”一节的实机项目；测得的数据写进设计文档。
- [ ] **Step 3: 全量测试**
- [ ] **Step 4: 提交** `docs: 更新圆点加卡片的界面说明`
- [ ] **Step 5: 构建 deb**：`./scripts/docker-build.sh --deb`，确认包内有 `voice_orb.frag` 资源和 `llama-server`。
