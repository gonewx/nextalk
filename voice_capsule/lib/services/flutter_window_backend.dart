import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Alignment;
import 'package:flutter/services.dart';

import 'package:screen_retriever/screen_retriever.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import '../constants/window_constants.dart';
import '../constants/settings_window_geometry.dart';

/// 存量坐标的恢复决策
///
/// [position] 为最终要应用的坐标，null 表示走默认位置计算。
/// [clearDirty] 仅在命中 `(0,0)` 脏值签名时为 true —— 越界坐标一律保留，
/// 因为显示器热插拔/会话切换时 `getAllDisplays()` 可能返回不完整集合而不抛异常，
/// 删除会不可恢复地丢掉副屏位置。
@immutable
class PositionRestoreDecision {
  const PositionRestoreDecision({this.position, this.clearDirty = false});

  final Offset? position;
  final bool clearDirty;

  @override
  bool operator ==(Object other) =>
      other is PositionRestoreDecision &&
      other.position == position &&
      other.clearDirty == clearDirty;

  @override
  int get hashCode => Object.hash(position, clearDirty);

  @override
  String toString() =>
      'PositionRestoreDecision(position: $position, clearDirty: $clearDirty)';
}

/// 进入程序化几何变更时如何处置已挂起的防抖保存
enum _PendingSavePolicy {
  /// 先落盘再变更 —— 挂起值是用户拖动结果（`setSize` 等场景）
  flush,

  /// 直接丢弃 —— 挂起值是窗口 map 时的 pre-map 伪坐标（恢复/默认定位场景）
  discard,
}

/// 已经放大成卡片的窗口
class _CardWindow {
  _CardWindow(this.dotPosition, this.shift);

  /// 收起后圆点窗口的位置，拖动保存后随之更新
  Offset dotPosition;

  /// 卡片窗口相对圆点窗口的位移，保存位置时扣除
  final Offset shift;
}

/// Flutter 原生窗口后端
/// SCP-002: 简化版 - 唯一的窗口后端实现
class FlutterWindowBackend with WindowListener {
  FlutterWindowBackend({
    ValueNotifier<bool>? contentVisible,
    ValueNotifier<bool>? cardUpward,
  })  : contentVisible = contentVisible ?? ValueNotifier(false),
        cardUpward = cardUpward ?? ValueNotifier(false);

  /// 界面是否需要绘制内容：映射窗口之前置位，隐藏之后清除
  final ValueNotifier<bool> contentVisible;

  /// 卡片窗口是否向上展开，在窗口放大之前更新
  final ValueNotifier<bool> cardUpward;

  /// 窗口隐藏后由界面清掉旧内容，下次 [show] 会等它完成
  Future<void> Function()? onHidden;

  /// 等待上一次收起和定位的上限，平台调用卡住时不能拖住录音
  static const Duration geometryTimeout = Duration(milliseconds: 500);

  /// 拖动过程中合并位置写入的防抖时长
  ///
  /// window_manager 的 Linux 端把 `configure-event` 映射为 `move` 事件、
  /// **从不发射 `moved`**（window_manager_plugin.cc 中只有 `_emit_event(plugin, "move")`），
  /// 所以 [onWindowMoved] 在 Linux 是死回调，保存时机只能挂在 [onWindowMove] 上，
  /// 由防抖把一次拖动的连续事件合并成一次写入。
  static const Duration savePositionDebounce = Duration(milliseconds: 400);

  /// 程序化改变窗口几何后的静置窗口
  ///
  /// `setSize`/`setPosition` 同样会触发 `configure-event`，而 WM 可能顺带平移窗口
  /// （实测：在 `4600,1300` 处 resize 后窗口被平移到 `4580,900`）。这段时间内到达的
  /// 移动事件不是用户意图，必须抑制保存，否则向导/展开态之后胶囊会永久停在错位处。
  ///
  /// 与 [savePositionDebounce] 同量级：WM 的平移在一两帧内完成，400ms 足够覆盖；
  /// 代价是用窗口管理器的快捷方式 (如 Super+拖动) 在这 400ms 内完成的移动不被记住。
  /// 在圆点或卡片上拖动不受影响，见 [startDragging]。
  static const Duration geometrySettleWindow = Duration(milliseconds: 400);

  static const MethodChannel _channel = MethodChannel('nextalk/window');

  SharedPreferences? _prefs;
  bool _isInitialized = false;
  bool _isVisible = false;
  bool configurationMode = false;
  VoidCallback? onConfigurationClose;

