import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:voice_capsule/services/fcitx_client.dart';
import 'package:voice_capsule/services/language_service.dart';
import 'package:voice_capsule/services/polish/polish_service.dart';
import 'package:voice_capsule/services/voice_level.dart';
import 'package:voice_capsule/services/window_service.dart';
import 'package:voice_capsule/state/capsule_state.dart';
import 'package:voice_capsule/ui/error_action_widget.dart';
import 'package:voice_capsule/ui/settings/polish_settings_section.dart';
import 'package:voice_capsule/ui/voice_card.dart';
import 'package:voice_capsule/ui/voice_orb.dart';

const _dotWindow = Size(400, 120);
const _cardWindow = Size(400, 280);

Widget _host(
  CapsuleStateData data, {
  String target = 'English',
  Widget? actions,
  bool expandUpward = false,
  bool reduceMotion = false,
  double textScale = 1,
  String? fontFamily,
  ValueChanged<Rect>? onRegionChanged,
}) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(brightness: Brightness.dark, fontFamily: fontFamily),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations: reduceMotion,
        textScaler: TextScaler.linear(textScale),
      ),
      child: child!,
    ),
    home: Scaffold(
      backgroundColor: Colors.transparent,
      body: VoicePanel(
        data: data,
        translateTarget: target,
        actions: actions,
        expandUpward: expandUpward,
        onRegionChanged: onRegionChanged,
      ),
    ),
  );
}

void _setWindow(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
}

