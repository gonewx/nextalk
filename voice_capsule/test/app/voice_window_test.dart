import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:voice_capsule/app/nextalk_app.dart';
import 'package:voice_capsule/constants/settings_constants.dart';
import 'package:voice_capsule/constants/window_constants.dart';
import 'package:voice_capsule/services/audio_capture.dart';
import 'package:voice_capsule/services/audio_device_service.dart';
import 'package:voice_capsule/services/language_service.dart';
import 'package:voice_capsule/services/model_manager.dart';
import 'package:voice_capsule/services/polish/polish_service.dart';
import 'package:voice_capsule/services/tray_service.dart';
import 'package:voice_capsule/services/window_service.dart';
import 'package:voice_capsule/state/capsule_state.dart';
import 'package:voice_capsule/ui/breathing_dot.dart';
import 'package:voice_capsule/ui/settings/settings_window.dart';
import 'package:voice_capsule/ui/voice_card.dart';
import 'package:voice_capsule/ui/voice_orb.dart';

class _ReadyModelManager extends ModelManager {
  @override
  bool isEngineReady(EngineType engineType) => true;
}

/// 真实的 NextalkApp 和 WindowService，只有平台通道是假的；
/// 假窗口改变大小时，界面的尺寸随下一帧改变
void main() {
  const workArea = Rect.fromLTWH(0, 0, 1920, 1080);
  const dotSize = WindowConstants.defaultWindowSize;
  const cardSize = WindowConstants.cardWindowSize;
  const middle = Offset(700, 300);
  const bottom = Offset(700, 940);

  final service = WindowService.instance;
  final card = find.byKey(VoicePanel.cardKey);
  late StreamController<CapsuleStateData> states;
  late Rect bounds;
  late int resizes;
  late List<Rect?> regions;
  late Completer<void>? stuckBounds;
  late Completer<void>? stuckHide;
  late bool finished;
  final fontRequests = <List<String>>[];
  String? installedFont;

  Future<void> finish(WidgetTester tester) async {
    finished = true;
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    await service.dispose();
    await states.close();
  }

  /// 用例中途失败时 finish 不会执行：服务、状态流和卡住的假通道调用要在用例自己的
  /// 假时钟里收拾 (addTearDown 里已经没有假时钟，dispose 会永远等不到)，
  /// 否则下一个用例的 initialize 沿用旧的后端，后面的用例全部卡住
  void windowTest(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      finished = true;
      try {
        await body(tester);
      } catch (_) {
        if (!finished) {
          if (stuckBounds?.isCompleted == false) stuckBounds!.complete();
          if (stuckHide?.isCompleted == false) stuckHide!.complete();
          try {
            await finish(tester);
          } catch (e) {
            // 报告用例自己的失败，不让清理的错误盖掉
            debugPrint('清理失败：$e');
          }
        }
        rethrow;
      }
    });
  }

  Future<void> start(WidgetTester tester, Offset at,
      {int? prewarmFrames, AudioCaptureError? audioError}) async {
    SharedPreferences.setMockInitialValues({
      WindowConstants.positionXKey: at.dx,
      WindowConstants.positionYKey: at.dy,
    });
    states = StreamController.broadcast();
    bounds = Offset.zero & dotSize;
    resizes = 0;
    regions = [];
    stuckBounds = null;
    stuckHide = null;
    finished = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = dotSize;
    addTearDown(tester.view.reset);

    final messenger = tester.binding.defaultBinaryMessenger;
    Future<Object?> handleWindowCall(MethodCall call) async {
      if (call.method == 'getBounds') {
        return {
          'x': bounds.left,
          'y': bounds.top,
          'width': bounds.width,
          'height': bounds.height
        };
      }
      if (call.method == 'hide') await stuckHide?.future;
      if (call.method == 'setBounds') {
        await stuckBounds?.future;
        final args = (call.arguments as Map).cast<String, dynamic>();
        bounds = Rect.fromLTWH(
            (args['x'] as num?)?.toDouble() ?? bounds.left,
            (args['y'] as num?)?.toDouble() ?? bounds.top,
            (args['width'] as num?)?.toDouble() ?? bounds.width,
            (args['height'] as num?)?.toDouble() ?? bounds.height);
        if (args['height'] == cardSize.height) resizes++;
        tester.view.physicalSize = bounds.size;
      }
      return call.method.startsWith('is') ? false : null;
    }

    messenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'), handleWindowCall);
    messenger.setMockMethodCallHandler(const MethodChannel('nextalk/window'),
        (call) async {
      if (call.method == 'setBounds') return handleWindowCall(call);
      if (const {'showCapsule', 'showConfiguration'}.contains(call.method) &&
          call.arguments != null) {
        return handleWindowCall(MethodCall('setBounds', call.arguments));
      }
      if (call.method == 'matchFontFamily') {
        fontRequests.add((call.arguments as List).cast<String>());
        return installedFont;
      }
      if (call.method == 'getPosition') {
        return {'x': bounds.left.toInt(), 'y': bounds.top.toInt()};
      }
      if (call.method == 'setInputRegion') {
        final a = (call.arguments as Map?)?.cast<String, int>();
        regions.add(a == null
            ? null
            : Rect.fromLTWH(a['x']! + .0, a['y']! + .0, a['width']! + .0,
                a['height']! + .0));
      }
      return null;
    });
    final display = {
      'id': '1',
      'name': '1',
      'size': {'width': workArea.width, 'height': workArea.height},
      'visiblePosition': {'dx': 0.0, 'dy': 0.0},
      'visibleSize': {'width': workArea.width, 'height': workArea.height},
      'scaleFactor': 1.0
    };
    messenger.setMockMethodCallHandler(
        const MethodChannel('dev.leanflutter.plugins/screen_retriever'),
        (call) async => switch (call.method) {
              'getCursorScreenPoint' => {'dx': 0.0, 'dy': 0.0},
              'getAllDisplays' => {
                  'displays': [display]
                },
              _ => display,
            });

    await service.initialize();
    // 读取着色器是真实 I/O，完成和通知都要在 runAsync 里等
    await tester.runAsync(VoiceOrb.preload);
    await tester.pumpWidget(NextalkApp(
        stateController: states,
        modelManager: _ReadyModelManager(),
        audioDeviceError: audioError));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    // 启动时在隐藏的窗口里预画圆点和卡片，画完移除
    for (var i = 0; i < (prewarmFrames ?? 200); i++) {
      await tester.pump(const Duration(milliseconds: 16));
      if (prewarmFrames == null &&
          find.byType(VoicePanel).evaluate().isEmpty &&
          !tester.binding.hasScheduledFrame) {
        break;
      }
    }
    addTearDown(() {
      service.preventAutoHide = false;
      LanguageService.instance.localeNotifier.value = const Locale('zh');
    });
  }

  /// 与 HotkeyController._startRecording 相同的顺序：先更新状态，再显示
  Future<void> press(WidgetTester tester) async {
    states.add(CapsuleStateData.warmingUp());
    final showing = service.show();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await showing;
    await tester.pump();
  }

  Future<void> send(WidgetTester tester, CapsuleStateData data,
      {int frames = 4}) async {
    states.add(data);
    for (var i = 0; i < frames; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  Future<void> run(WidgetTester tester, int ms) async {
    for (var i = 0; i < ms; i += 20) {
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  windowTest('隐藏时没有圆点，也不再请求新的帧', (tester) async {
    await start(tester, middle);
    expect(find.byType(VoiceOrb), findsNothing);
    expect(tester.binding.hasScheduledFrame, isFalse);

    await press(tester);
    expect(find.byType(VoiceOrb), findsOneWidget);
    await service.hide();
    await tester.pump();
    await tester.pump();
    expect(find.byType(VoiceOrb), findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
    await finish(tester);
  });

  windowTest('预画每帧都擦干净；直接画到窗口的圆点和卡片分条画，每条都画到', (tester) async {
    await start(tester, middle, prewarmFrames: 0);
    final window = Offset.zero & dotSize;
    final drawn = <Rect>{}, cardBands = <Rect>{};
    final panel = find.byType(VoicePanel);
    for (var i = 0; i < 200; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      if (panel.evaluate().isEmpty) break;
      final erase = tester
          .widgetList<CustomPaint>(
              find.ancestor(of: panel, matching: find.byType(CustomPaint)))
          .firstWhere((paint) => paint.foregroundPainter != null);
      final canvas = TestRecordingCanvas();
      erase.foregroundPainter!.paint(canvas, dotSize);
      final erased = [
        for (final call in canvas.invocations)
          if (call.invocation.memberName == #drawRect)
            call.invocation.positionalArguments.first as Rect
      ];
      final covered = erased.fold(
          Path(),
          (path, rect) => Path.combine(
              PathOperation.union, path, Path()..addRect(rect)));
      for (var y = .5; y < window.height; y++) {
        expect(covered.contains(Offset(.5, y)), isTrue);
        expect(covered.contains(Offset(window.width - .5, y)), isTrue);
      }
      // 只用一块擦掉整个窗口时，直接画到窗口的内容不会真的画
      if (erased.contains(window)) continue;
      final band = tester
          .widget<ClipRect>(
              find.ancestor(of: panel, matching: find.byType(ClipRect)).first)
          .clipper!
          .getClip(dotSize);
      drawn.add(band);
      if (card.evaluate().isNotEmpty) cardBands.add(band);
    }
    expect(panel, findsNothing, reason: '预画完移除');
    expect(drawn, contains(window), reason: '圆点');
    expect(cardBands, isNot(contains(window)), reason: '一次编译全部会占住绘制线程');
    for (var y = .5; y < window.height; y++) {
      expect(cardBands.where((band) => band.contains(Offset(200, y))),
          hasLength(1));
    }
    await finish(tester);
  });

  windowTest('预画途中按键：直接从圆点开始，看不到预画的文字', (tester) async {
    await start(tester, middle, prewarmFrames: 5);
    final sample = find.textContaining('Nextalk');
    expect(sample, findsOneWidget, reason: '隐藏时正在预画');
    expect(find.byType(VoicePanel), findsOneWidget);

    states.add(CapsuleStateData.warmingUp());
    final showing = service.show();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(sample, findsNothing);
      expect(card, findsNothing);
      expect(find.byType(VoiceOrb), findsOneWidget);
    }
    await showing;
    expect(resizes, 0);
    await finish(tester);
  });

  windowTest('预画途中打开设置：不再预画', (tester) async {
    await start(tester, middle, prewarmFrames: 3);
    expect(find.byType(VoicePanel), findsOneWidget, reason: '隐藏时正在预画');
    // 和真实的隐藏窗口一样不出普通帧，只剩预画请求的强制帧
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    addTearDown(() => tester.binding
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    // 设置已经画好，窗口还没有显示
    stuckBounds = Completer();
    TrayService.instance.onShowSettings!();
    await run(tester, 100);
    expect(find.byType(SettingsWindow), findsOneWidget);
    expect(service.isVisible, isFalse);
    expect(tester.binding.hasScheduledFrame, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    stuckBounds!.complete();
    await run(tester, 100);
    expect(service.isVisible, isTrue);
    await finish(tester);
  });

  for (final text in ['', '明天开会']) {
    windowTest('停止录音后平面圆点平滑变小，窗口不变 (文字: ${text.isNotEmpty})',
        (tester) async {
      VoiceOrb.debugReset(asset: 'shaders/missing.frag');
      addTearDown(VoiceOrb.debugReset);
      await start(tester, middle);
      await press(tester);
      await send(tester, CapsuleStateData.listening(text: text));
      await run(tester, 600);
      double size() =>
          tester.widget<BreathingDot>(find.byType(BreathingDot)).size;
      final recording = size();
      final window = bounds;
      final clickable = regions.length;
      states.add(CapsuleStateData.processing(text: text));
      final sizes = <double>{};
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        sizes.add(size());
        expect(bounds, window);
      }
      expect(sizes.length, greaterThan(5), reason: '平滑变化');
      expect(size(), closeTo(recording * 0.85, 1e-9));
      expect(regions, hasLength(clickable));
      await finish(tester);
    });
  }

  for (final (name, at, upward) in [
    ('向下', middle, false),
    ('向上', bottom, true),
  ]) {
    windowTest('$name展开：圆点在屏幕上不动，卡片只在放大后的窗口里出现', (tester) async {
      await start(tester, at);
      await press(tester);
      final dot = at + tester.getCenter(find.byType(VoiceOrb));
      expect(dot, at + const Offset(200, 60));

      states.add(CapsuleStateData.listening(text: '你好'));
      var frames = 0;
      var dotInCardWindow = false;
      while (card.evaluate().isEmpty) {
        dotInCardWindow |= tester
                .getSize(find.byType(VoicePanel))
                .height ==
            cardSize.height;
        expect(frames++, lessThan(8));
        expect(bounds.topLeft + tester.getCenter(find.byType(VoiceOrb)), dot,
            reason: '第 $frames 帧');
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(tester.view.physicalSize, cardSize);
      expect(dotInCardWindow, isTrue, reason: '新尺寸的第一帧只画圆点');
      expect(tester.widget<VoicePanel>(find.byType(VoicePanel)).expandUpward,
          upward);
      await run(tester, 400);
      final rect = tester.getRect(card).shift(bounds.topLeft);
      expect(workArea.expandToInclude(rect), workArea);

      for (final text in ['你好世界', '你好世界今天', '你好世界今天开会']) {
        await send(tester, CapsuleStateData.listening(text: text));
        expect(find.text(text), findsOneWidget);
      }
      await send(tester, CapsuleStateData.processing(text: '你好世界今天开会'));
      await send(tester, CapsuleStateData.polishing(original: '你好世界今天开会'));
      await send(
          tester,
          CapsuleStateData.polishing(
              original: '你好世界今天开会',
              polished: '你好。',
              stage: PolishStage.translating));
      expect(find.text('正在翻译…'), findsOneWidget);
      expect(resizes, 1);
      await finish(tester);
    });
  }

  windowTest('再次按键从圆点开始，没有上一次的文字、大小和位置', (tester) async {
    await start(tester, bottom);
    await press(tester);
    await send(tester, CapsuleStateData.listening(text: '上一次'));
    expect(find.text('上一次'), findsOneWidget);

    // 还停在上一次的状态 (idle 晚于隐藏约 100ms)，立即再次按键
    await send(tester, CapsuleStateData.processing(text: '上一次'));
    await service.hide();
    states.add(CapsuleStateData.warmingUp());
    final showing = service.show();
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.text('上一次'), findsNothing);
      expect(card, findsNothing);
    }
    await showing;
    await tester.pump();
    expect(bounds, bottom & dotSize);
    expect(find.byType(VoiceOrb), findsOneWidget);
    expect(resizes, 1, reason: '旧文字不能触发展开');

    await send(tester, CapsuleStateData.listening(text: '这一次'));
    expect(find.text('这一次'), findsOneWidget);
    expect(resizes, 2);
    await finish(tester);
  });

  windowTest('先显示后发状态：看不到上一次的卡片和圆点', (tester) async {
    for (final old in ['上一次', '']) {
      await start(tester, bottom);
      await press(tester);
      await send(tester, CapsuleStateData.listening(text: old));
      await send(tester, CapsuleStateData.processing(text: old));
      final before = resizes;
      await service.hide();
      await run(tester, 100);

      // 与 HotkeyController._submitTextToFcitx 上屏失败时相同：show() 返回后才有新状态
      final showing = service.show();
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(card, findsNothing);
        expect(find.byType(VoiceOrb), findsNothing);
      }
      await showing;
      expect(resizes, before, reason: '旧文字不能触发展开');

      await send(
          tester,
          CapsuleStateData.error(CapsuleErrorType.socketError,
              preservedText: '没有上屏的文字'));
      expect(card, findsOneWidget);
      expect(find.text('重试提交'), findsOneWidget);
      expect(resizes, before + 1);
      await finish(tester);
    }
  });

  windowTest('隐藏时先发状态再显示：内容不丢，窗口照样放大', (tester) async {
    await start(tester, middle);
    await press(tester);
    await service.hide();
    await run(tester, 100);
    await send(tester, CapsuleStateData.copiedToClipboard(text: '新的文字'));
    final showing = service.show();
    await run(tester, 400);
    await showing;
    expect(find.text('新的文字'), findsOneWidget);
    expect(resizes, 1);
    expect(bounds.size, cardSize);
    await finish(tester);
  });

  windowTest('隐藏还没完成就再次按键：新状态不被清掉', (tester) async {
    await start(tester, middle);
    await press(tester);
    await send(tester, CapsuleStateData.listening(text: '上一次'));
    stuckHide = Completer();
    final hiding = service.hide();
    await tester.pump();
    states.add(CapsuleStateData.warmingUp());
    final showing = service.show();
    await tester.pump(const Duration(milliseconds: 16));
    stuckHide!.complete();
    await run(tester, 200);
    await Future.wait([hiding, showing]);
    await tester.pump();
    expect(card, findsNothing);
    expect(tester.widget<VoiceOrb>(find.byType(VoiceOrb)).phase,
        OrbPhase.preparing);
    await finish(tester);
  });

  windowTest('隐藏超过等待上限，补显示时保留期间的新内容', (tester) async {
    await start(tester, middle);
    await press(tester);
    stuckHide = Completer();
    final hiding = service.hide();
    await tester.pump();
    states.add(CapsuleStateData.warmingUp());
    final showing = service.show();
    await run(tester, 600);
    await showing;
    await send(tester, CapsuleStateData.error(CapsuleErrorType.audioDeviceBusy));
    stuckHide!.complete();
    await run(tester, 600);
    await hiding;
    expect(card, findsOneWidget);
    expect(find.text('刷新检测'), findsOneWidget);
    await finish(tester);
  });

  for (final (name, data) in [
    (
      '错误',
      CapsuleStateData.error(CapsuleErrorType.socketError, preservedText: '文字')
    ),
    ('未检测到麦克风', CapsuleStateData.error(CapsuleErrorType.audioNoDevice)),
    ('已复制', CapsuleStateData.copiedToClipboard(text: '文字')),
  ]) {
    windowTest('停留的卡片不再请求帧，重试后恢复 ($name)', (tester) async {
      await start(tester, middle);
      await press(tester);
      await send(tester, CapsuleStateData.listening(text: '文字'));
      await send(tester, data);
      await run(tester, 1600);
      expect(card, findsOneWidget);
      expect(tester.binding.transientCallbackCount, 0);
      expect(tester.binding.hasScheduledFrame, isFalse);

      await send(tester, CapsuleStateData.warmingUp());
      await run(tester, 400);
      expect(tester.binding.transientCallbackCount, greaterThan(0));
      await finish(tester);
    });
  }

  windowTest('窗口可见时重试：回到圆点，位置不变，不再缩放窗口', (tester) async {
    await start(tester, bottom);
    await press(tester);
    final dot = bottom + const Offset(200, 60);
    await send(tester, CapsuleStateData.error(CapsuleErrorType.audioDeviceBusy));
    expect(card, findsOneWidget);
    expect(service.preventAutoHide, isTrue);

    await send(tester, CapsuleStateData.warmingUp());
    expect(card, findsNothing);
    expect(service.preventAutoHide, isFalse);
    expect(bounds.topLeft + tester.getCenter(find.byType(VoiceOrb)), dot);
    expect(regions.last!.shift(bounds.topLeft).center, dot);
    await send(tester, CapsuleStateData.listening(text: '你好'));
    expect(find.text('你好'), findsOneWidget);
    expect(resizes, 1);
    await finish(tester);
  });

  windowTest('放大一直没有完成：卡片和按钮照样出现，用整窗接收点击', (tester) async {
    await start(tester, middle);
    await press(tester);
    stuckBounds = Completer();
    await send(tester, CapsuleStateData.error(CapsuleErrorType.audioDeviceBusy));
    expect(card, findsNothing);
    await run(tester, 1000);
    expect(card, findsOneWidget);
    expect(find.text('刷新检测'), findsOneWidget);
    expect(regions.last, isNull);
    await finish(tester);
  });

  windowTest('点击区域跟随圆点和卡片，大小不变时不重复设置', (tester) async {
    await start(tester, middle);
    await press(tester);
    expect(regions.single!.center, const Offset(200, 60));
    expect(regions.single!.width, inInclusiveRange(70, 120));

    await send(tester, CapsuleStateData.listening(text: '一'));
    await run(tester, 400);
    expect(regions.last, tester.getRect(card));
    final count = regions.length;
    await send(tester, CapsuleStateData.listening(text: '一二'));
    await send(tester, CapsuleStateData.listening(text: '一二三'));
    expect(regions, hasLength(count));

    await send(tester, CapsuleStateData.listening(text: '很长的一句话' * 10));
    await run(tester, 400);
    expect(regions, hasLength(count + 1));
    expect(regions.last, tester.getRect(card));
    await finish(tester);
  });

  // 主题列出的每种字体、每个字重都要在系统里查一遍，字体多的系统每次约 100 ms，
  // 启动后不久按键和第一次打开设置都会卡住
  for (final font in ['Cantarell', null]) {
    windowTest('界面只用一种已安装的字体 ($font)', (tester) async {
      installedFont = font;
      addTearDown(() => installedFont = null);
      fontRequests.clear();
      await start(tester, middle);
      final original = ThemeData.dark().textTheme.bodyMedium!;
      expect(fontRequests, [
        [original.fontFamily, ...?original.fontFamilyFallback]
      ]);
      final theme = Theme.of(tester.element(find.byType(Scaffold))).textTheme;
      for (final style in [
        theme.bodyMedium!,
        theme.labelLarge!,
        theme.titleMedium!,
        theme.headlineSmall!
      ]) {
        expect(style.fontFamily, font ?? original.fontFamily);
        expect(style.fontFamilyFallback,
            font == null ? original.fontFamilyFallback : isEmpty);
      }
      await finish(tester);
    });
  }

  windowTest('错误按钮都在点击区域内', (tester) async {
    for (final at in [middle, bottom]) {
      await start(tester, at);
      await press(tester);
      await send(
          tester,
          CapsuleStateData.error(CapsuleErrorType.socketError,
              preservedText: '没有上屏的文字'));
      await run(tester, 400);
      for (final label in ['复制文本', '重试提交', '放弃']) {
        final button = tester.getRect(find.text(label));
        expect(regions.last!.expandToInclude(button), regions.last);
      }
      await finish(tester);
    }
  });

  windowTest('设置已经打开时从托盘再打开：换到那一页，没填完的密钥还在', (tester) async {
    await start(tester, middle);
    final tray = TrayService.instance;
    final key = find.byType(TextField);
    tray.onShowDeepSeekSettings!();
    await tester.pumpAndSettle();
    await tester.enterText(key, 'half-typed');
    for (final again in [
      tray.onShowDeepSeekSettings!,
      tray.onShowModelSelection!,
      tray.onShowSettings!,
    ]) {
      again();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(key).controller!.text, 'half-typed');
    }
    // 返回列表后草稿没有了，照常换页
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(key, findsNothing);
    tray.onShowDeepSeekSettings!();
    await tester.pumpAndSettle();
    expect(key, findsOneWidget);
    // 没有改过就换页
    tray.onShowModelSelection!();
    await tester.pumpAndSettle();
    expect(key, findsNothing);
    await finish(tester);
  });

  windowTest('麦克风错误在每次打开设置时重新检测', (tester) async {
    final audio = AudioDeviceService.instance;
    final original = audio.enumeratePulse;
    List<AudioInputDevice>? devices = const [];
    audio.enumeratePulse = () async => devices;
    final originalPortAudio = audio.enumeratePortAudio;
    audio.enumeratePortAudio = () async => const [];
    addTearDown(() {
      audio
        ..enumeratePulse = original
        ..enumeratePortAudio = originalPortAudio
        ..invalidateCache();
    });
    // 只看提示：启动时因为错误自动打开设置
    await start(tester, middle, audioError: AudioCaptureError.streamOpenFailed);
    final busy = find.textContaining('无法打开音频流');
    final missing = find.text('未检测到音频输入设备');
    expect(busy, findsOneWidget);

    TrayService.instance.onShowModelSelection!();
    await tester.pumpAndSettle();
    expect(busy, findsNothing);
    expect(missing, findsOneWidget);

    // 查不到时保留原来的说明
    devices = null;
    TrayService.instance.onShowModelSelection!();
    await tester.pumpAndSettle();
    expect(missing, findsOneWidget);

    devices = [
      AudioInputDevice(
          index: 0,
          paDeviceIndex: -1,
          name: 'mic',
          description: 'mic',
          status: DeviceAvailability.available)
    ];
    TrayService.instance.onShowModelSelection!();
    await tester.pumpAndSettle();
    expect(missing, findsNothing);
    await finish(tester);
  });
}
