import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import '../constants/settings_constants.dart';
import '../constants/window_constants.dart';
import '../l10n/app_localizations.dart';
import '../services/audio_capture.dart';
import '../services/hotkey_controller.dart';
import '../services/language_service.dart';
import '../services/model_manager.dart';
import '../services/settings_service.dart';
import '../services/tray_service.dart';
import '../services/update_service.dart';
import '../services/window_service.dart';
import '../state/capsule_state.dart';
import '../ui/settings/settings_window.dart';
import '../ui/error_action_widget.dart';
import '../ui/voice_card.dart';
import '../ui/voice_orb.dart';

/// Nextalk 应用根组件
/// Story 3-6: 完整业务流串联
/// Story 3-7: 错误状态操作按钮集成 + 初始化向导路由
/// Story 3-9: 启动时音频设备错误提示 (AC16, AC17)
///
/// 订阅状态流并更新 UI，窗口随内容在圆点和卡片之间切换。
/// 模型或麦克风不可用时，启动后打开设置窗口。
class NextalkApp extends StatefulWidget {
  const NextalkApp({
    super.key,
    required this.stateController,
    required this.modelManager,
    this.audioDeviceError,
    this.audioDeviceName,
    this.audioErrorDetail,
  });

  /// 状态控制器 (由 main.dart 注入)
  final StreamController<CapsuleStateData> stateController;

  /// 模型管理器 (由 main.dart 注入)
  final ModelManager modelManager;

  /// Story 3-9: 音频设备错误 (AC16)
  final AudioCaptureError? audioDeviceError;

  /// Story 3-9: 配置的音频设备名称 (AC16)
  final String? audioDeviceName;

  /// Story 3-9: 详细错误信息 (AC16)
  final String? audioErrorDetail;

  @override
  State<NextalkApp> createState() => _NextalkAppState();
}

class _NextalkAppState extends State<NextalkApp> {
  StreamSubscription<CapsuleStateData>? _stateSubscription;

  // 初始状态使用 listening，便于开发调试
  // 生产环境中窗口启动时隐藏，首次显示时 HotkeyController 会先发送 warmingUp 状态
  CapsuleStateData _data = CapsuleStateData.listening();

  /// 最近一次没有内容的状态，窗口放大完成之前继续显示它
  late CapsuleStateData _dotData = _data;

  /// 正在显示带操作按钮的错误
  bool _errorActions = false;

  /// 本次显示期间已经要求放大窗口
  bool _cardRequested = false;

  /// 放大操作已返回，展开方向已确定
  bool _cardPlaced = false;

  /// 放大后的窗口已经画过一帧圆点
  bool _cardSized = false;

  /// 不再等窗口变大，直接显示卡片
  bool _cardOverdue = false;
  Timer? _cardTimer;

  /// 启动后在隐藏的窗口里预画的内容，提前编译显卡管线并加载中文字体
  CapsuleStateData? _prewarmData;

  /// 预画时窗口里要编译的一条；null 时只编译卡片的图层
  Rect? _prewarmBand;

  bool _settingsOpen = false;
  bool _settingsBusy = false;
  bool _recordingHint = false;
  int _recordingHintRevision = 0;
  bool _presentingRecordingHint = false;
  bool _initialGeneral = false;
  bool _windowTransition = false;
  EngineType? _initialEngine;
  int _settingsGeneration = 0;
  Timer? _updateNoticeTimer;
  String? _notifiedVersion;
  String? _trayUpdateVersion;

  void _onUpdateChanged() {
    final updater = UpdateService.instance;
    final release = updater.release;
    final trayVersion =
        '${release?.version}:${updater.phase == UpdatePhase.installed}';
    if (_trayUpdateVersion != trayVersion) {
      _trayUpdateVersion = trayVersion;
      unawaited(TrayService.instance.rebuildMenu());
    }
    if (release == null ||
        release.version == _notifiedVersion ||
        updater.phase != UpdatePhase.available) {
      _updateNoticeTimer?.cancel();
      _updateNoticeTimer = null;
      return;
    }
    _updateNoticeTimer ??=
        Timer.periodic(const Duration(seconds: 5), (_) async {
      if (!mounted ||
          HotkeyController.instance.state != HotkeyState.idle ||
          _windowTransition) {
        return;
      }
      _updateNoticeTimer?.cancel();
      _updateNoticeTimer = null;
      _notifiedVersion = release.version;
      final zh = LanguageService.instance.isZh;
      try {
        // 不抢焦点；系统通知不可用时仍保留托盘和设置页提示。
        await Process.run('notify-send', [
          '--app-name=Nextalk',
          'Nextalk',
          zh
              ? '发现新版本 ${release.version}，请打开设置查看并升级。'
              : 'Version ${release.version} is available. Open Settings to update.'
        ]);
      } catch (_) {/* 桌面可能未安装 libnotify */}
    });
  }

