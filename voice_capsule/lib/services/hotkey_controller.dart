import 'dart:async';

import '../constants/settings_constants.dart';
import 'language_service.dart';
import 'asr/deepseek_asr_client.dart';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

import 'asr/asr_engine.dart';
import 'audio_inference_pipeline.dart';
import 'cancel_key_service.dart';
import 'punctuation_service.dart';
import 'settings_service.dart';
import 'tray_service.dart';
import 'window_service.dart';
import 'fcitx_client.dart';
import 'gnome_inject_client.dart';
import 'hotkey_service.dart';
import 'polish/polish_service.dart';
import '../state/capsule_state.dart';

/// 快捷键控制器状态
enum HotkeyState {
  idle, // 空闲 (窗口隐藏)
  recording, // 录音中 (窗口显示，红灯呼吸)
  submitting, // 提交中 (处理文本上屏)
}

/// 注入后端（三级注入链决策结果）
enum InjectBackend {
  fcitx, // fcitx5 socket 直接上屏
  gnome, // GNOME Shell 扩展 D-Bus 上屏 (Fedora/ibus 等无 fcitx5 环境)
  clipboard, // 剪贴板 fallback
}

/// 三级注入链决策：fcitx5 socket → GNOME 扩展 → 剪贴板
///
/// 纯逻辑函数，供单测覆盖 spec I/O 矩阵。探测按需短路：
/// - fcitx5 可用时不探测 GNOME（Debian 路径零回归）
/// - 空文本不探测 GNOME（不调用注入后端，走剪贴板路径直接收尾）
///
/// 注：剪贴板模式的组合语义（"任一直接注入后端可用即非剪贴板模式"）
/// 在此层体现；FcitxClient.isClipboardMode 保持只反映 fcitx5 自身状态。
Future<InjectBackend> decideInjectBackend({
  required String text,
  required Future<bool> Function() fcitxAvailable,
  required Future<bool> Function() gnomeAvailable,
}) async {
  if (await fcitxAvailable()) return InjectBackend.fcitx;
  if (text.isEmpty) return InjectBackend.clipboard;
  if (await gnomeAvailable()) return InjectBackend.gnome;
  return InjectBackend.clipboard;
}

/// 快捷键业务控制器 - Story 3-5 (重构版)
///
/// 协调快捷键事件与各服务的交互:
/// - CommandServer: 接收来自 Fcitx5 插件的快捷键命令
/// - HotkeyService: 加载配置并同步到 Fcitx5
/// - WindowService: 控制窗口显隐
/// - AudioInferencePipeline: 控制录音和识别
/// - FcitxClient: 提交文本
/// - CapsuleStateData: 更新 UI 状态
///
/// 状态机:
/// ```
/// [Idle] ──(RightAlt)──> [Recording] ──(RightAlt)──> [Submitting]
///   ^                          |                          |
///   |                          | (VAD 触发 / Esc 取消)     | (Esc 取消)
///   └──────────────────────────┴──────────────────────────┘
/// ```
class HotkeyController {
  HotkeyController._();
  static final HotkeyController instance = HotkeyController._();

  // === 依赖服务 ===
  AudioInferencePipeline? _pipeline;
  FcitxClient? _fcitxClient;
  GnomeInjectClient? _gnomeClient;
  Polisher? _polisher;
  StreamController<CapsuleStateData>? _stateController;

  // === 状态管理 ===
  HotkeyState _currentState = HotkeyState.idle;
  HotkeyState get _state => _currentState;
  set _state(HotkeyState state) {
    _currentState = state;
    if (state != HotkeyState.idle) return;
    _idleWait?.complete();
    _idleWait = null;
  }

  Completer<void>? _idleWait;
  StreamSubscription<EndpointEvent>? _endpointSubscription;
  StreamSubscription<String>? _resultSubscription;
  bool _isInitialized = false;

  /// 正在处理的按键，不为 null 时忽略新的按键。取消录音会放开它，
  /// 被取消的按键返回时据此不影响后来的按键
  Object? _keyOperation;

  /// 提交流程取消标志：用户按 Esc 放弃本次输入，文本直接丢弃，不保存、不上屏
  bool _submitCancelled = false;
  int _submissionId = 0;

  /// 这个会话已经按 Esc 作废，迟到的中断事件不能把文字带回来
  int? _discarded;

  /// 待开始的录音：记下它在等哪个会话结束，那个会话被取代后自动失效
  int? _pendingStart;

  /// 这个会话的流水线已经启动，之前没有声音可以提交
  int? _started;

  /// 这个会话已经开始上屏，Esc 只为待开始的录音捕获
  int? _committing;

  /// 这个会话的文字已经上屏
  int? _committed;

  /// 当前录音由按住说话开始，松开就是停止；否则用切换键停止
  bool _heldToTalk = false;

  /// 中断后正在上传的会话，以及期间按下的切换键 (只记第一次)
  int? _uploading;
  SubmitMode? _stopMode;

  /// 说话键还按着 (收到 show，还没收到 hide)
  bool _talkKeyHeld = false;

  /// 识别失败时说话键还按着：松开它不关掉错误
  bool _keepErrorOnRelease = false;
  Timer? _cloudLimitTimer;
  Future<void>? _cancelOperation;

  /// 还没返回的流水线启动；被取消时包括随后的释放
  Future<void>? _pipelineStart;

  /// 提示到时自动消失，任何新状态都会取消它
  Timer? _noticeTimer;

  /// 最近一次发给界面的状态
  CapsuleStateData _lastState = CapsuleStateData.idle();

  /// 设置窗口正在关闭，以及在等它关完的按键，见 [_waitForConfiguration]
  bool _configurationClosing = false;
  Completer<bool>? _configurationWait;

  bool _configurationOpen = false;
  bool get configurationOpen => _configurationOpen;
  set configurationOpen(bool open) {
    _configurationOpen = open;
    if (open) dropPendingStart();
    // 设置窗口和提示共用一个窗口，不能被提示的计时隐藏
    if (open) _noticeTimer?.cancel();
  }

  /// 设置窗口占用时，由界面层解释阻止录音的原因。
  Future<void> Function()? onRecordingBlocked;

  /// 最近一次预览文本 (处理中状态继续显示，避免胶囊文字突然清空)
  String _lastPreviewText = '';

  /// 预览补标点节流 (上屏仍完整补标点)
  final _previewPunctuation = PreviewPunctuationThrottle();

  /// 重建托盘菜单 (测试可替换；调用时才取 TrayService 单例)
  @visibleForTesting
  Future<void> Function() rebuildTrayMenu =
      () => TrayService.instance.rebuildMenu();

  /// Story 3-7: 保存提交失败的文本 (AC15: 文本保护)
  String? _lastRecognizedText;

  /// 这段文字来自中断的录音：上屏失败后留在卡片里，重试成功仍要提示可能不完整
  bool _textIncomplete = false;

  /// 正在复制卡片里的文字；关闭或重试提交后不再等它的结果
  Future<void>? _copying;

  /// 在等这次复制结果的按键，完成值是能不能开始录音，见 [_waitForCopy]
  Completer<bool>? _copyWait;

  /// 润色会话的取消令牌：从进入润色到上屏结束一直存在，
  /// 期间 Esc / 任意快捷键只取消润色 (上屏原文)，不丢弃文本、不开始新录音
  PolishCancel? _polishCancel;

  /// 最近一次上屏或留在卡片里的原文 (经过规则后处理，未经过润色)，只保存在内存中
  String? _lastOriginalText;

