import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/capsule_colors.dart';
import 'package:voice_capsule/services/polish/polish_service.dart';
import 'package:voice_capsule/services/voice_level.dart';
import 'package:voice_capsule/state/capsule_state.dart';
import 'package:voice_capsule/ui/breathing_dot.dart';
import 'package:voice_capsule/ui/voice_orb.dart';

const _captureKey = ValueKey('capture');

Widget _host(
  OrbPhase phase, {
  double size = 150,
  bool tickerEnabled = true,
  bool reduceMotion = false,
}) {
  return Directionality(
    textDirection: TextDirection.ltr,
    child: MediaQuery(
      data: MediaQueryData(disableAnimations: reduceMotion),
      child: TickerMode(
        enabled: tickerEnabled,
        child: Center(
          child: RepaintBoundary(
            key: _captureKey,
            child: VoiceOrb(phase: phase, size: size),
          ),
        ),
      ),
    ),
  );
}

Finder get _shaderPaint => find.byWidgetPredicate(
    (w) => w is CustomPaint && w.painter is VoiceOrbPainter);

OrbMotion _motion(WidgetTester tester) =>
    (tester.widget<CustomPaint>(_shaderPaint).painter! as VoiceOrbPainter)
        .motion;

/// 逐帧推进，避免单次大步长被限制成一小步
Future<void> _run(WidgetTester tester, int ms) async {
  for (var i = 0; i < ms; i += 20) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// 截取圆点画布的预乘 RGBA 像素
Future<_Pixels> _capture(WidgetTester tester) async {
  final boundary =
      tester.renderObject<RenderRepaintBoundary>(find.byKey(_captureKey));
  final pixels = await tester.runAsync(() async {
    final image = await boundary.toImage();
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final result = _Pixels(data!.buffer.asUint8List(), image.width);
    image.dispose();
    return result;
  });
  return pixels!;
}

class _Pixels {
  _Pixels(this.bytes, this.width);

  final Uint8List bytes;
  final int width;

  int channel(int x, int y, int c) => bytes[(y * width + x) * 4 + c];

  /// 画布中央小方块的平均颜色
  List<double> get center {
    final sum = [0.0, 0.0, 0.0, 0.0];
    final half = width ~/ 2, r = width ~/ 10;
    var n = 0;
    for (var y = half - r; y < half + r; y++) {
      for (var x = half - r; x < half + r; x++) {
        for (var c = 0; c < 4; c++) {
          sum[c] += channel(x, y, c);
        }
        n++;
      }
    }
    return [for (final s in sum) s / n];
  }

  /// 完全不透明的像素数，即圆点本体的面积
  int get solidArea {
    var n = 0;
    for (var i = 3; i < bytes.length; i += 4) {
      if (bytes[i] == 255) n++;
    }
    return n;
  }

  int get maxBorderAlpha {
    var max = 0;
    for (var i = 0; i < width; i++) {
      for (final a in [
        channel(i, 0, 3),
        channel(i, width - 1, 3),
        channel(0, i, 3),
        channel(width - 1, i, 3),
      ]) {
        if (a > max) max = a;
      }
    }
    return max;
  }
}

void main() {
  Future<void> loadShader(WidgetTester tester) async {
    await tester.runAsync(VoiceOrb.preload);
  }

  setUp(() {
    VoiceOrb.debugReset();
    VoiceLevel.instance.reset();
  });
  tearDown(() {
    VoiceOrb.debugReset();
    VoiceLevel.instance.reset();
  });

  group('orbPhaseFor', () {
    test('空闲没有圆点', () {
      expect(orbPhaseFor(CapsuleStateData.idle()), isNull);
    });

    test('录音与润色各阶段', () {
      expect(orbPhaseFor(CapsuleStateData.warmingUp()), OrbPhase.preparing);
      expect(orbPhaseFor(CapsuleStateData.listening()), OrbPhase.recording);
      expect(orbPhaseFor(CapsuleStateData.processing()), OrbPhase.recording);
      expect(orbPhaseFor(CapsuleStateData.polishing(original: 'a')),
          OrbPhase.polishing);
      expect(
          orbPhaseFor(CapsuleStateData.polishing(
              original: 'a', stage: PolishStage.translating)),
          OrbPhase.translating);
      expect(orbPhaseFor(CapsuleStateData.copiedToClipboard()),
          OrbPhase.success);
    });

    test('只有未检测到麦克风是禁用色，其他错误都是警告', () {
      for (final type in CapsuleErrorType.values) {
        expect(
          orbPhaseFor(CapsuleStateData.error(type)),
          type == CapsuleErrorType.audioNoDevice
              ? OrbPhase.disabled
              : OrbPhase.warning,
          reason: '$type',
        );
      }
    });
  });

  group('平面圆点回退', () {
    testWidgets('着色器加载失败时不抛异常，准备为灰、录音为红', (tester) async {
      VoiceOrb.debugReset(asset: 'shaders/missing.frag');
      await loadShader(tester);

      await tester.pumpWidget(_host(OrbPhase.preparing));
      expect(tester.takeException(), isNull);
      expect(_shaderPaint, findsNothing);
      BreathingDot dot() => tester.widget(find.byType(BreathingDot));
      final grey = dot();
      expect(grey.color, CapsuleColors.disabled);

      await tester.pumpWidget(_host(OrbPhase.recording));
      await _run(tester, 400);
      expect(dot().color, CapsuleColors.accentRed);
      expect(dot().size, greaterThan(grey.size));
    });

    testWidgets('显示平面圆点期间加载完成则换成着色器', (tester) async {
      await tester.pumpWidget(_host(OrbPhase.recording));
      expect(find.byType(BreathingDot), findsOneWidget);

      await loadShader(tester);
      await tester.pump();
      expect(find.byType(BreathingDot), findsNothing);
      expect(_shaderPaint, findsOneWidget);
    });
  });

  group('就绪光波', () {
    testWidgets('准备切到录音时触发一次', (tester) async {
      await loadShader(tester);
      await tester.pumpWidget(_host(OrbPhase.preparing));
      await _run(tester, 200);
      expect(_motion(tester).burst, 1);

      await tester.pumpWidget(_host(OrbPhase.recording));
      await _run(tester, 100);
      expect(_motion(tester).burst, inExclusiveRange(0, 1));
      await _run(tester, 700);
      expect(_motion(tester).burst, 1);

      // 同一阶段重建、改变大小都不再触发
      await tester.pumpWidget(_host(OrbPhase.recording, size: 75));
      await _run(tester, 100);
      expect(_motion(tester).burst, 1);
    });

    testWidgets('直接以录音创建时触发一次', (tester) async {
      await loadShader(tester);
      await tester.pumpWidget(_host(OrbPhase.recording));
      await _run(tester, 100);
      expect(_motion(tester).burst, inExclusiveRange(0, 1));
      await _run(tester, 700);
      expect(_motion(tester).burst, 1);
    });

    testWidgets('其他阶段不触发', (tester) async {
      await loadShader(tester);
      for (final phase in OrbPhase.values) {
        if (phase == OrbPhase.recording) continue;
        await tester.pumpWidget(_host(phase));
        await _run(tester, 60);
        expect(_motion(tester).burst, 1, reason: '$phase');
      }
    });
  });

  group('动画', () {
    testWidgets('改变大小和阶段不重启动画', (tester) async {
      await loadShader(tester);
      await tester.pumpWidget(_host(OrbPhase.recording));
      await _run(tester, 400);
      final motion = _motion(tester);
      final time = motion.time;

      await tester.pumpWidget(_host(OrbPhase.polishing, size: 75));
      expect(_motion(tester), same(motion));
      expect(motion.time, greaterThanOrEqualTo(time));
      await _run(tester, 100);
      expect(motion.time, greaterThan(time));
    });

    testWidgets('只有录音跟随音量', (tester) async {
      await loadShader(tester);
      VoiceLevel.instance.value.value = 1;
      await tester.pumpWidget(_host(OrbPhase.preparing));
      await _run(tester, 600);
      expect(_motion(tester).level, 0);

      await tester.pumpWidget(_host(OrbPhase.recording));
      await _run(tester, 600);
      expect(_motion(tester).level, greaterThan(0.9));

      await tester.pumpWidget(_host(OrbPhase.polishing));
      await _run(tester, 1500);
      expect(_motion(tester).level, inExclusiveRange(0, 0.2));
    });

    testWidgets('动画帧只重绘，不重建组件', (tester) async {
      await loadShader(tester);
      await tester.pumpWidget(_host(OrbPhase.recording));
      await _run(tester, 40);
      final before = tester.widget<CustomPaint>(_shaderPaint);
      final time = _motion(tester).time;
      await _run(tester, 200);
      expect(_motion(tester).time, greaterThan(time));
      expect(tester.widget<CustomPaint>(_shaderPaint), same(before));
    });

    for (final shader in [true, false]) {
      testWidgets('移除或 TickerMode 关闭后没有 ticker (着色器: $shader)',
          (tester) async {
        if (shader) await loadShader(tester);
        await tester.pumpWidget(_host(OrbPhase.recording));
        await _run(tester, 400);
        expect(tester.binding.transientCallbackCount, greaterThan(0));

        await tester.pumpWidget(_host(OrbPhase.recording, tickerEnabled: false));
        await tester.pump();
        expect(tester.binding.transientCallbackCount, 0);

        await tester.pumpWidget(_host(OrbPhase.recording));
        await _run(tester, 40);
        expect(tester.binding.transientCallbackCount, greaterThan(0));

        await tester.pumpWidget(const SizedBox());
        expect(tester.binding.transientCallbackCount, 0);
      });
    }

    testWidgets('减少动画时没有弹跳和光波，颜色过渡完就停止', (tester) async {
      await loadShader(tester);
      VoiceLevel.instance.value.value = 1;
      await tester.pumpWidget(_host(OrbPhase.preparing, reduceMotion: true));
      await _run(tester, 100);
      expect(_motion(tester).arcs, 0);

      await tester.pumpWidget(_host(OrbPhase.recording, reduceMotion: true));
      final motion = _motion(tester);
      final time = motion.time;
      for (var i = 0; i < 100; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        expect(motion.burst, 1);
        expect(motion.scale, 1);
        expect(motion.waves, 0);
        expect(motion.arcs, 0);
        expect(motion.level, 0);
        expect(motion.time, time);
      }
      expect(tester.binding.transientCallbackCount, 0);
      final color = (await _capture(tester)).center;
      expect(color[0], greaterThan(color[2] * 1.5));
    });

    testWidgets('运行中打开减少动画会立即停下光波', (tester) async {
      await loadShader(tester);
      await tester.pumpWidget(_host(OrbPhase.recording));
      await _run(tester, 100);
      await tester.pumpWidget(_host(OrbPhase.recording, reduceMotion: true));
      expect(_motion(tester).burst, 1);
      expect(_motion(tester).waves, 0);
      expect(_motion(tester).scale, 1);
      await _run(tester, 2000);
      expect(tester.binding.transientCallbackCount, 0);

      await tester.pumpWidget(_host(OrbPhase.recording));
      await _run(tester, 400);
      expect(_motion(tester).waves, greaterThan(0));
    });
  });

  group('画面', () {
    testWidgets('准备为灰且较小，录音为红且较大', (tester) async {
      await loadShader(tester);
      await tester.pumpWidget(_host(OrbPhase.preparing));
      await _run(tester, 400);
      final grey = await _capture(tester);
      final g = grey.center;
      expect((g[0] - g[2]).abs(), lessThan(40));

      await tester.pumpWidget(_host(OrbPhase.recording));
      await _run(tester, 900);
      final red = await _capture(tester);
      final r = red.center;
      expect(r[0], greaterThan(r[2] * 1.5));
      expect(red.solidArea, greaterThan(grey.solidArea * 1.3));
    });

    testWidgets('预乘 alpha，光波不碰到画布边缘', (tester) async {
      await loadShader(tester);
      VoiceLevel.instance.value.value = 1;
      await tester.pumpWidget(_host(OrbPhase.recording));
      // 覆盖就绪光波和之后的持续光波
      for (var i = 0; i < 12; i++) {
        await _run(tester, 100);
        final image = await _capture(tester);
        expect(image.maxBorderAlpha, 0, reason: '第 $i 帧');
        for (var p = 0; p < image.bytes.length; p += 4) {
          final a = image.bytes[p + 3];
          if (image.bytes[p] > a ||
              image.bytes[p + 1] > a ||
              image.bytes[p + 2] > a) {
            fail('第 $i 帧像素 ${p ~/ 4} 不是预乘 alpha');
          }
        }
      }
    });

    testWidgets('小尺寸更亮，经过 100 时没有跳变', (tester) async {
      double at(double size) => VoiceOrbPainter.boostFor(size);
      expect(at(150), 0);
      expect(at(75), 1);
      for (var s = 75.0; s < 150; s++) {
        expect(at(s) - at(s + 1), inInclusiveRange(0, 0.05));
      }

      await loadShader(tester);
      await tester.pumpWidget(_host(OrbPhase.polishing));
      await _run(tester, 400);
      double sum(List<double> c) => c[0] + c[1] + c[2];
      final large = sum((await _capture(tester)).center);
      await tester.pumpWidget(_host(OrbPhase.polishing, size: 75));
      final small = sum((await _capture(tester)).center);
      expect(small, greaterThan(large * 1.1));
    });
  });
}