  @override
  void initState() {
    super.initState();
    UpdateService.instance.addListener(_onUpdateChanged);
    TrayService.instance.onShowModelSelection = () => _openSettings();
    TrayService.instance.onShowSettings = () => _openSettings(general: true);
    TrayService.instance.onShowDeepSeekSettings =
        () => _openSettings(engine: EngineType.deepseek);
    TrayService.instance.onShowInitWizard =
        (engine) => _showInitWizard(targetEngine: engine);
    final window = WindowService.instance;
    window.onConfigurationClose = _closeSettings;
    _stateSubscription = widget.stateController.stream.listen(_onState);
    window.contentVisible.addListener(_onVisibilityChanged);
    window.cardUpward.addListener(_rebuild);
    window.onHidden = _drawHiddenFrame;
    if (!window.contentVisible.value) unawaited(_prewarm());
    HotkeyController.instance.onRecordingBlocked = _explainRecordingBlocked;
    final settings = SettingsService.instance;
    // 没有选过引擎的用户，已装的模型能用就不打扰
    final engine = settings.savedEngineType ?? settings.actualEngineType;
    if (!widget.modelManager.isEngineReady(engine) ||
        (widget.audioDeviceError != null &&
            widget.audioDeviceError != AudioCaptureError.none)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _openSettings());
    }
  }

  @override
  void dispose() {
    UpdateService.instance.removeListener(_onUpdateChanged);
    _updateNoticeTimer?.cancel();
    TrayService.instance.onShowModelSelection = null;
    TrayService.instance.onShowSettings = null;
    TrayService.instance.onShowInitWizard = null;
    TrayService.instance.onShowDeepSeekSettings = null;
    final window = WindowService.instance;
    window.onConfigurationClose = null;
    window.contentVisible.removeListener(_onVisibilityChanged);
    window.cardUpward.removeListener(_rebuild);
    window.onHidden = null;
    _stateSubscription?.cancel();
    _cardTimer?.cancel();
    HotkeyController.instance.configurationOpen = false;
    HotkeyController.instance.onRecordingBlocked = null;
    super.dispose();
  }

  void _rebuild() => setState(() {});

  void _onState(CapsuleStateData data) {
    setState(() {
      _data = data;
      if (!hasCardContent(data)) _dotData = data;
    });
    _updateAutoHide();
    _requestCard();
  }

  void _onVisibilityChanged() {
    if (WindowService.instance.contentVisible.value) {
      _rebuild();
      // 隐藏期间收到的状态可能已有内容。此刻 show() 还没把映射排进几何队列，
      // 等到微任务再要求放大，否则放大会排在映射前面而落空
      scheduleMicrotask(_requestCard);
    } else {
      setState(() {
        // 有的路径先 show() 再发新状态，不能闪出上一次的内容；
        // 隐藏期间又按了键时，_data 已经是新状态，要留着
        if (!WindowService.instance.showRequested) {
          _data = CapsuleStateData.idle();
        }
        _resetCard();
      });
    }
  }

  void _resetCard() {
    _cardTimer?.cancel();
    _cardTimer = null;
    _cardRequested = false;
    _cardPlaced = false;
    _cardSized = false;
    _cardOverdue = false;
    _dotData = hasCardContent(_data) ? CapsuleStateData.idle() : _data;
  }

  /// 出现内容时放大窗口，每次显示只放大一次；识别和上屏都不等它
  Future<void> _requestCard() async {
    final window = WindowService.instance;
    if (!mounted ||
        _cardRequested ||
        !window.contentVisible.value ||
        !hasCardContent(_data) ||
        _settingsOpen ||
        _windowTransition) {
      return;
    }
    _cardRequested = true;
    // 放大迟迟不完成也要显示内容，错误按钮不能一直不出现
    final timer = _showCardAfter(const Duration(milliseconds: 800));
    await window.expandCard();
    // 计时器已换掉：期间隐藏过或已经超时
    if (!mounted || !identical(timer, _cardTimer)) return;
    timer.cancel();
    setState(() => _cardPlaced = true);
    if (MediaQueryData.fromView(View.of(context)).size.height <
        WindowConstants.cardWindowHeight) {
      // 新尺寸通常随后一两帧就到；窗口管理器不给这么高时不再等
      _showCardAfter(const Duration(milliseconds: 150));
    }
  }

  Timer _showCardAfter(Duration delay) =>
      _cardTimer = Timer(delay, () => setState(() => _cardOverdue = true));

  /// 按键出现就让路；设置打开时画不到圆点和卡片
  bool get _canPrewarm =>
      mounted && !WindowService.instance.contentVisible.value && !_settingsOpen;

  /// 在录音中才做的话，加载字体会卡住界面线程，编译管线会推迟圆点和卡片
  Future<void> _prewarm() async {
    await VoiceOrb.preload();
    const window = WindowConstants.defaultWindowSize;
    // 先画圆点，再画变成卡片的几帧。一次全部编译要占住绘制线程
    // 约 0.4 秒，期间按键看不到圆点，所以先只编译图层，再编译直接画到窗口的部分：
    // 圆点一次，卡片逐条
    await _prewarmFrames(null, 8);
    await _prewarmFrames(Offset.zero & window, 1);
    const bandHeight = 15.0;
    for (var y = 0.0; y < window.height; y += bandHeight) {
      if (!_canPrewarm) break;
      await _prewarmFrames(Rect.fromLTWH(0, y, window.width, bandHeight), 4);
      // 放开绘制线程，这时按键不用等完所有的条
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    if (!mounted) return;
    setState(() => _prewarmData = null);
    if (!WindowService.instance.contentVisible.value) await _drawHiddenFrame();
  }

  /// 从圆点开始重新画 [count] 帧，第二帧起是正在展开的卡片
  Future<void> _prewarmFrames(Rect? band, int count) async {
    for (var i = 0; i < count && _canPrewarm; i++) {
      setState(() {
        _prewarmBand = band;
        _prewarmData =
            CapsuleStateData.listening(text: i == 0 ? '' : '语音输入 Nextalk');
      });
      await _drawHiddenFrame();
    }
  }

  /// 窗口隐藏时框架不再出帧，强制画一帧并等它完成
  Future<void> _drawHiddenFrame() async {
    final binding = WidgetsBinding.instance;
    final frame = binding.endOfFrame;
    binding.scheduleForcedFrame();
    await frame;
  }

  Future<void> _explainRecordingBlocked() async {
    if (!mounted || !_settingsOpen) return;
    setState(() {
      _recordingHint = true;
      _recordingHintRevision++;
    });
    if (_windowTransition || _presentingRecordingHint) return;
    _presentingRecordingHint = true;
    try {
      // 保留当前页面及未保存草稿，重复快捷键只更新同一条提示。
      await _prepareHiddenFrame();
      await WindowService.instance.presentConfigurationAttention();
    } finally {
      _presentingRecordingHint = false;
    }
  }

  Future<void> _openSettings({EngineType? engine, bool general = false}) async {
    if (!mounted || _windowTransition) return;
    if (_settingsOpen) {
      if (!_settingsBusy) {
        setState(() {
          _initialEngine = engine;
          _initialGeneral = general;
          _settingsGeneration++;
        });
        await _prepareHiddenFrame();
      }
      await WindowService.instance.show();
      return;
    }
    // 正在提交时不打开，但也不再接着录音
    HotkeyController.instance.dropPendingStart();
    if (HotkeyController.instance.state != HotkeyState.idle) return;
    _windowTransition = true;
    HotkeyController.instance.configurationOpen = true;
    final window = WindowService.instance;
    window.preventAutoHide = true;
    try {
      await window.hide();
      await window.setConfigurationMode(true);
      if (!mounted) return;
      setState(() {
        _settingsOpen = true;
        _recordingHint = false;
        _initialEngine = engine;
        _initialGeneral = general;
        _settingsGeneration++;
      });
      // 内容和最终几何均准备好后只映射一次窗口。
      await _prepareHiddenFrame();
      await window.show();
    } finally {
      _windowTransition = false;
    }
  }

  /// 在隐藏的窗口里先完成布局再显示，避免旧内容闪现。
  /// 只等 endOfFrame 会死锁：它请求的是普通帧，窗口隐藏时框架不出。
  /// 这里用 warm-up frame，[_drawHiddenFrame] 用强制帧，两者都不受此限制。
  Future<void> _prepareHiddenFrame() async {
    final binding = WidgetsBinding.instance;
    final frame = binding.endOfFrame;
    binding.scheduleWarmUpFrame();
    await frame;
  }

  Future<void> _closeSettings() async {
    if (!mounted || _windowTransition || _settingsBusy) return;
    _windowTransition = true;
    await HotkeyController.instance.closeConfiguration(_hideSettings);
  }

  Future<void> _hideSettings() async {
    final window = WindowService.instance;
    try {
      await window.hide();
      await windowManager.unmaximize();
      await window.setConfigurationMode(false);
      await window.resetToNormalSize();
      if (mounted) {
        setState(() {
          _settingsOpen = false;
          _errorActions = false;
          _data = CapsuleStateData.idle();
          _resetCard();
        });
      }
      await _prepareHiddenFrame();
      window.preventAutoHide = false;
      HotkeyController.instance.configurationOpen = false;
    } finally {
      _windowTransition = false;
    }
  }

  void _showInitWizard({EngineType? targetEngine}) {
    _openSettings(engine: targetEngine);
  }

  /// Story 3-9: 根据错误类型获取本地化的错误原因描述
  String _getAudioErrorReason(AudioCaptureError error, LanguageService lang) {
    return switch (error) {
      AudioCaptureError.initializationFailed =>
        lang.isZh ? 'PortAudio 初始化失败' : 'PortAudio initialization failed',
      AudioCaptureError.noInputDevice =>
        lang.isZh ? '未检测到音频输入设备' : 'No audio input device detected',
      AudioCaptureError.deviceUnavailable =>
        lang.isZh ? '设备不可用' : 'Device unavailable',
      AudioCaptureError.streamOpenFailed => lang.isZh
          ? '无法打开音频流 (设备可能被其他应用占用)'
          : 'Failed to open audio stream (device may be in use by another app)',
      AudioCaptureError.streamStartFailed =>
        lang.isZh ? '无法启动音频流' : 'Failed to start audio stream',
      AudioCaptureError.readFailed =>
        lang.isZh ? '音频读取失败' : 'Audio read failed',
      AudioCaptureError.none => '',
    };
  }

  @override
  Widget build(BuildContext context) {
    // Story 3-8: 使用 ValueListenableBuilder 响应 Locale 变化 (Task 5.1)
    return ValueListenableBuilder<Locale>(
      valueListenable: LanguageService.instance.localeNotifier,
      builder: (context, locale, _) {
        return MaterialApp(
          debugShowCheckedModeBanner: false,
          title: 'Nextalk Voice Capsule',
          // Story 3-8: 国际化配置
          locale: locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: _singleFont(ThemeData.dark()).copyWith(
            colorScheme: ColorScheme.fromSeed(
                seedColor: const Color(0xFFEF5350),
                brightness: Brightness.dark),
            scaffoldBackgroundColor: Colors.transparent,
          ),
          home: Scaffold(
            backgroundColor:
                _settingsOpen ? const Color(0xFF1A1A1A) : Colors.transparent,
            // Story 3-7: 根据初始化状态路由 UI
            body: _settingsOpen
                ? SettingsWindow(
                    key: ValueKey(_settingsGeneration),
                    modelManager: widget.modelManager,
                    initialEngine: _initialEngine,
                    initialGeneral: _initialGeneral,
                    onBusyChanged: (busy) => _settingsBusy = busy,
                    recordingRequested: _recordingHint,
                    recordingHintRevision: _recordingHintRevision,
                    onDismissRecordingHint: () =>
                        setState(() => _recordingHint = false),
                    notice: widget.audioDeviceError != null &&
                            widget.audioDeviceError != AudioCaptureError.none
                        ? _getAudioErrorReason(
                            widget.audioDeviceError!, LanguageService.instance)
                        : null,
                    onClose: _closeSettings)
                : _buildCapsuleUI(),
          ),
        );
      },
    );
  }

  /// 只用一种字体，原因见 [WindowService.uiFontFamily]
  ThemeData _singleFont(ThemeData theme) {
    final family = WindowService.instance.uiFontFamily;
    if (family == null) return theme;
    TextTheme apply(TextTheme text) =>
        text.apply(fontFamily: family, fontFamilyFallback: const []);
    return theme.copyWith(
        textTheme: apply(theme.textTheme),
        primaryTextTheme: apply(theme.primaryTextTheme));
  }

  /// 构建语音窗口：没有内容时是圆点，有内容时是卡片
  Widget _buildCapsuleUI() {
    final window = WindowService.instance;
    if (!window.contentVisible.value) {
      final data = _prewarmData;
      if (data == null) return const _BlankFrame();
      // 画完再整块擦掉：此时正好按键，窗口映射出来也是空的。
      // 不能用 Opacity，那样编译的是另一套管线
      final band = _prewarmBand;
      return CustomPaint(
        foregroundPainter: _ErasePainter(keepDrawing: band != null),
        child: ClipRect(
          clipper: _BandClipper(band),
          child: VoicePanel(
              key: ValueKey(band), data: data, translateTarget: ''),
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        // 窗口还没放大时先留在圆点：晚一帧出现好过在错误的位置闪一下
        final cardReady = _cardOverdue || _cardSized;
        if (_cardPlaced &&
            !_cardSized &&
            constraints.maxHeight >= WindowConstants.cardWindowHeight) {
          // 新尺寸的第一帧仍只画圆点。第一次画卡片要编译管线，GTK 等不到
          // 新尺寸的画面就会把旧画面平铺进大窗口，出现好几个圆点
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _cardPlaced) setState(() => _cardSized = true);
          });
        }
        final waiting = hasCardContent(_data) && !cardReady;
        return VoicePanel(
          data: waiting ? _dotData : _data,
          translateTarget: SettingsService.instance.translateTarget,
          expandUpward: window.cardUpward.value,
          actions: _data.hasErrorActions
              ? _buildErrorActions(context, _data)
              : null,
          onRegionChanged: (region) {
            if (!window.contentVisible.value) return;
            // 窗口大小还没定或装不下时不限制，保证按钮点得到
            final whole = Offset.zero & constraints.biggest;
            final certain =
                !waiting && whole.expandToInclude(region) == whole;
            window.setInputRegion(certain ? region : null);
          },
        );
      },
    );
  }

  /// 显示错误操作按钮时，阻止快捷键自动隐藏窗口
  void _updateAutoHide() {
    final needed = _data.hasErrorActions;
    if (needed == _errorActions) return;
    _errorActions = needed;
    if (_settingsOpen || _windowTransition) return;
    WindowService.instance.preventAutoHide = needed;
  }

  /// 根据错误类型构建操作按钮
  Widget _buildErrorActions(BuildContext context, CapsuleStateData state) {
    final actions = _getActionsForError(context, state);

    return ErrorActionWidget(
      errorType: state.errorType!,
      message: '', // 消息已在卡片中显示
      actions: actions,
      preservedText: state.preservedText,
      hint: state.toggleCommits
          ? LanguageService.instance.tr('toggle_commits_hint')
          : null,
    );
  }

  /// 根据错误类型获取操作按钮列表
  /// Story 3-7: AC8-AC10 模型错误操作按钮
  /// Story 3-8: 按钮标签国际化
  List<ErrorAction> _getActionsForError(
      BuildContext context, CapsuleStateData state) {
    final errorType = state.errorType;
    if (errorType == null) return [];
    final l10n = AppLocalizations.of(context);

    switch (errorType) {
      // 音频设备错误
      case CapsuleErrorType.audioNoDevice:
      case CapsuleErrorType.audioDeviceBusy:
      case CapsuleErrorType.audioInitFailed:
        return [
          ErrorAction(
            label: l10n?.actionRefresh ?? '刷新检测',
            onPressed: () => HotkeyController.instance.retryRecording(),
            isPrimary: true,
          ),
        ];

      // 设备丢失 (可能有保护的文本)
      case CapsuleErrorType.audioDeviceLost:
        final hasPreservedText = state.preservedText?.isNotEmpty ?? false;
        return [
          if (hasPreservedText)
            ErrorAction(
              label: l10n?.actionCopyText ?? '复制文本',
              onPressed: () => HotkeyController.instance.copyPreservedText(),
            ),
          ErrorAction(
            label: l10n?.actionClose ?? '关闭',
            onPressed: () => HotkeyController.instance.dismissError(),
            isPrimary: !hasPreservedText,
          ),
        ];

      // Socket 错误 (可能有保护的文本)
      case CapsuleErrorType.socketError:
        final hasPreservedText = state.preservedText?.isNotEmpty ?? false;
        return [
          if (hasPreservedText) ...[
            ErrorAction(
              label: l10n?.actionCopyText ?? '复制文本',
              onPressed: () => HotkeyController.instance.copyPreservedText(),
            ),
            ErrorAction(
              label: l10n?.actionRetrySubmit ?? '重试提交',
              onPressed: () => HotkeyController.instance.retrySubmit(),
              isPrimary: true,
            ),
            ErrorAction(
              label: l10n?.actionDiscard ?? '放弃',
              onPressed: () => HotkeyController.instance.discardPreservedText(),
            ),
          ] else
            ErrorAction(
              label: l10n?.actionClose ?? '关闭',
              onPressed: () => HotkeyController.instance.dismissError(),
              isPrimary: true,
            ),
        ];

      // 模型错误 (AC8-AC10)
      case CapsuleErrorType.modelNotFound:
      case CapsuleErrorType.modelIncomplete:
        return [
          ErrorAction(
            label: l10n?.actionRedownload ?? '重新下载',
            onPressed: () {
              // 直接显示初始化向导，不需要先隐藏窗口
              // 恢复托盘状态
              TrayService.instance.updateStatus(TrayStatus.normal);
              // 出错的是正在用的引擎，没有保存过引擎时与配置的可能不同
              final currentEngine = SettingsService.instance.actualEngineType;
              _showInitWizard(targetEngine: currentEngine);
            },
            isPrimary: true,
          ),
          ErrorAction(
            label: l10n?.actionClose ?? '关闭',
            onPressed: () => HotkeyController.instance.dismissError(),
          ),
        ];

      // 模型损坏 (AC8: 删除并重新下载)
      case CapsuleErrorType.modelCorrupted:
        return [
          ErrorAction(
            label: l10n?.actionDeleteAndRedownload ?? '删除并重新下载',
            onPressed: () async {
              await widget.modelManager.deleteModel();
              // 直接显示初始化向导
              TrayService.instance.updateStatus(TrayStatus.normal);
              // 使用当前配置的引擎类型
              final currentEngine = SettingsService.instance.engineType;
              _showInitWizard(targetEngine: currentEngine);
            },
            isPrimary: true,
          ),
          ErrorAction(
            label: l10n?.actionClose ?? '关闭',
            onPressed: () => HotkeyController.instance.dismissError(),
          ),
        ];

      // 模型加载失败 (AC9: 显示具体原因)
      case CapsuleErrorType.modelLoadFailed:
        return [
          ErrorAction(
            label: l10n?.actionRedownload ?? '重新下载',
            onPressed: () {
              TrayService.instance.updateStatus(TrayStatus.normal);
              // 出错的是正在用的引擎，没有保存过引擎时与配置的可能不同
              final currentEngine = SettingsService.instance.actualEngineType;
              _showInitWizard(targetEngine: currentEngine);
            },
            isPrimary: true,
          ),
          ErrorAction(
            label: l10n?.actionRetry ?? '重试',
            onPressed: () => HotkeyController.instance.retryRecording(),
          ),
          ErrorAction(
            label: l10n?.actionClose ?? '关闭',
            onPressed: () => HotkeyController.instance.dismissError(),
          ),
        ];

      default:
        return [
          ErrorAction(
            label: l10n?.actionClose ?? '关闭',
            onPressed: () => HotkeyController.instance.dismissError(),
            isPrimary: true,
          ),
        ];
    }
  }
}