  /// 润色回退为原文时回调 (用户取消除外)；在本次上屏结束后调用，避免抢焦点
  void Function(PolishOutcome outcome)? onPolishFallback;

  /// 待上屏结束后通知的润色回退结果
  PolishOutcome? _pendingPolishFallback;

  /// 当前状态
  HotkeyState get state => _state;

  /// 等到没有录音，也没有提交
  Future<void> whenIdle() async {
    while (_state != HotkeyState.idle) {
      await (_idleWait ??= Completer<void>()).future;
      // 让正在等上屏结束的按键先开始录音
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// 是否已初始化
  bool get isInitialized => _isInitialized;

  /// Story 3-7: 获取保存的文本 (用于复制/重试)
  String? get preservedText => _lastRecognizedText;

  /// 最近一次上屏或留在卡片里的原文 (未经过润色)
  String? get lastOriginalText => _lastOriginalText;

  // ===== 公开的控制方法 (供 CommandServer 调用) =====

  /// 切换录音状态 (模拟快捷键按下)
  ///
  /// 供 Fcitx5 插件通过 CommandServer 触发
  /// [mode] 结束录音时按的键决定处理方式 (普通 / 润色 / 翻译)
  Future<void> toggle({SubmitMode mode = SubmitMode.plain}) async {
    await _onHotkeyPressed(mode: mode);
  }

  /// 显示窗口并开始录音；正在提交时等它结束再开始，不打断它
  Future<void> show() async {
    _talkKeyHeld = true;
    if (_cancelOperation != null && !await _waitForCancel()) return;
    // 润色中：取消润色、上屏原文，不打断提交、不开始新录音
    if (_cancelPolish()) return;
    if (_configurationClosing && !await _waitForConfiguration()) return;
    if (_copying != null && !await _waitForCopy()) return;
    if (configurationOpen) {
      await onRecordingBlocked?.call();
      return;
    }
    // ignore: avoid_print
    print('[HotkeyController] show() 调用，当前状态: $_state');

    if (_state == HotkeyState.idle) {
      await _startRecording(heldToTalk: true);
    } else if (_state == HotkeyState.submitting) {
      // 由 _endSubmission 开始。只记下来，不在这里等，避免和提交互相等待
      _pendingStart = _submissionId;
      // 等待期间 Esc 也要能取消
      CancelKeyService.instance.arm();
    }
  }

  /// 取消还没完成时按了键：等它完成再开始，返回能不能开始
  ///
  /// 期间松开说话键、按 Esc 或打开设置都会放弃，见 [dropPendingStart]。
  Future<bool> _waitForCancel() async {
    final session = _submissionId;
    if (_pendingStart == session) return false;
    _pendingStart = session;
    // 上一次的 Esc 已经归还，再按一次要能放弃这次开始
    CancelKeyService.instance.arm();
    await _cancelOperation;
    if (_pendingStart != session) return false;
    _pendingStart = null;
    return true;
  }

  /// 归还 Esc；有待开始的录音时仍要能用它放弃
  void _disarmUnlessPending() {
    if (_pendingStart != _submissionId) CancelKeyService.instance.disarm();
  }

  /// 设置窗口正在关闭时按了键：等它关完，返回能不能开始
  Future<bool> _waitForConfiguration() {
    if (_configurationWait != null) return Future.value(false);
    CancelKeyService.instance.arm();
    return (_configurationWait = Completer<bool>()).future;
  }

  void _endConfigurationWait({required bool start}) {
    final wait = _configurationWait;
    if (wait == null) return;
    _configurationWait = null;
    CancelKeyService.instance.disarm();
    wait.complete(start);
  }

  /// 复制卡片里的文字时按了键：等结果再开始录音，返回能不能开始
  ///
  /// 复制失败时文字要留在卡片里，不能被新录音盖掉。期间 Esc、松开说话键、打开设置、
  /// 关闭卡片或重试提交都会立即放弃这次开始，之后的按键不受影响。
  Future<bool> _waitForCopy() {
    if (_copyWait != null) return Future.value(false);
    // 卡片没有焦点，等待期间 Esc 也要能取消
    CancelKeyService.instance.arm();
    return (_copyWait = Completer<bool>()).future;
  }

  void _endCopyWait({required bool start}) {
    final wait = _copyWait;
    if (wait == null) return;
    _copyWait = null;
    CancelKeyService.instance.disarm();
    wait.complete(start);
  }

  /// 不再等正在进行的复制：它的结果作废，等它的按键也放弃
  void _abandonCopy() {
    if (_copying != null) _submissionId++;
    _copying = null;
    _endCopyWait(start: false);
  }

  /// 放弃待开始的录音，正在提交的文字不受影响 (打开设置、退出应用时调用)
  void dropPendingStart() {
    _endCopyWait(start: false);
    _endConfigurationWait(start: false);
    final pending = _pendingStart;
    _pendingStart = null;
    if (pending == null || pending != _submissionId) return;
    if (pending == _committing) {
      _returnEsc();
    } else if (_cancelOperation != null) {
      CancelKeyService.instance.disarm();
    }
  }

  /// 隐藏窗口
  Future<void> hide() async {
    // ignore: avoid_print
    print('[HotkeyController] hide() 调用，当前状态: $_state');

    // 按住说话时松开了按键：还没开始的录音不再开始
    dropPendingStart();
    _talkKeyHeld = false;
    final keepError = _keepErrorOnRelease;
    _keepErrorOnRelease = false;

    // 初始化向导模式下，不响应快捷键隐藏
    if (WindowService.instance.isInInitWizardMode) {
      // ignore: avoid_print
      print('[HotkeyController] 初始化向导模式，忽略 hide');
      return;
    }

    // 阻止自动隐藏模式下（如显示错误操作按钮时），不响应快捷键隐藏
    if (WindowService.instance.preventAutoHide) {
      // ignore: avoid_print
      print('[HotkeyController] preventAutoHide 模式，忽略 hide');
      return;
    }

    if (_state == HotkeyState.recording) {
      await _stopAndSubmit();
    } else if (_state == HotkeyState.submitting) {
      // 正在提交中，等待完成后隐藏
      // ignore: avoid_print
      print('[HotkeyController] 正在提交中，忽略 hide');
    } else {
      // 按着说话键时出的错，用户还没来得及看，到时自己消失
      if (keepError) return;
      // idle 状态，直接隐藏窗口
      if (WindowService.instance.isVisible) await _hideAndBecomeIdle();
    }
  }

  /// 取消当前语音输入 (Esc)
  ///
  /// - 录音中：立即隐藏胶囊、停止录音并丢弃识别结果，不上屏
  /// - 提交中：在上屏前拦截，丢弃文本
  /// - 空闲但胶囊仍显示 (错误提示/剪贴板提示)：关闭胶囊
  Future<void> cancel() async {
    dropPendingStart();
    if (_cancelOperation != null) return _cancelOperation!;
    final pending = _cancelCurrent();
    _cancelOperation = pending;
    try {
      await pending;
    } finally {
      _cancelOperation = null;
    }
  }

  Future<void> _cancelCurrent() async {
    // 润色中按 Esc：只取消润色，最终上屏原文 (不丢弃文本)
    if (_cancelPolish()) return;
    _cloudLimitTimer?.cancel();
    if (configurationOpen) return;
    if (_pipeline?.isCloud == true && _state == HotkeyState.submitting) {
      final id = _discarded = ++_submissionId;
      _keyOperation = null;
      _submitCancelled = true;
      await _pipeline?.cancel();
      if (id != _submissionId) return;
      _disarmUnlessPending();
      await _hideAndBecomeIdle();
      return;
    }
    // ignore: avoid_print
    print('[HotkeyController] cancel() 调用，当前状态: $_state');

    if (WindowService.instance.isInInitWizardMode) return;

    switch (_state) {
      case HotkeyState.recording:
        final cancelledSession = _discarded = ++_submissionId;
        // 流水线可能还在启动，不能让它挡住之后的按键
        _keyOperation = null;
        CancelKeyService.instance.disarm();
        // 先置为 submitting，挡住取消过程中到达的快捷键
        _state = HotkeyState.submitting;
        _lastPreviewText = '';
        // 先隐藏窗口给出即时反馈，再慢慢释放麦克风
        await _hideWindow();
        if (cancelledSession != _submissionId) return;
        _updateState(CapsuleStateData.idle());
        await _pipeline?.cancel();
        if (cancelledSession != _submissionId) return;
        // 取消期间用户可能已经开始了新的录音，不能覆盖它
        if (_state == HotkeyState.submitting) {
          _state = HotkeyState.idle;
        }
        TrayService.instance.updateStatus(TrayStatus.normal);
        // ignore: avoid_print
        print('[HotkeyController] 🚫 已取消本次录音');
        break;
      case HotkeyState.submitting:
        _submitCancelled = true;
        _discarded = _submissionId;
        // 麦克风没有反应时，作废不用等到时限
        _pipeline?.abandonStop();
        break;
      case HotkeyState.idle:
        // 正在复制：失败时文字要留在卡片里，成功后提示自己消失
        if (_copying != null) return;
        if (WindowService.instance.isVisible) {
          await dismissError();
        }
        break;
    }
  }

  /// Story 3-7: 重试提交保存的文本 (AC15)
  /// SCP-002: 同样支持剪贴板模式
  Future<void> retrySubmit() async {
    final text = _lastRecognizedText;
    if (text == null || text.isEmpty || _state != HotkeyState.idle) return;
    // 正在打开设置：现在提交会上屏到设置窗口，关闭后卡片会回来
    if (configurationOpen) return;

    _abandonCopy();
    final submission = ++_submissionId;
    _committing = submission;
    _state = HotkeyState.submitting;
    _submitCancelled = false;
    _updateState(CapsuleStateData.processing());
    try {
      await _commit(text, submission);
      _noticeIncomplete(submission);
    } finally {
      _endSubmission(submission);
    }
  }

  /// 复制保存的文本，在卡片里提示；失败时文本和按钮仍留在屏幕上
  Future<void> copyPreservedText() async {
    final text = _lastRecognizedText;
    if (text == null || text.isEmpty || _state != HotkeyState.idle) return;
    if (_copying != null) return;
    final session = ++_submissionId;
    // 现在起切换键不再上屏这段文字，说明也不再显示
    if (_lastState.toggleCommits) {
      _updateState(_lastState.copyWith(toggleCommits: false));
    }
    final copying = _copyToClipboardWithPrompt(text, session: session);
    _copying = copying;
    try {
      await copying;
    } finally {
      if (identical(_copying, copying)) {
        _copying = null;
        _endCopyWait(start: _lastState.state != CapsuleState.error);
      }
    }
  }

  /// Story 3-7: 放弃保存的文本并隐藏窗口
  Future<void> discardPreservedText() => dismissError();

  /// Story 3-7: 清除错误状态并隐藏窗口
  Future<void> dismissError() async {
    _lastRecognizedText = null;
    // 隐藏完成之前按的切换键要开始新录音，还没返回的复制也不能把卡片带回来
    _lastState = _lastState.copyWith(toggleCommits: false);
    _abandonCopy();
    await _hideAndBecomeIdle();
  }

  /// 关闭设置窗口：[close] 进行期间的按键在关完之后生效，先让没有处理的文字回来
  Future<void> closeConfiguration(Future<void> Function() close) async {
    _configurationClosing = true;
    try {
      await close();
    } finally {
      _configurationClosing = false;
      // 没有关成，设置还占着窗口
      if (configurationOpen) _endConfigurationWait(start: false);
    }
    await restoreAfterConfiguration();
  }

  /// 设置窗口关闭后，把还没处理的文字带回屏幕，不自动提交
  ///
  /// 没有文字的错误不再显示：原因可能已在设置里解决，下次按键会重新检查。
  /// 关闭期间按过键时，文字没有回来才开始录音。
  Future<void> restoreAfterConfiguration() async {
    final notice = _lastState;
    if (_state != HotkeyState.idle || notice.state != CapsuleState.error) {
      _endConfigurationWait(start: _state == HotkeyState.idle);
      return;
    }
    final text = notice.preservedText ?? '';
    if (text.isEmpty || text != _lastRecognizedText) {
      // 不等隐藏完成：期间又按的键会先开始，等待的按键再执行就成了停止
      final dismissed = dismissError();
      _endConfigurationWait(start: true);
      return dismissed;
    }
    _endConfigurationWait(start: false);
    // 先发状态再显示：显示期间按键开始的新录音不会被旧卡片覆盖
    _updateState(notice);
    // 在设置里切换识别引擎会把托盘恢复正常
    TrayService.instance.updateStatus(TrayStatus.warning);
    await _showWindow();
  }

  /// Story 3-7: 重试录音 (AC10: 错误状态下的恢复操作)
  /// 保持窗口显示，重新尝试开始录音
  Future<void> retryRecording() async {
    if (_copying != null && !await _waitForCopy()) return;
    _lastRecognizedText = null;
    _state = HotkeyState.idle;
    // 恢复托盘图标为正常状态
    TrayService.instance.updateStatus(TrayStatus.normal);

    // 重新开始录音流程，按键方式不变
    await _startRecording(heldToTalk: _heldToTalk);
  }

  /// 初始化控制器
  ///
  /// 必须在所有依赖服务初始化后调用。
  /// [pipeline] 音频推理流水线 (已初始化模型)
  /// [fcitxClient] Fcitx5 客户端
  /// [stateController] 胶囊状态控制器 (用于更新 UI)
  Future<void> initialize({
    required AudioInferencePipeline pipeline,
    required FcitxClient fcitxClient,
    required StreamController<CapsuleStateData> stateController,
    GnomeInjectClient? gnomeInjectClient,
    Polisher? polisher,
  }) async {
    if (_isInitialized) return;

    // 润色器为 null 时润色键/翻译键按普通方式处理
    _polisher = polisher;

    _pipeline = pipeline;
    _fcitxClient = fcitxClient;
    // GNOME 扩展注入后端（三级注入链第二级）；缺省内部创建，懒连接
    _gnomeClient = gnomeInjectClient ?? GnomeInjectClient();
    _stateController = stateController;

    // 注册快捷键回调
    HotkeyService.instance.onHotkeyPressed = _onHotkeyPressed;

    // 监听 VAD 端点事件 (自动提交)
    _endpointSubscription = _pipeline!.endpointStream.listen(_onEndpoint);

    // 监听识别结果 (更新 UI)
    _resultSubscription = _pipeline!.resultStream.listen(_onRecognitionResult);

    _isInitialized = true;

    // ignore: avoid_print
    print('[HotkeyController] ✅ 控制器初始化完成');
  }

  /// 快捷键按下处理 (核心状态机)
  ///
  /// AC1: 按下 Right Alt 键时主窗口瞬间出现
  /// AC2: 按下 Right Alt 键时自动开始录音
  /// AC3: 正在录音时再次按下 Right Alt 立即停止录音
  Future<void> _onHotkeyPressed({SubmitMode mode = SubmitMode.plain}) async {
    if (_cancelOperation != null && !await _waitForCancel()) return;
    // 润色中按任意模式的快捷键：等同 Esc，取消润色、上屏原文
    // (须在 _keyOperation 之前判断：润色期间上一次按键仍在处理中)
    if (_cancelPolish()) return;
    if (_configurationClosing && !await _waitForConfiguration()) return;
    if (configurationOpen) {
      await onRecordingBlocked?.call();
      return;
    }
    // 防止快速按键导致的竞态条件
    if (_keyOperation != null) {
      // ignore: avoid_print
      print('[HotkeyController] ⏳ 忽略按键，上一操作正在进行中');
      return;
    }

    final operation = _keyOperation = Object();

    try {
      // ignore: avoid_print
      print('[HotkeyController] 快捷键按下，当前状态: $_state');

      switch (_state) {
        case HotkeyState.idle:
          _talkKeyHeld = false;
          if (_copying != null && !await _waitForCopy()) break;
          if (_lastState.toggleCommits) {
            try {
              await _submitKept(mode);
            } finally {
              if (identical(_keyOperation, operation)) _endPolish();
            }
            break;
          }
          await _startRecording();
          // 只有用润色键/翻译键开始录音时才预启动润色模型
          final polisher = _polisher;
          if (mode != SubmitMode.plain &&
              polisher != null &&
              identical(_keyOperation, operation) &&
              _state == HotkeyState.recording) {
            unawaited(polisher.prewarm().catchError((Object _) {}));
          }
          break;
        case HotkeyState.recording:
          try {
            await _stopAndSubmit(mode: mode);
          } finally {
            if (identical(_keyOperation, operation)) _endPolish();
          }
          break;
        case HotkeyState.submitting:
          // 正在提交中，忽略按键；中断后的上传还没有人按过停止，记下来
          if (_uploading == _submissionId && !_heldToTalk) _stopMode ??= mode;
          break;
      }
    } finally {
      if (identical(_keyOperation, operation)) _keyOperation = null;
    }
  }

  /// 开始录音 (Idle -> Recording)
  ///
  /// AC1: 窗口瞬间出现
  /// AC2: 自动开始录音
  Future<void> _startRecording({bool heldToTalk = false}) async {
    await _cancelOperation;
    if (configurationOpen) {
      CancelKeyService.instance.disarm();
      await onRecordingBlocked?.call();
      return;
    }
    if (SettingsService.instance.actualEngineType == EngineType.deepseek &&
        !SettingsService.instance.hasDeepSeekConfig) {
      // 等待取消时已经捕获，没有开始就归还
      CancelKeyService.instance.disarm();
      TrayService.instance.onShowDeepSeekSettings?.call();
      return;
    }
    final session = ++_submissionId;
    _heldToTalk = heldToTalk;
    _textIncomplete = false;
    _cloudLimitTimer?.cancel();
    _state = HotkeyState.recording;
    _submitCancelled = false;
    _lastPreviewText = '';
    _previewPunctuation.reset();

    // 1. 先显示"麦克风准备中"：麦克风从挂起恢复的前 ~1s 输出不可用，
    //    等流水线确认稳定后再切到"正在聆听"，引导用户在可用时开口
    _updateState(CapsuleStateData.warmingUp());

    // 以下每次等待期间都可能已被取消，或又开始了新的录音
    bool abandoned() =>
        session != _submissionId || _state != HotkeyState.recording;

    // 2. 显示窗口 (AC1: 瞬间出现)
    final shown = WindowService.instance.show();

    // 录音期间允许 Esc 取消 (由 Fcitx5 插件 / GNOME 扩展代为捕获)。
    // 映射和启动都可能很慢，不等它们；显示请求已经发出，也不推迟圆点。
    // 没有录成时由取消、停止或出错的分支放开
    CancelKeyService.instance.arm();
    try {
      await shown;
    } catch (_) {
      // 窗口出不来时不能悄悄录音
      if (!abandoned()) {
        CancelKeyService.instance.disarm();
        _becomeIdle();
      }
      rethrow;
    }
    if (abandoned()) return;

    // 3. 启动录音流水线 (AC2)；上一次启动被取消后可能还没返回，两次不能重叠
    if (_pipelineStart != null) {
      await _pipelineStart;
      if (abandoned()) return;
    }
    final error = await _startPipeline(session, abandoned);
    if (error == null) return;

    if (error != PipelineError.none) {
      // 录音启动失败，显示错误
      _handleError(error);
      return;
    }
    _started = session;

    if (_pipeline!.isCloud) {
      _cloudLimitTimer = Timer(const Duration(seconds: 120), () {
        if (_state == HotkeyState.recording) _stopAndSubmit();
      });
    }

    // 麦克风稳定后切到"正在聆听" (不阻塞; 热麦克风时通常已就绪)
    _switchToListeningWhenMicReady(session);

    // ignore: avoid_print
    print('[HotkeyController] 🎤 开始录音');
  }

  /// 启动流水线，抛异常也算启动失败；期间录音已被取消时立即释放麦克风，返回 null
  ///
  /// 等第一块声音时录音可能已经提交 (会话没有变)，那也返回 null，但不能取消它。
  Future<PipelineError?> _startPipeline(
      int session, bool Function() abandoned) async {
    final done = Completer<void>();
    _pipelineStart = done.future;
    try {
      final error = await _pipeline!.start();
      if (!abandoned()) return error;
      if (error == PipelineError.none && session != _submissionId) {
        await _pipeline!.cancel();
      }
      return null;
    } catch (e) {
      // ignore: avoid_print
      print('[HotkeyController] ❌ 启动录音异常: ${e.runtimeType}');
      return abandoned() ? null : PipelineError.recognizerFailed;
    } finally {
      _pipelineStart = null;
      done.complete();
    }
  }

  Future<void> _switchToListeningWhenMicReady(int submissionId) async {
    await _pipeline!.micReady;
    // 期间已停止/取消/开启了新一次录音，或已有识别文本 (已切到聆听态) 则不处理
    if (_state != HotkeyState.recording ||
        submissionId != _submissionId ||
        _lastPreviewText.isNotEmpty) {
      return;
    }
    _updateState(CapsuleStateData.listening());
  }

  /// 停止录音并提交 (Recording -> Submitting -> Idle)
  ///
  /// AC3: 立即停止录音
  /// AC4: 提交文本到活动窗口
  /// AC5: 提交后主窗口瞬间隐藏
  ///
  /// SCP-002: 剪贴板模式时保持窗口显示，复制完成后显示提示
  Future<void> _stopAndSubmit({SubmitMode mode = SubmitMode.plain}) async {
    final submission = _submissionId;
    // 麦克风还没打开，没有声音可以提交。和 Esc 一样放弃，
    // 否则还没返回的启动会挡住之后的按键
    if (_started != submission && !_pipeline!.isRunning) return cancel();
    try {
      await _recognizeAndCommit(mode, submission);
    } finally {
      _endSubmission(submission);
    }
  }

  /// 提交有了结果之后：放开 Esc，开始等待中的录音
  ///
  /// 错误要先让用户看到，出错后不开始。不等待新录音：调用方还占着 _keyOperation。
  void _endSubmission(int submission) {
    if (submission != _submissionId) return;
    CancelKeyService.instance.disarm();
    final pending = _pendingStart == submission;
    _pendingStart = null;
    if (!pending || _lastState.state == CapsuleState.error) return;
    unawaited(_startRecording(heldToTalk: true).catchError((Object e) {
      // ignore: avoid_print
      print('[HotkeyController] ❌ 等待后开始录音失败: ${e.runtimeType}');
    }));
  }

  Future<void> _recognizeAndCommit(SubmitMode mode, int submission) async {
    _cloudLimitTimer?.cancel();
    _state = HotkeyState.submitting;
    _submitCancelled = false;

    // 1. 更新 UI 状态为处理中 (保留已识别文本，避免胶囊文字突然清空)
    _updateState(CapsuleStateData.processing(text: _lastPreviewText));

    // 2. 停止录音，获取最终文本 (AC3)
    // 注意：pipeline.stop() 会等待所有处理中的数据完成
    final rawText = await _stopPipeline(submission);
    if (rawText == null) return;
    _textIncomplete = _pipeline!.isTextIncomplete;
    final finalText = _postProcess(rawText);
    _lastPreviewText = '';

    // ignore: avoid_print
    print('[HotkeyController] 📝 最终文本: ${finalText.length} 字 (原始: ${rawText.length} 字)');

    await _deliver(finalText, mode, submission);
  }

  /// 上屏中断时保住的文字：这次按键是那段录音的停止键
  Future<void> _submitKept(SubmitMode mode) async {
    final text = _lastRecognizedText ?? '';
    final submission = ++_submissionId;
    _state = HotkeyState.submitting;
    _submitCancelled = false;
    // 润色期间要能用 Esc 取消；普通键直接上屏，不捕获
    final plain = mode == SubmitMode.plain;
    _updateState(CapsuleStateData.processing(text: text)
        .copyWith(escReturned: plain));
    if (!plain) CancelKeyService.instance.arm();
    try {
      await _deliver(text, mode, submission);
    } finally {
      _endSubmission(submission);
    }
  }

  /// 按 [mode] 处理识别结果并上屏
  Future<void> _deliver(
      String finalText, SubmitMode mode, int submission) async {
    // 润色/翻译 (仅由润色键或翻译键结束时)；期间保持 Esc 捕获，任何非成功都上屏原文
    var commitText = finalText;
    final polisher = _polisher;
    if (mode != SubmitMode.plain &&
        polisher != null &&
        finalText.isNotEmpty) {
      commitText = await _polish(polisher, finalText, mode, submission);
      if (submission != _submissionId) return;
    }

    // 即将上屏，把 Esc 还给应用；有待开始的录音时仍要能取消
    _committing = submission;
    if (_pendingStart != submission) _returnEsc();

    // 记住本次上屏的原文 (供托盘"复制上一次原文")
    _rememberOriginal(finalText);

    await _commit(commitText, submission);
    _noticeIncomplete(submission);
  }

  /// 上屏期间把 Esc 还给应用，还在屏幕上的卡片不再提示按它
  void _returnEsc() {
    CancelKeyService.instance.disarm();
    // 窗口已经隐藏时不再发旧文字，否则下次显示会闪出来
    if (WindowService.instance.showRequested &&
        _lastState.recognizedText.isNotEmpty &&
        !_lastState.escReturned) {
      _updateState(_lastState.copyWith(escReturned: true));
    }
  }

  /// 没有文字时保留上一次的
  void _rememberOriginal(String text) {
    if (text.isEmpty) return;
    final hadOriginal = _lastOriginalText?.isNotEmpty ?? false;
    _lastOriginalText = text;
    // 菜单项只在第一次有原文时从禁用变为可用，之后点击时才读取文本，无需每次重建
    if (!hadOriginal) {
      unawaited(rebuildTrayMenu().catchError((Object e) {
        // ignore: avoid_print
        print('[HotkeyController] ⚠️ 重建托盘菜单失败: $e');
      }));
    }
  }

  /// 停止流水线，返回识别结果；已取消、已被取代或出错时处理好，返回 null
  Future<String?> _stopPipeline(int submission) async {
    Object? error;
    var text = '';
    try {
      text = await _pipeline!.stop();
    } catch (e) {
      error = e;
    }
    if (submission != _submissionId) return null;
    // 用户在收尾期间按了 Esc：丢弃文本 (收尾期间 Esc 仍保持捕获)
    if (await _finishIfCancelled() || submission != _submissionId) return null;
    if (error == null) return text;
    _handleStopError(error);
    return null;
  }

  /// 录音中断过，文字已经交出：提示可能不完整，到时自己消失
  ///
  /// 等待中的录音和上屏错误比它重要。
  void _noticeIncomplete(int submission) {
    if (submission != _submissionId || !_textIncomplete || configurationOpen) {
      return;
    }
    final copied = _lastState.state == CapsuleState.copiedToClipboard;
    if (_pendingStart == submission || (!copied && _committed != submission)) {
      return;
    }
    // 先发状态再显示：显示期间按键开始的新录音不会被提示覆盖
    _updateState(CapsuleStateData.error(CapsuleErrorType.textIncomplete,
        message: copied
            ? LanguageService.instance.tr('notice_text_incomplete_copied')
            : null));
    _keepErrorOnRelease = _talkKeyHeld;
    TrayService.instance.updateStatus(TrayStatus.warning);
    if (!copied) unawaited(_showWindow());
  }

  /// 把文本交给可用的后端 (停止录音后和用户重试时共用)
  ///
  /// 最终状态由得出结果的分支写：失败和“已复制”的提示要留在屏幕上，
  /// 调用方返回后不能再写。Fcitx5 可能已经收到文本才报告失败，这里绝不自动重发。
  Future<void> _commit(String text, int submission) async {
    // 4. SCP-002: 三级注入链决策 (fcitx5 → GNOME 扩展 → 剪贴板)
    final backend = await decideInjectBackend(
      text: text,
      fcitxAvailable: _fcitxClient!.isAvailable,
      gnomeAvailable: _gnomeClient!.isAvailable,
    );

    if (submission != _submissionId) return;
    if (await _finishIfCancelled()) return;
    if (backend != InjectBackend.fcitx) {
      // GNOME 扩展或剪贴板模式
      // ignore: avoid_print
      print('[HotkeyController] Fcitx5 不可用，注入后端: $backend');
      await _submitViaGnomeOrClipboard(text, backend, session: submission);
      return;
    }

    // 5. Fcitx5 模式：先隐藏窗口 (Wayland 焦点修复)
    // 在 Wayland 下，必须先隐藏窗口让原应用恢复焦点，
    // 否则 Fcitx5 的 commitString 无法生效
    await _hideWindow();

    // 6. 等待焦点恢复 (关键！)
    await Future.delayed(const Duration(milliseconds: 100));

    // 7. 等待焦点期间可能按了 Esc
    if (submission != _submissionId) return;
    if (await _finishIfCancelled()) return;

    // 8. 提交文本到 Fcitx5 (AC4)
    await _submitTextToFcitx(text, session: submission);
  }

  /// 润色中时取消润色 (最终上屏原文)，返回 true 表示本次操作已被处理
  bool _cancelPolish() {
    final token = _polishCancel;
    if (token == null || _state != HotkeyState.submitting) return false;
    // ignore: avoid_print
    print('[HotkeyController] 🚫 取消润色，上屏原文');
    token.cancel();
    return true;
  }

  /// 润色/翻译原文；取消、失败、超时或结果无效时一律返回原文
  ///
  /// 与取消令牌赛跑：取消后立即返回原文，润色器迟到的结果和 partial 一律忽略。
  Future<String> _polish(Polisher polisher, String original, SubmitMode mode,
      int submission) async {
    final token = PolishCancel();
    _polishCancel = token;
    _updateState(CapsuleStateData.polishing(original: original));
    var polished = '';
    PolishOutcome outcome;
    try {
      outcome = await Future.any([
        polisher.run(original, mode, cancel: token,
            onPartial: (stage, partial) {
          if (token.isCancelled || submission != _submissionId) return;
          if (stage == PolishStage.polishing) polished = partial;
          // 翻译阶段：原话不变，润色结果单独携带，partial 是译文
          _updateState(CapsuleStateData.polishing(
            original: original,
            polished: stage == PolishStage.translating ? polished : '',
            partial: partial,
            stage: stage,
          ));
        }),
        token.whenCancelled.then((_) => PolishOutcome(
            text: original, usedOriginal: true, reason: 'cancelled')),
      ]);
    } catch (e) {
      // ignore: avoid_print
      print('[HotkeyController] ⚠️ 润色异常，使用原文: ${e.runtimeType}');
      outcome =
          PolishOutcome(text: original, usedOriginal: true, reason: 'error');
    }
    if (token.isCancelled) return original;
    if (!outcome.usedOriginal && outcome.text.trim().isEmpty) {
      outcome = PolishOutcome(
          text: original, usedOriginal: true, reason: 'rejected_empty');
    }
    if (outcome.usedOriginal) {
      // ignore: avoid_print
      print('[HotkeyController] ⚠️ 润色回退原文: ${outcome.reason}');
      if (outcome.reason != 'cancelled') _pendingPolishFallback = outcome;
      return original;
    }
    return outcome.text;
  }

  /// 提交结束：润色的取消令牌保留到这时
  void _endPolish() {
    _polishCancel = null;
    _notifyPolishFallback();
  }

  /// 上屏结束后通知润色回退 (如 main.dart 在 model_missing 时提示并下载模型)
  void _notifyPolishFallback() {
    final outcome = _pendingPolishFallback;
    _pendingPolishFallback = null;
    if (outcome == null) return;
    try {
      onPolishFallback?.call(outcome);
    } catch (e) {
      // ignore: avoid_print
      print('[HotkeyController] ⚠️ onPolishFallback 异常: ${e.runtimeType}');
    }
  }

  /// GNOME 扩展或剪贴板提交 (fcitx5 不可用时的二级注入链)
  ///
  /// GNOME 路径复用 fcitx5 的"隐藏窗口 → 等待焦点恢复 → 取消检查"流程
  /// （焦点不在目标应用时 Main.inputMethod.commit 无效）；
  /// 任何失败恢复窗口并走剪贴板 fallback，保证文本不丢失。
  /// 剪贴板模式与现状一致：保持窗口显示，直接复制。
  Future<void> _submitViaGnomeOrClipboard(String text, InjectBackend backend,
      {int? session}) async {
    final submission = session ?? _submissionId;
    if (submission != _submissionId) return;
    if (backend != InjectBackend.gnome) {
      // 剪贴板模式：保持窗口显示，直接复制（空文本在其内部直接收尾）
      await _copyToClipboardWithPrompt(text, session: submission);
      return;
    }

    // GNOME 模式：先隐藏窗口，等待焦点恢复 (与 fcitx5 路径一致)
    await _hideWindow();
    await Future.delayed(const Duration(milliseconds: 100));

    // 焦点等待期间可能按了 Esc
    if (submission != _submissionId) return;
    if (await _finishIfCancelled()) return;

    final committed = await _gnomeClient!.commitText(text);
    if (submission != _submissionId) return;
    if (committed) {
      // ignore: avoid_print
      print('[HotkeyController] ✅ 文本已通过 GNOME 扩展提交');
      _onCommitted();
      return;
    }
    if (await _finishIfCancelled()) return;

    // 失败：恢复窗口，走剪贴板 fallback (文本不丢失)
    // ignore: avoid_print
    print('[HotkeyController] ❌ GNOME 扩展提交失败，降级剪贴板');
    await _showWindow();
    if (submission != _submissionId) return;
    if (await _finishIfCancelled()) return;
    await _copyToClipboardWithPrompt(text, session: submission);
  }

  /// 收尾识别失败：已经识别出的文字留在卡片里，由用户决定是否上屏
  void _handleStopError(Object error) {
    // ignore: avoid_print
    print('[HotkeyController] ❌ 收尾识别失败: ${error.runtimeType}');
    final lang = LanguageService.instance;
    var text = _lastPreviewText;
    if (error is RecordingFailedException && error.text.isNotEmpty) {
      text = _postProcess(error.text);
    }
    _lastPreviewText = '';
    _state = HotkeyState.idle;
    if (error is DeepSeekException) {
      // 云端在上传之前没有文字
      _updateState(CapsuleStateData.error(CapsuleErrorType.unknown,
          message: error.message(lang.isZh)));
    } else if (text.isNotEmpty) {
      _lastRecognizedText = text;
      // 按键开始新录音会盖掉卡片，之后仍能从托盘取回
      _rememberOriginal(text);
      _textIncomplete = error is RecordingFailedException ||
          error is MicrophoneStalledException;
      // 这个类型的卡片有复制、重试提交和放弃
      _updateState(CapsuleStateData.error(CapsuleErrorType.socketError,
          message: lang.tr('error_recognition_text_kept'),
          preservedText: text,
          toggleCommits: !_heldToTalk && _textIncomplete));
    } else if (error is MicrophoneStalledException) {
      _updateState(CapsuleStateData.error(CapsuleErrorType.audioInitFailed));
    } else {
      _updateState(CapsuleStateData.error(CapsuleErrorType.unknown,
          message: lang.tr('error_recognition')));
    }
    _keepErrorOnRelease = _talkKeyHeld;
    TrayService.instance.updateStatus(error is MicrophoneStalledException
        ? TrayStatus.error
        : TrayStatus.warning);
  }

  /// 若用户在提交流程中按了 Esc，则丢弃文本并回到 idle，返回 true
  Future<bool> _finishIfCancelled() async {
    if (!_submitCancelled) return false;
    _submitCancelled = false;
    _disarmUnlessPending();
    // ignore: avoid_print
    print('[HotkeyController] 🚫 提交已被用户取消');
    await _hideAndBecomeIdle();
    return true;
  }

  /// 识别文本后处理 (自动纠错)，失败时退回原文，绝不丢字。
  /// [preview] 为 true 时补标点经节流 (最多每 300ms 跑一次模型)
  String _postProcess(String text, {bool preview = false}) {
    try {
      final settings = SettingsService.instance;
      final punctuator = PunctuationService.current;
      final isZipformer = settings.actualEngineType == EngineType.zipformer;
      String punctuate(String raw) => applyPunctuation(raw,
          punctuator: punctuator,
          enabled: settings.autoPunctuation,
          isZipformer: isZipformer);
      final throttled = preview &&
          isZipformer &&
          settings.autoPunctuation &&
          punctuator != null;
      final punctuated = throttled
          ? _previewPunctuation.apply(text, punctuate)
          : punctuate(text);
      return settings.textPostProcessor.process(punctuated);
    } catch (e) {
      // ignore: avoid_print
      print('[HotkeyController] ⚠️ 文本后处理失败，使用原文: ${e.runtimeType}');
      return text;
    }
  }

  /// 没有错误地结束，之前的警告也不再有效
  void _becomeIdle() {
    _state = HotkeyState.idle;
    TrayService.instance.updateStatus(TrayStatus.normal);
    _updateState(CapsuleStateData.idle());
  }

  /// 窗口显示或隐藏失败时，上屏、复制和状态都要照常完成
  Future<void> _showWindow() => _ignoreWindowError(WindowService.instance.show);
  Future<void> _hideWindow() => _ignoreWindowError(WindowService.instance.hide);

  /// 窗口和剪贴板的平台调用都很快，一直不返回时不能卡住提交
  static const _platformTimeout = Duration(seconds: 2);

  Future<void> _ignoreWindowError(Future<void> Function() operation) async {
    try {
      await operation().timeout(_platformTimeout);
    } catch (e) {
      // ignore: avoid_print
      print('[HotkeyController] ⚠️ 窗口操作失败: ${e.runtimeType}');
    }
  }

  /// 隐藏窗口并回到空闲；隐藏期间已开始新会话时，状态归新会话所有
  Future<void> _hideAndBecomeIdle() async {
    final session = _submissionId;
    // 打开设置后窗口归设置所有，不能隐藏
    if (!configurationOpen) await _hideWindow();
    if (session == _submissionId) _becomeIdle();
  }

  void _onCommitted() {
    _committed = _submissionId;
    _lastRecognizedText = null;
    _becomeIdle();
  }

  /// 提交文本到 Fcitx5 (仅用于 Fcitx5 可用时)
  /// Story 3-7: 增强错误处理，保护提交失败的文本 (AC15)
  Future<void> _submitTextToFcitx(String text, {int? session}) async {
    final submission = session ?? _submissionId;
    if (submission != _submissionId) return;
    if (text.isEmpty) {
      _becomeIdle();
      return;
    }

    try {
      final sent = await _fcitxClient!.sendText(text,
          isCancelled: () => submission != _submissionId || _submitCancelled);
      if (submission != _submissionId) return;
      if (!sent) {
        // 连接期间按了 Esc，文字没有发出
        await _finishIfCancelled();
        return;
      }
      // ignore: avoid_print
      print('[HotkeyController] ✅ 文本已提交');
      _onCommitted();
    } on FcitxError catch (e) {
      if (submission != _submissionId) return;
      // 连接失败时先尝试 GNOME 扩展，再降级剪贴板 (三级注入链)
      if (e == FcitxError.connectionFailed ||
          e == FcitxError.reconnectFailed ||
          e == FcitxError.socketNotFound) {
        if (await _finishIfCancelled()) return;
        // 此时窗口已隐藏、焦点已回到目标应用，可直接尝试 GNOME 提交
        final available = await _gnomeClient!.isAvailable();
        if (submission != _submissionId) return;
        if (await _finishIfCancelled()) return;
        final committed = available && await _gnomeClient!.commitText(text);
        if (submission != _submissionId) return;
        if (committed) {
          // ignore: avoid_print
          print('[HotkeyController] ✅ 文本已通过 GNOME 扩展提交 (fcitx5 fallback)');
          _onCommitted();
          return;
        }
        if (await _finishIfCancelled()) return;
        // 重新显示窗口（已隐藏），使用剪贴板模式
        await _showWindow();
        if (submission != _submissionId) return;
        if (await _finishIfCancelled()) return;
        await _copyToClipboardWithPrompt(text, session: submission);
        return;
      }

      // 其他错误：保存文本，显示错误
      _lastRecognizedText = text;
      // ignore: avoid_print
      print('[HotkeyController] ❌ 文本提交失败 (FcitxError): $e');
      // 重新显示窗口显示错误
      await _showWindow();
      if (submission != _submissionId) return;
      _updateState(CapsuleStateData.error(
        CapsuleErrorType.socketError,
        fcitxError: e,
        preservedText: text,
      ));
      // 更新托盘图标为警告状态
      TrayService.instance.updateStatus(TrayStatus.warning);
      // 不自动隐藏，等待用户操作 (AC15)
      _state = HotkeyState.idle; // 允许用户重新触发
    } catch (e) {
      if (submission != _submissionId) return;
      // 其他异常：重新显示窗口，使用剪贴板 fallback
      await _showWindow();
      if (submission != _submissionId) return;
      if (await _finishIfCancelled()) return;
      await _copyToClipboardWithPrompt(text, session: submission);
    }
  }

  /// SCP-002: 剪贴板模式 - 保持窗口显示，复制文本并显示提示
  /// 此方法在窗口**保持显示**的状态下调用，不需要重新显示窗口
  Future<void> _copyToClipboardWithPrompt(String text, {int? session}) async {
    final submission = session ?? _submissionId;
    if (submission != _submissionId) return;
    if (text.isEmpty) {
      // 没有文本，直接隐藏窗口
      await _hideAndBecomeIdle();
      return;
    }

    try {
      await Clipboard.setData(ClipboardData(text: text))
          .timeout(_platformTimeout);
      if (submission != _submissionId) return;
      _lastRecognizedText = null; // 成功复制后清空
      TrayService.instance.updateStatus(TrayStatus.normal);

      // ignore: avoid_print
      print('[HotkeyController] 📋 文本已复制到剪贴板: ${text.length} 字');

      // 窗口保持显示，更新状态显示提示，到时自动隐藏 (见 _noticeDuration)
      _state = HotkeyState.idle;
      _updateState(CapsuleStateData.copiedToClipboard(text: text));
    } catch (e) {
      if (submission != _submissionId) return;
      // 剪贴板也失败，保存文本显示错误
      _lastRecognizedText = text;
      // ignore: avoid_print
      print('[HotkeyController] ❌ 复制到剪贴板失败: ${e.runtimeType}');
      _updateState(CapsuleStateData.error(
        CapsuleErrorType.socketError,
        preservedText: text,
      ));
      TrayService.instance.updateStatus(TrayStatus.warning);
      _state = HotkeyState.idle;
    }
  }

  /// VAD 端点事件处理
  /// PTT 模式：VAD 端点只作为视觉反馈，不触发自动提交
  /// Story 3-7: 增强设备丢失处理 (AC13)
  void _onEndpoint(EndpointEvent event) {
    // ignore: avoid_print
    print('[HotkeyController] 🔔 VAD 端点: isVad=${event.isVadTriggered}, '
        'text=${event.finalText.length} 字, duration=${event.durationMs}ms, '
        'deviceLost=${event.isDeviceLost}, stalled=${event.isStalled}');

    if (event.isDeviceLost || event.isStalled || event.isFailed) {
      _onInterrupted(event);
      return;
    }

    // PTT 模式：VAD 端点不触发自动提交
    // 只在用户释放按键时（hide 命令）才提交
    // VAD 端点仅用于内部状态跟踪，不改变录音状态
  }

  /// 录音途中断开、没有反应或出错，流水线已经停止采集。文字留在卡片里，不自动上屏
  void _onInterrupted(EndpointEvent event) {
    // 取消从隐藏窗口开始，流水线随后才停，期间仍可能中断
    if (_state == HotkeyState.idle || _discarded == _submissionId) return;
    if (event.isUploadPending) {
      // 已经在停止时，由停止的一方上传
      if (_state == HotkeyState.recording) unawaited(_uploadInterrupted(event));
      return;
    }
    // 断开时可能正在收尾：文字已经在这里，之后返回的空结果不能清掉卡片
    if (_state != HotkeyState.recording && !event.isDeviceLost) return;
    _submissionId++;
    _cloudLimitTimer?.cancel();
    CancelKeyService.instance.disarm();
    _keepInterrupted(event, event.finalText);
  }

  /// 云端录音中断：上传已经录下的声音。期间和普通上传一样，Esc 丢弃，失败显示原因
  Future<void> _uploadInterrupted(EndpointEvent event) async {
    final submission = _submissionId;
    _cloudLimitTimer?.cancel();
    _state = HotkeyState.submitting;
    _submitCancelled = false;
    _updateState(CapsuleStateData.processing());
    _uploading = submission;
    _stopMode = null;
    try {
      final rawText = await _stopPipeline(submission);
      if (rawText == null) return;
      _uploading = null;
      final mode = _stopMode;
      final text = mode == null ? '' : _postProcess(rawText);
      if (mode == null || text.isEmpty) {
        _keepInterrupted(event, rawText);
      } else {
        _textIncomplete = true;
        await _deliver(text, mode, submission);
      }
    } finally {
      _endSubmission(submission);
      if (submission == _submissionId) _endPolish();
    }
  }

  /// Story 3-7 AC13: 显示中断的原因和保住的文字，等用户处理
  void _keepInterrupted(EndpointEvent event, String rawText) {
    if (event.isFailed) {
      _handleStopError(RecordingFailedException(rawText));
      return;
    }
    final text = _postProcess(rawText);
    if (event.isStalled && text.isEmpty) {
      _handleStopError(const MicrophoneStalledException());
      return;
    }
    _lastPreviewText = '';
    _lastRecognizedText = text;
    _rememberOriginal(text);
    _textIncomplete = true;
    _state = HotkeyState.idle; // 允许用户重新触发
    _updateState(CapsuleStateData.error(
      CapsuleErrorType.audioDeviceLost,
      message: event.isStalled
          ? LanguageService.instance.tr('error_mic_stalled_text_kept')
          : null,
      preservedText: text.isNotEmpty ? text : null,
      toggleCommits: text.isNotEmpty && !_heldToTalk,
    ));
    TrayService.instance.updateStatus(TrayStatus.warning);

    // ignore: avoid_print
    print('[HotkeyController] 🔌 录音中断，已保存文本: ${text.length} 字');
  }

  /// 识别结果处理 (更新 UI 文本)
  void _onRecognitionResult(String text) {
    if (_state == HotkeyState.recording) {
      // 预览与上屏走同一个后处理器，所见即所得
      _lastPreviewText = _postProcess(text, preview: true);
      _updateState(CapsuleStateData.listening(text: _lastPreviewText));
    }
  }

  /// 错误处理
  /// Story 3-7 AC9/AC10: 显示具体错误原因，提供可操作的恢复按钮
  /// Story 3-7: 处理录音错误
  /// Story 3-8: 移除硬编码错误消息，使用 CapsuleStateData.displayMessage 的国际化翻译
  void _handleError(PipelineError error) {
    final (errorType, errorMessage) = switch (error) {
      PipelineError.audioInitFailed => (
          CapsuleErrorType.audioInitFailed,
          null, // 使用 LanguageService 国际化
        ),
      PipelineError.deviceUnavailable => (
          CapsuleErrorType.audioNoDevice,
          null, // 使用 LanguageService 国际化
        ),
      PipelineError.modelNotReady => (
          CapsuleErrorType.modelNotFound,
          null, // 使用 LanguageService 国际化
        ),
      PipelineError.recognizerFailed => _getDetailedASRError(),
      PipelineError.none => (null, null),
    };

    CancelKeyService.instance.disarm();

    if (errorType != null) {
      // Story 3-7 AC10: 错误状态保持显示，等待用户操作
      // 设置为 idle 状态允许用户重新触发快捷键或点击操作按钮
      _state = HotkeyState.idle;
      _updateState(CapsuleStateData.error(errorType, message: errorMessage));
      // 更新托盘图标为错误状态
      TrayService.instance.updateStatus(TrayStatus.error);
      // 不自动隐藏，由用户通过 dismissError() 或操作按钮关闭
    } else {
      // 无错误类型时直接重置
      _state = HotkeyState.idle;
    }
  }

  /// Story 3-7: 获取详细的 ASR 错误信息 (AC9)
  /// Story 3-8: 移除硬编码消息，使用 CapsuleStateData.displayMessage 的国际化翻译
  /// Story 2-7: 重构为使用 ASRError (ASR 引擎抽象层统一错误类型)
  (CapsuleErrorType, String?) _getDetailedASRError() {
    final asrError = _pipeline?.lastASRError ?? ASRError.none;

    return switch (asrError) {
      ASRError.libraryLoadFailed => (
          CapsuleErrorType.modelLoadFailed,
          null, // 使用 LanguageService 国际化
        ),
      ASRError.modelNotFound => (
          CapsuleErrorType.modelNotFound,
          null, // 使用 LanguageService 国际化
        ),
      ASRError.modelFileMissing => (
          CapsuleErrorType.modelIncomplete,
          null, // 使用 LanguageService 国际化
        ),
      ASRError.recognizerCreateFailed => (
          CapsuleErrorType.modelLoadFailed,
          null, // 使用 LanguageService 国际化
        ),
      ASRError.streamCreateFailed => (
          CapsuleErrorType.modelLoadFailed,
          null, // 使用 LanguageService 国际化
        ),
      ASRError.notInitialized => (
          CapsuleErrorType.modelLoadFailed,
          null, // 使用 LanguageService 国际化
        ),
      ASRError.vadInitFailed => (
          CapsuleErrorType.modelIncomplete, // VAD 模型缺失，需要下载
          null, // 使用 LanguageService 国际化
        ),
      ASRError.invalidConfig => (
          CapsuleErrorType.modelLoadFailed,
          null, // 使用 LanguageService 国际化
        ),
      ASRError.none => (
          CapsuleErrorType.modelLoadFailed,
          null, // 使用 LanguageService 国际化
        ),
    };
  }

  /// 提示停留多久后自动消失；null 表示不自动消失
  static Duration? _noticeDuration(CapsuleStateData data) {
    if (data.state == CapsuleState.copiedToClipboard) {
      return const Duration(seconds: 2);
    }
    if (data.state == CapsuleState.error && !data.hasErrorActions) {
      return const Duration(seconds: 8);
    }
    return null;
  }

  /// 更新 UI 状态
  void _updateState(CapsuleStateData stateData) {
    _lastState = stateData;
    _keepErrorOnRelease = false;
    _noticeTimer?.cancel();
    final duration = configurationOpen ? null : _noticeDuration(stateData);
    if (duration != null) _noticeTimer = Timer(duration, dismissError);
    if (_stateController != null && !_stateController!.isClosed) {
      _stateController!.add(stateData);
    }
  }

  /// 释放资源
  Future<void> dispose() async {
    _cloudLimitTimer?.cancel();
    _noticeTimer?.cancel();
    _submissionId++;
    await _endpointSubscription?.cancel();
    await _resultSubscription?.cancel();
    await _gnomeClient?.dispose();
    _gnomeClient = null;
    HotkeyService.instance.onHotkeyPressed = null;
    CancelKeyService.instance.disarm();
    _isInitialized = false;
    _keyOperation = null;
    _lastState = CapsuleStateData.idle();
    _abandonCopy();
    _endConfigurationWait(start: false);
    _configurationClosing = false;
    _pendingStart = null;
    _talkKeyHeld = false;
    _submitCancelled = false;
    _polishCancel?.cancel();
    _polishCancel = null;
    _pendingPolishFallback = null;
    _polisher = null;
    _lastOriginalText = null;
    _lastRecognizedText = null;
    // 正在退出，等待空闲的不用再继续
    _idleWait = null;
    _state = HotkeyState.idle;
  }
}
