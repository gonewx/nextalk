import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'dart:async';

import 'package:window_manager/window_manager.dart';

import '../constants/window_constants.dart';
import 'flutter_window_backend.dart';
import 'language_service.dart';

/// 窗口管理服务
/// SCP-002: 简化版 - 只使用 Flutter 原生窗口
///
/// 功能:
/// - 透明无边框窗口管理
/// - 位置记忆和恢复
/// - 拖拽支持
class WindowService with WindowListener {
  WindowService._();

  static final WindowService instance = WindowService._();

  /// Flutter 窗口后端
  FlutterWindowBackend? _backend;

  bool _isInitialized = false;
  VoidCallback? onConfigurationClose;

  final ValueNotifier<bool> _contentVisible = ValueNotifier(true);
  final ValueNotifier<bool> _cardUpward = ValueNotifier(false);

  /// 界面是否需要绘制内容；初始化之前没有窗口可隐藏，视为需要
  ValueListenable<bool> get contentVisible => _contentVisible;

  /// 卡片窗口是否向上展开，在窗口放大之前更新
  ValueListenable<bool> get cardUpward => _cardUpward;

  /// 窗口隐藏后由界面清掉旧内容，下次 [show] 会等它完成 (有上限)
  Future<void> Function()? onHidden;

  String? shortcutActivationToken;

  /// 界面用的字体；查不到时为 null，用主题原来的列表
  ///
  /// 主题按顺序列了好几种字体，引擎每遇到一种字重就把它们逐个查一遍。实测装了
  /// 一千多个字体的系统每查一个约 100 ms，都在界面线程上：启动后不久按键、
  /// 第一次打开设置都会卡住。所以先问系统实际会用哪一种，只留它。
  String? get uiFontFamily => _uiFontFamily;
  String? _uiFontFamily;

  Future<void> _matchUiFont() async {
    final style = ThemeData.dark().textTheme.bodyMedium!;
    try {
      _uiFontFamily = await const MethodChannel('nextalk/window')
          .invokeMethod<String>('matchFontFamily',
              [style.fontFamily!, ...?style.fontFamilyFallback]);
    } catch (_) {/* 用主题原来的列表 */}
  }

  /// 是否处于初始化向导模式 (此时快捷键释放不应隐藏窗口)
  bool _isInInitWizardMode = false;

  /// 是否阻止自动隐藏 (用于显示需要用户操作的 UI，如错误状态)
  bool _preventAutoHide = false;

  // ============================================
  // 公开属性
  // ============================================

  /// 窗口是否可见
  bool get isVisible => _backend?.isVisible ?? false;

  /// 最近一次要求的是显示；隐藏完成时为真，说明期间又要求了显示
  bool get showRequested => _backend?.showRequested ?? false;

  /// 是否已初始化
  bool get isInitialized => _isInitialized;

  /// 是否处于初始化向导模式
  bool get isInInitWizardMode => _isInInitWizardMode;

  /// 是否阻止自动隐藏
  bool get preventAutoHide => _preventAutoHide;
  set preventAutoHide(bool value) => _preventAutoHide = value;

  // ============================================
  // 初始化
  // ============================================

  /// 初始化窗口服务
  ///
  /// [showOnStartup] 是否在启动时显示窗口，默认 false (托盘驻留)
  Future<void> initialize({bool showOnStartup = false}) async {
    if (_isInitialized) return;

    // 初始化 Flutter 窗口后端
    _contentVisible.value = false;
    _backend = FlutterWindowBackend(
        contentVisible: _contentVisible, cardUpward: _cardUpward);
    _backend!.onHidden = () async => onHidden?.call();
    // 提前问好，上屏时直接用；不等它，也不推迟启动
    unawaited(usesX11());
    await Future.wait([_backend!.initialize(), _matchUiFont()]);
    _log('Flutter window backend initialized');

    _isInitialized = true;
    _backend!.onConfigurationClose = () => onConfigurationClose?.call();
    if (showOnStartup) {
      await show();
    } else {
      await hide();
    }

    _isInitialized = true;
  }

  // ============================================
  // 窗口控制
  // ============================================

  /// 显示窗口；[placed] 为 false 时窗口一出现就返回，不等定位
  Future<void> show({bool placed = true}) async {
    if (!_isInitialized || _backend == null) {
      throw StateError('WindowService not initialized');
    }

    await _backend!.show(placed: placed);
  }

  /// 配置窗口允许输入，胶囊恢复为不抢焦点。
  Future<void> setConfigurationMode(bool enabled) async {
    if (!_isInitialized) return;
    // 圆点窗口补做的隐藏不能落到设置窗口上，也不能把圆点的大小记成设置的大小
    if (enabled) await _backend!.waitForPendingMap();
    _backend!.configurationMode = enabled;
    unawaited(_backend!.setInputRegion(null));
    if (!enabled) shortcutActivationToken = null;
    _isInInitWizardMode = enabled;
    await windowManager.setPreventClose(enabled);
    await windowManager.setAlwaysOnTop(!enabled);
    await windowManager.setSkipTaskbar(!enabled);
    await updateTitle();
    await const MethodChannel('nextalk/window')
        .invokeMethod<void>('setConfigurationMode', enabled);
    if (enabled) await _backend!.prepareConfigurationSize();
  }