  /// 当前实际窗口尺寸
  ///
  /// 位置校验/钳位/默认位置都必须用它，不能一律按胶囊 400×120：
  /// 向导态 540×540 若按胶囊尺寸算底部对齐会溢出工作区，按钮点不到。
  Size _windowSize = WindowConstants.defaultWindowSize;

  /// 还在等防抖的用户移动；不为 null 才有新位置要存
  Timer? _saveDebounceTimer;

  /// 用户正在拖圆点或卡片，这时的移动即使在静置窗口内也要存，包括拖动途中放大。
  ///
  /// 窗口管理器不说什么时候松开。拖动期间应用收不到鼠标事件，松开后鼠标重新进入窗口
  /// (`pointerEntered`)，以此为准，所以中途停顿不算结束。松开时鼠标不在窗口上就收不到，
  /// 这时到隐藏或显示器变化为止
  bool _dragging = false;

  /// 保存串行化链：避免防抖回调与 `hide()` 的保存交叠后用旧读值覆盖新坐标
  Future<void> _saveChain = Future<void>.value();

  /// 正在进行的程序化几何变更嵌套层数
  ///
  /// 用计数而不是只用时间窗：恢复流程要等 `getAllDisplays()` 之类的通道往返，
  /// 耗时可能超过 [geometrySettleWindow]，纯时间窗会中途过期而漏掉伪坐标。
  int _programmaticDepth = 0;

  /// 程序化变更结束后的抑制尾巴（configure-event 在动作返回之后才陆续到达）
  DateTime? _suppressSaveUntil;

  /// 几何操作串行化链：展开、收起、改尺寸不交叠
  Future<void> _geometryChain = Future<void>.value();

  /// 窗口当前是卡片大小时不为 null
  _CardWindow? _card;

  /// 本次显示期间的展开操作，多次要求展开共用一个
  Future<bool>? _expansion;

  /// 每次隐藏加一，未完成的展开据此作废
  int _session = 0;

  /// 最近一次 show()/hide() 的意图，等待期间可能已经改变
  bool _shouldShow = false;

  /// 还没返回的映射；期间只记下显示或隐藏的意图，返回后照 [_shouldShow] 处理
  Future<void>? _mapping;

  /// 未完成的隐藏和随后的收起
  Future<void>? _hiding;

  /// 隐藏超过等待上限时仍要显示，等隐藏真正完成再补
  bool _showAfterHide = false;

  /// 圆点窗口应在的位置：下次映射直接用它。窗口管理器可能还没移动到位，
  /// 静置窗口内也以它为准
  Offset? _placedPosition;

  /// 下次映射设置窗口时一起提交的几何；位置为 null 时交给窗口管理器。
  /// 不放进 [_windowSize]：迟到的收起会把它改回圆点的大小
  ({Offset? position, Size size, Size minimum})? _configurationPlacement;

  /// 窗口有没有全局坐标。原生 Wayland 没有：不能定位，放大时左上角不动
  bool _hasGlobalPosition = true;

  /// 显示器变化后还没有重新算圆点的位置
  bool _displaysChanged = false;

  /// 当前点击区域，null 为整窗
  Rect? _inputRegion;

  final StreamController<void> _onMovedController =
      StreamController<void>.broadcast();

  String get name => 'FlutterWindowBackend';

  bool get isInitialized => _isInitialized;

  bool get isVisible => _isVisible;

  /// 最近一次要求的是显示；隐藏完成时为真，说明期间又要求了显示
  bool get showRequested => _shouldShow;

  /// 当前用于位置计算的窗口尺寸
  @visibleForTesting
  Size get windowSize => _windowSize;

  /// 监听窗口移动结束事件
  Stream<void> get onMoved => _onMovedController.stream;

