import 'package:flutter/animation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voice_capsule/constants/animation_constants.dart';

void main() {
  group('AnimationConstants Ripple Tests', () {
    test('rippleCurve is easeOutQuad', () {
      expect(AnimationConstants.rippleCurve, Curves.easeOutQuad);
    });
  });

  group('AnimationConstants Breathing Tests', () {
    test('breathingBaseScale is 1.0', () {
      expect(AnimationConstants.breathingBaseScale, 1.0);
    });

    test('breathingAmplitude is 0.1', () {
      expect(AnimationConstants.breathingAmplitude, 0.1);
    });

    test('breathingPeriod is 2000ms', () {
      expect(
        AnimationConstants.breathingPeriod,
        const Duration(milliseconds: 2000),
      );
    });

    test('breathing scale range is 1.0 to 1.1 (base to base + amplitude)', () {
      // 使用归一化 sin 公式: 1.0 + amplitude * (1 + sin(t)) / 2
      // 范围 [1.0, 1.1] 符合 AC2 规范
      final minScale = AnimationConstants.breathingBaseScale;
      final maxScale = AnimationConstants.breathingBaseScale +
          AnimationConstants.breathingAmplitude;
      expect(minScale, 1.0);
      expect(maxScale, 1.1);
    });
  });
}