/// 隐藏窗口里的空白帧
///
/// 完全没有内容的帧不会提交给窗口，旧画面会留到下次显示，所以画一层看不见的底色。
class _BlankFrame extends StatelessWidget {
  const _BlankFrame();

  @override
  Widget build(BuildContext context) =>
      const SizedBox.expand(child: ColoredBox(color: Color(0x01000000)));
}

class _BandClipper extends CustomClipper<Rect> {
  const _BandClipper(this.band);

  final Rect? band;

  @override
  Rect getClip(Size size) => band ?? Offset.zero & size;

  @override
  bool shouldReclip(_BandClipper oldClipper) => oldClipper.band != band;
}

class _ErasePainter extends CustomPainter {
  const _ErasePainter({required this.keepDrawing});

  /// 一次擦掉整个窗口时，Skia 连同之前直接画到窗口的内容一起省掉，不编译它们的管线；
  /// 分两块擦就会真的画
  final bool keepDrawing;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..blendMode = BlendMode.clear;
    final whole = Offset.zero & size;
    if (!keepDrawing) return canvas.drawRect(whole, paint);
    // 重叠 1 px，缩放后中间不留缝
    final middle = size.height / 2;
    canvas.drawRect(Rect.fromLTRB(0, 0, size.width, middle + 1), paint);
    canvas.drawRect(Rect.fromLTRB(0, middle, size.width, size.height), paint);
  }

  @override
  bool shouldRepaint(_ErasePainter oldDelegate) =>
      oldDelegate.keepDrawing != keepDrawing;
}