  /// 设置窗口的标题用界面语言；在设置里换了语言后也要调用
  Future<void> updateTitle() async {
    if (!_isInitialized) return;
    await windowManager.setTitle(_isInInitWizardMode
        ? LanguageService.instance.tr('settings_window_title')
        : 'Nextalk');
  }

  Future<void> presentConfigurationAttention() async {
    final token = shortcutActivationToken;
    shortcutActivationToken = null;
    await _backend?.presentConfigurationAttention(activationToken: token);
  }

  /// 隐藏窗口
  Future<void> hide() async {
    if (!_isInitialized || _backend == null) return;

    await _backend!.hide();
  }

  /// 设置窗口尺寸 (用于初始化向导)
  Future<void> setSize(double width, double height) async {
    if (!_isInitialized || _backend == null) return;
    await _backend!.setSize(width, height);
  }

  /// 重置为正常胶囊尺寸
  Future<void> resetToNormalSize() async {
    _isInInitWizardMode = false;
    await setSize(WindowConstants.windowWidth, WindowConstants.windowHeight);
  }

  /// 设置为初始化向导尺寸
  Future<void> setInitWizardSize() async {
    _isInInitWizardMode = true;
    await setSize(
        WindowConstants.initWizardWidth, WindowConstants.initWizardHeight);
  }

  /// 放大成卡片窗口，返回是否向上展开；失败时不抛异常，隐藏后自动收起
  Future<bool> expandCard() async {
    if (!_isInitialized || _backend == null) return false;
    return _backend!.expandCard();
  }

  /// 恢复圆点窗口的大小和位置；失败时不抛异常
  Future<void> collapseCard() async {
    if (!_isInitialized || _backend == null) return;
    await _backend!.collapseCard();
  }

  /// 只让 [region] 接收鼠标，null 恢复整窗；失败时不抛异常
  Future<void> setInputRegion(Rect? region) async {
    if (!_isInitialized || _backend == null) return;
    await _backend!.setInputRegion(region);
  }

  /// 设置状态 (兼容性占位)
  Future<void> setState(String state) async {
    if (!_isInitialized || _backend == null) return;
    await _backend!.setState(state);
  }

  /// 设置文本 (兼容性占位)
  Future<void> setText(String text) async {
    if (!_isInitialized || _backend == null) return;
    await _backend!.setText(text);
  }

  /// 保存用户拖动后还没写入的位置
  Future<void> savePosition() async {
    if (!_isInitialized || _backend == null) return;
    await _backend!.flushPendingSave();
  }

  /// 语音窗口是否用 X11 后端，运行期间不变；还不知道时为 null
  bool? _usesX11;

  /// 语音窗口是否用 X11 后端。查询失败、超时或没有实现时为 false，从不抛异常
  ///
  /// Wayland 后端的窗口一显示就拿走焦点，隐藏后稍晚才还回去，上屏前要等。
  /// 只记住得到的回答；超时后才到的回答留给下一次用。
  Future<bool> usesX11() async {
    final known = _usesX11;
    if (known != null) return known;
    try {
      final reply = const MethodChannel('nextalk/window')
          .invokeMethod<bool>('usesX11')
          .then((value) {
        if (value != null && _usesX11 == null) {
          _usesX11 = value;
          _log('窗口后端: ${value ? 'X11' : 'Wayland'}');
        }
        return value ?? false;
      });
      return await reply.timeout(const Duration(milliseconds: 500));
    } catch (_) {
      return false;
    }
  }

  /// 开始拖拽窗口
  Future<void> startDragging() async {
    if (!_isInitialized || _backend == null) return;
    await _backend!.startDragging();
  }

  // ============================================
  // WindowListener 实现
  // ============================================

  @override
  void onWindowMove() {}

  @override
  void onWindowMoved() {
    savePosition();
  }

  @override
  void onWindowClose() {
    savePosition();
    dispose();
  }

  @override
  void onWindowFocus() {}

  @override
  void onWindowBlur() {}

  @override
  void onWindowMaximize() {}

  @override
  void onWindowUnmaximize() {}

  @override
  void onWindowMinimize() {}

  @override
  void onWindowRestore() {}

  @override
  void onWindowResize() {}

  @override
  void onWindowResized() {}

  @override
  void onWindowEnterFullScreen() {}

  @override
  void onWindowLeaveFullScreen() {}

  @override
  void onWindowEvent(String eventName) {}

  @override
  void onWindowDocked() {}

  @override
  void onWindowUndocked() {}

  // ============================================
  // 清理
  // ============================================

  /// 释放窗口服务
  ///
  /// 必须 await：后端会在此把挂起的防抖位置真正落盘（拖动后立刻退出时唯一的机会）
  Future<void> dispose() async {
    await _backend?.dispose();
    _usesX11 = null;
    _isInitialized = false;
  }

  void _log(String message) {
    // ignore: avoid_print
    print('[WindowService] $message');
  }
}