/// 圆点一直在动，不能用 pumpAndSettle
Future<void> _run(WidgetTester tester, int ms) async {
  for (var i = 0; i < ms; i += 20) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// 整个窗口每个像素的 alpha
Future<Uint8List> _windowAlpha(WidgetTester tester) async {
  final layer = tester.binding.renderViews.single.debugLayer! as OffsetLayer;
  final size = tester.view.physicalSize;
  return (await tester.runAsync(() async {
    final image = await layer.toImage(Offset.zero & size);
    final data = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    image.dispose();
    return Uint8List.fromList([
      for (var i = 3; i < data.lengthInBytes; i += 4) data.getUint8(i)
    ]);
  }))!;
}

/// 测试字体的英文字母和汉字一样宽，量英文宽度时用 SDK 自带的字体
Future<void> _loadMeasuredFont(WidgetTester tester) =>
    tester.runAsync(() async {
      final bytes = File('${Platform.environment['FLUTTER_ROOT']}/bin/cache'
              '/artifacts/material_fonts/Roboto-Regular.ttf')
          .readAsBytesSync();
      await (FontLoader('Measured')
            ..addFont(Future.value(ByteData.sublistView(bytes))))
          .load();
    });

/// [body] 期间每次排版的对象，重复排版会出现多次
Future<List<String>> _layoutsDuring(Future<void> Function() body) async {
  final layouts = <String>[];
  final id = RegExp(r'Laying out \(.*?\) (\w+#\w+)');
  final print = debugPrint;
  debugPrint = (message, {wrapWidth}) {
    final match = id.firstMatch(message ?? '');
    if (match != null) layouts.add(match[1]!);
  };
  debugPrintLayouts = true;
  try {
    await body();
  } finally {
    debugPrintLayouts = false;
    debugPrint = print;
  }
  return layouts;
}

Finder get _card => find.byKey(VoicePanel.cardKey);

/// 第 [index] 个字所在的矩形是否完整处在文字的可见范围内
bool _charVisible(WidgetTester tester, String text, int index, int length) {
  final finder = find.text(text);
  final paragraph = tester.renderObject<RenderParagraph>(
      find.descendant(of: finder, matching: find.byType(RichText)));
  final box = paragraph
      .getBoxesForSelection(
          TextSelection(baseOffset: index, extentOffset: index + length))
      .single
      .toRect()
      .shift(paragraph.localToGlobal(Offset.zero));
  final clip = tester.getRect(
      find.ancestor(of: finder, matching: find.byType(ClipRect)).first);
  return box.center.dy > clip.top &&
      box.center.dy < clip.bottom &&
      box.left >= clip.left - 0.5 &&
      box.right <= clip.right + 0.5;
}

Widget _actions(List<String> labels,
        {String? preserved, String? hint, void Function(String)? onTap}) =>
    ErrorActionWidget(
      errorType: CapsuleErrorType.socketError,
      message: '',
      preservedText: preserved,
      hint: hint,
      actions: [
        for (final (i, label) in labels.indexed)
          ErrorAction(
              label: label,
              isPrimary: i == 0,
              onPressed: () => onTap?.call(label)),
      ],
    );

void main() {
  setUp(() {
    VoiceOrb.debugReset();
    VoiceLevel.instance.reset();
    LanguageService.instance.localeNotifier.value = const Locale('zh');
  });
  tearDown(() {
    VoiceOrb.debugReset();
    VoiceLevel.instance.reset();
    LanguageService.instance.localeNotifier.value = const Locale('zh');
  });

  group('没有内容', () {
    for (final data in [
      CapsuleStateData.warmingUp(),
      CapsuleStateData.listening(),
      CapsuleStateData.listening(text: ' '),
      CapsuleStateData.processing(),
    ]) {
      testWidgets('${data.state.name} 只有圆点', (tester) async {
        _setWindow(tester, _dotWindow);
        expect(hasCardContent(data), isFalse);
        await tester.pumpWidget(_host(data));
        expect(tester.takeException(), isNull);
        expect(tester.widget<VoiceOrb>(find.byType(VoiceOrb)).size, 150);
        expect(tester.getCenter(find.byType(VoiceOrb)), const Offset(200, 60));
        expect(_card, findsNothing);
        expect(find.byType(Text), findsNothing);
      });
    }

    testWidgets('空闲时什么都没有', (tester) async {
      await tester.pumpWidget(_host(CapsuleStateData.idle(text: '旧文字')));
      expect(find.byType(VoiceOrb), findsNothing);
      expect(find.byType(Text), findsNothing);
      expect(_card, findsNothing);
    });
  });

  group('圆点窗口装得下光波', () {
    /// 逐帧检查 [ms] 毫秒，返回上下两行像素出现过的最大 alpha
    Future<int> edgeAlpha(WidgetTester tester, int ms) async {
      var edge = 0;
      for (var t = 0; t < ms; t += 20) {
        await tester.pump(const Duration(milliseconds: 20));
        final alpha = await _windowAlpha(tester);
        for (var x = 0; x < 400; x++) {
          edge = math.max(edge, math.max(alpha[x], alpha[119 * 400 + x]));
        }
      }
      return edge;
    }

    for (final level in [0.0, 1.0]) {
      testWidgets('上下边缘始终接近透明 (音量 $level)', (tester) async {
        await tester.runAsync(VoiceOrb.preload);
        _setWindow(tester, _dotWindow);
        VoiceLevel.instance.value.value = level;
        await tester.pumpWidget(_host(CapsuleStateData.warmingUp()));
        // 弧线一轮约 1.05 秒，光波一轮约 2.4 秒
        final preparing = await edgeAlpha(tester, 1200);
        await tester.pumpWidget(_host(CapsuleStateData.listening()));
        final burst = await edgeAlpha(tester, 600);
        final recording = await edgeAlpha(tester, 2500);
        expect([preparing, burst, recording], everyElement(lessThanOrEqualTo(8)));
      });

      testWidgets('就绪光波在圆点外清楚可见 (音量 $level)', (tester) async {
        await tester.runAsync(VoiceOrb.preload);
        _setWindow(tester, _dotWindow);
        VoiceLevel.instance.value.value = level;
        await tester.pumpWidget(_host(CapsuleStateData.warmingUp()));
        await _run(tester, 600);
        await tester.pumpWidget(_host(CapsuleStateData.listening()));
        await _run(tester, 300);
        final alpha = await _windowAlpha(tester);
        // 46 像素在最大音量的圆点之外；每个方向上都要有光波
        for (var a = 0; a < 360; a += 15) {
          var peak = 0;
          for (var r = 46; r < 58; r++) {
            final x = (200 + r * math.cos(a * math.pi / 180)).floor();
            final y = (60 + r * math.sin(a * math.pi / 180)).floor();
            peak = math.max(peak, alpha[y * 400 + x]);
          }
          expect(peak, greaterThan(100), reason: '$a 度');
        }
      });
    }
  });

  group('说话中', () {
    testWidgets('显示文字和取消提示，没有标签', (tester) async {
      _setWindow(tester, _cardWindow);
      await tester.pumpWidget(_host(CapsuleStateData.listening(text: '明天开会')));
      expect(find.text('明天开会'), findsOneWidget);
      expect(find.text('Esc 取消'), findsOneWidget);
      expect(find.text('原话'), findsNothing);
      expect(tester.getSize(_card).width, 380);
    });

    for (final shader in [true, false]) {
      testWidgets('停止录音后圆点变小，布局和点击范围不变 (着色器: $shader)',
          (tester) async {
        if (shader) await tester.runAsync(VoiceOrb.preload);
        for (final text in ['', '明天开会']) {
          _setWindow(tester, text.isEmpty ? _dotWindow : _cardWindow);
          final regions = <Rect>[];
          List<Rect> layout() => [
                for (final finder in [find.byType(VoiceOrb), _card, find.byType(Text)])
                  for (final e in finder.evaluate())
                    tester.getRect(find.byElementPredicate((x) => x == e)),
                regions.last,
              ];
          await tester.pumpWidget(_host(CapsuleStateData.listening(text: text),
              onRegionChanged: regions.add));
          await _run(tester, 600);
          final recording = layout();
          await tester.pumpWidget(_host(CapsuleStateData.processing(text: text),
              onRegionChanged: regions.add));
          for (var ms = 0; ms < 600; ms += 20) {
            expect(layout(), recording, reason: '$ms ms');
            await _run(tester, 20);
          }
          await tester.pumpWidget(const SizedBox());
        }
      });
    }

    testWidgets('收尾期间 Esc 仍能取消，提示保留', (tester) async {
      _setWindow(tester, _cardWindow);
      await tester.pumpWidget(_host(CapsuleStateData.processing(text: '明天开会')));
      expect(find.text('明天开会'), findsOneWidget);
      expect(find.text('Esc 取消'), findsOneWidget);
    });
  });

  group('润色和翻译', () {
    testWidgets('只润色：两行，没有译文，出字前显示正在润色', (tester) async {
      _setWindow(tester, _cardWindow);
      await tester.pumpWidget(_host(CapsuleStateData.polishing(original: '呃明天')));
      for (final text in ['原话', '呃明天', '润色', '正在润色…', 'Esc 用原话']) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      expect(find.text('英语'), findsNothing);
      expect(find.byIcon(Icons.check_rounded), findsNothing);

      await tester.pumpWidget(
          _host(CapsuleStateData.polishing(original: '呃明天', partial: '明天。')));
      expect(find.text('正在润色…'), findsNothing);
      expect(find.text('明天。'), findsOneWidget);
      expect(find.text('英语'), findsNothing);
    });

    testWidgets('翻译：三行同时存在，只有润色带勾', (tester) async {
      _setWindow(tester, _cardWindow);
      CapsuleStateData data(String partial) => CapsuleStateData.polishing(
          original: '呃明天',
          polished: '明天。',
          partial: partial,
          stage: PolishStage.translating);
      await tester.pumpWidget(_host(data('')));
      expect(find.text('正在翻译…'), findsOneWidget);
      await tester.pumpWidget(_host(data('Tomorrow.')));
      double y(String text) => tester.getTopLeft(find.text(text)).dy;
      expect(y('原话'), lessThan(y('润色')));
      expect(y('润色'), lessThan(y('英语')));
      expect(find.text('呃明天'), findsOneWidget);
      expect(find.text('明天。'), findsOneWidget);
      expect(find.text('Tomorrow.'), findsOneWidget);
      final tick = find.byIcon(Icons.check_rounded);
      expect(tick, findsOneWidget);
      expect(tester.getCenter(tick).dy,
          closeTo(tester.getCenter(find.text('明天。')).dy, 2));
    });

    testWidgets('英文界面', (tester) async {
      LanguageService.instance.localeNotifier.value = const Locale('en');
      _setWindow(tester, _cardWindow);
      await tester.pumpWidget(_host(
          CapsuleStateData.polishing(
              original: '呃明天',
              polished: '明天。',
              stage: PolishStage.translating),
          target: '日本語'));
      for (final text in [
        'Original',
        'Polished',
        'Japanese',
        'Translating…',
        'Esc: use original',
      ]) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
    });

    test('设置里的每种目标语言都有中英文名称，自定义语言原样显示', () {
      expect(translateTargetLabel('English', isZh: true), '英语');
      expect(translateTargetLabel('English', isZh: false), 'English');
      for (final target in PolishSettingsSection.translateTargets) {
        expect(translateTargetLabel(target, isZh: true),
            matches(RegExp(r'^[一-鿿]+$')));
        expect(translateTargetLabel(target, isZh: false),
            matches(RegExp(r'^[A-Za-z. ]+$')));
      }
      expect(translateTargetLabel('Italiano', isZh: true), 'Italiano');
    });

    testWidgets('放大字体时，每种目标语言的英文标签都完整显示', (tester) async {
      LanguageService.instance.localeNotifier.value = const Locale('en');
      _setWindow(tester, _cardWindow);
      await _loadMeasuredFont(tester);
      for (final scale in [1.0, 1.2, 2.0]) {
        for (final target in PolishSettingsSection.translateTargets) {
          await tester.pumpWidget(_host(
              CapsuleStateData.polishing(
                  original: 'one',
                  polished: 'two',
                  partial: 'three',
                  stage: PolishStage.translating),
              target: target,
              textScale: scale,
              fontFamily: 'Measured'));
          await _run(tester, 400);
          for (final label in [
            'Original',
            'Polished',
            translateTargetLabel(target, isZh: false),
          ]) {
            final paragraph =
                tester.renderObject<RenderParagraph>(find.text(label));
            expect(paragraph.didExceedMaxLines, isFalse,
                reason: '$label $scale 倍');
          }
        }
      }
    });

    testWidgets('说话转润色：新行展开，原话收成一行', (tester) async {
      _setWindow(tester, _cardWindow);
      final long = '明天下午三点开会' * 12;
      await tester.pumpWidget(_host(CapsuleStateData.listening(text: long)));
      final before = tester.getSize(_card).height;
      await tester.pumpWidget(_host(CapsuleStateData.polishing(original: long)));
      // 第一帧高度连续，不突然缩短
      expect(tester.getSize(_card).height, closeTo(before, 1));
      await _run(tester, 400);
      expect(tester.getSize(_card).height, closeTo(before - 26, 1));
      expect(tester.takeException(), isNull);
    });
  });

  group('最新三行', () {
    testWidgets('200 个汉字只见最后三行', (tester) async {
      _setWindow(tester, _cardWindow);
      final text = String.fromCharCodes(List.generate(200, (i) => 0x4e00 + i));
      await tester.pumpWidget(_host(CapsuleStateData.listening(text: text)));
      expect(tester.takeException(), isNull);
      expect(_charVisible(tester, text, 199, 1), isTrue);
      expect(_charVisible(tester, text, 0, 1), isFalse);
      final clip = tester.getRect(find
          .ancestor(of: find.text(text), matching: find.byType(ClipRect))
          .first);
      expect(clip.height, closeTo(78, 0.1));
      // 裁切位置正好在行的边界上，没有半行字
      final paragraph = tester.getRect(find.text(text));
      expect((paragraph.height / 26 - (paragraph.height / 26).round()).abs(),
          lessThan(0.01));
      expect(paragraph.bottom, closeTo(clip.bottom, 0.1));
    });

    testWidgets('逐字增加时已有的字不换行位置', (tester) async {
      _setWindow(tester, _cardWindow);
      final all = List.generate(120, (i) => i % 7 == 0 ? '👨‍👩‍👧' : '字');
      Offset? last;
      for (var n = 60; n < 120; n++) {
        final text = all.take(n).join();
        await tester.pumpWidget(_host(CapsuleStateData.listening(text: text)));
        expect(tester.takeException(), isNull);
        final p = tester.renderObject<RenderParagraph>(find.descendant(
            of: find.text(text), matching: find.byType(RichText)));
        final i = all.take(50).join().length;
        final at = p
            .getBoxesForSelection(
                TextSelection(baseOffset: i, extentOffset: i + 1))
            .first
            .toRect()
            .topLeft;
        if (last != null) expect(at, last);
        last = at;
      }
    });

    testWidgets('无空格英文、末尾 emoji、很长的目标语言都不溢出', (tester) async {
      _setWindow(tester, _cardWindow);
      const family = '👨‍👩‍👧‍👦';
      final word = '${'abcdefghij' * 30}$family';
      final target = '自定义目标语言名称' * 2 + '很长';
      expect(target.length, 20);
      await tester.pumpWidget(_host(
          CapsuleStateData.polishing(
              original: word,
              polished: word,
              partial: word,
              stage: PolishStage.translating),
          target: target));
      await _run(tester, 400);
      expect(tester.takeException(), isNull);
      expect(_charVisible(tester, word, 300, family.length), isTrue);
      // 标签不挤掉译文
      expect(tester.getSize(find.text(word)).width, greaterThan(190));
    });

    testWidgets('长文本每次更新只排版一次', (tester) async {
      await tester.runAsync(VoiceOrb.preload);
      _setWindow(tester, _cardWindow);
      // 正在使用的，以及用完已释放的 (只剩文字)
      final painters = <TextPainter>{};
      final disposed = <String>[];
      void onObject(ObjectEvent event) {
        final object = event.object;
        if (object is! TextPainter) return;
        if (event is ObjectCreated) {
          painters.add(object);
        } else if (painters.remove(object)) {
          disposed.add(object.plainText);
        }
      }

      FlutterMemoryAllocations.instance.addListener(onObject);
      addTearDown(
          () => FlutterMemoryAllocations.instance.removeListener(onObject));
      for (final state in [
        (String text) => CapsuleStateData.listening(text: text),
        (String text) =>
            CapsuleStateData.polishing(original: '原话', partial: text),
      ]) {
        disposed.clear();
        var text = '明天下午三点开会' * 100;
        await tester.pumpWidget(_host(state(text)));
        await _run(tester, 400);
        for (var i = 0; i < 3; i++) {
          text += '字';
          final layouts = await _layoutsDuring(() async {
            await tester.pumpWidget(_host(state(text)));
            // 之后圆点的动画帧也不能再排版
            await _run(tester, 100);
          });
          final paragraph = describeIdentity(
              tester.renderObject<RenderParagraph>(find.text(text)));
          expect(layouts.where((id) => id == paragraph), hasLength(1));
          expect([...disposed, for (final p in painters) p.plainText]
              .where((t) => t == text), hasLength(1), reason: '没有另外量一遍');
        }
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('末尾换行不显示成空行', (tester) async {
      _setWindow(tester, _cardWindow);
      await tester.pumpWidget(
          _host(CapsuleStateData.polishing(original: '一', partial: '二\n\n')));
      expect(tester.getSize(find.text('二')).height, closeTo(26, 0.1));
    });
  });

  group('提示和错误', () {
    final clipboard = <String>[];
    setUp(() {
      clipboard.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
    });
    tearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    testWidgets('已复制', (tester) async {
      _setWindow(tester, _cardWindow);
      await tester.pumpWidget(
          _host(CapsuleStateData.copiedToClipboard(text: '明天开会')));
      expect(find.text('明天开会'), findsOneWidget);
      expect(find.text('已复制到剪贴板，请粘贴'), findsOneWidget);
      expect(find.textContaining('Esc'), findsNothing);
      await tester.pumpWidget(_host(CapsuleStateData.copiedToClipboard(
          text: '明天开会', targetChanged: true)));
      expect(find.text('明天开会'), findsOneWidget);
      expect(find.text('输入位置已改变，已复制，请粘贴'), findsOneWidget);
      expect(find.text('已复制到剪贴板，请粘贴'), findsNothing);
    });

    testWidgets('错误：按钮在卡片内并立即响应，双击按钮不会最大化窗口', (tester) async {
      _setWindow(tester, _cardWindow);
      final windowCalls = <String>[];
      const channel = MethodChannel('window_manager');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
          (call) async {
        windowCalls.add(call.method);
        return false;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null));
      final tapped = <String>[];
      await tester.pumpWidget(_host(
          CapsuleStateData.error(CapsuleErrorType.audioNoDevice),
          actions: _actions(['刷新检测', '关闭'], onTap: tapped.add)));
      expect(find.text('未检测到麦克风'), findsOneWidget);
      expect(find.textContaining('Esc'), findsNothing);
      final card = tester.getRect(_card);
      for (final label in ['刷新检测', '关闭']) {
        final rect = tester.getRect(find.text(label));
        expect(card.contains(rect.topLeft) && card.contains(rect.bottomRight),
            isTrue);
      }
      await tester.tap(find.text('刷新检测'));
      expect(tapped, ['刷新检测']);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(find.text('刷新检测'));
      await _run(tester, 400);
      expect(tapped, ['刷新检测', '刷新检测']);
      expect(windowCalls, isEmpty);
    });

    testWidgets('点击错误文字复制，换成新错误时不留旧提示', (tester) async {
      _setWindow(tester, _cardWindow);
      await tester.pumpWidget(_host(CapsuleStateData.error(
          CapsuleErrorType.socketError,
          fcitxError: FcitxError.sendFailed)));
      await tester.tap(find.text('文本发送失败'));
      await _run(tester, 400);
      expect(clipboard, ['文本发送失败']);
      expect(find.text('已复制到剪贴板'), findsOneWidget);

      await tester.pumpWidget(
          _host(CapsuleStateData.error(CapsuleErrorType.audioDeviceLost)));
      expect(find.text('已复制到剪贴板'), findsNothing);
      await tester.tap(find.text('麦克风已断开'));
      await _run(tester, 400);
      expect(find.text('已复制到剪贴板'), findsOneWidget);
      await _run(tester, 1600);
      expect(find.text('已复制到剪贴板'), findsNothing);
    });

    testWidgets('双击圆点、卡片或错误文字都不最大化窗口，单击马上复制', (tester) async {
      _setWindow(tester, _cardWindow);
      final windowCalls = <String>[];
      const channel = MethodChannel('window_manager');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
          (call) async {
        windowCalls.add(call.method);
        return false;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
          _host(CapsuleStateData.error(CapsuleErrorType.audioDeviceLost)));
      await _run(tester, 400);
      await tester.tap(find.text('麦克风已断开'));
      expect(clipboard, ['麦克风已断开'], reason: '松开就复制，不等双击判定');
      await tester.pump(const Duration(milliseconds: 60));
      final card = tester.getRect(_card);
      for (final at in [
        tester.getCenter(find.byType(VoiceOrb)),
        card.bottomCenter - const Offset(0, 4),
        tester.getCenter(find.text('已复制到剪贴板')),
      ]) {
        await tester.tapAt(at);
        await tester.pump(const Duration(milliseconds: 60));
        await tester.tapAt(at);
        await _run(tester, 400);
      }
      expect(windowCalls, isEmpty);
    });

    testWidgets('卡片、文字、圆点都可以拖动窗口', (tester) async {
      _setWindow(tester, _cardWindow);
      var drags = 0;
      const channel = MethodChannel('window_manager');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
          (call) async {
        if (call.method == 'startDragging') drags++;
        return call.method.startsWith('is') ? false : null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null));
      // 经窗口服务拖动，后端才知道这次移动来自用户
      SharedPreferences.setMockInitialValues({});
      const window = MethodChannel('nextalk/window');
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(window, (call) async => null);
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(window, null));
      // 没有替身的显示器查询要真正的异步才会返回
      await tester.runAsync(WindowService.instance.initialize);
      await tester.pumpWidget(_host(CapsuleStateData.listening(text: '明天开会')));
      await tester.dragFrom(
          tester.getCenter(find.text('明天开会')), const Offset(40, 0));
      expect(drags, 1);
      await tester.drag(find.byType(VoiceOrb), const Offset(40, 0));
      expect(drags, 2);
      await tester.dragFrom(
          tester.getBottomLeft(_card) + const Offset(90, -8), const Offset(40, 0));
      expect(drags, 3);
      await tester.pumpWidget(
          _host(CapsuleStateData.error(CapsuleErrorType.audioNoDevice)));
      await tester.drag(find.text('未检测到麦克风'), const Offset(40, 0));
      expect(drags, 4);
      // 等双击判定的计时器结束
      await _run(tester, 400);
      await tester.runAsync(WindowService.instance.dispose);
    });
  });

  group('窗口尺寸', () {
    final long = '明天下午三点开会地点在三楼会议室' * 20;
    final cases = <String, (CapsuleStateData, Widget?)>{
      '三行加三行译文': (
        CapsuleStateData.polishing(
            original: long,
            polished: long,
            partial: long,
            stage: PolishStage.translating),
        null
      ),
      '长错误加三个按钮和保留文字': (
        CapsuleStateData.error(CapsuleErrorType.unknown, message: long),
        _actions(['重试提交', '复制文本', '放弃'], preserved: long)
      ),
      '已复制长文本': (CapsuleStateData.copiedToClipboard(text: long), null),
    };
    cases.forEach((name, value) {
      for (final upward in [false, true]) {
        testWidgets('$name 放得下，${upward ? '向上' : '向下'}', (tester) async {
          _setWindow(tester, _cardWindow);
          await tester.pumpWidget(
              _host(value.$1, actions: value.$2, expandUpward: upward));
          expect(tester.takeException(), isNull);
          final card = tester.getRect(_card);
          expect(card.left, 10);
          expect(card.top, greaterThanOrEqualTo(8));
          expect(card.bottom,
              lessThanOrEqualTo(280 - VoicePanel.cardBottomMargin));

          // 窗口还没放大时也不报溢出
          tester.view.physicalSize = _dotWindow;
          await tester.pump();
          expect(tester.takeException(), isNull);
        });
      }
    });

    testWidgets('按钮一行放不下时换行', (tester) async {
      _setWindow(tester, _cardWindow);
      await tester.pumpWidget(_host(
          CapsuleStateData.error(CapsuleErrorType.socketError),
          actions: _actions(['Retry Submit', 'Copy Text', 'Discard'])));
      expect(tester.takeException(), isNull);
      final card = tester.getRect(_card);
      for (final label in ['Retry Submit', 'Copy Text', 'Discard']) {
        final rect = tester.getRect(find.text(label));
        expect(card.contains(rect.topLeft) && card.contains(rect.bottomRight),
            isTrue);
      }
    });

    testWidgets('错误按钮总是靠右，有没有保留文字和说明都一样', (tester) async {
      _setWindow(tester, _cardWindow);
      double right(String label) => tester
          .getRect(find.ancestor(
              of: find.text(label),
              matching: find.bySubtype<ButtonStyleButton>()))
          .right;
      for (final labels in [
        ['关闭'],
        ['复制文本', '重试提交', '放弃'],
        // 换成两行
        ['Retry Submit', 'Copy Text', 'Discard'],
      ]) {
        for (final preserved in [null, '短', long]) {
          for (final hint in [null, '说明', long]) {
            await tester.pumpWidget(_host(
                CapsuleStateData.error(CapsuleErrorType.socketError),
                actions: _actions(labels, preserved: preserved, hint: hint)));
            final rows = <double, double>{};
            for (final label in labels) {
              final y = tester.getCenter(find.text(label)).dy;
              rows[y] = math.max(rows[y] ?? 0, right(label));
            }
            expect(rows.values, everyElement(tester.getRect(_card).right - 22),
                reason: '$labels 文字 ${preserved?.length} 说明 ${hint?.length}');
          }
        }
      }
    });

    testWidgets('系统放大字体时仍放得下', (tester) async {
      _setWindow(tester, _cardWindow);
      for (final value in cases.values) {
        await tester
            .pumpWidget(_host(value.$1, actions: value.$2, textScale: 2));
        expect(tester.takeException(), isNull);
        expect(tester.getRect(_card).bottom, lessThanOrEqualTo(280));
      }
    });

    for (final (locale, labels) in [
      ('zh', ['复制文本', '重试提交', '放弃']),
      ('en', ['Copy Text', 'Retry Submit', 'Discard']),
    ]) {
      testWidgets('录音中断的卡片 ($locale)：说明再按一次会上屏，放得下', (tester) async {
        _setWindow(tester, _cardWindow);
        final lang = LanguageService.instance;
        lang.localeNotifier.value = Locale(locale);
        final hint = lang.tr('toggle_commits_hint');
        if (locale == 'en') await _loadMeasuredFont(tester);
        for (final key in [
          'error_mic_stalled_text_kept',
          'error_recognition_text_kept',
          'error_mic_lost',
        ]) {
          for (final scale in [1.0, 2.0]) {
            for (final upward in [false, true]) {
              await tester.pumpWidget(_host(
                  CapsuleStateData.error(CapsuleErrorType.socketError,
                      message: lang.tr(key)),
                  actions: _actions(labels, preserved: long, hint: hint),
                  textScale: scale,
                  fontFamily: locale == 'en' ? 'Measured' : null,
                  expandUpward: upward));
              await _run(tester, 400);
              expect(tester.takeException(), isNull);
              final card = tester.getRect(_card);
              expect(card.top, greaterThanOrEqualTo(8));
              expect(card.bottom, lessThanOrEqualTo(280));
              for (final text in [hint, ...labels]) {
                final rect = tester.getRect(find.text(text));
                expect(card.expandToInclude(rect), card, reason: '$key $text');
              }
              final paragraph =
                  tester.renderObject<RenderParagraph>(find.text(hint));
              expect(paragraph.didExceedMaxLines, isFalse, reason: '说明要看得全');
            }
          }
        }
        // 上屏之后的提示，没有按钮
        for (final (key, text) in [
          ('notice_text_incomplete', locale == 'zh' ? '录音中断，文字可能不完整' : 'Recording was interrupted. Text may be incomplete'),
          ('notice_text_incomplete_copied', locale == 'zh' ? '已复制，请粘贴。录音中断，文字可能不完整' : 'Copied, please paste. Recording was interrupted, text may be incomplete'),
        ]) {
          expect(lang.tr(key), text);
          for (final scale in [1.0, 2.0]) {
            await tester.pumpWidget(_host(
                CapsuleStateData.error(CapsuleErrorType.textIncomplete,
                    message: text),
                textScale: scale,
                fontFamily: locale == 'en' ? 'Measured' : null));
            await _run(tester, 400);
            expect(tester.takeException(), isNull);
            final paragraph =
                tester.renderObject<RenderParagraph>(find.text(text));
            expect(paragraph.didExceedMaxLines, isFalse, reason: '$key $scale');
          }
        }
      });
    }

    testWidgets('展开后圆点高度基本不变', (tester) async {
      _setWindow(tester, _cardWindow);
      for (final (upward, y) in [(false, 60.0), (true, 220.0)]) {
        await tester.pumpWidget(
            _host(CapsuleStateData.listening(), expandUpward: upward));
        expect(tester.getCenter(find.byType(VoiceOrb)), Offset(200, y));
        await tester.pumpWidget(_host(CapsuleStateData.listening(text: '明天'),
            expandUpward: upward));
        await _run(tester, 400);
        final orb = tester.getCenter(find.byType(VoiceOrb));
        expect(orb.dx, 46);
        expect((orb.dy - y).abs(), lessThanOrEqualTo(upward ? 12 : 0.1));
        expect(orb.dy, closeTo(tester.getCenter(find.text('明天')).dy, 1));
      }
    });
  });

  group('动画', () {
    OrbMotion motion(WidgetTester tester) => (tester
            .widget<CustomPaint>(find.byWidgetPredicate(
                (w) => w is CustomPaint && w.painter is VoiceOrbPainter))
            .painter! as VoiceOrbPainter)
        .motion;
    double opacity(WidgetTester tester) => tester
        .widget<FadeTransition>(
            find.ancestor(of: _card, matching: find.byType(FadeTransition)).first)
        .opacity
        .value;
    Matrix4 cardTransform(WidgetTester tester) =>
        tester.renderObject(_card).getTransformTo(null);

    testWidgets('圆点移到卡片左侧时是同一个实例，动画不重启', (tester) async {
      await tester.runAsync(VoiceOrb.preload);
      _setWindow(tester, _cardWindow);
      await tester.pumpWidget(_host(CapsuleStateData.listening()));
      await _run(tester, 800);
      final state = tester.state(find.byType(VoiceOrb));
      final time = motion(tester).time;

      await tester.pumpWidget(_host(CapsuleStateData.listening(text: '明')));
      await _run(tester, 100);
      expect(tester.getSize(find.byType(VoiceOrb)).width,
          inExclusiveRange(75, 150));
      await _run(tester, 300);
      expect(tester.widget<VoiceOrb>(find.byType(VoiceOrb)).size, 75);
      for (var i = 0; i < 5; i++) {
        await tester.pumpWidget(
            _host(CapsuleStateData.listening(text: '明天' * (i + 1))));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(tester.state(find.byType(VoiceOrb)), same(state));
      expect(motion(tester).time, greaterThan(time + 0.4));
      expect(motion(tester).burst, 1);
    });

    testWidgets('展开时翻转加淡入，结束后没有残留变换', (tester) async {
      _setWindow(tester, _cardWindow);
      await tester.pumpWidget(_host(CapsuleStateData.listening()));
      await tester.pumpWidget(_host(CapsuleStateData.listening(text: '明')));
      expect(opacity(tester), 0);
      expect(cardTransform(tester).entry(3, 1), isNot(0));
      await _run(tester, 400);
      expect(opacity(tester), 1);
      expect(cardTransform(tester),
          Matrix4.translationValues(10, tester.getTopLeft(_card).dy, 0));
    });

    testWidgets('减少动画时只有淡入', (tester) async {
      _setWindow(tester, _cardWindow);
      await tester
          .pumpWidget(_host(CapsuleStateData.listening(), reduceMotion: true));
      await tester.pumpWidget(
          _host(CapsuleStateData.listening(text: '明'), reduceMotion: true));
      expect(opacity(tester), 0);
      final still = cardTransform(tester);
      expect(tester.getSize(find.byType(VoiceOrb)).width, 75);
      await tester.pump(const Duration(milliseconds: 60));
      expect(opacity(tester), inExclusiveRange(0, 1));
      expect(cardTransform(tester), still);
      await _run(tester, 400);
      expect(opacity(tester), 1);

      await tester.pumpWidget(
          _host(CapsuleStateData.polishing(original: '明'), reduceMotion: true));
      final height = tester.getSize(_card).height;
      final label = tester.getRect(find.text('润色'));
      await _run(tester, 100);
      expect(tester.getSize(_card).height, height);
      expect(tester.getRect(find.text('润色')), label);
    });

    testWidgets('回到圆点或空闲的第一帧就没有旧文字', (tester) async {
      _setWindow(tester, _cardWindow);
      final old = CapsuleStateData.polishing(
          original: '旧话', polished: '旧润色', partial: 'old', stage: PolishStage.translating);
      for (final next in [
        CapsuleStateData.idle(),
        CapsuleStateData.warmingUp(),
        CapsuleStateData.listening(),
        CapsuleStateData.listening(text: '新'),
      ]) {
        await tester.pumpWidget(_host(old));
        await tester.pumpWidget(_host(next));
        for (final text in ['旧话', '旧润色', 'old']) {
          expect(find.text(text), findsNothing, reason: '$next');
        }
        if (!hasCardContent(next)) expect(find.byType(Text), findsNothing);
        if (next.state == CapsuleState.warmingUp) {
          expect(tester.getCenter(find.byType(VoiceOrb)), const Offset(200, 60));
        }
      }
    });

    testWidgets('圆点逐帧绘制不重绘文字和底板，文字更新不重绘底板', (tester) async {
      await tester.runAsync(VoiceOrb.preload);
      _setWindow(tester, _cardWindow);
      await tester.pumpWidget(_host(CapsuleStateData.listening(text: '明天')));
      await _run(tester, 400);
      final painted = <RenderObject>[];
      debugOnProfilePaint = painted.add;
      try {
        await _run(tester, 200);
        final orb = painted.whereType<RenderCustomPaint>().toList();
        expect(orb, isNotEmpty);
        expect(orb.every((o) => o.painter is VoiceOrbPainter), isTrue);
        expect(painted.whereType<RenderParagraph>(), isEmpty);

        painted.clear();
        await tester.pumpWidget(_host(CapsuleStateData.listening(text: '明天下')));
        expect(painted.whereType<RenderParagraph>(), isNotEmpty);
        expect(
            painted
                .whereType<RenderCustomPaint>()
                .every((o) => o.painter is VoiceOrbPainter),
            isTrue);
      } finally {
        debugOnProfilePaint = null;
      }
    });
  });
}
