import 'dart:async';

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:voice_capsule/constants/window_constants.dart';
import 'package:voice_capsule/services/flutter_window_backend.dart';
import 'package:voice_capsule/services/window_service.dart';
import 'package:voice_capsule/constants/settings_window_geometry.dart';
import 'package:window_manager/window_manager.dart';

/// FlutterWindowBackend 真实接线测试
///
/// 与纯谓词测试的区别：这里把 `window_manager` / `screen_retriever` 的
/// MethodChannel 打桩成一个有状态的假窗口管理器，走 [FlutterWindowBackend] 的
/// 真实代码路径（initialize / show / hide / onWindowMove / setSize / dispose），
/// 断言 SharedPreferences 里的最终内容。
///
/// 可失败性：把 `onWindowMove()` 改回空实现，本文件的
/// "连续多次 onWindowMove 只落盘一次且为最后坐标" 与
/// "防抖窗口内退出仍落盘" 两组测试会失败。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const wmChannel = MethodChannel('window_manager');
  const srChannel = MethodChannel('dev.leanflutter.plugins/screen_retriever');

  // 实测的双屏布局：左屏 0,0 2560x1440(workarea 0,32 2560x1408)、
  // 主屏 2560,0 2560x1440(workarea 2618,32 2502x1408)
  const secondaryWorkArea = Rect.fromLTWH(0, 32, 2560, 1408);
  const primaryWorkArea = Rect.fromLTWH(2618, 32, 2502, 1408);

  /// 由常量推导期望值，而不是硬编码几何算术结果：
  /// 常量变更时以"意图被违反"而非"数字不对"的形式失败
  final expectedDefaultPosition = WindowConstants.defaultPosition(
    primaryWorkArea,
  );

  Map<String, dynamic> displayJson(String id, Rect geometry, Rect workArea) => {
        'id': id,
        'name': id,
        'size': {'width': geometry.width, 'height': geometry.height},
        'visiblePosition': {'dx': workArea.left, 'dy': workArea.top},
        'visibleSize': {'width': workArea.width, 'height': workArea.height},
        'scaleFactor': 1.0,
      };

  /// 有状态的假窗口管理器
  late Rect bounds;
  late bool nativeVisible;
  late bool nativeMaximized;
  late int focusedReads;
  late List<String> calls;

  /// 每次改变窗口几何的参数，以及每次设置的点击区域 (null 为整窗)
  late List<Map<String, dynamic>> boundsCalls;
  late List<Map<String, dynamic>?> regions;

  /// 在假窗口管理器处理之前执行，可以等待（模拟卡住）或抛出（模拟失败）
  late Future<void> Function(MethodCall call)? intercept;

  /// 模拟 WM 在 resize 时顺带平移窗口（实测 4600,1300 → 4580,900）
  late Offset? resizeInducedShift;

  /// 模拟窗口 map 时先出现在 pre-map 伪坐标并发出 configure-event（实测 (58,0)）
  late Offset? mapPseudoPosition;

  /// 标题栏去掉后仍残留的高度：插件读到的位置偏小这么多 (实测 37)
  late double staleTitleBar;

  /// 窗口映射过之后，隐藏期间插件的移动不生效，只有大小生效 (实测)
  late bool dropHiddenMoves;

  /// 每次映射那一刻的几何
  late List<Rect> mappedAt;

  /// 每次映射圆点时提交的参数
  late List<Map<String, int>?> capsuleMaps;

  /// 每次映射设置窗口时随映射提交的参数，null 表示只激活
  late List<Map<String, int>?> configurationMaps;

  /// 显示器的工作区，第一个不是主屏
  late List<Rect> workAreas;
  late Offset cursor;

  /// 原生 Wayland 没有全局坐标
  late bool globalPosition;

  /// map 时发出的 configure-event 回调（由测试接到 backend.onWindowMove）
  void Function()? onMapConfigureEvent;

  void installStubs() {
    bounds = const Rect.fromLTWH(
      0,
      0,
      WindowConstants.windowWidth,
      WindowConstants.windowHeight,
    );
    nativeVisible = false;
    nativeMaximized = false;
    focusedReads = 0;
    calls = <String>[];
    boundsCalls = [];
    regions = [];
    intercept = null;
    resizeInducedShift = null;
    mapPseudoPosition = null;
    staleTitleBar = 0;
    dropHiddenMoves = false;
    mappedAt = [];
    capsuleMaps = [];
    configurationMaps = [];
    workAreas = [secondaryWorkArea, primaryWorkArea];
    cursor = const Offset(3000, 700);
    globalPosition = true;

    Rect apply(Map<String, int> args) => Rect.fromLTWH(
        args['x']?.toDouble() ?? bounds.left,
        args['y']?.toDouble() ?? bounds.top,
        args['width']! + .0,
        args['height']! + .0);

    Future<dynamic> handleWindowCall(MethodCall call) async {
      calls.add(call.method);
      if (intercept != null) await intercept!(call);
      switch (call.method) {
        case 'getBounds':
          return <String, dynamic>{
            'x': bounds.left,
            'y': bounds.top - staleTitleBar,
            'width': bounds.width,
            'height': bounds.height,
          };
        case 'setBounds':
          final args = (call.arguments as Map).cast<String, dynamic>();
          boundsCalls.add(args);
          final width = (args['width'] as num?)?.toDouble() ?? bounds.width;
          final height = (args['height'] as num?)?.toDouble() ?? bounds.height;
          var left = (args['x'] as num?)?.toDouble() ?? bounds.left;
          var top = (args['y'] as num?)?.toDouble() ?? bounds.top;
          final isResize = args['width'] != null || args['height'] != null;
          if (isResize && resizeInducedShift != null) {
            left = resizeInducedShift!.dx;
            top = resizeInducedShift!.dy;
          }
          if (dropHiddenMoves && !nativeVisible) {
            left = bounds.left;
            top = bounds.top;
          }
          bounds = Rect.fromLTWH(left, top, width, height);
          return null;
        case 'isVisible':
          return nativeVisible;
        case 'show':
          nativeVisible = true;
          // 真实行为：窗口 map 时先落在 pre-map 伪坐标，并发出 configure-event
          if (mapPseudoPosition != null) {
            bounds = Rect.fromLTWH(
              mapPseudoPosition!.dx,
              mapPseudoPosition!.dy,
              bounds.width,
              bounds.height,
            );
            onMapConfigureEvent?.call();
          }
          return null;
        case 'hide':
          nativeVisible = false;
          return null;
        case 'isFocused':
          return focusedReads-- > 0;
        case 'isMaximized':
          return nativeMaximized;
        case 'isFullScreen':
        case 'isMinimized':
        case 'isPreventClose':
          return false;
        default:
          // ensureInitialized / waitUntilReadyToShow / setAsFrameless /
          // setTitleBarStyle / setAlignment / setAlwaysOnTop / setSkipTaskbar /
          // startDragging ... 一律成功
          return null;
      }
    }

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(wmChannel, handleWindowCall)
      ..setMockMethodCallHandler(const MethodChannel('nextalk/window'),
          (call) async {
        if (call.method == 'showCapsule') {
          calls.add('showCapsule');
          final args = (call.arguments as Map?)?.cast<String, int>();
          if (args != null) bounds = apply(args);
          capsuleMaps.add(args);
          mappedAt.add(bounds);
          return handleWindowCall(const MethodCall('show'));
        }
        if (call.method == 'showConfiguration') {
          calls.add('showConfiguration');
          final args = (call.arguments as Map?)?.cast<String, int>();
          if (args != null) bounds = apply(args);
          configurationMaps.add(args);
          return handleWindowCall(const MethodCall('show'));
        }
        if (call.method == 'setBounds') {
          calls.add('atomicBounds');
          return handleWindowCall(call);
        }
        if (call.method == 'getPosition') {
          calls.add('getPosition');
          if (!globalPosition) return null;
          return {'x': bounds.left.toInt(), 'y': bounds.top.toInt()};
        }
        if (call.method == 'setInputRegion') {
          if (intercept != null) await intercept!(call);
          regions.add((call.arguments as Map?)?.cast<String, dynamic>());
        }
        return null;
      });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(srChannel, (MethodCall call) async {
      if (intercept != null) await intercept!(call);
      switch (call.method) {
        case 'getPrimaryDisplay':
          // 真实行为：没有显示器时插件不回复
          if (workAreas.isEmpty) return Completer<Object?>().future;
          return displayJson(
            'primary',
            workAreas.last,
            workAreas.last,
          );
        case 'getAllDisplays':
          return <String, dynamic>{
            'displays': [
              for (final area in workAreas) displayJson('$area', area, area),
            ],
          };
        case 'getCursorScreenPoint':
          return <String, dynamic>{'dx': cursor.dx, 'dy': cursor.dy};
        default:
          return null;
      }
    });
  }

  void removeStubs() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(const MethodChannel('nextalk/window'), null)
      ..setMockMethodCallHandler(wmChannel, null)
      ..setMockMethodCallHandler(srChannel, null);
  }

  /// 读取 prefs 中的位置键
  Future<(double?, double?)> readStored() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return (
      prefs.getDouble(WindowConstants.positionXKey),
      prefs.getDouble(WindowConstants.positionYKey),
    );
  }

  /// 模拟用户拖动：WM 把窗口移到新位置，随后发来 configure-event
  void simulateUserDrag(FlutterWindowBackend backend, Offset to) {
    bounds = Rect.fromLTWH(to.dx, to.dy, bounds.width, bounds.height);
    backend.onWindowMove();
  }

  /// 模拟原生层的通知
  Future<void> notify(String method) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage('nextalk/window',
            const StandardMethodCodec().encodeMethodCall(MethodCall(method)),
            (_) {});
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  /// 拖动期间应用收不到鼠标事件，松开后鼠标重新进入窗口
  Future<void> releaseMouse() => notify('pointerEntered');

  /// 模拟用户拖动，但事件**经 window_manager 插件的真实分发路径**投递
  ///
  /// 走 `window_manager` 通道的入站 `onEvent`，由插件自己遍历已注册监听者。
  /// 这条路径能捕获 `windowManager.addListener(this)` 被删除的回归 ——
  /// 直接调 `backend.onWindowMove()` 会绕过注册，测不出来。
  Future<void> simulateUserDragViaPlugin(Offset to) async {
    bounds = Rect.fromLTWH(to.dx, to.dy, bounds.width, bounds.height);
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
      wmChannel.name,
      wmChannel.codec.encodeMethodCall(
        const MethodCall('onEvent', {'eventName': 'move'}),
      ),
      (_) {},
    );
  }

  /// 等到防抖必然已经触发
  Future<void> settleDebounce() => Future<void>.delayed(
        FlutterWindowBackend.savePositionDebounce +
            const Duration(milliseconds: 150),
      );

  /// 等到程序化几何变更的抑制窗口结束
  Future<void> settleSuppression() => Future<void>.delayed(
        FlutterWindowBackend.geometrySettleWindow +
            const Duration(milliseconds: 100),
      );

  late FlutterWindowBackend backend;
  FlutterWindowBackend? activeBackend;

  Future<FlutterWindowBackend> createBackend(
    Map<String, Object> initialPrefs,
  ) async {
    SharedPreferences.setMockInitialValues(initialPrefs);
    installStubs();
    backend = FlutterWindowBackend();
    activeBackend = backend;
    await backend.initialize();
    return backend;
  }

  tearDown(() async {
    // 必须 dispose：否则挂起的防抖 timer 会跨用例存活，
    // 在打桩已被移除后触发 MethodChannel 调用
    final pending = activeBackend;
    activeBackend = null;
    if (pending != null && pending.isInitialized) {
      await pending.dispose();
    }
    onMapConfigureEvent = null;
    removeStubs();
  });

  test('设置窗口记忆尺寸，与胶囊位置独立并在重新打开时恢复', () async {
    final backend = await createBackend({});
    backend.configurationMode = true;
    await backend.prepareConfigurationSize();
    await backend.show();
    bounds = const Rect.fromLTWH(300, 200, 900, 700);
    await backend.hide();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getDouble(SettingsWindowGeometry.widthKey), 900);
    expect(prefs.getDouble(SettingsWindowGeometry.heightKey), 700);
    expect(await readStored(), (null, null));
    backend.configurationMode = false;
    await backend.setSize(400, 120);
    backend.configurationMode = true;
    await backend.prepareConfigurationSize();
    await backend.show();
    expect(bounds.size, const Size(900, 700));
  });

  test('设置窗口的位置、大小和最小尺寸随映射一次提交', () async {
    final backend = await createBackend({
      SettingsWindowGeometry.widthKey: 900.0,
      SettingsWindowGeometry.heightKey: 700.0,
    });
    backend.configurationMode = true;
    await backend.prepareConfigurationSize();
    calls.clear();
    await backend.show();
    final at = Alignment.center
        .inscribe(const Size(900, 700), primaryWorkArea)
        .topLeft;
    expect(configurationMaps, [
      {
        'x': at.dx.round(),
        'y': at.dy.round(),
        'width': 900,
        'height': 700,
        'minWidth': 420,
        'minHeight': 360,
      }
    ]);
    // 插件的这些调用在引擎的任务批次里分配大小，3.32.5 会冻结
    for (final method in ['setBounds', 'focus', 'restore', 'setMinimumSize']) {
      expect(calls, isNot(contains(method)));
    }

    // 已经打开时只激活，不改用户调整过的位置和大小
    bounds = const Rect.fromLTWH(2700, 100, 1000, 720);
    await backend.show();
    expect(configurationMaps.last, isNull);
    expect(bounds, const Rect.fromLTWH(2700, 100, 1000, 720));
    await backend.hide();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getDouble(SettingsWindowGeometry.widthKey), 1000);
  });

  test('设置窗口的大小和位置用同一块屏：主屏大，鼠标在小屏', () async {
    const small = Rect.fromLTWH(0, 32, 1024, 568);
    const large = Rect.fromLTWH(1024, 0, 3840, 2160);
    for (final (at, area) in [
      (const Offset(500, 300), small),
      // 小屏的顶栏不在工作区里，也算小屏
      (const Offset(500, 10), small),
      (const Offset(3000, 700), large),
    ]) {
      final backend = await createBackend({
        SettingsWindowGeometry.widthKey: 1600.0,
        SettingsWindowGeometry.heightKey: 1200.0,
      });
      workAreas = [small, large];
      cursor = at;
      backend.configurationMode = true;
      final queries = <String>[];
      intercept = (call) async {
        queries.add(call.method);
      };
      await backend.prepareConfigurationSize();
      expect(queries, ['getAllDisplays', 'getCursorScreenPoint']);
      intercept = null;
      await backend.show();
      expect(area.expandToInclude(bounds), area, reason: '鼠标在 $at');
      expect(bounds.center.dx, area.center.dx);
      expect(configurationMaps.single!['minHeight'],
          SettingsWindowGeometry.minimum(area.size).height);
      // 为了放进小屏缩小的尺寸不是用户调的，回到大屏还用原来的
      await backend.hide();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getDouble(SettingsWindowGeometry.widthKey), 1600);
      expect(prefs.getDouble(SettingsWindowGeometry.heightKey), 1200);
      await backend.dispose();
    }
  });

  test('原生 Wayland 不知道鼠标在哪里，设置窗口的大小按主屏算', () async {
    SharedPreferences.setMockInitialValues({});
    installStubs();
    globalPosition = false;
    workAreas = [const Rect.fromLTWH(0, 0, 1024, 600), primaryWorkArea];
    cursor = Offset.zero;
    backend = activeBackend = FlutterWindowBackend();
    await backend.initialize();
    backend.configurationMode = true;
    await backend.prepareConfigurationSize();
    await backend.show();
    expect(bounds.size, SettingsWindowGeometry.initial(primaryWorkArea.size));
    expect(configurationMaps.single!.keys, isNot(contains('x')));
  });

  test('收起超时之后才返回：设置窗口仍用自己的大小', () async {
    await createBackend({});
    await backend.show();
    await backend.expandCard();
    final gate = Completer<void>();
    intercept = (call) async {
      if (call.method == 'setBounds') await gate.future;
    };
    await backend.hide();
    backend.configurationMode = true;
    await backend.prepareConfigurationSize();
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await backend.show();
    expect(bounds.size, SettingsWindowGeometry.initial(primaryWorkArea.size));
  });

  test('查不到显示器时设置窗口仍能打开，位置交给窗口管理器', () async {
    final backend = await createBackend({});
    intercept = (call) async {
      if (call.method.startsWith('get') && call.method.contains('Display')) {
        throw PlatformException(code: 'x');
      }
    };
    backend.configurationMode = true;
    await backend.prepareConfigurationSize();
    await backend.show();
    expect(backend.isVisible, isTrue);
    expect(configurationMaps.single!.keys, isNot(contains('x')));
    expect(configurationMaps.single!['minWidth'], 420);
  });

  test('最大化窗口关闭时不把全屏尺寸写入普通设置尺寸', () async {
    final backend = await createBackend({
      SettingsWindowGeometry.widthKey: 880.0,
      SettingsWindowGeometry.heightKey: 650.0,
    });
    backend.configurationMode = true;
    await backend.prepareConfigurationSize();
    await backend.show();
    nativeMaximized = true;
    bounds = primaryWorkArea;
    await backend.hide();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getDouble(SettingsWindowGeometry.widthKey), 880);
    expect(prefs.getDouble(SettingsWindowGeometry.heightKey), 650);
  });

  test('设置隐藏等待焦点释放后才允许重新映射胶囊', () async {
    final backend = await createBackend({});
    backend.configurationMode = true;
    await backend.show();
    calls.clear();
    focusedReads = 2;
    await backend.hide();
    expect(calls.where((call) => call == 'isFocused'), hasLength(3));
    backend.configurationMode = false;
    await backend.show();
    expect(calls.lastIndexOf('showCapsule'),
        greaterThan(calls.lastIndexOf('isFocused')));
  });

  test('胶囊使用不激活的原生显示，不调用普通窗口恢复或聚焦', () async {
    final backend = await createBackend({});
    calls.clear();
    await backend.show();
    expect(calls, contains('showCapsule'));
    expect(calls, isNot(contains('restore')));
    expect(calls, isNot(contains('focus')));
    expect(calls, isNot(contains('isMinimized')));
  });

  test('重复录音请求每次激活设置窗口，携带一次性 token', () async {
    final backend = await createBackend({});
    backend.configurationMode = true;
    final requests = <MethodCall>[];
    const channel = MethodChannel('nextalk/window');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      requests.add(call);
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));
    await backend.presentConfigurationAttention(activationToken: 'token-1');
    await backend.presentConfigurationAttention();
    expect(requests.map((call) => call.method),
        ['presentConfigurationAttention', 'presentConfigurationAttention']);
    expect(requests.first.arguments['activationToken'], 'token-1');
    expect(requests.last.arguments['activationToken'], isNull);
    expect(backend.isVisible, true);
    backend.configurationMode = false;
    await backend.presentConfigurationAttention();
    expect(requests, hasLength(2));
  });

  test('设置窗口不恢复或覆盖胶囊坐标，关闭不销毁后端', () async {
    final backend = await createBackend({
      WindowConstants.positionXKey: 3000.0,
      WindowConstants.positionYKey: 900.0,
    });
    backend.configurationMode = true;
    await backend.setSize(720, 680);
    bounds = const Rect.fromLTWH(300, 100, 720, 680);
    calls.clear();
    await backend.show();
    expect(calls.where((e) => e == 'show').length, 1);
    expect(bounds.topLeft, isNot(const Offset(3000, 900)));
    expect(bounds.size, const Size(720, 680));
    await Future<void>.delayed(FlutterWindowBackend.geometrySettleWindow);
    backend.onWindowMove();
    await backend.hide();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getDouble(WindowConstants.positionXKey), 3000.0);
    expect(prefs.getDouble(WindowConstants.positionYKey), 900.0);
    var closed = false;
    backend.onConfigurationClose = () => closed = true;
    backend.onWindowClose();
    expect(closed, true);
    expect(backend.isInitialized, true);
    backend.configurationMode = false;
    await backend.setSize(400, 120);
    await backend.show();
    expect(bounds.topLeft, const Offset(3000, 900));
  });

  test('初始化保持隐藏，不先显示胶囊再隐藏', () async {
    await createBackend({});
    expect(calls, isNot(contains('show')));
  });

  group('事件订阅注册 (真实接线)', () {
    test('initialize() 必须把自己注册为 window_manager 监听者', () async {
      final before = windowManager.listeners.length;
      await createBackend({});

      expect(
        windowManager.listeners,
        contains(backend),
        reason: '缺少 windowManager.addListener(this) 时应用收不到任何 move 事件，'
            '位置永不保存',
      );
      expect(windowManager.listeners.length, before + 1);
    });

    test('dispose() 必须注销监听者，避免跨实例泄漏', () async {
      await createBackend({});
      expect(windowManager.listeners, contains(backend));

      await backend.dispose();
      expect(windowManager.listeners, isNot(contains(backend)));
    });

    test('经插件真实分发的 move 事件能落盘（覆盖注册链路）', () async {
      await createBackend({});
      await backend.show();
      await settleSuppression();

      // 不直接调 backend.onWindowMove()，而是从通道投递 onEvent，
      // 由 window_manager 自己分发给已注册的监听者
      await simulateUserDragViaPlugin(const Offset(3800, 1180));
      await settleDebounce();

      expect(
        await readStored(),
        (3800.0, 1180.0),
        reason: '事件必须经由 addListener 注册的分发路径抵达 backend',
      );
    });
  });

  group('拖动后位置记忆 (真实接线)', () {
    test('连续多次 onWindowMove 只落盘一次，且为最后坐标', () async {
      await createBackend({
        'flutter.${WindowConstants.positionXKey}': 3000.0,
        'flutter.${WindowConstants.positionYKey}': 1000.0,
      });
      await backend.show();
      await settleSuppression();

      // 只统计这段窗口内的 getPosition —— 保存位置是此刻唯一的调用方
      calls.clear();

      simulateUserDrag(backend, const Offset(3100, 1100));
      simulateUserDrag(backend, const Offset(3200, 1200));
      simulateUserDrag(backend, const Offset(3297, 1036));
      await settleDebounce();

      final saveReads = calls.where((c) => c == 'getPosition').length;
      expect(saveReads, 1, reason: '一次拖动的连续 move 事件必须合并为一次写入');

      expect(await readStored(), (3297.0, 1036.0));
    });

    test('防抖窗口内退出应用，拖动后的位置仍然落盘', () async {
      await createBackend({});
      await backend.show();
      await settleSuppression();

      simulateUserDrag(backend, const Offset(3400, 1150));
      // 不等防抖，立刻退出
      await backend.dispose();

      expect(await readStored(), (3400.0, 1150.0));
    });

    for (final card in [false, true]) {
      test('${card ? '放大成卡片' : '显示圆点'}后马上拖动，又马上隐藏：位置记住', () async {
        await createBackend({});
        await backend.show();
        if (card) await backend.expandCard();
        final from = bounds.topLeft;
        await backend.startDragging();
        simulateUserDrag(backend, from + const Offset(-300, -200));
        await backend.hide();
        expect(await readStored(), (
          expectedDefaultPosition.dx - 300,
          expectedDefaultPosition.dy - 200
        ));
      });
    }

    test('拖动结束后，程序改变大小引起的移动仍然不存', () async {
      await createBackend({});
      await backend.show();
      await backend.startDragging();
      simulateUserDrag(backend, const Offset(3000, 600));
      await releaseMouse();
      await settleDebounce();
      expect(await readStored(), (3000.0, 600.0));
      resizeInducedShift = const Offset(2980, 400);
      await backend.expandCard();
      backend.onWindowMove();
      await settleDebounce();
      await backend.hide();
      expect(await readStored(), (3000.0, 600.0));
    });

    test('按住圆点却没有移动，之后放大引起的移动不存', () async {
      await createBackend({});
      await backend.show();
      await settleSuppression();
      await backend.startDragging();
      await releaseMouse();
      resizeInducedShift = const Offset(2980, 400);
      await backend.expandCard();
      backend.onWindowMove();
      await backend.hide();
      expect(await readStored(), (null, null));
    });

    for (final upward in [false, true]) {
      for (final pause in [false, true]) {
        for (final hideAtOnce in [false, true]) {
          test(
              '拖动${pause ? '停顿后' : '途中'}窗口向${upward ? '上' : '下'}放大，'
              '继续拖动后松开${hideAtOnce ? '又马上隐藏' : ''}：记住最后的位置', () async {
            await createBackend({});
            await backend.show();
            await backend.startDragging();
            final from = Offset(3000, upward ? 1200 : 600);
            simulateUserDrag(backend, from);
            if (pause) await settleDebounce();
            await backend.expandCard();
            expect(backend.cardUpward.value, upward);
            simulateUserDrag(backend, bounds.topLeft + const Offset(-200, -100));
            await releaseMouse();
            if (hideAtOnce) {
              await backend.hide();
            } else {
              await settleDebounce();
            }
            expect(await readStored(), (from.dx - 200, from.dy - 100));
          });
        }
      }
    }

    test('没有拖动过：显示再久再隐藏也不写入位置', () async {
      await createBackend({});
      await backend.show();
      await settleSuppression();
      await backend.hide();
      expect(await readStored(), (null, null));
    });

    test('hide() 返回后 prefs 已含隐藏前的最新坐标', () async {
      await createBackend({});
      await backend.show();
      await settleSuppression();

      simulateUserDrag(backend, const Offset(3500, 1240));
      // 不等防抖直接隐藏
      await backend.hide();

      expect(await readStored(), (3500.0, 1240.0));
      expect(backend.isVisible, isFalse);
    });
  });

  group('保存守卫 (真实接线)', () {
    test('隐藏态调用 flushPendingSave() 不改动 prefs', () async {
      await createBackend({});
      await backend.show();
      await settleSuppression();
      simulateUserDrag(backend, const Offset(3600, 1300));
      await backend.hide();
      final saved = await readStored();

      // 隐藏后窗口坐标读数不可信（Wayland 下会退化为 0,0）
      bounds = const Rect.fromLTWH(
        0,
        0,
        WindowConstants.windowWidth,
        WindowConstants.windowHeight,
      );
      await backend.flushPendingSave();

      expect(await readStored(), saved);
      expect(saved, (3600.0, 1300.0));
    });

    test('隐藏态的移动事件也不会写入', () async {
      await createBackend({});
      await backend.show();
      await settleSuppression();
      simulateUserDrag(backend, const Offset(3700, 1200));
      await backend.hide();

      simulateUserDrag(backend, const Offset(0, 0));
      await settleDebounce();

      expect(await readStored(), (3700.0, 1200.0));
    });
  });

  group('程序化几何变更不污染位置记忆 (真实接线)', () {
    test('setSize() 引发的 WM 平移不被当成用户位置', () async {
      await createBackend({});
      await backend.show();
      await settleSuppression();

      simulateUserDrag(backend, const Offset(4600, 1300));
      await settleDebounce();
      expect(await readStored(), (4600.0, 1300.0), reason: '前置条件：用户位置已落盘');

      // 实测行为：resize 后 WM 把窗口平移到 4580,900
      resizeInducedShift = const Offset(4580, 900);
      await backend.setSize(
        WindowConstants.initWizardWidth,
        WindowConstants.initWizardHeight,
      );
      // 真实环境里 resize 之后 configure-event 才到达
      backend.onWindowMove();
      await settleDebounce();

      expect(
        await readStored(),
        (4600.0, 1300.0),
        reason: '程序化 resize 造成的平移不是用户意图，不得覆盖已记录的位置',
      );
    });

    test('setSize() 后窗口尺寸参与后续位置计算', () async {
      await createBackend({});
      await backend.setSize(
        WindowConstants.initWizardWidth,
        WindowConstants.initWizardHeight,
      );

      expect(
        backend.windowSize,
        const Size(
          WindowConstants.initWizardWidth,
          WindowConstants.initWizardHeight,
        ),
      );
    });

    test('show() 时窗口 map 到 pre-map 伪坐标，该伪坐标不得写入 prefs', () async {
      // 实测缺陷：show() 时窗口先出现在 (58,0) 并触发 configure-event，
      // 若把它当用户位置落盘，prefs 会被伪值覆盖（窗口在 3669,1240、prefs 却是 58,0）
      await createBackend({
        'flutter.${WindowConstants.positionXKey}': 3297.0,
        'flutter.${WindowConstants.positionYKey}': 1036.0,
      });

      mapPseudoPosition = const Offset(58, 0);
      onMapConfigureEvent = () => backend.onWindowMove();

      await backend.show();
      await settleDebounce();

      expect(
        await readStored(),
        (3297.0, 1036.0),
        reason: 'pre-map 伪坐标 (58,0) 绝不能覆盖用户位置',
      );
      expect(bounds.topLeft, const Offset(3297, 1036));
    });

    test('存量脏值 + pre-map 伪坐标：不得把伪坐标写回 prefs', () async {
      await createBackend({
        'flutter.${WindowConstants.positionXKey}': 0.0,
        'flutter.${WindowConstants.positionYKey}': 0.0,
      });

      mapPseudoPosition = const Offset(58, 0);
      onMapConfigureEvent = () => backend.onWindowMove();

      await backend.show();
      await settleDebounce();

      // 脏值键被清除，且没有被 (58,0) 顶替
      expect(await readStored(), (null, null));
      expect(bounds.topLeft, expectedDefaultPosition);
    });

    test('setSize() 后在静置窗内 hide()：WM 平移后的伪坐标不得落盘', () async {
      await createBackend({});
      await backend.show();
      await settleSuppression();

      simulateUserDrag(backend, const Offset(4600, 1300));
      await settleDebounce();
      expect(await readStored(), (4600.0, 1300.0), reason: '前置条件：用户位置已落盘');

      // 程序化 resize，WM 顺带把窗口平移到 4580,900
      resizeInducedShift = const Offset(4580, 900);
      await backend.setSize(
        WindowConstants.windowWidth,
        WindowConstants.cardWindowHeight,
      );

      // 关键：不等静置窗结束就 hide() —— 这条路径完全绕过防抖，
      // 直达 flushPendingSave()
      await backend.hide();

      expect(
        await readStored(),
        (4600.0, 1300.0),
        reason: '没有用户拖动，hide() 不能把 WM 平移坐标当用户位置',
      );
    });

    test('拖动后立刻 setSize()：用户位置仍被保住（抑制不误伤真实拖动）', () async {
      await createBackend({});
      await backend.show();
      await settleSuppression();

      // 拖动后不等防抖就触发程序化 resize
      simulateUserDrag(backend, const Offset(2700, 600));
      resizeInducedShift = const Offset(2680, 400);
      await backend.setSize(
        WindowConstants.windowWidth,
        WindowConstants.cardWindowHeight,
      );

      expect(
        await readStored(),
        (2700.0, 600.0),
        reason: '进入抑制前必须先落盘挂起的用户拖动，这个顺序不能被守卫破坏',
      );
    });

    test('setSize() 变大后溢出工作区时按新尺寸回钳', () async {
      await createBackend({});
      await backend.show();
      await settleSuppression();

      // 贴近主屏工作区下沿：400x120 合法，540x540 会越过下边缘
      final nearBottom = Offset(
        primaryWorkArea.left + 100,
        primaryWorkArea.bottom - WindowConstants.windowHeight - 10,
      );
      simulateUserDrag(backend, nearBottom);
      await settleDebounce();

      await backend.setSize(
        WindowConstants.initWizardWidth,
        WindowConstants.initWizardHeight,
      );

      // 回钳后向导窗口必须完整落在工作区内，按钮可点
      expect(
        bounds.bottom,
        lessThanOrEqualTo(primaryWorkArea.bottom),
        reason: '向导窗口下沿不得越过工作区下边缘，否则按钮点不到',
      );
      expect(
        WindowConstants.isValidPosition(
          bounds.left,
          bounds.top,
          workAreas: [secondaryWorkArea, primaryWorkArea],
          size: backend.windowSize,
        ),
        isTrue,
      );
      // 用户原位置不被回钳动作覆盖
      expect(await readStored(), (nearBottom.dx, nearBottom.dy));
    });
  });

  group('卡片窗口 (真实接线)', () {
    const dotSize = WindowConstants.defaultWindowSize;
    const cardSize = WindowConstants.cardWindowSize;
    const middle = Offset(3000, 500);
    final bottom = Offset(3000, primaryWorkArea.bottom - dotSize.height - 10);

    Map<String, Object> saved(Offset at) => {
          WindowConstants.positionXKey: at.dx,
          WindowConstants.positionYKey: at.dy,
        };

    /// 显示圆点并等抑制窗口结束
    Future<void> showDot(Offset at) async {
      await createBackend(saved(at));
      await backend.show();
      await settleSuppression();
      boundsCalls.clear();
    }

    /// 等隐藏之后的收起完成
    Future<void> settleCollapse() =>
        Future<void>.delayed(const Duration(milliseconds: 20));

    for (final (name, at, shift) in [
      ('向下', middle, Offset.zero),
      ('向上', bottom, const Offset(0, -160)),
    ]) {
      group(name, () {
        final upward = shift != Offset.zero;

        test('一次调用同时改变位置和大小，隐藏后恢复，保存的坐标不变', () async {
          await showDot(at);
          expect(await backend.expandCard(), upward);
          expect(backend.cardUpward.value, upward);
          expect(bounds, (at + shift) & cardSize);
          expect(boundsCalls, hasLength(1),
              reason: '分两次改变会有一帧位置或大小不对');

          await settleSuppression();
          await backend.hide();
          await settleCollapse();
          expect(bounds, at & dotSize);
          expect(backend.windowSize, dotSize);
          expect(backend.cardUpward.value, isFalse);
          expect(await readStored(), (at.dx, at.dy));

          await backend.show();
          expect(bounds, at & dotSize);
        });

        test('展开期间拖动，保存对应的圆点位置', () async {
          await showDot(at);
          await backend.expandCard();
          await settleSuppression();
          simulateUserDrag(backend, bounds.topLeft + const Offset(30, 40));
          await settleDebounce();
          expect(await readStored(), (at.dx + 30, at.dy + 40));
          await backend.hide();
          await settleCollapse();
          expect(bounds, (at + const Offset(30, 40)) & dotSize);
          expect(await readStored(), (at.dx + 30, at.dy + 40));
        });

        test('拖动后不等防抖就隐藏或退出，同样保存圆点位置', () async {
          await showDot(at);
          await backend.expandCard();
          await settleSuppression();
          simulateUserDrag(backend, bounds.topLeft + const Offset(30, 40));
          await backend.hide();
          expect(await readStored(), (at.dx + 30, at.dy + 40));

          await backend.show();
          expect(bounds, (at + const Offset(30, 40)) & dotSize);
          await backend.expandCard();
          await settleSuppression();
          simulateUserDrag(backend, bounds.topLeft - const Offset(30, 40));
          await backend.dispose();
          expect(await readStored(), (at.dx, at.dy));
        });
      });
    }

    test('窗口管理器在放大时顺带移动窗口，不影响保存和恢复', () async {
      await showDot(bottom);
      resizeInducedShift = const Offset(2990, 900);
      await backend.expandCard();
      backend.onWindowMove();
      await settleSuppression();
      await settleDebounce();
      resizeInducedShift = null;
      await backend.hide();
      await settleCollapse();
      expect(await readStored(), (bottom.dx, bottom.dy));
      expect(bounds, bottom & dotSize);
    });

    test('没有保存过位置时，展开和收起也不写入位置', () async {
      await createBackend({});
      await backend.show();
      await backend.expandCard();
      await settleSuppression();
      await backend.hide();
      await settleCollapse();
      expect(await readStored(), (null, null));
      expect(bounds, expectedDefaultPosition & dotSize);
    });

    test('显示后马上展开，以恢复的目标为准，不用还没移动到位的坐标', () async {
      await createBackend(saved(bottom));
      await backend.show();
      // 窗口管理器还没处理移动请求
      bounds = const Offset(58, 0) & dotSize;
      expect(await backend.expandCard(), isTrue);
      expect(bounds, (bottom - const Offset(0, 160)) & cardSize);
    });

    test('显示过程中要求展开：等位置恢复后再放大', () async {
      await createBackend(saved(bottom));
      mapPseudoPosition = const Offset(58, 0);
      final showing = backend.show();
      final expanding = backend.expandCard();
      await showing;
      expect(await expanding, isTrue);
      expect(bounds, (bottom - const Offset(0, 160)) & cardSize);
    });

    test('多次要求展开只放大一次', () async {
      await showDot(middle);
      final first = backend.expandCard();
      await Future.wait([first, backend.expandCard()]);
      await backend.expandCard();
      expect(boundsCalls, hasLength(1));
    });

    test('向上展开后再次显示，映射那一刻就在圆点的位置', () async {
      await showDot(bottom);
      dropHiddenMoves = true;
      for (final wait in [0, 500, 0]) {
        await backend.expandCard();
        await backend.hide();
        await Future<void>.delayed(Duration(milliseconds: wait));
        mappedAt.clear();
        await backend.show();
        expect(mappedAt, [bottom & dotSize], reason: '隐藏 $wait ms 后');
      }
    });

    test('拖动圆点后再次显示，映射那一刻就在新位置', () async {
      await showDot(middle);
      dropHiddenMoves = true;
      final to = middle + const Offset(120, 60);
      simulateUserDrag(backend, to);
      await backend.hide();
      mappedAt.clear();
      await backend.show();
      expect(mappedAt, [to & dotSize]);
    });

    test('算不出默认位置时居中，圆点窗口的大小仍然固定', () async {
      await createBackend({});
      workAreas = [Rect.zero];
      await backend.resetPosition();
      bounds = const Rect.fromLTWH(480, 146, 960, 820);
      for (var i = 0; i < 2; i++) {
        await backend.show();
        expect(capsuleMaps.last, {'width': 400, 'height': 120});
        expect(bounds.size, dotSize);
        await backend.hide();
      }
    });

    group('显示器变化', () {
      Future<void> change(List<Rect> areas) async {
        workAreas = areas;
        await notify('displaysChanged');
      }

      const onSecondary = Offset(1000, 900);
      final clamped = WindowConstants.clampToWorkAreas(
          onSecondary.dx, onSecondary.dy, [primaryWorkArea])!;

      test('隐藏时拔掉显示器：映射那一刻就在还有的显示器上，接回后回到原位', () async {
        await showDot(onSecondary);
        await backend.hide();
        await settleCollapse();
        await change([primaryWorkArea]);
        mappedAt.clear();
        await backend.show();
        expect(mappedAt, [clamped & dotSize]);
        // 显示得比抑制窗口久，隐藏时也不能把钳制后的位置存下来
        await settleSuppression();
        await backend.hide();
        expect(await readStored(), (onSecondary.dx, onSecondary.dy));
        await settleCollapse();
        await change([secondaryWorkArea, primaryWorkArea]);
        mappedAt.clear();
        await backend.show();
        expect(mappedAt, [onSecondary & dotSize]);
      });

      for (final movedFirst in [true, false]) {
        test('显示时拔掉显示器，窗口管理器${movedFirst ? '先' : '后'}移动窗口：不当成用户拖动', () async {
          await showDot(onSecondary);
          const relocated = Offset(2700, 800);
          if (movedFirst) simulateUserDrag(backend, relocated);
          await change([primaryWorkArea]);
          if (!movedFirst) simulateUserDrag(backend, relocated);
          // 卡片从窗口现在的位置展开，不用已经没有的位置
          await backend.expandCard();
          expect(bounds.topLeft, relocated);
          await settleSuppression();
          await settleDebounce();
          await backend.hide();
          expect(await readStored(), (onSecondary.dx, onSecondary.dy));
          await settleCollapse();
          await change([secondaryWorkArea, primaryWorkArea]);
          mappedAt.clear();
          await backend.show();
          expect(mappedAt, [onSecondary & dotSize]);
        });
      }

      for (final (released, movedFirst) in [
        (true, true),
        (true, false),
        // 松开时鼠标不在窗口上，收不到通知
        (false, false),
      ]) {
        test(
            '按住圆点没有移动就松开${released ? '' : '，没有收到鼠标回来的通知'}，再拔掉显示器，'
            '窗口管理器${movedFirst ? '先' : '后'}移动窗口：不当成用户拖动', () async {
          await showDot(onSecondary);
          await backend.startDragging();
          if (released) await releaseMouse();
          await settleSuppression();
          const relocated = Offset(2700, 800);
          if (movedFirst) simulateUserDrag(backend, relocated);
          await change([primaryWorkArea]);
          if (!movedFirst) simulateUserDrag(backend, relocated);
          await settleSuppression();
          await settleDebounce();
          await backend.hide();
          expect(await readStored(), (onSecondary.dx, onSecondary.dy));
        });
      }

      test('正在拖动时显示器变化：仍记住松开的位置', () async {
        await showDot(onSecondary);
        await backend.startDragging();
        simulateUserDrag(backend, const Offset(2600, 700));
        await change([primaryWorkArea]);
        simulateUserDrag(backend, const Offset(2800, 600));
        await releaseMouse();
        await backend.hide();
        expect(await readStored(), (2800.0, 600.0));
      });

      test('拔掉显示器后用户拖动过：记住新位置，接回后不回原位', () async {
        await showDot(onSecondary);
        await backend.hide();
        await settleCollapse();
        await change([primaryWorkArea]);
        await backend.show();
        await settleSuppression();
        const to = Offset(3500, 600);
        simulateUserDrag(backend, to);
        await backend.hide();
        expect(await readStored(), (to.dx, to.dy));
        await change([secondaryWorkArea, primaryWorkArea]);
        mappedAt.clear();
        await backend.show();
        expect(mappedAt, [to & dotSize]);
      });

      test('显示卡片期间拔掉显示器：下次映射也在还有的显示器上', () async {
        await showDot(onSecondary);
        await backend.expandCard();
        await change([primaryWorkArea]);
        await backend.hide();
        mappedAt.clear();
        await backend.show();
        expect(mappedAt, [clamped & dotSize]);
      });

      test('启动时没有显示器：照常就绪，接上后映射在默认位置', () async {
        SharedPreferences.setMockInitialValues({});
        installStubs();
        workAreas = [];
        backend = activeBackend = FlutterWindowBackend();
        await backend.initialize().timeout(const Duration(seconds: 2));
        await backend.show().timeout(const Duration(seconds: 2));
        expect(nativeVisible, isTrue);
        await backend.hide();
        backend.configurationMode = true;
        await backend
            .prepareConfigurationSize()
            .timeout(const Duration(seconds: 2));
        await backend.show();
        expect(configurationMaps.single!.keys, isNot(contains('x')));
        await backend.hide();
        backend.configurationMode = false;
        await backend.setSize(dotSize.width, dotSize.height);
        await change([primaryWorkArea]);
        mappedAt.clear();
        await backend.show();
        expect(mappedAt, [expectedDefaultPosition & dotSize]);
      });

      test('按键不等显示器查询', () async {
        await showDot(middle);
        await backend.hide();
        await settleCollapse();
        final queries = <String>[];
        intercept = (call) async {
          queries.add(call.method);
        };
        unawaited(backend.show());
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(queries, contains('show'));
        expect(queries, isNot(contains('getAllDisplays')));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
    });

    test('原生 Wayland：没有全局坐标，始终向下展开，不提交位置', () async {
      SharedPreferences.setMockInitialValues(saved(bottom));
      installStubs();
      globalPosition = false;
      backend = activeBackend = FlutterWindowBackend();
      await backend.initialize();
      for (final wait in [0, 600]) {
        await backend.show();
        await Future<void>.delayed(Duration(milliseconds: wait));
        boundsCalls.clear();
        expect(await backend.expandCard(), isFalse, reason: '显示 $wait ms 后');
        expect(backend.cardUpward.value, isFalse);
        expect(capsuleMaps.last, {'width': 400, 'height': 120});
        expect(boundsCalls, [
          {'width': 400, 'height': 280}
        ]);
        await backend.hide();
        await settleCollapse();
      }
      expect(await readStored(), (bottom.dx, bottom.dy));
    });

    test('打开过设置后插件读到的位置偏小：展开不跳，保存的位置不漂移', () async {
      await showDot(bottom);
      staleTitleBar = 37;
      var at = bottom;
      for (var i = 0; i < 3; i++) {
        await backend.expandCard();
        expect(bounds, (at - const Offset(0, 160)) & cardSize);
        await settleSuppression();
        at -= const Offset(10, 0);
        simulateUserDrag(backend, at - const Offset(0, 160));
        await backend.hide();
        await settleCollapse();
        expect(await readStored(), (at.dx, at.dy));
        await backend.show();
        expect(bounds, at & dotSize);
        await settleSuppression();
        await backend.hide();
        expect(await readStored(), (at.dx, at.dy));
        await backend.show();
        await settleSuppression();
      }
    });

    test('隐藏超过等待上限才完成，期间的显示请求不丢', () async {
      await showDot(bottom);
      await backend.expandCard();
      final gate = Completer<void>();
      intercept = (call) async {
        if (call.method == 'hide') await gate.future;
      };
      final hiding = backend.hide();
      await backend.show().timeout(const Duration(seconds: 2));
      intercept = null;
      gate.complete();
      await hiding;
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(nativeVisible, isTrue);
      expect(backend.isVisible, isTrue);
      expect(backend.contentVisible.value, isTrue);
      expect(bounds, bottom & dotSize);
    });

    test('不等定位的显示：窗口一出现就返回，定位照常完成', () async {
      await createBackend(saved(bottom));
      final placing = Completer<void>();
      var mapped = false;
      intercept = (call) async {
        if (mapped && call.method == 'setBounds') await placing.future;
        if (call.method == 'show') mapped = true;
      };
      final clock = Stopwatch()..start();
      await backend.show(placed: false);
      expect(clock.elapsedMilliseconds, lessThan(45));
      expect(backend.isVisible, isTrue);
      placing.complete();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(bounds, bottom & dotSize);
    });

    test('隐藏超时后又取消显示，窗口保持隐藏', () async {
      await showDot(bottom);
      final gate = Completer<void>();
      intercept = (call) async {
        if (call.method == 'hide') await gate.future;
      };
      final hiding = backend.hide();
      await backend.show();
      final cancelling = backend.hide();
      intercept = null;
      gate.complete();
      await Future.wait([hiding, cancelling]);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(nativeVisible, isFalse);
      expect(backend.isVisible, isFalse);
    });

    group('映射还没返回', () {
      late Completer<void> mapGate;
      late Future<void> showing;

      /// 卡住映射并要求显示，等请求发到原生一侧
      Future<void> startMapping() async {
        await createBackend(saved(bottom));
        mapPseudoPosition = const Offset(58, 0);
        onMapConfigureEvent = () => backend.onWindowMove();
        mapGate = Completer();
        intercept = (call) async {
          if (call.method == 'show') await mapGate.future;
        };
        showing = backend.show();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(nativeVisible, isFalse);
      }

      test('要求隐藏：hide() 马上返回，映射完成后窗口消失，不写入位置', () async {
        await startMapping();
        await backend.hide().timeout(const Duration(milliseconds: 100));
        mapGate.complete();
        await showing;
        await settleDebounce();
        expect(nativeVisible, isFalse);
        expect(backend.isVisible, isFalse);
        expect(backend.contentVisible.value, isFalse);
        expect(await readStored(), (bottom.dx, bottom.dy));

        await backend.show();
        expect(nativeVisible, isTrue);
        expect(backend.contentVisible.value, isTrue);
        expect(bounds, bottom & dotSize);
      });

      test('随后的隐藏卡住也不拖住 show()', () async {
        await startMapping();
        await backend.hide();
        final hideGate = Completer<void>();
        intercept = (call) async {
          if (call.method == 'show') await mapGate.future;
          if (call.method == 'hide') await hideGate.future;
        };
        mapGate.complete();
        await showing.timeout(const Duration(milliseconds: 200));
        hideGate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(nativeVisible, isFalse);
        expect(backend.isVisible, isFalse);
      });

      test('隐藏后又要求显示：只映射一次，窗口留下', () async {
        await startMapping();
        await backend.hide();
        final again = backend.show();
        mapGate.complete();
        await Future.wait([showing, again]);
        await settleCollapse();
        expect(nativeVisible, isTrue);
        expect(backend.isVisible, isTrue);
        expect(backend.contentVisible.value, isTrue);
        expect(mappedAt, hasLength(1));
        expect(bounds, bottom & dotSize);
        await backend.hide();
        expect(nativeVisible, isFalse);
      });

      test('显示、隐藏交替多次：以最后一次为准', () async {
        for (final visible in [true, false]) {
          await startMapping();
          final requests = <Future<void>>[showing];
          for (var i = 0; i < 3; i++) {
            requests
              ..add(backend.hide())
              ..add(backend.show());
          }
          if (!visible) requests.add(backend.hide());
          mapGate.complete();
          await Future.wait(requests);
          await settleCollapse();
          expect(nativeVisible, visible);
          expect(backend.isVisible, visible);
          expect(backend.contentVisible.value, visible);
          await backend.dispose();
        }
      });

      test('正要展开时隐藏：不会放大隐藏的窗口', () async {
        await startMapping();
        final expanding = backend.expandCard();
        await backend.hide();
        mapGate.complete();
        await Future.wait([showing, expanding]);
        await settleCollapse();
        expect(nativeVisible, isFalse);
        expect(bounds.size, dotSize);
      });

      test('映射完成后的隐藏期间又要求显示，窗口最终可见', () async {
        await startMapping();
        await backend.hide();
        mapGate.complete();
        await showing;
        await backend.show();
        await settleCollapse();
        expect(nativeVisible, isTrue);
        expect(backend.isVisible, isTrue);
        expect(backend.contentVisible.value, isTrue);
      });

      test('映射失败后仍能再次显示', () async {
        await startMapping();
        mapGate.completeError(PlatformException(code: 'x'));
        await expectLater(showing, throwsA(isA<PlatformException>()));
        intercept = null;
        await backend.show();
        expect(nativeVisible, isTrue);
      });

      test('映射失败：界面按隐藏处理，下次显示还能放大', () async {
        await startMapping();
        final expanding = backend.expandCard();
        mapGate.completeError(PlatformException(code: 'x'));
        await expectLater(showing, throwsA(isA<PlatformException>()));
        await expanding;
        expect(backend.contentVisible.value, isFalse);
        expect(backend.showRequested, isFalse);
        intercept = null;
        await backend.show();
        await backend.expandCard();
        expect(bounds.size, cardSize);
      });

      test('隐藏后改成设置窗口：先真正隐藏，设置的大小不被圆点覆盖', () async {
        installStubs();
        final service = WindowService.instance;
        SharedPreferences.setMockInitialValues({
          SettingsWindowGeometry.widthKey: 900.0,
          SettingsWindowGeometry.heightKey: 700.0,
        });
        await service.initialize();
        addTearDown(service.dispose);
        mapGate = Completer();
        final hideGate = Completer<void>();
        intercept = (call) async {
          if (call.method == 'show') await mapGate.future;
          if (call.method == 'hide') await hideGate.future;
        };
        showing = service.show();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await service.hide();
        final opening = service
            .setConfigurationMode(true)
            .then((_) => service.show());
        await Future<void>.delayed(const Duration(milliseconds: 20));
        mapGate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        hideGate.complete();
        await opening;
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(nativeVisible, isTrue);
        expect(service.isVisible, isTrue);
        expect(bounds.size, const Size(900, 700));
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getDouble(SettingsWindowGeometry.widthKey), 900);
        expect(prefs.getDouble(SettingsWindowGeometry.heightKey), 700);
        await service.hide();
        await service.setConfigurationMode(false);
      });
    });

    test('放大由一个原生请求同时改变位置和大小', () async {
      await showDot(bottom);
      calls.clear();
      await backend.expandCard();
      expect(calls.where((c) => c.endsWith('Bounds') && c != 'getBounds'),
          ['atomicBounds', 'setBounds'],
          reason: 'setBounds 是假窗口对同一个请求的记录');
      expect(bounds.size, cardSize);
    });

    test('展开未完成时隐藏再显示：最终是圆点大小，位置不漂移', () async {
      for (final method in ['getAllDisplays', 'setBounds']) {
        await showDot(bottom);
        final gate = Completer<void>();
        intercept = (call) async {
          if (call.method == method) await gate.future;
        };
        final expanding = backend.expandCard();
        await settleCollapse();
        await backend.hide();
        final showing = backend.show();
        intercept = null;
        gate.complete();
        await expanding;
        await showing;
        await settleCollapse();
        expect(bounds, bottom & dotSize, reason: method);
        expect(backend.windowSize, dotSize);
        expect(backend.cardUpward.value, isFalse);
        expect(await readStored(), (bottom.dx, bottom.dy));
        // 新的一次仍能展开
        expect(await backend.expandCard(), isTrue);
        expect(bounds.size, cardSize);
        await backend.dispose();
      }
    });

    test('连续多次展开、隐藏、显示，位置不漂移', () async {
      await showDot(bottom);
      for (var i = 0; i < 5; i++) {
        unawaited(backend.expandCard());
        await backend.hide();
        await backend.show();
        await backend.expandCard();
        await backend.hide();
        await backend.show();
      }
      expect(bounds, bottom & dotSize);
      expect(await readStored(), (bottom.dx, bottom.dy));
    });

    test('hide() 不等待收起，show() 等收起完成再映射窗口', () async {
      await showDot(bottom);
      await backend.expandCard();
      final gate = Completer<void>();
      intercept = (call) async {
        if (call.method == 'setBounds') await gate.future;
      };
      await backend.hide().timeout(const Duration(milliseconds: 100));
      expect(nativeVisible, isFalse);

      calls.clear();
      final showing = backend.show();
      await settleCollapse();
      expect(calls, isNot(contains('showCapsule')));
      intercept = null;
      gate.complete();
      await showing;
      expect(nativeVisible, isTrue);
      expect(bounds, bottom & dotSize);
    });

    test('收起一直卡住时，show() 仍在限定时间内返回', () async {
      await showDot(bottom);
      await backend.expandCard();
      final gate = Completer<void>();
      intercept = (call) async {
        if (call.method == 'setBounds') await gate.future;
      };
      await backend.hide();
      await backend.show().timeout(const Duration(seconds: 2));
      expect(nativeVisible, isTrue);
      expect(backend.isVisible, isTrue);
      intercept = null;
      gate.complete();
    });

    test('等待收起期间取消显示，窗口保持隐藏', () async {
      await showDot(bottom);
      await backend.expandCard();
      final gate = Completer<void>();
      intercept = (call) async {
        if (call.method == 'setBounds') await gate.future;
      };
      await backend.hide();
      final showing = backend.show();
      await backend.hide();
      intercept = null;
      gate.complete();
      await showing;
      expect(nativeVisible, isFalse);
      expect(backend.isVisible, isFalse);
    });

    test('隐藏还没完成时再次显示，窗口最终可见', () async {
      await showDot(middle);
      final hiding = backend.hide();
      await backend.show();
      await hiding;
      expect(nativeVisible, isTrue);
      expect(backend.isVisible, isTrue);
    });

    test('放大失败时不抛异常，拖动仍保存真实位置', () async {
      await showDot(bottom);
      intercept = (call) async {
        if (call.method == 'setBounds') throw PlatformException(code: 'x');
      };
      expect(await backend.expandCard(), isFalse);
      intercept = null;
      expect(bounds, bottom & dotSize);
      await settleSuppression();
      simulateUserDrag(backend, bottom - const Offset(50, 60));
      await backend.hide();
      await settleCollapse();
      expect(await readStored(), (bottom.dx - 50, bottom.dy - 60));
    });

    test('显示器查询失败时原地向下展开', () async {
      await showDot(bottom);
      intercept = (call) async {
        if (call.method == 'getAllDisplays') throw PlatformException(code: 'x');
      };
      expect(await backend.expandCard(), isFalse);
      expect(bounds, bottom & cardSize);
    });

    test('收起失败不抛异常，下次显示时补上', () async {
      await showDot(bottom);
      await backend.expandCard();
      intercept = (call) async {
        if (call.method == 'setBounds') throw PlatformException(code: 'x');
      };
      await backend.hide();
      await settleCollapse();
      intercept = null;
      await backend.show();
      expect(bounds, bottom & dotSize);
      expect(backend.windowSize, dotSize);
    });

    test('隐藏时和设置模式下不展开', () async {
      await createBackend(saved(middle));
      expect(await backend.expandCard(), isFalse);
      expect(bounds.size, dotSize);
      backend.configurationMode = true;
      await backend.show();
      boundsCalls.clear();
      expect(await backend.expandCard(), isFalse);
      expect(boundsCalls, isEmpty);
    });

    test('卡片还开着就进入设置：收起先完成，设置尺寸不被覆盖', () async {
      await showDot(bottom);
      await backend.expandCard();
      await backend.hide();
      backend.configurationMode = true;
      await backend.setSize(720, 680);
      await settleCollapse();
      expect(bounds.size, const Size(720, 680));
      expect(backend.windowSize, const Size(720, 680));
    });

    test('内容可见标记：映射前置位，隐藏后清除', () async {
      await createBackend(saved(middle));
      expect(backend.contentVisible.value, isFalse);
      bool? atMap;
      intercept = (call) async {
        if (call.method == 'show') atMap = backend.contentVisible.value;
      };
      await backend.show();
      expect(atMap, isTrue);
      await backend.hide();
      expect(backend.contentVisible.value, isFalse);
    });

    test('show() 等界面清掉旧内容，但不会无限等待', () async {
      await showDot(middle);
      final cleared = Completer<void>();
      backend.onHidden = () => cleared.future;
      await backend.hide();
      calls.clear();
      final showing = backend.show();
      await settleCollapse();
      expect(calls, isNot(contains('showCapsule')));
      cleared.complete();
      await showing;
      expect(calls, contains('showCapsule'));

      backend.onHidden = () => Completer<void>().future;
      await backend.hide();
      await backend.show().timeout(const Duration(seconds: 2));
      expect(nativeVisible, isTrue);
    });

    test('界面一直没清完旧内容：超过上限后再按键不用再等', () async {
      await showDot(middle);
      final stuck = Completer<void>();
      backend.onHidden = () => stuck.future;
      await backend.hide();
      await Future<void>.delayed(FlutterWindowBackend.geometryTimeout +
          const Duration(milliseconds: 50));
      final watch = Stopwatch()..start();
      await backend.show();
      expect(watch.elapsedMilliseconds, lessThan(300));
      expect(nativeVisible, isTrue);

      // 上一次迟到的完成不算数：新一次隐藏仍等自己的清理
      final cleared = Completer<void>();
      backend.onHidden = () => cleared.future;
      await backend.hide();
      stuck.complete();
      calls.clear();
      final showing = backend.show();
      await settleCollapse();
      expect(calls, isNot(contains('showCapsule')));
      cleared.complete();
      await showing;
      expect(nativeVisible, isTrue);
      expect(backend.isVisible, isTrue);
    });

    test('隐藏超时，界面也一直没清完：显示请求仍会补上', () async {
      await showDot(middle);
      backend.onHidden = () => Completer<void>().future;
      final gate = Completer<void>();
      intercept = (call) async {
        if (call.method == 'hide') await gate.future;
      };
      final hiding = backend.hide();
      await backend.show();
      intercept = null;
      gate.complete();
      await hiding;
      await Future<void>.delayed(FlutterWindowBackend.geometryTimeout +
          const Duration(milliseconds: 150));
      expect(nativeVisible, isTrue);
      expect(backend.isVisible, isTrue);
    });

    test('点击区域：相同时不重复发送，展开前恢复整窗', () async {
      await showDot(middle);
      const dot = Rect.fromLTWH(152, 12, 96, 96);
      await backend.setInputRegion(dot);
      await backend.setInputRegion(dot);
      expect(regions, [
        {'x': 152, 'y': 12, 'width': 96, 'height': 96}
      ]);
      await backend.expandCard();
      expect(regions, hasLength(2));
      expect(regions.last, isNull);
      // 小数向外取整
      await backend.setInputRegion(const Rect.fromLTRB(10.5, 31.2, 390, 99.1));
      expect(regions.last, {'x': 10, 'y': 31, 'width': 380, 'height': 69});
      await backend.hide();
      await settleCollapse();
      expect(regions.last, isNull);
    });

    test('点击区域：设置失败时退回整窗，设置模式下不限制', () async {
      await showDot(middle);
      intercept = (call) async {
        if (call.method == 'setInputRegion' && call.arguments != null) {
          throw PlatformException(code: 'x');
        }
      };
      await backend.setInputRegion(const Rect.fromLTWH(0, 0, 10, 10));
      expect(regions, [null]);
      intercept = null;
      regions.clear();
      await backend.hide();
      backend.configurationMode = true;
      await backend.setInputRegion(const Rect.fromLTWH(0, 0, 10, 10));
      expect(regions, isEmpty);
    });
  });

  group('存量脏值恢复 (真实接线)', () {
    test('(0,0) 被清键，并把窗口移到工作区底部居中', () async {
      await createBackend({
        'flutter.${WindowConstants.positionXKey}': 0.0,
        'flutter.${WindowConstants.positionYKey}': 0.0,
      });

      // initialize() 内部已跑过一次恢复流程
      expect(await readStored(), (null, null), reason: '(0,0) 脏值必须被清除');
      expect(bounds.topLeft, expectedDefaultPosition);
    });

    test('有效存量坐标被原样恢复，键不被动', () async {
      await createBackend({
        'flutter.${WindowConstants.positionXKey}': 3297.0,
        'flutter.${WindowConstants.positionYKey}': 1036.0,
      });

      expect(bounds.topLeft, const Offset(3297, 1036));
      expect(await readStored(), (3297.0, 1036.0));
    });

    test('越界坐标被钳位到最近工作区，且不删键', () async {
      // 远在所有显示器右下方
      await createBackend({
        'flutter.${WindowConstants.positionXKey}': 9000.0,
        'flutter.${WindowConstants.positionYKey}': 5000.0,
      });

      final stored = await readStored();
      expect(stored, (9000.0, 5000.0), reason: '越界坐标不得从 prefs 删除');

      final clamped = WindowConstants.clampToWorkAreas(
        9000,
        5000,
        [secondaryWorkArea, primaryWorkArea],
      );
      expect(bounds.topLeft, clamped);
      expect(
        WindowConstants.isValidPosition(
          bounds.left,
          bounds.top,
          workAreas: [secondaryWorkArea, primaryWorkArea],
        ),
        isTrue,
      );
    });

    test('prefs 无位置键时落到工作区底部居中', () async {
      await createBackend({});

      expect(bounds.topLeft, expectedDefaultPosition);
      // 底部居中必须落在主显示器内，而不是相邻显示器
      expect(
        WindowConstants.isValidPosition(
          bounds.left,
          bounds.top,
          workAreas: [primaryWorkArea],
        ),
        isTrue,
      );
    });

    test('prefs 存有 NaN 时视为脏值清键，不被钳到任意角落', () async {
      await createBackend({
        'flutter.${WindowConstants.positionXKey}': double.nan,
        'flutter.${WindowConstants.positionYKey}': 500.0,
      });

      expect(await readStored(), (null, null), reason: '非有限值必须与 (0,0) 同样清键');
      expect(
        bounds.topLeft,
        expectedDefaultPosition,
        reason: 'NaN 让所有比较为 false，若不早拦会被钳到第一个工作区的角落',
      );
    });

    test('prefs 存有 Infinity 时同样视为脏值清键', () async {
      await createBackend({
        'flutter.${WindowConstants.positionXKey}': double.infinity,
        'flutter.${WindowConstants.positionYKey}': double.negativeInfinity,
      });

      expect(await readStored(), (null, null));
      expect(bounds.topLeft, expectedDefaultPosition);
    });
  });

  group('退出链落盘 (WindowService 层)', () {
    // ⚠️ 真正保证退出前落盘的是两处 await：
    //   tray_service.dart  → await WindowService.instance.dispose()
    //   window_service.dart→ Future<void> dispose() { await _backend?.dispose(); }
    // 直接调 backend.dispose() 的测试覆盖不到这一层 —— 任一处 await 被去掉，
    // "拖动后立刻退出丢位置"会静默复现而全部测试仍绿。
    tearDown(() async {
      if (WindowService.instance.isInitialized) {
        await WindowService.instance.dispose();
      }
    });

    test('WindowService.dispose() 必须 await 后端 flush，落盘拖动后的位置', () async {
      SharedPreferences.setMockInitialValues({});
      installStubs();
      activeBackend = null; // 本组由 WindowService 持有后端

      await WindowService.instance.initialize();
      await WindowService.instance.show();
      await settleSuppression();

      // 拖动（经插件真实分发），不等防抖直接退出
      await simulateUserDragViaPlugin(const Offset(3900, 1210));
      await WindowService.instance.dispose();

      expect(
        await readStored(),
        (3900.0, 1210.0),
        reason: 'dispose() 未 await 后端 flush 时，防抖窗口内退出会丢掉位置',
      );
      expect(WindowService.instance.isInitialized, isFalse);
    });

    test('WindowService.dispose() 返回的 Future 完成后写入已确定', () async {
      SharedPreferences.setMockInitialValues({});
      installStubs();
      activeBackend = null;

      await WindowService.instance.initialize();
      await WindowService.instance.show();
      await settleSuppression();
      await simulateUserDragViaPlugin(const Offset(3100, 980));

      // 模拟 tray_service._exitApp() 的调用形态：await 之后立即 exit(0)，
      // 因此 await 返回时写入必须已经完成，不能只是"已发起"
      final disposal = WindowService.instance.dispose();
      expect(disposal, isA<Future<void>>());
      await disposal;

      expect(await readStored(), (3100.0, 980.0));
    });

    test('WindowService 的展开、收起和设置模式的点击区域', () async {
      SharedPreferences.setMockInitialValues({
        WindowConstants.positionXKey: 3000.0,
        WindowConstants.positionYKey: 1300.0,
      });
      installStubs();
      activeBackend = null;
      final service = WindowService.instance;
      await service.initialize();
      expect(service.contentVisible.value, isFalse);
      await service.show();
      expect(service.contentVisible.value, isTrue);
      expect(await service.expandCard(), isTrue);
      expect(service.cardUpward.value, isTrue);
      expect(bounds, const Rect.fromLTWH(3000, 1140, 400, 280));
      await service.collapseCard();
      expect(bounds, const Rect.fromLTWH(3000, 1300, 400, 120));

      const dot = Rect.fromLTWH(152, 12, 96, 96);
      await service.setInputRegion(dot);
      await service.hide();
      var resizable = true;
      intercept = (call) async {
        if (call.method == 'setResizable') {
          resizable = (call.arguments as Map)['isResizable'] as bool;
        }
      };
      await service.setConfigurationMode(true);
      expect(regions.last, isNull);
      await service.setConfigurationMode(false);
      expect(resizable, isTrue, reason: '不可缩放的窗口要分两步才能放大');
      await service.setInputRegion(dot);
      expect(regions.last, isNotNull);
    });
  });
}