  Future<void> initialize() async {
    if (_isInitialized) return;

    await windowManager.ensureInitialized();
    _prefs = await SharedPreferences.getInstance();
    _hasGlobalPosition = await _channel.invokeMethod('getPosition') != null;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'pointerEntered') _dragging = false;
      if (call.method != 'displaysChanged') return;
      _displaysChanged = true;
      // 正显示时等隐藏后再算
      if (!_isVisible) return _refreshPlacement();
      if (configurationMode) return;
      // 刚刚还在拖，位置听用户的
      if (_dragging && _saveDebounceTimer != null) return;
      // 窗口管理器会把窗口移到还有的显示器上，通知前后都可能到，不是用户拖动。
      // 原来的位置可能已经不在屏幕上，展开卡片时要读窗口现在的位置
      _cancelPendingSave();
      _suppressSaveUntil = DateTime.now().add(geometrySettleWindow);
      _placedPosition = null;
    });

    // 注册窗口事件监听
    windowManager.addListener(this);

    const windowOptions = WindowOptions(
      // 位置由 _restorePosition 决定；这里居中的话，没有显示器时启动会卡住，
      // 见 _primaryDisplay
      size: Size(WindowConstants.windowWidth, WindowConstants.windowHeight),
      skipTaskbar: true,
      titleBarStyle: TitleBarStyle.hidden,
      alwaysOnTop: true,
    );

    // 提前置位：_restorePosition() 经由保存守卫读取该标志
    _isInitialized = true;

    // ⚠️ window_manager 把 waitUntilReadyToShow 的回调声明为 VoidCallback 并
    // **不 await** 它，直接传 async 闭包会让 initialize() 在位置恢复完成前就返回。
    // 这里把回调产生的 Future 捞出来自己 await，保证 initialize() 返回时
    // 位置已恢复、窗口已就绪。
    Future<void>? readyToShow;
    await windowManager.waitUntilReadyToShow(windowOptions, () {
      readyToShow = _onReadyToShow();
    });
    await readyToShow;
  }

  Future<void> _onReadyToShow() async {
    await windowManager.setAsFrameless();
    await _restorePosition();
    await windowManager.hide();
    _isVisible = false;
  }

  /// [placed] 为 false 时窗口一出现就返回，定位在后台完成
  Future<void> show({bool placed = true}) async {
    if (!_isInitialized) return;
    _shouldShow = true;
    if (configurationMode) {
      // 不用插件的 show 和 focus：它们在引擎的任务批次里分配大小，3.32.5 会冻结
      await _channel.invokeMethod<void>(
          'showConfiguration', _configurationArguments());
      _isVisible = true;
      return;
    }
    final hiding = _hiding;
    if (_isVisible && hiding == null) return;
    if (hiding != null) {
      // 上一次的收起还没完成：等它，否则会先以卡片的大小和位置出现
      await hiding.timeout(geometryTimeout, onTimeout: () {});
      if (!_shouldShow) return;
      if (_isVisible) {
        // 原生隐藏还没返回；现在映射会被它盖掉，也不能让录音继续等
        _showAfterHide = identical(_hiding, hiding);
        return;
      }
    }

    final pending = _mapping;
    if (pending != null) return pending;
    final mapped = Completer<void>();
    final mapping = _mapping = _mapCapsule(mapped);
    _geometryChain = mapping.then((_) {}, onError: (Object _) {});
    await (placed ? mapping : Future.any([mapped.future, mapping]));
  }

  Future<void> _mapCapsule(Completer<void> mapped) {
    // 整个"map 窗口 → 恢复位置"期间都算程序化几何变更：
    // 实测窗口会先以 pre-map 伪坐标 (58,0) 出现并触发 configure-event，
    // 那不是用户位置，绝不能落盘
    return _runProgrammaticGeometryChange(
      () async {
        contentVisible.value = true;
        // 两个请求一起发出：分开等的话，第二个会排在窗口首次绘制后面
        // (实测首次按键多等约 50ms)，推迟录音开始
        // 位置随映射一起提交，否则会先在上次卡片的位置出现约 50ms
        final dot = _card?.dotPosition ?? _placedPosition;
        try {
          await Future.wait([
            _channel.invokeMethod<void>('showCapsule',
                _boundsArguments(dot, WindowConstants.defaultWindowSize)),
            windowManager.setSkipTaskbar(true),
          ]);
        } catch (_) {
          // 没有显示出来：下次显示要重新绘制和放大
          _shouldShow = false;
          _expansion = null;
          contentVisible.value = false;
          rethrow;
        } finally {
          _mapping = null;
        }
        _isVisible = true;
        mapped.complete();
        if (!_shouldShow) {
          // 映射期间已要求隐藏。不等它：被取消的录音不能卡在这里
          unawaited(hide().catchError((Object _) {}));
          return;
        }

        // 在窗口可见后再设置位置
        await Future.delayed(const Duration(milliseconds: 50));
        try {
          await _placeCapsule().timeout(geometryTimeout);
        } catch (_) {/* 定位失败或卡住不影响录音 */}
      },
      pendingSave: _PendingSavePolicy.discard,
    );
  }

  Future<void> _placeCapsule() async {
    // 上次收起失败时补做
    if (_card != null) await _collapse();
    await _restorePosition();
  }

  Future<void> presentConfigurationAttention({String? activationToken}) async {
    if (!_isInitialized || !configurationMode) return;
    await _channel.invokeMethod<void>('presentConfigurationAttention',
        {'activationToken': activationToken, ...?_configurationArguments()});
    _isVisible = true;
  }

  /// 设置窗口映射时提交的几何；已经显示时为 null，不改用户调整过的位置和大小
  Map<String, int>? _configurationArguments() {
    if (_isVisible) return null;
    final placement = _configurationPlacement;
    if (placement == null) return null;
    return {
      ..._boundsArguments(placement.position, placement.size),
      'minWidth': placement.minimum.width.round(),
      'minHeight': placement.minimum.height.round(),
    };
  }

  Future<void> hide() async {
    if (!_isInitialized) return;
    _shouldShow = false;
    _showAfterHide = false;
    // 映射还没返回时，现在隐藏会被它盖掉，由 _mapCapsule 在返回后隐藏
    if (!_isVisible) return;

    _session++;
    _expansion = null;
    final settled = Completer<void>();
    _hiding = settled.future;
    try {
      await _saveConfigurationSize();
      // 趁窗口仍可见把最新坐标落盘；之后 _isVisible 为 false，保存路径会被守卫挡掉
      await flushPendingSave();
      _dragging = false;
      await windowManager.hide();
      _isVisible = false;
      contentVisible.value = false;
    } finally {
      // 先隐藏再收起，看不到缩小过程；上屏不等它
      unawaited(_settleHidden(settled));
    }
    if (configurationMode) {
      // 等待桌面处理设置窗口的焦点释放，避免立即重映射同一窗口时继承焦点。
      final deadline = DateTime.now().add(const Duration(milliseconds: 500));
      while (await windowManager.isFocused()) {
        if (DateTime.now().isAfter(deadline)) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }
  }

  /// 已要求隐藏、映射却还没返回时，等窗口真正隐藏
  Future<void> waitForPendingMap() async {
    final mapping = _mapping;
    if (mapping == null) return;
    try {
      await mapping;
    } catch (_) {/* 没有映射成功，不用隐藏 */}
    await _hiding;
  }

  /// 隐藏之后恢复圆点窗口并清掉旧内容
  Future<void> _settleHidden(Completer<void> settled) async {
    try {
      if (!_isVisible) {
        await Future.wait([
          collapseCard(),
          // 一直不完成时不能让之后每次按键都多等
          if (onHidden != null)
            onHidden!().timeout(geometryTimeout, onTimeout: () {}),
        ]);
        if (_displaysChanged) {
          await _refreshPlacement().timeout(geometryTimeout);
        }
      }
    } catch (_) {/* 清理失败不影响下次显示 */}
    final latest = identical(_hiding, settled.future);
    if (latest) _hiding = null;
    settled.complete();
    if (latest && _showAfterHide) {
      _showAfterHide = false;
      try {
        await show();
      } catch (_) {/* 补显示失败时没有调用方可以处理 */}
    }
  }

  /// 把窗口放大成卡片大小，返回是否向上展开；失败时不抛异常
  ///
  /// 一次显示期间只放大一次，直到隐藏才收起，逐字输出时窗口不会反复缩放。
  Future<bool> expandCard() {
    if (!_isInitialized || configurationMode || !_shouldShow) {
      return Future.value(false);
    }
    final session = _session;
    return _expansion ??= _serialize(() async {
      try {
        await _expand(session).timeout(geometryTimeout);
      } catch (_) {/* 窗口没有放大也照常识别和上屏 */}
      return cardUpward.value;
    });
  }

  Future<void> _expand(int session) async {
    if (session != _session || !_isVisible || _card != null) return;
    final settling = _isSaveSuppressed;
    await _runProgrammaticGeometryChange(() async {
      final dot = settling && _placedPosition != null
          ? _placedPosition!
          : await _readPosition();
      final placement = WindowConstants.cardPlacement(
          dot, _hasGlobalPosition ? await _currentWorkAreas() : null);
      if (session != _session) return;
      final card = _CardWindow(dot, placement.position - dot);
      _card = card;
      cardUpward.value = placement.upward;
      // 放大后圆点在窗口里的位置会变，界面重新排版之前用整窗
      unawaited(setInputRegion(null));
      try {
        // window_manager 先移动再改大小，向上展开时圆点会在中间跳到上端；
        // 用原生方法一次提交
        await _channel.invokeMethod<void>('setBounds',
            _boundsArguments(placement.position, WindowConstants.cardWindowSize));
        if (identical(_card, card)) _windowSize = WindowConstants.cardWindowSize;
      } catch (_) {
        if (identical(_card, card)) _clearCard();
      }
    });
  }

  /// 恢复圆点窗口的大小和位置；失败时不抛异常，下次显示时再补
  Future<void> collapseCard() => _serialize(() async {
        try {
          await _collapse().timeout(geometryTimeout);
        } catch (_) {/* 见 _placeCapsule */}
      });

  Future<void> _collapse() async {
    final card = _card;
    if (card == null) return;
    await _runProgrammaticGeometryChange(() async {
      unawaited(setInputRegion(null));
      await windowManager
          .setBounds(card.dotPosition & WindowConstants.defaultWindowSize);
      if (!identical(_card, card)) return;
      _windowSize = WindowConstants.defaultWindowSize;
      _placedPosition = card.dotPosition;
      _clearCard();
    });
    _expansion = null;
  }

  /// [position] 为 null 或窗口没有全局坐标时只提交大小
  Map<String, int> _boundsArguments(Offset? position, Size size) => {
        if (position != null && _hasGlobalPosition) ...{
          'x': position.dx.round(),
          'y': position.dy.round(),
        },
        'width': size.width.round(),
        'height': size.height.round(),
      };

  /// 窗口当前位置
  ///
  /// 打开过设置后，插件仍会减去已经去掉的标题栏高度 (实测 37)，
  /// 圆点会跳，保存的位置也越来越高，所以直接读窗口的原点。
  Future<Offset> _readPosition() async {
    if (configurationMode) return windowManager.getPosition();
    if (!_hasGlobalPosition) return Offset.zero;
    final position =
        (await _channel.invokeMapMethod<String, int>('getPosition'))!;
    return Offset(position['x']!.toDouble(), position['y']!.toDouble());
  }

  void _clearCard() {
    _card = null;
    cardUpward.value = false;
  }

  Future<T> _serialize<T>(Future<T> Function() operation) {
    final next = _geometryChain.then((_) => operation());
    _geometryChain = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  /// 只让 [region] 接收鼠标，其余点击落到下面的窗口；null 恢复整窗
  ///
  /// 失败时退回整窗：宁可多挡一点，也不能让错误按钮点不到。
  Future<void> setInputRegion(Rect? region) async {
    if (!_isInitialized || region == _inputRegion) return;
    if (region != null && configurationMode) return;
    _inputRegion = region;
    try {
      if (region == null) {
        await _channel.invokeMethod<void>('setInputRegion');
        return;
      }
      final left = region.left.floor(), top = region.top.floor();
      await _channel.invokeMethod<void>('setInputRegion', {
        'x': left,
        'y': top,
        'width': region.right.ceil() - left,
        'height': region.bottom.ceil() - top,
      });
    } catch (_) {
      if (region != null) await setInputRegion(null);
    }
  }

  Future<void> setPosition(double x, double y) async {
    if (!_isInitialized) return;
    await _applyPosition(Offset(x, y));
  }

  Future<(double x, double y)?> getPosition() async {
    if (!_isInitialized) return null;
    final pos = await _readPosition();
    return (pos.dx, pos.dy);
  }

  /// 保存用户拖动后的窗口位置
  ///
  /// 串行化：多个来源（防抖回调 / `hide()` / 退出 flush）并发调用时按序执行，
  /// 避免后发起者用更早的读值覆盖更新的坐标。内部吞掉异常，永不抛出。
  Future<void> _savePosition() {
    _saveDebounceTimer?.cancel();
    _saveDebounceTimer = null;
    final next = _saveChain.then((_) => _persistCurrentPosition());
    // 兜底：_persistCurrentPosition() 目前已把所有 await 包在 try 里、抛不出来，
    // 但一旦将来在 try 之外多写一行，未捕获的错误会永久毒化这条链，
    // 之后所有保存都被静默跳过 —— 位置记忆整条失效且无任何报错
    _saveChain = next.catchError((Object _) {});
    return next;
  }

  Future<void> _persistCurrentPosition() async {
    if (!_isInitialized || _prefs == null) return;
    // 窗口不可见时读到的坐标不可信，跳过以免覆盖上一次有效坐标
    if (!_isVisible || configurationMode) return;
    final card = _card;

    try {
      var position = await _readPosition();
      if (card != null) {
        position -= card.shift;
        card.dotPosition = position;
      }
      // 脏值守卫：(0,0) 是 Wayland 原生后端的伪值签名，写入会污染位置记忆
      if (!WindowConstants.shouldPersistPosition(position.dx, position.dy)) {
        return;
      }
      // 移动事件不一定真的移动了；仍在程序放的位置就不是拖动的结果
      if (position == _placedPosition) return;
      _placedPosition = position;
      await _prefs!.setDouble(WindowConstants.positionXKey, position.dx);
      await _prefs!.setDouble(WindowConstants.positionYKey, position.dy);
    } catch (e) {
      // 读取坐标失败 → 静默跳过，不覆盖已有值
    }
  }

  /// 算好设置窗口的大小、最小尺寸和居中的位置，由 [show] 随映射一起提交；
  /// 读取失败也保留可用窗口。
  Future<void> prepareConfigurationSize() async {
    if (!_isInitialized || !configurationMode) return;
    Rect? area;
    try {
      area = await _configurationWorkArea();
    } catch (_) {/* 使用保守工作区，位置交给窗口管理器 */}
    final workArea = area?.size ?? SettingsWindowGeometry.fallbackWorkArea;
    final width = _prefs?.getDouble(SettingsWindowGeometry.widthKey);
    final height = _prefs?.getDouble(SettingsWindowGeometry.heightKey);
    final size = SettingsWindowGeometry.initial(workArea,
        preferred:
            width != null && height != null ? Size(width, height) : null);
    _configurationPlacement = (
      position:
          area == null ? null : Alignment.center.inscribe(size, area).topLeft,
      size: size,
      minimum: SettingsWindowGeometry.minimum(workArea),
    );
    // 等未完成的收起，否则它会在映射之后把设置窗口改成圆点的大小
    await _geometryChain;
  }

  /// 鼠标所在屏的工作区；原生 Wayland 不知道鼠标在哪里，用主屏
  Future<Rect?> _configurationWorkArea() async {
    if (!_hasGlobalPosition) return workAreaOf(await _primaryDisplay());
    final areas = await _currentWorkAreas();
    if (areas == null) return null;
    return WindowConstants.workAreaNearest(
        await screenRetriever.getCursorScreenPoint(), areas);
  }

  Future<void> _saveConfigurationSize() async {
    if (!_isInitialized ||
        !_isVisible ||
        !configurationMode ||
        _prefs == null) {
      return;
    }
    try {
      // 最大化/最小化的几何不覆盖用户的普通窗口尺寸。
      if (await windowManager.isMaximized() ||
          await windowManager.isMinimized()) {
        return;
      }
      final size = await windowManager.getSize();
      if (!SettingsWindowGeometry.valid(size)) return;
      // 没有调整过：可能是为了放进小屏缩小的，不能盖掉用户在大屏调的尺寸
      final opened = _configurationPlacement?.size;
      if (opened != null &&
          size.width.round() == opened.width.round() &&
          size.height.round() == opened.height.round()) {
        return;
      }
      await _prefs!.setDouble(SettingsWindowGeometry.widthKey, size.width);
      await _prefs!.setDouble(SettingsWindowGeometry.heightKey, size.height);
    } catch (_) {/* 尺寸记忆失败不阻止关闭 */}
  }

  Future<void> setSize(double width, double height) async {
    if (!_isInitialized) return;
    await _serialize(() => _runProgrammaticGeometryChange(() async {
          await windowManager.setSize(Size(width, height));
          _windowSize = Size(width, height);
          _clearCard();
          // 变大后可能溢出工作区：400x120 → 540x540 若原本贴近工作区下沿，
          // 向导窗口会越过下边缘，按钮点不到且要等到下次重启才恢复
          await _clampIntoWorkArea();
        }));
  }

  /// 按当前窗口尺寸把窗口回钳进工作区（尺寸变化后调用）
  ///
  /// 只在确实溢出时移动，不干扰用户已选好的位置。
  Future<void> _clampIntoWorkArea() async {
    try {
      final workAreas = await _currentWorkAreas();
      if (workAreas == null) return;

      final position = await _readPosition();
      if (WindowConstants.isValidPosition(
        position.dx,
        position.dy,
        workAreas: workAreas,
        size: _windowSize,
      )) {
        return;
      }

      final clamped = WindowConstants.clampToWorkAreas(
        position.dx,
        position.dy,
        workAreas,
        size: _windowSize,
      );
      if (clamped != null && clamped != position) {
        await windowManager.setPosition(clamped);
      }
    } catch (e) {
      // 显示器查询/定位失败 → 保持原位，不因回钳失败而破坏现状
    }
  }

  Future<void> setState(String state) async {
    // Flutter 窗口不直接处理状态，由 UI 层处理
  }

  Future<void> setText(String text) async {
    // Flutter 窗口不直接处理文本，由 UI 层处理
  }

  Future<void> resetPosition() async {
    if (_prefs != null) {
      await _prefs!.remove(WindowConstants.positionXKey);
      await _prefs!.remove(WindowConstants.positionYKey);
    }
    await _setDefaultPosition();
  }

  /// 用户开始拖圆点或卡片，到什么时候为止见 [_dragging]
  Future<void> startDragging() async {
    if (!_isInitialized) return;
    _dragging = true;
    await windowManager.startDragging();
  }

  /// 立即落盘并取消挂起的防抖
  ///
  /// 退出路径必须真正等到写入完成：拖动后 400ms 内退出应用时，这是唯一的落盘机会。
  /// 没有挂起就没有用户拖动：当前坐标可能是窗口管理器平移的，或者显示器拔掉后
  /// 临时钳制的，不能写，只等已经开始的写入。
  Future<void> flushPendingSave() =>
      _saveDebounceTimer != null ? _savePosition() : _saveChain;

  void _cancelPendingSave() {
    _saveDebounceTimer?.cancel();
    _saveDebounceTimer = null;
    _dragging = false;
  }

  /// 显示器变化后重新算圆点的位置，下次按键映射时直接用，不用先查询显示器
  Future<void> _refreshPlacement() async {
    _displaysChanged = false;
    const size = WindowConstants.defaultWindowSize;
    _placedPosition = (await _savedPosition(size)).position ??
        await _defaultPosition(size);
  }

  Future<PositionRestoreDecision> _savedPosition(Size size) async =>
      resolveRestorePosition(
        _prefs?.getDouble(WindowConstants.positionXKey),
        _prefs?.getDouble(WindowConstants.positionYKey),
        await _currentWorkAreas(),
        windowSize: size,
      );

  Future<void> _restorePosition() async {
    if (_prefs == null) return;

    final decision = await _savedPosition(_windowSize);

    if (decision.clearDirty) {
      await _prefs!.remove(WindowConstants.positionXKey);
      await _prefs!.remove(WindowConstants.positionYKey);
    }

    final target = decision.position;
    if (target != null) {
      await _applyPosition(target);
      return;
    }

    await _setDefaultPosition();
  }

  /// 存量坐标的恢复决策（纯函数，便于单测）
  ///
  /// - 键缺失 → 走默认位置
  /// - `(0,0)` 脏值签名 / NaN / Infinity → 清键 + 走默认位置
  /// - 有效 → 原样恢复
  /// - 越界但已知显示器集合 → 钳位到最近工作区以保留用户意图，**不清键**
  /// - 越界且拿不到显示器集合 → 走默认位置，**不清键**（显示器齐全后原位置仍可用）
  @visibleForTesting
  static PositionRestoreDecision resolveRestorePosition(
    double? x,
    double? y,
    List<Rect>? workAreas, {
    Size windowSize = WindowConstants.defaultWindowSize,
  }) {
    if (x == null || y == null) return const PositionRestoreDecision();

    // 非有限值必须在钳位之前拦掉：NaN 让所有比较都为 false，
    // clampToWorkAreas 会静默选中第一个工作区、把窗口丢到任意角落。
    // 写路径的 shouldPersistPosition() 同样拒绝非有限值，读写两侧保持对称。
    if (!WindowConstants.shouldPersistPosition(x, y)) {
      return const PositionRestoreDecision(clearDirty: true);
    }

    if (WindowConstants.isValidPosition(
      x,
      y,
      workAreas: workAreas,
      size: windowSize,
    )) {
      return PositionRestoreDecision(position: Offset(x, y));
    }

    final clamped = WindowConstants.clampToWorkAreas(
      x,
      y,
      workAreas,
      size: windowSize,
    );
    // 钳位结果必须回校：目标工作区比窗口还小时 _clampAxis 只能贴到区间起点，
    // 窗口仍可能大部分在屏外，直接当最终位置返回会把用户丢到看不见的地方
    if (clamped != null &&
        WindowConstants.isValidPosition(
          clamped.dx,
          clamped.dy,
          workAreas: workAreas,
          size: windowSize,
        )) {
      return PositionRestoreDecision(position: clamped);
    }

    return const PositionRestoreDecision();
  }

  Future<void> _setDefaultPosition() async {
    await _runProgrammaticGeometryChange(
      () async {
        final target = await _defaultPosition(_windowSize);
        _placedPosition = target;
        if (target != null) {
          await windowManager.setPosition(target);
        } else {
          try {
            await _primaryDisplay();
            await windowManager.center();
          } catch (_) {/* 没有显示器，接上之后再定位 */}
        }
      },
      pendingSave: _PendingSavePolicy.discard,
    );
  }

  /// 主屏工作区底部居中；算不出可信位置时为 null，退回普通居中
  Future<Offset?> _defaultPosition(Size size) async {
    try {
      final workArea = workAreaOf(await _primaryDisplay());
      final target = WindowConstants.defaultPosition(workArea, size: size);
      // 工作区尺寸非正 → 算不出可信位置；结果正好等于 (0,0) 会撞上脏值哨兵
      // （那个位置永远无法持久化）
      if (workArea.width > 0 &&
          workArea.height > 0 &&
          WindowConstants.shouldPersistPosition(target.dx, target.dy)) {
        return target;
      }
    } catch (e) {/* workarea 查询失败 */}
    return null;
  }

  /// 主屏
  ///
  /// 一个显示器都没有时 (原生 Wayland 上屏幕全部断开)，screen_retriever 查主屏
  /// 永远不返回，启动会停在这里，所以先确认有显示器，没有就抛异常。
  Future<Display> _primaryDisplay() async {
    if ((await screenRetriever.getAllDisplays()).isEmpty) {
      throw StateError('没有显示器');
    }
    return screenRetriever.getPrimaryDisplay();
  }

  /// 当前所有显示器的工作区矩形（绝对坐标）；查询失败或结果为空时返回 null
  Future<List<Rect>?> _currentWorkAreas() async {
    try {
      final displays = await screenRetriever.getAllDisplays();
      if (displays.isEmpty) return null;
      return displays.map(workAreaOf).toList();
    } catch (e) {
      return null;
    }
  }

  /// 提取显示器工作区矩形（绝对坐标）
  ///
  /// `visiblePosition`/`visibleSize` 来自 `gdk_monitor_get_workarea`，已含显示器
  /// 偏移与顶栏/Dock 让位；缺失时退回 `size` 与零偏移。
  @visibleForTesting
  static Rect workAreaOf(Display display) {
    final origin = display.visiblePosition ?? Offset.zero;
    final size = display.visibleSize ?? display.size;
    return Rect.fromLTWH(origin.dx, origin.dy, size.width, size.height);
  }

  Future<void> _applyPosition(Offset position) async {
    _placedPosition = position;
    await _runProgrammaticGeometryChange(
      () => windowManager.setPosition(position),
      // 恢复/默认定位是权威动作：此刻挂起的坐标只可能是窗口刚 map 出来的
      // pre-map 伪值（实测 show() 时窗口先出现在 (58,0) 才被移到目标位置），
      // 落盘它会用伪值覆盖用户真实位置，必须丢弃
      pendingSave: _PendingSavePolicy.discard,
    );
  }

  /// 执行程序化几何变更，期间抑制位置保存
  Future<void> _runProgrammaticGeometryChange(
    Future<void> Function() action, {
    _PendingSavePolicy pendingSave = _PendingSavePolicy.flush,
  }) async {
    if (_programmaticDepth == 0) {
      if (pendingSave == _PendingSavePolicy.flush) {
        // 先把用户拖动的结果落盘，再进入抑制窗口，避免用户位置被随后的平移吞掉
        await flushPendingSave();
      } else {
        _cancelPendingSave();
      }
    }
    _programmaticDepth++;
    try {
      await action();
    } finally {
      _programmaticDepth--;
      // 动作返回之后 configure-event 才陆续到达，留一段时间尾巴
      _suppressSaveUntil = DateTime.now().add(geometrySettleWindow);
    }
  }

  bool get _isSaveSuppressed {
    if (_programmaticDepth > 0) return true;
    final until = _suppressSaveUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  Future<void> dispose() async {
    await _saveConfigurationSize();
    await flushPendingSave();
    windowManager.removeListener(this);
    _channel.setMethodCallHandler(null);
    if (!_onMovedController.isClosed) {
      await _onMovedController.close();
    }
    _isInitialized = false;
  }

  // WindowListener 实现
  @override
  void onWindowMove() {
    // Linux 上唯一会触发的移动事件（configure-event），拖动后的保存时机就在这里
    _schedulePositionSave();
  }

  @override
  void onWindowMoved() {
    // window_manager 的 Linux 端从不发射 `moved`，此处仅作其他平台/上游修复后的兜底
    _schedulePositionSave();
  }

  /// 防抖保存位置：一次拖动的连续 move 事件只落盘一次
  void _schedulePositionSave() {
    // 程序化几何变更引发的移动不是用户意图，直接丢弃
    if (configurationMode || !_isVisible) return;
    if (_isSaveSuppressed && !_dragging) return;

    _saveDebounceTimer?.cancel();
    _saveDebounceTimer = Timer(savePositionDebounce, () {
      _savePosition().then((_) {
        if (!_onMovedController.isClosed) {
          _onMovedController.add(null);
        }
      });
    });
  }

  @override
  void onWindowClose() {
    if (configurationMode) {
      onConfigurationClose?.call();
      return;
    }
    // WindowListener 回调签名是 void，无法被框架 await；
    // dispose() 内部的 flush 仍会串行完成写入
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
}
