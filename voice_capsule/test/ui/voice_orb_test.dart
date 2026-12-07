import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/capsule_colors.dart';
import 'package:voice_capsule/services/animation_ticker_service.dart';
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

  /// 圆点本体的平均颜色，不受高光位置影响
  List<double> get solidColor {
    final sum = [0.0, 0.0, 0.0];
    for (var i = 0; i < bytes.length; i += 4) {
      if (bytes[i + 3] != 255) continue;
      for (var c = 0; c < 3; c++) {
        sum[c] += bytes[i + c];
      }
    }
    final n = solidArea;
    return [for (final s in sum) s / n];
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

/// 与着色器 blob() 相同的距离函数，小于 0 表示在圆点内部
double _blob(double x, double y, double z, double t, double level) {
  final c = math.cos(t * 0.5), s = math.sin(t * 0.5);
  final d = math.sin((x * c - z * s) * 3.1 + t * 1.7) *
      math.sin(y * 2.7 + t * 1.3) *
      math.sin((x * s + z * c) * 2.9 - t * 1.1);
  return math.sqrt(x * x + y * y + z * z) -
      0.66 -
      (0.05 + 0.17 * level) * d -
      0.06 * level;
}

/// 视线是否穿过圆点内部：沿 z 密集取样，不依赖着色器的步进
bool _insideOutline(double x, double y, double t, double level) {
  for (var z = -1.0; z <= 1.0; z += 0.01) {
    if (_blob(x, y, z, t, level) < -0.002) return true;
  }
  return false;
}

/// 统计被邻居的重绘带着一起重绘的次数
class _PaintCounter extends CustomPainter {
  int count = 0;

  @override
  void paint(Canvas canvas, Size size) => count++;

  @override
  bool shouldRepaint(_PaintCounter oldDelegate) => false;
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
      expect(orbPhaseFor(CapsuleStateData.processing()), OrbPhase.processing);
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

  group('停止录音后的处理中', () {
    testWidgets('平滑变暗变小，光波消失，音量归零，只平缓呼吸', (tester) async {
      await loadShader(tester);
      VoiceLevel.instance.value.value = 1;
      await tester.pumpWidget(_host(OrbPhase.recording));
      await _run(tester, 900);
      final motion = _motion(tester);
      final red = (await _capture(tester)).solidColor;
      expect(motion.level, greaterThan(0.9));

      // 音量故意留在 1：处理中不看麦克风
      await tester.pumpWidget(_host(OrbPhase.processing));
      var last = (motion.level, motion.waves, motion.scale, motion.colors[0]);
      for (var i = 0; i < 100; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        final now = (motion.level, motion.waves, motion.scale, motion.colors[0]);
        expect((now.$1 - last.$1).abs(), lessThan(0.15));
        expect((now.$2 - last.$2).abs(), lessThan(0.15));
        expect((now.$3 - last.$3).abs(), lessThan(0.02));
        expect((now.$4 - last.$4).abs(), lessThan(0.15));
        last = now;
      }
      expect(motion.level, 0);
      expect(motion.waves, 0);
      expect(motion.arcs, 0);
      expect(motion.burst, 1);

      final scales = <double>[];
      for (var i = 0; i < 150; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        scales.add(motion.scale);
      }
      final low = scales.reduce(math.min), high = scales.reduce(math.max);
      expect(high - low, inInclusiveRange(0.04, 0.12), reason: '呼吸看得出但平缓');
      expect((low + high) / 2, closeTo(0.85, 0.005), reason: '以录音时的 0.85 为中心');
      expect(low, greaterThan(0.74 + 0.05));
      expect(high, lessThan(1 - 0.1));

      final dark = (await _capture(tester)).solidColor;
      expect(dark[0], lessThan(red[0] * 0.8));
      expect(dark[0], greaterThan(dark[2] * 1.5), reason: '仍是红色，不是灰色');
    });

    testWidgets('就绪光波还没放完就停止：很快放完，没有跳变', (tester) async {
      await loadShader(tester);
      await tester.pumpWidget(_host(OrbPhase.recording));
      await _run(tester, 120);
      final motion = _motion(tester);
      expect(motion.burst, inExclusiveRange(0, 1));
      var last = motion.scale;
      await tester.pumpWidget(_host(OrbPhase.processing));
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect((motion.scale - last).abs(), lessThan(0.06));
        last = motion.scale;
      }
      expect(motion.burst, 1);
    });

    testWidgets('减少动画时只换颜色和大小', (tester) async {
      await loadShader(tester);
      VoiceLevel.instance.value.value = 1;
      await tester.pumpWidget(_host(OrbPhase.recording, reduceMotion: true));
      await _run(tester, 1500);
      final recording = await _capture(tester);
      await tester.pumpWidget(_host(OrbPhase.processing, reduceMotion: true));
      await _run(tester, 1500);
      final motion = _motion(tester);
      expect((motion.scale, motion.level, motion.waves), (0.85, 0, 0));
      expect(tester.binding.transientCallbackCount, 0);
      final processing = await _capture(tester);
      expect(processing.solidColor[0], lessThan(recording.solidColor[0] * 0.7));
      expect(processing.solidArea / recording.solidArea,
          closeTo(0.85 * 0.85, 0.02));
    });

    testWidgets('呼吸途中打开减少动画，停在 0.85', (tester) async {
      await loadShader(tester);
      await tester.pumpWidget(_host(OrbPhase.processing));
      await _run(tester, 500);
      expect(_motion(tester).scale, greaterThan(0.87));
      await tester.pumpWidget(_host(OrbPhase.processing, reduceMotion: true));
      expect(_motion(tester).scale, 0.85);
    });

    testWidgets('之后进入润色或停留的阶段，恢复原来的大小', (tester) async {
      await loadShader(tester);
      for (final next in [OrbPhase.polishing, OrbPhase.success, OrbPhase.warning]) {
        await tester.pumpWidget(_host(OrbPhase.processing));
        await _run(tester, 1500);
        await tester.pumpWidget(_host(next));
        await _run(tester, 1500);
        expect(_motion(tester).scale, closeTo(1, 1e-9), reason: next.name);
      }
    });

    for (final reduced in [false, true]) {
      testWidgets('平面圆点变小变浅，灰度下也和卡片、录音、准备中分得开 (减少动画: $reduced)', (tester) async {
        await tester.pumpWidget(_host(OrbPhase.recording, reduceMotion: reduced));
        final recording =
            tester.widget<BreathingDot>(find.byType(BreathingDot)).size;
        await tester
            .pumpWidget(_host(OrbPhase.processing, reduceMotion: reduced));
        await _run(tester, 400);
        final dot = tester.widget<BreathingDot>(find.byType(BreathingDot));
        expect(dot.size, closeTo(recording * 0.85, 1e-9));
        double contrast(Color other) {
          final a = dot.color.computeLuminance() + 0.05;
          final b = other.computeLuminance() + 0.05;
          return a > b ? a / b : b / a;
        }

        // 卡片底色最亮处
        expect(contrast(const Color.fromRGBO(54, 57, 63, 1)), greaterThan(3));
        expect(contrast(CapsuleColors.accentRed), greaterThan(1.7));
        expect(contrast(CapsuleColors.disabled), greaterThan(1.7));
        expect(dot.animate, !reduced);
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('平面圆点的大小平滑变化，中途换阶段也不跳', (tester) async {
      double size() => tester.widget<BreathingDot>(find.byType(BreathingDot)).size;
      await tester.pumpWidget(_host(OrbPhase.preparing));
      var last = size();
      expect(last, closeTo(150 * 0.4 * 0.74, 1e-9), reason: '第一次出现不过渡');
      for (final (phase, frames, scale) in [
        (OrbPhase.recording, 30, 1.0),
        (OrbPhase.processing, 5, null),
        (OrbPhase.polishing, 30, 1.0),
        (OrbPhase.processing, 30, 0.85),
      ]) {
        await tester.pumpWidget(_host(phase));
        for (var i = 0; i < frames; i++) {
          expect((size() - last).abs(), lessThan(4), reason: '$phase 第 $i 帧');
          last = size();
          await tester.pump(const Duration(milliseconds: 16));
        }
        if (scale != null) expect(size(), closeTo(60 * scale, 1e-9));
      }

      // 圆点移进卡片时画布逐帧缩小，直接跟随
      await tester.pumpWidget(_host(OrbPhase.processing, size: 75));
      expect(size(), closeTo(30 * 0.85, 1e-9));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('减少动画时平面圆点直接换大小，过渡途中打开也一样', (tester) async {
      double size() => tester.widget<BreathingDot>(find.byType(BreathingDot)).size;
      await tester.pumpWidget(_host(OrbPhase.recording, reduceMotion: true));
      await tester.pumpWidget(_host(OrbPhase.processing, reduceMotion: true));
      expect(size(), closeTo(60 * 0.85, 1e-9));

      await tester.pumpWidget(_host(OrbPhase.recording));
      await _run(tester, 400);
      await tester.pumpWidget(_host(OrbPhase.processing));
      await tester.pump(const Duration(milliseconds: 40));
      expect(size(), inExclusiveRange(60 * 0.85 + 1, 60));
      await tester.pumpWidget(_host(OrbPhase.processing, reduceMotion: true));
      expect(size(), closeTo(60 * 0.85, 1e-9));
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('停留的阶段', () {
    for (final shader in [true, false]) {
      for (final phase in [
        OrbPhase.success,
        OrbPhase.warning,
        OrbPhase.disabled,
      ]) {
        testWidgets('${phase.name} 过渡完就停止绘制，换阶段后恢复 (着色器: $shader)',
            (tester) async {
          if (shader) await loadShader(tester);
          VoiceLevel.instance.value.value = 1;
          await tester.pumpWidget(_host(OrbPhase.recording));
          await _run(tester, 900);

          await tester.pumpWidget(_host(phase));
          await tester.pump(const Duration(milliseconds: 16));
          expect(tester.binding.transientCallbackCount, greaterThan(0),
              reason: '颜色要过渡，不能直接跳变');
          await _run(tester, 1500);
          expect(tester.binding.transientCallbackCount, 0);
          expect(tester.binding.hasScheduledFrame, isFalse);
          expect(AnimationTickerService.instance.isRunning, isFalse);
          if (shader) {
            final motion = _motion(tester);
            expect(motion.waves, 0, reason: '不能留下静止的光圈');
            expect(motion.scale, 1);
            expect(motion.colors[0], closeTo(phase.base.r, 1e-9));
          }

          for (final next in [OrbPhase.preparing, OrbPhase.recording]) {
            await tester.pumpWidget(_host(next));
            await _run(tester, 1500);
            expect(tester.binding.transientCallbackCount, greaterThan(0));
            if (shader) {
              final time = _motion(tester).time;
              await _run(tester, 200);
              expect(_motion(tester).time, closeTo(time + 0.2, 0.01));
            } else {
              expect(AnimationTickerService.instance.isRunning, isTrue);
            }
          }
          await tester.pumpWidget(const SizedBox());
        });
      }
    }

    testWidgets('减少动画关掉后，停留的圆点仍然不绘制', (tester) async {
      await loadShader(tester);
      await tester.pumpWidget(_host(OrbPhase.warning, reduceMotion: true));
      await _run(tester, 100);
      await tester.pumpWidget(_host(OrbPhase.warning));
      await _run(tester, 100);
      expect(tester.binding.transientCallbackCount, 0);
    });
  });

  group('录音刚开始就结束', () {
    for (final phase in [
      OrbPhase.success,
      OrbPhase.warning,
      OrbPhase.disabled,
    ]) {
      testWidgets('切到 ${phase.name} 时不带就绪光波和弹跳', (tester) async {
        await loadShader(tester);
        await tester.pumpWidget(_host(OrbPhase.recording));
        await _run(tester, 120);
        expect(_motion(tester).burst, inExclusiveRange(0, 1));
        expect(_motion(tester).scale, greaterThan(1.01));

        await tester.pumpWidget(_host(phase));
        await tester.pump(const Duration(milliseconds: 16));
        expect(_motion(tester).burst, 1);
        expect(_motion(tester).scale, closeTo(1, 1e-6));
      });
    }
  });

  group('动画', () {
    for (final shader in [true, false]) {
      testWidgets('动画帧不重绘旁边的内容 (着色器: $shader)', (tester) async {
        // 不启动的话平面圆点大小不变，测不出重绘
        AnimationTickerService.instance.start();
        addTearDown(AnimationTickerService.instance.stop);
        if (shader) await loadShader(tester);
        final neighbour = _PaintCounter();
        await tester.pumpWidget(Directionality(
          textDirection: TextDirection.ltr,
          child: Row(children: [
            CustomPaint(painter: neighbour, size: const Size(20, 20)),
            const VoiceOrb(phase: OrbPhase.recording, size: 75),
          ]),
        ));
        await _run(tester, 400);
        final before = neighbour.count;
        final scale = AnimationTickerService.instance.breathingScale;
        await _run(tester, 300);
        expect(AnimationTickerService.instance.breathingScale, isNot(scale));
        expect(neighbour.count, before);
        AnimationTickerService.instance.stop();
      });
    }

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

    testWidgets('大音量时轮廓没有缺口', (tester) async {
      await loadShader(tester);
      const n = 300; // 150 尺寸，2 倍像素
      for (final (time, level) in [
        (27.0, 1.0),
        (27.0, 0.7),
        (10.8, 1.0),
        (79.65, 1.0),
        (99.0, 1.0),
        (128.25, 1.0),
      ]) {
        // 用没有就绪光波的阶段，缩放恰好为 1
        final motion = OrbMotion(OrbPhase.polishing)
          ..time = time
          ..level = level;
        final program = (await tester.runAsync(
            () => ui.FragmentProgram.fromAsset('shaders/voice_orb.frag')))!;
        final shader = program.fragmentShader();
        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder)..scale(2);
        VoiceOrbPainter(shader: shader, motion: motion, pixelRatio: 2)
            .paint(canvas, const Size.square(150));
        final picture = recorder.endRecording();
        final pixels = (await tester.runAsync(() async {
          final image = await picture.toImage(n, n);
          final data =
              await image.toByteData(format: ui.ImageByteFormat.rawRgba);
          image.dispose();
          return _Pixels(data!.buffer.asUint8List(), n);
        }))!;
        picture.dispose();
        shader.dispose();
        motion.dispose();

        var missing = 0;
        for (var y = 0; y < n; y++) {
          for (var x = 0; x < n; x++) {
            if (pixels.channel(x, y, 3) >= 191) continue;
            final px = ((x + 0.5) * 2 / n - 1) * 1.7;
            final py = (1 - (y + 0.5) * 2 / n) * 1.7;
            if (px * px + py * py > 1) continue;
            if (_insideOutline(px, py, time, level)) missing++;
          }
        }
        expect(missing, lessThanOrEqualTo(2), reason: '时间 $time 音量 $level');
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
